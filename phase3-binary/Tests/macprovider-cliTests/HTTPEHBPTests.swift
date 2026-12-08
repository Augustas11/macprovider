import CryptoKit
import Foundation
import MacProviderCore
import NIO
import NIOHTTP1
import XCTest
@testable import MacProviderCLILib

final class HTTPEHBPTests: XCTestCase {
    private let promptCanary = "EHBP-PROMPT-CANARY-9c1d"
    private let completionCanary = "EHBP-REPLY-CANARY-4f7e"

    func testHTTPServerKeyDiscoveryEndpoints() async throws {
        let ehbpIdentity = EHBPServerIdentity()
        let runtime = EHBPTestRuntime(completionText: completionCanary)
        try await withServer(runtime: runtime, ehbpIdentity: ehbpIdentity) { port in
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }

            for path in ["/.well-known/hpke-keys", "/v1/.well-known/hpke-keys"] {
                let (data, response) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)\(path)")!)
                let http = try XCTUnwrap(response as? HTTPURLResponse)
                XCTAssertEqual(http.statusCode, 200, path)
                XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Type"), EHBPProtocol.keysMediaType)
                XCTAssertEqual(data, ehbpIdentity.configBytes)
                XCTAssertEqual(http.value(forHTTPHeaderField: "X-Malibu-EHBP-Key-ID"), ehbpIdentity.keyFingerprint)
            }

            let (jsonData, jsonResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/v1/ehbp/keys")!)
            let jsonHTTP = try XCTUnwrap(jsonResp as? HTTPURLResponse)
            XCTAssertEqual(jsonHTTP.statusCode, 200)
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
            XCTAssertEqual(obj["key_id"] as? String, ehbpIdentity.keyFingerprint)
            XCTAssertEqual(obj["config_base64"] as? String, ehbpIdentity.configBytes.base64EncodedString())
            XCTAssertEqual(obj["kem"] as? String, "DHKEM(X25519, HKDF-SHA256)")
            XCTAssertEqual(obj["boundary"] as? String, "provider")
        }
    }

    func testHTTPServerEHBPChatCompletionsNonStreamAndStreaming() async throws {
        let ehbpIdentity = EHBPServerIdentity()
        let runtime = EHBPTestRuntime(completionText: completionCanary)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        try await withServer(runtime: runtime, ehbpIdentity: ehbpIdentity) { port in
            let client = try await EHBPClient.discover(baseURL: "http://127.0.0.1:\(port)", session: session)
            let reqBody = try JSONSerialization.data(withJSONObject: [
                "model": "fixture-model",
                "messages": [["role": "user", "content": promptCanary]],
                "stream": false,
            ])

            let (respData, httpResp) = try await client.request(
                method: "POST",
                path: "/v1/chat/completions",
                headers: [
                    "Content-Type": "application/json",
                    "X-MacProvider-Conversation-Key": "conv:must-ignore",
                ],
                body: reqBody
            )
            XCTAssertEqual(httpResp.statusCode, 200)
            XCTAssertNotNil(httpResp.value(forHTTPHeaderField: EHBPProtocol.responseNonceHeader))
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: respData) as? [String: Any])
            let choices = try XCTUnwrap(obj["choices"] as? [[String: Any]])
            let message = try XCTUnwrap(choices.first?["message"] as? [String: Any])
            XCTAssertEqual(message["content"] as? String, completionCanary)

            let streamBody = try JSONSerialization.data(withJSONObject: [
                "model": "fixture-model",
                "messages": [["role": "user", "content": promptCanary]],
                "stream": true,
            ])
            let (stream, streamHTTP) = try await client.requestStream(
                method: "POST",
                path: "/v1/chat/completions",
                headers: ["Content-Type": "application/json"],
                body: streamBody
            )
            XCTAssertEqual(streamHTTP.statusCode, 200)
            var combined = Data()
            for try await chunk in stream {
                // SPEC-054 §2: every encrypted SSE frame carries a 256-byte-bucket padded event.
                XCTAssertEqual(chunk.count % 256, 0, "unpadded SSE frame of \(chunk.count) bytes")
                combined.append(chunk)
            }
            let sseText = String(decoding: combined, as: UTF8.self)
            XCTAssertTrue(sseText.contains(completionCanary), sseText)
            XCTAssertTrue(sseText.contains("data: [DONE]"), sseText)
        }

        let observed = await runtime.observedRequests
        XCTAssertEqual(observed.count, 2)
        for req in observed {
            XCTAssertNil(req.conversationKey)
            XCTAssertFalse(req.conversationCacheOnly)
            XCTAssertEqual(req.ingestProvenance, .privacy)
        }
    }

    func testHTTPServerEHBPResponsesAndMessagesEndpoints() async throws {
        let ehbpIdentity = EHBPServerIdentity()
        let runtime = EHBPTestRuntime(completionText: completionCanary)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        try await withServer(runtime: runtime, ehbpIdentity: ehbpIdentity) { port in
            let client = try await EHBPClient.discover(baseURL: "http://127.0.0.1:\(port)", session: session)

            let msgBody = try JSONSerialization.data(withJSONObject: [
                "model": "fixture-model",
                "max_tokens": 32,
                "messages": [["role": "user", "content": promptCanary]],
                "stream": false,
            ])
            let (msgData, msgHTTP) = try await client.request(
                method: "POST",
                path: "/v1/messages",
                headers: ["Content-Type": "application/json"],
                body: msgBody
            )
            XCTAssertEqual(msgHTTP.statusCode, 200)
            let msgObj = try XCTUnwrap(JSONSerialization.jsonObject(with: msgData) as? [String: Any])
            XCTAssertEqual(msgObj["type"] as? String, "message")
            let content = try XCTUnwrap(msgObj["content"] as? [[String: Any]])
            XCTAssertEqual(content.first?["text"] as? String, completionCanary)

            let respReqBody = try JSONSerialization.data(withJSONObject: [
                "model": "fixture-model",
                "input": promptCanary,
                "stream": true,
            ])
            let (stream, respHTTP) = try await client.requestStream(
                method: "POST",
                path: "/v1/responses",
                headers: ["Content-Type": "application/json"],
                body: respReqBody
            )
            XCTAssertEqual(respHTTP.statusCode, 200)
            var collected = Data()
            for try await chunk in stream {
                collected.append(chunk)
            }
            let text = String(decoding: collected, as: UTF8.self)
            XCTAssertTrue(text.contains("response.completed"), text)
            XCTAssertTrue(text.contains(completionCanary), text)
        }
    }

    func testHTTPServerEHBPWrongKeyReturns422ProblemJSON() async throws {
        let serverIdentity = EHBPServerIdentity()
        let wrongIdentity = EHBPServerIdentity()
        let runtime = EHBPTestRuntime(completionText: completionCanary)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        try await withServer(runtime: runtime, ehbpIdentity: serverIdentity) { port in
            let staleClient = try EHBPClient(
                baseURL: "http://127.0.0.1:\(port)",
                config: wrongIdentity.configBytes,
                session: session
            )
            let reqBody = try JSONSerialization.data(withJSONObject: [
                "model": "fixture-model",
                "messages": [["role": "user", "content": promptCanary]],
            ])
            do {
                _ = try await staleClient.request(
                    method: "POST",
                    path: "/v1/chat/completions",
                    headers: ["Content-Type": "application/json"],
                    body: reqBody
                )
                XCTFail("expected keyConfigMismatch error from EHBPClient")
            } catch let error as EHBPError {
                XCTAssertEqual(error.code, .keyConfigMismatch)
            }

            // Also assert the raw wire 422 problem+json status directly.
            let wrongClient = try EHBPIdentity(config: wrongIdentity.configBytes)
            let (enc, ctx) = try wrongClient.encryptRequest(body: reqBody)
            var rawReq = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")))
            rawReq.httpMethod = "POST"
            rawReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            rawReq.setValue(ctx.requestEnc.ehbpHexString, forHTTPHeaderField: EHBPProtocol.encapsulatedKeyHeader)
            rawReq.httpBody = enc
            let (data, rawResp) = try await session.data(for: rawReq)
            let httpResp = try XCTUnwrap(rawResp as? HTTPURLResponse)
            XCTAssertEqual(httpResp.statusCode, 422)
            XCTAssertEqual(httpResp.value(forHTTPHeaderField: "Content-Type"), EHBPProtocol.problemJSONMediaType)
            let problem = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(problem["type"] as? String, EHBPProtocol.keyConfigProblemType)
        }
        let calls = await runtime.calls
        XCTAssertEqual(calls, 0)
    }

    func testInferenceRelayEHBPV1RoundTripNonStreamAndStreaming() async throws {
        let serverIdentity = EHBPServerIdentity()
        let clientIdentity = try EHBPIdentity(config: serverIdentity.configBytes)
        let runtime = EHBPTestRuntime(completionText: completionCanary)
        let recorder = EHBPFrameRecorder()
        let status = ProviderStatus(
            modelID: "fixture-model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 1)
        )
        let relay = InferenceRelay(
            modelRuntime: runtime,
            providerStatus: status,
            loadedModelID: "fixture-model",
            maxActiveRequests: 1,
            maxBodyBytes: 1_000_000,
            ehbpIdentity: serverIdentity,
            sendFrame: { frame in await recorder.append(frame) }
        )

        // 1. Non-stream chat_completions over ehbp-v1
        let jsonReq = try JSONSerialization.data(withJSONObject: [
            "model": "fixture-model",
            "messages": [["role": "user", "content": promptCanary]],
            "stream": false,
        ])
        let (encReq1, ctx1) = try clientIdentity.encryptRequest(body: jsonReq)
        let wireBody1 = "ehbp1:\(ctx1.requestEnc.ehbpHexString):chat_completions:\(encReq1.base64EncodedString())"
        try await relay.handleInferenceRequest([
            "type": "inference_request",
            "request_id": "ehbp-ws-json",
            "stream": false,
            "body": wireBody1,
            "body_encoding": EHBPWSEncoding.encodingName,
            "conversation_key": "conv:must-ignore-ws",
            "conversation_cache_only": true,
        ])
        await waitUntilIdle(relay)

        let frames1 = await recorder.drainAll()
        let serializedFrames1 = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: frames1), encoding: .utf8))
        XCTAssertFalse(serializedFrames1.contains(promptCanary))
        XCTAssertFalse(serializedFrames1.contains(completionCanary))

        let plain1 = try decryptWSChunks(frames: frames1, clientIdentity: clientIdentity, requestContext: ctx1)
        let obj1 = try XCTUnwrap(JSONSerialization.jsonObject(with: plain1) as? [String: Any])
        let choices1 = try XCTUnwrap(obj1["choices"] as? [[String: Any]])
        XCTAssertEqual((choices1.first?["message"] as? [String: Any])?["content"] as? String, completionCanary)

        // 2. Streaming Anthropic messages over ehbp-v1
        let msgReq = try JSONSerialization.data(withJSONObject: [
            "model": "fixture-model",
            "max_tokens": 32,
            "messages": [["role": "user", "content": promptCanary]],
            "stream": true,
        ])
        let (encReq2, ctx2) = try clientIdentity.encryptRequest(body: msgReq)
        let wireBody2 = "ehbp1:\(ctx2.requestEnc.ehbpHexString):messages:\(encReq2.base64EncodedString())"
        try await relay.handleInferenceRequest([
            "type": "inference_request",
            "request_id": "ehbp-ws-stream-msg",
            "stream": true,
            "body": wireBody2,
            "body_encoding": EHBPWSEncoding.encodingName,
        ])
        await waitUntilIdle(relay)

        let frames2 = await recorder.drainAll()
        let end2 = try XCTUnwrap(frames2.last)
        XCTAssertEqual(end2["status"] as? String, "complete")
        let plain2 = try decryptWSChunks(frames: frames2, clientIdentity: clientIdentity, requestContext: ctx2)
        let sse2 = String(decoding: plain2, as: UTF8.self)
        XCTAssertTrue(sse2.contains("message_start"), sse2)
        XCTAssertTrue(sse2.contains(completionCanary), sse2)
        XCTAssertTrue(sse2.contains("message_stop"), sse2)

        let observed = await runtime.observedRequests
        XCTAssertEqual(observed.count, 2)
        for req in observed {
            XCTAssertNil(req.conversationKey)
            XCTAssertFalse(req.conversationCacheOnly)
            XCTAssertEqual(req.ingestProvenance, .privacy)
        }

        // 3. Outer WS stream=true carries decrypted stream=false JSON seamlessly (no X-Malibu-Stream header required).
        let (encReq3, ctx3) = try clientIdentity.encryptRequest(body: jsonReq)
        let wireBody3 = "ehbp1:\(ctx3.requestEnc.ehbpHexString):chat_completions:\(encReq3.base64EncodedString())"
        try await relay.handleInferenceRequest([
            "type": "inference_request",
            "request_id": "ehbp-ws-outer-stream-inner-json",
            "stream": true,
            "body": wireBody3,
            "body_encoding": EHBPWSEncoding.encodingName,
        ])
        await waitUntilIdle(relay)

        let frames3 = await recorder.drainAll()
        let plain3 = try decryptWSChunks(frames: frames3, clientIdentity: clientIdentity, requestContext: ctx3)
        let obj3 = try XCTUnwrap(JSONSerialization.jsonObject(with: plain3) as? [String: Any])
        let choices3 = try XCTUnwrap(obj3["choices"] as? [[String: Any]])
        XCTAssertEqual((choices3.first?["message"] as? [String: Any])?["content"] as? String, completionCanary)
    }

    func testInferenceRelayEHBPV1KeyMismatchEmitsErrorEndFrameBeforeRuntime() async throws {
        let serverIdentity = EHBPServerIdentity()
        let wrongClient = try EHBPIdentity(config: EHBPServerIdentity().configBytes)
        let runtime = EHBPTestRuntime(completionText: completionCanary)
        let recorder = EHBPFrameRecorder()
        let status = ProviderStatus(
            modelID: "fixture-model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 1)
        )
        let relay = InferenceRelay(
            modelRuntime: runtime,
            providerStatus: status,
            loadedModelID: "fixture-model",
            maxActiveRequests: 1,
            maxBodyBytes: 1_000_000,
            ehbpIdentity: serverIdentity,
            sendFrame: { frame in await recorder.append(frame) }
        )

        let reqData = try JSONSerialization.data(withJSONObject: [
            "model": "fixture-model",
            "messages": [["role": "user", "content": promptCanary]],
        ])
        let (enc, ctx) = try wrongClient.encryptRequest(body: reqData)
        let wireBody = "ehbp1:\(ctx.requestEnc.ehbpHexString):chat_completions:\(enc.base64EncodedString())"
        try await relay.handleInferenceRequest([
            "type": "inference_request",
            "request_id": "ehbp-ws-wrong-key",
            "stream": false,
            "body": wireBody,
            "body_encoding": EHBPWSEncoding.encodingName,
        ])
        await waitUntilIdle(relay)

        let frames = await recorder.drainAll()
        let end = try XCTUnwrap(frames.last)
        XCTAssertEqual(end["type"] as? String, "inference_response_end")
        XCTAssertEqual(end["status"] as? String, "error")
        XCTAssertEqual(end["error"] as? String, EHBPWSEncoding.errorKeyMismatch)
        XCTAssertEqual(end["chunks_sent"] as? Int, 0)
        let calls = await runtime.calls
        XCTAssertEqual(calls, 0)
    }

    private func decryptWSChunks(
        frames: [[String: Any]],
        clientIdentity: EHBPIdentity,
        requestContext: EHBPRequestContext
    ) throws -> Data {
        let chunks = frames.filter { $0["type"] as? String == "inference_response_chunk" }
        XCTAssertFalse(chunks.isEmpty)
        var decryptor: EHBPResponseDecryptor?
        var out = Data()
        for (idx, frame) in chunks.enumerated() {
            let dataStr = try XCTUnwrap(frame["data"] as? String)
            if idx == 0 {
                XCTAssertTrue(dataStr.hasPrefix(EHBPWSEncoding.requestPrefix), dataStr)
                let remainder = String(dataStr.dropFirst(EHBPWSEncoding.requestPrefix.count))
                let parts = remainder.split(separator: ":", maxSplits: 1)
                XCTAssertEqual(parts.count, 2)
                let nonceData = try XCTUnwrap(Data(ehbpHex: String(parts[0])))
                let km = try clientIdentity.deriveResponseKeys(context: requestContext, responseNonce: nonceData)
                var dec = EHBPResponseDecryptor(keyMaterial: km)
                let frameBytes = try XCTUnwrap(Data(base64Encoded: String(parts[1])))
                for plain in try dec.push(frameBytes) {
                    out.append(plain)
                }
                decryptor = dec
            } else {
                XCTAssertTrue(dataStr.hasPrefix(EHBPWSEncoding.continuationPrefix), dataStr)
                let b64 = String(dataStr.dropFirst(EHBPWSEncoding.continuationPrefix.count))
                let frameBytes = try XCTUnwrap(Data(base64Encoded: b64))
                var dec = try XCTUnwrap(decryptor)
                for plain in try dec.push(frameBytes) {
                    out.append(plain)
                }
                decryptor = dec
            }
        }
        try decryptor?.finish()
        return out
    }

    private func waitUntilIdle(_ relay: InferenceRelay) async {
        let idle = await relay.waitUntilIdle(timeoutSeconds: 10)
        XCTAssertTrue(idle)
    }

    private func withServer<T>(
        runtime: EHBPTestRuntime,
        ehbpIdentity: EHBPServerIdentity,
        operation: (Int) async throws -> T
    ) async throws -> T {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let status = ProviderStatus(
            modelID: "fixture-model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 1)
        )
        let channel = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(RouterHandler(
                        modelID: "fixture-model",
                        providerID: "fixture-provider",
                        coordinatorURL: nil,
                        modelRuntime: runtime,
                        providerStatus: status,
                        warmSwapEnabled: false,
                        maxBodyBytes: 1_000_000,
                        receiptBuilder: nil,
                        ehbpIdentity: ehbpIdentity
                    ))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        do {
            let result = try await operation(try XCTUnwrap(channel.localAddress?.port))
            try await channel.close().get()
            try await group.shutdownGracefully()
            return result
        } catch {
            try? await channel.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
    }
}

private actor EHBPFrameRecorder {
    private var frames: [[String: Any]] = []

    func append(_ frame: [String: Any]) {
        frames.append(frame)
    }

    func drainAll() -> [[String: Any]] {
        let copy = frames
        frames.removeAll()
        return copy
    }
}

private actor EHBPTestRuntime: ModelRuntimeServing {
    let completionText: String
    private(set) var calls = 0
    private(set) var observedRequests: [ChatCompletionRequest] = []

    init(completionText: String) {
        self.completionText = completionText
    }

    var loadedModelHash: String? { nil }
    var loadedModelHashAlgorithm: String? { nil }
    var loadedWeightsManifestSHA256: String? { nil }
    var isLoaded: Bool { true }
    nonisolated var isSettlementReceiptEligible: Bool { false }
    nonisolated var settlementRuntimeSource: String? { nil }

    func setProviderStatus(_ providerStatus: ProviderStatus) {}
    func unregisterInFlight(_ id: Int) {}

    func acquireRequestHandle(_ request: ChatCompletionRequest) throws -> RequestHandle {
        RequestHandle(
            snapshot: RuntimeSnapshot(state: .ready, container: nil, modelID: request.model, modelHash: nil),
            registrationID: 0,
            drainCancelled: DrainCancelToken()
        )
    }

    func preflight(_ request: ChatCompletionRequest, with handle: RequestHandle) async throws {}

    func complete(_ request: ChatCompletionRequest, shouldCancel: @escaping @Sendable () -> Bool) async throws -> CompletionResult {
        calls += 1
        observedRequests.append(request)
        return CompletionResult(
            content: completionText,
            finishReason: "stop",
            promptTokens: 3,
            completionTokens: 2,
            settlementDisposition: .eligibleOwner
        )
    }

    func stream(
        _ request: ChatCompletionRequest,
        with handle: RequestHandle,
        shouldCancel: @escaping @Sendable () -> Bool,
        onChunk: @escaping @Sendable (StreamChunk) -> Void
    ) async throws -> CompletionResult {
        calls += 1
        observedRequests.append(request)
        onChunk(.content(completionText))
        return CompletionResult(
            content: completionText,
            finishReason: "stop",
            promptTokens: 3,
            completionTokens: 2,
            settlementDisposition: .eligibleOwner
        )
    }
}
