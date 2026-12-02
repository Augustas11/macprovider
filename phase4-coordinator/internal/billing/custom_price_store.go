package billing

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"time"
)

// CustomPriceRecord is the persisted asymmetric custom-price schedule for a
// (provider_id, model_id) pair (Related: #2560 Track 4b).
type CustomPriceRecord struct {
	ProviderID         string            `json:"provider_id"`
	ModelID            string            `json:"model_id"`
	Active             CustomPriceQuote  `json:"active"`
	Pending            *CustomPriceQuote `json:"pending,omitempty"`
	EffectiveAt        *time.Time        `json:"effective_at,omitempty"`
	AppliedImmediately bool              `json:"applied_immediately"`
	NoticeRequired     bool              `json:"notice_required"`
	UpdatedAt          time.Time         `json:"updated_at"`
}

// MaxCustomPricesPerProvider bounds the number of custom-price rows one
// provider may store (prevents unbounded table growth).
const MaxCustomPricesPerProvider = 64

// ErrCustomPriceRowLimitExceeded is returned when a provider exceeds MaxCustomPricesPerProvider.
var ErrCustomPriceRowLimitExceeded = errors.New("custom price model limit exceeded for provider")

// CustomPriceStore persists host-set custom prices and enforces the 24-hour
// asymmetric price-increase notice window via EvaluateCustomPriceChange.
type CustomPriceStore struct {
	db *sql.DB
}

// NewCustomPriceStore initializes the idempotent custom_provider_prices table.
func NewCustomPriceStore(db *sql.DB) (*CustomPriceStore, error) {
	if db == nil {
		return nil, errors.New("custom price store requires non-nil db")
	}
	const ddl = `
CREATE TABLE IF NOT EXISTS custom_provider_prices (
    provider_id TEXT NOT NULL,
    model_id TEXT NOT NULL,
    active_prompt_micros INTEGER NOT NULL,
    active_cached_micros INTEGER NOT NULL,
    active_completion_micros INTEGER NOT NULL,
    pending_prompt_micros INTEGER NULL,
    pending_cached_micros INTEGER NULL,
    pending_completion_micros INTEGER NULL,
    effective_at_unix INTEGER NULL,
    updated_at_unix INTEGER NOT NULL,
    PRIMARY KEY (provider_id, model_id)
);`
	if _, err := db.Exec(ddl); err != nil {
		return nil, err
	}
	return &CustomPriceStore{db: db}, nil
}

// UpsertCustomPrice sets or updates the custom price for (providerID, modelID).
// First-time prices take effect immediately; subsequent updates apply price
// cuts immediately and delay price increases by CustomPriceNoticeDelay (24h).
func (s *CustomPriceStore) UpsertCustomPrice(ctx context.Context, providerID, modelID string, next CustomPriceQuote, now time.Time) (CustomPriceRecord, error) {
	providerID = strings.TrimSpace(providerID)
	modelID = strings.TrimSpace(modelID)
	if providerID == "" || modelID == "" {
		return CustomPriceRecord{}, errors.New("provider_id and model_id are required")
	}
	if now.IsZero() {
		return CustomPriceRecord{}, ErrInvalidPriceTimestamp
	}
	if err := next.Validate(); err != nil {
		return CustomPriceRecord{}, err
	}
	now = now.UTC()

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return CustomPriceRecord{}, err
	}
	defer func() { _ = tx.Rollback() }()

	existing, found, err := loadCustomPriceRowTx(ctx, tx, providerID, modelID, now)
	if err != nil {
		return CustomPriceRecord{}, err
	}

	var sched CustomPriceSchedule
	if !found {
		var count int
		if err := tx.QueryRowContext(ctx, `SELECT COUNT(1) FROM custom_provider_prices WHERE provider_id = ?`, providerID).Scan(&count); err != nil {
			return CustomPriceRecord{}, err
		}
		if count >= MaxCustomPricesPerProvider {
			return CustomPriceRecord{}, ErrCustomPriceRowLimitExceeded
		}
		sched = CustomPriceSchedule{
			Active:             next,
			EffectiveAt:        now,
			AppliedImmediately: true,
			NoticeRequired:     false,
		}
	} else {
		sched, err = EvaluateCustomPriceChange(existing.Active, next, now)
		if err != nil {
			return CustomPriceRecord{}, err
		}
	}

	var pendingPrompt, pendingCached, pendingCompletion, effectiveUnix any
	if sched.Pending != nil {
		pendingPrompt = sched.Pending.PromptPerMillionMicros
		pendingCached = sched.Pending.CachedPerMillionMicros
		pendingCompletion = sched.Pending.CompletionPerMillionMicros
		// Round up sub-second timestamps so a 24h price increase never
		// promotes even 1ms early due to integer-second truncation.
		eff := sched.EffectiveAt.UTC()
		effSec := eff.Unix()
		if eff.Nanosecond() > 0 {
			effSec++
		}
		effectiveUnix = effSec
	}

	_, err = tx.ExecContext(ctx, `
INSERT INTO custom_provider_prices (
    provider_id, model_id,
    active_prompt_micros, active_cached_micros, active_completion_micros,
    pending_prompt_micros, pending_cached_micros, pending_completion_micros,
    effective_at_unix, updated_at_unix
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(provider_id, model_id) DO UPDATE SET
    active_prompt_micros = excluded.active_prompt_micros,
    active_cached_micros = excluded.active_cached_micros,
    active_completion_micros = excluded.active_completion_micros,
    pending_prompt_micros = excluded.pending_prompt_micros,
    pending_cached_micros = excluded.pending_cached_micros,
    pending_completion_micros = excluded.pending_completion_micros,
    effective_at_unix = excluded.effective_at_unix,
    updated_at_unix = excluded.updated_at_unix`,
		providerID, modelID,
		sched.Active.PromptPerMillionMicros, sched.Active.CachedPerMillionMicros, sched.Active.CompletionPerMillionMicros,
		pendingPrompt, pendingCached, pendingCompletion,
		effectiveUnix, now.Unix(),
	)
	if err != nil {
		return CustomPriceRecord{}, err
	}
	if err := tx.Commit(); err != nil {
		return CustomPriceRecord{}, err
	}

	var effPtr *time.Time
	if sched.Pending != nil {
		t := sched.EffectiveAt.UTC()
		effPtr = &t
	}
	return CustomPriceRecord{
		ProviderID:         providerID,
		ModelID:            modelID,
		Active:             sched.Active,
		Pending:            sched.Pending,
		EffectiveAt:        effPtr,
		AppliedImmediately: sched.AppliedImmediately,
		NoticeRequired:     sched.NoticeRequired,
		UpdatedAt:          now,
	}, nil
}

// ListCustomPrices returns all custom price records resolved as of now.
// If providerID is non-empty, results are filtered to that provider.
func (s *CustomPriceStore) ListCustomPrices(ctx context.Context, providerID string, now time.Time) ([]CustomPriceRecord, error) {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	providerID = strings.TrimSpace(providerID)
	var (
		rows *sql.Rows
		err  error
	)
	if providerID != "" {
		rows, err = s.db.QueryContext(ctx, `
SELECT provider_id, model_id,
       active_prompt_micros, active_cached_micros, active_completion_micros,
       pending_prompt_micros, pending_cached_micros, pending_completion_micros,
       effective_at_unix, updated_at_unix
  FROM custom_provider_prices
 WHERE provider_id = ?
 ORDER BY model_id`, providerID)
	} else {
		rows, err = s.db.QueryContext(ctx, `
SELECT provider_id, model_id,
       active_prompt_micros, active_cached_micros, active_completion_micros,
       pending_prompt_micros, pending_cached_micros, pending_completion_micros,
       effective_at_unix, updated_at_unix
  FROM custom_provider_prices
 ORDER BY provider_id, model_id
 LIMIT 200`)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]CustomPriceRecord, 0)
	for rows.Next() {
		rec, err := scanCustomPriceRecord(rows, now)
		if err != nil {
			return nil, err
		}
		out = append(out, rec)
	}
	return out, rows.Err()
}

type customPriceRowScanner interface {
	Scan(dest ...any) error
}

func scanCustomPriceRecord(scanner customPriceRowScanner, now time.Time) (CustomPriceRecord, error) {
	var (
		rec               CustomPriceRecord
		pendingPrompt     sql.NullInt64
		pendingCached     sql.NullInt64
		pendingCompletion sql.NullInt64
		effectiveUnix     sql.NullInt64
		updatedUnix       int64
	)
	if err := scanner.Scan(
		&rec.ProviderID, &rec.ModelID,
		&rec.Active.PromptPerMillionMicros, &rec.Active.CachedPerMillionMicros, &rec.Active.CompletionPerMillionMicros,
		&pendingPrompt, &pendingCached, &pendingCompletion,
		&effectiveUnix, &updatedUnix,
	); err != nil {
		return CustomPriceRecord{}, err
	}
	rec.UpdatedAt = time.Unix(updatedUnix, 0).UTC()
	if pendingPrompt.Valid && pendingCached.Valid && pendingCompletion.Valid && effectiveUnix.Valid {
		pending := CustomPriceQuote{
			PromptPerMillionMicros:     pendingPrompt.Int64,
			CachedPerMillionMicros:     pendingCached.Int64,
			CompletionPerMillionMicros: pendingCompletion.Int64,
		}
		eff := time.Unix(effectiveUnix.Int64, 0).UTC()
		sched := CustomPriceSchedule{
			Active:      rec.Active,
			Pending:     &pending,
			EffectiveAt: eff,
		}
		resolved := sched.ResolveActivePrice(now)
		if resolved == pending && !now.UTC().Before(eff) {
			rec.Active = pending
			rec.Pending = nil
			rec.EffectiveAt = nil
			rec.NoticeRequired = false
			rec.AppliedImmediately = true
		} else {
			rec.Pending = &pending
			rec.EffectiveAt = &eff
			rec.NoticeRequired = true
			rec.AppliedImmediately = false
		}
	} else {
		rec.AppliedImmediately = true
	}
	return rec, nil
}

func loadCustomPriceRowTx(ctx context.Context, tx *sql.Tx, providerID, modelID string, now time.Time) (CustomPriceRecord, bool, error) {
	row := tx.QueryRowContext(ctx, `
SELECT provider_id, model_id,
       active_prompt_micros, active_cached_micros, active_completion_micros,
       pending_prompt_micros, pending_cached_micros, pending_completion_micros,
       effective_at_unix, updated_at_unix
  FROM custom_provider_prices
 WHERE provider_id = ? AND model_id = ?`, providerID, modelID)
	rec, err := scanCustomPriceRecord(row, now)
	if errors.Is(err, sql.ErrNoRows) {
		return CustomPriceRecord{}, false, nil
	}
	if err != nil {
		return CustomPriceRecord{}, false, err
	}
	return rec, true, nil
}
