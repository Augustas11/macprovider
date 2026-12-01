package auth_test

import (
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/auth"
)

func TestOwnerSelfProbeGate_OwnershipAndRateLimit(t *testing.T) {
	store, err := auth.OpenStore(filepath.Join(t.TempDir(), "coordinator.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	ctx := context.Background()
	base := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)

	if err := store.UpsertGitHubIdentity(ctx, 42, "owner", base); err != nil {
		t.Fatal(err)
	}
	if err := store.UpsertGitHubIdentity(ctx, 99, "stranger", base); err != nil {
		t.Fatal(err)
	}
	if _, err := store.DB().ExecContext(ctx, `INSERT INTO provider_ownership (provider_id, github_user_id) VALUES ('studio-1', 42)`); err != nil {
		t.Fatal(err)
	}

	gate := auth.NewOwnerSelfProbeGate(2, time.Hour)

	// 1. Non-owner is denied and must NOT consume owner's rate-limit budget.
	for i := 0; i < 5; i++ {
		dec, err := gate.Authorize(ctx, store, "studio-1", 99, base.Add(time.Duration(i)*time.Second))
		if err != nil || dec.Allowed || dec.Reason != "not_provider_owner" {
			t.Fatalf("stranger attempt %d = (%+v, %v), want not_provider_owner", i, dec, err)
		}
	}

	// 2. Owner succeeds up to window limit (2), with zero-charge/credit/emission invariants.
	for i := 0; i < 2; i++ {
		dec, err := gate.Authorize(ctx, store, "studio-1", 42, base.Add(time.Duration(i)*time.Minute))
		if err != nil || !dec.Allowed || !dec.ZeroCharge || !dec.ZeroCredit || !dec.ZeroEmission {
			t.Fatalf("owner attempt %d = (%+v, %v), want allowed zero-charge/credit/emission", i, dec, err)
		}
	}

	// 3. Third probe within window is rate-limited.
	dec, err := gate.Authorize(ctx, store, "studio-1", 42, base.Add(5*time.Minute))
	if err != nil || dec.Allowed || dec.Reason != "rate_limited" || dec.RetryAfter <= 0 {
		t.Fatalf("third probe = (%+v, %v), want rate_limited with positive RetryAfter", dec, err)
	}

	// 4. After window expires, owner can probe again.
	dec, err = gate.Authorize(ctx, store, "studio-1", 42, base.Add(61*time.Minute))
	if err != nil || !dec.Allowed {
		t.Fatalf("post-window probe = (%+v, %v), want allowed", dec, err)
	}

	// 5. Zero-value gate fails closed without panicking.
	var zeroGate auth.OwnerSelfProbeGate
	if ok, _ := zeroGate.Allow("studio-1", base); ok {
		t.Fatal("zero-value OwnerSelfProbeGate must fail closed")
	}

	// 6. Non-monotonic timestamps (NTP backward jump) still evict expired slots.
	ntpGate := auth.NewOwnerSelfProbeGate(2, time.Hour)
	if ok, _ := ntpGate.Allow("studio-1", base.Add(10*time.Minute)); !ok {
		t.Fatal("expected first NTP probe allowed")
	}
	if ok, _ := ntpGate.Allow("studio-1", base); !ok {
		t.Fatal("expected second (earlier) NTP probe allowed")
	}
	if ok, _ := ntpGate.Allow("studio-1", base.Add(65*time.Minute)); !ok {
		t.Fatal("expected expired earlier timestamp to be pruned despite non-monotonic order")
	}
}

func TestOwnerSelfProbeHandler_HTTP(t *testing.T) {
	store, err := auth.OpenStore(filepath.Join(t.TempDir(), "coordinator.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	ctx := context.Background()
	now := time.Now().UTC()

	if err := store.UpsertGitHubIdentity(ctx, 42, "owner", now); err != nil {
		t.Fatal(err)
	}
	if err := store.UpsertGitHubIdentity(ctx, 99, "stranger", now); err != nil {
		t.Fatal(err)
	}
	if _, err := store.DB().ExecContext(ctx, `INSERT INTO provider_ownership (provider_id, github_user_id) VALUES ('studio-1', 42)`); err != nil {
		t.Fatal(err)
	}
	ownerSess, err := store.CreateMPSession(ctx, 42, sql.NullString{}, now)
	if err != nil {
		t.Fatal(err)
	}
	strangerSess, err := store.CreateMPSession(ctx, 99, sql.NullString{}, now)
	if err != nil {
		t.Fatal(err)
	}

	h := auth.NewOwnerSelfProbeHandler(store, auth.NewOwnerSelfProbeGate(1, time.Hour))

	// 1. Unauthenticated -> 401
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/v1/providers/owner-self-probe", strings.NewReader(`{"provider_id":"studio-1"}`)))
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("unauth status=%d want 401", rec.Code)
	}

	// 2. Non-owner -> 403 not_provider_owner
	req := httptest.NewRequest(http.MethodPost, "/v1/providers/owner-self-probe", strings.NewReader(`{"provider_id":"studio-1"}`))
	req.Header.Set("Authorization", "Bearer "+strangerSess)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("stranger status=%d want 403 body=%s", rec.Code, rec.Body.String())
	}

	// 3. Owner -> 200 OK with zero_charge/zero_credit/zero_emission
	req = httptest.NewRequest(http.MethodPost, "/v1/providers/owner-self-probe", strings.NewReader(`{"provider_id":"studio-1"}`))
	req.Header.Set("Authorization", "Bearer "+ownerSess)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("owner status=%d want 200 body=%s", rec.Code, rec.Body.String())
	}
	var resp map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil || resp["owner_self_test"] != true || resp["zero_charge"] != true || resp["zero_credit"] != true || resp["zero_emission"] != true {
		t.Fatalf("unexpected owner probe payload: %+v", resp)
	}

	// 4. Second owner probe within window -> 429 rate_limited
	req = httptest.NewRequest(http.MethodPost, "/v1/providers/owner-self-probe", strings.NewReader(`{"provider_id":"studio-1"}`))
	req.Header.Set("Authorization", "Bearer "+ownerSess)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusTooManyRequests || rec.Header().Get("Retry-After") == "" {
		t.Fatalf("rate-limited status=%d retry-after=%q body=%s", rec.Code, rec.Header().Get("Retry-After"), rec.Body.String())
	}

	// 5. Legacy mp_session cookie MUST be rejected (SPEC-014 v0.11).
	h2 := auth.NewOwnerSelfProbeHandler(store, auth.NewOwnerSelfProbeGate(5, time.Hour))
	req = httptest.NewRequest(http.MethodPost, "/v1/providers/owner-self-probe", strings.NewReader(`{"provider_id":"studio-1"}`))
	req.Header.Set("Content-Type", "application/json")
	req.AddCookie(&http.Cookie{Name: "mp_session", Value: ownerSess})
	rec = httptest.NewRecorder()
	h2.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("legacy mp_session cookie must be rejected with 401, got %d", rec.Code)
	}

	// 6. __Host-mp_session cookie without JSON Content-Type -> 415 (CSRF guard).
	req = httptest.NewRequest(http.MethodPost, "/v1/providers/owner-self-probe", strings.NewReader(`{"provider_id":"studio-1"}`))
	req.Header.Set("Content-Type", "text/plain")
	req.AddCookie(&http.Cookie{Name: "__Host-mp_session", Value: ownerSess})
	rec = httptest.NewRecorder()
	h2.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnsupportedMediaType {
		t.Fatalf("cookie POST with text/plain must be rejected with 415, got %d", rec.Code)
	}

	// 7. __Host-mp_session cookie with cross-site Sec-Fetch-Site -> 403 (CSRF guard).
	req = httptest.NewRequest(http.MethodPost, "/v1/providers/owner-self-probe", strings.NewReader(`{"provider_id":"studio-1"}`))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Sec-Fetch-Site", "cross-site")
	req.AddCookie(&http.Cookie{Name: "__Host-mp_session", Value: ownerSess})
	rec = httptest.NewRecorder()
	h2.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("cross-site cookie POST must be rejected with 403, got %d", rec.Code)
	}

	// 8. Valid __Host-mp_session cookie with application/json + same-origin -> 200 OK.
	req = httptest.NewRequest(http.MethodPost, "/v1/providers/owner-self-probe", strings.NewReader(`{"provider_id":"studio-1"}`))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Sec-Fetch-Site", "same-origin")
	req.AddCookie(&http.Cookie{Name: "__Host-mp_session", Value: ownerSess})
	rec = httptest.NewRecorder()
	h2.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("valid __Host-mp_session cookie POST status=%d want 200 body=%s", rec.Code, rec.Body.String())
	}
}
