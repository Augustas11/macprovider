# Privacy and retention

Mac Provider routes buyer prompts to volunteer Apple Silicon Macs. There are two modes:

## Default mode

Ordinary requests without the opt-in privacy class are **plaintext to the gateway and the serving Mac**. Providers can technically observe prompts and outputs that route through their machine. This mode has no private-inference guarantee.

## Router-only models

Router-only catalog models are dispatched through the gateway's outbound router adapter rather than a local Mac provider. Prompts and responses are plaintext to the gateway and the external router backend. External routers provide no hardware attestation and emit no signed provider settlement receipts (`receipt: "none"`, settled as `gateway_metered` from gateway-observed usage). The gateway strips caller `user` labels, sets `store: false`, sends an opaque per-credential rotating HMAC `prompt_cache_key`, and scrubs `usage.prompt_tokens_details.cached_tokens` to `0`.

## Opt-in privacy class

The Beta privacy class, `operator_constrained_beta_v1` (SPEC-049), is enabled by default on the gateway and coordinator (fail-soft for ordinary requests, with optional account-level enforcement via `accounts.privacy_required`) for **chat completions only**. Buyers use `relay-blind-client`, `macprovider-cli consume` (both default to the privacy class on), or the `malibu-privacy-proxy` loopback sidecar for standard OpenAI-compatible SDKs. Ordinary OpenAI-compatible clients connecting directly do not opt in automatically, and legacy request-only encryption (SPEC-041) is retired while the privacy class is enabled.

The client encrypts the request to the reserved provider, and the provider runtime encrypts its response to the client. The **gateway and coordinator cannot read request or response content**. Routing admits only enrolled providers whose freshly verified posture reports an approved, signed, hardened runtime. Requests and responses apply canonical padding (`MPD1` power-of-two request buckets with a 256 B minimum, `MPR1` 256 B response blocks) and 100 ms stream tick coalescing to reduce traffic-analysis leakage. A request that requires the class fails rather than silently falling back to plaintext.

The **provider runtime still reads plaintext to run inference**, because Apple Silicon has no confidential-compute enclave for GPU inference. On a genuine approved signed runtime, documented ordinary operator access paths are blocked or refused: debugger attach (`PT_DENY_ATTACH`), core dumps (`RLIMIT_CORE=0`), Mach crash reports (`EXC_MASK_CRASH` / `EXC_MASK_CORPSE_NOTIFY`), locked zeroed memory buffers (`mlock`/`munlock` + `memset_s`), redacted privacy stderr logs, bypassed provider KV disk and conversation caches, and refusal of plaintext proxy or subprocess hops. This is not provider-blind inference, confidential compute, a hardware enclave, or end-to-end encryption that excludes the provider.

Routing requires **`code_bound_attested`** assurance (a macOS 27+ `Malibu.app` Apple App Attest assertion after a kernel code-identity check); the older `device_bound_self_attested_beta` assurance is retired. Buyers verify the Apple App Attest CBOR certificate chain directly rather than trusting the coordinator alone. The online provider identity directory is backed by an RFC 6962-style transparency log (`GET /v1/privacy-class/directory/log`) with an Ed25519 Signed Tree Head (STH), and buyers can verify provider `code_cdhash` values against an offline-signed approved `cdhash` manifest (`privacy-approved-cdhashes-v1`, no expiry); static `operator_pin` and `provider_se_public_keys` overrides have been removed. Even with `code_bound_attested`, this does not protect against root or kernel compromise, physical attacks, or a malicious signed release, and does not prove that the provider did not retain plaintext.

Relays still see request metadata such as account, model, sizes, timing, token counts, and status. The privacy class does not provide zero data retention.

## Conversation cache

Privacy-class requests bypass provider disk and conversation caches. For ordinary requests:

Authenticated non-demo chat completions may let the serving Mac reuse an encrypted provider-local KV cache under an opaque HMAC conversation identifier. Reuse remains bounded by the conversation-cache TTL (12 hours by default); encrypted files are cleanup-bounded by the configured retention (12 hours by default) and cleanup does not extend reuse. Older provider versions may use up to 3 days for both. The identifier does not pin routing or reveal your account id to the provider. DELETE /v1/sticky durably revokes registered cache scopes; its response remains pending while a disconnected provider or coordinator restart delays provider acknowledgement. GET /v1/sticky reports whether acknowledgements remain pending without starting another revocation.

## Zero data retention

There is **no zero-data-retention (ZDR) guarantee**. The OpenRouter ingest document sets `compliance.zdr` to `false` because that is the honest answer.

Mac Provider does **not** claim:

- provider-blind inference or end-to-end encryption that excludes the provider
- hardware attestation of provider machines
- a US datacenter region such as `us-east-1`

## Training

Mac Provider does not train foundation models on buyer prompts.

## What we retain

Request metadata needed for routing, quota, settlement, and wholesale partner monthly statements is retained in coordinator `request_log` for 14 days by default, matching the shipped coordinator `storage.request_log_retention_days` configuration. Operators may only change that by changing the coordinator configuration. That metadata includes account identity, model id, token counts, timestamps, and settlement fields. Content hashes stored since December 2, 2026 (`prompt_hash`, `output_hash`, `body_sha256`, and `raw_body_hash`) use per-account keyed HMAC-SHA256 mixed with an out-of-database master key (`MACPROVIDER_CONTENT_HASH_MASTER_KEY`), preventing offline dictionary or rainbow-table probing of stored hashes. Before an account's rows leave, its successful requests are kept as per-day, per-model totals of requests and tokens, which wholesale partner monthly statements read; those totals carry no request ids, prompts, or outputs. Prompt and completion bodies are not stored as a training corpus.

## Contact

Questions about this page: see [docs](/docs).
