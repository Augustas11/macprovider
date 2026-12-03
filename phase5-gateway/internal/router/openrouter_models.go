package router

import (
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
)

const (
	openRouterModelsPath                       = "/v1/openrouter/models"
	openRouterSchemaVersion                    = "2.4"
	openRouterCatalogCreatedAt                 = 1789776000 // 2026-09-19 priced-v1 cut
	openRouterGLM53UncensoredID                = "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2"
	openRouterGLM53UncensoredCatalogKey        = "zai-org/glm-5.3-flash-uncensored"
	openRouterGLM53UncensoredSlug              = "z-ai/glm-5.3-flash-uncensored"
	openRouterGLM53UncensoredCreatedAt         = 1794182400 // 2026-11-09 catalog listing
	openRouterInkling2MiniUncensoredID         = "aug11/Inkling-2-Mini-oQ4e-mtp-uncensored"
	openRouterInkling2MiniUncensoredCatalogKey = "openuncensored/inkling-2-mini-uncensored"
	openRouterInkling2MiniUncensoredSlug       = "openuncensored/inkling-2-mini-uncensored"
	openRouterInkling2MiniUncensoredCreatedAt  = 1795478400 // 2026-11-24 catalog listing
	openRouterRateCardMaxBytes                 = 4 << 20
	openRouterRequestsPerMinutePerSlot         = 1
	openRouterTokensPerSecondPerSlot           = 10
)

type openRouterListingSpec struct {
	PoolID         string
	FreeID         string
	CatalogKey     string
	OpenRouterSlug string
	Name           string
	HuggingFaceID  string
	Tokenizer      string
	Quantization   string
	Created        int64
	DualFree       bool
	// Served marks a row derived from the live pool, not openRouterListings.
	Served bool
}

// openRouterListings are the rows published whether or not a provider serves
// them now (SPEC-006 §5.3.2). Every other model a provider serves is listed
// while it is served and priced (openRouterServedListings), so a new model
// needs no gateway release.
var openRouterListings = []openRouterListingSpec{
	{
		PoolID:         openRouterGLM53UncensoredID,
		CatalogKey:     openRouterGLM53UncensoredCatalogKey,
		OpenRouterSlug: openRouterGLM53UncensoredSlug,
		Name:           "GLM 5.3 Flash Uncensored (4-bit)",
		HuggingFaceID:  openRouterGLM53UncensoredID,
		Created:        openRouterGLM53UncensoredCreatedAt,
	},
	{
		PoolID:         openRouterInkling2MiniUncensoredID,
		CatalogKey:     openRouterInkling2MiniUncensoredCatalogKey,
		OpenRouterSlug: openRouterInkling2MiniUncensoredSlug,
		Name:           "Inkling 2 Mini Uncensored (4-bit)",
		HuggingFaceID:  openRouterInkling2MiniUncensoredID,
		Created:        openRouterInkling2MiniUncensoredCreatedAt,
	},
}

type openRouterModelsDocument struct {
	Data []openRouterModelV24 `json:"data"`
}

type openRouterModelV24 struct {
	SchemaVersion    string                       `json:"schema_version"`
	ID               string                       `json:"id"`
	Name             string                       `json:"name"`
	Created          int64                        `json:"created"`
	Quantization     string                       `json:"quantization,omitempty"`
	Tokenizer        string                       `json:"tokenizer,omitempty"`
	HuggingFaceID    string                       `json:"hugging_face_id"`
	InputModalities  []openRouterInputModality    `json:"input_modalities"`
	OutputModalities []openRouterOutputModality   `json:"output_modalities"`
	Capacity         []openRouterCapacityEntry    `json:"capacity,omitempty"`
	DeploymentRegion string                       `json:"deployment_region"`
	Compliance       openRouterCompliance         `json:"compliance"`
	IsReady          bool                         `json:"is_ready"`
	IsFree           bool                         `json:"is_free"`
	OpenRouter       *openRouterIdentityExtension `json:"openrouter,omitempty"`
}

type openRouterInputModality struct {
	Type            string                     `json:"type"`
	SupportedInputs openRouterTextInputSupport `json:"supported_inputs"`
	Pricing         []openRouterPricingEntry   `json:"pricing"`
	Capacity        []openRouterCapacityEntry  `json:"capacity,omitempty"`
}

type openRouterTextInputSupport struct {
	MaxContextLength openRouterIntegerLimit `json:"max_context_length"`
}

type openRouterIntegerLimit struct {
	Value int    `json:"value"`
	Unit  string `json:"unit,omitempty"`
}

type openRouterPricingEntry struct {
	Type    string `json:"type"`
	Unit    string `json:"unit"`
	CostUSD string `json:"cost_usd"`
}

type openRouterCapacityEntry struct {
	Type  string `json:"type"`
	Unit  string `json:"unit"`
	Per   string `json:"per,omitempty"`
	Value int    `json:"value"`
}

type openRouterOutputModality struct {
	Type                string                                   `json:"type"`
	MaxLength           openRouterIntegerLimit                   `json:"max_length"`
	Streaming           bool                                     `json:"streaming"`
	SupportedParameters map[string]openRouterParameterDescriptor `json:"supported_parameters"`
	Pricing             []openRouterPricingEntry                 `json:"pricing"`
	Capacity            []openRouterCapacityEntry                `json:"capacity,omitempty"`
}

type openRouterParameterDescriptor struct {
	Type       string                                   `json:"type"`
	Min        *float64                                 `json:"min,omitempty"`
	Max        *float64                                 `json:"max,omitempty"`
	Values     []string                                 `json:"values,omitempty"`
	Unit       string                                   `json:"unit,omitempty"`
	MaxItems   int                                      `json:"max_items,omitempty"`
	Properties map[string]openRouterParameterDescriptor `json:"properties,omitempty"`
}

type openRouterTextCostUSD struct {
	Prompt     string `json:"prompt"`
	Completion string `json:"completion"`
}

type openRouterCompliance struct {
	ZDR bool `json:"zdr"`
}

type openRouterIdentityExtension struct {
	Slug string `json:"slug"`
}

type openRouterRateCard struct {
	USDPerMillionCredits float64                          `json:"usd_per_million_credits"`
	Rows                 map[string]openRouterRateCardRow `json:"rows"`
}

type openRouterRateCardRow struct {
	PromptRatePerMtok     int64 `json:"prompt_rate_per_mtok"`
	CompletionRatePerMtok int64 `json:"completion_rate_per_mtok"`
}

type openRouterPoolSnapshot struct {
	ID                 string
	ReadyProviderCount int
	ReadySlotsTotal    int
	ReadySlotsFree     int
	MaxContextTokens   int
	Aliases            []string
	// Capabilities is the coordinator's /v1/models capability object for the
	// model: provider eligibility and buyer-UX conformance masking already
	// applied. Nil when the coordinator lists no serving provider for it.
	Capabilities *openRouterModelCapabilities
}

// openRouterModelCapabilities is the part of the coordinator's per-model
// /v1/models capability object (SPEC-006 §21) that OpenRouter parameters
// project from.
type openRouterModelCapabilities struct {
	Tools          bool     `json:"tools"`
	ToolChoice     []string `json:"tool_choice"`
	ResponseFormat bool     `json:"response_format"`
}

const openRouterCoordinatorModelsMaxBytes = 4 << 20

func (s *Server) handleOpenRouterModels(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	status, err := s.statusFromPoolz(r.Context())
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "coordinator_unavailable", "Coordinator unavailable")
		return
	}
	listed, err := s.fetchCoordinatorListedModels(r)
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "coordinator_unavailable", "Coordinator unavailable")
		return
	}
	rateCard, err := s.fetchOpenRouterRateCard(r)
	if err != nil {
		writeError(w, http.StatusBadGateway, "api_error", "coordinator_rate_card_error", "Coordinator rate-card error")
		return
	}
	pool := make([]openRouterPoolSnapshot, 0, len(status.Models))
	for _, model := range status.Models {
		// /poolz also reports sessions ordinary buyers are never routed to
		// (pinned-only, pending admission); /v1/models does not.
		entry, ok := listed[model.ID]
		if !ok {
			continue
		}
		pool = append(pool, openRouterPoolSnapshot{
			ID:                 model.ID,
			ReadyProviderCount: model.ReadyProviderCount,
			ReadySlotsTotal:    model.ReadySlotsTotal,
			ReadySlotsFree:     model.ReadySlotsFree,
			// #1570: only a serving provider's granted context is servable.
			MaxContextTokens: status.ServingMaxContextTokens[model.ID],
			Aliases:          entry.Aliases,
			Capabilities:     entry.Capabilities,
		})
	}
	// A model whose only serving providers are busy with no free slot has no
	// routable status row but still has a servable context.
	for id, contextTokens := range status.ServingMaxContextTokens {
		entry, ok := listed[id]
		if !ok {
			continue
		}
		found := false
		for _, model := range status.Models {
			if model.ID == id {
				found = true
				break
			}
		}
		if !found {
			pool = append(pool, openRouterPoolSnapshot{ID: id, MaxContextTokens: contextTokens, Aliases: entry.Aliases, Capabilities: entry.Capabilities})
		}
	}
	doc, err := projectOpenRouterModels(pool, rateCard, s.cfg.Limits.MaxTokensPerRequest, s.now())
	if err != nil {
		writeError(w, http.StatusBadGateway, "api_error", "coordinator_rate_card_error", "Coordinator rate-card error")
		return
	}
	if r.Method == http.MethodHead {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "public, max-age=15")
		w.WriteHeader(http.StatusOK)
		return
	}
	w.Header().Set("Cache-Control", "public, max-age=15")
	writeJSON(w, http.StatusOK, doc)
}

type openRouterListedModel struct {
	ID           string                       `json:"id"`
	Aliases      []string                     `json:"aliases"`
	Capabilities *openRouterModelCapabilities `json:"capabilities"`
}

// fetchCoordinatorListedModels reads the coordinator's /v1/models, the models
// ordinary buyers can be routed to, keyed by id. Capabilities are the result
// after provider eligibility and buyer-UX conformance masking. OpenRouter
// parameters never widen them.
func (s *Server) fetchCoordinatorListedModels(r *http.Request) (map[string]openRouterListedModel, error) {
	upReq, err := http.NewRequestWithContext(r.Context(), http.MethodGet, strings.TrimRight(s.coordinatorBuyerURL(), "/")+"/v1/models", nil)
	if err != nil {
		return nil, err
	}
	upReq.Header.Set("X-Request-ID", requestID(r))
	resp, err := s.client.Do(upReq)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return nil, fmt.Errorf("models status %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, openRouterCoordinatorModelsMaxBytes+1))
	if err != nil {
		return nil, err
	}
	if int64(len(body)) > openRouterCoordinatorModelsMaxBytes {
		return nil, fmt.Errorf("models response too large")
	}
	var doc struct {
		Data []openRouterListedModel `json:"data"`
	}
	if err := json.Unmarshal(body, &doc); err != nil {
		return nil, err
	}
	out := make(map[string]openRouterListedModel, len(doc.Data))
	for _, model := range doc.Data {
		if model.ID != "" && model.Capabilities != nil {
			out[model.ID] = model
		}
	}
	return out, nil
}

func (s *Server) fetchOpenRouterRateCard(r *http.Request) (openRouterRateCard, error) {
	upReq, err := http.NewRequestWithContext(r.Context(), http.MethodGet, strings.TrimRight(s.coordinatorBuyerURL(), "/")+"/v1/rate-card", nil)
	if err != nil {
		return openRouterRateCard{}, err
	}
	upReq.Header.Set("X-Request-ID", requestID(r))
	resp, err := s.client.Do(upReq)
	if err != nil {
		return openRouterRateCard{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return openRouterRateCard{}, fmt.Errorf("rate-card status %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, openRouterRateCardMaxBytes+1))
	if err != nil {
		return openRouterRateCard{}, err
	}
	if int64(len(body)) > openRouterRateCardMaxBytes {
		return openRouterRateCard{}, fmt.Errorf("rate-card too large")
	}
	var card openRouterRateCard
	if err := json.Unmarshal(body, &card); err != nil {
		return openRouterRateCard{}, err
	}
	return card, nil
}

func projectOpenRouterModels(pool []openRouterPoolSnapshot, rateCard openRouterRateCard, maxTokensPerRequest int64, now time.Time) (openRouterModelsDocument, error) {
	byID := make(map[string]openRouterPoolSnapshot, len(pool))
	for _, model := range pool {
		byID[model.ID] = model
	}
	created := now.UTC().Unix()
	listings := append(append([]openRouterListingSpec(nil), openRouterListings...), openRouterServedListings(pool, rateCard)...)
	data := make([]openRouterModelV24, 0, len(listings)+1)
	for _, listing := range listings {
		live, ok := byID[listing.PoolID]
		if !ok {
			live = openRouterPoolSnapshot{ID: listing.PoolID}
		}
		ready := live.ReadySlotsFree > 0
		contextLength := live.MaxContextTokens
		if contextLength < 1 {
			contextLength = 8192
		}
		shareCount := 1
		if listing.DualFree && listing.FreeID != "" && openRouterBaseConcurrency(live) >= 2 {
			shareCount = 2
		}
		paidCost, err := textCostUSDFromRateCard(rateCard, listing.CatalogKey)
		if err != nil {
			return openRouterModelsDocument{}, err
		}
		data = append(data, openRouterModelRow(listing, listing.PoolID, false, ready, contextLength, maxTokensPerRequest, live, 0, shareCount, paidCost, created))
		if shareCount == 2 {
			freeCost := openRouterTextCostUSD{Prompt: "0", Completion: "0"}
			data = append(data, openRouterModelRow(listing, listing.FreeID, true, ready, contextLength, maxTokensPerRequest, live, 1, shareCount, freeCost, created))
		}
	}
	return openRouterModelsDocument{Data: data}, nil
}

// openRouterServedListings lists each served pool model that has its own
// positive rate-card row. A model with no such row is skipped, never priced at
// the default row. It declares no slug and no quantization, so OpenRouter
// matches it by hugging_face_id or by hand.
func openRouterServedListings(pool []openRouterPoolSnapshot, rateCard openRouterRateCard) []openRouterListingSpec {
	fixed := make(map[string]bool, len(openRouterListings))
	for _, listing := range openRouterListings {
		fixed[strings.ToLower(listing.PoolID)] = true
	}
	var out []openRouterListingSpec
	for _, model := range pool {
		id := strings.ToLower(model.ID)
		// Trusted-pool models and free SKUs never appear as paid public rows.
		if fixed[id] || strings.HasPrefix(id, "pool/") || strings.HasSuffix(id, "-free") || model.MaxContextTokens < 1 {
			continue
		}
		key, ok := openRouterRateCardKey(rateCard, model)
		if !ok {
			continue
		}
		out = append(out, openRouterListingSpec{
			PoolID:        model.ID,
			CatalogKey:    key,
			Name:          model.ID[strings.LastIndexByte(model.ID, '/')+1:],
			HuggingFaceID: model.ID,
			Created:       openRouterCatalogCreatedAt,
			Served:        true,
		})
	}
	// Each exact id keeps its own row: OpenRouter hides an endpoint whose id
	// disappears, so no provider's spelling may displace another's.
	sort.Slice(out, func(i, j int) bool { return out[i].PoolID < out[j].PoolID })
	return out
}

// openRouterRateCardKey finds the rate-card row billing charges for model: its
// id, then its normalized key. The coordinator's aliases cover a model newer
// than this gateway's alias table.
func openRouterRateCardKey(rateCard openRouterRateCard, model openRouterPoolSnapshot) (string, bool) {
	for _, key := range append([]string{model.ID, config.NormalizeModelKey(model.ID)}, model.Aliases...) {
		if key == "default" {
			continue
		}
		if _, ok := rateCard.Rows[key]; ok {
			_, err := textCostUSDFromRateCard(rateCard, key)
			return key, err == nil
		}
	}
	return "", false
}

func openRouterModelRow(listing openRouterListingSpec, id string, isFree, ready bool, contextLength int, maxTokensPerRequest int64, live openRouterPoolSnapshot, shareIndex, shareCount int, cost openRouterTextCostUSD, created int64) openRouterModelV24 {
	name := listing.Name
	if isFree {
		name += " (free)"
	}
	if listing.Created > 0 {
		created = listing.Created
	}
	quantization := listing.Quantization
	if quantization == "" && !listing.Served {
		quantization = "int4"
	}
	maxOutput := contextLength
	if int64(maxOutput) > maxTokensPerRequest {
		maxOutput = int(maxTokensPerRequest)
	}
	capacity := openRouterCapacityEntries(live, maxOutput, shareIndex, shareCount)
	return openRouterModelV24{
		SchemaVersion: openRouterSchemaVersion,
		ID:            id,
		Name:          name,
		Created:       created,
		Quantization:  quantization,
		Tokenizer:     listing.Tokenizer,
		HuggingFaceID: listing.HuggingFaceID,
		InputModalities: []openRouterInputModality{{
			Type:            "text",
			SupportedInputs: openRouterTextInputSupport{MaxContextLength: openRouterIntegerLimit{Value: contextLength, Unit: "token"}},
			Pricing:         []openRouterPricingEntry{{Type: "prompt", Unit: "token", CostUSD: cost.Prompt}},
			Capacity:        openRouterPositiveCapacity(openRouterCapacityEntry{Type: "prompt", Unit: "token", Per: "minute", Value: capacity.TokensPerMinute}),
		}},
		OutputModalities: []openRouterOutputModality{{
			Type:                "text",
			MaxLength:           openRouterIntegerLimit{Value: maxOutput, Unit: "token"},
			Streaming:           true,
			SupportedParameters: openRouterSupportedParameters(listing.PoolID, maxOutput, live.Capabilities),
			Pricing:             []openRouterPricingEntry{{Type: "completion", Unit: "token", CostUSD: cost.Completion}},
			Capacity:            openRouterPositiveCapacity(openRouterCapacityEntry{Type: "completion", Unit: "token", Per: "minute", Value: capacity.TokensPerMinute}),
		}},
		Capacity: openRouterPositiveCapacity(
			openRouterCapacityEntry{Type: "request", Unit: "request", Per: "minute", Value: capacity.RequestsPerMinute},
			openRouterCapacityEntry{Type: "concurrency", Unit: "request", Value: capacity.Concurrency},
		),
		DeploymentRegion: "global-volunteer-fleet",
		Compliance:       openRouterCompliance{ZDR: false},
		IsReady:          ready,
		IsFree:           isFree,
		OpenRouter:       openRouterIdentity(listing, isFree),
	}
}

// openRouterPositiveCapacity drops zero entries: schema 2.4 rejects a row whose
// capacity value is not positive.
func openRouterPositiveCapacity(entries ...openRouterCapacityEntry) []openRouterCapacityEntry {
	var out []openRouterCapacityEntry
	for _, entry := range entries {
		if entry.Value > 0 {
			out = append(out, entry)
		}
	}
	return out
}

type openRouterDerivedCapacity struct {
	Concurrency       int
	RequestsPerMinute int
	TokensPerMinute   int
}

func openRouterBaseConcurrency(live openRouterPoolSnapshot) int {
	concurrency := live.ReadySlotsTotal
	if concurrency < 1 {
		concurrency = live.ReadyProviderCount
	}
	if concurrency < 1 {
		return 0
	}
	return concurrency
}

func openRouterCapacityEntries(live openRouterPoolSnapshot, maxOutputTokens int, shareIndex, shareCount int) openRouterDerivedCapacity {
	concurrency := openRouterBaseConcurrency(live)
	if shareCount > 1 {
		base := concurrency / shareCount
		remainder := concurrency % shareCount
		concurrency = base
		if shareIndex < remainder {
			concurrency++
		}
		if concurrency < 1 {
			concurrency = 1
		}
	}
	requestsPerMinute := concurrency * openRouterRequestsPerMinutePerSlot
	return openRouterDerivedCapacity{
		Concurrency:       concurrency,
		RequestsPerMinute: requestsPerMinute,
		TokensPerMinute:   concurrency * openRouterTokensPerSecondPerSlot * 60,
	}
}

func openRouterIdentity(listing openRouterListingSpec, isFree bool) *openRouterIdentityExtension {
	slug := listing.OpenRouterSlug
	if slug == "" {
		return nil
	}
	if isFree {
		slug += ":free"
	}
	return &openRouterIdentityExtension{Slug: slug}
}

// openRouterSupportedParameters projects tool and structured-output
// parameters from the coordinator's capability result (caps), bounded by the
// SPEC-018/SPEC-019 family predicates: a capability the coordinator masked,
// or a model it lists no capabilities for, is never advertised.
func openRouterSupportedParameters(modelID string, maxTokens int, caps *openRouterModelCapabilities) map[string]openRouterParameterDescriptor {
	params := map[string]openRouterParameterDescriptor{
		"max_tokens":  openRouterIntegerParameter(1, maxTokens, "token"),
		"temperature": openRouterRangeParameter(0, 2),
		"top_p":       openRouterRangeParameter(0, 1),
		"stop":        {Type: "array", MaxItems: 4},
		"stream":      {Type: "boolean"},
		"seed":        openRouterIntegerParameter(0, 9007199254740991, ""),
	}
	if caps == nil {
		return params
	}
	if caps.Tools && openRouterToolFamilyModel(modelID) {
		params["tools"] = openRouterParameterDescriptor{Type: "boolean"}
		values := []string{"auto"}
		// String modes are projected only from live enforcement capabilities.
		// Named selection is an object; /v1/status and SPEC-018 document it.
		for _, mode := range []string{"none", "required"} {
			for _, supported := range caps.ToolChoice {
				if mode == supported {
					values = append(values, mode)
					break
				}
			}
		}
		params["tool_choice"] = openRouterParameterDescriptor{Type: "enum", Values: values}
	}
	// SPEC-006 v0.9.85: response_format follows the coordinator's capability
	// alone. Every provider renders structured output (SPEC-019 §4 has a
	// generic family besides Qwen and Llama-3.3), so a family filter here hid
	// it from every other row (#2530 5.6).
	if caps.ResponseFormat {
		// response_format is an object on the wire, so it is an OpenRouter
		// object descriptor: its "type" member is the closed SPEC-019 enum
		// and the json_schema body is not machine-described ("unknown").
		params["response_format"] = openRouterParameterDescriptor{
			Type: "object",
			Properties: map[string]openRouterParameterDescriptor{
				"type":        {Type: "enum", Values: []string{"text", "json_object", "json_schema"}},
				"json_schema": {Type: "unknown"},
			},
		}
		params["structured_outputs"] = openRouterParameterDescriptor{Type: "boolean"}
	}
	return params
}

// openRouterToolFamilyModel mirrors the coordinator's toolGrammarFamily
// (SPEC-018 §3.1, #2107): every catalog family whose chat template has a tool
// grammar, which the provider both parses and renders as history. The shared
// fixture testdata/tool-grammar-families.json keeps the copies in step (#2355).
func openRouterToolFamilyModel(modelID string) bool {
	id := strings.ToLower(modelID)
	if strings.Contains(id, "qwen2-vl") || strings.Contains(id, "qwen2vl") {
		return false
	}
	switch id {
	case "radixark/daisyrose-27b", "daisyrose-27b", "mlx-community/daisyrose-27b-4bit":
		// DaisyRose-27B (#2465) ships the Qwen3.8-27B template; exact ids only.
		return true
	case "hygaard/sage-s2.1-flash-oq4e-mtp", "sage-s2.1-flash-oq4e-mtp":
		// Sage S2.1 Flash (#2466) ships the GLM-5.3 template; exact ids only.
		return true
	}
	for _, family := range []string{"gpt-oss", "glm-4.5", "glm-4.6", "glm-4.7", "glm-5", "llama-3.1", "llama-3.2", "llama-3.3",
		"llama3.1", "llama3.2", "llama3.3", "gemma-4", "gemma4", "nemotron-3", "nemotron3", "qwen2.5", "qwen3",
		"deepseek-v4", "deepseek_v4", "lfm2.5-24b-a2b", "minimax-m3", "minimax_m3", "inkling-2", "inkling2"} {
		if strings.Contains(id, family) {
			return true
		}
	}
	return false
}

func openRouterRangeParameter(minValue, maxValue float64) openRouterParameterDescriptor {
	return openRouterParameterDescriptor{Type: "range", Min: &minValue, Max: &maxValue}
}

func openRouterIntegerParameter(minValue, maxValue int, unit string) openRouterParameterDescriptor {
	minFloat := float64(minValue)
	maxFloat := float64(maxValue)
	return openRouterParameterDescriptor{Type: "integer", Min: &minFloat, Max: &maxFloat, Unit: unit}
}

func textCostUSDFromRateCard(card openRouterRateCard, catalogKey string) (openRouterTextCostUSD, error) {
	row, ok := card.Rows[catalogKey]
	if !ok {
		return openRouterTextCostUSD{}, fmt.Errorf("rate-card missing catalog key %q", catalogKey)
	}
	if row.PromptRatePerMtok <= 0 || row.CompletionRatePerMtok <= 0 {
		return openRouterTextCostUSD{}, fmt.Errorf("rate-card invalid non-positive rates for %q", catalogKey)
	}
	usd := card.USDPerMillionCredits
	if usd <= 0 || math.IsNaN(usd) || math.IsInf(usd, 0) {
		return openRouterTextCostUSD{}, fmt.Errorf("rate-card invalid usd_per_million_credits")
	}
	return openRouterTextCostUSD{
		Prompt:     formatUSDPerToken(row.PromptRatePerMtok, usd),
		Completion: formatUSDPerToken(row.CompletionRatePerMtok, usd),
	}, nil
}

func formatUSDPerToken(creditsPerMtok int64, usdPerMillionCredits float64) string {
	if creditsPerMtok <= 0 || usdPerMillionCredits <= 0 {
		return "0"
	}
	// 1 credit = $0.000001 when usd_per_million_credits is 1.0.
	// USD/token = credits_per_mtok * usd_per_million_credits / 1e12
	perToken := float64(creditsPerMtok) * usdPerMillionCredits / 1e12
	s := strconv.FormatFloat(perToken, 'f', 16, 64)
	s = strings.TrimRight(strings.TrimRight(s, "0"), ".")
	if s == "" || s == "-0" {
		return "0"
	}
	return s
}
