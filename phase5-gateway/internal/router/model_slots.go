package router

import (
	"context"
	"net/http"
	"slices"
	"strings"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
)

// modelSlotWait matches the coordinator's default slot-queue deadline.
const modelSlotWait = 10 * time.Second

// modelSlots is one limits.model_shared_concurrency entry at run time.
type modelSlots struct {
	places chan struct{}
	exempt []string
}

func newModelSlots(limits map[string]config.ModelSharedConcurrency) map[string]modelSlots {
	slots := make(map[string]modelSlots, len(limits))
	for model, limit := range limits {
		slots[config.NormalizeModelKey(model)] = modelSlots{
			places: make(chan struct{}, limit.MaxInFlight),
			exempt: limit.ExemptAccountIDs,
		}
	}
	return slots
}

// acquireModelSlot takes one of the model's shared places, waiting up to
// s.modelSlotWait. The caller must call release when ok. Call it before any
// quota reservation, so a refused request never holds one.
func (s *Server) acquireModelSlot(ctx context.Context, model, accountID string) (release func(), ok bool) {
	// The coordinator also matches ids with strings.EqualFold, which accepts
	// U+017F for "s". ToUpper folds it, so that spelling is limited too.
	slots, limited := s.modelSlots[config.NormalizeModelKey(strings.ToUpper(model))]
	if !limited || slices.Contains(slots.exempt, accountID) {
		return func() {}, true
	}
	timer := time.NewTimer(s.modelSlotWait)
	defer timer.Stop()
	select {
	case slots.places <- struct{}{}:
		return func() { <-slots.places }, true
	case <-timer.C:
	case <-ctx.Done():
	}
	return nil, false
}

// writeModelAtCapacity is the coordinator's SPEC-006 §7.8 capacity shed.
func writeModelAtCapacity(w http.ResponseWriter, model string) {
	writeError(w, http.StatusTooManyRequests, "rate_limit_exceeded", "no_provider_available", "All providers for model "+model+" are at capacity; retry shortly")
}
