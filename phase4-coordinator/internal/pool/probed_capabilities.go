package pool

import (
	"slices"
	"strings"
)

// Canonical live-probed parameter capability names (Related: #2560 Track 2).
const (
	ProbedParamTools      = "tools"
	ProbedParamJSONObject = "json_object"
	ProbedParamJSONSchema = "json_schema"
	ProbedParamLogprobs   = "logprobs"
	ProbedParamReasoning  = "reasoning"
)

// ProbedCapability records the parameter capabilities a provider verified via
// lightweight live probes against its loaded runtime before advertising
// readiness for ModelID.
type ProbedCapability struct {
	ModelID      string   `json:"model_id"`
	Params       []string `json:"params"`
	ProbedAtUnix int64    `json:"probed_at_unix,omitempty"`
}

// IsValidProbedParam reports whether param is a canonical probed capability name.
func IsValidProbedParam(param string) bool {
	switch strings.ToLower(strings.TrimSpace(param)) {
	case ProbedParamTools, ProbedParamJSONObject, ProbedParamJSONSchema, ProbedParamLogprobs, ProbedParamReasoning:
		return true
	default:
		return false
	}
}

// NormalizeProbedCapabilities canonicalizes, deduplicates by ModelID (keeping
// the newest ProbedAtUnix, or latest entry on tie), and filters unknown params.
func NormalizeProbedCapabilities(in []ProbedCapability) []ProbedCapability {
	if len(in) == 0 {
		return nil
	}
	byModel := make(map[string]int, len(in))
	out := make([]ProbedCapability, 0, len(in))
	for _, entry := range in {
		modelID := strings.TrimSpace(entry.ModelID)
		if modelID == "" {
			continue
		}
		seen := make(map[string]struct{}, len(entry.Params))
		params := make([]string, 0, len(entry.Params))
		for _, raw := range entry.Params {
			p := strings.ToLower(strings.TrimSpace(raw))
			if !IsValidProbedParam(p) {
				continue
			}
			if _, dup := seen[p]; dup {
				continue
			}
			seen[p] = struct{}{}
			params = append(params, p)
		}
		slices.Sort(params)
		normalized := ProbedCapability{
			ModelID:      modelID,
			Params:       params,
			ProbedAtUnix: entry.ProbedAtUnix,
		}
		key := strings.ToLower(modelID)
		if idx, exists := byModel[key]; exists {
			if normalized.ProbedAtUnix >= out[idx].ProbedAtUnix {
				out[idx] = normalized
			}
		} else {
			byModel[key] = len(out)
			out = append(out, normalized)
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

// SupportsProbedParam reports whether p's live capability probe verified
// support for param on modelID.
//
// Backwards compatibility: if p has never reported ProbedCapabilities (legacy
// CLI release where ProbedCapabilitiesReported == false and ProbedCapabilities
// is empty), SupportsProbedParam returns true so legacy providers remain
// routable. Once a provider has reported ProbedCapabilities, absence on a
// subsequent heartbeat or model swap withdraws capabilities (fails closed).
func (p *Provider) SupportsProbedParam(modelID, param string) bool {
	if p == nil {
		return false
	}
	targetParam := strings.ToLower(strings.TrimSpace(param))
	if targetParam == "" {
		return true
	}
	if !p.ProbedCapabilitiesReported && len(p.ProbedCapabilities) == 0 {
		return true
	}
	targetModel := strings.TrimSpace(modelID)
	if targetModel == "" {
		targetModel = strings.TrimSpace(p.ModelID)
	}
	for _, cap := range p.ProbedCapabilities {
		if !strings.EqualFold(strings.TrimSpace(cap.ModelID), targetModel) {
			continue
		}
		for _, supported := range cap.Params {
			if strings.EqualFold(strings.TrimSpace(supported), targetParam) {
				return true
			}
		}
		return false
	}
	// Provider previously opted into live probing, so a missing entry for
	// targetModel withdraws guarantees (fail closed).
	return false
}

// SupportsAllProbedParams returns true iff every required param is supported
// by p for modelID.
func (p *Provider) SupportsAllProbedParams(modelID string, required []string) bool {
	if p == nil {
		return false
	}
	for _, req := range required {
		if !p.SupportsProbedParam(modelID, req) {
			return false
		}
	}
	return true
}
