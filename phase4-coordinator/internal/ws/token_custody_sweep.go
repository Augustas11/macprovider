package ws

import (
	"context"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/pool"
)

// providerTokenCustodySweepInterval bounds how long a live session keeps
// serving after its provider_id loses its last active token (SPEC-003
// FR-C9.4(f)). Revocation happens outside this process (coordinator-cli
// writes the shared SQLite store), so the coordinator polls instead of
// waiting for a signal. The read is one indexed lookup per distinct live
// provider_id.
const providerTokenCustodySweepInterval = 5 * time.Second

// providerTokenCustodySweepDeadline bounds one sweep's reads. A stalled or
// failed read skips the tick (no closes), like the trust revalidation sweep.
const providerTokenCustodySweepDeadline = 4 * time.Second

func (s *Server) runProviderTokenCustodyLoop() {
	ticker := time.NewTicker(providerTokenCustodySweepInterval)
	defer ticker.Stop()
	for range ticker.C {
		s.runProviderTokenCustodySweep()
	}
}

// tokenBoundAuthState reports whether a session was admitted on a token row:
// a validated bearer, or a token minted for it during admission. Sessions
// admitted without one (no issuer wired, sandbox, bearer-less duplicate) are
// not covered by this sweep.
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
	session    *providerSession
}

// runProviderTokenCustodySweep closes every live token-bound session whose
// provider_id no longer has an active token row. That covers an operator
// revoke (coordinator-cli revoke-token, revoke-and-kick, prune-tokens,
// revoke-bootstrap-identity). A rotation that revokes one row and inserts its
// replacement in the same transaction leaves an active row, so it is not
// closed here.
func (s *Server) runProviderTokenCustodySweep() {
	if s.issuer == nil || s.pool == nil {
		return
	}
	byProvider := make(map[string][]tokenCustodySession)
	for _, provider := range s.pool.Snapshot() {
		if !tokenBoundAuthState(provider.AuthState) {
			continue
		}
		session, ok := s.sessionFor(provider.ProviderID, provider.AssignedID)
		if !ok {
			continue
		}
		byProvider[provider.ProviderID] = append(byProvider[provider.ProviderID], tokenCustodySession{
			providerID: provider.ProviderID,
			assignedID: provider.AssignedID,
			session:    session,
		})
	}
	if len(byProvider) == 0 {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), providerTokenCustodySweepDeadline)
	defer cancel()
	for providerID, sessions := range byProvider {
		active, err := s.issuer.HasActiveTokenForProvider(ctx, providerID)
		if err != nil {
			s.log.Warn().Err(err).Str("provider_id", providerID).Msg("provider token custody check failed; skipping the rest of this sweep")
			return
		}
		if active {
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
	current, ok := s.sessionFor(live.providerID, live.assignedID)
	if !ok || current != live.session {
		return
	}
	s.pool.MarkState(live.providerID, live.assignedID, pool.StateDraining)
	s.log.Warn().
		Str("event", "provider_token_revoked_session_closed").
		Str("provider_id", live.providerID).
		Str("assigned_id", live.assignedID).
		Msg("closing provider session: provider_id has no active token")
	s.closeSession(live.session, CloseInvalidToken, "invalid_token")
}
