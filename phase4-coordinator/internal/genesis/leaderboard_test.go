package genesis

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"regexp"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/stats"
	"github.com/rs/zerolog"
	_ "modernc.org/sqlite"
)

type stubPool struct {
	providers []pool.Provider
}

func (s *stubPool) Snapshot() []pool.Provider {
	return s.providers
}

func setupTestDB(t *testing.T) (*sql.DB, *sql.DB) {
	t.Helper()
	dbPath := filepath.Join(t.TempDir(), "genesis_test.db")
	writeDB, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open sqlite write: %v", err)
	}
	t.Cleanup(func() { _ = writeDB.Close() })

	stmts := []string{
		`CREATE TABLE provider_tokens (
			id TEXT PRIMARY KEY,
			token_hash TEXT NOT NULL,
			token_prefix TEXT NOT NULL,
			provider_id TEXT NOT NULL,
			provider_name TEXT,
			created_at TEXT NOT NULL,
			revoked_at TEXT,
			last_used_at TEXT
		);`,
		`CREATE TABLE provider_ownership (
			provider_id TEXT PRIMARY KEY,
			github_user_id INTEGER NOT NULL,
			claimed_at TEXT NOT NULL
		);`,
		`CREATE TABLE provider_payout_addresses (
			provider_id TEXT NOT NULL,
			chain TEXT NOT NULL,
			address TEXT NOT NULL,
			UNIQUE(provider_id, chain)
		);`,
		`CREATE TABLE ledger_provider_identity_snapshots (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			request_id TEXT NOT NULL,
			attempt_n INTEGER NOT NULL,
			provider_assigned_id TEXT NOT NULL,
			provider_id TEXT NOT NULL,
			runtime_source TEXT NULL
		);`,
		`CREATE TABLE request_log (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			request_id TEXT NOT NULL,
			attempt_n INTEGER NULL,
			external_request_id TEXT,
			account_id TEXT,
			owner_self_test INTEGER NOT NULL DEFAULT 0,
			rewards_excluded INTEGER NOT NULL DEFAULT 0
		);`,
		`CREATE TABLE spec022_payable_request_credits (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			request_id TEXT NOT NULL,
			attempt_n INTEGER NOT NULL DEFAULT 0,
			provider_id TEXT NOT NULL,
			ts_utc TEXT NOT NULL,
			model TEXT NOT NULL,
			prompt_tokens INTEGER NULL,
			charged_prompt_tokens INTEGER NULL,
			completion_tokens INTEGER NULL,
			estimated_completion_tokens INTEGER NULL,
			provider_credits INTEGER NOT NULL DEFAULT 0,
			fault_flag TEXT NOT NULL DEFAULT 'none',
			quarantined INTEGER NOT NULL DEFAULT 0,
			rewards_excluded INTEGER NOT NULL DEFAULT 0,
			positive_verification_excluded INTEGER NOT NULL DEFAULT 0
		);`,
		`CREATE TABLE prepaid_holds (
			account_id TEXT NOT NULL,
			request_id TEXT NOT NULL,
			after_credit_id INTEGER NOT NULL,
			status TEXT NOT NULL,
			charged_credits INTEGER NOT NULL DEFAULT 0,
			PRIMARY KEY(account_id, request_id)
		);`,
		`CREATE TABLE prepaid_payments (
			payer TEXT NOT NULL,
			nonce TEXT NOT NULL,
			account_id TEXT NOT NULL
		);`,
		`CREATE TABLE allowance_request_splits (
			request_id TEXT NOT NULL,
			attempt_n INTEGER NOT NULL,
			provider_id TEXT NOT NULL,
			account_id TEXT NOT NULL,
			external_request_id TEXT NOT NULL,
			funding TEXT NOT NULL,
			paid_credits INTEGER NOT NULL,
			rewards_excluded INTEGER NOT NULL DEFAULT 0,
			PRIMARY KEY(request_id, attempt_n, provider_id)
		);`,
		`CREATE TABLE allowance_grants (
			account_id TEXT NOT NULL,
			github_user_id INTEGER NOT NULL
		);`,
		`CREATE TABLE referral_issuers (
			issuer_id TEXT PRIMARY KEY,
			code_type TEXT NOT NULL,
			provider_id TEXT,
			revoked_at TEXT
		);`,
		`CREATE TABLE referral_redemptions (
			campaign TEXT NOT NULL,
			provider_id TEXT NOT NULL,
			issuer_id TEXT NOT NULL,
			PRIMARY KEY(campaign, provider_id)
		);`,
	}
	for _, stmt := range stmts {
		if _, err := writeDB.Exec(stmt); err != nil {
			t.Fatalf("exec schema: %v\n%s", err, stmt)
		}
	}
	if err := InitSlotsTable(context.Background(), writeDB); err != nil {
		t.Fatalf("InitSlotsTable: %v", err)
	}

	readDB, err := sql.Open("sqlite", "file:"+dbPath+"?mode=ro")
	if err != nil {
		t.Fatalf("open sqlite read: %v", err)
	}
	t.Cleanup(func() { _ = readDB.Close() })
	return readDB, writeDB
}

func setupTestPGHardwareDB(t *testing.T) *sql.DB {
	t.Helper()
	dbPath := filepath.Join(t.TempDir(), "pg_hw_fixture.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open pg fixture: %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if _, err := db.Exec(`
CREATE TABLE provider_hardware_profiles (
	provider_id TEXT PRIMARY KEY,
	chip_normalized TEXT NOT NULL,
	unified_memory_gb INTEGER NOT NULL,
	verified BOOLEAN NOT NULL DEFAULT FALSE
);
CREATE TABLE provider_visibility (
	provider_id TEXT PRIMARY KEY,
	mode TEXT NOT NULL DEFAULT 'bucketed'
);`); err != nil {
		t.Fatalf("create pg fixture tables: %v", err)
	}
	return db
}

func TestComputeAntiFarmingHardwareVerificationVisibilityAndRetries(t *testing.T) {
	now := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	seasonStart := time.Date(2026, 12, 7, 0, 0, 0, 0, time.UTC)
	readDB, writeDB := setupTestDB(t)
	pgHW := setupTestPGHardwareDB(t)

	// Verified NVIDIA 24GB profile in Postgres; unverified fake NVIDIA row must be ignored.
	// Only prov_apple_secret opts into exact USDC visibility; prov_nvidia_secret stays default bucketed!
	_, err := pgHW.Exec(`
INSERT INTO provider_hardware_profiles (provider_id, chip_normalized, unified_memory_gb, verified) VALUES
  ('prov_nvidia_secret', 'nvidia rtx 4090', 24, TRUE),
  ('prov_unverified_nv', 'nvidia rtx 4090', 24, FALSE),
  ('prov_small_gpu', 'nvidia rtx 3060', 12, TRUE);
INSERT INTO provider_visibility (provider_id, mode) VALUES
  ('prov_apple_secret', 'exact');
`)
	if err != nil {
		t.Fatalf("seed pg hw: %v", err)
	}

	_, err = writeDB.Exec(`
INSERT INTO provider_tokens (id, token_hash, token_prefix, provider_id, provider_name, created_at) VALUES
  ('t1', 'h1', 'p1', 'prov_apple_secret', 'Sample-Studio.local', '2026-12-01T00:00:00Z'),
  ('t2', 'h2', 'p2', 'prov_nvidia_secret', 'rtx-rig-198.51.100.5', '2026-12-01T01:00:00Z'),
  ('t3', 'h3', 'p3', 'prov_idle_secret', 'idle-node.local', '2026-12-01T02:00:00Z'),
  ('t4', 'h4', 'p4', 'prov_fake_nv_mac', 'spoof-8gb-mac', '2026-12-01T00:00:01Z'),
  ('t5', 'h5', 'p5', 'prov_inflated_mac', 'attested-32gb-mac', '2026-12-01T00:00:02Z'),
  ('t6', 'h6', 'p6', 'prov_unverified_nv', 'unverified-nv', '2026-12-01T00:00:03Z'),
  ('t7', 'h7', 'p7', 'prov_small_gpu', 'rtx3060-12gb', '2026-12-01T00:00:04Z');

INSERT INTO provider_ownership (provider_id, github_user_id, claimed_at) VALUES
  ('prov_apple_secret', 101, '2026-12-01T00:00:00Z'),
  ('prov_nvidia_secret', 202, '2026-12-01T01:00:00Z');

INSERT INTO provider_payout_addresses (provider_id, chain, address) VALUES
  ('prov_nvidia_secret', 'base-mainnet', '0x1111111111111111111111111111111111111111');

INSERT INTO referral_issuers (issuer_id, code_type, provider_id) VALUES
  ('iss-apple', 'P', 'prov_apple_secret');
INSERT INTO referral_redemptions (campaign, provider_id, issuer_id) VALUES
  ('genesis-s1', 'prov_nvidia_secret', 'iss-apple');

INSERT INTO allowance_grants (account_id, github_user_id) VALUES
  ('acct_owner_self', 101),
  ('acct_real_buyer', 999);

INSERT INTO prepaid_payments (payer, nonce, account_id) VALUES
  ('0x1111111111111111111111111111111111111111', 'n1', 'acct_wallet_self'),
  ('0x9999999999999999999999999999999999999999', 'n2', 'acct_real_buyer');

INSERT INTO request_log (request_id, attempt_n, external_request_id, account_id, owner_self_test, rewards_excluded) VALUES
  ('req-nv-paid', 0, 'ext-nv-paid', 'acct_real_buyer', 0, 0),
  ('req-nv-paid', 1, 'ext-nv-paid', 'acct_real_buyer', 0, 0),
  ('req-ap-paid', 0, 'ext-ap-paid', 'acct_real_buyer', 0, 0),
  ('req-ap-forcecredit', 0, 'ext-ap-fc', 'acct_real_buyer', 0, 0),
  ('req-preseason', 0, 'ext-preseason', 'acct_real_buyer', 0, 0),
  ('req-demo', 0, 'ext-demo', 'demo:visitor1', 0, 0),
  ('req-free', 0, 'ext-free', 'acct_real_buyer', 0, 0),
  ('req-selftest', 0, 'ext-selftest', 'acct_real_buyer', 1, 0),
  ('req-gh-self', 0, 'ext-gh-self', 'acct_owner_self', 0, 0),
  ('req-wallet-self', 0, 'ext-wallet-self', 'acct_wallet_self', 0, 0),
  ('req-excluded', 0, 'ext-excluded', 'acct_real_buyer', 0, 1),
  ('req-unpaid-hold', 0, 'ext-unpaid', 'acct_real_buyer', 0, 0);

INSERT INTO prepaid_holds (account_id, request_id, after_credit_id, status, charged_credits) VALUES
  ('acct_real_buyer', 'ext-nv-paid', 0, 'charged', 500000),
  ('acct_real_buyer', 'ext-ap-fc', 0, 'charged', 250000),
  ('acct_real_buyer', 'ext-preseason', 0, 'charged', 500000),
  ('demo:visitor1', 'ext-demo', 0, 'charged', 500000),
  ('acct_real_buyer', 'ext-selftest', 0, 'charged', 500000),
  ('acct_owner_self', 'ext-gh-self', 0, 'charged', 500000),
  ('acct_wallet_self', 'ext-wallet-self', 0, 'charged', 500000),
  ('acct_real_buyer', 'ext-excluded', 0, 'charged', 500000),
  ('acct_real_buyer', 'ext-unpaid', 0, 'closed', 0);

INSERT INTO allowance_request_splits (request_id, attempt_n, provider_id, account_id, external_request_id, funding, paid_credits, rewards_excluded) VALUES
  ('req-ap-paid', 0, 'prov_apple_secret', 'acct_real_buyer', 'ext-ap-paid', 'paid', 1000000, 0),
  ('req-free', 0, 'prov_apple_secret', 'acct_real_buyer', 'ext-free', 'allowance', 0, 0);

INSERT INTO spec022_payable_request_credits (id, request_id, attempt_n, provider_id, ts_utc, model, prompt_tokens, completion_tokens, estimated_completion_tokens, provider_credits, quarantined) VALUES
  (1, 'req-nv-paid', 1, 'prov_nvidia_secret', '2026-12-07T11:00:00Z', 'qwen3-32b', 2000, 1000, NULL, 500000, 0),
  (2, 'req-ap-paid', 0, 'prov_apple_secret', '2026-12-07T11:30:00Z', 'qwen3-32b', 1000, 1000, NULL, 1000000, 0),
  (3, 'req-ap-forcecredit', 0, 'prov_apple_secret', '2026-12-07T11:31:00Z', 'qwen3-32b', NULL, NULL, 1000, 250000, 1),
  (4, 'req-preseason', 0, 'prov_apple_secret', '2026-12-06T23:00:00Z', 'qwen3-32b', 9999, 9999, NULL, 9999999, 0),
  (5, 'req-demo', 0, 'prov_apple_secret', '2026-12-07T11:35:00Z', 'qwen3-32b', 5000, 5000, NULL, 9999999, 0),
  (6, 'req-free', 0, 'prov_apple_secret', '2026-12-07T11:40:00Z', 'qwen3-32b', 5000, 5000, NULL, 9999999, 0),
  (7, 'req-selftest', 0, 'prov_apple_secret', '2026-12-07T11:45:00Z', 'qwen3-32b', 5000, 5000, NULL, 9999999, 0),
  (8, 'req-gh-self', 0, 'prov_apple_secret', '2026-12-07T11:50:00Z', 'qwen3-32b', 5000, 5000, NULL, 9999999, 0),
  (9, 'req-wallet-self', 0, 'prov_nvidia_secret', '2026-12-07T11:51:00Z', 'qwen3-32b', 5000, 5000, NULL, 9999999, 0),
  (10, 'req-excluded', 0, 'prov_apple_secret', '2026-12-07T11:52:00Z', 'qwen3-32b', 5000, 5000, NULL, 9999999, 0),
  (11, 'req-unpaid-hold', 0, 'prov_nvidia_secret', '2026-12-07T11:53:00Z', 'qwen3-32b', 5000, 5000, NULL, 9999999, 0);
`)
	if err != nil {
		t.Fatalf("seed data: %v", err)
	}

	poolSnap := &stubPool{
		providers: []pool.Provider{
			{
				ProviderID:              "prov_apple_secret",
				Hostname:                "Sample-Private-Studio.local",
				State:                   pool.StateReady,
				RAMGB:                   128,
				AdmittedUnifiedMemoryGB: 128,
				AttestationTier:         pool.AttestationTierHardware,
				AdmittedChipNormalized:  "apple m4 max",
				ThroughputTPSSinceLast:  62.4,
				LastHeartbeatAt:         now.Add(-5 * time.Second),
			},
			{
				ProviderID:             "prov_nvidia_secret",
				Hostname:               "192.0.2.99",
				State:                  pool.StateReady,
				RAMGB:                  64,
				RuntimeSource:          "llamacpp_loopback",
				ThroughputTPSSinceLast: 94.8,
				LastHeartbeatAt:        now.Add(-3 * time.Second),
			},
			{
				ProviderID:              "prov_idle_secret",
				State:                   pool.StateReady,
				AdmittedUnifiedMemoryGB: 192,
				AttestationTier:         pool.AttestationTierHardware,
				AdmittedChipNormalized:  "apple m3 ultra",
				LastHeartbeatAt:         now.Add(-2 * time.Second),
			},
			{
				ProviderID:       "prov_fake_nv_mac",
				State:            pool.StateReady,
				RAMGB:            8,
				AttestationTier:  pool.AttestationTierSelfSigned,
				HardwareCapacity: &pool.ProviderHardwareCapacity{Chip: "NVIDIA RTX 4090 24GB"},
			},
			{
				ProviderID:              "prov_inflated_mac",
				State:                   pool.StateReady,
				RAMGB:                   128,
				AdmittedUnifiedMemoryGB: 32,
				AttestationTier:         pool.AttestationTierHardware,
				AdmittedChipNormalized:  "apple m4 pro",
			},
			{
				ProviderID:       "prov_unverified_nv",
				State:            pool.StateReady,
				RAMGB:            64,
				RuntimeSource:    "llamacpp_loopback",
				HardwareCapacity: &pool.ProviderHardwareCapacity{Chip: "NVIDIA RTX 4090 24GB"},
			},
			{
				ProviderID:    "prov_small_gpu",
				State:         pool.StateReady,
				RAMGB:         64,
				RuntimeSource: "llamacpp_loopback",
			},
		},
	}

	var warnings []string
	payload, err := Compute(context.Background(), Config{
		ReadDB:      readDB,
		SlotWriteDB: writeDB,
		HardwarePG:  pgHW,
		LivePool:    poolSnap,
		SeasonStart: seasonStart,
		Now:         func() time.Time { return now },
		OnWarning: func(msg string, err error) {
			warnings = append(warnings, msg+": "+err.Error())
		},
	})
	if err != nil {
		t.Fatalf("Compute: %v", err)
	}
	if len(warnings) > 0 {
		t.Fatalf("unexpected warnings: %v", warnings)
	}

	if payload.Summary.EligibleNodesTotal != 3 || payload.Summary.GenesisSlotsClaimed != 3 {
		t.Fatalf("Eligible=%d Claimed=%d, want 3/3", payload.Summary.EligibleNodesTotal, payload.Summary.GenesisSlotsClaimed)
	}
	if payload.Summary.TokensTotal != 6000 || payload.Summary.USDCEarnedBucket != "<$10" {
		t.Fatalf("TokensTotal=%d USDCEarnedBucket=%q, want 6000 / <$10", payload.Summary.TokensTotal, payload.Summary.USDCEarnedBucket)
	}

	byHandle := map[string]LeaderboardNode{}
	for _, n := range payload.Nodes {
		byHandle[n.Handle] = n
	}

	// Apple opted into exact visibility -> USDCEarned is populated ($1.25) and bucket is "$1-$10".
	apple := byHandle[PseudonymizeNodeHandle("prov_apple_secret")]
	if apple.USDCEarned == nil || *apple.USDCEarned != 1.25 || apple.USDCBucket != "$1-$10" {
		t.Fatalf("expected apple exact USDC=1.25 & bucket=$1-$10, got %+v", apple)
	}
	// NVIDIA did NOT opt into exact visibility -> USDCEarned MUST be nil, USDCBucket = "<$1".
	nv := byHandle[PseudonymizeNodeHandle("prov_nvidia_secret")]
	if nv.USDCEarned != nil || nv.USDCBucket != "<$1" || nv.GenesisPoints != 3.06 {
		t.Fatalf("expected nvidia bucketed-only USDC (<$1, nil exact), got %+v", nv)
	}

	// Privacy scan: zero internal IDs, hostnames, emails, wallets, or IPs.
	raw, err := json.Marshal(payload)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	text := string(raw)
	for _, f := range []string{
		"prov_apple_secret", "prov_nvidia_secret", "prov_idle_secret", "prov_fake_nv_mac",
		"Sample-Private-Studio", "Sample-Studio", "192.0.2.99", "198.51.100.5",
		".local", "0x1111", "0x9999", "acct_real_buyer", "macprovider",
	} {
		if strings.Contains(text, f) {
			t.Fatalf("public payload leaked %q: %s", f, text)
		}
	}
	if regexp.MustCompile(`\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b`).MatchString(text) {
		t.Fatalf("public payload matched IPv4: %s", text)
	}
}

func TestPermanentSlotsOfflineRetentionAndRevocation(t *testing.T) {
	now := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	readDB, writeDB := setupTestDB(t)
	pgHW := setupTestPGHardwareDB(t)

	allProviders := make([]pool.Provider, 0, 105)
	for i := 1; i <= 105; i++ {
		pid := "node_" + string(rune('a'+(i/26))) + string(rune('a'+(i%26))) + "_" + time.Date(2026, 12, 1, 0, 0, i, 0, time.UTC).Format("150405")
		created := time.Date(2026, 12, 1, 0, 0, i, 0, time.UTC).Format(time.RFC3339)
		if _, err := writeDB.Exec(`INSERT INTO provider_tokens (id, token_hash, token_prefix, provider_id, created_at) VALUES (?, ?, 'p', ?, ?)`, pid, pid, pid, created); err != nil {
			t.Fatalf("insert token %d: %v", i, err)
		}
		if _, err := pgHW.Exec(`INSERT INTO provider_hardware_profiles (provider_id, chip_normalized, unified_memory_gb, verified) VALUES (?, 'apple m4 max', 64, TRUE)`, pid); err != nil {
			t.Fatalf("insert pg hw %d: %v", i, err)
		}
		allProviders = append(allProviders, pool.Provider{
			ProviderID:              pid,
			State:                   pool.StateReady,
			AdmittedUnifiedMemoryGB: 64,
			AttestationTier:         pool.AttestationTierHardware,
			AdmittedChipNormalized:  "apple m4 max",
		})
	}

	// Pass 1: all 105 online -> slots 1..100 claimed.
	first, err := Compute(context.Background(), Config{
		ReadDB:      readDB,
		SlotWriteDB: writeDB,
		HardwarePG:  pgHW,
		LivePool:    &stubPool{providers: allProviders},
		Now:         func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("pass 1: %v", err)
	}
	if first.Summary.GenesisSlotsClaimed != 100 || first.Summary.EligibleNodesTotal != 105 {
		t.Fatalf("pass 1 claimed=%d eligible=%d, want 100/105", first.Summary.GenesisSlotsClaimed, first.Summary.EligibleNodesTotal)
	}

	slot1PID := allProviders[0].ProviderID
	slot2PID := allProviders[1].ProviderID
	slot3PID := allProviders[2].ProviderID
	slot4PID := allProviders[3].ProviderID
	node101PID := allProviders[100].ProviderID

	// Pass 2:
	// - slot #1 goes offline (valid token & verified hw) -> MUST STAY at slot 1!
	// - slot #2 token is revoked -> MUST BE REMOVED!
	// - slot #3 hardware verified flag flipped to FALSE -> MUST BE REMOVED!
	// - slot #4 explicitly revoked via RevokeSlot -> MUST BE REMOVED!
	// - node #101 MUST NOT steal any slot!
	if _, err := writeDB.Exec(`UPDATE provider_tokens SET revoked_at = ? WHERE provider_id = ?`, now.Format(time.RFC3339), slot2PID); err != nil {
		t.Fatalf("revoke token: %v", err)
	}
	if _, err := pgHW.Exec(`UPDATE provider_hardware_profiles SET verified = FALSE WHERE provider_id = ?`, slot3PID); err != nil {
		t.Fatalf("revoke pg hw: %v", err)
	}
	if err := RevokeSlot(context.Background(), writeDB, slot4PID, "fraudulent_hardware", now); err != nil {
		t.Fatalf("RevokeSlot: %v", err)
	}
	// Trigger must still block DELETE and non-revocation UPDATE (reassignment).
	if _, err := writeDB.Exec(`DELETE FROM genesis_season1_slots WHERE slot = 1`); err == nil {
		t.Fatal("expected DELETE on genesis_season1_slots to abort")
	}
	if _, err := writeDB.Exec(`UPDATE genesis_season1_slots SET provider_id = 'hijack' WHERE slot = 1`); err == nil {
		t.Fatal("expected reassignment UPDATE on genesis_season1_slots to abort")
	}

	second, err := Compute(context.Background(), Config{
		ReadDB:      readDB,
		SlotWriteDB: writeDB,
		HardwarePG:  pgHW,
		LivePool:    &stubPool{providers: allProviders[1:]}, // slot #1 offline
		Now:         func() time.Time { return now.Add(time.Minute) },
	})
	if err != nil {
		t.Fatalf("pass 2: %v", err)
	}

	byHandle := map[string]LeaderboardNode{}
	for _, n := range second.Nodes {
		byHandle[n.Handle] = n
	}
	if s1, ok := byHandle[PseudonymizeNodeHandle(slot1PID)]; !ok || s1.GenesisSlot != 1 || s1.Multiplier != 2 || s1.Online {
		t.Fatalf("offline active slot #1 must retain slot 1 & 2x badge: %+v", s1)
	}
	for _, revokedPID := range []string{slot2PID, slot3PID, slot4PID} {
		if _, found := byHandle[PseudonymizeNodeHandle(revokedPID)]; found {
			t.Fatalf("revoked node %s must NOT appear on public leaderboard", revokedPID)
		}
	}
	if n101, ok := byHandle[PseudonymizeNodeHandle(node101PID)]; ok && n101.GenesisSlot != 0 {
		t.Fatalf("node #101 must NOT steal a revoked or offline slot: %+v", n101)
	}
}

func TestStatsMuxGenesisLeaderboardNoCachePoisoningAndRateLimit(t *testing.T) {
	now := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	pgHW := setupTestPGHardwareDB(t)
	_, _ = pgHW.Exec(`INSERT INTO provider_hardware_profiles (provider_id, chip_normalized, unified_memory_gb, verified) VALUES ('p-nv', 'nvidia rtx 4090', 24, TRUE)`)

	svc := NewService(Config{
		Now:        func() time.Time { return now },
		HardwarePG: pgHW,
		LivePool: &stubPool{providers: []pool.Provider{
			{
				ProviderID:              "p-apple",
				State:                   pool.StateReady,
				AdmittedUnifiedMemoryGB: 128,
				AttestationTier:         pool.AttestationTierHardware,
				AdmittedChipNormalized:  "apple m4 max",
			},
			{
				ProviderID:    "p-nv",
				State:         pool.StateReady,
				RuntimeSource: "vllm_loopback",
			},
		}},
	})

	// 1. Disabled (not wired) -> 404 via stats.Mux.
	disabledMux := stats.NewMux(nil, stats.CORSConfig{}, "", "", []string{"127.0.0.1/32"}, zerolog.Nop()).Handler()
	rec404 := httptest.NewRecorder()
	disabledMux.ServeHTTP(rec404, httptest.NewRequest(http.MethodGet, "/v1/stats/genesis-leaderboard", nil))
	if rec404.Code != http.StatusNotFound {
		t.Fatalf("disabled status = %d, want 404", rec404.Code)
	}

	// 2. Enabled inside stats.Mux -> before initial background Refresh, returns 503 no-store without DB work on GET.
	mux := stats.NewMux(nil, stats.CORSConfig{}, "", "", []string{"127.0.0.1/32"}, zerolog.Nop()).
		WithGenesisLeaderboard(svc.SnapshotForStats).Handler()

	rec503 := httptest.NewRecorder()
	mux.ServeHTTP(rec503, httptest.NewRequest(http.MethodGet, "/v1/stats/genesis-leaderboard", nil))
	if rec503.Code != http.StatusServiceUnavailable {
		t.Fatalf("pre-refresh status = %d, want 503", rec503.Code)
	}

	// Run background Refresh, then verify GET serves from memory, ignores query params, and isolates client IPs.
	if err := svc.Refresh(context.Background()); err != nil {
		t.Fatalf("svc.Refresh: %v", err)
	}

	reqPoison := httptest.NewRequest(http.MethodGet, "/v1/stats/genesis-leaderboard?limit=1&hardware=nvidia", nil)
	reqPoison.RemoteAddr = "127.0.0.1:41234"
	reqPoison.Header.Set("X-Forwarded-For", "198.51.100.10")
	recPoison := httptest.NewRecorder()
	mux.ServeHTTP(recPoison, reqPoison)
	if recPoison.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", recPoison.Code)
	}
	var got LeaderboardPayload
	if err := json.Unmarshal(recPoison.Body.Bytes(), &got); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if len(got.Nodes) != 2 {
		t.Fatalf("expected canonical 2 nodes (query params ignored so cache cannot be poisoned), got %d", len(got.Nodes))
	}

	// Exhaust 60 rpm limit for client A (1 already used above).
	for i := 1; i < 60; i++ {
		req := httptest.NewRequest(http.MethodGet, "/v1/stats/genesis-leaderboard", nil)
		req.RemoteAddr = "127.0.0.1:41234"
		req.Header.Set("X-Forwarded-For", "198.51.100.10")
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("client A req %d = %d, want 200", i, rec.Code)
		}
	}
	reqA61 := httptest.NewRequest(http.MethodGet, "/v1/stats/genesis-leaderboard", nil)
	reqA61.RemoteAddr = "127.0.0.1:41234"
	reqA61.Header.Set("X-Forwarded-For", "198.51.100.10")
	recA61 := httptest.NewRecorder()
	mux.ServeHTTP(recA61, reqA61)
	if recA61.Code != http.StatusTooManyRequests {
		t.Fatalf("client A 61st req = %d, want 429", recA61.Code)
	}

	// Client B behind SAME loopback proxy still gets 200 OK.
	reqB := httptest.NewRequest(http.MethodGet, "/v1/stats/genesis-leaderboard", nil)
	reqB.RemoteAddr = "127.0.0.1:41235"
	reqB.Header.Set("X-Forwarded-For", "198.51.100.20")
	recB := httptest.NewRecorder()
	mux.ServeHTTP(recB, reqB)
	if recB.Code != http.StatusOK {
		t.Fatalf("client B behind same loopback proxy = %d, want 200", recB.Code)
	}
}

func TestStatsMuxGenesisErrorNoStoreAndBackoff(t *testing.T) {
	var calls atomic.Int32
	mux := stats.NewMux(nil, stats.CORSConfig{}, "", "", nil, zerolog.Nop()).
		WithGenesisLeaderboard(func(ctx context.Context) (any, time.Time, error) {
			calls.Add(1)
			return nil, time.Time{}, errors.New("db unavailable")
		}).Handler()

	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/v1/stats/genesis-leaderboard", nil))
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("error status = %d, want 503", rec.Code)
	}
	if cc := rec.Header().Get("Cache-Control"); cc != "no-store" {
		t.Fatalf("error Cache-Control = %q, want no-store", cc)
	}
}

func TestPostgresHardwareErrorSurfacesWarning(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "broken_pg.db")
	brokenPG, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	t.Cleanup(func() { _ = brokenPG.Close() })

	var gotWarning string
	_, err = Compute(context.Background(), Config{
		HardwarePG: brokenPG,
		OnWarning: func(msg string, err error) {
			gotWarning = msg + ": " + err.Error()
		},
	})
	if err != nil {
		t.Fatalf("Compute should degrade gracefully with warning, got err: %v", err)
	}
	if gotWarning == "" {
		t.Fatal("expected OnWarning to be invoked when Postgres hardware read fails")
	}
}
