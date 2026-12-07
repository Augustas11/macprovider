package main

import (
	"database/sql"
	"net/http"

	"github.com/augstar/macprovider-coordinator/internal/affiliateapi"
	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/stakeallowance"
	"github.com/rs/zerolog"
)

// withAffiliateAndPayoutAccount mounts /internal/affiliate/* (#2710) and
// /internal/payout-account/* (#2709) on the buyer internal server surface.
func withAffiliateAndPayoutAccount(base http.Handler, cfg *config.Config, coordinatorDB *sql.DB, billingStore *billing.Store, registry *pool.Registry, logger zerolog.Logger) http.Handler {
	if billingStore == nil {
		return base
	}
	billingStore.SetAffiliateConfig(cfg.Affiliate)

	var hardwareLookup func(providerID string) (string, bool)
	if registry != nil {
		hardwareLookup = func(providerID string) (string, bool) {
			p, ok := registry.Resolve(providerID, "")
			if !ok {
				return "", false
			}
			chip := p.AdmittedChipNormalized
			if chip == "" && p.HardwareCapacity != nil {
				chip = p.HardwareCapacity.Chip
			}
			cls := affiliateapi.ClassifyChipHardware(chip)
			return cls, cls != ""
		}
	}

	handler := affiliateapi.NewHandler(affiliateapi.Deps{
		GatewayServiceToken: cfg.Auth.GatewayServiceToken,
		VerifyingContract:   cfg.Payout.Security.HotWalletAddress,
		Store:               billingStore,
		OwnedProviderIDs:    stakeallowance.OwnedProviderLookup(coordinatorDB),
		ProviderHardware:    hardwareLookup,
		Logger:              logger.With().Str("subsystem", "affiliate").Logger(),
	})

	mux := http.NewServeMux()
	mux.Handle(affiliateapi.AffiliatePrefix, handler)
	mux.Handle(affiliateapi.PayoutAccountPrefix, handler)
	mux.Handle("/", base)
	return mux
}
