# Getting started

Mac Provider exposes an OpenAI-compatible API at `https://api.malibu.tech/v1`.

1. Sign in with GitHub in the console at `https://malibu.tech/console`.
2. Copy your `mp_` key from the console's API keys page.
3. Use any OpenAI SDK with `base_url=https://api.malibu.tech/v1`.

## Quickstart code samples

### curl

```sh
curl https://api.malibu.tech/v1/chat/completions \
  -H 'Authorization: Bearer mp_your_key' \
  -H 'Content-Type: application/json' \
  -d '{"model":"mlx-community/Llama-3.2-3B-Instruct-4bit","messages":[{"role":"user","content":"Say hello"}],"max_tokens":64}'
```

### openai-python

```python
from openai import OpenAI

client = OpenAI(api_key="mp_your_key", base_url="https://api.malibu.tech/v1")
resp = client.chat.completions.create(
    model="mlx-community/Llama-3.2-3B-Instruct-4bit",
    messages=[{"role": "user", "content": "Say hello"}],
    max_tokens=64,
)
print(resp.choices[0].message.content)
```

### openai-node

```js
import OpenAI from "openai";

const client = new OpenAI({
  apiKey: "mp_your_key",
  baseURL: "https://api.malibu.tech/v1",
});
const resp = await client.chat.completions.create({
  model: "mlx-community/Llama-3.2-3B-Instruct-4bit",
  messages: [{ role: "user", content: "Say hello" }],
  max_tokens: 64,
});
console.log(resp.choices[0].message.content);
```

### openai-go

```go
client := openai.NewClient(
    option.WithAPIKey("mp_your_key"),
    option.WithBaseURL("https://api.malibu.tech/v1"),
)
completion, err := client.Chat.Completions.New(ctx, openai.ChatCompletionNewParams{
    Model: "mlx-community/Llama-3.2-3B-Instruct-4bit",
    Messages: []openai.ChatCompletionMessageParamUnion{
        openai.UserMessage("Say hello"),
    },
    MaxTokens: openai.Int(64),
})
```

## Models

Use `/v1/models` with bearer auth for the current model list. Model identity is provider-reported. `/v1/models` distinguishes provider-reported model IDs, catalog-known hash status, and settlement-enforced receipt matching. Settlement enforcement applies only to included paid entrypoints in enforce mode after a receipt matches the route-time catalog snapshot; excluded paths are legacy direct provider tunnels and the coordinator buyer listener that bypass the gateway paid ledger, unless those paths are separately disabled or migrated behind the gateway paid ledger. Mixed pools are not described as fully verified.

v0.4 settlement receipts verify the provider-reported request-start model hash against the route-time catalog snapshot. They do not detect a provider falsifying its own loaded-model hash measurement.

Settlement-integrity labels are receipt-bound for covered paid entrypoints while verified-model settlement is in enforce mode: a settlement-capable receipt must match the route-time catalog snapshot before buyer debit or provider settlement can finalize. In observe mode, this label is disclosure-only and does not change buyer debit or provider payout. Compute integrity is a sampled, overt distribution-drift gate with observe, warn-only, and enforce-mode logic; buyer-visible compute-integrity settlement effect remains unavailable until live policy activation, conformance reconciliation, and production verification explicitly make it available. Do not describe settlement-integrity labels as proof of honest computation, hardware integrity, binary integrity, private inference, or malicious-provider resistance.

The live pool has recently served:

| Model | Notes |
|---|---|
| `mlx-community/Llama-3.2-3B-Instruct-4bit` | Small, fast local MLX model |
| `mlx-community/Qwen2.5-7B-Instruct-4bit` | Larger local MLX model |

## API reference

Primary buyer endpoints:

| Method | Path | Auth |
|---|---|---|
| `POST` | `/v1/chat/completions` | Bearer API key or browser demo token |
| `POST` | `/v1/messages` | Bearer API key or `x-api-key`, when experimental Anthropic Messages compatibility is enabled |
| `POST` | `/v1/responses` | Bearer API key or browser demo token; available when the Responses compatibility flag is enabled |
| `GET` | `/v1/models` | Bearer API key or demo token |
| `GET` | `/v1/status` | Public |
| `GET` | `/v1/usage` | Bearer API key |
| `POST` | `/v1/feedback` | Bearer API key or demo token |

### Chat completions

`POST /v1/chat/completions` accepts OpenAI-compatible chat completion requests. Set `stream:true` for server-sent events or omit it for a single JSON response.

Text-only structured `messages[].content` arrays are accepted for `system` and
`user` messages and normalized to plain text before provider dispatch.
Multimodal parts such as `image_url` are not supported in v1 and return
`unsupported_content_shape`.

Covered paid settlement claims are limited to `POST /v1/chat/completions` and,
when enabled, the `/v1/messages` facade that translates through the same path.
Buyer cancel, gateway timeout, provider error, or upstream disconnect can
create a partial charge only when a settlement-capable receipt binds the
delivered output prefix and partial usage.

### Anthropic Messages compatibility

`POST /v1/messages` is an experimental, default-off compatibility facade for
Anthropic Messages clients. When enabled by the operator, supported text and
client-tool requests are translated into the existing
`POST /v1/chat/completions` path and Anthropic-shaped responses are translated
back to Message JSON or SSE events. Billing, quota, sticky routing,
cancellation, request IDs, and id-less retry replay are the same gateway path as
chat completions.

Supported request features are `model`, `system` text, `messages[]` text,
assistant `tool_use`, user `tool_result`, `tools[].input_schema`,
`max_tokens`, `stream`, `tool_choice`, `stop_sequences`, `temperature`, and
`top_p`. Unsupported Anthropic features such as image/document/file content,
server tools, beta headers, thinking, and `top_k` return Anthropic-shaped
errors before provider dispatch.

When the feature is enabled, settlement disclosures include both
`POST /v1/chat/completions` and `POST /v1/messages` as covered paid entrypoints.
When disabled, `/v1/messages` is not mounted.
Covered paid settlement claims are limited to `POST /v1/chat/completions`, plus `POST /v1/responses` when the Responses compatibility flag is enabled. Buyer cancel, gateway timeout, provider error, or upstream disconnect can create a partial charge only when a settlement-capable receipt binds the delivered output prefix and partial usage.

### Responses API

`POST /v1/responses` is a stateless OpenAI Responses compatibility facade over the same billed chat-completions pipeline. Send the full `input` on every request with `store:false`. Function tools and `text.format` structured output are translated into the chat pipeline. `include`, `reasoning` summary controls, and `parallel_tool_calls` are tolerated; unsupported hosted or unknown tools are dropped before provider dispatch. `previous_response_id`, `store:true`, `conversation`, `background:true`, non-disabled `truncation`, `response_format`, and multimodal input are not supported.

When the Responses compatibility flag is enabled, covered paid settlement claims include `POST /v1/responses` and `POST /v1/chat/completions`.

Excluded legacy direct provider tunnels and the coordinator buyer listener that bypass the gateway paid ledger are outside this gateway settlement claim unless those paths are separately disabled or migrated behind the gateway paid ledger.

Streaming failover is transparent only before response bytes are committed. After the first buyer-visible SSE event, a provider disconnect terminates the stream with `provider_disconnected` and the buyer may retry as a new request. That retry is a separate billable request with its own reservation and settlement; cross-request overlapping output is not deduplicated. Settlement remains limited to delivered, receipt-verified output prefixes and must not double-charge overlapping output if a future resume or failover protocol spans multiple provider attempts; verified here means receipt-bound under the provider-reported-hash caveat above.

### Models

`GET /v1/models` returns the current provider-reported model list plus `tier1_disclosure`. The disclosure separates provider-reported model IDs, catalog-known hash status, and settlement-enforced receipt matching.
`tier1_disclosure.version` identifies the Tier 1 trust-posture marker, not a complete disclosure schema version; sub-objects with independent compatibility requirements use their own schema/version fields.

Each model includes `compute_integrity`. Until live sanitized telemetry is wired into the buyer models surface, the status is explicitly `unavailable` with `live_telemetry_available: false` and `settlement_effect: not_evaluated`. Compute integrity is sampled/overt distribution-drift readiness telemetry; it is not proof of honest computation, hardware integrity, runtime binary integrity, private inference, or malicious-provider resistance.

### Pay as you go

Free daily tokens are used first. To keep going after them, add USDC on Base from a wallet, in the [console](https://malibu.tech/console/?view=balance) or with any x402 client. 1 USDC is 1 USD of usage at the listed prices, and you pay only for verified work.

- `POST /v1/balance/account` gives you an API key without signing in. Save it: it is the only way to its balance.
- `POST /v1/balance/topup?amount=5` answers 402 with x402 payment terms; send the same request again with the signed payment in `PAYMENT-SIGNATURE`.
- `GET /v1/balance` shows what is available, held by running requests, and spent.

A request holds its maximum cost until it is settled. `402 insufficient_balance` means the balance cannot cover that maximum: add funds or lower `max_tokens`. A balance cannot be withdrawn.

### Usage

`GET /v1/usage` returns account quota, key, model, rating summary, and `settlement_disclosure` fields for signed-in API-key users. `daily_tokens_reserved` can include pending verification reservations after a request completes; non-verified terminal outcomes release or refund that reservation.

Buyer receipt and status labels:

| Label | Meaning |
|---|---|
| `pending` | receipt verification is still incomplete and the reservation is not final usage |
| `verified` | a settlement-capable receipt matched the route-time catalog snapshot and can finalize buyer debit and provider settlement |
| `quarantined` | not charged because model-integrity or receipt verification failed; this is not labeled as buyer fault |
| `zero_settled` | not charged because no billable verified work was produced; this is not labeled as buyer fault |
| `relay_blind_settled` | charged under the relay-blind settlement lane: model identity is checked against the signed catalog exactly as for plaintext routing, and usage is provider-signed and capped by the buyer's declared bounds; never reported as verified |

Buyer receipt and status surfaces expose pending, verified, quarantined, zero_settled, and relay_blind_settled labels without raw prompts or raw outputs.

Settlement-integrity labels are receipt-bound for covered paid entrypoints while verified-model settlement is in enforce mode: a settlement-capable receipt must match the route-time catalog snapshot before buyer debit or provider settlement can finalize. In observe mode, this label is disclosure-only and does not change buyer debit or provider payout. Compute integrity is a sampled, overt distribution-drift gate with observe, warn-only, and enforce-mode logic; buyer-visible compute-integrity settlement effect remains unavailable until live policy activation, conformance reconciliation, and production verification explicitly make it available. Do not describe settlement-integrity labels as proof of honest computation, hardware integrity, binary integrity, private inference, or malicious-provider resistance.

### Feedback

`POST /v1/feedback` records a request rating for operator review.

## Quotas and limits

- Free accounts: 100,000 tokens/account/day.
- Request limit: 32768 tokens/request.
- Account concurrency: 2 concurrent requests/account.
- Demo mode: 1000 tokens/IP/day, 512 tokens/request, 10 sessions/IP/hour.

## Streaming vs non-streaming

Both streaming and non-streaming chat completions are supported. Request timeouts are deployment-configured and enforced by the gateway/coordinator path rather than promised as a fixed product SLA.

## Disclosures

### Opt-in privacy class

The Beta `operator_constrained_beta_v1` privacy class is enabled by default on the gateway and coordinator (fail-soft for ordinary requests, with optional account-level enforcement via `accounts.privacy_required`) for **chat completions only**. Buyers use `relay-blind-client`, `macprovider-cli consume` (both default to the privacy class on), or the `malibu-privacy-proxy` loopback sidecar for standard OpenAI-compatible SDKs. The gateway and coordinator cannot read request or response content; only enrolled providers with a freshly verified `code_bound_attested` posture reporting an approved, signed, hardened runtime (macOS 27+ `Malibu.app` Apple App Attest assertion after a kernel code-identity check) are eligible. Buyers verify the Apple App Attest CBOR certificate chain directly, resolve provider keys from an RFC 6962-style transparency log (`GET /v1/privacy-class/directory/log`) with an Ed25519 Signed Tree Head (STH), and can verify provider `code_cdhash` values against an offline-signed approved `cdhash` manifest (`privacy-approved-cdhashes-v1`, no expiry). Requests and responses use canonical padding (`MPD1` / `MPR1`) and 100 ms stream tick coalescing. The provider runtime still reads plaintext to run inference because Apple Silicon has no confidential-compute enclave for GPU inference. A request requiring the class fails rather than falling back to plaintext.

This is not provider-blind inference, confidential compute, a hardware enclave, or end-to-end encryption that excludes the provider. Metadata remains visible to relays, and there is no zero-data-retention guarantee. See [privacy and retention](/privacy) for runtime hardening, keyed content hashes, and residual risks (including root or kernel compromise, physical attacks, or a malicious signed release).

### Tier 1 disclosure (default mode)

1. **In default mode, buyer prompts and provider responses are plaintext to the gateway and the serving Mac.** Providers can technically observe prompts and outputs that route through their machine. This is acceptable for cooperative deployments where buyer and provider have an established trust relationship; it is NOT a private-inference guarantee.
2. **Default mode provides no hardware attestation or runtime integrity check on providers.** The coordinator admits providers based on `provider_id` match (pinned tier) or rate-limited provisional admission. Once admitted, the provider runtime is trusted to faithfully serve requests; this API does NOT cryptographically verify this.
3. **Model identity is provider-reported.** `/v1/models` distinguishes provider-reported model IDs, catalog-known hash status, and settlement-enforced receipt matching. Settlement enforcement applies only to included paid entrypoints in enforce mode after a receipt matches the route-time catalog snapshot; excluded paths are legacy direct provider tunnels and the coordinator buyer listener that bypass the gateway paid ledger, unless those paths are separately disabled or migrated behind the gateway paid ledger. Mixed pools are not described as fully verified.
4. v0.4 settlement receipts verify the provider-reported request-start model hash against the route-time catalog snapshot. They do not detect a provider falsifying its own loaded-model hash measurement.
5. Settlement-integrity labels are receipt-bound for covered paid entrypoints while verified-model settlement is in enforce mode: a settlement-capable receipt must match the route-time catalog snapshot before buyer debit or provider settlement can finalize. In observe mode, this label is disclosure-only and does not change buyer debit or provider payout. Compute integrity is a sampled, overt distribution-drift gate with observe, warn-only, and enforce-mode logic; buyer-visible compute-integrity settlement effect remains unavailable until live policy activation, conformance reconciliation, and production verification explicitly make it available. Do not describe settlement-integrity labels as proof of honest computation, hardware integrity, binary integrity, private inference, or malicious-provider resistance.
6. Observe mode may record receipt and model-hash diagnostics, but it cannot claim verified model integrity and it does not change buyer debit or provider payout. Enforce mode may settle only covered paid entrypoints listed in this disclosure whose settlement-capable receipt reaches verified finality; mixed pools are not described as fully verified.
7. Pending means quota or balance can remain reserved while receipt verification is incomplete. Non-verified terminal outcomes release or refund that reservation. A relay-blind request is charged only on relay_blind_settled; any other terminal outcome releases or refunds its reservation. pending: receipt verification is still incomplete and the reservation is not final usage. verified: a settlement-capable receipt matched the route-time catalog snapshot and can finalize buyer debit and provider settlement. quarantined: not charged because model-integrity or receipt verification failed; this is not labeled as buyer fault. zero_settled: not charged because no billable verified work was produced; this is not labeled as buyer fault. relay_blind_settled: charged under the relay-blind settlement lane. Model identity is checked against the signed catalog exactly as for plaintext routing, and usage is provider-signed and capped by the buyer's declared bounds. A relay-blind request is never reported as verified and never counted as verified work.
8. Buyer cancel, gateway timeout, provider error, or upstream disconnect can create a partial charge only when a settlement-capable receipt binds the delivered output prefix and partial usage. Streaming failover is transparent only before response bytes are committed. After the first buyer-visible SSE event, a provider disconnect terminates the stream with `provider_disconnected` and the buyer may retry as a new request. That retry is a separate billable request with its own reservation and settlement; cross-request overlapping output is not deduplicated. Settlement remains limited to delivered, receipt-verified output prefixes and must not double-charge overlapping output if a future resume or failover protocol spans multiple provider attempts; verified here means receipt-bound under the provider-reported-hash caveat above.
9. Buyer receipt and status surfaces expose pending, verified, quarantined, zero_settled, and relay_blind_settled labels without raw prompts or raw outputs.
10. **Default mode makes NO private-inference, hardware-attestation, runtime-binary-attestation, provider-private-prompt, untrusted-provider, malicious-output-prevention, or provider-falsified-model-measurement detection claims. The opt-in privacy class has the separate, limited protections described on /privacy.** Any buyer-facing language, including front-door copy, docs, error messages, API responses, marketing material, and this spec, MUST be consistent with these limitations.
11. Authenticated non-demo chat completions may let the serving Mac reuse an encrypted provider-local KV cache under an opaque HMAC conversation identifier. Reuse remains bounded by the conversation-cache TTL (12 hours by default); encrypted files are cleanup-bounded by the configured retention (12 hours by default) and cleanup does not extend reuse. Older provider versions may use up to 3 days for both. The identifier does not pin routing or reveal your account id to the provider. DELETE /v1/sticky durably revokes registered cache scopes; its response remains pending while a disconnected provider or coordinator restart delays provider acknowledgement. GET /v1/sticky reports whether acknowledgements remain pending without starting another revocation.

What this means for your prompts and outputs: default mode is for cooperative workloads where provider plaintext access is acceptable. The opt-in privacy class constrains ordinary operator access paths on a genuine approved signed runtime; it does not eliminate provider-runtime plaintext access or provide malicious-provider resistance.

Tier 2 roadmap: future.

## Status and reliability

Check `/v1/status` for current pool status, model availability, and aggregate provider capacity. Known limitations: provider availability can change as Macs sleep, wake, or disconnect from the network.

Found a bug? Contact the operator through the project channel where you received access.

## Errors

OpenAI-compatible endpoints use the OpenAI envelope shape:

```json
{
  "error": {
    "message": "Missing bearer token",
    "type": "authentication_error",
    "code": "missing_bearer_token"
  }
}
```

`POST /v1/messages` uses an Anthropic-shaped error envelope, with gateway
`code` and `retryable` metadata preserved:

```json
{
  "type": "error",
  "error": {
    "type": "invalid_request_error",
    "message": "Anthropic beta features are not supported",
    "code": "unsupported_content_shape",
    "retryable": false
  }
}
```

Common codes:

| Code | Meaning |
|---|---|
| `missing_bearer_token` | Add `Authorization: Bearer mp_...` |
| `invalid_demo_token` | Refresh the browser demo session |
| `quota_exhausted` | Daily or request quota is exhausted |
| `insufficient_balance` | The prepaid balance cannot cover the request |
| `unsupported_content_shape` | Use string content; `system` and `user` messages may also use text-only structured content arrays. Multimodal parts are not supported in v1 |
| `coordinator_unavailable` | The provider pool is temporarily unavailable |
| `not_found` | The requested route does not exist |
