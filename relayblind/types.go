package relayblind

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"sort"
	"strings"
	"time"
)

const (
	EnvelopeVersion         = "relay-blind-request-v1"
	ReservationVersion      = "relay-blind-reservation-v1"
	ConsumeVersion          = "relay-blind-consume-v1"
	StatusVersion           = "relay-blind-status-v1"
	PinVersion              = "relay-blind-pilot-pin-v1"
	ModeRequired            = "required"
	EndpointChatCompletions = "chat_completions"
	EndpointMessages        = "messages"
	EndpointResponses       = "responses"
	Algorithm               = "x25519-hkdf-sha256-a256gcm-v1"
	SignatureAlgorithm      = "ed25519"
	CachePolicyNoStore      = "no-store"
	FailoverPolicyDisabled  = "disabled"
	RetryDoNotResubmit      = "do_not_resubmit"

	MaxEncryptedRequestBytes = 1 << 20
	MaxIdentifierBytes       = 128
	MaxModelCount            = 16
	MaxKeyLifetime           = 24 * time.Hour
	MaxKeyFutureSkew         = 60 * time.Second
)

var (
	ErrInvalidJSON        = errors.New("relayblind: invalid closed JSON")
	ErrInvalidKeyRecord   = errors.New("relayblind: invalid key record")
	ErrInvalidPin         = errors.New("relayblind: invalid identity pin")
	ErrInvalidEnvelope    = errors.New("relayblind: invalid envelope")
	ErrInvalidReservation = errors.New("relayblind: invalid reservation")
	ErrInvalidConsume     = errors.New("relayblind: invalid consume response")
	ErrInvalidStatus      = errors.New("relayblind: invalid status message")
)

type KeyRecord struct {
	Algorithm                string   `json:"alg"`
	PublicKey                string   `json:"public_key"`
	IdentityFingerprint      string   `json:"identity_fingerprint"`
	Models                   []string `json:"models"`
	MaxEncryptedRequestBytes uint64   `json:"max_encrypted_request_bytes"`
	EndpointFamilies         []string `json:"endpoint_families"`
	SignatureAlgorithm       string   `json:"signature_algorithm"`
	NotBeforeUnix            int64    `json:"not_before_unix"`
	ExpiresAtUnix            int64    `json:"expires_at_unix"`
	KID                      string   `json:"kid"`
	KeyRecordDigest          string   `json:"key_record_digest"`
	Signature                string   `json:"signature"`
}

type IdentityPin struct {
	Version           string   `json:"version"`
	IdentityPublicKey string   `json:"identity_public_key"`
	Fingerprint       string   `json:"fingerprint"`
	Models            []string `json:"models"`
	EndpointFamilies  []string `json:"endpoint_families"`
	NotBeforeUnix     int64    `json:"not_before_unix"`
	ExpiresAtUnix     int64    `json:"expires_at_unix"`
	Revoked           bool     `json:"revoked"`
}

type Envelope struct {
	Version                 string `json:"version"`
	Mode                    string `json:"mode"`
	EndpointFamily          string `json:"endpoint_family"`
	Model                   string `json:"model"`
	ProviderModel           string `json:"provider_model"`
	Stream                  bool   `json:"stream"`
	RequestID               string `json:"request_id"`
	MaxOutputTokens         int64  `json:"max_output_tokens"`
	InputTokenUpperBound    int64  `json:"input_token_upper_bound"`
	ReservationTokenCap     int64  `json:"reservation_token_cap"`
	ProviderBinding         string `json:"provider_binding"`
	BuyerBinding            string `json:"buyer_binding"`
	KeyRecordDigest         string `json:"key_record_digest"`
	KID                     string `json:"kid"`
	BuyerEphemeralPublicKey string `json:"buyer_ephemeral_public_key"`
	RequestReplayNonce      string `json:"request_replay_nonce"`
	IssuedAtUnix            int64  `json:"issued_at_unix"`
	Algorithm               string `json:"algorithm"`
	Ciphertext              string `json:"ciphertext"`
	Tag                     string `json:"tag"`
	// Requires is the optional SPEC-041-R003 capability declaration. nil
	// means absent; a present value is never empty.
	Requires []string `json:"requires,omitempty"`
}

type ReservationRequest struct {
	EndpointFamily        string `json:"endpoint_family"`
	Model                 string `json:"model"`
	Stream                bool   `json:"stream"`
	MaxOutputTokens       int64  `json:"max_output_tokens"`
	InputTokenUpperBound  int64  `json:"input_token_upper_bound"`
	EncryptedRequestBytes int64  `json:"encrypted_request_bytes"`
	// Requires is the optional SPEC-041-R004 capability declaration.
	Requires []string `json:"requires,omitempty"`
}

type ReservationResponse struct {
	Version                        string                 `json:"version"`
	ProviderBinding                string                 `json:"provider_binding"`
	BuyerBinding                   string                 `json:"buyer_binding"`
	KeyRecordDigest                string                 `json:"key_record_digest"`
	KeyRecord                      KeyRecord              `json:"key_record"`
	KID                            string                 `json:"kid"`
	EndpointFamily                 string                 `json:"endpoint_family"`
	Model                          string                 `json:"model"`
	ProviderModel                  string                 `json:"provider_model"`
	Stream                         bool                   `json:"stream"`
	MaxEncryptedRequestBytes       uint64                 `json:"max_encrypted_request_bytes"`
	MaxOutputTokens                int64                  `json:"max_output_tokens"`
	InputTokenUpperBound           int64                  `json:"input_token_upper_bound"`
	ReservationTokenCap            int64                  `json:"reservation_token_cap"`
	ExpiresAtUnix                  int64                  `json:"expires_at_unix"`
	CachePolicy                    string                 `json:"cache_policy"`
	FailoverPolicy                 string                 `json:"failover_policy"`
	PrivacyClass                   string                 `json:"privacy_class,omitempty"`
	PrivacyAssurance               string                 `json:"privacy_assurance,omitempty"`
	PrivacyKeyAttestation          *PrivacyKeyAttestation  `json:"privacy_key_attestation,omitempty"`
	PrivacyKeyAttestationSignature string                  `json:"privacy_key_attestation_signature,omitempty"`
	PrivacyPostureVerifiedAtUnix   int64                   `json:"privacy_posture_verified_at_unix,omitempty"`
	// SPEC-049-R016 v0.9.0: buyer-verifiable Apple App Attest trust bundle
	// (attestation statement + x5c cert chain + code-bound assertion + posture).
	PrivacyAppAttestBundle *PrivacyAppAttestBundle `json:"privacy_app_attest_bundle,omitempty"`
	// SPEC-049-R032: present, all three, only on a pool-scoped privacy-class
	// reservation; a global reservation never carries them.
	PoolID                 string `json:"pool_id,omitempty"`
	PoolManifestVersion    uint64 `json:"pool_manifest_version,omitempty"`
	PoolManifestCoreDigest string `json:"pool_manifest_core_digest,omitempty"`
}

type ConsumeResponse struct {
	Version                string `json:"version"`
	ProviderBinding        string `json:"provider_binding"`
	BuyerBinding           string `json:"buyer_binding"`
	EnvelopeDigest         string `json:"envelope_digest"`
	ExecutionAuthorization string `json:"execution_authorization"`
	ConsumedAtUnix         int64  `json:"consumed_at_unix"`
	ExpiresAtUnix          int64  `json:"expires_at_unix"`
}

type StatusRequest struct {
	ProviderBindingDigest string `json:"provider_binding_digest"`
	EnvelopeDigest        string `json:"envelope_digest"`
}

type StatusResponse struct {
	Version                 string `json:"version"`
	State                   string `json:"state"`
	InternalRequestID       string `json:"internal_request_id"`
	Validated               bool   `json:"validated"`
	InputTokens             *int64 `json:"input_tokens"`
	CompletionTokens        *int64 `json:"completion_tokens"`
	EffectivePrivacyOutcome string `json:"effective_privacy_outcome"`
	RetryAction             string `json:"retry_action"`
}

func ParseKeyRecord(raw []byte) (KeyRecord, error) {
	var value KeyRecord
	if err := decodeClosed(raw, &value, []string{"alg", "public_key", "identity_fingerprint", "models", "max_encrypted_request_bytes", "endpoint_families", "signature_algorithm", "not_before_unix", "expires_at_unix", "kid", "key_record_digest", "signature"}); err != nil {
		return value, fmt.Errorf("%w: %v", ErrInvalidKeyRecord, err)
	}
	if err := value.validateStructure(); err != nil {
		return value, err
	}
	return value, nil
}

func ParseIdentityPin(raw []byte) (IdentityPin, error) {
	var value IdentityPin
	if err := decodeClosed(raw, &value, []string{"version", "identity_public_key", "fingerprint", "models", "endpoint_families", "not_before_unix", "expires_at_unix", "revoked"}); err != nil {
		return value, fmt.Errorf("%w: %v", ErrInvalidPin, err)
	}
	if err := value.validateStructure(); err != nil {
		return value, err
	}
	return value, nil
}

func ParseEnvelope(raw []byte) (Envelope, error) {
	var value Envelope
	if err := decodeClosedOptional(raw, &value, []string{"version", "mode", "endpoint_family", "model", "provider_model", "stream", "request_id", "max_output_tokens", "input_token_upper_bound", "reservation_token_cap", "provider_binding", "buyer_binding", "key_record_digest", "kid", "buyer_ephemeral_public_key", "request_replay_nonce", "issued_at_unix", "algorithm", "ciphertext", "tag"}, requiresField); err != nil {
		return value, fmt.Errorf("%w: %v", ErrInvalidEnvelope, err)
	}
	if err := value.validateStructure(true); err != nil {
		return value, err
	}
	return value, nil
}

func ParseReservationRequest(raw []byte) (ReservationRequest, error) {
	var value ReservationRequest
	if err := decodeClosedOptional(raw, &value, []string{"endpoint_family", "model", "stream", "max_output_tokens", "input_token_upper_bound", "encrypted_request_bytes"}, requiresField); err != nil {
		return value, fmt.Errorf("%w: %v", ErrInvalidReservation, err)
	}
	if err := value.Validate(); err != nil {
		return value, err
	}
	return value, nil
}

func ParseReservationResponse(raw []byte) (ReservationResponse, error) {
	version, err := closedObjectVersion(raw)
	if err != nil {
		return ReservationResponse{}, fmt.Errorf("%w: %v", ErrInvalidReservation, err)
	}
	fields := []string{"version", "provider_binding", "buyer_binding", "key_record_digest", "key_record", "kid", "endpoint_family", "model", "provider_model", "stream", "max_encrypted_request_bytes", "max_output_tokens", "input_token_upper_bound", "reservation_token_cap", "expires_at_unix", "cache_policy", "failover_policy"}
	pooled := false
	switch version {
	case ReservationVersion:
	case PrivacyReservationVersion:
		fields = append(append([]string{}, fields...), "privacy_class", "privacy_assurance", "privacy_key_attestation", "privacy_key_attestation_signature", "privacy_posture_verified_at_unix")
		if closedObjectHasField(raw, "privacy_app_attest_bundle") {
			fields = append(fields, "privacy_app_attest_bundle")
		}
		if closedObjectHasField(raw, "pool_id") {
			pooled = true
			fields = append(fields, "pool_id", "pool_manifest_version", "pool_manifest_core_digest")
		}
	default:
		return ReservationResponse{}, ErrInvalidReservation
	}
	var value ReservationResponse
	if err := decodeClosed(raw, &value, fields); err != nil {
		return value, fmt.Errorf("%w: %v", ErrInvalidReservation, err)
	}
	// SPEC-049 §4.6: a global response never carries the pool fields, not
	// even zero-valued ones.
	if pooled && !value.poolExtensionPresent() {
		return value, ErrInvalidReservation
	}
	if err := value.Validate(); err != nil {
		return value, err
	}
	return value, nil
}

// closedObjectHasField reports a top-level member of a JSON object. It only
// chooses the closed field set; decodeClosed still rejects everything else.
func closedObjectHasField(raw []byte, name string) bool {
	var members map[string]json.RawMessage
	if json.Unmarshal(raw, &members) != nil {
		return false
	}
	_, ok := members[name]
	return ok
}

func closedObjectVersion(raw []byte) (string, error) {
	if len(raw) == 0 {
		return "", ErrInvalidJSON
	}
	if err := rejectDuplicateJSONKeys(raw); err != nil {
		return "", err
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	tok, err := dec.Token()
	if err != nil || tok != json.Delim('{') {
		return "", ErrInvalidJSON
	}
	var version string
	var saw bool
	for dec.More() {
		tok, err = dec.Token()
		if err != nil {
			return "", ErrInvalidJSON
		}
		name, ok := tok.(string)
		if !ok {
			return "", ErrInvalidJSON
		}
		var value json.RawMessage
		if err := dec.Decode(&value); err != nil {
			return "", ErrInvalidJSON
		}
		if name != "version" {
			continue
		}
		if saw || bytes.Equal(bytes.TrimSpace(value), []byte("null")) {
			return "", ErrInvalidJSON
		}
		saw = true
		if err := json.Unmarshal(value, &version); err != nil || version == "" {
			return "", ErrInvalidJSON
		}
	}
	end, err := dec.Token()
	if err != nil || end != json.Delim('}') {
		return "", ErrInvalidJSON
	}
	if tok, err := dec.Token(); err != io.EOF || tok != nil {
		return "", ErrInvalidJSON
	}
	if !saw {
		return "", ErrInvalidJSON
	}
	return version, nil
}

func ParseConsumeResponse(raw []byte) (ConsumeResponse, error) {
	var value ConsumeResponse
	if err := decodeClosed(raw, &value, []string{"version", "provider_binding", "buyer_binding", "envelope_digest", "execution_authorization", "consumed_at_unix", "expires_at_unix"}); err != nil {
		return value, fmt.Errorf("%w: %v", ErrInvalidConsume, err)
	}
	if err := value.Validate(); err != nil {
		return value, err
	}
	return value, nil
}

func ParseStatusRequest(raw []byte) (StatusRequest, error) {
	var value StatusRequest
	if err := decodeClosed(raw, &value, []string{"provider_binding_digest", "envelope_digest"}); err != nil {
		return value, fmt.Errorf("%w: %v", ErrInvalidStatus, err)
	}
	if err := value.Validate(); err != nil {
		return value, err
	}
	return value, nil
}

func ParseStatusResponse(raw []byte) (StatusResponse, error) {
	var value StatusResponse
	fields := []string{"version", "state", "internal_request_id", "validated", "input_tokens", "completion_tokens", "effective_privacy_outcome", "retry_action"}
	if err := decodeClosedAllowNull(raw, &value, fields, map[string]bool{"input_tokens": true, "completion_tokens": true}); err != nil {
		return value, fmt.Errorf("%w: %v", ErrInvalidStatus, err)
	}
	if err := value.Validate(); err != nil {
		return value, err
	}
	return value, nil
}

func (r ReservationRequest) Validate() error {
	if !ValidEndpointFamily(r.EndpointFamily) || !validModelID(r.Model) || r.MaxOutputTokens <= 0 || r.InputTokenUpperBound <= 0 || r.EncryptedRequestBytes <= 0 || r.EncryptedRequestBytes > MaxEncryptedRequestBytes || !ValidRequires(r.Requires) {
		return ErrInvalidReservation
	}
	_, err := checkedTokenCap(r.InputTokenUpperBound, r.MaxOutputTokens)
	return err
}

func (r ReservationResponse) Validate() error {
	switch r.Version {
	case ReservationVersion:
		if r.EndpointFamily != EndpointChatCompletions {
			return ErrInvalidReservation
		}
		if r.privacyExtensionPresent() || r.poolExtensionPresent() {
			return ErrInvalidReservation
		}
	case PrivacyReservationVersion:
		if err := r.validatePrivacyExtension(); err != nil {
			return err
		}
		if r.poolExtensionPresent() && (!visibleASCII(r.PoolID, 128) || r.PoolManifestVersion == 0 || !visibleASCII(r.PoolManifestCoreDigest, 128)) {
			return ErrInvalidReservation
		}
	default:
		return ErrInvalidReservation
	}
	if !ValidEndpointFamily(r.EndpointFamily) || !validModelID(r.Model) || !validModelID(r.ProviderModel) || r.KID != r.KeyRecord.KID || r.KeyRecordDigest != r.KeyRecord.KeyRecordDigest || r.MaxEncryptedRequestBytes == 0 || r.MaxEncryptedRequestBytes > r.KeyRecord.MaxEncryptedRequestBytes || r.ExpiresAtUnix <= 0 || r.CachePolicy != CachePolicyNoStore || r.FailoverPolicy != FailoverPolicyDisabled {
		return ErrInvalidReservation
	}
	if _, err := decodeBase64URLFixed(r.ProviderBinding, 32); err != nil {
		return ErrInvalidReservation
	}
	if _, err := decodeBase64URLFixed(r.BuyerBinding, 32); err != nil {
		return ErrInvalidReservation
	}
	if _, err := decodeBase64URLFixed(r.KeyRecordDigest, 32); err != nil {
		return ErrInvalidReservation
	}
	cap, err := checkedTokenCap(r.InputTokenUpperBound, r.MaxOutputTokens)
	if err != nil || cap != r.ReservationTokenCap {
		return ErrInvalidReservation
	}
	if err := r.KeyRecord.validateStructure(); err != nil {
		return ErrInvalidReservation
	}
	if !contains(r.KeyRecord.Models, r.Model) || !contains(r.KeyRecord.EndpointFamilies, r.EndpointFamily) || r.ExpiresAtUnix > r.KeyRecord.ExpiresAtUnix {
		return ErrInvalidReservation
	}
	return nil
}

func (r ReservationResponse) poolExtensionPresent() bool {
	return r.PoolID != "" || r.PoolManifestVersion != 0 || r.PoolManifestCoreDigest != ""
}

func (r ConsumeResponse) Validate() error {
	if r.Version != ConsumeVersion || r.ConsumedAtUnix < 0 || r.ExpiresAtUnix <= r.ConsumedAtUnix || !visibleASCII(r.ExecutionAuthorization, 512) {
		return ErrInvalidConsume
	}
	for _, value := range []string{r.ProviderBinding, r.BuyerBinding, r.EnvelopeDigest} {
		if _, err := decodeBase64URLFixed(value, 32); err != nil {
			return ErrInvalidConsume
		}
	}
	return nil
}

func (r StatusRequest) Validate() error {
	if _, err := decodeBase64URLFixed(r.ProviderBindingDigest, sha256.Size); err != nil {
		return ErrInvalidStatus
	}
	if _, err := decodeBase64URLFixed(r.EnvelopeDigest, sha256.Size); err != nil {
		return ErrInvalidStatus
	}
	return nil
}

func (r StatusResponse) Validate() error {
	if r.Version != StatusVersion || r.RetryAction != RetryDoNotResubmit || (r.InternalRequestID != "" && !visibleASCII(r.InternalRequestID, MaxIdentifierBytes)) {
		return ErrInvalidStatus
	}
	switch r.State {
	case "reserved", "consumed_predispatch", "dispatched", "terminal", "rejected", "unknown_postdispatch":
	default:
		return ErrInvalidStatus
	}
	if r.EffectivePrivacyOutcome != "relay_blind_unavailable" && r.EffectivePrivacyOutcome != "relay_blind_satisfied" {
		return ErrInvalidStatus
	}
	if r.EffectivePrivacyOutcome == "relay_blind_satisfied" && !r.Validated {
		return ErrInvalidStatus
	}
	if (r.InputTokens != nil) != r.Validated || r.InputTokens != nil && *r.InputTokens < 0 {
		return ErrInvalidStatus
	}
	terminal := r.State == "terminal"
	if (r.CompletionTokens != nil) != terminal || r.CompletionTokens != nil && *r.CompletionTokens < 0 {
		return ErrInvalidStatus
	}
	return nil
}

func (r ReservationResponse) MatchesRequest(request ReservationRequest) error {
	if err := request.Validate(); err != nil {
		return err
	}
	if r.EndpointFamily != request.EndpointFamily || r.Model != request.Model || r.Stream != request.Stream || r.MaxOutputTokens != request.MaxOutputTokens || r.InputTokenUpperBound != request.InputTokenUpperBound || r.MaxEncryptedRequestBytes < uint64(request.EncryptedRequestBytes) {
		return ErrInvalidReservation
	}
	return nil
}

func checkedTokenCap(input, output int64) (int64, error) {
	const max = int64(math.MaxInt32)
	if input <= 0 || output <= 0 || input > max || output > max || input > max-output {
		return 0, ErrInvalidReservation
	}
	return input + output, nil
}

func validModelID(value string) bool {
	if !visibleASCII(value, MaxIdentifierBytes) {
		return false
	}
	for i := 0; i < len(value); i++ {
		c := value[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || strings.ContainsRune("_-./:", rune(c)) {
			continue
		}
		return false
	}
	return true
}

func visibleASCII(value string, max int) bool {
	if value == "" || len(value) > max || value != strings.TrimSpace(value) {
		return false
	}
	for i := 0; i < len(value); i++ {
		if value[i] < 0x21 || value[i] > 0x7e {
			return false
		}
	}
	return true
}

func validSortedModels(values []string) bool {
	if len(values) == 0 || len(values) > MaxModelCount || !sort.StringsAreSorted(values) {
		return false
	}
	for i, value := range values {
		if !validModelID(value) || (i > 0 && value == values[i-1]) {
			return false
		}
	}
	return true
}

// ValidEndpointFamily is the closed envelope vocabulary. Non-chat families
// require the privacy class at admission; they never use plaintext fallback.
func ValidEndpointFamily(value string) bool {
	return value == EndpointChatCompletions || value == EndpointMessages || value == EndpointResponses
}

func validEndpointFamilies(values []string) bool {
	if len(values) == 0 || len(values) > 3 || !sort.StringsAreSorted(values) {
		return false
	}
	for i, value := range values {
		if !ValidEndpointFamily(value) || (i > 0 && value == values[i-1]) {
			return false
		}
	}
	return true
}

func contains(values []string, target string) bool {
	for _, value := range values {
		if value == target {
			return true
		}
	}
	return false
}

func decodeClosed(raw []byte, dst any, fields []string) error {
	return decodeClosedAllowNull(raw, dst, fields, nil)
}

func decodeClosedAllowNull(raw []byte, dst any, fields []string, nullable map[string]bool) error {
	return decodeClosedFields(raw, dst, fields, nullable, "")
}

// decodeClosedOptional is decodeClosed with one optional member that may be
// absent but, when present, is not null.
func decodeClosedOptional(raw []byte, dst any, fields []string, optional string) error {
	return decodeClosedFields(raw, dst, append(append([]string{}, fields...), optional), nil, optional)
}

func decodeClosedFields(raw []byte, dst any, fields []string, nullable map[string]bool, optional string) error {
	if len(raw) == 0 {
		return ErrInvalidJSON
	}
	if err := rejectDuplicateJSONKeys(raw); err != nil {
		return err
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	tok, err := dec.Token()
	if err != nil || tok != json.Delim('{') {
		return ErrInvalidJSON
	}
	want := make(map[string]struct{}, len(fields))
	for _, field := range fields {
		want[field] = struct{}{}
	}
	seen := make(map[string]struct{}, len(fields))
	for dec.More() {
		tok, err = dec.Token()
		if err != nil {
			return ErrInvalidJSON
		}
		name, ok := tok.(string)
		if !ok {
			return ErrInvalidJSON
		}
		if _, ok := want[name]; !ok {
			return fmt.Errorf("%w: unknown field %q", ErrInvalidJSON, name)
		}
		if _, ok := seen[name]; ok {
			return fmt.Errorf("%w: duplicate field %q", ErrInvalidJSON, name)
		}
		seen[name] = struct{}{}
		var value json.RawMessage
		if err := dec.Decode(&value); err != nil || bytes.Equal(bytes.TrimSpace(value), []byte("null")) && !nullable[name] {
			return ErrInvalidJSON
		}
	}
	if _, err := dec.Token(); err != nil {
		return ErrInvalidJSON
	}
	if _, sawOptional := seen[optional]; len(seen) != len(want) && !(optional != "" && !sawOptional && len(seen) == len(want)-1) {
		return ErrInvalidJSON
	}
	if tok, err := dec.Token(); err != io.EOF || tok != nil {
		return ErrInvalidJSON
	}
	dec = json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return ErrInvalidJSON
	}
	if err := dec.Decode(&struct{}{}); err != io.EOF {
		return ErrInvalidJSON
	}
	return nil
}

func rejectDuplicateJSONKeys(raw []byte) error {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if err := scanJSONValue(dec); err != nil {
		return err
	}
	if tok, err := dec.Token(); err != io.EOF || tok != nil {
		return ErrInvalidJSON
	}
	return nil
}

func scanJSONValue(dec *json.Decoder) error {
	tok, err := dec.Token()
	if err != nil {
		return ErrInvalidJSON
	}
	delim, ok := tok.(json.Delim)
	if !ok {
		return nil
	}
	switch delim {
	case '{':
		seen := make(map[string]struct{})
		for dec.More() {
			nameToken, err := dec.Token()
			if err != nil {
				return ErrInvalidJSON
			}
			name, ok := nameToken.(string)
			if !ok {
				return ErrInvalidJSON
			}
			if _, exists := seen[name]; exists {
				return fmt.Errorf("%w: duplicate field %q", ErrInvalidJSON, name)
			}
			seen[name] = struct{}{}
			if err := scanJSONValue(dec); err != nil {
				return err
			}
		}
		if end, err := dec.Token(); err != nil || end != json.Delim('}') {
			return ErrInvalidJSON
		}
	case '[':
		for dec.More() {
			if err := scanJSONValue(dec); err != nil {
				return err
			}
		}
		if end, err := dec.Token(); err != nil || end != json.Delim(']') {
			return ErrInvalidJSON
		}
	default:
		return ErrInvalidJSON
	}
	return nil
}
