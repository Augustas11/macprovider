package main

import (
	"bufio"
	"bytes"
	"context"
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
	path          string // llama-server's GGUF file or TensorFold's model directory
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
}

// newEngine hashes the model and confirms the engine serves it. A GGUF file is
// llama-server's, a directory of safetensors is TensorFold's.
func newEngine(ctx context.Context, origin, model string) (*engine, error) {
	u, err := url.Parse(origin)
	if err != nil || u.Scheme != "http" || !isLoopback(u) {
		return nil, errors.New("-engine must be a loopback http origin")
	}
	path, err := resolvePath(model)
	if err != nil {
		return nil, err
	}
	e := &engine{origin: strings.TrimRight(origin, "/"), path: path, client: &http.Client{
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
	if err := e.check(ctx); err != nil {
		return nil, err
	}
	var models struct {
		Data []struct {
			Meta struct {
				Params float64 `json:"n_params"`
			} `json:"meta"`
		} `json:"data"`
	}
	if err := e.get(ctx, "/v1/models", &models); err == nil && len(models.Data) > 0 {
		e.paramsB = models.Data[0].Meta.Params / 1e9
	}
	// One short completion proves the model answers and measures its speed.
	probe := map[string]any{"messages": []any{map[string]any{"role": "user", "content": "Count to twenty."}}, "max_tokens": 32}
	if _, err := e.complete(ctx, probe, nil); err != nil {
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
	served := e.checkLlamaServer
	if e.runtimeSource == poolmanifest.RuntimeSourceTensorFoldLoopback {
		served = e.checkTensorFold
	}
	slots, contextTokens, err := served(ctx)
	if err != nil {
		return fmt.Errorf("%w: %v", errModelNotLoaded, err)
	}
	if slots < 1 || contextTokens < 1 {
		return fmt.Errorf("%w: it reports no slots or context", errModelNotLoaded)
	}
	e.mu.Lock()
	e.limits.slots, e.limits.contextTokens = slots, contextTokens
	e.mu.Unlock()
	return nil
}

func (e *engine) checkLlamaServer(ctx context.Context) (slots, contextTokens int, err error) {
	var props struct {
		ModelPath  string `json:"model_path"`
		TotalSlots int    `json:"total_slots"`
		Defaults   struct {
			ContextTokens int `json:"n_ctx"`
		} `json:"default_generation_settings"`
	}
	if err := e.get(ctx, "/props", &props); err != nil {
		return 0, 0, err
	}
	served, err := filepath.EvalSymlinks(props.ModelPath)
	if err != nil || !filepath.IsAbs(props.ModelPath) || served != e.path {
		return 0, 0, fmt.Errorf("llama-server serves %q", props.ModelPath)
	}
	return props.TotalSlots, props.Defaults.ContextTokens, nil
}

// checkTensorFold reads the name TensorFold gives a model when started without
// --name: its directory's last part.
func (e *engine) checkTensorFold(ctx context.Context) (slots, contextTokens int, err error) {
	var models struct {
		Data []struct {
			ID            string `json:"id"`
			OwnedBy       string `json:"owned_by"`
			ContextTokens int    `json:"context_length"`
			Capabilities  struct {
				PromptCache *bool `json:"prompt_cache"`
			} `json:"capabilities"`
		} `json:"data"`
	}
	if err := e.get(ctx, "/v1/models", &models); err != nil {
		return 0, 0, err
	}
	if len(models.Data) != 1 || models.Data[0].OwnedBy != "tensorfold" || models.Data[0].ID != filepath.Base(e.path) {
		return 0, 0, fmt.Errorf("TensorFold does not serve %q; start it on that path without --name or --alias", e.path)
	}
	// The connector does not report cached prompt tokens yet.
	if cache := models.Data[0].Capabilities.PromptCache; cache == nil || *cache {
		return 0, 0, errors.New("start TensorFold with --prompt-cache-gib 0")
	}
	var health struct {
		Slots int `json:"max_batch_size"`
	}
	if err := e.get(ctx, "/health", &health); err != nil {
		return 0, 0, err
	}
	return health.Slots, models.Data[0].ContextTokens, nil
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
	if bytes.Contains(msg, []byte("exceed_context_size_error")) || bytes.Contains(msg, []byte("context_length_exceeded")) {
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

// completion is everything one finished stream produced.
type completion struct {
	content          string
	reasoning        string
	finishReason     string
	tools            map[int]*toolCall
	promptTokens     int64
	completionTokens int64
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
// order. An error means the stream did not finish, so it has no usage to bill.
func (e *engine) complete(ctx context.Context, request map[string]any, onEvent func(map[string]any) error) (*completion, error) {
	body := map[string]any{
		"stream":         true,
		"stream_options": map[string]any{"include_usage": true},
		// The connector does not report cached prompt tokens yet, so a prompt
		// billed in full is also computed in full.
		"cache_prompt": false,
	}
	for _, field := range forwardedFields {
		if v, ok := request[field]; ok && v != nil {
			body[field] = v
		}
	}
	out, err := e.stream(ctx, body, onEvent)
	if errors.Is(err, errContextExceeded) && body["max_tokens"] != nil && e.runtimeSource == poolmanifest.RuntimeSourceTensorFoldLoopback {
		// TensorFold refuses a reply limit that does not fit behind the prompt.
		// Without one it uses its --max-tokens, cut to the room that is left.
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
					ToolCalls []struct {
						Index int `json:"index"`
						toolCall
					} `json:"tool_calls"`
				} `json:"delta"`
				FinishReason string `json:"finish_reason"`
			} `json:"choices"`
			Usage *struct {
				PromptTokens     int64 `json:"prompt_tokens"`
				CompletionTokens int64 `json:"completion_tokens"`
			} `json:"usage"`
			Timings struct {
				TPS float64 `json:"predicted_per_second"`
			} `json:"timings"`
			TensorFold struct {
				TPS float64 `json:"tokens_per_second"`
			} `json:"tensorfold"`
		}
		var event map[string]any
		if err := json.Unmarshal([]byte(data), &chunk); err != nil {
			return nil, err
		}
		if err := json.Unmarshal([]byte(data), &event); err != nil {
			return nil, err
		}
		if refusal, _ := event["error"].(map[string]any); refusal["code"] == "context_length_exceeded" && out.content == "" && out.reasoning == "" && len(out.tools) == 0 {
			return nil, errContextExceeded
		}
		if event == nil || event["error"] != nil {
			return nil, errors.New("the engine failed during the stream")
		}
		for i, choice := range chunk.Choices {
			// The coordinator refuses or drops text once a tool call has
			// started, so it is neither sent nor signed.
			if len(out.tools) > 0 || len(choice.Delta.ToolCalls) > 0 {
				sent, _ := event["choices"].([]any)[i].(map[string]any)
				delta, _ := sent["delta"].(map[string]any)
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
		if chunk.Usage != nil {
			sawUsage = true
			out.promptTokens, out.completionTokens = chunk.Usage.PromptTokens, chunk.Usage.CompletionTokens
			event["usage"] = out.usage()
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
				return nil, err
			}
		}
		held = nil
	}
	if err := scanner.Err(); err != nil {
		return nil, err
	}
	return nil, io.ErrUnexpectedEOF
}

func (c *completion) usage() map[string]any {
	return map[string]any{
		"prompt_tokens":        c.promptTokens,
		"completion_tokens":    c.completionTokens,
		"total_tokens":         c.promptTokens + c.completionTokens,
		"cached_prompt_tokens": 0,
	}
}
