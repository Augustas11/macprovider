# Rollout: unapplied sampling controls (2026-12-11)

The native MLX runtime does not apply `logit_bias`, `top_logprobs` or `min_p`, and it does not return `logprobs`. Until now, native providers accepted requests that set them, served them without those controls, and billed in full. SPEC-006 v0.9.106 §5.4 routes these controls by probed capability instead.

## Order

1. **Coordinator first** (malibu-core).
   - It validates the shape of the three fields; malformed values get `invalid_request`.
   - It routes a request with a non-neutral value only to providers whose `probed_capabilities` include that field.
   - When a provider serves the model but none qualifies, it returns HTTP 400 `unsupported_sampling_parameter` with `param`.
   - Every native CLI that reports capabilities, including releases older than this change, omits these fields, so this takes effect for plaintext traffic as soon as the coordinator ships.
   - BYOM and connector providers report no capabilities, so they keep receiving these fields.
   - The coordinator also accepts `unsupported_sampling_parameter` as a clean relay-blind rejection: non-retryable 400, admission refunded.
2. **Provider CLI next** (this repo).
   - Native runtimes and shard groups reject the same values at admission. That is the only check relay-blind requests get, because their bodies are sealed.
   - Native runtimes stop advertising `logprobs`.
   - Shipping the provider before the coordinator would turn relay-blind rejections into `relay_blind_execution_uncertain`. Do not reorder.

## Buyer-visible changes

- **Native models:** a request with entries in `logit_bias`, `top_logprobs` ≥ 1 or `min_p` > 0 now returns 400.
  - Absent, `null`, `0` and `{}` still pass. OpenAI SDK and LangChain defaults are unaffected.
  - Clients that send llama.cpp-style defaults (for example `min_p: 0.05`) must drop them for native models.
- **`logprobs: true`:** routing still goes to providers that advertise `logprobs`. That covers older CLIs and providers that never report capabilities.
  - Once every provider for a native model runs the new CLI, these requests get 400 `unsupported_probed_capability`.
  - Sealed relay-blind requests cannot be inspected, so `logprobs` there stays accepted and ignored, as SPEC-006 allows.
- **Malibu local endpoint and Connected Apps:** they get the provider's 400 for the three controls, matching the existing `presence_penalty` / `frequency_penalty` behaviour.
