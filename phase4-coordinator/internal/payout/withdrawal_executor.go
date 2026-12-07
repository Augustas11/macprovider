package payout

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"math/big"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/rs/zerolog"
)

// WithdrawalStore is the billing persistence surface used by WithdrawalExecutor
// to claim queued console Base USDC withdrawals and finalize them after on-chain
// confirmation or terminal failure (SPEC-053).
type WithdrawalStore interface {
	ClaimNextQueuedWithdrawal(ctx context.Context, now time.Time) (*billing.USDCWithdrawalRequest, error)
	CompleteUSDCWithdrawal(ctx context.Context, withdrawalID, txHash string, now time.Time) error
	FailOrCancelUSDCWithdrawal(ctx context.Context, withdrawalID, finalStatus, reason string, now time.Time) error
}

// WithdrawalExecutorOptions configures the SPEC-053 Base USDC withdrawal executor
// backed by the canonical SPEC-016 hot wallet signer and Base RPC quorum.
type WithdrawalExecutorOptions struct {
	Store                 WithdrawalStore
	RPCs                  []RPCClient
	Signer                Signer
	HotWallet             string
	ConfirmationBlocks    uint64
	PerPayoutCapBaseUnits int64
	PollInterval          time.Duration
	ConfirmTimeout        time.Duration
	Logger                zerolog.Logger
	Now                   func() time.Time
}

// WithdrawalExecutor executes queued usdc_withdrawal_requests on Base mainnet
// using the canonical SPEC-016 EIP-1559 ERC-20 USDC transfer path.
type WithdrawalExecutor struct {
	opts WithdrawalExecutorOptions
}

// NewWithdrawalExecutor constructs a validated WithdrawalExecutor.
func NewWithdrawalExecutor(opts WithdrawalExecutorOptions) (*WithdrawalExecutor, error) {
	if opts.Store == nil {
		return nil, errors.New("payout: WithdrawalExecutor requires Store")
	}
	if opts.Signer == nil {
		return nil, errors.New("payout: WithdrawalExecutor requires Signer")
	}
	if len(opts.RPCs) == 0 {
		return nil, errors.New("payout: WithdrawalExecutor requires at least one RPC")
	}
	canonHot, err := ParseAndCanonicalizeEIP55(opts.HotWallet)
	if err != nil {
		return nil, fmt.Errorf("payout: WithdrawalExecutor hot wallet: %w", err)
	}
	opts.HotWallet = canonHot
	if opts.ConfirmationBlocks == 0 {
		opts.ConfirmationBlocks = 2
	}
	if opts.PollInterval <= 0 {
		opts.PollInterval = 10 * time.Second
	}
	if opts.ConfirmTimeout <= 0 {
		opts.ConfirmTimeout = 2 * time.Minute
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}
	return &WithdrawalExecutor{opts: opts}, nil
}

// Run executes queued withdrawals on PollInterval until ctx is cancelled.
func (e *WithdrawalExecutor) Run(ctx context.Context) {
	t := time.NewTicker(e.opts.PollInterval)
	defer t.Stop()
	for {
		if _, err := e.RunOnce(ctx); err != nil && ctx.Err() == nil {
			e.opts.Logger.Warn().Err(err).Msg("withdrawal executor cycle failed")
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// RunOnce claims and executes up to one queued Base USDC withdrawal request.
// Returns true if a withdrawal was claimed and processed.
func (e *WithdrawalExecutor) RunOnce(ctx context.Context) (bool, error) {
	wd, err := e.opts.Store.ClaimNextQueuedWithdrawal(ctx, e.opts.Now())
	if err != nil || wd == nil {
		return false, err
	}
	fail := func(reason string) error {
		if fErr := e.opts.Store.FailOrCancelUSDCWithdrawal(ctx, wd.ID, "failed", reason, e.opts.Now()); fErr != nil {
			return fmt.Errorf("withdrawal %s fail (%s): %w", wd.ID, reason, fErr)
		}
		return nil
	}

	destCanon, err := ParseAndCanonicalizeEIP55(wd.DestinationWallet)
	if err != nil || strings.EqualFold(destCanon, "0x0000000000000000000000000000000000000000") ||
		strings.EqualFold(destCanon, USDCContractAddressBase) {
		return true, fail("invalid_destination_wallet")
	}
	if wd.TotalCredits <= 0 {
		return true, fail("non_positive_amount")
	}
	if e.opts.PerPayoutCapBaseUnits > 0 && wd.TotalCredits > e.opts.PerPayoutCapBaseUnits {
		return true, fail("exceeds_per_payout_cap")
	}

	calldata, err := USDCTransferCalldata(destCanon, wd.TotalCredits)
	if err != nil {
		return true, fail("calldata_encode_failed")
	}
	usdcBytes, err := AddressBytes(USDCContractAddressBase)
	if err != nil {
		return true, fail("usdc_contract_invalid")
	}
	nonce, err := e.opts.RPCs[0].TransactionCount(ctx, e.opts.HotWallet)
	if err != nil {
		return true, fail("rpc_nonce_unavailable")
	}
	tx := EIP1559Tx{
		ChainID:              BaseMainnetChainID,
		Nonce:                nonce,
		MaxPriorityFeePerGas: big.NewInt(2_000_000_000),  // 2 gwei (matches SPEC-016 runner)
		MaxFeePerGas:         big.NewInt(50_000_000_000), // 50 gwei (matches SPEC-016 runner)
		GasLimit:             80_000,
		To:                   usdcBytes,
		Value:                big.NewInt(0),
		Data:                 calldata,
	}
	unsignedRLP, err := tx.UnsignedRLP()
	if err != nil {
		return true, fail("tx_encode_failed")
	}
	rawSigned, txHash, err := e.opts.Signer.SignTx(ctx, unsignedRLP)
	if err != nil {
		return true, fail("tx_sign_failed")
	}
	if _, err := e.opts.RPCs[0].SendRawTransaction(ctx, rawSigned); err != nil {
		return true, fail("tx_broadcast_failed")
	}

	// Poll all configured RPCs for confirmation + matching USDC Transfer log.
	usdcLower := strings.ToLower(USDCContractAddressBase)
	transferTopicHex := "0x" + hex.EncodeToString(transferEventTopic)
	hotBytes, _ := AddressBytes(e.opts.HotWallet)
	toBytes, _ := AddressBytes(destCanon)
	hotTopic := "0x" + strings.Repeat("0", 24) + hex.EncodeToString(hotBytes[:])
	toTopic := "0x" + strings.Repeat("0", 24) + hex.EncodeToString(toBytes[:])

	deadline := e.opts.Now().Add(e.opts.ConfirmTimeout)
	for {
		allConfirmed := true
		for _, rpc := range e.opts.RPCs {
			receipt, rErr := rpc.TransactionReceipt(ctx, txHash)
			if rErr != nil || receipt == nil {
				allConfirmed = false
				break
			}
			head, hErr := rpc.BlockNumber(ctx)
			if hErr != nil || head < receipt.BlockNumber+e.opts.ConfirmationBlocks {
				allConfirmed = false
				break
			}
			if receipt.Status != 1 {
				return true, fail("tx_reverted")
			}
			if countMatchingTransferLog(receipt, usdcLower, transferTopicHex, hotTopic, toTopic, wd.TotalCredits) != 1 {
				return true, fail("transfer_log_mismatch")
			}
		}
		if allConfirmed {
			if cErr := e.opts.Store.CompleteUSDCWithdrawal(ctx, wd.ID, txHash, e.opts.Now()); cErr != nil {
				e.opts.Logger.Error().Err(cErr).Str("withdrawal_id", wd.ID).Str("tx_hash", txHash).Msg("complete withdrawal failed after on-chain confirmation")
				return true, cErr
			}
			e.opts.Logger.Info().Str("withdrawal_id", wd.ID).Str("tx_hash", txHash).Int64("credits", wd.TotalCredits).Msg("console Base USDC withdrawal completed")
			return true, nil
		}
		if !e.opts.Now().Before(deadline) {
			return true, fmt.Errorf("withdrawal %s tx %s confirmation timed out; remains processing for reconciliation", wd.ID, txHash)
		}
		select {
		case <-ctx.Done():
			return true, ctx.Err()
		case <-time.After(2 * time.Second):
		}
	}
}
