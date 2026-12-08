import Foundation
import XCTest
@testable import Malibu

final class MalibuEHBPTests: XCTestCase {
    override func tearDown() {
        ConnectedGatewayClient.resetEHBPKeyCache()
        super.tearDown()
    }

    func testDecodeModelsParsesEHBPCapability() throws {
        let json = """
        {
          "data": [
            {"id": "qwen3-32b", "max_context_tokens": 32768, "max_output_tokens": 4096, "capabilities": {"tools": true, "ehbp": true}},
            {"id": "legacy-model", "max_context_tokens": 8192, "capabilities": {"tools": false}}
          ]
        }
        """
        let decoded = try ConnectedGatewayClient.decodeModels(Data(json.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].id, "legacy-model")
        XCTAssertFalse(decoded[0].supportsEHBP)
        XCTAssertEqual(decoded[1].id, "qwen3-32b")
        XCTAssertTrue(decoded[1].supportsEHBP)
        XCTAssertTrue(decoded[1].supportsTools)
    }

    func testChatSettingsDefaultsEHBPOnAndRoundTripsToggle() throws {
        let legacyJSON = #"{"systemPrompt":"hi","sampling":{"temperature":0.5,"topP":0.25,"maxTokens":512}}"#
        var settings = try JSONDecoder().decode(ChatSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(settings.encryptEHBP)
        XCTAssertTrue(settings.isEHBPEnabled)
        XCTAssertFalse(settings.isEHBPRequired)
        settings.encryptEHBP = true
        XCTAssertTrue(settings.isEHBPEnabled)
        XCTAssertTrue(settings.isEHBPRequired)

        settings.encryptEHBP = false
        XCTAssertFalse(settings.isEHBPEnabled)
        let encoded = try JSONEncoder().encode(settings)
        let roundTripped = try JSONDecoder().decode(ChatSettings.self, from: encoded)
        XCTAssertEqual(roundTripped.encryptEHBP, false)
        XCTAssertFalse(roundTripped.isEHBPEnabled)
    }

    @MainActor
    func testChatStorePassesEHBPFlagAndTracksBadgeState() async throws {
        let gateway = RecordingEHBPChatGateway(models: [
            ConnectedModel(id: "tee-model", contextWindow: 32768, maxOutputTokens: 2048, supportsTools: true, supportsEHBP: true),
            ConnectedModel(id: "plain-model", contextWindow: 32768, maxOutputTokens: 2048, supportsTools: false, supportsEHBP: false),
        ])
        let store = ChatStore(gateway: gateway, buyerKey: { "buyer-key" })
        await store.refreshNetworkModels()

        store.route = .network("tee-model")
        XCTAssertTrue(store.isSelectedNetworkEHBPCapable)
        XCTAssertTrue(store.isNetworkEHBPActive)
        store.send("Hello privately")
        try await waitUntil { !store.isRunning }
        XCTAssertEqual(gateway.recordedUseEHBP, [true])

        store.settings.encryptEHBP = false
        XCTAssertTrue(store.isSelectedNetworkEHBPCapable)
        XCTAssertFalse(store.isNetworkEHBPActive)
        store.send("Hello unencrypted")
        try await waitUntil { !store.isRunning }
        XCTAssertEqual(gateway.recordedUseEHBP, [true, false])

        store.settings.encryptEHBP = nil
        store.route = .network("plain-model")
        XCTAssertFalse(store.isSelectedNetworkEHBPCapable)
        XCTAssertFalse(store.isNetworkEHBPActive)
        // Automatic (the default) keeps chat working on a model without EHBP and says so.
        store.send("Automatic plaintext")
        try await waitUntil { !store.isRunning }
        XCTAssertEqual(gateway.recordedUseEHBP, [true, false, false])

        // Required fails closed on a non-EHBP model instead of sending plaintext.
        store.settings.encryptEHBP = true
        store.send("Must not downgrade")
        try await waitUntil { !store.isRunning }
        XCTAssertEqual(gateway.recordedUseEHBP, [true, false, false])
        XCTAssertEqual(store.notice, ChatFailure.ehbpUnavailable.localizedDescription)
    }

    func testConnectedGatewayClientEHBPRoundTripStreamingAnd422Rotation() async throws {
        ConnectedGatewayClient.resetEHBPKeyCache()
        let firstIdentity = EHBPServerIdentity(keyID: 1)
        let rotatedIdentity = EHBPServerIdentity(keyID: 2)
        let mock = MockEHBPURLProtocol.configure(initialIdentity: firstIdentity)
        defer { MockEHBPURLProtocol.reset() }

        let client = ConnectedGatewayClient(
            baseURL: URL(string: "https://ehbp-test.malibu.local/v1")!,
            makeSession: {
                let cfg = URLSessionConfiguration.ephemeral
                cfg.protocolClasses = [MockEHBPURLProtocol.self]
                return URLSession(configuration: cfg, delegate: ConnectedRedirectBlocker(), delegateQueue: nil)
            }
        )

        // 1. Non-streaming encrypted request
        let nonStream = try await client.complete(
            body: ["model": "qwen3-32b", "messages": [["role": "user", "content": "ping"]], "max_tokens": 64, "stream": false],
            key: "test-key",
            useEHBP: true
        )
        XCTAssertEqual(nonStream.text, "encrypted-nonstream-ok")
        XCTAssertEqual(mock.decryptedPrompts, ["ping"])
        XCTAssertEqual(mock.discoveryCount, 1)

        // 2. Streaming SSE encrypted request reuses cached key
        var streamedText = ""
        var streamedReasoning = ""
        let streamed = try await client.completeStreaming(
            body: ["model": "qwen3-32b", "messages": [["role": "user", "content": "stream-secret"]], "max_tokens": 128, "stream": true],
            key: "test-key",
            useEHBP: true,
            onText: { chunk in streamedText += chunk },
            onReasoning: { chunk in streamedReasoning += chunk }
        )
        XCTAssertEqual(streamedText, "hello world")
        XCTAssertEqual(streamedReasoning, "thinking...")
        XCTAssertEqual(streamed.text, "hello world")
        XCTAssertEqual(streamed.reasoning, "thinking...")
        XCTAssertEqual(mock.decryptedPrompts.last, "stream-secret")
        XCTAssertEqual(mock.discoveryCount, 1)

        // 3. Server key rotates -> 422 problem+json -> client rediscovers & retries once cleanly
        mock.rotate(to: rotatedIdentity)
        let afterRotation = try await client.complete(
            body: ["model": "qwen3-32b", "messages": [["role": "user", "content": "after-rotation"]], "stream": false],
            key: "test-key",
            useEHBP: true
        )
        XCTAssertEqual(afterRotation.text, "encrypted-nonstream-ok")
        XCTAssertEqual(mock.decryptedPrompts.last, "after-rotation")
        XCTAssertEqual(mock.discoveryCount, 2)
    }

    @MainActor
    private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

@MainActor
private final class RecordingEHBPChatGateway: ChatGateway {
    private let models: [ConnectedModel]
    private(set) var recordedUseEHBP: [Bool] = []

    init(models: [ConnectedModel]) {
        self.models = models
    }

    func chatModels(key: String) async throws -> [ConnectedModel] { models }

    func complete(body: [String: Any], key: String) async throws -> ChatCompletion {
        try await complete(body: body, key: key, useEHBP: false)
    }

    func complete(body: [String: Any], key: String, useEHBP: Bool) async throws -> ChatCompletion {
        recordedUseEHBP.append(useEHBP)
        return ChatCompletion(text: "ok", calls: [])
    }

    func completeStreaming(
        body: [String: Any],
        key: String,
        useEHBP: Bool,
        onText: @escaping @MainActor (String) -> Void,
        onReasoning: @escaping @MainActor (String) -> Void
    ) async throws -> ChatCompletion {
        recordedUseEHBP.append(useEHBP)
        onText("ok")
        return ChatCompletion(text: "ok", calls: [])
    }
}

private final class MockEHBPState: @unchecked Sendable {
    private let lock = NSLock()
    private var currentIdentity: EHBPServerIdentity
    private(set) var discoveryCount = 0
    private(set) var decryptedPrompts: [String] = []

    init(identity: EHBPServerIdentity) {
        self.currentIdentity = identity
    }

    func rotate(to newIdentity: EHBPServerIdentity) {
        lock.lock()
        currentIdentity = newIdentity
        lock.unlock()
    }

    func snapshotIdentity() -> EHBPServerIdentity {
        lock.lock()
        defer { lock.unlock() }
        return currentIdentity
    }

    func noteDiscovery() -> EHBPServerIdentity {
        lock.lock()
        discoveryCount += 1
        let id = currentIdentity
        lock.unlock()
        return id
    }

    func appendPrompt(_ prompt: String) {
        lock.lock()
        decryptedPrompts.append(prompt)
        lock.unlock()
    }
}

private final class MockEHBPURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var activeState: MockEHBPState?

    @discardableResult
    static func configure(initialIdentity: EHBPServerIdentity) -> MockEHBPState {
        let state = MockEHBPState(identity: initialIdentity)
        lock.lock()
        activeState = state
        lock.unlock()
        return state
    }

    static func reset() {
        lock.lock()
        activeState = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let state = Self.activeState
        Self.lock.unlock()
        guard let state, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        if url.path == EHBPProtocol.keysPath && request.httpMethod == "GET" {
            let identity = state.noteDiscovery()
            let resp = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": EHBPProtocol.keysMediaType,
                    "X-Malibu-EHBP-Key-ID": identity.keyFingerprint,
                    "X-Malibu-EHBP-Boundary": "tee",
                ]
            )!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: identity.configBytes)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        if url.path == "/v1/chat/completions" && request.httpMethod == "POST" {
            let identity = state.snapshotIdentity()
            let body = readBody(from: request)
            let encap = request.value(forHTTPHeaderField: EHBPProtocol.encapsulatedKeyHeader).map { [$0] } ?? []
            do {
                let (plaintext, ctx) = try identity.decryptFullRequest(encapsulatedKeyHeaderValues: encap, encryptedBody: body)
                guard let reqJSON = try JSONSerialization.jsonObject(with: plaintext) as? [String: Any],
                      let messages = reqJSON["messages"] as? [[String: Any]],
                      let prompt = messages.last?["content"] as? String else {
                    throw EHBPError(.invalidInput, "bad JSON prompt")
                }
                state.appendPrompt(prompt)
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Malibu-EHBP-Family"), "chat_completions")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Malibu-EHBP-Key-ID"), identity.keyFingerprint)

                let isStream = (reqJSON["stream"] as? Bool) == true
                var (nonceHex, encryptor) = try ctx.makeResponseEncryptor()
                if isStream {
                    let events = [
                        "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"thinking...\"}}]}\n\n",
                        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hello \"}}]}\n\n",
                        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"world\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":2}}\n\n",
                        "data: [DONE]\n\n",
                    ]
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: [
                            "Content-Type": "text/event-stream",
                            EHBPProtocol.responseNonceHeader: nonceHex,
                        ]
                    )!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    for event in events {
                        let sealed = try encryptor.sealFrame(Data(event.utf8))
                        client?.urlProtocol(self, didLoad: sealed)
                    }
                    if let tail = try encryptor.finish(), !tail.isEmpty {
                        client?.urlProtocol(self, didLoad: tail)
                    }
                    client?.urlProtocolDidFinishLoading(self)
                } else {
                    let jsonReply = #"{"choices":[{"finish_reason":"stop","message":{"content":"encrypted-nonstream-ok"}}],"usage":{"prompt_tokens":2,"completion_tokens":1}}"#
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: [
                            "Content-Type": "application/json",
                            EHBPProtocol.responseNonceHeader: nonceHex,
                        ]
                    )!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    var sealed = try encryptor.sealFrame(Data(jsonReply.utf8))
                    if let tail = try encryptor.finish() {
                        sealed.append(tail)
                    }
                    client?.urlProtocol(self, didLoad: sealed)
                    client?.urlProtocolDidFinishLoading(self)
                }
            } catch let err as EHBPError where err.code == .keyConfigMismatch {
                let problem = Data(#"{"type":"urn:ietf:params:ehbp:error:key-config","title":"key rotated","status":422}"#.utf8)
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 422,
                    httpVersion: nil,
                    headerFields: ["Content-Type": EHBPProtocol.problemJSONMediaType]
                )!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: problem)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                let resp = HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(error.localizedDescription.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            return
        }

        let notFound = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: notFound, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            out.append(buffer, count: count)
        }
        return out
    }
}
