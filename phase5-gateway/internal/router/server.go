package router

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"expvar"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"runtime/debug"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/augstar/macprovider-gateway/internal/auth"
	"github.com/augstar/macprovider-gateway/internal/config"
	"github.com/augstar/macprovider-gateway/internal/storage"
)

var (
	unauthenticatedInternalProbes = expvar.NewInt("unauthenticated_internal_probes_total")
	poolModelIDRe                 = regexp.MustCompile(`^pool/([A-Za-z0-9_-]{22})/([a-z0-9][a-z0-9-]{0,62})$`)
)

type Server struct {
	cfg config.Config
	// buyerHold is the in-memory rollout buyer hold (SPEC-006-R027).
	buyerHold buyerHoldState
	cfgPath   string
	store     Store
	// readOnlyStore, when non-nil, backs GET-only handlers (explorer +
	// /v1/usage). M2-4 / PERF-4: the primary `store` is capped at
	// MaxOpenConns=1 to serialize BEGIN IMMEDIATE writes; a slow explorer
	// query on the same handle blocks ReserveQuota on the money path.
	// Routing reads through a second handle (opened by main.go via
	// sqlite.OpenReadOnly with conn cap 4) lets SQLite WAL's concurrent-
	// reader semantics absorb explorer load without touching the write
	// path. When nil, handlers fall back to `store`.
	//
	// Typed as ReadStore (the narrow read-only view), so a write method
	// invoked via readStore() is a COMPILE error, not a runtime mode=ro
	// driver error. The DSN-level mode=ro+query_only(1) guard in
	// internal/storage/sqlite stays as defense in depth.
	readOnlyStore ReadStore
	keyMgr        auth.KeyManager
	demoMgr       auth.DemoManager
	oauth         auth.OAuthProvider
	now           func() time.Time
	client        *http.Client
	// allowance caches SPEC-050 admission answers (SPEC-050-R014).
	allowance        allowanceCache
	trustedProxyNets []*net.IPNet
	version          string
	mu               sync.RWMutex
	poolz            statusCache
	// routingMeta is a small TTL cache for /internal/routing probes. Without
	// it, every sticky-eligible chat-completion AND every /v1/models request
	// fires a coordinator roundtrip (the SPEC-004 audit's HIGH perf finding).
	// 5s TTL — coordinator config only changes on reload, so staleness is
	// harmless; cap on bursts.
	routingMeta              routingMetaCache
	retry503Metrics          *retry503Metrics
	adminMetrics             *adminStateWriteMetrics
	privacyRejectMetrics     *privacyRejectMetrics
	chatStartLimits          *requestRateLimiter
	relayBlindMetadataLimits *requestRateLimiter
	usageReadLimits          *requestRateLimiter
	publicStatsLimits        *publicStatsRateLimiter
	// idlessDedupe backs the #762 id-less retry replay/coalesce cache. It is
	// per-process and non-authoritative; see idless_dedupe.go.
	idlessDedupe *idlessDedupeIndex
	// journal is the durable settlement journal (#763). Never nil — New
	// installs a discard implementation when cmd/gateway did not register a
	// real one — so the money path can call it unguarded.
	journal SettlementJournal
	// journalAttempts bounds conflicted re-drives before quarantine.
	journalAttempts                       *settlementJournalAttempts
	publicFeedCache                       map[string]publicFeedCacheEntry
	settlementReconcileNudgeMu            sync.Mutex
	settlementReconcileNudgePending       []settlementReconcileNudge
	settlementReconcileNudgeKeys          map[string]struct{}
	settlementReconcileNudgeActiveWorkers int
	settlementReconcileCatchupPending     bool
	settlementReconcileCatchupRunning     bool
	demandRetentionMu                     sync.Mutex
	demandRetentionStop                   chan struct{}
	// modelSlots holds the limits.model_shared_concurrency places, keyed by
	// normalized model id. Read-only after New.
	modelSlots     map[string]*modelSlots
	modelSlotWait  time.Duration
	routerBackend  *routerBackendManager
	routedMu       sync.Mutex
	routedInFlight map[string]struct{}
}

// readStore returns the read-only view of the database. M2-4: this
// is the canonical invariant location for "GET-only handlers MUST NOT
// write" — it returns a ReadStore, so any attempt to call a write
// method through it is a compile error. When no separate handle is
// registered (tests, -check) we fall back to the primary Store, which
// trivially implements ReadStore because Store embeds every sub-
// interface ReadStore lists.
func (s *Server) readStore() ReadStore {
	if s.readOnlyStore != nil {
		return s.readOnlyStore
	}
	return s.store
}

type Store interface {
	routingIdentityLookup
	storage.AuthStore
	storage.UsageStore
	storage.DemandTelemetryStore
	storage.SwarmUsageStore
	storage.WalletSessionStore
	storage.RelayBlindStore
	storage.AuditStore
	storage.FeedbackStore
	storage.CapacityStore
	storage.HealthStore
	storage.ExplorerStore
}

// ReadStore is the narrow, write-free view of the gateway database used
// by GET-only handlers (explorer + /v1/usage). M2-4 / PERF-4: the
// router routes reads through ReadStore so a future handler can't
// accidentally call ReserveQuota / SettleReservation / SetCapacityTier
// through readStore() — that's a compile error. Bound by what
// router/explorer.go and the /v1/usage path actually call.
type ReadStore interface {
	routingIdentityLookup
	storage.ExplorerStore
	DailyUsage(ctx context.Context, accountID, windowDate string) (int64, int64, error)
	ListAPIKeys(ctx context.Context, accountID string) ([]storage.APIKeySummary, error)
	ListWalletSessions(ctx context.Context, accountID string) ([]storage.WalletSession, error)
	GetWalletSession(ctx context.Context, accountID, sessionID string) (storage.WalletSession, error)
	WalletSessionUsage(ctx context.Context, accountID, sessionID string) (storage.WalletSessionUsage, error)
	ListWalletSessionUsageDetails(ctx context.Context, accountID, sessionID string, limit int, cursor string, since, until time.Time) ([]storage.WalletSessionUsageDetail, string, error)
	GetCapacityTier(ctx context.Context) (storage.CapacityTier, error)
	DemandLatencyPercentiles(ctx context.Context, since, until time.Time) ([]storage.DemandLatencyCell, error)
	BuyerDemandUsage(ctx context.Context, buyerHash string, since, recentSince time.Time, recentLimit int) ([]storage.BuyerModelUsage, []storage.BuyerRecentRequest, error)
	GetSwarmUsageSummary(ctx context.Context, accountID, swarmID string) (storage.SwarmUsageSummary, error)
	DemandServedPathLatencyPercentiles(ctx context.Context, since, until time.Time) ([]storage.DemandServedPathLatencyCell, error)
}

type Option func(*Server)

type statusCache struct {
	checkedAt time.Time
	body      statusResponse
}

func WithNow(fn func() time.Time) Option {
	return func(s *Server) {
		s.now = fn
	}
}

func WithHTTPClient(client *http.Client) Option {
	return func(s *Server) {
		if client != nil {
			s.client = client
		}
	}
}

func WithConfigPath(path string) Option {
	return func(s *Server) {
		s.cfgPath = path
	}
}

func WithVersion(v string) Option {
	return func(s *Server) {
		if v != "" {
			s.version = v
		}
	}
}

// WithReadStore registers a separate read-only handle for GET-only
// handlers. The argument is typed as ReadStore (the narrow,
// write-free interface) so callers can pass any read-only
// implementation; a *sqlite.Store opened via OpenReadOnly satisfies
// it. See Server.readOnlyStore doc for the why (M2-4 / PERF-4).
func WithReadStore(store ReadStore) Option {
	return func(s *Server) {
		if store != nil {
			s.readOnlyStore = store
		}
	}
}

func New(cfg config.Config, store Store, oauth auth.OAuthProvider, opts ...Option) *Server {
	trustedProxyNets, err := cfg.TrustedProxyNets()
	if err != nil {
		trustedProxyNets = nil
	}
	s := &Server{
		cfg:                      cfg,
		store:                    store,
		keyMgr:                   auth.NewKeyManager(cfg.Auth.KeyPrefix, cfg.Auth.KeyHash, cfg.Auth.KeyHashSecret),
		demoMgr:                  auth.NewDemoManager(cfg.Auth.Demo.SigningSecret),
		oauth:                    oauth,
		now:                      func() time.Time { return time.Now().UTC() },
		client:                   http.DefaultClient,
		trustedProxyNets:         trustedProxyNets,
		version:                  "dev",
		retry503Metrics:          newRetry503Metrics(),
		adminMetrics:             newAdminStateWriteMetrics(),
		privacyRejectMetrics:     newPrivacyRejectMetrics(),
		chatStartLimits:          newRequestRateLimiter(),
		relayBlindMetadataLimits: newRequestRateLimiter(),
		usageReadLimits:          newRequestRateLimiter(),
		publicStatsLimits:        newPublicStatsRateLimiter(),
		idlessDedupe:             newIdlessDedupeIndex(),
		journal:                  discardSettlementJournal{},
		journalAttempts:          newSettlementJournalAttempts(),
		publicFeedCache:          make(map[string]publicFeedCacheEntry),
		modelSlots:               newModelSlots(cfg.Limits.ModelSharedConcurrency),
		modelSlotWait:            modelSlotWait,
		routerBackend:            newRouterBackendManager(cfg.RouterBackend, cfg.Auth.KeyHashSecret, cfg.NonStreamRequestTimeout()),
		routedInFlight:           make(map[string]struct{}),
	}
	for _, opt := range opts {
		opt(s)
	}
	s.pruneDemandTelemetryRetention(context.Background())
	s.startDemandTelemetryRetentionPruner()
	s.loadRuntimeKillSwitch(context.Background())
	return s
}

func (s *Server) loadRuntimeKillSwitch(ctx context.Context) {
	state, err := s.store.GetKillSwitch(ctx)
	if err != nil {
		slog.Warn("runtime kill switch load failed", "error", err)
		return
	}
	if state.UpdatedAt.IsZero() {
		return
	}
	s.cfg.KillSwitch.DemoOnly = state.DemoOnly
	s.cfg.KillSwitch.AllPublicAPI = state.AllPublicAPI
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	if s.cfg.Auth.GitHubOAuthEnabled {
		mux.HandleFunc("/auth/github/start", s.handleGitHubStart)
		mux.HandleFunc("/auth/github/callback", s.handleGitHubCallback)
	}
	mux.Handle("/auth/handoff/exchange", s.withCORS(http.MethodPost, http.HandlerFunc(s.handleHandoffExchange)))
	mux.Handle("/auth/demo-session", s.withCORSWithCredentials(http.MethodPost, http.HandlerFunc(s.handleDemoSession)))
	mux.HandleFunc("/auth/api-keys", s.handleAPIKeys)
	mux.HandleFunc("/auth/api-keys/", s.handleAPIKeyAction)
	if s.cfg.Auth.WalletSessions.Enabled {
		mux.Handle("/auth/wallet-sessions/challenges", s.withCORSMethods([]string{http.MethodPost}, http.HandlerFunc(s.handleWalletSessionChallenges)))
		mux.Handle("/auth/wallet-sessions", s.withCORSMethods([]string{http.MethodGet, http.MethodPost}, http.HandlerFunc(s.handleWalletSessions)))
		mux.Handle("/auth/wallet-sessions/", s.withCORSMethods([]string{http.MethodGet, http.MethodDelete}, http.HandlerFunc(s.handleWalletSessionItem)))
	}
	mux.HandleFunc("/docs", s.handleDocs)
	mux.HandleFunc("/privacy", s.handlePrivacy)
	mux.Handle("/v1/models", s.withCORSWithCredentials(http.MethodGet, http.HandlerFunc(s.handleModels)))
	mux.Handle("/v1/openrouter/models", s.withCORS(http.MethodGet, http.HandlerFunc(s.handleOpenRouterModels)))
	mux.HandleFunc("/v1/usage", s.handleUsage)
	mux.Handle("/v1/swarms/available", s.withCORS(http.MethodGet, http.HandlerFunc(s.handleSwarmsAvailable)))
	mux.Handle("/v1/swarm/completions", s.withCORS(http.MethodPost, http.HandlerFunc(s.handleSwarmCompletions)))
	mux.Handle("/v1/swarm/batch/completions", s.withCORS(http.MethodPost, http.HandlerFunc(s.handleSwarmBatchCompletions)))
	mux.Handle("/v1/swarms/", s.withCORS(http.MethodGet, http.HandlerFunc(s.handleSwarmUsage)))
	mux.Handle("/v1/chat/completions", s.withCORSWithCredentials(http.MethodPost, http.HandlerFunc(s.handleChatCompletions)))
	mux.Handle("/v1/receipts/", s.withCORS(http.MethodGet, http.HandlerFunc(s.handleBuyerReceipt)))
	mux.HandleFunc("/v1/creator/", s.handleCreatorProxy)
	// SPEC-050-R011 MALIBU stake allowance account surface.
	mux.HandleFunc("/v1/stake", s.handleStakeProxy)
	mux.HandleFunc("/v1/stake/", s.handleStakeProxy)
	// SPEC-052 prepaid wallet balance & direct Base USDC deposits (#2709).
	mux.Handle("/v1/balance", s.withCORSMethods([]string{http.MethodGet, http.MethodPost}, http.HandlerFunc(s.handleBalance)))
	mux.Handle("/v1/balance/", s.withCORSMethods([]string{http.MethodGet, http.MethodPost}, http.HandlerFunc(s.handleBalance)))
	// Base USDC Affiliate Program (#2710) & Node/Affiliate USDC Withdrawals (#2709).
	mux.Handle("/v1/affiliate/", s.withCORSMethods([]string{http.MethodGet, http.MethodPost}, http.HandlerFunc(s.handleAffiliateProxy)))
	mux.Handle("/v1/payout/", s.withCORSMethods([]string{http.MethodGet, http.MethodPost}, http.HandlerFunc(s.handlePayoutAccountProxy)))
	mux.Handle("/v1/relay-blind/route-reservations", s.withCORS(http.MethodPost, http.HandlerFunc(s.handleRelayBlindRouteReservations)))
	mux.Handle(privacyDirectoryRoute, s.withCORS(http.MethodGet, http.HandlerFunc(s.handlePrivacyDirectory)))
	mux.Handle(privacyDirectoryLogRoute, s.withCORS(http.MethodGet, http.HandlerFunc(s.handlePrivacyDirectoryLog)))
	if s.cfg.Features.ResponsesAPIEnabled {
		mux.Handle("/v1/responses", s.withCORS(http.MethodPost, http.HandlerFunc(s.handleResponses)))
	} else {
		mux.Handle("/v1/responses", s.withCORS(http.MethodPost, http.HandlerFunc(s.handleRelayBlindResponsesDisabled)))
	}
	if s.cfg.Features.AnthropicMessagesEnabled {
		mux.Handle("/v1/messages", s.withCORS(http.MethodPost, http.HandlerFunc(s.handleAnthropicMessages)))
	} else {
		mux.Handle("/v1/messages", s.withCORS(http.MethodPost, http.HandlerFunc(s.handleRelayBlindMessagesDisabled)))
	}
	mux.Handle("/v1/sticky", s.withCORSMethods([]string{http.MethodGet, http.MethodDelete}, http.HandlerFunc(s.handleStickyDelete)))
	mux.Handle("/v1/status", s.withCORS(http.MethodGet, http.HandlerFunc(s.handleStatus)))
	mux.Handle("/v1/rate-card", s.withCORS(http.MethodGet, http.HandlerFunc(s.handlePublicRateCard)))
	mux.Handle("/v1/rate-card.sig", s.withCORS(http.MethodGet, http.HandlerFunc(s.handlePublicRateCardSig)))
	mux.Handle("/v1/stats/overview", s.withCORS(http.MethodGet, http.HandlerFunc(s.handlePublicStatsOverview)))
	mux.Handle("/v1/stats/routability", s.withCORS(http.MethodGet, http.HandlerFunc(s.handlePublicStatsRoutability)))
	mux.Handle("/v1/stats/models", s.withCORS(http.MethodGet, http.HandlerFunc(s.handlePublicStatsModels)))
	mux.Handle("/v1/stats/providers", s.withCORS(http.MethodGet, http.HandlerFunc(s.handlePublicStatsProviders)))
	mux.Handle("/v1/network-stats", s.withCORS(http.MethodGet, http.HandlerFunc(s.handlePublicStatsOverview)))
	mux.Handle("/v1/feedback", s.withCORSWithCredentials(http.MethodPost, http.HandlerFunc(s.handleFeedback)))
	mux.HandleFunc("/healthz", s.handleHealthz)
	mux.HandleFunc("/metrics", s.handleMetrics)
	mux.HandleFunc("/admin/feedback-summary", s.handleFeedbackSummary)
	mux.HandleFunc("/admin/demand-latency", s.handleDemandLatency)
	mux.HandleFunc("/admin/kill-switch", s.handleKillSwitch)
	mux.HandleFunc("/admin/buyer-hold", s.handleBuyerHold)
	mux.HandleFunc("/admin/capacity-signal", s.handleCapacitySignal)
	mux.HandleFunc("/admin/capacity-tier/evaluate", s.handleCapacityEvaluate)
	mux.HandleFunc("/admin/settlement/reconcile", s.handleSettlementReconcile)
	mux.HandleFunc("/admin/settlement/release-holds", s.handleSettlementReleaseHolds)
	if s.cfg.Explorer.Enabled {
		mux.HandleFunc("/admin/explorer/buyers", s.handleExplorerBuyers)
		mux.HandleFunc("/admin/explorer/buyers/", s.handleExplorerBuyerDetail)
		mux.HandleFunc("/admin/explorer/sessions", s.handleExplorerSessions)
		mux.HandleFunc("/admin/explorer/sessions/", s.handleExplorerSessionDetail)
		mux.HandleFunc("/admin/explorer/activity", s.handleExplorerActivity)
		mux.HandleFunc("/admin/explorer/health", s.handleExplorerHealth)
	}
	mux.HandleFunc("/", s.handleNotFound)
	return s.middleware(mux)
}

func (s *Server) handleMetrics(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
	_, _ = w.Write([]byte(s.retry503Metrics.prometheus()))
	_, _ = w.Write([]byte(s.adminMetrics.prometheus()))
	if s.privacyMetricsAllowed(r) {
		_, _ = w.Write([]byte(s.privacyRejectMetrics.prometheus()))
	}
	_, _ = w.Write([]byte(s.idlessDedupe.prometheus()))
	_, _ = w.Write([]byte(s.journal.MetricsSnapshot().Prometheus()))
}

func (s *Server) middleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w = &scrubProviderIdentityWriter{ResponseWriter: w}
		requestID := r.Header.Get("X-Request-ID")
		requestIDClass := retry503RequestIDClassClientSupplied
		if !isUUIDLike(requestID) {
			requestID = newUUID()
			requestIDClass = retry503RequestIDClassGatewayGenerated
		}
		if stripped := stripInternalMacProviderHeaders(r.Header); len(stripped) > 0 {
			slog.Warn("internal header injection stripped", "request_id", requestID, "headers", stripped)
			if s.shouldPersistInternalHeaderAudit(r) {
				_ = s.store.InsertAuditEvent(context.Background(), storage.AuditEvent{
					EventID: mustID("audit"), RequestID: requestID, Actor: "public_ingress", Type: "internal_header_injection_stripped",
					Payload: fmt.Sprintf(`{"headers":%q}`, strings.Join(stripped, ",")), CreatedAt: s.now(),
				})
			} else {
				unauthenticatedInternalProbes.Add(1)
			}
		}
		w.Header().Set("X-Request-ID", requestID)
		if s.publicPaused(r.URL.Path) {
			if r.URL.Path == "/v1/messages" && s.cfg.Features.AnthropicMessagesEnabled {
				writeAnthropicMessagesError(w, http.StatusServiceUnavailable, "server_error", "public_api_paused", "Mac Provider beta is paused while capacity catches up. Please retry later.")
				return
			}
			writeError(w, http.StatusServiceUnavailable, "server_error", "public_api_paused", "Mac Provider beta is paused while capacity catches up. Please retry later.")
			return
		}
		if s.buyerHeld(r) {
			s.writeBuyerHeld(w, r)
			return
		}
		ctx := context.WithValue(r.Context(), requestIDKey{}, requestID)
		ctx = context.WithValue(ctx, requestIDClassKey{}, requestIDClass)
		defer func() {
			if recovered := recover(); recovered != nil {
				slog.Error("panic recovered", "panic", recovered, "request_id", requestID, "path", r.URL.Path, "stack", string(debug.Stack()))
				if r.URL.Path == "/v1/messages" && s.cfg.Features.AnthropicMessagesEnabled {
					writeAnthropicMessagesError(w, http.StatusInternalServerError, "server_error", "internal_error", "Internal server error")
					return
				}
				writeError(w, http.StatusInternalServerError, "server_error", "internal_error", "Internal server error")
			}
		}()
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

func (s *Server) handleModels(w http.ResponseWriter, r *http.Request) {
	start := s.now()
	if r.Method != http.MethodGet {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	authn, ok := s.authenticateAny(w, r)
	if !ok {
		return
	}
	if authn.WalletSession != nil {
		s.setWalletSessionHeaders(w.Header())
		if !s.requireEmptyWalletSessionBody(w, r) {
			return
		}
		if _, ok := s.requireWalletSessionSignature(w, r, "/v1/models", nil); !ok {
			return
		}
		if !s.admitWalletSessionMetadata(w, r, authn.WalletSession, "/v1/models") {
			return
		}
	}
	// SPEC-006-R018 (#1816): a pool selection asks for the pool view, which
	// lists that pool's signed pool models. It is authorized exactly like a
	// chat pool selection (API-key credentials only), and every denial is the
	// generic pool_unavailable.
	poolID, poolAccountID := "", ""
	if strings.TrimSpace(r.Header.Get(poolSelectHeader)) != "" {
		accountID := ""
		if authn.Bearer != nil {
			accountID = authn.Bearer.AccountID
		}
		resolved, poolErr := s.resolvePoolSelection(r.Context(), r.Header, accountID, !authn.Demo && authn.WalletSession == nil && accountID != "")
		if poolErr != nil {
			s.enforcePoolRejectionTimingFloor(start)
			writeError(w, poolErr.status, poolErr.typ, poolErr.code, poolErr.message)
			return
		}
		poolID, poolAccountID = resolved, accountID
	}
	upReq, err := http.NewRequestWithContext(r.Context(), http.MethodGet, strings.TrimRight(s.coordinatorBuyerURL(), "/")+"/v1/models", nil)
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "coordinator_unavailable", "Coordinator unavailable")
		return
	}
	// SPEC-006 v0.X R-G3 / SPEC-002 v1.4.2 R-2: gateway forwards the
	// buyer-visible request id verbatim so the coordinator's
	// request_log.external_request_id matches the gateway's
	// usage_events.request_id on a per-request basis.
	upReq.Header.Set("X-Request-ID", requestID(r))
	if poolID != "" {
		s.setCoordinatorChatContext(upReq.Header, r, poolAccountID)
		advertiseCapacityShed429(upReq.Header)
		upReq.Header.Set(poolEmitHeader, poolID)
	}
	resp, err := s.client.Do(upReq)
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "coordinator_unavailable", "Coordinator unavailable")
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		writeError(w, http.StatusBadGateway, "api_error", "coordinator_models_error", "Coordinator models error")
		return
	}
	var body map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		writeError(w, http.StatusBadGateway, "api_error", "coordinator_models_error", "Coordinator models error")
		return
	}
	sanitizeModelsResponse(body, poolID)
	annotateModelOutputLimits(body, s.cfg.Limits, authn.Demo)
	if !authn.Demo && authn.WalletSession == nil && (authn.Bearer == nil || !s.isWholesaleAccount(authn.Bearer.AccountID)) {
		s.mergeRouterBackendModels(body, poolID, false)
	}
	disclosure, ok := s.tier1DisclosureForModels(body, r.Context())
	if !ok {
		writeError(w, http.StatusBadGateway, "api_error", "tier2_metadata_unavailable", "Coordinator Tier-2 metadata unavailable")
		return
	}
	body["tier1_disclosure"] = disclosure
	if authn.WalletSession != nil {
		filterModelsForWalletSession(body, walletModelAllowlist(authn.WalletSession.Session))
	}
	copyCleanHeadersWithoutPoolModelDisclosure(w.Header(), resp.Header)
	writeJSON(w, http.StatusOK, body)
}

func sanitizeModelsResponse(body map[string]any, poolID string) {
	for key, value := range body {
		if sanitized, ok := sanitizeModelsTopLevelValue(key, value); ok {
			body[key] = sanitized
		} else {
			delete(body, key)
		}
	}
	data, ok := body["data"].([]any)
	if !ok {
		body["data"] = []any{}
		return
	}
	candidates := make([]sanitizedModelCandidate, 0, len(data))
	modelIDCounts := make(map[string]int, len(data))
	for _, item := range data {
		model, ok := item.(map[string]any)
		if !ok {
			continue
		}
		clean := make(map[string]any, len(model)+1)
		var rawMembers any
		for key, value := range model {
			if key == "aliases" && poolID != "" {
				continue
			}
			if key == "members" {
				rawMembers = value
				continue
			}
			if key == "macprovider_pool_model" {
				// SPEC-006-R018: the closed pool-model object survives only
				// in the pool view it was requested for.
				if sanitizedValue, ok := sanitizePoolModelObject(value, poolID); ok {
					clean[key] = sanitizedValue
				}
				continue
			}
			if sanitizedValue, ok := sanitizeModelEntryValue(key, value); ok {
				clean[key] = sanitizedValue
			}
		}
		id, ok := sanitizedModelEntryID(clean)
		if !ok {
			continue
		}
		// A selected pool view is exclusive to that pool's signed entries;
		// the default list never carries a pool/ id.
		if poolID != "" {
			pm, ok := clean["macprovider_pool_model"].(map[string]any)
			if !ok || pm["pool_model_id"] != id {
				continue
			}
		} else if strings.HasPrefix(id, "pool/") {
			continue
		}
		clean["compute_integrity"] = makeModelComputeIntegrityUnavailableStatus()
		modelIDCounts[id]++
		candidates = append(candidates, sanitizedModelCandidate{id: id, entry: clean, rawMembers: rawMembers})
	}
	// Alias claims must not shadow listed IDs or ambiguously name multiple rows.
	aliasOwners := map[string]int{}
	listedIDs := map[string]bool{}
	for _, candidate := range candidates {
		listedIDs[strings.ToLower(candidate.id)] = true
	}
	for _, candidate := range candidates {
		if aliases, ok := candidate.entry["aliases"].([]any); ok {
			for _, alias := range aliases {
				aliasOwners[strings.ToLower(alias.(string))]++
			}
		}
	}
	for _, candidate := range candidates {
		if aliases, ok := candidate.entry["aliases"].([]any); ok {
			clean := make([]any, 0, len(aliases))
			for _, alias := range aliases {
				key := strings.ToLower(alias.(string))
				if !listedIDs[key] && aliasOwners[key] == 1 {
					clean = append(clean, alias)
				}
			}
			candidate.entry["aliases"] = clean
		}
	}
	sanitized := make([]any, 0, len(candidates))
	modelIDs := make(map[string]struct{}, len(candidates))
	for _, candidate := range candidates {
		if poolID != "" && modelIDCounts[candidate.id] != 1 {
			continue
		}
		modelIDs[candidate.id] = struct{}{}
	}
	for _, candidate := range candidates {
		if _, ok := modelIDs[candidate.id]; !ok {
			continue
		}
		if members, ok := sanitizeMemberReferences(candidate.rawMembers, modelIDs); ok {
			candidate.entry["members"] = members
		}
		sanitized = append(sanitized, candidate.entry)
	}
	body["data"] = sanitized
}

// annotateModelOutputLimits advertises each entry's effective buyer output
// limit (SPEC-006 §5.3), the same value chat admission enforces, at top level
// and inside capabilities so clients can size max_tokens up front.
func annotateModelOutputLimits(body map[string]any, limits config.LimitsConfig, demo bool) {
	data, _ := body["data"].([]any)
	for _, item := range data {
		entry, ok := item.(map[string]any)
		if !ok {
			continue
		}
		id, _ := entry["id"].(string)
		limit := limits.MaxOutputTokensForModel(id)
		if demo {
			limit = min(limit, limits.DemoMaxTokensPerRequest)
		}
		entry["max_output_tokens"] = limit
		if capabilities, ok := entry["capabilities"].(map[string]any); ok {
			capabilities["max_output_tokens"] = limit
		}
	}
}

type sanitizedModelCandidate struct {
	id         string
	entry      map[string]any
	rawMembers any
}

func sanitizedModelEntryID(entry map[string]any) (string, bool) {
	id, ok := entry["id"].(string)
	if !ok || !isPublicModelID(id) {
		return "", false
	}
	return id, true
}

func sanitizeModelsTopLevelValue(key string, value any) (any, bool) {
	switch key {
	case "object":
		return value, valueIsStringEnum(value, "list")
	case "data":
		return value, true
	case "tier2":
		return sanitizeTier2Metadata(value)
	case "provider_count", "total_slots":
		return value, valueIsJSONNumber(value)
	default:
		return nil, false
	}
}

func sanitizeModelEntryValue(key string, value any) (any, bool) {
	switch key {
	case "id":
		return value, valueIsPublicModelID(value)
	case "object":
		return value, valueIsStringEnum(value, "model")
	case "owned_by":
		return value, valueIsStringEnum(value, "macprovider")
	case "objective":
		return value, valueIsStringEnum(value, "fast", "balanced", "accurate")
	case "created", "provider_count", "max_context_tokens", "total_slots":
		return value, valueIsJSONNumber(value)
	case "hash_verified":
		return sanitizeHashVerified(value)
	case "hash_verification":
		return sanitizeHashVerification(value)
	case "degraded":
		return value, valueIsBool(value)
	case "capabilities":
		return sanitizeModelCapabilities(value)
	case "aliases":
		raw, ok := value.([]any)
		if !ok || len(raw) > 64 {
			return nil, false
		}
		clean := make([]any, 0, len(raw))
		seen := map[string]bool{}
		for _, item := range raw {
			alias, ok := item.(string)
			if !ok || !isPublicModelID(alias) || strings.HasPrefix(strings.ToLower(alias), "pool/") {
				continue
			}
			key := strings.ToLower(alias)
			if !seen[key] {
				clean = append(clean, alias)
				seen[key] = true
			}
		}
		return clean, true
	case "supported_parameters":
		return sanitizeSupportedParameters(value)
	case "verification_tier":
		return value, valueIsStringEnum(value, "verified", "custom")
	default:
		return nil, false
	}
}

// sanitizeModelCapabilities re-emits the coordinator's closed per-model
// capability object (SPEC-006 §21, #2107 D6) with every member type-checked.
func sanitizeModelCapabilities(value any) (any, bool) {
	raw, ok := value.(map[string]any)
	if !ok {
		return nil, false
	}
	out := map[string]any{}
	for _, key := range []string{"tools", "reasoning", "response_format", "vision"} {
		v, ok := raw[key].(bool)
		if !ok {
			return nil, false
		}
		out[key] = v
	}
	if !valueIsJSONNumber(raw["context_length"]) {
		return nil, false
	}
	out["context_length"] = raw["context_length"]
	modes, ok := raw["tool_choice"].([]any)
	if !ok || len(modes) > 4 {
		return nil, false
	}
	for _, mode := range modes {
		if !valueIsStringEnum(mode, "auto", "none", "required", "named") {
			return nil, false
		}
	}
	out["tool_choice"] = modes
	return out, true
}

var supportedParameterNames = map[string]bool{
	"max_tokens": true, "temperature": true, "top_p": true, "stop": true, "seed": true,
	"frequency_penalty": true, "presence_penalty": true, "tools": true, "tool_choice": true,
	"parallel_tool_calls": true, "reasoning_effort": true, "response_format": true,
}

func sanitizeSupportedParameters(value any) (any, bool) {
	raw, ok := value.([]any)
	if !ok || len(raw) > len(supportedParameterNames) {
		return nil, false
	}
	for _, item := range raw {
		name, ok := item.(string)
		if !ok || !supportedParameterNames[name] {
			return nil, false
		}
	}
	return raw, true
}

// sanitizePoolModelObject re-emits the SPEC-006-R018 closed
// macprovider_pool_model object only for the requested pool view, with every
// member type-checked; anything else is dropped.
func sanitizePoolModelObject(value any, poolID string) (any, bool) {
	raw, ok := value.(map[string]any)
	if !ok || poolID == "" || raw["pool_id"] != poolID || len(raw) != 12 {
		return nil, false
	}
	for _, key := range []string{"pool_id", "pool_model_id", "artifact_hash_algorithm", "artifact_hash", "manifest_core_digest"} {
		if v, ok := raw[key].(string); !ok || v == "" {
			return nil, false
		}
	}
	if raw["disclosure_class"] != poolModelDisclosureClass || raw["price_source"] != "pool_creator_signed" ||
		raw["disclosure_text"] != "Pool-attested, not network-verified" ||
		!isLowerHex64Header(raw["artifact_hash"].(string)) || !isLowerHex64Header(raw["manifest_core_digest"].(string)) ||
		!valueIsJSONNumber(raw["max_context_tokens"]) || !valueIsJSONNumber(raw["manifest_version"]) {
		return nil, false
	}
	poolModelID := raw["pool_model_id"].(string)
	poolModelMatch := poolModelIDRe.FindStringSubmatch(poolModelID)
	if poolModelMatch == nil || poolModelMatch[1] != poolID {
		return nil, false
	}
	sources, ok := raw["runtime_sources"].([]any)
	if !ok || len(sources) == 0 {
		return nil, false
	}
	for _, source := range sources {
		if class, ok := source.(string); !ok || buyerVisibleEngineHeader(class) == "" {
			return nil, false
		}
	}
	price, ok := raw["price"].(map[string]any)
	if !ok || len(price) != 4 {
		return nil, false
	}
	for _, key := range []string{"prompt_rate_per_mtok", "prompt_cache_hit_rate_per_mtok", "completion_rate_per_mtok", "global_multiplier_ppm"} {
		if !valueIsJSONNumber(price[key]) {
			return nil, false
		}
	}
	return raw, true
}

func sanitizeHashVerified(value any) (any, bool) {
	if valueIsBool(value) {
		return value, true
	}
	if s, ok := value.(string); ok && s == "uncatalogued" {
		return value, true
	}
	return nil, false
}

func sanitizeHashVerification(value any) (any, bool) {
	raw, ok := value.(map[string]any)
	if !ok {
		return nil, false
	}
	clean := map[string]any{}
	for key, child := range raw {
		switch key {
		case "status":
			if valueIsStringEnum(child, "all_uncatalogued", "catalog_unavailable", "mismatch", "all_verified", "partial") {
				clean[key] = child
			}
		case "verified_provider_count", "uncatalogued_provider_count", "mismatch_provider_count", "invalid_provider_count":
			if valueIsJSONNumber(child) {
				clean[key] = child
			}
		case "catalogued":
			if valueIsBool(child) {
				clean[key] = child
			}
		}
	}
	return clean, len(clean) > 0
}

func sanitizeTier2Metadata(value any) (any, bool) {
	raw, ok := value.(map[string]any)
	if !ok {
		return nil, false
	}
	clean := map[string]any{}
	for key, child := range raw {
		switch key {
		case "phase":
			if valueIsTier2Phase(child) {
				clean[key] = child
			}
		case "model_hash":
			if modelHash, ok := sanitizeMapFields(child, map[string]func(any) bool{
				"active":                      valueIsBool,
				"state":                       func(v any) bool { return valueIsStringEnum(v, "none", "required", "all", "partial") },
				"verified_count":              valueIsJSONNumber,
				"uncatalogued_count":          valueIsJSONNumber,
				"require_verified":            valueIsBool,
				"catalog_available":           valueIsBool,
				"catalog_load_failed":         valueIsBool,
				"verified_provider_count":     valueIsJSONNumber,
				"uncatalogued_provider_count": valueIsJSONNumber,
			}); ok {
				clean[key] = modelHash
			}
		case "encrypted_leg":
			if encryptedLeg, ok := sanitizeMapFields(child, map[string]func(any) bool{
				"state":                      func(v any) bool { return valueIsStringEnum(v, "none", "all", "partial") },
				"encrypted_provider_count":   valueIsJSONNumber,
				"unencrypted_provider_count": valueIsJSONNumber,
				"mixed":                      valueIsBool,
				"scope":                      func(v any) bool { return valueIsStringEnum(v, "coordinator_to_provider_only") },
			}); ok {
				clean[key] = encryptedLeg
			}
		case "attestation":
			if attestation, ok := sanitizeMapFields(child, map[string]func(any) bool{
				"state":                      func(v any) bool { return valueIsStringEnum(v, "none", "all", "partial", "unsupported") },
				"attested_provider_count":    valueIsJSONNumber,
				"unsupported_provider_count": valueIsJSONNumber,
				"mixed":                      valueIsBool,
			}); ok {
				clean[key] = attestation
			}
		case "behavioral_safety":
			if behavioralSafety, ok := sanitizeMapFields(child, map[string]func(any) bool{
				"state":                func(v any) bool { return valueIsStringEnum(v, "none", "partial", "enforced") },
				"size_cap":             valueIsBool,
				"encoding_validation":  valueIsBool,
				"ttft_anomaly_logging": valueIsBool,
			}); ok {
				clean[key] = behavioralSafety
			}
		}
	}
	return clean, len(clean) > 0
}

func sanitizeMapFields(value any, validators map[string]func(any) bool) (map[string]any, bool) {
	raw, ok := value.(map[string]any)
	if !ok {
		return nil, false
	}
	clean := map[string]any{}
	for key, child := range raw {
		if valid, ok := validators[key]; ok && valid(child) {
			clean[key] = child
		}
	}
	return clean, len(clean) > 0
}

func sanitizeMemberReferences(value any, modelIDs map[string]struct{}) (any, bool) {
	raw, ok := value.([]any)
	if !ok {
		return nil, false
	}
	clean := make([]any, 0, len(raw))
	for _, item := range raw {
		member, ok := item.(string)
		if !ok || !isPublicModelID(member) {
			continue
		}
		if _, ok := modelIDs[member]; ok {
			clean = append(clean, member)
		}
	}
	return clean, len(clean) > 0
}

func valueIsStringEnum(value any, allowed ...string) bool {
	s, ok := value.(string)
	if !ok {
		return false
	}
	for _, candidate := range allowed {
		if s == candidate {
			return true
		}
	}
	return false
}

func valueIsPublicModelID(value any) bool {
	s, ok := value.(string)
	return ok && isPublicModelID(s)
}

func isPublicModelID(s string) bool {
	if s == "" || len(s) > 512 || strings.TrimSpace(s) != s {
		return false
	}
	for _, r := range s {
		switch {
		case r >= 'a' && r <= 'z':
		case r >= 'A' && r <= 'Z':
		case r >= '0' && r <= '9':
		case r == '-' || r == '_' || r == '.' || r == '/' || r == ':' || r == '@' || r == '+':
		default:
			return false
		}
	}
	return true
}

func valueIsTier2Phase(value any) bool {
	switch v := value.(type) {
	case string:
		return v == "mixed"
	case float64:
		return v == 0 || v == 1 || v == 2 || v == 3
	case json.Number:
		i, err := v.Int64()
		return err == nil && i >= 0 && i <= 3
	case int:
		return v >= 0 && v <= 3
	case int64:
		return v >= 0 && v <= 3
	case uint64:
		return v <= 3
	default:
		return false
	}
}

func valueIsBool(value any) bool {
	_, ok := value.(bool)
	return ok
}

func valueIsJSONNumber(value any) bool {
	switch value.(type) {
	case float64, json.Number, int, int64, uint64:
		return true
	default:
		return false
	}
}

func (s *Server) handleHealthz(w http.ResponseWriter, r *http.Request) {
	// HEAD returns the same status/headers as GET with no body (Go's server
	// discards the body for HEAD), so probes using curl -I / k8s / UptimeRobot
	// are not rejected with 405.
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), time.Second)
	defer cancel()
	if err := s.store.Ping(ctx); err != nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"status": "unavailable", "version": s.version, "buyer_hold": s.buyerHoldActive()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"status": "ok", "version": s.version, "buyer_hold": s.buyerHoldActive()})
}

func (s *Server) handleNotFound(w http.ResponseWriter, r *http.Request) {
	writeError(w, http.StatusNotFound, "invalid_request_error", "not_found", "Not Found")
}

func (s *Server) handleUsage(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	validation, ok := s.requireBearer(w, r)
	if !ok {
		return
	}
	// Each read scans the caller's demand rows for the window, so reads are
	// capped per account. The Malibu app reads every 30 s and after a request.
	if decision := s.usageReadLimits.allowPerMinute(validation.AccountID, usageReadsPerMinute, s.now()); !decision.Admitted {
		setConcurrencyRateLimitHeaders(w, decision.Limit, decision.Remaining, decision.RetryAfterSeconds, s.now())
		writeError(w, http.StatusTooManyRequests, "rate_limit_exceeded", "usage_rate_limited", "Usage read rate limit exceeded")
		return
	}
	now := s.now().UTC()
	usageWindow, since, ok := usageWindowStart(r.URL.Query().Get("window"), now)
	if !ok {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_window", "window must be today, 7d, or 30d")
		return
	}
	window := now.Format("2006-01-02")
	// M2-4 / PERF-4: /v1/usage is a GET-only handler — read through
	// the separate read-only handle so a hot explorer query can't
	// stall a buyer-facing usage lookup.
	used, reserved, err := s.readStore().DailyUsage(r.Context(), validation.AccountID, window)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "server_error", "usage_load_failed", "Could not load usage")
		return
	}
	keys, err := s.readStore().ListAPIKeys(r.Context(), validation.AccountID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "server_error", "keys_load_failed", "Could not load API keys")
		return
	}
	// The buyer's own demand rows: per model over the window and the newest
	// requests, failures included. Relay-blind and privacy-class requests
	// write no demand row, so they are absent here too. The breakdown is
	// telemetry: a slow or failed read leaves it empty and keeps the quota.
	demandCtx, cancelDemand := context.WithTimeout(r.Context(), usageDemandReadTimeout)
	models, recent, err := s.readStore().BuyerDemandUsage(demandCtx, demandBuyerHash(s.cfg.Auth.KeyHashSecret, validation.AccountID), since, now.Add(-demandTelemetryRetention), usageRecentRequestsLimit)
	cancelDemand()
	if err != nil {
		slog.Warn("gateway usage demand read failed", "error", err)
		models, recent = nil, nil
	}
	// The limit chat admission enforces for this account, wholesale included.
	limit := s.dailyQuotaForAccount(r.Context(), validation.AccountID)
	billingClass := "donation"
	if s.isWholesaleAccount(validation.AccountID) {
		billingClass = "wholesale_postpaid"
	} else if isPrepaidAccount(validation.AccountID) {
		billingClass = "prepaid"
	}
	remaining := limit - used - reserved
	if remaining < 0 {
		remaining = 0
	}
	reset := resetUnix(window)
	setRateLimitHeaders(w, limit, remaining, reset)
	tier, _ := s.readStore().GetCapacityTier(r.Context())
	writeJSON(w, http.StatusOK, map[string]any{
		"account_id":    validation.AccountID,
		"billing_class": billingClass,
		"window":        usageWindow,
		"window_start":  since.Format(time.RFC3339),
		"quota": map[string]any{
			"window_date": window, "daily_tokens_used": used, "daily_tokens_reserved": reserved,
			"daily_tokens_remaining": remaining, "daily_tokens_limit": limit,
			"resets_at":               time.Unix(reset, 0).UTC().Format(time.RFC3339),
			"concurrency_limit":       s.concurrencyLimitForAccount(validation.AccountID),
			"request_rate_per_second": s.cfg.Quotas.AccountRequestRatePerSecond,
		},
		"settlement_disclosure": makeVerifiedModelSettlementDisclosure(s.cfg.Features.ResponsesAPIEnabled, s.cfg.Features.AnthropicMessagesEnabled),
		"capacity":              map[string]any{"tier": tier.Tier},
		"keys":                  usageKeysJSON(keys),
		"models":                usageModelsJSON(models),
		"recent_requests":       usageRecentJSON(recent),
		"rating":                nil,
	})
}

const (
	// usageRecentRequestsLimit is how many of the buyer's newest requests
	// /v1/usage lists.
	usageRecentRequestsLimit = 20
	// usageReadsPerMinute caps /v1/usage reads per account.
	usageReadsPerMinute = 30
	// usageDemandReadTimeout bounds the per-model and recent-request read.
	usageDemandReadTimeout = 2 * time.Second
)

// usageWindowStart maps the /v1/usage `window` to its start: the UTC day for
// today (the default), else 7 or 30 days back, never earlier than the demand
// rows the gateway keeps.
func usageWindowStart(raw string, now time.Time) (string, time.Time, bool) {
	var window string
	var since time.Time
	switch strings.TrimSpace(raw) {
	case "", "today":
		window = "today"
		since = time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, time.UTC)
	case "7d":
		window, since = "7d", now.Add(-7*24*time.Hour)
	case "30d":
		window, since = "30d", now.Add(-30*24*time.Hour)
	default:
		return "", time.Time{}, false
	}
	if kept := now.Add(-demandTelemetryRetention); since.Before(kept) {
		since = kept
	}
	return window, since, true
}

// usageKeysJSON gives the caller's keys in the SPEC-006 §5.5 shape. `prefix`
// is the key's visible first characters, the same `key_prefix` key creation
// returns; the key itself and its hash are never sent.
func usageKeysJSON(keys []storage.APIKeySummary) []map[string]any {
	out := make([]map[string]any, 0, len(keys))
	for _, k := range keys {
		key := map[string]any{
			"key_id":     k.KeyID,
			"prefix":     k.KeyHashPrefix,
			"status":     k.Status,
			"created_at": k.CreatedAt.UTC().Format(time.RFC3339),
		}
		if !k.RevokedAt.IsZero() {
			key["revoked_at"] = k.RevokedAt.UTC().Format(time.RFC3339)
		}
		out = append(out, key)
	}
	return out
}

func usageModelsJSON(models []storage.BuyerModelUsage) []map[string]any {
	out := make([]map[string]any, 0, len(models))
	for _, m := range models {
		out = append(out, map[string]any{
			"model":                m.Model,
			"requests":             m.Requests,
			"failed_requests":      m.FailedRequests,
			"prompt_tokens":        m.PromptTokens,
			"cached_prompt_tokens": m.CachedPromptTokens,
			"completion_tokens":    m.CompletionTokens,
			"total_tokens":         m.PromptTokens + m.CompletionTokens,
		})
	}
	return out
}

func usageRecentJSON(recent []storage.BuyerRecentRequest) []map[string]any {
	out := make([]map[string]any, 0, len(recent))
	for _, r := range recent {
		out = append(out, map[string]any{
			"created_at":           r.CreatedAt.UTC().Format(time.RFC3339),
			"model":                r.Model,
			"stream":               r.Stream,
			"prompt_tokens":        r.PromptTokens,
			"cached_prompt_tokens": r.CachedPromptTokens,
			"completion_tokens":    r.CompletionTokens,
			"result":               r.TerminalResult,
			"failure_reason":       r.FailureReason,
			"total_latency_ms":     r.TotalLatencyMs,
		})
	}
	return out
}

func (s *Server) handleStickyDelete(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodDelete {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	authn, ok := s.requireBearer(w, r)
	if !ok {
		return
	}
	accountID := authn.AccountID
	upReq, err := http.NewRequestWithContext(r.Context(), r.Method, strings.TrimRight(s.cfg.Coordinator.OperatorURL, "/")+"/internal/sticky?account_id="+url.QueryEscape(accountID), nil)
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "coordinator_unavailable", "Coordinator unavailable")
		return
	}
	// SPEC-006 v0.X R-G3: gateway forwards the buyer-visible request id
	// on every forwarded buyer-facing coordinator call. /v1/sticky is
	// request-scoped audit-diagnostic surface, not a usage-event path,
	// so the join target here is gateway audit_events.request_id ↔
	// coordinator audit_events / request_log diagnostics — NOT the
	// gateway usage_events join used by /v1/chat/completions.
	upReq.Header.Set("X-Request-ID", requestID(r))
	// M3-2 / SECU-4 post-cutover: /internal/sticky uses the
	// service-token-only upstream bearer.
	upReq.Header.Set("Authorization", "Bearer "+s.cfg.Coordinator.UpstreamCoordinatorBearer())
	resp, err := s.client.Do(upReq)
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "coordinator_unavailable", "Coordinator unavailable")
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		writeError(w, http.StatusBadGateway, "api_error", "coordinator_sticky_error", "Coordinator sticky purge error")
		return
	}
	var body map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		writeError(w, http.StatusBadGateway, "api_error", "coordinator_sticky_error", "Coordinator sticky purge error")
		return
	}
	writeJSON(w, resp.StatusCode, body)
}

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	resp, err := s.statusFromPoolz(r.Context())
	if err != nil {
		writeJSON(w, http.StatusOK, statusResponse{
			Status: "down", Degraded: false,
			Coordinator: coordinatorStatus{Status: "down", CheckedAt: s.now().Format(time.RFC3339)},
		})
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleFeedback(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	if !validFeedbackSource(r.Header.Get("X-Feedback-Source")) {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_feedback_source", "feedback source is required")
		return
	}
	ip := s.clientIP(r)
	now := s.now()
	var req struct {
		Rating    int    `json:"rating"`
		Comment   string `json:"comment"`
		RequestID string `json:"request_id"`
		Scope     string `json:"scope"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, s.cfg.Limits.MaxFeedbackBodyBytes)).Decode(&req); err != nil {
		drainIfMaxBytesExceeded(w, r, err, s.cfg.Limits.MaxFeedbackBodyBytes+1)
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_feedback", "Invalid feedback")
		return
	}
	if req.Rating < 1 || req.Rating > 4 {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_rating", "rating must be 1 through 4")
		return
	}
	if len([]byte(req.Comment)) > s.cfg.Limits.MaxFeedbackCommentBytes {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "comment_too_long", "comment too long")
		return
	}
	if req.RequestID != "" && !safeID(req.RequestID) {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request_id", "request_id is invalid")
		return
	}
	if req.Scope == "" {
		if req.RequestID != "" {
			req.Scope = "request"
		} else {
			req.Scope = "account"
		}
	}
	if !validFeedbackScope(req.Scope) {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_feedback_scope", "scope is invalid")
		return
	}
	accountID := ""
	if req.Scope == "playground" {
		if s.demoPaused() {
			writeError(w, http.StatusServiceUnavailable, "server_error", "demo_paused", "Demo is temporarily paused")
			return
		}
		token := r.Header.Get("X-Demo-Token")
		cookieVal, cookiePresent := demoCookieValue(r)
		payload, err := s.demoMgr.ValidateWithCookie(token, cookieVal, cookiePresent, s.clientIP(r), s.now())
		if err != nil {
			writeError(w, http.StatusUnauthorized, "authentication_error", "invalid_demo_token", "Invalid demo token")
			return
		}
		accountID = "demo:" + payload.IP
		ip = payload.IP
	} else {
		validation, ok := s.requireBearer(w, r)
		if !ok {
			return
		}
		accountID = validation.AccountID
	}
	if err := s.store.ReservePublicIssuance(r.Context(), storage.PublicIssuanceReservation{
		Surface: "feedback", ClientIP: ip, WindowStart: now.Add(-time.Hour), Limit: s.cfg.Limits.FeedbackRequestsPerIPPerHour, CreatedAt: now,
	}); err != nil {
		if errors.Is(err, storage.ErrRateLimit) {
			writeError(w, http.StatusTooManyRequests, "rate_limit_exceeded", "feedback_rate_limited", "Feedback rate limit exceeded")
			return
		}
		writeError(w, http.StatusInternalServerError, "server_error", "feedback_limit_check_failed", "Could not check feedback limit")
		return
	}
	event := storage.FeedbackEvent{
		EventID: mustID("fb"), RequestID: req.RequestID, AccountID: accountID, Scope: req.Scope,
		Rating: req.Rating, Comment: req.Comment, CreatedAt: now,
	}
	if err := s.store.InsertFeedbackEvent(r.Context(), event); err != nil {
		writeError(w, http.StatusInternalServerError, "server_error", "feedback_store_failed", "Could not store feedback")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "feedback_id": event.EventID, "received_at": now.Format(time.RFC3339)})
}

type statusResponse struct {
	Status      string            `json:"status"`
	Degraded    bool              `json:"degraded"`
	Coordinator coordinatorStatus `json:"coordinator"`
	Pool        statusPool        `json:"pool"`
	Models      []statusModel     `json:"models"`
	// ServingMaxContextTokens maps a model id to the largest context a
	// serving provider grants (#1570): ready or busy, serving-eligible, full
	// or not. The OpenRouter document advertises it. Not serialized.
	ServingMaxContextTokens map[string]int      `json:"-"`
	ServingToolChoiceModes  map[string][]string `json:"-"`
}

type coordinatorStatus struct {
	Status    string `json:"status"`
	CheckedAt string `json:"checked_at"`
}

type statusPool struct {
	TotalProviders int `json:"total_providers"`
	Ready          int `json:"ready"`
	Busy           int `json:"busy"`
	Degraded       int `json:"degraded"`
	Draining       int `json:"draining"`
	Unavailable    int `json:"unavailable"`
}

type statusModel struct {
	ID                 string `json:"id"`
	ProviderCount      int    `json:"provider_count"`
	ReadyProviderCount int    `json:"ready_provider_count"`
	TotalSlots         int    `json:"total_slots"`
	SlotsFree          int    `json:"slots_free"`
	ReadySlotsTotal    int    `json:"-"`
	ReadySlotsFree     int    `json:"-"`
	MaxContextTokens   int    `json:"max_context_tokens"`
	Degraded           bool   `json:"degraded"`
	Available          bool   `json:"available"`
	Availability       string `json:"availability"`
	// SPEC-002 v1.3.5 §7.4 R-7.4.1 / SPEC-010 v1.5 R-3.3.3 — per
	// SPEC-006 v0.8.1 §5.6 anonymization, the buyer-facing
	// /v1/status surfaces supported_models as a per-model UNION
	// across providers serving this model_id whose
	// PublishesSupportedModels == true (NOT per-provider entries,
	// which would leak provider count fingerprints). The field is
	// OMITTED when the union is empty.
	SupportedModels []string `json:"supported_models,omitempty"`
	ToolChoiceModes []string `json:"tool_choice_modes,omitempty"`
}

// authStateBearerlessDuplicate is the wire value the coordinator emits for
// SPEC-003 v0.8.3 FR-C9.4 bearer-less duplicate sessions on /poolz. The
// authoritative const lives at phase4-coordinator/internal/pool/provider.go
// `AuthBearerlessDuplicate`; the gateway cannot import that package, so the
// value is mirrored here as a string literal. SPEC-002 v1.4.1 is the
// normative contract — if these ever drift, fix SPEC-002 first.
const authStateBearerlessDuplicate = "bearerless_duplicate"

// Non-routable auth_state values mirrored from pool.Provider.RoutingEligible().
// Used when /poolz rows omit routing_eligible (pre-upgrade coordinators).
const (
	authStateSelfMinted = "self_minted"
	authStateMintFailed = "mint_failed"
)

type toolSelectionCapability struct {
	ModelID    string   `json:"model_id"`
	Runtime    string   `json:"runtime"`
	Modes      []string `json:"modes"`
	Validation string   `json:"validation"`
}

type poolzProviderRow struct {
	RuntimeSource             string                    `json:"runtime_source,omitempty"`
	ToolSelectionCapabilities []toolSelectionCapability `json:"tool_selection_capabilities,omitempty"`
	ProviderID                string                    `json:"provider_id"`
	AssignedID                string                    `json:"assigned_id"`
	EndpointURL               string                    `json:"endpoint_url"`
	Hostname                  string                    `json:"hostname"`
	ModelID                   string                    `json:"model_id"`
	State                     string                    `json:"state"`
	SlotsFree                 int                       `json:"slots_free"`
	SlotsTotal                int                       `json:"slots_total"`
	MaxContextTokens          int                       `json:"max_context_tokens"`
	MemoryBytes               int64                     `json:"memory_bytes"`
	CPUCount                  int                       `json:"cpu_count"`
	OperatorIdentity          string                    `json:"operator_identity"`
	SupportedModels           []string                  `json:"supported_models,omitempty"`
	PublishesSupportedModels  bool                      `json:"publishes_supported_models,omitempty"`
	// routing_eligible is coordinator-computed from pool.Provider.RoutingEligible().
	// Omitted on legacy coordinators — gateway falls back to auth_state exclusion.
	RoutingEligible *bool `json:"routing_eligible,omitempty"`
	// serving_eligible is routing_eligible apart from the free-slot term
	// (#1570). Omitted on older coordinators.
	ServingEligible *bool `json:"serving_eligible,omitempty"`
	// in_service is pool.Provider.InService under the public gates: routable,
	// or busy on every slot or under a capacity hold (#2371). Status counts
	// read it; older coordinators omit it.
	InService *bool  `json:"in_service,omitempty"`
	AuthState string `json:"auth_state,omitempty"`
	// ServedModel is set on each row of a multi-model provider session (a
	// warm set of more than one member), one row per (provider, model)
	// entry (SPEC-002-R011). Older coordinators and single-model providers,
	// including a warm set of exactly one member, omit it.
	ServedModel string `json:"served_model,omitempty"`
}

type poolzResponse struct {
	Pool    []poolzProviderRow `json:"pool"`
	Summary struct {
		TotalProviders int `json:"total_providers"`
		Ready          int `json:"ready"`
		// InService is omitted by coordinators older than #2371.
		InService  *int `json:"in_service,omitempty"`
		TotalSlots int  `json:"total_slots"`
		FreeSlots  int  `json:"free_slots"`
	} `json:"summary"`
}

func (s *Server) statusFromPoolz(ctx context.Context) (statusResponse, error) {
	s.mu.RLock()
	if !s.poolz.checkedAt.IsZero() && s.now().Sub(s.poolz.checkedAt) < 10*time.Second {
		cached := s.poolz.body
		s.mu.RUnlock()
		return cached, nil
	}
	s.mu.RUnlock()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(s.cfg.Coordinator.OperatorURL, "/")+"/poolz", nil)
	if err != nil {
		return statusResponse{}, err
	}
	// /poolz is OPERATOR-ONLY on the coordinator (OperatorOnlyBearerMatches):
	// it rejects the service_token. Unlike the /internal/* upstream calls,
	// this poll must send OperatorKey directly, NOT UpstreamCoordinatorBearer()
	// (which prefers ServiceToken once the M3-2 cutover sets it). Validate
	// guarantees OperatorKey is non-empty.
	req.Header.Set("Authorization", "Bearer "+s.cfg.Coordinator.OperatorKey)
	resp, err := s.client.Do(req)
	if err != nil {
		s.flushStatusCache()
		return statusResponse{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		s.flushStatusCache()
		return statusResponse{}, fmt.Errorf("poolz status %d", resp.StatusCode)
	}
	var poolz poolzResponse
	if err := json.NewDecoder(resp.Body).Decode(&poolz); err != nil {
		s.flushStatusCache()
		return statusResponse{}, err
	}
	out := aggregateStatus(poolz, s.cfg.Capacity.ReadyProviderDegradedThreshold, s.now())
	s.mu.Lock()
	s.poolz = statusCache{checkedAt: s.now(), body: out}
	s.mu.Unlock()
	return out, nil
}

func (s *Server) coordinatorBuyerURL() string {
	return s.cfg.Coordinator.BuyerURL
}

func (s *Server) coordinatorOperatorURL() string {
	return s.cfg.Coordinator.OperatorURL
}

func (s *Server) flushStatusCache() {
	s.mu.Lock()
	s.poolz = statusCache{}
	s.mu.Unlock()
}

func aggregateStatus(poolz poolzResponse, readyThreshold int, now time.Time) statusResponse {
	models := map[string]statusModel{}
	stats := map[string]poolzModelStats{}
	supportedSets := map[string]map[string]struct{}{}
	out := statusResponse{
		Status:      "up",
		Coordinator: coordinatorStatus{Status: "up", CheckedAt: now.Format(time.RFC3339)},
	}
	// servingProviders counts providers in service, including one that is
	// busy with every slot in flight (routing_eligible false, #2371).
	servingProviders := 0
	// faulted holds, per model, rows that are neither routable nor in service
	// because they are unavailable, draining or degraded. They never list a
	// model or count in an exposed field; they only let FR-B1's "fewer than
	// half in service" see the model's real provider total.
	faulted := map[string]poolzModelStats{}
	// entrySessions merges the rows of one multi-model provider session so
	// pool-level and serving counts see it once (SPEC-002-R011); per-model
	// counts stay per row. A row without served_model is its own session.
	entrySessions := map[[2]string]*poolzEntrySession{}
	for _, p := range poolz.Pool {
		inService := poolzProviderInService(p)
		var session *poolzEntrySession
		if p.ServedModel != "" {
			key := [2]string{p.ProviderID, p.AssignedID}
			if session = entrySessions[key]; session == nil {
				session = &poolzEntrySession{}
				entrySessions[key] = session
			}
		}
		if inService {
			if session != nil {
				session.inService = true
			} else {
				servingProviders++
			}
		}
		if poolzProviderServesContext(p) && p.ModelID != "" {
			if out.ServingToolChoiceModes == nil {
				out.ServingToolChoiceModes = map[string][]string{}
			}
			out.ServingToolChoiceModes[p.ModelID] = mergeToolChoiceModes(out.ServingToolChoiceModes[p.ModelID], p)
		}
		// #1570: the OpenRouter document's context comes from serving
		// providers, including one that is busy with no free slot (which
		// routing_eligible excludes).
		if poolzProviderServesContext(p) && p.ModelID != "" && p.MaxContextTokens > out.ServingMaxContextTokens[p.ModelID] {
			if out.ServingMaxContextTokens == nil {
				out.ServingMaxContextTokens = map[string]int{}
			}
			out.ServingMaxContextTokens[p.ModelID] = p.MaxContextTokens
		}
		// SPEC-003 v0.8.3 FR-C9.4 + pool.Provider.RoutingEligible() — sessions
		// admitted to /poolz for operator visibility but excluded from buyer
		// routing (self_minted, bearerless_duplicate, pending receipt rotation,
		// etc.) MUST NOT contribute to buyer-facing capacity counts. A
		// provider in service but full still counts (#2371).
		routable := poolzProviderCountsTowardBuyerCapacity(p)
		if !routable && !inService {
			if p.ModelID != "" && poolzProviderFaulted(p) {
				f := faulted[p.ModelID]
				f.TotalProviders++
				if p.State == "unavailable" || p.State == "draining" {
					f.UnavailableOrDraining++
				}
				faulted[p.ModelID] = f
			}
			continue
		}
		if session != nil {
			if !session.counted || poolzStateRank(p.State) > poolzStateRank(session.state) {
				session.state = p.State
			}
			session.counted = true
		} else {
			countPoolzState(&out.Pool, p.State)
		}
		if p.ModelID == "" {
			continue
		}
		m := models[p.ModelID]
		m.ID = p.ModelID
		m.ProviderCount++
		m.TotalSlots += p.SlotsTotal
		// Free slots and the ready capacity the OpenRouter document reads
		// come only from routable rows: a held provider's slots are not free.
		if routable {
			m.SlotsFree += p.SlotsFree
		}
		if p.State == "ready" && routable {
			m.ReadyProviderCount++
			m.ReadySlotsTotal += p.SlotsTotal
			m.ReadySlotsFree += p.SlotsFree
		}
		if p.MaxContextTokens > m.MaxContextTokens {
			m.MaxContextTokens = p.MaxContextTokens
		}
		models[p.ModelID] = m
		if p.PublishesSupportedModels && len(p.SupportedModels) > 0 {
			if supportedSets[p.ModelID] == nil {
				supportedSets[p.ModelID] = map[string]struct{}{}
			}
			for _, s := range p.SupportedModels {
				supportedSets[p.ModelID][s] = struct{}{}
			}
		}
		st := stats[p.ModelID]
		st.TotalProviders++
		if p.State == "ready" {
			st.Ready++
		}
		if inService {
			st.Serving++
		}
		if routable && (p.State == "ready" || p.State == "busy") {
			st.RoutableSlotsFree += p.SlotsFree
		}
		if p.State == "unavailable" || p.State == "draining" {
			st.UnavailableOrDraining++
		}
		stats[p.ModelID] = st
	}
	for _, session := range entrySessions {
		if session.inService {
			servingProviders++
		}
		if session.counted {
			countPoolzState(&out.Pool, session.state)
		}
	}
	// SPEC-002 v1.4.1 — the summary fallback only fires when the coordinator
	// omitted the detailed `pool` array entirely (e.g. a redacted/summary-only
	// response). It MUST NOT fire when `pool` rows ARE present but all have
	// been excluded by the non-routable aggregation gate above; otherwise the
	// coordinator's summary (which includes bearerless rows in
	// `total_providers`) would reintroduce excluded capacity on the buyer-
	// facing surface. The condition is on `len(poolz.Pool)`, not on
	// `out.Pool.TotalProviders`, so an all-bearerless pool collapses to no-
	// capacity instead of falling through to the summary.
	if len(poolz.Pool) == 0 && poolz.Summary.TotalProviders > 0 {
		out.Pool.TotalProviders = poolz.Summary.TotalProviders
		out.Pool.Ready = poolz.Summary.Ready
		if poolz.Summary.InService != nil && *poolz.Summary.InService > servingProviders {
			servingProviders = *poolz.Summary.InService
		}
		// The summary carries ready and in_service only: busy is the in-service
		// remainder and the rest is unavailable, so the five counters still sum
		// to total_providers (SPEC-006 §5.6).
		if busy := servingProviders - out.Pool.Ready; busy > 0 {
			out.Pool.Busy = busy
		}
		if rest := out.Pool.TotalProviders - out.Pool.Ready - out.Pool.Busy; rest > 0 {
			out.Pool.Unavailable = rest
		}
	}
	// SPEC-006 §5.6: idle and degraded are decided by serving providers, so
	// a pool whose providers are all busy serving is up, not idle or degraded.
	if out.Pool.Ready > servingProviders {
		servingProviders = out.Pool.Ready
	}
	if servingProviders == 0 {
		out.Status = "idle"
		out.Degraded = false
	} else if servingProviders < readyThreshold {
		out.Status = "degraded"
		out.Degraded = true
	}
	for modelID, set := range supportedSets {
		if len(set) == 0 {
			continue
		}
		m := models[modelID]
		m.SupportedModels = sortedKeys(set)
		models[modelID] = m
	}
	for _, model := range models {
		model.ToolChoiceModes = out.ServingToolChoiceModes[model.ID]
		st := stats[model.ID]
		if f, ok := faulted[model.ID]; ok {
			st.TotalProviders += f.TotalProviders
			st.UnavailableOrDraining += f.UnavailableOrDraining
			stats[model.ID] = st
		}
		model.Degraded = computeDegraded(stats[model.ID])
		model.Available, model.Availability = computeAvailability(stats[model.ID])
		out.Models = append(out.Models, model)
	}
	sort.Slice(out.Models, func(i, j int) bool { return out.Models[i].ID < out.Models[j].ID })
	return out
}

// poolzEntrySession is one multi-model provider session seen through its
// entry rows: it is in service when any row is, and counts in the pool with
// the best state of its counted rows.
type poolzEntrySession struct {
	counted, inService bool
	state              string
}

func poolzStateRank(state string) int {
	switch state {
	case "ready":
		return 4
	case "busy":
		return 3
	case "degraded":
		return 2
	case "draining":
		return 1
	default:
		return 0
	}
}

// countPoolzState adds one provider session in state to the pool counters.
func countPoolzState(pool *statusPool, state string) {
	pool.TotalProviders++
	switch state {
	case "ready":
		pool.Ready++
	case "busy":
		pool.Busy++
	case "degraded":
		pool.Degraded++
	case "draining":
		pool.Draining++
	default:
		pool.Unavailable++
	}
}

// poolzProviderFaulted reports a row excluded from buyer capacity because of
// its own state (unavailable, draining, degraded), not because its session
// failed credential trust; the latter never counts toward a model (FR-C9.4).
func poolzProviderFaulted(p poolzProviderRow) bool {
	switch p.AuthState {
	case authStateBearerlessDuplicate, authStateSelfMinted, authStateMintFailed:
		return false
	}
	return p.State == "unavailable" || p.State == "draining" || p.State == "degraded"
}

// poolzProviderInService reports a ready or busy row the coordinator marks
// in_service (#2371): routable, or full with every other gate passed. Older
// coordinators omit in_service; the row falls back to serving_eligible, then
// to the routing predicate.
func poolzProviderInService(p poolzProviderRow) bool {
	if p.State != "ready" && p.State != "busy" {
		return false
	}
	if p.InService != nil {
		return *p.InService
	}
	return poolzProviderServesContext(p)
}

// poolzProviderCountsTowardBuyerCapacity mirrors pool.Provider.RoutingEligible()
// for buyer-facing /v1/status aggregation.
// poolzProviderServesContext reports whether a /poolz row's context is
// servable: a ready or busy provider the coordinator marks serving-eligible
// (routing-eligible apart from free slots). Older coordinators omit
// serving_eligible, so the row falls back to the routing predicate.
func poolzProviderServesContext(p poolzProviderRow) bool {
	if p.State != "ready" && p.State != "busy" {
		return false
	}
	if p.ServingEligible != nil {
		return *p.ServingEligible
	}
	return poolzProviderCountsTowardBuyerCapacity(p)
}

func poolzProviderCountsTowardBuyerCapacity(p poolzProviderRow) bool {
	if p.RoutingEligible != nil {
		return *p.RoutingEligible
	}
	switch p.AuthState {
	case authStateBearerlessDuplicate, authStateSelfMinted, authStateMintFailed:
		return false
	default:
		return true
	}
}

type poolzModelStats struct {
	TotalProviders        int
	UnavailableOrDraining int
	Ready                 int
	Serving               int
	RoutableSlotsFree     int
}

func computeDegraded(modelStats poolzModelStats) bool {
	if modelStats.TotalProviders == 0 {
		return true
	}
	if modelStats.UnavailableOrDraining == modelStats.TotalProviders {
		return true
	}
	// SPEC-002 FR-B1: busy providers are serving, and zero free slots is
	// capacity (reported by availability), not degradation (#2371).
	return (2 * modelStats.Serving) < modelStats.TotalProviders
}

// computeAvailability (SPEC-006 §5.6): no provider in service is
// no_awake_provider; providers in service with no routable free slot is
// no_free_slots, so a model whose providers are all busy is not "warming up".
func computeAvailability(modelStats poolzModelStats) (bool, string) {
	if modelStats.Serving == 0 {
		return false, "no_awake_provider"
	}
	if modelStats.RoutableSlotsFree == 0 {
		return false, "no_free_slots"
	}
	return true, "available"
}

func sortedKeys(set map[string]struct{}) []string {
	keys := make([]string, 0, len(set))
	for k := range set {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

func validFeedbackScope(scope string) bool {
	return scope == "request" || scope == "session" || scope == "account" || scope == "playground"
}

func validFeedbackSource(source string) bool {
	source = strings.TrimSpace(source)
	if source == "" || len(source) > 64 {
		return false
	}
	for _, r := range source {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-' || r == '.' {
			continue
		}
		return false
	}
	return true
}

func safeID(v string) bool {
	if len(v) > 128 {
		return false
	}
	for _, ch := range v {
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-' {
			continue
		}
		return false
	}
	return true
}

type requestIDKey struct{}

func requestID(r *http.Request) string {
	if v, ok := r.Context().Value(requestIDKey{}).(string); ok {
		return v
	}
	return newUUID()
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

// gatewayRetryableByCode mirrors phase4-coordinator/internal/buyer/server.go's
// spec018RetryableByCode (SPEC-006 §5.2). The coordinator and gateway are
// separate Go modules with no shared package, so this table is intentionally
// duplicated rather than imported — keep both in sync when a new buyer-
// visible transient/availability code is introduced on either service. A
// code absent from this table defaults to Go's zero value (false) via
// gatewayRetryable, which is the correct default for the gateway's many
// permanent/client codes (auth, validation, admin, oauth, quota-shape).
//
// Round-2 3-lane re-audit rule (H-R2/M-R2-2/M-R2-3): retryable, any
// Retry-After/reset header the same path sets, and the human message
// wording must all agree for every code — a positive Retry-After or
// "retry later"/"temporarily" wording means the code MUST be true.
// TestGatewayErrorCodeCompleteness enforces every code literal the error
// writers can emit is accounted for here or in gatewayPermanentCodes, so a
// future unclassified code fails a test instead of shipping a silent
// false-default contradiction (closes L-R2-2).
//
// The coordinator-owned codes below (no_provider_available through
// rate_limited) are included even though the gateway only ever reaches them
// via coordinatorErrorRetryable's fallback (openAIErrorRetryable already
// preserves the coordinator's own verdict when the forwarded body carries
// one) — that fallback only fires on a malformed/legacy body, and it must
// not silently reintroduce finding H2 by defaulting a transient code to
// false just because it took the fallback path.
var gatewayRetryableByCode = map[string]bool{
	// Transient availability/timeout — the buyer should retry (SPEC-006 §5.2).
	"no_provider_available":      true,
	"provider_error":             true,
	"provider_timeout":           true,
	"provider_disconnected":      true,
	"provider_failed":            true,
	"provisional_quota_exceeded": true,
	"preflight_rejected":         true,
	"idempotency_unavailable":    true,
	"rate_limited":               true,
	// Gateway-generated transient/availability codes (no coordinator-body
	// equivalent — the gateway itself constructs these envelopes).
	"coordinator_unavailable":   true,
	"storage_unavailable":       true,
	"upstream_provider_error":   true,
	"invalid_provider_usage":    true,
	"invalid_provider_response": true,
	// rate_limit_exceeded-typed 429s that actually ship a backoff signal
	// (Retry-After via setConcurrencyRateLimitHeaders, or X-RateLimit-Reset
	// via setRateLimitHeaders) — H-R2. (signup_rate_limited was the one
	// rate_limit_exceeded code left true only because the round-3 revert
	// didn't name it; runbook item 20 reverted it to false alongside its
	// three siblings — see gatewayPermanentCodes.)
	"account_request_rate_exceeded":     true,
	"account_concurrency_exceeded":      true,
	"demo_concurrency_exceeded":         true,
	"wallet_session_rate_limited":       true,
	"wallet_session_storage_conflict":   true,
	"relay_blind_metadata_rate_limited": true,
	"usage_rate_limited":                true,
	"relay_blind_key_expired":           true,
	"relay_blind_decrypt_failed":        true,
	"relay_blind_provider_unsupported":  true,
	"privacy_class_posture_stale":       true,
	// Operator-controlled capacity pauses (M-R2-3 + sweep): the wording on
	// all three ("paused"/"closed ... while capacity catches up") already
	// promises the buyer this resolves with time; the code must agree.
	"public_api_paused":          true,
	"demo_paused":                true,
	"capacity_signup_closed":     true,
	"routed_billing_unavailable": true,
	"routed_backend_unavailable": true,
	"routed_backend_busy":        true,
}

// gatewayPermanentCodes is the explicit "yes, false is correct" allow-list
// for TestGatewayErrorCodeCompleteness: every other code literal the error
// writers can emit (auth, validation, admin, oauth signup/account flows,
// resource-not-found, cap/shape violations) that is genuinely not
// retryable — retrying the identical request cannot succeed. Codes absent
// from BOTH this set and gatewayRetryableByCode fail that test, so a new
// code must be explicitly triaged into one set or the other rather than
// silently defaulting to false.
var gatewayPermanentCodes = map[string]bool{
	// #2362: the daily token quota refills only at X-RateLimit-Reset (the
	// next UTC day), so an automatic retry cannot succeed now. Agrees with
	// the coordinator's table.
	"quota_exhausted": true,
	// #2361: the /v1/responses form of wallet_session_exhausted; the session
	// cap never refills, and Codex stops only on this code.
	"budget_reached":          true,
	"invalid_buyer_hold":      true,
	"context_length_exceeded": true,
	"method_not_allowed":      true, "invalid_window": true, "invalid_kill_switch": true,
	"invalid_kill_switch_version": true, "invalid_capacity_signal": true,
	"byom_non_settlement_unavailable": true,
	"invalid_operator_token":          true, "invalid_demo_token": true, "missing_bearer_token": true,
	"invalid_api_key": true, "api_key_revoked": true, "account_blocked": true,
	"not_found": true, "session_id_untyped": true, "query_timeout": true,
	"oauth_callback_not_allowed": true, "oauth_action_unknown": true,
	"oauth_return_to_not_allowed": true, "oauth_state_invalid": true,
	"oauth_scope_forbidden": true, "invalid_handoff": true, "api_key_not_found": true,
	"invalid_request_body": true, "request_too_large": true, "invalid_request": true,
	"invalid_swarm_spec": true, "invalid_swarm_flow": true,
	"n_must_be_1": true, "max_tokens_exceeded": true, "token_limit_overflow": true,
	"duplicate_request_id": true, "invalid_conversation_tag": true,
	"invalid_feedback_source": true, "invalid_feedback": true, "invalid_rating": true,
	"comment_too_long": true, "invalid_request_id": true, "invalid_feedback_scope": true,
	"invalid_limit": true, "invalid_cursor": true, "invalid_settlement_target": true, "invalid_settlement_release_holds_request": true, "api_key_lookup_failed": true,
	"ambiguous_credentials":                    true,
	"json_schema_non_strict_unsupported":       true,
	"request_content_encoding_unsupported":     true,
	"unsupported_content_shape":                true,
	"wallet_account_auth_required":             true,
	"invalid_wallet_session":                   true,
	"wallet_algorithm_unsupported":             true,
	"wallet_canonical_invalid":                 true,
	"wallet_challenge_consumed":                true,
	"wallet_challenge_expired":                 true,
	"wallet_identity_conflict":                 true,
	"wallet_signature_invalid":                 true,
	"wallet_session_admission_failed":          true,
	"wallet_session_active_cap_exceeded":       true,
	"wallet_session_body_forbidden":            true,
	"wallet_session_cap_invalid":               true,
	"wallet_session_challenge_failed":          true,
	"wallet_session_duplicate_request":         true,
	"wallet_session_expiry_invalid":            true,
	"wallet_session_expired":                   true,
	"wallet_session_exhausted":                 true,
	"wallet_session_inactive":                  true,
	"wallet_session_issuance_failed":           true,
	"wallet_session_load_failed":               true,
	"wallet_session_lookup_failed":             true,
	"wallet_session_model_not_allowed":         true,
	"wallet_session_not_found":                 true,
	"wallet_session_query_forbidden":           true,
	"wallet_session_replay_capacity_exhausted": true,
	"wallet_session_replay_mismatch":           true,
	"wallet_session_request_cap_exceeded":      true,
	"wallet_session_request_id_required":       true,
	"wallet_session_revoked":                   true,
	"wallet_session_scope_mismatch":            true,
	"wallet_session_signature_invalid":         true,
	"wallet_session_signature_stale":           true,
	"wallet_session_store_failed":              true,
	"wallet_sessions_disabled":                 true,
	"wallet_account_mismatch":                  true,
	"relay_blind_disabled":                     true,
	"relay_blind_envelope_invalid":             true,
	"relay_blind_route_reservation_invalid":    true,
	"relay_blind_replay":                       true,
	"relay_blind_downgrade_rejected":           true,
	"relay_blind_endpoint_unsupported":         true,
	"relay_blind_required_unavailable":         true,
	"relay_blind_ciphertext_invalid":           true,
	"relay_blind_committed_failed":             true,
	"privacy_class_disabled":                   true,
	"privacy_class_unavailable":                true,
	"privacy_class_downgrade_rejected":         true,
	"privacy_class_unconfirmed":                true,
	// Round-3 SECURITY MEDIUM revert: round-2 classified these three true
	// as part of the rate_limit_exceeded family, but unlike
	// account_request_rate_exceeded/account_concurrency_exceeded/
	// demo_concurrency_exceeded/quota_exhausted, none of these three ships
	// a Retry-After or reset header, AND none sits behind the 30-RPS
	// account-level rate clamp (chatStartLimits) the way /v1/chat/completions
	// does — so retryable:true here would tell a conforming SDK to
	// auto-retry a 429 with zero backoff against an endpoint with no other
	// throttle, a DoS-amplification risk. Reverted to false.
	"feedback_rate_limited": true, "oauth_state_rate_limited": true,
	"demo_session_rate_limited": true,
	// Runbook item 20 (deferred from #548 r4 audit): signup_rate_limited is
	// the same shape — a per-IP-per-day signup cap (oauth.go
	// createSignupAccount, SignupAccountsPerIPPerDay over a 24h window)
	// emitted with no Retry-After header and outside the chat-path rate
	// clamp. #548 left it true only because the round-3 revert didn't name
	// it. Retrying the identical signup within the 24h window cannot
	// succeed, so zero-backoff SDK auto-retry is pure DoS amplification.
	"signup_rate_limited": true,
	// Internal-fault codes: absent Retry-After/reset header and no
	// "retry later" wording, so the sweep's rule doesn't require true —
	// these are ambiguous store/settlement faults, not availability
	// signals, and reclassifying them is out of this sweep's scope.
	"settlement_failed": true, "admin_state_write_failed": true,
	"feedback_summary_failed": true, "demand_latency_failed": true, "capacity_signal_store_failed": true,
	"capacity_tier_load_failed": true, "capacity_signal_load_failed": true,
	"state_generation_failed": true, "session_generation_failed": true,
	"oauth_state_store_failed": true, "oauth_exchange_failed": true,
	"api_key_issuance_failed": true, "account_lookup_failed": true,
	"signup_limit_check_failed": true, "account_create_failed": true,
	"identity_create_failed": true, "signup_event_failed": true,
	"demo_session_check_failed": true, "demo_token_issuance_failed": true,
	"demo_session_record_failed": true, "api_key_rotation_failed": true,
	"api_key_revoke_failed": true, "internal_error": true,
	"coordinator_models_error": true, "coordinator_rate_card_error": true,
	"coordinator_receipt_error": true, "coordinator_stats_error": true,
	"tier2_metadata_unavailable": true, "demo_receipt_forbidden": true,
	"wallet_session_receipt_forbidden": true,
	"receipt_forbidden":                true,
	"usage_load_failed":                true, "keys_load_failed": true,
	"invalid_swarm_id": true, "invalid_seat_id": true,
	"swarm_not_found": true, "swarm_usage_load_failed": true,
	"coordinator_sticky_error": true, "feedback_limit_check_failed": true,
	"feedback_store_failed": true, "settlement_hold_not_found": true, "settlement_reconcile_load_failed": true, "settlement_release_holds_load_failed": true,
	"nonce_unavailable": true, "docs_missing": true, "docs_render_failed": true,
	"privacy_missing": true, "privacy_render_failed": true,
	"quota_reservation_failed": true, "concurrency_reservation_failed": true,
	// Gateway-side stream/cap-shape codes (mirrors the coordinator's own
	// byte/schema cap family, all false): retrying the same request/prompt
	// deterministically re-triggers the same cap, so these are permanent
	// from the buyer's perspective even though the underlying cause is a
	// provider response.
	"stream_malformed": true, "stream_output_exceeded": true, "stream_truncated": true,
	// SPEC-042-R010 pool taxonomy. Both non-retryable: pool_unavailable is the
	// generic non-disclosing denial (retrying the identical request cannot flip
	// authorization/capability), and pool_selection_invalid is a deterministic
	// client-side conflict. A 503 pool_unavailable carries no Retry-After
	// (setGatewayRetryAfter only fires for retryable codes), matching the
	// SPEC-042 R010 table (503 | no).
	"pool_unavailable": true, "pool_selection_invalid": true,
	// SPEC-006 §5.11 creator self-serve proxy.
	"creator_upstream_error": true, "creator_identity_lookup_failed": true,
	"demo_creator_forbidden": true, "wallet_session_creator_forbidden": true,
	// SPEC-050-R011 /v1/stake proxy.
	"stake_upstream_error": true, "balance_upstream_error": true, "stake_identity_lookup_failed": true,
	"demo_stake_forbidden": true, "wallet_session_stake_forbidden": true,
	// SPEC-006-R016 buyer engine selection: the named engine cannot serve the
	// same request on this route later, and a bad selector is a client error.
	"engine_unavailable": true, "invalid_engine_selection": true,
	// SPEC-006-R019 buyer privacy mode: the request as sent can never satisfy
	// the stated boundary, so retrying it unchanged cannot succeed.
	"invalid_privacy_mode": true, "privacy_mode_unsatisfied": true,
	// The stream reached its stream_ceiling while the provider was still
	// producing. The same request runs into the same limit, and an automatic
	// retry re-bills the partial output; the buyer lowers max_tokens instead.
	"request_timeout": true,
	// SPEC-006-R030 Router Backend Phase A permanent client/billing errors.
	"routed_model_demo_forbidden":           true,
	"routed_model_wallet_session_forbidden": true,
	"routed_model_billing_unsupported":      true,
	"routed_model_endpoint_unsupported":     true,
	"routed_model_unpriced":                 true,
	"insufficient_balance":                  true,
	"allowance_exhausted":                   true,
	"routed_backend_error":                  true,
	"unsupported_media":                     true,
}

func gatewayRetryable(code string) bool {
	return gatewayRetryableByCode[code]
}

// gatewayRetryAfterByCode holds a fixed Retry-After value (seconds, as a
// header string) for specific codes whose backoff window is a known
// constant that must be preserved or set explicitly, distinct from the
// generic 1s fast-availability default:
//   - provisional_quota_exceeded mirrors the coordinator's own fixed 3600s
//     window (phase4-coordinator/internal/buyer/server.go's
//     writeErrorTypedParam). copyCleanHeaders strips the coordinator's own
//     Retry-After as gateway-owned (issue #190) before this runs, so
//     without this table the buyer would see retryable:true with zero
//     backoff hint (M-R2-2) even though the coordinator already computed
//     the right value.
//   - the capacity-pause codes use a longer, human-pause-appropriate
//     window (M-R2-3) — 1s is right for a fast transient blip, wrong for
//     an operator-toggled pause that won't resolve for many seconds.
var gatewayRetryAfterByCode = map[string]string{
	"provisional_quota_exceeded": "3600",
	"public_api_paused":          "30",
	"demo_paused":                "30",
	"capacity_signup_closed":     "30",
	"no_provider_available":      "1",
}

// gatewayTransientRetryAfterSeconds is a modest, bounded backoff hint the
// gateway attaches to its own retryable 503/504 responses so conforming
// buyer SDKs back off instead of hot-looping a degraded coordinator (see
// the 2026-07-10 single-provider-pool empty-pool outage). This mirrors the
// "Retry-After: 1" convention the coordinator already uses on its own
// rate-limited Tier-2 disclosure endpoints. copyCleanHeadersWithReceipt
// already strips any upstream Retry-After as gateway-owned (issue #190);
// this supplies the gateway's own value rather than leaving it absent.
const gatewayTransientRetryAfterSeconds = "1"

// setGatewayRetryAfter sets Retry-After when retryable, preferring a
// code-specific fixed value (gatewayRetryAfterByCode) over the generic
// 503/504 fast-availability default. Codes with their own request-specific
// Retry-After (the concurrency/rate-limit family — setConcurrencyRateLimitHeaders/
// setRateLimitHeaders, called by the handler before writeError) are 429s,
// which this generic 503/504 gate never touches, so their existing header
// is left alone either way.
func setGatewayRetryAfter(w http.ResponseWriter, status int, code string, retryable bool) {
	if !retryable {
		return
	}
	if v, ok := gatewayRetryAfterByCode[code]; ok {
		w.Header().Set("Retry-After", v)
		return
	}
	if status == http.StatusServiceUnavailable || status == http.StatusGatewayTimeout {
		w.Header().Set("Retry-After", gatewayTransientRetryAfterSeconds)
	}
}

func writeError(w http.ResponseWriter, status int, typ, code, message string) {
	retryable := gatewayRetryable(code)
	setGatewayRetryAfter(w, status, code, retryable)
	payload := map[string]any{"message": message, "type": typ, "param": nil, "code": code, "retryable": retryable}
	if metadata := relayBlindOutcomeMetadata(w.Header(), code); metadata != nil {
		payload["macprovider"] = metadata
	}
	writeJSON(w, status, map[string]any{"error": payload})
}

func writeSpec019PreflightError(w http.ResponseWriter, status int, code, message, param string) {
	// Retryable is derived from the same classifier writeError/writeSSEError
	// use, rather than hardcoded, so a future call site can't silently
	// disagree with gatewayRetryableByCode (the exact shape of this sweep's
	// finding, applied preemptively here).
	writeJSON(w, status, map[string]any{
		"error": map[string]any{
			"message":        message,
			"type":           "invalid_request_error",
			"param":          param,
			"code":           code,
			"retryable":      gatewayRetryable(code),
			"request_id":     nil,
			"inference_ran":  false,
			"settlement_ran": false,
		},
	})
}

func copyCleanHeaders(dst, src http.Header) {
	copyCleanHeadersFiltered(dst, src, false, true)
}

func copyCleanHeadersWithoutPoolModelDisclosure(dst, src http.Header) {
	copyCleanHeadersFiltered(dst, src, false, false)
}

func copyReceiptEligibleHeaders(dst, src http.Header) {
	copyCleanHeadersFiltered(dst, src, true, true)
}

func copyReceiptEligibleHeadersWithoutPoolModelDisclosure(dst, src http.Header) {
	copyCleanHeadersFiltered(dst, src, true, false)
}

func copyCleanHeadersFiltered(dst, src http.Header, allowReceipt bool, allowPoolModelDisclosure bool) {
	if !allowPoolModelDisclosure {
		dst.Del(poolModelDisclosureResponseHeader)
		dst.Del(poolManifestCoreDigestResponseHeader)
	}
	for key, values := range src {
		if strings.EqualFold(key, "Content-Length") || strings.EqualFold(key, "Trailer") {
			continue
		}
		if allowReceipt && isReceiptResponseHeader(key) {
			for _, value := range values {
				if receipt := buyerVisibleReceiptHeader(value); receipt != "" {
					dst.Add(key, receipt)
				}
			}
			continue
		}
		// SPEC-018 AC-45 / SPEC-006 §5.4 response-pass-through allowlist:
		// the coordinator's buyer-visible X-MacProvider-Streaming-Mode
		// diagnostic must survive the blanket X-MacProvider-* strip below.
		// The value is validated against AC-45's closed enum so a
		// compromised or misconfigured upstream cannot smuggle arbitrary
		// header content past the strip (defense-in-depth — the value is
		// coordinator-set). Unconditional (both receipt-eligible and
		// non-receipt paths) because the coordinator emits it on the
		// streaming 200 path that flows through copyCleanHeaders.
		if isStreamingModeResponseHeader(key) {
			for _, value := range values {
				if mode := buyerVisibleStreamingModeHeader(value); mode != "" {
					dst.Set(streamingModeResponseHeader, mode)
					break
				}
			}
			continue
		}
		// SPEC-006-R016 / §8.3: the served runtime class survives the strip,
		// but only as one exact value of the closed vocabulary.
		// SPEC-006-R020: the coordinator route trace survives the strip only
		// as an exact SPEC-002-R007 value.
		if strings.EqualFold(key, routeTraceResponseHeader) {
			for _, value := range values {
				if trace := buyerVisibleRouteTraceHeader(value); trace != "" {
					dst.Set(routeTraceResponseHeader, trace)
					break
				}
			}
			continue
		}
		if isEngineResponseHeader(key) {
			for _, value := range values {
				if class := buyerVisibleEngineHeader(value); class != "" {
					dst.Set(engineResponseHeader, class)
					break
				}
			}
			continue
		}
		// SPEC-006-R018 (#1816): a pool model's disclosure headers survive
		// successful pool-model dispatch only as the exact literal / 64
		// lowercase hex. Callers that do not have gateway-validated served
		// pool-model context pass allowPoolModelDisclosure=false so stale or
		// spoofed upstream values cannot imply an accepted pool route.
		if value, ok := buyerVisiblePoolModelHeader(key, values); ok {
			if allowPoolModelDisclosure && value != "" {
				dst.Set(http.CanonicalHeaderKey(key), value)
			}
			continue
		}
		if isMacProviderHeader(key) || isProviderIdentityHeader(key) {
			continue
		}
		// Issue #190: the gateway is authoritative for rate-limit
		// and Retry-After headers on chat responses. Dropping any
		// upstream values prevents duplicate / contradictory
		// headers that SDKs may parse inconsistently (comma-joined
		// repeats in some HTTP libraries).
		if isGatewayOwnedRateLimitHeader(key) {
			continue
		}
		if isGatewayOwnedCorrelationHeader(key) {
			continue
		}
		for _, value := range values {
			dst.Add(key, value)
		}
	}
}

// Issue #190: header names the gateway emits and treats as
// authoritative on /v1/chat/completions responses. Upstream
// (coordinator / provider) variants of the same name are dropped
// in copyCleanHeadersWithReceipt so the gateway-set values are
// the only ones the buyer sees.
func isGatewayOwnedRateLimitHeader(key string) bool {
	switch strings.ToLower(key) {
	case "x-ratelimit-limit",
		"x-ratelimit-remaining",
		"x-ratelimit-reset",
		"x-ratelimit-limit-requests",
		"x-ratelimit-remaining-requests",
		"x-ratelimit-reset-requests",
		"retry-after":
		return true
	}
	return false
}

func isGatewayOwnedCorrelationHeader(key string) bool {
	return strings.EqualFold(key, "X-Request-ID")
}

func isReceiptResponseHeader(key string) bool {
	return strings.EqualFold(key, "X-MacProvider-Receipt")
}

// streamingModeResponseHeader is the SPEC-018 AC-45 buyer-visible
// diagnostic. The coordinator sets it on streaming 200 responses; the
// gateway allowlists it through the X-MacProvider-* strip per the
// SPEC-006 §5.4 response-pass-through allowlist.
const streamingModeResponseHeader = "X-MacProvider-Streaming-Mode"

func isStreamingModeResponseHeader(key string) bool {
	return strings.EqualFold(key, streamingModeResponseHeader)
}

// buyerVisibleStreamingModeHeader returns the value only if it is byte-exactly
// one of AC-45's canonical streaming-mode values, else "" (drop). The
// match is strict — no trimming or case-folding — because SPEC-006 §5.4
// mandates dropping any value outside the closed enum rather than normalizing
// it, and the coordinator emits the bare constants verbatim, so a value with
// surrounding whitespace or altered case is not something the trusted upstream
// produces. The header is observation-only (SPEC-018 §10d.4) — buyers MUST NOT
// negotiate on it — so the strict enum guard is safe and prevents header
// injection should the upstream ever be compromised.
func buyerVisibleStreamingModeHeader(raw string) string {
	for _, mode := range streamingModeValues {
		if raw == mode {
			return raw
		}
	}
	return ""
}

// streamingModeValues is the SPEC-018 AC-45 streaming-mode vocabulary.
// TestServingVocabulariesMatchStoredChecks pins it to the demand_events
// streaming_mode CHECK (storage.DemandStreamingModes).
var streamingModeValues = []string{"incremental", "buffered_kill_switch", "buffered_provider_downgrade", "buffered_tool_selection"}

func buyerVisibleReceiptHeader(raw string) string {
	value := strings.TrimSpace(raw)
	if value == "" || len(value) > 4096 {
		return ""
	}
	for i := 0; i < len(value); i++ {
		if value[i] < 0x20 || value[i] > 0x7E {
			return ""
		}
	}
	if receiptHeaderVersion(value) == "4" {
		return ""
	}
	return value
}

func receiptHeaderVersion(header string) string {
	tupleB64, _, ok := strings.Cut(header, ".")
	if !ok || tupleB64 == "" {
		return ""
	}
	raw, err := base64.StdEncoding.DecodeString(tupleB64)
	if err != nil {
		return ""
	}
	var payload struct {
		ReceiptVersion string `json:"receipt_version"`
	}
	if err := json.Unmarshal(raw, &payload); err != nil {
		return ""
	}
	return payload.ReceiptVersion
}

func stripInternalMacProviderHeaders(header http.Header) []string {
	var stripped []string
	for key := range header {
		if isInternalMacProviderHeader(key) {
			stripped = append(stripped, key)
			header.Del(key)
		}
	}
	sort.Strings(stripped)
	return stripped
}

// isProviderIdentityHeader reports a header that names or fingerprints the
// serving provider or its routing session. Buyers never receive provider
// identity (SPEC-006, SPEC-049 disclosure); the coordinator may emit these on
// the internal hop, the gateway never forwards them.
func isProviderIdentityHeader(key string) bool {
	lower := strings.ToLower(key)
	switch lower {
	case "x-macprovider-provider", "x-macprovider-route", "x-macprovider-session":
		return true
	}
	return strings.HasPrefix(lower, "x-provider-") || lower == "x-route-provider"
}

// scrubProviderIdentityWriter deletes provider-identifying headers at the
// buyer boundary immediately before the status line is written, so no
// handler path (success, stream, error, relay-blind, replay) can leak one.
type scrubProviderIdentityWriter struct {
	http.ResponseWriter
	wroteHeader bool
}

func (w *scrubProviderIdentityWriter) scrub() {
	if w.wroteHeader {
		return
	}
	w.wroteHeader = true
	w.deleteIdentity()
}

func (w *scrubProviderIdentityWriter) deleteIdentity() {
	h := w.Header()
	for key := range h {
		if isProviderIdentityHeader(key) {
			delete(h, key)
		}
	}
}

func (w *scrubProviderIdentityWriter) WriteHeader(status int) {
	if status >= 200 {
		w.scrub()
	} else {
		w.deleteIdentity()
	}
	w.ResponseWriter.WriteHeader(status)
}

func (w *scrubProviderIdentityWriter) Write(p []byte) (int, error) {
	w.scrub()
	return w.ResponseWriter.Write(p)
}

func (w *scrubProviderIdentityWriter) Flush() {
	w.scrub()
	if f, ok := w.ResponseWriter.(http.Flusher); ok {
		f.Flush()
	}
}

func (w *scrubProviderIdentityWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }

func isMacProviderHeader(key string) bool {
	return strings.HasPrefix(strings.ToLower(key), "x-macprovider-")
}

func isInternalMacProviderHeader(key string) bool {
	lower := strings.ToLower(key)
	// The posture timestamp is coordinator-to-gateway only. A buyer-supplied
	// copy is stripped at ingress and is never a source of usage metadata.
	return lower == "x-macprovider-internal-conv" || strings.HasPrefix(lower, "x-macprovider-internal-") || lower == "x-macprovider-privacy-posture-verified-at"
}

func setRateLimitHeaders(w http.ResponseWriter, limit, remaining, reset int64) {
	w.Header().Set("X-RateLimit-Limit", fmt.Sprintf("%d", limit))
	w.Header().Set("X-RateLimit-Remaining", fmt.Sprintf("%d", remaining))
	w.Header().Set("X-RateLimit-Reset", fmt.Sprintf("%d", reset))
}

// writeQuotaExhausted answers a spent daily token quota (SPEC-006 §7.7):
// 429 quota_exhausted, retryable false, with the X-RateLimit-* headers that
// name the reset (#2362). It sends no Retry-After: the reset is up to a day
// away and agent clients (Codex) sleep until a Retry-After deadline without a
// cap, so the header would hang them instead of stopping them.
// quotaRefusedErrorType is the OpenAI error type for a quota that refills only
// at X-RateLimit-Reset, so a retry cannot succeed now.
const quotaRefusedErrorType = "insufficient_quota"

func writeQuotaExhausted(w http.ResponseWriter, decision storage.QuotaDecision) {
	setRateLimitHeaders(w, decision.LimitTokens, decision.RemainingTokens, decision.ResetUnix)
	// Type insufficient_quota makes Codex (rust-v0.168.0 to v0.171.0) report its
	// quota error ("Quota exceeded. Check your plan and billing details.").
	// The previous type, rate_limit_exceeded, with no Retry-After ended the turn
	// as "exceeded retry limit, last status: 429 Too Many Requests". The code
	// stays quota_exhausted.
	writeError(w, http.StatusTooManyRequests, quotaRefusedErrorType, "quota_exhausted", "Quota exhausted")
}

// Issue #190: per-account concurrency rate-limit headers, distinct
// from the daily-token quota headers above. OpenAI-compatible
// clients honor the *-Requests variants for self-pacing the
// in-flight request count, whereas the unsuffixed variants (still
// emitted on the daily-quota path) describe the token budget.
//
// We emit these on EVERY admitted request so SDKs can pre-emptively
// throttle, and again on the 429 reject path with Remaining=0 and
// a Retry-After hint. retryAfterSeconds = 0 suppresses the
// Retry-After header (used on the admitted-path call).
func setConcurrencyRateLimitHeaders(w http.ResponseWriter, limit, remaining int, retryAfterSeconds int, now time.Time) {
	w.Header().Set("X-RateLimit-Limit-Requests", strconv.Itoa(limit))
	if remaining < 0 {
		remaining = 0
	}
	w.Header().Set("X-RateLimit-Remaining-Requests", strconv.Itoa(remaining))
	if retryAfterSeconds > 0 {
		// X-RateLimit-Reset-Requests communicates the wall-clock
		// instant (unix seconds) at which the buyer can retry; it
		// must be consistent with Retry-After. We anchor both to
		// the same `now` to remove TOCTOU drift between header
		// values within a single response.
		w.Header().Set("X-RateLimit-Reset-Requests", strconv.FormatInt(now.Unix()+int64(retryAfterSeconds), 10))
		w.Header().Set("Retry-After", strconv.Itoa(retryAfterSeconds))
	}
}

// Issue #190: Retry-After hint for concurrency 429. Conservative
// constant — 1 second — so OpenAI-compatible SDKs back off briefly
// without hammering, while still being short enough to recover
// quickly once an in-flight request completes. Bounded so future
// changes can not accidentally produce huge values.
const concurrencyRetryAfterSeconds = 1

func resetUnix(windowDate string) int64 {
	t, err := time.Parse("2006-01-02", windowDate)
	if err != nil {
		return 0
	}
	return t.Add(24 * time.Hour).Unix()
}

func mustID(prefix string) string {
	id, err := auth.RandomID(prefix)
	if err != nil {
		panic(err)
	}
	return id
}

func newUUID() string {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func isUUIDLike(v string) bool {
	if len(v) != 36 {
		return false
	}
	for i, ch := range v {
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if ch != '-' {
				return false
			}
			continue
		}
		if (ch < '0' || ch > '9') && (ch < 'a' || ch > 'f') && (ch < 'A' || ch > 'F') {
			return false
		}
	}
	if v[14] != '4' {
		return false
	}
	variant := v[19]
	return variant == '8' || variant == '9' || variant == 'a' || variant == 'b' || variant == 'A' || variant == 'B'
}
