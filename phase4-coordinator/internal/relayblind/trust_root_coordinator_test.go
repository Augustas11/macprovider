package relayblind

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/appattest/appattesttest"
	"github.com/augstar/macprovider-coordinator/internal/config"
)

func TestDirectoryTransparencyLogPersistenceAndConsistency(t *testing.T) {
	f := newEnrollmentFixture(t, nil)
	if err := f.acceptClaim(); err != nil {
		t.Fatal(err)
	}
	if err := f.posture(1); err != nil {
		t.Fatal(err)
	}
	_, dirPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.auth.UseIdentityDirectoryKey(dirPriv, 300*time.Second); err != nil {
		t.Fatal(err)
	}
	svc := f.auth.IdentityDirectory()

	env0, entry0, err := svc.EnvelopeWithLogEntry(context.Background(), f.now)
	if err != nil {
		t.Fatalf("EnvelopeWithLogEntry 0: %v", err)
	}
	if entry0.LogIndex != 0 || entry0.PrevEntryHash != GenesisPrevEntryHash {
		t.Fatalf("unexpected entry0: %+v", entry0)
	}
	log0, err := svc.DirectoryLog(context.Background(), f.now, 0, 10, 0)
	if err != nil {
		t.Fatalf("DirectoryLog 0: %v", err)
	}
	rawLog0, _ := json.Marshal(log0)
	head0, err := VerifyDirectoryLogResponse(rawLog0, env0, nil)
	if err != nil {
		t.Fatalf("VerifyDirectoryLogResponse 0: %v", err)
	}

	// Advance past cache TTL so a new directory version is signed and logged.
	later := f.now.Add(20 * time.Second)
	env1, entry1, err := svc.EnvelopeWithLogEntry(context.Background(), later)
	if err != nil {
		t.Fatalf("EnvelopeWithLogEntry 1: %v", err)
	}
	if entry1.LogIndex != 1 || entry1.PrevEntryHash != entry0.EntryHash {
		t.Fatalf("unexpected entry1: %+v", entry1)
	}
	log1, err := svc.DirectoryLog(context.Background(), later, 0, 10, head0.TreeSize)
	if err != nil {
		t.Fatalf("DirectoryLog 1: %v", err)
	}
	rawLog1, _ := json.Marshal(log1)
	head1, err := VerifyDirectoryLogResponse(rawLog1, env1, &head0)
	if err != nil {
		t.Fatalf("VerifyDirectoryLogResponse 0->1: %v", err)
	}
	if head1.TreeSize != 2 || head1.LogIndex != 1 {
		t.Fatalf("unexpected head1: %+v", head1)
	}
}

func TestApprovedCDHashListEnforcedOnCoordinator(t *testing.T) {
	f := newPrivacyFixture(t, nil)
	approved := ApprovedCDHashList{
		Version:      ApprovedCDHashListVersion,
		PrivacyClass: PrivacyClassV1,
		Sequence:     1,
		IssuedAtUnix: f.now.Unix(),
		Entries: []ApprovedCDHashEntry{
			{TeamID: fixtureTeamID, SigningIdentifier: PrivacyCodeBoundRuntimeIdentifier, CodeCDHash: secondFixtureCDHash, BinaryVersion: fixtureBinary},
		},
	}
	f.auth.UseApprovedCDHashList(approved)

	// fixtureCDHash is no longer in the offline-signed approved list -> must be rejected.
	if err := f.auth.AcceptPrivacyKeys(context.Background(), f.providerID, f.session, []PrivacyKeyRecord{f.record}, f.now); err == nil {
		t.Fatal("expected unapproved cdhash to be rejected when offline-signed list is active")
	}

	// Add fixtureCDHash to the offline-signed approved list -> must succeed.
	approved.Entries = []ApprovedCDHashEntry{
		{TeamID: fixtureTeamID, SigningIdentifier: PrivacyCodeBoundRuntimeIdentifier, CodeCDHash: fixtureCDHash, BinaryVersion: fixtureBinary},
		{TeamID: fixtureTeamID, SigningIdentifier: PrivacyCodeBoundRuntimeIdentifier, CodeCDHash: secondFixtureCDHash, BinaryVersion: fixtureBinary},
	}
	f.auth.UseApprovedCDHashList(approved)
	if err := f.auth.AcceptPrivacyKeys(context.Background(), f.providerID, f.session, []PrivacyKeyRecord{f.record}, f.now); err != nil {
		t.Fatalf("expected approved cdhash to succeed: %v", err)
	}
}

func TestCodeBoundAttestationBundleEndToEnd(t *testing.T) {
	f := newPrivacyFixture(t, nil)
	fx, err := appattesttest.NewFixtureAt(f.now)
	if err != nil {
		t.Fatal(err)
	}
	appID := fixtureTeamID + "." + PrivacyAttestorBundleIdentifier
	attClientHash := sha256.Sum256([]byte("onboarding-client-data"))
	att, err := fx.Attest(appattesttest.AttestOptions{
		AppID:          appID,
		ClientDataHash: attClientHash[:],
	})
	if err != nil {
		t.Fatal(err)
	}
	leafPub, err := att.Key.PublicKey.Bytes()
	if err != nil {
		t.Fatal(err)
	}
	if err := f.store.RecordAppAttestAttestation(context.Background(), f.providerID, encodeBase64URL(att.KeyID), att.Object, attClientHash[:], f.now); err != nil {
		t.Fatalf("RecordAppAttestAttestation: %v", err)
	}
	if err := f.auth.UseCodeBound(CodeBoundConfig{
		Lookup: func(ctx context.Context, providerID string) ([]byte, []byte, bool, error) {
			if providerID == f.providerID {
				return att.KeyID, leafPub, true, nil
			}
			return nil, nil, false, nil
		},
		TeamID:   fixtureTeamID,
		BundleID: PrivacyAttestorBundleIdentifier,
	}); err != nil {
		t.Fatal(err)
	}
	if err := f.auth.AcceptPrivacyKeys(context.Background(), f.providerID, f.session, []PrivacyKeyRecord{f.record}, f.now); err != nil {
		t.Fatal(err)
	}
	nonce, issued, err := f.auth.BeginChallenge(f.providerID, f.session, f.now)
	if err != nil {
		t.Fatal(err)
	}
	stmt := f.statement(nonce, 1, issued)
	framing, err := stmt.Framing()
	if err != nil {
		t.Fatal(err)
	}
	postureDigest := sha256.Sum256(framing)
	idPub := f.identity.Public().(ed25519.PublicKey)
	cb := CodeBoundStatement{
		Version:                  PrivacyCodeBoundVersion,
		PrivacyClass:             PrivacyClassV1,
		ProviderID:               f.providerID,
		AssignedSession:          f.session,
		Nonce:                    nonce,
		PostureDigest:            encodeBase64URL(postureDigest[:]),
		SEPublicKey:              base64.StdEncoding.EncodeToString(f.seRaw),
		IdentityPublicKey:        encodeBase64URL(idPub),
		AppAttestKeyID:           encodeBase64URL(att.KeyID),
		RuntimeTeamID:            fixtureTeamID,
		RuntimeSigningIdentifier: PrivacyCodeBoundRuntimeIdentifier,
		RuntimeCDHash:            fixtureCDHash,
		RuntimeCSFlags:           csRequiredFlags,
		CheckedAtUnix:            f.now.Unix(),
	}
	cbFraming, err := cb.Framing()
	if err != nil {
		t.Fatal(err)
	}
	cbHash := sha256.Sum256(cbFraming)
	assertion, err := appattesttest.Assert(att.Key, appID, 1, cbHash[:])
	if err != nil {
		t.Fatal(err)
	}
	cbWire, _ := json.Marshal(map[string]any{
		"type":      privacyCodeBoundEvidenceType,
		"version":   1,
		"statement": cb,
		"assertion": encodeBase64URL(assertion),
	})
	postureWire := f.response(stmt)
	outcome, err := f.auth.VerifyPostureWithEvidence(context.Background(), f.providerID, f.session, nonce, postureWire, cbWire, f.seRaw, f.now)
	if err != nil {
		t.Fatalf("VerifyPostureWithEvidence: %v", err)
	}
	if outcome.Assurance != PrivacyAssuranceCodeBound {
		t.Fatalf("assurance = %q, want code_bound_attested", outcome.Assurance)
	}
	bundle := f.auth.AppAttestBundleFor(f.providerID, f.session, f.record.KeyRecord.KeyRecordDigest)
	if bundle == nil {
		t.Fatal("expected non-nil PrivacyAppAttestBundle on code-bound session")
	}
	approved := ApprovedCDHashList{
		Version:      ApprovedCDHashListVersion,
		PrivacyClass: PrivacyClassV1,
		Sequence:     1,
		IssuedAtUnix: f.now.Unix(),
		Entries: []ApprovedCDHashEntry{
			{TeamID: fixtureTeamID, SigningIdentifier: PrivacyCodeBoundRuntimeIdentifier, CodeCDHash: fixtureCDHash, BinaryVersion: fixtureBinary},
		},
	}
	if err := VerifyPrivacyAppAttestBundle(*bundle, BuyerAppAttestVerifyInput{
		ExpectedIdentityPublicKey: encodeBase64URL(idPub),
		ExpectedKeyRecordDigest:   f.record.KeyRecord.KeyRecordDigest,
		ExpectedCodeCDHash:        fixtureCDHash,
		ExpectedBinaryVersion:     fixtureBinary,
		ExpectedTeamID:            fixtureTeamID,
		ApprovedCDHashes:          &approved,
		Root:                      fx.Root,
		Now:                       f.now,
	}); err != nil {
		t.Fatalf("buyer VerifyPrivacyAppAttestBundle failed: %v", err)
	}
	_ = config.PrivacyClassConfig{}
}
