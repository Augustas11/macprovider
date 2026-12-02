package buyer

import (
	"encoding/json"
	"net/http"
	"strings"

	"github.com/augstar/macprovider-coordinator/internal/pool"
)

// requiredProbedParams extracts the canonical parameter capability names
// required by req (Related: #2560 Track 2). Each field is decoded
// independently so a type mismatch on one field cannot bypass checks on others.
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
		var fields map[string]json.RawMessage
		if err := json.Unmarshal(req.raw, &fields); err == nil {
			if rawRF, ok := fields["response_format"]; ok {
				var rf struct {
					Type string `json:"type"`
				}
				if err := json.Unmarshal(rawRF, &rf); err == nil {
					switch strings.ToLower(strings.TrimSpace(rf.Type)) {
					case "json_object":
						add(pool.ProbedParamJSONObject)
					case "json_schema":
						add(pool.ProbedParamJSONSchema)
					}
				}
			}
			if rawLP, ok := fields["logprobs"]; ok {
				var lp bool
				if err := json.Unmarshal(rawLP, &lp); err == nil && lp {
					add(pool.ProbedParamLogprobs)
				}
			}
			if rawRE, ok := fields["reasoning_effort"]; ok {
				var effort string
				if err := json.Unmarshal(rawRE, &effort); err == nil {
					effort = strings.ToLower(strings.TrimSpace(effort))
					if effort != "" && effort != "none" {
						add(pool.ProbedParamReasoning)
					}
				}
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

// filterProbedCapabilityCandidatesForModel removes providers whose live probe
// rejected any required parameter, and reports rejected=true iff at least one
// provider matched req.Model before filtering and zero matching providers
// remain afterward.
func filterProbedCapabilityCandidatesForModel(providers []pool.Provider, req chatRequest, matchesModel func(pool.Provider) bool) ([]pool.Provider, bool) {
	required := requiredProbedParams(req)
	if len(required) == 0 {
		return providers, false
	}
	matchedBefore := 0
	matchedAfter := 0
	compatible := make([]pool.Provider, 0, len(providers))
	for _, p := range providers {
		isModelMatch := matchesModel == nil || matchesModel(p)
		if isModelMatch {
			matchedBefore++
		}
		if p.SupportsAllProbedParams(p.ModelID, required) {
			compatible = append(compatible, p)
			if isModelMatch {
				matchedAfter++
			}
		}
	}
	if matchedBefore > 0 && matchedAfter == 0 {
		return nil, true
	}
	return compatible, false
}
