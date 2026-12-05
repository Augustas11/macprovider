package ws

import (
	"context"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/augstar/macprovider-coordinator/internal/pool"
)

// providerTokenCustodySweepInterval bounds how long a live session keeps
// serving after the token it was admitted on is revoked (SPEC-003
// FR-C9.4(f)). Revocation happens outside this process (coordinator-cli
// writes the shared SQLite store), so the coordinator polls instead of
// waiting for a signal.
const providerTokenCustodySweepInterval = 5 * time.Second

// providerTokenCustodySweepDeadline bounds one sweep's reads. A stalled or
// failed read skips the tick (no closes), like the trust revalidation sweep.
const providerTokenCustodySweepDeadline = 4 * time.Second

// tokenHashCustodyStore is the per-token check. *auth.Store implements it.
type tokenHashCustodyStore interface {
	ActiveProviderTokenHashes(ctx context.Context, hashes []string) (map[string]bool, error)
}

func (s *Server) runProviderTokenCustodyLoop() {
	ticker := time.NewTicker(providerTokenCustodySweepInterval)
	defer ticker.Stop()
	for range ticker.C {
		s.runProviderTokenCustodySweep()
	}
}

// admittedTokenHash names the token a session was admitted on: the
// validated bearer, else the token minted for it during admission.
func admittedTokenHash(connectionAuth providerAuth, assignedProviderToken string) string {
	if connectionAuth.validated && connectionAuth.token != "" {
		return auth.ProviderTokenHash(connectionAuth.token)
	}
	if assignedProviderToken != "" {
		return auth.ProviderTokenHash(assignedProviderToken)
	}
	return ""
}

// tokenBoundAuthState reports whether a session was admitted on a token row:
// a validated bearer, or a token minted for it during admission. Sessions
// admitted without one (no issuer wired, sandbox without a bearer,
// bearer-less duplicate) are not covered by this sweep.
func tokenBoundAuthState(state pool.AuthState) bool {
	switch state {
	case pool.AuthBearerValidated, pool.AuthSelfMinted, pool.AuthSelfMintedVerified:
		return true
	default:
		return false
	}
}

type tokenCustodySession struct {
	providerID string
	assignedID string
	tokenHash  string
	session    *providerSession
}

// runProviderTokenCustodySweep closes every live token-bound session whose
// own admission token is no longer active (revoked or deleted). That covers
// coordinator-cli revoke-token, revoke-and-kick and revoke-bootstrap-identity,
// and it holds even if the operator issues the provider a new token before
// the next tick. A session with no recorded token hash falls back to the
// provider-level check: it is closed when its provider_id has no active
// token at all.
func (s *Server) runProviderTokenCustodySweep() {
	if s.issuer == nil || s.pool == nil {
		return
	}
	hashStore, perToken := s.issuer.(tokenHashCustodyStore)
	var withHash []tokenCustodySession
	byProvider := make(map[string][]tokenCustodySession)
	for _, provider := range s.pool.Snapshot() {
		if !tokenBoundAuthState(provider.AuthState) {
			continue
		}
		session, ok := s.sessionFor(provider.ProviderID, provider.AssignedID)
		if !ok {
			continue
		}
		live := tokenCustodySession{
			providerID: provider.ProviderID,
			assignedID: provider.AssignedID,
			tokenHash:  provider.AdmittedTokenHash,
			session:    session,
		}
		if perToken && live.tokenHash != "" {
			withHash = append(withHash, live)
		} else {
			byProvider[live.providerID] = append(byProvider[live.providerID], live)
		}
	}
	if len(withHash) == 0 && len(byProvider) == 0 {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), providerTokenCustodySweepDeadline)
	defer cancel()
	if len(withHash) > 0 {
		hashes := make([]string, 0, len(withHash))
		for _, live := range withHash {
			hashes = append(hashes, live.tokenHash)
		}
		active, err := hashStore.ActiveProviderTokenHashes(ctx, hashes)
		if err != nil {
			s.log.Warn().Err(err).Int("sessions", len(withHash)).Msg("provider token custody check failed; skipping this sweep")
			return
		}
		for _, live := range withHash {
			if !active[live.tokenHash] {
				s.closeRevokedTokenSession(live)
			}
		}
	}
	for providerID, sessions := range byProvider {
		hasActive, err := s.issuer.HasActiveTokenForProvider(ctx, providerID)
		if err != nil {
			s.log.Warn().Err(err).Str("provider_id", providerID).Msg("provider token custody check failed; skipping this provider this tick")
			if ctx.Err() != nil {
				return
			}
			continue
		}
		if hasActive {
			continue
		}
		for _, live := range sessions {
			s.closeRevokedTokenSession(live)
		}
	}
}

// closeRevokedTokenSession removes the session from routing at once and then
// closes it. It acts only on the exact session seen by the sweep, so a newer
// session registered under the same ids in the meantime is left alone.
func (s *Server) closeRevokedTokenSession(live tokenCustodySession) {
	// Registration runs under the provider section, so checking the session
	// and draining it under the same section cannot drain a session that
	// replaced the observed one.
	matched := false
	s.withProviderSection(live.providerID, func(*providerSection) {
		current, ok := s.sessionFor(live.providerID, live.assignedID)
		if !ok || current != live.session {
			return
		}
		s.pool.MarkState(live.providerID, live.assignedID, pool.StateDraining)
		matched = true
	})
	if !matched {
		return
	}
	s.log.Warn().
		Str("event", "provider_token_revoked_session_closed").
		Str("provider_id", live.providerID).
		Str("assigned_id", live.assignedID).
		Msg("closing provider session: its provider token is no longer active")
	s.closeSession(live.session, CloseInvalidToken, "invalid_token")
}
