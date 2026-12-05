package ws_test

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
	gobwas "github.com/gobwas/ws"
	"github.com/gobwas/ws/wsutil"
)

// SPEC-003 FR-C9.4(e)/(f): a revoked provider_id cannot be re-claimed by a
// tokenless connect, and a revoke closes the provider's live sessions.

func revokedIdentityPolicy() auth.ReferralPolicy {
	return auth.ReferralPolicy{
		RequireForRegistration: true,
		Campaign:               "prebeta_test",
		PolicyVersion:          "v1",
		CurrentKeyID:           "k1",
		HMACKeys:               map[string]string{"k1": strings.Repeat("s", 32)},
		ProviderBaseUses:       1,
	}
}

func seedRevokedIdentityReferral(t *testing.T, store *auth.Store, policy auth.ReferralPolicy, issuerID string) string {
	t.Helper()
	now := time.Now().UTC().Format(time.RFC3339)
	if _, err := store.DB().Exec(`
INSERT INTO referral_issuers (
    issuer_id, code_type, key_id, campaign, provider_id,
    base_capacity, bonus_capacity, created_at, first_serving_at
) VALUES (?, 'S', ?, ?, NULL, 1, 0, ?, ?)`, issuerID, policy.CurrentKeyID, policy.Campaign, now, now); err != nil {
		t.Fatal(err)
	}
	code, err := auth.EncodeReferralCode(policy, auth.ReferralTypeSeed, policy.CurrentKeyID, issuerID)
	if err != nil {
		t.Fatal(err)
	}
	return code
}

// liveBootstrapPosture mirrors the shipped settings this guards: provider
// tokens required, tokenless bootstrap allowed, invites required.
func liveBootstrapPosture(cfg *config.Config) {
	cfg.Providers = nil
	cfg.Auth.RequireProviderTokens = true
	cfg.Auth.AllowTokenlessProvisionalBootstrap = true
}

func openRevokedIdentityStore(t *testing.T) *auth.Store {
	t.Helper()
	store, err := auth.OpenStore(filepath.Join(t.TempDir(), "coordinator.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	return store
}

// issueUsedToken issues a token for providerID and records one use, as a
// provider that has connected before would have.
func issueUsedToken(t *testing.T, store *auth.Store, providerID string) (auth.TokenRecord, string) {
	t.Helper()
	rec, token, err := store.IssueToken(context.Background(), providerID, "owner-host")
	if err != nil {
		t.Fatal(err)
	}
	if err := store.MarkTokenUsed(context.Background(), token); err != nil {
		t.Fatal(err)
	}
	return rec, token
}

type helloResult struct {
	conn        net.Conn
	reader      io.Reader
	ack         providerws.HelloAck
	closeCode   gobwas.StatusCode
	closeReason string
}

func (r helloResult) closed() bool { return r.closeCode != 0 }

// dialHello connects (with a bearer when token != ""), sends hello and reads
// the first server frame: either a hello_ack or a close.
func dialHello(t *testing.T, serverURL, token string, hello map[string]any) helloResult {
	t.Helper()
	dialer := gobwas.Dialer{}
	if token != "" {
		dialer.Header = gobwas.HandshakeHeaderHTTP(http.Header{"Authorization": []string{"Bearer " + token}})
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	conn, br, _, err := dialer.Dial(ctx, wsURL(serverURL))
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	var src io.Reader = conn
	if br != nil {
		src = br
	}
	if err := wsutil.WriteClientText(conn, mustJSON(hello)); err != nil {
		t.Fatalf("write hello: %v", err)
	}
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	frame, err := gobwas.ReadFrame(src)
	if err != nil {
		t.Fatalf("read first frame: %v", err)
	}
	result := helloResult{conn: conn, reader: src}
	if frame.Header.Masked {
		gobwas.Cipher(frame.Payload, frame.Header.Mask, 0)
	}
	switch frame.Header.OpCode {
	case gobwas.OpClose:
		result.closeCode, result.closeReason = gobwas.ParseCloseFrameData(frame.Payload)
	case gobwas.OpText:
		if err := json.Unmarshal(frame.Payload, &result.ack); err != nil || result.ack.Type != "hello_ack" {
			t.Fatalf("first frame is not hello_ack: %s", frame.Payload)
		}
	default:
		t.Fatalf("unexpected first opcode %v", frame.Header.OpCode)
	}
	_ = conn.SetReadDeadline(time.Time{})
	return result
}

func requireInvalidTokenClose(t *testing.T, r helloResult) {
	t.Helper()
	if !r.closed() {
		t.Fatalf("connect admitted (assigned_id=%q token_minted=%v), want close %d invalid_token", r.ack.AssignedID, r.ack.AssignedProviderToken != "", providerws.CloseInvalidToken)
	}
	if r.closeCode != providerws.CloseInvalidToken || r.closeReason != "invalid_token" {
		t.Fatalf("close = %d %q, want %d invalid_token", r.closeCode, r.closeReason, providerws.CloseInvalidToken)
	}
}

func activeTokenCount(t *testing.T, store *auth.Store, providerID string) int {
	t.Helper()
	var n int
	if err := store.DB().QueryRow(`SELECT COUNT(1) FROM provider_tokens WHERE provider_id = ? AND revoked_at IS NULL`, providerID).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

// waitForServerClose reads frames until a close arrives.
func waitForServerClose(t *testing.T, r helloResult) (gobwas.StatusCode, string) {
	t.Helper()
	_ = r.conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	defer func() { _ = r.conn.SetReadDeadline(time.Time{}) }()
	for {
		frame, err := gobwas.ReadFrame(r.reader)
		if err != nil {
			t.Fatalf("waiting for close frame: %v", err)
		}
		if frame.Header.OpCode == gobwas.OpClose {
			return gobwas.ParseCloseFrameData(frame.Payload)
		}
	}
}

func waitUntilNotRoutable(t *testing.T, registry *pool.Registry, providerID, assignedID string) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		p, ok := registry.Resolve(providerID, assignedID)
		if !ok || !p.RoutingEligible() || p.State == pool.StateDraining {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("provider %s/%s still routable after revoke sweep", providerID, assignedID)
}

func TestRevokedProviderIDTokenlessReconnectRefused(t *testing.T) {
	for _, tc := range []struct {
		name   string
		github bool
	}{
		{name: "plain_mint"},
		{name: "github_pair_mint", github: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			store := openRevokedIdentityStore(t)
			policy := revokedIdentityPolicy()
			rec, _ := issueUsedToken(t, store, "revoked-provider")
			if _, err := store.RevokeToken(context.Background(), rec.TokenPrefix); err != nil {
				t.Fatal(err)
			}
			opts := []providerws.Option{providerws.WithReferralPolicy(policy)}
			if tc.github {
				opts = append(opts, providerws.WithGitHubAuthStore(store))
			}
			h := newProviderHarnessWithServerOptions(t, store, opts, func(cfg *config.Config) {
				liveBootstrapPosture(cfg)
				cfg.Auth.GitHubOAuth.Enabled = tc.github
			})
			defer h.HTTP.Close()

			hello := validHello("revoked-provider")
			hello["referral_code"] = seedRevokedIdentityReferral(t, store, policy, "seedintruder")
			requireInvalidTokenClose(t, dialHello(t, h.HTTP.URL, "", hello))
			if n := activeTokenCount(t, store, "revoked-provider"); n != 0 {
				t.Fatalf("active tokens for revoked id = %d, want 0", n)
			}

			// The refused connect did not spend the invite, and a fresh id
			// still self-onboards with it.
			fresh := validHello("fresh-provider")
			fresh["referral_code"] = hello["referral_code"]
			r := dialHello(t, h.HTTP.URL, "", fresh)
			if r.closed() || r.ack.AssignedProviderToken == "" {
				t.Fatalf("fresh id with unused invite not minted: close=%d %q", r.closeCode, r.closeReason)
			}
		})
	}
}

// A connect that holds a valid token for one provider cannot use it to claim
// a different, revoked provider_id.
func TestRevokedProviderIDWrongOwnerBearerRefused(t *testing.T) {
	store := openRevokedIdentityStore(t)
	policy := revokedIdentityPolicy()
	victim, _ := issueUsedToken(t, store, "revoked-provider")
	if _, err := store.RevokeToken(context.Background(), victim.TokenPrefix); err != nil {
		t.Fatal(err)
	}
	_, otherToken, err := store.IssueToken(context.Background(), "other-provider", "other-host")
	if err != nil {
		t.Fatal(err)
	}
	h := newProviderHarnessWithServerOptions(t, store, []providerws.Option{providerws.WithReferralPolicy(policy)}, liveBootstrapPosture)
	defer h.HTTP.Close()

	hello := validHello("revoked-provider")
	hello["referral_code"] = seedRevokedIdentityReferral(t, store, policy, "seedwrongowner")
	r := dialHello(t, h.HTTP.URL, otherToken, hello)
	if !r.closed() {
		t.Fatalf("wrong-owner bearer admitted for revoked id (token_minted=%v)", r.ack.AssignedProviderToken != "")
	}
	if n := activeTokenCount(t, store, "revoked-provider"); n != 0 {
		t.Fatalf("active tokens for revoked id = %d, want 0", n)
	}
	if _, ok := h.Registry.Resolve("revoked-provider", ""); ok {
		t.Fatal("revoked id registered through another provider's bearer")
	}
}

// selfServeOnlyIssuer hides HasRevokedTokenForProvider so the coordinator's
// early read is skipped. What remains is the check inside the mint
// transaction, which is what a revoke landing between the early read and
// the insert would hit.
type selfServeOnlyIssuer struct {
	store *auth.Store
}

func (s selfServeOnlyIssuer) ValidateToken(ctx context.Context, token string) (string, bool, error) {
	return s.store.ValidateToken(ctx, token)
}

func (s selfServeOnlyIssuer) MarkTokenUsed(ctx context.Context, token string) error {
	return s.store.MarkTokenUsed(ctx, token)
}

func (s selfServeOnlyIssuer) ValidateAndMarkTokenUsed(ctx context.Context, token string) (string, bool, error) {
	return s.store.ValidateAndMarkTokenUsed(ctx, token)
}

func (s selfServeOnlyIssuer) IssueToken(ctx context.Context, providerID, providerName string) (auth.TokenRecord, string, error) {
	return s.store.IssueToken(ctx, providerID, providerName)
}

func (s selfServeOnlyIssuer) HasActiveTokenForProvider(ctx context.Context, providerID string) (bool, error) {
	return s.store.HasActiveTokenForProvider(ctx, providerID)
}

func (s selfServeOnlyIssuer) IssueSelfServeToken(ctx context.Context, providerID, providerName, referralCode string, policy auth.ReferralPolicy) (auth.TokenRecord, string, error) {
	return s.store.IssueSelfServeToken(ctx, providerID, providerName, referralCode, policy)
}

func TestRevokedProviderIDRefusedInsideMintTransaction(t *testing.T) {
	for _, tc := range []struct {
		name   string
		github bool
	}{
		{name: "plain_mint"},
		{name: "github_pair_mint", github: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			store := openRevokedIdentityStore(t)
			policy := revokedIdentityPolicy()
			rec, _ := issueUsedToken(t, store, "revoked-provider")
			if _, err := store.RevokeToken(context.Background(), rec.TokenPrefix); err != nil {
				t.Fatal(err)
			}
			opts := []providerws.Option{providerws.WithReferralPolicy(policy)}
			if tc.github {
				opts = append(opts, providerws.WithGitHubAuthStore(store))
			}
			h := newProviderHarnessWithServerOptions(t, selfServeOnlyIssuer{store: store}, opts, func(cfg *config.Config) {
				liveBootstrapPosture(cfg)
				cfg.Auth.GitHubOAuth.Enabled = tc.github
			})
			defer h.HTTP.Close()

			hello := validHello("revoked-provider")
			hello["referral_code"] = seedRevokedIdentityReferral(t, store, policy, "seedtx")
			requireInvalidTokenClose(t, dialHello(t, h.HTTP.URL, "", hello))
			if n := activeTokenCount(t, store, "revoked-provider"); n != 0 {
				t.Fatalf("active tokens for revoked id = %d, want 0", n)
			}
		})
	}
}

// Many tokenless connects for a revoked id at once: none is admitted and no
// token row is created.
func TestRevokedProviderIDConcurrentTokenlessConnectsRefused(t *testing.T) {
	store := openRevokedIdentityStore(t)
	policy := revokedIdentityPolicy()
	rec, _ := issueUsedToken(t, store, "revoked-provider")
	if _, err := store.RevokeToken(context.Background(), rec.TokenPrefix); err != nil {
		t.Fatal(err)
	}
	h := newProviderHarnessWithServerOptions(t, store, []providerws.Option{providerws.WithReferralPolicy(policy)}, liveBootstrapPosture)
	defer h.HTTP.Close()

	const n = 8
	codes := make([]string, n)
	for i := range codes {
		codes[i] = seedRevokedIdentityReferral(t, store, policy, "seedrace"+string(rune('a'+i)))
	}
	results := make([]helloResult, n)
	var wg sync.WaitGroup
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			hello := validHello("revoked-provider")
			hello["referral_code"] = codes[i]
			results[i] = dialHello(t, h.HTTP.URL, "", hello)
		}(i)
	}
	wg.Wait()
	for i, r := range results {
		if !r.closed() {
			t.Fatalf("concurrent connect %d admitted (token_minted=%v)", i, r.ack.AssignedProviderToken != "")
		}
	}
	if got := activeTokenCount(t, store, "revoked-provider"); got != 0 {
		t.Fatalf("active tokens for revoked id = %d, want 0", got)
	}
}

// Operator recovery: issue-token for the revoked id gives the owner a token
// that is admitted and routable; the tokenless path stays closed.
func TestRevokedProviderIDOperatorRecovery(t *testing.T) {
	store := openRevokedIdentityStore(t)
	policy := revokedIdentityPolicy()
	rec, _ := issueUsedToken(t, store, "revoked-provider")
	if _, err := store.RevokeToken(context.Background(), rec.TokenPrefix); err != nil {
		t.Fatal(err)
	}
	_, recovered, err := store.MintScopedProviderToken(context.Background(), "revoked-provider", "owner-host", auth.TokenScopeProviderFull)
	if err != nil {
		t.Fatalf("operator issue-token after revoke: %v", err)
	}
	h := newProviderHarnessWithServerOptions(t, store, []providerws.Option{providerws.WithReferralPolicy(policy)}, liveBootstrapPosture)
	defer h.HTTP.Close()

	r := dialHello(t, h.HTTP.URL, recovered, validHello("revoked-provider"))
	if r.closed() {
		t.Fatalf("recovered owner refused: %d %q", r.closeCode, r.closeReason)
	}
	p, ok := h.Registry.Resolve("revoked-provider", r.ack.AssignedID)
	if !ok || p.AuthState != pool.AuthBearerValidated {
		t.Fatalf("recovered session registered=%v auth_state=%q, want bearer_validated", ok, p.AuthState)
	}

	// The sweep leaves the recovered session alone: an active token exists.
	h.Provider.RunProviderTokenCustodySweepForTest()
	time.Sleep(100 * time.Millisecond)
	if p, ok := h.Registry.Resolve("revoked-provider", r.ack.AssignedID); !ok || p.State == pool.StateDraining {
		t.Fatalf("recovered session closed by sweep: registered=%v state=%q", ok, p.State)
	}
}

func TestRevokeClosesLiveProviderSessions(t *testing.T) {
	for _, tc := range []struct {
		name      string
		selfMint  bool
		wantState pool.AuthState
	}{
		{name: "bearer_validated", wantState: pool.AuthBearerValidated},
		{name: "self_minted", selfMint: true, wantState: pool.AuthSelfMinted},
	} {
		t.Run(tc.name, func(t *testing.T) {
			store := openRevokedIdentityStore(t)
			h := newProviderHarnessWithServerOptions(t, store, nil, liveBootstrapPosture)
			defer h.HTTP.Close()

			var target helloResult
			if tc.selfMint {
				target = dialHello(t, h.HTTP.URL, "", validHello("target-provider"))
			} else {
				_, token, err := store.IssueToken(context.Background(), "target-provider", "owner-host")
				if err != nil {
					t.Fatal(err)
				}
				target = dialHello(t, h.HTTP.URL, token, validHello("target-provider"))
			}
			if target.closed() {
				t.Fatalf("target connect refused: %d %q", target.closeCode, target.closeReason)
			}
			_, bystanderToken, err := store.IssueToken(context.Background(), "bystander-provider", "bystander-host")
			if err != nil {
				t.Fatal(err)
			}
			bystander := dialHello(t, h.HTTP.URL, bystanderToken, validHello("bystander-provider"))
			if bystander.closed() {
				t.Fatalf("bystander connect refused: %d %q", bystander.closeCode, bystander.closeReason)
			}
			p, ok := h.Registry.Resolve("target-provider", target.ack.AssignedID)
			if !ok || p.AuthState != tc.wantState {
				t.Fatalf("target registered=%v auth_state=%q, want %q", ok, p.AuthState, tc.wantState)
			}

			// Before any revoke the sweep is a no-op.
			h.Provider.RunProviderTokenCustodySweepForTest()
			if p, ok := h.Registry.Resolve("target-provider", target.ack.AssignedID); !ok || p.State == pool.StateDraining {
				t.Fatalf("sweep closed a session that still has an active token")
			}

			records, err := store.ListTokens(context.Background())
			if err != nil {
				t.Fatal(err)
			}
			revoked := false
			for _, rec := range records {
				if rec.ProviderID == "target-provider" && !rec.RevokedAt.Valid {
					if _, err := store.RevokeToken(context.Background(), rec.TokenPrefix); err != nil {
						t.Fatal(err)
					}
					revoked = true
				}
			}
			if !revoked {
				t.Fatal("no active target token to revoke")
			}

			h.Provider.RunProviderTokenCustodySweepForTest()
			code, reason := waitForServerClose(t, target)
			if code != providerws.CloseInvalidToken || reason != "invalid_token" {
				t.Fatalf("revoked session close = %d %q, want %d invalid_token", code, reason, providerws.CloseInvalidToken)
			}
			waitUntilNotRoutable(t, h.Registry, "target-provider", target.ack.AssignedID)

			if p, ok := h.Registry.Resolve("bystander-provider", bystander.ack.AssignedID); !ok || p.State == pool.StateDraining {
				t.Fatalf("bystander session affected by another provider's revoke: registered=%v state=%q", ok, p.State)
			}

			// The revoked provider cannot come straight back tokenless.
			requireInvalidTokenClose(t, dialHello(t, h.HTTP.URL, "", validHello("target-provider")))
		})
	}
}

// Revoke T1 and issue T2 for the same provider_id before the sweep runs: the
// session still on T1 is closed, and a session on T2 is kept.
func TestRevokeThenReissueClosesSessionOnRevokedToken(t *testing.T) {
	store := openRevokedIdentityStore(t)
	h := newProviderHarnessWithServerOptions(t, store, nil, liveBootstrapPosture)
	defer h.HTTP.Close()

	rec1, tok1 := issueUsedToken(t, store, "reissued-provider")
	old := dialHello(t, h.HTTP.URL, tok1, validHello("reissued-provider"))
	if old.closed() {
		t.Fatalf("T1 connect refused: %d %q", old.closeCode, old.closeReason)
	}
	if _, err := store.RevokeToken(context.Background(), rec1.TokenPrefix); err != nil {
		t.Fatal(err)
	}
	if _, _, err := store.MintScopedProviderToken(context.Background(), "reissued-provider", "owner-host", auth.TokenScopeProviderFull); err != nil {
		t.Fatalf("operator issue-token: %v", err)
	}

	h.Provider.RunProviderTokenCustodySweepForTest()
	code, reason := waitForServerClose(t, old)
	if code != providerws.CloseInvalidToken || reason != "invalid_token" {
		t.Fatalf("T1 session close = %d %q, want %d invalid_token", code, reason, providerws.CloseInvalidToken)
	}
	waitUntilNotRoutable(t, h.Registry, "reissued-provider", old.ack.AssignedID)
}

// A rotation that revokes the session's own token also closes that session
// (one reconnect with the new token); the provider's new token still admits.
func TestAppTrackRotationClosesSessionOnRotatedOutToken(t *testing.T) {
	store := openRevokedIdentityStore(t)
	h := newProviderHarnessWithServerOptions(t, store, nil, liveBootstrapPosture)
	defer h.HTTP.Close()

	const providerID = "p_rotatingprovider"
	first, err := store.MintProviderTokenAppTrack(context.Background(), providerID, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	live := dialHello(t, h.HTTP.URL, first, validHello(providerID))
	if live.closed() {
		t.Fatalf("first connect refused: %d %q", live.closeCode, live.closeReason)
	}
	second, err := store.MintProviderTokenAppTrack(context.Background(), providerID, &first, nil)
	if err != nil {
		t.Fatalf("rotation: %v", err)
	}
	h.Provider.RunProviderTokenCustodySweepForTest()
	code, reason := waitForServerClose(t, live)
	if code != providerws.CloseInvalidToken || reason != "invalid_token" {
		t.Fatalf("rotated-out session close = %d %q", code, reason)
	}
	next := dialHello(t, h.HTTP.URL, second, validHello(providerID))
	if next.closed() {
		t.Fatalf("rotated token refused: %d %q", next.closeCode, next.closeReason)
	}
	h.Provider.RunProviderTokenCustodySweepForTest()
	time.Sleep(100 * time.Millisecond)
	if p, ok := h.Registry.Resolve(providerID, next.ack.AssignedID); !ok || p.State == pool.StateDraining {
		t.Fatalf("session on the new token closed: registered=%v state=%q", ok, p.State)
	}
}
