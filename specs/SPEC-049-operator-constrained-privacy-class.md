# SPEC-049 - Operator-Constrained Privacy Class

**Version:** 0.10.0
Status: draft
Owner: @Augustas11
Issue: https://github.com/Augustas11/macprovider/issues/1749
Audit history: v0.1.0 is the initial default-off Beta contract. v0.2.0 replaces per-provider operator pinning with automatic enrollment, release-derived code approval, and an operator-signed buyer identity directory. v0.9.0 (Related: #2552) defaults privacy class on with fail-soft startup in gateway and coordinator, retires `device_bound_self_attested_beta` and plain SPEC-041, adds power-of-two request padding and 256-byte/100ms-tick response padding (TTFT delay <= 100ms), anchors buyer trust in Apple App Attest + an offline-signed approved `cdhash` list + an online-signed directory appended to a public transparency log, adds the cross-platform Go streaming sidecar, and eliminates unsalted content hashes from storage and receipts.

```json
{
  "spec_id": "SPEC-049",
  "title": "Operator-Constrained Privacy Class",
  "version": "0.10.0",
  "path": "specs/SPEC-049-operator-constrained-privacy-class.md",
  "status": "draft",
  "owner": "@Augustas11",
  "authority_domains": ["operator-constrained-privacy-class"],
  "supersedes": [],
  "depends_on": ["SPEC-001", "SPEC-002", "SPEC-006", "SPEC-008", "SPEC-015", "SPEC-022", "SPEC-025", "SPEC-033", "SPEC-037", "SPEC-041", "SPEC-042"],
  "implementation_status": "pending-reconciliation",
  "production_status": "not-deployed",
  "last_reconciled_commit": null,
  "last_reconciled_at": null,
  "evidence": [],
  "requirement_id_migration": "complete",
  "gap": {
    "verdict": "DECISION_REQUIRED",
    "owner": "@Augustas11",
    "issue": "https://github.com/Augustas11/macprovider/issues/1749",
    "rationale": "SPEC-049 defines the Beta operator-constrained privacy class. v0.2.0 adds automatic provider enrollment, release-derived code approval, and the operator-signed identity directory; the coordinator, gateway, and buyer client stay default-off and the provider enters the class only on an eligible signed host. The signed JOURNEY-PRIVACY-CLASS-BETA hardware result for the v0.1 requirement set is committed (#1839, #1864), and the v0.1.4 one-time staged-canary exception is recorded (§8.1, Entry 249) and superseded for v0.2.0 code by §8.2. The CLI224 eligible-network activation is recorded in §8.3 and Entries 251 and 252: the class runs in production under §8.3 without expiry, and SPEC-049-R023 promotion is not required for operation. v0.5.0 adds the `code_bound_attested` label (SPEC-049-R033..SPEC-049-R035), granted only to a posture asserted by the App Attest key that SPEC-033 recorded for the provider; providers without App Attest keep `device_bound_self_attested_beta` unchanged. v0.6.0 makes the SPEC-037 KV disk-tier exclusion per request: the tier may be on for ordinary traffic and privacy-class requests bypass it (SPEC-049-R010). v0.7.0 keeps the SPEC-038 continuous-batching replay claim of a privacy-class request in process memory only (SPEC-049-R010). A full signed v0.2 journey, a real-hardware code-bound run, and SPEC-049-R023 remain pending, and every requirement stays pending. No conformance promotion is made by this draft."
  }
}
```

## 1. Purpose, scope, and claims

SPEC-049 defines a Beta privacy class, `operator_constrained_beta_v1`, layered on the SPEC-041 relay-blind pilot. The coordinator, gateway, and buyer client keep the class off until configured. A provider enters it automatically when it runs an eligible signed release (SPEC-049-R024), and the coordinator enrolls its keys without a per-provider operator step (SPEC-049-R025). SPEC-041 hides request content from the gateway and coordinator but leaves responses visible to relays and places no constraint on how the provider operator handles plaintext. SPEC-049 adds three things on top of SPEC-041:

1. response encryption from the provider runtime to the buyer reference client, so response content is also hidden from the gateway and coordinator;
2. a provider runtime mode that, on a genuine approved signed release, blocks or refuses the documented ordinary operator access paths to plaintext; and
3. a coordinator routing gate that admits privacy-class work only to providers whose freshly signed runtime posture proves that mode is in force, with no failover and no silent downgrade.

The provider runtime reads plaintext to infer. SPEC-049 does not hide content from the provider runtime. It constrains the ordinary paths by which the person operating the provider Mac could read that plaintext.

### 1.1 Exact claims

From v0.9.0 (Related: #2552), `code_bound_attested` is the sole assurance label admitted for privacy-class routing. `device_bound_self_attested_beta` is retired and MUST NOT be routed or selected for privacy-class work, because its self-reported posture and device-bound key can be forged by a modified runtime binary. The coordinator chooses the label of each verified posture from what it verified, never from a provider field (SPEC-049-R033), and sends the App Attest attestation, assertion chain, posture, and key-record digests so the buyer independently verifies them (SPEC-049-R016, SPEC-049-R034).

`code_bound_attested` (v0.5.0, sole active label from v0.9.0) is granted only to a posture that passes every SPEC-049-R033 check. Its exact claim is:

> The provider runtime reads plaintext to infer in unified RAM (Apple Silicon provides no GPU confidential-compute or encrypted-memory enclave to third parties). On a genuine, approved, reproducibly built, signed release runtime, the documented ordinary operator access paths are blocked or refused by routing: debugger attach, core dumps, crash reports, logs, traces, receipts, disk cache, conversation cache, plaintext proxy or subprocess, dev or debug builds, and SIP-off hosts. In addition, the posture that admitted this request was asserted by the App Attest key that Apple certified for the team-signed Malibu.app on a Mac whose key access policy reported SIP and Full Security when the key was attested, and Malibu.app asserted it only after the kernel identified the requesting process as the team-signed provider runtime with the posture's approved, offline-signed code identity (`cdhash`) and hardened, non-debugged code-signing flags. Both the coordinator and the buyer verify the Apple App Attest attestation, assertion chain, posture, key-record digests, the offline-signed approved `cdhash` list, and the public append-only transparency log recording every online-signed directory version. A kernel or firmware compromise with SIP on, physical access, or Apple itself can still defeat the claim.

Buyer-facing surfaces carry the exact scope string, protection lists, and residual-risk lists fixed in SPEC-049-R020 for `code_bound_attested`.

### 1.2 Non-claims

The privacy class MUST NOT be described as confidential compute, a hardware enclave, a TEE, provider-blind inference, end-to-end encryption that excludes the provider, buyer-verifiable attestation, Apple attesting the inference binary itself (Apple attests Malibu.app; Malibu.app checks the runtime through the kernel), anonymous routing, unlinkable settlement, protection against a root or kernel-level operator, or proof that the provider did not retain plaintext. It does not hide request metadata (account, model, sizes, timing, token counts, status, and the SPEC-041-R003 `requires` capability declaration, which says only whether the request needs SPEC-019 §1a non-strict `json_schema` mode) from relays. Under `device_bound_self_attested_beta` it MUST NOT be described as code-bound attestation or remote attestation of the executing binary. Under `code_bound_attested` it MAY be described only by the exact SPEC-049-R020 strings of that label, and never as proof of the GPU, unified-memory, or swap state.

### 1.3 Scope

In scope from v0.9.0 (Related: #2552): the global pool and an authorized Trusted Pool selection under SPEC-049-R032; endpoint families `chat_completions`, `responses`, and `messages` including multimodal images (`image_url`) and all `tool_choice` values; stream and non-stream; decrypting clients: the SPEC-041 reference buyer client (`relay-blind-client`), the SPEC-045 `macprovider-cli consume` local privacy client, Malibu.app, and the cross-platform Go streaming sidecar (`malibu-privacy-proxy`, built on `relayblind`) exposing an OpenAI-compatible localhost endpoint for buyer backends (such as Dextr); native in-process MLX serving only; `code_bound_attested` postures only (providers whose Malibu.app holds the App Attest key recorded by SPEC-033 §5.7.1 and whose runtime reaches that app's local attestor); buyer-side verification of the Apple App Attest attestation, assertion chain, posture, key-record digests, an offline-signed list of approved reproducible `cdhash` values, and an online-signed directory appended to a public append-only transparency log (with no config-pin override for privacy records); power-of-two request padding and 256-byte bucketed response frames flushed on a 100 ms time tick (TTFT added delay <= 100 ms).

Out of scope: browser or third-party clients acting as decrypting clients without a buyer-side decrypting proxy/client (encrypting at the gateway would still expose plaintext to Malibu); `device_bound_self_attested_beta` postures (retired); plain SPEC-041 relay-blind without this class (retired once privacy class is enabled); loopback, subprocess, or IPC provider runtimes; a pool selection made by a wallet session or a demo account; App Attest in the development (`appattestdevelop`) environment; GPU TEE / confidential-compute isolation on Apple Silicon.

### 1.4 Carry-forward from earlier planning

This SPEC carries forward the following decisions from the stale Product Build 2 and Build 4 planning (issues #1643 and #1645, PR #1471), which are otherwise superseded by this contract:

- exact provider binding before encryption: the buyer encrypts only to one exact provider key record bound by the reservation, never to a pool or a class of providers;
- at-most-once send with no failover: a privacy-class envelope is dispatched at most once to exactly the reserved provider session, and any postdispatch uncertainty recovers with `do_not_resubmit`;
- no silent downgrade: a request that asked for the privacy class either receives the privacy class end to end or fails with a typed error; it never falls back to SPEC-041 relay-blind without the class, to SPEC-008 provider-leg encryption, or to plaintext;
- unknown revocation freshness means the key is unavailable.

Trusted Pool composition is defined by SPEC-049-R032 (v0.4.0) together with the SPEC-042 0.0.43 amendment of SPEC-042-R009. The buyer still encrypts to one exact provider key record bound by the reservation, never to a pool. Pool identity, manifest version and digest, and generation bind into the reservation row, which the AAD binds through `provider_binding`, and into the route snapshot and settlement; they are not added to the AAD bytes or the posture.

### 1.5 v0.2 automatic enrollment

v0.1 required the operator to copy each provider's Secure Enclave public key and relay-blind identity into coordinator configuration, to add each signed release's code identity by hand, and to hand every buyer a per-provider pin file. v0.2 replaces those steps, by explicit operator decision, with:

1. provider default-on: an eligible signed release on a SIP-on host enters privacy mode and creates its keys without a flag (SPEC-049-R024);
2. automatic enrollment: the first posture that verifies under an approved code identity durably binds the provider's keys to its authenticated provider ID, and a later different key quarantines instead of replacing it (SPEC-049-R025, SPEC-049-R026);
3. release-derived approval: every signed release whose `pearl-release.json` carries the SPEC-025 §6.2.1 `provider_code_identity` is approved without a configuration edit (SPEC-049-R027);
4. an operator-signed identity directory that the buyer client verifies against one pinned directory key (SPEC-049-R028).

The claim of §1.1 and the non-claims of §1.2 are unchanged. §2.6 states what enrollment adds to the trust base.

## 2. Threat model

### 2.1 Protected asset

The protected asset is the plaintext of one privacy-class request and its response: messages, tool definitions, response schemas, generated content, and any derived key material (the SPEC-041 shared secret, request key, and the SPEC-049 response key). Request metadata that SPEC-041 leaves in the clear remains in the clear.

### 2.2 Adversaries and capabilities

- **Relays (gateway, coordinator, their operators, and their logs/stores).** They see buyer authentication, model, caps, sizes, timing, token counts, status, and opaque ciphertext. They MUST NOT obtain request or response plaintext.
- **Ordinary provider operator.** A non-root user, or an administrator acting through ordinary tools, on the provider Mac who runs the approved signed release unmodified and tries to read plaintext through: attaching a debugger (`lldb`, `dtrace` pid provider, `task_for_pid`); inducing core dumps; reading logs, trace output, receipts, telemetry, or state files; reading the KV disk tier or conversation cache; routing the runtime through a plaintext loopback proxy or subprocess; running a dev, debug, unsigned, or re-signed build; or running on a host with System Integrity Protection disabled. The privacy class constrains this adversary.
- **Modifying operator.** An operator who patches, rebuilds, or re-signs the runtime binary or Malibu.app. Because the Secure Enclave posture key is device-bound and not code-bound (§2.4), this adversary can forge posture and code identity and is served `device_bound_self_attested_beta` reservations; that label discloses it as a residual risk. It cannot obtain a `code_bound_attested` posture (§2.7).
- **Privileged operator.** Root with SIP bypass, kernel extension, firmware, or hardware access, or a kernel compromise while SIP stays on. Not constrained under either label; disclosed.
- **Credential holder.** Anyone who holds a provider's admission credential and can open an authenticated provider session for its provider ID, including from a different Mac. Before enrollment this adversary can enroll keys it controls (§2.6). After enrollment it cannot replace the enrolled keys without a quarantine (SPEC-049-R026).
- **Coordinator operator and coordinator host.** The coordinator holds the enrollment table and the online directory signing key (SPEC-049-R028). Whoever controls the coordinator host can enroll or sign a provider identity of its choice and route privacy-class requests to it. v0.1 kept the buyer pin outside the coordinator path; v0.2 puts the coordinator in the buyer's trust path for provider identity. Disclosed (§2.6).

### 2.3 Trust boundary

The trust boundary is the address space of one approved, signed, hardened-runtime provider process on a host reporting SIP on. Inside that boundary plaintext exists in memory. Everything outside it (relays, other local processes, disk, logs, other users) is outside the boundary. The buyer reference client is the other end of the boundary and is trusted by its own user.

The KV disk tier (SPEC-037) is outside the boundary. Since v0.6.0 the exclusion is per request, not per process: the same process MAY keep the tier on for ordinary traffic, and no privacy-class KV, token, or derived state ever reaches it (SPEC-049-R010). The operator who reads the tier therefore sees only ordinary entries. The tier's encrypted files are writable by the same-user operator, so a privacy-mode process with the tier on also parses operator-writable files for ordinary traffic. A memory-safety bug in that parser is the disclosed residual risk "compromise of the live runtime process" (§2.5, §2.8), not a new path.

### 2.4 Why posture is self-attested

The release CLI cannot carry a `keychain-access-groups` entitlement without a provisioning profile, so the Secure Enclave identity falls back to a keychain item without an access group or to a file-backed CryptoKit Secure Enclave key blob. Either way the key is bound to the device's Secure Enclave but any process of the same user can ask the Secure Enclave to sign with it. A modified binary running as the same user can therefore produce a valid signature over a forged posture statement. The posture signature proves "a process on the pinned device signed this", not "the approved code signed this". Both backends are equally device-bound and not code-bound and both are eligible in Beta; making the file backend ineligible would leave no eligible provider.

### 2.5 Residual risks

The following residual risks are accepted for Beta and MUST be disclosed by SPEC-049-R020:

- a modified binary can forge posture because the Secure Enclave key is device-bound, not code-bound;
- root, SIP bypass, kernel, or firmware compromise;
- physical or hardware attacks;
- GPU and unified-memory residue after a request;
- encrypted swap and hibernation images containing plaintext pages;
- compromise of the live runtime process (memory-safety bug, malicious model artifact);
- a malicious signed release or supply-chain compromise;
- register and stack residue in crash reports;
- the Secure Boot security level is not evaluated;
- immutable Swift `String` copies of the prompt cannot be zeroized;
- relays observe sizes, timing, and token counts;
- provider identity is enrolled on the first attested session of a provider ID (§2.6);
- the coordinator operator signs the provider identity directory (§2.6).

### 2.6 What automatic enrollment trusts

Enrollment is trust on first attested use, bound to the authenticated provider ID. The coordinator enrolls a provider's Secure Enclave public key and relay-blind identity public key on the first posture that, for that provider ID's live authenticated session, is signed by both claimed keys over the coordinator's fresh nonce, reports every SPEC-049-R006 required value, matches an approved and not denied code identity, and matches the session's SPEC-008 Secure Enclave key when the session carries one.

Enrollment protects against:

- a later session for the same provider ID replacing an enrolled key: any different key quarantines the provider and is never enrolled automatically (SPEC-049-R026);
- one identity key or Secure Enclave key serving two provider IDs at once;
- a relay substituting a buyer pin: the buyer accepts only directory entries signed by its pinned directory key, unexpired, and not revoked (SPEC-049-R028);
- a stale buyer view: a directory older than its signed expiry is rejected, and a quarantined or re-enrolled identity is published as revoked.
- an identity key rotation that the enrolled identity key and the enrolled Secure Enclave key did not both sign over a fresh coordinator nonce: it quarantines and never changes the enrollment (SPEC-049-R031).

Enrollment does not protect against:

- whoever first completes an attested session for a provider ID. Posture is self-attested and device-bound, not code-bound (§2.4), so a modifying operator or a credential holder who connects first is enrolled exactly like the genuine device;
- a compromised coordinator host or operator, which can enroll, sign, and route to an identity of its choice. A buyer who must exclude the coordinator from identity trust uses an out-of-band `--identity-pin`, and an operator who must pin a specific device uses the configuration pins, which override enrollment (SPEC-049-R004);
- the residual risks of §2.5, which are unchanged.
- whoever holds the enrolled identity key and can sign with the device's Secure Enclave key rotating the identity to a key of its choice (SPEC-049-R031). That party can already sign postures and key records as the provider, so rotation adds no capability.

### 2.7 Code-bound posture (v0.5.0)

App Attest is available only to a full Mac app's main executable in a user session on macOS 27 or later; the standalone CLI, daemons, and extensions cannot use it. SPEC-033 §5.7.1 already has Malibu.app attest one App Attest key per provider ID and records it, first key wins, under the provider ID bound to the provider bearer. SPEC-049 reuses that recorded key; it creates no second App Attest key and no second attestation. The binding works as follows:

- Apple's attestation, verified once by SPEC-033 §5.7.2, certifies that the key belongs to App ID `<team>.tech.malibu.app` on a genuine Mac and that its access policy reported SIP and Full Security. A re-signed or modified Malibu.app cannot use the key.
- Malibu.app runs a local attestor (SPEC-049-R035). Before every assertion it takes the requesting process's audit token from the kernel and requires that process to be the team-signed `live.malibu.provider.cli` with valid dynamic code and hardened, non-debugged code-signing flags. It then signs, with an App Attest assertion, a closed statement that binds the posture digest, the provider's Secure Enclave and identity public keys, and the runtime code identity it observed (§4.13).
- The coordinator verifies that assertion against the public key SPEC-033 recorded for the provider ID, requires a strictly increasing durable counter, and requires the observed code identity to equal the posture's approved code identity (SPEC-049-R033).

Compared with §2.4, a code-bound posture is no longer "a process on the device signed this" but "the Apple-certified, team-signed Malibu.app vouched, after a kernel check, that the approved runtime with these keys produced this posture". Apple certifies the app, not the runtime; the runtime's identity is proven by the attested app's check. The Secure Enclave and identity keys stay device-bound: a modifying operator can still sign device-bound postures with them, which is why the code-bound label is per posture and a buyer asks for it (SPEC-049-R034). The Secure Enclave key never rotates in band (SPEC-049-R031), and the identity key may rotate: every code-bound posture names the current identity key, so a rotation needs no new App Attest binding.

### 2.8 Residual risks (code-bound label)

The following residual risks remain under `code_bound_attested` and MUST be disclosed by SPEC-049-R020:

- a kernel or firmware compromise while SIP stays on can subvert the attestor's check or the runtime's memory;
- physical or hardware attacks;
- GPU and unified-memory residue after a request;
- encrypted swap and hibernation images containing plaintext pages;
- compromise of the live runtime process (memory-safety bug, malicious model artifact);
- a malicious signed release or supply-chain compromise;
- a compromised team signing key can sign a malicious app or runtime that passes every check;
- Apple is the root of trust for the attestation, the access-policy semantics, and the key binding;
- SIP and Full Security are attested when the App Attest key is attested; later postures carry only the runtime's own `csr_check` result;
- the label is verified by the coordinator; the buyer trusts the coordinator for it and cannot verify the assertion itself;
- register and stack residue in crash reports;
- the Secure Boot security level is not evaluated;
- immutable Swift `String` copies of the prompt cannot be zeroized;
- relays observe sizes, timing, and token counts;
- provider identity is enrolled on the first attested session of a provider ID (§2.6);
- the coordinator operator signs the provider identity directory (§2.6).

## 3. Authority and composition

SPEC-049 owns authority domain `operator-constrained-privacy-class`: the privacy-class marker and its end-to-end binding, the posture statement and its verification, privacy key records and key attestations, the enrollment claim and the durable enrollment of privacy identities, release-derived code approval, the operator-signed identity directory, response encryption, the privacy routing gate, quarantine and kill switch, the privacy error inventory, and privacy disclosure strings.

- **SPEC-041** owns relay-blind identities, key records, pins, envelopes, the transcript, reservations, consume, opaque dispatch, the provider execution journal, accounting, and the relay-blind error inventory. SPEC-049 extends SPEC-041 closed schemas only by the named additions in SPEC-041 §2 (`privacy_key_records`, `privacy-class-reservation-v1`, the `privacy_class` dispatch key, and the two privacy rejection `error_code` values), only when the privacy class is requested. Every SPEC-041 obligation continues to apply to privacy-class work; SPEC-049 only adds constraints. A privacy-class request is a SPEC-041 relay-blind request plus the SPEC-049 marker.
- **SPEC-042** owns pool selection, membership, the generation fence, pool predicates, pool labels, and the pool error codes. A privacy-class request scoped to an authorized Trusted Pool is served only by a provider that is both a current eligible pool member and eligible for this class (SPEC-049-R032, SPEC-042-R009 as amended in 0.0.43). Every other pool-scoped relay-blind request is still rejected (SPEC-049-R022).
- **SPEC-008** owns provider Tier-2 trust evidence, including the Secure Enclave session key. SPEC-049 consumes it only as a cross-check (SPEC-049-R004) and does not create a new trust tier. The enrolled or operator-pinned posture key is a privacy identity, not an admission credential.
- **SPEC-015** owns receipts. The v0.4 tuple is unchanged and privacy-class work never emits one. Its only receipt is the content-free §N.13 `relay-blind-settlement-v1` receipt (SPEC-049-R010).
- **SPEC-022** owns verified-model settlement. Privacy-class work is excluded from `verified` as relay-blind work is. Under `enforce` it settles only through the SPEC-022 R-14 relay-blind lane as `relay_blind_settled`.
- **SPEC-005** owns settlement arithmetic. Unchanged.
- **SPEC-025** owns the signed `pearl-release.json` and its §6.2.1 `provider_code_identity`, and Malibu.app. SPEC-049 consumes that field as an approval source (SPEC-049-R027) and does not change it. Malibu.app hosts the SPEC-049-R035 attestor; its App Attest entitlement and signing are SPEC-025 §6.3.
- **SPEC-033** owns the App Attest challenge, verification, and the insert-only `provider_app_attest_verifications` record (§5.7.1, §5.7.2, SPEC-033-R004). SPEC-049 reads that record (key id and attested public key) to verify code-bound assertions and never writes it. The record is not an admission credential and no hardware-trust decision depends on SPEC-049.
- **SPEC-001** owns provider wire framing. SPEC-049 adds the `privacy_class` field on `inference_request`, the `privacy_posture_challenge` / `privacy_posture_response` messages, the optional `privacy_key_rotation_request` / `privacy_key_rotation_challenge` / `privacy_key_rotation` / `privacy_key_rotation_result` messages (§4.12), the optional `privacy_code_bound_evidence` and `privacy_code_bound_evidence_v2` messages (§4.13), and the `privacy_key_records` and `privacy_enrollment` advertisement fields.
- **SPEC-002** owns assignment and lifecycle. SPEC-049 adds gate checks without bypassing them.
- **SPEC-006** owns public errors, headers, and JSON/SSE compatibility. SPEC-049 adds the headers and error codes in §4, including the buyer request header `X-MacProvider-Privacy-Assurance-Required` (SPEC-049-R034), and the `GET /v1/privacy-class/directory` route (SPEC-049-R028).

## 4. Canonical primitives and wire schemas

### 4.1 Primitives

All encodings follow SPEC-041 §3: canonical unpadded base64url; u32-length-prefixed strings and byte strings; u64 big-endian unsigned integers; signed 64-bit big-endian Unix seconds; booleans as u64 `0`/`1`; set-like arrays as a u32 count followed by u32-length-framed elements in strictly ascending byte order with no duplicates. Every JSON object in this section is closed: decoders reject duplicate, unknown, missing, or null fields, non-integer numeric forms, wrong JSON types, and trailing values. `code_cdhash` is exactly 40 lowercase hexadecimal characters (the 20-byte code directory hash). Constant strings:

| Name | Value |
|---|---|
| Privacy class | `operator_constrained_beta_v1` |
| Assurance (device-bound) | `device_bound_self_attested_beta` |
| Assurance (code-bound, v0.5.0) | `code_bound_attested` |
| Response encryption | `buyer_provider_aead_v1` |
| Posture version | `privacy-posture-v1` |
| Posture signing domain | `macprovider/spec049/posture/v1` |
| Key attestation version | `privacy-key-attestation-v1` |
| Key attestation signing domain | `macprovider/spec049/key-attestation/v1` |
| Reservation version | `privacy-class-reservation-v1` |
| Response version | `privacy-response-v1` |
| Final frame version | `privacy-response-final-v1` |
| Response key label | `macprovider/spec049/response/aead/v1` |
| Response nonce-prefix label | `macprovider/spec049/response/nonce-prefix/v1` |
| Response AAD label | `privacy-response-v1` |
| Enrollment claim version | `privacy-enrollment-v1` |
| Identity directory version | `privacy-identity-directory-v1` |
| Identity directory envelope version | `privacy-identity-directory-envelope-v1` |
| Identity directory signing domain | `macprovider/spec049/identity-directory/v1` |
| Key rotation version | `privacy-key-rotation-v1` |
| Key rotation signing domain | `macprovider/spec049/key-rotation/v1` |
| Code-bound evidence version | `privacy-code-bound-v1`, `privacy-code-bound-v2` (v0.10.0) |
| Code-bound evidence signing domain | `macprovider/spec049/code-bound/v1`, `macprovider/spec049/code-bound/v2` (v0.10.0) |
| Attested runtime signing identifier | `live.malibu.provider.cli` |
| Attestor bundle identifier | `tech.malibu.app` |

### 4.2 Header marker

`X-MacProvider-Privacy-Class: operator_constrained_beta_v1`. Any other value, repeated header, or list value is invalid. The buyer sends it on the reservation and the chat request. The gateway strips every buyer-supplied copy at ingress and re-sets exactly one trusted copy on each upstream coordinator request (reservation, consume, chat) after validating the buyer's value. The coordinator echoes it on a successful privacy-class chat response. On that same response the coordinator sets exactly one `X-MacProvider-Privacy-Posture-Verified-At` header to the decimal Unix seconds of the posture verification time used by the dispatch-time gate; the gateway strips any buyer-supplied copy, requires exactly one positive integer value or returns `privacy_class_unconfirmed` without writing the body, copies the value into `usage.macprovider.privacy.posture_verified_at_unix`, and does not forward the header to the buyer.

`X-MacProvider-Privacy-Assurance-Required: code_bound_attested` (v0.5.0) is the buyer's optional request for the code-bound label. Any other value, a repeated header, or a list value is invalid, and the header is valid only with the privacy-class marker. The buyer sends it on the reservation only. The gateway strips every buyer-supplied copy on every route and re-sets exactly one trusted copy only on the upstream reservation request, after validating the buyer's value; it never forwards it on consume or chat, because the reservation row carries the label (SPEC-049-R034). On a successful privacy-class chat response the coordinator also sets exactly one `X-MacProvider-Privacy-Assurance` header to the reservation's label; the gateway takes the label from it (SPEC-049-R034).

### 4.3 `privacy-posture-v1` statement

The closed statement JSON contains exactly these fields; the signing framing encodes the domain string first and then every field in this order:

| # | Field | JSON type | Framing | Constraint |
|---|---|---|---|---|
| 1 | `version` | string | string | `privacy-posture-v1` |
| 2 | `privacy_class` | string | string | `operator_constrained_beta_v1` |
| 3 | `provider_id` | string | string | authenticated provider ID, 1..128 printable ASCII |
| 4 | `assigned_session` | string | string | current assigned session, 1..128 printable ASCII |
| 5 | `nonce` | string | raw 32 bytes | base64url of the coordinator challenge nonce |
| 6 | `sequence` | integer | u64 | strictly increasing per provider process |
| 7 | `issued_at_unix` | integer | i64 | provider clock |
| 8 | `binary_version` | string | string | provider `binaryVersion` |
| 9 | `code_cdhash` | string | string | 40 lowercase hex |
| 10 | `team_id` | string | string | 10-character Apple team identifier |
| 11 | `signing_identifier` | string | string | code-signing identifier |
| 12 | `hardened_runtime` | boolean | u64 | CS_RUNTIME set |
| 13 | `library_validation` | boolean | u64 | library validation enforced, no `disable-library-validation` |
| 14 | `get_task_allow` | boolean | u64 | `get-task-allow` entitlement or CS_GET_TASK_ALLOW present |
| 15 | `cs_debugged` | boolean | u64 | CS_DEBUGGED set |
| 16 | `p_traced` | boolean | u64 | P_TRACED set |
| 17 | `pt_deny_attach_applied` | boolean | u64 | `ptrace(PT_DENY_ATTACH)` succeeded |
| 18 | `core_dumps_disabled` | boolean | u64 | RLIMIT_CORE soft and hard are 0 |
| 19 | `sip_enabled` | boolean | u64 | `csr_check` reports SIP on |
| 20 | `runtime_source` | string | string | `native_mlx` |
| 21 | `diagnostic_env_clear` | boolean | u64 | none of the refused environment variables (SPEC-049-R007) present |
| 22 | `kv_disk_tier_disabled` | boolean | u64 | the privacy-class path cannot reach the KV disk tier or, since v0.7.0, the continuous-batching replay-claim store (SPEC-049-R010); the tier itself may be on for ordinary traffic (v0.6.0; before v0.6.0 it meant the tier was off) |
| 23 | `se_key_backend` | string | string | `keychain` or `file` |
| 24 | `privacy_key_record_digests` | array of strings | set | SPEC-041 `key_record_digest` values of every privacy key record currently advertised, 0..8 elements |

### 4.4 Posture challenge and response messages

Coordinator to provider, over the authenticated provider WebSocket:

```json
{"type": "privacy_posture_challenge", "version": 1, "nonce": "<base64url 32 random bytes>", "issued_at_unix": 0}
```

Provider to coordinator:

```json
{
  "type": "privacy_posture_response",
  "version": 1,
  "statement": { "...": "closed privacy-posture-v1 object" },
  "se_signature": "<base64url DER ECDSA-P256-SHA256 over the posture framing>",
  "identity_signature": "<base64url raw 64-byte Ed25519 over the posture framing>"
}
```

The encoded response is at most 8192 bytes. `se_signature` is made with the provider's Secure Enclave P-256 key; `identity_signature` is made with the SPEC-041 relay-blind Ed25519 identity key.

### 4.5 `privacy_key_records` and `privacy-key-attestation-v1`

Privacy key records are advertised only in the `privacy_key_records` field of `hello`, `auth_request`, and `heartbeat`, never in `relay_blind_key_records`. Each element is the closed object:

```json
{
  "key_record": { "...": "complete SPEC-041-R002 signed key record" },
  "privacy_key_attestation": {
    "version": "privacy-key-attestation-v1",
    "key_record_digest": "<SPEC-041 key_record_digest>",
    "privacy_class": "operator_constrained_beta_v1",
    "assurance": "device_bound_self_attested_beta",
    "binary_version": "<provider binaryVersion>",
    "code_cdhash": "<40 lowercase hex>",
    "not_before_unix": 0,
    "expires_at_unix": 0
  },
  "signature": "<base64url raw 64-byte Ed25519 over the attestation framing>"
}
```

The attestation framing is the domain string `macprovider/spec049/key-attestation/v1` followed by the attestation fields in the order shown, strings as strings and times as i64. `assurance` is always `device_bound_self_attested_beta`: the identity key that signs the attestation is device-bound under either label, and the code-bound label is the coordinator's verification of the posture (SPEC-049-R033), not a property the provider attests. `key_record_digest`, `not_before_unix`, and `expires_at_unix` MUST equal the embedded key record's values. A record set holds at most 8 elements.

### 4.6 `privacy-class-reservation-v1`

The reservation request body is the unchanged SPEC-041-R004 closed request; the privacy class is selected only by the header. The closed success response is the SPEC-041-R004 response field set with `version` set to `privacy-class-reservation-v1` plus exactly these additional fields:

- `privacy_class`: `operator_constrained_beta_v1`;
- `privacy_assurance`: the reservation's label (SPEC-049-R034): `code_bound_attested` when the buyer required it, `device_bound_self_attested_beta` otherwise;
- `privacy_key_attestation`: the closed attestation object of §4.5 for the reserved `key_record`;
- `privacy_key_attestation_signature`: its Ed25519 signature;
- `privacy_posture_verified_at_unix`: the coordinator verification time of the posture that listed this key digest.

A `relay-blind-reservation-v1` response never carries these fields; a `privacy-class-reservation-v1` response always carries all of them. A pool-scoped `privacy-class-reservation-v1` response (SPEC-049-R032) carries exactly three more fields: `pool_id` (the selected pool), `pool_manifest_version` (positive integer), and `pool_manifest_core_digest` (the SPEC-042 manifest core digest), from the pool snapshot the reservation captured. A global reservation response never carries them.

### 4.7 Dispatch marker

The SPEC-041 opaque dispatch context and the SPEC-001 `inference_request` both carry `"privacy_class": "operator_constrained_beta_v1"` for privacy-class work and omit the key otherwise. Under SPEC-008 wrapping the field is inside the protected payload.

### 4.8 Response encryption

Keys derive from the SPEC-041-R003 transcript and shared secret of the same envelope:

```text
transcript   = SHA256("macprovider/spec041/relay-blind/transcript/v1" || aad)
response_key = HKDF-SHA256(shared_secret, transcript, "macprovider/spec049/response/aead/v1", 32)
nonce_prefix = HKDF-SHA256(shared_secret, transcript, "macprovider/spec049/response/nonce-prefix/v1", 4)
nonce(seq)   = nonce_prefix || u64be(seq)
frame_aad    = frame("privacy-response-v1") || frame(envelope_digest text) || frame(kid text)
               || frame(request_id) || u64(stream) || u64(seq) || u64(final)
```

`frame()` is the SPEC-041 u32-length string framing; `envelope_digest` is the canonical base64url SPEC-041 envelope digest; `stream` and `final` are u64 `0`/`1`. Each frame is AES-256-GCM over its plaintext with `frame_aad`; `ciphertext` is base64url of ciphertext followed by the 16-byte tag.

Frame plaintexts:

- **Stream:** each non-final frame's plaintext is the exact bytes of one SSE event the ordinary path would have emitted for that request, including content deltas, finish, and the ordinary usage event and `data: [DONE]`.
- **Non-stream:** frame 0 is the exact ordinary JSON response body.
- **Final frame (both):** the closed JSON `{"version":"privacy-response-final-v1","status":"complete|error|cancelled","prompt_tokens":n,"completion_tokens":n}` with nonnegative integers.

`seq` starts at 0, is contiguous, is less than 2^32, and exactly one frame has `final: true`, which is the last frame.

Stream wire, forwarded opaquely by relays:

```text
data: {"object":"macprovider.privacy_frame","version":"privacy-response-v1","seq":0,"final":false,"ciphertext":"<b64url>"}

data: {"object":"macprovider.privacy_frame","version":"privacy-response-v1","seq":N,"final":true,"ciphertext":"<b64url>"}

data: {"object":"chat.completion.chunk","model":"<canonical model>","choices":[],"usage":{"prompt_tokens":n,"completion_tokens":n,"total_tokens":n}}

data: [DONE]
```

Non-stream wire:

```json
{
  "object": "macprovider.privacy_response",
  "version": "privacy-response-v1",
  "frames": [
    {"object": "macprovider.privacy_frame", "version": "privacy-response-v1", "seq": 0, "final": false, "ciphertext": "<b64url>"},
    {"object": "macprovider.privacy_frame", "version": "privacy-response-v1", "seq": 1, "final": true, "ciphertext": "<b64url>"}
  ],
  "usage": {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0}
}
```

The clear usage chunk and the non-stream `usage` object are the only clear content. The gateway MAY add only `usage.macprovider` (SPEC-041-R006 metadata plus `usage.macprovider.privacy`, SPEC-049-R020) to them.

### 4.9 Error inventory

All errors use SPEC-006-compatible envelopes with bounded `error.macprovider` metadata, `retryable`, and `retry_action` as in SPEC-041-R006.

| Code | HTTP | Retryable | Retry action | Emitted when |
|---|---:|---:|---|---|
| `privacy_class_disabled` | 503 | no | `none` | the privacy class is disabled by configuration or the kill switch at the emitting component, including the identity directory route |
| `privacy_class_unavailable` | 503 | no | `none` | no eligible provider, quarantined provider, unapproved code identity, reservation-version mismatch before consume, or an identity directory that cannot be built or signed |
| `privacy_class_downgrade_rejected` | 400 | no | `none` | invalid header value, header on a plaintext body, header/reservation mismatch, a pool selection that differs from the reservation's pool (SPEC-049-R032), marker mismatch at the provider, or a pool-scoped request this class cannot serve (SPEC-049-R022) |
| `privacy_class_posture_stale` | 503 | yes | `new_reservation_and_envelope` | posture expired or session changed between reservation and dispatch, or the provider pre-decrypt recheck failed with bound rejection evidence |
| `privacy_class_unconfirmed` | 500 | no | `do_not_resubmit` | a dispatched privacy request returned without exactly one privacy-class echo and exactly one positive `X-MacProvider-Privacy-Posture-Verified-At` value, or privacy completion cannot be confirmed |

`do_not_resubmit` overrides every predispatch action when postdispatch uncertainty exists, exactly as in SPEC-041-R006. SPEC-041-R007 codes continue to apply to the relay-blind layer of the same request.

### 4.10 `privacy-enrollment-v1` claim

A provider in privacy mode advertises, beside `privacy_key_records` in `hello`, `auth_request`, and `heartbeat`, the closed object:

```json
{
  "version": "privacy-enrollment-v1",
  "identity_public_key": "<canonical base64url raw 32-byte Ed25519 relay-blind identity public key>",
  "se_public_key": "<canonical standard base64 raw 64-byte P-256 X||Y Secure Enclave public key>"
}
```

The claim is public material and carries no signature of its own. The coordinator never trusts it alone: it uses the claimed keys only to verify the provider's own key records and the next posture response, and enrolls them only under SPEC-049-R025. A field is omitted, never null. A provider that advertises no privacy key records omits the claim.

### 4.11 `privacy-identity-directory-v1`

The closed directory payload:

```json
{
  "version": "privacy-identity-directory-v1",
  "privacy_class": "operator_constrained_beta_v1",
  "issued_at_unix": 0,
  "expires_at_unix": 0,
  "entries": [
    {
      "identity_public_key": "<canonical base64url raw 32-byte Ed25519 public key>",
      "fingerprint": "<canonical base64url SHA-256 of the raw identity public key>",
      "se_public_key_fingerprint": "<canonical base64url SHA-256 of the raw 64-byte P-256 X||Y point>",
      "source": "enrolled|operator_pin",
      "enrolled_at_unix": 0,
      "revoked": false
    }
  ]
}
```

`expires_at_unix - issued_at_unix` is 60..3600. `entries` holds 0..4096 elements sorted by `fingerprint` in strictly ascending byte order with no duplicate fingerprint. `fingerprint` MUST equal the SPEC-041 fingerprint of `identity_public_key`. Entries carry no provider ID and no model scope: the key record that the reservation returns is signed by the identity and carries its own model scope (SPEC-041-R002).

The signed envelope, which is the exact response body of the directory route:

```json
{
  "version": "privacy-identity-directory-envelope-v1",
  "key_id": "<canonical base64url SHA-256 of the raw 32-byte Ed25519 directory public key>",
  "payload": "<canonical base64url of the exact UTF-8 payload bytes>",
  "signature": "<canonical base64url raw 64-byte Ed25519 signature>"
}
```

The signature covers `frame("macprovider/spec049/identity-directory/v1") || frame(payload bytes)` with the SPEC-041 u32 length framing. Verifiers decode `payload`, verify the signature over those exact bytes, and only then parse them as the closed payload; they never re-serialize JSON to verify. The envelope is at most 1 MiB.
### 4.12 `privacy-key-rotation-v1`

Four optional messages over the authenticated provider WebSocket carry the SPEC-049-R031 identity key rotation. Each is a closed object.

Provider to coordinator, asking for a rotation nonce. The request is closed: exactly these two fields. The coordinator ignores any other form:

```json
{"type": "privacy_key_rotation_request", "version": 1}
```

Coordinator to provider:

```json
{"type": "privacy_key_rotation_challenge", "version": 1, "nonce": "<base64url 32 random bytes>", "issued_at_unix": 0}
```

Provider to coordinator, at most 16384 encoded bytes:

```json
{
  "type": "privacy_key_rotation",
  "version": 1,
  "statement": { "...": "closed privacy-key-rotation-v1 object" },
  "posture": { "...": "closed privacy-posture-v1 object" },
  "se_signature": "<base64url DER ECDSA-P256-SHA256 by the enrolled Secure Enclave key over the rotation framing>",
  "previous_identity_signature": "<base64url raw 64-byte Ed25519 by the enrolled identity key over the rotation framing>",
  "identity_signature": "<base64url raw 64-byte Ed25519 by the new identity key over the rotation framing>"
}
```

The rotation statement; the signing framing encodes the domain `macprovider/spec049/key-rotation/v1` first and then every field in this order:

| # | Field | JSON type | Framing | Constraint |
|---|---|---|---|---|
| 1 | `version` | string | string | `privacy-key-rotation-v1` |
| 2 | `privacy_class` | string | string | `operator_constrained_beta_v1` |
| 3 | `provider_id` | string | string | authenticated provider ID, 1..128 printable ASCII |
| 4 | `assigned_session` | string | string | current assigned session, 1..128 printable ASCII |
| 5 | `nonce` | string | raw 32 bytes | base64url of the rotation challenge nonce |
| 6 | `issued_at_unix` | integer | i64 | provider clock |
| 7 | `previous_identity_public_key` | string | string | canonical base64url raw 32-byte Ed25519, the enrolled identity key |
| 8 | `identity_public_key` | string | string | canonical base64url raw 32-byte Ed25519, the new identity key |
| 9 | `se_public_key` | string | string | canonical standard base64 raw 64-byte P-256 X\|\|Y, the enrolled Secure Enclave key |
| 10 | `posture_digest` | string | string | canonical base64url SHA-256 of the §4.3 framing of `posture` |

`posture` is a complete §4.3 statement whose `nonce` equals the rotation nonce. It carries no signatures of its own: the three rotation signatures cover it through `posture_digest`.

Coordinator to provider:

```json
{"type": "privacy_key_rotation_result", "version": 1, "nonce": "<the challenge nonce>", "status": "accepted|rejected", "reason": "<bounded code>"}
```

`nonce` is the challenge nonce, or the empty string when the coordinator refused before issuing one. `reason` is `accepted` on acceptance and otherwise one of `rotation_unavailable`, `rotation_invalid`, `rotation_identity_pinned`, `rotation_not_enrolled`, `rotation_key_in_use`, `rotation_unapproved_code_identity`, `rotation_stale`, `rotation_quarantined`, or `rotation_store_unavailable`.

### 4.13 `privacy-code-bound-v1` evidence (v0.5.0)

One optional message, provider to coordinator, over the authenticated provider WebSocket. The provider sends it immediately before the `privacy_posture_response` it belongs to, on the same session. It is a closed object of at most 8192 encoded bytes:

```json
{
  "type": "privacy_code_bound_evidence",
  "version": 1,
  "statement": { "...": "closed privacy-code-bound-v1 object" },
  "assertion": "<canonical base64url of the App Attest assertion object>"
}
```

The statement; the signing framing encodes the domain `macprovider/spec049/code-bound/v1` first and then every field in this order:

| # | Field | JSON type | Framing | Constraint |
|---|---|---|---|---|
| 1 | `version` | string | string | `privacy-code-bound-v1` |
| 2 | `privacy_class` | string | string | `operator_constrained_beta_v1` |
| 3 | `provider_id` | string | string | authenticated provider ID, 1..128 printable ASCII |
| 4 | `assigned_session` | string | string | current assigned session, 1..128 printable ASCII |
| 5 | `nonce` | string | raw 32 bytes | base64url of the posture challenge nonce |
| 6 | `posture_digest` | string | raw 32 bytes | canonical base64url SHA-256 of the §4.3 framing of the posture this evidence belongs to |
| 7 | `se_public_key` | string | string | canonical standard base64 raw 64-byte P-256 X\|\|Y Secure Enclave public key |
| 8 | `identity_public_key` | string | string | canonical base64url raw 32-byte Ed25519 relay-blind identity public key |
| 9 | `app_attest_key_id` | string | raw 32 bytes | canonical base64url of the App Attest key id the attestor used |
| 10 | `runtime_team_id` | string | string | 10-character team identifier the attestor read from the requesting process's code signature |
| 11 | `runtime_signing_identifier` | string | string | signing identifier the attestor read; `live.malibu.provider.cli` |
| 12 | `runtime_cdhash` | string | string | 40 lowercase hex; the requesting process's dynamic cdhash |
| 13 | `runtime_cs_flags` | integer | u64 | 0..4294967295; the requesting process's dynamic code-signing flags |
| 14 | `checked_at_unix` | integer | i64 | attestor clock when its check of the requesting process completed |

`assertion` is the unmodified output of `DCAppAttestService.generateAssertion` for the key `app_attest_key_id` with `clientDataHash = SHA-256(statement framing)`. Decoded, it is 1..2048 bytes and exactly one definite-length CBOR map with exactly the two text keys `signature` (a DER ECDSA P-256 signature of at most 72 bytes) and `authenticatorData` (37 bytes: rpIdHash, flags, and the u32 big-endian signature counter, optionally followed by exactly one CBOR extensions map; at most 512 bytes), the shape SPEC-033 §5.7.2's verifier already checks.

Required code-signing flags: CS_VALID (0x1), CS_HARD (0x100), CS_KILL (0x200), and CS_RUNTIME (0x10000). Forbidden: CS_ADHOC (0x2), CS_GET_TASK_ALLOW (0x4), CS_INVALID_ALLOWED (0x20), and CS_DEBUGGED (0x10000000).

**Local attestor channel.** The runtime reaches Malibu.app's attestor (SPEC-049-R035) over the Unix-domain stream socket `~/Library/Application Support/Malibu/privacy/attestor.sock` of the same user. Each frame is a u32 big-endian body length (1..16384) followed by canonical JSON (sorted keys, no insignificant whitespace). The runtime sends the closed request:

```json
{"type": "code_bound_assert_request", "version": 1, "provider_id": "...", "assigned_session": "...", "nonce": "...", "posture_digest": "...", "se_public_key": "...", "identity_public_key": "..."}
```

The attestor answers one closed reply, either `{"type": "code_bound_assert_result", "version": 1, "status": "asserted", "statement": {...}, "assertion": "..."}`, whose statement fields 1..8 echo the request, or `{"type": "code_bound_assert_result", "version": 1, "status": "unavailable", "reason": "<bounded code>"}` with `reason` one of `unsupported`, `no_key`, `key_invalid`, `peer_rejected`, `rate_limited`, `invalid_request`, or `assertion_failed`. The channel carries only these public values: no request or response plaintext, no SPEC-041 or SPEC-049 envelope or response keys, and no private key material.

**`privacy-code-bound-v2` (v0.10.0).** The v2 statement has the same fields, order, and constraints as v1, except that `version` is `privacy-code-bound-v2` and the framing starts with the domain `macprovider/spec049/code-bound/v2`. Its message has the same closed shape with `type` `privacy_code_bound_evidence_v2`; a message type and a statement version that do not match are invalid. An assertion over one version never verifies as the other.

The v2 channel is a Mach service named `tech.malibu.app.privacy-code-bound` in the user's login session. One request is one Mach message without port descriptors, with message id 0x4D504331, whose body is the v1 frame (length prefix and canonical JSON request). The reply is one message with id 0x4D504332 on the request's reply port, whose body is the v1 reply frame with a v2 statement. The attestor identifies the requesting process only from the audit token the kernel attaches to that request message.

## 5. Normative requirements

### SPEC-049-R001 - Enablement in every component

From v0.9.0 (Related: #2552), the coordinator (`privacy_class.enabled: true`), gateway (`features.privacy_class.enabled: true` and `features.relay_blind_requests.enabled: true`), and buyer clients (`relay-blind-client`, `macprovider-cli consume`, Malibu.app, and `malibu-privacy-proxy`, with `--privacy-class` and `code_bound_attested` as defaults) MUST each default the privacy class on. **Fail-soft startup:** if runtime prerequisites such as the directory signing key, transparency-log config, or App Attest config are absent on a host where the class is enabled by default, the gateway and coordinator MUST still boot cleanly and serve ordinary traffic, while answering privacy-class requests fail-closed with `privacy_class_unavailable` (and reporting privacy unavailable on `/v1/models`) rather than failing config validation and causing a startup outage. Only an explicit contradictory configuration (such as `privacy_class.enabled: true` with `relay_blind.enabled: false`, or forcing the provider into privacy mode while `relay_blind_enabled: false`) MUST fail configuration validation. For accounts with `privacy_required` enabled (SPEC-006-R019), an absent privacy header is treated as privacy class, plaintext bodies are refused, and plain SPEC-041 without the privacy-class marker is refused. Once the privacy class is enabled, plain SPEC-041 without the privacy-class marker is retired as a buyer-selectable mode. The provider defaults to automatic mode (SPEC-049-R024): it enters privacy mode on an eligible signed host, and an explicit opt-out (`privacy_class_beta: false`, `--no-privacy-class-beta`, `MACPROVIDER_PRIVACY_CLASS_BETA=false`) keeps it out.

### SPEC-049-R002 - Honest claim and forbidden labels

Every buyer-facing surface that mentions the privacy class MUST use the class `operator_constrained_beta_v1`, the assurance label the request was served under (`device_bound_self_attested_beta` or `code_bound_attested`), and the exact SPEC-049-R020 strings of that label. No surface, header, response field, documentation, or marketing derived from this implementation MAY claim confidential compute, a hardware enclave or TEE, provider-blind inference, buyer-verifiable attestation, or end-to-end encryption that excludes the provider, and no surface MAY claim code-bound attestation for a `device_bound_self_attested_beta` response. Neither assurance label MAY be mapped onto, upgraded to, or reported as any SPEC-008 trust tier, and the App Attest record SPEC-049 reads is not an admission credential.

### SPEC-049-R003 - Closed posture statement

The provider MUST produce, and the coordinator MUST accept only, a `privacy-posture-v1` statement with exactly the §4.3 field set, types, constraints, and framing order, signed over framing bytes that begin with the domain `macprovider/spec049/posture/v1`. The coordinator MUST reject unknown, duplicate, missing, or null fields, an unsorted or duplicated `privacy_key_record_digests` set, a response over 8192 bytes, and any field whose value violates §4.3. The coordinator MUST recompute the framing from the parsed fields and MUST NOT verify signatures over provider-supplied framing bytes.

### SPEC-049-R004 - Identity binding

From v0.9.0 (Related: #2552), configuration pins MUST NOT override enrolled privacy records (clears C2): for each provider ID the coordinator resolves the Secure Enclave key and the relay-blind identity key solely from the provider's active durable enrollment (SPEC-049-R025) or, before enrollment, only as an enrollment candidate from the live session's `privacy-enrollment-v1` claim (§4.10) backed by a verified `code_bound_attested` posture (SPEC-049-R033). Any operator configuration pin (`privacy_class.provider_se_public_keys` or `relay_blind.identity_public_keys`) MUST NOT override or substitute an enrolled privacy record. The coordinator MUST verify `se_signature` as ECDSA-P256-SHA256 against the resolved Secure Enclave key and `identity_signature` as Ed25519 against the resolved identity key. A provider for which either key cannot be resolved MUST be ineligible without quarantine. If the authenticated session also carries a SPEC-008 Tier-2 Secure Enclave key, that key MUST equal the resolved Secure Enclave key; a mismatch is a quarantine trigger (SPEC-049-R017). `provider_id` and `assigned_session` in the statement MUST equal the authenticated live session that received the challenge. `se_key_backend` MUST be in `privacy_class.allowed_se_key_backends` (default `["file", "keychain"]`).

### SPEC-049-R005 - Challenge freshness

The coordinator MUST send each eligible-candidate session (one with accepted privacy key records) a `privacy_posture_challenge` with a fresh 32-byte random nonce every `posture_challenge_interval_seconds` (bounds 15..300, default 60). These periodic interval challenges are mandatory for every session with accepted privacy key records. A session whose accepted key set first appears or changes (a new or rotated record) is additionally challenged immediately; a heartbeat re-advertising an unchanged key set MUST NOT trigger an extra challenge. It MUST accept a response only if: the nonce is an exact echo of the outstanding challenge for that session; it arrives within `posture_response_timeout_seconds` (default 10); `issued_at_unix` is within ±30 seconds of coordinator time; and `sequence` is strictly greater than the last accepted sequence for that session. Each nonce is single-use. Eligibility derived from a verified posture MUST expire `posture_max_age_seconds` (default 150, at least interval plus timeout, at most 600) after coordinator verification. Posture state is in memory only: after a coordinator restart or session close every provider MUST be ineligible until a new posture verifies. A missed or late response makes the provider ineligible without quarantine.

### SPEC-049-R006 - Approved code identity and required posture values

A posture MUST be accepted only when `(team_id, signing_identifier, code_cdhash, binary_version)` is approved, evaluated in this order:

1. a `code_cdhash` listed in `privacy_class.denied_code_cdhashes` is denied;
2. otherwise, when any `privacy_class.approved_code_identities` entry names the same `(team_id, signing_identifier, code_cdhash)`, configuration governs: the identity is approved only if such an entry, when it names `binary_version`, matches that value. An entry has no `expires_at` (removed in 0.2.4, #1938). To withdraw an identity that release metadata also approves, keep an entry naming a different `binary_version` or list the cdhash in `denied_code_cdhashes`; removing the entry withdraws only an approval that came from configuration alone, because the release-derived approval of item 3 then applies;
3. otherwise the identity is approved only if it equals a release-derived identity of SPEC-049-R027, including its `binary_version`.

A denied identity is a quarantine trigger (SPEC-049-R017). An identity that is merely not approved (an unknown, withdrawn, or not yet published cdhash) MUST make the provider ineligible without quarantine and MUST NOT enroll it, so a signed release that providers install before the coordinator holds its metadata is refused by routing, not quarantined. The statement MUST report `hardened_runtime=true`, `library_validation=true`, `get_task_allow=false`, `cs_debugged=false`, `p_traced=false`, `pt_deny_attach_applied=true`, `core_dumps_disabled=true`, `sip_enabled=true`, `diagnostic_env_clear=true`, `kv_disk_tier_disabled=true`, and `runtime_source=native_mlx`. `kv_disk_tier_disabled=true` attests the SPEC-049-R010 bypass, not that the tier is off; the wire name is kept so the closed statement, its framing, and the coordinator check are unchanged. A provider can never approve its own code identity.

### SPEC-049-R007 - Provider hardening before network

When privacy mode is enabled the provider MUST apply the following sequence after the canonical re-exec decision and before any credential is resolved into the runtime configuration, used, or transmitted, and before any model load, local HTTP server, or coordinator connection, and MUST exit non-zero with a bounded reason code on any failure:

1. set RLIMIT_CORE soft and hard limits to 0;
2. call `ptrace(PT_DENY_ATTACH)`;
3. confirm P_TRACED is clear via `sysctl kern.proc.pid`;
4. read `csops(CS_OPS_STATUS)` and require CS_VALID, CS_HARD, CS_KILL, and CS_RUNTIME, refusing CS_DEBUGGED and CS_GET_TASK_ALLOW;
5. validate its own code signature (`SecCodeCopySelf`, `SecCodeCheckValidity`), read cdhash and team identifier, and refuse the entitlements `com.apple.security.get-task-allow`, `com.apple.security.cs.disable-library-validation`, and `com.apple.security.cs.allow-dyld-environment-variables`;
6. require SIP on via `csr_check`, treating an unavailable symbol as SIP off;
7. refuse when any `MACPROVIDER_CB_TRACE`, `MACPROVIDER_PERF_TRACE`, `MACPROVIDER_KEEPALIVE_DEBUG`, or `MACPROVIDER_ALLOW_TEST_FIXTURES` environment variable is set, and refuse when any `DYLD_*` environment variable is observed. On a binary that passes items 4 and 5, the hardened runtime without the `com.apple.security.cs.allow-dyld-environment-variables` entitlement prunes `DYLD_*` before `main`, so those variables are inert and the in-process check cannot observe them. The in-process `DYLD_*` refusal remains as defense in depth for a runtime that does not prune them, which items 4 and 5 already refuse. Acceptance evidence for `DYLD_*` is inertness (no injected library is loaded and dyld emits no diagnostic output), not a refusal exit;
8. refuse a loopback runtime, a build whose privacy-class path can reach the KV disk tier or the continuous-batching replay-claim store (SPEC-049-R010, v0.7.0), relay-blind disabled, or a missing state directory. An enabled KV disk tier serving ordinary traffic is not a refusal (v0.6.0). The provider MUST derive `kv_disk_tier_disabled` from a check of the bypass it actually runs, never from a constant.

Unsigned, ad-hoc-signed, dev, and debug builds therefore cannot start in privacy mode. Reading the provider's own configuration file before this sequence is not a credential resolution. A same-user process that could observe that window is the operator (§2.2), whose own same-user-readable configuration already holds the credential, and same-user Secure Enclave and process access is already in scope of §2.4 and §2.5. Immediately before decrypting every privacy-class request the provider MUST re-check P_TRACED and CS_DEBUGGED; on failure it MUST NOT decrypt, MUST send SPEC-041-R005 bound rejection evidence with `error_code: privacy_class_posture_stale`, and MUST permanently stop posture responses and privacy key advertisement for the process lifetime. A test-fixture posture source MAY be injected only in a debug or test build of the fixture command, gated by `MACPROVIDER_ALLOW_TEST_FIXTURES=1`, which by step 7 can never run in production privacy mode.

### SPEC-049-R008 - Ephemeral privacy keys and key attestation

The privacy-class X25519 private key MUST exist only in process memory and MUST NOT be written to disk, keychain, logs, or state files. Each privacy key record lifetime (`expires_at_unix - not_before_unix`) MUST be at most 3600 seconds; rotation is by in-memory replacement or process restart. Privacy key records MUST be advertised only in `privacy_key_records` (§4.5), each with a valid `privacy-key-attestation-v1` signed by the SPEC-041 Ed25519 identity, and MUST NOT appear in `relay_blind_key_records`. The coordinator MUST verify the key record per SPEC-041-R002 and the attestation signature against the identity key resolved by SPEC-049-R004, field equality with the record, and that `code_cdhash` is approved for the attested `binary_version` (SPEC-049-R006; a denied cdhash quarantines, an unapproved one rejects the advertisement without quarantine), and MUST store accepted records with key class `privacy`. Records verified only against an enrollment-candidate claim are stored but cannot pass the routing gate until a posture verifies and enrolls the provider (SPEC-049-R025). The privacy execution journal and any privacy state live under `<state>/privacy/` with SPEC-041-R005 modes and content limits.

### SPEC-049-R009 - In-process native runtime only

Only the in-process `native_mlx` runtime MAY serve privacy-class work. The provider MUST NOT pass privacy-class plaintext through a loopback HTTP runtime, a subprocess, an IPC hop, or any network socket. Privacy-class work MUST arrive only over the authenticated coordinator WebSocket; the provider's local HTTP server MUST NOT accept, route, or expose privacy-class requests.

### SPEC-049-R010 - Sink suppression

For every privacy-class request the provider MUST produce no SPEC-015 v0.4 receipt and no receipt containing any value derived from plaintext request or response content, no KV telemetry, no egress or performance trace, no conversation-cache entry or lookup, and no KV disk-tier lookup, read, restore, write, or disk-tier telemetry. The KV disk tier MAY be enabled for ordinary traffic in the same process. A privacy-class request MUST bypass it before any disk-tier gate, store call, or telemetry, whatever conversation key, key shape, or fleet cache grant it carries; its KV and recurrent state stay request-local in memory. Apart from the content-free SPEC-041-R005 execution claim kept under the SPEC-049-R008 state directory, no component MAY persist to disk a per-request record derived from a privacy-class request: no digest or fingerprint of its content or request ID, no request ID, and no per-request token counts, whether in a state file, a capture file, or a provider log line. In particular, the SPEC-038 continuous-batching replay claim for a privacy-class request MUST be kept in process memory for the process lifetime only and MUST NOT read, write, or lock the durable replay-claim store; it still refuses a same-process replay or a same-ID mismatch, and within one process, while the claim is retained, a same-ID request of the other class is a duplicate, never an attach. The provider MAY bound the number of in-memory privacy claims and drop the oldest, because the SPEC-041-R005 execution claim, taken before decryption, refuses every privacy-class replay first. Cross-restart replay of a privacy-class request is refused by the content-free SPEC-041-R005 execution claim and the coordinator's at-most-once dispatch, not by the replay-claim store. Ordinary requests keep the durable claim unchanged. Aggregate provider counters (request and token totals) MAY include privacy-class work: per-request usage is already clear settlement metadata (SPEC-049-R015) and the counters hold no request ID or digest. No component MAY write prompt bytes, completion bytes, decrypted request JSON, frame plaintext, shared secrets, or key bytes to any log, trace, error message, metric label, crash breadcrumb, SQLite store, or state file. Errors carry bounded codes and digests only. When the dispatch carries SPEC-001-R005 `relay_blind_settlement` metadata, the provider MUST produce at most one SPEC-015 §N.13 `relay-blind-settlement-v1` receipt for the attempt and no other receipt artifact; it produces exactly one once the attempt has a pinned model handle and validated usage, and otherwise withholds it as SPEC-001-R005 item 3 requires (missing evidence under SPEC-022 R-14.6). Its response digest covers the §4.8 ciphertext frames, and it is never written to a log, trace, or state file.

### SPEC-049-R011 - Plaintext lifetime

From v0.9.0 (Related: #2552), the provider MUST `mlock` decrypted request and response plaintext buffers, opt out of macOS crash-report capture for the serving process, omit the request ID from stderr on the privacy path, zero decrypted request bytes and its copy of the shared-secret bytes immediately after the request is parsed, and zero each response plaintext buffer immediately after it is sealed before unlocking. Release verification MUST assert that Hardened Runtime (`CS_RUNTIME`) is set on the shipped provider binary. Deviation is acceptable only where the language type is immutable and cannot be zeroed (Swift `String` values holding prompt or completion text, and CryptoKit-owned key storage, which zeroes on deallocation); that deviation MUST be disclosed in the SPEC-049-R020 residual risks. Across gateway, coordinator, wallet auth, and provider storage/receipts, unsalted SHA-256 content hashes (`prompt_hash`, `output_hash`, `body_sha256`, `raw_body_hash`, provider receipt hashes) MUST be replaced with per-account keyed HMACs or dropped so no stored hash can confirm a guessed prompt.

### SPEC-049-R012 - End-to-end marker binding

The header marker (§4.2), the reservation version (§4.6), the reservation row's privacy flag, the opaque dispatch context key, and the `inference_request` field (§4.7) MUST agree for every request. The coordinator MUST compare the header with the stored reservation privacy flag at consume and at chat, in both directions. The gateway and coordinator MUST reject the header on a non-envelope (plaintext) body before quota or dispatch. A privacy-mode provider MUST reject relay-blind dispatch that lacks the marker, and a provider not in privacy mode MUST reject relay-blind dispatch that carries the marker; both rejections occur before decryption with SPEC-041-R005 bound rejection evidence carrying `error_code: privacy_class_downgrade_rejected`. For a pool-scoped reservation the forwarded pool selection is part of this binding (SPEC-049-R032 item 5). Every such mismatch MUST surface as `privacy_class_downgrade_rejected`.

### SPEC-049-R013 - Routing gate at every phase

Privacy-class model scopes follow SPEC-041-R004: both exact names of one uniquely matched pinned signed-catalog row may be advertised. The buyer-selected signed name remains unchanged through every cryptographic and routing binding. No general billing-equivalence expansion is allowed.

At reservation, at consume, and immediately before dispatch, the coordinator MUST re-evaluate all of: the privacy class is enabled in configuration; the durable kill switch is not set (SPEC-049-R018); the provider is not quarantined; a verified posture for the same live session is no older than `posture_max_age_seconds`; the reserved privacy key digest is listed in that posture; the posture cdhash is still approved and unexpired; the key record is fresh and unrevoked with known revocation freshness; the live WebSocket session is the one bound by the reservation; and, for a `code_bound_attested` reservation, that verified posture is `code_bound_attested` (SPEC-049-R034). A privacy-class reservation MUST select only privacy-class key records, and a non-privacy relay-blind reservation MUST NOT select them. The SPEC-041-R004 capability gate also applies: a privacy-class reservation that declares `json_schema_non_strict` selects only supporting candidates, and when an otherwise eligible candidate serves the model but none supports it, the coordinator returns the SPEC-019 HTTP 400 `json_schema_non_strict_unsupported` instead of a §4.9 code, at reservation or, for a mismatched envelope, at consume. Otherwise, failure before consume returns `privacy_class_unavailable` or `privacy_class_disabled`; failure between consume and dispatch burns the reservation, refunds held quota, and returns `privacy_class_posture_stale` or `privacy_class_disabled`. There MUST be no failover, retry, alternate provider, downgrade to plain SPEC-041 relay-blind, or downgrade to plaintext. Candidate ordering at reservation and the slot wait before dispatch follow SPEC-049-R029. Every refusal records its cause under SPEC-049-R030.

### SPEC-049-R014 - Response AEAD

The provider MUST seal every privacy-class response exactly as §4.8 specifies: response key and nonce prefix from the SPEC-041 transcript with the SPEC-049 labels, nonce as prefix plus u64 big-endian sequence, the exact frame AAD, the closed frame and final-frame schemas, contiguous sequence from 0, and exactly one final frame as the last frame. From v0.9.0 (Related: #2552), to prevent token-length leakage to relays (H1), the provider MUST pad each sealed response frame payload to a fixed **256-byte bucket** (exact multiple of 256 bytes, minimum 256 bytes, using canonical length-prefixed padding stripped by the buyer after AEAD decryption) and coalesce/flush buffered response chunks on a fixed **100 ms time tick** (`response_flush_tick_ms = 100`). **TTFT delay cap:** the added delay to the first buyer-visible response frame MUST NOT exceed **100 ms** (the first buffered token flushes on the next 100 ms tick, never held across multiple ticks), and the final frame flushes immediately upon completion, cancellation, or error (still padded to a 256-byte bucket). On cancellation or runtime error after decryption the provider MUST still emit an authenticated final frame with status `cancelled` or `error` when its WebSocket is writable. The response key MUST differ from the request key; reusing a nonce under one response key is forbidden.

### SPEC-049-R015 - Opaque relay of responses

The coordinator and gateway MUST forward privacy frames byte-for-byte, MUST NOT decode, parse, or log ciphertext, and MUST NOT treat a missing `choices` field in a privacy frame as an error. They MAY bound and annotate only the clear usage chunk or non-stream `usage` object. Settlement uses the clear usage bounded by the SPEC-041-R006 caps. On `unknown_postdispatch` the coordinator MUST settle known input only and MUST record a delivered-output estimate of 0, because it cannot count output from ciphertext. Under SPEC-022 `enforce` that row is recorded but becomes payable only with a `relay_blind_settled` verdict (SPEC-022 R-14.6). After a 200 response for a privacy-class request without exactly one coordinator privacy-class echo and exactly one positive `X-MacProvider-Privacy-Posture-Verified-At` value (§4.2), the gateway MUST return `privacy_class_unconfirmed` without writing the body.

### SPEC-049-R016 - Buyer verification

From v0.9.0 (Related: #2552), every decrypting buyer client (`relay-blind-client`, `macprovider-cli consume`, Malibu.app, and `malibu-privacy-proxy`) MUST, before encryption, verify: (1) the reservation version is `privacy-class-reservation-v1` with `privacy_assurance == code_bound_attested`; (2) the provider's Apple App Attest attestation, assertion chain, posture statement, and key-record digests sent with the reservation/directory (anchoring buyer trust in Apple App Attest rather than the coordinator); (3) that the attested `code_cdhash` is present in the **offline-signed list of approved reproducible CLI `cdhash` values** pinned by the buyer, or is the build approved by the signed release metadata of its `binary_version` (SPEC-049-R027), verified with the pinned release signing key (H2); (4) the online-signed identity directory and its inclusion/consistency proof in the **public append-only transparency log** (SPEC-049-R028), preventing undetected coordinator key substitution while preserving automatic enrollment and fast quarantine (C2); and (5) the key record and key attestation signature against the directory entry (or `--identity-pin`), and field equality with the record. After the response it MUST strip canonical 256-byte bucket padding, decrypt every frame, enforce contiguous sequence from 0, exactly one final frame, no frame after the final frame, a final status of `complete` for success, clear usage equal to the final frame's usage after cap bounding, and the SPEC-049-R020 response headers and disclosure strings for `code_bound_attested`. Any failure after send MUST exit non-zero (or return a non-retryable proxy error) with a message ending `do not resubmit` and MUST NOT emit undecrypted or partially verified content as a success.

### SPEC-049-R017 - Quarantine and key revocation

On a posture signature failure, a denied code identity, any SPEC-049-R006 required value violated, a sequence regression, a `code_cdhash` change within one session, a key attestation cdhash differing from the session's verified posture cdhash, a SPEC-008 Secure Enclave key mismatch, an enrollment key change (SPEC-049-R026), or an invalid identity key rotation (SPEC-049-R031), the coordinator MUST durably quarantine the provider for `privacy_class.quarantine_seconds` (default 86400) and durably revoke all of its privacy key records. If the durable quarantine write fails, the coordinator MUST hold the quarantine in memory, treat the provider as quarantined, and retry the write on every later check until it succeeds, unless an operator `unquarantine` or `reenroll` of that provider is recorded after the failure, which drops the held quarantine. A quarantined provider MUST be ineligible across coordinator restarts until expiry or explicit operator unquarantine, and its identity directory entry MUST be published as revoked while the quarantine lasts. A posture timeout, a missed challenge, an unapproved but not denied code identity, or an unresolvable key MUST make the provider ineligible without quarantine.

### SPEC-049-R018 - Durable kill switch

A durable `privacy_class_control` row with `disabled = 1` MUST block privacy-class reservation, consume, and dispatch from the next request onward and MUST move every held predispatch privacy-class reservation to `rejected` with quota refund. A store read error MUST be treated as disabled. The control is operated with `coordinator-cli privacy-class status|disable --reason|enable|quarantine --provider --reason --seconds|unquarantine --provider|reenroll --provider --reason` against the configured relay-blind SQLite store; `status` also lists active and revoked enrollments with the provider ID, public key fingerprints, and enrolling code identity, never key bytes. Disabling never affects plain SPEC-041 relay-blind or plaintext traffic.

### SPEC-049-R019 - Shared error inventory

The coordinator and gateway MUST implement the identical §4.9 code set with the identical HTTP status, retryable flag, and retry action, and each MUST have a completeness test against one shared inventory fixture. Neither component MAY emit a privacy code outside the inventory or remap one to a generic error. The SPEC-041-R004 capability refusal `json_schema_non_strict_unsupported` is a SPEC-019 request-validation code, not a privacy code, and both components pass it through unchanged.

### SPEC-049-R020 - Exact disclosure strings

Successful privacy-class responses MUST carry these response headers:

```text
X-MacProvider-Privacy-Class: operator_constrained_beta_v1
X-MacProvider-Privacy-Assurance: <label>
X-MacProvider-Response-Encryption: buyer_provider_aead_v1
```

`<label>` is the reservation's label (SPEC-049-R034). `usage.macprovider.privacy` (non-stream `usage` object and stream clear usage chunk) MUST be the closed object `{class, assurance, scope, protects, does_not_protect, residual_risks, posture_verified_at_unix}` with `class` and `assurance` as above, `posture_verified_at_unix` from the coordinator's `X-MacProvider-Privacy-Posture-Verified-At` header on that chat response (§4.2), and the exact values of that label in this order.

#### Strings for `device_bound_self_attested_beta`

`scope`:

```text
request_and_response_content_hidden_from_relays; provider_runtime_reads_plaintext; ordinary_operator_access_paths_constrained_on_approved_signed_runtime; posture_self_attested_device_bound_not_code_bound
```

`protects`:

1. `request_content_from_gateway_and_coordinator`
2. `response_content_from_gateway_and_coordinator`
3. `debugger_attach_to_approved_signed_runtime`
4. `core_dumps_of_approved_signed_runtime`
5. `prompt_and_completion_in_provider_logs_traces_receipts_and_telemetry`
6. `prompt_and_completion_in_provider_disk_and_conversation_caches`
7. `plaintext_proxy_or_subprocess_runtime_hop`
8. `dev_debug_unsigned_or_unapproved_builds_refused_by_routing`
9. `sip_disabled_hosts_refused_by_routing`

`does_not_protect`:

1. `provider_runtime_reads_plaintext_to_infer`
2. `operator_running_a_modified_runtime_binary`
3. `request_metadata_visible_to_relays`
4. `confidential_compute_or_hardware_enclave_execution`
5. `end_to_end_encryption_excluding_the_provider`
6. `pool_scoped_requests`

`residual_risks`:

1. `modified_binary_can_forge_posture_se_key_device_bound_not_code_bound`
2. `root_sip_bypass_kernel_or_firmware_compromise`
3. `physical_or_hardware_attack`
4. `gpu_and_unified_memory_residue`
5. `encrypted_swap_and_hibernation_images`
6. `compromise_of_the_live_runtime_process`
7. `malicious_signed_release_or_supply_chain`
8. `crash_report_register_and_stack_residue`
9. `secure_boot_level_not_evaluated`
10. `immutable_prompt_strings_not_zeroized`
11. `relays_observe_sizes_timing_and_token_counts`
12. `provider_identity_enrolled_on_first_attested_session`
13. `coordinator_operator_signs_provider_identity_directory`

#### Strings for `code_bound_attested` (v0.5.0)

`scope`:

```text
request_and_response_content_hidden_from_relays; provider_runtime_reads_plaintext; ordinary_operator_access_paths_constrained_on_approved_signed_runtime; posture_asserted_by_apple_attested_malibu_app_after_kernel_code_identity_check; label_verified_by_coordinator_not_by_buyer
```

`protects`:

1. `request_content_from_gateway_and_coordinator`
2. `response_content_from_gateway_and_coordinator`
3. `debugger_attach_to_approved_signed_runtime`
4. `core_dumps_of_approved_signed_runtime`
5. `prompt_and_completion_in_provider_logs_traces_receipts_and_telemetry`
6. `prompt_and_completion_in_provider_disk_and_conversation_caches`
7. `plaintext_proxy_or_subprocess_runtime_hop`
8. `dev_debug_unsigned_or_unapproved_builds_refused_by_routing`
9. `sip_disabled_hosts_refused_by_routing`
10. `modified_or_resigned_runtime_binary_refused_by_attested_app_check`
11. `modified_or_resigned_malibu_app_cannot_assert_posture`
12. `posture_replay_refused_by_attested_counter`

`does_not_protect`:

1. `provider_runtime_reads_plaintext_to_infer`
2. `request_metadata_visible_to_relays`
3. `confidential_compute_or_hardware_enclave_execution`
4. `end_to_end_encryption_excluding_the_provider`
5. `kernel_or_firmware_compromise_with_sip_on`
6. `compromised_team_signing_key`
7. `pool_scoped_requests`

`residual_risks`:

1. `kernel_or_firmware_compromise_with_sip_on`
2. `physical_or_hardware_attack`
3. `gpu_and_unified_memory_residue`
4. `encrypted_swap_and_hibernation_images`
5. `compromise_of_the_live_runtime_process`
6. `malicious_signed_release_or_supply_chain`
7. `compromised_team_signing_key`
8. `apple_is_root_of_trust_for_app_attest`
9. `sip_and_full_security_attested_when_app_attest_key_was_attested`
10. `label_verified_by_coordinator_not_by_buyer`
11. `crash_report_register_and_stack_residue`
12. `secure_boot_level_not_evaluated`
13. `immutable_prompt_strings_not_zeroized`
14. `relays_observe_sizes_timing_and_token_counts`
15. `provider_identity_enrolled_on_first_attested_session`
16. `coordinator_operator_signs_provider_identity_directory`

#### Pool-scoped responses

A pool-scoped privacy-class response (SPEC-049-R032) carries the same closed object of its label with two differences: `does_not_protect` omits `pool_scoped_requests` (the last item of each label's list), and the object has one more member, `pool`, after `posture_verified_at_unix`. A global response carries the object exactly as above, and its `pool_scoped_requests` item states that this global disclosure does not describe pool-scoped requests, which carry their own. `pool` is the closed object `{pool_id, scope, pool_operator_sees, pool_operator_does_not_see}`, with `pool_id` the selected pool and these exact values in this order.

`pool.scope`:

```text
served_only_by_current_trusted_pool_members_enrolled_in_this_class; pool_membership_is_administrative_trust_not_content_privacy; a_pool_operator_running_a_member_mac_is_its_provider_operator
```

`pool.pool_operator_sees`:

1. `pool_policy_membership_and_buyer_grants`
2. `aggregate_payable_request_counts_and_provider_credits`

`pool.pool_operator_does_not_see`:

1. `request_and_response_content_through_pool_surfaces`
2. `per_request_metadata_and_buyer_attribution_through_pool_surfaces`

`/v1/models` MAY expose `tier1_disclosure.operator_constrained_privacy` (omitted when the class is disabled) with `version: privacy-class-disclosure-v1`, the class, the `device_bound_self_attested_beta` assurance, scope, and lists, plus per-model buyer-safe `capable_provider_count` and `incapable_provider_count` derived only from currently eligible sessions of either label. v0.5.0 adds no code-bound listing. The reference client MUST print the class, the served assurance, its scope, and its residual risks on stderr for every privacy-class run, and for a pool-scoped run also the `pool_id`, `pool.scope`, and both `pool` lists. These strings change only by a SPEC-049 version bump.

### SPEC-049-R021 - Automated redaction proof

An automated integration test MUST run privacy-class stream and non-stream requests with a canary prompt and a canary completion and MUST prove that neither canary, nor the base64url of the buyer ephemeral key or any derived key, appears in provider, coordinator, or gateway stdout/stderr, any SQLite store, the provider state directory, or the scenario temporary directories. It MUST also prove that the `relay-blind-settlement-v1` receipt and every row derived from it contain no canary, no plaintext-derived hash (no SHA-256 of the canary prompt, the canary completion, or the decrypted request or response), and no key material. The same suite MUST cover plaintext downgrade, header strip and inject, envelope replay, wrong key record, stale posture, revoked and quarantined providers, unapproved cdhash, debugger-attached posture, tampered and truncated responses, and the kill switch. It MUST also run a provider with no operator pins that the coordinator enrolls automatically, with the buyer pin taken from the signed identity directory, and MUST cover an enrollment key change (quarantine and a revoked directory entry), a directory signed by another key, and an expired directory.

### SPEC-049-R022 - Composition limits

A privacy-class request with an authorized Trusted Pool selection forwarded by the gateway is served under SPEC-049-R032. Any other pool intent on a privacy-class request (a pool header that the gateway did not authorize and forward, a pool selection by a wallet session or a demo account, or a pool selection on the identity directory route) MUST be rejected before reservation, quota, or dispatch: by the gateway with the generic `pool_unavailable` or, on the directory route, `privacy_class_downgrade_rejected`, and by the coordinator with `privacy_class_downgrade_rejected`. A plain SPEC-041 relay-blind request without the privacy-class marker stays global-pool only (SPEC-042-R009). Accounting, positive-receipt and reward exclusion, and SPEC-022 mode limits follow SPEC-041-R006: under `enforce`, privacy-class work settles only through the SPEC-022 R-14 lane, and under `off` and `observe` the SPEC-041-R006 rules apply. SPEC-005 arithmetic and the SPEC-015 v0.4 receipt tuple are unchanged. SPEC-022 finality changes only by the R-14 `relay_blind_settled` outcome, which is never `verified`.

### SPEC-049-R023 - Promotion gate

This SPEC MUST remain `draft` with production status `not-deployed`, and every SPEC-049 requirement MUST remain non-conformant, until all of: the automated suites of SPEC-049-R021 and the unit/vector tests for every requirement pass; a signed `JOURNEY-PRIVACY-CLASS-BETA` result from a signed and notarized release on real hardware is committed; a staged canary rollout with an explicit activation exception under specs/PROCESS.md is recorded; and code, security, and architecture audits of the full diff report 0 Critical, 0 High, and 0 Medium findings.

### SPEC-049-R024 - Provider automatic mode and eligibility

The provider MUST resolve privacy mode from non-secret inputs (flag > `MACPROVIDER_PRIVACY_CLASS_BETA` > `privacy_class_beta`), before any credential is resolved (SPEC-049-R007 ordering), into exactly one of:

- **forced**: an explicit true. Relay-blind support is turned on unless it is explicitly disabled, which is a configuration error. The SPEC-049-R007 refusal (non-zero exit with bounded reason codes) is unchanged.
- **off**: an explicit false, any explicit `relay_blind_enabled` value (flag, environment, or configuration) while the class is unset, or an autotune candidate or `--no-join` run. An explicit `false` opts out; an explicit `true` keeps the operator's plain SPEC-041 relay-blind serving and its `relay_blind_key_records`, which a coordinator without the privacy class still understands.
- **automatic**: the class and `relay_blind_enabled` are both unset. The provider MUST first run a read-only eligibility check that does not call `ptrace` or `setrlimit`: arm64; `csops(CS_OPS_STATUS)` readable with CS_VALID, CS_HARD, CS_KILL, and CS_RUNTIME set and CS_DEBUGGED and CS_GET_TASK_ALLOW clear; a valid code signature with a 40-hex cdhash, a team identifier, and a signing identifier; none of the SPEC-049-R007 refused entitlements; SIP on; P_TRACED clear; none of the SPEC-049-R007 refused environment variables; the native in-process runtime; the privacy-class path bypasses the KV disk tier and the continuous-batching replay-claim store (SPEC-049-R010; the tier may be on); the Secure Enclave identity loads or is created; and the relay-blind state directory (the configured one, else `~/.config/macprovider/relay-blind`) opens or is created with the SPEC-041 custody modes. When every check passes, the provider turns on relay-blind support and privacy mode with that state directory and runs the full SPEC-049-R007 hardening. The configuration snapshot that was checked MUST be the one that serves: if the credential-resolving read differs in any input the check or hardening used, automatic mode serves ordinarily (`auto_hardening_failed reasons=configuration_changed`) and forced mode refuses to start. A fallback to ordinary serving after the automatic check MUST refuse to start instead if the serving snapshot forces the class on. When any check fails, the provider MUST stay in ordinary serving, MUST NOT advertise privacy key records or an enrollment claim, and MUST log one line `privacy_class auto_ineligible reasons=<bounded codes>`. When the SPEC-049-R007 hardening then fails, the provider MUST NOT enter privacy mode, MUST log `privacy_class auto_hardening_failed reasons=<bounded codes>`, and MUST continue ordinary serving instead of exiting; process-wide hardening already applied (core dumps off, `PT_DENY_ATTACH`) stays applied.

In privacy mode the provider creates its relay-blind Ed25519 identity and its Secure Enclave P-256 key on first use, keeps both across restarts and upgrades, and advertises the §4.10 claim beside its privacy key records. Unsigned, ad-hoc-signed, dev, and debug builds, SIP-off hosts, and loopback runtimes therefore serve ordinary traffic and never enter the class automatically.

### SPEC-049-R025 - Automatic enrollment

When a posture response arrives for a live authenticated session whose provider has no active enrollment and whose two keys are not both configuration-pinned, the coordinator MUST enroll that provider only if one verification of that response passes every check: both signatures verify under the resolved keys (SPEC-049-R004, with the session's §4.10 claim supplying each key that is not configuration-pinned); `provider_id` and `assigned_session` match the live session; SPEC-049-R005 nonce, skew, sequence, and timeout; every SPEC-049-R006 required value; an approved and not denied code identity; the SPEC-008 Secure Enclave key equals the resolved key when the session carries one; the key backend is allowed; the kill switch is not set; and the provider is not quarantined. Enrollment inserts one durable row in the relay-blind store table `privacy_class_enrollment` bound to the authenticated provider ID, holding the identity public key, the Secure Enclave public key, their SPEC-041-style fingerprints, the enrolling posture's `team_id`, `signing_identifier`, `code_cdhash`, and `binary_version`, and the enrollment time. The enrolling session MUST still be the live, unreplaced session that received the challenge, checked under the same lock that session replacement holds, and every key digest its posture lists MUST still be fresh and unrevoked for that session, checked inside the same store transaction as the insert, so a replaced session or one whose keys a concurrent `reenroll` revoked cannot enroll. The row MUST be committed before that posture counts as verified; a store failure leaves the provider ineligible. That row is the pin for every later key record, key attestation, and posture of the provider.

There MUST be at most one active enrollment per provider ID. An identity public key that appears in any other provider's enrollment, active or revoked, or a Secure Enclave public key that is active in another provider's enrollment, MUST NOT be enrolled; that provider stays ineligible without quarantine. A key advertisement, a claim, or a posture that fails any check never creates or changes an enrollment. A provider whose two keys are both configuration-pinned is never enrolled. Enrollments survive coordinator restarts; posture eligibility stays in memory per SPEC-049-R005, and the kill switch and quarantine semantics of SPEC-049-R017 and SPEC-049-R018 are unchanged.

### SPEC-049-R026 - Key change quarantine and re-enrollment

After enrollment, a §4.10 claim or a posture whose identity key or Secure Enclave key, where not configuration-pinned, differs from the active enrollment MUST NOT replace the enrollment, except through an accepted SPEC-049-R031 rotation. The coordinator MUST quarantine the provider under SPEC-049-R017 with reason `privacy_enrollment_key_changed`, which revokes its privacy key records, and MUST keep the enrollment active so its directory entry is published as revoked while the quarantine lasts. Quarantine expiry does not change the enrollment, so the same different key quarantines again. The re-enrollment path is the operator command `coordinator-cli privacy-class reenroll --provider <id> --reason <text>`, which in one transaction marks the active enrollment revoked with that reason and time, revokes the provider's privacy key records, rejects its held predispatch privacy reservations, and clears its quarantine; the next posture that passes SPEC-049-R025 enrolls the provider's current keys. Revoked enrollments are published as `revoked: true` for 30 days. Operator configuration pins override enrollment (SPEC-049-R004). The identity key that an accepted SPEC-049-R031 rotation retired is refused without quarantine (SPEC-049-R031 item 7); every other different key quarantines.

### SPEC-049-R027 - Approved code identities from signed release metadata

When `privacy_class.release_code_identities.metadata_dir` and `privacy_class.release_code_identities.public_key_path` are configured, the coordinator MUST load release-derived identities at startup and again at every posture challenge interval. It reads each regular, non-symlink file named `<name>.json` that has a regular, non-symlink sibling `<name>.json.sig` (each file at most 1 MiB; when more than 256 pairs are present, only the 256 newest by `v<major>.<minor>.<patch>` tag are read and the rest are reported as rejected, so growth drops the oldest releases and never the whole set), verifies the signature as DER ECDSA-P256-SHA256 over the exact file bytes against the PEM SubjectPublicKeyInfo P-256 release signing key (the key the Pearl updater and `scripts/provider-code-identity.py --emit-approved-identity` verify), and parses the top-level `provider_code_identity` object strictly per SPEC-025 §6.2.1: exactly its seven fields, `signing_identifier` `live.malibu.provider.cli`, a 10-character team identifier, `binary_version` X.Y.Z, and exactly one `arm64` slice with a 40-hex `code_cdhash`. Each verified object contributes one approved identity `(team_id, signing_identifier, code_cdhash, binary_version)` without an expiry. A file that fails any check contributes nothing and is logged by name only. A directory that cannot be read yields an empty release-derived set until the next successful load, so the failure is closed. The Pearl updater, on installing a verified release whose signed `pearl-release.json` carries `provider_code_identity`, MUST write that file and its signature byte for byte into the metadata directory as `<tag>.json` and `<tag>.json.sig`, so every signed CLI release is approved without a configuration edit. Withdrawal is by `denied_code_cdhashes` or by an expired `approved_code_identities` entry (SPEC-049-R006).

### SPEC-049-R028 - Transparency-logged identity directory and offline-signed build-hash list

**Key and custody (v0.9.0, Related: #2552).** To remove the coordinator host from the buyer's identity trust root without breaking automatic enrollment or fast quarantine (C2): (1) buyer trust is anchored in each buyer's own verification of the provider's Apple App Attest chain (SPEC-049-R016); (2) the list of approved reproducible CLI build hashes (`cdhash`es) is signed with an **offline** key and pinned by buyers, or each build is approved by its signed release metadata (SPEC-049-R027), whose key the coordinator host does not hold; and (3) the identity directory remains **signed online** by the coordinator's dedicated Ed25519 key (`privacy-identity-directory-v1`, distinct from the release signing key, SPEC-023 static-feed keys, and every catalog, receipt, admission, and relay-blind key) so automatic enrollment and quarantine work without manual signing steps, **and every signed directory version MUST be appended to a public append-only transparency log** whose inclusion/consistency proof buyer clients verify. Configuration pins MUST NOT override enrolled privacy records (SPEC-049-R004). If the directory signing key or transparency-log config is absent on a default-on host, the coordinator MUST start cleanly and answer privacy requests with `privacy_class_unavailable` (fail-soft, SPEC-049-R001). The cost of appending to the log, and of reading a page with its proofs, MUST NOT grow in proportion to the log. Private key bytes MUST never be logged or printed. Rotation is a new directory key logged in the transparency log and a new buyer pin; a compromised key is replaced the same way and old buyer pins MUST be withdrawn.

**Content.** From v0.9.0 (Related: #2552), the coordinator MUST publish one §4.11 entry per provider whose identity key and Secure Enclave key both resolve from an active durable enrollment (`source: enrolled`, SPEC-049-R004 — configuration pins MUST NOT override enrolled privacy records), with `revoked: true` while the provider is quarantined, plus each enrollment revoked in the last 30 days as `revoked: true`, except that only the four most recent enrollments a provider retired by SPEC-049-R031 rotation are listed. A fingerprint published as revoked for one provider is never published as active because of another provider's row. `issued_at_unix` is the signing time and `expires_at_unix` is that time plus `privacy_class.directory.ttl_seconds` (60..3600, default 300). The coordinator MAY reuse one signed envelope for at most 15 seconds. A store error MUST fail the route closed with `privacy_class_unavailable`, never serve a partial directory. Note: enforcement of these v0.9.0 requirements is staged across Epic #2552 PRs 1a (fail-soft defaults, `privacy_required`, plain SPEC-041 retirement, code-bound-only routing), 1b (padding, sidecar, images/`tool_choice`), 2 (provider hardening), 3 (buyer-side App Attest, transparency log, offline-signed `cdhash` list, pin-override removal), and 4 (normal-path hash cleanup).

**Routes.** The coordinator serves `GET /v1/privacy-class/directory` on its gateway-context buyer port. The gateway serves `GET /v1/privacy-class/directory` to buyers authenticated with an API key as for a reservation (a wallet session has no signed-request profile for this route in v0.2 and is refused with `privacy_class_unavailable`; wallet-session buyers pin with `--identity-pin`), forwards the coordinator's 200 body byte for byte (at most 1 MiB) with `Cache-Control: no-store`, maps errors to the §4.9 inventory, and adds no trust: it does not verify, re-sign, filter, or cache the directory. Both routes return `privacy_class_disabled` when the class is disabled in that component.

**Buyer.** `relay-blind-client --privacy-class` without `--identity-pin` MUST take the directory public key from `--directory-public-key` (canonical base64url raw 32-byte Ed25519) or `MACPROVIDER_PRIVACY_DIRECTORY_PUBLIC_KEY`, pinned once by the buyer from an operator channel outside the gateway and coordinator path. Before the reservation it fetches the directory from the gateway, and MUST reject it unless the envelope is closed and at most 1 MiB, `key_id` equals the pinned key's fingerprint, the signature verifies over the exact payload bytes, the payload is closed and valid per §4.11, `issued_at_unix` is at most 60 seconds in the future, and the current time is before `expires_at_unix`. After the reservation it selects the entry whose `fingerprint` equals the key record's `identity_fingerprint`; a missing or revoked entry MUST fail before encryption. The in-memory pin is the SPEC-041-R002 pin with that identity key and fingerprint, the key record's models (which MUST include the requested model), its signed endpoint-family scope (which MUST include the requested family), and the directory's validity window. `--identity-pin` overrides the directory and is required with a wallet session. A buyer that needs no coordinator in its identity trust path uses `--identity-pin`.

### SPEC-049-R029 - Slot-aware selection and fair share for pinned waiters

A privacy-class reservation pins one provider session, and SPEC-049-R013 forbids moving it. This requirement orders candidates so concurrent private requests spread across enrolled providers, and gives a pinned request a bounded share of the seats on its provider while plaintext traffic competes for them. It changes ordering and waiting only, never eligibility. It applies equally to SPEC-041 relay-blind reservations, which share the selector and the slot wait.

**Selection.** The coordinator MUST first apply every SPEC-049-R013 reservation check (for relay-blind, the SPEC-041-R004 checks) and only then rank the surviving candidates of the requested model and key class in two tiers. The first tier holds providers that pass the SPEC-002 state and capacity filter and whose live `slots_free` exceeds the coordinator-local claims on them: slot-queue waiters, held seat reservations, and the requesting buyer account's own relay-blind or privacy-class reservations on that provider that have not reached the dispatch slot wait and have not expired. The second tier holds the rest. Within each tier the order MUST start at a provider drawn uniformly at random, and the reservation binds the first provider in the order. The reservation-time gate then re-runs on that provider, and a failure there still tries no other provider. The index of undispatched reservations is in memory only and keyed by buyer account. It holds at most 64 entries per account and has no shared cap, so one account's tracking never depends on another account. Each entry mirrors an unexpired reservation row the store already holds, and while the index is non-empty a timer sweeps expired entries of every account every 30 seconds, independent of reservation traffic. The index ignores an account's reservations beyond its cap, drops entries at reservation expiry, and drops a reservation when its chat reaches the slot wait. It is an ordering input only. One account's selection is serialized through recording its reservation in the index, so simultaneous reservations of that account see each other; other accounts are not blocked. It is scoped to the account so that one buyer's concurrent requests spread deterministically, while no buyer's selection reflects another buyer's reservations. Otherwise any buyer could make honest providers look busy by holding cheap, undispatched reservations, and steer other buyers' private traffic toward a provider of its choosing. Across buyers, spreading comes from the random start.

**Why a random start.** The candidate list is already scoped to one model and key class, so a random start rotates per model and key class without shared state. A deterministic counter per model and key class was tried during the #1910 audit. Requests of alternating sizes form different candidate cohorts, and a shared counter steered each cohort to the same provider. A counter would also let a buyer holding two reservations count how many reservations other buyers made for that model in between. A uniform draw has neither problem. Tests inject the draw to make it deterministic.

**Fair share.** The SPEC-006 §7.8 slot queue holds two FIFO lanes per provider: a plaintext lane, and a pinned lane for relay-blind and privacy-class chats waiting on their reserved session.

1. **Admission.** The plaintext lane keeps its SPEC-006 §7.8 cap: the configured `slot_queue_max_pending_per_provider` (default 4) or the provider's `slots_total`, whichever is larger. The pinned lane's cap is half of that, at least 1. Waiters in one lane never count against the other lane's cap.
2. **Grants.** When a seat frees for the queue, it goes to the head of the only waiting lane. When both lanes wait, it goes to the head of the lane that did not take the previous grant on that provider. The alternation state is dropped when the provider's queue empties.
3. **Pinned wait.** A pinned waiter MAY wait until its reservation expires, as long as the provider keeps granting seats. It MUST give up with the existing retryable `relay_blind_provider_unsupported` capacity outcome when no seat on its provider is granted to any queued waiter for one slot-queue deadline (at most 10 seconds). Reservation expiry, session loss, posture, kill switch, and key failures keep their existing SPEC-049-R013 codes.
4. **Plaintext.** Plaintext admission, deadlines, direct dispatch, and the capacity shed are unchanged. A queue draining only pinned waiters counts as draining for plaintext admission, as it did when those waiters were plaintext-kind. As before, direct dispatch takes a seat only when free seats exceed all queued demand.

**Why this is bounded and starvation-free.** While both lanes wait, grants strictly alternate, so each lane gets at least every other grant on the provider. A pinned waiter at position k of its lane is granted within 2k grants. A plaintext waiter at the head of its lane is granted within 2 grants. Over any n consecutive grants while both lanes wait, the pinned lane takes at most ceil(n/2), which is half in the long run. The pinned lane holds at most half the plaintext cap, or one waiter when the plaintext cap is 1. A full pinned lane drains within about one plaintext-lane length of grants. Separate caps mean neither class can crowd the other out of admission. The pinned wait still ends at reservation expiry (`reservation_ttl_seconds`, at most 30), so a seat-starved provider cannot hold a private request indefinitely.

**Side channels.** Selection reads only coordinator-local occupancy of the eligible candidates, the requesting account's own undispatched reservations, and a fresh random draw. It never reads another buyer's reservations, request content, or request size beyond the existing key-record size filter. The reservation already tells the buyer which provider was bound. Preferring a free provider reveals at most coarse occupancy of providers for that model, the same kind of information as the aggregate `slots_free` that `/v1/status` already publishes (SPEC-006 §8.1). The time a pinned request waits depends on its provider's load, as it did before. Relays already observe timing (§2.5).

### SPEC-049-R030 - Real privacy reject reason

When the coordinator refuses a privacy-class request at reservation, at consume, or before dispatch, it MUST record the cause it determined as exactly one reason from this closed set, and MUST NOT record a generic availability or capacity cause in place of a more specific one: `class_not_configured`, `kill_switch_disabled`, `store_unavailable`, `relay_blind_unavailable`, `model_not_served`, `model_not_private_capable`, `live_session_unavailable`, `settlement_prerequisite_missing`, `provider_quarantined`, `provider_not_enrolled`, `posture_unverified`, `key_not_in_posture`, `posture_expired`, `code_identity_unapproved`, `key_stale_or_revoked`, `key_attestation_mismatch`, `reservation_rejected`, `reservation_expired`, `session_lost`, `slot_unavailable`, `provider_quota_unavailable`, `buyer_cancelled`, `settlement_snapshot_failed`, `dispatch_unavailable`, `marker_mismatch` (a SPEC-049-R012 downgrade, including a pool selection that differs from the reservation's), `pool_scoped_request` (SPEC-049-R022, and a pool selection refused before candidate selection under SPEC-049-R032 item 2), `pool_no_eligible_member` (SPEC-049-R032 item 3), `pool_state_stale` (SPEC-049-R032 item 5), `provider_rejected` (the provider's bound pre-decryption rejection), `capability_unsupported` (the SPEC-041-R004 capability gate refused the request), `assurance_unavailable` (SPEC-049-R034: the request required `code_bound_attested` and the candidate's or reserved session's verified posture is not code-bound), `other`. The phase is one of `reservation`, `consume`, `dispatch`.

1. **Selection.** When no candidate is eligible at reservation, the reason is that of the candidate that passed the most SPEC-049-R013 checks, in this order from least to most: `model_not_served` (no live bindable session serves the model), `model_not_private_capable` (sessions serve it but none holds a fresh privacy key record that fits the request), `live_session_unavailable`, `settlement_prerequisite_missing`, `provider_quarantined`, `provider_not_enrolled` (neither configuration pins nor an active enrollment resolve its keys), `posture_unverified`, `key_not_in_posture`, `posture_expired`, `code_identity_unapproved`, `kill_switch_disabled`, `key_stale_or_revoked`, `key_attestation_mismatch`, `assurance_unavailable`, `relay_blind_unavailable`, `store_unavailable`. For a pool-scoped request the walk runs over the members that pass the SPEC-049-R032 item 3 pool predicates only, and when no live bindable session serves the model among them the reason is `pool_no_eligible_member` instead of `model_not_served`. A session that serves the model without a fresh privacy key reports the reason its last key advertisement was refused for (`code_identity_unapproved`, `provider_not_enrolled`, or `provider_quarantined`), or `provider_quarantined` when it is quarantined, instead of `model_not_private_capable`; no other advertisement reason is reported there. An advertisement refused because it presents an identity key that an accepted SPEC-049-R031 rotation retired counts as `provider_not_enrolled`. Recording a reason never changes eligibility, ordering, or the provider bound.
2. **Coordinator record.** For each refused request the coordinator MUST write one structured log line with `event: privacy_route_rejected` and exactly the fields `phase`, `code` (the buyer error code), and `reason`, and MUST increment `relayblind_privacy_route_rejections_total{phase,reason}`. On a response to an authenticated gateway request it MUST set exactly one internal header `X-MacProvider-Privacy-Reject-Reason` carrying the reason. A pinned chat refused only for want of a seat keeps the SPEC-049-R029 `relay_blind_provider_unsupported` outcome and is recorded with reason `slot_unavailable`.
3. **Gateway record.** On a refused privacy-class reservation, consume, or chat, the gateway MUST read that header, accept exactly one value from the closed set and record `other` otherwise, write one `privacy_route_rejected` log line with its own phase, the buyer code, and the reason, and increment `gateway_privacy_route_rejections_total{phase,reason}`. It MUST NOT forward the header to the buyer on any response, and it MUST serve those counters on `/metrics` only to a direct loopback scraper (no forwarding headers) or the operator bearer.
4. **Closed labels.** Neither log line nor metric carries a provider ID, session, key digest, kid, account, wallet session, request ID, raw store error, or request or response content. A value outside the closed sets is recorded as `other`.
5. **Buyer-visible error.** The buyer error is unchanged: the §4.9 code, HTTP status, retryable flag, retry action, and message stay as they are, and SPEC-049-R019 still forbids new codes and remapping. The reason is not added to the buyer error. With one provider serving a model, every reason other than `model_not_served` and `model_not_private_capable` describes the state of that one provider (quarantine, enrollment, posture, code identity, seat), so a buyer could learn which providers exist and what state each is in. The only buyer-safe distinction, that no provider for a model is privacy-capable, is already published as `capable_provider_count` on `/v1/models` (SPEC-049-R020).

### SPEC-049-R031 - In-band signed identity key rotation

A provider whose relay-blind identity key is enrolled (SPEC-049-R025) MAY replace that key without an operator step. The enrolled identity key and the enrolled Secure Enclave key sign the new key, the new key signs too, and a full posture travels with them, all over one fresh coordinator nonce (§4.12). Only the identity key rotates. The Secure Enclave key is also the SPEC-008 session key, so it stays fixed: a Secure Enclave key change still quarantines (SPEC-049-R026) and is re-enrolled by the operator. Rotation creates no trust tier and changes no assurance label, claim, or disclosure string (SPEC-049-R002).

1. **Challenge.** On `privacy_key_rotation_request` the coordinator sends `privacy_key_rotation_challenge` with a fresh 32-byte nonce only when the class is enabled, the kill switch is off, the session is the live authenticated one, the provider is not quarantined, it has an active enrollment, and its identity key is not configuration-pinned. It holds at most one outstanding rotation nonce per session and issues at most one per `posture_challenge_interval_seconds` per session. Otherwise it answers `privacy_key_rotation_result` with status `rejected` and does not challenge.
2. **Acceptance.** The coordinator MUST accept a `privacy_key_rotation` only when all of these hold: the message, statement, and posture are closed and valid per §4.12 and §4.3 and the message is at most 16384 bytes; the nonce is an exact echo of the session's outstanding rotation nonce, used once, received within `posture_response_timeout_seconds`, and both `issued_at_unix` values are within ±30 seconds of coordinator time; `provider_id` and `assigned_session` of the statement and the posture equal the live session; the posture nonce equals the statement nonce; `posture_digest` equals the SHA-256 of the posture framing, recomputed from the parsed fields; `previous_identity_public_key` equals the active enrollment's identity key; `se_public_key` equals the resolved Secure Enclave key (SPEC-049-R004) and the session's SPEC-008 key when the session carries one; the new identity key is a valid Ed25519 key that differs from the previous one and has never appeared in any enrollment of any provider; `se_signature`, `previous_identity_signature`, and `identity_signature` verify over the rotation framing recomputed from the parsed fields; and the posture passes every SPEC-049-R006 required value and code approval, its `sequence` is greater than the session's sequence accepted when the nonce was issued and greater than the session's last accepted sequence, its `code_cdhash` equals the session's verified cdhash when there is one, and its key backend is allowed.
3. **Quarantine or reject.** A Secure Enclave or either identity signature that does not verify, a previous identity key or Secure Enclave key that differs from the enrollment, a denied code identity, a violated required value, a sequence at or below the one accepted when the nonce was issued, or a cdhash change MUST quarantine the provider under SPEC-049-R017 (reason `privacy_key_rotation_invalid`, or the matching posture reason). An unapproved but not denied code identity, a nonce, timeout, or clock failure, a configuration-pinned identity, a new key already in use or used before, a posture sequence above the one at nonce issue but overtaken by a posture verified since (`rotation_stale`), a rotation inside the item 11 interval, the kill switch, a quarantine, or a store failure MUST reject without quarantine. A rejection never changes the enrollment.
4. **Atomic commit.** On acceptance the coordinator MUST, in one store transaction: confirm the active enrollment still names the previous identity key; mark it revoked with reason `rotated`; insert the new active enrollment with the same Secure Enclave key, the new identity key, the posture's `team_id`, `signing_identifier`, `code_cdhash`, and `binary_version`, and the previous identity key's fingerprint; revoke every privacy key record of the provider; and move its held predispatch privacy reservations to `rejected` with the internal terminal code `privacy_key_rotated`, which the buyer sees as `privacy_class_posture_stale`. A store failure leaves everything unchanged. After the commit the coordinator clears the provider's in-memory posture eligibility, drops the session's outstanding posture nonce, records the posture sequence, and answers `privacy_key_rotation_result` with status `accepted`. A rejection answers status `rejected` with a §4.12 reason.
5. **Provider.** The provider MUST keep serving with its enrolled identity key until it receives an `accepted` result for its own outstanding nonce. Only then does it durably make the new key its identity key and advertise new privacy key records and a §4.10 claim under it. A provider that receives no result, or a `rejected` one, keeps its enrolled key and MAY ask again later; after `rotation_key_in_use` or `rotation_identity_pinned`, which cannot succeed later, it discards the staged key instead. The new key's first posture verifies under the new enrollment through the immediate challenge of SPEC-049-R005.
6. **Idempotent retry.** A rotation whose previous key equals the identity that the active enrollment rotated from, and whose new key equals the active identity key, MUST be answered `accepted` without a store change when it otherwise passes item 2 (the never-enrolled check of item 2 does not apply to this key, which is the active one). The item 11 interval does not apply to a retry. This covers a provider that lost the result or restarted before it switched keys.
7. **Retired key.** After an accepted rotation, a claim, key advertisement, or posture that presents the identity key the active enrollment rotated from MUST be refused without quarantine and MUST NOT be accepted (reason `privacy_key_rotation_pending`). Any other key that differs from the enrollment still quarantines under SPEC-049-R026.
8. **Replay protection.** The nonce is single-use and bound to the provider ID and assigned session; both statements carry the coordinator nonce and a provider time within ±30 seconds; the posture sequence must increase; the rotation names the exact previous key, so after acceptance a replay cannot change state; and a key that has appeared in any enrollment can never be rotated to.
9. **In-flight private requests.** A request already dispatched completes: its X25519 privacy key and its response encryption do not depend on the identity key. Held predispatch reservations on the retired key's records are rejected with the retryable `privacy_class_posture_stale`, so the buyer makes a new reservation and envelope. A dispatch that reaches the provider after it switched keys is refused before decryption with SPEC-041-R005 bound rejection evidence. The identity directory publishes the retired identity as `revoked: true` for 30 days and the new identity as active, so a buyer pinned to the retired identity fails before encryption.
10. **Compatibility.** The four messages are optional. A coordinator without them ignores the request, and the provider keeps its enrolled key. A provider without them never asks, and enrollment, quarantine, and operator re-enrollment are unchanged.
11. **Rate and storage bounds.** The store transaction of item 4 MUST refuse a rotation, with `rotation_unavailable` and no change, while the active enrollment is younger than 24 hours, so one provider rotates at most once a day. The coordinator MAY refuse the challenge itself with `rotation_unavailable` when the active enrollment is younger than 24 hours and did not come from a rotation, since no retry can target it. Item 6 retries change nothing and are not limited. The directory lists, per provider, the active identity plus at most the four most recent identities it retired by rotation (SPEC-049-R028), so rotation adds at most four entries per provider toward the directory cap. The coordinator stores at most `max_key_records_per_provider` unrevoked key records per provider and key class, and at most twice that counting revoked records that have not expired, so advertising fresh kids cannot grow the key record table without bound.
12. **Provider retry.** The provider asks for a rotation after its session is accepted, after a posture, and after a heartbeat, at most once per 600 seconds, until a promotion succeeds. It keeps the outstanding rotation until then. When it promotes, it switches the in-memory key as soon as the identity file is replaced; removing the staged copy is best effort, and a staged copy equal to the identity key is removed at the next start.

### SPEC-049-R032 - Trusted Pool composition

A privacy-class request MAY carry an authorized Trusted Pool selection (SPEC-042-R002). It is then served only by a provider that is both a current eligible member of that pool and eligible for this class, and every SPEC-049 and SPEC-042 obligation applies to it at once. The composition creates no trust tier, changes no assurance label or claim (SPEC-049-R002), adds no field to the SPEC-041 envelope, its AAD, the dispatch context, `inference_request`, or any receipt, and changes no provider behavior. The pool's own `privacy_mode` stays `none` and the pool claims no content privacy (SPEC-042-R009): the content protection is this class, and the pool adds only its administrative membership boundary.

1. **Selection authority.** The pool is selected only as for plaintext: the buyer sends `X-MacProvider-Pool-Select`, the gateway authorizes it against the API key's pool scope before any pool-state read (SPEC-042-R002, R010), and forwards the resolved pool as the internal `X-MacProvider-Pool` under the gateway service token on the reservation, consume, and chat hops. An unauthorized, unknown, or non-routeable pool receives the generic `pool_unavailable` with the existing timing floor. A wallet session or demo account cannot select a pool, because SPEC-040 binds no pool fields, and receives `pool_unavailable`. A plain SPEC-041 relay-blind request without the privacy-class marker stays global-pool only.
2. **Pool gate before selection.** At reservation, before evaluating any privacy candidate, the coordinator MUST re-authorize the selection for the authenticated account against durable pool state and capture one consistent pool snapshot (SPEC-042-R003): members, generation, active manifest version and core digest, binary floor, model allowlist, and settlement mode. A pool that is not authorized, does not exist, is not routeable, or has no accepted manifest (a seed-only pool, whose settlement label could never be verified) returns `pool_unavailable`; an expired routeable or policy window `pool_policy_stale`; a model outside the allowlist `pool_model_not_allowed`; a pool that requires `enforce` while the coordinator runs `observe` or `off` `pool_settlement_mode_unsatisfied`. These are the SPEC-042-R010 codes with their visibility rules. The R030 reason for all of them is `pool_scoped_request`.
3. **Intersection.** A candidate is eligible only when, for the captured snapshot, it is a current non-revoked member, it advertises `trusted_pool_v1`, it meets the pool binary floor, and it is a native session that is not bound to a SPEC-042-R015 pool model entry, AND it passes every SPEC-049-R013 reservation check. Only that intersection is ranked under SPEC-049-R029. There is no fallback to a non-member, to a member that is not privacy-eligible, to another pool, or to global providers. When no member that passes the pool predicates serves the model, the R030 reason is `pool_no_eligible_member`. When such members serve it but none is privacy-eligible, the reason is the R030 item 1 reason of the closest member, computed over those members only. The buyer error in both cases is `privacy_class_unavailable` (R030 item 5). An authorized buyer therefore cannot tell a membership failure from an enrollment failure, and no buyer learns which members are enrolled.
4. **Binding.** The reservation row MUST bind, immutably, the `pool_id`, `manifest_version`, `manifest_core_digest`, and `pool_generation` of the captured snapshot. The pool-scoped `privacy-class-reservation-v1` response carries `pool_id`, `pool_manifest_version`, and `pool_manifest_core_digest` (§4.6). The reference client sends the pool on the reservation and the chat, and MUST reject a reservation whose `pool_id` differs from the pool it selected, or that lacks the pool fields, before encryption. The SPEC-041 AAD binds `provider_binding`, the random 256-bit handle of that one reservation row, so the envelope is bound to the pool-scoped reservation without a pool field in the AAD bytes. Pool membership is coordinator state that the provider cannot evaluate, so a pool field in the AAD would add no check the coordinator does not already make, and the provider's closed decoders would refuse it.
5. **Consume and dispatch.** At consume, and at the chat before the slot wait, the coordinator MUST require the forwarded pool to equal the reservation's pool in both directions: a pool on a global reservation, and a missing or different pool on a pool-scoped reservation, are a SPEC-049-R012 downgrade (`privacy_class_downgrade_rejected`, reason `marker_mismatch`) that burns the reservation. At consume, at the chat before the slot wait, and immediately before dispatch, it MUST re-authorize the pool for the account against the live pool registry, as the plaintext dispatch fence does, and require the live pool to be routeable, its generation, manifest version, and core digest to equal the reserved values, and the reserved provider to pass every item 3 pool predicate. A failure burns the reservation, refunds held quota, and returns `privacy_class_posture_stale` with retry action `new_reservation_and_envelope` and reason `pool_state_stale`; a new reservation then receives the item 2 or item 3 outcome. The final pre-dispatch fence and the pool delivery-counter increment are one atomic registry decision (`BeginPoolDeliveryAtGeneration`, SPEC-042-R005 and R011), and the counter is released when delivery ends. A SPEC-042 `revoke_immediate` of the serving member cancels the dispatched attempt, which recovers as `unknown_postdispatch` with `do_not_resubmit`.
6. **Settlement.** Settlement is the existing privacy-class settlement: under `enforce` only the SPEC-022 R-14 lane and its `relay_blind_settled` outcome; under `observe` and `off`, SPEC-041-R006. The R-14 route snapshot carries the reserved pool labels (`pool_id`, `manifest_version`, `manifest_core_digest`), which enter its digest exactly as on a plaintext pool route (SPEC-042-R006), and after the verdict is written the coordinator stamps the SPEC-042-R006 pool labels and `pool_label_status` on the verdict row through the same path as a plaintext pool route; a verdict left unlabeled carries no pool attribution and is excluded from pool-scoped accounting. Only a `verified` label counts toward pool-scoped accounting. The coordinator request log records the `pool_id`. SPEC-005 arithmetic, the SPEC-015 receipt profiles, and SPEC-022 finality are unchanged.
7. **Disclosure.** A successful pool-scoped response carries the SPEC-049-R020 pool-scoped `usage.macprovider.privacy` object, whose `pool` member states what the pool operator can and cannot see, and the SPEC-006-R019 pool-scoped disclosure string.
8. **Who sees what.** The composition gives each party exactly this view:

| Party | Can see | Cannot see |
|---|---|---|
| Gateway and coordinator (relays) | buyer authentication, the selected `pool_id`, model, caps, sizes, timing, token counts, status, the serving member, ciphertext | request and response content (SPEC-041-R003, SPEC-049-R014, SPEC-049-R015) |
| Pool operator, through pool surfaces (`pool_policy.json`, `pool_status.json`, creator self-serve, pool audit) | the pool's policy, members, and buyer grants; aggregate payable request counts and provider credits of its own members | request or response content; per-request metadata (request IDs, model, token counts, timing); which buyer sent which request |
| Whoever operates the serving member Mac, including a pool operator that runs it | what any provider operator sees under this class: per-request timing, sizes, and token counts at that Mac, and plaintext only through the §2.5 residual risks, including a modified runtime binary | plaintext through the §1.1 ordinary access paths on an approved signed runtime |
| Serving member runtime | plaintext, to infer (§1.1) | nothing more than for a global request |
| Non-member, other-pool, and global providers | nothing: they are never reserved or dispatched | the request |
| Unauthorized or unknown-pool callers | the generic `pool_unavailable` | pool existence, membership, enrollment, health |
| Authorized buyer | the pool labels bound by its reservation, and the serving member's identity fingerprint as for every privacy-class reservation | a stable provider ID; which members are enrolled |

### SPEC-049-R033 - Code-bound posture verification

The coordinator MUST grant `code_bound_attested` to a posture only through this requirement, and MUST NOT derive the label from any provider field it did not verify. When a `privacy_code_bound_evidence` message arrives on a live session while a posture challenge is outstanding, the coordinator holds the latest one of each statement version for that session until the posture response arrives or the challenge ends. After the posture response passes every check that makes it verified under SPEC-049-R003..SPEC-049-R006 and SPEC-049-R025, and before the posture is committed as verified, the coordinator evaluates the held evidence. The posture is `code_bound_attested` only when all of these hold for its v1 statement; a v2 statement is checked the same way, but until v1 is retired it does not decide the label:

1. the message and statement are closed and valid per §4.13, for either statement version, and the message is at most 8192 bytes;
2. `provider_id`, `assigned_session`, and `nonce` equal the posture's, and `posture_digest` equals SHA-256 of the posture framing recomputed from the parsed posture fields;
3. `se_public_key` and `identity_public_key` equal the Secure Enclave and identity keys that verified the posture signatures (SPEC-049-R004);
4. `runtime_signing_identifier` and the posture's `signing_identifier` are both `live.malibu.provider.cli`; `runtime_team_id` equals the posture's `team_id` and the coordinator's configured App Attest team (`onboarding.apple_team_id`); `runtime_cdhash` equals the posture's `code_cdhash`, which SPEC-049-R006 already approved; `runtime_cs_flags` has every required and no forbidden §4.13 flag; and `checked_at_unix` is within ±30 seconds of coordinator time;
5. the SPEC-033 `provider_app_attest_verifications` record for the authenticated provider ID exists, its key id equals `app_attest_key_id`, and it carries the attested public key (SPEC-033-R004);
6. the assertion verifies under that public key with the SPEC-033 §5.7.2 assertion shape, `rpIdHash` equal to SHA-256 of `<onboarding.apple_team_id>.<onboarding.bundle_id>`, and the signature over SHA-256(`authenticatorData` || SHA-256(statement framing)) recomputed from the parsed statement;
7. the assertion counter is strictly greater than the stored counter for that key id, and the coordinator durably commits the new counter, with a conditional write that changes exactly one row, before the label is set. The counter lives in the relay-blind store, survives restarts, and is never held only in memory;
8. the coordinator holds the App Attest attestation (attestation object, client data hash, and enrollment time) of that provider ID and key id, so the reservation can carry the bundle a buyer verifies (SPEC-049-R016). An attestation of another key does not count.

An absent evidence message leaves the posture `device_bound_self_attested_beta` and records nothing, which is the normal case for a provider without App Attest. When v1 evidence was held for the posture, any failure of it, including an unconfigured App Attest record connection or a store error, leaves the posture verified as `device_bound_self_attested_beta`, exactly as it would be without evidence, and records one bounded reason in a `privacy_code_bound_rejected` log line and the `relayblind_privacy_code_bound_rejections_total{reason}` metric, with no provider identity or key material. A code-bound failure never quarantines, never revokes a key record, never changes an enrollment, and never makes the posture ineligible for the device-bound label: that label claims nothing about code identity, so withholding the code-bound label is the whole consequence, and a local attestor fault (an app update, a quit app, a lost key) never switches privacy off. A session's label is the label of its latest verified posture and lapses with it (SPEC-049-R005).

From v0.10.0 the coordinator holds at most one message of each statement version per session and evaluates v1 before v2, which is the order the provider obtains them in. Until v1 is retired, the v1 statement alone decides the label and is the one in the buyer bundle (SPEC-049-R016), so a buyer client older than v0.10.0 keeps working. Each passing statement counts in `relayblind_privacy_code_bound_verified_total{statement}`, and a refused v2 statement counts in the rejection metric and never changes the label. A posture that is labelled without a passing v2 statement, or whose v1 evidence was not refused but whose v2 statement was, writes a `privacy_code_bound_v2_missing` log line that names the provider and the reason, if any. A buyer client from v0.10.0 accepts both versions.

**Retiring v1.** v1 is a transition version. It is removed from every component once every code-bound provider produces v2, in this order, so privacy traffic never stops: (a) buyer clients and the coordinator accept both versions; (b) providers and Malibu.app send both; (c) the coordinator accepts only v2 and sends v2 bundles; (d) buyer clients and Malibu.app drop v1. From step (c), `code_bound_attested` requires a v2 statement.

A coordinator without v0.5.0 ignores the evidence message as an unknown type, and a provider without v0.5.0 never sends one; both stay device-bound.

### SPEC-049-R034 - Assurance requirement and propagation

From v0.9.0 (Related: #2552), `code_bound_attested` is the sole assurance label routed for privacy-class requests; `device_bound_self_attested_beta` is retired (C1). Every privacy-class reservation requires `code_bound_attested` whether or not `X-MacProvider-Privacy-Assurance-Required: code_bound_attested` is explicitly sent, and any request asking for `device_bound_self_attested_beta` MUST be rejected with `privacy_class_downgrade_rejected`.

1. **Gateway.** The gateway MUST validate `X-MacProvider-Privacy-Assurance-Required` when present and reject any value other than `code_bound_attested`, or the header without the privacy-class marker, with `privacy_class_downgrade_rejected` before quota. It forwards `code_bound_attested` on the upstream reservation.
2. **Reservation.** The coordinator MUST rank and reserve only candidates whose session's latest verified posture is `code_bound_attested` and that pass every other SPEC-049-R013 check; when no candidate is code-bound, it returns `privacy_class_unavailable` with SPEC-049-R030 reason `assurance_unavailable`. The reservation row MUST store `code_bound_attested`, and the reservation response MUST carry `privacy_assurance: code_bound_attested` plus the App Attest attestation, assertion chain, posture statement, and key-record digests for buyer verification (SPEC-049-R016).
3. **Consume and dispatch.** The SPEC-049-R013 gate at consume and immediately before dispatch MUST require the reserved session's latest verified posture to be `code_bound_attested`; a failure follows the existing SPEC-049-R013 outcomes with reason `assurance_unavailable`. A reservation's label is never downgraded.
4. **Chat response.** The coordinator MUST set exactly one `X-MacProvider-Privacy-Assurance: code_bound_attested` header on a successful privacy-class chat response. The gateway MUST strip any buyer-facing copy it received, require `code_bound_attested` from that header, and return `privacy_class_unconfirmed` without writing the body when the header is absent, repeated, or carries any other value. It then sets the buyer-facing `X-MacProvider-Privacy-Assurance: code_bound_attested` and `usage.macprovider.privacy` for `code_bound_attested` (SPEC-049-R020).
5. **Client.** Every decrypting client (`relay-blind-client`, `macprovider-cli consume`, Malibu.app, and `malibu-privacy-proxy`) defaults to `--privacy-class` and `code_bound_attested`, sends the header on the reservation, and verifies the label and attestation bundle under SPEC-049-R016 before encryption and after the response.

### SPEC-049-R035 - App Attest key reuse and the Malibu.app attestor

1. **Key.** The attestor uses only the latest App Attest key that SPEC-033 §5.7.1 recorded for the provider ID; it never generates a second key for privacy outside SPEC-033 enrollment/rotation. Malibu.app MUST persist the key id and enrolled build fingerprint (signed CDHash, or bundle version fallback) per provider ID when the coordinator answers `recorded`, and, when the coordinator answers `already_recorded` with a `key_id` (SPEC-033 §5.7.1), persist that key id instead. A Mac whose enrollment finished before the key id was persisted runs the challenge once more to learn it; nothing is re-attested unless the coordinator holds no attestation for that key (SPEC-033 §5.7.1). Because Malibu.app opts into CDHash-bound App Attest keys (`com.apple.developer.devicecheck.app-attest-opt-in = [CDhash]`), when the app upgrades to a new signed build or `generateAssertion` fails with `DCError.invalidKey`, `CryptoTokenKit Code=-3`, or `AKSError=-536362989` (`kAKSReturnPolicyInvalid`), the attestor marks the old key invalid, answers `key_invalid`, and triggers SPEC-033 key rotation (`app-attest challenge --rotate`) so a fresh key for the new CDHash is enrolled and recorded automatically.
2. **Platform.** Only the Malibu.app main executable with bundle identifier `tech.malibu.app`, signed with Developer ID by its team and carrying the App Attest entitlement (SPEC-025 §6.3), on macOS 27 or later with `DCAppAttestService.isSupported`, MAY assert. It listens on the §4.13 v2 channel and on the §4.13 socket in a directory it owns with mode 0700, with the socket at mode 0600, and starts only when it can read its own team identifier from its validated code signature.
3. **Check before every assertion.** For every request the attestor MUST take the requesting process's audit token from the kernel, never from a message field, re-read on every request: for a v2 statement the token attached to the request message itself, and for a v1 statement the socket's peer token (`LOCAL_PEERTOKEN`). It MUST sign a v2 statement only for a request that arrived on the v2 channel. It MUST then obtain the peer's dynamic `SecCode` from the audit token; require `SecCodeCheckValidity` against `anchor apple generic and identifier "live.malibu.provider.cli" and certificate leaf[subject.OU] = "<own team>"`; read the dynamic code-signing flags by audit token and require every required and no forbidden §4.13 flag; read the dynamic cdhash; and fill fields 10..14 of the statement from these observations only. On any failure it answers `peer_rejected` and asserts nothing. It asserts only for a provider ID whose key id it holds, over the framing it computed itself from the closed request and its own observations, at most once per second for each statement version and at most one at a time.
4. **Runtime.** In privacy mode the provider runtime MUST, for each posture challenge, ask the attestor on the v1 channel and then on the v2 channel, each with a total deadline of 3 seconds, check that each reply's statement has its channel's version and that fields 2..8 equal its request, and send the evidence messages it obtained immediately before the `privacy_posture_response`. Any failure, including no socket, sends the posture alone. The runtime MUST NOT hold, request, or emulate an App Attest key, and MUST NOT send evidence for a posture it did not build. The channel carries no plaintext, so SPEC-049-R009 is unchanged.
5. **No switch.** Code-bound has no enable flag in any component (AGENTS.md rule 11): it is in force wherever its prerequisites hold, and its absence leaves `device_bound_self_attested_beta`, plain SPEC-041 relay-blind, and plaintext behaviour unchanged. The coordinator needs the SPEC-033 App Attest record connection and `onboarding.apple_team_id` and `onboarding.bundle_id`; the provider needs a Malibu.app attestor.

### SPEC-049-R036 - Managed-agent privacy client and original endpoint family

The SPEC-045 consumer MAY act as a second decrypting client for managed coding
agents. It MUST accept only authenticated loopback requests and keep the upstream
buyer credential out of agent configuration and environments. Agents receive a
per-run local credential. Managed Malibu.app Terminal and supported Connected
apps launches use this privacy client by default; missing trusted directory
configuration or unavailable privacy routing MUST fail closed, never select the
ordinary gateway path. Existing ordinary standalone consume operation remains
an explicitly weaker mode, with no privacy-class claim.

The buyer MUST encrypt the original request bytes without endpoint conversion.
`chat_completions`, `responses` and `messages` identify distinct envelope
families. The family MUST match the original local route, signed key-record
scope, reservation, durable reservation row, envelope AAD and provider dispatch.
Old reservations and Chat-only signed records authorize Chat only. For privacy-class Chat/Responses requests that omit an inner output cap, the authenticated envelope supplies the conservative cap (4096 by default); the provider applies that cap after parsing without rewriting the original buyer bytes. Messages retains its required explicit `max_tokens`. An explicit inner cap must agree with the envelope. Non-Chat
families require the privacy class and MUST NOT fall back to ordinary SPEC-041.
The provider reuses its in-process local API adapters after authenticated
opening and converts generated response bodies or stream events before sealing.
No decrypted request is sent through a plaintext HTTP loopback or subprocess.
All R010 provenance, cache, persistence and diagnostics exclusions remain in force.

The client MUST verify the operator-signed identity directory against a locally
trusted public key, key scope/freshness, exact reservation and provider binding,
requested assurance, response encryption headers, authenticated frame sequence,
final marker, usage counts and the R020 disclosures before reporting success.
An assurance requirement of `code_bound_attested` MUST propagate to reservation
and response verification; a lower label is an error. UI displays only a served
assurance verified from an actual response, never a configured or requested label
as if it had been served. Public metadata discovery alone is not a privacy test.

Tool calls/results, long contexts, streaming and concurrent requests retain their
original family semantics and independent reservation/AEAD state. Bounds apply
before decryption allocations and local budget admission precedes dispatch.
After any possible dispatch, failures expose `do_not_resubmit`; no automatic
retry, redirect, failover or plaintext downgrade is permitted. Missing or
unverifiable usage keeps local exposure held. A buffered stream MUST remain
bounded and authenticate its completion before success. The existing R020
non-claims and relay-visible metadata disclosures are unchanged.

## 6. Operator runbook requirement

The normative operator procedure is `docs/runbooks/privacy-class-beta-operations.md`. It covers: enabling the coordinator with automatic enrollment, release-derived approval, and the directory key; generating and holding the directory key and distributing its public key to buyers; the provider opt-out and the eligibility log lines; the optional configuration pins that override enrollment; enabling the gateway and the buyer client; the incident procedure (kill switch, quarantine, enrollment key change, re-enrollment, key revocation, rotation by restart, in-band identity key rotation, directory key rotation, the privacy reject reasons, the code-bound label and its rejection reasons); and the residual-risk tables of §2.5 and §2.8. Tooling and documentation MUST never print private key bytes.

## 7. Implementation, tests, and journeys

The authoritative mapping is `specs/CONFORMANCE.json`. All SPEC-049 requirements map to `JOURNEY-PRIVACY-CLASS-BETA`; implementation and test selectors are added as the implementation lands. Planned surfaces: shared Go privacy crypto and types in both relay-blind modules with a byte-identity parity check; Swift crypto parity against the shared vector `test/fixtures/relay-blind/privacy-response-v1.json`; provider hardening, posture responder, and response sealing; coordinator configuration, store, posture verification, routing gate, and kill-switch CLI; gateway marker, opaque relay, and disclosure; reference-client verification; and the cross-service redaction and adversarial integration suite. v0.2 adds: provider automatic-mode eligibility and the enrollment claim; the coordinator enrollment table, key-change quarantine, `reenroll` and `directory-keygen` CLI, release-derived approval loader, and directory signer and route; the Pearl updater release-identity staging; the gateway directory passthrough; the shared directory verifier in both relay-blind modules under the parity check; and client directory auto-pin. v0.2.7 adds the closed reject reasons in both relay-blind modules under the parity check. v0.3.0 adds the coordinator rotation verifier and atomic enrollment swap, and the provider rotation responder and staged identity key. v0.4.0 adds the Trusted Pool composition (SPEC-049-R032) in the coordinator, gateway, and reference client, and the two pool reject reasons in both relay-blind modules under the parity check; it changes no provider code. v0.5.0 adds the code-bound evidence verifier, the durable App Attest counter, the assurance requirement, and the `assurance_unavailable` reason in the coordinator and both relay-blind modules under the parity check; the gateway header and label disclosure; the reference client flag; the runtime's attestor client; the Malibu.app attestor and key id persistence; and the shared framing vector `test/fixtures/relay-blind/privacy-code-bound-v1.json` checked by Go and Swift.

## 8. Open gaps

| Requirement/domain | Verdict | Owner | Issue | Evidence needed |
|---|---|---|---|---|
| `SPEC-049-R001`..`SPEC-049-R028` | `DECISION_REQUIRED` | `@Augustas11` | `#1749` | Implementation, automated tests, signed hardware journey on a v0.2 release, staged canary, three-lane audits |
| In-band signed key rotation (SPEC-049-R031) | `DECISION_REQUIRED` | `@Augustas11` | `#1911` | Identity key rotation is specified and unit-tested; it needs a provider CLI release and a real-provider rotation through the gateway. Secure Enclave key rotation stays operator re-enrollment, because that key is also the SPEC-008 session key |
| Code-bound posture key (SPEC-049-R033..SPEC-049-R035) | `DECISION_REQUIRED` | `@Augustas11` | `#1911` | Specified in v0.5.0 and implemented with unit tests and a shared framing vector; needs the SPEC-033 recorder deployed, a signed Malibu.app and CLI release, and a real macOS 27 provider serving a `code_bound_attested` request through the gateway |
| Trusted Pool composition (SPEC-049-R032) | `DECISION_REQUIRED` | `@Augustas11` | `#1985` | Specified with the SPEC-042 0.0.43 amendment and implemented with unit and integration tests; needs a deploy and a live pool-scoped privacy-class request through the gateway |

### 8.1 Limited activation exception: staged production canary (2026-10-06)

This is the one-time limited activation exception that `specs/PROCESS.md` allows and that SPEC-049-R023 requires before promotion. It is recorded in `beta/DECISION_CRITERIA.md` Entry 249. It does not mark any SPEC-049 requirement conformant, and this SPEC stays `draft`.

- **Scope.** Production Pearl (`coordinator.malibu.tech`, `api.malibu.tech`), with every limit below:
  - **Coordinator configuration:**
    - `coordinator.require_gateway_context: true`;
    - `settlement.verified_model_settlement_mode: enforce`;
    - `relay_blind.enabled: true`, with a non-empty `relay_blind.sqlite_path` and `relay_blind.enforce_settlement_profile: relay-blind-settlement-v1` (SPEC-022 R-14);
    - `privacy_class.enabled: true`, with `privacy_class.allowed_se_key_backends: [file, keychain]`.
  - **One provider.** Exactly one provider is pinned in `privacy_class.provider_se_public_keys` and `relay_blind.identity_public_keys`, under the same provider id: the operator's pinned canary provider (its id is recorded in the operator's private configuration). Coordinator validation accepts more than one pin, so this one-provider limit is an operator configuration control, checked by the operator against this section before each restart. Any added pin requires a new dated exception.
  - **One approved code identity.** `approved_code_identities` holds exactly one entry for the signed and notarized release `1.8.217`: team `YF7XNRJUG4`, identifier `live.malibu.provider.cli`, cdhash `df44bcf4ef55e543eb49c75187e868b0fce1a8a2`, `binary_version: "1.8.217"`, and `expires_at` no later than this exception's expiry. These are the predicates the coordinator enforces. The release binary sha256 `a6ea51d7ad19359a21fac63995194523264035fbca2ab32dceeede9d9da739bb` is evidence only; the coordinator does not check it.
  - **Provider.** On the pinned provider only, set `relay_blind_enabled: true`, `privacy_class_beta: true`, and an absolute `relay_blind_state_directory` outside any repository (0700, owned by the provider user). The provider serves the signed `1.8.217` binary. No other provider sets `privacy_class_beta`.
  - **Gateway.** The gateway sets `features.relay_blind_requests.enabled` and `features.privacy_class.enabled`. The gateway has no per-buyer allowlist, so any authenticated non-demo buyer may request the class with the reference `relay-blind-client --privacy-class`, and `/v1/models` discloses it. Every such request is served only by the pinned provider, or fails with a typed SPEC-049 error; there is no fallback.
  - **Exclusions.** Pool-scoped and demo requests stay excluded (§2.5). Every other provider is unchanged.
- **Evidence.**
  - The signed `JOURNEY-PRIVACY-CLASS-BETA` result `journeys/evidence/privacy-class-beta-20261006T043016Z.journey-result.signed.json`, signed by protected run 37430812962 over the reviewed evidence from #1864. That evidence covers the physical run on the Mac Studio of the signed and notarized acceptance candidate `1.8.215` (cdhash `3214ffcc6b706507f9a268cfb400da5c74287ff6`, commit `cab10eabb`), and every contract step passed.
  - The automated SPEC-049 suites.
  - The three-lane audits of the implementation PRs, including #1853 (round 3 at 0/0/0).
  - The canary runs `1.8.217`, which carries the same privacy-class and relay-blind settlement code as `1.8.215` plus the fused A3B MoE decode path (#1832). The journey was not re-run on `1.8.217`; the staged canary is its production check.
- **Rollback.**
  1. Engage the durable kill switch: `coordinator-cli privacy-class disable --config <coordinator-config> --config-overlay <coordinator-overlay> --reason ...`. Use the running coordinator's base config and overlay; omit `--config-overlay` only when startup uses no overlay. Older CLIs without this flag require a prepared effective config containing both files' settings. It needs no restart. Privacy-class requests then fail with `privacy_class_disabled`, while relay-blind and plaintext traffic are unaffected.
  2. If needed, quarantine the provider: `coordinator-cli privacy-class quarantine --config <coordinator-config> --config-overlay <coordinator-overlay> --provider <pinned-provider-id> --reason ... --seconds ...`, using the same effective-config procedure.
  3. Remove the `privacy_class` and `relay_blind` coordinator blocks and the gateway feature flags, and restart each service. The restart takes seconds and needs no runtime updater apply.
  4. Turn off `privacy_class_beta` and `relay_blind_enabled` on the provider, and restart it.

  Disable triggers: any posture rejection on the pinned provider, any typed downgrade or failover anomaly, any non-`relay_blind_settled` privacy settlement outcome, or any redaction or settlement finding.
- **Expiry.** `2026-10-20T00:00:00Z`. After that the kill switch is engaged and the configuration removed, unless a new dated exception, or promotion under SPEC-049-R023, replaces this one.
- **Unresolved journey and residuals.** SPEC-049-R023 promotion still needs a signed result whose residuals are closed. These are carried from #1864:
  - five observations backed by indirect or procedure evidence: the hardening-complete time, the frame sequence, the posture challenge rows, P_TRACED/CS_DEBUGGED, and the DYLD environment;
  - the self-referential salted canary-needle commitment;
  - the startup outbound QUIC flow observed before the coordinator session.

  - The signed journey covers the `1.8.215` binary, not the activated `1.8.217`. The shared privacy code is asserted from source lineage, not proven cryptographically, and the fused A3B decode path of `1.8.217` is not journey-tested. The staged canary on the pinned provider is the only production check for `1.8.217`.

  All are tracked on #1749.

The §8.1 expiry is superseded by §8.3, which has no expiry.

### 8.2 v0.2.0 supersedes the §8.1 scope

§8.1 is the record of the v0.1.4 staged canary, and it stays valid only for coordinator, gateway, and provider code at 0.1.x. Its scope limits (exactly one provider pinned by configuration, exactly one approved code identity, and `privacy_class_beta: true` on that one provider only) are configuration controls for v0.1 operator pinning. Under v0.2.0 the same configuration no longer bounds the class: providers enter automatically (SPEC-049-R024) and the coordinator enrolls them (SPEC-049-R025). Therefore:

- §8.1 does not authorize running v0.2.0 code with `privacy_class.enabled: true` in production. A coordinator built from v0.2.0 code is deployed under §8.1 only with the class disabled (the kill switch engaged or the `privacy_class` block removed).
- Production activation of v0.2.0 automatic enrollment requires a limited activation exception under `specs/PROCESS.md`, recorded in `beta/DECISION_CRITERIA.md`, that replaces §8.1 and states its own network-wide scope, evidence, and rollback. §8.3 is that exception; SPEC-049-R023 promotion is not required for operation.
- The §8.1 evidence (the signed `1.8.215` journey result and the `1.8.217` canary) covers the v0.1 requirement set. It does not cover SPEC-049-R024 through SPEC-049-R028, which need a signed journey on a v0.2 release.

### 8.3 Limited activation exception: eligible-network Beta (2026-10-09)

This exception supersedes §8.1 for v0.2 automatic enrollment, as recorded
in decision-log Entries 251 and 252. It authorizes production operation of the
class, not conformance promotion. SPEC-049 remains draft and SPEC-049-R023
remains open; R023 promotion is not required for operation.

- **Exact scope.** Existing providers and new joins may enroll only after all
  existing signature, authenticated-session, device/key, fresh-posture, native
  in-process, hardening and KV-disk bypass gates pass (KV-disk-off before
  v0.6.0). Explicit provider opt-outs
  remain authoritative. Ineligible providers retain ordinary service; an
  explicit private request never downgrades or fails over to plaintext.
- **Approved release.** Signed/notarized CLI `1.8.224`, team `YF7XNRJUG4`,
  identifier `live.malibu.provider.cli`, CDHash
  `94b66febaee9ac7265dc0fe1a6ad87559ff602b8`. Verify its release metadata and
  signature before configuration. No other code identity is authorized by
  this exception. The explicit approval carries no `expires_at`.
  Release-derived approval, if used, is restricted to this verified identity;
  staging another release requires a superseding dated decision.
- **Coordinator/gateway.** Use reviewed runtime containing #1871/#1892;
  gateway-context enforcement, durable relay-blind storage, production enforce
  settlement and `relay-blind-settlement-v1` remain required. Existing provider
  identity and device pins remain overrides, not network allowlists, and are
  preserved. Approval of the release allows all otherwise eligible providers
  to enroll; the signed Studio buyer canary must pass before activation is
  declared successful.
  Automatic enrollment retains first-session identity trust and key-change
  quarantine. Use the dedicated directory signing key and distribute its
  public key independently of the buyer gateway. Preserve credentials and
  existing identities. Configuration changes do not authorize a new runtime
  release or unrelated catalog/CB changes.
- **Buyers.** Authenticated non-demo buyers use the reference privacy client
  with a verified explicit identity pin or operator-key-pinned signed directory.
  Pool/demo exclusions, exact model scope, disclosure strings and settlement
  requirements remain unchanged.
- **Evidence.** Retain §9's signed 16-step baseline and its stated limitations;
  #1871/#1892 reviewed implementations and passing CI; post-#1895 Studio source
  `2329c3ae036477b1c747dcf0cf6c4ab6fc480027` release/debug builds, native exact
  artifact/catalog stream/nonstream checks, and six isolated encrypted-stack
  E2Es (11.606s, no skips). The encrypted cases use a debug fixture, not signed
  native posture. Activation additionally requires the actual signed 224
  identity and real private stream/nonstream buyer confirmation. Reuse unchanged
  qualification; do not represent source/fixture proofs as that confirmation.
- **Unresolved journey and residuals.** Entry 249's residuals remain. A full
  signed v0.2 journey for R024–R028 has not run; these requirements are not
  promoted. Device-bound self-attested posture, first authenticated claimant
  enrollment, online directory-key trust, and all §2 residual risks remain
  disclosed without stronger claims. This exception does not complete #1749
  or the physical promotion gate.
- **Rollback/incident.** The durable privacy kill switch (using the running
  base plus overlay) and provider quarantine/revoke are manual incident tools
  available to the operator. With the kill switch engaged, private requests
  fail closed while ordinary traffic continues. Nothing engages them
  automatically and there is no list of mandatory disable triggers. Expected
  ineligibility itself is not an incident.
- **Duration.** The activation has no expiry and stays on while private
  requests work. It ends only by explicit operator decision. Owner:
  @Augustas11.

## 9. Evidence

- `journeys/evidence/privacy-class-beta-20261006T043016Z.journey-result.signed.json`: the signed `JOURNEY-PRIVACY-CLASS-BETA` result (protected run 37430812962). The release is signed acceptance candidate `1.8.215` on Apple Silicon (Mac Studio). It is evidence-only and cannot satisfy a conformant row while SPEC-049-R023 is open (§8.1).
- `journeys/evidence/privacy-class-beta-20261006T043016Z.redacted.json` and its bundle: the reviewed redacted evidence (#1864).

## 10. Changelog and history

- 0.7.0 - #2015. SPEC-049-R010 forbids persisting a per-request record derived from a privacy-class request (a digest or fingerprint of its content or request ID, the request ID, or per-request token counts, in a state file, capture file, or provider log line), apart from the SPEC-041-R005 execution claim, and names the SPEC-038 continuous-batching replay claim: for a privacy-class request it stays in process memory for the process lifetime and never reads, writes, or locks the durable claim store, while it still refuses a same-process replay; the in-memory claims may be bounded. Aggregate provider counters may include privacy-class work. Privacy-class requests keep continuous batching. Cross-restart replay stays refused by the content-free SPEC-041-R005 execution claim and coordinator at-most-once dispatch. SPEC-049-R007 item 8, the SPEC-049-R024 eligibility check, and posture field 22 cover the replay-claim store as well as the KV disk tier; the field keeps its wire name, framing, and the reason code `kv_disk_tier_privacy_bypass_failed`. Ordinary requests, the coordinator check, the disclosure strings, the assurance labels, and the error codes are unchanged.
- 0.6.0 - #2015. The KV disk tier and the privacy class run together. The exclusion becomes per request: SPEC-049-R010 forbids any disk-tier lookup, read, restore, write, or telemetry for a privacy-class request, whatever key, key shape, or fleet grant it carries, and allows the tier on for ordinary traffic in the same process. SPEC-049-R007 item 8 and the SPEC-049-R024 eligibility check refuse a build whose privacy path can reach the tier, not an enabled tier. Posture field 22 keeps its wire name and framing; `kv_disk_tier_disabled=true` now attests the bypass, derived from the provider's own check. §2.3 places the tier outside the boundary per request and notes that a disk-tier parser bug falls under the disclosed live-process-compromise residual. No change to the coordinator check, the disclosure strings, the assurance labels, or the error codes; the provider hardening reason `kv_disk_tier_enabled` is replaced by `kv_disk_tier_privacy_bypass_failed`. Older providers that report the tier off still attest truthfully. Composes with SPEC-037 v0.2.2, which turns the tier on by default.
- 0.5.0 - #1911 hardening item "code-bound posture key". A second assurance label, `code_bound_attested`, granted per posture by the coordinator (SPEC-049-R033) when the posture arrives with a `privacy-code-bound-v1` evidence statement (§4.13) asserted by the App Attest key that SPEC-033 recorded for the provider ID. Malibu.app's local attestor asserts only after the kernel identifies the requester as the team-signed, hardened, non-debugged provider runtime, and the statement binds the posture digest, the Secure Enclave and identity public keys, and that observed code identity (SPEC-049-R035). The coordinator checks the observed identity against the approved posture identity, the assertion against the recorded public key, and a durable strictly increasing counter. A failure only withholds the label; it never quarantines. The buyer opts in with `X-MacProvider-Privacy-Assurance-Required`; reservations stay device-bound otherwise, so older clients are unaffected (SPEC-049-R034). Claims, non-claims, threat model (§2.7, §2.8), R002, R013, R016, R020 strings, and the R030 reason `assurance_unavailable` are amended. The key attestation stays device-bound. Providers without App Attest, including the CLI-only install, keep `device_bound_self_attested_beta` with no change. No enable flag (AGENTS.md rule 11). Requires SPEC-033 v0.9.0.
- 0.4.0 - #1985. New SPEC-049-R032: a privacy-class request may carry an authorized Trusted Pool selection, and is served only by a provider that is both a current eligible pool member and eligible for this class. The gateway authorizes the pool as for plaintext; the coordinator gates the pool before selection with the SPEC-042 codes, ranks only the intersection, binds pool ID, manifest version and digest, and generation into the reservation row (bound by the AAD through `provider_binding`), re-checks the pool and the generation fence at consume and before dispatch, and settles through the existing relay-blind lane with pool labels on the route snapshot and the verdict row. No envelope, AAD, provider wire, or receipt field changes, and no provider change is needed. §4.6 adds three pool fields to a pool-scoped reservation response. R012 makes a pool selection that differs from the reservation a downgrade. R020 adds the pool-scoped disclosure, whose `pool` member states what the pool operator can and cannot see; the global disclosure is unchanged. R022 narrows the rejection to pool intent this class cannot serve. R030 adds the reasons `pool_no_eligible_member` and `pool_state_stale`, and buyer errors are unchanged, so no buyer can tell a membership failure from an enrollment failure. R032 item 8 states what each party can see. Coordinated with SPEC-042 0.0.43 (R009), SPEC-041 0.6.1, SPEC-022 v0.4.4 (R-14.1), and SPEC-006 0.9.56 (R019).
- 0.3.2 - #2006. A privacy-class request may carry the SPEC-041 v0.6.0 `requires` capability declaration. §1.2 lists it among the request metadata visible to relays. SPEC-049-R013 applies the SPEC-041-R004 capability gate, whose refusal is the SPEC-019 HTTP 400 `json_schema_non_strict_unsupported`; SPEC-049-R019 states that it is not a privacy code; SPEC-049-R030 adds the reason `capability_unsupported`. The §4.9 codes, disclosure strings, and assurance label are unchanged.

- 0.3.1 - #1991. Buyer disclosure never includes provider identity: no buyer response, privacy-class or otherwise, carries `X-Provider-Id` or any equivalent stable provider or assigned-session identifier (SPEC-006 §5.4). The gateway deletes them at the buyer boundary. Operator-only route traces keep identity in logs.

- 0.3.0 - #1911 hardening item "in-band signed key rotation". New §4.12 and SPEC-049-R031: an enrolled provider rotates its relay-blind identity key without an operator step. The enrolled identity key, the enrolled Secure Enclave key, and the new identity key each sign one rotation statement over a single-use coordinator nonce, and the statement binds a full posture by digest. The coordinator swaps the enrollment, revokes the provider's privacy key records, and rejects its held predispatch reservations in one transaction. An invalid or mismatched rotation quarantines; any other refusal leaves the enrollment unchanged. The retired identity is refused without quarantine; every other key change still quarantines. The Secure Enclave key does not rotate in band. SPEC-049-R017 and SPEC-049-R026 point to R031, and §2.6 states what rotation trusts. The messages are optional in both directions. No trust tier, assurance label, disclosure string, or §4.9 error code changes. Audit round 1 adds: one rotation per provider per 24 hours, checked in the store transaction (R031 item 11); at most four rotated identities per provider in the directory; a provider retry path for a lost result (item 12); sequence regression judged against the sequence at nonce issue, with an overtaken rotation answered `rotation_stale`; an identity key ever enrolled by another provider is never enrolled (R025) and never un-revoked in the directory (R028); the internal terminal code `privacy_key_rotated`; and R030 reasons `marker_mismatch`, `pool_scoped_request`, and `provider_rejected`, with the gateway counters limited to loopback or the operator bearer.

- 0.2.7 - #1911 hardening item "real privacy reject reason". New SPEC-049-R030: every refused privacy-class request records one reason from a closed set, at a closed phase, in one coordinator log line and the `relayblind_privacy_route_rejections_total` metric, and hands it to the gateway in the internal `X-MacProvider-Privacy-Reject-Reason` header; the gateway logs and counts it and never forwards it. When no candidate is eligible, selection reports the cause of the candidate that came closest to serving the request instead of a generic unavailable. The buyer error code, status, retry action, and message are unchanged, because a finer buyer-visible reason would reveal the state of individual providers. SPEC-049-R013 points to R030. No wire, schema, disclosure string, error code, or eligibility change.

- 0.2.6 - #1911 capacity items. New SPEC-049-R029: reservation selection ranks eligible privacy-class and relay-blind candidates with a free seat first. A buyer account's own undispatched reservations count against free seats, and each tier starts at a uniformly random provider, so rotation is per model and key class with no shared state. The coordinator slot queue gains a pinned lane, with half the plaintext cap and FIFO order, and grants alternate with the plaintext lane while both wait. A pinned waiter waits until reservation expiry while its provider keeps granting seats, and gives up after one slot-queue deadline with no grant. SPEC-049-R013 points to R029. Eligibility, wire, schema, disclosure strings and error codes are unchanged. SPEC-006 §7.8 states the two lanes.

- 0.2.2 - Dated eligible-network activation exception (§8.3, Entry 251), limited
  to signed CLI224, with staged real-buyer confirmation, unchanged admission
  and disclosure, explicit missing-journey evidence, rollback and expiry.
  No wire, requirement or conformance promotion.

- 0.1.0 - Initial default-off Beta contract: exact claim and non-claims; threat model with device-bound, not code-bound, self-attested posture; closed posture statement, key attestation, reservation, dispatch marker, and response AEAD schemas; routing gate with no failover or downgrade; quarantine and durable kill switch; shared error inventory; exact disclosure strings; redaction proof; promotion gate. Carries forward the Product Build 2/Build 4 decisions (#1643, #1645, PR #1471) and keeps SPEC-042-R009.
- 0.1.0 - Successful privacy-class chat responses carry `X-MacProvider-Privacy-Posture-Verified-At` from the dispatch-time gate for the gateway. The gateway does not store that timestamp, and the header is not a buyer response header.
- 0.1.1 - SPEC-049-R007 hardening precedes any credential being resolved into the runtime configuration, used, or transmitted, rather than any credential load; reading the operator's own configuration file earlier is not a credential resolution, and a same-user observer is the operator already in scope. Test-fixture posture sources compile only into debug and test builds. No wire, schema, or routing change.
- 0.1.2 - SPEC-049-R007 item 7: on a hardened-runtime binary without the allow-dyld-environment-variables entitlement (items 4 and 5), dyld prunes `DYLD_*` before `main`, so the variables are inert and the in-process check cannot see them; the in-process `DYLD_*` refusal stays as defense in depth, and `DYLD_*` acceptance evidence is inertness rather than a refusal exit. `MACPROVIDER_*` diagnostic variables remain refusals. Hardware basis: the #1839 journey on signed 1.8.214, where `DYLD_INSERT_LIBRARIES=/nonexistent.dylib DYLD_PRINT_LIBRARIES=1 macprovider-cli --version` printed only the version and exited 0. SPEC-049-R005: interval challenges every `posture_challenge_interval_seconds` remain mandatory for every session with accepted privacy keys; a new or rotated key set additionally triggers an immediate challenge, and a heartbeat re-advertising an unchanged key set triggers no extra challenge. The embedded gap rationale now records the implementation as unit-tested, with signed hardware evidence (#1839) and production activation pending. No wire, schema, or routing change.
- 0.1.3 - Issue #1851, enforce-compatible relay-blind settlement. SPEC-049-R010: no SPEC-015 v0.4 receipt and no receipt with a plaintext-derived value; at most one content-free SPEC-015 §N.13 `relay-blind-settlement-v1` receipt per attempt when the dispatch carries `relay_blind_settlement` (withheld, as missing evidence, before a pinned model handle with validated usage exists), with the response digest over ciphertext frames. SPEC-049-R021: the redaction proof covers that receipt and its rows. SPEC-049-R015 notes that under `enforce` the `unknown_postdispatch` row is payable only with that verdict. SPEC-049-R022: the observe-only limit is dropped; under `enforce` privacy-class work settles only through SPEC-022 R-14 as `relay_blind_settled`, never `verified`. Composition bullets updated. No claim, disclosure string, posture, key, envelope, or response-AEAD change.
- 0.1.4 - §8.1 records the one-time limited activation exception under `specs/PROCESS.md` for a staged production canary:
  - one pinned provider;
  - the signed `1.8.217` code identity;
  - enforce settlement;
  - any authenticated non-demo buyer through the reference client, with the class disclosed on `/v1/models` while it is active;
  - the kill switch first for rollback;
  - expiry `2026-10-20T00:00:00Z`;
  - the residuals carried from #1864.

  §9 attaches the signed `JOURNEY-PRIVACY-CLASS-BETA` result. No requirement becomes conformant. The normative text (wire, schema, routing, claim, disclosure strings) does not change; the exception only switches the existing default-off behavior on within this scope.
- 0.1.5 - Editorial: §8.1 replaces an operator-specific provider identifier and host path with placeholders; the actual values are kept in the operator's private configuration. Rollback examples clarify use of the running coordinator's effective base/overlay configuration. No requirement, activation scope, or expiry change.
- 0.2.0 - Issue #1749, automatic enrollment by operator decision. The provider defaults to automatic mode and enters privacy mode only on an eligible signed, SIP-on, hardened host, falling back to ordinary serving otherwise (R024, R001). The coordinator resolves keys from configuration pins, then a durable enrollment, then the provider's new `privacy-enrollment-v1` claim (§4.10, R004) and enrolls on the first fully verified posture (R025); a later different key quarantines and only `coordinator-cli privacy-class reenroll` re-enrolls (R026). Approved code identities also come from signed `pearl-release.json` `provider_code_identity` metadata written by the Pearl updater, with a deny list and configuration override (R027, R006); an unapproved but not denied identity is ineligible without quarantine (R006, R017). A dedicated online Ed25519 key signs the new identity directory, served through the gateway, which the reference client verifies against one pinned key instead of per-provider pin files (§4.11, R028, R016). The threat model adds the credential-holder and coordinator-host adversaries and §2.6, and two residual-risk strings are added to R020. SPEC-041 discovery is amended in SPEC-041 v0.5.0. No envelope, posture statement, key record, reservation, response-AEAD, or settlement change. §8.2 supersedes the §8.1 scope for v0.2.0 code: §8.1 stays the record of the v0.1.4 staged canary and governs only coordinator code at 0.1.x, and production activation of automatic enrollment needs a new dated exception or SPEC-049-R023 promotion. Builds on 0.1.5.
- 0.2.5 - #1938 audit round 1: R006 item 2 wording. Removing a config entry withdraws only a configuration-only approval; an identity that release metadata also approves is withdrawn by an entry naming another `binary_version` or by `denied_code_cdhashes`. No behavior change.
- 0.2.4 - #1938 (AGENTS.md rule 10): removes the optional `expires_at` on `privacy_class.approved_code_identities` entries (SPEC-049-R006 item 2). An entry no longer lapses on a date and an all-expired list no longer fails coordinator start; withdrawal is an entry naming another `binary_version` or `denied_code_cdhashes` (removing the entry withdraws only a configuration-only approval). The short-lived key-record, posture and directory windows are unchanged. No wire change.
- 0.2.3 - Entry 252: removes the §8.3 activation expiry, the automatic
  withdrawal and the mandatory kill-switch triggers; the class runs in
  production without expiry and the kill switch and quarantine stay manual
  incident tools. `approved_code_identities[].expires_at` is optional (absent
  never expires, R006). SPEC-049-R023 promotion is not required for operation.
  No wire or requirement-state change; every requirement stays pending.

- 0.8.0 - Related: #2157. R036 brings the local consumer and original Responses/Messages envelope families into scope, keeps translation inside the provider and requires managed launches to fail closed with verified served assurance. Live multi-turn Codex/Claude acceptance and code-bound hardware acceptance remain pending; no conformance promotion.
- 0.9.0 - Related: #2552. Privacy activation roadmap contract: defaults privacy class on with fail-soft startup in gateway and coordinator so missing directory/attestation config boots cleanly and returns `privacy_class_unavailable` (R001); retires `device_bound_self_attested_beta` so privacy work routes only to `code_bound_attested` postures (C1, §1.1, R034); retires plain SPEC-041 as a buyer-selectable mode once privacy class is on (M1/M3); pads request payloads to power-of-two buckets and response frames to 256-byte buckets flushed on a 100 ms time tick with TTFT added delay capped at 100 ms (H1, R014); adds the cross-platform Go streaming sidecar (`malibu-privacy-proxy`) and extends privacy support to images and all `tool_choice` values (§1.3); anchors buyer trust in buyer-verified Apple App Attest chains + an offline-signed list of approved reproducible `cdhash` values + an online-signed directory appended to a public append-only transparency log with no config-pin override for privacy records (C2, H2, R004, R016, R028); hardens provider memory/logging (`mlock`, crash-report opt-out, no request ID on stderr, release Hardened Runtime check) and aligns with SPEC-015 v0.4.20 / SPEC-022 v0.4.17 / SPEC-040 v0.1.11 to replace or drop unsalted SHA-256 content hashes in storage and receipts (R011). Explicitly states the Apple Silicon unified-RAM hard limit. No conformance promotion.
- 0.9.1 - Related: #2552. R016 item 3 and R028: a buyer may approve a build from the signed release metadata of SPEC-049-R027 instead of a separate list. `malibu-privacy-proxy` does so, and now checks the App Attest bundle and the transparency log. No wire change.
- 0.9.2 - Related: #2552. R033 item 8: a posture earns `code_bound_attested` only when the coordinator holds the attestation of the asserting App Attest key, since a buyer cannot verify the label without it. R028: directory log append and read cost stays bounded as the log grows. No change to hashes, proofs, or wire format.
- 0.10.0 - Related: #2552. Adds the `privacy-code-bound-v2` statement and its attestor channel (§4.13). Coordinator and buyer clients accept v1 and v2 during the transition, providers send both, and R033 fixes the order in which v1 is retired. No conformance promotion.
