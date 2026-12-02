package buyer

import (
	"net/http"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/rs/zerolog"
)

func newTestSwarmBuyerServer(now time.Time) *Server {
	s := NewServer(pool.NewRegistry(nil), zerolog.Nop(), now)
	s.now = func() time.Time { return now }
	return s
}

func TestSwarmAffinityCoRoutesWhenStickyDisabled(t *testing.T) {
	s := newTestSwarmBuyerServer(time.Now())
	if s.stickyEnabled {
		t.Fatal("expected stickyEnabled to default false")
	}
	headers := make(http.Header)
	headers.Set("X-MacProvider-Account", "acct-1")
	headers.Set(internalSwarmAffinityHeader, "swarm:abc123")
	provA := pool.Provider{ProviderID: "prov-a", ServedModelID: "model-x"}
	provB := pool.Provider{ProviderID: "prov-b", ServedModelID: "model-x"}

	// First seat lands on prov-b; stickyStore records swarm affinity even when
	// stickyEnabled is false.
	s.stickyStore(headers, provB, "model-x")

	candidates := []pool.Provider{provA, provB}
	view := s.sortCandidates(candidates, s.objectiveForRequest(headers, nil))
	ordered, result, reason := s.applySwarmAffinity("req-2", headers, "model-x", nil, candidates, view)
	if result != "hit" || reason != "" {
		t.Fatalf("expected swarm hit, got result=%q reason=%q", result, reason)
	}
	if ordered[0].ProviderID != "prov-b" {
		t.Fatalf("expected prov-b promoted to index 0, got %s", ordered[0].ProviderID)
	}
}

func TestSwarmAffinityScopedByModelAndAccount(t *testing.T) {
	s := newTestSwarmBuyerServer(time.Now())

	headersA := make(http.Header)
	headersA.Set("X-MacProvider-Account", "acct-1")
	headersA.Set(internalSwarmAffinityHeader, "swarm:shared-id")
	provA := pool.Provider{ProviderID: "prov-a", ServedModelID: "model-a"}
	provB := pool.Provider{ProviderID: "prov-b", ServedModelID: "model-b"}
	s.swarmAffinityStore(headersA, provA, "model-a")
	s.swarmAffinityStore(headersA, provB, "model-b")

	// Multi-model swarm keeps independent provider pins per model.
	candsA := []pool.Provider{{ProviderID: "prov-other", ServedModelID: "model-a"}, provA}
	viewA := s.sortCandidates(candsA, s.objectiveForRequest(headersA, nil))
	orderedA, resA, _ := s.applySwarmAffinity("req-a", headersA, "model-a", nil, candsA, viewA)
	if resA != "hit" || orderedA[0].ProviderID != "prov-a" {
		t.Fatalf("expected model-a -> prov-a, got res=%q prov=%s", resA, orderedA[0].ProviderID)
	}

	candsB := []pool.Provider{{ProviderID: "prov-other", ServedModelID: "model-b"}, provB}
	viewB := s.sortCandidates(candsB, s.objectiveForRequest(headersA, nil))
	orderedB, resB, _ := s.applySwarmAffinity("req-b", headersA, "model-b", nil, candsB, viewB)
	if resB != "hit" || orderedB[0].ProviderID != "prov-b" {
		t.Fatalf("expected model-b -> prov-b, got res=%q prov=%s", resB, orderedB[0].ProviderID)
	}

	// Cross-account lookup and refresh are both refused.
	headersAttacker := make(http.Header)
	headersAttacker.Set("X-MacProvider-Account", "acct-attacker")
	headersAttacker.Set(internalSwarmAffinityHeader, "swarm:shared-id")
	candsAttack := []pool.Provider{{ProviderID: "prov-other", ServedModelID: "model-a"}, provA}
	viewAttack := s.sortCandidates(candsAttack, s.objectiveForRequest(headersAttacker, nil))
	_, resAttack, reasonAttack := s.applySwarmAffinity("req-attack", headersAttacker, "model-a", nil, candsAttack, viewAttack)
	if resAttack != "miss" || reasonAttack != "account_mismatch" {
		t.Fatalf("expected account_mismatch miss, got res=%q reason=%q", resAttack, reasonAttack)
	}
	// Attempting to overwrite prov-a with prov-evil must be refused.
	s.swarmAffinityStore(headersAttacker, pool.Provider{ProviderID: "prov-evil", ServedModelID: "model-a"}, "model-a")
	candsCheck := []pool.Provider{{ProviderID: "prov-other", ServedModelID: "model-a"}, provA}
	viewCheck := s.sortCandidates(candsCheck, s.objectiveForRequest(headersA, nil))
	orderedCheck, resCheck, _ := s.applySwarmAffinity("req-check", headersA, "model-a", nil, candsCheck, viewCheck)
	if resCheck != "hit" || orderedCheck[0].ProviderID != "prov-a" {
		t.Fatalf("attacker overwrite corrupted acct-1 affinity: res=%q prov=%s", resCheck, orderedCheck[0].ProviderID)
	}

	// PurgeAccount clears swarm affinity entries for acct-1.
	if removed := s.purgeStickyAccount("acct-1"); removed != 2 {
		t.Fatalf("expected 2 swarm entries purged, got %d", removed)
	}
}

func TestSwarmAffinityInternalHeaderGuardAndValidation(t *testing.T) {
	if !hasInternalRoutingHeader(http.Header{internalSwarmAffinityHeader: {"swarm:abc"}}) {
		t.Fatal("X-MacProvider-Internal-Swarm must be rejected by hasInternalRoutingHeader when unauthenticated")
	}

	now := time.Now()
	s := newTestSwarmBuyerServer(now)

	// Invalid prefixes or overlong keys are ignored cleanly.
	for _, bad := range []string{"", "raw-id", "swarm:", "swarm:" + string(make([]byte, maxInternalSwarmKeyLen))} {
		headers := make(http.Header)
		headers.Set("X-MacProvider-Account", "acct-1")
		headers.Set(internalSwarmAffinityHeader, bad)
		cands := []pool.Provider{{ProviderID: "prov-a", ServedModelID: "model-a"}}
		view := s.sortCandidates(cands, s.objectiveForRequest(headers, nil))
		_, res, _ := s.applySwarmAffinity("req-bad", headers, "model-a", nil, cands, view)
		if res != "no_key" {
			t.Fatalf("key %q expected no_key, got %q", bad, res)
		}
	}
}
