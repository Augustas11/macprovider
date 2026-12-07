package prepaid

import (
	"bytes"
	"encoding/hex"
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
	"github.com/decred/dcrd/dcrec/secp256k1/v4"
	"github.com/decred/dcrd/dcrec/secp256k1/v4/ecdsa"
	"github.com/rs/zerolog"
	"golang.org/x/crypto/sha3"
)

func testWalletKeypair(t *testing.T) (*secp256k1.PrivateKey, string) {
	t.Helper()
	key, err := secp256k1.GeneratePrivateKey()
	if err != nil {
		t.Fatal(err)
	}
	pub := key.PubKey().SerializeUncompressed()[1:]
	h := sha3.NewLegacyKeccak256()
	h.Write(pub)
	canon, err := payout.ParseAndCanonicalizeEIP55("0x" + hex.EncodeToString(h.Sum(nil)[12:]))
	if err != nil {
		t.Fatal(err)
	}
	return key, canon
}

func keccakTestParts(parts ...[]byte) [32]byte {
	h := sha3.NewLegacyKeccak256()
	for _, p := range parts {
		h.Write(p)
	}
	var out [32]byte
	copy(out[:], h.Sum(nil))
	return out
}

func u256TestBE(v uint64) [32]byte {
	var b [32]byte
	for i := 0; i < 8; i++ {
		b[31-i] = byte(v >> (8 * i))
	}
	return b
}

func signWalletDepositIntentTest(t *testing.T, key *secp256k1.PrivateKey, accountID, sender, payTo, verifyingContract string, amountUnits, tsUtc uint64) string {
	t.Helper()
	domainType := keccakTestParts([]byte("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"))
	domainName := keccakTestParts([]byte("malibu-payout"))
	domainVer := keccakTestParts([]byte("1"))
	chainBuf := u256TestBE(payout.PayoutChainID)
	vcBytes, err := payout.AddressBytes(verifyingContract)
	if err != nil {
		t.Fatal(err)
	}
	var vcBuf [32]byte
	copy(vcBuf[12:], vcBytes[:])
	domainSep := keccakTestParts(domainType[:], domainName[:], domainVer[:], chainBuf[:], vcBuf[:])

	intentType := keccakTestParts([]byte("WalletDepositIntent(string accountId,address sender,address payTo,uint256 amountUnits,uint64 tsUtc)"))
	acctHash := keccakTestParts([]byte(accountID))
	senderBytes, err := payout.AddressBytes(sender)
	if err != nil {
		t.Fatal(err)
	}
	payToBytes, err := payout.AddressBytes(payTo)
	if err != nil {
		t.Fatal(err)
	}
	var senderBuf, payToBuf [32]byte
	copy(senderBuf[12:], senderBytes[:])
	copy(payToBuf[12:], payToBytes[:])
	amtBuf := u256TestBE(amountUnits)
	tsBuf := u256TestBE(tsUtc)
	structHash := keccakTestParts(intentType[:], acctHash[:], senderBuf[:], payToBuf[:], amtBuf[:], tsBuf[:])
	digest := keccakTestParts([]byte{0x19, 0x01}, domainSep[:], structHash[:])

	compact := ecdsa.SignCompact(key, digest[:], false)
	sig := make([]byte, 65)
	copy(sig[:64], compact[1:65])
	sig[64] = compact[0]
	return "0x" + hex.EncodeToString(sig)
}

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

	verifyingContract, _ := payout.ParseAndCanonicalizeEIP55(testPayTo)
	payerKey, payerAddr := testWalletKeypair(t)

	svc := New(Config{
		GatewayServiceToken: testToken,
		PayTo:               testPayTo,
		VerifyingContract:   verifyingContract,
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

	// Balance returns Base-native USDC deposit address, verifying contract, and spend order.
	balRec := doReq(http.MethodGet, Prefix+"balance", "acct_direct", nil)
	if balRec.Code != http.StatusOK {
		t.Fatalf("balance status=%d body=%s", balRec.Code, balRec.Body.String())
	}
	var balBody map[string]any
	if err := json.Unmarshal(balRec.Body.Bytes(), &balBody); err != nil {
		t.Fatal(err)
	}
	if balBody["chain"] != "base" || balBody["direct_deposits_open"] != true || balBody["deposit_address"] == "" || balBody["verifying_contract"] != verifyingContract {
		t.Fatalf("unexpected enriched balance payload: %+v", balBody)
	}

	// Unsigned wallet-mode deposit intent MUST be rejected (C2).
	unsignedRec := doReq(http.MethodPost, Prefix+"deposit-intent", "acct_attacker", map[string]any{
		"mode":           "wallet",
		"sender_address": payerAddr,
		"amount":         "12.50",
	})
	if unsignedRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for unsigned wallet intent, got %d body=%s", unsignedRec.Code, unsignedRec.Body.String())
	}

	// Create EIP-712 signed wallet-bound deposit intent at block 100.
	tsUtc := uint64(now.UTC().Unix())
	sig := signWalletDepositIntentTest(t, payerKey, "acct_direct", payerAddr, verifyingContract, verifyingContract, 12_500_000, tsUtc)
	intRec := doReq(http.MethodPost, Prefix+"deposit-intent", "acct_direct", map[string]any{
		"mode":             "wallet",
		"sender_address":   payerAddr,
		"amount":           "12.50",
		"sender_signature": sig,
		"ts_utc":           tsUtc,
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
			Topics:  []string{transferTopic, addressTopic(payerAddr), addressTopic(testPayTo)},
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

	// Attacker without matching wallet intent or valid EIP-712 claim signature is rejected (403)!
	c1.head, c2.head = 108, 108
	frontrunRec := doReq(http.MethodPost, Prefix+"deposit-tx", "acct_attacker", map[string]any{
		"tx_hash":   txHash,
		"signature": "0x" + strings.Repeat("aa", 65),
		"ts_utc":    tsUtc,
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
