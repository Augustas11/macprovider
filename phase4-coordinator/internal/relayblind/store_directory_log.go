package relayblind

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/sqliteutil"
	rb "github.com/augstar/macprovider-relayblind"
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
CREATE TABLE IF NOT EXISTS privacy_directory_log_nodes (
  level INTEGER NOT NULL,
  node_index INTEGER NOT NULL,
  node_hash BLOB NOT NULL,
  PRIMARY KEY (level, node_index)
) WITHOUT ROWID;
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
	// Entries written before privacy_directory_log_nodes existed. Best effort: a
	// damaged log must not stop the coordinator. Appends retry the catch-up, and
	// log reads that need a missing node fail closed.
	_ = sqliteutil.Transact(ctx, s.db, func(ctx context.Context, conn *sql.Conn) error {
		head, ok, err := directoryLogHead(ctx, conn)
		if err != nil || !ok {
			return err
		}
		return extendDirectoryLogNodes(ctx, conn, directoryLogNodes(ctx, conn, nil), head.LogIndex+1)
	})
	return nil
}

const directoryLogColumns = `log_index, prev_entry_hash, directory_sha256, issued_at_unix, entry_hash, root_hash`

func scanDirectoryLogEntry(scan func(...any) error) (DirectoryLogEntry, error) {
	var e DirectoryLogEntry
	err := scan(&e.LogIndex, &e.PrevEntryHash, &e.DirectorySHA256, &e.IssuedAtUnix, &e.EntryHash, &e.RootHash)
	return e, err
}

// directoryLogHead reads the latest entry; ok is false for an empty log.
func directoryLogHead(ctx context.Context, conn *sql.Conn) (entry DirectoryLogEntry, ok bool, err error) {
	entry, err = scanDirectoryLogEntry(conn.QueryRowContext(ctx, `SELECT `+directoryLogColumns+` FROM privacy_directory_log ORDER BY log_index DESC LIMIT 1`).Scan)
	if errors.Is(err, sql.ErrNoRows) {
		return DirectoryLogEntry{}, false, nil
	}
	if err != nil {
		return DirectoryLogEntry{}, false, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	return entry, true, nil
}

// directoryLogNodes reads Merkle nodes: level 0 from the log entries, higher
// levels from privacy_directory_log_nodes. Stored nodes never change. pending
// is the entry the caller is about to insert, or nil.
func directoryLogNodes(ctx context.Context, conn *sql.Conn, pending *DirectoryLogEntry) rb.DirectoryLogNodeReader {
	return func(level uint, index uint64) ([32]byte, error) {
		if level == 0 {
			if pending != nil && index == pending.LogIndex {
				return rb.DirectoryLogLeafNode(pending.EntryHash)
			}
			var entryHash string
			if err := conn.QueryRowContext(ctx, `SELECT entry_hash FROM privacy_directory_log WHERE log_index=?`, int64(index)).Scan(&entryHash); err != nil {
				return [32]byte{}, fmt.Errorf("%w: directory log entry %d: %v", ErrStoreUnavailable, index, err)
			}
			return rb.DirectoryLogLeafNode(entryHash)
		}
		var raw []byte
		if err := conn.QueryRowContext(ctx, `SELECT node_hash FROM privacy_directory_log_nodes WHERE level=? AND node_index=?`, int64(level), int64(index)).Scan(&raw); err != nil {
			return [32]byte{}, fmt.Errorf("%w: directory log node %d/%d: %v", ErrStoreUnavailable, level, index, err)
		}
		if len(raw) != 32 {
			return [32]byte{}, fmt.Errorf("%w: directory log node %d/%d length", ErrStoreUnavailable, level, index)
		}
		return [32]byte(raw), nil
	}
}

// extendDirectoryLogNodes stores every complete subtree of the first size
// entries that is not stored yet. One append adds one node on average; entries
// from a coordinator without this table are caught up here.
func extendDirectoryLogNodes(ctx context.Context, conn *sql.Conn, read rb.DirectoryLogNodeReader, size uint64) error {
	var pairs int64
	if err := conn.QueryRowContext(ctx, `SELECT COALESCE(MAX(node_index)+1, 0) FROM privacy_directory_log_nodes WHERE level=1`).Scan(&pairs); err != nil {
		return fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	// Only an odd index completes a subtree.
	for index := uint64(pairs)*2 + 1; index < size; index += 2 {
		node, err := read(0, index)
		if err != nil {
			return err
		}
		for level := uint(0); (index>>level)&1 == 1; level++ {
			left, err := read(level, (index>>level)-1)
			if err != nil {
				return err
			}
			node = rb.DirectoryLogParentNode(left, node)
			if _, err := conn.ExecContext(ctx, `INSERT INTO privacy_directory_log_nodes(level, node_index, node_hash) VALUES(?,?,?)`, int64(level)+1, int64(index>>(level+1)), node[:]); err != nil {
				return fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
			}
		}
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
	var out DirectoryLogEntry
	err := sqliteutil.Transact(ctx, s.db, func(ctx context.Context, conn *sql.Conn) error {
		last, ok, err := directoryLogHead(ctx, conn)
		if err != nil {
			return err
		}
		if ok && last.DirectorySHA256 == dirSHA {
			out = last
			return nil
		}
		nextIndex, prevHash := uint64(0), GenesisPrevEntryHash
		if ok {
			nextIndex, prevHash = last.LogIndex+1, last.EntryHash
		}
		entryHash, err := ComputeDirectoryLogEntryHash(nextIndex, prevHash, dirSHA, issuedAtUnix)
		if err != nil {
			return err
		}
		entry := DirectoryLogEntry{
			LogIndex:        nextIndex,
			PrevEntryHash:   prevHash,
			DirectorySHA256: dirSHA,
			IssuedAtUnix:    issuedAtUnix,
			EntryHash:       entryHash,
		}
		nodes := directoryLogNodes(ctx, conn, &entry)
		if err := extendDirectoryLogNodes(ctx, conn, nodes, nextIndex+1); err != nil {
			return err
		}
		if entry.RootHash, err = nodes.Root(nextIndex + 1); err != nil {
			return err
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
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return DirectoryLogResponse{}, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	defer conn.Close()
	// The log only grows, so every read below treeSize is one snapshot.
	head, ok, err := directoryLogHead(ctx, conn)
	if err != nil {
		return DirectoryLogResponse{}, err
	}
	if !ok {
		return DirectoryLogResponse{}, ErrDirectoryLogEmpty
	}
	treeSize := head.LogIndex + 1
	start := uint64(0)
	if treeSize > uint64(limit) {
		start = treeSize - uint64(limit)
	}
	if fromIndex > start && fromIndex < treeSize {
		start = fromIndex
	}
	page, err := directoryLogPage(ctx, conn, start, treeSize)
	if err != nil {
		return DirectoryLogResponse{}, err
	}
	proofIndex := treeSize - 1
	if len(targetIndex) > 0 {
		if targetIndex[0] >= treeSize {
			return DirectoryLogResponse{}, ErrInvalidDirectoryLog
		}
		proofIndex = targetIndex[0]
	}
	nodes := directoryLogNodes(ctx, conn, nil)
	incProof, err := nodes.InclusionProof(proofIndex, treeSize)
	if err != nil {
		return DirectoryLogResponse{}, err
	}
	var consProof []string
	if fromSize > 0 {
		if fromSize > treeSize {
			return DirectoryLogResponse{}, ErrInvalidDirectoryLog
		}
		consProof, err = nodes.ConsistencyProof(fromSize, treeSize)
		if err != nil {
			return DirectoryLogResponse{}, err
		}
	}
	return DirectoryLogResponse{
		Version:          DirectoryLogResponseVersion,
		TreeSize:         treeSize,
		RootHash:         head.RootHash,
		Entries:          page,
		InclusionProof:   incProof,
		ConsistencyProof: consProof,
	}, nil
}

// directoryLogPage reads entries [start, end) in order.
func directoryLogPage(ctx context.Context, conn *sql.Conn, start, end uint64) ([]DirectoryLogEntry, error) {
	rows, err := conn.QueryContext(ctx, `SELECT `+directoryLogColumns+` FROM privacy_directory_log WHERE log_index>=? AND log_index<? ORDER BY log_index ASC`, int64(start), int64(end))
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	defer rows.Close()
	var page []DirectoryLogEntry
	for rows.Next() {
		e, err := scanDirectoryLogEntry(rows.Scan)
		if err != nil {
			return nil, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
		}
		page = append(page, e)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrStoreUnavailable, err)
	}
	return page, nil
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
// object, client_data_hash, and enrolled_at_unix for providerID's App Attest
// key keyID (canonical base64url). ok is false when none is stored for that key.
func (s *Store) LookupAppAttestAttestation(ctx context.Context, providerID, keyID string) (attestationObject, clientDataHash []byte, enrolledAtUnix int64, ok bool, err error) {
	if s == nil || s.db == nil {
		return nil, nil, 0, false, ErrStoreUnavailable
	}
	var recordedAt int64
	err = s.db.QueryRowContext(ctx, `SELECT attestation_object, client_data_hash, enrolled_at_unix, recorded_at_unix FROM privacy_app_attest_attestations WHERE provider_id=? AND key_id=?`, providerID, keyID).Scan(&attestationObject, &clientDataHash, &enrolledAtUnix, &recordedAt)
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
