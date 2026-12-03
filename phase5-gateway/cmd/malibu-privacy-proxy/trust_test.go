package main

import (
	"context"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-relayblind"
	"github.com/augstar/macprovider-relayblind/appattest/appattesttest"
)

const (
	testTeamID  = "TEAM123456"
	testVersion = "1.8.305"
)

var testCDHash = strings.Repeat("a", 40)

// trustFixture is one attested provider, plus the directory, log and signed
// release that vouch for it.
type trustFixture struct {
	now           time.Time
	encryptionKey *ecdh.PrivateKey
	keyRecord     relayblind.KeyRecord
	attestation   relayblind.PrivacyKeyAttestation
	attestationSg string
	bundle        *relayblind.PrivacyAppAttestBundle
	appleRoot     *x509.Certificate
	directoryKey  ed25519.PrivateKey
	directory     []byte
	log           []byte
	releaseKey    *ecdsa.PrivateKey
	release       []byte
	releaseSig    []byte
}

func must[T any](t *testing.T) func(T, error) T {
	return func(v T, err error) T {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
		return v
	}
}

func newTrustFixture(t *testing.T, now time.Time) *trustFixture {
	t.Helper()
	f := &trustFixture{now: now}
	f.encryptionKey = must[*ecdh.PrivateKey](t)(ecdh.X25519().GenerateKey(rand.Reader))
	idPub, idPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	_, f.directoryKey, err = ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	seKey := must[*ecdsa.PrivateKey](t)(ecdsa.GenerateKey(elliptic.P256(), rand.Reader))
	sePoint := must[[]byte](t)(seKey.PublicKey.Bytes())

	f.keyRecord = must[relayblind.KeyRecord](t)(relayblind.NewSignedKeyRecordForFamilies(
		f.encryptionKey.PublicKey().Bytes(), idPriv, []string{"test-model"},
		[]string{relayblind.EndpointChatCompletions, relayblind.EndpointMessages, relayblind.EndpointResponses},
		uint64(relayblind.MaxEncryptedRequestBytes), now.Add(-time.Minute), now.Add(30*time.Minute)))
	f.attestation = relayblind.PrivacyKeyAttestation{
		Version:         relayblind.PrivacyKeyAttestationVersion,
		KeyRecordDigest: f.keyRecord.KeyRecordDigest,
		PrivacyClass:    relayblind.PrivacyClassV1,
		Assurance:       relayblind.PrivacyAssurance,
		BinaryVersion:   testVersion,
		CodeCDHash:      testCDHash,
		NotBeforeUnix:   f.keyRecord.NotBeforeUnix,
		ExpiresAtUnix:   f.keyRecord.ExpiresAtUnix,
	}
	framing := must[[]byte](t)(f.attestation.Framing())
	f.attestationSg = relayblind.EncodeBase64URL(ed25519.Sign(idPriv, framing))

	f.attest(t, relayblind.EncodeBase64URL(idPub), base64.StdEncoding.EncodeToString(sePoint[1:]))

	f.directory = must[[]byte](t)(relayblind.SignIdentityDirectory(relayblind.IdentityDirectory{
		Version:       relayblind.IdentityDirectoryVersion,
		PrivacyClass:  relayblind.PrivacyClassV1,
		IssuedAtUnix:  now.Unix() - 10,
		ExpiresAtUnix: now.Unix() + 290,
		Entries: []relayblind.IdentityDirectoryEntry{{
			IdentityPublicKey:      relayblind.EncodeBase64URL(idPub),
			Fingerprint:            relayblind.PublicKeyFingerprint(idPub),
			SEPublicKeyFingerprint: relayblind.PublicKeyFingerprint(sePoint[1:]),
			Source:                 relayblind.IdentityDirectorySourceEnrolled,
			EnrolledAtUnix:         now.Unix() - 60,
		}},
	}, f.directoryKey))
	f.log = f.signLog(t, f.directory)

	f.releaseKey = must[*ecdsa.PrivateKey](t)(ecdsa.GenerateKey(elliptic.P256(), rand.Reader))
	f.signRelease(t, testCDHash)
	return f
}

// attest builds the App Attest bundle that binds the provider's keys to its build.
func (f *trustFixture) attest(t *testing.T, identityKey, seKey string) {
	t.Helper()
	apple, err := appattesttest.NewFixtureAt(f.now)
	if err != nil {
		t.Fatal(err)
	}
	f.appleRoot = apple.Root
	appID := testTeamID + "." + relayblind.PrivacyAttestorBundleIdentifier
	clientData := sha256.Sum256([]byte("enrollment"))
	att, err := apple.Attest(appattesttest.AttestOptions{AppID: appID, ClientDataHash: clientData[:]})
	if err != nil {
		t.Fatal(err)
	}
	nonce := make([]byte, 32)
	_, _ = rand.Read(nonce)
	posture := relayblind.PostureStatement{
		Version:                 relayblind.PrivacyPostureVersion,
		PrivacyClass:            relayblind.PrivacyClassV1,
		ProviderID:              "provider-1",
		AssignedSession:         "sess-1",
		Nonce:                   relayblind.EncodeBase64URL(nonce),
		Sequence:                1,
		IssuedAtUnix:            f.now.Unix(),
		BinaryVersion:           testVersion,
		CodeCDHash:              testCDHash,
		TeamID:                  testTeamID,
		SigningIdentifier:       relayblind.PrivacyCodeBoundRuntimeIdentifier,
		HardenedRuntime:         true,
		LibraryValidation:       true,
		PTDenyAttachApplied:     true,
		CoreDumpsDisabled:       true,
		SIPEnabled:              true,
		RuntimeSource:           relayblind.PrivacyRuntimeSource,
		DiagnosticEnvClear:      true,
		KVDiskTierDisabled:      true,
		SEKeyBackend:            relayblind.PrivacySEBackendKeychain,
		PrivacyKeyRecordDigests: []string{f.keyRecord.KeyRecordDigest},
	}
	postureDigest := sha256.Sum256(must[[]byte](t)(posture.Framing()))
	statement := relayblind.CodeBoundStatement{
		Version:                  relayblind.PrivacyCodeBoundVersion,
		PrivacyClass:             relayblind.PrivacyClassV1,
		ProviderID:               posture.ProviderID,
		AssignedSession:          posture.AssignedSession,
		Nonce:                    posture.Nonce,
		PostureDigest:            relayblind.EncodeBase64URL(postureDigest[:]),
		SEPublicKey:              seKey,
		IdentityPublicKey:        identityKey,
		AppAttestKeyID:           relayblind.EncodeBase64URL(att.KeyID),
		RuntimeTeamID:            testTeamID,
		RuntimeSigningIdentifier: relayblind.PrivacyCodeBoundRuntimeIdentifier,
		RuntimeCDHash:            testCDHash,
		RuntimeCSFlags:           relayblind.CodeBoundRequiredCSFlags,
		CheckedAtUnix:            f.now.Unix(),
	}
	statementHash := sha256.Sum256(must[[]byte](t)(statement.Framing()))
	assertion := must[[]byte](t)(appattesttest.Assert(att.Key, appID, 1, statementHash[:]))
	f.bundle = &relayblind.PrivacyAppAttestBundle{
		Version:            relayblind.PrivacyAppAttestBundleVersion,
		AttestationObject:  relayblind.EncodeBase64URL(att.Object),
		ClientDataHash:     relayblind.EncodeBase64URL(clientData[:]),
		EnrolledAtUnix:     f.now.Unix(),
		AppID:              appID,
		KeyID:              relayblind.EncodeBase64URL(att.KeyID),
		CodeBoundStatement: statement,
		Assertion:          relayblind.EncodeBase64URL(assertion),
		PostureStatement:   posture,
	}
}

// signLog returns the transparency log that holds the given directories in order.
func (f *trustFixture) signLog(t *testing.T, directories ...[]byte) []byte {
	t.Helper()
	resp := relayblind.DirectoryLogResponse{Version: relayblind.DirectoryLogResponseVersion, TreeSize: uint64(len(directories))}
	prev := relayblind.GenesisPrevEntryHash
	var hashes []string
	for i, dir := range directories {
		digest := relayblind.DigestBytesHex(dir)
		hash := must[string](t)(relayblind.ComputeDirectoryLogEntryHash(uint64(i), prev, digest, f.now.Unix()))
		hashes = append(hashes, hash)
		resp.RootHash = must[string](t)(relayblind.ComputeDirectoryLogRoot(hashes))
		resp.Entries = append(resp.Entries, relayblind.DirectoryLogEntry{
			LogIndex: uint64(i), PrevEntryHash: prev, DirectorySHA256: digest,
			IssuedAtUnix: f.now.Unix(), EntryHash: hash, RootHash: resp.RootHash,
		})
		prev = hash
	}
	resp.InclusionProof = append([]string{}, must[[]string](t)(relayblind.ComputeDirectoryLogInclusionProof(resp.TreeSize-1, hashes))...)
	if err := relayblind.SignDirectoryLogResponse(&resp, f.directoryKey); err != nil {
		t.Fatal(err)
	}
	return must[[]byte](t)(json.Marshal(resp))
}

func (f *trustFixture) signRelease(t *testing.T, cdhash string) {
	t.Helper()
	f.release = must[[]byte](t)(json.Marshal(map[string]any{"provider_code_identity": map[string]any{
		"asset":              "macprovider-cli-v" + testVersion + "-darwin-arm64.tar.gz",
		"member":             "macprovider-cli",
		"binary_version":     testVersion,
		"binary_sha256":      strings.Repeat("b", 64),
		"team_id":            testTeamID,
		"signing_identifier": relayblind.PrivacyCodeBoundRuntimeIdentifier,
		"slices":             []any{map[string]any{"arch": "arm64", "code_cdhash": cdhash}},
	}}))
	digest := sha256.Sum256(f.release)
	f.releaseSig = must[[]byte](t)(ecdsa.SignASN1(rand.Reader, f.releaseKey, digest[:]))
}

func (f *trustFixture) config(upstreamURL string) proxyConfig {
	return proxyConfig{
		UpstreamBaseURL:    upstreamURL,
		APIKey:             "mp_test_key",
		DirectoryPublicKey: f.directoryKey.Public().(ed25519.PublicKey),
		Now:                func() time.Time { return f.now },
		ReleaseBaseURL:     upstreamURL + "/releases",
		ReleaseSigningKey:  &f.releaseKey.PublicKey,
		AppAttestRoot:      f.appleRoot,
	}
}

// serve answers the requests that carry proof and reports whether it did.
func (f *trustFixture) serve(w http.ResponseWriter, r *http.Request) bool {
	switch r.URL.Path {
	case "/v1/privacy-class/directory":
		_, _ = w.Write(f.directory)
	case "/v1/privacy-class/directory/log":
		_, _ = w.Write(f.log)
	case "/releases/v" + testVersion + "/pearl-release.json":
		_, _ = w.Write(f.release)
	case "/releases/v" + testVersion + "/pearl-release.json.sig":
		_, _ = w.Write(f.releaseSig)
	default:
		return false
	}
	return true
}

func (f *trustFixture) reservation(t *testing.T, req relayblind.ReservationRequest) relayblind.ReservationResponse {
	if want := req.EncryptedRequestBytes/2 + 256; req.InputTokenUpperBound != want {
		t.Errorf("input_token_upper_bound=%d, want %d from the padded size alone", req.InputTokenUpperBound, want)
	}
	binding := func() string {
		raw := make([]byte, 32)
		_, _ = rand.Read(raw)
		return relayblind.EncodeBase64URL(raw)
	}
	return relayblind.ReservationResponse{
		Version:                        relayblind.PrivacyReservationVersion,
		ProviderBinding:                binding(),
		BuyerBinding:                   binding(),
		KeyRecordDigest:                f.keyRecord.KeyRecordDigest,
		KeyRecord:                      f.keyRecord,
		KID:                            f.keyRecord.KID,
		EndpointFamily:                 req.EndpointFamily,
		Model:                          req.Model,
		ProviderModel:                  req.Model,
		Stream:                         req.Stream,
		MaxEncryptedRequestBytes:       relayblind.MaxEncryptedRequestBytes,
		MaxOutputTokens:                req.MaxOutputTokens,
		InputTokenUpperBound:           req.InputTokenUpperBound,
		ReservationTokenCap:            req.InputTokenUpperBound + req.MaxOutputTokens,
		ExpiresAtUnix:                  f.now.Unix() + 30,
		CachePolicy:                    "no-store",
		FailoverPolicy:                 "disabled",
		PrivacyClass:                   relayblind.PrivacyClassV1,
		PrivacyAssurance:               relayblind.PrivacyAssuranceCodeBound,
		PrivacyKeyAttestation:          &f.attestation,
		PrivacyKeyAttestationSignature: f.attestationSg,
		PrivacyPostureVerifiedAtUnix:   f.now.Unix(),
		PrivacyAppAttestBundle:         f.bundle,
	}
}

// Each case is something a hostile coordinator could answer. The prompt must
// never leave the proxy.
func TestMalibuPrivacyProxyRejectsUnprovenProvider(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	for _, tc := range []struct {
		name, code string
		tamper     func(t *testing.T, f *trustFixture)
	}{
		{"own key with a real provider's proof", "privacy_key_attestation_rejected", func(t *testing.T, f *trustFixture) {
			own := newTrustFixture(t, now)
			own.bundle, own.appleRoot = f.bundle, f.appleRoot
			*f = *own
		}},
		{"proof not signed by Apple", "privacy_key_attestation_rejected", func(t *testing.T, f *trustFixture) { f.appleRoot = nil }},
		{"no proof", "privacy_key_attestation_rejected", func(t *testing.T, f *trustFixture) { f.bundle = nil }},
		{"build other than the release", "privacy_key_attestation_rejected", func(t *testing.T, f *trustFixture) { f.signRelease(t, strings.Repeat("c", 40)) }},
		{"release not signed by the release key", "privacy_build_rejected", func(t *testing.T, f *trustFixture) { f.releaseSig = newTrustFixture(t, now).releaseSig }},
		{"directory missing from the log", "privacy_directory_rejected", func(t *testing.T, f *trustFixture) { f.log = f.signLog(t, []byte("another directory")) }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			trust := newTrustFixture(t, now)
			tc.tamper(t, trust)
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch {
				case trust.serve(w, r):
				case r.URL.Path == "/v1/relay-blind/route-reservations":
					body, _ := io.ReadAll(r.Body)
					req, err := relayblind.ParseReservationRequest(body)
					if err != nil {
						t.Errorf("ParseReservationRequest: %v", err)
					}
					_ = json.NewEncoder(w).Encode(trust.reservation(t, req))
				default:
					t.Errorf("proxy sent %s to an unproven provider", r.URL.Path)
				}
			}))
			defer upstream.Close()
			proxy, err := newPrivacyProxy(trust.config(upstream.URL))
			if err != nil {
				t.Fatal(err)
			}
			rec := httptest.NewRecorder()
			proxy.Handler().ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/v1/chat/completions",
				strings.NewReader(`{"model":"test-model","messages":[{"role":"user","content":"secret canary"}]}`)))
			if rec.Code != http.StatusBadGateway || !strings.Contains(rec.Body.String(), tc.code) {
				t.Fatalf("status=%d body=%s, want 502 %s", rec.Code, rec.Body.String(), tc.code)
			}
		})
	}
}

func TestMalibuPrivacyProxyRejectsRolledBackDirectoryLog(t *testing.T) {
	trust := newTrustFixture(t, time.Now().UTC().Truncate(time.Second))
	trust.log = trust.signLog(t, []byte("older directory"), trust.directory)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { trust.serve(w, r) }))
	defer upstream.Close()
	proxy, err := newPrivacyProxy(trust.config(upstream.URL))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := proxy.fetchDirectory(context.Background(), "k"); err != nil {
		t.Fatal(err)
	}
	trust.now = trust.now.Add(31 * time.Second) // past the directory cache
	trust.log = trust.signLog(t, trust.directory)
	if _, err := proxy.fetchDirectory(context.Background(), "k"); err == nil || !strings.Contains(err.Error(), "rolled back") {
		t.Fatalf("err=%v, want a rolled back log", err)
	}
}

func TestReleaseSigningKeyMatchesRepository(t *testing.T) {
	raw, err := os.ReadFile("../../../ops/pearl-updater/release-signing-public.pem")
	if err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(string(raw)) != strings.TrimSpace(releaseSigningKeyPEM) {
		t.Fatal("embedded release key differs from ops/pearl-updater/release-signing-public.pem")
	}
}
