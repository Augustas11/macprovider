# Rollout: rejecting unapplied sampling controls (2026-12-11)

No provider runtime applies `logit_bias`, `top_logprobs` or `min_p`, and native MLX providers never return `logprobs`. Until now, requests that set them were accepted, served without them, and billed. SPEC-006 v0.9.106 §5.4 turns this into an explicit 400.

## Order

1. **Coordinator first** (malibu-core, `validateUnappliedSamplingControls`). Plaintext requests with an active `logit_bias`, `top_logprobs` or `min_p` get HTTP 400 `unsupported_sampling_parameter` before routing or any hold, for every provider version.
   - The coordinator also accepts `unsupported_sampling_parameter` as a clean relay-blind rejection: non-retryable 400, admission refunded.
2. **Provider CLI next** (this repo). Native runtimes and shard groups reject the same values at admission. This is the only check relay-blind requests get, because their bodies are sealed.
   - Native runtimes stop advertising `logprobs` in `probed_capabilities`.
   - Shipping the provider before the coordinator would turn relay-blind rejections into `relay_blind_execution_uncertain`. Do not reorder.

## Buyer-visible changes

- `logit_bias` with entries, `top_logprobs` ≥ 1 and `min_p` > 0 now return 400. Absent, `null`, `0` and `{}` still pass. OpenAI SDK and LangChain defaults are unaffected. Clients that send llama.cpp-style defaults (for example `min_p: 0.05`) must drop them.
- `logprobs: true` keeps being routed to providers that still advertise `logprobs`: CLIs older than this change and providers that never report capabilities. Once every provider for a model runs the new CLI, those requests get 400 `unsupported_probed_capability`.
- The Malibu local endpoint and Connected Apps get the same 400 for these fields, matching the existing `presence_penalty` / `frequency_penalty` behaviour.

## Not covered yet

- `malibu-connector` drops `logprobs`, `top_logprobs` and `min_p` when forwarding, and reports no capabilities.
- The gateway's `/v1/responses` facade ignores `include` logprobs and `top_logprobs`.
- Request-shape replay rows that carry `min_p` or `top_logprobs` abort at admission.
