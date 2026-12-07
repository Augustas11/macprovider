package config

import (
	"fmt"
	"net/url"
	"strings"
)

// AffiliateConfig governs the lifetime Base USDC referral & affiliate program
// (#2710). All credit amounts are in micro-USD (1 USDC = 1_000_000 credits).
type AffiliateConfig struct {
	Enabled                   bool             `yaml:"enabled"`
	PublicBaseURL             string           `yaml:"public_base_url"`
	StarterFleetBps           int64            `yaml:"starter_fleet_bps"`
	StarterRoutedBps          int64            `yaml:"starter_routed_bps"`
	PartnerFleetBps           int64            `yaml:"partner_fleet_bps"`
	PartnerRoutedBps          int64            `yaml:"partner_routed_bps"`
	MaxNetMarginShareBps      int64            `yaml:"max_net_margin_share_bps"`
	DefaultRoutedMarginBps    int64            `yaml:"default_routed_margin_bps"`
	RoutedMarginBpsByModel    map[string]int64 `yaml:"routed_margin_bps_by_model"`
	SettlementHoldDays        int              `yaml:"settlement_hold_days"`
	PartnerMinPayingReferrals int              `yaml:"partner_min_paying_referrals"`
	MinWithdrawalCredits      int64            `yaml:"min_withdrawal_credits"`
	FirstDepositBonusBps      int64            `yaml:"first_deposit_bonus_bps"`
	FirstDepositBonusCap      int64            `yaml:"first_deposit_bonus_cap_credits"`
	CreditConversionBonusBps  int64            `yaml:"credit_conversion_bonus_bps"`
}

// DefaultAffiliateConfig returns the margin-safe defaults for #2710.
func DefaultAffiliateConfig() AffiliateConfig {
	return AffiliateConfig{
		Enabled:                   true,
		PublicBaseURL:             "https://malibu.tech",
		StarterFleetBps:           1000, // 10%
		StarterRoutedBps:          500,  // 5%
		PartnerFleetBps:           2000, // 20%
		PartnerRoutedBps:          1000, // 10%
		MaxNetMarginShareBps:      5000, // capped <= 50% of net operator margin
		DefaultRoutedMarginBps:    2000, // conservative default margin estimate for routed models
		RoutedMarginBpsByModel:    map[string]int64{},
		SettlementHoldDays:        7,
		PartnerMinPayingReferrals: 5,
		MinWithdrawalCredits:      10_000_000, // $10.00 Base USDC
		FirstDepositBonusBps:      1000,       // +10%
		FirstDepositBonusCap:      20_000_000, // $20.00 max bonus
		CreditConversionBonusBps:  1000,       // +10% bonus when converting to Malibu credit
	}
}

// WithDefaults fills omitted non-boolean fields on zero-initialized configs.
func (a AffiliateConfig) WithDefaults() AffiliateConfig {
	def := DefaultAffiliateConfig()
	if strings.TrimSpace(a.PublicBaseURL) == "" {
		a.PublicBaseURL = def.PublicBaseURL
	}
	if a.StarterFleetBps == 0 {
		a.StarterFleetBps = def.StarterFleetBps
	}
	if a.StarterRoutedBps == 0 {
		a.StarterRoutedBps = def.StarterRoutedBps
	}
	if a.PartnerFleetBps == 0 {
		a.PartnerFleetBps = def.PartnerFleetBps
	}
	if a.PartnerRoutedBps == 0 {
		a.PartnerRoutedBps = def.PartnerRoutedBps
	}
	if a.MaxNetMarginShareBps == 0 {
		a.MaxNetMarginShareBps = def.MaxNetMarginShareBps
	}
	if a.DefaultRoutedMarginBps == 0 {
		a.DefaultRoutedMarginBps = def.DefaultRoutedMarginBps
	}
	if a.RoutedMarginBpsByModel == nil {
		a.RoutedMarginBpsByModel = map[string]int64{}
	}
	if a.SettlementHoldDays == 0 {
		a.SettlementHoldDays = def.SettlementHoldDays
	}
	if a.PartnerMinPayingReferrals == 0 {
		a.PartnerMinPayingReferrals = def.PartnerMinPayingReferrals
	}
	if a.MinWithdrawalCredits == 0 {
		a.MinWithdrawalCredits = def.MinWithdrawalCredits
	}
	if a.FirstDepositBonusBps == 0 {
		a.FirstDepositBonusBps = def.FirstDepositBonusBps
	}
	if a.FirstDepositBonusCap == 0 {
		a.FirstDepositBonusCap = def.FirstDepositBonusCap
	}
	if a.CreditConversionBonusBps == 0 {
		a.CreditConversionBonusBps = def.CreditConversionBonusBps
	}
	return a
}

func (c Config) validateAffiliate() error {
	a := c.Affiliate
	if !a.Enabled {
		return nil
	}
	if u, err := url.Parse(strings.TrimSpace(a.PublicBaseURL)); err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Host == "" {
		return fmt.Errorf("affiliate.public_base_url must be a valid http(s) URL")
	}
	for name, bps := range map[string]int64{
		"starter_fleet_bps":           a.StarterFleetBps,
		"starter_routed_bps":          a.StarterRoutedBps,
		"partner_fleet_bps":           a.PartnerFleetBps,
		"partner_routed_bps":          a.PartnerRoutedBps,
		"default_routed_margin_bps":   a.DefaultRoutedMarginBps,
		"first_deposit_bonus_bps":     a.FirstDepositBonusBps,
		"credit_conversion_bonus_bps": a.CreditConversionBonusBps,
	} {
		if bps < 0 || bps > 10000 {
			return fmt.Errorf("affiliate.%s must be in [0, 10000]", name)
		}
	}
	if a.MaxNetMarginShareBps <= 0 || a.MaxNetMarginShareBps > 5000 {
		return fmt.Errorf("affiliate.max_net_margin_share_bps must be in [1, 5000]")
	}
	for model, bps := range a.RoutedMarginBpsByModel {
		if strings.TrimSpace(model) == "" || bps < 0 || bps > 10000 {
			return fmt.Errorf("affiliate.routed_margin_bps_by_model[%q] must have non-empty key and bps in [0, 10000]", model)
		}
	}
	if a.SettlementHoldDays < 1 || a.SettlementHoldDays > 90 {
		return fmt.Errorf("affiliate.settlement_hold_days must be in [1, 90]")
	}
	if a.PartnerMinPayingReferrals < 1 || a.PartnerMinPayingReferrals > 1000 {
		return fmt.Errorf("affiliate.partner_min_paying_referrals must be in [1, 1000]")
	}
	if a.MinWithdrawalCredits <= 0 || a.FirstDepositBonusCap < 0 {
		return fmt.Errorf("affiliate withdrawal minimum must be > 0 and bonus cap >= 0")
	}
	return nil
}
