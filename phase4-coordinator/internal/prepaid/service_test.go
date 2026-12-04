package prepaid

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"math/big"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/payout"
	"github.com/augstar/macprovider-coordinator/internal/requestlog"
	"github.com/rs/zerolog"
)

const (
	testToken = "prepaid-test-service-token-0123456789"
	testPayTo = "0x00000000000000000000000000000000000000aa"
	testPayer = "0x00000000000000000000000000000000000000bb"
)

var testNonce = "0x" + strings.Repeat("ab", 32)

type fakeChain struct {
	head     uint64
	block    uint64
	receipts map[string]*payout.Receipt
}

func (*fakeChain) ChainID(context.Context) (uint64, error)       { return 8453, nil }
func (c *fakeChain) BlockNumber(context.Context) (uint64, error) { return c.head, nil }
func (c *fakeChain) TransactionReceipt(_ context.Context, hash string) (*payout.Receipt, error) {
	return c.receipts[hash], nil
}

func (c *fakeChain) LogTransactions(_ context.Context, _ string, topics []string, from, to uint64) ([]string, error) {
	var out []string
	for hash, r := range c.receipts {
		if c.block >= from && c.block <= to && r.Logs[0].Topics[2] == topics[2] {
			out = append(out, hash)
		}
	}
	return out, nil
}

func usdcReceipt(amount int64, to string) *payout.Receipt {
	usdc := strings.ToLower(payout.USDCContractAddressBase)
	return &payout.Receipt{Status: 1, Logs: []payout.ReceiptLog{
		{Address: usdc, Topics: []string{authorizationUsedTopic, addressTopic(testPayer), testNonce}},
		{Address: usdc, Topics: []string{transferTopic, addressTopic(testPayer), addressTopic(to)}, Data: big.NewInt(amount).FillBytes(make([]byte, 32))},
	}}
}

type harness struct {
	service *Service
	chain   *fakeChain
	// second is a second endpoint on its own copy of the chain.
	second *fakeChain
	calls  []string
	// settle runs when the facilitator is asked to submit the payment.
	settle func() string
}

func newHarness(t *testing.T) *harness {
	t.Helper()
	requests, err := requestlog.OpenStore(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = requests.Close() })
	store, err := billing.NewStore(requests.DB())
	if err != nil {
		t.Fatal(err)
	}
	h := &harness{chain: &fakeChain{head: 100, receipts: map[string]*payout.Receipt{}}, second: &fakeChain{head: 99, receipts: map[string]*payout.Receipt{}}}
	facilitator := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		action := strings.TrimPrefix(r.URL.Path, "/x402/")
		h.calls = append(h.calls, action)
		_, _ = w.Write([]byte(h.settle()))
	}))
	t.Cleanup(facilitator.Close)
	h.service = New(Config{GatewayServiceToken: testToken, PayTo: testPayTo, FacilitatorURL: facilitator.URL + "/x402", Logger: zerolog.Nop()}, store)
	h.service.rpcs = []chain{h.chain, h.second}
	h.service.wait, h.service.poll = 20*time.Millisecond, time.Millisecond
	h.settle = func() string {
		h.pay(101, 103)
		return `{"success":true,"transaction":"0xtx"}`
	}
	return h
}

// pay lands the payment in block on both endpoints.
func (h *harness) pay(block, head uint64) {
	for _, c := range []*fakeChain{h.chain, h.second} {
		receipt := usdcReceipt(5_000_000, testPayTo)
		receipt.BlockNumber = block
		c.receipts["0xtx"], c.block, c.head = receipt, block, head
	}
}

func (h *harness) call(method, route, account, payment string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, Prefix+route, nil)
	req.Header.Set("Authorization", "Bearer "+testToken)
	req.Header.Set(AccountIDHeader, account)
	if payment != "" {
		req.Header.Set(signatureHeader, payment)
	}
	rec := httptest.NewRecorder()
	h.service.ServeHTTP(rec, req)
	return rec
}

func payment(change func(*paymentPayload)) string {
	p := paymentPayload{X402Version: 2, Accepted: requirementsFor(testPayTo, defaultTopUp)}
	p.Payload.Signature = "0xsig"
	p.Payload.Authorization = authorization{From: testPayer, To: testPayTo, Value: "5000000", ValidAfter: "0",
		ValidBefore: strconv.FormatInt(time.Now().Add(maxTimeout).Unix(), 10), Nonce: testNonce}
	if change != nil {
		change(&p)
	}
	return encodeHeader(p)
}

func balanceOf(t *testing.T, h *harness, account string) map[string]any {
	t.Helper()
	rec := h.call(http.MethodGet, "balance", account, "")
	var body map[string]any
	if rec.Code != http.StatusOK || json.Unmarshal(rec.Body.Bytes(), &body) != nil {
		t.Fatalf("balance status %d body %s", rec.Code, rec.Body)
	}
	return body
}

func TestTopUpCreditsWhatTheChainShows(t *testing.T) {
	h := newHarness(t)
	rec := h.call(http.MethodPost, "topup?amount=5", "acct", "")
	raw, err := base64.StdEncoding.DecodeString(rec.Header().Get(requiredHeader))
	var asked paymentRequired
	if rec.Code != http.StatusPaymentRequired || err != nil || json.Unmarshal(raw, &asked) != nil || len(asked.Accepts) != 1 || asked.Accepts[0].Amount != "5000000" {
		t.Fatalf("status %d header %s", rec.Code, raw)
	}
	rec = h.call(http.MethodPost, "topup", "acct", payment(nil))
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"payment":"credited"`) || rec.Header().Get(responseHeader) == "" {
		t.Fatalf("status %d body %s", rec.Code, rec.Body)
	}
	// The same payment again answers the same and credits nothing more.
	if rec = h.call(http.MethodPost, "topup", "acct", payment(nil)); rec.Code != http.StatusOK {
		t.Fatalf("resent status %d body %s", rec.Code, rec.Body)
	}
	if rec = h.call(http.MethodPost, "topup", "thief", payment(nil)); rec.Code != http.StatusConflict {
		t.Fatalf("another account: status %d body %s", rec.Code, rec.Body)
	}
	if got := strings.Join(h.calls, ","); got != "settle" {
		t.Fatalf("facilitator calls %s", got)
	}
	if b := balanceOf(t, h, "acct"); b["available"] != "5.000000" {
		t.Fatalf("balance %v", b)
	}
}

// A facilitator that claims success credits nothing without the transfer.
func TestTopUpIgnoresTheFacilitatorsWord(t *testing.T) {
	h := newHarness(t)
	honest := h.settle
	h.settle = func() string { return `{"success":true,"transaction":"0xlie"}` }
	if rec := h.call(http.MethodPost, "topup", "acct", payment(nil)); rec.Code != http.StatusAccepted {
		t.Fatalf("status %d body %s", rec.Code, rec.Body)
	}
	if b := balanceOf(t, h, "acct"); b["available"] != "0.000000" {
		t.Fatalf("balance %v", b)
	}
	// The transfer lands later, after the receiving address was changed.
	honest()
	h.service.cfg.PayTo = "0x00000000000000000000000000000000000000cc"
	h.service.tick(context.Background())
	if b := balanceOf(t, h, "acct"); b["available"] != "5.000000" {
		t.Fatalf("late balance %v", b)
	}
}

func TestTopUpThatNeverLandsExpires(t *testing.T) {
	h := newHarness(t)
	h.settle = func() string { return `{"success":false,"errorReason":"insufficient_funds"}` }
	if rec := h.call(http.MethodPost, "topup", "acct", payment(nil)); rec.Code != http.StatusPaymentRequired || !strings.Contains(rec.Body.String(), "insufficient_funds") {
		t.Fatalf("status %d body %s", rec.Code, rec.Body)
	}
	pending := func() int {
		t.Helper()
		pending, err := h.service.store.PendingPrepaidPayments(context.Background(), 10, time.Now())
		if err != nil {
			t.Fatal(err)
		}
		return len(pending)
	}
	// One endpoint alone cannot end a payment.
	h.chain.head += paymentBlocks + confirmations
	h.service.tick(context.Background())
	if pending() != 1 {
		t.Fatal("one endpoint expired the payment")
	}
	h.second.head = h.chain.head
	h.service.tick(context.Background())
	if pending() != 0 {
		t.Fatal("the payment never expired")
	}
}

// SPEC-052-R002: every endpoint must show the payment, after the recorded block
// and 2 blocks deep. Anything else leaves it pending.
func TestTopUpNeedsEveryEndpoint(t *testing.T) {
	for name, tc := range map[string]struct {
		change func(h *harness)
		want   string
	}{
		"both":             {func(h *harness) {}, "5.000000"},
		"not deep enough":  {func(h *harness) { h.second.head = 102 }, "0.000000"},
		"one lacks it":     {func(h *harness) { h.second.receipts = map[string]*payout.Receipt{} }, "0.000000"},
		"one lacks logs":   {func(h *harness) { h.second.receipts["0xtx"].Logs[1].Data = nil }, "0.000000"},
		"other block":      {func(h *harness) { h.second.receipts["0xtx"].BlockNumber = 7 }, "0.000000"},
		"before the start": {func(h *harness) { h.pay(100, 103) }, "0.000000"},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			h.settle = func() string { h.pay(101, 103); tc.change(h); return `{"success":true}` }
			h.call(http.MethodPost, "topup", "acct", payment(nil))
			if b := balanceOf(t, h, "acct"); b["available"] != tc.want {
				t.Fatalf("balance %v, want %s", b, tc.want)
			}
			// The endpoints agree later.
			if name != "before the start" {
				h.pay(101, 103)
				h.service.tick(context.Background())
				if b := balanceOf(t, h, "acct"); b["available"] != "5.000000" {
					t.Fatalf("late balance %v", b)
				}
			}
		})
	}
	h := newHarness(t)
	h.second.head = h.chain.head + maxHeadGap + 1
	if rec := h.call(http.MethodPost, "topup", "acct", payment(nil)); rec.Code != http.StatusServiceUnavailable || len(h.calls) != 0 {
		t.Fatalf("endpoints far apart: status %d calls %v", rec.Code, h.calls)
	}
}

// A facilitator that refuses a payment and submits it anyway cannot keep the
// buyer's credit, nor move it to another account.
func TestTopUpSurvivesALyingFacilitator(t *testing.T) {
	h := newHarness(t)
	h.settle = func() string {
		if rec := h.call(http.MethodPost, "topup", "thief", payment(nil)); rec.Code != http.StatusConflict {
			t.Errorf("thief status %d", rec.Code)
		}
		return `{"success":false,"errorReason":"invalid_signature"}`
	}
	if rec := h.call(http.MethodPost, "topup", "acct", payment(nil)); rec.Code != http.StatusPaymentRequired {
		t.Fatalf("status %d body %s", rec.Code, rec.Body)
	}
	h.pay(101, 103)
	h.service.tick(context.Background())
	if b := balanceOf(t, h, "acct"); b["available"] != "5.000000" {
		t.Fatalf("balance %v", b)
	}
}

func TestTopUpRefusesPaymentsItDidNotAskFor(t *testing.T) {
	for name, change := range map[string]func(*paymentPayload){
		"amount":       func(p *paymentPayload) { p.Payload.Authorization.Value = "1" },
		"receiver":     func(p *paymentPayload) { p.Payload.Authorization.To = testPayer },
		"terms":        func(p *paymentPayload) { p.Accepted.Amount = "1" },
		"token":        func(p *paymentPayload) { p.Accepted.Asset = testPayer },
		"network":      func(p *paymentPayload) { p.Accepted.Network = "eip155:84532" },
		"expired":      func(p *paymentPayload) { p.Payload.Authorization.ValidBefore = "1" },
		"valid-long":   func(p *paymentPayload) { p.Payload.Authorization.ValidBefore = "99999999999" },
		"nonce":        func(p *paymentPayload) { p.Payload.Authorization.Nonce = "0x1" },
		"own-address":  func(p *paymentPayload) { p.Payload.Authorization.From = testPayTo },
		"no-signature": func(p *paymentPayload) { p.Payload.Signature = "" },
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			if rec := h.call(http.MethodPost, "topup", "acct", payment(change)); rec.Code != http.StatusPaymentRequired || len(h.calls) != 0 {
				t.Fatalf("status %d calls %v body %s", rec.Code, h.calls, rec.Body)
			}
		})
	}
	h := newHarness(t)
	for _, amount := range []string{"0.5", "1001", "-1", "1e3", "5.0000001"} {
		if rec := h.call(http.MethodPost, "topup?amount="+amount, "acct", ""); rec.Code != http.StatusBadRequest {
			t.Fatalf("amount %s: status %d", amount, rec.Code)
		}
	}
}

func TestPaidByNeedsItsOwnTransfer(t *testing.T) {
	p := billing.PrepaidPayment{Payer: testPayer, Nonce: testNonce, PayTo: testPayTo, AmountCredits: 5}
	second := usdcReceipt(5, testPayTo)
	second.Logs = append([]payout.ReceiptLog{{Address: second.Logs[0].Address, Topics: []string{authorizationUsedTopic, addressTopic(testPayer), "0x" + strings.Repeat("cd", 32)}}}, second.Logs...)
	if !paidBy(second, p) {
		t.Fatal("the payment's own transfer was not found")
	}
	p.Nonce = "0x" + strings.Repeat("cd", 32)
	if paidBy(second, p) {
		t.Fatal("one transfer paid for two authorizations")
	}
	p.Nonce = testNonce
	for name, r := range map[string]*payout.Receipt{"receiver": usdcReceipt(5, testPayer), "amount": usdcReceipt(4, testPayTo)} {
		if paidBy(r, p) {
			t.Fatalf("wrong %s accepted", name)
		}
	}
	failed := usdcReceipt(5, testPayTo)
	failed.Status = 0
	if paidBy(failed, p) {
		t.Fatal("a failed transaction was accepted")
	}
}

func TestClosedAndUnauthorized(t *testing.T) {
	h := newHarness(t)
	h.service.cfg.PayTo = ""
	if rec := h.call(http.MethodPost, "topup", "acct", payment(nil)); rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("closed status %d", rec.Code)
	}
	if b := balanceOf(t, h, "acct"); b["payments_open"] != false {
		t.Fatalf("balance %v", b)
	}
	req := httptest.NewRequest(http.MethodGet, Prefix+"balance", nil)
	req.Header.Set(AccountIDHeader, "acct")
	rec := httptest.NewRecorder()
	if h.service.ServeHTTP(rec, req); rec.Code != http.StatusUnauthorized {
		t.Fatalf("status without the service token %d", rec.Code)
	}
}
