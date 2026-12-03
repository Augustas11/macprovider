package router

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
)

func mustProjectOpenRouterModels(t *testing.T, pool []openRouterPoolSnapshot, rateCard openRouterRateCard, now time.Time) openRouterModelsDocument {
	t.Helper()
	doc, err := projectOpenRouterModels(pool, rateCard, 32768, now)
	if err != nil {
		t.Fatalf("projectOpenRouterModels: %v", err)
	}
	return doc
}

// fullCapabilities is a coordinator capability result that grants every
// tool and structured-output parameter (nothing masked).
func fullCapabilities(modes ...string) *openRouterModelCapabilities {
	return &openRouterModelCapabilities{Tools: true, ToolChoice: append([]string{"auto"}, modes...), ResponseFormat: true}
}

// coordinatorModelsJSON is a coordinator /v1/models body listing the
// GLM-5.3-Flash Uncensored row with the given capability object.
func coordinatorModelsJSON(t *testing.T, caps *openRouterModelCapabilities) string {
	t.Helper()
	row := map[string]any{"id": openRouterGLM53UncensoredID, "object": "model"}
	if caps != nil {
		row["capabilities"] = caps
	}
	raw, err := json.Marshal(map[string]any{"object": "list", "data": []any{row}})
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}

func listingRateCard() openRouterRateCard {
	rows := make(map[string]openRouterRateCardRow, len(openRouterListings))
	for _, listing := range openRouterListings {
		rows[listing.CatalogKey] = openRouterRateCardRow{PromptRatePerMtok: 13500, CompletionRatePerMtok: 27000}
	}
	return openRouterRateCard{USDPerMillionCredits: 1, Rows: rows}
}

func listingRateCardJSON(t *testing.T) string {
	t.Helper()
	raw, err := json.Marshal(listingRateCard())
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}

func rowByID(t *testing.T, doc openRouterModelsDocument, id string) openRouterModelV24 {
	t.Helper()
	for _, row := range doc.Data {
		if row.ID == id {
			return row
		}
	}
	t.Fatalf("missing row %q", id)
	return openRouterModelV24{}
}

const (
	testDualFreePaidID = "mlx-community/Dual-Free-Test-4bit"
	testDualFreeFreeID = testDualFreePaidID + "-free"
	testDualFreeKey    = "dual-free-test"
	testDualFreeSlug   = "example/dual-free-test"
)

// withDualFreeListing appends a synthetic dual-free listing so the retained
// SPEC-006 §5.3.2 free-alias projection stays covered while the live listing
// set declares no free alias.
func withDualFreeListing(t *testing.T) {
	t.Helper()
	saved := openRouterListings
	openRouterListings = append(append([]openRouterListingSpec(nil), saved...), openRouterListingSpec{
		PoolID:         testDualFreePaidID,
		FreeID:         testDualFreeFreeID,
		CatalogKey:     testDualFreeKey,
		OpenRouterSlug: testDualFreeSlug,
		Name:           "Dual Free Test (4-bit)",
		HuggingFaceID:  testDualFreePaidID,
		Tokenizer:      "Llama3",
		Created:        1729728000,
		DualFree:       true,
	})
	t.Cleanup(func() { openRouterListings = saved })
}

func TestOpenRouterListingsPublishOperatorSet(t *testing.T) {
	want := [][3]string{
		{openRouterGLM53UncensoredID, "zai-org/glm-5.3-flash-uncensored", "z-ai/glm-5.3-flash-uncensored"},
		{openRouterInkling2MiniUncensoredID, "openuncensored/inkling-2-mini-uncensored", "openuncensored/inkling-2-mini-uncensored"},
	}
	if len(openRouterListings) != len(want) {
		t.Fatalf("len(openRouterListings)=%d want %d", len(openRouterListings), len(want))
	}
	for i, listing := range openRouterListings {
		if got := [3]string{listing.PoolID, listing.CatalogKey, listing.OpenRouterSlug}; got != want[i] {
			t.Fatalf("listing=%v want %v", got, want[i])
		}
		if listing.DualFree || listing.FreeID != "" || listing.Name == "" || listing.HuggingFaceID != listing.PoolID {
			t.Fatalf("listing=%+v", listing)
		}
	}
}

func TestProjectOpenRouterModelsListedRow(t *testing.T) {
	now := time.Date(2026, 9, 30, 12, 0, 0, 0, time.UTC)
	doc := mustProjectOpenRouterModels(t, []openRouterPoolSnapshot{
		{ID: openRouterGLM53UncensoredID, ReadyProviderCount: 1, ReadySlotsTotal: 4, ReadySlotsFree: 4, MaxContextTokens: 131072, Capabilities: fullCapabilities()},
		{ID: "mlx-community/Llama-3.2-3B-Instruct-4bit", ReadyProviderCount: 6, ReadySlotsTotal: 6, ReadySlotsFree: 6, MaxContextTokens: 131072},
	}, listingRateCard(), now)
	if len(doc.Data) != len(openRouterListings) {
		t.Fatalf("len(data)=%d want the listing set only: %+v", len(doc.Data), doc.Data)
	}
	paid := rowByID(t, doc, openRouterGLM53UncensoredID)
	if paid.IsFree || !paid.IsReady {
		t.Fatalf("paid row: %+v", paid)
	}
	if paid.SchemaVersion != "2.4" || paid.Created != openRouterGLM53UncensoredCreatedAt {
		t.Fatalf("schema/created: %+v", paid)
	}
	if got := paid.InputModalities[0].SupportedInputs.MaxContextLength; got.Value != 131072 || got.Unit != "token" {
		t.Fatalf("max_context_length=%+v", got)
	}
	if got := paid.InputModalities[0].Pricing; len(got) != 1 || got[0].Type != "prompt" || got[0].Unit != "token" || got[0].CostUSD != "0.0000000135" {
		t.Fatalf("prompt pricing=%+v", got)
	}
	if got := paid.OutputModalities[0].Pricing; len(got) != 1 || got[0].Type != "completion" || got[0].Unit != "token" || got[0].CostUSD != "0.000000027" {
		t.Fatalf("completion pricing=%+v", got)
	}
	if paid.Quantization != "int4" || paid.Compliance.ZDR || paid.DeploymentRegion != "global-volunteer-fleet" {
		t.Fatalf("quantization/zdr/region: %+v", paid)
	}
	if len(paid.Capacity) != 2 || paid.Capacity[0].Type != "request" || paid.Capacity[1].Type != "concurrency" || paid.Capacity[1].Value != 4 || paid.Capacity[0].Value != 4 {
		t.Fatalf("root capacity must derive from live ready slots: %+v", paid.Capacity)
	}
	if len(paid.OutputModalities) != 1 || !paid.OutputModalities[0].Streaming {
		t.Fatalf("output_modalities=%+v", paid.OutputModalities)
	}
	if got := paid.OutputModalities[0].MaxLength.Value; got != 32768 {
		t.Fatalf("max output=%d want configured gateway cap 32768", got)
	}
	params := paid.OutputModalities[0].SupportedParameters
	if got := params["max_tokens"].Max; got == nil || *got != 32768 {
		t.Fatalf("max_tokens descriptor max=%v want 32768", got)
	}
	for _, param := range []string{"max_tokens", "temperature", "top_p", "stop", "stream", "seed"} {
		if _, ok := params[param]; !ok {
			t.Fatalf("missing supported parameter %q in %+v", param, params)
		}
	}
	for _, param := range []string{"presence_penalty", "frequency_penalty"} {
		if _, ok := params[param]; ok {
			t.Fatalf("unsupported sampling penalty %q advertised in %+v", param, params)
		}
	}
	if params["tools"].Type != "boolean" || params["structured_outputs"].Type != "boolean" {
		t.Fatalf("tool-capable family must declare tools/structured_outputs booleans: %+v", params)
	}
	if got := params["tool_choice"]; got.Type != "enum" || strings.Join(got.Values, ",") != "auto" {
		t.Fatalf("tool_choice descriptor=%+v", got)
	}
	rf := params["response_format"]
	if rf.Type != "object" || len(rf.Values) != 0 || len(rf.Properties) != 2 {
		t.Fatalf("response_format must be an object descriptor: %+v", rf)
	}
	if got := rf.Properties["type"]; got.Type != "enum" || strings.Join(got.Values, ",") != "text,json_object,json_schema" {
		t.Fatalf("response_format.type descriptor=%+v", got)
	}
	if got := rf.Properties["json_schema"]; got.Type != "unknown" || len(got.Values) != 0 || len(got.Properties) != 0 {
		t.Fatalf("response_format.json_schema descriptor=%+v", got)
	}
	if paid.HuggingFaceID != openRouterGLM53UncensoredID || paid.OpenRouter.Slug != openRouterGLM53UncensoredSlug {
		t.Fatalf("identity: hf=%q slug=%q", paid.HuggingFaceID, paid.OpenRouter.Slug)
	}
	raw, _ := json.Marshal(doc)
	for _, forbidden := range []string{"architecture", "supported_parameters\":[", "us-east-1", "compute_integrity", "tier1_disclosure", "Llama-3.2", "-free", "supported_features"} {
		if strings.Contains(string(raw), forbidden) {
			t.Fatalf("document leaked forbidden field/value %q: %s", forbidden, raw)
		}
	}
	if !strings.Contains(string(raw), `"tool_choice":{"type":"enum","values":["auto"]}`) {
		t.Fatalf("enum descriptor must serialize values: %s", raw)
	}
	if !strings.Contains(string(raw), `"response_format":{"type":"object","properties":{"json_schema":{"type":"unknown"},"type":{"type":"enum","values":["text","json_object","json_schema"]}}}`) {
		t.Fatalf("response_format object descriptor wire shape: %s", raw)
	}
}

func TestProjectOpenRouterModelsGLMUncensoredRow(t *testing.T) {
	card := listingRateCard()
	card.Rows[openRouterGLM53UncensoredCatalogKey] = openRouterRateCardRow{PromptRatePerMtok: 96000, CompletionRatePerMtok: 320000}
	doc := mustProjectOpenRouterModels(t, []openRouterPoolSnapshot{
		{ID: openRouterGLM53UncensoredID, ReadyProviderCount: 1, ReadySlotsTotal: 8, ReadySlotsFree: 7, MaxContextTokens: 200000, Capabilities: fullCapabilities("none", "required")},
	}, card, time.Unix(1, 0).UTC())
	row := rowByID(t, doc, openRouterGLM53UncensoredID)
	if !row.IsReady || row.IsFree || row.Compliance.ZDR {
		t.Fatalf("row=%+v", row)
	}
	// Never the standard model's slug: these are different weights.
	if row.OpenRouter.Slug != "z-ai/glm-5.3-flash-uncensored" {
		t.Fatalf("slug=%q", row.OpenRouter.Slug)
	}
	if got := row.InputModalities[0].SupportedInputs.MaxContextLength.Value; got != 200000 {
		t.Fatalf("max_context_length=%d", got)
	}
	if p, c := row.InputModalities[0].Pricing[0].CostUSD, row.OutputModalities[0].Pricing[0].CostUSD; p != "0.000000096" || c != "0.00000032" {
		t.Fatalf("pricing prompt=%s completion=%s", p, c)
	}
	if _, ok := row.OutputModalities[0].SupportedParameters["tools"]; !ok {
		t.Fatal("GLM row must declare tools when the coordinator does")
	}
	if rowByID(t, doc, openRouterInkling2MiniUncensoredID).IsReady {
		t.Fatal("unserved Inkling row must stay not ready")
	}
}

func TestProjectOpenRouterModelsListsServedModelsWhileServed(t *testing.T) {
	const qwen = "mlx-community/Qwen3.6-35B-A3B-4bit"
	card := listingRateCard()
	card.Rows["qwen3.6-35b-a3b"] = openRouterRateCardRow{PromptRatePerMtok: 1000, CompletionRatePerMtok: 2000}
	card.Rows["default"] = openRouterRateCardRow{PromptRatePerMtok: 1, CompletionRatePerMtok: 1}
	card.Rows["qwen3-8b"] = openRouterRateCardRow{}
	card.Rows["vendor/new-model"] = openRouterRateCardRow{PromptRatePerMtok: 1000, CompletionRatePerMtok: 3000}
	served := func(id string, aliases ...string) openRouterPoolSnapshot {
		return openRouterPoolSnapshot{ID: id, ReadyProviderCount: 1, ReadySlotsTotal: 1, ReadySlotsFree: 1, MaxContextTokens: 8192, Aliases: aliases}
	}
	noContext := served("mlx-community/Qwen3.6-35B-A3B-8bit")
	noContext.MaxContextTokens = 0
	doc := mustProjectOpenRouterModels(t, []openRouterPoolSnapshot{
		served(qwen),
		served("someone/New-Model-4bit-remix", "vendor/new-model"), // alias only the coordinator knows
		served("someone/Unpriced-Model"),
		served("default"),
		served("pool/x/qwen3.6-35b-a3b", "qwen3.6-35b-a3b"),
		served(qwen + "-free"),
		served(strings.ToUpper(qwen)), // must not displace the original id
		served(strings.ToLower(openRouterGLM53UncensoredID)),
		served("mlx-community/Qwen3-8B-4bit"), // non-positive price
		noContext,
	}, card, time.Unix(1, 0).UTC())
	if len(doc.Data) != len(openRouterListings)+3 {
		t.Fatalf("only the served, priced models join the fixed set: %+v", doc.Data)
	}
	row := rowByID(t, doc, qwen)
	if !row.IsReady || row.OpenRouter != nil || row.Quantization != "" || row.HuggingFaceID != qwen {
		t.Fatalf("row=%+v", row)
	}
	if got := row.OutputModalities[0].Pricing[0].CostUSD; got != "0.000000002" {
		t.Fatalf("completion price=%s", got)
	}
	if got := rowByID(t, doc, "someone/New-Model-4bit-remix").OutputModalities[0].Pricing[0].CostUSD; got != "0.000000003" {
		t.Fatalf("aliased completion price=%s", got)
	}
	gone := mustProjectOpenRouterModels(t, nil, card, time.Unix(1, 0).UTC())
	if len(gone.Data) != len(openRouterListings) {
		t.Fatalf("a model nobody serves must leave the document: %+v", gone.Data)
	}
}

func TestOpenRouterSupportedParametersGateToolFeaturesBySpec018Family(t *testing.T) {
	toolKeys := []string{"tools", "tool_choice"}
	structuredKeys := []string{"response_format", "structured_outputs"}
	family := []string{openRouterGLM53UncensoredID, "mlx-community/Qwen2.5-Coder-32B-Instruct-4bit", "mlx-community/Llama-3.3-70B-Instruct-4bit"}
	other := []string{"mlx-community/Llama-3.2-3B-Instruct-4bit", "mlx-community/gpt-oss-20b-MXFP4-Q8", "mlx-community/gemma-4-26b-a4b-it-4bit", "mlx-community/GLM-4.5-Air-4bit",
		"TensorFold/DeepSeek-V4-Flash-0731-MXFP4-MLX", "mlx-community/MiniMax-M3.1-Flash-oQ3e-mtp"}
	for _, model := range family {
		if !openRouterToolFamilyModel(model) {
			t.Fatalf("%s must match the SPEC-018 §3.8 predicate", model)
		}
		params := openRouterSupportedParameters(model, 4096, fullCapabilities())
		for _, key := range append(append([]string{}, toolKeys...), structuredKeys...) {
			if _, ok := params[key]; !ok {
				t.Fatalf("%s must declare %q: %+v", model, key, params)
			}
		}
	}
	for _, model := range other {
		// #2107: every catalog family with a template tool grammar is a
		// tool family. #2530 5.6: response_format follows the coordinator's
		// capability for every family, not only Qwen and Llama-3.3.
		if !openRouterToolFamilyModel(model) {
			t.Fatalf("%s must be a tool family", model)
		}
		params := openRouterSupportedParameters(model, 4096, fullCapabilities())
		for _, key := range structuredKeys {
			if _, ok := params[key]; !ok {
				t.Fatalf("%s must declare %q: %+v", model, key, params)
			}
		}
		for _, key := range toolKeys {
			if _, ok := params[key]; !ok {
				t.Fatalf("%s must declare %q: %+v", model, key, params)
			}
		}
		if _, ok := params["max_tokens"]; !ok {
			t.Fatalf("%s lost base sampling parameters: %+v", model, params)
		}
	}
	if openRouterToolFamilyModel("mlx-community/Qwen2-VL-2B-Instruct-4bit") {
		t.Fatal("Qwen2-VL's template has no tool grammar")
	}
	// A row outside every tool family still advertises structured output
	// when the coordinator does, and never when it withholds it.
	vl := "mlx-community/Qwen2-VL-2B-Instruct-4bit"
	has := func(params map[string]openRouterParameterDescriptor, key string) bool {
		_, ok := params[key]
		return ok
	}
	if params := openRouterSupportedParameters(vl, 4096, fullCapabilities()); !has(params, "response_format") || !has(params, "structured_outputs") || has(params, "tools") {
		t.Fatalf("%s structured output not projected from capabilities: %+v", vl, params)
	}
	withheld := fullCapabilities()
	withheld.ResponseFormat = false
	if params := openRouterSupportedParameters(vl, 4096, withheld); has(params, "response_format") || has(params, "structured_outputs") {
		t.Fatalf("%s advertised a withheld response_format: %+v", vl, params)
	}
}

func TestProjectOpenRouterModelsDualFreeSKU(t *testing.T) {
	withDualFreeListing(t)
	doc := mustProjectOpenRouterModels(t, []openRouterPoolSnapshot{
		{ID: testDualFreePaidID, ReadyProviderCount: 6, ReadySlotsTotal: 4, ReadySlotsFree: 4, MaxContextTokens: 131072},
	}, listingRateCard(), time.Unix(1, 0).UTC())
	if len(doc.Data) != len(openRouterListings)+1 {
		t.Fatalf("len(data)=%d want listings plus free alias", len(doc.Data))
	}
	paid := rowByID(t, doc, testDualFreePaidID)
	free := rowByID(t, doc, testDualFreeFreeID)
	if paid.IsFree || !paid.IsReady || !free.IsFree || !free.IsReady {
		t.Fatalf("paid=%+v free=%+v", paid, free)
	}
	if got := free.InputModalities[0].Pricing; len(got) != 1 || got[0].CostUSD != "0" {
		t.Fatalf("free prompt pricing=%+v", got)
	}
	if got := free.OutputModalities[0].Pricing; len(got) != 1 || got[0].CostUSD != "0" {
		t.Fatalf("free completion pricing=%+v", got)
	}
	if paid.Capacity[1].Value != 2 || free.Capacity[1].Value != 2 {
		t.Fatalf("paid/free must split the shared pool: paid=%+v free=%+v", paid.Capacity, free.Capacity)
	}
	if paid.HuggingFaceID != testDualFreePaidID || free.HuggingFaceID != testDualFreePaidID {
		t.Fatalf("hugging_face_id paid=%q free=%q", paid.HuggingFaceID, free.HuggingFaceID)
	}
	if paid.OpenRouter.Slug != testDualFreeSlug || free.OpenRouter.Slug != testDualFreeSlug+":free" {
		t.Fatalf("openrouter slug paid=%q free=%q", paid.OpenRouter.Slug, free.OpenRouter.Slug)
	}
	if _, ok := paid.OutputModalities[0].SupportedParameters["tools"]; ok {
		t.Fatalf("non-family synthetic row must not declare tools")
	}
}

func TestProjectOpenRouterModelsCapacityTracksLiveSlots(t *testing.T) {
	withDualFreeListing(t)
	doc := mustProjectOpenRouterModels(t, []openRouterPoolSnapshot{
		{ID: testDualFreePaidID, ReadyProviderCount: 6, ReadySlotsTotal: 4, ReadySlotsFree: 4, MaxContextTokens: 50000},
		{ID: openRouterGLM53UncensoredID, ReadyProviderCount: 1, ReadySlotsTotal: 3, ReadySlotsFree: 3, MaxContextTokens: 50000},
	}, listingRateCard(), time.Unix(1, 0).UTC())
	if len(doc.Data) != len(openRouterListings)+1 {
		t.Fatalf("len(data)=%d", len(doc.Data))
	}
	if got := rowByID(t, doc, openRouterGLM53UncensoredID).Capacity; len(got) != 2 || got[0].Value != 3 || got[1].Value != 3 {
		t.Fatalf("single-SKU capacity=%+v want full 3 ready slots", got)
	}
	got := rowByID(t, doc, testDualFreePaidID).Capacity
	if len(got) != 2 || got[0].Value != 2 || got[1].Value != 2 {
		t.Fatalf("capacity=%+v want 2rpm/2 concurrency for paid half of shared pool", got)
	}
	paid := rowByID(t, doc, testDualFreePaidID)
	if promptCap := paid.InputModalities[0].Capacity[0].Value; promptCap != 2*openRouterTokensPerSecondPerSlot*60 {
		t.Fatalf("prompt capacity=%d", promptCap)
	}
	if completionCap := paid.OutputModalities[0].Capacity[0].Value; completionCap != 2*openRouterTokensPerSecondPerSlot*60 {
		t.Fatalf("completion capacity=%d", completionCap)
	}
}

func TestProjectOpenRouterModelsRowsStaySchema24Native(t *testing.T) {
	doc := mustProjectOpenRouterModels(t, []openRouterPoolSnapshot{
		{ID: openRouterGLM53UncensoredID, ReadyProviderCount: 1, ReadySlotsTotal: 1, ReadySlotsFree: 1, MaxContextTokens: 8192},
	}, listingRateCard(), time.Unix(1, 0).UTC())
	raw, err := json.Marshal(rowByID(t, doc, openRouterGLM53UncensoredID))
	if err != nil {
		t.Fatal(err)
	}
	var row map[string]json.RawMessage
	if err := json.Unmarshal(raw, &row); err != nil {
		t.Fatal(err)
	}
	for _, required := range []string{"schema_version", "id", "name", "input_modalities", "output_modalities"} {
		if _, ok := row[required]; !ok {
			t.Fatalf("row missing required schema-2.4 key %q: %s", required, raw)
		}
	}
	for _, forbidden := range []string{"architecture", "context_length", "cost_usd", "supported_sampling_parameters", "supported_features", "capacity_tpm"} {
		if _, ok := row[forbidden]; ok {
			t.Fatalf("row contains legacy key %q: %s", forbidden, raw)
		}
	}
	if string(row["schema_version"]) != `"2.4"` {
		t.Fatalf("row schema_version=%s", row["schema_version"])
	}
	params := rowByID(t, doc, openRouterGLM53UncensoredID).OutputModalities[0].SupportedParameters
	if params["max_tokens"].Type != "integer" || params["max_tokens"].Unit != "token" {
		t.Fatalf("max_tokens descriptor=%+v", params["max_tokens"])
	}
	if params["temperature"].Type != "range" || params["stream"].Type != "boolean" {
		t.Fatalf("parameter descriptors=%+v", params)
	}
}

func TestOpenRouterModelDocumentOmitsInventedAttestationRegionClaims(t *testing.T) {
	doc := mustProjectOpenRouterModels(t, []openRouterPoolSnapshot{
		{ID: openRouterGLM53UncensoredID, ReadyProviderCount: 1, ReadySlotsTotal: 1, ReadySlotsFree: 1, MaxContextTokens: 8192},
	}, listingRateCard(), time.Unix(1, 0).UTC())
	raw, _ := json.Marshal(doc)
	if strings.Contains(string(raw), "compute_integrity") || strings.Contains(string(raw), "tier1_disclosure") || strings.Contains(string(raw), "us-east-1") {
		t.Fatalf("document leaked forbidden fields: %s", raw)
	}
}

func TestProjectOpenRouterModelsIsReadyRequiresWarmSlot(t *testing.T) {
	doc := mustProjectOpenRouterModels(t, []openRouterPoolSnapshot{
		{ID: openRouterGLM53UncensoredID, ReadyProviderCount: 2, ReadySlotsTotal: 2, ReadySlotsFree: 0, MaxContextTokens: 8192},
	}, listingRateCard(), time.Unix(1, 0).UTC())
	if len(doc.Data) != len(openRouterListings) {
		t.Fatalf("len=%d", len(doc.Data))
	}
	if rowByID(t, doc, openRouterGLM53UncensoredID).IsReady {
		t.Fatalf("is_ready must be false without a free slot: %+v", doc.Data)
	}
}

func TestProjectOpenRouterModelsListsUnservedCatalogRows(t *testing.T) {
	doc := mustProjectOpenRouterModels(t, []openRouterPoolSnapshot{
		{ID: "mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit", ReadyProviderCount: 1, ReadySlotsTotal: 4, ReadySlotsFree: 4, MaxContextTokens: 32768},
	}, listingRateCard(), time.Unix(1, 0).UTC())
	if len(doc.Data) != len(openRouterListings) {
		t.Fatalf("len(data)=%d want every listing and nothing else", len(doc.Data))
	}
	glm := rowByID(t, doc, openRouterGLM53UncensoredID)
	if glm.IsReady || glm.IsFree {
		t.Fatalf("unserved listing must stay listed and not ready: %+v", glm)
	}
	if glm.OpenRouter.Slug != openRouterGLM53UncensoredSlug {
		t.Fatalf("GLM openrouter slug=%q want %q", glm.OpenRouter.Slug, openRouterGLM53UncensoredSlug)
	}
	if len(glm.Capacity)+len(glm.InputModalities[0].Capacity)+len(glm.OutputModalities[0].Capacity) != 0 {
		t.Fatalf("unserved rows must omit capacity: %+v", glm)
	}
	for _, row := range doc.Data {
		if row.ID == "mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit" {
			t.Fatalf("served but unlisted catalog row must not be published: %+v", row)
		}
	}
}

func TestProjectOpenRouterModelsIgnoresNonReadyCapacity(t *testing.T) {
	doc := mustProjectOpenRouterModels(t, []openRouterPoolSnapshot{
		{
			ID:                 openRouterGLM53UncensoredID,
			ReadyProviderCount: 1,
			ReadySlotsTotal:    1,
			ReadySlotsFree:     0,
			MaxContextTokens:   8192,
		},
	}, listingRateCard(), time.Unix(1, 0).UTC())
	if len(doc.Data) != len(openRouterListings) {
		t.Fatalf("len(data)=%d", len(doc.Data))
	}
	paid := rowByID(t, doc, openRouterGLM53UncensoredID)
	if paid.IsReady {
		t.Fatal("is_ready must use ready free slots, not aggregate free slots from unavailable providers")
	}
	if got := paid.Capacity[1].Value; got != 1 {
		t.Fatalf("concurrency=%d want 1 ready slot", got)
	}
}

func TestProjectOpenRouterModelsOmitsFreeAliasWhenCapacityCannotBeShared(t *testing.T) {
	withDualFreeListing(t)
	doc := mustProjectOpenRouterModels(t, []openRouterPoolSnapshot{
		{ID: testDualFreePaidID, ReadyProviderCount: 1, ReadySlotsTotal: 1, ReadySlotsFree: 1, MaxContextTokens: 8192},
	}, listingRateCard(), time.Unix(1, 0).UTC())
	if len(doc.Data) != len(openRouterListings) {
		t.Fatalf("len(data)=%d want listings without free alias", len(doc.Data))
	}
	paid := rowByID(t, doc, testDualFreePaidID)
	if paid.IsFree {
		t.Fatalf("unexpected row: %+v", paid)
	}
	for _, row := range doc.Data {
		if row.ID == testDualFreeFreeID {
			t.Fatal("free alias must stay omitted until capacity can be split")
		}
	}
}

func TestProjectOpenRouterModelsFailsClosedOnInvalidPaidRateCard(t *testing.T) {
	pool := []openRouterPoolSnapshot{
		{ID: openRouterGLM53UncensoredID, ReadyProviderCount: 1, ReadySlotsTotal: 1, ReadySlotsFree: 1, MaxContextTokens: 8192},
	}
	tests := []struct {
		name string
		card openRouterRateCard
	}{
		{
			name: "missing catalog key",
			card: openRouterRateCard{USDPerMillionCredits: 1, Rows: map[string]openRouterRateCardRow{}},
		},
		{
			name: "zero usd conversion",
			card: openRouterRateCard{USDPerMillionCredits: 0, Rows: map[string]openRouterRateCardRow{
				openRouterGLM53UncensoredCatalogKey: {PromptRatePerMtok: 13500, CompletionRatePerMtok: 27000},
			}},
		},
		{
			name: "zero prompt rate",
			card: openRouterRateCard{USDPerMillionCredits: 1, Rows: map[string]openRouterRateCardRow{
				openRouterGLM53UncensoredCatalogKey: {PromptRatePerMtok: 0, CompletionRatePerMtok: 27000},
			}},
		},
		{
			name: "missing listed catalog key among other rows",
			card: func() openRouterRateCard {
				card := listingRateCard()
				delete(card.Rows, openRouterGLM53UncensoredCatalogKey)
				card.Rows["meta-llama/llama-3.2-3b-instruct"] = openRouterRateCardRow{PromptRatePerMtok: 13500, CompletionRatePerMtok: 27000}
				return card
			}(),
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if _, err := projectOpenRouterModels(pool, tt.card, 32768, time.Unix(1, 0).UTC()); err == nil {
				t.Fatal("expected invalid paid rate card to fail closed")
			}
		})
	}
}

func TestOpenRouterModelsHandlerUnauthenticated(t *testing.T) {
	poolz := `{"pool":[{"model_id":"Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2","state":"ready","slots_free":2,"slots_total":2,"max_context_tokens":8192,"auth_state":"bearer_validated"},{"model_id":"mlx-community/Llama-3.2-3B-Instruct-4bit","state":"ready","slots_free":2,"slots_total":2,"max_context_tokens":8192,"auth_state":"bearer_validated"}]}`
	rateCard := listingRateCardJSON(t)
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		switch {
		case strings.HasSuffix(r.URL.Path, "/poolz"):
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, poolz), nil
		case strings.HasSuffix(r.URL.Path, "/v1/rate-card"):
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, rateCard), nil
		case strings.HasSuffix(r.URL.Path, "/v1/models"):
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, coordinatorModelsJSON(t, fullCapabilities())), nil
		default:
			return responseWithBody(http.StatusNotFound, nil, `{}`), nil
		}
	})}
	h, _, _, _ := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Coordinator.OperatorURL = "http://operator.test"
	}, WithHTTPClient(client))
	resp := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, openRouterModelsPath, nil)
	h.ServeHTTP(resp, req)
	if resp.Code != http.StatusOK {
		t.Fatalf("status=%d body=%s", resp.Code, resp.Body.String())
	}
	var doc openRouterModelsDocument
	if err := json.Unmarshal(resp.Body.Bytes(), &doc); err != nil {
		t.Fatalf("decode: %v body=%s", err, resp.Body.String())
	}
	if len(doc.Data) != len(openRouterListings) {
		t.Fatalf("doc rows=%d want %d listings", len(doc.Data), len(openRouterListings))
	}
	row := rowByID(t, doc, openRouterGLM53UncensoredID)
	if row.SchemaVersion != "2.4" || !row.IsReady {
		t.Fatalf("row=%+v", row)
	}
	if !strings.Contains(resp.Body.String(), `"tools":{"type":"boolean"}`) || !strings.Contains(resp.Body.String(), `"structured_outputs":{"type":"boolean"}`) {
		t.Fatalf("handler document missing tool/structured-output descriptors: %s", resp.Body.String())
	}
}

func TestOpenRouterModelsHandlerFailsClosedOnMissingRateCardRow(t *testing.T) {
	poolz := `{"pool":[{"model_id":"Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2","state":"ready","slots_free":1,"slots_total":1,"max_context_tokens":8192,"auth_state":"bearer_validated"}]}`
	rateCard := `{"usd_per_million_credits":1,"rows":{}}`
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		switch {
		case strings.HasSuffix(r.URL.Path, "/poolz"):
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, poolz), nil
		case strings.HasSuffix(r.URL.Path, "/v1/rate-card"):
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, rateCard), nil
		case strings.HasSuffix(r.URL.Path, "/v1/models"):
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, coordinatorModelsJSON(t, fullCapabilities())), nil
		default:
			return responseWithBody(http.StatusNotFound, nil, `{}`), nil
		}
	})}
	h, _, _, _ := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Coordinator.OperatorURL = "http://operator.test"
	}, WithHTTPClient(client))
	resp := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, openRouterModelsPath, nil)
	h.ServeHTTP(resp, req)
	if resp.Code != http.StatusBadGateway {
		t.Fatalf("status=%d body=%s", resp.Code, resp.Body.String())
	}
	if !strings.Contains(resp.Body.String(), "coordinator_rate_card_error") {
		t.Fatalf("body=%s", resp.Body.String())
	}
}

// #1570: the advertised context is the largest context a serving provider
// grants, including a busy provider with no free slot (routing_eligible false,
// serving_eligible true). An unavailable or draining provider's larger context
// is not servable and must not be advertised.
func TestOpenRouterModelsHandlerAdvertisesReadyProviderContextOnly(t *testing.T) {
	poolz := `{"pool":[` +
		`{"model_id":"Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2","state":"ready","slots_free":2,"slots_total":2,"max_context_tokens":32768,"auth_state":"bearer_validated"},` +
		`{"model_id":"Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2","state":"busy","slots_free":0,"slots_total":4,"max_context_tokens":65536,"auth_state":"bearer_validated","routing_eligible":false,"serving_eligible":true},` +
		`{"model_id":"Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2","state":"unavailable","slots_free":0,"slots_total":8,"max_context_tokens":200000,"auth_state":"bearer_validated"},` +
		`{"model_id":"Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2","state":"draining","slots_free":0,"slots_total":8,"max_context_tokens":150000,"auth_state":"bearer_validated"}]}`
	rateCard := listingRateCardJSON(t)
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		switch {
		case strings.HasSuffix(r.URL.Path, "/poolz"):
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, poolz), nil
		case strings.HasSuffix(r.URL.Path, "/v1/rate-card"):
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, rateCard), nil
		case strings.HasSuffix(r.URL.Path, "/v1/models"):
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, coordinatorModelsJSON(t, fullCapabilities())), nil
		default:
			return responseWithBody(http.StatusNotFound, nil, `{}`), nil
		}
	})}
	h, _, _, _ := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Coordinator.OperatorURL = "http://operator.test"
	}, WithHTTPClient(client))
	resp := httptest.NewRecorder()
	h.ServeHTTP(resp, httptest.NewRequest(http.MethodGet, openRouterModelsPath, nil))
	if resp.Code != http.StatusOK {
		t.Fatalf("status=%d body=%s", resp.Code, resp.Body.String())
	}
	var doc openRouterModelsDocument
	if err := json.Unmarshal(resp.Body.Bytes(), &doc); err != nil {
		t.Fatalf("decode: %v", err)
	}
	row := rowByID(t, doc, openRouterGLM53UncensoredID)
	if got := row.InputModalities[0].SupportedInputs.MaxContextLength.Value; got != 65536 {
		t.Fatalf("max_context_length=%d, want the busy provider's 65536", got)
	}
}

// #1570: a model whose only serving provider is busy with no free slot keeps
// its servable context (not the 8192 placeholder) while is_ready stays false.
func TestOpenRouterModelsHandlerKeepsContextWhenOnlyProviderIsFull(t *testing.T) {
	poolz := `{"pool":[` +
		`{"model_id":"Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2","state":"busy","slots_free":0,"slots_total":8,"max_context_tokens":200000,"auth_state":"bearer_validated","routing_eligible":false,"serving_eligible":true},` +
		`{"model_id":"Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2","state":"busy","slots_free":0,"slots_total":8,"max_context_tokens":250000,"auth_state":"bearer_validated","routing_eligible":false,"serving_eligible":false}]}`
	rateCard := listingRateCardJSON(t)
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		switch {
		case strings.HasSuffix(r.URL.Path, "/poolz"):
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, poolz), nil
		case strings.HasSuffix(r.URL.Path, "/v1/rate-card"):
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, rateCard), nil
		case strings.HasSuffix(r.URL.Path, "/v1/models"):
			return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, coordinatorModelsJSON(t, fullCapabilities())), nil
		default:
			return responseWithBody(http.StatusNotFound, nil, `{}`), nil
		}
	})}
	h, _, _, _ := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Coordinator.OperatorURL = "http://operator.test"
	}, WithHTTPClient(client))
	resp := httptest.NewRecorder()
	h.ServeHTTP(resp, httptest.NewRequest(http.MethodGet, openRouterModelsPath, nil))
	if resp.Code != http.StatusOK {
		t.Fatalf("status=%d body=%s", resp.Code, resp.Body.String())
	}
	var doc openRouterModelsDocument
	if err := json.Unmarshal(resp.Body.Bytes(), &doc); err != nil {
		t.Fatalf("decode: %v", err)
	}
	row := rowByID(t, doc, openRouterGLM53UncensoredID)
	if got := row.InputModalities[0].SupportedInputs.MaxContextLength.Value; got != 200000 {
		t.Fatalf("max_context_length=%d, want the serving-eligible full provider's 200000", got)
	}
	if row.IsReady {
		t.Fatalf("is_ready must stay false with no free ready slot")
	}
	// #2371: /v1/status lists the full provider's model as busy (no free
	// slots), not degraded; the serving-ineligible row stays excluded.
	statusResp := httptest.NewRecorder()
	h.ServeHTTP(statusResp, httptest.NewRequest(http.MethodGet, "/v1/status", nil))
	var status statusResponse
	if err := json.Unmarshal(statusResp.Body.Bytes(), &status); err != nil {
		t.Fatalf("decode status: %v", err)
	}
	if len(status.Models) != 1 || status.Models[0].ProviderCount != 1 || status.Models[0].Degraded || status.Models[0].Availability != "no_free_slots" || status.Pool.Busy != 1 {
		t.Fatalf("/v1/status = %s, want one busy no_free_slots model row", statusResp.Body.String())
	}
}

// Re-audit r1 (#2107): OpenRouter parameters project from the coordinator's
// capability result after eligibility and buyer-UX conformance masking, so a
// capability /v1/models withholds is never advertised to OpenRouter.
func TestOpenRouterSupportedParametersFollowCoordinatorMasking(t *testing.T) {
	model := openRouterGLM53UncensoredID
	has := func(params map[string]openRouterParameterDescriptor, key string) bool {
		_, ok := params[key]
		return ok
	}
	full := openRouterSupportedParameters(model, 4096, fullCapabilities("none", "required", "named"))
	if !has(full, "tools") || !has(full, "response_format") || !has(full, "structured_outputs") || strings.Join(full["tool_choice"].Values, ",") != "auto,none,required" {
		t.Fatalf("unmasked capabilities: %+v", full)
	}
	noTools := fullCapabilities("none", "required")
	noTools.Tools = false
	if params := openRouterSupportedParameters(model, 4096, noTools); has(params, "tools") || has(params, "tool_choice") || !has(params, "response_format") {
		t.Fatalf("masked tools still advertised: %+v", params)
	}
	noFormat := fullCapabilities()
	noFormat.ResponseFormat = false
	if params := openRouterSupportedParameters(model, 4096, noFormat); has(params, "response_format") || has(params, "structured_outputs") || !has(params, "tools") {
		t.Fatalf("masked response_format still advertised: %+v", params)
	}
	if params := openRouterSupportedParameters(model, 4096, fullCapabilities("none")); strings.Join(params["tool_choice"].Values, ",") != "auto,none" {
		t.Fatalf("masked required still advertised: %+v", params["tool_choice"])
	}
	if params := openRouterSupportedParameters(model, 4096, nil); has(params, "tools") || has(params, "response_format") || !has(params, "max_tokens") {
		t.Fatalf("no coordinator capabilities must advertise base parameters only: %+v", params)
	}
	// The family predicates still bound the projection.
	if params := openRouterSupportedParameters("mlx-community/Qwen2-VL-2B-Instruct-4bit", 4096, fullCapabilities()); has(params, "tools") {
		t.Fatalf("non-tool family advertised tools: %+v", params)
	}
}

func TestOpenRouterModelsHandlerProjectsMaskedCoordinatorCapabilities(t *testing.T) {
	poolz := `{"pool":[{"model_id":"Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2","state":"ready","slots_free":2,"slots_total":2,"max_context_tokens":8192,"auth_state":"bearer_validated","runtime_source":"mlx_cache","tool_selection_capabilities":[{"model_id":"Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2","runtime":"mlx_cache","modes":["auto","none","required","named"],"validation":"schema-holdback-v1"}]}]}`
	rateCard := listingRateCardJSON(t)
	masked := &openRouterModelCapabilities{Tools: false, ToolChoice: []string{}, ResponseFormat: false}
	for _, tc := range []struct {
		name       string
		status     int
		body       string
		wantStatus int
	}{
		{"masked", http.StatusOK, coordinatorModelsJSON(t, masked), http.StatusOK},
		{"unlisted", http.StatusOK, coordinatorModelsJSON(t, nil), http.StatusOK},
		{"models_error", http.StatusBadGateway, `{}`, http.StatusServiceUnavailable},
		{"models_malformed", http.StatusOK, `{"data":`, http.StatusServiceUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
				switch {
				case strings.HasSuffix(r.URL.Path, "/poolz"):
					return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, poolz), nil
				case strings.HasSuffix(r.URL.Path, "/v1/rate-card"):
					return responseWithBody(http.StatusOK, http.Header{"Content-Type": []string{"application/json"}}, rateCard), nil
				case strings.HasSuffix(r.URL.Path, "/v1/models"):
					return responseWithBody(tc.status, http.Header{"Content-Type": []string{"application/json"}}, tc.body), nil
				default:
					return responseWithBody(http.StatusNotFound, nil, `{}`), nil
				}
			})}
			h, _, _, _ := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
				cfg.Coordinator.BuyerURL = "http://coordinator.test"
				cfg.Coordinator.OperatorURL = "http://operator.test"
			}, WithHTTPClient(client))
			resp := httptest.NewRecorder()
			h.ServeHTTP(resp, httptest.NewRequest(http.MethodGet, openRouterModelsPath, nil))
			if resp.Code != tc.wantStatus {
				t.Fatalf("status=%d body=%s", resp.Code, resp.Body.String())
			}
			if tc.wantStatus != http.StatusOK {
				assertErrorCode(t, resp.Body.String(), "coordinator_unavailable")
				return
			}
			if tc.name == "unlisted" && strings.Contains(resp.Body.String(), `"is_ready":true`) {
				t.Fatalf("a model /v1/models does not list must not be ready: %s", resp.Body.String())
			}
			// /poolz declares every mode, but the coordinator's masked
			// capability result is what OpenRouter sees.
			for _, forbidden := range []string{`"tools":`, `"tool_choice":`, `"response_format":`, `"structured_outputs":`} {
				if strings.Contains(resp.Body.String(), forbidden) {
					t.Fatalf("masked parameter %s advertised: %s", forbidden, resp.Body.String())
				}
			}
		})
	}
}

// A new model reaches the document with no gateway change: the coordinator
// lists it and names the rate-card key it bills under.
func TestOpenRouterModelsHandlerListsNewModelByCoordinatorAlias(t *testing.T) {
	poolz := `{"pool":[` +
		`{"model_id":"someone/New-Model-remix","state":"ready","slots_free":2,"slots_total":2,"max_context_tokens":8192,"auth_state":"bearer_validated"},` +
		`{"model_id":"someone/Pinned-Only-remix","state":"ready","slots_free":2,"slots_total":2,"max_context_tokens":8192,"auth_state":"bearer_validated"}]}`
	card := listingRateCard()
	card.Rows["vendor/new-model"] = openRouterRateCardRow{PromptRatePerMtok: 1000, CompletionRatePerMtok: 3000}
	card.Rows["someone/Pinned-Only-remix"] = openRouterRateCardRow{PromptRatePerMtok: 1000, CompletionRatePerMtok: 3000}
	rateCard, err := json.Marshal(card)
	if err != nil {
		t.Fatal(err)
	}
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		header := http.Header{"Content-Type": []string{"application/json"}}
		switch {
		case strings.HasSuffix(r.URL.Path, "/poolz"):
			return responseWithBody(http.StatusOK, header, poolz), nil
		case strings.HasSuffix(r.URL.Path, "/v1/rate-card"):
			return responseWithBody(http.StatusOK, header, string(rateCard)), nil
		case strings.HasSuffix(r.URL.Path, "/v1/models"):
			return responseWithBody(http.StatusOK, header, `{"data":[{"id":"someone/New-Model-remix","aliases":["vendor/new-model"],"capabilities":{"tools":false}}]}`), nil
		default:
			return responseWithBody(http.StatusNotFound, nil, `{}`), nil
		}
	})}
	h, _, _, _ := newTestHarnessConfig(t, fakeOAuth{}, func(cfg *config.Config) {
		cfg.Coordinator.BuyerURL = "http://coordinator.test"
		cfg.Coordinator.OperatorURL = "http://operator.test"
	}, WithHTTPClient(client))
	resp := httptest.NewRecorder()
	h.ServeHTTP(resp, httptest.NewRequest(http.MethodGet, openRouterModelsPath, nil))
	var doc openRouterModelsDocument
	if err := json.Unmarshal(resp.Body.Bytes(), &doc); err != nil || resp.Code != http.StatusOK {
		t.Fatalf("status=%d err=%v body=%s", resp.Code, err, resp.Body.String())
	}
	if len(doc.Data) != len(openRouterListings)+1 {
		t.Fatalf("want the fixed rows and the new model only: %+v", doc.Data)
	}
	row := rowByID(t, doc, "someone/New-Model-remix")
	if !row.IsReady || row.OutputModalities[0].Pricing[0].CostUSD != "0.000000003" {
		t.Fatalf("row=%+v", row)
	}
}
