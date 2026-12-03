package relayblind

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"path/filepath"
	"reflect"
	"strconv"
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
	dirPub, dirPriv, err := ed25519.GenerateKey(rand.Reader)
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
	head0, err := VerifyDirectoryLogResponse(rawLog0, env0, dirPub, nil)
	if err != nil {
		t.Fatalf("VerifyDirectoryLogResponse 0: %v", err)
	}

	// Read-only guarantee: calling DirectoryLog after cache TTL without calling
	// EnvelopeWithLogEntry does NOT append a new entry.
	afterTTL := f.now.Add(20 * time.Second)
	logReadOnly, err := svc.DirectoryLog(context.Background(), afterTTL, 0, 10, 0)
	if err != nil {
		t.Fatalf("DirectoryLog read-only: %v", err)
	}
	if logReadOnly.TreeSize != 1 {
		t.Fatalf("expected DirectoryLog to be read-only (tree_size=1), got %d", logReadOnly.TreeSize)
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
	head1, err := VerifyDirectoryLogResponse(rawLog1, env1, dirPub, &head0)
	if err != nil {
		t.Fatalf("VerifyDirectoryLogResponse 0->1: %v", err)
	}
	if head1.TreeSize != 2 || head1.LogIndex != 1 {
		t.Fatalf("unexpected head1: %+v", head1)
	}

	// 15s cache rollover: proving inclusion of env0 (log_index=0) in tree_size=2.
	logRollover, err := svc.DirectoryLog(context.Background(), later, 0, 10, head0.TreeSize, 0)
	if err != nil {
		t.Fatalf("DirectoryLog rollover: %v", err)
	}
	rawRollover, _ := json.Marshal(logRollover)
	if _, err := VerifyDirectoryLogResponse(rawRollover, env0, dirPub, &head0); err != nil {
		t.Fatalf("VerifyDirectoryLogResponse rollover env0 in tree 2: %v", err)
	}
}

func TestStoreDirectoryLogPaginationOver256Entries(t *testing.T) {
	f := newPrivacyFixture(t, nil)
	dirPub, dirPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	var lastEnv []byte
	for i := 0; i < 260; i++ {
		env := []byte(`{"version":"dir","seq":` + time.Unix(1_800_000_000+int64(i), 0).UTC().Format("20060102150405") + `}`)
		if _, err := f.store.AppendDirectoryLog(context.Background(), env, 1_800_000_000+int64(i), f.now.Add(time.Duration(i)*time.Second)); err != nil {
			t.Fatalf("AppendDirectoryLog(%d): %v", i, err)
		}
		lastEnv = env
	}
	logResp, err := f.store.DirectoryLog(context.Background(), 0, MaxDirectoryLogPageEntries, 0)
	if err != nil {
		t.Fatalf("Store.DirectoryLog(260): %v", err)
	}
	if logResp.TreeSize != 260 || len(logResp.Entries) != MaxDirectoryLogPageEntries {
		t.Fatalf("tree_size=%d entries=%d, want 260 / %d", logResp.TreeSize, len(logResp.Entries), MaxDirectoryLogPageEntries)
	}
	if logResp.Entries[0].LogIndex != 4 || logResp.Entries[len(logResp.Entries)-1].LogIndex != 259 {
		t.Fatalf("page range = [%d..%d], want [4..259]", logResp.Entries[0].LogIndex, logResp.Entries[len(logResp.Entries)-1].LogIndex)
	}
	if err := SignDirectoryLogResponse(&logResp, dirPriv); err != nil {
		t.Fatal(err)
	}
	raw, _ := json.Marshal(logResp)
	head, err := VerifyDirectoryLogResponse(raw, lastEnv, dirPub, nil)
	if err != nil {
		t.Fatalf("VerifyDirectoryLogResponse(260) failed: %v", err)
	}
	if head.TreeSize != 260 || head.LogIndex != 259 {
		t.Fatalf("unexpected head: %+v", head)
	}
}

func TestUnattestedEnrollmentDoesNotCommit(t *testing.T) {
	f := newEnrollmentFixture(t, nil)
	if err := f.acceptClaim(); err != nil {
		t.Fatal(err)
	}
	nonce, issued, err := f.auth.BeginChallenge(f.providerID, f.session, f.now)
	if err != nil {
		t.Fatal(err)
	}
	stmt := f.statement(nonce, 1, issued)
	// No code-bound evidence: must reject and NOT commit durable enrollment.
	if err := f.auth.VerifyPosture(context.Background(), f.providerID, f.session, nonce, f.response(stmt), nil, f.now); err == nil {
		t.Fatal("expected unattested enrollment to be rejected")
	}
	if _, ok := activeEnrollment(t, f); ok {
		t.Fatal("unattested posture must not commit durable enrollment")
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

// The log stores one Merkle node per completed subtree, so an append or a read
// never needs every entry. Entries written by a coordinator without stored nodes
// are caught up on open and on append, and results match the full-log reference.
func TestStoreDirectoryLogStoredNodesMatchReference(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "relay-blind.db")
	store, err := OpenStore(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	now := time.Unix(1_800_000_000, 0)
	var hashes []string
	appendEntries := func(n int) {
		t.Helper()
		for i := 0; i < n; i++ {
			index := len(hashes)
			entry, err := store.AppendDirectoryLog(ctx, []byte("directory-"+strconv.Itoa(index)), now.Unix()+int64(index), now)
			if err != nil {
				t.Fatalf("AppendDirectoryLog(%d): %v", index, err)
			}
			hashes = append(hashes, entry.EntryHash)
			root, err := ComputeDirectoryLogRoot(hashes)
			if err != nil {
				t.Fatal(err)
			}
			if entry.LogIndex != uint64(index) || entry.RootHash != root {
				t.Fatalf("entry %d = %+v, want root %s", index, entry, root)
			}
		}
	}
	checkProofs := func() {
		t.Helper()
		size := uint64(len(hashes))
		for i := uint64(0); i < size; i++ {
			resp, err := store.DirectoryLog(ctx, 0, 4, i+1, i)
			if err != nil {
				t.Fatalf("DirectoryLog(%d): %v", i, err)
			}
			inclusion, _ := ComputeDirectoryLogInclusionProof(i, hashes)
			consistency, _ := ComputeDirectoryLogConsistencyProof(i+1, hashes)
			if resp.TreeSize != size || !reflect.DeepEqual(resp.InclusionProof, inclusion) || !reflect.DeepEqual(resp.ConsistencyProof, consistency) {
				t.Fatalf("size %d index %d: response %+v, want inclusion %v consistency %v", size, i, resp, inclusion, consistency)
			}
		}
	}
	// truncateNodes leaves the log as an older coordinator would: entries from
	// the given size on have no stored nodes.
	truncateNodes := func(size int) {
		t.Helper()
		if _, err := store.db.Exec(`DELETE FROM privacy_directory_log_nodes WHERE ((node_index+1) << level) > ?`, size); err != nil {
			t.Fatal(err)
		}
	}

	appendEntries(37)
	checkProofs()
	var nodes int
	if err := store.db.QueryRow(`SELECT COUNT(*) FROM privacy_directory_log_nodes`).Scan(&nodes); err != nil {
		t.Fatal(err)
	}
	// 18+9+4+2+1 completed subtrees.
	if nodes != 34 {
		t.Fatalf("stored nodes = %d, want 34", nodes)
	}

	truncateNodes(0)
	appendEntries(1)
	checkProofs()

	truncateNodes(21)
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}
	if store, err = OpenStore(path); err != nil {
		t.Fatal(err)
	}
	checkProofs()
	appendEntries(30)
	checkProofs()

	// Old entries are not read again: a removed early entry affects neither an
	// append nor the latest page.
	if _, err := store.db.Exec(`DELETE FROM privacy_directory_log WHERE log_index BETWEEN 2 AND 9`); err != nil {
		t.Fatal(err)
	}
	appendEntries(3)
	if _, err := store.DirectoryLog(ctx, 0, 4, 64); err != nil {
		t.Fatalf("DirectoryLog read old entries: %v", err)
	}

	// A damaged log that cannot be caught up still opens, and reads fail closed.
	truncateNodes(0)
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}
	if store, err = OpenStore(path); err != nil {
		t.Fatalf("OpenStore with a damaged log: %v", err)
	}
	if _, err := store.DirectoryLog(ctx, 0, 4, 64); !errors.Is(err, ErrStoreUnavailable) {
		t.Fatalf("DirectoryLog with a damaged log err = %v", err)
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
