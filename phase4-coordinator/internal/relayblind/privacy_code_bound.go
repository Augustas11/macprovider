package relayblind

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/appattest"
)

// SPEC-049 §4.13 / SPEC-049-R033 code-bound posture evidence.
const (
	// MaxPrivacyCodeBoundEvidenceBytes caps one encoded evidence message.
	MaxPrivacyCodeBoundEvidenceBytes = 8192

	privacyCodeBoundEvidenceType   = "privacy_code_bound_evidence"
	privacyCodeBoundEvidenceTypeV2 = "privacy_code_bound_evidence_v2"
	// codeBoundCheckSkewSeconds is the ±window for checked_at_unix.
	codeBoundCheckSkewSeconds = int64(30)
)

// §4.13 code-signing flag masks.
const (
	// csRequiredFlags is CS_VALID | CS_HARD | CS_KILL | CS_RUNTIME.
	csRequiredFlags uint64 = 0x0001_0301
	// csForbiddenFlags is CS_ADHOC | CS_GET_TASK_ALLOW | CS_INVALID_ALLOWED |
	// CS_DEBUGGED.
	csForbiddenFlags uint64 = 0x1000_0026
)

// Code-bound rejection reasons (SPEC-049-R033). They label one log line and
// one metric; none is buyer-facing and none names a provider or key.
const (
	CodeBoundRejectEvidenceInvalid         = "evidence_invalid"
	CodeBoundRejectBindingMismatch         = "binding_mismatch"
	CodeBoundRejectRuntimeIdentityMismatch = "runtime_identity_mismatch"
	CodeBoundRejectClockSkew               = "clock_skew"
	CodeBoundRejectRecordUnavailable       = "record_unavailable"
	CodeBoundRejectRecordMissing           = "record_missing"
	CodeBoundRejectKeyMismatch             = "key_mismatch"
	CodeBoundRejectAssertionInvalid        = "assertion_invalid"
	CodeBoundRejectCounterNotIncreasing    = "counter_not_increasing"
	CodeBoundRejectStoreUnavailable        = "store_unavailable"
	CodeBoundRejectAttestationMissing      = "attestation_missing"
)

// CodeBoundRejectReasons is the closed reason set.
func CodeBoundRejectReasons() []string {
	return []string{
		CodeBoundRejectEvidenceInvalid, CodeBoundRejectBindingMismatch, CodeBoundRejectRuntimeIdentityMismatch,
		CodeBoundRejectClockSkew, CodeBoundRejectRecordUnavailable, CodeBoundRejectRecordMissing,
		CodeBoundRejectKeyMismatch, CodeBoundRejectAssertionInvalid, CodeBoundRejectCounterNotIncreasing,
		CodeBoundRejectStoreUnavailable, CodeBoundRejectAttestationMissing,
	}
}

// CodeBoundEvidence is one parsed privacy_code_bound_evidence message.
type CodeBoundEvidence struct {
	Statement CodeBoundStatement
	Assertion []byte
}

type codeBoundEvidenceWire struct {
	Type      string          `json:"type"`
	Version   int             `json:"version"`
	Statement json.RawMessage `json:"statement"`
	Assertion string          `json:"assertion"`
}

// codeBoundEvidenceVersions is the statement version each message type carries.
var codeBoundEvidenceVersions = map[string]string{
	privacyCodeBoundEvidenceType:   PrivacyCodeBoundVersion,
	privacyCodeBoundEvidenceTypeV2: PrivacyCodeBoundVersionV2,
}

// ParseCodeBoundEvidence decodes the closed §4.13 message.
func ParseCodeBoundEvidence(raw []byte) (CodeBoundEvidence, error) {
	if len(raw) == 0 || len(raw) > MaxPrivacyCodeBoundEvidenceBytes {
		return CodeBoundEvidence{}, ErrInvalidPrivacy
	}
	var wire codeBoundEvidenceWire
	if err := decodeClosed(raw, &wire, []string{"type", "version", "statement", "assertion"}); err != nil {
		return CodeBoundEvidence{}, fmt.Errorf("%w: %v", ErrInvalidPrivacy, err)
	}
	statementVersion, known := codeBoundEvidenceVersions[wire.Type]
	if !known || wire.Version != 1 {
		return CodeBoundEvidence{}, ErrInvalidPrivacy
	}
	statement := bytesTrimSpace(wire.Statement)
	if len(statement) == 0 || statement[0] != '{' {
		return CodeBoundEvidence{}, ErrInvalidPrivacy
	}
	parsed, err := ParseCodeBoundStatement(statement)
	if err != nil {
		return CodeBoundEvidence{}, err
	}
	if parsed.Version != statementVersion {
		return CodeBoundEvidence{}, fmt.Errorf("%w: code-bound statement version", ErrInvalidPrivacy)
	}
	assertion, err := base64.RawURLEncoding.Strict().DecodeString(wire.Assertion)
	if err != nil || len(assertion) == 0 || len(assertion) > appattest.MaxAssertionBytes || encodeBase64URL(assertion) != wire.Assertion {
		return CodeBoundEvidence{}, fmt.Errorf("%w: code-bound assertion", ErrInvalidPrivacy)
	}
	return CodeBoundEvidence{Statement: parsed, Assertion: assertion}, nil
}

// AppAttestKeyLookup reads a provider's SPEC-033 App Attest record: the key
// id and the attested 65-byte uncompressed P-256 public key (nil for a row
// recorded before SPEC-033 v0.9.0). ok is false when the provider has none.
type AppAttestKeyLookup func(ctx context.Context, providerID string) (keyID, publicKey []byte, ok bool, err error)

// AppAttestAttestationLookup reads the stored Apple App Attest attestation
// object (CBOR containing x5c cert chain), client_data_hash, and
// enrolled_at_unix of a provider's key (canonical base64url key id), so
// reservations carry the buyer-verifiable trust bundle (SPEC-049-R016). It
// defaults to the relay-blind store. Without a match no posture is code-bound.
type AppAttestAttestationLookup func(ctx context.Context, providerID, keyID string) (attestationObject, clientDataHash []byte, enrolledAtUnix int64, ok bool, err error)

// CodeBoundConfig wires SPEC-049-R033: the SPEC-033 record reader and the
// App Attest team and bundle the coordinator already pins for SPEC-033.
type CodeBoundConfig struct {
	Lookup            AppAttestKeyLookup
	AttestationLookup AppAttestAttestationLookup
	TeamID            string
	BundleID          string
}

type codeBoundVerifier struct {
	lookup            AppAttestKeyLookup
	attestationLookup AppAttestAttestationLookup
	teamID            string
	appID             string

	// SPEC-033 records are append-only per provider (migration 034). The
	// latest complete record per provider is cached in memory and invalidated
	// on key rotation or refreshed once on a cached key-id mismatch; a missing
	// or older row is read again next time. Bounded so it cannot grow without
	// limit.
	mu    sync.Mutex
	cache map[string]recordedAppAttestKey
}

type recordedAppAttestKey struct {
	keyID     []byte
	publicKey []byte
}

// maxCodeBoundRecordCache bounds the per-provider record cache.
const maxCodeBoundRecordCache = 65536

func (v *codeBoundVerifier) invalidate(providerID string) {
	v.mu.Lock()
	delete(v.cache, providerID)
	v.mu.Unlock()
}

func (v *codeBoundVerifier) record(ctx context.Context, providerID string) (recordedAppAttestKey, bool, bool, error) {
	v.mu.Lock()
	cached, hit := v.cache[providerID]
	v.mu.Unlock()
	if hit {
		return cached, true, true, nil
	}
	rec, ok, err := v.refreshRecord(ctx, providerID)
	return rec, ok, false, err
}

func (v *codeBoundVerifier) refreshRecord(ctx context.Context, providerID string) (recordedAppAttestKey, bool, error) {
	keyID, publicKey, ok, err := v.lookup(ctx, providerID)
	if err != nil || !ok || len(publicKey) == 0 {
		return recordedAppAttestKey{}, ok, err
	}
	record := recordedAppAttestKey{keyID: append([]byte(nil), keyID...), publicKey: append([]byte(nil), publicKey...)}
	v.mu.Lock()
	if _, exists := v.cache[providerID]; exists || len(v.cache) < maxCodeBoundRecordCache {
		v.cache[providerID] = record
	}
	v.mu.Unlock()
	return record, true, nil
}

// InvalidateCodeBoundKeyCache drops any cached App Attest key record for
// providerID so a newly rotated key is read on the next posture evaluation.
func (a *PrivacyAuthority) InvalidateCodeBoundKeyCache(providerID string) {
	if a == nil || providerID == "" {
		return
	}
	if verifier := a.codeBound.Load(); verifier != nil {
		verifier.invalidate(providerID)
	}
}

// PrivacyCodeBoundMetrics is optionally implemented by PrivacyMetrics to
// count code-bound rejections by their closed reason.
type PrivacyCodeBoundMetrics interface {
	IncPrivacyCodeBoundRejection(reason string)
}

// PrivacyCodeBoundVerifiedMetrics is optionally implemented by PrivacyMetrics
// to count verified statements by version, which shows when every provider
// sends v2 (SPEC-049-R033).
type PrivacyCodeBoundVerifiedMetrics interface {
	IncPrivacyCodeBoundVerified(statementVersion string)
}

// UseCodeBound enables SPEC-049-R033 verification. Without it every posture
// is device-bound. It refuses an incomplete configuration instead of
// verifying against an empty App ID.
func (a *PrivacyAuthority) UseCodeBound(cfg CodeBoundConfig) error {
	if a == nil {
		return ErrStoreUnavailable
	}
	teamID := strings.TrimSpace(cfg.TeamID)
	bundleID := strings.TrimSpace(cfg.BundleID)
	if cfg.Lookup == nil || !validTeamID(teamID) || bundleID == "" {
		return errors.New("relayblind: code-bound privacy needs the App Attest record reader, team id, and bundle id")
	}
	attLookup := cfg.AttestationLookup
	if attLookup == nil {
		attLookup = a.store.LookupAppAttestAttestation
	}
	a.codeBound.Store(&codeBoundVerifier{
		lookup:            cfg.Lookup,
		attestationLookup: attLookup,
		teamID:            teamID,
		appID:             teamID + "." + bundleID,
		cache:             make(map[string]recordedAppAttestKey),
	})
	return nil
}

// CodeBoundOutcome is the label a verified posture earned and, when evidence
// was present but refused, the closed reason.
type CodeBoundOutcome struct {
	Assurance string
	Reason    string
	Bundle    *PrivacyAppAttestBundle
	// V2Verified reports whether the posture's v2 statement also verified, and
	// V2Reason why a v2 statement that was sent did not.
	V2Verified bool
	V2Reason   string
}

// evaluateCodeBoundBoth evaluates the v1 message, then the v2 message, which is
// the order their assertion counters increase in. Until v1 is retired only v1
// decides the label, so a buyer that predates v2 never meets a v2 bundle; v2
// is verified to show when every provider sends it (SPEC-049-R033).
func (a *PrivacyAuthority) evaluateCodeBoundBoth(ctx context.Context, providerID, session string, statement PostureStatement, framing []byte, sePin []byte, idPub ed25519.PublicKey, evidence, evidenceV2 []byte, now time.Time) CodeBoundOutcome {
	outcome := a.evaluateCodeBound(ctx, providerID, session, statement, framing, sePin, idPub, evidence, now)
	v2 := a.evaluateCodeBound(ctx, providerID, session, statement, framing, sePin, idPub, evidenceV2, now)
	outcome.V2Verified = v2.Assurance == PrivacyAssuranceCodeBound
	outcome.V2Reason = v2.Reason
	return outcome
}

// evaluateCodeBound applies SPEC-049-R033 to evidence held for a posture
// that already passed every device-bound check. It never quarantines and
// never touches eligibility: a failure only withholds the label.
func (a *PrivacyAuthority) evaluateCodeBound(ctx context.Context, providerID, session string, statement PostureStatement, framing []byte, sePin []byte, idPub ed25519.PublicKey, raw []byte, now time.Time) CodeBoundOutcome {
	deviceBound := func(reason string) CodeBoundOutcome {
		if m, ok := a.observer().(PrivacyCodeBoundMetrics); ok && reason != "" {
			m.IncPrivacyCodeBoundRejection(reason)
		}
		return CodeBoundOutcome{Assurance: PrivacyAssurance, Reason: reason}
	}
	if len(raw) == 0 {
		return CodeBoundOutcome{Assurance: PrivacyAssurance}
	}
	verifier := a.codeBound.Load()
	if verifier == nil {
		return deviceBound(CodeBoundRejectRecordUnavailable)
	}
	evidence, err := ParseCodeBoundEvidence(raw)
	if err != nil {
		return deviceBound(CodeBoundRejectEvidenceInvalid)
	}
	cb := evidence.Statement
	postureDigest := sha256.Sum256(framing)
	if cb.ProviderID != providerID || cb.AssignedSession != session || cb.ProviderID != statement.ProviderID ||
		cb.AssignedSession != statement.AssignedSession || cb.Nonce != statement.Nonce ||
		cb.PostureDigest != encodeBase64URL(postureDigest[:]) {
		return deviceBound(CodeBoundRejectBindingMismatch)
	}
	cbSE, errSE := DecodeSEPublicKey(cb.SEPublicKey)
	cbID, errID := decodeBase64URLFixed(cb.IdentityPublicKey, ed25519.PublicKeySize)
	if errSE != nil || errID != nil || subtle.ConstantTimeCompare(cbSE, sePin) != 1 || subtle.ConstantTimeCompare(cbID, idPub) != 1 {
		return deviceBound(CodeBoundRejectBindingMismatch)
	}
	if cb.RuntimeSigningIdentifier != PrivacyCodeBoundRuntimeIdentifier || statement.SigningIdentifier != PrivacyCodeBoundRuntimeIdentifier ||
		cb.RuntimeTeamID != statement.TeamID || cb.RuntimeTeamID != verifier.teamID || cb.RuntimeCDHash != statement.CodeCDHash ||
		cb.RuntimeCSFlags&csRequiredFlags != csRequiredFlags || cb.RuntimeCSFlags&csForbiddenFlags != 0 {
		return deviceBound(CodeBoundRejectRuntimeIdentityMismatch)
	}
	if abs64(now.Unix()-cb.CheckedAtUnix) > codeBoundCheckSkewSeconds {
		return deviceBound(CodeBoundRejectClockSkew)
	}
	record, ok, fromCache, err := verifier.record(ctx, providerID)
	switch {
	case err != nil:
		return deviceBound(CodeBoundRejectRecordUnavailable)
	case !ok || len(record.publicKey) == 0:
		return deviceBound(CodeBoundRejectRecordMissing)
	}
	claimedKeyID, _ := decodeBase64URLFixed(cb.AppAttestKeyID, 32)
	if fromCache && subtle.ConstantTimeCompare(record.keyID, claimedKeyID) != 1 {
		refreshed, rOK, rErr := verifier.refreshRecord(ctx, providerID)
		switch {
		case rErr != nil:
			return deviceBound(CodeBoundRejectRecordUnavailable)
		case !rOK || len(refreshed.publicKey) == 0:
			return deviceBound(CodeBoundRejectRecordMissing)
		}
		record = refreshed
	}
	keyID, publicKey := record.keyID, record.publicKey
	keyDigest := sha256.Sum256(publicKey)
	if subtle.ConstantTimeCompare(keyID, claimedKeyID) != 1 || subtle.ConstantTimeCompare(keyDigest[:], keyID) != 1 {
		return deviceBound(CodeBoundRejectKeyMismatch)
	}
	cbFraming, err := cb.Framing()
	if err != nil {
		return deviceBound(CodeBoundRejectEvidenceInvalid)
	}
	clientDataHash := sha256.Sum256(cbFraming)
	counter, err := appattest.VerifyAssertion(appattest.AssertionInput{
		Assertion:      evidence.Assertion,
		PublicKey:      publicKey,
		ClientDataHash: clientDataHash[:],
		AppID:          verifier.appID,
	})
	if err != nil {
		return deviceBound(CodeBoundRejectAssertionInvalid)
	}
	if counter == 0 {
		return deviceBound(CodeBoundRejectCounterNotIncreasing)
	}
	advanced, err := a.store.AdvanceAppAttestCounter(ctx, cb.AppAttestKeyID, providerID, counter, now)
	switch {
	case err != nil:
		return deviceBound(CodeBoundRejectStoreUnavailable)
	case !advanced:
		return deviceBound(CodeBoundRejectCounterNotIncreasing)
	}
	// A buyer can only check the label with the stored attestation, so a posture
	// without one does not earn it.
	attObj, attClientHash, enrolledAtUnix, ok, err := verifier.attestationLookup(ctx, providerID, cb.AppAttestKeyID)
	switch {
	case err != nil:
		return deviceBound(CodeBoundRejectStoreUnavailable)
	case !ok:
		return deviceBound(CodeBoundRejectAttestationMissing)
	}
	bundle := PrivacyAppAttestBundle{
		Version:            PrivacyAppAttestBundleVersion,
		AttestationObject:  encodeBase64URL(attObj),
		ClientDataHash:     encodeBase64URL(attClientHash),
		EnrolledAtUnix:     enrolledAtUnix,
		AppID:              verifier.appID,
		KeyID:              cb.AppAttestKeyID,
		CodeBoundStatement: cb,
		Assertion:          encodeBase64URL(evidence.Assertion),
		PostureStatement:   statement,
	}
	if bundle.Validate() != nil {
		return deviceBound(CodeBoundRejectAttestationMissing)
	}
	if m, ok := a.observer().(PrivacyCodeBoundVerifiedMetrics); ok {
		m.IncPrivacyCodeBoundVerified(cb.Version)
	}
	return CodeBoundOutcome{Assurance: PrivacyAssuranceCodeBound, Bundle: &bundle}
}

// AdvanceAppAttestCounter durably records counter as the last App Attest
// assertion counter of keyID (canonical base64url), only when it is strictly
// greater than the stored one and the key belongs to providerID. It reports
// whether exactly one row changed (SPEC-049-R033 item 7).
func (s *Store) AdvanceAppAttestCounter(ctx context.Context, keyID, providerID string, counter uint32, now time.Time) (bool, error) {
	if s == nil || s.db == nil {
		return false, ErrStoreUnavailable
	}
	if counter == 0 || providerID == "" {
		return false, nil
	}
	res, err := s.db.ExecContext(ctx, `
INSERT INTO privacy_app_attest_counters(app_attest_key_id, provider_id, last_counter, updated_at_unix) VALUES(?,?,?,?)
ON CONFLICT(app_attest_key_id) DO UPDATE SET last_counter=excluded.last_counter, updated_at_unix=excluded.updated_at_unix
WHERE privacy_app_attest_counters.last_counter < excluded.last_counter
  AND privacy_app_attest_counters.provider_id = excluded.provider_id`, keyID, providerID, int64(counter), now.Unix())
	if err != nil {
		return false, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return false, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	return n == 1, nil
}
