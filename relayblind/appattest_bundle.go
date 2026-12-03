package relayblind

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/x509"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/augstar/macprovider-relayblind/appattest"
)

// SPEC-049 §4.13 / SPEC-049-R016 v0.9.0 buyer-side Apple App Attest trust bundle.
const (
	PrivacyCodeBoundVersion = "privacy-code-bound-v1"
	PrivacyCodeBoundDomain  = "macprovider/spec049/code-bound/v1"
	// v2 has the v1 fields under its own domain; only the attestor's v2 channel
	// produces it (SPEC-049-R035).
	PrivacyCodeBoundVersionV2         = "privacy-code-bound-v2"
	PrivacyCodeBoundDomainV2          = "macprovider/spec049/code-bound/v2"
	PrivacyCodeBoundRuntimeIdentifier = "live.malibu.provider.cli"
	PrivacyAttestorBundleIdentifier   = "tech.malibu.app"

	PrivacyAppAttestBundleVersion = "privacy-app-attest-bundle-v1"

	// MaxAppAttestLeafLifetime bounds the enrollment leaf certificate validity
	// window (Apple issues 72-hour App Attest leaf certs; cap at 7 days).
	MaxAppAttestLeafLifetime = 7 * 24 * time.Hour

	// DefaultBuyerPostureMaxAgeSeconds is the default freshness bound for
	// CodeBoundStatement.CheckedAtUnix and PostureStatement.IssuedAtUnix on the
	// buyer side (150s posture max age + 30s clock skew).
	DefaultBuyerPostureMaxAgeSeconds = int64(180)
	BuyerPostureFutureSkewSeconds    = int64(30)

	// §4.13 code-signing flag masks.
	// CS_VALID | CS_HARD | CS_KILL | CS_RUNTIME
	CodeBoundRequiredCSFlags uint64 = 0x0001_0301
	// CS_ADHOC | CS_GET_TASK_ALLOW | CS_INVALID_ALLOWED | CS_DEBUGGED
	CodeBoundForbiddenCSFlags uint64 = 0x1000_0026
)

var ErrInvalidAppAttestBundle = errors.New("relayblind: invalid app attest trust bundle")

// codeBoundDomains is the signing domain of every accepted statement version.
var codeBoundDomains = map[string]string{
	PrivacyCodeBoundVersion:   PrivacyCodeBoundDomain,
	PrivacyCodeBoundVersionV2: PrivacyCodeBoundDomainV2,
}

// CodeBoundStatement is the closed privacy-code-bound-v1 or v2 statement (§4.13).
type CodeBoundStatement struct {
	Version                  string `json:"version"`
	PrivacyClass             string `json:"privacy_class"`
	ProviderID               string `json:"provider_id"`
	AssignedSession          string `json:"assigned_session"`
	Nonce                    string `json:"nonce"`
	PostureDigest            string `json:"posture_digest"`
	SEPublicKey              string `json:"se_public_key"`
	IdentityPublicKey        string `json:"identity_public_key"`
	AppAttestKeyID           string `json:"app_attest_key_id"`
	RuntimeTeamID            string `json:"runtime_team_id"`
	RuntimeSigningIdentifier string `json:"runtime_signing_identifier"`
	RuntimeCDHash            string `json:"runtime_cdhash"`
	RuntimeCSFlags           uint64 `json:"runtime_cs_flags"`
	CheckedAtUnix            int64  `json:"checked_at_unix"`
}

var codeBoundStatementFields = []string{
	"version", "privacy_class", "provider_id", "assigned_session", "nonce", "posture_digest", "se_public_key",
	"identity_public_key", "app_attest_key_id", "runtime_team_id", "runtime_signing_identifier", "runtime_cdhash",
	"runtime_cs_flags", "checked_at_unix",
}

// Validate checks the closed §4.13 field constraints.
func (s CodeBoundStatement) Validate() error {
	if codeBoundDomains[s.Version] == "" || s.PrivacyClass != PrivacyClassV1 {
		return fmt.Errorf("%w: code-bound identity", ErrInvalidPrivacy)
	}
	if !visibleASCII(s.ProviderID, MaxIdentifierBytes) || !visibleASCII(s.AssignedSession, MaxIdentifierBytes) {
		return fmt.Errorf("%w: code-bound session", ErrInvalidPrivacy)
	}
	for _, value := range []string{s.Nonce, s.PostureDigest, s.AppAttestKeyID} {
		if _, err := decodeBase64URLFixed(value, 32); err != nil {
			return fmt.Errorf("%w: code-bound digest", ErrInvalidPrivacy)
		}
	}
	if _, err := DecodeSEPublicKey(s.SEPublicKey); err != nil {
		return fmt.Errorf("%w: code-bound secure enclave key", ErrInvalidPrivacy)
	}
	if _, err := decodeBase64URLFixed(s.IdentityPublicKey, ed25519.PublicKeySize); err != nil {
		return fmt.Errorf("%w: code-bound identity key", ErrInvalidPrivacy)
	}
	if !validTeamID(s.RuntimeTeamID) || !visibleASCII(s.RuntimeSigningIdentifier, MaxIdentifierBytes) || !validCDHash(s.RuntimeCDHash) {
		return fmt.Errorf("%w: code-bound runtime identity", ErrInvalidPrivacy)
	}
	if s.RuntimeCSFlags > 0xffff_ffff {
		return fmt.Errorf("%w: code-bound runtime flags", ErrInvalidPrivacy)
	}
	return nil
}

// Framing is the domain followed by every §4.13 field in order: strings as
// u32-framed strings, the nonce, posture digest and key id as their raw 32
// bytes, the flags as u64 and the time as i64.
func (s CodeBoundStatement) Framing() ([]byte, error) {
	if err := s.Validate(); err != nil {
		return nil, err
	}
	nonce, _ := decodeBase64URLFixed(s.Nonce, 32)
	postureDigest, _ := decodeBase64URLFixed(s.PostureDigest, 32)
	keyID, _ := decodeBase64URLFixed(s.AppAttestKeyID, 32)
	var framed bytes.Buffer
	for _, value := range []string{codeBoundDomains[s.Version], s.Version, s.PrivacyClass, s.ProviderID, s.AssignedSession} {
		if err := writeFrame(&framed, []byte(value)); err != nil {
			return nil, err
		}
	}
	for _, value := range [][]byte{nonce, postureDigest} {
		if err := writeFrame(&framed, value); err != nil {
			return nil, err
		}
	}
	for _, value := range []string{s.SEPublicKey, s.IdentityPublicKey} {
		if err := writeFrame(&framed, []byte(value)); err != nil {
			return nil, err
		}
	}
	if err := writeFrame(&framed, keyID); err != nil {
		return nil, err
	}
	for _, value := range []string{s.RuntimeTeamID, s.RuntimeSigningIdentifier, s.RuntimeCDHash} {
		if err := writeFrame(&framed, []byte(value)); err != nil {
			return nil, err
		}
	}
	writeU64(&framed, s.RuntimeCSFlags)
	writeI64(&framed, s.CheckedAtUnix)
	return framed.Bytes(), nil
}

// ParseCodeBoundStatement decodes the closed §4.13 statement.
func ParseCodeBoundStatement(raw []byte) (CodeBoundStatement, error) {
	var value CodeBoundStatement
	if err := decodeClosed(raw, &value, codeBoundStatementFields); err != nil {
		return CodeBoundStatement{}, fmt.Errorf("%w: %v", ErrInvalidPrivacy, err)
	}
	if err := value.Validate(); err != nil {
		return CodeBoundStatement{}, err
	}
	return value, nil
}

// PrivacyAppAttestBundle carries the Apple App Attest attestation statement
// (including its x5c certificate chain), the App Attest assertion over the
// code-bound statement, and the verified posture statement so buyer clients
// independently anchor trust in Apple App Attest (SPEC-049-R016 v0.9.0).
type PrivacyAppAttestBundle struct {
	Version            string             `json:"version"`
	AttestationObject  string             `json:"attestation_object"`
	ClientDataHash     string             `json:"client_data_hash"`
	EnrolledAtUnix     int64              `json:"enrolled_at_unix"`
	AppID              string             `json:"app_id"`
	KeyID              string             `json:"key_id"`
	CodeBoundStatement CodeBoundStatement `json:"code_bound_statement"`
	Assertion          string             `json:"assertion"`
	PostureStatement   PostureStatement   `json:"posture_statement"`
}

// Validate checks the structural encoding of the trust bundle.
func (b PrivacyAppAttestBundle) Validate() error {
	if b.Version != PrivacyAppAttestBundleVersion {
		return fmt.Errorf("%w: version", ErrInvalidAppAttestBundle)
	}
	if b.EnrolledAtUnix <= 0 {
		return fmt.Errorf("%w: enrolled_at_unix", ErrInvalidAppAttestBundle)
	}
	teamID, bundleID, ok := splitAppID(b.AppID)
	if !ok || !validTeamID(teamID) || !visibleASCII(bundleID, MaxIdentifierBytes) {
		return fmt.Errorf("%w: app_id", ErrInvalidAppAttestBundle)
	}
	attestation, err := decodeBase64URL(b.AttestationObject)
	if err != nil || len(attestation) == 0 || len(attestation) > appattest.MaxAttestationBytes {
		return fmt.Errorf("%w: attestation_object", ErrInvalidAppAttestBundle)
	}
	if _, err := decodeBase64URLFixed(b.ClientDataHash, sha256.Size); err != nil {
		return fmt.Errorf("%w: client_data_hash", ErrInvalidAppAttestBundle)
	}
	if _, err := decodeBase64URLFixed(b.KeyID, appattest.KeyIDBytes); err != nil {
		return fmt.Errorf("%w: key_id", ErrInvalidAppAttestBundle)
	}
	assertion, err := decodeBase64URL(b.Assertion)
	if err != nil || len(assertion) == 0 || len(assertion) > appattest.MaxAssertionBytes {
		return fmt.Errorf("%w: assertion", ErrInvalidAppAttestBundle)
	}
	if err := b.CodeBoundStatement.Validate(); err != nil {
		return fmt.Errorf("%w: code_bound_statement: %v", ErrInvalidAppAttestBundle, err)
	}
	if err := b.PostureStatement.validate(); err != nil {
		return fmt.Errorf("%w: posture_statement: %v", ErrInvalidAppAttestBundle, err)
	}
	return nil
}

func splitAppID(appID string) (teamID, bundleID string, ok bool) {
	dot := strings.IndexByte(appID, '.')
	if dot <= 0 || dot+1 >= len(appID) {
		return "", "", false
	}
	return appID[:dot], appID[dot+1:], true
}

// BuyerAppAttestVerifyInput specifies the buyer-pinned trust anchors and
// reservation bindings checked against a PrivacyAppAttestBundle.
type BuyerAppAttestVerifyInput struct {
	ExpectedIdentityPublicKey      string
	ExpectedSEPublicKeyFingerprint string
	ExpectedKeyRecordDigest        string
	ExpectedCodeCDHash             string
	ExpectedBinaryVersion          string
	// ExpectedTeamID, ExpectedBundleID, and ExpectedAppID constrain the Apple
	// App ID (<team_id>.<bundle_id>). An explicit Team ID (via ExpectedTeamID
	// or ExpectedAppID) is REQUIRED; wildcard team IDs are rejected.
	// If ExpectedAppID is empty, ExpectedBundleID defaults to "tech.malibu.app".
	ExpectedTeamID   string
	ExpectedBundleID string
	ExpectedAppID    string
	// MaxPostureAgeSeconds bounds the age of CheckedAtUnix and IssuedAtUnix
	// against Now; zero defaults to DefaultBuyerPostureMaxAgeSeconds (180s).
	MaxPostureAgeSeconds int64
	// ApprovedCDHashes, when non-nil, requires the attested runtime
	// (team_id, signing_identifier, code_cdhash, binary_version) to appear in
	// the offline-signed approved cdhash list.
	ApprovedCDHashes *ApprovedCDHashList
	// Root overrides the compiled Apple App Attestation Root CA (for unit tests
	// only). Nil uses appattest.AppleRoot().
	Root *x509.Certificate
	Now  time.Time
}

// VerifyPrivacyAppAttestBundle performs full buyer-side verification of the
// provider's Apple App Attest certificate chain (at enrolled_at_unix, handling
// Apple's 72-hour leaf cert lifetime), nonce/identity/SE-key binding, pinned
// Team ID & App ID, code-bound assertion, posture freshness against now, and
// optional offline-signed approved cdhash list (SPEC-049-R016 v0.9.0).
func VerifyPrivacyAppAttestBundle(bundle PrivacyAppAttestBundle, in BuyerAppAttestVerifyInput) error {
	if err := bundle.Validate(); err != nil {
		return err
	}
	teamID, bundleID, ok := splitAppID(bundle.AppID)
	if !ok {
		return fmt.Errorf("%w: app_id", ErrInvalidAppAttestBundle)
	}
	if in.ExpectedAppID != "" {
		expTeam, _, expOK := splitAppID(in.ExpectedAppID)
		if !expOK || !validTeamID(expTeam) {
			return fmt.Errorf("%w: expected_app_id invalid", ErrInvalidAppAttestBundle)
		}
		if bundle.AppID != in.ExpectedAppID {
			return fmt.Errorf("%w: app_id mismatch", ErrInvalidAppAttestBundle)
		}
	} else {
		if !validTeamID(in.ExpectedTeamID) {
			return fmt.Errorf("%w: pinned team_id required", ErrInvalidAppAttestBundle)
		}
		wantBundle := in.ExpectedBundleID
		if wantBundle == "" {
			wantBundle = PrivacyAttestorBundleIdentifier
		}
		if bundleID != wantBundle {
			return fmt.Errorf("%w: bundle_id mismatch", ErrInvalidAppAttestBundle)
		}
		if teamID != in.ExpectedTeamID {
			return fmt.Errorf("%w: team_id mismatch", ErrInvalidAppAttestBundle)
		}
	}

	root := in.Root
	if root == nil {
		pinned, err := appattest.AppleRoot()
		if err != nil {
			return fmt.Errorf("%w: apple root unavailable: %v", ErrInvalidAppAttestBundle, err)
		}
		root = pinned
	}
	now := in.Now
	if now.IsZero() {
		now = time.Now().UTC()
	}
	if bundle.EnrolledAtUnix > now.Unix()+BuyerPostureFutureSkewSeconds {
		return fmt.Errorf("%w: enrolled_at_unix in the future", ErrInvalidAppAttestBundle)
	}
	enrolledAt := time.Unix(bundle.EnrolledAtUnix, 0).UTC()

	attestationRaw, _ := decodeBase64URL(bundle.AttestationObject)
	clientDataHash, _ := decodeBase64URLFixed(bundle.ClientDataHash, sha256.Size)
	keyIDRaw, _ := decodeBase64URLFixed(bundle.KeyID, appattest.KeyIDBytes)
	assertionRaw, _ := decodeBase64URL(bundle.Assertion)

	// 1. Verify Apple App Attest X.509 certificate chain against Apple Root CA
	// (or test root) at enrolled_at_unix (Apple leaf certs expire after 72h),
	// nonce extension, rpIdHash (App ID), production AAGUID, keyId == SHA-256(leaf key),
	// and SIP + Full Security ACL.
	attestedKey, err := appattest.VerifyAttestation(appattest.AttestationInput{
		Attestation:    attestationRaw,
		KeyID:          keyIDRaw,
		ClientDataHash: clientDataHash,
		AppID:          bundle.AppID,
		Now:            enrolledAt,
		Root:           root,
	})
	if err != nil {
		return fmt.Errorf("%w: attestation verification failed: %v", ErrInvalidAppAttestBundle, err)
	}
	if attestedKey.LeafNotAfter.Before(attestedKey.LeafNotBefore) ||
		attestedKey.LeafNotAfter.Sub(attestedKey.LeafNotBefore) > MaxAppAttestLeafLifetime ||
		enrolledAt.Before(attestedKey.LeafNotBefore) || enrolledAt.After(attestedKey.LeafNotAfter) {
		return fmt.Errorf("%w: leaf certificate validity window invalid", ErrInvalidAppAttestBundle)
	}

	// 2. Verify posture statement required hardening flags, freshness, and reservation bindings.
	posture := bundle.PostureStatement
	maxAge := in.MaxPostureAgeSeconds
	if maxAge <= 0 {
		maxAge = DefaultBuyerPostureMaxAgeSeconds
	}
	if posture.IssuedAtUnix > now.Unix()+BuyerPostureFutureSkewSeconds || now.Unix()-posture.IssuedAtUnix > maxAge {
		return fmt.Errorf("%w: posture issued_at_unix stale or future", ErrInvalidAppAttestBundle)
	}
	if !posture.HardenedRuntime || !posture.LibraryValidation || posture.GetTaskAllow ||
		posture.CSDebugged || posture.PTraced || !posture.PTDenyAttachApplied ||
		!posture.CoreDumpsDisabled || !posture.SIPEnabled || !posture.DiagnosticEnvClear ||
		!posture.KVDiskTierDisabled || posture.RuntimeSource != PrivacyRuntimeSource {
		return fmt.Errorf("%w: posture hardening flags not satisfied", ErrInvalidAppAttestBundle)
	}
	if posture.SigningIdentifier != PrivacyCodeBoundRuntimeIdentifier || posture.TeamID != teamID {
		return fmt.Errorf("%w: posture runtime identity mismatch", ErrInvalidAppAttestBundle)
	}
	if in.ExpectedKeyRecordDigest != "" && !contains(posture.PrivacyKeyRecordDigests, in.ExpectedKeyRecordDigest) {
		return fmt.Errorf("%w: reserved key record digest not listed in posture", ErrInvalidAppAttestBundle)
	}
	if in.ExpectedCodeCDHash != "" && posture.CodeCDHash != in.ExpectedCodeCDHash {
		return fmt.Errorf("%w: posture code_cdhash mismatch", ErrInvalidAppAttestBundle)
	}
	if in.ExpectedBinaryVersion != "" && posture.BinaryVersion != in.ExpectedBinaryVersion {
		return fmt.Errorf("%w: posture binary_version mismatch", ErrInvalidAppAttestBundle)
	}

	// 3. Verify CodeBoundStatement binds posture digest, nonce, identity key,
	// SE public key, runtime team/signing_identifier/cdhash, freshness, and required CS flags.
	postureFraming, err := posture.Framing()
	if err != nil {
		return fmt.Errorf("%w: posture framing: %v", ErrInvalidAppAttestBundle, err)
	}
	postureDigest := sha256.Sum256(postureFraming)
	cb := bundle.CodeBoundStatement
	if cb.CheckedAtUnix > now.Unix()+BuyerPostureFutureSkewSeconds || now.Unix()-cb.CheckedAtUnix > maxAge {
		return fmt.Errorf("%w: code-bound checked_at_unix stale or future", ErrInvalidAppAttestBundle)
	}
	if cb.ProviderID != posture.ProviderID || cb.AssignedSession != posture.AssignedSession || cb.Nonce != posture.Nonce {
		return fmt.Errorf("%w: code-bound session or nonce mismatch", ErrInvalidAppAttestBundle)
	}
	if subtle.ConstantTimeCompare([]byte(cb.PostureDigest), []byte(encodeBase64URL(postureDigest[:]))) != 1 {
		return fmt.Errorf("%w: code-bound posture_digest mismatch", ErrInvalidAppAttestBundle)
	}
	if in.ExpectedIdentityPublicKey != "" && subtle.ConstantTimeCompare([]byte(cb.IdentityPublicKey), []byte(in.ExpectedIdentityPublicKey)) != 1 {
		return fmt.Errorf("%w: code-bound identity_public_key mismatch", ErrInvalidAppAttestBundle)
	}
	if in.ExpectedSEPublicKeyFingerprint != "" {
		seRaw, err := DecodeSEPublicKey(cb.SEPublicKey)
		if err != nil {
			return fmt.Errorf("%w: code-bound se_public_key invalid", ErrInvalidAppAttestBundle)
		}
		if subtle.ConstantTimeCompare([]byte(PublicKeyFingerprint(seRaw)), []byte(in.ExpectedSEPublicKeyFingerprint)) != 1 {
			return fmt.Errorf("%w: code-bound se_public_key fingerprint mismatch", ErrInvalidAppAttestBundle)
		}
	}
	if subtle.ConstantTimeCompare([]byte(cb.AppAttestKeyID), []byte(bundle.KeyID)) != 1 {
		return fmt.Errorf("%w: code-bound app_attest_key_id mismatch", ErrInvalidAppAttestBundle)
	}
	if cb.RuntimeSigningIdentifier != PrivacyCodeBoundRuntimeIdentifier ||
		cb.RuntimeTeamID != teamID ||
		cb.RuntimeCDHash != posture.CodeCDHash ||
		cb.RuntimeCSFlags&CodeBoundRequiredCSFlags != CodeBoundRequiredCSFlags ||
		cb.RuntimeCSFlags&CodeBoundForbiddenCSFlags != 0 {
		return fmt.Errorf("%w: code-bound runtime identity or cs flags invalid", ErrInvalidAppAttestBundle)
	}

	// 4. Verify App Attest assertion signature over SHA-256(CodeBoundStatement.Framing())
	// using the Apple-attested leaf P-256 public key.
	cbFraming, err := cb.Framing()
	if err != nil {
		return fmt.Errorf("%w: code-bound framing: %v", ErrInvalidAppAttestBundle, err)
	}
	cbClientDataHash := sha256.Sum256(cbFraming)
	counter, err := appattest.VerifyAssertion(appattest.AssertionInput{
		Assertion:      assertionRaw,
		PublicKey:      attestedKey.PublicKey,
		ClientDataHash: cbClientDataHash[:],
		AppID:          bundle.AppID,
	})
	if err != nil || counter == 0 {
		return fmt.Errorf("%w: assertion verification failed", ErrInvalidAppAttestBundle)
	}

	// 5. Verify attested code_cdhash against offline-signed approved cdhash list.
	if in.ApprovedCDHashes != nil {
		if !in.ApprovedCDHashes.Contains(posture.TeamID, posture.SigningIdentifier, posture.CodeCDHash, posture.BinaryVersion) {
			return fmt.Errorf("%w: code_cdhash not in offline-signed approved cdhash list", ErrInvalidAppAttestBundle)
		}
	}
	return nil
}
