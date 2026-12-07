package prepaid

import (
	"bytes"
	"encoding/json"
	"math/big"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/payout"
	"github.com/augstar/macprovider-coordinator/internal/requestlog"
	"github.com/rs/zerolog"
)

func TestDirectBaseUSDCDepositIntentAndTx(t *testing.T) {
	rlStore, err := requestlog.OpenStore(filepath.Join(t.TempDir(), "req.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = rlStore.Close() })

	store, err := billing.NewStore(rlStore.DB())
	if err != nil {
		t.Fatal(err)
	}

	c1 := &fakeChain{head: 100, block: 100, receipts: map[string]*payout.Receipt{}}
	c2 := &fakeChain{head: 100, block: 100, receipts: map[string]*payout.Receipt{}}
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)

	svc := New(Config{
		GatewayServiceToken: testToken,
		PayTo:               testPayTo,
		RPCURLs:             nil,
		LeaseTTL:            time.Minute,
		Logger:              zerolog.Nop(),
	}, store)
	svc.rpcs = []chain{c1, c2}
	svc.now = func() time.Time { return now }

	doReq := func(method, path, acct string, body any) *httptest.ResponseRecorder {
		var buf bytes.Buffer
		if body != nil {
			_ = json.NewEncoder(&buf).Encode(body)
		}
		req := httptest.NewRequest(method, path, &buf)
		req.Header.Set("Authorization", "Bearer "+testToken)
		req.Header.Set(AccountIDHeader, acct)
		rec := httptest.NewRecorder()
		svc.ServeHTTP(rec, req)
		return rec
	}

	// Balance returns Base-native USDC deposit address and spend order.
	balRec := doReq(http.MethodGet, Prefix+"balance", "acct_direct", nil)
	if balRec.Code != http.StatusOK {
		t.Fatalf("balance status=%d body=%s", balRec.Code, balRec.Body.String())
	}
	var balBody map[string]any
	if err := json.Unmarshal(balRec.Body.Bytes(), &balBody); err != nil {
		t.Fatal(err)
	}
	if balBody["chain"] != "base" || balBody["direct_deposits_open"] != true || balBody["deposit_address"] == "" {
		t.Fatalf("unexpected enriched balance payload: %+v", balBody)
	}

	// Create wallet-bound deposit intent at block 100.
	intRec := doReq(http.MethodPost, Prefix+"deposit-intent", "acct_direct", map[string]string{
		"mode":           "wallet",
		"sender_address": testPayer,
		"amount":         "12.50",
	})
	if intRec.Code != http.StatusCreated {
		t.Fatalf("deposit-intent status=%d body=%s", intRec.Code, intRec.Body.String())
	}
	var intBody map[string]any
	_ = json.Unmarshal(intRec.Body.Bytes(), &intBody)
	intentID, _ := intBody["id"].(string)
	if intentID == "" {
		t.Fatalf("missing intent id: %+v", intBody)
	}

	// Confirmed ERC-20 Base USDC transfer at block 105, head 107 (>= 2 confirmations).
	txHash := "0x" + strings.Repeat("cd", 32)
	usdc := strings.ToLower(payout.USDCContractAddressBase)
	receipt := &payout.Receipt{
		Status:      1,
		BlockNumber: 105,
		Logs: []payout.ReceiptLog{{
			Address: usdc,
			Topics:  []string{transferTopic, addressTopic(testPayer), addressTopic(testPayTo)},
			Data:    big.NewInt(12_500_000).FillBytes(make([]byte, 32)),
		}},
	}
	c1.receipts[txHash] = receipt
	c2.receipts[txHash] = receipt

	// Before confirmations (head = 105 -> < 105 + 2), returns 202 pending!
	c1.head, c2.head = 105, 105
	pendingRec := doReq(http.MethodPost, Prefix+"deposit-tx", "acct_direct", map[string]string{
		"intent_id": intentID,
		"tx_hash":   txHash,
	})
	if pendingRec.Code != http.StatusAccepted {
		t.Fatalf("expected 202 pending before 2 confirmations, got %d body=%s", pendingRec.Code, pendingRec.Body.String())
	}

	// Attacker without matching wallet intent or signature is rejected (403)!
	c1.head, c2.head = 108, 108
	frontrunRec := doReq(http.MethodPost, Prefix+"deposit-tx", "acct_attacker", map[string]string{
		"tx_hash": txHash,
	})
	if frontrunRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 frontrun block, got %d body=%s", frontrunRec.Code, frontrunRec.Body.String())
	}

	// Real owner confirms -> credited cleanly!
	okRec := doReq(http.MethodPost, Prefix+"deposit-tx", "acct_direct", map[string]string{
		"intent_id": intentID,
		"tx_hash":   txHash,
	})
	if okRec.Code != http.StatusOK {
		t.Fatalf("expected 200 credited, got %d body=%s", okRec.Code, okRec.Body.String())
	}
	var okBody map[string]any
	_ = json.Unmarshal(okRec.Body.Bytes(), &okBody)
	if okBody["credited_usdc"] != "12.500000" || okBody["usdc_available"] != "12.500000" {
		t.Fatalf("unexpected direct credit payload: %+v", okBody)
	}

	// Replay fails with 409 Conflict.
	replayRec := doReq(http.MethodPost, Prefix+"deposit-tx", "acct_direct", map[string]string{
		"tx_hash": txHash,
	})
	if replayRec.Code != http.StatusConflict {
		t.Fatalf("expected 409 replay reject, got %d body=%s", replayRec.Code, replayRec.Body.String())
	}
}
