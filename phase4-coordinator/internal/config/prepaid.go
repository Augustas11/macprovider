package config

import (
	"fmt"
	"net/url"
	"regexp"
	"strings"
)

// PrepaidConfig is the SPEC-052 wallet top-up. PayTo is the Base address that
// receives buyers' USDC; without it no payment is taken. Values apply at
// coordinator start.
type PrepaidConfig struct {
	PayTo          string   `yaml:"pay_to"`
	FacilitatorURL string   `yaml:"facilitator_url"`
	RPCURLs        []string `yaml:"rpc_urls"`
}

var evmAddressPattern = regexp.MustCompile(`^0x[0-9a-fA-F]{40}$`)

func (c Config) validatePrepaid() error {
	p := c.Prepaid
	if p.PayTo == "" {
		return nil
	}
	if !evmAddressPattern.MatchString(p.PayTo) {
		return fmt.Errorf("prepaid.pay_to must be a 0x address")
	}
	hosts := map[string]bool{}
	for i, raw := range append([]string{p.FacilitatorURL}, p.RPCURLs...) {
		if u, err := url.Parse(raw); err != nil || u.Scheme != "https" || u.Host == "" {
			return fmt.Errorf("prepaid.facilitator_url and prepaid.rpc_urls must be https URLs")
		} else if i > 0 {
			hosts[strings.ToLower(u.Hostname())] = true
		}
	}
	// One endpoint alone could invent a payment.
	if len(hosts) < 2 || len(hosts) != len(p.RPCURLs) {
		return fmt.Errorf("prepaid.rpc_urls needs at least two endpoints, each on its own host")
	}
	return nil
}
