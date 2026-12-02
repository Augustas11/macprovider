package billing

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/augstar/macprovider-coordinator/internal/session"
	_ "modernc.org/sqlite"
)

func TestCustomPriceStoreAndHTTP_AsymmetricNoticeAndAuth(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "custom_prices.sqlite")
	authStore, err := auth.OpenStore(dbPath)
	if err != nil {
		t.Fatalf("auth.OpenStore: %v", err)
	}
	defer authStore.Close()

	priceStore, err := NewCustomPriceStore(authStore.DB())
	if err != nil {
		t.Fatalf("NewCustomPriceStore: %v", err)
	}

	ctx := context.Background()
	now := time.Date(2026, 12, 3, 1, 0, 0, 0, time.UTC)

	// 1. Store-level asymmetric notice lifecycle
	initial := CustomPriceQuote{PromptPerMillionMicros: 500_000, CachedPerMillionMicros: 100_000, CompletionPerMillionMicros: 1_000_000}
	rec1, err := priceStore.UpsertCustomPrice(ctx, "studio-1", "custom/model-a", initial, now)
	if err != nil || !rec1.AppliedImmediately || rec1.NoticeRequired {
		t.Fatalf("initial upsert = %+v, err=%v", rec1, err)
	}

	// Price cut applies immediately
	cut := CustomPriceQuote{PromptPerMillionMicros: 400_000, CachedPerMillionMicros: 80_000, CompletionPerMillionMicros: 800_000}
	recCut, err := priceStore.UpsertCustomPrice(ctx, "studio-1", "custom/model-a", cut, now.Add(time.Minute))
	if err != nil || !recCut.AppliedImmediately || recCut.NoticeRequired || recCut.Active != cut {
		t.Fatalf("cut upsert = %+v, err=%v", recCut, err)
	}

	// Price increase schedules 24h notice
	hike := CustomPriceQuote{PromptPerMillionMicros: 600_000, CachedPerMillionMicros: 80_000, CompletionPerMillionMicros: 800_000}
	hikeAt := now.Add(2 * time.Minute)
	recHike, err := priceStore.UpsertCustomPrice(ctx, "studio-1", "custom/model-a", hike, hikeAt)
	if err != nil || recHike.AppliedImmediately || !recHike.NoticeRequired || recHike.Active != cut || recHike.Pending == nil || *recHike.Pending != hike {
		t.Fatalf("hike upsert = %+v, err=%v", recHike, err)
	}

	// Before 24h: still active=cut, pending=hike
	listedBefore, err := priceStore.ListCustomPrices(ctx, "studio-1", hikeAt.Add(23*time.Hour))
	if err != nil || len(listedBefore) != 1 || listedBefore[0].Active != cut || !listedBefore[0].NoticeRequired {
		t.Fatalf("list before 24h = %+v, err=%v", listedBefore, err)
	}

	// At 24h: automatically promotes to hike
	listedAfter, err := priceStore.ListCustomPrices(ctx, "studio-1", hikeAt.Add(24*time.Hour))
	if err != nil || len(listedAfter) != 1 || listedAfter[0].Active != hike || listedAfter[0].NoticeRequired {
		t.Fatalf("list after 24h = %+v, err=%v", listedAfter, err)
	}

	// 2. HTTP handler auth & scope enforcement
	if err := authStore.UpsertGitHubIdentity(ctx, 42, "owner", now); err != nil {
		t.Fatalf("UpsertGitHubIdentity: %v", err)
	}
	if _, err := authStore.DB().Exec(`INSERT INTO provider_ownership (provider_id, github_user_id, claimed_at) VALUES ('studio-1', 42, '2026-12-01T00:00:00Z')`); err != nil {
		t.Fatalf("seed ownership: %v", err)
	}
	ownerSess, err := authStore.CreateMPSession(ctx, 42, sql.NullString{}, time.Now().UTC())
	if err != nil {
		t.Fatalf("CreateMPSession: %v", err)
	}
	_, hostToken, err := authStore.MintScopedProviderToken(ctx, "studio-1", "studio-1", auth.TokenScopeProviderHost)
	if err != nil {
		t.Fatalf("MintScopedProviderToken: %v", err)
	}

	mux := http.NewServeMux()
	mux.Handle("GET /v1/custom-prices", NewCustomPricesListHandler(priceStore))
	mux.Handle("GET /v1/providers/{provider_id}/custom-price", NewProviderCustomPriceHandler(priceStore, authStore))
	mux.Handle("PUT /v1/providers/{provider_id}/custom-price", NewProviderCustomPriceHandler(priceStore, authStore))

	putBody := `{"model_id":"custom/model-b","prompt_per_million_micros":300000,"cached_per_million_micros":50000,"completion_per_million_micros":600000}`

	// provider_host token rejected with 403 token_scope_insufficient
	reqHost := httptest.NewRequest(http.MethodPut, "/v1/providers/studio-1/custom-price", bytes.NewBufferString(putBody))
	reqHost.Header.Set("Authorization", "Bearer "+hostToken)
	reqHost.Header.Set("Content-Type", "application/json")
	recHost := httptest.NewRecorder()
	mux.ServeHTTP(recHost, reqHost)
	if recHost.Code != http.StatusForbidden {
		t.Fatalf("provider_host PUT status = %d, want 403 (%s)", recHost.Code, recHost.Body.String())
	}

	// Cookie auth with CSRF headers succeeds for owner
	reqOwner := httptest.NewRequest(http.MethodPut, "/v1/providers/studio-1/custom-price", bytes.NewBufferString(putBody))
	reqOwner.AddCookie(&http.Cookie{Name: session.Name, Value: ownerSess})
	reqOwner.Header.Set("Content-Type", "application/json")
	reqOwner.Header.Set("Sec-Fetch-Site", "same-origin")
	recOwner := httptest.NewRecorder()
	mux.ServeHTTP(recOwner, reqOwner)
	if recOwner.Code != http.StatusOK {
		t.Fatalf("owner PUT status = %d, want 200 (%s)", recOwner.Code, recOwner.Body.String())
	}

	// Public GET /v1/custom-prices returns both models
	recList := httptest.NewRecorder()
	mux.ServeHTTP(recList, httptest.NewRequest(http.MethodGet, "/v1/custom-prices", nil))
	if recList.Code != http.StatusOK {
		t.Fatalf("GET /v1/custom-prices status = %d", recList.Code)
	}
	var listResp struct {
		CustomPrices []CustomPriceRecord `json:"custom_prices"`
	}
	if err := json.Unmarshal(recList.Body.Bytes(), &listResp); err != nil || len(listResp.CustomPrices) != 2 {
		t.Fatalf("GET /v1/custom-prices body = %s, err=%v", recList.Body.String(), err)
	}
	_ = sql.ErrNoRows
}
