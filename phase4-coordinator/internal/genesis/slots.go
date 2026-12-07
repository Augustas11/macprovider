package genesis

import (
	"context"
	"database/sql"
	"fmt"
	"strings"
	"time"
)

const genesisSlotsSchema = `
CREATE TABLE IF NOT EXISTS genesis_season1_slots (
    slot           INTEGER PRIMARY KEY CHECK(slot BETWEEN 1 AND 100),
    provider_id    TEXT    NOT NULL UNIQUE,
    hardware_class TEXT    NOT NULL CHECK(hardware_class IN ('apple_silicon', 'nvidia')),
    gpu_tier       TEXT    NOT NULL,
    ram_gb         INTEGER NOT NULL CHECK(ram_gb >= 16),
    claimed_at_utc TEXT    NOT NULL,
    revoked_at_utc TEXT    NULL,
    revoked_reason TEXT    NULL
);
DROP TRIGGER IF EXISTS trg_genesis_season1_slots_no_update;
CREATE TRIGGER trg_genesis_season1_slots_no_update
BEFORE UPDATE ON genesis_season1_slots
WHEN NOT (
    OLD.revoked_at_utc IS NULL
    AND NEW.revoked_at_utc IS NOT NULL
    AND NEW.slot = OLD.slot
    AND NEW.provider_id = OLD.provider_id
    AND NEW.hardware_class = OLD.hardware_class
    AND NEW.gpu_tier = OLD.gpu_tier
    AND NEW.ram_gb = OLD.ram_gb
    AND NEW.claimed_at_utc = OLD.claimed_at_utc
)
BEGIN
    SELECT RAISE(ABORT, 'genesis_season1_slots only permits one-way revocation');
END;
CREATE TRIGGER IF NOT EXISTS trg_genesis_season1_slots_no_delete
BEFORE DELETE ON genesis_season1_slots
BEGIN
    SELECT RAISE(ABORT, 'genesis_season1_slots is append-only');
END;
`

// PersistedSlot is one Season 1 2x Genesis slot record (immutable once claimed,
// supporting one-way revocation if hardware trust or token custody is revoked).
type PersistedSlot struct {
	Slot          int
	ProviderID    string
	HardwareClass string
	GPUTier       string
	RAMGB         int
	ClaimedAtUTC  string
	RevokedAtUTC  string
	RevokedReason string
}

// InitSlotsTable creates/migrates the genesis_season1_slots table on the coordinator writer DB.
func InitSlotsTable(ctx context.Context, writeDB *sql.DB) error {
	if writeDB == nil {
		return nil
	}
	if _, err := writeDB.ExecContext(ctx, genesisSlotsSchema); err != nil {
		return fmt.Errorf("genesis init slots table: %w", err)
	}
	// Additive columns for pre-existing tables created without revocation columns.
	for _, alter := range []string{
		`ALTER TABLE genesis_season1_slots ADD COLUMN revoked_at_utc TEXT NULL`,
		`ALTER TABLE genesis_season1_slots ADD COLUMN revoked_reason TEXT NULL`,
	} {
		_, _ = writeDB.ExecContext(ctx, alter)
	}
	return nil
}

// RevokeSlot marks a claimed Season 1 Genesis slot permanently revoked (one-way).
// The slot number remains burned so later joiners cannot silently steal it.
func RevokeSlot(ctx context.Context, writeDB *sql.DB, providerID, reason string, now time.Time) error {
	if writeDB == nil {
		return nil
	}
	pid := strings.TrimSpace(providerID)
	if pid == "" {
		return nil
	}
	_, err := writeDB.ExecContext(ctx, `
UPDATE genesis_season1_slots
   SET revoked_at_utc = ?, revoked_reason = ?
 WHERE provider_id = ?
   AND revoked_at_utc IS NULL`,
		now.UTC().Format(time.RFC3339), strings.TrimSpace(reason), pid)
	return err
}

func loadPersistedSlots(ctx context.Context, readDB *sql.DB) (map[string]PersistedSlot, int, error) {
	out := make(map[string]PersistedSlot)
	if readDB == nil {
		return out, 0, nil
	}
	rows, err := readDB.QueryContext(ctx, `
SELECT slot, provider_id, hardware_class, gpu_tier, ram_gb, claimed_at_utc,
       COALESCE(revoked_at_utc, ''), COALESCE(revoked_reason, '')
  FROM genesis_season1_slots
 ORDER BY slot ASC`)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()
	maxSlot := 0
	for rows.Next() {
		var s PersistedSlot
		if err := rows.Scan(&s.Slot, &s.ProviderID, &s.HardwareClass, &s.GPUTier, &s.RAMGB, &s.ClaimedAtUTC, &s.RevokedAtUTC, &s.RevokedReason); err != nil {
			return nil, 0, err
		}
		s.ProviderID = strings.TrimSpace(s.ProviderID)
		if s.ProviderID == "" {
			continue
		}
		out[s.ProviderID] = s
		if s.Slot > maxSlot {
			maxSlot = s.Slot
		}
	}
	return out, maxSlot, rows.Err()
}

// claimNewSlots persists permanent 2x Genesis slots for newly qualified nodes
// while total allocated slots (including burned/revoked slots) remain below GenesisSlotsTotal (100).
func claimNewSlots(
	ctx context.Context,
	writeDB *sql.DB,
	candidates []*providerCandidate,
	existing map[string]PersistedSlot,
	now time.Time,
) error {
	if writeDB == nil || len(existing) >= GenesisSlotsTotal {
		return nil
	}
	var toClaim []*providerCandidate
	for _, c := range candidates {
		if _, already := existing[c.providerID]; already {
			continue
		}
		if !c.hwSpec.Eligible {
			continue
		}
		toClaim = append(toClaim, c)
	}
	if len(toClaim) == 0 {
		return nil
	}

	conn, err := writeDB.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, `BEGIN IMMEDIATE`); err != nil {
		return err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), `ROLLBACK`)
		}
	}()

	var maxSlot int
	if err := conn.QueryRowContext(ctx, `SELECT COALESCE(MAX(slot), 0) FROM genesis_season1_slots`).Scan(&maxSlot); err != nil {
		return err
	}
	nowStr := now.UTC().Format(time.RFC3339)
	for _, c := range toClaim {
		if maxSlot >= GenesisSlotsTotal {
			break
		}
		var alreadySlot int
		err := conn.QueryRowContext(ctx, `SELECT slot FROM genesis_season1_slots WHERE provider_id = ?`, c.providerID).Scan(&alreadySlot)
		if err == nil && alreadySlot > 0 {
			continue
		}
		nextSlot := maxSlot + 1
		if _, err := conn.ExecContext(ctx, `
INSERT OR IGNORE INTO genesis_season1_slots (slot, provider_id, hardware_class, gpu_tier, ram_gb, claimed_at_utc)
VALUES (?, ?, ?, ?, ?, ?)`,
			nextSlot, c.providerID, c.hwSpec.Class, c.hwSpec.GPUTier, c.hwSpec.MemoryGB, nowStr); err != nil {
			return err
		}
		maxSlot = nextSlot
		existing[c.providerID] = PersistedSlot{
			Slot:          nextSlot,
			ProviderID:    c.providerID,
			HardwareClass: c.hwSpec.Class,
			GPUTier:       c.hwSpec.GPUTier,
			RAMGB:         c.hwSpec.MemoryGB,
			ClaimedAtUTC:  nowStr,
		}
	}

	if _, err := conn.ExecContext(ctx, `COMMIT`); err != nil {
		return err
	}
	committed = true
	return nil
}
