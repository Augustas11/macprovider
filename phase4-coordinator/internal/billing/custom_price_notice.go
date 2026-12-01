package billing

import (
	"errors"
	"time"
)

// CustomPriceNoticeDelay is the mandatory advance notice window before a
// host-set price increase takes effect (Related: #2560 Track 4b).
// Price decreases always take effect immediately.
const CustomPriceNoticeDelay = 24 * time.Hour

// ErrNegativeCustomPrice is returned when any token price component is negative.
var ErrNegativeCustomPrice = errors.New("custom price components must be non-negative")

// CustomPriceQuote represents per-1M-token USD micro-unit prices for a custom
// or host-priced model listing.
type CustomPriceQuote struct {
	PromptPerMillionMicros     int64 `json:"prompt_per_million_micros"`
	CachedPerMillionMicros     int64 `json:"cached_per_million_micros"`
	CompletionPerMillionMicros int64 `json:"completion_per_million_micros"`
}

// CustomPriceSchedule records the currently active price and any pending
// 24-hour-delayed price increase.
type CustomPriceSchedule struct {
	Active             CustomPriceQuote  `json:"active"`
	Pending            *CustomPriceQuote `json:"pending,omitempty"`
	EffectiveAt        time.Time         `json:"effective_at"`
	AppliedImmediately bool              `json:"applied_immediately"`
	NoticeRequired     bool              `json:"notice_required"`
}

// Validate checks that all price components are non-negative.
func (q CustomPriceQuote) Validate() error {
	if q.PromptPerMillionMicros < 0 || q.CachedPerMillionMicros < 0 || q.CompletionPerMillionMicros < 0 {
		return ErrNegativeCustomPrice
	}
	return nil
}

// EvaluateCustomPriceChange applies asymmetric price-change notice rules:
//   - Price cuts (or unchanged prices across all components) take effect
//     immediately at now with NoticeRequired=false.
//   - Any price increase on prompt, cached, or completion tokens keeps current
//     active and schedules next at now + CustomPriceNoticeDelay (24h) with
//     NoticeRequired=true.
func EvaluateCustomPriceChange(current, next CustomPriceQuote, now time.Time) (CustomPriceSchedule, error) {
	if err := current.Validate(); err != nil {
		return CustomPriceSchedule{}, err
	}
	if err := next.Validate(); err != nil {
		return CustomPriceSchedule{}, err
	}
	now = now.UTC()
	isIncrease := next.PromptPerMillionMicros > current.PromptPerMillionMicros ||
		next.CachedPerMillionMicros > current.CachedPerMillionMicros ||
		next.CompletionPerMillionMicros > current.CompletionPerMillionMicros
	if !isIncrease {
		return CustomPriceSchedule{
			Active:             next,
			EffectiveAt:        now,
			AppliedImmediately: true,
			NoticeRequired:     false,
		}, nil
	}
	pending := next
	return CustomPriceSchedule{
		Active:             current,
		Pending:            &pending,
		EffectiveAt:        now.Add(CustomPriceNoticeDelay),
		AppliedImmediately: false,
		NoticeRequired:     true,
	}, nil
}

// ResolveActivePrice returns the price in effect at now, promoting Pending once
// now reaches or passes EffectiveAt.
func (s CustomPriceSchedule) ResolveActivePrice(now time.Time) CustomPriceQuote {
	if s.Pending != nil && !now.UTC().Before(s.EffectiveAt.UTC()) {
		return *s.Pending
	}
	return s.Active
}
