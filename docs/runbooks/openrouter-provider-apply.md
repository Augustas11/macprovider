# OpenRouter provider apply

This runbook is the operator packet for listing Malibu on OpenRouter. The
listing always holds `Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2` and
`aug11/Inkling-2-Mini-oQ4e-mtp-uncensored`, paid only, plus every
other priced model a provider serves, while it is served (SPEC-006 v0.9.88
§5.3.2).
Chat stays on `https://api.malibu.tech/v1/chat/completions`. The only additive
ingest URL is `GET /v1/openrouter/models`.

## Do not apply until soak passes

Run the readiness probe with the named wholesale/OpenRouter `mp_` key against
`Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2` (the probe default) and keep its JSON output as the
public soak artifact:

```bash
EXPECTED_GATEWAY_VERSION="$(git describe --always --tags origin/main)"
MACPROVIDER_SPEC015_API_KEY="$OPENROUTER_WHOLESALE_MP_KEY" \
  python3 scripts/openrouter_readiness_probe.py \
    --base-url https://api.malibu.tech \
    --model Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2 \
    --expected-healthz-version "$EXPECTED_GATEWAY_VERSION" \
    --benchmark-requests 100 \
    --benchmark-concurrency 4 \
    --saturation-requests 16 \
    --saturation-concurrency 8 \
    --output "$HOME/.local/state/macprovider/openrouter-readiness/openrouter-readiness-$(date -u +%Y%m%dT%H%M%SZ)-$$.json"
```

The probe validates:

- OpenRouter schema-2.4-native model rows: typed modalities, modality-owned
  prices and capacity, an honest deployment-region descriptor, any declared
  datacenters, `compliance.zdr=false`, the always-listed rows, and no
  `pool/` or undeclared free row. The requested model must carry exactly the
  SPEC-006 `tools` / `tool_choice` / `response_format` / `structured_outputs`
  descriptors. Other rows carry them only when their providers support them. A
  free alias row is checked only for a listing that declares one; GLM does not
- authenticated non-streaming chat completion content plus `usage`
- authenticated streaming chat completion chunks plus final `usage`; if the
  stream is shorter than the gateway keepalive tick, the artifact records
  keepalive as `not_applicable_fast_stream`
- in filing mode, an authenticated chat smoke against the paid model (and the
  free alias only when the listing declares one)
- bounded TTFT and generated-output-token throughput evidence for
  OpenRouter-like streaming requests
- early provider-capacity shedding as `no_provider_available` HTTP 429 in the
  explicit saturation pass; account/quota/rate-limit 429s do not satisfy this
  check. A burst in which every request returns 200 passes as
  `saturation_absorbed` (capacity exceeded the burst); it carries no 429
  evidence, so size the burst above live slot capacity when 429 evidence is
  wanted
- `/privacy` retaining the plaintext/no-ZDR/no-training disclosure and the
  request-log retention statement in days (the configured period; 14 days by default)

Do not submit the OpenRouter form on a failing soak.

## Apply packet

- Provider name: Malibu / Mac Provider
- Base URL: `https://api.malibu.tech/v1`
- Models document: `https://api.malibu.tech/v1/openrouter/models`
- Privacy / retention: `https://api.malibu.tech/privacy`
- ZDR: false (plaintext on volunteer Macs)
- Payment: monthly postpaid USD statement (D1a). No Stripe. Unpaid statements
  are an operator kill-switch, never a live HTTP 402.
- Model: `Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2`, paid only, no free SKU
- OpenRouter catalog slug: `z-ai/glm-5.3-flash-uncensored`
- Features declared on the row: `tools`, `tool_choice` (`auto`, with `none`
  and `required` only when backed by compatible eligible provider capabilities;
  named function selection is an object, not a string enum value),
  `response_format` (object descriptor whose `type` is `text`, `json_object`
  or `json_schema`), `structured_outputs`. `json_schema` follows SPEC-019
  v0.3.0 §1a: `strict:true` is enforced and rejects a schema outside the strict
  subset with HTTP 400; `strict:false`, or an absent `strict` with a schema
  outside the subset, runs non-strict (schema-guided, not validated), matching
  the OpenAI default.

Submit at [openrouter.ai/providers/apply](https://openrouter.ai/providers/apply)
only after the soak and after `/privacy` is live.

## Operator statement export

Generate the wholesale statement before filing and attach the JSON plus CSV
headers to the operator evidence packet. The export is invoicing-readiness
evidence for OpenRouter's postpaid path, not proof that a payment has settled.
Malibu does not use auto top-up, Stripe checkout, card collection, or live
request-time HTTP 402 for wholesale accounts.

```bash
curl -sS -H "Authorization: Bearer $OPERATOR_KEY" \
  -H "Content-Type: application/json" \
  -d '{"account_id":"acct_openrouter","period":"2026-09"}' \
  https://coordinator.internal/admin/ledger/wholesale-statements

curl -sS -H "Authorization: Bearer $OPERATOR_KEY" \
  "https://coordinator.internal/admin/ledger/wholesale-statements/<wholesale_statement_id>?format=csv"
```

The readiness probe can verify the statement endpoint and CSV naming when run
from an operator network. Filing mode requires the listed GLM row to be
`is_ready=true` and checks the paid statement line. Use this command for the
final OpenRouter
application artifact:

```bash
EXPECTED_GATEWAY_VERSION="$(git describe --always --tags origin/main)"
MACPROVIDER_SPEC015_API_KEY="$OPENROUTER_WHOLESALE_MP_KEY" \
OPERATOR_KEY="$OPERATOR_KEY" \
  python3 scripts/openrouter_readiness_probe.py \
    --base-url https://api.malibu.tech \
    --expected-healthz-version "$EXPECTED_GATEWAY_VERSION" \
    --admin-url https://coordinator.malibu.tech \
    --statement-account-id acct_openrouter \
    --statement-period "$(date -u +%Y-%m)" \
    --filing-mode \
    --benchmark-requests 100 \
    --benchmark-concurrency 4 \
    --saturation-requests 16 \
    --saturation-concurrency 8 \
    --output "$HOME/.local/state/macprovider/openrouter-readiness/openrouter-readiness-$(date -u +%Y%m%dT%H%M%SZ)-$$.json"
```
