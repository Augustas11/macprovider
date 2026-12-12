import Foundation

final class ConnectedRedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class ConnectedEHBPKeyCache: @unchecked Sendable {
    static let shared = ConnectedEHBPKeyCache()
    private let lock = NSLock()
    private var entries: [String: EHBPIdentity] = [:]

    func get(key: String) -> EHBPIdentity? {
        lock.lock()
        defer { lock.unlock() }
        return entries[key]
    }

    func set(_ identity: EHBPIdentity, for key: String) {
        lock.lock()
        entries[key] = identity
        lock.unlock()
    }

    func remove(key: String) {
        lock.lock()
        entries.removeValue(forKey: key)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}

struct ConnectedGatewayClient {
    var baseURL: URL
    private let makeSession: @Sendable () -> URLSession
    static let maximumResponseBytes = 262_144

    init(
        baseURL: URL = ConnectedAppConfiguration.gateway,
        makeSession: @escaping @Sendable () -> URLSession = ConnectedGatewayClient.ephemeralSession
    ) {
        self.baseURL = baseURL
        self.makeSession = makeSession
    }

    static func resetEHBPKeyCache() {
        ConnectedEHBPKeyCache.shared.reset()
    }

    /// Coding agents send long system prompts and tool schemas: the picker
    /// lists only models that call tools and have at least this context.
    static let minimumAgentContextTokens = 32_768

    func models(key: String) async throws -> [ConnectedModel] {
        let data = try await request(path: "models", key: key, body: nil)
        return Self.agentReady(try Self.decodeModels(data))
    }

    /// Chat lists every published model. Agents keep the tool-and-context filter.
    func chatModels(key: String) async throws -> [ConnectedModel] {
        let data = try await request(path: "models", key: key, body: nil)
        return try Self.decodeModels(data)
    }

    /// SPEC-025-R012: tool-capable models with enough context, from the
    /// gateway's published metadata only.
    static func agentReady(_ models: [ConnectedModel]) -> [ConnectedModel] {
        models.filter { $0.supportsTools && ($0.contextWindow ?? 0) >= minimumAgentContextTokens }
    }

    static func decodeModels(_ data: Data) throws -> [ConnectedModel] {
        guard data.count <= maximumResponseBytes else { throw ConnectedAppsError.invalidResponse }
        do { try MalibuStrictJSON.rejectDuplicateKeys(data) } catch { throw ConnectedAppsError.invalidResponse }
        guard data.count <= maximumResponseBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["data"] as? [[String: Any]], rows.count <= 2048 else { throw ConnectedAppsError.invalidResponse }
        var seen = Set<String>()
        return rows.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty, id.utf8.count <= 512,
                  !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  seen.insert(id).inserted else { return nil }
            let displayName = ModelDisplayName.sanitizedExplicitDisplayName(row["display_name"] as? String)
            let context = row["max_context_tokens"] as? Int
            let output = row["max_output_tokens"] as? Int
            let capabilities = row["capabilities"] as? [String: Any]
            let tools = capabilities?["tools"] as? Bool ?? false
            let ehbp = capabilities?["ehbp"] as? Bool ?? false
            let vision = capabilities?["vision"] as? Bool ?? false
            return ConnectedModel(id: id, displayName: displayName,
                                  contextWindow: context.flatMap { $0 > 0 ? $0 : nil },
                                  maxOutputTokens: output.flatMap { $0 > 0 ? $0 : nil },
                                  supportsTools: tools,
                                  supportsEHBP: ehbp,
                                  supportsVision: vision)
        }.sorted { $0.id < $1.id }
    }

    static let testToolName = "get_magic_number"
    static let testToolResult = "42"
    /// Room for a reasoning model to think before its call; still bounded.
    static let testMaxTokens = 1024

    private static let testTool: [String: Any] = [
        "name": testToolName,
        "description": "Returns the magic number.",
        "parameters": ["type": "object", "properties": [String: Any](), "additionalProperties": false],
    ]
    private static let testPrompt = "Call the get_magic_number tool, then reply with the number it returns."

    /// Step 1 of the endpoint test: a declared tool the model must call.
    static func testBody(api: ConnectedAPI, model: String) -> [String: Any] {
        switch api {
        case .responses:
            var tool = testTool
            tool["type"] = "function"
            return ["model": model, "input": testPrompt, "tools": [tool], "max_output_tokens": testMaxTokens, "stream": false, "store": false]
        case .chatCompletions:
            return ["model": model, "messages": [["role": "user", "content": testPrompt]],
                    "tools": [["type": "function", "function": testTool]], "max_tokens": testMaxTokens, "stream": false]
        }
    }

    /// Step 2: the call and its result go back as history; the model answers.
    static func toolResultBody(api: ConnectedAPI, model: String, callID: String) -> [String: Any] {
        switch api {
        case .responses:
            var tool = testTool
            tool["type"] = "function"
            return ["model": model, "tools": [tool], "max_output_tokens": testMaxTokens, "stream": false, "store": false,
                    "input": [
                        ["type": "message", "role": "user", "content": testPrompt],
                        ["type": "function_call", "call_id": callID, "name": testToolName, "arguments": "{}"],
                        ["type": "function_call_output", "call_id": callID, "output": testToolResult],
                    ]]
        case .chatCompletions:
            return ["model": model, "tools": [["type": "function", "function": testTool]], "max_tokens": testMaxTokens, "stream": false,
                    "messages": [
                        ["role": "user", "content": testPrompt],
                        ["role": "assistant", "content": NSNull(), "tool_calls": [[
                            "id": callID, "type": "function",
                            "function": ["name": testToolName, "arguments": "{}"],
                        ]]],
                        ["role": "tool", "tool_call_id": callID, "content": testToolResult],
                    ]]
        }
    }

    /// SPEC-025-R012: the endpoint test is a tool round trip on the selected
    /// API and model: the model must call the declared tool, then answer from
    /// its result.
    func test(api: ConnectedAPI, model: String, key: String) async throws {
        let first = try await request(path: api == .responses ? "responses" : "chat/completions", key: key, body: Self.testBody(api: api, model: model))
        let callID = try Self.toolCallID(first, api: api)
        let second = try await request(path: api == .responses ? "responses" : "chat/completions", key: key,
                                       body: Self.toolResultBody(api: api, model: model, callID: callID))
        try Self.validateCompletion(second, api: api)
    }

    /// The id of the test tool call in a step-1 response; anything else
    /// (text, another tool, an error) fails the test.
    static func toolCallID(_ data: Data, api: ConnectedAPI) throws -> String {
        guard data.count <= maximumResponseBytes else { throw ConnectedAppsError.invalidResponse }
        do { try MalibuStrictJSON.rejectDuplicateKeys(data) } catch { throw ConnectedAppsError.invalidResponse }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any], root["error"] == nil else {
            throw ConnectedAppsError.invalidResponse
        }
        let id: String?
        switch api {
        case .responses:
            id = (root["output"] as? [[String: Any]] ?? []).first {
                $0["type"] as? String == "function_call" && $0["name"] as? String == testToolName
            }?["call_id"] as? String
        case .chatCompletions:
            let choice = (root["choices"] as? [[String: Any]] ?? []).first { $0["finish_reason"] as? String == "tool_calls" }
            let calls = (choice?["message"] as? [String: Any])?["tool_calls"] as? [[String: Any]] ?? []
            id = calls.first { ($0["function"] as? [String: Any])?["name"] as? String == testToolName }?["id"] as? String
        }
        guard let id, !id.isEmpty, id.utf8.count <= 128,
              !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ConnectedAppsError.invalidResponse
        }
        return id
    }

    static func validateCompletion(_ data: Data, api: ConnectedAPI) throws {
        guard data.count <= maximumResponseBytes else { throw ConnectedAppsError.invalidResponse }
        do { try MalibuStrictJSON.rejectDuplicateKeys(data) } catch { throw ConnectedAppsError.invalidResponse }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any], root["error"] == nil else {
            throw ConnectedAppsError.invalidResponse
        }
        let hasText: Bool
        switch api {
        case .responses:
            guard root["status"] as? String == "completed" else { throw ConnectedAppsError.invalidResponse }
            let output = root["output"] as? [[String: Any]] ?? []
            hasText = output.contains { item in
                (item["content"] as? [[String: Any]] ?? []).contains {
                    $0["type"] as? String == "output_text" && !($0["text"] as? String ?? "").isEmpty
                }
            }
        case .chatCompletions:
            hasText = (root["choices"] as? [[String: Any]] ?? []).contains {
                $0["finish_reason"] as? String == "stop"
                    && !((($0["message"] as? [String: Any])?["content"] as? String) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        guard hasText else { throw ConnectedAppsError.invalidResponse }
    }

    /// Agents share the same fixed-origin, redirect-blocked, bounded gateway path.
    func complete(body: [String: Any], key: String, swarmContext: SwarmRequestContext? = nil, useEHBP: Bool = false) async throws -> ChatCompletion {
        defer { NotificationCenter.default.post(name: .malibuBuyerRequestFinished, object: nil) }
        if useEHBP {
            return try await completeEHBP(body: body, key: key, swarmContext: swarmContext)
        }
        let data = try await request(path: "chat/completions", key: key, body: body, swarmContext: swarmContext)
        return try Self.chatCompletion(from: data)
    }

    /// Streams SSE chunks from the Malibu gateway using the same fixed-origin,
    /// redirect-blocked, ephemeral session and ChatSSEDecoder/ChatStreamAccumulator.
    /// Falls back cleanly to JSON parsing if the gateway replies with application/json.
    func completeStreaming(
        body: [String: Any],
        key: String,
        swarmContext: SwarmRequestContext? = nil,
        useEHBP: Bool = false,
        onText: @escaping @MainActor (String) -> Void,
        onReasoning: @escaping @MainActor (String) -> Void
    ) async throws -> ChatCompletion {
        defer { NotificationCenter.default.post(name: .malibuBuyerRequestFinished, object: nil) }
        if useEHBP {
            return try await completeStreamingEHBP(body: body, key: key, swarmContext: swarmContext,
                                                   onText: onText, onReasoning: onReasoning)
        }
        let session = makeSession()
        defer { session.invalidateAndCancel() }

        var urlRequest = URLRequest(url: baseURL.appendingPathComponent("chat/completions"))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        do {
            let (stream, response) = try await session.bytes(for: urlRequest)
            guard let http = response as? HTTPURLResponse else { throw ConnectedAppsError.invalidResponse }
            guard (200 ... 299).contains(http.statusCode) else {
                try Task.checkCancellation()
                let errData = try? await Self.readBoundedErrorBody(stream)
                throw Self.mappedHTTPError(statusCode: http.statusCode, body: errData)
            }
            let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            if contentType.hasPrefix("text/event-stream") {
                return try await Self.consumeSSEBytes(stream, onText: onText, onReasoning: onReasoning)
            }
            var data = Data()
            for try await byte in stream {
                try Task.checkCancellation()
                guard data.count < Self.maximumResponseBytes else { throw ConnectedAppsError.invalidResponse }
                data.append(byte)
            }
            return try Self.chatCompletion(from: data)
        } catch let error as ConnectedAppsError {
            throw error
        } catch let error as ChatFailure {
            switch error {
            case .malformed:
                throw ConnectedAppsError.invalidResponse
            default:
                throw error
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw ConnectedAppsError.network
        }
    }

    private func completeEHBP(body: [String: Any], key: String, swarmContext: SwarmRequestContext?) async throws -> ChatCompletion {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let model = body["model"] as? String
        let chatPath = Self.ehbpChatPath(from: baseURL)
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await withEHBPRetry(model: model, session: session) { client in
            let headers = Self.ehbpHeaders(key: key, identity: client.identity, body: body, streaming: false, swarmContext: swarmContext)
            return try await client.request(method: "POST", path: chatPath, headers: headers, body: bodyData)
        }
        guard (200 ... 299).contains(response.statusCode) else {
            throw Self.mappedHTTPError(statusCode: response.statusCode, body: data)
        }
        guard data.count <= Self.maximumResponseBytes else { throw ConnectedAppsError.invalidResponse }
        return try Self.chatCompletion(from: data)
    }

    private func completeStreamingEHBP(
        body: [String: Any],
        key: String,
        swarmContext: SwarmRequestContext?,
        onText: @escaping @MainActor (String) -> Void,
        onReasoning: @escaping @MainActor (String) -> Void
    ) async throws -> ChatCompletion {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let model = body["model"] as? String
        let chatPath = Self.ehbpChatPath(from: baseURL)
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        do {
            let (encryptedStream, response) = try await withEHBPRetry(model: model, session: session) { client in
                let headers = Self.ehbpHeaders(key: key, identity: client.identity, body: body, streaming: true, swarmContext: swarmContext)
                return try await client.requestStream(method: "POST", path: chatPath, headers: headers, body: bodyData)
            }
            guard (200 ... 299).contains(response.statusCode) else {
                try Task.checkCancellation()
                let errData = try? await Self.readBoundedErrorChunks(encryptedStream)
                throw Self.mappedHTTPError(statusCode: response.statusCode, body: errData)
            }
            let contentType = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            if contentType.hasPrefix("text/event-stream") {
                return try await Self.consumeSSEChunks(encryptedStream, onText: onText, onReasoning: onReasoning)
            }
            var data = Data()
            for try await chunk in encryptedStream {
                try Task.checkCancellation()
                guard data.count + chunk.count <= Self.maximumResponseBytes else { throw ConnectedAppsError.invalidResponse }
                data.append(chunk)
            }
            return try Self.chatCompletion(from: data)
        } catch let error as ConnectedAppsError {
            throw error
        } catch let error as ChatFailure {
            switch error {
            case .malformed:
                throw ConnectedAppsError.invalidResponse
            default:
                throw error
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw ConnectedAppsError.network
        }
    }

    private static func consumeSSEBytes(
        _ stream: URLSession.AsyncBytes,
        onText: @escaping @MainActor (String) -> Void,
        onReasoning: @escaping @MainActor (String) -> Void
    ) async throws -> ChatCompletion {
        var decoder = ChatSSEDecoder()
        var accumulator = ChatStreamAccumulator()
        var stall = ChatDataStallGuard(limit: .seconds(LocalChatTransport.idleTimeout))
        for try await byte in stream {
            if let completion = try await feedSSEByte(
                byte, decoder: &decoder, accumulator: &accumulator, stall: &stall,
                onText: onText, onReasoning: onReasoning
            ) {
                return completion
            }
        }
        throw ConnectedAppsError.invalidResponse
    }

    private static func consumeSSEChunks(
        _ stream: AsyncThrowingStream<Data, Error>,
        onText: @escaping @MainActor (String) -> Void,
        onReasoning: @escaping @MainActor (String) -> Void
    ) async throws -> ChatCompletion {
        var decoder = ChatSSEDecoder()
        var accumulator = ChatStreamAccumulator()
        var stall = ChatDataStallGuard(limit: .seconds(LocalChatTransport.idleTimeout))
        for try await chunk in stream {
            for byte in chunk {
                if let completion = try await feedSSEByte(
                    byte, decoder: &decoder, accumulator: &accumulator, stall: &stall,
                    onText: onText, onReasoning: onReasoning
                ) {
                    return completion
                }
            }
        }
        throw ConnectedAppsError.invalidResponse
    }

    private static func feedSSEByte(
        _ byte: UInt8,
        decoder: inout ChatSSEDecoder,
        accumulator: inout ChatStreamAccumulator,
        stall: inout ChatDataStallGuard,
        onText: @escaping @MainActor (String) -> Void,
        onReasoning: @escaping @MainActor (String) -> Void
    ) async throws -> ChatCompletion? {
        try Task.checkCancellation()
        if byte == 10 { try stall.check() }
        guard let event = try decoder.feed(byte) else { return nil }
        stall.noteData()
        if let fragment = try accumulator.accept(event) {
            await onText(fragment)
        }
        if let thought = accumulator.lastReasoning {
            await onReasoning(thought)
        }
        return accumulator.done ? try accumulator.result() : nil
    }

    private func withEHBPRetry<T>(
        model: String?,
        session: URLSession,
        operation: (EHBPClient) async throws -> T
    ) async throws -> T {
        let origin = try Self.ehbpOriginURL(from: baseURL)
        let keysPath = Self.ehbpKeysPath(from: baseURL, model: model)
        let cacheKey = "\(origin)|\(model ?? "")"
        do {
            let client = try await resolveEHBPClient(origin: origin, keysPath: keysPath, cacheKey: cacheKey,
                                                     session: session, forceRefresh: false)
            return try await operation(client)
        } catch let err as EHBPError where err.code == .keyConfigMismatch {
            ConnectedEHBPKeyCache.shared.remove(key: cacheKey)
            let freshClient = try await resolveEHBPClient(origin: origin, keysPath: keysPath, cacheKey: cacheKey,
                                                          session: session, forceRefresh: true)
            do {
                return try await operation(freshClient)
            } catch let retryErr as EHBPError {
                throw Self.mapEHBPError(retryErr)
            }
        } catch let err as EHBPError {
            if err.code == .invalidKeyConfig {
                ConnectedEHBPKeyCache.shared.remove(key: cacheKey)
            }
            throw Self.mapEHBPError(err)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as ConnectedAppsError {
            throw error
        } catch let error as ChatFailure {
            throw error
        } catch {
            throw ConnectedAppsError.network
        }
    }

    private func resolveEHBPClient(
        origin: String,
        keysPath: String,
        cacheKey: String,
        session: URLSession,
        forceRefresh: Bool
    ) async throws -> EHBPClient {
        if !forceRefresh, let cached = ConnectedEHBPKeyCache.shared.get(key: cacheKey) {
            return EHBPClient(baseURL: origin, identity: cached, session: session)
        }
        let discovered = try await EHBPClient.discover(baseURL: origin, keysPath: keysPath,
                                                       timeoutInterval: 10, session: session)
        ConnectedEHBPKeyCache.shared.set(discovered.identity, for: cacheKey)
        return discovered
    }

    private static func mapEHBPError(_ error: EHBPError) -> ConnectedAppsError {
        switch error.code {
        case .keyConfigMismatch:
            return .http(422)
        case .invalidKeyConfig, .unsupportedSuite:
            return .ehbpUnavailable
        case nil:
            return .network
        default:
            return .invalidResponse
        }
    }

    private static func ephemeralSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = LocalChatTransport.idleTimeout
        configuration.timeoutIntervalForResource = LocalChatTransport.resourceTimeout
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: ConnectedRedirectBlocker(), delegateQueue: nil)
    }

    private static func ehbpOriginURL(from baseURL: URL) throws -> String {
        guard let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host else {
            throw ConnectedAppsError.ehbpUnavailable
        }
        let port = components.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }

    private static func ehbpKeysPath(from baseURL: URL, model: String?) -> String {
        let rawPrefix = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let prefixPath = (rawPrefix.isEmpty || rawPrefix == "v1") ? EHBPProtocol.keysPath : "/\(rawPrefix)/\(EHBPProtocol.keysPath.dropFirst())"
        var components = URLComponents()
        components.path = prefixPath
        if let model, !model.isEmpty {
            components.queryItems = [URLQueryItem(name: "model", value: model)]
        }
        return components.string ?? prefixPath
    }

    private static func ehbpChatPath(from baseURL: URL) -> String {
        let endpointURL = baseURL.appendingPathComponent("chat/completions")
        return URLComponents(url: endpointURL, resolvingAgainstBaseURL: false)?.path ?? "/v1/chat/completions"
    }

    private static func ehbpHeaders(
        key: String,
        identity: EHBPIdentity,
        body: [String: Any],
        streaming: Bool,
        swarmContext: SwarmRequestContext?
    ) -> [String: String] {
        var headers: [String: String] = [
            "Authorization": "Bearer " + key,
            "Accept": streaming ? "text/event-stream" : "application/json",
            "Content-Type": "application/json",
            "X-Malibu-EHBP-Family": "chat_completions",
            "X-Malibu-EHBP-Key-ID": identity.keyFingerprint,
            "X-Malibu-Stream": streaming ? "true" : "false",
        ]
        if let model = body["model"] as? String, !model.isEmpty {
            headers["X-Malibu-Model"] = model
        }
        if let maxTokens = (body["max_tokens"] as? Int) ?? (body["max_output_tokens"] as? Int), maxTokens > 0 {
            headers["X-Malibu-Max-Tokens"] = String(maxTokens)
        }
        if let swarmContext,
           SwarmTagValidation.isValid(swarmContext.swarmID),
           SwarmTagValidation.isValid(swarmContext.seatID) {
            headers["X-Malibu-Swarm-Id"] = swarmContext.swarmID
            headers["X-Malibu-Seat-Id"] = swarmContext.seatID
        }
        return headers
    }

    /// The buyer's own usage, limits and recent requests (#2536).
    func usage(key: String, window: BuyerUsageWindow) async throws -> BuyerUsage {
        let data = try await request(path: "usage", key: key, body: nil, query: [URLQueryItem(name: "window", value: window.rawValue)])
        return try BuyerUsage.decode(data)
    }

    /// Fail-closed per-swarm / per-seat usage rollup (Related: #2579).
    func swarmUsage(swarmID: String, key: String) async throws -> SwarmUsageRollup {
        guard SwarmTagValidation.isValid(swarmID) else { throw ConnectedAppsError.invalidResponse }
        let data = try await request(path: "swarms/\(swarmID)/usage", key: key, body: nil)
        let rollup = try SwarmUsageRollup.decode(data)
        guard rollup.swarmID == swarmID else { throw ConnectedAppsError.invalidResponse }
        return rollup
    }

    /// The account's MALIBU stake allowance, the only buyer-side credit on
    /// the network (SPEC-050-R011).
    func stakeAllowance(key: String) async throws -> BuyerStakeAllowance {
        let data = try await request(path: "stake", key: key, body: nil)
        return try BuyerStakeAllowance.decode(data)
    }

    /// A length-capped reply is kept. Usage includes prompt tokens and decode time
    /// when the gateway sends them. A gateway error is not a local-provider failure.
    static func chatCompletion(from data: Data) throws -> ChatCompletion {
        guard data.count <= maximumResponseBytes else { throw ConnectedAppsError.invalidResponse }
        do { try MalibuStrictJSON.rejectDuplicateKeys(data) } catch { throw ConnectedAppsError.invalidResponse }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["error"] == nil,
              let choices = root["choices"] as? [[String: Any]], choices.count == 1,
              let choice = choices.first,
              let reason = choice["finish_reason"] as? String,
              reason == "stop" || reason == "tool_calls" || reason == "length",
              let message = choice["message"] as? [String: Any] else { throw ConnectedAppsError.invalidResponse }
        let raw = message["tool_calls"] as? [[String: Any]] ?? []
        guard raw.count <= ChatStreamAccumulator.maxCallsPerResponse else { throw ChatFailure.limit }
        let calls = try raw.map { item -> ChatToolCall in
            guard let id = item["id"] as? String, !id.isEmpty, id.utf8.count <= 128,
                  let function = item["function"] as? [String: Any],
                  let name = function["name"] as? String, !name.isEmpty, name.utf8.count <= 64,
                  let arguments = function["arguments"] as? String, arguments.utf8.count <= 32768
            else { throw ConnectedAppsError.invalidResponse }
            return ChatToolCall(id: id, name: name, arguments: arguments)
        }
        guard Set(calls.map(\.id)).count == calls.count else { throw ConnectedAppsError.invalidResponse }
        let text = message["content"] as? String ?? ""
        guard text.utf8.count <= 65536 else { throw ChatFailure.limit }
        let usage = root["usage"] as? [String: Any]
        let decode = ChatStreamAccumulator.usageInt(usage?["macprovider_decode_ms"])
            ?? ChatStreamAccumulator.usageInt(usage?["macprovider_generation_ms"])
        return ChatCompletion(text: text, calls: calls, truncated: reason == "length",
                              completionTokens: ChatStreamAccumulator.usageInt(usage?["completion_tokens"]),
                              promptTokens: ChatStreamAccumulator.usageInt(usage?["prompt_tokens"]),
                              decodeMilliseconds: (decode ?? 0) > 0 ? decode : nil)
    }

    private func request(path: String, key: String, body: [String: Any]?, query: [URLQueryItem] = [], swarmContext: SwarmRequestContext? = nil) async throws -> Data {
        // Production metadata uses the fixed HTTPS gateway. Inference tests use
        // only the fixed loopback consumer and its local token.
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        var url = baseURL.appendingPathComponent(path)
        if !query.isEmpty, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = query
            url = components.url ?? url
        }
        var request = URLRequest(url: url)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let swarmContext,
           SwarmTagValidation.isValid(swarmContext.swarmID),
           SwarmTagValidation.isValid(swarmContext.seatID) {
            request.setValue(swarmContext.swarmID, forHTTPHeaderField: "X-Malibu-Swarm-Id")
            request.setValue(swarmContext.seatID, forHTTPHeaderField: "X-Malibu-Seat-Id")
        }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (stream, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else { throw ConnectedAppsError.invalidResponse }
            guard (200 ... 299).contains(response.statusCode) else {
                try Task.checkCancellation()
                let errData = try? await Self.readBoundedErrorBody(stream)
                throw Self.mappedHTTPError(statusCode: response.statusCode, body: errData)
            }
            guard response.expectedContentLength <= Int64(Self.maximumResponseBytes) else { throw ConnectedAppsError.invalidResponse }
            var data = Data()
            for try await byte in stream {
                try Task.checkCancellation()
                guard data.count < Self.maximumResponseBytes else { throw ConnectedAppsError.invalidResponse }
                data.append(byte)
            }
            return data
        } catch let error as ConnectedAppsError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw ConnectedAppsError.network
        }
    }

    private static let maximumErrorBodyBytes = 8192

    private static func readBoundedErrorBody(_ bytes: URLSession.AsyncBytes) async throws -> Data {
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            data.append(byte)
            if data.count >= maximumErrorBodyBytes { break }
        }
        return data
    }

    private static func readBoundedErrorChunks<S: AsyncSequence>(_ stream: S) async throws -> Data where S.Element == Data {
        var data = Data()
        for try await chunk in stream {
            try Task.checkCancellation()
            let remaining = maximumErrorBodyBytes - data.count
            if remaining <= 0 { break }
            data.append(chunk.prefix(remaining))
            if data.count >= maximumErrorBodyBytes { break }
        }
        return data
    }

    static func mappedHTTPError(statusCode: Int, body: Data?) -> ConnectedAppsError {
        var code = ""
        var message = ""
        if let body, !body.isEmpty,
           let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let err = root["error"] as? [String: Any] {
            code = ((err["code"] as? String) ?? (err["type"] as? String) ?? "").lowercased()
            message = ((err["message"] as? String) ?? "").lowercased()
        }
        if statusCode == 413
            || code == "request_too_large"
            || code == "request_body_too_large"
            || code == "image_input_too_large" {
            return .payloadTooLarge
        }
        if statusCode == 400 && (
            code == "unsupported_media"
            || code == "invalid_image_input"
            || (code == "unsupported_content_shape" && (
                message.contains("image")
                || message.contains("vision")
                || message.contains("media")
            ))
        ) {
            return .unsupportedMedia
        }
        if statusCode == 503 && code == "vision_capacity_unavailable" {
            return .visionUnavailable
        }
        return .http(statusCode)
    }

    // MARK: - Instant Signup (SPEC-006-R031)

    struct InstantSignupResult: Equatable, Sendable {
        let apiKey: String
        let keyID: String?
        let freeDailyTokens: Int?
        let defaultModel: String?
    }

    private static let allowedInstantSignupAgents: Set<String> = [
        "claude-code", "cursor", "codex", "pi", "opencode", "hermes", "other",
    ]

    static func normalizedInstantSignupEmail(_ raw: String) throws -> String {
        guard !raw.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else {
            throw ConnectedAppsError.instantSignupInvalidEmail
        }
        let email = raw.trimmingCharacters(in: .whitespaces)
        guard !email.isEmpty, email.utf8.count <= 254,
              !email.unicodeScalars.contains(where: { CharacterSet.whitespaces.contains($0) }) else {
            throw ConnectedAppsError.instantSignupInvalidEmail
        }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
              !parts[1].hasPrefix("."), !parts[1].hasSuffix(".") else {
            throw ConnectedAppsError.instantSignupInvalidEmail
        }
        return email
    }

    static func normalizedInstantSignupAgent(_ raw: String) -> String {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allowedInstantSignupAgents.contains(normalized) ? normalized : "other"
    }

    /// Calls `POST /v1/signup/instant` (SPEC-006-R031) to create a free-tier account
    /// and its first API key without a browser step.
    func instantSignup(email: String, agent: String = "other") async throws -> InstantSignupResult {
        let normalizedEmail = try Self.normalizedInstantSignupEmail(email)
        let normalizedAgent = Self.normalizedInstantSignupAgent(agent)
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let url = baseURL.appendingPathComponent("signup/instant")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "email": normalizedEmail,
            "agent": normalizedAgent,
        ])
        do {
            let (stream, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else { throw ConnectedAppsError.invalidResponse }
            guard (200 ... 299).contains(response.statusCode) else {
                try Task.checkCancellation()
                let errData = try? await Self.readBoundedErrorBody(stream)
                throw Self.mappedInstantSignupError(statusCode: response.statusCode, body: errData)
            }
            guard response.expectedContentLength <= Int64(Self.maximumResponseBytes) else { throw ConnectedAppsError.invalidResponse }
            var data = Data()
            for try await byte in stream {
                try Task.checkCancellation()
                guard data.count < Self.maximumResponseBytes else { throw ConnectedAppsError.invalidResponse }
                data.append(byte)
            }
            return try Self.decodeInstantSignup(data)
        } catch let error as ConnectedAppsError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw ConnectedAppsError.network
        }
    }

    static func decodeInstantSignup(_ data: Data) throws -> InstantSignupResult {
        guard data.count <= maximumResponseBytes else { throw ConnectedAppsError.invalidResponse }
        do { try MalibuStrictJSON.rejectDuplicateKeys(data) } catch { throw ConnectedAppsError.invalidResponse }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["error"] == nil,
              let apiKey = root["api_key"] as? String,
              !apiKey.isEmpty, apiKey.utf8.count <= 4096,
              !apiKey.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else {
            throw ConnectedAppsError.invalidResponse
        }
        let keyID = (root["key_id"] as? String).flatMap { raw in
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return (!t.isEmpty && t.utf8.count <= 128 && !t.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })) ? t : nil
        }
        let freeDailyTokens = (root["free_daily_tokens"] as? Int).flatMap { $0 > 0 ? $0 : nil }
        let defaultModel = (root["default_model"] as? String).flatMap { raw in
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return (!t.isEmpty && t.utf8.count <= 512 && !t.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })) ? t : nil
        }
        return InstantSignupResult(
            apiKey: apiKey,
            keyID: keyID,
            freeDailyTokens: freeDailyTokens,
            defaultModel: defaultModel
        )
    }

    static func mappedInstantSignupError(statusCode: Int, body: Data?) -> ConnectedAppsError {
        var code = ""
        if let body, !body.isEmpty,
           let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let err = root["error"] as? [String: Any] {
            code = ((err["code"] as? String) ?? (err["type"] as? String) ?? "").lowercased()
        }
        switch code {
        case "invalid_email":
            return .instantSignupInvalidEmail
        case "email_not_accepted":
            return .instantSignupEmailNotAccepted
        case "email_sign_in_required":
            return .instantSignupSignInRequired
        case "instant_signup_disabled", "capacity_signup_closed":
            return .instantSignupDisabled
        case "signup_rate_limited":
            return .instantSignupRateLimited
        default:
            if statusCode == 409 { return .instantSignupSignInRequired }
            if statusCode == 429 { return .instantSignupRateLimited }
            if statusCode == 503 { return .instantSignupDisabled }
            return mappedHTTPError(statusCode: statusCode, body: body)
        }
    }
}
