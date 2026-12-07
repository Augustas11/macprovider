package config

import (
	"os"
	"reflect"
	"strings"
	"testing"
	"time"

	"gopkg.in/yaml.v3"
)

func TestQuotaReaperDefaults(t *testing.T) {
	cfg := Default()
	if cfg.Quotas.ReaperIntervalHours != 1 {
		t.Fatalf("ReaperIntervalHours=%d want 1", cfg.Quotas.ReaperIntervalHours)
	}
	if cfg.Quotas.ReservationMaxAgeHours != 24 {
		t.Fatalf("ReservationMaxAgeHours=%d want 24", cfg.Quotas.ReservationMaxAgeHours)
	}
}

func TestRequestTokenLimitDefaults(t *testing.T) {
	cfg := Default()
	if cfg.Limits.MaxTokensPerRequest != 32768 {
		t.Fatalf("MaxTokensPerRequest=%d want 32768", cfg.Limits.MaxTokensPerRequest)
	}
	if cfg.Limits.DemoMaxTokensPerRequest != 512 {
		t.Fatalf("DemoMaxTokensPerRequest=%d want 512", cfg.Limits.DemoMaxTokensPerRequest)
	}
}

func TestAccountAdmissionDefaults(t *testing.T) {
	cfg := Default()
	if cfg.Quotas.AccountConcurrency != 4 {
		t.Fatalf("AccountConcurrency=%d want 4", cfg.Quotas.AccountConcurrency)
	}
	if cfg.Quotas.WholesaleAccountConcurrency != 0 {
		t.Fatalf("WholesaleAccountConcurrency=%d want 0", cfg.Quotas.WholesaleAccountConcurrency)
	}
	if cfg.Quotas.AccountRequestRatePerSecond != 30 {
		t.Fatalf("AccountRequestRatePerSecond=%d want 30", cfg.Quotas.AccountRequestRatePerSecond)
	}
}

func TestWholesaleAccountConcurrencyValidation(t *testing.T) {
	cfg := validTestConfig()
	cfg.Quotas.WholesaleAccountConcurrency = -1
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "quotas.wholesale_account_concurrency must be >= 0") {
		t.Fatalf("Validate() err=%v, want wholesale concurrency rejection", err)
	}
}

func TestRetry503DefaultsKeepNoProviderRetryOff(t *testing.T) {
	cfg := Default()
	if !cfg.Retry503.Enabled {
		t.Fatal("Retry503.Enabled=false want true so transient provider 502 retries stay supported")
	}
	if cfg.Retry503.RetryNoProviderAvailable {
		t.Fatal("Retry503.RetryNoProviderAvailable=true want false to avoid retry storms against empty capacity")
	}
}

func TestWalletSessionsDefaultOffDoesNotRequireSecrets(t *testing.T) {
	cfg := validTestConfig()
	cfg.Auth.WalletSessions = WalletSessionsConfig{}
	if err := cfg.Validate(); err != nil {
		t.Fatalf("Validate() rejected default-off wallet sessions without wallet secrets: %v", err)
	}
}

func TestPrivacyClassDefaultOn(t *testing.T) {
	cfg := Default()
	if !cfg.Features.PrivacyClass.Enabled || !cfg.Features.RelayBlindRequests.Enabled {
		t.Fatal("privacy class and relay-blind must default on (SPEC-049-R001 v0.9.0)")
	}
	cfg = validTestConfig()
	if !cfg.Features.PrivacyClass.Enabled {
		t.Fatal("valid test config should inherit default-on privacy class")
	}
	if err := cfg.Validate(); err != nil {
		t.Fatalf("Validate() rejected default-on privacy class: %v", err)
	}
}

func TestPrivacyClassEnabledRequiresRelayBlind(t *testing.T) {
	cfg := validTestConfig()
	cfg.Features.PrivacyClass.Enabled = true
	cfg.Features.RelayBlindRequests.Enabled = false
	err := cfg.Validate()
	if err == nil || !strings.Contains(err.Error(), "features.privacy_class.enabled requires features.relay_blind_requests.enabled") {
		t.Fatalf("Validate() error=%v", err)
	}
	cfg.Features.RelayBlindRequests.Enabled = true
	if err := cfg.Validate(); err != nil {
		t.Fatalf("privacy class with relay-blind enabled: %v", err)
	}
}

func TestRelayBlindRequestsDisabledDoesNotRequireBounds(t *testing.T) {
	cfg := validTestConfig()
	cfg.Features.PrivacyClass.Enabled = false
	cfg.Features.RelayBlindRequests = RelayBlindRequestsConfig{
		Enabled:    false,
		Algorithms: []string{"future-disabled-algorithm"},
	}
	if err := cfg.Validate(); err != nil {
		t.Fatalf("Validate() rejected disabled relay-blind requests without bounds or known algorithms: %v", err)
	}
}

func TestRelayBlindRequestsValidation(t *testing.T) {
	for name, tc := range map[string]struct {
		mutate func(*Config)
		want   string
	}{
		"unsupported algorithm when enabled": {
			mutate: func(cfg *Config) {
				cfg.Features.RelayBlindRequests.Enabled = true
				cfg.Features.RelayBlindRequests.Algorithms = []string{"unknown"}
			},
			want: "relay_blind_requests.algorithms",
		},
		"empty algorithms when enabled": {
			mutate: func(cfg *Config) {
				cfg.Features.RelayBlindRequests.Enabled = true
				cfg.Features.RelayBlindRequests.Algorithms = nil
			},
			want: "relay_blind_requests.algorithms",
		},
		"zero replay retention": {
			mutate: func(cfg *Config) {
				cfg.Features.RelayBlindRequests.Enabled = true
				cfg.Features.RelayBlindRequests.ReplayRetentionSeconds = 0
			},
			want: "relay_blind_requests.replay_retention_seconds",
		},
		"skew not below replay retention": {
			mutate: func(cfg *Config) {
				cfg.Features.RelayBlindRequests.Enabled = true
				cfg.Features.RelayBlindRequests.TimestampMaxSkewSeconds = cfg.Features.RelayBlindRequests.ReplayRetentionSeconds
			},
			want: "timestamp skew",
		},
		"ttl above replay retention": {
			mutate: func(cfg *Config) {
				cfg.Features.RelayBlindRequests.Enabled = true
				cfg.Features.RelayBlindRequests.RouteReservationTTLSeconds = cfg.Features.RelayBlindRequests.ReplayRetentionSeconds + 1
			},
			want: "route_reservation_ttl_seconds",
		},
		"encrypted request cap above body cap": {
			mutate: func(cfg *Config) {
				cfg.Features.RelayBlindRequests.Enabled = true
				cfg.Features.RelayBlindRequests.MaxEncryptedRequestBytes = cfg.Limits.RequestBodyBytes + 1
			},
			want: "max_encrypted_request_bytes",
		},
		"zero metadata rate limit": {
			mutate: func(cfg *Config) {
				cfg.Features.RelayBlindRequests.Enabled = true
				cfg.Features.RelayBlindRequests.MetadataRequestsPerMinute = 0
			},
			want: "metadata replay limits",
		},
		"zero replay row cap": {
			mutate: func(cfg *Config) {
				cfg.Features.RelayBlindRequests.Enabled = true
				cfg.Features.RelayBlindRequests.ReplayMaxRowsPerAccount = 0
			},
			want: "metadata replay limits",
		},
		"zero replay byte cap": {
			mutate: func(cfg *Config) {
				cfg.Features.RelayBlindRequests.Enabled = true
				cfg.Features.RelayBlindRequests.ReplayMaxBytesPerAccount = 0
			},
			want: "metadata replay limits",
		},
	} {
		t.Run(name, func(t *testing.T) {
			cfg := validTestConfig()
			tc.mutate(&cfg)
			err := cfg.Validate()
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("Validate() error=%v, want substring %q", err, tc.want)
			}
		})
	}
}

func TestWalletSessionsEnabledRequiresSecrets(t *testing.T) {
	cfg := validWalletSessionTestConfig()
	cfg.Auth.WalletSessions.BearerHashKeys = nil
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "auth.wallet_sessions.bearer_hash_keys") {
		t.Fatalf("Validate() error=%v, want bearer_hash_keys rejection", err)
	}

	cfg = validWalletSessionTestConfig()
	cfg.Auth.WalletSessions.WalletFingerprintSecret = "too-short"
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "wallet_fingerprint_secret") {
		t.Fatalf("Validate() error=%v, want wallet_fingerprint_secret rejection", err)
	}
}

func TestWalletSessionsRejectsPrefixAndSecretReuse(t *testing.T) {
	cfg := validWalletSessionTestConfig()
	cfg.Auth.WalletSessions.BearerPrefix = "mp_"
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "bearer_prefix") {
		t.Fatalf("Validate() error=%v, want prefix rejection", err)
	}

	cfg = validWalletSessionTestConfig()
	cfg.Auth.KeyHashSecret = strings.Repeat("k", 32)
	cfg.Auth.WalletSessions.BearerHashKeys["current"] = cfg.Auth.KeyHashSecret
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "must differ from auth.key_hash_secret") {
		t.Fatalf("Validate() error=%v, want secret reuse rejection", err)
	}

	cfg = validWalletSessionTestConfig()
	cfg.Auth.WalletSessions.WalletFingerprintSecret = strings.Repeat("w", 32)
	cfg.Auth.WalletSessions.BearerHashKeys["current"] = cfg.Auth.WalletSessions.WalletFingerprintSecret
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "must differ from auth.wallet_sessions.wallet_fingerprint_secret") {
		t.Fatalf("Validate() error=%v, want wallet-secret reuse rejection", err)
	}
}

func TestWalletSessionsEnvResolution(t *testing.T) {
	t.Setenv("MP_TEST_WALLET_BEARER_KEY", strings.Repeat("a", 32))
	t.Setenv("MP_TEST_WALLET_FINGERPRINT_SECRET", strings.Repeat("b", 32))
	path := writeTempConfig(t, `
listen: {bind_address: "127.0.0.1", port: 9443}
proxy: {trusted_cidrs: ["127.0.0.1"]}
public: {base_url: "https://api.example.test"}
coordinator:
  buyer_url: "https://coordinator-buyer.example.test"
  operator_url: "https://coordinator-operator.example.test"
  operator_key: "operator-key"
  service_token: "service-token"
  poolz_poll_interval_s: 10
storage: {driver: "sqlite", db_path: "gateway.db"}
auth:
  key_prefix: "mp_"
  key_hash: "hmac_sha256"
  key_hash_secret: "api-key-hash-secret"
  github_oauth_enabled: true
  oauth:
    callback_allowlist: ["https://api.example.test/auth/github/callback"]
    return_to_allowlist: []
    state_max_per_ip: 20
    github:
      client_id: "client-id"
      client_secret: "client-secret"
      authorize_url: "https://github.com/login/oauth/authorize"
      token_url: "https://github.com/login/oauth/access_token"
      user_url: "https://api.github.com/user"
  demo: {signing_secret: "demo-secret"}
  wallet_sessions:
    enabled: true
    bearer_prefix: "mps_"
    max_session_ttl_seconds: 3600
    max_challenge_ttl_seconds: 300
    max_total_token_cap: 100000
    max_per_request_token_cap: 4096
    max_active_sessions_per_account: 100
    max_active_sessions_per_wallet: 20
    challenge_issuance_per_ip_per_hour: 60
    session_issuance_per_account_per_hour: 60
    challenge_body_bytes: 16384
    registration_body_bytes: 16384
    bearer_hash_keys: {current: "env:MP_TEST_WALLET_BEARER_KEY"}
    current_bearer_hash_key_id: "current"
    wallet_fingerprint_secret: "env:MP_TEST_WALLET_FINGERPRINT_SECRET"
    wallet_fingerprint_secret_version: "v1"
    signature_max_age_seconds: 300
    signature_max_future_skew_seconds: 30
    metadata_requests_per_minute: 120
    replay_max_rows_per_session: 10000
    replay_max_bytes_per_session: 4194304
`)
	cfg, err := Load(path)
	if err != nil {
		t.Fatalf("Load() wallet-session env config: %v", err)
	}
	if got := cfg.Auth.WalletSessions.BearerHashKeys["current"]; got != strings.Repeat("a", 32) {
		t.Fatalf("bearer hash key not resolved from env")
	}
	if got := cfg.Auth.WalletSessions.WalletFingerprintSecret; got != strings.Repeat("b", 32) {
		t.Fatalf("wallet fingerprint secret not resolved from env")
	}
}

// Post-#92 (PR #167), retargeted after #760/#784: header timeout must cover
// the admission phase so a slow first-event stream does not false-fail before
// the configured pre-header budget expires. See SPEC-002 FR-P11a C2b +
// check-deploy-config.sh C2b.
func TestGatewayHeaderTimeoutDefaultCoversAdmissionBudget(t *testing.T) {
	cfg := Default()
	if cfg.Timeouts.CoordinatorHeaderTimeoutSeconds < cfg.Timeouts.CoordinatorAdmissionSeconds {
		t.Fatalf("CoordinatorHeaderTimeoutSeconds=%d MUST be >= CoordinatorAdmissionSeconds=%d (post-#92/#760: streaming headers don't commit until first valid SSE event)",
			cfg.Timeouts.CoordinatorHeaderTimeoutSeconds, cfg.Timeouts.CoordinatorAdmissionSeconds)
	}
}

func TestStreamingIdleTimeoutDefaultTerminatesBeforeBuyerHarnessTimeout(t *testing.T) {
	cfg := Default()
	if cfg.Timeouts.StreamingIdleMS != 10000 {
		t.Fatalf("StreamingIdleMS=%d want 10000", cfg.Timeouts.StreamingIdleMS)
	}
	if got := cfg.StreamingIdleTimeout().Milliseconds(); got != int64(cfg.Timeouts.StreamingIdleMS) {
		t.Fatalf("StreamingIdleTimeout=%dms want %dms", got, cfg.Timeouts.StreamingIdleMS)
	}
}

// Validate must reject configs where CoordinatorHeaderTimeoutSeconds is below
// CoordinatorAdmissionSeconds — this is the runtime backstop for the deploy-time
// check-deploy-config.sh C2b gate. A gateway started outside the deploy gate
// (direct `gateway -config` / `gateway -check`) MUST still refuse the unsafe
// relation.
func TestValidateRejectsHeaderTimeoutBelowAdmissionBudget(t *testing.T) {
	cfg := validTestConfig()
	cfg.Timeouts.CoordinatorAdmissionSeconds = 400
	cfg.Timeouts.CoordinatorHeaderTimeoutSeconds = 60
	err := cfg.Validate()
	if err == nil {
		t.Fatal("Validate() accepted header=60 < admission=400; expected rejection per SPEC-002 FR-P11a C2b")
	}
	for _, want := range []string{"coordinator_header_timeout_seconds", "coordinator_admission_seconds", "SPEC-002 FR-P11a"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("Validate() error = %q, missing substring %q (diagnostic must name both fields + spec ref)", err.Error(), want)
		}
	}
}

func TestValidateRejectsInheritedNonStreamBudgetAboveHeader(t *testing.T) {
	cfg := validTestConfig()
	cfg.Timeouts.CoordinatorRequestSeconds = 600
	cfg.Timeouts.CoordinatorHeaderTimeoutSeconds = 300
	cfg.Timeouts.CoordinatorAdmissionSeconds = 120
	cfg.Timeouts.StreamCeilingMaxSeconds = 900
	err := cfg.Validate()
	if err == nil {
		t.Fatal("Validate() accepted header=300 < inherited non-stream wall=600; expected rejection per SPEC-002 FR-P11a C2b")
	}
	for _, want := range []string{"coordinator_header_timeout_seconds", "non_stream_request_seconds", "SPEC-002 FR-P11a"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("Validate() error = %q, missing substring %q", err.Error(), want)
		}
	}
}

func TestValidateAllowsExplicitNonStreamBudgetWithinHeader(t *testing.T) {
	cfg := validTestConfig()
	cfg.Timeouts.CoordinatorRequestSeconds = 600
	cfg.Timeouts.NonStreamRequestSeconds = 300
	cfg.Timeouts.CoordinatorHeaderTimeoutSeconds = 300
	cfg.Timeouts.CoordinatorAdmissionSeconds = 120
	cfg.Timeouts.StreamCeilingMaxSeconds = 900
	if err := cfg.Validate(); err != nil {
		t.Fatalf("Validate() rejected explicit non-stream=300 with header=300 and stream ceiling=900: %v", err)
	}
}

// TestValidateRejectsWhitespaceEquivalentServiceToken pins the audit-r2
// whitespace-bypass fix: the coordinator's BearerTokenMatchesHeader trims
// both sides before matching, so "X" and "X " collapse on the wire.
// Validate must reject the collision instead of a strict == that misses it.
func TestValidateRejectsWhitespaceEquivalentServiceToken(t *testing.T) {
	for _, tc := range []struct {
		name    string
		op, svc string
	}{
		{"trailing space", "operator-key", "operator-key "},
		{"leading space", "operator-key", " operator-key"},
		{"trailing newline", "operator-key", "operator-key\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := validTestConfig()
			cfg.Coordinator.OperatorKey = tc.op
			cfg.Coordinator.ServiceToken = tc.svc
			err := cfg.Validate()
			if err == nil || !strings.Contains(err.Error(), "must differ from coordinator.operator_key") {
				t.Fatalf("Validate err=%v want distinctness rejection", err)
			}
		})
	}
}

// Validate must accept the canonical case where the two timeouts are equal.
func TestValidateAcceptsEqualHeaderAndRequestTimeout(t *testing.T) {
	cfg := validTestConfig() // both default to 300
	if err := cfg.Validate(); err != nil {
		t.Fatalf("Validate() rejected default config (both timeouts = 300): %v", err)
	}
}

func TestSettlementReconcileDefaults(t *testing.T) {
	cfg := Default()
	if !cfg.Settlement.ReconcileEnabled {
		t.Fatal("Settlement.ReconcileEnabled=false want true")
	}
	if cfg.Settlement.ReconcileIntervalSeconds != 30 {
		t.Fatalf("ReconcileIntervalSeconds=%d want 30", cfg.Settlement.ReconcileIntervalSeconds)
	}
	if cfg.Settlement.ReconcileBatchLimit != 100 {
		t.Fatalf("ReconcileBatchLimit=%d want 100", cfg.Settlement.ReconcileBatchLimit)
	}
	if cfg.Settlement.ReconcileRequestTimeoutSeconds != 10 {
		t.Fatalf("ReconcileRequestTimeoutSeconds=%d want 10", cfg.Settlement.ReconcileRequestTimeoutSeconds)
	}
}

func TestSettlementReconcileConfigValidation(t *testing.T) {
	for name, tc := range map[string]struct {
		mutate func(*Config)
		want   string
	}{
		"disabled reconciler": {
			mutate: func(cfg *Config) { cfg.Settlement.ReconcileEnabled = false },
			want:   "settlement.reconcile_enabled must be true",
		},
		"zero interval": {
			mutate: func(cfg *Config) { cfg.Settlement.ReconcileIntervalSeconds = 0 },
			want:   "settlement.reconcile_interval_s must be > 0",
		},
		"zero batch": {
			mutate: func(cfg *Config) { cfg.Settlement.ReconcileBatchLimit = 0 },
			want:   "settlement.reconcile_batch_limit must be between 1 and 500",
		},
		"oversized batch": {
			mutate: func(cfg *Config) { cfg.Settlement.ReconcileBatchLimit = 501 },
			want:   "settlement.reconcile_batch_limit must be between 1 and 500",
		},
		"zero request timeout": {
			mutate: func(cfg *Config) { cfg.Settlement.ReconcileRequestTimeoutSeconds = 0 },
			want:   "settlement.reconcile_request_timeout_s must be > 0",
		},
	} {
		t.Run(name, func(t *testing.T) {
			cfg := validTestConfig()
			tc.mutate(&cfg)
			err := cfg.Validate()
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("Validate error=%v want containing %q", err, tc.want)
			}
		})
	}
}

// TestSettlementJournalDefaults pins the #763 defaults, and with them the
// BACK-COMPAT contract: Validate REQUIRES journal_enabled and journal_fsync,
// so both must default to true or every pre-#763 gateway.yaml (which sets no
// journal keys at all) would refuse to boot.
func TestSettlementJournalDefaults(t *testing.T) {
	cfg := Default()
	if !cfg.Settlement.JournalEnabled {
		t.Fatal("Settlement.JournalEnabled=false want true — a false default would break every existing config")
	}
	if !cfg.Settlement.JournalFsync {
		t.Fatal("Settlement.JournalFsync=false want true")
	}
	if cfg.Settlement.JournalSegmentMaxBytes != 16<<20 {
		t.Fatalf("JournalSegmentMaxBytes=%d want 16MiB", cfg.Settlement.JournalSegmentMaxBytes)
	}
	if cfg.Settlement.JournalMaxTotalBytes != 512<<20 {
		t.Fatalf("JournalMaxTotalBytes=%d want 512MiB", cfg.Settlement.JournalMaxTotalBytes)
	}
	if cfg.Settlement.JournalRetentionHours != 168 {
		t.Fatalf("JournalRetentionHours=%d want 168", cfg.Settlement.JournalRetentionHours)
	}
	if cfg.Settlement.JournalRecoveryIntervalSeconds != 30 {
		t.Fatalf("JournalRecoveryIntervalSeconds=%d want 30", cfg.Settlement.JournalRecoveryIntervalSeconds)
	}
	if cfg.Settlement.JournalRecoveryBatchLimit != 100 {
		t.Fatalf("JournalRecoveryBatchLimit=%d want 100", cfg.Settlement.JournalRecoveryBatchLimit)
	}
	if cfg.Settlement.JournalRecoveryGraceSeconds != 60 {
		t.Fatalf("JournalRecoveryGraceSeconds=%d want 60", cfg.Settlement.JournalRecoveryGraceSeconds)
	}
	// A zero-value journal_dir derives a sibling of the sqlite file, so the
	// journal always lands on the same volume as the DB it protects.
	cfg.Storage.DBPath = "/var/lib/macprovider/gateway.db"
	if got := cfg.SettlementJournalDir(); got != "/var/lib/macprovider/settlement-journal" {
		t.Fatalf("SettlementJournalDir()=%q want the sqlite sibling", got)
	}
	cfg.Settlement.JournalDir = "/mnt/journal"
	if got := cfg.SettlementJournalDir(); got != "/mnt/journal" {
		t.Fatalf("SettlementJournalDir()=%q want the explicit override", got)
	}
}

// TestSettlementJournalConfigBackCompat drives the real Load() path over a
// config that predates #763: it must boot, with the journal on.
func TestSettlementJournalConfigBackCompat(t *testing.T) {
	yaml := `
listen:
  bind_address: 127.0.0.1
  port: 9443
public:
  base_url: https://api.malibu.tech
coordinator:
  buyer_url: http://127.0.0.1:8443
  operator_url: http://127.0.0.1:8444
  operator_key: operator-key
  service_token: service-token
  poolz_poll_interval_s: 10
storage:
  driver: sqlite
  db_path: /var/lib/macprovider/gateway.db
auth:
  key_hash_secret: secret
  github_oauth_enabled: false
  demo:
    signing_secret: demo-secret
settlement:
  reconcile_enabled: true
  reconcile_interval_s: 30
  reconcile_batch_limit: 100
  reconcile_request_timeout_s: 10
`
	path := t.TempDir() + "/gateway.yaml"
	if err := os.WriteFile(path, []byte(yaml), 0o600); err != nil {
		t.Fatalf("write config: %v", err)
	}
	cfg, err := Load(path)
	if err != nil {
		t.Fatalf("a pre-#763 config must still load: %v", err)
	}
	if !cfg.Settlement.JournalEnabled || !cfg.Settlement.JournalFsync {
		t.Fatalf("journal defaults lost on a partial settlement block: %+v", cfg.Settlement)
	}
	if cfg.Settlement.ReconcileIntervalSeconds != 30 {
		t.Fatalf("explicit reconcile keys were clobbered: %+v", cfg.Settlement)
	}
	if got := cfg.SettlementJournalDir(); got != "/var/lib/macprovider/settlement-journal" {
		t.Fatalf("derived journal dir=%q", got)
	}
}

func TestSettlementJournalConfigValidation(t *testing.T) {
	for name, tc := range map[string]struct {
		mutate func(*Config)
		want   string
	}{
		"disabled journal": {
			mutate: func(cfg *Config) { cfg.Settlement.JournalEnabled = false },
			want:   "settlement.journal_enabled must be true",
		},
		"fsync off": {
			mutate: func(cfg *Config) { cfg.Settlement.JournalFsync = false },
			want:   "settlement.journal_fsync must be true",
		},
		"zero segment cap": {
			mutate: func(cfg *Config) { cfg.Settlement.JournalSegmentMaxBytes = 0 },
			want:   "settlement.journal_segment_max_bytes must be > 0",
		},
		"total cap below segment cap": {
			mutate: func(cfg *Config) { cfg.Settlement.JournalMaxTotalBytes = 1 << 10 },
			want:   "settlement.journal_max_total_bytes",
		},
		"zero retention": {
			mutate: func(cfg *Config) { cfg.Settlement.JournalRetentionHours = 0 },
			want:   "settlement.journal_retention_hours must be > 0",
		},
		"zero recovery interval": {
			mutate: func(cfg *Config) { cfg.Settlement.JournalRecoveryIntervalSeconds = 0 },
			want:   "settlement.journal_recovery_interval_s must be > 0",
		},
		"oversized recovery batch": {
			mutate: func(cfg *Config) { cfg.Settlement.JournalRecoveryBatchLimit = 501 },
			want:   "settlement.journal_recovery_batch_limit must be between 1 and 500",
		},
		"negative grace": {
			mutate: func(cfg *Config) { cfg.Settlement.JournalRecoveryGraceSeconds = -1 },
			want:   "settlement.journal_recovery_grace_s must be >= 0",
		},
	} {
		t.Run(name, func(t *testing.T) {
			cfg := validTestConfig()
			tc.mutate(&cfg)
			err := cfg.Validate()
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("Validate error=%v want containing %q", err, tc.want)
			}
		})
	}
}

func TestQuotaReaperConfigValidation(t *testing.T) {
	for name, tc := range map[string]struct {
		mutate func(*Config)
		want   string
	}{
		"zero reaper interval": {
			mutate: func(cfg *Config) { cfg.Quotas.ReaperIntervalHours = 0 },
			want:   "quotas.reaper_interval_hours must be >= 1",
		},
		"short reservation max age": {
			mutate: func(cfg *Config) { cfg.Quotas.ReservationMaxAgeHours = 1 },
			want:   "quotas.reservation_max_age_hours must be >= 2",
		},
	} {
		t.Run(name, func(t *testing.T) {
			cfg := validTestConfig()
			tc.mutate(&cfg)
			err := cfg.Validate()
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("Validate error=%v want containing %q", err, tc.want)
			}
		})
	}
}

func TestAccountRequestRateConfigValidation(t *testing.T) {
	cfg := validTestConfig()
	cfg.Quotas.AccountRequestRatePerSecond = 0
	err := cfg.Validate()
	if err == nil || !strings.Contains(err.Error(), "quotas.account_request_rate_per_second must be positive") {
		t.Fatalf("Validate error=%v", err)
	}
}

func TestStickyRequiresKeyHashSecret(t *testing.T) {
	cfg := validTestConfig()
	cfg.Auth.KeyHash = "sha256"
	cfg.Auth.KeyHashSecret = ""
	cfg.Routing.StickyEnabled = true

	err := cfg.Validate()
	if err == nil || !strings.Contains(err.Error(), "auth.key_hash_secret must be set when routing.sticky_enabled is true") {
		t.Fatalf("Validate error=%v", err)
	}
}

func TestProxyTrustedCIDRValidation(t *testing.T) {
	cfg := validTestConfig()
	cfg.Proxy.TrustedCIDRs = nil
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "proxy.trusted_cidrs") {
		t.Fatalf("empty trusted CIDRs error=%v", err)
	}

	cfg = validTestConfig()
	cfg.Proxy.TrustedCIDRs = []string{"not-a-cidr"}
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "proxy.trusted_cidrs[0]") {
		t.Fatalf("invalid trusted CIDR error=%v", err)
	}

	cfg = validTestConfig()
	cfg.Proxy.TrustedCIDRs = []string{"127.0.0.1", "10.0.0.0/8", "::1/128"}
	if err := cfg.Validate(); err != nil {
		t.Fatalf("valid trusted CIDRs error=%v", err)
	}
}

func validTestConfig() Config {
	cfg := Default()
	cfg.Coordinator.OperatorKey = "operator-key"
	// Post-PR #87 item 3: service_token is required for /internal/*
	// upstream calls; Validate() now rejects empty.
	cfg.Coordinator.ServiceToken = "service-token"
	cfg.Auth.KeyHashSecret = "key-hash-secret"
	cfg.Auth.Demo.SigningSecret = "demo-secret"
	cfg.Auth.OAuth.GitHub.ClientID = "client-id"
	cfg.Auth.OAuth.GitHub.ClientSecret = "client-secret"
	return cfg
}

func validWalletSessionTestConfig() Config {
	cfg := validTestConfig()
	cfg.Auth.WalletSessions.Enabled = true
	cfg.Auth.WalletSessions.BearerHashKeys = map[string]string{"current": strings.Repeat("w", 32)}
	cfg.Auth.WalletSessions.CurrentBearerHashKeyID = "current"
	cfg.Auth.WalletSessions.WalletFingerprintSecret = strings.Repeat("f", 32)
	cfg.Auth.WalletSessions.WalletFingerprintSecretVersion = "v1"
	return cfg
}

// auth.email_magic_link_enabled was parsed but never read; live gateway.yaml
// files that still set it must load unchanged.
func TestLoadIgnoresRetiredEmailMagicLinkKey(t *testing.T) {
	original, err := yaml.Marshal(validTestConfig())
	if err != nil {
		t.Fatal(err)
	}
	baseline, err := Load(writeTempConfig(t, string(original)))
	if err != nil {
		t.Fatal(err)
	}
	contents := strings.Replace(string(original), "auth:\n", "auth:\n    email_magic_link_enabled: true\n", 1)
	if contents == string(original) {
		t.Fatal("auth mapping missing from fixture")
	}
	got, err := Load(writeTempConfig(t, contents))
	if err != nil {
		t.Fatalf("retired email_magic_link_enabled must be ignored: %v", err)
	}
	if !reflect.DeepEqual(got, baseline) {
		t.Fatal("retired email_magic_link_enabled changed the loaded config")
	}
}

func writeTempConfig(t *testing.T, contents string) string {
	t.Helper()
	path := t.TempDir() + "/gateway.yaml"
	if err := os.WriteFile(path, []byte(contents), 0o600); err != nil {
		t.Fatalf("write temp config: %v", err)
	}
	return path
}

// ---- issue #760: per-phase deadline config --------------------------------

func TestPhaseDeadlineDefaults(t *testing.T) {
	cfg := Default()
	for _, tc := range []struct {
		name string
		got  int
		want int
	}{
		{"coordinator_connect_seconds", cfg.Timeouts.CoordinatorConnectSeconds, 60},
		{"coordinator_admission_seconds", cfg.Timeouts.CoordinatorAdmissionSeconds, 120},
		{"first_token_seconds", cfg.Timeouts.FirstTokenSeconds, 0},
		{"stream_ceiling_floor_seconds", cfg.Timeouts.StreamCeilingFloorSeconds, 60},
		{"stream_ceiling_per_token_ms", cfg.Timeouts.StreamCeilingPerTokenMS, 250},
		{"stream_ceiling_max_seconds", cfg.Timeouts.StreamCeilingMaxSeconds, 3600},
		{"non_stream_request_seconds", cfg.Timeouts.NonStreamRequestSeconds, 0},
	} {
		if tc.got != tc.want {
			t.Errorf("%s=%d want %d", tc.name, tc.got, tc.want)
		}
	}
	// The non-streaming wall must stay at the legacy flat wall so #760 is a
	// no-op on that path.
	if cfg.NonStreamRequestTimeout() != cfg.CoordinatorTimeout() {
		t.Errorf("NonStreamRequestTimeout=%s must equal the legacy CoordinatorTimeout=%s (no behavior change on the non-streaming path)",
			cfg.NonStreamRequestTimeout(), cfg.CoordinatorTimeout())
	}
	// Unset non_stream_request_seconds must INHERIT an operator-raised legacy
	// wall, not silently regress it to the compiled default (#760 audit,
	// architect lane: a pre-#760 config setting only
	// coordinator_request_seconds: 600 must keep 600s non-streaming).
	inherited := cfg
	inherited.Timeouts.CoordinatorRequestSeconds = 600
	if got := inherited.NonStreamRequestTimeout(); got != 600*time.Second {
		t.Errorf("NonStreamRequestTimeout with only coordinator_request_seconds raised = %s, want 600s (inherit)", got)
	}
	explicit := cfg
	explicit.Timeouts.CoordinatorRequestSeconds = 600
	explicit.Timeouts.NonStreamRequestSeconds = 300
	if got := explicit.NonStreamRequestTimeout(); got != 300*time.Second {
		t.Errorf("explicit non_stream_request_seconds must win over inheritance, got %s want 300s", got)
	}
	// Unset first_token_seconds derives min(120s, header timeout) so a
	// short-header config gets a coherent accessor value. Validate separately
	// rejects values below the admission phase budget.
	if got := cfg.FirstTokenTimeout(); got != 120*time.Second {
		t.Errorf("derived FirstTokenTimeout=%s want 120s under the default header timeout", got)
	}
	shortHeader := cfg
	shortHeader.Timeouts.CoordinatorHeaderTimeoutSeconds = 60
	if got := shortHeader.FirstTokenTimeout(); got != 60*time.Second {
		t.Errorf("derived FirstTokenTimeout=%s want 60s clamped to the header timeout", got)
	}
	explicitFT := cfg
	explicitFT.Timeouts.FirstTokenSeconds = 30
	if got := explicitFT.FirstTokenTimeout(); got != 30*time.Second {
		t.Errorf("explicit first_token_seconds must win over derivation, got %s want 30s", got)
	}
	if err := validTestConfig().Validate(); err != nil {
		t.Fatalf("default phase budgets must satisfy Validate(): %v", err)
	}
}

func TestValidateRejectsInconsistentPhaseDeadlines(t *testing.T) {
	for _, tc := range []struct {
		name    string
		mutate  func(*Config)
		wantSub string
	}{
		{
			name:    "admission below connect",
			mutate:  func(c *Config) { c.Timeouts.CoordinatorAdmissionSeconds = 30 },
			wantSub: "coordinator_admission_seconds",
		},
		{
			name:    "first token above header timeout",
			mutate:  func(c *Config) { c.Timeouts.FirstTokenSeconds = 600 },
			wantSub: "first_token_seconds",
		},
		{
			name:    "ceiling max below floor",
			mutate:  func(c *Config) { c.Timeouts.StreamCeilingFloorSeconds = 3700 },
			wantSub: "stream_ceiling_floor_seconds",
		},
		{
			// Monotonicity invariant: an operator must not be able to make the
			// derived streaming ceiling SHORTER than the flat wall it replaced.
			name:    "ceiling max below legacy wall",
			mutate:  func(c *Config) { c.Timeouts.StreamCeilingMaxSeconds = 120 },
			wantSub: "stream_ceiling_max_seconds",
		},
		{
			// A reservation reaped before its request settles loses the
			// settlement; the longest request bound must fit inside it.
			name: "reservation max age below the stream ceiling",
			mutate: func(c *Config) {
				c.Quotas.ReservationMaxAgeHours = 2
				c.Timeouts.StreamCeilingMaxSeconds = 7200
			},
			wantSub: "reservation_max_age_hours",
		},
		{
			name: "reservation max age below the non-stream wall",
			mutate: func(c *Config) {
				c.Quotas.ReservationMaxAgeHours = 2
				c.Timeouts.NonStreamRequestSeconds = 7150
				c.Timeouts.CoordinatorHeaderTimeoutSeconds = 7150
			},
			wantSub: "reservation_max_age_hours",
		},
		{
			name:    "non-stream wall below connect budget",
			mutate:  func(c *Config) { c.Timeouts.NonStreamRequestSeconds = 5 },
			wantSub: "non_stream_request_seconds",
		},
		{
			name:    "negative first token budget",
			mutate:  func(c *Config) { c.Timeouts.FirstTokenSeconds = -1 },
			wantSub: "phase budgets must be positive",
		},
		{
			name:    "zero phase budget",
			mutate:  func(c *Config) { c.Timeouts.CoordinatorConnectSeconds = 0 },
			wantSub: "phase budgets must be positive",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := validTestConfig()
			tc.mutate(&cfg)
			err := cfg.Validate()
			if err == nil {
				t.Fatalf("Validate() accepted %s", tc.name)
			}
			if !strings.Contains(err.Error(), tc.wantSub) {
				t.Fatalf("Validate() error = %q, want substring %q", err.Error(), tc.wantSub)
			}
		})
	}
}

// Cancellation is immediate; SPEC-006 §17.6 gives a 500 ms upper bound,
// while SPEC-002 FR-P18 owns the provider acknowledgement wait. Legacy
// configs must still load when they contain the former, unused gateway key.
func TestLoadIgnoresLegacyStreamingCancelMS(t *testing.T) {
	original, err := yaml.Marshal(validTestConfig())
	if err != nil {
		t.Fatal(err)
	}
	baseline, err := Load(writeTempConfig(t, string(original)))
	if err != nil {
		t.Fatal(err)
	}
	for _, value := range []string{"500", "0", "-1"} {
		t.Run(value, func(t *testing.T) {
			contents := strings.Replace(string(original), "timeouts:\n", "timeouts:\n    streaming_cancel_ms: "+value+"\n", 1)
			if contents == string(original) {
				t.Fatal("timeouts mapping missing from fixture")
			}
			got, err := Load(writeTempConfig(t, contents))
			if err != nil {
				t.Fatalf("legacy streaming_cancel_ms must be ignored: %v", err)
			}
			if !reflect.DeepEqual(got, baseline) {
				t.Fatal("legacy streaming_cancel_ms changed the loaded config")
			}
		})
	}
}

func TestLoadRelayBlindExplicitFalseDisablesDefaultPrivacyClass(t *testing.T) {
	raw := `
auth:
  key_hash_secret: "0123456789abcdef0123456789abcdef"
  demo:
    signing_secret: "fedcba9876543210fedcba9876543210"
  oauth:
    github:
      client_id: "id"
      client_secret: "secret"
coordinator:
  operator_key: "operator-key-0123456789abcdef"
  service_token: "service-token-0123456789abcdef"
limits:
  request_body_bytes: 524288
features:
  relay_blind_requests:
    enabled: false
`
	cfg, err := Load(writeTempConfig(t, raw))
	if err != nil {
		t.Fatalf("Load() rejected legacy relay_blind_requests.enabled=false YAML: %v", err)
	}
	if cfg.Features.RelayBlindRequests.Enabled || cfg.Features.PrivacyClass.Enabled {
		t.Fatalf("expected both disabled, got relay_blind=%v privacy_class=%v", cfg.Features.RelayBlindRequests.Enabled, cfg.Features.PrivacyClass.Enabled)
	}
}

func TestValidateRouterBackendHardening(t *testing.T) {
	baseYAML := `
auth:
  key_hash: sha256
  demo:
    signing_secret: "fedcba9876543210fedcba9876543210"
  oauth:
    github:
      client_id: "id"
      client_secret: "secret"
coordinator:
  operator_key: "operator-key-0123456789abcdef"
  service_token: "service-token-0123456789abcdef"
`
	// Unknown field under router_backend fails Load.
	unknownRaw := baseYAML + `
router_backend:
  enabled: true
  base_url: "https://router.example.invalid"
  api_key: "secret"
  cache_key_secret: "cache-secret"
  bogus_field: 1
  models:
    - id: "qwen/qwen-4"
      upstream_id: "qwen/qwen-4"
      max_output_tokens: 4096
      context_window: 32768
`
	if _, err := Load(writeTempConfig(t, unknownRaw)); err == nil || !strings.Contains(err.Error(), "bogus_field") {
		t.Fatalf("expected unknown router_backend field error, got %v", err)
	}

	// Empty cache secret with empty key_hash_secret fails.
	noSecretRaw := baseYAML + `
router_backend:
  enabled: true
  base_url: "https://router.example.invalid"
  api_key: "secret"
  models:
    - id: "qwen/qwen-4"
      upstream_id: "qwen/qwen-4"
      max_output_tokens: 4096
      context_window: 32768
`
	if _, err := Load(writeTempConfig(t, noSecretRaw)); err == nil || !strings.Contains(err.Error(), "cache_key_secret") {
		t.Fatalf("expected missing cache_key_secret error, got %v", err)
	}

	// Non-loopback http:// rejected.
	httpRaw := baseYAML + `
router_backend:
  enabled: true
  base_url: "http://router.example.invalid"
  api_key: "secret"
  cache_key_secret: "cache-secret"
  models:
    - id: "qwen/qwen-4"
      upstream_id: "qwen/qwen-4"
      max_output_tokens: 4096
      context_window: 32768
`
	if _, err := Load(writeTempConfig(t, httpRaw)); err == nil || !strings.Contains(err.Error(), "https://") {
		t.Fatalf("expected https:// rejection, got %v", err)
	}

	// Loopback http:// with cache_key_secret succeeds.
	okRaw := baseYAML + `
router_backend:
  enabled: true
  base_url: "http://127.0.0.1:8080"
  api_key: "secret"
  cache_key_secret: "cache-secret"
  models:
    - id: "qwen/qwen-4"
      upstream_id: "qwen/qwen-4"
      max_output_tokens: 65536
      context_window: 131072
`
	if _, err := Load(writeTempConfig(t, okRaw)); err != nil {
		t.Fatalf("expected valid loopback router_backend config, got %v", err)
	}

	// R3-L3: Router backend timeout exceeding 3h coordinator reaper ceiling rejected.
	tooLongRaw := baseYAML + `
router_backend:
  enabled: true
  base_url: "http://127.0.0.1:8080"
  api_key: "secret"
  cache_key_secret: "cache-secret"
  timeout_s: 10800
  models:
    - id: "qwen/qwen-4"
      upstream_id: "qwen/qwen-4"
      max_output_tokens: 65536
      context_window: 131072
`
	if _, err := Load(writeTempConfig(t, tooLongRaw)); err == nil || !strings.Contains(err.Error(), "coordinator routed hold reaper age") {
		t.Fatalf("expected 3h coordinator routed hold reaper age rejection, got %v", err)
	}

	// Phase B per-model base_url, env: api_key, and allow_spillover support.
	t.Setenv("TEST_PHASE_B_MODEL_KEY", "per-model-secret")
	perModelOK := baseYAML + `
router_backend:
  enabled: true
  base_url: "http://127.0.0.1:8080"
  api_key: "secret"
  cache_key_secret: "cache-secret"
  models:
    - id: "anthropic/claude-opus-5.5"
      upstream_id: "claude-opus-5-5"
      base_url: "http://127.0.0.1:18080/_relay/claude"
      api_key: "env:TEST_PHASE_B_MODEL_KEY"
      max_output_tokens: 16384
      context_window: 200000
      tools: true
    - id: "zai-org/glm-5.3-flash-uncensored"
      upstream_id: "glm-5.3-flash-abliterated"
      base_url: "http://127.0.0.1:18080/_relay/text"
      api_key: "env:TEST_PHASE_B_MODEL_KEY"
      allow_spillover: true
      max_output_tokens: 16384
      context_window: 131072
`
	loaded, err := Load(writeTempConfig(t, perModelOK))
	if err != nil {
		t.Fatalf("expected per-model router_backend config to load, got %v", err)
	}
	if loaded.RouterBackend.Models[0].APIKey != "per-model-secret" {
		t.Fatalf("expected resolved model api_key, got %q", loaded.RouterBackend.Models[0].APIKey)
	}
	if !loaded.RouterBackend.Models[1].AllowSpillover || loaded.RouterBackend.Models[1].BaseURL != "http://127.0.0.1:18080/_relay/text" {
		t.Fatalf("expected allow_spillover & base_url on model[1], got %+v", loaded.RouterBackend.Models[1])
	}

	perModelBadURL := baseYAML + `
router_backend:
  enabled: true
  base_url: "http://127.0.0.1:8080"
  api_key: "secret"
  cache_key_secret: "cache-secret"
  models:
    - id: "anthropic/claude-opus-5.5"
      upstream_id: "claude-opus-5-5"
      base_url: "http://non-loopback.example.invalid/_relay/claude"
      max_output_tokens: 16384
      context_window: 200000
`
	if _, err := Load(writeTempConfig(t, perModelBadURL)); err == nil || !strings.Contains(err.Error(), "models[0].base_url must use https://") {
		t.Fatalf("expected per-model https:// rejection, got %v", err)
	}
}
