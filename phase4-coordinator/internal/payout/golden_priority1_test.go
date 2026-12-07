package payout

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/go-chi/chi/v5"
	"github.com/rs/zerolog"
)

type stubScopedTokenValidator struct {
	providerID string
	scope      string
}

func (s stubScopedTokenValidator) ValidateToken(_ context.Context, _ string) (string, bool, error) {
	return s.providerID, true, nil
}

func (s stubScopedTokenValidator) ValidateTokenWithScope(_ context.Context, _ string) (string, string, bool, error) {
	return s.providerID, s.scope, true, nil
}

func TestServePayoutsRejectsHostScopedToken(t *testing.T) {
	db := openTestDB(t)
	h, err := NewPayoutsHandler(PayoutsHandlerOptions{
		DB: db,
		Tokens: stubScopedTokenValidator{
			providerID: "prov-scope-test",
			scope:      auth.TokenScopeProviderHost,
		},
		Logger: zerolog.Nop(),
	})
	if err != nil {
		t.Fatalf("NewPayoutsHandler: %v", err)
	}

	r := chi.NewRouter()
	r.Get("/providers/{provider_id}/payouts", h.ServePayouts)

	req := httptest.NewRequest(http.MethodGet, "/providers/prov-scope-test/payouts", nil)
	req.Header.Set("Authorization", "Bearer some-host-token")
	rec := httptest.NewRecorder()
	r.ServeHTTP(rec, req)

	if rec.Code != http.StatusForbidden {
		t.Fatalf("provider_host token status=%d body=%s, want 403", rec.Code, rec.Body.String())
	}

	// provider_full scope must still succeed
	hFull, err := NewPayoutsHandler(PayoutsHandlerOptions{
		DB: db,
		Tokens: stubScopedTokenValidator{
			providerID: "prov-scope-test",
			scope:      auth.TokenScopeProviderFull,
		},
		Logger: zerolog.Nop(),
	})
	if err != nil {
		t.Fatalf("NewPayoutsHandler (full): %v", err)
	}
	rFull := chi.NewRouter()
	rFull.Get("/providers/{provider_id}/payouts", hFull.ServePayouts)

	req2 := httptest.NewRequest(http.MethodGet, "/providers/prov-scope-test/payouts", nil)
	req2.Header.Set("Authorization", "Bearer some-full-token")
	rec2 := httptest.NewRecorder()
	rFull.ServeHTTP(rec2, req2)
	if rec2.Code != http.StatusOK {
		t.Fatalf("provider_full token status=%d body=%s, want 200", rec2.Code, rec2.Body.String())
	}
}
