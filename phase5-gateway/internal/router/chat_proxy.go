package router

import (
	"bufio"
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math"
	"math/rand/v2"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/augstar/macprovider-gateway/internal/config"
	"github.com/augstar/macprovider-gateway/internal/settlement/journal"
	"github.com/augstar/macprovider-gateway/internal/storage"
	"github.com/augstar/macprovider-relayblind"
)

type chatRequest struct {
	Model               string            `json:"model"`
	Messages            []json.RawMessage `json:"messages"`
	MaxTokens           *int64            `json:"max_tokens"`
	MaxCompletionTokens json.RawMessage   `json:"max_completion_tokens"`
	N                   *int              `json:"n"`
	Stream              bool              `json:"stream"`
	StreamOptions       json.RawMessage   `json:"stream_options"`
	ResponseFormat      json.RawMessage   `json:"response_format"`
	Tools               json.RawMessage   `json:"tools"`
	PromptCacheKey      json.RawMessage   `json:"prompt_cache_key"`
	User                json.RawMessage   `json:"user"`
}

type tokenUsage struct {
	PromptTokens            int64                   `json:"prompt_tokens"`
	CachedPromptTokens      int64                   `json:"cached_prompt_tokens"`
	CompletionTokens        int64                   `json:"completion_tokens"`
	ReasoningTokens         int64                   `json:"reasoning_tokens"`
	TotalTokens             int64                   `json:"total_tokens"`
	PromptTokensDetails     promptTokensDetails     `json:"prompt_tokens_details"`
	CompletionTokensDetails completionTokensDetails `json:"completion_tokens_details"`
}

type promptTokensDetails struct {
	CachedTokens int64 `json:"cached_tokens"`
}

type completionTokensDetails struct {
	ReasoningTokens int64 `json:"reasoning_tokens"`
}

func (u tokenUsage) observedCachedTokens() int64 {
	return observedCachedTokensFromCounts(u.CachedPromptTokens, u.PromptTokensDetails.CachedTokens)
}

func observedCachedTokensFromCounts(billed, nested int64) int64 {
	if nested != 0 {
		return nested
	}
	return billed
}

type usageSubject struct {
	AccountID       string
	DemoIdentity    string
	DemoTokenHash   string
	WalletSessionID string
	// CacheScope names the credential that sent the request: one API key or
	// one wallet session. Provider prompt-cache keys are derived per scope so
	// two credentials of one account never share cached prefixes, which would
	// let one holder test guesses about the other's prompts.
	CacheScope           string
	ReservationCreatedAt time.Time
	// AllowanceFunded marks a request the coordinator admitted against the
	// account's SPEC-050 allowance; its quota reservation does not draw on
	// the paid daily quota. AllowanceRequired marks one whose paid quota was
	// exhausted, so only the allowance may fund it.
	AllowanceFunded   bool
	AllowanceRequired bool
}

const (
	settlementOutcomeHeader            = "X-MacProvider-Settlement-Outcome"
	settlementReceiptResultHeader      = "X-MacProvider-Settlement-Receipt-Result"
	settlementReasonHeader             = "X-MacProvider-Settlement-Reason"
	settlementClosedHeader             = "X-MacProvider-Settlement-Closed"
	settlementModeHeader               = "X-MacProvider-Settlement-Mode"
	settlementPolicyVersionHeader      = "X-MacProvider-Settlement-Policy-Version"
	settlementPendingUntilHeader       = "X-MacProvider-Settlement-Pending-Deadline-Unix-Ms"
	coordinatorInternalRequestIDHeader = "X-MacProvider-Internal-Request-ID"
	effectiveMaxOutputTokensHeader     = "X-MacProvider-Internal-Max-Output-Tokens"
	wholesaleInternalHeader            = "X-MacProvider-Internal-Wholesale"
	// settlementNoPriorDispatchHeader mirrors the coordinator constant of the
	// same name (separate Go module, intentionally duplicated). The coordinator
	// sets it on a route_snapshot_failed ONLY when it is the genuine first
	// route-snapshot attempt of the request (no prior provider dispatch); item
	// 18 refunds the reservation ONLY when this POSITIVE marker is present, so
	// an unmarked legacy/rolled-back-coordinator response settles on the
	// estimate. Keep in sync with
	// phase4-coordinator/internal/buyer/route_snapshot.go (deploy coordinator
	// first, roll back in reverse).
	settlementNoPriorDispatchHeader    = "X-MacProvider-Settlement-No-Prior-Dispatch"
	routeSnapshotPressureHeader        = "X-MacProvider-Route-Snapshot-Pressure"
	gatewayPriorProviderDispatchHeader = "X-MacProvider-Gateway-Prior-Provider-Dispatch"
	// settlementPolicyVersion is the current coordinator route-snapshot
	// policy version (see billing.RouteSnapshotPolicyVersion). It was
	// bumped v0 -> v1 when the settlement pending-deadline default moved
	// from 30s to 300s (SPEC-022). legacySettlementPolicyVersion is kept
	// accepted below so rows/receipts pinned to the prior version during
	// the rollout window keep settling instead of holding indefinitely.
	settlementPolicyVersion       = "spec022-prereq-v1"
	legacySettlementPolicyVersion = "spec022-prereq-v0"
	// settlementPolicyVersionV2 is billing.RouteSnapshotPolicyVersionV2: the
	// SPEC-015 §N.2 route_snapshot_v2 preimage a #1816 pool-provenance route
	// (a pool model, or a SPEC-042-R016 attested member) is pinned to. It
	// settles under the same finality rules as v1.
	settlementPolicyVersionV2         = "spec022-route-snapshot-v2"
	settlementHoldFallbackTTL         = 5 * time.Minute
	maxStreamingFallbackMetadataBytes = int64(64 << 10)
	// streamingFallbackMetadataBytesPerToken widens the serialized-metadata
	// ceiling by the requested completion budget (E2E-F2). An honest
	// per-token SSE frame carries about 230 bytes of JSON around a few
	// content bytes, so a fixed 64 KiB tripped every stream past about 280
	// frames. The ceiling stays a hard, finite bound the buyer's own
	// max_tokens sets; the fallback estimate is still capped at max_tokens.
	streamingFallbackMetadataBytesPerToken = int64(512)
	decodeIdleSlowModelProgressTokens      = 5
	decodeIdleSlowModelMax                 = 60 * time.Second
)

var errStreamingIdleTimeout = errors.New("streaming upstream idle timeout")

func (s *Server) admitChatStart(w http.ResponseWriter, r *http.Request, accountID string) bool {
	requestRate := s.chatStartLimits.allow(accountID, s.cfg.Quotas.AccountRequestRatePerSecond, s.now())
	if requestRate.Admitted {
		return true
	}
	slog.Warn("chat completion request rate limited",
		"request_id", requestID(r),
		"account_id", accountID,
		"limit_rps", requestRate.Limit,
		"retry_after_s", requestRate.RetryAfterSeconds,
	)
	setConcurrencyRateLimitHeaders(w, requestRate.Limit, requestRate.Remaining, requestRate.RetryAfterSeconds, s.now())
	writeError(w, http.StatusTooManyRequests, "rate_limit_exceeded", "account_request_rate_exceeded", "Account request rate limit exceeded")
	return false
}

type settlementFinalityAction int

const (
	settlementFinalityLegacy settlementFinalityAction = iota
	settlementFinalityDebit
	settlementFinalityRefund
	settlementFinalityHold
)

type coordinatorSettlementFinality struct {
	Action                settlementFinalityAction
	Outcome               string
	Reason                string
	PendingDeadlineUnixMS int64
}

func (c chatRequest) hasStructuredOutput() bool {
	if len(c.ResponseFormat) == 0 || bytes.Equal(bytes.TrimSpace(c.ResponseFormat), []byte("null")) {
		return false
	}
	var rf struct {
		Type string `json:"type"`
	}
	if err := json.Unmarshal(c.ResponseFormat, &rf); err != nil {
		return false
	}
	return rf.Type == "json_schema" || rf.Type == "json_object"
}

func (s *Server) handleChatCompletions(w http.ResponseWriter, r *http.Request) {
	// G3: capture per-request observability. status, wall_ms, model, stream
	// mode, and account_id are logged on every chat completion regardless of
	// outcome, so the flaky-provider failure mode can be diagnosed without
	// re-instrumenting the binary.
	start := s.now()
	timing := newGatewayPhaseTiming(start)
	// AC-V2-9: gateway-side first-byte-of-request is the SPEC-019 v0.2
	// wall-clock zero-point. Phases that bound the whole request are armed
	// FROM this point, so pre-upstream gateway time (slow request-body read,
	// quota/concurrency reservation) still counts against the budget.
	//
	// #760: this used to be one flat context.WithTimeout(CoordinatorTimeout())
	// spanning admission + first token + the entire decode, which cut healthy
	// long generations. It is now a single cancel funnel with re-armable
	// per-phase budgets; the admission phase is armed here and narrowed or
	// replaced once the request is parsed.
	deadlines := newRequestDeadlines(r.Context())
	defer deadlines.Stop()
	deadlines.armPhaseFromStart(deadlinePhaseAdmission, s.cfg.CoordinatorAdmissionTimeout())
	upCtx := deadlines.Context()
	sw := &statusWriter{ResponseWriter: w, statusCode: 0}
	w = sw
	demand := newDemandTelemetryState(start, requestID(r))
	r = r.WithContext(withDemandTelemetry(r.Context(), demand))
	// Issue #190 R1 security HIGH: chat-completion responses now
	// carry per-tenant headers (X-RateLimit-Remaining-Requests).
	// Forbid intermediary caching unconditionally so a misconfigured
	// CDN/proxy cannot serve another buyer's rate-limit state via
	// a shared cache. Vary covers public auth headers (bearer,
	// Anthropic X-Api-Key shim, and demo token) so any proxy that
	// does cache will at least key correctly per-tenant.
	setNoStoreHeaders(w.Header())
	// Use Add (not Set) so an existing CORS-supplied Vary: Origin
	// is preserved alongside the auth-mode signals we add here.
	w.Header().Add("Vary", "Authorization")
	w.Header().Add("Vary", "X-Api-Key")
	w.Header().Add("Vary", "X-Demo-Token")
	var accountID, model string
	var swarmID, seatID string
	var streamMode, swarmRecordEligible bool
	defer func() {
		// deadline_phase names the clock that ended the request when one
		// did (admission / first_token / stream_ceiling / decode_idle /
		// non_stream_wall). Operator-facing ONLY: the buyer-visible terminal
		// code is chosen where the stream ends (provider_timeout,
		// request_timeout, coordinator_unavailable), not from this field.
		attrs := []any{
			"request_id", requestID(r),
			"account_id", accountID,
			"model", model,
			"stream", streamMode,
			"wall_ms", s.now().Sub(start).Milliseconds(),
			"status", sw.statusCode,
			"deadline_phase", deadlines.expiredPhase(),
		}
		now := s.now()
		if demand != nil {
			demand.setTiming(timing, now)
		}
		attrs = append(attrs, timing.attrs(now)...)
		slog.Info("chat completion", attrs...)
		s.flushDemandTelemetry(r, demand, sw.statusCode)
		if swarmRecordEligible {
			s.recordSwarmUsage(r, accountID, swarmID, seatID, model, demand, sw.statusCode, w.Header().Get("X-MacProvider-Receipt"))
		}
	}()

	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	authn, ok := s.authenticateAny(w, r)
	if !ok {
		return
	}
	subject := usageSubject{}
	dailyQuota := s.effectiveAccountDailyQuota(r.Context())
	maxAllowed := s.cfg.Limits.MaxTokensPerRequest
	if authn.Demo {
		subject = usageSubject{
			AccountID:     "demo:" + authn.DemoPayload.IP,
			DemoIdentity:  authn.DemoPayload.IP,
			DemoTokenHash: demoTokenHash(authn.DemoToken),
		}
		dailyQuota = s.cfg.Quotas.DemoDailyTokensPerIP
		maxAllowed = s.cfg.Limits.DemoMaxTokensPerRequest
	} else if authn.WalletSession != nil {
		subject = usageSubject{
			AccountID:       authn.WalletSession.Session.AccountID,
			WalletSessionID: authn.WalletSession.Session.SessionID,
			CacheScope:      "wallet_session:" + authn.WalletSession.Session.SessionID,
		}
	} else {
		subject = usageSubject{AccountID: authn.Bearer.AccountID, CacheScope: "key:" + authn.Bearer.KeyID}
	}
	accountID = subject.AccountID
	demand.setSubject(subject, s.cfg.Auth.KeyHashSecret)
	var swarmErrCode, swarmErrMsg string
	swarmID, seatID, swarmErrCode, swarmErrMsg = parseSwarmHeaders(r)
	if swarmErrCode != "" {
		writeError(w, http.StatusBadRequest, "invalid_request_error", swarmErrCode, swarmErrMsg)
		return
	}
	if s.isWholesaleAccount(subject.AccountID) || isPrepaidAccount(subject.AccountID) {
		dailyQuota = s.dailyQuotaForAccount(r.Context(), subject.AccountID)
	}
	// The encoded envelope needs base64 expansion and bounded clear metadata.
	// Plaintext retains its original body limit below.
	readLimit := max(s.cfg.Limits.RequestBodyBytes, int64(relayBlindCiphertextMaxBytes+(16<<10)))
	body, err := io.ReadAll(io.LimitReader(r.Body, readLimit+1))
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request_body", "Could not read request body")
		return
	}
	if int64(len(body)) > readLimit || (int64(len(body)) > s.cfg.Limits.RequestBodyBytes && !relayBlindDisabledProbeBodyRelayShaped(body)) {
		if int64(len(body)) > readLimit {
			drainOversizeRequestBody(w, r.Body, int64(len(body)))
		}
		writeError(w, http.StatusRequestEntityTooLarge, "invalid_request_error", "request_too_large", "Request body too large")
		return
	}
	originalBody := body
	if authn.WalletSession != nil {
		if _, ok := s.requireWalletSessionSignature(w, r, walletCanonicalRouteForRequest(r), originalBody); !ok {
			return
		}
	}
	if !contentEncodingSupported(r.Header.Values("Content-Encoding")) {
		writeSpec019PreflightError(
			w,
			http.StatusUnsupportedMediaType,
			"request_content_encoding_unsupported",
			"v0.1.0 accepts `Content-Encoding: identity` or no `Content-Encoding` header; compressed request bodies are deferred to v0.2 per §10.",
			"Content-Encoding",
		)
		return
	}
	// SPEC-006-R019: the privacy mode is resolved before the relay-blind gate.
	accountPrivacyRequired, lookupErr := s.isAccountPrivacyRequired(r.Context(), authn)
	if lookupErr != nil {
		writeError(w, http.StatusServiceUnavailable, "api_error", "storage_unavailable", "Could not check account privacy policy")
		return
	}
	requestedPrivacy, privacyOK := gatePrivacyModeBeforeRelayBlindWithPolicy(w, r, body, accountPrivacyRequired, s.privacyClassEnabled())
	if !privacyOK {
		return
	}
	if s.rejectRelayBlindEnvelopeIfRequired(w, r, body, subject.AccountID, authn.WalletSession) {
		return
	}
	if int64(len(body)) > s.cfg.Limits.RequestBodyBytes {
		writeError(w, http.StatusRequestEntityTooLarge, "invalid_request_error", "request_too_large", "Request body too large")
		return
	}
	if !s.admitChatStart(w, r, subject.AccountID) {
		return
	}
	dedupeEntrypoint := idlessDedupeEntrypointChat
	dedupeBody := body
	if adapter := responsesAdapterFromContext(r.Context()); adapter != nil {
		translatedBody, translateErr := adapter.translateRequest(body)
		if translateErr != nil {
			writeResponsesTranslationError(w, http.StatusBadRequest, translateErr)
			return
		}
		dedupeEntrypoint = idlessDedupeEntrypointResponses
		body = translatedBody
	}
	if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil {
		translatedBody, translateErr := adapter.translateRequest(r.Header, body)
		if translateErr != nil {
			writeAnthropicMessagesError(w, http.StatusBadRequest, translateErr.typ, translateErr.code, translateErr.message)
			return
		}
		dedupeEntrypoint = idlessDedupeEntrypointMessages
		body = translatedBody
	}
	chat, err := parseChatRequest(body)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_request", err.Error())
		return
	}
	// Pi / OpenAI-compat clients mint IDs that SPEC-018 AC-31 rejects
	// (short call_*, ns.bash:0, toolu_*, hyphenated UUIDs). Rewrite those
	// onto deterministic call_[a-f0-9]{32} values before coordinator
	// validation. Already-valid IDs are unchanged.
	body = rewriteChatRequestToolCallIDs(body)
	model = chat.Model
	streamMode = chat.Stream
	// SPEC-006 §5.4: a per-model output limit replaces the gateway-wide cap
	// for that model. An omitted max_tokens keeps the gateway-wide default
	// (or the model limit when lower) so the quota reservation and stream
	// ceiling stay bounded; the demo cap is never raised.
	modelMaxOutput := s.cfg.Limits.MaxOutputTokensForModel(chat.Model)
	maxTokens := min(maxAllowed, modelMaxOutput)
	if authn.Demo {
		maxAllowed = maxTokens
	} else {
		maxAllowed = modelMaxOutput
	}
	if chat.MaxTokens != nil {
		// SPEC-006 v0.9.84 §5.4: a max_tokens above the model's limit is
		// clamped to that limit, not refused (#2530 5.3). The body stays
		// buyer-authored (receipt prompt hash); the clamped budget reaches the
		// provider as X-MacProvider-Internal-Max-Output-Tokens, and reservation,
		// stream ceiling and usage bounds all use it.
		maxTokens = min(*chat.MaxTokens, maxAllowed)
	} else if mct, present, err := parseOptionalTokenInt(chat.MaxCompletionTokens); err == nil && present && mct > 0 {
		// Keep quota/ceiling clamping aligned with buyer/server.go for positive
		// max_completion_tokens while preserving legacy unspecified handling for <= 0.
		maxTokens = min(mct, maxAllowed)
	}
	demand.setRequest(chat, "", "", maxTokens)
	// Arm swarm recording only after wallet-session signature verification,
	// privacy/relay-blind gating, rate-limit admission, and body parsing have
	// all passed. Relay-blind / privacy-class executions never record swarm
	// metadata or emit reusable swarm routing affinity.
	if swarmID != "" && !authn.Demo && accountID != "" && relayBlindExecutionFor(r) == nil {
		swarmRecordEligible = true
	}
	if chat.N != nil && *chat.N != 1 {
		demand.markGatewayFailure(http.StatusBadRequest, "n_must_be_1")
		writeError(w, http.StatusBadRequest, "invalid_request_error", "n_must_be_1", "n must be 1")
		return
	}
	if s.routerBackend != nil {
		if modelCfg, isRouted := s.routerBackend.matchModel(chat.Model); isRouted &&
			!(modelCfg.AllowSpillover && hasNonEmptyHeaderValue(r.Header, poolSelectHeader)) {
			coordServes, poolErr := s.coordinatorServesModel(r.Context(), chat.Model)
			if poolErr != nil {
				demand.markGatewayFailure(http.StatusServiceUnavailable, "coordinator_unavailable")
				writeError(w, http.StatusServiceUnavailable, "service_unavailable", "coordinator_unavailable", "Coordinator status unavailable")
				return
			}
			if !coordServes {
				s.handleRoutedChat(w, r, authn, subject, requestedPrivacy, body, chat, demand)
				return
			}
		}
	}
	// SPEC-042-R002: authorize any Trusted Pool selection BEFORE quota
	// reservation or dispatch. Resolves to "" (global, byte-identical) when the
	// feature is off or no pool is named; a typed rejection otherwise. The
	// resolved id is emitted as X-MacProvider-Pool inside buildUpReq below.
	// Only plain API-key credentials may select a pool; wallet sessions and
	// demo traffic may not (see resolvePoolSelection row 0).
	poolSelectionAllowed := !authn.Demo && authn.WalletSession == nil
	poolID, poolErr := s.resolvePoolSelection(upCtx, r.Header, subject.AccountID, poolSelectionAllowed)
	if poolErr != nil {
		s.enforcePoolRejectionTimingFloor(start)
		demand.markGatewayFailure(poolErr.status, poolErr.code)
		writeError(w, poolErr.status, poolErr.typ, poolErr.code, poolErr.message)
		return
	}
	// SPEC-006-R016: resolve a buyer engine selection after the pool, before
	// quota reservation. A non-native engine without a pool is refused here.
	effectivePrivacy, privacyOK := effectivePrivacyModeForPlaintext(w, requestedPrivacy, poolID)
	if !privacyOK {
		demand.markGatewayFailure(http.StatusBadRequest, privacyModeUnsatisfied)
		return
	}
	engineClass, engineErr := resolveEngineSelection(r.Header, poolID)
	if engineErr != nil {
		demand.markGatewayFailure(engineErr.status, engineErr.code)
		writeError(w, engineErr.status, engineErr.typ, engineErr.code, engineErr.message)
		return
	}
	demand.setRequest(chat, poolID, engineClass, maxTokens)
	if maxTokens < 0 {
		demand.markGatewayFailure(http.StatusBadRequest, "max_tokens_exceeded")
		writeError(w, http.StatusBadRequest, "invalid_request_error", "max_tokens_exceeded", "max_tokens must be non-negative")
		return
	}
	structuredStreaming := chat.Stream && chat.hasStructuredOutput()
	// #760: max_tokens is now known, so the request's total bound can be
	// armed. Streaming gets the derived safety ceiling (never shorter than
	// the legacy flat wall); non-streaming KEEPS the flat wall, because the
	// coordinator buffers the whole response and there is no intermediate
	// phase to observe. Both are measured from gateway first byte of request
	// (AC-V2-9), so this is not a budget extension for non-streaming.
	// The prompt estimate also sizes the stream ceiling (SPEC-006 §17.5.1), so
	// it is taken here, after the last rewrite of body above.
	promptEstimate := estimatePromptTokens(body)
	requestBound := s.cfg.NonStreamRequestTimeout()
	if chat.Stream {
		requestBound = s.effectiveStreamCeiling(maxTokens, promptEstimate, structuredStreaming)
		deadlines.armCeiling(requestBound)
	} else {
		deadlines.armPhaseFromStart(deadlinePhaseNonStreamWall, requestBound)
	}
	// #762 (seam finding P1-1): bill each buyer intent once even when the
	// retry carries no id. An id-less retry — the OpenRouter default — mints
	// a fresh request_id per attempt, so the durable (account_id, request_id)
	// reservation key never matches and every attempt reserves and settles
	// again.
	//
	// Precedence, highest first: a buyer-supplied Idempotency-Key owns dedupe
	// (the coordinator path, issue #200) and a client-supplied UUID
	// X-Request-ID already deduped durably. Only gateway-minted ids — the
	// case where the buyer expressed no identity at all — reach the
	// fingerprint path.
	//
	// The fingerprint is computed here, AFTER validation, so a malformed or
	// over-cap request can never occupy a slot. The index is a UX layer, not
	// the money invariant: on any miss the retry adopts attempt 1's id and
	// falls through to the durable duplicate_request_id 409 below.
	var dedupeFingerprint string
	if dedupeWindow := s.idlessDedupeWindow(); dedupeWindow > 0 &&
		authn.WalletSession == nil &&
		requestIDClass(r) == retry503RequestIDClassGatewayGenerated &&
		strings.TrimSpace(r.Header.Get("Idempotency-Key")) == "" {
		dedupeFingerprint = swarmIdlessRequestFingerprint(
			dedupeEntrypoint,
			subject.AccountID,
			subject.CacheScope,
			subject.DemoTokenHash,
			strings.TrimSpace(r.Header.Get("X-MacProvider-Conversation")),
			strings.TrimSpace(r.Header.Get("X-MacProvider-Retry")),
			poolID,
			engineClass,
			swarmID,
			seatID,
			dedupeBody,
		)
		entry, adopted := s.idlessDedupe.claim(dedupeFingerprint, requestID(r), s.now(), dedupeWindow)
		switch {
		case entry == nil:
			// In-flight claim cap is full. Skip dedupe entirely rather than
			// letting the map grow: this request behaves exactly as it did
			// pre-#762 (its own id, its own reservation, its own bill).
			dedupeFingerprint = ""
		case adopted:
			// Attempt 1 owns this entry. Clearing the fingerprint is
			// load-bearing: it makes the terminal defer below a no-op, so
			// only the claim winner can ever publish or drop.
			dedupeFingerprint = ""
			swarmRecordEligible = false
			demand.suppress()
			// Adopt attempt 1's id for the rest of the request. The response
			// header must be overwritten too — the middleware already wrote
			// this attempt's freshly minted id (server.go:257) — or a
			// fall-through 409 would name an id the buyer cannot correlate.
			r = r.WithContext(context.WithValue(r.Context(), requestIDKey{}, entry.requestID))
			w.Header().Set("X-Request-ID", entry.requestID)
			var replayAdapter *responsesAdapter
			if adapter := responsesAdapterFromContext(r.Context()); adapter != nil {
				replayAdapter = adapter
				replayAdapter.beginReplayPassthrough()
			}
			if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil {
				adapter.replayBody = true
			}
			if s.replayIdlessDuplicate(w, r, subject, dailyQuota, entry, dedupeWindow, deadlines) {
				return
			}
			if replayAdapter != nil {
				replayAdapter.endReplayPassthrough()
			}
			if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil {
				adapter.replayBody = false
			}
		default:
			sw.armDedupeCapture(idlessDedupeMaxEntryBytes)
			if adapter := responsesAdapterFromContext(r.Context()); adapter != nil {
				adapter.armDedupeCapture(idlessDedupeMaxEntryBytes)
			}
			defer func() {
				if dedupeFingerprint == "" {
					return
				}
				// A panic unwinding through here has already written part of
				// a 2xx in the streaming case; the recovery middleware will
				// turn it into internal_error. Publishing that partial would
				// cache a response no buyer ever completed, so drop it and
				// re-panic so the middleware still sees and handles the
				// panic exactly as before.
				if recovered := recover(); recovered != nil {
					s.idlessDedupe.drop(dedupeFingerprint, requestID(r))
					panic(recovered)
				}
				adapter := responsesAdapterFromContext(r.Context())
				if adapter != nil {
					adapter.finish()
				}
				// Publish is gated on a buyer-visible 2xx, not on settlement
				// finality: a SPEC-022 hold is still a delivered answer, and
				// a retry of it must not re-run inference. A buyer who
				// disconnected never saw the whole response, so nothing is
				// cached for them (their partial is settled as usual).
				if adapter != nil && sw.dedupeDelivered2xx() && r.Context().Err() == nil {
					capture := adapter.dedupeCapture()
					if capture != nil {
						s.idlessDedupe.publish(dedupeFingerprint, requestID(r), sw.statusCode,
							w.Header().Get("Content-Type"),
							capture, s.now())
						return
					}
					if adapter.dedupeDeliveredButUncacheable() {
						s.idlessDedupe.publish(dedupeFingerprint, requestID(r), sw.statusCode,
							w.Header().Get("Content-Type"),
							nil, s.now())
						return
					}
					s.idlessDedupe.drop(dedupeFingerprint, requestID(r))
					return
				}
				if adapter == nil && sw.dedupePublishable() && r.Context().Err() == nil {
					s.idlessDedupe.publish(dedupeFingerprint, requestID(r), sw.statusCode,
						w.Header().Get("Content-Type"),
						sw.dedupeCapture(), s.now())
					return
				}
				// Audit R2 (code HIGH): a COMPLETE, delivered, billed 2xx
				// whose body merely exceeded the replay cap must keep its
				// fp->request_id mapping — dropping it would let an identical
				// id-less retry mint a fresh id and bill again. Publish a
				// body-less stub instead: the retry adopts the id and lands
				// on the durable 409. Only poisoned attempts (partial or
				// error content, failed buyer writes) and buyer disconnects
				// drop, because those retries MUST re-dispatch.
				if sw.dedupeDeliveredButUncacheable() && r.Context().Err() == nil {
					s.idlessDedupe.publish(dedupeFingerprint, requestID(r), sw.statusCode,
						w.Header().Get("Content-Type"),
						nil, s.now())
					return
				}
				s.idlessDedupe.drop(dedupeFingerprint, requestID(r))
			}()
		}
	}
	if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil {
		adapter.setPromptEstimate(promptEstimate)
	}
	demand.setAttemptedTokens(promptEstimate, maxTokens)
	promptReservation := promptCapTokens(body)
	reservationTokens := promptReservation + maxTokens
	if reservationTokens < maxTokens {
		writeError(w, http.StatusBadRequest, "invalid_request_error", "token_limit_overflow", "Requested token reservation overflows")
		return
	}
	concurrencyLimit := s.concurrencyLimitForAccount(subject.AccountID)
	concurrencyErrCode := "account_concurrency_exceeded"
	concurrencyErrMsg := "Account concurrency limit exceeded"
	if authn.Demo {
		concurrencyLimit = s.cfg.Quotas.DemoConcurrency
		concurrencyErrCode = "demo_concurrency_exceeded"
		concurrencyErrMsg = "Demo concurrency limit exceeded"
	}
	releaseModelSlot, slotErr := s.acquireModelSlot(upCtx, model, subject.AccountID, concurrencyLimit)
	if slotErr != nil {
		// Nothing ran. A swarm row here would block the row of a retry, or of
		// an in-flight original, with the same request ID. A hosted seat has
		// its own request ID, so its failure is recorded.
		swarmRecordEligible = swarmRecordEligible && isHostedSwarmSeat(r.Context())
		if r.Context().Err() != nil {
			return
		}
		if errors.Is(slotErr, errAccountConcurrency) {
			setConcurrencyRateLimitHeaders(w, concurrencyLimit, 0, concurrencyRetryAfterSeconds, s.now())
			demand.markGatewayFailure(http.StatusTooManyRequests, concurrencyErrCode)
			writeError(w, http.StatusTooManyRequests, "rate_limit_exceeded", concurrencyErrCode, concurrencyErrMsg)
			return
		}
		if r.Context().Err() == nil {
			if modelCfg, eligible := s.isRoutedSpilloverEligible(r, authn, subject, requestedPrivacy, poolID, engineClass, chat); eligible {
				if s.tryRoutedSpilloverChat(w, r, modelCfg, subject, body, chat, demand, true, func() {
					clearSpilloverHeaders(w.Header())
				}) {
					return
				}
			}
		}
		demand.markGatewayFailure(http.StatusTooManyRequests, "no_provider_available")
		writeModelAtCapacity(w, model)
		return
	}
	defer releaseModelSlot()
	subject.ReservationCreatedAt = s.now().UTC()
	window := subject.ReservationCreatedAt.Format("2006-01-02")
	reservationMaxAge := time.Duration(s.cfg.Quotas.ReservationMaxAgeHours) * time.Hour
	var decision storage.QuotaDecision
	var sessionDecision storage.WalletSessionAdmissionDecision
	if authn.WalletSession != nil {
		sessionDecision, err = s.admitWalletSessionInference(r, authn.WalletSession, originalBody, model, reservationTokens, dailyQuota, window, subject.ReservationCreatedAt, s.now().Add(reservationMaxAge))
		decision = sessionDecision.AccountQuota
	} else {
		quotaReq := storage.ReservationRequest{
			AccountID: subject.AccountID, RequestID: requestID(r), WindowDate: window,
			RequestedTokens: reservationTokens, DailyQuota: dailyQuota,
			CreatedAt: subject.ReservationCreatedAt, ExpiresAt: s.now().Add(reservationMaxAge),
		}
		decision, err = s.store.ReserveQuota(r.Context(), quotaReq)
		if errors.Is(err, storage.ErrQuotaExceeded) && !authn.Demo {
			// SPEC-050-R007: the paid quota is spent, but an account with an
			// allowance today may still be funded from the allowance alone.
			if allowanceDecision, allowanceErr, tried := s.reserveAllowanceOnly(r.Context(), &subject, quotaReq); tried {
				decision, err = allowanceDecision, allowanceErr
			}
		}
	}
	if errors.Is(err, storage.ErrQuotaExceeded) {
		demand.markGatewayFailure(http.StatusTooManyRequests, "quota_exhausted")
		writeQuotaExhausted(w, decision)
		return
	}
	if err != nil && decision.Admitted {
		s.refundWalletAwareReservation(subject, requestID(r))
	}
	// Belt-and-suspenders: if the store returned an unexpected error but the
	// decision already shows quota exceeded, surface 429 rather than 500.
	if err != nil && !decision.Admitted && decision.RemainingTokens == 0 && decision.LimitTokens > 0 {
		demand.markGatewayFailure(http.StatusTooManyRequests, "quota_exhausted")
		writeQuotaExhausted(w, decision)
		return
	}
	if err != nil {
		if errors.Is(err, storage.ErrReservationExists) {
			// Do not write a 409 failure row under an active (account_id, request_id)
			// owned by the in-flight original attempt.
			swarmRecordEligible = false
			if authn.WalletSession != nil {
				s.recordWalletSessionAudit(r.Context(), subject.AccountID, subject.WalletSessionID, "wallet_session_rejected", "gateway", map[string]any{
					"request_id":      requestID(r),
					"canonical_route": walletCanonicalRouteForRequest(r),
					"reason":          "storage_conflict",
				})
				writeError(w, http.StatusConflict, "invalid_request_error", "wallet_session_storage_conflict", "Wallet-session state changed concurrently")
				return
			}
			writeError(w, http.StatusConflict, "invalid_request_error", "duplicate_request_id", "Request ID already has an active quota reservation")
			return
		}
		if authn.WalletSession != nil {
			s.recordWalletSessionAudit(r.Context(), subject.AccountID, subject.WalletSessionID, "wallet_session_rejected", "gateway", map[string]any{
				"request_id":      requestID(r),
				"canonical_route": walletCanonicalRouteForRequest(r),
				"reason":          walletSessionAdmissionAuditReason(err),
			})
			s.writeWalletInferenceAdmissionError(w, r, err, sessionDecision)
			return
		}
		// Defensive cleanup: if the reservation INSERT committed before the
		// context was cancelled (commit-boundary race), this unwinds it.
		// If no row was written, RefundReservation is a safe no-op
		// (returns ErrReservationNotFound which we ignore here).
		if !decision.Admitted {
			s.refundWalletAwareReservation(subject, requestID(r))
		}
		// If the error is a client disconnect, avoid writing a response to a
		// dead connection — the buyer already gave up.
		if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
			return
		}
		writeError(w, http.StatusInternalServerError, "server_error", "quota_reservation_failed", "Could not reserve quota")
		return
	}
	setRateLimitHeaders(w, decision.LimitTokens, decision.RemainingTokens, decision.ResetUnix)
	// M1-8 / PERF-6: demo subjects must also acquire concurrency. Pre-fix,
	// only paying accounts went through AcquireConcurrency. 3+ parallel demo
	// requests from a single demo identity (keyed on IP/64 via the demo
	// AccountID) saturated the MLX-serialized provider pool for up to
	// CoordinatorTimeout, an accidental DoS against paying buyers.
	// subject.AccountID is already "demo:<ip>" with IPv6 normalized to /64
	// (see auth.normalizeDemoIP), so the existing per-AccountID reservation
	// machinery keys correctly without further per-IP tracking.
	// #760 R4: the lease must outlive the request's own bound, or a long
	// streaming generation releases its concurrency slot while still running
	// and reopens the M1-8 / PERF-6 pool-saturation regression. requestBound
	// is the streaming ceiling (or the non-streaming flat wall), so the
	// lease scales with it instead of the fixed legacy wall.
	concurrencyDecision, concurrencyErr := s.store.AcquireConcurrency(r.Context(), storage.ConcurrencyRequest{
		AccountID: subject.AccountID, RequestID: requestID(r), Limit: concurrencyLimit,
		CreatedAt: s.now(), ExpiresAt: s.now().Add(requestBound + time.Minute),
	})
	if errors.Is(concurrencyErr, storage.ErrQuotaExceeded) {
		s.refundWalletAwareReservation(subject, requestID(r))
		slog.Warn("chat completion concurrency limited",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"limit", concurrencyLimit,
			"retry_after_s", concurrencyRetryAfterSeconds,
		)
		// Issue #190: surface OpenAI-compatible concurrency
		// rate-limit headers so client SDKs can self-pace
		// instead of retrying blindly until 429.
		setConcurrencyRateLimitHeaders(w, concurrencyLimit, 0, concurrencyRetryAfterSeconds, s.now())
		demand.markGatewayFailure(http.StatusTooManyRequests, concurrencyErrCode)
		writeError(w, http.StatusTooManyRequests, "rate_limit_exceeded", concurrencyErrCode, concurrencyErrMsg)
		return
	} else if concurrencyErr != nil {
		s.refundWalletAwareReservation(subject, requestID(r))
		if errors.Is(concurrencyErr, context.Canceled) || errors.Is(concurrencyErr, context.DeadlineExceeded) {
			return
		}
		writeError(w, http.StatusInternalServerError, "server_error", "concurrency_reservation_failed", "Could not reserve concurrency")
		return
	}
	// Issue #190: emit concurrency headers on admitted requests too
	// so OpenAI-compatible SDKs can pre-emptively throttle before
	// they hit the cap. Remaining is derived from the decision's
	// post-acquire Active count (already includes this request).
	remainingRequests := concurrencyLimit - concurrencyDecision.Active
	setConcurrencyRateLimitHeaders(w, concurrencyLimit, remainingRequests, 0, s.now())
	defer func() {
		_ = s.store.ReleaseConcurrency(context.Background(), subject.AccountID, requestID(r), s.now())
	}()

	var internalConversation string
	var convIsAutoPrefix, invalidConvTag bool
	// Relay-blind and privacy-class executions must never acquire reusable
	// provider cache identity. Their ciphertext can share a plaintext prefix,
	// and the provider-side privacy contract explicitly rejects cache grants.
	if relayBlindExecutionFor(r) == nil {
		cacheKey := promptCacheKeyString(chat.PromptCacheKey)
		if adapter := responsesAdapterFromContext(r.Context()); adapter != nil && adapter.promptCacheKey != "" {
			cacheKey = adapter.promptCacheKey
		}
		if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && adapter.promptCacheKey != "" {
			cacheKey = adapter.promptCacheKey
		}
		internalConversation, convIsAutoPrefix, invalidConvTag = s.chatConversationKey(upCtx, r, subject, authn.Demo, chat.Messages, chat.Tools, cacheKey, promptCacheKeyString(chat.User))
	}
	if invalidConvTag {
		s.refundWalletAwareReservation(subject, requestID(r))
		writeError(w, http.StatusBadRequest, "invalid_request_error", "invalid_conversation_tag", "Invalid conversation tag")
		return
	}
	// Validation cap matches the reservation exposure so any accepted
	// provider usage is already covered by the buyer's active quota hold.
	// Gateway-estimated billing paths still use bare promptEstimate so
	// error-path settlement does not over-charge.
	maxUsageTokens := reservationTokens
	buildUpReq := func() (*http.Request, error) {
		upReq, err := http.NewRequestWithContext(upCtx, http.MethodPost, strings.TrimRight(s.coordinatorBuyerURL(), "/")+"/v1/chat/completions", bytes.NewReader(body))
		if err != nil {
			return nil, err
		}
		copyForwardHeaders(upReq.Header, r.Header)
		upReq.Header.Set("Content-Type", "application/json")
		// SPEC-002 §11 + v1.4.2 R-2: forward the gateway-visible request id
		// (which itself was honored from the buyer's inbound X-Request-ID
		// when present, else minted by the gateway middleware) so the
		// coordinator can store it in request_log.external_request_id and
		// out-of-process auditors can join gateway usage_events with
		// coordinator request_log on this shared id. Earlier code minted a
		// fresh UUID here, breaking that join.
		upReq.Header.Set("X-Request-ID", requestID(r))
		upReq.Header.Set("X-MacProvider-Gateway-FirstByte-Unix-Ms", strconv.FormatInt(start.UnixMilli(), 10))
		// SPEC-006 v0.9.1 / SPEC-002 v1.5.0 / issue #211: forward the
		// gateway's authenticated account id on EVERY forwarded buyer
		// request — bearer-authenticated and demo subjects alike, both on
		// the sticky and non-sticky paths. The coordinator persists this
		// into request_log.account_id; the composite
		// (account_id, external_request_id) is the reconciliation key
		// joining gateway usage_events to coordinator request_log (the
		// composite-PK addendum from #196). Earlier code emitted this
		// header only inside the sticky-routing conditional below, leaving
		// the non-sticky hot path account-blind and reopening the
		// cross-account request_id-collision class on the coordinator
		// audit-trail side.
		//
		// The coordinator treats X-MacProvider-Account as an internal-
		// routing header (see hasInternalRoutingHeader / selectProviderExcluding
		// in phase4-coordinator/internal/buyer/server.go) gated by the
		// gateway-service-token Authorization bearer. To avoid the
		// coordinator rejecting every non-sticky chat with 400
		// invalid_request, the upstream Authorization bearer is hoisted
		// alongside the account header — same pair the sticky path
		// already sends. M3-2 / SECU-4 post-cutover: the upstream
		// bearer is service-token-only. ISS-211 R1 security audit HIGH.
		if subject.AccountID != "" {
			// SPEC-022 R-12.8: bearer, account, request id and the
			// signed-finality capability, set together.
			s.setCoordinatorChatContext(upReq.Header, r, subject.AccountID)
			advertiseCapacityShed429(upReq.Header)
			if chat.Stream {
				upReq.Header.Set(decodeProgressCapabilityHeader, "1")
			}
			if upReq.Header.Get(routingGitHubIDsHeader) == "unavailable" {
				return nil, errRoutingIdentityUnavailable
			}
			// SPEC-050-R007: API-key requests are admitted against the
			// account's allowance on the coordinator before dispatch.
			if !authn.Demo && authn.WalletSession == nil {
				setAllowanceRequestHeaders(upReq.Header, model, window, promptReservation, maxTokens, subject.AllowanceRequired)
			}
			// The request body remains buyer-authored because max_tokens is part
			// of the receipt prompt hash. Carry the gateway's reserved output
			// budget as authenticated dispatch metadata instead, so an omitted
			// max_tokens cannot make the provider compute beyond the quota hold.
			upReq.Header.Set(effectiveMaxOutputTokensHeader, strconv.FormatInt(maxTokens, 10))
			if s.isWholesaleAccount(subject.AccountID) {
				upReq.Header.Set(wholesaleInternalHeader, "1")
			}
			// SPEC-042-R002 emit: the pool authority header is set ONLY for an
			// authenticated account context (the coordinator honors it only
			// under the service-token bearer + account, both set just above)
			// and ONLY when resolvePoolSelection returned an authorized,
			// capability-satisfied pool. Empty poolID (global) emits nothing,
			// keeping the poolless path byte-identical.
			if poolID != "" {
				upReq.Header.Set(poolEmitHeader, poolID)
			}
			// SPEC-006-R016: the engine selection travels only as the mapped
			// runtime class, under the same bearer + account pair.
			if engineClass != "" {
				upReq.Header.Set(engineEmitHeader, engineClass)
			}
			// SPEC-006-R019: the effective mode labels the coordinator's
			// route_trace line; it never changes coordinator routing.
			upReq.Header.Set(internalPrivacyModeEmitHeader, effectivePrivacy)
			// A plain stream cut at its ceiling ends in request_timeout; the
			// coordinator labels its request_log row from this deadline.
			if deadline := deadlines.ceilingDeadline(); chat.Stream && !structuredStreaming && !deadline.IsZero() {
				upReq.Header.Set(gatewayStreamDeadlineHeader, strconv.FormatInt(deadline.UnixMilli(), 10))
			}
			if swarmRecordEligible && relayBlindExecutionFor(r) == nil && strings.TrimSpace(s.cfg.Auth.KeyHashSecret) != "" {
				upReq.Header.Set(internalSwarmHeader, s.deriveSwarmAffinityKey(subject.AccountID, swarmID))
			}
		}
		if internalConversation != "" {
			// Authorization + X-MacProvider-Account are set
			// unconditionally above (SPEC-006 v0.9.1).
			// Sticky-path keys travel via X-MacProvider-Internal-Conv so
			// the coordinator applySticky / stickyStore paths see them.
			// SPEC-006-R012 auto-prefix keys travel via
			// X-MacProvider-Internal-Conv-Cache instead — coordinator reads
			// that header for provider cache context but MUST NOT pass it
			// through applySticky / stickyStore (no sticky affinity side-effect).
			if convIsAutoPrefix {
				upReq.Header.Set("X-MacProvider-Internal-Conv-Cache", internalConversation)
			} else {
				upReq.Header.Set("X-MacProvider-Internal-Conv", internalConversation)
			}
		}
		return upReq, nil
	}
	if authn.WalletSession != nil {
		if err := s.store.ArmWalletSessionDispatch(r.Context(), storage.WalletSessionDispatchArm{
			SessionID: authn.WalletSession.Session.SessionID, AccountID: subject.AccountID,
			RequestID: requestID(r), CanonicalRoute: walletCanonicalRouteForRequest(r), ArmedAt: s.now().UTC(),
		}); err != nil {
			s.refundWalletAwareReservation(subject, requestID(r))
			s.recordWalletSessionAudit(r.Context(), subject.AccountID, subject.WalletSessionID, "wallet_session_rejected", "gateway", map[string]any{
				"request_id":      requestID(r),
				"canonical_route": walletCanonicalRouteForRequest(r),
				"reason":          "dispatch_fence",
			})
			s.writeWalletInferenceAdmissionError(w, r, err, sessionDecision)
			return
		}
	}
	timing.markCoordinatorStart(s.now())
	resp, retryExhausted, priorProviderDispatch, err := s.doCoordinatorChatWithRetry(upCtx, r, subject.AccountID, buildUpReq)
	demand.markCoordinatorResponse(resp)
	if authn.WalletSession != nil && err == nil && resp != nil {
		if markErr := s.store.MarkWalletSessionDispatched(context.Background(), authn.WalletSession.Session.SessionID, requestID(r), s.now().UTC()); markErr != nil {
			_ = resp.Body.Close()
			holdCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_ = s.boundStreamingSettlementHoldWithCandidate(holdCtx, r, subject, coordinatorSettlementFinality{
				Action:  settlementFinalityHold,
				Outcome: "wallet_dispatch_persist_failed",
				Reason:  "gateway_wallet_dispatch_persist_failed",
			}, resp.Header, promptEstimate, 0, maxUsageTokens, "gateway_estimated", "wallet_dispatch_persist_failed", window)
			writeError(w, http.StatusInternalServerError, "server_error", "settlement_failed", "Settlement failed")
			return
		}
	}
	if err == nil && resp != nil && structuredStreaming {
		// #760 audit (code lane): the retry loop returns its last retryable
		// 502/503 with err == nil when the admission budget expires during
		// backoff. A structured-streaming buyer's contract is an SSE stream,
		// so passing that JSON error through would bypass the structured
		// provider_timeout terminal. Convert here, covering every stale-resp
		// return path in the loop at once.
		if _, phaseExpired := phaseDeadlineExceeded(upCtx); phaseExpired {
			_ = resp.Body.Close()
			if !s.settleBeforeResponse(w, r, subject, promptEstimate, 0, maxUsageTokens, "gateway_estimated", "provider_timeout") {
				return
			}
			writeStructuredOutputTimeoutSSE(w, requestID(r))
			return
		}
	}
	if err != nil {
		// #760: upCtx is now cancel-with-cause, so upCtx.Err() reports
		// context.Canceled on an expired phase budget and the legacy
		// errors.Is(upCtx.Err(), context.DeadlineExceeded) check would
		// silently stop matching. Ask the cause instead.
		if _, phaseExpired := phaseDeadlineExceeded(upCtx); structuredStreaming && phaseExpired {
			if !s.settleBeforeResponse(w, r, subject, promptEstimate, 0, maxUsageTokens, "gateway_estimated", "provider_timeout") {
				return
			}
			writeStructuredOutputTimeoutSSE(w, requestID(r))
			return
		}
		s.refundWalletAwareReservation(subject, requestID(r))
		if demand := demandTelemetryFromContext(r.Context()); demand != nil {
			demand.markGatewayFailure(http.StatusServiceUnavailable, "coordinator_unavailable")
		}
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "coordinator_unavailable", "Coordinator unavailable")
		return
	}
	defer resp.Body.Close()
	timing.observeCoordinatorResponse(resp.Header, s.now())
	// A trailer is published only once the body was read to EOF, and
	// net/http assigns resp.Trailer then when none was declared up front, so
	// the closure reads the field after that on every path that reads it
	// (SPEC-006-R028 served path).
	defer func() { timing.observeCoordinatorTrailers(resp.Trailer) }()
	if (resp.StatusCode == http.StatusServiceUnavailable || resp.StatusCode == http.StatusTooManyRequests) &&
		!priorProviderDispatch &&
		strings.TrimSpace(resp.Header.Get(settlementNoPriorDispatchHeader)) == "1" {
		if modelCfg, eligible := s.isRoutedSpilloverEligible(r, authn, subject, requestedPrivacy, poolID, engineClass, chat); eligible {
			peekBody, peekErr := readLimitedBody(resp.Body, maxUpstreamResponseBodyBytes)
			if peekErr == nil {
				code := openAIErrorCode(peekBody)
				if code == "no_provider_available" || code == "rate_limited" {
					if s.tryRoutedSpilloverChat(w, r, modelCfg, subject, body, chat, demand, false, func() {
						_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
						_ = resp.Body.Close()
						refundErr := s.refundWalletAwareReservation(subject, requestID(r))
						if refundErr != nil {
							refundErr = s.refundWalletAwareReservation(subject, requestID(r))
						}
						if refundErr != nil {
							slog.Warn("failed to refund local reservation during Point B spillover commit",
								"account_id", subject.AccountID, "request_id", requestID(r), "error", refundErr)
						}
						releaseModelSlot()
						clearSpilloverHeaders(w.Header())
					}) {
						return
					}
				}
			}
			origBody := resp.Body
			resp.Body = struct {
				io.Reader
				io.Closer
			}{
				Reader: io.MultiReader(bytes.NewReader(peekBody), origBody),
				Closer: origBody,
			}
		}
	}
	s.noteAllowanceResponse(r, &subject, resp)
	if priorProviderDispatch {
		if resp.Header == nil {
			resp.Header = http.Header{}
		}
		resp.Header.Set(gatewayPriorProviderDispatchHeader, "1")
	}

	if chat.Stream {
		// ISS-187 R1 architect/code MAJOR: thread the reservation
		// window through to forwardStreamingChat so the SPEC-006 §
		// 17.7 fallback usage_events insert in settleAfterCommit
		// uses the SAME window_date as the original reservation
		// (avoids drift for streams that cross UTC midnight).
		s.forwardStreamingChat(w, r, resp, subject, promptEstimate, maxUsageTokens, maxTokens, model, poolID, retryExhausted, priorProviderDispatch, deadlines, structuredStreaming, window, timing)
		return
	}
	s.forwardNonStreamingChat(w, r, resp, subject, promptEstimate, maxUsageTokens, maxTokens, model, poolID, retryExhausted, priorProviderDispatch, window)
}

func (s *Server) doCoordinatorChatWithRetry(upCtx context.Context, r *http.Request, accountID string, buildUpReq func() (*http.Request, error)) (*http.Response, bool, bool, error) {
	maxAttempts := 1
	if s.cfg.Retry503.Enabled {
		maxAttempts = s.cfg.Retry503.MaxAttempts
	}
	if maxAttempts < 1 {
		maxAttempts = 1
	}
	totalBackoffMS := int64(0)
	// priorProviderDispatch records whether an EARLIER attempt in this retry
	// loop returned a provider-dispatched (502-class) response that we then
	// retried. Item 18: a retried provider_error/failed/disconnected 502 can
	// have billed a prompt credit on the coordinator side (observe settlement
	// mode synthesizes prompt tokens for a dispatched-but-failed attempt), so
	// a subsequent terminal route_snapshot_failed MUST NOT be refunded as
	// "no provider ran" — that would erase real provider work the coordinator
	// already credited (verified realizable trace, security lane). A marked
	// retried 503 no_provider_available does NOT set this; an unmarked 503 is
	// conservative evidence that provider work may already have been credited.
	priorProviderDispatch := false
	for attempt := 1; attempt <= maxAttempts; attempt++ {
		if err := upCtx.Err(); err != nil {
			return nil, false, priorProviderDispatch, err
		}
		upReq, err := buildUpReq()
		if err != nil {
			if errors.Is(err, errRoutingIdentityUnavailable) {
				// Preserve evidence of earlier dispatched attempts. Returning a
				// transport error here would refund even their billable work.
				h := make(http.Header)
				h.Set("Content-Type", "application/json")
				h.Set(settlementNoPriorDispatchHeader, "1")
				return &http.Response{StatusCode: http.StatusServiceUnavailable, Header: h, Body: io.NopCloser(strings.NewReader(`{"error":{"type":"service_unavailable","code":"no_provider_available","message":"No eligible provider available"}}`))}, false, priorProviderDispatch, nil
			}
			return nil, false, priorProviderDispatch, err
		}
		resp, err := s.client.Do(upReq)
		if err != nil {
			return nil, false, priorProviderDispatch, err
		}
		if !s.cfg.Retry503.Enabled || maxAttempts == 1 {
			return resp, false, priorProviderDispatch, nil
		}
		if resp.StatusCode != http.StatusServiceUnavailable && resp.StatusCode != http.StatusBadGateway && resp.StatusCode != http.StatusTooManyRequests {
			if attempt > 1 && resp.StatusCode == http.StatusOK {
				s.retry503Metrics.recordRecovered(requestIDClass(r), totalBackoffMS)
				slog.Info("gateway coord retry recovered",
					"request_id", requestID(r),
					"attempt", attempt,
					"total_backoff_ms", totalBackoffMS,
				)
			}
			return resp, false, priorProviderDispatch, nil
		}
		body, readErr := readCoordRetryBody(resp.Body)
		_ = resp.Body.Close()
		if readErr != nil {
			// CODE R1 MEDIUM: preserve the body read-error semantic for
			// downstream. Wrapping partial bytes in io.NopCloser would
			// give forwardNonStreamingChat's readLimitedBody a clean EOF
			// and skip the 502 upstream_provider_error branch, so a
			// coordinator with a truncated body would be treated as a
			// complete response. Replay the prefix then surface readErr.
			resp.Body = &coord503PrefixErrBody{prefix: body, err: readErr}
		} else {
			resp.Body = io.NopCloser(bytes.NewReader(body))
		}
		resp.ContentLength = int64(len(body))
		if readErr != nil || !isCoordinatorChatRetryEligible(resp.StatusCode, body, resp.Header, s.cfg.Retry503) {
			return resp, false, priorProviderDispatch, nil
		}
		if attempt == maxAttempts {
			s.retry503Metrics.recordExhausted(totalBackoffMS)
			slog.Warn("gateway coord retry exhausted",
				"request_id", requestID(r),
				"attempts", maxAttempts,
				"total_backoff_ms", totalBackoffMS,
				"status", resp.StatusCode,
			)
			return resp, true, priorProviderDispatch, nil
		}
		// About to retry to a further attempt. If THIS (soon-to-be-discarded)
		// response followed a billed provider dispatch, remember it so a later
		// terminal route_snapshot_failed is not wrongly refunded. The
		// coordinator stamps X-MacProvider-Settlement-No-Prior-Dispatch on any
		// response written while no provider has been billably credited yet
		// (ledger-exact providerCredited, plus the current terminal attempt's
		// dispatch), so the marker's ABSENCE is the "a provider was already
		// credited this request" signal — covering both a provider-dispatched 502
		// and a failover-exhaustion no_provider 503 after a billed attempt. A
		// marked response (genuine cold-start 502/503) leaves the flag clear. A
		// legacy coordinator emits no marker, so the gateway conservatively
		// settles — deploy the coordinator before the gateway.
		if strings.TrimSpace(resp.Header.Get(settlementNoPriorDispatchHeader)) == "" {
			priorProviderDispatch = true
		}
		if err := upCtx.Err(); err != nil {
			return resp, false, priorProviderDispatch, nil
		}
		backoff := coord503RetryBackoff(attempt, s.cfg.Retry503)
		select {
		case <-time.After(backoff):
			totalBackoffMS += backoff.Milliseconds()
			if err := upCtx.Err(); err != nil {
				return resp, false, priorProviderDispatch, nil
			}
			retryRate := s.chatStartLimits.allow(accountID, s.cfg.Quotas.AccountRequestRatePerSecond, s.now())
			if !retryRate.Admitted {
				slog.Warn("gateway coord retry request rate limited",
					"request_id", requestID(r),
					"account_id", accountID,
					"limit_rps", retryRate.Limit,
					"retry_after_s", retryRate.RetryAfterSeconds,
				)
				return resp, false, priorProviderDispatch, nil
			}
			slog.Info("gateway coord retry",
				"request_id", requestID(r),
				"attempt", attempt+1,
				"backoff_ms", backoff.Milliseconds(),
				"status", resp.StatusCode,
				"body_code", openAIErrorCode(body),
			)
			_ = resp.Body.Close()
		case <-upCtx.Done():
			return resp, false, priorProviderDispatch, nil
		}
	}
	return nil, false, priorProviderDispatch, upCtx.Err()
}

func coord503RetryBackoff(attempt int, cfg config.Retry503Config) time.Duration {
	if attempt < 1 {
		attempt = 1
	}
	sleepMS := cfg.BackoffBaseMs
	for i := 1; i < attempt; i++ {
		if sleepMS >= cfg.BackoffMaxMs {
			sleepMS = cfg.BackoffMaxMs
			break
		}
		sleepMS *= 2
		if sleepMS > cfg.BackoffMaxMs {
			sleepMS = cfg.BackoffMaxMs
			break
		}
	}
	jittered := int64(sleepMS) + (int64(sleepMS)*int64(rand.IntN(51)-25))/100
	if jittered < 0 {
		jittered = 0
	}
	return time.Duration(jittered) * time.Millisecond
}

func readCoordRetryBody(r io.Reader) ([]byte, error) {
	lr := &io.LimitedReader{R: r, N: maxUpstreamResponseBodyBytes + 1}
	body, err := io.ReadAll(lr)
	if err != nil {
		return body, err
	}
	if int64(len(body)) > maxUpstreamResponseBodyBytes {
		return body, fmt.Errorf("upstream response body exceeds %d bytes", maxUpstreamResponseBodyBytes)
	}
	return body, nil
}

// coord503PrefixErrBody replays a captured body prefix and then surfaces a
// deferred read error on the next Read call. It is used when the retry loop
// buffered partial bytes from the coordinator response before hitting a
// read error; downstream handlers must observe that same error so they can
// take their upstream-error branch instead of treating a truncated body as
// complete.
type coord503PrefixErrBody struct {
	prefix []byte
	err    error
	pos    int
}

func (b *coord503PrefixErrBody) Read(p []byte) (int, error) {
	if b.pos < len(b.prefix) {
		n := copy(p, b.prefix[b.pos:])
		b.pos += n
		return n, nil
	}
	if b.err != nil {
		return 0, b.err
	}
	return 0, io.EOF
}

func (b *coord503PrefixErrBody) Close() error { return nil }

func (s *Server) forwardNonStreamingChat(w http.ResponseWriter, r *http.Request, resp *http.Response, subject usageSubject, promptEstimate, maxUsageTokens, maxTokens int64, model, poolID string, retryExhausted, priorProviderDispatch bool, window string) {
	body, err := readLimitedBody(resp.Body, maxUpstreamResponseBodyBytes)
	if err != nil {
		// A coordinator that declared finality trailers records a 200 after
		// its body write (SPEC-022 R-5.6), so a hop that broke after the body
		// or while its trailers were read can already hold a delivered,
		// credited attempt. Hold for the reconciler, which settles to the
		// coordinator's finality; a local refund would contradict it. The
		// candidate records 0 delivered completion under bodyReadFailedOutcome,
		// so the buyer is debited at most the prompt (R-5.6), never the
		// completion that did not reach them.
		if resp.StatusCode == http.StatusOK && hasSettlementFinalityTrailerDeclaration(resp) &&
			s.holdBodyReadFailure(r, subject, promptEstimate, maxUsageTokens, resp) {
			writeError(w, http.StatusBadGateway, "api_error", "upstream_provider_error", "Upstream provider error")
			return
		}
		s.refundWalletAwareReservation(subject, requestID(r))
		writeError(w, http.StatusBadGateway, "api_error", "upstream_provider_error", "Upstream provider error")
		return
	}
	passNoProvider := func() {
		if demand := demandTelemetryFromContext(r.Context()); demand != nil {
			if demandNoProviderCoordinatorErrorSettlesAsProviderFailure(resp, body) {
				demand.markProviderFailure(promptEstimate, 0, http.StatusBadGateway, "upstream_provider_error")
			} else {
				demand.markNoProvider(resp.StatusCode, openAIErrorCode(body))
			}
		}
		s.passThroughNoProviderCoordinatorError(w, r, resp, subject, body, promptEstimate, maxUsageTokens, retryExhausted, window)
	}
	if resp.StatusCode == http.StatusServiceUnavailable {
		if isNullUsageProviderError(body) {
			s.passThroughReceiptEligibleProviderError(w, r, resp, subject, body, promptEstimate, maxUsageTokens, maxTokens)
			return
		}
		if coordinatorTier2PolicyError(resp.StatusCode, body) {
			passNoProvider()
			return
		}
		passNoProvider()
		return
	}
	if isCoordCapacityShed429(resp.StatusCode, body) {
		passNoProvider()
		return
	}
	if resp.StatusCode == http.StatusGatewayTimeout {
		if !s.settleBeforeResponseWithCoordinatorFinality(w, r, subject, promptEstimate, 0, maxUsageTokens, "gateway_estimated", "provider_timeout", resp.Header) {
			return
		}
		writeError(w, http.StatusGatewayTimeout, "api_error", "provider_timeout", "Provider timed out")
		return
	}
	// Coordinator-issued 404 means the request was structurally rejected
	// (e.g. model_not_found — no provider has advertised the requested model).
	// No provider was reached → no prompt-token settlement; refund the
	// reservation and pass the OpenAI-shaped error body through verbatim so
	// the buyer sees an actionable 404 instead of an opaque 502.
	if resp.StatusCode == http.StatusNotFound {
		passNoProvider()
		return
	}
	if coordinatorTier2PolicyError(resp.StatusCode, body) {
		passNoProvider()
		return
	}
	if coordinatorIdempotencyError(resp.StatusCode, body) {
		passNoProvider()
		return
	}
	if !priorProviderDispatch && coordinatorPreDispatchNoChargeError(resp.StatusCode, body, resp.Header) {
		passNoProvider()
		return
	}
	if resp.StatusCode != http.StatusOK {
		if isReceiptEligibleProviderErrorResponse(resp, body) {
			s.passThroughReceiptEligibleProviderError(w, r, resp, subject, body, promptEstimate, maxUsageTokens, maxTokens)
			return
		}
		if isToolCallsDroppedResponse(resp, body) {
			s.passThroughBilledToolCallsDropped(w, r, resp, subject, body, promptEstimate, maxUsageTokens, maxTokens, window)
			return
		}
		if coordinatorValidationError(resp.StatusCode, body) {
			passNoProvider()
			return
		}
		completion := completionFromHeaderCapped(resp.Header, maxTokens)
		if !s.settleOrRefundPreStreamUpstreamError(w, r, subject, promptEstimate, completion, maxUsageTokens, "gateway_estimated", "upstream_error", resp.StatusCode, body, resp.Header, false, window) {
			return
		}
		writeError(w, http.StatusBadGateway, "api_error", "upstream_provider_error", "Upstream provider error")
		return
	}
	if demand := demandTelemetryFromContext(r.Context()); demand != nil {
		demand.setRoutedModel(demandRoutedModelFromJSON(body))
	}
	// Delivered-only billing (SPEC-022 R-5.6): a coordinator that negotiated
	// trailers records a non-streaming success only after its body write, so
	// the finality of a 200 arrives as MAC'd trailers, read with the body
	// above. Missing or unauthenticated trailer finality holds; it never
	// falls back to a local debit.
	finality := coordinatorNonStreamingSettlementFinality(resp, s.settlementFinalityBinding(r, subject))
	settleWithFinality := func(prompt, completion int64, source, outcome string) bool {
		if finality.Reason == missingSettlementFinalityTrailer && s.settleMissingFinalityTrailerAsObserve(r, subject, prompt, completion, maxUsageTokens, source, outcome, window, resp) {
			return true
		}
		return s.settleBeforeResponseWithFinality(w, r, subject, prompt, completion, maxUsageTokens, source, outcome, finality, resp.Header, false)
	}
	// SPEC-049 §4.8/R015: a confirmed privacy response may only be the closed
	// envelope. Clear completion content is postdispatch uncertainty: bill
	// known input only and never write the body.
	if exec := relayBlindExecutionFor(r); exec != nil && exec.Privacy != nil {
		if err := relayblind.ValidatePrivacyResponseBody(body); err != nil {
			if !settleWithFinality(promptEstimate, 0, "gateway_estimated", "invalid_provider_response") {
				return
			}
			writePrivacyClassError(w, privacyClassUnconfirmed, "")
			return
		}
	}
	anthropicDuplicateProviderResponse := false
	if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && !adapter.stream && anthropicRawHasDuplicateKeys(body) {
		anthropicDuplicateProviderResponse = true
	}
	usage, ok, usageErr := usageFromJSON(body, maxUsageTokens, maxTokens)
	tokenSource := "gateway_estimated"
	if !ok {
		usage = tokenUsage{PromptTokens: promptEstimate, CachedPromptTokens: 0, CompletionTokens: 0, TotalTokens: promptEstimate}
	} else if usageErr == nil {
		tokenSource = "provider_reported"
		usage = relayBlindBoundSettlementUsage(r, usage)
		if demand := demandTelemetryFromContext(r.Context()); demand != nil {
			demand.setTokenUsage(usage)
			if labels, ok := providerTimingLabelsFromJSON(body); ok {
				demand.setProviderTimingLabels(labels)
			}
		}
	}
	if anthropicDuplicateProviderResponse {
		settlePrompt, settleCompletion, settleSource := promptEstimate, int64(0), "gateway_estimated"
		if ok && usageErr == nil {
			settlePrompt, settleCompletion, settleSource = usage.PromptTokens, usage.CompletionTokens, tokenSource
		}
		if !settleWithFinality(settlePrompt, settleCompletion, settleSource, "invalid_provider_response") {
			return
		}
		writeError(w, http.StatusBadGateway, "api_error", "invalid_provider_response", "Upstream provider returned invalid response")
		return
	}
	if usageErr != nil {
		if !settleWithFinality(promptEstimate, 0, "gateway_estimated", "invalid_provider_usage") {
			return
		}
		writeError(w, http.StatusBadGateway, "api_error", "invalid_provider_usage", "Upstream provider returned invalid usage")
		return
	}
	body = usageBodyWithTokenUsage(body, usage)
	body = relayBlindUsageMetadataBody(r, body)
	if adapter := responsesAdapterFromContext(r.Context()); adapter != nil && !adapter.stream {
		if err := adapter.prepareNonStreamingResponse(body); err != nil {
			settlePrompt, settleCompletion, settleSource := promptEstimate, int64(0), "gateway_estimated"
			if ok {
				settlePrompt, settleCompletion, settleSource = usage.PromptTokens, usage.CompletionTokens, tokenSource
			}
			if !settleWithFinality(settlePrompt, settleCompletion, settleSource, "invalid_provider_response") {
				return
			}
			writeError(w, http.StatusBadGateway, "api_error", "invalid_provider_response", "Upstream provider returned invalid response")
			return
		}
	}
	if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && !adapter.stream {
		if err := adapter.prepareNonStreamingResponse(body); err != nil {
			if !settleWithFinality(usage.PromptTokens, usage.CompletionTokens, tokenSource, "invalid_provider_response") {
				return
			}
			writeAnthropicMessagesError(w, http.StatusBadGateway, "api_error", "invalid_provider_response", "Upstream provider returned invalid response")
			return
		}
	}
	if !settleWithFinality(usage.PromptTokens, usage.CompletionTokens, tokenSource, "ok") {
		return
	}
	if poolModelDisclosureAllowed(poolID, model, resp.Header) {
		copyReceiptEligibleHeaders(w.Header(), resp.Header)
	} else {
		copyReceiptEligibleHeadersWithoutPoolModelDisclosure(w.Header(), resp.Header)
	}
	w.Header().Set("Content-Type", contentTypeOrJSON(resp.Header))
	maybeSetPrivacySuccessHeaders(w, r)
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(body)
}

func (s *Server) forwardStreamingChat(w http.ResponseWriter, r *http.Request, resp *http.Response, subject usageSubject, promptEstimate, maxUsageTokens, maxTokens int64, model, poolID string, retryExhausted, priorProviderDispatch bool, deadlines *requestDeadlines, structuredStreaming bool, reservationWindow string, timing *gatewayPhaseTiming) {
	upstreamCtx := deadlines.Context()
	cancelUpstream := deadlines.Cancel
	passNoProvider := func(body []byte) {
		if demand := demandTelemetryFromContext(r.Context()); demand != nil {
			if demandNoProviderCoordinatorErrorSettlesAsProviderFailure(resp, body) {
				demand.markProviderFailure(promptEstimate, 0, http.StatusBadGateway, "upstream_provider_error")
			} else {
				demand.markNoProvider(resp.StatusCode, openAIErrorCode(body))
			}
		}
		s.passThroughNoProviderCoordinatorError(w, r, resp, subject, body, promptEstimate, maxUsageTokens, retryExhausted, reservationWindow)
	}
	if resp.StatusCode == http.StatusServiceUnavailable {
		body, _ := io.ReadAll(resp.Body)
		if coordinatorTier2PolicyError(resp.StatusCode, body) {
			passNoProvider(body)
			return
		}
		passNoProvider(body)
		return
	}
	if resp.StatusCode != http.StatusOK {
		if resp.StatusCode == http.StatusGatewayTimeout {
			if !s.settleBeforeStreamingResponseWithCoordinatorFinality(w, r, subject, promptEstimate, 0, maxUsageTokens, "gateway_estimated", "provider_timeout", resp.Header) {
				return
			}
			writeError(w, http.StatusGatewayTimeout, "api_error", "provider_timeout", "Provider timed out")
			return
		}
		// Coordinator 404 = structural rejection (model_not_found, etc.);
		// no provider reached, no charge. Pass through the OpenAI-shaped body
		// verbatim so the buyer sees a clean 404 instead of an opaque 502.
		// See forwardNonStreamingChat for the matching non-stream branch.
		if resp.StatusCode == http.StatusNotFound {
			body, _ := io.ReadAll(resp.Body)
			passNoProvider(body)
			return
		}
		body, _ := io.ReadAll(resp.Body)
		if isCoordCapacityShed429(resp.StatusCode, body) {
			passNoProvider(body)
			return
		}
		if isReceiptEligibleProviderErrorResponse(resp, body) {
			s.passThroughReceiptEligibleProviderError(w, r, resp, subject, body, promptEstimate, maxUsageTokens, maxTokens)
			return
		}
		if coordinatorValidationError(resp.StatusCode, body) {
			passNoProvider(body)
			return
		}
		if coordinatorIdempotencyError(resp.StatusCode, body) {
			passNoProvider(body)
			return
		}
		if coordinatorTier2PolicyError(resp.StatusCode, body) {
			passNoProvider(body)
			return
		}
		if !priorProviderDispatch && coordinatorPreDispatchNoChargeError(resp.StatusCode, body, resp.Header) {
			passNoProvider(body)
			return
		}
		if !s.settleOrRefundPreStreamUpstreamError(w, r, subject, promptEstimate, completionFromHeaderCapped(resp.Header, maxTokens), maxUsageTokens, "gateway_estimated", "upstream_error", resp.StatusCode, body, resp.Header, true, reservationWindow) {
			return
		}
		writeError(w, http.StatusBadGateway, "api_error", "upstream_provider_error", "Upstream provider error")
		return
	}
	if timing != nil {
		defer func() { timing.observeCoordinatorTrailers(resp.Trailer) }()
	}
	if poolModelDisclosureAllowed(poolID, model, resp.Header) {
		copyCleanHeaders(w.Header(), resp.Header)
	} else {
		copyCleanHeadersWithoutPoolModelDisclosure(w.Header(), resp.Header)
	}
	w.Header().Set("X-MacProvider-Gateway-FirstByte-Unix-Ms", strconv.FormatInt(s.now().UnixMilli(), 10))
	w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	// Issue #190 R2 security HIGH: keep no-store (set at handler
	// entry) on streaming responses too — the SSE body carries
	// per-tenant X-RateLimit-*-Requests headers and must never be
	// cacheable by an intermediary. no-cache + no-transform are
	// the existing SSE-specific guarantees; we prepend no-store.
	w.Header().Set("Cache-Control", "no-store, no-cache, no-transform")
	w.Header().Set("X-Accel-Buffering", "no")
	maybeSetPrivacySuccessHeaders(w, r)
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)
	wholesale := s.isWholesaleAccount(subject.AccountID)
	// SPEC-006-R026: every streaming buyer gets `: keepalive` comments, so a
	// long prefill does not trip an intermediary's idle timeout. Wholesale
	// accounts also get one immediately (their partner contract).
	keepalive := &wholesaleStreamWriter{w: w, flusher: flusher}
	w = keepalive
	flusher = keepalive
	stopKeepalives := startWholesaleKeepalives(r.Context().Done(), keepalive, wholesale)
	defer stopKeepalives()
	// #760: the coordinator has committed streaming headers, which post-#92
	// means it accepted the request and is relaying provider output. The
	// admission budget is done; from here the first content-bearing delta is
	// on its own clock, disarmed below the moment one arrives.
	// SPEC-006-R026: the prefill budget grows with the prompt.
	deadlines.armPhase(deadlinePhaseFirstToken, s.cfg.FirstTokenTimeoutForPrompt(promptEstimate))
	reader := bufio.NewReaderSize(resp.Body, maxStreamingLineBytes)
	var cancelOnce sync.Once
	cancelCoordinator := func() {
		cancelOnce.Do(cancelUpstream)
	}
	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-r.Context().Done():
			cancelCoordinator()
		case <-done:
		}
	}()
	// #760: the streaming idle timer is now an absolute CONTENT-progress
	// deadline rather than a per-read duration. It is re-based only when a
	// frame carries generated text (see forwardLine), so a provider that
	// keeps the socket warm with role-only or usage-only frames no longer
	// holds the stream open forever. A zero deadline preserves the legacy
	// "no idle timeout" sentinel (streaming_idle_ms <= 0).
	//
	// #1570: the decode-idle deadline is armed by the first content-bearing
	// frame, not at stream open. Before that frame the provider is in
	// admission/prefill, which the first-token phase (and the ceiling) bound.
	// Arming decode-idle at open made a long prefill expire as decode_idle,
	// so production had to raise streaming_idle_ms to the prefill budget and
	// lost decode-idle protection.
	// A concurrent row's prefill can pause this row's decode. Use the served
	// context grant when already known. Without it, this prompt cannot bound a
	// different row's prefill: use the bounded fallback, without a new RPC.
	s.mu.RLock()
	contextTokens := int64(s.poolz.body.ServingMaxContextTokens[model])
	s.mu.RUnlock()
	if contextTokens > 0 {
		contextTokens = max(contextTokens, promptEstimate)
	}
	idleTimeout := adaptiveDecodeIdleTimeout(model, s.cfg, contextTokens)
	var progressDeadline time.Time
	var emitted int64
	var serializedEmitted int64
	var reported *tokenUsage
	var privacyStream relayblind.PrivacyStreamGate
	if exec := relayBlindExecutionFor(r); exec != nil && exec.Privacy != nil {
		privacyStream.Model = exec.Privacy.Model
	}
	invalidReportedUsage := false
	forwardedUsage := false
	terminalStructuredErrorCode := ""
	refundTerminalStructuredError := func() {
		if demand := demandTelemetryFromContext(r.Context()); demand != nil {
			demand.markTerminalOutcome(promptEstimate, estimateStreamingCompletionTokens(emitted, maxTokens), terminalStructuredErrorCode, true)
		}
		s.refundWalletAwareReservation(subject, requestID(r))
	}
	settleReported := func(outcome string) {
		usage := *reported
		if demand := demandTelemetryFromContext(r.Context()); demand != nil {
			demand.setTokenUsage(usage)
		}
		observedRawCompletion := estimateTokensFromBytes(emitted)
		observedCompletion := estimateStreamingCompletionTokens(emitted, maxTokens)
		maxCompletion := maxStreamingCompletionTokens(maxTokens)
		if usage.CompletionTokens > maxCompletion {
			outcome = "stream_output_exceeded"
			if observedRawCompletion < usage.CompletionTokens {
				slog.Warn("streaming provider usage reported over max_tokens without matching emitted output; falling back to gateway estimate",
					"request_id", requestID(r),
					"account_id", subject.AccountID,
					"reported", usage.CompletionTokens,
					"observed", observedRawCompletion,
					"max_completion_tokens", maxCompletion,
				)
				s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, observedCompletion, maxUsageTokens, "gateway_estimated", outcome, reservationWindow, resp)
				return
			}
		}
		if providerUsageImplausiblyUnderreports(observedCompletion, usage.CompletionTokens) {
			slog.Warn("streaming provider usage implausibly under-reported completion tokens; falling back to gateway estimate",
				"request_id", requestID(r),
				"account_id", subject.AccountID,
				"reported", usage.CompletionTokens,
				"observed", observedCompletion,
				"outcome", outcome,
			)
			s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, observedCompletion, maxUsageTokens, "gateway_estimated", outcome, reservationWindow, resp)
			return
		}
		s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, usage.PromptTokens, usage.CompletionTokens, maxUsageTokens, "provider_reported", outcome, reservationWindow, resp)
	}
	gatewayContentEstimatedCompletion := func() int64 {
		return estimateStreamingCompletionTokens(emitted, maxTokens)
	}
	gatewaySerializedEstimatedCompletion := func() int64 {
		return estimateStreamingCompletionTokens(maxInt64(emitted, serializedEmitted), maxTokens)
	}
	cleanLengthFallbackCompletion := func(observedBytes int64) int64 {
		completion := estimateStreamingCompletionTokens(maxInt64(maxInt64(emitted, serializedEmitted), observedBytes), maxTokens)
		if completion == 0 && maxTokens > 0 {
			return 1
		}
		return completion
	}
	setCleanLengthFallbackUsage := func(completion int64) {
		if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && adapter.stream {
			adapter.setFallbackStreamUsage(promptEstimate, completion)
		}
		if adapter := responsesAdapterFromContext(r.Context()); adapter != nil && adapter.stream {
			adapter.setFallbackStreamUsage(promptEstimate, completion)
		}
	}
	cleanLengthFacadeCompletion := func(completion int64) int64 {
		if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && adapter.stream {
			return completion
		}
		if adapter := responsesAdapterFromContext(r.Context()); adapter != nil && adapter.stream {
			return completion
		}
		return 0
	}
	settleGatewayTerminalOutputExceeded := func(completion int64) {
		// This is a gateway-authored terminal SSE error. The gateway cancels
		// the coordinator stream before EOF, so declared settlement trailers
		// may be unavailable and must not rewrite the buyer-visible outcome.
		if streamingLocalTerminalMustHold(resp, s.settlementFinalityBinding(r, subject)) {
			holdCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			if !s.boundStreamingSettlementHoldWithCandidate(holdCtx, r, subject, coordinatorSettlementFinality{
				Action:  settlementFinalityHold,
				Outcome: "stream_output_exceeded",
				Reason:  "gateway_stream_output_exceeded",
			}, resp.Header, promptEstimate, completion, maxUsageTokens, "gateway_estimated", "stream_output_exceeded", reservationWindow) {
				slog.Error("gateway failed to persist output-exceeded streaming settlement hold",
					"request_id", requestID(r),
					"account_id", subject.AccountID,
				)
			}
			return
		}
		s.settleAfterCommit(r, subject, promptEstimate, completion, maxUsageTokens, "gateway_estimated", "stream_output_exceeded", reservationWindow)
	}
	settleTruncated := func() {
		if reported != nil {
			settleReported("stream_truncated")
			return
		}
		s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, gatewaySerializedEstimatedCompletion(), maxUsageTokens, "gateway_estimated", "stream_truncated", reservationWindow, resp)
	}
	settleObservedContent := func(outcome string) {
		if estimateTokensFromBytes(emitted) > maxStreamingCompletionTokens(maxTokens) {
			outcome = "stream_output_exceeded"
		}
		if streamingLocalTerminalMustHold(resp, s.settlementFinalityBinding(r, subject)) {
			holdCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			if !s.boundStreamingSettlementHoldWithCandidate(holdCtx, r, subject, coordinatorSettlementFinality{
				Action:  settlementFinalityHold,
				Outcome: outcome,
				Reason:  "gateway_" + outcome,
			}, resp.Header, promptEstimate, gatewayContentEstimatedCompletion(), maxUsageTokens, "gateway_estimated", outcome, reservationWindow) {
				slog.Error("gateway failed to persist local terminal streaming settlement hold",
					"request_id", requestID(r),
					"account_id", subject.AccountID,
					"settlement_outcome", outcome,
				)
			}
			return
		}
		s.settleAfterCommit(r, subject, promptEstimate, gatewayContentEstimatedCompletion(), maxUsageTokens, "gateway_estimated", outcome, reservationWindow)
	}
	settleCancelled := func() {
		cancelCoordinator()
		// #762: the buyer never received the whole stream — either they
		// disconnected or a write to them failed. Poison explicitly rather
		// than relying on r.Context().Err() being observable in the publish
		// defer: a failed write does not necessarily cancel the context.
		poisonDedupeCapture(w)
		settleObservedContent("client_disconnect")
	}
	// settleIdleTimeout ends a stream on a gateway clock. ceiling marks the
	// stream_ceiling: a plain stream then ends in request_timeout (the
	// provider did not stall), settled exactly like provider_timeout
	// (SPEC-006 §17.7.1 named mapping).
	// eventOpen is true while the last forwarded line was a field of an SSE
	// event whose blank-line separator has not arrived yet. A gateway
	// terminal written then would join that event, so it is closed first.
	eventOpen := false
	// finishTerminalStructuredError settles a stream that ended in a
	// pass-through terminal error. tool_calls_dropped is a completed turn and
	// bills its reported usage (SPEC-018 §3.1.1); every other code refunds.
	finishTerminalStructuredError := func() {
		if terminalStructuredErrorCode != toolCallsDroppedCode {
			refundTerminalStructuredError()
			return
		}
		if reported != nil && !invalidReportedUsage {
			settleReported(toolCallsDroppedCode)
			return
		}
		s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, gatewayContentEstimatedCompletion(), maxUsageTokens, "gateway_estimated", toolCallsDroppedCode, reservationWindow, resp)
	}
	settleIdleTimeout := func(ceiling bool) {
		cancelCoordinator()
		if terminalStructuredErrorCode != "" {
			finishTerminalStructuredError()
			return
		}
		if eventOpen {
			_, _ = w.Write([]byte("\n"))
			eventOpen = false
		}
		switch {
		case structuredStreaming:
			writeStructuredOutputTimeoutSSE(w, requestID(r))
		case estimateTokensFromBytes(emitted) > maxStreamingCompletionTokens(maxTokens):
			// settleObservedContent settles this as stream_output_exceeded;
			// the terminal names the same outcome (SPEC-006 §17.7.1 default).
			writeSSEError(w, "Upstream stream exceeded requested max_tokens", "api_error", "stream_output_exceeded")
		case ceiling:
			writeSSEError(w, deadlines.streamCeilingTimeoutMessage(), "api_error", requestTimeoutCode)
		default:
			writeSSEError(w, "Provider timed out during streaming", "api_error", "provider_timeout")
		}
		if flusher != nil {
			flusher.Flush()
		}
		settleObservedContent("provider_timeout")
	}
	// SPEC-049 §4.8/R015: a privacy stream carries only opaque frames, the
	// final frame, one clear usage chunk, and [DONE]. Anything else is
	// postdispatch uncertainty; the offending line is never written.
	refusePrivacyStream := func() {
		writePrivacyClassStreamError(w, privacyClassUnconfirmed, "")
		if flusher != nil {
			flusher.Flush()
		}
		cancelCoordinator()
		s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, 0, maxUsageTokens, "gateway_estimated", "invalid_provider_response", reservationWindow, resp)
	}
	processLine := func(line []byte) bool {
		select {
		case <-r.Context().Done():
			settleCancelled()
			return false
		default:
		}
		text := strings.TrimRight(string(line), "\r\n")
		if exec := relayBlindExecutionFor(r); exec != nil && exec.Privacy != nil && strings.TrimSpace(text) != "" {
			data, ok := sseDataValue(text)
			if !ok {
				refusePrivacyStream()
				return false
			}
			kind, err := privacyStream.Observe(data)
			if err != nil {
				refusePrivacyStream()
				return false
			}
			if kind == relayblind.PrivacyStreamFrame {
				if _, err := w.Write(line); err != nil {
					slog.Warn("streaming buyer write failed", "request_id", requestID(r), "error", err)
					poisonDedupeCapture(w)
					settleCancelled()
					return false
				}
				if flusher != nil {
					flusher.Flush()
				}
				return true
			}
		}
		if data, ok := sseDataValue(text); ok {
			if data == "[DONE]" {
				if wrap, ok := w.(*wholesaleStreamWriter); ok {
					wrap.stopKeepalives()
				}
				if wholesale && !forwardedUsage && terminalStructuredErrorCode == "" {
					promptTok, completionTok := promptEstimate, gatewayContentEstimatedCompletion()
					if reported != nil {
						promptTok, completionTok = reported.PromptTokens, reported.CompletionTokens
					}
					if _, err := w.Write(wholesaleUsageSSEChunk(promptTok, completionTok)); err != nil {
						slog.Warn("streaming buyer write failed", "request_id", requestID(r), "error", err)
						poisonDedupeCapture(w)
						settleCancelled()
						return false
					}
					if flusher != nil {
						flusher.Flush()
					}
					forwardedUsage = true
				}
				if terminalStructuredErrorCode != "" {
					if _, err := w.Write(line); err != nil {
						slog.Warn("streaming buyer write failed", "request_id", requestID(r), "error", err)
					}
					if flusher != nil {
						flusher.Flush()
					}
					if terminalStructuredErrorCode == toolCallsDroppedCode {
						// Settled at EOF, after the coordinator's
						// finality trailers arrive.
						return true
					}
					finishTerminalStructuredError()
					return false
				}
			} else {
				// SPEC-006 §17.7.1 clause 3 (#295): once we've
				// dispatched a terminal error envelope, no further
				// content `data:` frames may cross the wire to the
				// buyer before `[DONE]`. A malicious or buggy provider
				// that keeps emitting content after the envelope
				// violates the "last frame before [DONE]" contract;
				// drop the line and continue reading so the terminator
				// still fires the refund path.
				if terminalStructuredErrorCode != "" {
					return true
				}
				terminalCode := terminalSSEErrorCode(data)
				cleanLengthTerminalFrame := sseErrorDeliveredClean(w, terminalCode)
				if isPassThroughTerminalSSEErrorCode(terminalCode) && !cleanLengthTerminalFrame {
					terminalStructuredErrorCode = terminalCode
					if terminalCode == toolCallsDroppedCode {
						// SPEC-018 §3.1.1: a billed terminal. Its usage came in
						// the chunk before it. It is the turn's delivered,
						// billed answer, so the capture is kept: an identical
						// id-less retry replays it instead of running and
						// billing the turn again (N2). A failed write still
						// poisons the capture (statusWriter.Write).
						if _, err := w.Write(line); err != nil {
							slog.Warn("streaming buyer write failed", "request_id", requestID(r), "error", err)
							finishTerminalStructuredError()
							return false
						}
						if flusher != nil {
							flusher.Flush()
						}
						return true
					}
					// #762: a 200 stream that ends in a SPEC-019 terminal
					// error envelope is refunded, not an answer. Caching it
					// would replay a stale provider error to a retry that
					// deserves a fresh dispatch.
					poisonDedupeCapture(w)
					if _, err := w.Write(line); err != nil {
						slog.Warn("streaming buyer write failed", "request_id", requestID(r), "error", err)
						refundTerminalStructuredError()
						return false
					}
					if flusher != nil {
						flusher.Flush()
					}
					return true
				}
				anthropicTerminalFrame := false
				if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && adapter.stream {
					anthropicTerminalFrame = terminalCode != ""
					if gatewayCleanLengthTruncationTerminalCode(terminalCode) {
						adapter.setFallbackStreamUsage(promptEstimate, cleanLengthFallbackCompletion(0))
					}
				}
				if adapter := responsesAdapterFromContext(r.Context()); adapter != nil && adapter.stream && cleanLengthTerminalFrame {
					adapter.setFallbackStreamUsage(promptEstimate, cleanLengthFallbackCompletion(0))
				}
				if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && adapter.stream && !anthropicTerminalFrame && anthropicRawHasDuplicateKeys([]byte(data)) {
					slog.Warn("anthropic stream saw duplicate-key provider chunk; rejecting before normalization", "request_id", requestID(r))
					adapter.emitInvalidProviderResponse("Upstream provider returned ambiguous stream data")
					if flusher != nil {
						flusher.Flush()
					}
					poisonDedupeCapture(w)
					cancelCoordinator()
					completion := gatewayContentEstimatedCompletion()
					s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, completion, maxUsageTokens, "gateway_estimated", "invalid_provider_response", reservationWindow, resp)
					return false
				}
				if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && adapter.stream && !anthropicTerminalFrame {
					if err := anthropicValidateStreamProviderRaw([]byte(data)); err != nil {
						slog.Warn("anthropic stream rejected provider chunk before accounting", "request_id", requestID(r), "error", err)
						adapter.emitInvalidProviderResponse(err.Error())
						if flusher != nil {
							flusher.Flush()
						}
						poisonDedupeCapture(w)
						cancelCoordinator()
						completion := gatewayContentEstimatedCompletion()
						s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, completion, maxUsageTokens, "gateway_estimated", "invalid_provider_response", reservationWindow, resp)
						return false
					}
				}
				choices, choicesParsed := parseStreamingChoices(data)
				deltaBytes, hasChoices, parseOK := streamingChoicesDeltaBytes(choices, choicesParsed)
				if deltaBytes > 0 {
					// #760: CONTENT progress, not byte progress. Only a frame
					// carrying generated text counts — role-only deltas, ids,
					// keepalives and usage-only frames are exactly what a
					// wedged provider keeps emitting, so letting them reset
					// the idle timer made the timer unable to catch the
					// failure it exists for. streamingCompletionDeltaBytes
					// already excludes the role/id/type/name scaffolding keys.
					progressDeadline = streamingProgressDeadline(idleTimeout)
					// First content-bearing delta: the first-token phase is
					// satisfied. Only the (never-re-armed) ceiling remains.
					if timing != nil {
						timing.markFirstToken(s.now())
					}
					deadlines.disarmPhase()
				}
				frameBytes := boundedStreamingFallbackFrameBytes(line)
				if !parseOK {
					slog.Warn("streaming gateway estimate saw malformed chunk; truncating stream", "request_id", requestID(r))
					writeSSEError(w, "Upstream stream returned malformed data", "api_error", "stream_malformed")
					if flusher != nil {
						flusher.Flush()
					}
					cancelCoordinator()
					completion := gatewayContentEstimatedCompletion()
					s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, completion, maxUsageTokens, "gateway_estimated", "stream_malformed", reservationWindow, resp)
					return false
				}
				// SPEC-006-R028: classify the upstream delta at its receipt
				// instant, before any surface conversion.
				if hasChoices {
					timing.observeStreamDelta(choices, s.now())
				}
				// Privacy frames have no choices and no clear usage. Forward the
				// original line and skip the metadata ceiling; ciphertext is not logged.
				if relayBlindExecutionFor(r) != nil && privacyOpaqueStreamFrame(data) {
					if _, err := w.Write(line); err != nil {
						slog.Warn("streaming buyer write failed", "request_id", requestID(r), "error", err)
						poisonDedupeCapture(w)
						settleCancelled()
						return false
					}
					if flusher != nil {
						flusher.Flush()
					}
					return true
				}
				if relayBlindExecutionFor(r) != nil {
					data = string(relayBlindUsageMetadataBody(r, []byte(data)))
					line = []byte("data: " + data + "\n")
				}
				if demand := demandTelemetryFromContext(r.Context()); demand != nil {
					demand.setRoutedModel(demandRoutedModelFromJSON([]byte(data)))
				}
				if usage, ok, err := usageFromJSON([]byte(data), maxUsageTokens, maxTokens, true); ok {
					if demand := demandTelemetryFromContext(r.Context()); demand != nil && err == nil {
						if labels, ok := providerTimingLabelsFromJSON([]byte(data)); ok {
							demand.setProviderTimingLabels(labels)
						}
					}
					if err != nil {
						invalidReportedUsage = true
						reported = nil
						slog.Warn("invalid provider usage in stream; falling back to gateway estimate", "request_id", requestID(r), "error", err)
						line = nil
					} else if !invalidReportedUsage {
						usage = relayBlindBoundSettlementUsage(r, usage)
						reported = &usage
						line = sseDataLineWithCachedPromptTokens(line, usage.CachedPromptTokens, usage.observedCachedTokens())
						forwardedUsage = true
					} else {
						line = nil
					}
				} else if !hasChoices && !anthropicTerminalFrame && !cleanLengthTerminalFrame {
					slog.Warn("streaming gateway estimate saw data chunk without choices or usage; truncating stream", "request_id", requestID(r), "upstream_error_code", terminalCode)
					// #1570: a coordinator terminal error frame keeps its
					// code. Rewriting provider_error to stream_malformed hid
					// the real failure. Settlement is unchanged.
					if terminalCode == "context_length_exceeded" || terminalCode == "context_exceeds_capacity" {
						_, normalized := clientContextOverflow(http.StatusBadRequest, []byte(data))
						_, _ = fmt.Fprintf(w, "data: %s\n\n", normalized)
					} else if code, errType, message, ok := coordinatorStreamTerminalError(terminalCode); ok {
						writeSSEErrorWithReason(w, message, errType, code, terminalSSEErrorReason(data))
					} else {
						writeSSEError(w, "Upstream stream returned malformed data", "api_error", "stream_malformed")
					}
					if flusher != nil {
						flusher.Flush()
					}
					cancelCoordinator()
					completion := gatewayContentEstimatedCompletion()
					s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, completion, maxUsageTokens, "gateway_estimated", "stream_malformed", reservationWindow, resp)
					return false
				}
				if len(line) > 0 && (deltaBytes > 0 || frameBytes > 0) {
					frameBytes = boundedStreamingFallbackFrameBytes(line)
					projectedContentBytes := emitted + deltaBytes
					projectedSerializedBytes := serializedEmitted + frameBytes
					maxCompletion := maxStreamingCompletionTokens(maxTokens)
					hardByteCeiling := maxCompletion * 8
					if hardByteCeiling < 1 {
						hardByteCeiling = 1
					}
					if projectedContentBytes > hardByteCeiling {
						slog.Warn("streaming gateway estimate exceeded hard byte ceiling; truncating stream", "request_id", requestID(r), "estimated_completion_tokens", estimateTokensFromBytes(projectedContentBytes), "max_completion_tokens", maxCompletion, "emitted_bytes", projectedContentBytes, "hard_byte_ceiling", hardByteCeiling)
						completion := cleanLengthFallbackCompletion(maxInt64(projectedContentBytes, projectedSerializedBytes))
						setCleanLengthFallbackUsage(completion)
						writeSSEError(w, "Upstream stream exceeded requested max_tokens", "api_error", "stream_output_exceeded")
						if flusher != nil {
							flusher.Flush()
						}
						cancelCoordinator()
						settleGatewayTerminalOutputExceeded(cleanLengthFacadeCompletion(completion))
						return false
					}
					if metadataCeiling := streamingFallbackMetadataCeiling(maxCompletion); projectedSerializedBytes-projectedContentBytes > metadataCeiling {
						slog.Warn("streaming gateway estimate exceeded serialized metadata ceiling; truncating stream", "request_id", requestID(r), "serialized_bytes", projectedSerializedBytes, "content_bytes", projectedContentBytes, "metadata_ceiling", metadataCeiling)
						completion := cleanLengthFallbackCompletion(maxInt64(projectedContentBytes, projectedSerializedBytes))
						setCleanLengthFallbackUsage(completion)
						writeSSEError(w, "Upstream stream exceeded requested max_tokens", "api_error", "stream_output_exceeded")
						if flusher != nil {
							flusher.Flush()
						}
						cancelCoordinator()
						settleGatewayTerminalOutputExceeded(cleanLengthFacadeCompletion(completion))
						return false
					}
					emitted = projectedContentBytes
					serializedEmitted = projectedSerializedBytes
				}
			}
		}
		if len(line) == 0 {
			return true
		}
		if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && adapter.stream && bytes.Equal(bytes.TrimSpace(line), []byte("data: [DONE]")) && reported == nil {
			adapter.setFallbackStreamUsage(promptEstimate, gatewaySerializedEstimatedCompletion())
		}
		if _, err := w.Write(line); err != nil {
			slog.Warn("streaming buyer write failed", "request_id", requestID(r), "error", err)
			// #762: explicit, even though settleCancelled poisons too — this
			// is the exact path an audit flagged as publishing a partial,
			// never-delivered 2xx.
			poisonDedupeCapture(w)
			settleCancelled()
			return false
		}
		if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && adapter.hasStreamInvalid() {
			slog.Warn("anthropic stream translation rejected provider data", "request_id", requestID(r), "error", adapter.invalidMessage())
			poisonDedupeCapture(w)
			cancelCoordinator()
			completion := gatewayContentEstimatedCompletion()
			s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, completion, maxUsageTokens, "gateway_estimated", "invalid_provider_response", reservationWindow, resp)
			return false
		}
		if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && adapter.streamDone && terminalStructuredErrorCode == "" {
			if flusher != nil {
				flusher.Flush()
			}
			drainFacadeSettlementTrailers(r.Context(), reader, resp, cancelCoordinator)
			if reported != nil && !invalidReportedUsage {
				settleReported(adapter.settlementOutcome("ok"))
			} else {
				outcome := adapter.settlementOutcome("ok")
				completion := gatewaySerializedEstimatedCompletion()
				if outcome == "stream_output_exceeded" {
					completion = cleanLengthFallbackCompletion(0)
				}
				s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, completion, maxUsageTokens, "gateway_estimated", outcome, reservationWindow, resp)
			}
			return false
		}
		if adapter := responsesAdapterFromContext(r.Context()); adapter != nil && adapter.streamTerminal && terminalStructuredErrorCode == "" {
			if flusher != nil {
				flusher.Flush()
			}
			drainFacadeSettlementTrailers(r.Context(), reader, resp, cancelCoordinator)
			if reported != nil && !invalidReportedUsage {
				settleReported(adapter.settlementOutcome("ok"))
			} else {
				outcome := adapter.settlementOutcome("ok")
				completion := gatewaySerializedEstimatedCompletion()
				if outcome == "stream_output_exceeded" {
					completion = cleanLengthFallbackCompletion(0)
				}
				s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, completion, maxUsageTokens, "gateway_estimated", outcome, reservationWindow, resp)
			}
			return false
		}
		if flusher != nil {
			flusher.Flush()
		}
		return true
	}
	ordering := streamOrdering{preserveIncompleteTools: anthropicMessagesAdapterFromContext(r.Context()) != nil}
	forwardLine := func(line []byte) bool {
		if anthropicMessagesAdapterFromContext(r.Context()) != nil {
			return processLine(line)
		}
		lines, err := ordering.observe(line)
		if err != nil {
			if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && adapter.stream {
				adapter.emitInvalidProviderResponse("Upstream stream returned invalid event ordering")
				if flusher != nil {
					flusher.Flush()
				}
				poisonDedupeCapture(w)
				cancelCoordinator()
				s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, gatewayContentEstimatedCompletion(), maxUsageTokens, "gateway_estimated", "invalid_provider_response", reservationWindow, resp)
				return false
			}
			writeSSEError(w, "Upstream stream returned invalid event ordering", "api_error", "stream_malformed")
			if flusher != nil {
				flusher.Flush()
			}
			poisonDedupeCapture(w)
			cancelCoordinator()
			s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, gatewayContentEstimatedCompletion(), maxUsageTokens, "gateway_estimated", "stream_malformed", reservationWindow, resp)
			return false
		}
		for _, ordered := range lines {
			if !processLine(ordered) {
				return false
			}
		}
		return true
	}
	// The keepalive goroutine runs only while this goroutine waits on the
	// upstream: every line, terminal path and finalization below runs with
	// the keepalive held, and keepalives stop before it is released.
	keepaliveHeld := false
	defer func() {
		keepalive.stopKeepalives()
		if keepaliveHeld {
			keepalive.release()
		}
	}()
	for {
		line, err := readStreamingLineWithIdleTimeout(r.Context(), reader, progressDeadline, cancelCoordinator, resp.Body)
		keepalive.hold()
		keepaliveHeld = true
		if errors.Is(err, bufio.ErrBufferFull) {
			slog.Error("streaming coordinator line exceeded limit", "request_id", requestID(r), "max_line_bytes", maxStreamingLineBytes)
			// Gateway-side truncation due to oversized line — NOT a
			// provider disconnect. Keep the legacy stream_truncated /
			// api_error envelope; this is gateway protection, not
			// upstream failure.
			writeSSEError(w, "Upstream stream failed", "api_error", "stream_truncated")
			if flusher != nil {
				flusher.Flush()
			}
			settleTruncated()
			return
		}
		if errors.Is(err, errStreamingIdleTimeout) {
			slog.Warn("streaming coordinator idle timeout",
				"request_id", requestID(r),
				"timeout_ms", idleTimeout.Milliseconds(),
				"deadline_phase", deadlineReasonDecodeIdle,
			)
			deadlines.noteReason(deadlineReasonDecodeIdle)
			settleIdleTimeout(false)
			return
		}
		// SPEC-006-R026 / SPEC-001-R015: decode progress for a held tool
		// call. It is consumed here, never forwarded, and re-bases an armed
		// decode-idle deadline exactly as a content frame does. It never arms
		// one, so the first-token phase is unchanged.
		if isDecodeProgressLine(line) {
			line = nil
			if !progressDeadline.IsZero() {
				progressDeadline = streamingProgressDeadline(idleTimeout)
			}
		}
		// A phase deadline cancels the upstream mid-read, so the last line
		// can be a torn SSE frame. Forwarding it would splice the terminal
		// error envelope onto a partial frame the buyer cannot parse.
		if err != nil && len(line) > 0 && line[len(line)-1] != '\n' {
			if _, expired := phaseDeadlineExceeded(upstreamCtx); expired {
				line = nil
			}
		}
		if len(line) > 0 {
			if !forwardLine(line) {
				return
			}
			if ordering.done {
				drainFacadeSettlementTrailers(r.Context(), reader, resp, cancelCoordinator)
				break
			}
			if line[len(line)-1] == '\n' {
				eventOpen = strings.TrimSpace(string(line)) != ""
			}
		}
		if err == nil {
			keepalive.release()
			keepaliveHeld = false
			continue
		}
		if err == io.EOF {
			break
		}
		if r.Context().Err() != nil {
			settleCancelled()
			return
		}
		// A complete buffered terminal frame may contain generated output and
		// usage. Deliver it before classifying a transport failure so the same
		// delivered bytes and metering facts reach the existing settlement path.
		pendingLines, pendingErr := ordering.flush()
		if pendingErr != nil {
			writeSSEError(w, "Upstream stream returned invalid event ordering", "api_error", "stream_malformed")
			if flusher != nil {
				flusher.Flush()
			}
			poisonDedupeCapture(w)
			settleTruncated()
			return
		}
		for _, pending := range pendingLines {
			if !processLine(pending) {
				return
			}
		}
		// #760: a phase budget (first_token / stream_ceiling) expiring cancels
		// the upstream, which surfaces here as a read error. That is a TIMEOUT,
		// not a provider disconnect: it must settle through the same
		// settleIdleTimeout funnel as the decode-idle timer so the usage row
		// records provider_timeout. The buyer sees provider_timeout, or
		// request_timeout when the stream_ceiling cut a plain stream. Emitting
		// provider_disconnected + settleTruncated here was the SPEC-019 AC-V2-9
		// violation. settleIdleTimeout already handles the structured-output
		// envelope and the already-forwarded-terminal-frame case, so this
		// subsumes the former structuredStreaming-only DeadlineExceeded branch
		// (which, post-cause-cancellation, would never match again anyway).
		if phase, expired := phaseDeadlineExceeded(upstreamCtx); expired {
			slog.Warn("streaming phase deadline exceeded",
				"request_id", requestID(r),
				"deadline_phase", phase,
				"structured_streaming", structuredStreaming,
			)
			settleIdleTimeout(phase == deadlinePhaseStreamCeiling)
			return
		}
		slog.Error("streaming coordinator read failed", "request_id", requestID(r), "error", err)
		// SPEC-019 v0.2 AC-V2-3a: if the provider already sent a
		// terminal SPEC-019 SSE error frame (forwarded verbatim to
		// the buyer above), an upstream read failure here MUST NOT
		// emit a SECOND terminal frame on top. The buyer-visible
		// terminal state is already correct; refund and return.
		// Skipping this guard would double-write (provider_timeout
		// or provider_disconnected) over the already-forwarded
		// SPEC-019 error and emit a positive usage_events outcome.
		if terminalStructuredErrorCode != "" {
			finishTerminalStructuredError()
			return
		}
		// SPEC-002 § FR-B6 / issue #186: an unexpected read error on
		// the coordinator-side stream (not EOF, not buyer cancel) is
		// the mid-stream provider-disconnect surface. The buyer MUST
		// see the exact FR-B6 envelope so OpenAI-compatible SDKs
		// distinguish a truncated successful response from a provider
		// drop and react (retry / surface to caller). The internal
		// settlement outcome remains `stream_truncated` per the gateway
		// settlement convention + SPEC-006 § 17.7 quota-debit policy —
		// that maps to usage_events.outcome, a separate field from the
		// buyer-visible SSE error.code.
		//
		// NOTE: error.type=server_error signals OpenAI-compatible SDKs
		// that the request is retriable. Gateway-side Idempotency-Key
		// dedupe is the open follow-up tracked in issue #200 — until
		// that lands, a buyer retrying after this envelope MAY incur
		// a fresh reservation if the coordinator's idempotency-cache
		// response isn't refund-honored on the gateway side.
		writeProviderDisconnectedSSE(w)
		if flusher != nil {
			flusher.Flush()
		}
		settleTruncated()
		return
	}
	if r.Context().Err() != nil {
		settleCancelled()
		return
	}
	if terminalStructuredErrorCode != "" {
		finishTerminalStructuredError()
		return
	}
	terminalLines, orderingErr := ordering.flush()
	if orderingErr != nil {
		writeSSEError(w, "Upstream stream returned invalid event ordering", "api_error", "stream_malformed")
		if flusher != nil {
			flusher.Flush()
		}
		poisonDedupeCapture(w)
		s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, gatewayContentEstimatedCompletion(), maxUsageTokens, "gateway_estimated", "stream_malformed", reservationWindow, resp)
		return
	}
	for _, line := range terminalLines {
		if !processLine(line) {
			return
		}
	}
	if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && adapter.stream && !adapter.streamDone {
		if err := adapter.validateStreamComplete(); err != nil {
			adapter.emitInvalidProviderResponse(err.Error())
			if sw, ok := unwrapStatusWriter(w); ok && sw.captureArmed && !sw.overflowed && !sw.poisoned {
				sw.captureDedupeBytes(sw.drainTransformedDedupeBytes(nil))
			}
			if flusher != nil {
				flusher.Flush()
			}
			poisonDedupeCapture(w)
			if adapter.writeErr != nil {
				slog.Warn("anthropic stream invalid-response write failed", "request_id", requestID(r), "error", adapter.writeErr)
				settleCancelled()
				return
			}
			completion := gatewayContentEstimatedCompletion()
			s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, completion, maxUsageTokens, "gateway_estimated", "invalid_provider_response", reservationWindow, resp)
			return
		}
		fallbackCompletion := gatewaySerializedEstimatedCompletion()
		adapter.setFallbackStreamUsage(promptEstimate, fallbackCompletion)
		adapter.emitMessageStop()
		if sw, ok := unwrapStatusWriter(w); ok && sw.captureArmed && !sw.overflowed && !sw.poisoned {
			sw.captureDedupeBytes(sw.drainTransformedDedupeBytes(nil))
		}
		if adapter.writeErr != nil {
			slog.Warn("anthropic stream finalization buyer write failed", "request_id", requestID(r), "error", adapter.writeErr)
			poisonDedupeCapture(w)
			settleCancelled()
			return
		}
	}
	// #2360: a Responses stream that closed with neither [DONE] nor a
	// finish_reason is truncated. Fail it, settle it as
	// invalid_provider_response and keep it out of the dedupe cache, as the
	// Messages branch above does.
	if adapter := responsesAdapterFromContext(r.Context()); adapter != nil && adapter.stream && !adapter.streamTerminal {
		adapter.drainPendingStreamLine()
		if adapter.emitTruncatedStreamFailed() {
			if sw, ok := unwrapStatusWriter(w); ok && sw.captureArmed && !sw.overflowed && !sw.poisoned {
				sw.captureDedupeBytes(sw.drainTransformedDedupeBytes(nil))
			}
			if flusher != nil {
				flusher.Flush()
			}
			poisonDedupeCapture(w)
			if adapter.writeErr != nil {
				slog.Warn("responses stream truncated-response write failed", "request_id", requestID(r), "error", adapter.writeErr)
				settleCancelled()
				return
			}
			s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, gatewayContentEstimatedCompletion(), maxUsageTokens, "gateway_estimated", "invalid_provider_response", reservationWindow, resp)
			return
		}
	}
	if exec := relayBlindExecutionFor(r); exec != nil && exec.Privacy != nil && privacyStream.Complete() != nil {
		refusePrivacyStream()
		return
	}
	if reported != nil && !invalidReportedUsage {
		outcome := "ok"
		if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && adapter.stream {
			outcome = adapter.settlementOutcome(outcome)
		}
		settleReported(outcome)
		return
	}
	completion := gatewaySerializedEstimatedCompletion()
	outcome := "ok"
	if adapter := anthropicMessagesAdapterFromContext(r.Context()); adapter != nil && adapter.stream {
		outcome = adapter.settlementOutcome(outcome)
	}
	if estimateTokensFromBytes(maxInt64(emitted, serializedEmitted)) > maxStreamingCompletionTokens(maxTokens) {
		outcome = "stream_output_exceeded"
	}
	s.settleStreamingAfterCommitWithCoordinatorFinality(r, subject, promptEstimate, completion, maxUsageTokens, "gateway_estimated", outcome, reservationWindow, resp)
}

type streamingReadResult struct {
	line []byte
	err  error
}

// The facade terminal event is not HTTP EOF. Read only a bounded tail so the
// transport can publish finality, without forwarding or accounting later data.
func drainFacadeSettlementTrailers(ctx context.Context, reader *bufio.Reader, resp *http.Response, cancel func()) {
	if !hasSettlementFinalityTrailerDeclaration(resp) || hasAnySettlementFinalityHeader(resp.Trailer) {
		return
	}
	deadline := time.Now().Add(5 * time.Second)
	remaining := maxStreamingLineBytes
	for remaining > 0 {
		line, err := readStreamingLineWithIdleTimeout(ctx, reader, deadline, cancel, resp.Body)
		remaining -= len(line)
		if err == io.EOF {
			return
		}
		if err != nil {
			cancel()
			return
		}
	}
	cancel()
}

// streamingProgressDeadline converts the configured idle budget into the
// absolute content-progress deadline the read loop carries. It preserves the
// legacy "no idle timeout" sentinel: a non-positive budget yields the zero
// time, which readStreamingLineWithIdleTimeout treats as unbounded.
// decodeProgressCapabilityHeader opts a streaming request into coordinator
// decode-progress comments (SPEC-006-R026, SPEC-001-R015).
const decodeProgressCapabilityHeader = "X-MacProvider-Decode-Progress"

// decodeProgressSSEComment is the coordinator's decode-progress line. It is a
// lone SSE comment line written between whole events.
var decodeProgressSSEComment = []byte(": macprovider-decode-progress")

func isDecodeProgressLine(line []byte) bool {
	return bytes.Equal(bytes.TrimRight(line, "\r\n"), decodeProgressSSEComment)
}

func streamingProgressDeadline(idleTimeout time.Duration) time.Time {
	if idleTimeout <= 0 {
		return time.Time{}
	}
	return time.Now().Add(idleTimeout)
}

func adaptiveDecodeIdleTimeout(model string, cfg config.Config, contextTokens int64) time.Duration {
	base := cfg.StreamingIdleTimeout()
	if base <= 0 {
		return base
	}
	var adaptive time.Duration
	if expectedTPS, ok := expectedDecodeTokensPerSecond(model); ok && expectedTPS > 0 {
		perToken := time.Duration(math.Ceil(float64(time.Second) / expectedTPS))
		adaptive = perToken * decodeIdleSlowModelProgressTokens
	}
	// Decode rate alone cannot predict shared-provider stalls: a different row
	// may be prefilling the entire served context. Reuse the configured prefill
	// rate, independently of the model's spelling or active-parameter count.
	// Saturate before multiplying so even an extreme context cannot overflow.
	sharedMax := time.Duration(cfg.Timeouts.DecodeIdleSharedPrefillMaxMS) * time.Millisecond
	if adaptive > decodeIdleSlowModelMax {
		adaptive = decodeIdleSlowModelMax
	}
	if rate := int64(cfg.Timeouts.FirstTokenPrefillTokensPerSecond); rate > 0 && sharedMax > 0 {
		// Metadata is opportunistically cached by status endpoints. Missing
		// metadata must not reintroduce the short-row/long-prefill failure.
		prefill := sharedMax
		if contextTokens > 0 {
			maxSeconds := int64(sharedMax / time.Second)
			seconds := cfg.PrefillAllowanceSeconds(contextTokens)
			if seconds < maxSeconds {
				prefill = time.Duration(seconds) * time.Second
			}
		}
		adaptive = max(adaptive, prefill)
	}
	if adaptive > base {
		return adaptive
	}
	return base
}

func expectedDecodeTokensPerSecond(model string) (float64, bool) {
	name := strings.ToLower(model)
	switch {
	case strings.Contains(name, "70b"), strings.Contains(name, "72b"):
		return 0.17, true
	case strings.Contains(name, "30b"), strings.Contains(name, "32b"):
		return 0.25, true
	case strings.Contains(name, "20b"), strings.Contains(name, "22b"), strings.Contains(name, "24b"):
		return 0.5, true
	default:
		return 0, false
	}
}

// readStreamingLineWithIdleTimeout reads one SSE line, giving up at deadline.
//
// #760: the parameter is an absolute CONTENT-progress deadline, not a
// per-read duration. The caller re-bases it only when a frame carried
// generated text, so heartbeat/keepalive/usage-only frames consume the budget
// instead of renewing it. A zero deadline means "no idle timeout" and matches
// the pre-#760 `idleTimeout <= 0` sentinel.
func readStreamingLineWithIdleTimeout(ctx context.Context, reader *bufio.Reader, deadline time.Time, cancelUpstream func(), body io.Closer) ([]byte, error) {
	if deadline.IsZero() {
		return reader.ReadSlice('\n')
	}
	remaining := time.Until(deadline)
	if remaining <= 0 {
		cancelUpstream()
		_ = body.Close()
		return nil, errStreamingIdleTimeout
	}
	// A complete line already in the buffer cannot block, so it needs
	// no deadline race. Every SSE event ends in a blank separator line
	// that arrives with its data line, so this skips the goroutine,
	// channel and timer for at least half of all reads.
	if buffered := reader.Buffered(); buffered > 0 {
		if peek, _ := reader.Peek(buffered); bytes.IndexByte(peek, '\n') >= 0 {
			return reader.ReadSlice('\n')
		}
	}
	ch := make(chan streamingReadResult, 1)
	go func() {
		line, err := reader.ReadSlice('\n')
		ch <- streamingReadResult{line: line, err: err}
	}()
	timer := time.NewTimer(remaining)
	defer timer.Stop()
	select {
	case result := <-ch:
		return result.line, result.err
	case <-timer.C:
		cancelUpstream()
		_ = body.Close()
		return nil, errStreamingIdleTimeout
	case <-ctx.Done():
		cancelUpstream()
		_ = body.Close()
		return nil, ctx.Err()
	}
}

func (s *Server) passThroughNoProviderCoordinatorError(w http.ResponseWriter, r *http.Request, resp *http.Response, subject usageSubject, body []byte, promptEstimate, maxUsageTokens int64, retryExhausted bool, window string) {
	if coordinatorPoolStateStaleError(resp.StatusCode, body) &&
		(strings.TrimSpace(resp.Header.Get(gatewayPriorProviderDispatchHeader)) != "" || strings.TrimSpace(resp.Header.Get(settlementNoPriorDispatchHeader)) == "") {
		if !s.settleBeforeResponseWithCoordinatorFinality(w, r, subject, promptEstimate, 0, maxUsageTokens, "gateway_estimated", "upstream_error", resp.Header) {
			return
		}
		writeError(w, http.StatusBadGateway, "api_error", "upstream_provider_error", "Upstream provider error")
		return
	}
	if coordinatorStructuredNoProviderNeedsSettlement(resp.StatusCode, body, resp.Header) {
		if !s.settleBeforeResponseWithCoordinatorFinality(w, r, subject, promptEstimate, 0, maxUsageTokens, "gateway_estimated", "upstream_error", resp.Header) {
			return
		}
		writeError(w, http.StatusBadGateway, "api_error", "upstream_provider_error", "Upstream provider error")
		return
	}
	if (resp.StatusCode >= 500 && resp.StatusCode < 600) || coordinatorTier2PolicyError(resp.StatusCode, body) || isCoordCapacityShed429(resp.StatusCode, body) {
		if !s.recordRefundedCoordinatorAudit(w, r, subject, window, refundedCoordinatorAuditOutcome(resp.StatusCode, body)) {
			return
		}
	}
	if err := s.refundWalletAwareReservation(subject, requestID(r)); err != nil && !errors.Is(err, storage.ErrReservationNotFound) {
		slog.Error("gateway no-provider refund failed after audit row",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"error", err,
		)
		writeError(w, http.StatusInternalServerError, "server_error", "settlement_failed", "Could not settle usage")
		return
	}
	if s.isWholesaleAccount(subject.AccountID) && isCoordNoProviderAvailable503(resp.StatusCode, body) {
		writeError(w, http.StatusTooManyRequests, "rate_limit_exceeded", "no_provider_available", "No provider available")
		return
	}
	if len(bytes.TrimSpace(body)) == 0 && resp.StatusCode == http.StatusServiceUnavailable {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "no_provider_available", "No provider available")
		return
	}
	copyCleanHeadersWithoutPoolModelDisclosure(w.Header(), resp.Header)
	w.Header().Set("X-Request-ID", requestID(r))
	w.Header().Set("Content-Type", contentTypeOrJSON(resp.Header))
	// H1/M4/M-R2-2: this forwards the coordinator's body verbatim, so its
	// own retryable field (if present) is already preserved byte-for-byte
	// in the JSON below. setGatewayRetryAfter reads that same verdict, plus
	// the coordinator's own code, to decide whether to attach the
	// gateway-owned Retry-After hint — copyCleanHeaders above already
	// stripped any upstream Retry-After (issue #190), so a code with a
	// known fixed backoff window (e.g. provisional_quota_exceeded's 3600s)
	// must be restored explicitly via gatewayRetryAfterByCode or the buyer
	// loses the backoff signal entirely, not just its precision.
	setGatewayRetryAfter(w, resp.StatusCode, openAIErrorCode(body), coordinatorErrorRetryable(resp.StatusCode, body))
	clientStatus, clientBody := clientContextOverflow(resp.StatusCode, body)
	w.WriteHeader(clientStatus)
	_, _ = w.Write(clientBody)
}

func demandNoProviderCoordinatorErrorSettlesAsProviderFailure(resp *http.Response, body []byte) bool {
	if resp == nil {
		return false
	}
	return coordinatorPoolStateStaleError(resp.StatusCode, body) &&
		(strings.TrimSpace(resp.Header.Get(gatewayPriorProviderDispatchHeader)) != "" || strings.TrimSpace(resp.Header.Get(settlementNoPriorDispatchHeader)) == "") ||
		coordinatorStructuredNoProviderNeedsSettlement(resp.StatusCode, body, resp.Header)
}

func refundedCoordinatorAuditOutcome(status int, body []byte) string {
	if isCoordNoProviderAvailable(status, body) {
		return "no_provider_available"
	}
	if code := openAIErrorCode(body); code != "" {
		return code
	}
	return "upstream_error"
}

func (s *Server) recordRefundedCoordinatorAudit(w http.ResponseWriter, r *http.Request, subject usageSubject, window, outcome string) bool {
	if window == "" {
		window = s.now().UTC().Format("2006-01-02")
	}
	if outcome == "" {
		outcome = "upstream_error"
	}
	if err := s.store.EnsureUsageEvent(context.Background(), storage.UsageEvent{
		RelayBlind:       relayBlindMetadataFor(r),
		RequestID:        requestID(r),
		AccountID:        subject.AccountID,
		DemoIdentity:     subject.DemoIdentity,
		WindowDate:       window,
		PromptTokens:     0,
		CompletionTokens: 0,
		TotalTokens:      0,
		TokenSource:      "gateway_estimated",
		Outcome:          outcome,
		CreatedAt:        s.now(),
	}); err != nil {
		slog.Error("gateway refunded coordinator audit row failed",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"outcome", outcome,
			"error", err,
		)
		s.refundWalletAwareReservation(subject, requestID(r))
		writeError(w, http.StatusInternalServerError, "server_error", "settlement_failed", "Could not settle usage")
		return false
	}
	return true
}

func (s *Server) settleOrRefundPreStreamUpstreamError(w http.ResponseWriter, r *http.Request, subject usageSubject, prompt, completion, maxTotal int64, source, outcome string, status int, body []byte, h http.Header, boundHold bool, window string) bool {
	if !shouldRefundLegacyPreStreamProvider502(status, body, h) {
		return s.settleBeforeResponseWithCoordinatorFinalityPolicy(w, r, subject, prompt, completion, maxTotal, source, outcome, h, boundHold)
	}
	if !s.recordRefundedCoordinatorAudit(w, r, subject, window, outcome) {
		return false
	}
	if err := s.refundWalletAwareReservation(subject, requestID(r)); err != nil && !errors.Is(err, storage.ErrReservationNotFound) {
		slog.Error("gateway pre-stream upstream-error refund failed after audit row",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"outcome", outcome,
			"error", err,
		)
		writeError(w, http.StatusInternalServerError, "server_error", "settlement_failed", "Could not settle usage")
		return false
	}
	return true
}

func shouldRefundLegacyPreStreamProvider502(status int, body []byte, h http.Header) bool {
	if status != http.StatusBadGateway || hasAnySettlementFinalityHeader(h) {
		return false
	}
	switch openAIErrorCode(body) {
	case "provider_error", "provider_failed", "provider_disconnected", "upstream_provider_error":
		return true
	default:
		return false
	}
}

func (s *Server) passThroughReceiptEligibleProviderError(w http.ResponseWriter, r *http.Request, resp *http.Response, subject usageSubject, body []byte, promptEstimate, maxUsageTokens, maxTokens int64) {
	finality := coordinatorSettlementFinalityForRequest(resp.Header, relayBlindExecutionFor(r) != nil)
	switch finality.Action {
	case settlementFinalityLegacy, settlementFinalityRefund:
		if err := s.refundWalletAwareReservation(subject, requestID(r)); err != nil && !errors.Is(err, storage.ErrReservationNotFound) {
			slog.Error("gateway settlement refund failed before provider error response",
				"request_id", requestID(r),
				"account_id", subject.AccountID,
				"settlement_outcome", finality.Outcome,
				"settlement_reason", finality.Reason,
				"error", err,
			)
			writeError(w, http.StatusInternalServerError, "server_error", "settlement_failed", "Could not settle usage")
			return
		}
	case settlementFinalityDebit:
		holdCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if !s.boundStreamingSettlementHoldWithCandidate(holdCtx, r, subject, finality, resp.Header,
			promptEstimate, 0, maxUsageTokens, "gateway_estimated", "upstream_error", "") {
			writeError(w, http.StatusInternalServerError, "server_error", "settlement_failed", "Could not settle usage")
			return
		}
		slog.Info("gateway deferred verified provider-error buyer settlement to SPEC-022 reconciler",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"settlement_outcome", finality.Outcome,
			"settlement_reason", finality.Reason,
		)
	case settlementFinalityHold:
		holdCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if !s.boundStreamingSettlementHoldWithCandidate(holdCtx, r, subject, finality, resp.Header,
			promptEstimate, 0, maxUsageTokens, "gateway_estimated", "upstream_error", "") {
			writeError(w, http.StatusInternalServerError, "server_error", "settlement_failed", "Could not settle usage")
			return
		}
		slog.Info("gateway deferred buyer settlement pending coordinator receipt finality",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"settlement_outcome", finality.Outcome,
			"settlement_reason", finality.Reason,
		)
	}
	if demand := demandTelemetryFromContext(r.Context()); demand != nil {
		demand.markProviderFailure(promptEstimate, 0, resp.StatusCode, openAIErrorCode(body))
	}
	copyReceiptEligibleHeadersWithoutPoolModelDisclosure(w.Header(), resp.Header)
	w.Header().Set("X-Request-ID", requestID(r))
	w.Header().Set("Content-Type", contentTypeOrJSON(resp.Header))
	// H1/M4/M-R2-2: preserve the coordinator's own retryable verdict from
	// body and attach the gateway-owned Retry-After hint accordingly (see
	// passThroughNoProviderCoordinatorError for the same pattern).
	setGatewayRetryAfter(w, resp.StatusCode, openAIErrorCode(body), coordinatorErrorRetryable(resp.StatusCode, body))
	clientStatus, clientBody := clientContextOverflow(resp.StatusCode, body)
	w.WriteHeader(clientStatus)
	_, _ = w.Write(clientBody)
}

// toolCallsDroppedCode is the coordinator terminal for an auto tool_choice
// turn whose tool calls were all dropped (SPEC-018 §3.1.1). It is a
// completed, billed turn: the body or the chunk before the error carries its
// usage, and it is never refunded like the SPEC-019 codes.
const toolCallsDroppedCode = "tool_calls_dropped"

func isToolCallsDroppedResponse(resp *http.Response, body []byte) bool {
	return resp != nil && resp.StatusCode == http.StatusBadGateway && openAIErrorCode(body) == toolCallsDroppedCode
}

// passThroughBilledToolCallsDropped settles a non-streaming tool_calls_dropped
// reply like a completed one, from the usage beside the error and the
// coordinator's finality, then passes the error, which names the dropped
// calls, through to the buyer. The reply is billed, so it tells SDK retry
// loops not to re-send it (X-Should-Retry: false) and is kept for the id-less
// retry dedupe like a delivered 2xx.
func (s *Server) passThroughBilledToolCallsDropped(w http.ResponseWriter, r *http.Request, resp *http.Response, subject usageSubject, body []byte, promptEstimate, maxUsageTokens, maxTokens int64, window string) {
	prompt, completion, source := promptEstimate, int64(0), "gateway_estimated"
	if usage, ok, err := usageFromJSON(body, maxUsageTokens, maxTokens); ok && err == nil {
		usage = relayBlindBoundSettlementUsage(r, usage)
		prompt, completion, source = usage.PromptTokens, usage.CompletionTokens, "provider_reported"
		if demand := demandTelemetryFromContext(r.Context()); demand != nil {
			demand.setTokenUsage(usage)
		}
	}
	finality := coordinatorNonStreamingSettlementFinality(resp, s.settlementFinalityBinding(r, subject))
	if finality.Reason != missingSettlementFinalityTrailer || !s.settleMissingFinalityTrailerAsObserve(r, subject, prompt, completion, maxUsageTokens, source, toolCallsDroppedCode, window, resp) {
		if !s.settleBeforeResponseWithFinality(w, r, subject, prompt, completion, maxUsageTokens, source, toolCallsDroppedCode, finality, resp.Header, false) {
			return
		}
	}
	copyReceiptEligibleHeadersWithoutPoolModelDisclosure(w.Header(), resp.Header)
	w.Header().Set("X-Request-ID", requestID(r))
	w.Header().Set("Content-Type", contentTypeOrJSON(resp.Header))
	w.Header().Set(shouldRetryHeader, "false")
	if sw, ok := unwrapStatusWriter(w); ok {
		sw.billedReply = true
	}
	w.WriteHeader(resp.StatusCode)
	_, _ = w.Write(body)
}

// shouldRetryHeader is the response header the OpenAI and Anthropic SDKs
// read before their status-based retry.
const shouldRetryHeader = "X-Should-Retry"

func isNullUsageProviderError(body []byte) bool {
	switch openAIErrorCode(body) {
	case "error_model_not_loaded", "error_context_exceeded", "error_queue_full", "error_internal", "malformed_json_response", "json_schema_validation_failed", "tool_selection_validation_failed":
		return true
	default:
		return false
	}
}

// isReceiptEligibleProviderErrorResponse keeps provider-reached context
// failures distinct from coordinator preflight rejections. Both use the
// canonical 413 context_exceeds_capacity envelope, so the error code alone is
// insufficient. Only the coordinator's provider attribution plus a complete
// zero-settled finality tuple proves that a provider ran and signed the
// receipt. Preflight 413s remain on the no-provider path even if an upstream
// mistakenly attaches a receipt-shaped header.
func isReceiptEligibleProviderErrorResponse(resp *http.Response, body []byte) bool {
	if isNullUsageProviderError(body) {
		return true
	}
	if resp == nil || resp.StatusCode != http.StatusRequestEntityTooLarge || openAIErrorCode(body) != "context_exceeds_capacity" {
		return false
	}
	if strings.TrimSpace(resp.Header.Get("X-MacProvider-Provider")) == "" || buyerVisibleReceiptHeader(resp.Header.Get("X-MacProvider-Receipt")) == "" {
		return false
	}
	finality := coordinatorSettlementFinalityFromHeaders(resp.Header)
	return finality.Action == settlementFinalityRefund && finality.Outcome == "zero_settled"
}

func contentEncodingSupported(values []string) bool {
	if len(values) == 0 {
		return true
	}
	normalized := strings.ToLower(strings.Join(values, ","))
	normalized = strings.Map(func(r rune) rune {
		if r == ' ' || r == '\t' || r == '\n' || r == '\r' {
			return -1
		}
		return r
	}, normalized)
	return normalized == "identity"
}

// coordinatorIdempotencyError detects coordinator-issued 409 responses
// that signal "no provider work happened, no charge due" — the two
// known cases for buyer-supplied Idempotency-Key:
//
//   - idempotency_key_replayed: same key + same body. The original
//     request already settled; the retry hit dedupe.
//   - idempotency_key_body_mismatch: same key + different body (buyer
//     error).
//
// In either case the gateway must refund the reservation it just
// made (the request never reached a provider) and pass the coord
// response through verbatim so the buyer sees the idempotency
// semantics, not an opaque 502. Closes #200.
func coordinatorIdempotencyError(status int, body []byte) bool {
	if status != http.StatusConflict {
		return false
	}
	switch openAIErrorCode(body) {
	case "idempotency_key_replayed", "idempotency_key_body_mismatch":
		return true
	}
	return false
}

func coordinatorPoolStateStaleError(status int, body []byte) bool {
	return status == http.StatusConflict && openAIErrorCode(body) == "pool_state_stale"
}

// coordinatorStructuredNoProviderNeedsSettlement detects a coordinator 503 that
// looks like clean capacity but cannot prove no provider work happened. Modern
// pre-dispatch capacity errors carry the positive no-prior-dispatch marker; a
// gateway retry that already saw provider-dispatched work carries the gateway
// prior-dispatch marker. Structured no_provider_available without the positive
// marker is therefore settled conservatively instead of refunded or converted
// into the wholesale 429 contract. The coordinator's 503
// tool_grammar_provider_unavailable (no serving provider parses the model's
// tool grammar, #2107) is the same pre-dispatch shape: a gateway retry can
// reach it after an earlier attempt credited a provider, so it needs the same
// positive proof before a refund.
func coordinatorStructuredNoProviderNeedsSettlement(status int, body []byte, h http.Header) bool {
	code := openAIErrorCode(body)
	noProvider := (status == http.StatusServiceUnavailable || status == http.StatusTooManyRequests) && code == "no_provider_available"
	grammarUnavailable := status == http.StatusServiceUnavailable && code == "tool_grammar_provider_unavailable"
	if !noProvider && !grammarUnavailable {
		return false
	}
	if strings.TrimSpace(h.Get(gatewayPriorProviderDispatchHeader)) != "" {
		return true
	}
	return strings.TrimSpace(h.Get(settlementNoPriorDispatchHeader)) == ""
}

// coordinatorPreDispatchNoChargeError detects a coordinator 5xx emitted
// BEFORE any provider was dispatched, where no inference ran and the buyer
// must not be charged. The one case today is route_snapshot_failed — the
// SPEC-022 durable route-snapshot write failing: the coordinator
// (internal/buyer/route_snapshot.go) writes it via plain writeError with a
// 500 and NO settlement finality headers, i.e. no provider was invoked.
//
// Without this the gateway's generic upstream-error path settles the
// reservation on the prompt estimate — shouldRefundLegacyPreStreamProvider502
// only refunds 502s — debiting the buyer for a request that never reached a
// provider. Routing it through
// passThroughNoProviderCoordinatorError refunds the reservation, writes a
// 0-token refunded audit row, and passes the coordinator body through
// verbatim — identical to the 404 / idempotency / tier-2-policy no-provider
// cases. Applies to both streaming and non-streaming buyer requests.
//
// Gated on the absence of settlement finality headers so that if a future
// coordinator ever attaches finality to this code, the finality-policy path
// handles it instead.
//
// Two independent proofs are required before refunding, because a
// route_snapshot_failed can be terminal AFTER real provider work that observe
// settlement mode credits:
//   - the coordinator's POSITIVE X-MacProvider-Settlement-No-Prior-Dispatch
//     marker, present ONLY when this is the genuine first route-snapshot
//     attempt of the request (no coordinator-internal prior dispatch). Its
//     ABSENCE — a legacy/rolled-back coordinator, or an internal-failover
//     response — disqualifies the refund; and
//   - the caller's `!priorProviderDispatch` gate, which covers a
//     route_snapshot_failed the gateway reached only AFTER retrying a prior
//     provider-dispatched 502 across separate coordinator requests.
//
// Requiring the positive marker (rather than the absence of a negative one)
// makes a gateway-first deploy / coordinator rollback safe: no marker →
// settle-on-estimate, never a wrongful refund. This predicate certifies the
// response shape + the coordinator marker; the caller certifies no cross-retry
// dispatch.
func coordinatorPreDispatchNoChargeError(status int, body []byte, h http.Header) bool {
	if status != http.StatusInternalServerError || hasAnySettlementFinalityHeader(h) {
		return false
	}
	if strings.TrimSpace(h.Get(settlementNoPriorDispatchHeader)) == "" {
		return false
	}
	return openAIErrorCode(body) == "route_snapshot_failed"
}

func coordinatorValidationError(status int, body []byte) bool {
	if status < 400 || status >= 500 {
		return false
	}
	if status == http.StatusConflict {
		return coordinatorPoolStateStaleError(status, body)
	}
	if status == http.StatusNotFound {
		return false
	}
	return openAIErrorCode(body) != ""
}

func coordinatorTier2PolicyError(status int, body []byte) bool {
	code := openAIErrorCode(body)
	switch code {
	case "tier2_hash_verified_required", "tier2_hash_mismatch", "tier2_encrypted_leg_required", "tier2_attestation_required":
		return status == http.StatusServiceUnavailable
	case "tier2_hard_pin_predicate_failed":
		return status == http.StatusBadRequest
	default:
		return false
	}
}

// isCoordinatorChatRetryEligible returns true when the coordinator response
// indicates the request MAY succeed on a retry. Transient provider transport
// failures (502) use the shared retry loop whenever retry_503.enabled is on;
// coordinator capacity-empty 503s are additionally gated by
// retry_503.retry_no_provider_available so operators can avoid amplifying an
// empty provider pool.
func isCoordinatorChatRetryEligible(status int, body []byte, header http.Header, cfg config.Retry503Config) bool {
	if isCoordinatorRouteSnapshotPressure(status, body, header) {
		return false
	}
	if cfg.RetryNoProviderAvailable && isCoordNoProviderAvailable(status, body) {
		return true
	}
	return isCoordTransientProvider502(status, body)
}

func isCoordinatorRouteSnapshotPressure(status int, body []byte, header http.Header) bool {
	return isCoordNoProviderAvailable503(status, body) && strings.TrimSpace(header.Get(routeSnapshotPressureHeader)) != ""
}

// isCoordTransientProvider502 returns true for coordinator 502 responses that
// signal provider disconnect / relay failure rather than billable inference
// faults. Mirrors the buyer-visible codes written on ErrRelayClosed and
// wsForwardProviderDisconnected paths in phase4-coordinator buyer/server.go.
func isCoordTransientProvider502(status int, body []byte) bool {
	if status != http.StatusBadGateway {
		return false
	}
	if isNullUsageProviderError(body) {
		return false
	}
	if coordinatorTier2PolicyError(status, body) {
		return false
	}
	code := openAIErrorCode(body)
	switch code {
	case "provider_error", "provider_failed", "provider_disconnected", "":
		return true
	default:
		return false
	}
}

// isCoordCapacityShed429 reports the coordinator's SPEC-006 §7.8 capacity
// shed: the model has serving-capable supply but every provider is full. It
// is a pre-dispatch outcome like the 503 it replaced (#1906): no inference
// ran, so it refunds under the same no-prior-dispatch proof and passes
// through to every buyer as a retryable 429 with the gateway Retry-After.
// capacityShed429CapabilityHeader tells the coordinator that this gateway
// handles the capacity 429 (isCoordCapacityShed429). A coordinator answers a
// capacity shed with the pre-#1906 503 to any caller that does not send it,
// so a coordinator deployed before this gateway keeps the old contract.
const capacityShed429CapabilityHeader = "X-MacProvider-Capacity-Shed-429"

// advertiseCapacityShed429 is called next to every setCoordinatorChatContext
// (TestEveryCoordinatorChatBuilderAdvertisesCapacityShed429).
func advertiseCapacityShed429(h http.Header) {
	h.Set(capacityShed429CapabilityHeader, "1")
}

func isCoordCapacityShed429(status int, body []byte) bool {
	return status == http.StatusTooManyRequests && openAIErrorCode(body) == "no_provider_available"
}

// isCoordNoProviderAvailable is a coordinator no-provider outcome in either
// form: the 503 (no serving-capable supply) or the capacity-shed 429.
func isCoordNoProviderAvailable(status int, body []byte) bool {
	return isCoordNoProviderAvailable503(status, body) || isCoordCapacityShed429(status, body)
}

// isCoordNoProviderAvailable503 returns true when the coordinator's
// response indicates the request MAY succeed on a retry — i.e. the
// provider pool was momentarily busy. It intentionally does NOT
// retry:
//   - null-usage provider errors (billable failures)
//   - tier2 policy errors (permanent for this request)
//   - any 5xx other than 503
func isCoordNoProviderAvailable503(status int, body []byte) bool {
	if status != http.StatusServiceUnavailable {
		return false
	}
	if len(bytes.TrimSpace(body)) == 0 {
		return true
	}
	var raw any
	if err := json.Unmarshal(body, &raw); err != nil {
		return true
	}
	if isNullUsageProviderError(body) {
		return false
	}
	if coordinatorTier2PolicyError(status, body) {
		return false
	}
	code := openAIErrorCode(body)
	return code == "" || code == "no_provider_available"
}

func openAIErrorCode(body []byte) string {
	var envelope struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil {
		return ""
	}
	return strings.TrimSpace(envelope.Error.Code)
}

// openAIErrorRetryable extracts the coordinator's own retryable verdict from
// a forwarded error body (finding H1: when the gateway passes a coordinator
// error body through verbatim, it must preserve the coordinator's retryable
// value rather than drop it or recompute a possibly-stale one). ok is false
// when the body does not parse or omits the field, in which case callers
// should fall back to gatewayRetryable(openAIErrorCode(body)).
func openAIErrorRetryable(body []byte) (value bool, ok bool) {
	var envelope struct {
		Error struct {
			Retryable *bool `json:"retryable"`
		} `json:"error"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil || envelope.Error.Retryable == nil {
		return false, false
	}
	return *envelope.Error.Retryable, true
}

// coordinatorErrorRetryable resolves the retryable value for a forwarded
// coordinator error body: preserve the coordinator's own verdict when the
// body carries one, else classify by code using the same rule the gateway
// applies to its own generated errors.
func coordinatorErrorRetryable(status int, body []byte) bool {
	if v, ok := openAIErrorRetryable(body); ok {
		return v
	}
	if len(bytes.TrimSpace(body)) == 0 && status == http.StatusServiceUnavailable {
		return gatewayRetryable("no_provider_available")
	}
	return gatewayRetryable(openAIErrorCode(body))
}

func (s *Server) settleBeforeResponse(w http.ResponseWriter, r *http.Request, subject usageSubject, prompt, completion, maxTotal int64, source, outcome string) bool {
	if err := s.settleRequest(r, subject, prompt, completion, maxTotal, source, outcome); err != nil {
		slog.Error("gateway settlement failed before response", "request_id", requestID(r), "account_id", subject.AccountID, "source", source, "outcome", outcome, "error", err)
		s.refundWalletAwareReservation(subject, requestID(r))
		writeError(w, http.StatusInternalServerError, "server_error", "settlement_failed", "Could not settle usage")
		return false
	}
	return true
}

func (s *Server) settleBeforeResponseWithCoordinatorFinality(w http.ResponseWriter, r *http.Request, subject usageSubject, prompt, completion, maxTotal int64, source, outcome string, h http.Header) bool {
	return s.settleBeforeResponseWithCoordinatorFinalityPolicy(w, r, subject, prompt, completion, maxTotal, source, outcome, h, false)
}

func (s *Server) settleBeforeStreamingResponseWithCoordinatorFinality(w http.ResponseWriter, r *http.Request, subject usageSubject, prompt, completion, maxTotal int64, source, outcome string, h http.Header) bool {
	return s.settleBeforeResponseWithCoordinatorFinalityPolicy(w, r, subject, prompt, completion, maxTotal, source, outcome, h, true)
}

func (s *Server) nudgeBoundSettlementReconciler(r *http.Request, subject usageSubject, maxTotal int64, h http.Header, reservationWindow string, candidateSaved bool) {
	if !candidateSaved || strings.TrimSpace(h.Get(coordinatorInternalRequestIDHeader)) == "" {
		return
	}
	if reservationWindow == "" && !subject.ReservationCreatedAt.IsZero() {
		reservationWindow = subject.ReservationCreatedAt.UTC().Format("2006-01-02")
	}
	s.nudgeSettlementReconciler(storage.ActiveReservation{
		AccountID:       subject.AccountID,
		RequestID:       requestID(r),
		WalletSessionID: subject.WalletSessionID,
		WindowDate:      reservationWindow,
		ReservedTokens:  maxTotal,
		CreatedAt:       subject.ReservationCreatedAt,
		RelayBlind:      relayBlindMetadataFor(r),
	})
}

func (s *Server) settleBeforeResponseWithCoordinatorFinalityPolicy(w http.ResponseWriter, r *http.Request, subject usageSubject, prompt, completion, maxTotal int64, source, outcome string, h http.Header, boundHold bool) bool {
	return s.settleBeforeResponseWithFinality(w, r, subject, prompt, completion, maxTotal, source, outcome, coordinatorSettlementFinalityForRequest(h, relayBlindExecutionFor(r) != nil), h, boundHold)
}

// settleBeforeResponseWithFinality settles a response from an already-parsed
// coordinator finality; h still supplies the coordinator request binding.
func (s *Server) settleBeforeResponseWithFinality(w http.ResponseWriter, r *http.Request, subject usageSubject, prompt, completion, maxTotal int64, source, outcome string, finality coordinatorSettlementFinality, h http.Header, boundHold bool) bool {
	switch finality.Action {
	case settlementFinalityLegacy:
		return s.settleBeforeResponse(w, r, subject, prompt, completion, maxTotal, source, outcome)
	case settlementFinalityDebit:
		holdCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if !s.boundStreamingSettlementHoldWithCandidate(holdCtx, r, subject, finality, h,
			prompt, completion, maxTotal, source, outcome, "") {
			writeError(w, http.StatusInternalServerError, "server_error", "settlement_failed", "Could not settle usage")
			return false
		}
		markVerifiedUsage(r, source, outcome)
		slog.Info("gateway deferred verified buyer settlement to SPEC-022 reconciler",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"settlement_outcome", finality.Outcome,
			"settlement_reason", finality.Reason,
			"settlement_hold_bound", boundHold,
		)
		return true
	case settlementFinalityRefund:
		if err := s.refundWalletAwareReservation(subject, requestID(r)); err != nil && !errors.Is(err, storage.ErrReservationNotFound) {
			slog.Error("gateway settlement refund failed before response",
				"request_id", requestID(r),
				"account_id", subject.AccountID,
				"settlement_outcome", finality.Outcome,
				"settlement_reason", finality.Reason,
				"error", err,
			)
			writeError(w, http.StatusInternalServerError, "server_error", "settlement_failed", "Could not settle usage")
			return false
		}
		markDemandSettlement(r, prompt, completion, outcome)
		return true
	case settlementFinalityHold:
		holdCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if !s.boundStreamingSettlementHoldWithCandidate(holdCtx, r, subject, finality, h,
			prompt, completion, maxTotal, source, outcome, "") {
			writeError(w, http.StatusInternalServerError, "server_error", "settlement_failed", "Could not settle usage")
			return false
		}
		slog.Info("gateway deferred buyer settlement pending coordinator receipt finality",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"settlement_outcome", finality.Outcome,
			"settlement_reason", finality.Reason,
			"settlement_hold_bound", boundHold,
		)
		return true
	default:
		return s.settleBeforeResponse(w, r, subject, prompt, completion, maxTotal, source, outcome)
	}
}

func (s *Server) settleStreamingAfterCommitWithCoordinatorFinality(r *http.Request, subject usageSubject, prompt, completion, maxTotal int64, source, outcome, reservationWindow string, resp *http.Response) {
	finality := coordinatorStreamingSettlementFinality(resp, s.settlementFinalityBinding(r, subject))
	if finality.Reason == missingSettlementFinalityTrailer {
		fallbackOutcome := outcome
		if fallbackOutcome == "ok" {
			fallbackOutcome = "unverified_streaming"
		}
		if s.settleMissingFinalityTrailerAsObserve(r, subject, prompt, completion, maxTotal, source, fallbackOutcome, reservationWindow, resp) {
			return
		}
	}
	switch finality.Action {
	case settlementFinalityLegacy:
		if outcome == "ok" {
			outcome = "unverified_streaming"
		}
		s.settleAfterCommit(r, subject, prompt, completion, maxTotal, source, outcome, reservationWindow)
	case settlementFinalityDebit:
		s.markStreamingSettlementHoldForReconciliation(r, subject, finality, resp.Header,
			prompt, completion, maxTotal, source, outcome, reservationWindow)
	case settlementFinalityRefund:
		if err := s.refundWalletAwareReservation(subject, requestID(r)); err != nil && !errors.Is(err, storage.ErrReservationNotFound) {
			slog.Error("gateway streaming settlement refund failed after coordinator receipt finality",
				"request_id", requestID(r),
				"account_id", subject.AccountID,
				"settlement_outcome", finality.Outcome,
				"settlement_reason", finality.Reason,
				"error", err,
			)
		}
		markDemandSettlement(r, prompt, completion, outcome)
	case settlementFinalityHold:
		// A facade may finish before HTTP EOF makes trailers available. Keep
		// receipt authority in the reconciler; missing finality is not a debit.
		holdCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		reconcileOutcome := outcome
		if reconcileOutcome == "ok" {
			reconcileOutcome = "unverified_streaming"
		}
		if !s.boundStreamingSettlementHoldWithCandidate(holdCtx, r, subject, finality, resp.Header,
			prompt, completion, maxTotal, source, reconcileOutcome, reservationWindow) {
			slog.Error("gateway failed to persist streaming settlement hold after coordinator finality",
				"request_id", requestID(r),
				"account_id", subject.AccountID,
				"settlement_outcome", finality.Outcome,
				"settlement_reason", finality.Reason,
			)
		}
	default:
		s.settleAfterCommit(r, subject, prompt, completion, maxTotal, source, outcome, reservationWindow)
	}
}

// settleMissingFinalityTrailerAsObserve handles finality trailers that were
// declared but did not arrive (or, non-streaming, failed their MAC). It saves
// a fallback candidate and, only when the coordinator's request-scoped
// finality lookup says the attempt ran in observe mode, settles it as legacy
// accounting and returns true. Otherwise the caller holds.
func (s *Server) settleMissingFinalityTrailerAsObserve(r *http.Request, subject usageSubject, prompt, completion, maxTotal int64, source, outcome, reservationWindow string, resp *http.Response) bool {
	if subject.ReservationCreatedAt.IsZero() || !coordinatorHeadersPermitObserveFallback(resp.Header) {
		return false
	}
	if reservationWindow == "" {
		reservationWindow = subject.ReservationCreatedAt.UTC().Format("2006-01-02")
	}
	candidate := storage.SettlementFallbackCandidate{
		RequiredInternalRequestID: strings.TrimSpace(resp.Header.Get(coordinatorInternalRequestIDHeader)),
		AccountID:                 subject.AccountID, RequestID: requestID(r), ReservationCreatedAt: subject.ReservationCreatedAt,
		WalletSessionID: subject.WalletSessionID, DemoIdentity: subject.DemoIdentity, DemoTokenHash: subject.DemoTokenHash,
		WindowDate: reservationWindow, PromptTokens: prompt, CompletionTokens: completion,
		MaxTotalTokens: maxTotal, TokenSource: source, Outcome: outcome,
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	err := s.store.SaveSettlementFallbackCandidate(ctx, candidate)
	cancel()
	if err != nil {
		slog.Error("gateway could not persist unknown-mode settlement candidate", "request_id", requestID(r), "error", err)
		return false
	}
	if !s.resolveMissingFinalityAsObserve(r, subject, resp) {
		return false
	}
	ctx, cancel = context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := s.settleObserveFallbackCandidate(ctx, candidate); err != nil {
		slog.Error("gateway deferred observe fallback to durable reconciliation", "request_id", requestID(r), "error", err)
	}
	markDemandSettlement(r, prompt, completion, outcome)
	return true
}

// Only request-scoped coordinator authority can release an unknown-mode hold
// into legacy accounting. Use the local usage tuple, not receipt-only totals.
func (s *Server) resolveMissingFinalityAsObserve(r *http.Request, subject usageSubject, resp *http.Response) bool {
	internalRequestID := strings.TrimSpace(resp.Header.Get(coordinatorInternalRequestIDHeader))
	if subject.ReservationCreatedAt.IsZero() || s.cfg.Coordinator.OperatorURL == "" || internalRequestID == "" {
		return false
	}
	if !coordinatorHeadersPermitObserveFallback(resp.Header) {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	finality, found, err := s.fetchCoordinatorRequestSettlementFinality(ctx, storage.ActiveReservation{
		AccountID: subject.AccountID, RequestID: requestID(r), CreatedAt: subject.ReservationCreatedAt,
	}, internalRequestID)
	if err != nil || !found || finality.RequestID != requestID(r) || finality.RequiredInternalRequestID != internalRequestID {
		return false
	}
	return coordinatorObserveFallbackAllowed(finality)
}

// knownSettlementPolicyVersion reports whether a coordinator route-snapshot
// policy version is one this gateway settles.
func knownSettlementPolicyVersion(version string) bool {
	return version == settlementPolicyVersion || version == legacySettlementPolicyVersion || version == settlementPolicyVersionV2
}

func coordinatorHeadersPermitObserveFallback(h http.Header) bool {
	mode := strings.TrimSpace(h.Get(settlementModeHeader))
	policy := strings.TrimSpace(h.Get(settlementPolicyVersionHeader))
	return (mode == "" || mode == "observe") &&
		(policy == "" || knownSettlementPolicyVersion(policy))
}

func (s *Server) markStreamingSettlementHoldForReconciliation(r *http.Request, subject usageSubject, finality coordinatorSettlementFinality,
	h http.Header, prompt, completion, maxTotal int64, source, outcome, reservationWindow string,
) {
	holdCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	candidateSaved := s.persistSettlementReconcileCandidate(holdCtx, r, subject, finality, h,
		prompt, completion, maxTotal, source, outcome, reservationWindow)
	if err := s.holdWalletAwareReservation(holdCtx, subject, requestID(r)); err != nil {
		if errors.Is(err, storage.ErrReservationNotFound) || errors.Is(err, storage.ErrReservationTerminal) {
			slog.Info("gateway skipped streaming settlement hold after coordinator finality because reservation is not active",
				"request_id", requestID(r),
				"account_id", subject.AccountID,
				"settlement_outcome", finality.Outcome,
				"settlement_reason", finality.Reason,
				"error", err,
			)
			return
		}
		slog.Error("gateway failed to mark streaming settlement hold after coordinator finality",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"settlement_outcome", finality.Outcome,
			"settlement_reason", finality.Reason,
			"error", err,
		)
		if subject.WalletSessionID != "" {
			if quarantineErr := s.store.QuarantineWalletSessionReservation(context.Background(), subject.AccountID, subject.WalletSessionID, requestID(r), s.now().UTC()); quarantineErr != nil &&
				!errors.Is(quarantineErr, storage.ErrReservationNotFound) && !errors.Is(quarantineErr, storage.ErrReservationTerminal) {
				slog.Error("gateway failed to quarantine wallet-session reservation after settlement hold marker failure",
					"request_id", requestID(r),
					"account_id", subject.AccountID,
					"wallet_session_id", subject.WalletSessionID,
					"settlement_outcome", finality.Outcome,
					"settlement_reason", finality.Reason,
					"error", quarantineErr,
				)
			}
			return
		}
		if refundErr := s.refundWalletAwareReservation(subject, requestID(r)); refundErr != nil && !errors.Is(refundErr, storage.ErrReservationNotFound) && !errors.Is(refundErr, storage.ErrReservationTerminal) {
			slog.Error("gateway failed to refund streaming reservation after settlement hold marker failure",
				"request_id", requestID(r),
				"account_id", subject.AccountID,
				"settlement_outcome", finality.Outcome,
				"settlement_reason", finality.Reason,
				"error", refundErr,
			)
		}
		return
	}
	slog.Info("gateway deferred verified streaming buyer settlement to SPEC-022 reconciler",
		"request_id", requestID(r),
		"account_id", subject.AccountID,
		"settlement_outcome", finality.Outcome,
		"settlement_reason", finality.Reason,
	)
	markDemandSettlement(r, prompt, completion, outcome)
	s.nudgeBoundSettlementReconciler(r, subject, maxTotal, h, reservationWindow, candidateSaved)
}

func (s *Server) boundStreamingSettlementHoldWithCandidate(ctx context.Context, r *http.Request, subject usageSubject,
	finality coordinatorSettlementFinality, h http.Header, prompt, completion, maxTotal int64, source, outcome, reservationWindow string,
) bool {
	candidateSaved := s.persistSettlementReconcileCandidate(ctx, r, subject, finality, h,
		prompt, completion, maxTotal, source, outcome, reservationWindow)
	holdBound := s.boundStreamingSettlementHold(ctx, r, subject, finality)
	if holdBound {
		markDemandSettlement(r, prompt, completion, outcome)
		s.nudgeBoundSettlementReconciler(r, subject, maxTotal, h, reservationWindow, candidateSaved)
	}
	return holdBound
}

// holdBodyReadFailure holds a body_read_failed reservation for the
// reconciler, but only when the reconciler can resolve it: the coordinator's
// internal request id binds the candidate and the candidate was persisted.
// Otherwise the hold could never be settled or aged out (the reconciler keeps
// an unbound hold forever), so it reports false and the caller falls back to
// the pre-F-1 refund, logged as an error.
func (s *Server) holdBodyReadFailure(r *http.Request, subject usageSubject, promptEstimate, maxUsageTokens int64, resp *http.Response) bool {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	finality := missingSettlementFinality(s.settlementFinalityBinding(r, subject), "body read failed", "body_read_failed")
	if strings.TrimSpace(resp.Header.Get(coordinatorInternalRequestIDHeader)) == "" ||
		!s.persistSettlementReconcileCandidate(ctx, r, subject, finality, resp.Header,
			promptEstimate, 0, maxUsageTokens, "gateway_estimated", bodyReadFailedOutcome, "") {
		slog.Error("gateway refunded a body_read_failed response it cannot bind for reconciliation; the coordinator may have credited the provider",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"coordinator_internal_request_id_present", strings.TrimSpace(resp.Header.Get(coordinatorInternalRequestIDHeader)) != "",
		)
		return false
	}
	if !s.boundStreamingSettlementHold(ctx, r, subject, finality) {
		slog.Error("gateway refunded a body_read_failed response whose settlement hold could not be persisted",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
		)
		return false
	}
	s.nudgeBoundSettlementReconciler(r, subject, maxUsageTokens, resp.Header, "", true)
	return true
}

func (s *Server) persistSettlementReconcileCandidate(ctx context.Context, r *http.Request, subject usageSubject,
	finality coordinatorSettlementFinality, h http.Header, prompt, completion, maxTotal int64, source, outcome, reservationWindow string,
) bool {
	if subject.ReservationCreatedAt.IsZero() {
		slog.Error("gateway could not persist current-attempt settlement binding",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"settlement_outcome", finality.Outcome,
			"settlement_reason", finality.Reason,
			"error", "reservation creation time is unavailable",
		)
		return false
	}
	if reservationWindow == "" && !subject.ReservationCreatedAt.IsZero() {
		reservationWindow = subject.ReservationCreatedAt.UTC().Format("2006-01-02")
	}
	candidate := storage.SettlementFallbackCandidate{
		AccountID:                 subject.AccountID,
		RequestID:                 requestID(r),
		RequiredInternalRequestID: strings.TrimSpace(h.Get(coordinatorInternalRequestIDHeader)),
		ReservationCreatedAt:      subject.ReservationCreatedAt,
		WalletSessionID:           subject.WalletSessionID,
		DemoIdentity:              subject.DemoIdentity,
		DemoTokenHash:             subject.DemoTokenHash,
		WindowDate:                reservationWindow,
		PromptTokens:              prompt,
		CompletionTokens:          completion,
		MaxTotalTokens:            maxTotal,
		TokenSource:               source,
		Outcome:                   outcome,
	}
	if err := s.store.SaveSettlementFallbackCandidate(ctx, candidate); err != nil {
		slog.Error("gateway could not persist current-attempt settlement binding",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"settlement_outcome", finality.Outcome,
			"settlement_reason", finality.Reason,
			"error", err,
		)
		return false
	}
	return true
}

func (s *Server) boundStreamingSettlementHold(ctx context.Context, r *http.Request, subject usageSubject, finality coordinatorSettlementFinality) bool {
	now := s.now()
	deadline := time.Time{}
	if finality.PendingDeadlineUnixMS > 0 {
		deadline = time.UnixMilli(finality.PendingDeadlineUnixMS).UTC()
	}
	if !deadline.IsZero() && !deadline.After(now) {
		deadline = now.Add(settlementHoldFallbackTTL).UTC()
		slog.Info("gateway bounded streaming settlement hold with expired coordinator receipt deadline to local fallback deadline",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"settlement_outcome", finality.Outcome,
			"settlement_reason", finality.Reason,
			"settlement_pending_deadline_unix_ms", finality.PendingDeadlineUnixMS,
			"settlement_fallback_deadline_unix_ms", deadline.UnixMilli(),
		)
	}
	if deadline.IsZero() {
		deadline = now.Add(settlementHoldFallbackTTL).UTC()
		slog.Info("gateway bounded streaming settlement hold to local fallback deadline",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"settlement_outcome", finality.Outcome,
			"settlement_reason", finality.Reason,
			"settlement_pending_deadline_unix_ms", finality.PendingDeadlineUnixMS,
			"settlement_fallback_deadline_unix_ms", deadline.UnixMilli(),
		)
	}
	if err := s.holdWalletAwareReservation(ctx, subject, requestID(r)); err != nil && !errors.Is(err, storage.ErrReservationNotFound) && !errors.Is(err, storage.ErrReservationTerminal) {
		slog.Error("gateway streaming settlement hold marker failed",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"settlement_outcome", finality.Outcome,
			"settlement_reason", finality.Reason,
			"settlement_pending_deadline_unix_ms", finality.PendingDeadlineUnixMS,
			"error", err,
		)
		return false
	}
	if err := s.store.ClampReservationExpiry(ctx, subject.AccountID, requestID(r), deadline); err != nil && !errors.Is(err, storage.ErrReservationNotFound) && !errors.Is(err, storage.ErrReservationTerminal) {
		slog.Error("gateway streaming settlement hold deadline clamp failed",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"settlement_outcome", finality.Outcome,
			"settlement_reason", finality.Reason,
			"settlement_pending_deadline_unix_ms", finality.PendingDeadlineUnixMS,
			"error", err,
		)
		return false
	}
	// A verified finality is a routine deferral to the receipt deadline, not
	// a fault hold; the log says so (#1750). The stored state is the same.
	message := "gateway bounded streaming buyer settlement hold to receipt deadline"
	if finality.Action == settlementFinalityDebit {
		message = "gateway deferred verified streaming buyer settlement to receipt deadline (routine deferral, not a fault)"
	}
	slog.Info(message,
		"request_id", requestID(r),
		"account_id", subject.AccountID,
		"settlement_outcome", finality.Outcome,
		"settlement_reason", finality.Reason,
		"settlement_pending_deadline_unix_ms", finality.PendingDeadlineUnixMS,
		"settlement_hold_deadline_unix_ms", deadline.UnixMilli(),
	)
	return true
}

func coordinatorSettlementFinalityFromHeaders(h http.Header) coordinatorSettlementFinality {
	if !hasAnySettlementFinalityHeader(h) {
		return coordinatorSettlementFinality{Action: settlementFinalityLegacy}
	}
	mode := strings.TrimSpace(h.Get(settlementModeHeader))
	// "legacy" is a negotiating coordinator's signed tuple for an attempt
	// with no route snapshot: local accounting, as for observe mode.
	if mode == "observe" || mode == "legacy" {
		return coordinatorSettlementFinality{Action: settlementFinalityLegacy}
	}
	if mode != "enforce" {
		return coordinatorSettlementFinality{Action: settlementFinalityHold, Reason: "invalid_settlement_mode"}
	}
	policyVersion := strings.TrimSpace(h.Get(settlementPolicyVersionHeader))
	if !knownSettlementPolicyVersion(policyVersion) {
		return coordinatorSettlementFinality{Action: settlementFinalityHold, Reason: "invalid_settlement_policy_version"}
	}
	outcome := strings.TrimSpace(h.Get(settlementOutcomeHeader))
	if outcome == "" {
		return coordinatorSettlementFinality{Action: settlementFinalityHold, Reason: "missing_settlement_outcome"}
	}
	receiptResult := strings.TrimSpace(h.Get(settlementReceiptResultHeader))
	reason := strings.TrimSpace(h.Get(settlementReasonHeader))
	closed, closedOK := parseSettlementClosedHeader(h.Get(settlementClosedHeader))
	pendingDeadlineUnixMS := parseSettlementPendingDeadlineUnixMS(h.Get(settlementPendingUntilHeader))
	switch outcome {
	case "verified":
		if receiptResult == "valid" && closedOK && closed {
			return coordinatorSettlementFinality{Action: settlementFinalityDebit, Outcome: outcome, Reason: reason, PendingDeadlineUnixMS: pendingDeadlineUnixMS}
		}
		return coordinatorSettlementFinality{Action: settlementFinalityHold, Outcome: outcome, Reason: "verified_receipt_not_final", PendingDeadlineUnixMS: pendingDeadlineUnixMS}
	case "quarantined", "zero_settled", "overlap_blocked_terminal":
		if closedOK && closed && settlementRefundReceiptResultValid(outcome, receiptResult) {
			return coordinatorSettlementFinality{Action: settlementFinalityRefund, Outcome: outcome, Reason: reason, PendingDeadlineUnixMS: pendingDeadlineUnixMS}
		}
		return coordinatorSettlementFinality{Action: settlementFinalityHold, Outcome: outcome, Reason: "settlement_refund_tuple_incomplete", PendingDeadlineUnixMS: pendingDeadlineUnixMS}
	case "pending":
		return coordinatorSettlementFinality{Action: settlementFinalityHold, Outcome: outcome, Reason: reason, PendingDeadlineUnixMS: pendingDeadlineUnixMS}
	case relayBlindSettledOutcome:
		// SPEC-022 R-8.1: a request-agnostic reader never debits this outcome.
		// Only coordinatorSettlementFinalityForRequest, for a request this
		// gateway admitted as a relay-blind execution, turns it into a debit;
		// any other request that reports it is refunded.
		if receiptResult == "valid" && closedOK && closed {
			return coordinatorSettlementFinality{Action: settlementFinalityRefund, Outcome: outcome, Reason: "relay_blind_settlement_for_non_relay_blind_request", PendingDeadlineUnixMS: pendingDeadlineUnixMS}
		}
		return coordinatorSettlementFinality{Action: settlementFinalityHold, Outcome: outcome, Reason: "relay_blind_receipt_not_final", PendingDeadlineUnixMS: pendingDeadlineUnixMS}
	default:
		return coordinatorSettlementFinality{Action: settlementFinalityHold, Outcome: outcome, Reason: "unrecognized_settlement_outcome", PendingDeadlineUnixMS: pendingDeadlineUnixMS}
	}
}

// relayBlindSettledOutcome is the SPEC-022 R-14 payable outcome. It is never
// verified.
const relayBlindSettledOutcome = "relay_blind_settled"

// coordinatorSettlementFinalityForRequest applies SPEC-022 R-8.1 to a
// finality tuple for one request: relay_blind_settled final-debits only a
// request admitted as a relay-blind execution, and a relay-blind execution
// is never debited on a verified tuple (R-10.7) but held for review.
func coordinatorSettlementFinalityForRequest(h http.Header, relayBlind bool) coordinatorSettlementFinality {
	finality := coordinatorSettlementFinalityFromHeaders(h)
	if !relayBlind {
		return finality
	}
	switch finality.Outcome {
	case relayBlindSettledOutcome:
		if finality.Action == settlementFinalityRefund {
			finality.Action = settlementFinalityDebit
			finality.Reason = strings.TrimSpace(h.Get(settlementReasonHeader))
		}
	case "verified":
		if finality.Action == settlementFinalityDebit {
			finality.Action = settlementFinalityHold
			finality.Reason = "verified_finality_on_relay_blind_request"
		}
	}
	return finality
}

func hasAnySettlementFinalityHeader(h http.Header) bool {
	for _, header := range []string{
		settlementOutcomeHeader,
		settlementReceiptResultHeader,
		settlementReasonHeader,
		settlementClosedHeader,
		settlementModeHeader,
		settlementPolicyVersionHeader,
		settlementPendingUntilHeader,
	} {
		if strings.TrimSpace(h.Get(header)) != "" {
			return true
		}
	}
	return false
}

// hasSettlementFinalityTrailerDeclaration reports whether the response
// declared settlement finality trailers, in the Trailer header or (on a real
// net/http client response) as pre-populated resp.Trailer keys. A declared
// finality MAC alone counts: an intermediary that strips the tuple
// declarations but leaves the MAC's must not downgrade to legacy settlement.
func hasSettlementFinalityTrailerDeclaration(resp *http.Response) bool {
	if resp == nil {
		return false
	}
	if settlementFinalityMACDeclared(resp) {
		return true
	}
	for _, value := range resp.Header.Values("Trailer") {
		for _, name := range strings.Split(value, ",") {
			if isSettlementFinalityHeader(strings.TrimSpace(name)) {
				return true
			}
		}
	}
	for name := range resp.Trailer {
		if isSettlementFinalityHeader(name) {
			return true
		}
	}
	return false
}

func isSettlementFinalityHeader(name string) bool {
	switch strings.ToLower(strings.TrimSpace(name)) {
	case strings.ToLower(settlementOutcomeHeader),
		strings.ToLower(settlementReceiptResultHeader),
		strings.ToLower(settlementReasonHeader),
		strings.ToLower(settlementClosedHeader),
		strings.ToLower(settlementModeHeader),
		strings.ToLower(settlementPolicyVersionHeader),
		strings.ToLower(settlementPendingUntilHeader):
		return true
	default:
		return false
	}
}

func settlementRefundReceiptResultValid(outcome, receiptResult string) bool {
	switch outcome {
	case "zero_settled":
		return receiptResult == "valid"
	case "overlap_blocked_terminal":
		return receiptResult == "valid"
	case "quarantined":
		return receiptResult == "invalid" || receiptResult == "inconclusive"
	default:
		return false
	}
}

func parseSettlementClosedHeader(raw string) (bool, bool) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return false, false
	}
	closed, err := strconv.ParseBool(raw)
	return closed, err == nil
}

func parseSettlementPendingDeadlineUnixMS(raw string) int64 {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return 0
	}
	deadline, err := strconv.ParseInt(raw, 10, 64)
	if err != nil || deadline <= 0 {
		return 0
	}
	return deadline
}

func (s *Server) settleAfterCommit(r *http.Request, subject usageSubject, prompt, completion, maxTotal int64, source, outcome, reservationWindow string) {
	// WINDOW: use the reservation window captured at admission time (not
	// s.now()) so a stream that crosses UTC midnight settles against the SAME
	// daily quota window the buyer's reservation was made against. ISS-187 R1
	// architect+code MAJOR.
	//
	// Hoisted above the settle attempt by #763 so the journal record and the
	// § 17.7 fallback below share ONE value. A journal record carrying a
	// different window than the fallback would re-drive into an
	// ErrUsageEventConflict against the row the fallback wrote.
	window := reservationWindow
	if window == "" {
		window = s.now().UTC().Format("2006-01-02")
	}
	// ARM (#763 / seam finding P1-2): durably record the money effect BEFORE
	// attempting it. Everything below this line — the settle, the fallback,
	// the refund — can fail logically, crash the process, or lose power; the
	// effect record survives all three and the recovery pass
	// (settlement_journal_recovery.go) re-drives it.
	//
	// The reservation is the PRE-DISPATCH arm and already exists, so v1
	// journals only this after-commit effect: it is the single point where
	// the buyer has been served and the durable bill has not been written.
	journalKey := journal.Key{
		AccountID: subject.AccountID,
		RequestID: requestID(r),
		Effect:    journal.EffectSettle,
	}
	armed := true
	if journalErr := s.journal.WriteEffect(journal.Record{
		RelayBlind:       relayBlindMetadataFor(r),
		AccountID:        journalKey.AccountID,
		RequestID:        journalKey.RequestID,
		Effect:           journalKey.Effect,
		WindowDate:       window,
		PromptTokens:     prompt,
		CompletionTokens: completion,
		TotalTokens:      prompt + completion,
		MaxTotalTokens:   maxTotal,
		TokenSource:      source,
		Outcome:          outcome,
		DemoIdentity:     subject.DemoIdentity,
		DemoTokenHash:    subject.DemoTokenHash,
		FundingSource:    settlementFundingSource(subject),
		WalletSessionID:  subject.WalletSessionID,
	}); journalErr != nil {
		// FAIL-OPEN, deliberately. The buyer already has the bytes; refusing
		// to settle because the journal is unavailable would turn a
		// durability outage into a billing outage. The write-failure metric
		// and this log are the signal that recovery coverage is degraded for
		// this request. Pinned by TestSettlementJournal_WriteFailureDoesNotBlockSettle.
		armed = false
		slog.Error("gateway settlement journal effect write failed; settling anyway (recovery coverage lost for this request)",
			"request_id", journalKey.RequestID,
			"account_id", journalKey.AccountID,
			"source", source,
			"outcome", outcome,
			"error", journalErr,
		)
	}
	if err := s.settleRequest(r, subject, prompt, completion, maxTotal, source, outcome); err != nil {
		slog.Error("gateway settlement failed after response commit",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"source", source,
			"outcome", outcome,
			"error", err,
		)
		// SPEC-006 § 17.7 / issue #187: response bytes already flowed
		// to the buyer. The buyer MUST be debited and the audit row
		// (gateway-side usage_events) MUST exist regardless of why
		// SettleReservation failed (missing reservation, status
		// drift, transient DB error). Pre-#187 behavior fell back to
		// RefundReservation, silently losing the audit row and
		// undercharging the buyer.
		//
		// SCOPE: this fallback restores the BUYER-SIDE billing
		// invariant. The provider-credit / mirror path lives on the
		// COORDINATOR (per SPEC-005 § 10.3, "SPEC-005 does NOT read
		// SPEC-006 usage tables"; provider credit composes from
		// coordinator request_log), so the SPEC-005 mirror is
		// unaffected by this fix.
		//
		// The window is computed once above the arm — see the comment
		// there for why it is the admission-time window (#187) and why
		// it must be shared with the journal record (#763).
		ev := storage.UsageEvent{
			RelayBlind:       relayBlindMetadataFor(r),
			RequestID:        requestID(r),
			AccountID:        subject.AccountID,
			DemoIdentity:     subject.DemoIdentity,
			WindowDate:       window,
			PromptTokens:     prompt,
			CompletionTokens: completion,
			TotalTokens:      prompt + completion,
			TokenSource:      source,
			Outcome:          outcome,
			CreatedAt:        s.now(),
		}
		// SPEC-050-R008: keep the confirmed funding on the reservation even
		// though the settlement transaction that normally writes it failed.
		// If that cannot be made durable and the journal holds the effect,
		// leave the reservation and the effect for the journal recovery,
		// which settles with the funding atomically, rather than bill the
		// usage against the wrong quota now.
		if fundingErr := s.persistFundingSource(subject.AccountID, requestID(r), settlementFundingSource(subject)); fundingErr != nil && armed {
			slog.Error("gateway SPEC-006 § 17.7 fallback deferred to the settlement journal: allowance funding not durable",
				"request_id", requestID(r), "account_id", subject.AccountID, "error", fundingErr)
			return
		}
		if fallbackErr := s.store.EnsureUsageEvent(context.Background(), ev); fallbackErr != nil {
			// Both the normal settle path and the idempotent fallback
			// failed. Could be a genuine DB pathology OR (per #196 PK
			// collision territory) a cross-account request_id
			// collision detected via row-mismatch verify inside
			// EnsureUsageEvent. Log loudly and release the
			// reservation hold so the buyer's quota is not held
			// forever.
			//
			// #763: this branch does NOT seal. The effect record
			// armed above stays unsealed on purpose, so the
			// recovery pass re-drives it once the underlying
			// pathology clears. Pre-#763 the audit row was simply
			// lost here and operators had to reconcile from the
			// coordinator-side request_log; now that reconciliation
			// is deferred to the settlement journal, with the
			// request_log as the backstop for an effect that
			// eventually quarantines.
			slog.Error("gateway SPEC-006 § 17.7 fallback usage_events insert failed; audit row deferred to the settlement journal",
				"request_id", requestID(r),
				"account_id", subject.AccountID,
				"source", source,
				"outcome", outcome,
				"settle_error", err.Error(),
				"fallback_error", fallbackErr.Error(),
			)
			if subject.WalletSessionID != "" {
				if quarantineErr := s.store.QuarantineWalletSessionReservation(context.Background(), subject.AccountID, subject.WalletSessionID, requestID(r), s.now().UTC()); quarantineErr != nil &&
					!errors.Is(quarantineErr, storage.ErrReservationNotFound) && !errors.Is(quarantineErr, storage.ErrReservationTerminal) {
					slog.Error("gateway failed to quarantine wallet-session reservation after SPEC-006 fallback insert failure",
						"request_id", requestID(r),
						"account_id", subject.AccountID,
						"wallet_session_id", subject.WalletSessionID,
						"error", quarantineErr.Error(),
					)
				}
			} else {
				_ = s.refundWalletAwareReservation(subject, requestID(r))
			}
			return
		}
		// Fallback insert succeeded (or the row already existed via
		// race AND matches by full billing payload). The buyer is now
		// debited via usage_events.
		//
		// R3 architect MINOR: for demo-token requests, also write
		// the matching demo_usage_events row idempotently so the
		// demo-side audit trail required by SPEC-006 §4.5 / §14.3
		// stays consistent with the buyer-side usage_events row.
		// EnsureDemoUsageEvent is INSERT OR IGNORE on PK; a failure
		// here is non-fatal because the usage_events row above is the
		// load-bearing money-path record.
		if subject.DemoIdentity != "" {
			if demoErr := s.store.EnsureDemoUsageEvent(context.Background(), storage.DemoUsageEvent{
				RequestID:     requestID(r),
				ClientIP:      subject.DemoIdentity,
				DemoTokenHash: subject.DemoTokenHash,
				WindowDate:    window,
				TotalTokens:   prompt + completion,
				CreatedAt:     s.now(),
			}); demoErr != nil {
				slog.Warn("gateway SPEC-006 fallback demo_usage_events insert failed (usage_events row is OK)",
					"request_id", requestID(r),
					"account_id", subject.AccountID,
					"demo_identity", subject.DemoIdentity,
					"error", demoErr.Error(),
				)
			}
		}
		//
		// R2 architect MAJOR: release any still-active reservation
		// hold so DailyUsage doesn't double-count the buyer's quota
		// (sum of usage_events.total_tokens AND active
		// quota_reservations.reserved_tokens). RefundReservation is a
		// no-op when the reservation row is missing or already
		// terminal (which is the common case here — settle_error was
		// ErrReservationNotFound or status != 'active'); when the row
		// IS still active (e.g., settleRequest failed on a transient
		// DB error, leaving the reservation row in 'active' state),
		// the call releases the quota hold.
		var refundErr error
		if subject.WalletSessionID != "" {
			refundErr = s.sealWalletSessionUsageEvent(subject, requestID(r), prompt+completion)
		} else {
			refundErr = s.refundWalletAwareReservation(subject, requestID(r))
		}
		// SEAL (#763): the durable bill exists (usage_events) and the hold is
		// released, so the effect is complete and must never be re-driven.
		//
		// Sealing LAST — after the refund rather than immediately after
		// EnsureUsageEvent — keeps every crash window recoverable: a crash
		// before the seal re-drives into EnsureUsageEvent (payload matches →
		// nil) and RefundReservation (no-op), which is exactly this branch
		// again. Sealing before the refund would instead leave a quota hold
		// that only the reaper clears. And the seal is GATED on the refund
		// (audit R1, architect MEDIUM): sealing past a failed refund would
		// suppress recovery's retry and leave DailyUsage double-counting the
		// usage row plus the still-active hold until the reaper.
		if refundErr != nil && !errors.Is(refundErr, storage.ErrReservationNotFound) &&
			!errors.Is(refundErr, storage.ErrReservationTerminal) {
			slog.Warn("gateway settlement §17.7 refund failed; leaving journal effect unsealed for recovery",
				"request_id", requestID(r),
				"account_id", subject.AccountID,
				"error", refundErr.Error(),
			)
		} else if armed {
			s.sealSettlementEffect(journalKey, journal.SealUsageEvent)
		}
		slog.Warn("gateway settlement used SPEC-006 § 17.7 fallback usage_events insert (settle_path failure)",
			"request_id", requestID(r),
			"account_id", subject.AccountID,
			"outcome", outcome,
			"settle_error", err.Error(),
		)
		if demand := demandTelemetryFromContext(r.Context()); demand != nil {
			demand.markSettlement(prompt, completion, outcome)
		}
		return
	}
	// The normal path: SettleReservation wrote the usage_events row and
	// closed the reservation in one transaction. Seal the effect (#763).
	// A seal lost to a crash here is harmless: the re-drive finds the
	// reservation terminal, EnsureUsageEvent matches the row SettleReservation
	// already wrote, and the effect seals then — no second bill. That is what
	// TestSettlementJournal_SettleLandedButSealLost pins.
	if armed {
		s.sealSettlementEffect(journalKey, journal.SealSettled)
	}
}

func validConversationTag(tag string) bool {
	if len(tag) < 1 || len(tag) > 128 || strings.TrimSpace(tag) != tag {
		return false
	}
	for _, r := range tag {
		if r >= 'A' && r <= 'Z' || r >= 'a' && r <= 'z' || r >= '0' && r <= '9' {
			continue
		}
		switch r {
		case '.', '_', ':', '-':
			continue
		default:
			return false
		}
	}
	return true
}

// deriveConversationKey binds a conversation tag to the account and to the
// credential that sent it (usageSubject.CacheScope). Providers reuse cached
// prefixes only within one key, so holders of different API keys or wallet
// sessions on one account cannot read cache hits or timing off each other's
// prompts. Each field is length-prefixed so no two (account, scope, tag)
// triples hash the same input.
func (s *Server) deriveConversationKey(accountID, cacheScope, tag string) string {
	const domain = "spec006-v0.8-sticky-conversation-v2"
	mac := hmac.New(sha256.New, []byte(s.cfg.Auth.KeyHashSecret))
	for _, field := range []string{domain, accountID, cacheScope, tag} {
		var n [8]byte
		binary.BigEndian.PutUint64(n[:], uint64(len(field)))
		_, _ = mac.Write(n[:])
		_, _ = mac.Write([]byte(field))
	}
	return "conv:" + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

// prefixConversationTag derives the reserved auto.prefix.* tag from a chat
// messages slice. When a system/developer scaffold or non-empty tools array
// is present, the hash is that scaffold plus normalized tools (SPEC-006-R014)
// so unique user questions still share ConversationCache. Otherwise it is
// messages through the first role==user message (SPEC-006-R012). Malformed
// message objects are skipped. Returns "", false when no user message is found.
//
// The tag is: "auto.prefix." + hex(sha256(canonical)[:16]). Same scaffold+tools
// (or same first-user prefix when neither is present) ⇒ identical tag ⇒ same
// conv: key after deriveConversationKey, enabling provider ConversationCache
// hits without buyer X-MacProvider-Conversation or sticky routing.
func prefixConversationTag(messages []json.RawMessage, tools json.RawMessage) (string, bool) {
	var scaffold []json.RawMessage
	var prefixThroughUser []json.RawMessage
	foundUser := false
	for _, msg := range messages {
		var m struct {
			Role string `json:"role"`
		}
		if err := json.Unmarshal(msg, &m); err != nil {
			continue
		}
		if !foundUser {
			prefixThroughUser = append(prefixThroughUser, msg)
		}
		if strings.EqualFold(m.Role, "user") {
			foundUser = true
			continue
		}
		if !foundUser {
			scaffold = append(scaffold, msg)
		}
	}
	if !foundUser {
		return "", false
	}
	normalizedTools := normalizeAutoPrefixTools(tools)
	if len(scaffold) > 0 || len(normalizedTools) > 0 {
		canonical := struct {
			Scaffold []json.RawMessage `json:"scaffold"`
			Tools    json.RawMessage   `json:"tools,omitempty"`
		}{Scaffold: scaffold, Tools: normalizedTools}
		b, err := json.Marshal(canonical)
		if err != nil {
			return "", false
		}
		sum := sha256.Sum256(b)
		return "auto.prefix." + hex.EncodeToString(sum[:16]), true
	}
	b, err := json.Marshal(prefixThroughUser)
	if err != nil {
		return "", false
	}
	sum := sha256.Sum256(b)
	return "auto.prefix." + hex.EncodeToString(sum[:16]), true
}

// maxPromptCacheKeyBytes bounds the buyer prompt_cache_key (or /v1/messages
// metadata.user_id) that partitions the
// auto-prefix tag. Longer or non-string values are ignored, not rejected, so
// clients that send one keep working with the unpartitioned scaffold key.
const maxPromptCacheKeyBytes = 256

func promptCacheKeyString(raw json.RawMessage) string {
	var key string
	if len(bytes.TrimSpace(raw)) == 0 || json.Unmarshal(raw, &key) != nil {
		return ""
	}
	key = strings.TrimSpace(key)
	if len(key) > maxPromptCacheKeyBytes {
		return ""
	}
	return key
}

// partitionPrefixConversationTag folds a buyer prompt_cache_key into an
// auto.prefix.* tag. The result keeps the reserved auto.prefix. form.
func partitionPrefixConversationTag(tag, promptCacheKey string) string {
	if promptCacheKey == "" {
		return tag
	}
	sum := sha256.Sum256([]byte(tag + "\nprompt_cache_key\n" + promptCacheKey))
	return "auto.prefix." + hex.EncodeToString(sum[:16])
}

// partitionPrefixConversationTagByEndUser folds the OpenAI end-user id
// ("user") into an auto.prefix.* tag, so an app that serves many people
// through one key and names them keeps their cached prefixes apart. The
// label differs from the prompt_cache_key one, so equal values in the two
// fields give different tags.
func partitionPrefixConversationTagByEndUser(tag, endUser string) string {
	if endUser == "" {
		return tag
	}
	sum := sha256.Sum256([]byte(tag + "\nend_user\n" + endUser))
	return "auto.prefix." + hex.EncodeToString(sum[:16])
}

func normalizeAutoPrefixTools(tools json.RawMessage) json.RawMessage {
	trimmed := bytes.TrimSpace(tools)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil
	}
	var arr []json.RawMessage
	if err := json.Unmarshal(trimmed, &arr); err != nil || len(arr) == 0 {
		return nil
	}
	return trimmed
}

// chatConversationKey returns the gateway-internal conversation key to forward
// on the coordinator hop, isAutoPrefix indicating whether the key came from
// the SPEC-006-R012 auto-prefix path (cache only; MUST NOT activate sticky
// affinity), and invalidTag=true when the buyer supplied an invalid
// X-MacProvider-Conversation that MUST 400.
//
// Priority:
//  1. Sticky path (when routing.sticky_enabled=true): buyer tag wins when
//     valid AND coordinator sticky metadata agrees; invalid tag → invalidTag=true
//     (caller MUST 400, do NOT fall through to auto-prefix).
//     isAutoPrefix=false; caller sets X-MacProvider-Internal-Conv.
//  2. Auto-prefix (SPEC-006-R012 / R014): for authenticated non-demo
//     requests, derive a prefix-cache key from the system+tools scaffold
//     when present, else messages through the first user turn, so provider
//     ConversationCache can populate across unique questions. Does NOT
//     enable SPEC-004 sticky affinity; coordinator applySticky stays gated on
//     routing.sticky_enabled. isAutoPrefix=true; caller sets
//     X-MacProvider-Internal-Conv-Cache (coordinator reads for cache context,
//     skips applySticky/stickyStore). Demo MUST NOT receive a key.
//
// promptCacheKey is the buyer's OpenAI prompt_cache_key or /v1/messages
// metadata.user_id, already bounded by
// promptCacheKeyString. When present it partitions the auto-prefix tag
// (SPEC-006-R014): agent clients send one key per session, and sessions that
// share a scaffold must not share one provider conversation, which serializes
// their turns and evicts each other's prefix.
//
// endUser is the buyer's OpenAI "user" field, bounded like promptCacheKey. It
// partitions the auto-prefix tag as well. Every key is also scoped to the
// sending credential (subject.CacheScope) by deriveConversationKey.
func (s *Server) chatConversationKey(ctx context.Context, r *http.Request, subject usageSubject, demo bool, messages []json.RawMessage, tools json.RawMessage, promptCacheKey, endUser string) (key string, isAutoPrefix bool, invalidTag bool) {
	if s.cfg.Routing.StickyEnabled && !demo {
		if raw := r.Header.Get("X-MacProvider-Conversation"); raw != "" {
			tag := strings.TrimSpace(raw)
			if !validConversationTag(tag) {
				return "", false, true
			}
			if metadata, ok := s.coordinatorRoutingMetadata(ctx); ok && metadata.Sticky.Enabled && metadata.Sticky.TTLSeconds == s.cfg.Routing.StickyTTLS {
				return s.deriveConversationKey(subject.AccountID, subject.CacheScope, tag), false, false
			}
		}
	}
	// SPEC-006-R012: auto-prefix path. Applies when sticky did not produce a key
	// (including when sticky_enabled=false, which is the production default).
	// Demo traffic MUST NOT receive a prefix-cache key.
	// isAutoPrefix=true: the coordinator MUST NOT use this key for sticky
	// affinity (applySticky / stickyStore). It is forwarded via
	// X-MacProvider-Internal-Conv-Cache (not X-MacProvider-Internal-Conv) so
	// the coordinator sticky paths never see it.
	if !demo && subject.AccountID != "" && strings.TrimSpace(s.cfg.Auth.KeyHashSecret) != "" {
		if tag, ok := prefixConversationTag(messages, tools); ok {
			tag = partitionPrefixConversationTagByEndUser(partitionPrefixConversationTag(tag, promptCacheKey), endUser)
			return s.deriveConversationKey(subject.AccountID, subject.CacheScope, tag), true, false
		}
	}
	return "", false, false
}

func (s *Server) settleRequest(r *http.Request, subject usageSubject, prompt, completion, maxTotal int64, source, outcome string) error {
	markVerifiedUsage(r, source, outcome)
	settlement := storage.ReservationSettlement{
		RelayBlind: relayBlindMetadataFor(r),
		AccountID:  subject.AccountID, RequestID: requestID(r), PromptTokens: prompt, CompletionTokens: completion,
		MaxTotalTokens: maxTotal, TokenSource: source, Outcome: outcome, SettledAt: s.now(),
		FundingSource: settlementFundingSource(subject),
	}
	var err error
	if subject.DemoIdentity != "" {
		err = s.store.SettleDemoReservation(context.Background(), settlement, storage.DemoUsageEvent{
			RequestID: requestID(r), ClientIP: subject.DemoIdentity, DemoTokenHash: subject.DemoTokenHash, CreatedAt: s.now(),
		})
	} else if subject.WalletSessionID != "" {
		err = s.store.FinalizeWalletSessionReservation(context.Background(), storage.WalletSessionReservationSettlement{
			RelayBlind: relayBlindMetadataFor(r),
			SessionID:  subject.WalletSessionID, AccountID: subject.AccountID, RequestID: requestID(r),
			PromptTokens: prompt, CompletionTokens: completion, MaxTotalTokens: maxTotal,
			TokenSource: source, Outcome: outcome, SettledAt: s.now(),
		})
	} else {
		err = s.store.SettleReservation(context.Background(), settlement)
	}
	if err == nil {
		markDemandSettlement(r, prompt, completion, outcome)
	}
	return err
}

func markDemandSettlement(r *http.Request, prompt, completion int64, outcome string) {
	if demand := demandTelemetryFromContext(r.Context()); demand != nil {
		demand.markSettlement(prompt, completion, outcome)
	}
}

// markVerifiedUsage lets swarm budgets and rollups count this request's tokens.
// Call it only when the gateway settles the request itself, or when the
// coordinator reports a closed, valid receipt that the reconciler will debit.
func markVerifiedUsage(r *http.Request, source, outcome string) {
	if demand := demandTelemetryFromContext(r.Context()); demand != nil {
		demand.markVerifiedUsageComplete(source, outcome)
	}
}

// estimateStreamingCompletionTokens caps the streaming-fallback
// completion-token estimate at the buyer's max_tokens. Pre-2026-06-28
// this derived the cap as `maxUsageTokens - promptEstimate`, which
// silently inflated by the prompt-cap headroom (R1 CODE HIGH #1):
// a buyer who set max_tokens=1 could be billed 65 completion tokens
// because maxUsageTokens-promptEstimate = 64 headroom + 1. Now we
// take maxTokens directly so the billed completion side honors the
// buyer's stated cap regardless of the cap-headroom-vs-billing split.
func estimateStreamingCompletionTokens(emitted, maxTokens int64) int64 {
	completion := estimateTokensFromBytes(emitted)
	if completion > maxTokens {
		return maxTokens
	}
	return completion
}

// streamingFallbackMetadataCeiling is the serialized-minus-content byte
// allowance for one stream: the fixed floor plus a per-token share of the
// requested completion budget, saturating instead of overflowing.
func streamingFallbackMetadataCeiling(maxCompletion int64) int64 {
	if maxCompletion <= 0 {
		return maxStreamingFallbackMetadataBytes
	}
	if maxCompletion > (math.MaxInt64-maxStreamingFallbackMetadataBytes)/streamingFallbackMetadataBytesPerToken {
		return math.MaxInt64
	}
	return maxStreamingFallbackMetadataBytes + maxCompletion*streamingFallbackMetadataBytesPerToken
}

func boundedStreamingFallbackFrameBytes(line []byte) int64 {
	n := int64(len(line))
	if n > maxStreamingFallbackMetadataBytes {
		return maxStreamingFallbackMetadataBytes
	}
	return n
}

func maxInt64(a, b int64) int64 {
	if a > b {
		return a
	}
	return b
}

func providerUsageImplausiblyUnderreports(observed, reported int64) bool {
	if observed <= reported {
		return false
	}
	gap := observed - reported
	if gap <= 20 {
		return false
	}
	if reported == 0 {
		return true
	}
	if observed > math.MaxInt64/2 || reported > math.MaxInt64/3 {
		return false
	}
	return observed*2 > reported*3
}

func maxStreamingCompletionTokens(maxTokens int64) int64 {
	if maxTokens < 0 {
		return 0
	}
	return maxTokens
}

func estimateTokensFromBytes(n int64) int64 {
	return int64(math.Ceil(float64(n) / 4.0))
}

func streamingCompletionDeltaBytes(data string) (int64, bool, bool) {
	choices, ok := parseStreamingChoices(data)
	return streamingChoicesDeltaBytes(choices, ok)
}

// streamingChoiceFrame is one choice of a parsed stream frame. Index is kept
// raw so a non-integer index can never fail the parse the stream loop's
// malformed-frame check depends on; only SPEC-006-R028 telemetry reads it.
type streamingChoiceFrame struct {
	Index json.RawMessage `json:"index"`
	Delta json.RawMessage `json:"delta"`
}

// parseStreamingChoices parses a stream frame's choices once, for both the
// generated-byte count and the R028 delta observer.
func parseStreamingChoices(data string) ([]streamingChoiceFrame, bool) {
	var envelope struct {
		Choices []streamingChoiceFrame `json:"choices"`
	}
	if err := json.Unmarshal([]byte(data), &envelope); err != nil {
		return nil, false
	}
	return envelope.Choices, true
}

// streamingChoicesDeltaBytes is streamingCompletionDeltaBytes over parsed
// choices: generated bytes, whether the frame had choices, and parse success.
func streamingChoicesDeltaBytes(choices []streamingChoiceFrame, parsed bool) (int64, bool, bool) {
	if !parsed {
		return 0, false, false
	}
	var n int64
	for _, choice := range choices {
		if len(choice.Delta) == 0 || bytes.Equal(choice.Delta, []byte("null")) {
			continue
		}
		deltaBytes, ok := generatedDeltaStringBytes(choice.Delta)
		if !ok {
			return 0, false, false
		}
		n += deltaBytes
	}
	return n, len(choices) > 0, true
}

// generatedDeltaStringBytes counts the bytes of genuinely generated output in
// one choice delta. It is PATH-aware, not key-aware: only the known
// OpenAI-shape output paths count (delta.content, delta.reasoning_content,
// delta.refusal, delta.text, delta.function_call.arguments,
// delta.tool_calls[].function.arguments). This both bounds billing estimation
// to real content and — since #760 — gates the streaming content-progress
// deadline, so traversal must never descend through unknown containers: a
// per-key allowlist would let delta:{"foo":{"content":"x"}} fabricate
// progress and hold a slot to the stream ceiling (audit R2, code+security).
func generatedDeltaStringBytes(raw json.RawMessage) (int64, bool) {
	var delta struct {
		Content          *string `json:"content"`
		ReasoningContent *string `json:"reasoning_content"`
		Refusal          *string `json:"refusal"`
		Text             *string `json:"text"`
		FunctionCall     *struct {
			Arguments *string `json:"arguments"`
		} `json:"function_call"`
		ToolCalls []struct {
			Function *struct {
				Arguments *string `json:"arguments"`
			} `json:"function"`
		} `json:"tool_calls"`
	}
	if err := json.Unmarshal(raw, &delta); err != nil {
		// Also rejects non-object deltas, preserving the previous
		// "delta must be a JSON object" contract.
		return 0, false
	}
	var n int64
	for _, s := range []*string{delta.Content, delta.ReasoningContent, delta.Refusal, delta.Text} {
		if s != nil {
			n += int64(len(*s))
		}
	}
	if delta.FunctionCall != nil && delta.FunctionCall.Arguments != nil {
		n += int64(len(*delta.FunctionCall.Arguments))
	}
	for _, tc := range delta.ToolCalls {
		if tc.Function != nil && tc.Function.Arguments != nil {
			n += int64(len(*tc.Function.Arguments))
		}
	}
	return n, true
}

func sseDataValue(line string) (string, bool) {
	if !strings.HasPrefix(line, "data:") {
		return "", false
	}
	value := strings.TrimPrefix(line, "data:")
	if strings.HasPrefix(value, " ") {
		value = strings.TrimPrefix(value, " ")
	}
	return value, true
}

// terminalSSEErrorCode extracts the SPEC-006 §17.7.1 terminal error
// envelope code from an SSE data payload, but ONLY when the payload
// satisfies the "standalone envelope" clause: no `choices` key, no
// `usage` key at all (any presence — even zero tokens or empty
// containers — is rejected). A payload with `error.code` alongside
// content deltas or usage-token accounting is structurally inconsistent
// with the contract (a terminal envelope is the LAST buyer-visible
// frame before `[DONE]` and cannot carry content) and is rejected.
// Returns "" for non-standalone or unparseable payloads. Origin: #295
// (§17.7.1 producer-side enforcement, harness-side counterpart in #232).
//
// Parser is token-level (not lossy struct unmarshal) to defend against
// #295 R1 SEC/ARCH convergent HIGH bypasses:
//   - Duplicate keys: `{"choices":[{...}],"choices":[]}` — struct
//     unmarshal keeps the second value (empty), letting the frame
//     satisfy `len(choices) == 0` while the wire bytes still carry
//     content the buyer sees.
//   - Non-enumerated usage subfields: `{"usage":{"total_tokens":10}}`
//     is not covered by prompt/completion checks but still constitutes
//     usage accounting on a supposed "standalone" envelope.
//
// The strict parser rejects ANY presence of `choices` or `usage`, plus
// any duplicate top-level key, aligning with SPEC-006 §17.7.1's "no
// choices field, no usage field" clause literally.
func terminalSSEErrorCode(data string) string {
	dec := json.NewDecoder(strings.NewReader(data))
	tok, err := dec.Token()
	if err != nil {
		return ""
	}
	delim, ok := tok.(json.Delim)
	if !ok || delim != '{' {
		return ""
	}
	var code string
	seen := make(map[string]struct{})
	for dec.More() {
		keyTok, err := dec.Token()
		if err != nil {
			return ""
		}
		key, ok := keyTok.(string)
		if !ok {
			return ""
		}
		if _, dup := seen[key]; dup {
			// Duplicate top-level key on a purported terminal
			// envelope is a smuggling shape: reject unconditionally.
			return ""
		}
		seen[key] = struct{}{}
		switch key {
		case "choices", "usage":
			// SPEC-006 §17.7.1: standalone envelope has NO choices
			// and NO usage. Presence of the key at all — regardless
			// of value shape — disqualifies the frame.
			return ""
		case "error":
			// Parse `error` token-by-token to defend against nested
			// duplicate `code` keys — `{"error":{"code":"upstream",
			// "code":"provider_timeout"}}` — where a lossy decode
			// would keep the last value and let an attacker smuggle
			// a SPEC-019-listed code past the allow-list check.
			// (#295 R2 SEC MED.)
			errTok, err := dec.Token()
			if err != nil {
				return ""
			}
			errDelim, ok := errTok.(json.Delim)
			if !ok || errDelim != '{' {
				return ""
			}
			var errCode string
			errSeen := make(map[string]struct{})
			for dec.More() {
				eKeyTok, err := dec.Token()
				if err != nil {
					return ""
				}
				eKey, ok := eKeyTok.(string)
				if !ok {
					return ""
				}
				if _, dup := errSeen[eKey]; dup {
					return ""
				}
				errSeen[eKey] = struct{}{}
				if eKey == "code" {
					v, err := dec.Token()
					if err != nil {
						return ""
					}
					s, ok := v.(string)
					if !ok {
						return ""
					}
					errCode = strings.TrimSpace(s)
				} else {
					var raw json.RawMessage
					if err := dec.Decode(&raw); err != nil {
						return ""
					}
				}
			}
			if _, err := dec.Token(); err != nil {
				return ""
			}
			code = errCode
		default:
			// Other top-level fields (id, object, created, model,
			// etc.) are innocuous metadata; skip past their value.
			var raw json.RawMessage
			if err := dec.Decode(&raw); err != nil {
				return ""
			}
		}
	}
	// Consume the closing '}'.
	if _, err := dec.Token(); err != nil {
		return ""
	}
	// Reject trailing garbage after the object. `dec.Token()` at EOF
	// returns io.EOF; anything else (another value OR a syntax error
	// on invalid trailing bytes) means the input is not a clean
	// standalone envelope. (#295 R2 SEC HIGH — prior implementation
	// only checked err==nil, so invalid suffixes like `{...}x` fell
	// through to accept.)
	if _, err := dec.Token(); err != io.EOF {
		return ""
	}
	return code
}

func isSpec019TerminalSSEErrorCode(code string) bool {
	// AC-V2-3a + AC-V2-9 + AC-V2-9b (SPEC-019 v0.2.4 §5): these
	// four terminal structured-output codes are the canonical table.
	// Asymmetry across provider WS, coordinator SSE, and gateway SSE
	// allow-lists is a money-path violation.
	switch code {
	case "malformed_json_response", "json_schema_validation_failed", "response_byte_cap_exceeded", "provider_timeout":
		return true
	default:
		return false
	}
}

func isPassThroughTerminalSSEErrorCode(code string) bool {
	if isSpec019TerminalSSEErrorCode(code) {
		return true
	}
	// Coordinator tool-call final-close codes must keep their envelope.
	// Rewriting them to stream_malformed made Pi/openai-python treat a
	// structured parse failure as a generic malformed stream.
	switch code {
	case "malformed_tool_call", "malformed_tool_call_final_json", "tool_selection_validation_failed", toolCallsDroppedCode:
		return true
	default:
		return false
	}
}

// coordinatorStreamTerminalError maps a coordinator post-commit terminal SSE
// error code to the buyer-visible envelope the gateway emits instead of
// stream_malformed (#1570). Codes, types and messages are the gateway's own,
// never the upstream text: coordinator provider_error is normalized to
// upstream_provider_error (SPEC-006 §17), provider_disconnected keeps the
// SPEC-002 FR-B6 server_error envelope. Both settle as stream_malformed, a
// SPEC-006 §17.7.1 named mapping. provider_timeout already passes through as
// a SPEC-019 terminal code.
func coordinatorStreamTerminalError(code string) (string, string, string, bool) {
	switch code {
	case "provider_error":
		return "upstream_provider_error", "api_error", "Upstream provider error", true
	case "provider_disconnected":
		return "provider_disconnected", "server_error", "Provider disconnected during streaming", true
	default:
		return "", "", "", false
	}
}

func gatewayCleanLengthTruncationTerminalCode(code string) bool {
	switch code {
	case "stream_output_exceeded", "response_byte_cap_exceeded":
		return true
	default:
		return false
	}
}

func gatewayCleanLengthTruncationSettlementOutcome(code string) string {
	if gatewayCleanLengthTruncationTerminalCode(code) {
		return "stream_output_exceeded"
	}
	return ""
}

func demoTokenHash(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:])
}

// ============================================================
// Chat-only helpers migrated from server.go (M3-9 CODE-8 cleanup)
// ============================================================

const maxUpstreamResponseBodyBytes = int64(16 << 20)
const maxStreamingLineBytes = 1024 * 1024

func readLimitedBody(r io.Reader, maxBytes int64) ([]byte, error) {
	if maxBytes < 0 {
		maxBytes = 0
	}
	lr := &io.LimitedReader{R: r, N: maxBytes + 1}
	body, err := io.ReadAll(lr)
	if err != nil {
		return nil, err
	}
	if int64(len(body)) > maxBytes {
		return nil, fmt.Errorf("upstream response body exceeds %d bytes", maxBytes)
	}
	return body, nil
}

// statusWriter wraps http.ResponseWriter to capture the HTTP status code that
// was written. handleChatCompletions uses it for an end-of-request log line
// (G3 — operator observability for the flaky-provider failure mode).
//
// #762 extends it with a bounded capture of the buyer-visible body, armed
// ONLY for the request that won an id-less dedupe fingerprint claim. The
// capture is what a later identical id-less retry replays instead of paying
// for a second generation.
type statusWriter struct {
	http.ResponseWriter
	statusCode int
	flushed    bool

	captureArmed bool
	captureCap   int
	capture      []byte
	overflowed   bool
	// poisoned marks a response that reached the buyer as a 200 but is not
	// a complete answer — a mid-stream SSE error frame. Replaying a
	// truncated stream would hand a retry a worse answer than a fresh
	// dispatch, so poisoned responses are dropped, not cached.
	poisoned bool
	// billedReply marks a non-2xx reply that settled like a completed turn
	// (SPEC-018 §3.1.1 tool_calls_dropped). It is a delivered, billed answer,
	// so an identical id-less retry must replay it, never run and bill again.
	billedReply bool
}

type transformedDedupeCapture interface {
	drainDedupeCapture() []byte
}

type cleanSSEErrorDedupeTransformer interface {
	dedupeCleanSSEError(code string) bool
}

// armDedupeCapture starts recording the buyer-visible body, up to limit bytes.
func (sw *statusWriter) armDedupeCapture(limit int) {
	sw.captureArmed = true
	sw.captureCap = limit
}

// dedupePublishable reports whether the captured response may be replayed to
// an identical id-less retry: a complete, buyer-visible 2xx that fit the cap.
func (sw *statusWriter) dedupePublishable() bool {
	return sw.dedupeDelivered2xx() && !sw.overflowed
}

func (sw *statusWriter) dedupeDelivered2xx() bool {
	return sw.captureArmed && !sw.poisoned && sw.deliveredReplyStatus()
}

// deliveredReplyStatus reports a 2xx or a billed non-2xx reply (billedReply).
func (sw *statusWriter) deliveredReplyStatus() bool {
	return sw.statusCode >= 200 && sw.statusCode < 300 || sw.billedReply
}

// dedupeDeliveredButUncacheable reports a fully-delivered, unpoisoned 2xx
// whose body exceeded the replay cap: the response reached the buyer and was
// billed, so its fp->request_id mapping must survive as a body-less stub
// even though replay is unavailable (audit R2, code HIGH).
func (sw *statusWriter) dedupeDeliveredButUncacheable() bool {
	return sw.captureArmed && !sw.poisoned && sw.overflowed && sw.deliveredReplyStatus()
}

func (sw *statusWriter) dedupeCapture() []byte {
	if !sw.captureArmed || sw.overflowed {
		return nil
	}
	return sw.capture
}

// poisonDedupeCapture marks the response behind w as un-replayable. Called
// from every mid-stream SSE error writer: those frames ride on an already
// committed 200, so the status code alone cannot tell a complete stream from
// a truncated one. A no-op for any writer that is not a *statusWriter.
func poisonDedupeCapture(w http.ResponseWriter) {
	if sw, ok := unwrapStatusWriter(w); ok {
		sw.poisoned = true
	}
}

func sseErrorDedupePoisonRequired(w http.ResponseWriter, code string) bool {
	return !sseErrorDeliveredClean(w, code)
}

func sseErrorDeliveredClean(w http.ResponseWriter, code string) bool {
	if code == "" {
		return false
	}
	if sw, ok := unwrapStatusWriter(w); ok {
		if transformed, ok := sw.ResponseWriter.(cleanSSEErrorDedupeTransformer); ok {
			return transformed.dedupeCleanSSEError(code)
		}
	}
	if transformed, ok := w.(cleanSSEErrorDedupeTransformer); ok {
		return transformed.dedupeCleanSSEError(code)
	}
	return false
}

func (sw *statusWriter) WriteHeader(code int) {
	if !sw.flushed {
		sw.statusCode = code
		sw.flushed = true
	}
	sw.ResponseWriter.WriteHeader(code)
	if sw.captureArmed && !sw.overflowed && !sw.poisoned {
		sw.captureDedupeBytes(sw.drainTransformedDedupeBytes(nil))
	}
}

func (sw *statusWriter) Write(b []byte) (int, error) {
	if !sw.flushed {
		sw.statusCode = http.StatusOK
		sw.flushed = true
	}
	// Capture what the buyer actually RECEIVED, which is what the underlying
	// writer reports — not what we handed it. Capturing before the write let
	// a failed or short write (buyer gone mid-stream) be published as a
	// complete 2xx and replayed to the next retry.
	n, err := sw.ResponseWriter.Write(b)
	if sw.captureArmed && !sw.overflowed && !sw.poisoned {
		captured := sw.drainTransformedDedupeBytes(b[:n])
		switch {
		case err != nil:
			// The buyer did not get all of this. Whatever we hold is a
			// partial response; it must never be replayed.
			sw.poisoned = true
			sw.capture = nil
		default:
			sw.captureDedupeBytes(captured)
		}
	}
	return n, err
}

func (sw *statusWriter) drainTransformedDedupeBytes(fallback []byte) []byte {
	if transformed, ok := sw.ResponseWriter.(transformedDedupeCapture); ok {
		return transformed.drainDedupeCapture()
	}
	return fallback
}

func (sw *statusWriter) captureDedupeBytes(b []byte) {
	if len(b) == 0 {
		return
	}
	if len(sw.capture)+len(b) > sw.captureCap {
		// Oversize responses are not cached at all (rather than
		// truncated): a partial replay would be a wrong answer.
		sw.overflowed = true
		sw.capture = nil
		return
	}
	sw.capture = append(sw.capture, b...)
}

// Flush satisfies http.Flusher so SSE streaming through this wrapper still
// flushes chunks to the buyer in real time.
func (sw *statusWriter) Flush() {
	if f, ok := sw.ResponseWriter.(http.Flusher); ok {
		f.Flush()
	}
}

// writeSSEError emits an SSE error event followed by `data: [DONE]`.
// errType is the OpenAI error `type` field. Call sites use this
// helper for several mid-stream error shapes: malformed upstream
// chunks (api_error / stream_malformed), max-tokens overflow
// (api_error / stream_output_exceeded), gateway-side line
// truncation (api_error / stream_truncated), and the SPEC-002
// FR-B6 provider-disconnect envelope (server_error /
// provider_disconnected). The FR-B6 envelope is built via the
// dedicated writeProviderDisconnectedSSE wrapper so its strings
// are centralized and resistant to drift.
// terminalSSEErrorReason is the coordinator's bounded snake_case failure
// reason on a post-commit provider_error frame (#2107 D16), or "".
func terminalSSEErrorReason(data string) string {
	var frame struct {
		Error struct {
			Reason string `json:"reason"`
		} `json:"error"`
	}
	if json.Unmarshal([]byte(data), &frame) != nil {
		return ""
	}
	reason := frame.Error.Reason
	if len(reason) == 0 || len(reason) > 64 {
		return ""
	}
	for _, r := range reason {
		if (r < 'a' || r > 'z') && (r < '0' || r > '9') && r != '_' {
			return ""
		}
	}
	return reason
}

// writeSSEErrorWithReason is writeSSEError carrying a buyer-readable reason
// code in the message and as error.reason.
func writeSSEErrorWithReason(w http.ResponseWriter, message, errType, code, reason string) {
	if reason == "" {
		writeSSEError(w, message, errType, code)
		return
	}
	if sseErrorDedupePoisonRequired(w, code) {
		poisonDedupeCapture(w)
	}
	errorBody := map[string]any{"message": message + " (" + reason + ")", "type": errType, "code": code, "reason": reason, "retryable": gatewayRetryable(code)}
	if metadata := relayBlindOutcomeMetadata(w.Header(), code); metadata != nil {
		errorBody["macprovider"] = metadata
	}
	payload, _ := json.Marshal(map[string]any{"error": errorBody})
	_, _ = w.Write([]byte("data: "))
	_, _ = w.Write(payload)
	_, _ = w.Write([]byte("\n\ndata: [DONE]\n\n"))
}

func writeSSEError(w http.ResponseWriter, message, errType, code string) {
	// #762: an SSE error frame means this 200 stream is NOT a complete
	// answer. Poison the dedupe capture so an identical id-less retry gets a
	// fresh dispatch instead of replaying a truncated generation.
	if sseErrorDedupePoisonRequired(w, code) {
		poisonDedupeCapture(w)
	}
	// H1: SSE error frames carry retryable too, classified by the same
	// gatewayRetryableByCode table writeError uses. Headers are already
	// flushed by the time an SSE frame is emitted (the stream started as
	// 200), so there's no Retry-After to set here — only writeError's
	// pre-header-flush 503/504 JSON path can attach that hint.
	errorBody := map[string]any{"message": message, "type": errType, "code": code, "retryable": gatewayRetryable(code)}
	if metadata := relayBlindOutcomeMetadata(w.Header(), code); metadata != nil {
		errorBody["macprovider"] = metadata
	}
	payload, _ := json.Marshal(map[string]any{"error": errorBody})
	_, _ = w.Write([]byte("data: "))
	_, _ = w.Write(payload)
	_, _ = w.Write([]byte("\n\ndata: [DONE]\n\n"))
}

func writeStructuredOutputTimeoutSSE(w http.ResponseWriter, requestID string) {
	// AC-V2-9 (SPEC-019 v0.2.4 §10): gateway wall-clock timeout emits
	// provider_timeout with refund-only settlement semantics.
	// H2 (finding, 3-lane re-audit): retryable is derived from the same
	// gatewayRetryable classifier used everywhere else provider_timeout is
	// emitted, rather than a hardcoded false — a provider timeout IS
	// retryable, and hardcoding false here contradicted the coordinator's
	// own provider_timeout:true classification for the identical code.
	// #762: a timeout terminal is never a replayable answer.
	poisonDedupeCapture(w)
	w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	payload, _ := json.Marshal(map[string]any{
		"error": map[string]any{
			"message":        "Provider timed out during structured-output streaming",
			"type":           "api_error",
			"param":          nil,
			"code":           "provider_timeout",
			"retryable":      gatewayRetryable("provider_timeout"),
			"request_id":     requestID,
			"inference_ran":  true,
			"settlement_ran": true,
		},
	})
	_, _ = w.Write([]byte("data: "))
	_, _ = w.Write(payload)
	_, _ = w.Write([]byte("\n\ndata: [DONE]\n\n"))
}

// writeProviderDisconnectedSSE emits the SPEC-002 § FR-B6 mid-stream
// provider-disconnect envelope verbatim. The strings are
// load-bearing: SDK clients route on (error.code, error.type) and
// any drift breaks compatibility. Centralizing the call here lets
// future refactors lean on a single named contract surface instead
// of free-form writeSSEError args. Issue #186; architect R1 NOTE.
func writeProviderDisconnectedSSE(w http.ResponseWriter) {
	// #762: explicit here as well as inside writeSSEError, so a future
	// refactor that stops routing this envelope through writeSSEError cannot
	// silently start caching truncated streams.
	poisonDedupeCapture(w)
	writeSSEError(w, "Provider disconnected during streaming", "server_error", "provider_disconnected")
}

func parseChatRequest(body []byte) (chatRequest, error) {
	var req chatRequest
	if err := validateChatRequestFieldNames(body); err != nil {
		return req, err
	}
	if err := json.Unmarshal(body, &req); err != nil {
		return chatRequest{}, errors.New("Malformed JSON")
	}
	if strings.TrimSpace(req.Model) == "" {
		return chatRequest{}, errors.New("model is required")
	}
	if len(req.Messages) == 0 {
		return chatRequest{}, errors.New("messages is required")
	}
	return req, nil
}

// usageFromJSON validates and parses provider-reported usage.
//
// maxUsageTokens — overall ceiling on prompt + completion tokens
// (computed from promptCapTokens(body) + maxTokens at the call site
// so the chat-template headroom is included).
//
// maxCompletion is enforced for non-streaming responses. Streaming
// callers can allow completion_tokens above max_tokens so a provider
// usage chunk can settle as stream_output_exceeded instead of being
// treated as malformed usage.
func usageFromJSON(body []byte, maxUsageTokens, maxCompletion int64, allowCompletionOverMax ...bool) (tokenUsage, bool, error) {
	var envelope struct {
		Usage json.RawMessage `json:"usage"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil || envelope.Usage == nil {
		return tokenUsage{}, false, nil
	}
	if bytes.Equal(bytes.TrimSpace(envelope.Usage), []byte("null")) {
		return tokenUsage{}, false, nil
	}
	var rawUsage struct {
		PromptTokens            *int64          `json:"prompt_tokens"`
		CachedPromptTokens      json.RawMessage `json:"cached_prompt_tokens"`
		CompletionTokens        *int64          `json:"completion_tokens"`
		TotalTokens             *int64          `json:"total_tokens"`
		PromptTokensDetails     json.RawMessage `json:"prompt_tokens_details"`
		CompletionTokensDetails json.RawMessage `json:"completion_tokens_details"`
	}
	if err := json.Unmarshal(envelope.Usage, &rawUsage); err != nil {
		return tokenUsage{}, true, fmt.Errorf("usage object is malformed")
	}
	if rawUsage.PromptTokens == nil || rawUsage.CompletionTokens == nil {
		return tokenUsage{}, true, fmt.Errorf("usage prompt_tokens and completion_tokens are required")
	}
	usage := tokenUsage{}
	usage.PromptTokens = *rawUsage.PromptTokens
	usage.CompletionTokens = *rawUsage.CompletionTokens
	if rawUsage.TotalTokens != nil {
		usage.TotalTokens = *rawUsage.TotalTokens
	}
	if usage.PromptTokens < 0 || usage.CompletionTokens < 0 || usage.TotalTokens < 0 {
		return tokenUsage{}, true, fmt.Errorf("usage tokens must be non-negative")
	}
	usage.CachedPromptTokens = sanitizedCachedPromptTokens(rawUsage.CachedPromptTokens, usage.PromptTokens)
	usage.PromptTokensDetails.CachedTokens = sanitizedNestedCachedTokens(rawUsage.PromptTokensDetails, usage.PromptTokens, usage.CachedPromptTokens)
	usage.ReasoningTokens = sanitizedReasoningTokens(rawUsage.CompletionTokensDetails, usage.CompletionTokens)
	usage.CompletionTokensDetails.ReasoningTokens = usage.ReasoningTokens
	if usage.PromptTokens > math.MaxInt64-usage.CompletionTokens {
		return tokenUsage{}, true, fmt.Errorf("usage token total overflows int64")
	}
	if len(allowCompletionOverMax) == 0 && usage.CompletionTokens > maxCompletion {
		return tokenUsage{}, true, fmt.Errorf("usage completion_tokens exceeds request max_tokens")
	}
	sum := usage.PromptTokens + usage.CompletionTokens
	// Validate provider self-consistency on the ORIGINAL reported values before
	// any clamp.
	if rawUsage.TotalTokens != nil && usage.TotalTokens != sum {
		return tokenUsage{}, true, fmt.Errorf("usage total_tokens does not match prompt_tokens plus completion_tokens")
	}
	if sum > maxUsageTokens {
		// The provider's honest token count exceeded the reservation-derived
		// validation cap — common for token-dense prompts the byte heuristic
		// under-counts. Clamp to the cap (reduce prompt tokens first, then
		// completion) instead of rejecting: this mirrors the coordinator's
		// "charge bounded prompt tokens" behavior so the buyer keeps a
		// provider_reported usage frame and bounded billing, instead of losing
		// usage visibility and being silently billed on gateway_estimated byte
		// estimates. Never charges beyond the buyer's reservation hold. The
		// buyer-facing usage frame still reports the provider's actual counts
		// (only cached_prompt_tokens is rewritten downstream); this clamp bounds
		// only the value settled against the reservation.
		overage := sum - maxUsageTokens
		if overage <= usage.PromptTokens {
			usage.PromptTokens -= overage
		} else {
			usage.CompletionTokens -= overage - usage.PromptTokens
			usage.PromptTokens = 0
		}
		if usage.CompletionTokens < 0 {
			usage.CompletionTokens = 0
		}
		if usage.ReasoningTokens > usage.CompletionTokens {
			usage.ReasoningTokens = usage.CompletionTokens
			usage.CompletionTokensDetails.ReasoningTokens = usage.ReasoningTokens
		}
		if usage.CachedPromptTokens > usage.PromptTokens {
			usage.CachedPromptTokens = usage.PromptTokens
		}
		if usage.PromptTokensDetails.CachedTokens > usage.PromptTokens {
			usage.PromptTokensDetails.CachedTokens = usage.PromptTokens
		}
		sum = usage.PromptTokens + usage.CompletionTokens
	}
	usage.TotalTokens = sum
	return usage, true, nil
}

func sanitizedCachedPromptTokens(raw json.RawMessage, promptTokens int64) int64 {
	if len(raw) == 0 || bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
		return 0
	}
	var cached int64
	if err := json.Unmarshal(raw, &cached); err != nil {
		return 0
	}
	if cached < 0 || cached > promptTokens {
		return 0
	}
	return cached
}

func sanitizedNestedCachedTokens(raw json.RawMessage, promptTokens, billedCached int64) int64 {
	if len(raw) == 0 || bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
		return billedCached
	}
	var details struct {
		CachedTokens json.RawMessage `json:"cached_tokens"`
	}
	if err := json.Unmarshal(raw, &details); err != nil {
		return billedCached
	}
	return sanitizedCachedPromptTokens(details.CachedTokens, promptTokens)
}

func sanitizedReasoningTokens(raw json.RawMessage, completionTokens int64) int64 {
	if len(raw) == 0 || bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
		return 0
	}
	var details struct {
		ReasoningTokens json.RawMessage `json:"reasoning_tokens"`
	}
	if err := json.Unmarshal(raw, &details); err != nil {
		return 0
	}
	if len(details.ReasoningTokens) == 0 || bytes.Equal(bytes.TrimSpace(details.ReasoningTokens), []byte("null")) {
		return 0
	}
	var reasoning int64
	if err := json.Unmarshal(details.ReasoningTokens, &reasoning); err != nil {
		return 0
	}
	if reasoning < 0 || reasoning > completionTokens {
		return 0
	}
	return reasoning
}

func usageBodyWithTokenUsage(body []byte, usage tokenUsage) []byte {
	updated, ok := usageJSONWithCachedPromptTokens(body, usage.CachedPromptTokens, usage.observedCachedTokens())
	if ok {
		return updated
	}
	var envelope map[string]json.RawMessage
	if err := json.Unmarshal(body, &envelope); err != nil {
		return body
	}
	total := usage.TotalTokens
	if total == 0 {
		total = usage.PromptTokens + usage.CompletionTokens
	}
	usageObject := map[string]any{
		"prompt_tokens":        usage.PromptTokens,
		"completion_tokens":    usage.CompletionTokens,
		"total_tokens":         total,
		"cached_prompt_tokens": usage.CachedPromptTokens,
		"prompt_tokens_details": map[string]int64{
			"cached_tokens": usage.observedCachedTokens(),
		},
	}
	rawUsage, err := json.Marshal(usageObject)
	if err != nil {
		return body
	}
	envelope["usage"] = rawUsage
	updated, err = json.Marshal(envelope)
	if err != nil {
		return body
	}
	return updated
}

func sseDataLineWithCachedPromptTokens(line []byte, billedCached, observedCached int64) []byte {
	text := string(line)
	trimmed := strings.TrimRight(text, "\r\n")
	suffix := text[len(trimmed):]
	data, ok := sseDataValue(trimmed)
	if !ok || data == "[DONE]" {
		return line
	}
	updated, ok := usageJSONWithCachedPromptTokens([]byte(data), billedCached, observedCached)
	if !ok {
		return line
	}
	return []byte("data: " + string(updated) + suffix)
}

func usageJSONWithCachedPromptTokens(body []byte, billedCached, observedCached int64) ([]byte, bool) {
	var envelope map[string]json.RawMessage
	if err := json.Unmarshal(body, &envelope); err != nil {
		return nil, false
	}
	rawUsage, ok := envelope["usage"]
	if !ok || bytes.Equal(bytes.TrimSpace(rawUsage), []byte("null")) {
		return nil, false
	}
	var usage map[string]json.RawMessage
	if err := json.Unmarshal(rawUsage, &usage); err != nil {
		return nil, false
	}
	if billedCached < 0 {
		billedCached = 0
	}
	if observedCached < 0 {
		observedCached = 0
	}
	encoded, err := json.Marshal(billedCached)
	if err != nil {
		return nil, false
	}
	usage["cached_prompt_tokens"] = encoded
	details, err := json.Marshal(map[string]int64{"cached_tokens": observedCached})
	if err != nil {
		return nil, false
	}
	usage["prompt_tokens_details"] = details
	rawUsage, err = json.Marshal(usage)
	if err != nil {
		return nil, false
	}
	envelope["usage"] = rawUsage
	updated, err := json.Marshal(envelope)
	if err != nil {
		return nil, false
	}
	return updated, true
}

// completionFromHeader reads the upstream's X-MacProvider-Completion-Tokens
// hint and clamps it to maxTokens. Without the clamp, an upstream that
// reports a header value above the buyer's max_tokens could over-bill
// the buyer through the upstream-error and provider-timeout
// settlement paths — same shape as the inline-usage HIGH #1 closed
// by usageFromJSON's separate maxCompletion check (R2 CODE HIGH,
// 2026-06-28).
func completionFromHeaderCapped(header http.Header, maxTokens int64) int64 {
	c := completionFromHeader(header)
	if c > maxTokens {
		return maxTokens
	}
	return c
}

func completionFromHeader(header http.Header) int64 {
	raw := header.Get("X-MacProvider-Completion-Tokens")
	if raw == "" {
		return 0
	}
	n, err := strconv.ParseInt(raw, 10, 64)
	if err != nil || n < 0 {
		return 0
	}
	return n
}

// estimatePromptTokens — billable prompt-token count for the gateway-
// estimated settlement paths (provider error, invalid_provider_usage
// fallback, streaming pre-commit cancel, etc.). This is what the
// buyer actually pays for on those paths, so the value is the
// conservative byte-heuristic (NO headroom). The value also seeds
// the streaming completion-token estimate and the receipt audit
// trail.
//
// Headroom for the VALIDATION cap is added separately by
// promptCapTokens; conflating the two would over-charge the buyer on
// every error path (R1 CODE HIGH #2, 2026-06-28).
func estimatePromptTokens(body []byte) int64 {
	if len(body) == 0 {
		return 0
	}
	accounting, images := visionAccountingBody(body)
	return int64(math.Ceil(float64(len(accounting))/4.0)) + int64(images*visionMediaTokenAllowance)
}

const visionMediaTokenAllowance = 1024

// visionAccountingBody removes only validated-shape image payloads from
// estimates; the original body is still forwarded and bound by receipts.
func visionAccountingBody(body []byte) ([]byte, int) {
	var request map[string]any
	if json.Unmarshal(body, &request) != nil {
		return body, 0
	}
	count := 0
	messages, _ := request["messages"].([]any)
	for _, message := range messages {
		m, _ := message.(map[string]any)
		parts, _ := m["content"].([]any)
		for _, part := range parts {
			p, _ := part.(map[string]any)
			if p["type"] == "image_url" {
				if len(p) != 2 {
					continue
				}
				image, ok := p["image_url"].(map[string]any)
				if !ok || len(image) < 1 || len(image) > 2 {
					continue
				}
				if _, ok := image["url"].(string); !ok {
					continue
				}
				validShape := true
				for key := range image {
					if key != "url" && key != "detail" {
						validShape = false
						break
					}
				}
				if !validShape {
					continue
				}
				count++
				p["image_url"] = map[string]any{"url": "[inline-image]"}
			}
		}
	}
	if count == 0 {
		return body, 0
	}
	accounting, err := json.Marshal(request)
	if err != nil {
		return body, 0
	}
	return accounting, count
}

// promptHeadroomTokens absorbs the chat-template overhead that the
// estimate cannot see (im_start/role/content/im_end markers, BOS token,
// a default system preamble) — fixed-cost per request, independent of
// body length.
const promptHeadroomTokens = 64

// promptCapTokens is the SPEC-006 §7.2.1 prompt reservation: the prompt part
// of the quota hold and of the usage validation cap (maxUsageTokens). Never a
// billed quantity.
//
// #1570: it is the larger of ceil(bytes/4) and the class-weighted upper
// estimate, plus headroom. ceil(bytes/4) alone under-counted token-dense
// prompts (digits, code, JSON, emoji), so the clamp in usageFromJSON charged
// less than the provider's honest count. The max keeps every hold at or above
// its pre-#1570 size.
func promptCapTokens(body []byte) int64 {
	reservation := estimatePromptTokens(body)
	accounting, images := visionAccountingBody(body)
	if upper, ok := promptTokenClassEstimate(accounting, promptTokenUpperWeights); ok {
		upper += int64(images * visionMediaTokenAllowance)
		if upper > reservation {
			reservation = upper
		}
	}
	return reservation + promptHeadroomTokens
}

func copyForwardHeaders(dst, src http.Header) {
	if accept := strings.TrimSpace(src.Get("Accept")); accept != "" {
		dst.Set("Accept", accept)
	}
	if retry := strings.TrimSpace(src.Get("X-MacProvider-Retry")); retry != "" {
		dst.Set("X-MacProvider-Retry", retry)
	}
	if idempotencyKey := strings.TrimSpace(src.Get("Idempotency-Key")); idempotencyKey != "" {
		dst.Set("Idempotency-Key", idempotencyKey)
	}
}

func contentTypeOrJSON(header http.Header) string {
	if ct := header.Get("Content-Type"); ct != "" {
		return ct
	}
	return "application/json"
}
