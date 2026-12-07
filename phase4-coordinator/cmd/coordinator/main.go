package main

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/audit"
	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/augstar/macprovider-coordinator/internal/autotune"
	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/buyer"
	"github.com/augstar/macprovider-coordinator/internal/catalogbind"
	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/explorer"
	"github.com/augstar/macprovider-coordinator/internal/fleetcache"
	"github.com/augstar/macprovider-coordinator/internal/intake"
	"github.com/augstar/macprovider-coordinator/internal/mdm"
	"github.com/augstar/macprovider-coordinator/internal/onboarding"
	"github.com/augstar/macprovider-coordinator/internal/payout"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/poolmanifest"
	"github.com/augstar/macprovider-coordinator/internal/pow"
	"github.com/augstar/macprovider-coordinator/internal/providerevents"
	"github.com/augstar/macprovider-coordinator/internal/providerhttp"
	"github.com/augstar/macprovider-coordinator/internal/referralapi"
	"github.com/augstar/macprovider-coordinator/internal/relayblind"
	"github.com/augstar/macprovider-coordinator/internal/requestlog"
	"github.com/augstar/macprovider-coordinator/internal/rewards"
	"github.com/augstar/macprovider-coordinator/internal/routedbilling"
	"github.com/augstar/macprovider-coordinator/internal/routing"
	"github.com/augstar/macprovider-coordinator/internal/shardgroup"
	"github.com/augstar/macprovider-coordinator/internal/sourceevidence"
	"github.com/augstar/macprovider-coordinator/internal/sqliteutil"
	"github.com/augstar/macprovider-coordinator/internal/stats"
	statshardware "github.com/augstar/macprovider-coordinator/internal/stats/hardware"
	statsmetrics "github.com/augstar/macprovider-coordinator/internal/stats/metrics"
	"github.com/augstar/macprovider-coordinator/internal/stats/poolsnapshot"
	statsprewarm "github.com/augstar/macprovider-coordinator/internal/stats/prewarm"
	statsrollup "github.com/augstar/macprovider-coordinator/internal/stats/rollup"
	statsstore "github.com/augstar/macprovider-coordinator/internal/stats/store"
	"github.com/augstar/macprovider-coordinator/internal/trustpool"

	"github.com/augstar/macprovider-coordinator/internal/tier2"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
	prom "github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"

	// SPEC-017 v0.1.8 — register the Postgres driver under the
	// "postgres" name used by internal/stats.Open. lib/pq is the
	// only Postgres driver in go.mod for v0.1; switching to pgx
	// requires a SPEC v0.2 conversation.
	_ "github.com/lib/pq"

	"github.com/rs/zerolog"
)

// parseRFC3339Strict parses an RFC 3339 timestamp and returns an
// explicit error on parse failure. Used in the stats rollup
// boot path where backfill_mode = "partial" requires the
// boundary to be valid (round-1 ARCH r1 HIGH 2 fix).
func parseRFC3339Strict(s string) (time.Time, error) {
	return time.Parse(time.RFC3339, s)
}

// version is overridden at build time via
//
//	go build -ldflags "-X main.version=$(git describe --always --dirty --tags)"
//
// (see scripts/build-linux.sh). Defaults to "dev" for local `go run`.
var version = "dev"

func main() {
	// Exit only after runCoordinator has returned and its store-close defers ran.
	os.Exit(runCoordinator())
}

func runCoordinator() (exitCode int) {
	// SPEC-017 v0.1.8 Step 4.A — subcommand dispatch. When the
	// first positional arg is a known operator-CLI verb, route
	// to the corresponding handler and exit with its code. The
	// daemon path is preserved below for argv shapes that DON'T
	// match (the historical `coordinator --config=... --version`
	// invocations).
	//
	// Why before flag.Parse(): the daemon's flag set rejects
	// non-flag positional args ("partner-keys" would error out
	// of flag.Parse with "flag provided but not defined"). We
	// intercept first.
	if len(os.Args) >= 2 {
		arg1 := os.Args[1]
		switch arg1 {
		case "partner-keys":
			os.Exit(runPartnerKeys(os.Args[2:]))
		case "visibility":
			os.Exit(runVisibility(os.Args[2:]))
		case "migrate-indexes":
			os.Exit(runMigrateIndexes(os.Args[2:]))
		case "backfill-attempt-n":
			os.Exit(runBackfillAttemptN(os.Args[2:]))
		case "stats-migrate":
			os.Exit(runStatsMigrate(os.Args[2:]))
		case "pool-rollback-preflight":
			os.Exit(runPoolRollbackPreflight(os.Args[2:]))
		}
		// Round-1 CODE H1 fix: a non-flag first positional that
		// is NEITHER a known daemon flag NOR a known CLI verb is
		// a typo. Reject with usage so an operator who mistypes
		// `coordinator visiblity revert ...` doesn't silently
		// start the daemon (which would try to load
		// coordinator.yaml). Daemon flags begin with `-`; CLI
		// verbs are enumerated below.
		if !strings.HasPrefix(arg1, "-") {
			fmt.Fprintf(os.Stderr, "coordinator: unknown subcommand %q\n", arg1)
			fmt.Fprintln(os.Stderr, "usage:")
			fmt.Fprintln(os.Stderr, "  coordinator --config <path> [--config-overlay <path>] [--validate-config]")
			fmt.Fprintln(os.Stderr, "  coordinator --config <path> [--config-overlay <path>] --validate-autotune-release <dir> [--previous-target <file>] [--expect-base-equivalent <live-base> [--resolve-model-names <json>]]")
			fmt.Fprintln(os.Stderr, "  coordinator --version           (print build version)")
			fmt.Fprintln(os.Stderr, "  coordinator partner-keys <issue|revoke|list> [flags]")
			fmt.Fprintln(os.Stderr, "  coordinator visibility revert --id <pid> --reason TEXT")
			fmt.Fprintln(os.Stderr, "  coordinator migrate-indexes --config <path> [--config-overlay <path>]  (one-shot operator migration)")
			fmt.Fprintln(os.Stderr, "  coordinator backfill-attempt-n --config <path>  (one-shot attempt_n backfill)")
			fmt.Fprintln(os.Stderr, "  coordinator stats-migrate [--admin-dsn DSN] [--check]  (SPEC-017 stats/rewards migrations)")
			fmt.Fprintln(os.Stderr, "  coordinator pool-rollback-preflight --config <path> [--config-overlay <path>]  (SPEC-022 v0.2.0 downgrade gate; exit 3 = blocked)")
			os.Exit(2)
		}
	}

	configPath := flag.String("config", "coordinator.yaml", "path to coordinator YAML config")
	configOverlay := flag.String("config-overlay", "", "optional YAML overlay merged after --config (overlay keys override)")
	validateConfig := flag.Bool("validate-config", false, "load config (with overlay if set), validate, and exit")
	showVersion := flag.Bool("version", false, "print build version and exit")
	validateAutotuneRelease := flag.String("validate-autotune-release", "", "offline: prove the SIGHUP reload would accept the candidate release in DIR against --config, print one JSON line, and exit")
	previousTarget := flag.String("previous-target", "", "with --validate-autotune-release: retained-release pointer file (lines releases/<id>, relative to its directory); unset means no retained releases")
	expectBaseEquivalent := flag.String("expect-base-equivalent", "", "with --validate-autotune-release: live base config; --config must equal it as a YAML node tree except the value of rewards.rate_card, and its own rewards.rate_card must be the release's signed rows")
	resolveModelNames := flag.String("resolve-model-names", "", "with --validate-autotune-release and --expect-base-equivalent: JSON array of model names; the verdict's model_resolutions reports the rate-card row each resolves to in the live table (--expect-base-equivalent + --config-overlay) and in the candidate")
	appliedConfigState := flag.String("applied-config-state", defaultAppliedConfigStatePath, "state file recording the sha256 of the config + overlay bytes the running process last applied (boot or successful SIGHUP)")
	flag.Parse()
	appliedConfigStatePath = *appliedConfigState
	if *showVersion {
		fmt.Println(version)
		return
	}
	if *previousTarget != "" && *validateAutotuneRelease == "" {
		fmt.Fprintln(os.Stderr, "--previous-target requires --validate-autotune-release")
		os.Exit(2)
	}
	if (*expectBaseEquivalent != "" || *resolveModelNames != "") && *validateAutotuneRelease == "" {
		fmt.Fprintln(os.Stderr, "--expect-base-equivalent and --resolve-model-names require --validate-autotune-release")
		os.Exit(2)
	}
	if *resolveModelNames != "" && *expectBaseEquivalent == "" {
		fmt.Fprintln(os.Stderr, "--resolve-model-names requires --expect-base-equivalent")
		os.Exit(2)
	}
	if *validateAutotuneRelease != "" {
		os.Exit(runValidateAutotuneRelease(os.Stdout, *configPath, *configOverlay, *validateAutotuneRelease, *previousTarget, autotuneReleaseValidationOptions{
			ExpectBaseEquivalent: *expectBaseEquivalent,
			ResolveModelNames:    *resolveModelNames,
		}))
	}

	// Filter all loggers, including independently constructed subsystem loggers.
	zerolog.SetGlobalLevel(zerolog.InfoLevel)

	// #1693 E2 V8: catch SIGHUP before any slow boot work; the main signal
	// loop takes it over (handOff) once it is registered.
	bootSIGHUP := installBootSIGHUPGuard(zerolog.New(os.Stdout).With().Timestamp().Logger())

	cfg, bootConfigDigests, err := config.LoadWithOverlayDigests(*configPath, *configOverlay)
	if err != nil {
		fmt.Fprintf(os.Stderr, "config: %v\n", err)
		os.Exit(1)
	}
	if err := configureLogging(cfg.Logging); err != nil {
		fmt.Fprintf(os.Stderr, "logging: %v\n", err)
		os.Exit(1)
	}
	bootConfigLoadedAt := time.Now()
	if *validateConfig {
		fmt.Println("config: ok")
		return
	}
	reloadBaseline, err := sighupReloadBaseline(*configPath, *configOverlay, bootConfigDigests)
	if err != nil {
		fmt.Fprintf(os.Stderr, "config: %v\n", err)
		os.Exit(1)
	}
	reloadStartupOnlyBaseline.Store(&reloadBaseline)
	autotuneFeeds, err := loadBootAutotuneFeeds(cfg.AutotuneFeeds, zerolog.New(os.Stdout).With().Timestamp().Logger())
	if err != nil {
		fmt.Fprintf(os.Stderr, "autotune feeds: %v\n", err)
		os.Exit(1)
	}
	if err := validateAutotuneRuntimeEconomics(autotuneFeeds, cfg); err != nil {
		fmt.Fprintf(os.Stderr, "autotune runtime economics: %v\n", err)
		os.Exit(1)
	}
	var autotuneCatalog *autotune.Catalog
	var autotuneCompatibleCatalogs []*autotune.Catalog
	if len(autotuneFeeds.AutotuneCandidatesJSON) > 0 {
		autotuneCatalog, err = autotune.ParseCatalog(autotuneFeeds.AutotuneCandidatesJSON)
		if err != nil {
			fmt.Fprintf(os.Stderr, "autotune candidate catalog: %v\n", err)
			os.Exit(1)
		}
		if autotune.IsPermanentlyRejectedReleaseID(autotuneCatalog.Version) {
			fmt.Fprintf(os.Stderr, "autotune candidate catalog: release ID %q is permanently rejected\n", autotuneCatalog.Version)
			os.Exit(1)
		}
		autotuneCatalog.SignerKeyID = autotuneFeeds.AutotuneCandidatesVerification.KeyID
		autotuneCompatibleCatalogs, err = loadCompatibleAutotuneCatalogs(cfg.AutotuneFeeds, autotuneCatalog)
		if err != nil {
			fmt.Fprintf(os.Stderr, "autotune previous catalog: %v\n", err)
			os.Exit(1)
		}
	}
	// SPEC-010 v1.7 R007 / v1.8 R004: one identity set per retained release,
	// each derived from that release's OWN loaded feeds (release-bound by
	// construction; a rate-card-bound release contributes none). A retained
	// previous release whose feed fails to load is skipped with a log line —
	// it never blocks the current release.
	previousAutotuneFeeds, previousErr := buyer.LoadPreviousAutotuneFeeds(cfg.AutotuneFeeds)
	artifactIdentitySets, setErrs := buyer.BuildArtifactIdentitySets(autotuneFeeds, previousAutotuneFeeds)
	if artifactIdentitySets == nil {
		fmt.Fprintf(os.Stderr, "artifact identity sets: %v\n", setErrs)
		os.Exit(1)
	}
	providerhttp.Init(cfg.ProviderHTTP.TimeoutS)

	logger := zerolog.New(os.Stdout).With().Timestamp().Logger()
	checkPricingRecoveryWiring(logger, filepath.Dir(*configPath))
	logger.Info().
		Str("compatibility_policy", compatibilityPolicyModeForConfig(cfg.Coordinator.CompatibilitySet)).
		Str("recommended_compatibility_set_id", cfg.Coordinator.CompatibilitySet.TargetID).
		Int("revoked_compatibility_set_count", len(cfg.Coordinator.CompatibilitySet.RevokedIDs)).
		Msg("provider compatibility-set admission policy initialized")
	warnDeprecatedCompatibilityFields(logger, cfg.Coordinator.CompatibilitySet)
	if err := tier2.Configure(cfg.Tier2, logger); err != nil {
		fmt.Fprintf(os.Stderr, "tier2: %v\n", err)
		os.Exit(1)
	}
	// #608 Partial: fail closed when active Tier-2 rows conflict with the
	// current autotune admission identity for the same model_id. Does not
	// introduce a Tier-2 fallback (Entry 170 / #609); only rejects drift.
	if err := catalogbind.RequireActiveReleaseBinding(autotuneCatalog, tier2.Default()); err != nil {
		fmt.Fprintf(os.Stderr, "catalog binding: %v\n", err)
		os.Exit(1)
	}
	metricsRegistry := prom.NewRegistry()
	metricsHandle := statsmetrics.New(metricsRegistry)
	registry := pool.NewRegistry(cfg.Providers)
	startedAt := time.Now().UTC()
	tokenStore, err := auth.OpenStoreWithManualWALCheckpoint(cfg.Storage.DBPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "storage: %v\n", err)
		os.Exit(1)
	}
	defer tokenStore.Close()
	reqLogStore, err := requestlog.OpenStoreWithManualWALCheckpoint(cfg.Storage.DBPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "requestlog: %v\n", err)
		os.Exit(1)
	}
	defer reqLogStore.Close()
	fleetCacheStore, err := fleetcache.NewStore(reqLogStore.DB())
	if err != nil {
		fmt.Fprintf(os.Stderr, "fleet cache authority: %v\n", err)
		os.Exit(1)
	}
	// SPEC-051: durable shard group records, member key bindings and
	// group attestations, and the live group registry.
	shardGroupStore, err := shardgroup.NewStore(reqLogStore.DB())
	if err != nil {
		fmt.Fprintf(os.Stderr, "shard groups: %v\n", err)
		os.Exit(1)
	}
	shardGroupRegistry := shardgroup.NewRegistry(shardgroup.ConfigFrom(cfg.ShardGroups), shardGroupStore, nil)
	moneyCheckpointDB, err := sql.Open("sqlite", sqliteutil.WithManualWALCheckpointPragmas(cfg.Storage.DBPath))
	if err != nil {
		fmt.Fprintf(os.Stderr, "money sqlite checkpoint: %v\n", err)
		os.Exit(1)
	}
	moneyCheckpointDB.SetMaxOpenConns(1)
	moneyCheckpointDB.SetMaxIdleConns(1)
	defer moneyCheckpointDB.Close()
	routeSnapshotDB, err := sql.Open("sqlite", sqliteutil.WithManualWALCheckpointPragmas(cfg.Storage.DBPath))
	if err != nil {
		fmt.Fprintf(os.Stderr, "route snapshot sqlite: %v\n", err)
		os.Exit(1)
	}
	routeSnapshotDB.SetMaxOpenConns(routeSnapshotSQLiteMaxOpenConns)
	routeSnapshotDB.SetMaxIdleConns(routeSnapshotSQLiteMaxOpenConns)
	defer routeSnapshotDB.Close()
	routeSnapshotJournalDB, err := sql.Open("sqlite", sqliteutil.WithManualWALCheckpointPragmas(routeSnapshotJournalDBPath(cfg.Storage.DBPath)))
	if err != nil {
		fmt.Fprintf(os.Stderr, "route snapshot journal sqlite: %v\n", err)
		os.Exit(1)
	}
	routeSnapshotJournalDB.SetMaxOpenConns(routeSnapshotJournalSQLiteMaxOpenConns)
	routeSnapshotJournalDB.SetMaxIdleConns(routeSnapshotJournalSQLiteMaxOpenConns)
	defer routeSnapshotJournalDB.Close()
	routeSnapshotJournalCheckpointDB, err := sql.Open("sqlite", sqliteutil.WithManualWALCheckpointPragmas(routeSnapshotJournalDBPath(cfg.Storage.DBPath)))
	if err != nil {
		fmt.Fprintf(os.Stderr, "route snapshot journal checkpoint sqlite: %v\n", err)
		os.Exit(1)
	}
	routeSnapshotJournalCheckpointDB.SetMaxOpenConns(1)
	routeSnapshotJournalCheckpointDB.SetMaxIdleConns(1)
	defer routeSnapshotJournalCheckpointDB.Close()
	// SPEC-002 v1.4.2 R-2 / ISS-188: request_log.external_request_id
	// is added by OpenStore as an additive column. The matching partial-
	// NULL reconciliation index is NOT auto-built here — the request-log
	// store caps the pool at one writer connection (see
	// requestlog.OpenStore SetMaxOpenConns(1)), so running CREATE INDEX
	// from the daemon would contend with the 6s-timeout INSERT hot
	// path. The index ships via the `coordinator migrate-indexes`
	// subcommand, intended to be invoked once per deploy by the
	// operator runbook before binding traffic (or during a maintenance
	// window).
	canaryStore, err := setupCanarySanctionStore(context.Background(), cfg, reqLogStore.DB(), registry)
	if err != nil {
		fmt.Fprintf(os.Stderr, "canary sanction storage: %v\n", err)
		os.Exit(1)
	}
	auditStore, err := audit.OpenStoreWithManualWALCheckpoint(cfg.Storage.DBPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "audit log storage: %v\n", err)
		os.Exit(1)
	}
	defer auditStore.Close()
	settlementReceiptAuditStore, err := audit.OpenSettlementReceiptStore(audit.DefaultDBPath(cfg.Storage.DBPath))
	if err != nil {
		fmt.Fprintf(os.Stderr, "settlement receipt audit storage: %v\n", err)
		os.Exit(1)
	}
	defer settlementReceiptAuditStore.Close()
	admissionStore, err := providerws.NewSQLiteAdmissionStore(reqLogStore.DB())
	if err != nil {
		fmt.Fprintf(os.Stderr, "admission storage: %v\n", err)
		os.Exit(1)
	}
	byomOfferStore, err := providerws.NewSQLiteModelAdmissionStore(reqLogStore.DB())
	if err != nil {
		fmt.Fprintf(os.Stderr, "BYOM offer storage: %v\n", err)
		os.Exit(1)
	}
	byomRouteReadStore, closeBYOMRouteReadStore, err := configuredModelAdmissionRouteReadStore(cfg, byomOfferStore)
	if err != nil {
		fmt.Fprintf(os.Stderr, "BYOM route read storage: %v\n", err)
		os.Exit(1)
	}
	defer closeBYOMRouteReadStore()
	// #1248 disablement matrix, "Offer submit" row. Unset/"enabled" keeps the
	// current behaviour; "disabled" rejects new SPEC-047 offer submissions
	// while status readback and withdrawals stay served from the same store.
	byomSubmissionsDisabled, err := modelAdmissionSubmissionsDisabled(os.Getenv(modelAdmissionSubmissionsEnv))
	if err != nil {
		fmt.Fprintf(os.Stderr, "BYOM offer submissions policy: %v\n", err)
		os.Exit(1)
	}
	connectionEventStore, err := providerevents.Open(providerevents.DefaultDBPath(cfg.Storage.DBPath))
	if err != nil {
		fmt.Fprintf(os.Stderr, "provider connection events storage: %v\n", err)
		os.Exit(1)
	}
	defer connectionEventStore.Close()
	if err := connectionEventStore.ReconcileBounds(context.Background()); err != nil {
		fmt.Fprintf(os.Stderr, "provider connection events reconcile: %v\n", err)
		os.Exit(1)
	}
	billingStore, err := billing.NewStore(reqLogStore.DB())
	if err != nil {
		fmt.Fprintf(os.Stderr, "billing: %v\n", err)
		os.Exit(1)
	}
	var sourceEvidenceStore *sourceevidence.Store
	var sourceEvidenceProducer *sourceevidence.Producer
	if cfg.SourceEvidence.Enabled {
		if err := sourceevidence.Migrate(context.Background(), reqLogStore.DB()); err != nil {
			fmt.Fprintf(os.Stderr, "source evidence migrations: %v\n", err)
			os.Exit(1)
		}
		hmacKey, err := sourceevidence.LoadSecretBytes(cfg.SourceEvidence.ScopeHMACKeyPath)
		if err != nil {
			fmt.Fprintf(os.Stderr, "source evidence hmac key: %v\n", err)
			os.Exit(1)
		}
		sourceEvidenceStore, err = sourceevidence.NewStore(reqLogStore.DB(), hmacKey, time.Now)
		if err != nil {
			fmt.Fprintf(os.Stderr, "source evidence store: %v\n", err)
			os.Exit(1)
		}
		sourceEvidenceProducer, err = sourceevidence.NewProducer(sourceEvidenceStore, sourceevidence.Config{
			Enabled:               true,
			SigningPrivateKeyPath: cfg.SourceEvidence.SigningPrivateKeyPath,
			ScopeHMACKeyPath:      cfg.SourceEvidence.ScopeHMACKeyPath,
			MaxScopes:             cfg.SourceEvidence.MaxScopes,
			MaxBodyBytes:          cfg.SourceEvidence.MaxBodyBytes,
		}, sourceevidence.DefaultFixedProvenance())
		if err != nil {
			fmt.Fprintf(os.Stderr, "source evidence producer: %v\n", err)
			os.Exit(1)
		}
	}
	billingReadDB := reqLogStore.DB()
	var billingReadStore *requestlog.Store
	if dbPath := strings.TrimSpace(cfg.Storage.DBPath); dbPath != "" && dbPath != ":memory:" {
		billingReadStore, err = requestlog.OpenStoreReadOnly(dbPath)
		if err != nil {
			fmt.Fprintf(os.Stderr, "billing read db: %v\n", err)
			os.Exit(1)
		}
		billingReadDB = billingReadStore.DB()
		billingReadDB.SetMaxOpenConns(4)
		billingReadDB.SetMaxIdleConns(4)
		defer billingReadStore.Close()
		billingStore.SetReadDB(billingReadDB)
	}
	payoutReadDB, closePayoutReadDB, err := configuredPayoutReadDB(cfg, billingReadDB)
	if err != nil {
		fmt.Fprintf(os.Stderr, "payout read db: %v\n", err)
		os.Exit(1)
	}
	defer closePayoutReadDB()
	billingStore.SetSQLiteMetrics(metricsHandle)
	billingStore.SetPayoutsEnabled(cfg.Affiliate.WithdrawalsEnabled && cfg.Payout.Enabled && cfg.Payout.Security.HotWalletAddress != "")
	billingStore.SetRouteSnapshotDB(routeSnapshotDB)
	billingStore.SetRouteSnapshotJournalDB(routeSnapshotJournalDB)
	billingStore.SetRouteSnapshotBusyTimeout(routeSnapshotSQLiteBusyTimeout)
	if err := billingStore.InitRouteSnapshotJournal(context.Background()); err != nil {
		fmt.Fprintf(os.Stderr, "route snapshot journal init: %v\n", err)
		os.Exit(1)
	}
	// R4 fix (CODE-M2): set the route-layer flag atomic BEFORE the
	// startup snapshot so the snapshot's canonical hash captures the
	// initial flag state (SPEC-005 v0.4 §11.6.4 / §13.2). The
	// "startup" source suppresses the billing_config_flag_changed
	// audit emit per SPEC §11.6.4 (no prior acknowledged value).
	if err := billingStore.SetForceVoidEnabled(context.Background(), cfg.Billing.QuarantineResolutionForceVoidEnabled, "startup"); err != nil {
		fmt.Fprintf(os.Stderr, "billing force-void flag init: %v\n", err)
		os.Exit(1)
	}
	if err := billingStore.SetForceCreditEnabled(context.Background(), cfg.Billing.QuarantineResolutionForceCreditEnabled, "startup"); err != nil {
		fmt.Fprintf(os.Stderr, "billing force-credit flag init: %v\n", err)
		os.Exit(1)
	}
	billingStore.SetForceCreditSettlementHoldSeconds(int64(cfg.Billing.ForceCreditSettlementHoldSeconds))
	billingStore.SetEvidenceRetentionOptions(billing.EvidenceRetentionOptionsFromConfig(cfg.Billing.Retention, cfg.Settlement))
	billingStore.SetLedgerRollupOptions(billing.LedgerRollupOptionsFromConfig(cfg.Billing.LedgerRollup, cfg.Billing.Retention, cfg.Settlement, cfg.Storage.RequestLogRetentionDays))
	billingStore.SetRequestLogRetention(time.Duration(cfg.Storage.RequestLogRetentionDays) * 24 * time.Hour)
	billingStore.SetOutputBytesPerTokenCeiling(cfg.Tier2.OutputBytesPerTokenCeiling)
	if err := billingStore.SetCeilingRestatementEnabled(context.Background(), cfg.Billing.CeilingRestatementEnabled, "startup"); err != nil {
		fmt.Fprintf(os.Stderr, "billing ceiling-restatement flag init: %v\n", err)
		os.Exit(1)
	}
	snapshotID, err := billingStore.InsertConfigSnapshot(context.Background(), cfg.Rewards, time.Now().UTC())
	if err != nil {
		fmt.Fprintf(os.Stderr, "billing config snapshot: %v\n", err)
		os.Exit(1)
	}
	billingStore.SetWholesalePricing(cfg.Stats.Rollup.UsdPerMillionCredits)
	// SPEC-017 v0.1.8 Step 1 — Postgres pools for the Network
	// Stats API. Fail-closed per BUILD §C.3: any missing required
	// runtime DSN or any failed startup smoke aborts coordinator
	// boot BEFORE any HTTP listener binds. When cfg.Stats.Enabled
	// is false (the v0.1 default), Open returns stats.ErrDisabled
	// and the /v1/stats/* mux subtree is NOT registered later;
	// 404 from the existing mux fallback is the correct posture
	// (NOT a custom JSON envelope, which would violate the §5.9
	// closed code vocabulary — BUILD §C.4).
	//
	// The CLI operator DSN (cfg.Stats.PartnerKeysAdminDSN) is
	// declared but INTENTIONALLY NOT OPENED here — the
	// coordinator process should never hold an
	// INSERT-on-partner_keys connection at runtime. Step 4.A's
	// `coordinator partner-keys issue/revoke` subcommands open
	// that DSN at invocation time only. SECURITY §B.1 invariant.
	var statsPools *stats.Pools
	if cfg.Stats.Enabled {
		statsCfg := stats.Config{
			Enabled:             cfg.Stats.Enabled,
			ReaderDSN:           cfg.Stats.ReaderDSN,
			RollupDSN:           cfg.Stats.RollupDSN,
			PartnerKeys:         stats.PartnerKeysConfig{LastUsedAtUpdatesEnabled: cfg.Stats.PartnerKeys.LastUsedAtUpdatesEnabled, WriterDSN: cfg.Stats.PartnerKeys.WriterDSN},
			PartnerKeysAdminDSN: cfg.Stats.PartnerKeysAdminDSN,
			Rollup: stats.RollupConfig{
				BackfillMode:            cfg.Stats.Rollup.BackfillMode,
				PartialHistorySince:     cfg.Stats.Rollup.PartialHistorySince,
				LateEventsRetentionDays: cfg.Stats.Rollup.LateEventsRetentionDays,
				UsdPerMillionCredits:    cfg.Stats.Rollup.UsdPerMillionCredits,
				DriftThresholdRatio:     cfg.Stats.Rollup.DriftThresholdRatio,
				NightlyRebuildHourUTC:   cfg.Stats.Rollup.NightlyRebuildHourUTC,
				LateEventsLookbackHours: cfg.Stats.Rollup.LateEventsLookbackHours,
			},
			CORS: stats.CORSConfig{
				AccessControlMaxAgeSeconds: cfg.Stats.CORS.AccessControlMaxAgeSeconds,
				PartnerOriginAllowlist:     cfg.Stats.CORS.PartnerOriginAllowlist,
			},
			TrustedProxies: cfg.Stats.TrustedProxies,
		}
		var err error
		statsPools, err = stats.Open(context.Background(), statsCfg)
		if err != nil {
			fmt.Fprintf(os.Stderr, "stats: %v\n", err)
			os.Exit(1)
		}
		// MIGRATIONS ARE NOT RUN AT COORDINATOR BOOT (round-1
		// CRITICAL fix across all three lanes: SECURITY r1
		// CRIT-2, CODE r1 HIGH C2, ARCH r1 HIGH C1). The earlier
		// draft applied migrations through the stats_rollup
		// runtime pool with a STATS_SKIP_MIGRATIONS_AT_BOOT=1
		// opt-out — that defaulted to over-privileging the
		// runtime role and made the safe production path a
		// remember-this-env-var footgun. Migrations are now
		// operator-side: invoke `statsmigrations.Apply` from an
		// admin DSN via psql or a follow-up
		// `coordinator stats migrate --admin-dsn=...`
		// subcommand. The integration test harness applies
		// migrations through its own admin DSN.
		logger.Info().Msg("SPEC-017 stats pools opened (reader, rollup); migrations are operator-applied; /v1/stats/* will be mounted by Step 3")
	} else {
		logger.Info().Msg("SPEC-017 stats DISABLED via config (default); /v1/stats/* not registered")
	}
	defer func() {
		if statsPools != nil {
			_ = statsPools.Close()
		}
	}()
	shutdownCtx, stopBackground := context.WithCancel(context.Background())
	defer stopBackground()
	moneySQLiteActivity := newMoneySQLiteActivity(time.Now())
	startMoneySQLiteWALCheckpointer(shutdownCtx, moneyCheckpointDB, metricsHandle, logger, moneySQLiteActivity, cfg.Storage.DBPath)
	startRouteSnapshotJournalWALCheckpointer(shutdownCtx, routeSnapshotJournalCheckpointDB, metricsHandle, logger, moneySQLiteActivity, routeSnapshotJournalDBPath(cfg.Storage.DBPath))
	// SPEC-017 v0.1.8 Step 2 — rollup runner. Reads OLTP source
	// tables via `statsPools.Rollup`, writes the seven
	// stats_* + stats_components_health + stats_rewards_populated
	// surfaces, and emits structured drift-detection events. Per
	// SPEC §7.2.5 the rollup MUST NOT use Reader / ProviderPortal
	// pools — `New(statsPools.Rollup, ...)` enforces.
	//
	// poolsnapshot.NewWithHardware wires the live §5.1.1 snapshot fields
	// (nodes_online, nodes_hardware_attested, utilization, RAM,
	// models_serving) from the in-process pool.Registry and enriches
	// hardware capacity from an async stats_rollup-side cache. The
	// snapshot path itself remains memory-only: no DB lookups on buyer,
	// routing, streaming, heartbeat, or public stats request paths.
	// SPEC-017 v0.2.1 §5.2b / SPEC-023 §16.2(a): the in-process
	// unmatched-model aggregator. Memory-only; the stats rollup reads its
	// snapshot and the buyer chat handler feeds it at model_not_found.
	var intakeAggregator *intake.Aggregator
	if statsPools != nil && cfg.Stats.Intake.IsEnabled() {
		intakeCfg := cfg.Stats.Intake.WithDefaults()
		agg, err := intake.New(intake.Params{
			KeyBuckets:          intakeCfg.KeyBuckets,
			PrincipalsPerBucket: intakeCfg.PrincipalsPerBucket,
			DistinctKeyCap:      intakeCfg.DistinctKeyCap,
			BuyerRequestFloor:   intakeCfg.BuyerRequestFloor,
			PrincipalCapPct:     intakeCfg.PrincipalCapPct,
		}, billing.NormalizeModelKey, intake.WithPolicy(intakeCfg.EligibilityPolicyID(), len(intakeCfg.ExcludedAccountSet())))
		if err != nil {
			fmt.Fprintf(os.Stderr, "stats intake: %v\n", err)
			os.Exit(1)
		}
		intakeAggregator = agg
		defer intakeAggregator.Stop()
	}
	var statsRollup *statsrollup.Runner
	if statsPools != nil {
		// Round-1 ARCH r1 HIGH 2 fix: BackfillMode must be the
		// authoritative selector. "full" forces
		// PartialHistorySinceUnix = 0 (the boundary the rollup
		// queries against; 0 = no lower-bound filter); "partial"
		// requires a non-empty partial_history_since and fails
		// startup if it doesn't parse.
		mode := cfg.Stats.Rollup.BackfillMode
		if mode == "" {
			mode = "partial"
		}
		var partialUnix int64
		switch mode {
		case "full":
			partialUnix = 0
		case "partial":
			// Round-2 ARCH r2 HIGH 2 fix: backfill_mode = "partial"
			// requires a non-empty RFC 3339 partial_history_since
			// when stats.enabled = true. Path A semantics demand
			// a rollup-start boundary that Step 3 can emit as
			// the JSON `partial_history_since` field. Empty +
			// partial would silently behave like "full" while
			// leaving Step 3 with no field to emit — two
			// conforming sessions could disagree about which
			// path is in effect. Force the operator to be
			// explicit.
			if cfg.Stats.Rollup.PartialHistorySince == "" {
				fmt.Fprintf(os.Stderr, "stats rollup: stats.rollup.partial_history_since must be non-empty when backfill_mode = 'partial'; use backfill_mode = 'full' for unconstrained history\n")
				os.Exit(1)
			}
			parsed, perr := parseRFC3339Strict(cfg.Stats.Rollup.PartialHistorySince)
			if perr != nil {
				fmt.Fprintf(os.Stderr, "stats rollup: stats.rollup.partial_history_since must parse as RFC 3339 when backfill_mode = 'partial' (got %q): %v\n", cfg.Stats.Rollup.PartialHistorySince, perr)
				os.Exit(1)
			}
			partialUnix = parsed.Unix()
		default:
			fmt.Fprintf(os.Stderr, "stats rollup: stats.rollup.backfill_mode must be 'partial' or 'full' (got %q)\n", mode)
			os.Exit(1)
		}

		rollupCfg := statsrollup.Config{
			BackfillMode:            mode,
			PartialHistorySinceUnix: partialUnix,
			LateEventsRetentionDays: cfg.Stats.Rollup.LateEventsRetentionDays,
			UsdPerMillionCredits:    cfg.Stats.Rollup.UsdPerMillionCredits,
			DriftThresholdRatio:     cfg.Stats.Rollup.DriftThresholdRatio,
			NightlyRebuildHourUTC:   cfg.Stats.Rollup.NightlyRebuildHourUTC,
			LateEventsLookbackHours: cfg.Stats.Rollup.LateEventsLookbackHours,
		}
		hardwareCache := statshardware.NewCache(statsPools.Rollup)
		hardwareCtx, cancelHardwareRefresh := context.WithTimeout(shutdownCtx, 2*time.Second)
		if err := hardwareCache.Refresh(hardwareCtx); err != nil {
			logger.Warn().Err(err).Msg("stats hardware cache initial refresh failed; hardware overview fields will remain zero until refresh succeeds")
		}
		cancelHardwareRefresh()
		hardwareCache.Start(shutdownCtx, func(err error) {
			logger.Warn().Err(err).Msg("stats hardware cache refresh failed; retaining previous hardware snapshot")
		})

		snapshotProvider := poolsnapshot.NewWithHardware(registry, hardwareCache)
		if intakeAggregator != nil {
			snapshotProvider = snapshotProvider.WithIntake(intakeAggregator)
		}
		var err error
		statsRollup, err = statsrollup.New(statsPools.Rollup, rollupCfg, snapshotProvider, logger.With().Str("subsystem", "stats_rollup").Logger())
		if err != nil {
			fmt.Fprintf(os.Stderr, "stats rollup: %v\n", err)
			os.Exit(1)
		}
		statsRollup.WithTickGate(newMoneySQLiteRollupGate(moneySQLiteActivity).ShouldYield)
		statsRollup.Start(shutdownCtx)
		logger.Info().Str("backfill_mode", mode).Int64("partial_history_since_unix", partialUnix).Msg("SPEC-017 stats rollup started (overview/timeseries/leaderboards/rewards_populated/nightly_rebuild)")
	}

	if statsPools != nil && statsPools.Rollup != nil {
		// SPEC-022 R-15.11: the stats billing mirror copies live credits in id
		// order, so the ledger rollup keeps every credit above the highest
		// SQLite credit id the mirror holds. stats_rollup has SELECT on the
		// mirrored table (dist/stats-billing-mirror-bootstrap.sql).
		mirrorDB := statsPools.Rollup
		billingStore.SetLedgerRollupMirrorWatermark(func(ctx context.Context) (int64, error) {
			var watermark int64
			err := mirrorDB.QueryRowContext(ctx, `SELECT COALESCE(MAX(sqlite_lrc_id), 0) FROM ledger_request_credits`).Scan(&watermark)
			return watermark, err
		})
	}

	// SPEC-MALIBU-EMISSION-LEDGER — bootstrap accrual worker (default-off).
	var rewardsRunner *rewards.Runner
	var rewardsDB *sql.DB
	if strings.TrimSpace(cfg.MalibuEmission.WriterDSN) != "" {
		var err error
		rewardsDB, err = sql.Open("postgres", cfg.MalibuEmission.WriterDSN)
		if err != nil {
			fmt.Fprintf(os.Stderr, "malibu_emission: open writer pool: %v\n", err)
			os.Exit(1)
		}
		rewardsDB.SetMaxOpenConns(4)
		rewardsDB.SetMaxIdleConns(2)
		rewardsDB.SetConnMaxLifetime(5 * time.Minute)
		defer rewardsDB.Close()
	}
	if cfg.MalibuEmission.Enabled {
		if rewardsDB == nil {
			fmt.Fprintf(os.Stderr, "malibu_emission: writer_dsn is required when enabled\n")
			os.Exit(1)
		}
		sqlitePath := strings.TrimSpace(cfg.MalibuEmission.SQLitePayoutDBPath)
		if sqlitePath == "" {
			sqlitePath = cfg.Storage.DBPath
		}
		rewardsCfg := rewards.Config{
			Enabled:                      true,
			BootstrapTickEnabled:         cfg.MalibuEmission.BootstrapTickEnabled,
			EpochEnabled:                 cfg.MalibuEmission.EpochEnabled,
			WriterDSN:                    cfg.MalibuEmission.WriterDSN,
			TickInterval:                 time.Duration(cfg.MalibuEmission.TickIntervalSeconds) * time.Second,
			UsefulWorkEnabled:            cfg.MalibuEmission.UsefulWorkEnabled,
			UsefulWorkInterval:           time.Duration(cfg.MalibuEmission.UsefulWorkIntervalSeconds) * time.Second,
			ProviderDailyCapMALIBU:       cfg.MalibuEmission.ProviderDailyCapMALIBU,
			WalletDailyCapMALIBU:         cfg.MalibuEmission.WalletDailyCapMALIBU,
			UsefulWorkMALIBUPer1KCredits: cfg.MalibuEmission.UsefulWorkMALIBUPer1KCredits,
			SQLitePayoutDBPath:           sqlitePath,
			WalletMirrorInterval:         time.Duration(cfg.MalibuEmission.WalletMirrorIntervalSeconds) * time.Second,
			UnlockEvalInterval:           time.Duration(cfg.MalibuEmission.UnlockEvalIntervalSeconds) * time.Second,
			MaxSerializableRetries:       cfg.MalibuEmission.MaxSerializableRetries,
			BaseUSDCBalanceRPCURLs:       cfg.MalibuEmission.BaseUSDCBalanceRPCURLs,
		}
		var err error
		rewardsRunner, err = rewards.New(rewardsDB, rewardsCfg, logger.With().Str("subsystem", "malibu_emission").Logger(), rewards.RunnerDeps{})
		if err != nil {
			fmt.Fprintf(os.Stderr, "malibu_emission: %v\n", err)
			os.Exit(1)
		}
	} else {
		logger.Info().Msg("malibu_emission DISABLED via config (default)")
	}
	// Round-3 ARCH r3 LOW 2 fix: defers run LIFO, so a non-signal
	// return path would call `Wait()` BEFORE the
	// `stopBackground()` registered earlier — blocking forever on
	// still-running rollup goroutines. Combining cancellation +
	// drain in one defer registered AFTER the rollup is
	// constructed guarantees cancellation always precedes Wait.
	defer func() {
		stopBackground()
		if statsRollup != nil {
			statsRollup.Wait()
		}
	}()
	// SPEC-002-R005: one measured-performance store, shared by buyer routing,
	// /poolz and the explorer, so the floor and the operator views read the
	// same routed throughput.
	perfStore := routing.NewPerfStore()
	wsOpts := []providerws.Option{providerws.WithPerfStore(perfStore)}
	var grandfatherBefore *time.Time
	if raw := strings.TrimSpace(cfg.Referrals.GrandfatherBefore); raw != "" && cfg.Referrals.RequireForRegistration {
		parsed, err := time.Parse(time.RFC3339, raw)
		if err != nil {
			logger.Fatal().Err(err).Msg("parse referral grandfather cutoff")
		}
		grandfatherBefore = &parsed
	}
	referralPolicy := auth.ReferralPolicy{
		RequireForRegistration:  cfg.Referrals.RequireForRegistration,
		EnableSocialBonus:       cfg.Referrals.EnableSocialInviteBonus,
		Campaign:                cfg.Referrals.Campaign,
		PolicyVersion:           cfg.Referrals.PolicyVersion,
		GrandfatherBefore:       grandfatherBefore,
		CurrentKeyID:            cfg.Referrals.CurrentKeyID,
		HMACKeys:                cfg.Referrals.HMACKeys,
		ProviderBaseUses:        cfg.Referrals.ProviderBaseUses,
		SocialBonusUses:         cfg.Referrals.SocialBonusUses,
		SocialBonusMaxGrants:    cfg.Referrals.SocialBonusMaxGrants,
		ChallengeTTL:            time.Duration(cfg.Referrals.ChallengeTTLS) * time.Second,
		SocialVerificationDwell: time.Duration(cfg.Referrals.SocialVerificationDwellS) * time.Second,
	}
	wsOpts = append(wsOpts, providerws.WithVersion(version))
	wsOpts = append(wsOpts, providerws.WithReferralPolicy(referralPolicy))
	wsOpts = append(wsOpts, providerws.WithAdmissionStore(admissionStore))
	wsOpts = append(wsOpts, providerws.WithModelAdmissionStore(byomOfferStore))
	wsOpts = append(wsOpts, providerws.WithModelAdmissionRouteReadStore(byomRouteReadStore))
	wsOpts = append(wsOpts, providerws.WithArtifactIdentitySets(artifactIdentitySets), providerws.WithReleaseStaging())
	if previousErr != nil {
		logger.Warn().Err(previousErr).Str("event", "artifact_identity_sets_previous_release").Msg("retained previous release feeds not loaded; its sessions keep the primary-row path only")
	}
	for _, err := range setErrs {
		logger.Warn().Err(err).Str("event", "artifact_identity_sets_previous_release").Msg("retained previous release identity set rejected; its sessions keep the primary-row path only")
	}
	wsOpts = append(wsOpts, providerws.WithModelAdmissionSubmissionsDisabled(byomSubmissionsDisabled))
	wsOpts = append(wsOpts, providerws.WithConnectionEventStore(connectionEventStore))
	wsOpts = append(wsOpts, providerws.WithConnectionEventMetrics(metricsHandle))
	if canaryStore != nil {
		wsOpts = append(wsOpts, providerws.WithCanarySanctionStore(canaryStore))
	}
	// SPEC-003 v0.8 FR-C9.1 — the token validator is always wired now,
	// even when require_provider_tokens=false, because the same store
	// is the issuance backend for self-serve provisional tokens. Pre-
	// v0.8 the conditional made `s.tokens != nil` mean "enforce
	// strictly"; v0.8 separates issuance from enforcement so the store
	// is always available for FR-C9.1 mint-on-first-admit even during
	// the settling window before the operator flips the flag.
	wsOpts = append(wsOpts, providerws.WithTokenValidator(tokenStore))
	wsOpts = append(wsOpts, providerws.WithShardGroups(shardGroupRegistry, shardGroupStore, tokenStore))
	// SPEC-003 v0.8 FR-C9.1/FR-C9.4 — separate TokenIssuer wiring for
	// minting + TOFU. Same concrete store today; the split is at the
	// interface layer (codex architect review on PR #44, interface
	// segregation MINOR).
	wsOpts = append(wsOpts, providerws.WithTokenIssuer(tokenStore))
	wsOpts = append(wsOpts, providerws.WithBootstrapTokenStore(tokenStore))
	wsOpts = append(wsOpts, providerws.WithGitHubAuthStore(tokenStore))
	// Issue #585: request, dual-control approval, one-shot consumption,
	// admission-key CAS, and recovery audit share the token store's SQLite
	// transaction boundary. Generic Postgres signature exemptions are never
	// recovery authority.
	wsOpts = append(wsOpts, providerws.WithAdmissionIdentityRecoveryAdminStore(tokenStore))
	// Issue #764 tripwire. Deliberately OUTSIDE the statsPools branch: the
	// capacity ceiling is always active, so its counter must always be wired —
	// a coordinator without a stats database must not silently lose the signal.
	wsOpts = append(wsOpts, providerws.WithCapacityOverClaimMetrics(metricsHandle))
	if statsPools != nil {
		wsOpts = append(wsOpts, providerws.WithIdlePrewarmRecorder(statsprewarm.NewRecorder(statsPools.Rollup)))
		wsOpts = append(wsOpts, providerws.WithIdlePrewarmMetrics(metricsHandle))
		wsOpts = append(wsOpts, providerws.WithModelHashMismatchMetrics(metricsHandle))
		wsOpts = append(wsOpts, providerws.WithCredentialBootstrapMetrics(metricsHandle))
	}
	if autotuneCatalog != nil {
		bridgeDeadline, err := cfg.AutotuneFeeds.ProviderAdmissionBridgeDeadlineTime()
		if err != nil {
			logger.Fatal().Err(err).Msg("parse provider catalog admission bridge deadline")
		}
		wsOpts = append(wsOpts,
			providerws.WithAutotuneCatalog(autotuneCatalog, autotuneCompatibleCatalogs...),
			providerws.WithAutotuneCatalogEnforcement(cfg.AutotuneFeeds.EnforceProviderAdmission, bridgeDeadline),
		)
		tier2CatalogID, tier2SHA256 := tier2CatalogIdentity(tier2.Default())
		catalogLog := logger.Info().
			Str("autotune_catalog_version", autotuneCatalog.Version).
			Int("autotune_compatible_previous_releases", len(autotuneCompatibleCatalogs)).
			Str("autotune_catalog_signer_key_id", autotuneCatalog.SignerKeyID).
			Str("tier2_catalog_id", tier2CatalogID).
			Str("tier2_sha256", tier2SHA256).
			Bool("autotune_provider_admission_enforced", cfg.AutotuneFeeds.EnforceProviderAdmission)
		if !cfg.AutotuneFeeds.EnforceProviderAdmission {
			catalogLog = catalogLog.
				Time("autotune_provider_admission_bridge_deadline", bridgeDeadline).
				Dur("autotune_provider_admission_bridge_remaining", time.Until(bridgeDeadline))
		}
		catalogLog.Msg("provider catalog compatibility enabled")
	}
	var onboardingStore *onboarding.PGStore
	if shouldOpenOnboardingStore(cfg.Onboarding) {
		if cfg.Onboarding.AppTrackRegisterEnabled {
			onboardingStore, err = onboarding.OpenPGStoreWithAuthPolicyDSNs(
				cfg.Onboarding.PostgresDSN,
				cfg.Onboarding.AuthPolicyRequestDSN,
				cfg.Onboarding.AuthPolicyApproveDSN,
				cfg.Onboarding.AuthPolicyCutoverDSN,
				cfg.Onboarding.HardwareTrustRequestDSN,
				cfg.Onboarding.HardwareTrustApproveDSN,
			)
		} else {
			// Keep the primary authority available to reconcile referral mints
			// created before an operator disabled the public registration route.
			onboardingStore, err = onboarding.OpenPGStore(cfg.Onboarding.PostgresDSN)
		}
		if err != nil {
			logger.Fatal().Err(err).Msg("open onboarding postgres store")
		}
		defer onboardingStore.Close()
		if err := onboardingStore.Smoke(context.Background()); err != nil {
			logger.Fatal().Err(err).Msg("onboarding postgres smoke failed")
		}
		// SPEC-033-R004: a recorder problem disables App Attest recording only
		// (the endpoints answer 503 and Macs stay on dual control); it never
		// stops the coordinator. The error text is not logged: it can quote
		// the DSN.
		if cfg.Onboarding.AppTrackRegisterEnabled && strings.TrimSpace(cfg.Onboarding.AppAttestRecordDSN) != "" {
			if err := onboardingStore.AttachAppAttestRecorder(cfg.Onboarding.AppAttestRecordDSN); err != nil {
				logger.Error().Str("event", "app_attest_recorder_unavailable").Str("reason", "open_failed").Msg("App Attest recording disabled")
			} else if err := onboardingStore.SmokeAppAttestRecorder(context.Background()); err != nil {
				onboardingStore.DetachAppAttestRecorder()
				logger.Error().Str("event", "app_attest_recorder_unavailable").Str("reason", "least_privilege_check_failed").Msg("App Attest recording disabled")
			}
		}
		if cfg.Onboarding.AppTrackRegisterEnabled {
			wsOpts = append(wsOpts, providerws.WithIdentitySignatureStore(onboardingStore))
			wsOpts = append(wsOpts, providerws.WithProviderAuthPolicyAdminStore(onboardingStore))
			wsOpts = append(wsOpts, providerws.WithHardwareTrustAdminStore(onboardingStore))
		}
		// Epic #1235 Child B: heartbeat-driven durable telemetry refresh rides
		// the same onboarding Postgres handle regardless of whether the public
		// App-track registration route is enabled — any already-onboarded
		// provider connecting over ws benefits from freshness, not just new
		// registrants.
		wsOpts = append(wsOpts, providerws.WithHardwareProfileRefresher(onboardingStore))
		wsOpts = append(wsOpts, providerws.WithAutoupdateOutcomeSink(onboardingStore))
		wsOpts = append(wsOpts, providerws.WithSupervisorEventSink(onboardingStore))
	}
	var autotuneEvidenceStore autotune.EvidenceStore
	if onboardingStore != nil && onboardingStore.DB() != nil {
		autotuneEvidenceStore = autotune.NewPGEvidenceStore(onboardingStore.DB())
		if autotuneCatalog != nil {
			wsOpts = append(wsOpts, providerws.WithAutotuneEvidenceStore(autotuneEvidenceStore))
		}
	}
	if autotuneEvidenceStore != nil && autotuneCatalog != nil {
		logger.Info().
			Str("autotune_catalog_version", autotuneCatalog.Version).
			Msg("proof-of-weights admission cap observation enabled")
	}
	if cfg.ProofOfWeights.RequireAutotuneHelloGate {
		if autotuneCatalog == nil {
			logger.Fatal().Msg("proof_of_weights.require_autotune_hello_gate requires autotune candidate catalog feeds")
		}
		if onboardingStore == nil || onboardingStore.DB() == nil {
			logger.Fatal().Msg("proof_of_weights.require_autotune_hello_gate requires onboarding postgres store")
		}
		if autotuneEvidenceStore == nil {
			autotuneEvidenceStore = autotune.NewPGEvidenceStore(onboardingStore.DB())
		}
		wsOpts = append(wsOpts, providerws.WithAutotuneHelloGate(autotuneCatalog, autotuneEvidenceStore))
		// Issue #582 FIX A/B: active-session trust enforcement (bounded
		// revalidation sweep + advisory-locked registration re-check) rides the
		// same provider_onboarding handle and is wired alongside the admission
		// trust join so it is active exactly when the hello gate is.
		wsOpts = append(wsOpts, providerws.WithProviderTrustChecker(onboardingStore))
		logger.Info().
			Str("autotune_catalog_version", autotuneCatalog.Version).
			Msg("proof-of-weights autotune hello gate enabled")
	}
	if cfg.ProofOfWeights.TelemetryDrift.Enabled {
		if autotuneCatalog == nil {
			logger.Fatal().Msg("proof_of_weights.telemetry_drift.enabled requires autotune candidate catalog feeds")
		}
		if onboardingStore == nil || onboardingStore.DB() == nil {
			logger.Fatal().Msg("proof_of_weights.telemetry_drift.enabled requires onboarding postgres store")
		}
		driftCfg, err := pow.TelemetryDriftConfigFrom(
			true,
			cfg.ProofOfWeights.TelemetryDrift.TPSRatioThreshold,
			cfg.ProofOfWeights.TelemetryDrift.TPSMinAbsolute,
			cfg.ProofOfWeights.TelemetryDrift.TPSMinRequestsWindow,
			cfg.ProofOfWeights.TelemetryDrift.HashAlertOnStatus,
			cfg.ProofOfWeights.TelemetryDrift.HashAlertOnArtifactDrift,
			cfg.ProofOfWeights.TelemetryDrift.OPoIPassRateWindow,
			cfg.ProofOfWeights.TelemetryDrift.OPoIPassRateThreshold,
			cfg.ProofOfWeights.TelemetryDrift.AlertCooldownSeconds,
			cfg.ProofOfWeights.TelemetryDrift.QuarantineMissingBenchmark,
		)
		if err != nil {
			logger.Fatal().Err(err).Msg("proof_of_weights.telemetry_drift config invalid")
		}
		if autotuneEvidenceStore == nil {
			autotuneEvidenceStore = autotune.NewPGEvidenceStore(onboardingStore.DB())
		}
		wsOpts = append(wsOpts, providerws.WithTelemetryDriftEvaluator(pow.NewEvaluator(driftCfg, autotuneCatalog, autotuneEvidenceStore)))
		logger.Info().
			Float64("tps_ratio_threshold", driftCfg.TPSRatioThreshold).
			Int("tps_min_requests_window", driftCfg.TPSMinRequestsWindow).
			Int("opoi_pass_rate_window", driftCfg.OPoIPassRateWindow).
			Bool("quarantine_missing_benchmark", driftCfg.QuarantineMissingBenchmark).
			Msg("proof-of-weights telemetry drift alerts enabled")
	}
	if cfg.Auth.RequireProviderTokens {
		logger.Info().
			Bool("allow_tokenless_provisional_bootstrap", cfg.Auth.AllowTokenlessProvisionalBootstrap).
			Msg("provider WS token validation REQUIRED (auth.require_provider_tokens=true)")
	} else {
		logger.Info().Msg("provider WS token validation NOT required (auth.require_provider_tokens=false); tokenless provisional admissions will self-mint per SPEC-003 FR-C9")
	}
	if cfg.Explorer.Enabled {
		wsOpts = append(wsOpts, providerws.WithExplorerHandler(explorer.NewHandler(cfg, billingReadDB, registry, startedAt).WithPerfStore(perfStore)))
		logger.Info().Str("path", cfg.Explorer.BindPath).Msg("operator explorer enabled")
	}
	if rewardsDB != nil {
		wsOpts = append(wsOpts, providerws.WithProviderRewardsTrustTierStore(rewards.NewTrustTierStore(rewardsDB)))
	}
	// M2-2 / ARCH-2: hand the pool emitter a non-blocking channel send
	// instead of the synchronous SQLite write. The pool already releases
	// Registry.mu before invoking the emitter (see ApplyHeartbeat), and
	// a dedicated drain goroutine performs the EmitSwap write so a
	// SQLite busy_timeout stall (~5s worst case) cannot back-pressure
	// the heartbeat handler. R-7.10.8 best-effort semantics permit
	// dropping on overflow — logged at WARN.
	//
	// Shutdown ordering (code-auditor flagged a race in the close-based
	// design): swapCh is NEVER closed. Both sender (swapEmitter) and
	// receiver (drain goroutine) coordinate via shutdownCtx.Done() so
	// late heartbeats arriving after shutdown can never panic on
	// send-on-closed-channel. Late events accumulate in the cap-64
	// buffer until full, then drop with a WARN.
	swapCh := make(chan pool.SwapEvent, 64)
	swapDrained := make(chan struct{})
	receiptRotationCh := make(chan pool.ReceiptRotationEvent, 64)
	receiptRotationDrained := make(chan struct{})
	logSwapAuditFailure := func(event pool.SwapEvent, err error) {
		loadingWindowMS := int64(0)
		if !event.LoadingStartedAt.IsZero() {
			loadingWindowMS = event.CompletedAt.Sub(event.LoadingStartedAt).Milliseconds()
		}
		logger.Warn().
			Err(err).
			Str("provider_id", event.ProviderID).
			Str("assigned_id", event.AssignedID).
			Str("from_model_id", event.FromModelID).
			Str("to_model_id", event.ToModelID).
			Str("to_model_hash", event.ToModelHash).
			Int64("loading_window_ms", loadingWindowMS).
			Str("hash_verification_result", string(event.HashVerificationResult)).
			Msg("operator_model_swap audit write failed")
	}
	go func() {
		defer close(swapDrained)
		for {
			select {
			case <-shutdownCtx.Done():
				// Drain any remaining buffered events (best-effort) and
				// return. New sends after this point hit swapEmitter's
				// own shutdownCtx guard and become silent drops.
				for {
					select {
					case event := <-swapCh:
						if err := auditStore.EmitSwap(context.Background(), event); err != nil {
							logSwapAuditFailure(event, err)
						}
					default:
						return
					}
				}
			case event := <-swapCh:
				// Use a fresh background context here so a slow audit
				// write near shutdown isn't truncated by ctx cancellation
				// — the event was already accepted into the queue.
				if err := auditStore.EmitSwap(context.Background(), event); err != nil {
					logSwapAuditFailure(event, err)
				}
			}
		}
	}()
	logReceiptRotationAuditFailure := func(event pool.ReceiptRotationEvent, err error) {
		logger.Warn().
			Err(err).
			Str("provider_id", event.ProviderID).
			Time("rotated_at", event.RotatedAt).
			Msg("receipt_rotation_detected audit write failed")
	}
	go func() {
		defer close(receiptRotationDrained)
		for {
			select {
			case <-shutdownCtx.Done():
				for {
					select {
					case event := <-receiptRotationCh:
						if err := auditStore.EmitReceiptRotation(context.Background(), event); err != nil {
							logReceiptRotationAuditFailure(event, err)
						}
					default:
						return
					}
				}
			case event := <-receiptRotationCh:
				if err := auditStore.EmitReceiptRotation(context.Background(), event); err != nil {
					logReceiptRotationAuditFailure(event, err)
				}
			}
		}
	}()
	logSwapDropped := func(event pool.SwapEvent, reason string) {
		// Symmetry with logSwapAuditFailure: a dropped event must be
		// reconstructable from the log line. Include the same identity
		// fields plus loading_window_ms so an auditor can confirm what
		// was lost.
		loadingWindowMS := int64(0)
		if !event.LoadingStartedAt.IsZero() {
			loadingWindowMS = event.CompletedAt.Sub(event.LoadingStartedAt).Milliseconds()
		}
		logger.Warn().
			Str("reason", reason).
			Str("provider_id", event.ProviderID).
			Str("assigned_id", event.AssignedID).
			Str("from_model_id", event.FromModelID).
			Str("from_model_hash", event.FromModelHash).
			Str("to_model_id", event.ToModelID).
			Str("to_model_hash", event.ToModelHash).
			Int64("loading_window_ms", loadingWindowMS).
			Str("hash_verification_result", string(event.HashVerificationResult)).
			Msg("operator_model_swap event dropped (best-effort per R-7.10.8)")
	}
	swapEmitter := func(event pool.SwapEvent) {
		// shutdownCtx.Done() check ordering: select picks randomly when
		// multiple cases are ready, so we can't both rely on it AND let
		// the buffered send race it. The double-check is cheap and the
		// inner select handles steady-state.
		if shutdownCtx.Err() != nil {
			logSwapDropped(event, "shutdown")
			return
		}
		select {
		case swapCh <- event:
		default:
			logSwapDropped(event, "queue_full_cap_64")
		}
	}
	receiptRotationEmitter := func(event pool.ReceiptRotationEvent) {
		if shutdownCtx.Err() != nil {
			logger.Warn().Str("provider_id", event.ProviderID).Str("reason", "shutdown").Msg("receipt_rotation_detected event dropped")
			return
		}
		select {
		case receiptRotationCh <- event:
		default:
			logger.Warn().Str("provider_id", event.ProviderID).Str("reason", "queue_full_cap_64").Msg("receipt_rotation_detected event dropped")
		}
	}
	wsOpts = append(wsOpts, providerws.WithRegistryOptions(
		pool.WithSwapEmitter(swapEmitter),
		pool.WithReceiptRotationEmitter(receiptRotationEmitter),
	))
	// Phase 3 observe-mode live MDA (disabled unless tier2.mdm.live_mda_enabled
	// and api_url are set). Failures here are non-fatal — auth continues.
	var liveMDAService *mdm.LiveMDAService
	if liveMDA, err := mdm.NewLiveMDAService(cfg.Tier2, registry, logger, nil); err != nil {
		logger.Error().Err(err).Msg("live MDA service init failed; continuing without live MDA")
	} else if liveMDA != nil {
		liveMDAService = liveMDA
		liveMDAService.SetTokenValidator(tokenStore)
		if mdaStore, err := mdm.OpenMDAStoreWithManualWALCheckpoint(cfg.Storage.DBPath); err != nil {
			logger.Error().Err(err).Msg("live MDA durable store open failed; continuing with in-memory only")
		} else {
			defer mdaStore.Close()
			liveMDAService.SetMDAStore(mdaStore)
			logger.Info().Str("db_path", cfg.Storage.DBPath).Msg("Phase 3 live MDA durable proof store wired")
		}
		wsOpts = append(wsOpts, providerws.WithLiveMDA(liveMDA))
		logger.Info().
			Str("api_url", cfg.Tier2.MDM.APIURL).
			Int("refresh_hours", cfg.Tier2.MDM.MDARefreshIntervalHours).
			Msg("Phase 3 live MDA service wired (observe mode)")
	}
	var relayBlindStore *relayblind.Store
	var privacyAuthority *relayblind.PrivacyAuthority
	if strings.TrimSpace(cfg.RelayBlind.SQLitePath) != "" {
		relayBlindStore, err = relayblind.OpenStore(cfg.RelayBlind.SQLitePath)
		if err != nil {
			logger.Fatal().Err(err).Msg("relay-blind durable store open failed")
		}
		defer relayBlindStore.Close()
		if recovered, err := relayBlindStore.RecoverUncertain(context.Background(), time.Now().UTC()); err != nil {
			logger.Fatal().Err(err).Msg("relay-blind recovery failed")
		} else if recovered > 0 {
			logger.Warn().Int64("recovered_requests", recovered).Msg("relay-blind uncertain executions burned during recovery")
		}
		if cfg.RelayBlind.Enabled {
			relayBlindAuthority, err := relayblind.NewAuthority(relayBlindStore, cfg.RelayBlind.IdentityPublicKeys, cfg.RelayBlind.MaxKeyRecordsPerProvider, time.Duration(cfg.RelayBlind.ReplayRetentionSeconds)*time.Second)
			if err != nil {
				logger.Fatal().Err(err).Msg("relay-blind operator pins invalid")
			}
			wsOpts = append(wsOpts, providerws.WithRelayBlindKeySink(relayBlindAuthority))
		}
		if cfg.PrivacyClass.Enabled && cfg.PrivacyClassRuntimeReady() {
			privacyAuthority, err = relayblind.NewPrivacyAuthority(relayBlindStore, cfg.PrivacyClass, cfg.RelayBlind.IdentityPublicKeys, cfg.RelayBlind.MaxKeyRecordsPerProvider, time.Duration(cfg.RelayBlind.ReplayRetentionSeconds)*time.Second)
			if err != nil {
				logger.Warn().Err(err).Str("event", "privacy_class_unavailable_at_startup").Msg("privacy class prerequisites failed; coordinator will boot and answer privacy requests with privacy_class_unavailable")
				privacyAuthority = nil
			} else {
				privacyAuthority.UseMetrics(metricsHandle)
				// SPEC-049-R033: the code-bound label needs the SPEC-033 App
				// Attest record, read through the recorder connection.
				if onboardingStore != nil && onboardingStore.AppAttestRecorderConfigured() {
					if err := privacyAuthority.UseCodeBound(relayblind.CodeBoundConfig{
						Lookup:   appAttestRecordLookup(onboardingStore),
						TeamID:   cfg.Onboarding.AppleTeamID,
						BundleID: cfg.Onboarding.BundleID,
					}); err != nil {
						logger.Warn().Str("event", "privacy_code_bound_unavailable").Str("reason", "configuration_incomplete").Msg("code-bound privacy unavailable until App Attest config is complete")
					}
				} else {
					logger.Info().Str("event", "privacy_code_bound_unavailable").Str("reason", "app_attest_record_unavailable").Msg("code-bound privacy unavailable until App Attest recorder is configured")
				}
				wsOpts = append(wsOpts, providerws.WithPrivacyAuthority(privacyAuthority))
			}
		} else if cfg.PrivacyClass.Enabled {
			logger.Warn().Str("event", "privacy_class_unavailable_at_startup").Msg("privacy class enabled by default without full runtime prerequisites; coordinator will boot and answer privacy requests with privacy_class_unavailable")
		}
	} else if cfg.PrivacyClass.Enabled {
		logger.Warn().Str("event", "privacy_class_unavailable_at_startup").Msg("privacy class enabled by default without relay_blind.sqlite_path; coordinator will boot and answer privacy requests with privacy_class_unavailable")
	}
	wsOpts = append(wsOpts, providerws.WithFleetCache(fleetCacheStore))
	wsOpts = append(wsOpts, nativeMTPCanaryBootOption(cfg.AutotuneFeeds, autotuneFeeds, logger))
	wsServer := providerws.NewServer(cfg, registry, logger, wsOpts...)
	go wsServer.RunShardGroupSweep(shutdownCtx)
	// SPEC-047-R001 v0.1.5: the SIGHUP reload's Tier-2 material is staged and
	// promoted with the release publication instead of swapped on its own.
	tier2.SetReleasePublisher(wsServer)
	if rewardsRunner != nil {
		rewardsRunner.SetConnectivity(rewards.NewPoolHeartbeatBridge(wsServer.PoolSnapshot))
		rewardsRunner.SetTrustTierObserver(rewards.TrustTierObserverFunc(func(providerID, tier string) {
			wsServer.ApplyRewardsTrustTier(providerID, tier)
		}))
		rewardsRunner.Start(shutdownCtx)
		logger.Info().Msg("SPEC-MALIBU-EMISSION-LEDGER accrual runner started")
	}
	buyerOpts := []buyer.Option{
		buyer.WithPerfStore(perfStore),
		buyer.WithVersion(version),
		buyer.WithPrivacyClassEnabled(cfg.PrivacyClass.Enabled),
		buyer.WithPreflightConfig(cfg.Routing.PreflightThresholdTokens, time.Duration(cfg.Routing.PreflightTimeoutS)*time.Second),
		buyer.WithRecoveryConfig(time.Duration(cfg.Pool.DegradedBackoffS)*time.Second, cfg.Pool.DegradedMaxRetries, cfg.Pool.DegradedProbeAfter502),
		buyer.WithBreakerConfig(cfg.Pool.BreakerFailureThreshold, time.Duration(cfg.Pool.BreakerWindowS)*time.Second),
		buyer.WithFailoverConfig(cfg.Routing.FailoverEnabled, time.Duration(cfg.Routing.FailoverTimeoutS)*time.Second),
		buyer.WithRoutingConfig(cfg.Routing),
		buyer.WithRouteSelectionMetrics(metricsHandle),
		buyer.WithTier2Config(cfg.Tier2),
		buyer.WithModelVersionFloors(cfg.CoordinatorAdvertisedVersion.PerModelRequiredBinaryVersion),
		buyer.WithLimitsConfig(cfg.Limits),
		buyer.WithTrustedProxies(mustParseTrustedProxies(cfg, logger)),
		buyer.WithOperatorKey(cfg.Auth.OperatorKey),
		buyer.WithGatewayServiceToken(cfg.Auth.GatewayServiceToken),
		buyer.WithRequireGatewayContext(cfg.Coordinator.RequireGatewayContext),
		buyer.WithRelay(wsServer.DispatchInference, time.Duration(cfg.Routing.RequestTimeoutS)*time.Second),
		buyer.WithSettlementRelay(wsServer.DispatchInferenceWithSettlement),
		buyer.WithRelayBlind(cfg.RelayBlind, relayBlindStore, wsServer.DispatchRelayBlindInference),
		buyer.WithAdmission(wsServer.Admission(), cfg.Admission.ProvisionalTierWeight),
		buyer.WithRequestLog(reqLogStore),
		buyer.WithFleetCache(fleetCacheStore, wsServer.DispatchConversationCachePurge),
		buyer.WithBilling(billingStore, cfg.Rewards),
		buyer.WithSourceEvidence(sourceEvidenceStore),
		buyer.WithBillingSnapshotID(snapshotID),
		buyer.WithRateCardUSDPerMillionCredits(cfg.Stats.Rollup.UsdPerMillionCredits),
		buyer.WithAutotuneFeeds(autotuneFeeds),
		// SPEC-047-R001 v0.1.5 / SPEC-010-R004 v1.8 across the SIGHUP
		// lifecycle: the reload stages the Tier-2 material and the admission
		// catalog; this observer, fed the exact bytes just published, rebuilds
		// one identity set per retained release and publishes EVERYTHING as one
		// release generation. A rebuild failure publishes with no
		// artifact-derived identity (fail closed) rather than leaving the
		// staged catalog unpublished.
		buyer.WithAutotuneFeedsObserver(func(feeds buyer.AutotuneFeeds, commit func()) {
			// The retained previous releases come from the configuration the
			// RELOAD loaded these feeds from (feeds.SourceConfig), never from
			// the boot-time cfg this closure captured: a SIGHUP that moves
			// the feed root, the previous target, or the keyring publishes
			// one coherent release.
			feedsCfg := cfg.AutotuneFeeds
			if feeds.SourceConfig != nil {
				feedsCfg = *feeds.SourceConfig
			}
			previous, previousErr := buyer.LoadPreviousAutotuneFeeds(feedsCfg)
			if previousErr != nil {
				logger.Warn().Err(previousErr).Str("event", "autotune_feed_sighup_reload").Msg("retained previous release feeds not loaded; its sessions keep the primary-row path only")
			}
			sets, errs := buyer.BuildArtifactIdentitySets(feeds, previous)
			for _, err := range errs {
				logger.Warn().Err(err).Str("event", "autotune_feed_sighup_reload").Msg("retained previous release identity set rejected")
			}
			if sets == nil {
				logger.Error().Str("event", "autotune_feed_sighup_reload").Msg("artifact identity set rebuild rejected; artifact-derived identity disabled until the next successful reload")
			}
			generation := wsServer.PublishArtifactIdentitySetsWith(sets, sets == nil, commit)
			logger.Info().Uint64("release_generation", generation).Int("identity_sets", len(sets)).Str("event", "autotune_feed_sighup_reload").Msg("release published")
		}),
		buyer.WithModelAdmissionStore(byomRouteReadStore),
		// SPEC-047-R001 v0.1.5: BYOM route snapshots are created by the
		// coordinator's compare-and-insert — pre/post release-generation,
		// head, binding and session-epoch checks around the insert.
		buyer.WithModelAdmissionRouteGuard(wsServer),
		buyer.WithIntakeObserver(intakeObserverFor(intakeAggregator)),
		// The excluded-account set stays at the buyer boundary; the
		// aggregator receives only the derived policy id and the count.
		buyer.WithIntakeExcludedAccounts(cfg.Stats.Intake.ExcludedAccountSet()),
		buyer.WithStreamingMetricsMaxSamples(cfg.Stats.StreamingMetrics.MaxSamples),
		buyer.WithPreflight(func(provider pool.Provider, requestID string, estimatedTokens int, timeout time.Duration) (buyer.PreflightResult, bool, error) {
			ack, ok, err := wsServer.Preflight(provider, requestID, estimatedTokens, timeout)
			return buyer.PreflightResult{Accepted: ack.Accepted, Reason: ack.Reason}, ok, err
		}),
	}
	var trustPoolStore *trustpool.Store
	var trustPoolRegistry *trustpool.Registry
	if cfg.TrustedPools.Enabled {
		var trustPoolsReady bool
		livePoolModelPricingBounds.Store(poolModelPricingBounds(cfg.TrustedPools.PoolModelPricingBounds))
		poolModelAcceptance := trustPoolModelAcceptance(currentPoolModelPricingBounds, wsServer)
		trustPoolStore, trustPoolRegistry, trustPoolsReady, err = loadTrustedPools(context.Background(), reqLogStore.DB(), cfg.TrustedPools, poolModelAcceptance, logger)
		if err != nil {
			logger.Fatal().Err(err).Msg("trusted pools durable store open failed")
		}
		if trustPoolsReady {
			// SPEC-022-R012: settlement re-derives pool_operator_attested from
			// the durable pool records only.
			billingStore.SetPoolOperatorAttestationAuthority(trustPoolStore)
			// Ledger recovery compares a route snapshot's routing-time pool
			// labels with this settlement-time view (SPEC-042-R006).
			registry := trustPoolRegistry
			billingStore.SetSettlementPoolLabelSource(func(poolID string) (uint64, string, bool) {
				snap := registry.Snapshot(poolID)
				return snap.ManifestVersion, snap.ManifestCoreDigest, snap.Exists
			})
			// SIGHUP reloads bounds and owner authority through these
			// (trusted_pools_reload.go).
			poolModelBoundsSource := currentPoolModelPricingBounds
			liveTrustPoolOwnerAuthority.Store(&trustPoolOwnerAuthority{store: trustPoolStore, registry: trustPoolRegistry})
			buyerOpts = append(
				buyerOpts,
				buyer.WithPoolMembership(trustPoolRegistry),
				buyer.WithTrustPoolStatusStore(trustPoolStore),
				buyer.WithPoolRejectionTimingFloor(cfg.TrustedPools.RejectionTimingFloor()),
				buyer.WithPoolModelPricingBounds(poolModelBoundsSource),
			)
			// SPEC-047-R011: pool-manifest admission binding and its sweep
			// (manifest acceptance, membership, and release changes).
			wsServer.SetPoolModelSource(trustPoolRegistry, poolModelBoundsSource)
			go wsServer.RunPoolManifestBindingSweep(shutdownCtx)
			trustpool.StartRefreshLoop(
				shutdownCtx,
				trustPoolStore,
				trustPoolRegistry,
				time.Duration(cfg.TrustedPools.RefreshIntervalS)*time.Second,
				func(result trustpool.RefreshResult, err error) {
					if err != nil {
						logger.Error().Err(err).Msg("trusted pools refresh failed; retaining last routeable registry")
						return
					}
					if result.Changed {
						logger.Info().
							Uint64("revision", result.Revision).
							Int("pool_count", result.PoolCount).
							Int("routeable_pool_count", result.RouteableCount).
							Msg("trusted pools routeable registry refreshed")
					}
				},
			)
		}
	} else {
		logger.Info().Msg("trusted pools disabled; coordinator will not advertise pool support")
	}
	// SPEC-022-R012.8: runs whether or not the trusted-pool feature is on,
	// because disabling it is one way to stop pool traffic before a rollback.
	startPoolSettlementExpirySweeper(shutdownCtx, billingStore, moneySQLiteActivity, logger)
	startRoutedHoldReaper(shutdownCtx, billingStore, moneySQLiteActivity, logger)
	startProviderEarningsRollupRefresher(shutdownCtx, billingStore, moneySQLiteActivity, logger)
	if privacyAuthority != nil {
		buyerOpts = append(buyerOpts, buyer.WithPrivacyAuthority(privacyAuthority))
	}
	buyerServer := buyer.NewServer(registry, logger, startedAt, buyerOpts...)
	wsServer.SetCatalogMaterialRoutingGate(buyerServer.CatalogMaterialMissingUnderEnforce)
	wsServer.SetBuyerUXConformanceStatus(buyerServer.BuyerUXConformanceStatus)
	startComputeScoring(shutdownCtx, cfg.ComputeIntegrity.Scoring, reqLogStore.DB(), wsServer, buyerServer, tokenStore, billingStore, metricsHandle, logger)
	providerAddr := listenAddress(cfg.Listen.BindAddress, cfg.Listen.ProviderPort)
	buyerAddr := listenAddress(cfg.Listen.BindAddress, cfg.Listen.BuyerPort)
	providerMux := http.NewServeMux()
	providerMux.Handle("/", wsServer.Handler())
	// The CLI derives /v1/pool/check from the coordinator WebSocket origin.
	// Split-port rigs must serve that path on the provider listener or the
	// session fail-closes before the SPEC-047-R003 hold is visible.
	providerMux.Handle("/v1/pool/check", buyerServer.Handler())
	routedBillingHandler := newRoutedBillingHandler(&cfg, billingStore, buyerServer, logger)
	if routedBillingHandler != nil {
		providerMux.Handle(routedbilling.Prefix, withMoneySQLiteActivity(routedBillingHandler, moneySQLiteActivity))
	}
	providerMux.Handle("/internal/", buyerServer.InternalHandler())
	if cfg.SourceEvidence.Enabled {
		providerMux.Handle("/admin/evidence/source-exports/coordinator-v1", sourceevidence.NewHandler(cfg.Auth.OperatorKey, sourceEvidenceProducer, cfg.SourceEvidence.MaxBodyBytes))
	}
	var trustPoolAdminReloader trustpool.CreatorAdminConfigReloader
	if cfg.TrustedPools.Enabled && trustPoolStore != nil && trustPoolRegistry != nil {
		creatorAdminCredentials, err := trustPoolCreatorAdminCredentials(cfg.TrustedPools.CreatorAdminCredentials)
		if err != nil {
			logger.Fatal().Err(err).Msg("trusted pools creator admin credential config invalid")
		}
		trustPoolAdminHandler := trustpool.NewAdminHandler(trustpool.AdminDeps{
			Store:                            trustPoolStore,
			Registry:                         trustPoolRegistry,
			OperatorKey:                      cfg.Auth.OperatorKey,
			CreatorAdminCredentials:          creatorAdminCredentials,
			CreatorAdminProviderIDs:          cfg.TrustedPools.CreatorAdminProviderIDs,
			CreatorAdminProviderDelegatedIDs: cfg.TrustedPools.CreatorAdminProviderDelegatedIDs,
			CreatorAdminBuyerAccountIDs:      cfg.TrustedPools.CreatorAdminBuyerAccountIDs,
			CreatorProviderAdmitted: func(providerID string) bool {
				return creatorProviderServingCapable(registry, providerID)
			},
			// Read through the store so a SIGHUP key rotation applies here too.
			ProviderOwnerPublicKeyForProvider: trustPoolStore.ProviderOwnerPublicKey,
			SelfServeProviderAdmitted: func(providerID string) bool {
				return creatorProviderTokenAuthenticated(registry, providerID)
			},
			GatewayServiceToken: cfg.Auth.GatewayServiceToken,
			OwnedProviderIDs: func(ctx context.Context, githubUserID int64) ([]string, error) {
				owned, err := tokenStore.ListOwnedProviders(ctx, githubUserID)
				if err != nil {
					return nil, err
				}
				ids := make([]string, 0, len(owned))
				for _, p := range owned {
					ids = append(ids, p.ProviderID)
				}
				return ids, nil
			},
			CreatorEarnings: func(ctx context.Context, q trustpool.CreatorEarningsQuery) ([]trustpool.CreatorPoolEarnings, error) {
				rows, err := billingStore.CreatorPoolEarnings(ctx, q.ProviderIDs, q.PoolIDs, q.From, q.To)
				if err != nil {
					return nil, err
				}
				out := make([]trustpool.CreatorPoolEarnings, 0, len(rows))
				for _, row := range rows {
					out = append(out, trustpool.CreatorPoolEarnings{PoolID: row.PoolID, PayableRequests: row.PayableRequests, ProviderCredits: row.ProviderCredits})
				}
				return out, nil
			},
		})
		if reloader, ok := trustPoolAdminHandler.(trustpool.CreatorAdminConfigReloader); ok {
			trustPoolAdminReloader = reloader
		}
		providerMux.Handle("/admin/trust-pools/", trustPoolAdminHandler)
		logger.Info().Msg("trusted pools operator admin route mounted at /admin/trust-pools/")
		providerMux.Handle("/creator/trust-pools/", trustPoolAdminHandler)
		logger.Info().
			Int("trusted_pools_creator_admin_credentials", len(creatorAdminCredentials)).
			Msg("trusted pools creator admin route mounted at /creator/trust-pools/")
		providerMux.Handle("/internal/creator/trust-pools/", trustPoolAdminHandler)
		logger.Info().Msg("trusted pools self-serve creator route mounted at /internal/creator/trust-pools/")
	}
	// Phase 3: MicroMDM command webhook for DeviceAttestation ingest.
	// Point MicroMDM `-command-webhook-url` here. Auth is loopback-only
	// unless tier2.mdm.command_webhook_secret is set (X-MDM-Webhook-Secret).
	if liveMDAService != nil {
		providerMux.HandleFunc("/internal/mdm/command-webhook", liveMDAService.HandleMDACommandWebhook)
		providerMux.HandleFunc("/internal/mdm/device-binding", liveMDAService.HandleInternalDeviceBinding)
		providerMux.HandleFunc("/internal/mdm/checkin-webhook", liveMDAService.HandleCheckInWebhook)
		logger.Info().Msg("Phase 3 live MDA command webhook mounted at /internal/mdm/command-webhook")
		logger.Info().Msg("Phase 3 device binding bootstrap mounted at /internal/mdm/device-binding")
		logger.Info().Msg("Phase 3 check-in SetUDID webhook mounted at /internal/mdm/checkin-webhook")
	}
	// SPEC-005 v0.4 (issue #169) — `billing.quarantine_resolution_force_void_enabled`
	// gates the §11.6 force-void endpoint at the route layer. Default
	// false: endpoint returns HTTP 404 until the operator explicitly
	// flips the flag via the existing config-reload primitive.
	// The flag is held as an atomic on billingStore; SIGHUP reload
	// calls billingStore.SetForceVoidEnabled which emits the
	// `billing_config_flag_changed` audit event on real flips.
	var idlePrewarmReader *statsprewarm.Reader
	if statsPools != nil {
		idlePrewarmReader = statsprewarm.NewReader(statsPools.Reader)
	}
	// SPEC-005 vX.Y+1 §9.5b — the `/admin/ledger/payout-ready`
	// reorg-compensation endpoint caps provider_credits at the same
	// immutable §5.2 per-payout ceiling the runner enforces
	// (payout.security.per_payout_cap_usdc_base_units). payout.security.*
	// is not live-reloaded, so the cap is threaded in as a scalar here.
	billingHandler := billingStore.HandlersWithQuarantineGatesIdlePrewarmAndPayoutCap(
		cfg.Auth.OperatorKey,
		tokenStore,
		cfg.Auth.RequireProviderTokens,
		cfg.Endpoints.ProviderEarnings.RateLimitPerMinute,
		cfg.Billing.QuarantineResolutionForceVoidEnabled,
		cfg.Billing.QuarantineResolutionForceCreditEnabled,
		idlePrewarmReader,
		cfg.Payout.Security.PerPayoutCapUSDCBaseUnits,
	)
	// #1880: the provider portal's GitHub mode reads earnings with the MP
	// session cookie of the GitHub user that owns the provider.
	if cfg.Auth.GitHubOAuth.Enabled {
		billingStore.SetProviderSessionAuthorizer(wsServer.AuthorizeProviderSessionRead)
	}
	// §11.5 launch-gate item 10 — operator-visible startup state.
	logger.Info().
		Bool("billing.quarantine_resolution_force_void_enabled", cfg.Billing.QuarantineResolutionForceVoidEnabled).
		Bool("billing.quarantine_resolution_force_credit_enabled", cfg.Billing.QuarantineResolutionForceCreditEnabled).
		Bool("billing.ceiling_restatement_enabled", cfg.Billing.CeilingRestatementEnabled).
		Bool("billing.retention.enabled", cfg.Billing.Retention.Enabled).
		Int("billing.force_credit_settlement_hold_seconds", cfg.Billing.ForceCreditSettlementHoldSeconds).
		Str("event", "spec005_v0_4_route_layer_flag_init").
		Msg("quarantine force-void route-layer flag initialized")
	providerMux.Handle("/admin/ledger/", billingHandler)
	if rewardsDB != nil {
		providerMux.Handle("/admin/trust-promotion/", rewards.TrustPromotionMux(rewards.TrustAdminDeps{
			DB:            rewardsDB,
			OperatorKeys:  cfg.Auth.OperatorKeys,
			TrustObserver: rewards.TrustTierObserverFunc(func(providerID, tier string) { wsServer.ApplyRewardsTrustTier(providerID, tier) }),
		}))
		providerMux.Handle("/admin/malibu-reward-audit", malibuRewardAuditAdminHandler(cfg, rewardsDB))
	}

	// SPEC-016 §4.1 — wire the payout package. Migrations + asserts
	// run unconditionally so a future flip of payout.enabled does
	// not require a schema migration window. §3.3 challenge/register
	// mount whenever hot_wallet_address is set (registration-only
	// when payout.enabled=false; #954 / SPEC v0.1.26). Admin payout
	// routes and the runner require payout.enabled=true.
	// Adapt billingStore to the payout.PayoutClaimer interface — the
	// concrete ClaimPayoutReady method satisfies it without modification.
	payoutAddresses, payoutMuxHandler, payoutS2, err := setupPayout(context.Background(), reqLogStore.DB(), cfg, tokenStore, billingStore, billingHandler, logger)
	if err != nil {
		fmt.Fprintf(os.Stderr, "payout: %v\n", err)
		os.Exit(1)
	}
	_ = payoutAddresses // satisfies billing.PayoutAddressReader (used by Step 4 reconcile)
	if cfg.Auth.RequireProviderTokens {
		if payoutMuxHandler != nil {
			// Mount at BOTH /providers/ (§3.3; §7.3 when fully
			// enabled) and /admin/payout/ (§6.4.1 pause/resume in
			// registration-only; full admin suite when payoutS2 is
			// wired). Per architect r1 [arch:3.2]: a single
			// /providers/ mount makes /admin/payout/* unreachable.
			providerMux.Handle("/providers/", payoutMuxHandler)
			providerMux.Handle("/admin/payout/", payoutMuxHandler)
		} else {
			providerMux.Handle("/providers/", billingHandler)
		}
	}
	// Start the runner lifecycle if Step 2 is wired.
	if payoutS2 != nil {
		payoutS2.runner.Start(shutdownCtx)
		if payoutS2.withdrawalExec != nil {
			go payoutS2.withdrawalExec.Run(shutdownCtx)
		}
		// Codex Step 3 r1 [arch:3.1] MAJOR closure: the poller
		// owns its own lifecycle via Start/Stop; shutdownCtx is
		// threaded into every poll cycle so a graceful shutdown
		// interrupts mid-RPC instead of using context.Background().
		payoutS2.reorg.Start(shutdownCtx)
		// Step 3 §4.8a + §4.8c reaper.
		if payoutS2.reaper != nil {
			payoutS2.reaper.Start(shutdownCtx)
		}
		// Step 4 §7.4 chain-balance worker.
		if payoutS2.chainWorker != nil {
			payoutS2.chainWorker.Start(shutdownCtx)
		}
		// #165 R1 architect HIGH closure: drive the chronic-outage
		// Evaluate on a window-internal cadence independent of the
		// runner ticker. RunInterval can be up to 24h per §6.5 but
		// the tracker window defaults to 10min, so per-cycle Evaluate
		// would prune samples before observing them. Run() ticks at
		// min(window/2, 1min).
		if payoutS2.chronic != nil {
			go payoutS2.chronic.Run(shutdownCtx)
		}
		// Step 4 §6.5 SIGHUP-only payout.tuning.* reload. Reading
		// the YAML on SIGHUP MUST NOT touch payout.security.* (the
		// loader is read-only on the security namespace); the
		// TuningProvider.Reload helper applies bound re-enforcement
		// AND emits payout_config_reloaded / payout_config_reload_rejected
		// per SPEC §6.5.
		go startPayoutSIGHUPListener(shutdownCtx, *configPath, *configOverlay, payoutS2.tuning, payoutS2.rpcs, logger)
	}

	// SPEC-017 v0.1.8 Step 3 — /v1/stats/* mux subtree. Mounts
	// only when stats.enabled = true. The handler stack uses
	// the stats_reader pool exclusively (no admin DSN, no
	// rollup pool). Per BUILD §2 Step 3 the same binary serves
	// both coordinator.malibu.tech/v1/stats/* and
	// stats.malibu.tech/v1/stats/*; nginx vhost config
	// (Step 4.B) routes both to this provider port.
	if statsPools != nil {
		// SPEC-017 v0.1.8 Step 4.C — Prometheus metrics. The
		// coordinator owns its own registry (not the global
		// DefaultRegisterer) so concurrent test runs don't
		// double-register. SPEC-026 adds /admin/metrics below;
		// /metrics remains as a loopback-compatible alias only.
		statsHandler := stats.NewMuxWithMetricsAndRateLimit(
			statsstore.New(statsPools.Reader),
			stats.CORSConfig{
				AccessControlMaxAgeSeconds: cfg.Stats.CORS.AccessControlMaxAgeSeconds,
				PartnerOriginAllowlist:     cfg.Stats.CORS.PartnerOriginAllowlist,
			},
			cfg.Stats.Rollup.BackfillMode,
			cfg.Stats.Rollup.PartialHistorySince,
			cfg.Stats.TrustedProxies,
			logger.With().Str("subsystem", "stats_handlers").Logger(),
			metricsHandle,
			stats.RateLimitConfig{
				MaxBuckets:   cfg.Stats.RateLimit.MaxBuckets,
				IdleTTL:      time.Duration(cfg.Stats.RateLimit.IdleTTLSeconds) * time.Second,
				PreflightRPM: cfg.Stats.RateLimit.PreflightRPM,
			},
		).WithIntake(cfg.Stats.Intake.IsEnabled(), cfg.Stats.Intake.ReaderPartnerKeyIDs).Handler()
		providerMux.Handle("/v1/stats/", statsHandler)
		providerMux.Handle("/metrics", promhttp.HandlerFor(metricsRegistry, promhttp.HandlerOpts{}))
		logger.Info().Msg("SPEC-017 stats handlers + /metrics mounted on provider port")

		// Wire rollup lag observation periodically — gauge value
		// = now - stats_components_health.generated_at per
		// component. Background goroutine; cancelled with
		// shutdownCtx.
		if statsRollup != nil {
			statsRollup.WithMetrics(metricsHandle)
			go observeRollupLag(shutdownCtx, statsPools.Reader, metricsHandle, logger)
		}
	}
	providerMux.Handle("/admin/metrics", operatorMetricsHandler(cfg.Auth.OperatorKey, metricsRegistry))
	portalBaseURL := strings.TrimSpace(cfg.Auth.GitHubOAuth.PortalBaseURL)
	providerMux.Handle("/admin/portal-sessions", auth.NewPortalSessionMintHandler(tokenStore, cfg.Auth.OperatorKey, portalBaseURL))
	providerMux.Handle("/v1/providers/owner-self-probe", auth.NewOwnerSelfProbeHandlerWithDispatcher(tokenStore, auth.NewOwnerSelfProbeGate(0, 0), buyerServer.DispatchOwnerSelfProbe))
	if customPriceStore, err := billing.NewCustomPriceStore(reqLogStore.DB()); err != nil {
		logger.Warn().Err(err).Msg("custom price store init failed")
	} else {
		providerMux.Handle("/v1/custom-prices", billing.NewCustomPricesListHandler(customPriceStore))
		providerMux.Handle("GET /v1/providers/{provider_id}/custom-price", billing.NewProviderCustomPriceHandler(customPriceStore, tokenStore))
		providerMux.Handle("PUT /v1/providers/{provider_id}/custom-price", billing.NewProviderCustomPriceHandler(customPriceStore, tokenStore))
	}

	var register http.HandlerFunc
	var hardwareEvidence http.HandlerFunc
	var appAttestChallenge, appAttestSubmit http.HandlerFunc
	registerHandler := &onboarding.Handler{
		StatsDB:                             onboardingStore,
		AuthTokenStore:                      tokenStore,
		ReferralStore:                       tokenStore,
		ReferralPolicy:                      referralPolicy,
		CoordinatorDomain:                   cfg.Onboarding.CoordinatorDomain,
		CoordinatorWSURL:                    "wss://" + cfg.Onboarding.CoordinatorDomain + "/v2/provider",
		TrustedProxies:                      mustParseTrustedProxies(cfg, logger),
		IPRateLimiter:                       onboarding.NewMemoryRateLimiter(5, time.Minute),
		CommittedRetryRateLimiter:           onboarding.NewMemoryRateLimiter(5, time.Minute),
		CommittedRetryGlobalRateLimiter:     onboarding.NewMemoryRateLimiter(60, time.Minute),
		CommittedRetrySlots:                 make(chan struct{}, 4),
		ASNRateLimiter:                      onboarding.NewMemoryRateLimiter(30, time.Minute),
		HardwareEvidenceIPRateLimiter:       onboarding.NewMemoryRateLimiter(10, time.Minute),
		HardwareEvidenceProviderRateLimiter: onboarding.NewMemoryRateLimiter(1, 10*time.Minute),
		AppAttestChallenges:                 onboarding.NewAppAttestChallengeStore(0),
		AppAttestIPRateLimiter:              onboarding.NewMemoryRateLimiter(30, time.Minute),
		AppAttestProviderRateLimiter:        onboarding.NewMemoryRateLimiter(10, time.Hour),
		AppAttestVerifier: onboarding.AppleAppAttestVerifier{
			Config: onboarding.AppAttestConfig{
				CoordinatorDomain: cfg.Onboarding.CoordinatorDomain,
				BundleID:          cfg.Onboarding.BundleID,
				TeamID:            cfg.Onboarding.AppleTeamID,
			},
		},
		Metrics: metricsHandle,
		AppAttestConfig: onboarding.AppAttestConfig{
			CoordinatorDomain: cfg.Onboarding.CoordinatorDomain,
			BundleID:          cfg.Onboarding.BundleID,
			TeamID:            cfg.Onboarding.AppleTeamID,
		},
	}
	if relayBlindStore != nil {
		registerHandler.AppAttestAttestationSink = relayBlindStore.RecordAppAttestAttestation
		registerHandler.AppAttestAttestationStored = func(ctx context.Context, providerID, keyID string) (bool, error) {
			_, _, _, ok, err := relayBlindStore.LookupAppAttestAttestation(ctx, providerID, keyID)
			return ok, err
		}
	}
	if privacyAuthority != nil {
		registerHandler.OnAppAttestRecorded = privacyAuthority.InvalidateCodeBoundKeyCache
	}
	// Pending cross-store referral mints must converge even when operators
	// disable the admission route or referral enforcement after a crash.
	startAppTrackReferralMintReconciler(shutdownCtx, registerHandler, logger)
	if cfg.Onboarding.AppTrackRegisterEnabled {
		asnResolver, err := onboarding.NewStaticASNResolver(cfg.Onboarding.ASNPrefixes)
		if err != nil {
			logger.Fatal().Err(err).Msg("onboarding ASN resolver config invalid")
		}
		registerHandler.ASNResolver = asnResolver
		register = registerHandler.HandleAppTrackRegister
		hardwareEvidence = registerHandler.HandleHardwareEvidence
		appAttestChallenge = registerHandler.HandleAppAttestChallenge
		appAttestSubmit = registerHandler.HandleAppAttestSubmit
		logger.Info().Msg("SPEC-026 app-track register route mounted on buyer port")
	}
	// Phase 2 Track P2-A: MDM enrollment profile endpoint.
	// Enabled when tier2.mdm.enrollment_base_url is configured.
	var enrollHandler http.HandlerFunc
	if cfg.Tier2.MDM.EnrollmentBaseURL != "" {
		eh := buildEnrollHandler(cfg, logger)
		// R3-H1: /v1/enroll generates profiles only — no auto-claim (pending squat).
		enrollHandler = eh.HandleEnroll
		logger.Info().
			Str("base_url", cfg.Tier2.MDM.EnrollmentBaseURL).
			Msg("MDM enrollment profile route mounted on buyer port (/v1/enroll)")
	}
	rewardAuditLimiter := rewards.NewRewardAuditLimiter(60, 4)
	var buyerHandler http.Handler = buyerHandlerWithOptionalProviderEndpoints(
		buyerServer.Handler(),
		cfg.Onboarding.AppTrackRegisterEnabled,
		register,
		hardwareEvidence,
		enrollHandler,
		providerWalletHandler(cfg, tokenStore, rewardsDB, payoutReadDB, rewards.NewPoolHeartbeatBridge(wsServer.PoolSnapshot), rewardAuditLimiter, autotuneEvidenceStore, logger),
		malibuAccrualHandler(cfg, tokenStore, rewardsDB, payoutReadDB, rewards.NewPoolHeartbeatBridge(wsServer.PoolSnapshot), autotuneEvidenceStore, logger),
		malibuRewardAuditHandler(cfg, tokenStore, rewardsDB, rewardAuditLimiter),
	)
	buyerHandler = withPortalSessionMe(buyerHandler, tokenStore)
	buyerHandler = withProviderAppAttest(buyerHandler, appAttestChallenge, appAttestSubmit)
	if liveMDAService != nil {
		buyerHandler = withMDMDeviceBinding(buyerHandler, liveMDAService.HandleDeviceBinding)
		logger.Info().Msg("Phase 3 device binding claim mounted at /v1/mdm/device-binding")
	}
	var trustedReferralProxies []netip.Prefix
	if cfg.Referrals.EnablePublicValidation || cfg.Referrals.EnableJoinLinks || cfg.Referrals.RequireForRegistration {
		trustedReferralProxies = mustParseTrustedProxies(cfg, logger)
	}
	var referralValidationHandler http.HandlerFunc
	if cfg.Referrals.EnablePublicValidation {
		referralValidation := newReferralValidationHandler(tokenStore, referralPolicy, trustedReferralProxies, cfg.Referrals.RequestAccessURL, metricsHandle)
		referralValidationHandler = referralValidation.ServeHTTP
	}
	// Public invite credentials live exclusively in the browser fragment at
	// malibu.tech/j. The coordinator exposes only body-based validation and
	// must not mount the legacy credential-bearing /j/<code> route.
	buyerHandler = withReferralValidation(buyerHandler, referralValidationHandler)
	var referralStatus, referralChallenge, referralVerify http.HandlerFunc
	if cfg.Referrals.RequireForRegistration {
		advocacy := &referralapi.AdvocacyHandler{
			Store:            tokenStore,
			Tokens:           tokenStore,
			Policy:           referralPolicy,
			PublicLimiter:    referralapi.NewBoundedLimiter(60, time.Minute, 4096),
			ProviderLimiter:  referralapi.NewBoundedLimiter(10, time.Minute, 4096),
			AuthSlots:        make(chan struct{}, 16),
			VerifySlots:      make(chan struct{}, 8),
			JoinBaseURL:      cfg.Referrals.JoinBaseURL,
			JoinLinksEnabled: cfg.Referrals.EnableJoinLinks,
			Metrics:          metricsHandle,
			SourceIP: func(r *http.Request) string {
				return onboarding.ClientIP(r, trustedReferralProxies)
			},
		}
		referralStatus = advocacy.HandleStatus
		startReferralServingReconciler(shutdownCtx, referralapi.ServingReconciler{
			Source: referralapi.SQLiteServingEvidence{Path: cfg.Storage.DBPath},
			Store:  tokenStore,
			Policy: referralPolicy,
		}, moneySQLiteActivity, logger)
		if cfg.Referrals.EnableSocialInviteBonus {
			xClient, err := referralapi.NewXAPIClient(cfg.Referrals.XAPIBearerToken, cfg.Referrals.JoinBaseURL)
			if err != nil {
				logger.Fatal().Err(err).Msg("invalid social verification configuration")
			}
			advocacy.PostVerifier = xClient
			referralChallenge = advocacy.HandleChallenge
			referralVerify = advocacy.HandleVerify
			startSocialVerificationPromotionReconciler(shutdownCtx, tokenStore, referralPolicy, xClient, moneySQLiteActivity, logger)
		}
		logger.Info().
			Bool("social_invite_bonus", cfg.Referrals.EnableSocialInviteBonus).
			Str("campaign", cfg.Referrals.Campaign).
			Msg("provider referral status endpoint mounted; mutation routes remain feature-gated")
	}
	buyerHandler = withReferralAdvocacy(buyerHandler, referralStatus, referralChallenge, referralVerify)
	buyerHandler = withStakeAllowance(buyerHandler, setupStakeAllowance(shutdownCtx, &cfg, reqLogStore.DB(), rewardsDB, billingStore, logger))
	buyerHandler = withPrepaid(shutdownCtx, buyerHandler, &cfg, billingStore, logger)
	buyerHandler = withRoutedBilling(buyerHandler, routedBillingHandler)
	buyerHandler = withAffiliateAndPayoutAccount(buyerHandler, &cfg, reqLogStore.DB(), billingStore, registry, logger)
	buyerHandler = withMoneySQLiteActivity(buyerHandler, moneySQLiteActivity)

	providerHTTP := newHTTPServer(providerAddr, providerMux)
	buyerHTTP := newHTTPServer(buyerAddr, buyerHandler)
	errs := make(chan error, 2)

	startRouteSnapshotJournalMirror(shutdownCtx, billingStore, moneySQLiteActivity, logger)
	startRouteSnapshotJournalPruner(shutdownCtx, billingStore, moneySQLiteActivity, time.Duration(cfg.Storage.RouteSnapshotJournalMirroredGraceMinutes)*time.Minute, logger)
	startSettlementAttemptOutputJournalMaterializer(shutdownCtx, billingStore, metricsHandle, cfg.Storage.AuditLogRetentionDays, logger)
	billingStore.StartNightlyReconcile(shutdownCtx, cfg.Settlement)
	billingStore.StartWeeklySettlement(shutdownCtx, cfg.Settlement)
	billingStore.StartEvidenceRetention(shutdownCtx, func(report billing.EvidenceRetentionReport, err error) {
		event := logger.Info()
		if err != nil {
			event = logger.Error().Err(err)
		}
		event.Str("event", "settlement_evidence_retention").
			Str("status", report.Status).
			Int("eligible_requests", report.EligibleRequests).
			Int("deleted_requests", report.DeletedRequests).
			Str("stop_reason", report.StopReason).
			Int("archives", report.Archives).
			Bool("backlog_drained", report.BacklogDrained).
			Int64("backlog_candidate_credits", report.BacklogCandidateCredits).
			Int64("held_requests", report.HeldRequests).
			Int64("watermark_credit_id", report.WatermarkCreditID).
			Int64("laps_completed", report.LapsCompleted).
			Int64("last_lap_eligible_requests", report.LastLapEligibleRequests).
			Int64("last_lap_overdue_requests", report.LastLapOverdueRequests).
			Str("last_lap_skipped", report.LastLapSkipSummary()).
			Str("auto_vacuum", report.AutoVacuumModes()).
			Int64("archive_id", report.ArchiveID).
			Str("archive_sha256", report.ArchiveSHA256).
			Msg("nightly settlement evidence retention finished")
	}, func(report billing.LedgerRollupReport, err error) {
		event := logger.Info()
		if err != nil {
			event = logger.Error().Err(err)
		}
		event.Str("event", "ledger_rollup").
			Str("status", report.Status).
			Str("cutoff_window_end_utc", report.CutoffWindowEndUTC).
			Int64("rollup_cursor", report.PayoutCursor).
			Int("archives", report.Archives).
			Int("rolled_requests", report.RolledRequests).
			Int64("rolled_credits", report.RolledCredits).
			Int("kept_requests", report.KeptRequests).
			Str("archive_sha256", report.ArchiveSHA256).
			Str("reason", report.Error).
			Msg("nightly ledger rollup finished")
	})
	flushSettlementReceiptAuditOutbox := startSettlementReceiptAuditOutboxDrainer(shutdownCtx, billingStore, settlementReceiptAuditStore, time.Duration(cfg.Storage.SettlementReceiptAuditOutboxDrainedRetentionHours)*time.Hour, metricsHandle, moneySQLiteActivity, logger)
	startRequestLogRetentionPruner(shutdownCtx, foldingRequestLogPruner{fold: billingStore, log: reqLogStore}, cfg.Storage.RequestLogRetentionDays, cfg.Storage.RequestLogPruneOnStartup, logger)
	startAuditLogRetentionPruner(shutdownCtx, auditStore, cfg.Storage.AuditLogRetentionDays, cfg.Storage.AuditLogPruneOnStartup, logger)
	// SPEC-002 R-7.10.2a: settlement receipt audit rows leave only through a
	// verified closed period archive (startAuditLogRotation), never by the
	// generic pruner.
	startAuditLogRotation(shutdownCtx, settlementReceiptAuditStore, auditLogRotationOptions(cfg), logger)
	startProviderConnectionEventPruner(shutdownCtx, connectionEventStore, logger)
	startAdmissionRetentionPruner(shutdownCtx, wsServer.Admission(), cfg.Admission.ProvisionalRetentionDays, logger)
	startGitHubAuthStatePruner(shutdownCtx, tokenStore, logger)
	startPayoutNoncePruner(shutdownCtx, payoutAddresses, logger)

	// The main loop owns SIGHUP before the listeners start: a coordinator that
	// answers /healthz always reloads on SIGHUP (release lanes signal only
	// then). A SIGHUP queued here is handled once boot is recorded below.
	signals := notifyCoordinatorSignals()
	bootSIGHUP.handOff()

	go func() {
		logger.Info().Str("addr", providerAddr).Msg("provider websocket server listening")
		errs <- providerHTTP.ListenAndServe()
	}()
	go func() {
		logger.Info().Str("addr", buyerAddr).Msg("buyer http server listening")
		errs <- buyerHTTP.ListenAndServe()
	}()
	startSettlementStartupScanInBackground(shutdownCtx, billingStore, cfg.Settlement, time.Now().UTC(), logger)

	// Boot init succeeded: record the content identity of the config this
	// process applied before SIGHUP handling starts.
	logger.Info().
		Str("config_path", *configPath).
		Str("config_sha256", bootConfigDigests.ConfigSHA256).
		Str("overlay_path", *configOverlay).
		Str("overlay_sha256", bootConfigDigests.OverlaySHA256).
		Str("source", "boot").
		Str("version", version).
		Str("event", "coordinator_config_applied").
		Msg("coordinator config applied")
	recordAppliedConfig(logger, "boot", *configPath, *configOverlay, bootConfigDigests, bootConfigLoadedAt, buyerServer.AppliedEconomics())
	// Stored before the reloader starts so the first SIGHUP already checks it.
	startupProductionActivation := cfg.TrustedPools.ProductionActivation
	reloadStartupTrustedPoolsProductionActivation.Store(&startupProductionActivation)
	startupManifestWitnessPath := cfg.TrustedPools.ManifestAcceptanceWitnessPath
	reloadStartupTrustedPoolsManifestWitnessPath.Store(&startupManifestWitnessPath)
	reloads := startSIGHUPReloader(signals.hup, func() {
		checkPricingRecoveryWiring(logger, filepath.Dir(*configPath))
		reloadCoordinatorConfig(*configPath, *configOverlay, cfg.Tier2, logger, wsServer, buyerServer, autotuneCatalog, autotuneEvidenceStore, trustPoolAdminReloader, billingStore)
	})

	for {
		select {
		case sig := <-signals.term:
			reloads.halt()
			timeout := 30 * time.Second
			if sig == syscall.SIGINT {
				timeout = 5 * time.Second
			}
			logger.Info().Str("signal", sig.String()).Dur("timeout", timeout).Msg("coordinator shutdown requested")
			stopBackground()
			// Stop the payout runner BEFORE WS drain so any
			// in-flight §4.3 cycle finishes cleanly and the lease
			// is released (next process can re-acquire without
			// waiting the stale window per §4.8b).
			if payoutS2 != nil {
				stopCtx, stopCancel := context.WithTimeout(context.Background(), timeout)
				payoutS2.stop(stopCtx)
				stopCancel()
			}
			wsServer.DrainAll("coordinator shutdown")
			ctx, cancel := context.WithTimeout(context.Background(), timeout)
			defer cancel()
			if err := shutdownHTTPServer(ctx, buyerHTTP, "buyer", logger); err != nil {
				exitCode = 1
			}
			if err := shutdownHTTPServer(ctx, providerHTTP, "provider", logger); err != nil {
				exitCode = 1
			}
			wsServer.CloseAllProviderSessions("coordinator shutdown")
			wsServer.WaitProviderConnections(2 * time.Second)
			wsServer.FlushConnectionEvents(2 * time.Second)
			// M2-2: wait for the swap-audit drain goroutine to finish so
			// the last few model swaps are persisted. The drain goroutine
			// exits on shutdownCtx.Done() (already cancelled by
			// stopBackground above) after flushing any buffered events.
			// We deliberately do NOT close(swapCh): a late heartbeat that
			// arrives while DrainAll is still tearing down WS handlers
			// could otherwise panic with send-on-closed-channel (the
			// 2026-06-11 code-audit caught this). The sender's emitter
			// has its own shutdownCtx guard so late sends drop silently
			// with a WARN.
			select {
			case <-swapDrained:
			case <-ctx.Done():
				logger.Warn().Msg("swap audit drain timed out at shutdown")
			}
			select {
			case <-receiptRotationDrained:
			case <-ctx.Done():
				logger.Warn().Msg("receipt rotation audit drain timed out at shutdown")
			}
			outboxFlushCtx, outboxFlushCancel := context.WithTimeout(context.Background(), 5*time.Second)
			flushSettlementReceiptAuditOutbox(outboxFlushCtx)
			outboxFlushCancel()
			if !reloads.wait(ctx) {
				logger.Warn().Str("event", "coordinator_shutdown_reload_abandoned").Msg("a SIGHUP reload was still running at the shutdown deadline; exiting without it (SQLite rolls back its uncommitted transaction)")
			}
			logger.Info().Msg("coordinator shutdown complete")
			return
		case err := <-errs:
			if err != nil && err != http.ErrServerClosed {
				logger.Fatal().Err(err).Msg("coordinator server stopped")
			}
			return
		}
	}
}

// loadPreviousAutotuneCatalog loads every release recorded by the deployer's
// root-owned retained-release pointer file (current + up to three previous).
// Each line is signature/schema verified through the same loader as the active
// feed. The set is never discovered from an unbounded directory scan.
func loadPreviousAutotuneCatalog(cfg config.AutotuneFeedsConfig) ([]*autotune.Catalog, error) {
	dirs, err := buyer.PreviousAutotuneReleaseTargets(cfg)
	if err != nil || len(dirs) == 0 {
		return nil, err
	}
	out := make([]*autotune.Catalog, 0, len(dirs))
	for _, dir := range dirs {
		root := filepath.Dir(dir)
		target := filepath.Base(dir)
		if filepath.Base(root) == "releases" {
			root = filepath.Dir(root)
			target = filepath.Join("releases", filepath.Base(dir))
		}
		previousCfg := cfg
		previousCfg.DemandRankPath = ""
		previousCfg.DemandRankSigPath = ""
		previousCfg.AutotuneCandidatesPath = filepath.Join(root, target, "autotune-candidates.json")
		previousCfg.AutotuneCandidatesSigPath = previousCfg.AutotuneCandidatesPath + ".sig"
		feeds, err := buyer.LoadPreviousAutotuneCandidateFeed(previousCfg)
		if err != nil {
			return nil, fmt.Errorf("verify %s: %w", target, err)
		}
		previous, err := autotune.ParseCatalog(feeds.AutotuneCandidatesJSON)
		if err != nil {
			return nil, fmt.Errorf("parse %s: %w", target, err)
		}
		previous.SignerKeyID = feeds.AutotuneCandidatesVerification.KeyID
		out = append(out, previous)
	}
	return out, nil
}

// loadCompatibleAutotuneCatalogs is the previous-target window (up to three
// deployer-recorded releases), leftover same-id freshness restamps that still
// sit under releases/, and the operator-retained row-continuity evidence list.
// Previous-target stays fail-closed. Restamp leftovers and row-continuity
// releases skip unverified dirs so a stale entry cannot block boot; a skipped
// release simply admits nobody.
func loadCompatibleAutotuneCatalogs(cfg config.AutotuneFeedsConfig, current *autotune.Catalog) ([]*autotune.Catalog, error) {
	previous, err := loadPreviousAutotuneCatalog(cfg)
	if err != nil {
		return nil, err
	}
	compatible := append(previous, loadSameVersionRestampCatalogs(cfg, current)...)
	rowContinuity, err := loadRowContinuityAutotuneCatalogs(cfg, current, compatible)
	if err != nil {
		return nil, err
	}
	return append(compatible, rowContinuity...), nil
}

// loadRowContinuityAutotuneCatalogs loads `.row-continuity-target`
// (SPEC-023-R010 A-side evidence): each listed release is signature-verified
// against the configured keyring through the same loader as previous-target,
// tombstoned IDs are dropped by the target reader, and the result is marked
// RowContinuityOnly so admission applies the row identity + PolicyEquivalent
// rule and records "row_continuity". A release whose version is already the
// active one or already retained by another source is skipped, so this list
// never changes how an existing window entry is admitted.
func loadRowContinuityAutotuneCatalogs(cfg config.AutotuneFeedsConfig, current *autotune.Catalog, retained []*autotune.Catalog) ([]*autotune.Catalog, error) {
	dirs, err := buyer.RowContinuityAutotuneReleaseTargets(cfg)
	if err != nil || len(dirs) == 0 {
		return nil, err
	}
	known := make(map[string]struct{}, len(retained)+1)
	if current != nil {
		known[current.Version] = struct{}{}
	}
	for _, catalog := range retained {
		if catalog != nil {
			known[catalog.Version] = struct{}{}
		}
	}
	out := make([]*autotune.Catalog, 0, len(dirs))
	for _, dir := range dirs {
		target := filepath.Join("releases", filepath.Base(dir))
		releaseCfg := cfg
		releaseCfg.DemandRankPath = ""
		releaseCfg.DemandRankSigPath = ""
		releaseCfg.AutotuneCandidatesPath = filepath.Join(dir, "autotune-candidates.json")
		releaseCfg.AutotuneCandidatesSigPath = releaseCfg.AutotuneCandidatesPath + ".sig"
		feeds, err := buyer.LoadPreviousAutotuneCandidateFeed(releaseCfg)
		if err != nil {
			fmt.Fprintf(os.Stderr, "autotune row-continuity catalog %s: %v\n", target, err)
			continue
		}
		catalog, err := autotune.ParseCatalog(feeds.AutotuneCandidatesJSON)
		if err != nil {
			fmt.Fprintf(os.Stderr, "autotune row-continuity catalog %s: %v\n", target, err)
			continue
		}
		if _, dup := known[catalog.Version]; dup || autotune.IsPermanentlyRejectedReleaseID(catalog.Version) {
			continue
		}
		known[catalog.Version] = struct{}{}
		catalog.SignerKeyID = feeds.AutotuneCandidatesVerification.KeyID
		catalog.RowContinuityOnly = true
		out = append(out, catalog)
	}
	return out, nil
}

var maxSameVersionRestampCatalogs = 16

// loadSameVersionRestampCatalogs loads signed candidate catalogs whose directory
// name is current.Version + "-" + sha16. That is the renew-script restamp
// layout. It is not a walk of arbitrary historical releases. The cap counts
// matching candidate dirs examined, including verify failures, so a pile of
// stale stamps cannot force an unbounded scan. Same-version leftovers must
// also keep the active catalog's signer; another trusted key is not a restamp.
func loadSameVersionRestampCatalogs(cfg config.AutotuneFeedsConfig, current *autotune.Catalog) []*autotune.Catalog {
	root, _ := buyer.AutotuneReleaseRoot(cfg)
	if current == nil || strings.TrimSpace(current.Version) == "" || cfg.AutotuneCandidatesPath == "" || root == "" {
		return nil
	}
	releases := filepath.Join(root, "releases")
	entries, err := os.ReadDir(releases)
	if err != nil {
		return nil
	}
	prefix := current.Version + "-"
	out := make([]*autotune.Catalog, 0, 4)
	examined := 0
	for _, entry := range entries {
		if !entry.IsDir() || !isSameVersionRestampDir(entry.Name(), prefix) {
			continue
		}
		if examined >= maxSameVersionRestampCatalogs {
			break
		}
		examined++
		target := filepath.Join("releases", entry.Name())
		restampCfg := cfg
		restampCfg.DemandRankPath = ""
		restampCfg.DemandRankSigPath = ""
		restampCfg.AutotuneCandidatesPath = filepath.Join(releases, entry.Name(), "autotune-candidates.json")
		restampCfg.AutotuneCandidatesSigPath = restampCfg.AutotuneCandidatesPath + ".sig"
		feeds, err := buyer.LoadPreviousAutotuneCandidateFeed(restampCfg)
		if err != nil {
			fmt.Fprintf(os.Stderr, "autotune restamp catalog %s: %v\n", target, err)
			continue
		}
		catalog, err := autotune.ParseCatalog(feeds.AutotuneCandidatesJSON)
		if err != nil {
			fmt.Fprintf(os.Stderr, "autotune restamp catalog %s: %v\n", target, err)
			continue
		}
		catalog.SignerKeyID = feeds.AutotuneCandidatesVerification.KeyID
		if catalog.Version != current.Version ||
			strings.EqualFold(catalog.SHA256, current.SHA256) ||
			catalog.SignerKeyID != current.SignerKeyID {
			continue
		}
		out = append(out, catalog)
	}
	return out
}

func isSameVersionRestampDir(name, prefix string) bool {
	if !strings.HasPrefix(name, prefix) {
		return false
	}
	suffix := name[len(prefix):]
	if len(suffix) != 16 {
		return false
	}
	for i := 0; i < len(suffix); i++ {
		c := suffix[i]
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
			return false
		}
	}
	return true
}

// loadAutotuneCatalogForReload re-loads and verifies the signed autotune feed
// set the same way boot does (main), for the SIGHUP hot-reload (#1268). It
// returns the served feed bytes, the parsed active catalog, and the compatible
// previous catalogs, or an error — the caller keeps the prior catalog on any
// error (fail-closed), so a bad feed can never be swapped in.
// nativeMTPCanaryBootOption binds the boot canary bank to the served feed
// snapshot (SPEC-031-R033): the live release's served self-test bank and the
// banks of the retained compatible-previous releases, newest first, so a
// restart neither trusts a bank other than the one providers fetch nor drops
// the bank of a retained previous release.
func nativeMTPCanaryBootOption(cfg config.AutotuneFeedsConfig, feeds buyer.AutotuneFeeds, logger zerolog.Logger) providerws.Option {
	current := providerws.NativeMTPCanaryServedBank{
		ReleaseID: feeds.NativeMTP.ReleaseID,
		BankJSON:  feeds.NativeMTP.SelftestBankJSON,
		BankSig:   feeds.NativeMTP.SelftestBankSig,
	}
	previousFeeds, errs := buyer.LoadPreviousNativeMTPFeeds(cfg)
	for _, err := range errs {
		logger.Warn().Err(err).Msg("retained previous release native-MTP set not loaded; the canary holds no bank for it")
	}
	previous := make([]providerws.NativeMTPCanaryServedBank, 0, len(previousFeeds))
	for _, f := range previousFeeds {
		previous = append(previous, providerws.NativeMTPCanaryServedBank{ReleaseID: f.ReleaseID, BankJSON: f.SelftestBankJSON, BankSig: f.SelftestBankSig})
	}
	return providerws.WithNativeMTPCanaryServedBanks(current, previous)
}

// loadBootAutotuneFeeds loads the feeds at coordinator boot. A rejected
// signed release manifest (SPEC-023 §3.8) is logged and treated as absent so
// the coordinator still boots and serves the per-feed sidecars; every other
// feed error stays fatal. The release dry-load and the SIGHUP reload use
// loadAutotuneCatalogForReload, which rejects a bad manifest.
func loadBootAutotuneFeeds(cfg config.AutotuneFeedsConfig, logger zerolog.Logger) (buyer.AutotuneFeeds, error) {
	return buyer.LoadAutotuneFeeds(cfg, buyer.DropRejectedReleaseManifest(func(rejected *buyer.ReleaseManifestError) {
		logger.Error().Err(rejected).Msg("signed release manifest rejected at boot; /v1/catalog-release answers 404 and CLIs use per-feed sidecars; every SIGHUP reload of this release stays rejected until the release manifest is fixed")
	}))
}

func loadAutotuneCatalogForReload(cfg config.AutotuneFeedsConfig) (buyer.AutotuneFeeds, *autotune.Catalog, []*autotune.Catalog, error) {
	feeds, err := buyer.LoadAutotuneFeeds(cfg)
	if err != nil {
		return buyer.AutotuneFeeds{}, nil, nil, err
	}
	if len(feeds.AutotuneCandidatesJSON) == 0 {
		return buyer.AutotuneFeeds{}, nil, nil, fmt.Errorf("autotune candidate catalog missing after reload")
	}
	catalog, err := autotune.ParseCatalog(feeds.AutotuneCandidatesJSON)
	if err != nil {
		return buyer.AutotuneFeeds{}, nil, nil, fmt.Errorf("autotune candidate catalog: %w", err)
	}
	if autotune.IsPermanentlyRejectedReleaseID(catalog.Version) {
		return buyer.AutotuneFeeds{}, nil, nil, fmt.Errorf("autotune candidate catalog: release ID %q is permanently rejected", catalog.Version)
	}
	catalog.SignerKeyID = feeds.AutotuneCandidatesVerification.KeyID
	compatible, err := loadCompatibleAutotuneCatalogs(cfg, catalog)
	if err != nil {
		return buyer.AutotuneFeeds{}, nil, nil, fmt.Errorf("autotune previous catalog: %w", err)
	}
	return feeds, catalog, compatible, nil
}

type requestLogPruner interface {
	PruneBefore(context.Context, time.Time) (int64, error)
}

type settlementStartupScanner interface {
	StartStartupScan(context.Context, config.SettlementConfig, time.Time) error
}

type settlementReceiptAuditOutboxDrainer interface {
	DrainSettlementReceiptAuditOutbox(context.Context, billing.SettlementReceiptAuditSink, int) (billing.SettlementReceiptAuditOutboxDrainResult, error)
	PruneSettlementReceiptAuditOutbox(context.Context, time.Time, int) (int64, error)
	SettlementReceiptAuditOutboxStats(context.Context) (billing.SettlementReceiptAuditOutboxStats, error)
}

type routeSnapshotJournalMirror interface {
	MirrorPendingRouteSnapshots(context.Context, int) (int, error)
}

type routeSnapshotJournalPruner interface {
	PruneMirroredRouteSnapshotJournal(context.Context, billing.RouteSnapshotJournalPruneOptions) (billing.RouteSnapshotJournalPruneResult, error)
}

// routeSnapshotJournalPrunerConfig bounds the SPEC-022 R-15.10 journal
// pruner: one bounded run per Interval, yielding to buyer traffic like the
// mirror, with short journal transactions and a pause between batches.
type routeSnapshotJournalPrunerConfig struct {
	Interval    time.Duration
	Timeout     time.Duration
	Batch       int
	BatchPause  time.Duration
	MaxBatches  int
	MinIdle     time.Duration
	MaxDeferral time.Duration
}

type settlementAttemptOutputJournalMaterializer interface {
	MaterializePendingSettlementAttemptOutputs(context.Context, int) (billing.SettlementAttemptOutputMaterializationResult, error)
	SettlementAttemptOutputJournalStats(context.Context) (billing.SettlementAttemptOutputJournalStats, error)
	PruneSettlementAttemptOutputJournal(context.Context, time.Time, int) (int64, error)
}

type settlementAttemptOutputJournalObserver interface {
	ObserveSettlementAttemptOutputJournal(int64, int64, int64, time.Duration)
	IncSettlementAttemptOutputJournalMaterialize(string)
	AddSettlementAttemptOutputJournalRows(string, int64)
}

type routeSnapshotJournalMirrorConfig struct {
	Interval    time.Duration
	Timeout     time.Duration
	Batch       int
	MaxBatches  int
	MinIdle     time.Duration
	MaxDeferral time.Duration
}

type settlementAttemptOutputJournalMaterializerConfig struct {
	Interval       time.Duration
	Timeout        time.Duration
	StatsInterval  time.Duration
	StatsTimeout   time.Duration
	Batch          int
	StartupBatches int
	Retention      time.Duration
	PruneInterval  time.Duration
	PruneTimeout   time.Duration
	PruneLimit     int
}

type settlementReceiptAuditOutboxObserver interface {
	ObserveSettlementReceiptAuditOutbox(int64, int64, int64, time.Duration)
	ObserveSettlementReceiptAuditOutboxStatsHealth(bool, time.Duration)
	IncSettlementReceiptAuditOutboxDrain(string)
	AddSettlementReceiptAuditOutboxRows(string, int64)
}

type settlementReceiptAuditOutboxDrainerConfig struct {
	BatchLimit          int
	CatchupBatches      int
	PruneLimit          int
	PruneMaxBatches     int
	PruneTimeout        time.Duration // wall-clock budget for one tick's prune batches
	PruneBatchPause     time.Duration
	DrainInterval       time.Duration
	MaintenanceInterval time.Duration
	DrainTimeout        time.Duration
	StatsTimeout        time.Duration
}

const (
	moneySQLiteCheckpointPollInterval   = 30 * time.Second
	moneySQLiteCheckpointIdleInterval   = 30 * time.Second
	moneySQLiteMaintenanceMinIdle       = 10 * time.Second
	moneySQLiteMaintenanceMaxDeferral   = 2 * time.Minute
	moneySQLiteCheckpointMinTimeout     = 15 * time.Second
	moneySQLiteCheckpointMaxTimeout     = 5 * time.Minute
	moneySQLiteCheckpointBytesPerSecond = 32 << 20
	// A checkpoint may spend longer copying a large WAL, but it must never
	// wait on SQLite locks longer than a buyer money-path write can tolerate.
	// TRUNCATE returns a busy result and retries on a later idle poll instead
	// of holding the writer lock through the six-second buyer write budget.
	moneySQLiteCheckpointBusyTimeout = 100 * time.Millisecond
	settlementStartupScanTimeout     = 30 * time.Second
	routeSnapshotSQLiteMaxOpenConns  = 4
	// SQLite has one writer. Keep the pre-dispatch journal on one connection so
	// concurrent buyer requests queue in database/sql instead of competing for
	// the writer lock until their route-snapshot deadlines expire. The primary
	// mirror keeps its c4-sized pool because its writes are best-effort here.
	routeSnapshotJournalSQLiteMaxOpenConns = 1
	routeSnapshotSQLiteBusyTimeout         = 500 * time.Millisecond
	routeSnapshotJournalMirrorInterval     = 250 * time.Millisecond
	routeSnapshotJournalMirrorTimeout      = 2 * time.Second
	routeSnapshotJournalMirrorBatch        = 100
	settlementAttemptOutputJournalInterval = 250 * time.Millisecond
	settlementAttemptOutputJournalTimeout  = 200 * time.Millisecond
	settlementAttemptOutputJournalBatch    = 50
	moneySQLiteWALCheckpointComponent      = "wal_checkpoint"
	routeSnapshotJournalWALComponent       = "route_snapshot_journal"
)

func defaultRouteSnapshotJournalMirrorConfig() routeSnapshotJournalMirrorConfig {
	return routeSnapshotJournalMirrorConfig{
		Interval:    routeSnapshotJournalMirrorInterval,
		Timeout:     routeSnapshotJournalMirrorTimeout,
		Batch:       routeSnapshotJournalMirrorBatch,
		MaxBatches:  5,
		MinIdle:     moneySQLiteMaintenanceMinIdle,
		MaxDeferral: moneySQLiteMaintenanceMaxDeferral,
	}
}

func defaultRouteSnapshotJournalPrunerConfig() routeSnapshotJournalPrunerConfig {
	return routeSnapshotJournalPrunerConfig{
		Interval: time.Minute,
		Timeout:  2 * time.Minute,
		// Small batches keep each hold of the journal's single connection
		// short; 100 batches still clear several times the arrival rate.
		Batch:       100,
		BatchPause:  50 * time.Millisecond,
		MaxBatches:  100,
		MinIdle:     moneySQLiteMaintenanceMinIdle,
		MaxDeferral: moneySQLiteMaintenanceMaxDeferral,
	}
}

func defaultSettlementAttemptOutputJournalMaterializerConfig(retentionDays int) settlementAttemptOutputJournalMaterializerConfig {
	if retentionDays <= 0 {
		retentionDays = 30
	}
	return settlementAttemptOutputJournalMaterializerConfig{
		Interval:       settlementAttemptOutputJournalInterval,
		Timeout:        settlementAttemptOutputJournalTimeout,
		StatsInterval:  30 * time.Second,
		StatsTimeout:   time.Second,
		Batch:          settlementAttemptOutputJournalBatch,
		StartupBatches: 5,
		Retention:      time.Duration(retentionDays) * 24 * time.Hour,
		PruneInterval:  15 * time.Second,
		PruneTimeout:   2 * time.Second,
		PruneLimit:     1000,
	}
}

func routeSnapshotJournalDBPath(dbPath string) string {
	if strings.TrimSpace(dbPath) == "" || dbPath == ":memory:" {
		return dbPath
	}
	return dbPath + ".route-snapshots"
}

type moneySQLiteWALCheckpointerConfig struct {
	PollInterval   time.Duration
	IdleInterval   time.Duration
	MinTimeout     time.Duration
	MaxTimeout     time.Duration
	BusyTimeout    time.Duration
	BytesPerSecond int64
	DBPath         string
	Component      string
}

func defaultMoneySQLiteWALCheckpointerConfig(dbPath string) moneySQLiteWALCheckpointerConfig {
	return moneySQLiteWALCheckpointerConfig{
		PollInterval:   moneySQLiteCheckpointPollInterval,
		IdleInterval:   moneySQLiteCheckpointIdleInterval,
		MinTimeout:     moneySQLiteCheckpointMinTimeout,
		MaxTimeout:     moneySQLiteCheckpointMaxTimeout,
		BusyTimeout:    moneySQLiteCheckpointBusyTimeout,
		BytesPerSecond: moneySQLiteCheckpointBytesPerSecond,
		DBPath:         dbPath,
		Component:      moneySQLiteWALCheckpointComponent,
	}
}

func routeSnapshotJournalWALCheckpointerConfig(dbPath string) moneySQLiteWALCheckpointerConfig {
	cfg := defaultMoneySQLiteWALCheckpointerConfig(dbPath)
	cfg.Component = routeSnapshotJournalWALComponent
	return cfg
}

func defaultSettlementReceiptAuditOutboxDrainerConfig() settlementReceiptAuditOutboxDrainerConfig {
	return settlementReceiptAuditOutboxDrainerConfig{
		BatchLimit:     20,
		CatchupBatches: 1,
		PruneLimit:     500,
		// 20 batches of 500 every 30s is about 330 rows/s, well above the
		// receipt-event arrival rate the drain is paced for.
		PruneMaxBatches:     20,
		PruneTimeout:        time.Second,
		PruneBatchPause:     10 * time.Millisecond,
		DrainInterval:       250 * time.Millisecond,
		MaintenanceInterval: 30 * time.Second,
		DrainTimeout:        200 * time.Millisecond,
		StatsTimeout:        time.Second,
	}
}

type moneySQLiteActivity struct {
	lastUnixNano atomic.Int64
	inFlight     atomic.Int64
}

func newMoneySQLiteActivity(now time.Time) *moneySQLiteActivity {
	a := &moneySQLiteActivity{}
	a.Mark(now)
	return a
}

func (a *moneySQLiteActivity) Mark(now time.Time) {
	if a == nil {
		return
	}
	a.lastUnixNano.Store(now.UnixNano())
}

func (a *moneySQLiteActivity) Begin(now time.Time) {
	if a == nil {
		return
	}
	a.inFlight.Add(1)
	a.Mark(now)
}

func (a *moneySQLiteActivity) End(now time.Time) {
	if a == nil {
		return
	}
	a.Mark(now)
	a.inFlight.Add(-1)
}

func (a *moneySQLiteActivity) IdleFor(now time.Time) time.Duration {
	if a == nil {
		return 0
	}
	if a.inFlight.Load() > 0 {
		return 0
	}
	last := a.lastUnixNano.Load()
	if last <= 0 {
		return 0
	}
	return now.Sub(time.Unix(0, last))
}

type moneySQLiteMaintenanceAttemptState struct {
	lastAttemptUnixNano atomic.Int64
}

func newMoneySQLiteMaintenanceAttemptState(now time.Time) *moneySQLiteMaintenanceAttemptState {
	s := &moneySQLiteMaintenanceAttemptState{}
	s.MarkAttempt(now)
	return s
}

func (s *moneySQLiteMaintenanceAttemptState) MarkAttempt(now time.Time) {
	if s == nil {
		return
	}
	s.lastAttemptUnixNano.Store(now.UnixNano())
}

func shouldYieldMoneySQLiteMaintenance(idle moneySQLiteIdleTracker, minIdle time.Duration, attempts *moneySQLiteMaintenanceAttemptState, maxDeferral time.Duration, now time.Time) bool {
	if idle == nil || minIdle <= 0 {
		return false
	}
	if idle.IdleFor(now) >= minIdle {
		return false
	}
	if attempts == nil || maxDeferral <= 0 {
		return false
	}
	lastAttempt := attempts.lastAttemptUnixNano.Load()
	if lastAttempt <= 0 {
		return false
	}
	return now.Sub(time.Unix(0, lastAttempt)) < maxDeferral
}

type moneySQLiteRollupGate struct {
	idle     moneySQLiteIdleTracker
	attempts sync.Map
}

func newMoneySQLiteRollupGate(idle moneySQLiteIdleTracker) *moneySQLiteRollupGate {
	return &moneySQLiteRollupGate{idle: idle}
}

func (g *moneySQLiteRollupGate) ShouldYield(job string, now time.Time) bool {
	if g == nil {
		return false
	}
	if job == "" {
		job = "unknown"
	}
	value, _ := g.attempts.LoadOrStore(job, newMoneySQLiteMaintenanceAttemptState(now))
	attempts, ok := value.(*moneySQLiteMaintenanceAttemptState)
	if !ok {
		return false
	}
	if shouldYieldMoneySQLiteMaintenance(g.idle, moneySQLiteMaintenanceMinIdle, attempts, moneySQLiteMaintenanceMaxDeferral, now) {
		return true
	}
	attempts.MarkAttempt(now)
	return false
}

func withMoneySQLiteActivity(next http.Handler, activity *moneySQLiteActivity) http.Handler {
	if next == nil || activity == nil {
		return next
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		activity.Begin(time.Now())
		defer func() { activity.End(time.Now()) }()
		next.ServeHTTP(w, r)
	})
}

type moneySQLiteIdleTracker interface {
	IdleFor(time.Time) time.Duration
}

func startMoneySQLiteWALCheckpointer(ctx context.Context, db *sql.DB, observer sqliteutil.WALObserver, logger zerolog.Logger, idle moneySQLiteIdleTracker, dbPath string) {
	startMoneySQLiteWALCheckpointerWithConfig(ctx, db, observer, logger, idle, defaultMoneySQLiteWALCheckpointerConfig(dbPath))
}

func startRouteSnapshotJournalWALCheckpointer(ctx context.Context, db *sql.DB, observer sqliteutil.WALObserver, logger zerolog.Logger, idle moneySQLiteIdleTracker, dbPath string) {
	startMoneySQLiteWALCheckpointerWithConfig(ctx, db, observer, logger, idle, routeSnapshotJournalWALCheckpointerConfig(dbPath))
}

func startMoneySQLiteWALCheckpointerWithConfig(ctx context.Context, db *sql.DB, observer sqliteutil.WALObserver, logger zerolog.Logger, idle moneySQLiteIdleTracker, cfg moneySQLiteWALCheckpointerConfig) {
	if db == nil {
		return
	}
	if cfg.Component == "" {
		cfg.Component = moneySQLiteWALCheckpointComponent
	}
	if cfg.PollInterval <= 0 || cfg.IdleInterval <= 0 || cfg.MinTimeout <= 0 || cfg.MaxTimeout <= 0 || cfg.BusyTimeout <= 0 || cfg.BytesPerSecond <= 0 {
		return
	}
	go func() {
		ticker := time.NewTicker(cfg.PollInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				runMoneySQLiteWALCheckpoint(ctx, db, observer, logger, idle, cfg)
			}
		}
	}()
}

func moneySQLiteCheckpointTimeout(walBytes int64, cfg moneySQLiteWALCheckpointerConfig) time.Duration {
	minTimeout := cfg.MinTimeout
	maxTimeout := cfg.MaxTimeout
	if maxTimeout < minTimeout {
		maxTimeout = minTimeout
	}
	if walBytes <= 0 || cfg.BytesPerSecond <= 0 {
		return minTimeout
	}
	maxSeconds := int64(maxTimeout / time.Second)
	if maxSeconds <= 0 {
		return minTimeout
	}
	if walBytes/cfg.BytesPerSecond >= maxSeconds {
		return maxTimeout
	}
	timeout := time.Duration(walBytes/cfg.BytesPerSecond)*time.Second +
		time.Duration(walBytes%cfg.BytesPerSecond)*time.Second/time.Duration(cfg.BytesPerSecond)
	if timeout < minTimeout {
		return minTimeout
	}
	if timeout > maxTimeout {
		return maxTimeout
	}
	return timeout
}

func moneySQLiteCheckpointDecision(idle, idleInterval time.Duration, walBytes int64, cfg moneySQLiteWALCheckpointerConfig) (sqliteutil.WALCheckpointMode, time.Duration) {
	mode := sqliteutil.WALCheckpointPassive
	if idleInterval > 0 && idle >= idleInterval {
		mode = sqliteutil.WALCheckpointTruncate
	}
	return mode, moneySQLiteCheckpointTimeout(walBytes, cfg)
}

func runMoneySQLiteWALCheckpoint(ctx context.Context, db *sql.DB, observer sqliteutil.WALObserver, logger zerolog.Logger, idle moneySQLiteIdleTracker, cfg moneySQLiteWALCheckpointerConfig) {
	if cfg.Component == "" {
		cfg.Component = moneySQLiteWALCheckpointComponent
	}
	idleFor := time.Duration(0)
	if idle != nil {
		idleFor = idle.IdleFor(time.Now())
	}
	walBytes := sqliteutil.WALFileSize(cfg.DBPath)
	mode, timeout := moneySQLiteCheckpointDecision(idleFor, cfg.IdleInterval, walBytes, cfg)
	if timeout <= 0 {
		return
	}
	if err := sqliteutil.SetBusyTimeout(ctx, db, cfg.BusyTimeout); err != nil {
		logger.Warn().Err(err).Int64("wal_bytes", walBytes).Msg("money sqlite WAL busy_timeout failed")
		return
	}
	deadline := time.Now().Add(timeout)
	checkpointCtx, cancel := context.WithDeadline(ctx, deadline)
	defer cancel()
	result, err := sqliteutil.RunWALCheckpointMode(checkpointCtx, db, cfg.Component, observer, sqliteutil.WALCheckpointPassive)
	if err != nil {
		logger.Warn().Err(err).Str("mode", string(sqliteutil.WALCheckpointPassive)).Int64("wal_bytes", walBytes).Msg("money sqlite WAL checkpoint failed")
		return
	}
	// PASSIVE performs the potentially large copy without excluding buyer
	// writers. TRUNCATE is only an idle, zero-copy cleanup after PASSIVE has
	// copied every frame. Recheck activity after PASSIVE so a buyer that arrived
	// during the copy wins over WAL file shrinking.
	if mode != sqliteutil.WALCheckpointTruncate || result.Busy != 0 || result.LogPages != result.CheckpointedPages {
		return
	}
	if idle != nil && idle.IdleFor(time.Now()) < cfg.IdleInterval {
		return
	}
	remaining := time.Until(deadline)
	if remaining <= 0 {
		return
	}
	truncateCtx, truncateCancel := context.WithTimeout(ctx, remaining)
	defer truncateCancel()
	if _, err := sqliteutil.RunWALCheckpointMode(truncateCtx, db, cfg.Component, observer, sqliteutil.WALCheckpointTruncate); err != nil {
		logger.Warn().Err(err).Str("mode", string(sqliteutil.WALCheckpointTruncate)).Int64("wal_bytes", walBytes).Msg("money sqlite WAL checkpoint failed")
	}
}

func startSettlementStartupScan(ctx context.Context, scanner settlementStartupScanner, settlement config.SettlementConfig, now time.Time, logger zerolog.Logger) {
	if scanner == nil {
		return
	}
	started := time.Now()
	if err := scanner.StartStartupScan(ctx, settlement, now); err != nil {
		logger.Warn().Err(err).Dur("duration", time.Since(started)).Msg("billing startup scan failed")
		return
	}
	logger.Info().Dur("duration", time.Since(started)).Msg("billing startup scan completed")
}

func startSettlementStartupScanInBackground(ctx context.Context, scanner settlementStartupScanner, settlement config.SettlementConfig, now time.Time, logger zerolog.Logger) {
	if scanner == nil {
		return
	}
	go func() {
		scanCtx := ctx
		cancel := func() {}
		if settlementStartupScanTimeout > 0 {
			scanCtx, cancel = context.WithTimeout(ctx, settlementStartupScanTimeout)
		}
		defer cancel()
		startSettlementStartupScan(scanCtx, scanner, settlement, now, logger)
	}()
}

func startRouteSnapshotJournalMirror(ctx context.Context, mirror routeSnapshotJournalMirror, idle moneySQLiteIdleTracker, logger zerolog.Logger) {
	startRouteSnapshotJournalMirrorWithConfig(ctx, mirror, idle, logger, defaultRouteSnapshotJournalMirrorConfig())
}

func startRouteSnapshotJournalMirrorWithConfig(ctx context.Context, mirror routeSnapshotJournalMirror, idle moneySQLiteIdleTracker, logger zerolog.Logger, cfg routeSnapshotJournalMirrorConfig) {
	if mirror == nil {
		return
	}
	if cfg.Interval <= 0 || cfg.Timeout <= 0 || cfg.Batch <= 0 || cfg.MaxBatches <= 0 {
		return
	}
	attempts := newMoneySQLiteMaintenanceAttemptState(time.Now())
	flush := func(runCtx context.Context) {
		if runCtx == nil {
			runCtx = context.Background()
		}
		attempts.MarkAttempt(time.Now())
		for batch := 0; batch < cfg.MaxBatches; batch++ {
			if runCtx.Err() != nil {
				return
			}
			mirrorCtx, cancel := context.WithTimeout(runCtx, cfg.Timeout)
			mirrored, err := mirror.MirrorPendingRouteSnapshots(mirrorCtx, cfg.Batch)
			cancel()
			if err != nil {
				logger.Warn().Err(err).Int("mirrored_rows", mirrored).Msg("route snapshot journal mirror failed")
				return
			}
			if mirrored == 0 || mirrored < cfg.Batch {
				return
			}
		}
	}
	flushIfIdle := func(runCtx context.Context) {
		if shouldYieldMoneySQLiteMaintenance(idle, cfg.MinIdle, attempts, cfg.MaxDeferral, time.Now()) {
			logger.Debug().Msg("route snapshot journal mirror skipped during active buyer money-path traffic")
			return
		}
		flush(runCtx)
	}
	flush(context.Background())
	go func() {
		ticker := time.NewTicker(cfg.Interval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				flushIfIdle(ctx)
			}
		}
	}()
}

func startRouteSnapshotJournalPruner(ctx context.Context, pruner routeSnapshotJournalPruner, idle moneySQLiteIdleTracker, grace time.Duration, logger zerolog.Logger) {
	startRouteSnapshotJournalPrunerWithConfig(ctx, pruner, idle, grace, logger, defaultRouteSnapshotJournalPrunerConfig())
}

func startRouteSnapshotJournalPrunerWithConfig(ctx context.Context, pruner routeSnapshotJournalPruner, idle moneySQLiteIdleTracker, grace time.Duration, logger zerolog.Logger, cfg routeSnapshotJournalPrunerConfig) {
	if pruner == nil || grace <= 0 {
		return
	}
	if cfg.Interval <= 0 || cfg.Timeout <= 0 || cfg.Batch <= 0 || cfg.MaxBatches <= 0 {
		return
	}
	attempts := newMoneySQLiteMaintenanceAttemptState(time.Now())
	run := func(runCtx context.Context) {
		if shouldYieldMoneySQLiteMaintenance(idle, cfg.MinIdle, attempts, cfg.MaxDeferral, time.Now()) {
			return
		}
		attempts.MarkAttempt(time.Now())
		pruneCtx, cancel := context.WithTimeout(runCtx, cfg.Timeout)
		defer cancel()
		result, err := pruner.PruneMirroredRouteSnapshotJournal(pruneCtx, billing.RouteSnapshotJournalPruneOptions{
			Grace:      grace,
			BatchSize:  cfg.Batch,
			BatchPause: cfg.BatchPause,
			MaxBatches: cfg.MaxBatches,
		})
		if err != nil {
			logger.Warn().Err(err).Int64("deleted_rows", result.Deleted).Msg("route snapshot journal prune failed")
			return
		}
		if result.Deleted > 0 {
			logger.Info().Int64("deleted_rows", result.Deleted).Int64("kept_rows", result.Kept).Int64("scanned_rows", result.Scanned).
				Msg("route snapshot journal pruned mirrored rows")
		}
	}
	go func() {
		ticker := time.NewTicker(cfg.Interval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				run(ctx)
			}
		}
	}()
}

func startSettlementAttemptOutputJournalMaterializer(ctx context.Context, store settlementAttemptOutputJournalMaterializer, observer settlementAttemptOutputJournalObserver, retentionDays int, logger zerolog.Logger) {
	startSettlementAttemptOutputJournalMaterializerWithConfig(ctx, store, observer, logger, defaultSettlementAttemptOutputJournalMaterializerConfig(retentionDays))
}

func startSettlementAttemptOutputJournalMaterializerWithConfig(ctx context.Context, store settlementAttemptOutputJournalMaterializer, observer settlementAttemptOutputJournalObserver, logger zerolog.Logger, cfg settlementAttemptOutputJournalMaterializerConfig) {
	if store == nil || cfg.Interval <= 0 || cfg.Timeout <= 0 || cfg.StatsInterval <= 0 || cfg.StatsTimeout <= 0 || cfg.Batch <= 0 || cfg.StartupBatches <= 0 || cfg.Retention <= 0 || cfg.PruneInterval <= 0 || cfg.PruneTimeout <= 0 || cfg.PruneLimit <= 0 {
		return
	}
	materialize := func(runCtx context.Context) billing.SettlementAttemptOutputMaterializationResult {
		materializeCtx, cancel := context.WithTimeout(runCtx, cfg.Timeout)
		defer cancel()
		result, err := store.MaterializePendingSettlementAttemptOutputs(materializeCtx, cfg.Batch)
		outcome := "success"
		if err != nil {
			outcome = "error"
			logger.Warn().Err(err).
				Int("selected_rows", result.SelectedRows).
				Int("materialized_rows", result.MaterializedRows).
				Int("poisoned_rows", result.PoisonedRows).
				Msg("settlement attempt-output journal materialization failed")
		}
		if observer != nil {
			observer.IncSettlementAttemptOutputJournalMaterialize(outcome)
			observer.AddSettlementAttemptOutputJournalRows("materialized", int64(result.MaterializedRows))
			observer.AddSettlementAttemptOutputJournalRows("poisoned", int64(result.PoisonedRows))
		}
		return result
	}
	observeStats := func(runCtx context.Context) {
		statsCtx, cancel := context.WithTimeout(runCtx, cfg.StatsTimeout)
		defer cancel()
		stats, err := store.SettlementAttemptOutputJournalStats(statsCtx)
		if err != nil {
			logger.Warn().Err(err).Msg("settlement attempt-output journal stats failed")
			return
		}
		oldestAge := time.Duration(0)
		if stats.HasOldestPendingCreated {
			oldestAge = time.Since(stats.OldestPendingCreatedAt)
			if oldestAge < 0 {
				oldestAge = 0
			}
		}
		if observer != nil {
			observer.ObserveSettlementAttemptOutputJournal(stats.PendingRows, stats.PoisonedRows, stats.RetainedPoisonedRows, oldestAge)
		}
	}
	prune := func(runCtx context.Context) {
		pruneCtx, cancel := context.WithTimeout(runCtx, cfg.PruneTimeout)
		defer cancel()
		pruned, err := store.PruneSettlementAttemptOutputJournal(pruneCtx, time.Now().UTC().Add(-cfg.Retention), cfg.PruneLimit)
		if err != nil {
			logger.Warn().Err(err).Msg("settlement attempt-output journal retention failed")
			return
		}
		if observer != nil {
			observer.AddSettlementAttemptOutputJournalRows("pruned", pruned)
		}
	}
	for batch := 0; batch < cfg.StartupBatches; batch++ {
		result := materialize(context.Background())
		if result.SelectedRows < cfg.Batch {
			break
		}
	}
	observeStats(context.Background())
	go func() {
		materializeTicker := time.NewTicker(cfg.Interval)
		statsTicker := time.NewTicker(cfg.StatsInterval)
		pruneTicker := time.NewTicker(cfg.PruneInterval)
		defer materializeTicker.Stop()
		defer statsTicker.Stop()
		defer pruneTicker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-materializeTicker.C:
				materialize(ctx)
			case <-statsTicker.C:
				observeStats(ctx)
			case <-pruneTicker.C:
				prune(ctx)
			}
		}
	}()
}

func startSettlementReceiptAuditOutboxDrainer(ctx context.Context, store settlementReceiptAuditOutboxDrainer, sink billing.SettlementReceiptAuditSink, drainedRetention time.Duration, observer settlementReceiptAuditOutboxObserver, idle moneySQLiteIdleTracker, logger zerolog.Logger) func(context.Context) {
	return startSettlementReceiptAuditOutboxDrainerWithConfig(ctx, store, sink, drainedRetention, observer, idle, logger, defaultSettlementReceiptAuditOutboxDrainerConfig())
}

func startSettlementReceiptAuditOutboxDrainerWithConfig(ctx context.Context, store settlementReceiptAuditOutboxDrainer, sink billing.SettlementReceiptAuditSink, drainedRetention time.Duration, observer settlementReceiptAuditOutboxObserver, idle moneySQLiteIdleTracker, logger zerolog.Logger, cfg settlementReceiptAuditOutboxDrainerConfig) func(context.Context) {
	if store == nil || sink == nil {
		return func(context.Context) {}
	}
	if cfg.BatchLimit <= 0 || cfg.CatchupBatches <= 0 || cfg.PruneLimit <= 0 || cfg.DrainInterval <= 0 || cfg.MaintenanceInterval <= 0 || cfg.DrainTimeout <= 0 || cfg.StatsTimeout <= 0 {
		return func(context.Context) {}
	}
	// Delivery is paced instead of idle-gated. At the default 20 rows every
	// 250ms the configured ceiling is 80 rows/s, leaving headroom above the
	// 60 rows/s arrival rate at the 30 request/s acceptance target while each
	// acknowledgement remains a short independent SQLite write.
	_ = idle
	pruneMaxBatches := cfg.PruneMaxBatches
	if pruneMaxBatches <= 0 {
		pruneMaxBatches = 1
	}
	pruneTimeout := cfg.PruneTimeout
	if pruneTimeout <= 0 {
		pruneTimeout = cfg.DrainTimeout
	}
	var lastStatsSuccess time.Time
	observeStats := func(runCtx context.Context) {
		statsCtx, cancel := context.WithTimeout(runCtx, cfg.StatsTimeout)
		defer cancel()
		stats, err := store.SettlementReceiptAuditOutboxStats(statsCtx)
		if err != nil {
			if observer != nil {
				age := time.Duration(0)
				if !lastStatsSuccess.IsZero() {
					age = time.Since(lastStatsSuccess)
				}
				observer.ObserveSettlementReceiptAuditOutboxStatsHealth(true, age)
			}
			logger.Warn().Err(err).Msg("settlement receipt audit outbox stats failed")
			return
		}
		var oldestAge time.Duration
		if stats.HasOldestPendingCreated {
			oldestAge = time.Since(stats.OldestPendingCreatedAt)
			if oldestAge < 0 {
				oldestAge = 0
			}
		}
		if observer != nil {
			observer.ObserveSettlementReceiptAuditOutbox(stats.PendingRows, stats.PoisonedRows, stats.RetainedPoisonedRows, oldestAge)
			observer.ObserveSettlementReceiptAuditOutboxStatsHealth(false, 0)
		}
		lastStatsSuccess = time.Now()
	}
	drainBatch := func(runCtx context.Context) (billing.SettlementReceiptAuditOutboxDrainResult, error) {
		drainCtx, cancel := context.WithTimeout(runCtx, cfg.DrainTimeout)
		defer cancel()
		result, err := store.DrainSettlementReceiptAuditOutbox(drainCtx, sink, cfg.BatchLimit)
		outcome := "success"
		if err != nil {
			outcome = "error"
			logger.Warn().Err(err).Msg("settlement receipt audit outbox drain failed")
		}
		if observer != nil {
			observer.IncSettlementReceiptAuditOutboxDrain(outcome)
			observer.AddSettlementReceiptAuditOutboxRows("drained", int64(result.DrainedRows))
			observer.AddSettlementReceiptAuditOutboxRows("poisoned", int64(result.PoisonedRows))
		}
		if result.DrainedRows > 0 || result.PoisonedRows > 0 {
			logger.Info().
				Int("drained_rows", result.DrainedRows).
				Int("poisoned_rows", result.PoisonedRows).
				Msg("settlement receipt audit outbox processed rows")
		}
		return result, err
	}
	finishRun := func(runCtx context.Context) {
		// SPEC-022 R-15.10: a drained row is already in the audit
		// database; poisoned and undelivered rows are never pruned.
		// Each run deletes up to PruneMaxBatches short batches, so pruning
		// keeps up with the drain rate at the 24h window.
		if drainedRetention > 0 {
			cutoff := time.Now().UTC().Add(-drainedRetention)
			// A wall-clock budget bounds how long one tick holds up delivery.
			budgetEnd := time.Now().Add(pruneTimeout)
			var total int64
			for batch := 0; batch < pruneMaxBatches; batch++ {
				if batch > 0 && !time.Now().Before(budgetEnd) {
					break
				}
				if batch > 0 {
					select {
					case <-runCtx.Done():
					case <-time.After(cfg.PruneBatchPause):
					}
				}
				if runCtx.Err() != nil {
					break
				}
				pruneCtx, cancel := context.WithTimeout(runCtx, cfg.DrainTimeout)
				pruned, err := store.PruneSettlementReceiptAuditOutbox(pruneCtx, cutoff, cfg.PruneLimit)
				cancel()
				total += pruned
				if err != nil {
					logger.Warn().Err(err).Msg("settlement receipt audit outbox prune failed")
					break
				}
				if pruned < int64(cfg.PruneLimit) {
					break
				}
			}
			if total > 0 {
				logger.Info().Int64("pruned_rows", total).Msg("settlement receipt audit outbox pruned rows")
			}
			if observer != nil {
				observer.AddSettlementReceiptAuditOutboxRows("pruned", total)
			}
		}
		observeStats(runCtx)
	}
	attempts := newMoneySQLiteMaintenanceAttemptState(time.Now())
	flushOne := func(runCtx context.Context) {
		if runCtx == nil {
			runCtx = context.Background()
		}
		attempts.MarkAttempt(time.Now())
		_, _ = drainBatch(runCtx)
		finishRun(runCtx)
	}
	flushCatchup := func(runCtx context.Context) {
		if runCtx == nil {
			runCtx = context.Background()
		}
		attempts.MarkAttempt(time.Now())
		for i := 0; i < cfg.CatchupBatches; i++ {
			if runCtx.Err() != nil {
				break
			}
			result, _ := drainBatch(runCtx)
			progressed := result.ProgressedRows()
			if progressed == 0 || progressed < cfg.BatchLimit {
				break
			}
		}
	}
	flushAll := func(runCtx context.Context) {
		if runCtx == nil {
			runCtx = context.Background()
		}
		defer finishRun(runCtx)
		for {
			if runCtx.Err() != nil {
				return
			}
			result, _ := drainBatch(runCtx)
			if result.ProgressedRows() == 0 {
				return
			}
		}
	}
	flushOne(ctx)
	go func() {
		drainTicker := time.NewTicker(cfg.DrainInterval)
		maintenanceTicker := time.NewTicker(cfg.MaintenanceInterval)
		defer drainTicker.Stop()
		defer maintenanceTicker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-drainTicker.C:
				flushCatchup(ctx)
			case <-maintenanceTicker.C:
				finishRun(ctx)
			}
		}
	}()
	return flushAll
}

// mustParseTrustedProxies parses cfg.Proxy.TrustedProxies into the
// netip.Prefix slice the buyer Server's rate-limit keying expects.
// Validate() at config.Load already rejected malformed CIDRs and
// default-route prefixes, so this helper should never fail in
// practice. If it DOES fail post-Validate (drift between Validate
// and TrustedProxyPrefixes, e.g. a future contributor splits the
// validation), the architect-lane r1 audit (issue #125 L3) called
// out the prior silent-nil fallback as a weakening of the
// validation contract — a proxied-clients-collapse bug masquerading
// as a non-event. Fail-fast at startup instead. Issue #125.
func mustParseTrustedProxies(cfg config.Config, logger zerolog.Logger) []netip.Prefix {
	prefixes, err := cfg.TrustedProxyPrefixes()
	if err != nil {
		logger.Fatal().Err(err).Msg("trusted_proxies parse failed at startup")
	}
	return prefixes
}

func setupCanarySanctionStore(ctx context.Context, cfg config.Config, db *sql.DB, registry *pool.Registry) (providerws.CanarySanctionStore, error) {
	store, err := providerws.NewSQLiteCanarySanctionStore(db)
	if err != nil {
		return nil, err
	}
	if !cfg.Pool.CanaryEnabled {
		// Keep the store wired so an authenticated operator recovery can delete
		// durable sanctions while probes are disabled. Do not load sanctions
		// into the registry until canaries are enabled again.
		return store, nil
	}
	canarySanctions, err := store.LoadCanarySanctions(ctx)
	if err != nil {
		return nil, fmt.Errorf("load canary sanctions: %w", err)
	}
	registry.LoadCanarySanctions(canarySanctions)
	return store, nil
}

// foldingRequestLogPruner prunes request_log in two steps (SPEC-005 §2.1b):
// the billing wholesale fold folds and deletes the rows that have an
// account, a request at a time; the request-log pruner deletes the rest.
type foldingRequestLogPruner struct {
	fold interface {
		FoldWholesaleRequestLog(context.Context, time.Time) (int64, error)
	}
	log requestLogPruner
}

func (p foldingRequestLogPruner) PruneBefore(ctx context.Context, cutoff time.Time) (int64, error) {
	folded, err := p.fold.FoldWholesaleRequestLog(ctx, cutoff)
	if err != nil {
		return folded, err
	}
	pruned, err := p.log.PruneBefore(ctx, cutoff)
	return folded + pruned, err
}

// requestLogPrunePassBudget bounds one request_log prune pass; a pass that
// runs out continues an hour later, so a lowered retention window drains in
// bounded passes instead of one long delete.
const requestLogPrunePassBudget = 5 * time.Minute

func startRequestLogRetentionPruner(ctx context.Context, store requestLogPruner, retentionDays int, pruneOnStartup bool, logger zerolog.Logger) {
	if store == nil || retentionDays <= 0 {
		return
	}
	prune := func() {
		cutoff := time.Now().UTC().AddDate(0, 0, -retentionDays)
		passCtx, cancel := context.WithTimeout(ctx, requestLogPrunePassBudget)
		defer cancel()
		deleted, err := store.PruneBefore(passCtx, cutoff)
		if err != nil && !errors.Is(err, context.DeadlineExceeded) {
			logger.Warn().Err(err).Time("cutoff", cutoff).Int64("deleted_rows", deleted).Msg("request_log retention prune failed")
			return
		}
		if deleted > 0 {
			logger.Info().Int64("deleted_rows", deleted).Time("cutoff", cutoff).Bool("pass_budget_spent", err != nil).Msg("request_log retention pruned rows")
		}
	}
	if !pruneOnStartup {
		logger.Info().Int("retention_days", retentionDays).Msg("request_log startup retention prune skipped; scheduled pruner armed")
	}
	go func() {
		// The startup pass runs here, off the startup path, so a lowered
		// retention window never delays the listeners.
		if pruneOnStartup {
			prune()
		}
		ticker := time.NewTicker(time.Hour)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				prune()
			}
		}
	}()
}

func startProviderConnectionEventPruner(ctx context.Context, store *providerevents.SQLiteStore, logger zerolog.Logger) {
	if store == nil {
		return
	}
	prune := func() {
		if err := store.ReconcileBounds(ctx); err != nil {
			logger.Warn().Err(err).Msg("provider connection events reconcile failed")
			return
		}
		logger.Info().Msg("provider connection events bounds reconciled")
	}
	prune()
	go func() {
		ticker := time.NewTicker(time.Hour)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				prune()
			}
		}
	}()
}

// admissionPruner is the interface satisfied by *ws.AdmissionManager.Prune.
// Kept narrow so tests can substitute a stub.
type admissionPruner interface {
	Prune(cutoff time.Time) (deletedRecords, deletedRejected, deletedTimePoints int)
}

// startAdmissionRetentionPruner wires ProvisionalRetentionDays
// (coordinator.yaml admission.provisional_retention_days, default 30)
// into the daily retention loop. M2-5 / XPERF-2: the config knob existed
// since SPEC-003 but no code path consumed it.
func startAdmissionRetentionPruner(ctx context.Context, mgr admissionPruner, retentionDays int, logger zerolog.Logger) {
	if mgr == nil || retentionDays <= 0 {
		return
	}
	prune := func() {
		cutoff := time.Now().UTC().AddDate(0, 0, -retentionDays)
		records, rejected, timePoints := mgr.Prune(cutoff)
		if records > 0 || rejected > 0 || timePoints > 0 {
			logger.Info().
				Int("deleted_records", records).
				Int("deleted_rejected", rejected).
				Int("deleted_time_points", timePoints).
				Time("cutoff", cutoff).
				Msg("admission state retention pruned")
		}
	}
	prune()
	nextRun := time.Now().UTC().Add(24 * time.Hour)
	logger.Info().Time("next_prune_at", nextRun).Int("retention_days", retentionDays).Msg("admission state retention pruner armed")
	go func() {
		ticker := time.NewTicker(24 * time.Hour)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				prune()
			}
		}
	}()
}

type githubAuthStatePruner interface {
	PruneGitHubAuthState(context.Context, time.Time) error
}

func startGitHubAuthStatePruner(ctx context.Context, store githubAuthStatePruner, logger zerolog.Logger) {
	if store == nil {
		return
	}
	prune := func() {
		now := time.Now().UTC()
		if err := store.PruneGitHubAuthState(ctx, now); err != nil {
			logger.Warn().Err(err).Msg("github auth state prune failed")
		}
	}
	prune()
	logger.Info().Time("next_prune_at", time.Now().UTC().Add(time.Hour)).Msg("github auth state pruner armed")
	go func() {
		ticker := time.NewTicker(time.Hour)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				prune()
			}
		}
	}()
}

type appTrackReferralMintReconciler interface {
	ReconcilePendingAppTrackReferralMints(context.Context) error
}

func shouldOpenOnboardingStore(cfg config.OnboardingConfig) bool {
	return cfg.AppTrackRegisterEnabled || strings.TrimSpace(cfg.PostgresDSN) != ""
}

func startAppTrackReferralMintReconciler(ctx context.Context, handler appTrackReferralMintReconciler, logger zerolog.Logger) {
	if handler == nil {
		return
	}
	go func() {
		reconcile := func() {
			reconcileCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
			defer cancel()
			if err := handler.ReconcilePendingAppTrackReferralMints(reconcileCtx); err != nil && ctx.Err() == nil {
				logger.Error().Err(err).Msg("App-track referral mint reconciliation failed")
			}
		}
		reconcile()
		ticker := time.NewTicker(time.Minute)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				reconcile()
			}
		}
	}()
}

func startReferralServingReconciler(ctx context.Context, reconciler referralapi.ServingReconciler, idle moneySQLiteIdleTracker, logger zerolog.Logger) {
	if reconciler.Source == nil || reconciler.Store == nil || !reconciler.Policy.RequireForRegistration {
		return
	}
	go func() {
		attempts := newMoneySQLiteMaintenanceAttemptState(time.Now())
		reconcile := func() {
			attempts.MarkAttempt(time.Now())
			reconcileCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
			defer cancel()
			qualified, err := reconciler.Reconcile(reconcileCtx)
			if err != nil && ctx.Err() == nil {
				logger.Error().Err(err).Msg("referral serving qualification reconciliation failed")
				return
			}
			if qualified > 0 {
				logger.Info().Int("qualified", qualified).Msg("provider referral invite capacity awarded from verified serving evidence")
			}
		}
		reconcileIfIdle := func() {
			if shouldYieldMoneySQLiteMaintenance(idle, moneySQLiteMaintenanceMinIdle, attempts, moneySQLiteMaintenanceMaxDeferral, time.Now()) {
				logger.Debug().Msg("referral serving qualification reconciliation skipped during active buyer money-path traffic")
				return
			}
			reconcile()
		}
		reconcile()
		ticker := time.NewTicker(time.Minute)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				reconcileIfIdle()
			}
		}
	}()
}

type poolSettlementExpirySweeper interface {
	SweepExpiredSettlementVerdicts(context.Context, int64, int) (int, error)
}

// startPoolSettlementExpirySweeper closes expired pending verdicts that no
// finality read reaches. The historical name is retained because the worker
// originated as the pool rollback sweeper.
func startPoolSettlementExpirySweeper(ctx context.Context, sweeper poolSettlementExpirySweeper, idle moneySQLiteIdleTracker, logger zerolog.Logger) {
	if sweeper == nil {
		return
	}
	go func() {
		attempts := newMoneySQLiteMaintenanceAttemptState(time.Now())
		sweep := func() {
			attempts.MarkAttempt(time.Now())
			sweepCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
			defer cancel()
			closed, err := sweeper.SweepExpiredSettlementVerdicts(sweepCtx, time.Now().UTC().UnixMilli(), billing.DefaultPoolSettlementExpirySweepLimit)
			if err != nil && ctx.Err() == nil {
				logger.Error().Err(err).Int("closed", closed).Msg("pool settlement expiry sweep failed")
				return
			}
			if closed > 0 {
				logger.Info().Int("closed", closed).Msg("expired pending pool settlement verdicts finalized")
			}
		}
		sweepIfIdle := func() {
			if shouldYieldMoneySQLiteMaintenance(idle, moneySQLiteMaintenanceMinIdle, attempts, moneySQLiteMaintenanceMaxDeferral, time.Now()) {
				logger.Debug().Msg("pool settlement expiry sweep skipped during active buyer money-path traffic")
				return
			}
			sweep()
		}
		sweep()
		ticker := time.NewTicker(time.Minute)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				sweepIfIdle()
			}
		}
	}()
}

const (
	routedHoldReaperInterval = 5 * time.Minute
	routedHoldReaperAge      = 3 * time.Hour
	routedHoldReaperLimit    = 100
)

type routedHoldReaper interface {
	ReapStaleRoutedHolds(context.Context, time.Duration, int, time.Time) (int, error)
}

func startRoutedHoldReaper(ctx context.Context, reaper routedHoldReaper, idle moneySQLiteIdleTracker, logger zerolog.Logger) {
	if reaper == nil {
		return
	}
	go func() {
		attempts := newMoneySQLiteMaintenanceAttemptState(time.Now())
		sweep := func() {
			attempts.MarkAttempt(time.Now())
			sweepCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
			defer cancel()
			now := time.Now().UTC()
			closed, err := reaper.ReapStaleRoutedHolds(sweepCtx, routedHoldReaperAge, routedHoldReaperLimit, now)
			if err != nil && ctx.Err() == nil {
				logger.Error().Err(err).Int("closed", closed).Msg("routed hold reaper failed")
				return
			}
			if closed > 0 {
				logger.Info().Int("closed", closed).Msg("reaped stale active routed holds at bound credits")
			}
		}
		sweepIfIdle := func() {
			if shouldYieldMoneySQLiteMaintenance(idle, moneySQLiteMaintenanceMinIdle, attempts, moneySQLiteMaintenanceMaxDeferral, time.Now()) {
				logger.Debug().Msg("routed hold reaper skipped during active buyer money-path traffic")
				return
			}
			sweep()
		}
		ticker := time.NewTicker(routedHoldReaperInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				sweepIfIdle()
			}
		}
	}()
}

type providerEarningsRollupRefresher interface {
	RefreshProviderEarningsRollup(context.Context, int) (billing.ProviderEarningsRollupPass, error)
	ProviderEarningsRollupBacklog(context.Context) (billing.ProviderEarningsRollupBacklog, error)
}

const (
	providerEarningsRollupTick = 5 * time.Second
	// providerEarningsRollupTickBudget is the hard work budget of one tick:
	// every pass runs under a context that expires with it, and a pass stops
	// between buckets once it expires. Reads use the billing read pool and
	// each write is one bucket's few-row transaction.
	providerEarningsRollupTickBudget = time.Second
	// providerEarningsRollupMaxDeferral bounds how long the refresher yields
	// to buyer money-path traffic, so the cache still converges under steady
	// load (at most one 1 s tick per 15 s then).
	providerEarningsRollupMaxDeferral = 15 * time.Second
	providerEarningsRollupPassPause   = 10 * time.Millisecond
	// providerEarningsRollupReportEvery is how often the refresher logs its
	// backlog and the reads that fell back to the full view.
	providerEarningsRollupReportEvery = time.Minute
)

// startProviderEarningsRollupRefresher keeps the provider earnings rollup
// (#1925) current: it runs the one-time backfill and recomputes buckets that
// writers marked dirty, that a maturing force credit made stale, or that a
// reset left on an older epoch. The earnings endpoint stays exact without it
// (unrefreshed hours are read live), only slower.
func startProviderEarningsRollupRefresher(ctx context.Context, refresher providerEarningsRollupRefresher, idle moneySQLiteIdleTracker, logger zerolog.Logger) {
	if refresher == nil {
		return
	}
	go func() {
		attempts := newMoneySQLiteMaintenanceAttemptState(time.Now())
		backfillDone := false
		tick := func() {
			attempts.MarkAttempt(time.Now())
			tickCtx, cancel := context.WithTimeout(ctx, providerEarningsRollupTickBudget)
			defer cancel()
			for tickCtx.Err() == nil {
				pass, err := refresher.RefreshProviderEarningsRollup(tickCtx, billing.DefaultProviderEarningsRollupLimit)
				if err != nil {
					if tickCtx.Err() == nil {
						logger.Error().Err(err).Msg("provider earnings rollup refresh failed")
					}
					return
				}
				if pass.SlowOrFailed > 0 {
					logger.Warn().Err(pass.LastFailure).Int("slow_or_failed", pass.SlowOrFailed).Int("conflicts", pass.Conflicts).Int("recomputed", pass.Recomputed).Msg("provider earnings rollup buckets backed off")
				}
				if pass.BackfillComplete && !backfillDone {
					backfillDone = true
					logger.Info().Msg("provider earnings rollup backfill complete")
				}
				if !pass.More {
					return
				}
				select {
				case <-tickCtx.Done():
					return
				case <-time.After(providerEarningsRollupPassPause):
				}
			}
		}
		report := func() {
			reportCtx, cancel := context.WithTimeout(ctx, providerEarningsRollupTickBudget)
			defer cancel()
			backlog, err := refresher.ProviderEarningsRollupBacklog(reportCtx)
			if err != nil {
				if ctx.Err() == nil {
					logger.Warn().Err(err).Msg("provider earnings rollup backlog unavailable")
				}
				return
			}
			if !backlog.BackfillComplete || backlog.Dirty+backlog.Stale+backlog.OldEpoch+backlog.ViewFallbacksSinceLast > 0 {
				logger.Info().Bool("backfill_complete", backlog.BackfillComplete).Int64("dirty", backlog.Dirty).Int64("stale", backlog.Stale).Int64("old_epoch", backlog.OldEpoch).Int64("view_fallbacks", backlog.ViewFallbacksSinceLast).Msg("provider earnings rollup backlog")
			}
		}
		tick()
		ticker := time.NewTicker(providerEarningsRollupTick)
		defer ticker.Stop()
		lastReport := time.Now()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				if time.Since(lastReport) >= providerEarningsRollupReportEvery {
					lastReport = time.Now()
					report()
				}
				if shouldYieldMoneySQLiteMaintenance(idle, moneySQLiteMaintenanceMinIdle, attempts, providerEarningsRollupMaxDeferral, time.Now()) {
					continue
				}
				tick()
			}
		}
	}()
}

type socialAuthorLookup interface {
	RecheckPost(context.Context, string, string) (string, error)
}

func startSocialVerificationPromotionReconciler(
	ctx context.Context,
	store *auth.Store,
	policy auth.ReferralPolicy,
	verifier socialAuthorLookup,
	idle moneySQLiteIdleTracker,
	logger zerolog.Logger,
) {
	if store == nil || verifier == nil || !policy.EnableSocialBonus {
		return
	}
	recheck := func(ctx context.Context, postID, boundAuthorID, shareURLHash string) error {
		authorID, err := verifier.RecheckPost(ctx, postID, shareURLHash)
		if err != nil {
			if errors.Is(err, referralapi.ErrXPostTransient) {
				return fmt.Errorf("%w: x lookup unavailable", auth.ErrSocialRecheckTransient)
			}
			return err
		}
		if boundAuthorID == "" || authorID != boundAuthorID {
			return fmt.Errorf("x post author no longer matches")
		}
		return nil
	}
	go func() {
		attempts := newMoneySQLiteMaintenanceAttemptState(time.Now())
		reconcile := func() {
			attempts.MarkAttempt(time.Now())
			reconcileCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
			defer cancel()
			granted, err := store.PromoteMaturedSocialVerifications(reconcileCtx, policy, time.Now().UTC(), recheck)
			if err != nil && ctx.Err() == nil {
				logger.Error().Err(err).Msg("social verification promotion failed")
				return
			}
			if granted > 0 {
				logger.Info().Int("granted", granted).Msg("social invite bonus granted exactly once")
			}
		}
		reconcileIfIdle := func() {
			if shouldYieldMoneySQLiteMaintenance(idle, moneySQLiteMaintenanceMinIdle, attempts, moneySQLiteMaintenanceMaxDeferral, time.Now()) {
				logger.Debug().Msg("social verification promotion skipped during active buyer money-path traffic")
				return
			}
			reconcile()
		}
		reconcile()
		ticker := time.NewTicker(5 * time.Minute)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				reconcileIfIdle()
			}
		}
	}()
}

func startAuditLogRetentionPruner(ctx context.Context, store requestLogPruner, retentionDays int, pruneOnStartup bool, logger zerolog.Logger) {
	if store == nil || retentionDays <= 0 {
		return
	}
	prune := func() {
		cutoff := time.Now().UTC().AddDate(0, 0, -retentionDays)
		deleted, err := store.PruneBefore(ctx, cutoff)
		if err != nil {
			logger.Warn().Err(err).Time("cutoff", cutoff).Msg("audit_log retention prune failed")
			return
		}
		if deleted > 0 {
			logger.Info().Int64("deleted_rows", deleted).Time("cutoff", cutoff).Msg("audit_log retention pruned rows")
		}
	}
	if pruneOnStartup {
		prune()
	} else {
		logger.Info().Int("retention_days", retentionDays).Msg("audit_log startup retention prune skipped; scheduled pruner armed")
	}
	go func() {
		ticker := time.NewTicker(24 * time.Hour)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				prune()
			}
		}
	}()
}

// auditLogRotationOptions derives the SPEC-002 R-7.10.2 rotation settings:
// the audit database keeps storage.audit_log_hot_days hot and the closed
// period archives hold the rest of audit_log_retention_days. The archive
// shares the settled-evidence retention free-space floor and pacing.
func auditLogRotationOptions(cfg config.Config) audit.RotationOptions {
	dir := cfg.Storage.AuditLogArchiveDir
	if dir == "" {
		dbPath := audit.DefaultDBPath(cfg.Storage.DBPath)
		if abs, err := filepath.Abs(dbPath); err == nil {
			dbPath = abs
		}
		dir = filepath.Join(filepath.Dir(dbPath), audit.AuditArchiveDirName)
	}
	rc := cfg.Billing.Retention
	return audit.RotationOptions{
		ArchiveDir:                dir,
		HotDays:                   cfg.Storage.AuditLogHotDays,
		RetentionDays:             cfg.Storage.AuditLogRetentionDays,
		BatchPause:                time.Duration(rc.BatchPauseMS) * time.Millisecond,
		RunBudget:                 time.Duration(rc.RunBudgetMinutes) * time.Minute,
		MinFreeBytes:              rc.ArchiveMinFreeBytes,
		MinFreePercent:            rc.ArchiveMinFreePercent,
		IncrementalVacuumPages:    rc.IncrementalVacuumPages,
		IncrementalVacuumMaxSteps: rc.IncrementalVacuumMaxSteps,
	}
}

// startAuditLogRotation rotates the settlement receipt audit database daily
// at 02:30 UTC, before the 03:00 settled-evidence retention run.
func startAuditLogRotation(ctx context.Context, store *audit.Store, opts audit.RotationOptions, logger zerolog.Logger) {
	if store == nil {
		return
	}
	go func() {
		for {
			now := time.Now().UTC()
			next := time.Date(now.Year(), now.Month(), now.Day(), 2, 30, 0, 0, time.UTC)
			if !next.After(now) {
				next = next.AddDate(0, 0, 1)
			}
			timer := time.NewTimer(time.Until(next))
			select {
			case <-ctx.Done():
				timer.Stop()
				return
			case <-timer.C:
			}
			report, err := store.RotateClosedPeriods(ctx, opts, time.Now())
			event := logger.Info()
			if err != nil {
				event = logger.Error().Err(err)
			} else if report.Status == audit.RotationStatusDiskLow {
				event = logger.Warn()
			}
			event.Str("event", "audit_log_rotation").
				Str("status", report.Status).
				Str("cutoff_day_utc", report.CutoffDayUTC).
				Int("archives", report.Archives).
				Int64("archived_rows", report.ArchivedRows).
				Int64("deleted_rows", report.DeletedRows).
				Int64("kept_rows", report.KeptRows).
				Int("removed_archives", report.RemovedArchives).
				Str("last_archive_file", report.LastArchiveFile).
				Str("last_archive_sha256", report.LastArchiveSHA).
				Str("auto_vacuum", report.AutoVacuumMode).
				Str("reason", report.Error).
				Msg("audit log rotation finished")
		}
	}()
}

// setupPayout runs SPEC-016 §4.1 / §4.8 / §4.8a startup
// invariants — apply migrations, assert PRAGMAs and same-DB
// pin, INSERT OR IGNORE the payout_runner_state row, bootstrap-
// seed runtime_flags (gated by the three-table empty check),
// assert trigger presence, and return an AddressesService
// satisfying billing.PayoutAddressReader plus an http.Handler
// for the §3.3 endpoint.
//
// When payout.enabled = false the migrations + asserts still
// run (so the schema is ready) and the runner does not start.
// If payout.security.hot_wallet_address is set, §3.3 handlers
// still mount in registration-only mode (#954 / SPEC v0.1.26);
// otherwise the returned http.Handler is nil.
// payoutStep2 bundles the Step 2 components so main.go can run
// the runner lifecycle alongside the existing shutdown ordering.
// Step 3 extends it with the §4.8a + §4.7 reaper. Step 4 adds the
// §7.4 chain-balance worker + §6.5 tuning provider for SIGHUP.
type payoutStep2 struct {
	runner         *payout.Runner
	withdrawalExec *payout.WithdrawalExecutor
	reorg          *payout.ReorgPoller
	state          payout.LeaseState
	reaper         *payout.Reaper               // Step 3 §4.8a + §4.8c outbox reaper
	chainWorker    *payout.ChainBalanceWorker   // Step 4 §7.4
	tuning         *payout.TuningProvider       // Step 4 §6.5 SIGHUP-reloadable
	rpcs           payout.TwoRPCs               // Step 4 r3 [sec:r3-1] SPKI pin rotation: CloseIdleConnections on SIGHUP
	chronic        *payout.ChronicOutageTracker // #165 A2 — per-RPC sliding-window error tracker; Run() goroutine drives Evaluate
	stop           func(context.Context)        // calls Stop on every component then Release
}

func setupPayout(ctx context.Context, db *sql.DB, cfg config.Config, tokenStore *auth.Store, claimer payout.PayoutClaimer, billingFallback http.Handler, logger zerolog.Logger) (*payout.AddressesService, http.Handler, *payoutStep2, error) {
	if db == nil {
		return nil, nil, nil, fmt.Errorf("db is required")
	}
	if err := payout.Migrate(ctx, db); err != nil {
		return nil, nil, nil, fmt.Errorf("migrate: %w", err)
	}
	if err := payout.AssertPragmas(ctx, db); err != nil {
		return nil, nil, nil, fmt.Errorf("assert pragmas: %w", err)
	}
	if err := payout.AssertSameDB(ctx, db); err != nil {
		return nil, nil, nil, fmt.Errorf("assert same-db: %w", err)
	}
	now := time.Now().UTC()
	if err := payout.InitRunnerStateRow(ctx, db, now); err != nil {
		return nil, nil, nil, fmt.Errorf("init runner_state: %w", err)
	}
	if err := payout.BootstrapRuntimeFlags(ctx, db, now, logger); err != nil {
		// payout_invariant_violation already emitted by
		// BootstrapRuntimeFlags. HALT before listeners come up.
		return nil, nil, nil, fmt.Errorf("bootstrap runtime_flags: %w", err)
	}
	if err := payout.AssertTriggersPresent(ctx, db); err != nil {
		return nil, nil, nil, fmt.Errorf("assert triggers: %w", err)
	}
	if !cfg.Payout.Enabled {
		if strings.TrimSpace(cfg.Payout.Security.HotWalletAddress) == "" {
			logger.Info().Msg("payout pipeline disabled (payout.enabled=false); schema applied, handlers idle")
			return nil, nil, nil, nil
		}
		// #954 / SPEC-016 v0.1.26 — registration-only: mount §3.3
		// challenge/register + §6.4.1 pause/resume so providers can
		// set/change wallets while the execution pipeline stays off.
		// No runner, signer, RPC, lease, or execution-only admin routes.
		hotWallet := strings.TrimSpace(cfg.Payout.Security.HotWalletAddress)
		svc, mux, err := payout.BuildRegistrationOnly(payout.RegistrationOnlyOptions{
			DB:                     db,
			HotWallet:              hotWallet,
			CoolingOff:             cfg.Payout.Tuning.AddressCoolingOffPeriod,
			Tokens:                 tokenStore,
			Identity:               tokenStore,
			Fallback:               billingFallback,
			OperatorKey:            cfg.Auth.OperatorKey,
			PauseResumeMinInterval: cfg.Payout.Security.PauseResumeMinInterval,
			Logger:                 logger,
		})
		if err != nil {
			return nil, nil, nil, fmt.Errorf("payout registration-only: %w", err)
		}
		logger.Info().
			Str("hot_wallet_address", hotWallet).
			Dur("address_cooling_off_period", cfg.Payout.Tuning.AddressCoolingOffPeriod).
			Msg("payout registration-only enabled (payout.enabled=false; §3.3 + pause/resume mounted, runner idle)")
		return svc, mux, nil, nil
	}
	sec, err := payout.LoadSecurityConfig(cfg.Payout.Security.HotWalletAddress)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("load security config: %w", err)
	}
	// SPEC §3.3 + §6.3 co-residency / Linux-only invariant — assert
	// BEFORE building any service so a misconfigured deployment
	// fails fast at startup, not on the first request.
	//
	// FULL-r1 [full-arch:r1-1] MEDIUM closure: SPEC §6.3 requires
	// "IMPL MUST refuse to start the runner on runtime.GOOS !=
	// \"linux\"". Step 1 r2 convergence carried LinuxRequired=true
	// as a Step 2 tightening; this flip lands it. The topology
	// assertion is now the single startup authority for §6.3
	// Linux-only refusal, not a downstream comment in signer.go.
	if err := payout.AssertPayoutRuntimeTopology(payout.PayoutRuntimeTopology{
		HandlerEnabled:         true,
		RunnerCoResident:       true,
		ExecutionEnabled:       true,
		HotWalletAddressPinned: sec.HotWalletAddress,
		LinuxRequired:          true,
	}); err != nil {
		return nil, nil, nil, fmt.Errorf("payout topology: %w", err)
	}

	// Load signer. Production path = LoadLocalFileSigner against
	// the systemd-LoadCredential= KEK + the encrypted wallet file.
	// Dev path requires explicit payout.security.dev_mode=true
	// AND MACPROVIDER_PAYOUT_WALLET_KEY_HEX_DEV_ONLY env var.
	signer, err := loadPayoutSigner(cfg.Payout, logger)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("load signer: %w", err)
	}
	if !strings.EqualFold(signer.FromAddress(), sec.HotWalletAddress) {
		return nil, nil, nil, fmt.Errorf("signer address %s != payout.security.hot_wallet_address %s",
			signer.FromAddress(), sec.HotWalletAddress)
	}

	if claimer == nil {
		return nil, nil, nil, fmt.Errorf("payout: PayoutClaimer is required when payout.enabled=true (SPEC §4.3 step 8)")
	}

	// Step 4 §6.5 — SIGHUP-reloadable tuning provider. Built
	// BEFORE the RPC clients so the live pin func() string closures
	// can reference it. Step 4 r1 [code:r1-1]/[sec:r1-2]/[arch:4.2]
	// convergent closure — accepting a SIGHUP reload without consumer
	// plumbing was the original defect. Step 4 r2 [arch:r2-4.2] MAJOR
	// closure: moved BEFORE NewHTTPRPCClient so the pin func reads the
	// live snapshot at every TLS handshake rather than the startup value.
	initialTuning := payout.TuningSnapshot{
		AddressCoolingOffPeriod: cfg.Payout.Tuning.AddressCoolingOffPeriod,
		RunInterval:             cfg.Payout.Tuning.RunInterval,
		RunNowMinInterval:       cfg.Payout.Tuning.RunNowMinInterval,
		ConfirmationBlocks:      cfg.Payout.Tuning.ConfirmationBlocks,
		MaxRowsPerRun:           cfg.Payout.Tuning.MaxRowsPerRun,
		ReorgPollWindow:         cfg.Payout.Tuning.ReorgPollWindow,
		LowBalanceThreshold:     cfg.Payout.Tuning.LowBalanceThreshold,
		LowNativeThreshold:      cfg.Payout.Tuning.LowNativeThreshold,
		RPCURLPrimaryPinSPKI:    cfg.Payout.Tuning.RPCURLPrimaryPinSPKI,
		RPCURLSecondaryPinSPKI:  cfg.Payout.Tuning.RPCURLSecondaryPinSPKI,
	}
	tuningProvider, err := payout.NewTuningProvider(initialTuning, cfg.Payout.Security.PerDayCapUSDCBaseUnits, logger)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("NewTuningProvider: %w", err)
	}

	// Two-RPC client + chain id assertion + cold-start nonce sync.
	// SPKI pinning per SPEC §4.4 (Step 2 [arch:3.3] closure).
	// Step 4 r2 [arch:r2-4.2] MAJOR closure: pin is now func() string
	// reading the live TuningProvider snapshot so SIGHUP SPKI rotations
	// take effect at the next TLS handshake (not just accepted and logged).
	// #165 A2: chronic-outage tracker wraps both RPC clients so every
	// JSON-RPC call records success/failure into a sliding-window
	// detector. Runner evaluates per cycle and emits
	// payout_rpc_chronic_outage PAGE if either RPC's per-label error
	// rate crosses the threshold. Tracker uses SPEC defaults (10min
	// window / 50% threshold / 10 minSamples / 10min PAGE cooldown).
	chronicTracker := payout.NewChronicOutageTracker(logger, nil)
	rpcs := payout.TwoRPCs{
		Primary: payout.NewTrackingRPCClient(payout.NewHTTPRPCClient(
			cfg.Payout.Security.RPCURLPrimary, "primary",
			func() string { return tuningProvider.Snapshot().RPCURLPrimaryPinSPKI },
			20*time.Second,
		), chronicTracker),
		Secondary: payout.NewTrackingRPCClient(payout.NewHTTPRPCClient(
			cfg.Payout.Security.RPCURLSecondary, "secondary",
			func() string { return tuningProvider.Snapshot().RPCURLSecondaryPinSPKI },
			20*time.Second,
		), chronicTracker),
	}
	rpcCtx, rpcCancel := context.WithTimeout(ctx, 15*time.Second)
	defer rpcCancel()
	if err := rpcs.AssertChainID(rpcCtx, payout.BaseMainnetChainID); err != nil {
		return nil, nil, nil, fmt.Errorf("RPC chain id: %w", err)
	}
	chosen, rpcA, rpcB, within, err := rpcs.ColdStartNonceSync(rpcCtx, sec.HotWalletAddress)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("nonce cold-start: %w", err)
	}
	// Capture the cold-start timestamp once so the log event and the
	// cursor write share the same wall time.
	coldStartTS := time.Now().UTC().Format(time.RFC3339Nano)
	if within {
		// Step 4 r5 [code:r5-3] MEDIUM closure: §7.1 line 3729
		// requires ts_utc in payout_nonce_cold_start_within_tolerance.
		logger.Warn().
			Str("event", "payout_nonce_cold_start_within_tolerance").
			Str("from_address", sec.HotWalletAddress).
			Uint64("rpc_a_nonce", rpcA).
			Uint64("rpc_b_nonce", rpcB).
			Uint64("chosen_nonce", chosen).
			Str("ts_utc", coldStartTS).
			Send()
	}
	if err := payout.UpsertNonceCursor(ctx, db, sec.HotWalletAddress, chosen, rpcA, rpcB, coldStartTS); err != nil {
		return nil, nil, nil, fmt.Errorf("UpsertNonceCursor: %w", err)
	}

	// Build address service first — needed before NewMuxStep2.
	denyList, err := payout.NewDenyList(sec.HotWalletAddress)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("deny-list: %w", err)
	}
	pauseReader, err := payout.NewPauseReader(db)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("pause reader: %w", err)
	}
	svc, err := payout.NewAddressesService(db, sec, denyList, tokenStore, tokenStore, pauseReader, cfg.Payout.Tuning.AddressCoolingOffPeriod, logger)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("addresses service: %w", err)
	}
	// Wire live tuning so address cooling-off reads at write time.
	svc.Tuning = tuningProvider

	// Acquire the lease IMMEDIATELY before runner construction.
	state, _, err := payout.Acquire(ctx, db, cfg.Payout.Tuning.RunInterval, logger)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("Acquire lease: %w", err)
	}

	// Construct runner. Step 4 r1 closures:
	//   - Tuning is wired so MaxRowsPerRun/ConfirmationBlocks/
	//     LowBalance/LowNative reads come from the SIGHUP-reloadable
	//     snapshot at the top of every cycle ([code:r1-1]/
	//     [code:r1-2]/[arch:4.2]/[arch:4.3]/[sec:r1-2]/[sec:r1-3]).
	//   - LowBalanceThreshold/LowNativeThreshold also passed as
	//     static fields so a missing Tuning (test path) still has
	//     a sane fallback.
	//   - RunInterval is still captured here for the cadence ticker;
	//     SIGHUP changes to run_interval require restart (documented
	//     limitation per [arch:4.2]).
	runner, err := payout.NewRunner(payout.RunnerOptions{
		DB:                    db,
		Security:              sec,
		RPCs:                  rpcs,
		Signer:                signer,
		Claimer:               claimer,
		Logger:                logger,
		RunInterval:           cfg.Payout.Tuning.RunInterval,
		MaxRowsPerRun:         cfg.Payout.Tuning.MaxRowsPerRun,
		ConfirmationBlocks:    cfg.Payout.Tuning.ConfirmationBlocks,
		PerPayoutCapBaseUnits: cfg.Payout.Security.PerPayoutCapUSDCBaseUnits,
		PerDayCapBaseUnits:    cfg.Payout.Security.PerDayCapUSDCBaseUnits,
		LowBalanceThreshold:   cfg.Payout.Tuning.LowBalanceThreshold,
		LowNativeThreshold:    cfg.Payout.Tuning.LowNativeThreshold,
		Tuning:                tuningProvider,
		ChronicOutage:         chronicTracker,
	}, state)
	if err != nil {
		// Release the lease on construction failure so the next
		// process can acquire without waiting the stale window.
		_ = payout.Release(context.Background(), db, state, logger)
		return nil, nil, nil, fmt.Errorf("NewRunner: %w", err)
	}

	// Reorg poller is constructed and exposed via step2 for main.go
	// to ticker. Per SPEC §4.7 it shares the same RPCs and the same
	// lease — the runner cycle's heartbeat is the canonical liveness
	// signal.
	reorgPoller := &payout.ReorgPoller{
		DB:          db,
		RPCs:        rpcs,
		HotWallet:   sec.HotWalletAddress,
		PollWindow:  cfg.Payout.Tuning.ReorgPollWindow,
		RunInterval: cfg.Payout.Tuning.RunInterval,
		Tuning:      tuningProvider,
		Logger:      logger,
	}

	// Build the Step 2 mux — replaces NewMux. The abandon service
	// shares the same RPCs + signer + lease, and uses the runner's
	// RunInterval as the IsLeaseActive window.
	abandonSvc, err := payout.NewAbandonService(db, sec, rpcs, signer, cfg.Payout.Tuning.RunInterval, logger)
	if err != nil {
		_ = payout.Release(context.Background(), db, state, logger)
		return nil, nil, nil, fmt.Errorf("NewAbandonService: %w", err)
	}
	// Step 3 services: §4.8a flag-write primitive, §6.4.1 pause/
	// resume, §4.9 record-funding, §4.7 record-orphan, and the
	// background reaper for the §4.8a + §4.8c outboxes.
	flagWriter, err := payout.NewRuntimeFlagWriter(db, logger)
	if err != nil {
		_ = payout.Release(context.Background(), db, state, logger)
		return nil, nil, nil, fmt.Errorf("NewRuntimeFlagWriter: %w", err)
	}
	pauseSvc, err := payout.NewPauseResumeService(payout.PauseResumeOptions{
		Writer:      flagWriter,
		MinInterval: cfg.Payout.Security.PauseResumeMinInterval,
		Logger:      logger,
	})
	if err != nil {
		_ = payout.Release(context.Background(), db, state, logger)
		return nil, nil, nil, fmt.Errorf("NewPauseResumeService: %w", err)
	}
	fundingSvc, err := payout.NewFundingService(payout.FundingOptions{
		DB:               db,
		RPCs:             &rpcs,
		HotWalletAddress: sec.HotWalletAddress,
		USDCAddress:      payout.USDCContractAddressBase,
		Actor:            "operator_key:coordinator",
		Logger:           logger,
	})
	if err != nil {
		_ = payout.Release(context.Background(), db, state, logger)
		return nil, nil, nil, fmt.Errorf("NewFundingService: %w", err)
	}
	orphansSvc, err := payout.NewOrphansService(payout.OrphansOptions{
		DB:     db,
		Logger: logger,
	})
	if err != nil {
		_ = payout.Release(context.Background(), db, state, logger)
		return nil, nil, nil, fmt.Errorf("NewOrphansService: %w", err)
	}
	reaper, err := payout.NewReaper(payout.ReaperOptions{
		DB:        db,
		PauseSvc:  pauseSvc,
		TickEvery: cfg.Payout.Tuning.RunInterval,
		// §4.7 stale cutoff = 3 × run_interval. With Tuning wired,
		// ReapOnce reads 3 × Tuning.Snapshot().RunInterval per
		// cycle so SIGHUP changes land at the next tick (the ticker
		// cadence itself remains captured until restart).
		StaleAge: 3 * cfg.Payout.Tuning.RunInterval,
		Tuning:   tuningProvider,
		Logger:   logger,
	})
	if err != nil {
		_ = payout.Release(context.Background(), db, state, logger)
		return nil, nil, nil, fmt.Errorf("NewReaper: %w", err)
	}

	// Step 4 §7.4 — chain-balance worker. The haltRunner callback
	// calls runner.RequestHalt to stop the next cycle from running;
	// the in-flight broadcast (if any) still gets to complete since
	// the halt flag is read at the TOP of the next RunOnce, not
	// mid-cycle.
	//
	// Step 4 r1 [arch:4.1]/[sec:r1-1] convergent closure: the
	// previous wiring emitted the PAGE but DID NOT actually halt
	// the runner, so subsequent cycles continued after fake-funding
	// detection. SPEC §7.4 says drift beyond tolerance MUST halt.
	chainCfg := payout.ChainBalanceConfig{
		Interval:      cfg.Payout.Security.ChainReconInterval,
		ToleranceUSDC: cfg.Payout.Security.ChainReconToleranceUSDCBaseUnits,
		HotWalletAddr: sec.HotWalletAddress,
		USDCContract:  payout.USDCContractAddressBase,
	}
	chainWorker, err := payout.NewChainBalanceWorker(db, rpcs, chainCfg, func(reason string) {
		// RequestHalt is idempotent and emits payout_runner_halted
		// PAGE on the first invocation. Subsequent calls are no-ops
		// preserving the first reason.
		runner.RequestHalt(reason)
	}, logger)
	if err != nil {
		_ = payout.Release(context.Background(), db, state, logger)
		return nil, nil, nil, fmt.Errorf("NewChainBalanceWorker: %w", err)
	}

	// Step 4 §7.3 provider-token payouts read endpoint.
	payoutsHandler, err := payout.NewPayoutsHandler(payout.PayoutsHandlerOptions{
		DB:           db,
		Tokens:       tokenStore,
		RateLimitMin: 60, // mirror billing/earnings 60/min default
		Logger:       logger,
	})
	if err != nil {
		_ = payout.Release(context.Background(), db, state, logger)
		return nil, nil, nil, fmt.Errorf("NewPayoutsHandler: %w", err)
	}

	// Step 4 r2 [code:r2-1]/[sec:r2-1]/[arch:r2-4.1] CONVERGENT MAJOR
	// closure: shared RunNowController enforces run_now_min_interval
	// rate-limit and emits payout_run_now_invoked on EVERY outcome.
	// Uses the live tuningProvider so SIGHUP interval changes land at
	// the next invocation without restart.
	runNowCtrl, err := payout.NewRunNowController(
		runner,
		tuningProvider,
		cfg.Payout.Tuning.RunNowMinInterval, // fallback when tuning nil
		logger,
	)
	if err != nil {
		_ = payout.Release(context.Background(), db, state, logger)
		return nil, nil, nil, fmt.Errorf("NewRunNowController: %w", err)
	}

	mux, err := payout.NewMuxStep4(payout.Step4MuxOptions{
		Step3MuxOptions: payout.Step3MuxOptions{
			Step2MuxOptions: payout.Step2MuxOptions{
				Addresses:   svc,
				Abandon:     abandonSvc,
				Runner:      runner,
				RunNow:      runNowCtrl,
				OperatorKey: cfg.Auth.OperatorKey,
				Caps: payout.AbandonCaps{
					CancelMaxTipMultiplier:      cfg.Payout.Security.CancelMaxTipMultiplier,
					CancelMaxGasNativeWei:       cfg.Payout.Security.CancelMaxGasNativeWei,
					CancelMaxGasNativeWeiPer24h: cfg.Payout.Security.CancelMaxGasNativeWeiPer24h,
					AbandonRatePerHour:          cfg.Payout.Security.AbandonRatePerHour,
				},
				Fallback: billingFallback,
			},
			Pause:   pauseSvc,
			Funding: fundingSvc,
			Orphans: orphansSvc,
			// SPEC §4.8a actor format: "operator_key:<key_id>". The
			// raw key is not the id (it's a secret); use the prefix
			// of its sha-derived label. For Step 3+ we use a stable
			// non-secret label tied to the deployment.
			Actor: "operator_key:coordinator",
		},
		Payouts: payoutsHandler,
	})
	if err != nil {
		_ = payout.Release(context.Background(), db, state, logger)
		return nil, nil, nil, fmt.Errorf("payout mux: %w", err)
	}

	logger.Info().
		Str("hot_wallet_address", sec.HotWalletAddress).
		Dur("address_cooling_off_period", cfg.Payout.Tuning.AddressCoolingOffPeriod).
		Uint64("nonce_cursor", chosen).
		Msg("payout pipeline enabled (Step 3: §3.3 handler + §4.3 runner + §4.6 abandon + §4.7 reorg/record-orphan + §4.9 record-funding + §6.4.1 pause/resume + §4.8a reaper)")

	var withdrawalExec *payout.WithdrawalExecutor
	if cfg.Affiliate.WithdrawalsEnabled {
		if ws, ok := claimer.(payout.WithdrawalStore); ok {
			var rpcList []payout.RPCClient
			if rpcs.Primary != nil {
				rpcList = append(rpcList, rpcs.Primary)
			}
			if rpcs.Secondary != nil {
				rpcList = append(rpcList, rpcs.Secondary)
			}
			we, wErr := payout.NewWithdrawalExecutor(payout.WithdrawalExecutorOptions{
				Store:                 ws,
				RPCs:                  rpcList,
				Signer:                signer,
				HotWallet:             sec.HotWalletAddress,
				ConfirmationBlocks:    uint64(max(cfg.Payout.Tuning.ConfirmationBlocks, 2)),
				PerPayoutCapBaseUnits: cfg.Payout.Security.PerPayoutCapUSDCBaseUnits,
				Logger:                logger.With().Str("subsystem", "withdrawal_executor").Logger(),
			})
			if wErr != nil {
				_ = payout.Release(context.Background(), db, state, logger)
				return nil, nil, nil, fmt.Errorf("NewWithdrawalExecutor: %w", wErr)
			}
			withdrawalExec = we
		}
	}

	step2 := &payoutStep2{
		runner:         runner,
		withdrawalExec: withdrawalExec,
		reorg:          reorgPoller,
		state:          state,
		reaper:         reaper,
		chainWorker:    chainWorker,
		tuning:         tuningProvider,
		rpcs:           rpcs,
		chronic:        chronicTracker,
		stop: func(stopCtx context.Context) {
			// Codex Step 3 r1 [arch:3.1] MAJOR closure: shutdown
			// ordering is runner → poller → reaper → Release.
			// Each Stop returns bool; we release the lease only
			// when ALL THREE confirm clean exit. If any returned
			// false the runner OR the poller may still be holding
			// the chain-write critical section, and releasing the
			// lease would let the next process Acquire mid-write.
			//
			// Codex round-2 [arch:3.1-r2] MEDIUM closure (Step 2):
			// lease left to stale takeover (3 × run_interval) on
			// timeout per SPEC §4.8b.
			//
			// Step 4 adds chainWorker.Stop — read-only RPC worker
			// without lease implications, but we still want it to
			// drain before the runner so a final balance reconcile
			// gets a chance to fire on clean shutdown.
			_ = chainWorker.Stop(stopCtx)
			runnerClean := runner.Stop(stopCtx)
			pollerClean := reorgPoller.Stop(stopCtx)
			// Reaper has no lease to release but Stop must still
			// complete; we don't gate Release on its bool because
			// reaper.Stop hitting the timeout cannot corrupt
			// chain state.
			_ = reaper.Stop(stopCtx)
			if runnerClean && pollerClean {
				_ = payout.Release(stopCtx, db, state, logger)
			} else {
				logger.Warn().
					Str("event", "payout_runner_lease_left_to_stale_out").
					Str("holder_token_prefix", state.HolderToken[:8]).
					Bool("runner_clean", runnerClean).
					Bool("poller_clean", pollerClean).
					Msg("payout shutdown timed out before runner+poller drained; lease left for stale takeover (SPEC §4.8b)")
			}
		},
	}
	return svc, mux, step2, nil
}

// loadPayoutSigner selects the wallet-load path per SPEC §6.3.
//
// Production path (cfg.Payout.Security.DevMode = false):
//   - Resolve KEK from systemd CREDENTIALS_DIRECTORY (preferred)
//     OR from MACPROVIDER_PAYOUT_WALLET_KEK env var.
//   - LoadLocalFileSigner against the encrypted wallet file at
//     cfg.Payout.Security.EncryptedWalletPath.
//
// Dev path (cfg.Payout.Security.DevMode = true):
//   - Loads from MACPROVIDER_PAYOUT_WALLET_KEY_HEX_DEV_ONLY.
//   - Logs a loud warning. Config-validate enforces that
//     EncryptedWalletPath must be set in production mode; this
//     function double-checks DevMode == true before honoring the
//     env path so a misconfigured deploy can't silently downgrade
//     to dev semantics. Closes codex round-1 [sec:2.3] HIGH.
func loadPayoutSigner(cfg config.PayoutConfig, logger zerolog.Logger) (payout.Signer, error) {
	if !cfg.Security.DevMode {
		// Production path.
		if cfg.Security.EncryptedWalletPath == "" {
			return nil, fmt.Errorf("payout: encrypted_wallet_path required in production mode (SPEC §6.3)")
		}
		kek, err := resolvePayoutKEK()
		if err != nil {
			return nil, fmt.Errorf("payout: resolve KEK: %w", err)
		}
		// Codex round-2 [sec:r2-2.1] MEDIUM closure: zeroize KEK
		// on ALL paths (success + error). The defer wipes the
		// slice before returning from this function, so an error
		// during LoadLocalFileSigner doesn't leave KEK material
		// in heap longer than necessary.
		defer func() {
			for i := range kek {
				kek[i] = 0
			}
		}()
		signer, err := payout.LoadLocalFileSigner(payout.EncryptedWalletFile{
			Path:      cfg.Security.EncryptedWalletPath,
			OnDiskHex: cfg.Security.EncryptedWalletOnDiskHex,
		}, kek)
		if err != nil {
			return nil, fmt.Errorf("payout: LoadLocalFileSigner: %w", err)
		}
		logger.Info().
			Str("from_address", signer.FromAddress()).
			Str("wallet_path", cfg.Security.EncryptedWalletPath).
			Msg("payout signer loaded from encrypted wallet file (SPEC §6.3 production path)")
		return signer, nil
	}
	// Dev path — explicit opt-in only.
	rawHex := os.Getenv("MACPROVIDER_PAYOUT_WALLET_KEY_HEX_DEV_ONLY")
	if rawHex == "" {
		return nil, fmt.Errorf("payout: dev_mode=true but MACPROVIDER_PAYOUT_WALLET_KEY_HEX_DEV_ONLY not set")
	}
	raw, err := hexDecode(rawHex)
	if err != nil {
		return nil, fmt.Errorf("payout signer hex decode: %w", err)
	}
	// Codex round-2 [sec:r2-2.1] MEDIUM closure: zeroize the dev
	// plaintext on all paths.
	defer func() {
		for i := range raw {
			raw[i] = 0
		}
	}()
	signer, err := payout.NewLocalFileSignerFromKey(raw)
	if err != nil {
		return nil, fmt.Errorf("NewLocalFileSignerFromKey: %w", err)
	}
	logger.Warn().
		Str("from_address", signer.FromAddress()).
		Msg("PAYOUT SIGNER LOADED FROM DEV ENV VAR — payout.security.dev_mode=true — NOT FOR PRODUCTION (SPEC §6.3)")
	return signer, nil
}

// resolvePayoutKEK reads the AES-256 KEK from systemd
// LoadCredential= (preferred — directory in CREDENTIALS_DIRECTORY)
// or from the MACPROVIDER_PAYOUT_WALLET_KEK env var (hex-encoded).
// Returns exactly 32 bytes or an error.
func resolvePayoutKEK() ([]byte, error) {
	credDir := os.Getenv("CREDENTIALS_DIRECTORY")
	if credDir != "" {
		candidate := filepath.Join(credDir, "payout-wallet-kek")
		if buf, err := os.ReadFile(candidate); err == nil {
			// Accept both raw bytes (32 bytes) and hex (64 chars).
			trimmed := strings.TrimSpace(string(buf))
			if len(buf) == 32 {
				return buf, nil
			}
			if decoded, decErr := hexDecode(trimmed); decErr == nil && len(decoded) == 32 {
				return decoded, nil
			}
			return nil, fmt.Errorf("payout KEK at %s: unexpected format (want 32 bytes or 64 hex chars)", candidate)
		}
	}
	envHex := os.Getenv("MACPROVIDER_PAYOUT_WALLET_KEK")
	if envHex == "" {
		return nil, fmt.Errorf("payout KEK not found: set systemd LoadCredential=payout-wallet-kek OR env MACPROVIDER_PAYOUT_WALLET_KEK (hex)")
	}
	decoded, err := hexDecode(strings.TrimSpace(envHex))
	if err != nil {
		return nil, fmt.Errorf("MACPROVIDER_PAYOUT_WALLET_KEK hex decode: %w", err)
	}
	if len(decoded) != 32 {
		return nil, fmt.Errorf("MACPROVIDER_PAYOUT_WALLET_KEK must decode to 32 bytes (got %d)", len(decoded))
	}
	return decoded, nil
}

// hexDecode is the local shim for the signer-loading path.
func hexDecode(s string) ([]byte, error) {
	return hex.DecodeString(s)
}

// Codex Step 3 r1 [arch:3.1] MAJOR closure: the standalone
// startPayoutReorgPoller helper that used to live here is
// retired; the poller now owns its own Start/Stop lifecycle so
// the shutdown closure can wait for it to drain alongside the
// runner before the lease is released. See
// internal/payout/reorg.go for the Start/Stop primitives.

// startPayoutNoncePruner runs the SPEC §3.2 step 5 background
// cleanup at a steady cadence. Runs every minute; the actual
// retention is enforced inside PruneNonces against a fixed
// 10-minute window. Lifecycle is bound to shutdownCtx.
func startPayoutNoncePruner(ctx context.Context, svc *payout.AddressesService, logger zerolog.Logger) {
	if svc == nil {
		return
	}
	prune := func() {
		n, err := svc.PruneNonces(context.Background())
		if err != nil {
			logger.Warn().Err(err).Msg("payout address-nonce prune failed")
			return
		}
		if n > 0 {
			logger.Debug().Int64("deleted", n).Msg("payout address-nonce pruned")
		}
	}
	prune()
	go func() {
		ticker := time.NewTicker(time.Minute)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				prune()
			}
		}
	}()
}

func newHTTPServer(addr string, handler http.Handler) *http.Server {
	return &http.Server{
		Addr:              addr,
		Handler:           handler,
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       310 * time.Second,
		IdleTimeout:       120 * time.Second,
	}
}

func trustPoolCreatorAdminCredentials(configured []config.TrustedPoolsCreatorAdminCredentialConfig) ([]trustpool.CreatorAdminCredential, error) {
	credentials := make([]trustpool.CreatorAdminCredential, 0, len(configured))
	for i, credential := range configured {
		notBefore, err := time.Parse(time.RFC3339Nano, strings.TrimSpace(credential.NotBeforeUTC))
		if err != nil {
			return nil, fmt.Errorf("trusted_pools.creator_admin_credentials[%d].not_before_utc: %w", i, err)
		}
		expiresAt, err := time.Parse(time.RFC3339Nano, strings.TrimSpace(credential.ExpiresAtUTC))
		if err != nil {
			return nil, fmt.Errorf("trusted_pools.creator_admin_credentials[%d].expires_at_utc: %w", i, err)
		}
		credentials = append(credentials, trustpool.CreatorAdminCredential{
			CreatorAccountID: strings.TrimSpace(credential.CreatorAccountID),
			CredentialID:     strings.TrimSpace(credential.CredentialID),
			Token:            strings.TrimSpace(credential.Token),
			NotBeforeUTC:     notBefore.UTC(),
			ExpiresAtUTC:     expiresAt.UTC(),
			Status:           strings.TrimSpace(credential.Status),
		})
	}
	return credentials, nil
}

func creatorProviderServingCapable(registry *pool.Registry, providerID string) bool {
	if registry == nil || providerID == "" {
		return false
	}
	for _, provider := range registry.Snapshot() {
		if provider.ProviderID == providerID {
			return provider.ServingCapable()
		}
	}
	return false
}

// creatorProviderTokenAuthenticated reports whether providerID is connected
// under its SPEC-003 provider token with no pending receipt-key rotation. A
// self-serve creator admits on this, not ServingCapable, because an
// uncatalogued BYOM model only becomes routable once its offer binds to the
// pool, which needs membership first (SPEC-043-R006 0.3.0).
func creatorProviderTokenAuthenticated(registry *pool.Registry, providerID string) bool {
	if registry == nil || providerID == "" {
		return false
	}
	for _, provider := range registry.Snapshot() {
		if provider.ProviderID == providerID {
			return provider.AuthState == pool.AuthBearerValidated && len(provider.PendingReceiptPubkey) == 0
		}
	}
	return false
}

// trustPoolModelAcceptance is the SPEC-042-R015 / SPEC-005-R015 acceptance
// context: the configured pool-model pricing bounds (nil fails every entry
// closed) and the live catalog shadow/overlap probes.
func trustPoolModelAcceptance(bounds func() *poolmanifest.PoolModelPricingBounds, catalog interface {
	IsCatalogModelID(string) bool
	ArtifactPairInCatalog(string, string, []string) bool
}) func() poolmanifest.PoolModelAcceptanceContext {
	return func() poolmanifest.PoolModelAcceptanceContext {
		ctx := poolmanifest.PoolModelAcceptanceContext{PricingBounds: bounds()}
		if catalog != nil {
			ctx.IsCatalogModelID = catalog.IsCatalogModelID
			ctx.ArtifactInCatalog = catalog.ArtifactPairInCatalog
		}
		return ctx
	}
}

func poolModelPricingBounds(b *config.TrustedPoolsPoolModelPricingBounds) *poolmanifest.PoolModelPricingBounds {
	if b == nil {
		return nil
	}
	return &poolmanifest.PoolModelPricingBounds{
		MinPromptRatePerMtok:         b.MinPromptRatePerMtok,
		MaxPromptRatePerMtok:         b.MaxPromptRatePerMtok,
		MinPromptCacheHitRatePerMtok: b.MinPromptCacheHitRatePerMtok,
		MaxPromptCacheHitRatePerMtok: b.MaxPromptCacheHitRatePerMtok,
		MinCompletionRatePerMtok:     b.MinCompletionRatePerMtok,
		MaxCompletionRatePerMtok:     b.MaxCompletionRatePerMtok,
	}
}

func loadTrustedPools(ctx context.Context, db *sql.DB, cfg config.TrustedPoolsConfig, poolModelAcceptance func() poolmanifest.PoolModelAcceptanceContext, logger zerolog.Logger) (*trustpool.Store, *trustpool.Registry, bool, error) {
	providerOwnerKeys, err := trustpool.ParseProviderOwnerPublicKeys(cfg.ProviderOwnerPublicKeys)
	if err != nil {
		return nil, nil, false, fmt.Errorf("trusted pools provider owner public keys: %w", err)
	}
	storeOpts := []trustpool.StoreOption{
		trustpool.WithProductionActivationGate(trustpool.ProductionActivationGate{
			AllowedLaunchEnvironments: cfg.ProductionActivation.AllowedLaunchEnvironments,
			RootCustodyHashes:         cfg.ProductionActivation.RootCustodyHashes,
			RootCustodyClasses:        cfg.ProductionActivation.RootCustodyClasses,
			EvidenceSHA256:            cfg.ProductionActivation.EvidenceSHA256,
		}),
	}
	if len(providerOwnerKeys) > 0 {
		storeOpts = append(storeOpts, trustpool.WithProviderOwnerPublicKeys(providerOwnerKeys))
	}
	if cfg.ManifestAcceptanceWitnessPath != "" {
		storeOpts = append(storeOpts, trustpool.WithManifestAcceptanceWitnessPath(cfg.ManifestAcceptanceWitnessPath))
	}
	if poolModelAcceptance != nil {
		storeOpts = append(storeOpts, trustpool.WithPoolModelAcceptance(poolModelAcceptance))
	}
	store, err := trustpool.NewStore(db, storeOpts...)
	if err != nil {
		if errors.Is(err, trustpool.ErrMalformedDurableEvent) {
			logger.Error().Err(err).Msg("trusted pools durable migration failed; pool support disabled")
			return nil, nil, false, nil
		}
		return nil, nil, false, err
	}
	reconstructed, err := store.Reconstruct(ctx)
	if err != nil {
		logger.Error().Err(err).Msg("trusted pools durable reconstruction failed; pool support disabled")
		return nil, nil, false, nil
	}
	registry, err := reconstructed.BuildRegistry()
	if err != nil {
		logger.Error().Err(err).Msg("trusted pools routeable registry build failed; pool support disabled")
		return nil, nil, false, nil
	}
	if store.ProductionActivationEnabled() {
		// SPEC-042: a production-activated coordinator never routes a pool
		// whose root launch_environment is candidate.
		registry.RejectCandidateLaunchEnvironment()
	}
	// SPEC-042-R016: the recorded owner account each attestation matches.
	registry.SetProviderOwnerAccounts(cfg.ProviderOwnerAccountIDs)
	logger.Info().
		Int("pool_count", len(reconstructed.Pools)).
		Msg("trusted pools durable state reconstructed and routing enabled")
	return store, registry, true, nil
}

func listenAddress(host string, port int) string {
	return net.JoinHostPort(host, strconv.Itoa(port))
}

func operatorMetricsHandler(operatorKey string, registry *prom.Registry) http.Handler {
	metrics := promhttp.HandlerFor(registry, promhttp.HandlerOpts{})
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !auth.OperatorOnlyBearerMatches(r.Header, operatorKey) {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"error":{"code":"unauthorized","message":"operator bearer token required"}}` + "\n"))
			return
		}
		metrics.ServeHTTP(w, r)
	})
}

func withPortalSessionMe(base http.Handler, store *auth.Store) http.Handler {
	mux := http.NewServeMux()
	mux.Handle("/v1/portal/session", auth.NewPortalSessionMeHandler(store))
	mux.Handle("/", base)
	return mux
}

func buyerHandlerWithOptionalProviderEndpoints(base http.Handler, enabled bool, register, hardwareEvidence, enroll http.HandlerFunc, providerWallet, malibuAccrual, malibuRewardAudit http.Handler) http.Handler {
	mux := http.NewServeMux()
	if enabled {
		mux.HandleFunc("/v1/providers/register", register)
		mux.HandleFunc("/v1/providers/hardware-evidence", hardwareEvidence)
	}
	if providerWallet != nil {
		mux.Handle("/v1/provider/wallet", providerWallet)
	} else {
		mux.Handle("/v1/provider/wallet", walletMutationGuardHandler())
	}
	if enroll != nil {
		mux.HandleFunc("/v1/enroll", enroll)
	}
	if malibuAccrual != nil {
		mux.Handle("/v1/provider/malibu-accrual", malibuAccrual)
	}
	if malibuRewardAudit != nil {
		mux.Handle("/v1/provider/malibu-reward-audit", malibuRewardAudit)
	}
	mux.Handle("/", base)
	return mux
}

// appAttestRecordLookup reads a provider's SPEC-033 App Attest record for
// SPEC-049-R033 through the recorder connection, with a short bound because
// posture verification runs under the provider's session lock.
func appAttestRecordLookup(store *onboarding.PGStore) relayblind.AppAttestKeyLookup {
	return func(ctx context.Context, providerID string) ([]byte, []byte, bool, error) {
		ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
		defer cancel()
		key, ok, err := store.RecordedAppAttestKey(ctx, providerID)
		return key.KeyID, key.PublicKey, ok, err
	}
}

// withProviderAppAttest mounts the SPEC-033 §5.7.1 provider App Attest
// endpoints when the app-track routes are enabled.
func withProviderAppAttest(base http.Handler, challenge, submit http.HandlerFunc) http.Handler {
	if challenge == nil || submit == nil {
		return base
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/providers/app-attest/challenge", challenge)
	mux.HandleFunc("/v1/providers/app-attest", submit)
	mux.Handle("/", base)
	return mux
}

func withReferralValidation(base http.Handler, validate http.HandlerFunc) http.Handler {
	if validate == nil {
		return base
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/referrals/validate", validate)
	mux.Handle("/", base)
	return mux
}

func withMDMDeviceBinding(base http.Handler, bind http.HandlerFunc) http.Handler {
	if bind == nil {
		return base
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/mdm/device-binding", bind)
	mux.Handle("/", base)
	return mux
}

func withReferralAdvocacy(base http.Handler, status, challenge, verify http.HandlerFunc) http.Handler {
	if status == nil && challenge == nil && verify == nil {
		return base
	}
	mux := http.NewServeMux()
	if status != nil {
		mux.HandleFunc("/v1/provider/referrals", status)
	}
	if challenge != nil {
		mux.HandleFunc("/v1/provider/referrals/x/challenge", challenge)
	}
	if verify != nil {
		mux.HandleFunc("/v1/provider/referrals/x/verify", verify)
	}
	mux.Handle("/", base)
	return mux
}

func newReferralValidationHandler(store referralapi.ValidationStore, policy auth.ReferralPolicy, trustedProxies []netip.Prefix, requestAccessURL string, metrics referralapi.ReferralMetrics) *referralapi.ValidationHandler {
	return &referralapi.ValidationHandler{
		Store:            store,
		Policy:           policy,
		PublicLimiter:    referralapi.NewBoundedLimiter(30, time.Minute, 4096),
		ValidateSlots:    make(chan struct{}, 4),
		RequestAccessURL: strings.TrimSpace(requestAccessURL),
		Metrics:          metrics,
		SourceIP: func(r *http.Request) string {
			return onboarding.ClientIP(r, trustedProxies)
		},
	}
}

// buildEnrollHandler constructs the MDM enrollment handler for POST /v1/enroll.
// Called only when tier2.mdm.enrollment_base_url is configured.
func buildEnrollHandler(cfg config.Config, logger zerolog.Logger) *onboarding.EnrollHandler {
	mdmCfg := cfg.Tier2.MDM
	eh := &onboarding.EnrollHandler{
		MDMConfig: mdm.Config{
			EnrollmentBaseURL: mdmCfg.EnrollmentBaseURL,
			MDMServerURL:      mdmCfg.MDMServerURL,
			SCEPUrl:           mdmCfg.SCEPUrl,
			PushTopic:         mdmCfg.PushTopic,
		},
		Logger: logger,
	}
	if mdmCfg.ProfileSignerCertPath != "" && mdmCfg.ProfileSignerKeyPath != "" {
		signer, err := onboarding.NewFileProfileSigner(mdmCfg.ProfileSignerCertPath, mdmCfg.ProfileSignerKeyPath)
		if err != nil {
			logger.Error().Err(err).
				Str("cert_path", mdmCfg.ProfileSignerCertPath).
				Str("key_path", mdmCfg.ProfileSignerKeyPath).
				Msg("MDM profile signer init failed — profiles will be served unsigned")
		} else {
			eh.Signer = signer
			logger.Info().Msg("MDM enrollment profile CMS signer loaded")
		}
	}
	return eh
}

func malibuAccrualHandler(cfg config.Config, tokenStore *auth.Store, rewardsDB, payoutDB *sql.DB, connectivity rewards.ProviderConnectivity, hardwareEvidence autotune.EvidenceStore, logger zerolog.Logger) http.Handler {
	if rewardsDB == nil {
		return nil
	}
	return rewards.NewAccrualHandler(rewards.AccrualHandlerDeps{
		DB:                    rewardsDB,
		PayoutDB:              payoutDB,
		TokenStore:            tokenStore,
		RequireProviderTokens: cfg.Auth.RequireProviderTokens,
		Config:                coordinatorRewardsConfig(cfg),
		Connectivity:          connectivity,
		HardwareEvidence:      hardwareEvidence,
		Logger:                logger,
	})
}

func malibuRewardAuditHandler(cfg config.Config, tokenStore *auth.Store, rewardsDB *sql.DB, limiter *rewards.RewardAuditLimiter) http.Handler {
	if rewardsDB == nil {
		return nil
	}
	return rewards.NewRewardAuditHandler(rewards.AuditHandlerDeps{
		DB:                    rewardsDB,
		TokenStore:            tokenStore,
		RequireProviderTokens: cfg.Auth.RequireProviderTokens,
		Limiter:               limiter,
	})
}

func malibuRewardAuditAdminHandler(cfg config.Config, rewardsDB *sql.DB) http.Handler {
	if rewardsDB == nil {
		return nil
	}
	return rewards.NewRewardAuditAdminHandler(rewards.AuditHandlerDeps{
		DB:          rewardsDB,
		OperatorKey: cfg.Auth.OperatorKey,
	})
}

func providerWalletHandler(cfg config.Config, tokenStore *auth.Store, rewardsDB, payoutDB *sql.DB, connectivity rewards.ProviderConnectivity, limiter *rewards.RewardAuditLimiter, hardwareEvidence autotune.EvidenceStore, logger zerolog.Logger) http.Handler {
	return rewards.NewWalletStatusHandler(rewards.WalletHandlerDeps{
		RewardsDB:             rewardsDB,
		PayoutDB:              payoutDB,
		TokenStore:            tokenStore,
		RequireProviderTokens: cfg.Auth.RequireProviderTokens,
		Config:                coordinatorRewardsConfig(cfg),
		Connectivity:          connectivity,
		Limiter:               limiter,
		HardwareEvidence:      hardwareEvidence,
		Logger:                logger,
	})
}

func coordinatorRewardsConfig(cfg config.Config) rewards.Config {
	hotWalletAddress := strings.TrimSpace(cfg.Payout.Security.HotWalletAddress)
	if canonical, err := payout.CanonicalizeEIP55(hotWalletAddress); err == nil {
		hotWalletAddress = canonical
	}
	rewardsCfg := rewards.Config{
		Enabled:                      cfg.MalibuEmission.Enabled,
		BootstrapTickEnabled:         cfg.MalibuEmission.BootstrapTickEnabled,
		EpochEnabled:                 cfg.MalibuEmission.EpochEnabled,
		WriterDSN:                    cfg.MalibuEmission.WriterDSN,
		TickInterval:                 time.Duration(cfg.MalibuEmission.TickIntervalSeconds) * time.Second,
		UsefulWorkEnabled:            cfg.MalibuEmission.UsefulWorkEnabled,
		UsefulWorkInterval:           time.Duration(cfg.MalibuEmission.UsefulWorkIntervalSeconds) * time.Second,
		ProviderDailyCapMALIBU:       cfg.MalibuEmission.ProviderDailyCapMALIBU,
		WalletDailyCapMALIBU:         cfg.MalibuEmission.WalletDailyCapMALIBU,
		UsefulWorkMALIBUPer1KCredits: cfg.MalibuEmission.UsefulWorkMALIBUPer1KCredits,
		SQLitePayoutDBPath:           cfg.MalibuEmission.SQLitePayoutDBPath,
		PayoutHotWalletAddress:       hotWalletAddress,
		WalletMirrorInterval:         time.Duration(cfg.MalibuEmission.WalletMirrorIntervalSeconds) * time.Second,
		UnlockEvalInterval:           time.Duration(cfg.MalibuEmission.UnlockEvalIntervalSeconds) * time.Second,
		MaxSerializableRetries:       cfg.MalibuEmission.MaxSerializableRetries,
		BaseUSDCBalanceRPCURLs:       cfg.MalibuEmission.BaseUSDCBalanceRPCURLs,
	}
	if rewardsCfg.SQLitePayoutDBPath == "" {
		rewardsCfg.SQLitePayoutDBPath = cfg.Storage.DBPath
	}
	return rewardsCfg
}

func configuredPayoutReadDB(cfg config.Config, billingReadDB *sql.DB) (*sql.DB, func(), error) {
	if billingReadDB == nil {
		return nil, nil, errors.New("billing read DB is required")
	}
	rewardsCfg := coordinatorRewardsConfig(cfg)
	payoutPath := strings.TrimSpace(rewardsCfg.SQLitePayoutDBPath)
	if payoutPath == "" || sameFilePath(payoutPath, cfg.Storage.DBPath) {
		return billingReadDB, func() {}, nil
	}
	payoutStore, err := requestlog.OpenStoreReadOnly(payoutPath)
	if err != nil {
		return nil, nil, err
	}
	return payoutStore.DB(), func() { _ = payoutStore.Close() }, nil
}

func configuredModelAdmissionRouteReadStore(cfg config.Config, writer *providerws.SQLiteModelAdmissionStore) (providerws.ModelAdmissionStore, func(), error) {
	if writer == nil {
		return nil, nil, errors.New("model admission writer store is required")
	}
	readStore, err := requestlog.OpenStoreReadOnly(cfg.Storage.DBPath)
	if err != nil {
		return nil, nil, err
	}
	modelAdmissionReadStore, err := providerws.NewSQLiteModelAdmissionReadStore(readStore.DB())
	if err != nil {
		_ = readStore.Close()
		return nil, nil, err
	}
	return modelAdmissionReadStore, func() { _ = readStore.Close() }, nil
}

func sameFilePath(a, b string) bool {
	a = strings.TrimSpace(a)
	b = strings.TrimSpace(b)
	if a == "" || b == "" {
		return a == b
	}
	absA, errA := filepath.Abs(a)
	absB, errB := filepath.Abs(b)
	if errA == nil && errB == nil {
		return filepath.Clean(absA) == filepath.Clean(absB)
	}
	return filepath.Clean(a) == filepath.Clean(b)
}

// modelAdmissionSubmissionsEnv is the #1248 staged-rollout switch for the
// SPEC-047 offer-submit surface. Accepted values are "" (unset), "enabled",
// and "disabled"; any other value is a misconfiguration and refuses to boot
// rather than silently leaving submissions on.
const modelAdmissionSubmissionsEnv = "MACPROVIDER_MODEL_ADMISSION_SUBMISSIONS"

func modelAdmissionSubmissionsDisabled(raw string) (bool, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", "enabled":
		return false, nil
	case "disabled":
		return true, nil
	default:
		return false, fmt.Errorf("%s must be \"enabled\" or \"disabled\"", modelAdmissionSubmissionsEnv)
	}
}

func walletMutationGuardHandler() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("Cache-Control", "no-store")
			w.WriteHeader(http.StatusNotImplemented)
			_, _ = w.Write([]byte(`{"error":"wallet_change_requires_spec_027"}` + "\n"))
			return
		}
		w.Header().Set("Allow", "POST")
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusMethodNotAllowed)
		_, _ = w.Write([]byte(`{"error":"method_not_allowed"}` + "\n"))
	})
}

var configureDefaultStrict = tier2.ConfigureDefaultStrict

// reloadBillingConfigV05 is the SIGHUP billing snapshot step; tests replace it
// to inject a billing failure.
var reloadBillingConfigV05 = (*billing.Store).ReloadBillingConfigV05

// activeReleaseBindingGuard is the #608 post-load Tier-2 guard shared by the
// SIGHUP reload and --validate-autotune-release.
func activeReleaseBindingGuard(autotuneCatalog *autotune.Catalog) func(*tier2.Catalog) error {
	return func(next *tier2.Catalog) error {
		return catalogbind.RequireActiveReleaseBinding(autotuneCatalog, next)
	}
}

// tier2CatalogIdentity names the Tier-2 catalog actually loaded: its signed
// catalog_id and the SHA-256 of the exact signed bytes accepted. Both are ""
// when no active catalog is loaded.
func tier2CatalogIdentity(c *tier2.Catalog) (catalogID, sha string) {
	if c == nil {
		return "", ""
	}
	id, raw, ok := c.CatalogSnapshot()
	if !ok {
		return "", ""
	}
	sum := sha256.Sum256(raw)
	return id, hex.EncodeToString(sum[:])
}

func validateAutotuneRuntimeEconomics(feeds buyer.AutotuneFeeds, cfg config.Config) error {
	return buyer.ValidateRuntimeRateCardParity(feeds, cfg.Rewards, cfg.Stats.Rollup.UsdPerMillionCredits)
}

func candidateAutotuneFeedsForRuntimeParity(buyerServer *buyer.Server, haveReloadedAutotune bool, reloadedAutotuneFeeds buyer.AutotuneFeeds) buyer.AutotuneFeeds {
	if haveReloadedAutotune {
		return reloadedAutotuneFeeds
	}
	if buyerServer == nil {
		return buyer.AutotuneFeeds{}
	}
	return buyerServer.CurrentAutotuneFeeds()
}

// reloadStartupTrustedPoolsProductionActivation holds the boot-time
// trusted_pools.production_activation and manifest_acceptance_witness_path. The
// trust-pool store builds its production gate and witness path once at startup,
// so a SIGHUP that changes either would report a config as applied that is not
// in force; such a reload is rejected instead. Nil (tests, or before boot
// finishes) skips the matching check.
var reloadStartupTrustedPoolsProductionActivation atomic.Pointer[config.TrustedPoolsProductionActivationConfig]
var reloadStartupTrustedPoolsManifestWitnessPath atomic.Pointer[string]

// trustedPoolsProductionActivationChanged compares two production activation
// configs by their normalized content, so whitespace or ordering differences
// in a list are not a change.
func trustedPoolsProductionActivationChanged(startup, next config.TrustedPoolsProductionActivationConfig) bool {
	norm := func(values []string) []string {
		out := make([]string, 0, len(values))
		for _, v := range values {
			if v = strings.TrimSpace(v); v != "" {
				out = append(out, v)
			}
		}
		sort.Strings(out)
		return out
	}
	normMap := func(values map[string]string) map[string]string {
		out := make(map[string]string, len(values))
		for k, v := range values {
			out[strings.TrimSpace(k)] = strings.TrimSpace(v)
		}
		return out
	}
	return strings.TrimSpace(startup.EvidenceSHA256) != strings.TrimSpace(next.EvidenceSHA256) ||
		!reflect.DeepEqual(norm(startup.AllowedLaunchEnvironments), norm(next.AllowedLaunchEnvironments)) ||
		!reflect.DeepEqual(norm(startup.RootCustodyHashes), norm(next.RootCustodyHashes)) ||
		!reflect.DeepEqual(normMap(startup.RootCustodyClasses), normMap(next.RootCustodyClasses))
}

func reloadTier2Config(configPath string, startupTier2 config.Tier2Config, logger zerolog.Logger, wsServer *providerws.Server, buyerServer *buyer.Server, autotuneCatalog *autotune.Catalog, billingStores ...*billing.Store) {
	reloadCoordinatorConfig(configPath, "", startupTier2, logger, wsServer, buyerServer, autotuneCatalog, nil, nil, billingStores...)
}

func compatibilityPolicyModeForConfig(policy config.CompatibilitySetConfig) string {
	if !policy.Configured() {
		return "unconfigured"
	}
	return "repository"
}

// warnDeprecatedCompatibilityFields keeps old configs loading while saying
// that accepted_ids / first_hop_bridge_ids no longer affect admission
// (SPEC-002-R004: target repository plus exact revocations).
func warnDeprecatedCompatibilityFields(logger zerolog.Logger, policy config.CompatibilitySetConfig) {
	if fields := policy.DeprecatedFields(); len(fields) != 0 {
		logger.Warn().
			Strs("deprecated_fields", fields).
			Msg("coordinator.compatibility_set fields are deprecated and ignored; admission is the target_id repository minus exact revoked_ids")
	}
}

func reloadCoordinatorConfig(configPath, configOverlay string, startupTier2 config.Tier2Config, logger zerolog.Logger, wsServer *providerws.Server, buyerServer *buyer.Server, autotuneCatalog *autotune.Catalog, autotuneEvidenceStore autotune.EvidenceStore, trustPoolAdminReloader trustpool.CreatorAdminConfigReloader, billingStores ...*billing.Store) {
	// SPEC-016 v0.1.23 §6.5: the general SIGHUP reload must not parse,
	// env-resolve, or validate payout.security.*, and a payout.* key
	// edited on disk must not reject a tier2/billing reload. Payout
	// tuning has its own dedicated SIGHUP listener
	// (startPayoutSIGHUPListener); this path never applies payout fields.
	cfg, configDigests, err := config.LoadForSIGHUPReloadWithOverlayDigests(configPath, configOverlay)
	if err != nil {
		logger.Error().Err(err).Msg("tier2 config reload rejected")
		return
	}
	if baseline := reloadStartupOnlyBaseline.Load(); baseline != nil {
		if changed := startupOnlyConfigDrift(*baseline, cfg); len(changed) > 0 {
			logger.Error().Strs("sections", changed).Msg("config reload rejected: startup-only config changed and requires a restart")
			return
		}
	}
	configLoadedAt := time.Now()
	// #1268 SIGHUP autotune feed reload: re-parse + verify the signed feed set so
	// an operator can re-stamp/refresh the rate-card/candidate/demand-rank feeds
	// (e.g. a freshness renewal) without a coordinator restart. Baseline is the
	// LIVE catalog (a prior successful reload may have advanced it past the boot
	// pointer in autotuneCatalog), so telemetry-drift, the hello-gate check, and
	// the tier2 binding all validate against the catalog actually in force.
	// Fail-closed — any parse/rejected-id/previous-catalog error keeps the prior
	// catalog + served bytes; the swap lands only after the tier2 reload succeeds.
	effectiveAutotuneCatalog := autotuneCatalog
	if live := wsServer.CurrentAutotuneCatalog(); live != nil {
		effectiveAutotuneCatalog = live
	}
	var reloadedAutotuneCatalog *autotune.Catalog
	var reloadedAutotuneCompatible []*autotune.Catalog
	var reloadedAutotuneFeeds buyer.AutotuneFeeds
	var stageNativeMTPCanaryBank func()
	haveReloadedAutotune := false
	if strings.TrimSpace(cfg.AutotuneFeeds.AutotuneCandidatesPath) != "" {
		if feeds, catalog, compatible, aerr := loadAutotuneCatalogForReload(cfg.AutotuneFeeds); aerr != nil {
			logger.Error().Err(aerr).Msg("autotune feed reload rejected; keeping prior catalog and served feeds")
		} else if stage, berr := wsServer.PrepareNativeMTPCanaryBankReload(feeds.NativeMTP.ReleaseID, feeds.NativeMTP.SelftestBankJSON, feeds.NativeMTP.SelftestBankSig); berr != nil {
			// SPEC-031-R033: the canary bank moves with the release.
			// A release whose bank the canary cannot verify never goes live,
			// so no provider is offered a bank the canary would reject.
			logger.Error().Err(berr).Msg("autotune feed reload rejected; keeping prior catalog, served feeds and native MTP canary bank")
		} else {
			reloadedAutotuneCatalog = catalog
			reloadedAutotuneCompatible = compatible
			reloadedAutotuneFeeds = feeds
			stageNativeMTPCanaryBank = stage
			effectiveAutotuneCatalog = catalog
			haveReloadedAutotune = true
		}
	} else if effectiveAutotuneCatalog != nil {
		// Config cleared the feed paths but a catalog is live. Disabling autotune
		// admission mid-flight is a boot-only operation (it would fail-open the
		// hello gate), so the live catalog + served bytes are kept and a restart
		// is required to disable — logged rather than silently ignored.
		logger.Warn().Msg("autotune feed paths cleared on reload; keeping the live catalog (disable requires a restart)")
	}
	telemetryDrift, err := telemetryDriftEvaluatorForReload(cfg, effectiveAutotuneCatalog, autotuneEvidenceStore)
	if err != nil {
		logger.Error().Err(err).Msg("proof_of_weights config reload rejected")
		return
	}
	if cfg.ProofOfWeights.RequireAutotuneHelloGate && (effectiveAutotuneCatalog == nil || autotuneEvidenceStore == nil) {
		logger.Error().Msg("proof_of_weights config reload rejected: autotune hello gate dependencies are not wired")
		return
	}
	var creatorAdminCredentials []trustpool.CreatorAdminCredential
	if trustPoolAdminReloader != nil {
		creatorAdminCredentials, err = trustPoolCreatorAdminCredentials(cfg.TrustedPools.CreatorAdminCredentials)
		if err != nil {
			logger.Error().Err(err).Msg("trusted pools creator admin config reload rejected")
			return
		}
	}
	applyTrustedPools, err := prepareTrustedPoolsReload(cfg.TrustedPools)
	if err != nil {
		logger.Error().Err(err).Msg("trusted pools config reload rejected")
		return
	}
	if tier2StartupFieldsChangedWithLogger(startupTier2, cfg.Tier2, logger) {
		logger.Error().Msg("tier2 config reload rejected: startup-only tier2 fields require restart")
		return
	}
	if startup := reloadStartupTrustedPoolsProductionActivation.Load(); startup != nil &&
		trustedPoolsProductionActivationChanged(*startup, cfg.TrustedPools.ProductionActivation) {
		logger.Error().
			Str("field", "trusted_pools.production_activation").
			Msg("config reload rejected: trusted_pools.production_activation is startup-only and requires a restart")
		return
	}
	if startup := reloadStartupTrustedPoolsManifestWitnessPath.Load(); startup != nil &&
		strings.TrimSpace(*startup) != strings.TrimSpace(cfg.TrustedPools.ManifestAcceptanceWitnessPath) {
		logger.Error().
			Str("field", "trusted_pools.manifest_acceptance_witness_path").
			Msg("config reload rejected: trusted_pools.manifest_acceptance_witness_path is startup-only and requires a restart")
		return
	}
	if err := validateAutotuneRuntimeEconomics(candidateAutotuneFeedsForRuntimeParity(buyerServer, haveReloadedAutotune, reloadedAutotuneFeeds), cfg); err != nil {
		logger.Error().Err(err).Msg("autotune runtime economics reload rejected")
		return
	}
	if err := wsServer.StartupOnlyReloadDrift(cfg); err != nil {
		logger.Error().Err(err).Msg("config reload rejected: startup-only field requires a restart")
		return
	}
	warnDeprecatedCompatibilityFields(logger, cfg.Coordinator.CompatibilitySet)
	compatibilityReload, err := wsServer.BeginCompatibilitySetPolicyReload(cfg.Coordinator.CompatibilitySet)
	if err != nil {
		logger.Error().Err(err).Msg("compatibility_set config reload rejected")
		return
	}
	compatibilityPublished := false
	defer func() {
		if !compatibilityPublished {
			compatibilityReload.Abort()
		}
	}()

	// M3-8d (audit TEST-4): build a fresh *Catalog and atomically swap the
	// package singleton, rather than mutating the in-place global. A reader
	// holding the old pointer mid-VerifyProviderHash completes against the
	// old (still-valid) catalog; the next call lands on the new one. If
	// ConfigureStrict on the new *Catalog fails, the SIGHUP is rejected
	// and the in-flight singleton is left untouched — same semantics as
	// the pre-M3-8d in-place mutation, but without the SIGHUP-reload race
	// the audit flagged on catalog.go:81-84.
	//
	// M3-8d fixup (codex MED): build + validate + require_hash_verified
	// post-condition + swap now happen atomically inside
	// ConfigureDefaultStrict so this path cannot be bypassed by a future
	// caller skipping a step.
	//
	// #608 Partial: the optional guard rejects a reload that would install
	// Tier-2 rows conflicting with the in-memory autotune admission catalog
	// before the package singleton is swapped.
	reloadedTier2, err := configureDefaultStrict(cfg.Tier2, logger, activeReleaseBindingGuard(effectiveAutotuneCatalog))
	if err != nil {
		logger.Error().Err(err).Msg("tier2 config reload rejected")
		return
	}
	// The Tier-2 config, the buyer/WS Tier-2 views and the billing output
	// ceiling are applied only after the fallible billing snapshot below
	// commits: a rejected reload leaves every one of them as it was.
	billingSnapshotCommitted := false
	var billingSnapshotID int64
	if len(billingStores) > 0 && billingStores[0] != nil {
		// R3 fix (ARCH-H1): snapshot + flag-change audit + in-memory
		// publish are now ONE atomic operation in
		// billing.Store.ReloadBillingConfig. If COMMIT fails, the
		// snapshot is not written, the flag-change audit is not
		// written, and the force-void flag stays at its prior value.
		// Only AFTER COMMIT do we publish the rewards / settlement
		// in-memory configs that depend on the snapshot id.
		snapshotID, err := reloadBillingConfigV05(billingStores[0],
			context.Background(),
			cfg.Rewards,
			cfg.Billing.QuarantineResolutionForceVoidEnabled,
			cfg.Billing.QuarantineResolutionForceCreditEnabled,
			int64(cfg.Billing.ForceCreditSettlementHoldSeconds),
			"sighup",
			time.Now().UTC(),
		)
		if err != nil {
			logger.Error().Err(err).Msg("billing config reload rejected (snapshot + flag audit atomic)")
			// Nothing this reload staged (Tier-2 catalog, admission
			// catalog, canary bank) may be promoted by a later publication.
			wsServer.DiscardStagedRelease()
			// Fail closed: a rejected reload never leaves the one-time
			// ceiling restatement reachable.
			if offErr := billingStores[0].SetCeilingRestatementEnabled(context.Background(), false, "sighup"); offErr != nil {
				logger.Error().Err(offErr).Msg("billing ceiling-restatement flag could not be forced off after a rejected reload")
			}
			return
		}
		// SPEC-005-R013 I2: the committed table is published below together
		// with this reload's served feeds (PublishEconomics), never ahead of
		// them.
		billingSnapshotCommitted, billingSnapshotID = true, snapshotID
		billingStores[0].SetSettlementConfig(cfg.Settlement)
		billingStores[0].SetEvidenceRetentionOptions(billing.EvidenceRetentionOptionsFromConfig(cfg.Billing.Retention, cfg.Settlement))
		billingStores[0].SetLedgerRollupOptions(billing.LedgerRollupOptionsFromConfig(cfg.Billing.LedgerRollup, cfg.Billing.Retention, cfg.Settlement, cfg.Storage.RequestLogRetentionDays))
		if err := billingStores[0].SetCeilingRestatementEnabled(context.Background(), cfg.Billing.CeilingRestatementEnabled, "sighup"); err != nil {
			logger.Error().Err(err).Msg("billing ceiling-restatement flag reload rejected")
		}
		logger.Info().
			Bool("billing.quarantine_resolution_force_void_enabled", cfg.Billing.QuarantineResolutionForceVoidEnabled).
			Bool("billing.quarantine_resolution_force_credit_enabled", cfg.Billing.QuarantineResolutionForceCreditEnabled).
			Bool("billing.ceiling_restatement_enabled", cfg.Billing.CeilingRestatementEnabled).
			Int("billing.force_credit_settlement_hold_seconds", cfg.Billing.ForceCreditSettlementHoldSeconds).
			Str("event", "spec005_v0_4_route_layer_flag_reload").
			Msg("quarantine force-void route-layer flag reloaded")
	}
	wsServer.SetTier2Config(cfg.Tier2)
	buyerServer.SetTier2Config(cfg.Tier2)
	if len(billingStores) > 0 && billingStores[0] != nil {
		billingStores[0].SetOutputBytesPerTokenCeiling(cfg.Tier2.OutputBytesPerTokenCeiling)
	}
	if haveReloadedAutotune {
		// #1268 MED-1: publish the autotune catalog + served feed bytes only
		// AFTER every fallible reload step above (telemetry-drift build, tier2
		// binding, billing snapshot) has succeeded, and adjacent to the
		// telemetry-drift evaluator swap below. telemetryDrift was already built
		// against reloadedAutotuneCatalog (effectiveAutotuneCatalog), so the live
		// catalog and the evaluator that captured its pointer now land together
		// with no early `return` between them — a mid-reload billing failure can
		// no longer leave the new catalog live while the drift evaluator still
		// holds the old one. The tier2 reload above already validated
		// RequireActiveReleaseBinding against reloadedAutotuneCatalog, so this
		// swap cannot install a catalog that conflicts with the applied tier2
		// rows. The WS admission catalog and the buyer-served feed bytes swap
		// together. The native-MTP canary bank transition is staged here and
		// applied by the same publication that swaps the catalog, under the
		// catalog lock and ahead of the served feed bytes (SPEC-031-R033).
		stageNativeMTPCanaryBank()
		wsServer.SetAutotuneCatalog(reloadedAutotuneCatalog, reloadedAutotuneCompatible...)
		if billingSnapshotCommitted {
			buyerServer.PublishEconomics(cfg.Rewards, billingSnapshotID, cfg.Stats.Rollup.UsdPerMillionCredits, &reloadedAutotuneFeeds)
		} else {
			buyerServer.SetAutotuneFeeds(reloadedAutotuneFeeds)
		}
		tier2CatalogID, tier2SHA256 := tier2CatalogIdentity(reloadedTier2)
		logger.Info().
			Str("autotune_catalog_version", reloadedAutotuneCatalog.Version).
			Int("autotune_compatible_previous_releases", len(reloadedAutotuneCompatible)).
			Str("autotune_catalog_signer_key_id", reloadedAutotuneCatalog.SignerKeyID).
			Str("tier2_catalog_id", tier2CatalogID).
			Str("tier2_sha256", tier2SHA256).
			Str("event", "autotune_feed_sighup_reload").
			Msg("autotune signed feed reloaded without restart")
	} else if billingSnapshotCommitted {
		buyerServer.PublishEconomics(cfg.Rewards, billingSnapshotID, cfg.Stats.Rollup.UsdPerMillionCredits, nil)
	}
	// Store the recommendation while Begin still holds compatibilitySetMu,
	// before Publish swaps the policy and unlocks. An ack blocked on that
	// lock then sees the new policy and the new latest_binary_version
	// together. A rejected reload returns before this store.
	wsServer.SetRecommendedBinaryVersion(cfg.CoordinatorAdvertisedVersion.LatestBinaryVersion)
	compatibilityClosed, compatibilityUpdateOnly := compatibilityReload.Publish()
	compatibilityPublished = true
	proofReload := wsServer.SetProofOfWeightsConfig(cfg.ProofOfWeights)
	wsServer.SetTelemetryDriftEvaluator(telemetryDrift)
	benchmarkQuarantinesCleared := 0
	if telemetryDrift == nil || !cfg.ProofOfWeights.TelemetryDrift.QuarantineMissingBenchmark {
		benchmarkQuarantinesCleared = wsServer.ClearBenchmarkQuarantines()
	}
	updated := wsServer.RefreshTier2HashStatuses()
	logger.Info().
		Int("provider_hash_statuses_updated", updated).
		Uint64("proof_of_weights_generation", proofReload.Generation).
		Int("proof_of_weights_pre_quarantined", proofReload.PreQuarantined).
		Int("proof_of_weights_revalidated", proofReload.Revalidated).
		Int("proof_of_weights_sandboxed", proofReload.Sandboxed).
		Int("proof_of_weights_route_excluded", proofReload.RouteExcluded).
		Int("proof_of_weights_still_evidence_stale", proofReload.StillEvidenceStale).
		Int("proof_of_weights_cleared_gate_exclusions", proofReload.ClearedGateExclusions).
		Int("benchmark_quarantines_cleared", benchmarkQuarantinesCleared).
		Int("compatibility_policy_sessions_closed", compatibilityClosed).
		Int("compatibility_policy_sessions_update_only", compatibilityUpdateOnly).
		Str("compatibility_policy", compatibilityPolicyModeForConfig(cfg.Coordinator.CompatibilitySet)).
		Int("revoked_compatibility_set_count", len(cfg.Coordinator.CompatibilitySet.RevokedIDs)).
		Str("config_sha256", configDigests.ConfigSHA256).
		Str("overlay_sha256", configDigests.OverlaySHA256).
		Msg("tier2/proof_of_weights config reloaded")
	// Issue #266 T1 — wire SPEC-004 FR-SR-5 paragraph 2 ("invalidate
	// on class reconfig"): swap the buyer-server's routing.model_classes
	// snapshot and purge sticky-affinity entries for any class whose
	// membership shape changed. Default-OFF posture preserved: when
	// model_classes is unset / unchanged the call returns 0 changes.
	changed, invalidated := buyerServer.SetRoutingClasses(cfg.Routing.ModelClasses)
	if len(changed) > 0 {
		logger.Info().
			Strs("changed_classes", changed).
			Int("sticky_entries_invalidated", invalidated).
			Str("event", "spec004_fr_sr_5_class_reload").
			Msg("routing.model_classes reload: shape changed; sticky entries invalidated")
	}
	if buyerServer.SetRoutingDefaultObjective(cfg.Routing.DefaultObjective) {
		logger.Info().
			Str("default_objective", cfg.Routing.DefaultObjective).
			Msg("routing.default_objective reload: objective changed")
	}
	// routing.vision_qualifications applies on SIGHUP like the routing
	// fields above, so the applied-config record below never names an
	// overlay whose qualification list is not the one live.
	if buyerServer.SetVisionQualifications(cfg.Routing.VisionQualifications) {
		logger.Info().
			Int("vision_qualifications", len(cfg.Routing.VisionQualifications)).
			Msg("routing.vision_qualifications reload: qualification list changed")
	}
	// SPEC-023 §16.11: the buyer-UX conformance records apply on SIGHUP. A
	// record file that cannot be read keeps the records in force; it never
	// rejects the rest of the reload (the records only narrow /v1/models).
	if changed, err := buyerServer.ReloadBuyerUXConformance(cfg.Routing.BuyerUXConformancePath); err != nil {
		logger.Error().Err(err).
			Str("path", cfg.Routing.BuyerUXConformancePath).
			Str("event", "buyer_ux_conformance_reload").
			Msg("routing.buyer_ux_conformance_path unreadable on reload; keeping the conformance records in force")
	} else if changed {
		sha, records := buyerServer.BuyerUXConformanceStatus()
		logger.Info().
			Str("buyer_ux_conformance_sha256", sha).
			Int("buyer_ux_conformance_records", records).
			Str("event", "buyer_ux_conformance_reload").
			Msg("routing.buyer_ux_conformance_path reload: conformance records changed")
	}
	if buyerChanged, wsChanged := buyerServer.SetMinProviderThroughputTPS(cfg.Routing.MinProviderThroughputTPS), wsServer.SetMinProviderThroughputTPS(cfg.Routing.MinProviderThroughputTPS); buyerChanged || wsChanged {
		logger.Info().
			Float64("min_provider_throughput_tps", cfg.Routing.MinProviderThroughputTPS).
			Msg("routing.min_provider_throughput_tps reload: floor changed")
	}
	if trustPoolAdminReloader != nil {
		trustPoolAdminReloader.SetCreatorAdminConfig(creatorAdminCredentials, cfg.TrustedPools.CreatorAdminProviderIDs, cfg.TrustedPools.CreatorAdminProviderDelegatedIDs, cfg.TrustedPools.CreatorAdminBuyerAccountIDs)
		logger.Info().
			Int("trusted_pools_creator_admin_credentials", len(creatorAdminCredentials)).
			Int("trusted_pools_creator_provider_allowlist_creators", len(cfg.TrustedPools.CreatorAdminProviderIDs)).
			Int("trusted_pools_creator_provider_delegation_creators", len(cfg.TrustedPools.CreatorAdminProviderDelegatedIDs)).
			Int("trusted_pools_creator_buyer_allowlist_creators", len(cfg.TrustedPools.CreatorAdminBuyerAccountIDs)).
			Msg("trusted pools creator admin config reloaded")
	}
	// SPEC-005-R015 / SPEC-042-R016: pool-model bounds and provider owner
	// authority apply together, after every fallible step.
	owners, ownersApplied := applyTrustedPools()
	// #1816 VM acceptance A-7: the owner-account outcome, never the ids.
	logger.Info().
		Bool("trusted_pools_pool_model_pricing_bounds_set", currentPoolModelPricingBounds() != nil).
		Int("trusted_pools_provider_owner_public_keys", len(cfg.TrustedPools.ProviderOwnerPublicKeys)).
		Int("trusted_pools_provider_owner_accounts", len(cfg.TrustedPools.ProviderOwnerAccountIDs)).
		Bool("trusted_pools_provider_owner_account_ids_applied", ownersApplied).
		Bool("trusted_pools_provider_owner_account_ids_changed", owners.Changed).
		Int("trusted_pools_provider_owner_account_ids_providers", owners.Providers).
		Str("trusted_pools_provider_owner_account_ids_sha256", owners.Digest).
		Msg("trusted pools pool-model bounds and owner authority reloaded")
	// SPEC-051 §4 (#2084 VM acceptance F10): shard_groups values apply on
	// reload and every group is re-evaluated against them at once.
	if wsServer.ApplyShardGroupsConfig(cfg.ShardGroups) {
		logger.Info().
			Int("shard_groups_max_members", cfg.ShardGroups.MaxMembers).
			Int("shard_groups_max_link_rtt_p99_us", cfg.ShardGroups.MaxLinkRTTP99US).
			Int("shard_groups_group_heartbeat_stale_multiple", cfg.ShardGroups.GroupHeartbeatStaleMultiple).
			Msg("shard_groups config reloaded")
	}
	// latest_binary_version was stored before the compatibility policy
	// publication above, after every fallible step. A rejected reload
	// returns before that store, so /healthz keeps the previous release.
	logger.Info().
		Str("config_path", configPath).
		Str("config_sha256", configDigests.ConfigSHA256).
		Str("overlay_path", configOverlay).
		Str("overlay_sha256", configDigests.OverlaySHA256).
		Str("source", "sighup").
		Str("version", version).
		Str("event", "coordinator_config_applied").
		Msg("coordinator config applied")
	recordAppliedConfig(logger, "sighup", configPath, configOverlay, configDigests, configLoadedAt, buyerServer.AppliedEconomics())
}

func telemetryDriftEvaluatorForReload(cfg config.Config, autotuneCatalog *autotune.Catalog, autotuneEvidenceStore autotune.EvidenceStore) (*pow.Evaluator, error) {
	if !cfg.ProofOfWeights.TelemetryDrift.Enabled {
		return nil, nil
	}
	if autotuneCatalog == nil {
		return nil, fmt.Errorf("proof_of_weights.telemetry_drift.enabled requires autotune candidate catalog feeds")
	}
	if autotuneEvidenceStore == nil {
		return nil, fmt.Errorf("proof_of_weights.telemetry_drift.enabled requires onboarding evidence store")
	}
	driftCfg, err := pow.TelemetryDriftConfigFrom(
		true,
		cfg.ProofOfWeights.TelemetryDrift.TPSRatioThreshold,
		cfg.ProofOfWeights.TelemetryDrift.TPSMinAbsolute,
		cfg.ProofOfWeights.TelemetryDrift.TPSMinRequestsWindow,
		cfg.ProofOfWeights.TelemetryDrift.HashAlertOnStatus,
		cfg.ProofOfWeights.TelemetryDrift.HashAlertOnArtifactDrift,
		cfg.ProofOfWeights.TelemetryDrift.OPoIPassRateWindow,
		cfg.ProofOfWeights.TelemetryDrift.OPoIPassRateThreshold,
		cfg.ProofOfWeights.TelemetryDrift.AlertCooldownSeconds,
		cfg.ProofOfWeights.TelemetryDrift.QuarantineMissingBenchmark,
	)
	if err != nil {
		return nil, err
	}
	return pow.NewEvaluator(driftCfg, autotuneCatalog, autotuneEvidenceStore), nil
}

func tier2StartupFieldsChanged(startup, next config.Tier2Config) bool {
	return tier2StartupFieldsChangedWithLogger(startup, next, zerolog.Nop())
}

func tier2StartupFieldsChangedWithLogger(startup, next config.Tier2Config, logger zerolog.Logger) bool {
	startupValue := reflect.ValueOf(startup)
	nextValue := reflect.ValueOf(next)
	fields := reflect.TypeOf(config.Tier2Config{})
	for i := 0; i < fields.NumField(); i++ {
		name := fields.Field(i).Name
		class, ok := tier2ReloadFieldClasses[name]
		if !ok || class != tier2HotReloadable {
			if tier2ReloadFieldChanged(name, startupValue.Field(i), nextValue.Field(i)) {
				logger.Error().Str("field", name).Msg("tier2 config reload rejected: startup-only or unregistered tier2 field changed")
				return true
			}
		}
	}
	return false
}

type tier2ReloadFieldClass string

const (
	tier2HotReloadable tier2ReloadFieldClass = "hot_reloadable"
	tier2StartupOnly   tier2ReloadFieldClass = "startup_only"
)

// Fields not listed here default to startup-only (SIGHUP rejected if changed).
// Phase-1-blocked fields (RequireEncryptedLeg, RequireAttestation,
// BehavioralSafetyEnabled, etc.) are listed as hot-reloadable because
// config.Load() -> config.Validate() rejects them before reloadTier2Config
// reaches the field-class check. When Phase 2/3 removes those blocks, update
// the field class here.
var tier2ReloadFieldClasses = map[string]tier2ReloadFieldClass{
	"ObserveEnabled":       tier2HotReloadable,
	"RequireHashVerified":  tier2HotReloadable,
	"ModelHashLegacyUntil": tier2HotReloadable,

	"CatalogPath":      tier2StartupOnly,
	"CatalogPublicKey": tier2StartupOnly,
	// SPEC-015 §M.4 — public catalog base URL is operator-visible
	// only; hot-reloadable so an operator can flip it without
	// restarting the coordinator.
	"PublicCatalogBaseURL":           tier2HotReloadable,
	"EncryptedLegAEAD":               tier2StartupOnly,
	"EncryptedLegRekeyAfterRequests": tier2StartupOnly,
	"EncryptedLegRekeyAfterSeconds":  tier2StartupOnly,
	"AttestationRoots":               tier2StartupOnly,
	"AttestationFormats":             tier2StartupOnly,
	"AllowMockAttestation":           tier2StartupOnly,
	"RequireEncryptedLeg":            tier2HotReloadable,
	"RequireAttestation":             tier2HotReloadable,
	"AttestationMaxAgeS":             tier2HotReloadable,
	"SELivenessIntervalS":            tier2HotReloadable,
	"SELivenessTimeoutS":             tier2HotReloadable,
	"SELivenessMaxFailures":          tier2HotReloadable,
	"BehavioralSafetyEnabled":        tier2HotReloadable,
	"OutputSizeCapBytes":             tier2HotReloadable,
	"OutputBytesPerTokenCeiling":     tier2HotReloadable,
	"DefaultOutputSizeCapBytes":      tier2HotReloadable,
	"EncodingValidationEnabled":      tier2HotReloadable,
	"ResponseTimeAnomalyEnabled":     tier2HotReloadable,
	"ResponseTimeAnomalyFactor":      tier2HotReloadable,
	"ResponseTimeAnomalyMinMS":       tier2HotReloadable,
	// MDM enrollment config — startup-only: changing push cert or SCEP
	// settings mid-flight would invalidate already-issued profiles.
	"MDM": tier2StartupOnly,
}

func tier2ReloadFieldChanged(name string, startup, next reflect.Value) bool {
	switch name {
	case "CatalogPath":
		return startup.String() != next.String()
	case "CatalogPublicKey":
		return strings.TrimSpace(startup.String()) != strings.TrimSpace(next.String())
	default:
		return !reflect.DeepEqual(startup.Interface(), next.Interface())
	}
}

// startPayoutSIGHUPListener installs a SIGHUP-only signal handler
// for the §6.5 `payout.tuning.*` namespace. SPEC §6.5 normative:
//
//   - SIGHUP MUST be the ONLY trigger. fsnotify / runtime-debug
//     endpoint / config-file-mtime-watch are FORBIDDEN.
//   - Reload re-reads the YAML via config.LoadPayoutTuningOnly,
//     captures the candidate snapshot, and calls TuningProvider.Reload
//     — which re-runs the §6.5 bound matrix and either commits +
//     PAGE-emits OR retains the live value + PAGE-emits-rejected.
//   - Step 4 r1 [code:r1-3] MEDIUM closure: the security namespace is
//     genuinely NOT parsed on this path. LoadPayoutTuningOnly only
//     reads `payout.tuning.*` keys; it does NOT resolve env: sentinels
//     for payout.security.*, does NOT call Validate on security fields,
//     and will NOT reject a SIGHUP because a security key changed.
//   - Step 4 r3 [sec:r3-1]/[arch:r3-4.2] closure: when an SPKI pin
//     key is in the changed set, CloseIdleConnections is called on
//     both RPC clients so the next RPC forces a fresh TLS handshake
//     under the new pin instead of reusing a pooled connection that
//     was verified under the old pin.
func startPayoutSIGHUPListener(
	ctx context.Context,
	configPath string,
	configOverlayPath string,
	tuning *payout.TuningProvider,
	rpcs payout.TwoRPCs,
	log zerolog.Logger,
) {
	if tuning == nil {
		return
	}
	sigCh := make(chan os.Signal, 4)
	signal.Notify(sigCh, syscall.SIGHUP)
	defer signal.Stop(sigCh)
	defer close(sigCh)
	for {
		select {
		case <-ctx.Done():
			return
		case <-sigCh:
			// Step 4 r1 [code:r1-3] MEDIUM closure: use tuning-only
			// loader so payout.security.* is never parsed, resolved, or
			// validated on the SIGHUP path.
			t, err := config.LoadPayoutTuningOnly(configPath, configOverlayPath)
			if err != nil {
				// Step 4 r4 [code:r4-1]/[sec:r4-1] CONVERGENT MEDIUM closure:
				// structured §7.1 fields on YAML-load failure path. Use sanitized
				// literal "config_load_failed" for attempted_value — do NOT log raw
				// YAML contents because the full coordinator file can contain
				// secrets outside payout.tuning.
				tsUTC := time.Now().UTC().Format(time.RFC3339Nano)
				log.Error().Err(err).
					Str("event", "payout_config_reload_rejected").
					Str("key", "yaml_parse").
					Str("attempted_value", "config_load_failed").
					Str("bound", "valid payout.tuning YAML").
					Str("actor", "operator_key:coordinator").
					Str("ts_utc", tsUTC).
					Str("severity", "PAGE").
					Msg("payout tuning SIGHUP reload: LoadPayoutTuningOnly failed; live value retained")
				continue
			}
			candidate := payout.TuningSnapshot{
				AddressCoolingOffPeriod: t.AddressCoolingOffPeriod,
				RunInterval:             t.RunInterval,
				RunNowMinInterval:       t.RunNowMinInterval,
				ConfirmationBlocks:      t.ConfirmationBlocks,
				MaxRowsPerRun:           t.MaxRowsPerRun,
				ReorgPollWindow:         t.ReorgPollWindow,
				LowBalanceThreshold:     t.LowBalanceThreshold,
				LowNativeThreshold:      t.LowNativeThreshold,
				RPCURLPrimaryPinSPKI:    t.RPCURLPrimaryPinSPKI,
				RPCURLSecondaryPinSPKI:  t.RPCURLSecondaryPinSPKI,
			}
			// Reload itself emits payout_config_reloaded /
			// payout_config_reload_rejected per §7.1; we just
			// surface the wrapper error for the runner log so
			// operators see SIGHUP arrived.
			changedKeys, reloadErr := tuning.Reload(ctx, candidate)
			if reloadErr != nil {
				log.Info().Err(reloadErr).
					Str("event", "payout_tuning_sighup_received").
					Msg("payout tuning SIGHUP processed (rejected; see payout_config_reload_rejected)")
			} else {
				log.Info().
					Str("event", "payout_tuning_sighup_received").
					Msg("payout tuning SIGHUP processed (accepted; see payout_config_reloaded)")
				// Step 4 r3 [sec:r3-1]/[arch:r3-4.2] CONVERGENT HIGH/MEDIUM
				// closure: drain idle TLS connections so the next RPC call
				// forces a fresh handshake under the new SPKI pin. Without
				// this, the 90s IdleConnTimeout can keep the old verified
				// connection alive after operators believe the new pin is
				// active. Called only on accepted reloads where the pin key
				// actually changed; no-op for non-SPKI reload cycles.
				// #165 R1/R2 code/arch HIGH+MEDIUM (convergent): assert
				// on a CloseIdleConnections-shaped interface so the
				// SPKI reload drain still fires through the chronic-
				// outage TrackingRPCClient wrapper. Both
				// *payout.HTTPRPCClient and *trackingRPC implement
				// this method. The miss-branch logs at WARN so a
				// future RPCClient implementation that lacks the
				// method is operator-visible at SPKI rotation time
				// (rather than silently failing to drain).
				type idleCloser interface{ CloseIdleConnections() }
				for _, k := range changedKeys {
					if k == "payout.tuning.rpc_url_primary_pin_spki" ||
						k == "payout.tuning.rpc_url_secondary_pin_spki" {
						if rpc, ok := rpcs.Primary.(idleCloser); ok {
							rpc.CloseIdleConnections()
						} else {
							log.Warn().
								Str("event", "payout_spki_drain_skipped_unsupported_client").
								Str("rpc_label", "primary").
								Str("severity", "WARN").
								Str("ts_utc", time.Now().UTC().Format(time.RFC3339Nano)).
								Msg("SPKI pin rotated but primary RPC client does not implement CloseIdleConnections — pooled TLS conns survive the rotation")
						}
						if rpc, ok := rpcs.Secondary.(idleCloser); ok {
							rpc.CloseIdleConnections()
						} else {
							log.Warn().
								Str("event", "payout_spki_drain_skipped_unsupported_client").
								Str("rpc_label", "secondary").
								Str("severity", "WARN").
								Str("ts_utc", time.Now().UTC().Format(time.RFC3339Nano)).
								Msg("SPKI pin rotated but secondary RPC client does not implement CloseIdleConnections — pooled TLS conns survive the rotation")
						}
						break
					}
				}
			}
		}
	}
}

// observeRollupLag periodically updates the
// stats_rollup_lag_seconds gauge per §9.5 component, reading
// each component's generated_at from stats_components_health.
// Runs at a 15s cadence; cancelled when ctx.Done() fires.
//
// Read-only via the reader pool — does NOT contend with the
// rollup writer pool.
//
// Round-3 ARCH r3 MEDIUM 1 / CODE r3 MEDIUM 2 fix: the per-tick
// SQL pass moved into `statsrollup.ObserveRollupLagOnce` so the
// Step 4.C wired-mux hygiene test can drive the gauge through the
// same production code path instead of a synthetic Set() call.
func observeRollupLag(ctx context.Context, readerDB *sql.DB, m *statsmetrics.Metrics, logger zerolog.Logger) {
	tick := time.NewTicker(15 * time.Second)
	defer tick.Stop()
	_ = logger // keep import used; no per-tick log line
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
			statsrollup.ObserveRollupLagOnce(ctx, readerDB, m)
		}
	}
}

// intakeObserverFor keeps a nil aggregator a nil interface so the buyer hook
// stays disabled when stats or intake are off.
func intakeObserverFor(a *intake.Aggregator) buyer.IntakeObserver {
	if a == nil {
		return nil
	}
	return a
}
