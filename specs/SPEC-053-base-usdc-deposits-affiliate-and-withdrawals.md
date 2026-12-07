# SPEC-053 - Base USDC Direct Deposits, Promo Credits, Affiliate Revshare, and Withdrawals

**Version:** 0.1.0
Status: draft
Owner: @Augustas11
Issue: https://github.com/Augustas11/macprovider/issues/2710

```json
{
  "spec_id": "SPEC-053",
  "title": "Base USDC Direct Deposits, Promo Credits, Affiliate Revshare, and Withdrawals",
  "version": "0.1.0",
  "path": "specs/SPEC-053-base-usdc-deposits-affiliate-and-withdrawals.md",
  "status": "draft",
  "owner": "@Augustas11",
  "authority_domains": ["base-usdc-affiliate-and-withdrawals"],
  "supersedes": [],
  "depends_on": ["SPEC-005", "SPEC-006", "SPEC-016", "SPEC-022", "SPEC-034", "SPEC-052"],
  "implementation_status": "pending-reconciliation",
  "production_status": "not-deployed",
  "last_reconciled_commit": null,
  "last_reconciled_at": null,
  "evidence": [],
  "requirement_id_migration": "complete",
  "gap": {
    "verdict": "DECISION_REQUIRED",
    "owner": "@Augustas11",
    "issue": "https://github.com/Augustas11/macprovider/issues/2710",
    "rationale": "SPEC-053 v0.1.0 defines direct Base USDC deposits, isolated promo credits, lifetime Base USDC affiliate commissions, and account payout wallet binding/withdrawal reservations. Requirements remain pending until automated withdrawal execution is live."
  }
}
```

## 1. Purpose and scope

This specification extends SPEC-052 and SPEC-015 with four Base-native USDC
capabilities:

1. Direct ERC-20 USDC deposits on Base (`chainId = 8453`) with cryptographic
   sender proof (`wallet` mode) or unique micro-USDC tag matching (`address`
   mode).
2. Non-withdrawable promotional credit balances (`promo_credits`) consumed
   strictly before paid Base USDC on both fleet and routed inference.
3. Margin-capped lifetime Base USDC affiliate commissions with first-touch
   attribution, self-referral prevention, and a 7-day settlement hold.
4. EIP-712 account payout wallet binding and withdrawable balance reservation
   for eligible Apple Silicon / NVIDIA node providers and affiliate earners.

Out of scope: card/fiat rails, non-Base chains, or unverified off-chain credits.

## 2. Dependencies and authority

SPEC-053 owns `base-usdc-affiliate-and-withdrawals`.

- **SPEC-005** owns credit unit scale (1 credit = `$0.000001` = 1 Base USDC base
  unit) and provider/operator fee splits.
- **SPEC-006** owns gateway authentication, bearer parsing, rate limiting, and
  error envelopes.
- **SPEC-016** owns the `malibu-payout` EIP-712 domain (`version = "1"`,
  `chainId = 8453`, `verifyingContract` pinned to the configured payout hot
  wallet address), `ledger_payout_ready` settlement consumption, and the Base
  USDC hot-wallet EIP-1559 transfer engine (`WithdrawalExecutor` shares this
  rail and coordinates mutual exclusion with `payout_attempts`).
- **SPEC-022** owns `spec022_payable_request_credits` revalidation before any
  `ledger_payout_ready` row may be withdrawn or consumed.
- **SPEC-034** owns provider referral/invite policy; SPEC-053's buyer affiliate
  program is strictly separate from SPEC-034 provider invites and does not
  modify SPEC-034 invite validation.
- **SPEC-052** owns x402 EIP-3009 prepaid deposits and prepaid balance holds.

## 3. Requirements

### SPEC-053-R001 - Direct Base USDC deposits and EIP-712 proof

`POST /v1/balance/deposit-intent` and `POST /v1/balance/deposit-tx` accept
direct ERC-20 `Transfer` events of Base USDC (`0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913`)
to the configured receiver address after at least 2 confirmations agreed across
all configured Base RPC endpoints.

- In `wallet` mode, the caller MUST prove control of `sender_address` via a
  fresh EIP-712 `WalletDepositIntent(string accountId,address sender,address payTo,uint256 amountUnits,uint64 tsUtc)`
  signature under domain `(name="malibu-payout", version="1", chainId=8453, verifyingContract=<payout hot wallet>)`.
  If `verifyingContract` is unset, wallet-mode intent creation MUST fail closed
  with `503`.
- In `address` mode, the coordinator assigns a unique micro-USDC tag (`+1..+999`
  base units) per open intent; if all 999 tags are occupied for that dollar
  amount, intent creation MUST fail closed (`429`).
- Expired deposit intents MUST NEVER be credited (`410 Gone`).
- Any claim without a matching open `wallet` intent or exact `address` quoted
  amount MUST supply a valid fresh EIP-712 `DirectDepositClaim(string accountId,bytes32 txHash,uint64 tsUtc)`
  signature recovering the on-chain `Transfer.from` address.
- Each `tx_hash` credits at most one account once (unique non-empty `tx_hash`).
- Open intents per account are bounded (`<= 2`) and background reconciliation
  scans bounded block windows in fair least-recently-checked order.

### SPEC-053-R002 - Promo credit isolation and spend-first conservation

Promotional credits (first-deposit referral bonuses and affiliate-to-credit
conversions) are stored in isolated `promo_credit_*` tables and MUST NEVER be
added to `prepaid_balances.paid_credits` or withdrawn as USDC.

- Spend order is strictly `promo_credits` first, then paid `prepaid_balances`.
- `promo_credit_holds` is keyed by `(account_id, request_id, source_type)` and
  `promo_credit_charges` is unique on `(account_id, request_id, source_type)` so
  neither cross-account request ID collisions nor fleet-to-routed fallback under
  the same request ID can drop or double-charge promo credits.
- Promo spend MUST NEVER earn affiliate commissions.

### SPEC-053-R003 - Margin-capped affiliate revshare and anti-abuse

- First-touch referral attribution is immutable once set, rejects self-referrals
  (same account, same GitHub user, shared funding/payout wallet, or circular
  rings), and rejects retroactive attribution on already-funded accounts.
- Public referral click tracking (`POST /v1/affiliate/click`) MUST be rate
  limited per client IP at the gateway.
- Commissions accrue strictly on paid USDC spend (`paid_spend_credits > 0`) and
  are capped at `<= 50%` of realized net margin. Explicit `0` configuration
  values for rates, margins, or bonuses MUST be preserved (not replaced by
  defaults).
- Partner tier promotion requires qualifying active referrals whose paid spend
  meets `partner_min_referral_spend_credits` (default `$10.00`).
- Accrued commissions enter a 7-day `pending` hold before maturing to
  `available`, during which newly detected shared-wallet self-referrals void the
  pending rows.

### SPEC-053-R004 - Account payout wallet binding (EIP-712)

- `POST /v1/payout/wallet-challenge` and `POST /v1/payout/wallet` bind a Base
  payout address per account using EIP-712
  `AccountPayoutWalletBinding(string accountId,address address,string chain,bytes32 nonce,uint64 tsUtc)`
  under domain `(name="malibu-payout", version="1", chainId=8453, verifyingContract=<payout hot wallet>)`.
- Binding MUST fail closed with `503` if `verifyingContract` is unset, and MUST
  reject the zero address and the Base USDC contract address.

### SPEC-053-R005 - Hardware-verified node & affiliate withdrawal lifecycle

- Node withdrawal eligibility requires verified Apple Silicon (`apple_silicon`)
  or NVIDIA (`nvidia`) hardware. Offline providers with no persisted verified
  hardware class MUST NOT default to eligible.
- While automated withdrawal execution is disabled (`payouts_enabled = false`),
  `POST /v1/payout/withdraw` MUST fail closed with `503 payouts_disabled`.
- When enabled, withdrawal requests atomically claim specific
  `ledger_payout_ready` slices in `withdrawal_payout_claims` (excluded from
  `SelectReadyPayouts` to prevent double payout) and reserve specific
  `affiliate_ledger` rows (`status = 'reserved'`) in
  `withdrawal_affiliate_allocations`.
- Completion promotes reserved affiliate rows to `'withdrawn'` and marks fully
  claimed `ledger_payout_ready` rows `'consumed'`. Failure or cancellation
  releases claims and restores `affiliate_ledger.settled_credits` and `'available'`
  status atomically.
