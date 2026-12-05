package stats

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"database/sql/driver"
	"encoding/hex"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	statsmetrics "github.com/augstar/macprovider-coordinator/internal/stats/metrics"
	"github.com/augstar/macprovider-coordinator/internal/stats/store"
	"github.com/prometheus/client_golang/prometheus"
	dto "github.com/prometheus/client_model/go"
	"github.com/rs/zerolog"
)

// countingDB is an in-memory database/sql connector that counts every
// query. Routability reads get one row generated at `gen`; every other
// query returns no rows.
type countingDB struct {
	queries atomic.Int64
	gen     time.Time
}

func (d *countingDB) Connect(context.Context) (driver.Conn, error) { return &countingConn{d}, nil }
func (d *countingDB) Driver() driver.Driver                        { return nil }

type countingConn struct{ d *countingDB }

func (c *countingConn) Prepare(string) (driver.Stmt, error) { return nil, driver.ErrSkip }
func (c *countingConn) Close() error                        { return nil }
func (c *countingConn) Begin() (driver.Tx, error)           { return nil, driver.ErrSkip }
func (c *countingConn) QueryContext(_ context.Context, q string, _ []driver.NamedValue) (driver.Rows, error) {
	c.d.queries.Add(1)
	if strings.Contains(q, "stats_routability_current") {
		return &countingRows{gen: c.d.gen, cols: []string{"generated_at", "summary", "models", "providers"}}, nil
	}
	return &countingRows{done: true, cols: []string{"x"}}, nil
}

type countingRows struct {
	gen  time.Time
	cols []string
	done bool
}

func (r *countingRows) Columns() []string { return r.cols }
func (r *countingRows) Close() error      { return nil }
func (r *countingRows) Next(dst []driver.Value) error {
	if r.done {
		return io.EOF
	}
	r.done = true
	dst[0], dst[1], dst[2], dst[3] = r.gen, []byte(`{}`), []byte(`[]`), []byte(`[]`)
	return nil
}

func newCountingMux(t *testing.T) (*Mux, *countingDB, time.Time) {
	t.Helper()
	// Mid-minute so the fixed-window limiter never rolls over mid-test.
	now := time.Unix(1_700_000_010, 0).UTC()
	db := &countingDB{gen: now}
	m := NewMuxWithMetricsAndRateLimit(store.New(sql.OpenDB(db)), CORSConfig{}, "", "", nil, zerolog.Nop(), nil,
		RateLimitConfig{MaxBuckets: 10, IdleTTL: time.Minute})
	m.h.Now = func() time.Time { return now }
	return m, db, now
}

// A request the in-process limiter refuses must not touch the database,
// and a junk Authorization header must neither skip the public bucket
// nor buy a larger one on Auth: None endpoints.
func TestRateLimitedPublicRequestsDoNoDBWork(t *testing.T) {
	for _, path := range []string{"/v1/stats/models", "/v1/stats/routability", "/v1/stats/providers"} {
		for _, auth := range []string{"", "Bearer junk", "Basic Zm9vOmJhcg=="} {
			t.Run(path+"|"+auth, func(t *testing.T) {
				m, db, _ := newCountingMux(t)
				h := m.Handler()
				codes := map[int]int{}
				var refusedQueries int64
				for i := 0; i < 200; i++ {
					req := httptest.NewRequest(http.MethodGet, path, nil)
					req.RemoteAddr = "203.0.113.10:443"
					if auth != "" {
						req.Header.Set("Authorization", auth)
					}
					rec := httptest.NewRecorder()
					before := db.queries.Load()
					h.ServeHTTP(rec, req)
					codes[rec.Code]++
					if rec.Code == http.StatusTooManyRequests {
						refusedQueries += db.queries.Load() - before
						if got := rec.Header().Get("Cache-Control"); got != "no-store" {
							t.Fatalf("429 Cache-Control=%q want no-store", got)
						}
						if got := rec.Header().Get("Retry-After"); got != "60" {
							t.Fatalf("429 Retry-After=%q want 60", got)
						}
					}
				}
				if codes[http.StatusTooManyRequests] != 140 {
					t.Fatalf("codes=%v want exactly 140 x 429 (60/min public bucket)", codes)
				}
				if refusedQueries != 0 {
					t.Fatalf("rate-limited requests ran %d DB queries, want 0", refusedQueries)
				}
			})
		}
	}
}

// A partner key that already spent its window is refused before the
// partner_keys lookup.
func TestExhaustedPartnerKeyRefusedBeforeLookup(t *testing.T) {
	m, db, now := newCountingMux(t)
	const token = "mpk_exhausted_partner_token"
	sum := sha256.Sum256([]byte(token))
	key := "partner|" + hex.EncodeToString(sum[:]) + "|leaderboard"
	for i := 0; i < 2; i++ {
		if !m.partnerLimit.allow(key, now, 2) {
			t.Fatalf("seed allow %d refused", i)
		}
	}
	req := httptest.NewRequest(http.MethodGet, "/v1/stats/leaderboard", nil)
	req.RemoteAddr = "203.0.113.10:443"
	req.Header.Set("Authorization", "Bearer "+token)
	rec := httptest.NewRecorder()
	m.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusTooManyRequests {
		t.Fatalf("status=%d want 429 body=%s", rec.Code, rec.Body.String())
	}
	if got := db.queries.Load(); got != 0 {
		t.Fatalf("exhausted partner key ran %d DB queries, want 0", got)
	}
	if got := m.h.Store.LookupHashCountForTest(); got != 0 {
		t.Fatalf("partner_keys lookups=%d want 0", got)
	}
	if got := rec.Header().Get("Cache-Control"); got != "no-store" {
		t.Fatalf("Cache-Control=%q want no-store", got)
	}
	if got := m.AuthFailureCountForTest("203.0.113.10", "leaderboard", now); got != 0 {
		t.Fatalf("auth-failure bucket=%d want 0 (refused before reservation)", got)
	}
}

// An unknown bearer never matches a partner bucket, so it still goes
// through the auth-failure tier (which caps lookups before the DB).
func TestUnknownBearerStillUsesAuthFailureTier(t *testing.T) {
	m, db, _ := newCountingMux(t)
	h := m.Handler()
	codes := map[int]int{}
	var refusedQueries int64
	for i := 0; i < 350; i++ {
		req := httptest.NewRequest(http.MethodGet, "/v1/stats/leaderboard", nil)
		req.RemoteAddr = "203.0.113.10:443"
		req.Header.Set("Authorization", "Bearer mpk_junk")
		rec := httptest.NewRecorder()
		before := db.queries.Load()
		h.ServeHTTP(rec, req)
		codes[rec.Code]++
		if rec.Code == http.StatusTooManyRequests {
			refusedQueries += db.queries.Load() - before
		}
	}
	if codes[http.StatusUnauthorized] != 300 || codes[http.StatusTooManyRequests] != 50 {
		t.Fatalf("codes=%v want 300 x 401 + 50 x 429", codes)
	}
	if refusedQueries != 0 {
		t.Fatalf("rate-limited requests ran %d DB queries, want 0", refusedQueries)
	}
	if got := m.partnerLimit.sizeForTest(); got != 0 {
		t.Fatalf("partner buckets=%d want 0 for unknown bearer", got)
	}
}

// Every error status leaves the response uncacheable; success keeps the
// endpoint's public cache row.
func TestErrorResponsesAreNoStoreSuccessUnchanged(t *testing.T) {
	for _, path := range []string{
		"/v1/stats/overview", "/v1/stats/routability", "/v1/stats/models", "/v1/stats/providers",
		"/v1/stats/leaderboard", "/v1/stats/provider/p1", "/v1/stats/health", "/v1/stats/nope",
	} {
		for _, status := range []int{400, 401, 403, 404, 405, 429, 500, 503} {
			req := httptest.NewRequest(http.MethodGet, path, nil)
			rec := httptest.NewRecorder()
			writeError(rec, req, status, codeInternal, "x", time.Unix(1_700_000_000, 0).UTC(), errorRetry(30))
			cc := rec.Header().Get("Cache-Control")
			if cc != "no-store" || strings.Contains(cc, "public") {
				t.Fatalf("%s %d Cache-Control=%q want no-store", path, status, cc)
			}
		}
	}

	m, _, _ := newCountingMux(t)
	h := m.Handler()
	for _, path := range []string{"/v1/stats/routability", "/v1/stats/models", "/v1/stats/providers"} {
		req := httptest.NewRequest(http.MethodGet, path, nil)
		req.RemoteAddr = "203.0.113.20:443"
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s status=%d want 200 body=%s", path, rec.Code, rec.Body.String())
		}
		if got := rec.Header().Get("Cache-Control"); got != "public, max-age=30, s-maxage=30, stale-while-revalidate=60" {
			t.Fatalf("%s success Cache-Control=%q changed", path, got)
		}
		if got := rec.Header().Get("Vary"); got != "Accept-Encoding, Origin" {
			t.Fatalf("%s success Vary=%q changed", path, got)
		}
	}
}

// A stale 503 still refunds its success-bucket slot now that the probe
// runs after the debit.
func TestStaleProbeAfterDebitRefundsSlot(t *testing.T) {
	m, db, now := newCountingMux(t)
	db.gen = now.Add(-10 * time.Minute)
	h := m.Handler()
	for i := 0; i < 3; i++ {
		req := httptest.NewRequest(http.MethodGet, "/v1/stats/models", nil)
		req.RemoteAddr = "203.0.113.30:443"
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusServiceUnavailable {
			t.Fatalf("status=%d want 503", rec.Code)
		}
		if got := rec.Header().Get("Cache-Control"); got != "no-store" {
			t.Fatalf("503 Cache-Control=%q want no-store", got)
		}
		if got := rec.Header().Get("Retry-After"); got != "30" {
			t.Fatalf("503 Retry-After=%q want 30", got)
		}
	}
	if got := m.publicLimit.CountForTest("public|203.0.113.30|models", now); got != 0 {
		t.Fatalf("public bucket=%d want 0 after stale 503s", got)
	}
}

// The early partner 429 (spent window, refused before the key lookup)
// is labeled and shaped like the post-auth partner 429: tier="partner",
// a PartnerKeyRequestTotal increment, and Vary on Authorization.
func TestEarlyPartner429LabeledPartner(t *testing.T) {
	now := time.Unix(1_700_000_010, 0).UTC()
	reg := prometheus.NewRegistry()
	met := statsmetrics.New(reg)
	m := NewMuxWithMetricsAndRateLimit(store.New(sql.OpenDB(&countingDB{gen: now})), CORSConfig{}, "", "", nil, zerolog.Nop(), met,
		RateLimitConfig{MaxBuckets: 10, IdleTTL: time.Minute})
	m.h.Now = func() time.Time { return now }

	const token = "mpk_exhausted_partner_token"
	const keyID = int64(42)
	sum := sha256.Sum256([]byte(token))
	key := "partner|" + hex.EncodeToString(sum[:]) + "|leaderboard"
	for i := 0; i < 2; i++ {
		if !m.partnerLimit.allowOwned(key, now, 2, keyID) {
			t.Fatalf("seed allow %d refused", i)
		}
	}
	req := httptest.NewRequest(http.MethodGet, "/v1/stats/leaderboard", nil)
	req.RemoteAddr = "203.0.113.10:443"
	req.Header.Set("Authorization", "Bearer "+token)
	rec := httptest.NewRecorder()
	m.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusTooManyRequests {
		t.Fatalf("status=%d want 429", rec.Code)
	}
	if got := rec.Header().Get("Vary"); !strings.Contains(got, "Authorization") {
		t.Fatalf("Vary=%q want Authorization", got)
	}
	counter := func(c prometheus.Counter) float64 {
		var out dto.Metric
		if err := c.Write(&out); err != nil {
			t.Fatal(err)
		}
		return out.GetCounter().GetValue()
	}
	if got := counter(met.RequestTotal.WithLabelValues("leaderboard", "429", "partner")); got != 1 {
		t.Fatalf(`RequestTotal{tier="partner",status="429"}=%v want 1`, got)
	}
	if got := counter(met.RequestTotal.WithLabelValues("leaderboard", "429", "public")); got != 0 {
		t.Fatalf(`RequestTotal{tier="public",status="429"}=%v want 0`, got)
	}
	if got := counter(met.PartnerKeyRequestTotal.WithLabelValues("42")); got != 1 {
		t.Fatalf("PartnerKeyRequestTotal{42}=%v want 1", got)
	}
	if got := counter(met.RateLimitExceededTotal.WithLabelValues("partner", "leaderboard")); got != 1 {
		t.Fatalf(`RateLimitExceededTotal{tier="partner"}=%v want 1`, got)
	}
}
