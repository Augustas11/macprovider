package main

import (
	"context"
	"net/http"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/prepaid"
	"github.com/rs/zerolog"
)

// withPrepaid mounts the SPEC-052 balance surface and starts its charge and
// payment checks.
func withPrepaid(ctx context.Context, base http.Handler, cfg *config.Config, store *billing.Store, logger zerolog.Logger) http.Handler {
	if store == nil {
		return base
	}
	service := prepaid.New(prepaid.Config{
		GatewayServiceToken: cfg.Auth.GatewayServiceToken,
		PayTo:               cfg.Prepaid.PayTo,
		VerifyingContract:   cfg.Payout.Security.HotWalletAddress,
		FacilitatorURL:      cfg.Prepaid.FacilitatorURL,
		RPCURLs:             cfg.Prepaid.RPCURLs,
		// The allowance refresher renews the process lease at this interval.
		LeaseTTL: 3 * time.Duration(cfg.StakeAllowance.RefreshCheckIntervalSeconds) * time.Second,
		Logger:   logger.With().Str("subsystem", "prepaid").Logger(),
	}, store)
	go service.Run(ctx)
	mux := http.NewServeMux()
	mux.Handle(prepaid.Prefix, service)
	mux.Handle("/", base)
	return mux
}
