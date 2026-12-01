package pool

import "strings"

// Two-tier weight verification constants (Related: #2560 Track 1).
//
// VerificationTierVerified means the provider's model weights match a verified
// catalog/HF commit and may participate in global pool routing.
// VerificationTierCustom means the provider is serving an uncatalogued,
// fine-tuned, or custom-quantized BYOM model: it is excluded from global pool
// routing and may only be reached via explicit pinned-provider requests.
const (
	VerificationTierVerified = "verified"
	VerificationTierCustom   = "custom"
)

// NormalizeVerificationTier canonicalizes a verification tier wire string.
// Empty or unrecognized values normalize to VerificationTierVerified for
// backwards compatibility with existing providers.
func NormalizeVerificationTier(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case VerificationTierCustom:
		return VerificationTierCustom
	default:
		return VerificationTierVerified
	}
}

// IsCustomVerificationTier reports whether the provider is serving a custom
// (unpooled, pinned-only) model.
func (p Provider) IsCustomVerificationTier() bool {
	return strings.EqualFold(strings.TrimSpace(p.VerificationTier), VerificationTierCustom)
}
