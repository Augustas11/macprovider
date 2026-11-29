package sqlite

import (
	"context"
	"testing"
	"time"

	"github.com/augstar/macprovider-gateway/internal/storage"
)

// #2536: the per-buyer /v1/usage read keeps to the window, counts only real
// failures, orders models by tokens and lists the newest rows since the
// recent cutoff, for the one buyer hash asked.
func TestBuyerDemandUsageWindowFailuresOrderAndRecentCutoff(t *testing.T) {
	ctx := context.Background()
	store := newTestStore(t)
	base := fixedTime()
	events := []storage.DemandEvent{
		{RequestID: "old", BuyerHash: "buyer_a", TrafficClass: "paid", RequestedModel: "llama", TerminalResult: "success", PromptTokens: 1000, CompletionTokens: 1000, CreatedAt: base.Add(-20 * 24 * time.Hour)},
		{RequestID: "week", BuyerHash: "buyer_a", TrafficClass: "paid", RequestedModel: "llama", TerminalResult: "success", PromptTokens: 50, CompletionTokens: 50, CreatedAt: base.Add(-3 * 24 * time.Hour)},
		{RequestID: "ok", BuyerHash: "buyer_a", TrafficClass: "paid", RequestedModel: "qwen", TerminalResult: "success", PromptTokens: 10, CachedPromptTokens: 4, CompletionTokens: 5, CreatedAt: base},
		{RequestID: "timeout", BuyerHash: "buyer_a", TrafficClass: "paid", RequestedModel: "qwen", TerminalResult: "timeout", CreatedAt: base.Add(time.Minute)},
		{RequestID: "cancel", BuyerHash: "buyer_a", TrafficClass: "paid", RequestedModel: "qwen", TerminalResult: "cancellation", FailureReason: "buyer_cancelled", CreatedAt: base.Add(2 * time.Minute)},
		{RequestID: "busy", BuyerHash: "buyer_a", TrafficClass: "paid", RequestedModel: "qwen", TerminalResult: "failure", FailureReason: "all_providers_busy", CreatedAt: base.Add(3 * time.Minute)},
		{RequestID: "other", BuyerHash: "buyer_b", TrafficClass: "paid", RequestedModel: "qwen", TerminalResult: "success", PromptTokens: 9999, CreatedAt: base},
	}
	for _, event := range events {
		if err := store.InsertDemandEvent(ctx, event); err != nil {
			t.Fatalf("InsertDemandEvent(%s): %v", event.RequestID, err)
		}
	}

	models, recent, err := store.BuyerDemandUsage(ctx, "buyer_a", base.Add(-time.Hour), base.Add(-14*24*time.Hour), 3)
	if err != nil {
		t.Fatal(err)
	}
	if len(models) != 1 || models[0].Model != "qwen" || models[0].Requests != 4 || models[0].FailedRequests != 2 ||
		models[0].PromptTokens != 10 || models[0].CachedPromptTokens != 4 || models[0].CompletionTokens != 5 {
		t.Fatalf("today models = %+v, want qwen only: 4 requests, 2 failed (timeout and busy, not the cancel)", models)
	}
	if len(recent) != 3 || recent[0].Model != "qwen" || recent[0].FailureReason != "all_providers_busy" || recent[2].TerminalResult != "timeout" {
		t.Fatalf("recent = %+v, want the newest three, newest first", recent)
	}

	models, recent, err = store.BuyerDemandUsage(ctx, "buyer_a", base.Add(-7*24*time.Hour), base.Add(-14*24*time.Hour), 20)
	if err != nil {
		t.Fatal(err)
	}
	if len(models) != 2 || models[0].Model != "llama" || models[0].Requests != 1 || models[1].Model != "qwen" {
		t.Fatalf("7d models = %+v, want llama (100 tokens) then qwen, the 20-day row left out", models)
	}
	if len(recent) != 5 {
		t.Fatalf("recent = %d rows, want 5: the 20-day row is past the recent cutoff", len(recent))
	}

	if models, recent, err := store.BuyerDemandUsage(ctx, "", base.Add(-30*24*time.Hour), base.Add(-30*24*time.Hour), 20); err != nil || len(models) != 0 || len(recent) != 0 {
		t.Fatalf("empty hash = %+v %+v %v, want nothing", models, recent, err)
	}
}
