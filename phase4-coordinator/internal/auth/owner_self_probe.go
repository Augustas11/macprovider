package auth

import (
	"context"
	"database/sql"
	"strings"
	"sync"
	"time"
)

// Owner live self-probe constants (Related: #2560 Track 4a).
// An owner calling their own claimed provider through the public Malibu
// gateway pays $0, earns $0 provider credit, and emits 0 MALIBU, bounded by a
// per-provider sliding window so the zero-charge path cannot be abused.
const (
	DefaultOwnerSelfProbeMaxPerWindow = 10
	DefaultOwnerSelfProbeWindow       = time.Hour
	ownerSelfProbeMaxTrackedProviders = 10_000
)

// OwnerSelfProbeDecision is the authorization verdict for a free owner
// live self-probe request.
type OwnerSelfProbeDecision struct {
	Allowed      bool          `json:"allowed"`
	Reason       string        `json:"reason,omitempty"`
	RetryAfter   time.Duration `json:"retry_after,omitempty"`
	ZeroCharge   bool          `json:"zero_charge"`
	ZeroCredit   bool          `json:"zero_credit"`
	ZeroEmission bool          `json:"zero_emission"`
}

// IsProviderOwnedByGitHubUser reports whether providerID is currently claimed
// by githubUserID in provider_ownership. Fails closed on empty or invalid input.
func (s *Store) IsProviderOwnedByGitHubUser(ctx context.Context, providerID string, githubUserID int64) (bool, error) {
	providerID = strings.TrimSpace(providerID)
	if providerID == "" || githubUserID <= 0 {
		return false, nil
	}
	var ownerID int64
	err := s.db.QueryRowContext(ctx, `
SELECT github_user_id
  FROM provider_ownership
 WHERE provider_id = ?`, providerID).Scan(&ownerID)
	if err == sql.ErrNoRows {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return ownerID == githubUserID, nil
}

// OwnerSelfProbeGate enforces per-provider sliding-window rate limits for
// zero-charge owner live self-probes.
type OwnerSelfProbeGate struct {
	mu           sync.Mutex
	maxPerWindow int
	window       time.Duration
	hits         map[string][]time.Time
}

// NewOwnerSelfProbeGate creates a sliding-window limiter for owner self-probes.
func NewOwnerSelfProbeGate(maxPerWindow int, window time.Duration) *OwnerSelfProbeGate {
	if maxPerWindow <= 0 {
		maxPerWindow = DefaultOwnerSelfProbeMaxPerWindow
	}
	if window <= 0 {
		window = DefaultOwnerSelfProbeWindow
	}
	return &OwnerSelfProbeGate{
		maxPerWindow: maxPerWindow,
		window:       window,
		hits:         make(map[string][]time.Time),
	}
}

// Allow consumes one probe slot for providerID if under the sliding-window limit.
func (g *OwnerSelfProbeGate) Allow(providerID string, now time.Time) (bool, time.Duration) {
	providerID = strings.TrimSpace(providerID)
	if g == nil || g.maxPerWindow <= 0 || g.window <= 0 || g.hits == nil || providerID == "" {
		return false, 0
	}
	now = now.UTC()
	cutoff := now.Add(-g.window)

	g.mu.Lock()
	defer g.mu.Unlock()

	if len(g.hits) >= ownerSelfProbeMaxTrackedProviders {
		for k, ts := range g.hits {
			pruned := pruneTimestamps(ts, cutoff)
			if len(pruned) == 0 {
				delete(g.hits, k)
			} else {
				g.hits[k] = pruned
			}
		}
		if _, exists := g.hits[providerID]; !exists && len(g.hits) >= ownerSelfProbeMaxTrackedProviders {
			return false, g.window
		}
	}

	pruned := pruneTimestamps(g.hits[providerID], cutoff)
	if len(pruned) >= g.maxPerWindow {
		g.hits[providerID] = pruned
		oldest := pruned[0]
		for _, t := range pruned[1:] {
			if t.Before(oldest) {
				oldest = t
			}
		}
		retryAfter := oldest.Add(g.window).Sub(now)
		if retryAfter < 0 {
			retryAfter = 0
		}
		return false, retryAfter
	}
	g.hits[providerID] = append(pruned, now)
	return true, 0
}

// Authorize checks provider ownership first, then consumes a rate-limit slot.
// Unowned requests never consume the victim provider's probe budget.
func (g *OwnerSelfProbeGate) Authorize(ctx context.Context, store *Store, providerID string, githubUserID int64, now time.Time) (OwnerSelfProbeDecision, error) {
	if store == nil {
		return OwnerSelfProbeDecision{Allowed: false, Reason: "store_unavailable"}, nil
	}
	owned, err := store.IsProviderOwnedByGitHubUser(ctx, providerID, githubUserID)
	if err != nil {
		return OwnerSelfProbeDecision{Allowed: false, Reason: "ownership_lookup_error"}, err
	}
	if !owned {
		return OwnerSelfProbeDecision{Allowed: false, Reason: "not_provider_owner"}, nil
	}
	allowed, retryAfter := g.Allow(providerID, now)
	if !allowed {
		return OwnerSelfProbeDecision{
			Allowed:    false,
			Reason:     "rate_limited",
			RetryAfter: retryAfter,
		}, nil
	}
	return OwnerSelfProbeDecision{
		Allowed:      true,
		ZeroCharge:   true,
		ZeroCredit:   true,
		ZeroEmission: true,
	}, nil
}

// AuthorizeProviderToken applies the owner self-probe rate limit after the
// caller has already authenticated with the provider's own bearer token
// (provider_host or provider_full scope, Related: #2560 Tracks 4a & 5a).
func (g *OwnerSelfProbeGate) AuthorizeProviderToken(providerID string, now time.Time) OwnerSelfProbeDecision {
	allowed, retryAfter := g.Allow(providerID, now)
	if !allowed {
		return OwnerSelfProbeDecision{
			Allowed:    false,
			Reason:     "rate_limited",
			RetryAfter: retryAfter,
		}
	}
	return OwnerSelfProbeDecision{
		Allowed:      true,
		ZeroCharge:   true,
		ZeroCredit:   true,
		ZeroEmission: true,
	}
}

func pruneTimestamps(ts []time.Time, cutoff time.Time) []time.Time {
	if len(ts) == 0 {
		return nil
	}
	out := make([]time.Time, 0, len(ts))
	for _, t := range ts {
		if t.After(cutoff) {
			out = append(out, t)
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}
