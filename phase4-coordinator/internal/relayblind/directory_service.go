package relayblind

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"syscall"
	"time"
)

// identityDirectoryCacheTTL bounds how long one signed envelope is reused
// (SPEC-049-R028).
const identityDirectoryCacheTTL = 15 * time.Second

const maxIdentityDirectoryKeyFileBytes = 256

// IdentityDirectoryService signs the SPEC-049-R028 directory with the online
// directory key. The private key never leaves this value.
type IdentityDirectoryService struct {
	authority *PrivacyAuthority
	key       ed25519.PrivateKey
	ttl       time.Duration

	mu          sync.Mutex
	cached      []byte
	cachedEntry DirectoryLogEntry
	cachedAt    time.Time
}

func NewIdentityDirectoryService(authority *PrivacyAuthority, key ed25519.PrivateKey, ttl time.Duration) (*IdentityDirectoryService, error) {
	if authority == nil || authority.store == nil {
		return nil, ErrStoreUnavailable
	}
	if len(key) != ed25519.PrivateKeySize {
		return nil, fmt.Errorf("%w: signing key", ErrInvalidDirectory)
	}
	if ttl < MinIdentityDirectoryTTL || ttl > MaxIdentityDirectoryTTL {
		return nil, fmt.Errorf("%w: ttl", ErrInvalidDirectory)
	}
	return &IdentityDirectoryService{authority: authority, key: key, ttl: ttl}, nil
}

// KeyID is the public directory key fingerprint buyers pin.
func (s *IdentityDirectoryService) KeyID() string {
	return PublicKeyFingerprint(s.key.Public().(ed25519.PublicKey))
}

// Envelope returns signed directory bytes, reusing one envelope for at most
// identityDirectoryCacheTTL. Every newly published directory is appended to
// the persistent transparency log before being returned.
func (s *IdentityDirectoryService) Envelope(ctx context.Context, now time.Time) ([]byte, error) {
	raw, _, err := s.EnvelopeWithLogEntry(ctx, now)
	return raw, err
}

// EnvelopeWithLogEntry returns the signed directory bytes and the corresponding
// append-only transparency log entry (SPEC-049-R028 v0.9.0).
func (s *IdentityDirectoryService) EnvelopeWithLogEntry(ctx context.Context, now time.Time) ([]byte, DirectoryLogEntry, error) {
	if s == nil {
		return nil, DirectoryLogEntry{}, ErrStoreUnavailable
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cached != nil && !now.Before(s.cachedAt) && now.Sub(s.cachedAt) < identityDirectoryCacheTTL {
		return append([]byte(nil), s.cached...), s.cachedEntry, nil
	}
	directory, err := s.authority.BuildIdentityDirectory(ctx, now, s.ttl)
	if err != nil {
		return nil, DirectoryLogEntry{}, err
	}
	raw, err := SignIdentityDirectory(directory, s.key)
	if err != nil {
		return nil, DirectoryLogEntry{}, err
	}
	entry, err := s.authority.store.AppendDirectoryLog(ctx, raw, directory.IssuedAtUnix, now)
	if err != nil {
		return nil, DirectoryLogEntry{}, err
	}
	s.cached, s.cachedEntry, s.cachedAt = raw, entry, now
	return append([]byte(nil), raw...), entry, nil
}

// DirectoryLog returns the signed transparency log page with inclusion proof
// and optional RFC 6962 consistency proof from fromSize (SPEC-049-R028 v0.9.0).
// When the log is already non-empty, this call is strictly read-only so a 15s
// cache rollover between /directory and /directory/log never appends a new entry.
func (s *IdentityDirectoryService) DirectoryLog(ctx context.Context, now time.Time, fromIndex uint64, limit int, fromSize uint64, targetIndex ...uint64) (DirectoryLogResponse, error) {
	if s == nil || s.authority == nil || s.authority.store == nil {
		return DirectoryLogResponse{}, ErrStoreUnavailable
	}
	resp, err := s.authority.store.DirectoryLog(ctx, fromIndex, limit, fromSize, targetIndex...)
	if errors.Is(err, ErrDirectoryLogEmpty) {
		if _, _, err := s.EnvelopeWithLogEntry(ctx, now); err != nil {
			return DirectoryLogResponse{}, err
		}
		resp, err = s.authority.store.DirectoryLog(ctx, fromIndex, limit, fromSize, targetIndex...)
	}
	if err != nil {
		return DirectoryLogResponse{}, err
	}
	if err := SignDirectoryLogResponse(&resp, s.key); err != nil {
		return DirectoryLogResponse{}, err
	}
	return resp, nil
}

type directoryCandidate struct {
	entry      IdentityDirectoryEntry
	active     bool
	providerID string
}

// maxRotatedDirectoryEntriesPerProvider bounds the revoked entries that
// identity key rotations leave per provider (SPEC-049-R031 item 11). Older
// rotated identities drop out of the directory; a buyer pinned to a dropped
// identity fails before encryption as for a revoked one.
const maxRotatedDirectoryEntriesPerProvider = 4

// BuildIdentityDirectory lists every provider whose two keys resolve from
// configuration pins or an active enrollment, revoked while quarantined, and
// every enrollment revoked within EnrollmentRevocationRetention as revoked.
// A store error fails the whole directory; it is never partial.
func (a *PrivacyAuthority) BuildIdentityDirectory(ctx context.Context, now time.Time, ttl time.Duration) (IdentityDirectory, error) {
	if a == nil || a.store == nil {
		return IdentityDirectory{}, ErrStoreUnavailable
	}
	ctx = privacyCtx(ctx)
	enrollments, err := a.store.ListPrivacyEnrollments(ctx, now.Add(-EnrollmentRevocationRetention))
	if err != nil {
		return IdentityDirectory{}, err
	}
	quarantined, err := a.store.QuarantinedProviders(ctx, now)
	if err != nil {
		return IdentityDirectory{}, err
	}
	candidates := make(map[string]directoryCandidate)
	add := func(providerID string, entry IdentityDirectoryEntry, active bool) {
		existing, ok := candidates[entry.Fingerprint]
		switch {
		case !ok:
			candidates[entry.Fingerprint] = directoryCandidate{entry: entry, active: active, providerID: providerID}
		case active && !existing.active && existing.providerID != providerID:
			// Another provider's row never un-revokes a fingerprint.
		case !active && existing.active && existing.providerID != providerID:
			existing.entry.Revoked = true
			candidates[entry.Fingerprint] = existing
		case active && !existing.active:
			candidates[entry.Fingerprint] = directoryCandidate{entry: entry, active: true, providerID: providerID}
		case active && existing.active:
			// One identity resolving for two providers is ambiguous, so it is
			// published as revoked rather than trusted for either.
			existing.entry.Revoked = true
			candidates[entry.Fingerprint] = existing
		}
	}
	rotatedKept := make(map[string]int)
	skip := make(map[int]bool)
	for i := len(enrollments) - 1; i >= 0; i-- {
		// Newest first per provider: keep only the most recent rotated rows.
		enrollment := enrollments[i]
		if enrollment.RevokedAtUnix == 0 || enrollment.RevokedReason != enrollmentRotatedReason {
			continue
		}
		rotatedKept[enrollment.ProviderID]++
		if rotatedKept[enrollment.ProviderID] > maxRotatedDirectoryEntriesPerProvider {
			skip[i] = true
		}
	}
	for i, enrollment := range enrollments {
		if skip[i] {
			continue
		}
		if enrollment.RevokedAtUnix != 0 {
			add(enrollment.ProviderID, IdentityDirectoryEntry{
				IdentityPublicKey:      enrollment.IdentityPublicKey,
				Fingerprint:            enrollment.IdentityFingerprint,
				SEPublicKeyFingerprint: enrollment.SEFingerprint,
				Source:                 IdentityDirectorySourceEnrolled,
				EnrolledAtUnix:         enrollment.EnrolledAtUnix,
				Revoked:                true,
			}, false)
			continue
		}
		identityKey := enrollment.IdentityPublicKey
		identity, err := decodeBase64URLFixed(identityKey, ed25519.PublicKeySize)
		if err != nil {
			return IdentityDirectory{}, fmt.Errorf("%w: stored enrollment identity", ErrStoreUnavailable)
		}
		_, isQuarantined := quarantined[enrollment.ProviderID]
		add(enrollment.ProviderID, IdentityDirectoryEntry{
			IdentityPublicKey:      identityKey,
			Fingerprint:            PublicKeyFingerprint(identity),
			SEPublicKeyFingerprint: enrollment.SEFingerprint,
			Source:                 IdentityDirectorySourceEnrolled,
			EnrolledAtUnix:         enrollment.EnrolledAtUnix,
			Revoked:                isQuarantined,
		}, true)
	}
	if len(candidates) > MaxIdentityDirectoryEntries {
		return IdentityDirectory{}, fmt.Errorf("%w: more than %d entries", ErrInvalidDirectory, MaxIdentityDirectoryEntries)
	}
	entries := make([]IdentityDirectoryEntry, 0, len(candidates))
	for _, candidate := range candidates {
		entries = append(entries, candidate.entry)
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Fingerprint < entries[j].Fingerprint })
	directory := IdentityDirectory{
		Version:       IdentityDirectoryVersion,
		PrivacyClass:  PrivacyClassV1,
		IssuedAtUnix:  now.Unix(),
		ExpiresAtUnix: now.Add(ttl).Unix(),
		Entries:       entries,
	}
	if err := directory.Validate(); err != nil {
		return IdentityDirectory{}, err
	}
	return directory, nil
}

// LoadIdentityDirectorySigningKey reads the canonical base64url Ed25519 seed
// from a regular, non-symlink file with mode 0600 or 0400 owned by this user
// or root (SPEC-049-R028). Errors never include key bytes.
func LoadIdentityDirectorySigningKey(path string) (ed25519.PrivateKey, error) {
	if !filepath.IsAbs(path) {
		return nil, errors.New("relayblind: directory signing key path must be absolute")
	}
	info, err := os.Lstat(path)
	if err != nil {
		return nil, errors.New("relayblind: directory signing key is unreadable")
	}
	if !info.Mode().IsRegular() || info.Size() > maxIdentityDirectoryKeyFileBytes {
		return nil, errors.New("relayblind: directory signing key must be a small regular file")
	}
	if perm := info.Mode().Perm(); perm != 0o600 && perm != 0o400 {
		return nil, errors.New("relayblind: directory signing key mode must be 0600 or 0400")
	}
	if stat, ok := info.Sys().(*syscall.Stat_t); !ok || (stat.Uid != uint32(os.Geteuid()) && stat.Uid != 0) {
		return nil, errors.New("relayblind: directory signing key must be owned by this user or root")
	}
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, errors.New("relayblind: directory signing key is unreadable")
	}
	defer file.Close()
	opened, err := file.Stat()
	if err != nil || !os.SameFile(info, opened) {
		return nil, errors.New("relayblind: directory signing key changed while opening")
	}
	raw, err := io.ReadAll(io.LimitReader(file, maxIdentityDirectoryKeyFileBytes+1))
	if err != nil || len(raw) > maxIdentityDirectoryKeyFileBytes {
		return nil, errors.New("relayblind: directory signing key is unreadable")
	}
	seed, err := decodeBase64URLFixed(string(bytes.TrimSuffix(raw, []byte("\n"))), ed25519.SeedSize)
	if err != nil {
		return nil, errors.New("relayblind: directory signing key must be a canonical base64url 32-byte seed")
	}
	return ed25519.NewKeyFromSeed(seed), nil
}

// GenerateIdentityDirectorySigningKey creates a new seed file with mode 0600
// by exclusive create and returns only the public key.
func GenerateIdentityDirectorySigningKey(path string) (ed25519.PublicKey, error) {
	if !filepath.IsAbs(path) {
		return nil, errors.New("relayblind: directory signing key path must be absolute")
	}
	seed := make([]byte, ed25519.SeedSize)
	if _, err := io.ReadFull(rand.Reader, seed); err != nil {
		return nil, err
	}
	defer func() {
		for i := range seed {
			seed[i] = 0
		}
	}()
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return nil, fmt.Errorf("relayblind: create directory signing key: %w", err)
	}
	encoded := encodeBase64URL(seed) + "\n"
	if _, err := file.WriteString(encoded); err != nil {
		file.Close()
		_ = os.Remove(path)
		return nil, errors.New("relayblind: write directory signing key failed")
	}
	// Mode is fixed on the open descriptor, never by path after close.
	if err := file.Chmod(0o600); err != nil {
		file.Close()
		_ = os.Remove(path)
		return nil, errors.New("relayblind: chmod directory signing key failed")
	}
	if err := file.Sync(); err != nil {
		file.Close()
		_ = os.Remove(path)
		return nil, errors.New("relayblind: sync directory signing key failed")
	}
	if err := file.Close(); err != nil {
		_ = os.Remove(path)
		return nil, errors.New("relayblind: close directory signing key failed")
	}
	return ed25519.NewKeyFromSeed(seed).Public().(ed25519.PublicKey), nil
}
