package relayblind

import (
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"math/big"
	"os"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/config"
)

const (
	privacyPostureResponseType = "privacy_posture_response"
	privacyClockSkewSeconds    = int64(30)
)

var (
	ErrPrivacyRejected    = errors.New("relayblind: privacy posture rejected")
	ErrPrivacyQuarantined = errors.New("relayblind: privacy provider quarantined")
)

// PrivacyAuthority verifies privacy-class key advertisements and posture
// responses. Eligibility is in memory and dies on restart or DropSession.
type PrivacyAuthority struct {
	store           *Store
	identities      []config.ApprovedCodeIdentity
	denied          map[string]struct{}
	backends        map[string]struct{}
	interval        int
	maxAge          int
	timeout         int
	quarantine      int
	maxRecords      int
	replayRetention time.Duration

	// SPEC-049-R027 release-derived approvals, refreshed from signed
	// pearl-release.json files. Read-mostly; guarded separately from mu.
	releaseMu  sync.RWMutex
	release    []config.ApprovedCodeIdentity
	releaseDir string
	releaseKey *ecdsa.PublicKey
	directory  *IdentityDirectoryService

	// SPEC-049-R028 v0.9.0 offline-signed approved cdhash list. When set,
	// every approved code_cdhash must appear in this list.
	approvedList atomic.Pointer[ApprovedCDHashList]

	metrics atomic.Pointer[privacyMetricsRef]
	// codeBound is the SPEC-049-R033 verifier; nil means every posture is
	// device-bound.
	codeBound atomic.Pointer[codeBoundVerifier]
	// afterEligibilitySnapshot is a test seam run between the eligibility
	// snapshot and its store checks; nil in production.
	afterEligibilitySnapshot func()

	mu                sync.Mutex
	pendingQuarantine map[string]pendingQuarantine
	sessions          map[privacySessionID]*privacySession
	epochs            map[string]uint64
	closedGen         map[privacySessionID]uint64
	generation        uint64
	quarantineSeq     uint64
}

// PrivacyMetrics receives privacy-class observability: every rejection by
// its fixed reason code, and the binary versions approved from signed
// release metadata after each load.
type PrivacyMetrics interface {
	IncPrivacyPostureRejection(reason string)
	SetPrivacyReleaseIdentityVersions(versions []string)
}

// PrivacyRouteMetrics is optionally implemented by PrivacyMetrics to count
// SPEC-049-R030 request-level routing rejections by closed phase and reason.
type PrivacyRouteMetrics interface {
	IncPrivacyRouteRejection(phase, reason string)
}

type privacyMetricsRef struct{ m PrivacyMetrics }

// ObserveRouteRejection counts one request-level privacy routing rejection.
// phase and reason are normalized to their closed sets first.
func (a *PrivacyAuthority) ObserveRouteRejection(phase, reason string) {
	if a == nil {
		return
	}
	route, ok := a.observer().(PrivacyRouteMetrics)
	if !ok || !PrivacyRejectPhaseKnown(phase) {
		return
	}
	route.IncPrivacyRouteRejection(phase, NormalizePrivacyRejectReason(reason))
}

// UseMetrics wires m and publishes the release-derived versions loaded so far.
func (a *PrivacyAuthority) UseMetrics(m PrivacyMetrics) {
	if a == nil || m == nil {
		return
	}
	a.metrics.Store(&privacyMetricsRef{m: m})
	a.releaseMu.RLock()
	versions := releaseVersions(a.release)
	a.releaseMu.RUnlock()
	m.SetPrivacyReleaseIdentityVersions(versions)
}

func (a *PrivacyAuthority) observer() PrivacyMetrics {
	if ref := a.metrics.Load(); ref != nil {
		return ref.m
	}
	return nil
}

// reject counts a rejection that does not quarantine.
func (a *PrivacyAuthority) reject(reason string) error {
	if m := a.observer(); m != nil {
		m.IncPrivacyPostureRejection(reason)
	}
	return privacyReject(reason)
}

func releaseVersions(identities []config.ApprovedCodeIdentity) []string {
	seen := make(map[string]struct{}, len(identities))
	versions := make([]string, 0, len(identities))
	for _, identity := range identities {
		if _, dup := seen[identity.BinaryVersion]; !dup {
			seen[identity.BinaryVersion] = struct{}{}
			versions = append(versions, identity.BinaryVersion)
		}
	}
	sort.Strings(versions)
	return versions
}

type privacySessionID struct {
	providerID string
	session    string
}

type privacySession struct {
	generation   uint64
	boundGen     uint64
	epoch        uint64
	verified     bool
	verifiedAt   time.Time
	cdhash       string
	hasCDHash    bool
	teamID       string
	signingID    string
	binary       string
	digests      map[string]struct{}
	assurance    string // SPEC-049-R033 label of the verified posture
	bundle       *PrivacyAppAttestBundle
	seq          uint64
	hasSeq       bool
	nonce        string
	nonceIssued  int64
	hasNonce     bool
	attestations map[string]string
	claim        *PrivacyEnrollmentClaim
	// advertReject is the SPEC-049-R030 reason the session's last key
	// advertisement was refused for, empty after an accepted one.
	advertReject string
	// SPEC-049-R031 rotation state: the outstanding single-use rotation
	// nonce, the last time one was issued, and the identity key a rotation
	// accepted on this session retired.
	rotationNonce         string
	rotationIssued        int64
	hasRotationNonce      bool
	lastRotationChallenge time.Time
	retiredIdentity       ed25519.PublicKey
	rotationSeq           uint64
	hasRotationSeq        bool
}

type postureSnapshot struct {
	generation   uint64
	boundGen     uint64
	epoch        uint64
	seq          uint64
	hasSeq       bool
	cdhash       string
	hasCDHash    bool
	attestations map[string]string
	claim        *PrivacyEnrollmentClaim
	issuedAt     int64
	// rotation only: the session's sequence now, beside seq at nonce issue.
	currentSeq    uint64
	hasCurrentSeq bool
}

func NewPrivacyAuthority(store *Store, cfg config.PrivacyClassConfig, identityPins map[string]string, maxRecords int, replayRetention time.Duration) (*PrivacyAuthority, error) {
	if store == nil {
		return nil, ErrStoreUnavailable
	}
	if maxRecords <= 0 || maxRecords > MaxPrivacyKeyRecordDigests {
		maxRecords = MaxPrivacyKeyRecordDigests
	}
	if replayRetention <= 0 {
		replayRetention = 5 * time.Minute
	}
	if len(cfg.ProviderSEPublicKeys) > 0 {
		return nil, errors.New("relayblind: privacy_class.provider_se_public_keys is removed (SPEC-049-R004)")
	}
	_ = identityPins
	denied := make(map[string]struct{}, len(cfg.DeniedCodeCDHashes))
	for _, cdhash := range cfg.DeniedCodeCDHashes {
		denied[cdhash] = struct{}{}
	}
	backends := make(map[string]struct{}, len(cfg.AllowedSEKeyBackends))
	for _, backend := range cfg.AllowedSEKeyBackends {
		backends[backend] = struct{}{}
	}
	interval := cfg.PostureChallengeIntervalSeconds
	if interval <= 0 {
		interval = 60
	}
	maxAge := cfg.PostureMaxAgeSeconds
	if maxAge <= 0 {
		maxAge = 150
	}
	timeout := cfg.PostureResponseTimeoutSeconds
	if timeout <= 0 {
		timeout = 10
	}
	quarantine := cfg.QuarantineSeconds
	if quarantine <= 0 {
		quarantine = 86400
	}
	authority := &PrivacyAuthority{
		store:             store,
		identities:        append([]config.ApprovedCodeIdentity(nil), cfg.ApprovedCodeIdentities...),
		denied:            denied,
		backends:          backends,
		interval:          interval,
		maxAge:            maxAge,
		timeout:           timeout,
		quarantine:        quarantine,
		maxRecords:        maxRecords,
		replayRetention:   replayRetention,
		sessions:          make(map[privacySessionID]*privacySession),
		epochs:            make(map[string]uint64),
		closedGen:         make(map[privacySessionID]uint64),
		pendingQuarantine: make(map[string]pendingQuarantine),
	}
	if cfg.ApprovedCDHashList.Configured() {
		pub, err := ParseApprovedCDHashPublicKey(strings.TrimSpace(cfg.ApprovedCDHashList.PublicKey))
		if err != nil {
			return nil, fmt.Errorf("relayblind: approved cdhash list public key: %w", err)
		}
		list, err := LoadApprovedCDHashList(strings.TrimSpace(cfg.ApprovedCDHashList.ManifestPath), pub)
		if err != nil {
			return nil, fmt.Errorf("relayblind: approved cdhash list: %w", err)
		}
		authority.UseApprovedCDHashList(list)
	}
	// SPEC-049-R027: a configured release signing key that cannot be read
	// or parsed is a startup failure, never a silent empty approval set.
	if cfg.ReleaseCodeIdentities.Configured() {
		raw, err := os.ReadFile(cfg.ReleaseCodeIdentities.PublicKeyPath)
		if err != nil {
			return nil, fmt.Errorf("relayblind: release signing public key unreadable: %w", err)
		}
		key, err := ParseReleaseSigningPublicKey(raw)
		if err != nil {
			return nil, err
		}
		authority.releaseMu.Lock()
		authority.releaseDir, authority.releaseKey = cfg.ReleaseCodeIdentities.MetadataDir, key
		authority.releaseMu.Unlock()
		authority.RefreshReleaseIdentities()
	}
	// SPEC-049-R028: the directory signer is loaded with the authority so
	// the buyer route and the enrollment state share one owner.
	if strings.TrimSpace(cfg.Directory.SigningKeyPath) != "" {
		key, err := LoadIdentityDirectorySigningKey(cfg.Directory.SigningKeyPath)
		if err != nil {
			return nil, err
		}
		ttl := time.Duration(cfg.Directory.TTLSeconds) * time.Second
		if ttl == 0 {
			ttl = 300 * time.Second
		}
		if err := authority.UseIdentityDirectoryKey(key, ttl); err != nil {
			return nil, err
		}
	}
	return authority, nil
}

// UseApprovedCDHashList installs the verified offline-signed approved cdhash
// list (SPEC-049-R028 v0.9.0).
func (a *PrivacyAuthority) UseApprovedCDHashList(list ApprovedCDHashList) {
	if a == nil {
		return
	}
	copyList := list
	copyList.Entries = append([]ApprovedCDHashEntry(nil), list.Entries...)
	a.approvedList.Store(&copyList)
}

// AppAttestBundleFor returns a copy of the verified buyer-verifiable Apple App
// Attest trust bundle for the session's current code-bound posture if present
// and covering keyDigest.
func (a *PrivacyAuthority) AppAttestBundleFor(providerID, session, keyDigest string) *PrivacyAppAttestBundle {
	if a == nil {
		return nil
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	entry := a.sessions[privacySessionID{providerID: providerID, session: session}]
	if entry == nil || !entry.verified || entry.assurance != PrivacyAssuranceCodeBound || entry.bundle == nil {
		return nil
	}
	if keyDigest != "" {
		if _, ok := entry.digests[keyDigest]; !ok {
			return nil
		}
	}
	b := *entry.bundle
	return &b
}

// UseIdentityDirectoryKey installs the SPEC-049-R028 directory signer.
func (a *PrivacyAuthority) UseIdentityDirectoryKey(key ed25519.PrivateKey, ttl time.Duration) error {
	if a == nil {
		return ErrStoreUnavailable
	}
	service, err := NewIdentityDirectoryService(a, key, ttl)
	if err != nil {
		return err
	}
	a.directory = service
	return nil
}

// IdentityDirectory returns the directory signer, or nil when none is loaded.
func (a *PrivacyAuthority) IdentityDirectory() *IdentityDirectoryService {
	if a == nil {
		return nil
	}
	return a.directory
}

func (a *PrivacyAuthority) ChallengeInterval() time.Duration {
	if a == nil || a.interval <= 0 {
		return 60 * time.Second
	}
	return time.Duration(a.interval) * time.Second
}

func (a *PrivacyAuthority) ResponseTimeout() time.Duration {
	if a == nil || a.timeout <= 0 {
		return 10 * time.Second
	}
	return time.Duration(a.timeout) * time.Second
}

func (a *PrivacyAuthority) CandidateSessions(ctx context.Context, now time.Time) ([]KeySession, error) {
	if a == nil || a.store == nil {
		return nil, ErrStoreUnavailable
	}
	return a.store.FreshKeySessions(privacyCtx(ctx), now, KeyClassPrivacy)
}

// AcceptPrivacyKeys accepts an advertisement without an enrollment claim,
// so only configured pins or an existing enrollment can verify it.
func (a *PrivacyAuthority) AcceptPrivacyKeys(ctx context.Context, providerID, session string, recs []PrivacyKeyRecord, now time.Time) error {
	return a.AcceptPrivacyKeysWithClaim(ctx, providerID, session, recs, nil, now)
}

// AcceptPrivacyKeysWithClaim verifies privacy key records against the
// identity key resolved by SPEC-049-R004. A claim only names enrollment
// candidates; it never enrolls (SPEC-049-R025). A claim that differs from an
// active enrollment quarantines (SPEC-049-R026).
func (a *PrivacyAuthority) AcceptPrivacyKeysWithClaim(ctx context.Context, providerID, session string, recs []PrivacyKeyRecord, claim *PrivacyEnrollmentClaim, now time.Time) error {
	if a == nil || a.store == nil {
		return ErrStoreUnavailable
	}
	err := a.acceptPrivacyKeysWithClaim(ctx, providerID, session, recs, claim, now)
	if providerID != "" && session != "" {
		a.noteAdvertisement(privacySessionID{providerID: providerID, session: session}, advertisementRejectReason(err))
	}
	return err
}

func (a *PrivacyAuthority) acceptPrivacyKeysWithClaim(ctx context.Context, providerID, session string, recs []PrivacyKeyRecord, claim *PrivacyEnrollmentClaim, now time.Time) error {
	ctx = privacyCtx(ctx)
	id := privacySessionID{providerID: providerID, session: session}
	if len(recs) == 0 {
		err := a.store.RevokeMissingKeys(ctx, providerID, nil, now, a.replayRetention, KeyClassPrivacy)
		a.forgetAdvertisement(id)
		return err
	}
	if providerID == "" || session == "" {
		return ErrStaleSession
	}
	if len(recs) > a.maxRecords {
		return ErrCapacity
	}
	quarantined, err := a.isQuarantined(ctx, providerID, now)
	if err != nil {
		return err
	}
	if quarantined {
		return ErrPrivacyQuarantined
	}
	keys, changed, err := a.resolveKeys(ctx, providerID, claim)
	if err != nil {
		return err
	}
	if changed {
		return a.failQuarantine(ctx, providerID, now, "privacy_enrollment_key_changed")
	}
	if keys.retiredClaim {
		a.forgetAdvertisement(id)
		return a.reject(privacyKeyRotationPendingReason)
	}
	// Before enrollment the claim is this session's only key source, so it
	// must not change mid-session: records verified under an earlier claim
	// would otherwise sit beside a posture enrolled under a later one.
	if keys.needsEnrollment() && a.sessionClaimChanged(id, claim) {
		revokeErr := a.store.RevokeMissingKeys(ctx, providerID, nil, now, a.replayRetention, KeyClassPrivacy)
		a.forgetAdvertisement(id)
		if revokeErr != nil {
			return revokeErr
		}
		return a.reject("privacy_enrollment_claim_changed")
	}
	publicKey := keys.identity
	if publicKey == nil {
		return fmt.Errorf("%w: provider has no operator pin, enrollment, or claim", ErrInvalidPin)
	}
	type accepted struct {
		record          PrivacyKeyRecord
		immutableDigest string
	}
	verified := make([]accepted, 0, len(recs))
	seenKid := make(map[string]struct{}, len(recs))
	seenDigest := make(map[string]struct{}, len(recs))
	for _, rec := range recs {
		if _, dup := seenKid[rec.KeyRecord.KID]; dup {
			return fmt.Errorf("%w: duplicate kid", ErrInvalidKeyRecord)
		}
		seenKid[rec.KeyRecord.KID] = struct{}{}
		if _, dup := seenDigest[rec.KeyRecord.KeyRecordDigest]; dup {
			return fmt.Errorf("%w: duplicate key digest", ErrInvalidKeyRecord)
		}
		seenDigest[rec.KeyRecord.KeyRecordDigest] = struct{}{}
		pin := identityPinFor(publicKey, rec.KeyRecord)
		if err := rec.KeyRecord.Verify(pin, now); err != nil {
			return err
		}
		if err := rec.Attestation.Verify(pin, rec.Signature, rec.KeyRecord); err != nil {
			return err
		}
		if previous, found, err := a.store.ExistingKeyRecord(ctx, providerID, rec.KeyRecord.KID); err != nil {
			return err
		} else if found && previous.KeyRecordDigest != rec.KeyRecord.KeyRecordDigest {
			if err := ValidateKeyRenewal(previous, rec.KeyRecord, pin, now); err != nil {
				return err
			}
		}
		framing, err := rec.KeyRecord.ImmutableFraming()
		if err != nil {
			return err
		}
		digest := sha256.Sum256(framing)
		verified = append(verified, accepted{record: rec, immutableDigest: base64.RawURLEncoding.EncodeToString(digest[:])})
	}
	postureCD, hasPosture := a.verifiedCDHash(id)
	for _, item := range verified {
		switch a.approve("", "", item.record.Attestation.CodeCDHash, item.record.Attestation.BinaryVersion, false, now) {
		case approvalDenied:
			return a.failQuarantine(ctx, providerID, now, "posture_denied_code_identity")
		case approvalNone:
			// SPEC-049-R006: not yet approved is refused without quarantine.
			return a.reject("posture_unapproved_code_identity")
		}
		if hasPosture && item.record.Attestation.CodeCDHash != postureCD {
			return a.failQuarantine(ctx, providerID, now, "posture_attestation_cdhash_mismatch")
		}
	}
	sort.Slice(verified, func(i, j int) bool { return verified[i].record.KeyRecord.KID < verified[j].record.KeyRecord.KID })
	for _, item := range verified {
		if err := a.store.UpsertKeyRecordClass(ctx, providerID, session, item.record.KeyRecord, item.immutableDigest, now, a.maxRecords, a.replayRetention, KeyClassPrivacy); err != nil {
			return err
		}
		if err := a.store.StorePrivacyAttestation(ctx, providerID, item.record.KeyRecord.KID, item.record.KeyRecord.KeyRecordDigest, item.record.Attestation, item.record.Signature); err != nil {
			return err
		}
	}
	kids := make([]string, 0, len(verified))
	attestations := make(map[string]string, len(verified))
	for _, item := range verified {
		kids = append(kids, item.record.KeyRecord.KID)
		attestations[item.record.KeyRecord.KeyRecordDigest] = item.record.Attestation.CodeCDHash
	}
	if err := a.store.RevokeMissingKeys(ctx, providerID, kids, now, a.replayRetention, KeyClassPrivacy); err != nil {
		return err
	}
	a.storeAdvertisement(id, attestations, claim)
	return nil
}

type resolvedPrivacyKeys struct {
	identity       ed25519.PublicKey
	se             []byte
	identityPinned bool
	sePinned       bool
	enrolled       bool
	// retiredClaim is a claim naming the identity key an accepted rotation
	// retired (SPEC-049-R031 item 7): refused without quarantine.
	retiredClaim bool
}

// needsEnrollment is SPEC-049-R025: no active enrollment and at least one key
// that configuration does not pin.
func (k resolvedPrivacyKeys) needsEnrollment() bool {
	return !k.enrolled && !(k.identityPinned && k.sePinned)
}

// resolveKeys applies SPEC-049-R004 v0.9.0: active durable enrollment only,
// or before enrollment the live session's privacy-enrollment-v1 claim.
// Configuration pins never override enrolled privacy records.
func (a *PrivacyAuthority) resolveKeys(ctx context.Context, providerID string, claim *PrivacyEnrollmentClaim) (resolvedPrivacyKeys, bool, error) {
	var keys resolvedPrivacyKeys
	enrollment, enrolled, err := a.store.ActivePrivacyEnrollment(ctx, providerID)
	if err != nil {
		return resolvedPrivacyKeys{}, false, err
	}
	if enrolled {
		keys.enrolled = true
		changed := false
		if claim != nil {
			identityChanged := claim.IdentityPublicKey != enrollment.IdentityPublicKey
			seChanged := claim.SEPublicKey != enrollment.SEPublicKey
			if identityChanged && !seChanged && enrollment.PreviousIdentityFingerprint != "" {
				if decoded, err := decodeBase64URLFixed(claim.IdentityPublicKey, ed25519.PublicKeySize); err == nil &&
					PublicKeyFingerprint(decoded) == enrollment.PreviousIdentityFingerprint {
					keys.retiredClaim = true
					identityChanged = false
				}
			}
			changed = identityChanged || seChanged
		}
		decodedID, err := decodeBase64URLFixed(enrollment.IdentityPublicKey, ed25519.PublicKeySize)
		if err != nil {
			return resolvedPrivacyKeys{}, false, fmt.Errorf("%w: stored enrollment identity", ErrStoreUnavailable)
		}
		keys.identity = ed25519.PublicKey(decodedID)
		decodedSE, err := DecodeSEPublicKey(enrollment.SEPublicKey)
		if err != nil {
			return resolvedPrivacyKeys{}, false, fmt.Errorf("%w: stored enrollment secure enclave key", ErrStoreUnavailable)
		}
		keys.se = decodedSE
		return keys, changed, nil
	}
	if claim != nil {
		if decoded, err := decodeBase64URLFixed(claim.IdentityPublicKey, ed25519.PublicKeySize); err == nil {
			keys.identity = ed25519.PublicKey(decoded)
		}
		if decoded, err := DecodeSEPublicKey(claim.SEPublicKey); err == nil {
			keys.se = decoded
		}
	}
	return keys, false, nil
}

func (a *PrivacyAuthority) BeginChallenge(providerID, session string, now time.Time) (string, int64, error) {
	if a == nil {
		return "", 0, ErrStoreUnavailable
	}
	if providerID == "" || session == "" {
		return "", 0, ErrStaleSession
	}
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", 0, err
	}
	nonce := base64.RawURLEncoding.EncodeToString(buf)
	issued := now.Unix()
	id := privacySessionID{providerID: providerID, session: session}
	a.mu.Lock()
	defer a.mu.Unlock()
	entry := a.ensureLocked(id)
	entry.nonce = nonce
	entry.nonceIssued = issued
	entry.hasNonce = true
	entry.generation = a.nextGenerationLocked()
	entry.boundGen = a.closedGen[id]
	entry.epoch = a.epochs[providerID]
	return nonce, issued, nil
}

func (a *PrivacyAuthority) NoteChallengeTimeout(providerID, session string) {
	if a == nil {
		return
	}
	id := privacySessionID{providerID: providerID, session: session}
	a.mu.Lock()
	defer a.mu.Unlock()
	entry := a.sessions[id]
	if entry == nil {
		return
	}
	entry.hasNonce = false
	entry.nonce = ""
	entry.verified = false
	entry.digests = nil
	entry.generation = a.nextGenerationLocked()
}

func (a *PrivacyAuthority) DropSession(providerID, session string) {
	if a == nil {
		return
	}
	id := privacySessionID{providerID: providerID, session: session}
	a.mu.Lock()
	defer a.mu.Unlock()
	delete(a.sessions, id)
	a.closedGen[id]++
}

func (a *PrivacyAuthority) VerifyPosture(ctx context.Context, providerID, session, nonce string, raw []byte, sessionSEKey []byte, now time.Time) error {
	_, err := a.VerifyPostureWithEvidence(ctx, providerID, session, nonce, raw, nil, sessionSEKey, now)
	return err
}

// VerifyPostureWithEvidence is VerifyPosture with the SPEC-049-R033
// code-bound evidence the session sent for this posture (nil when none). The
// evidence only decides the label of a posture that verifies on its own; it
// never makes a posture fail.
func (a *PrivacyAuthority) VerifyPostureWithEvidence(ctx context.Context, providerID, session, nonce string, raw, evidence []byte, sessionSEKey []byte, now time.Time) (CodeBoundOutcome, error) {
	return a.VerifyPostureWithEvidences(ctx, providerID, session, nonce, raw, evidence, nil, sessionSEKey, now)
}

// VerifyPostureWithEvidences is VerifyPostureWithEvidence for a session that
// may also have sent a v2 message (nil when none).
func (a *PrivacyAuthority) VerifyPostureWithEvidences(ctx context.Context, providerID, session, nonce string, raw, evidence, evidenceV2 []byte, sessionSEKey []byte, now time.Time) (CodeBoundOutcome, error) {
	var outcome CodeBoundOutcome
	if err := a.verifyPosture(ctx, providerID, session, nonce, raw, evidence, evidenceV2, sessionSEKey, now, &outcome); err != nil {
		return CodeBoundOutcome{}, err
	}
	return outcome, nil
}

func (a *PrivacyAuthority) verifyPosture(ctx context.Context, providerID, session, nonce string, raw, evidence, evidenceV2 []byte, sessionSEKey []byte, now time.Time, outcome *CodeBoundOutcome) error {
	if a == nil || a.store == nil {
		return ErrStoreUnavailable
	}
	ctx = privacyCtx(ctx)
	if len(raw) == 0 || len(raw) > MaxPrivacyPostureResponseBytes {
		return a.reject("posture_closed")
	}
	response, err := parsePrivacyPostureResponse(raw)
	if err != nil {
		return a.reject("posture_closed")
	}
	statement, err := ParsePostureStatement(response.Statement)
	if err != nil {
		return a.reject("posture_closed")
	}
	id := privacySessionID{providerID: providerID, session: session}
	snap, ok := a.consumeChallenge(id, nonce, statement.Nonce)
	if !ok {
		return a.reject("posture_nonce_mismatch")
	}
	framing, err := statement.Framing()
	if err != nil {
		return a.reject("posture_closed")
	}
	keys, changed, err := a.resolveKeys(ctx, providerID, snap.claim)
	if err != nil {
		a.NoteChallengeTimeout(providerID, session)
		return err
	}
	if changed {
		return a.failQuarantine(ctx, providerID, now, "privacy_enrollment_key_changed")
	}
	if keys.retiredClaim {
		a.NoteChallengeTimeout(providerID, session)
		return a.reject(privacyKeyRotationPendingReason)
	}
	sePin, idPub := keys.se, keys.identity
	if sePin == nil || idPub == nil {
		return a.reject("posture_pin_missing")
	}
	if !verifySEPosture(sePin, framing, response.SESignature) || !verifyIdentityPosture(idPub, framing, response.IdentitySignature) {
		// SPEC-049-R031 item 7: a posture this session signed with the key a
		// rotation just retired is refused, not quarantined.
		if retired := a.retiredIdentity(id); retired != nil && verifySEPosture(sePin, framing, response.SESignature) && verifyIdentityPosture(retired, framing, response.IdentitySignature) {
			a.NoteChallengeTimeout(providerID, session)
			return a.reject(privacyKeyRotationPendingReason)
		}
		return a.failQuarantine(ctx, providerID, now, "posture_signature_failure")
	}
	// A consumed challenge that fails without quarantine also clears the
	// session's earlier posture, so eligibility never outlives a failed
	// re-check until max age.
	if statement.ProviderID != providerID || statement.AssignedSession != session {
		a.NoteChallengeTimeout(providerID, session)
		return a.reject("posture_session_binding")
	}
	reason, quarantine := a.policyFailure(statement, snap, sessionSEKey, sePin, now)
	if reason != "" {
		if quarantine {
			return a.failQuarantine(ctx, providerID, now, reason)
		}
		a.NoteChallengeTimeout(providerID, session)
		return a.reject(reason)
	}
	skewed := abs64(now.Unix()-statement.IssuedAtUnix) > privacyClockSkewSeconds
	late := a.late(now.Unix(), snap.issuedAt)
	backendOK := a.backendAllowed(statement.SEKeyBackend)
	if late || skewed || !backendOK {
		a.NoteChallengeTimeout(providerID, session)
	}
	if skewed {
		return a.reject("posture_clock_skew")
	}
	if !backendOK {
		return a.reject("posture_key_backend")
	}
	if late {
		return a.reject("posture_timeout")
	}
	disabled, err := a.store.PrivacyDisabled(ctx)
	if err != nil {
		a.NoteChallengeTimeout(providerID, session)
		return err
	}
	if disabled {
		a.NoteChallengeTimeout(providerID, session)
		return a.reject("privacy_class_disabled")
	}
	quarantined, err := a.isQuarantined(ctx, providerID, now)
	if err != nil {
		a.NoteChallengeTimeout(providerID, session)
		return err
	}
	if quarantined {
		a.NoteChallengeTimeout(providerID, session)
		return ErrPrivacyQuarantined
	}
	// SPEC-049-R033 / SPEC-049-R004 v0.9.0: evaluate code-bound evidence before
	// committing durable enrollment so an unattested posture never writes to
	// privacy_enrollments or enters the identity directory.
	*outcome = a.evaluateCodeBoundBoth(ctx, providerID, session, statement, framing, sePin, idPub, evidence, evidenceV2, now)
	if keys.needsEnrollment() {
		if outcome.Assurance != PrivacyAssuranceCodeBound {
			a.NoteChallengeTimeout(providerID, session)
			return a.reject("posture_code_bound_required")
		}
		// SPEC-049-R025: only a still-current session whose listed keys are
		// still fresh may enroll. A replaced session, or one whose keys a
		// concurrent reenroll revoked, cannot write an enrollment.
		if !a.postureStillCurrent(id, snap) {
			a.NoteChallengeTimeout(providerID, session)
			return a.reject("posture_closed")
		}
		// The enrollment is durable before this posture counts as verified,
		// and the store re-checks the listed keys' freshness inside the same
		// transaction, so a concurrent reenroll cannot interleave.
		err := a.store.EnrollPrivacyIdentityForSession(ctx, session, statement.PrivacyKeyRecordDigests, now, PrivacyEnrollment{
			ProviderID:          providerID,
			IdentityPublicKey:   encodeBase64URL(idPub),
			IdentityFingerprint: PublicKeyFingerprint(idPub),
			SEPublicKey:         base64.StdEncoding.EncodeToString(sePin),
			SEFingerprint:       PublicKeyFingerprint(sePin),
			TeamID:              statement.TeamID,
			SigningIdentifier:   statement.SigningIdentifier,
			CodeCDHash:          statement.CodeCDHash,
			BinaryVersion:       statement.BinaryVersion,
			EnrolledAtUnix:      now.Unix(),
		})
		switch {
		case errors.Is(err, ErrEnrollmentKeyChanged):
			return a.failQuarantine(ctx, providerID, now, "privacy_enrollment_key_changed")
		case errors.Is(err, ErrEnrollmentKeyInUse):
			a.NoteChallengeTimeout(providerID, session)
			return a.reject("privacy_enrollment_key_in_use")
		case errors.Is(err, ErrEnrollmentKeysStale):
			a.NoteChallengeTimeout(providerID, session)
			return a.reject("posture_keys_stale")
		case err != nil:
			a.NoteChallengeTimeout(providerID, session)
			return err
		}
	}
	if !a.commitPosture(id, snap, statement, outcome.Assurance, outcome.Bundle, now) {
		return a.reject("posture_closed")
	}
	return nil
}

func (a *PrivacyAuthority) Eligible(providerID, session, keyDigest string, now time.Time) (time.Time, bool) {
	verifiedAt, reason := a.eligibilityReason(providerID, session, keyDigest, "", now, false)
	return verifiedAt, reason == ""
}

// EligibilityReason evaluates the same fail-closed gate and returns only a
// SPEC-049-R030 reason. No provider identity, key, or request data is
// included; callers must not expose the reason to the buyer.
func (a *PrivacyAuthority) EligibilityReason(providerID, session, keyDigest string, now time.Time) (time.Time, string) {
	return a.eligibilityReason(providerID, session, keyDigest, "", now, true)
}

// EligibilityReasonFor is EligibilityReason for a request that needs the
// SPEC-049-R034 label assurance: the label, the listed key, and the code
// identity all come from one posture, which must still be current when the
// store checks finish. quick skips the not-enrolled split, as
// QuickEligibilityReason does.
func (a *PrivacyAuthority) EligibilityReasonFor(providerID, session, keyDigest, assurance string, now time.Time, quick bool) (time.Time, string) {
	return a.eligibilityReason(providerID, session, keyDigest, assurance, now, !quick)
}

// QuickEligibilityReason is EligibilityReason without the store lookup that
// splits an unverified session: it reports posture_unverified for both.
// Selection uses it per candidate and explains once with UnverifiedReason.
func (a *PrivacyAuthority) QuickEligibilityReason(providerID, session, keyDigest string, now time.Time) (time.Time, string) {
	return a.eligibilityReason(providerID, session, keyDigest, "", now, false)
}

// eligibilityReason is the gate. explain adds the store lookup that splits an
// unverified session into not enrolled and posture unverified.
func (a *PrivacyAuthority) eligibilityReason(providerID, session, keyDigest, assurance string, now time.Time, explain bool) (time.Time, string) {
	if a == nil || a.store == nil {
		return time.Time{}, PrivacyRejectClassNotConfigured
	}
	if keyDigest == "" {
		return time.Time{}, PrivacyRejectKeyNotInPosture
	}
	id := privacySessionID{providerID: providerID, session: session}
	a.mu.Lock()
	entry := a.sessions[id]
	if entry == nil || !entry.verified {
		a.mu.Unlock()
		if !explain {
			return time.Time{}, PrivacyRejectPostureUnverified
		}
		return time.Time{}, a.UnverifiedReason(providerID)
	}
	verifiedAt := entry.verifiedAt
	teamID, signingID, cdhash, binary := entry.teamID, entry.signingID, entry.cdhash, entry.binary
	_, listed := entry.digests[keyDigest]
	label := entry.assurance
	a.mu.Unlock()
	if a.afterEligibilitySnapshot != nil {
		a.afterEligibilitySnapshot()
	}
	if !listed {
		return time.Time{}, PrivacyRejectKeyNotInPosture
	}
	if now.Sub(verifiedAt) > time.Duration(a.maxAge)*time.Second {
		return time.Time{}, PrivacyRejectPostureExpired
	}
	if !a.identityMatches(teamID, signingID, cdhash, binary, now) {
		return time.Time{}, PrivacyRejectCodeIdentityUnapproved
	}
	ctx := context.Background()
	disabled, err := a.store.PrivacyDisabled(ctx)
	if err != nil {
		return time.Time{}, PrivacyRejectStoreUnavailable
	}
	if disabled {
		return time.Time{}, PrivacyRejectKillSwitch
	}
	quarantined, err := a.isQuarantined(ctx, providerID, now)
	if err != nil {
		return time.Time{}, PrivacyRejectStoreUnavailable
	}
	if quarantined {
		return time.Time{}, PrivacyRejectProviderQuarantined
	}
	fresh, err := a.store.PrivacyKeyFresh(ctx, providerID, session, keyDigest, now)
	if err != nil {
		return time.Time{}, PrivacyRejectStoreUnavailable
	}
	if !fresh {
		return time.Time{}, PrivacyRejectKeyStaleOrRevoked
	}
	// SPEC-049-R034 v0.9.0 (C1): route privacy work only to code_bound_attested
	// postures; device_bound_self_attested_beta is retired. Reject any explicit
	// non-code-bound assurance (e.g., an in-flight pre-upgrade reservation row)
	// and verify the live posture label matches code_bound_attested.
	if assurance != "" && assurance != PrivacyAssuranceCodeBound {
		return time.Time{}, PrivacyRejectAssuranceUnavailable
	}
	a.mu.Lock()
	current := a.sessions[id]
	same := current != nil && current.verified && current.verifiedAt.Equal(verifiedAt) && current.assurance == label
	a.mu.Unlock()
	if !same {
		return time.Time{}, PrivacyRejectPostureUnverified
	}
	if label != PrivacyAssuranceCodeBound {
		return time.Time{}, PrivacyRejectAssuranceUnavailable
	}
	return verifiedAt, ""
}

// UnverifiedReason splits a session without a verified posture into a
// provider whose keys do not resolve yet (no pins and no enrollment) and an
// enrolled one whose posture is missing or was cleared.
func (a *PrivacyAuthority) UnverifiedReason(providerID string) string {
	if a == nil || a.store == nil {
		return PrivacyRejectClassNotConfigured
	}
	_, enrolled, err := a.store.ActivePrivacyEnrollment(context.Background(), providerID)
	switch {
	case err != nil:
		return PrivacyRejectStoreUnavailable
	case !enrolled:
		return PrivacyRejectProviderNotEnrolled
	}
	return PrivacyRejectPostureUnverified
}

func (a *PrivacyAuthority) identityMatches(teamID, signingID, cdhash, binary string, now time.Time) bool {
	return a.approve(teamID, signingID, cdhash, binary, true, now) == approvalApproved
}

type codeApproval int

const (
	approvalNone codeApproval = iota
	approvalApproved
	approvalDenied
)

// approve is SPEC-049-R006: the deny list wins; configuration entries for
// the same identity govern (an entry naming another binary version withdraws
// approval; entries have no calendar expiry, #1938); otherwise
// a release-derived identity with the same binary version approves. A key
// attestation carries no team, so it is matched with requireTeam false.
func (a *PrivacyAuthority) approve(teamID, signingID, cdhash, binary string, requireTeam bool, now time.Time) codeApproval {
	if _, denied := a.denied[cdhash]; denied {
		return approvalDenied
	}
	if list := a.approvedList.Load(); list != nil {
		if requireTeam {
			if list.Contains(teamID, signingID, cdhash, binary) {
				return approvalApproved
			}
			return approvalNone
		}
		if list.ContainsCDHash(cdhash, binary) {
			return approvalApproved
		}
		return approvalNone
	}
	configured := false
	for _, identity := range a.identities {
		if identity.CDHash != cdhash {
			continue
		}
		if requireTeam && (identity.TeamID != teamID || identity.SigningIdentifier != signingID) {
			continue
		}
		configured = true
		if identity.BinaryVersion == "" || identity.BinaryVersion == binary {
			return approvalApproved
		}
	}
	if configured {
		return approvalNone
	}
	a.releaseMu.RLock()
	defer a.releaseMu.RUnlock()
	for _, identity := range a.release {
		if identity.CDHash != cdhash || identity.BinaryVersion != binary {
			continue
		}
		if requireTeam && (identity.TeamID != teamID || identity.SigningIdentifier != signingID) {
			continue
		}
		return approvalApproved
	}
	return approvalNone
}

// ConfigureReleaseIdentities sets the SPEC-049-R027 source and loads it once.
func (a *PrivacyAuthority) ConfigureReleaseIdentities(dir string, key *ecdsa.PublicKey) ReleaseIdentityLoad {
	if a == nil {
		return ReleaseIdentityLoad{}
	}
	a.releaseMu.Lock()
	a.releaseDir, a.releaseKey = dir, key
	a.releaseMu.Unlock()
	return a.RefreshReleaseIdentities()
}

// ReleaseIdentityLoad reports one release-derived reload. Rejected holds
// file names only, never content.
type ReleaseIdentityLoad struct {
	Configured bool
	Identities int
	Rejected   []string
	Err        error
}

// RefreshReleaseIdentities reloads release-derived approvals. A directory
// error leaves an empty set until the next successful load (fail closed).
func (a *PrivacyAuthority) RefreshReleaseIdentities() ReleaseIdentityLoad {
	if a == nil {
		return ReleaseIdentityLoad{}
	}
	a.releaseMu.RLock()
	dir, key := a.releaseDir, a.releaseKey
	a.releaseMu.RUnlock()
	if dir == "" || key == nil {
		return ReleaseIdentityLoad{}
	}
	identities, rejected, err := LoadReleaseCodeIdentities(dir, key)
	a.releaseMu.Lock()
	a.release = identities
	a.releaseMu.Unlock()
	if m := a.observer(); m != nil {
		m.SetPrivacyReleaseIdentityVersions(releaseVersions(identities))
	}
	return ReleaseIdentityLoad{Configured: true, Identities: len(identities), Rejected: rejected, Err: err}
}

// policyFailure returns the first failing check and whether it quarantines.
// Only an unapproved, not denied, code identity is refused without one.
func (a *PrivacyAuthority) policyFailure(statement PostureStatement, snap postureSnapshot, sessionSEKey, sePin []byte, now time.Time) (string, bool) {
	approval := a.approve(statement.TeamID, statement.SigningIdentifier, statement.CodeCDHash, statement.BinaryVersion, true, now)
	if approval == approvalDenied {
		return "posture_denied_code_identity", true
	}
	if !requiredPosture(statement) {
		return "posture_required_value", true
	}
	if snap.hasSeq && statement.Sequence <= snap.seq {
		return "posture_sequence_regression", true
	}
	if snap.hasCDHash && statement.CodeCDHash != snap.cdhash {
		return "posture_cdhash_changed", true
	}
	for _, attested := range snap.attestations {
		if attested != statement.CodeCDHash {
			return "posture_attestation_cdhash_mismatch", true
		}
	}
	if seKeyMismatch(sessionSEKey, sePin) {
		return "posture_se_key_mismatch", true
	}
	if approval != approvalApproved {
		return "posture_unapproved_code_identity", false
	}
	return "", false
}

func requiredPosture(statement PostureStatement) bool {
	return statement.HardenedRuntime && statement.LibraryValidation && statement.PTDenyAttachApplied &&
		statement.CoreDumpsDisabled && statement.SIPEnabled && statement.DiagnosticEnvClear &&
		statement.KVDiskTierDisabled && !statement.GetTaskAllow && !statement.CSDebugged && !statement.PTraced
}

func (a *PrivacyAuthority) failQuarantine(ctx context.Context, providerID string, now time.Time, reason string) error {
	if m := a.observer(); m != nil {
		m.IncPrivacyPostureRejection(reason)
	}
	if err := a.recordQuarantine(ctx, providerID, now, reason); err != nil {
		return err
	}
	return &privacyRejection{base: ErrPrivacyQuarantined, reason: reason}
}

func (a *PrivacyAuthority) recordQuarantine(ctx context.Context, providerID string, now time.Time, reason string) error {
	dur := time.Duration(a.quarantine) * time.Second
	a.mu.Lock()
	a.quarantineSeq++
	token := a.quarantineSeq
	a.mu.Unlock()
	clearGeneration, clearGenErr := a.store.OperatorClearGeneration(ctx, providerID)
	// The in-memory invalidation runs even when the store write fails, so a
	// posture failure never leaves the live session eligible.
	writeErr := a.store.QuarantineAndRevokePrivacy(ctx, providerID, reason, now, dur, a.replayRetention)
	a.mu.Lock()
	// A failed durable write keeps an in-memory latch that blocks the
	// provider and retries the write until it lands.
	if writeErr != nil {
		if clearGenErr != nil {
			clearGeneration = unknownOperatorClearGeneration
		}
		if pending, ok := a.pendingQuarantine[providerID]; !ok || pending.token <= token {
			a.pendingQuarantine[providerID] = pendingQuarantine{reason: reason, clearGeneration: clearGeneration, token: token}
		}
	} else {
		a.deletePendingQuarantineThroughLocked(providerID, token)
	}
	a.epochs[providerID]++
	epoch := a.epochs[providerID]
	for id, entry := range a.sessions {
		if id.providerID != providerID {
			continue
		}
		entry.epoch = epoch
		entry.generation = a.nextGenerationLocked()
		entry.verified = false
		entry.digests = nil
		entry.attestations = nil
		entry.hasNonce = false
		entry.nonce = ""
	}
	a.mu.Unlock()
	return writeErr
}

func (a *PrivacyAuthority) consumeChallenge(id privacySessionID, nonce, statementNonce string) (postureSnapshot, bool) {
	a.mu.Lock()
	defer a.mu.Unlock()
	entry := a.sessions[id]
	if entry == nil || !entry.hasNonce || entry.nonce != nonce || statementNonce != nonce {
		return postureSnapshot{}, false
	}
	snap := postureSnapshot{
		generation:   entry.generation,
		boundGen:     entry.boundGen,
		epoch:        entry.epoch,
		seq:          entry.seq,
		hasSeq:       entry.hasSeq,
		cdhash:       entry.cdhash,
		hasCDHash:    entry.hasCDHash,
		attestations: copyAttestations(entry.attestations),
		claim:        entry.claim,
		issuedAt:     entry.nonceIssued,
	}
	entry.hasNonce = false
	entry.nonce = ""
	return snap, true
}

// isQuarantined is the durable quarantine plus the in-memory latch of a
// quarantine whose durable write failed. A latched provider stays
// quarantined; each check retries the durable write.
func (a *PrivacyAuthority) isQuarantined(ctx context.Context, providerID string, now time.Time) (bool, error) {
	a.mu.Lock()
	pending, latched := a.pendingQuarantine[providerID]
	a.mu.Unlock()
	if latched {
		// An operator unquarantine or reenroll after the latch wins. The
		// retry and the generation check are one transaction, so a retry
		// cannot re-create a quarantine that the operator already lifted.
		dur := time.Duration(a.quarantine) * time.Second
		cleared, err := a.store.RetryLatchedQuarantine(ctx, providerID, pending.reason, pending.clearGeneration, now, dur, a.replayRetention)
		if err == nil && cleared {
			a.mu.Lock()
			current := a.deletePendingQuarantineThroughLocked(providerID, pending.token)
			a.mu.Unlock()
			if !current {
				return true, nil
			}
			return a.store.IsQuarantined(ctx, providerID, now)
		}
		if err == nil {
			a.mu.Lock()
			a.deletePendingQuarantineThroughLocked(providerID, pending.token)
			a.mu.Unlock()
		}
		return true, nil
	}
	return a.store.IsQuarantined(ctx, providerID, now)
}

// pendingQuarantine is a quarantine whose durable write failed.
type pendingQuarantine struct {
	reason          string
	clearGeneration int64
	token           uint64
}

// unknownOperatorClearGeneration is intentionally above any practical operator
// clear sequence. If the baseline cannot be read, recovery fails closed: later
// checks may still make the quarantine durable, but they do not discard the
// latch merely because an operator-clear row exists.
const unknownOperatorClearGeneration int64 = 1 << 62

func (a *PrivacyAuthority) deletePendingQuarantineThroughLocked(providerID string, token uint64) bool {
	pending, ok := a.pendingQuarantine[providerID]
	if !ok {
		return true
	}
	if pending.token > token {
		return false
	}
	delete(a.pendingQuarantine, providerID)
	return true
}

// postureStillCurrent reports whether the session that received the
// challenge is still the live, unreplaced one the snapshot was taken from.
func (a *PrivacyAuthority) postureStillCurrent(id privacySessionID, snap postureSnapshot) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	entry := a.sessions[id]
	return entry != nil && entry.generation == snap.generation && entry.boundGen == snap.boundGen &&
		entry.epoch == snap.epoch && a.epochs[id.providerID] == snap.epoch && a.closedGen[id] == snap.boundGen
}

func (a *PrivacyAuthority) commitPosture(id privacySessionID, snap postureSnapshot, statement PostureStatement, assurance string, bundle *PrivacyAppAttestBundle, now time.Time) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	entry := a.sessions[id]
	if entry == nil || entry.generation != snap.generation || entry.boundGen != snap.boundGen || entry.epoch != snap.epoch {
		return false
	}
	if a.epochs[id.providerID] != snap.epoch || a.closedGen[id] != snap.boundGen {
		return false
	}
	entry.verified = true
	entry.verifiedAt = now
	entry.assurance = assurance
	entry.bundle = bundle
	entry.cdhash = statement.CodeCDHash
	entry.hasCDHash = true
	entry.teamID = statement.TeamID
	entry.signingID = statement.SigningIdentifier
	entry.binary = statement.BinaryVersion
	digests := make(map[string]struct{}, len(statement.PrivacyKeyRecordDigests))
	for _, digest := range statement.PrivacyKeyRecordDigests {
		digests[digest] = struct{}{}
	}
	entry.digests = digests
	entry.seq = statement.Sequence
	entry.hasSeq = true
	return true
}

func (a *PrivacyAuthority) retiredIdentity(id privacySessionID) ed25519.PublicKey {
	a.mu.Lock()
	defer a.mu.Unlock()
	if entry := a.sessions[id]; entry != nil && len(entry.retiredIdentity) == ed25519.PublicKeySize {
		return entry.retiredIdentity
	}
	return nil
}

func (a *PrivacyAuthority) verifiedCDHash(id privacySessionID) (string, bool) {
	a.mu.Lock()
	defer a.mu.Unlock()
	entry := a.sessions[id]
	if entry == nil || !entry.verified || !entry.hasCDHash {
		return "", false
	}
	return entry.cdhash, true
}

// sessionClaimChanged reports a claim that differs from the one this session
// already advertised. A first claim, or a repeat of the same one, is not a
// change.
func (a *PrivacyAuthority) sessionClaimChanged(id privacySessionID, claim *PrivacyEnrollmentClaim) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	entry := a.sessions[id]
	if entry == nil || entry.claim == nil {
		return false
	}
	return claim == nil || *entry.claim != *claim
}

func (a *PrivacyAuthority) storeAdvertisement(id privacySessionID, attestations map[string]string, claim *PrivacyEnrollmentClaim) {
	a.mu.Lock()
	defer a.mu.Unlock()
	entry := a.ensureLocked(id)
	entry.attestations = attestations
	if claim != nil {
		copied := *claim
		entry.claim = &copied
	} else {
		entry.claim = nil
	}
}

// noteAdvertisement records the routing reason of the session's last key
// advertisement. It never creates state for an accepted advertisement.
func (a *PrivacyAuthority) noteAdvertisement(id privacySessionID, reason string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if reason == "" {
		if entry := a.sessions[id]; entry != nil {
			entry.advertReject = ""
		}
		return
	}
	a.ensureLocked(id).advertReject = reason
}

// AdvertisementRejection returns the SPEC-049-R030 reason the session's last
// privacy key advertisement was refused for, or "" when none was refused.
func (a *PrivacyAuthority) AdvertisementRejection(providerID, session string) string {
	if a == nil {
		return ""
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if entry := a.sessions[privacySessionID{providerID: providerID, session: session}]; entry != nil {
		return entry.advertReject
	}
	return ""
}

func (a *PrivacyAuthority) forgetAdvertisement(id privacySessionID) {
	a.mu.Lock()
	defer a.mu.Unlock()
	entry := a.sessions[id]
	if entry == nil {
		return
	}
	entry.attestations = nil
	entry.claim = nil
	entry.verified = false
	entry.digests = nil
	entry.hasNonce = false
	entry.nonce = ""
	entry.generation = a.nextGenerationLocked()
}

func (a *PrivacyAuthority) ensureLocked(id privacySessionID) *privacySession {
	entry := a.sessions[id]
	if entry == nil {
		entry = &privacySession{epoch: a.epochs[id.providerID], boundGen: a.closedGen[id]}
		a.sessions[id] = entry
	}
	return entry
}

func (a *PrivacyAuthority) nextGenerationLocked() uint64 {
	a.generation++
	if a.generation == 0 {
		a.generation = 1
	}
	return a.generation
}

func (a *PrivacyAuthority) late(nowUnix, issuedAt int64) bool {
	elapsed := nowUnix - issuedAt
	return elapsed < 0 || elapsed > int64(a.timeout)
}

func (a *PrivacyAuthority) backendAllowed(backend string) bool {
	_, ok := a.backends[backend]
	return ok
}

func identityPinFor(publicKey ed25519.PublicKey, record KeyRecord) IdentityPin {
	fingerprint := sha256.Sum256(publicKey)
	return IdentityPin{
		Version:           PinVersion,
		IdentityPublicKey: base64.RawURLEncoding.EncodeToString(publicKey),
		Fingerprint:       base64.RawURLEncoding.EncodeToString(fingerprint[:]),
		Models:            append([]string(nil), record.Models...),
		EndpointFamilies:  append([]string(nil), record.EndpointFamilies...),
		NotBeforeUnix:     0,
		ExpiresAtUnix:     math.MaxInt64,
	}
}

func copyAttestations(in map[string]string) map[string]string {
	if len(in) == 0 {
		return nil
	}
	out := make(map[string]string, len(in))
	for digest, cdhash := range in {
		out[digest] = cdhash
	}
	return out
}

func seKeyMismatch(sessionSE, pin []byte) bool {
	if len(sessionSE) == 0 {
		return false
	}
	if len(sessionSE) != 64 || len(pin) != 64 {
		return true
	}
	return subtle.ConstantTimeCompare(sessionSE, pin) != 1
}

func verifySEPosture(pin, framing []byte, signatureB64 string) bool {
	decoded, err := base64.RawURLEncoding.Strict().DecodeString(signatureB64)
	if err != nil || signatureB64 == "" || base64.RawURLEncoding.EncodeToString(decoded) != signatureB64 || len(pin) != 64 {
		return false
	}
	x := new(big.Int).SetBytes(pin[:32])
	y := new(big.Int).SetBytes(pin[32:])
	if !elliptic.P256().IsOnCurve(x, y) {
		return false
	}
	digest := sha256.Sum256(framing)
	pub := &ecdsa.PublicKey{Curve: elliptic.P256(), X: x, Y: y}
	return ecdsa.VerifyASN1(pub, digest[:], decoded)
}

func verifyIdentityPosture(publicKey ed25519.PublicKey, framing []byte, signatureB64 string) bool {
	decoded, err := base64.RawURLEncoding.Strict().DecodeString(signatureB64)
	if err != nil || len(decoded) != ed25519.SignatureSize || base64.RawURLEncoding.EncodeToString(decoded) != signatureB64 {
		return false
	}
	return ed25519.Verify(publicKey, framing, decoded)
}

func privacyReject(reason string) error {
	return &privacyRejection{base: ErrPrivacyRejected, reason: reason}
}

// privacyRejection is a rejection or quarantine with its fixed reason code.
// Error() keeps the "<sentinel>: <reason>" form.
type privacyRejection struct {
	base   error
	reason string
}

func (e *privacyRejection) Error() string { return e.base.Error() + ": " + e.reason }
func (e *privacyRejection) Unwrap() error { return e.base }

// advertisementRejectReason maps a key advertisement failure to the
// SPEC-049-R030 routing reason it leaves behind for selection.
func advertisementRejectReason(err error) string {
	if err == nil {
		return ""
	}
	if errors.Is(err, ErrPrivacyQuarantined) {
		return PrivacyRejectProviderQuarantined
	}
	var rejection *privacyRejection
	if errors.As(err, &rejection) {
		switch rejection.reason {
		case "posture_unapproved_code_identity":
			return PrivacyRejectCodeIdentityUnapproved
		case "privacy_enrollment_claim_changed", "privacy_enrollment_key_in_use", "privacy_key_rotation_pending":
			return PrivacyRejectProviderNotEnrolled
		}
		return PrivacyRejectOther
	}
	switch {
	case errors.Is(err, ErrStoreUnavailable):
		return PrivacyRejectStoreUnavailable
	case errors.Is(err, ErrInvalidPin):
		return PrivacyRejectProviderNotEnrolled
	case errors.Is(err, ErrCapacity), errors.Is(err, ErrKeyRevoked), errors.Is(err, ErrReservationMismatch):
		return PrivacyRejectOther
	}
	return PrivacyRejectKeyAttestationMismatch
}

func privacyCtx(ctx context.Context) context.Context {
	if ctx == nil {
		return context.Background()
	}
	return ctx
}

func abs64(value int64) int64 {
	if value < 0 {
		return -value
	}
	return value
}

type privacyPostureWire struct {
	Type              string          `json:"type"`
	Version           int             `json:"version"`
	Statement         json.RawMessage `json:"statement"`
	SESignature       string          `json:"se_signature"`
	IdentitySignature string          `json:"identity_signature"`
}

func parsePrivacyPostureResponse(raw []byte) (privacyPostureWire, error) {
	var response privacyPostureWire
	if err := decodeClosed(raw, &response, []string{"type", "version", "statement", "se_signature", "identity_signature"}); err != nil {
		return privacyPostureWire{}, err
	}
	if response.Type != privacyPostureResponseType || response.Version != 1 {
		return privacyPostureWire{}, ErrInvalidPrivacy
	}
	statement := bytesTrimSpace(response.Statement)
	if len(statement) == 0 || statement[0] != '{' {
		return privacyPostureWire{}, ErrInvalidPrivacy
	}
	return response, nil
}

func bytesTrimSpace(raw []byte) []byte {
	start := 0
	for start < len(raw) && (raw[start] == ' ' || raw[start] == '\n' || raw[start] == '\r' || raw[start] == '\t') {
		start++
	}
	end := len(raw)
	for end > start && (raw[end-1] == ' ' || raw[end-1] == '\n' || raw[end-1] == '\r' || raw[end-1] == '\t') {
		end--
	}
	return raw[start:end]
}
