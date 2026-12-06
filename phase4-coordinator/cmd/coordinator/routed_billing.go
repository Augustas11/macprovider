package main

import (
	"net/http"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/buyer"
	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/routedbilling"
	"github.com/rs/zerolog"
)

func newRoutedBillingHandler(cfg *config.Config, store *billing.Store, buyerServer *buyer.Server, logger zerolog.Logger) http.Handler {
	if store == nil || buyerServer == nil || cfg == nil {
		return nil
	}
	return routedbilling.New(routedbilling.Config{
		GatewayServiceToken: cfg.Auth.GatewayServiceToken,
		RewardsConfig:       buyerServer.CurrentRewardsConfig,
		Logger:              logger.With().Str("subsystem", "routed_billing").Logger(),
	}, store)
}

func withRoutedBilling(base http.Handler, handler http.Handler) http.Handler {
	if handler == nil {
		return base
	}
	mux := http.NewServeMux()
	mux.Handle(routedbilling.Prefix, handler)
	mux.Handle("/", base)
	return mux
}
