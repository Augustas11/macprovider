package relayblind

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"regexp"
)

// The field rules mirror SPEC-025 §6.2.1 and scripts/provider-code-identity.py.
var (
	releaseIdentityVersion = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+$`)
	releaseIdentityHex64   = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

// ValidReleaseVersion reports whether value is X.Y.Z.
func ValidReleaseVersion(value string) bool {
	return releaseIdentityVersion.MatchString(value)
}

// ParseReleaseSigningPublicKey parses the PEM SubjectPublicKeyInfo P-256 key
// that signs pearl-release.json.
func ParseReleaseSigningPublicKey(raw []byte) (*ecdsa.PublicKey, error) {
	block, rest := pem.Decode(raw)
	if block == nil || block.Type != "PUBLIC KEY" || len(bytes.TrimSpace(rest)) != 0 {
		return nil, errors.New("relayblind: release signing key must be one PEM PUBLIC KEY block")
	}
	parsed, err := x509.ParsePKIXPublicKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("relayblind: release signing key: %w", err)
	}
	key, ok := parsed.(*ecdsa.PublicKey)
	if !ok || key.Curve != elliptic.P256() {
		return nil, errors.New("relayblind: release signing key must be P-256")
	}
	return key, nil
}

// VerifyReleaseCodeIdentity verifies the DER ECDSA-P256-SHA256 signature over
// the exact pearl-release.json bytes and returns the build it approves
// (SPEC-049-R027). Other metadata fields are ignored.
func VerifyReleaseCodeIdentity(payload, signature []byte, key *ecdsa.PublicKey) (ApprovedCDHashEntry, error) {
	digest := sha256.Sum256(payload)
	if key == nil || !ecdsa.VerifyASN1(key, digest[:], signature) {
		return ApprovedCDHashEntry{}, errors.New("relayblind: release signature")
	}
	if err := rejectDuplicateJSONKeys(payload); err != nil {
		return ApprovedCDHashEntry{}, err
	}
	var metadata map[string]json.RawMessage
	if err := json.Unmarshal(payload, &metadata); err != nil {
		return ApprovedCDHashEntry{}, err
	}
	raw, ok := metadata["provider_code_identity"]
	if !ok {
		return ApprovedCDHashEntry{}, errors.New("relayblind: no provider_code_identity")
	}
	var identity struct {
		Asset             string            `json:"asset"`
		Member            string            `json:"member"`
		BinaryVersion     string            `json:"binary_version"`
		BinarySHA256      string            `json:"binary_sha256"`
		TeamID            string            `json:"team_id"`
		SigningIdentifier string            `json:"signing_identifier"`
		Slices            []json.RawMessage `json:"slices"`
	}
	if err := decodeClosed(raw, &identity, []string{"asset", "member", "binary_version", "binary_sha256", "team_id", "signing_identifier", "slices"}); err != nil {
		return ApprovedCDHashEntry{}, err
	}
	if !ValidReleaseVersion(identity.BinaryVersion) || identity.Asset != "macprovider-cli-v"+identity.BinaryVersion+"-darwin-arm64.tar.gz" ||
		identity.Member != "macprovider-cli" || !releaseIdentityHex64.MatchString(identity.BinarySHA256) || !validTeamID(identity.TeamID) ||
		identity.SigningIdentifier != PrivacyCodeBoundRuntimeIdentifier || len(identity.Slices) != 1 {
		return ApprovedCDHashEntry{}, errors.New("relayblind: provider_code_identity fields")
	}
	var slice struct {
		Arch       string `json:"arch"`
		CodeCDHash string `json:"code_cdhash"`
	}
	if err := decodeClosed(identity.Slices[0], &slice, []string{"arch", "code_cdhash"}); err != nil {
		return ApprovedCDHashEntry{}, err
	}
	if slice.Arch != "arm64" || !validCDHash(slice.CodeCDHash) {
		return ApprovedCDHashEntry{}, errors.New("relayblind: provider_code_identity slice")
	}
	return ApprovedCDHashEntry{
		TeamID:            identity.TeamID,
		SigningIdentifier: identity.SigningIdentifier,
		CodeCDHash:        slice.CodeCDHash,
		BinaryVersion:     identity.BinaryVersion,
	}, nil
}
