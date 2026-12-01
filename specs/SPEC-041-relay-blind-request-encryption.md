# SPEC-041 - Relay-Blind Request Encryption

**Version:** 0.8.0
Status: draft
Owner: @Augustas11
Issue: https://github.com/Augustas11/macprovider/issues/928
Audit history: v0.2.0 reconciles the default-off pilot contract before full implementation. v0.8.0 (Related: #2552) defaults relay-blind support on as the transport substrate for SPEC-049, retires plain SPEC-041 as a buyer-selectable mode once SPEC-049 is enabled, and pads encrypted request payloads to power-of-two buckets.

```json
{
  "spec_id": "SPEC-041",
  "title": "Relay-Blind Request Encryption",
  "version": "0.8.0",
  "path": "specs/SPEC-041-relay-blind-request-encryption.md",
  "status": "draft",
  "owner": "@Augustas11",
  "authority_domains": ["relay-blind-request-encryption"],
  "supersedes": [],
  "depends_on": ["SPEC-001", "SPEC-002", "SPEC-003", "SPEC-005", "SPEC-006", "SPEC-008", "SPEC-015", "SPEC-022", "SPEC-040"],
  "implementation_status": "pending-reconciliation",
  "production_status": "not-deployed",
  "last_reconciled_commit": null,
  "last_reconciled_at": null,
  "evidence": [],
  "requirement_id_migration": "complete",
  "gap": {
    "verdict": "DECISION_REQUIRED",
    "owner": "@Augustas11",
    "issue": "https://github.com/Augustas11/macprovider/issues/928",
    "rationale": "The default-off global-pool pilot has local implementation and test evidence. Promotion still requires independently trusted deployment journey evidence, full readiness reconciliation, and production activation evidence; local ephemeral test signatures do not satisfy those gates. See audits/privacy-pool-v01-implementation.md."
  }
}
```

## 1. Purpose, scope, and claims

SPEC-041 defines a default-off `chat_completions` pilot in which a buyer encrypts request content for one selected provider before the request reaches the gateway or coordinator. The gateway and coordinator still see buyer authentication, model, caps, routing bindings, request identifiers, ciphertext size, the buyer-declared capability requirement (R003 `requires`, which is only whether the request needs SPEC-019 §1a non-strict `json_schema` mode), status, settlement metadata, and the provider response. The provider reads the decrypted request. The required buyer-facing scope string is:

`request_content_hidden_from_relays; provider_reads_request; responses_visible_to_relays`

The pilot MUST NOT be called end-to-end encryption, confidential compute, private from the provider, anonymous routing, unlinkable settlement, or proof that the provider did not retain plaintext. SPEC-008 provider-leg encryption remains a separate `coordinator_to_provider_only` property.

Successful v0.1 pilot execution is limited to the global pool and `chat_completions`. From v0.7.0, `responses` and `messages` are supported only with the SPEC-049 privacy class, using the original request family and bytes through the relays; plain SPEC-041 requests for those families remain unsupported. Any nonempty pool selection, including a pool whose policy requires relay-blind mode, MUST be rejected before reservation, quota, or dispatch under SPEC-042-R009, except a SPEC-049 privacy-class request with an authorized Trusted Pool selection, which SPEC-049-R032 defines. This SPEC does not activate a production Trusted Pool or Privacy Pool.

The pilot does not change SPEC-005 arithmetic, the SPEC-015 v0.4 receipt tuple, SPEC-022 finality, or response visibility. It MUST NOT fabricate a plaintext request snapshot or prompt hash from ciphertext or an envelope digest. The SPEC-022 R-14 relay-blind route snapshot is not such a fabrication. Its `prompt_hash` member holds the hex SHA-256 of the exact envelope bytes under the digested basis label `relay_blind_envelope_digest_v1`. That value is an envelope binding, not a prompt hash, and no consumer may compare it with a plaintext prompt hash (SPEC-022 R-3.1, R-7.10).

## 2. Authority and composition

SPEC-041 owns relay-blind provider key records, buyer pins, encryption envelopes, reservations, relay-blind admission, downgrade resistance, provider decryption, privacy outcome disclosure, and relay-blind redaction.

- SPEC-001 owns provider authentication and inference wire framing. Relay-blind dispatch uses the existing `inference_request` outer message with the explicit body encoding in R005.
- SPEC-002 owns provider assignment, capacity, request lifecycle, cancellation, and coordinator `request_log`. SPEC-041 adds binding and state constraints without bypassing those owners.
- SPEC-003 owns provider identity/onboarding. The dedicated pilot signing identity is an additional operator-pinned identity, not an admission credential.
- SPEC-005 owns ordinary accounting and delivered-output settlement. SPEC-041 supplies bounded clear inputs and an exclusion marker.
- SPEC-006 owns public routes, errors, headers, JSON, and SSE compatibility.
- SPEC-008 owns coordinator-to-provider encryption. Its disclosure and keys are distinct from this pilot.
- SPEC-015 owns receipts. The v0.4 tuple is unchanged and is unavailable as positive evidence for relay-blind work. The content-free SPEC-015 §N.13 `relay-blind-settlement-v1` profile is the only receipt for relay-blind work.
- SPEC-022 owns verified-model settlement. Relay-blind work cannot produce positive verified-model settlement or SPEC-022 verified-work rewards in this pilot; ordinary SPEC-005 provider payment remains in scope. Under `enforce`, relay-blind work settles only through SPEC-022 R-14 as `relay_blind_settled`, never `verified`.
- SPEC-040 owns wallet authentication and request signatures. Wallet signatures bind the exact relay-blind transaction.
- SPEC-042 owns pool selection. Its R009 requires rejection of every pool-scoped relay-blind request except a SPEC-049 privacy-class request under SPEC-049-R032 (SPEC-042 0.0.43).

SPEC-049 privacy-class extension: R002/R004/R005 closed schemas admit exactly the SPEC-049 additions (`privacy_key_records`, the `privacy_enrollment` claim, `privacy-class-reservation-v1` with its SPEC-049-R032 pool fields, `privacy_class` dispatch key, and the R005 bound-rejection `error_code` values `privacy_class_downgrade_rejected` and `privacy_class_posture_stale`) only when privacy class is requested; SPEC-049 owns them. For privacy-class key records only, SPEC-049-R025 enrollment is an identity binding equivalent to the operator configuration pin of R002, and the SPEC-049-R028 operator-signed identity directory is the one permitted network discovery channel for buyer pins (R002).

## 3. Canonical primitives

All base64url values are RFC 4648 URL-safe encoding without padding. SHA-256 outputs are 32 raw bytes before encoding. Strings and byte strings use an unsigned 32-bit big-endian byte length followed by exact bytes. Unsigned integers use unsigned 64-bit big-endian encoding. Unix times use signed 64-bit big-endian seconds. Booleans use unsigned 64-bit `0` or `1` where an envelope field is specified as `u64`.

Every set-like array is encoded as an unsigned 32-bit big-endian element count followed by individually u32-length-framed elements, sorted in byte-lexicographic ascending order, with no duplicates. A decoder MUST reject unsorted, duplicated, missing-count, over-count, under-count, or trailing elements; it MUST NOT normalize them.

## 4. Normative requirements

### SPEC-041-R001 - Default-on privacy substrate and honest disclosure

Gateway, coordinator, and provider runtime MUST default relay-blind support on as the transport substrate for the SPEC-049 privacy class (v0.8.0, Related: #2552), **failing soft at startup**: if optional runtime prerequisites (such as SPEC-049 directory signing key or attestation config) are absent on a default-on host, the gateway and coordinator MUST still boot cleanly and serve ordinary traffic while answering relay-blind/privacy requests fail-closed with `privacy_class_unavailable` / `relay_blind_required_unavailable`. Once the SPEC-049 privacy class is enabled, plain SPEC-041 without the SPEC-049 privacy-class marker is retired as a buyer-selectable mode and MUST be refused before quota or dispatch, because plain SPEC-041 leaves responses visible to relays and stores the provider's X25519 decryption key on disk. A required request succeeds only when every component is enabled, the assigned live provider/session has fresh authenticated key evidence, and all durable stores are available and fresh. Mixed versions or uncertain stores fail before quota.

`/v1/models` and status surfaces MAY expose relay-blind capability only from fresh evidence. Each endpoint family reports `required_mode` as `unsupported`, `available`, or `required_unavailable`, plus the exact scope string above and these settlement labels:

- `verified_model_settlement: unavailable_for_relay_blind_request`
- `usage_settlement: standard_usage_settlement_and_clear_cap_enforcement_still_apply`

Each endpoint-family object also reports `pool_composition` as `none`, `all_relay_blind_capable`, or `mixed`, and MAY report buyer-safe `capable_provider_count` and `incapable_provider_count` when derived from aggregate routing metadata. Required-mode capability remains separate from composition.

Capability is model-scoped. A signed record that does not include the requested model cannot contribute to availability and MUST NOT be filtered or rewritten after signing. The reference CLI MUST always disclose the request-only limitations with a satisfied result, using safe metadata on stderr and response content on stdout.

### SPEC-041-R002 - Dedicated provider identities, keys, and pins

Each participating provider has a durable Ed25519 relay-blind identity signing key and a rotatable X25519 request-encryption key. The Ed25519 identity MUST be distinct from provider admission credentials, SPEC-015 receipt keys, SPEC-008 ECDH keys, and all X25519 encryption keys. The coordinator accepts its public key only when operator configuration independently pins it to the authenticated provider ID and current assigned session, or, for SPEC-049 privacy-class key records only, when a SPEC-049-R025 durable enrollment binds it to that provider ID. Provider self-assertion, admission identity reuse, receipt-key reuse, or a relay-supplied record alone is insufficient; a SPEC-049 enrollment claim is only an enrollment candidate until a fully verified posture enrolls it. The fingerprint is `base64url(SHA256(raw 32-byte Ed25519 public key))`.

The immutable key-record framing encodes exactly, in order: `alg` (`x25519-hkdf-sha256-a256gcm-v1`), raw 32-byte X25519 public key, raw 32-byte relay-blind identity fingerprint, canonical model IDs array, `max_encrypted_request_bytes`, endpoint families array, and `signature_algorithm` (`ed25519`). Model scope contains 1..16 unique canonical IDs, each 1..128 printable ASCII bytes; the endpoint list is a nonempty, unique, lexicographically sorted subset of `chat_completions`, `messages`, and `responses`. Existing Chat-only records retain exactly their previous framing, signatures and identifiers. A reservation MUST select a signed record authorizing its exact endpoint family; broadening a record requires a newly signed record, never an unsigned capability hint. `max_encrypted_request_bytes` is 1..1048576. Signed times are nonnegative signed-64 values with `not_before_unix < expires_at_unix`, lifetime at most 24 hours, and accepted future skew at most 60 seconds. `kid = base64url(first16(SHA256(immutable_framing)))`.

The signed key-record framing is the immutable framing followed exactly by `not_before_unix` and `expires_at_unix`. The provider signature is raw 64-byte Ed25519 over this signed framing. `key_record_digest = base64url(SHA256(signed_framing))`; the signature is not part of that digest. The JSON record carries the same fields, `kid`, `key_record_digest`, and canonical unpadded base64url signature. Relays and buyers MUST independently recompute every derived field and verify signature, time, scope, bounds, and exact framing.

Registration or heartbeat advertises complete signed records only on an authenticated provider session. The coordinator rejects malformed, invalid, future-skewed, expired, overbroad, substituted, duplicate, revoked, wrong-provider, wrong-session, or unsupported records. Same-`kid` renewal may only extend a validity window monotonically for byte-identical immutable framing and a new valid signature. A changed immutable field with the same `kid` is substitution and MUST be rejected.

Revocation is authenticated, durable, and retained through at least the maximum accepted signed expiry plus replay retention. Unknown revocation freshness makes the key unavailable. Every reservation and dispatch rechecks the authenticated live provider session, operator identity pin, signed record, expiry, and revocation.

The buyer MUST receive a public-only pin by an authenticated operator channel outside the gateway/coordinator path and invoke the reference CLI with `--identity-pin /absolute/local/file.json`, except that for a SPEC-049 privacy-class request the pin MAY instead come from the SPEC-049-R028 identity directory. Network discovery is permitted only through that operator-signed directory, verified against a directory public key the buyer pinned once out of band; the directory entry yields an in-memory pin with this schema and the same checks. Unsigned network URL pins, other discovery-derived defaults, buyer TOFU, and automatic old/new acceptance are forbidden. The closed pin schema is:

```json
{
  "version": "relay-blind-pilot-pin-v1",
  "identity_public_key": "<base64url 32-byte Ed25519 public key>",
  "fingerprint": "<base64url SHA-256 raw public key>",
  "models": ["<canonical model>"],
  "endpoint_families": ["chat_completions"],
  "not_before_unix": 0,
  "expires_at_unix": 0,
  "revoked": false
}
```

`models` is nonempty, canonical, unique, sorted, and subject to the same 1..16 and 1..128-byte limits. `endpoint_families` is a nonempty canonical subset of the same three families; a Chat-only pin does not authorize either new family. A reservation returns a complete signed record scoped to exactly the requested canonical model so wallet-model visibility never depends on relay-side filtering of a broader signed record. The CLI rejects missing, malformed, mismatched, out-of-window, revoked, or out-of-scope pins before encryption or network send and prints only the fingerprint and safe status. Rotation or recovery replaces the operator pin and invalidates all old reservations/envelopes. Offline buyers receive revocation/replacement out of band; the pilot makes no global instantaneous-revocation claim.

The CLI reads a pin through a bounded regular-file descriptor, not a pathname-following convenience API: at most 16 KiB; no symlink component; no group/world-writable file or ancestor; owner is the current uid or root; directory descriptors remain open during no-follow `openat` traversal; and the final descriptor is `fstat`-checked before exact bounded read. A sticky temporary test root is a fixture exception, not production acceptance. Production pins SHOULD live under a 0700 `~/.config/macprovider` ancestry with a 0600 or 0644 public pin. Tests cover file and parent symlinks, writable file/parent, wrong owner where privileges permit, pathname replacement after open, valid descriptor reads, and overflow.

### SPEC-041-R003 - Closed envelope and cryptographic transcript

The closed envelope JSON contains exactly: `version`, `mode`, `endpoint_family`, `model`, `provider_model`, `stream`, `request_id`, `max_output_tokens`, `input_token_upper_bound`, `reservation_token_cap`, `provider_binding`, `buyer_binding`, `key_record_digest`, `kid`, `buyer_ephemeral_public_key`, `request_replay_nonce`, `issued_at_unix`, `algorithm`, `ciphertext`, and `tag`, plus the optional `requires` member below. JSON decoding rejects duplicate/unknown/null fields, non-integer numeric forms, and trailing values; `stream` is a JSON boolean. `version` is `relay-blind-request-v1`; `mode` is `required`; `endpoint_family` is `chat_completions`, `responses`, or `messages` (the latter two require SPEC-049); `algorithm` is `x25519-hkdf-sha256-a256gcm-v1`. Model, provider model, and request ID are 1..128 printable ASCII bytes; models are canonical IDs. Caps are positive integers no greater than 2^31-1, checked-add without overflow, and `reservation_token_cap == input_token_upper_bound + max_output_tokens`. `issued_at_unix` is nonnegative and inside configured skew. `provider_binding` and `buyer_binding` are random 32-byte values represented as 43-byte canonical base64url text; `buyer_binding` is reservation-local and contains no raw or stable account/session identifier. `kid` and `key_record_digest` are canonical base64url text of exactly 22 and 43 ASCII bytes. The public-key and replay-nonce fields decode to exactly 32 bytes. Ciphertext decodes to 1..1048576 bytes and AES-GCM `tag` to exactly 16 bytes.

Every base64url decoder rejects padding, whitespace, non-URL alphabet, nonzero trailing bits, and any encoding that does not round-trip byte-for-byte to the canonical unpadded form. Signing public keys, signatures, and fingerprints decode to exactly 32, 64, and 32 bytes. Strings are UTF-8 framed; list sorting is by UTF-8 bytes, with pilot identifiers restricted to ASCII as above.

The canonical AAD framing encodes exactly, in this order: `version`, `mode`, `endpoint_family`, `model`, `provider_model`, `stream` as u64 0/1, `request_id`, `max_output_tokens`, `input_token_upper_bound`, `reservation_token_cap`, `provider_binding`, `buyer_binding`, canonical base64url `key_record_digest` text, canonical base64url `kid` text, raw buyer ephemeral public-key bytes, raw request replay-nonce bytes, `issued_at_unix`, and `algorithm`. Ciphertext and tag are excluded. When `requires` is present, its set-like array (§3) is appended after `algorithm`; when it is absent nothing is appended, so a request without it has exactly the v0.5 AAD bytes. There are no other optional, implicit, map-ordered, JSON-canonicalized, pool, or trailing fields. Because every AAD field is length-framed, adding, removing, or changing `requires` changes the AAD, so a relay that strips or forges it makes provider AEAD authentication fail.

Capability requirement. `requires` lets the buyer state, outside the ciphertext, a capability the encrypted request needs so the coordinator can route on it. It is a set-like array of names from the closed set {`json_schema_non_strict`}. It is absent when the request needs no capability; when present it is nonempty, sorted, unique, and contains only known names, and a decoder rejects an empty, unsorted, duplicated, or unknown member as an invalid envelope. `json_schema_non_strict` means the inner request's `response_format` runs in SPEC-019 §1a non-strict mode: `json_schema` with `strict: false`, or with `strict` absent or null and a schema outside the SPEC-019 §3 strict subset. The member discloses that one fact and nothing else about the body to the gateway and coordinator. The reference client MUST derive it from the inner request before encryption and send the same value in the reservation request (R004) and the envelope. Where the coordinator's and the provider's strict-subset checks could disagree about a body, the client MUST declare; a declaration the body does not need only narrows routing. A request whose response format is anything else carries no `requires`.

The buyer creates a fresh X25519 ephemeral private key and replay nonce for each reservation and rejects an all-zero shared secret. Derivation is exact:

```text
aad = exact canonical framed clear-envelope bytes above
transcript = SHA256("macprovider/spec041/relay-blind/transcript/v1" || aad)
shared_secret = X25519(buyer_ephemeral_private, provider_x25519_public)
request_key = HKDF-SHA256(shared_secret, transcript, "macprovider/spec041/request/aead/v1", 32)
aead_nonce = HKDF-SHA256(shared_secret, transcript, "macprovider/spec041/request/aead-nonce/v1", 12)
```

HKDF uses the 32-byte X25519 shared secret as IKM, the 32-byte transcript digest as salt, and the literal ASCII info strings shown above. AAD is the framed bytes, not the transcript digest. Cross-language golden vectors include negative vectors for every framing, integer, base64url, array, size, and time ambiguity in this section.

AES-256-GCM encrypts the exact UTF-8 bytes of the closed OpenAI-compatible request padded to the next power-of-two bucket (minimum 256 bytes, capped at `max_encrypted_request_bytes`) using `aad`, so the ciphertext length and reservation `encrypted_request_bytes` do not expose the exact plaintext byte length to relays (v0.8.0, Related: #2552). The provider strips canonical padding after AEAD authentication before parsing the inner JSON. The inner body includes all request content (including multimodal `image_url` inputs and all `tool_choice` values) and MUST match the clear endpoint, model, provider model mapping, stream flag, output cap, input cap, reservation cap, tools, structured-output rules, and byte limit when checked at the provider. No prompt, message, tool schema, response schema, attachment, bearer, private key, or raw account/session identifier appears outside ciphertext.

For a SPEC-040 wallet session, the semantic signature covers the exact envelope bytes or their canonical digest plus route, requested privacy mode, `provider_binding`, `buyer_binding`, `key_record_digest`, `kid`, model, caps, and `issued_at_unix`. The gateway-provided trusted internal `X-MacProvider-Wallet-Session` identifies the session to the coordinator; a browser-supplied value is never authority. Gateway ingress strips any buyer-supplied internal wallet-session or execution-authorization header and overwrites trusted internal values after authentication. Wallet success performs metadata replay admission once as part of atomic inference admission; it MUST NOT double-consume replay state while preserving SPEC-040 signature, revocation, model, and cap checks.

### SPEC-041-R004 - Reservation, consume, and durable coordinator authority

Public and coordinator buyer-port `POST /v1/relay-blind/route-reservations` preserve the existing closed request schema exactly: `endpoint_family`, `model`, `stream`, `max_output_tokens`, `input_token_upper_bound`, and `encrypted_request_bytes`, plus the optional `requires` member with the R003 rules. It rejects duplicate, unknown, null, trailing, malformed, noncanonical, overflowed, or out-of-bound fields before state creation. The route is mounted even when disabled so valid requests receive typed `relay_blind_disabled`, never an untyped 404. Every response sets `Cache-Control: no-store` and `Pragma: no-cache`. The public route uses the eventual request's normal API-key or signed wallet-session authentication. Pool selection is not a body field. Any nonempty pool-selection header or other authenticated pool intent is rejected before reservation, quota, or dispatch under SPEC-042-R009, except the authorized pool selection of a SPEC-049 privacy-class request (SPEC-049-R032). The gateway forwards closed metadata with existing trusted gateway Authorization and trusted account/session context. The coordinator rejects non-gateway callers.

The successful closed response contains exactly: `version: relay-blind-reservation-v1`, `provider_binding`, `buyer_binding`, `key_record_digest`, `key_record`, `kid`, `endpoint_family`, `model`, `provider_model`, `stream`, `max_encrypted_request_bytes`, `max_output_tokens`, `input_token_upper_bound`, `reservation_token_cap`, `expires_at_unix`, `cache_policy: no-store`, and `failover_policy: disabled`. It contains no stable provider ID or assigned-session ID. The SPEC-049 `privacy-class-reservation-v1` response adds the SPEC-049 §4.6 fields, and a SPEC-049-R032 pool-scoped one adds exactly `pool_id`, `pool_manifest_version`, and `pool_manifest_core_digest`; a `relay-blind-reservation-v1` response never carries either set. Public success and error metadata MUST NOT expose `X-Provider-Id` or any equivalent stable peer identifier. TTL is at most 30 seconds and no later than signed key expiry. The durable reservation stores its endpoint family (pre-amendment rows are Chat only), and consume/dispatch MUST match it against the envelope family, the HTTP route and the signed key-record family scope. This is mandatory even when one key authorizes multiple families.

Capability routing. When the reservation request declares `json_schema_non_strict`, the coordinator MUST select only a candidate whose provider `binary_version` is at or above both the SPEC-019 §1a non-strict floor and the first provider CLI that implements this version's R003 parser and R005 check (1.8.242 for both). If a CLI at that version ships without R003/R005, the coordinator's floor MUST rise to the first CLI that has them, so `requires` never reaches a provider that cannot parse it. The gate is applied to relay-blind and SPEC-049 privacy-class selection alike. When at least one otherwise eligible candidate serves the model and none supports the capability, the coordinator returns HTTP 400 `json_schema_non_strict_unsupported`, not retryable, retry action `none`, before reservation state, quota, or dispatch; this is the plaintext path's code, and it carries the relay-blind `error.macprovider` metadata. When no candidate is eligible for another reason, the existing unavailable code applies. The gateway forwards `requires` unchanged and passes that 400 through. The reservation row records the declaration. At consume, the coordinator MUST burn the reservation and return the same 400 when the envelope's `requires` differs from the reservation's in either direction, or when the reserved live provider does not support a declared capability. The reservation binds the assigned session, and a session's binary version does not change, so dispatch needs no further capability check. The reservation response schema is unchanged. The gateway rejects a malformed `requires` in a reservation or envelope before replay admission.

Reservation binds immutably to the authenticated account/session, live provider ID and assigned session, signed record digest and `kid`, canonical and provider models, endpoint, stream, all caps, byte bound, and the pool selection: explicitly empty, or for a SPEC-049-R032 privacy-class reservation the selected pool with its manifest version, manifest core digest, and generation. Key discovery does not reserve capacity or quota. Existing provider capacity is acquired only at dispatch.

For a configured model that uniquely matches a pinned row in the verified signed catalog, the provider MAY advertise both that row's exact catalog key and exact artifact `model_id` as signed model scopes. Local serving MUST accept the advertised names only while serving that same configured model. Unknown, ambiguous, unpinned, or merely billing-equivalent names MUST NOT acquire additional scope. The buyer's chosen name MUST itself be signed in the selected key record and MUST remain identical in the reservation, envelope, encrypted request, and clear usage model; no model rewriting or weakened binding is permitted.

Before quota or dispatch, the gateway calls internal `POST /v1/relay-blind/consume` with the exact envelope and same trusted account/session context. The closed success response contains exactly `version: relay-blind-consume-v1`, `provider_binding`, `buyer_binding`, `envelope_digest`, `execution_authorization`, `consumed_at_unix`, and `expires_at_unix`. Consumption cannot dispatch. The authorization is opaque outside the coordinator and stored only as a hash in durable state. Buyer-supplied execution authorization is stripped; trusted authorization is carried only on the internal dispatch hop and stripped before any provider runtime/upstream request header set.

Recovery uses authenticated internal `POST /v1/relay-blind/status` with exactly `provider_binding_digest` and `envelope_digest`, each canonical base64url SHA-256. The closed response contains `version: relay-blind-status-v1`, `state`, `internal_request_id`, `validated`, nullable `input_tokens`, nullable `completion_tokens`, `effective_privacy_outcome`, and `retry_action: do_not_resubmit`. Input is present exactly when authenticated usage is known; completion is present only for `terminal`. This endpoint never dispatches. It atomically fences expired `reserved` or `consumed_predispatch` rows to `rejected` before reporting them; fresh rows remain held to avoid a concurrent dispatch/refund race. `unknown_postdispatch` is irreversible and settles known input and locally recorded delivered output only. Usage knowledge and satisfied privacy are independent facts.

Coordinator SQLite metadata is durable and bounded: key records keyed `(provider_id,kid)`; revocations keyed `(provider_id,kid)` with the R002 retention deadline; and reservations keyed random `provider_binding`, with unique `buyer_binding`, account/session, provider/assigned session, record digest/`kid`, models, stream, caps, byte bound, expiry, state, envelope digest, execution-authorization hash, and created/consumed/dispatched/terminal timestamps.

The atomic state machine is `available -> consumed -> dispatched -> terminal`. Only an exact authenticated envelope may conditionally change `available` to `consumed`; the transition happens before quota or dispatch. Quota failure, disabled/unavailable outcome, expiry, denial, and applicable terminal rejection burn the reservation/envelope and never restore `available`. The coordinator arms dispatch exactly once after revalidation and capacity/quota admission. Duplicate, uncertain, or recovered dispatched work MUST NOT dispatch again. Indexed expiry, row/byte/rate ceilings, and bounded sanitized audits prevent rejection-state amplification. Persistent store error or unknown freshness disables availability.

Gateway replay state remains durable across restart and configuration cycling and is checked before rate/capacity classification. Applicable single-use material is durably recorded before disabled/unavailable rejection, so a later configuration change cannot revive it. Coordinator consumption and dispatch state independently prevent duplicate dispatch. There is no network retry of consume or dispatch; uncertainty fails closed.

The acceptance state names are fixed. Coordinator owns `reserved -> consumed_predispatch -> dispatched -> terminal`, with `rejected` and `unknown_postdispatch` terminal fences. Provider owns `claimed -> validated -> terminal`; a restarted `claimed` or `validated` entry becomes `unknown_postdispatch` and never reexecutes. Gateway owns `quota_held` followed by the existing settled/refunded/pending journal states. Reservation or `consumed_predispatch` alone never permits billing. Cancel, timeout, key/session staleness, or component restart before dispatch burns material, refunds held quota, and returns `new_reservation_and_envelope` when otherwise retryable. After dispatch, cancel, timeout, disconnect, restart uncertainty, or terminal-evidence loss becomes `unknown_postdispatch`, never resubmits, and bills only known usage/delivered output through existing recovery with `do_not_resubmit`. Provider terminal-evidence loss preserves the durable terminal claim while coordinator/gateway reconcile accounting. Tests cover every transition/crash cut and duplicate settlement delivery.

### SPEC-041-R005 - Opaque provider wire, decryption, and execution claim

Relay-blind work uses the SPEC-001 `inference_request` outer message and its existing SPEC-008 wrapping when enabled. It adds `body_encoding: relay-blind-request-v1`, authenticated inside the SPEC-008 payload; a non-SPEC-008 frame carries the same marker. The body is the exact relay-blind envelope JSON, not synthetic chat JSON. Provider and coordinator cross-check marker and namespace. Unknown/mismatched encoding is rejected without plaintext parsing.

`provider_model` binds the advertised canonical provider wire selector. The provider resolves that selector through its configured catalog alias to the executable model and pins the same runtime handle for tokenization and generation, preventing model replacement between validation and inference. This pilot does not attest an executable artifact or weight hash and makes no SPEC-022 verified-model claim. Under SPEC-022 R-14, the provider-reported model hash of that pinned handle is checked against the signed catalog exactly as for plaintext routing; the outcome is still `relay_blind_settled`, not a verified-model claim.

Coordinator dispatch is typed opaque, WebSocket-only, and bound to the exact assigned session. It MUST NOT parse ciphertext as chat, rewrite it, use HTTP fallback, fail over, or move it to another provider. Every boundary independently recomputes the envelope digest.

The coordinator opaque branch occurs before ordinary chat-body validation. Streaming and WebSocket nonstream callbacks bypass plaintext dispatch-body conversion and plaintext route-snapshot recording. Instead, under SPEC-022 `enforce` (and optionally `observe`), the opaque path commits a SPEC-022 R-14 relay-blind snapshot before dispatch, with entrypoint `coordinator_buyer_v1_relay_blind_chat_completions` and basis `relay_blind_envelope_digest_v1`. It attaches the SPEC-001-R005 `relay_blind_settlement` metadata, never the SPEC-015 v0.4 `settlement` metadata. Failover has an explicit pinned/no-retry branch and HTTP transport rejects relay-blind mode. The SPEC-022 mode and the R-14.2 prerequisites are rechecked at reservation, consume, and immediately before dispatch. Tests assert zero plaintext-basis snapshots, zero v0.4 settlement metadata, failover-candidate advancement, or next-provider calls for queue-full, NAK, timeout, cancel, and disconnect paths.

Before decryption or runtime entry, the provider durably claims execution identity derived from binary-framed `buyer_binding`, `provider_binding`, `kid`, `request_id`, and envelope digest. The journal lives under an operator-configured state directory outside the repository; directory mode is 0700 and files are 0600. Filename is SHA256 of those framed fields. Claim uses exclusive create followed by file fsync and directory fsync. Terminal update uses atomic rename followed by file and directory fsync. Entries contain only digest, state, times, and caps, never request body, ciphertext, or keys. They are retained through replay retention plus active execution.

Journal error, capacity exhaustion, or uncertain recovery fails closed. A claimed or uncertain entry after restart always rejects duplicate execution. Crash before claim may be retried only through the same coordinator recovery decision without creating new envelope material; crash after claim, after decrypt, after first token, or during terminal persistence MUST NOT execute again.

After a successful claim, the provider authenticates/decrypts and applies the existing chat validation path. It cross-checks all clear fields, byte bounds, inner schema, model, stream, requested output, actual tokenized input against `input_token_upper_bound`, reservation cap, tools, and structured output before inference. If the decrypted request needs a capability that the envelope's `requires` does not declare (R003), the provider MUST reject it before generation as a client/envelope fault. A declared capability that the request does not need is accepted. Provider CLIs built before SPEC-041 v0.6.0 do not know `requires` and reject any envelope that carries it as an invalid envelope; the coordinator never sends them one because they do not support the capability. Client/envelope faults use `relay_blind_ciphertext_invalid`; a transient provider-internal decryption subsystem fault uses `relay_blind_decrypt_failed`. Errors and logs contain bounded digests and codes only.

Only the provider may produce `relay_blind_validation`. A `validated` fact is permitted only after decryption, schema checks, and actual token-cap validation but before generation. The object binds `execution_auth_digest`, `envelope_digest`, `kid`, `provider_binding_digest`, `buyer_binding_digest`, `assigned_session`, `request_id`, `state: validated`, `input_tokens`, `input_token_upper_bound`, and `max_output_tokens`. Terminal evidence repeats the same context with terminal state and final usage. The coordinator sends `execution_auth_digest` and `assigned_session` as authenticated opaque dispatch context, inside SPEC-008 protection when active; the provider independently recomputes envelope and binding digests. The coordinator accepts evidence only from the exact live authenticated WebSocket session and only when every field matches its durable dispatch row. Delayed prior-session, misassociated, duplicate-contradictory, or relay-generated evidence cannot mark satisfied or settle provider-reported usage. Under SPEC-008 the evidence is inside the protected response payload; otherwise authenticated WebSocket transport is mandatory. Validated and terminal facts are persisted before success disclosure. Missing or uncertain evidence remains unavailable. When the dispatch carried `relay_blind_settlement`, the terminal frame also carries at most one SPEC-015 §N.13 receipt (withheld, and treated as missing evidence under SPEC-022 R-14.6, when the attempt ends before a pinned model handle with validated usage exists; SPEC-001-R005 item 3) signed with the provider's SPEC-015 receipt key, never this identity key. Settlement joins that receipt to the persisted validated and terminal evidence: the envelope, execution-authorization, and provider-binding digests, `kid`, input tokens, and bounded completion MUST match (SPEC-022 R-14.5).

Before generation, the provider may instead send bound `state: rejected` evidence with `input_tokens: 0` and `error_code` equal to `relay_blind_ciphertext_invalid` or `relay_blind_decrypt_failed`. It binds the same execution, session, envelope, key, buyer, provider, and cap fields; terminal rejection repeats that context. This evidence proves rejection without inference, never satisfied privacy or billable input, and permits existing quota refund after durable rejection. The provider claim remains burned across restart. Missing or contradictory rejection evidence remains held for reconciliation.

### SPEC-041-R006 - Accounting, receipts, rewards, and disclosure

Relay-blind work uses existing quota, SPEC-005 settlement, gateway `usage_events`/journal, and coordinator `request_log`; there is no parallel ledger. Existing records gain bounded additive facts: `requested_privacy_mode`, `effective_privacy_outcome`, `relay_blind_envelope_digest`, `relay_blind_key_record_digest`, `relay_blind_kid`, `relay_blind_provider_binding_digest`, durable clear caps, and an explicit positive-receipt/reward exclusion. Existing default values mean plaintext. Recovery preserves the same caps/outcome and at most one settlement.

Under SPEC-022 `enforce`, the pilot operates only through SPEC-022 relay-blind coverage: the R-14 lane with the SPEC-015 `relay-blind-settlement-v1` receipt and the `relay_blind_settled` outcome. A coordinator without R-14, or a session that fails R-14.2, MUST reject relay-blind reservation/admission before quota with no exemption or global weakening. Under `enforce`, an `unknown_postdispatch` or missing-receipt attempt is payable only with a `relay_blind_settled` verdict; otherwise it is quarantined and the buyer refunded (SPEC-022 R-14.6). Under `off` and `observe`, the known-usage rules below are unchanged. Relay-blind work is excluded from positive SPEC-015 receipt claims, SPEC-022 mirrored/verified status, SPEC-022 verified-work rewards, and every positive verified-work aggregate. Ordinary SPEC-005 usage settlement, provider earnings, payment, and payout-readiness accounting continue under their existing rules. No SPEC-015 v0.4 receipt metadata is attached.

Billable input is `min(provider_reported_input_tokens, input_token_upper_bound)`; unknown input defaults to zero and MUST NOT be estimated from ciphertext. Provider actual tokenized input above the declared bound rejects before inference. Output uses existing delivered-output rules and is bounded by `max_output_tokens`. Existing refunds, partial-output accounting, finality, request logs, usage events, and journals remain authoritative.

A gateway failure after attempting consumption may return the existing `relay_blind_required_unavailable` code with `retryable: false` and transaction-phase `error.macprovider.retry_action: new_reservation_and_envelope`. This means starting a fresh transaction after resolving the cause, never automatically retrying the failed HTTP request or reusing its envelope. Feature/model unavailability before consumption retains `retry_action: none`. Replay and postdispatch uncertainty always use `do_not_resubmit`, which overrides every predispatch action. The response may also expose `X-MacProvider-Relay-Blind-Retry-Action` for that predispatch phase.

Requested privacy mode is exactly `none` or `relay_blind_required`. Effective outcome is exactly `plaintext`, `provider_leg_encrypted`, `relay_blind_satisfied`, or `relay_blind_unavailable`. `relay_blind_satisfied` is recorded only after the provider authenticates, decrypts, validates the body, and the coordinator accepts the bound validation evidence. Unknown execution is never satisfied. Buyer surfaces carry requested/effective outcome, the exact scope string, settlement labels, and `retry_action`: `new_reservation_and_envelope` for retryable predispatch failure, `do_not_resubmit` for replay or postdispatch uncertainty/commit, and `none` for success. Non-stream JSON uses `usage.macprovider`; bounded JSON errors use `error.macprovider`; SSE usage, terminal, and error events use `macprovider`. Privacy metadata headers carry the same requested/effective outcome. A disconnected buyer cannot receive a cancellation event, but durable audit and settlement retain the truthful terminal state.

### SPEC-041-R007 - Errors, retry, and downgrade resistance

All errors use SPEC-006-compatible envelopes and bounded `macprovider` metadata.

| Code | HTTP | Retryable | Retry action |
|---|---:|---:|---|
| `relay_blind_disabled` | 503 | no | `none` |
| `relay_blind_required_unavailable` | 503 | no | `none` |
| `relay_blind_key_expired` | 503 | yes | `new_reservation_and_envelope` |
| `relay_blind_envelope_invalid` | 400 | no | `none` |
| `relay_blind_route_reservation_invalid` | 400 | no | `none` |
| `relay_blind_endpoint_unsupported` | 400 | no | `none` |
| `relay_blind_replay` | 409 | no | `do_not_resubmit` |
| `relay_blind_metadata_rate_limited` | 429 | yes | `new_reservation_and_envelope` |
| `relay_blind_downgrade_rejected` | 400 | no | `none` |
| `relay_blind_decrypt_failed` | 502 | yes | `new_reservation_and_envelope` |
| `relay_blind_ciphertext_invalid` | 400 | no | `none` |
| `relay_blind_committed_failed` | 500 | no | `do_not_resubmit` |
| `relay_blind_provider_unsupported` | 503 | yes | `new_reservation_and_envelope` |

The R004 capability-routing refusal uses the SPEC-019 code `json_schema_non_strict_unsupported` (400, not retryable, `none`). It is not a relay-blind code and is not added to this table.

Required mode fails closed before quota when unavailable. No generic 503 helper may replay a reservation, consume call, dispatch call, or ciphertext. A retryable result authorizes only a wholly new reservation, ephemeral key, nonce, request identifier, and envelope. Replay classification takes precedence over rate/capacity classification. Any `relay-blind-request-*` namespace is relay-shaped and can never enter plaintext parsing. Any mode other than `required`, provider/key substitution, HTTP fallback, cross-provider failover, altered model/caps, or plaintext conversion is `relay_blind_downgrade_rejected`.

Both gateway and coordinator MUST implement the same emitted-code inventory, HTTP/retry map, retry action, and completeness guard. Persisted request facts determine recovered terminal classification.

### SPEC-041-R008 - Staging, evidence, and promotion gate

Implementation follows five default-off stages:

1. provider identity/key framing, authenticated advertisement, rotation, revocation, pin workflow, and shared public test vectors;
2. closed reservation/consume APIs, durable state, gateway replay, wallet/API authentication, and reference buyer encryption;
3. typed opaque dispatch, provider journal, decryption, validation, and at-most-once execution;
4. ordinary settlement, positive receipt/reward exclusion, and truthful JSON/header/SSE disclosure;
5. real buyer -> gateway -> coordinator -> Swift provider nonstream/stream success, cancellation, partial output, loss, timeout, and restart recovery.

No stage may enable buyer success before all preceding stages and their fail-closed checks work. Disabling any component rejects required requests before quota and leaves plaintext, wallet, demo, SPEC-008, receipt, and ordinary pool behavior unchanged.

Configuration MUST retain positive bounds for replay retention, timestamp skew, route-reservation TTL, key-cache freshness, maximum encrypted bytes, metadata admission rate, replay rows, and replay bytes. Enabled configuration rejects nonpositive/impossible bounds, unsupported algorithms, or disclosure that lacks fresh provider evidence. Disabled fields do not break plaintext startup, but disabled relay-shaped requests still use safe freshness/replay defaults so configuration cycling cannot revive old material.

Promotion requires shared Go/Swift vectors; focused state, framing, tamper, low-order X25519, pin, replay, crash-injection, accounting, streaming, and mixed-version tests; broad module build/test/vet gates; successful signed isolated-provider journeys for success and required-unavailable; and independent code, security, architecture, adversarial-verifier, and product-design reviews with zero Critical, High, or Medium findings. Hardware proof and production activation evidence are separate dependencies. Until those exist, this SPEC remains `draft`, `pending-reconciliation`, and `not-deployed`, and CONFORMANCE requirements remain pending.

## 5. Operator custody runbook requirement

The normative operator procedure is [Relay-blind pilot key and pin custody](../docs/runbooks/relay-blind-pilot-key-custody.md). It covers initial creation, provider-ID binding, public pin distribution, planned rotation, emergency revocation, custody loss, local restore, and reservation invalidation. Private Ed25519 and X25519 material, journal output, and helper output MUST stay outside repository roots/worktrees in operator-selected 0700 directories with 0600 files. Documentation and tooling MUST never print private bytes. Recovery verifies identity through the public fingerprint and independently configured provider binding; it does not silently create a new trust root.

## 6. Evidence

Local implementation and verification evidence is recorded in [the pilot audit](../audits/privacy-pool-v01-implementation.md). No promotion evidence is attached. Existing admission-only implementation references remain historical partial work and do not satisfy this full pilot profile.

## 7. Changelog and history

- 0.6.1 - Issue #1985. §1, §2, and R004: a SPEC-049 privacy-class request may carry an authorized Trusted Pool selection under SPEC-049-R032; the reservation binds the pool, manifest version and digest, and generation, and the AAD binds that reservation through `provider_binding`. The envelope, AAD, and reservation request schemas are unchanged. Plain relay-blind stays global-pool only.
- 0.6.0 - Issue #2006. R003: optional, closed `requires` envelope member (only `json_schema_non_strict`), appended to the AAD after `algorithm` when present, so stripping or forging it fails provider AEAD; absent, the AAD is unchanged. R004: the reservation request accepts the same member and the reservation row records it; the coordinator routes a declared requirement only to provider CLIs at or above both the SPEC-019 §1a floor and the first CLI with the R003 parser, returns HTTP 400 `json_schema_non_strict_unsupported` when none serves the model, and at consume burns a reservation whose envelope declaration differs or whose provider cannot serve it; the gateway rejects a malformed member before replay admission. R005: a provider rejects a decrypted request that needs an undeclared capability with `relay_blind_ciphertext_invalid`. §1: the declared requirement is visible to the gateway and coordinator. R007: the 400 is a SPEC-019 code, not a relay-blind code.
- 0.5.0 - Issue #1749, SPEC-049 v0.2.0 automatic enrollment. R002: for privacy-class key records only, a SPEC-049-R025 durable enrollment binds the identity key to the authenticated provider ID like an operator pin, and the buyer pin may come from the SPEC-049-R028 operator-signed identity directory; network discovery is permitted only through that signed directory. §2 admits the `privacy_enrollment` claim. Plain relay-blind key records, the pin schema, envelopes, reservations, and errors are unchanged. Status remains draft, pending-reconciliation, and not-deployed.
- 0.4.0 - Issue #1851. R006: under SPEC-022 `enforce`, relay-blind work operates only through SPEC-022 relay-blind coverage (R-14, `relay-blind-settlement-v1`, `relay_blind_settled`) instead of only under `observe`; the exclusion list is unchanged. R005: the opaque path commits an R-14 relay-blind snapshot rather than a plaintext one, attaches `relay_blind_settlement` metadata rather than v0.4 `settlement`, and the receipt joins the persisted validated and terminal evidence; a receipt withheld before a pinned model handle with validated usage exists is missing evidence. §1 states that the basis-labelled envelope binding is not a prompt hash. No envelope, key-record, reservation, or error-inventory change. Status remains draft, pending-reconciliation, and not-deployed.
- 0.3.0 - Admitted the SPEC-049 operator-constrained privacy-class additions to the R002/R004/R005 closed schemas, only when privacy class is requested; SPEC-049 owns them. No other SPEC-041 obligation changes. Status remains draft, pending-reconciliation, and not-deployed.
- 0.2.0 - Reconciled the complete default-off global-pool pilot: dedicated operator-pinned Ed25519 identity and buyer pin; exact key/envelope framing; opaque buyer binding; reservation/consume state; typed opaque provider wire and journal; observe-mode settlement with receipt/reward exclusion; truthful per-request disclosure; and five-stage implementation/recovery gate. Status remains draft, pending-reconciliation, and not-deployed.
- 0.1.0 - Initial relay-blind request encryption draft and admission-only gateway slice. That slice remains historical partial implementation and is superseded as an implementation plan by the v0.2.0 five-stage build plan.


- 0.7.0 - Related: #2157. Privacy-class Responses and Messages carry original request bytes through the relays and convert in process at the provider. Endpoint family remains bound in AAD, signed key scope, durable reservation and route. Chat-only records retain their existing framing; plain relay-blind new-family requests remain unsupported. No production or conformance promotion.
- 0.8.0 - Related: #2552. R001: relay-blind support defaults on in gateway, coordinator, and provider runtime as the transport substrate for SPEC-049; plain SPEC-041 without the SPEC-049 privacy-class marker is retired as a buyer-selectable mode once SPEC-049 is enabled (clears M1/M3). R003: encrypted request payloads are padded to power-of-two buckets (minimum 256 bytes) so `encrypted_request_bytes` and ciphertext size do not leak exact plaintext length (H1); inner bodies support multimodal images and all `tool_choice` values. No conformance promotion.
