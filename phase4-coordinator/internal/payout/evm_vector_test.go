package payout

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// eip1559Fixture is testdata/eip1559_signed_fixture.json, produced by
// ethers 6.17.0 (testdata/eip712_js/eip1559_vector.mjs) with the
// throwaway Hardhat account #1 key. Foundry `cast decode-tx` recovers
// the same sender and hash from signedSerialized.
type eip1559Fixture struct {
	ChainID              uint64 `json:"chainId"`
	Nonce                uint64 `json:"nonce"`
	MaxPriorityFeePerGas string `json:"maxPriorityFeePerGas"`
	MaxFeePerGas         string `json:"maxFeePerGas"`
	GasLimit             uint64 `json:"gasLimit"`
	To                   string `json:"to"`
	Recipient            string `json:"recipient"`
	AmountBaseUnits      int64  `json:"amountBaseUnits"`
	Data                 string `json:"data"`
	UnsignedSerialized   string `json:"unsignedSerialized"`
	SigningHash          string `json:"signingHash"`
	SignedSerialized     string `json:"signedSerialized"`
	TxHash               string `json:"txHash"`
	From                 string `json:"from"`
}

func loadEIP1559Fixture(t *testing.T) (eip1559Fixture, EIP1559Tx) {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("testdata", "eip1559_signed_fixture.json"))
	if err != nil {
		t.Fatalf("read fixture: %v", err)
	}
	var f eip1559Fixture
	if err := json.Unmarshal(raw, &f); err != nil {
		t.Fatalf("parse fixture: %v", err)
	}
	calldata, err := USDCTransferCalldata(f.Recipient, f.AmountBaseUnits)
	if err != nil {
		t.Fatalf("calldata: %v", err)
	}
	if got := "0x" + hex.EncodeToString(calldata); got != f.Data {
		t.Fatalf("calldata = %s, ethers = %s", got, f.Data)
	}
	toBytes, err := AddressBytes(f.To)
	if err != nil {
		t.Fatalf("to: %v", err)
	}
	prio, _ := new(big.Int).SetString(f.MaxPriorityFeePerGas, 10)
	maxFee, _ := new(big.Int).SetString(f.MaxFeePerGas, 10)
	tx := EIP1559Tx{
		ChainID:              f.ChainID,
		Nonce:                f.Nonce,
		MaxPriorityFeePerGas: prio,
		MaxFeePerGas:         maxFee,
		GasLimit:             f.GasLimit,
		To:                   toBytes,
		Value:                big.NewInt(0),
		Data:                 calldata,
	}
	return f, tx
}

// TestEIP1559_MatchesIndependentVector locks the signing payload, the
// signing hash, the signed envelope, the tx hash and the recovered
// sender against an ethers-generated vector. Before #2617 the Go code
// hashed a twelve-field payload (empty v/r/s appended); the chain hashes
// nine fields, so it would have recovered a different sender.
func TestEIP1559_MatchesIndependentVector(t *testing.T) {
	f, tx := loadEIP1559Fixture(t)

	unsigned, err := tx.UnsignedRLP()
	if err != nil {
		t.Fatalf("UnsignedRLP: %v", err)
	}
	if got := "0x" + hex.EncodeToString(unsigned); got != f.UnsignedSerialized {
		t.Fatalf("unsigned payload\n got   %s\n ethers %s", got, f.UnsignedSerialized)
	}
	digest, err := tx.SigningHash()
	if err != nil {
		t.Fatalf("SigningHash: %v", err)
	}
	if got := "0x" + hex.EncodeToString(digest[:]); got != f.SigningHash {
		t.Fatalf("signing hash = %s, ethers = %s", got, f.SigningHash)
	}

	raw, _ := hex.DecodeString(knownPrivKeyHex)
	signer, err := NewLocalFileSignerFromKey(raw)
	if err != nil {
		t.Fatalf("NewLocalFileSignerFromKey: %v", err)
	}
	if signer.FromAddress() != f.From {
		t.Fatalf("signer address = %s, fixture from = %s", signer.FromAddress(), f.From)
	}
	signed, txHash, err := signer.SignTx(context.Background(), unsigned)
	if err != nil {
		t.Fatalf("SignTx: %v", err)
	}
	// Both sides use RFC 6979 deterministic ECDSA with low-s, so the
	// signed bytes must be identical.
	if got := "0x" + hex.EncodeToString(signed); got != f.SignedSerialized {
		t.Fatalf("signed envelope\n got   %s\n ethers %s", got, f.SignedSerialized)
	}
	if txHash != f.TxHash {
		t.Fatalf("tx hash = %s, ethers = %s", txHash, f.TxHash)
	}

	// Recover the sender from the ethers-signed bytes, independent of
	// our signer.
	ethersSigned, _ := hex.DecodeString(strings.TrimPrefix(f.SignedSerialized, "0x"))
	recovered, err := RecoverTxSender(ethersSigned)
	if err != nil {
		t.Fatalf("RecoverTxSender: %v", err)
	}
	if !strings.EqualFold(recovered, f.From) {
		t.Fatalf("recovered sender = %s, ethers from = %s", recovered, f.From)
	}
	if TxHash(ethersSigned) != f.TxHash {
		t.Fatalf("TxHash(ethers bytes) = %s, want %s", TxHash(ethersSigned), f.TxHash)
	}
}

// TestLocalFileSigner_RejectsTwelveFieldPayload: the old twelve-field
// form (empty signature slots appended) must not be signed.
func TestLocalFileSigner_RejectsTwelveFieldPayload(t *testing.T) {
	_, tx := loadEIP1559Fixture(t)
	twelve := prependEIP2718(0x02, rlpList(append(tx.payloadFields(),
		rlpUint(0), rlpBytes(nil), rlpBytes(nil))))
	raw, _ := hex.DecodeString(knownPrivKeyHex)
	signer, _ := NewLocalFileSignerFromKey(raw)
	if _, _, err := signer.SignTx(context.Background(), twelve); err == nil {
		t.Fatal("SignTx accepted a twelve-field payload")
	}
}
