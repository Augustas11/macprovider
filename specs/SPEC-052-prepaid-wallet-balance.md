# SPEC-052 - Prepaid Wallet Balance

**Version:** 0.1.0
Status: draft
Owner: @Augustas11
Issue: https://github.com/Augustas11/macprovider/issues/2644

```json
{
  "spec_id": "SPEC-052",
  "title": "Prepaid Wallet Balance",
  "version": "0.1.0",
  "path": "specs/SPEC-052-prepaid-wallet-balance.md",
  "status": "draft",
  "owner": "@Augustas11",
  "authority_domains": ["prepaid-wallet-balance"],
  "supersedes": [],
  "depends_on": ["SPEC-005", "SPEC-006", "SPEC-022", "SPEC-050"],
  "implementation_status": "pending-reconciliation",
  "production_status": "not-deployed",
  "last_reconciled_commit": null,
  "last_reconciled_at": null,
  "evidence": [],
  "requirement_id_migration": "complete",
  "gap": {
    "verdict": "DECISION_REQUIRED",
    "owner": "@Augustas11",
    "issue": "https://github.com/Augustas11/macprovider/issues/2644",
    "rationale": "SPEC-052 v0.1.0 lets a buyer pay as they go from a crypto wallet. Every requirement stays pending until a wallet tops up and a paid request is served through the live gateway."
  }
}
```

## 1. Purpose and scope

A buyer adds USDC from a wallet to a balance and pays per request from it, with
or without a Malibu sign-in. Free daily tokens stay free and are used first.

Out of scope: cards and fiat, automatic top-ups, refunds to a wallet, other
tokens and chains, SPEC-040 wallet sessions and demo traffic. Direct ERC-20
Base USDC deposits, isolated promotional credits, affiliate revshare, and
account USDC withdrawals are specified in **SPEC-053**.

## 2. Dependencies and authority

SPEC-052 owns `prepaid-wallet-balance`: the payment, the balance, the hold and
the charge.

- **SPEC-005** owns credits (1 credit = $0.000001 = 1 USDC base unit), prices,
  and what a provider earns. D1b permits this charge.
- **SPEC-022** owns which ledger rows are payable and when a request is final.
- **SPEC-006** owns the gateway, its daily quota and its error envelope.
- **SPEC-050** owns the chat-hop admission headers this spec reuses.

## 3. Requirements

### SPEC-052-R001 - Payment terms

`POST /v1/balance/topup?amount=<USDC>` follows x402 version 2, scheme `exact`:
USDC on Base (`eip155:8453`) by EIP-3009, 1 to 1,000 USDC, 5 by default. Without
a payment it answers 402 with the terms in the body and in `PAYMENT-REQUIRED`.
A payment in `PAYMENT-SIGNATURE` MUST match those terms, name the configured
receiver, and expire within 10 minutes. Without a configured receiver no payment
is taken (503 `payments_closed`); balances stay readable and spendable.

### SPEC-052-R002 - Credit from the chain, once

The facilitator checks and submits the buyer's signed transfer. Its answer MUST
NOT credit or end a payment. The coordinator MUST record the authorization and
the current block before it sends the facilitator anything. It needs two or more
Base endpoints on different hosts, and credits only when every one shows, in the
same successful transaction after that block and 2 blocks deep, the USDC `AuthorizationUsed` event for this payer and nonce,
directly followed by the `Transfer` of exactly this amount to the receiver the
buyer signed for. One authorization credits one account, once; another account
sending it gets 409. A payment still pending when the buyer disconnects or the
coordinator restarts MUST be credited later without the buyer. It is closed only
when every endpoint shows it can no longer arrive; while they disagree it stays
pending. An account may have 10 payments pending, and top-ups share the account's
request rate limit.

### SPEC-052-R003 - Free first, then the balance

A request uses the daily quota and any SPEC-050 allowance first. Once neither
can take it and the account's overage setting is on, the coordinator MUST hold
the request's maximum cost in the balance before any provider is dispatched. A
pool model is priced at its signed entry. A request the balance cannot cover is
refused with 402 `insufficient_quota` / `insufficient_balance`. A request has one
payer: its retries stay on the balance and MUST fit it too. A request paid from
the balance does not draw on the daily quota.

### SPEC-052-R004 - Charge what providers earn on

Once no ledger row of the request waits for a receipt or is under a
compute-integrity hold, the balance MUST be charged the gross credits of its
payable rows, all attempts together, and the rest of the hold released. Work that
is not payable costs the buyer nothing. A charge is never undone: a request id
used again adds the charge of its new rows. A hold is charged with what is
payable after 24 hours at the latest. The balance never changes a provider's
credit.

### SPEC-052-R005 - Account surface

`GET /v1/balance` returns paid, spent, held and available USDC.
`POST /v1/balance/account` issues an API key without a sign-in. It counts toward
the SPEC-006 signup limit and closes with signup. Such an account has no free quota, and its key is the only way to
its balance. The key is issued before any payment and never in exchange for a
wallet signature, so nobody can reach a balance by having a buyer sign something.
The coordinator's internal routes MUST accept only the gateway's service
credential.

## 4. Implementation, tests, and journeys

`CONFORMANCE.json` maps each requirement to its code and tests. The live journey is
one wallet top-up followed by one paid request through the Malibu gateway.

## 5. Changelog

- 0.1.0 - Initial contract.
