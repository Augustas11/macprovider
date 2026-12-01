package buyer

import (
	"encoding/json"
	"net/http"
	"strings"

	"github.com/augstar/macprovider-coordinator/internal/pool"
)

// requiredProbedParams extracts the canonical parameter capability names
// required by req (Related: #2560 Track 2).
func requiredProbedParams(req chatRequest) []string {
	var required []string
	add := func(param string) {
		for _, existing := range required {
			if existing == param {
				return
			}
		}
		required = append(required, param)
	}
	if req.declaresTools || req.toolSelection != nil {
		add(pool.ProbedParamTools)
	}
	if len(req.raw) > 0 {
		var envelope struct {
			ResponseFormat *struct {
				Type string `json:"type"`
			} `json:"response_format"`
			Logprobs        *bool  `json:"logprobs"`
			ReasoningEffort string `json:"reasoning_effort"`
		}
		if err := json.Unmarshal(req.raw, &envelope); err == nil {
			if envelope.ResponseFormat != nil {
				switch strings.ToLower(strings.TrimSpace(envelope.ResponseFormat.Type)) {
				case "json_object":
					add(pool.ProbedParamJSONObject)
				case "json_schema":
					add(pool.ProbedParamJSONSchema)
				}
			}
			if envelope.Logprobs != nil && *envelope.Logprobs {
				add(pool.ProbedParamLogprobs)
			}
			effort := strings.ToLower(strings.TrimSpace(envelope.ReasoningEffort))
			if effort != "" && effort != "none" {
				add(pool.ProbedParamReasoning)
			}
		}
	}
	return required
}

func unsupportedProbedCapabilityRouteError() *routeError {
	return &routeError{
		status:  http.StatusBadRequest,
		code:    "unsupported_probed_capability",
		message: "No compatible provider passed live capability probing for the requested parameters",
	}
}

func filterProbedCapabilityCandidates(providers []pool.Provider, req chatRequest) ([]pool.Provider, bool) {
	required := requiredProbedParams(req)
	if len(required) == 0 {
		return providers, false
	}
	compatible := make([]pool.Provider, 0, len(providers))
	for _, p := range providers {
		if p.SupportsAllProbedParams(p.ModelID, required) {
			compatible = append(compatible, p)
		}
	}
	if len(providers) > 0 && len(compatible) == 0 {
		return nil, true
	}
	return compatible, false
}
