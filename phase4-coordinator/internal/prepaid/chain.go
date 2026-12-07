package prepaid

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"math/big"
	"strings"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/payout"
)

const (
	// Topics of USDC's EIP-3009 AuthorizationUsed(address,bytes32) and
	// ERC-20 Transfer(address,address,uint256) events.
	authorizationUsedTopic = "0x98de503528ee59b575ef0c0a2576a82497bfc029a5685b209e9ec333479b10a5"
	transferTopic          = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"

	// confirmations a payment needs before it is credited.
	confirmations = 2
	// paymentBlocks covers the longest an authorization is valid (10 minutes
	// of 2-second blocks) with room for a slow chain.
	paymentBlocks = 1_000
	// maxHeadGap is how far apart two endpoints' newest blocks may be.
	maxHeadGap = 30
)

// chain is the part of a Base RPC endpoint the payment check needs.
type chain interface {
	ChainID(ctx context.Context) (uint64, error)
	BlockNumber(ctx context.Context) (uint64, error)
	TransactionReceipt(ctx context.Context, txHash string) (*payout.Receipt, error)
	LogTransactions(ctx context.Context, address string, topics []string, fromBlock, toBlock uint64) ([]string, error)
}

func addressTopic(address string) string {
	return "0x" + strings.Repeat("0", 24) + strings.TrimPrefix(strings.ToLower(address), "0x")
}

// findPayment returns the transaction that moved the payment, or "" while the
// chain shows none. final reports that none can appear any more. Every endpoint
// must say the same; while they disagree the payment stays pending.
func findPayment(ctx context.Context, rpcs []chain, p billing.PrepaidPayment) (txHash string, final bool, err error) {
	if len(rpcs) == 0 {
		return "", false, errors.New("no Base RPC endpoint configured")
	}
	for i, rpc := range rpcs {
		hash, done, err := findPaymentOn(ctx, rpc, p)
		if err != nil {
			return "", false, err
		}
		if !done {
			return "", false, nil
		}
		if i > 0 && hash != txHash {
			return "", false, errors.New("Base RPC endpoints disagree about a payment")
		}
		txHash = hash
	}
	return txHash, true, nil
}

func findPaymentOn(ctx context.Context, rpc chain, p billing.PrepaidPayment) (txHash string, final bool, err error) {
	head, err := rpc.BlockNumber(ctx)
	if err != nil {
		return "", false, err
	}
	if head < confirmations+p.FromBlock+1 {
		return "", false, nil
	}
	// The authorization did not exist on chain at FromBlock, so an older
	// payment can never be claimed here.
	from, to := p.FromBlock+1, min(head-confirmations, p.FromBlock+paymentBlocks)
	hashes, err := rpc.LogTransactions(ctx, payout.USDCContractAddressBase,
		[]string{authorizationUsedTopic, addressTopic(p.Payer), p.Nonce}, from, to)
	if err != nil {
		return "", false, err
	}
	for _, hash := range hashes {
		receipt, err := rpc.TransactionReceipt(ctx, hash)
		if err != nil {
			return "", false, err
		}
		if receipt == nil || receipt.BlockNumber < from || receipt.BlockNumber > to {
			return "", false, nil
		}
		if paidBy(receipt, p) {
			return hash, true, nil
		}
		// The nonce is spent on something else.
	}
	return "", len(hashes) > 0 || to == p.FromBlock+paymentBlocks, nil
}

// paymentStartBlock is the newest block any endpoint knows: the payment must be
// mined after it.
func paymentStartBlock(ctx context.Context, rpcs []chain) (uint64, error) {
	var lowest, highest uint64
	for i, rpc := range rpcs {
		id, err := rpc.ChainID(ctx)
		if err != nil {
			return 0, err
		}
		if id != 8453 {
			return 0, fmt.Errorf("RPC endpoint is chain %d, not Base", id)
		}
		head, err := rpc.BlockNumber(ctx)
		if err != nil {
			return 0, err
		}
		if i == 0 || head < lowest {
			lowest = head
		}
		highest = max(highest, head)
	}
	if highest-lowest > maxHeadGap {
		return 0, fmt.Errorf("Base RPC endpoints are %d blocks apart", highest-lowest)
	}
	return highest, nil
}

// paidBy reports whether the transaction used the payment's authorization to
// move its amount to its receiver. USDC emits the Transfer directly after
// AuthorizationUsed; requiring that order keeps one transfer from paying for
// two authorizations in the same transaction.
func paidBy(receipt *payout.Receipt, p billing.PrepaidPayment) bool {
	if receipt.Status != 1 {
		return false
	}
	usdc := strings.ToLower(payout.USDCContractAddressBase)
	value := hex.EncodeToString(big.NewInt(p.AmountCredits).FillBytes(make([]byte, 32)))
	for i := 0; i+1 < len(receipt.Logs); i++ {
		used, moved := receipt.Logs[i], receipt.Logs[i+1]
		if used.Address == usdc && topicsEqual(used.Topics, authorizationUsedTopic, addressTopic(p.Payer), p.Nonce) &&
			moved.Address == usdc && topicsEqual(moved.Topics, transferTopic, addressTopic(p.Payer), addressTopic(p.PayTo)) &&
			hex.EncodeToString(moved.Data) == value {
			return true
		}
	}
	return false
}

func topicsEqual(got []string, want ...string) bool {
	if len(got) != len(want) {
		return false
	}
	for i := range want {
		if got[i] != want[i] {
			return false
		}
	}
	return true
}

// verifyDirectTransferTx checks all configured Base RPCs to confirm txHash has
// at least `confirmations` confirmations and transfers USDC to payTo.
func verifyDirectTransferTx(ctx context.Context, rpcs []chain, txHash, payTo string) (fromLower string, amountCredits int64, blockNumber uint64, final bool, err error) {
	if len(rpcs) == 0 {
		return "", 0, 0, false, errors.New("no Base RPC endpoint configured")
	}
	for i, rpc := range rpcs {
		head, err := rpc.BlockNumber(ctx)
		if err != nil {
			return "", 0, 0, false, err
		}
		receipt, err := rpc.TransactionReceipt(ctx, txHash)
		if err != nil {
			return "", 0, 0, false, err
		}
		if receipt == nil || head < receipt.BlockNumber+confirmations {
			return "", 0, 0, false, nil
		}
		sender, amt, ok := payout.ParseUSDCTransferReceipt(receipt, payTo)
		if !ok {
			return "", 0, receipt.BlockNumber, true, errors.New("transaction does not contain a confirmed Base USDC transfer to deposit address")
		}
		if i > 0 && (sender != fromLower || amt != amountCredits || receipt.BlockNumber != blockNumber) {
			return "", 0, 0, false, errors.New("Base RPC endpoints disagree about transfer transaction")
		}
		fromLower, amountCredits, blockNumber = sender, amt, receipt.BlockNumber
	}
	return fromLower, amountCredits, blockNumber, true, nil
}

// directTransferMatch represents a confirmed Base USDC transfer matched to an open intent.
type directTransferMatch struct {
	Intent        billing.DepositIntent
	TxHash        string
	FromLower     string
	AmountCredits int64
	BlockNumber   uint64
}

// findDirectIntentTransfersBatch scans confirmed Base USDC Transfer logs to payTo
// ONCE per tick across up to 2,000 blocks from the earliest open intent watermark,
// deduplicating tx receipts and matching wallet-mode intents before address-mode intents.
func findDirectIntentTransfersBatch(ctx context.Context, rpcs []chain, payTo string, intents []billing.DepositIntent) ([]directTransferMatch, uint64, error) {
	if len(rpcs) == 0 || len(intents) == 0 {
		return nil, 0, nil
	}
	rpc := rpcs[0]
	head, err := rpc.BlockNumber(ctx)
	if err != nil {
		return nil, 0, err
	}
	var minStart uint64
	for i, d := range intents {
		st := max(d.FromBlock, d.LastCheckedBlock)
		if i == 0 || st < minStart {
			minStart = st
		}
	}
	if head < confirmations+minStart+1 {
		return nil, minStart, nil
	}
	from := minStart + 1
	to := min(head-confirmations, from+2_000-1)
	topics := []string{transferTopic, "", addressTopic(payTo)}
	hashes, err := rpc.LogTransactions(ctx, payout.USDCContractAddressBase, topics, from, to)
	if err != nil {
		return nil, minStart, err
	}
	type verifiedTx struct {
		hash   string
		sender string
		amt    int64
		blk    uint64
	}
	seenHash := make(map[string]struct{}, len(hashes))
	var verified []verifiedTx
	for _, h := range hashes {
		hl := strings.ToLower(h)
		if _, dup := seenHash[hl]; dup {
			continue
		}
		seenHash[hl] = struct{}{}
		sender, amt, blk, ok, vErr := verifyDirectTransferTx(ctx, rpcs, h, payTo)
		if vErr != nil || !ok {
			continue
		}
		verified = append(verified, verifiedTx{hash: hl, sender: sender, amt: amt, blk: blk})
	}
	if len(verified) == 0 {
		return nil, to, nil
	}

	// Pass 1: Match EIP-712 verified wallet-mode intents FIRST (prevents any address tag from
	// ever claiming a wallet-intent user's transfer on amount mismatch).
	usedTx := make(map[string]bool, len(verified))
	usedIntent := make(map[string]bool, len(intents))
	var matches []directTransferMatch
	for _, d := range intents {
		if d.Mode != "wallet" || d.SenderAddress == "" {
			continue
		}
		for _, tx := range verified {
			if usedTx[tx.hash] || tx.blk <= d.FromBlock {
				continue
			}
			if strings.EqualFold(tx.sender, d.SenderAddress) {
				usedTx[tx.hash] = true
				usedIntent[d.ID] = true
				matches = append(matches, directTransferMatch{
					Intent: d, TxHash: tx.hash, FromLower: tx.sender, AmountCredits: tx.amt, BlockNumber: tx.blk,
				})
				break
			}
		}
	}
	// Pass 2: Match address-mode intents strictly on non-whole-cent unique micro-USDC tags.
	for _, d := range intents {
		if d.Mode != "address" || usedIntent[d.ID] || d.UniqueCredits%10_000 == 0 {
			continue
		}
		for _, tx := range verified {
			if usedTx[tx.hash] || tx.blk <= d.FromBlock || tx.amt%10_000 == 0 {
				continue
			}
			if tx.amt == d.UniqueCredits {
				usedTx[tx.hash] = true
				usedIntent[d.ID] = true
				matches = append(matches, directTransferMatch{
					Intent: d, TxHash: tx.hash, FromLower: tx.sender, AmountCredits: tx.amt, BlockNumber: tx.blk,
				})
				break
			}
		}
	}
	return matches, to, nil
}
