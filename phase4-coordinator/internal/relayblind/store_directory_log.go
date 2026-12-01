package relayblind

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"time"
)

func (s *Store) ensureDirectoryLogSchema(ctx context.Context) error {
	_, err := s.db.ExecContext(ctx, `
CREATE TABLE IF NOT EXISTS privacy_directory_log (
  log_index INTEGER PRIMARY KEY,
  prev_entry_hash TEXT NOT NULL,
  directory_sha256 TEXT NOT NULL,
  issued_at_unix INTEGER NOT NULL,
  entry_hash TEXT NOT NULL UNIQUE,
  root_hash TEXT NOT NULL,
  created_at_unix INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_privacy_directory_log_sha ON privacy_directory_log(directory_sha256);
CREATE TABLE IF NOT EXISTS privacy_app_attest_attestations (
  provider_id TEXT PRIMARY KEY,
  key_id TEXT NOT NULL,
  attestation_object BLOB NOT NULL,
  client_data_hash BLOB NOT NULL,
  recorded_at_unix INTEGER NOT NULL
);`)
	if err != nil {
		return fmt.Errorf("%w: migrate privacy directory log: %v", ErrStoreUnavailable, err)
	}
	return nil
}

// AppendDirectoryLog appends a newly published signed directory envelope to
// the persistent append-only transparency log (privacy_directory_log). If the
// current head already commits the exact same directory_sha256, it returns the
// existing head idempotently.
func (s *Store) AppendDirectoryLog(ctx context.Context, envelopeBytes []byte, issuedAtUnix int64, now time.Time) (DirectoryLogEntry, error) {
	if s == nil || s.db == nil {
		return DirectoryLogEntry{}, ErrStoreUnavailable
	}
	if len(envelopeBytes) == 0 {
		return DirectoryLogEntry{}, ErrInvalidDirectoryLog
	}
	dirSHA := DigestBytesHex(envelopeBytes)
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return DirectoryLogEntry{}, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	defer tx.Rollback()

	rows, err := tx.QueryContext(ctx, `SELECT log_index, prev_entry_hash, directory_sha256, issued_at_unix, entry_hash, root_hash FROM privacy_directory_log ORDER BY log_index ASC`)
	if err != nil {
		return DirectoryLogEntry{}, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	var existing []DirectoryLogEntry
	var entryHashes []string
	for rows.Next() {
		var e DirectoryLogEntry
		if err := rows.Scan(&e.LogIndex, &e.PrevEntryHash, &e.DirectorySHA256, &e.IssuedAtUnix, &e.EntryHash, &e.RootHash); err != nil {
			rows.Close()
			return DirectoryLogEntry{}, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
		}
		existing = append(existing, e)
		entryHashes = append(entryHashes, e.EntryHash)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return DirectoryLogEntry{}, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	rows.Close()

	if len(existing) > 0 {
		last := existing[len(existing)-1]
		if last.DirectorySHA256 == dirSHA {
			return last, nil
		}
	}

	nextIndex := uint64(len(existing))
	prevHash := GenesisPrevEntryHash
	if len(existing) > 0 {
		prevHash = existing[len(existing)-1].EntryHash
	}
	entryHash, err := ComputeDirectoryLogEntryHash(nextIndex, prevHash, dirSHA, issuedAtUnix)
	if err != nil {
		return DirectoryLogEntry{}, err
	}
	entryHashes = append(entryHashes, entryHash)
	rootHash, err := ComputeDirectoryLogRoot(entryHashes)
	if err != nil {
		return DirectoryLogEntry{}, err
	}
	entry := DirectoryLogEntry{
		LogIndex:        nextIndex,
		PrevEntryHash:   prevHash,
		DirectorySHA256: dirSHA,
		IssuedAtUnix:    issuedAtUnix,
		EntryHash:       entryHash,
		RootHash:        rootHash,
	}
	if _, err := tx.ExecContext(ctx, `
INSERT INTO privacy_directory_log(log_index, prev_entry_hash, directory_sha256, issued_at_unix, entry_hash, root_hash, created_at_unix)
VALUES(?,?,?,?,?,?,?)`, int64(entry.LogIndex), entry.PrevEntryHash, entry.DirectorySHA256, entry.IssuedAtUnix, entry.EntryHash, entry.RootHash, now.Unix()); err != nil {
		return DirectoryLogEntry{}, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	if err := tx.Commit(); err != nil {
		return DirectoryLogEntry{}, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	return entry, nil
}

// DirectoryLog returns a page of transparency log entries plus the Merkle
// inclusion proof for the head entry and, when fromSize > 0, the RFC 6962
// consistency proof from fromSize to the current tree size.
func (s *Store) DirectoryLog(ctx context.Context, fromIndex uint64, limit int, fromSize uint64) (DirectoryLogResponse, error) {
	if s == nil || s.db == nil {
		return DirectoryLogResponse{}, ErrStoreUnavailable
	}
	if limit <= 0 || limit > MaxDirectoryLogPageEntries {
		limit = MaxDirectoryLogPageEntries
	}
	rows, err := s.db.QueryContext(ctx, `SELECT log_index, prev_entry_hash, directory_sha256, issued_at_unix, entry_hash, root_hash FROM privacy_directory_log ORDER BY log_index ASC`)
	if err != nil {
		return DirectoryLogResponse{}, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	defer rows.Close()
	var all []DirectoryLogEntry
	var hashes []string
	for rows.Next() {
		var e DirectoryLogEntry
		if err := rows.Scan(&e.LogIndex, &e.PrevEntryHash, &e.DirectorySHA256, &e.IssuedAtUnix, &e.EntryHash, &e.RootHash); err != nil {
			return DirectoryLogResponse{}, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
		}
		all = append(all, e)
		hashes = append(hashes, e.EntryHash)
	}
	if err := rows.Err(); err != nil {
		return DirectoryLogResponse{}, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	treeSize := uint64(len(all))
	if treeSize == 0 {
		return DirectoryLogResponse{}, ErrInvalidDirectoryLog
	}
	if fromIndex >= treeSize {
		fromIndex = treeSize - 1
	}
	end := fromIndex + uint64(limit)
	if end > treeSize {
		end = treeSize
	}
	page := append([]DirectoryLogEntry(nil), all[fromIndex:end]...)
	// Always ensure the latest entry is included so buyer verification can
	// check the head directory_sha256 directly.
	if page[len(page)-1].LogIndex != treeSize-1 {
		if len(page) == MaxDirectoryLogPageEntries {
			page = page[1:]
		}
		page = append(page, all[treeSize-1])
	}
	incProof, err := ComputeDirectoryLogInclusionProof(treeSize-1, hashes)
	if err != nil {
		return DirectoryLogResponse{}, err
	}
	if incProof == nil {
		incProof = []string{}
	}
	var consProof []string
	if fromSize > 0 {
		if fromSize > treeSize {
			return DirectoryLogResponse{}, ErrInvalidDirectoryLog
		}
		consProof, err = ComputeDirectoryLogConsistencyProof(fromSize, hashes)
		if err != nil {
			return DirectoryLogResponse{}, err
		}
	}
	return DirectoryLogResponse{
		Version:          DirectoryLogResponseVersion,
		TreeSize:         treeSize,
		RootHash:         all[treeSize-1].RootHash,
		Entries:          page,
		InclusionProof:   incProof,
		ConsistencyProof: consProof,
	}, nil
}

// RecordAppAttestAttestation stores a provider's verified Apple App Attest
// attestation object and client_data_hash so reservations can attach the
// buyer-verifiable trust bundle without breaking automatic enrollment.
func (s *Store) RecordAppAttestAttestation(ctx context.Context, providerID, keyID string, attestationObject, clientDataHash []byte, now time.Time) error {
	if s == nil || s.db == nil {
		return ErrStoreUnavailable
	}
	if providerID == "" || keyID == "" || len(attestationObject) == 0 || len(clientDataHash) != 32 {
		return ErrInvalidAppAttestBundle
	}
	_, err := s.db.ExecContext(ctx, `
INSERT INTO privacy_app_attest_attestations(provider_id, key_id, attestation_object, client_data_hash, recorded_at_unix)
VALUES(?,?,?,?,?)
ON CONFLICT(provider_id) DO NOTHING`, providerID, keyID, attestationObject, clientDataHash, now.Unix())
	if err != nil {
		return fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	return nil
}

// LookupAppAttestAttestation returns the stored Apple App Attest attestation
// object and client_data_hash for providerID.
func (s *Store) LookupAppAttestAttestation(ctx context.Context, providerID string) (attestationObject, clientDataHash []byte, ok bool, err error) {
	if s == nil || s.db == nil {
		return nil, nil, false, ErrStoreUnavailable
	}
	err = s.db.QueryRowContext(ctx, `SELECT attestation_object, client_data_hash FROM privacy_app_attest_attestations WHERE provider_id=?`, providerID).Scan(&attestationObject, &clientDataHash)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil, false, nil
	}
	if err != nil {
		return nil, nil, false, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	return attestationObject, clientDataHash, true, nil
}
