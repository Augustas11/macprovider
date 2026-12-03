package payout

import (
	"context"
	"encoding/hex"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// The production database pool has one connection. These tests drive each
// payout path to its end on such a pool. The RPC and claimer mocks fail the
// test if the connection is held across a call (requireFreePool).

const singleConnProvider = "0x000000000000000000000000000000000000dEaD"

// confirmEverything makes both RPCs accept every broadcast and report every
// transaction as deeply confirmed: cancelHash as a 1-wei self-transfer, any
// other hash as the USDC payout. Every broadcast must already be committed.
func confirmEverything(t *testing.T, s *runnerTestSetup, cancelHash string) {
	t.Helper()
	hot := strings.ToLower(s.hotAddr)
	usdc := strings.ToLower(USDCContractAddressBase)
	hotTopic, _ := PadAddressTopic(s.hotAddr)
	toTopic, _ := PadAddressTopic(singleConnProvider)
	calldata, err := USDCTransferCalldata(singleConnProvider, 900_000)
	if err != nil {
		t.Fatalf("calldata: %v", err)
	}
	for _, rpc := range []*mockRPCClient{s.primary, s.secondary} {
		rpc.blockNumFn = func(context.Context) (uint64, error) { return 200, nil }
		rpc.sendFn = func(ctx context.Context, raw []byte) (string, error) {
			var committed int
			if err := s.db.QueryRowContext(ctx,
				`SELECT COUNT(*) FROM payout_attempts WHERE raw_signed_tx = ?`, raw,
			).Scan(&committed); err != nil || committed != 1 {
				t.Errorf("broadcast before its attempt was committed: rows=%d err=%v", committed, err)
			}
			return TxHash(raw), nil
		}
		rpc.receiptFn = func(_ context.Context, h string) (*Receipt, error) {
			if h == cancelHash {
				return &Receipt{TxHash: h, BlockNumber: 100, Status: 1, From: hot, To: hot, GasUsed: 21_000}, nil
			}
			return &Receipt{
				TxHash: h, BlockNumber: 100, Status: 1, From: hot, To: usdc, GasUsed: 65_000,
				Logs: []ReceiptLog{{
					Address: usdc,
					Topics: []string{
						"0x" + hex.EncodeToString(transferEventTopic),
						"0x" + hex.EncodeToString(hotTopic),
						"0x" + hex.EncodeToString(toTopic),
					},
					Data: bigEndian32(900_000),
				}},
			}, nil
		}
		rpc.txByHashFn = func(_ context.Context, h string) (*Transaction, error) {
			if h == cancelHash {
				return &Transaction{Hash: h, From: hot, To: hot, Value: "0x1", ChainID: BaseMainnetChainID}, nil
			}
			return &Transaction{Hash: h, From: hot, To: usdc, Input: calldata, ChainID: BaseMainnetChainID}, nil
		}
	}
}

// seedSignedAttempt inserts attempt 1 with signed bytes at nonce 50, away
// from the nonce cursor. It returns the transaction hash.
func seedSignedAttempt(t *testing.T, s *runnerTestSetup, payoutID int64, broadcast, cancel bool) string {
	t.Helper()
	raw := []byte{0x02, 0xca, 0xfe}
	to, amount, isCancel := strings.ToLower(singleConnProvider), 900_000, 0
	if cancel {
		to, amount, isCancel = strings.ToLower(s.hotAddr), 1, 1
	}
	var broadcastAt any
	if broadcast {
		broadcastAt = NowUTC()
	}
	if _, err := s.db.ExecContext(context.Background(), `
INSERT INTO payout_attempts
  (payout_id, attempt_seq, chain, from_address, to_address,
   amount_base_units, nonce, raw_signed_tx, tx_hash,
   broadcast_at_utc, is_cancel_self_transfer, updated_at_utc)
VALUES (?, 1, 'base-mainnet', ?, ?, ?, 50, ?, ?, ?, ?, ?)`,
		payoutID, strings.ToLower(s.hotAddr), to, amount, raw, TxHash(raw),
		broadcastAt, isCancel, NowUTC(),
	); err != nil {
		t.Fatalf("seed attempt: %v", err)
	}
	return TxHash(raw)
}

func TestRunner_SingleConnection_EveryPathPaysOut(t *testing.T) {
	for _, tc := range []struct {
		name                               string
		seed, broadcast, cancel, confirmed bool
		// wantPaidSeq is the attempt that pays the provider.
		wantPaidSeq int
	}{
		{name: "fresh payout", wantPaidSeq: 1},
		{name: "signed but not broadcast", seed: true, wantPaidSeq: 1},
		{name: "broadcast in an earlier cycle", seed: true, broadcast: true, wantPaidSeq: 1},
		{name: "confirmed but not claimed", seed: true, broadcast: true, confirmed: true, wantPaidSeq: 1},
		{name: "broadcast cancel then fresh payout", seed: true, broadcast: true, cancel: true, wantPaidSeq: 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := setupRunnerForTest(t)
			insertPayoutAddress(t, s.db, "p1", s.hotAddr)
			payoutID := insertReadyRow(t, s.db, "p1", "settle:p1:w1")
			cancelHash := ""
			if tc.seed {
				hash := seedSignedAttempt(t, s, payoutID, tc.broadcast, tc.cancel)
				if tc.cancel {
					cancelHash = hash
				}
			}
			if tc.confirmed {
				if _, err := s.db.ExecContext(context.Background(),
					`UPDATE payout_attempts SET confirmed_at_utc = ?, block_number = 100 WHERE payout_id = ?`,
					NowUTC(), payoutID); err != nil {
					t.Fatalf("confirm attempt: %v", err)
				}
			}
			confirmEverything(t, s, cancelHash)

			if _, err := s.runner.RunOnce(boundedContext(t)); err != nil {
				t.Fatalf("RunOnce: %v", err)
			}

			if len(s.claimer.calls) != 1 {
				t.Fatalf("claim calls = %d, want 1", len(s.claimer.calls))
			}
			var done int
			if err := s.db.QueryRowContext(context.Background(), `
SELECT COUNT(*) FROM payout_attempts
 WHERE payout_id = ? AND attempt_seq = ? AND is_cancel_self_transfer = 0
   AND broadcast_at_utc IS NOT NULL AND confirmed_at_utc IS NOT NULL`,
				payoutID, tc.wantPaidSeq).Scan(&done); err != nil {
				t.Fatalf("query attempt: %v", err)
			}
			if done != 1 {
				t.Errorf("attempt %d is not stamped as broadcast and confirmed", tc.wantPaidSeq)
			}
		})
	}
}

// A signed cancel that was never broadcast is sent and stamped. It blocks a
// fresh payout for the cycle.
func TestRunner_SingleConnection_RebroadcastsCancel(t *testing.T) {
	s := setupRunnerForTest(t)
	insertPayoutAddress(t, s.db, "p1", s.hotAddr)
	payoutID := insertReadyRow(t, s.db, "p1", "settle:p1:w1")
	confirmEverything(t, s, seedSignedAttempt(t, s, payoutID, false, true))

	if _, err := s.runner.RunOnce(boundedContext(t)); err != nil {
		t.Fatalf("RunOnce: %v", err)
	}
	var attempts, stamped int
	if err := s.db.QueryRowContext(context.Background(),
		`SELECT COUNT(*), COUNT(broadcast_at_utc) FROM payout_attempts WHERE payout_id = ?`, payoutID,
	).Scan(&attempts, &stamped); err != nil {
		t.Fatalf("query attempts: %v", err)
	}
	if attempts != 1 || stamped != 1 {
		t.Errorf("attempts=%d stamped=%d, want 1 and 1", attempts, stamped)
	}
}

// The lease is read again after COMMIT. If another holder took it while the
// transaction was being signed, the runner must not broadcast.
func TestRunner_LeaseLostAtCommit_DoesNotBroadcast(t *testing.T) {
	s := setupRunnerForTest(t)
	insertPayoutAddress(t, s.db, "p1", s.hotAddr)
	insertReadyRow(t, s.db, "p1", "settle:p1:w1")
	if _, err := s.db.ExecContext(context.Background(), `
CREATE TRIGGER steal_lease AFTER UPDATE OF raw_signed_tx ON payout_attempts
BEGIN
  UPDATE payout_runner_lease SET holder_token = 'another-holder' WHERE id = 1;
END`); err != nil {
		t.Fatalf("create trigger: %v", err)
	}
	sent := false
	s.primary.sendFn = func(context.Context, []byte) (string, error) { sent = true; return "0x", nil }
	s.secondary.sendFn = s.primary.sendFn

	_, err := s.runner.RunOnce(boundedContext(t))
	if !errors.Is(err, ErrLeaseLost) {
		t.Errorf("RunOnce err = %v, want ErrLeaseLost", err)
	}
	if sent {
		t.Error("broadcast after the lease was lost")
	}
	var signed int
	if err := s.db.QueryRowContext(context.Background(),
		`SELECT COUNT(*) FROM payout_attempts WHERE raw_signed_tx IS NOT NULL`).Scan(&signed); err != nil || signed != 1 {
		t.Errorf("committed signed attempts = %d err=%v, want 1", signed, err)
	}
}

func TestAbandon_CancelBroadcastIsStamped(t *testing.T) {
	svc, _, _ := setupAbandonService(t)
	pid := insertReadyRow(t, svc.DB, "p1", "settle:p1:1")
	if _, err := svc.DB.ExecContext(context.Background(), `
INSERT INTO payout_attempts
  (payout_id, attempt_seq, chain, from_address, to_address,
   amount_base_units, nonce, is_cancel_self_transfer, updated_at_utc)
VALUES (?, 1, 'base-mainnet', ?, '0xto', 100, 1, 0, ?)`,
		pid, strings.ToLower(svc.Security.HotWalletAddress), NowUTC()); err != nil {
		t.Fatalf("seed attempt: %v", err)
	}

	body := `{"payout_id":` + intString(pid) + `,"attempt_seq":1,"confirm":true,"reason":"test","broadcast_cancel_self_transfer":true,"tip_multiplier":1}`
	req := httptest.NewRequest("POST", "/admin/payout/abandon-attempt", strings.NewReader(body)).WithContext(boundedContext(t))
	req.Header.Set("Idempotency-Key", "key-cancel")
	rec := httptest.NewRecorder()
	svc.ServeAbandon(rec, req, "operator_key:test", defaultCaps())
	if rec.Code != http.StatusOK {
		t.Fatalf("code = %d, want 200 body=%s", rec.Code, rec.Body.String())
	}
	var stamped int
	if err := svc.DB.QueryRowContext(context.Background(), `
SELECT COUNT(*) FROM payout_attempts
 WHERE payout_id = ? AND is_cancel_self_transfer = 1 AND broadcast_at_utc IS NOT NULL`, pid,
	).Scan(&stamped); err != nil {
		t.Fatalf("query cancel: %v", err)
	}
	if stamped != 1 {
		t.Error("the broadcast cancel has no broadcast_at_utc")
	}
}
