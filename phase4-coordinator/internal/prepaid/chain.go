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
