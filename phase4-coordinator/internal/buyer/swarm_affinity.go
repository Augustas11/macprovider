package buyer

import (
	"net/http"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/pool"
)

const (
	// internalSwarmAffinityHeader carries the gateway-authenticated,
	// account-scoped HMAC key derived from X-Malibu-Swarm-Id. It uses the
	// X-MacProvider-Internal-* prefix so hasInternalRoutingHeader rejects any
	// direct unauthenticated caller attempting to spoof it.
	internalSwarmAffinityHeader = "X-MacProvider-Internal-Swarm"

	defaultSwarmAffinityTTL        = 15 * time.Minute
	defaultSwarmAffinityMaxEntries = 4096
	maxInternalSwarmKeyLen         = 128
)

func swarmAffinityKey(headers http.Header, model string) (string, bool) {
	if headers == nil {
		return "", false
	}
	raw := strings.TrimSpace(headers.Get(internalSwarmAffinityHeader))
	if !strings.HasPrefix(raw, "swarm:") || len(raw) <= len("swarm:") || len(raw) > maxInternalSwarmKeyLen {
		return "", false
	}
	modelScope := strings.ToLower(strings.TrimSpace(model))
	if modelScope == "" {
		return "", false
	}
	return raw + "\n" + modelScope, true
}

// applySwarmAffinity reorders already-eligible candidates so concurrent seats
// of the same authenticated (account, swarm, model) land on the same warm
// continuous-batching provider, maximizing SPEC-024 prefix-cache reuse.
//
// Unlike SPEC-004 sticky affinity, swarm affinity is active whenever the
// gateway supplies an authenticated X-MacProvider-Internal-Swarm key (even when
// routing.sticky_enabled=false). It never adds ineligible providers and stays
// bounded by inEpsilonCohort so a saturated or degraded provider is bypassed.
func (s *Server) applySwarmAffinity(requestID string, headers http.Header, model string, class *config.ModelClassConfig, candidates []pool.Provider, view *objectiveView) ([]pool.Provider, string, string) {
	if s.swarmAffinityMap == nil || hasPinnedRoute(headers) {
		return candidates, "disabled", ""
	}
	if len(candidates) == 0 {
		return candidates, "miss", "provider_not_candidate"
	}
	key, ok := swarmAffinityKey(headers, model)
	if !ok {
		return candidates, "no_key", ""
	}
	res := s.swarmAffinityMap.Lookup(key)
	if !res.Hit {
		return candidates, "miss", res.MissReason
	}
	entry := res.Entry
	// Defense-in-depth: fail closed when incoming account header is missing or
	// does not match the recorded account attribution.
	reqAccount := strings.TrimSpace(headers.Get("X-MacProvider-Account"))
	if reqAccount == "" || (entry.AccountID != "" && entry.AccountID != reqAccount) {
		return candidates, "miss", "account_mismatch"
	}
	for i, candidate := range candidates {
		if candidate.ProviderID != entry.ProviderID || !stickyServedMatch(candidate, entry.ServedModelID) {
			continue
		}
		if i == 0 {
			return candidates, "hit", ""
		}
		if !s.inEpsilonCohort(candidates[0], candidate, s.objectiveForRequest(headers, class), candidates, view) {
			s.logRoutingDecisionWithCache(requestID, candidates, s.objectiveForRequest(headers, class), 0, 0, "swarm_outside_epsilon", candidate.ProviderID, view)
			return candidates, "miss", "outside_epsilon"
		}
		candidates[0], candidates[i] = candidates[i], candidates[0]
		s.logRoutingDecisionWithCache(requestID, candidates, s.objectiveForRequest(headers, class), 0, 0, "swarm_hit", candidate.ProviderID, view)
		return candidates, "hit", ""
	}
	return candidates, "miss", "provider_not_candidate"
}

// swarmAffinityStore records the selected (provider, served_model) for a
// swarm's (account, swarm, model) tuple. Safe to call on every successful
// completion; no-op when X-MacProvider-Internal-Swarm is absent.
func (s *Server) swarmAffinityStore(headers http.Header, provider pool.Provider, modelScope string) {
	if s.swarmAffinityMap == nil || hasPinnedRoute(headers) {
		return
	}
	key, ok := swarmAffinityKey(headers, modelScope)
	if !ok {
		return
	}
	accountID := strings.TrimSpace(headers.Get("X-MacProvider-Account"))
	if accountID == "" {
		return
	}
	mismatch := s.swarmAffinityMap.UpdateServed(key, accountID, provider.ProviderID, provider.ServedModelID, modelScope)
	if mismatch && s.stickyMismatchLimiter.allow(key) {
		s.log.Warn().
			Str("event", "swarm_affinity_account_mismatch").
			Str("provider_id", provider.ProviderID).
			Str("model_scope", modelScope).
			Msg("swarmAffinityMap.Update refused refresh: account_id mismatch (existing entry preserved)")
	}
}
