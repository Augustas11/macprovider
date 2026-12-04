# Running Harbor & Multi-Agent Swarms on Malibu

Malibu's OpenAI-compatible gateway (`https://api.malibu.tech/v1`) supports **swarm-aware prefix-affinity routing** and **fail-closed per-seat usage rollups**, making it a drop-in Apple Silicon inference backend for [harbor-framework/harbor](https://github.com/harbor-framework/harbor) (including PR #4299 `AgentSystem` swarms/legions) and [olamlabs/harbor-multiagent](https://github.com/olamlabs/harbor-multiagent).

## Why Swarms Benefit on Malibu

Multi-agent rollouts (`legion` Best-of-N, `swarm`, `pods`, and seat-based enterprise simulations) send concurrent turns that share the same system prompt, tool definitions, and repository context.

- **Shared-prefix co-routing:** Sending `X-Malibu-Swarm-Id` co-routes all seats requesting the same model onto the same warm continuous-batching provider (`SPEC-038`) instead of scattering them across cold Macs.
- **Prefix-cache billing (`SPEC-024`):** Co-located seats hit the provider's KV prefix cache, discounting cached prompt tokens (`prompt_cache_hit_credits_per_mtok`, targeting 25% of uncached prompt rate).
- **No false duplicate collapsing:** Sending `X-Malibu-Seat-Id` partitions Malibu's id-less retry deduplication per seat so concurrent `legion` candidates sending identical prompts never collide.

## Request Headers

Attach these headers on `/v1/chat/completions`, `/v1/responses`, or `/v1/messages`:

| Header | Required | Format | Behavior |
| --- | --- | --- | --- |
| `X-Malibu-Swarm-Id` | Yes (for swarm routing/rollup) | 1–64 ASCII `[A-Za-z0-9._-]` | Account-scoped swarm identifier. Co-routes seats of `(account, swarm, model)` to the same warm provider. |
| `X-Malibu-Seat-Id` | Optional (defaults to `default`) | 1–64 ASCII `[A-Za-z0-9._-]` | Seat/worker identifier for per-seat usage attribution and retry isolation. Requires `X-Malibu-Swarm-Id`. |

Invalid header values fail closed with HTTP `400`.

## Fail-Closed Usage Rollup (`GET /v1/swarms/{swarm_id}/usage`)

Query aggregate and per-seat token/cache accounting for your authenticated account:

```bash
curl -sS \
  -H "Authorization: Bearer $MALIBU_API_KEY" \
  "https://api.malibu.tech/v1/swarms/legion-run-001/usage"
```

Example response:

```json
{
  "swarm_id": "legion-run-001",
  "account_id": "acct_...",
  "requests": 8,
  "completed_requests": 8,
  "failed_requests": 0,
  "seat_count": 4,
  "prompt_tokens": 32000,
  "uncached_prompt_tokens": 9600,
  "cached_prompt_tokens": 22400,
  "completion_tokens": 4800,
  "total_tokens": 36800,
  "complete_total_tokens": 36800,
  "cache_hit_ratio": 0.7,
  "usage_complete": true,
  "seats": [
    {
      "seat_id": "cand-1",
      "requests": 2,
      "completed_requests": 2,
      "failed_requests": 0,
      "prompt_tokens": 8000,
      "uncached_prompt_tokens": 2400,
      "cached_prompt_tokens": 5600,
      "completion_tokens": 1200,
      "total_tokens": 9200,
      "complete_total_tokens": 9200,
      "cache_hit_ratio": 0.7,
      "usage_complete": true,
      "latency_ms": 8400,
      "models": ["qwen3-coder-30b-a3b-instruct"],
      "receipt_ids": ["rcpt_..."]
    }
  ]
}
```

**Fail-closed invariant:** If *any* request in the swarm fails, times out, or ends incomplete, `usage_complete` is `false` and `complete_total_tokens` is `null` (both on the affected seat and on the swarm total) so harnesses never report an understated total.

`latency_ms` is the seat's total request time. It is `null` when any of its requests has no recorded time.

## Spending Cap on Hosted Swarms

`POST /v1/swarm/completions` and `POST /v1/swarm/batch/completions` accept `max_total_usd_micro`, in millionths of a US dollar (`50000` is $0.05). It covers one call, or one whole batch, and works alongside `max_total_tokens`.

- A seat does not start if it could cost more than what is left. The response then has `budget_reached: true`.
- Seats run one at a time while a cap is set.
- Every model needs a price in `/v1/rate-card`. Pool models have none, so they are refused.
- Check that `GET /v1/swarms/available` lists `max_total_usd_micro` in `caps` before relying on it.

## Harbor / `harbor-multiagent` Configuration Example

Point each Harbor participant at Malibu's OpenAI-compatible endpoint with a shared `X-Malibu-Swarm-Id` and unique `X-Malibu-Seat-Id`:

```yaml
participants:
  - seat: lead
    name: claude-code
    model_name: openai/qwen3-coder-30b-a3b-instruct
    kwargs:
      api_base: https://api.malibu.tech/v1
      extra_headers:
        X-Malibu-Swarm-Id: bench-run-20261202
        X-Malibu-Seat-Id: lead
  - seat: worker-1
    name: codex
    model_name: openai/qwen3-coder-30b-a3b-instruct
    kwargs:
      api_base: https://api.malibu.tech/v1
      extra_headers:
        X-Malibu-Swarm-Id: bench-run-20261202
        X-Malibu-Seat-Id: worker-1
```
