package sqlite

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	"github.com/augstar/macprovider-gateway/internal/storage"
)

func TestSwarmUsageSummaryCompleteAndFailClosed(t *testing.T) {
	ctx := context.Background()
	store, err := Open(ctx, filepath.Join(t.TempDir(), "gateway.db"))
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	defer store.Close()

	base := time.Date(2026, 12, 2, 10, 0, 0, 0, time.UTC)

	// Insert two complete seats for acct-1 / swarm-1.
	if err := store.InsertSwarmUsageEvent(ctx, storage.SwarmUsageEvent{
		AccountID:          "acct-1",
		SwarmID:            "swarm-1",
		SeatID:             "lead",
		RequestID:          "req-1",
		Model:              "qwen3-coder",
		ProviderID:         "prov-a",
		ReceiptID:          "rcpt-1",
		Outcome:            "settled",
		UsageComplete:      true,
		PromptTokens:       1000,
		CachedPromptTokens: 200,
		CompletionTokens:   300,
		TotalTokens:        1300,
		CreatedAt:          base,
	}); err != nil {
		t.Fatalf("InsertSwarmUsageEvent req-1: %v", err)
	}
	if err := store.InsertSwarmUsageEvent(ctx, storage.SwarmUsageEvent{
		AccountID:          "acct-1",
		SwarmID:            "swarm-1",
		SeatID:             "worker-1",
		RequestID:          "req-2",
		Model:              "qwen3-coder",
		ProviderID:         "prov-a",
		ReceiptID:          "rcpt-2",
		Outcome:            "settled",
		UsageComplete:      true,
		PromptTokens:       1000,
		CachedPromptTokens: 900,
		CompletionTokens:   400,
		TotalTokens:        1400,
		CreatedAt:          base.Add(time.Second),
	}); err != nil {
		t.Fatalf("InsertSwarmUsageEvent req-2: %v", err)
	}
	// Another account using the exact same swarm_id must remain isolated.
	if err := store.InsertSwarmUsageEvent(ctx, storage.SwarmUsageEvent{
		AccountID:          "acct-2",
		SwarmID:            "swarm-1",
		SeatID:             "lead",
		RequestID:          "req-other",
		Model:              "qwen3-coder",
		Outcome:            "settled",
		UsageComplete:      true,
		PromptTokens:       5000,
		CachedPromptTokens: 0,
		CompletionTokens:   500,
		TotalTokens:        5500,
		CreatedAt:          base.Add(2 * time.Second),
	}); err != nil {
		t.Fatalf("InsertSwarmUsageEvent req-other: %v", err)
	}

	summary, err := store.GetSwarmUsageSummary(ctx, "acct-1", "swarm-1")
	if err != nil {
		t.Fatalf("GetSwarmUsageSummary: %v", err)
	}
	if !summary.UsageComplete || summary.CompleteTotalTokens == nil || *summary.CompleteTotalTokens != 2700 {
		t.Fatalf("expected complete total 2700, got complete=%v ptr=%v", summary.UsageComplete, summary.CompleteTotalTokens)
	}
	if summary.SeatCount != 2 || summary.CachedPromptTokens != 1100 || summary.UncachedPromptTokens != 900 {
		t.Fatalf("unexpected summary counts: %+v", summary)
	}

	// Add an incomplete/failed seat turn: rollup must fail closed (UsageComplete=false, CompleteTotalTokens=nil).
	if err := store.InsertSwarmUsageEvent(ctx, storage.SwarmUsageEvent{
		AccountID:     "acct-1",
		SwarmID:       "swarm-1",
		SeatID:        "worker-2",
		RequestID:     "req-3",
		Model:         "qwen3-coder",
		Outcome:       "timeout",
		UsageComplete: false,
		CreatedAt:     base.Add(3 * time.Second),
	}); err != nil {
		t.Fatalf("InsertSwarmUsageEvent req-3: %v", err)
	}

	partial, err := store.GetSwarmUsageSummary(ctx, "acct-1", "swarm-1")
	if err != nil {
		t.Fatalf("GetSwarmUsageSummary partial: %v", err)
	}
	if partial.UsageComplete || partial.CompleteTotalTokens != nil {
		t.Fatalf("expected fail-closed partial rollup (UsageComplete=false, CompleteTotalTokens=nil), got %+v", partial)
	}
	if partial.Requests != 3 || partial.CompletedRequests != 2 || partial.FailedRequests != 1 || partial.SeatCount != 3 {
		t.Fatalf("unexpected partial counts: %+v", partial)
	}

	// Reject cached_prompt_tokens > prompt_tokens.
	if err := store.InsertSwarmUsageEvent(ctx, storage.SwarmUsageEvent{
		AccountID:          "acct-1",
		SwarmID:            "swarm-1",
		SeatID:             "bad",
		RequestID:          "req-bad",
		PromptTokens:       10,
		CachedPromptTokens: 11,
		CreatedAt:          base.Add(4 * time.Second),
	}); err == nil {
		t.Fatal("expected error when cached_prompt_tokens > prompt_tokens")
	}

	// PruneSwarmUsageEvents deletes rows older than cutoff cleanly.
	deleted, err := store.PruneSwarmUsageEvents(ctx, base.Add(2*time.Second))
	if err != nil {
		t.Fatalf("PruneSwarmUsageEvents: %v", err)
	}
	if deleted != 2 {
		t.Fatalf("PruneSwarmUsageEvents deleted=%d want 2", deleted)
	}
}

func TestSwarmUsageFailsClosedPastMaxSeats(t *testing.T) {
	ctx := context.Background()
	store, err := Open(ctx, filepath.Join(t.TempDir(), "gateway.db"))
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	defer store.Close()

	base := time.Date(2026, 12, 2, 11, 0, 0, 0, time.UTC)
	for i := 0; i < swarmUsageMaxSeats+1; i++ {
		if err := store.InsertSwarmUsageEvent(ctx, storage.SwarmUsageEvent{
			AccountID:        "acct-big",
			SwarmID:          "swarm-big",
			SeatID:           "seat-" + time.Duration(i).String(),
			RequestID:        "req-" + time.Duration(i).String(),
			Model:            "llama",
			Outcome:          "settled",
			UsageComplete:    true,
			PromptTokens:     10,
			CompletionTokens: 5,
			TotalTokens:      15,
			CreatedAt:        base.Add(time.Duration(i) * time.Millisecond),
		}); err != nil {
			t.Fatalf("insert %d: %v", i, err)
		}
	}
	summary, err := store.GetSwarmUsageSummary(ctx, "acct-big", "swarm-big")
	if err != nil {
		t.Fatalf("GetSwarmUsageSummary: %v", err)
	}
	if summary.UsageComplete || summary.CompleteTotalTokens != nil {
		t.Fatalf("expected fail-closed rollup when seats exceed cap, got complete=%v total=%v", summary.UsageComplete, summary.CompleteTotalTokens)
	}
	if summary.SeatCount != swarmUsageMaxSeats {
		t.Fatalf("SeatCount=%d want %d", summary.SeatCount, swarmUsageMaxSeats)
	}
}
