# Using MacProvider with the OpenAI SDK

MacProvider speaks OpenAI-compatible `/v1/chat/completions`. If you have `openai-python` or `openai-node` installed you already have a MacProvider client — set the `base_url`, use your MacProvider API key, done. This page collects the copy-pasteable patterns for every buyer-facing surface: tool calling, structured output, streaming, sticky-conversation prefix caching, provider pinning, and signed-receipt verification.

There is no `macprovider` SDK. The OpenAI SDK IS the MacProvider SDK. That is deliberate — every agent framework already targets `openai`, and a wrapper would just add friction. When you need something the OpenAI SDK doesn't cover directly (a MacProvider-specific header, a receipt), it's a one-liner on the client or a call to the [`macprovider-verify`](../phase7-verify/README.md) CLI. This page is that reference.

## Base setup

```python
from openai import OpenAI

client = OpenAI(
    base_url="https://api.malibu.tech/v1",
    api_key="<your-macprovider-api-key>",
)
```

TypeScript / JavaScript:

```typescript
import OpenAI from "openai";

const client = new OpenAI({
  baseURL: "https://api.malibu.tech/v1",
  apiKey: process.env.MACPROVIDER_API_KEY,
});
```

Get an API key: [api.malibu.tech/auth/github/start](https://api.malibu.tech/auth/github/start)

## Basic completion

```python
resp = client.chat.completions.create(
    model="mlx-community/Qwen2.5-7B-Instruct-4bit",
    messages=[{"role": "user", "content": "Hello, world"}],
)
print(resp.choices[0].message.content)
```

Any MLX chat model in the pool works. Available models: `client.models.list()` or `curl https://api.malibu.tech/v1/models`.

Text-only structured content is accepted for `system` and `user` messages too.
Frameworks that emit `content=[{"type":"text","text":"Hello"}]` for those roles
are normalized to plain text before provider dispatch. Multimodal parts such as
`image_url` are not supported in v1 and return `unsupported_content_shape`.

## Streaming

```python
stream = client.chat.completions.create(
    model="mlx-community/Qwen2.5-7B-Instruct-4bit",
    messages=[{"role": "user", "content": "Explain WebSocket ping/pong in one sentence."}],
    stream=True,
)
for chunk in stream:
    delta = chunk.choices[0].delta.content or ""
    print(delta, end="", flush=True)
```

Server-Sent Events, OpenAI-compatible chunks. No MacProvider-specific handling needed.

## Tool calling

MacProvider ships OpenAI-shape `tools` + `tool_choice` per [SPEC-018](../specs/SPEC-018-agentic-tool-calling.md). Multi-turn tool loops, streamed tool-call deltas, and `tool_call_id` back-references all work.

```python
resp = client.chat.completions.create(
    model="mlx-community/Qwen2.5-7B-Instruct-4bit",
    messages=[{"role": "user", "content": "What's the weather in Vilnius?"}],
    tools=[
        {
            "type": "function",
            "function": {
                "name": "get_weather",
                "description": "Get the current weather for a city",
                "parameters": {
                    "type": "object",
                    "properties": {"city": {"type": "string"}},
                    "required": ["city"],
                },
            },
        }
    ],
)

for call in resp.choices[0].message.tool_calls or []:
    print(call.function.name, call.function.arguments)  # arguments is a JSON string
```

For a required call, set `tool_choice="required"` and an explicit
`max_tokens` budget from 1 through 16,384 (for example, `max_tokens=1024`).
To select one function, pass both
`tool_choice={"type":"function","function":{"name":"get_weather"}}` and
`max_tokens=1024`.
These modes require the exact native Qwen3.6 model/runtime and the strict
parameter-schema subset described in [Tool-selection support](tool-selection.md).
For that example, add `"additionalProperties": False` to the parameter object;
every declared property must be required. The ordinary `auto` example above
preserves its existing behavior.

`GET /v1/status` exposes `tool_choice_modes` per model. A mode is available
only through providers advertising the corresponding loaded model/runtime
capability; a model family or OpenAI-compatible loopback does not establish
support. Unsupported requests fail explicitly. Guaranteed streaming holds
back all generated content and calls until validation succeeds, so it does
not provide incremental argument fragments. These explicit-mode guarantees
apply to cleartext requests and provider-local native HTTP; relay-blind
encrypted envelopes do not negotiate them.

A complete multi-turn tool demo lives at [`examples/tool_calling_demo.py`](../examples/tool_calling_demo.py).

**Note.** `function.arguments` is a JSON-encoded STRING per OpenAI's wire shape — `json.loads(call.function.arguments)` to get a dict. Both Qwen 2.5 and Llama 3.3 chat templates render `tools` natively.

## Structured output (JSON schema)

Grammar-constrained sampling via [SPEC-019](../specs/SPEC-019-structured-output.md). Works in both streaming and non-streaming.

```python
resp = client.chat.completions.create(
    model="mlx-community/Qwen2.5-7B-Instruct-4bit",
    messages=[
        {"role": "system", "content": "Extract contact info as JSON."},
        {"role": "user", "content": "Call John at 555-0100, john@example.com"},
    ],
    response_format={
        "type": "json_schema",
        "json_schema": {
            "name": "contact",
            "schema": {
                "type": "object",
                "properties": {
                    "name": {"type": "string"},
                    "phone": {"type": "string"},
                    "email": {"type": "string"},
                },
                "required": ["name", "phone", "email"],
            },
            "strict": True,
        },
    },
)

import json
contact = json.loads(resp.choices[0].message.content)
```

The response `content` is a JSON string that matches the schema. `strict: true` guarantees schema conformance via constrained decoding.

## Sticky conversations (prefix-cache reuse)

Multi-turn conversations get routed to the same provider via a buyer-supplied opaque tag on the `X-MacProvider-Conversation` header. When the sticky provider serves turn N+1, its warm KV-cache is reused for the shared prefix and the request is billed at a discounted `prompt_cache_hit_rate_per_mtok` for the cached tokens ([SPEC-004](../specs/SPEC-004-smart-router.md) sticky routing + [SPEC-024](../specs/SPEC-024-prefix-cache-billing.md) billing).

```python
conversation_id = "thread-42"  # any opaque string stable across turns

client_sticky = OpenAI(
    base_url="https://api.malibu.tech/v1",
    api_key="<your-macprovider-api-key>",
    default_headers={"X-MacProvider-Conversation": conversation_id},
)

# Turn 1: cold prefix, provider caches it
resp1 = client_sticky.chat.completions.create(
    model="mlx-community/Qwen2.5-7B-Instruct-4bit",
    messages=[
        {"role": "system", "content": "You are a code review assistant."},
        {"role": "user", "content": "Explain the SOLID principles."},
    ],
)

# Turn 2: same conversation_id -> same provider, warm KV-cache reused
resp2 = client_sticky.chat.completions.create(
    model="mlx-community/Qwen2.5-7B-Instruct-4bit",
    messages=[
        {"role": "system", "content": "You are a code review assistant."},
        {"role": "user", "content": "Explain the SOLID principles."},
        {"role": "assistant", "content": resp1.choices[0].message.content},
        {"role": "user", "content": "Which one is most often violated in practice?"},
    ],
)

# Observe the cache hit
print(resp2.usage.model_dump())
# {"prompt_tokens": 1500, "completion_tokens": 300, "total_tokens": 1800, "cached_prompt_tokens": 1200}
```

- The tag is opaque and buyer-chosen. Use a stable per-thread identifier.
- Gateway HMACs the tag with your `account_id` before forwarding — one buyer's `thread-42` never collides with another buyer's `thread-42`.
- If the sticky provider is unavailable (disconnected, thermally throttled per Cluster D, admission-full), the request falls through to normal routing and `cached_prompt_tokens` will be `0`.
- Legacy providers that don't report cache hits emit `cached_prompt_tokens: 0` — safe to consume unconditionally.

## Pinning to a specific provider

Route every request in a session to a specific provider via `X-MacProvider-Pin-Provider`. Useful for reproducibility, debugging, or when you're contracting a specific Mac.

```python
client_pinned = OpenAI(
    base_url="https://api.malibu.tech/v1",
    api_key="<your-macprovider-api-key>",
    default_headers={"X-MacProvider-Pin-Provider": "provider-air5"},
)
```

If the pinned provider is offline the request returns `503 no_provider_available` rather than routing to a substitute — pinning is strict.

`X-MacProvider-Pin-Provider` and `X-MacProvider-Conversation` compose: pinning trumps sticky. If you pin, sticky becomes redundant.

## Which provider served this request?

You cannot tell, by design. Responses carry no provider identity headers: the gateway removes `X-Provider-Id`, `X-MacProvider-Provider`, and similar from every buyer response. A signed receipt, where present, includes the provider's receipt public key so you can verify it. Use `X-Request-ID` to correlate a request with support or its receipt.

## Signed inference receipts

Every response carries an ed25519-signed receipt in the `X-MacProvider-Receipt` response header. The receipt binds the canonical prompt hash, output hash, provider public key, catalog-resolved model hash, and timestamp per [SPEC-015 v0.3](../specs/SPEC-015-receipts.md). You can verify offline that a provider signing key signed that tuple, without trusting the gateway for receipt verification. The receipt does not prove model honesty, hardware attestation, or detection of a provider falsifying its own model-hash measurement.

Capture the receipt at request time:

```python
raw = client.chat.completions.with_raw_response.create(
    model="mlx-community/Qwen2.5-7B-Instruct-4bit",
    messages=[{"role": "user", "content": "Hello"}],
)
resp = raw.parse()
receipt = raw.headers.get("X-MacProvider-Receipt")
```

Verify offline with the [`macprovider-verify`](../phase7-verify/README.md) CLI:

```bash
macprovider-verify \
  --receipt "$RECEIPT" \
  --request-body "$REQUEST_JSON" \
  --response-body "$RESPONSE_JSON"
# Exit code 0 = valid, non-zero = invalid/inconclusive
```

Install `macprovider-verify` per the [phase7-verify README](../phase7-verify/README.md). Pure Go, no runtime dependencies, cross-platform.

**When to verify:** most buyers verify post-hoc for audit trails rather than on every request (per-request verification adds a round-trip). Batch a day's receipts, run `macprovider-verify` in a nightly job, keep the verified receipts for dispute resolution.

## Full working example

Put the pieces together:

```python
import json
from openai import OpenAI

client = OpenAI(
    base_url="https://api.malibu.tech/v1",
    api_key="<your-macprovider-api-key>",
    default_headers={"X-MacProvider-Conversation": "session-2026-07-02-a"},
)

raw = client.chat.completions.with_raw_response.create(
    model="mlx-community/Qwen2.5-7B-Instruct-4bit",
    messages=[
        {"role": "system", "content": "You are a helpful assistant."},
        {"role": "user", "content": "Give me one interesting fact about Apple Silicon."},
    ],
    response_format={
        "type": "json_schema",
        "json_schema": {
            "name": "fact",
            "schema": {
                "type": "object",
                "properties": {"fact": {"type": "string"}, "source": {"type": "string"}},
                "required": ["fact", "source"],
            },
            "strict": True,
        },
    },
)
resp = raw.parse()

print("cached toks:", resp.usage.cached_prompt_tokens if hasattr(resp.usage, "cached_prompt_tokens") else 0)
print("receipt:    ", raw.headers.get("X-MacProvider-Receipt")[:60], "...")
print("payload:    ", json.loads(resp.choices[0].message.content))
```

## Choosing an inference engine

Trusted Pool routes can be served by more than one inference engine. Name one with `X-MacProvider-Engine-Select`:

| Value | Engine | Response `X-MacProvider-Engine` | Where it can serve |
|---|---|---|---|
| `native` | Malibu's native MLX engine | `mlx_cache` | Every route |
| `llamacpp` | llama.cpp `llama-server` | `llamacpp_loopback` | A Trusted Pool whose signed policy allows it |
| `lmstudio` | LM Studio (app server or headless `llmster`) | `lmstudio_loopback` | A Trusted Pool whose signed policy allows it |
| `mlxlm` | `mlx_lm.server` | `mlxlm_loopback` | A Trusted Pool whose signed policy allows it |
| `ollama` | Ollama | `ollama_loopback` | A Trusted Pool whose signed policy allows it |
| `omlx` | oMLX | `omlx_loopback` | A Trusted Pool whose signed policy allows it |
| `tensorfold` | TensorFold | `tensorfold_loopback` | A Trusted Pool whose signed policy allows it |
| `vllm` | vLLM | `vllm_loopback` | A Trusted Pool whose signed policy allows it |

Every engine except `native` is an external engine that a pool operator runs on its own machines. External engines serve buyers only inside a Trusted Pool: the global network (no `X-MacProvider-Pool-Select`) is always served by the native engine.

```python
client_llama = OpenAI(
    base_url="https://api.malibu.tech/v1",
    api_key="<your-macprovider-api-key>",
    default_headers={
        "X-MacProvider-Pool-Select": "<pool-id>",
        "X-MacProvider-Engine-Select": "llamacpp",
    },
)
```

```bash
curl -sS https://api.malibu.tech/v1/chat/completions \
  -H "Authorization: Bearer $MACPROVIDER_API_KEY" \
  -H "Content-Type: application/json" \
  -H "X-MacProvider-Pool-Select: <pool-id>" \
  -H "X-MacProvider-Engine-Select: lmstudio" \
  -D - -o /dev/null \
  -d '{"model":"<model-id>","messages":[{"role":"user","content":"hi"}]}' | grep -i x-macprovider-engine
```

- **No header:** any engine the route allows. On a pool route that can be any engine the pool's policy allows; the global network serves native only.
- **Exact match:** a request that names an engine is served by that engine or refused. It is never quietly served by another engine, and a pool request is never moved to another pool or to the global network to find one.
- **Errors.** Both are permanent for the same request (`retryable: false`); change the request instead of retrying it.
  - `400 invalid_engine_selection`: the value is not one of the six above (matching is exact and case-sensitive), or the request carries two different values.
  - `503 engine_unavailable`: an external engine without a Trusted Pool; a pool whose signed policy does not allow that engine; or no provider in the pool runs that engine for your model right now. A pool you are not authorized for still answers the generic `pool_unavailable` first, so this error never reveals anything about a pool you cannot use.
- **Disclosure:** every response names the engine that served it in `X-MacProvider-Engine` (third column above). This is the engine the provider declared and the coordinator recorded, not an attestation of the process running on the Mac: the pool operator is trusted for that, under the pool's signed policy. For a pool request served by an external engine, the settlement record stores the same value with the served model file's identity.
- **Billing on an external engine.** Usage on an external engine is the pool operator's own reported usage, signed in its receipt and bounded by the same ceilings as native usage. If you disconnect mid-stream you are billed for what reached you (prompt plus the delivered completion tokens), as on native; when an engine cannot state that count for the delivered part, the partial stream is not billed at all.

**Engines differ.** On a Mac Studio (M3 Ultra) serving Qwen3.6 27B, llama-server (Q4_K_M) reached 0.80x, 0.85x, and 0.70x of native throughput at 1, 4, and 8 concurrent requests. Under bursts it had a shorter time to first token than native serial decoding, because it interleaves requests. Quality follows the quantization: wikitext-2 perplexity 6.618 for Q4_K_M against 6.747 for native MLX 4-bit. The full numbers and method are in the [M0 benchmark evidence](runbooks/runtime-agnostic-m0-benchmark-evidence-2026-09-24.md). The GGUF engines (llama.cpp, LM Studio, Ollama) serve the GGUF quantization of a model; the MLX engines (native, mlx_lm.server, oMLX) serve its MLX snapshot. **Pricing does not depend on the engine:** a request is priced by its model.

### Pool-only models

A pool can also offer models that are not in the global catalog. They are signed
into the pool's policy by the pool's creator and are only reachable inside that
pool. Their `model` id is `pool/<pool-id>/<slug>`:

```bash
curl -sS -D - https://api.malibu.tech/v1/chat/completions \
  -H "Authorization: Bearer $MALIBU_API_KEY" -H 'Content-Type: application/json' \
  -H "X-MacProvider-Pool-Select: <pool-id>" -H 'X-MacProvider-Engine-Select: ollama' \
  -d '{"model":"pool/<pool-id>/<slug>","messages":[{"role":"user","content":"hi"}]}'
```

- **Only inside the pool.** Without `X-MacProvider-Pool-Select` (or with another
  pool's id) the model does not exist for you: `404 model_not_found`. It never
  appears in the global `/v1/models` list. To see a pool's own models, call
  `GET /v1/models` with `X-MacProvider-Pool-Select: <pool-id>`.
- **Price.** A pool-only model is priced at the per-model rates the pool creator
  signed into the pool's policy (prompt, cached prompt, completion per million
  tokens), inside the bounds the network sets, under the same formula and
  platform fee as every other request. Engine choice still does not change the
  price; the model does.
- **Disclosure.** Responses carry `X-MacProvider-Model-Disclosure:
  pool_attested_unverified` and `X-MacProvider-Pool-Manifest-Core-Digest`
  (the digest of the signed pool policy that authorized the route). The model's
  identity is attested by the pool creator, not verified by the network.

Running a pool yourself and want to serve it with your own engine? See [Serving a Trusted Pool with your own engine](runbooks/trusted-pool-external-engines.md).

## Privacy mode

State the privacy boundary a request needs with `X-MacProvider-Privacy-Mode`. It selects an existing path; it adds no new protection.

| Value | What you get | Refused when |
|---|---|---|
| `pool` (default) | Normal network routing. The serving provider and the network relays can read the request and the response. | Never. |
| `relay_blind_required` | The relay-blind encrypted request path: relays cannot read the content, the serving provider's runtime still reads it. | The body is plaintext, or the request selects a Trusted Pool. |
| `owned_provider` | Only members of the Trusted Pool you select with `X-MacProvider-Pool-Select` serve the request; it never spills to the network. | No pool is selected. |

- **Errors** are permanent for the same request (`retryable: false`): `400 invalid_privacy_mode` for any other value or for more than one value, and `400 privacy_mode_unsatisfied` when the request cannot meet the mode. A refused request is never served under a weaker mode.
- **Disclosure.** Every response names the mode it was served under in `X-MacProvider-Privacy-Mode` and states it in `X-MacProvider-Privacy-Mode-Disclosure`. A request that selects a Trusted Pool is reported as `owned_provider` even when you did not ask for it.
- No mode hides content from the provider runtime that serves it, and none is hardware isolation or attestation. The privacy class has its own, more detailed disclosure in the response usage.

## Why was this provider chosen?

Every network-routed response carries `X-MacProvider-Route-Trace`, for example:

```
X-MacProvider-Route-Trace: v=1; phase=interactive; basis=measured; evidence=fresh; engine=native_mtp; latency=low
```

- `phase`: how the network read your request: `interactive` (streamed), `long_input` (a long prompt with a short answer), or `throughput` (not streamed).
- `basis`: `measured` (chosen from the network's own timings of recent traffic), `explore` (a provider still being measured), `fallback` (not enough recent timings, so the network used its standard order), or `pinned` (you pinned the provider).
- `evidence`: whether recent measurements of the chosen provider exist (`fresh` or `none`).
- `engine`: the serving engine family the provider reports (`general_mlx`, `continuous_batching`, `native_mtp`, or `unknown`).
- `latency`: the expected time to first token from those measurements (`low` under 0.5 s, `medium` under 2 s, `high`, or `unknown`).

The trace explains the routing choice. It never names the provider, and it is not a performance guarantee.

## Header reference

| Header | Direction | Purpose | Ref |
|---|---|---|---|
| `X-MacProvider-Conversation` | Request | Sticky-affinity tag for prefix-cache reuse | SPEC-004, SPEC-024 |
| `X-MacProvider-Pin-Provider` | Request | Strict-pin to specific provider | SPEC-004 |
| `X-MacProvider-Pool-Select` | Request | Route the request inside a Trusted Pool you are authorized for | SPEC-042 |
| `X-MacProvider-Privacy-Mode` | Request and response | Privacy boundary: `pool`, `relay_blind_required`, `owned_provider`; the response names the mode served | SPEC-006-R019 |
| `X-MacProvider-Privacy-Mode-Disclosure` | Response | Fixed plain statement of what the served mode protects | SPEC-006-R019 |
| `X-MacProvider-Route-Trace` | Response | Why the provider was chosen, in classes only | SPEC-002-R007, SPEC-006-R020 |
| `X-MacProvider-Engine-Select` | Request | Choose the inference engine (`native`, `llamacpp`, `lmstudio`, `mlxlm`, `ollama`, `omlx`, `tensorfold`, `vllm`) | SPEC-006-R016, SPEC-042-R014 |
| `X-MacProvider-Engine` | Response | Engine that served this (`mlx_cache`, `llamacpp_loopback`, `lmstudio_loopback`, `mlxlm_loopback`, `ollama_loopback`, `omlx_loopback`, `tensorfold_loopback`, `vllm_loopback`) | SPEC-006-R016 |
| `X-MacProvider-Model-Disclosure` | Response | `pool_attested_unverified` on a pool-only model route | SPEC-006-R018 |
| `X-MacProvider-Pool-Manifest-Core-Digest` | Response | Digest of the signed pool policy that authorized a pool-only model route | SPEC-006-R018 |
| `X-MacProvider-Receipt` | Response | ed25519-signed inference receipt | SPEC-015 v0.3 |

## Usage object reference

MacProvider's `usage` extends OpenAI's shape with one field:

```json
{
  "prompt_tokens": 1500,
  "completion_tokens": 300,
  "total_tokens": 1800,
  "cached_prompt_tokens": 1200
}
```

`cached_prompt_tokens` is always present, `0` when there was no cache reuse (non-sticky route, cold sticky provider, or pre-SPEC-024 provider). See [SPEC-024](../specs/SPEC-024-prefix-cache-billing.md) for the billing formula.

## Framework compatibility

Any framework built on `openai-python` or `openai-node` works out of the box. Tested surfaces:

- **LangChain.** `ChatOpenAI(base_url=..., api_key=...)` — full compatibility including tool calling and structured output.
- **LlamaIndex.** `OpenAI(base_url=..., api_key=...)` — same story.
- **Instructor.** Structured output via `response_format` works; Instructor's `patch()` layer sees MacProvider as plain OpenAI.
- **Aider.** Point `OPENAI_API_BASE` at `https://api.malibu.tech/v1`; existing config keys work.
- **Cline / Continue.** Per [SPEC-018 v0.2.4](../specs/SPEC-018-agentic-tool-calling.md) MacProvider is a Cline drop-in target — set the OpenAI-compatible endpoint to `https://api.malibu.tech/v1`.

If you find a framework where the OpenAI SDK works but MacProvider doesn't, that's a wire-shape bug — file an issue with a minimal repro.

## What's NOT in the OpenAI SDK

Two things live outside the SDK because they don't fit its request/response shape:

1. **Receipt verification** — one-way offline check, better as a separate tool (`macprovider-verify`).
2. **Provider selection / autotune** — buyer-side (`malibu-cli models browse`, `malibu-cli autotune`) is separate from the API surface.

Everything else — routing, retries, billing, model catalog, model-hash verification, tool calling, structured output, streaming, sticky affinity, provider pinning — is transparent through the OpenAI SDK.
