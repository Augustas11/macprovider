package relayblind

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
)

// SPEC-049-R028 v0.9.0 offline-signed approved build cdhash list.
// Entries carry no expiry date (AGENTS.md rule 10).
const (
	ApprovedCDHashListVersion         = "privacy-approved-cdhashes-v1"
	ApprovedCDHashListEnvelopeVersion = "privacy-approved-cdhashes-envelope-v1"
	ApprovedCDHashListDomain          = "macprovider/spec049/approved-cdhashes/v1"

	MaxApprovedCDHashListBytes = 1 << 20
	MaxApprovedCDHashEntries   = 4096
)

var ErrInvalidApprovedCDHashList = errors.New("relayblind: invalid approved cdhash list")

// ApprovedCDHashEntry is one reproducibly built, approved provider runtime
// code identity in the offline-signed manifest.
type ApprovedCDHashEntry struct {
	TeamID            string `json:"team_id"`
	SigningIdentifier string `json:"signing_identifier"`
	CodeCDHash        string `json:"code_cdhash"`
	BinaryVersion     string `json:"binary_version"`
}

// ApprovedCDHashList is the closed payload signed by the offline Ed25519 key.
// It intentionally carries no expiry field.
type ApprovedCDHashList struct {
	Version      string                `json:"version"`
	PrivacyClass string                `json:"privacy_class"`
	Sequence     uint64                `json:"sequence"`
	IssuedAtUnix int64                 `json:"issued_at_unix"`
	Entries      []ApprovedCDHashEntry `json:"entries"`
}

// ApprovedCDHashListEnvelope is the signed wrapper over the exact payload bytes.
type ApprovedCDHashListEnvelope struct {
	Version   string `json:"version"`
	KeyID     string `json:"key_id"`
	Payload   string `json:"payload"`
	Signature string `json:"signature"`
}

func (e ApprovedCDHashEntry) validate() error {
	if !validTeamID(e.TeamID) {
		return fmt.Errorf("%w: entry team_id", ErrInvalidApprovedCDHashList)
	}
	if !visibleASCII(e.SigningIdentifier, MaxIdentifierBytes) {
		return fmt.Errorf("%w: entry signing_identifier", ErrInvalidApprovedCDHashList)
	}
	if !validCDHash(e.CodeCDHash) {
		return fmt.Errorf("%w: entry code_cdhash", ErrInvalidApprovedCDHashList)
	}
	if !visibleASCII(e.BinaryVersion, MaxIdentifierBytes) {
		return fmt.Errorf("%w: entry binary_version", ErrInvalidApprovedCDHashList)
	}
	return nil
}

func approvedCDHashEntryLess(a, b ApprovedCDHashEntry) bool {
	if a.CodeCDHash != b.CodeCDHash {
		return a.CodeCDHash < b.CodeCDHash
	}
	if a.BinaryVersion != b.BinaryVersion {
		return a.BinaryVersion < b.BinaryVersion
	}
	if a.TeamID != b.TeamID {
		return a.TeamID < b.TeamID
	}
	return a.SigningIdentifier < b.SigningIdentifier
}

// Validate checks the closed payload structure and strict ascending entry order.
func (l ApprovedCDHashList) Validate() error {
	if l.Version != ApprovedCDHashListVersion || l.PrivacyClass != PrivacyClassV1 {
		return fmt.Errorf("%w: version", ErrInvalidApprovedCDHashList)
	}
	if l.Sequence == 0 || l.IssuedAtUnix < 0 {
		return fmt.Errorf("%w: sequence or issued_at_unix", ErrInvalidApprovedCDHashList)
	}
	if l.Entries == nil || len(l.Entries) > MaxApprovedCDHashEntries {
		return fmt.Errorf("%w: entry count", ErrInvalidApprovedCDHashList)
	}
	for i, entry := range l.Entries {
		if err := entry.validate(); err != nil {
			return err
		}
		if i > 0 && !approvedCDHashEntryLess(l.Entries[i-1], entry) {
			return fmt.Errorf("%w: entries not strictly sorted", ErrInvalidApprovedCDHashList)
		}
	}
	return nil
}

// Contains reports whether (teamID, signingIdentifier, codeCDHash, binaryVersion)
// is explicitly approved in the offline-signed list.
func (l ApprovedCDHashList) Contains(teamID, signingIdentifier, codeCDHash, binaryVersion string) bool {
	for _, entry := range l.Entries {
		if entry.CodeCDHash == codeCDHash &&
			entry.BinaryVersion == binaryVersion &&
			entry.TeamID == teamID &&
			entry.SigningIdentifier == signingIdentifier {
			return true
		}
	}
	return false
}

// ContainsCDHash reports whether (codeCDHash, binaryVersion) is approved in the
// offline-signed list. Used for key attestations that do not carry team_id.
func (l ApprovedCDHashList) ContainsCDHash(codeCDHash, binaryVersion string) bool {
	for _, entry := range l.Entries {
		if entry.CodeCDHash == codeCDHash && entry.BinaryVersion == binaryVersion {
			return true
		}
	}
	return false
}

func approvedCDHashListSigningInput(payload []byte) ([]byte, error) {
	var buf bytes.Buffer
	if err := writeFrame(&buf, []byte(ApprovedCDHashListDomain)); err != nil {
		return nil, err
	}
	if err := writeFrame(&buf, payload); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// SignApprovedCDHashList validates list and returns the exact signed envelope bytes.
func SignApprovedCDHashList(list ApprovedCDHashList, privateKey ed25519.PrivateKey) ([]byte, error) {
	if len(privateKey) != ed25519.PrivateKeySize {
		return nil, fmt.Errorf("%w: signing key", ErrInvalidApprovedCDHashList)
	}
	if err := list.Validate(); err != nil {
		return nil, err
	}
	payload, err := json.Marshal(list)
	if err != nil {
		return nil, err
	}
	input, err := approvedCDHashListSigningInput(payload)
	if err != nil {
		return nil, err
	}
	envelope := ApprovedCDHashListEnvelope{
		Version:   ApprovedCDHashListEnvelopeVersion,
		KeyID:     PublicKeyFingerprint(privateKey.Public().(ed25519.PublicKey)),
		Payload:   encodeBase64URL(payload),
		Signature: encodeBase64URL(ed25519.Sign(privateKey, input)),
	}
	raw, err := json.Marshal(envelope)
	if err != nil {
		return nil, err
	}
	if len(raw) > MaxApprovedCDHashListBytes {
		return nil, fmt.Errorf("%w: envelope too large", ErrInvalidApprovedCDHashList)
	}
	return raw, nil
}

// VerifyApprovedCDHashList checks the closed envelope, pinned Ed25519 public
// key, signature over the exact payload bytes, and closed payload fields.
func VerifyApprovedCDHashList(raw []byte, publicKey ed25519.PublicKey) (ApprovedCDHashList, error) {
	if len(publicKey) != ed25519.PublicKeySize {
		return ApprovedCDHashList{}, fmt.Errorf("%w: public key", ErrInvalidApprovedCDHashList)
	}
	if len(raw) == 0 || len(raw) > MaxApprovedCDHashListBytes {
		return ApprovedCDHashList{}, fmt.Errorf("%w: envelope size", ErrInvalidApprovedCDHashList)
	}
	var envelope ApprovedCDHashListEnvelope
	if err := decodeClosed(raw, &envelope, []string{"version", "key_id", "payload", "signature"}); err != nil {
		return ApprovedCDHashList{}, fmt.Errorf("%w: envelope", ErrInvalidApprovedCDHashList)
	}
	if envelope.Version != ApprovedCDHashListEnvelopeVersion {
		return ApprovedCDHashList{}, fmt.Errorf("%w: envelope version", ErrInvalidApprovedCDHashList)
	}
	if subtle.ConstantTimeCompare([]byte(envelope.KeyID), []byte(PublicKeyFingerprint(publicKey))) != 1 {
		return ApprovedCDHashList{}, fmt.Errorf("%w: key_id does not match pinned key", ErrInvalidApprovedCDHashList)
	}
	payload, err := decodeBase64URL(envelope.Payload)
	if err != nil || len(payload) == 0 {
		return ApprovedCDHashList{}, fmt.Errorf("%w: payload encoding", ErrInvalidApprovedCDHashList)
	}
	signature, err := decodeBase64URLFixed(envelope.Signature, ed25519.SignatureSize)
	if err != nil {
		return ApprovedCDHashList{}, fmt.Errorf("%w: signature encoding", ErrInvalidApprovedCDHashList)
	}
	input, err := approvedCDHashListSigningInput(payload)
	if err != nil || !ed25519.Verify(publicKey, input, signature) {
		return ApprovedCDHashList{}, fmt.Errorf("%w: signature", ErrInvalidApprovedCDHashList)
	}
	return parseApprovedCDHashListPayload(payload)
}

func parseApprovedCDHashListPayload(payload []byte) (ApprovedCDHashList, error) {
	var wire struct {
		Version      string            `json:"version"`
		PrivacyClass string            `json:"privacy_class"`
		Sequence     uint64            `json:"sequence"`
		IssuedAtUnix int64             `json:"issued_at_unix"`
		Entries      []json.RawMessage `json:"entries"`
	}
	if err := decodeClosed(payload, &wire, []string{"version", "privacy_class", "sequence", "issued_at_unix", "entries"}); err != nil {
		return ApprovedCDHashList{}, fmt.Errorf("%w: payload", ErrInvalidApprovedCDHashList)
	}
	if wire.Entries == nil || len(wire.Entries) > MaxApprovedCDHashEntries {
		return ApprovedCDHashList{}, fmt.Errorf("%w: entry count", ErrInvalidApprovedCDHashList)
	}
	list := ApprovedCDHashList{
		Version:      wire.Version,
		PrivacyClass: wire.PrivacyClass,
		Sequence:     wire.Sequence,
		IssuedAtUnix: wire.IssuedAtUnix,
		Entries:      make([]ApprovedCDHashEntry, 0, len(wire.Entries)),
	}
	for _, rawEntry := range wire.Entries {
		var entry ApprovedCDHashEntry
		if err := decodeClosed(rawEntry, &entry, []string{"team_id", "signing_identifier", "code_cdhash", "binary_version"}); err != nil {
			return ApprovedCDHashList{}, fmt.Errorf("%w: entry", ErrInvalidApprovedCDHashList)
		}
		list.Entries = append(list.Entries, entry)
	}
	if err := list.Validate(); err != nil {
		return ApprovedCDHashList{}, err
	}
	return list, nil
}

// LoadApprovedCDHashList reads a regular file at path (at most 1 MiB) and
// verifies its offline Ed25519 signature against publicKey.
func LoadApprovedCDHashList(path string, publicKey ed25519.PublicKey) (ApprovedCDHashList, error) {
	if !filepath.IsAbs(path) {
		return ApprovedCDHashList{}, fmt.Errorf("%w: manifest path must be absolute", ErrInvalidApprovedCDHashList)
	}
	f, err := os.Open(path)
	if err != nil {
		return ApprovedCDHashList{}, fmt.Errorf("%w: open manifest: %v", ErrInvalidApprovedCDHashList, err)
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, MaxApprovedCDHashListBytes+1))
	if err != nil || len(raw) == 0 || len(raw) > MaxApprovedCDHashListBytes {
		return ApprovedCDHashList{}, fmt.Errorf("%w: manifest size", ErrInvalidApprovedCDHashList)
	}
	return VerifyApprovedCDHashList(raw, publicKey)
}

// ParseApprovedCDHashPublicKey decodes a canonical base64url 32-byte Ed25519
// public key used to verify the offline-signed approved cdhash list.
func ParseApprovedCDHashPublicKey(encoded string) (ed25519.PublicKey, error) {
	raw, err := decodeBase64URLFixed(encoded, ed25519.PublicKeySize)
	if err != nil {
		return nil, fmt.Errorf("%w: public key", ErrInvalidApprovedCDHashList)
	}
	return ed25519.PublicKey(raw), nil
}

// DigestBytesHex returns lowercase hex SHA-256 of raw bytes.
func DigestBytesHex(raw []byte) string {
	sum := sha256.Sum256(raw)
	return fmt.Sprintf("%x", sum[:])
}
