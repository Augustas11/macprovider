package buyer

import (
	"encoding/json"
	"reflect"
	"strings"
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

	// Independent field parsing: a malformed reasoning_effort (number instead of string)
	// must NOT skip response_format/logprobs detection.
	malformedFieldReq := chatRequest{
		Model: "qwen/qwen3.5-27b",
		raw:   json.RawMessage(`{"model":"qwen/qwen3.5-27b","response_format":{"type":"json_schema"},"logprobs":true,"reasoning_effort":1}`),
	}
	gotMalformed := requiredProbedParams(malformedFieldReq)
	wantMalformed := []string{pool.ProbedParamJSONSchema, pool.ProbedParamLogprobs}
	if !reflect.DeepEqual(gotMalformed, wantMalformed) {
		t.Fatalf("independent field parsing = %v, want %v", gotMalformed, wantMalformed)
	}

	// reasoning_effort: "none" should NOT require reasoning.
	noReasonReq := chatRequest{
		Model: "qwen/qwen3.5-27b",
		raw:   json.RawMessage(`{"model":"qwen/qwen3.5-27b","reasoning_effort":"none","logprobs":false}`),
	}
	if params := requiredProbedParams(noReasonReq); len(params) != 0 {
		t.Fatalf("expected no required params for reasoning_effort=none/logprobs=false, got %v", params)
	}

	// Model-scoped filtering: an unrelated legacy provider serving model-other
	// must NOT suppress rejection for qwen/qwen3.5-27b when all qwen providers fail.
	unrelatedLegacy := pool.Provider{ProviderID: "other-legacy", ModelID: "model-other"}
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
	matchQwen := func(p pool.Provider) bool {
		return strings.EqualFold(p.ModelID, "qwen/qwen3.5-27b")
	}

	filtered, rejected := filterProbedCapabilityCandidatesForModel([]pool.Provider{legacy, probedOK, probedMissingLogprobs}, req, matchQwen)
	if rejected {
		t.Fatal("expected compatible candidates to remain")
	}
	if len(filtered) != 2 || filtered[0].ProviderID != "legacy-1" || filtered[1].ProviderID != "probed-ok" {
		t.Fatalf("filtered = %+v, want [legacy-1, probed-ok]", filtered)
	}

	// Unrelated legacy provider does NOT suppress rejection for requested model.
	_, rejected = filterProbedCapabilityCandidatesForModel([]pool.Provider{unrelatedLegacy, probedMissingLogprobs}, req, matchQwen)
	if !rejected {
		t.Fatal("expected model-scoped rejection when only incompatible provider serves requested model")
	}

	// Requesting an unserved model does NOT produce a spurious capability rejection.
	_, rejected = filterProbedCapabilityCandidatesForModel([]pool.Provider{probedMissingLogprobs}, req, func(p pool.Provider) bool {
		return strings.EqualFold(p.ModelID, "unserved-model")
	})
	if rejected {
		t.Fatal("expected no capability rejection when requested model has zero candidates")
	}
}
