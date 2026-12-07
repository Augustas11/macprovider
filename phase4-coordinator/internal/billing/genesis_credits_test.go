package billing

import (
	"context"
	"database/sql"
	"path/filepath"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/requestlog"
	_ "modernc.org/sqlite"
)

func setupRealGenesisBillingDB(t *testing.T) (*sql.DB, *sql.DB) {
	t.Helper()
	dbPath := filepath.Join(t.TempDir(), "real_genesis.db")
	reqStore, err := requestlog.OpenStore(dbPath)
	if err != nil {
		t.Fatalf("open requestlog store: %v", err)
	}
	t.Cleanup(func() { _ = reqStore.Close() })

	if _, err := NewStore(reqStore.DB()); err != nil {
		t.Fatalf("init billing store: %v", err)
	}

	// Auth & payout address tables live in the same coordinator SQLite DB.
	extra := []string{
		`CREATE TABLE IF NOT EXISTS provider_ownership (provider_id TEXT PRIMARY KEY, github_user_id INTEGER NOT NULL, claimed_at TEXT NOT NULL);`,
		`CREATE TABLE IF NOT EXISTS provider_payout_addresses (provider_id TEXT NOT NULL, chain TEXT NOT NULL, address TEXT NOT NULL, UNIQUE(provider_id, chain));`,
		`CREATE TABLE IF NOT EXISTS referral_issuers (issuer_id TEXT PRIMARY KEY, code_type TEXT NOT NULL, provider_id TEXT, revoked_at TEXT);`,
		`CREATE TABLE IF NOT EXISTS referral_redemptions (campaign TEXT NOT NULL, provider_id TEXT NOT NULL, issuer_id TEXT NOT NULL, PRIMARY KEY(campaign, provider_id));`,
	}
	for _, stmt := range extra {
		if _, err := reqStore.DB().Exec(stmt); err != nil {
			t.Fatalf("extra schema: %v", err)
		}
	}

	readStore, err := requestlog.OpenStoreReadOnly(dbPath)
	if err != nil {
		t.Fatalf("open read-only store: %v", err)
	}
	t.Cleanup(func() { _ = readStore.Close() })
	return readStore.DB(), reqStore.DB()
}

func TestQueryGenesisPaidCredits_RealSchemaNullTokensAndAntiSpoof(t *testing.T) {
	readDB, writeDB := setupRealGenesisBillingDB(t)
	ctx := context.Background()
	seasonStart := time.Date(2026, 12, 7, 0, 0, 0, 0, time.UTC)

	// Seed real schema rows:
	// 1. Mid-stream disconnect paid row with NULL prompt_tokens & NULL completion_tokens
	//    and estimated_completion_tokens = 420 -> MUST NOT error and MUST count 420 tokens.
	// 2. Cross-account routed_billing_charges spoof:
	//    Account C pays routed call with request_id='req-spoof-k';
	//    Account B sends FREE request with external_request_id='req-spoof-k' -> MUST earn 0!
	// 3. Referral-cluster self-dealing:
	//    Buyer acct_cluster has github_user_id=500 owning prov_owner;
	//    prov_owner referred prov_referred -> serving acct_cluster on prov_referred MUST earn 0!
	_, err := writeDB.Exec(`
INSERT INTO provider_ownership (provider_id, github_user_id, claimed_at) VALUES
  ('prov_owner', 500, '2026-12-01T00:00:00Z');
INSERT INTO referral_issuers (issuer_id, code_type, provider_id) VALUES
  ('iss-owner', 'P', 'prov_owner');
INSERT INTO referral_redemptions (campaign, provider_id, issuer_id) VALUES
  ('s1', 'prov_referred', 'iss-owner');
INSERT INTO allowance_refresh_runs (day, budget_credits, credits_per_malibu, per_account_cap_credits, stake_source, total_stake_units, total_raw_credits, total_granted_credits, scale_ppm, account_count, created_at_utc) VALUES
  ('2026-12-07', 1000000, 1000, 250000, 'test', 1000, 1000, 1000, 1000000, 1, '2026-12-07T00:00:00Z');
INSERT INTO allowance_grants (account_id, day, github_user_id, stake_units, raw_credits, granted_credits, created_at_utc) VALUES
  ('acct_cluster', '2026-12-07', 500, 1000, 1000, 1000, '2026-12-07T00:00:00Z');

INSERT INTO request_log (ts_utc, request_id, attempt_n, external_request_id, account_id, model, latency_ms, routing_ms, status, stream) VALUES
  ('2026-12-07T10:00:00Z', 'req-null-tok', 0, 'ext-null-tok', 'acct_buyer_ok', 'qwen3-32b', 100, 5, 200, 1),
  ('2026-12-07T10:00:10Z', 'req-inflated-tok', 0, 'ext-inflated-tok', 'acct_buyer_ok', 'qwen3-32b', 100, 5, 200, 0),
  ('2026-12-07T10:01:00Z', 'req-free-b', 0, 'req-spoof-k', 'acct_free_b', 'qwen3-32b', 100, 5, 200, 0),
  ('2026-12-07T10:02:00Z', 'req-cluster', 0, 'ext-cluster', 'acct_cluster', 'qwen3-32b', 100, 5, 200, 0);

INSERT INTO prepaid_holds (account_id, request_id, model, bound_credits, after_credit_id, status, open_attempts, charged_credits, created_at_utc, process_epoch) VALUES
  ('acct_buyer_ok', 'ext-null-tok', 'qwen3-32b', 500000, 0, 'charged', 0, 200000, '2026-12-07T10:00:00Z', 'ep1'),
  ('acct_buyer_ok', 'ext-inflated-tok', 'qwen3-32b', 500000, 0, 'charged', 0, 30, '2026-12-07T10:00:10Z', 'ep1'),
  ('acct_cluster', 'ext-cluster', 'qwen3-32b', 500000, 0, 'charged', 0, 200000, '2026-12-07T10:02:00Z', 'ep1');

INSERT INTO routed_billing_charges (hold_id, request_id, account_id, model, normalized_model, funding, day, prompt_tokens, completion_tokens, cached_prompt_tokens, prompt_rate_per_mtok, completion_rate_per_mtok, global_multiplier_ppm, provider_share_bps, gross_credits, provider_credits, operator_credits, settle_reason, charged_at) VALUES
  ('hold-c', 'req-spoof-k', 'acct_paid_c', 'qwen3-32b', 'qwen3-32b', 'prepaid', '2026-12-07', 10, 10, 0, 100, 100, 1000000, 0, 100, 0, 100, 'completed', '2026-12-07T10:00:30Z');

INSERT INTO ledger_request_credits (request_id, attempt_n, provider_id, ts_utc, model, status, stream, prompt_tokens, charged_prompt_tokens, completion_tokens, estimated_completion_tokens, usage_source, prompt_rate_per_mtok, completion_rate_per_mtok, global_multiplier_ppm, gross_credits, provider_share_bps, provider_credits, fault_flag, quarantined, settlement_policy_mode, created_at_utc) VALUES
  ('req-null-tok', 0, 'prov_good', '2026-12-07T10:00:00Z', 'qwen3-32b', 200, 1, NULL, NULL, NULL, 420, 'byte_estimated', 1000, 2000, 1000000, 250000, 8000, 200000, 'none', 0, 'legacy', '2026-12-07T10:00:01Z'),
  ('req-inflated-tok', 0, 'prov_capped', '2026-12-07T10:00:10Z', 'qwen3-32b', 200, 0, 5000, 100, 1000000, 20, 'provider_reported', 1000, 2000, 1000000, 30, 8000, 24, 'none', 0, 'legacy', '2026-12-07T10:00:11Z'),
  ('req-free-b', 0, 'prov_attacker', '2026-12-07T10:01:00Z', 'qwen3-32b', 200, 0, 1000, 1000, 1000, NULL, 'provider_reported', 1000, 2000, 1000000, 250000, 8000, 200000, 'none', 0, 'legacy', '2026-12-07T10:01:01Z'),
  ('req-cluster', 0, 'prov_referred', '2026-12-07T10:02:00Z', 'qwen3-32b', 200, 0, 1000, 1000, 1000, NULL, 'provider_reported', 1000, 2000, 1000000, 250000, 8000, 200000, 'none', 0, 'legacy', '2026-12-07T10:02:01Z');
`)
	if err != nil {
		t.Fatalf("seed real schema: %v", err)
	}

	rows, err := QueryGenesisPaidCredits(ctx, readDB, seasonStart)
	if err != nil {
		t.Fatalf("QueryGenesisPaidCredits failed on NULL tokens: %v", err)
	}
	if len(rows) != 2 {
		t.Fatalf("got %d rows (%+v), want 2 (prov_good + prov_capped; spoofed routed charge & referral cluster must be excluded)", len(rows), rows)
	}
	byProv := map[string]GenesisPaidCreditRow{}
	for _, r := range rows {
		byProv[r.ProviderID] = r
	}
	if r := byProv["prov_good"]; r.PromptTokens != 0 || r.CompletionTokens != 420 || r.ProviderCredits != 200000 {
		t.Fatalf("unexpected prov_good row: %+v", r)
	}
	if r := byProv["prov_capped"]; r.PromptTokens != 100 || r.CompletionTokens != 20 || r.ProviderCredits != 24 {
		t.Fatalf("expected billed tokens (prompt=100, completion=20), got %+v", r)
	}

	// Cancelled context must return error, never a truncated/empty success slice.
	cancelledCtx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := QueryGenesisPaidCredits(cancelledCtx, readDB, seasonStart); err == nil {
		t.Fatal("expected cancelled context to return error")
	}
}

func TestQueryGenesisPaidCredits_FailsClosedWhenSelfDealTablesMissing(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "missing_selfdeal.db")
	reqStore, err := requestlog.OpenStore(dbPath)
	if err != nil {
		t.Fatalf("open requestlog: %v", err)
	}
	t.Cleanup(func() { _ = reqStore.Close() })
	if _, err := NewStore(reqStore.DB()); err != nil {
		t.Fatalf("init billing: %v", err)
	}
	// Do NOT create provider_ownership / provider_payout_addresses / referral tables.
	rows, err := QueryGenesisPaidCredits(context.Background(), reqStore.DB(), time.Time{})
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	if len(rows) != 0 {
		t.Fatalf("expected 0 rows (fail closed when self-deal tables missing), got %d", len(rows))
	}
}
