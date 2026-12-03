package relayblind

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-relayblind/appattest/appattesttest"
)

func TestApprovedCDHashListSignAndVerify(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	otherPub, _, _ := ed25519.GenerateKey(rand.Reader)
	cd1 := "0123456789abcdef0123456789abcdef01234567"
	cd2 := "fedcba9876543210fedcba9876543210fedcba98"
	list := ApprovedCDHashList{
		Version:      ApprovedCDHashListVersion,
		PrivacyClass: PrivacyClassV1,
		Sequence:     1,
		IssuedAtUnix: 1700000000,
		Entries: []ApprovedCDHashEntry{
			{TeamID: "TEAM123456", SigningIdentifier: PrivacyCodeBoundRuntimeIdentifier, CodeCDHash: cd1, BinaryVersion: "1.8.305"},
			{TeamID: "TEAM123456", SigningIdentifier: PrivacyCodeBoundRuntimeIdentifier, CodeCDHash: cd2, BinaryVersion: "1.8.306"},
		},
	}
	raw, err := SignApprovedCDHashList(list, priv)
	if err != nil {
		t.Fatalf("SignApprovedCDHashList: %v", err)
	}
	verified, err := VerifyApprovedCDHashList(raw, pub)
	if err != nil {
		t.Fatalf("VerifyApprovedCDHashList: %v", err)
	}
	if !verified.Contains("TEAM123456", PrivacyCodeBoundRuntimeIdentifier, cd1, "1.8.305") {
		t.Fatal("expected cd1 to be approved")
	}
	if verified.Contains("TEAM123456", PrivacyCodeBoundRuntimeIdentifier, cd1, "1.8.306") {
		t.Fatal("expected mismatched binary version to fail")
	}
	if !verified.ContainsCDHash(cd2, "1.8.306") {
		t.Fatal("expected cd2 to match ContainsCDHash")
	}
	if _, err := VerifyApprovedCDHashList(raw, otherPub); err == nil {
		t.Fatal("expected wrong public key to fail")
	}
	// Reject unsorted entries
	unsorted := list
	unsorted.Entries = []ApprovedCDHashEntry{list.Entries[1], list.Entries[0]}
	if _, err := SignApprovedCDHashList(unsorted, priv); err == nil {
		t.Fatal("expected unsorted entries to fail")
	}
}

func TestDirectoryTransparencyLogMerkleAndConsistency(t *testing.T) {
	var entries []DirectoryLogEntry
	var entryHashes []string
	var envelopes [][]byte
	var roots []string

	for i := uint64(0); i < 8; i++ {
		env := []byte(`{"version":"privacy-identity-directory-envelope-v1","seq":` + string(rune('0'+i)) + `}`)
		envelopes = append(envelopes, env)
		dirSHA := DigestBytesHex(env)
		prevHash := GenesisPrevEntryHash
		if i > 0 {
			prevHash = entries[i-1].EntryHash
		}
		entryHash, err := ComputeDirectoryLogEntryHash(i, prevHash, dirSHA, 1700000000+int64(i*60))
		if err != nil {
			t.Fatalf("ComputeDirectoryLogEntryHash(%d): %v", i, err)
		}
		entryHashes = append(entryHashes, entryHash)
		root, err := ComputeDirectoryLogRoot(entryHashes)
		if err != nil {
			t.Fatalf("ComputeDirectoryLogRoot(%d): %v", i, err)
		}
		roots = append(roots, root)
		entries = append(entries, DirectoryLogEntry{
			LogIndex:        i,
			PrevEntryHash:   prevHash,
			DirectorySHA256: dirSHA,
			IssuedAtUnix:    1700000000 + int64(i*60),
			EntryHash:       entryHash,
			RootHash:        root,
		})
	}

	// Verify inclusion for every index in tree of size 8
	for i := uint64(0); i < 8; i++ {
		proof, err := ComputeDirectoryLogInclusionProof(i, entryHashes)
		if err != nil {
			t.Fatalf("ComputeDirectoryLogInclusionProof(%d): %v", i, err)
		}
		if err := VerifyDirectoryLogInclusion(i, 8, entryHashes[i], roots[7], proof); err != nil {
			t.Fatalf("VerifyDirectoryLogInclusion(%d): %v", i, err)
		}
	}

	// Verify consistency between all pairs (oldSize, newSize)
	for oldSize := uint64(1); oldSize <= 8; oldSize++ {
		for newSize := oldSize; newSize <= 8; newSize++ {
			cproof, err := ComputeDirectoryLogConsistencyProof(oldSize, entryHashes[:newSize])
			if err != nil {
				t.Fatalf("ComputeDirectoryLogConsistencyProof(%d->%d): %v", oldSize, newSize, err)
			}
			if err := VerifyDirectoryLogConsistency(oldSize, roots[oldSize-1], newSize, roots[newSize-1], cproof); err != nil {
				t.Fatalf("VerifyDirectoryLogConsistency(%d->%d): %v", oldSize, newSize, err)
			}
		}
	}

	// End-to-end VerifyDirectoryLogResponse with Signed Tree Head and monotonic progression
	dirPub, dirPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	inc2, _ := ComputeDirectoryLogInclusionProof(2, entryHashes[:3])
	resp3 := DirectoryLogResponse{
		Version:        DirectoryLogResponseVersion,
		TreeSize:       3,
		RootHash:       roots[2],
		Entries:        entries[:3],
		InclusionProof: inc2,
	}
	if err := SignDirectoryLogResponse(&resp3, dirPriv); err != nil {
		t.Fatal(err)
	}
	raw3, _ := json.Marshal(resp3)
	head3, err := VerifyDirectoryLogResponse(raw3, envelopes[2], dirPub, nil)
	if err != nil {
		t.Fatalf("VerifyDirectoryLogResponse(3): %v", err)
	}
	// Wrong directory public key must fail STH check
	otherPub, _, _ := ed25519.GenerateKey(rand.Reader)
	if _, err := VerifyDirectoryLogResponse(raw3, envelopes[2], otherPub, nil); err == nil {
		t.Fatal("expected wrong directory key to fail STH verification")
	}

	// Advance from 3 to 7
	inc6, _ := ComputeDirectoryLogInclusionProof(6, entryHashes[:7])
	cons3to7, _ := ComputeDirectoryLogConsistencyProof(3, entryHashes[:7])
	resp7 := DirectoryLogResponse{
		Version:          DirectoryLogResponseVersion,
		TreeSize:         7,
		RootHash:         roots[6],
		Entries:          entries[2:7],
		InclusionProof:   inc6,
		ConsistencyProof: cons3to7,
	}
	if err := SignDirectoryLogResponse(&resp7, dirPriv); err != nil {
		t.Fatal(err)
	}
	raw7, _ := json.Marshal(resp7)
	head7, err := VerifyDirectoryLogResponse(raw7, envelopes[6], dirPub, &head3)
	if err != nil {
		t.Fatalf("VerifyDirectoryLogResponse(3->7): %v", err)
	}

	// 15s cache rollover: envelope[5] verified against tree_size 7 (entries[2:7] is contiguous)
	if _, err := VerifyDirectoryLogResponse(raw7, envelopes[5], dirPub, &head3); err != nil {
		t.Fatalf("expected 15s cache rollover envelope[5] in tree 7 to verify: %v", err)
	}

	// Rollback from 7 to 3 must fail
	if _, err := VerifyDirectoryLogResponse(raw3, envelopes[2], dirPub, &head7); err == nil {
		t.Fatal("expected rollback from tree_size 7 to 3 to fail")
	}

	// Equivocation at same tree_size 7 must fail
	badHead := head7
	badHead.RootHash = roots[5]
	if _, err := VerifyDirectoryLogResponse(raw7, envelopes[6], dirPub, &badHead); err == nil {
		t.Fatal("expected equivocation at tree_size 7 to fail")
	}
}

func TestVerifyPrivacyAppAttestBundle(t *testing.T) {
	for _, version := range []string{PrivacyCodeBoundVersion, PrivacyCodeBoundVersionV2} {
		t.Run(version, func(t *testing.T) { testVerifyPrivacyAppAttestBundle(t, version) })
	}
}

func testVerifyPrivacyAppAttestBundle(t *testing.T, codeBoundVersion string) {
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	fx, err := appattesttest.NewFixtureAt(now)
	if err != nil {
		t.Fatal(err)
	}
	teamID := "TEAM123456"
	appID := teamID + "." + PrivacyAttestorBundleIdentifier

	attestClientDataHash := sha256.Sum256([]byte("onboarding-challenge-client-data"))
	att, err := fx.Attest(appattesttest.AttestOptions{
		AppID:          appID,
		ClientDataHash: attestClientDataHash[:],
	})
	if err != nil {
		t.Fatal(err)
	}
	leafKey := att.Key
	keyIDB64 := encodeBase64URL(att.KeyID)
	attestObj := att.Object

	idPub, _, _ := ed25519.GenerateKey(rand.Reader)
	seKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	sePoint, _ := seKey.PublicKey.Bytes()
	seB64 := base64.StdEncoding.EncodeToString(sePoint[1:]) // 64-byte X||Y
	idB64 := encodeBase64URL(idPub)

	nonce := make([]byte, 32)
	_, _ = rand.Read(nonce)
	keyDigest := sha256.Sum256([]byte("key-record-1"))
	keyDigestB64 := encodeBase64URL(keyDigest[:])
	cdhash := "0123456789abcdef0123456789abcdef01234567"

	posture := PostureStatement{
		Version:                 PrivacyPostureVersion,
		PrivacyClass:            PrivacyClassV1,
		ProviderID:              "provider-1",
		AssignedSession:         "sess-1",
		Nonce:                   encodeBase64URL(nonce),
		Sequence:                1,
		IssuedAtUnix:            now.Unix(),
		BinaryVersion:           "1.8.305",
		CodeCDHash:              cdhash,
		TeamID:                  teamID,
		SigningIdentifier:       PrivacyCodeBoundRuntimeIdentifier,
		HardenedRuntime:         true,
		LibraryValidation:       true,
		GetTaskAllow:            false,
		CSDebugged:              false,
		PTraced:                 false,
		PTDenyAttachApplied:     true,
		CoreDumpsDisabled:       true,
		SIPEnabled:              true,
		RuntimeSource:           PrivacyRuntimeSource,
		DiagnosticEnvClear:      true,
		KVDiskTierDisabled:      true,
		SEKeyBackend:            PrivacySEBackendKeychain,
		PrivacyKeyRecordDigests: []string{keyDigestB64},
	}
	postureFraming, err := posture.Framing()
	if err != nil {
		t.Fatal(err)
	}
	postureDigest := sha256.Sum256(postureFraming)

	cb := CodeBoundStatement{
		Version:                  codeBoundVersion,
		PrivacyClass:             PrivacyClassV1,
		ProviderID:               "provider-1",
		AssignedSession:          "sess-1",
		Nonce:                    posture.Nonce,
		PostureDigest:            encodeBase64URL(postureDigest[:]),
		SEPublicKey:              seB64,
		IdentityPublicKey:        idB64,
		AppAttestKeyID:           keyIDB64,
		RuntimeTeamID:            teamID,
		RuntimeSigningIdentifier: PrivacyCodeBoundRuntimeIdentifier,
		RuntimeCDHash:            cdhash,
		RuntimeCSFlags:           CodeBoundRequiredCSFlags,
		CheckedAtUnix:            now.Unix(),
	}
	cbFraming, err := cb.Framing()
	if err != nil {
		t.Fatal(err)
	}
	cbHash := sha256.Sum256(cbFraming)
	assertion, err := appattesttest.Assert(leafKey, appID, 1, cbHash[:])
	if err != nil {
		t.Fatal(err)
	}

	bundle := PrivacyAppAttestBundle{
		Version:            PrivacyAppAttestBundleVersion,
		AttestationObject:  encodeBase64URL(attestObj),
		ClientDataHash:     encodeBase64URL(attestClientDataHash[:]),
		EnrolledAtUnix:     now.Unix(),
		AppID:              appID,
		KeyID:              keyIDB64,
		CodeBoundStatement: cb,
		Assertion:          encodeBase64URL(assertion),
		PostureStatement:   posture,
	}

	approved := ApprovedCDHashList{
		Version:      ApprovedCDHashListVersion,
		PrivacyClass: PrivacyClassV1,
		Sequence:     1,
		IssuedAtUnix: now.Unix(),
		Entries: []ApprovedCDHashEntry{
			{TeamID: teamID, SigningIdentifier: PrivacyCodeBoundRuntimeIdentifier, CodeCDHash: cdhash, BinaryVersion: "1.8.305"},
		},
	}

	seFingerprint := PublicKeyFingerprint(sePoint[1:])
	in := BuyerAppAttestVerifyInput{
		ExpectedIdentityPublicKey:      idB64,
		ExpectedSEPublicKeyFingerprint: seFingerprint,
		ExpectedKeyRecordDigest:        keyDigestB64,
		ExpectedCodeCDHash:             cdhash,
		ExpectedBinaryVersion:          "1.8.305",
		ExpectedTeamID:                 teamID,
		ApprovedCDHashes:               &approved,
		Root:                           fx.Root,
		Now:                            now,
	}
	if err := VerifyPrivacyAppAttestBundle(bundle, in); err != nil {
		t.Fatalf("VerifyPrivacyAppAttestBundle valid failed: %v", err)
	}

	// 72h+ after enrollment: leaf cert has expired relative to now, but
	// enrollment cert chain verifies at enrolled_at_unix while posture &
	// assertion are fresh at laterNow!
	laterNow := now.Add(10 * 24 * time.Hour)
	laterPosture := posture
	laterPosture.IssuedAtUnix = laterNow.Unix()
	laterPostureFraming, _ := laterPosture.Framing()
	laterPostureDigest := sha256.Sum256(laterPostureFraming)
	laterCB := cb
	laterCB.PostureDigest = encodeBase64URL(laterPostureDigest[:])
	laterCB.CheckedAtUnix = laterNow.Unix()
	laterCBFraming, _ := laterCB.Framing()
	laterCBHash := sha256.Sum256(laterCBFraming)
	laterAssertion, err := appattesttest.Assert(leafKey, appID, 2, laterCBHash[:])
	if err != nil {
		t.Fatal(err)
	}
	laterBundle := bundle
	laterBundle.PostureStatement = laterPosture
	laterBundle.CodeBoundStatement = laterCB
	laterBundle.Assertion = encodeBase64URL(laterAssertion)
	inLater := in
	inLater.Now = laterNow
	if err := VerifyPrivacyAppAttestBundle(laterBundle, inLater); err != nil {
		t.Fatalf("expected bundle to verify 10 days after enrollment (72h leaf cert): %v", err)
	}

	// Stale posture/checked_at_unix must fail
	inStale := in
	inStale.Now = now.Add(10 * time.Minute)
	if err := VerifyPrivacyAppAttestBundle(bundle, inStale); err == nil {
		t.Fatal("expected stale posture/checked_at_unix to fail")
	}

	// Empty/wildcard team ID must fail
	inNoTeam := in
	inNoTeam.ExpectedTeamID = ""
	if err := VerifyPrivacyAppAttestBundle(bundle, inNoTeam); err == nil {
		t.Fatal("expected empty team_id to fail")
	}

	// Wrong SE public key fingerprint must fail
	inWrongSE := in
	inWrongSE.ExpectedSEPublicKeyFingerprint = strings.Repeat("a", 64)
	if err := VerifyPrivacyAppAttestBundle(bundle, inWrongSE); err == nil {
		t.Fatal("expected wrong SE public key fingerprint to fail")
	}

	// Wrong root CA (real Apple root instead of test root) must fail
	inRealRoot := in
	inRealRoot.Root = nil
	if err := VerifyPrivacyAppAttestBundle(bundle, inRealRoot); err == nil {
		t.Fatal("expected test-signed cert to fail against Apple root CA")
	}

	// Wrong team ID must fail
	inWrongTeam := in
	inWrongTeam.ExpectedTeamID = "OTHER12345"
	if err := VerifyPrivacyAppAttestBundle(bundle, inWrongTeam); err == nil {
		t.Fatal("expected wrong team_id to fail")
	}

	// Unapproved cdhash must fail
	emptyApproved := ApprovedCDHashList{
		Version: ApprovedCDHashListVersion, PrivacyClass: PrivacyClassV1, Sequence: 1, IssuedAtUnix: now.Unix(), Entries: []ApprovedCDHashEntry{},
	}
	inUnapproved := in
	inUnapproved.ApprovedCDHashes = &emptyApproved
	if err := VerifyPrivacyAppAttestBundle(bundle, inUnapproved); err == nil {
		t.Fatal("expected unapproved cdhash to fail")
	}

	// Wrong identity public key binding must fail
	otherID, _, _ := ed25519.GenerateKey(rand.Reader)
	inWrongID := in
	inWrongID.ExpectedIdentityPublicKey = encodeBase64URL(otherID)
	if err := VerifyPrivacyAppAttestBundle(bundle, inWrongID); err == nil {
		t.Fatal("expected wrong identity_public_key to fail")
	}
}
