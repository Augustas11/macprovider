package stats

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/netip"
	"strconv"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/stats/metrics"
	"github.com/augstar/macprovider-coordinator/internal/stats/store"
	"github.com/rs/zerolog"
)

// Mux is the SPEC-017 §7.1 mux. Exposes
// /v1/stats/{overview,leaderboard,health,routability,models,providers}.
//
// SPEC §4.3 auth scoping (round-3 ARCH C1 fix):
//
//	/overview      — Auth: None (Authorization IGNORED).
//	/leaderboard   — Auth: optional Bearer <partner_key>;
//	                 §5.4.3 7-row decision table applies.
//	/health        — Auth: None.
//	/routability   — Auth: None.
//	/models        — Auth: None.
//	/providers     — Auth: None.
//
// Only `/v1/stats/leaderboard` runs the auth-failure tier and
// the §5.4.3 dispatcher. `/overview` and `/health` get a
// synthesized public authResult so they emit public-tier CORS
// + Vary regardless of what the request Authorization header
// looks like.
type Mux struct {
	h              *Handler
	logger         zerolog.Logger
	authFailLimit  *limiter
	publicLimit    *limiter
	partnerLimit   *limiter
	preflightLimit *limiter
	trustedCIDRs   []netip.Prefix
	metrics        *metrics.Metrics // optional; nil → no metric emit
	preflightRPM   int
}

const authFailureMinLatency = 5 * time.Millisecond

type RateLimitConfig struct {
	MaxBuckets   int
	IdleTTL      time.Duration
	PreflightRPM int
}

func NewMux(reader *store.Store, cors CORSConfig, backfillMode, partialSince string, trustedProxies []string, logger zerolog.Logger) *Mux {
	return NewMuxWithMetrics(reader, cors, backfillMode, partialSince, trustedProxies, logger, nil)
}

// NewMuxWithMetrics is the Step 4.C constructor that accepts an
// optional metrics handle. Tests that don't need metric assertions
// can call NewMux for the nil-metrics behavior; production wires
// the coordinator-owned Metrics from main.go.
func NewMuxWithMetrics(reader *store.Store, cors CORSConfig, backfillMode, partialSince string, trustedProxies []string, logger zerolog.Logger, m *metrics.Metrics) *Mux {
	return NewMuxWithMetricsAndRateLimit(reader, cors, backfillMode, partialSince, trustedProxies, logger, m, RateLimitConfig{})
}

func NewMuxWithMetricsAndRateLimit(reader *store.Store, cors CORSConfig, backfillMode, partialSince string, trustedProxies []string, logger zerolog.Logger, m *metrics.Metrics, rl RateLimitConfig) *Mux {
	if rl.MaxBuckets <= 0 {
		rl.MaxBuckets = 100000
	}
	if rl.IdleTTL <= 0 {
		rl.IdleTTL = 15 * time.Minute
	}
	if rl.PreflightRPM <= 0 {
		rl.PreflightRPM = 10
	}
	prefixes, err := parseTrustedProxies(trustedProxies)
	if err != nil {
		logger.Error().Err(err).Msg("invalid stats trusted_proxies; no proxy headers will be trusted")
	}
	return &Mux{
		h: &Handler{
			Store:        reader,
			CORS:         cors,
			BackfillMode: backfillMode,
			PartialSince: partialSince,
			Logger:       logger,
		},
		logger:         logger,
		authFailLimit:  newLimiterWithBounds(rl.MaxBuckets, rl.IdleTTL),
		publicLimit:    newLimiterWithBounds(rl.MaxBuckets, rl.IdleTTL),
		partnerLimit:   newLimiterWithBounds(rl.MaxBuckets, rl.IdleTTL),
		preflightLimit: newLimiterWithBounds(rl.MaxBuckets, rl.IdleTTL),
		trustedCIDRs:   prefixes,
		metrics:        m,
		preflightRPM:   rl.PreflightRPM,
	}
}

// WithIntake enables GET /v1/stats/intake for the listed partner key ids
// (SPEC-017 v0.2.1 §5.2b.7). An empty list refuses every key.
func (m *Mux) WithIntake(enabled bool, readerKeyIDs []int64) *Mux {
	m.h.IntakeEnabled = enabled
	m.h.IntakeReaderKeyIDs = make(map[int64]struct{}, len(readerKeyIDs))
	for _, id := range readerKeyIDs {
		if id > 0 {
			m.h.IntakeReaderKeyIDs[id] = struct{}{}
		}
	}
	return m
}

// GenesisLeaderboardFunc returns the canonical Season 1 Genesis leaderboard
// payload and its generation timestamp (SPEC-017 v0.2.5 §11a).
type GenesisLeaderboardFunc func(ctx context.Context) (any, time.Time, error)

// WithGenesisLeaderboard mounts GET /v1/stats/genesis-leaderboard inside the
// SPEC-017 stats mux (inheriting recover, CORS, trusted-proxy client IP,
// per-endpoint rate limiting, ETag, and no-store error handling).
func (m *Mux) WithGenesisLeaderboard(fn GenesisLeaderboardFunc) *Mux {
	m.h.GenesisLeaderboard = fn
	return m
}

func (m *Mux) Handler() http.Handler {
	inner := http.HandlerFunc(m.dispatch)
	with := http.Handler(inner)
	with = accessLogMiddleware(m.logger, m.metrics)(with)
	with = recoverMiddleware(m.logger)(with)
	with = redactionContextMiddleware(with)
	return with
}

func (m *Mux) now() time.Time {
	if m != nil && m.h != nil {
		return m.h.nowFn()
	}
	return time.Now().UTC()
}

func (m *Mux) dispatch(w http.ResponseWriter, r *http.Request) {
	now := m.now()

	// SPEC-017 §5.2b.7: a disabled intake endpoint does not exist for any
	// method — OPTIONS included — so the check precedes the preflight
	// branch and no CORS decision is ever made for it.
	if !m.h.IntakeEnabled && trimEndpointFromPath(r.URL.Path) == "intake" {
		writeError(w, r, http.StatusNotFound, codeBadRequest, "unknown endpoint", now, nil)
		return
	}
	if m.h.GenesisLeaderboard == nil && trimEndpointFromPath(r.URL.Path) == "genesis-leaderboard" {
		writeError(w, r, http.StatusNotFound, codeBadRequest, "unknown endpoint", now, nil)
		return
	}

	// SPEC-017 §5.2b: the intake surface never takes part in CORS — an
	// OPTIONS request is not a preflight it can answer, so it is refused
	// as an unsupported method with no Access-Control-* header at all.
	if r.Method == http.MethodOptions && trimEndpointFromPath(r.URL.Path) == "intake" {
		w.Header().Set("Allow", "GET, HEAD")
		writeError(w, r, http.StatusMethodNotAllowed, codeMethodNotAllowed, "method not allowed", now, nil)
		return
	}

	if r.Method == http.MethodOptions {
		ip := clientIP(r, m.trustedCIDRs)
		endpoint := trimEndpointFromPath(r.URL.Path)
		if endpoint == "" {
			endpoint = "unknown"
		}
		if !m.preflightLimit.allow("preflight|"+ip+"|"+endpoint, now, m.preflightRPM) {
			retry := 60
			writeError(w, r, http.StatusTooManyRequests, codeRateLimited, "rate limited", now, &retry)
			return
		}
		servePreflight(w, r, m.h.Store, m.h.CORS)
		return
	}

	endpoint := trimEndpointFromPath(r.URL.Path)
	if endpoint == "" {
		writeError(w, r, http.StatusNotFound, codeBadRequest, "unknown endpoint", now, nil)
		return
	}

	switch r.Method {
	case http.MethodGet, http.MethodHead:
	default:
		if endpoint == "intake" {
			w.Header().Set("Allow", "GET, HEAD")
		} else {
			w.Header().Set("Allow", "GET, HEAD, OPTIONS")
		}
		writeError(w, r, http.StatusMethodNotAllowed, codeMethodNotAllowed, "method not allowed", now, nil)
		return
	}

	ip := clientIP(r, m.trustedCIDRs)

	// Round-3 ARCH C1 fix: only /leaderboard and /provider run the
	// auth-failure tier + §5.4.3 dispatcher. Public endpoints are
	// §4.3 `Auth: None`; Authorization is ignored.
	var ar authResult
	partnerBucketKey := ""
	if endpoint == "leaderboard" || endpoint == "provider" || endpoint == "intake" {
		authStarted := time.Now()
		// Partner success bucket, checked BEFORE the key lookup so
		// a key that already spent its window is refused without a
		// database query. The bucket is keyed by the bearer's
		// sha256, which maps 1:1 to a partner_keys row; only a
		// successful partner auth ever creates the bucket, so an
		// unknown bearer never matches here and still runs the
		// auth-failure tier below.
		if tok, ok := bearerFromContext(r.Context()); ok && tok != "" {
			sum := sha256.Sum256([]byte(tok))
			partnerBucketKey = "partner|" + hex.EncodeToString(sum[:]) + "|" + endpoint
			if spent, keyID := m.partnerLimit.exhausted(partnerBucketKey, now); spent {
				// Label and shape this 429 like the post-auth
				// partner 429: tier="partner" plus
				// PartnerKeyRequestTotal via obs, and the partner
				// Vary row (Authorization) via the projection.
				if obs := requestObsFromContext(r.Context()); obs != nil {
					obs.PartnerKeyID = keyID
				}
				r = r.WithContext(withPartnerProjectionContext(r.Context()))
				retry := 60
				writeError(w, r, http.StatusTooManyRequests, codeRateLimited, "rate limited", now, &retry)
				return
			}
		}

		// Layer 4 — auth-failure tier (Authorization-present
		// only). Round-3 CODE H1: only schedule the refund
		// AFTER allow returns true.
		authHeaderPresent := authPresentFromContext(r.Context())
		reservedKey := ""
		// SPEC-017 §5.2b: intake has no anonymous tier, so a key-less
		// intake request debits the auth-failure bucket exactly like a
		// bad key — the private surface is never an unmetered 401 path.
		if authHeaderPresent || endpoint == "intake" {
			reservedKey = "authfail|" + ip + "|" + endpoint
			if !m.authFailLimit.allow(reservedKey, now, 300) {
				retry := 60
				// Round-2 ARCH M1 reversion: the locked Step 4.C
				// metric contract pins `tier` to the closed set
				// `{public, partner}` (BUILD §2 Step 4.C). The
				// earlier `tier="auth_failure"` write was a
				// contract violation. Auth-failure 429s remain
				// labeled `tier="public"`; operators differentiate
				// them via the `stats_rate_limit_exceeded_total`
				// curve at `endpoint="leaderboard"` (only path
				// that runs the auth-failure tier per §4.3)
				// versus 429s on /overview + /health which can
				// only fire from the public 60 rpm limiter.
				writeError(w, r, http.StatusTooManyRequests, codeRateLimited, "rate limited", now, &retry)
				return
			}
		}

		// Layer 5 — auth dispatcher.
		var err error
		ar, err = dispatchAuth(r.Context(), m.h.Store, r)
		if err != nil {
			// Refund whatever slot was reserved (keyless intake reserves
			// one too), mirroring the reservation and success-path guards.
			if reservedKey != "" {
				m.authFailLimit.refund(reservedKey, now)
			}
			writeError(w, r, http.StatusInternalServerError, codeInternal, "auth dispatch failed", now, nil)
			return
		}
		if ar.statusCode == http.StatusUnauthorized {
			padAuthFailureLatency(authStarted)
			// Rejected keyed — omit ACAO per §5.7 rows 3/5/6/7.
			w.Header().Set("Vary", varyForPublic())
			writeError(w, r, http.StatusUnauthorized, codeUnauthorized, "unauthorized", now, nil)
			return
		}
		// SPEC-017 §5.2b.7: intake has no public projection. A request
		// without a partner key, with an unlisted key, or with a
		// provider-bound key is refused here — before the public rate
		// tier (never consulted for this endpoint), with one 401 shape,
		// padded like the no-row / revoked / rejected-origin paths above
		// so no refusal confirms that a key exists (§5.4.3 rule 4), and
		// KEEPING the auth-failure slot: every intake 401 debits it.
		if endpoint == "intake" && (ar.projection != "partner" || !m.h.intakeReaderAllowed(ar)) {
			padAuthFailureLatency(authStarted)
			w.Header().Set("Vary", varyForPublic())
			writeError(w, r, http.StatusUnauthorized, codeUnauthorized, "unauthorized", now, nil)
			return
		}
		// Auth succeeded — release the auth-failure slot before
		// any subsequent error path can keep the reservation
		// against a valid partner key.
		if reservedKey != "" {
			m.authFailLimit.refund(reservedKey, now)
		}
		// Round-3 CODE H2: tag the request context with the
		// projection so writeError picks the partner Cache-
		// Control / Vary row for post-auth errors.
		if ar.projection == "partner" {
			ctx := withPartnerProjectionContext(r.Context())
			r = r.WithContext(ctx)
			// Round-2 CODE H1 fix: write the matched id into the
			// mutable requestObs pointer; the outer access-log
			// middleware reads it via partnerKeyIDFromContext.
			// (See auth.go for the pointer-in-context rationale.)
			if ar.matchedKey != nil {
				if obs := requestObsFromContext(r.Context()); obs != nil {
					obs.PartnerKeyID = ar.matchedKey.ID
				}
			}
		}
	} else {
		// Public endpoints: synthesize a public authResult
		// with normalized Origin for CORS reflection. The
		// Authorization header (if any) is IGNORED.
		norm, valid := NormalizeOrigin(r.Header.Get("Origin"))
		ar = authResult{
			projection:    "public",
			statusCode:    0,
			originPresent: valid,
			originValue:   norm,
			bearerPresent: false,
		}
	}

	// Layer 6 — post-auth success bucket. Round-3 CODE H1 fix:
	// only schedule the refund AFTER allow returned true; a
	// rejected bucket call must NOT decrement the existing
	// count on the 429 path.
	rec := &statusRecorder{ResponseWriter: w}
	var allowed bool
	var refundKey string
	var refundLimiter *limiter
	switch ar.projection {
	case "partner":
		limit := 600
		if ar.matchedKey != nil && ar.matchedKey.RateLimitRPM > 0 {
			limit = ar.matchedKey.RateLimitRPM
		}
		key := partnerBucketKey
		if key == "" {
			key = "partner|" + strconv.FormatInt(ar.matchedKey.ID, 10) + "|" + endpoint
		}
		var keyID int64
		if ar.matchedKey != nil {
			keyID = ar.matchedKey.ID
		}
		allowed = m.partnerLimit.allowOwned(key, now, limit, keyID)
		if allowed {
			refundKey = key
			refundLimiter = m.partnerLimit
		}
	default:
		key := "public|" + ip + "|" + endpoint
		allowed = m.publicLimit.allow(key, now, 60)
		if allowed {
			refundKey = key
			refundLimiter = m.publicLimit
		}
	}
	if !allowed {
		retry := 60
		writeError(w, r, http.StatusTooManyRequests, codeRateLimited, "rate limited", now, &retry)
		return
	}
	defer func() {
		// Refund the success-bucket slot if the handler did
		// NOT return a 2xx (and not 304). 503 stale, 500
		// internal, 400 bad-request from inside the handler
		// must not count against the success bucket. Round-4
		// SECURITY M1 fix: `rec.status == 0` also means the
		// handler panicked before writing a status — the
		// outer recover middleware will emit a 500, so this
		// path is non-success and the slot MUST be refunded.
		if rec.status == 0 {
			refundLimiter.refund(refundKey, now)
			return
		}
		if (rec.status < 200 || rec.status >= 300) && rec.status != http.StatusNotModified {
			refundLimiter.refund(refundKey, now)
		}
	}()

	// Freshness probes run AFTER the success-bucket debit so a
	// request the bucket refuses never touches the database. A
	// stale 503 or probe 500 is non-2xx, so the deferred refund
	// above returns the slot: stale responses still never count
	// against the success bucket.
	if endpoint == "overview" {
		if stale, snapshotGen, perr := m.h.overviewStaleProbe(r.Context(), now); perr != nil {
			writeError(rec, r, http.StatusInternalServerError, codeInternal, "overview probe failed", now, nil)
			return
		} else if stale {
			retry := 30
			writeError(rec, r, http.StatusServiceUnavailable, codeStatsStale, "overview is stale", snapshotGen, &retry)
			return
		}
	}
	if endpoint == "routability" || endpoint == "models" || endpoint == "providers" {
		if stale, snapshotGen, perr := m.h.routabilityStaleProbe(r.Context(), now); perr != nil {
			writeError(rec, r, http.StatusInternalServerError, codeInternal, "routability probe failed", now, nil)
			return
		} else if stale {
			if snapshotGen.IsZero() {
				snapshotGen = now
			}
			retry := 30
			writeError(rec, r, http.StatusServiceUnavailable, codeStatsStale, "routability is stale", snapshotGen, &retry)
			return
		}
	}

	// Layer 7 — handler.
	switch endpoint {
	case "overview":
		m.h.handleOverview(rec, r, ar)
	case "leaderboard":
		m.h.handleLeaderboard(rec, r, ar)
	case "provider":
		m.h.handleProvider(rec, r, ar)
	case "health":
		m.h.handleHealth(rec, r, ar)
	case "routability":
		m.h.handleRoutability(rec, r, ar)
	case "models":
		m.h.handleModels(rec, r, ar)
	case "providers":
		m.h.handleProviders(rec, r, ar)
	case "intake":
		m.h.handleIntake(rec, r, ar)
	case "genesis-leaderboard":
		m.h.handleGenesisLeaderboard(rec, r, ar)
	}
}

func padAuthFailureLatency(started time.Time) {
	if remaining := authFailureMinLatency - time.Since(started); remaining > 0 {
		time.Sleep(remaining)
	}
}

// statusRecorder wraps an http.ResponseWriter and remembers
// the status code so the mux can refund the post-auth bucket
// on non-2xx responses.
type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (s *statusRecorder) WriteHeader(code int) {
	if s.status == 0 {
		s.status = code
	}
	s.ResponseWriter.WriteHeader(code)
}

func (s *statusRecorder) Write(b []byte) (int, error) {
	if s.status == 0 {
		s.status = http.StatusOK
	}
	return s.ResponseWriter.Write(b)
}

// AuthFailureCountForTest returns the auth-failure tier
// bucket count for (ip, endpoint) at `now`. Exported only
// for round-7 CODE M coverage of the reserve-then-refund
// invariant. Production MUST NOT call this.
func (m *Mux) AuthFailureCountForTest(ip, endpoint string, now time.Time) int {
	return m.authFailLimit.CountForTest("authfail|"+ip+"|"+endpoint, now)
}
