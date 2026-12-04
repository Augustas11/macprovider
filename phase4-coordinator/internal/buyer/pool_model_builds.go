package buyer

import (
	"context"
	"net/http"
	"strings"

	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/poolmanifest"
	"github.com/augstar/macprovider-coordinator/internal/trustpool"
)

// poolModelBuildSeparator splits a pool model id into the name buyers may
// request and one build of it: `pool/<id>/qwen3-8b--gguf` and
// `pool/<id>/qwen3-8b--mlx` both answer to `pool/<id>/qwen3-8b`.
const poolModelBuildSeparator = "--"

// poolModelBuilds returns the entries a request for model may be served by:
// the exact entry, or every build of that name. Builds at different prices
// are not interchangeable to the buyer, so such a name does not exist.
func poolModelBuilds(model, poolID string, snap trustpool.Snapshot) []poolmanifest.PoolModelEntry {
	if entry, ok := requestedPoolModelEntry(model, poolID, snap); ok {
		return []poolmanifest.PoolModelEntry{entry}
	}
	idPool, _, ok := poolmanifest.ParsePoolModelID(model)
	if !ok || poolID == "" || idPool != poolID || !snap.Exists {
		return nil
	}
	var builds []poolmanifest.PoolModelEntry
	for _, entry := range snap.ModelEntries {
		// Only the last separator names the build.
		i := strings.LastIndex(entry.PoolModelID, poolModelBuildSeparator)
		if i < 0 || entry.PoolModelID[:i] != model || i+len(poolModelBuildSeparator) == len(entry.PoolModelID) {
			continue
		}
		if len(builds) > 0 && entry.Pricing != builds[0].Pricing {
			return nil
		}
		builds = append(builds, entry)
	}
	return builds
}

// resolvePoolModelBuild picks the one entry that serves this request: the
// build holding the conversation's cache while it has a free slot, else the
// build with the most free slots, else the first in manifest order. Members
// that cannot serve the request do not count. Billing, receipts and disclosure
// then name that exact entry.
func (s *Server) resolvePoolModelBuild(ctx context.Context, headers http.Header, req chatRequest) (string, bool) {
	all := poolModelBuilds(req.Model, req.poolID, req.poolSnapshot)
	if len(all) == 0 {
		return "", false
	}
	var builds []poolmanifest.PoolModelEntry
	for _, entry := range all {
		if req.engineClass == "" || entry.AllowsRuntimeSource(req.engineClass) {
			builds = append(builds, entry)
		}
	}
	if len(builds) == 0 {
		// Selection answers that the engine is unavailable.
		return all[0].PoolModelID, true
	}
	if len(builds) == 1 {
		return builds[0].PoolModelID, true
	}
	stickyProvider := ""
	if key := strings.TrimSpace(headers.Get("X-MacProvider-Internal-Conv")); s.stickyEnabled && strings.HasPrefix(key, "conv:") {
		if entry, ok, _ := s.stickyLookup(key); ok {
			stickyProvider = entry.ProviderID
		}
	}
	providers := s.pool.Snapshot()
	promptTokens, probed := routingRequestPromptTokenEstimate(req.raw, req.hasVision), requiredProbedParams(req)
	members := make([][]pool.Provider, len(builds))
	for i, entry := range builds {
		view := poolModelListingView(req.poolSnapshot, entry)
		for _, p := range providers {
			if poolBinaryFloorMet(p.BinaryVersion, req.poolSnapshot.MinBinaryVersion) && s.poolModelListedMember(ctx, p, view) && s.canServeBuild(p, req, promptTokens, probed) {
				members[i] = append(members[i], p)
			}
		}
	}
	return builds[pickBuild(members, stickyProvider)].PoolModelID, true
}

// canServeBuild reports whether a member of a build can serve this request.
func (s *Server) canServeBuild(p pool.Provider, req chatRequest, promptTokens int, probed []string) bool {
	return p.MaxContextTokens >= promptTokens && providerSupportsToolSelection(p, req.toolSelection) &&
		p.SupportsAllProbedParams(p.ModelID, probed) &&
		(!req.hasVision || s.providerSupportsVision(p)) &&
		(!req.multiTurnToolHistory || providerToolGrammarEligible(p))
}

// pickBuild returns the index of the build to use, given the members that can
// serve the request for each.
func pickBuild(members [][]pool.Provider, stickyProvider string) int {
	best, bestFree, bestServed := 0, 0, false
	for i, providers := range members {
		free := 0
		for _, p := range providers {
			if p.State != pool.StateReady || p.SlotsFree <= 0 {
				continue
			}
			if p.ProviderID == stickyProvider {
				return i
			}
			free += p.SlotsFree
		}
		if free > bestFree || (len(providers) > 0 && !bestServed) {
			best, bestFree, bestServed = i, free, true
		}
	}
	return best
}
