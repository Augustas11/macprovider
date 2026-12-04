package main

import (
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/ws"
)

func TestLlamaServerMustServeThePinnedFile(t *testing.T) {
	path, err := resolvePath(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	path = filepath.Join(path, "model.gguf")
	if err := os.WriteFile(path, []byte("one"), 0o600); err != nil {
		t.Fatal(err)
	}
	served := path
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/chat/completions" {
			_, _ = io.WriteString(w, `data: {"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":1}}`+"\n\ndata: [DONE]\n\n")
			return
		}
		fmt.Fprintf(w, `{"model_path":%q,"total_slots":1,"default_generation_settings":{"n_ctx":4096}}`, served)
	}))
	defer srv.Close()
	ctx := context.Background()
	rt, err := newEngine(ctx, srv.URL, path)
	if err != nil {
		t.Fatal(err)
	}
	served = path + ".other"
	if err := rt.check(ctx); !errors.Is(err, errModelNotLoaded) {
		t.Fatalf("another model path: %v", err)
	}
	served = path
	if err := rt.check(ctx); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("changed"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := rt.check(ctx); !errors.Is(err, errModelNotLoaded) {
		t.Fatalf("changed file: %v", err)
	}
}

func TestTensorFoldMustServeThePinnedDirectory(t *testing.T) {
	dir, err := resolvePath(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	dir = filepath.Join(dir, "tiny")
	if err := os.MkdirAll(filepath.Join(dir, "sub"), 0o700); err != nil {
		t.Fatal(err)
	}
	for name, content := range map[string]string{"model.safetensors": "weights", "sub/a.json": "{}"} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	name, cache, sawUnlimited := "tiny", false, false
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = io.WriteString(w, `{"max_batch_size":4}`)
		case "/v1/models":
			fmt.Fprintf(w, `{"data":[{"id":%q,"owned_by":"tensorfold","context_length":8192,"capabilities":{"prompt_cache":%t}}]}`, name, cache)
		default:
			var req map[string]any
			_ = json.NewDecoder(r.Body).Decode(&req)
			if req["max_tokens"] == 9000.0 {
				_, _ = io.WriteString(w, `data: {"choices":[{"delta":{"role":"assistant"},"finish_reason":null}]}`+"\n\n"+
					`data: {"error":{"code":"context_length_exceeded"}}`+"\n\ndata: [DONE]\n\n")
				return
			}
			sawUnlimited = req["max_tokens"] == nil
			_, _ = io.WriteString(w, `data: {"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}],"tensorfold":{"tokens_per_second":500}}`+"\n\n"+
				`data: {"choices":[],"usage":{"prompt_tokens":1,"completion_tokens":1}}`+"\n\ndata: [DONE]\n\n")
		}
	}))
	defer srv.Close()
	ctx := context.Background()
	rt, err := newEngine(ctx, srv.URL, dir)
	if err != nil {
		t.Fatal(err)
	}
	// printf 'model.safetensors\n7\n<sha256>\nsub/a.json\n2\n<sha256>\n' | sha256sum
	if want := "21d7035248e26594c28abc623b495a8cb8d54090d454f8b49bd47da0083ca12d"; rt.hash != want || rt.runtimeSource != "tensorfold_loopback" {
		t.Fatalf("hash %s (%s), want %s", rt.hash, rt.runtimeSource, want)
	}
	if got := rt.capacity(); got != (limits{contextTokens: 8192, slots: 4, tps: 500}) {
		t.Fatalf("capacity = %+v", got)
	}
	events := 0
	if _, err := rt.complete(ctx, map[string]any{"max_tokens": 9000}, func(map[string]any) error { events++; return nil }); err != nil || !sawUnlimited || events != 2 {
		t.Fatalf("a reply limit past the context: %v, %d chunks, want the 2 of the second try", err, events)
	}
	for what, change := range map[string]func(){
		"another model":   func() { name = "other" },
		"prompt cache on": func() { cache = true },
		"a new file":      func() { _ = os.WriteFile(filepath.Join(dir, "sub", "b.json"), nil, 0o600) },
	} {
		name, cache = "tiny", false
		if what != "a new file" {
			if err := rt.check(ctx); err != nil {
				t.Fatal(err)
			}
		}
		change()
		if err := rt.check(ctx); !errors.Is(err, errModelNotLoaded) {
			t.Errorf("%s: %v", what, err)
		}
		_ = os.Remove(filepath.Join(dir, "sub", "b.json"))
	}
}

func TestReceiptNeedsThisRequestsAuthorization(t *testing.T) {
	_, key, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	keyID, err := billing.ReceiptKeyID(key.Public().(ed25519.PublicKey))
	if err != nil {
		t.Fatal(err)
	}
	o := options{providerID: "prov", model: "local", receiptKey: key}
	rt := &engine{runtimeSource: "llamacpp_loopback", hash: "h1"}
	for name, change := range map[string]func(*ws.SettlementReceiptMetadata){
		"":                   func(*ws.SettlementReceiptMetadata) {},
		"no authorization":   func(m *ws.SettlementReceiptMetadata) { m.PoolRuntimeAuthorization = nil },
		"another request":    func(m *ws.SettlementReceiptMetadata) { m.RequestID, m.PoolRuntimeAuthorization.RequestID = "r2", "r2" },
		"another attempt":    func(m *ws.SettlementReceiptMetadata) { m.PoolRuntimeAuthorization.AttemptN = 2 },
		"another provider":   func(m *ws.SettlementReceiptMetadata) { m.ProviderID, m.PoolRuntimeAuthorization.ProviderID = "x", "x" },
		"another runtime":    func(m *ws.SettlementReceiptMetadata) { m.PoolRuntimeAuthorization.RuntimeSource = "ollama_loopback" },
		"another route":      func(m *ws.SettlementReceiptMetadata) { m.PoolRuntimeAuthorization.RouteSnapshotDigest = "d2" },
		"another model":      func(m *ws.SettlementReceiptMetadata) { m.ExecutionModelID = "other" },
		"another model hash": func(m *ws.SettlementReceiptMetadata) { m.ExpectedCatalogModelHash = "h2" },
		"another key":        func(m *ws.SettlementReceiptMetadata) { m.ProviderReceiptKeyID = "k2" },
		"label outside pool": func(m *ws.SettlementReceiptMetadata) { m.ModelID = "local" },
	} {
		m := &ws.SettlementReceiptMetadata{
			RequestID: "r1", AttemptN: 1, ProviderID: "prov", ProviderReceiptKeyID: keyID, RouteSnapshotDigest: "d1",
			ModelID: "pool/p/m", ExecutionModelID: "local", ExpectedCatalogModelHash: "h1",
			PoolRuntimeAuthorization: &ws.PoolRuntimeAuthorization{
				PoolID: "p", ManifestCoreDigest: "c", RuntimeSource: rt.runtimeSource, RequestID: "r1", AttemptN: 1, ProviderID: "prov", RouteSnapshotDigest: "d1",
			},
		}
		change(m)
		if got, want := authorized(m, "r1", o, rt), name == ""; got != want {
			t.Errorf("%q: authorized = %t", name, got)
		}
	}
}
