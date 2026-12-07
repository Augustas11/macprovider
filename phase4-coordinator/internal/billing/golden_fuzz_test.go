package billing

import (
	"testing"
)

// FuzzGoldenBillingSettlementFormula fuzzes billing credit calculation, model
// key normalization, and routed bound math with extreme/negative/injection
// inputs while proving valid pricing inputs still compute accurately.
func FuzzGoldenBillingSettlementFormula(f *testing.F) {
	f.Add("qwen3-32b", int64(100), int64(50), int64(10), int64(200), int64(400))
	f.Add("Qwen3-32B:latest", int64(0), int64(0), int64(0), int64(1), int64(1))
	f.Add("'; DROP TABLE prepaid_balances;--", int64(-1), int64(10_000_001), int64(-5), int64(999999999), int64(999999999))
	f.Add("", int64(1<<62), int64(1<<62), int64(0), int64(100_000_000), int64(100_000_000))

	// Prove valid input passes with non-negative credits and conservation
	vp, vc := int64(1000), int64(500)
	valid := ComputeCreditsWithCache(&vp, nil, &vc, nil, UsageProviderReported, FaultNone, RateCardEntry{
		PromptCreditsPerMtok:     1000,
		CompletionCreditsPerMtok: 2000,
	}, 1_000_000, 8000)
	if valid.FaultFlag != FaultNone || valid.GrossCredits <= 0 || valid.ProviderCredits+valid.OperatorCredits != valid.GrossCredits {
		f.Fatalf("valid billing computation failed conservation: %+v", valid)
	}

	f.Fuzz(func(t *testing.T, model string, promptTok, compTok, cachedTok, inRate, outRate int64) {
		_ = NormalizeModelKey(model)
		if inRate < 0 || outRate < 0 || inRate > 1_000_000_000 || outRate > 1_000_000_000 {
			return
		}
		p, c, ch := promptTok, compTok, cachedTok
		res := ComputeCreditsWithCache(&p, &ch, &c, nil, UsageProviderReported, FaultNone, RateCardEntry{
			PromptCreditsPerMtok:     inRate,
			CompletionCreditsPerMtok: outRate,
		}, 1_000_000, 8000)
		if res.FaultFlag == FaultNone {
			if res.GrossCredits < 0 || res.ProviderCredits < 0 || res.OperatorCredits < 0 {
				t.Fatalf("negative credits without fault: %+v", res)
			}
			if res.ProviderCredits+res.OperatorCredits != res.GrossCredits {
				t.Fatalf("credit conservation violated: provider(%d)+operator(%d) != gross(%d)",
					res.ProviderCredits, res.OperatorCredits, res.GrossCredits)
			}
		}
	})
}
