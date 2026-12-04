package integration

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// TestMalibuConnectorPaidRequest runs the real connector binary in front of a
// stub engine: each API-key request through the gateway ends in a verified
// receipt, a provider credit and a quota debit.
func TestMalibuConnectorPaidRequest(t *testing.T) {
	requireBins(t)
	t.Run("llama-server", func(t *testing.T) { connectorPaidRequests(t, false) })
	t.Run("TensorFold", func(t *testing.T) { connectorPaidRequests(t, true) })
}

func connectorPaidRequests(t *testing.T, tensorFold bool) {
	modelPath, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	modelFile := filepath.Join(modelPath, "model")
	model := []byte("connector test")
	if err := os.WriteFile(modelFile, model, 0o600); err != nil {
		t.Fatal(err)
	}
	modelHash := sha256HexString(string(model))
	if tensorFold {
		// The SPEC-023 §3.2 snapshot manifest of a directory with this one file.
		modelHash = sha256HexString(fmt.Sprintf("model\n%d\n%s\n", len(model), modelHash))
	} else {
		modelPath = modelFile
	}

	engine := httptest.NewServer(stubEngine(t, modelPath))
	defer engine.Close()

	keysDir := filepath.Join(t.TempDir(), "pool-keys")
	poolID := cliOutputField(t, runTrustPoolCLI(t, nil, "keygen", "--out-dir", keysDir,
		"--manifest-authority-key-id", "journey-manifest-authority-1",
		"--policy-signer-key-id", "journey-policy-signer-1"), "pool_id")
	providerID := "prov-connector-" + randHex(t, 4)
	poolModelID := "pool/" + poolID + "/connector-model"
	opts := poolModelJourneyOpts(t, keysDir, poolID, providerID, "acct_connector", poolModelID, modelHash, poolModelJourneyMember{tensorFold: tensorFold})
	opts.externalWebSocketProvider = true
	s := newScenario(t, opts)
	connector := startConnector(t, s, providerID, modelPath, engine.URL)

	pool := map[string]string{"X-MacProvider-Pool-Select": poolID}
	db, err := sql.Open("sqlite", s.coordinatorDB+"?mode=ro")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	const tools = `"tools":[{"type":"function","function":{"name":"lookup","parameters":{"type":"object","properties":{}}}}],`
	for i, tc := range []struct {
		name, fields, want string
		before             func()
	}{
		{name: "non-streaming", want: "from the engine"},
		// The gateway's limit must hold against a negative buyer limit.
		{name: "streaming", fields: `"stream":true,"max_completion_tokens":-1,`, want: "from the engine"},
		{name: "tool call, then text", fields: `"stream":true,"max_completion_tokens":16.0,` + tools, want: `"lookup"`},
		{name: "stopped mid-request", fields: `"stream":true,"seed":7,`, want: "from the engine", before: func() {
			time.AfterFunc(time.Second, func() { _ = connector.Process.Signal(os.Interrupt) })
		}},
	} {
		if tc.before != nil {
			tc.before()
		}
		requestID := fmt.Sprintf("55555555-5555-4555-8555-55555555555%d", i)
		pool["X-Request-ID"] = requestID
		status, _, body := s.chatRequest(pool, fmt.Sprintf(`{"model":%q,%s"messages":[{"role":"user","content":"hello"}]}`, poolModelID, tc.fields))
		if status != http.StatusOK || !strings.Contains(string(body), tc.want) {
			t.Fatalf("%s: status=%d body=%s", tc.name, status, body)
		}
		usage, reservation := waitForSpec022GatewaySettlement(t, s, requestID)
		if usage.Outcome != "spec022_verified" || reservation.SettledTokens != 13 || reservation.SettlementHold != 0 {
			t.Fatalf("%s: usage=%+v reservation=%+v, want a verified 13-token debit", tc.name, usage, reservation)
		}
		waitForPoolModelSettlement(t, db, providerID)
	}
	var credits int
	if err := db.QueryRow(`SELECT COUNT(*) FROM ledger_request_credits WHERE provider_id = ? AND provider_credits > 0 AND quarantined = 0`, providerID).Scan(&credits); err != nil || credits != 4 {
		t.Fatalf("credited requests = %d (err=%v), want 4", credits, err)
	}
}

func startConnector(t *testing.T, s *scenario, providerID, modelPath, engineURL string) *exec.Cmd {
	t.Helper()
	logPath := filepath.Join(t.TempDir(), "connector.log")
	logFile, err := os.Create(logPath)
	if err != nil {
		t.Fatal(err)
	}
	defer logFile.Close()
	readLog := func() string {
		raw, _ := os.ReadFile(logPath)
		return string(raw)
	}
	cmd := exec.Command(connectorBin,
		"-coordinator", s.coordProvURL, "-provider-id", providerID, "-model", "connector-local-model",
		"-token-file", writeFile(t, "token", s.providerToken+"\n"), "-state-dir", filepath.Join(t.TempDir(), "state"),
		"-model-path", modelPath, "-engine", engineURL,
		"-release-id", "owner/repo:v1.9.0@"+strings.Repeat("a", 40))
	cmd.Stdout, cmd.Stderr = logFile, logFile
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
		if t.Failed() {
			t.Logf("connector log:\n%s", readLog())
		}
	})
	for deadline := time.Now().Add(20 * time.Second); !strings.Contains(readLog(), "model offered as pool/"); time.Sleep(100 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("connector did not bind its model to the pool")
		}
	}
	return cmd
}

// stubEngine answers the llama-server and TensorFold routes the connector uses.
func stubEngine(t *testing.T, modelPath string) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /props", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"model_path": modelPath, "total_slots": 2, "default_generation_settings": map[string]any{"n_ctx": 8192},
		})
	})
	mux.HandleFunc("GET /v1/models", func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprintf(w, `{"data":[{"id":%q,"meta":{"n_params":7000000000},"owned_by":"tensorfold","context_length":8192,"capabilities":{"prompt_cache":false}}]}`, filepath.Base(modelPath))
	})
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, `{"max_batch_size":2}`)
	})
	mux.HandleFunc("POST /v1/chat/completions", func(w http.ResponseWriter, r *http.Request) {
		var req map[string]any
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req["cache_prompt"] != false || req["stream"] != true {
			t.Errorf("engine request = %v (err=%v)", req, err)
		}
		if limit, ok := req["max_tokens"].(float64); ok && limit < 1 {
			t.Errorf("the engine got max_tokens=%v, which it reads as unlimited", limit)
		}
		w.Header().Set("Content-Type", "text/event-stream")
		const head = `data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1780000000,"model":"model.gguf",`
		const tail = head + `"choices":[],"usage":{"prompt_tokens":8,"completion_tokens":5,"total_tokens":13},"timings":{"predicted_per_second":42.5}}` + "\n\ndata: [DONE]\n\n"
		_, _ = io.WriteString(w, head+`"choices":[{"index":0,"delta":{"role":"assistant","content":null},"finish_reason":null}]}`+"\n\n")
		if req["tools"] != nil {
			if req["max_tokens"] != 16.0 {
				t.Errorf("the engine got max_tokens=%v, want the buyer's 16", req["max_tokens"])
			}
			_, _ = io.WriteString(w, head+`"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"lookup","arguments":"{}"}}]},"finish_reason":null}]}`+"\n\n"+
				head+`"choices":[{"index":0,"delta":{"content":"I will check that."},"finish_reason":null}]}`+"\n\n"+
				head+`"choices":[{"index":0,"finish_reason":"tool_calls"}]}`+"\n\n"+tail)
			return
		}
		if req["seed"] != nil {
			w.(http.Flusher).Flush()
			time.Sleep(3 * time.Second)
		}
		_, _ = io.WriteString(w, head+`"choices":[{"index":0,"delta":{"content":"Grüße "},"finish_reason":null}]}`+"\n\n"+
			head+`"choices":[{"index":0,"delta":{"content":"from the engine\r\n"},"finish_reason":null}]}`+"\n\n"+
			head+`"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}`+"\n\n"+tail)
	})
	return mux
}
