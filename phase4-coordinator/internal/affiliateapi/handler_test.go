package affiliateapi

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
	"github.com/augstar/macprovider-coordinator/internal/payout"
	"github.com/augstar/macprovider-coordinator/internal/requestlog"
	"github.com/decred/dcrd/dcrec/secp256k1/v4"
	"github.com/decred/dcrd/dcrec/secp256k1/v4/ecdsa"
	"github.com/rs/zerolog"
	"golang.org/x/crypto/sha3"
)

func openTestBillingStore(t *testing.T) *billing.Store {
	t.Helper()
	rl, err := requestlog.OpenStore(filepath.Join(t.TempDir(), "billing.db"))
	if err != nil {
		t.Fatalf("open requestlog store: %v", err)
	}
	t.Cleanup(func() { _ = rl.Close() })
	store, err := billing.NewStore(rl.DB())
	if err != nil {
		t.Fatalf("open billing store: %v", err)
	}
	return store
}

func keypairAndAddr(t *testing.T) (*secp256k1.PrivateKey, string) {
	t.Helper()
	key, err := secp256k1.GeneratePrivateKey()
	if err != nil {
		t.Fatalf("generate key: %v", err)
	}
	pub := key.PubKey().SerializeUncompressed()[1:]
	h := sha3.NewLegacyKeccak256()
	h.Write(pub)
	raw := h.Sum(nil)[12:]
	canon, err := payout.ParseAndCanonicalizeEIP55("0x" + string(encodeHexLower(raw)))
	if err != nil {
		t.Fatalf("canonicalize pub addr: %v", err)
	}
	return key, canon
}

func encodeHexLower(b []byte) []byte {
	const digits = "0123456789abcdef"
	out := make([]byte, len(b)*2)
	for i, v := range b {
		out[i*2] = digits[v>>4]
		out[i*2+1] = digits[v&0x0f]
	}
	return out
}

func signAccountWalletEIP712(t *testing.T, key *secp256k1.PrivateKey, in payout.AccountWalletEIP712Inputs) string {
	t.Helper()
	// Mirror exact domain & struct encoding checked by VerifyAccountWalletEIP712.
	domainType := keccakStr("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)")
	domainName := keccakStr("malibu-payout")
	domainVer := keccakStr("1")
	chainBuf := u256BE(payout.PayoutChainID)
	vcBytes, err := payout.AddressBytes(in.VerifyingContract)
	if err != nil {
		t.Fatal(err)
	}
	var vcBuf [32]byte
	copy(vcBuf[12:], vcBytes[:])
	domainSep := keccakParts(domainType[:], domainName[:], domainVer[:], chainBuf[:], vcBuf[:])

	bindType := keccakStr("AccountPayoutWalletBinding(string accountId,address address,string chain,bytes32 nonce,uint64 tsUtc)")
	acctHash := keccakStr(in.AccountID)
	chainHash := keccakStr(in.Chain)
	addrBytes, err := payout.AddressBytes(in.CanonicalAddr)
	if err != nil {
		t.Fatal(err)
	}
	var addrBuf [32]byte
	copy(addrBuf[12:], addrBytes[:])
	tsBuf := u256BE(in.TsUtc)
	structHash := keccakParts(bindType[:], acctHash[:], addrBuf[:], chainHash[:], in.Nonce32[:], tsBuf[:])
	digest := keccakParts([]byte{0x19, 0x01}, domainSep[:], structHash[:])

	compact := ecdsa.SignCompact(key, digest[:], false)
	// ecdsa.SignCompact writes [v, R(32), S(32)] where v is 27/28; Ethereum expects R||S||v.
	sig := make([]byte, 65)
	copy(sig[:64], compact[1:65])
	sig[64] = compact[0]
	return "0x" + string(encodeHexLower(sig))
}

func keccakStr(s string) [32]byte {
	return keccakParts([]byte(s))
}

func keccakParts(parts ...[]byte) [32]byte {
	h := sha3.NewLegacyKeccak256()
	for _, p := range parts {
		h.Write(p)
	}
	var out [32]byte
	copy(out[:], h.Sum(nil))
	return out
}

func u256BE(v uint64) [32]byte {
	var b [32]byte
	for i := 0; i < 8; i++ {
		b[31-i] = byte(v >> (8 * i))
	}
	return b
}

func TestHandler_AffiliateAndPayoutEIP712Flow(t *testing.T) {
	store := openTestBillingStore(t)
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	verifyingContract, _ := payout.ParseAndCanonicalizeEIP55(payout.USDCContractAddressBase)

	h := NewHandler(Deps{
		GatewayServiceToken: "gw-secret-token",
		VerifyingContract:   verifyingContract,
		Store:               store,
		OwnedProviderIDs: func(ctx context.Context, ghID int64) ([]string, error) {
			if ghID == 777 {
				return []string{"mac-studio-m4", "cvm-other"}, nil
			}
			return nil, nil
		},
		ProviderHardware: func(pid string) (string, bool) {
			if pid == "mac-studio-m4" {
				return ClassifyChipHardware("Apple M4 Ultra"), true
			}
			if pid == "cvm-other" {
				return ClassifyChipHardware("Intel TDX CVM"), true
			}
			return "", false
		},
		Logger: zerolog.Nop(),
		Now:    func() time.Time { return now },
	})

	doReq := func(method, path, acct, gh string, body any) *httptest.ResponseRecorder {
		var buf bytes.Buffer
		if body != nil {
			_ = json.NewEncoder(&buf).Encode(body)
		}
		req := httptest.NewRequest(method, path, &buf)
		req.Header.Set("Authorization", "Bearer gw-secret-token")
		if acct != "" {
			req.Header.Set(AccountIDHeader, acct)
		}
		if gh != "" {
			req.Header.Set(GitHubUserIDHeader, gh)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		return rec
	}

	// Unauthenticated internal calls are rejected.
	unauthReq := httptest.NewRequest(http.MethodPost, "/internal/affiliate/click", bytes.NewBufferString(`{"code":"abc"}`))
	unauthRec := httptest.NewRecorder()
	h.ServeHTTP(unauthRec, unauthReq)
	if unauthRec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 unauthorized, got %d", unauthRec.Code)
	}

	// Summary detects Apple Silicon node ownership and excludes non-Apple/non-NVIDIA hardware.
	sumRec := doReq(http.MethodGet, "/internal/payout-account/summary", "acct_node", "777", nil)
	if sumRec.Code != http.StatusOK {
		t.Fatalf("summary status=%d body=%s", sumRec.Code, sumRec.Body.String())
	}
	var sumBody map[string]any
	if err := json.Unmarshal(sumRec.Body.Bytes(), &sumBody); err != nil {
		t.Fatal(err)
	}
	if sumBody["node_provider_eligible"] != true {
		t.Fatalf("expected node_provider_eligible=true, got %v", sumBody)
	}

	// EIP-712 wallet challenge + verify + bind.
	priv, walletAddr := keypairAndAddr(t)
	chRec := doReq(http.MethodPost, "/internal/payout-account/wallet-challenge", "acct_node", "777", map[string]string{"wallet": walletAddr})
	if chRec.Code != http.StatusOK {
		t.Fatalf("challenge status=%d body=%s", chRec.Code, chRec.Body.String())
	}
	var chResp struct {
		Challenge billing.AccountPayoutWalletChallenge `json:"challenge"`
		TsUtc     uint64                               `json:"ts_utc"`
	}
	if err := json.Unmarshal(chRec.Body.Bytes(), &chResp); err != nil {
		t.Fatal(err)
	}
	nonce32, err := payout.DecodeNonce32(chResp.Challenge.Nonce)
	if err != nil {
		t.Fatal(err)
	}
	sig := signAccountWalletEIP712(t, priv, payout.AccountWalletEIP712Inputs{
		AccountID:         "acct_node",
		CanonicalAddr:     walletAddr,
		Chain:             "base-mainnet",
		Nonce32:           nonce32,
		TsUtc:             chResp.TsUtc,
		VerifyingContract: verifyingContract,
	})
	bindRec := doReq(http.MethodPost, "/internal/payout-account/wallet", "acct_node", "777", map[string]any{
		"wallet":    walletAddr,
		"chain":     "base-mainnet",
		"nonce":     chResp.Challenge.Nonce,
		"ts_utc":    chResp.TsUtc,
		"signature": sig,
	})
	if bindRec.Code != http.StatusOK {
		t.Fatalf("bind status=%d body=%s", bindRec.Code, bindRec.Body.String())
	}

	// H4: Withdrawals fail closed (503) while automated settlement is disabled.
	wdDisabled := doReq(http.MethodPost, "/internal/payout-account/withdraw", "acct_node", "777", map[string]any{"amount_usdc": "10.00"})
	if wdDisabled.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 when payouts disabled, got %d body=%s", wdDisabled.Code, wdDisabled.Body.String())
	}

	// M2: Hardware classification rejects spoofed/non-Apple/non-NVIDIA strings.
	for _, spoof := range []string{"AMD EPYC 7413 (m1 compatible)", "Raspberry Pi 4 (silicon)", "Intel Core i9 mm2", "Ryzen 9 7950X3D a10-class"} {
		if got := ClassifyChipHardware(spoof); got != "other" {
			t.Fatalf("ClassifyChipHardware(%q) = %q, want other", spoof, got)
		}
	}
}
