package genesis

import (
	"context"
	"database/sql"
	"fmt"
	"math"
	"sort"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/pool"
)

const (
	// SeasonNumber is the active Genesis Nodes competition season.
	SeasonNumber = 1
	// SeasonName is the public display title for Season 1.
	SeasonName = "Season 1: Genesis Nodes"
	// GenesisSlotsTotal is the permanent cap on 2x Genesis nodes in Season 1.
	GenesisSlotsTotal = 100
	// GenesisMultiplierValue is awarded to the first 100 eligible verified nodes.
	GenesisMultiplierValue = 2
	// ReferralBonusRate is the 10% referral bonus earned on a referred node's base points.
	ReferralBonusRate = 0.10
	// DefaultLeaderboardLimit bounds public payload size while preserving full Season 1 ranking.
	DefaultLeaderboardLimit = 100

	// CreditsPerUSDC matches SPEC-016 §4.3 (1_000_000 credits == 1.00 USDC).
	CreditsPerUSDC = 1_000_000.0
)

// DefaultSeason1StartUTC is the launch cutoff for Season 1 Genesis Points credit scans.
var DefaultSeason1StartUTC = time.Date(2026, 12, 7, 0, 0, 0, 0, time.UTC)

// PoolSnapshotter is the minimal live pool dependency required by the Genesis service.
type PoolSnapshotter interface {
	Snapshot() []pool.Provider
}

// Config configures Season 1 Genesis leaderboard computation and caching.
type Config struct {
	// ReadDB MUST be the read-only SQLite connection pool (billingReadDB) so
	// periodic refreshes never contend with the single-connection writer.
	ReadDB *sql.DB
	// SlotWriteDB is the coordinator writer DB used ONLY when claiming a new
	// permanent Season 1 slot (at most 100 writes across the entire season).
	SlotWriteDB *sql.DB
	// HardwarePG is the stats Postgres pool (statsPools.Rollup) queried for
	// provider_hardware_profiles (chip_normalized, unified_memory_gb, verified)
	// and provider_visibility (provider_id, mode).
	HardwarePG *sql.DB
	// LivePool provides live WebSocket session state and verified admission tuples.
	LivePool PoolSnapshotter
	// SeasonStart bounds SQLite credit scans to ts_utc >= SeasonStart when non-zero.
	SeasonStart time.Time
	// RefreshInterval controls background snapshot caching (default 20s).
	RefreshInterval time.Duration
	// Now overrides the wall clock in tests.
	Now func() time.Time
	// OnWarning receives non-fatal degraded-dependency errors (e.g. Postgres read failure).
	OnWarning func(msg string, err error)
}

// LeaderboardPayload is the read-only strictly anonymized response for GET /v1/stats/genesis-leaderboard.
type LeaderboardPayload struct {
	Season      int                `json:"season"`
	SeasonName  string             `json:"season_name"`
	GeneratedAt string             `json:"generated_at"`
	StaleAfter  string             `json:"stale_after"`
	Summary     LeaderboardSummary `json:"summary"`
	Nodes       []LeaderboardNode  `json:"nodes"`
	Methodology Methodology        `json:"methodology"`
}

// LeaderboardSummary aggregates public Season 1 participation without exposing internal IDs
// or exact aggregate USDC that could be differenced to reconstruct hidden bucketed nodes.
type LeaderboardSummary struct {
	GenesisSlotsTotal   int     `json:"genesis_slots_total"`
	GenesisSlotsClaimed int     `json:"genesis_slots_claimed"`
	EligibleNodesTotal  int     `json:"eligible_nodes_total"`
	NodesOnline         int     `json:"nodes_online"`
	AppleNodes          int     `json:"apple_nodes"`
	NVIDIANodes         int     `json:"nvidia_nodes"`
	Tokens24h           int64   `json:"tokens_24h"`
	TokensTotal         int64   `json:"tokens_total"`
	USDCEarnedBucket    string  `json:"usdc_earned_bucket"`
	TotalGenesisPoints  float64 `json:"total_genesis_points"`
}

// LeaderboardNode is a single anonymized node entry on the Season 1 leaderboard.
// Per SPEC-017 §6.1, per-node USDC earnings default to a bucketed range (`usdc_bucket`),
// and `usdc_earned` is null unless the provider opted into `provider_visibility.mode = 'exact'`.
type LeaderboardNode struct {
	Rank                int      `json:"rank"`
	Handle              string   `json:"handle"`
	HardwareClass       string   `json:"hardware_class"`
	GPUTier             string   `json:"gpu_tier"`
	RAMGB               int      `json:"ram_gb"`
	Attested            bool     `json:"attested"`
	GenesisBadge        string   `json:"genesis_badge"`
	GenesisSlot         int      `json:"genesis_slot,omitempty"`
	Multiplier          int      `json:"multiplier"`
	Tokens24h           int64    `json:"tokens_24h"`
	TokensTotal         int64    `json:"tokens_total"`
	LiveTokS            float64  `json:"live_tok_s"`
	USDCBucket          string   `json:"usdc_bucket"`
	USDCEarned          *float64 `json:"usdc_earned"`
	ReferralBonusPoints float64  `json:"referral_bonus_points"`
	GenesisPoints       float64  `json:"genesis_points"`
	Online              bool     `json:"online"`
	Status              string   `json:"status"`
	LastActiveBucket    string   `json:"last_active_bucket"`
}

// Methodology documents the exact anti-farming rules exposed publicly.
type Methodology struct {
	Version               string `json:"version"`
	TrafficRule           string `json:"traffic_rule"`
	HardwareRequirements  string `json:"hardware_requirements"`
	GenesisMultiplierRule string `json:"genesis_multiplier_rule"`
	ReferralRule          string `json:"referral_rule"`
	AntiSelfDealingRule   string `json:"anti_self_dealing_rule"`
}

type schemaFlags struct {
	providerTokens              bool
	ledgerProviderIdentitySnaps bool
	referralIssuers             bool
	referralRedemptions         bool
	genesisSeason1Slots         bool
}

type providerCandidate struct {
	providerID             string
	createdAt              time.Time
	hasCreatedAt           bool
	hasActiveToken         bool
	admittedChipNormalized string
	admittedMemoryGB       int
	attestationTier        string
	runtimeSource          string
	pgChipNormalized       string
	pgMemoryGB             int
	pgVerified             bool
	pgHasProfile           bool
	visibilityMode         string // "exact" or default "bucketed"
	online                 bool
	liveTokS               float64
	lastHeartbeatAt        time.Time
	lastTokenUsedAt        time.Time

	hwSpec            HardwareSpec
	persistedSlot     *PersistedSlot
	tokens24h         int64
	tokensTotal       int64
	effectiveTokens   float64
	usdcCredits       int64
	activeDays        map[string]struct{}
	lastServedAt      time.Time
	genesisSlot       int
	multiplier        int
	baseMultipliedPts float64
	referralBonusPts  float64
	totalPts          float64
}

// Compute builds a fresh anonymized Season 1 Genesis leaderboard snapshot.
func Compute(ctx context.Context, cfg Config) (*LeaderboardPayload, error) {
	now := time.Now().UTC()
	if cfg.Now != nil {
		now = cfg.Now().UTC()
	}
	refresh := cfg.RefreshInterval
	if refresh <= 0 {
		refresh = 20 * time.Second
	}

	candidates := make(map[string]*providerCandidate)
	getOrCreate := func(pid string) *providerCandidate {
		pid = strings.TrimSpace(pid)
		if pid == "" {
			return nil
		}
		c, ok := candidates[pid]
		if !ok {
			c = &providerCandidate{
				providerID: pid,
				activeDays: make(map[string]struct{}),
			}
			candidates[pid] = c
		}
		return c
	}

	var flags schemaFlags
	referralEdges := make(map[[2]string]struct{})
	persistedSlots := make(map[string]PersistedSlot)
	var providerOwners map[string]int64
	var providerWallets map[string]map[string]struct{}
	selfDealTablesOK := false

	if cfg.ReadDB != nil {
		var err error
		flags, err = inspectSchema(ctx, cfg.ReadDB)
		if err != nil {
			return nil, fmt.Errorf("genesis inspect schema: %w", err)
		}

		if flags.providerTokens {
			if err := loadProviderTokens(ctx, cfg.ReadDB, getOrCreate); err != nil {
				return nil, fmt.Errorf("genesis load tokens: %w", err)
			}
		}
		if flags.ledgerProviderIdentitySnaps {
			if err := loadIdentityRuntimeSources(ctx, cfg.ReadDB, candidates); err != nil {
				return nil, fmt.Errorf("genesis load runtime sources: %w", err)
			}
		}
		if flags.referralIssuers && flags.referralRedemptions {
			if err := loadReferralEdges(ctx, cfg.ReadDB, referralEdges); err != nil {
				return nil, fmt.Errorf("genesis load referral edges: %w", err)
			}
		}
		if flags.genesisSeason1Slots {
			loaded, _, err := loadPersistedSlots(ctx, cfg.ReadDB)
			if err != nil {
				return nil, fmt.Errorf("genesis load slots: %w", err)
			}
			persistedSlots = loaded
			for pid, slot := range persistedSlots {
				slotCopy := slot
				c := getOrCreate(pid)
				c.persistedSlot = &slotCopy
			}
		}
		providerOwners, providerWallets, selfDealTablesOK, err = billing.ProvidersShareOwnerOrWallet(ctx, cfg.ReadDB)
		if err != nil {
			return nil, fmt.Errorf("genesis load owner/wallet graph: %w", err)
		}
	}

	// Merge persistent hardware profiles and SPEC-017 visibility opt-ins from stats Postgres pool.
	if cfg.HardwarePG != nil {
		if err := loadPostgresHardwareProfiles(ctx, cfg.HardwarePG, getOrCreate); err != nil {
			if cfg.OnWarning != nil {
				cfg.OnWarning("genesis postgres hardware profiles read failed", err)
			}
		}
		if err := loadPostgresVisibilityModes(ctx, cfg.HardwarePG, candidates); err != nil {
			if cfg.OnWarning != nil {
				cfg.OnWarning("genesis postgres visibility read failed", err)
			}
		}
	}

	// Merge live WebSocket pool sessions using ONLY coordinator-verified
	// admission fields (AdmittedChipNormalized, AdmittedUnifiedMemoryGB,
	// AttestationTier) plus live speed/online state. Self-reported RAMGB and
	// HardwareCapacity.Chip are NEVER trusted for eligibility or thresholds.
	if cfg.LivePool != nil {
		for _, prov := range cfg.LivePool.Snapshot() {
			p := &prov
			if p.ProviderID == "" {
				continue
			}
			if p.AuthState == pool.AuthBearerlessDuplicate || p.AdmissionSandboxed {
				continue
			}
			c := getOrCreate(p.ProviderID)
			if strings.TrimSpace(p.AdmittedChipNormalized) != "" {
				c.admittedChipNormalized = strings.TrimSpace(p.AdmittedChipNormalized)
			}
			if p.AdmittedUnifiedMemoryGB > 0 {
				c.admittedMemoryGB = p.AdmittedUnifiedMemoryGB
			}
			if strings.TrimSpace(p.RuntimeSource) != "" {
				c.runtimeSource = strings.TrimSpace(p.RuntimeSource)
			}
			if strings.TrimSpace(p.AttestationTier) != "" {
				c.attestationTier = strings.TrimSpace(p.AttestationTier)
			}
			if isSessionOnline(p) {
				c.online = true
				tps := p.ThroughputTPSSinceLast
				if tps <= 0 {
					tps = p.ThroughputTPSEstimate
				}
				if tps > c.liveTokS {
					c.liveTokS = round1(tps)
				}
				if p.LastHeartbeatAt.After(c.lastHeartbeatAt) {
					c.lastHeartbeatAt = p.LastHeartbeatAt
				}
			}
		}
	}

	// Query strictly paid, non-self-dealing, attempt-deduplicated verified credits
	// via canonical billing owner (ADR-002) over the read-only SQLite pool.
	if cfg.ReadDB != nil {
		rows, err := billing.QueryGenesisPaidCredits(ctx, cfg.ReadDB, cfg.SeasonStart)
		if err != nil {
			return nil, fmt.Errorf("genesis query paid credits: %w", err)
		}
		cutoff24h := now.Add(-24 * time.Hour)
		for _, r := range rows {
			c, ok := candidates[r.ProviderID]
			if !ok {
				continue
			}
			totalTok := r.PromptTokens + r.CompletionTokens
			c.tokensTotal += totalTok
			c.effectiveTokens += billing.EffectiveGenesisTokens(r.PromptTokens, r.CompletionTokens)
			c.usdcCredits += r.ProviderCredits

			if ts, ok := parseFlexTime(r.TSUTC); ok {
				if !ts.Before(cutoff24h) {
					c.tokens24h += totalTok
				}
				c.activeDays[ts.UTC().Format("2006-01-02")] = struct{}{}
				if ts.After(c.lastServedAt) {
					c.lastServedAt = ts
				}
			}
		}
	}

	// Classify hardware strictly from coordinator-verified telemetry, while
	// keeping active (non-revoked) permanent slot holders on the board when offline.
	// Revoked tokens, explicitly revoked slots, or revoked Postgres hardware trust
	// strip eligibility and remove the node from the public board.
	eligible := make([]*providerCandidate, 0, len(candidates))
	for _, c := range candidates {
		revokedToken := flags.providerTokens && c.hasCreatedAt && !c.hasActiveToken
		revokedSlot := c.persistedSlot != nil && c.persistedSlot.RevokedAtUTC != ""
		revokedHardware := c.pgHasProfile && !c.pgVerified
		if revokedToken || revokedSlot || revokedHardware {
			continue
		}

		c.hwSpec = NormalizeHardware(VerifiedHardwareInput{
			AdmittedChipNormalized: c.admittedChipNormalized,
			AdmittedMemoryGB:       c.admittedMemoryGB,
			AttestationTier:        c.attestationTier,
			RuntimeSource:          c.runtimeSource,
			PGChipNormalized:       c.pgChipNormalized,
			PGMemoryGB:             c.pgMemoryGB,
			PGVerified:             c.pgVerified,
		})
		if c.persistedSlot != nil {
			if !c.hwSpec.Eligible {
				c.hwSpec = HardwareSpec{
					Class:    c.persistedSlot.HardwareClass,
					GPUTier:  c.persistedSlot.GPUTier,
					MemoryGB: c.persistedSlot.RAMGB,
					Attested: true,
					Eligible: true,
				}
			}
			eligible = append(eligible, c)
			continue
		}
		if !c.hwSpec.Eligible {
			continue
		}
		eligible = append(eligible, c)
	}

	// Order candidates deterministically by registration timestamp for claiming any remaining permanent slots.
	byJoinOrder := make([]*providerCandidate, len(eligible))
	copy(byJoinOrder, eligible)
	sort.Slice(byJoinOrder, func(i, j int) bool {
		ci, cj := byJoinOrder[i], byJoinOrder[j]
		if ci.hasCreatedAt != cj.hasCreatedAt {
			return ci.hasCreatedAt
		}
		if ci.hasCreatedAt && !ci.createdAt.Equal(cj.createdAt) {
			return ci.createdAt.Before(cj.createdAt)
		}
		return ci.providerID < cj.providerID
	})

	if flags.genesisSeason1Slots && cfg.SlotWriteDB != nil {
		if err := claimNewSlots(ctx, cfg.SlotWriteDB, byJoinOrder, persistedSlots, now); err != nil {
			if cfg.OnWarning != nil {
				cfg.OnWarning("genesis slot claim failed", err)
			}
		}
	}

	eligibleByID := make(map[string]*providerCandidate, len(eligible))
	slotsClaimed := 0
	if flags.genesisSeason1Slots {
		// Total allocated slots (including burned/revoked slots) caps total supply at 100.
		slotsClaimed = len(persistedSlots)
		for _, c := range byJoinOrder {
			eligibleByID[c.providerID] = c
			if s, ok := persistedSlots[c.providerID]; ok && s.Slot > 0 && s.Slot <= GenesisSlotsTotal && s.RevokedAtUTC == "" {
				c.genesisSlot = s.Slot
				c.multiplier = GenesisMultiplierValue
			} else {
				c.multiplier = 1
			}
		}
	} else {
		for idx, c := range byJoinOrder {
			eligibleByID[c.providerID] = c
			if idx < GenesisSlotsTotal {
				c.genesisSlot = idx + 1
				c.multiplier = GenesisMultiplierValue
				slotsClaimed++
			} else {
				c.multiplier = 1
			}
		}
	}

	for _, c := range eligible {
		if c.effectiveTokens > 0 {
			uptimeWeight := 1.0 + math.Min(0.20, float64(len(c.activeDays))*0.02)
			attestationWeight := 1.0
			basePts := (c.effectiveTokens / 1000.0) * attestationWeight * uptimeWeight
			c.baseMultipliedPts = basePts * float64(c.multiplier)
		}
	}

	// 10% Node Referral Bonus: strictly 1st-hop and fail-closed if ownership/wallet tables are absent.
	if selfDealTablesOK {
		for edge := range referralEdges {
			referrerID, referredID := edge[0], edge[1]
			referrer := eligibleByID[referrerID]
			referred := eligibleByID[referredID]
			if referrer == nil || referred == nil || referred.baseMultipliedPts <= 0 {
				continue
			}
			if sharesOwnerOrWallet(referrerID, referredID, providerOwners, providerWallets) {
				continue
			}
			referrer.referralBonusPts += ReferralBonusRate * referred.baseMultipliedPts
		}
	}

	var summary LeaderboardSummary
	summary.GenesisSlotsTotal = GenesisSlotsTotal
	summary.GenesisSlotsClaimed = slotsClaimed
	summary.EligibleNodesTotal = len(eligible)

	var totalUSDCEarned float64
	for _, c := range eligible {
		c.referralBonusPts = round2(c.referralBonusPts)
		c.totalPts = round2(c.baseMultipliedPts + c.referralBonusPts)

		if c.online {
			summary.NodesOnline++
		}
		switch c.hwSpec.Class {
		case HardwareClassAppleSilicon:
			summary.AppleNodes++
		case HardwareClassNVIDIA:
			summary.NVIDIANodes++
		}
		summary.Tokens24h += c.tokens24h
		summary.TokensTotal += c.tokensTotal
		totalUSDCEarned += float64(c.usdcCredits) / CreditsPerUSDC
		summary.TotalGenesisPoints += c.totalPts
	}
	summary.USDCEarnedBucket = formatSummaryUSDCBucket(totalUSDCEarned)
	summary.TotalGenesisPoints = round2(summary.TotalGenesisPoints)

	sort.Slice(eligible, func(i, j int) bool {
		a, b := eligible[i], eligible[j]
		if a.totalPts != b.totalPts {
			return a.totalPts > b.totalPts
		}
		if a.tokensTotal != b.tokensTotal {
			return a.tokensTotal > b.tokensTotal
		}
		if a.genesisSlot != b.genesisSlot {
			if a.genesisSlot == 0 {
				return false
			}
			if b.genesisSlot == 0 {
				return true
			}
			return a.genesisSlot < b.genesisSlot
		}
		if a.online != b.online {
			return a.online
		}
		return PseudonymizeNodeHandle(a.providerID) < PseudonymizeNodeHandle(b.providerID)
	})

	limit := min(len(eligible), DefaultLeaderboardLimit)
	nodes := make([]LeaderboardNode, 0, limit)
	for i := 0; i < limit; i++ {
		c := eligible[i]
		badge := ""
		if c.multiplier == GenesisMultiplierValue {
			badge = "2x_genesis"
		}
		status := "offline"
		if c.online {
			status = "online"
		}
		usdc := round4(float64(c.usdcCredits) / CreditsPerUSDC)
		var exactUSDC *float64
		if c.visibilityMode == "exact" {
			v := usdc
			exactUSDC = &v
		}
		nodes = append(nodes, LeaderboardNode{
			Rank:                i + 1,
			Handle:              PseudonymizeNodeHandle(c.providerID),
			HardwareClass:       c.hwSpec.Class,
			GPUTier:             c.hwSpec.GPUTier,
			RAMGB:               c.hwSpec.MemoryGB,
			Attested:            c.hwSpec.Attested,
			GenesisBadge:        badge,
			GenesisSlot:         c.genesisSlot,
			Multiplier:          c.multiplier,
			Tokens24h:           c.tokens24h,
			TokensTotal:         c.tokensTotal,
			LiveTokS:            c.liveTokS,
			USDCBucket:          formatUSDCBucket(usdc),
			USDCEarned:          exactUSDC,
			ReferralBonusPoints: c.referralBonusPts,
			GenesisPoints:       c.totalPts,
			Online:              c.online,
			Status:              status,
			LastActiveBucket:    activityBucket(now, c),
		})
	}

	return &LeaderboardPayload{
		Season:      SeasonNumber,
		SeasonName:  SeasonName,
		GeneratedAt: now.Format(time.RFC3339),
		StaleAfter:  now.Add(refresh * 2).Format(time.RFC3339),
		Summary:     summary,
		Nodes:       nodes,
		Methodology: Methodology{
			Version:               "genesis-s1-v1",
			TrafficRule:           "Points accrue strictly from verified payable served tokens on settled buyer-paid traffic (prepaid holds, paid allowance overages, or account-bound prepaid routed charges). Idle uptime, demo traffic, free daily allowances, and owner self-tests earn 0 points.",
			HardwareRequirements:  "Open to hardware-attested Apple Silicon (64 GB+ unified memory) and coordinator-verified NVIDIA nodes (16 GB+ GPU VRAM).",
			GenesisMultiplierRule: "The first 100 eligible verified Apple Silicon (64 GB+) and NVIDIA (16 GB+) nodes claim permanent Season 1 2x Genesis slots (revocable only if token custody or hardware trust is revoked).",
			ReferralRule:          "Referring another verified Apple Silicon (64 GB+) or NVIDIA (16 GB+) node earns +10% bonus Genesis Points on that node's base Season 1 points.",
			AntiSelfDealingRule:   "Requests and referrals between accounts sharing a verified owner identity, payout/deposit wallet, or referral cluster are automatically excluded from points.",
		},
	}, nil
}

func formatUSDCBucket(usd float64) string {
	switch {
	case usd <= 0:
		return "$0"
	case usd < 1:
		return "<$1"
	case usd < 10:
		return "$1-$10"
	case usd < 100:
		return "$10-$100"
	case usd < 1000:
		return "$100-$1K"
	default:
		return "$1K+"
	}
}

func formatSummaryUSDCBucket(usd float64) string {
	switch {
	case usd <= 0:
		return "$0"
	case usd < 10:
		return "<$10"
	case usd < 100:
		return "$10-$100"
	case usd < 1000:
		return "$100-$1K"
	case usd < 10000:
		return "$1K-$10K"
	default:
		return "$10K+"
	}
}

func isSessionOnline(p *pool.Provider) bool {
	if p == nil {
		return false
	}
	return p.State == pool.StateReady || p.State == pool.StateBusy || p.State == pool.StateDegraded
}

func inspectSchema(ctx context.Context, db *sql.DB) (schemaFlags, error) {
	rows, err := db.QueryContext(ctx, `SELECT name FROM sqlite_master WHERE type IN ('table', 'view')`)
	if err != nil {
		return schemaFlags{}, err
	}
	defer rows.Close()

	present := make(map[string]bool)
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			return schemaFlags{}, err
		}
		present[strings.ToLower(strings.TrimSpace(name))] = true
	}
	if err := rows.Err(); err != nil {
		return schemaFlags{}, err
	}

	return schemaFlags{
		providerTokens:              present["provider_tokens"],
		ledgerProviderIdentitySnaps: present["ledger_provider_identity_snapshots"],
		referralIssuers:             present["referral_issuers"],
		referralRedemptions:         present["referral_redemptions"],
		genesisSeason1Slots:         present["genesis_season1_slots"],
	}, nil
}

func loadProviderTokens(ctx context.Context, db *sql.DB, getOrCreate func(string) *providerCandidate) error {
	rows, err := db.QueryContext(ctx, `
SELECT provider_id,
       MIN(created_at) AS first_created,
       MAX(CASE WHEN revoked_at IS NULL THEN 1 ELSE 0 END) AS has_active,
       MAX(COALESCE(last_used_at, '')) AS last_used
  FROM provider_tokens
 GROUP BY provider_id`)
	if err != nil {
		return err
	}
	defer rows.Close()

	for rows.Next() {
		var pid, firstCreated, lastUsed string
		var hasActive int
		if err := rows.Scan(&pid, &firstCreated, &hasActive, &lastUsed); err != nil {
			return err
		}
		c := getOrCreate(pid)
		if c == nil {
			continue
		}
		if t, ok := parseFlexTime(firstCreated); ok {
			c.createdAt = t
			c.hasCreatedAt = true
		}
		if t, ok := parseFlexTime(lastUsed); ok && t.After(c.lastTokenUsedAt) {
			c.lastTokenUsedAt = t
		}
		c.hasActiveToken = hasActive == 1
	}
	return rows.Err()
}

func loadIdentityRuntimeSources(ctx context.Context, db *sql.DB, candidates map[string]*providerCandidate) error {
	rows, err := db.QueryContext(ctx, `
SELECT provider_id, runtime_source
  FROM ledger_provider_identity_snapshots
 WHERE COALESCE(runtime_source, '') != ''
 ORDER BY id DESC`)
	if err != nil {
		return err
	}
	defer rows.Close()

	for rows.Next() {
		var pid, rs string
		if err := rows.Scan(&pid, &rs); err != nil {
			return err
		}
		if c, ok := candidates[pid]; ok && strings.TrimSpace(c.runtimeSource) == "" {
			c.runtimeSource = strings.TrimSpace(rs)
		}
	}
	return rows.Err()
}

func loadReferralEdges(ctx context.Context, db *sql.DB, edges map[[2]string]struct{}) error {
	rows, err := db.QueryContext(ctx, `
SELECT ri.provider_id, rr.provider_id
  FROM referral_redemptions rr
  JOIN referral_issuers ri ON ri.issuer_id = rr.issuer_id
 WHERE ri.code_type = 'P'
   AND ri.revoked_at IS NULL
   AND COALESCE(ri.provider_id, '') != ''
   AND ri.provider_id != rr.provider_id`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var referrerID, referredID string
		if err := rows.Scan(&referrerID, &referredID); err != nil {
			return err
		}
		referrerID = strings.TrimSpace(referrerID)
		referredID = strings.TrimSpace(referredID)
		if referrerID != "" && referredID != "" && referrerID != referredID {
			edges[[2]string{referrerID, referredID}] = struct{}{}
		}
	}
	return rows.Err()
}

// loadPostgresHardwareProfiles reads ONLY the columns granted to both
// stats_rollup and provider_onboarding (never the ungranted raw `chip` column).
// Both verified and explicitly unverified rows are observed so a revoked profile
// (verified = FALSE) strips Genesis eligibility.
func loadPostgresHardwareProfiles(ctx context.Context, pgDB *sql.DB, getOrCreate func(string) *providerCandidate) error {
	rows, err := pgDB.QueryContext(ctx, `
SELECT provider_id, chip_normalized, unified_memory_gb, verified
  FROM provider_hardware_profiles`)
	if err != nil {
		return err
	}
	defer rows.Close()

	for rows.Next() {
		var pid, chipNorm string
		var memGB int
		var verified bool
		if err := rows.Scan(&pid, &chipNorm, &memGB, &verified); err != nil {
			return err
		}
		c := getOrCreate(pid)
		if c == nil {
			continue
		}
		c.pgHasProfile = true
		c.pgVerified = verified
		if verified {
			if strings.TrimSpace(chipNorm) != "" {
				c.pgChipNormalized = strings.TrimSpace(chipNorm)
			}
			if memGB > 0 {
				c.pgMemoryGB = memGB
			}
		}
	}
	return rows.Err()
}

// loadPostgresVisibilityModes reads SPEC-017 §6.1 provider_visibility opt-ins
// (granted to stats_rollup). Missing rows default to "bucketed".
func loadPostgresVisibilityModes(ctx context.Context, pgDB *sql.DB, candidates map[string]*providerCandidate) error {
	rows, err := pgDB.QueryContext(ctx, `SELECT provider_id, mode FROM provider_visibility WHERE mode = 'exact'`)
	if err != nil {
		return err
	}
	defer rows.Close()

	for rows.Next() {
		var pid, mode string
		if err := rows.Scan(&pid, &mode); err != nil {
			return err
		}
		if c, ok := candidates[strings.TrimSpace(pid)]; ok {
			c.visibilityMode = strings.TrimSpace(mode)
		}
	}
	return rows.Err()
}

func sharesOwnerOrWallet(
	pidA, pidB string,
	owners map[string]int64,
	wallets map[string]map[string]struct{},
) bool {
	if ga, okA := owners[pidA]; okA && ga > 0 {
		if gb, okB := owners[pidB]; okB && ga == gb {
			return true
		}
	}
	wa := wallets[pidA]
	wb := wallets[pidB]
	if len(wa) > 0 && len(wb) > 0 {
		for addr := range wa {
			if _, match := wb[addr]; match {
				return true
			}
		}
	}
	return false
}

func activityBucket(now time.Time, c *providerCandidate) string {
	if c.online {
		return "live"
	}
	latest := c.lastHeartbeatAt
	if c.lastServedAt.After(latest) {
		latest = c.lastServedAt
	}
	if c.lastTokenUsedAt.After(latest) {
		latest = c.lastTokenUsedAt
	}
	if latest.IsZero() {
		return "registered"
	}
	age := now.Sub(latest)
	switch {
	case age <= time.Hour:
		return "<1h"
	case age <= 24*time.Hour:
		return "<24h"
	default:
		return ">24h"
	}
}

func parseFlexTime(raw string) (time.Time, bool) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return time.Time{}, false
	}
	layouts := []string{
		time.RFC3339Nano,
		time.RFC3339,
		"2006-01-02 15:04:05.999999999Z07:00",
		"2006-01-02 15:04:05.999999999",
		"2006-01-02 15:04:05",
		"2006-01-02T15:04:05.999999999",
		"2006-01-02T15:04:05",
	}
	for _, layout := range layouts {
		if t, err := time.Parse(layout, s); err == nil {
			return t.UTC(), true
		}
	}
	return time.Time{}, false
}

func round1(v float64) float64 { return math.Round(v*10) / 10 }
func round2(v float64) float64 { return math.Round(v*100) / 100 }
func round4(v float64) float64 { return math.Round(v*10000) / 10000 }
