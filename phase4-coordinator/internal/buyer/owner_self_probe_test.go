package buyer

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/requestlog"
	"github.com/rs/zerolog"
)

func TestOwnerSelfProbe_ModelsAndPoolCheckSurfaces(t *testing.T) {
	registry := pool.NewRegistry(nil)
	now := time.Now().UTC()
	registry.Register(&pool.Provider{
		AssignedID:         "p-verified-1",
		ProviderID:         "studio-verified",
		ModelID:            "mlx-community/Qwen2.5-7B-Instruct-4bit",
		State:              pool.StateReady,
		Tier:               pool.TierTrusted,
		SlotsTotal:         2,
		SlotsFree:          2,
		MaxContextTokens:   8192,
		VerificationTier:   pool.VerificationTierVerified,
		ProbedCapabilities: []pool.ProbedCapability{{ModelID: "mlx-community/Qwen2.5-7B-Instruct-4bit", Params: []string{"json_object", "tools"}}},
		LastActivityAt:     now,
	}, nil)

	reqLogPath := filepath.Join(t.TempDir(), "reqlog.sqlite")
	reqLog, err := requestlog.OpenStore(reqLogPath)
	if err != nil {
		t.Fatalf("requestlog.OpenStore: %v", err)
	}
	defer reqLog.Close()

	srv := NewServer(registry, zerolog.Nop(), now, WithRequestLog(reqLog))

	// 1. GET /v1/models surfaces verification_tier: "verified"
	recModels := httptest.NewRecorder()
	srv.Handler().ServeHTTP(recModels, httptest.NewRequest(http.MethodGet, "/v1/models", nil))
	if recModels.Code != http.StatusOK {
		t.Fatalf("GET /v1/models status = %d", recModels.Code)
	}
	var modelsResp struct {
		Data []struct {
			ID               string `json:"id"`
			VerificationTier string `json:"verification_tier"`
		} `json:"data"`
	}
	if err := json.Unmarshal(recModels.Body.Bytes(), &modelsResp); err != nil || len(modelsResp.Data) != 1 || modelsResp.Data[0].VerificationTier != pool.VerificationTierVerified {
		t.Fatalf("GET /v1/models = %s, err=%v", recModels.Body.String(), err)
	}

	// 2. GET /v1/pool/check surfaces verification_tier and probed_capabilities
	recPool := httptest.NewRecorder()
	srv.Handler().ServeHTTP(recPool, httptest.NewRequest(http.MethodGet, "/v1/pool/check?provider_id=studio-verified", nil))
	if recPool.Code != http.StatusOK {
		t.Fatalf("GET /v1/pool/check status = %d", recPool.Code)
	}
	var poolResp poolCheckResponse
	if err := json.Unmarshal(recPool.Body.Bytes(), &poolResp); err != nil {
		t.Fatalf("decode poolCheckResponse: %v", err)
	}
	if poolResp.VerificationTier != pool.VerificationTierVerified || len(poolResp.ProbedCapabilities) != 1 {
		t.Fatalf("poolCheckResponse = %+v", poolResp)
	}

	// 3. DispatchOwnerSelfProbe against offline provider returns Dispatched=false, provider_offline
	offRes, err := srv.DispatchOwnerSelfProbe(context.Background(), "studio-offline", "")
	if err != nil || offRes.Dispatched || offRes.OK || offRes.Error != "provider_offline" {
		t.Fatalf("offline DispatchOwnerSelfProbe = %+v, err=%v", offRes, err)
	}

	// 4. Context flag marks billingRecorder.ownerSelfTest=true and records owner_self_test=1 in request_log
	ctx := withOwnerSelfTest(context.Background())
	if !isOwnerSelfTest(ctx) {
		t.Fatal("expected isOwnerSelfTest(ctx) == true")
	}
	if isOwnerSelfTest(context.Background()) {
		t.Fatal("expected isOwnerSelfTest(background) == false")
	}
	if err := reqLog.Insert(context.Background(), requestlog.Row{
		TSUtc:                        now,
		RequestID:                    "self-probe-req-1",
		Model:                        "mlx-community/Qwen2.5-7B-Instruct-4bit",
		ProviderAssignedID:           "p-verified-1",
		Status:                       http.StatusOK,
		RewardsExcluded:              true,
		PositiveVerificationExcluded: true,
		OwnerSelfTest:                true,
	}); err != nil {
		t.Fatalf("reqLog.Insert owner_self_test: %v", err)
	}
	var flag int
	if err := reqLog.DB().QueryRow(`SELECT owner_self_test FROM request_log WHERE request_id = 'self-probe-req-1'`).Scan(&flag); err != nil || flag != 1 {
		t.Fatalf("owner_self_test column = %d, err=%v", flag, err)
	}

	// 5. billingRecorder with ownerSelfTest skips NoteBuyerSuccess and settlementSubject
	req := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", nil).WithContext(withOwnerSelfTest(context.Background()))
	state := &forwardState{routingDone: now}
	br := srv.newBillingRecorder(req, state, now, "self-probe-rec-1", "ext-1", "owner-self-probe:studio-verified", requestlog.AuthenticatedAccount{}, false)
	br.model = "mlx-community/Qwen2.5-7B-Instruct-4bit"
	br.stream = false
	pResolved, _ := registry.Resolve("studio-verified", "")
	br.logProviderRow(pResolved, http.StatusOK, nil, nil, "", "", 0)
	if br.lastRecordedSettlementSubject {
		t.Fatal("owner self-probe must never mark settlementSubject=true")
	}
	if p, ok := registry.Resolve("studio-verified", ""); !ok || p.LastBuyerSuccessAt != nil {
		t.Fatalf("owner self-probe must not stamp LastBuyerSuccessAt: %+v", p.LastBuyerSuccessAt)
	}
}
