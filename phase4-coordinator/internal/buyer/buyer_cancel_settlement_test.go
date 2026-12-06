package buyer_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/buyer"
	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/tier2"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
	"github.com/rs/zerolog"
)

// buyerCancelReceipt signs the v0.4 buyer_cancel tuple an honest provider
// signs over the output the buyer received (SPEC-015 §N.5-§N.7).
func buyerCancelReceipt(t *testing.T, key ed25519.PrivateKey, meta *providerws.SettlementReceiptMetadata, content string, promptTokens, completionTokens, terminalTS int64) string {
	t.Helper()
	delivered := billing.SettlementDeliveredOutputBytes(content)
	outputHash, _, err := billing.SettlementOutput{
		Content:               content,
		Available:             true,
		OutputPrefixStartByte: meta.OutputPrefixStartByte,
		OutputPrefixEndByte:   meta.OutputPrefixStartByte + delivered,
		TerminalState:         billing.TerminalStateBuyerCancel,
	}.Digest()
	if err != nil {
		t.Fatalf("output digest: %v", err)
	}
	billableInput, billableOutput := promptTokens, completionTokens
	if delivered == 0 {
		billableInput, billableOutput = 0, 0
	}
	tuple := map[string]any{
		"account_scope":                 meta.AccountScope,
		"attempt_n":                     meta.AttemptN,
		"catalog_body_digest":           meta.CatalogBodyDigest,
		"catalog_id":                    meta.CatalogID,
		"expected_catalog_model_hash":   meta.ExpectedCatalogModelHash,
		"issued_at_unix_ms":             terminalTS,
		"model_hash":                    meta.ExpectedCatalogModelHash,
		"model_id":                      meta.ModelID,
		"output_hash":                   outputHash,
		"output_prefix_end_byte":        meta.OutputPrefixStartByte + delivered,
		"output_prefix_start_byte":      meta.OutputPrefixStartByte,
		"prompt_hash":                   meta.PromptHash,
		"provider_id":                   meta.ProviderID,
		"provider_receipt_key_id":       meta.ProviderReceiptKeyID,
		"receipt_version":               "4",
		"request_id":                    meta.RequestID,
		"route_snapshot_digest":         meta.RouteSnapshotDigest,
		"route_snapshot_mode":           meta.RouteSnapshotMode,
		"route_snapshot_policy_version": meta.RouteSnapshotPolicyVersion,
		"signature_key_alg":             "Ed25519",
		"terminal_state":                billing.TerminalStateBuyerCancel,
		"terminal_state_ts_unix_ms":     terminalTS,
		"usage": map[string]any{
			"billable_input_tokens":  billableInput,
			"billable_output_tokens": billableOutput,
			"delivered_output_bytes": delivered,
			"observed_input_tokens":  promptTokens,
			"observed_output_tokens": completionTokens,
		},
	}
	_, canonical, err := billing.CanonicalSHA256Hex(tuple)
	if err != nil {
		t.Fatalf("canonical tuple: %v", err)
	}
	return base64.StdEncoding.EncodeToString(canonical) + "." + base64.StdEncoding.EncodeToString(ed25519.Sign(key, canonical))
}

type buyerCancelHarness struct {
	server  *buyer.Server
	dbPath  string
	store   *billing.Store
	key     ed25519.PrivateKey
	ctx     context.Context
	cancel  context.CancelFunc
	reqBody []byte
	header  http.Header
}

func newBuyerCancelHarness(t *testing.T, catalogID string, relay func(h *buyerCancelHarness, ctx context.Context, requestID string, meta *providerws.SettlementReceiptMetadata) *providerws.RelayStream) *buyerCancelHarness {
	t.Helper()
	return newBuyerCancelHarnessForModel(t, catalogID, "model-a", nil, relay)
}

// newBuyerCancelHarnessForModel serves modelID from one native provider with
// the given tool-selection capabilities.
func newBuyerCancelHarnessForModel(t *testing.T, catalogID, modelID string, toolSelection []pool.ToolSelectionCapability, relay func(h *buyerCancelHarness, ctx context.Context, requestID string, meta *providerws.SettlementReceiptMetadata) *providerws.RelayStream) *buyerCancelHarness {
	t.Helper()
	tier2.ResetForTest()
	t.Cleanup(tier2.ResetForTest)
	raw, pubkey := routeSnapshotCatalogFixtureForModel(t, catalogID, modelID, time.Now().UTC().Add(time.Hour))
	if err := tier2.Configure(config.Tier2Config{
		ObserveEnabled:      true,
		CatalogPath:         writeRouteSnapshotCatalog(t, raw),
		CatalogPublicKey:    pubkey,
		RequireHashVerified: true,
	}, zerolog.Nop()); err != nil {
		t.Fatalf("tier2.Configure: %v", err)
	}
	reqLog, dbPath := openBuyerRequestLog(t)
	t.Cleanup(func() { _ = reqLog.Close() })
	store, err := billing.NewStore(reqLog.DB())
	if err != nil {
		t.Fatalf("billing.NewStore: %v", err)
	}
	setSettlementModeForTest(store, billing.RouteSnapshotModeEnforce)
	cfg := config.Default().Rewards
	snapshotID, err := store.InsertConfigSnapshot(context.Background(), cfg, time.Unix(1716768000, 0).UTC())
	if err != nil {
		t.Fatalf("InsertConfigSnapshot: %v", err)
	}
	_, key, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatalf("receipt key: %v", err)
	}
	h := &buyerCancelHarness{dbPath: dbPath, store: store, key: key}
	h.ctx, h.cancel = context.WithCancel(context.Background())
	t.Cleanup(h.cancel)
	registry := pool.NewRegistry(nil)
	registerSettlementWSProviderForModel(registry, "p1", "session-1", modelID, 20, key.Public().(ed25519.PublicKey), toolSelection)
	h.server = buyer.NewServer(
		registry,
		zerolog.Nop(),
		time.Unix(1716768000, 0),
		buyer.WithGatewayServiceToken("operator-key"),
		buyer.WithRequestLog(reqLog),
		buyer.WithBilling(store, cfg),
		buyer.WithBillingSnapshotID(snapshotID),
		buyer.WithRelay(func(ctx context.Context, provider pool.Provider, requestID string, body []byte, stream bool) (*providerws.RelayStream, error) {
			t.Fatalf("settlement attempt dispatched without settlement metadata")
			return nil, nil
		}, 5*time.Second),
		buyer.WithSettlementRelay(func(ctx context.Context, provider pool.Provider, requestID string, body []byte, stream bool, meta *providerws.SettlementReceiptMetadata) (*providerws.RelayStream, error) {
			return relay(h, ctx, requestID, meta), nil
		}),
	)
	return h
}

func (h *buyerCancelHarness) post(t *testing.T, body []byte) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", bytes.NewReader(body)).WithContext(h.ctx)
	req.Header.Set("Authorization", "Bearer operator-key")
	req.Header.Set("X-MacProvider-Account", "acct_gateway")
	for k, v := range h.header {
		req.Header[k] = v
	}
	rr := httptest.NewRecorder()
	h.server.Handler().ServeHTTP(rr, req)
	return rr
}

type buyerCancelEvidence struct {
	terminalState     string
	deliveredBytes    int64
	usageSource       string
	usageJSON         string
	settlementOutcome string
	receiptResult     string
	closed            bool
	ledgerPrompt      sql.NullInt64
	ledgerCompletion  sql.NullInt64
	ledgerGross       int64
	ledgerQuarantined bool
}

func queryBuyerCancelEvidence(t *testing.T, dbPath string) buyerCancelEvidence {
	t.Helper()
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer db.Close()
	var ev buyerCancelEvidence
	if err := db.QueryRow(`
SELECT terminal_state, output_prefix_end_byte - output_prefix_start_byte, usage_source, usage_canonical_json
FROM settlement_attempt_outputs`).Scan(&ev.terminalState, &ev.deliveredBytes, &ev.usageSource, &ev.usageJSON); err != nil {
		t.Fatalf("query attempt output: %v", err)
	}
	if err := db.QueryRow(`
SELECT settlement_outcome, receipt_result, closed
FROM settlement_receipt_verdicts`).Scan(&ev.settlementOutcome, &ev.receiptResult, &ev.closed); err != nil {
		t.Fatalf("query verdict: %v", err)
	}
	if err := db.QueryRow(`
SELECT prompt_tokens, completion_tokens, gross_credits, quarantined
FROM ledger_request_credits`).Scan(&ev.ledgerPrompt, &ev.ledgerCompletion, &ev.ledgerGross, &ev.ledgerQuarantined); err != nil {
		t.Fatalf("query ledger credit: %v", err)
	}
	return ev
}

func buyerCancelUsage(t *testing.T, raw string) map[string]int64 {
	t.Helper()
	var usage map[string]int64
	if err := json.Unmarshal([]byte(raw), &usage); err != nil {
		t.Fatalf("usage json %q: %v", raw, err)
	}
	return usage
}

// nativeStreamCancel streams chunks of delivered content from a native
// provider, then cancels the buyer. The provider answers the cancel with a
// "cancelled" terminal carrying usage and the receipt receipt() builds.
// cancelOption adjusts a nativeStreamCancel run before the request is sent.
type cancelOption func(h *buyerCancelHarness, body *string)

// withMaxTokens sets the request's max_tokens and the output limit the
// gateway authenticates for it.
func withMaxTokens(n int) cancelOption {
	return func(h *buyerCancelHarness, body *string) {
		*body = strings.Replace(*body, `"stream":true`, `"stream":true,"max_tokens":`+strconv.Itoa(n), 1)
		h.header = http.Header{}
		h.header.Set("X-MacProvider-Internal-Max-Output-Tokens", strconv.Itoa(n))
	}
}

// withBytesPerToken sets tier2.output_bytes_per_token_ceiling (production: 16).
func withBytesPerToken(n int) cancelOption {
	return func(h *buyerCancelHarness, _ *string) {
		h.server.SetTier2Config(config.Tier2Config{OutputBytesPerTokenCeiling: n})
	}
}

func nativeStreamCancel(t *testing.T, catalogID string, chunks []string, usage string, receipt func(h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, terminalTS int64) string, opts ...cancelOption) *buyerCancelHarness {
	t.Helper()
	h := newBuyerCancelHarness(t, catalogID, func(h *buyerCancelHarness, ctx context.Context, requestID string, meta *providerws.SettlementReceiptMetadata) *providerws.RelayStream {
		out := make(chan providerws.InferenceResponseChunk)
		terminal := make(chan providerws.InferenceResponseEnd, 1)
		terminalTS := time.Now().UTC().UnixMilli()
		terminal <- providerws.InferenceResponseEnd{
			Type:                  "inference_response_end",
			RequestID:             requestID,
			Status:                "cancelled",
			ChunksSent:            len(chunks),
			Usage:                 json.RawMessage(usage),
			TerminalStateTSUnixMS: terminalTS,
			Receipt:               receipt(h, meta, terminalTS),
		}
		go func() {
			for _, chunk := range chunks {
				out <- providerws.InferenceResponseChunk{
					Type:      "inference_response_chunk",
					RequestID: requestID,
					Data:      `data: {"choices":[{"delta":{"content":"` + chunk + `"}}]}` + "\n\n",
				}
			}
			// The buyer goes away after reading the prefix.
			time.Sleep(50 * time.Millisecond)
			h.cancel()
		}()
		return &providerws.RelayStream{RequestID: requestID, Chunks: out, Done: make(chan providerws.InferenceResponseEnd), Errors: make(chan error, 1), CancelTerminal: terminal}
	})
	body := `{"model":"model-a","stream":true,"messages":[{"role":"user","content":"hi"}],"temperature":0.000001,"top_p":0.5,"presence_penalty":0,"frequency_penalty":0}`
	for _, opt := range opts {
		opt(h, &body)
	}
	h.post(t, []byte(body))
	return h
}

// payableCredits sums the buyer debit and provider credit that SPEC-022
// enforce mode will actually charge and pay (the payable-credits view).
func payableCredits(t *testing.T, dbPath string) (gross, provider int64) {
	t.Helper()
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer db.Close()
	if err := db.QueryRow(`SELECT COALESCE(SUM(gross_credits), 0), COALESCE(SUM(provider_credits), 0) FROM spec022_payable_request_credits`).Scan(&gross, &provider); err != nil {
		t.Fatalf("query payable credits: %v", err)
	}
	return gross, provider
}

func ledgerEstimatedCompletion(t *testing.T, dbPath string) int64 {
	t.Helper()
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer db.Close()
	var estimate sql.NullInt64
	if err := db.QueryRow(`SELECT estimated_completion_tokens FROM ledger_request_credits`).Scan(&estimate); err != nil {
		t.Fatalf("query estimate: %v", err)
	}
	return estimate.Int64
}

func buyerCancelFinality(t *testing.T, h *buyerCancelHarness) billing.RequestSettlementFinality {
	t.Helper()
	finality, ok, err := h.store.RequestSettlementFinalityForAccount(context.Background(), "acct_gateway", finalityRequestID(t, h.dbPath), time.Now().UTC().UnixMilli())
	if err != nil || !ok {
		t.Fatalf("finality ok=%v err=%v", ok, err)
	}
	return finality
}

// A buyer that cancels a native stream mid-way received a prefix. Its
// buyer_cancel receipt binds exactly that prefix, so the attempt settles: the
// buyer owes, and the provider earns, the delivered prefix (SPEC-015 §N.7,
// SPEC-022 R-5.6 v0.2.11).
func TestWSStreamingNativeBuyerCancelSettlesDeliveredPrefix(t *testing.T) {
	const delivered = "Hello, partial"
	h := nativeStreamCancel(t, "buyer-cancel-stream-catalog", []string{delivered}, `{"prompt_tokens":5,"completion_tokens":3,"total_tokens":8}`,
		func(h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string {
			return buyerCancelReceipt(t, h.key, meta, delivered, 5, 3, ts)
		})

	ev := queryBuyerCancelEvidence(t, h.dbPath)
	if ev.terminalState != billing.TerminalStateBuyerCancel {
		t.Fatalf("recorded terminal_state=%q, want buyer_cancel (the state the provider signs)", ev.terminalState)
	}
	if ev.deliveredBytes != int64(len(delivered)) {
		t.Fatalf("recorded delivered bytes=%d, want %d", ev.deliveredBytes, len(delivered))
	}
	if ev.usageSource != billing.UsageSourceCoordinatorObserved {
		t.Fatalf("usage_source=%q, want coordinator_observed", ev.usageSource)
	}
	if ev.settlementOutcome != billing.SettlementOutcomeVerified || ev.receiptResult != billing.SettlementReceiptResultValid || !ev.closed {
		t.Fatalf("verdict=(%s,%s,closed=%v), want verified valid closed", ev.settlementOutcome, ev.receiptResult, ev.closed)
	}
	usage := buyerCancelUsage(t, ev.usageJSON)
	if usage["billable_input_tokens"] != 5 || usage["billable_output_tokens"] != 3 || usage["delivered_output_bytes"] != int64(len(delivered)) {
		t.Fatalf("settled usage=%v, want billable 5/3 over the delivered prefix", usage)
	}
	if !ev.ledgerPrompt.Valid || ev.ledgerPrompt.Int64 != 5 || !ev.ledgerCompletion.Valid || ev.ledgerCompletion.Int64 != 3 || ev.ledgerGross <= 0 || ev.ledgerQuarantined {
		t.Fatalf("ledger prompt=%v completion=%v gross=%d quarantined=%v, want 5/3 billed", ev.ledgerPrompt, ev.ledgerCompletion, ev.ledgerGross, ev.ledgerQuarantined)
	}
	if gross, provider := payableCredits(t, h.dbPath); gross != ev.ledgerGross || provider <= 0 {
		t.Fatalf("payable gross=%d provider=%d, want gross %d and a credited provider", gross, provider, ev.ledgerGross)
	}
	finality := buyerCancelFinality(t, h)
	if finality.Outcome != billing.SettlementOutcomeVerified || finality.PromptTokens != 5 || finality.CompletionTokens != 3 {
		t.Fatalf("finality=%+v, want verified 5/3 for the buyer debit", finality)
	}
}

// A native receipt signs every generated token, so its completion can exceed
// what reached the buyer. The receipt still verifies, and both the ledger and
// the finality the gateway debits are capped at the delivered text's ceiling.
func TestWSStreamingNativeBuyerCancelCapsSignedCompletionAtDeliveredText(t *testing.T) {
	const delivered = "Hi"
	h := nativeStreamCancel(t, "buyer-cancel-cap-catalog", []string{delivered}, `{"prompt_tokens":5,"completion_tokens":4096,"total_tokens":4101}`,
		func(h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string {
			return buyerCancelReceipt(t, h.key, meta, delivered, 5, 4096, ts)
		})

	ev := queryBuyerCancelEvidence(t, h.dbPath)
	if ev.settlementOutcome != billing.SettlementOutcomeVerified || ev.receiptResult != billing.SettlementReceiptResultValid {
		t.Fatalf("verdict=(%s,%s), want verified valid", ev.settlementOutcome, ev.receiptResult)
	}
	// The ceiling of "Hi" is a token or two plus the fixed allowance (64). The
	// ledger keeps the signed count next to the ceiling and bills the lower.
	ceiling := ledgerEstimatedCompletion(t, h.dbPath)
	if ceiling <= 0 || ceiling >= 100 {
		t.Fatalf("ledger completion ceiling=%d, want the delivered-text ceiling", ceiling)
	}
	finality := buyerCancelFinality(t, h)
	if finality.Outcome != billing.SettlementOutcomeVerified || finality.CompletionTokens != ceiling {
		t.Fatalf("finality=%+v, want verified completion %d (the delivered-text cap), not 4096", finality, ceiling)
	}
	honest := nativeStreamCancel(t, "buyer-cancel-cap-honest-catalog", []string{delivered}, `{"prompt_tokens":5,"completion_tokens":`+strconv.FormatInt(ceiling, 10)+`}`,
		func(h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string {
			return buyerCancelReceipt(t, h.key, meta, delivered, 5, ceiling, ts)
		})
	if gross, _ := payableCredits(t, h.dbPath); gross != queryBuyerCancelEvidence(t, honest.dbPath).ledgerGross {
		t.Fatalf("payable gross=%d, want the same as a receipt signing exactly the ceiling", gross)
	}
}

// A buyer that cancels a native stream before any output reached it owes
// nothing, and the provider earns nothing: the empty-prefix receipt settles
// to zero.
func TestWSStreamingNativeBuyerCancelBeforeOutputZeroSettles(t *testing.T) {
	h := nativeStreamCancel(t, "buyer-cancel-zero-catalog", nil, `{"prompt_tokens":5,"completion_tokens":7,"total_tokens":12}`,
		func(h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string {
			return buyerCancelReceipt(t, h.key, meta, "", 5, 7, ts)
		})
	ev := queryBuyerCancelEvidence(t, h.dbPath)
	if ev.deliveredBytes != 0 || ev.settlementOutcome != billing.SettlementOutcomeZeroSettled || ev.receiptResult != billing.SettlementReceiptResultValid {
		t.Fatalf("recorded (%d bytes, %s, %s), want (0 bytes, zero_settled, valid)", ev.deliveredBytes, ev.settlementOutcome, ev.receiptResult)
	}
	if gross, provider := payableCredits(t, h.dbPath); gross != 0 || provider != 0 {
		t.Fatalf("payable gross=%d provider=%d, want nothing billed", gross, provider)
	}
	finality := buyerCancelFinality(t, h)
	if finality.PromptTokens != 0 || finality.CompletionTokens != 0 {
		t.Fatalf("finality=%+v, want nothing billable", finality)
	}
}

// At the production bytes-per-token setting, a dense delivered chunk still
// bills the honest signed completion: the delivered-text ceiling, not the
// byte-derived lower bound, caps it.
func TestWSStreamingNativeBuyerCancelDenseChunkBillsSignedCompletion(t *testing.T) {
	delivered := strings.Repeat("word ", 400)
	h := nativeStreamCancel(t, "buyer-cancel-dense-catalog", []string{delivered}, `{"prompt_tokens":5,"completion_tokens":400,"total_tokens":405}`,
		func(h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string {
			return buyerCancelReceipt(t, h.key, meta, delivered, 5, 400, ts)
		}, withBytesPerToken(16))
	ev := queryBuyerCancelEvidence(t, h.dbPath)
	if ev.settlementOutcome != billing.SettlementOutcomeVerified {
		t.Fatalf("verdict=%s, want verified", ev.settlementOutcome)
	}
	finality := buyerCancelFinality(t, h)
	if finality.CompletionTokens != 400 || finality.PromptTokens != 5 {
		t.Fatalf("finality=%+v, want the signed 5/400 for 400 delivered words", finality)
	}
}

// The request's output limit caps a cancelled prefix like any other attempt.
func TestWSStreamingNativeBuyerCancelHonoursRequestOutputLimit(t *testing.T) {
	const delivered = "Hello, partial"
	h := nativeStreamCancel(t, "buyer-cancel-limit-catalog", []string{delivered}, `{"prompt_tokens":5,"completion_tokens":3,"total_tokens":8}`,
		func(h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string {
			return buyerCancelReceipt(t, h.key, meta, delivered, 5, 3, ts)
		}, withMaxTokens(2))
	finality := buyerCancelFinality(t, h)
	if finality.Outcome != billing.SettlementOutcomeVerified || finality.CompletionTokens != 2 {
		t.Fatalf("finality=%+v, want verified completion capped at max_tokens 2", finality)
	}
}

// A signed prompt above the request's independent prompt bound is charged at
// the bound, on both the ledger and the finality the gateway debits.
func TestWSStreamingNativeBuyerCancelCapsOversizedPrompt(t *testing.T) {
	const delivered = "Hello, partial"
	h := nativeStreamCancel(t, "buyer-cancel-prompt-catalog", []string{delivered}, `{"prompt_tokens":900000,"completion_tokens":3,"total_tokens":900003}`,
		func(h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string {
			return buyerCancelReceipt(t, h.key, meta, delivered, 900000, 3, ts)
		})
	ev := queryBuyerCancelEvidence(t, h.dbPath)
	if !ev.ledgerPrompt.Valid || ev.ledgerPrompt.Int64 <= 0 || ev.ledgerPrompt.Int64 >= 1000 {
		t.Fatalf("ledger prompt=%v, want the request's prompt bound, not 900000", ev.ledgerPrompt)
	}
	finality := buyerCancelFinality(t, h)
	if finality.PromptTokens != ev.ledgerPrompt.Int64 {
		t.Fatalf("finality prompt=%d, want the bounded ledger prompt %d", finality.PromptTokens, ev.ledgerPrompt.Int64)
	}
}

// End-frame usage the ledger cannot record (negative, oversized, cached above
// prompt) is not adopted: the attempt keeps its records, settles nothing, and
// the finality still answers so the gateway can refund.
func TestWSStreamingNativeBuyerCancelRejectsInvalidFrameUsage(t *testing.T) {
	const delivered = "Hello, partial"
	cases := map[string]struct {
		usage              string
		prompt, completion int64
	}{
		"negative_completion": {`{"prompt_tokens":5,"completion_tokens":-3}`, 5, -3},
		"negative_prompt":     {`{"prompt_tokens":-5,"completion_tokens":3}`, -5, 3},
		"oversized_prompt":    {`{"prompt_tokens":99999999999,"completion_tokens":3}`, 99999999999, 3},
		"cached_above_prompt": {`{"prompt_tokens":5,"completion_tokens":3,"cached_prompt_tokens":9}`, 5, 3},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			h := nativeStreamCancel(t, "buyer-cancel-invalid-"+strings.ReplaceAll(name, "_", "-"), []string{delivered}, tc.usage,
				func(h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string {
					return buyerCancelReceipt(t, h.key, meta, delivered, tc.prompt, tc.completion, ts)
				})
			ev := queryBuyerCancelEvidence(t, h.dbPath)
			if ev.settlementOutcome == billing.SettlementOutcomeVerified || ev.settlementOutcome == billing.SettlementOutcomeZeroSettled {
				t.Fatalf("invalid usage settled as %s", ev.settlementOutcome)
			}
			if ev.usageSource != billing.UsageSourceByteEstimated {
				t.Fatalf("usage_source=%q, want byte_estimated (frame usage not adopted)", ev.usageSource)
			}
			if gross, provider := payableCredits(t, h.dbPath); gross != 0 || provider != 0 {
				t.Fatalf("payable gross=%d provider=%d, want nothing payable", gross, provider)
			}
			finality := buyerCancelFinality(t, h)
			if finality.Outcome == billing.SettlementOutcomeVerified {
				t.Fatalf("finality=%+v, want not verified", finality)
			}
		})
	}
}

// A receipt that does not carry the provider's signature (another key, or a
// tuple altered after signing) never settles: nothing is debited or credited.
func TestWSStreamingNativeBuyerCancelForgedReceiptDoesNotSettle(t *testing.T) {
	const delivered = "Hello, partial"
	cases := map[string]func(h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string{
		"wrong_key": func(h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string {
			_, other, err := ed25519.GenerateKey(nil)
			if err != nil {
				t.Fatalf("key: %v", err)
			}
			return buyerCancelReceipt(t, other, meta, delivered, 5, 3, ts)
		},
		"altered_tuple": func(h *buyerCancelHarness, meta *providerws.SettlementReceiptMetadata, ts int64) string {
			signed := buyerCancelReceipt(t, h.key, meta, delivered, 5, 3, ts)
			tupleB64, sig, _ := strings.Cut(signed, ".")
			raw, err := base64.StdEncoding.DecodeString(tupleB64)
			if err != nil {
				t.Fatalf("decode tuple: %v", err)
			}
			raw = bytes.Replace(raw, []byte(`"billable_output_tokens":3`), []byte(`"billable_output_tokens":2`), 1)
			raw = bytes.Replace(raw, []byte(`"observed_output_tokens":3`), []byte(`"observed_output_tokens":2`), 1)
			return base64.StdEncoding.EncodeToString(raw) + "." + sig
		},
	}
	for name, receipt := range cases {
		t.Run(name, func(t *testing.T) {
			usage := `{"prompt_tokens":5,"completion_tokens":3,"total_tokens":8}`
			if name == "altered_tuple" {
				usage = `{"prompt_tokens":5,"completion_tokens":2,"total_tokens":7}`
			}
			h := nativeStreamCancel(t, "buyer-cancel-forged-"+strings.ReplaceAll(name, "_", "-"), []string{delivered}, usage, receipt)
			ev := queryBuyerCancelEvidence(t, h.dbPath)
			if ev.settlementOutcome == billing.SettlementOutcomeVerified || ev.settlementOutcome == billing.SettlementOutcomeZeroSettled || ev.receiptResult == billing.SettlementReceiptResultValid {
				t.Fatalf("forged receipt settled: verdict=(%s,%s)", ev.settlementOutcome, ev.receiptResult)
			}
			if gross, provider := payableCredits(t, h.dbPath); gross != 0 || provider != 0 {
				t.Fatalf("payable gross=%d provider=%d for a forged receipt, want nothing payable", gross, provider)
			}
			finality := buyerCancelFinality(t, h)
			if finality.Outcome == billing.SettlementOutcomeVerified || finality.CompletionTokens != 0 || finality.PromptTokens != 0 {
				t.Fatalf("finality=%+v, want nothing verified", finality)
			}
		})
	}
}

// A non-streaming buyer cancel delivers nothing. The provider's empty-prefix
// buyer_cancel receipt must reach verification and settle to zero, and the
// ledger must bill nothing (SPEC-015 §N.7 zero_settled).
func TestWSNonStreamingBuyerCancelZeroSettlesEmptyPrefixReceipt(t *testing.T) {
	h := newBuyerCancelHarness(t, "buyer-cancel-nonstream-catalog", func(h *buyerCancelHarness, ctx context.Context, requestID string, meta *providerws.SettlementReceiptMetadata) *providerws.RelayStream {
		errs := make(chan error, 1)
		terminal := make(chan providerws.InferenceResponseEnd, 1)
		terminalTS := time.Now().UTC().UnixMilli()
		terminal <- providerws.InferenceResponseEnd{
			Type:                  "inference_response_end",
			RequestID:             requestID,
			Status:                "cancelled",
			Usage:                 json.RawMessage(`{"prompt_tokens":5,"completion_tokens":4,"total_tokens":9}`),
			TerminalStateTSUnixMS: terminalTS,
			Receipt:               buyerCancelReceipt(t, h.key, meta, "", 5, 4, terminalTS),
		}
		go func() {
			time.Sleep(50 * time.Millisecond)
			h.cancel()
			<-ctx.Done()
			errs <- providerws.ErrRelayClosed
		}()
		return &providerws.RelayStream{RequestID: requestID, Chunks: make(chan providerws.InferenceResponseChunk), Done: make(chan providerws.InferenceResponseEnd), Errors: errs, CancelTerminal: terminal}
	})

	h.post(t, []byte(`{"model":"model-a","messages":[{"role":"user","content":"hi"}],"temperature":0.000001,"top_p":0.5,"presence_penalty":0,"frequency_penalty":0}`))

	ev := queryBuyerCancelEvidence(t, h.dbPath)
	if ev.terminalState != billing.TerminalStateBuyerCancel || ev.deliveredBytes != 0 {
		t.Fatalf("recorded (%s, %d bytes), want (buyer_cancel, 0 bytes)", ev.terminalState, ev.deliveredBytes)
	}
	if ev.usageSource != billing.UsageSourceCoordinatorObserved {
		t.Fatalf("usage_source=%q, want coordinator_observed", ev.usageSource)
	}
	if ev.settlementOutcome != billing.SettlementOutcomeZeroSettled || ev.receiptResult != billing.SettlementReceiptResultValid || !ev.closed {
		t.Fatalf("verdict=(%s,%s,closed=%v), want zero_settled valid closed", ev.settlementOutcome, ev.receiptResult, ev.closed)
	}
	usage := buyerCancelUsage(t, ev.usageJSON)
	if usage["billable_input_tokens"] != 0 || usage["billable_output_tokens"] != 0 || usage["observed_input_tokens"] != 5 || usage["observed_output_tokens"] != 4 {
		t.Fatalf("settled usage=%v, want zero billable with observed 5/4", usage)
	}
	if !ev.ledgerPrompt.Valid || ev.ledgerPrompt.Int64 != 0 || !ev.ledgerCompletion.Valid || ev.ledgerCompletion.Int64 != 0 || ev.ledgerGross != 0 {
		t.Fatalf("ledger prompt=%v completion=%v gross=%d, want nothing billed", ev.ledgerPrompt, ev.ledgerCompletion, ev.ledgerGross)
	}
	finality, ok, err := h.store.RequestSettlementFinalityForAccount(context.Background(), "acct_gateway", finalityRequestID(t, h.dbPath), time.Now().UTC().UnixMilli())
	if err != nil || !ok {
		t.Fatalf("finality ok=%v err=%v", ok, err)
	}
	if finality.ZeroSettledAttempts != 1 || finality.PromptTokens != 0 || finality.CompletionTokens != 0 {
		t.Fatalf("finality=%+v, want one zero-settled attempt and nothing billable", finality)
	}
}

// A receipt that claims more output than reached the buyer must not bill the
// provider's usage: the ledger keeps the byte estimate and verification fails.
func TestWSStreamingBuyerCancelReceiptClaimingUndeliveredOutputIsNotBilled(t *testing.T) {
	const delivered = "Hello"
	h := newBuyerCancelHarness(t, "buyer-cancel-overclaim-catalog", func(h *buyerCancelHarness, ctx context.Context, requestID string, meta *providerws.SettlementReceiptMetadata) *providerws.RelayStream {
		chunks := make(chan providerws.InferenceResponseChunk)
		terminal := make(chan providerws.InferenceResponseEnd, 1)
		terminalTS := time.Now().UTC().UnixMilli()
		terminal <- providerws.InferenceResponseEnd{
			Type:                  "inference_response_end",
			RequestID:             requestID,
			Status:                "cancelled",
			Usage:                 json.RawMessage(`{"prompt_tokens":5,"completion_tokens":400,"total_tokens":405}`),
			TerminalStateTSUnixMS: terminalTS,
			Receipt:               buyerCancelReceipt(t, h.key, meta, delivered+" and much more", 5, 400, terminalTS),
		}
		go func() {
			chunks <- providerws.InferenceResponseChunk{Type: "inference_response_chunk", RequestID: requestID, Data: `data: {"choices":[{"delta":{"content":"` + delivered + `"}}]}` + "\n\n"}
			time.Sleep(50 * time.Millisecond)
			h.cancel()
		}()
		return &providerws.RelayStream{RequestID: requestID, Chunks: chunks, Done: make(chan providerws.InferenceResponseEnd), Errors: make(chan error, 1), CancelTerminal: terminal}
	})

	h.post(t, []byte(`{"model":"model-a","stream":true,"messages":[{"role":"user","content":"hi"}],"temperature":0.000001,"top_p":0.5,"presence_penalty":0,"frequency_penalty":0}`))

	ev := queryBuyerCancelEvidence(t, h.dbPath)
	if ev.terminalState != billing.TerminalStateBuyerCancel || ev.deliveredBytes != int64(len(delivered)) {
		t.Fatalf("recorded (%s, %d bytes), want (buyer_cancel, %d bytes)", ev.terminalState, ev.deliveredBytes, len(delivered))
	}
	if ev.ledgerCompletion.Valid && ev.ledgerCompletion.Int64 == 400 {
		t.Fatal("ledger billed the provider's undelivered completion tokens")
	}
	if ev.settlementOutcome == billing.SettlementOutcomeVerified || ev.settlementOutcome == billing.SettlementOutcomeZeroSettled {
		t.Fatalf("over-claiming receipt settled as %s", ev.settlementOutcome)
	}
}

func finalityRequestID(t *testing.T, dbPath string) string {
	t.Helper()
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer db.Close()
	var requestID string
	if err := db.QueryRow(`SELECT request_id FROM settlement_attempt_outputs`).Scan(&requestID); err != nil {
		t.Fatalf("query request id: %v", err)
	}
	return requestID
}
