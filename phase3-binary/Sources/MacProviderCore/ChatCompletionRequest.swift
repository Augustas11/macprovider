import Foundation

/// SPEC-037 FR-KVP11/R014 — the ingest boundary a request arrived on. Threaded
/// parallel to `conversationKey`. The KV disk tier admits a reserved synthetic
/// key only on `.directHTTP`, and relay/Tier-2 traffic only with a valid
/// coordinator fleet grant; key shape alone never grants persistence.
/// `.privacy` never touches a reusable cache (`mayUseReusableKVCache`) and
/// never persists request-derived state (`mayPersistRequestDerivedState`).
public enum KVIngestProvenance: String, Sendable, Equatable, CaseIterable {
    case directHTTP
    case relay
    case tier2
    case unknown
    /// SPEC-049-R010. Never touches a reusable KV cache: no conversation-cache
    /// lease and no KV disk-tier context, gate pass, or telemetry.
    case privacy

    /// SPEC-049-R010: the single policy every reusable KV cache sink (hot
    /// conversation cache, KV disk tier) consults, and the privacy posture
    /// attests. Exhaustive so a new provenance must choose explicitly.
    public var mayUseReusableKVCache: Bool {
        switch self {
        case .privacy: return false
        case .directHTTP, .relay, .tier2, .unknown: return true
        }
    }

    /// SPEC-049-R010: whether state derived from this request (such as a
    /// continuous-batching replay claim) may be written to disk. A
    /// privacy-class request keeps such state in process memory only.
    /// Exhaustive so a new provenance must choose explicitly.
    public var mayPersistRequestDerivedState: Bool {
        switch self {
        case .privacy: return false
        case .directHTTP, .relay, .tier2, .unknown: return true
        }
    }
}

public struct ChatCompletionRequest: Sendable {
    public let model: String
    public let messages: [ChatMessage]
    public let maxTokens: Int?
    public let temperature: Double
    public let topP: Double
    /// Native sampling extensions; zero K and unit repetition are identities.
    public let topK: Int
    public let repetitionPenalty: Double
    public let stream: Bool
    /// OpenAI `parallel_tool_calls`. Omitted (`nil`) and `true` collect every
    /// call, as OpenAI does (SPEC-018 v0.3.0); `false` is serial: generation
    /// stops after the first complete valid tool call.
    public let parallelToolCalls: Bool?
    /// OpenAI `reasoning_effort`, normalized for the template family at render
    /// time (SPEC-018 §3.12). nil when omitted.
    public let reasoningEffort: String?
    /// Output facts the runtime resolves when it renders the prompt (tool
    /// grammar, open think block). Never parsed from the request body; shared
    /// by every copy of this request so later stages see what rendering found.
    public let outputState: RequestOutputState
    public var outputTraits: RequestOutputTraits { outputState.traits }
    public let stop: [String]
    public let presencePenalty: Double
    public let frequencyPenalty: Double
    public let seed: Int?
    public let responseFormat: ResponseFormat
    public let promptSource: ChatCompletionPromptSource
    public let conversationKey: String?
    /// SPEC-004 FR-SR-2 / SPEC-048-R009 (G7): the coordinator marked
    /// `conversationKey` as a cache-only SPEC-006-R012 auto-prefix key, not a
    /// sticky one. False whenever the key is absent.
    public let conversationCacheOnly: Bool
    /// SPEC-037-R014 fleet eligibility minted only from an authenticated
    /// coordinator relay envelope. Raw chat-completions JSON cannot populate it.
    public let fleetCacheGrant: FleetConversationCacheGrant?
    public let requestID: String?
    public let topLevelKeys: Set<String>
    public let streamOptionKeys: Set<String>
    public let containsNonTextMessageContentPart: Bool
    // SPEC-037 FR-KVP11: the ingest boundary this request arrived on. Defaults
    // to `.unknown` (non-persisting) at parse; each boundary stamps its own.
    public let ingestProvenance: KVIngestProvenance
    /// SPEC-041 / #2560 Track 3: true when the request arrived via a relay-blind
    /// envelope. Strictly disables cross-buyer prefix cache sharing.
    public let isRelayBlind: Bool

    /// The ingest byte cap on a raw chat-completions body (4 MiB). Loopback
    /// proxies size their upstream request bound from it.
    public static let rawBodyByteCap = RequestValidation.rawBodyByteCap

    /// Whether a tool-call id has the shape this ingest boundary accepts
    /// back on a follow-up turn (`call_` + 16-64 ASCII alphanumerics).
    public static func isAcceptedToolCallID(_ value: String) -> Bool {
        RequestValidation.isRequestAcceptedToolCallID(value)
    }

    /// Only an explicit `parallel_tool_calls: false` stops after the first
    /// complete tool call; omitted follows the OpenAI default (parallel).
    public var stopsAfterFirstCompleteToolCall: Bool {
        parallelToolCalls == false
    }

    /// The effort for the request's model; the runtime uses the loaded model
    /// identity when a buyer addresses it through an alias.
    public var templateReasoningEffort: String? {
        templateReasoningEffort(for: model)
    }

    /// Exact identities whose Qwen3.8 template accepts low/medium/xhigh.
    /// A buyer alias is resolved to the loaded identity before this check.
    public static func usesQwen38Template(modelID: String) -> Bool {
        switch modelID.lowercased() {
        case "qwen/qwen3.8-27b", "qwen3.8-27b", "mlx-community/qwen3.8-27b-4bit": return true
        // DaisyRose-27B (#2465) ships the Qwen3.8-27B chat template byte for byte.
        case "radixark/daisyrose-27b", "daisyrose-27b", "mlx-community/daisyrose-27b-4bit": return true
        // The uncensored Qwen3.8-27B build ships the same template byte for byte.
        case "qwen/qwen3.8-27b-uncensored", "qwen3.8-27b-uncensored",
             "autisticaf/huihui-qwen3.8-27b-abliterated-mlx-4bit": return true
        default: return false
        }
    }

    /// SPEC-018 §3.12: map unsupported efforts to the loaded template's levels.
    /// Unknown families keep pass-through behavior.
    public func templateReasoningEffort(for modelID: String) -> String? {
        // SPEC-018 §3.12 (v0.3.2): a structured response_format renders with
        // the least reasoning the template takes, so the reply starts with
        // the JSON. `low` is the lowest level every catalog reasoning_effort
        // template accepts; enable_thinking templates already render with
        // thinking off (`ModelRuntime.templateAdditionalContext`).
        if case .text = responseFormat {} else { return "low" }
        if let reasoningEffort {
            if Self.usesQwen38Template(modelID: modelID),
               reasoningEffort == "high" || reasoningEffort == "max" {
                return "xhigh"
            }
            if reasoningEffort == "none" || reasoningEffort == "minimal" {
                let id = modelID.lowercased()
                if id.contains("glm-5.3") || id.contains("gpt-oss") || id.contains("qwen3.8")
                    || Self.usesQwen38Template(modelID: modelID) || ToolCallGrammar.isSageS21Flash(id) {
                    return "low"
                }
            }
            return reasoningEffort
        }
        guard case .array(let tools)? = promptSource.tools, !tools.isEmpty else { return nil }
        return "low"
    }

    public static let acceptedReasoningEfforts: Set<String> = ["none", "minimal", "low", "medium", "high", "xhigh", "max"]

    public static func parse(data: Data) throws -> ChatCompletionRequest {
        guard data.count <= RequestValidation.rawBodyByteCap else {
            throw APIError(status: 413, message: "Request body exceeds 4 MiB", code: "request_body_too_large")
        }

        // Explicit selection must not inherit Foundation's last-key-wins
        // interpretation of malformed tool schemas or selection objects.
        // Apply this to every body: duplicate content/type/url keys can hide
        // media before its capability check or ambiguously bind a receipt.
        do {
            _ = try StrictJSONParser.parse(String(decoding: data, as: UTF8.self), maxDepth: 128)
        } catch {
            throw APIError(status: 400, message: "Request requires bounded JSON without duplicate keys", code: "invalid_json")
        }

        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw APIError(status: 400, message: "Invalid JSON", type: "invalid_request_error", code: "invalid_json")
        }

        guard let dict = json as? [String: Any] else {
            throw APIError(status: 400, message: "Request body must be a JSON object", code: "invalid_request")
        }

        guard let model = dict["model"] as? String, !model.isEmpty else {
            throw APIError(status: 400, message: "Missing or invalid model", code: "invalid_request")
        }

        guard let rawMessages = dict["messages"] as? [Any], !rawMessages.isEmpty else {
            throw APIError(status: 400, message: "Missing or invalid messages", code: "invalid_request")
        }

        let maxTokens = try effectiveMaxTokens(in: dict)
        if let maxTokens, maxTokens <= 0 {
            throw APIError(status: 400, message: "max_tokens must be > 0", code: "invalid_request")
        }

        let temperature = try optionalDouble(dict["temperature"], key: "temperature") ?? 1.0
        guard (0.0 ... 2.0).contains(temperature) else {
            throw APIError(status: 400, message: "temperature must be between 0.0 and 2.0", code: "invalid_request")
        }

        let topP = try optionalDouble(dict["top_p"], key: "top_p") ?? 1.0
        guard (0.0 ... 1.0).contains(topP) else {
            throw APIError(status: 400, message: "top_p must be between 0.0 and 1.0", code: "invalid_request")
        }

        let topKNumber = try optionalStrictSamplingNumber(dict["top_k"], key: "top_k") ?? 0
        guard topKNumber.isFinite,
              topKNumber.rounded(.towardZero) == topKNumber,
              (0 ... Double(Int32.max)).contains(topKNumber) else {
            throw APIError(status: 400, message: "top_k must be an integer between 0 and 2147483647", code: "invalid_request")
        }
        let topK = Int(topKNumber)
        let repetitionPenalty = try optionalStrictSamplingNumber(dict["repetition_penalty"], key: "repetition_penalty") ?? 1
        guard repetitionPenalty.isFinite, repetitionPenalty > 0,
              Float(repetitionPenalty).isFinite, Float(repetitionPenalty) > 0 else {
            throw APIError(status: 400, message: "repetition_penalty must be a positive finite Float-representable number", code: "invalid_request")
        }

        let n = try optionalInt(dict["n"], key: "n") ?? 1
        guard n == 1 else {
            throw APIError(status: 400, message: "n must be 1", code: "invalid_request")
        }

        let stream = try optionalBool(dict["stream"], key: "stream") ?? false
        if dict["parallel_tool_calls"] is NSNull {
            throw APIError(status: 400, message: "parallel_tool_calls must be a boolean", code: "invalid_request")
        }
        let parallelToolCalls = try optionalBool(dict["parallel_tool_calls"], key: "parallel_tool_calls")

        if let streamOptions = dict["stream_options"], !(streamOptions is NSNull), !(streamOptions is [String: Any]) {
            throw APIError(status: 400, message: "stream_options must be an object", code: "invalid_request")
        }
        let streamOptionKeys = Set((dict["stream_options"] as? [String: Any]).map { Array($0.keys) } ?? [])

        let stop = try parseStop(dict["stop"])
        let presencePenalty = try optionalDouble(dict["presence_penalty"], key: "presence_penalty") ?? 0.0
        guard (-2.0 ... 2.0).contains(presencePenalty) else {
            throw APIError(status: 400, message: "presence_penalty must be between -2.0 and 2.0", code: "invalid_request")
        }

        let frequencyPenalty = try optionalDouble(dict["frequency_penalty"], key: "frequency_penalty") ?? 0.0
        guard (-2.0 ... 2.0).contains(frequencyPenalty) else {
            throw APIError(status: 400, message: "frequency_penalty must be between -2.0 and 2.0", code: "invalid_request")
        }

        let seed = try optionalInt(dict["seed"], key: "seed")
        let reasoningEffort: String?
        switch dict["reasoning_effort"] {
        case nil, is NSNull:
            reasoningEffort = nil
        case let value as String where acceptedReasoningEfforts.contains(value):
            reasoningEffort = value
        default:
            throw APIError(status: 400, message: "reasoning_effort must be one of none, minimal, low, medium, high, xhigh, max", code: "invalid_request", param: "reasoning_effort")
        }
        if let user = dict["user"], !(user is NSNull), !(user is String) {
            throw APIError(status: 400, message: "user must be a string", code: "invalid_request")
        }

        let schemaRawByteCount = rawJSONValueByteCount(
            in: data,
            path: ["response_format", "json_schema", "schema"]
        )
        let responseFormat = try parseResponseFormat(dict["response_format"], rawSchemaByteCount: schemaRawByteCount)
        let messages = try rawMessages.enumerated().map { index, raw in
            try ChatMessage.parse(raw, index: index)
        }
        let containsNonTextMessageContentPart = Self.containsNonTextMessageContentPart(rawMessages)
        try RequestValidation.validate(messages)

        try validateTools(dict["tools"])
        try validateToolChoice(dict["tool_choice"])
        try validateOptionalJSONBool(dict["logprobs"], key: "logprobs")
        _ = try optionalInt(dict["top_logprobs"], key: "top_logprobs")
        _ = try optionalJSONValue(dict["logit_bias"])

        let promptSource = try ChatCompletionPromptSource(
            dict: dict,
            rawMessages: rawMessages,
            effectiveMaxTokens: maxTokens
        )

        return ChatCompletionRequest(
            model: model,
            messages: messages,
            maxTokens: maxTokens,
            temperature: temperature,
            topP: topP,
            stream: stream,
            parallelToolCalls: parallelToolCalls,
            stop: stop,
            presencePenalty: presencePenalty,
            frequencyPenalty: frequencyPenalty,
            seed: seed,
            responseFormat: responseFormat,
            promptSource: promptSource,
            conversationKey: nil,
            conversationCacheOnly: false,
            fleetCacheGrant: nil,
            requestID: nil,
            topLevelKeys: Set(dict.keys),
            streamOptionKeys: streamOptionKeys,
            containsNonTextMessageContentPart: containsNonTextMessageContentPart,
            ingestProvenance: .unknown,
            topK: topK,
            repetitionPenalty: repetitionPenalty,
            reasoningEffort: reasoningEffort,
            outputState: RequestOutputState()
        )
    }

    /// `cacheOnly` is the coordinator's SPEC-006-R012 auto-prefix marker; it
    /// is kept only when the key itself is valid.
    public func withConversationKey(_ key: String?, cacheOnly: Bool = false) -> ChatCompletionRequest {
        let validKey = Self.validConversationKey(key)
        return ChatCompletionRequest(
            model: model,
            messages: messages,
            maxTokens: maxTokens,
            temperature: temperature,
            topP: topP,
            stream: stream,
            parallelToolCalls: parallelToolCalls,
            stop: stop,
            presencePenalty: presencePenalty,
            frequencyPenalty: frequencyPenalty,
            seed: seed,
            responseFormat: responseFormat,
            promptSource: promptSource,
            conversationKey: validKey,
            conversationCacheOnly: validKey != nil && cacheOnly,
            fleetCacheGrant: nil,
            requestID: requestID,
            topLevelKeys: topLevelKeys,
            streamOptionKeys: streamOptionKeys,
            containsNonTextMessageContentPart: containsNonTextMessageContentPart,
            ingestProvenance: ingestProvenance,
            isRelayBlind: isRelayBlind,
            topK: topK,
            repetitionPenalty: repetitionPenalty,
            reasoningEffort: reasoningEffort,
            outputState: outputState
        )
    }

    /// Installs trusted fleet eligibility after the relay transport has
    /// authenticated and authorized the coordinator grant. A revoked token is
    /// refused without retaining a conversation key, preventing hot-only
    /// downgrade of a rejected fleet request. The grant does not change what
    /// kind of key it covers: the coordinator issues grants for auto-prefix
    /// keys too, so the cache-only marker survives when the grant names the
    /// key already installed (SPEC-048-R009).
    public func withFleetCacheGrant(_ grant: FleetConversationCacheGrant?) -> ChatCompletionRequest {
        let accepted = grant?.isValid == true ? grant : nil
        let keepsCacheOnly = conversationCacheOnly
            && accepted != nil
            && accepted?.conversationKey == conversationKey
        return ChatCompletionRequest(
            model: model,
            messages: messages,
            maxTokens: maxTokens,
            temperature: temperature,
            topP: topP,
            stream: stream,
            parallelToolCalls: parallelToolCalls,
            stop: stop,
            presencePenalty: presencePenalty,
            frequencyPenalty: frequencyPenalty,
            seed: seed,
            responseFormat: responseFormat,
            promptSource: promptSource,
            conversationKey: accepted?.conversationKey,
            conversationCacheOnly: keepsCacheOnly,
            fleetCacheGrant: accepted,
            requestID: requestID,
            topLevelKeys: topLevelKeys,
            streamOptionKeys: streamOptionKeys,
            containsNonTextMessageContentPart: containsNonTextMessageContentPart,
            ingestProvenance: ingestProvenance,
            isRelayBlind: isRelayBlind,
            topK: topK,
            repetitionPenalty: repetitionPenalty,
            reasoningEffort: reasoningEffort,
            outputState: outputState
        )
    }

    public func withRequestID(_ id: String?) -> ChatCompletionRequest {
        return ChatCompletionRequest(
            model: model,
            messages: messages,
            maxTokens: maxTokens,
            temperature: temperature,
            topP: topP,
            stream: stream,
            parallelToolCalls: parallelToolCalls,
            stop: stop,
            presencePenalty: presencePenalty,
            frequencyPenalty: frequencyPenalty,
            seed: seed,
            responseFormat: responseFormat,
            promptSource: promptSource,
            conversationKey: conversationKey,
            conversationCacheOnly: conversationCacheOnly,
            fleetCacheGrant: fleetCacheGrant,
            requestID: Self.validRequestID(id),
            topLevelKeys: topLevelKeys,
            streamOptionKeys: streamOptionKeys,
            containsNonTextMessageContentPart: containsNonTextMessageContentPart,
            ingestProvenance: ingestProvenance,
            isRelayBlind: isRelayBlind,
            topK: topK,
            repetitionPenalty: repetitionPenalty,
            reasoningEffort: reasoningEffort,
            outputState: outputState
        )
    }

    /// Applies a coordinator-authenticated output ceiling without changing
    /// the buyer-authored prompt source used by receipt canonicalization.
    public func withMaxTokensLimit(_ limit: Int) -> ChatCompletionRequest {
        precondition(limit >= 0, "max token limit must be non-negative")
        return ChatCompletionRequest(
            model: model,
            messages: messages,
            maxTokens: min(maxTokens ?? limit, limit),
            temperature: temperature,
            topP: topP,
            stream: stream,
            parallelToolCalls: parallelToolCalls,
            stop: stop,
            presencePenalty: presencePenalty,
            frequencyPenalty: frequencyPenalty,
            seed: seed,
            responseFormat: responseFormat,
            promptSource: promptSource,
            conversationKey: conversationKey,
            conversationCacheOnly: conversationCacheOnly,
            fleetCacheGrant: fleetCacheGrant,
            requestID: requestID,
            topLevelKeys: topLevelKeys,
            streamOptionKeys: streamOptionKeys,
            containsNonTextMessageContentPart: containsNonTextMessageContentPart,
            ingestProvenance: ingestProvenance,
            isRelayBlind: isRelayBlind,
            topK: topK,
            repetitionPenalty: repetitionPenalty,
            reasoningEffort: reasoningEffort,
            outputState: outputState
        )
    }

    /// SPEC-037 FR-KVP11: stamp the ingest boundary. Called once at each ingest
    /// site (direct-HTTP header path / relay / Tier-2), parallel to the key.
    public func withIngestProvenance(_ provenance: KVIngestProvenance) -> ChatCompletionRequest {
        return ChatCompletionRequest(
            model: model,
            messages: messages,
            maxTokens: maxTokens,
            temperature: temperature,
            topP: topP,
            stream: stream,
            parallelToolCalls: parallelToolCalls,
            stop: stop,
            presencePenalty: presencePenalty,
            frequencyPenalty: frequencyPenalty,
            seed: seed,
            responseFormat: responseFormat,
            promptSource: promptSource,
            conversationKey: conversationKey,
            conversationCacheOnly: conversationCacheOnly,
            fleetCacheGrant: fleetCacheGrant,
            requestID: requestID,
            topLevelKeys: topLevelKeys,
            streamOptionKeys: streamOptionKeys,
            containsNonTextMessageContentPart: containsNonTextMessageContentPart,
            ingestProvenance: provenance,
            isRelayBlind: isRelayBlind,
            topK: topK,
            repetitionPenalty: repetitionPenalty,
            reasoningEffort: reasoningEffort,
            outputState: outputState
        )
    }

    public func withRelayBlind(_ value: Bool) -> ChatCompletionRequest {
        return ChatCompletionRequest(
            model: model,
            messages: messages,
            maxTokens: maxTokens,
            temperature: temperature,
            topP: topP,
            stream: stream,
            parallelToolCalls: parallelToolCalls,
            stop: stop,
            presencePenalty: presencePenalty,
            frequencyPenalty: frequencyPenalty,
            seed: seed,
            responseFormat: responseFormat,
            promptSource: promptSource,
            conversationKey: conversationKey,
            conversationCacheOnly: conversationCacheOnly,
            fleetCacheGrant: fleetCacheGrant,
            requestID: requestID,
            topLevelKeys: topLevelKeys,
            streamOptionKeys: streamOptionKeys,
            containsNonTextMessageContentPart: containsNonTextMessageContentPart,
            ingestProvenance: ingestProvenance,
            isRelayBlind: value,
            topK: topK,
            repetitionPenalty: repetitionPenalty,
            reasoningEffort: reasoningEffort,
            outputState: outputState
        )
    }

    private static func containsNonTextMessageContentPart(_ rawMessages: [Any]) -> Bool {
        for raw in rawMessages {
            guard let message = raw as? [String: Any],
                  let parts = message["content"] as? [Any] else {
                continue
            }
            for rawPart in parts {
                guard let part = rawPart as? [String: Any],
                      let type = part["type"] as? String else {
                    continue
                }
                if type != "text" {
                    return true
                }
            }
        }
        return false
    }

    private static func validConversationKey(_ key: String?) -> String? {
        guard let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.hasPrefix("conv:"),
              trimmed.count > "conv:".count,
              trimmed.utf8.count <= 256
        else {
            return nil
        }
        guard trimmed.unicodeScalars.allSatisfy({ scalar in
            scalar.value >= 0x20 && scalar.value != 0x7f
        }) else {
            return nil
        }
        return trimmed
    }

    public static func normalizedRequestID(_ id: String) -> String? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= 512
        else {
            return nil
        }
        guard trimmed.unicodeScalars.allSatisfy({ scalar in
            scalar.value >= 0x20 && scalar.value != 0x7f
        }) else {
            return nil
        }
        return trimmed
    }

    private static func validRequestID(_ id: String?) -> String? {
        guard let id else { return nil }
        return normalizedRequestID(id)
    }

    init(
        model: String,
        messages: [ChatMessage],
        maxTokens: Int?,
        temperature: Double,
        topP: Double,
        stream: Bool,
        parallelToolCalls: Bool?,
        stop: [String],
        presencePenalty: Double,
        frequencyPenalty: Double,
        seed: Int?,
        responseFormat: ResponseFormat,
        promptSource: ChatCompletionPromptSource,
        conversationKey: String?,
        conversationCacheOnly: Bool = false,
        fleetCacheGrant: FleetConversationCacheGrant?,
        requestID: String?,
        topLevelKeys: Set<String>,
        streamOptionKeys: Set<String>,
        containsNonTextMessageContentPart: Bool,
        ingestProvenance: KVIngestProvenance = .unknown,
        isRelayBlind: Bool = false,
        topK: Int = 0,
        repetitionPenalty: Double = 1,
        reasoningEffort: String? = nil,
        outputState: RequestOutputState = RequestOutputState()
    ) {
        self.reasoningEffort = reasoningEffort
        self.outputState = outputState
        self.model = model
        self.messages = messages
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.repetitionPenalty = repetitionPenalty
        self.stream = stream
        self.parallelToolCalls = parallelToolCalls
        self.stop = stop
        self.presencePenalty = presencePenalty
        self.frequencyPenalty = frequencyPenalty
        self.seed = seed
        self.responseFormat = responseFormat
        self.promptSource = promptSource
        self.conversationKey = conversationKey
        self.conversationCacheOnly = conversationKey != nil && conversationCacheOnly
        self.fleetCacheGrant = fleetCacheGrant
        self.requestID = requestID
        self.topLevelKeys = topLevelKeys
        self.streamOptionKeys = streamOptionKeys
        self.containsNonTextMessageContentPart = containsNonTextMessageContentPart
        self.ingestProvenance = ingestProvenance
        self.isRelayBlind = isRelayBlind
    }

    public func validateModelMatches(_ loadedModel: String?, aliases: [String] = []) throws {
        guard let loadedModel else {
            throw APIError(status: 503, message: "Model not loaded", type: "server_error", code: "model_not_loaded")
        }
        if Self.asciiCaseInsensitiveEquals(model, loadedModel) {
            return
        }
        for alias in aliases where !alias.isEmpty && Self.asciiCaseInsensitiveEquals(model, alias) {
            return
        }
        throw APIError(status: 404, message: "Model not found", code: "model_not_found")
    }

    public var allowsSpeculativeDecoding: Bool {
        guard temperature == 0.0,
              topP == 1.0,
              topK == 0,
              repetitionPenalty == 1.0,
              presencePenalty == 0.0,
              frequencyPenalty == 0.0,
              stop.isEmpty,
              conversationKey == nil, // ConversationCache and speculative KV must not share (SPEC-037 FR-KVP2.5; auto-prefix keys also force ordinary decode)
              isPlainTextResponseFormat,
              !hasToolMessagesOrAssistantToolCalls, // Pi/Cline tool loops cannot spec-decode under SPEC-028 FR-5
              Self.hasNoToolEntries(promptSource.tools),
              Self.isAbsentOrNull(promptSource.toolChoice),
              Self.isAbsentNullOrFalse(promptSource.logprobs),
              Self.isAbsentOrNull(promptSource.topLogprobs),
              Self.isAbsentOrNull(promptSource.logitBias)
        else {
            return false
        }
        return true
    }

    private var isPlainTextResponseFormat: Bool {
        if case .text = responseFormat {
            return true
        }
        return false
    }

    private var hasToolMessagesOrAssistantToolCalls: Bool {
        messages.contains { message in
            if message.role == .tool {
                return true
            }
            return message.toolCalls?.isEmpty == false
        }
    }

    private static func hasNoToolEntries(_ value: JSONValue?) -> Bool {
        guard let value else { return true }
        switch value {
        case .null:
            return true
        case .array(let entries):
            return entries.isEmpty
        default:
            return false
        }
    }

    private static func isAbsentOrNull(_ value: JSONValue?) -> Bool {
        guard let value else { return true }
        if case .null = value {
            return true
        }
        return false
    }

    private static func isAbsentNullOrFalse(_ value: JSONValue?) -> Bool {
        guard let value else { return true }
        switch value {
        case .null:
            return true
        case .bool(let bool):
            return !bool
        default:
            return false
        }
    }

    private static func asciiCaseInsensitiveEquals(_ lhs: String, _ rhs: String) -> Bool {
        guard lhs.utf8.count == rhs.utf8.count else { return false }
        return zip(lhs.utf8, rhs.utf8).allSatisfy { asciiFold($0) == asciiFold($1) }
    }

    private static func asciiFold(_ byte: UInt8) -> UInt8 {
        if byte >= 65, byte <= 90 {
            return byte + 32
        }
        return byte
    }
}

public struct ChatCompletionPromptSource: Equatable, Sendable {
    public let model: JSONValue
    public let messages: [JSONValue]
    public let tools: JSONValue?
    public let temperature: JSONValue?
    public let topP: JSONValue?
    public let maxTokens: JSONValue?
    public let stop: JSONValue?
    public let seed: JSONValue?
    public let responseFormat: JSONValue?
    public let toolChoice: JSONValue?
    public let presencePenalty: JSONValue?
    public let frequencyPenalty: JSONValue?
    public let logitBias: JSONValue?
    public let logprobs: JSONValue?
    public let topLogprobs: JSONValue?
    public let n: JSONValue?
    public let topK: JSONValue?
    public let minP: JSONValue?
    public let repetitionPenalty: JSONValue?

    init(dict: [String: Any], rawMessages: [Any], effectiveMaxTokens: Int?) throws {
        self.model = try JSONValue.parse(dict["model"] as Any)
        self.messages = try rawMessages.map { try JSONValue.parse($0) }
        self.tools = try optionalJSONValue(dict["tools"])
        self.temperature = try optionalJSONValue(dict["temperature"])
        self.topP = try optionalJSONValue(dict["top_p"])
        self.maxTokens = effectiveMaxTokens.map(JSONValue.int)
        self.stop = try optionalJSONValue(dict["stop"])
        self.seed = try optionalJSONValue(dict["seed"])
        self.responseFormat = try optionalJSONValue(dict["response_format"])
        self.toolChoice = try optionalJSONValue(dict["tool_choice"])
        self.presencePenalty = try optionalJSONValue(dict["presence_penalty"])
        self.frequencyPenalty = try optionalJSONValue(dict["frequency_penalty"])
        self.logitBias = try optionalJSONValue(dict["logit_bias"])
        self.logprobs = try optionalJSONValue(dict["logprobs"])
        self.topLogprobs = try optionalJSONValue(dict["top_logprobs"])
        self.n = try optionalJSONValue(dict["n"])
        self.topK = try optionalJSONValue(dict["top_k"])
        self.minP = try optionalJSONValue(dict["min_p"])
        self.repetitionPenalty = try optionalJSONValue(dict["repetition_penalty"])
    }
}

public enum ChatRole: String, Sendable {
    case system
    case user
    case assistant
    case tool
}

public struct ChatMessage: Sendable {
    public let role: ChatRole
    public let content: String?
    public let reasoningContent: String?
    public let toolCallID: String?
    public let toolCalls: [ToolCall]?

    public init(role: ChatRole, content: String?, toolCallID: String? = nil, toolCalls: [ToolCall]? = nil, reasoningContent: String? = nil) {
        self.role = role
        self.content = content
        self.reasoningContent = reasoningContent
        self.toolCallID = toolCallID
        self.toolCalls = toolCalls
    }

    static func parse(_ raw: Any, index: Int) throws -> ChatMessage {
        guard let dict = raw as? [String: Any] else {
            throw APIError(status: 400, message: "messages[\(index)] must be an object", code: "invalid_request")
        }
        guard let roleValue = dict["role"] as? String, let role = ChatRole(rawValue: roleValue) else {
            throw APIError(status: 400, message: "messages[\(index)].role is invalid", code: "invalid_request")
        }

        switch role {
        case .system, .user:
            let content = try textProjection(from: dict["content"], messageIndex: index, allowNull: false)
            // The text projection is not the native execution input for media.
            // Preserve image-only user turns for the qualified vision path (and
            // loopback forwarding); native admission must validate raw parts.
            let hasUserImage = role == .user && (dict["content"] as? [[String: Any]])?
                .contains(where: { $0["type"] as? String == "image_url" }) == true
            guard let content, !content.isEmpty || hasUserImage else {
                throw APIError(status: 400, message: "messages[\(index)].content must be non-empty", code: "invalid_request")
            }
            return ChatMessage(role: role, content: content, toolCallID: nil, toolCalls: nil)
        case .assistant:
            let content = try textProjection(from: dict["content"], messageIndex: index, allowNull: true)
            let parsedToolCalls: [ToolCall]?
            if let toolCalls = dict["tool_calls"], !(toolCalls is NSNull) {
                parsedToolCalls = try parseAssistantToolCalls(toolCalls, messageIndex: index)
            } else if content == nil {
                throw APIError(status: 400, message: "assistant message requires content or tool_calls", code: "invalid_request")
            } else {
                parsedToolCalls = nil
            }
            // `reasoning` is the common alias (OpenRouter, vLLM); a non-empty
            // string `reasoning_content` wins when a client sends both, and an
            // empty one counts as absent.
            let primary = dict["reasoning_content"] as? String
            let alias = dict["reasoning"] as? String
            let reasoning = primary?.isEmpty == false ? primary : (alias?.isEmpty == false ? alias : primary ?? alias)
            return ChatMessage(
                role: role, content: content, toolCallID: nil, toolCalls: parsedToolCalls,
                reasoningContent: reasoning
            )
        case .tool:
            guard let toolCallID = dict["tool_call_id"] as? String, !toolCallID.isEmpty else {
                throw APIError(status: 400, message: "tool message requires tool_call_id", code: "invalid_tool_call_id", param: "messages[\(index)].tool_call_id")
            }
            guard !(dict["content"] is NSNull) else {
                throw APIError(status: 400, message: "tool message requires content", code: "invalid_request", param: "messages[\(index)].content")
            }
            guard let content = try textProjection(from: dict["content"], messageIndex: index, allowNull: false) else {
                throw APIError(status: 400, message: "tool message requires content", code: "invalid_request", param: "messages[\(index)].content")
            }
            return ChatMessage(role: role, content: content, toolCallID: toolCallID, toolCalls: nil)
        }
    }
}

public struct ToolCall: Equatable, Sendable {
    public let id: String
    public let functionName: String
    public let arguments: String

    public init(id: String, functionName: String, arguments: String) {
        self.id = id
        self.functionName = functionName
        self.arguments = arguments
    }
}

public enum ResponseFormat: Sendable {
    case text
    case jsonObject
    case jsonSchema(JSONSchemaSpec)
}

public struct JSONSchemaSpec: Sendable {
    public let name: String
    public let description: String?
    public let strict: Bool
    public let schema: JSONValue

    public init(name: String, description: String?, strict: Bool = true, schema: JSONValue) {
        self.name = name
        self.description = description
        self.strict = strict
        self.schema = schema
    }
}

public struct APIError: Error, Sendable {
    private static let retryableByCode: [String: Bool] = [
        "byte_cap_exceeded": false,
        "response_byte_cap_exceeded": false,
        "malformed_tool_call_final_json": true,
        "provider_stream_downgraded": true,
        "json_schema_missing_name": false,
        "json_schema_missing_schema": false,
        "json_schema_invalid_name": false,
        "json_schema_non_strict_unsupported": false,
        "streaming_json_schema_unsupported": false,
        "streaming_json_object_unsupported": false,
        "json_schema_unsupported_keyword": false,
        "json_schema_strict_requires_additional_properties_false": false,
        "json_schema_strict_requires_all_properties_required": false,
        "json_schema_invalid_const_or_enum_type": false,
        "json_schema_too_deep": false,
        "json_schema_too_large": false,
        "request_content_encoding_unsupported": false,
        "malformed_json_response": true,
        "json_schema_validation_failed": true,
        "provider_timeout": false,
        "request_body_too_large": false,
        "tool_result_too_large": false,
        "tool_results_aggregate_too_large": false,
        "tool_call_arguments_too_large": false,
        "tool_call_arguments_aggregate_too_large": false,
        "messages_too_long": false,
        "too_many_tool_calls": false,
        // SPEC-018 §3.1.1: an auto-mode turn whose every call was dropped.
        // The same request is likely to fail the same way.
        "tool_calls_dropped": false,
        "invalid_tool_call_id": false,
        "tool_call_id_not_found": false,
        "duplicate_tool_call_id": false,
        "tool_call_result_out_of_order": false,
        "unsupported_modelID_for_multi_turn": false,
        // SPEC-038 AC-25 (`:614`): a queue-pressure rejection MUST carry
        // bounded retry guidance. Both codes reject pre-admission with no
        // work done, so the same request is safe to re-send once the batch
        // drains; declaring them non-retryable contradicts that clause and
        // suppresses the gateway's `Retry-After`
        // (`phase5-gateway/internal/router/server.go` `setGatewayRetryAfter`
        // returns early when the resolved value is false).
        "continuous_batching_stream_backpressure": true,
        "continuous_batching_queue_wait_timeout": true,
    ]

    public let status: Int
    public let message: String
    public let type: String
    public let code: String
    public let param: String?
    public let retryableOverride: Bool?
    public let inferenceRan: Bool
    public let settlementRan: Bool
    /// SPEC-018 §3.1.1: the token usage of a turn that ran to its end and
    /// bills as a completed reply although it ends in this error
    /// (`tool_calls_dropped`). Nil for every other error.
    public var billedUsage: BilledUsage? = nil

    public struct BilledUsage: Equatable, Sendable {
        public let promptTokens: Int
        public let cachedPromptTokens: Int
        public let completionTokens: Int
        public let reasoningTokens: Int
        /// The settlement disposition (raw value) of the result that ran
        /// the turn, and the model hash of the snapshot that served it: the
        /// relay signs the turn's receipt from them (SPEC-022). Nil when the
        /// runtime did not attach them; then no receipt is signed.
        public var settlementDisposition: String?
        public var servedModelHash: String?

        public init(
            promptTokens: Int,
            cachedPromptTokens: Int,
            completionTokens: Int,
            reasoningTokens: Int,
            settlementDisposition: String? = nil,
            servedModelHash: String? = nil
        ) {
            self.promptTokens = promptTokens
            self.cachedPromptTokens = cachedPromptTokens
            self.completionTokens = completionTokens
            self.reasoningTokens = reasoningTokens
            self.settlementDisposition = settlementDisposition
            self.servedModelHash = servedModelHash
        }
    }

    public init(
        status: Int,
        message: String,
        type: String = "invalid_request_error",
        code: String,
        param: String? = nil,
        retryable: Bool? = nil,
        inferenceRan: Bool = false,
        settlementRan: Bool = false
    ) {
        self.status = status
        self.message = message
        self.type = type
        self.code = code
        self.param = param
        self.retryableOverride = retryable
        self.inferenceRan = inferenceRan
        self.settlementRan = settlementRan
    }

    public var envelope: [String: Any] {
        let paramValue: Any = param ?? NSNull()
        return [
            "error": [
                "message": message,
                "type": type,
                "param": paramValue,
                "code": code,
                "retryable": retryableOverride ?? Self.retryableByCode[code] ?? false,
                "request_id": NSNull(),
                "inference_ran": inferenceRan,
                "settlement_ran": settlementRan,
            ]
        ]
    }
}

private func optionalInt(_ raw: Any?, key: String) throws -> Int? {
    guard let raw, !(raw is NSNull) else { return nil }
    if let number = raw as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            throw APIError(status: 400, message: "\(key) must be an integer", code: "invalid_request")
        }
        let objCType = String(cString: number.objCType)
        if objCType == "f" || objCType == "d" {
            let double = number.doubleValue
            guard double.rounded(.towardZero) == double,
                  double >= Double(Int.min),
                  double <= Double(Int.max) else {
                throw APIError(status: 400, message: "\(key) must be an integer", code: "invalid_request")
            }
            return number.intValue
        }
        return number.intValue
    }
    guard let int = raw as? Int else {
        throw APIError(status: 400, message: "\(key) must be an integer", code: "invalid_request")
    }
    return int
}

private func effectiveMaxTokens(in dict: [String: Any]) throws -> Int? {
    let maxTokens = try optionalInt(dict["max_tokens"], key: "max_tokens")
    let maxCompletionTokens = try optionalInt(dict["max_completion_tokens"], key: "max_completion_tokens")
    if let maxTokens, let maxCompletionTokens, maxTokens != maxCompletionTokens {
        throw APIError(
            status: 400,
            message: "max_tokens and max_completion_tokens must match when both are supplied",
            code: "invalid_request"
        )
    }
    return maxTokens ?? maxCompletionTokens
}

/// Foundation bridges JSON booleans to NSNumber, so do not accept numbers by
/// an `as? Double` cast alone at this native sampler boundary.
private func optionalStrictSamplingNumber(_ raw: Any?, key: String) throws -> Double? {
    guard let raw, !(raw is NSNull) else { return nil }
    guard let number = raw as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID() else {
        throw APIError(status: 400, message: "\(key) must be a number", code: "invalid_request")
    }
    return number.doubleValue
}

private func optionalDouble(_ raw: Any?, key: String) throws -> Double? {
    guard let raw, !(raw is NSNull) else { return nil }
    if let double = raw as? Double {
        return double
    }
    if let int = raw as? Int {
        return Double(int)
    }
    throw APIError(status: 400, message: "\(key) must be a number", code: "invalid_request")
}

private func optionalBool(_ raw: Any?, key: String) throws -> Bool? {
    guard let raw, !(raw is NSNull) else { return nil }
    guard let bool = raw as? Bool else {
        throw APIError(status: 400, message: "\(key) must be a boolean", code: "invalid_request")
    }
    return bool
}

private func optionalJSONValue(_ raw: Any?) throws -> JSONValue? {
    guard let raw else { return nil }
    return try JSONValue.parse(raw)
}

private func validateOptionalJSONBool(_ raw: Any?, key: String) throws {
    guard let raw, !(raw is NSNull) else { return }
    guard raw is Bool else {
        throw APIError(status: 400, message: "\(key) must be a boolean", code: "invalid_request")
    }
}

private func parseStop(_ raw: Any?) throws -> [String] {
    guard let raw, !(raw is NSNull) else { return [] }
    let stops: [String]
    if let stop = raw as? String {
        stops = [stop]
    } else if let stopList = raw as? [Any] {
        stops = try stopList.map { rawStop in
            guard let stop = rawStop as? String else {
                throw APIError(status: 400, message: "stop entries must be strings", code: "invalid_request")
            }
            return stop
        }
    } else {
        throw APIError(status: 400, message: "stop must be a string or array", code: "invalid_request")
    }
    guard stops.count <= 4 else {
        throw APIError(status: 400, message: "stop may contain at most 4 sequences", code: "invalid_request")
    }
    return stops
}

private func parseResponseFormat(_ raw: Any?, rawSchemaByteCount: Int?) throws -> ResponseFormat {
    guard let raw, !(raw is NSNull) else { return .text }
    guard let dict = raw as? [String: Any], let type = dict["type"] as? String else {
        throw APIError(status: 400, message: "response_format.type must be text, json_object, or json_schema", code: "invalid_request")
    }
    switch type {
    case "text":
        return .text
    case "json_object":
        return .jsonObject
    case "json_schema":
        guard let rawSpec = dict["json_schema"] as? [String: Any] else {
            throw APIError(status: 400, message: "response_format.json_schema must be an object", code: "json_schema_missing_schema", param: "response_format.json_schema")
        }
        guard let name = rawSpec["name"] as? String else {
            throw APIError(status: 400, message: "response_format.json_schema.name is required", code: "json_schema_missing_name", param: "response_format.json_schema.name")
        }
        guard isValidJSONSchemaName(name) else {
            throw APIError(status: 400, message: "response_format.json_schema.name must match ^[A-Za-z0-9_-]{1,64}$", code: "json_schema_invalid_name", param: "response_format.json_schema.name")
        }
        let description = rawSpec["description"] as? String
        // SPEC-019 v0.3.0 §1a: explicit true is strict, explicit false is
        // non-strict, absent is strict only when the schema fits the subset.
        let explicitStrict = try optionalBool(rawSpec["strict"], key: "response_format.json_schema.strict")
        guard let rawSchema = rawSpec["schema"], !(rawSchema is NSNull) else {
            throw APIError(status: 400, message: "response_format.json_schema.schema is required", code: "json_schema_missing_schema", param: "response_format.json_schema.schema")
        }
        if let rawSchemaByteCount, rawSchemaByteCount > JSONSchemaValidator.maxSchemaBytes {
            throw APIError(status: 413, message: "response_format.json_schema.schema exceeds 16384 bytes", code: "json_schema_too_large", param: "response_format.json_schema.schema")
        }
        let schema = try JSONValue.parse(rawSchema)
        guard try schema.deterministicJSONString().utf8.count <= JSONSchemaValidator.maxSchemaBytes else {
            throw APIError(status: 413, message: "response_format.json_schema.schema exceeds 16384 bytes", code: "json_schema_too_large", param: "response_format.json_schema.schema")
        }
        var strict = false
        if explicitStrict != false {
            do {
                try JSONSchemaValidator.validateSchemaShape(schema: schema)
                strict = true
            } catch where explicitStrict == nil {
                strict = false
            }
        }
        if !strict {
            try JSONSchemaValidator.validateNonStrictSchemaShape(schema: schema)
        }
        return .jsonSchema(JSONSchemaSpec(name: name, description: description, strict: strict, schema: schema))
    default:
        throw APIError(status: 400, message: "response_format.type must be text, json_object, or json_schema", code: "invalid_request")
    }
}

private func isValidJSONSchemaName(_ name: String) -> Bool {
    let bytes = Array(name.utf8)
    guard (1 ... 64).contains(bytes.count) else { return false }
    return bytes.allSatisfy { byte in
        (byte >= 65 && byte <= 90) ||
            (byte >= 97 && byte <= 122) ||
            (byte >= 48 && byte <= 57) ||
            byte == 95 ||
            byte == 45
    }
}

private func rawJSONValueByteCount(in data: Data, path: [String]) -> Int? {
    guard !path.isEmpty else { return nil }
    let scanner = RawJSONPathScanner(bytes: Array(data))
    return (try? scanner.valueRange(at: path))?.count
}

private struct RawJSONPathScanner {
    let bytes: [UInt8]

    func valueRange(at path: [String]) throws -> Range<Int>? {
        var index = 0
        skipWhitespace(&index)
        return try findInObject(&index, path: path)
    }

    private func findInObject(_ index: inout Int, path: [String]) throws -> Range<Int>? {
        skipWhitespace(&index)
        guard consume(&index, byte: UInt8(ascii: "{")) else { return nil }
        skipWhitespace(&index)
        if consume(&index, byte: UInt8(ascii: "}")) {
            return nil
        }
        while index < bytes.count {
            skipWhitespace(&index)
            let key = try parseString(&index)
            skipWhitespace(&index)
            guard consume(&index, byte: UInt8(ascii: ":")) else { throw RawJSONScanError.invalidJSON }
            skipWhitespace(&index)
            let valueStart = index
            if key == path[0] {
                if path.count == 1 {
                    try skipValue(&index)
                    return valueStart ..< index
                }
                var nestedIndex = index
                if let found = try findInObject(&nestedIndex, path: Array(path.dropFirst())) {
                    return found
                }
            }
            try skipValue(&index)
            skipWhitespace(&index)
            if consume(&index, byte: UInt8(ascii: "}")) {
                return nil
            }
            guard consume(&index, byte: UInt8(ascii: ",")) else { throw RawJSONScanError.invalidJSON }
        }
        throw RawJSONScanError.invalidJSON
    }

    private func skipValue(_ index: inout Int) throws {
        skipWhitespace(&index)
        guard index < bytes.count else { throw RawJSONScanError.invalidJSON }
        switch bytes[index] {
        case UInt8(ascii: "{"):
            try skipObject(&index)
        case UInt8(ascii: "["):
            try skipArray(&index)
        case UInt8(ascii: "\""):
            try skipString(&index)
        case UInt8(ascii: "t"):
            try consumeLiteral("true", &index)
        case UInt8(ascii: "f"):
            try consumeLiteral("false", &index)
        case UInt8(ascii: "n"):
            try consumeLiteral("null", &index)
        default:
            try skipNumber(&index)
        }
    }

    private func skipObject(_ index: inout Int) throws {
        guard consume(&index, byte: UInt8(ascii: "{")) else { throw RawJSONScanError.invalidJSON }
        skipWhitespace(&index)
        if consume(&index, byte: UInt8(ascii: "}")) {
            return
        }
        while index < bytes.count {
            skipWhitespace(&index)
            try skipString(&index)
            skipWhitespace(&index)
            guard consume(&index, byte: UInt8(ascii: ":")) else { throw RawJSONScanError.invalidJSON }
            try skipValue(&index)
            skipWhitespace(&index)
            if consume(&index, byte: UInt8(ascii: "}")) {
                return
            }
            guard consume(&index, byte: UInt8(ascii: ",")) else { throw RawJSONScanError.invalidJSON }
        }
        throw RawJSONScanError.invalidJSON
    }

    private func skipArray(_ index: inout Int) throws {
        guard consume(&index, byte: UInt8(ascii: "[")) else { throw RawJSONScanError.invalidJSON }
        skipWhitespace(&index)
        if consume(&index, byte: UInt8(ascii: "]")) {
            return
        }
        while index < bytes.count {
            try skipValue(&index)
            skipWhitespace(&index)
            if consume(&index, byte: UInt8(ascii: "]")) {
                return
            }
            guard consume(&index, byte: UInt8(ascii: ",")) else { throw RawJSONScanError.invalidJSON }
        }
        throw RawJSONScanError.invalidJSON
    }

    private func parseString(_ index: inout Int) throws -> String {
        let start = index
        try skipString(&index)
        let data = Data(bytes[start ..< index])
        guard let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? String else {
            throw RawJSONScanError.invalidJSON
        }
        return value
    }

    private func skipString(_ index: inout Int) throws {
        guard consume(&index, byte: UInt8(ascii: "\"")) else { throw RawJSONScanError.invalidJSON }
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == UInt8(ascii: "\"") {
                return
            }
            if byte == UInt8(ascii: "\\") {
                guard index < bytes.count else { throw RawJSONScanError.invalidJSON }
                let escaped = bytes[index]
                index += 1
                if escaped == UInt8(ascii: "u") {
                    guard index + 4 <= bytes.count else { throw RawJSONScanError.invalidJSON }
                    index += 4
                }
                continue
            }
            guard byte >= 0x20 else { throw RawJSONScanError.invalidJSON }
        }
        throw RawJSONScanError.invalidJSON
    }

    private func skipNumber(_ index: inout Int) throws {
        let start = index
        if index < bytes.count, bytes[index] == UInt8(ascii: "-") {
            index += 1
        }
        guard index < bytes.count else { throw RawJSONScanError.invalidJSON }
        if bytes[index] == UInt8(ascii: "0") {
            index += 1
        } else if (UInt8(ascii: "1") ... UInt8(ascii: "9")).contains(bytes[index]) {
            index += 1
            while index < bytes.count, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(bytes[index]) {
                index += 1
            }
        } else {
            throw RawJSONScanError.invalidJSON
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            guard index < bytes.count, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(bytes[index]) else {
                throw RawJSONScanError.invalidJSON
            }
            while index < bytes.count, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(bytes[index]) {
                index += 1
            }
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
            index += 1
            if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
                index += 1
            }
            guard index < bytes.count, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(bytes[index]) else {
                throw RawJSONScanError.invalidJSON
            }
            while index < bytes.count, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(bytes[index]) {
                index += 1
            }
        }
        guard index > start else { throw RawJSONScanError.invalidJSON }
    }

    private func consumeLiteral(_ literal: String, _ index: inout Int) throws {
        for byte in literal.utf8 {
            guard consume(&index, byte: byte) else { throw RawJSONScanError.invalidJSON }
        }
    }

    private func skipWhitespace(_ index: inout Int) {
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: " "), UInt8(ascii: "\n"), UInt8(ascii: "\r"), UInt8(ascii: "\t"):
                index += 1
            default:
                return
            }
        }
    }

    private func consume(_ index: inout Int, byte: UInt8) -> Bool {
        guard index < bytes.count, bytes[index] == byte else { return false }
        index += 1
        return true
    }
}

private enum RawJSONScanError: Error {
    case invalidJSON
}

private func validateTools(_ raw: Any?) throws {
    guard let raw, !(raw is NSNull) else { return }
    guard let tools = raw as? [Any] else {
        throw APIError(status: 400, message: "tools must be an array", code: "invalid_tools")
    }
    for (index, rawTool) in tools.enumerated() {
        guard let tool = rawTool as? [String: Any] else {
            throw APIError(status: 400, message: "Invalid tools[\(index)]: must be an object", code: "invalid_tools")
        }
        guard tool["type"] as? String == "function" else {
            throw APIError(status: 400, message: "Invalid tools[\(index)]: type must be function", code: "invalid_tools")
        }
        guard let function = tool["function"] as? [String: Any] else {
            throw APIError(status: 400, message: "Invalid tools[\(index)]: missing function", code: "invalid_tools")
        }
        guard function["name"] is String else {
            throw APIError(status: 400, message: "Invalid tools[\(index)]: missing function.name", code: "invalid_tools")
        }
        guard function["parameters"] is [String: Any] else {
            throw APIError(status: 400, message: "Invalid tools[\(index)]: missing function.parameters", code: "invalid_tools")
        }
        // The whole tool object is later walked recursively by `JSONValue.parse`
        // and the chat-template converter, both otherwise depth-unbounded. Bound
        // its container nesting here — at the untrusted-input boundary, before
        // any recursive walk — so those walks cannot overflow the native stack.
        //
        // This is a RAW structural recursion bound (a stack-safety backstop),
        // not a JSON-Schema logical-depth contract: it counts nested container
        // levels, each schema position measured from itself as depth 1 so the
        // tool/function wrapper does not consume budget. EVERY member is probed
        // — the `function`'s members (`parameters`, `description`, …) AND any
        // other key an over-permissive client may attach to the tool object —
        // because `JSONValue.parse` traverses all of them; probing only
        // `function` would leave a `tools[i].<other>` bypass. The limit reuses
        // the repo-wide `JSONSchemaValidator.maxDepth`, far above any realistic
        // tool schema (a handful of levels). The probe is iterative so it cannot
        // overflow on the very input it guards against.
        func rejectIfTooDeep(_ value: Any) throws {
            guard !jsonContainerNestingExceeds(value, limit: JSONSchemaValidator.maxDepth) else {
                throw APIError(status: 400, message: "Invalid tools[\(index)]: schema exceeds maximum nesting depth", code: "invalid_tools")
            }
        }
        for (key, member) in tool {
            if key == "function", let functionObject = member as? [String: Any] {
                for functionMember in functionObject.values { try rejectIfTooDeep(functionMember) }
            } else {
                try rejectIfTooDeep(member)
            }
        }
    }
}

/// Iterative (heap-stack) container-nesting probe over a Foundation JSON graph.
/// Depth counts nested container (object/array) levels only — scalar leaves do
/// not add depth — with `root` at depth 1. Returns `true` as soon as a
/// container is found deeper than `limit`, so native stack usage stays constant
/// regardless of how deeply nested `root` is. Exact boundary: a root whose
/// deepest container sits at level `limit` returns `false`; at `limit + 1`,
/// `true`.
func jsonContainerNestingExceeds(_ root: Any, limit: Int) -> Bool {
    var stack: [(node: Any, depth: Int)] = [(root, 1)]
    while let (node, depth) = stack.popLast() {
        if let dict = node as? [String: Any] {
            if depth > limit { return true }
            for value in dict.values { stack.append((value, depth + 1)) }
        } else if let array = node as? [Any] {
            if depth > limit { return true }
            for value in array { stack.append((value, depth + 1)) }
        }
    }
    return false
}

private func validateToolChoice(_ raw: Any?) throws {
    guard let raw, !(raw is NSNull) else { return }
    guard raw is String || raw is [String: Any] else {
        throw APIError(status: 400, message: "tool_choice must be a string or object", code: "invalid_tools")
    }
}

private func parseAssistantToolCalls(_ raw: Any, messageIndex: Int) throws -> [ToolCall] {
    guard let calls = raw as? [Any], !calls.isEmpty else {
        throw APIError(status: 400, message: "messages[\(messageIndex)].tool_calls must be a non-empty array", code: "invalid_tools")
    }
    return try calls.enumerated().map { index, rawCall in
        guard let call = rawCall as? [String: Any] else {
            throw APIError(status: 400, message: "Invalid messages[\(messageIndex)].tool_calls[\(index)]", code: "invalid_tools")
        }
        guard let id = call["id"] as? String, call["type"] as? String == "function",
              let function = call["function"] as? [String: Any],
              let name = function["name"] as? String,
              !name.isEmpty,
              let arguments = function["arguments"] as? String
        else {
            throw APIError(status: 400, message: "Invalid messages[\(messageIndex)].tool_calls[\(index)]", code: "invalid_tools")
        }
        guard arguments.utf8.count <= RequestValidation.toolCallArgumentsPerCallByteCap else {
            throw APIError(status: 413, message: "tool_call arguments exceed 1 MiB", code: "tool_call_arguments_too_large", param: "messages[\(messageIndex)].tool_calls[\(index)].function.arguments")
        }
        guard let data = arguments.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
        else {
            throw APIError(status: 400, message: "Invalid tool_call arguments JSON", code: "invalid_tools")
        }
        return ToolCall(id: id, functionName: name, arguments: arguments)
    }
}

private func textProjection(from raw: Any?, messageIndex: Int, allowNull: Bool) throws -> String? {
    guard let raw, !(raw is NSNull) else {
        if allowNull {
            return nil
        }
        throw APIError(status: 400, message: "messages[\(messageIndex)].content is invalid", code: "invalid_request")
    }
    if let string = raw as? String {
        return string
    }
    guard let parts = raw as? [Any] else {
        throw APIError(status: 400, message: "messages[\(messageIndex)].content is invalid", code: "invalid_request")
    }
    var textParts: [String] = []
    for (partIndex, rawPart) in parts.enumerated() {
        guard let part = rawPart as? [String: Any], let type = part["type"] as? String else {
            throw APIError(status: 400, message: "messages[\(messageIndex)].content[\(partIndex)] is invalid", code: "invalid_request")
        }
        switch type {
        case "text":
            guard Set(part.keys) == ["type", "text"] else {
                throw APIError(status: 400, message: "Text parts may contain only type and text", code: "unsupported_content_shape")
            }
            guard let text = part["text"] as? String else {
                throw APIError(status: 400, message: "messages[\(messageIndex)].content[\(partIndex)].text is invalid", code: "invalid_request")
            }
            textParts.append(text)
        case "image_url":
            guard Set(part.keys) == ["type", "image_url"] else {
                throw APIError(status: 400, message: "Image parts may contain only type and image_url", code: "unsupported_content_shape")
            }
            guard let imageURL = part["image_url"] as? [String: Any],
                  imageURL["url"] is String,
                  imageURL["detail"] == nil || imageURL["detail"] is NSNull || imageURL["detail"] is String else {
                throw APIError(status: 400, message: "messages[\(messageIndex)].content[\(partIndex)].image_url is invalid", code: "invalid_request")
            }
            guard Set(imageURL.keys).isSubset(of: ["url", "detail"]) else {
                throw APIError(status: 400, message: "image_url may contain only url and detail", code: "unsupported_content_shape")
            }
        case "input_audio":
            guard Set(part.keys) == ["type", "input_audio"] else {
                throw APIError(status: 400, message: "Audio parts may contain only type and input_audio", code: "unsupported_content_shape")
            }
            guard let inputAudio = part["input_audio"] as? [String: Any],
                  inputAudio["data"] is String,
                  inputAudio["format"] is String else {
                throw APIError(status: 400, message: "messages[\(messageIndex)].content[\(partIndex)].input_audio is invalid", code: "invalid_request")
            }
            guard Set(inputAudio.keys) == ["data", "format"] else {
                throw APIError(status: 400, message: "input_audio may contain only data and format", code: "unsupported_content_shape")
            }
        default:
            throw APIError(status: 400, message: "messages[\(messageIndex)].content[\(partIndex)].type is invalid", code: "invalid_request")
        }
    }
    return textParts.joined(separator: "\n")
}

private enum RequestValidation {
    static let rawBodyByteCap = 4 * 1024 * 1024
    static let toolResultPerMessageByteCap = 256 * 1024
    static let toolResultsAggregateByteCap = 1024 * 1024
    static let toolCallArgumentsPerCallByteCap = 1024 * 1024
    static let toolCallArgumentsAggregateByteCap = 2 * 1024 * 1024
    static let maxAssistantToolCalls = 128

    static func validate(_ messages: [ChatMessage]) throws {
        var assistantIDs: [String: Int] = [:]
        var duplicateAssistantID: String?
        var totalToolCalls = 0
        var aggregateArgumentsBytes = 0

        for (messageIndex, message) in messages.enumerated() {
            guard let calls = message.toolCalls else { continue }
            totalToolCalls += calls.count
            guard totalToolCalls <= maxAssistantToolCalls else {
                throw APIError(status: 400, message: "assistant tool_calls may contain at most 128 entries", code: "too_many_tool_calls")
            }
            for (callIndex, call) in calls.enumerated() {
                guard isRequestAcceptedToolCallID(call.id) else {
                    throw APIError(status: 400, message: "Invalid tool_call id", code: "invalid_tool_call_id", param: "messages[\(messageIndex)].tool_calls[\(callIndex)].id")
                }
                if assistantIDs[call.id] != nil {
                    duplicateAssistantID = call.id
                } else {
                    assistantIDs[call.id] = messageIndex
                }
                aggregateArgumentsBytes += call.arguments.utf8.count
                guard aggregateArgumentsBytes <= toolCallArgumentsAggregateByteCap else {
                    throw APIError(status: 413, message: "assistant-history tool_call arguments exceed aggregate cap", code: "tool_call_arguments_aggregate_too_large")
                }
            }
        }
        if duplicateAssistantID != nil {
            throw APIError(status: 400, message: "Duplicate assistant tool_call id", code: "duplicate_tool_call_id")
        }

        var fulfilledToolIDs: Set<String> = []
        var aggregateToolResultBytes = 0
        for (messageIndex, message) in messages.enumerated() where message.role == .tool {
            guard let toolCallID = message.toolCallID, isRequestAcceptedToolCallID(toolCallID) else {
                throw APIError(status: 400, message: "Invalid tool_call_id", code: "invalid_tool_call_id", param: "messages[\(messageIndex)].tool_call_id")
            }
            guard let assistantIndex = assistantIDs[toolCallID] else {
                throw APIError(status: 400, message: "tool_call_id does not reference an earlier assistant tool_call", code: "tool_call_id_not_found")
            }
            guard assistantIndex < messageIndex else {
                throw APIError(status: 400, message: "tool result appears before matching assistant tool_call", code: "tool_call_result_out_of_order")
            }
            guard !fulfilledToolIDs.contains(toolCallID) else {
                throw APIError(status: 400, message: "Duplicate tool result for tool_call_id", code: "duplicate_tool_call_id")
            }
            fulfilledToolIDs.insert(toolCallID)

            let contentBytes = message.content?.utf8.count ?? 0
            guard contentBytes <= toolResultPerMessageByteCap else {
                throw APIError(status: 413, message: "tool message content exceeds 256 KiB", code: "tool_result_too_large", param: "messages[\(messageIndex)].content")
            }
            aggregateToolResultBytes += contentBytes
            guard aggregateToolResultBytes <= toolResultsAggregateByteCap else {
                throw APIError(status: 413, message: "tool message content exceeds aggregate cap", code: "tool_results_aggregate_too_large")
            }
        }
    }

    static func isRequestAcceptedToolCallID(_ value: String) -> Bool {
        guard value.hasPrefix("call_") else { return false }
        let suffix = value.dropFirst(5)
        guard (16 ... 64).contains(suffix.utf8.count) else { return false }
        return suffix.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) ||
                (byte >= 65 && byte <= 90) ||
                (byte >= 97 && byte <= 122)
        }
    }
}
