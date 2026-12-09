# SPEC-018 — Agentic tool calling (provider-side response synthesis)

**Version:** 0.3.31 (2026-12-09, Solstice GLM-5.3-Flash uncensored omits default fallback system header)
**Depends on:** SPEC-001 v1.6, SPEC-002 v1.5.5, SPEC-006 v0.9, SPEC-008 (Pillar A model-hash trust layer — referenced by §10a), SPEC-011 v0.5 (warm-swap heartbeat `model_hash` — referenced by §10a), SPEC-015 v0.4 (receipts canonical output binding — see AC-17 and §N.5)
**Status:** **LOCKED** at v0.2.10 by the streaming cleanup-rewrite byte-domain clarification. Previously LOCKED at v0.2.9 by the serial-turn `parallel_tool_calls` amendment (omitted/`false` stop after the first complete valid tool). Previously LOCKED at v0.2.8 by the #1594 OpenRouter-aligned AC-53 amendment (no independent messages[] count cap). Previously LOCKED at v0.2.7 by the Qwen3-Coder function-XML tool-call grammar amendment (documents the `<function=…><parameter=…>` XML body that Qwen3-Coder emits as a Qwen-row §3.1 body-grammar alternative, with OpenAI/MCP name charset; pending IMPL/conformance already landed on branch `fix/qwen3coder-toolcall-parse`); previously LOCKED at v0.2.6 by #784 C2b admission-timeout reconciliation — v0.2.4 spec PR #202 and IMPL PR #209 both landed (multi-turn acceptance, token-incremental streaming, `tool_call_id` validation, 1 MiB/2 MiB byte caps). v0.2.5 adds gpt-oss/OpenAI Harmony response parsing as a pending implementation/conformance gap. codex 4-lane r4 0/0/0; Claude blind-spot r2 0/0/0. SPEC-019 already depends on this as "LOCKED". The former "LOCK CANDIDATE pending PR" line was never flipped after merge. (Resolved gap, 2026-07-14, runbook item 15: AC-45's `X-MacProvider-Streaming-Mode` header — set by the coordinator on streaming `200` responses — was stripped by the public gateway's blanket `X-MacProvider-*` filter, making the "header absent" fail condition live on `api.malibu.tech`. Fixed by adding the header to the SPEC-006 v0.9.9 § 5.4 response-pass-through allowlist and un-stripping it at the gateway, validated against AC-45's closed enum. Chosen over scoping AC-45 to the coordinator surface because buyers hit the gateway, so scoping would have left AC-45's buyer-visible promise unmet. AC-45's normative text is unchanged; this is a documentation reconciliation, not a lock amendment. Residual: the coordinator currently emits the diagnostic only on the streaming success path — non-streaming AC-45 emission is a separate coordinator-side completeness item, out of scope for the gateway-strip fix.)

## Quick orientation

SPEC-018 is the **provider-side response synthesis contract** for OpenAI-wire tool-call compatibility. It tells provider Macs how to translate native LLM tool-call markup (Qwen3/Llama-3.3 family sentinels) into the OpenAI `tool_calls[]` JSON shape that buyer-side SDKs and agentic-coding frameworks expect.

- **v0.1.5 LOCKED** (`9e6f089` 2026-06-27): first-turn OpenAI tool-call wire-shape certificate. 9 OpenAI-wire frameworks listed as expected-compatible.
- **v0.2 SHIPS NOW**: Cline drop-in works. Anchor framework = Cline (https://github.com/cline/cline, ~1M+ VS Code marketplace installs). 4 deliverables: multi-turn provider acceptance, token-incremental streaming, `tool_call_id` validation, raised byte cap (1 MiB per-call / 2 MiB per-response).
- **v0.3 DEFERRED**: model-hash -> family registry (curation governance), full prompt-echo guard (whitespace-normalized + tool-scope-complete + self-DoS-tested), structured `usage.macprovider_malformed_tool_call` signal, framework-compatibility matrix beyond Cline.

**Lock-amendment precedent**: v0.2 deliberately amends 2 invariants via explicit named change-log entries with rationale (see §10c.1). v0.2 ships narrow + honest, not silently scope-cut.

**Money-path**: all v0.2 changes preserve v0.1.5 settlement protection (`FaultBreakerQualifying` + zero credits on malformed streams via `billing_recorder.go:176` + `formula.go:112`).

## Change log

- **v0.3.31 (2026-12-09):** §3.14, Solstice GLM-5.3-Flash uncensored
  template (`1b927d9a…`): suppress the template's ~160-token fallback
  `inst_proteus` `<|system|>` header when `target_mode` is empty (omitted/empty
  `reasoning_effort`), preserving `<|assistant|><think>` (`SPEC-018-R010`) and
  explicit `reasoning_effort` modes (including `max` -> `inst_proteus`).
- **v0.3.30 (2026-12-06, Related: #2677):** §3.12, `glm` grammar. GLM-5.3
  reasoning that collapses into a short repeated cycle no longer runs to
  `max_tokens`: the provider closes the think block itself (the reasoning
  loop guard below). Content, tool calls, `clear_thinking` and history
  rendering are unchanged, and the guard changes no continuous-batching or
  native-MTP eligibility. The serial, continuous-batching and native-MTP
  paths a guarded request takes give it the same tokens; a held native row
  hands its drafter the forced token. Parity harnesses run with the guard
  off. Registers `SPEC-018-R013`.
- **v0.3.29 (2026-12-06, Related: #2675):** §3.1 `glm`, `minimax` and
  `inkling2`, new §3.1.1. Amends v0.3.13 (and the same clause in v0.3.18 and
  v0.3.20): an auto-mode turn whose every call was dropped and whose content
  would be empty or whitespace (reasoning does not count) no longer returns
  HTTP 200 with empty content and no call, which agent clients re-sent in a
  loop (vllm-project/vllm#67684). The turn ends with the new code
  `tool_calls_dropped` (HTTP 502, `upstream_provider_error`, not retryable;
  an SSE usage chunk, the error event and `[DONE]` when streaming). Its
  message names up to 16 dropped calls in the order found, and why, then
  counts the rest. The model ran the turn, so it is billed like a completed
  reply from the provider's usage: no breaker fault, no retry, no failover.
  A turn whose every dropped call was cut at `max_tokens` keeps HTTP 200,
  `finish_reason` `length` and empty content; a call cut by the end of the
  turn is `malformed_call`. `tool_choice: "none"` never raises the error.
  Markup never reaches content or the error. A turn with prose plus dropped
  calls keeps the v0.3.13 reply: the prose, no call, no error; for
  `inkling2` a text frame after a dropped call frame is prose too. MiniMax
  M3 and Inkling 2 drop calls under the same rule, so they take the same
  amendment. Required and named selection keep
  `tool_selection_validation_failed` and its zero price (§3.11). (Corrected
  in place by the audit fix: the first text used
  `tool_selection_validation_failed` for this turn, which left delivered
  reasoning unbilled and dropped the call names after stream commitment.)
  (Corrected in place by the second audit fix: the provider signs the
  turn's `normal_done` receipt over the output the buyer received and the
  coordinator verifies it, so enforced settlement pays the provider; the
  coordinator accepts the code only from an auto-mode request with
  declared tools and no structured `response_format`; the non-streaming
  502 carries `X-Should-Retry: false` and the gateway's id-less dedupe
  keeps the billed reply; a structured `response_format` keeps the empty
  reply; a `glm` call cut inside its name at `max_tokens` is
  `truncated_call`; the rollout order is gateway, coordinator, CLI.)
  (Corrected in place by the third audit fix: the message bound on the
  completion is capped at the longest honest message; a buffered stream
  delivers what it held before the error and binds that content; a failed
  buffered flush is a `buyer_cancel`; a stream that relayed a tool-call
  delta before the code ends in `tool_call_final_close_failed`, free to the
  buyer and with no breaker fault (an honest Qwen shape); a non-streaming
  Messages reply is replayed to an identical id-less retry; the rollout is
  one Pearl runtime apply before the CLI cut; known residuals are listed.)
  Registers `SPEC-018-R012`.
- **v0.3.28 (2026-12-06, Related: #2676):** §3.1 `glm` and `minimax`: a
  property whose declared types, less `null`, are exactly `string` is a
  declared string. The types come from `type` (a name or a list), else
  from the `type` of each `anyOf` / `oneOf` branch, so `["string","null"]`
  and Pydantic's `Optional[str]` (`anyOf` of `string` and `null`) count.
  Its value is literal text (`12345`, `1.10` and `true` stay strings),
  except that `null` is JSON null when the string is nullable; a plain
  `string` keeps `null` as text. A branch without a `type` (`$ref`, `{}`)
  or a mixed union such as `["string","integer"]` is not a declared
  string and keeps its earlier typing. OpenAPI 3.0 `nullable: true` beside
  `type` adds `null` to the types. Under forced tool choice (§3.11) the
  `glm` and `minimax` grammars use the same rule
  (`GrammarTemplates.declaredStringAcceptsNull`): a declared string,
  nullable or not, is generated as raw text, so the grammar's output reads
  back to the same value as in auto mode (a nullable string's value was
  generated as quoted JSON and came back with its quotes). `minimax` reads
  `anyOf` and `nullable` too, but keeps `null` as text for every declared
  string: the MiniMax-M3.1 chat template skips a None argument
  (`to_xml` and the `_args` loop iterate `if v is not none`; its comment
  says `<key>null</key>` would round-trip to the string "null"), so it
  never writes `null` for None. Reference: ml-explore/mlx-lm#2085 and
  vLLM's GLM parser.
- **v0.3.27 (2026-12-05):** §3.1 `qwen` and `glm`: a call opener
  (`<tool_call>`, or Qwen's bare `<function=`) that the model writes inside
  Markdown code (a fenced block, also inside a list item or blockquote; an
  indented block; a code span on one line), on a `>` blockquote line, or
  inside a quotation still open on its line, is quoted text and opens no
  call. An opener nested in such a quoted envelope (Qwen's `<function=` in
  a quoted `<tool_call>`) is quoted too; a later opener of the same level
  is judged on its own, as is any opener once prose follows the quoting
  context's close. Both reference templates write a call as its own
  markup after the message text, never quoted; `glm` writes it on the
  text's last line, so there a fence closed just before the opener is
  closed and a blockquote line quotes only an opener that is its first
  text. Whether an opener is quoted
  depends only on the text before it, so streamed and final output agree;
  an unconfirmed context (an unmatched backtick, an unclosed quotation)
  counts as quoting. A genuine envelope is read whole: fences or quotes in
  its arguments do not change the context after it. Quoted call text stays
  content, byte for byte (`glm` still removes call markup from content).
- **v0.3.26 (2026-12-05):** §3.12: builds that ship the Qwen3.8-27B chat
  template byte for byte use its effort levels and reasoning-history rule.
  They are DaisyRose-27B and the uncensored Qwen3.8-27B, by exact id.
- **v0.3.25 (2026-12-04):** §3.3 auto function-XML values declared `boolean`
  also accept `True` and `False`, values declared `null` accept `None`, and
  values declared `array` or `object` accept Python `repr` contents:
  Jinja2 writes them that way in the template's own tool history (swift-jinja 3).
  Forced tool choice (§3.11) is unchanged.
- **v0.3.24 (2026-12-03, Related: #2611):** §3.1 `inkling2` reads a call
  whose JSON omits the `,"` between the name and `args`
  (`{"name":"NAME"args":{…}}`), a form captured from the model on another
  runtime. The name must equal the nonempty header and both objects must
  close; every other malformed frame is still dropped. An unclosed call no
  longer drops the calls after it. History restore notes the exception.
- **v0.3.23 (2026-12-03, Related: #2552):** `SPEC-018-R011` history
  reasoning idle limit is 12 hours, matching the conversation cache default
  (SPEC-024 v0.2.20).
- **v0.3.22 (2026-11-24, Related: #2467):** `SPEC-018-R011` history
  reasoning restore applies to the `inkling2` grammar only; GLM, DeepSeek-V4,
  LFM2 and Qwen3.8 render history reasoning exactly as sent, as before
  v0.3.21. Restored reasoning is not billed: the prompt tokens it adds are
  left out of the reported `prompt_tokens`, and `cached_prompt_tokens` never
  exceeds the reported prompt. At most 256 KiB of reasoning is restored per
  request, newest turns first; a restored prompt over the model's context
  limit renders as sent. A turn records only when its conversation key was
  not purged (and nothing was purged wholesale) since its request rendered.
  The store belongs to one runtime and holds at most an eighth of its bytes
  per conversation key. Without declared tools an Inkling 2 call frame never
  reaches `content`. An empty `reasoning_content` no longer hides a
  non-empty `reasoning` alias.
- **v0.3.21 (2026-11-24, Related: #2467):** §3.12 history reasoning
  restore. Inkling 2's template replays every earlier assistant turn's
  reasoning, as GLM-5.3 (`clear_thinking` false) and Qwen3.8 do; a client
  that drops reasoning showed the model a history it never wrote and broke
  the conversation-cache prefix at the first assistant turn. The provider
  now keeps, in process memory only, the reasoning of each turn it
  generated for a request with a conversation key, and puts it back on the
  identical assistant turn of a later request that arrives without any,
  for the families whose renderer reads history reasoning (SPEC-018-R008).
  Assistant history also accepts the `reasoning` alias. Registers
  `SPEC-018-R011`. A request whose client sends reasoning, a request
  without a conversation key, a privacy-class request and every other
  family render exactly as before.
- **v0.3.20 (2026-11-24, Related: #2467):** §3.1 adds the `inkling2`
  grammar (Inkling 2, `thinkingmachines/Inkling-2-Mini`
  `chat_template.jinja`, model type `inkling2_loop`): every message is a
  frame of special tokens, and a call is
  `<|message_model|>NAME<|content_invoke_tool_json|>{"name":NAME,"args":{…}}<|end_message|>`.
  The family fallback wins over the inferred template format. §3.12 adds
  the Inkling 2 frame split: thinking frames are reasoning, text frames are
  content. The provider renders the template natively (the pinned
  swift-jinja cannot run its `tojson` arguments) to the bytes the template
  renders. As for MiniMax M3, every Inkling 2 request, plain chat included,
  needs the declaring provider (SPEC-002 v1.6.43). Other families are
  unchanged.
- **v0.3.19 (2026-11-21, Related: #2452):** §3.11 conformance. When
  `tool_choice` is `required` or names a function and the loaded template's
  call format is function-XML (`xml_function`, `qwen3_5`), the guaranteed
  call is constrained to that template's own `<tool_call><function=NAME>`
  `<parameter=KEY>VALUE</parameter>` form instead of the JSON envelope, as
  §3.11 already requires ("the loaded template selects the actual wrapper
  grammar"). Under the constraint a raw string value cannot contain `<` or
  CR; a schema whose keys or enum strings the form cannot express falls back
  to the JSON envelope. Parsing is unchanged.
- **v0.3.18 (2026-11-13, Related: #2189):** §3.1 adds the `minimax` grammar
  (MiniMax M3 / M3.1, `MiniMaxAI/MiniMax-M3.1-Flash` `chat_template.jinja`):
  `]<]minimax[>[<tool_call>` wrappers holding `]<]minimax[>[<invoke
  name="NAME">` calls with namespaced, nested-element arguments, parsed with
  the GLM v0.3.12/v0.3.13 hardening. The family fallback wins over the
  template format the runtime infers for it (`json`). Coordinator capability
  metadata and routing require the exact loaded-model declaration, as for
  `lfm2`. §3.12 adds the MiniMax adaptive split: text inside
  `<mm:think>…</mm:think>` blocks is reasoning wherever they occur until the
  namespace token starts a call, and stop strings run after the first
  `</mm:think>` when the reply leads with a tag. Every MiniMax M3 request,
  plain chat included, needs the declaring provider, with the same 503.
  Other families are unchanged.
- **v0.3.17 (2026-11-11, Related: #2111):** Rebases the DeepSeek-V4 runtime
  reference (campaign #2151, first drafted as v0.3.12 on 2026-10-28) onto
  v0.3.16. DeepSeek's documented reasoning controls and encoder apply to
  `deepseek_v4` only; every other family keeps its v0.3.16 prompt contract.
- **v0.3.16 (2026-11-10, Related: #2269):** §3.12 and SPEC-018-R010: an
  explicit `reasoning_effort` other than `none` renders thinking on
  (`enable_thinking: true`) on a template with a thinking switch, when the
  request has a text `response_format`, no `required` or named `tool_choice`
  and text-only messages, and only when the thinking-on prompt leaves `<think>`
  open so §3.12 splits the output. The decision reads the buyer's raw effort,
  not the effort normalized for the template (which injects `low` for tools
  and structured output). Otherwise the request renders thinking off as
  before: omitted effort, `none`, structured output, guaranteed tool selection,
  a template whose thinking-on prompt opens no `<think>` (Qwen3-8B, GLM-4.5,
  Gemma-4) and a thinking-on render the template rejects. Omitted effort keeps
  its prompt byte-for-byte. The Prism Bonsai opt-in keeps its own rule.
- **v0.3.15 (2026-11-09, Related: #2244):** §3.12 and SPEC-018-R010: the exact
  Solstice GLM-5.3-Flash template (SHA-256 `1b927d9a…`) has `enable_thinking`
  bytes but is not a provider-set toggle. It renders an open `<think>` and
  `reasoning_effort` selects its mode; `none` and structured output render
  thinking off, as before this amendment.
- **v0.3.14 (2026-11-09, Related: #2244):** §3.14: message content does not select a reasoning mode through the Solstice GLM-5.3-Flash template; the provider removes that exact template's message-tag scan at load.
- **v0.3.13 (2026-11-08, Related: #2259):** GLM multi-call robustness. §3.1
  `glm` row: each `<tool_call>` envelope parses on its own. Two observed
  malformations are repaired before parsing: a stray `</arg_value>` right after
  the function name when an argument pair follows it, and
  `<arg_key>K=V</arg_value>`. Repair applies only to a
  body holding no opener but its envelope's own, never to a v0.3.12 last-opener
  slice, which may be quoted argument data. An envelope that still
  fails, or names an undeclared function, or fails its schema, is dropped and
  the other calls in the turn stand. Exceeding a byte cap is not a malformed
  call: the whole output fails closed with no calls (AC-36, AC-37). Call markup
  never reaches `content`, streamed or not, and both forms carry the same
  content; prose outside call spans is kept, and with no surviving call
  `content` is that prose or null. A truncated final envelope is dropped while the complete
  calls before it run. The serial stop (`SPEC-018-R004`) looks up to the last
  `</tool_call>`, so a malformed first call no longer hides a valid one after
  it. Before, one malformed envelope returned the whole raw output as
  `content` with no `tool_calls`.
- **v0.3.12 (2026-11-02, Related: #2189):** GLM output robustness, from
  captured abliterated GLM-5.3-Flash turns. §3.1 `glm` row: a `<tool_call>`
  followed by another `<tool_call>` before any `</tool_call>` opens no call;
  the envelope starts at the last opener before its close and the text before
  it is prose (§2.4). A body holding `<tool_call>` was already rejected, so
  only outputs that failed whole change; a final envelope without
  `</tool_call>` that holds a second opener still fails closed. §3.12: in
  `glm` output outside guaranteed selection, a `<think>` or `</think>` after
  the reasoning split and before the first `<tool_call>` is removed from the
  answer (streaming holds a tail that could still become one); call arguments
  are untouched.

- **v0.3.9 (2026-10-27, Related: #2154):** §3.12 adds an explicit
  thinking opt-in for the loaded Prism Bonsai-2 family, so vendor-protocol
  quality evaluation can use its reasoning mode. Registers `SPEC-018-R010`.
  Defaults, other model families, declared-tool requests and structured
  output retain thinking disabled.

- **v0.3.9 DeepSeek branch history (2026-10-26, Related: #2111):** §3.12 DeepSeek-V4 names the
  runtime reference its completions come from: DeepSeek's `inference/model.py`
  and `kernel.py`, through mlx-swift-lm `3.32.3-macprovider.10.9` (SPEC-048
  R003). Additive: the encoder, tokenizer and `dsml` parser contracts and
  their goldens are unchanged.

- **v0.3.8 (2026-10-26, Related: #2107):** New §3.14. Control tokens enter a
  prompt only where the chat template or reference encoder writes them;
  request text is encoded with control-token matching off. Reasoning and
  tool-call boundaries in output are read from sampled control-token IDs.
  Registers `SPEC-018-R009`. A prompt whose request text holds no control
  text keeps its token IDs byte for byte.

- **v0.3.7 (2026-10-24, Related: #2107):** §3.12 assistant-history
  `reasoning_content` reaches the loaded template for GLM-5.3 as it already
  did for the DeepSeek-V4 encoder. Registers `SPEC-018-R008`. Additive: a
  request without history reasoning renders exactly as before.

- **v0.3.6 (2026-10-24, Related: #2107):** §3.11 defines bounded token-level
  grammar masks across native tool-template families, replacing profile-only
  admission while retaining output validation and capability evidence gates.

- **v0.3.5 (2026-10-24, Related: #2107):** Lock amendment under §10c.1
  (**Amendment 11**). §3.12's v0.3.0 effort pass-through is normalized for
  GLM-5.3, gpt-oss and Qwen3.8: `none`/`minimal` render as `low`, their lowest
  supported effort. GLM-5.3 otherwise silently turns these values into `max`,
  exhausting short output budgets before an answer. Mitigation: only these
  two inputs and known families change; other values, unknown families,
  DeepSeek-V4 chat mode and the v0.3.2 structured-output override are unchanged.

- **v0.3.4 (2026-10-23, DeepSeek-V4, Related: #2111, #2107):**
  Lock amendment under §10c.1 (**Amendment 10**). (1) §3.1 new row `dsml`
  (DeepSeek-V4, family fallback `deepseek-v4`): `<｜DSML｜tool_calls>` blocks
  of `<｜DSML｜invoke name="…">` calls whose `<｜DSML｜parameter name="…"
  string="true|false">` values are text or JSON. (2) §3.12: a DeepSeek-V4
  artifact ships no Jinja template; the provider renders its prompts with a
  port of the model's `encoding/encoding_dsv4.py` (`encode_messages`), which
  leaves `<think>` open in thinking mode, so the §3.12 split applies
  unchanged. `reasoning_effort` maps onto the encoder's three levels. The
  v0.3.2 per-reply call set (duplicate drop under `tool_choice` `auto`, 128-call
  bound) applies to `dsml` calls like every other grammar. The DeepSeek-V4
  tokenizer escapes literal CR/LF in Split regexes in memory before loading;
  exact reference token IDs are verified for all 15 provider requests and four
  golden prompts against the pinned TensorFold tokenizer (see §3.12).
  Freeze-audit clarification: a declared non-string DSML parameter must
  parse strictly as its declared type under either string flag; a mismatch
  fails closed in the final parser and streaming serial-stop observer.

- **v0.3.3 (2026-10-23, Related: #2107, post-merge re-audit):** Under
  Amendment 9. §2.2 serial turn: a Qwen output that is a complete bare-call
  output (§3.1 bare bodies, wrapped or not, that the final parse accepts as
  calls) completes the first valid call, so an explicit
  `parallel_tool_calls:false` turn stops there like a tagged call. An
  unfinished body, an unclosed `<tools>` wrapper, an undeclared name or prose
  never completes it. §3.11: a provider that accepts ordinary parameters
  objects for `required`/named declares `schema_profiles:
  ["ordinary-parameters-v1"]` on its `schema-holdback-v1` capability entry.
  A request whose declared schemas include one outside the strict subset is
  routed only to such a provider (selection, pinned routes, route snapshots
  and queued revalidation); strict-subset and `auto` requests are unchanged.
  A provider without the token keeps connecting and serving everything else;
  this gates one request feature, not admission.
- **v0.3.2 (2026-10-23, Related: #2107):** §3.1 Qwen row, under Amendment 9:
  the bare `{"name","arguments"}` bodies may sit inside one `<tools>`…`</tools>`
  wrapper or in a sequence of wrappers, one or more bodies each (Qwen2.5-Coder
  wraps each of two calls in its own `<tools>` in the #2109 rerun). Every
  wrapper must be closed and non-empty, and a wrapped output may not mix in
  unwrapped bodies. The other conditions are unchanged: whole output, exactly
  the two keys, declared names, object `arguments`. §3.1 per-reply call set:
  within one reply, a call with the same name and the same canonical
  arguments as an earlier call is dropped, and at most 128 calls (the §3.11
  per-reply bound) are kept, in generated order, for every grammar and
  Harmony, streaming and non-streaming, under `tool_choice` `auto`. Guaranteed
  selection (`required`, named) is unchanged: every generated call still
  meets the §3.11 cardinality check, so a repeat there is not dropped. Kept calls are unchanged
  and no text is rewritten or added. §3.12: a request with `response_format`
  `json_object` or `json_schema` renders with thinking off where the template
  has a switch (`enable_thinking: false`, which every request already passes)
  and with `reasoning_effort: low` (the lowest level every catalog
  `reasoning_effort` template accepts), replacing the buyer's value.
- **v0.3.1 (2026-10-22, #2107 real-model conformance run, Related: #2107):**
  Lock amendment under §10c.1 (**Amendment 9**) with these named changes,
  each from a failure recorded on a catalog model. (1) §3.1 Qwen row: an output
  that consists only of one or more `{"name","arguments"}` envelope bodies
  without `<tool_call>` tags, optionally inside one `<tools>`…`</tools>`
  wrapper, is a call when every name is declared and every `arguments` is an
  object (Qwen2.5-Coder emits its template's body without the tags). Prose
  around the bodies, any other key, or an undeclared name leaves the output
  as content. The stream holds such an output until the final parse.
  (2) §3.10 rule 1a: the Harmony `analysis` channel bodies are returned as
  `reasoning_content` with `usage.completion_tokens_details.reasoning_tokens`;
  they still never reach `content`. A streaming Harmony turn is served on the serial path, which parses channels from token IDs, never on the continuous-batching stream sink. (3) §3.10 rule 5 and AC-57: a request stop
  string applies to the visible `final` body only; a match inside a hidden
  channel neither ends generation nor fails the response. A `length` finish
  inside an `analysis` body returns HTTP 200 with `finish_reason:"length"`,
  empty content and the reasoning so far; truncation inside a function-call
  frame or a header stays fail-closed. (4) §3.11: `required`/named admit an
  ordinary OpenAI `parameters` object (root `type:"object"`, at most 16,384
  bytes, container depth at most 32, numbers within the finite safe domain).
  A schema in the strict subset keeps full output validation; any other is
  validated for an arguments object that holds every root `required`
  property. (5) §3.11: the provider resolves every guaranteed-call profile
  identity through its catalog id alias, so a Qwen3-Coder or Qwen3-30B-2507
  provider loaded under its catalog key admits the modes its coordinator
  capability advertises.

- **v0.3.0 (2026-10-22, #2107 — every catalog family is a drop-in tool model):**
  Lock amendment under §10c.1 with these named changes. (1) §3.1/§3.2: the
  provider selects the tool-call grammar from the loaded chat template
  (`ToolCallGrammar`, from the mlx-swift-lm `ToolCallFormat` the model factory
  resolves from the template) and falls back to the catalog family; a
  model-ID substring alone no longer decides. New rows: GLM `<arg_key>` (GLM-4.5,
  GLM-5.3), Llama 3.x bare JSON (3.1/3.2/3.3), Gemma 4 `<|tool_call>`; Nemotron-3
  uses the Qwen grammar. A family whose template has no tool grammar (Qwen2-VL)
  refuses `tools` with 400 `tools_unsupported_for_model` (§3.5a). (2) §2.4: prose
  the model writes before its first call is kept as assistant `content`.
  (3) §4: omitted `parallel_tool_calls` in auto mode collects every call (the
  OpenAI default); only an explicit `false` stops after the first complete call.
  Guaranteed modes (§3.11) keep exactly one call unless the flag is `true`.
  Calls in grammars without incremental argument streaming (GLM, Gemma 4,
  Llama 3) stream once complete, one OpenAI `index` per call. (4) §3.8: tool
  history is rendered by the model's own chat template from structured messages
  (assistant `tool_calls` with object `arguments`, `tool` messages with
  `tool_call_id` and the called name); hand-rendered profiles are removed and
  `unsupported_modelID_for_multi_turn` applies only to families without a tool
  grammar. (5) §3.11: guaranteed selection follows the native provider's
  declared `ToolSelectionCapabilities` for its exact loaded model; the
  coordinator no longer pins one model ID. (6) new §3.12: reasoning split and
  `reasoning_effort`.

- **v0.2.17 (2026-10-21, §3.3 auto function-XML argument decoding):**
  Ordinary `auto` function-XML decoding now uses an enabled tool's declared
  parameter type when it is explicit and unambiguous. String values retain
  literal text, including numeric-looking text and whitespace; structured and
  other scalar values require strict JSON of the declared type. Final parsing,
  incremental emission and serial-stop validation use the same decoder.
  Untyped or ambiguous declarations retain existing auto decoding. This is
  argument decoding, not guaranteed selection or full JSON Schema validation;
  auto selection, family detection and recovery boundaries are unchanged.

- **v0.2.15 (2026-10-17, §3.11 call prefill, Related: #2014):**
  On released CLI 1.8.251 the qualified Qwen3.6 model ignored the selection
  instruction: a named choice called another declared function, and
  `required` without a buyer system message answered in prose. Both failed
  validation with HTTP 502. §3.11 now constrains generation for models with a
  guaranteed-call profile. A named choice renders only the selected function
  in the template's tool list, and the assistant turn is prefilled with the
  template's call opening for that function. `required` prefills the envelope
  opening with every declared tool rendered. The prefill follows the
  generation prompt only when the template has closed any think block; the
  parser reads the prefill followed by the generated text; the prefill is
  never buyer-visible content and never a receipt input. Guaranteed modes are
  advertised and admitted only for models with a profile. This is a §10c.1
  amendment (**Amendment 7**) of the v0.2.12 §3.11 statement that the
  guarantee is output validation after ordinary model generation.

- **v0.2.14 (2026-10-17, §3.11 guaranteed envelope body, Related: #2014):**
  The only model qualified for `required`/named is
  `mlx-community/Qwen3.6-35B-A3B-4bit`, and its chat template instructs
  function-XML tool calls (`<tool_call><function=NAME><parameter=KEY>`).
  v0.2.12 accepted only strict JSON envelope bodies and asked for them in a
  separate system message, so the model followed its template and every
  guaranteed turn failed validation. A `<tool_call>` envelope body MAY now
  also be one complete function-XML call parsed with the declared schemas:
  a `string`-typed parameter's value is its literal text, any other
  parameter's value is strict JSON, and every name and parameter must be
  declared exactly once. This is decoding the template's own grammar, not
  recovery: partial, unclosed, undeclared, duplicated or untyped markup,
  values holding call markup and text outside envelopes still fail. The
  selection instruction now joins a leading system message (or becomes
  one), because the template rejects a system message that is not first.
  This is a §10c.1 lock-amendment (**Amendment 6**) of the v0.2.12 §3.11
  rule that excluded all function-XML from guaranteed success.

- **v0.2.13 (2026-10-16, §3.11 loaded identity clarified, Related: #2014):**
  A native model configured under a local name with a configured catalog id
  is served and advertised under that catalog id. §3.11 now states that this
  catalog id is the loaded identity while the configured model is the one
  loaded, so the capability claim, the provider request check and the local
  capability listing all evaluate the id the coordinator routes. A model
  warm-swapped in keeps its own loaded id. The exact-identity rule is
  unchanged; family names and aliases still never qualify a model.

- **v0.2.12 (2026-10-15, tool-selection guarantees, Related: #2014):**
  Adds §3.11 (`SPEC-018-R006`) for an explicitly bounded native
  `required`/named implementation using complete-generation withholding and
  schema validation, plus native `none`. This is not grammar-constrained
  sampling and does not qualify a model by family name alone. **Amendment 5**
  amends v0.1 §5/AC-13's auto-only rejection and scopes v0.2.9 §2.2 serial
  early-stop and §10d.4 incremental emission to ordinary `auto` turns.
  Guaranteed modes validate the entire completion before any content or call
  is exposed; a serial cardinality violation cannot be hidden by early stop.
  AC-45 adds the diagnostic value `buffered_tool_selection` for this path.
  Rationale: an agent's required or named selection must survive dispatch and
  cannot succeed as prose or another function. Replacement mitigation: exact
  loaded-model/runtime capability binding, strict bounded schema and output
  validation, full streaming holdback, and explicit unsupported versus
  generated-output failures. Residual risk: unconstrained generation can fail
  validation; success is guaranteed to satisfy the selection, not to occur.
  Unit coverage does not establish Studio qualification or released-provider
  buyer acceptance; conformance remains pending.

- **v0.2.11 (2026-09-30, §3.8 enforcement point clarified):** The native
  provider already returns HTTP 400 `unsupported_modelID_for_multi_turn`.
  Over the WS relay that 400 collapsed to `error_internal`, so buyers got a
  502 and the provider could be marked degraded. The coordinator now also
  enforces §3.8 before dispatch. It resolves the buyer `model` to catalogued
  ids with the routing equivalence (`billing.ModelsEquivalent`: `-free`
  aliases, OpenRouter slugs, case variants). It judges the §3.8 family on the
  resolved id, because routing rewrites the request to that id before the
  provider selects a profile. A SPEC-004 FR-SR-7 model-class alias resolves
  to its concrete members, and FR-SR-7a rewrites the request to the selected
  member. For a request with tool history the coordinator therefore keeps
  only members that have a §3.8 profile. This is the FR-SR-7 "eligible
  concrete model IDs" step, so the member is filtered before candidate
  filtering. A class with no profiled member gets this 400 before dispatch.
  A class whose profiled members have no available provider keeps the
  FR-SR-9 503. The coordinator check covers every route that can reach only
  native providers. That means global routes (SPEC-042-R014 (b): global is
  native-only), an explicit `native` engine selection, and a Trusted Pool
  route with no selection whose effective runtime allowlist is empty. An
  empty allowlist is native MLX only under SPEC-042 R001, and so is one
  withheld under SPEC-022 R-12.8. On pool routes the check runs on every
  selection attempt, after R002/R010 pool authorization. SPEC-042 defines
  no pass-through contract for tool semantics, and R014 filters "can only
  remove candidates". Explicit non-native engine selections, pool routes
  that may reach an allowlisted external runtime, and models that resolve
  to no catalog id (BYOM) keep the provider-side check. This is
  not a §10c.1 amendment: the §3.8 MUST, its code and HTTP status are
  unchanged, and there is no wire-shape change. Registers `SPEC-018-R005`.

**v0.2.10 buyer-visible deltas (read this if you're skimming):**
- For streaming output, the immutable concatenation of buyer-delivered
  `delta.content` strings is the authoritative content domain for returned
  output, structured-output terminal validation, and settlement, consistent
  with SPEC-015 §N.5.
- Before emitting assistant content or tool-argument fragments, the provider
  holds back the longest trailing proper prefix of every deterministic
  `clean_up_tokenization_spaces` rewrite pattern. Streamed content and each
  streamed `function.arguments` concatenation therefore equal the corresponding
  finalized non-streaming bytes, independent of transport chunk boundaries.
- The buyer-delivered concatenation remains authoritative for settlement under
  SPEC-015 §N.5. Any tool-argument mismatch is a §8.4 final-close failure: the
  stream terminates with an error and no provider-positive receipt is issued.

- **v0.2.10 (2026-09-28, cleanup-rewrite byte-domain clarification):**
  Clarifies §3.10 rule 6, AC-61, and §10d.4 so immutable buyer-delivered
  streaming content remains the source of truth while cleanup-pattern proper
  prefixes are held until stable. It also makes the existing tool-argument
  parity rule fail closed before receipt construction. This changes no wire
  shape or settlement schema.

**v0.2.9 buyer-visible deltas (read this if you're skimming):**
- v0.2.9 accepts OpenAI `parallel_tool_calls`. Omitted or `false` is a serial turn: after the first complete valid tool, the provider MUST stop generation, emit `finish_reason:"tool_calls"`, then `[DONE]`, and MUST NOT keep decoding leftover markup. `true` keeps §2.2 multi-call collection.
- This is a §10c.1 lock-amendment (Amendment 4) of §2.2 for the default omitted-field case. Pi and typical agent loops omit the field and execute one tool per turn; stopping at the first complete tool is required so leftover model chatter cannot hang or kill the stream.
- Incomplete JSON, unclosed function-XML, undeclared names, and byte-cap failures MUST NOT be upgraded into a successful serial stop.
- No coordinator/gateway leftover policy change. Registers `SPEC-018-R004`.

- **v0.2.9 (2026-09-21, serial tool-turn stop):** **Load-bearing amendment:** amends §2.2. Historical v0.1–v0.2.8 text required preserving every recognized tool call in the generated text. That rule silently assumed generation would end on its own. Live Qwen agent turns emit a valid tool then leftover tags or prose; hiding the leftover without stopping decode leaves the Mac talking until timeout. Replacement: omitted/`false` `parallel_tool_calls` stops after the first complete valid tool. Residual risk: a client that wants two tools in one assistant message MUST send `parallel_tool_calls: true`. Mitigation: explicit boolean on the request; default matches Pi.

**v0.2.8 buyer-visible deltas (read this if you're skimming):**
- v0.2.8 removes the independent 256-entry `messages[]` count cap. Coding-agent sessions (Pi, Cline, and similar) routinely exceed 256 messages via tool calls, file reads, edits, and user prompts. Admission follows OpenRouter: no message-count limit. Remaining bounds are AC-50 raw request body, AC-51 aggregate tool-result bytes, AC-52 aggregate assistant-history arguments, AC-54 total assistant-history tool calls, and the served model's context window.
- Implementations MUST NOT reject a request solely because `messages[]` length is greater than 256. `messages_too_long` remains in the error-code table for old-binary compatibility and MUST NOT be emitted for count-based rejection.

- **v0.2.8 (2026-09-19, #1594 OpenRouter-aligned admission):** **Load-bearing amendment:** amends AC-53 and §10d.1. Historical v0.2.0–v0.2.7 text required HTTP 400 `messages_too_long` when `messages[]` length exceeded 256. That count cap is not a model constraint and blocks legitimate long coding-agent sessions. This is a §10c.1 lock-amendment (Amendment 3): a previously LOCKED MUST is removed. Replacement mitigation: AC-50 / SPEC-006 request-body caps plus AC-51, AC-52, AC-54, AC-55 linear validation, and the served context window. Residual risk: a large-but-under-body-cap `messages[]` array can still cost CPU during validation; AC-55 requires that cost stay linear.

**v0.2.7 buyer-visible deltas (read this if you're skimming):**
- v0.2.7 documents the `<function=NAME><parameter=key>value</parameter></function>` XML tool-call body as a recognized alternative body grammar for the §3.1 Qwen row. Qwen3-Coder emits this native XML form (not the `<tool_call>{json}` Hermes form) for many tool calls; the parser already handled it via the shared function-XML path, but §3.1 previously described only JSON/Python bodies for Qwen, so the grammar path was undocumented (and thus non-compliant under §3/§3.7).
- Function names and XML `<parameter=…>` property names in this grammar follow the OpenAI/MCP tool-name charset (`[A-Za-z0-9_-]`, ASCII), NOT Python identifiers. This unblocks MCP-namespaced tool names such as `buzz-dev-mcp__shell` (hyphens), which previously failed the Python-identifier check and leaked the tool call as plain assistant text. The §3.3 Python-identifier rule now applies only to Python-style call bodies.
- Streaming safety (§3.5) is preserved: the incremental tool-call emitter now enforces the declared-tool allowlist, so an undeclared function name is never surfaced as a streamed `tool_calls` delta before the final fail-closed check.
- No new buyer-visible error code, no gateway/coordinator error-taxonomy change, and no change to Llama-3.3 / Harmony byte behavior.

- **v0.2.7 (2026-07-31, Qwen3-Coder function-XML grammar amendment):** Amends the §3.1 Qwen row to add the `<function=…><parameter=…>` XML body grammar (shared with Nemotron) as an accepted body alternative, and §3.3 to scope the Python-identifier rule to Python-style bodies while function-XML names use the OpenAI/MCP charset. Adds AC-62 (hyphenated-name XML parse), AC-63 (streaming undeclared-name fail-closed), and AC-64 (XML hyphenated parameter name). The change is deliberately narrow: it documents an already-implemented parser path plus a name-validation bug fix and a streaming allowlist hardening; it does not reorder §3.1 rows, does not add a modelID trigger (Qwen row predicate unchanged), does not introduce a buyer-visible error code, and does not change Llama/Harmony byte behavior. This is an **additive** §3.1 grammar addition (a new body-grammar alternative on the existing Qwen row), following the v0.2.5 Harmony-row additive precedent — NOT a §10c.1 lock-amendment: no previously-LOCKED MUST is changed or removed. The existing Qwen JSON/Python body grammar and the §3.3 Python-identifier rule are preserved verbatim; function-XML is added alongside them, so §10c.1's (a)–(d) amendment-log bookkeeping does not apply.

**v0.2.6 buyer-visible deltas (read this if you're skimming):**
- v0.2.6 reconciles SPEC-018's informative gateway timeout co-requirement and AC-15a with SPEC-002 FR-P11a C2/C2b after #760/#784: gateway `coordinator_header_timeout_seconds` remains 300 by default, but deploy validation now requires effective `non_stream_request_seconds > coordinator routing.request_timeout_s` and rejects `coordinator_header_timeout_seconds < max(coordinator_admission_seconds, effective non_stream_request_seconds)`. No tool-call wire-shape change.

**v0.2.5 buyer-visible deltas (read this if you're skimming):**
- v0.2.5 adds gpt-oss/OpenAI Harmony as a §3.1 parser family keyed by `modelID` substring `gpt-oss`.
- Harmony response parsing is token-ID based, not decoded-marker regex based: hidden `analysis` and non-tool `commentary` channels are suppressed from `message.content`; only `final` channel body tokens can become assistant content.
- Valid declared `commentary to=functions.<name>` JSON calls terminated by the Harmony call token become OpenAI `tool_calls[]`. Malformed or undeclared Harmony calls fail closed using existing `malformed_tool_call_final_json`; no hidden-channel content or successful tool call may be emitted.
- Harmony `usage.completion_tokens` counts only final-channel content token IDs. A tool-call-only Harmony completion therefore reports zero completion tokens under #743 AC-60.

- **v0.2.5 (2026-07-26, #743 Harmony governance amendment):** Appends the gpt-oss/OpenAI Harmony family row to §3.1 without reordering existing rows, updates §3.2 so token-ID sentinels alone cannot trigger parsing without a matching `modelID`, adds §3.10 for token-ID response parsing, and adds AC-57 through AC-61. The amendment is deliberately narrow: it does not introduce a new buyer-visible error code, does not widen gateway/coordinator error taxonomy, and does not change Qwen/Llama byte behavior.

**v0.2.4 buyer-visible deltas (read this if you're skimming):**
- v0.2.4 is the SPEC PR candidate.
- AC-44 timing evidence keeps the 100 ms NTP-anchored skew bound and skew-corrected p95 calculation, but no longer cites SPEC-006 as the source of that prerequisite. NTP on provider Macs and gateway hosts is a v0.2 prerequisite for AC-44 measurability.
- AC-56 and `prompt_aggregate_too_large` are deleted. Aggregate prompt admission remains bounded by AC-50 raw request body cap, AC-51 aggregate tool-result cap, AC-52 aggregate assistant-history arguments cap, AC-53 (v0.2.8: no independent message count cap), AC-54 total tool calls, and AC-55 linear validation.
- §3 now carries a local subsection-order note and an explicit §3.9 deleted stub pointing to §10c.1 Amendment 2.
- §10c.1 now states that v0.2.4 treats locked-content amendments and in-flight draft-content revisions under the same amendment discipline, with governance refinement deferred to v0.3.

- **v0.2.4 (2026-06-27, r4 polish):** Absorbs five non-blocking r4 polish findings after all r4 audit lanes returned READY TO LOCK. AC-44 removes the fabricated SPEC-006 NTP inheritance citation and makes NTP on provider Macs and gateway hosts a self-contained v0.2 prerequisite. AC-56 and its `prompt_aggregate_too_large` error code are deleted because the 6 MiB decoded-prompt cap was unreachable under the 4 MiB raw-body cap. §3 adds a subsection-order note and a local §3.9 deleted breadcrumb. §10c.1 adds a governance note that v0.2.4 applies the same (a)-(d) amendment discipline to locked-content amendments and in-flight draft-content revisions, while v0.3 may refine that distinction.

**v0.2.3 buyer-visible deltas (read this if you're skimming):**
- v0.2.3 is the codex-converged + Claude-blind-spot-absorbed lock candidate.
- v0.2.3 deletes the v0.2.1 minimal prompt-echo guard (§3.9) and ships WITHOUT prompt-echo mitigation; v0.3 owns the full guard. This is deliberate Path (a): the minimal guard was net-negative because whitespace bypass, tool-scope incompleteness, and SPEC-018 self-reading false positives made it worse than no guard.
- §10c.1 now names the lock-amendment discipline rule and amendment log. Silent scope cuts of locked invariants are non-compliant.
- Cline terminal-error coverage is split from openai-python coverage: AC-48a gates the openai-python ecosystem; AC-48b gates Cline v4.0.0 through `@ai-sdk/openai-compatible` (Vercel AI SDK) at `sdk/packages/llms/src/providers/vendors/openai-compatible.ts`.
- Streaming auto-downgrade is per-(buyer, provider), bounded by a 3-malformed-streams / 5-minute threshold and 10-minute clean recovery; one adversarial buyer cannot downgrade other buyers on the same provider.
- Aggregate prompt admission now has a 6 MiB total decoded prompt cap (`prompt_aggregate_too_large`), and AC-44 timing evidence is NTP-skew-corrected.

- **v0.2.3 (2026-06-27, blind-spot absorption):** **Load-bearing amendment:** v0.2.3 amends §3.9 (v0.2.1-introduced minimal prompt-echo guard) — DELETED. v0.2.3 ships WITHOUT prompt-echo mitigation. Residual risk: a same-family model may emit a tool call whose markup appears verbatim in untrusted prompt content (for example, `role:"tool"` content from a `read_file` of a file containing native tool-call markup). v0.3 delivers the full guard with whitespace normalization, tool-description scope coverage, Cline-shaped false-positive testing, and proven absence of self-DoS via SPEC-018-self-reading case. Rationale: the v0.2 minimal guard had three exploitable defects (whitespace bypass on single newline, scope-incomplete around `tools[]` / `function.parameters` / `function.arguments`, self-DoS on legitimate Cline `read_file` of SPEC-018.md). Shipping the minimal guard was strictly worse than not shipping a guard. Path (a) precedent: when a defense feature is found to be net-negative under realistic conditions, delete it and document residual risk explicitly. **Second load-bearing edit:** §10c.1 promotes lock-amendment discipline to a named rule and amendment log. **Mechanics:** splits AC-48 into AC-48a/AC-48b for openai-python vs Cline/Vercel AI SDK, bounds AC-45 auto-downgrade by buyer/provider attribution and recovery, skew-corrects AC-44 timing, adds total decoded prompt cap + AC-56, reframes AC-46 as buyer-side type assertion plus provider self-test, adds the quick orientation and §10a reader note, preserves AC-number stability, and updates AC-25a for SPEC-018 self-reading coverage.

**v0.2.2 buyer-visible deltas (read this if you're skimming):**
- AC-46 now requires `usage.macprovider_model_hash_observed` on every v0.2 provider response, using a `null` sentinel when the provider has no known served model hash and lowercase SHA-256 hex when known.
- `prompt_echo_blocked` is an internal plain-content fallback/log reason in v0.2, not a buyer-visible HTTP/SSE error-envelope code.
- Aggregate request-cap and linear-validation release gates are now explicit in AC-50 through AC-55: raw body, aggregate tool-result content, aggregate assistant-history arguments, message count, total assistant tool calls, and O(messages[] + tool_calls[]) cross-message validation.

- **v0.2.2 (2026-06-27, r2 absorption):** Absorbs the seven round-2 findings. AC-46 and §10d.0.1 now use a single unknown-hash contract: every v0.2 response includes `usage.macprovider_model_hash_observed`, with `null` when no provider hash is known and lowercase 64-character SHA-256 hex when known; AC-25a release evidence captures the value while Cline remains required to ignore it. `prompt_echo_blocked` is removed from the buyer-visible v0.2 error-envelope table and remains only an internal log code for plain-content fallback. Mechanical edits update the live hash-routing citation, add AC-50 through AC-55 for aggregate request caps and linear validation, explain §10d's deliverable-numbered subsections, note why §3.8 physically precedes locked §3.7, and document that `invalid_tools` is inherited from SPEC-001 / SPEC-002 request validation.

**v0.2.1 buyer-visible deltas (read this if you're skimming):**
- v0.2.1 explicitly amends the §10c v0.1.3-locked clause requiring v0.2 unknown-`model_hash` registry fail-closed behavior: registry curation is deferred to v0.3, with rationale and precedent recorded instead of a silent scope cut.
- Minimal v0.2 mitigations replace the deferred registry for this narrow Cline drop-in slice: exact-verbatim prompt-echo blocking, tightened final-close settlement gating, and passive `usage.macprovider_model_hash_observed` observation.
- Streaming final-close is now protocol-complete: accumulated arguments, `finish_reason:"tool_calls"`, normal transport terminal marker, and no post-open disconnect/error are all required before provider-positive settlement.
- Terminal streaming failures use structured v0.2 error envelopes and MUST NOT report `finish_reason:"tool_calls"`; SDK exceptions/failed streams are expected on error paths.
- Cline release evidence is split into CI-amenable transcript fixtures and a manual VS Code extension smoke; tool coverage is expressed by categories with legacy/ClineCore name mapping.
- Buyers get a non-negotiating diagnostic `X-MacProvider-Streaming-Mode` response header on every v0.2 response.
- v0.2 request/streaming DoS bounds now include aggregate request caps, linear validation, and coordinator streaming-accumulator budgets.

- **v0.2.1 (2026-06-27, r1 absorption):** Absorbs the 22 round-1 audit findings. **Load-bearing amendment:** the "§10c v0.1.3-locked clause re v0.2 model-hash registry is amended in v0.2.0/v0.2.1 to defer registry to v0.3." Rationale: narrow v0.2 scope (Cline drop-in) makes registry curation strategically premature, and a binary-baked stub registry does not add real security value without curation governance. Precedent: locked invariants are NOT immutable, but they require an explicit named amendment with rationale; this is the first such amendment in SPEC-018. In lieu of the registry, v0.2.1 adds the §3.9 minimal prompt-echo guard, tightens §8.4.2 final-close, and adds AC-46 passive model-hash binding observation. **Second explicit lock amendment:** the duplicate v0.2 additive §3.7 heading is renumbered to §3.8 so locked §3.7 "Adding a new family" remains unambiguous. **Money path:** final-close failure now includes missing terminal argument state, missing `finish_reason:"tool_calls"`, missing transport completion marker, or any provider disconnect/timeout/relay/auth/truncation after incremental-open; all such paths are `FaultBreakerQualifying`, zero provider-positive credits, no receipt, and no sticky-route success write. **Streaming safety:** terminal error SSE events MUST NOT carry `finish_reason:"tool_calls"` and SDKs are expected to raise/failed-stream rather than deliver dispatchable tool calls. **Mechanics:** canonicalizes missing `tool_call_id` to `invalid_tool_call_id`, scopes AC-14/AC-8/AC-9 to v0.1.x, adds §10d reader/Cline rationale notes, updates v0.2 code citations, makes renderer fixtures implementation-verifiable against upstream Qwen3/Llama-3.3 chat templates, replaces placeholder SSE IDs, splits AC-25, instruments AC-44, adds `X-MacProvider-Streaming-Mode`, thickens v0.2 error envelopes, adds aggregate request/streaming budgets, and clarifies buyer-fabricated history as prompt data rather than provider provenance.

**v0.2.0 buyer-visible deltas (read this if you're skimming):**
- v0.2 is the narrow "Cline drop-in works" release: Cline is the release-gate framework; other OpenAI-wire frameworks remain expected-compatible observation, not release blockers.
- AC-14 transitions from provider-side `unsupported_tool_messages` error path to success path: valid `role:"tool"` messages and assistant-history `tool_calls[]` are accepted and rendered into the model's native tool prompt template.
- §8.4 gains a v0.2 split for token-incremental streaming: incremental-open permits buyer-visible streaming; final-close gates money-path settlement; no withdrawal to plain content is allowed after a tool-call delta is emitted.
- Response-side `function.arguments` caps rise from the v0.1.5 256 KiB DoS bound to 1 MiB per call and 2 MiB per response, with UTF-8 byte counting on the final unescaped argument string.
- Streaming is default for Cline-targeted compatible models, with an operator kill switch forcing buffered-to-end behavior and per-provider auto-downgrade on malformed incremental streams.
- Multi-turn `tool_call_id` validation is format-only and stateless: provider-emitted IDs keep `^call_[a-f0-9]{32}$`; request-accepted IDs use `^call_[A-Za-z0-9]{16,64}$` plus in-request cross-message consistency.
- v0.3 candidates are explicitly deferred: model-hash registry, prompt-echo guard, and structured `usage.macprovider_malformed_tool_call` exposure.

- **v0.2.0 (2026-06-27, narrow Cline-drop-in draft):** Adds the minimum surface required for "point Cline at macprovider and complete a real multi-turn coding session" on top of locked v0.1.5. **Multi-turn:** AC-14 is closed by requiring the phase3 provider to accept `role:"tool"` messages and assistant-history `tool_calls[]`, preserve `tool_call_id` / `tool_calls` through request parsing, validate the in-request graph, and render prior assistant tool calls plus tool results into the selected model family's native chat-template markup. Current rejection paths are `phase3-binary/Sources/macprovider-cli/ModelRuntime.swift:909`, call sites `:353` and `:403`, with exact rejects at `:924` and `:931`; `ChatCompletionRequest.swift:194` / `:202` already validate the structured shapes but `ChatMessage` at `:175` must preserve fields that are currently lost before `request.messages.map { $0.mlxMessage }` at `ModelRuntime.swift:374`, `:428`, and `:513`. **Family renderer:** adds a v0.2 tool prompt-template profile for the input render direction, separate from §3.1 output parser-family selection; v0.2 keys it by modelID-match per §3.2, while the v0.3 registry candidate will move it to verified `model_hash`. **Request caps:** `role:"tool"` content is capped at 256 KiB UTF-8 bytes per message with HTTP 413 `tool_result_too_large`; assistant-history `function.arguments` is capped at 1 MiB with HTTP 413 `tool_call_arguments_too_large`. **Receipts:** no schema change; `PromptCanonicalizer.swift:5` already canonicalizes `messages`, including `tool_call_id` and `tool_calls` at `:31`, but v0.2 requires regression tests proving `prompt_hash` changes when those fields change. **Streaming:** promotes token-incremental OpenAI-style `tool_calls[].function.arguments` deltas, keyed by `index`, with first delta carrying `id` / `type` / `function.name` and later deltas carrying argument fragments. §8.4 is extended with incremental-open, final-close, and no-withdrawal rules; the current coordinator validator at `phase4-coordinator/internal/buyer/server.go:2674` is incompatible with OpenAI incremental fragments and must be replaced for both `forwardWSStreaming` (`server.go:2103`, buyer byte write at `:2149`) and `forwardStreaming` (`server.go:2279`). **Money path:** buyer-visible streaming commit happens at incremental-open, while provider-positive settlement commits only after final-close; mid-stream cap-cross or final-close failure remains `FaultBreakerQualifying` with zero provider-positive credits through existing `phase4-coordinator/internal/buyer/billing_recorder.go:176` and `phase4-coordinator/internal/billing/formula.go:112`. **Argument caps:** replaces the v0.1.5 response-side 256 KiB DoS bound with public v0.2 constants `1_048_576` bytes per call, `2_097_152` bytes per response, and depth `32`, identical at parser and coordinator. **Forward compatibility:** extends AC-23 with AC-23s streaming regression using `openai==2.44.0`, and adds §10c cap invariants that future v0.2.x may raise but not lower the caps or change the inclusive UTF-8 unescaped counting domain. **Deferred:** model-hash registry, prompt-echo guard, and structured `usage.macprovider_malformed_tool_call` remain v0.3 candidates only; v0.2 may use internal failure reasons for logs and terminating SSE error frames but does not expose the v0.3 usage schema.

- **v0.1.5 (2026-06-27, code r5 polish — 1M absorbed):** Code lane round-5 caught the single residual MEDIUM from v0.1.4's AC-23 baseline-version alignment: §10c at line 440 still said "v0.1.2-baseline parser" while AC-23 at line 396 had been correctly updated to "v0.1.3-baseline parser pinned by `tools/version-pins/openai-python-spec-018-v0_1_3-baseline.txt`." This was precisely the baseline-version drift v0.1.4 set out to close — surgical s/v0.1.2-baseline parser/v0.1.3-baseline parser/ at §10c + cross-reference to the pin file. Code r5 verified all r4 absorptions otherwise CONFIRMED (M-1 AC-23 obligation clear; M-2 §1.1 #4 model_hash overclaim closed; m-1 stale mixed-sentinel reference dropped; m-2 §8.4 v0.1.2 → v0.1.3 cleaned). v0.1.5 is the codex code-lane lock candidate.

- **v0.1.4 (2026-06-27, code r4 + critic r2 polish — 2M + 3m absorbed):** Code lane round-4 caught two MEDIUMs introduced in v0.1.3: (M-1) AC-23 referenced a `tools/version-pins/openai-python-spec-018-v0_1_2-baseline.txt` file that does not exist in the repo — v0.1.4 commits the file as an IMPL-prompt obligation enumerated in §1.2, removing the mechanical-verifiability gap. (M-2) §1.1 #4 parenthetical overclaimed v0.1 model_hash protection — "model_hash is verified by SPEC-008, so a malicious provider cannot advertise a tool-capable family while serving different weights" — but v0.1 does NOT bind model_hash to parser family (that's v0.2 §10a #2). v0.1.4 reworded §1.1 #4 to clarify SPEC-008 verifies the loaded weights but does NOT yet gate parser family selection in v0.1; the closure of the malicious-provider case is a v0.2 deliverable. Three MINORs absorbed: §10a #5 dropped stale "mixed sentinels" from the parse-failure category list (the rule was dropped in v0.1.3 per H-3); §8.4 source-citation block now says "v0.1.3 IMPL prompt" not "v0.1.2"; AC-23 baseline-pin filename updated to `openai-python-spec-018-v0_1_3-baseline.txt` for consistency with §10c's v0.1.3 wire-shape protection. Critic r2 + Security r4 + (revised) Code r4 collectively READY TO LOCK. Round narratives: `specs/SPEC-018-critic-r2-audit.md`, `specs/SPEC-018-code-r4-audit.md`, `specs/SPEC-018-security-r4-audit.md`.

**v0.1.3 buyer-visible deltas (read this if you're skimming):**
- §3.6 mixed-sentinel rule **dropped entirely** — was a buyer-prompt DoS vector for any Qwen-Coder workflow discussing Llama tokenizer; §3.2 modelID-match-required closes the cross-family bypass on its own
- §1 OpenAI-wire framework list corrected — removed Claude Code (speaks Anthropic Messages API natively) and Cursor IDE chat (proprietary backend), keeps the 5 actually-OpenAI-wire frameworks
- AC-23 forward-compatibility regression test reworked to actually test the §10c invariant (was a tautology in v0.1.2)
- AC-24 added — coordinator request-side pass-through verification at the WS frame layer
- §10a #2 model-hash override clause hardened — requires buyer-consent header + mandatory response field; operator-only overrides without buyer consent are non-compliant

- **v0.1.3 (2026-06-27, Claude blind-spot absorption — critic 3H + 5M + narrative 5m + Qs):** Critic adversarial-verifier lane found 3 lock-blocking HIGH issues codex's four lanes missed. **H-1 absorbed:** AC-23 was a tautology (replayed v0.1.2 fixtures with v0.1.2 parser → couldn't fail). Reworked to capture vN.M responses and parse with v0.1.2 parser. **H-2 absorbed:** §1 named "Claude Code, Cursor" as OpenAI-shape frameworks; both speak proprietary / Anthropic wires. Removed across §1, §1.1, §10a #1, §11 Q1 + replaced with accurate 5-framework list. **H-3 absorbed:** §3.6 mixed-sentinel rule was a DoS vector — any prompt containing `<|python_tag|>` would suppress legitimate Qwen tool calls. Dropped §3.6 mixed-sentinel pre-detection, AC-22, IMPL delta #2 (mixed-sentinel). §3.2 modelID-match-required closes the cross-family bypass on its own. **5 MEDIUMs absorbed:** M-1 JSON depth/byte cap in §8.4 + §3.4 (DoS via 100k-deep nested objects); M-2 operator-override loophole in §10a #2 replaced with buyer-consent header + mandatory response field; M-3 §6 pass-through MUST gets AC-24 verification at WS frame layer; M-4 §10c id value format protection (call_ prefix); M-5 §2.3 sorted-keys recursive at every depth (SPEC-015 receipts binding). **Narrative 5 MINORs absorbed:** m-1 change log gets buyer-visible bullets at top; m-2 Status line gets descriptive parenthetical; m-3 §3.2 rationale gains "modelID is self-declared; model_hash is verified" sentence; m-4 §3 "family-family priority" typo fixed; m-5 §1 IMPL-prompt scaffolding moved to new §1.2. **Critic Qs pinned:** AC-16b "passes" verb (Q-1); `null` vs missing arguments distinction (Q-2); §3.6 dropped per H-3 (Q-3). **Narrative Q absorbed:** §10a #2 v0.2-MUST clause relocated to §10c as v0.1.3-locked v0.2 invariant (Narrative Q-1). Round-narrative: `specs/SPEC-018-critic-blindspot-audit.md`, `specs/SPEC-018-product-narrative-blindspot-audit.md`. Next: re-fire codex code + security lanes only against v0.1.3 (architect / PD already lock-ready and unchanged by these edits).
- **v0.1.2 (2026-06-27, round-2 audit polish):** Round-2 returned 0 CRITICAL + 0 HIGH across all 4 lanes; product-design + security both READY TO LOCK; architect + code returned 5 MEDIUMs that v0.1.2 absorbs. §3.1 Qwen2.5/Qwen3-native and Qwen-coding-tuned rows collapsed into one "Qwen (2.5 / 3 / coder variants)" row with predicate `modelID` substring `qwen2.5` OR `qwen3` — closes Arch M-1 table-order ambiguity AND Code Q-3 Qwen3 detection gap. §2.3 "SDKs MUST JSON-parse and schema-validate before execution" removed — that obligation is SPEC-018's external-client concern, not response-synthesis (Arch M-2); buyer-side validation guidance lives in §1 + AC-20 only. §1 enumerates 3 IMPL deltas (§3.2 modelID-match, §3.6 mixed-sentinel fallback, §8.4 commit-worthy validator). §3.6 mixed-sentinel now in §1's IMPL-delta list (Code M-1). §7 lowercase informative voice (Arch m-1). §8.4 + AC-21 tighten `function.arguments` to "JSON-object string" not just parseable (Sec m-1); citation relabeled as "current commit-signal path to patch" (Code M-3). §5 disambiguated — `function.arguments` cap is §10a #7 v0.2-gating, `max_tool_calls` is §10b future (Sec m-2). §10a #2 citation corrected to `provider.go:132-133` + `:1001-1052` (Code M-2), buyer-facing sentence added (PD m-2), v0.2 unknown-hash fail-closed requirement added (Sec Q-1). §10 adds additive v0.2 invariant (PD Q-1). §1 narrowly defines "certificate" as AC-16a + AC-16b evidence (PD m-1). §11 Q1 reframed as v0.2 product decision (PD Q-2). Round-2 narrative: `specs/SPEC-018-r2-audit.md`; per-lane: `specs/SPEC-018-{architect,code,security,product-design}-r2-audit.md`.
- **v0.1.1 (2026-06-27, round-1 audit absorption):** Re-scoped from "Ring-1 product" to "first-turn OpenAI tool-call wire-shape compatibility certificate" after PD C-1 + Architect M-3 found Ring-1 framing did not survive turn 2 of any real agent session. §3 detection grammar tightened to require `modelID` substring match (Security C-1 (a)) — content-sentinel-only detection is no longer normative. §1 adds buyer-side validation obligation (Security C-1 (b)). §10 split into §10a "Required for full Ring-1 product (v0.2 targets)" — multi-turn provider acceptance, model-hash → family registry leveraging the live SPEC-008/SPEC-011 `model_hash` infrastructure, prompt-echo guard, token-incremental streaming promotion, structured `malformed_tool_call` signal — and §10b "Future enhancements" — structured output, prefix-cache signaling (SPEC-006 header-allowlist allocation required, no concrete header reserved), `max_tool_calls` cap, SDK examples. §7 made informative; gateway YAML normative authority returned to SPEC-002 / SPEC-006. §8.4 adds commit-worthy delta minimal-shape validation (Security H-1). Multiple AC reshuffles (split, parametric, scope). Round narrative: `specs/SPEC-018-r1-audit.md`; per-lane findings: `specs/SPEC-018-{architect,code,security,product-design}-r1-audit.md`.
- **v0.1 (2026-06-27, initial draft):** Post-hoc ratification of cf2f135, c823a96, and 7b8b1be as the network's tool-calling baseline. Superseded by v0.1.1 round-1 absorption.

## 1. Scope

SPEC-018 defines OpenAI-compatible tool-calling wire compatibility for provider-side response synthesis on the macprovider network.

**v0.1 product surface: a first-turn OpenAI tool-call wire-shape compatibility certificate.** "Certificate" here is defined narrowly: AC-16a + AC-16b first-turn-parse evidence. It is NOT a certification of full agent-framework integration or multi-turn agent loop completion. A buyer MAY point an OpenAI-shaped client at the buyer-side gateway and receive a single assistant tool-call response that the client can parse without macprovider-specific response adapters. v0.1 does NOT certify full multi-turn client-side agent loops; the current phase3 provider rejects `role: "tool"` messages and assistant-history `tool_calls[]` with HTTP 400 `unsupported_tool_messages` (AC-14). Full client-side agent loop support — what users running OpenAI-wire-native frameworks like Cline, Aider, OpenCode, Continue, Vercel AI SDK, LangChain (`ChatOpenAI`), LlamaIndex (`OpenAI` LLM), Pydantic-AI (`OpenAIModel`), or n8n (OpenAI node) actually need — is the v0.2 deliverable per §10a. **Not included** in v0.1 or v0.2's wire surface: Claude Code (speaks the Anthropic Messages API natively — `/v1/messages` with `content` blocks and `tool_use`), Cursor IDE chat (proprietary backend), Zed AI assistant (proprietary), or any framework whose tool-calling wire is not OpenAI `chat/completions` with `tool_calls[]`.

The agent loop runs on the buyer's machine. The model runs on the seller. The network is the marketplace and transport.

A macprovider seller MUST emit OpenAI-wire-compatible `tool_calls[]` when a supported model output grammar produces tool calls under the §3 detection rules and a request supplies enabled tools.

A macprovider seller MUST NOT execute tools on behalf of the buyer. The seller's job ends at emitting the `tool_calls[]` array.

**Buyer-side validation obligation (Security C-1 (b)):** Emitted `tool_calls[]` reflect the underlying model's output as parsed by §3 detection grammars. macprovider does NOT semantically validate `tool_calls[].function.name` or `function.arguments` against the buyer's tool policy or intent. Buyer-side agent frameworks MUST validate emitted tool calls against agent policy before executing them. Treat emitted tool calls with the same trust posture you would apply to a model running on local hardware: parsed output, not provider-verified intent.

The following products are out of scope for SPEC-018 entirely:

- Ring 2: provider-side agent execution, where a provider runs the agent loop locally with sandbox, filesystem, shell, or network egress authority. That product is reserved for SPEC-019.
- Ring 3: provider-hosted MCP servers reachable from the model's tool loop. That product is reserved for SPEC-020.

SPEC-018 v0.1.3 ratifies the as-built response-synthesis behavior in `phase3-binary/Sources/macprovider-cli/ToolCallParser.swift`, `OutputCanonicalizer.swift`, `ModelRuntime.swift`, `HTTPServer.swift`, `InferenceRelay.swift`, coordinator relay pass-through, and gateway pass-through, with two normative deltas vs the as-built that the v0.1.3 IMPL prompt will patch (enumerated in §1.2). All other §2–§8 behavior is post-hoc ratification.

### 1.1 Known v0.1 limitations (single user-facing callout)

A buyer or operator reading this SPEC should know up front that v0.1 has the following user-visible limitations. These are not bugs; they are scope. Each is closed in §10a as a v0.2 deliverable.

1. **First-turn only.** `role:"tool"` messages and assistant-history `tool_calls[]` are rejected at the provider boundary (AC-14). A real agent session running Cline / Aider / OpenCode / Continue against macprovider will succeed on turn 1 and fail on turn 2.
2. **Buffered-to-end streaming for tool calls.** When streaming is enabled with tool-enabled requests, the tool-call SSE event fires only after generation completes. Users see a pause, then the complete tool call, instead of token-incremental `arguments` deltas (§4, Q1).
3. **No structured `malformed_tool_call` signal.** Parse failures fall back to plain assistant content (§5). Buyers cannot programmatically distinguish "normal model text" from "recognized tool-call parse failed."
4. **No model-hash-bound grammar selection.** v0.1 selects parser grammar by `modelID` substring match (§3, §10a v0.2 target). A provider whose advertised modelID matches a declared family is trusted at the modelID level; cryptographic binding of the loaded model hash to which parser family runs is a v0.2 deliverable. (modelID is a self-declared string the provider chooses freely. The SPEC-008 Pillar A + SPEC-011 v0.5 `model_hash` infrastructure already in production verifies the bytes of the loaded weights, but v0.1 does NOT yet bind that verified hash to which parser family is selected — a malicious provider can advertise a tool-call-capable Qwen modelID while loading entirely different weights whose `model_hash` SPEC-008 happens to register. v0.2 §10a #2 adds the `model_hash` → family registry on top of the existing infrastructure to close this; v0.1 mitigation is the buyer-side validation obligation in §1 + AC-20.)
5. **No prompt-echo guard.** A model that echoes hostile tool-call markup from a poisoned prompt is not rejected by the parser; the buyer-side validation obligation in §1 is the v0.1 mitigation, with a normative parser-side guard committed to §10a v0.2.

### 1.2 v0.1.3 IMPL prompt scope (author-facing, not buyer-facing)

This subsection enumerates the deltas between v0.1.3's normative content and the current as-built code — the v0.1.3 IMPL prompt MUST patch these before SPEC-018 v0.1 is considered ratification-equivalent.

**Two normative deltas vs the as-built:**

1. **§3.2 `modelID`-match-required.** As-built (`phase3-binary/Sources/macprovider-cli/ToolCallParser.swift:482-487`) uses OR-based detection (modelID substring match OR raw output sentinel). v0.1.3 normative: modelID match required; sentinel-only detection MUST fall back to plain content. AC-19. Tests in `phase3-binary/Tests/macprovider-cliTests/ToolCallParserTests.swift:46-57` will need updating alongside the parser patch.
2. **§8.4 commit-worthy delta validator.** As-built `hasOpenAIDeltaSignal` (`phase4-coordinator/internal/buyer/server.go:2482-2605`) commits on any non-empty `tool_calls[]` array. v0.1.3 normative: commit-worthy only if delta validates as minimal OpenAI shape AND `function.arguments` JSON nesting depth ≤ 32 AND byte length ≤ 256 KiB (per §8.4 / AC-21). New coordinator test required that rejects `[{}]`, `{"function":{"arguments":"[]"}}`, and 100k-depth nested objects, while accepting only the minimal valid delta. The §3.4 parser-side duplicate validator MUST apply the same depth / byte caps.

**AC-23 baseline-pin file obligation (v0.1.4 addition).** The IMPL prompt MUST commit `tools/version-pins/openai-python-spec-018-v0_1_3-baseline.txt` to the repo root, containing the exact `openai` Python SDK semver pinned as the v0.1.3 wire-shape baseline (the version current at v0.1.3 lock time). AC-23's forward-compatibility regression depends on this file being mechanically reproducible from the repo, not on tribal knowledge of "which OpenAI SDK version was current."

**AC-20 documentation obligations** — the IMPL prompt MUST add the buyer-side validation obligation phrase ("emitted `tool_calls[]` reflect model output, not provider-verified intent; buyer-side agent frameworks MUST validate before execution") to:
- `README.md`
- `examples/tool_calling_demo.py`
- `test/integration/tool_calling/README.md:38-53`
- `test/integration/tool_calling/openai_tool_call_e2e.py:78-85`

**New AC-24** (coordinator request-side pass-through verification) requires a new unit test at the WS-frame layer asserting byte-equivalence between buyer-supplied request-side `tool_calls[]` / `tool_call_id` field bytes and the coordinator's outbound `InferenceRequest` frame.

**Note (v0.1.2 → v0.1.3 delta):** v0.1.2 had a third IMPL delta — §3.6 mixed-sentinel fallback — that is **dropped in v0.1.3**. §3.6's mixed-sentinel pre-detection rule was a buyer-prompt DoS vector (any prompt containing `<|python_tag|>` would suppress legitimate Qwen tool calls); §3.2 modelID-match-required closes the cross-family bypass on its own without the false-positive cost. No parser change required for this category.

## 2. Response Wire Shape: Non-Streaming

When provider-side parsing produces one or more tool calls, the buyer-visible HTTP response MUST be an OpenAI chat-completions response.

The response MUST contain:

- `choices[0].message.role = "assistant"`.
- `choices[0].message.content = null` in the v0.1 as-built provider when any `tool_calls` are present.
- `choices[0].message.tool_calls`, an array of tool-call objects.
- `choices[0].finish_reason = "tool_calls"`.

Each `tool_calls[]` object MUST have:

- `id`: an opaque string.
- `type = "function"`.
- `function.name`: the parsed function name.
- `function.arguments`: a JSON-encoded string, not a JSON object.

This shape is implemented in `phase3-binary/Sources/macprovider-cli/HTTPServer.swift:776-828`, `phase3-binary/Sources/macprovider-cli/InferenceRelay.swift:566-615`, and `phase3-binary/Sources/macprovider-cli/OutputCanonicalizer.swift:16-38`.

### 2.1 ID Generation

For each parsed tool call, the provider MUST mint an ID of the form:

```text
call_<uuid-hex-lowercase-without-hyphens>
```

The v0.1 as-built implementation uses Swift `UUID().uuidString`, removes hyphens, lowercases the result, and prefixes it with `call_`.

IDs are non-deterministic (≥122 bits of entropy from the platform UUID generator). A retry of the same model output is not required to reproduce the same IDs. Implementations MUST NOT use an incrementing per-response scheme if that scheme can collide across calls in the same response.

Source: `phase3-binary/Sources/macprovider-cli/ToolCallParser.swift:59-75` and `phase3-binary/Sources/macprovider-cli/ToolCallParser.swift:77-94`.

### 2.2 Multi-Call Ordering

When the underlying model output contains N recognized tool calls, the provider MUST preserve textual order. `tool_calls[0]` MUST correspond to the first recognized call in the model output, `tool_calls[1]` to the second, and so on.

**AMENDED v0.2.9:** The N-call preservation rule applies when `parallel_tool_calls` is `true`. When the field is omitted or `false`, the turn is serial: after the first complete valid declared tool (complete JSON object or closed function-XML, within byte/depth caps), the provider MUST stop generation, emit `finish_reason:"tool_calls"` and the transport terminal marker, drop leftover markup, and MUST NOT synthesize further `tool_calls[]` from later text in that turn. A non-boolean `parallel_tool_calls` is HTTP 400 `invalid_request`. Incomplete or undeclared markup MUST NOT trigger serial stop.

**AMENDED v0.3.3:** a Qwen §3.1 bare-call output is a complete valid call
for the serial stop once the output so far is itself a complete bare-call
output that the final parse accepts (every body closed, declared names, every
`<tools>` wrapper closed). The stop leaves the held text unchanged; the final
parse returns its first call.

**AMENDED v0.2.12:** §3.11 guaranteed `required`/named turns withhold and validate the complete generation instead of stopping at the first parsed call. Their serial policy requires exactly one call in the complete output. Ordinary `auto` retains the v0.2.9 behavior above.

Source: `phase3-binary/Sources/macprovider-cli/ToolCallParser.swift:29-50`; locked by `phase3-binary/Tests/macprovider-cliTests/ToolCallParserTests.swift:21-30`; serial stop `phase3-binary/Sources/macprovider-cli/ModelRuntime.swift` and `phase3-binary/Sources/MacProviderCore/ChatCompletionRequest.swift`. Registers `SPEC-018-R004`.

### 2.3 `arguments` String Encoding

The provider MUST emit `function.arguments` as a string containing a JSON object.

The v0.1 canonicalization rules are:

- **Missing `arguments` or `parameters`** (key absent from the parsed object) MUST serialize as `{}` (empty-object string). This is the "model emitted a function call with no arguments" path.
- **Explicit `null` arguments** (key present, value is JSON `null`) MUST NOT produce a tool call; the response falls back to plain assistant content. (The distinction between key-absent and key-present-null is normatively meaningful: a model emitting `null` is treated as a parse failure, not as "empty arguments." A model that intends zero-argument calls SHOULD emit no `arguments` key.)
- JSON object arguments decoded from a structured object MUST be serialized with **keys sorted recursively at every depth** (nested objects' keys are also sorted), no insignificant whitespace, and without escaping `/`. The recursive sort is required for SPEC-015 v0.3 receipt canonical-output binding (per AC-17): a non-recursive sort would produce a wire bytestring that disagrees with the receipt's canonicalized hash for any tool call with nested-object arguments.
- JSON string arguments MUST be validated as a JSON object and MUST be emitted byte-for-byte as supplied by the model after validation. (Validation-only — not re-canonicalized. The buyer-side validation obligation in §1 + AC-20 covers downstream parsing and schema validation; SPEC-018 imposes no normative SDK requirement.)
- Python-style keyword arguments MUST be converted to a JSON object string with keys sorted recursively at every depth, no insignificant whitespace, and without escaping `/`.
- Non-object argument values (JSON arrays, scalars, etc.) MUST NOT produce a tool call; the response falls back to plain assistant content.

Source: `phase3-binary/Sources/macprovider-cli/ToolCallParser.swift:238-264`, `phase3-binary/Sources/macprovider-cli/ToolCallParser.swift:96-123`, and `phase3-binary/Sources/macprovider-cli/ToolCallParser.swift:169-188`.

### 2.4 Content Interleaving

The parser can collect prose outside tool-call delimiters as cleaned content. The v0.1 provider runtime discards that cleaned content whenever at least one tool call is parsed and returns tool calls only. Therefore, when the model emits prose before, between, or after recognized tool calls, the buyer-visible non-streaming message MUST contain `content = null` and the parsed `tool_calls[]`.

**AMENDED v0.3.0:** prose between or after GLM/Gemma envelopes is dropped without discarding the calls. Prose the model writes *before* its first recognized call is kept: the non-streaming message carries it (trimmed) as `content` next to `tool_calls[]`, and a stream delivers it as content deltas before the first tool-call delta. Prose between or after calls is still dropped; `content` is `null` when there is no leading prose.

Source: parser behavior in `phase3-binary/Sources/macprovider-cli/ToolCallParser.swift:29-50`; runtime discard in `phase3-binary/Sources/macprovider-cli/ModelRuntime.swift:826-839`; response emission in `phase3-binary/Sources/macprovider-cli/HTTPServer.swift:819-828`.

## 3. Detection Grammar

The provider does not receive structured tool calls from the underlying MLX model. It receives plain text and parses recognized model-family output grammars.

**§3 is the normative source of truth for v0.1 model-family tool-call grammars.** The implementation source is the implementation of this section. Any detector, sentinel, modelID match, grammar path, or multi-family priority not represented in §3 is non-compliant until a SPEC-018 version bump.

**Subsection note**: §3 numbering is non-sequential (§3.1–§3.6, then §3.8, then §3.7) by intentional v0.2.1 lock-amendment (§3.8 inserted before §3.7 to avoid moving locked v0.1.5 content). §3.9 (v0.2.1-introduced minimal prompt-echo guard) was DELETED in v0.2.3 — see §10c.1 Amendment 2.

### 3.1 Family table

| Grammar | Selected when | Body grammar | Argument field | Source |
|---|---|---|---|---|
| `qwen` | template format `json`, `xml_function` or `qwen3_5`; family fallback `qwen2.5`, `qwen3`, `nemotron-3` | ONE OF: `<tool_call>{...}</tool_call>` JSON body; `<tool_call>name(key=value, ...)</tool_call>` Python-style call; OR the `<function=name><parameter=key>value</parameter></function>` XML body (Qwen3-Coder, Qwen3.5+, Nemotron-3), with or without the enclosing `<tool_call>`. JSON first, then Python-style, then function-XML. v0.3.1: an output made only of `{"name","arguments"}` bodies without tags (optionally inside one `<tools>`…`</tools>` wrapper, or, v0.3.2, a sequence of closed non-empty wrappers), each with exactly those keys, a declared name and an object `arguments`, is a call (Qwen2.5-Coder). v0.3.2, every grammar under `tool_choice` `auto`: an exact repeat (same name, same canonical arguments) within one reply is dropped, and at most 128 calls per reply are kept in generated order. v0.3.27: an opener inside Markdown code, on a blockquote line or inside an open quotation is quoted text, not a call (`QuotedCallMarkup`). | `arguments` (JSON), keyword args (Python-style), `<parameter=…>` keys (XML, typed per §3.3) | `ToolCallParser.parseQwenToolCalls` |
| `glm` | template format `glm4`; family fallback `glm-4.5`…`glm-4.7`, `glm-5` | `<tool_call>NAME<arg_key>K</arg_key><arg_value>V</arg_value>…</tool_call>`, one envelope per call; the final envelope may end at the end of output without `</tool_call>` when its pairs are complete. v0.3.12: a `<tool_call>` followed by another `<tool_call>` before any `</tool_call>` opens no call; the envelope starts at the last opener before its close, and the text before it is prose. A final envelope without `</tool_call>` that holds a second opener still fails closed. v0.3.13: envelopes parse one at a time; a stray `</arg_value>` after the name when an argument pair follows and `<arg_key>K=V</arg_value>` are repaired, except in a last-opener slice; an envelope that still fails, is undeclared or fails its schema is dropped and the rest stand; a byte-cap overflow fails the whole output closed; call markup never reaches `content`, streamed or not. v0.3.27: an opener inside Markdown code, on a blockquote line or inside an open quotation is quoted text, not a call (`QuotedCallMarkup`). v0.3.29: a turn with no prose whose every call was dropped fails (§3.1.1). | `<arg_key>` keys. A value whose declared type is `string` is literal text; any other declared type must be strict JSON of that type; an undeclared value is JSON when it parses, else text. v0.3.28: the declared types are read from `type` (a name or a list of names), else from the `type` of each `anyOf` / `oneOf` branch. When those types less `null` are exactly `string` (`"string"`, `["string","null"]`, `anyOf` of `string` and `null`) the value is a declared string: literal text, except that `null` (after trimming whitespace) is JSON null when `null` is among the types (OpenAPI `nullable: true` beside `type` adds it); the template writes a None argument as `null`. A plain `string` keeps `null` as text. The forced-choice grammar writes every declared string raw by the same rule. A branch without a `type` or a mixed union (`["string","integer"]`) is not a declared string: a single-name `type` is typed as above, anything else as undeclared. | `ToolCallParser.glmCall`, `ToolCallParser.declaredStringAcceptsNull` |
| `llama3` | template format `llama3`; family fallback `llama-3.1`, `llama-3.2`, `llama-3.3` | One or more JSON objects `{"name", "parameters"}` ending the output, `;`-separated, optionally after `<|python_tag|>` and before `<|eom_id|>`/`<|eot_id|>`. A JSON object without a string `name` and an object `parameters`/`arguments` is content. | `parameters` (`arguments` accepted) | `ToolCallParser.parseLlama3Calls` |
| `gemma4` | template format `gemma4`; family fallback `gemma-4` | `<|tool_call>call:NAME{key:value,…}<tool_call|>` with strings as `<|"|>…<|"|>` and brace-form objects/arrays | keys of the brace object; strings `<|"|>`-delimited at any depth; duplicate keys, trailing text, depth over 32 or a declared-type mismatch fail closed | `GemmaToolCallBridge` (bounded dialect parser) |
| `dsml` | family fallback `deepseek-v4` (the family has no Jinja template; §3.12) | `<｜DSML｜tool_calls>` holding one or more `<｜DSML｜invoke name="NAME">…</｜DSML｜invoke>`, each a list of `<｜DSML｜parameter name="KEY" string="true\|false">VALUE</｜DSML｜parameter>`; several blocks may follow each other; the last block may end at the end of output without its close when its invokes are complete; whitespace between markup is free. | `<｜DSML｜parameter>` names. A declared non-string type must parse strictly as that type under either string flag. Otherwise, `string="true"` values are literal text; `string="false"` values are typed as GLM values. Duplicate names, a flag other than `true`/`false`, an unclosed parameter or invoke, or a declared-type mismatch fail closed. | `ToolCallParser.parseDSMLCalls` |
| `lfm2` | template format `lfm2`; family fallback `lfm2.5-24b-a2b` | `<|tool_call_start|>[NAME(key=value, ...), ...]<|tool_call_end|>`; complete nonempty list, ASCII Python identifiers for function names and keyword names; quoted strings and bounded JSON values, plus Python `True`, `False`, `None`; no expressions, positional arguments, duplicate keys, incomplete delimiters or trailing non-whitespace after the envelope. Preserve leading prose. | keyword arguments converted to a strict JSON object without rounding numeric literals; depth32 and existing per-call/per-response byte limits apply. | `LFMToolCallParser` |
| `minimax` | family `minimax-m3` / `minimax_m3` (v0.3.18), which wins over the template format the runtime infers (`json`); no template format maps to it | `]<]minimax[>[<tool_call>` holding one or more `]<]minimax[>[<invoke name="NAME">…]<]minimax[>[</invoke>`, each a list of `]<]minimax[>[<KEY>VALUE]<]minimax[>[</KEY>`; a mapping value is nested elements and a list value is `]<]minimax[>[<item>` elements; then `]<]minimax[>[</tool_call>`. Whitespace between elements is free. As for `glm` (v0.3.12, v0.3.13, without the repairs): invokes parse one at a time and a failing, undeclared or schema-failing one is dropped while the rest stand; a byte-cap overflow fails the whole output closed; a wrapper whose opener repeats before its close starts at the last opener; a final wrapper without its close keeps only complete invokes and fails closed when it holds a second opener; text outside wrappers is prose; namespaced markup never reaches `content`, streamed or not; v0.3.29: a turn with no prose whose every invoke was dropped fails (§3.1.1). Calls inside a §3.12 reasoning block are not calls. | element keys (top level: the `<parameter=…>` charset). Scalars are typed as `glm` values. A declared string (the `glm` rule, v0.3.28) is literal text, `null` included even when nullable, unlike `glm`: the template skips a None argument and never writes `null` for it. The forced-choice grammar writes every declared string raw. A mixed type list holding `string` keeps text, `null` included, and a nullable non-string type reads `null` as JSON null; nested elements become an array when declared `array` (or, undeclared, when every child is `item`), else an object; an empty value is `""`, `[]` or `{}` by declared type. Depth over 32 and duplicate keys fail the call. | `ToolCallParser.parseMiniMaxCalls` |
| `inkling2` | family `inkling-2` / `inkling2` (v0.3.20), which wins over the template format the runtime infers; no template format maps to it | One or more call frames `<|message_model|>NAME<|content_invoke_tool_json|>` + a JSON object `{"name":NAME,"args":{…}}` + `<|end_message|>`, as the template writes a history call; an empty header takes the JSON name. Frames parse one at a time: a frame whose JSON fails, whose name differs from a nonempty header, whose `args` is not an object, or whose name is undeclared is dropped while the rest stand; a frame cut before its JSON closes is dropped, and its JSON is read only up to the next `<|end_message|><|message_model|>` (v0.3.24); a complete object that only omits the `,"` before `args` (`{"name":NAME"args":{…}}`, NAME equal to the nonempty header) is read as if it were there (v0.3.24); a byte-cap overflow fails the whole output closed. Text frames before the first call are prose; frame markers never reach `content`, streamed or not; v0.3.29: a turn with declared tools, no prose and every call frame dropped fails (§3.1.1); when every call frame is dropped, a text frame after them is prose too. Calls inside a §3.12 thinking frame are not calls. | `args` (JSON object; the template sorts top-level keys in history, and the provider renders nested values semantically equal to those sent: nested object keys come out sorted) | `ToolCallParser.parseInklingCalls` |
| `harmony` | template format `gpt_oss`; family fallback `gpt-oss` | OpenAI Harmony response frames parsed from generated token IDs (§3.10). | JSON object body of a declared `commentary to=functions.<name>` call. | `HarmonyResponseParser.swift` |

Note: production Qwen-coding SKUs (e.g. `mlx-community/Qwen2.5-Coder-32B-Instruct-4bit`, `mlx-community/Qwen3-32B-4bit`) match the Qwen family row via `qwen2.5` or `qwen3` substring. There is no separate "coding-tuned" row in §3.1 — coding-tuned variants advertise as Qwen2.5/Qwen3 derivatives and select the same family; body-grammar disambiguation is performed by the parser per the OR rule above.

LFM2 is additive and does not grant catalog admission or paid eligibility. Its official reference is `LiquidAI/LFM2.5-24B-A2B-MLX-4bit` revision `667408d494bde191c2cb9dd4f4549827816b9275`, `chat_template.jinja`. Required/named selection uses a native one-call list mask with schema-constrained JSON values. LFM function and top-level keyword names MUST be ASCII Python identifiers at request/history admission; incompatible schemas return `unsupported_tool_schema`. Nested JSON object keys remain quoted. History MUST retain structured argument objects and assistant reasoning for the template to select. Streaming MUST buffer native calls until a complete valid envelope. Coordinator capability metadata and routing MUST require an exact loaded-model native `schema-holdback-v1` declaration containing required and named modes for LFM; the existing generic CLI1.8.262 floor alone MUST NOT establish LFM support. Existing grammar rollout rules are unchanged.

### 3.1.1 A turn whose calls are all dropped (v0.3.29)

This applies to the `glm`, `minimax` and `inkling2` grammars under auto
selection (`tool_choice` omitted, `null` or `"auto"`) with declared tools.
`tool_choice: "none"` never raises it, and required and named selection
keep §3.11. Their parsers drop a failing call and keep the rest. The turn
fails when both hold:

- the answer held call markup and no call survived; and
- the content the reply would carry is empty or whitespace. Reasoning
  (§3.12) is not content. For `inkling2`, text frames before the first call
  frame and after the call frames are content.

The provider then returns no content and no call. It ends the turn with:

- code `tool_calls_dropped`, type `upstream_provider_error`;
- `retryable: false`, `inference_ran: true`, `settlement_ran: true`;
- non-streaming: HTTP 502 with that envelope as the body and the header
  `X-Should-Retry: false`;
- streaming: a committed HTTP 200 stream, also when nothing was sent
  before the error, carrying one SSE usage chunk
  (`{"choices":[],"usage":…}`), then one standalone SSE error event with
  that envelope, then `[DONE]`.

The stream holds call markup until its call is complete and valid, and holds
a blank start. So a streamed turn sends no content and no call before the
error; it may have sent reasoning. The message lists the dropped calls in
the order they appear in the output, as `NAME (reason)`. It lists the first
16 and then `and N more`. `NAME` appears only when it is a valid function
name (§3.3), else `unnamed call`, so no markup reaches the message. The
reasons are:

| Reason | Cause |
|---|---|
| `undeclared_function` | the call names a function the request did not declare |
| `invalid_arguments` | an argument fails its declared type, or the arguments are invalid (duplicate keys, depth, numeric domain) |
| `truncated_call` | the output reached `max_tokens` inside the call, whatever its parse made of it: a `glm` call cut inside its name reads as an undeclared zero-argument call and is still `truncated_call` (a byte-cap failure keeps its own reason) |
| `malformed_call` | any other unreadable call, a call the end of the turn (an end-of-turn token or a stop string) cut before its close, and call markup outside any call |
| `byte_cap_exceeded` | the call's arguments exceed a §10d.7 byte cap; when the cap fails the output closed, every call of the turn is listed |

A turn whose every dropped call was cut at `max_tokens` is not this error:
it keeps HTTP 200, `finish_reason` `length` and empty content, as a turn
cut inside prose does. When it also dropped a call for another reason, it
fails as above and lists the truncated call as `truncated_call`, so the
client can raise `max_tokens`. A call cut by the end of the turn fails the
turn as `malformed_call`: a larger `max_tokens` would not help.

A request with a structured `response_format` (`json_object` or
`json_schema`) keeps the empty reply: its own output check (SPEC-019)
reports it.

When the reply has prose, the v0.3.13 behaviour holds. The prose is content,
there is no call and no error, and `finish_reason` is `stop` or `length`.
`inkling2` without declared tools is not covered: its call frames cut the
content as before.

**Billing.** The model ran the turn to its end, so `tool_calls_dropped`
settles like a completed reply, not like the §3.11 failure:

- The provider sends its usage (prompt, cached prompt, completion and
  reasoning tokens) on the error `inference_response_end` frame (SPEC-001).
- The coordinator adopts that usage on every path. The attempt has no
  breaker fault, the settlement output is `normal_done` (SPEC-015 §N.7), and
  the attempt is not retried or failed over. The completion is bounded
  (SPEC-005 §6.8) by the delivered text: the streamed reasoning, or, when
  nothing generated was delivered (a non-streaming reply or an empty
  stream), the error message. That message bound never exceeds the bound of
  the longest message an honest provider builds (its fixed text, 16 names
  of 64 bytes with the longest reason, and the count of the rest), so a
  provider that pads the message does not raise it.
- The coordinator sends the same bounded usage to the gateway: beside
  `error` in the non-streaming body, and in the usage chunk before the
  streamed error event. The gateway debits it with the coordinator's
  settlement finality and passes the error through. A streamed turn
  settles at the end of the coordinator's body, after its finality
  trailers. The buyer sees the usage beside `error` on the non-streaming
  Chat, Responses and Messages bodies (Messages in its own
  `input_tokens` / `output_tokens` form), in the usage chunk of a Chat
  stream and on `response.failed` of a Responses stream. A Messages
  stream carries no billed usage: its `error` event has no usage field.
- The provider signs the turn's v0.4 settlement receipt (SPEC-015 §N.5,
  SPEC-022) on the error frame, built as for a `complete` frame:
  `terminal_state` `normal_done`, the usage the frame reports, and an
  output hash over what the buyer received of the generated output. The
  error body is not generated output, so a non-streaming turn binds empty
  content; a streamed turn, incremental or buffered, binds the
  `delta.content` its frames carried (reasoning is never content, and the
  held blank start is never sent, so this is normally empty; whitespace
  sent before the calls is bound as sent). `finish_reason` is null and there are
  no tool calls. The provider signs only for a dispatch with settlement
  metadata, under the disposition and model hash of the result that ran
  the turn, and, streamed, only when every frame it accepted was sent and
  none carried a tool call (the delivered-prefix rule). Privacy-class and
  relay-blind dispatches send no v0.4 receipt.
- The coordinator carries the receipt on the non-streaming, incremental
  and buffered paths and verifies it with the existing verifier: the
  receipt usage must equal the usage the frame reported and the output
  hash the output the coordinator recorded. The credit stays bounded by
  the ceiling above. A missing or invalid receipt takes the existing
  fail-safe: pending until the receipt deadline, or quarantined.
- A buffered stream delivers the frames it held (reasoning, any
  whitespace content), then the usage chunk and the error event, as the
  incremental path does. A buffered reply the buyer's connection did not
  take, its write or its flush failing, is a `buyer_cancel` over the
  delivered prefix, as for a buffered completed reply.
- A stream that relayed a tool-call delta before the code sent the buyer an
  unusable call. An honest Qwen turn does this (an incremental stream opens
  a declared call before its arguments are dropped), so it is not a provider
  fault. The buyer gets the `tool_call_final_close_failed` error (incremental:
  the SSE error event after the relayed frames; buffered: nothing of the
  stream, a 502) and pays nothing: the attempt carries no usage, no estimate
  and no receipt, even when the provider signed one, so it bills zero as a
  buyer cancel that delivered nothing does. It is not breaker-qualifying and
  does not count toward the malformed-stream downgrade.

**Acceptance.** The coordinator accepts the code only from a request that
declared tools, with `tool_choice` omitted, `null` or `"auto"`, and no
structured `response_format`. From any other request the frame is a
provider fault on the existing paths: `tool_selection_validation_failed`
(zero price, §3.11) when `tool_choice` is `"none"`, `"required"` or named,
else `error_internal` (breaker fault, failover). Its usage and receipt are
discarded.

**No resend.** A client that re-sends the same request gets the same
failure and is billed again. So the coordinator and the gateway set
`X-Should-Retry: false` on the non-streaming 502 on every surface (the
OpenAI and Anthropic SDKs honour it), and the gateway's id-less dedupe
keeps the billed reply, streamed or not, as a delivered answer: an
identical id-less retry inside the window is replayed with
`X-Should-Retry: false` (the Messages body included), or answered with the
durable `duplicate_request_id` 409 when no replay body was kept (a reply
over the replay cap), and is never dispatched or billed again.

**Rollout.** The Pearl runtime (coordinator and gateway, one
`scripts/ops/pearl-runtime.sh` apply) goes live before the CLI cut that
sends the code. An old coordinator treats the code as a provider fault:
free retried 502s, failover, and breaker-qualifying after stream
commitment. The CLI release train keeps the cut blocked until the runtime
is live, and the coordinator release train names the deploy.

**Known residuals.** Each fails safe or is diagnostic only:

- A streamed Qwen turn that opened a declared call delta and then dropped
  the call has no receipt (the provider signs no stream that carried a tool
  call). The coordinator takes it as the free, no-fault
  `tool_call_final_close_failed` above: no breaker, not billed, so the
  provider is not paid for the turn.
- A privacy-class (sealed) turn keeps the receipt-less error frame, so it
  settles fail-safe (pending, then quarantined and refunded), as
  relay-blind dispatches do.
- An unclosed final `glm` envelope that fails for another reason at the end
  of the turn reports `malformed_call` (or `truncated_call` at
  `max_tokens`), not `undeclared_function` or `invalid_arguments`. Status
  and billing are unchanged; only the message differs.

The code reaches the buyer on the coordinator's `spec001EndStatus` list and
the gateway's pass-through terminal SSE codes. It is not on the SPEC-019
structured-output lists (`isSpec019ProviderDetailCode`,
`isSpec019TerminalSSEErrorCode`), whose codes are zero-priced provider
faults. On the Anthropic Messages surface the error event ends the stream
with no `message_stop`, as a failed guaranteed selection does. Registers
`SPEC-018-R012`.

### 3.2 Grammar selection (Security C-1 (a), amended v0.3.0)

The provider MUST select the grammar from the chat template the loaded model
was prepared with: the mlx-swift-lm model factory resolves a `ToolCallFormat`
from the checkpoint's template (`tool_parser_type`, then template markers such
as `<arg_key>` or `<|tool_call>`), and the provider maps it to a §3.1 grammar.
When no template format is available (tests, loopback relays, the
coordinator's mirror) the catalog-family fallback in §3.1 applies. Content
sentinels alone never select a grammar: output containing markup of a grammar
the request's model was not selected for is plain assistant content, so the
Security C-1 prompt-echo boundary is unchanged. The coordinator mirrors the
family fallback (`toolGrammarFamily`) only to refuse requests the provider
would refuse.

A request with a missing, empty, or whitespace-only `modelID` and no loaded
template grammar MUST be treated as no grammar match; the response falls back
to plain assistant content per §3.5.

### 3.3 Body parsing

For JSON bodies, the body MUST parse as a JSON object with a non-empty string `name`. For Python-style bodies, the body MUST parse as `name(key=value, ...)` where `name` and keys are Python identifiers and values are supported string, boolean, null, integer, or decimal literals.

For function-XML bodies (v0.2.7), the `<function=NAME>` name and every `<parameter=KEY>` name MUST match the OpenAI/MCP tool-name charset — ASCII `[A-Za-z0-9_-]`, with function names 1–64 characters and parameter (property) names 1–128 characters — and NOT the Python-identifier rule above. Rationale: `NAME` is an OpenAI function name and `KEY` becomes a JSON-Schema property key in `function.arguments`; both legitimately contain hyphens (e.g. MCP-namespaced `buzz-dev-mcp__shell`), which are not Python identifiers. A name outside this charset (or over length) is a parse failure and falls back to plain assistant content per §3.5. The declared-tool allowlist (§3.5) remains the security boundary: a well-formed function-XML name that is not in the request's enabled tools still fails closed.

**v0.2.17 auto function-XML values:** When an enabled tool's `parameters.properties`
declares a parameter with a single explicit `type`, the provider MUST decode its
closed XML value using that type. `string` preserves literal text, removing only
one framing newline (LF or CRLF) directly after the opening parameter tag and
directly before the closing tag. It MUST NOT trim other whitespace or coerce
numeric-looking, boolean-looking, JSON-looking or quoted string text. `number`,
`integer`, `boolean`, `object`, `array` and `null` require strict JSON matching
the declared type, with the finite safe numeric domain in §3.11 applied
recursively; a `boolean` also accepts exactly `True` or `False`, and a `null`
exactly `None`, and an `array` or `object` also accepts Python `repr` strings
and literals inside it, as the chat template writes them (v0.3.25). Invalid typed values, duplicate keys, excessive depth and arguments
outside the existing byte caps MUST NOT complete a valid call or a serial stop.
Call markup inside typed values is malformed. Final parsing and incremental
emission MUST use the same decoding and validation. An absent, undeclared,
untyped or ambiguous parameter schema retains the existing auto decoding;
these rules do not require the guaranteed-mode schema subset, validate all
schema constraints, force a call or broaden model-family eligibility.

### 3.4 Ambiguous duplicate argument keys

Ambiguous duplicate argument keys means any of the following:

- duplicate keys in the top-level JSON call object;
- duplicate keys in a nested JSON `arguments` or `parameters` object;
- duplicate keys in a JSON string supplied as `arguments` or `parameters`;
- duplicate keyword names in a Python-style call.

The v0.1 provider rejects ambiguous duplicate keys by abandoning tool-call synthesis and falling back to plain assistant content. It does not silently choose first-key-wins or last-key-wins.

**Parser-side DoS bounds (Critic M-1 absorption).** The §3.4 duplicate-key validator MUST reject any JSON whose nesting depth exceeds **32** or whose total byte length exceeds **256 KiB**, treating the rejection as a parse failure (fallback to plain assistant content per §3.5). This closes the parser-side DoS where an adversarial model emits multi-MB or deeply-nested `arguments` to exhaust provider memory before the §10a #7 v0.2 byte cap can apply.

Source: JSON duplicate validator in `phase3-binary/Sources/macprovider-cli/ToolCallParser.swift:266-448`; Python keyword duplicate rejection in `phase3-binary/Sources/macprovider-cli/ToolCallParser.swift:96-123`; locked by `phase3-binary/Tests/macprovider-cliTests/ToolCallParserTests.swift:125-159`. Depth + byte caps are a v0.1.3 IMPL delta per §1.2.

### 3.5a Models without a tool grammar (v0.3.0)

A request that declares `tools` for a model whose template has no tool grammar
(for example Qwen2-VL) MUST fail before inference with HTTP 400
`tools_unsupported_for_model`, `param: "tools"`, `retryable: false`. The
coordinator applies the same gate before dispatch on routes that can reach only
native providers; external runtimes and unresolved BYOM models keep
provider-side behavior.

### 3.5 Fallback to plain content

If grammar detection fails, parsing fails, the function name is not declared in the request's enabled tools, or a value cannot be represented as a JSON-object `arguments` string, the provider MUST treat the model output as plain assistant content and MUST NOT emit `tool_calls[]`.

Source: `phase3-binary/Sources/macprovider-cli/ToolCallParser.swift:4-27`, `phase3-binary/Sources/macprovider-cli/ModelRuntime.swift:826-839`.

### 3.6 Multi-family priority

When the buyer-supplied `modelID` substring-matches more than one family row in §3.1, deterministic precedence is declared by table order: the first matching row in §3.1 selects the parser family. At v0.1.3, the two rows have disjoint predicates (`qwen2.5`/`qwen3` for Qwen; `llama-3.3` for Llama) so no `modelID` realistically matches both; the rule is normative for future family additions per §3.7.

**Cross-family sentinel safety (closure of v0.1.2's mixed-sentinel concern).** v0.1.2 §3.6 contained a mixed-sentinel rule requiring fallback when output contained sentinels from multiple families simultaneously. v0.1.3 drops that rule because:

1. §3.2 modelID-match-required already closes the cross-family bypass: a request with a Qwen-modelID always uses the Qwen parser, and Llama sentinels in the output are by definition data, not framing — the Llama parser never runs for that request. Symmetrically for Llama-modelID requests.
2. The mixed-sentinel pre-detection rule was a buyer-prompt DoS vector — any legitimate Qwen-Coder workflow whose `function.arguments` JSON contained the Llama sentinel literal as data (e.g. asking `code_search` to look up `"<|python_tag|>"`) would trigger the fallback and break the tool call. The fix added more attack surface than it closed.

Cross-family parser confusion is therefore handled exclusively by §3.2 + table-order priority; no pre-detection scan is required.

### 3.8 Tool prompt-template profile (multi-turn input rendering, v0.2 additive)

**v0.3.0 amendment (supersedes the hand-rendered profiles below).** Tool
history MUST be rendered by the loaded model's own chat template. The provider
passes structured messages: an assistant message with `tool_calls` carries each
call as `{id, type: "function", function: {name, arguments}}` where `arguments`
is the parsed JSON object (not a string), and a `tool` message carries
`tool_call_id` and the name of the call it answers. Names MUST match the
OpenAI charset and argument keys the §3.3 parameter charset, so history cannot
forge call markup in templates that write them unquoted. A template that
refuses a conversation with `raise_exception` (Llama 3.x renders one call per
assistant turn) is a 400 `invalid_request`. Every family with a §3.1 grammar
renders history; `unsupported_modelID_for_multi_turn` remains only for models
without one. The renderer validation, ordering and `tool_call_id` rules below
still apply; the per-family markup they describe is now the template's.

**v0.2.0/v0.2.1 numbering note:** this additive tool-prompt-template-profile section is renumbered to §3.8 to avoid a heading collision with locked §3.7 "Adding a new family." This is an explicit v0.2.1 lock amendment; no other §3 locked numbering is changed.

**Editorial note:** §3.8 (v0.2 additive) physically precedes §3.7 (locked v0.1.5 "Adding a new family") in document order. This is intentional to avoid moving locked v0.1.5 content. Logical reading order is §3.7 first (family-table additions), then §3.8 (prompt-template profile for multi-turn render direction).

v0.2 adds a separate tool prompt-template profile for the **input render direction**: OpenAI `messages[]` history, including assistant-history `tool_calls[]` and `role:"tool"` results, MUST be rendered into the selected model family's native chat-template markup before inference.

This profile is intentionally separate from the §3.1 parser-family registry. §3.1 handles the **output parse direction** (native model markup → OpenAI `tool_calls[]`). The v0.2 tool prompt-template profile handles the inverse **input render direction** (OpenAI `messages[]` → native model markup). Implementations MUST NOT assume that adding an output parser row automatically defines correct multi-turn input rendering for that family.

In v0.2, the prompt-template profile is keyed by the same family selection rule as §3.2: `modelID` substring match against §3.1 table predicates, with §3.6 table-order priority. A request with no matching family MUST NOT render assistant-history `tool_calls[]` into native tool-call markup. The v0.2 profile-key rule is a compatibility bridge only; the v0.3 registry candidate will move profile selection to verified `model_hash`.

For a matched family, the renderer MUST preserve conversation order and MUST render:

- user, system, and plain assistant messages according to the model's ordinary chat template;
- assistant-history `tool_calls[]` as that family would have emitted them in model-native tool-call markup, preserving each `id`, `type`, `function.name`, and `function.arguments` value after request validation;
- each `role:"tool"` message as the family-native tool-result block associated with the exact `tool_call_id`;
- empty `role:"tool"` `content` as an empty tool-result payload, not as missing content.

The renderer MUST run only after §10d.6 request-side `tool_call_id` validation succeeds. It MUST NOT use session-scoped state to decide whether to render a request-side ID. Cross-session Cline resume and buyer-fabricated but internally consistent IDs are accepted per §10d.6.

Source obligation for v0.2 IMPL: `phase3-binary/Sources/MacProviderCore/ChatCompletionRequest.swift:194` already validates assistant `tool_calls[]` and `:202` validates tool messages, but `ChatMessage` at `:175` currently stores only `role` and `content`; v0.2 must preserve `toolCallID` and `toolCalls` through request parsing and replace `request.messages.map { $0.mlxMessage }` at `phase3-binary/Sources/macprovider-cli/ModelRuntime.swift:374`, `:428`, and `:513` with a renderer that sees the full OpenAI message objects.

#### 3.8.1 Renderer fixture input and family structures

The v0.2 IMPL MUST add golden tests for Qwen3 and Llama-3.3 family rendering. If upstream tokenizer chat templates provide byte-exact tool-call/tool-result rendering for the selected model artifact, the fixture output MUST be byte-exact against that upstream template. Where upstream documentation is not directly byte-stable in this SPEC, the fixture MUST at minimum enforce the normative structure below and record the exact upstream tokenizer-config commit or artifact digest used by the implementation. Implementation references: Qwen3 tokenizer config at `https://huggingface.co/Qwen/Qwen3-32B/blob/main/tokenizer_config.json`; Llama-3.3 tokenizer config at `https://huggingface.co/meta-llama/Llama-3.3-70B-Instruct/blob/main/tokenizer_config.json`.

Common fixture input:

```json
[
  {"role": "user", "content": "Read README.md"},
  {
    "role": "assistant",
    "content": null,
    "tool_calls": [
      {
        "id": "call_0123456789abcdef0123456789abcdef",
        "type": "function",
        "function": {
          "name": "read_file",
          "arguments": "{\"path\":\"README.md\"}"
        }
      }
    ]
  },
  {
    "role": "tool",
    "tool_call_id": "call_0123456789abcdef0123456789abcdef",
    "content": "{\"content\":\"hello\\n\",\"path\":\"README.md\"}"
  },
  {"role": "user", "content": "Now summarize it"}
]
```

Qwen3 renderer fixture structure:

- ordinary turns use the Qwen3 chat-template user/assistant turn boundaries from the selected upstream tokenizer config;
- the assistant-history call is rendered as a complete Qwen-native tool-call block using `<tool_call>` and `</tool_call>` framing;
- the rendered tool-call body preserves `name = "read_file"` and the exact validated OpenAI `function.arguments` bytes as the native argument object content;
- the tool result is rendered as the Qwen-native tool-response block associated with `call_0123456789abcdef0123456789abcdef`;
- the final user turn follows the tool-result block without dropping or reordering any prior turn.

Llama-3.3 renderer fixture structure:

- ordinary turns use the Llama-3.3 chat-template role/header/end-token boundaries from the selected upstream tokenizer config;
- the assistant-history call is rendered as a complete Llama-native tool-call block using the family tool-call markup selected by the Llama-3.3 tokenizer config, including the `<|python_tag|>` / `<|eom_id|>` tool-call boundary where that template requires it;
- the rendered tool-call body preserves `name = "read_file"` and the exact validated OpenAI `function.arguments` bytes mapped to the template's native argument field;
- the tool result is rendered as the Llama-native tool-result block associated with `call_0123456789abcdef0123456789abcdef`;
- the final user turn follows the tool-result block without dropping or reordering any prior turn.

If no §3.8 family profile maps for the request `modelID`, a multi-turn request containing assistant-history `tool_calls[]` or `role:"tool"` messages MUST fail before inference with HTTP 400 `unsupported_modelID_for_multi_turn`. It MUST NOT silently render the structured fields as plain text or drop them.

v0.2.11 enforcement point: on every route that can reach only native providers, the coordinator MUST apply this rule before provider dispatch. That covers a global route, an explicit `native` engine selection, and a Trusted Pool route whose effective runtime allowlist is empty. On global routes it also applies before idempotency reservation. It resolves the buyer `model` to catalogued ids with the same equivalence routing uses, and applies the family predicate to the resolved id. For a SPEC-004 model-class alias, candidate selection keeps only class members with a §3.8 profile. The request fails with this 400 only when no member has one. Source: `phase4-coordinator/internal/buyer/server.go` `unsupportedMultiTurnToolModel`; tests `phase4-coordinator/internal/buyer/multi_turn_test.go`. Registers `SPEC-018-R005`.

### 3.7 Adding a new family

A new model family's tool-call grammar MUST land via a SPEC-018 version bump that updates §3.1 and §3.2. Parser PRs MUST NOT mutate this table silently. A parser change that adds a new detector, sentinel, modelID match, or grammar path without a corresponding SPEC-018 §3 update is non-compliant.

**Row-ordering invariant.** New rows MUST be appended at the end of §3.1. New-row `modelID` predicates MUST be disjoint from all existing predicates — a new predicate that is a substring of an existing predicate (or vice versa) would silently change which family selection applies to existing modelIDs and requires a **major** SPEC-018 version bump, not a minor or patch bump.

### 3.9 [DELETED v0.2.3]

The v0.2.1-introduced minimal prompt-echo guard was DELETED in v0.2.3. See §10c.1 Amendment 2 for rationale (minimal guard had three exploitable defects: whitespace bypass, scope-incomplete, self-DoS via Cline reading SPEC-018.md). Full echo guard is a v0.3 deliverable.

### 3.10 gpt-oss / OpenAI Harmony token-ID response parsing (v0.2.5 additive)

Harmony response parsing is token-ID parsing. A compliant implementation MUST preserve generated token IDs through response synthesis for `gpt-oss` modelIDs and MUST NOT infer Harmony channels by searching decoded text for marker-looking strings.

The v0.2.5 Harmony structural token IDs are:

| Meaning | Token ID |
|---|---:|
| channel marker | `200005` |
| start marker | `200006` |
| end marker | `200007` |
| message marker | `200008` |
| constrain marker | `200003` |
| return marker | `200002` |
| call marker | `200012` |

Normative rules:

1a. **Reasoning (v0.3.1):** the decoded `analysis` channel bodies, in generated order, are returned as `message.reasoning_content` (streaming: one `delta.reasoning_content` before the content), and their body token count as `usage.completion_tokens_details.reasoning_tokens`. They remain excluded from `content`, `delta.content`, receipts and API `completion_tokens` by rule 1.
1. **Visible content:** `choices[0].message.content` is the concatenation of completed `final` channel body token spans only, except for the narrow visible-final truncation case defined in rule 5. `analysis` channel bodies and all non-tool `commentary` channel bodies MUST NOT appear in `message.content`, streaming `delta.content`, logs intended as buyer-visible response data, receipts, or usage-visible content accounting. A Harmony response with tool calls and no final-channel content uses the existing OpenAI tool-call content behavior (`message.content = null`).
2. **Structured tool calls:** A completed `commentary` frame whose header contains exactly one recipient of the form `to=functions.<name>`, whose `<name>` is declared in the request's enabled tools, whose body is a valid JSON object, and whose terminator is the Harmony call token MUST be converted into one OpenAI `tool_calls[]` entry with `type:"function"`, `function.name = <name>`, and `function.arguments` equal to the JSON object string after validation. The generated `id` MUST continue to satisfy §2.1. The body is the argument object itself; Harmony parsing MUST NOT require or synthesize an `arguments` or `parameters` wrapper.
3. **Fail closed:** Malformed Harmony framing, duplicate or invalid tool-call JSON, a function recipient not declared in request tools, a function-recipient frame not terminated by the Harmony call token, or a call-token terminator in `analysis` or non-function `commentary` is a final-close failure. The buyer-visible error code MUST reuse existing retryable `malformed_tool_call_final_json`; v0.2.5 does not define a new buyer-visible error code. On this path no hidden-channel content and no successful `tool_calls[]` may be emitted, and the implementation MUST NOT fall back to raw decoded Harmony text because that would leak hidden channels.
4. **Streaming parity and marker leakage:** Streaming Harmony parsing MUST operate over generated token IDs, either incrementally or from cumulative snapshots, and expose only complete visible units allowed by rules 1 and 2. Partial structural prefixes, channel headers, hidden-channel bodies, constrain labels, and Harmony markers MUST NOT leak into SSE `delta.content` or terminal error bodies. For a successful completion, the final non-streaming response and the accumulated streaming response MUST agree on visible final content and `tool_calls[]` semantics.
5. **Token accounting and visible-final truncation:** For Harmony responses, buyer API `usage.completion_tokens` MUST count only token IDs in `final` channel body spans that become buyer-visible assistant content. Structural Harmony tokens, `analysis` body tokens, `commentary` body tokens, tool-call JSON body tokens, constrain/header tokens, and call/end/return markers MUST NOT contribute to API `completion_tokens`. This buyer-visible usage rule does not redefine receipt or settlement accounting: receipt/settlement `tokens_out` remains the actual generated output token count per SPEC-015 and the settlement profile. A Harmony completion that emits only tool calls and no final-channel content therefore has API `completion_tokens = 0` while receipt/settlement `tokens_out` records the generated Harmony tokens. If generation ends by `length` or request stop while already inside a `final` channel body, the implementation MAY expose the filtered final-body prefix generated so far and count only those emitted final-body tokens in API usage; this exception does not apply to hidden `analysis`, `commentary`, role/header, constrain, or function-call JSON spans, which remain fail-closed as `malformed_tool_call_final_json` when structurally incomplete. If a request stop is observed inside the visible final-body prefix, later Harmony frames and tool calls MUST be suppressed. **AMENDED v0.3.1 (Amendment 9):** request stop strings are matched only in visible `final` bodies; a match inside a hidden channel neither ends generation nor fails the response. A `length` finish inside an `analysis` body, with no completed tool call, is a successful `finish_reason:"length"` response with empty content and the reasoning so far (rule 1a); `length` inside commentary, function-call, header or constrain spans stays fail-closed.
6. **Non-Harmony byte identity:** If the request `modelID` does not match the §3.1 Harmony row, the Harmony parser MUST be bypassed. Existing Qwen/Llama parser behavior remains unchanged. Before computing a content delta or feeding decoded text to the incremental tool-call parser, the provider MUST hold back the longest trailing suffix that is a proper prefix of any deterministic `clean_up_tokenization_spaces` rewrite pattern (`" ."`, `" ?"`, `" !"`, `" ,"`, `" ' "`, `" n't"`, `" 'm"`, `" 's"`, `" 've"`, `" 're"`). The terminal flush releases the finalized text. Non-Harmony streaming content and tool-argument concatenations MUST therefore be byte-identical to the corresponding non-streaming decoded bytes for the same generated text and token IDs. The buyer-delivered concatenation remains the streaming output, structured-output terminal-validation, and settlement domain under SPEC-015 §N.5. Retaining a cleanup-deleted space is permitted only as bounded defensive fallback behavior for an unknown cleanup rewrite outside this fixed rule set; it MUST NOT apply to streamed tool arguments, and any such argument mismatch fails final-close. Harmony retains the exact parity rule in rule 4.

### 3.11 Bounded tool-selection guarantees (v0.2.12)

**AMENDED v0.3.6 (Related: #2107):** This amendment supersedes the
profile-only admission and prefill-only guarantee below. Native `mlx_cache`
providers support `required` and named choice for every §3.1 template grammar,
including DeepSeek V4 DSML. Model-family support is the admission fallback; the
loaded template selects the actual wrapper grammar. Exact-identity prefill
profiles are optional compatibility data, not an admission allowlist. The
complete-envelope constrained decoder MUST NOT prepend a legacy call prefill: its
grammar owns the opening wrapper as well as the body and closing wrapper. The
provider MUST constrain the complete native call envelope, declared function
name, argument syntax and permitted call cardinality during token sampling,
with request-local state on serial and continuous-batching paths. It MUST mask
illegal tokens before penalties and sampling, and MUST NOT share mutable
grammar state between rows. EOS is legal only at an accepting grammar state.

The bounded schema compiler enforces its supported JSON Schema subset. An
admitted schema outside that subset uses generic JSON-object generation and
the existing final schema/required-key validation; it MUST NOT claim full
decode-time enforcement of unsupported keywords. Unsupported grammar or
compiler resource bounds MUST fail before inference with HTTP 400, rather than
fall back to unconstrained sampling. All existing request, argument, output
holdback and settlement/error bounds continue to apply. `none` MUST never
expose a tool call. Published capabilities still require an exact loaded-model
native-runtime provider declaration and passing buyer conformance; family
recognition alone MUST NOT inflate older-provider or live-catalog claims.



**SPEC-018-R006 — Preserve and enforce selected tool modes.** This section
supersedes historical auto-only restrictions and governs the non-auto paths.
Omitted, `null`, and `"auto"` preserve the existing family-specific parsing,
serial stopping and incremental streaming behavior; they do not acquire a
schema-validity or required-call guarantee from this section.

This matrix applies to cleartext Chat Completions, its Responses/Messages
translations, and provider-local native HTTP serving. It does not negotiate
explicit tool modes for relay-blind/encrypted envelopes.

| Loaded model and runtime | `auto` | `none` | `required` and named function |
|---|---|---|---|
| Native `mlx_cache`, exact loaded `mlx-community/Qwen3.6-35B-A3B-4bit` (guaranteed-call profile: function-XML) | Existing behavior | Supported | Call prefill plus complete-generation schema holdback |
| Native `mlx_cache`, exact loaded `mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit` (function-XML) | Existing behavior | Supported | Call prefill plus complete-generation schema holdback |
| Native `mlx_cache`, exact loaded `mlx-community/Qwen3-30B-A3B-Instruct-2507-4bit` (JSON envelope) | Existing behavior | Supported | Call prefill plus complete-generation schema holdback |
| Other native `mlx_cache` identities | Existing behavior | Supported | Unsupported |

**v0.3.0:** the coordinator and gateway admit `required`/named for a provider
exactly when its declared `ToolSelectionCapabilities` (validation
`schema-holdback-v1`, runtime `mlx_cache`, model equal to its loaded model)
lists the mode; neither pins a model ID. Messages `tool_choice: {"type":"any"}`
maps to `required` and is served wherever `required` is.
| External/loopback runtimes | Existing behavior | Unsupported | Unsupported |

A buyer alias can use a supported row only when routing resolves to that same
loaded model identity. When a native provider loads its configured model under
a local name and advertises a configured catalog id for it, the provider MUST
evaluate this matrix against that catalog id while the configured model is the
one loaded. Any other loaded model, including one warm-swapped in, MUST be
evaluated against its own loaded id. A pool model id is never a catalog id.
A `qwen3` family substring, catalog entry, available parser, or claimed OpenAI
compatibility alone MUST NOT enable guarantees.
`required`/named require an explicit effective completion budget of 1–16,384
tokens (`max_tokens`, or its accepted `max_completion_tokens` alias). An absent
or out-of-range budget fails before inference with HTTP 400
`unsupported_tool_choice`; implementations MUST NOT supply an unrequested
default to admit a guaranteed turn. They also require 1–128 function tools
with unique 1–64-byte ASCII
`[A-Za-z0-9_-]` names. Named selection is the OpenAI object
`{"type":"function","function":{"name":"NAME"}}`; `NAME` MUST name a
declared function. Unsupported modes, unavailable names, incompatible
runtime/model combinations, and custom `stop` strings or non-text
`response_format` combined with `required`/named MUST fail before inference with HTTP 400
`unsupported_tool_choice`; they MUST NOT be downgraded to `auto`.

**AMENDED v0.3.1 (Amendment 9):** for `required`/named a tool's parameters
MAY be an ordinary OpenAI `parameters` object: root `type:"object"`, at most
16,384 bytes, container depth at most 32, unique keys, and every number in the
finite safe domain below. Other shapes fail with HTTP 400
`unsupported_tool_schema`. A schema in the strict subset described next keeps
full validation of the generated arguments; any other admitted schema is
validated for an arguments object holding every root `required` property, and
its function-XML values are typed by a declared single `type` when present,
else read as JSON when they parse and as text otherwise. The v0.2.12 text
below described the only admitted shape.

**AMENDED v0.3.3:** a provider that admits these ordinary parameters objects
declares it with `schema_profiles: ["ordinary-parameters-v1"]` on its
`schema-holdback-v1` capability entry (SPEC-001-R007). Providers released
before v0.3.1 declare `schema-holdback-v1` without it and refuse such a schema
with `unsupported_tool_schema`. The coordinator and every route check
(selection, pinned provider or session, route snapshot, queued revalidation)
MUST treat a request with any declared schema outside the strict subset as
unsupported by a provider whose matching entry lacks the token, and fail it
with HTTP 400 `unsupported_tool_choice` when no provider qualifies. A
strict-subset request needs no profile. An unknown profile string grants
nothing.

For `required`/named, every tool's parameters MUST be a schema in the existing
SPEC-019 strict validator subset: a typed root object; typed schema nodes
(`object`, `array`, `string`, `number`, `integer`, `boolean`, `null`);
`additionalProperties:false` on every object; every declared object property
uniquely listed in `required`; and an `items` schema on every array. Allowed
keywords are `type`, `properties`, `required`, `items`, `additionalProperties`,
scalar typed `enum`/`const`, `title`, `description`, `minimum`, `maximum`, and
`multipleOf`, plus root `$schema`. Every numeric value anywhere in a schema
MUST be finite with absolute magnitude at most `9007199254740991`
(`2^53 - 1`), including bounds and numeric `enum`/`const` values. This limits
the contract to the validator's supported numeric domain and prevents
large-integer rounding from satisfying a different schema value. Numeric
bounds must be ordered; `multipleOf` must be greater than `1e-300`. References, union types, optional
properties, combinators, string patterns/formats and other keywords are
unsupported. Each schema is at most 16,384 bytes and depth 32. Malformed or
unsupported schemas fail before inference with HTTP 400
`unsupported_tool_schema`; the implementation MUST NOT silently weaken a
schema or treat it as a prompt-only suggestion.

The native guaranteed path MUST withhold the complete generation, parse only
complete `<tool_call>` envelopes, and validate all names and argument objects
against the corresponding declared schemas before exposing success. An
envelope body is either a strict JSON object or one complete function-XML
call in the supported model's chat-template grammar,
`<function=NAME>(<parameter=KEY>VALUE</parameter>)*</function>`, where a
single newline directly after `<parameter=KEY>` and directly before
`</parameter>`, when present, belongs to the markup; that newline is LF or
CRLF. Whitespace between tags is ignored. NAME MUST be a declared
function and each KEY a property declared in its schema, at most once. The
VALUE of a `string`-typed property is its literal text; the VALUE of any other
property MUST be one strict JSON value. A VALUE containing `<tool_call>`,
`</tool_call>`, `<function=`, `</function>` or `<parameter=` is malformed. Every numeric value recursively within generated
arguments MUST also be finite with absolute magnitude at most
`9007199254740991`; out-of-domain values are generated-output validation
failures, even when a schema contains no numeric bound. This domain applies
to JSON numbers, without coercing numeric-looking strings. Function-XML
outside that complete grammar, Python syntax, duplicate keys,
missing/invalid arguments, trailing non-whitespace, malformed or partial
markup, and undeclared/wrong names MUST NOT be recovered into a successful
call. The path MUST NOT fabricate arguments, insert a missing call, repair
JSON, retry generation without the selection, or fall back to ordinary prose.
Every successful `required` response contains at least one valid declared
call; every successful named response contains only the selected function.
Omitted/false `parallel_tool_calls` requires exactly one complete call;
`true` allows 1–128 complete calls in generated order. Argument caps remain
1 MiB per call and 2 MiB total, with depth 32.

**AMENDED v0.2.14 (Amendment 6):** The v0.2.12 text required the path to
"parse only complete `<tool_call>` envelopes containing strict JSON objects"
and listed "Function-XML" without qualification among the forms that MUST NOT
be recovered into a successful call. One complete function-XML call per
envelope, in the grammar above, is now accepted; all other function-XML remains
excluded.

The guarantee is output validation after ordinary model generation, not a
claim of constrained token sampling.

**AMENDED v0.2.15 (Amendment 7):** the sentence above described v0.2.12–v0.2.14.
A model qualifies for `required`/named only through a **guaranteed-call
profile**: its exact loaded identity, its template's call format, and the exact
text the template's generation prompt ends with once any think block is closed.
The Qwen3.6 identity's profile is function-XML with generation-prompt suffix
`<|im_start|>assistant\n<think>\n\n</think>\n\n` (`enable_thinking: false`).
The two non-thinking profiles use `<|im_start|>assistant\n`. Their call
grammars and suffixes come from the exact catalog-pinned upstream templates:

| Exact model identity | Template revision | Call grammar | SHA-256 of UTF-8 `chat_template.jinja` |
|---|---|---|---|
| `mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit` | [`6e302ea604ad9ab206367e2c501d1571023e7b6d`](https://huggingface.co/mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit/blob/6e302ea604ad9ab206367e2c501d1571023e7b6d/chat_template.jinja) | function-XML | `672e747c77e990320152343b0a4951222e40de5645297905d89afba05586d827` |
| `mlx-community/Qwen3-30B-A3B-Instruct-2507-4bit` | [`e9675aa3ca5f900ccef55267914466d55ab325fa`](https://huggingface.co/mlx-community/Qwen3-30B-A3B-Instruct-2507-4bit/blob/e9675aa3ca5f900ccef55267914466d55ab325fa/chat_template.jinja) | JSON envelope | `40c21f34cf67d8c760ef72f8ad3ae5afad514299d4b06e91dd9a8d705af7b541` |

These are exact identity entries, never family-name, case-folded, quantization,
or local-path matches. An unresolved alias is unsupported. Template inspection
and parser fixtures establish compatibility, not hardware qualification. Before
shipping an additional entry, designated-Studio correctness acceptance MUST
cover required/named selection in both streaming and non-streaming mode using
the pinned model, with complete validated calls and no leaked prefill. Each
case MUST also replay the assistant call and matching tool result and produce
a final answer using that result. Existing
Qwen3.6 evidence does not qualify either additional identity. Failed or missing
acceptance leaves that entry unqualified and MUST prevent its release.

For these two added exact profiles, assistant call history MUST use the same
native grammar as its template: function-XML for Coder, JSON `name` and
`arguments` for Instruct. Transport-only call IDs and `type` MUST NOT be
inserted into those native call bodies. Request validation still binds each
tool result to its preceding call ID before rendering. Tool result content
MUST reach the native template as raw `role: tool` content so that the template
adds exactly one tool-response envelope. XML function and parameter names
outside `[A-Za-z0-9_-]+` fail before rendering. String parameter values remain
strings; non-string values use deterministic JSON serialization. The legacy
Qwen3.6 and other model-family history behavior is unchanged.

For a model with a profile the provider MUST constrain generation as follows:

- A named choice MUST render only the selected function in the chat
  template's tool list. The template renders it in its own format.
- The assistant turn MUST be prefilled with the call opening, appended as
  prompt tokens directly after the template's generation prompt: for
  `required`, `<tool_call>\n`; for a named choice, `<tool_call>\n<function=NAME>\n`
  (function-XML) or `<tool_call>\n{"name": "NAME", "arguments": ` (JSON
  envelope). `required` keeps every declared tool rendered.
- The prefill is placed only when the rendered prompt's final tokens equal
  the tokenized generation-prompt suffix. A template that leaves a think
  block open (thinking on), or any other mismatch, MUST NOT be prefilled;
  that turn keeps the validation-only behavior of v0.2.14.
- The parser MUST read the prefill followed by the generated text, under the
  same complete-envelope grammar and validation as above.
- The prefill is internal prompt text. It MUST NOT appear in buyer-visible
  content, deltas, or errors. Receipts keep canonicalizing the buyer's
  request; the rendered subset of tools is a deterministic function of the
  signed `tools` and `tool_choice`. The prefill tokens are prompt tokens: they
  count in `prompt_tokens`, and token-keyed prompt and KV caches key on them
  like any other prompt token.

Models without a guaranteed-call profile neither advertise nor admit
`required`/named. The decoder still does not constrain logits; the selected
function name is fixed by the prompt, and arguments, closure and cardinality
remain enforced by complete-output validation.

Token exhaustion/`length`, invalid
arguments, incomplete output, or another generated-output validation failure
MUST terminate with `tool_selection_validation_failed` (HTTP 502 before
headers, a terminal error after stream commitment). Cancellation and timeout
remain bounded by the existing request lifecycle and MUST NOT yield a
successful completion or fabricated call. No validation-failed turn is a
successful tool result.

For `stream:true`, the provider MUST hold back all assistant content and
`tool_calls` deltas until complete-generation validation succeeds, then emit
the validated call(s), `finish_reason:"tool_calls"`, usage when applicable,
and the transport completion marker. Invalid output MUST NOT expose partial
calls, ordinary content, or a successful terminal finish reason. This is full
holdback, distinct from §10d.4's ordinary-auto incremental path; keepalives
carry no generated content and do not establish validation success. The
coordinator streaming diagnostic for this path is `buffered_tool_selection`.

`none` also withholds generation until its no-call check passes. It disables
new tool calls for the current turn; previous assistant tool
calls and tool results remain conversation history. It MUST NOT emit a
successful `tool_calls` result. It does not require a parameter schema or a
tool-enabled family to provide ordinary text output.

The same enforcement applies at provider-local native HTTP serving and
cleartext coordinator relay dispatch. SPEC-006 owns buyer endpoint translation
and capability projection; translators MUST preserve these selection semantics.
Relay-blind/encrypted envelopes do not negotiate `schema-holdback-v1` in this
change and receive no `none`, `required`, or named-mode capability claim. A new
provider that decrypts an explicit non-auto selection MUST reject it before
generation using the existing opaque `relay_blind_provider_unsupported` path,
without disclosing the requested function name; automatic selection remains
unchanged. A blind coordinator cannot infer a hidden mode
in legacy ciphertext, so neither this contract nor a cleartext capability
listing establishes that legacy encrypted requests enforce it.
Local tests and capability fields are implementation evidence only. Studio
hardware qualification and acceptance through the gateway using an approved
released provider remain pending, and MUST NOT be inferred from this matrix.

### 3.12 Reasoning split and `reasoning_effort` (v0.3.0)

When the rendered generation prompt ends inside an open `<think>` (the decoded
prompt tail has a `<think>` with only whitespace after it, as GLM-5.3 renders),
the generated text up to the first `</think>` is reasoning:

- Non-streaming: `message.reasoning_content` carries the reasoning (without
  the tag) and `content` the text after `</think>` with leading whitespace
  removed. Streaming: reasoning arrives as `delta.reasoning_content` before any
  content or tool-call delta.
- `usage.completion_tokens_details.reasoning_tokens` reports the tokens up to
  and including the one completing `</think>`. They remain part of
  `completion_tokens` (billing is unchanged).
- Stop strings, JSON-mode validation (SPEC-019) and tool parsing apply only to
  the text after `</think>`; a stop string inside the reasoning neither ends
  generation nor truncates it. Continuous-batching rows of such requests carry
  no request stop-token sequences; their canonical stop observer ends them
  at the first post-`</think>` stop match, for streaming and non-streaming
  waiters alike.
- Output that never closes `</think>` is all reasoning; `content` is empty.
- **v0.3.12:** for the `glm` grammar outside guaranteed selection, a `<think>`
  or `</think>` in the text after the split and before the first `<tool_call>`
  is markup and is removed from the answer; a stream holds back a tail that
  could still become one. Text from the first `<tool_call>` on is parsed as
  in §3.1, so call arguments stay byte-exact.
- **v0.3.18:** the `minimax` grammar's template leaves no block open and
  thinks adaptively. Text between `<mm:think>` and `</mm:think>` is
  reasoning wherever a block occurs, and the text outside the blocks is the
  answer; tools, JSON mode and `content` see only the answer, so a call
  inside a block is not a call. (The template's history rendering takes the
  text before the first `</mm:think>` as reasoning and the text after the
  last one as content. A stream cannot know which close is the last, so the
  split is decided block by block as the text arrives; for a reply with one
  leading block both readings agree.) A `</mm:think>` outside a block and a
  `<mm:think>` inside one are dropped; whitespace that starts the answer or
  follows a close tag is dropped from it. Outside a block, the namespace
  token `]<]minimax[>[` ends the split: it and everything after it are
  answer text as written, so either tag inside a tool-call argument stays in
  the argument. An unclosed block runs to the end of the output. Reasoning
  tokens are each block's tokens, from the token that starts its text
  through the one completing its `</mm:think>` (to the end when it never
  closed), summed, a token two blocks share counted once. A reply with no
  block carries no `reasoning_content`. A stream holds back a tail that
  could still become a tag, so reasoning and answer only grow. When the
  reply leads (after whitespace) with `<mm:think>` or `</mm:think>`, or its
  start could still become either, stop strings apply only to the text after
  the first `</mm:think>`, as for an open `<think>` above: a stop string in
  that reasoning neither ends generation nor truncates it, continuous-batching
  rows carry no request stop-token sequences, and the canonical stop observer
  ends them. A reply that leads with answer text has stop strings applied to
  the whole output. Because every MiniMax M3 reply needs this split, the
  coordinator routes every MiniMax M3 request, plain chat included, only to a
  native provider that declares the family for its exact loaded model, on
  plaintext, relay-blind and privacy-class routes alike (SPEC-002 v1.6.34).
  On a plaintext route with none it fails 503
  `tool_grammar_provider_unavailable` with the retry and settlement
  semantics of a tool request (SPEC-006 §17.9); a request without tools gets
  the message "No provider serving this model supports its output format
  yet". Encrypted reservations use their closed inventories: relay-blind gets
  the retryable `relay_blind_provider_unsupported` (SPEC-041-R007) and
  privacy-class gets `privacy_class_unavailable` (SPEC-049-R013).
- **v0.3.20:** the `inkling2` grammar's prompt ends at a message boundary
  (the model writes its own `<|message_model|>`), with a system message
  `Thinking effort level: X` before the first non-system message; X maps
  `reasoning_effort` as the template does (`none` 0, `minimal` 0.1, `low`
  0.2, `medium` 0.7, `high` 0.9, `xhigh` and `max` 0.99; 0.9 when omitted).
  The output is a sequence of frames
  `<|message_model|>[NAME]<|content_…|>BODY<|end_message|>`. The bodies of
  `<|content_thinking|>` frames are reasoning; the bodies of
  `<|content_text|>`, `<|content_tool_error|>` and
  `<|content_invoke_tool_text|>` frames, and unframed text, are the answer.
  From the first `<|content_invoke_tool_json|>` on, the call frame (its
  header included) and everything after it are answer text as written for
  §3.1, so a marker inside a call argument stays in the argument. A header
  is held until its content marker arrives and is dropped when none does, so
  a tool name never streams as content. An unclosed thinking frame runs to
  the end of the output. Reasoning tokens are each thinking frame's tokens,
  from the one starting `<|content_thinking|>` through the one completing
  its `<|end_message|>` (to the end when it never closed), summed. A reply
  with no thinking frame carries no `reasoning_content`. A stream holds back
  a tail that could still become a marker. When the reply leads with a
  thinking frame, or its start could still become one, stop strings apply
  only after the first `<|end_message|>`, as for MiniMax M3 above. The
  frame markers are kept through the stop-token filter for this split; the
  EOS `<|content_model_end_sampling|>` is stripped. Every Inkling 2 request
  needs this split, so the coordinator routes every Inkling 2 request,
  plain chat included, as it routes MiniMax M3 (SPEC-002 v1.6.43), with the
  same 503 and encrypted-reservation errors.
- **v0.3.30 (reasoning loop guard):** for the `glm` grammar, when the
  prompt leaves `<think>` open and the tokenizer has `</think>` as a control
  token, the provider watches the generated tokens up to the first
  `</think>`. A run is a sequence of tokens that each equal the token `p`
  positions earlier, for a period `p` from 1 to 8. When a run reaches 255
  tokens (`255 + p` tokens of the cycle), the token two positions later
  MUST be the `</think>` control token (id from the tokenizer), unless the
  model closed the block at the position in between. The block therefore
  closes at most `256 + p` tokens after the loop began, and the model goes on
  to answer. Tokens after the first `</think>` (content and tool-call
  arguments) are never inspected or changed. Every path a guarded request
  can take produces the same tokens: the serial `TokenIterator`, continuous
  batching and its native-MTP rounds. A batched window or prefill pause ends
  at the forced position; in a native-MTP round the forced token is a
  correction that keeps only the proposals before it; a native row held at
  depth zero on ordinary decode steps gives its buffered drafter column the
  forced token, so the drafter catch-up sees `</think>`. The serial
  native-MTP iterator (only the Inkling 2 DSpark tuple, whose prompt never
  leaves `<think>` open) and the draft-model speculative route (never taken
  when the prompt leaves `<think>` open) never serve a guarded request.
  When the guard replaces a sampled token,
  `usage.macprovider_reasoning_loop_cut` carries that output token position
  and the provider logs `event=reasoning_loop_guard_cut`. Both are absent
  when the model's own token at the forced position was `</think>`; on the
  serial path, whose processor sets the forced position before sampling,
  that is the model's most likely token there, which is the sampled one
  under greedy decoding. `MACPROVIDER_REASONING_LOOP_GUARD_OFF=1` is the
  emergency kill switch. The guard changes greedy tokens of a looping
  reasoning against an unguarded reference (`glm-parity`, SPEC-048
  exactness against mlx-lm), so parity and exactness harnesses compare with
  `MACPROVIDER_REASONING_LOOP_GUARD_OFF=1` set, or on prompts whose
  reasoning does not loop; output that does not loop is token-identical
  either way. Registers `SPEC-018-R013`.
- The receipt output hash (SPEC-015) covers `content`, `tool_calls` and
  `finish_reason` as before; `reasoning_content` is not part of it in this
  version.

`reasoning_effort` (`none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`;
anything else is 400) reaches the chat template as `reasoning_effort`.
The v0.3.0 pass-through rule is **AMENDED v0.3.5 (Amendment 11)**: for the
loaded GLM-5.3, gpt-oss and Qwen3.8 families, `none` and `minimal` MUST render
as `low`, the lowest effort those templates support. GLM-5.3 accepts `low` and
`high` (anything else renders `max`); gpt-oss supports `low`/`medium`/`high`;
Qwen3.8 supports `low`/`medium`/`xhigh`. **v0.3.10:** for the exact loaded
Qwen3.8-27B identities (`qwen/qwen3.8-27b`, `qwen3.8-27b`, and
`mlx-community/qwen3.8-27b-4bit`, case-insensitive), `high` and `max` MUST
render as `xhigh`, the vendor template's highest supported level. **v0.3.26:**
the same holds for the exact identities of builds with that template byte for
byte: `radixark/daisyrose-27b`, `daisyrose-27b`,
`mlx-community/daisyrose-27b-4bit`, `qwen/qwen3.8-27b-uncensored`,
`qwen3.8-27b-uncensored` and
`autisticaf/huihui-qwen3.8-27b-abliterated-mlx-4bit`. Other
identities retain their existing mapping; matching a namespace or a distill
lookalike does not grant this mapping. An unknown family retains pass-through. The loaded model identity takes precedence
over a buyer alias. DeepSeek-V4 retains its encoder mapping below, including
`none` selecting chat mode. Qwen thinking-toggle families (including Qwen3.8),
GLM-4.5, Nemotron-3 and Gemma-4 render `enable_thinking: false` unless the
v0.3.16 explicit-effort rule below turns thinking on (the
Solstice GLM-5.3-Flash template is not one of them; see SPEC-018-R010 below); templates that
do not use `reasoning_effort` ignore it. When a request declares tools and
omits effort, the provider passes `low`; otherwise the template default applies.
v0.3.2: when the request carries `response_format` `json_object` or
`json_schema`, the provider passes `low` whatever the buyer sent, and
templates with `enable_thinking` render with it `false`, so the reply starts
with the JSON where the template allows it.

**Explicit effort on a thinking switch (v0.3.16, SPEC-018-R010).** On a
template with a thinking switch (the loaded template contains
`enable_thinking`, other than the Solstice template below), the provider MUST
render `enable_thinking: true` exactly when all of these hold:

| Condition | Required value |
|---|---|
| buyer `reasoning_effort` (raw, before normalization) | present, not null, not `none` |
| `response_format` | `text` (absent) |
| `tool_choice` | absent, `auto` or `none` (any tools declaration otherwise) |
| messages | text only |
| thinking-on prompt | renders, and its decoded tail leaves `<think>` open (§3.12) |

Every other request MUST render `enable_thinking: false`, the prompt it
rendered before v0.3.16. In particular: omitted effort, with or without tools,
keeps thinking off and the normalized `low` for tools; `none` is off;
`json_object`/`json_schema` are off whatever effort is sent; `required` and
named `tool_choice` are off until grammar-constrained generation with
reasoning is tested. The decision MUST NOT read the normalized template effort,
which injects `low` for tools and structured output. The provider renders the
thinking-on prompt first and falls back to the thinking-off prompt when that
render fails or leaves no `<think>` open, so a family whose output cannot be
split stays off: Qwen3-8B and GLM-4.5 render no `<think>` opener and Gemma-4
has a thought channel the provider does not parse. The catalog templates this
turns on are Qwen3.5, Qwen3.6, Qwen3.8 and Nemotron-3; the normalized effort
still reaches the template, so Qwen3.8 receives `low`, `medium` or `xhigh`
(above). Serial and continuous-batching prompt preparation MUST make the same
decision. The output uses the existing split, stop, usage and receipt rules in
this section. The Prism Bonsai opt-in below keeps its own rule, and the
`glm`-grammar rule for the Solstice template is unchanged. Models without a
switch (GLM-5.3, gpt-oss) cannot disable reasoning: `none` renders their
lowest level, `low`. A request carrying `reasoning_effort` reaches native MTP
only where SPEC-048-R004 already admits the key (the GLM-5.3 adapter, whose
templates have no switch), so this rule changes no MTP-admitted prompt.

**Bonsai thinking opt-in (v0.3.9, SPEC-018-R010).** For a loaded native
`PrismHadamardQwen35` model whose template supports `enable_thinking`, this
rule replaces the v0.3.16 explicit-effort rule above.
An explicit `reasoning_effort` of `high`, `xhigh` or `max` MUST set
`enable_thinking: true` for a text-only request with `response_format: text`
and no declared tools. Omitted effort, `none`, `minimal`, `low` and `medium`
MUST retain `enable_thinking: false`. Any nonempty tools declaration keeps
thinking disabled, including `tool_choice: none`, as does any structured
response format. The capability comes from the actual loaded model type,
never a buyer-supplied model name or alias, and is captured for the owning
model's alternate text-preparation lane. Serial and alternate prompt
preparation MUST produce the same thinking mode. Other model types retain
the preceding rules. Generated reasoning uses the existing split, stop,
usage and receipt rules in this section; this opt-in is not quality
qualification or permission to advertise an unqualified capability.

**Solstice GLM-5.3-Flash thinking default (v0.3.15, SPEC-018-R010).** The
template whose `chat_template.jinja` has SHA-256
`1b927d9aaebbc9d98823db0bb746a199123724577f900fd62859b1de810e6d43` is not a
thinking toggle, although its bytes contain `enable_thinking`: the identity is
that SHA-256 only, never a model name, and every caller of the detection gets
the same answer. The provider MUST NOT set `enable_thinking` for it, so the
generation prompt ends in an open `<think>` and the §3.12 split applies, as for
GLM-5.3-Flash whose template has no such variable. `reasoning_effort` still
selects the mode. Two exceptions keep thinking off for any `glm`-grammar
request on such a template: `reasoning_effort: none` and a structured
`response_format` render with `enable_thinking: false`, the same prompt as
before v0.3.15. `minimal` renders as `low` (above) and thinks.

**History reasoning (v0.3.7).** An assistant history message's
`reasoning_content` (from Chat Completions or a SPEC-006-R025 Responses
`reasoning` item) MUST reach the prompt renderer for the families that render
it: the DeepSeek-V4 encoder (which keeps it for turns after the last user
message, or every turn when tools are declared) and the GLM-5.3 template
(which renders it as `<think>…</think>`; turns without it keep
`<think></think>`). A GLM request without history reasoning keeps the
structured chat input, so its prompt is unchanged. **v0.3.10:** the exact
loaded Qwen3.8-27B identities listed above MUST also preserve supplied assistant
reasoning in the raw message path when using the Qwen grammar. The official
pinned template consumes `reasoning_content` and applies `preserve_thinking`;
requests without assistant reasoning retain their existing structured input.
Other Qwen models and other families retain their existing behavior. It is prompt text, billed in `prompt_tokens` like any other.
Registers `SPEC-018-R008`. **v0.3.21:** the LFM2.5 template and the Inkling 2
encoder also receive it (Inkling 2 renders it as a `<|content_thinking|>`
frame before the turn's content, for every assistant turn). An assistant
message's string `reasoning` is read as `reasoning_content` when the message
has no string `reasoning_content`; **v0.3.22:** an empty `reasoning_content`
counts as absent, so a non-empty `reasoning` is read.

**History reasoning restore (v0.3.21, v0.3.22).** For the `inkling2`
grammar (v0.3.22; every other family renders history reasoning exactly as
sent, per `SPEC-018-R008`), the provider MUST keep the reasoning of each
assistant turn it generates for a request that carries a conversation key,
and MUST put it back on an assistant history message of a later request that
has no (or empty) reasoning, when all of these match the generated turn: the
request model, the conversation key, every message before that turn (role,
content, tool calls and tool results; reasoning and tool-call IDs ignored),
the turn's content (trimmed; null equals empty) and its tool calls (names,
and arguments compared as canonical JSON with sorted keys). Reasoning a
client sends is rendered as sent. The prompt then equals the one the client
would have produced by sending the reasoning back, which is the token
sequence the model generated when the turn held one thinking frame, so the
conversation cache prefix extends through the restored turn. The reasoning
is kept as one string: a turn the model wrote as two or more thinking frames
(their bodies joined without a separator) is restored as one frame, and the
prompt diverges from the generated tokens at that frame. Likewise
(v0.3.24), a call read without its `,"` before `args` (§3.1) renders in
history with it, so the prompt diverges from the generated tokens at that
call. The store:

- is in the serving runtime's memory only: never persisted, logged,
  sent to the coordinator or reused across conversation keys (which are
  account-scoped), so one buyer's reasoning never reaches another buyer's
  prompt;
- is bounded (default 4096 turns, 32 MiB, at most an eighth of that per
  conversation key, 1 MiB of reasoning per turn, 12 h idle) with
  least-recently-used eviction;
- restores at most 256 KiB of reasoning per request, newest turns first; the
  first turn past the cap ends the restore and older turns render as sent;
- is purged with the conversation cache of the same runtime: a per-key purge
  drops that key's turns, a purge of every hot entry (model unload, swap)
  drops them all. A turn records only if neither happened since its request
  was rendered (a per-key generation and a global epoch, read when the
  prompt is first rendered);
- is read once per request: every render of the request's prompt
  (preflight, thinking probe, serving) uses that one restore;
- is never consulted or written for a request without a conversation key or
  one that may not use reusable caches (a SPEC-049 privacy-class request,
  SPEC-049-R010).

Restored reasoning is not billed: the provider renders the prompt with and
without the restore, and the reported `prompt_tokens` is the served prompt
minus the tokens the restore added; `cached_prompt_tokens` is clamped to the
reported `prompt_tokens`. So reported usage stays within the bound the
coordinator and gateway derive from the buyer's own body. When the restored
prompt exceeds the model's context limit, the prompt renders as sent and
nothing is restored. A restore logs one line per request,
`event=reasoning_history action=restored turns=N bytes=B tokens=T` (or
`action=withdrawn reason=context_limit tokens=T`), with counts only. Receipts
still bind the buyer-authored messages. Registers `SPEC-018-R011`.

**DeepSeek-V4 (v0.3.4).** The family ships no Jinja template; the provider
renders prompts with `DeepseekV4Encoding`, a port of the model's
`encoding/encoding_dsv4.py` whose output is byte-identical to the reference.
Tools ride on the first system message (an empty one is added when there is
none). Thinking mode is the default and leaves `<think>` open;
`reasoning_effort: none` selects chat mode (`</think>` closed in the prompt).
`high`/`xhigh` select the encoder's `high` prompt, `max` its `max` prompt, and
every other value its default `low`.

Tokenization MUST match the reference Hugging Face tokenizer from
`TensorFold/DeepSeek-V4-Flash-0731-MXFP4-MLX@d6be051a`, including
punctuation/newline merges. The artifact contains literal CR/LF in its Split
regex character classes; Foundation's `String.range(.regularExpression)` path
in swift-transformers 1.3.4 mishandles those literals. The provider escapes them
as `\r`/`\n` in memory for template-less `deepseek_v4`/`deepseek_v41` only,
retaining the artifact bytes, split sequence, BPE model and added tokens.
`DeepseekV4EncodingTests` checks exact IDs for all 14 provider requests and four
reference goldens using `scripts/tests/fixtures/dsv4-encoding/token-ids.json`.
Other model families use their existing tokenizer path.

The completions this encoding frames (reasoning, answers and `dsml` calls) come
from the `deepseek_v4` runtime of the SPEC-048 R003 mlx-swift-lm tuple. Its
reference is DeepSeek's `inference/model.py` and `kernel.py` (v0.3.9,
`3.32.3-macprovider.10.9`), not mlx-vlm's port: the ratio-4 compressor carries
the previous window across calls, the indexer selects the exact top-k, and
the router, compressor, attention with its sinks, experts and head logits are
float32. The reference's QAT simulations are not reproduced. The fork's tiny
fixture checks the runtime against a port of that reference; full-model
parity is measured on the Studio before DeepSeek-V4 is activated.

### 3.14 Prompt segments and control tokens (v0.3.8)

Message content MUST NOT select a reasoning mode: for the Solstice-AI
uncensored GLM-5.3-Flash chat template (exact SHA-256 `1b927d9a…`) the provider
removes the template's message-tag scan at load, suppresses the template's
default fallback `inst_proteus` `<|system|>` header when `target_mode` is empty
(when `reasoning_effort` is omitted or empty, preserving `<|assistant|><think>`
per `SPEC-018-R010`), keeps message text as sent, and leaves the snapshot bytes
unchanged; only `reasoning_effort` and the other explicit template variables select
the mode and reasoning header (`max` still selects `inst_proteus`).

A **control token** of a loaded tokenizer is an added token that is special,
or that the model's chat template (or, for DeepSeek-V4, the reference
encoder) writes, or that an output parser in this section reads
(`<think>`, `</think>`, `<tool_call>`, `</tool_call>`, `<tool_response>`,
`</tool_response>`, `<arg_key>`, `</arg_key>`, `<arg_value>`,
`</arg_value>`, `<|tool_call>`, `<tool_call|>`, `｜DSML｜`). Whitespace-only
added tokens, and non-special template pieces shorter than three scalars,
are not control tokens.

**Prompt.** Request text is every string the request supplies to the
renderer: system, user, assistant and tool message content, history
`reasoning_content`, tool-call names and arguments (keys and values), tool
definitions and their JSON schemas (keys and values), and template context
values. Control tokens MUST appear in the prompt token IDs only where the
template or encoder writes them. Request text that spells a control token
MUST encode as ordinary tokens.

The provider renders with each control-token occurrence in request text
replaced by a per-request placeholder, together with a fragment of two
scalars or more at either end of a request string (raw or
whitespace-trimmed) that adjacent template text could complete into a
control token. It splits the rendered prompt at the control tokens the
template wrote, restores the request text, and encodes each text section
with control-token matching off; a section that follows a control token is
encoded with the same non-first-section pre-tokenization as a whole-string
encode. A placeholder the template changed other than by carrying it (or by
`tojson` escaping) fails the request with `400 invalid_request`, as does a
section that would still encode to a control token.

When no request string holds control text or such a fragment, the prompt
MUST be the whole-string encode of the template rendering, so the token IDs
of every existing golden (GLM-5.3 template, DeepSeek-V4 encoder, Qwen,
Harmony) are unchanged. Non-control added tokens keep matching anywhere.

A request string that is entirely a control-token core (the token with
only delimiter characters `< > | / [ ] ｜ " ' { }` removed from its ends,
compared case-insensitively, as written, trimmed, or with the key rewrites
templates apply: `$` removed, `-` and space as `_`) is replaced whole, so a
template that writes `'<' ~ key ~ '>'` cannot assemble a control token from
it. Message `role` values and `type` values are exempt from this whole-string
rule (templates compare them with their own literals; the API holds them to
fixed vocabularies) but not from the occurrence and fragment rules. Equal
request strings get the same placeholder, so template comparisons between
request strings are unchanged. A string whose key-normalized form holds
control text is replaced whole as well. Adjacent text parts of one array
(content parts, or strings a template concatenates) that form control text
across a part boundary fail the request with `400 invalid_request`.
Assistant history that carries reasoning inline (`<think>…</think>answer`,
no `reasoning_content`) is split into `reasoning_content` and content the
way templates split it, and the split is used only when the template renders
it to exactly the text of the inline form; the think markers then come from
the template, and the prompt is unchanged from the inline rendering.

**Output.** End of reasoning, tool-call and DSML boundaries, and role and
stop markers MUST be read from sampled control-token IDs. Text the model
writes with ordinary tokens that spells a control token is literal text: it
does not end reasoning (§3.12), open or close a tool call (§3.1–§3.3),
or close reasoning for a grammar mask (§3.11). Inside the runtime, such text
carries a noncharacter mark (U+FDD0) before its last scalar on every decode
path (whole-sequence decode, streaming detokenizers, per-token decoders);
the mark is stripped from content, `reasoning_content`, tool-call names and
arguments, and detokenize results before they leave the runtime, so buyers
see exactly the text the model wrote. The grammar mask ends reasoning only
on the `</think>` control-token ID when the tokenizer defines one. Marks are
removed before a value is validated (JSON mode, `json_schema`, guaranteed
tool-call arguments), so validation sees exactly the returned value.
U+FDD0 is a noncharacter reserved for internal use; one the model writes
itself is removed with the marks, so removal is idempotent. Where stop-token text is removed between two pieces of
text, a mark joins them, so the pieces never read as one marker.

Exception (privacy filter): the local Responses and Anthropic Messages
adapters keep removing `<think>…</think>` spans from message content as
text. They can only hide text, never create structure.

These are prompt-encoding and output-parsing rules; they do not change native
MTP draft, verify or commit. Registers `SPEC-018-R009`.

## 4. Streaming Wire Shape

When `stream = true`, the buyer-visible response MUST use OpenAI-style SSE chat-completion chunks.

The v0.1 as-built streaming behavior is buffered-to-end for tool-enabled requests. It is not token-incremental for tool calls. v0.2 promotes token-incremental streaming per §10a.

**v0.2 applicability note:** §4 describes v0.1.x buffered-to-end streaming behavior. For v0.2.0+, §10d.4 and AC-40 through AC-45 are authoritative for tool-call streaming. The §4 buffered behavior remains the v0.1.x ratification language, including AC-8 and AC-9.

The provider MUST emit an initial chunk with:

- `choices[0].delta.role = "assistant"`;
- `choices[0].delta.content = ""`;
- `choices[0].finish_reason = null`.

When one or more tool calls are parsed, the provider MUST then emit one SSE event containing `choices[0].delta.tool_calls[]`. That event fires only after underlying generation completes and provider-side parsing succeeds.

Each streamed tool call delta MUST contain:

- `index`: zero-based array index matching the non-streaming `tool_calls[]` order;
- `id`: the complete provider-minted call ID;
- `type = "function"`;
- `function.name`: the complete function name;
- `function.arguments`: the complete final `arguments` string.

The v0.1 stream does not split `function.arguments` into additive partial substrings. Concatenation across deltas for a given `index` is therefore a single-fragment concatenation and MUST reproduce the non-streaming `function.arguments` string byte-for-byte.

After the tool-call delta event, the provider MUST emit a terminator chunk with:

- `choices[0].delta = {}`;
- `choices[0].finish_reason = "tool_calls"`.

The provider MAY then emit a usage chunk with `choices = []` and MUST end the stream with `[DONE]`.

`delta.content` and `delta.tool_calls` MUST NOT appear in the same SSE event in v0.1.

If tool parsing fails in a tool-enabled streaming request, the provider emits plain content after generation completes and uses the non-tool finish reason (`stop` or `length`).

Source: `phase3-binary/Sources/macprovider-cli/ModelRuntime.swift:481-603`, `phase3-binary/Sources/macprovider-cli/HTTPServer.swift:433-556`, `phase3-binary/Sources/macprovider-cli/InferenceRelay.swift:387-509`.

## 5. Error Taxonomy

SPEC-001 identifies `malformed_tool_call` as an adversarial workload name in its error-taxonomy acceptance coverage. SPEC-018 v0.1 does not ratify `malformed_tool_call` as a provider response-synthesis API error code; §10a promotes it to a structured signal in v0.2.

The v0.1 response-synthesis error behavior is:

- malformed recognized tool-call bodies fall back to plain assistant content;
- undeclared function names fall back to plain assistant content;
- duplicate JSON or Python argument keys fall back to plain assistant content;
- explicit `null`, non-object, or invalid JSON arguments fall back to plain assistant content;
- output containing recognized sentinels but no `modelID` family match falls back to plain assistant content (§3.2);
- output exceeding the §3.4 parser depth (32) or byte (256 KiB) caps falls back to plain assistant content;
- unsupported `tool_choice` values other than omitted, `null`, or `"auto"` produce HTTP 400 with code `unsupported_tool_choice` (**AMENDED v0.2.12:** §3.11 defines supported non-auto modes; every other model/runtime combination still fails explicitly);
- current phase3 provider input containing `role: "tool"` or assistant history `tool_calls[]` produces HTTP 400 with code `unsupported_tool_messages`.

Source: fallback behavior in `phase3-binary/Sources/macprovider-cli/ToolCallParser.swift:4-27`; provider scope validation in `phase3-binary/Sources/macprovider-cli/ModelRuntime.swift:909-940`; tests in `phase3-binary/Tests/macprovider-cliTests/HTTPServerReceiptTests.swift:99-155`.

SPEC-018 v0.1 imposes no `max_tool_calls` limit and no per-call `function.arguments` byte cap. No `tool_call_limit_exceeded` error exists in v0.1.

Disambiguation of v0.2+ commitments:
- **`function.arguments` byte cap** is committed to v0.2 per §10a #7 with fail-closed semantics; it is a v0.2 gating item for full Ring-1 product release, not a §10b future candidate.
- **Structured `malformed_tool_call` signal** is committed to v0.2 per §10a #5.
- **`max_tool_calls` cap and `tool_call_limit_exceeded` error** remain §10b future-enhancement candidates with no committed version.

If the underlying model reaches `max_tokens` mid-tool-call and no complete tool call can be parsed, the provider MUST NOT emit a partial tool call. It emits plain assistant content with `finish_reason = "length"` when the token limit is reached.

Source: `phase3-binary/Sources/macprovider-cli/ModelRuntime.swift:451-465`, `phase3-binary/Sources/macprovider-cli/ModelRuntime.swift:567-590`.

Coordinator request validation for malformed assistant-history `tool_calls[]` remains governed by SPEC-001 and SPEC-002. The coordinator uses HTTP 400 with code `invalid_tools` for invalid request-side tool schema.

Source: `phase4-coordinator/internal/buyer/server.go:2940-3007`.

## 6. Multi-Turn Round Trip

SPEC-001 and SPEC-002 define the request half for assistant-history `tool_calls[]` and `role: "tool"` messages. SPEC-018 adds the response-side ID invariant.

The provider-minted `tool_calls[].id` is opaque. A buyer-side agent framework that sends a subsequent `role: "tool"` message MUST echo the exact ID in `tool_call_id`. Coordinator and gateway components MUST NOT rewrite, canonicalize, strip, or reorder provider-minted IDs.

The coordinator MUST treat request-side `tool_calls` and `tool_call_id` values as pass-through fields after validation. This ratifies SPEC-002's value-typed pass-through rule for `tool_calls`.

Source: request validation in `specs/SPEC-001-phase3-binary.md:950-979` and `specs/SPEC-002-coordinator.md:2280-2318`; coordinator implementation in `phase4-coordinator/internal/buyer/server.go:1236-1240` and `phase4-coordinator/internal/buyer/server.go:2940-3007`.

**v0.1 implementation limitation (closed in §10a v0.2):** the current phase3 provider rejects multi-turn tool-result messages at the provider boundary with `unsupported_tool_messages`. Therefore, SPEC-018 v0.1 ratifies response synthesis and transport pass-through, but it does not certify a full second-turn provider request after tool execution. This is the v0.2 deliverable — the gate between "wire-shape compatibility certificate" and "actual Ring-1 product release" — per §10a.

Source: `phase3-binary/Sources/macprovider-cli/ModelRuntime.swift:920-940`; test coverage in `phase3-binary/Tests/macprovider-cliTests/HTTPServerReceiptTests.swift:124-155`.

## 7. Gateway Timeout Co-Requirement (informative)

Tool-call buffered-to-end response synthesis (§4) creates first-header latency on non-streaming requests: headers do not arrive at the gateway until the provider finishes generation and response synthesis. For large coding-class models (Qwen3-Coder-30B-class on M4) first-response latency can exceed 10 seconds, which was the pre-c823a96 gateway `ResponseHeaderTimeout` default.

c823a96 raised the default to 60 seconds; the current as-built gateway default is 300 seconds with validation requiring `coordinator_header_timeout_seconds >= max(coordinator_admission_seconds, effective non_stream_request_seconds)` and deploy validation requiring effective `non_stream_request_seconds > coordinator routing.request_timeout_s`.

§7 is **informative** in SPEC-018: the normative authority for gateway YAML configuration is SPEC-006 (buyer API gateway), and the normative authority for the coordinator-side request/header timeout ordering is SPEC-002 (coordinator). Compliant deployments of tool-call workloads need to satisfy the SPEC-002 / SPEC-006 timeout invariants — those SPECs hold the normative MUST. SPEC-018 records the rationale tying tool-call buffered-to-end synthesis to first-header latency so that a SPEC-006 amendment can absorb explicit tool-call-workload guidance.

Source for the current gateway timeout machinery: `phase5-gateway/internal/config/config.go:123-127`, `phase5-gateway/internal/config/config.go:183`, `phase5-gateway/internal/config/config.go:361-373`, `phase5-gateway/internal/config/config.go:462-475`, and `phase5-gateway/cmd/gateway/main.go:81-95`.

## 8. Coordinator and Gateway Pass-Through Invariants

Every transport component between provider runtime and buyer client MUST preserve tool-call fields opaquely unless this SPEC or an upstream SPEC explicitly authorizes validation.

### 8.1 Provider HTTP Server

The provider HTTP server emits the OpenAI non-streaming and streaming shapes. It MUST serialize `tool_calls[]` without raw model delimiters.

Source: `phase3-binary/Sources/macprovider-cli/HTTPServer.swift:776-891`; shape tests in `phase3-binary/Tests/macprovider-cliTests/HTTPServerReceiptTests.swift:53-97` and `phase3-binary/Tests/macprovider-cliTests/HTTPServerReceiptTests.swift:223-262`.

### 8.2 InferenceRelay

InferenceRelay MUST preserve the generated OpenAI JSON/SSE payloads as `data` strings when forwarding over the coordinator WebSocket relay. It MUST NOT parse, strip, reorder, or canonicalize `tool_calls[]`.

Source: non-streaming forward in `phase3-binary/Sources/macprovider-cli/InferenceRelay.swift:269-309`; streaming forward in `phase3-binary/Sources/macprovider-cli/InferenceRelay.swift:387-509`; frame send helpers in `phase3-binary/Sources/macprovider-cli/InferenceRelay.swift:532-564` and `phase3-binary/Sources/macprovider-cli/InferenceRelay.swift:566-650`.

### 8.3 Coordinator WebSocket Relay

The coordinator WebSocket relay MUST treat provider chunks as opaque payloads. It MUST route `InferenceResponseChunk.data` and `InferenceResponseEnd` frames by request ID and MUST NOT inspect tool-call fields.

Late encrypted frames for recently retired requests MUST be consumed according to c823a96 cleanup behavior and MUST NOT surface as spurious relay failures.

Source: `phase4-coordinator/internal/ws/relay.go:525-581`, `phase4-coordinator/internal/ws/relay.go:583-722`, `phase4-coordinator/internal/ws/relay.go:211-250`; frame shape in `phase4-coordinator/internal/ws/messages.go:199-225`.

### 8.4 Coordinator Buyer HTTP Forwarding

For WebSocket-backed non-streaming responses, the coordinator MUST write the provider response body bytes to the buyer without semantic rewriting. For WebSocket-backed streaming responses, it MUST write SSE chunks without rewriting `tool_calls[]`.

For direct provider HTTP streaming, the coordinator MAY inspect SSE events only to determine whether a response is commit-worthy. A `delta.tool_calls[]` event is **commit-worthy only if** the delta validates as minimal OpenAI tool-call shape AND passes the commit-validator DoS bounds:

- `index`: integer ≥ 0
- `id`: non-empty string
- `type == "function"`
- `function.name`: non-empty string
- `function.arguments`: present, a JSON string whose decoded value is a JSON object (an empty object `"{}"` is valid; arrays, scalars, or `null` are not)
- **`function.arguments` decoded JSON nesting depth ≤ 32** (Critic M-1 absorption)
- **`function.arguments` byte length ≤ 256 KiB** (Critic M-1 absorption)

Malformed or oversized pre-commit tool-call deltas — including `{"choices":[{"delta":{"tool_calls":[{}]}}]}` (empty tool-call object), `{"function":{"arguments":"[]"}}` (arguments decodes to non-object), and `{"function":{"arguments":"<256-KiB-of-nested-objects>"}}` (exceeds size or depth cap) — MUST NOT commit the response and MUST NOT settle provider-positive usage. This closes the Security H-1 commit-on-bogus-delta path AND the v0.1.3 Critic M-1 commit-validator DoS path (an adversarial provider sending arbitrarily deep nested JSON to exhaust the coordinator commit-signal goroutine's stack).

After commit, the coordinator MUST pass bytes through without rewriting `tool_calls[]`.

**Source (current commit-signal path to patch):** as-built `hasOpenAIDeltaSignal` at `phase4-coordinator/internal/buyer/server.go:2482-2605` currently accepts any non-empty `tool_calls[]` array (insufficient under v0.1.3). v0.1.3 IMPL prompt adds the minimal-shape validator + depth/byte-cap rejection to this code path and adds a new coordinator test that rejects `[{}]`, `{"function":{"arguments":"[]"}}`, and `{"function":{"arguments":"<256-KiB-of-nested-objects>"}}` while accepting only the minimal valid delta. Surrounding integration in `phase4-coordinator/internal/buyer/server.go:1982-2195`, `phase4-coordinator/internal/buyer/server.go:2320-2473`; existing commit-signal tests at `phase4-coordinator/internal/buyer/server_internal_test.go:70-103` (to be extended).

#### 8.4.1 Incremental-open validator (v0.2 token-incremental streaming)

For v0.2 token-incremental streaming, the v0.1.5 commit-worthy validator above is split. Before emitting or forwarding **any** SSE chunk containing `choices[].delta.tool_calls[]`, the provider and coordinator streaming paths MUST run an incremental-open validator.

The incremental-open validator MUST verify:

- the model family is verified for v0.2 tool-call streaming under the active family-selection rule;
- `function.name` is non-empty and declared in the request's enabled tools;
- `index` is stable for the tool call accumulator and is an integer ≥ 0;
- `id` has been minted for provider-emitted calls and matches the provider-emitted `^call_[a-f0-9]{32}$` domain;
- `type == "function"`;
- the first `function.arguments` value is a JSON-string fragment that can be concatenated into the eventual OpenAI `function.arguments` string.

Passing incremental-open permits buyer-visible streaming commit: the provider may start emitting OpenAI-style `tool_calls[].function.arguments` fragments keyed by `index`. It does **not** commit provider-positive settlement.

The current complete-JSON validator around `phase4-coordinator/internal/buyer/server.go:2674` is incompatible with OpenAI incremental fragments and MUST be replaced for streaming with the incremental-open / final-close pair in §8.4.1 and §8.4.2. This applies to both `forwardWSStreaming` (`phase4-coordinator/internal/buyer/server.go:2103`, buyer byte write at `:2149`) and `forwardStreaming` (`phase4-coordinator/internal/buyer/server.go:2279`).

#### 8.4.2 Final-close validator (v0.2 token-incremental streaming)

At end-of-stream, before provider-positive settlement is finalized, the provider and coordinator MUST run a final-close validator over the accumulated tool-call state.

The final-close validator MUST verify:

- every opened `tool_calls[].index` has a terminal accumulated argument string and no partial-open tool call remains at end-of-stream;
- each concatenated `function.arguments` value parses as a JSON object;
- decoded JSON depth is ≤ 32;
- each call's final unescaped `function.arguments` UTF-8 byte length is ≤ 1_048_576 bytes;
- the sum of all final unescaped `function.arguments` UTF-8 byte lengths in the response is ≤ 2_097_152 bytes;
- the stream emitted `finish_reason: "tool_calls"` for the choice;
- the transport reached its normal completion marker: `data: [DONE]` for HTTP SSE, or provider relay `complete` for WS-backed forwarding;
- no provider disconnect, timeout, relay error, authentication failure, truncation, or missing terminal marker occurred after incremental-open.
- for every streamed tool-call index, the byte concatenation of delivered `function.arguments` fragments exactly equals the finalized `CompletionResult.toolCalls[index].function.arguments`, with no missing/extra index and no non-prefix call skipped by a terminal OpenAI fallback.

Only final-close success permits money-path settlement commit. Absence of any one required final-close condition is final-close failure. Mid-stream cap-cross, malformed final JSON, non-object final arguments, depth overflow, per-call cap overflow, aggregate cap overflow, partial-open end state, missing `finish_reason:"tool_calls"`, missing normal completion marker, provider disconnect, timeout, relay error, authentication failure, truncation, or missing terminal marker after incremental-open is `FaultBreakerQualifying` and MUST settle zero provider-positive credits through the existing `phase4-coordinator/internal/buyer/billing_recorder.go:176` and `phase4-coordinator/internal/billing/formula.go:112` paths. These paths are unchanged by v0.2. Final-close failure MUST also produce no receipt for the turn and no sticky-route success write.

Existing coordinator paths already distinguish some post-commit transport failures: WS post-commit disconnect/timeout handling records `FaultBreakerQualifying` at `phase4-coordinator/internal/buyer/server.go:2239-2255`; direct-HTTP post-commit disconnect records it at `:2476-2487`; direct-HTTP clean EOF currently succeeds at `:2469-2471` and must be treated as clean for v0.2 tool-call streaming only if the final-close terminal conditions above are present.

#### 8.4.3 No withdrawal after streamed tool-call emission

OpenAI-style streaming has no primitive for withdrawing an already-emitted `tool_calls[]` delta. Once any `choices[].delta.tool_calls[]` chunk has been emitted to the buyer, the provider MUST NOT fall back to plain assistant content for that response.

If final-close fails after any tool-call delta has been emitted, including because delivered arguments differ from finalized arguments, the stream MUST terminate with an OpenAI-style `error` object on a terminating SSE event if the buyer connection can still be written, followed by `data: [DONE]`. The terminal-error SSE event MUST NOT carry `finish_reason: "tool_calls"`. The chunk that crosses a cap or violates final-close MUST NOT be forwarded. The provider MUST NOT sign or issue a receipt over finalized arguments that differ from delivered bytes. Buyer SDKs, including `openai-python` v2.44.0+ and openai-node, MUST surface the terminal error frame as an exception or failed stream, not as a successful assistant message with dispatchable `tool_calls[]`. v0.2 may include internal failure reasons in logs and the terminating error object, but it MUST NOT expose the v0.3 `usage.macprovider_malformed_tool_call` schema.

The buyer-visible streaming commit therefore happens at incremental-open; the settlement commit happens only at final-close. This preserves Cline-visible progress without allowing malformed or oversized provider output to earn provider-positive credits.

### 8.5 Gateway

The gateway MUST forward non-streaming response bodies and streaming SSE lines without semantic rewriting of `tool_calls[]`.

The streaming gateway MAY parse delta strings for token-estimate enforcement. It MUST count generated `function.arguments` string bytes and MUST NOT count `id`, `type`, or `name` strings as generated output.

Source: `phase5-gateway/internal/router/chat_proxy.go:237-516`, `phase5-gateway/internal/router/chat_proxy.go:652-717`; tests in `phase5-gateway/internal/router/server_test.go:2516-2580`.

## 9. Acceptance Criteria

AC-1. Given a request with enabled tool `foo`, `modelID` substring-matching `qwen2.5`, and model output `<tool_call>{"name":"foo","arguments":{"a":1}}</tool_call>`, the buyer-visible non-streaming response contains `choices[0].message.tool_calls[0].function.name == "foo"` and `choices[0].message.tool_calls[0].function.arguments == "{\"a\":1}"`.

AC-2. When any tool call is emitted, `choices[0].finish_reason == "tool_calls"`.

AC-3. For multiple recognized calls in one model output, response array order matches textual order.

AC-4. Response `tool_calls[].id` values start with `call_`, contain a lower-case hyphenless UUID suffix derived from a fresh ≥122-bit-entropy UUID, and are observed unique within the test response. (Non-collision is invariant by construction; no explicit per-response de-duplication loop is required.)

AC-5. Ambiguous duplicate argument keys produce no `tool_calls[]`; the response falls back to plain assistant content instead of first-key-wins or last-key-wins.

AC-6. Malformed recognized tool-call bodies produce no `tool_calls[]`; the response falls back to plain assistant content.

AC-7. Streaming tool-call responses contain no raw `<tool_call>`, `</tool_call>`, `<|python_tag|>`, or `<|eom_id|>` delimiters **at framing positions** — i.e., outside the JSON-escaped contents of `function.arguments` string values. (A legitimate tool call whose `arguments` discusses these tokens as data MUST succeed; the literal substring appearing inside an escaped JSON string value does NOT violate AC-7.)

AC-8. Streaming tool-call responses emit one complete `delta.tool_calls[]` event after generation completes, followed by a terminator chunk with `finish_reason == "tool_calls"`. For v0.2.0+, this v0.1.x buffered behavior is superseded by §10d.4 and AC-40 through AC-45.

AC-9. Concatenating streamed `function.arguments` fragments by `index` reproduces the non-streaming `function.arguments` string byte-for-byte. In v0.1 this is a single-fragment concatenation. For v0.2.0+, §10d.4 and AC-40 through AC-45 define token-incremental streaming.

AC-10. `delta.content` and `delta.tool_calls` do not appear in the same SSE event.

AC-11. Coordinator WebSocket relay preserves provider-emitted `tool_calls[]` JSON across `InferenceResponseChunk.data` without stripping, reordering, or canonicalizing fields.

AC-12. Gateway non-streaming and streaming forwarding preserves provider-emitted `tool_calls[]` fields without semantic rewriting.

AC-13. Historical v0.1: `tool_choice` values other than omitted, `null`, or `"auto"` fail with HTTP 400 code `unsupported_tool_choice` at the provider boundary. **AMENDED v0.2.12:** §3.11 defines the bounded non-auto support matrix; unsupported combinations retain this 400 and MUST NOT be rewritten to `auto`.

AC-14. Current provider requests containing `role: "tool"` messages or assistant-history `tool_calls[]` fail with HTTP 400 code `unsupported_tool_messages`. (v0.1 ratifies this as the first-turn-only limitation; closed in §10a v0.2.) For v0.2.0+, AC-14 is superseded by AC-26 and AC-27; the v0.1.x error path is no longer the desired behavior, and the v0.2.0 success path is. AC-14 remains in the SPEC for historical lock discipline.

AC-15a. **Code default + validation (CI-verifiable).** Gateway default `coordinator_header_timeout_seconds` is 300; validation rejects configurations where `coordinator_header_timeout_seconds < max(coordinator_admission_seconds, effective non_stream_request_seconds)`, and deploy validation rejects configurations where effective `non_stream_request_seconds <= coordinator routing.request_timeout_s`. `coordinator_request_seconds` may exceed the header timeout only when `non_stream_request_seconds` is explicitly set to a shorter value covered by the header timeout and the cross-component coordinator wall remains ordered correctly. Verified by `phase5-gateway/internal/config/config_test.go:30-90` and `phase4-coordinator/dist/check-deploy-config.sh`.

AC-15b. **Live deploy evidence (release smoke / manual evidence).** Live tool-call workload deployments configure effective `timeouts.non_stream_request_seconds > coordinator routing.request_timeout_s` and `timeouts.coordinator_header_timeout_seconds >= max(coordinator_admission_seconds, effective non_stream_request_seconds)`. Verified by the deploy-gate script `phase4-coordinator/dist/check-deploy-config.sh` C2/C2b and an operator-recorded JSON artifact from the live gateway YAML.

AC-16a. **First-turn wire-shape smoke (CI-local).** An OpenAI Python SDK 1.x client pointed at the buyer URL parses the first assistant tool-call response for the canonical `get_weather`-style loop without response adapters. Covered by `test/integration/tool_calling/openai_tool_call_e2e.py:14-18`, `:147-165`.

AC-16b. **Framework-level smoke (release smoke / manual evidence).** When v0.1 is configured against at least one OpenAI-wire-native agent framework (one of: Cline, Aider, OpenCode, Continue, Vercel AI SDK), the framework's chat-completions client returns successfully from the first assistant tool-call response (i.e. the SDK's return-handling completes without raising; the framework's agent loop reaches the "decide whether to execute the tool" step) without macprovider-specific adapters. Per AC-14, the second turn is expected to fail; the framework-level smoke confirms first-turn shape parity reaches the framework's execute-decision boundary, not multi-turn loop completion. Claude Code, Cursor IDE chat, and other non-OpenAI-wire frameworks are explicitly NOT v0.1 compatibility targets (see §1).

AC-17. For non-streaming receipt-bearing responses, SPEC-015 v0.3 §5.1–§5.3 canonical output object includes canonicalized `tool_calls[]` when tool calls are emitted. (Streaming receipts are out of scope per SPEC-015 v0.3.)

AC-18. A non-streaming Qwen3-Coder-class tool-call response completes through any production gateway deployment satisfying the SPEC-002 / SPEC-006 timeout invariants. Marked as **release smoke / manual evidence**: the integration runner `test/integration/tool_calling/openai_tool_call_e2e.py` produces a JSON artifact recording the `OPENAI_BASE_URL`, model SKU, response shape, and completion latency. v0.1 does not pin a specific public deployment URL.

AC-19. **modelID-match-required (Security C-1 (a)).** A request with enabled tools whose `modelID` does NOT substring-match any §3.1 family row produces no `tool_calls[]`, even when the underlying model output contains recognized sentinel markup (`<tool_call>`, `<|python_tag|>`). The response is emitted as plain assistant content.

AC-20. **Buyer-side validation obligation visibility (Security C-1 (b)).** Public documentation (README, examples, AC-16a/AC-16b harnesses) MUST state that emitted `tool_calls[]` reflect model output, not provider-verified intent, and that buyer-side agent frameworks MUST validate before execution. macprovider MUST NOT semantically validate `tool_calls[].function.name` or `function.arguments` against the buyer's tool policy.

AC-21. **Commit-worthy delta minimal-shape validation + DoS bounds (Security H-1 + Critic M-1).** The coordinator commit-signal code path (§8.4) MUST validate that any `delta.tool_calls[]` event chosen as commit-worthy has integer `index`, non-empty `id` string, `type == "function"`, non-empty `function.name`, and `function.arguments` as a JSON string whose decoded value is a JSON object with nesting depth ≤ 32 and byte length ≤ 256 KiB. Malformed or oversized pre-commit deltas — including `[{}]` (empty tool-call object), `{"function":{"arguments":"[]"}}` (arguments decodes to non-object), and `{"function":{"arguments":"<256-KiB-of-nested-objects>"}}` (exceeds depth or byte cap) — MUST NOT commit the response or settle provider-positive usage. Verified by a new coordinator test on the commit-signal path that rejects all three forms and accepts the minimal valid shape.

AC-22 (formerly mixed-sentinel fallback): **REMOVED in v0.1.3.** v0.1.2 §3.6 mixed-sentinel rule was dropped per Critic H-3 (DoS vector against legitimate Qwen workflows). AC-22 is intentionally left as a placeholder so that downstream SPEC consumers tracking AC numbers do not silently re-index; AC numbers from AC-23 onward retain their v0.1.2 values. AC numbers are stable across SPEC-018 versions; once assigned, an AC number is never reused or renumbered, even if the AC content is amended.

AC-23. **Forward compatibility invariant (PD r2 Q-1, §10c) — reworked v0.1.3 to fix Critic H-1.** A v0.2-or-later regression test captures non-streaming tool-call response fixtures **from the candidate vN.M release** (with any new fields, deltas, or finish reasons enabled) and verifies that a **v0.1.3-baseline** client parser (OpenAI Python SDK pinned to the exact semver recorded in `tools/version-pins/openai-python-spec-018-v0_1_3-baseline.txt` — this file is committed as part of the v0.1.4 IMPL prompt obligation per §1.2, and is the externally-shipped baseline against which existing buyers integrate) successfully parses each response without raising on unknown fields and without rejecting due to schema validation. The v0.1.3-fixture-vs-v0.1.3-parser tautology direction that v0.1.2's AC-23 specified is explicitly NOT sufficient; the test MUST exercise the new-emission-shape-against-old-parser direction. Verified as a release gate for any SPEC-018 vN.M version that follows v0.1.3.

AC-24. **Coordinator request-side pass-through verification (Critic M-3 absorption).** Coordinator request-side `tool_calls[]` and `tool_call_id` pass-through fidelity is verified at the WebSocket frame layer by a unit test inspecting the outbound `InferenceRequest` frame for byte-equivalence with the buyer-supplied `tool_calls[]` and `tool_call_id` field bytes (after request validation per SPEC-001 / SPEC-002). The test does not require the provider to accept the request — it asserts that what the coordinator forwarded matches what the buyer sent. This closes the §6 normative-MUST-without-AC gap; AC-11 / AC-12 cover response-side fidelity, AC-24 covers request-side.

**v0.2.0+ AC applicability note:** AC-14 is the v0.1.x ratification criterion (`role:"tool"` + assistant-history `tool_calls[]` fail with `unsupported_tool_messages`). For v0.2.0+, AC-14 is SUPERSEDED by AC-26/AC-27 (accept + render). The v0.1.x error path is no longer the desired behavior; the v0.2.0 success path is. AC-14 remains in the SPEC for historical lock discipline.

AC-25a. **#1 Multi-turn end-to-end Cline release gate, CI-amenable fixture.** A headless Cline fixture using VS Code extension ID `saoudrizwan.claude-dev` / Cline v4.0.0 (or the exact version pinned in `tools/version-pins/cline-spec-018-v0_2_2.txt` if the marketplace patch version advances before IMPL lock), a pinned public test repo commit, and a pinned prompt runs through gateway → coordinator → v0.2 phase3 provider without a macprovider-specific Cline adapter. The fixture workspace MUST include `specs/SPEC-018-agentic-tool-calling.md` as a possible `read_file` target so the session can read content containing native tool-call markup without triggering any v0.2 prompt-echo self-DoS. The fixture MUST emit a machine-readable JSON session transcript with: Cline version, repo URL and commit, prompt SHA-256, ordered turns, raw OpenAI request/response or SSE transcript hashes, tool call IDs, tool categories, argument byte lengths, timing fields, provider/coordinator request IDs, streaming mode header, `usage.macprovider_model_hash_observed` value per provider response, and pass/fail summary. Automated assertions require ≥ 20 provider turns after the initial user request, ≥ 30 total tool calls/results, tool categories covering directory listing/search, file read, file edit (full-write or patch), and shell command, ≥ 3 file edits across ≥ 2 files, ≥ 2 shell command runs with at least one failing command followed by a successful recovery turn, ≥ 1 assistant-history `tool_calls[]` echo plus matching `role:"tool"` result after turn 1, Cline session success whether `usage.macprovider_model_hash_observed` is a known lowercase hex hash or `null`, no Cline branching on the value, and no `unsupported_tool_messages`, provider-side 5xx, malformed pre-commit tool delta, final-close failure, or missing `X-MacProvider-Streaming-Mode`. Fail condition: any criterion missing, transcript schema invalid, Cline behavior differs based on known-vs-unknown `usage.macprovider_model_hash_observed`, SPEC-018 self-reading breaks a legitimate follow-up tool call, or a macprovider-specific Cline adapter is required.

AC-25b. **#1 Multi-turn end-to-end Cline manual recorded smoke.** A human-recorded session against the actual Cline VS Code extension using the same pinned repo/prompt class completes the AC-25a workflow through gateway → coordinator → v0.2 phase3 provider. Evidence is a video or screenshot set plus transcript/log artifact and qualitative UX assessment. This is release evidence, not a CI gate.

Cline tool category mapping for AC-25a/AC-25b: legacy Cline VS Code extension names `list_files`, `search_files`, `read_file`, `write_to_file`, `execute_command`; ClineCore names `bash`, `editor`, `read_files`, `apply_patch`, `search`. The acceptance criteria require the categories, not a specific legacy or current tool name.

AC-26. **#1 `role:"tool"` accepted and rendered.** A request containing a valid `role:"tool"` message with string `content` and valid `tool_call_id` is accepted by the provider and rendered into the selected family-native tool-result markup before inference. Empty string content passes. Implementation MUST produce byte-equivalent output to the §3.8 Qwen3 and Llama-3.3 family fixtures where upstream templates are byte-specifiable, or structurally equivalent output with the exact upstream tokenizer-config artifact pinned where the SPEC uses structural fixture requirements. Fail condition: HTTP 400 `unsupported_tool_messages`, dropped `tool_call_id`, rendering that omits the tool result, or non-equivalence to §3.8 fixtures.

AC-27. **#1 Assistant-history `tool_calls[]` echo accepted and rendered.** A request replaying an earlier assistant message with valid `tool_calls[]` is accepted and rendered into native family tool-call markup so the model sees its prior calls. Implementation MUST produce byte-equivalent output to the §3.8 Qwen3 and Llama-3.3 family fixtures where upstream templates are byte-specifiable, or structurally equivalent output with the exact upstream tokenizer-config artifact pinned where the SPEC uses structural fixture requirements. Fail condition: structured fields are ignored, stripped by `ChatMessage`, rejected solely because they are assistant-history tool calls, or non-equivalence to §3.8 fixtures.

AC-28. **#1 Tool-result content request cap.** A `role:"tool"` message whose `content` is 256 KiB UTF-8 bytes or less is accepted if otherwise valid; a single `role:"tool"` `content` value larger than 256 KiB fails the whole request with HTTP 413, OpenAI-style error envelope, code `tool_result_too_large`, and `param: "messages[i].content"`. The provider MUST NOT truncate and continue.

AC-29. **#1 Multi-turn receipt prompt-hash regression.** Non-streaming receipt regression tests prove that changing a replayed `tool_call_id` or assistant-history `tool_calls[]` changes `prompt_hash`. Fixture: two otherwise identical multi-turn requests differ only in one `tool_call_id`, then only in one assistant-history `function.arguments`; both changes produce distinct prompt hashes. Fail condition: either change leaves `prompt_hash` unchanged.

AC-30. **#6 Provider-emitted ID format preserved.** Newly synthesized provider output IDs continue to match `^call_[a-f0-9]{32}$` and preserve the v0.1.5 `call_` prefix plus lowercase hyphenless UUID-hex suffix. Fail condition: provider emits mixed-case, punctuation, non-`call_` prefix, or shorter/longer IDs.

AC-31. **#6 Request-accepted ID format.** Request validation accepts assistant-history `tool_calls[].id` and `role:"tool".tool_call_id` values matching `^call_[A-Za-z0-9]{16,64}$`, including mixed-case alphanumeric OpenAI-style IDs, and rejects missing prefix, empty suffix, suffix shorter than 16, suffix longer than 64, `_`, `-`, `.`, `/`, `:`, whitespace, or non-ASCII. Failures return HTTP 400 code `invalid_tool_call_id`.

AC-32. **#6 Cross-message consistency.** Request validation enforces all seven §10d.6 cross-message rules before inference. Pass fixtures include one assistant tool call followed by one matching tool result, one assistant message with N distinct calls followed by N matching results in any order after that assistant, and a latest assistant call with no result. Fail fixtures include missing `tool_call_id`, malformed ID, unknown ID, tool result before assistant call, duplicate assistant `tool_calls[].id`, and duplicate tool results; failures use one of `invalid_tool_call_id`, `tool_call_id_not_found`, `duplicate_tool_call_id`, or `tool_call_result_out_of_order`.

AC-33. **#6 Cross-session Cline resume.** A recorded Cline conversation containing macprovider-emitted `call_[a-f0-9]{32}` IDs from one provider process is replayed through a fresh provider process or fresh WebSocket connection. The provider accepts the request and reaches inference without consulting or requiring a live minted-ID registry. Fail condition: rejection solely because the current process/session did not mint the ID.

AC-34. **#6 Buyer-fabricated ID acceptance.** A request with a buyer-fabricated assistant `tool_calls[].id` and matching `role:"tool".tool_call_id`, both matching `^call_[A-Za-z0-9]{16,64}$` and internally consistent, is accepted. The test asserts request acceptance only. Fail condition: rejection because the ID lacks provider provenance, or any retroactive settlement/receipt state is created for the fabricated prior event.

AC-35. **#7 Constants and parser/coordinator alignment.** Parser and coordinator tests assert identical public constants: per-call argument cap `1_048_576`, per-response aggregate cap `2_097_152`, and JSON depth cap `32`. Fail condition: either side is stricter or looser, or uses a different byte-counting helper for public v0.2 behavior.

AC-36. **#7 Per-call inclusive boundary.** A final unescaped `function.arguments` UTF-8 byte length of exactly `1_048_576` succeeds; `1_048_577` fails closed with per-call reason `byte_cap_exceeded`. Fixture should include a `write_to_file`-style JSON object and verify that the outer response JSON escaping overhead is not counted. Fail condition: exact-boundary rejection or +1 acceptance.

AC-37. **#7 Aggregate inclusive boundary.** Multiple tool calls whose summed final unescaped `function.arguments` UTF-8 byte length is exactly `2_097_152` succeed when each call is ≤ 1 MiB; aggregate `2_097_153` fails closed with reason `response_byte_cap_exceeded`. Fail condition: exact aggregate rejected, aggregate +1 accepted, or only per-call limits enforced.

AC-38. **#7 UTF-8 unescaped byte-counting domain.** Fixtures containing multi-byte Unicode and JSON-escaped characters are counted by UTF-8 bytes of the final unescaped `function.arguments` string obtained after JSON/SSE parsing and fragment concatenation, not Unicode scalar count and not outer escaped JSON bytes. Fail condition: a below-cap character count with above-cap UTF-8 byte length succeeds.

AC-39. **#7 Streaming cap-cross terminal path.** In streaming, if accepting the next decoded `function.arguments` fragment would exceed the per-call or per-response cap, the crossing chunk is not forwarded, the stream emits a terminating OpenAI-style SSE error object followed by `data: [DONE]`, and the coordinator marks `FaultBreakerQualifying` with zero provider-positive credits. The OpenAI-wire SDK ecosystem (`openai-python` v2.44.0+, openai-node, etc.) may surface the terminal SSE error frame as an exception or failed stream. AC-39 verifies this terminal-error behavior for the openai-python ecosystem. Fail condition: crossing bytes reach buyer, stream falls back to content, or credits settle positive.

AC-40. **#4 OpenAI incremental streaming shape.** Streaming tool-call output follows OpenAI wire shape under `openai==2.44.0`: accumulators are keyed by `tool_calls[].index`; first delta for an index carries `id`, `type:"function"`, and `function.name`; subsequent deltas may carry only `function.arguments` fragments. Fail condition: every fragment repeats full metadata as a required parser dependency, no stable index exists, or the SDK cannot accumulate the stream.

AC-41. **#4 Streaming/non-streaming byte-equivalence.** For the same model output and canonical output builder, non-streaming `tool_calls[i].function.arguments` bytes equal the concatenation of streaming fragments for the same `index` byte-for-byte. Fail condition: chunk boundaries, escaping, key ordering, or streaming canonicalization changes the accumulated argument string.

AC-42. **#4 §8.4 split enforced.** Tests prove incremental-open runs before any `tool_calls[]` chunk is emitted and final-close gates provider-positive settlement. A malformed first delta fails before buyer-visible commit; a stream that passes incremental-open but fails final-close terminates with SSE error + `[DONE]` and zero provider-positive settlement. Fail condition: settlement commits at incremental-open or final-close is skipped.

AC-43. **#4 AC-23s streaming forward-compat regression.** A release-gate test pins `openai==2.44.0`, mocks `/v1/chat/completions`, and serves the same request as both non-streaming response and streaming SSE response splitting the same `arguments` string. The pinned streaming reader accumulates without parse error; accumulated `id`, `type`, `name`, `finish_reason`, and `function.arguments` bytes match non-streaming, and unknown additive fields are tolerated. AC-43's no-parse-error requirement applies only to SUCCESSFUL streams. Terminal-error streams (AC-39) are expected to raise exceptions in the buyer SDK. Fail condition: old parser rejects the v0.2 successful stream or accumulated bytes differ.

AC-44. **#4 Cline large write streaming evidence.** In the AC-25a/AC-25b Cline evidence, at least one file-edit tool call has final `function.arguments` length ≥ 64 KiB and at least three argument deltas arrive before `finish_reason:"tool_calls"`. Provider-side timestamp instrumentation is REQUIRED: `t_tool_call_open_detected` (provider-internal native opening detected), `t_first_forwarded_sse_byte` (coordinator-side first forwarded SSE byte for that tool-call argument stream), and `t_first_gateway_byte` (gateway-side first byte delivered to the buyer connection). Timing measurements assume NTP-anchored clock skew `|t_provider - t_gateway| ≤ 100 ms` at request start, verified via heartbeat. Operators MUST run NTP on provider Macs and gateway hosts. v0.2 does NOT inherit this from another SPEC; it is a v0.2 prerequisite for AC-44 to be measurable. IMPL prompt will add `chrony` / `timesyncd` to the deployment checklist. Deterministic provider benchmark fixture: `qwen3-32b-4bit-mlx`, pinned prompt in the AC-25 fixture repo that induces a ≥64 KiB file edit, and recorded expected first-tool-call-open detection time for that model/hardware. Per-class hardware target is measured with skew correction: `t_first_gateway_byte - t_tool_call_open_detected - clock_skew_offset` p95 ≤ 1500 ms on M4, ≤ 3000 ms on M2/M3 in the deterministic provider fixture, where `clock_skew_offset` is measured at request start. Fail condition: missing timestamps, missing heartbeat skew verification, p95 above target after skew correction, or the large edit is buffered to one final delta when streaming is enabled.

AC-45. **#4 Operator kill switch, per-(buyer, provider) downgrade, and buyer-visible diagnostic.** Operator configuration can force buffered-to-end behavior for streaming requests without changing the public wire contract, and 3 malformed incremental streams from the same buyer to the same provider within a 5-minute window trigger automatic downgrade to buffered-to-end for that buyer's future requests to that provider only. The downgrade lifts after 10 minutes with no further malformed streams from that buyer to that provider. Every v0.2 response includes `X-MacProvider-Streaming-Mode` with one of `incremental`, `buffered_kill_switch`, or `buffered_provider_downgrade`. Fixtures cover all three values and assert correlation between the header, operator/provider/buyer tuple state, and request log. AC-45c adversarial-buyer fixture: one buyer repeatedly induces malformed streams from a provider; other buyers sticky-routed to the same provider continue to receive `incremental` unless their own tuple crosses the downgrade threshold. Fail condition: no kill switch exists, the kill switch changes request/response schema, one buyer's malformed incremental stream disables streaming for other buyers or globally for all providers, downgrade fails to recover after the clean interval, the header is absent, or the header value disagrees with operator/provider/buyer state.

**AMENDED v0.2.12 (AC-45):** The closed diagnostic enum additionally accepts `buffered_tool_selection` for §3.11 non-auto complete-generation validation holdback. This value is independent of operator/tuple downgrade state; the existing auto-path downgrade and recovery requirements are unchanged. Tests MUST distinguish this holdback from a kill switch or provider downgrade.

AC-46. **#2 Minimal model-hash binding observation.** Every provider response in v0.2 includes additive, non-canonicalized `usage.macprovider_model_hash_observed`. Buyer-visible behavior is field-present plus JSON type-correct only: the value is `null | "^[a-f0-9]{64}$"`. This field is observation-only in v0.2 and MUST NOT drive v0.2 parser selection or settlement. It gives buyers and v0.3 registry work passive evidence to log the served `model_hash` against the modelID-declared family. Provider self-test: when the provider's own `model_hash` subsystem reports a known hash, the field MUST be that lowercase hex value; when unknown, the field MUST be `null`. AC-46 fixtures cover (a) buyer-side type assertion that every v0.2 response has the field present with type null or lowercase SHA-256 hex, and (b) provider-side log/release-gate assertion that known/unknown branches match the provider's local hash subsystem state. Fail condition: buyer-visible missing field, non-null non-hex value, inclusion in SPEC-015 canonical output binding, v0.2 enforcement based on a registry that §10c has explicitly deferred, or provider self-test mismatch against local `model_hash` state.

AC-47. **#4 Final-close terminal completeness on provider EOF/disconnect.** For both `forwardWSStreaming` and `forwardStreaming`, after incremental-open has emitted or forwarded any `tool_calls[]` chunk, provider EOF/disconnect/timeout/relay error/authentication failure/truncation/missing terminal marker before all §8.4.2 terminal conditions are satisfied results in zero provider-positive credits, `FaultBreakerQualifying` recorded, no receipt, no sticky-route success write, and a terminal SSE error if the buyer connection can still be written. Fail condition: clean EOF alone is treated as final-close success, credits settle positive, receipt is emitted, sticky success is written, or either coordinator path lacks coverage.

AC-48a. **#4 Post-final-close-error stream does not dispatch tools — openai-python ecosystem.** A fixture using `openai-python` v2.44.0+ streaming reader emits a valid incremental-open and partial accumulated arguments, then triggers final-close failure. The terminal-error stream MUST NOT deliver a successful assistant message with dispatchable `tool_calls[]` to the SDK accumulator, and the terminal-error SSE event MUST NOT carry `finish_reason:"tool_calls"`. This is the generic SDK-side gate for the openai-python ecosystem. Fail condition: the SDK exposes a successful assistant tool call after the terminal error.

AC-48b. **#4 Post-final-close-error stream does not dispatch tools — Cline integration.** A fixture using Cline VS Code extension v4.0.0 through its OpenAI-compatible provider path (`sdk/packages/llms/src/providers/vendors/openai-compatible.ts`, importing `@ai-sdk/openai-compatible` from the Vercel AI SDK) emits a valid incremental-open and partial accumulated arguments, then triggers final-close failure. The terminal-error stream MUST NOT deliver dispatchable `tool_calls[]` to Cline's `AgentRuntime`, and the terminal-error SSE event MUST NOT carry `finish_reason:"tool_calls"`. This is the Cline-specific money-path gate and is separate from AC-48a. Fail condition: Cline exposes or executes a successful assistant tool call after the terminal error.

AC-50. **#1 Aggregate raw request-body cap.** A request body whose raw byte length is greater than 4 MiB fails before inference with HTTP 413 `request_body_too_large` (or the SPEC-006 buyer-API aligned request-body-too-large code if SPEC-006 already owns that exact spelling). The provider/coordinator MUST NOT parse, truncate, or partially validate an over-cap body and continue. Fail condition: >4 MiB body reaches inference or returns a retryable/provider error instead of a non-retryable request-size error.

AC-51. **#1 Aggregate tool-result content cap.** The sum of all `role:"tool".content` UTF-8 byte lengths across `messages[]` greater than 1 MiB fails before inference with HTTP 413 `tool_results_aggregate_too_large`. The per-message 256 KiB `tool_result_too_large` cap remains independently enforced. Fail condition: aggregate >1 MiB succeeds, is silently truncated, or is reported only after provider inference starts.

AC-52. **#1 Aggregate assistant-history arguments cap.** The sum of all assistant-history `tool_calls[].function.arguments` UTF-8 byte lengths across `messages[]` greater than 2 MiB fails before inference with HTTP 413 `tool_call_arguments_aggregate_too_large`. The per-call 1 MiB `tool_call_arguments_too_large` cap remains independently enforced. Fail condition: aggregate >2 MiB succeeds, is silently truncated, or is reported only after provider inference starts.

AC-53. **#1 Maximum messages array length.** AMENDED v0.2.8. Historical (v0.2.0–v0.2.7): a request with `messages[]` array length greater than 256 failed before inference with HTTP 400 `messages_too_long`. Fail condition then: 257 or more messages reached prompt rendering or provider inference.

v0.2.8: there is no independent `messages[]` count cap. A request MUST NOT be rejected solely because `messages[]` length exceeds 256. Admission remains bounded by AC-50 raw request body, AC-51 aggregate tool-result bytes, AC-52 aggregate assistant-history arguments, AC-54 total assistant-history tool calls, and the served model's context window. Fail condition: a well-formed request under those caps is rejected with `messages_too_long` or otherwise fails before inference solely due to message count.

AC-54. **#1 Maximum assistant-history tool calls.** A request whose assistant messages contain more than 128 total `tool_calls[]` entries across all messages fails before inference with HTTP 400 `too_many_tool_calls`. Fail condition: 129 or more assistant-history tool calls reach prompt rendering or provider inference.

AC-55. **#6 Linear cross-message tool_call_id validation.** Cross-message `tool_call_id` validation MUST be O(messages[] + tool_calls[]) using a linear-time profile such as one pass with maps/sets for seen assistant IDs and fulfilled tool results. Pass fixture: a request with 256 messages including 128 assistant tool calls, each with a unique ID and valid matching structure, completes validation in bounded linear time under the implementation's recorded operation counter or benchmark threshold. Adversarial fixture: 128 duplicate IDs fails with `duplicate_tool_call_id` and validation MUST NOT perform more than 256 × 128 pairwise comparisons or equivalent repeated scans. Fail condition: O(N^2) validation, unbounded runtime growth on the fixture, or duplicate IDs reported with a non-canonical code.

AC-57. **#743 Harmony final-channel filtering.** For a `gpt-oss` modelID with Harmony token IDs, completed `analysis` channel bodies and non-tool `commentary` channel bodies are suppressed, and `choices[0].message.content` / streaming `delta.content` expose only completed `final` channel body tokens except for the rule-5 visible-final truncation case. A fixture containing `analysis`, non-tool `commentary`, and `final` frames returns exactly the final body as assistant content. Length/request-stop fixtures that end inside a visible `final` body may return only the filtered visible prefix generated so far; equivalent truncation inside hidden, header, constrain, or function-call spans fails closed, except (v0.3.1) a `length` finish inside an `analysis` body, which returns `finish_reason:"length"` with empty content and the reasoning, and a request stop string inside a hidden span, which is not a stop. Fail condition: hidden-channel text, channel headers, structural markers, non-tool commentary, or post-request-stop tool calls appear in buyer-visible content.

AC-58. **#743 Harmony structured tool-call conversion.** A fixture with `commentary to=functions.<declared_name>` plus a valid JSON object body terminated by the Harmony call token produces OpenAI `tool_calls[]` with a §2.1-compatible `id`, `type:"function"`, matching `function.name`, and validated JSON-object `function.arguments`; `message.content` is `null` when no final-channel content exists. Fail fixtures cover undeclared function names, malformed JSON, duplicate JSON keys, non-object JSON, a function-recipient frame lacking the call-token terminator, and a call-token terminator outside a declared function recipient. These failures use the existing retryable `malformed_tool_call_final_json` final-close code, emit no successful tool call, and leak no hidden-channel content.

AC-59. **#743 Harmony streaming parity and marker non-leakage.** Streaming Harmony parsing operates on generated token IDs, either incrementally or from cumulative snapshots, and never emits partial Harmony markers, channel headers, constrain labels, hidden bodies, or incomplete tool-call JSON as `delta.content` or successful `delta.tool_calls[]`. Successful streaming accumulation matches the non-streaming response's final-channel content and tool-call semantics for the same token-ID sequence. Fail condition: marker/header leakage, partial tool dispatch before the Harmony call token, or divergence between successful streaming and non-streaming accumulation.

AC-60. **#743 Harmony completion-token accounting.** Harmony `usage.completion_tokens` counts only token IDs from `final` channel body spans that become buyer-visible assistant content, including the rule-5 visible-final truncation prefix when that narrow exception applies. Tool-call JSON body tokens, `analysis` body tokens, non-tool `commentary` body tokens, structural markers, headers, constrain labels, and call/end/return markers are excluded. A tool-call-only Harmony response has `completion_tokens = 0`. Fail condition: any hidden/tool-call/structural token contributes to `completion_tokens`, or emitted visible final-channel tokens are omitted from the count.

AC-61. **#743 Non-Harmony byte identity.** For modelIDs that do not match the §3.1 Harmony row, enabling the Harmony parser changes no decoded response bytes, no Qwen/Llama parser-family selection, no `tool_calls[]` synthesis result, and no token accounting relative to SPEC-018 v0.2.10 for the same generated output. Regression fixtures cover plain text, Qwen tool-call markup, Llama tool-call markup, decoded Harmony-marker-looking text under non-Harmony modelIDs, and every §3.10 rule 6 cleanup pattern at every two- and three-way split point. Each fixture MUST prove streamed bytes equal non-streaming bytes and the defensive cleanup-rewrite re-anchoring fallback was not used. Fail condition: the Harmony parser changes non-Harmony content bytes, existing parser behavior changes, Harmony marker-looking decoded text alone synthesizes a tool call, stream/non-stream bytes differ, or a known cleanup pattern reaches the re-anchoring fallback.

AC-62. **v0.2.7 function-XML hyphenated tool name.** For a Qwen modelID with enabled tool `buzz-dev-mcp__shell` and model output `<function=buzz-dev-mcp__shell><parameter=command>echo hi</parameter></function>` (with or without an enclosing `<tool_call>` wrapper), the non-streaming response contains `choices[0].message.tool_calls[0].function.name == "buzz-dev-mcp__shell"` and `function.arguments == "{\"command\":\"echo hi\"}"`. Fail condition: the hyphenated name is rejected under the old Python-identifier rule and the XML leaks as plain assistant content, or the tool call is dropped.

AC-63. **v0.2.7 streaming undeclared function-XML name fails closed.** For a Qwen modelID whose only enabled tool is `buzz-dev-mcp__shell`, incremental streaming of `<function=evil-dev-mcp__wipe><parameter=path>/</parameter></function>` emits NO `delta.tool_calls[]` for `evil-dev-mcp__wipe`; the undeclared name is fail-closed before any buyer-visible tool-call delta. A declared name under the same conditions DOES stream a `tool_calls[]` delta. Fail condition: a streamed tool-call delta carries a function name not among the request's enabled tools.

AC-64. **v0.2.7 function-XML hyphenated parameter name.** For a Qwen modelID with enabled tool `buzz-dev-mcp__shell` and model output `<function=buzz-dev-mcp__shell><parameter=work-dir>/tmp</parameter></function>`, the emitted `function.arguments` is a JSON object with key `work-dir` (`{"work-dir":"/tmp"}`). Fail condition: the hyphenated parameter key is rejected and the tool call is dropped or leaked as plain content.

AC-65. **v0.2.9 serial stop after first complete tool (AMENDED v0.3.0: explicit `false` only; omitted is parallel).** For a Qwen modelID with enabled tools, `parallel_tool_calls` omitted or `false`, and model output a complete declared JSON tool object followed by leftover markup or a second tool, the provider stops generation after the first complete valid call, the stream terminal is `finish_reason:"tool_calls"`, `tool_calls[]` contains only that first call, and leftover is not buyer-visible content. Fail condition: generation continues until a request timeout, the stream dies with `malformed_tool_call`, leftover tags remain in `content`, or a second tool is emitted.

AC-66. **v0.2.9 explicit parallel keeps multi-call order.** For the same two-call model output as AC-65 with `parallel_tool_calls: true`, `tool_calls[]` preserves both calls in textual order. Fail condition: the second call is dropped.

## 10. Future versions — Required, then Enhancement

### 10a. Required for full Ring-1 product (v0.2 normative targets)

**Reader note**: §10a is locked v0.1.5 historical content. For v0.2.0+ active scope and the lock-amendment status of items listed here, see §10d.0 reader note + §10c.1 amendment log.

Each item below is a v0.2 deliverable that gates the "actual Ring-1 product" release. A user running Cline / Aider / OpenCode / Continue / Vercel AI SDK against macprovider for real coding work needs ALL of these, not just some:

1. **Multi-turn provider acceptance.** Provider accepts `role: "tool"` messages and assistant-history `tool_calls[]` without rejecting at the provider boundary. Closes AC-14 limitation. This is the gate between v0.1 wire-shape-certificate and v0.2 actual-product.
2. **Model-hash → family registry (closes Security C-1 path (c)).** Extends the live SPEC-008 Pillar A + SPEC-011 v0.5 `model_hash` infrastructure already plumbed end-to-end in production: the `ModelHash` + `HashStatus` fields on the coordinator's pool/provider struct (`phase4-coordinator/internal/pool/provider.go:132-133`), heartbeat-driven `model_hash` updates (`phase4-coordinator/internal/pool/provider.go:1001-1052`), hash-verification routing exclusion/eligibility (`phase4-coordinator/internal/buyer/server.go:3291-3324`; helper predicates at `phase4-coordinator/internal/buyer/server.go:3873-3913`), and the `/v1/status` `model_hash` block. v0.2 adds a registry mapping `model_hash` → tool-call grammar family on top of this infrastructure. The parser selects grammar from the verified loaded `model_hash`, not from the buyer-supplied `modelID` substring. **Buyer-facing impact:** prevents a provider from advertising a tool-call-capable model family while serving a different model or grammar. Design questions to resolve in v0.2 SPEC: where the registry lives (binary, coordinator-pushed catalog, community-signed root), curation model, and registry update frequency. Fail-closed semantics are pre-locked as a v0.1.3 invariant — see §10c.
3. **Prompt-echo guard.** Parser refuses to synthesize `tool_calls[]` whose entire markup (sentinel + body + close-sentinel) appears verbatim in the request prompt content. Closes the residual prompt-injection vector where a tool-call-capable model echoes hostile content from a poisoned user prompt.
4. **Token-incremental streaming promotion.** Tool-call streaming MAY emit `delta.tool_calls[].function.arguments` as additive partial substrings as generation proceeds. Release gate: SDK compatibility, byte-equivalence of concatenated deltas vs. non-streaming `arguments`, and parse-failure fallback tests pass. v0.1 ratifies buffered-to-end (§4); v0.2 promotes.
5. **Structured `malformed_tool_call` signal.** Parse failures (malformed body, duplicate keys, undeclared name, sentinel-without-modelID, depth/byte-cap exceeded) surface as a structured response-side signal — e.g. a `malformed_tool_call` field in the response object or a response header — so buyers can programmatically distinguish "normal model text" from "recognized tool-call parse failed." Replaces the current silent plain-content fallback observability gap (Security M-3).
6. **Multi-turn `tool_call_id` validation (Q3 closure).** Defines the buyer-side rule when a `role:"tool"` message echoes a `tool_call_id` that does not match any provider-minted ID — accept-and-treat-as-untracked, reject as `invalid_tool_call_id`, or behave per a SPEC-018-defined policy.
7. **`function.arguments` size cap (Q4 closure).** Defines a per-call and per-response cap on `function.arguments` byte length with fail-closed behavior. Closes the Security M-1 parser-DoS vector.

### 10b. Future enhancements (no committed version)

Items below are interesting but neither v0.2-gating nor on a named timeline:

- Structured output `response_format: {"type":"json_schema", ...}` response synthesis. (Same parser surface as tool calling; promoted when the wire contract for §10a #4 streaming-incremental stabilizes.)
- Prefix-cache request/response signaling. Requires SPEC-006 header-allowlist allocation (SPEC-006 owns the `X-MacProvider-*` namespace per its §2.X header-allowlist machinery); no concrete header name is reserved in SPEC-018.
- Per-call or per-response `max_tool_calls` cap.
- SDK examples or helper libraries (Python, TypeScript) for tool-call workloads. SDK packaging lives in SPEC-006 / a dedicated SDK SPEC, not in SPEC-018 — wire-shape is normative here, library packaging is downstream.
- Promotion of `id` minting from a per-response opaque UUID to a `(provider_id, request_id, choice_index)`-scoped identifier (Security M-2 v0.3+ candidate).

### 10c. Forward compatibility invariant (additive-only guarantee) + v0.1.3-locked v0.2 invariants

Future SPEC-018 versions (v0.2 and beyond) **MUST preserve the v0.1.3 non-streaming response shape** defined in §2 (`role`, `content`, `tool_calls[]` schema with `id`, `type`, `function.name`, `function.arguments`; `finish_reason = "tool_calls"`). A client that successfully parses a v0.1.3 non-streaming tool-call response MUST continue parsing the equivalent v0.2+ response without code changes.

**The `id` value format** defined in §2.1 (`call_<uuid-hex-lowercase-without-hyphens>` — fresh ≥122-bit-entropy UUID, lowercase hex without hyphens, `call_` prefix) is part of the protected shape (Critic M-4 absorption). Multiple OpenAI-shape SDK validators and downstream tooling have soft expectations that tool_call IDs begin with `call_`. Future ID rescope (§10b — promotion to a `(provider_id, request_id, choice_index)`-scoped identifier) MUST either preserve the `call_` prefix as a leading substring of the new format, or land via a **major** SPEC-018 version bump that explicitly retires §10c for the `id` field with operator notice.

Future versions MAY add new fields, new SSE delta shapes, or new finish reasons — but additions MUST NOT break existing parsing. Specifically:

- **Streaming improvements (§10a #4 token-incremental promotion)** MAY emit additive partial-string `function.arguments` deltas across multiple SSE events, but the concatenation of those deltas for a given `index` MUST reproduce the v0.1.3 byte-for-byte single-fragment behavior (AC-9).
- **Multi-turn (§10a #1)** MAY accept `role:"tool"` and assistant-history `tool_calls[]` request messages, but MUST NOT change the schema of the assistant tool-call response shape (§2) produced when a multi-turn request succeeds. (v0.2 promotion of AC-14's HTTP 400 error path to a success path is permitted under additive-only; the protection here is the shape of the successful response, not the error.)
- **Model-hash → family registry (§10a #2)** MAY change which providers are eligible to synthesize tool calls, but MUST NOT change the wire shape of synthesized calls.
- **Structured `malformed_tool_call` signal (§10a #5)** MAY add a new response field or header, but MUST NOT remove or rename existing v0.1.3 response fields.
- **`function.arguments` byte cap (§10a #7)** MAY cause a request to fail closed, but MUST NOT silently rewrite a tool call that would have succeeded under v0.1.3.

**v0.1.3-locked v0.2 invariant (Narrative Q-1 + Critic M-2 absorption — relocated from §10a #2).** The v0.2 model-hash → family registry MUST require unknown-or-unregistered `model_hash` to **fail closed** for tool-call synthesis: the response falls back to plain assistant content; no `tool_calls[]` are synthesized. v0.2 MUST NOT include a provider-operator-only override that bypasses this fail-closed semantics — operator-only overrides without buyer consent are non-compliant. A buyer-consent override IS permitted: the provider MAY perform tool-call synthesis under an unregistered `model_hash` if and only if (a) the buyer's request includes an explicit consent header (e.g. `X-MacProvider-Allow-Unregistered-Hash: <model_hash>`), AND (b) the response includes a mandatory field at `choices[0].message` scope indicating `model_hash_unregistered: true` so that downstream tooling can detect the consent path. The precise header name and response field name are deferred to the v0.2 SPEC; the buyer-consent invariant is locked here.

**AMENDED v0.2.0/v0.2.1:** the v0.1.3-locked clause requiring v0.2 to enforce unknown-`model_hash` fail-closed via a registry is amended to defer registry to v0.3. Rationale: narrow v0.2 scope (Cline drop-in) made the curation work strategically premature. v0.2 mitigates via §8.4.2 tightened final-close + AC-46 minimal model-hash binding observation. Full registry is v0.3 §10a #2.

**AMENDED v0.2.3:** §3.9 (v0.2.1-introduced minimal prompt-echo guard) is DELETED. v0.2.3 ships WITHOUT prompt-echo mitigation. Residual risk: a same-family model may emit a tool call whose markup appears verbatim in untrusted prompt content (for example, `role:"tool"` content from a `read_file` of a file containing native tool-call markup). v0.3 delivers the full guard with whitespace normalization, tool-description scope coverage, Cline-shaped false-positive testing, and proven absence of self-DoS via SPEC-018-self-reading case. Rationale: the v0.2 minimal guard (deleted) had three exploitable defects (whitespace bypass on single newline, scope-incomplete around `tools[]` / `function.parameters` / `function.arguments`, self-DoS on legitimate Cline `read_file` of SPEC-018.md). Shipping the minimal guard was strictly worse than not shipping a guard. Path (a) precedent: when a defense feature is found to be net-negative under realistic conditions, delete it and document residual risk explicitly.

**v0.2.0 cap invariant.** SPEC-018 v0.2.0 establishes response-side `function.arguments` public baseline caps of 1_048_576 UTF-8 bytes per call and 2_097_152 UTF-8 bytes per response, counted on the final unescaped argument string with inclusive comparison. Future v0.2.x versions MAY raise either cap. Future v0.2.x versions MUST NOT lower either cap for default no-header behavior, MUST NOT change the inclusive boundary rule, and MUST NOT change the byte-counting domain. Lowering a cap requires a major SPEC-018 version bump or explicit buyer opt-in defined by a later SPEC.

This invariant gives buyers a stable platform: code written against v0.1.3 wire shape continues to work in v0.2 and beyond, and security guarantees the v0.1.3 SPEC commits to cannot be silently bypassed by the v0.2 implementer. AC-23 (reworked v0.1.3, baseline-pin filename corrected v0.1.4, baseline version aligned v0.1.5) verifies the additive invariant via a regression test that captures vN.M responses and parses them with a v0.1.3-baseline parser (semver pinned in `tools/version-pins/openai-python-spec-018-v0_1_3-baseline.txt`).

### 10c.1 Lock-amendment discipline

SPEC-018 v0.2 introduces and exercises a lock-amendment precedent: a previously LOCKED normative claim (introduced as MUST in a prior SPEC version) CAN be amended in a later version IF AND ONLY IF the change-log entry for that later version:

(a) Names the specific clause being amended (cite the original version + section).
(b) States the strategic rationale (why the amendment is needed; what scope or product decision drove it).
(c) Names the replacement mitigation OR explicitly documents the residual risk.
(d) Carries the amendment label "AMENDED v<X.Y.Z>" in the original clause's location (preserved as historical text + amendment paragraph).

Silent scope cuts of locked invariants are NON-COMPLIANT. Future SPEC-018 versions invoking this precedent MUST satisfy (a)-(d) AND enumerate the amendment in this section's amendment log. Future SPEC versions invoking this precedent for OTHER v0.2 invariants MUST satisfy the same (a)-(d) rules and add an enumerated entry. AC numbers are stable across SPEC-018 versions; once an AC is assigned a number, that number is never reused or renumbered, even if the AC content is amended.

Amendment log:
- Amendment 11 (v0.3.5, Related: #2107): §3.12 v0.3.0 effort pass-through is
  normalized only for `none`/`minimal` on GLM-5.3, gpt-oss and Qwen3.8. Rationale:
  unsupported low-effort inputs must not silently request maximum reasoning.
  Mitigation: `low` is the lowest supported level; other values, unknown
  families, DeepSeek-V4 chat mode and the structured-output override are preserved.
- Amendment 1 (v0.2.1): §10c v0.1.3-locked model-hash registry requirement → deferred to v0.3. Rationale: narrow v0.2 scope makes registry curation strategically premature. Mitigation: AC-46 model-hash observation channel + §8.4.2 final-close tightening.
- Amendment 2 (v0.2.3): §3.9 v0.2.1-introduced minimal prompt-echo guard → DELETED. Rationale: minimal guard had three exploitable defects making it net-negative vs. no guard (whitespace bypass; scope incomplete; self-DoS via Cline reading SPEC-018.md). Residual risk: same-family echo attack remains unmitigated in v0.2. Mitigation: deferred to v0.3 full guard.
- Amendment 3 (v0.2.8): AC-53 / §10d.1 v0.2.0-locked maximum `messages[]` length 256 → DELETED as an independent cap. Rationale: the count cap is not a model constraint and blocks legitimate coding-agent sessions (Pi/Cline 300+ messages); OpenRouter and OrcaRouter impose no message-count limit. Residual risk: large-but-under-body-cap arrays still cost validation CPU. Mitigation: AC-50 4 MiB raw-body cap (public gateway SPEC-006 default `request_body_bytes` may be stricter), AC-51/AC-52 aggregate byte caps, AC-54 tool-call count, AC-55 linear validation, and the served context window.
- Amendment 10 (v0.3.4, #2111): §3.1 `dsml` row and §3.12 DeepSeek-V4 prompt encoding. Rationale: DeepSeek-V4 has no chat template; its calls and prompts follow `encoding_dsv4.py`. Mitigation: the encoder and parser are tested against the Python reference (golden prompts and parsed completions); undeclared names and malformed markup fail closed as in every grammar. Tokenizer parity: literal CR/LF in Split regexes are escaped in memory only for this family; all 14 provider requests and four reference goldens assert exact pinned-reference token IDs, including punctuation/newline merges.
- Amendment 9 (v0.3.1, #2107): §3.1 Qwen bare bodies, §3.10 rules 1a/5 and AC-57 (analysis as `reasoning_content`, final-only request stops, `length` inside analysis), §3.11 ordinary `parameters` objects for guaranteed selection and catalog-alias profile identity. Rationale: each failed on a real catalog model in the #2107 conformance run (Qwen2.5-Coder bare JSON; gpt-oss 502 on a stop string and on `max_tokens` 8; Qwen3.6 400 on a schema without `additionalProperties:false`). Mitigation: bare bodies only as the whole output with declared names; hidden channels still never reach content; strict schemas keep full validation. Residual risk: a non-strict schema's arguments are checked only for required keys.
- Amendment 5 (v0.3.0, #2107): auto mode follows the OpenAI default — omitted `parallel_tool_calls` collects every call; only explicit `false` is serial. Guaranteed modes keep the §3.11 cardinality rule. Grammar selection moves from model-ID substrings to the loaded template (§3.2), tool history to the model's own template (§3.8), and guaranteed selection to the declared capability (§3.11).
- Amendment 4 (v0.2.9): §2.2 v0.1-locked “preserve all N recognized tool calls” → scoped to `parallel_tool_calls: true`. Omitted/`false` is serial: stop after the first complete valid tool. Rationale: agent loops (Pi) omit the field and execute one tool per turn; leftover decode after a valid tool hangs or kills the stream. Residual risk: a client wanting two tools in one assistant message must send `parallel_tool_calls: true`. Mitigation: explicit request boolean; default matches Pi.

- Amendment 8 (v0.2.16): §3.11 exact identity matrix adds the catalog-pinned Qwen3-Coder-30B-A3B-Instruct and Qwen3-30B-A3B-Instruct-2507 4bit profiles. Their upstream templates use different call grammars with the same non-thinking assistant suffix. Release requires designated-Studio required/named, stream/non-stream and tool-history correctness acceptance for each added identity; template fixtures alone are not qualification. Existing schema, token, byte, cardinality and output-holdback bounds remain unchanged. Unqualified aliases remain unsupported.
- Amendment 7 (v0.2.15): §3.11 v0.2.12 "the guarantee is output validation after ordinary model generation" → guaranteed-call profile with named-only tool rendering and an assistant-turn call prefill. Rationale: on CLI 1.8.251 the qualified model ignored the selection instruction (wrong function for a named choice, prose for `required`), so the guarantee failed live. Mitigation: per-model profile, prefill only after a closed think block, parser over prefill plus continuation, unchanged complete-output validation. Residual risk: arguments are still unconstrained by the decoder and can fail validation; a template whose generation prompt does not match its profile falls back to validation only.
- Amendment 6 (v0.2.14): §3.11 "Function-XML MUST NOT be recovered into a successful call" → only function-XML outside one complete template-grammar call per envelope is excluded. Rationale: the only qualified model's chat template instructs function-XML, so the v0.2.12 rule made every guaranteed turn fail. Mitigation: exact grammar, declared names and parameters only, schema-directed typing with strict JSON for non-string values, markup inside values rejected, and the unchanged complete-output validation. Residual risk: a string value that legitimately contains call markup fails validation instead of succeeding.
- Amendment 5 (v0.2.12): §5/AC-13 v0.1 auto-only rejection → §3.11 explicit model/runtime matrix; v0.2.9 §2.2 serial early-stop and §10d.4 incremental tool emission → ordinary `auto` only, with complete-generation holdback for `required`/named; AC-45 adds `buffered_tool_selection` to its diagnostic enum. Rationale: selected modes must be preserved and successful calls must satisfy the selected name, schema and cardinality. Mitigation: strict bounds, capability routing, full holdback and explicit failures. Residual risk: generation may fail validation; no fabricated or repaired call is substituted.

Note: §10c.1 covers both locked-content amendments (e.g., Amendment 1 amended §10c which was v0.1.3-locked) AND in-flight draft-content revisions (e.g., Amendment 2 deleted §3.9 which was v0.2.1-introduced and not yet locked). v0.3 governance MAY refine this distinction; v0.2.4 treats both classes under the same (a)-(d) discipline.

Future SPEC-018 v0.X.Y versions exercising this precedent MUST add an enumerated entry here.

### 10d. v0.2 deliverables

v0.2.0 is the narrow Cline-drop-in release. It implements four deliverables: #1 multi-turn provider acceptance, #4 token-incremental streaming promotion, #6 multi-turn `tool_call_id` validation, and #7 response-side `function.arguments` byte caps. The v0.1.5 normative content remains locked; §10d adds behavior required after v0.1.5.

**v0.2.0+ reader note:** §10d supersedes §10a's earlier seven-item v0.2 target list for v0.2.0+ scope determination. Deliverables #2 (model-hash registry), #3 (prompt-echo guard full version), and #5 (structured `malformed_tool_call` signal) are deferred to v0.3 per §10c / §10c.1 amendments and the narrow Cline drop-in v0.2 product scope. §10a is preserved as v0.1.5 locked-content historical reference. §11 Q1 is RESOLVED by §10d (anchor framework = Cline).

Why Cline gates v0.2: Cline (https://github.com/cline/cline) is the v0.2 anchor framework because (a) ~1M+ VS Code marketplace installs make it the largest OpenAI-wire agentic-coding tool; (b) heavy multi-turn tool-call workload (`read_file`/`write_to_file`/`execute_command`/etc., 20-50 iterations per session) stress-tests the full agentic loop; (c) `write_to_file` arguments include full file contents, exercising the streaming UX and per-call byte cap; (d) open-source + active community enables real-session evidence collection for the v0.2 release gate. Other §1-listed OpenAI-wire frameworks are expected-compatible observation targets; their compatibility matrix is v0.3+.

§10d subsection numbers (§10d.1, §10d.4, §10d.6, §10d.7, plus pre-deliverable §10d.0 / §10d.0.1 and post-deliverable §10d.8) intentionally mirror the design-deliverable identifiers from `specs/design/spec-018/SPEC-018-v0_2-design-synthesis.md`. The non-sequential numbering is intentional. Reader convenience: §10d.1 = Multi-turn provider acceptance; §10d.4 = Streaming; §10d.6 = tool_call_id validation; §10d.7 = byte cap.

#### 10d.0 v0.2 error envelope

All v0.2-introduced HTTP and terminal SSE errors MUST use an OpenAI-style envelope with these minimum fields:

```json
{
  "error": {
    "type": "invalid_request_error | api_error | upstream_provider_error",
    "code": "<stable enum value>",
    "message": "<human-readable>",
    "param": "<optional JSON path>",
    "retryable": true,
    "request_id": "<UUID>",
    "inference_ran": false,
    "settlement_ran": false
  }
}
```

`param` MAY be omitted when no single request JSON path owns the failure. `retryable`, `inference_ran`, and `settlement_ran` are booleans. `request_id` MUST be the gateway/coordinator request identifier visible in logs.

The codes in this table are buyer-visible HTTP/SSE error envelope codes. Internal plain-content fallback reasons are NOT buyer-visible error codes in v0.2 — they manifest as the absence of synthesized `tool_calls[]` plus normal plain assistant content. v0.2.3 deletes the v0.2.1 minimal prompt-echo guard and therefore has no `prompt_echo_blocked` buyer-visible or internal guard-trigger code path. v0.3 will expose malformed-tool-call diagnostics as a structured `usage.macprovider_malformed_tool_call.reason` enum.

Stable v0.2 error codes:

| Code | Type | Retryable |
|---|---|---|
| `byte_cap_exceeded` | `upstream_provider_error` | false |
| `response_byte_cap_exceeded` | `upstream_provider_error` | false |
| `malformed_tool_call_final_json` | `upstream_provider_error` | true |
| `provider_stream_downgraded` | `api_error` | true |
| `request_body_too_large` | `invalid_request_error` | false |
| `tool_result_too_large` | `invalid_request_error` | false |
| `tool_results_aggregate_too_large` | `invalid_request_error` | false |
| `tool_call_arguments_too_large` | `invalid_request_error` | false |
| `tool_call_arguments_aggregate_too_large` | `invalid_request_error` | false |
| `messages_too_long` | `invalid_request_error` | false |
| `too_many_tool_calls` | `invalid_request_error` | false |
| `invalid_tool_call_id` | `invalid_request_error` | false |
| `tool_call_id_not_found` | `invalid_request_error` | false |
| `duplicate_tool_call_id` | `invalid_request_error` | false |
| `tool_call_result_out_of_order` | `invalid_request_error` | false |
| `unsupported_modelID_for_multi_turn` | `invalid_request_error` | false |

The code `invalid_tools` used in §5 and §10d.1 for malformed assistant `tool_calls[]` request-shape failures is INHERITED from pre-existing SPEC-001 / SPEC-002 request validation. It remains stable but is not enumerated in the v0.2.X-specific code table above to avoid duplicating cross-SPEC ownership.

#### 10d.0.1 Minimal model-hash observation

Every v0.2 provider response MUST include additive `usage.macprovider_model_hash_observed`. Buyer-visible validation is limited to field presence and JSON type `null | "^[a-f0-9]{64}$"`. Provider self-test MUST assert that the value is lowercase SHA-256 hex when the provider's local `model_hash` subsystem reports a known served model hash and `null` when that subsystem reports unknown. The field is non-canonicalized, observation-only, and MUST NOT affect v0.2 parser/profile selection, settlement, or SPEC-015 output binding. Its purpose is forward compatibility for the v0.3 registry: buyers can passively log the served `model_hash` against the modelID-declared family before registry enforcement exists. Cline and other OpenAI clients need not act on this field in v0.2; macprovider release evidence and logs capture it for diagnostics and v0.3 registry preparation.

#### 10d.1 Deliverable #1 — Multi-turn provider acceptance

Provider accepts full OpenAI `messages[]` replay each turn. The provider MUST remain stateless across turns: it validates only the in-request tool-call chain and MUST NOT require a session-scoped registry of IDs minted by the current provider process, WebSocket connection, or HTTP session.

Provider MUST accept `role:"tool"` messages with valid string `content` and valid `tool_call_id`. Empty string content MUST be accepted. `content:null` MUST fail request validation. Provider MUST accept assistant-history `tool_calls[]` and render them into the model's native chat template so the model sees its prior tool calls. This chooses the synthesis option (b): validate format + cross-message consistency, then re-render into native tool-call markup. Ignoring structured fields breaks multi-turn agent state; rejecting by original minting family or process breaks Cline conversation resume.

The §3.8 tool prompt-template profile owns multi-turn input rendering. It is separate from the §3.1 parser-family registry: §3.1 handles output parsing, while §3.8 handles input rendering. v0.2 keys the renderer by modelID-match per §3.2; the v0.3 registry candidate will move the profile key to verified `model_hash`.

`role:"tool"` `content` is capped at 256 KiB UTF-8 bytes per individual message. A larger value MUST reject the whole request with HTTP 413, OpenAI-style error envelope, code `tool_result_too_large`, and `param: "messages[i].content"`. The provider MUST NOT silently truncate because truncation changes the command/file output the model reasons over.

Assistant-history `tool_calls[].function.arguments` is capped at 1_048_576 UTF-8 bytes per call, in the same byte-counting domain as §10d.7. A larger value MUST reject the whole request with HTTP 413 and code `tool_call_arguments_too_large`.

Aggregate request-side caps for v0.2:

- Total raw request body cap: 4 MiB at the coordinator/provider boundary. Gateway deployments using SPEC-006 defaults may be stricter (`request_body_bytes: 1048576` in SPEC-006 §13.5, with request-body limit enforced before quota/admission per §7.4 and 413 semantics per §15.1).
- Total decoded `role:"tool"` content bytes across all messages: 1 MiB.
- Total assistant-history `function.arguments` bytes across all messages: 2 MiB, aligned with the §10d.7 per-response aggregate cap.
- No independent `messages[]` array-length cap (AMENDED v0.2.8; historical v0.2.0–v0.2.7 maximum was 256).
- Maximum total tool calls across all assistant messages: 128.

`messages[]` length is not independently capped. Long coding-agent sessions MUST be admitted when they remain inside the body, aggregate-byte, tool-call-count, and context-window bounds. Implementations MUST NOT emit `messages_too_long` for count-based rejection.

The implementation MUST enforce raw-body caps before JSON parse where possible, decoded string caps during parse/validation, and cross-message `tool_call_id` validation before prompt rendering. Cross-message validation MUST be O(messages[] + tool_calls[]) using maps/sets for IDs; O(N^2) repeated scans across the conversation are non-compliant.

Request-side failure modes:

| Shape | v0.2 behavior |
|---|---|
| Raw request body > 4 MiB | HTTP 413 `request_body_too_large` |
| `role:"tool", content:""` | Accept. Empty command output is legitimate. |
| `role:"tool", content:null` | HTTP 400 `invalid_request`, `param:"messages[i].content"` |
| `role:"tool"` missing `tool_call_id` | HTTP 400 `invalid_tool_call_id`, `param:"messages[i].tool_call_id"` |
| `tool_call_id` failing format regex (see §10d.6) | HTTP 400 `invalid_tool_call_id` |
| `tool_call_id` no prior assistant `tool_calls[].id` in same request | HTTP 400 `tool_call_id_not_found` |
| Duplicate tool result for same ID | HTTP 400 `duplicate_tool_call_id` |
| Assistant `tool_calls[]` malformed (depth/shape) | HTTP 400 `invalid_tools` |
| Assistant-history `function.arguments` > 1 MiB | HTTP 413 `tool_call_arguments_too_large` |
| Aggregate assistant-history `function.arguments` bytes > 2 MiB | HTTP 413 `tool_call_arguments_aggregate_too_large` |
| `role:"tool"` content > 256 KiB | HTTP 413 `tool_result_too_large` |
| Aggregate `role:"tool"` content bytes > 1 MiB | HTTP 413 `tool_results_aggregate_too_large` |
| `messages[]` length > 256 | Admit when inside remaining caps (AMENDED v0.2.8; historical HTTP 400 `messages_too_long`) |
| Total assistant-history `tool_calls[]` entries > 128 | HTTP 400 `too_many_tool_calls` |
| No §3.8 profile maps for a multi-turn `modelID` | HTTP 400 `unsupported_modelID_for_multi_turn` |

Coordinator validation MUST mirror these failures before provider dispatch. Existing coordinator request structs already preserve `tool_call_id` and `tool_calls` at `phase4-coordinator/internal/buyer/server.go:1241-1245`; validation additions belong near `phase4-coordinator/internal/buyer/server.go:3089`.

Receipt canonicalization has no schema change in v0.2. `PromptCanonicalizer.swift:5` already canonicalizes `messages`, including `tool_call_id` and `tool_calls` at `:31`. v0.2 IMPL MUST add regression coverage proving a multi-turn `prompt_hash` changes when `tool_call_id` or assistant-history `tool_calls[]` changes.

AC-14 transition: v0.1.5 ratified `unsupported_tool_messages` as an expected error path for `role:"tool"` and assistant-history `tool_calls[]`. v0.2.0 changes AC-14 to a success path for valid multi-turn requests. This is forward-compatible and additive under §10c because it expands accepted request shapes without changing the successful assistant tool-call response schema.

#### 10d.4 Deliverable #4 — Token-incremental streaming promotion

**AMENDED v0.2.12:** This incremental-emission contract applies to ordinary `auto` turns. §3.11 `required`/named turns use full generation holdback before any generated content or calls are exposed.

For Cline-targeted compatible models, v0.2 streaming defaults to token-incremental tool-call streaming. Operator configuration MUST be able to force buffered-to-end behavior as a kill switch. Auto-downgrade attribution is per-(buyer, provider) tuple, NOT per-provider for all buyers: 3 malformed streams from the same buyer to the same provider within a 5-minute window downgrade that buyer's future requests to that provider to buffered-to-end. The downgrade lifts after 10 minutes of no further malformed streams from the same buyer to the same provider. This configurability is operational and MUST NOT be exposed as a public wire negotiation surface in v0.2.

Streaming mode is exposed to buyers via the non-negotiating diagnostic response header `X-MacProvider-Streaming-Mode`. Values: `incremental` (default for v0.2 Cline-compatible models), `buffered_kill_switch` (operator-disabled), `buffered_provider_downgrade` (auto-downgraded due to malformed stream history for that buyer/provider tuple), `buffered_tool_selection` (v0.2.12 non-auto output validation holdback). The header is observation-only — buyers MUST NOT use it for negotiation in v0.2.

The Cline v4.0.0 anchor framework drives OpenAI-compatible chat completions through Vercel AI SDK (`@ai-sdk/openai-compatible`), not openai-python. Cline-specific terminal-SSE-error behavior is gated by AC-48b using `sdk/packages/llms/src/providers/vendors/openai-compatible.ts`; openai-python ecosystem behavior remains gated separately by AC-39 and AC-48a.

Provider streams `function.arguments` incrementally per OpenAI wire format. The buyer accumulates deltas by `tool_calls[].index`. The first delta for each index carries the provider-minted `id`, `type:"function"`, and `function.name`; subsequent deltas carry additive `function.arguments` string fragments.

Example shape:

```text
data: {"choices":[{"index":0,"delta":{"role":"assistant"},"finish_reason":null}]}

data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_0123456789abcdef0123456789abcdef","type":"function","function":{"name":"write_to_file","arguments":""}}]},"finish_reason":null}]}

data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"content\":\""}}]},"finish_reason":null}]}

data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"<chunk>"}}]},"finish_reason":null}]}

data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\",\"path\":\"/tmp/demo.txt\"}"}}]},"finish_reason":null}]}

data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

data: [DONE]
```

Streaming `tool_calls[].function.arguments` and assistant `delta.content` concatenations MUST equal their non-streaming finalized bytes byte-for-byte. The provider enforces this by withholding the §3.10 rule 6 cleanup-pattern proper-prefix suffix before either content or argument emission and flushing finalized text at end-of-stream. The immutable buyer-delivered concatenation remains the streaming output, structured-output terminal-validation, and settlement content domain per SPEC-015 §N.5. Chunk boundaries remain transport-only. Any tool-argument byte mismatch, extra streamed index, or non-prefix OpenAI fallback skip is a §8.4 final-close failure: terminal error, zero provider-positive credits, and no receipt.

§8.4 defines the commit split. Incremental-open runs before any `tool_calls[]` chunk is emitted and permits buyer-visible streaming commit. Final-close runs at end-of-stream and gates money-path settlement commit. If final-close fails after emission, the stream terminates with an OpenAI-style `error` object on a terminating SSE event followed by `data: [DONE]` if the buyer connection can still be written; the error event MUST NOT carry `finish_reason:"tool_calls"`. Provider-output malformed deltas, mid-stream cap-cross, missing `finish_reason:"tool_calls"`, missing transport terminal marker, provider disconnect/timeout/relay/auth failure/truncation after incremental-open, or any other final-close failure are `FaultBreakerQualifying` and settle zero provider-positive credits through existing `billing_recorder.go:176` and `formula.go:112` paths.

The coordinator MUST pass provider SSE bytes containing split `tool_calls[].function.arguments` to the buyer byte-identically for both `forwardWSStreaming` (`phase4-coordinator/internal/buyer/server.go:2103`, buyer byte write at `:2149`) and `forwardStreaming` (`phase4-coordinator/internal/buyer/server.go:2279`). This is the streaming-side analogue to AC-24. The current validator around `server.go:2674` requires complete JSON-object arguments and is incompatible with OpenAI incremental fragments; v0.2 replaces it with §8.4.1 and §8.4.2.

Concurrent streaming budget: maximum concurrent active tool-call streams per coordinator process is bounded by SPEC-006 buyer-API connection/concurrency limits for public traffic (SPEC-006 §2.4 and §7.1 default per-account concurrent requests = 2) plus coordinator deployment configuration. Where no stricter deployment cap exists, recommended coordinator process cap is 64 concurrent buyer streams. Total streaming accumulator memory budget = max_concurrent × 2 MiB. Per-buyer streaming-accumulator budget = 2 MiB × max_concurrent_per_buyer; `max_concurrent_per_buyer` is operator-configurable but MUST be ≤ 4 for v0.2.

AC-23s extends AC-23 for streaming forward compatibility. Note: in design notes (`specs/design/spec-018/SPEC-018-v0_2-design-synthesis.md`) this is referred to as `AC-23s`. In this SPEC body, the streaming forward-compat regression extension is encoded as AC-43. The release-gate regression MUST pin `openai==2.44.0`, mock `/v1/chat/completions`, return the same request as both non-streaming response and streaming SSE response splitting the same `arguments` string, accumulate with the pinned streaming reader, and assert byte-equivalence plus tolerated unknown additive fields. AC-43 is an OpenAI Python SDK regression and is NOT a Cline-stack regression; Cline-stack streaming behavior is gated by AC-48b.

#### 10d.6 Deliverable #6 — Multi-turn `tool_call_id` validation rule

v0.2 uses format-only stateless validation plus strict request-internal cross-message consistency. The provider MUST NOT require that an incoming `tool_call_id` was minted by the current provider process, current HTTP/WebSocket session, current provider identity, or current request.

Provider-emitted IDs, meaning newly synthesized assistant `tool_calls[].id` values, MUST continue to match:

```text
^call_[a-f0-9]{32}$
```

Request-accepted IDs, meaning assistant-history `tool_calls[].id` and `role:"tool".tool_call_id`, MUST match:

```text
^call_[A-Za-z0-9]{16,64}$
```

Rejected suffix characters include `_`, `-`, `.`, `/`, `:`, whitespace, non-ASCII, and empty suffixes. The wider request-accepted domain accepts OpenAI-style mixed-case alphanumeric IDs while preserving the v0.1.5 `call_` prefix.

The provider MUST validate the `messages[]` array as an ordered conversation graph before inference:

1. Every assistant-history `tool_calls[].id` MUST match the request-accepted regex.
2. Every `role:"tool"` MUST have non-empty `tool_call_id` matching the request-accepted regex.
3. `role:"tool"` MUST appear after the assistant message whose `tool_calls[]` contains the same ID.
4. Within a single request, each `tool_call_id` MUST appear in exactly one assistant `tool_calls[]` entry.
5. Within a single request, each assistant `tool_calls[].id` MAY have zero or one matching `role:"tool"` result.
6. A `role:"tool"` MUST NOT reuse a `tool_call_id` already used by an earlier `role:"tool"` in the same request.
7. A `role:"tool"` whose `tool_call_id` does not match an earlier assistant `tool_calls[].id` in the same request MUST be rejected.

Valid:

```json
[
  {"role": "user", "content": "Read package.json"},
  {
    "role": "assistant",
    "content": null,
    "tool_calls": [
      {"id": "call_0123456789abcdef0123456789abcdef", "type": "function", "function": {"name": "read_file", "arguments": "{\"path\":\"package.json\"}"}}
    ]
  },
  {"role": "tool", "tool_call_id": "call_0123456789abcdef0123456789abcdef", "content": "{\"ok\":true}"},
  {"role": "user", "content": "Now summarize it"}
]
```

Invalid because the tool result appears before the assistant tool call:

```json
[
  {"role": "tool", "tool_call_id": "call_0123456789abcdef0123456789abcdef", "content": "{}"},
  {
    "role": "assistant",
    "tool_calls": [
      {"id": "call_0123456789abcdef0123456789abcdef", "type": "function", "function": {"name": "read_file", "arguments": "{}"}}
    ]
  }
]
```

Invalid because one tool call has two results:

```json
[
  {
    "role": "assistant",
    "tool_calls": [
      {"id": "call_0123456789abcdef0123456789abcdef", "type": "function", "function": {"name": "read_file", "arguments": "{}"}}
    ]
  },
  {"role": "tool", "tool_call_id": "call_0123456789abcdef0123456789abcdef", "content": "first"},
  {"role": "tool", "tool_call_id": "call_0123456789abcdef0123456789abcdef", "content": "second"}
]
```

Validation failures MUST fail fast with HTTP 400, OpenAI-style error envelope, and `type: "invalid_request_error"`. Normative codes:

- `invalid_tool_call_id` — ID missing or format invalid.
- `tool_call_id_not_found` — `role:"tool"` references no earlier assistant `tool_calls[].id`.
- `duplicate_tool_call_id` — the same ID appears in more than one assistant `tool_calls[]` entry, or more than one `role:"tool"` result.
- `tool_call_result_out_of_order` — a `role:"tool"` result appears before its assistant tool call.

These four failures are request-validation failures. They are NOT fault-breaker-qualifying, MUST NOT run inference, MUST NOT commit provider credits, and MUST NOT produce a receipt.

Cross-session reuse MUST be accepted. A Cline conversation saved after a successful macprovider tool-call turn can be resumed through a fresh provider process or fresh HTTP/WebSocket connection. The provider validates format and request-internal consistency, does not check a live minted-ID registry, and proceeds to inference. This is release-gating for v0.2.

Buyer-fabricated but internally consistent IDs MUST be accepted if they match the request-accepted regex. This is buyer-controlled prompt history; the model may believe it, and the buyer pays for inference, but it creates no provider provenance and no retroactive money-path implication.

Buyer-supplied assistant-history `tool_calls[]` and `role:"tool"` results are PROMPT DATA, NOT PROVIDER PROVENANCE. They MUST NOT create provider provenance, settlement entries, receipt output objects, or "provider emitted" audit claims for prior turns. Receipts for the current turn MAY bind the prompt hash that includes fabricated history, but MUST NOT attest that prior history was true or provider-minted.

#### 10d.7 Deliverable #7 — Per-call `function.arguments` byte cap

v0.2 public constants:

| Constant | Value | Meaning |
|---|---:|---|
| `SPEC018_ARGUMENTS_PER_CALL_BYTE_CAP` | `1_048_576` | Maximum UTF-8 bytes for one final unescaped `function.arguments` string |
| `SPEC018_ARGUMENTS_PER_RESPONSE_BYTE_CAP` | `2_097_152` | Maximum summed UTF-8 bytes across all final unescaped `function.arguments` strings in one response |
| `SPEC018_ARGUMENTS_MAX_JSON_DEPTH` | `32` | Maximum decoded JSON nesting depth; unchanged from v0.1.5 |

The cap comparison is inclusive: byte length `<= cap` succeeds. Byte length is the UTF-8 byte length of the final unescaped `function.arguments` string value that an OpenAI client obtains after JSON/SSE parsing and fragment concatenation. It is not the byte length of the outer response JSON with string-escape overhead.

Parser-side runtime validation and coordinator §8.4 validation MUST use identical constants and an identical byte-counting function. A stricter parser or stricter coordinator is non-compliant for public SPEC-018 v0.2 behavior.

Both multi-call limits are enforced. Each individual `tool_calls[i].function.arguments` MUST be ≤ 1_048_576 bytes. The sum across all tool calls in the response MUST be ≤ 2_097_152 bytes. Per-call failure reason is `byte_cap_exceeded`; aggregate failure reason is `response_byte_cap_exceeded`.

For streaming tool calls, provider and coordinator MUST maintain per-call and per-response accumulators over decoded argument fragments. Before forwarding any SSE chunk that contains a `function.arguments` fragment, the component MUST compute whether accepting that fragment would exceed either cap. A cap-crossing chunk MUST NOT be forwarded. Settlement is finalized only at end-of-stream after every call closes and final-close validation passes.

v0.2 exposes no public configurability for these caps. They MUST NOT be buyer-negotiable and MUST NOT vary by public operator configuration on a deployment advertising SPEC-018 v0.2 compliance. Operators MAY run private experiments, but public v0.2 compliance requires the exact constants above.

Future v0.2.x MAY raise the caps but MUST NOT lower them, change the inclusive boundary, or change the UTF-8 unescaped byte-counting domain, as locked in §10c.

#### 10d.8 Out of v0.2 scope — v0.3 candidates

Three previously designed deliverables are deferred to v0.3 and MUST NOT be implemented as v0.2 public wire requirements beyond the explicit v0.2 amendments named below:

- Deliverable #2 model-hash → tool-call-family registry: verified-hash family/profile selection, designed in `specs/v0_3-design/02-registry.md`.
- Deliverable #3 prompt-echo guard full version: incremental/canonicalized parser-side defense against echoed tool-call markup from request prompts, designed in `specs/v0_3-design/03-echo-guard.md`. v0.2.3 deletes the v0.2.1 byte-exact full-block guard (§3.9) and ships without prompt-echo mitigation per §10c.1 Amendment 2.
- Deliverable #5 structured malformed-tool-call signal: buyer-visible `usage.macprovider_malformed_tool_call` schema, designed in `specs/v0_3-design/05-malformed-signal.md`.

The internal failure reasons used by v0.2 in §8.4 split validation, §10d.4 streaming termination, and §10d.7 caps are intentionally named so they can map cleanly to the v0.3 structured `usage.macprovider_malformed_tool_call.reason` enum. v0.2 does not expose that structured usage signal; internal logs and terminating SSE error objects are the only v0.2 surfaces for those reasons.

## 11. Open Questions

Q1. **RESOLVED in v0.2.0/v0.2.1.** Cline is the v0.2 anchor framework and release gate per §10d and AC-25a/AC-25b. Other §1-listed OpenAI-wire frameworks are expected-compatible observation targets; their compatibility matrix is v0.3+.

Q2. Should provider-minted tool-call IDs eventually be deterministic so retries reproduce the same IDs, or remain non-deterministic UUIDs? v0.1 is non-deterministic; §10b reserves a `(provider_id, request_id, choice_index)` rescope as a future enhancement.

Q5. How does SPEC-018 interact with SPEC-011 warm-swap if a model swap occurs mid-tool-call? Is the call invalidated, retried, or completed against the original model snapshot? This is a multi-SPEC design question that may need a SPEC-011 v0.6 amendment.

Q6. **RESOLVED in v0.1.1.** Content-sentinel-only detection is no longer normative (§3.2). Model-hash-bound grammar selection is committed to §10a #2. Prompt-echo guard is committed to §10a #3. Documented for change-log continuity.

Q7. Receipt canonicalization (SPEC-015 v0.3) covers canonicalized `tool_calls[]` in non-streaming output object. Does v0.4 need to additionally bind the raw model text (with delimiters) to detect parser-side rewriting, or is the canonicalized `tool_calls[]` binding sufficient evidence?

Q9. Should v0.2 or later preserve prose interleaved with tool calls as `message.content`, since the OpenAI contract permits content alongside `tool_calls[]`, or should macprovider continue discarding it (current §2.4)?

## 12. Non-Goals

Provider-side agent execution is not a SPEC-018 feature. A provider MUST NOT run buyer tools, shell commands, filesystem operations, network egress, MCP clients, or sandboxed agent loops under SPEC-018. That Ring-2 product is reserved for SPEC-019.

Provider-hosted MCP servers are not a SPEC-018 feature. A provider MUST NOT expose provider-local MCP servers to the model's tool loop under SPEC-018. That Ring-3 product is reserved for SPEC-020.

Buyer-side tool execution validation is not a SPEC-018 feature. macprovider transports `tool_calls[]`; it does NOT semantically validate them against the buyer's tool policy, the buyer's framework permissions, or any provider-side allowlist. The buyer-side agent framework is the authority on whether to execute (§1, AC-20).

Provider-side model-fingerprint validation (model_hash → family registry binding) is not a v0.1 feature; it is reserved for v0.2 per §10a #2.

Prompt-echo injection prevention is not a v0.1 feature; it is reserved for v0.2 per §10a #3.

SPEC-018 v0.1 does not define SDK convenience layers, structured-output `response_format`, prefix-cache headers, token-incremental tool-call streaming, or `max_tool_calls` rate caps. §10a names what v0.2 will add; §10b lists enhancements without a committed version.
