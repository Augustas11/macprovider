package routedbilling

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/requestlog"
)

func newTestService(t *testing.T, rateCard map[string]config.RateCardEntry) (*Service, *billing.Store) {
	t.Helper()
	reqStore, err := requestlog.OpenStore(filepath.Join(t.TempDir(), "routed-svc.db"))
	if err != nil {
		t.Fatalf("requestlog.OpenStore: %v", err)
	}
	t.Cleanup(func() { _ = reqStore.Close() })
	store, err := billing.NewStore(reqStore.DB())
	if err != nil {
		t.Fatalf("billing.NewStore: %v", err)
	}
	svc := New(Config{
		GatewayServiceToken: "svc-token-test",
		RewardsConfig: func() config.RewardsConfig {
			return config.RewardsConfig{
				RateCard:         rateCard,
				GlobalMultiplier: 1.0,
				ProviderShare:    0.9,
			}
		},
	}, store)
	fixed := time.Date(2026, 12, 6, 15, 0, 0, 0, time.UTC)
	svc.now = func() time.Time { return fixed }
	// Seed prepaid balance via BeginPrepaidPayment + CreditPrepaidPayment.
	ctx := context.Background()
	_, err = store.BeginPrepaidPayment(ctx, billing.PrepaidPayment{
		Payer:         "0xpayer",
		Nonce:         "0xnonce-1",
		AccountID:     "acct-1",
		PayTo:         "0xpayto",
		AmountCredits: 1000,
		FromBlock:     1,
		ValidBefore:   fixed.Add(time.Hour).Unix(),
	}, fixed)
	if err != nil {
		t.Fatalf("BeginPrepaidPayment: %v", err)
	}
	if err := store.CreditPrepaidPayment(ctx, "0xpayer", "0xnonce-1", "0xhash", fixed); err != nil {
		t.Fatalf("CreditPrepaidPayment: %v", err)
	}
	return svc, store
}

func doReq(t *testing.T, svc *Service, token, path string, body any) *httptest.ResponseRecorder {
	t.Helper()
	raw, err := json.Marshal(body)
	if err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodPost, Prefix+path, bytes.NewReader(raw))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	rec := httptest.NewRecorder()
	svc.ServeHTTP(rec, req)
	return rec
}

func TestRoutedBillingServiceAuthPricingAdmitAndClose(t *testing.T) {
	rates := map[string]config.RateCardEntry{
		"default": {
			PromptCreditsPerMtok:     500_000,
			CompletionCreditsPerMtok: 1_000_000,
		},
		"qwen-4-35b-a3b-uncensored": {
			PromptCreditsPerMtok:     1_000,
			CompletionCreditsPerMtok: 2_000,
		},
	}
	svc, store := newTestService(t, rates)

	// Unauthenticated -> 401.
	if rec := doReq(t, svc, "", "admit", admitRequest{}); rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 without bearer, got %d", rec.Code)
	}

	// Unpriced model refuses default fallback fail-closed -> 400 routed_model_unpriced.
	rec := doReq(t, svc, "svc-token-test", "admit", admitRequest{
		AccountID:            "acct-1",
		RequestID:            "req-unpriced",
		Model:                "unknown/model",
		MaxPromptTokensBound: 1000,
		MaxOutputTokensBound: 1000,
	})
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 routed_model_unpriced, got %d body=%s", rec.Code, rec.Body.String())
	}

	// qwen/ prefix normalizes to qwen-4-35b-a3b-uncensored and succeeds on prepaid.
	rec = doReq(t, svc, "svc-token-test", "admit", admitRequest{
		AccountID:            "acct-1",
		RequestID:            "req-qwen-1",
		Model:                "qwen/qwen-4-35b-a3b-uncensored",
		Funding:              "prepaid",
		MaxPromptTokensBound: 100_000,
		MaxOutputTokensBound: 100_000,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("admit qwen got %d body=%s", rec.Code, rec.Body.String())
	}
	var admitResp admitResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &admitResp); err != nil {
		t.Fatal(err)
	}
	if admitResp.NormalizedModel != "qwen-4-35b-a3b-uncensored" || admitResp.BoundCredits != 300 {
		t.Fatalf("unexpected admit response: %+v", admitResp)
	}

	// Over-budget admit fails with 402 insufficient_balance.
	recOver := doReq(t, svc, "svc-token-test", "admit", admitRequest{
		AccountID:            "acct-1",
		RequestID:            "req-qwen-over",
		Model:                "qwen/qwen-4-35b-a3b-uncensored",
		Funding:              "prepaid",
		MaxPromptTokensBound: 1_000_000,
		MaxOutputTokensBound: 0,
	})
	if recOver.Code != http.StatusPaymentRequired {
		t.Fatalf("expected 402 insufficient_balance, got %d body=%s", recOver.Code, recOver.Body.String())
	}

	// Close unknown hold -> 404.
	if rec404 := doReq(t, svc, "svc-token-test", "close", closeRequest{HoldID: "rh_missing"}); rec404.Code != http.StatusNotFound {
		t.Fatalf("expected 404, got %d", rec404.Code)
	}

	// Close held request cleanly.
	recClose := doReq(t, svc, "svc-token-test", "close", closeRequest{
		HoldID:           admitResp.HoldID,
		PromptTokens:     50_000,
		CompletionTokens: 50_000,
		SettleReason:     "completed",
	})
	if recClose.Code != http.StatusOK {
		t.Fatalf("close failed: %d %s", recClose.Code, recClose.Body.String())
	}
	var closed closeResponse
	if err := json.Unmarshal(recClose.Body.Bytes(), &closed); err != nil {
		t.Fatal(err)
	}
	if closed.GrossCredits != 150 || closed.ProviderCredits != 0 || closed.OperatorCredits != 150 {
		t.Fatalf("unexpected close response: %+v", closed)
	}
	bal, err := store.PrepaidBalanceFor(context.Background(), "acct-1")
	if err != nil || bal.Available() != 850 {
		t.Fatalf("unexpected prepaid balance after close: %+v err=%v", bal, err)
	}

	// C1: Duplicate request_id returns 409 Conflict routed_hold_conflict.
	recDup := doReq(t, svc, "svc-token-test", "admit", admitRequest{
		AccountID:            "acct-1",
		RequestID:            "req-qwen-1",
		Model:                "qwen/qwen-4-35b-a3b-uncensored",
		Funding:              "prepaid",
		MaxPromptTokensBound: 1000,
		MaxOutputTokensBound: 1000,
	})
	if recDup.Code != http.StatusConflict {
		t.Fatalf("expected 409 on duplicate request_id, got %d body=%s", recDup.Code, recDup.Body.String())
	}

	// M5: Donation / unbacked account gets 403 routed_model_billing_unsupported.
	recDonation := doReq(t, svc, "svc-token-test", "admit", admitRequest{
		AccountID:            "acct-donation",
		RequestID:            "req-donation-1",
		Model:                "qwen/qwen-4-35b-a3b-uncensored",
		Funding:              "auto",
		MaxPromptTokensBound: 1000,
		MaxOutputTokensBound: 1000,
	})
	if recDonation.Code != http.StatusForbidden {
		t.Fatalf("expected 403 routed_model_billing_unsupported, got %d body=%s", recDonation.Code, recDonation.Body.String())
	}
}
