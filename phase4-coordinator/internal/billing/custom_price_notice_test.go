package billing

import (
	"errors"
	"testing"
	"time"
)

func TestEvaluateCustomPriceChange_AsymmetricNotice(t *testing.T) {
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	base := CustomPriceQuote{
		PromptPerMillionMicros:     100_000,
		CachedPerMillionMicros:     50_000,
		CompletionPerMillionMicros: 400_000,
	}

	// 1. Price decrease applies immediately without notice delay.
	lower := CustomPriceQuote{
		PromptPerMillionMicros:     80_000,
		CachedPerMillionMicros:     40_000,
		CompletionPerMillionMicros: 300_000,
	}
	cutSched, err := EvaluateCustomPriceChange(base, lower, now)
	if err != nil {
		t.Fatalf("price cut err: %v", err)
	}
	if !cutSched.AppliedImmediately || cutSched.NoticeRequired || cutSched.Pending != nil || cutSched.Active != lower {
		t.Fatalf("unexpected cut schedule: %+v", cutSched)
	}
	if got := cutSched.ResolveActivePrice(now); got != lower {
		t.Fatalf("cut active price = %+v, want %+v", got, lower)
	}

	// 2. Price increase on any single component delays 24 hours.
	higher := CustomPriceQuote{
		PromptPerMillionMicros:     90_000,  // cut
		CachedPerMillionMicros:     50_000,  // unchanged
		CompletionPerMillionMicros: 450_000, // hike!
	}
	hikeSched, err := EvaluateCustomPriceChange(base, higher, now)
	if err != nil {
		t.Fatalf("price hike err: %v", err)
	}
	if hikeSched.AppliedImmediately || !hikeSched.NoticeRequired || hikeSched.Pending == nil {
		t.Fatalf("unexpected hike schedule: %+v", hikeSched)
	}
	if !hikeSched.EffectiveAt.Equal(now.Add(24 * time.Hour)) {
		t.Fatalf("EffectiveAt = %v, want %v", hikeSched.EffectiveAt, now.Add(24*time.Hour))
	}
	// Before 24h: old price remains active.
	if got := hikeSched.ResolveActivePrice(now.Add(23*time.Hour + 59*time.Minute)); got != base {
		t.Fatalf("pre-24h price = %+v, want %+v", got, base)
	}
	// At 24h: new price takes effect.
	if got := hikeSched.ResolveActivePrice(now.Add(24 * time.Hour)); got != higher {
		t.Fatalf("at-24h price = %+v, want %+v", got, higher)
	}

	// 3. Negative price, excessive price, and zero timestamp rejected.
	bad := CustomPriceQuote{PromptPerMillionMicros: -1}
	if _, err := EvaluateCustomPriceChange(base, bad, now); !errors.Is(err, ErrNegativeCustomPrice) {
		t.Fatalf("expected ErrNegativeCustomPrice, got %v", err)
	}
	huge := CustomPriceQuote{PromptPerMillionMicros: MaxCustomPricePerMillionMicros + 1}
	if _, err := EvaluateCustomPriceChange(base, huge, now); !errors.Is(err, ErrCustomPriceExceedsMax) {
		t.Fatalf("expected ErrCustomPriceExceedsMax, got %v", err)
	}
	if _, err := EvaluateCustomPriceChange(base, higher, time.Time{}); !errors.Is(err, ErrInvalidPriceTimestamp) {
		t.Fatalf("expected ErrInvalidPriceTimestamp, got %v", err)
	}
	// Zero EffectiveAt fails closed (never promotes Pending).
	malformedSched := CustomPriceSchedule{Active: base, Pending: &higher}
	if got := malformedSched.ResolveActivePrice(now); got != base {
		t.Fatalf("zero EffectiveAt promoted Pending: got %+v, want %+v", got, base)
	}
}
