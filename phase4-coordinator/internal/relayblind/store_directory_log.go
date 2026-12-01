package relayblind

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/sqliteutil"
)

var ErrDirectoryLogEmpty = errors.New("relayblind: directory transparency log is empty")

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
  enrolled_at_unix INTEGER NOT NULL DEFAULT 0,
  recorded_at_unix INTEGER NOT NULL
);`)
	if err != nil {
		return fmt.Errorf("%w: migrate privacy directory log: %v", ErrStoreUnavailable, err)
	}
	// Backfill column on existing DBs created before enrolled_at_unix was added.
	_, _ = s.db.ExecContext(ctx, `ALTER TABLE privacy_app_attest_attestations ADD COLUMN enrolled_at_unix INTEGER NOT NULL DEFAULT 0`)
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
	var out DirectoryLogEntry
	err := sqliteutil.Transact(ctx, s.db, func(ctx context.Context, conn *sql.Conn) error {
		rows, err := conn.QueryContext(ctx, `SELECT log_index, prev_entry_hash, directory_sha256, issued_at_unix, entry_hash, root_hash FROM privacy_directory_log ORDER BY log_index ASC`)
		if err != nil {
			return fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
		}
		var existing []DirectoryLogEntry
		var entryHashes []string
		for rows.Next() {
			var e DirectoryLogEntry
			if err := rows.Scan(&e.LogIndex, &e.PrevEntryHash, &e.DirectorySHA256, &e.IssuedAtUnix, &e.EntryHash, &e.RootHash); err != nil {
				rows.Close()
				return fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
			}
			existing = append(existing, e)
			entryHashes = append(entryHashes, e.EntryHash)
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
		}
		rows.Close()

		if len(existing) > 0 {
			last := existing[len(existing)-1]
			if last.DirectorySHA256 == dirSHA {
				out = last
				return nil
			}
		}

		nextIndex := uint64(len(existing))
		prevHash := GenesisPrevEntryHash
		if len(existing) > 0 {
			prevHash = existing[len(existing)-1].EntryHash
		}
		entryHash, err := ComputeDirectoryLogEntryHash(nextIndex, prevHash, dirSHA, issuedAtUnix)
		if err != nil {
			return err
		}
		entryHashes = append(entryHashes, entryHash)
		rootHash, err := ComputeDirectoryLogRoot(entryHashes)
		if err != nil {
			return err
		}
		entry := DirectoryLogEntry{
			LogIndex:        nextIndex,
			PrevEntryHash:   prevHash,
			DirectorySHA256: dirSHA,
			IssuedAtUnix:    issuedAtUnix,
			EntryHash:       entryHash,
			RootHash:        rootHash,
		}
		if _, err := conn.ExecContext(ctx, `
INSERT INTO privacy_directory_log(log_index, prev_entry_hash, directory_sha256, issued_at_unix, entry_hash, root_hash, created_at_unix)
VALUES(?,?,?,?,?,?,?)`, int64(entry.LogIndex), entry.PrevEntryHash, entry.DirectorySHA256, entry.IssuedAtUnix, entry.EntryHash, entry.RootHash, now.Unix()); err != nil {
			return fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
		}
		out = entry
		return nil
	})
	if err != nil {
		return DirectoryLogEntry{}, err
	}
	return out, nil
}

// DirectoryLog returns a contiguous tail page [max(0, treeSize-limit):treeSize]
// of transparency log entries plus the Merkle inclusion proof for proofIndex
// (targetIndex when non-nil, otherwise treeSize-1) and, when fromSize > 0, the
// RFC 6962 consistency proof from fromSize to the current tree size.
func (s *Store) DirectoryLog(ctx context.Context, fromIndex uint64, limit int, fromSize uint64, targetIndex ...uint64) (DirectoryLogResponse, error) {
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
		return DirectoryLogResponse{}, ErrDirectoryLogEmpty
	}
	start := uint64(0)
	if treeSize > uint64(limit) {
		start = treeSize - uint64(limit)
	}
	if fromIndex > start && fromIndex < treeSize {
		start = fromIndex
	}
	page := append([]DirectoryLogEntry(nil), all[start:treeSize]...)
	proofIndex := treeSize - 1
	if len(targetIndex) > 0 {
		if targetIndex[0] >= treeSize {
			return DirectoryLogResponse{}, ErrInvalidDirectoryLog
		}
		proofIndex = targetIndex[0]
	}
	incProof, err := ComputeDirectoryLogInclusionProof(proofIndex, hashes)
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
// attestation object, client_data_hash, and enrolled_at_unix so reservations
// can attach the buyer-verifiable trust bundle and buyers can verify the
// 72-hour Apple leaf cert at enrollment time.
func (s *Store) RecordAppAttestAttestation(ctx context.Context, providerID, keyID string, attestationObject, clientDataHash []byte, enrolledAt time.Time) error {
	if s == nil || s.db == nil {
		return ErrStoreUnavailable
	}
	if providerID == "" || keyID == "" || len(attestationObject) == 0 || len(clientDataHash) != 32 || enrolledAt.IsZero() {
		return ErrInvalidAppAttestBundle
	}
	unix := enrolledAt.UTC().Unix()
	_, err := s.db.ExecContext(ctx, `
INSERT INTO privacy_app_attest_attestations(provider_id, key_id, attestation_object, client_data_hash, enrolled_at_unix, recorded_at_unix)
VALUES(?,?,?,?,?,?)
ON CONFLICT(provider_id) DO UPDATE SET
    key_id = excluded.key_id,
    attestation_object = excluded.attestation_object,
    client_data_hash = excluded.client_data_hash,
    enrolled_at_unix = excluded.enrolled_at_unix,
    recorded_at_unix = excluded.recorded_at_unix`, providerID, keyID, attestationObject, clientDataHash, unix, unix)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	return nil
}

// LookupAppAttestAttestation returns the stored Apple App Attest attestation
// object, client_data_hash, and enrolled_at_unix for providerID.
func (s *Store) LookupAppAttestAttestation(ctx context.Context, providerID string) (attestationObject, clientDataHash []byte, enrolledAtUnix int64, ok bool, err error) {
	if s == nil || s.db == nil {
		return nil, nil, 0, false, ErrStoreUnavailable
	}
	var recordedAt int64
	err = s.db.QueryRowContext(ctx, `SELECT attestation_object, client_data_hash, enrolled_at_unix, recorded_at_unix FROM privacy_app_attest_attestations WHERE provider_id=?`, providerID).Scan(&attestationObject, &clientDataHash, &enrolledAtUnix, &recordedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil, 0, false, nil
	}
	if err != nil {
		return nil, nil, 0, false, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	if enrolledAtUnix <= 0 {
		enrolledAtUnix = recordedAt
	}
	return attestationObject, clientDataHash, enrolledAtUnix, true, nil
}
