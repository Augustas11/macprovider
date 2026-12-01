package buyer

import (
	"encoding/json"
	"reflect"
	"testing"

	"github.com/augstar/macprovider-coordinator/internal/pool"
)

func TestRequiredProbedParamsAndCandidateFilter(t *testing.T) {
	req := chatRequest{
		Model:         "qwen/qwen3.5-27b",
		declaresTools: true,
		raw:           json.RawMessage(`{"model":"qwen/qwen3.5-27b","response_format":{"type":"json_schema"},"logprobs":true,"reasoning_effort":"high"}`),
	}
	got := requiredProbedParams(req)
	want := []string{
		pool.ProbedParamTools,
		pool.ProbedParamJSONSchema,
		pool.ProbedParamLogprobs,
		pool.ProbedParamReasoning,
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("requiredProbedParams = %v, want %v", got, want)
	}

	// reasoning_effort: "none" should NOT require reasoning.
	noReasonReq := chatRequest{
		Model: "qwen/qwen3.5-27b",
		raw:   json.RawMessage(`{"model":"qwen/qwen3.5-27b","reasoning_effort":"none","logprobs":false}`),
	}
	if params := requiredProbedParams(noReasonReq); len(params) != 0 {
		t.Fatalf("expected no required params for reasoning_effort=none/logprobs=false, got %v", params)
	}

	// Filtering keeps legacy providers (no ProbedCapabilities) + matching probed providers,
	// and drops probed providers that failed a required param.
	legacy := pool.Provider{ProviderID: "legacy-1", ModelID: "qwen/qwen3.5-27b"}
	probedOK := pool.Provider{
		ProviderID:                 "probed-ok",
		ModelID:                    "qwen/qwen3.5-27b",
		ProbedCapabilitiesReported: true,
		ProbedCapabilities: []pool.ProbedCapability{{
			ModelID: "qwen/qwen3.5-27b",
			Params:  []string{pool.ProbedParamTools, pool.ProbedParamJSONSchema, pool.ProbedParamLogprobs, pool.ProbedParamReasoning},
		}},
	}
	probedMissingLogprobs := pool.Provider{
		ProviderID:                 "probed-no-logprobs",
		ModelID:                    "qwen/qwen3.5-27b",
		ProbedCapabilitiesReported: true,
		ProbedCapabilities: []pool.ProbedCapability{{
			ModelID: "qwen/qwen3.5-27b",
			Params:  []string{pool.ProbedParamTools, pool.ProbedParamJSONSchema, pool.ProbedParamReasoning},
		}},
	}

	filtered, rejected := filterProbedCapabilityCandidates([]pool.Provider{legacy, probedOK, probedMissingLogprobs}, req)
	if rejected {
		t.Fatal("expected compatible candidates to remain")
	}
	if len(filtered) != 2 || filtered[0].ProviderID != "legacy-1" || filtered[1].ProviderID != "probed-ok" {
		t.Fatalf("filtered = %+v, want [legacy-1, probed-ok]", filtered)
	}

	// When only an incompatible probed provider exists, reject cleanly.
	_, rejected = filterProbedCapabilityCandidates([]pool.Provider{probedMissingLogprobs}, req)
	if !rejected {
		t.Fatal("expected rejection when only incompatible probed provider is present")
	}
}
