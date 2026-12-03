package onboarding

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/appattest/appattesttest"
)

type fakeAppAttestRecorder struct {
	fakeStatsDB
	mu         sync.Mutex
	configured bool
	byProvider map[string][]byte
	publicKeys map[string][]byte
	ownerByKey map[string]string
	recordErr  error
}

func (f *fakeAppAttestRecorder) AppAttestRecorderConfigured() bool { return f.configured }

func (f *fakeAppAttestRecorder) RecordedAppAttestKey(_ context.Context, providerID string) (RecordedAppAttestKey, bool, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	keyID, ok := f.byProvider[providerID]
	if !ok {
		return RecordedAppAttestKey{}, false, nil
	}
	return RecordedAppAttestKey{KeyID: append([]byte(nil), keyID...), PublicKey: append([]byte(nil), f.publicKeys[providerID]...)}, true, nil
}

func (f *fakeAppAttestRecorder) RecordAppAttestVerification(_ context.Context, providerID string, keyID, publicKey []byte) (AppAttestRecordOutcome, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.recordErr != nil {
		return 0, f.recordErr
	}
	if f.ownerByKey == nil {
		f.ownerByKey = map[string]string{}
	}
	if owner, exists := f.ownerByKey[string(keyID)]; exists {
		if owner == providerID {
			return AppAttestAlreadyRecorded, nil
		}
		return AppAttestKeyReused, nil
	}
	f.ownerByKey[string(keyID)] = providerID
	f.byProvider[providerID] = append([]byte(nil), keyID...)
	if f.publicKeys == nil {
		f.publicKeys = map[string][]byte{}
	}
	f.publicKeys[providerID] = append([]byte(nil), publicKey...)
	return AppAttestRecorded, nil
}

// tokenAuthStore maps bearer tokens to provider ids.
type tokenAuthStore struct {
	fakeAuthStore
	tokens map[string]string
}

func (s *tokenAuthStore) ValidateToken(_ context.Context, token string) (string, bool, error) {
	id, ok := s.tokens[token]
	return id, ok, nil
}

type appAttestHarness struct {
	t        *testing.T
	handler  *Handler
	recorder *fakeAppAttestRecorder
	fixture  *appattesttest.Fixture
	now      time.Time
}

const testAppAttestTeam = "TEAM123456"

func newAppAttestHarness(t *testing.T) *appAttestHarness {
	t.Helper()
	h := &appAttestHarness{t: t, now: time.Now().UTC()}
	fixture, err := appattesttest.NewFixtureAt(h.now)
	if err != nil {
		t.Fatal(err)
	}
	h.fixture = fixture
	h.recorder = &fakeAppAttestRecorder{configured: true, byProvider: map[string][]byte{}}
	cfg := AppAttestConfig{TeamID: testAppAttestTeam, BundleID: "tech.malibu.app", CoordinatorDomain: "Coordinator.Malibu.Tech/"}
	h.handler = &Handler{
		StatsDB:             h.recorder,
		AuthTokenStore:      &tokenAuthStore{tokens: map[string]string{"tok-a": "mp-aaaa", "tok-b": "mp-bbbb"}},
		AppAttestConfig:     cfg,
		AppAttestChallenges: NewAppAttestChallengeStore(0),
		AppAttestVerifier: AppleAppAttestVerifier{
			Config: cfg,
			Root:   fixture.Root,
			Now:    func() time.Time { return h.now },
		},
		Now: func() time.Time { return h.now },
	}
	return h
}

func (h *appAttestHarness) post(path, token, body string) *httptest.ResponseRecorder {
	h.t.Helper()
	req := httptest.NewRequest(http.MethodPost, path, strings.NewReader(body))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	rr := httptest.NewRecorder()
	switch path {
	case "/v1/providers/app-attest/challenge":
		h.handler.HandleAppAttestChallenge(rr, req)
	default:
		h.handler.HandleAppAttestSubmit(rr, req)
	}
	return rr
}

func (h *appAttestHarness) challenge(token string) appAttestChallengeResponse {
	h.t.Helper()
	rr := h.post("/v1/providers/app-attest/challenge", token, `{"provider_id":"mp-ignored"}`)
	if rr.Code != http.StatusOK {
		h.t.Fatalf("challenge status=%d body=%s", rr.Code, rr.Body.String())
	}
	var out appAttestChallengeResponse
	if err := json.Unmarshal(rr.Body.Bytes(), &out); err != nil {
		h.t.Fatal(err)
	}
	return out
}

// attest builds an attestation whose nonce binds clientData.
func (h *appAttestHarness) attest(clientData string, opts appattesttest.AttestOptions) appattesttest.Attestation {
	h.t.Helper()
	hash := sha256.Sum256([]byte(clientData))
	opts.AppID = testAppAttestTeam + ".tech.malibu.app"
	opts.ClientDataHash = hash[:]
	att, err := h.fixture.Attest(opts)
	if err != nil {
		h.t.Fatal(err)
	}
	return att
}

func submitBody(challenge string, att appattesttest.Attestation) string {
	body, _ := json.Marshal(map[string]string{
		"challenge":   challenge,
		"key_id":      base64.StdEncoding.EncodeToString(att.KeyID),
		"attestation": base64.StdEncoding.EncodeToString(att.Object),
	})
	return string(body)
}

func wantStatus(t *testing.T, rr *httptest.ResponseRecorder, code int, fragment string) {
	t.Helper()
	if rr.Code != code || !strings.Contains(rr.Body.String(), fragment) {
		t.Fatalf("status=%d body=%s, want %d containing %q", rr.Code, rr.Body.String(), code, fragment)
	}
}

func TestAppAttestSubmitRecordsTokenBoundProvider(t *testing.T) {
	h := newAppAttestHarness(t)
	ch := h.challenge("tok-a")
	if ch.Status != "challenge" || ch.ProviderID != "mp-aaaa" {
		t.Fatalf("challenge = %+v", ch)
	}
	// The client data is the coordinator's own JCS tuple; the body's
	// provider_id was ignored.
	wantClientData := `{"bundle_id":"tech.malibu.app","challenge":"` + ch.Challenge +
		`","coordinator_domain":"coordinator.malibu.tech","provider_id":"mp-aaaa","purpose":"malibu.app_attest.hardware_trust.v1","team_id":"TEAM123456"}`
	if ch.ClientData != wantClientData {
		t.Fatalf("client_data = %s\nwant          %s", ch.ClientData, wantClientData)
	}
	att := h.attest(ch.ClientData, appattesttest.AttestOptions{})

	// A body that names a provider is not the closed shape.
	withProvider := strings.TrimSuffix(submitBody(ch.Challenge, att), "}") + `,"provider_id":"mp-bbbb"}`
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", withProvider), http.StatusBadRequest, "invalid_request")
	// The rejected submit spent the challenge.
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", submitBody(ch.Challenge, att)), http.StatusConflict, "challenge_invalid")

	ch = h.challenge("tok-a")
	att = h.attest(ch.ClientData, appattesttest.AttestOptions{})
	var sinkCalled bool
	var sinkProviderID, sinkKeyID string
	var sinkAttObj, sinkClientHash []byte
	var sinkEnrolledAt time.Time
	h.handler.AppAttestAttestationSink = func(_ context.Context, pid, kid string, attObj, clientHash []byte, enrolledAt time.Time) error {
		sinkCalled = true
		sinkProviderID = pid
		sinkKeyID = kid
		sinkAttObj = append([]byte(nil), attObj...)
		sinkClientHash = append([]byte(nil), clientHash...)
		sinkEnrolledAt = enrolledAt
		return nil
	}
	keyIDB64 := base64.StdEncoding.EncodeToString(att.KeyID)
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", submitBody(ch.Challenge, att)), http.StatusOK, `"key_id":"`+keyIDB64+`"`)
	wantClientHash := sha256.Sum256([]byte(ch.ClientData))
	if !sinkCalled || sinkProviderID != "mp-aaaa" || sinkKeyID != base64.RawURLEncoding.EncodeToString(att.KeyID) ||
		!bytes.Equal(sinkAttObj, att.Object) || !bytes.Equal(sinkClientHash, wantClientHash[:]) || !sinkEnrolledAt.Equal(h.now) {
		t.Fatalf("AppAttestAttestationSink mismatch: called=%v pid=%q kid=%q enrolledAt=%v", sinkCalled, sinkProviderID, sinkKeyID, sinkEnrolledAt)
	}
	if got := h.recorder.byProvider["mp-aaaa"]; !bytes.Equal(got, att.KeyID) || len(h.recorder.byProvider) != 1 {
		t.Fatalf("recorded %v", h.recorder.byProvider)
	}
	// The attested public key is recorded with its id (SPEC-033-R004).
	if pub := h.recorder.publicKeys["mp-aaaa"]; len(pub) != 65 || sha256.Sum256(pub) != [32]byte(att.KeyID) {
		t.Fatalf("recorded public key %x does not hash to the key id", pub)
	}
	// Once recorded, the challenge endpoint issues nothing and returns the
	// recorded key id, so Malibu.app can recover it (SPEC-049-R035).
	if again := h.challenge("tok-a"); again.Status != "already_recorded" || again.Challenge != "" || again.KeyID != keyIDB64 {
		t.Fatalf("after record: %+v", again)
	}

	// The same key cannot vouch for a second provider.
	chB := h.challenge("tok-b")
	reuse := h.attest(chB.ClientData, appattesttest.AttestOptions{Key: att.Key})
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-b", submitBody(chB.Challenge, reuse)), http.StatusConflict, "app_attest_key_reused")
	if _, ok := h.recorder.byProvider["mp-bbbb"]; ok {
		t.Fatal("reused key recorded for a second provider")
	}
}

func TestAppAttestChallengeIsSingleUseAndProviderBound(t *testing.T) {
	h := newAppAttestHarness(t)
	chA := h.challenge("tok-a")
	attA := h.attest(chA.ClientData, appattesttest.AttestOptions{})

	// Provider B cannot spend A's challenge, and B's attempt leaves A's alone.
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-b", submitBody(chA.Challenge, attA)), http.StatusConflict, "challenge_invalid")
	// An attestation over A's client data does not verify for B's challenge:
	// the coordinator recomputes the client data with B's id.
	chB := h.challenge("tok-b")
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-b", submitBody(chB.Challenge, attA)), http.StatusUnprocessableEntity, "app_attest_rejected")

	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", submitBody(chA.Challenge, attA)), http.StatusOK, `"status":"recorded"`)
	// Replaying the spent challenge fails.
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", submitBody(chA.Challenge, attA)), http.StatusConflict, "challenge_invalid")

	// A failed submit still spends the challenge.
	chB = h.challenge("tok-b")
	dev := appattesttest.DevelopmentAAGUID
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-b", submitBody(chB.Challenge, h.attest(chB.ClientData, appattesttest.AttestOptions{AAGUID: &dev}))), http.StatusUnprocessableEntity, "app_attest_rejected")
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-b", submitBody(chB.Challenge, h.attest(chB.ClientData, appattesttest.AttestOptions{}))), http.StatusConflict, "challenge_invalid")

	// SIP/Full Security policy mismatch is rejected and not recorded.
	chB = h.challenge("tok-b")
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-b", submitBody(chB.Challenge, h.attest(chB.ClientData, appattesttest.AttestOptions{ACLInner: []byte{0x30, 0x00}}))), http.StatusUnprocessableEntity, "app_attest_rejected")

	// A newer challenge replaces the older one.
	old := h.challenge("tok-b")
	h.challenge("tok-b")
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-b", submitBody(old.Challenge, h.attest(old.ClientData, appattesttest.AttestOptions{}))), http.StatusConflict, "challenge_invalid")

	// Challenges expire after 5 minutes.
	chB = h.challenge("tok-b")
	attB := h.attest(chB.ClientData, appattesttest.AttestOptions{})
	h.now = h.now.Add(appAttestChallengeTTL)
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-b", submitBody(chB.Challenge, attB)), http.StatusConflict, "challenge_invalid")
	if _, ok := h.recorder.byProvider["mp-bbbb"]; ok {
		t.Fatal("provider B recorded without a valid attestation")
	}
}

func TestAppAttestEndpointsRefuseWithoutCredentialOrRecorder(t *testing.T) {
	h := newAppAttestHarness(t)
	wantStatus(t, h.post("/v1/providers/app-attest/challenge", "", ""), http.StatusUnauthorized, "unauthorized")
	wantStatus(t, h.post("/v1/providers/app-attest/challenge", "tok-x", ""), http.StatusUnauthorized, "unauthorized")
	wantStatus(t, h.post("/v1/providers/app-attest", "", "{}"), http.StatusUnauthorized, "unauthorized")
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", `{"challenge":"","key_id":"","attestation":""}`), http.StatusBadRequest, "invalid_request")

	h.recorder.configured = false
	wantStatus(t, h.post("/v1/providers/app-attest/challenge", "tok-a", ""), http.StatusServiceUnavailable, "app_attest_unavailable")
	h.recorder.configured = true
	h.handler.AppAttestConfig.TeamID = ""
	wantStatus(t, h.post("/v1/providers/app-attest/challenge", "tok-a", ""), http.StatusServiceUnavailable, "app_attest_unavailable")
	h.handler.AppAttestConfig.TeamID = testAppAttestTeam

	// A recorder failure answers 503 and the provider can retry.
	ch := h.challenge("tok-a")
	h.recorder.recordErr = errors.New("db down")
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", submitBody(ch.Challenge, h.attest(ch.ClientData, appattesttest.AttestOptions{}))), http.StatusServiceUnavailable, "app_attest_unavailable")
	h.recorder.recordErr = nil
	ch = h.challenge("tok-a")
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", submitBody(ch.Challenge, h.attest(ch.ClientData, appattesttest.AttestOptions{}))), http.StatusOK, `"status":"recorded"`)

	req := httptest.NewRequest(http.MethodGet, "/v1/providers/app-attest", nil)
	rr := httptest.NewRecorder()
	h.handler.HandleAppAttestSubmit(rr, req)
	if rr.Code != http.StatusMethodNotAllowed {
		t.Fatalf("GET status=%d", rr.Code)
	}
}

func TestAppAttestChallengeStoreIsBounded(t *testing.T) {
	store := NewAppAttestChallengeStore(2)
	now := time.Now()
	if _, _, err := store.Issue("mp-1", now); err != nil {
		t.Fatal(err)
	}
	if _, _, err := store.Issue("mp-2", now); err != nil {
		t.Fatal(err)
	}
	if _, _, err := store.Issue("mp-3", now); !errors.Is(err, errAppAttestChallengeStoreFull) {
		t.Fatalf("third outstanding challenge: err=%v", err)
	}
	// Replacing an existing provider's challenge is always allowed, and
	// expired entries are swept to make room.
	if _, _, err := store.Issue("mp-1", now); err != nil {
		t.Fatal(err)
	}
	if _, _, err := store.Issue("mp-3", now.Add(appAttestChallengeTTL)); err != nil {
		t.Fatalf("after expiry: %v", err)
	}
}

// TestAppAttestRecorderPolicyCopiesAreIdentical keeps the deploy preflight
// and the provisioner on the same least-privilege policy as the startup smoke.
func TestAppAttestRecorderPolicyCopiesAreIdentical(t *testing.T) {
	for _, path := range []string{"../../dist/deploy-pearl-vps.sh", "../../dist/provision-app-attest-recorder.py"} {
		raw, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(raw), AppAttestRecorderPolicySQL+";\n") {
			t.Fatalf("%s does not carry AppAttestRecorderPolicySQL verbatim", path)
		}
	}
}

// TestAppAttestChallengeExpiryIsJudgedAfterTheBody: a submit that starts
// before expiry but whose body completes after it is refused.
func TestAppAttestChallengeExpiryIsJudgedAfterTheBody(t *testing.T) {
	h := newAppAttestHarness(t)
	ch := h.challenge("tok-a")
	att := h.attest(ch.ClientData, appattesttest.AttestOptions{})
	start := h.now
	calls := 0
	h.handler.Now = func() time.Time {
		calls++
		if calls == 1 {
			return start
		}
		return start.Add(appAttestChallengeTTL)
	}
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", submitBody(ch.Challenge, att)), http.StatusConflict, "challenge_invalid")
	if len(h.recorder.byProvider) != 0 {
		t.Fatal("recorded after expiry")
	}
}

// TestAppAttestKeyRotationAcrossUpgrades (issue #2563): a provider can rotate
// its CDHash-bound App Attest key via {"rotate":true} on challenge, updating
// the recorded key, attestation sink, and cache-invalidation hook, while
// non-rotate challenges stay backward-compatible and rotated-out keys remain
// globally unique and unusable by other providers.
func TestAppAttestKeyRotationAcrossUpgrades(t *testing.T) {
	h := newAppAttestHarness(t)
	var invalidated []string
	h.handler.OnAppAttestRecorded = func(pid string) {
		invalidated = append(invalidated, pid)
	}
	var lastSinkKeyID string
	h.handler.AppAttestAttestationSink = func(_ context.Context, _ string, kid string, _, _ []byte, _ time.Time) error {
		lastSinkKeyID = kid
		return nil
	}

	// Initial enrollment with key 1.
	ch1 := h.challenge("tok-a")
	first := h.attest(ch1.ClientData, appattesttest.AttestOptions{})
	firstB64 := base64.StdEncoding.EncodeToString(first.KeyID)
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", submitBody(ch1.Challenge, first)), http.StatusOK, `"status":"recorded"`)
	if len(invalidated) != 1 || invalidated[0] != "mp-aaaa" {
		t.Fatalf("invalidated after initial record = %v", invalidated)
	}

	// Default challenge (no rotate) still returns already_recorded with key 1.
	if again := h.challenge("tok-a"); again.Status != "already_recorded" || again.KeyID != firstB64 {
		t.Fatalf("non-rotate challenge = %+v, want already_recorded with key 1", again)
	}

	// Rotate challenge issues a fresh challenge for the already-recorded provider.
	rr := h.post("/v1/providers/app-attest/challenge", "tok-a", `{"rotate":true}`)
	if rr.Code != http.StatusOK {
		t.Fatalf("rotate challenge status=%d body=%s", rr.Code, rr.Body.String())
	}
	var ch2 appAttestChallengeResponse
	if err := json.Unmarshal(rr.Body.Bytes(), &ch2); err != nil {
		t.Fatal(err)
	}
	if ch2.Status != "challenge" || ch2.Challenge == "" || ch2.ProviderID != "mp-aaaa" {
		t.Fatalf("rotate challenge = %+v", ch2)
	}

	// Submitting key 2 rotates the provider's recorded key, updates the sink,
	// and invokes the cache invalidation hook.
	second := h.attest(ch2.ClientData, appattesttest.AttestOptions{})
	secondB64 := base64.StdEncoding.EncodeToString(second.KeyID)
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", submitBody(ch2.Challenge, second)), http.StatusOK, `"key_id":"`+secondB64+`"`)
	if !bytes.Equal(h.recorder.byProvider["mp-aaaa"], second.KeyID) {
		t.Fatal("recorded key was not rotated to key 2")
	}
	if lastSinkKeyID != base64.RawURLEncoding.EncodeToString(second.KeyID) {
		t.Fatalf("attestation sink key_id = %q, want key 2", lastSinkKeyID)
	}
	if len(invalidated) != 2 || invalidated[1] != "mp-aaaa" {
		t.Fatalf("invalidated after rotation = %v", invalidated)
	}
	if again := h.challenge("tok-a"); again.Status != "already_recorded" || again.KeyID != secondB64 {
		t.Fatalf("non-rotate challenge after rotation = %+v, want key 2", again)
	}

	// Re-submitting the rotated-out key 1 for the same provider returns
	// already_recorded with the current (key 2) key id and does not revert.
	rr = h.post("/v1/providers/app-attest/challenge", "tok-a", `{"rotate":true}`)
	if rr.Code != http.StatusOK {
		t.Fatalf("third challenge status=%d", rr.Code)
	}
	var ch3 appAttestChallengeResponse
	if err := json.Unmarshal(rr.Body.Bytes(), &ch3); err != nil {
		t.Fatal(err)
	}
	replayedFirst := h.attest(ch3.ClientData, appattesttest.AttestOptions{Key: first.Key})
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", submitBody(ch3.Challenge, replayedFirst)), http.StatusOK, `"status":"already_recorded"`)
	if !bytes.Equal(h.recorder.byProvider["mp-aaaa"], second.KeyID) {
		t.Fatal("re-submitting old key reverted the current key")
	}

	// Provider B cannot reuse provider A's rotated-out key 1.
	chB := h.challenge("tok-b")
	reuseOld := h.attest(chB.ClientData, appattesttest.AttestOptions{Key: first.Key})
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-b", submitBody(chB.Challenge, reuseOld)), http.StatusConflict, "app_attest_key_reused")
	if _, ok := h.recorder.byProvider["mp-bbbb"]; ok {
		t.Fatal("rotated-out key was accepted for another provider")
	}
}

// A key whose attestation was not stored cannot earn the SPEC-049 code-bound
// label, so the submit fails and the next challenge enrolls a new key.
func TestAppAttestUnstoredAttestationIsEnrolledAgain(t *testing.T) {
	h := newAppAttestHarness(t)
	stored := map[string]bool{}
	sinkErr := errors.New("store unavailable")
	h.handler.AppAttestAttestationSink = func(_ context.Context, pid, kid string, _, _ []byte, _ time.Time) error {
		if sinkErr == nil {
			stored[pid+"/"+kid] = true
		}
		return sinkErr
	}
	var lookupErr error
	h.handler.AppAttestAttestationStored = func(_ context.Context, pid, kid string) (bool, error) {
		return stored[pid+"/"+kid], lookupErr
	}

	ch := h.challenge("tok-a")
	first := h.attest(ch.ClientData, appattesttest.AttestOptions{})
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", submitBody(ch.Challenge, first)), http.StatusServiceUnavailable, "app_attest_unavailable")

	sinkErr = nil
	ch = h.challenge("tok-a")
	if ch.Status != "challenge" || ch.Challenge == "" {
		t.Fatalf("challenge after a failed store = %+v", ch)
	}
	second := h.attest(ch.ClientData, appattesttest.AttestOptions{})
	wantStatus(t, h.post("/v1/providers/app-attest", "tok-a", submitBody(ch.Challenge, second)), http.StatusOK, `"status":"recorded"`)
	if again := h.challenge("tok-a"); again.Status != "already_recorded" || again.KeyID != base64.StdEncoding.EncodeToString(second.KeyID) {
		t.Fatalf("challenge after a stored attestation = %+v", again)
	}

	lookupErr = errors.New("store unavailable")
	wantStatus(t, h.post("/v1/providers/app-attest/challenge", "tok-a", ""), http.StatusServiceUnavailable, "app_attest_unavailable")
}
