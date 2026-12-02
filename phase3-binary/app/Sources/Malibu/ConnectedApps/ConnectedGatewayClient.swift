import Foundation

final class ConnectedRedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct ConnectedGatewayClient {
    var baseURL: URL = ConnectedAppConfiguration.gateway
    static let maximumResponseBytes = 262_144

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
            let context = row["max_context_tokens"] as? Int
            let output = row["max_output_tokens"] as? Int
            let tools = (row["capabilities"] as? [String: Any])?["tools"] as? Bool ?? false
            return ConnectedModel(id: id, contextWindow: context.flatMap { $0 > 0 ? $0 : nil },
                                  maxOutputTokens: output.flatMap { $0 > 0 ? $0 : nil },
                                  supportsTools: tools)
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
    func complete(body: [String: Any], key: String, swarmContext: SwarmRequestContext? = nil) async throws -> ChatCompletion {
        defer { NotificationCenter.default.post(name: .malibuBuyerRequestFinished, object: nil) }
        let data = try await request(path: "chat/completions", key: key, body: body, swarmContext: swarmContext)
        return try Self.chatCompletion(from: data)
    }

    /// Streams SSE chunks from the Malibu gateway using the same fixed-origin,
    /// redirect-blocked, ephemeral session and ChatSSEDecoder/ChatStreamAccumulator.
    /// Falls back cleanly to JSON parsing if the gateway replies with application/json.
    func completeStreaming(
        body: [String: Any],
        key: String,
        onText: @escaping @MainActor (String) -> Void,
        onReasoning: @escaping @MainActor (String) -> Void
    ) async throws -> ChatCompletion {
        defer { NotificationCenter.default.post(name: .malibuBuyerRequestFinished, object: nil) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = LocalChatTransport.idleTimeout
        configuration.timeoutIntervalForResource = LocalChatTransport.resourceTimeout
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: ConnectedRedirectBlocker(), delegateQueue: nil)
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
            guard (200 ... 299).contains(http.statusCode) else { throw ConnectedAppsError.http(http.statusCode) }
            let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            if contentType.hasPrefix("text/event-stream") {
                var decoder = ChatSSEDecoder()
                var accumulator = ChatStreamAccumulator()
                var stall = ChatDataStallGuard(limit: .seconds(LocalChatTransport.idleTimeout))
                for try await byte in stream {
                    try Task.checkCancellation()
                    if byte == 10 { try stall.check() }
                    if let event = try decoder.feed(byte) {
                        stall.noteData()
                        if let fragment = try accumulator.accept(event) {
                            await onText(fragment)
                        }
                        if let thought = accumulator.lastReasoning {
                            await onReasoning(thought)
                        }
                        if accumulator.done {
                            return try accumulator.result()
                        }
                    }
                }
                throw ConnectedAppsError.invalidResponse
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
        let configuration = URLSessionConfiguration.ephemeral
        // Same stall guard as local Chat: a non-streaming agent round can take
        // minutes. There is no 90 s run limit; the resource limit is a backstop.
        configuration.timeoutIntervalForRequest = LocalChatTransport.idleTimeout
        configuration.timeoutIntervalForResource = LocalChatTransport.resourceTimeout
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: ConnectedRedirectBlocker(), delegateQueue: nil)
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
            guard (200 ... 299).contains(response.statusCode) else { throw ConnectedAppsError.http(response.statusCode) }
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
}
