package payout

import (
	"bytes"
	"context"
	"database/sql"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/rs/zerolog"
)

// blockFirstNonceRead makes the cycle's first nonce read (checkNonceGap,
// before any row) wait until release closes or ctx is cancelled. It
// returns a channel closed once the cycle is parked there.
func blockFirstNonceRead(s *runnerTestSetup, release <-chan struct{}) <-chan struct{} {
	entered := make(chan struct{})
	var once sync.Once
	s.primary.txCountFn = func(ctx context.Context, _ string) (uint64, error) {
		first := false
		once.Do(func() { first = true })
		if !first {
			return 0, nil
		}
		close(entered)
		select {
		case <-release:
			return 0, nil
		case <-ctx.Done():
			return 0, ctx.Err()
		}
	}
	return entered
}

func readHeartbeat(t *testing.T, db *sql.DB) time.Time {
	t.Helper()
	var hb string
	if err := db.QueryRowContext(context.Background(),
		`SELECT heartbeat_at_utc FROM payout_runner_lease WHERE id = 1`).Scan(&hb); err != nil {
		t.Fatalf("read heartbeat: %v", err)
	}
	ts, err := time.Parse(time.RFC3339Nano, hb)
	if err != nil {
		t.Fatalf("parse heartbeat: %v", err)
	}
	return ts
}

// TestRunner_HeartbeatFreshDuringLongCycle: the lease heartbeat must
// keep running while a cycle is in flight. Before #2617 the heartbeat
// shared the cycle's goroutine, so a cycle longer than 3 × run_interval
// let the lease go stale and the §4.6 abandon gate treated the runner
// as inactive.
func TestRunner_HeartbeatFreshDuringLongCycle(t *testing.T) {
	s := setupRunnerForTest(t)
	s.runner.opts.HeartbeatInterval = 10 * time.Millisecond
	stale := time.Now().Add(-time.Hour).UTC()
	if _, err := s.db.Exec(`UPDATE payout_runner_lease SET heartbeat_at_utc = ? WHERE id = 1`,
		formatUTC(stale)); err != nil {
		t.Fatalf("age lease: %v", err)
	}
	release := make(chan struct{})
	entered := blockFirstNonceRead(s, release)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s.runner.Start(ctx)
	defer func() {
		close(release)
		stopCtx, stopCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer stopCancel()
		s.runner.Stop(stopCtx)
	}()
	select {
	case <-entered:
	case <-time.After(5 * time.Second):
		t.Fatal("cycle never reached the nonce read")
	}

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if readHeartbeat(t, s.db).After(stale.Add(30 * time.Minute)) {
			conn, err := s.db.Conn(context.Background())
			if err != nil {
				t.Fatalf("conn: %v", err)
			}
			active, err := IsLeaseActive(context.Background(), conn, testRunInterval)
			_ = conn.Close()
			if err != nil || !active {
				t.Fatalf("IsLeaseActive = %v, %v; want true while the cycle runs", active, err)
			}
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("heartbeat was not written while the cycle was in flight")
}

// TestRunner_CycleStopsWhenLeaseLost: when the heartbeat finds the lease
// taken over mid-cycle, the in-flight cycle is cancelled at once instead
// of running to completion, and no later cycle or row runs.
func TestRunner_CycleStopsWhenLeaseLost(t *testing.T) {
	s := setupRunnerForTest(t)
	s.runner.opts.HeartbeatInterval = 10 * time.Millisecond
	insertPayoutAddress(t, s.db, "p1", s.hotAddr)
	_ = insertReadyRow(t, s.db, "p1", "settle:p1:w1")
	var sends atomic.Int32
	s.primary.sendFn = func(_ context.Context, raw []byte) (string, error) {
		sends.Add(1)
		return TxHash(raw), nil
	}
	s.secondary.sendFn = s.primary.sendFn

	// release is closed only at the end; the cycle can leave the
	// blocked nonce read early only through context cancellation.
	release := make(chan struct{})
	defer close(release)
	entered := blockFirstNonceRead(s, release)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s.runner.Start(ctx)
	select {
	case <-entered:
	case <-time.After(5 * time.Second):
		t.Fatal("cycle never reached the nonce read")
	}
	if _, err := s.db.Exec(`UPDATE payout_runner_lease SET holder_token = 'someone-else' WHERE id = 1`); err != nil {
		t.Fatalf("take over lease: %v", err)
	}

	select {
	case <-s.runner.done:
	case <-time.After(3 * time.Second):
		t.Fatal("runner kept running its cycle after losing the lease")
	}
	if !s.runner.LeaseLost() {
		t.Fatal("LeaseLost() = false after a failed heartbeat")
	}
	if n := sends.Load(); n != 0 {
		t.Fatalf("broadcasts after lease loss = %d, want 0", n)
	}
	if _, err := s.runner.RunOnce(context.Background()); err == nil || !strings.Contains(err.Error(), ErrLeaseLost.Error()) {
		t.Fatalf("RunOnce after lease loss err = %v, want ErrLeaseLost", err)
	}
}

// TestRunner_NoBroadcastOfAbandonedAttempt: an operator abandon that
// commits after the attempt is persisted but before it is broadcast must
// stop the broadcast.
func TestRunner_NoBroadcastOfAbandonedAttempt(t *testing.T) {
	s := setupRunnerForTest(t)
	var logBuf bytes.Buffer
	s.runner.opts.Logger = zerolog.New(&syncWriter{w: &logBuf})
	s.runner.opts.SleepAfterPostCommitLeaseReread = 300 * time.Millisecond
	insertPayoutAddress(t, s.db, "p1", s.hotAddr)
	payoutID := insertReadyRow(t, s.db, "p1", "settle:p1:w1")
	var sends atomic.Int32
	s.primary.sendFn = func(_ context.Context, raw []byte) (string, error) {
		sends.Add(1)
		return TxHash(raw), nil
	}
	s.secondary.sendFn = s.primary.sendFn

	// Abandon the attempt as soon as its signed bytes are committed,
	// inside the post-commit window before the broadcast.
	abandoned := make(chan error, 1)
	go func() {
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			res, err := s.db.Exec(`
UPDATE payout_attempts SET abandoned_at_utc = ?, abandoned_reason = 'test'
 WHERE payout_id = ? AND attempt_seq = 1 AND raw_signed_tx IS NOT NULL
   AND abandoned_at_utc IS NULL`, NowUTC(), payoutID)
			if err != nil {
				abandoned <- err
				return
			}
			if n, _ := res.RowsAffected(); n == 1 {
				abandoned <- nil
				return
			}
			time.Sleep(2 * time.Millisecond)
		}
		abandoned <- context.DeadlineExceeded
	}()

	if _, err := s.runner.RunOnce(boundedContext(t)); err != nil {
		t.Fatalf("RunOnce: %v", err)
	}
	if err := <-abandoned; err != nil {
		t.Fatalf("abandon: %v", err)
	}
	if n := sends.Load(); n != 0 {
		t.Fatalf("broadcasts of an abandoned attempt = %d, want 0", n)
	}
	if !strings.Contains(logBuf.String(), `"payout_broadcast_skipped_abandoned"`) {
		t.Fatalf("missing payout_broadcast_skipped_abandoned event; log:\n%s", logBuf.String())
	}
}

type syncWriter struct {
	mu sync.Mutex
	w  *bytes.Buffer
}

func (s *syncWriter) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.w.Write(p)
}
