package storage

import "time"

// SwarmUsageEvent records one buyer request belonging to a swarm seat for
// fail-closed per-swarm / per-seat rollup reporting (GET /v1/swarms/{id}/usage).
type SwarmUsageEvent struct {
	AccountID          string
	SwarmID            string
	SeatID             string
	RequestID          string
	Model              string
	ProviderID         string
	ReceiptID          string
	Outcome            string
	UsageComplete      bool
	PromptTokens       int64
	CachedPromptTokens int64
	CompletionTokens   int64
	TotalTokens        int64
	LatencyMS          *int64
	CreatedAt          time.Time
}

// SwarmSeatUsage aggregates usage for a single seat within a swarm.
type SwarmSeatUsage struct {
	SeatID               string `json:"seat_id"`
	Requests             int64  `json:"requests"`
	CompletedRequests    int64  `json:"completed_requests"`
	FailedRequests       int64  `json:"failed_requests"`
	PromptTokens         int64  `json:"prompt_tokens"`
	UncachedPromptTokens int64  `json:"uncached_prompt_tokens"`
	CachedPromptTokens   int64  `json:"cached_prompt_tokens"`
	CompletionTokens     int64  `json:"completion_tokens"`
	TotalTokens          int64  `json:"total_tokens"`
	CompleteTotalTokens  *int64 `json:"complete_total_tokens"`
	UsageComplete        bool   `json:"usage_complete"`
	// LatencyMS sums the seat's requests; nil when any of them has none recorded.
	LatencyMS  *int64   `json:"latency_ms"`
	Models     []string `json:"models"`
	ReceiptIDs []string `json:"receipt_ids"`
}

// SwarmUsageSummary is the account-scoped fail-closed rollup for a swarm.
// CompleteTotalTokens is nil whenever UsageComplete is false so callers never
// display a misleading partial sum when any seat failed to report usage.
type SwarmUsageSummary struct {
	SwarmID              string           `json:"swarm_id"`
	AccountID            string           `json:"account_id"`
	Requests             int64            `json:"requests"`
	CompletedRequests    int64            `json:"completed_requests"`
	FailedRequests       int64            `json:"failed_requests"`
	SeatCount            int              `json:"seat_count"`
	PromptTokens         int64            `json:"prompt_tokens"`
	UncachedPromptTokens int64            `json:"uncached_prompt_tokens"`
	CachedPromptTokens   int64            `json:"cached_prompt_tokens"`
	CompletionTokens     int64            `json:"completion_tokens"`
	TotalTokens          int64            `json:"total_tokens"`
	CompleteTotalTokens  *int64           `json:"complete_total_tokens"`
	UsageComplete        bool             `json:"usage_complete"`
	FirstSeenAt          time.Time        `json:"first_seen_at"`
	LastSeenAt           time.Time        `json:"last_seen_at"`
	Seats                []SwarmSeatUsage `json:"seats"`
}
