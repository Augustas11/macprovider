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
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
)

var (
	errModelNotLoaded  = errors.New("llama-server does not serve the pinned GGUF")
	errContextExceeded = errors.New("request exceeds the model context")
)

// llamaServer is one loopback llama-server pinned to one hashed GGUF file.
type llamaServer struct {
	origin  string
	path    string
	hash    string // macprovider.gguf-file.v1: SHA-256 of the file
	stat    os.FileInfo
	paramsB float64
	client  *http.Client

	mu     sync.Mutex
	limits limits
}

// limits is what llama-server last reported about itself.
type limits struct {
	contextTokens int
	slots         int
	tps           float64
}

func newLlamaServer(ctx context.Context, origin, gguf string) (*llamaServer, error) {
	u, err := url.Parse(origin)
	if err != nil || u.Scheme != "http" || !isLoopback(u) {
		return nil, errors.New("-llama-server must be a loopback http origin")
	}
	path, err := resolvePath(gguf)
	if err != nil {
		return nil, err
	}
	l := &llamaServer{origin: strings.TrimRight(origin, "/"), path: path, client: &http.Client{
		// A redirect could leave the machine.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Transport:     &http.Transport{Proxy: nil},
	}}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if l.stat, err = f.Stat(); err != nil {
		return nil, err
	}
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return nil, err
	}
	l.hash = hex.EncodeToString(h.Sum(nil))
	if err := l.check(ctx); err != nil {
		return nil, err
	}
	var models struct {
		Data []struct {
			Meta struct {
				Params float64 `json:"n_params"`
			} `json:"meta"`
		} `json:"data"`
	}
	if err := l.get(ctx, "/v1/models", &models); err == nil && len(models.Data) > 0 {
		l.paramsB = models.Data[0].Meta.Params / 1e9
	}
	// One short completion proves the model answers and measures its speed.
	probe := map[string]any{"messages": []any{map[string]any{"role": "user", "content": "Count to twenty."}}, "max_tokens": 32}
	if _, err := l.complete(ctx, probe, nil); err != nil {
		return nil, fmt.Errorf("startup completion: %w", err)
	}
	return l, nil
}

func resolvePath(path string) (string, error) {
	abs, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	return filepath.EvalSymlinks(abs)
}

func (l *llamaServer) capacity() limits {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.limits
}

func (l *llamaServer) get(ctx context.Context, path string, out any) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, l.origin+path, nil)
	if err != nil {
		return err
	}
	resp, err := l.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("%s: status %d", path, resp.StatusCode)
	}
	return json.NewDecoder(io.LimitReader(resp.Body, 4<<20)).Decode(out)
}

// check confirms that llama-server names the hashed file as its model and that
// the file has not changed since it was hashed. It cannot see a file that was
// replaced after llama-server loaded it and before the connector started.
func (l *llamaServer) check(ctx context.Context) error {
	now, err := os.Stat(l.path)
	if err != nil || !os.SameFile(l.stat, now) || now.Size() != l.stat.Size() || !now.ModTime().Equal(l.stat.ModTime()) {
		return fmt.Errorf("%w: the file changed; restart llama-server, then the connector", errModelNotLoaded)
	}
	var props struct {
		ModelPath  string `json:"model_path"`
		TotalSlots int    `json:"total_slots"`
		Defaults   struct {
			ContextTokens int `json:"n_ctx"`
		} `json:"default_generation_settings"`
	}
	if err := l.get(ctx, "/props", &props); err != nil {
		return fmt.Errorf("%w: %v", errModelNotLoaded, err)
	}
	served, err := filepath.EvalSymlinks(props.ModelPath)
	if err != nil || !filepath.IsAbs(props.ModelPath) || served != l.path {
		return errModelNotLoaded
	}
	if props.TotalSlots < 1 || props.Defaults.ContextTokens < 1 {
		return fmt.Errorf("%w: /props reports no slots or context", errModelNotLoaded)
	}
	l.mu.Lock()
	l.limits.slots, l.limits.contextTokens = props.TotalSlots, props.Defaults.ContextTokens
	l.mu.Unlock()
	return nil
}

// forwardedFields are the buyer request fields llama-server receives.
var forwardedFields = []string{
	"messages", "max_tokens", "temperature", "top_p", "stop", "seed", "presence_penalty", "frequency_penalty",
	"response_format", "tools", "tool_choice", "parallel_tool_calls", "logit_bias",
}

type toolCall struct {
	ID       string `json:"id"`
	Type     string `json:"type"`
	Function struct {
		Name      string `json:"name"`
		Arguments string `json:"arguments"`
	} `json:"function"`
}

// completion is everything one finished llama-server stream produced.
type completion struct {
	content          string
	reasoning        string
	finishReason     string
	tools            map[int]*toolCall
	promptTokens     int64
	completionTokens int64
}

func (c *completion) toolCalls() []toolCall {
	indexes := make([]int, 0, len(c.tools))
	for i := range c.tools {
		indexes = append(indexes, i)
	}
	sort.Ints(indexes)
	calls := make([]toolCall, 0, len(indexes))
	for _, i := range indexes {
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
func (l *llamaServer) complete(ctx context.Context, request map[string]any, onEvent func(map[string]any) error) (*completion, error) {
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
	raw, err := json.Marshal(body)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, l.origin+"/v1/chat/completions", bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := l.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
		if bytes.Contains(msg, []byte("exceed_context_size_error")) || bytes.Contains(msg, []byte("context_length_exceeded")) {
			return nil, errContextExceeded
		}
		return nil, fmt.Errorf("llama-server status %d", resp.StatusCode)
	}

	out := &completion{tools: map[int]*toolCall{}}
	sawUsage := false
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
				return nil, errors.New("llama-server stream ended without usage or a finish reason")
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
		}
		var event map[string]any
		if err := json.Unmarshal([]byte(data), &chunk); err != nil {
			return nil, err
		}
		if err := json.Unmarshal([]byte(data), &event); err != nil {
			return nil, err
		}
		if event == nil || event["error"] != nil {
			return nil, errors.New("llama-server failed during the stream")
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
		if chunk.Timings.TPS > 0 {
			l.mu.Lock()
			l.limits.tps = chunk.Timings.TPS
			l.mu.Unlock()
		}
		delete(event, "timings")
		if onEvent != nil {
			if err := onEvent(event); err != nil {
				return nil, err
			}
		}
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
