package buyer_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/buyer"
	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/modelidentity"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/tier2"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
	"github.com/rs/zerolog"
)

// heldSelectionModel has a tool grammar, so a request declaring tools routes.
const heldSelectionModel = "qwen3-held-selection"

// heldSelectionBilledCompletion streams a held tool-selection request through a native
// provider that answers "ok" (or, unless toolChoice is "none", calls
// read{"path":"Makefile"}), after reasoning when it is non-empty, and signs a
// normal_done receipt for the reported usage, and returns the completion the buyer is debited and the provider
// credited (SPEC-005 §5.3, §6.8).
func heldSelectionBilledCompletion(t *testing.T, toolChoice, reasoning string, completion int64) (billed, gross int64) {
	t.Helper()
	const prompt, limit = int64(5), int64(4096)
	tier2.ResetForTest()
	t.Cleanup(tier2.ResetForTest)
	raw, pubkey := routeSnapshotCatalogFixtureForModel(t, "held-selection-ceiling", heldSelectionModel, time.Now().UTC().Add(time.Hour))
	if err := tier2.Configure(config.Tier2Config{ObserveEnabled: true, CatalogPath: writeRouteSnapshotCatalog(t, raw), CatalogPublicKey: pubkey, RequireHashVerified: true}, zerolog.Nop()); err != nil {
		t.Fatal(err)
	}
	reqLog, dbPath := openBuyerRequestLog(t)
	t.Cleanup(func() { _ = reqLog.Close() })
	store, err := billing.NewStore(reqLog.DB())
	if err != nil {
		t.Fatal(err)
	}
	setSettlementModeForTest(store, billing.RouteSnapshotModeEnforce)
	cfg := config.Default().Rewards
	snapshotID, err := store.InsertConfigSnapshot(context.Background(), cfg, time.Unix(1716768000, 0).UTC())
	if err != nil {
		t.Fatal(err)
	}
	pub, key, _ := ed25519.GenerateKey(nil)
	registry := pool.NewRegistry(nil)
	now := time.Now().UTC()
	registry.Register(&pool.Provider{
		ProviderID: "p1", AssignedID: "session-1", Hostname: "p1.local", ModelID: heldSelectionModel, ModelParamsB: 7, RAMGB: 16,
		MaxContextTokens: 20000, MaxConcurrency: 1, SlotsFree: 1, SlotsTotal: 1, ThroughputTPSEstimate: 20,
		EndpointURL: "ws://provider.local", Tier: pool.TierPinned, InferencePath: pool.InferencePathWSTunneled, State: pool.StateReady,
		LastHeartbeatAt: now, ConnectedAt: now, BinaryVersion: "0.1.0", ModelHash: buyerTestHash, ModelHashAlgorithm: modelidentity.SnapshotManifestV1,
		ExpectedModelHash: buyerTestHash, HashStatus: pool.HashStatusVerified, ReceiptPubkey: pub,
		ToolSelectionCapabilities: []pool.ToolSelectionCapability{{ModelID: heldSelectionModel, Runtime: "mlx_cache", Modes: []string{"none", "required", "named"}, Validation: "schema-holdback-v1", SchemaProfiles: []string{"ordinary-parameters-v1"}}},
	}, nil)
	slots := 1
	registry.ApplyStateUpdate("p1", "session-1", pool.StateUpdate{State: pool.StateReady, SlotsFree: &slots, At: now})
	server := buyer.NewServer(registry, zerolog.Nop(), time.Unix(1716768000, 0),
		buyer.WithGatewayServiceToken("operator-key"), buyer.WithRequestLog(reqLog), buyer.WithBilling(store, cfg), buyer.WithBillingSnapshotID(snapshotID),
		buyer.WithRelay(func(context.Context, pool.Provider, string, []byte, bool) (*providerws.RelayStream, error) {
			t.Error("dispatched without settlement metadata")
			return nil, fmt.Errorf("unexpected relay")
		}, 5*time.Second),
		buyer.WithSettlementRelay(func(ctx context.Context, p pool.Provider, requestID string, _ []byte, stream bool, meta *providerws.SettlementReceiptMetadata) (*providerws.RelayStream, error) {
			ts := time.Now().UTC().UnixMilli()
			finish := "stop"
			out := billing.SettlementOutput{Content: "ok", Available: true, FinishReason: &finish, OutputPrefixStartByte: meta.OutputPrefixStartByte,
				OutputPrefixEndByte: meta.OutputPrefixStartByte + billing.SettlementDeliveredOutputBytes("ok"), TerminalState: billing.TerminalStateNormalDone}
			answer := `data: {"id":"c","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"ok"},"finish_reason":"stop"}]}` + "\n\n"
			if toolChoice != `"none"` {
				finish = "tool_calls"
				out.Content, out.OutputPrefixEndByte = "", meta.OutputPrefixStartByte
				out.ToolCalls = []billing.SettlementToolCall{{ID: "call_0123456789abcdef", Type: "function", Name: "read", Arguments: `{"path":"Makefile"}`}}
				answer = `data: {"id":"c","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_0123456789abcdef","type":"function","function":{"name":"read","arguments":"{\"path\":\"Makefile\"}"}}]},"finish_reason":null}]}` + "\n\n" +
					`data: {"id":"c","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}` + "\n\n"
			}
			usage := fmt.Sprintf(`{"prompt_tokens":%d,"completion_tokens":%d,"total_tokens":%d}`, prompt, completion, prompt+completion)
			ch := make(chan providerws.InferenceResponseChunk, 1)
			var held string
			if reasoning != "" {
				delta, _ := json.Marshal(map[string]string{"reasoning_content": reasoning})
				held = `data: {"id":"c","object":"chat.completion.chunk","choices":[{"index":0,"delta":` + string(delta) + `,"finish_reason":null}]}` + "\n\n"
			}
			ch <- providerws.InferenceResponseChunk{Type: "inference_response_chunk", RequestID: requestID, Data: held + answer +
				`data: {"id":"c","object":"chat.completion.chunk","choices":[],"usage":` + usage + `}` + "\n\ndata: [DONE]\n\n"}
			close(ch)
			done := make(chan providerws.InferenceResponseEnd, 1)
			go func() {
				time.Sleep(50 * time.Millisecond)
				done <- providerws.InferenceResponseEnd{Type: "inference_response_end", RequestID: requestID, Status: "complete", ChunksSent: 1, Usage: json.RawMessage(usage), TerminalStateTSUnixMS: ts, Receipt: normalDoneReceipt(t, key, meta, out, prompt, completion, ts)}
			}()
			return &providerws.RelayStream{RequestID: requestID, Chunks: ch, Done: done, Errors: make(chan error, 1)}, nil
		}))
	body := `{"model":"` + heldSelectionModel + `","stream":true,"max_tokens":4096,"messages":[{"role":"user","content":"hi"}],"temperature":0.000001,"top_p":0.5,"presence_penalty":0,"frequency_penalty":0,"tools":[{"type":"function","function":{"name":"read","parameters":{"type":"object","properties":{"path":{"type":"string"}},"required":["path"],"additionalProperties":false}}}],"tool_choice":` + toolChoice + `}`
	req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", bytes.NewReader([]byte(body)))
	req.Header.Set("Authorization", "Bearer operator-key")
	req.Header.Set("X-MacProvider-Account", "acct_gateway")
	req.Header.Set("X-MacProvider-Internal-Max-Output-Tokens", fmt.Sprint(limit))
	rr := httptest.NewRecorder()
	server.Handler().ServeHTTP(rr, req)
	want := []byte(`"ok"`)
	if toolChoice != `"none"` {
		want = []byte("Makefile")
	}
	if rr.Code != http.StatusOK || !bytes.Contains(rr.Body.Bytes(), want) || (reasoning != "" && !bytes.Contains(rr.Body.Bytes(), []byte(`"reasoning_content"`))) {
		t.Fatalf("status=%d body=%s", rr.Code, rr.Body)
	}
	ev := queryBuyerCancelEvidence(t, dbPath)
	if ev.settlementOutcome != "verified" || ev.ledgerQuarantined {
		t.Fatalf("verdict=%s/%s quarantined=%v, want a verified credit", ev.settlementOutcome, ev.receiptResult, ev.ledgerQuarantined)
	}
	fin, ok, err := store.RequestSettlementFinalityForAccount(context.Background(), "acct_gateway", finalityRequestID(t, dbPath), time.Now().UTC().UnixMilli())
	if err != nil || !ok {
		t.Fatalf("finality ok=%v err=%v", ok, err)
	}
	return fin.CompletionTokens, ev.ledgerGross
}

// A held tool selection's billed completion follows the text the buyer
// received, not the output limit.
func TestHeldToolSelectionCompletionIsBoundedByText(t *testing.T) {
	ceiling := buyer.TextCompletionCeilingForTest("ok")
	if ceiling >= 4096 {
		t.Fatalf("held ceiling for \"ok\"=%d, want it below the output limit", ceiling)
	}
	// The provider credit is priced on the same clamped count as the debit.
	_, cappedGross := heldSelectionBilledCompletion(t, `"none"`, "", ceiling)
	for _, tc := range []struct {
		name     string
		reported int64
		want     int64
	}{
		{name: "zero", reported: 0, want: 0},
		{name: "honest", reported: 1, want: 1},
		{name: "honest_at_ceiling", reported: ceiling, want: ceiling},
		{name: "inflated_to_limit", reported: 4096, want: ceiling},
		{name: "forged_past_limit", reported: 1 << 40, want: ceiling},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, gross := heldSelectionBilledCompletion(t, `"none"`, "", tc.reported)
			if got != tc.want {
				t.Fatalf("billed completion=%d, want %d (reported %d)", got, tc.want, tc.reported)
			}
			if tc.want == ceiling && gross != cappedGross {
				t.Fatalf("gross credits=%d, want %d: the credit follows the clamped count", gross, cappedGross)
			}
		})
	}
}

// Reasoning the provider sends on a held selection reaches the buyer and
// raises the ceiling by exactly that text; a count past it is clamped.
func TestHeldToolSelectionReasoningIsBilledAsDeliveredText(t *testing.T) {
	reasoning := strings.Repeat("think about the answer ", 40)
	for _, mode := range []struct{ name, choice, answer string }{
		{name: "none", choice: `"none"`, answer: "ok"},
		{name: "required", choice: `"required"`, answer: buyer.ToolCallMarkupForTest + `read{"path":"Makefile"}`},
		{name: "named", choice: `{"type":"function","function":{"name":"read"}}`, answer: buyer.ToolCallMarkupForTest + `read{"path":"Makefile"}`},
	} {
		plain := buyer.TextCompletionCeilingForTest(mode.answer)
		ceiling := buyer.TextCompletionCeilingForTest(reasoning + mode.answer)
		if ceiling <= plain || ceiling >= 4096 {
			t.Fatalf("%s: ceiling with reasoning=%d, want between %d and the output limit", mode.name, ceiling, plain)
		}
		for _, tc := range []struct {
			name      string
			reasoning string
			reported  int64
			want      int64
		}{
			{name: "honest", reasoning: reasoning, reported: ceiling - 1, want: ceiling - 1},
			{name: "inflated_to_limit", reasoning: reasoning, reported: 4096, want: ceiling},
			{name: "forged_past_limit", reasoning: reasoning, reported: 1 << 40, want: ceiling},
			{name: "no_reasoning_sent", reported: 4096, want: plain},
		} {
			t.Run(mode.name+"/"+tc.name, func(t *testing.T) {
				if got, _ := heldSelectionBilledCompletion(t, mode.choice, tc.reasoning, tc.reported); got != tc.want {
					t.Fatalf("billed completion=%d, want %d (reported %d)", got, tc.want, tc.reported)
				}
			})
		}
	}
}
