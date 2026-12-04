package router

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"math/big"
	"net/http"
	"strings"
	"sync/atomic"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
)

const swarmRateCardTimeout = 5 * time.Second

var errSwarmPriceUnavailable = errors.New("seat price could not be read, so max_total_usd_micro cannot be enforced; retry later")

// swarmSeatPrice is one model's list price (SPEC-006-R029). One credit is
// usdPerMillionCredits micro-dollars.
type swarmSeatPrice struct {
	promptRate           int64
	completionRate       int64
	multiplierPPM        int64
	usdPerMillionCredits *big.Rat
}

type swarmRateCard struct {
	USDPerMillionCredits json.Number `json:"usd_per_million_credits"`
	Rows                 map[string]struct {
		PromptRatePerMtok     int64 `json:"prompt_rate_per_mtok"`
		CompletionRatePerMtok int64 `json:"completion_rate_per_mtok"`
		GlobalMultiplierPPM   int64 `json:"global_multiplier_ppm"`
	} `json:"rows"`
}

// swarmUSDBudget is one call's dollar cap; max 0 means none. The cap runs one
// seat at a time, so only the running seat touches card.
type swarmUSDBudget struct {
	max      int64
	consumed atomic.Int64
	card     *swarmRateCard // Read since the last dispatched seat.
}

// swarmSeatPrice prices the model from the call's rate card, reading it first
// when a seat was dispatched since the last read. An error carries the HTTP
// status the seat reports.
func (s *Server) swarmSeatPrice(ctx context.Context, parentReq *http.Request, usd *swarmUSDBudget, model string) (swarmSeatPrice, int, error) {
	if usd.card == nil {
		card, err := s.fetchSwarmRateCard(ctx, parentReq)
		if err != nil {
			return swarmSeatPrice{}, http.StatusServiceUnavailable, errSwarmPriceUnavailable
		}
		usd.card = card
	}
	card := usd.card
	row, ok := card.Rows[model]
	if !ok {
		row, ok = card.Rows[config.NormalizeModelKey(model)]
	}
	peg := new(big.Rat)
	pegOK := !strings.ContainsAny(card.USDPerMillionCredits.String(), "eE") // An exponent can expand without bound.
	if pegOK {
		_, pegOK = peg.SetString(card.USDPerMillionCredits.String())
	}
	if !ok || !pegOK || peg.Sign() <= 0 ||
		row.PromptRatePerMtok <= 0 || row.CompletionRatePerMtok <= 0 || row.GlobalMultiplierPPM <= 0 {
		return swarmSeatPrice{}, http.StatusBadRequest, fmt.Errorf("model %q has no rate-card price, so max_total_usd_micro cannot be enforced", model)
	}
	return swarmSeatPrice{
		promptRate:           row.PromptRatePerMtok,
		completionRate:       row.CompletionRatePerMtok,
		multiplierPPM:        row.GlobalMultiplierPPM,
		usdPerMillionCredits: peg,
	}, http.StatusOK, nil
}

// fetchSwarmRateCard reads the coordinator's live rate card, never the
// gateway's public-feed cache.
func (s *Server) fetchSwarmRateCard(ctx context.Context, parentReq *http.Request) (*swarmRateCard, error) {
	ctx, cancel := context.WithTimeout(ctx, swarmRateCardTimeout)
	defer cancel()
	upReq, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(s.coordinatorBuyerURL(), "/")+publicRateCardPath, nil)
	if err != nil {
		return nil, err
	}
	upReq.Header.Set("X-Request-ID", requestID(parentReq))
	if ip := s.clientIP(parentReq); ip != "" {
		// The coordinator rate-limits this read per client.
		upReq.Header.Set("X-Real-IP", ip)
		upReq.Header.Set("X-Forwarded-For", ip)
	}
	resp, err := s.doPublicUpstream(upReq)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("rate-card status %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, openRouterRateCardMaxBytes+1))
	if err != nil {
		return nil, err
	}
	if int64(len(body)) > openRouterRateCardMaxBytes {
		return nil, errors.New("rate-card too large")
	}
	var card swarmRateCard
	if err := json.Unmarshal(body, &card); err != nil {
		return nil, err
	}
	delete(card.Rows, "default") // Its rate is not any model's own price.
	return &card, nil
}

// usdMicro is the list-price cost, rounded up to a whole credit and then to a
// whole micro-dollar.
func (p swarmSeatPrice) usdMicro(promptTokens, completionTokens int64) int64 {
	gross := new(big.Int).Mul(big.NewInt(promptTokens), big.NewInt(p.promptRate))
	gross.Add(gross, new(big.Int).Mul(big.NewInt(completionTokens), big.NewInt(p.completionRate)))
	gross.Mul(gross, big.NewInt(p.multiplierPPM))
	credits := ceilDivBig(gross, big.NewInt(1_000_000*1_000_000))
	credits.Mul(credits, p.usdPerMillionCredits.Num())
	micro := ceilDivBig(credits, p.usdPerMillionCredits.Denom())
	if !micro.IsInt64() {
		return math.MaxInt64
	}
	return micro.Int64()
}

// upperBoundUSDMicro is the most the seat can cost. Settled usage keeps
// completion within maxOutput and the total within promptCap+maxOutput, so
// output tokens may settle as prompt tokens.
func (p swarmSeatPrice) upperBoundUSDMicro(promptCap, maxOutput int64) int64 {
	p.completionRate = maxInt64(p.completionRate, p.promptRate)
	return p.usdMicro(promptCap, maxOutput)
}

func ceilDivBig(n, d *big.Int) *big.Int {
	q, r := new(big.Int).QuoRem(n, d, new(big.Int))
	if r.Sign() > 0 {
		q.Add(q, big.NewInt(1))
	}
	return q
}

func saturatingAddInt64(a, b int64) int64 {
	if b > 0 && a > math.MaxInt64-b {
		return math.MaxInt64
	}
	return a + b
}
