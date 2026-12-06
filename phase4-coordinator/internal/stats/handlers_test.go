package stats

import (
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/stats/store"
	_ "modernc.org/sqlite"
)

func TestProviderBoundKeyCannotUseBroadPartnerLeaderboard(t *testing.T) {
	h := &Handler{Now: func() time.Time { return time.Unix(1_700_000_000, 0).UTC() }}
	req := httptest.NewRequest(http.MethodGet, "/v1/stats/leaderboard", nil)
	req = req.WithContext(withPartnerProjectionContext(req.Context()))
	rec := httptest.NewRecorder()

	h.handleLeaderboard(rec, req, authResult{
		projection: "partner",
		matchedKey: &store.PartnerKey{
			ID:         17,
			ProviderID: sql.NullString{String: "p_provider_bound", Valid: true},
		},
	})

	if rec.Code != http.StatusForbidden {
		t.Fatalf("status=%d want 403 body=%s", rec.Code, rec.Body.String())
	}
	if got := rec.Header().Get("Cache-Control"); got != "no-store" {
		t.Fatalf("Cache-Control=%q want no-store on error", got)
	}
	if got := rec.Header().Get("Vary"); got != "Accept-Encoding, Origin, Authorization" {
		t.Fatalf("Vary=%q want partner vary row", got)
	}
}

func TestProviderNoRowUsesFreshComponentSnapshot(t *testing.T) {
	now := time.Unix(1_700_000_000, 0).UTC()
	h := providerNoRowHandler(t, now)
	if _, err := h.Store.DB().Exec(`
        INSERT INTO stats_idle_prewarm_events (recorded_at, provider_id, event, reason) VALUES
            (?, 'p_empty', 'idle_prewarm_fired', NULL),
            (?, 'p_empty', 'idle_prewarm_skipped', 'not_idle_yet'),
            (?, 'p_other', 'idle_prewarm_failed', NULL)
    `, time.Now().UTC(), time.Now().UTC(), time.Now().UTC()); err != nil {
		t.Fatalf("seed idle prewarm events: %v", err)
	}
	req := httptest.NewRequest(http.MethodGet, "/v1/stats/provider/p_empty?window=30d", nil)
	rec := httptest.NewRecorder()

	h.handleProvider(rec, req, authResult{
		projection:    "partner",
		originPresent: true,
		originValue:   "https://console.malibu.tech",
		matchedKey: &store.PartnerKey{
			ID:         17,
			ProviderID: sql.NullString{String: "p_empty", Valid: true},
		},
	})

	if rec.Code != http.StatusOK {
		t.Fatalf("status=%d want 200 body=%s", rec.Code, rec.Body.String())
	}
	var resp providerStatsResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode response: %v", err)
	}
	if resp.ProviderID != "p_empty" || resp.Row.Tokens != 0 || resp.Row.Jobs != 0 || resp.Row.EarningsBucket != "-" {
		t.Fatalf("zero provider response = %+v", resp)
	}
	if resp.IdlePrewarm.EventsLast1h["idle_prewarm_fired"] != 1 ||
		resp.IdlePrewarm.EventsLast1h["idle_prewarm_skipped"] != 1 ||
		resp.IdlePrewarm.SkipsByReasonLast1h["not_idle_yet"] != 1 {
		t.Fatalf("idle_prewarm = %+v, want provider-bound last-hour counts", resp.IdlePrewarm)
	}
}

func TestProviderIdlePrewarmFailureReturnsEmptyOptionalBlock(t *testing.T) {
	now := time.Unix(1_700_000_000, 0).UTC()
	h := providerNoRowHandler(t, now)
	if _, err := h.Store.DB().Exec(`DROP TABLE stats_idle_prewarm_events`); err != nil {
		t.Fatalf("drop optional idle prewarm table: %v", err)
	}
	req := httptest.NewRequest(http.MethodGet, "/v1/stats/provider/p_empty?window=30d", nil)
	rec := httptest.NewRecorder()

	h.handleProvider(rec, req, authResult{
		projection:    "partner",
		originPresent: true,
		originValue:   "https://console.malibu.tech",
		matchedKey: &store.PartnerKey{
			ID:         17,
			ProviderID: sql.NullString{String: "p_empty", Valid: true},
		},
	})

	if rec.Code != http.StatusOK {
		t.Fatalf("status=%d want 200 body=%s", rec.Code, rec.Body.String())
	}
	var resp providerStatsResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode response: %v", err)
	}
	if len(resp.IdlePrewarm.EventsLast1h) != 0 || len(resp.IdlePrewarm.SkipsByReasonLast1h) != 0 {
		t.Fatalf("idle_prewarm = %+v, want empty optional block on read failure", resp.IdlePrewarm)
	}
}

func TestProviderIdlePrewarmReadIsBounded(t *testing.T) {
	now := time.Unix(1_700_000_000, 0).UTC()
	h := providerNoRowHandler(t, now)
	started := make(chan struct{})
	h.idlePrewarmRead = func(ctx context.Context, _ string) (store.ProviderIdlePrewarmSummary, error) {
		close(started)
		<-ctx.Done()
		return store.ProviderIdlePrewarmSummary{}, ctx.Err()
	}
	req := httptest.NewRequest(http.MethodGet, "/v1/stats/provider/p_empty?window=30d", nil)
	rec := httptest.NewRecorder()
	start := time.Now()

	h.handleProvider(rec, req, authResult{
		projection:    "partner",
		originPresent: true,
		originValue:   "https://console.malibu.tech",
		matchedKey: &store.PartnerKey{
			ID:         17,
			ProviderID: sql.NullString{String: "p_empty", Valid: true},
		},
	})
	elapsed := time.Since(start)

	if rec.Code != http.StatusOK {
		t.Fatalf("status=%d want 200 body=%s", rec.Code, rec.Body.String())
	}
	if elapsed > time.Second {
		t.Fatalf("blocking idle prewarm read held provider stats endpoint for %s", elapsed)
	}
	select {
	case <-started:
	default:
		t.Fatal("idle prewarm reader was not called")
	}
	var resp providerStatsResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode response: %v", err)
	}
	if len(resp.IdlePrewarm.EventsLast1h) != 0 || len(resp.IdlePrewarm.SkipsByReasonLast1h) != 0 {
		t.Fatalf("idle_prewarm = %+v, want empty optional block on timeout", resp.IdlePrewarm)
	}
}

func TestProviderNoRowReturnsStaleWhenComponentStale(t *testing.T) {
	now := time.Unix(1_700_000_000, 0).UTC()
	h := providerNoRowHandler(t, now.Add(-40*24*time.Hour))
	idleCalled := false
	h.idlePrewarmRead = func(context.Context, string) (store.ProviderIdlePrewarmSummary, error) {
		idleCalled = true
		return store.ProviderIdlePrewarmSummary{}, nil
	}
	req := httptest.NewRequest(http.MethodGet, "/v1/stats/provider/p_empty?window=30d", nil)
	rec := httptest.NewRecorder()

	h.handleProvider(rec, req, authResult{
		projection: "partner",
		matchedKey: &store.PartnerKey{
			ID:         17,
			ProviderID: sql.NullString{String: "p_empty", Valid: true},
		},
	})

	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("status=%d want 503 body=%s", rec.Code, rec.Body.String())
	}
	if idleCalled {
		t.Fatal("stale provider stats response read optional idle prewarm telemetry")
	}
}

func providerNoRowHandler(t *testing.T, generatedAt time.Time) *Handler {
	t.Helper()
	db, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	stmts := []string{
		`CREATE TABLE stats_leaderboard_30d (
            provider_id TEXT PRIMARY KEY,
            pseudonym TEXT,
            generated_at TIMESTAMP,
            rank_earnings INTEGER,
            rank_tokens INTEGER,
            rank_jobs INTEGER,
            earnings_usd TEXT,
            earnings_work_usd TEXT,
            earnings_rewards_usd TEXT,
            earnings_bucket TEXT,
            tokens INTEGER,
            jobs INTEGER,
            first_seen_at TIMESTAMP NULL,
            last_seen_at TIMESTAMP NULL
        )`,
		`CREATE TABLE provider_visibility (
            provider_id TEXT PRIMARY KEY,
            mode TEXT,
            blocked_from_partner_projection BOOLEAN
        )`,
		`CREATE TABLE stats_components_health (
            component TEXT PRIMARY KEY,
            generated_at TIMESTAMP
        )`,
		`CREATE TABLE stats_idle_prewarm_events (
            recorded_at TIMESTAMP,
            provider_id TEXT,
            event TEXT,
            reason TEXT
        )`,
		`INSERT INTO stats_components_health (component, generated_at) VALUES ('leaderboard_30d', ?)`,
	}
	for i, stmt := range stmts {
		if i == len(stmts)-1 {
			if _, err := db.Exec(stmt, generatedAt); err != nil {
				t.Fatalf("exec fixture stmt %d: %v", i, err)
			}
			continue
		}
		if _, err := db.Exec(stmt); err != nil {
			t.Fatalf("exec fixture stmt %d: %v", i, err)
		}
	}
	return &Handler{
		Store: store.New(db),
		Now:   func() time.Time { return time.Unix(1_700_000_000, 0).UTC() },
	}
}

func TestOverviewIncludesRoutedCounters(t *testing.T) {
	now := time.Unix(1_700_000_000, 0).UTC()
	db, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	for _, stmt := range []string{
		`CREATE TABLE stats_overview_current (
            singleton BOOLEAN PRIMARY KEY DEFAULT TRUE,
            generated_at TIMESTAMP,
            tokens_in INTEGER,
            tokens_out INTEGER,
            requests INTEGER,
            routed_tokens_in INTEGER,
            routed_tokens_out INTEGER,
            routed_requests INTEGER,
            nodes_online INTEGER,
            nodes_hardware_attested INTEGER,
            bandwidth_gb_per_s INTEGER,
            network_power_kw REAL,
            network_utilization_pct INTEGER,
            gpu_cores_total INTEGER,
            cpu_cores_total INTEGER,
            unified_ram_gb_total INTEGER,
            models_serving INTEGER,
            idle_prewarm_pool_pct_with_b1_active INTEGER,
            idle_prewarm_skips_by_reason_last_1h TEXT
        )`,
		`CREATE TABLE stats_timeseries_rpm_30m (bucket_start TIMESTAMP PRIMARY KEY, requests INTEGER)`,
		`CREATE TABLE stats_timeseries_tpm_30m (bucket_start TIMESTAMP PRIMARY KEY, input_tokens INTEGER, output_tokens INTEGER)`,
		`CREATE TABLE stats_timeseries_daily (day_start TIMESTAMP PRIMARY KEY, requests INTEGER, input_tokens INTEGER, output_tokens INTEGER)`,
	} {
		if _, err := db.Exec(stmt); err != nil {
			t.Fatalf("exec DDL: %v", err)
		}
	}
	if _, err := db.Exec(`
        INSERT INTO stats_overview_current VALUES (
            TRUE, ?, 500, 200, 12, 120, 80, 3,
            10, 8, 1000, 1.5, 20, 64, 32, 512, 4, 50, '{}'
        )`, now); err != nil {
		t.Fatalf("insert overview: %v", err)
	}
	h := &Handler{
		Store: store.New(db),
		Now:   func() time.Time { return now },
	}
	req := httptest.NewRequest(http.MethodGet, "/v1/stats/overview", nil)
	rec := httptest.NewRecorder()
	h.handleOverview(rec, req, authResult{projection: "public"})
	if rec.Code != http.StatusOK {
		t.Fatalf("status=%d want 200 body=%s", rec.Code, rec.Body.String())
	}
	var decoded overviewResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &decoded); err != nil {
		t.Fatalf("unmarshal overview: %v", err)
	}
	if decoded.Network.TokensInTotal != 500 || decoded.Network.TokensOutTotal != 200 || decoded.Network.RequestsTotal != 12 {
		t.Fatalf("unexpected totals: %+v", decoded.Network)
	}
	if decoded.Network.RoutedTokensInTotal != 120 || decoded.Network.RoutedTokensOutTotal != 80 || decoded.Network.RoutedRequestsTotal != 3 {
		t.Fatalf("unexpected routed totals: %+v", decoded.Network)
	}
}
