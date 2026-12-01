package ws

import (
	"encoding/json"
	"reflect"
	"testing"

	"github.com/augstar/macprovider-coordinator/internal/pool"
)

func TestParseProbedCapabilities_HelloAuthAndHeartbeat(t *testing.T) {
	caps := []pool.ProbedCapability{
		{
			ModelID:      "qwen/qwen3.5-27b",
			Params:       []string{"tools", "json_object", "unknown_param", "reasoning"},
			ProbedAtUnix: 1700000123,
		},
	}
	wantParams := []string{pool.ProbedParamJSONObject, pool.ProbedParamReasoning, pool.ProbedParamTools}

	// 1. AuthRequest -> Hello projection
	auth := validAuthRequestInitial()
	auth["probed_capabilities"] = caps
	req, _, field, err := ParseAuthRequest(mustAuthJSON(t, auth))
	if err != nil {
		t.Fatalf("ParseAuthRequest failed (field=%s): %v", field, err)
	}
	if len(req.Hello().ProbedCapabilities) != 1 || !reflect.DeepEqual(req.Hello().ProbedCapabilities[0].Params, wantParams) {
		t.Fatalf("auth Hello() ProbedCapabilities = %+v, want params %v", req.Hello().ProbedCapabilities, wantParams)
	}

	// 2. Hello
	hello := map[string]any{
		"type":                    "hello",
		"version":                 1,
		"tier":                    1,
		"provider_id":             "p1",
		"hostname":                "studio-1",
		"model_id":                "qwen/qwen3.5-27b",
		"model_params_b":          27.0,
		"ram_gb":                  64,
		"max_context_tokens":      32768,
		"max_concurrency":         1,
		"throughput_tps_estimate": 1.0,
		"binary_version":          "999.0.0",
		"attestation":             nil,
		"probed_capabilities":     caps,
	}
	h, field, err := ParseHello(mustAuthJSON(t, hello))
	if err != nil {
		t.Fatalf("ParseHello failed (field=%s): %v", field, err)
	}
	if len(h.ProbedCapabilities) != 1 || !reflect.DeepEqual(h.ProbedCapabilities[0].Params, wantParams) {
		t.Fatalf("hello ProbedCapabilities = %+v, want params %v", h.ProbedCapabilities, wantParams)
	}

	// 3. Heartbeat
	heartbeat := map[string]any{
		"type":                       "heartbeat",
		"status":                     "ready",
		"model_id":                   "qwen/qwen3.5-27b",
		"model_params_b":             27.0,
		"ram_gb":                     64,
		"max_context_tokens":         32768,
		"max_concurrency":            1,
		"slots_free":                 1,
		"slots_total":                1,
		"throughput_tps_estimate":    1.0,
		"requests_served_since_last": 0,
		"avg_latency_ms_since_last":  0.0,
		"throughput_tps_since_last":  0.0,
		"probed_capabilities":        caps,
	}
	hb, _, field, err := ParseHeartbeat(mustAuthJSON(t, heartbeat))
	if err != nil {
		t.Fatalf("ParseHeartbeat failed (field=%s): %v", field, err)
	}
	if len(hb.ProbedCapabilities) != 1 || !reflect.DeepEqual(hb.ProbedCapabilities[0].Params, wantParams) {
		t.Fatalf("heartbeat ProbedCapabilities = %+v, want params %v", hb.ProbedCapabilities, wantParams)
	}

	raw, _ := json.Marshal(pool.Provider{ProbedCapabilities: hb.ProbedCapabilities})
	var projection map[string]json.RawMessage
	_ = json.Unmarshal(raw, &projection)
	if len(projection["probed_capabilities"]) == 0 {
		t.Fatal("pool.Provider JSON projection lost probed_capabilities")
	}
}
