package main

import (
	"context"
	"crypto/ed25519"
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
	rt, err := newLlamaServer(ctx, srv.URL, path)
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
				PoolID: "p", ManifestCoreDigest: "c", RuntimeSource: runtimeSource, RequestID: "r1", AttemptN: 1, ProviderID: "prov", RouteSnapshotDigest: "d1",
			},
		}
		change(m)
		if got, want := authorized(m, "r1", o, "h1"), name == ""; got != want {
			t.Errorf("%q: authorized = %t", name, got)
		}
	}
}
