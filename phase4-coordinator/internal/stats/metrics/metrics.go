// Package metrics declares the SPEC-017 §8 Prometheus
// metric surface plus SPEC-026 register counters. Wired by Step 4.C
// per BUILD §2:
//
//	stats_request_total{endpoint,status,tier}                — Counter
//	stats_partner_key_request_total{partner_key_id}           — Counter
//	stats_rollup_lag_seconds{component}                        — Gauge
//	stats_rollup_errors_total{component}                       — Counter
//	stats_rate_limit_exceeded_total{tier,endpoint}             — Counter
//	stats_idle_prewarm_event_total{event,reason}                — Counter
//	settlement_receipt_audit_outbox_pending_rows                — Gauge
//	settlement_receipt_audit_outbox_poisoned_rows               — Gauge
//	settlement_receipt_audit_outbox_poisoned_retained_rows      — Gauge
//	settlement_receipt_audit_outbox_oldest_pending_age_seconds  — Gauge
//	settlement_receipt_audit_outbox_stats_stale                 — Gauge
//	settlement_receipt_audit_outbox_stats_age_seconds           — Gauge
//	settlement_receipt_audit_outbox_drain_total{outcome}        — Counter
//	settlement_receipt_audit_outbox_rows_total{operation}       — Counter
//	relayblind_privacy_posture_rejections_total{reason}         — Counter
//	relayblind_privacy_release_identity_loaded{binary_version}  — Gauge
//
// Label hygiene (SECURITY M5 — Step 4.C SECURITY lane category A):
//
//   - `partner_key_id` is the INTEGER row id from `partner_keys.id`
//     ONLY. Never the prefix, label_text, raw token, or token_hash
//     bytes. Cardinality is bounded by the operator-issued key set
//     (typically tens, not thousands).
//
//   - `tier` is a closed set: "public" or "partner". The
//     locked Step 4.C contract per BUILD §2 pins this to two
//     values; there is no `auth_failure` tier. Auth-failure
//     limiter 429s are emitted as `tier="public"` (the request
//     never reached a partner-key match).
//
//   - `endpoint` is a closed set: "overview" / "leaderboard" /
//     "provider" / "health" / "routability" / "models" /
//     "providers" (mirrors the Step 3 mux verbs).
//
//   - `component` is a closed set from §9.5: "overview",
//     "timeseries_rpm", "timeseries_tpm", "leaderboard_24h",
//     "leaderboard_7d", "leaderboard_30d", "leaderboard_all",
//     "routability".
//
//   - `status` is the HTTP status code as a decimal string.
//
//   - `provider_register_rate_limit_hits_total{scope}` uses closed
//     scope values "ip" / "asn".
//
//   - `provider_register_source_total{track}` uses closed track values
//     "app" / "cli" / "portal".
//
//   - `provider_register_hardware_profile_errors_total` has no labels.
//
//   - `stats_idle_prewarm_event_total{event,reason}` uses the
//     idle-prewarm protocol allowlist. Non-skip events use
//     reason="none" so the label set stays closed and low-cardinality.
//
//   - `settlement_receipt_audit_outbox_drain_total{outcome}` uses closed
//     outcome values "success" / "error".
//
//   - `settlement_receipt_audit_outbox_rows_total{operation}` uses closed
//     operation values "drained" / "poisoned" / "pruned".
//
//   - `money_sqlite_write_duration_seconds{component,operation,outcome}` uses
//     closed component and operation sets. Route snapshot components include
//     "route_snapshot", "route_snapshot_journal", and
//     "route_snapshot_materializer"; route snapshot operations include
//     "route_snapshot_insert" and "route_snapshot_materialize".
//
//   - `relayblind_privacy_posture_rejections_total{reason}` uses the closed
//     SPEC-049 rejection reason set in relayblind; anything else is "other".
//
//   - `relayblind_privacy_route_rejections_total{phase,reason}` uses the
//     closed SPEC-049-R030 phase and reason sets in relayblind; a value
//     outside them is "other".
//
//   - `relayblind_privacy_code_bound_rejections_total{reason}` uses the
//     closed SPEC-049-R033 code-bound reason set in relayblind; anything
//     else is "other".
//
//   - `relayblind_privacy_code_bound_verified_total{statement}` uses the
//     accepted code-bound statement versions; anything else is "other".
//
//   - `relayblind_privacy_release_identity_loaded{binary_version}` carries
//     only X.Y.Z versions from signature-verified release metadata files,
//     bounded by the 256-file load limit.
//
// No label takes an operator- or attacker-controllable string directly.
// A `Reset` method exists for test isolation.
package metrics

import (
	"regexp"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/relayblind"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
)

// Metrics holds coordinator Prometheus collectors. New() takes a
// prometheus.Registerer so tests can use a fresh registry per case; production
// code passes prometheus.DefaultRegisterer (or a coordinator-owned named
// registry).
type Metrics struct {
	RequestTotal                                        *prometheus.CounterVec
	PartnerKeyRequestTotal                              *prometheus.CounterVec
	RollupLagSeconds                                    *prometheus.GaugeVec
	RollupErrorsTotal                                   *prometheus.CounterVec
	RollupPanicTotal                                    *prometheus.CounterVec
	RateLimitExceededTotal                              *prometheus.CounterVec
	RegisterRateLimitHits                               *prometheus.CounterVec
	RegisterSource                                      *prometheus.CounterVec
	RegisterHardwareErrors                              prometheus.Counter
	IdlePrewarmEventTotal                               *prometheus.CounterVec
	ModelHashMismatchTotal                              prometheus.Counter
	CredentialBootstrapTotal                            *prometheus.CounterVec
	ReferralEventTotal                                  *prometheus.CounterVec
	ProviderConnectionEventTotal                        *prometheus.CounterVec
	MoneySQLiteConnectionWait                           *prometheus.HistogramVec
	MoneySQLiteTransaction                              *prometheus.HistogramVec
	MoneySQLiteWrite                                    *prometheus.HistogramVec
	MoneySQLiteWALCheckpoint                            *prometheus.GaugeVec
	MoneySQLiteWALCheckpointTime                        *prometheus.HistogramVec
	SettlementReceiptAuditOutboxPendingRows             prometheus.Gauge
	SettlementReceiptAuditOutboxPoisonedRows            prometheus.Gauge
	SettlementReceiptAuditOutboxPoisonedRetainedRows    prometheus.Gauge
	SettlementReceiptAuditOutboxOldestPendingAgeSeconds prometheus.Gauge
	SettlementReceiptAuditOutboxStatsStale              prometheus.Gauge
	SettlementReceiptAuditOutboxStatsAgeSeconds         prometheus.Gauge
	SettlementReceiptAuditOutboxDrainTotal              *prometheus.CounterVec
	SettlementReceiptAuditOutboxRowsTotal               *prometheus.CounterVec
	SettlementAttemptOutputJournalPendingRows           prometheus.Gauge
	SettlementAttemptOutputJournalPoisonedRows          prometheus.Gauge
	SettlementAttemptOutputJournalRetainedPoisonedRows  prometheus.Gauge
	SettlementAttemptOutputJournalOldestPendingAge      prometheus.Gauge
	SettlementAttemptOutputJournalRunsTotal             *prometheus.CounterVec
	SettlementAttemptOutputJournalRowsTotal             *prometheus.CounterVec
	// CapacityOverClaimTotal is the issue-#764 over-claim tripwire. It is
	// PERMANENT by construction: a prometheus counter never decreases and is
	// never reset for the process lifetime, and the coordinator increments it
	// on every offending frame rather than once per provider.
	CapacityOverClaimTotal *prometheus.CounterVec
	// PrivacyPostureRejectionsTotal counts SPEC-049 privacy advertisement
	// and posture rejections; reason="posture_unapproved_code_identity" is a
	// release whose code identity Pearl does not approve.
	PrivacyPostureRejectionsTotal *prometheus.CounterVec
	// PrivacyRouteRejectionsTotal counts SPEC-049-R030 privacy-class
	// requests refused at reservation, consume, or dispatch, by reason.
	PrivacyRouteRejectionsTotal *prometheus.CounterVec
	// PrivacyCodeBoundRejectionsTotal counts refused SPEC-049-R033 code-bound
	// evidence, by reason.
	PrivacyCodeBoundRejectionsTotal *prometheus.CounterVec
	// PrivacyCodeBoundVerifiedTotal counts verified SPEC-049-R033 statements by
	// statement version.
	PrivacyCodeBoundVerifiedTotal *prometheus.CounterVec
	// RouteSelectionsTotal counts SPEC-002-R007 plaintext selections by
	// request phase and selection basis.
	RouteSelectionsTotal *prometheus.CounterVec
	// PrivacyReleaseIdentityLoaded is 1 per binary version approved from
	// signed release metadata (SPEC-049-R027) in the last load.
	PrivacyReleaseIdentityLoaded *prometheus.GaugeVec

	// computeIntegrity holds the SPEC-036 FR-25 scoring metrics.
	computeIntegrity *computeIntegrityMetrics
}

// New registers all five metrics against reg and returns the
// Metrics handle. promauto.With(reg) panics on double-register;
// production callers MUST construct this once at coordinator
// boot (BUILD §C.3 fail-closed contract — duplicate registration
// of the same metric name is a deploy-time bug, not a runtime
// branch).
func New(reg prometheus.Registerer) *Metrics {
	f := promauto.With(reg)
	m := &Metrics{
		RequestTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "stats_request_total",
				Help: "Count of /v1/stats/* requests served by the in-process handler stack, labeled by endpoint, status code, and tier.",
			},
			[]string{"endpoint", "status", "tier"},
		),
		PartnerKeyRequestTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "stats_partner_key_request_total",
				Help: "Count of partner-projection requests served, labeled by the integer partner_keys.id only.",
			},
			[]string{"partner_key_id"},
		),
		RollupLagSeconds: f.NewGaugeVec(
			prometheus.GaugeOpts{
				Name: "stats_rollup_lag_seconds",
				Help: "Per-component rollup lag in seconds (now - stats_components_health.generated_at).",
			},
			[]string{"component"},
		),
		RollupErrorsTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "stats_rollup_errors_total",
				Help: "Count of rollup-tick errors per component (panics + returned errors).",
			},
			[]string{"component"},
		),
		RollupPanicTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "stats_rollup_panic_total",
				Help: "Count of recovered rollup panics per component.",
			},
			[]string{"component"},
		),
		RateLimitExceededTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "stats_rate_limit_exceeded_total",
				Help: "Count of requests rejected by the in-process rate limiter, labeled by tier (public/partner) and endpoint.",
			},
			[]string{"tier", "endpoint"},
		),
		RegisterRateLimitHits: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "provider_register_rate_limit_hits_total",
				Help: "Count of SPEC-026 /v1/providers/register requests rejected by register rate limit scope.",
			},
			[]string{"scope"},
		),
		RegisterSource: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "provider_register_source_total",
				Help: "Count of provider register attempts by onboarding track.",
			},
			[]string{"track"},
		),
		RegisterHardwareErrors: f.NewCounter(
			prometheus.CounterOpts{
				Name: "provider_register_hardware_profile_errors_total",
				Help: "Count of accepted provider register requests whose best-effort hardware profile persistence failed.",
			},
		),
		IdlePrewarmEventTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "stats_idle_prewarm_event_total",
				Help: "Count of accepted provider idle-prewarm telemetry events by protocol event and closed-set reason.",
			},
			[]string{"event", "reason"},
		),
		ModelHashMismatchTotal: f.NewCounter(
			prometheus.CounterOpts{
				Name: "model_hash_mismatch_total",
				Help: "Count of provider hash status transitions to hash_mismatch (Proof of Weights W1 observability).",
			},
		),
		CapacityOverClaimTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "provider_capacity_over_claim_total",
				Help: "Permanent count of provider-reported capacity claims above pool.max_concurrency_ceiling, by ingest phase.",
			},
			[]string{"phase"},
		),
		PrivacyPostureRejectionsTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "relayblind_privacy_posture_rejections_total",
				Help: "Count of privacy-class key advertisement and posture rejections, by SPEC-049 reason.",
			},
			[]string{"reason"},
		),
		RouteSelectionsTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "coordinator_route_selections_total",
				Help: "Count of plaintext provider selections, by SPEC-002-R006 request phase and selection basis.",
			},
			[]string{"phase", "basis"},
		),
		PrivacyRouteRejectionsTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "relayblind_privacy_route_rejections_total",
				Help: "Count of privacy-class requests refused at reservation, consume, or dispatch, by SPEC-049-R030 phase and reason.",
			},
			[]string{"phase", "reason"},
		),
		PrivacyCodeBoundRejectionsTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "relayblind_privacy_code_bound_rejections_total",
				Help: "Count of privacy postures verified without the code-bound label although they carried code-bound evidence, by SPEC-049-R033 reason.",
			},
			[]string{"reason"},
		),
		PrivacyCodeBoundVerifiedTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "relayblind_privacy_code_bound_verified_total",
				Help: "Count of verified SPEC-049-R033 code-bound statements, by statement version.",
			},
			[]string{"statement"},
		),
		PrivacyReleaseIdentityLoaded: f.NewGaugeVec(
			prometheus.GaugeOpts{
				Name: "relayblind_privacy_release_identity_loaded",
				Help: "1 for each provider binary version approved from signed release metadata in the last load.",
			},
			[]string{"binary_version"},
		),
		CredentialBootstrapTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "credential_bootstrap_total",
				Help: "Count of v2 receipt-key credential bootstrap outcomes using a closed-set outcome label.",
			},
			[]string{"outcome"},
		),
		ReferralEventTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "referral_event_total",
				Help: "Count of public referral validation outcomes using closed-set event and outcome labels.",
			},
			[]string{"event", "outcome"},
		),
		ProviderConnectionEventTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "provider_connection_event_total",
				Help: "Count of durable provider connection lifecycle events by closed-set kind, outcome, and failure_reason.",
			},
			[]string{"kind", "outcome", "failure_reason"},
		),
		MoneySQLiteConnectionWait: f.NewHistogramVec(
			prometheus.HistogramOpts{
				Name:    "money_sqlite_connection_wait_seconds",
				Help:    "sql.DB connection wait time for coordinator money-path SQLite operations.",
				Buckets: prometheus.ExponentialBuckets(0.0005, 2, 16),
			},
			[]string{"component", "outcome"},
		),
		MoneySQLiteTransaction: f.NewHistogramVec(
			prometheus.HistogramOpts{
				Name:    "money_sqlite_transaction_duration_seconds",
				Help:    "BEGIN IMMEDIATE to COMMIT/ROLLBACK duration for coordinator money-path SQLite transactions.",
				Buckets: prometheus.ExponentialBuckets(0.001, 2, 16),
			},
			[]string{"component", "outcome"},
		),
		MoneySQLiteWrite: f.NewHistogramVec(
			prometheus.HistogramOpts{
				Name:    "money_sqlite_write_duration_seconds",
				Help:    "Duration of single-statement coordinator money-path SQLite writes that do not use the shared transaction helper.",
				Buckets: prometheus.ExponentialBuckets(0.001, 2, 16),
			},
			[]string{"component", "operation", "outcome"},
		),
		MoneySQLiteWALCheckpoint: f.NewGaugeVec(
			prometheus.GaugeOpts{
				Name: "money_sqlite_wal_checkpoint_pages",
				Help: "Latest off-hot-path SQLite WAL checkpoint page counts by component, page class, and outcome.",
			},
			[]string{"component", "page_class", "outcome"},
		),
		MoneySQLiteWALCheckpointTime: f.NewHistogramVec(
			prometheus.HistogramOpts{
				Name:    "money_sqlite_wal_checkpoint_duration_seconds",
				Help:    "Duration of off-hot-path coordinator money SQLite WAL checkpoints.",
				Buckets: prometheus.ExponentialBuckets(0.001, 2, 16),
			},
			[]string{"component", "outcome"},
		),
		SettlementReceiptAuditOutboxPendingRows: f.NewGauge(
			prometheus.GaugeOpts{
				Name: "settlement_receipt_audit_outbox_pending_rows",
				Help: "Latest count of undrained settlement receipt audit outbox rows.",
			},
		),
		SettlementReceiptAuditOutboxPoisonedRows: f.NewGauge(
			prometheus.GaugeOpts{
				Name: "settlement_receipt_audit_outbox_poisoned_rows",
				Help: "Latest count of unacknowledged settlement receipt audit outbox rows dead-lettered for operator reconciliation.",
			},
		),
		SettlementReceiptAuditOutboxPoisonedRetainedRows: f.NewGauge(
			prometheus.GaugeOpts{
				Name: "settlement_receipt_audit_outbox_poisoned_retained_rows",
				Help: "Latest count of all retained settlement receipt audit outbox rows dead-lettered for operator reconciliation, including acknowledged rows.",
			},
		),
		SettlementReceiptAuditOutboxOldestPendingAgeSeconds: f.NewGauge(
			prometheus.GaugeOpts{
				Name: "settlement_receipt_audit_outbox_oldest_pending_age_seconds",
				Help: "Age in seconds of the oldest undrained settlement receipt audit outbox row, or zero when none are pending.",
			},
		),
		SettlementReceiptAuditOutboxStatsStale: f.NewGauge(
			prometheus.GaugeOpts{
				Name: "settlement_receipt_audit_outbox_stats_stale",
				Help: "Whether the exported settlement receipt audit outbox gauges are stale because the latest exact stats query failed (1 stale, 0 fresh).",
			},
		),
		SettlementReceiptAuditOutboxStatsAgeSeconds: f.NewGauge(
			prometheus.GaugeOpts{
				Name: "settlement_receipt_audit_outbox_stats_age_seconds",
				Help: "Age in seconds of the last successful exact settlement receipt audit outbox stats observation.",
			},
		),
		SettlementReceiptAuditOutboxDrainTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "settlement_receipt_audit_outbox_drain_total",
				Help: "Count of settlement receipt audit outbox drain attempts by closed-set outcome.",
			},
			[]string{"outcome"},
		),
		SettlementReceiptAuditOutboxRowsTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "settlement_receipt_audit_outbox_rows_total",
				Help: "Count of settlement receipt audit outbox rows processed by closed-set operation.",
			},
			[]string{"operation"},
		),
		SettlementAttemptOutputJournalPendingRows: f.NewGauge(
			prometheus.GaugeOpts{
				Name: "settlement_attempt_output_journal_pending_rows",
				Help: "Latest count of durable attempt-output journal rows awaiting projection.",
			},
		),
		SettlementAttemptOutputJournalPoisonedRows: f.NewGauge(
			prometheus.GaugeOpts{
				Name: "settlement_attempt_output_journal_poisoned_rows",
				Help: "Latest count of retained attempt-output journal rows with immutable projection conflicts.",
			},
		),
		SettlementAttemptOutputJournalRetainedPoisonedRows: f.NewGauge(
			prometheus.GaugeOpts{
				Name: "settlement_attempt_output_journal_retained_poisoned_rows",
				Help: "Latest count of all retained attempt-output journal poison rows, including acknowledged rows.",
			},
		),
		SettlementAttemptOutputJournalOldestPendingAge: f.NewGauge(
			prometheus.GaugeOpts{
				Name: "settlement_attempt_output_journal_oldest_pending_age_seconds",
				Help: "Age in seconds of the oldest attempt-output journal row awaiting projection.",
			},
		),
		SettlementAttemptOutputJournalRunsTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "settlement_attempt_output_journal_materialize_total",
				Help: "Count of bounded attempt-output journal materializer runs by closed-set outcome.",
			},
			[]string{"outcome"},
		),
		SettlementAttemptOutputJournalRowsTotal: f.NewCounterVec(
			prometheus.CounterOpts{
				Name: "settlement_attempt_output_journal_rows_total",
				Help: "Count of attempt-output journal rows processed by closed-set operation.",
			},
			[]string{"operation"},
		),
	}
	m.computeIntegrity = newComputeIntegrityMetrics(f)
	return m
}

func (m *Metrics) IncRegisterRateLimitHit(scope string) {
	if m == nil || m.RegisterRateLimitHits == nil {
		return
	}
	switch scope {
	case "ip", "asn":
	default:
		return
	}
	m.RegisterRateLimitHits.WithLabelValues(scope).Inc()
}

func (m *Metrics) IncRegisterSource(track string) {
	if m == nil || m.RegisterSource == nil {
		return
	}
	switch track {
	case "app", "cli", "portal":
	default:
		return
	}
	m.RegisterSource.WithLabelValues(track).Inc()
}

func (m *Metrics) IncRegisterHardwareProfileError() {
	if m == nil || m.RegisterHardwareErrors == nil {
		return
	}
	m.RegisterHardwareErrors.Inc()
}

func (m *Metrics) IncIdlePrewarmEvent(event, reason string) {
	if m == nil || m.IdlePrewarmEventTotal == nil {
		return
	}
	switch event {
	case "idle_prewarm_fired",
		"idle_prewarm_completed",
		"idle_prewarm_cancelled_by_real_request",
		"idle_prewarm_failed":
		if reason != "" {
			return
		}
		reason = "none"
	case "idle_prewarm_skipped":
		switch reason {
		case "disabled", "busy", "not_idle_yet", "thermal_pressure", "on_battery", "model_not_loaded":
		default:
			return
		}
	default:
		return
	}
	m.IdlePrewarmEventTotal.WithLabelValues(event, reason).Inc()
}

func (m *Metrics) IncModelHashMismatch() {
	if m == nil || m.ModelHashMismatchTotal == nil {
		return
	}
	m.ModelHashMismatchTotal.Inc()
}

// IncCapacityOverClaim records one provider capacity claim above the operator
// ceiling. phase is a closed set ("hello" | "heartbeat"); no
// provider-controlled string is ever used as a label.
func (m *Metrics) IncCapacityOverClaim(phase string) {
	if m == nil || m.CapacityOverClaimTotal == nil {
		return
	}
	m.CapacityOverClaimTotal.WithLabelValues(phase).Inc()
}

// IncPrivacyPostureRejection records one SPEC-049 rejection. Unknown
// reasons are folded into "other" so the label set stays closed.
func (m *Metrics) IncPrivacyPostureRejection(reason string) {
	if m == nil || m.PrivacyPostureRejectionsTotal == nil {
		return
	}
	switch reason {
	case "posture_unapproved_code_identity", "posture_denied_code_identity", "posture_attestation_cdhash_mismatch",
		"posture_closed", "posture_nonce_mismatch", "posture_pin_missing", "posture_signature_failure",
		"posture_session_binding", "posture_required_value", "posture_sequence_regression", "posture_cdhash_changed",
		"posture_se_key_mismatch", "posture_clock_skew", "posture_key_backend", "posture_timeout", "posture_keys_stale",
		"privacy_class_disabled", "privacy_enrollment_key_changed", "privacy_enrollment_claim_changed",
		"privacy_enrollment_key_in_use", "privacy_key_rotation_invalid", "privacy_key_rotation_pending",
		"privacy_key_rotation_rejected":
	default:
		reason = "other"
	}
	m.PrivacyPostureRejectionsTotal.WithLabelValues(reason).Inc()
}

// IncPrivacyRouteRejection records one SPEC-049-R030 request-level privacy
// rejection. Values outside the closed sets are folded into "other".
func (m *Metrics) IncPrivacyRouteRejection(phase, reason string) {
	if m == nil || m.PrivacyRouteRejectionsTotal == nil {
		return
	}
	if !relayblind.PrivacyRejectPhaseKnown(phase) {
		phase = "other"
	}
	m.PrivacyRouteRejectionsTotal.WithLabelValues(phase, relayblind.NormalizePrivacyRejectReason(reason)).Inc()
}

// IncPrivacyCodeBoundRejection records one refused SPEC-049-R033 statement. A reason outside the closed set is "other".
func (m *Metrics) IncPrivacyCodeBoundRejection(reason string) {
	if m == nil || m.PrivacyCodeBoundRejectionsTotal == nil {
		return
	}
	known := false
	for _, candidate := range relayblind.CodeBoundRejectReasons() {
		if reason == candidate {
			known = true
			break
		}
	}
	if !known {
		reason = "other"
	}
	m.PrivacyCodeBoundRejectionsTotal.WithLabelValues(reason).Inc()
}

// IncPrivacyCodeBoundVerified records one verified code-bound statement.
func (m *Metrics) IncPrivacyCodeBoundVerified(statementVersion string) {
	if m == nil || m.PrivacyCodeBoundVerifiedTotal == nil {
		return
	}
	switch statementVersion {
	case relayblind.PrivacyCodeBoundVersion, relayblind.PrivacyCodeBoundVersionV2:
	default:
		statementVersion = "other"
	}
	m.PrivacyCodeBoundVerifiedTotal.WithLabelValues(statementVersion).Inc()
}

// IncRouteSelection records one SPEC-002-R007 selection. Values outside the
// closed sets are folded into "other".
func (m *Metrics) IncRouteSelection(phase, basis string) {
	if m == nil || m.RouteSelectionsTotal == nil {
		return
	}
	switch phase {
	case "interactive", "long_input", "throughput":
	default:
		phase = "other"
	}
	switch basis {
	case "measured", "explore", "fallback", "pinned":
	default:
		basis = "other"
	}
	m.RouteSelectionsTotal.WithLabelValues(phase, basis).Inc()
}

// SetPrivacyReleaseIdentityVersions replaces the loaded release-identity
// version set. Only X.Y.Z values are exported.
func (m *Metrics) SetPrivacyReleaseIdentityVersions(versions []string) {
	if m == nil || m.PrivacyReleaseIdentityLoaded == nil {
		return
	}
	m.PrivacyReleaseIdentityLoaded.Reset()
	for _, version := range versions {
		if releaseVersionLabel.MatchString(version) {
			m.PrivacyReleaseIdentityLoaded.WithLabelValues(version).Set(1)
		}
	}
}

var releaseVersionLabel = regexp.MustCompile(`^[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}$`)

func (m *Metrics) IncCredentialBootstrap(outcome string) {
	if m == nil || m.CredentialBootstrapTotal == nil {
		return
	}
	switch outcome {
	case "minted", "recovered", "rejected_v1", "rejected_identity", "rejected_used",
		"rejected_expired", "rejected_rate", "rejected_outstanding", "store_error":
	default:
		return
	}
	m.CredentialBootstrapTotal.WithLabelValues(outcome).Inc()
}

func (m *Metrics) IncReferralEvent(event, outcome string) {
	if m == nil || m.ReferralEventTotal == nil || event != "validate" {
		return
	}
	switch outcome {
	case "disabled", "busy", "rate_limited", "unavailable", "bad_request",
		"missing", "expired", "revoked", "exhausted", "conflict", "invalid", "valid":
	default:
		return
	}
	m.ReferralEventTotal.WithLabelValues(event, outcome).Inc()
}

func (m *Metrics) IncProviderConnectionEvent(kind, outcome, failureReason string) {
	if m == nil || m.ProviderConnectionEventTotal == nil {
		return
	}
	switch kind {
	case "upgrade_failed", "auth_rejected", "auth_accepted", "disconnect", "warmup_failed", "heartbeat_stale":
	default:
		return
	}
	switch outcome {
	case "success", "failure":
	default:
		return
	}
	switch failureReason {
	case "", "none":
		failureReason = "none"
	case "invalid_token", "invalid_auth_request", "no_common_aead_suite", "tier2_attestation_failed",
		"version_unsupported", "warmup_failed", "heartbeat_stale", "provider_websocket_disconnected",
		"upgrade_failed", "unrecognized_auth_message", "pool_full", "other":
	default:
		failureReason = "other"
	}
	m.ProviderConnectionEventTotal.WithLabelValues(kind, outcome, failureReason).Inc()
}

func (m *Metrics) ObserveSQLiteConnectionWait(component, outcome string, duration time.Duration) {
	if m == nil || m.MoneySQLiteConnectionWait == nil || !allowMoneySQLiteComponent(component) || !allowMoneySQLiteOutcome(outcome) {
		return
	}
	m.MoneySQLiteConnectionWait.WithLabelValues(component, outcome).Observe(duration.Seconds())
}

func (m *Metrics) ObserveSQLiteTransactionDuration(component, outcome string, duration time.Duration) {
	if m == nil || m.MoneySQLiteTransaction == nil || !allowMoneySQLiteComponent(component) || !allowMoneySQLiteOutcome(outcome) {
		return
	}
	m.MoneySQLiteTransaction.WithLabelValues(component, outcome).Observe(duration.Seconds())
}

func (m *Metrics) ObserveSQLiteWriteDuration(component, operation, outcome string, duration time.Duration) {
	if m == nil || m.MoneySQLiteWrite == nil || !allowMoneySQLiteComponent(component) || !allowMoneySQLiteOperation(operation) || !allowMoneySQLiteOutcome(outcome) {
		return
	}
	m.MoneySQLiteWrite.WithLabelValues(component, operation, outcome).Observe(duration.Seconds())
}

func (m *Metrics) ObserveSQLiteWALCheckpoint(component, pageClass, outcome string, pages int64) {
	if m == nil || m.MoneySQLiteWALCheckpoint == nil || !allowMoneySQLiteComponent(component) || !allowMoneySQLitePageClass(pageClass) || !allowMoneySQLiteOutcome(outcome) {
		return
	}
	m.MoneySQLiteWALCheckpoint.WithLabelValues(component, pageClass, outcome).Set(float64(pages))
}

func (m *Metrics) ObserveSQLiteWALCheckpointDuration(component, outcome string, duration time.Duration) {
	if m == nil || m.MoneySQLiteWALCheckpointTime == nil || !allowMoneySQLiteComponent(component) || !allowMoneySQLiteOutcome(outcome) {
		return
	}
	m.MoneySQLiteWALCheckpointTime.WithLabelValues(component, outcome).Observe(duration.Seconds())
}

func (m *Metrics) SetSettlementReceiptAuditOutboxPendingRows(rows int64) {
	if m == nil || m.SettlementReceiptAuditOutboxPendingRows == nil {
		return
	}
	if rows < 0 {
		rows = 0
	}
	m.SettlementReceiptAuditOutboxPendingRows.Set(float64(rows))
}

func (m *Metrics) SetSettlementReceiptAuditOutboxPoisonedRows(rows int64) {
	if m == nil || m.SettlementReceiptAuditOutboxPoisonedRows == nil {
		return
	}
	if rows < 0 {
		rows = 0
	}
	m.SettlementReceiptAuditOutboxPoisonedRows.Set(float64(rows))
}

func (m *Metrics) SetSettlementReceiptAuditOutboxPoisonedRetainedRows(rows int64) {
	if m == nil || m.SettlementReceiptAuditOutboxPoisonedRetainedRows == nil {
		return
	}
	if rows < 0 {
		rows = 0
	}
	m.SettlementReceiptAuditOutboxPoisonedRetainedRows.Set(float64(rows))
}

func (m *Metrics) SetSettlementReceiptAuditOutboxOldestPendingAge(age time.Duration) {
	if m == nil || m.SettlementReceiptAuditOutboxOldestPendingAgeSeconds == nil {
		return
	}
	if age < 0 {
		age = 0
	}
	m.SettlementReceiptAuditOutboxOldestPendingAgeSeconds.Set(age.Seconds())
}

func (m *Metrics) ObserveSettlementReceiptAuditOutbox(pendingRows, poisonedRows, retainedPoisonedRows int64, oldestPendingAge time.Duration) {
	m.SetSettlementReceiptAuditOutboxPendingRows(pendingRows)
	m.SetSettlementReceiptAuditOutboxPoisonedRows(poisonedRows)
	m.SetSettlementReceiptAuditOutboxPoisonedRetainedRows(retainedPoisonedRows)
	m.SetSettlementReceiptAuditOutboxOldestPendingAge(oldestPendingAge)
}

func (m *Metrics) ObserveSettlementReceiptAuditOutboxStatsHealth(stale bool, age time.Duration) {
	if m == nil || m.SettlementReceiptAuditOutboxStatsStale == nil || m.SettlementReceiptAuditOutboxStatsAgeSeconds == nil {
		return
	}
	if age < 0 {
		age = 0
	}
	if stale {
		m.SettlementReceiptAuditOutboxStatsStale.Set(1)
	} else {
		m.SettlementReceiptAuditOutboxStatsStale.Set(0)
	}
	m.SettlementReceiptAuditOutboxStatsAgeSeconds.Set(age.Seconds())
}

func (m *Metrics) IncSettlementReceiptAuditOutboxDrain(outcome string) {
	if m == nil || m.SettlementReceiptAuditOutboxDrainTotal == nil || !allowSettlementReceiptAuditOutboxDrainOutcome(outcome) {
		return
	}
	m.SettlementReceiptAuditOutboxDrainTotal.WithLabelValues(outcome).Inc()
}

func (m *Metrics) AddSettlementReceiptAuditOutboxRows(operation string, rows int64) {
	if m == nil || m.SettlementReceiptAuditOutboxRowsTotal == nil || !allowSettlementReceiptAuditOutboxRowsOperation(operation) || rows <= 0 {
		return
	}
	m.SettlementReceiptAuditOutboxRowsTotal.WithLabelValues(operation).Add(float64(rows))
}

func (m *Metrics) ObserveSettlementAttemptOutputJournal(pendingRows, poisonedRows, retainedPoisonedRows int64, oldestPendingAge time.Duration) {
	if m == nil || m.SettlementAttemptOutputJournalPendingRows == nil ||
		m.SettlementAttemptOutputJournalPoisonedRows == nil ||
		m.SettlementAttemptOutputJournalRetainedPoisonedRows == nil ||
		m.SettlementAttemptOutputJournalOldestPendingAge == nil {
		return
	}
	if pendingRows < 0 {
		pendingRows = 0
	}
	if poisonedRows < 0 {
		poisonedRows = 0
	}
	if retainedPoisonedRows < 0 {
		retainedPoisonedRows = 0
	}
	if oldestPendingAge < 0 {
		oldestPendingAge = 0
	}
	m.SettlementAttemptOutputJournalPendingRows.Set(float64(pendingRows))
	m.SettlementAttemptOutputJournalPoisonedRows.Set(float64(poisonedRows))
	m.SettlementAttemptOutputJournalRetainedPoisonedRows.Set(float64(retainedPoisonedRows))
	m.SettlementAttemptOutputJournalOldestPendingAge.Set(oldestPendingAge.Seconds())
}

func (m *Metrics) IncSettlementAttemptOutputJournalMaterialize(outcome string) {
	if m == nil || m.SettlementAttemptOutputJournalRunsTotal == nil || !allowSettlementAttemptOutputJournalOutcome(outcome) {
		return
	}
	m.SettlementAttemptOutputJournalRunsTotal.WithLabelValues(outcome).Inc()
}

func (m *Metrics) AddSettlementAttemptOutputJournalRows(operation string, rows int64) {
	if m == nil || m.SettlementAttemptOutputJournalRowsTotal == nil || !allowSettlementAttemptOutputJournalOperation(operation) || rows <= 0 {
		return
	}
	m.SettlementAttemptOutputJournalRowsTotal.WithLabelValues(operation).Add(float64(rows))
}

func allowMoneySQLiteComponent(component string) bool {
	switch component {
	case "billing_hot_path", "request_log_identity", "billing_reload_config", "route_snapshot", "wal_checkpoint",
		"route_snapshot_journal", "route_snapshot_materializer", "ledger_recovery", "settlement_attempt_output",
		"settlement_attempt_output_journal_materialize", "settlement_pool_labels", "settlement_receipt":
		return true
	default:
		return false
	}
}

func allowMoneySQLiteOperation(operation string) bool {
	switch operation {
	case "route_snapshot_insert", "route_snapshot_materialize":
		return true
	default:
		return false
	}
}

func allowMoneySQLiteOutcome(outcome string) bool {
	switch outcome {
	case "success", "error":
		return true
	default:
		return false
	}
}

func allowMoneySQLitePageClass(pageClass string) bool {
	switch pageClass {
	case "busy", "log", "checkpointed":
		return true
	default:
		return false
	}
}

func allowSettlementReceiptAuditOutboxDrainOutcome(outcome string) bool {
	switch outcome {
	case "success", "error":
		return true
	default:
		return false
	}
}

func allowSettlementReceiptAuditOutboxRowsOperation(operation string) bool {
	switch operation {
	case "drained", "poisoned", "pruned":
		return true
	default:
		return false
	}
}

func allowSettlementAttemptOutputJournalOutcome(outcome string) bool {
	switch outcome {
	case "success", "error":
		return true
	default:
		return false
	}
}

func allowSettlementAttemptOutputJournalOperation(operation string) bool {
	switch operation {
	case "materialized", "poisoned", "pruned":
		return true
	default:
		return false
	}
}
