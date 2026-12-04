// Package prepaid is the coordinator's SPEC-052 wallet payment surface: a buyer
// tops up a prepaid balance with USDC on Base through the x402 "exact" scheme.
// The facilitator only submits the buyer's signed transfer; the balance is
// credited from what the chain shows.
package prepaid

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/payout"
)

const (
	x402Version = 2
	network     = "eip155:8453" // Base

	// The buyer's authorization may stay valid this long.
	maxTimeout = 5 * time.Minute

	minTopUp     = 1_000_000     // 1 USDC
	defaultTopUp = 5_000_000     // 5 USDC
	maxTopUp     = 1_000_000_000 // 1,000 USDC
)

type requirements struct {
	Scheme            string            `json:"scheme"`
	Network           string            `json:"network"`
	Amount            string            `json:"amount"`
	Asset             string            `json:"asset"`
	PayTo             string            `json:"payTo"`
	MaxTimeoutSeconds int               `json:"maxTimeoutSeconds"`
	Extra             map[string]string `json:"extra"`
}

type resource struct {
	URL         string `json:"url"`
	Description string `json:"description"`
	MimeType    string `json:"mimeType"`
}

type paymentRequired struct {
	X402Version int            `json:"x402Version"`
	Error       string         `json:"error"`
	Resource    resource       `json:"resource"`
	Accepts     []requirements `json:"accepts"`
}

type authorization struct {
	From        string `json:"from"`
	To          string `json:"to"`
	Value       string `json:"value"`
	ValidAfter  string `json:"validAfter"`
	ValidBefore string `json:"validBefore"`
	Nonce       string `json:"nonce"`
}

type paymentPayload struct {
	X402Version int          `json:"x402Version"`
	Accepted    requirements `json:"accepted"`
	Payload     struct {
		Signature     string        `json:"signature"`
		Authorization authorization `json:"authorization"`
	} `json:"payload"`
}

func requirementsFor(payTo string, amount int64) requirements {
	return requirements{
		Scheme: "exact", Network: network, Amount: strconv.FormatInt(amount, 10),
		Asset: payout.USDCContractAddressBase, PayTo: payTo, MaxTimeoutSeconds: int(maxTimeout / time.Second),
		Extra: map[string]string{"name": "USD Coin", "version": "2", "assetTransferMethod": "eip3009"},
	}
}

var (
	addressPattern = regexp.MustCompile(`^0x[0-9a-f]{40}$`)
	noncePattern   = regexp.MustCompile(`^0x[0-9a-f]{64}$`)
	usdcPattern    = regexp.MustCompile(`^([0-9]{1,6})(?:\.([0-9]{1,6}))?$`)
)

// parseUSDC reads a decimal USDC amount as base units.
func parseUSDC(raw string) (int64, error) {
	if raw == "" {
		return defaultTopUp, nil
	}
	m := usdcPattern.FindStringSubmatch(raw)
	if m == nil {
		return 0, errors.New("amount must be a decimal USDC amount")
	}
	units, err := strconv.ParseInt(m[1]+(m[2] + "000000")[:6], 10, 64)
	if err != nil || units < minTopUp || units > maxTopUp {
		return 0, fmt.Errorf("amount must be between %s and %s USDC", formatUSDC(minTopUp), formatUSDC(maxTopUp))
	}
	return units, nil
}

// formatUSDC is the decimal USDC amount of credits (1 credit = 1 base unit).
func formatUSDC(units int64) string {
	return new(big.Rat).SetFrac64(units, 1_000_000).FloatString(6)
}

type parsedPayment struct {
	raw         json.RawMessage
	payer       string
	nonce       string
	validBefore int64
}

// parsePayment checks a PAYMENT-SIGNATURE header against what this server
// asked for. The signature itself is checked by the facilitator and the chain.
func parsePayment(header string, want requirements, now time.Time) (parsedPayment, error) {
	raw, err := base64.StdEncoding.DecodeString(header)
	if err != nil {
		return parsedPayment{}, errors.New("payment header is not base64")
	}
	var p paymentPayload
	if err := json.Unmarshal(raw, &p); err != nil {
		return parsedPayment{}, errors.New("payment header is not valid JSON")
	}
	if p.X402Version != x402Version {
		return parsedPayment{}, errors.New("x402Version must be 2")
	}
	a := p.Accepted
	if a.Scheme != want.Scheme || a.Network != want.Network || a.Amount != want.Amount ||
		!strings.EqualFold(a.Asset, want.Asset) || !strings.EqualFold(a.PayTo, want.PayTo) {
		return parsedPayment{}, errors.New("payment does not match the accepted terms")
	}
	auth := p.Payload.Authorization
	out := parsedPayment{raw: raw, payer: strings.ToLower(auth.From), nonce: strings.ToLower(auth.Nonce)}
	if !addressPattern.MatchString(out.payer) || !noncePattern.MatchString(out.nonce) || p.Payload.Signature == "" {
		return parsedPayment{}, errors.New("payment authorization is malformed")
	}
	if !strings.EqualFold(auth.To, want.PayTo) || auth.Value != want.Amount || strings.EqualFold(out.payer, want.PayTo) {
		return parsedPayment{}, errors.New("payment authorization does not match the accepted terms")
	}
	out.validBefore, err = strconv.ParseInt(auth.ValidBefore, 10, 64)
	if err != nil || out.validBefore <= now.Unix() || out.validBefore > now.Add(2*maxTimeout).Unix() {
		return parsedPayment{}, errors.New("payment authorization is expired or valid for too long")
	}
	return out, nil
}

func encodeHeader(v any) string {
	raw, _ := json.Marshal(v)
	return base64.StdEncoding.EncodeToString(raw)
}
