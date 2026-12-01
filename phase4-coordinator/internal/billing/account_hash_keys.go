package billing

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/sqliteutil"
)

const (
	// ContentHashDomainPrompt domain-separates per-account HMAC digests of
	// ordinary-path canonical prompt hashes (SPEC-015 v0.4.20, SPEC-022 v0.4.17,
	// SPEC-049-R011).
	ContentHashDomainPrompt = "macprovider/content-hash/prompt/v1"

	// ContentHashDomainOutput domain-separates per-account HMAC digests of
	// ordinary-path canonical settlement output hashes (SPEC-015 v0.4.20,
	// SPEC-022 v0.4.17, SPEC-049-R011).
	ContentHashDomainOutput = "macprovider/content-hash/output/v1"

	accountContentHashKeyLen = 32
)

// KeyedContentHashHex computes a domain-separated 64-char lowercase hex
// HMAC-SHA256 digest of value under the account-scoped secret key.
func KeyedContentHashHex(key []byte, domain, value string) string {
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(domain))
	mac.Write([]byte{0})
	mac.Write([]byte(value))
	return hex.EncodeToString(mac.Sum(nil))
}

func getOrCreateAccountContentHashKeyConn(ctx context.Context, conn *sql.Conn, accountScope string, now time.Time) ([]byte, error) {
	if conn == nil {
		return nil, fmt.Errorf("account content hash key connection is required")
	}
	if accountScope == "" {
		return nil, fmt.Errorf("account_scope is required for content hash key")
	}
	key, err := loadAccountContentHashKeyConn(ctx, conn, accountScope)
	if err != nil {
		return nil, err
	}
	if len(key) == accountContentHashKeyLen {
		return key, nil
	}
	newKey := make([]byte, accountContentHashKeyLen)
	if _, err := rand.Read(newKey); err != nil {
		return nil, fmt.Errorf("generate account content hash key: %w", err)
	}
	if _, err := conn.ExecContext(ctx, `
INSERT OR IGNORE INTO account_content_hash_keys (account_scope, key_bytes, created_at_utc)
VALUES (?, ?, ?)`,
		accountScope, newKey, now.UTC().Format(time.RFC3339Nano),
	); err != nil {
		return nil, fmt.Errorf("insert account content hash key: %w", err)
	}
	key, err = loadAccountContentHashKeyConn(ctx, conn, accountScope)
	if err != nil {
		return nil, err
	}
	if len(key) != accountContentHashKeyLen {
		return nil, fmt.Errorf("account content hash key missing or invalid length for %q", accountScope)
	}
	return key, nil
}

func loadAccountContentHashKeyConn(ctx context.Context, conn *sql.Conn, accountScope string) ([]byte, error) {
	if conn == nil || accountScope == "" {
		return nil, nil
	}
	var key []byte
	err := conn.QueryRowContext(ctx, `
SELECT key_bytes
  FROM account_content_hash_keys
 WHERE account_scope = ?`, accountScope).Scan(&key)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("load account content hash key: %w", err)
	}
	if len(key) != accountContentHashKeyLen {
		return nil, fmt.Errorf("invalid account content hash key length %d", len(key))
	}
	return key, nil
}

// GetOrCreateAccountContentHashKey returns the 32-byte account-scoped secret
// key used to HMAC ordinary-path content hashes before durable storage.
func (s *Store) GetOrCreateAccountContentHashKey(ctx context.Context, accountScope string) ([]byte, error) {
	if s == nil || s.db == nil {
		return nil, fmt.Errorf("billing store is nil")
	}
	if accountScope == "" {
		return nil, fmt.Errorf("account_scope is required")
	}
	var key []byte
	err := sqliteutil.TransactObserved(ctx, s.db, "account_content_hash_key", s.sqliteMetric, func(ctx context.Context, conn *sql.Conn) error {
		var err error
		key, err = getOrCreateAccountContentHashKeyConn(ctx, conn, accountScope, s.nowUTC())
		return err
	})
	if err != nil {
		return nil, err
	}
	return key, nil
}

// KeyPromptHash derives the per-account keyed HMAC-SHA256 digest for an
// ordinary-path canonical prompt hash so durable route snapshots and receipts
// never persist an unsalted SHA-256 of plaintext prompts.
func (s *Store) KeyPromptHash(ctx context.Context, accountScope, rawPromptHash string) (string, error) {
	key, err := s.GetOrCreateAccountContentHashKey(ctx, accountScope)
	if err != nil {
		return "", err
	}
	return KeyedContentHashHex(key, ContentHashDomainPrompt, rawPromptHash), nil
}

// KeyOutputHash derives the per-account keyed HMAC-SHA256 digest for an
// ordinary-path canonical settlement output hash.
func (s *Store) KeyOutputHash(ctx context.Context, accountScope, rawOutputHash string) (string, error) {
	key, err := s.GetOrCreateAccountContentHashKey(ctx, accountScope)
	if err != nil {
		return "", err
	}
	return KeyedContentHashHex(key, ContentHashDomainOutput, rawOutputHash), nil
}
