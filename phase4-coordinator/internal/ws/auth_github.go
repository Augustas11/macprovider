package ws

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/auth"
	mpgithub "github.com/augstar/macprovider-coordinator/internal/github"
	"github.com/augstar/macprovider-coordinator/internal/onboarding"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/session"
)

type githubOAuthClient interface {
	ExchangeCode(context.Context, string, string, string, string) (string, error)
	User(context.Context, string) (mpgithub.User, error)
}

var pairOTQueryPattern = regexp.MustCompile(`^[A-Za-z0-9_-]{1,256}$`)
var oauthBrowserNoncePattern = regexp.MustCompile(`^[0-9a-f]{64}$`)

// oauthBrowserCookie holds a random nonce set when a sign-in starts. Only the
// browser that started the sign-in can finish it: the callback must present
// the same nonce (SPEC-014).
const oauthBrowserCookie = "__Host-mp_oauth"

var returnToPattern = regexp.MustCompile(`^/[A-Za-z0-9._~\-/?=&%:]*$`)

func (s *Server) handleGitHubStart(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if s.authStore == nil {
		writeAuthError(w, http.StatusInternalServerError, "oauth_not_configured")
		return
	}
	q, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil {
		writeAuthError(w, http.StatusBadRequest, "bad_request")
		return
	}
	pairValues, hasPair := q["pair_ot"]
	if len(pairValues) > 1 {
		writeAuthError(w, http.StatusBadRequest, "bad_request")
		return
	}
	var pending *string
	if hasPair {
		value := pairValues[0]
		if !pairOTQueryPattern.MatchString(value) {
			writeAuthError(w, http.StatusBadRequest, "bad_request")
			return
		}
		pending = &value
	}
	state, err := randomState()
	if err != nil {
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	// One nonce per browser: a second start in the same browser keeps it, so
	// two sign-in tabs both finish. The callback leaves the cookie to expire.
	nonce := oauthBrowserNonce(r)
	if nonce == "" {
		if nonce, err = randomState(); err != nil {
			writeAuthError(w, http.StatusInternalServerError, "internal_error")
			return
		}
	}
	returnTo := normalizeReturnTo(q.Get("return_to"))
	originHash := s.oauthStateOriginHash(r)
	if err := s.authStore.CreateOAuthStateForBrowser(r.Context(), state, returnTo, pending, originHash, s.oauthBrowserHash(nonce), s.now()); err != nil {
		if errors.Is(err, auth.ErrOAuthStateRateLimited) {
			writeAuthError(w, http.StatusTooManyRequests, "rate_limited")
			return
		}
		s.log.Warn().Err(err).Msg("oauth state create failed")
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	setOAuthBrowserCookie(w, nonce)
	w.Header().Set("Referrer-Policy", "no-referrer")
	selectAccount := q.Get("select_account") == "1"
	http.Redirect(w, r, mpgithub.AuthorizeURLWithPrompt(s.cfg.Auth.GitHubOAuth.ClientID, s.cfg.Auth.GitHubOAuth.RedirectURI, state, selectAccount), http.StatusFound)
}

func (s *Server) handleGitHubCallback(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if s.authStore == nil {
		writeAuthError(w, http.StatusInternalServerError, "oauth_not_configured")
		return
	}
	state := strings.TrimSpace(r.URL.Query().Get("state"))
	code := strings.TrimSpace(r.URL.Query().Get("code"))
	if state == "" || code == "" {
		writeAuthError(w, http.StatusBadRequest, "state_invalid")
		return
	}
	nonce := oauthBrowserNonce(r)
	if nonce == "" {
		writeAuthError(w, http.StatusBadRequest, "state_invalid")
		return
	}
	// The nonce binds the state to the browser. The origin hash only limits
	// outstanding starts: a client whose address changes mid sign-in still
	// finishes.
	consumed, ok, err := s.authStore.ConsumeOAuthStateForBrowser(r.Context(), state, "", s.oauthBrowserHash(nonce), s.now())
	if err != nil {
		s.log.Warn().Err(err).Msg("oauth state consume failed")
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	if !ok {
		writeAuthError(w, http.StatusBadRequest, "state_invalid")
		return
	}
	client := s.githubOAuth
	if client == nil {
		client = mpgithub.Client{}
	}
	accessToken, err := client.ExchangeCode(r.Context(), s.cfg.Auth.GitHubOAuth.ClientID, s.cfg.Auth.GitHubOAuth.ClientSecret, s.cfg.Auth.GitHubOAuth.RedirectURI, code)
	if err != nil {
		s.log.Warn().Err(err).Msg("github token exchange failed")
		writeAuthError(w, http.StatusBadGateway, "github_token_exchange_failed")
		return
	}
	user, err := client.User(r.Context(), accessToken)
	if err != nil {
		s.log.Warn().Err(err).Msg("github user lookup failed")
		writeAuthError(w, http.StatusBadGateway, "github_user_lookup_failed")
		return
	}
	now := s.now()
	if err := s.authStore.UpsertGitHubIdentity(r.Context(), user.ID, user.Login, now); err != nil {
		s.log.Warn().Err(err).Msg("github identity upsert failed")
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	sessionID, err := s.authStore.CreateMPSession(r.Context(), user.ID, consumed.PendingPairOT, now)
	if err != nil {
		s.log.Warn().Err(err).Msg("mp_session create failed")
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	// Login rotates the session (SPEC-014 v0.11): any session the browser
	// already carried, under either cookie name, is revoked.
	s.revokeRequestSessions(r)
	s.clearLegacySessionCookie(w, r)
	session.SetCookie(w, sessionID)
	http.Redirect(w, r, consumed.ReturnTo, http.StatusFound)
}

func (s *Server) oauthStateOriginHash(r *http.Request) string {
	secret := strings.TrimSpace(s.cfg.Auth.OperatorKey)
	if secret == "" {
		secret = strings.TrimSpace(s.cfg.Auth.GitHubOAuth.ClientSecret)
	}
	if secret == "" {
		return ""
	}
	ipHash := sha256.Sum256([]byte(s.oauthStateClientIP(r)))
	uaHash := sha256.Sum256([]byte(r.UserAgent()))
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write(ipHash[:])
	_, _ = mac.Write(uaHash[:])
	return hex.EncodeToString(mac.Sum(nil))
}

// oauthBrowserHash binds a state to the browser nonce. The nonce is secret to
// that browser, so the stored hash names it without revealing it.
func (s *Server) oauthBrowserHash(nonce string) string {
	secret := strings.TrimSpace(s.cfg.Auth.OperatorKey)
	if secret == "" {
		secret = strings.TrimSpace(s.cfg.Auth.GitHubOAuth.ClientSecret)
	}
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write([]byte("oauth-browser-v1\x00"))
	_, _ = mac.Write([]byte(nonce))
	return hex.EncodeToString(mac.Sum(nil))
}

func oauthBrowserNonce(r *http.Request) string {
	cookie, err := r.Cookie(oauthBrowserCookie)
	if err != nil || !oauthBrowserNoncePattern.MatchString(cookie.Value) {
		return ""
	}
	return cookie.Value
}

// The cookie lives as long as a state (10 minutes). SameSite=Lax still sends
// it on GitHub's top-level redirect back to the callback.
func setOAuthBrowserCookie(w http.ResponseWriter, nonce string) {
	w.Header().Add("Set-Cookie", oauthBrowserCookie+"="+nonce+"; HttpOnly; Secure; SameSite=Lax; Path=/; Max-Age=600")
}

// crossSiteRequest reports a browser request from another site or origin. A
// bind or logout must come from the portal page itself; clients that send no
// Sec-Fetch-Site (non-browser callers) are not affected.
func crossSiteRequest(r *http.Request) bool {
	sfs := strings.ToLower(strings.TrimSpace(r.Header.Get("Sec-Fetch-Site")))
	return sfs != "" && sfs != "same-origin"
}

func (s *Server) handleAuthMeProviders(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	sess, ok := s.authenticateMPSession(w, r)
	if !ok {
		return
	}
	providers, err := s.authStore.ListOwnedProviders(r.Context(), sess.GitHubUserID)
	if err != nil {
		s.log.Warn().Err(err).Msg("owned providers list failed")
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	type ownedProviderView struct {
		ProviderID         string                  `json:"provider_id"`
		ClaimedAt          string                  `json:"claimed_at"`
		LastSeenAt         string                  `json:"last_seen_at"`
		TokenScope         string                  `json:"token_scope,omitempty"`
		VerificationTier   string                  `json:"verification_tier,omitempty"`
		ProbedCapabilities []pool.ProbedCapability `json:"probed_capabilities,omitempty"`
		ModelID            string                  `json:"model_id,omitempty"`
		State              pool.State              `json:"state,omitempty"`
	}
	liveByID := map[string]pool.Provider{}
	for _, p := range s.pool.Snapshot() {
		liveByID[p.ProviderID] = p
	}
	views := make([]ownedProviderView, 0, len(providers))
	for _, owned := range providers {
		v := ownedProviderView{
			ProviderID: owned.ProviderID,
			ClaimedAt:  owned.ClaimedAt,
			LastSeenAt: owned.LastSeenAt,
			TokenScope: owned.TokenScope,
		}
		if live, found := liveByID[owned.ProviderID]; found {
			if v.LastSeenAt == "" {
				v.LastSeenAt = live.LastActivityAt.UTC().Format(time.RFC3339)
			}
			v.VerificationTier = pool.NormalizeVerificationTier(live.VerificationTier)
			v.ProbedCapabilities = live.ProbedCapabilities
			v.ModelID = live.ModelID
			v.State = live.State
		}
		views = append(views, v)
	}
	// The portal shows the signed-in account, and the Mac a pending claim
	// would link, before it links one.
	body := map[string]any{"providers": views, "github_login": sess.GitHubLogin}
	if sess.PendingPairOT.Valid {
		pendingProvider, ok, err := s.authStore.PairOTProvider(r.Context(), sess.PendingPairOT.String, s.now())
		if err != nil {
			s.log.Warn().Err(err).Msg("pending pair_ot lookup failed")
			writeAuthError(w, http.StatusInternalServerError, "internal_error")
			return
		}
		if ok {
			body["pending_provider_id"] = pendingProvider
		}
	}
	writeJSON(w, http.StatusOK, body)
}

func (s *Server) handleAuthMeProvidersBind(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if s.authStore == nil {
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	if crossSiteRequest(r) {
		writeAuthError(w, http.StatusForbidden, "forbidden")
		return
	}
	sess, ok := s.authenticateMPSession(w, r)
	if !ok {
		return
	}
	bodyProvided := false
	bodyPairOT := ""
	if r.Body != nil {
		var raw map[string]json.RawMessage
		dec := json.NewDecoder(r.Body)
		if err := dec.Decode(&raw); err != nil && !errors.Is(err, http.ErrBodyNotAllowed) {
			writeAuthError(w, http.StatusBadRequest, "bad_request")
			return
		}
		if raw == nil {
			writeAuthError(w, http.StatusBadRequest, "bad_request")
			return
		}
		var trailing json.RawMessage
		if err := dec.Decode(&trailing); err != io.EOF {
			writeAuthError(w, http.StatusBadRequest, "bad_request")
			return
		}
		for key := range raw {
			if key != "pair_ot" {
				writeAuthError(w, http.StatusBadRequest, "bad_request")
				return
			}
		}
		if rawPairOT, ok := raw["pair_ot"]; ok {
			var decoded string
			if err := json.Unmarshal(rawPairOT, &decoded); err != nil || strings.TrimSpace(decoded) == "" {
				writeAuthError(w, http.StatusBadRequest, "bad_request")
				return
			}
			bodyProvided = true
			bodyPairOT = strings.TrimSpace(decoded)
		}
	}
	pairOT := bodyPairOT
	if !bodyProvided {
		var err error
		pairOT, err = s.authStore.ConsumePendingPairOT(r.Context(), sess.ID, s.now())
		if err != nil {
			if errors.Is(err, auth.ErrPendingPairOTMissing) {
				writeAuthError(w, http.StatusBadRequest, "bad_request")
				return
			}
			s.log.Warn().Err(err).Msg("pending pair_ot consume failed")
			writeAuthError(w, http.StatusInternalServerError, "internal_error")
			return
		}
	}
	result, err := s.authStore.BindPairOT(r.Context(), sess.ID, pairOT, s.now(), func(result auth.BindResult) error {
		return s.pushOwnershipBound(result.ProviderID, result.GitHubLogin)
	})
	switch {
	case err == nil:
	case errors.Is(err, auth.ErrSessionInvalid):
		session.ClearCookie(w)
		writeAuthError(w, http.StatusUnauthorized, "session_invalid")
		return
	case errors.Is(err, auth.ErrPendingPairOTMissing):
		writeAuthError(w, http.StatusBadRequest, "bad_request")
		return
	case errors.Is(err, auth.ErrPairOTInvalid):
		writeAuthError(w, http.StatusGone, "pair_ot_invalid")
		return
	case errors.Is(err, auth.ErrPairOTAlreadyOwned):
		writeAuthError(w, http.StatusConflict, "already_owned")
		return
	default:
		s.log.Warn().Err(err).Msg("pair_ot bind failed")
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	// A successful bind raises the session's privilege, so it rotates
	// (SPEC-014 v0.11). The bind is committed either way; a failed rotation
	// revokes the old session and the browser signs in again.
	if newID, err := s.authStore.RotateMPSession(r.Context(), sess.ID, s.now()); err != nil {
		s.log.Warn().Err(err).Msg("mp_session rotate after bind failed")
		_ = s.authStore.DeleteMPSession(r.Context(), sess.ID)
		session.ClearCookie(w)
	} else {
		session.SetCookie(w, newID)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"provider_id":  result.ProviderID,
		"github_login": result.GitHubLogin,
		"claimed_at":   result.ClaimedAt,
	})
}

func (s *Server) handleAuthLogout(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if crossSiteRequest(r) {
		writeAuthError(w, http.StatusForbidden, "forbidden")
		return
	}
	// keep_claim=1 hands an unused claim the session was about to link back
	// to the portal page, which keeps it in memory and passes it to the next
	// sign-in, so switching GitHub accounts does not lose the claim.
	keptClaim := ""
	if r.URL.Query().Get("keep_claim") == "1" {
		keptClaim = s.pendingClaimForLogout(r)
	}
	s.revokeRequestSessions(r)
	session.ClearCookie(w)
	s.clearLegacySessionCookie(w, r)
	if keptClaim != "" {
		w.Header().Set("Cache-Control", "no-store")
		writeJSON(w, http.StatusOK, map[string]string{"pair_ot": keptClaim})
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// pendingClaimForLogout is the unused, unexpired claim the request's session
// carries, or "".
func (s *Server) pendingClaimForLogout(r *http.Request) string {
	if s.authStore == nil {
		return ""
	}
	cookie, err := r.Cookie(session.Name)
	if err != nil || cookie.Value == "" {
		return ""
	}
	now := s.now()
	sess, ok, err := s.authStore.LoadMPSession(r.Context(), cookie.Value, now)
	if err != nil || !ok || !sess.PendingPairOT.Valid {
		return ""
	}
	if _, ok, err := s.authStore.PairOTProvider(r.Context(), sess.PendingPairOT.String, now); err != nil || !ok {
		return ""
	}
	return sess.PendingPairOT.String
}

func (s *Server) handleInstallPairRefresh(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	providerID, ok, err := s.providerIDFromBearer(r.Context(), r)
	if err != nil {
		s.log.Warn().Err(err).Msg("pair refresh token validation failed")
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	if !ok {
		if err := s.logPairMint(r, "unknown", http.StatusUnauthorized); err != nil {
			s.log.Warn().Err(err).Msg("pair refresh unauthenticated log failed")
			writeAuthError(w, http.StatusInternalServerError, "internal_error")
			return
		}
		writeAuthError(w, http.StatusUnauthorized, "unauthenticated")
		return
	}
	now := s.now()
	result, err := s.authStore.MintPairOTRefresh(r.Context(), providerID, remoteIP(r), r.UserAgent(), now)
	if err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("pair refresh mint failed")
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	if result.RateLimited {
		w.Header().Set("Retry-After", fmt.Sprintf("%d", result.RetryAfter))
		writeAuthError(w, http.StatusTooManyRequests, "rate_limited")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"pair_ot":    result.Mint.PairOT,
		"claim_url":  s.claimURL(result.Mint.PairOT),
		"expires_in": 600,
	})
}

// AuthorizeProviderSessionRead authorizes a provider-scoped portal read by
// the MP session cookie (#1880): the session must be valid (401
// session_invalid otherwise, as /v1/auth/me/providers answers) and its GitHub
// user must own providerID in the ownership-claim table that
// /v1/auth/me/providers lists (403 forbidden otherwise).
func (s *Server) AuthorizeProviderSessionRead(w http.ResponseWriter, r *http.Request, providerID string) bool {
	sess, ok := s.authenticateMPSession(w, r)
	if !ok {
		return false
	}
	owned, err := s.authStore.ListOwnedProviders(r.Context(), sess.GitHubUserID)
	if err != nil {
		s.log.Warn().Err(err).Msg("owned providers lookup failed")
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return false
	}
	for _, p := range owned {
		if p.ProviderID == providerID {
			return true
		}
	}
	writeAuthError(w, http.StatusForbidden, "forbidden")
	return false
}

func (s *Server) authenticateMPSession(w http.ResponseWriter, r *http.Request) (auth.MPSession, bool) {
	if s.authStore == nil {
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return auth.MPSession{}, false
	}
	// The legacy mp_session cookie never authenticates (SPEC-014 v0.11).
	s.clearLegacySessionCookie(w, r)
	cookie, err := r.Cookie(session.Name)
	if err != nil || cookie.Value == "" {
		session.ClearCookie(w)
		writeAuthError(w, http.StatusUnauthorized, "session_invalid")
		return auth.MPSession{}, false
	}
	now := s.now()
	sess, ok, err := s.authStore.LoadMPSession(r.Context(), cookie.Value, now)
	if err != nil {
		s.log.Warn().Err(err).Msg("mp_session load failed")
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return auth.MPSession{}, false
	}
	if !ok {
		session.ClearCookie(w)
		writeAuthError(w, http.StatusUnauthorized, "session_invalid")
		return auth.MPSession{}, false
	}
	reissue := session.NeedsReissue(sess.LastSetCookieAt, now)
	if err := s.authStore.TouchMPSession(r.Context(), sess.ID, now, reissue); err != nil {
		s.log.Warn().Err(err).Msg("mp_session touch failed")
		writeAuthError(w, http.StatusInternalServerError, "internal_error")
		return auth.MPSession{}, false
	}
	if reissue {
		session.SetCookie(w, sess.ID)
	}
	return sess, true
}

// revokeRequestSessions deletes the server-side sessions named by the
// request's current and legacy cookies, best effort.
func (s *Server) revokeRequestSessions(r *http.Request) {
	if s.authStore == nil {
		return
	}
	for _, name := range []string{session.Name, session.LegacyName} {
		if cookie, err := r.Cookie(name); err == nil && cookie.Value != "" {
			if err := s.authStore.DeleteMPSession(r.Context(), cookie.Value); err != nil {
				s.log.Warn().Err(err).Msg("mp_session revoke failed")
			}
		}
	}
}

// clearLegacySessionCookie expires a legacy mp_session cookie the request
// still carries. The configured cookie domain is used only here, to expire a
// legacy cookie that was once set with it; the current cookie never has one.
func (s *Server) clearLegacySessionCookie(w http.ResponseWriter, r *http.Request) {
	if session.HasLegacyCookie(r) {
		session.ClearLegacyCookie(w, s.cfg.Auth.GitHubOAuth.SessionCookieDomain)
	}
}

func (s *Server) providerIDFromBearer(ctx context.Context, r *http.Request) (string, bool, error) {
	authz := strings.TrimSpace(r.Header.Get("Authorization"))
	token, ok := strings.CutPrefix(authz, "Bearer ")
	if !ok || strings.TrimSpace(token) == "" || s.authStore == nil {
		return "", false, nil
	}
	return s.authStore.ValidateToken(ctx, strings.TrimSpace(token))
}

func (s *Server) logPairMint(r *http.Request, providerID string, outcome int) error {
	if s.authStore == nil {
		return nil
	}
	return s.authStore.LogPairOTMint(r.Context(), providerID, remoteIP(r), r.UserAgent(), outcome, s.now())
}

func (s *Server) pushOwnershipBound(providerID, githubLogin string) error {
	event := OwnershipEvent{Type: "ownership_event", ProviderID: providerID, GitHubLogin: githubLogin, Event: "bound"}
	payload, err := json.Marshal(event)
	if err != nil {
		return err
	}
	for _, p := range s.pool.Snapshot() {
		if p.ProviderID != providerID {
			continue
		}
		if sess, ok := s.sessionFor(p.ProviderID, p.AssignedID); ok {
			if err := sess.send(payload); err != nil {
				return err
			}
		}
	}
	return nil
}

func (s *Server) claimURL(pairOT string) string {
	base := strings.TrimRight(s.cfg.Auth.GitHubOAuth.PortalBaseURL, "/")
	return base + "/claim?ot=" + url.QueryEscape(pairOT)
}

func writeAuthError(w http.ResponseWriter, status int, code string) {
	writeJSON(w, status, map[string]string{"error": code})
}

func normalizeReturnTo(v string) string {
	if v == "" {
		return "/"
	}
	if !validReturnTo(v) {
		return "/"
	}
	decodedOnce, err := url.QueryUnescape(v)
	if err != nil || !validReturnTo(decodedOnce) {
		return "/"
	}
	return v
}

func validReturnTo(v string) bool {
	return v != "" &&
		strings.HasPrefix(v, "/") &&
		!strings.HasPrefix(v, "//") &&
		!strings.HasPrefix(v, `/\`) &&
		!strings.Contains(v, `\`) &&
		returnToPattern.MatchString(v)
}

func randomState() (string, error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(raw[:]), nil
}

func remoteIP(r *http.Request) string {
	for _, header := range []string{"X-Real-IP", "X-Forwarded-For"} {
		v := strings.TrimSpace(r.Header.Get(header))
		if v == "" {
			continue
		}
		if header == "X-Forwarded-For" {
			v = strings.TrimSpace(strings.Split(v, ",")[0])
		}
		if ip := net.ParseIP(v); ip != nil {
			return ip.String()
		}
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err == nil {
		return host
	}
	return r.RemoteAddr
}

// oauthStateClientIP is the client address the outstanding-state cap is
// keyed on: the forwarded client address when the peer is a trusted proxy
// (proxy.trusted_proxies), else the peer itself. Behind the portal's proxy
// the peer alone is the same for everyone, so one shared User-Agent could
// use up every client's starts.
func (s *Server) oauthStateClientIP(r *http.Request) string {
	trusted, err := s.cfg.TrustedProxyPrefixes()
	if err != nil {
		trusted = nil
	}
	return onboarding.ClientIP(r, trusted)
}

func (s *Server) redactedRequestLogMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.log.Info().
			Str("method", r.Method).
			Str("path", redactTokenQuery(r.URL)).
			Msg("provider http request")
		next.ServeHTTP(w, r)
	})
}

func redactTokenQuery(u *url.URL) string {
	return redactTokenQueryDepth(u, 0)
}

func redactTokenQueryDepth(u *url.URL, depth int) string {
	if u == nil {
		return ""
	}
	clone := *u
	if clone.RawQuery != "" {
		if _, err := url.ParseQuery(clone.RawQuery); err != nil {
			clone.RawQuery = "redacted=1"
			return clone.RequestURI()
		}
	}
	values := clone.Query()
	changed := false
	for _, key := range []string{"ot", "pair_ot", "code", "state"} {
		current, ok := values[key]
		if !ok {
			continue
		}
		for i := range current {
			current[i] = "REDACTED"
		}
		values[key] = current
		changed = true
	}
	if depth < 2 {
		if current, ok := values["return_to"]; ok {
			for i, v := range current {
				nested, err := url.Parse(v)
				if err != nil || nested.RawQuery == "" {
					continue
				}
				current[i] = redactTokenQueryDepth(nested, depth+1)
				changed = true
			}
			values["return_to"] = current
		}
	}
	if changed {
		clone.RawQuery = values.Encode()
	}
	return clone.RequestURI()
}
