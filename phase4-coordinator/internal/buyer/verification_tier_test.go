package buyer

import (
	"testing"

	"github.com/augstar/macprovider-coordinator/internal/pool"
)

func TestExcludeCustomVerificationTierProviders(t *testing.T) {
	in := []pool.Provider{
		{ProviderID: "legacy-default", ModelID: "m1"},
		{ProviderID: "verified-1", ModelID: "m1", VerificationTier: pool.VerificationTierVerified},
		{ProviderID: "custom-byom-1", ModelID: "m1", VerificationTier: pool.VerificationTierCustom},
		{ProviderID: "custom-upper", ModelID: "m1", VerificationTier: "CUSTOM"},
	}
	got := excludeCustomVerificationTierProviders(in)
	if len(got) != 2 || got[0].ProviderID != "legacy-default" || got[1].ProviderID != "verified-1" {
		t.Fatalf("excludeCustomVerificationTierProviders = %+v, want [legacy-default, verified-1]", got)
	}
}
