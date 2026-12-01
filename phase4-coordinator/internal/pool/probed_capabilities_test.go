package pool

import (
	"reflect"
	"testing"
	"time"
)

func TestProbedCapabilities_NormalizeAndRouteSupport(t *testing.T) {
	caps := NormalizeProbedCapabilities([]ProbedCapability{
		{
			ModelID:      "qwen/qwen3.5-27b",
			Params:       []string{"TOOLS", "json_schema", "tools", "bogus_param", "reasoning"},
			ProbedAtUnix: 1700000000,
		},
		{
			ModelID: "   ",
			Params:  []string{"tools"},
		},
	})
	if len(caps) != 1 {
		t.Fatalf("len(caps) = %d, want 1", len(caps))
	}
	wantParams := []string{ProbedParamJSONSchema, ProbedParamReasoning, ProbedParamTools}
	if !reflect.DeepEqual(caps[0].Params, wantParams) {
		t.Fatalf("params = %v, want %v", caps[0].Params, wantParams)
	}

	// Legacy provider without ProbedCapabilities remains backwards-compatible.
	legacy := &Provider{ProviderID: "legacy-mac", ModelID: "qwen/qwen3.5-27b"}
	if !legacy.SupportsProbedParam("qwen/qwen3.5-27b", ProbedParamLogprobs) {
		t.Fatal("legacy provider without probed capabilities must remain eligible")
	}

	// Probed provider enforces its verified parameter matrix.
	probed := &Provider{
		ProviderID:         "probed-mac",
		ModelID:            "qwen/qwen3.5-27b",
		ProbedCapabilities: caps,
	}
	if !probed.SupportsAllProbedParams("qwen/qwen3.5-27b", []string{ProbedParamTools, ProbedParamReasoning}) {
		t.Fatal("expected probed provider to support tools + reasoning")
	}
	if probed.SupportsProbedParam("qwen/qwen3.5-27b", ProbedParamLogprobs) {
		t.Fatal("expected probed provider to reject unverified logprobs param")
	}

	// Duplicate ModelID entries deduplicate to the newest ProbedAtUnix.
	deduped := NormalizeProbedCapabilities([]ProbedCapability{
		{ModelID: "qwen/qwen3.5-27b", Params: []string{"tools", "logprobs"}, ProbedAtUnix: 100},
		{ModelID: "QWEN/QWEN3.5-27B", Params: []string{"tools"}, ProbedAtUnix: 200},
	})
	if len(deduped) != 1 || !reflect.DeepEqual(deduped[0].Params, []string{ProbedParamTools}) {
		t.Fatalf("duplicate ModelID dedup failed: %+v", deduped)
	}

	// Nil receiver fails closed for SupportsAllProbedParams even with empty required.
	var nilProvider *Provider
	if nilProvider.SupportsAllProbedParams("qwen/qwen3.5-27b", nil) {
		t.Fatal("nil provider must fail closed")
	}

	// Heartbeat absence withdraws ProbedCapabilities cleanly AND fails closed
	// (never upgrades a previously probed provider to all-params).
	r := NewRegistry(nil)
	p := &Provider{
		ProviderID:                 "p-cap",
		AssignedID:                 "s-cap",
		ModelID:                    "qwen/qwen3.5-27b",
		State:                      StateReady,
		MaxConcurrency:             1,
		SlotsFree:                  1,
		SlotsTotal:                 1,
		ProbedCapabilities:         caps,
		ProbedCapabilitiesReported: true,
	}
	r.Register(p, nil)
	res := r.ApplyHeartbeatDetailed("p-cap", "s-cap", HeartbeatUpdate{
		Status:             StateReady,
		ModelID:            "qwen/qwen3.5-27b",
		MaxConcurrency:     1,
		SlotsFree:          1,
		SlotsTotal:         1,
		At:                 time.Now(),
		ProbedCapabilities: nil,
	})
	if !res.OK || len(res.Provider.ProbedCapabilities) != 0 {
		t.Fatalf("expected heartbeat absence to clear probed capabilities, got %+v", res.Provider.ProbedCapabilities)
	}
	if res.Provider.SupportsProbedParam("qwen/qwen3.5-27b", ProbedParamTools) {
		t.Fatal("expected withdrawn probed capabilities to fail closed, not upgrade to allow-all")
	}

	// Custom verification tier cannot be self-promoted to verified on heartbeat.
	pCustom := &Provider{
		ProviderID:       "p-custom",
		AssignedID:       "s-custom",
		ModelID:          "custom/finetune",
		State:            StateReady,
		MaxConcurrency:   1,
		SlotsFree:        1,
		SlotsTotal:       1,
		VerificationTier: VerificationTierCustom,
	}
	r.Register(pCustom, nil)
	resCustom := r.ApplyHeartbeatDetailed("p-custom", "s-custom", HeartbeatUpdate{
		Status:           StateReady,
		ModelID:          "custom/finetune",
		MaxConcurrency:   1,
		SlotsFree:        1,
		SlotsTotal:       1,
		At:               time.Now(),
		VerificationTier: VerificationTierVerified,
	})
	if !resCustom.OK || !resCustom.Provider.IsCustomVerificationTier() {
		t.Fatalf("custom verification tier must not self-promote on heartbeat: %+v", resCustom.Provider.VerificationTier)
	}
}
