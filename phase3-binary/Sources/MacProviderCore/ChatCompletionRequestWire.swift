import Foundation

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int.self) {
            self = .int(int)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSONValue")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .string(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        }
    }
}

extension ChatCompletionPromptSource: Codable {
    enum CodingKeys: String, CodingKey {
        case model, messages, tools, temperature, topP, maxTokens, stop, seed
        case responseFormat, toolChoice, presencePenalty, frequencyPenalty
        case logitBias, logprobs, topLogprobs, n, topK, minP, repetitionPenalty
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.model = try c.decode(JSONValue.self, forKey: .model)
        self.messages = try c.decode([JSONValue].self, forKey: .messages)
        self.tools = try c.decodeIfPresent(JSONValue.self, forKey: .tools)
        self.temperature = try c.decodeIfPresent(JSONValue.self, forKey: .temperature)
        self.topP = try c.decodeIfPresent(JSONValue.self, forKey: .topP)
        self.maxTokens = try c.decodeIfPresent(JSONValue.self, forKey: .maxTokens)
        self.stop = try c.decodeIfPresent(JSONValue.self, forKey: .stop)
        self.seed = try c.decodeIfPresent(JSONValue.self, forKey: .seed)
        self.responseFormat = try c.decodeIfPresent(JSONValue.self, forKey: .responseFormat)
        self.toolChoice = try c.decodeIfPresent(JSONValue.self, forKey: .toolChoice)
        self.presencePenalty = try c.decodeIfPresent(JSONValue.self, forKey: .presencePenalty)
        self.frequencyPenalty = try c.decodeIfPresent(JSONValue.self, forKey: .frequencyPenalty)
        self.logitBias = try c.decodeIfPresent(JSONValue.self, forKey: .logitBias)
        self.logprobs = try c.decodeIfPresent(JSONValue.self, forKey: .logprobs)
        self.topLogprobs = try c.decodeIfPresent(JSONValue.self, forKey: .topLogprobs)
        self.n = try c.decodeIfPresent(JSONValue.self, forKey: .n)
        self.topK = try c.decodeIfPresent(JSONValue.self, forKey: .topK)
        self.minP = try c.decodeIfPresent(JSONValue.self, forKey: .minP)
        self.repetitionPenalty = try c.decodeIfPresent(JSONValue.self, forKey: .repetitionPenalty)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(model, forKey: .model)
        try c.encode(messages, forKey: .messages)
        try c.encodeIfPresent(tools, forKey: .tools)
        try c.encodeIfPresent(temperature, forKey: .temperature)
        try c.encodeIfPresent(topP, forKey: .topP)
        try c.encodeIfPresent(maxTokens, forKey: .maxTokens)
        try c.encodeIfPresent(stop, forKey: .stop)
        try c.encodeIfPresent(seed, forKey: .seed)
        try c.encodeIfPresent(responseFormat, forKey: .responseFormat)
        try c.encodeIfPresent(toolChoice, forKey: .toolChoice)
        try c.encodeIfPresent(presencePenalty, forKey: .presencePenalty)
        try c.encodeIfPresent(frequencyPenalty, forKey: .frequencyPenalty)
        try c.encodeIfPresent(logitBias, forKey: .logitBias)
        try c.encodeIfPresent(logprobs, forKey: .logprobs)
        try c.encodeIfPresent(topLogprobs, forKey: .topLogprobs)
        try c.encodeIfPresent(n, forKey: .n)
        try c.encodeIfPresent(topK, forKey: .topK)
        try c.encodeIfPresent(minP, forKey: .minP)
        try c.encodeIfPresent(repetitionPenalty, forKey: .repetitionPenalty)
    }
}

public struct ChatCompletionRequestWire: Codable, Sendable {
    public struct MessageWire: Codable, Sendable {
        public let role: String
        public let content: String?
        public let reasoningContent: String?
        public let toolCallID: String?
        public let toolCalls: [ToolCallWire]?
    }

    public struct ToolCallWire: Codable, Sendable {
        public let id: String
        public let functionName: String
        public let arguments: String
    }

    public struct ResponseFormatWire: Codable, Sendable {
        public let kind: String
        public let schemaName: String?
        public let schemaDescription: String?
        public let schemaStrict: Bool?
        public let schema: JSONValue?
    }

    public struct FleetCacheGrantWire: Codable, Sendable, Equatable {
        public let conversationKey: String
        public let generation: UInt64

        enum CodingKeys: String, CodingKey {
            case conversationKey = "conversation_key"
            case generation
        }

        public init(conversationKey: String, generation: UInt64) {
            self.conversationKey = conversationKey
            self.generation = generation
        }
    }

    public let model: String
    public let messages: [MessageWire]
    public let maxTokens: Int?
    public let temperature: Double
    public let topP: Double
    public let topK: Int
    public let repetitionPenalty: Double
    public let stream: Bool
    public let parallelToolCalls: Bool?
    public let reasoningEffort: String?
    public let stop: [String]
    public let presencePenalty: Double
    public let frequencyPenalty: Double
    public let seed: Int?
    public let responseFormat: ResponseFormatWire
    public let promptSource: ChatCompletionPromptSource
    public let conversationKey: String?
    public let conversationCacheOnly: Bool
    public let fleetCacheGrant: FleetCacheGrantWire?
    public let requestID: String?
    public let topLevelKeys: [String]
    public let streamOptionKeys: [String]
    public let containsNonTextMessageContentPart: Bool
    public let ingestProvenance: String
    public let isRelayBlind: Bool
    public let isPrivacyClass: Bool

    enum CodingKeys: String, CodingKey {
        case model
        case messages
        case maxTokens
        case temperature
        case topP
        case topK
        case repetitionPenalty
        case stream
        case parallelToolCalls
        case reasoningEffort
        case stop
        case presencePenalty
        case frequencyPenalty
        case seed
        case responseFormat
        case promptSource
        case conversationKey
        case conversationCacheOnly
        case fleetCacheGrant
        case requestID
        case topLevelKeys
        case streamOptionKeys
        case containsNonTextMessageContentPart
        case ingestProvenance
        case isRelayBlind
        case isPrivacyClass
    }

    public init(
        _ request: ChatCompletionRequest,
        isPrivacyClass: Bool = false,
        remoteFleetCacheGrant: FleetCacheGrantWire? = nil
    ) {
        self.model = request.model
        self.messages = request.messages.map { msg in
            MessageWire(
                role: msg.role.rawValue,
                content: msg.content,
                reasoningContent: msg.reasoningContent,
                toolCallID: msg.toolCallID,
                toolCalls: msg.toolCalls?.map {
                    ToolCallWire(id: $0.id, functionName: $0.functionName, arguments: $0.arguments)
                }
            )
        }
        self.maxTokens = request.maxTokens
        self.temperature = request.temperature
        self.topP = request.topP
        self.topK = request.topK
        self.repetitionPenalty = request.repetitionPenalty
        self.stream = request.stream
        self.parallelToolCalls = request.parallelToolCalls
        self.reasoningEffort = request.reasoningEffort
        self.stop = request.stop
        self.presencePenalty = request.presencePenalty
        self.frequencyPenalty = request.frequencyPenalty
        self.seed = request.seed
        switch request.responseFormat {
        case .text:
            self.responseFormat = ResponseFormatWire(kind: "text", schemaName: nil, schemaDescription: nil, schemaStrict: nil, schema: nil)
        case .jsonObject:
            self.responseFormat = ResponseFormatWire(kind: "json_object", schemaName: nil, schemaDescription: nil, schemaStrict: nil, schema: nil)
        case .jsonSchema(let spec):
            self.responseFormat = ResponseFormatWire(
                kind: "json_schema",
                schemaName: spec.name,
                schemaDescription: spec.description,
                schemaStrict: spec.strict,
                schema: spec.schema
            )
        }
        self.promptSource = request.promptSource
        self.conversationKey = isPrivacyClass ? nil : (remoteFleetCacheGrant?.conversationKey ?? request.conversationKey)
        self.conversationCacheOnly = isPrivacyClass ? false : request.conversationCacheOnly
        self.fleetCacheGrant = isPrivacyClass ? nil : (
            remoteFleetCacheGrant ?? request.fleetCacheGrant.map {
                FleetCacheGrantWire(conversationKey: $0.conversationKey, generation: $0.generation)
            }
        )
        self.requestID = request.requestID
        self.topLevelKeys = Array(request.topLevelKeys).sorted()
        self.streamOptionKeys = Array(request.streamOptionKeys).sorted()
        self.containsNonTextMessageContentPart = request.containsNonTextMessageContentPart
        self.ingestProvenance = request.ingestProvenance.rawValue
        self.isRelayBlind = request.isRelayBlind
        self.isPrivacyClass = isPrivacyClass
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.model = try c.decode(String.self, forKey: .model)
        self.messages = try c.decode([MessageWire].self, forKey: .messages)
        self.maxTokens = try c.decodeIfPresent(Int.self, forKey: .maxTokens)
        self.temperature = try c.decode(Double.self, forKey: .temperature)
        self.topP = try c.decode(Double.self, forKey: .topP)
        self.topK = try c.decode(Int.self, forKey: .topK)
        self.repetitionPenalty = try c.decode(Double.self, forKey: .repetitionPenalty)
        self.stream = try c.decode(Bool.self, forKey: .stream)
        self.parallelToolCalls = try c.decodeIfPresent(Bool.self, forKey: .parallelToolCalls)
        self.reasoningEffort = try c.decodeIfPresent(String.self, forKey: .reasoningEffort)
        self.stop = try c.decode([String].self, forKey: .stop)
        self.presencePenalty = try c.decode(Double.self, forKey: .presencePenalty)
        self.frequencyPenalty = try c.decode(Double.self, forKey: .frequencyPenalty)
        self.seed = try c.decodeIfPresent(Int.self, forKey: .seed)
        self.responseFormat = try c.decode(ResponseFormatWire.self, forKey: .responseFormat)
        self.promptSource = try c.decode(ChatCompletionPromptSource.self, forKey: .promptSource)
        self.conversationKey = try c.decodeIfPresent(String.self, forKey: .conversationKey)
        self.conversationCacheOnly = try c.decode(Bool.self, forKey: .conversationCacheOnly)
        self.fleetCacheGrant = try c.decodeIfPresent(FleetCacheGrantWire.self, forKey: .fleetCacheGrant)
        self.requestID = try c.decodeIfPresent(String.self, forKey: .requestID)
        self.topLevelKeys = try c.decode([String].self, forKey: .topLevelKeys)
        self.streamOptionKeys = try c.decode([String].self, forKey: .streamOptionKeys)
        self.containsNonTextMessageContentPart = try c.decode(Bool.self, forKey: .containsNonTextMessageContentPart)
        self.ingestProvenance = try c.decode(String.self, forKey: .ingestProvenance)
        self.isRelayBlind = try c.decode(Bool.self, forKey: .isRelayBlind)
        self.isPrivacyClass = try c.decodeIfPresent(Bool.self, forKey: .isPrivacyClass) ?? false
    }

    public func toRequest(authorizedFleetGrant: FleetConversationCacheGrant? = nil) throws -> ChatCompletionRequest {
        let decodedMessages: [ChatMessage] = try messages.map { msg in
            guard let role = ChatRole(rawValue: msg.role) else {
                throw APIError(status: 400, message: "Invalid role in IPC wire request", code: "invalid_request")
            }
            return ChatMessage(
                role: role,
                content: msg.content,
                toolCallID: msg.toolCallID,
                toolCalls: msg.toolCalls?.map {
                    ToolCall(id: $0.id, functionName: $0.functionName, arguments: $0.arguments)
                },
                reasoningContent: msg.reasoningContent
            )
        }
        let decodedFormat: ResponseFormat
        switch responseFormat.kind {
        case "json_object":
            decodedFormat = .jsonObject
        case "json_schema":
            guard let name = responseFormat.schemaName, let schema = responseFormat.schema else {
                throw APIError(status: 400, message: "Invalid json_schema in IPC wire request", code: "invalid_request")
            }
            decodedFormat = .jsonSchema(JSONSchemaSpec(
                name: name,
                description: responseFormat.schemaDescription,
                strict: responseFormat.schemaStrict ?? true,
                schema: schema
            ))
        default:
            decodedFormat = .text
        }
        return ChatCompletionRequest(
            model: model,
            messages: decodedMessages,
            maxTokens: maxTokens,
            temperature: temperature,
            topP: topP,
            stream: stream,
            parallelToolCalls: parallelToolCalls,
            stop: stop,
            presencePenalty: presencePenalty,
            frequencyPenalty: frequencyPenalty,
            seed: seed,
            responseFormat: decodedFormat,
            promptSource: promptSource,
            conversationKey: isPrivacyClass ? nil : conversationKey,
            conversationCacheOnly: isPrivacyClass ? false : conversationCacheOnly,
            fleetCacheGrant: isPrivacyClass ? nil : authorizedFleetGrant,
            requestID: requestID,
            topLevelKeys: Set(topLevelKeys),
            streamOptionKeys: Set(streamOptionKeys),
            containsNonTextMessageContentPart: containsNonTextMessageContentPart,
            ingestProvenance: KVIngestProvenance(rawValue: ingestProvenance) ?? .unknown,
            isRelayBlind: isRelayBlind,
            topK: topK,
            repetitionPenalty: repetitionPenalty,
            reasoningEffort: reasoningEffort,
            outputState: RequestOutputState()
        )
    }
}
