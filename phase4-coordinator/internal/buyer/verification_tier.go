package buyer

import "github.com/augstar/macprovider-coordinator/internal/pool"

// excludeCustomVerificationTierProviders removes custom-tier (unverified BYOM)
// providers from unpinned global/pool candidate lists (Related: #2560 Track 1).
// Custom providers remain routable via explicit X-MacProvider-Provider pins.
func excludeCustomVerificationTierProviders(providers []pool.Provider) []pool.Provider {
	if len(providers) == 0 {
		return providers
	}
	out := make([]pool.Provider, 0, len(providers))
	for _, p := range providers {
		if p.IsCustomVerificationTier() {
			continue
		}
		out = append(out, p)
	}
	return out
}
