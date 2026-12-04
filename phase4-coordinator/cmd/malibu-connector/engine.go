package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/modelidentity"
	"github.com/augstar/macprovider-coordinator/internal/poolmanifest"
)

var (
	errModelNotLoaded  = errors.New("the engine does not serve the pinned model")
	errContextExceeded = errors.New("request exceeds the model context")
)

// engine is one loopback inference server pinned to one hashed model.
type engine struct {
	runtimeSource string // SPEC-042 runtime class
	hashAlgorithm string
	hash          string
	origin        string
	path          string // llama-server's GGUF file, or the model directory of TensorFold or vLLM
	slots         int    // vLLM does not report its own
	files         map[string]os.FileInfo
	paramsB       float64
	client        *http.Client

	mu     sync.Mutex
	limits limits
}

// limits is what the engine last reported about itself.
type limits struct {
	contextTokens int
	slots         int
	tps           float64
	// salted is set when the engine keeps prompts for reuse, apart by cache_salt.
	salted bool
}

// newEngine hashes the model and confirms the engine serves it. A GGUF file is
// llama-server's, a directory is served by TensorFold or vLLM.
func newEngine(ctx context.Context, origin, model string, slots int) (*engine, error) {
	u, err := url.Parse(origin)
	if err != nil || u.Scheme != "http" || !isLoopback(u) {
		return nil, errors.New("-engine must be a loopback http origin")
	}
	path, err := resolvePath(model)
	if err != nil {
		return nil, err
	}
	e := &engine{origin: strings.TrimRight(origin, "/"), path: path, slots: slots, client: &http.Client{
		// A redirect could leave the machine.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Transport:     &http.Transport{Proxy: nil},
	}}
	if e.files, err = modelFiles(path); err != nil {
		return nil, err
	}
	if _, isFile := e.files["."]; isFile {
		e.runtimeSource, e.hashAlgorithm = poolmanifest.RuntimeSourceLlamacppLoopback, modelidentity.GGUFFileV1
		e.hash, err = fileSHA256(path)
	} else {
		e.runtimeSource, e.hashAlgorithm = poolmanifest.RuntimeSourceTensorFoldLoopback, modelidentity.SnapshotManifestV1
		e.hash, err = snapshotSHA256(path, e.files)
	}
	if err != nil {
		return nil, err
	}
	card, err := e.model(ctx)
	if err != nil {
		return nil, err
	}
	e.paramsB = card.Meta.Params / 1e9
	if card.OwnedBy == "vllm" && e.hashAlgorithm == modelidentity.SnapshotManifestV1 {
		e.runtimeSource = poolmanifest.RuntimeSourceVLLMLoopback
	}
	if err := e.check(ctx); err != nil {
		return nil, err
	}
	// One short completion proves the model answers and measures its speed.
	probe := map[string]any{"messages": []any{map[string]any{"role": "user", "content": "Count to twenty."}}, "max_tokens": 32}
	if _, err := e.complete(ctx, probe, "", nil); err != nil {
		return nil, fmt.Errorf("startup completion: %w", err)
	}
	return e, nil
}

// modelFiles lists every regular file of the model by its relative path. A
// single file is listed as ".".
func modelFiles(root string) (map[string]os.FileInfo, error) {
	files := map[string]os.FileInfo{}
	return files, filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		if !d.Type().IsRegular() {
			return fmt.Errorf("%s is not a regular file", path)
		}
		rel, err := filepath.Rel(root, path)
		if err != nil {
			return err
		}
		files[rel], err = d.Info()
		return err
	})
}

func fileSHA256(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// snapshotSHA256 is the SPEC-023 §3.2 canonical manifest digest.
func snapshotSHA256(root string, files map[string]os.FileInfo) (string, error) {
	h := sha256.New()
	for _, rel := range slices.Sorted(maps.Keys(files)) {
		if st, ok := files[rel].Sys().(*syscall.Stat_t); !ok || st.Nlink != 1 {
			return "", fmt.Errorf("%s has more than one hard link", rel)
		}
		if strings.ContainsFunc(rel, func(r rune) bool { return r < 0x20 || r == 0x7f }) {
			return "", fmt.Errorf("%q has a control character in its name", rel)
		}
		sum, err := fileSHA256(filepath.Join(root, rel))
		if err != nil {
			return "", err
		}
		fmt.Fprintf(h, "%s\n%d\n%s\n", filepath.ToSlash(rel), files[rel].Size(), sum)
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func resolvePath(path string) (string, error) {
	abs, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	return filepath.EvalSymlinks(abs)
}

func (e *engine) capacity() limits {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.limits
}

func (e *engine) get(ctx context.Context, path string, out any) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, e.origin+path, nil)
	if err != nil {
		return err
	}
	resp, err := e.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("%s: status %d", path, resp.StatusCode)
	}
	return json.NewDecoder(io.LimitReader(resp.Body, 4<<20)).Decode(out)
}

// check confirms that the engine names the hashed model as its own and that no
// model file has changed since it was hashed. It cannot see a file that was
// replaced after the engine loaded it and before the connector started.
func (e *engine) check(ctx context.Context) error {
	now, err := modelFiles(e.path)
	if err != nil || !maps.EqualFunc(e.files, now, func(a, b os.FileInfo) bool {
		return os.SameFile(a, b) && a.Size() == b.Size() && a.ModTime().Equal(b.ModTime())
	}) {
		return fmt.Errorf("%w: its files changed; restart the engine, then the connector", errModelNotLoaded)
	}
	var served limits
	switch e.runtimeSource {
	case poolmanifest.RuntimeSourceTensorFoldLoopback:
		served, err = e.checkTensorFold(ctx)
	case poolmanifest.RuntimeSourceVLLMLoopback:
		served, err = e.checkVLLM(ctx)
	default:
		served, err = e.checkLlamaServer(ctx)
	}
	if err != nil {
		return fmt.Errorf("%w: %v", errModelNotLoaded, err)
	}
	if served.slots < 1 || served.contextTokens < 1 {
		return fmt.Errorf("%w: it reports no slots or context", errModelNotLoaded)
	}
	e.mu.Lock()
	served.tps = e.limits.tps
	e.limits = served
	e.mu.Unlock()
	return nil
}

func (e *engine) checkLlamaServer(ctx context.Context) (limits, error) {
	var props struct {
		ModelPath  string `json:"model_path"`
		TotalSlots int    `json:"total_slots"`
		Defaults   struct {
			ContextTokens int `json:"n_ctx"`
		} `json:"default_generation_settings"`
	}
	if err := e.get(ctx, "/props", &props); err != nil {
		return limits{}, err
	}
	served, err := filepath.EvalSymlinks(props.ModelPath)
	if err != nil || !filepath.IsAbs(props.ModelPath) || served != e.path {
		return limits{}, fmt.Errorf("llama-server serves %q", props.ModelPath)
	}
	return limits{slots: props.TotalSlots, contextTokens: props.Defaults.ContextTokens}, nil
}

// modelCard is the one entry of an engine's GET /v1/models.
type modelCard struct {
	ID            string   `json:"id"`
	OwnedBy       string   `json:"owned_by"`
	Root          string   `json:"root"`           // vLLM
	MaxModelLen   int      `json:"max_model_len"`  // vLLM
	ContextLength int      `json:"context_length"` // TensorFold
	Capabilities  struct { // TensorFold
		PromptCache *bool `json:"prompt_cache"`
		CacheSalt   bool  `json:"cache_salt"`
	} `json:"capabilities"`
	Meta struct {
		Params float64 `json:"n_params"`
	} `json:"meta"`
}

func (e *engine) model(ctx context.Context) (modelCard, error) {
	var models struct {
		Data []modelCard `json:"data"`
	}
	if err := e.get(ctx, "/v1/models", &models); err != nil {
		return modelCard{}, err
	}
	if len(models.Data) != 1 {
		return modelCard{}, fmt.Errorf("the engine serves %d models, want one", len(models.Data))
	}
	return models.Data[0], nil
}

// checkTensorFold reads the name TensorFold gives a model when started without
// --name: its directory's last part.
func (e *engine) checkTensorFold(ctx context.Context) (limits, error) {
	card, err := e.model(ctx)
	if err != nil {
		return limits{}, err
	}
	if card.OwnedBy != "tensorfold" || card.ID != filepath.Base(e.path) {
		return limits{}, fmt.Errorf("TensorFold does not serve %q; start it on that path without --name or --alias", e.path)
	}
	cached := card.Capabilities.PromptCache
	if cached == nil || (*cached && !card.Capabilities.CacheSalt) {
		return limits{}, errors.New("this TensorFold cannot keep buyers' cached prompts apart; start it with --prompt-cache-gib 0")
	}
	var health struct {
		Slots int `json:"max_batch_size"`
	}
	if err := e.get(ctx, "/health", &health); err != nil {
		return limits{}, err
	}
	return limits{slots: health.Slots, contextTokens: card.ContextLength, salted: *cached}, nil
}

func (e *engine) checkVLLM(ctx context.Context) (limits, error) {
	card, err := e.model(ctx)
	if err != nil {
		return limits{}, err
	}
	served, err := filepath.EvalSymlinks(card.Root)
	if err != nil || !filepath.IsAbs(card.Root) || served != e.path {
		return limits{}, fmt.Errorf("vLLM serves %q", card.Root)
	}
	return limits{slots: e.slots, contextTokens: card.MaxModelLen, salted: true}, nil
}

// forwardedFields are the buyer request fields the engine receives.
var forwardedFields = []string{
	"messages", "max_tokens", "temperature", "top_p", "stop", "seed", "presence_penalty", "frequency_penalty",
	"response_format", "tools", "tool_choice", "parallel_tool_calls", "logit_bias",
}

func (e *engine) post(ctx context.Context, body map[string]any) (*http.Response, error) {
	raw, err := json.Marshal(body)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, e.origin+"/v1/chat/completions", bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := e.client.Do(req)
	if err != nil || resp.StatusCode == http.StatusOK {
		return resp, err
	}
	defer resp.Body.Close()
	msg, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if slices.ContainsFunc([]string{"exceed_context_size_error", "context_length_exceeded", "context length"}, func(s string) bool { return bytes.Contains(msg, []byte(s)) }) {
		return nil, errContextExceeded
	}
	return nil, fmt.Errorf("engine status %d", resp.StatusCode)
}

type toolCall struct {
	ID       string `json:"id"`
	Type     string `json:"type"`
	Function struct {
		Name      string `json:"name"`
		Arguments string `json:"arguments"`
	} `json:"function"`
}

// completion is everything one stream produced.
type completion struct {
	content          string
	reasoning        string
	finishReason     string
	tools            map[int]*toolCall
	promptTokens     int64
	completionTokens int64
	cachedTokens     int64 // part of promptTokens
	sawCached        bool
	marks            []mark
}

// mark is the engine's own count at the end of one chunk the buyer was sent.
type mark struct {
	contentBytes                   int
	promptTokens, completionTokens int64
}

// delivered returns the part of a cancelled stream that reached the buyer, or
// nil when the engine did not count exactly that part.
func (c *completion) delivered(canonicalBytes int64) *completion {
	length := func(i int) int64 {
		return billing.SettlementDeliveredOutputBytes(c.content[:c.marks[i].contentBytes])
	}
	i := sort.Search(len(c.marks), func(i int) bool { return length(i) >= canonicalBytes })
	if canonicalBytes < 1 || len(c.tools) > 0 || i == len(c.marks) || length(i) != canonicalBytes {
		return nil
	}
	if i+1 < len(c.marks) && length(i+1) == canonicalBytes {
		return nil // either chunk may have been the last
	}
	m := c.marks[i]
	return &completion{content: c.content[:m.contentBytes], promptTokens: m.promptTokens, completionTokens: m.completionTokens, cachedTokens: c.cachedTokens}
}

func (c *completion) toolCalls() []toolCall {
	calls := make([]toolCall, 0, len(c.tools))
	for _, i := range slices.Sorted(maps.Keys(c.tools)) {
		calls = append(calls, *c.tools[i])
	}
	return calls
}

func (c *completion) settlementToolCalls() []billing.SettlementToolCall {
	var out []billing.SettlementToolCall
	for _, call := range c.toolCalls() {
		out = append(out, billing.SettlementToolCall{ID: call.ID, Type: call.Type, Name: call.Function.Name, Arguments: call.Function.Arguments})
	}
	return out
}

// complete runs one request. onEvent, when set, receives every OpenAI chunk in
// order. An error means the stream did not finish; the completion then holds
// what came before it, or is nil. Only requests with one conversation key, so
// of one buyer account, share a cached prompt: another buyer could otherwise
// time what was asked before.
func (e *engine) complete(ctx context.Context, request map[string]any, conversation string, onEvent func(map[string]any) error) (*completion, error) {
	streamOptions := map[string]any{"include_usage": true}
	body := map[string]any{"stream": true, "stream_options": streamOptions}
	switch e.runtimeSource {
	case poolmanifest.RuntimeSourceLlamacppLoopback:
		// llama-server cannot keep conversations apart.
		body["cache_prompt"], body["timings_per_token"] = false, true
	case poolmanifest.RuntimeSourceVLLMLoopback:
		streamOptions["continuous_usage_stats"] = true
	}
	if e.capacity().salted {
		salt := rand.Text()
		if conversation != "" {
			salt = fmt.Sprintf("%x", sha256.Sum256([]byte(conversation)))
		}
		body["cache_salt"] = salt
	}
	for _, field := range forwardedFields {
		if v, ok := request[field]; ok && v != nil {
			body[field] = v
		}
	}
	out, err := e.stream(ctx, body, onEvent)
	if errors.Is(err, errContextExceeded) && body["max_tokens"] != nil && e.runtimeSource != poolmanifest.RuntimeSourceLlamacppLoopback {
		// TensorFold and vLLM refuse a reply limit that does not fit behind the
		// prompt. Without one they use their own, cut to the room that is left.
		delete(body, "max_tokens")
		out, err = e.stream(ctx, body, onEvent)
	}
	return out, err
}

func (e *engine) stream(ctx context.Context, body map[string]any, onEvent func(map[string]any) error) (*completion, error) {
	resp, err := e.post(ctx, body)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	out := &completion{tools: map[int]*toolCall{}}
	sawUsage := false
	// TensorFold can refuse a request after the role chunk, so chunks wait for
	// the first output.
	var held []map[string]any
	scanner := bufio.NewScanner(resp.Body)
	scanner.Buffer(nil, 4<<20)
	for scanner.Scan() {
		data, ok := strings.CutPrefix(scanner.Text(), "data:")
		if !ok {
			continue
		}
		data = strings.TrimSpace(data)
		if data == "[DONE]" {
			if !sawUsage || out.finishReason == "" {
				return nil, errors.New("the engine's stream ended without usage or a finish reason")
			}
			return out, nil
		}
		var chunk struct {
			Choices []struct {
				Delta struct {
					Content   string `json:"content"`
					Reasoning string `json:"reasoning_content"`
					// vLLM's name for the same text.
					VLLMReasoning string `json:"reasoning"`
					ToolCalls     []struct {
						Index int `json:"index"`
						toolCall
					} `json:"tool_calls"`
				} `json:"delta"`
				FinishReason string `json:"finish_reason"`
			} `json:"choices"`
			Usage *struct {
				PromptTokens     int64 `json:"prompt_tokens"`
				CompletionTokens int64 `json:"completion_tokens"`
				Details          *struct {
					CachedTokens int64 `json:"cached_tokens"`
				} `json:"prompt_tokens_details"`
			} `json:"usage"`
			Timings struct {
				TPS              float64 `json:"predicted_per_second"`
				PromptTokens     int64   `json:"prompt_n"`
				CompletionTokens int64   `json:"predicted_n"`
			} `json:"timings"`
			TensorFold struct {
				TPS float64 `json:"tokens_per_second"`
			} `json:"tensorfold"`
		}
		var event map[string]any
		// A cancelled read can end inside a line.
		if err := json.Unmarshal([]byte(data), &chunk); err != nil {
			return out, err
		}
		if err := json.Unmarshal([]byte(data), &event); err != nil {
			return out, err
		}
		if refusal, _ := event["error"].(map[string]any); refusal["code"] == "context_length_exceeded" && out.content == "" && out.reasoning == "" && len(out.tools) == 0 {
			return nil, errContextExceeded
		}
		if event == nil || event["error"] != nil {
			return nil, errors.New("the engine failed during the stream")
		}
		sentContent := len(out.content)
		for i, choice := range chunk.Choices {
			sent, _ := event["choices"].([]any)[i].(map[string]any)
			delta, _ := sent["delta"].(map[string]any)
			if choice.Delta.VLLMReasoning != "" {
				delta["reasoning_content"] = choice.Delta.VLLMReasoning
				choice.Delta.Reasoning = choice.Delta.VLLMReasoning
			}
			delete(delta, "reasoning")
			// The coordinator refuses or drops text once a tool call has
			// started, so it is neither sent nor signed.
			if len(out.tools) > 0 || len(choice.Delta.ToolCalls) > 0 {
				delete(delta, "content")
			} else {
				out.content += choice.Delta.Content
			}
			out.reasoning += choice.Delta.Reasoning
			if choice.FinishReason != "" {
				out.finishReason = choice.FinishReason
			}
			for _, delta := range choice.Delta.ToolCalls {
				call := out.tools[delta.Index]
				if call == nil {
					call = &toolCall{Type: "function"}
					out.tools[delta.Index] = call
				}
				if delta.ID != "" {
					call.ID = delta.ID
				}
				call.Function.Name += delta.Function.Name
				call.Function.Arguments += delta.Function.Arguments
			}
		}
		now := mark{contentBytes: len(out.content), promptTokens: chunk.Timings.PromptTokens, completionTokens: chunk.Timings.CompletionTokens}
		if chunk.Usage != nil {
			now.promptTokens, now.completionTokens = chunk.Usage.PromptTokens, chunk.Usage.CompletionTokens
			if details := chunk.Usage.Details; details != nil {
				out.cachedTokens, out.sawCached = details.CachedTokens, true
			}
			if body["cache_salt"] != nil && !out.sawCached {
				// A buyer pays less for cached prompt tokens, so they must be
				// counted, from the first count on: the buyer may leave.
				return nil, errors.New("the engine does not count cached prompt tokens; vLLM needs version 0.34 or newer and --enable-prompt-tokens-details")
			}
			// vLLM repeats the running count in every chunk; buyers get the last.
			if delete(event, "usage"); len(chunk.Choices) == 0 {
				sawUsage = true
				out.promptTokens, out.completionTokens = now.promptTokens, now.completionTokens
				event["usage"] = out.usage()
			}
		}
		if tps := max(chunk.Timings.TPS, chunk.TensorFold.TPS); tps > 0 {
			e.mu.Lock()
			e.limits.tps = tps
			e.mu.Unlock()
		}
		for _, field := range []string{"timings", "tensorfold", "exact_mode", "speculative"} {
			delete(event, field)
		}
		if onEvent == nil {
			continue
		}
		held = append(held, event)
		if out.content == "" && out.reasoning == "" && len(out.tools) == 0 && out.finishReason == "" {
			continue
		}
		for _, event := range held {
			if err := onEvent(event); err != nil {
				return out, err
			}
		}
		held = nil
		if len(out.content) > sentContent && now.promptTokens > 0 && now.completionTokens > 0 {
			out.marks = append(out.marks, now)
		}
	}
	if err := scanner.Err(); err != nil {
		return out, err
	}
	return out, io.ErrUnexpectedEOF
}

func (c *completion) usage() map[string]any {
	return map[string]any{
		"prompt_tokens":        c.promptTokens,
		"completion_tokens":    c.completionTokens,
		"total_tokens":         c.promptTokens + c.completionTokens,
		"cached_prompt_tokens": c.cachedTokens,
	}
}
