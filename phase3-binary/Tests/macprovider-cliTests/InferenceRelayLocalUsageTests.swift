import Foundation
import MacProviderCore
import NIO
import NIOHTTP1
import XCTest
@testable import macprovider_cli

final class InferenceRelayLocalUsageTests: XCTestCase {
    private let modelID = "mlx-community/Test-Relay-Usage-Model"

    func testRelayRecordsCompletedNonStreamingAndStreamingRequestsUnderNetworkServedScope() async throws {
        let store = try makeUsageStore()
        let runtime = FakeTimedUsageRuntime(
            modelID: modelID,
            promptTokens: 200,
            cachedPromptTokens: 50,
            completionTokens: 40,
            prefillDelayMS: 150,
            decodeDelayMS: 400
        )
        let status = ProviderStatus(
            modelID: modelID,
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 2)
        )
        let relay = InferenceRelay(
            modelRuntime: runtime,
            providerStatus: status,
            loadedModelID: modelID,
            maxActiveRequests: 2,
            maxBodyBytes: 8192,
            localUsageStore: store,
            sendFrame: { _ in }
        )

        try await relay.handleInferenceRequest([
            "type": "inference_request",
            "request_id": "req-non-streaming-usage",
            "stream": false,
            "body": #"{"model":"mlx-community/Test-Relay-Usage-Model","messages":[{"role":"user","content":"hello"}]}"#,
        ])
        try await relay.handleInferenceRequest([
            "type": "inference_request",
            "request_id": "req-streaming-usage",
            "stream": true,
            "body": #"{"model":"mlx-community/Test-Relay-Usage-Model","stream":true,"messages":[{"role":"user","content":"hello"}]}"#,
        ])

        let drained = await relay.waitUntilIdle(timeoutSeconds: 5)
        XCTAssertTrue(drained)

        let networkSnap = store.snapshot(days: 7, scope: .networkServed)
        XCTAssertEqual(networkSnap.session.requests, 2)
        XCTAssertEqual(networkSnap.allTime.requests, 2)
        XCTAssertEqual(networkSnap.allTime.promptTokens, 400)
        XCTAssertEqual(networkSnap.allTime.cachedTokens, 100)
        XCTAssertEqual(networkSnap.allTime.outputTokens, 80)
        XCTAssertEqual(networkSnap.allTime.totalTokens, 480)
        // Uncached = 150 tokens/request in 150ms => 1000 tok/s
        XCTAssertEqual(try XCTUnwrap(networkSnap.allTime.avgPrefillTokPerSec), 1000.0, accuracy: 1.0)
        // Output = 40 tokens/request in 400ms => 100 tok/s
        XCTAssertEqual(try XCTUnwrap(networkSnap.allTime.avgDecodeTokPerSec), 100.0, accuracy: 1.0)
        XCTAssertEqual(networkSnap.models.map(\.model), [modelID])
        XCTAssertEqual(networkSnap.models.first?.requests, 2)

        let localSnap = store.snapshot(days: 7, scope: .local)
        XCTAssertEqual(localSnap.allTime.requests, 0)

        let allSnap = store.snapshot(days: 7, scope: nil)
        XCTAssertEqual(allSnap.allTime.requests, 2)
        XCTAssertEqual(allSnap.allTime.totalTokens, 480)
    }

    func testRelayDoesNotRecordFailedOrCancelledRequests() async throws {
        let store = try makeUsageStore()
        let failingRuntime = FakeTimedUsageRuntime(
            modelID: modelID,
            promptTokens: 100,
            cachedPromptTokens: 0,
            completionTokens: 20,
            prefillDelayMS: 100,
            decodeDelayMS: 200,
            mode: .failWithError
        )
        let status = ProviderStatus(
            modelID: modelID,
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 2)
        )
        let failingRelay = InferenceRelay(
            modelRuntime: failingRuntime,
            providerStatus: status,
            loadedModelID: modelID,
            maxActiveRequests: 2,
            maxBodyBytes: 8192,
            localUsageStore: store,
            sendFrame: { _ in }
        )

        // Runtime error
        try await failingRelay.handleInferenceRequest([
            "type": "inference_request",
            "request_id": "req-fail-runtime",
            "stream": false,
            "body": #"{"model":"mlx-community/Test-Relay-Usage-Model","messages":[{"role":"user","content":"hello"}]}"#,
        ])
        // Model mismatch error
        try await failingRelay.handleInferenceRequest([
            "type": "inference_request",
            "request_id": "req-fail-model",
            "stream": false,
            "body": #"{"model":"mlx-community/Wrong-Model","messages":[{"role":"user","content":"hello"}]}"#,
        ])
        let failingDrained = await failingRelay.waitUntilIdle(timeoutSeconds: 5)
        XCTAssertTrue(failingDrained)

        // Cancelled request
        let cancelRuntime = FakeTimedUsageRuntime(
            modelID: modelID,
            promptTokens: 100,
            cachedPromptTokens: 0,
            completionTokens: 20,
            prefillDelayMS: 100,
            decodeDelayMS: 200,
            mode: .waitForCancel
        )
        let cancelRelay = InferenceRelay(
            modelRuntime: cancelRuntime,
            providerStatus: status,
            loadedModelID: modelID,
            maxActiveRequests: 2,
            maxBodyBytes: 8192,
            localUsageStore: store,
            sendFrame: { _ in }
        )
        try await cancelRelay.handleInferenceRequest([
            "type": "inference_request",
            "request_id": "req-cancelled",
            "stream": true,
            "body": #"{"model":"mlx-community/Test-Relay-Usage-Model","stream":true,"messages":[{"role":"user","content":"hello"}]}"#,
        ])
        try await cancelRelay.handleCancelRequest([
            "type": "cancel_request",
            "request_id": "req-cancelled",
        ])
        let cancelDrained = await cancelRelay.waitUntilIdle(timeoutSeconds: 5)
        XCTAssertTrue(cancelDrained)

        XCTAssertEqual(store.snapshot(days: 7, scope: .networkServed).allTime.requests, 0)
        XCTAssertEqual(store.snapshot(days: 7, scope: nil).allTime.requests, 0)
    }

    func testLocalUsageEndpointSurfacesRelayRecordedNetworkServedRequests() async throws {
        let store = try makeUsageStore()
        let runtime = FakeTimedUsageRuntime(
            modelID: modelID,
            promptTokens: 120,
            cachedPromptTokens: 20,
            completionTokens: 30,
            prefillDelayMS: 100,
            decodeDelayMS: 300
        )
        let status = ProviderStatus(
            modelID: modelID,
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 2)
        )
        let relay = InferenceRelay(
            modelRuntime: runtime,
            providerStatus: status,
            loadedModelID: modelID,
            maxActiveRequests: 2,
            maxBodyBytes: 8192,
            localUsageStore: store,
            sendFrame: { _ in }
        )

        try await relay.handleInferenceRequest([
            "type": "inference_request",
            "request_id": "req-relay-http-surface",
            "stream": false,
            "body": #"{"model":"mlx-community/Test-Relay-Usage-Model","messages":[{"role":"user","content":"hello"}]}"#,
        ])
        let drained = await relay.waitUntilIdle(timeoutSeconds: 5)
        XCTAssertTrue(drained)

        // Also record one local request so we verify scope filtering via HTTP.
        store.record(
            model: modelID,
            scope: .local,
            promptTokens: 50,
            cachedTokens: 0,
            outputTokens: 10,
            prefillMS: 50,
            decodeMS: 100
        )

        try await withLocalUsageServer(runtime: runtime, status: status, store: store) { port in
            let networkSnap = try await fetchLocalUsage(port: port, path: "/v1/local/usage?scope=network_served")
            XCTAssertEqual(networkSnap.allTime.requests, 1)
            XCTAssertEqual(networkSnap.allTime.promptTokens, 120)
            XCTAssertEqual(networkSnap.allTime.cachedTokens, 20)
            XCTAssertEqual(networkSnap.allTime.outputTokens, 30)
            XCTAssertEqual(networkSnap.allTime.totalTokens, 150)
            XCTAssertEqual(try XCTUnwrap(networkSnap.allTime.avgPrefillTokPerSec), 1000.0, accuracy: 1.0)
            XCTAssertEqual(try XCTUnwrap(networkSnap.allTime.avgDecodeTokPerSec), 100.0, accuracy: 1.0)

            let localSnap = try await fetchLocalUsage(port: port, path: "/v1/local/usage?scope=local")
            XCTAssertEqual(localSnap.allTime.requests, 1)
            XCTAssertEqual(localSnap.allTime.totalTokens, 60)

            let allSnap = try await fetchLocalUsage(port: port, path: "/v1/local/usage")
            XCTAssertEqual(allSnap.allTime.requests, 2)
            XCTAssertEqual(allSnap.allTime.promptTokens, 170)
            XCTAssertEqual(allSnap.allTime.cachedTokens, 20)
            XCTAssertEqual(allSnap.allTime.outputTokens, 40)
            XCTAssertEqual(allSnap.allTime.totalTokens, 210)
        }
    }

    private func makeUsageStore() throws -> LocalUsageStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay-local-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return try LocalUsageStore(path: dir.appendingPathComponent("usage.sqlite").path)
    }

    private func fetchLocalUsage(port: Int, path: String) async throws -> MacProviderCore.LocalUsageSnapshot {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200, "Unexpected status for \(path): \(String(decoding: data, as: UTF8.self))")
        return try JSONDecoder().decode(MacProviderCore.LocalUsageSnapshot.self, from: data)
    }

    private func withLocalUsageServer<T>(
        runtime: any ModelRuntimeServing,
        status: ProviderStatus,
        store: LocalUsageStore,
        operation: (Int) async throws -> T
    ) async throws -> T {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let servedModelID = modelID
        let channel = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(RouterHandler(
                        modelID: servedModelID,
                        providerID: "fixture-provider",
                        coordinatorURL: nil,
                        modelRuntime: runtime,
                        providerStatus: status,
                        warmSwapEnabled: false,
                        maxBodyBytes: 1_000_000,
                        receiptBuilder: nil,
                        localUsageStore: store
                    ))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let port = try XCTUnwrap(channel.localAddress?.port)
        do {
            let result = try await operation(port)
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

private actor FakeTimedUsageRuntime: ModelRuntimeServing {
    enum Mode {
        case succeed
        case failWithError
        case waitForCancel
    }

    private let servedSnapshot: RuntimeSnapshot
    private let promptTokens: Int
    private let cachedPromptTokens: Int
    private let completionTokens: Int
    private let prefillDelayMS: Int
    private let decodeDelayMS: Int
    private let mode: Mode

    init(
        modelID: String,
        promptTokens: Int,
        cachedPromptTokens: Int,
        completionTokens: Int,
        prefillDelayMS: Int,
        decodeDelayMS: Int,
        mode: Mode = .succeed
    ) {
        self.servedSnapshot = RuntimeSnapshot(
            state: .ready,
            container: nil,
            modelID: modelID,
            modelHash: "sha256:test"
        )
        self.promptTokens = promptTokens
        self.cachedPromptTokens = cachedPromptTokens
        self.completionTokens = completionTokens
        self.prefillDelayMS = prefillDelayMS
        self.decodeDelayMS = decodeDelayMS
        self.mode = mode
    }

    var loadedModelHash: String? { servedSnapshot.modelHash }
    var loadedModelHashAlgorithm: String? { servedSnapshot.modelHashAlgorithm }
    var loadedWeightsManifestSHA256: String? { nil }
    var isLoaded: Bool { true }
    nonisolated var isSettlementReceiptEligible: Bool { false }
    nonisolated var settlementRuntimeSource: String? { nil }
    func setProviderStatus(_ providerStatus: ProviderStatus) {}

    func currentSnapshot() async -> RuntimeSnapshot {
        servedSnapshot
    }

    private func markDeterministicTimeline() {
        guard let timeline = RequestTimeline.current else { return }
        let started = timeline.admitted
        let firstToken = started + .milliseconds(prefillDelayMS)
        let ended = firstToken + .milliseconds(decodeDelayMS)
        timeline.mark(.started, at: started)
        timeline.mark(.firstToken, at: firstToken)
        timeline.mark(.ended, at: ended)
    }

    private func makeResult() -> CompletionResult {
        CompletionResult(
            content: "hello back",
            finishReason: "stop",
            promptTokens: promptTokens,
            cachedPromptTokens: cachedPromptTokens,
            completionTokens: completionTokens,
            generationMilliseconds: Int64(decodeDelayMS),
            settlementDisposition: .eligibleOwner
        )
    }

    func complete(
        _ request: ChatCompletionRequest,
        shouldCancel: @escaping @Sendable () -> Bool
    ) async throws -> CompletionResult {
        switch mode {
        case .succeed:
            markDeterministicTimeline()
            return makeResult()
        case .failWithError:
            throw APIError(status: 500, message: "synthetic failure", code: "internal_error")
        case .waitForCancel:
            while !shouldCancel() {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            return makeResult()
        }
    }

    func completeWithServedSnapshot(
        _ request: ChatCompletionRequest,
        shouldCancel: @escaping @Sendable () -> Bool
    ) async throws -> (CompletionResult, RuntimeSnapshot) {
        let result = try await complete(request, shouldCancel: shouldCancel)
        return (result, servedSnapshot)
    }

    func acquireRequestHandle(_ request: ChatCompletionRequest) throws -> RequestHandle {
        RequestHandle(snapshot: servedSnapshot, registrationID: 0, drainCancelled: DrainCancelToken())
    }

    func preflight(_ request: ChatCompletionRequest, with handle: RequestHandle) async throws {}

    func stream(
        _ request: ChatCompletionRequest,
        with handle: RequestHandle,
        shouldCancel: @escaping @Sendable () -> Bool,
        onChunk: @escaping @Sendable (StreamChunk) -> Void
    ) async throws -> CompletionResult {
        switch mode {
        case .succeed:
            markDeterministicTimeline()
            onChunk(.content("hello "))
            onChunk(.content("back"))
            return makeResult()
        case .failWithError:
            throw APIError(status: 500, message: "synthetic failure", code: "internal_error")
        case .waitForCancel:
            onChunk(.content("partial"))
            while !shouldCancel() {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            return makeResult()
        }
    }

    func unregisterInFlight(_ id: Int) {}
}
