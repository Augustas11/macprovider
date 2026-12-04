package sqlite

import (
	"context"
	"database/sql"
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/augstar/macprovider-gateway/internal/storage"
)

const (
	swarmUsageMaxSeats           = 256
	swarmUsageMaxReceiptsPerSeat = 20
	swarmUsageMaxModelsPerSeat   = 16
	swarmUsageMaxRowsPerRead     = 10000
	swarmUsagePruneBatchLimit    = 5000
)

var _ storage.SwarmUsageStore = (*Store)(nil)

// ensureSwarmUsageLatencyColumn adds the SPEC-006-R029 latency to fresh and
// existing tables alike. Rows written before it stay NULL.
func (s *Store) ensureSwarmUsageLatencyColumn(ctx context.Context) error {
	var existing int
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM pragma_table_info('swarm_usage_events') WHERE name = 'latency_ms'`).Scan(&existing); err != nil {
		return err
	}
	if existing > 0 {
		return nil
	}
	_, err := s.db.ExecContext(ctx, `ALTER TABLE swarm_usage_events ADD COLUMN latency_ms INTEGER CHECK (latency_ms IS NULL OR latency_ms >= 0)`)
	// A second gateway migrating the same database can add the column first.
	if err != nil && !strings.Contains(err.Error(), "duplicate column name: latency_ms") {
		return fmt.Errorf("add swarm_usage_events.latency_ms: %w", err)
	}
	return nil
}

func (s *Store) InsertSwarmUsageEvent(ctx context.Context, event storage.SwarmUsageEvent) error {
	if strings.TrimSpace(event.AccountID) == "" || strings.TrimSpace(event.SwarmID) == "" || strings.TrimSpace(event.RequestID) == "" {
		return fmt.Errorf("swarm usage event requires account_id, swarm_id, and request_id")
	}
	seatID := strings.TrimSpace(event.SeatID)
	if seatID == "" {
		seatID = "default"
	}
	if event.PromptTokens < 0 || event.CachedPromptTokens < 0 || event.CompletionTokens < 0 || event.TotalTokens < 0 {
		return fmt.Errorf("swarm usage tokens must be non-negative")
	}
	if event.CachedPromptTokens > event.PromptTokens {
		return fmt.Errorf("swarm usage cached_prompt_tokens exceeds prompt_tokens")
	}
	if event.LatencyMS != nil && *event.LatencyMS < 0 {
		return fmt.Errorf("swarm usage latency_ms must be non-negative")
	}
	total := event.TotalTokens
	if total == 0 {
		total = event.PromptTokens + event.CompletionTokens
	}
	createdAt := event.CreatedAt.UTC()
	if createdAt.IsZero() {
		createdAt = time.Now().UTC()
	}
	usageComplete := 0
	if event.UsageComplete {
		usageComplete = 1
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT OR IGNORE INTO swarm_usage_events (
			account_id, request_id, swarm_id, seat_id, model, provider_id, receipt_id,
			outcome, usage_complete, prompt_tokens, cached_prompt_tokens,
			completion_tokens, total_tokens, latency_ms, created_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
	`,
		event.AccountID,
		event.RequestID,
		event.SwarmID,
		seatID,
		strings.TrimSpace(event.Model),
		strings.TrimSpace(event.ProviderID),
		strings.TrimSpace(event.ReceiptID),
		strings.TrimSpace(event.Outcome),
		usageComplete,
		event.PromptTokens,
		event.CachedPromptTokens,
		event.CompletionTokens,
		total,
		event.LatencyMS,
		encodeTime(createdAt),
	)
	return err
}

func (s *Store) GetSwarmUsageSummary(ctx context.Context, accountID, swarmID string) (storage.SwarmUsageSummary, error) {
	summary := storage.SwarmUsageSummary{
		SwarmID:   swarmID,
		AccountID: accountID,
		Seats:     []storage.SwarmSeatUsage{},
	}
	if strings.TrimSpace(accountID) == "" || strings.TrimSpace(swarmID) == "" {
		return summary, nil
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT seat_id, model, receipt_id, usage_complete,
		       prompt_tokens, cached_prompt_tokens, completion_tokens, total_tokens, latency_ms, created_at
		FROM swarm_usage_events
		WHERE account_id = ? AND swarm_id = ?
		ORDER BY created_at DESC, request_id DESC
		LIMIT ?
	`, accountID, swarmID, swarmUsageMaxRowsPerRead+1)
	if err != nil {
		return storage.SwarmUsageSummary{}, err
	}
	defer rows.Close()

	type seatAccum struct {
		usage          storage.SwarmSeatUsage
		modelSeen      map[string]struct{}
		receiptSet     map[string]struct{}
		latencyMS      int64
		latencyMissing bool
	}
	seatMap := make(map[string]*seatAccum)
	allComplete := true
	rowsTruncated := false

	for rows.Next() {
		if summary.Requests >= swarmUsageMaxRowsPerRead {
			// Bounded scan: if more rows exist than the read cap, fail closed
			// on both the swarm total and every individual seat.
			allComplete = false
			rowsTruncated = true
			break
		}
		var seatID, model, receiptID, createdRaw string
		var usageCompleteInt int
		var promptTokens, cachedPromptTokens, completionTokens, totalTokens int64
		var latencyMS sql.NullInt64
		if err := rows.Scan(
			&seatID, &model, &receiptID, &usageCompleteInt,
			&promptTokens, &cachedPromptTokens, &completionTokens, &totalTokens, &latencyMS, &createdRaw,
		); err != nil {
			return storage.SwarmUsageSummary{}, err
		}
		complete := usageCompleteInt == 1
		if !complete {
			allComplete = false
		}
		uncached := promptTokens - cachedPromptTokens
		if uncached < 0 {
			uncached = 0
		}
		createdAt := decodeTime(createdRaw)
		if !createdAt.IsZero() {
			if summary.FirstSeenAt.IsZero() || createdAt.Before(summary.FirstSeenAt) {
				summary.FirstSeenAt = createdAt
			}
			if summary.LastSeenAt.IsZero() || createdAt.After(summary.LastSeenAt) {
				summary.LastSeenAt = createdAt
			}
		}

		summary.Requests++
		if complete {
			summary.CompletedRequests++
		} else {
			summary.FailedRequests++
		}
		summary.PromptTokens += promptTokens
		summary.UncachedPromptTokens += uncached
		summary.CachedPromptTokens += cachedPromptTokens
		summary.CompletionTokens += completionTokens
		summary.TotalTokens += totalTokens

		acc, ok := seatMap[seatID]
		if !ok {
			if len(seatMap) >= swarmUsageMaxSeats {
				// Fail closed when distinct seats exceed the bounded response
				// cap so summary.UsageComplete is never true with omitted seats.
				allComplete = false
				continue
			}
			acc = &seatAccum{
				usage: storage.SwarmSeatUsage{
					SeatID:        seatID,
					UsageComplete: true,
					Models:        []string{},
					ReceiptIDs:    []string{},
				},
				modelSeen:  make(map[string]struct{}),
				receiptSet: make(map[string]struct{}),
			}
			seatMap[seatID] = acc
		}
		acc.usage.Requests++
		if complete {
			acc.usage.CompletedRequests++
		} else {
			acc.usage.FailedRequests++
			acc.usage.UsageComplete = false
		}
		acc.usage.PromptTokens += promptTokens
		acc.usage.UncachedPromptTokens += uncached
		acc.usage.CachedPromptTokens += cachedPromptTokens
		acc.usage.CompletionTokens += completionTokens
		acc.usage.TotalTokens += totalTokens
		acc.latencyMS += latencyMS.Int64
		acc.latencyMissing = acc.latencyMissing || !latencyMS.Valid
		if model != "" {
			if _, seen := acc.modelSeen[model]; !seen && len(acc.usage.Models) < swarmUsageMaxModelsPerSeat {
				acc.modelSeen[model] = struct{}{}
				acc.usage.Models = append(acc.usage.Models, model)
			}
		}
		if receiptID != "" {
			if _, seen := acc.receiptSet[receiptID]; !seen && len(acc.usage.ReceiptIDs) < swarmUsageMaxReceiptsPerSeat {
				acc.receiptSet[receiptID] = struct{}{}
				acc.usage.ReceiptIDs = append(acc.usage.ReceiptIDs, receiptID)
			}
		}
	}
	if err := rows.Err(); err != nil {
		return storage.SwarmUsageSummary{}, err
	}

	if summary.Requests == 0 {
		return summary, nil
	}

	seatIDs := make([]string, 0, len(seatMap))
	for id := range seatMap {
		seatIDs = append(seatIDs, id)
	}
	sort.Strings(seatIDs)
	summary.Seats = make([]storage.SwarmSeatUsage, 0, len(seatIDs))
	for _, id := range seatIDs {
		acc := seatMap[id]
		u := acc.usage
		if !rowsTruncated && !acc.latencyMissing {
			u.LatencyMS = &acc.latencyMS
		}
		sort.Strings(u.Models)
		if rowsTruncated {
			u.UsageComplete = false
		}
		if u.UsageComplete {
			total := u.TotalTokens
			u.CompleteTotalTokens = &total
		}
		summary.Seats = append(summary.Seats, u)
	}
	summary.SeatCount = len(summary.Seats)
	summary.UsageComplete = allComplete
	if summary.UsageComplete {
		total := summary.TotalTokens
		summary.CompleteTotalTokens = &total
	}
	return summary, nil
}

func (s *Store) PruneSwarmUsageEvents(ctx context.Context, before time.Time) (int64, error) {
	res, err := s.db.ExecContext(ctx, `
		DELETE FROM swarm_usage_events
		WHERE rowid IN (
			SELECT rowid FROM swarm_usage_events WHERE created_at < ? ORDER BY created_at ASC LIMIT ?
		)
	`, encodeTime(before.UTC()), swarmUsagePruneBatchLimit)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}
