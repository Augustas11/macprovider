# SPEC-022 - Verified model settlement

Version: v0.4.21
Status: Draft, lock-ready after round-4 closure
Date drafted: 2026-06-30
Depends on: SPEC-001, SPEC-002, SPEC-005, SPEC-006, SPEC-008, SPEC-010, SPEC-011, SPEC-015, SPEC-016, SPEC-042, SPEC-046, SPEC-047

## Change log

### v0.4.21 (2026-12-05)

R-5.6 settles a `cancelled` end that the provider sent while the buyer was
still connected as a provider failure, not a `buyer_cancel`, on the streaming,
buffered-stream and non-streaming paths. Such an attempt used to be booked as
a buyer cancel with no breaker fault and could adopt the provider's usage and
receipt; a streamed delivered prefix, including an unfinalized tool-call
fragment, was billable, and a stream that had delivered nothing was committed
as a 200 error instead of failing over. The coordinator now records it as
`provider_error` with a breaker fault (`breaker_qualifying`, which SPEC-005
prices at zero for both parties) and never adopts the provider's usage or
receipt for it, on native and loopback runtimes alike. A streamed or buffered
attempt that delivered nothing fails over like any other pre-commit provider
failure. The guarantee is the coordinator's ledger row; the buyer's final
debit is zero only when settlement finality is enforced, and otherwise the
gateway's existing mid-stream provider-error settlement applies. A genuine
buyer cancel is unchanged. This includes a provider CLI that cancels its own
in-flight work when a drain times out: that is a provider-side abandon, so it
is a breaker fault and earns nothing for the prefix it delivered. No wire,
receipt or schema change.

### v0.4.20 (2026-12-05)

R-5.6 settles a streamed native `buyer_cancel` over its delivered prefix. The
native receipt signs every token the provider generated, so its usage can
exceed what reached the buyer, and the coordinator used to keep the byte
estimate, which no receipt matches: the attempt was quarantined, the buyer was
refunded and the provider was unpaid for output the buyer received. The
coordinator now records the signed usage when the receipt's
`delivered_output_bytes` equals the delivered prefix and the usage is a
recordable count, with the delivered text's completion ceiling as the
estimate, so the receipt verifies and both the buyer debit and the provider
credit are the lower of the signed completion and that ceiling. No wire,
receipt or schema change.

### v0.4.19 (2026-12-04)

R-12.8 names `vllm_loopback` in the manifest-history rollback rule. No other
change.

### v0.4.18 (2026-12-04)

R-12.8 names `tensorfold_loopback` in the manifest-history rollback rule. No
other change.

### v0.4.17 (2026-12-01)

Related: #2552. Ordinary-path route snapshots, settlement outputs, and
coordinator request logs MUST NOT persist unsalted SHA-256 hashes of plaintext
prompt, output, or request bodies (`prompt_hash`, `output_hash`, `body_sha256`).
Durable rows MUST store per-account keyed `HMAC-SHA256` digests (using a
per-account secret key never exposed in logs or buyer surfaces) or omit those
content hashes where not required for settlement verification. Archived
evidence containing unsalted plaintext content hashes MUST be purged.

### v0.4.16 (2026-11-16)

Related: #2338. R-16.2a states the rule for holds named before holds were
opened on the sanction identity. A key restored from a state stored under a
catalog row key opens every new hold on the row's identity, never on the
stored spelling. A hold opened earlier under the row key keeps matching: its
credits are flag-0 attempts on the provider-wide match, and a recovery close
or release applies to every held, open recovery hold of the provider whose
`model_id` resolves to the key's identity, so none is left open. No schema,
receipt, payout or trust tier changes.

### v0.4.15 (2026-11-16)

Related: #2338. R-16.2a compares sanction identities. A signed catalog row is
reachable as its row key and as its `model_id`, and SPEC-036 holds are opened
on the row's identity, its normalized `model_id` (SPEC-002-R011 sanction
identity). The route snapshot keeps the provider's spelling in `model_id`,
unchanged for receipts, and `served_model_dispatch` is 1 only when that
spelling's canonical form is its sanction identity, so both sides of the
predicate's `lower()` comparison are the row's identity. An attempt to an
entry declared under another name of its row records 0 and keeps the
provider-wide R-16.2 match: a model held under one name cannot escape the
hold under the other. No schema, receipt, payout or trust tier changes.

### v0.4.14 (2026-11-16)

Related: #2338. R-16.2a states the exact flag rule: `served_model_dispatch`
is 1 only for an attempt dispatched to an entry of a multi-model session
whose own (provider, canonical model id) compute-integrity key is `passing`
at the time the coordinator builds the route snapshot. A declared member
counts toward a multi-model session only with `slots_total >= 1`. Every
other attempt, including one to an entry whose key is unverified, suspect,
failed or recovering, and every attempt while compute-integrity scoring is
off, records 0 and keeps the provider-wide R-16.2 match. v0.4.13 set the flag
for any entry of a session with two warm, `hash_verified` members; a public
catalog hash and a zero-slot member were enough, so it did not hold that a
credit could not escape a provider-wide hold. Model ids reach this predicate
only in their canonical form (SPEC-002-R011 decode rule), so the database
`lower()` compares canonical keys. No payout or trust tier changes.

### v0.4.13

Related: #2338. R-16.2a: `served_model_dispatch` is 1 only for an attempt
to a multi-model session, one with at least two members `warm` and
`hash_verified` (SPEC-002-R011). A session whose second member is still
loading, evicting or unverified is a legacy session: flag 0 and the
provider-wide R-16.2 match. v0.4.12 set the flag for any warm set of more
than one member, so a credit of such a session could escape a
provider-wide hold. (v0.4.14: two warm, verified members alone still let a
credit escape that hold; the flag now also needs the served entry's own
passing verification.) No payout or trust tier changes.

### v0.4.12

Related: #2338. R-16.2a names which sessions are warm-set dispatches: a
session whose warm set has more than one member (SPEC-002-R011). A warm set
of exactly one member is a legacy session: its attempts are dispatched
without `served_model_id`, record `served_model_dispatch` 0 and keep the
provider-wide R-16.2 match. In a session of more than one member the flag is
1 for every entry, the primary included. No payout or trust tier changes.
(v0.4.13: the flag is 1 only with at least two warm, verified members; the
earlier "no money-positive path" did not hold for a session whose second
member was not yet warm and verified.)

### v0.4.11

Related: #2338. R-16.2a states the predicate as built: the route snapshot
records `served_model_dispatch` beside the snapshot, set for every attempt
dispatched to a warm-set entry and never for a pool-model route; the
served-model comparison is the database `lower()`, which folds ASCII letters
only; and a flagged credit whose route snapshot is no longer in the hot store
falls back to the provider-wide R-16.2 match. No money-positive path, payout
or trust tier changes.

### v0.4.10

Related: #2338. A provider session may serve several warm models
(SPEC-001-R016). R-16.2 gains R-16.2a: a credit whose attempt was dispatched
with a `served_model_id` (a multi-model session, at least two members warm
and verified, SPEC-002-R011; v0.4.13) is held only
by a hold for that served model, so a failed key for one model does not hold
credits another model of the same provider earned. Every other credit keeps
the v0.4.9 provider-wide predicate, so single-model providers are unchanged.
The route snapshot's model and hash fields come from the dispatched warm
entry. No money-positive path, payout or trust tier changes.

### v0.4.9

Issue #1644: compute-integrity earnings hold. Adds R-16
(`SPEC-022-R016`). When SPEC-036 FR-23 confirms that a provider did not serve
the model it claimed, the provider's unsettled credits inside the affected
window are held, whatever model string the buyer requested: excluded from the payable view, payout
readiness and earnings totals, but never quarantined, voided, or burned. A
hold has no expiry. It is released by SPEC-036 FR-23 recovery (recovery holds
only) or by an audited operator release, after which the credits are payable
again and enter the next settlement. R-7.8 is unchanged: a release restores
exactly the credits the hold removed and creates no new money. R-15.9 adds
billing contract 7, recorded with the first hold. A held credit is not
payable, so R-15.2 keeps its evidence hot; a credit tombstoned under R-15.6
before a hold opened is withheld through the same predicate. This version
follows v0.4.8.

### v0.4.8

Issue #1979: `backlog_drained` means caught up. Under steady traffic every
nightly lap finds the requests that crossed the R-15.2 finality point since
the previous run, so "the last completed lap found no eligible request"
never held and the one-time `auto_vacuum = INCREMENTAL` conversion stayed
gated. R-15.5 now reports the backlog drained when the last completed lap
selected no overdue request: one the ledger walk selected (a held request
whose hold cleared is never overdue) whose credits were all created, and
whose verdicts all closed, before the caught-up horizon, the finality point
minus 24 hours (the nightly interval) and `run_budget_minutes`. Each run
reports the count (`last_lap_overdue_requests`). A lap already in progress
when the count is added reports it unknown and never drained. Selection,
holds, archive verification, deletion, and every never-touched class are
unchanged. This version follows v0.4.7.

### v0.4.7

Issue #1793 (slice 8): settled ledger rollup. R-15.1 no longer keeps every
settled ledger detail row hot: new R-15.11 rolls a request's credits,
operator credits, provider identity snapshots, and evidence tombstones up
into per-payout, per-provider, per-hour, per-model, per-fault-flag
aggregates (`ledger_settled_rollups`) once its evidence is archived and
every credit settled into a live payout whose window is
`billing.ledger_rollup.min_settlement_cycles` (default 5) completed windows
old and older than the `request_log` window. The rows go to a verified
archive first (R-15.3, R-15.4). Payout rows, settlement windows, quarantine
resolutions, ceiling restatements, and frozen finality stay hot; every
reader of payable totals, payouts, and earnings adds the aggregates, so
their totals do not change. Evidence tombstones and rollup rows keep the
credit's pool binding, so creator earnings keep counting archived credits
(they lost them once the route snapshot left). R-15.9 adds billing contract
6, recorded in the first rollup transaction. The `request_log` window is now 14 days by default
(SPEC-005 §2.1b). This version follows v0.4.6.

### v0.4.6

Issue #1793 (slice 7): evidence leaves the hot store at verdict close plus a
grace period instead of after two completed settlement windows. R-15.2 now
takes the finality point T as the earlier of now minus
`billing.retention.verdict_close_grace_hours` (default 48, 24 to 720, and at
least the startup-scan window plus one hour) and the start of the newest
completed nightly reconcile, but never earlier than the reconcile horizon
before now. A request is eligible once every verdict closed and every credit
was created before T. A credit no longer has to be settled: an unsettled,
unquarantined, payable credit is archived with its tombstone like a settled
one. R-15.6 makes the tombstone the settlement input for such a credit: the
weekly settlement selects it through the tombstone exactly as the payable
view does, so the same credits settle into the same payouts with the same
sums, and its money columns are immutable once tombstoned. Nightly
reconcile treats a tombstoned enforce credit as matched (the archive is its
rederivation source, R-15.7), and the ceiling restatement never selects one.
`billing.retention.min_settlement_cycles` still loads and is still
validated, but no longer gates evidence retention. R-15.9 adds billing
compatibility contract 5, recorded in the delete transaction that first
tombstones an unsettled credit: a contract-4 coordinator neither settles
through tombstones nor skips them in reconcile, so it refuses such a database
at open. This version follows v0.4.5.

### v0.4.5

Issue #1793 (slice 6): the audit database footprint. R-11.1.2 fixes the
audit payload of the two settlement receipt events. The verdict event keeps
every R-11.1 field and the SPEC-015 scalar fields; it no longer repeats a
field under a second name (`receipt_verification_outcome`,
`pending_deadline_unix_ms`, `quarantine_zero_settle_reason`) or writes
`attempt_id`, which the request id, attempt number and provider id give.
Verifier diagnostics are redacted to the names of the unmet checks
(`unmet_checks`) and the compute-integrity reason; the full checks stay in
the verdict row and its R-15 archive. The ingested event names the attempt
and the receipt only; the verdict event of the same attempt carries the
rest. An outbox row delivered by an earlier release and re-delivered after
an interrupted drain is accepted as the same event. R-15.10 item 6 bounds
the audit database to its active period by rotation into verified closed
period archives (SPEC-002 R-7.10.2a). No settlement, payability, or
retention eligibility rule changes. This version follows v0.4.4.

### v0.4.4

Issue #1985: R-14.1 covers SPEC-049 privacy-class executions scoped to a
Trusted Pool under SPEC-049-R032. Their R-14 route snapshot carries the
reservation's SPEC-042-R006 pool labels in its digest, and the verdict row is
stamped with the R006 pool label through the plaintext pool-route path.
The outcome is still `relay_blind_settled`, never `verified`; the usage source
is unchanged; R-14.2 to R-14.7 apply unchanged. The conformance state of
`SPEC-022-R014` does not change.

### v0.4.3

Issue #1979: retention drains instead of stopping at a fixed request count.
R-15.5 now bounds each archive by `max_requests_per_run` requests (the key
keeps its name so existing configurations load) and each run by a
wall-clock budget (`run_budget_minutes`, default 30) and the scan bound
(default raised to 5,000,000 credits). Selection walks the ledger in laps
that start at a persisted archived low watermark, so a run spends its budget
above the archived prefix instead of re-walking it. A request skipped for a
reason that can clear goes to a persisted holds table that every lap
re-checks; only too-young credits keep the watermark below them. Whether the backlog
drained (`backlog_drained`) is derived from the last completed lap and
persisted across runs. Each run reports why it stopped, the lap state, the
last lap's skip counts by reason, an upper bound of the remaining backlog
above the watermark, and each database's `auto_vacuum` mode. A database in
`auto_vacuum = NONE` skips the incremental-vacuum step and says so. The
one-time conversion to `INCREMENTAL` is an operator step through the ops
entry point, gated on the drain; retention never runs a full `VACUUM`. The
conformance state of `SPEC-022-R015` does not change. This version follows
v0.4.2: a journal or outbox row that R-15.10 prunes between export and
deletion makes the deletion re-check refuse the request, which is held and
re-archived by a later lap.

### v0.4.2

Issue #1793: hot per-request evidence footprint. Adds R-15.10 under
`SPEC-022-R015` (still pending). Each request's evidence was held in the
coordinator databases several times over. R-15.10:

- prunes a drained, unpoisoned `settlement_receipt_audit_outbox` row after
  `storage.settlement_receipt_audit_outbox_drained_retention_hours`
  (default 24), separate from `storage.audit_log_retention_days`;
- prunes a mirrored route-snapshot journal row after
  `storage.route_snapshot_journal_mirrored_grace_minutes` (default 60), once
  its primary row is verified to hold the same digest and JSON;
- stores `route_snapshot_canonical_json` empty on a new snapshot whose
  preimage recomputes byte for byte from `route_snapshot_json`;
- stores `{}` in `settlement_receipt_verdicts.verifier_diagnostics_json`,
  whose members are all typed columns;
- drops ten indexes that no request-path query needs.

No settlement, payability, or archive rule changes. Retention (R-15.2,
R-15.4) checks the outbox and journal rows that still exist. Old rows stay
valid as written. This version follows v0.4.0.

### v0.4.0

Issue #1793 (priority 1): settled evidence retention. Adds requirement group
R-15 (`SPEC-022-R015`, pending). The hot coordinator database has grown
without bound because per-attempt settlement evidence is never deleted. R-15
defines:

- which evidence rows may leave hot storage;
- the settlement finality point after which they may leave (credits settled
  into a non-voided payout whose window is at least two completed settlement
  cycles old, outside every reconcile horizon, with no quarantine, hold, open
  verdict, undrained or poisoned outbox row, or unmaterialized journal row);
- what the archive must preserve to rederive a settled credit.

Deletion refuses unless the local archive has been re-read and verified
(checksum, size, row counts, and row-for-row equality with the hot rows it
replaces). An off-host verification command is an optional extra check.
Archived credits stay payable, and they stay verified for the billing mirror
and reward counts, through hot tombstones; the provider earnings rollup and
the pool-proven aggregate stay exact. Ledger, operator-credit, payout, and
settlement-window rows are never deleted. Retention is on by default, bounded
per run and per batch, and refuses to write an archive below a free-space
floor; `enabled: false` stops it. A retention-capable
coordinator records billing compatibility floor 4 at open and with every
deletion (R-15.9), so a pre-retention coordinator refuses the database at
startup. The conformance
state of `SPEC-022-R001`..`SPEC-022-R014` does not change.

### v0.3.1

#1816 clarification, aligning the text with shipped behavior (no new
obligation, no behavior change). R-13.5 now states that a native `mlx_cache`
pool-entry route snapshot carries none of `runtime_source`,
`pool_operator_account_id`, and `pool_member_account_id`: R-12 attribution
does not apply, usage is `coordinator_observed`, and payment attribution is
the serving provider id. R-13.2 now states that `pool_member_account_id` is a
`route_snapshot_v2` member only on loopback (R016 attested) routes. This
matches `buyer/pool_model_route.go` and the native pool-model golden vector
in `testdata/spec015/route_snapshot_golden.json`. The conformance state of
`SPEC-022-R013` does not change.

### v0.3.0

Issue #1851: an enforce-compatible, content-free settlement lane for
SPEC-041 relay-blind traffic and the SPEC-049 privacy class (normative text
only). Adds requirement group R-14 (`SPEC-022-R014`); it was drafted as
R-13 and renumbered on merge because #1816 had already assigned R-13
(`SPEC-022-R013`) to the pool-manifest expected identity. The paid entrypoint
`coordinator_buyer_v1_relay_blind_chat_completions` becomes a covered enforce
entrypoint (R-1.3, R-2.1). Its route snapshot uses `prompt_hash_basis:
relay_blind_envelope_digest_v1`, whose `prompt_hash` member holds the hex
SHA-256 of the exact envelope bytes and is never a plaintext prompt hash
(R-3.1). Its locked settlement-capable profile is the SPEC-015
`relay-blind-settlement-v1` receipt (R-4.7), which binds the envelope digest
and the SHA-256 of the exact emitted response bytes in place of the R-3.5
prompt and output hashes. R-3.4.3 is a second bounded exception to R-3.4.1:
provider-signed usage capped by the buyer-declared reservation bounds and equal
to the persisted SPEC-041 validation evidence, for this entrypoint only. A new
settlement outcome `relay_blind_settled` (R-7.9) is payable only when bound to
that entrypoint, basis, and profile. It is never `verified` and never enters a
verified-work aggregate, reward, or referral. Downgrade guards run in both
directions (R-7.10): the v0.4 verifier quarantines a relay-blind snapshot, and
the relay-blind verifier quarantines a plaintext snapshot. Disclosure never
reports a relay-blind request as verified (R-10.7). R-2.2 to R-2.7 apply
unchanged, and SPEC-005 arithmetic is unchanged. Every new obligation is a
conformance obligation of `SPEC-022-R014` (pending). The conformance state of
`SPEC-022-R001`..`SPEC-022-R013` does not change. R-14.4 and R-14.6 state
that the provider withholds the receipt for terminals before a pinned model
handle exists and for a handle without a model hash, a resolvable model, or
validated usage, and that the coordinator treats a withheld receipt as missing
evidence (pending, then quarantined, buyer refunded, no provider credit).
Duplicate-member detection is coordinator-side.

### v0.2.11

#1816 freeze-audit R1 fixes, and the #1816 VM acceptance A-1 fix: v2 is
negotiated with the gateway (R-13.2). R-13.2 names option B: #1816 provenance rides
only in the SPEC-015 §N.2 `route_snapshot_v2` preimage, pinned by
`route_snapshot_policy_version = spec022-route-snapshot-v2`; every other
route keeps the byte-identical v1 preimage, and the standalone verifier
recomputes both. R-13.3 is implemented: a `pool_manifest` snapshot's
`model_id` is the `pool_model_id`, and the provider-local served label rides
in the settlement metadata's `execution_model_id` (SPEC-015 §N.12 item 8).
R-13.4: final receipt settlement re-reads the SPEC-042-R015 durable route
fence and the R006 label in the transaction that writes the terminal verdict
and its credit, for every loopback and `pool_manifest` route; a decided
revocation or a disputed or unverifiable label quarantines with no
buyer-final debit or provider credit, and an unreadable fence leaves the
receipt retryable. Receipt-bound usage never raises the completion count
above the ledger's byte-derived ceiling (the existing SPEC-005 clamp).

### v0.2.10

#1816 lab e2e fixes. R-13.4 states the in-flight rule precisely: an attempt
settles from its immutable route snapshot across manifest rotation and entry
removal or change, and falls back to zero only under the SPEC-042-R015
durable route fence or a real SPEC-042-R006 label mismatch. R-12 decisions
use the same fence in the hot path and in ledger recovery.

### v0.2.9

#1816 round-1 audit fixes. R-12.1 and R-12.3 now admit the SPEC-047-R011
pool-manifest identity source and SPEC-042-R016 attested members, bound as
`serving_provider_account_id`, consistently with SPEC-042-R006 (the
R015/R016 extensions live in the SPEC-042 v2 core). R-13 keeps the SPEC-015
`route_snapshot_v1` preimage byte-identical for every existing route: the new
provenance sits either outside the receipt-bound digest or in a versioned
preimage used only by routes that carry it, implementation-defined pending the
implementation slice, and reconciled with SPEC-015 §N.2 by reference. Native
`mlx_cache` pool-entry attempts keep native receipts and `coordinator_observed`.

### v0.2.8

Pool-manifest expected identity (#1816). Adds SPEC-022-R013: a route snapshot
names whether its expected artifact pair comes from the global catalog or the
route's signed pool manifest, and pool-manifest snapshots bind the exact core
digest. Equality and replay remain hash-exact; the new source makes no trust
claim beyond SPEC-042-R006 and does not make a pool model globally
`settlement_capable`.

### v0.2.7

Issue #1793 begins the SQLite-first evidence-journal stage. Every provider
credit commits with a compact immutable attempt-output event in the same money
transaction. The existing attempt-output table becomes an idempotent bounded
projection. Receipt adjudication projects matching durable evidence on demand;
transient materializer pressure defers adjudication and cannot create a
missing-evidence outcome. No payout, pricing, quarantine, or account-scope
predicate changes.

### v0.2.6

Issue #1793 completes the SQLite stop-the-bleeding contract: all expired open
pending verdicts, not only pool-labelled attempts, are closed through the
existing per-row verifier; a signed receipt already observed before the
deadline and queued for bounded persistence recovery fences the missing-
receipt writer. Audit delivery is continuously paced with capacity above the
admitted event rate, exact/stale backlog telemetry, and indexed bounded
retention. Route materialization has an outer batch ceiling. Weekly settlement
and recovery gain durable crash-resume progress without changing payout,
quarantine, or account-scope predicates.

### v0.2.5

Issue #1793 bounds SQLite evidence maintenance. Covered routing synchronously
commits the immutable route snapshot to a dedicated journal before dispatch;
primary-table materialization is digest-identical, idempotent, asynchronous,
and bounded. Materialization pressure cannot consume the independent
post-credit attempt-output write budget. Receipt-audit delivery may catch up in
bounded batches and may yield to buyer traffic only until a maximum deferral.
No settlement, quarantine, or payout predicate changes.

### v0.2.4

Rollback notes for the #1690 M9 engines. A coordinator that predates v0.2.0
also cannot load an artifact feed carrying the SPEC-023 v0.20.0
`omlx_loopback` runtime source, so the R-12.8 rollback bullet names it next
to `mlxlm_loopback`. A new R-12.8 rollback precondition: the target must
replay every runtime class ever accepted in pool manifest history. No other
change.

### v0.2.3

Delivered-only buyer debit on the gateway-to-coordinator hop and a bounded
end for the holds it creates (#1690 fake-Pearl VM e2e F-1 and review). New
normative text: R-5.6 (v0.2.3) and R-8.7.

- A negotiated response whose body the gateway could not read in full
  (`body_read_failed`: the hop broke after the body, before or while the
  finality trailers were read) is held for coordinator finality instead of
  refunded locally. The buyer, who received an error and none of the
  completion, is debited at most the verified prompt; the provider keeps the
  credit for what reached the gateway. One bounded, logged exception: when
  the gateway cannot bind the hold for reconciliation (the response carries
  no coordinator internal request id, or the reconcile candidate or the hold
  cannot be persisted), it refunds and logs an error, because such a hold
  could never settle or reach operator review.
- The same delivered bound covers every gateway-ended response whose
  candidate records what the gateway delivered: a stream the gateway ended
  `stream_truncated` (the hop broke or a frame overflowed after part was
  forwarded) or `provider_timeout` (a gateway stream timeout, or a
  coordinator 504 with nothing delivered).
- A `body_read_failed` hold whose coordinator keeps answering its own
  "finality not found" follows the #1763 not-found rule: it stays held with
  no debit or refund, is retried on backoff, and moves to operator review
  after one hour counted from the first such answer. A generic 404 never
  starts that hour.

No wire, receipt, or schema-version change: the first not-found time and the
operator-review state live in the reconcile-attempt columns #1763 added.

### v0.2.2

Delivered-only recording for negotiated gateways (#1690); adds the R-12.8
signed-finality negotiation bullet. Under R-5.6 and AC-022-54/63, a buyer is
debited, and a provider credited, only for output confirmed delivered to the
buyer. A gateway advertises on the service-token-authenticated
gateway-to-coordinator hop that it reads signed finality
(`X-MacProvider-Internal-Settlement-Trailers: 1`). For that gateway the
coordinator records a non-streaming success, its usage, and its bytes only
after the buyer write succeeded; a failed or cancelled write records a
`buyer_cancel` over an empty prefix. A non-streaming body is usable only
whole, so a native (catalog MLX) non-streaming buyer disconnect then bills
nothing, where it previously billed a byte estimate. That is the intended
delivered-only outcome, not a regression. Every finality tuple sent to that
gateway is signed with `X-MacProvider-Settlement-Finality-Mac`, an HMAC-SHA256
keyed by the trimmed gateway service token over the account, the request id,
the coordinator's `X-MacProvider-Internal-Request-ID`, and the tuple. A
non-streaming 200 always declares the tuple and MAC as trailers; an attempt
without receipt state (no route snapshot, observe mode, a keyless provider)
carries a signed `legacy` tuple, settled with local accounting exactly as a
response without finality. A stream with a route snapshot declares signed
trailers; one without carries the signed `legacy` tuple in its headers.
When the buyer response was delivered but the attempt's settlement evidence
failed (the post-delivery record or receipt ingest, including a stream's
post-stream record, `settlement_record_failed_after_delivery`; a credit whose
evidence write failed and was marked missing,
`settlement_output_missing_after_credit`; or a negotiated response,
streaming or not, that reaches the end of the handler without a tuple,
`settlement_finality_unset_after_delivery`), buyer and provider are settled
alike. Under enforce route mode (from the attempt's route snapshot, or the
enforce policy when store pressure skipped the snapshot) the provider credit
can never become payable (enforce payability needs a verified verdict and
attempt output) and is also quarantined, and the buyer gets a signed closed
refund tuple (`quarantined`, `inconclusive`); neither side is paid. A credit
whose attempt already has a closed verified verdict is never quarantined; that
buyer gets the verified finality. If the quarantine still fails after bounded
retries, the refund goes out only when the attempt has neither an attempt
output nor a verified verdict (only the in-request recorder writes an
attempt output, so that credit can never become payable); otherwise the buyer
gets an open `pending` tuple the reconciler resolves. The coordinator's
finality lookup also reports an enforce-mode credit that has no attempt
output and no verdict as closed `quarantined`
(`settlement_evidence_missing`) once its evidence deadline passes (the route
snapshot's pending deadline after the credit, or five minutes for a credit
recorded under store pressure without a snapshot), so a refund whose trailer
never reached the gateway still resolves instead of holding forever. The
coordinator's finality lookup reports such an attempt as closed
`quarantined`, so a gateway that never received the trailer (a stream it
ended, a dropped connection) still refunds instead of holding. In observe
mode, or with no route snapshot and no enforce policy, the credit stays
payable, so the buyer gets the signed `legacy` tuple and is debited locally,
the #1675 behaviour; both sides are paid. The coordinator logs the reason for
operator review. Only a 200 gets such a tuple; the gateway settles a non-200
from its headers. The gateway holds
declared finality that is missing, unsigned, or fails the MAC as
`missing_settlement_finality_trailer`; it never debits it locally. A caller
that did not advertise keeps the pre-v0.2.2 order (record before the write,
unsigned finality in headers), so each mixed gateway/coordinator version
pairing stays safe. The gateway pin `coordinator.require_settlement_trailers`
(default off), set once both sides are deployed, also holds a 200 that carries
no signed finality, closing the strip-everything downgrade; because a
negotiating coordinator signs every 200, the pin holds only a stripped
declaration or MAC. A rollback stops buyer traffic, drains gateway
settlement holds, turns the pin off, rolls back in the reverse of the
rollout order (v2 allowlists, CLI, the gateway if it must go, then the
coordinator), then resumes traffic.

Real-engine e2e findings (2026-09-25,
`docs/runbooks/runtime-agnostic-e2e-evidence-2026-09-25.md`) close four
gaps inside v0.2.2, with no receipt tuple or wire change:

- R-5.6 on the gateway-to-buyer hop (E2E-F4): the coordinator's verified
  finality counts output delivered to the gateway. When the gateway ends a
  stream itself because the buyer disconnected or a buyer write failed, the
  buyer is debited no more completion than the gateway delivered to the
  buyer (the smaller of the two figures); the provider stays credited for
  the prefix delivered to the gateway, which its receipt binds.
- R-8.4 (E2E-F5): a closed verified verdict whose attempt's ledger credits
  the coordinator had all quarantined for a ledger-validity reason (not a
  receipt trust failure; for example `invalid_cached_prompt_tokens`) is
  reported by the finality lookup as closed `zero_settled` with a `valid`
  receipt result, reason `verified_receipt_credit_quarantined`: the buyer is
  refunded and the provider credit stays zero, never an error that holds the
  reservation forever.
- R-12.8 (E2E-F10): the coordinator selects an external-runtime pool member
  only for a request whose caller negotiated signed settlement finality; any
  other caller (an older gateway) fails closed before dispatch, so the
  rollout order no longer depends on operator discipline alone.
- R-12.8 rollback (E2E-F11): a coordinator older than v0.2.0 refuses to
  start on an artifact feed carrying a gguf `huggingface_revision` source
  (`file_path`) or an `mlxlm_loopback` runtime source, so the coordinator
  rollback first installs a feed set it can load.

Observe mode keeps the R-7.7 local fallback rules (E2E-F8): the buyer is
debited by gateway accounting while the coordinator credits the provider by
its own figures, and the two can differ (the SPEC-005 prompt bound, a buyer
disconnect, a gateway-truncated stream). That divergence is the documented
observe-mode behaviour, not an enforce-mode settlement.

### v0.2.1

Conformance tracking only (#1690). R-3.4.2, the `pool_operator_attested`
exception to R-3.4.1, is a conformance obligation of `SPEC-022-R012`
(pending), not of `SPEC-022-R003`. R-3 keeps its native-path obligations,
which the signed 2026-09-18 JOURNEY-BUYER-PAID-PATH evidence covers, so
`SPEC-022-R003` stays conformant. No requirement text or obligation changes.

### v0.2.0

Pool-aware settlement eligibility (#1690 M3; normative text only). Adds
requirement group R-12 (`SPEC-022-R012`). A route snapshot gains a
`runtime_source` member, bound into the digest only when non-empty (the
`pool_id` pattern), so global and native-pool digests stay byte-identical.
Adds the settlement usage source `pool_operator_attested`, distinct from
`coordinator_observed`, for an attempt served by an allowlisted external
runtime on a SPEC-042 Trusted Pool route under the SPEC-042-R006 conditions.
R-3.4.2 makes it the single, bounded exception to R-3.4.1. It still needs a
verified v0.4 receipt with an exact usage match, and SPEC-005 arithmetic and
ceilings are unchanged. A disputed pool label or a global route gets zero
billable. No v0.4 receipt tuple change; SPEC-008 `attestation_tier` unchanged.
R-12.8 fixes the rollout order (coordinator, gateway, then CLI, then v2
allowlists), records a billing compatibility floor, and makes a downgrade to a
pre-v0.2.0 coordinator fail closed behind the `coordinator
pool-rollback-preflight` gate.

### v0.1.9

Issue #1689: adds R-2.7. Under `enforce`, a session that is not bound to a
BYOM candidate and whose served model has no Tier-2 route-snapshot material in
the network catalog is excluded from covered paid routing (every candidate,
pinned, and slot-queue path), because the pre-dispatch route snapshot must fail
for it; buyers get a retryable `no_provider_available` (or
`pool_settlement_mode_unsatisfied` for a pool that requires enforce) instead of
`route_snapshot_failed`; routing telemetry counts these exclusions as
`catalog_material_missing`; `/poolz.routing_eligible` applies the same
verdict. `/v1/pool/check` readiness names the closed hold
`buyer_serving_hold: catalog_material_missing` only to a session whose CLI
advertised `tier2_capabilities.catalog_material_hold_v1` (SPEC-001 v1.9.21), and
keeps the pre-R-2.7 verdict for any other session until the fleet floor
advertises the capability. SPEC-022-R002 returns to `pending` until a signed
enforce-mode journey covers AC-022-65. `off`/`observe` behavior,
the route-snapshot tuple, and settlement are unchanged.

### v0.1.8

SPEC-041 composition: relay-blind pilot reservation/admission MUST fail before quota when effective settlement mode is `enforce`; no per-request exemption or global weakening is allowed. Under `off`/`observe`, ordinary SPEC-005 settlement, provider earnings, payment, and payout readiness proceed normally, but relay-blind rows remain explicitly excluded from positive receipt claims, mirrored/verified status, SPEC-022 verified-work rewards, and positive verified-work aggregates. No v0.4 receipt tuple or settlement-finality change.

### v0.1.7

Disclosure-only clarification for issue #969: R-10.5 and AC-022-62 now state
that the shipped transparent streaming failover boundary is pre-commit only.
After the first buyer-visible SSE event, provider disconnects terminate the
stream with `provider_disconnected`; any future post-commit resume/failover
protocol must preserve per-attempt receipt binding and no double-charge of
overlapping output. No settlement runtime behavior changes.

### v0.1.6

Editorial, non-normative: registers the conformance-unit requirement IDs
`SPEC-022-R001`..`SPEC-022-R011` (one per normative requirement group R-1..R-11; v0.2.0 adds `SPEC-022-R012` for R-12)
in `specs/CONFORMANCE.json` and anchors each ID in the corresponding `### R-N`
requirement-group header under `## Normative requirements`. No requirement text, obligation, or
observable contract changes; this only migrates SPEC-022 out of the
`requirement_id_migration: pending` state so governance declarations can cite
verified-model-settlement requirements.

### v0.1.5

Amends "Known limitations (B)" (runbook item 19): the effective per-request
deadline is authoritatively recoverable from
`settlement_route_snapshots.pending_deadline_seconds` (the coarse
`route_snapshot_policy_version` literal does not track a runtime SIGHUP of
`settlement.pending_deadline_seconds`). Reporting that needs the effective
deadline MUST read/group by that column; the `settlement_verdict_counters`
diagnostics now disaggregate by it (resolved via `route_snapshot_digest`) so
counters are no longer merged across deadline regimes under one policy version.
No settlement-correctness change; the SPEC-022 R-1.1 authoritative policy object
remains the deferred follow-up.

### v0.1.4

Minor-only closure pass after ADVERSARIAL VERIFICATION round 4 returned
0 critical and 0 major findings:

- Requires covered ledger and settlement rows to persist request-start
  `policy_version` and `mode`.
- Splits canonical-hash mismatch from canonical-hash-unavailable acceptance
  coverage.
- Defines receipt-selection behavior for multiple receipts on the same pending
  attempt.
- Adds pre-enforce payout-ready backlog classification coverage.
- Pins pending-deadline timing to terminal-state timestamps.
- Adds provider-side late-receipt disclosure and failover billing disclosure.

### v0.1.3

Round-3 audit fix pass after CODE, SECURITY, ARCHITECT, and PRODUCT DESIGN
CRITIC lanes met the lock bar, but ADVERSARIAL VERIFICATION returned three
major findings:

- Makes quarantine terminal. A late valid receipt cannot resurrect a
  deadline-quarantined row, re-debit the buyer, or credit the provider.
- Defines covered streaming failover as per-attempt settlement. Buyer debit is
  the sum of verified billable per-attempt prefixes; unverified prefixes cannot
  be charged or paid.
- Requires per-terminal-state streaming acceptance rows instead of a grouped
  partial-output AC.
- Adds AC coverage for receipt-key substitution, concurrent settlement-worker
  idempotency, quota-hold disclosure, and partial-usage authority.

### v0.1.2

Round-2 audit fix pass after CODE and SECURITY returned minor findings,
ARCHITECT returned ready-to-lock, and Claude subscription-cli ADVERSARIAL
VERIFICATION and PRODUCT DESIGN CRITIC lanes returned blocking findings:

- Adds explicit buyer-disclosure limits for provider-reported model-hash
  measurement. SPEC-022 binds the provider-reported request-start hash to the
  signed catalog and settlement receipt; it does not detect a provider that
  falsifies its own hash measurement.
- Defines `zero_settled` buyer reservation handling.
- Requires prompt/output hash comparison against persisted canonical request
  and delivered-output hashes.
- Broadens streaming partial-settlement rules beyond buyer cancel to every
  partial-output terminal state.
- Expands acceptance criteria for model-substitution, mid-request hash drift,
  policy-source failure, receipt replay, non-streaming missing receipts,
  buyer-retrieval independence, route-valid catalog expiry, direct payout
  bypasses, audit completeness, and rollout transition edges.

### v0.1.1

Round-1 audit fix pass after CODE, SECURITY, and ARCHITECT lanes returned
blocking findings:

- Defines SPEC-022 as the settlement gate only. Receipt wire shape,
  streaming receipt delivery, verifier semantics, and receipt versioning must
  be owned by a locked SPEC-015 v0.4 or successor receipt spec before
  SPEC-022 can enter enforce mode.
- Requires a settlement-capable receipt profile for both non-streaming and
  streaming requests. SPEC-015 v0.3 receipts do not bind request attempt or
  terminal state, so they are not sufficient for positive settlement under
  SPEC-022.
- Adds an authoritative `verified_model_settlement` policy surface with
  route-time policy snapshots.
- Pins catalog verification to an immutable route-time snapshot instead of an
  ambiguous "active catalog" at settlement time.
- Separates internal settlement verification from optional buyer receipt
  retrieval.
- Excludes all non-verified receipt outcomes from provider credit aggregates,
  earnings APIs, payout readiness, and admin money-positive bypasses.
- Adds rollout, rollback, direct-entrypoint, catalog-rotation, pending-deadline,
  and buyer-debit invariants.

### v0.1

Initial draft.

## Goal

SPEC-022 defines the first product-wide trust floor for paid MacProvider
traffic:

> A paid request may finally debit the buyer and positively settle for the
> provider only when the request was routed under a catalog-verified
> provider/model snapshot and the completed request has a settlement-capable
> provider-signed receipt that matches that route-time snapshot.

This SPEC composes existing model-catalog, warm-swap, receipt, gateway,
billing, and payout contracts into one launch gate. It does not replace those
specs. It states when their combined behavior is strong enough to make a
buyer-facing model-integrity claim and when money may flow to a provider.

## Non-goals

- Hardware attestation.
- Runtime binary attestation.
- Provider-private prompts or buyer-to-provider end-to-end encryption.
- Malicious-provider output-quality guarantees.
- Replacing SPEC-008 Pillars B, C, or D.
- Replacing SPEC-015 receipt cryptography or verifier ownership.
- Changing provider reward rates or model prices.
- Defining a second buyer protocol.

## Product claim

When SPEC-022 is enforced for a model and entrypoint, MacProvider MAY claim:

- The paid request was routed only to a provider whose request-start loaded
  model hash matched the signed catalog entry pinned in the route-time
  verification snapshot.
- Buyer final debit and provider positive settlement required a
  settlement-capable provider-signed receipt that bound request identity,
  route attempt, model id, model hash, prompt hash, output hash, usage fields,
  provider receipt-key identity, terminal state, timestamp, receipt version,
  and the route-time verification snapshot.
- Settlement rejected or quarantined requests whose receipt was missing,
  malformed, unsigned, legacy, hashless, request-mismatched,
  terminal-state-mismatched, or catalog-mismatched.

MacProvider MUST NOT use SPEC-022 to claim:

- Provider hardware was attested.
- The provider binary was attested.
- A provider that falsifies its own loaded-model hash measurement is detected by
  SPEC-022. The SPEC-022 claim binds the provider-reported request-start hash to
  the signed catalog and settlement receipt; it protects against drift,
  misconfiguration, receipt forgery, and mismatch, not against a provider that
  lies about the hash measurement itself.
- The provider could not inspect buyer plaintext.
- The provider could not produce low-quality or malicious text.
- The coordinator was unable to observe buyer plaintext.

(v0.3.0) A request that settles `relay_blind_settled` (R-14) is outside the
claim above. It was routed under the same catalog-verified model snapshot, but
its receipt binds content-free digests and provider-signed capped usage rather
than prompt and output hashes. It MUST NOT be described as verified.

## Ownership and relationship to existing specs

### SPEC-022 ownership

SPEC-022 owns the product-wide money gate:

- the policy surface for verified model settlement;
- the route-time verification snapshot required by settlement;
- the rule that non-verified receipt outcomes cannot become buyer-final,
  provider-creditable, earnings-visible, or payout-ready;
- rollout, rollback, and disclosure invariants for the gate.

SPEC-022 does not own receipt wire format or verifier implementation. It states
the minimum receipt properties required for settlement.

### SPEC-008

SPEC-008 Pillar A owns the coordinator-side model catalog and hash predicate.
SPEC-022 requires Pillar A enforcement for paid launch traffic by requiring the
equivalent of `tier2.require_hash_verified: true` for every model and entrypoint
covered by a SPEC-022 enforce policy.

SPEC-008 remains authoritative for hash-status values, catalog validation,
routing exclusion, `/v1/models` model-hash disclosure, and Pillar A audit
events.

SPEC-022 does not unlock SPEC-008 Pillars B, C, or D.

### SPEC-010 and SPEC-011

SPEC-010 owns provider-supported model declarations. SPEC-011 owns warm-swap
model-hash emission and the loaded-model state machine.

SPEC-022 requires the SPEC-011 hash path for paid traffic. A provider whose
request-start model hash cannot be determined MUST NOT receive positive
provider settlement for that request.

### SPEC-015 or successor receipt spec

SPEC-015 v0.3 owns the current non-streaming receipt shape and verifier
semantics for `model_hash` and `receipt_version`.

SPEC-015 v0.3 receipts are not settlement-capable for SPEC-022 because they do
not bind request id, route attempt, terminal state, or the route-time
verification snapshot. They MAY be used in observe mode and buyer-side
verification tooling, but they MUST NOT create positive provider settlement
under SPEC-022 enforce mode.

Before SPEC-022 can enter enforce mode, a locked SPEC-015 v0.4 or successor
receipt spec MUST define the settlement-capable receipt profile for both
non-streaming and streaming requests, including wire shape, delivery/storage,
retrieval, verifier semantics, timestamp policy, retention, and versioning.

### SPEC-005 and SPEC-016

SPEC-005 owns billing, ledger rows, settlement, and quarantine semantics.
SPEC-016 owns payout readiness and payout execution.

SPEC-022 adds a product-wide precondition to buyer final debit, positive
provider settlement, earnings visibility, and payout readiness: no row may
become final/payable unless receipt verification returns `verified` under the
route-time policy snapshot for that request attempt. (v0.3.0) The single other
payable outcome is `relay_blind_settled`, under the R-7.9 binding. SPEC-005
arithmetic is unchanged for both.

### SPEC-006

SPEC-006 owns the buyer API, public disclosure language, quota reservation, and
streaming gateway behavior.

SPEC-022 requires SPEC-006 disclosure to move from "model identity is
provider-reported" to "model identity is checked against a signed catalog" only
for models, entrypoints, and traffic classes where SPEC-022 enforce mode is
actually active. If a buyer-facing surface uses the shorter word "verified," the
provider-reported-hash caveat MUST be co-located in the same view.

Buyer receipt retrieval, if exposed, is a SPEC-006 or receipt-spec surface. It
is optional for settlement. Internal settlement verification MUST NOT depend on
buyer retrieval or buyer action.

## Definitions

**Paid traffic** means a buyer request that can debit buyer quota, accrue
provider credit, appear in earnings, or enter a payout-ready ledger path.

**Paid entrypoint** means any HTTP, gateway, direct-tunnel, SDK, internal relay,
or compatibility surface through which paid traffic can enter the system.
Every paid entrypoint is in scope. An entrypoint that cannot satisfy SPEC-022
MUST be disabled for paid traffic or explicitly marked non-paid before any
SPEC-022 product claim is made.

**Request attempt identity** means the accounting identity for one provider
attempt: `account_id` or a privacy-preserving account scope, `request_id`, and
`attempt_n` or an equivalent monotonic route-attempt id.

**Positive provider settlement** means any ledger state that can increase
provider credit, rewards, payout readiness, or any downstream provider
compensation balance.

**Final buyer debit** means buyer quota or balance becoming final rather than
reserved/pending. Under SPEC-022 enforce mode, final buyer debit waits for the
same verified receipt outcome that permits positive provider settlement.

**Verified model settlement policy** means the authoritative policy snapshot
for this gate. The policy is named `verified_model_settlement` and has at least:

- `policy_version`: monotonically increasing string or integer;
- `mode`: `observe` or `enforce`;
- `enabled_at`: policy activation timestamp;
- `model_ids`: exact model ids or explicit model classes covered;
- `entrypoints`: covered paid entrypoints;
- `receipt_profile`: accepted settlement-capable receipt profile/version set;
- `pending_deadline_seconds`: receipt deadline measured from request terminal
  time, default 300 and maximum 900. This value is backed by its own
  coordinator config key `settlement.pending_deadline_seconds` (default 300,
  validated to 1..900). It MUST NOT be derived from
  `settlement.recovery_grace_seconds` (SPEC-005 recovery-grace, default 30s),
  which retains its distinct recovery-grace meaning; conflating the two would
  quarantine receipts arriving 30–300s after terminal state under `enforce`.
  The pending-deadline default 300 was introduced under route-snapshot policy
  version `spec022-prereq-v1` (bumped from `spec022-prereq-v0`, which pinned
  the prior 30s-derived deadline); existing `v0` rows keep settling under
  their original 30s deadline, only new rows adopt 300s/`v1`;
- `require_hash_verified`: always true when `mode: enforce`;
- `catalog_policy`: active catalog id/signature key rules.

The coordinator is the authoritative source for this effective policy. Gateway,
billing, payout, and disclosure surfaces MUST consume, cache, or persist the
coordinator-issued effective policy. They MUST NOT independently invent
incompatible policy state.

**Route-time verification snapshot** means the immutable settlement input
captured when a request attempt is admitted to a provider. It contains at least:

- policy version and mode;
- paid entrypoint;
- request attempt identity;
- provider id;
- provider receipt-key identity accepted for this attempt;
- provider session id or generation id when available;
- requested model id;
- catalog id;
- catalog body digest;
- catalog signature key id or public-key fingerprint;
- catalog `expires_at`;
- expected catalog model hash;
- provider-reported request-start model hash;
- SPEC-008 hash status at route time;
- route decision timestamp.

Owner specs extend this minimum with members that exist only when non-empty
and enter the snapshot digest only then: SPEC-042-R006 pool labels
(`pool_id`, `manifest_version`, `manifest_core_digest`), SPEC-047-R003
admission and artifact values, and (v0.2.0) the R-12 `runtime_source`. A
snapshot that carries none of them has the same digest as before those
extensions existed (`phase4-coordinator/internal/billing/route_snapshot.go:121-184`).

Settlement MUST verify against this snapshot, not against an unspecified
current catalog at settlement time.

**Settlement-capable receipt profile** means the receipt profile accepted by
the effective policy. It MUST bind at least:

- request attempt identity;
- provider receipt-key identity;
- requested model id;
- non-null model hash;
- prompt hash;
- output hash, including streamed output prefix for partial outcomes;
- usage fields used by buyer debit and provider settlement;
- terminal state;
- receipt version/profile;
- unix timestamp;
- route-time verification snapshot digest or equivalent snapshot binding;
- provider signature.

(v0.3.0, R-14) For the relay-blind paid entrypoint
`coordinator_buyer_v1_relay_blind_chat_completions` only, the locked profile
binds the relay-blind envelope digest in place of the prompt hash and the
SHA-256 of the exact emitted response bytes in place of the output hash. No
plaintext-derived value is bound (R-14.4).

**Receipt verification outcome** has exactly these SPEC-022 settlement values:

- `verified`: buyer final debit and positive provider settlement may proceed;
- `pending`: receipt or internal verification not available before the pending
  deadline;
- `quarantined`: trust failure, including missing, invalid, legacy, hashless,
  request-mismatched, route-snapshot-mismatched, terminal-state-mismatched,
  catalog-mismatched, or expired-policy receipt;
- `zero_settled`: verified non-creditable terminal outcome where no provider
  credit is owed;
- (v0.3.0) `relay_blind_settled`: a content-free relay-blind attempt whose
  `relay-blind-settlement-v1` receipt passed every R-14 check. Buyer final
  debit and positive provider settlement may proceed for that attempt only
  (R-7.9). It is not `verified` and makes no verified-work claim.

`zero_settled` MUST NOT be used for receipt trust failures.
`relay_blind_settled` MUST NOT be recorded for any attempt outside R-14.

**Terminal-state timestamp** means the timestamp at which the gateway or
coordinator records the terminal state for deadline calculation. For streaming:
normal completion is the observed `[DONE]`; provider error is the accepted
provider error terminal frame or response; buyer cancel is the observed buyer
cancel signal; gateway timeout is the timeout firing time; upstream transport
disconnect is the connection-close observation time.

**Completed streaming request** means a streaming request that reached a
terminal state: normal `[DONE]`, provider error, buyer cancel, transport
disconnect, or gateway timeout. Every terminal state that can create final buyer
debit or positive provider settlement requires a receipt binding that terminal
state and terminal-state timestamp.

## Normative requirements

Requirement IDs `SPEC-022-R001`..`SPEC-022-R014` are the conformance units and
map one-to-one to the top-level requirement groups R-1..R-14 below; the `R-N.M`
sub-clauses are the normative obligations within each group. The IDs are
registered in `specs/CONFORMANCE.json`.

### R-1. Policy authority and mode (SPEC-022-R001)

R-1.1. Implementations MUST expose exactly one authoritative
`verified_model_settlement` policy surface from the coordinator.

R-1.2. Default mode is `observe`. `observe` MAY compute verdicts and emit audit
events, but MUST NOT change buyer debit, provider credit, earnings, payout
readiness, or buyer-facing verification claims.

R-1.3. `enforce` MUST fail startup or refuse activation unless:

- all covered models have an active signed catalog entry;
- the effective policy requires hash-verified routing;
- all covered paid entrypoints can receive and persist the policy;
- a locked settlement-capable receipt profile exists for every covered request
  mode, including streaming;
- billing and payout storage can exclude every non-`verified` outcome; and
- disclosure surfaces can distinguish observe from enforce.

Activation refusal MUST identify the unmet precondition or preconditions.

(v0.3.0, conformance obligation of `SPEC-022-R014`) For the paid entrypoint
`coordinator_buyer_v1_relay_blind_chat_completions`, the locked
settlement-capable profile is the SPEC-015 `relay-blind-settlement-v1`
receipt, for streaming and non-streaming requests. A coordinator that cannot
create R-14 snapshots, ingest that profile, and run the R-14 verifier MUST
keep refusing relay-blind traffic under `enforce`. It MUST NOT activate
`enforce` by exempting relay-blind traffic from coverage.

R-1.4. Product launch traffic that claims verified model integrity MUST run
under `mode: enforce`.

R-1.5. All services that handle covered traffic MUST record the effective policy
version and mode on request, ledger, settlement, and audit records they create.
Settlement and rollback decisions MUST read the row's stored request-start
policy version and mode, not the current effective policy. If a service cannot
obtain the effective policy, it MUST fail closed for paid traffic covered by the
claim.

### R-2. Entrypoint and routing preconditions (SPEC-022-R002)

R-2.1. Every paid entrypoint is either covered by SPEC-022 enforce mode,
disabled for paid traffic, or explicitly excluded from the product claim and
incapable of creating paid ledger rows.

(v0.3.0, conformance obligation of `SPEC-022-R014`) Under `enforce`, the
relay-blind entrypoint `coordinator_buyer_v1_relay_blind_chat_completions` is
covered through R-14. R-2.2 to R-2.7 apply to it unchanged, with the same
predicates and the same lookup as plaintext routing. The SPEC-041 envelope
names the canonical model and the provider model; the route snapshot model is
the selected session's served model, and the two MUST agree under the
SPEC-041-R005 catalog alias. Relay-blind traffic gets no relaxation of
hash-verified routing, warm-swap fail-closed, or catalog-material presence.

R-2.2. Every model eligible for paid traffic under SPEC-022 MUST have an active
signed catalog entry at route time. The catalog MUST be signature-valid and not
expired at route time.

R-2.3. The coordinator MUST route covered paid requests only to provider/model
pairs whose current hash status is `hash_verified` under SPEC-008.

R-2.4. Providers with `uncatalogued`, `catalog_unavailable`, `hash_mismatch`,
`hash_invalid`, missing, empty, stale, or ambiguous model-hash state MUST be
excluded from covered paid routing.

R-2.5. Warm-swap transitions MUST be fail-closed. A provider that is loading,
draining, or has not yet emitted the post-swap verified hash MUST NOT be
eligible for covered paid routing for the target model.

R-2.6. "Eligible" in SPEC-022 means "passes the SPEC-022 verified-model
predicate." Ordinary routing filters still apply, including provider readiness,
auth state, slots, model support, context limits, breaker state, quota policy,
and sticky-affinity rules.

R-2.7. Under `mode: enforce`, a provider session that is not bound to a BYOM
admission candidate (SPEC-047) and whose served model has no Tier-2
route-snapshot material in the active signed network catalog MUST be excluded
from covered paid routing on every selection path (candidate filter, hard pin,
and slot queue), because the route-time snapshot of R-3.1 cannot be created
for it. Routing and the pre-dispatch snapshot guard MUST derive "material
present" from the same lookup (served model plus admitted row digest), so the
two cannot disagree; the pre-dispatch guard remains the fail-closed backstop.
A BYOM-bound session keeps its own SPEC-047 fail-closed rule. Under `off` or
`observe`, and when the settlement store is unavailable, R-2.7 does not apply.
Routing-decision telemetry counts an R-2.7 exclusion as
`catalog_material_missing`, separate from `receipt_key_missing` (R-2.4/R-2.5),
attributing each provider by the reason the route-snapshot gate rejected that
provider for, never from another provider's evaluation in the same pass; the
buyer response and eligibility are the same for both.

Operator and public routability projections that claim a session is
buyer-routable, such as the provider server's `GET /poolz` `routing_eligible`,
MUST apply the same R-2.7 verdict routing applies, taken from the buyer
router's predicate rather than re-derived. The FR-CAN22 last-provider canary
floor does not consult R-2.7, so the gate never changes canary degradation.

The coordinator's `GET /v1/pool/check?details=readiness` verdict applies R-2.7
as follows. When R-2.7 is the only reason the session is not buyer-serving, and
the session's CLI advertised `tier2_capabilities.catalog_material_hold_v1` in
its `auth_request` (SPEC-001 v1.9.21), the response MUST carry
`buyer_serving: false` with `buyer_serving_hold: catalog_material_missing`.
For a session that did not advertise the capability, the response MUST keep the
verdict it would have had without R-2.7: deployed CLIs drop an unknown hold and
treat an authoritative `false` without a known hold as a websocket reconnect,
which cannot clear missing catalog material and would only churn the session.
This compatibility exception affects the readiness report only; routing still
excludes the session. `details=deployment` (operator evidence) reports the
honest R-2.7 verdict. The exception is transitional. It is retired, by a
SPEC-022 revision that removes this paragraph, once the SPEC-020 fleet floor
(the oldest provider binary the coordinator still accepts for buyer serving)
is a version that advertises `catalog_material_hold_v1`, so no session the
coordinator can route is still owed the legacy verdict. Fleet adoption of the
capability, the share of connected sessions whose `auth_request` advertised
it, is the tracking signal.

### R-3. Route-time verification snapshot (SPEC-022-R003)

R-3.1. For every covered request attempt, the coordinator MUST create and
persist a route-time verification snapshot before forwarding work to the
provider.

(v0.3.0, conformance obligation of `SPEC-022-R014`) A relay-blind attempt's
snapshot carries `paid_entrypoint:
coordinator_buyer_v1_relay_blind_chat_completions` and `prompt_hash_basis:
relay_blind_envelope_digest_v1`. Its `prompt_hash` member holds the lowercase
hex SHA-256 of the exact relay-blind envelope bytes the coordinator received.
This value is the same 32 bytes as the SPEC-041 `envelope_digest`, re-encoded
as hex. It is not a plaintext prompt hash, and no consumer may compare it with
one. The basis label is a member of the digested `route_snapshot_v1` object,
so a snapshot cannot change basis without changing its digest. A plaintext
attempt MUST NOT carry this basis, and a relay-blind attempt MUST NOT carry
`coordinator_prompt_canonical_v1`.

R-3.2. The snapshot MUST be immutable for the request attempt. Catalog rotation,
catalog rollback, provider reconnect, warm-swap, or delayed receipt arrival MUST
NOT change the snapshot used by settlement.

R-3.2.1. A covered request MUST synchronously commit its immutable route
snapshot to the dedicated route-snapshot journal before provider dispatch.
Primary snapshot-table materialization MAY be asynchronous, but it MUST be
digest-identical, idempotent, bounded by batch and deadline, and MUST NOT delay
dispatch after the journal commit. The journal remains the recovery authority
until materialization succeeds. Materialization MAY yield during active buyer
traffic only until its configured maximum deferral.
Each materializer invocation MUST also have a fixed maximum number of batches;
remaining journal rows stay authoritative for a later invocation. Pending
journal selection MUST use an indexed keyset path. Once a row is materialized
and verified, R-15.10 bounds how long its journal copy stays.

R-3.2.2. The provider-credit transaction MUST atomically append its compact
immutable attempt-output event to the money database's evidence journal. Crash
before commit loses the credit and event together; crash after commit preserves
both. The event key `(account_scope, request_id, attempt_n, provider_id)` MUST
be idempotent, and a conflicting payload for that key MUST fail closed. The
compact event MUST retain output hashes and range/terminal metadata but MUST
NOT persist raw provider output content.

The existing attempt-output table MAY be materialized asynchronously. Pending
selection MUST use an indexed keyset; each invocation MUST be bounded by row
count and deadline; retries MUST preserve the authoritative journal row.
Receipt and missing-receipt adjudication MUST attempt matching materialization
before loading evidence. A durably journaled event that is temporarily blocked
from projection MUST defer adjudication and MUST NOT be marked missing. An
immutable projection conflict MUST remain retained and observable. Route-
snapshot or other maintenance pressure MUST NOT erase or rewrite the event.
An indexed bounded retention pass MAY delete only materialized non-poison rows
older than the configured audit retention window; pending and poison rows MUST
remain retained.

R-3.3. Settlement MUST verify:

`receipt.model_hash == route_snapshot.provider_reported_model_hash == route_snapshot.expected_catalog_model_hash`.

R-3.4. Settlement MUST verify that the receipt binds the same request attempt,
provider receipt-key identity, terminal state, usage, and route snapshot as the
ledger row.

R-3.4.1. Usage fields used for buyer debit or provider settlement MUST be
derived from or cross-checked against coordinator/gateway-observed canonical
request and output state under the applicable SPEC-005 settlement rules.
Provider-signed usage fields alone are not sufficient for positive settlement.

R-3.4.2. (v0.2.0) The single exception to R-3.4.1 is an attempt that
satisfies R-12 and carries usage source `pool_operator_attested`. Its usage
is the pool operator's own reported usage, which the serving provider signs
in its v0.4 receipt, trusted administratively under the SPEC-042 pool policy.
The SPEC-005 ceilings still bound it (R-12.4). No other attempt may rely on
this exception. (v0.2.1) R-3.4.2 is a conformance obligation of
`SPEC-022-R012`, not of `SPEC-022-R003`.

R-3.4.3. (v0.3.0) The second and last exception to R-3.4.1 is a relay-blind
attempt under R-14. The coordinator cannot observe relay-blind request content,
and it cannot observe response content for the privacy class. Its usage is the
provider-signed usage in the `relay-blind-settlement-v1` receipt. That usage
settles only when all of the following hold:

- `prompt_tokens` equals the `input_tokens` of the persisted SPEC-041-R005
  `validated` evidence for the same attempt, and is no greater than the
  buyer-declared `input_token_upper_bound`;
- `completion_tokens` equals the bounded completion the coordinator recorded
  from the terminal evidence, and is no greater than the buyer-declared
  `max_output_tokens`;
- `total_tokens` equals their sum, and both bounds equal the reservation and
  dispatch-context values; and
- the ledger row records exactly that usage.

The SPEC-005 ceilings still bound the result. No other entrypoint or attempt
may rely on this exception. R-3.4.3 is a conformance obligation of
`SPEC-022-R014`, not of `SPEC-022-R003`.

R-3.5. Settlement MUST compare receipt `prompt_hash` and `output_hash` against
persisted canonical hashes for the exact request attempt: the buyer request
payload as normalized by the coordinator/gateway, and the delivered response or
streamed output prefix used for buyer debit and provider settlement. If either
canonical hash is unavailable or mismatched, the row MUST be quarantined.

(v0.3.0, conformance obligation of `SPEC-022-R014`) For the relay-blind
entrypoint, two content-free digests replace the prompt and output hashes:

- the envelope digest, which MUST equal the snapshot `prompt_hash` under basis
  `relay_blind_envelope_digest_v1`;
- the response-body digest: the SHA-256 of the exact response bytes the
  provider emitted for the attempt and the coordinator received, and the byte
  count. These are the concatenated `inference_response_chunk.data` bytes in
  `seq` order. For the privacy class those bytes are the SPEC-049 ciphertext
  frames.

If either digest is unavailable or mismatched, the row MUST be quarantined.
A relay-blind attempt MUST NOT persist or compare a plaintext prompt or output
hash.

R-3.6. Catalog expiry after route time does not invalidate an already admitted
request attempt if the snapshot proves the catalog was signature-valid and
unexpired at route time. A request routed under an expired, unverifiable, or
missing catalog MUST be quarantined and MUST NOT final-debit the buyer or pay
the provider.

### R-4. Receipt requirement (SPEC-022-R004)

R-4.1. Every covered paid request that completes with any buyer-debitable or
provider-creditable outcome MUST produce a settlement-capable provider-signed
receipt.

R-4.2. A receipt with `model_hash: null` MUST NOT produce final buyer debit or
positive provider settlement.

R-4.3. A legacy receipt version, including SPEC-015 v0.3 or earlier, MUST NOT
produce final buyer debit or positive provider settlement under enforce mode
unless a locked successor receipt spec explicitly upgrades that version into
the settlement-capable profile.

R-4.4. A valid provider signature is necessary but not sufficient. The
settlement verifier MUST also check catalog snapshot match, request attempt
identity, provider receipt-key identity, terminal state, timestamp policy, usage
binding, and route-snapshot binding.

R-4.4.1. A receipt signed by a provider receipt-key identity other than the
identity pinned in the route-time snapshot for that attempt MUST be quarantined.

R-4.5. Receipt timestamp policy is owned by the settlement-capable receipt
profile, but SPEC-022 requires it to be strict enough to prevent replay across
request attempts and settlement windows. Clock-skew warnings alone are
insufficient for positive settlement.

R-4.6. Receipt selection is terminal per request attempt. The first receipt for
an attempt that reaches a terminal verifier outcome (`verified`, `quarantined`,
or `zero_settled`) closes the row for SPEC-022 money movement. Subsequent
receipts for the same attempt MUST be idempotent no-ops or rejected and MUST NOT
change buyer debit, provider credit, payout readiness, or settlement outcome.

R-4.7. (v0.3.0, conformance obligation of `SPEC-022-R014`) R-4.1 to R-4.6
apply to the relay-blind entrypoint with the SPEC-015
`relay-blind-settlement-v1` profile as its only settlement-capable receipt.
That receipt is signed with the provider's SPEC-015 receipt key, the key
pinned in the route snapshot. It is never signed with the SPEC-041 relay-blind
identity key, and evidence signed by that identity key is never a receipt. A
SPEC-015 v0.4 receipt on a relay-blind attempt, or a `relay-blind-settlement-v1`
receipt on any other attempt, MUST be quarantined. A receipt with a null
model hash is a trust failure as R-4.2 states. `relay_blind_settled` is a
terminal verifier outcome for R-4.6.

### R-5. Streaming receipts (SPEC-022-R005)

R-5.1. Streaming requests are first-class paid traffic. They MUST satisfy the
same settlement-capable receipt requirement as non-streaming requests before
final buyer debit or positive provider settlement.

R-5.2. Implementations MUST define and ship a streaming receipt delivery and
internal verification path in a locked receipt spec before SPEC-022 can enter
`mode: enforce`.

R-5.3. The streaming receipt path MUST NOT require non-standard SSE events that
break common OpenAI-compatible streaming clients.

R-5.4. Internal settlement verification MUST NOT depend on buyer retrieval or
buyer action. Buyer-authenticated receipt retrieval MAY exist, but it is an
optional API surface separate from the internal money gate.

R-5.5. A streaming receipt MUST bind the terminal state. Terminal states MUST
distinguish at least:

- normal completion;
- provider error;
- buyer cancel;
- gateway timeout;
- upstream transport disconnect.

R-5.6. If any partial-output terminal state can create positive provider
settlement or final buyer debit for partial work, including buyer cancel,
provider error, gateway timeout, or upstream transport disconnect, the receipt
MUST bind the delivered output prefix and partial usage that settlement uses. If
that binding is unavailable, the row MUST remain pending until deadline, then
become quarantined with buyer reservation released and no provider credit.
Partial usage used for buyer debit or provider settlement MUST be derived from
or cross-checked against the coordinator/gateway-observed delivered prefix and
the settlement usage rules. Provider-signed usage fields alone are not
sufficient for partial-output settlement. (v0.2.0) The R-3.4.2 exception
applies here too: for an attempt that satisfies R-12, the partial usage is the
`pool_operator_attested` usage the receipt signs, which MUST equal the recorded
expected usage exactly and stays bounded by the SPEC-005 ceilings.
(v0.2.2) The delivered prefix the coordinator observes is the one delivered
to the gateway. When the gateway ends a stream itself because the buyer
disconnected or a write to the buyer failed, the buyer's final debit MUST NOT
exceed the completion the gateway delivered to the buyer: the gateway debits
the smaller of the verified completion and its own delivered completion,
with the verified prompt. Provider settlement stays the verified figure for
the prefix delivered to the gateway, which the receipt binds; the difference
is not billed to either party.
(v0.2.3) The same bound applies wherever the gateway, not the buyer, ends
the delivery short of the verified output, and its local record is what it
delivered:
- `body_read_failed`: the gateway could not read a negotiated response's
  body in full (the gateway-to-coordinator hop broke after the body, before
  or while its finality trailers were read). The gateway MUST NOT refund
  locally, because the coordinator may already have recorded the attempt as
  delivered and credited the provider; it MUST hold the reservation for
  coordinator finality and answer the buyer an error. The buyer received none
  of the completion, so its final debit is at most the verified prompt
  (a refund when finality refunds). Exception: when the gateway cannot bind
  the hold for reconciliation (the response carries no coordinator internal
  request id, or the reconcile candidate or the hold cannot be persisted), it
  MUST refund and log an error instead of holding. Such a hold could never be
  settled by finality or reach operator review (R-8.7), and a hold nothing can resolve is
  worse than this bounded, logged disagreement with a coordinator that may
  already have credited the provider.
- `stream_truncated` and `provider_timeout`: the gateway ended a stream after
  forwarding part of it because the hop broke, a frame exceeded its limit, or
  a stream timed out, or the coordinator answered 504 with nothing delivered.
  The buyer's final debit is the verified prompt plus the smaller of the
  verified completion and the completion the gateway forwarded.
In each case the provider settlement stays the verified figure for the prefix
delivered to the gateway, and the difference is billed to neither party. For
`client_disconnect`, `stream_truncated` and `provider_timeout`, the forwarded
completion is the provider-reported completion when the provider's usage
chunk was already forwarded; otherwise it is the gateway's byte-based
estimate, ceil(forwarded bytes / 4), capped at the request's completion
limit.

(v0.4.20) Streamed native `buyer_cancel`. The native receipt binds the
delivered prefix the coordinator fixed (SPEC-015 §N.7 boundary) but signs
every token the provider generated, which can exceed what reached the buyer.
When the receipt's `delivered_output_bytes` equals the coordinator's delivered
prefix, the coordinator records the signed usage as the attempt's usage and,
as its completion estimate, the completion ceiling of the generated text
(content, reasoning and tool calls) that the delivered events carried: the
text-class token ceiling plus its fixed allowance, capped at the request's
authenticated output limit and the request-log maximum. The buyer debit and the provider credit are the
verified usage with the completion clamped to that estimate and the prompt
bounded as on every attempt. End-frame usage the ledger cannot record (a
negative count, a count above the request-log maximum, or cached prompt
tokens above the prompt) is not adopted. In those cases, and when the
receipt's delivered bytes differ or the receipt does not verify, the attempt
keeps the byte estimate and settles nothing (pending, then quarantined). A
prefix whose canonical content (SPEC-015 §N.5) is empty stays
`zero_settled`, including one that delivered only reasoning. A buffered stream
keeps the byte estimate.
(v0.4.21) Provider-ended cancel. A `cancelled` end that the provider sent
while the buyer was still connected (the coordinator sent no
`buyer_disconnected` cancel) is a provider failure, not a buyer cancel, on the
streaming, buffered-stream and non-streaming paths alike. The attempt carries
terminal state `provider_error` (bound to the delivered prefix on a stream),
`fault_flag = breaker_qualifying`, and counts as a breaker fault against the
provider. A provider that cancels its own in-flight work when its drain times
out is covered by this rule. The end frame's usage and receipt are not adopted, on native and
loopback runtimes alike, and an unfinalized tool-call fragment in a streamed
prefix carries a zero completion estimate. When nothing reached the buyer, a
streamed or buffered attempt fails over like any other pre-commit provider
failure, and a non-streaming attempt answers `provider_error` like any other
provider end error. The coordinator guarantees its ledger row: that row
prices zero for both the buyer debit and the provider credit. The buyer's
final debit is zero when settlement finality is enforced, because the gateway
then holds the debit for that row. Otherwise the gateway's existing
mid-stream `provider_error` settlement applies: without finality trailers it
debits the prompt and its delivered estimate, at once in legacy mode or
through its missing-finality-trailer settlement in observe mode. If the buyer
had already disconnected when that end arrived, it is a `buyer_cancel` as
above. When the buyer disconnects at the same moment and the coordinator
still sees it connected, the provider takes the fault and the coordinator row
prices zero.

R-5.7. Synchronous buyer response completion and asynchronous receipt
verification MAY be decoupled. Until verification returns `verified`, buyer
debit remains reserved/pending and provider settlement remains pending.

R-5.8. The settlement-capable receipt profile or SPEC-005 settlement profile
MUST define the chargeability classification for every R-5.5 terminal state:
which states can be billable with a verified receipt, which states are
`zero_settled`, and which states quarantine on missing or insufficient binding.
SPEC-022 enforce mode MUST NOT activate until that classification exists for
every covered streaming terminal state.

R-5.9. Covered streaming resume or failover protocols that span multiple
provider attempts settle per request attempt. The shipped post-first-event
provider-disconnect behavior is not such a protocol: after the first
buyer-visible SSE event, provider disconnect terminates the stream with
`provider_disconnected`. If a future protocol allows one buyer request to
deliver output from multiple provider attempts, each attempt MUST have its own
route-time snapshot and settlement-capable receipt for the prefix and usage
attributed to that attempt. Buyer final debit for the request MUST equal the
sum of verified billable per-attempt prefixes. Unverified prefixes MUST NOT be
final-debited to the buyer or positively settled to any provider. Overlapping
or duplicate output across attempts MUST NOT be charged or credited twice.

### R-6. Buyer receipt retrieval (SPEC-022-R006)

R-6.1. If a buyer receipt retrieval endpoint is exposed, the requester MUST
authenticate as the account that owns the exact `(account_id, request_id,
attempt_n)` or as an operator.

R-6.2. Retrieval responses MUST NOT include raw prompts or raw outputs.

R-6.3. Retrieval responses MAY include only the receipt proof, canonical hashes,
terminal state, usage, provider receipt-key identity, route-snapshot digest,
catalog id, verifier metadata, and settlement outcome.

R-6.4. The retrieval spec MUST define retention, rate limits, idempotency,
404/403 behavior, and whether pending/quarantined receipts are visible to
buyers.

### R-7. Settlement, quarantine, and payout exclusion (SPEC-022-R007)

R-7.1. SPEC-005 settlement MUST add a receipt-verification gate before any row
can create final buyer debit, provider credit, earnings visibility, settlement
sweep inclusion, or payout readiness under SPEC-022.

R-7.2. Any row whose `receipt_verification_outcome != verified` MUST be
excluded from provider credit aggregates, earnings APIs, settlement sweeps,
`ledger_payout_ready` insertion, and SPEC-016 payout consumption. (v0.3.0) The
single exception is a `relay_blind_settled` row that satisfies R-7.9.

R-7.3. `pending` and `quarantined` rows MUST NOT enter SPEC-016 payout
readiness.

R-7.4. `quarantined` is mandatory for receipt trust failures. Missing,
malformed, unsigned, legacy, hashless, request-mismatched,
terminal-state-mismatched, route-snapshot-mismatched, catalog-mismatched, and
expired-policy receipts MUST NOT be recorded as `zero_settled`.

R-7.5. `zero_settled` is reserved for verified non-creditable terminal
outcomes.

R-7.5.1. Quarantine is terminal for SPEC-022 money movement. A receipt arriving
after a row reaches `quarantined`, including deadline quarantine, MUST NOT
transition the row to `verified`, create provider credit, create payout
readiness, or re-debit the buyer. A later operator review path, if ever allowed,
requires a separate spec and MUST NOT be automatic settlement.

R-7.5.2. Provider-facing onboarding or operating docs MUST disclose that receipts
arriving after `pending_deadline_seconds` are non-settling and non-recoverable
unless a future operator-review spec defines an explicit exception path.

R-7.6. Missing receipts MUST NOT silently fall back to provider-reported usage
or gateway byte estimates under enforce mode.

R-7.7. Existing SPEC-005 and SPEC-006 fallback credit rules for cancel,
disconnect, or estimated usage are superseded for covered enforce-mode traffic.
Those rules MAY still run in observe mode or for non-covered traffic.

R-7.8. Operator/admin money-positive bypasses are forbidden for non-`verified`
SPEC-022 rows, including pending rows, quarantined rows, force-credit attempts,
fresh payout-ready compensation rows, and manual payout insertions. A later spec
may define an exception only with a receipt-failure-specific hold, evidence
bundle, dual-control audit trail, and explicit exclusion from automatic payout
until hold expiry.

R-7.9. (v0.3.0, conformance obligation of `SPEC-022-R014`) `relay_blind_settled`
is payable only when the closed verdict, the route snapshot it names, and the
ingested receipt all bind together:

- the snapshot's `paid_entrypoint` is
  `coordinator_buyer_v1_relay_blind_chat_completions`;
- the snapshot's `prompt_hash_basis` is `relay_blind_envelope_digest_v1`;
- the receipt profile is `relay-blind-settlement-v1`; and
- every other enforce predicate holds, exactly as for `verified`: the
  snapshot and verdict mode is `enforce`, the policy version matches the
  ledger row, the verdict is closed, and the attempt output exists and is not
  overlapping or duplicate.

Every money-movement predicate that today admits only `verified` MUST admit
`relay_blind_settled` under exactly this binding and no other way. This covers
the payable credit view, the weekly settlement sweep, the recovery
expected-credit check, the undelivered-credit quarantine guard, buyer final
debit (R-8.1), and gateway finality. A `relay_blind_settled` value on a row
whose snapshot is not bound to that entrypoint, basis, and profile is not
payable. Positive settlement MUST NOT depend on the outcome string alone.

`relay_blind_settled` is never `verified`. It MUST NOT enter any verified-work
aggregate, verified counter, verified-model disclosure, SPEC-022 verified-work
reward, reward unlock, or referral qualification. Those consumers keep
admitting only the literal `verified`. Ordinary SPEC-005 provider earnings and
SPEC-016 payout readiness include a payable `relay_blind_settled` credit.

R-7.10. (v0.3.0, conformance obligation of `SPEC-022-R014`) Cross-verifier
downgrade guards. The SPEC-015 v0.4 verifier MUST quarantine any attempt whose
route snapshot carries `prompt_hash_basis: relay_blind_envelope_digest_v1` or
the relay-blind entrypoint, before comparing any hash. The
`relay-blind-settlement-v1` verifier MUST quarantine any attempt whose
snapshot carries a different basis or entrypoint. Neither verifier may return
the other's positive outcome. A quarantine under this rule is a receipt trust
failure (R-7.4).

### R-8. Buyer debit semantics (SPEC-022-R008)

R-8.1. Covered traffic uses reservation-first buyer accounting. Buyer quota or
balance may be reserved while the request runs, but final debit MUST wait for
`receipt_verification_outcome == verified`. (v0.3.0) For an R-14 attempt,
final debit waits for `relay_blind_settled` under R-7.9 instead. The gateway
MUST final-debit on `relay_blind_settled` only for a request it admitted as a
relay-blind execution, and MUST refund any other request that reports it.

R-8.2. If receipt verification reaches `quarantined`, the buyer reservation MUST
be released or refunded and provider credit MUST remain zero.

R-8.3. If receipt verification remains `pending` past
`pending_deadline_seconds`, the row MUST transition to `quarantined`, release or
refund buyer reservation, and keep provider credit zero. The deadline is
measured from the recorded terminal-state timestamp.
The coordinator MUST perform this transition in a bounded background sweep for
every open pending verdict, regardless of pool membership and independently of
gateway finality reads. Each selected tuple MUST be revalidated and closed
through the ordinary per-row missing-receipt writer; no bulk status update is
allowed. Exact-deadline rows remain pending until wall time is strictly later
than the deadline. A signed receipt already observed before the deadline and
queued for bounded persistence recovery MUST win over the sweep in that
process. The coordinator MUST install the in-process sweep fence atomically
with the clock sample that defines first observation; the sweep may retry after
recovery commits or exhausts.

R-8.4. If receipt verification returns `zero_settled`, the row is terminal. The
buyer final debit MUST be zero or the buyer reservation MUST be released or
refunded; provider credit MUST remain zero; and the row MUST remain excluded
from earnings, settlement sweeps, and payout readiness while included in
zero-settled counters. (v0.2.2) A closed verified verdict whose attempt's
ledger credits the coordinator had all already quarantined for a
ledger-validity reason (not a receipt trust failure; R-7.4 still governs
those) is such a terminal: the finality lookup reports it `zero_settled`
with receipt result `valid` and reason `verified_receipt_credit_quarantined`,
the quarantine stands, and the buyer reservation is refunded.

R-8.5. Buyer-visible usage and receipt-status APIs MUST distinguish pending,
verified, quarantined/refunded, and zero-settled outcomes. Buyer-facing labels
MUST make clear that `quarantined` means not charged because model-integrity or
receipt verification failed, and `zero_settled` means not charged because no
billable verified work was produced.

R-8.6. SPEC-006 quota policy MUST define aggregate reservation behavior for
concurrent covered requests, including reservation caps, admission behavior when
many agentic requests are in flight, and release behavior after terminal
outcomes. A terminal SPEC-022 row MUST NOT permanently reduce buyer available
quota through a stale reservation.

R-8.7. (v0.2.3, aligned with #1763) A `body_read_failed` hold (R-5.6) whose
coordinator never recorded the attempt (it stopped between the buyer write
and the record) gets no finality. The absence of a coordinator record is not
authority to debit or refund. Such a hold follows the general coordinator
not-found rule: it stays active and held, with no buyer debit and no refund,
is retried on the reconciler's bounded backoff, and moves to operator review
once the coordinator's own "finality not found" answer for that request has
persisted for at least one hour, measured from the first such answer the
gateway recorded for the hold (not from the reservation's creation). Any
other not-found answer (a wrong operator URL, an intermediary, a coordinator
whose settlement store is unavailable) MUST NOT start that hour; the hold is
retried on backoff instead. An operator resolves an operator-review hold.

### R-9. Rollout, migration, and rollback (SPEC-022-R009)

R-9.1. The effective policy applies by request-start timestamp and request
attempt identity.

R-9.2. Requests started before `mode: enforce` activation MUST NOT be
retroactively quarantined or reclassified by SPEC-022 unless a separate
backfill spec says so.

R-9.3. Requests started under enforce mode MUST NOT downgrade to payable solely
because the operator later rolls back to observe mode.

R-9.4. Rollback from enforce to observe affects only new request attempts.
Already-enforced pending, verified, quarantined, or zero-settled rows retain
their original policy version, pending deadline, and payout exclusion behavior.

R-9.5. Pre-existing payout-ready rows created before SPEC-022 enforce mode MUST
be explicitly classified as outside the policy snapshot. They MUST NOT be used
as evidence that SPEC-022 enforcement is active.

### R-10. Buyer disclosure (SPEC-022-R010)

R-10.1. `/v1/models` and product docs MUST distinguish:

- model identity verified against signed catalog from the provider-reported
  request-start model hash;
- provider hardware not attested;
- provider runtime not attested;
- providers that falsify their own loaded-model hash measurement are outside
  the SPEC-022 guarantee;
- prompts and outputs visible to selected provider hardware.

R-10.2. A model served by a mixed pool MUST NOT be described as fully verified
unless every provider eligible for paid traffic for that model and entrypoint
satisfies SPEC-022. A per-request verified claim is permitted for a request that
settled `verified`; a per-model "always verified" claim is permitted only when
every paid provider path for that model and entrypoint is covered by enforce
mode.

R-10.3. If observe mode is active, buyer-facing language MUST NOT claim
enforcement.

R-10.4. Disclosure MUST name any paid entrypoint excluded from the claim, or the
entrypoint MUST be disabled for paid traffic.

R-10.5. Buyer-facing disclosure MUST state that buyer cancel, gateway timeout,
provider error, or upstream disconnect can still produce a partial charge only
when a settlement-capable receipt binds the delivered output prefix and partial
usage. Buyer-facing disclosure MUST NOT describe post-commit streaming resume as
shipped unless a resume protocol exists. The shipped transparent streaming
failover boundary is pre-commit only: after the first buyer-visible SSE event,
a provider disconnect terminates the stream with `provider_disconnected`, and
the buyer may retry as a new request. Buyer-facing disclosure MUST state that
such a retry is a separate billable request with its own reservation and
settlement, and that cross-request overlapping output is not deduplicated. If a
future resume or failover protocol spans multiple provider attempts,
buyer-facing disclosure MUST state that the request is billed only for
delivered, verified output across attempts and is not double-charged for
overlapping output.

R-10.6. Buyer-facing usage and quota surfaces MUST explain that a completed
request can briefly keep quota reserved while receipt verification is pending,
and that the reservation releases or refunds on a non-`verified` terminal
outcome. (v0.3.0) The same applies to a relay-blind request, whose payable
outcome is `relay_blind_settled`.

R-10.7. (v0.3.0, conformance obligation of `SPEC-022-R014`) No buyer, provider,
operator, or public surface may report a relay-blind request, or the privacy
class, as `verified`, as verified-model settled, or as counted in a verified
aggregate. Buyer surfaces report `relay_blind_settled` as charged under the
relay-blind settlement lane: model identity is checked against the signed
catalog exactly as for plaintext routing, and usage is provider-signed and
capped by the buyer's declared bounds (R-3.4.3). The SPEC-041-R001 label
`verified_model_settlement: unavailable_for_relay_blind_request` stays true
under `enforce`.

### R-11. Audit and observability (SPEC-022-R011)

R-11.1. Every covered request attempt MUST produce a structured settlement
verdict audit event containing at least:

- policy version and mode;
- paid entrypoint;
- request id;
- attempt id or attempt number;
- redacted account identifier;
- provider id;
- provider receipt-key identity fingerprint;
- provider session/generation id when available;
- model id;
- route-time model hash status;
- route-time provider model hash;
- expected catalog model hash;
- catalog id;
- catalog body digest;
- terminal state;
- receipt profile/version;
- receipt verification outcome;
- buyer debit outcome;
- provider settlement outcome;
- payout exclusion outcome; and
- reason code on any non-verified outcome.

R-11.1.1. The receipt/verdict transaction MUST atomically enqueue its compact
audit outbox rows. Periodic delivery MUST be bounded by batch count and
deadline. Shutdown catch-up MUST stop on zero progress or its outer deadline;
it MAY consume multiple batches within that deadline. Periodic delivery MAY
yield to active buyer traffic only until a configured maximum deferral, after
which one bounded catch-up run MUST be attempted. Conflicting sink rows become
retained poison and remain observable; audit delivery is not a
provider-payability predicate.
Normal delivery MUST be continuously paced in small batches and MUST NOT wait
for buyer idleness. Its configured theoretical capacity MUST exceed the
admitted receipt-event arrival rate; staging acceptance proves sustainable
delivery rather than assuming capacity from configuration. Exact pending depth
and oldest age MUST use indexed reads. If a stats read times out, the last
successful values remain exposed together with an explicit stale flag and
sample age. Retention deletes only drained rows, in bounded indexed batches,
after the R-15.10 window; pending and poison evidence is never pruned by that
path.

R-11.1.2. (v0.4.5) Audit payload. The `settlement_receipt_verdict` payload
carries the R-11.1 fields under one name each: `route_snapshot_policy_version`,
`route_snapshot_mode`, `paid_entrypoint`, `request_id`, `attempt_n`,
`account_scope_hash`, `provider_id`, `provider_receipt_key_fingerprint`,
`provider_session_id` and `provider_generation_id` when available,
`model_id`, `spec008_hash_status`, `provider_reported_model_hash`,
`expected_catalog_model_hash`, `catalog_id`, `catalog_body_digest`,
`terminal_state`, `receipt_profile`, `receipt_version`, `settlement_outcome`
(the verification outcome), `buyer_debit_outcome`,
`provider_settlement_outcome`, `payout_exclusion_outcome`, and `reason`. It
also carries the SPEC-015 §11 scalars `route_snapshot_digest`, `model_hash`,
`prompt_hash`, `output_hash`, `usage_digest`, `received_at_unix_ms`,
`receipt_result`, `deadline_unix_ms`, `idempotency_status`,
`attempted_received_at_unix_ms`, and the outbox id. Verifier diagnostics
are `unmet_checks` (the names of the checks that did not pass, omitted when
none) and `compute_integrity_reason` when set; the full checks stay in the
verdict row. The payload MUST NOT repeat a field under a second name or
carry a value the attempt identity gives. The `settlement_receipt_ingested`
payload carries the attempt identity (`account_scope_hash`, `request_id`,
`attempt_n`, `provider_id`), `receipt_version`, `receipt_profile`,
`route_snapshot_digest`, `provider_receipt_key_fingerprint`,
`received_at_unix_ms`, and the outbox id. When an audit row for the same
outbox id already exists in the form an earlier release wrote (it carries
`attempt_id`), and every scalar of the new payload equals the old row's,
delivery treats the row as already delivered rather than as a conflict.

R-11.2. Audit events MUST NOT contain raw prompts, raw outputs, receipt
signatures, or receipt public keys unless an existing spec already permits the
field for that exact surface.

R-11.3. The system MUST expose aggregate counters for verified, pending,
quarantined, and zero-settled rows by policy version, model id, entrypoint, and
reason code. (v0.3.0) `relay_blind_settled` rows have their own counter and are
never added to the verified counter.

R-11.4. Recovery/backfill paths MUST either populate every required audit field
from persisted state or mark the row outside SPEC-022 enforcement. They MUST
NOT synthesize missing route snapshots after the fact.

### R-12. Pool-scoped settlement eligibility (SPEC-022-R012)

R-12.1. `runtime_source` on the route snapshot. For an attempt whose route
carries a SPEC-042 `pool_id` and whose selected session reports a SPEC-046-R002
loopback `runtime_source`, the route-time snapshot MUST carry that session's
coordinator-derived runtime class as `runtime_source`, captured at selection. For every other attempt
(global routes, and native sessions in a pool) the member MUST be empty. It
enters the canonical digest only when non-empty, exactly as `pool_id` does,
so global and native-pool digests are byte-identical to v0.1.8. A non-empty
`runtime_source` with an empty `pool_id`, `manifest_version`, or
`manifest_core_digest` is an invalid snapshot and MUST fail closed before
dispatch. The recorded value is the coordinator-derived runtime class of
SPEC-042-R004, never the hello value alone. Its `expected_catalog_model_hash`
is the GGUF member derived at route time by the SPEC-047-R003(iv) pool
route-time member derivation or, **[v0.2.6]** for a SPEC-047-R011 binding,
the matched SPEC-042-R015 entry's artifact hash (R-13). A snapshot with a non-empty
`runtime_source` MUST also carry `pool_generation` (the fenced pool
generation of the selection) and `pool_operator_account_id` (the pool creator account the coordinator
verified at routing). **[v0.2.6]** When the serving provider's SPEC-003
owner account differs from it, which SPEC-042-R016 permits only for an
account named in the core's `pool_attested_members/v1` extension, the
snapshot also binds that owner account as `serving_provider_account_id`
under R-13.2.
Both are digested only when `runtime_source` is non-empty, so no other digest
changes. Settlement re-evaluates R-12.3 from these values and the durable,
append-only records they name (SPEC-042-R006), never from live state.
Implementation state (#1690 M4): `RouteSnapshot` carries these members and
digests them only when `runtime_source` is non-empty
(`phase4-coordinator/internal/billing/route_snapshot.go`, `RouteSnapshot.Value`).
SPEC-022-R012 stays pending until the signed enforce-mode pool journey (#1690
M6) evidences it.

R-12.2. Usage-source vocabulary. The settlement-attempt usage source is the
closed set `coordinator_observed`, `byte_estimated`, and
`pool_operator_attested`. `pool_operator_attested` is distinct from
`coordinator_observed`. It MUST NOT be recorded, aggregated, reported, or
disclosed as `coordinator_observed`, and buyer and provider surfaces MUST NOT
describe its usage or served weights as coordinator-verified. They MUST
describe them as attested by the pool operator under the pool's signed policy.
Implementation state (#1690 M4): all three values are defined in
`phase4-coordinator/internal/billing/settlement_output.go`, and the
`settlement_attempt_outputs.usage_source` CHECK is widened to them (R-12.6a).

R-12.3. Eligibility. An attempt MAY be recorded `pool_operator_attested`
only when every SPEC-042-R006 condition holds. In short: a pool route whose
snapshot carries `pool_id`, `manifest_version`, `manifest_core_digest`, and
`runtime_source`; a current coordinator-recorded member at the fenced
generation; a durable v2 policy core for that digest that declares
`enforce` and allowlists that `runtime_source`; an expected identity from
either the SPEC-047-R003(iv) pool route-time member derivation or a current
SPEC-047-R011 pool-manifest binding (R-13); a serving provider whose owner
account is the pool creator or **[v0.2.6]** is named with that
`runtime_source` in that core's `pool_attested_members/v1` extension
(SPEC-042-R016) and bound as `serving_provider_account_id`; and a pool label
that is not disputed when the attempt is recorded. The coordinator MUST derive the source only from the
snapshot's digested values and the durable policy history they name, never
from the live registry, the provider hello, or the receipt. It MUST also
require that the snapshot's `route_snapshot_mode` is `enforce`.

R-12.4. Settlement. A `pool_operator_attested` attempt is settlement-capable
only through a verified v0.4 receipt. Every R-3, R-4, and R-7 check applies,
and the receipt's usage MUST equal the coordinator's expected usage exactly
(`tupleUsageMatchesLedger`,
`phase4-coordinator/internal/billing/settlement_verifier.go:340`). A missing
receipt stays `pending` and then `quarantined` under R-7.6; there is no
receipt-less settlement. Buyer debit and provider credit follow SPEC-005
unchanged. The completion-byte clamp and the prompt bound (SPEC-005;
`phase4-coordinator/internal/billing/formula.go:322-362`,
`phase4-coordinator/internal/billing/hotpath.go:280-298`) remain ceilings on
the credited amount and are not a trust source. The v0.4 tuple and wire are
unchanged; only the coordinator verifier's usage-source handling changes.
`tupleUsageMatchesLedger` and receipt ingestion MUST accept
`coordinator_observed`, and `pool_operator_attested` only when the attempt's
persisted route snapshot satisfies R-12.3 as re-evaluated at settlement.
Every other source stays rejected. Implementation state (#1690 M4):
`tupleUsageMatchesLedger`
(`phase4-coordinator/internal/billing/settlement_verifier.go`) rejects every
other source, and only `IngestPoolSettlementReceipt`
(`phase4-coordinator/internal/billing/settlement_receipts.go`) marks a
`pool_operator_attested` attempt cross-checked, after re-evaluating R-12.3
against the persisted snapshot digest. The generic ingestion path still marks
only `coordinator_observed`.

R-12.5. Disputed labels. An attempt whose SPEC-042-R006 pool label is
`label_disputed` when it is recorded MUST be recorded `byte_estimated`, with
zero billable usage. If a later settlement-time comparison marks a
`pool_operator_attested` attempt `label_disputed`, the attempt MUST map to
`quarantined` and MUST NOT create buyer-final debit, provider credit, or
payout readiness.

R-12.6. Global routes. An attempt served by a loopback `runtime_source`
session on a route without a `pool_id` MUST be recorded `byte_estimated`
with zero billable usage, whether or not the provider is a member of any
pool (SPEC-047-R003(iv)). Such a session MUST NOT be selected for paid
global traffic.

R-12.6a. Usage-source provenance end to end. The source is set once, per
attempt, when the attempt is recorded
(`recordSettlementAttemptOutput`,
`phase4-coordinator/internal/buyer/billing_recorder.go:747-757`). It is
persisted in `settlement_attempt_outputs.usage_source`, whose CHECK constraint
(`phase4-coordinator/internal/billing/store.go:365`) a migration MUST widen to
the R-12.2 vocabulary without rewriting existing rows. Receipt ingestion and
the verifier read it from that row (R-12.4). Every later report MUST derive
from the persisted per-attempt values and MUST NOT substitute a constant.
Request finality (`finalityTokenSource`,
`phase4-coordinator/internal/billing/settlement_finality.go`; implemented in
#1690 M4) derives its `token_source` from the persisted sources: it MUST be `coordinator_observed` when every verified
attempt of the request persisted `coordinator_observed`, and
`pool_operator_attested` when any verified attempt persisted
`pool_operator_attested`. The weaker provenance governs a request that mixes
native and pool-attested verified attempts. The same rule applies to the
overlap-blocked terminal result. Aggregates and disclosure surfaces MUST
group by the persisted source.

R-12.7. Scope. R-12 adds no receipt tuple field, no receipt-less settlement
path, and no SPEC-016 payout path. It does not change SPEC-008
`attestation_tier`, and it changes no native-session settlement.

R-12.8. Rollout and downgrade. A coordinator that predates v0.2.0 rejects
`pool_operator_attested` and recomputes a pool route-snapshot digest without
the R-12.1 members and the SPEC-042-R006 labels. It would leave any pool
attempt it still has to settle unverifiable, `pending`, or `quarantined`. It
never records a new `pool_operator_attested` attempt, so the hazard is only
the pool attempts recorded before a downgrade.

- Rollout order: deploy the v0.2.0 coordinator first, then the gateway that
  accepts `pool_operator_attested` request finality (gateway schema v14,
  `usage_events.token_source`), then the provider CLI that signs
  pool-authorized receipts (SPEC-015-R006), and only then accept a v2 policy
  core with a non-empty `runtime_allowlist` (SPEC-042-R001). A gateway that
  predates v14 (`maxKnownSchemaVersion` 13) refuses a v14 database at open
  (its schema-version gate), so a gateway rollback restores the pre-deploy
  snapshot. Roll back in the reverse order: v2 allowlists, CLI, gateway,
  coordinator. A gateway rollback is forbidden once any
  `pool_operator_attested` usage row exists, because the older gateway's
  `usage_events` CHECK cannot hold it; roll the gateway forward instead. Pool traffic MUST stay paused while the v0.2.0
  coordinator deploy can still roll back automatically, because v0.2.0
  writes the new labels on every pool route, native pools included, and an
  automatic rollback runs no gate. An old CLI against a new coordinator, and a new
  CLI against an old coordinator, both fail closed: no pool-authorized
  receipt is signed and no provider credit is created.
- Downgrade gate: a rollback to a coordinator that predates v0.2.0 is in
  contract only when `coordinator pool-rollback-preflight --config <path>`,
  run with the current binary against the live database after new pool
  traffic is stopped (every pool paused, or the trusted-pool feature
  disabled), exits 0. It exits 0 only when every pool route snapshot either
  has a closed verdict, which is final because credit syncs inside the
  verdict transaction, or has no verdict and is past its pending deadline.
  It exits 3 while any pool attempt can still reach receipt ingestion or a
  verdict update
  (`phase4-coordinator/internal/billing/pool_rollback_preflight.go`,
  `CheckPoolRollbackPreflight`). An operator MUST NOT roll back while it
  exits non-zero; the fix is to roll forward. A rollback between two
  coordinators that both implement v0.2.0 is not affected.
- Expiry sweep: a gateway retry can refund its reservation while the
  coordinator attempt it opened stays `pending`, and no later finality read
  reaches that attempt. The v0.2.0 coordinator therefore runs a bounded,
  periodic sweep, independent of gateway holds and of whether the
  trusted-pool feature is enabled, that closes every open `pending`
  verdict past its pending deadline through `RecordMissingSettlementReceipt`,
  the same terminalization a finality read applies
  (`phase4-coordinator/internal/billing/pool_settlement_expiry_sweep.go`,
  `SweepExpiredSettlementVerdicts`). It never touches a verdict still
  inside its window, and a closed verdict is never selected again. The
  downgrade gate still counts every open verdict; the sweep only makes
  expired ones close without a buyer request.
- Compatibility floor: a v0.2.0 coordinator records billing contract 2 in
  `billing_compat_floor` and refuses to open a database whose floor is above
  its own contract (`requireBillingCompatFloor`), so every later downgrade
  onto a binary that cannot read newer rows fails closed at startup. A
  coordinator that predates the floor cannot read it; the preflight gate above
  is what governs a downgrade to one.
- Signed settlement finality (v0.2.2): the coordinator uses the
  delivered-only order for a non-streaming attempt, and signs its finality,
  only when the gateway advertised `X-MacProvider-Internal-Settlement-Trailers:
  1` under the gateway service token. The header is in the internal namespace,
  so a buyer-port request carrying it without that token is refused, and the
  gateway never forwards a buyer-supplied copy. Every other caller gets the
  pre-v0.2.2 order: the attempt is recorded before the write and its unsigned
  finality travels in headers. The negotiation keeps each version pairing
  safe. An older gateway never advertises, so a v0.2.2 coordinator answers it
  exactly as before and it never sees trailer-only finality it would ignore. A
  v0.2.2 gateway reads trailer finality only when the response declares it;
  an older coordinator declares none and sends header finality, which the
  gateway still reads. For a negotiating gateway every 200 carries a signed
  tuple: declared trailers on a non-streaming 200 and on a stream with a route
  snapshot, a signed `legacy` header tuple on a stream without one, a signed
  `legacy` tuple for a non-streaming attempt without receipt state, and a
  tuple for a delivered attempt whose settlement evidence failed (the
  post-delivery record or ingest, a credit whose evidence was marked missing,
  or a negotiated response that would otherwise end without a tuple): a
  signed closed refund with the provider credit quarantined under enforce
  route mode (from the snapshot, or enforce policy under store pressure),
  also reported closed `quarantined` by the finality lookup, else the signed
  `legacy` tuple with the payable credit kept, so buyer and provider agree
  without an operator. Every gateway builder of a
  coordinator chat request, relay-blind included, advertises the capability
  with the bearer, account and request id the MAC binds. Once both
  are deployed, the gateway pin `coordinator.require_settlement_trailers:
  true` holds any coordinator 200 (streaming or non-streaming) without signed
  finality as `missing_settlement_finality_trailer`, so stripping the whole
  declaration cannot downgrade settlement to header or legacy mode. A
  rollback MUST stop buyer traffic (keeping the gateway and its reconciler
  up), drain gateway settlement holds to zero, turn the pin off, roll back in
  the reverse of the rollout order (v2 allowlists, CLI, the gateway if it
  must go, then the coordinator), and only then resume traffic; turning the
  pin off under live traffic would let stripped or unsigned responses settle
  from headers or legacy mode. The gateway accepts a tuple only
  with a valid MAC bound to the account and request id it sent and the
  coordinator's internal request id (a MAC counts as declared whether the
  declaration arrives in the Trailer header or, as a real net/http client
  sees it, as a pre-populated trailer key, and a declared MAC alone is a
  finality declaration), and holds a missing, unsigned, tampered,
  or replayed tuple as `missing_settlement_finality_trailer` (resolved by the
  reconciler; an observe-mode attempt resolves through the coordinator's
  request-scoped finality lookup). Loopback and `pool_operator_attested`
  credit are unaffected by the order: in both orders the ledger write credits
  a loopback attempt only when a receipt signed by the pinned key backs its
  usage, and otherwise records it byte-estimated with zero billable.
- External-runtime dispatch needs the negotiation (v0.2.2): the coordinator
  selects an external-runtime pool member (a SPEC-046 loopback session on a
  pool route) only for a request whose caller advertised
  `X-MacProvider-Internal-Settlement-Trailers: 1` under the gateway service
  token. For any other caller the pool's runtime allowlist is withheld for
  that request, so no such member is selectable, failover and the slot queue
  included, and the request fails closed before dispatch with 503
  `byom_non_settlement_unavailable` (or `engine_unavailable` for an explicit
  non-native engine selection) naming the missing negotiation. A gateway
  that predates v0.2.2 cannot settle `pool_operator_attested` finality, so
  without this it would hold the buyer while the provider credit is payable.
- Artifact-feed compatibility on rollback (v0.2.2): a coordinator that
  predates v0.2.0 strict-decodes the catalog artifact feed and allows only
  `mlx_cache` on an `mlx_safetensors` artifact, so it exits at startup on a
  feed that carries a gguf `huggingface_revision` source (`file_path`) or an
  `mlxlm_loopback` or (v0.2.4) `omlx_loopback` runtime source. A rollback to
  such a coordinator MUST first install a signed feed set without those
  tuples (a new catalog release
  that withdraws them), after the v2 allowlists and the CLI are rolled back;
  the operator sequence is in `docs/runbooks/trusted-pool-production-launch.md`
  section 9.
- Manifest-history compatibility on rollback (v0.2.4, #1690 M9 review M2):
  a coordinator replays every accepted `manifest_accepted` event at start
  and rejects a policy core outside its own closed SPEC-042-R001
  vocabulary, so a target that cannot read one of them disables every
  pool. Withdrawing an allowlist mints a new policy version and does not
  remove the old one from history. A coordinator rollback target MUST
  therefore be at or above the build that introduced every runtime class
  ever accepted in any pool's manifest history (`llamacpp_loopback`,
  `mlxlm_loopback`, `ollama_loopback` from #1719; `lmstudio_loopback`,
  `omlx_loopback` from #1754; `tensorfold_loopback` from the SPEC-042 0.0.45
  build; `vllm_loopback` from the 0.0.46 build), and MUST read `manifest-snapshot/v2` if any
  v2 policy core was ever accepted. The runbook's read-only step 4b check
  decides it and says STOP otherwise; the only way forward then is to roll
  the coordinator forward.
- A pool-authority read that cannot decide (a store or authority error) is
  not an eligibility verdict. Receipt ingestion returns a retryable error and
  keeps the receipt's first-observed arrival time for the retry; only a
  decided rejection leaves an attempt un-cross-checked.

### R-13. Expected model-hash source and replay (SPEC-022-R013)

R-13.1. Source. Every route snapshot has an expected model-hash source from
the closed enum `catalog | pool_manifest`. `catalog` preserves all current
behavior: the expected algorithm/hash and catalog or artifact-feed evidence
come from SPEC-010/SPEC-047, and no pool manifest may replace or repair them.
`pool_manifest` is valid only for a current SPEC-047-R011 binding on a route
to the same non-empty `pool_id`; its expected identity is the matched
SPEC-042-R015 entry's exact artifact pair in the accepted core named by the
snapshot's `manifest_core_digest`.

R-13.2. Receipt-bound digest compatibility. The SPEC-015 §N.2
`route_snapshot_v1` preimage of every route that carries no #1816 provenance
MUST stay byte-identical: no new member and no new default value. The #1816
provenance members are `expected_model_hash_source` (present only as
`pool_manifest`), `pool_model_id`, the entry's `artifact_hash_algorithm`, and
`serving_provider_account_id` (present only when it differs from
`pool_operator_account_id`, R-12.1). They are carried by exactly one of:

- (A) an immutable coordinator-owned pool-provenance record keyed by
  `route_snapshot_digest` and written in the same transaction as the
  snapshot, outside the receipt-bound digest. It binds to the receipt
  transitively through v1 members the provider already signs over
  (`model_id`, `expected_catalog_model_hash`, `pool_id`, `manifest_version`,
  `manifest_core_digest`, and for loopback `pool_operator_account_id`); or
- (B) a versioned `route_snapshot_v2` preimage, used only by routes that
  carry #1816 provenance, under SPEC-015 §N.2's `route_snapshot_v2` rule.

The choice is **implementation-defined pending** the implementation slice,
which MUST name it in this clause's implementation state before R013 leaves
pending. **Implementation state (v0.2.9): option (B).** The provenance
members are carried only by `route_snapshot_v2`
(`route_snapshot_policy_version = spec022-route-snapshot-v2`, SPEC-015 §N.2
v0.4.12): `expected_model_hash_source`, `pool_model_id`, the entry rates,
the bounds digest, the SPEC-005-R015 dispatch-frozen multiplier, provider
share, and config snapshot generation, `pool_generation` for a native route,
and, on a loopback route served under an R016 attestation only,
`pool_member_account_id` (the value of `serving_provider_account_id`); a
native `mlx_cache` route never carries it (R-13.5). A snapshot carries these
members if and only if it is pinned to v2. A gateway that
predates v2 holds v2 finality as `invalid_settlement_policy_version` while
the provider credit is payable, so v2 is negotiated like the signed
trailers: the coordinator routes a v2-pinned attempt only for a caller that
advertised `X-MacProvider-Internal-Settlement-Route-Snapshot-V2: 1` together
with the negotiated `X-MacProvider-Internal-Settlement-Trailers: 1` under the
gateway service token. For any other caller a pool-model request fails closed
before dispatch with 503 `pool_model_requires_gateway_upgrade` (no debit, no
credit), and the core's R016 attestations are withheld for the request, so no
attested member is selectable. Option (B) additionally requires a SPEC-015 §N.2 amendment that lists
the v2 members before any v2 digest is issued; option (A) needs none, because
the v1 preimage is unchanged. Under either option settlement verifies the
provenance members as strictly as digested members: a missing, mixed-source,
cross-pool, or mismatched member fails closed before dispatch, and at
settlement maps the attempt to `quarantined` with no buyer-final debit or
provider credit. A snapshot whose `model_id` is in the SPEC-042-R015 `pool/`
namespace and has no provenance is invalid.

R-13.3. Receipt tuple semantics. The SPEC-015 v0.4 tuple is unchanged. For a
`pool_manifest` attempt, `model_id` is the `pool_model_id`,
`expected_catalog_model_hash` carries the entry's artifact hash as the generic
expected model hash, and `catalog_id` / `catalog_body_digest` carry the
route-valid global catalog generation as ambient context exactly as for every
route; they are not this route's identity source, and settlement MUST NOT
look `model_id` up in that catalog. SPEC-015 defines
`expected_catalog_model_hash` as the expected hash "from the route-time
catalog snapshot"; for this source that reads as "from the route snapshot's
expected identity". This SPEC records that reading by reference, and SPEC-015
§N.2 MUST be amended to state it before R013 is promoted.

R-13.4. Equality and replay. Settlement equality is source-independent and
exact: `receipt.model_hash == route_snapshot.provider_reported_model_hash ==
route_snapshot.expected_catalog_model_hash`, and the receipt/session algorithm
MUST equal the expected algorithm. For `pool_manifest`, settlement MUST also
replay the accepted immutable core named by the snapshot and verify that the
exact entry existed there; it MUST NOT consult a current manifest to repair
missing evidence or re-price the attempt. A later manifest rotation, entry
removal, or entry change does not alter the immutable snapshot and does not
dispute its label. Only the SPEC-042-R015 durable route fence (membership,
delegation, or R016 attestation revoked, or the pool retired or frozen,
between routing and settlement, re-read inside the ledger transaction) or a
real SPEC-042-R006 label mismatch forces zero billable usage.

R-13.5. Native pool entries. A native `mlx_cache` session serving an R015 entry
that lists `mlx_cache` (SPEC-042-R004 native pool-entry path) has an empty
`runtime_source` under R-12.1, records `coordinator_observed` usage, and signs
an ordinary native receipt; only the expected identity comes from the pool
manifest under R-13.1-R-13.4. No R-12 eligibility or attribution rule applies
to it. Its route snapshot therefore carries none of `runtime_source`,
`pool_operator_account_id`, and `pool_member_account_id`, including when the
serving member is a delegated non-creator; payment attribution is the serving
provider id (`provider_id`), as on every native route.

R-13.6. Scope and migration. The source proves provenance and replayability
only. It does not call a pool artifact network-verified, does not weaken
SPEC-042-R006, does not turn a pool binding into `settlement_capable`, and does
not authorize global or cross-pool routing. Migration MUST cover inserts,
reads, digest recomputation, recovery/backfill, receipt verification, and
historical rows. A historical snapshot without provenance is `catalog`, which
is the only source that existed before this clause, and it settles only when
its existing catalog evidence validates.

### R-14. Relay-blind settlement lane (SPEC-022-R014)

R-14 (v0.3.0, #1851) makes SPEC-041 relay-blind chat, including the SPEC-049
privacy class, a covered enforce entrypoint without reading request or
response content. It changes no plaintext path. The R-1.3, R-2.1, R-3.1,
R-3.4.3, R-3.5, R-4.7, R-7.9, R-7.10, R-8.1, and R-10.7 additions marked v0.3.0
are its conformance obligations.

R-14.1. Scope. The paid entrypoint is
`coordinator_buyer_v1_relay_blind_chat_completions`. It covers every SPEC-041
relay-blind `chat_completions` execution on the global pool, with or without
the SPEC-049 marker, and (v0.4.4) every SPEC-049 privacy-class execution
scoped to a Trusted Pool under SPEC-049-R032. A pool-scoped relay-blind
snapshot carries the reservation's SPEC-042-R006 labels (`pool_id`,
`manifest_version`, `manifest_core_digest`), which enter its digest only
when non-empty, exactly as on a plaintext pool route, and the verdict row is
stamped with the R006 pool label after the verdict is written. Its
`runtime_source` is always empty (native), so `pool_operator_attested`
never applies. A plain SPEC-041 request without the SPEC-049 class is still
global-pool only (SPEC-042-R009). A relay-blind snapshot's R-13 expected
model-hash source is therefore always `catalog`, and a session bound to a
SPEC-047-R011 pool model entry is never selected for relay-blind work. Under
`enforce`, relay-blind traffic is admitted only through R-14. Under `observe`, R-14 MAY run to compute verdicts and MUST
NOT change money movement (R-1.2).

R-14.2. Dispatch prerequisites. Under `enforce`, at reservation, at consume,
and immediately before dispatch, the coordinator MUST apply to the reserved
session the same content-independent prerequisites it applies to a plaintext
covered attempt, from one shared evaluation:

- a provider receipt key pinned on the live authenticated session;
- model identity against the signed catalog, or the signed admission row
  where SPEC-047 applies;
- R-2.2 to R-2.7; and
- the session advertised `tier2_capabilities.relay_blind_settlement_receipt_v1`
  in its `auth_request` (SPEC-001-R005).

A session that fails any of them is not eligible for relay-blind reservation.
This includes every provider binary that predates the capability. Failure at
reservation returns the existing typed unavailable error before quota. Failure
after consume burns the reservation and refunds held quota under SPEC-041-R004
(SPEC-049-R013 for the privacy class), with no failover.

R-14.3. Snapshot and dispatch. The coordinator MUST commit the R-3.1 relay-blind
snapshot to the route-snapshot journal before dispatch (R-3.2.1). The
`inference_request` MUST carry the `relay_blind_settlement` metadata object
(SPEC-001-R005) bound to that snapshot. It MUST NOT carry the SPEC-015 v0.4
`settlement` object, which the provider still rejects on relay-blind dispatch.
The snapshot `request_id` is the coordinator's settlement request id, the one
the ledger row uses. It may differ from the SPEC-041 envelope `request_id`,
which the envelope digest binds.

R-14.4. Receipt. For each dispatched attempt that reaches a pinned runtime
handle with a model hash, a resolved snapshot model, and SPEC-041 `validated`
usage, the provider MUST produce exactly one SPEC-015
`relay-blind-settlement-v1` receipt, carried on the terminal
`inference_response_end` frame (SPEC-001-R005). Otherwise it withholds the
receipt (R-14.6). The receipt MUST contain no
plaintext prompt or output hash, no canary-derived or plaintext-derived value,
and no key material. The coordinator MUST NOT forward it as an
`X-MacProvider-Receipt` header.

R-14.5. Verification. The relay-blind verifier MUST return `relay_blind_settled`
only when every check below passes, and MUST quarantine on any trust failure:

- the R-7.10 basis guard;
- the signature under the snapshot-pinned receipt key (R-4.4.1);
- exact tuple equality with the ledger row and snapshot for account scope,
  request id, attempt, provider id, receipt key id, snapshot digest, mode, and
  policy version;
- the R-3.3 model-hash equality, and catalog id and body digest;
- the envelope digest, which equals the snapshot `prompt_hash`, the persisted
  SPEC-041 dispatch row, and the validated evidence;
- the execution-authorization digest, provider-binding digest, and `kid`,
  which equal the persisted dispatch row;
- the response-body digest and byte count, which equal the coordinator's
  recorded values (R-3.5);
- the terminal state and terminal timestamp, which equal the ledger row;
- usage under R-3.4.3; and
- the SPEC-015 §N.3 timestamp, replay, and deadline rules.

A receipt that passes every check, has a terminal state other than normal
completion, and has a response-body byte count of zero is `zero_settled`.

R-14.6. Missing evidence. A missing receipt follows R-7.6 and R-8.3: the
attempt is pending until the deadline, then quarantined, with the buyer
refunded and no provider credit. A receipt the provider withholds is missing
evidence. The provider withholds it for every terminal after the SPEC-041
execution claim but before a pinned model handle exists: an `open()`
decryption or validation rejection; a claimed relay-blind terminal for a
duplicate active request, a full queue, an over-limit body, or a paused or
draining provider; and a failed relay-blind prepare step. It also withholds it
for a handle with no model hash, a snapshot `model_id` that does not resolve to
the handle, or no validated usage. Duplicate-member detection on
`relay_blind_settlement` and on the receipt tuple is coordinator-side, because
the provider JSON parser cannot observe duplicate members; the verifier's
canonical-bytes check rejects a duplicated tuple member. Under `enforce` the SPEC-041-R004 and
SPEC-049-R015 `unknown_postdispatch` rule (settle known input) does not create
a payable row without a `relay_blind_settled` verdict. Under `observe` and
`off`, that rule is unchanged.

R-14.7. Partial output. R-5.5 and R-5.6 apply. The receipt binds the emitted
prefix digest, its byte count, and partial usage. The gateway delivered-only
bound applies. For the privacy class the gateway cannot count completion
tokens from ciphertext, so its forwarded-completion estimate is 0
(SPEC-049-R015) and buyer final debit for a gateway-ended privacy stream is at
most the verified prompt.

R-14.8. Rollout and rollback. The order is: coordinator with the outcome
migration, then gateway, then a provider CLI candidate that advertises the
capability. The SPEC-041 configuration guard that refuses
`relay_blind.enabled` under `enforce` MAY be lifted only in a coordinator that
implements all of R-14. A coordinator or gateway rollback target MUST read
`relay_blind_settled` and the relay-blind basis. A target that cannot read them
is not a valid rollback target; roll forward instead. A CLI rollback removes the
capability, so R-14.2 excludes that session from relay-blind work.

R-14.9. Recovery authority. A gateway recovering a relay-blind hold MUST ask
the coordinator about the attempt, never infer R-14 coverage from a response
header. The coordinator sends its internal request id on every response, so
that header proves nothing. The coordinator also sends an internal R-14
coverage marker, only after the R-14 snapshot commits. The gateway MAY keep
that marker as a hint. The hint never authorizes status-row recovery.

The finality lookup names the external request id, the internal request id
(from the hint or the SPEC-041 status row; if both are present and differ,
the gateway holds), and the attempt's provider-binding and envelope digests.
The coordinator answers coverage for that attempt:

- `enforce` when an enforce relay-blind snapshot exists for the internal id
  whose prompt hash is the supplied envelope digest (hex) and whose recorded
  provider-binding digest is the supplied one (a snapshot recorded before
  that column existed is bound instead through the attempt's request-log row
  carrying both digests); a mismatched digest is not found;
- `observe` when the attempt's request-log row carries the same external id
  and both digests, and no relay-blind snapshot exists. This covers observe
  and off; and
- not found otherwise.

The gateway MUST act only on an answer that echoes the exact non-empty
external and internal request ids it asked for. An explicit `observe` answer
permits the SPEC-041 status-row recovery, unless the hint said enforce, in
which case the gateway holds. An `enforce` answer is acted on only with
`mode_scope_complete` and mode `enforce`, under R-8.1 and R-14.6.
Every other outcome holds the reservation: not found, an error, a missing
coverage answer, or an unbound echo. Not-found answers that persist for an
hour move it to operator review (R-8.7). As a result, observe recovery needs
a reachable coordinator.

Under R-14.7, a relay-blind debit with no durable buyer-delivery candidate
for the attempt's envelope and internal id has 0 delivered completion. The
gateway debits the verified prompt only.

R-14.10. Unrecorded attempt. An enforce relay-blind attempt can have its
snapshot (committed before dispatch, R-14.3) and no attempt output, no
credit, and no verdict, for example when the coordinator stops mid-attempt.
It has no recorded terminal. The buyer request timeout bounds every
relay-blind dispatch, and dispatch follows the route decision, so the latest
terminal such an attempt can have is the route decision time plus that
timeout. Its R-8.3 deadline is measured from that terminal: route decision +
request timeout + `pending_deadline_seconds`. Until the deadline the attempt
is pending. Once wall time is strictly later, the coordinator closes it
quarantined (`relay_blind_attempt_unrecorded`, terminal state
`upstream_transport_disconnect` at that bound, buyer refunded, no provider
credit) through the per-row missing-receipt writer, both on a finality read
and in the R-8.3 bounded background sweep. The writer revalidates the tuple
inside its transaction and writes nothing when an attempt output, a credit,
or a verdict exists, or when this process is still persisting an observed
receipt. The closed verdict is terminal: a receipt, output, or credit that
arrives later never makes the attempt payable. This applies only to enforce
relay-blind snapshots; other snapshot-only attempts keep their existing
finality.

Note: the background sweep walks route snapshots by their primary key, one
bounded id window per pass, so it needs no index build at coordinator
startup; a new process starts its walk at snapshots decided within the last
seven days, and older attempts close on a finality read.

### R-15. Settled evidence retention (SPEC-022-R015)

R-15.1. Scope. Retention MAY move these per-attempt evidence rows out of the
hot coordinator database: `settlement_route_snapshots`,
`settlement_receipt_verdicts`, `settlement_attempt_outputs`,
`settlement_compute_integrity_captures`, drained
`settlement_receipt_audit_outbox` rows, and the mirrored copies of archived
route snapshots in the route-snapshot journal database. It MUST NOT delete
`ledger_request_credits`, `ledger_operator_credits`, `ledger_payout_ready`,
`ledger_settlement_windows`, `ledger_quarantine_resolutions`, or any other
settlement or payout row. The money record stays hot. (v0.4.7) Only the
R-15.11 ledger rollup may later replace settled credit, operator credit,
provider identity, and tombstone rows by their per-payout aggregates; payout,
settlement-window, quarantine-resolution, and ceiling-restatement rows are
never deleted.

R-15.2. Finality point. Retention works on whole requests. A request is
eligible only when every one of the following holds:

- it has at least one ledger credit;
- every ledger credit for the request has `quarantined = 0`;
- every credit is in `spec022_payable_request_credits`;
- every credit has no `ledger_quarantine_resolutions` row (no force-credit
  hold and no force-void);
- every credit is either unsettled with no `settlement_id`, or settled with a
  `settlement_id` that names a `ledger_payout_ready` row whose status is
  `ready` or `consumed` (never `voided`);
- every credit's `ts_utc` is before the finality point T (v0.4.6), and every
  verdict for the request closed before T: its close time, the later of its
  `created_at_utc` and `updated_at_utc`, is before T. T is the earlier of:
  - now minus `billing.retention.verdict_close_grace_hours` (default 48; at
    least 24 and at least `settlement.startup_reconcile_window_hours` plus
    one, at most 720); and
  - the `started_at_utc` of the newest `complete` nightly reconcile run, so a
    full reconcile pass began after the verdict closed; when no run started
    later than the reconcile horizon before now (the nightly and startup
    windows plus the recovery grace and one day), the reconcile horizon
    itself, past which no reconcile reads the credit;
- every verdict for the request is closed, and none is `pending` or
  `quarantined`;
- every audit outbox row for the request is drained and not poisoned;
- every attempt-output journal row is materialized and not poisoned;
- every route-snapshot journal row for the request is mirrored and has the
  digest of its archived snapshot;
- no verdict for the request is its provider's earliest closed, valid,
  `verified` verdict. That verdict is the referral serving evidence and stays
  hot;
- no attempt is an R-14 relay-blind attempt (relay-blind entrypoint or
  envelope prompt-hash basis, or a `relay_blind_settled` verdict): the
  gateway's relay-blind recovery reads R-14 coverage from the route snapshot
  itself;
- every account scope hash on the request's credits and verdicts belongs to
  one of its route snapshots' account scopes, so its finality can be frozen
  (R-15.6);
- at deletion, the settlement finality of every account scope of the request
  is closed and complete (no pending attempt, scope complete);
- every route snapshot of the request that the SPEC-047-R012 pool-proven
  rollup counts (an enforce-mode `pool_manifest` snapshot with a `pool_id`)
  is held with a recorded finality in `pool_proven_rollup_attempts`, so the
  aggregate keeps counting it after its evidence leaves; the rollup's delete
  triggers freeze its state as the rows are deleted.

A request that fails any condition stays hot in full. When a run deletes a
request's rows, it re-checks these conditions inside the delete transaction.

R-15.3. Archive. Before anything is deleted, the eligible rows MUST be written
to an archive file. Each archive file is gzip-compressed JSON lines and holds:

- every evidence row named in R-15.1 for each archived request, with every
  column, losslessly;
- reference copies of the request's `ledger_request_credits` and
  `ledger_operator_credits` rows;
- the `ledger_payout_ready` rows they settled into.

These rows are enough to rederive each settled credit. The archive has a
manifest that records:

- the archive's SHA-256;
- its byte size;
- per-table row counts;
- the request count;
- the settlement cutoff.

The hot database records each archive in `settlement_evidence_archives`.

R-15.4. Deletion refuses without a verified archive. The archive is written
to `archive_dir` on the coordinator host, a directory separate from the
database files (default: `retention-archive` next to `storage.db_path`).
Deletion MUST NOT start unless all of the following hold:

1. The local archive has been re-read and passes these checks: its SHA-256
   and byte size match the manifest, every line parses, and every per-table
   row count matches.
2. When an off-host verification command is configured, it has confirmed
   the archive's SHA-256 at the off-host destination. The command is
   optional: with none configured, the verified local archive is the whole
   precondition and nothing is skipped. A configured command that fails
   refuses deletion and the next run resumes the same archive.

Deletion takes its row identities from the verified archive file, not from
process memory. It deletes only rows present in that file, and refuses a
request whose hot rows include any row that is not in the archive or whose
columns differ from its archived copy.

The route-snapshot journal is a separate database file, so its archived rows
are deleted after the main delete transaction commits, by id, and only while
each live row still equals its archived copy. A run interrupted between the
two steps resumes the same archive: it retries the journal step for every
request that archive already tombstoned, and marks the archive deleted only
after that step completes.

R-15.5. Bounded work. Before writing a new archive, retention reads the free
space of the archive filesystem and refuses the run
(`refused_archive_disk_low`) while it is below `archive_min_free_bytes`
(default 20 GiB) or `archive_min_free_percent` (default 10) of the
filesystem. It re-reads free space as the archive grows and stops the export,
removing the partial archive and deleting nothing, if the floor is reached. Each run reports the archive's byte size and the filesystem's
free and total bytes. Retention uses one short `BEGIN IMMEDIATE` transaction
per batch of requests and pauses between batches, so the hot-path writer is
never starved. A run drains: it writes, verifies, and deletes one archive
after another along a scan lap until the lap completes, the ledger rows
scanned per run reach their configured bound, a refusal stops it, or its
wall-clock budget (`run_budget_minutes`, default 30) is spent. Each archive
holds at most `max_requests_per_run` requests. The budget is checked
between scan chunks, between archives, and between delete batches. An
archive whose deletion the budget cut short stays pending; the next run
resumes it and skips the requests it already deleted.

A lap walks the ledger from a persisted archived low watermark to its end,
across runs. Every credit at or below the watermark MUST be archived, kept
hot for a reason that never clears (the provider's first verified verdict,
relay-blind settlement, a quarantine resolution, or an archived credit of the
same request), or named in a persisted holds table. A request skipped or
refused for a reason that can clear, other than being too young, MUST be
written to the holds table, and every lap MUST first re-check the holds
below its start. A hold that only the deletion re-check refused because its
settlement finality was open MUST have its finality read before it is
archived again, so it is neither re-archived nor counted as eligible while
the finality stays open. A too-young credit (created at or after the R-15.2 finality
point T), a request
the lap selected, and a request in a pending or failed archive keep the
watermark below them. When a lap completes, the watermark moves to the
lap's end or below the lowest such credit, and the run stops. A request
wrongly treated as kept hot for good only stays hot; nothing is deleted
early.

Each run reports:

- why it stopped (`stop_reason`);
- whether retention is caught up (`backlog_drained`, persisted across
  runs): the last completed lap selected no overdue request. A request is
  overdue when the ledger walk selected it, not the re-check of a hold, and
  every credit was created, and every verdict closed, before the caught-up
  horizon: the finality point T minus 24 hours (the nightly interval) and
  `run_budget_minutes` (a pass may start that much later in the run). A
  request that became eligible since the previous run, or a hold that
  cleared, is not overdue, so a caught-up lap may still select requests;
- the last completed lap's overdue count (`last_lap_overdue_requests`; -1
  when no lap completed, or when the lap began before the count existed);
- the watermark, the lap counters, and the last lap's skip counts by reason,
  which are the expected non-zero floor of a drained backlog;
- the held requests plus the settled, unarchived credits above the
  watermark that are past both finality cutoffs
  (`backlog_candidate_credits`, an upper bound of the remaining eligible
  backlog).

Memory is bounded independently of the number of requests per
archive and per run: selection, dry run, and export hold one request's
evidence at a time, verification keeps only a digest per request, and deletion
re-reads the archive as a stream holding one batch, capped by the batch size
and a fixed payload budget. Each re-read request MUST match its digest from
the verified pass, or deletion stops. Retention reclaims space only through
`PRAGMA incremental_vacuum` in bounded page steps. It MUST NOT run a full
`VACUUM`. Each run reports every database's `auto_vacuum` mode. A database
in `auto_vacuum = NONE` skips the incremental-vacuum step, logs that it was
skipped, and needs the operator's one-time conversion. That conversion runs
only through the ops entry point, after the drain. The entry point states
the downtime, refuses unless `quick_check` passes first, takes a fresh
backup copy of each file, and runs `quick_check` again afterwards.

R-15.6. Archived state stays visible. In the delete transaction, retention
records:

- a tombstone row for each archived ledger credit, in
  `settlement_evidence_archived_credits`. It holds the archive id and whether
  the credit had a literal closed, valid, `verified` verdict, and (v0.4.7)
  the `pool_id` of the first route snapshot of its attempt that carries one,
  so the SPEC-043-R010 creator earnings read keeps the credit's pool binding
  after its route snapshot leaves. Tombstones written before v0.4.7 carry no
  pool binding.
- per-provider counts of archived verdicts by outcome and receipt result, in
  `settlement_evidence_archived_verdict_counts`.

Readers MUST degrade gracefully on archived requests:

- A tombstoned credit stays in `spec022_payable_request_credits`, so earnings
  totals, payout revalidation, and admin totals do not change. Its archived
  evidence is immutable, so, as before archival, its payability does not
  depend on the `settled` stamp. The tombstone table is an input of the
  provider earnings rollup: its inserts, like the evidence deletions, mark
  the affected rollup hours for recompute.
- (v0.4.6) Weekly settlement selects a tombstoned, unsettled credit through
  its tombstone, under the same predicate the payable view applies, so a
  credit archived before it settled settles into the same payout with the
  same sums as it would have from live evidence. Settlement reads only
  ledger rows, quarantine resolutions, and tombstones for such a credit;
  removing its evidence never changes a payable sum.
- (v0.4.6) A tombstoned credit's money columns (the columns the settled
  money trigger protects) are immutable whether or not it settled, so the
  archived reference copy stays the rederivation source. The ceiling
  restatement never selects a tombstoned credit, and a late
  undelivered-output callback never quarantines or re-marks one: its
  verdict closed payable before it was archived, and the callback reports
  the tombstone's verified state.
- The billing mirror keeps `spec022_verified` from the tombstone.
- Reward unlock verified-receipt counts and unranged provider receipt
  summaries add the archived verdict counts.
- Ledger reconciliation never reports a mismatch on a settled, tombstoned
  credit whose receipt evidence was archived, nor (v0.4.6) on an unsettled,
  tombstoned enforce-mode credit: its receipt-bound usage left with the
  archive, and the archive is its rederivation source (R-15.7). An
  unsettled, tombstoned credit of another mode is reconciled from
  `request_log` as before; a mismatch quarantines it, which removes it from
  the payable view as it would have before archival.
- The settlement-finality lookup never treats an archived credit as missing
  evidence. The finality the lookup returned for each account scope of the
  request is computed just before the delete transaction, and the
  transaction stores it in `settlement_evidence_archived_finality` (immutable,
  keyed by account scope hash and request id) only if every hot row still
  equals its archived copy. A finality lookup for an archived request returns
  that stored finality, so a buyer reservation still held at the gateway
  settles exactly as it would have before deletion. A receipt lookup for a
  fully archived request returns not found; the archive is the authority for
  its receipt.

R-15.7. Rederivation. The operator procedure MUST rederive an archived
credit, settled or not, from the archive alone; a settlement dispute about an
archived credit is answered from the archive the same way. It checks that the archived verdict is closed and
payable, recomputes the credit from the archived attempt output's usage under
the archived credit's rate contract, and checks that the result equals the
hot ledger credit.

R-15.8. Default on. Retention is enabled by default
(`billing.retention.enabled: true`) and runs nightly within the R-15.5
bounds. Setting `enabled: false` (SIGHUP-reloadable) is the kill switch: no
run starts and a running deletion stops at its next batch. Retention has no
expiry or automatic withdrawal. A dry run reports the eligible request
count and the row and payload-byte counts per table, without writing.

R-15.9. Rollback floor. Archived credits stay payable only through the
R-15.6 tombstones, which a pre-retention coordinator does not read: its
payable view would drop them and void their payouts. A retention-capable
coordinator therefore implements billing compatibility contract 4. It MUST
record contract 4 in `billing_compat_floor` when it opens the database, before
any retention run can start, and every delete transaction MUST record it again
in the same transaction as the deletion. A coordinator refuses to open a
database whose floor is above its own contract (`requireBillingCompatFloor`),
so every pre-retention release (contract 3 or lower) fails closed at startup
against such a database. Once a retention-capable release has opened the
database, the coordinator rolls forward only. A rollback that restores a
database snapshot taken before that release first opened it, together with
the release that wrote the snapshot, stays valid. No path may lower the floor.
(v0.4.6) A contract-4 coordinator settles only through live evidence and
reconciles an unsettled credit only against live evidence, so it would
leave a credit tombstoned before settlement unpaid and could quarantine it.
Contract 5 is recorded in the delete transaction that first tombstones an
unsettled credit, so from that commit a contract-4 release refuses the
database at open. Until then the database stays readable by contract 4.
(v0.4.7) A contract-5 coordinator does not add `ledger_settled_rollups` to
payable totals or payout revalidation, so it would under-report earnings and
void a `ready` payout whose credits rolled up. Contract 6 is recorded in the
first rollup transaction.
(v0.4.9) A contract-6 coordinator does not read R-16 compute-integrity holds,
so it would pay held credits. Contract 7 is recorded in the transaction that
writes the first hold (R-16.8).

R-15.10. Hot footprint. Evidence that is already held elsewhere leaves the
hot databases early, and no column or index holds what another already
holds:

1. Drained audit outbox rows. The audit database holds the copy of a drained
   `settlement_receipt_audit_outbox` row. Such a row that is not poisoned
   MAY be deleted once
   `storage.settlement_receipt_audit_outbox_drained_retention_hours`
   (default 24, minimum 1, at most 24 times `audit_log_retention_days`)
   have passed since its `drained_at_utc`. This key
   is separate from `storage.audit_log_retention_days`, which governs the
   audit database. A poisoned or undelivered row MUST NOT be deleted by this
   rule. Each prune run deletes bounded batches, within a short time
   budget, until a batch comes back short, so pruning keeps pace with
   delivery.
2. Mirrored route-snapshot journal rows. A journal row MAY be deleted once
   its `mirrored_at_utc` is at least
   `storage.route_snapshot_journal_mirrored_grace_minutes` (default 60,
   minimum 1, at most 10080) old, and only while the primary `settlement_route_snapshots`
   row of the same attempt has the same `route_snapshot_digest`,
   `route_snapshot_json`, compute-integrity capture columns, and
   `relay_blind_provider_binding_digest`, and that digest is the SHA-256 of
   the primary row's canonical preimage (item 3). An unmirrored row, a row inside the
   grace period, and a row whose primary copy is missing or differs MUST NOT
   be deleted. The pruner walks the journal by id in bounded batches. Each
   batch deletes in one short journal transaction, with a pause between
   batches, and the walk resumes where it stopped, so rows that stay behind
   never block it.
3. Canonical preimage. A new route snapshot stores
   `route_snapshot_canonical_json` empty when its canonical preimage
   recomputes byte for byte from `route_snapshot_json`: parse the JSON and
   apply the canonicalization the digest uses. Otherwise the column stores
   the preimage. A reader that needs the preimage of a row whose column is
   empty MUST recompute it that way. Rows that carry the preimage keep it.
4. Verifier diagnostics. `settlement_receipt_verdicts.verifier_diagnostics_json`
   repeats the typed columns `receipt_result`, `settlement_outcome`,
   `reason`, `idempotency_status`, and `closed`. New and updated verdict
   rows store `{}` in it. Readers MUST use the typed columns. `facts_json` is
   unchanged: it holds receipt facts that no typed column carries, such as
   the provider-signed `issued_at_unix_ms`.
5. Indexes. Coordinator startup drops these indexes once
   (`DROP INDEX IF EXISTS`). Each of `idx_srs_request`, `idx_srv_request`,
   and `idx_lrc_request` is a prefix of its table's unique key, which serves
   the same lookups. `idx_srs_digest` and `idx_sao_output_hash` serve no
   request-path query: every such query on those columns also constrains
   the request, which another index serves. The admin verdict counters,
   which scan every snapshot, sort by digest instead of reading the index. In the route-snapshot journal,
   `idx_srsj_request` is a prefix of the unique key, and no query reads
   `idx_srsj_digest` or `idx_srsj_provider`. In the audit database, no query
   reads `idx_audit_log_event_type` or `idx_audit_log_provider_id`
   (SPEC-002 R-7.10.1).

6. Audit database. The settlement receipt audit database keeps only its
   active period hot: rows of days older than
   `storage.audit_log_hot_days` move to verified closed period archives
   written and verified as R-15.3 and R-15.4 archives are, and the archives
   hold the audit history for `storage.audit_log_retention_days`
   (SPEC-002 R-7.10.2a).

R-15.11. (v0.4.7) Settled ledger rollup. A request's ledger detail rows
(`ledger_request_credits`, `ledger_operator_credits`,
`ledger_provider_identity_snapshots`, and its
`settlement_evidence_archived_credits` tombstones) MAY leave the hot store
when every credit of the request:

- is tombstoned by an evidence archive whose status is `deleted`;
- is payable, unquarantined, with no quarantine resolution and no ceiling
  restatement; and
- settled into a `ready` or `consumed` payout whose `window_end_utc` is at or
  before the end of the window that has
  `billing.ledger_rollup.min_settlement_cycles` (default 5, at least 2, and
  at least 31 days at the cadence) completed windows after it, and at or
  before now minus `storage.request_log_retention_days` minus a day.

When the stats billing mirror is configured, a request also waits until the
highest SQLite credit id in the mirrored table (`sqlite_lrc_id`, readable by
the stats rollup role) reaches every credit id of the request, because the
mirror copies live credits in id order and would never see a deleted one; a watermark that cannot be read rolls nothing up that run. The
`request_log` window the horizon uses is the one the coordinator started
with.

The rows are written to an archive verified as R-15.3 and R-15.4 require, with
the request's payout rows as reference copies. Deletion runs in short
`BEGIN IMMEDIATE` transactions that re-check every condition and refuse a
request whose hot rows are not exactly the archived ones. In the same
transaction each deleted credit is added to `ledger_settled_rollups`, keyed
by `(settlement_id, provider_id, hour_utc, model, fault_flag, pool_id)`
(the tombstone's pool binding, empty when none): credit count, gross,
provider, and operator sums, first and last timestamp, and the greatest
attestation class. Rollup rows only grow and are never deleted. A
tombstone may be deleted only after its credit is.

Readers MUST add the rollup rows, so their totals do not change:

- payout revalidation counts a payout's rolled-up credits as payable source
  credits of that payout, so a `ready` payout still claims;
- payable totals, provider totals, the provider earnings figures and their
  rollup buckets, reconcile provider gross, the explorer overview, and the
  SPEC-043-R010 creator earnings add the rollup rows of the provider, pool,
  and whole hours they cover;
- no `request_log` row of a rolled-up request remains: a request whose
  `request_log` rows are still there (not yet pruned or folded, SPEC-005
  §2.1b) does not roll up, so no reconcile, recovery, or wholesale fold can
  meet a row whose credit or identity snapshot left.

A request the walk skips for a reason that can clear (evidence not yet
archived, a credit not yet settled or in a too-recent window, `request_log`
rows remaining, rows changed after export) is kept in `ledger_rollup_holds`,
and every run re-checks the held requests before it walks payouts, so the
payout cursor moving on never strands one. A request kept hot for good (a
quarantine resolution or restatement, a quarantined credit, a voided payout,
or evidence that retention keeps hot) is not held.

The frozen settlement finality (R-15.6) of a rolled-up request stays hot, so
a held buyer reservation still settles. The rollup runs after the nightly
retention run with its run budget, batch size, pause, archive directory, and
free-space floor; `billing.ledger_rollup.enabled: false` (SIGHUP-reloadable)
stops it at the next batch. It walks payouts from a persisted cursor and
reads each payout's credits through the provider's time index, so it never
walks the whole ledger. The cursor passes only payouts that can gain no more
credits (consumed or voided) in an unbroken run; a `ready` payout, which a
settlement rerun may still add credits to, and a too-recent one are walked
again by later runs.

R-15.2 and R-15.4 apply to the outbox and journal rows that still exist: a
row already pruned under items 1 or 2 is neither a reason to keep a request
hot nor a mismatch at deletion.

### R-16. Compute-integrity earnings hold (SPEC-022-R016)

R-16.1. A hold row names `provider_id`, `model_id`, a window start, an
optional window end (open while null), a kind (`failure` or `recovery`), a
reason, and a status (`held` or `released`). SPEC-036 FR-23 creates it: a
`failure` hold for the affected window when a key enters `failed`, and a
`recovery` hold with an open end when a key enters `recovering`.

R-16.2. While a hold is `held`, every unsettled (`settled = 0`)
`ledger_request_credits` row with the same `provider_id` and `ts_utc` inside
the window (start inclusive, end inclusive when set), including one whose
evidence R-15.6 already archived, is excluded from `spec022_payable_request_credits` and
from the weekly settlement selection, which applies the same predicate. It
therefore stays out of `ledger_payout_ready`, the provider earnings endpoint
and its rollup cache, and payable totals. The row itself is not modified: its
outcome, quarantine flag and receipt verdict stay as they are. The predicate
does not compare the credit's `model`: that column records the model the
buyer requested, which may be an alias of the served model, so matching on it
would let alias-routed credits escape the hold. The hold's `model_id` names
the verified model the hold was opened for. Because a held credit is not
payable, R-15.2 does not archive its evidence while the
hold is `held`.

R-16.2a. (v0.4.10, amended v0.4.11, v0.4.13, v0.4.14 and v0.4.15) A credit whose attempt's
route snapshot records `served_model_dispatch = 1` matches a hold only when
the served model, as recorded in the attempt's route snapshot `model_id`, equals the
hold's `model_id`. The served model is the warm entry the coordinator
selected, never the buyer's requested string, so alias routing cannot escape
the hold. As built:

- The route snapshot row carries `served_model_dispatch` (0 or 1), stored
  beside the snapshot and outside its digested preimage. It is 1 exactly
  when both hold at the time the coordinator builds the route snapshot:
  (a) the attempt is dispatched to an entry (the primary included) of a
  multi-model session, one with at least two members `warm`,
  `hash_verified` and, for a further member, `slots_total >= 1`
  (SPEC-002-R011); and (b) the SPEC-036 FR-23 key of that provider and the
  entry's canonical model id is in state `passing`, as published by the
  compute-integrity engine into the session's entry view (at restore and on
  every transition; cleared when the key leaves `passing` or is pruned);
  and (c) the entry's `model_id` names its own sanction identity
  (SPEC-002-R011): the canonical form of the spelling is the identity of
  the catalog row it names, the row's normalized `model_id`, or, for an id
  no catalog row carries, the canonical id itself.
  It is 0 for every other attempt, including one to an entry declared
  under a row key whose row's `model_id` differs: every attempt to a legacy session (one
  member, or further members loading, evicting, unverified or without a
  slot), every attempt to an entry whose key is unverified, `suspect`,
  `failed` or `recovering`, every attempt while compute-integrity scoring is
  off (no key is published as passing), and every pool-model route, which
  reads the session and dispatches without `served_model_id`. A flag-0
  attempt to a multi-model session is still dispatched with
  `served_model_id`; only the hold match differs.
- The predicate withholds a credit unless a route snapshot for the same
  request, attempt and provider has `served_model_dispatch = 1` and a
  `model_id` that differs from the hold's under the database `lower()`.
  `lower()` folds ASCII letters only; the coordinator accepts only model ids
  whose canonical form (trimmed, Unicode NFC, lower case) equals their ASCII
  lower case and rejects every other spelling at decode (SPEC-002-R011), so
  `lower()` of any accepted spelling is its canonical key. A hold is opened
  on the sanction identity of its key (SPEC-036 FR-23 keys are sanction
  identities), whatever spelling the key's stored state carries, and a
  flagged snapshot's `model_id` is its own sanction identity by (c), so the
  comparison is between sanction identities: a credit for any name of a
  held catalog row matches the hold, either through the flag-1 comparison
  or through the provider-wide match of a flag-0 attempt. A hold opened
  before v0.4.16 may name a row key, the spelling its key's state was
  stored under. Such a hold was opened before any snapshot could record
  `served_model_dispatch = 1`, and while its recovery window stays open its
  key is `recovering`, not `passing`, so every credit in its window is a
  flag-0 attempt and keeps the provider-wide match. Its key closes or
  releases it like any other: a recovery close or release applies to every
  held, open recovery hold of the provider whose `model_id` resolves to the
  key's sanction identity, under either name, so no earlier hold is left
  open. The comparison is resolved in Go at snapshot time; no
  column is added.
- A credit whose route snapshot is no longer in the hot store (archived
  before the hold opened) has no flag to read and keeps the provider-wide
  R-16.2 match, as does every credit of an attempt dispatched without
  `served_model_id`. R-15.2 does not archive the evidence of a credit a
  `held` hold covers, so a flagged snapshot is not archived from under a
  held hold.
- The held-credit total a hold reports applies the same predicate.

R-16.3. Credits already settled into a payout (`settled = 1`) are never
withheld, so a hold can neither claw back a payout nor invalidate or strand a
`ready` one.

R-16.4. A hold is never burned and has no expiry. It is released only by:
(a) SPEC-036 FR-23 `recovering` → `passing`, which closes and releases the
`recovery` hold of that key; or (b) an operator release with an
`operator_id` and a reason, which releases any hold. Release sets the status
to `released` and records who, why, and when. Released credits become payable
again and enter the next settlement as ordinary payable credits.

R-16.5. A release is not an R-7.8 money-positive bypass: it only removes the
R-16 exclusion and cannot make a credit payable that R-7 would not otherwise
admit.

R-16.6. Every hold write and release bumps the provider earnings rollup
generation for each credit the hold covers, in the writer's transaction, and
a change of `settled` on a credit a held hold covers bumps its bucket, so
cached earnings never serve a figure that disagrees with the view.

R-16.7. The provider sees its holds (window, kind, status, reason, held
provider credits) on the SPEC-036 FR-25 provider status surface.

R-16.8. The transaction that writes the first hold raises the billing
compatibility floor to contract 7 (R-15.9). A coordinator that predates R-16 would pay
held credits, so it refuses the database from then on; a rollback stays
possible until the first hold exists.

R-16.9. A SPEC-036 FR-20 verification request is an ordinary attempt under
this specification: same route snapshot, receipt, verdict and R-7 gate, and
an ordinary `ledger_request_credits` row for the provider. It debits no buyer,
because buyer debit happens only in the gateway and the request never passes
through it; the network funds it.

## Acceptance criteria

- **AC-022-1:** With enforce mode enabled, a provider/model pair whose
  route-time model hash matches the signed catalog passes the SPEC-022 hash
  predicate; ordinary routing filters still apply.
- **AC-022-2:** With enforce mode enabled, a provider with missing
  `model_hash` fails the SPEC-022 hash predicate and cannot receive covered paid
  routing.
- **AC-022-3:** With enforce mode enabled, a provider with mismatched
  `model_hash` fails the SPEC-022 hash predicate and emits the SPEC-008
  mismatch event.
- **AC-022-4:** During warm-swap loading or draining, the provider fails the
  SPEC-022 hash predicate for the target model.
- **AC-022-5:** Covered routing commits a route-time verification snapshot to
  the dedicated journal before forwarding work to the provider; primary-table
  materialization is digest-identical, idempotent, and bounded.
- **AC-022-6:** Catalog rotation after route time does not change the snapshot
  used for settlement verification.
- **AC-022-6a:** Route-snapshot materialization pressure does not consume the
  post-credit attempt-output write budget; output persistence is still
  attempted, while a non-pressure digest mismatch fails closed.
- **AC-022-7:** A request routed under an expired or unverifiable catalog cannot
  final-debit the buyer or pay the provider.
- **AC-022-8:** A non-streaming request with a settlement-capable,
  catalog-matching receipt creates final buyer debit and positive provider
  settlement.
- **AC-022-9:** A SPEC-015 v0.3 or earlier receipt does not create final buyer
  debit or positive provider settlement under enforce mode.
- **AC-022-10a:** A non-streaming request with a valid signature but
  `receipt.model_hash != route_snapshot.expected_catalog_model_hash` is
  quarantined, buyer reservation is released/refunded, and provider credit
  remains zero.
- **AC-022-10b:** A receipt that binds a different request attempt identity than
  the ledger row is quarantined, buyer reservation is released/refunded, and
  provider credit remains zero.
- **AC-022-10c:** A receipt that binds a different terminal state than the
  ledger row is quarantined, buyer reservation is released/refunded, and
  provider credit remains zero.
- **AC-022-10d:** A receipt signed by a provider receipt-key identity different
  from the one pinned in the route-time snapshot is quarantined, buyer
  reservation is released/refunded, and provider credit remains zero.
- **AC-022-11:** A hashless receipt is quarantined and cannot create buyer final
  debit, provider credit, earnings visibility, or payout readiness.
- **AC-022-12:** A completed streaming request produces an internally
  verifiable settlement-capable receipt without breaking OpenAI-compatible
  streaming clients.
- **AC-022-13:** A completed streaming request does not create final buyer debit
  or positive provider settlement until the streaming receipt verifies against
  the route-time snapshot.
- **AC-022-14:** A streaming request whose receipt never arrives remains pending
  until the configured deadline, then becomes quarantined, releases/refunds
  buyer reservation, and keeps provider credit zero.
- **AC-022-15:** Any streaming request that receives final buyer debit or
  positive provider settlement for partial work, including buyer cancel,
  provider error, gateway timeout, or upstream disconnect, has a receipt binding
  terminal state, delivered output prefix, and partial usage.
- **AC-022-16:** Pending and quarantined rows are excluded from provider credit
  aggregates, earnings APIs, settlement sweeps, `ledger_payout_ready` insertion,
  and SPEC-016 payout consumption.
- **AC-022-17:** `zero_settled` is impossible for missing, invalid, mismatched,
  legacy, hashless, or route-snapshot-mismatched receipts.
- **AC-022-18:** Observe mode emits the same verdict fields as enforce mode but
  does not change buyer debit, provider credit, earnings, payout readiness, or
  buyer-facing enforcement claims.
- **AC-022-19:** Enforce mode cannot be enabled when the settlement-capable
  receipt profile is unavailable for any covered request mode, including
  streaming.
- **AC-022-20:** Enforce mode cannot be enabled when any covered paid entrypoint
  cannot consume the effective policy or produce route snapshots.
- **AC-022-21:** Paid direct or legacy entrypoints are either SPEC-022-compliant,
  disabled for paid traffic, or excluded from the product claim and incapable of
  creating paid ledger rows.
- **AC-022-22:** Rollback from enforce to observe affects only new request
  attempts; existing enforce-mode rows retain payout exclusion and pending
  deadline behavior from their stored request-start policy version and mode.
- **AC-022-23:** Admin/operator money-positive paths cannot credit or pay
  pending/quarantined SPEC-022 rows.
- **AC-022-24:** Buyer receipt retrieval, if exposed, requires account ownership
  for the exact request attempt and never returns raw prompt or raw output.
- **AC-022-25:** `/v1/models` does not claim full model verification for mixed
  verified/unverified pools, observe-mode policies, or excluded paid
  entrypoints.
- **AC-022-26:** Recovery/backfill cannot synthesize missing route snapshots
  into verified outcomes.
- **AC-022-27:** The acceptance harness proves the race where stream completion,
  receipt arrival, settlement sweep, and payout sweep occur in every ordering;
  only the ordering with verified receipt before payout readiness may pay.
- **AC-022-28:** A provider admitted under a verified route-time snapshot that
  mid-request warm-swaps or emits a settlement receipt for a different model
  hash is quarantined, buyer reservation is released/refunded, and provider
  credit remains zero.
- **AC-022-29:** With enforce mode active, a covered service that cannot fetch
  or use the effective `verified_model_settlement` policy fails closed for paid
  traffic or holds the row pending; it does not fall back to legacy SPEC-005 or
  SPEC-006 settlement and creates no final buyer debit or provider credit.
- **AC-022-30:** Replaying a `verified` receipt for a different request attempt
  is rejected or quarantined and cannot create positive settlement.
- **AC-022-31:** Resubmitting a `verified` receipt for an already-settled row is
  idempotent and cannot create a second final buyer debit, provider credit, or
  payout-ready row.
- **AC-022-32:** A non-streaming covered request whose settlement-capable
  receipt never arrives remains pending until deadline, then becomes
  quarantined, releases/refunds buyer reservation, and keeps provider credit
  zero without fallback to provider-reported or estimated usage.
- **AC-022-33:** Internal settlement reaches `verified` and finalizes buyer
  debit and provider credit with buyer receipt retrieval disabled and with no
  buyer retrieval call.
- **AC-022-34:** A request admitted under a signature-valid, unexpired catalog
  whose `expires_at` passes before receipt settlement still settles `verified`
  from the route-time snapshot; settlement does not re-evaluate catalog
  freshness against wall-clock.
- **AC-022-35:** Buyer receipt retrieval, if exposed, returns 403 for a
  non-owning authenticated account, permits an authorized operator path, and
  defines whether pending/quarantined receipt metadata is visible to the owning
  buyer.
- **AC-022-36:** A stock OpenAI-compatible streaming client can consume a
  covered streaming request through `[DONE]` without unknown receipt-delivery
  events breaking the stream parser.
- **AC-022-37:** Each R-2.4 hash-status exclusion state
  (`uncatalogued`, `catalog_unavailable`, `hash_mismatch`, `hash_invalid`,
  missing, empty, stale, ambiguous) is excluded from covered paid routing.
- **AC-022-38:** Every settlement verdict audit event contains all R-11.1 fields
  and the aggregate counters required by R-11.3 are queryable by policy version,
  model id, entrypoint, and reason code. A sustained backlog is processed by
  bounded multi-batch catch-up, stops on a short or zero-progress batch, remains
  deadline-bounded, and reports pending count, oldest age, and retained poison.
- **AC-022-39:** A manually inserted money-positive payout-ready or compensation
  row with no verified route-snapshot and receipt binding is rejected from
  payout consumption.
- **AC-022-40:** A request started before enforce activation settles under its
  request-start policy and is not retroactively quarantined when enforce
  activates mid-flight.
- **AC-022-41:** `zero_settled` releases/refunds buyer reservation or finalizes
  zero buyer debit, keeps provider credit zero, remains excluded from earnings,
  settlement sweeps, and payout readiness, and increments zero-settled counters.
- **AC-022-42a:** Settlement quarantines a receipt whose prompt hash or output
  hash does not match the persisted canonical request or delivered-output hash
  for the exact request attempt.
- **AC-022-42b:** Settlement quarantines a receipt when the canonical prompt hash
  or delivered-output hash is unavailable for the exact request attempt;
  entrypoints that cannot persist those canonical hashes are excluded from paid
  traffic or cannot create `verified` rows.
- **AC-022-43:** Enforce activation failure reports the exact unmet
  precondition or preconditions from R-1.3.
- **AC-022-44:** Buyer-facing model disclosure states that SPEC-022 uses the
  provider-reported request-start model hash and does not detect a provider that
  falsifies its own hash measurement.
- **AC-022-45:** Buyer-facing usage/disclosure surfaces explain pending,
  quarantined/refunded, and zero-settled outcomes without framing receipt or
  model-integrity failures as buyer fault.
- **AC-022-46:** Buyer-facing disclosure states that cancel, timeout, provider
  error, or upstream disconnect can create a partial charge only when a receipt
  binds the delivered output prefix and partial usage.
- **AC-022-47:** SPEC-006 quota policy covers concurrent agentic reservations
  and proves terminal SPEC-022 rows do not leave stale holds that permanently
  reduce buyer available quota.
- **AC-022-48:** A signature-valid, catalog-matching receipt that arrives after
  its row was quarantined by `pending_deadline_seconds` does not resurrect the
  row; provider credit remains zero, payout readiness remains absent, and the
  buyer refund or reservation release stands.
- **AC-022-49:** If a future covered streaming resume or failover protocol
  allows one buyer request to deliver output spanning two provider attempts,
  settlement covers only the per-attempt prefixes that each have a verified
  receipt binding that attempt's route-time snapshot; buyer final debit equals
  the sum of verified billable per-attempt prefixes, no unverified prefix is
  charged, and no overlapping prefix is credited twice. Until such a protocol
  exists, post-first-event provider disconnect terminates with
  `provider_disconnected`.
- **AC-022-50a:** A normal completed streaming request binds terminal state
  `normal_completion` or the receipt-spec equivalent and settles according to
  the terminal-state chargeability classification.
- **AC-022-50b:** A provider-error streaming request binds terminal state
  `provider_error` or the receipt-spec equivalent and settles according to the
  terminal-state chargeability classification.
- **AC-022-50c:** A buyer-cancelled streaming request binds terminal state
  `buyer_cancel` or the receipt-spec equivalent and settles according to the
  terminal-state chargeability classification.
- **AC-022-50d:** A gateway-timeout streaming request binds terminal state
  `gateway_timeout` or the receipt-spec equivalent and settles according to the
  terminal-state chargeability classification.
- **AC-022-50e:** An upstream-transport-disconnect streaming request binds
  terminal state `upstream_transport_disconnect` or the receipt-spec equivalent
  and settles according to the terminal-state chargeability classification.
- **AC-022-51:** Enforce activation is refused when the receipt or settlement
  profile does not define chargeability classification for every R-5.5 streaming
  terminal state.
- **AC-022-52:** Two settlement workers processing the same verified row
  concurrently create exactly one final buyer debit, one provider credit, and at
  most one payout-ready insertion.
- **AC-022-53:** A deadline-quarantined row remains non-payable across
  enforce-to-observe rollback; rollback does not permit late receipts to credit
  the provider or re-debit the buyer.
- **AC-022-54:** Partial-output settlement usage is derived from or
  cross-checked against the coordinator/gateway-observed delivered prefix and
  cannot rely solely on provider-signed usage fields, except for an R-12
  `pool_operator_attested` attempt, which R-5.6 and AC-022-66 govern.
- **AC-022-55:** Buyer-facing surfaces co-locate any use of "verified" model
  language with the provider-reported-hash caveat in the same view.
- **AC-022-56:** Buyer-facing quota and usage surfaces explain that a completed
  request can briefly keep quota reserved while receipt verification is pending,
  and that non-`verified` terminal outcomes release or refund the reservation.
- **AC-022-57:** Every covered ledger and settlement row persists the
  request-start `policy_version` and `mode`; settlement and rollback decisions
  read those stored fields instead of the current effective policy.
- **AC-022-58:** A bad receipt followed by a good receipt for the same still-open
  attempt leaves the first terminal verifier outcome in force and cannot
  resurrect the row.
- **AC-022-59:** Two valid receipts for the same still-open attempt with
  different usage or hashes do not create multiple settlements; the first
  terminal verifier outcome is authoritative and later receipts are idempotent
  no-ops or rejected.
- **AC-022-60:** Pre-enforce payout-ready rows are classified outside the
  SPEC-022 policy snapshot, excluded from verified counters and enforcement
  evidence, and remain governed only by their pre-enforce policy.
- **AC-022-61:** Pending deadline calculation starts from the recorded
  terminal-state timestamp, not request start, and is verified for normal
  completion plus each partial terminal state.
- **AC-022-62:** A covered streaming resume or failover protocol that spans
  multiple provider attempts and whose final attempt ends in buyer cancel,
  gateway timeout, or upstream disconnect settles the fully verified prefix
  attempts and the final partial attempt according to per-attempt receipt
  binding, without charging or crediting overlapping output twice. Until such a
  post-commit resume protocol exists, shipped buyer-facing disclosure states
  that post-first-event provider disconnect terminates the stream with
  `provider_disconnected` and does not claim seamless continuation.
- **AC-022-63:** Normal-completion usage used for buyer debit and provider
  settlement is derived from or cross-checked against coordinator/gateway
  canonical request and output state under the settlement usage rules and cannot
  rely solely on provider-signed usage fields, except for an R-12 attempt
  (AC-022-66).
- **AC-022-64:** Provider-facing onboarding or operating docs state that receipts
  arriving after `pending_deadline_seconds` are non-settling and non-recoverable
  unless a future operator-review spec defines an exception.
- **AC-022-65:** With enforce mode enabled, a non-BYOM provider session whose
  served model has no Tier-2 route-snapshot material is never selected for a
  buyer request (candidate, pinned, or slot-queue path): the buyer receives a
  retryable 503 instead of `route_snapshot_failed`, no route snapshot or ledger
  credit is written, and `/v1/pool/check?details=readiness` reports
  `buyer_serving: false` with `buyer_serving_hold: catalog_material_missing` to a
  `catalog_material_hold_v1` session while keeping the legacy verdict for any
  other session. Observe mode is unchanged.
- **AC-022-66 (v0.2.0):** For a normal and a partial completion served by an
  allowlisted external runtime on a pool route that satisfies R-12, a verified
  receipt whose usage equals the recorded `pool_operator_attested` usage settles
  under SPEC-005 with the byte and prompt ceilings applied. The same completion
  on a global route, with a disputed label, with a non-creator provider, or with
  a snapshot missing any R-12.1 member is `byte_estimated`, or `quarantined`,
  with zero buyer debit and zero provider credit. The settled request's
  finality reports `token_source: pool_operator_attested`. A request whose
  verified attempts mix a native attempt and a pool-attested attempt also
  reports `pool_operator_attested`. An all-native request still reports
  `coordinator_observed` (R-12.6a).

- **AC-022-67 (v0.3.0):** Under `enforce`, a relay-blind request served by a
  capable provider records a snapshot with the relay-blind entrypoint and basis
  before dispatch. It closes `relay_blind_settled` on a valid
  `relay-blind-settlement-v1` receipt, and its provider credit is payable. The
  gateway's final-debit usage equals the provider-credited usage under
  SPEC-005. The verified counter, verified-work rewards, and referral
  qualification do not change.
- **AC-022-68 (v0.3.0):** Under `enforce`, a session without
  `relay_blind_settlement_receipt_v1`, without a pinned receipt key, or failing
  any R-2.2 to R-2.7 predicate is never reserved for relay-blind work.
- **AC-022-69 (v0.3.0):** A tampered, mis-bound, or missing relay-blind receipt
  quarantines the attempt and refunds the buyer. A v0.4 receipt on a
  relay-blind snapshot is quarantined, and a relay-blind receipt on a plaintext
  snapshot is quarantined. A `relay_blind_settled` value whose snapshot is not
  bound to the relay-blind entrypoint, basis, and profile is not payable.
- **AC-022-70 (v0.3.0):** No artifact of an R-14 attempt contains a plaintext
  prompt or output hash. Disclosure never reports the request as `verified`.
- **AC-022-71 (v0.4.0, v0.4.6):** Retention never selects a request with:
  - a quarantined, held, or force-resolved credit;
  - a credit settled into a voided payout, or a settlement link that is
    inconsistent (settled without a payout id, or a payout id on an
    unsettled credit);
  - a credit created, or a verdict closed, at or after the R-15.2 finality
    point;
  - an open, pending, or quarantined verdict;
  - an undrained or poisoned outbox row;
  - an unmaterialized output journal row;
  - an unmirrored route-snapshot journal row;
  - its provider's earliest verified verdict;
  - a route snapshot the pool-proven rollup counts that is not yet final
    there.
- **AC-022-72 (v0.4.0):** Retention deletes nothing when any of these fail:
  - the archive checksum, size, parse, or row-count check;
  - the off-host confirmation, when an off-host command is configured.

  With no off-host command configured, it deletes against the verified
  local archive.

  It deletes only rows present in the verified archive, in bounded
  transactions.
- **AC-022-73 (v0.4.0):** After retention, these do not change for archived
  requests:
  - payable totals, and provider earnings served from the earnings rollup
    once the refresher recomputes the hours retention marked;
  - payout revalidation;
  - billing-mirror `spec022_verified`;
  - reward verified-receipt counts;
  - ledger reconciliation;
  - the settlement finality a held buyer reservation reads.

  A settled credit can be rederived from the archive alone. Relay-blind
  requests are never archived.
- **AC-022-74 (v0.4.0):** A retention-capable coordinator records billing
  compatibility floor 4 at open and in every delete transaction, so a
  coordinator below contract 4 refuses to open the database.
- **AC-022-75 (v0.4.3, v0.4.8):** Retention is enabled by default with the default
  archive directory next to the database. A run drains the eligible backlog
  along a scan lap that starts at the archived low watermark, in archives of
  at most `max_requests_per_run` requests deleted `batch_size` requests per
  transaction. It stops when the lap completes or its `run_budget_minutes`
  budget is spent, and reports whether the last completed lap drained the
  backlog. (v0.4.8) The backlog counts as drained when that lap selected no
  overdue request, so a lap that only finds requests that became eligible
  since the previous run, or holds that cleared, reports drained. A request that can still become eligible stays in a holds table
  that every lap re-checks, or, when too young, below the watermark. A run that would write a new archive below the archive
  filesystem's free-space floor exports and deletes nothing.
- **AC-022-76 (v0.4.5):** A verdict audit payload carries every R-11.1 field
  once and no `attempt_id`, `receipt_verification_outcome`,
  `pending_deadline_unix_ms`, `quarantine_zero_settle_reason`, or full
  verifier checks. An audit row an earlier release wrote for the same outbox
  id is accepted as delivered when the new payload's scalars match it. The
  audit database rotation deletes nothing without a verified archive, keeps
  any row that changed after export, refuses below the free-space floor, and
  removes an archive only after its last day leaves the retention window.
- **AC-022-77 (v0.4.6):** Evidence of an unsettled, payable request leaves
  the hot store at the finality point. Weekly settlement after that produces
  the same payouts, sums, and settlement links as settlement from live
  evidence; nightly reconcile and a late undelivered-output callback do not
  quarantine such an enforce credit; its money columns are immutable; and
  the deletion records billing contract 5.
- **AC-022-78 (v0.4.7):** After a ledger rollup, the admin summary, provider
  listing, provider earnings (rollup and view paths), earnings buckets,
  explorer overview, and payable sums are unchanged; the ready payout still
  revalidates and claims; a request with `request_log` rows, or changed
  after export, is held and rolled up by a later run once it clears; and two
  identical ledgers, one kept
  hot and one archived early and rolled up, settle and claim identical
  payouts. Folding `request_log` into `wholesale_usage_daily` leaves every
  D1a statement unchanged.

## Implementation sequencing

1. Receipt-profile spec: lock SPEC-015 v0.4 or successor with the
   settlement-capable profile for non-streaming and streaming requests.
2. Gap audit: map current code against AC-022-1 through AC-022-66.
3. Policy surface: implement authoritative `verified_model_settlement` policy
   and service propagation.
4. Route snapshots: persist route-time verification snapshots for covered
   request attempts.
5. Routing enforcement: require catalog-verified provider/model pairs for
   covered paid traffic.
6. Receipt verifier integration: verify settlement-capable non-streaming and
   streaming receipts against route snapshots.
7. Settlement quarantine and buyer debit: keep buyer debit pending until
   verified; block provider credit, earnings, and payout readiness on every
   non-verified outcome.
8. Disclosure update: expose only the exact model-integrity claim earned by the
   enforced path.
9. End-to-end acceptance: run non-streaming and streaming paid request tests
   through routing, receipt verification, buyer debit, settlement, quarantine,
   and payout exclusion.

## Known limitations / carried follow-ups

These are pre-existing gaps surfaced during the `pending_deadline_seconds`
audit (2026-07). Neither is new or worsened by that change; both are carried
as documented follow-ups rather than blocking it.

- **(A) Gateway settles `route_snapshot_failed` on estimate instead of
  no-charge. — RESOLVED 2026-07-14 (runbook item 18; SPEC-006 v0.9.10 § 17.7).**
  When the coordinator fails to persist a route snapshot pre-dispatch (e.g.
  `route_snapshot_failed`), no provider invocation occurs, but the gateway
  previously read the absent settlement-finality headers as legacy and settled
  the reservation on the estimated prompt-token count — debiting the buyer for
  a request that never reached a provider. The gateway now treats a
  `route_snapshot_failed` (500, code `route_snapshot_failed`, no finality
  header) as a **no-charge refund + verbatim passthrough**
  (`coordinatorPreDispatchNoChargeError` in
  `phase5-gateway/internal/router/chat_proxy.go`) — but **only** when the
  coordinator sets the POSITIVE `X-MacProvider-Settlement-No-Prior-Dispatch`
  marker and the gateway saw no prior provider-billed retry. The coordinator
  stamps that marker centrally (`noPriorDispatchResponseWriter`) on any terminal
  response written while no provider has been **billably credited** for the
  request. "Credited" is ledger-exact, from two recorder signals: `providerCredited`
  (set inside `recordRow` when a provider-bound billable row persists —
  `providerAssignedID != "" AND status != 503`) and `dispatchedThisAttempt &&
  terminalStatus != 503` (the current terminal attempt, whose billing row lands
  after its write on the WS paths). This supersedes the earlier `attemptN == 0`
  source, which over-counted non-billed 503 rows (over-charge) and incremented
  after the terminal WS write (under-charge); an admission failure, a same-attempt
  re-route, or a queue-full 503 records no billable credit and correctly stays
  marked. The positive-marker design makes a gateway-first deploy /
  coordinator rollback safe — an unmarked response settles on the estimate.
  Two unmarked/settled cases preserve provider work credited in `observe` mode:
  (1) coordinator-internal failover (marker withheld once a provider is
  credited); (2) gateway retry of an unmarked earlier response — a provider-
  dispatched `provider_*` 502 or a `no_provider` 503 from failover exhaustion
  after a billed attempt (`priorProviderDispatch`); a cold marked 502/503 does
  not poison the refund. **Deploy the coordinator before the gateway; roll back
  in reverse.** **Carried limitation:** on the coordinator's write-before-bill
  streaming / WS-tunneled terminal paths the marker is decided from the outward
  wire status, so a non-billable `503` rendered as `502` can be left unmarked and
  a subsequent `route_snapshot_failed` settled instead of refunded. This is the
  SAME outcome as pre-item-18 (route_snapshot_failed was always settled), so the
  edge is pre-existing and not worsened; a fully ledger-exact marker on these
  paths (canonical billing status, or terminal-billing-before-write) is a tracked
  follow-up.
- **(B) `route_snapshot_policy_version` marks default-cutover, not
  runtime-reconfiguration.** The policy version literal (`spec022-prereq-v0`
  = 30s-deadline era, `spec022-prereq-v1` = 300s-deadline era) marks when the
  *default* pending-deadline changed, but does not uniquely encode a
  runtime-reconfigured deadline — an operator SIGHUP-changing
  `settlement.pending_deadline_seconds` keeps the same policy-version
  literal. Per-row settlement stays correct (each row pins and hashes its
  own deadline independent of the version string), so this only affects
  report-by-policy-version aggregation, not settlement correctness. The
  **effective per-request deadline is authoritatively captured per-row** in
  `settlement_route_snapshots.pending_deadline_seconds` (set from the runtime
  config at dispatch and included in the route-snapshot digest), so it is
  recoverable — independent of the coarse version literal — as long as the pinned
  route-snapshot row is retained (verdict and snapshot rows are co-retained; no
  repository pruning path removes a snapshot ahead of its verdict). **Reporting
  that needs the effective deadline MUST read/group by that column, not the
  version string.** Accordingly, the `settlement_verdict_counters` diagnostics
  (`/admin/ledger/summary`) now disaggregate by the effective
  `pending_deadline_seconds` (resolved from the route snapshot via
  `route_snapshot_digest`), so counters are no longer merged across deadline
  regimes under one policy version (item 19). Deadline `0` is reserved as the
  **unknown** sentinel: a verdict whose route-snapshot row is absent reports `0`
  (which itself groups all unknown regimes together — an accepted degenerate case,
  not a valid 1..900 deadline). Fully deriving a single authoritative version
  from the effective policy object (so the version literal *itself* tracks
  runtime reconfiguration) remains the unimplemented SPEC-022 R-1.1 policy
  object; carried as a follow-up.

## Open questions

None for v0.1.5. Deferred implementation details belong in the receipt-profile
spec or the SPEC-022 implementation prompt, not in the locked settlement gate.

## Decision log

- **D-022-1: Product-wide trust floor.** This SPEC is not limited to a trial
  cohort or a temporary launch phase. It defines the first paid-product trust
  floor.
- **D-022-2: Streaming included.** Streaming is a primary buyer workflow for
  agentic tooling. A gate that excludes streaming would leave the most important
  money path outside the trust model.
- **D-022-3: Attestation deferred.** Model-integrity settlement is valuable
  before hardware and runtime attestation, but product language must not
  overclaim.
- **D-022-4: No silent fallback.** Missing or invalid receipts are operational
  problems, not permission to final-debit buyers or pay providers from
  self-reported usage.
- **D-022-5: Receipt ownership stays with receipt specs.** SPEC-022 requires a
  settlement-capable receipt profile, but SPEC-015 v0.4 or a successor receipt
  spec owns the wire shape and verifier semantics.
- **D-022-6: Buyer retrieval is not the money gate.** Internal settlement
  verification is mandatory. Buyer receipt retrieval is optional and must not
  block or define provider settlement.
- **D-022-7: Provider hash reporting boundary is disclosed.** SPEC-022 earns a
  settlement claim that the provider-reported request-start model hash matched
  the signed catalog and settlement receipt. It deliberately does not claim to
  detect a provider that falsifies its own hash measurement before hardware or
  runtime attestation exists.
- **D-022-8: Streaming failover settles per attempt.** A buyer request may
  aggregate multiple provider attempts for UX, but SPEC-022 money movement is
  per attempt. Only verified per-attempt prefixes can become buyer-final or
  provider-creditable.
- **D-022-9: Pool operator attestation is bounded administrative trust
  (v0.2.0, #1690).** D-022-4 still holds for the network. Inside a
  single-operator Trusted Pool whose signed policy allowlists an external
  runtime, the operator that reports the usage is the operator that set the
  policy and receives the credit. There, a verified receipt of the operator's
  own usage, under SPEC-005 ceilings, is the trusted usage source (R-12). It
  is never used for global traffic or third-party supply.
- **D-022-10: Relay-blind settlement is content-free and never `verified`
  (v0.3.0, #1851).** A relay that cannot read the request cannot check prompt
  or output hashes, and SPEC-041/SPEC-049 forbid inventing plaintext hashes from
  ciphertext. R-14 instead binds the content-free facts every party can check:
  catalog-verified model identity, the envelope digest, the emitted response
  bytes, and usage that the buyer capped in advance and the provider signed.
  D-022-4 still holds: no receipt, no payment. A distinct outcome keeps that
  weaker usage source out of every verified-work claim. Reusing `verified`, or
  paying on the outcome string without the entrypoint and basis binding, would
  weaken enforce for every request, so both are forbidden.
