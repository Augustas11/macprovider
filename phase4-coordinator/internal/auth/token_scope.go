package auth

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/sqliteutil"
)

// Provider token scopes (Related: #2560 Track 5a).
//
// TokenScopeProviderFull is the default scope for provider tokens: it can
// connect/serve over WebSocket, report status, and call provider-owned
// management endpoints (such as payout-address registration).
//
// TokenScopeProviderHost is a least-privilege scope intended for headless
// serving machines: it can connect, serve, heartbeat, and run read-only
// diagnostics, but is denied (403) on sensitive account/payout mutations.
const (
	TokenScopeProviderFull = "provider_full"
	TokenScopeProviderHost = "provider_host"
)

// ErrInvalidTokenScope is returned when a caller specifies an unknown token scope.
var ErrInvalidTokenScope = errors.New("invalid provider token scope")

// ErrNoActiveToken is returned when a scope update finds no active token for providerID.
var ErrNoActiveToken = errors.New("no active provider token")

// ScopeAllowsAccountMutation reports whether scope permits sensitive account,
// payout, referral, custom-price, or fleet-admin mutations. Uses a fail-closed
// allowlist so any future least-privilege scope is denied by default.
func ScopeAllowsAccountMutation(scope string) bool {
	return strings.EqualFold(strings.TrimSpace(scope), TokenScopeProviderFull)
}

// NormalizeTokenScope validates and canonicalizes a provider token scope.
// Empty string defaults to TokenScopeProviderFull for backwards compatibility.
func NormalizeTokenScope(scope string) (string, error) {
	switch strings.TrimSpace(scope) {
	case "", TokenScopeProviderFull:
		return TokenScopeProviderFull, nil
	case TokenScopeProviderHost:
		return TokenScopeProviderHost, nil
	default:
		return "", fmt.Errorf("%w: %q", ErrInvalidTokenScope, scope)
	}
}

// MintScopedProviderToken mints a provider bearer token with an explicit scope
// (TokenScopeProviderFull or TokenScopeProviderHost).
func (s *Store) MintScopedProviderToken(ctx context.Context, providerID, providerName, scope string) (TokenRecord, string, error) {
	if err := config.ValidateProviderID(providerID); err != nil {
		return TokenRecord{}, "", err
	}
	providerName = strings.TrimSpace(providerName)
	if providerName == "" {
		return TokenRecord{}, "", fmt.Errorf("provider name is required")
	}
	normalizedScope, err := NormalizeTokenScope(scope)
	if err != nil {
		return TokenRecord{}, "", err
	}
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return TokenRecord{}, "", fmt.Errorf("generate token: %w", err)
	}
	token := hex.EncodeToString(raw[:])
	hash := tokenHash(token)
	prefix := token[:tokenDisplayPrefixLength]
	createdAt := timeText(time.Now().UTC())
	var record TokenRecord
	err = sqliteutil.Transact(ctx, s.db, func(ctx context.Context, conn *sql.Conn) error {
		if IsCredentialBootstrapPrincipal(providerID) {
			var bootstrapIdentityExists int
			if err := conn.QueryRowContext(ctx, `
SELECT EXISTS(
    SELECT 1 FROM provider_bootstrap_identities WHERE provider_id = ?
)`, providerID).Scan(&bootstrapIdentityExists); err != nil {
				return err
			}
			if bootstrapIdentityExists == 1 {
				return ErrBootstrapIdentityExists
			}
		}
		res, err := conn.ExecContext(ctx, `
INSERT INTO provider_tokens (token_hash, token_prefix, provider_id, provider_name, created_at, token_scope)
VALUES (?, ?, ?, ?, ?, ?)`, hash, prefix, providerID, providerName, createdAt, normalizedScope)
		if err != nil {
			if isActiveProviderTokenConstraintFailure(err) {
				return ErrActiveTokenAlreadyExists
			}
			return err
		}
		id, err := res.LastInsertId()
		if err != nil {
			return err
		}
		record = TokenRecord{
			ID:           id,
			TokenPrefix:  prefix,
			ProviderID:   providerID,
			ProviderName: providerName,
			CreatedAt:    createdAt,
		}
		return nil
	})
	if err != nil {
		return TokenRecord{}, "", err
	}
	return record, token, nil
}

// SetActiveTokenScope updates the scope of the active (non-revoked) token for
// providerID. Intended for downgrading a headless serving machine to
// TokenScopeProviderHost (or restoring TokenScopeProviderFull) without key rotation.
func (s *Store) SetActiveTokenScope(ctx context.Context, providerID, scope string) error {
	providerID = strings.TrimSpace(providerID)
	if providerID == "" {
		return fmt.Errorf("provider id is required")
	}
	// Fail closed on empty scope so omitted fields can never silently upgrade
	// a provider_host token to provider_full.
	if strings.TrimSpace(scope) == "" {
		return fmt.Errorf("%w: empty scope", ErrInvalidTokenScope)
	}
	normalizedScope, err := NormalizeTokenScope(scope)
	if err != nil {
		return err
	}
	return sqliteutil.Transact(ctx, s.db, func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(ctx, `
UPDATE provider_tokens
   SET token_scope = ?
 WHERE provider_id = ? AND revoked_at IS NULL`, normalizedScope, providerID)
		if err != nil {
			return err
		}
		n, err := res.RowsAffected()
		if err != nil {
			return err
		}
		if n == 0 {
			return ErrNoActiveToken
		}
		return nil
	})
}

// ValidateTokenWithScope validates a provider bearer token with the same
// revocation and bootstrap-expiry rules as ValidateToken, and returns the
// token's canonical scope (TokenScopeProviderFull or TokenScopeProviderHost).
func (s *Store) ValidateTokenWithScope(ctx context.Context, token string) (string, string, bool, error) {
	if token == "" {
		return "", "", false, nil
	}
	hash := tokenHash(token)
	var providerID string
	var rawScope sql.NullString
	valid := false
	err := sqliteutil.Transact(ctx, s.db, func(ctx context.Context, conn *sql.Conn) error {
		var id int64
		var bootstrapIssued int
		var bootstrapExpiresAt, lastUsedAt sql.NullString
		err := conn.QueryRowContext(ctx, `
SELECT id, provider_id, bootstrap_issued, bootstrap_expires_at, last_used_at, token_scope
  FROM provider_tokens
 WHERE token_hash = ? AND revoked_at IS NULL AND provider_id <> ''`, hash).
			Scan(&id, &providerID, &bootstrapIssued, &bootstrapExpiresAt, &lastUsedAt, &rawScope)
		if err == sql.ErrNoRows {
			return nil
		}
		if err != nil {
			return err
		}
		if bootstrapIssued == 1 && !lastUsedAt.Valid {
			now := time.Now().UTC()
			expiresAt, parseErr := time.Parse(time.RFC3339, bootstrapExpiresAt.String)
			if !bootstrapExpiresAt.Valid || parseErr != nil || !expiresAt.After(now) {
				_, err := conn.ExecContext(ctx, `
UPDATE provider_tokens
   SET revoked_at = ?
 WHERE id = ? AND revoked_at IS NULL AND last_used_at IS NULL`, timeText(now), id)
				return err
			}
		}
		valid = true
		return nil
	})
	if err != nil {
		return "", "", false, err
	}
	if !valid || providerID == "" {
		return "", "", false, nil
	}
	scope, err := NormalizeTokenScope(rawScope.String)
	if err != nil {
		// Fail closed on unknown persisted scope values.
		return "", "", false, nil
	}
	return providerID, scope, true, nil
}
