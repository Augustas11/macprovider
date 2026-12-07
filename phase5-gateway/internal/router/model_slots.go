package router

import (
	"context"
	"errors"
	"net/http"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
)

// modelSlotWait matches the coordinator's default slot-queue deadline.
const modelSlotWait = 10 * time.Second

// modelSlots is one limits.model_shared_concurrency entry at run time.
type modelSlots struct {
	places chan struct{}
	exempt []string

	mu sync.Mutex
	// accounts counts each account's waiting and running requests.
	accounts map[string]int
}

var (
	errModelAtCapacity    = errors.New("model has no free shared place")
	errAccountConcurrency = errors.New("account is at its concurrency limit")
)

func newModelSlots(limits map[string]config.ModelSharedConcurrency) map[string]*modelSlots {
	slots := make(map[string]*modelSlots, len(limits))
	for model, limit := range limits {
		slots[config.NormalizeModelKey(model)] = &modelSlots{
			places:   make(chan struct{}, limit.MaxInFlight),
			exempt:   limit.ExemptAccountIDs,
			accounts: make(map[string]int),
		}
	}
	return slots
}

// enter counts a request of the account, so one account cannot fill the queue.
func (m *modelSlots) enter(accountID string, limit int) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.accounts[accountID] >= limit {
		return false
	}
	m.accounts[accountID]++
	return true
}

func (m *modelSlots) leave(accountID string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.accounts[accountID]--; m.accounts[accountID] == 0 {
		delete(m.accounts, accountID)
	}
}

// acquireModelSlot takes one of the model's shared places, waiting up to
// s.modelSlotWait. A hosted swarm seat keeps trying until its request ends,
// because its siblings may hold every place, but goes to the back of the queue
// after each wait, so swarms cannot keep other requests out. accountLimit is the account's concurrency
// limit. The caller must call release when err is nil. Call it before any
// quota reservation, so a refused request never holds one.
func (s *Server) acquireModelSlot(ctx context.Context, model, accountID string, accountLimit int) (release func(), err error) {
	// The coordinator also matches ids with strings.EqualFold, which accepts
	// U+017F for "s". ToUpper folds it, so that spelling is limited too.
	slots, limited := s.modelSlots[config.NormalizeModelKey(strings.ToUpper(model))]
	if !limited || slices.Contains(slots.exempt, accountID) {
		return func() {}, nil
	}
	if !slots.enter(accountID, accountLimit) {
		return nil, errAccountConcurrency
	}
	for {
		timer := time.NewTimer(s.modelSlotWait)
		select {
		case slots.places <- struct{}{}:
			timer.Stop()
			var once sync.Once
			return func() {
				once.Do(func() {
					<-slots.places
					slots.leave(accountID)
				})
			}, nil
		case <-timer.C:
			if isHostedSwarmSeat(ctx) {
				continue
			}
		case <-ctx.Done():
			timer.Stop()
		}
		slots.leave(accountID)
		return nil, errModelAtCapacity
	}
}

// writeModelAtCapacity is the coordinator's SPEC-006 §7.8 capacity shed.
func writeModelAtCapacity(w http.ResponseWriter, model string) {
	writeError(w, http.StatusTooManyRequests, "rate_limit_exceeded", "no_provider_available", "All providers for model "+model+" are at capacity; retry shortly")
}
