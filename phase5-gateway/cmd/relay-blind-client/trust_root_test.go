package main

import (
	"context"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	"github.com/augstar/macprovider-relayblind"
	"github.com/augstar/macprovider-relayblind/appattest/appattesttest"
)

func TestBuyerTrustRootVerification(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	fx, err := appattesttest.NewFixtureAt(now)
	if err != nil {
		t.Fatal(err)
	}
	teamID := "TEAM123456"
	appID := teamID + "." + relayblind.PrivacyAttestorBundleIdentifier
	attClientHash := sha256.Sum256([]byte("buyer-test-client-data"))
	att, err := fx.Attest(appattesttest.AttestOptions{
		AppID:          appID,
		ClientDataHash: attClientHash[:],
	})
	if err != nil {
		t.Fatal(err)
	}

	idPub, idPriv, _ := ed25519.GenerateKey(rand.Reader)
	seKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	sePoint, _ := seKey.PublicKey.Bytes()
	seB64 := base64.StdEncoding.EncodeToString(sePoint[1:])
	idB64 := relayblind.EncodeBase64URL(idPub)

	x25519Priv, _ := ecdh.X25519().GenerateKey(rand.Reader)
	rec, err := relayblind.NewSignedKeyRecord(x25519Priv.PublicKey().Bytes(), idPriv, []string{"test-model"}, 1<<16, now.Add(-time.Minute), now.Add(30*time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	cdhash := "0123456789abcdef0123456789abcdef01234567"
	keyAtt := relayblind.PrivacyKeyAttestation{
		Version:         relayblind.PrivacyKeyAttestationVersion,
		KeyRecordDigest: rec.KeyRecordDigest,
		PrivacyClass:    relayblind.PrivacyClassV1,
		Assurance:       relayblind.PrivacyAssurance,
		BinaryVersion:   "1.8.305",
		CodeCDHash:      cdhash,
		NotBeforeUnix:   rec.NotBeforeUnix,
		ExpiresAtUnix:   rec.ExpiresAtUnix,
	}
	keyAttFraming, err := keyAtt.Framing()
	if err != nil {
		t.Fatal(err)
	}
	keyAttSig := relayblind.EncodeBase64URL(ed25519.Sign(idPriv, keyAttFraming))

	nonce := make([]byte, 32)
	_, _ = rand.Read(nonce)
	posture := relayblind.PostureStatement{
		Version:                 relayblind.PrivacyPostureVersion,
		PrivacyClass:            relayblind.PrivacyClassV1,
		ProviderID:              "provider-1",
		AssignedSession:         "sess-1",
		Nonce:                   relayblind.EncodeBase64URL(nonce),
		Sequence:                1,
		IssuedAtUnix:            now.Unix(),
		BinaryVersion:           "1.8.305",
		CodeCDHash:              cdhash,
		TeamID:                  teamID,
		SigningIdentifier:       relayblind.PrivacyCodeBoundRuntimeIdentifier,
		HardenedRuntime:         true,
		LibraryValidation:       true,
		GetTaskAllow:            false,
		CSDebugged:              false,
		PTraced:                 false,
		PTDenyAttachApplied:     true,
		CoreDumpsDisabled:       true,
		SIPEnabled:              true,
		RuntimeSource:           relayblind.PrivacyRuntimeSource,
		DiagnosticEnvClear:      true,
		KVDiskTierDisabled:      true,
		SEKeyBackend:            relayblind.PrivacySEBackendKeychain,
		PrivacyKeyRecordDigests: []string{rec.KeyRecordDigest},
	}
	postureFraming, _ := posture.Framing()
	postureDigest := sha256.Sum256(postureFraming)
	cb := relayblind.CodeBoundStatement{
		Version:                  relayblind.PrivacyCodeBoundVersion,
		PrivacyClass:             relayblind.PrivacyClassV1,
		ProviderID:               "provider-1",
		AssignedSession:          "sess-1",
		Nonce:                    posture.Nonce,
		PostureDigest:            relayblind.EncodeBase64URL(postureDigest[:]),
		SEPublicKey:              seB64,
		IdentityPublicKey:        idB64,
		AppAttestKeyID:           relayblind.EncodeBase64URL(att.KeyID),
		RuntimeTeamID:            teamID,
		RuntimeSigningIdentifier: relayblind.PrivacyCodeBoundRuntimeIdentifier,
		RuntimeCDHash:            cdhash,
		RuntimeCSFlags:           relayblind.CodeBoundRequiredCSFlags,
		CheckedAtUnix:            now.Unix(),
	}
	cbFraming, _ := cb.Framing()
	cbHash := sha256.Sum256(cbFraming)
	assertion, err := appattesttest.Assert(att.Key, appID, 1, cbHash[:])
	if err != nil {
		t.Fatal(err)
	}
	bundle := &relayblind.PrivacyAppAttestBundle{
		Version:            relayblind.PrivacyAppAttestBundleVersion,
		AttestationObject:  relayblind.EncodeBase64URL(att.Object),
		ClientDataHash:     relayblind.EncodeBase64URL(attClientHash[:]),
		EnrolledAtUnix:     now.Unix(),
		AppID:              appID,
		KeyID:              relayblind.EncodeBase64URL(att.KeyID),
		CodeBoundStatement: cb,
		Assertion:          relayblind.EncodeBase64URL(assertion),
		PostureStatement:   posture,
	}

	pin := relayblind.IdentityPin{
		Version:           relayblind.PinVersion,
		IdentityPublicKey: idB64,
		Fingerprint:       relayblind.PublicKeyFingerprint(idPub),
		Models:            []string{"test-model"},
		EndpointFamilies:  []string{relayblind.EndpointChatCompletions},
		NotBeforeUnix:     now.Add(-time.Minute).Unix(),
		ExpiresAtUnix:     now.Add(time.Hour).Unix(),
	}
	res := relayblind.ReservationResponse{
		Version:                        relayblind.PrivacyReservationVersion,
		KeyRecordDigest:                rec.KeyRecordDigest,
		KeyRecord:                      rec,
		KID:                            rec.KID,
		PrivacyClass:                   relayblind.PrivacyClassV1,
		PrivacyAssurance:               relayblind.PrivacyAssuranceCodeBound,
		PrivacyKeyAttestation:          &keyAtt,
		PrivacyKeyAttestationSignature: keyAttSig,
		PrivacyPostureVerifiedAtUnix:   now.Unix(),
		PrivacyAppAttestBundle:         bundle,
	}

	// Offline-signed approved cdhash list
	cdPub, cdPriv, _ := ed25519.GenerateKey(rand.Reader)
	cdList := relayblind.ApprovedCDHashList{
		Version:      relayblind.ApprovedCDHashListVersion,
		PrivacyClass: relayblind.PrivacyClassV1,
		Sequence:     1,
		IssuedAtUnix: now.Unix(),
		Entries: []relayblind.ApprovedCDHashEntry{
			{TeamID: teamID, SigningIdentifier: relayblind.PrivacyCodeBoundRuntimeIdentifier, CodeCDHash: cdhash, BinaryVersion: "1.8.305"},
		},
	}
	cdRaw, err := relayblind.SignApprovedCDHashList(cdList, cdPriv)
	if err != nil {
		t.Fatal(err)
	}
	manifestPath := filepath.Join(t.TempDir(), "approved-cdhashes.json")
	if err := os.WriteFile(manifestPath, cdRaw, 0o600); err != nil {
		t.Fatal(err)
	}
	loadedList, err := loadBuyerApprovedCDHashList(options{
		approvedCDHashListPath:  manifestPath,
		approvedCDHashPublicKey: relayblind.EncodeBase64URL(cdPub),
	}, func(string) string { return "" })
	if err != nil {
		t.Fatalf("loadBuyerApprovedCDHashList: %v", err)
	}

	seFingerprint := relayblind.PublicKeyFingerprint(sePoint[1:])
	// Valid bundle + approved cdhash list + test root passes
	if err := relayblind.VerifyPrivacyReservation(res, pin, seFingerprint, relayblind.PrivacyAssuranceCodeBound, loadedList, teamID, fx.Root, now); err != nil {
		t.Fatalf("VerifyPrivacyReservation valid failed: %v", err)
	}
	// Wrong root (real Apple root) fails
	if err := relayblind.VerifyPrivacyReservation(res, pin, seFingerprint, relayblind.PrivacyAssuranceCodeBound, loadedList, teamID, nil, now); err == nil {
		t.Fatal("expected real Apple root to reject test-signed bundle")
	}
	// Missing bundle for code_bound_attested ALWAYS fails (even without teamID/root)
	resNoBundle := res
	resNoBundle.PrivacyAppAttestBundle = nil
	if err := relayblind.VerifyPrivacyReservation(resNoBundle, pin, seFingerprint, relayblind.PrivacyAssuranceCodeBound, loadedList, "", nil, now); err == nil {
		t.Fatal("expected missing bundle to fail for code_bound_attested")
	}
	if err := relayblind.VerifyPrivacyReservation(resNoBundle, pin, seFingerprint, relayblind.PrivacyAssuranceCodeBound, loadedList, teamID, fx.Root, now); err == nil {
		t.Fatal("expected missing bundle to fail when teamID is pinned")
	}
}

func TestFetchAndVerifyPrivacyDirectoryTransparencyLog(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	dirPub, dirPriv, _ := ed25519.GenerateKey(rand.Reader)
	idPub, _, _ := ed25519.GenerateKey(rand.Reader)
	seKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	sePoint, _ := seKey.PublicKey.Bytes()

	buildDir := func(issuedAt int64) []byte {
		d := relayblind.IdentityDirectory{
			Version:       relayblind.IdentityDirectoryVersion,
			PrivacyClass:  relayblind.PrivacyClassV1,
			IssuedAtUnix:  issuedAt,
			ExpiresAtUnix: issuedAt + 300,
			Entries: []relayblind.IdentityDirectoryEntry{{
				IdentityPublicKey:      relayblind.EncodeBase64URL(idPub),
				Fingerprint:            relayblind.PublicKeyFingerprint(idPub),
				SEPublicKeyFingerprint: relayblind.PublicKeyFingerprint(sePoint[1:]),
				Source:                 relayblind.IdentityDirectorySourceEnrolled,
				EnrolledAtUnix:         issuedAt,
				Revoked:                false,
			}},
		}
		raw, err := relayblind.SignIdentityDirectory(d, dirPriv)
		if err != nil {
			t.Fatal(err)
		}
		return raw
	}

	env0 := buildDir(now.Unix())
	sha0 := relayblind.DigestBytesHex(env0)
	eh0, _ := relayblind.ComputeDirectoryLogEntryHash(0, relayblind.GenesisPrevEntryHash, sha0, now.Unix())
	root0, _ := relayblind.ComputeDirectoryLogRoot([]string{eh0})
	entry0 := relayblind.DirectoryLogEntry{LogIndex: 0, PrevEntryHash: relayblind.GenesisPrevEntryHash, DirectorySHA256: sha0, IssuedAtUnix: now.Unix(), EntryHash: eh0, RootHash: root0}

	env1 := buildDir(now.Unix() + 1)
	sha1 := relayblind.DigestBytesHex(env1)
	eh1, _ := relayblind.ComputeDirectoryLogEntryHash(1, eh0, sha1, now.Unix()+1)
	root1, _ := relayblind.ComputeDirectoryLogRoot([]string{eh0, eh1})
	entry1 := relayblind.DirectoryLogEntry{LogIndex: 1, PrevEntryHash: eh0, DirectorySHA256: sha1, IssuedAtUnix: now.Unix() + 1, EntryHash: eh1, RootHash: root1}

	step := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case privacyDirectoryPath:
			if step == 0 {
				w.Header().Set(relayblind.DirectoryLogIndexHeader, "0")
				w.Header().Set(relayblind.DirectoryLogRootHashHeader, root0)
				w.Header().Set(relayblind.DirectoryLogEntryHashHeader, eh0)
				_, _ = w.Write(env0)
			} else {
				w.Header().Set(relayblind.DirectoryLogIndexHeader, "1")
				w.Header().Set(relayblind.DirectoryLogRootHashHeader, root1)
				w.Header().Set(relayblind.DirectoryLogEntryHashHeader, eh1)
				_, _ = w.Write(env1)
			}
		case privacyDirectoryLogPath:
			if step == 0 {
				inc, _ := relayblind.ComputeDirectoryLogInclusionProof(0, []string{eh0})
				if inc == nil {
					inc = []string{}
				}
				resp := relayblind.DirectoryLogResponse{
					Version: relayblind.DirectoryLogResponseVersion, TreeSize: 1, RootHash: root0,
					Entries: []relayblind.DirectoryLogEntry{entry0}, InclusionProof: inc,
				}
				_ = relayblind.SignDirectoryLogResponse(&resp, dirPriv)
				_ = json.NewEncoder(w).Encode(resp)
			} else {
				inc, _ := relayblind.ComputeDirectoryLogInclusionProof(1, []string{eh0, eh1})
				var cons []string
				if fs := r.URL.Query().Get("from_size"); fs != "" {
					n, _ := strconv.ParseUint(fs, 10, 64)
					cons, _ = relayblind.ComputeDirectoryLogConsistencyProof(n, []string{eh0, eh1})
				}
				resp := relayblind.DirectoryLogResponse{
					Version: relayblind.DirectoryLogResponseVersion, TreeSize: 2, RootHash: root1,
					Entries: []relayblind.DirectoryLogEntry{entry0, entry1}, InclusionProof: inc, ConsistencyProof: cons,
				}
				_ = relayblind.SignDirectoryLogResponse(&resp, dirPriv)
				_ = json.NewEncoder(w).Encode(resp)
			}
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	base, _ := url.Parse(srv.URL)
	statePath := filepath.Join(t.TempDir(), "dir-log-head.json")
	opts := options{directoryLogState: statePath}

	// Step 0: tree size 1
	if _, err := fetchAndVerifyPrivacyDirectory(context.Background(), base, "sk-test", dirPub, opts, func(string) string { return "" }); err != nil {
		t.Fatalf("step 0 failed: %v", err)
	}
	// Step 1: advance to tree size 2 with consistency proof
	step = 1
	if _, err := fetchAndVerifyPrivacyDirectory(context.Background(), base, "sk-test", dirPub, opts, func(string) string { return "" }); err != nil {
		t.Fatalf("step 1 failed: %v", err)
	}
	// Rollback back to step 0 must fail!
	step = 0
	if _, err := fetchAndVerifyPrivacyDirectory(context.Background(), base, "sk-test", dirPub, opts, func(string) string { return "" }); err == nil {
		t.Fatal("expected transparency log rollback to fail")
	}
}
