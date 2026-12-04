package router

import (
	"bytes"
	"encoding/json"
	"os"
	"testing"
)

// Malibu.app exports these requests and its own tests pin the same file, so a
// renamed or removed field fails here before it breaks an exported swarm.
func TestSwarmAcceptsMalibuAppExports(t *testing.T) {
	data, err := os.ReadFile("../../../test/fixtures/swarm-hosted-requests.json")
	if err != nil {
		t.Fatal(err)
	}
	var fixture map[string]json.RawMessage
	if err := json.Unmarshal(data, &fixture); err != nil {
		t.Fatal(err)
	}
	if len(fixture) == 0 {
		t.Fatal("empty fixture")
	}
	for name, raw := range fixture {
		t.Run(name, func(t *testing.T) {
			var req swarmCompletionRequest
			dec := json.NewDecoder(bytes.NewReader(raw))
			dec.DisallowUnknownFields()
			if err := dec.Decode(&req); err != nil {
				t.Fatal(err)
			}
			if _, code, msg := validateSwarmSpecCommon(
				req.SwarmID, req.SwarmType, req.Agents, req.MaxLoops, req.RearrangeFlow, req.MaxTotalTokens, req.MaxTotalUSDMicro, req.Thresholds,
			); code != "" {
				t.Fatalf("%s: %s", code, msg)
			}
		})
	}
}
