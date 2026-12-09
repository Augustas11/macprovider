import Foundation
import MLX
import MLXLMCommon
@testable import MacProviderCore
@testable import MacProviderCLILib
import XCTest

final class ContinuousBatchSchedulerTests: XCTestCase {
    override func invokeTest() {
        Device.withDefaultDevice(Device(.cpu)) {
            XCTAssertEqual(Device.defaultDevice().deviceType, .cpu)
            super.invokeTest()
        }
    }

    override class func setUp() {
        super.setUp()
        MLXTestDevice.pinProcessCPUDefaultWithoutMetallib()
    }

    func testLabBatchCompositionWaitsForEveryRowAndUsesDeclaredOrder() async throws {
        let backend = ScriptedBackend(scripts: ["first": [11], "second": [22]])
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            maxPrefillRowsPerIteration: 2,
            backend: backend
        )
        let installed = await scheduler.installLabBatchComposition(["second", "first"])
        XCTAssertTrue(installed)

        let first = Task {
            try await scheduler.submit(.init(
                id: "first", conversationKey: "", promptTokens: [1], maxOutputTokens: 1
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        let prefillCallsWhileFenced = await backend.prefillCallCount()
        XCTAssertEqual(prefillCallsWhileFenced, 0, "the pump must remain fenced")

        let second = Task {
            try await scheduler.submit(.init(
                id: "second", conversationKey: "", promptTokens: [2], maxOutputTokens: 1
            ))
        }
        _ = try await (first.value, second.value)

        let prefillOrder = await backend.prefillOrder()
        XCTAssertEqual(prefillOrder.first, ["second", "first"])
    }

    func testLabRequestFenceNamesItsRowsInIndexOrder() {
        XCTAssertEqual(LabRequestFence.composition(forRequestID: "labfence-ab12-3-2"),
                       ["labfence-ab12-3-0", "labfence-ab12-3-1", "labfence-ab12-3-2"])
        XCTAssertEqual(LabRequestFence.composition(forRequestID: "labfence-x-1-0"), ["labfence-x-1-0"])
        for id in ["labfence-ab-3-3", "labfence-ab-0-0", "labfence-ab-65-0", "labfence--3-0", "labfence-a_b-3-0",
                   "labfence-ab-03-0", "labfence-ab-3-01", "labfence-ab-3", "labfence-ab-3-0-1", "fence-ab-3-0",
                   "labfence-ab-+3-0", "labfence-ab-3-٣", String(repeating: "a", count: 4)] {
            XCTAssertNil(LabRequestFence.composition(forRequestID: id), id)
        }
    }

    /// #2448: rows of a request-named fence that arrive out of order are held
    /// until all are queued, then prefill and decode in index order.
    func testLabRequestFenceHoldsRowsAndOrdersAdmissionByIndex() async throws {
        let ids = (0 ..< 3).map { "labfence-t1-3-\($0)" }
        let backend = ScriptedBackend(scripts: Dictionary(uniqueKeysWithValues: ids.map { ($0, [7, 8, 9, 10]) }))
        let scheduler = try await makeScheduler(maxActiveRows: 3, maxPrefillRowsPerIteration: 3, backend: backend)
        var tasks: [Task<ContinuousBatchSchedulerResult, Error>] = []
        for (queued, id) in [ids[2], ids[0], ids[1]].enumerated() {
            tasks.append(Task {
                try await scheduler.submit(.init(id: id, conversationKey: "", promptTokens: [1, 2], maxOutputTokens: 4))
            })
            guard queued < 2 else { break }
            try await eventually { await scheduler.metrics().waitingCount == queued + 1 }
            let prefills = await backend.prefillCallCount()
            XCTAssertEqual(prefills, 0, "the pump must stay fenced until every row is queued")
        }
        for task in tasks { _ = try await task.value }
        let prefillOrder = await backend.prefillOrder().flatMap { $0 }
        XCTAssertEqual(prefillOrder, ids)
        let decodeBatches = await backend.decodeBatches()
        XCTAssertTrue(decodeBatches.contains { $0.count == 3 }, "the fenced rows must decode together: \(decodeBatches)")
        for batch in decodeBatches {
            XCTAssertEqual(batch, ids.filter(batch.contains), "decode rows must follow the fence order")
        }
    }

    func testConfigurationHonorsExplicitPrefillTokensPerIterationAndDefault() {
        let snapshot = ContinuousBatchSchedulerSnapshot(
            modelID: Self.modelID,
            modelSHA256: Self.modelSHA,
            weightsGeneration: 3
        )
        let explicit = ContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(),
            tuple: Self.tuple(),
            maxActiveRows: 2,
            decodeHeadroomTokens: 2,
            maxPrefillTokensPerIteration: 4_096,
            maxPromptChunkTokens: 256,
            snapshot: snapshot
        )
        XCTAssertEqual(explicit.maxPrefillTokensPerIteration, 4_096, "an explicit budget must be honored verbatim")

        // Unset falls back to maxPromptChunkTokens at the configuration layer;
        // the serve path (ModelRuntime) passes defaultPrefillTokensPerIteration
        // explicitly so the raised default applies when the operator sets no key.
        let unset = ContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(),
            tuple: Self.tuple(),
            maxActiveRows: 2,
            decodeHeadroomTokens: 2,
            maxPromptChunkTokens: 256,
            snapshot: snapshot
        )
        XCTAssertEqual(unset.maxPrefillTokensPerIteration, 256)
        XCTAssertEqual(ContinuousBatchSchedulerConfiguration.defaultPrefillTokensPerIteration, 2_048)
    }

    func testDescriptorDrivenLocalCapabilityRejectsUnsupportedTuple() {
        let descriptor = Self.descriptor(supportsMoE: false)
        var tuple = Self.tuple()
        tuple = ContinuousBatchingRequestedTuple(
            modelID: tuple.modelID,
            modelSHA256: "different",
            tokenizerSHA256: tuple.tokenizerSHA256,
            chatTemplateSHA256: tuple.chatTemplateSHA256,
            cacheClass: tuple.cacheClass,
            kvDType: tuple.kvDType,
            requiresMoE: tuple.requiresMoE,
            hardwareClass: tuple.hardwareClass,
            metallibSHA256: tuple.metallibSHA256,
            kernelIdentifier: tuple.kernelIdentifier,
            parityLabel: tuple.parityLabel,
            poolEpoch: tuple.poolEpoch
        )

        XCTAssertEqual(
            ContinuousBatchScheduler.localCapabilityReason(descriptor: descriptor, tuple: tuple),
            "local_paged_kv_descriptor_mismatch"
        )
    }

    func testMoETupleRequiresSeparatePromotionEvidenceAtSchedulerAdmission() async throws {
        let backend = ScriptedBackend(scripts: [:])
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(supportsMoE: true),
            tuple: Self.tuple(requiresMoE: true),
            maxActiveRows: 2,
            backend: backend
        )

        do {
            _ = try await scheduler.submit(.init(
                id: "moe-without-evidence",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 1
            ))
            XCTFail("expected the independent MoE promotion-evidence gate")
        } catch ContinuousBatchSchedulerError.unsupported(let reason) {
            XCTAssertEqual(reason, "moe_promotion_evidence_unavailable")
        }

        let prefillCalls = await backend.prefillCallCount()
        let decodeCalls = await backend.decodeCallCount()
        XCTAssertEqual(prefillCalls, 0)
        XCTAssertEqual(decodeCalls, 0)
    }

    func testMoETupleAdmitsWhenPromotionEvidenceIsAvailable() {
        let descriptor = Self.descriptor(supportsMoE: true)
        let tuple = Self.tuple(requiresMoE: true)
        XCTAssertNil(
            ContinuousBatchScheduler.localCapabilityReason(
                descriptor: descriptor,
                tuple: tuple,
                moePromotionEvidenceAvailable: true
            )
        )
        XCTAssertEqual(
            ContinuousBatchScheduler.localCapabilityReason(
                descriptor: descriptor,
                tuple: tuple,
                moePromotionEvidenceAvailable: false
            ),
            "moe_promotion_evidence_unavailable"
        )
    }

    func testCachedPromptTokensRequireRetainedPagedKVHandoff() async throws {
        let backend = ScriptedBackend(scripts: [:])
        let scheduler = try await makeScheduler(maxActiveRows: 2, backend: backend)

        do {
            _ = try await scheduler.submit(.init(
                id: "sticky",
                conversationKey: "conversation-1",
                promptTokens: [1, 2],
                maxOutputTokens: 1,
                cachedPromptTokens: 1
            ))
            XCTFail("expected retained FR-PKV10 handoff evidence")
        } catch ContinuousBatchSchedulerError.unsupported(let reason) {
            XCTAssertEqual(reason, "continuous_batching_paged_kv_handoff_unavailable")
        }

        let prefillCalls = await backend.prefillCallCount()
        let decodeCalls = await backend.decodeCallCount()
        let metrics = await scheduler.metrics()
        XCTAssertEqual(prefillCalls, 0)
        XCTAssertEqual(decodeCalls, 0)
        XCTAssertTrue(metrics.diagnostics.contains(.stickyCacheUnsupported))
    }

    func testRequestTimelineRecorderLeavesTokensAndSchedulingUnchanged() async throws {
        func run(recording timeline: RequestTimeline?) async throws -> (ContinuousBatchSchedulerResult, prefill: Int, decode: Int) {
            let backend = ScriptedBackend(scripts: ["timed": [101, 102, 103]])
            let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
            let request = ContinuousBatchSchedulerRequest(
                id: "timed",
                conversationKey: "",
                promptTokens: [1, 2, 3],
                maxOutputTokens: 3,
                temperature: 0.0,
                topP: 1.0
            )
            let result: ContinuousBatchSchedulerResult
            if let timeline {
                result = try await scheduler.submit(
                    request,
                    tokenSink: { ModelRuntime.noteContinuousBatchTokenEvent($0, on: timeline) },
                    onStarted: { timeline.markStarted() }
                )
                ModelRuntime.noteContinuousBatchRowReturned(result, on: timeline)
            } else {
                result = try await scheduler.submit(request)
            }
            return (result, await backend.prefillCallCount(), await backend.decodeCallCount())
        }

        let plain = try await run(recording: nil)
        let timeline = RequestTimeline()
        let recorded = try await run(recording: timeline)

        XCTAssertEqual(recorded.0.outputTokens, [101, 102, 103])
        XCTAssertEqual(recorded.0.outputTokens, plain.0.outputTokens)
        XCTAssertEqual(recorded.0.generatedTokens, plain.0.generatedTokens)
        XCTAssertEqual(recorded.0.terminalStatus, plain.0.terminalStatus)
        XCTAssertEqual(recorded.prefill, plain.prefill)
        XCTAssertEqual(recorded.decode, plain.decode)
        let marks = timeline.snapshot()
        let started = try XCTUnwrap(marks.started)
        let firstToken = try XCTUnwrap(marks.firstToken)
        let ended = try XCTUnwrap(marks.ended)
        XCTAssertLessThanOrEqual(marks.admitted, started)
        XCTAssertLessThanOrEqual(started, firstToken)
        XCTAssertLessThanOrEqual(firstToken, ended)
        XCTAssertFalse(marks.replayed)
        XCTAssertNotNil(marks.prefillWallMs)
    }

    /// Issue #2341: a row alone averages one active row; a row that finishes
    /// without a decode step reports one row; a replay carries no served path.
    func testServedPathRowAloneZeroStepAndReplay() async throws {
        let backend = ScriptedBackend(scripts: ["alone": [101, 102, 103, 104], "one": [7]])
        let scheduler = try await makeScheduler(maxActiveRows: 2, backend: backend)
        let alone = ContinuousBatchSchedulerRequest(id: "alone", conversationKey: "", promptTokens: [1, 2], maxOutputTokens: 4)
        let result = try await scheduler.submit(alone)
        XCTAssertEqual(result.outputTokens, [101, 102, 103, 104])
        XCTAssertEqual(result.servedPath, ServedPath(path: .continuousBatching, rows: 1))
        let replay = try await scheduler.submit(alone)
        XCTAssertEqual(replay.settlementDisposition, .nonSettlingReplay)
        XCTAssertEqual(replay.outputTokens, result.outputTokens)
        XCTAssertNil(replay.servedPath)
        let one = try await scheduler.submit(.init(id: "one", conversationKey: "", promptTokens: [3], maxOutputTokens: 1))
        XCTAssertEqual(one.outputTokens, [7])
        XCTAssertEqual(one.servedPath, ServedPath(path: .continuousBatching, rows: 1))
    }

    /// Issue #2341: row `a` decodes 8 steps; three rows join it for the first
    /// five (prefilling or decoding: 4 active rows), one stays for the sixth (2)
    /// and `a` runs the last two alone: (5 x 4 + 2 + 1 + 1) / 8 = 3. The
    /// counters change no token, terminal or backend call: two runs match.
    func testServedPathRowMeanCountsJoinedRowsAndLeavesSchedulingUnchanged() async throws {
        func run() async throws -> (results: [ContinuousBatchSchedulerResult], prefill: Int, decode: Int, batches: [[String]]) {
            let gate = AsyncGate()
            let backend = ScriptedBackend(
                scripts: [
                    "a": Array(100 ..< 109),
                    "b": Array(200 ..< 205),
                    "c": Array(300 ..< 305),
                    "d": Array(400 ..< 405),
                ],
                prefillGate: gate
            )
            let scheduler = try await makeScheduler(
                maxActiveRows: 4,
                maxPrefillRowsPerIteration: 4,
                backend: backend
            )
            func request(_ id: String, _ tokens: Int) -> ContinuousBatchSchedulerRequest {
                .init(id: id, conversationKey: "", promptTokens: [1], maxOutputTokens: tokens)
            }
            async let a = scheduler.submit(request("a", 9))
            try await eventually { await backend.prefillCallCount() == 1 }
            async let b = scheduler.submit(request("b", 5))
            try await eventually { await scheduler.metrics().waitingCount == 1 }
            async let c = scheduler.submit(request("c", 5))
            try await eventually { await scheduler.metrics().waitingCount == 2 }
            async let d = scheduler.submit(request("d", 5))
            try await eventually { await scheduler.metrics().waitingCount == 3 }
            await gate.open()
            let results = try await [a, b, c, d]
            return (results, await backend.prefillCallCount(), await backend.decodeCallCount(), await backend.decodeBatches())
        }

        let first = try await run()
        let second = try await run()
        XCTAssertEqual(first.results.map(\.outputTokens), [
            Array(100 ..< 109), Array(200 ..< 205), Array(300 ..< 305), Array(400 ..< 405),
        ])
        XCTAssertEqual(first.results.map(\.terminalStatus), [.length, .length, .length, .length])
        XCTAssertEqual(first.results, second.results)
        XCTAssertEqual(first.prefill, second.prefill)
        XCTAssertEqual(first.decode, second.decode)
        XCTAssertEqual(first.batches.map { $0.sorted() }, second.batches.map { $0.sorted() })
        // Every row's decode steps, with the active rows beside it.
        // Decode batches: b and c prefill together while a decodes, d after them.
        XCTAssertEqual(first.batches.map { $0.sorted() }, [
            ["a"], ["a", "b", "c"], ["a", "b", "c", "d"], ["a", "b", "c", "d"], ["a", "b", "c", "d"],
            ["a", "d"], ["a"], ["a"],
        ])
        XCTAssertEqual(first.results[0].servedPath, ServedPath(path: .continuousBatching, rows: 3))
        // b and c: 4 steps at 4 rows. d: 4, 4, 4, then 2 beside a: 3.5 rounds to 4.
        for joined in first.results.dropFirst() {
            XCTAssertEqual(joined.servedPath, ServedPath(path: .continuousBatching, rows: 4))
        }
    }

    func testConversationKeyWithoutReusableStateBatchesAsFreshRequest() async throws {
        let backend = ScriptedBackend(scripts: ["keyed": [7]])
        let scheduler = try await makeScheduler(maxActiveRows: 2, backend: backend)

        let result = try await scheduler.submit(.init(
            id: "keyed",
            conversationKey: "conversation-1",
            promptTokens: [1, 2],
            maxOutputTokens: 1,
            temperature: 0.0,
            topP: 1.0
        ))

        let prefillCalls = await backend.prefillCallCount()
        let decodeCalls = await backend.decodeCallCount()
        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.conversationKey, "conversation-1")
        XCTAssertEqual(result.cachedPromptTokens, 0)
        XCTAssertEqual(result.outputTokens, [7])
        XCTAssertEqual(prefillCalls, 1)
        XCTAssertEqual(decodeCalls, 0)
    }

    func testFinalPrefillCoversWholePromptAndSeedsDecodeWithFirstGeneratedToken() async throws {
        let backend = ScriptedBackend(scripts: ["exact": [101, 102]])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxPromptChunkTokens: 8,
            backend: backend
        )

        let result = try await scheduler.submit(.init(
            id: "exact",
            conversationKey: "",
            promptTokens: [1, 2, 3, 4],
            maxOutputTokens: 2,
            temperature: 0.0,
            topP: 1.0
        ))

        let prefillTokenCounts = await backend.prefillTokenCountsByCall()
        let prefillTargets = await backend.prefillTargetCounts()
        let decodeCurrentTokens = await backend.currentTokensByDecodeBatch()
        let decodeCommittedCounts = await backend.decodeCommittedCounts()
        let samplerSteps = await backend.observedSamplerSteps()
        XCTAssertEqual(result.outputTokens, [101, 102])
        XCTAssertEqual(prefillTokenCounts, [4])
        XCTAssertEqual(prefillTargets.first, ["exact": 4])
        XCTAssertEqual(decodeCurrentTokens.first, ["exact": 101])
        XCTAssertEqual(decodeCommittedCounts.first, ["exact": 4])
        XCTAssertEqual(samplerSteps, ["exact": [1]])
    }

    func testLongPrefillChunksAreBalancedInsteadOfLeavingTinyTail() async throws {
        let backend = ScriptedBackend(scripts: ["long": [101]])
        let descriptor = Self.descriptor(blockSizeTokens: 32, maxPhysicalBlocks: 128)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 32, maxPhysicalBlocks: 128)
        let scheduler = try await makeScheduler(
            descriptor: descriptor,
            tuple: Self.tuple(),
            maxActiveRows: 1,
            maxPromptChunkTokens: 1024,
            backend: backend,
            allocator: allocator
        )

        let result = try await scheduler.submit(.init(
            id: "long",
            conversationKey: "",
            promptTokens: Array(1...2189),
            maxOutputTokens: 1,
            temperature: 0.0,
            topP: 1.0
        ))

        let prefillTokenCounts = await backend.prefillTokenCountsByCall()
        XCTAssertEqual(result.outputTokens, [101])
        XCTAssertEqual(prefillTokenCounts, [730, 730, 729])
    }

    func testSerialPrefillStrideKeepsTheSerialChunkBoundaries() async throws {
        let backend = ScriptedBackend(scripts: ["minimax": [101]])
        let descriptor = Self.descriptor(blockSizeTokens: 32, maxPhysicalBlocks: 128)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 32, maxPhysicalBlocks: 128)
        let scheduler = try await makeScheduler(
            descriptor: descriptor,
            tuple: Self.tuple(),
            maxActiveRows: 1,
            maxPromptChunkTokens: 512,
            serialPrefillStride: true,
            backend: backend,
            allocator: allocator
        )

        let result = try await scheduler.submit(.init(
            id: "minimax",
            conversationKey: "",
            promptTokens: Array(1...2100),
            maxOutputTokens: 1,
            temperature: 0.0,
            topP: 1.0
        ))

        // The serial legacy-remainder plan of 2,100 tokens at step 512, not
        // the balanced 420 x 5 whose last chunk starts below MiniMax M3's
        // 2,048-token selection threshold.
        let prefillTokenCounts = await backend.prefillTokenCountsByCall()
        XCTAssertEqual(result.outputTokens, [101])
        XCTAssertEqual(prefillTokenCounts, [512, 512, 512, 512, 52])
    }

    /// Inkling 2 (#2505): serial `prepare` strides `prompt[..<n-1]` and runs
    /// the last token alone; CB rows prefill on the same partition.
    func testSerialPrefillStrideReservingTheLastTokenMatchesInklingPrepare() async throws {
        for (count, expected) in [(1500, [512, 512, 475, 1]), (1025, [512, 512, 1]), (1, [1]), (300, [299, 1])] {
            let backend = ScriptedBackend(scripts: ["inkling": [101]])
            let descriptor = Self.descriptor(blockSizeTokens: 32, maxPhysicalBlocks: 128)
            let allocator = try PagedKVBlockAllocator(blockSizeTokens: 32, maxPhysicalBlocks: 128)
            let scheduler = try await makeScheduler(
                descriptor: descriptor,
                tuple: Self.tuple(),
                maxActiveRows: 1,
                maxPromptChunkTokens: 512,
                serialPrefillStride: true,
                serialPrefillReservesLastToken: true,
                backend: backend,
                allocator: allocator
            )
            let result = try await scheduler.submit(.init(
                id: "inkling",
                conversationKey: "",
                promptTokens: Array(1...count),
                maxOutputTokens: 1,
                temperature: 0.0,
                topP: 1.0
            ))
            let prefillTokenCounts = await backend.prefillTokenCountsByCall()
            XCTAssertEqual(result.outputTokens, [101], "\(count) tokens")
            XCTAssertEqual(prefillTokenCounts, expected, "\(count) tokens")
        }
    }

    /// A keyed Inkling row keeps the serial partition: prompt checkpoint
    /// positions would end a chunk early (512, 512, 176, 299, 1), and serial
    /// Inkling takes no prompt checkpoints.
    func testSerialPrefillReservingTheLastTokenIgnoresPromptCheckpoints() async throws {
        let backend = ScriptedBackend(scripts: ["inkling-keyed": [101]])
        let descriptor = Self.descriptor(blockSizeTokens: 32, maxPhysicalBlocks: 128)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 32, maxPhysicalBlocks: 128)
        let scheduler = try await makeScheduler(
            descriptor: descriptor,
            tuple: Self.tuple(),
            maxActiveRows: 1,
            maxPromptChunkTokens: 512,
            serialPrefillStride: true,
            serialPrefillReservesLastToken: true,
            backend: backend,
            allocator: allocator
        )
        let result = try await scheduler.submit(.init(
            id: "inkling-keyed",
            conversationKey: "conversation",
            promptTokens: Array(1...1500),
            maxOutputTokens: 1,
            temperature: 0.0,
            topP: 1.0,
            recurrentCheckpointPositions: [1200]
        ))
        let prefillTokenCounts = await backend.prefillTokenCountsByCall()
        XCTAssertEqual(result.outputTokens, [101])
        XCTAssertEqual(prefillTokenCounts, [512, 512, 475, 1])
    }

    /// SPEC-038 FR-CB10 item 7 (v0.3.74): the AC-26 leg (a) cold row runs the
    /// forward shapes of the warm row. Warm (run 20261130T234536Z): turn 1
    /// prefilled 227 + 1 of a 228-token prompt, decoded 15 tokens one at a
    /// time, retained 243, and turn 2 resumed there with 12 + 1 of 256. The
    /// cold row splits the same way instead of 255 + 1.
    func testCachedTurnsProbeColdRowRunsTheWarmRowsForwardShapes() async throws {
        let boundaries = ModelRuntime.cachedTurnsProbeColdResumeBoundaries(
            turnOnePromptTokens: 228, cachedTokens: 243, reservesLastPromptToken: true)
        func prefillCounts(id: String, resumeBoundaries: [Int]) async throws -> [Int] {
            let backend = ScriptedBackend(scripts: [id: [101]])
            let descriptor = Self.descriptor(blockSizeTokens: 32, maxPhysicalBlocks: 128)
            let allocator = try PagedKVBlockAllocator(blockSizeTokens: 32, maxPhysicalBlocks: 128)
            let scheduler = try await makeScheduler(
                descriptor: descriptor,
                tuple: Self.tuple(),
                maxActiveRows: 1,
                maxPromptChunkTokens: 512,
                serialPrefillStride: true,
                serialPrefillReservesLastToken: true,
                backend: backend,
                allocator: allocator
            )
            XCTAssertTrue(scheduler.serialPrefillReservesLastToken)
            let result = try await scheduler.submit(.init(
                id: id,
                conversationKey: "conv:\(id)",
                promptTokens: Array(1...256),
                maxOutputTokens: 1,
                temperature: 0.0,
                topP: 1.0,
                promptResumeBoundaries: resumeBoundaries
            ))
            XCTAssertEqual(result.outputTokens, [101], id)
            return await backend.prefillTokenCountsByCall()
        }
        let cold = try await prefillCounts(id: "cold", resumeBoundaries: boundaries)
        XCTAssertEqual(cold, [227] + Array(repeating: 1, count: 16) + [12, 1])
        let unsplit = try await prefillCounts(id: "unsplit", resumeBoundaries: [])
        XCTAssertEqual(unsplit, [255, 1], "the cold row before v0.3.74")
    }

    func testReservingTheLastTokenNeedsTheSerialStride() throws {
        let config = ContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(blockSizeTokens: 32, maxPhysicalBlocks: 128),
            tuple: Self.tuple(),
            maxActiveRows: 1,
            decodeHeadroomTokens: 1,
            serialPrefillReservesLastToken: true,
            snapshot: ContinuousBatchSchedulerSnapshot(
                modelID: Self.modelID, modelSHA256: Self.modelSHA, weightsGeneration: 3
            )
        )
        XCTAssertFalse(config.serialPrefillReservesLastToken)
    }

    func testSerialPrefillStrideIgnoresASmallerPerIterationBudget() async throws {
        let backend = ScriptedBackend(scripts: ["minimax": [101]])
        let descriptor = Self.descriptor(blockSizeTokens: 32, maxPhysicalBlocks: 128)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 32, maxPhysicalBlocks: 128)
        let scheduler = try await makeScheduler(
            descriptor: descriptor,
            tuple: Self.tuple(),
            maxActiveRows: 1,
            maxPromptChunkTokens: 512,
            maxPrefillTokensPerIteration: 256,
            serialPrefillStride: true,
            backend: backend,
            allocator: allocator
        )

        let result = try await scheduler.submit(.init(
            id: "minimax",
            conversationKey: "",
            promptTokens: Array(1...2100),
            maxOutputTokens: 1,
            temperature: 0.0,
            topP: 1.0
        ))

        // An operator budget of 256 must not split the serial 512 stride.
        let prefillTokenCounts = await backend.prefillTokenCountsByCall()
        XCTAssertEqual(result.outputTokens, [101])
        XCTAssertEqual(prefillTokenCounts, [512, 512, 512, 512, 52])
    }

    func testCanonicalSerialToolStopBoundaryIsRetainedForTerminalReplay() async throws {
        let backend = ScriptedBackend(scripts: ["tool-stop": [10, 11, 12, 13]])
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
        let observer = ContinuousBatchCanonicalStopObserver { token in token == 11 }
        let request = ContinuousBatchSchedulerRequest(
            id: "tool-stop",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: 4,
            serialToolStopObserver: observer
        )

        let original = try await scheduler.submit(request)
        XCTAssertEqual(original.terminalStatus, .stop)
        XCTAssertEqual(original.generatedTokens, [10, 11, 12])
        XCTAssertEqual(original.serialToolStopTokenCount, 2)

        let replay = try await scheduler.submit(request)
        XCTAssertEqual(replay.settlementDisposition, .nonSettlingReplay)
        XCTAssertEqual(replay.generatedTokens, original.generatedTokens)
        XCTAssertEqual(replay.serialToolStopTokenCount, 2)
        XCTAssertEqual(observer.stopTokenCount, 2)
    }

    func testKeyedHybridRowSplitsPrefillAtCheckpointsAndDeliversSerialCache() async throws {
        let backend = ScriptedBackend(scripts: ["hybrid": [7, 8]], recurrentCheckpointBackend: true)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxPromptChunkTokens: 4,
            backend: backend,
            allocator: allocator
        )
        let request = ContinuousBatchSchedulerRequest(
            id: "hybrid",
            conversationKey: "conv:hybrid",
            promptTokens: Array(1...12),
            maxOutputTokens: 2,
            temperature: 0.0,
            recurrentCheckpointPositions: [5, 9],
            modelHasRecurrentLayers: true
        )

        let result = try await scheduler.submit(request)

        let events = await backend.events().filter { !$0.hasPrefix("decode:") }
        XCTAssertEqual(events, [
            "prefill:hybrid:3",
            "prefill:hybrid:2",
            "snapshot:hybrid:5",
            "prefill:hybrid:4",
            "snapshot:hybrid:9",
            "prefill:hybrid:3",
            "snapshot:hybrid:13",
        ], "chunks end exactly on each checkpoint and the snapshot follows that chunk")
        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.generatedTokens, [7, 8])
        XCTAssertNil(result.retainedCache)
        let serialCache = try XCTUnwrap(result.serialConversationCache)
        XCTAssertEqual(serialCache.recurrentCheckpoints.map(\.tokenCount), [5, 9, 13])
        XCTAssertEqual(serialCache.tokenCount, 13, "prompt + generated - the last sampled token, never fed back")
        let materialized = await backend.serialMaterializations()
        XCTAssertEqual(materialized["hybrid"], [13, 13], "materialized once, before the row's blocks are released")
        try await eventually { await allocator.freeBlockCount() == 16 }

        let replay = try await scheduler.submit(request)
        XCTAssertEqual(replay.settlementDisposition, .nonSettlingReplay)
        XCTAssertNil(replay.serialConversationCache, "only the settlement owner receives the cache")
    }

    func testHybridTerminalSnapshotLossPublishesNoCache() async throws {
        let bridge = HeadlessRetainedCacheBridge()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 32)
        let backend = ScriptedBackend(
            scripts: ["hybrid": [500, 501]],
            terminalNilRecurrentSnapshots: ["hybrid": [42]],
            recurrentCheckpointBackend: true
        )
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 32),
            maxActiveRows: 1,
            maxPromptChunkTokens: 8,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: bridge
        )

        let result = try await scheduler.submit(.init(
            id: "hybrid",
            conversationKey: "conv:hybrid",
            promptTokens: Array(0..<40),
            maxOutputTokens: 2,
            temperature: 0.0,
            recurrentCheckpointPositions: [33, 38],
            modelHasRecurrentLayers: true
        ))

        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertNil(result.retainedCache)
        XCTAssertNil(result.serialConversationCache)
        let snapshots = await backend.recurrentSnapshots()
        XCTAssertEqual(snapshots["hybrid"], [33, 38, 42])
        let materialized = await backend.serialMaterializations()
        XCTAssertNil(materialized["hybrid"])
        try await eventually { await allocator.freeBlockCount() == 32 }
    }

    func testHybridModelStopRetainedCacheUsesCanonicalTokenCount() async throws {
        let bridge = HeadlessRetainedCacheBridge()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 32)
        let backend = ScriptedBackend(
            scripts: ["hybrid-stop": [500, 7]],
            recurrentCheckpointBackend: true
        )
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 32),
            maxActiveRows: 1,
            maxPromptChunkTokens: 8,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: bridge
        )

        let result = try await scheduler.submit(.init(
            id: "hybrid-stop",
            conversationKey: "conv:hybrid-stop",
            promptTokens: Array(0..<40),
            maxOutputTokens: 2,
            stopTokenSequences: [[7]],
            modelStopTokenIDs: [7],
            temperature: 0.0,
            recurrentCheckpointPositions: [33, 38],
            modelHasRecurrentLayers: true
        ))

        XCTAssertEqual(result.terminalStatus, .stop)
        XCTAssertEqual(result.stopCause, .modelStop)
        let retained = try XCTUnwrap(result.retainedCache)
        XCTAssertEqual(retained.recurrentCheckpoints.map(\.tokenCount), [33, 38, 41])
        let snapshots = await backend.recurrentSnapshots()
        XCTAssertEqual(snapshots["hybrid-stop"], [33, 38, 41])
        let terminalCommits = await backend.terminalCommits()
        XCTAssertNil(terminalCommits["hybrid-stop"])
        await scheduler.acknowledgeRetainedCacheDelivery(retained)
        await scheduler.discardRetainedCache(retained.retainedSequence, conversationKey: "conv:hybrid-stop")
        try await eventually { await allocator.freeBlockCount() == 32 }
    }

    /// SPEC-024 FR-CI2a: a keyed snapshot-family row splits prefill at the
    /// snapshot position and publishes only that prompt snapshot.
    func testKeyedSnapshotRowPublishesOnlyItsPromptSnapshot() async throws {
        let backend = ScriptedBackend(scripts: ["snap": [7, 8]], promptSnapshotBackend: true)
        let scheduler = try await makeScheduler(maxActiveRows: 1, maxPromptChunkTokens: 16, backend: backend)
        let result = try await scheduler.submit(.init(
            id: "snap", conversationKey: "conv:snap", promptTokens: Array(1...40),
            maxOutputTokens: 2, temperature: 0.0, promptSnapshotTokenCount: 36
        ))
        XCTAssertNil(result.retainedCache)
        let cache = try XCTUnwrap(result.serialConversationCache)
        XCTAssertTrue(cache.promptSnapshot)
        XCTAssertEqual(cache.tokenCount, 36)
        let snapshots = await backend.promptSnapshots()
        XCTAssertEqual(snapshots["snap"], [36])
    }

    /// SPEC-001-R013 (v1.9.50): a keyed row cancelled after it joined decode
    /// still publishes nothing as its result, but hands its prompt snapshot to
    /// the caller, which keeps it in place of the whole conversation entry.
    func testRowCancelledDuringDecodeHandsOffItsPromptSnapshot() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["cut": [7, 8, 9]], decodeGate: decodeGate, promptSnapshotBackend: true)
        let scheduler = try await makeScheduler(maxActiveRows: 1, maxPromptChunkTokens: 16, backend: backend)
        let handoff = ContinuousBatchPromptSnapshotHandoff()
        let task = Task {
            try await scheduler.submit(.init(
                id: "cut", conversationKey: "conv:cut", promptTokens: Array(1...40),
                maxOutputTokens: 3, temperature: 0.0, promptSnapshotTokenCount: 36,
                promptSnapshotHandoff: handoff
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        await scheduler.cancel(requestID: "cut")
        await decodeGate.open()
        let result = try await task.value
        XCTAssertEqual(result.terminalStatus, .cancelled)
        XCTAssertNil(result.serialConversationCache)
        let kept = try XCTUnwrap(handoff.take())
        XCTAssertTrue(kept.promptSnapshot)
        XCTAssertEqual(kept.tokenCount, 36)
        XCTAssertNil(handoff.take(), "the snapshot is handed off once")
    }

    /// SPEC-001-R013: a row cancelled during prefill hands off no snapshot.
    func testRowCancelledDuringPrefillHandsOffNoSnapshot() async throws {
        let gate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["early": [7, 8]], prefillGate: gate, promptSnapshotBackend: true)
        let scheduler = try await makeScheduler(maxActiveRows: 1, maxPromptChunkTokens: 16, backend: backend)
        let handoff = ContinuousBatchPromptSnapshotHandoff()
        let task = Task {
            try await scheduler.submit(.init(
                id: "early", conversationKey: "conv:early", promptTokens: Array(1...40),
                maxOutputTokens: 2, temperature: 0.0, promptSnapshotTokenCount: 36,
                promptSnapshotHandoff: handoff
            ))
        }
        try await eventually { await backend.prefillCallCount() == 1 }
        await scheduler.cancel(requestID: "early")
        await gate.open()
        let result = try await task.value
        XCTAssertEqual(result.terminalStatus, .cancelled)
        XCTAssertNil(handoff.take())
    }

    /// SPEC-024-R005 / SPEC-038 AC-26: a positive-cached turn carrying a
    /// GLM-5-Next prompt snapshot gets a table already counting the snapshot
    /// tokens, installs the snapshot, prefills only the rest of the prompt and
    /// publishes its own, longer snapshot.
    func testPositiveCachedSnapshotTurnInstallsTheSnapshotAndResumesPrefill() async throws {
        let backend = ScriptedBackend(scripts: ["warm": [7, 8]], promptSnapshotBackend: true)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 64)
        let scheduler = try await makeScheduler(descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 64),
                                                maxActiveRows: 1, maxPromptChunkTokens: 16, backend: backend,
                                                allocator: allocator)
        let stored = ContinuousBatchSerialConversationCache(
            layers: [KVCacheSimple()], recurrentCheckpoints: [], tokenCount: 36, promptSnapshot: true)
        let result = try await scheduler.submit(.init(
            id: "warm", conversationKey: "conv:warm", promptTokens: Array(1...60),
            maxOutputTokens: 2, temperature: 0.0, cachedPromptTokens: 36,
            promptSnapshotTokenCount: 56, promptSnapshotCache: stored
        ))
        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.outputTokens, [7, 8])
        XCTAssertEqual(result.cachedPromptTokens, 36)
        let installs = await backend.promptSnapshotInstalls()
        XCTAssertEqual(installs["warm"], [36])
        let inputs = await backend.prefillInputs()
        XCTAssertEqual(inputs.first?.committedKVTokenCount, 36)
        XCTAssertEqual(inputs.first?.promptTokens.first, 37)
        XCTAssertEqual(inputs.flatMap(\.promptTokens), Array(37...60))
        // The row snapshots again at its own, later boundary.
        let snapshots = await backend.promptSnapshots()
        XCTAssertEqual(snapshots["warm"], [56])
        let published = try XCTUnwrap(result.serialConversationCache)
        XCTAssertEqual(published.tokenCount, 56)
        XCTAssertFalse(published === stored)
        try await eventually { await allocator.freeBlockCount() == 64 }
    }

    /// SPEC-024-R005, Window A 2026-10-25: a cold keyed row ends a prefill
    /// chunk at every resume boundary (each earlier turn's snapshot), so past
    /// the snapshot it runs exactly the chunks of the row resumed there.
    /// Without the boundaries the cold row ran one chunk straight through the
    /// snapshot position, and its state there differed from the snapshot.
    func testColdRowSplitsAtResumeBoundariesLikeTheResumedRow() async throws {
        func chunkEnds(id: String, cached: Int, boundaries: [Int]) async throws -> [Int] {
            let backend = ScriptedBackend(scripts: [id: [7]], promptSnapshotBackend: true)
            let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 64)
            let scheduler = try await makeScheduler(descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 64),
                                                    maxActiveRows: 1, maxPromptChunkTokens: 64, backend: backend,
                                                    allocator: allocator)
            let stored = ContinuousBatchSerialConversationCache(
                layers: [KVCacheSimple()], recurrentCheckpoints: [], tokenCount: 36, promptSnapshot: true)
            let result = try await scheduler.submit(.init(
                id: id, conversationKey: "conv:\(id)", promptTokens: Array(1...60),
                maxOutputTokens: 1, temperature: 0.0, cachedPromptTokens: cached,
                promptSnapshotTokenCount: 56, promptSnapshotCache: cached > 0 ? stored : nil,
                promptResumeBoundaries: boundaries
            ))
            XCTAssertEqual(result.terminalStatus, .length, id)
            return await backend.prefillInputs().map { $0.promptTokenOffset + $0.promptTokens.count }
        }
        let resumed = try await chunkEnds(id: "warm", cached: 36, boundaries: [36, 56])
        let cold = try await chunkEnds(id: "cold", cached: 0, boundaries: [36, 56])
        XCTAssertEqual(resumed, [56, 60])
        XCTAssertEqual(cold, [36, 56, 60])
        XCTAssertEqual(cold.filter { $0 > 36 }, resumed)
        let unsplit = try await chunkEnds(id: "unsplit", cached: 0, boundaries: [])
        XCTAssertEqual(unsplit, [56, 60], "the plan before the fix ran through 36")
    }

    /// Boundary partitions do not spend another round-robin turn or decode
    /// window; one original group may extend the bounded turn budget.
    func testResumeBoundaryContinuesBeforeDecodeOrAnotherPromptRow() async throws {
        let (events, inputs) = try await boundaryContinuationEvents(boundaries: [2, 5, 9])
        let boundary = try XCTUnwrap(events.firstIndex(of: "prefill:cold:2"))
        XCTAssertEqual(events[boundary + 1], "prefill:cold:3",
                       "the next original chunk must run before a peer or decode window")
        XCTAssertEqual(events[boundary + 2], "prefill:cold:4",
                       "one original group may extend the turn beyond its remaining three tokens")
        XCTAssertEqual(events[boundary + 3], "decode:decoding",
                       "the turn must yield immediately after its one-group extension")
        let cold = inputs.filter { $0.requestID == "cold" }
        XCTAssertEqual(cold.map { $0.promptTokenOffset + $0.promptTokens.count }, [2, 5, 9, 12])
        XCTAssertEqual(cold.map(\.promptTokens.count), [2, 3, 4, 3],
                       "continuing a turn must never repartition the numerical chunks")
    }

    func testResumeBoundaryExtendsOnceRatherThanShrinkingTheFollowingChunkToFit() async throws {
        let (events, inputs) = try await boundaryContinuationEvents(boundaries: [2, 9])
        let boundary = try XCTUnwrap(events.firstIndex(of: "prefill:cold:2"))
        XCTAssertEqual(events[boundary + 1], "prefill:cold:7",
                       "run the unchanged seven-token chunk despite the six-token remainder")
        XCTAssertEqual(events[boundary + 2], "decode:decoding",
                       "the turn must yield immediately after its one-group extension")
        let cold = inputs.filter { $0.requestID == "cold" }
        XCTAssertEqual(cold.map(\.promptTokens.count), [2, 7, 3])
        XCTAssertEqual(cold.map(\.promptTokenOffset), [0, 2, 9])
    }

    func testResumeBoundaryKeepsDefaultSizedChunkInTheSameTurn() async throws {
        let (events, inputs) = try await boundaryContinuationEvents(
            boundaries: [2, 2_050], chunkTokens: 2_048, promptCount: 2_052, snapshotAt: 2_050)
        let boundary = try XCTUnwrap(events.firstIndex(of: "prefill:cold:2"))
        XCTAssertEqual(events[boundary + 1], "prefill:cold:2048",
                       "the two-token boundary must not buy another decode window at the production chunk size")
        XCTAssertEqual(events[boundary + 2], "decode:decoding",
                       "the 2050-token turn must yield before its final two tokens")
        let cold = inputs.filter { $0.requestID == "cold" }
        XCTAssertEqual(cold.map(\.promptTokens.count), [2, 2_048, 2])
        XCTAssertEqual(cold.map(\.promptTokenOffset), [0, 2, 2_050])
    }

    private func boundaryContinuationEvents(
        boundaries: [Int], chunkTokens: Int = 8, promptCount: Int = 12, snapshotAt: Int = 9
    ) async throws
        -> (events: [String], inputs: [ContinuousBatchPrefillInput]) {
        let backend = ScriptedBackend(
            scripts: ["decoding": Array(repeating: 10, count: 20), "cold": [7], "peer": [8]],
            promptSnapshotBackend: true)
        let blocks = max(16, (2 * promptCount + 3) / 4 + 16)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: blocks)
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: blocks),
            maxActiveRows: 3, maxPromptChunkTokens: chunkTokens,
            // This fixture checks forward order, not delivery backpressure.
            // Hold all 22 output tokens even if the sink worker is descheduled.
            tokenDeliveryBufferLimit: 64,
            maxPrefillRowsPerIteration: 3, maxPrefillTokensPerIteration: chunkTokens,
            prefillGrouping: .ungrouped, backend: backend, allocator: allocator)
        let installed = await scheduler.installLabBatchComposition(["decoding", "cold", "peer"])
        XCTAssertTrue(installed)
        let decoding = Task {
            try await scheduler.submit(.init(
                id: "decoding", conversationKey: "", promptTokens: [1], maxOutputTokens: 20))
        }
        let cold = Task {
            try await scheduler.submit(.init(
                id: "cold", conversationKey: "conv:cold", promptTokens: Array(1...promptCount),
                maxOutputTokens: 1, temperature: 0.0,
                promptSnapshotTokenCount: snapshotAt, promptResumeBoundaries: boundaries))
        }
        let peer = Task {
            try await scheduler.submit(.init(
                id: "peer", conversationKey: "", promptTokens: Array(1...chunkTokens), maxOutputTokens: 1))
        }
        let results = try await [decoding.value, cold.value, peer.value]
        XCTAssertTrue(results.allSatisfy { $0.terminalStatus == .length })
        return await (backend.events(), backend.prefillInputs())
    }

    /// A snapshot whose length is not the cached length is never admitted.
    func testPositiveCachedTurnWithAMismatchedSnapshotIsRefused() async throws {
        let backend = ScriptedBackend(scripts: ["bad": [7]], promptSnapshotBackend: true)
        let scheduler = try await makeScheduler(maxActiveRows: 1, maxPromptChunkTokens: 16, backend: backend)
        let stored = ContinuousBatchSerialConversationCache(
            layers: [KVCacheSimple()], recurrentCheckpoints: [], tokenCount: 30, promptSnapshot: true)
        do {
            _ = try await scheduler.submit(.init(
                id: "bad", conversationKey: "conv:bad", promptTokens: Array(1...60),
                maxOutputTokens: 1, temperature: 0.0, cachedPromptTokens: 36, promptSnapshotCache: stored
            ))
            XCTFail("a mismatched snapshot was admitted")
        } catch ContinuousBatchSchedulerError.unsupported(let code) {
            XCTAssertEqual(code, "continuous_batching_paged_kv_handoff_unavailable")
        }
        let installs = await backend.promptSnapshotInstalls()
        XCTAssertNil(installs["bad"])
    }

    /// A backend that cannot install the snapshot fails the row at admission
    /// and returns its table; nothing is prefilled.
    func testSnapshotInstallFailureFailsAdmissionAndReleasesTheTable() async throws {
        let backend = ScriptedBackend(scripts: ["nofit": [7]])
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 64)
        let scheduler = try await makeScheduler(descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 64),
                                                maxActiveRows: 1, maxPromptChunkTokens: 16, backend: backend,
                                                allocator: allocator)
        let stored = ContinuousBatchSerialConversationCache(
            layers: [KVCacheSimple()], recurrentCheckpoints: [], tokenCount: 36, promptSnapshot: true)
        let result = try await scheduler.submit(.init(
            id: "nofit", conversationKey: "conv:nofit", promptTokens: Array(1...60),
            maxOutputTokens: 1, temperature: 0.0, cachedPromptTokens: 36, promptSnapshotCache: stored
        ))
        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_admission_failed")
        let prefills = await backend.prefillCallCount()
        XCTAssertEqual(prefills, 0)
        try await eventually { await allocator.freeBlockCount() == 64 }
    }

    /// A snapshot-family row whose snapshot was not captured publishes no
    /// conversation cache rather than its decoded state.
    func testKeyedSnapshotRowWithoutASnapshotPublishesNothing() async throws {
        let backend = ScriptedBackend(scripts: ["nosnap": [7, 8]])
        let scheduler = try await makeScheduler(maxActiveRows: 1, maxPromptChunkTokens: 16, backend: backend)
        let result = try await scheduler.submit(.init(
            id: "nosnap", conversationKey: "conv:nosnap", promptTokens: Array(1...40),
            maxOutputTokens: 2, temperature: 0.0, promptSnapshotTokenCount: 36
        ))
        XCTAssertEqual(result.outputTokens, [7, 8])
        XCTAssertNil(result.retainedCache)
        XCTAssertNil(result.serialConversationCache)
    }

    /// SPEC-024-R005: a keyed GLM row under the cached-turns grant whose
    /// prompt is too short for a snapshot publishes nothing, where the same
    /// hybrid row without the flag would retain its decoded cache. Native and
    /// ordinary rows therefore commit the same (empty) outcome.
    func testSnapshotOnlyPublisherWithoutASnapshotRetainsNothing() async throws {
        for snapshotOnly in [false, true] {
            let bridge = HeadlessRetainedCacheBridge()
            let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 32)
            let backend = ScriptedBackend(scripts: ["short": [500, 7]], recurrentCheckpointBackend: true)
            let scheduler = try await makeScheduler(
                descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 32),
                maxActiveRows: 1,
                maxPromptChunkTokens: 8,
                backend: backend,
                allocator: allocator,
                contiguousCacheBridge: bridge
            )
            let result = try await scheduler.submit(.init(
                id: "short",
                conversationKey: "conv:short",
                promptTokens: Array(0..<40),
                maxOutputTokens: 2,
                stopTokenSequences: [[7]],
                modelStopTokenIDs: [7],
                temperature: 0.0,
                recurrentCheckpointPositions: [33, 38],
                modelHasRecurrentLayers: true,
                publishesPromptSnapshotOnly: snapshotOnly
            ))
            XCTAssertEqual(result.terminalStatus, .stop)
            if snapshotOnly {
                XCTAssertNil(result.retainedCache)
                XCTAssertNil(result.serialConversationCache)
            } else {
                XCTAssertNotNil(result.retainedCache)
            }
            if let retained = result.retainedCache {
                await scheduler.acknowledgeRetainedCacheDelivery(retained)
                await scheduler.discardRetainedCache(retained.retainedSequence, conversationKey: "conv:short")
            }
            try await eventually { await allocator.freeBlockCount() == 32 }
        }
    }

    func testZeroOutputHybridRowMaterializesTheFullPrefilledPrompt() async throws {
        let backend = ScriptedBackend(scripts: [:], recurrentCheckpointBackend: true)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxPromptChunkTokens: 4,
            backend: backend,
            allocator: allocator
        )

        let result = try await scheduler.submit(.init(
            id: "hybrid-zero-output",
            conversationKey: "conv:hybrid-zero-output",
            promptTokens: Array(1...12),
            maxOutputTokens: 0,
            temperature: 0.0,
            recurrentCheckpointPositions: [5, 12],
            modelHasRecurrentLayers: true
        ))

        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertTrue(result.generatedTokens.isEmpty)
        let serialCache = try XCTUnwrap(result.serialConversationCache)
        XCTAssertEqual(serialCache.tokenCount, 12)
        XCTAssertEqual(serialCache.recurrentCheckpoints.map(\.tokenCount), [5, 12])
        let materialized = await backend.serialMaterializations()
        XCTAssertEqual(materialized["hybrid-zero-output"], [12, 12])
        let decodeCalls = await backend.decodeCallCount()
        XCTAssertEqual(decodeCalls, 0)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    func testKeylessOrPositionlessHybridRowCapturesNothing() async throws {
        let backend = ScriptedBackend(
            scripts: ["keyless": [7], "positionless": [7]],
            recurrentCheckpointBackend: true
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxPromptChunkTokens: 4,
            backend: backend,
            allocator: allocator
        )

        let keyless = try await scheduler.submit(.init(
            id: "keyless",
            conversationKey: "",
            promptTokens: Array(1...12),
            maxOutputTokens: 1,
            temperature: 0.0,
            recurrentCheckpointPositions: [5, 9],
            modelHasRecurrentLayers: true
        ))
        let positionless = try await scheduler.submit(.init(
            id: "positionless",
            conversationKey: "conv:hybrid",
            promptTokens: Array(1...12),
            maxOutputTokens: 1,
            temperature: 0.0,
            modelHasRecurrentLayers: true
        ))

        let events = await backend.events().filter { !$0.hasPrefix("decode:") }
        XCTAssertEqual(events, [
            "prefill:keyless:4", "prefill:keyless:4", "prefill:keyless:4",
            "prefill:positionless:4", "prefill:positionless:4", "prefill:positionless:4",
        ])
        XCTAssertNil(keyless.serialConversationCache)
        XCTAssertNil(positionless.serialConversationCache)
        let materialized = await backend.serialMaterializations()
        XCTAssertTrue(materialized.isEmpty)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    func testCancelledHybridRowDeliversNoSerialCacheAndReleasesBlocks() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["hybrid": [7, 8, 9]],
            decodeGate: decodeGate,
            recurrentCheckpointBackend: true
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxPromptChunkTokens: 4,
            backend: backend,
            allocator: allocator
        )
        let task = Task {
            try await scheduler.submit(.init(
                id: "hybrid",
                conversationKey: "conv:hybrid",
                promptTokens: Array(1...12),
                maxOutputTokens: 3,
                temperature: 0.0,
                recurrentCheckpointPositions: [5, 9],
                modelHasRecurrentLayers: true
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        await scheduler.cancel(requestID: "hybrid")
        await decodeGate.open()

        let result = try await task.value
        XCTAssertEqual(result.terminalStatus, .cancelled)
        XCTAssertNil(result.serialConversationCache)
        let snapshots = await backend.recurrentSnapshots()
        XCTAssertEqual(snapshots["hybrid"], [5, 9])
        let materialized = await backend.serialMaterializations()
        XCTAssertTrue(materialized.isEmpty)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    // Codex M4 R1 (MEDIUM): a cancel that lands while the row is suspended in
    // `snapshotRecurrentState` must still cancel it, before it can materialize
    // a cache or join decode.
    func testCancelDuringRecurrentSnapshotCancelsWithoutMaterializing() async throws {
        let gate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["hybrid": [7, 8]],
            recurrentCheckpointBackend: true,
            snapshotGate: gate
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxPromptChunkTokens: 4,
            backend: backend,
            allocator: allocator
        )
        let task = Task {
            try await scheduler.submit(.init(
                id: "hybrid",
                conversationKey: "conv:hybrid",
                promptTokens: Array(1...12),
                maxOutputTokens: 0,
                temperature: 0.0,
                recurrentCheckpointPositions: [11],
                modelHasRecurrentLayers: true
            ))
        }
        try await eventually { await backend.recurrentSnapshots()["hybrid"] == [11] }
        await scheduler.cancel(requestID: "hybrid")
        await gate.open()

        let result = try await task.value
        XCTAssertEqual(result.terminalStatus, .cancelled)
        XCTAssertNil(result.serialConversationCache)
        let materialized = await backend.serialMaterializations()
        XCTAssertTrue(materialized.isEmpty)
        let decodeCalls = await backend.decodeCallCount()
        XCTAssertEqual(decodeCalls, 0)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    // Codex M4 R2 (MEDIUM): a cancel that lands while a finished row is
    // suspended in terminal materialization must win: the request finishes
    // cancelled and no conversation cache is published.
    func testCancelDuringTerminalMaterializeSuppressesTheCache() async throws {
        let gate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["hybrid": [7, 8]],
            recurrentCheckpointBackend: true,
            materializeGate: gate
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxPromptChunkTokens: 4,
            backend: backend,
            allocator: allocator
        )
        let task = Task {
            try await scheduler.submit(.init(
                id: "hybrid",
                conversationKey: "conv:hybrid",
                promptTokens: Array(1...12),
                maxOutputTokens: 0,
                temperature: 0.0,
                recurrentCheckpointPositions: [5],
                modelHasRecurrentLayers: true
            ))
        }
        try await eventually { await backend.serialMaterializations()["hybrid"] != nil }
        await scheduler.cancel(requestID: "hybrid")
        await gate.open()

        let result = try await task.value
        XCTAssertEqual(result.terminalStatus, .cancelled)
        XCTAssertNil(result.serialConversationCache)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    func testFailedHybridRowDeliversNoSerialCacheAndReleasesBlocks() async throws {
        let backend = ScriptedBackend(
            scripts: ["hybrid": [7, 8]],
            failDecodeCall: 1,
            recurrentCheckpointBackend: true
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxPromptChunkTokens: 4,
            backend: backend,
            allocator: allocator
        )

        let result = try await scheduler.submit(.init(
            id: "hybrid",
            conversationKey: "conv:hybrid",
            promptTokens: Array(1...12),
            maxOutputTokens: 2,
            temperature: 0.0,
            recurrentCheckpointPositions: [5, 9],
            modelHasRecurrentLayers: true
        ))

        XCTAssertEqual(result.terminalStatus, .batchFailed)
        XCTAssertNil(result.serialConversationCache)
        let materialized = await backend.serialMaterializations()
        XCTAssertTrue(materialized.isEmpty)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    func testPrefillBackendFailureFailsClosedWithReasonCodedTelemetry() async throws {
        let backend = ScriptedBackend(
            scripts: [:],
            prefillError: ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
        )
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)

        let result = try await scheduler.submit(.init(
            id: "prefill-fail",
            conversationKey: "",
            promptTokens: [1, 2, 3, 4],
            maxOutputTokens: 1,
            temperature: 0.0,
            topP: 1.0
        ))

        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_prefill_failed")
        let metrics = await scheduler.metrics()
        XCTAssertTrue(metrics.diagnostics.contains(.prefillFailed))
        let decodeCalls = await backend.decodeCallCount()
        XCTAssertEqual(decodeCalls, 0)
        XCTAssertEqual(
            ContinuousBatchingPolicy.prefillFailureTelemetryLine(
                ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
            ),
            "event=batching_prefill_failed action=fail_closed reason=continuous_batching_invalid_cache_layout\n"
        )
    }

    func testTerminalRetainFailureReleasesFreshHandleWithoutFailClosing() async throws {
        let bridge = PagedKVRuntimeContiguousCacheBridge()
        let allocator = try PagedKVBlockAllocator(
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            contiguousCacheBridge: bridge
        )
        let backend = ScriptedBackend(scripts: ["keyed": [7], "unkeyed": [8]])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: bridge
        )

        let keyedResult = try await scheduler.submit(.init(
            id: "keyed",
            conversationKey: "conversation-1",
            promptTokens: [1, 2],
            maxOutputTokens: 1,
            temperature: 0.0,
            topP: 1.0
        ))

        XCTAssertEqual(keyedResult.terminalStatus, .length)
        XCTAssertNil(keyedResult.retainedCache)
        let freeBlockCount = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlockCount, 16)

        let nextResult = try await scheduler.submit(.init(
            id: "unkeyed",
            conversationKey: "",
            promptTokens: [3],
            maxOutputTokens: 1,
            temperature: 0.0,
            topP: 1.0
        ))
        XCTAssertEqual(nextResult.terminalStatus, .length)
        XCTAssertEqual(nextResult.outputTokens, [8])
    }

    func testRetainedPagedKVHandoffResumesPrefillAtStickyLCP() async throws {
        let fixture = try await makeRetainedSchedulerFixture(cachedTokens: 34, promptCount: 40)

        let result = try await fixture.scheduler.submit(.init(
            id: "sticky-hit",
            conversationKey: "conversation-1",
            promptTokens: Array(0..<40),
            maxOutputTokens: 1,
            temperature: 0.0,
            topP: 1.0,
            cachedPromptTokens: 34,
            retainedPagedKVSequence: fixture.retained
        ))

        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.cachedPromptTokens, 34)
        XCTAssertNotNil(result.retainedCache)
        let retainedInstalls = await fixture.backend.retainedInstalls()
        let prefillCommitted = await fixture.backend.prefillCommittedCounts()
        let prefillTargets = await fixture.backend.prefillTargetCounts()
        let decodeCommitted = await fixture.backend.decodeCommittedCounts()
        XCTAssertEqual(retainedInstalls, ["sticky-hit": 34])
        XCTAssertEqual(prefillCommitted.first, ["sticky-hit": 34])
        XCTAssertEqual(prefillTargets.first, ["sticky-hit": 36])
        XCTAssertTrue(decodeCommitted.isEmpty)
        XCTAssertEqual(result.retainedCache?.retainedSequence.logicalTokenCount, 41)
        let terminalCommitTargets = await fixture.backend.terminalCommitTargets()
        XCTAssertEqual(terminalCommitTargets, ["sticky-hit": 41])
        if let retainedCache = result.retainedCache {
            await fixture.scheduler.cancelRetainedCacheDelivery(
                retainedCache,
                conversationKey: result.conversationKey
            )
        }
    }

    /// SPEC-038 AC-26 cached turns, hybrid. Turn N retains its paged KV with the
    /// checkpoints it reached. Turn N+1 resumes from the largest checkpoint C in
    /// the shared prefix: the reattach trims to C, the checkpoint reaches the
    /// backend install, prefill resumes at C, the result reports C as cached,
    /// and the row retains again with the carried scaffold checkpoint plus its
    /// own new one, so the conversation keeps chaining.
    func testHybridCachedTurnResumesFromRetainedCheckpointAndChains() async throws {
        let bridge = HeadlessRetainedCacheBridge()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 32)
        let backend = ScriptedBackend(
            scripts: ["turn-1": [500, 501], "turn-2": [700]],
            recurrentCheckpointBackend: true
        )
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 32),
            maxActiveRows: 1,
            maxPromptChunkTokens: 8,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: bridge
        )
        let conversationCache = makeConversationCacheForTest(
            config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900)
        )
        let key = "conv:hybrid"
        let firstPrompt = Array(0..<40)
        let firstLease = await conversationCache.begin(
            conversationKey: key,
            incomingTokens: firstPrompt.map(Int32.init),
            modelID: Self.modelID,
            kvBits: nil,
            allowRetainedPagedKVHandoff: true
        )
        XCTAssertEqual(firstLease?.cachedPromptTokens, 0)

        let first = try await scheduler.submit(.init(
            id: "turn-1",
            conversationKey: key,
            promptTokens: firstPrompt,
            maxOutputTokens: 2,
            temperature: 0.0,
            recurrentCheckpointPositions: [33, 38],
            modelHasRecurrentLayers: true
        ))

        XCTAssertEqual(first.terminalStatus, .length)
        let firstRetained = try XCTUnwrap(first.retainedCache, "a keyed hybrid row retains its paged KV")
        XCTAssertNil(first.serialConversationCache, "retention replaces the serial-format materialize")
        XCTAssertEqual(firstRetained.recurrentCheckpoints.map(\.tokenCount), [33, 38, 42])
        XCTAssertTrue(ModelRuntime.retainedCacheIsCommittable(
            firstRetained,
            modelHasRecurrentLayers: true,
            canonicalTokenCount: 42
        ))
        await conversationCache.commit(
            firstLease!,
            cache: ConversationCacheLayers(
                firstRetained.layers,
                retainedPagedKVSequence: firstRetained.retainedSequence,
                discardRetainedPagedKVSequence: { retained, key in
                    await scheduler.discardRetainedCache(retained, conversationKey: key)
                },
                recurrentCheckpoints: firstRetained.recurrentCheckpoints
            ),
            fullTokens: (firstPrompt + first.generatedTokens).map(Int32.init)
        )
        await scheduler.acknowledgeRetainedCacheDelivery(firstRetained)

        let secondPrompt = firstPrompt + first.generatedTokens + Array(600..<606)
        let begun = await conversationCache.begin(
            conversationKey: key,
            incomingTokens: secondPrompt.map(Int32.init),
            modelID: Self.modelID,
            kvBits: nil,
            allowRetainedPagedKVHandoff: true
        )
        let lease = try XCTUnwrap(begun)
        XCTAssertEqual(lease.cachedPromptTokens, 42, "largest checkpoint within the 42-token shared prefix")
        XCTAssertEqual(lease.recurrentCheckpoint?.tokenCount, 42)
        XCTAssertFalse(ModelRuntime.canaryShouldSerialRouteCachedHitMissingRetainedHandoff(
            mode: .canary,
            cachedPromptTokens: lease.cachedPromptTokens,
            hasRetainedPagedKVHandoff: ModelRuntime.leaseHasUsableRetainedHandoff(lease, modelHasRecurrentLayers: true),
            cachedTurnsEnabled: true,
            cachedTurnsAccepted: true
        ))

        let second = try await scheduler.submit(.init(
            id: "turn-2",
            conversationKey: key,
            promptTokens: secondPrompt,
            maxOutputTokens: 1,
            temperature: 0.0,
            cachedPromptTokens: lease.cachedPromptTokens,
            retainedPagedKVSequence: lease.reusableCache?.retainedPagedKVSequence,
            recurrentCheckpointPositions: [33, 44],
            modelHasRecurrentLayers: true,
            retainedRecurrentCheckpoints: ModelRuntime.retainedRecurrentCheckpoints(for: lease)
        ))

        XCTAssertEqual(second.terminalStatus, .length)
        XCTAssertEqual(second.cachedPromptTokens, 42, "billing sees C, the serial checkpoint-hit value")
        let installs = await backend.retainedInstalls()
        let checkpointInstalls = await backend.retainedCheckpointInstalls()
        XCTAssertEqual(installs["turn-2"], 42, "the reattach trimmed the retained KV to exactly C")
        XCTAssertEqual(checkpointInstalls["turn-2"], 42, "the checkpoint reached the backend install")
        let committed = await backend.prefillCommittedCounts()
        XCTAssertEqual(committed.first(where: { $0["turn-2"] != nil })?["turn-2"], 42, "prefill resumes at C")
        let snapshots = await backend.recurrentSnapshots()
        XCTAssertEqual(snapshots["turn-2"], [44, 49], "the new prompt checkpoint and reply-end checkpoint are snapshotted")
        let secondRetained = try XCTUnwrap(second.retainedCache)
        XCTAssertEqual(
            secondRetained.recurrentCheckpoints.map(\.tokenCount),
            [33, 44, 49],
            "the scaffold checkpoint carries forward and the row adds prompt plus reply-end checkpoints"
        )
        await conversationCache.commit(
            lease,
            cache: ConversationCacheLayers(
                secondRetained.layers,
                retainedPagedKVSequence: secondRetained.retainedSequence,
                discardRetainedPagedKVSequence: { retained, key in
                    await scheduler.discardRetainedCache(retained, conversationKey: key)
                },
                recurrentCheckpoints: secondRetained.recurrentCheckpoints
            ),
            fullTokens: (secondPrompt + second.generatedTokens).map(Int32.init)
        )
        await scheduler.acknowledgeRetainedCacheDelivery(secondRetained)
        _ = await conversationCache.purgeHot(conversationKey: key)
        try await eventually { await allocator.freeBlockCount() == 32 }
    }

    func testHybridCachedTurnReusesSoleReplyEndCheckpoint() async throws {
        let bridge = HeadlessRetainedCacheBridge()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 32)
        let backend = ScriptedBackend(
            scripts: ["turn-1": [500, 501]],
            recurrentCheckpointBackend: true
        )
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 32),
            maxActiveRows: 1,
            maxPromptChunkTokens: 8,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: bridge
        )
        let conversationCache = makeConversationCacheForTest(
            config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900)
        )
        let key = "conv:hybrid-sole-reply-end"
        let firstPrompt = Array(0..<40)
        let begunFirst = await conversationCache.begin(
            conversationKey: key,
            incomingTokens: firstPrompt.map(Int32.init),
            modelID: Self.modelID,
            kvBits: nil,
            allowRetainedPagedKVHandoff: true
        )
        let firstLease = try XCTUnwrap(begunFirst)

        let first = try await scheduler.submit(.init(
            id: "turn-1",
            conversationKey: key,
            promptTokens: firstPrompt,
            maxOutputTokens: 2,
            temperature: 0.0,
            modelHasRecurrentLayers: true
        ))

        let retained = try XCTUnwrap(first.retainedCache)
        XCTAssertEqual(retained.recurrentCheckpoints.map(\.tokenCount), [42])
        XCTAssertTrue(ModelRuntime.retainedCacheIsCommittable(
            retained,
            modelHasRecurrentLayers: true,
            canonicalTokenCount: 42
        ))
        let snapshots = await backend.recurrentSnapshots()
        XCTAssertEqual(snapshots["turn-1"], [42])
        await conversationCache.commit(
            firstLease,
            cache: ConversationCacheLayers(
                retained.layers,
                retainedPagedKVSequence: retained.retainedSequence,
                discardRetainedPagedKVSequence: { retained, key in
                    await scheduler.discardRetainedCache(retained, conversationKey: key)
                },
                recurrentCheckpoints: retained.recurrentCheckpoints
            ),
            fullTokens: (firstPrompt + first.generatedTokens).map(Int32.init)
        )
        await scheduler.acknowledgeRetainedCacheDelivery(retained)

        let secondPrompt = firstPrompt + first.generatedTokens + [900]
        let begunSecond = await conversationCache.begin(
            conversationKey: key,
            incomingTokens: secondPrompt.map(Int32.init),
            modelID: Self.modelID,
            kvBits: nil,
            allowRetainedPagedKVHandoff: true
        )
        let lease = try XCTUnwrap(begunSecond)
        XCTAssertEqual(lease.cachedPromptTokens, 42)
        XCTAssertEqual(lease.recurrentCheckpoint?.tokenCount, 42)
        await conversationCache.abort(lease)
        try await eventually { await allocator.freeBlockCount() == 32 }
    }

    /// SPEC-038 AC-26 cached turns, non-hybrid: with the flag on, a retained
    /// lease is admitted instead of serial-routed and prefill resumes at the
    /// LCP; with the flag off the same lease still serial-routes.
    func testNonHybridCachedTurnIsAdmittedOnlyWithFlagAndResumesAtLCP() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let backend = ScriptedBackend(scripts: ["turn-1": [500], "turn-2": [700]])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxPromptChunkTokens: 8,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: HeadlessRetainedCacheBridge()
        )
        let conversationCache = makeConversationCacheForTest(
            config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900)
        )
        let key = "conv:dense"
        let firstPrompt = Array(0..<36)
        let firstLease = await conversationCache.begin(
            conversationKey: key, incomingTokens: firstPrompt.map(Int32.init), modelID: Self.modelID, kvBits: nil,
            allowRetainedPagedKVHandoff: true)
        let first = try await scheduler.submit(.init(
            id: "turn-1", conversationKey: key, promptTokens: firstPrompt, maxOutputTokens: 1, temperature: 0.0))
        let firstRetained = try XCTUnwrap(first.retainedCache)
        XCTAssertTrue(firstRetained.recurrentCheckpoints.isEmpty)
        await conversationCache.commit(
            firstLease!,
            cache: ConversationCacheLayers(
                firstRetained.layers,
                retainedPagedKVSequence: firstRetained.retainedSequence,
                discardRetainedPagedKVSequence: { retained, key in
                    await scheduler.discardRetainedCache(retained, conversationKey: key)
                }
            ),
            fullTokens: (firstPrompt + first.generatedTokens).map(Int32.init)
        )
        await scheduler.acknowledgeRetainedCacheDelivery(firstRetained)

        let secondPrompt = firstPrompt + first.generatedTokens + [900, 901, 902]
        let begun = await conversationCache.begin(
            conversationKey: key, incomingTokens: secondPrompt.map(Int32.init), modelID: Self.modelID, kvBits: nil,
            allowRetainedPagedKVHandoff: true)
        let lease = try XCTUnwrap(begun)
        XCTAssertEqual(lease.cachedPromptTokens, 37)
        XCTAssertNil(lease.recurrentCheckpoint)
        let usable = ModelRuntime.leaseHasUsableRetainedHandoff(lease, modelHasRecurrentLayers: false)
        XCTAssertTrue(ModelRuntime.canaryShouldSerialRouteCachedHitMissingRetainedHandoff(
            mode: .canary, cachedPromptTokens: lease.cachedPromptTokens, hasRetainedPagedKVHandoff: usable,
            cachedTurnsEnabled: false))
        XCTAssertFalse(ModelRuntime.canaryShouldSerialRouteCachedHitMissingRetainedHandoff(
            mode: .canary, cachedPromptTokens: lease.cachedPromptTokens, hasRetainedPagedKVHandoff: usable,
            cachedTurnsEnabled: true, cachedTurnsAccepted: true))
        XCTAssertTrue(ModelRuntime.retainedRecurrentCheckpoints(for: lease).isEmpty)

        let second = try await scheduler.submit(.init(
            id: "turn-2",
            conversationKey: key,
            promptTokens: secondPrompt,
            maxOutputTokens: 1,
            temperature: 0.0,
            cachedPromptTokens: lease.cachedPromptTokens,
            retainedPagedKVSequence: lease.reusableCache?.retainedPagedKVSequence,
            retainedRecurrentCheckpoints: ModelRuntime.retainedRecurrentCheckpoints(for: lease)
        ))

        XCTAssertEqual(second.terminalStatus, .length)
        XCTAssertEqual(second.cachedPromptTokens, 37)
        let installs = await backend.retainedInstalls()
        XCTAssertEqual(installs["turn-2"], 37)
        let committed = await backend.prefillCommittedCounts()
        XCTAssertEqual(committed.first(where: { $0["turn-2"] != nil })?["turn-2"], 37, "prefill resumes at the LCP")
        if let retained = second.retainedCache {
            await scheduler.cancelRetainedCacheDelivery(retained, conversationKey: second.conversationKey)
        }
        await conversationCache.abort(lease)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    /// A hybrid handoff must never install a zero recurrent state: without a
    /// checkpoint at exactly the cached length, admission fails closed and the
    /// retained owner is released.
    func testHybridRetainedHandoffWithoutCheckpointAtCachedLengthFailsClosed() async throws {
        let cases: [(id: String, checkpoints: [RecurrentStateCheckpoint])] = [
            ("wrong-length", [RecurrentStateCheckpoint(tokenCount: 3, states: [1: []])]),
            ("missing", []),
        ]
        for testCase in cases {
            let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
            let retained = try await makeRetainedSequence(allocator: allocator, conversationKey: "conv:hybrid")
            let backend = ScriptedBackend(scripts: [testCase.id: [7]], recurrentCheckpointBackend: true)
            let scheduler = try await makeScheduler(
                maxActiveRows: 1,
                backend: backend,
                allocator: allocator,
                contiguousCacheBridge: HeadlessRetainedCacheBridge()
            )

            let result = try await scheduler.submit(.init(
                id: testCase.id,
                conversationKey: "conv:hybrid",
                promptTokens: Array(0..<8),
                maxOutputTokens: 1,
                temperature: 0.0,
                cachedPromptTokens: 6,
                retainedPagedKVSequence: retained,
                modelHasRecurrentLayers: true,
                retainedRecurrentCheckpoints: testCase.checkpoints
            ))

            XCTAssertEqual(result.terminalStatus, .requestFailed, testCase.id)
            XCTAssertEqual(result.errorCode, "continuous_batching_admission_failed", testCase.id)
            let prefillCalls = await backend.prefillCallCount()
            XCTAssertEqual(prefillCalls, 0, testCase.id)
            let checkpointInstalls = await backend.retainedCheckpointInstalls()
            XCTAssertTrue(checkpointInstalls.isEmpty, testCase.id)
            try await assertRetainedDiscarded(retained, allocator: allocator, expectedFreeBlockCount: 16)
        }
    }

    /// A cancel recorded while a hybrid row is suspended in the retained
    /// install (the last admission await after the reattach) wins: the row never
    /// prefills and its reattached blocks are released.
    func testCancelDuringHybridRetainedInstallReleasesTheRow() async throws {
        let gate = AsyncGate()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let retained = try await makeRetainedSequence(allocator: allocator, conversationKey: "conv:hybrid")
        let backend = ScriptedBackend(
            scripts: ["sticky": [7]],
            retainedInstallGates: ["sticky": gate],
            recurrentCheckpointBackend: true
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: HeadlessRetainedCacheBridge()
        )
        let task = Task {
            try await scheduler.submit(.init(
                id: "sticky",
                conversationKey: "conv:hybrid",
                promptTokens: Array(0..<8),
                maxOutputTokens: 1,
                temperature: 0.0,
                cachedPromptTokens: 6,
                retainedPagedKVSequence: retained,
                modelHasRecurrentLayers: true,
                retainedRecurrentCheckpoints: [RecurrentStateCheckpoint(tokenCount: 6, states: [1: []])]
            ))
        }
        try await eventually { await backend.retainedInstallAttempts()["sticky"] == 1 }
        await scheduler.cancel(requestID: "sticky")
        await gate.open()

        let result = try await task.value
        XCTAssertEqual(result.terminalStatus, .cancelled)
        XCTAssertNil(result.retainedCache)
        let prefillCalls = await backend.prefillCallCount()
        XCTAssertEqual(prefillCalls, 0)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    // Codex M4 step 2 R2 (MEDIUM): a cancel recorded during a retained install
    // that then FAILS must still report `cancelled`, not `requestFailed`. Every
    // pre-admission completion goes through `finishQueued`, which now lets a
    // recorded cancel win.
    func testCancelDuringFailingRetainedInstallReportsCancelled() async throws {
        let gate = AsyncGate()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let retained = try await makeRetainedSequence(allocator: allocator, conversationKey: "conv:hybrid")
        let backend = ScriptedBackend(
            scripts: ["sticky": [7]],
            retainedInstallGates: ["sticky": gate],
            retainedInstallErrors: [
                "sticky": ContinuousBatchSchedulerError.unsupported("continuous_batching_retained_hybrid_cache_unavailable") as any Error,
            ],
            recurrentCheckpointBackend: true
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: HeadlessRetainedCacheBridge()
        )
        let task = Task {
            try await scheduler.submit(.init(
                id: "sticky",
                conversationKey: "conv:hybrid",
                promptTokens: Array(0..<8),
                maxOutputTokens: 1,
                temperature: 0.0,
                cachedPromptTokens: 6,
                retainedPagedKVSequence: retained,
                modelHasRecurrentLayers: true,
                retainedRecurrentCheckpoints: [RecurrentStateCheckpoint(tokenCount: 6, states: [1: []])]
            ))
        }
        try await eventually { await backend.retainedInstallAttempts()["sticky"] == 1 }
        await scheduler.cancel(requestID: "sticky")
        await gate.open()

        let result = try await task.value
        XCTAssertEqual(result.terminalStatus, .cancelled)
        XCTAssertEqual(result.errorCode, "request_cancelled")
        let prefillCalls = await backend.prefillCallCount()
        XCTAssertEqual(prefillCalls, 0)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    func testRetainedReattachExpandsMaxLogicalTokensForContinuation() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let handle = try await allocator.allocate(
            conversationKey: "conversation-1",
            initialCapacityTokens: 34,
            maxLogicalTokens: 34,
            initialTokens: 34
        )
        let retained = try await allocator.retain(handle)

        let reattached = try await allocator.reattach(
            retained,
            conversationKey: "conversation-1",
            trimToLogicalTokens: 34,
            maxLogicalTokens: 48
        )
        _ = try await allocator.extend(reattached, by: 7)
        let binding = try await allocator.binding(for: reattached)

        XCTAssertEqual(binding.currentTable.logicalTokenCount, 41)
        XCTAssertEqual(binding.maxLogicalTokens, 48)
        try await allocator.release(reattached)
    }

    func testCrossConversationRetainedHandoffFailureDiscardsOwner() async throws {
        let bridge = PagedKVRuntimeContiguousCacheBridge()
        let allocator = try PagedKVBlockAllocator(
            blockSizeTokens: 4,
            maxPhysicalBlocks: 16,
            contiguousCacheBridge: bridge
        )
        let handle = try await allocator.allocate(
            conversationKey: "conversation-a",
            initialCapacityTokens: 8,
            maxLogicalTokens: 8,
            initialTokens: 6
        )
        let retained = try await allocator.retain(handle)
        let backend = ScriptedBackend(scripts: [:])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: bridge
        )

        let result = try await scheduler.submit(.init(
            id: "cross-key",
            conversationKey: "conversation-b",
            promptTokens: Array(0..<8),
            maxOutputTokens: 1,
            temperature: 0.0,
            topP: 1.0,
            cachedPromptTokens: 6,
            retainedPagedKVSequence: retained
        ))

        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_admission_failed")
        do {
            _ = try await allocator.reattach(retained, conversationKey: "conversation-a")
            XCTFail("retained sequence should have been discarded after cross-key admission failure")
        } catch PagedKVAllocatorError.unknownHandle {
        } catch {
            XCTFail("unexpected retained sequence error: \(error)")
        }
        let freeBlockCount = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlockCount, 16)
    }

    func testInvalidCachedRangeDiscardsSuppliedRetainedOwner() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let retained = try await makeRetainedSequence(allocator: allocator)
        let backend = ScriptedBackend(scripts: [:])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            backend: backend,
            allocator: allocator
        )

        do {
            _ = try await scheduler.submit(.init(
                id: "invalid-cached-range",
                conversationKey: "conversation-1",
                promptTokens: Array(0..<5),
                maxOutputTokens: 1,
                cachedPromptTokens: 6,
                retainedPagedKVSequence: retained
            ))
            XCTFail("expected invalid cached-token range rejection")
        } catch ContinuousBatchSchedulerError.requestFailed(let reason) {
            XCTAssertEqual(reason, "continuous_batching_invalid_cached_prompt_tokens")
        }

        try await assertRetainedDiscarded(retained, allocator: allocator, expectedFreeBlockCount: 16)
    }

    func testFullPromptCachedRangeDiscardsSuppliedRetainedOwner() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let retained = try await makeRetainedSequence(
            allocator: allocator,
            initialCapacityTokens: 8,
            maxLogicalTokens: 8,
            initialTokens: 5
        )
        let backend = ScriptedBackend(scripts: [:])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            backend: backend,
            allocator: allocator
        )

        do {
            _ = try await scheduler.submit(.init(
                id: "full-prompt-cached-range",
                conversationKey: "conversation-1",
                promptTokens: Array(0..<5),
                maxOutputTokens: 1,
                cachedPromptTokens: 5,
                retainedPagedKVSequence: retained
            ))
            XCTFail("expected full-prompt cached-token range rejection")
        } catch ContinuousBatchSchedulerError.requestFailed(let reason) {
            XCTAssertEqual(reason, "continuous_batching_invalid_cached_prompt_tokens")
        }

        try await assertRetainedDiscarded(retained, allocator: allocator, expectedFreeBlockCount: 16)
    }

    func testTwoRetainedConversationKeysShareDecodeBatchWithoutCrossAttribution() async throws {
        let decodeGate = AsyncGate()
        let bridge = HeadlessRetainedCacheBridge()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let retainedA = try await makeRetainedSequence(
            allocator: allocator,
            conversationKey: "conversation-a",
            initialCapacityTokens: 8,
            maxLogicalTokens: 8,
            initialTokens: 3
        )
        let retainedB = try await makeRetainedSequence(
            allocator: allocator,
            conversationKey: "conversation-b",
            initialCapacityTokens: 8,
            maxLogicalTokens: 8,
            initialTokens: 3
        )
        let backend = ScriptedBackend(
            scripts: ["sticky-a": [10, 11, 12], "sticky-b": [20, 21]],
            decodeGate: decodeGate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            maxPromptChunkTokens: 4,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: bridge
        )

        let first = Task {
            try await scheduler.submit(.init(
                id: "sticky-a",
                conversationKey: "conversation-a",
                promptTokens: Array(0..<5),
                maxOutputTokens: 3,
                samplerSeed: 101,
                temperature: 0.0,
                topP: 1.0,
                cachedPromptTokens: 3,
                retainedPagedKVSequence: retainedA
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        let second = Task {
            try await scheduler.submit(.init(
                id: "sticky-b",
                conversationKey: "conversation-b",
                promptTokens: Array(10..<15),
                maxOutputTokens: 2,
                samplerSeed: 202,
                temperature: 0.0,
                topP: 1.0,
                cachedPromptTokens: 3,
                retainedPagedKVSequence: retainedB
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let firstResult = try await first.value
        let secondResult = try await second.value

        XCTAssertEqual(firstResult.conversationKey, "conversation-a")
        XCTAssertEqual(secondResult.conversationKey, "conversation-b")
        XCTAssertEqual(firstResult.cachedPromptTokens, 3)
        XCTAssertEqual(secondResult.cachedPromptTokens, 3)
        XCTAssertEqual(firstResult.outputTokens, [10, 11, 12])
        XCTAssertEqual(secondResult.outputTokens, [20, 21])
        XCTAssertEqual(firstResult.settlementDisposition, .eligibleOwner)
        XCTAssertEqual(secondResult.settlementDisposition, .eligibleOwner)

        let retainedInstalls = await backend.retainedInstalls()
        XCTAssertEqual(retainedInstalls, ["sticky-a": 3, "sticky-b": 3])
        let decodeBatches = await backend.decodeBatches()
        guard let sharedBatchIndex = decodeBatches.firstIndex(of: ["sticky-a", "sticky-b"]) else {
            return XCTFail("expected retained sticky rows to share one decode batch; saw \(decodeBatches)")
        }
        let currentTokens = await backend.currentTokensByDecodeBatch()
        let committedCounts = await backend.decodeCommittedCounts()
        let targetCounts = await backend.decodeTargetCounts()
        XCTAssertEqual(currentTokens[sharedBatchIndex], ["sticky-a": 11, "sticky-b": 20])
        XCTAssertEqual(committedCounts[sharedBatchIndex], ["sticky-a": 6, "sticky-b": 5])
        XCTAssertEqual(targetCounts[sharedBatchIndex], ["sticky-a": 7, "sticky-b": 6])
        let samplerSeeds = await backend.observedSamplerSeeds()
        let terminalCommitTargets = await backend.terminalCommitTargets()
        XCTAssertEqual(samplerSeeds, ["sticky-a": [101, 101], "sticky-b": [202]])
        XCTAssertEqual(terminalCommitTargets, ["sticky-a": 8, "sticky-b": 7])

        if let retainedCache = firstResult.retainedCache {
            await scheduler.cancelRetainedCacheDelivery(
                retainedCache,
                conversationKey: firstResult.conversationKey
            )
        }
        if let retainedCache = secondResult.retainedCache {
            await scheduler.cancelRetainedCacheDelivery(
                retainedCache,
                conversationKey: secondResult.conversationKey
            )
        }
    }

    func testDeliveredRetainedCacheCanBeReclaimedAfterCallerCancellationRace() async throws {
        let bridge = HeadlessRetainedCacheBridge()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let originalRetained = try await makeRetainedSequence(
            allocator: allocator,
            conversationKey: "conversation-1",
            initialCapacityTokens: 8,
            maxLogicalTokens: 8,
            initialTokens: 6
        )
        let backend = ScriptedBackend(scripts: ["sticky-cancel-race": [777]])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxPromptChunkTokens: 4,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: bridge
        )
        let freeBeforeSubmit = await allocator.freeBlockCount()

        let result = try await scheduler.submit(.init(
            id: "sticky-cancel-race",
            conversationKey: "conversation-1",
            promptTokens: Array(0..<8),
            maxOutputTokens: 1,
            cachedPromptTokens: 6,
            retainedPagedKVSequence: originalRetained
        ))

        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.settlementDisposition, .eligibleOwner)
        guard let retainedCache = result.retainedCache else {
            return XCTFail("expected terminal retained cache delivery")
        }
        XCTAssertNotNil(retainedCache.deliveryID)
        let freeAfterSubmit = await allocator.freeBlockCount()
        XCTAssertLessThan(freeAfterSubmit, freeBeforeSubmit)

        await scheduler.cancelRetainedCacheDelivery(retainedCache, conversationKey: result.conversationKey)
        try await eventually {
            await allocator.freeBlockCount() == 16
        }
        do {
            _ = try await allocator.reattach(
                retainedCache.retainedSequence,
                conversationKey: result.conversationKey
            )
            XCTFail("cancelled delivered retained cache should be reclaimed")
        } catch PagedKVAllocatorError.unknownHandle {
        } catch {
            throw error
        }
    }

    func testMissingContiguousBridgeAdmissionFailureDiscardsSuppliedRetainedOwner() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let retained = try await makeRetainedSequence(allocator: allocator)
        let backend = ScriptedBackend(scripts: [:])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            backend: backend,
            allocator: allocator
        )

        let result = try await scheduler.submit(.init(
            id: "missing-bridge",
            conversationKey: "conversation-1",
            promptTokens: Array(0..<8),
            maxOutputTokens: 1,
            cachedPromptTokens: 6,
            retainedPagedKVSequence: retained
        ))

        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_admission_failed")
        try await assertRetainedDiscarded(retained, allocator: allocator, expectedFreeBlockCount: 16)
    }

    func testTerminalReplayDiscardsSuppliedRetainedOwner() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let backend = ScriptedBackend(scripts: ["owner": [7]])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            backend: backend,
            allocator: allocator
        )
        let original = try await scheduler.submit(.init(
            id: "owner",
            conversationKey: "conversation-1",
            promptTokens: [1],
            maxOutputTokens: 1
        ))
        XCTAssertEqual(original.terminalStatus, .length)

        let retained = try await makeRetainedSequence(allocator: allocator)
        let replay = try await scheduler.submit(.init(
            id: "owner",
            conversationKey: "conversation-1",
            promptTokens: [1],
            maxOutputTokens: 1,
            retainedPagedKVSequence: retained
        ))

        XCTAssertEqual(replay.settlementDisposition, .nonSettlingReplay)
        XCTAssertNil(replay.retainedCache)
        try await scheduler.awaitRequestRetirement(requestID: "owner")
        let freeAfterReplayRetirement = await allocator.freeBlockCount()
        XCTAssertEqual(freeAfterReplayRetirement, 16)
        try await assertRetainedDiscarded(retained, allocator: allocator, expectedFreeBlockCount: 16)
    }

    func testPositiveCachedTerminalReplayDiscardsSuppliedRetainedOwner() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let bridge = HeadlessRetainedCacheBridge()
        let originalRetained = try await makeRetainedSequence(
            allocator: allocator,
            initialCapacityTokens: 8,
            maxLogicalTokens: 8,
            initialTokens: 6
        )
        let backend = ScriptedBackend(scripts: ["owner-positive": [7]])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: bridge
        )
        let original = try await scheduler.submit(.init(
            id: "owner-positive",
            conversationKey: "conversation-1",
            promptTokens: Array(0..<8),
            maxOutputTokens: 1,
            cachedPromptTokens: 6,
            retainedPagedKVSequence: originalRetained
        ))
        XCTAssertEqual(original.terminalStatus, .length)
        XCTAssertEqual(original.cachedPromptTokens, 6)
        XCTAssertEqual(original.retainedCache?.retainedSequence.logicalTokenCount, 9)

        let retained = try await makeRetainedSequence(allocator: allocator)
        let replay = try await scheduler.submit(.init(
            id: "owner-positive",
            conversationKey: "conversation-1",
            promptTokens: Array(0..<8),
            maxOutputTokens: 1,
            cachedPromptTokens: 6,
            retainedPagedKVSequence: retained
        ))

        XCTAssertEqual(replay.settlementDisposition, .nonSettlingReplay)
        XCTAssertEqual(replay.cachedPromptTokens, 6)
        XCTAssertNil(replay.retainedCache)
        try await assertRetainedDiscarded(retained, allocator: allocator, expectedFreeBlockCount: 13)
        if let retainedCache = original.retainedCache {
            await scheduler.cancelRetainedCacheDelivery(
                retainedCache,
                conversationKey: original.conversationKey
            )
        }
    }

    func testQueuedCancellationDiscardsSuppliedRetainedOwner() async throws {
        let gate = AsyncGate()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let backend = ScriptedBackend(scripts: ["active": [7]], prefillGate: gate)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            queueLimit: 1,
            backend: backend,
            allocator: allocator
        )

        let active = Task {
            try await scheduler.submit(.init(
                id: "active",
                conversationKey: "",
                promptTokens: [1, 2],
                maxOutputTokens: 1
            ))
        }
        try await eventually { await backend.prefillCallCount() == 1 }

        let retained = try await makeRetainedSequence(allocator: allocator)
        let queued = Task {
            try await scheduler.submit(.init(
                id: "queued-retained",
                conversationKey: "conversation-1",
                promptTokens: Array(0..<8),
                maxOutputTokens: 1,
                cachedPromptTokens: 6,
                retainedPagedKVSequence: retained
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await scheduler.cancel(requestID: "queued-retained")
        await gate.open()

        let queuedResult = try await queued.value
        XCTAssertEqual(queuedResult.terminalStatus, .cancelled)
        _ = try await active.value
        try await assertRetainedDiscarded(retained, allocator: allocator, expectedFreeBlockCount: 16)
    }

    func testTimedOutTerminalDeliveryDiscardsRetainedPagedKVOwner() async throws {
        let sinkGate = AsyncGate()
        let fixture = try await makeRetainedSchedulerFixture(
            cachedTokens: 34,
            promptCount: 40,
            tokenDeliveryTimeoutNanoseconds: 20_000_000
        )

        let timedOut = Task {
            try await fixture.scheduler.submit(.init(
                id: "sticky-hit",
                conversationKey: "conversation-1",
                promptTokens: Array(0..<40),
                maxOutputTokens: 1,
                temperature: 0.0,
                topP: 1.0,
                cachedPromptTokens: 34,
                retainedPagedKVSequence: fixture.retained
            ), tokenSink: { _ in
                await sinkGate.wait()
            })
        }

        let result = try await timedOut.value
        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_stream_delivery_timed_out")
        XCTAssertNil(result.retainedCache)
        try await fixture.scheduler.awaitRequestRetirement(requestID: "sticky-hit")
        let freeAfterDeliveryRetirement = await fixture.allocator.freeBlockCount()
        XCTAssertEqual(freeAfterDeliveryRetirement, 32)
        await sinkGate.open()
    }

    func testConversationCacheRetainedPagedKVHitLeavesTrimToSchedulerHandoff() async throws {
        let fixture = try await makeRetainedSchedulerFixture(
            cachedTokens: 34,
            promptCount: 40,
            retainedTokenCount: 40
        )
        let conversationCache = makeConversationCacheForTest(
            config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900)
        )
        let seedTokens = Array(0..<40).map(Int32.init)
        let seed = await conversationCache.begin(
            conversationKey: "conversation-1",
            incomingTokens: seedTokens,
            modelID: Self.modelID,
            kvBits: nil
        )
        await conversationCache.commit(
            seed!,
            cache: ConversationCacheLayers(
                [fixture.pagedCache],
                retainedPagedKVSequence: fixture.retained,
                discardRetainedPagedKVSequence: { retained, key in
                    await fixture.scheduler.discardRetainedCache(retained, conversationKey: key)
                }
            ),
            fullTokens: seedTokens
        )

        let incomingTokens = Array(0..<34).map(Int32.init) + Array(100..<106).map(Int32.init)
        let lease = await conversationCache.begin(
            conversationKey: "conversation-1",
            incomingTokens: incomingTokens,
            modelID: Self.modelID,
            kvBits: nil,
            allowRetainedPagedKVHandoff: true
        )

        XCTAssertEqual(lease?.cachedPromptTokens, 34)
        XCTAssertEqual(lease?.trimBy, 6)
        XCTAssertEqual(fixture.pagedCache.offset, 40)

        let result = try await fixture.scheduler.submit(.init(
            id: "sticky-hit",
            conversationKey: "conversation-1",
            promptTokens: Array(0..<34) + Array(100..<106),
            maxOutputTokens: 1,
            temperature: 0.0,
            topP: 1.0,
            cachedPromptTokens: lease?.cachedPromptTokens ?? 0,
            retainedPagedKVSequence: lease?.reusableCache?.retainedPagedKVSequence
        ))

        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.cachedPromptTokens, 34)
        XCTAssertNotNil(result.retainedCache)
        let retainedInstalls = await fixture.backend.retainedInstalls()
        let prefillCommitted = await fixture.backend.prefillCommittedCounts()
        let prefillTargets = await fixture.backend.prefillTargetCounts()
        XCTAssertEqual(retainedInstalls, ["sticky-hit": 34])
        XCTAssertEqual(prefillCommitted.first, ["sticky-hit": 34])
        XCTAssertEqual(prefillTargets.first, ["sticky-hit": 36])

        if let lease, let retainedCache = result.retainedCache {
            await conversationCache.commit(
                lease,
                cache: ConversationCacheLayers(
                    retainedCache.layers,
                    retainedPagedKVSequence: retainedCache.retainedSequence,
                    discardRetainedPagedKVSequence: { retained, key in
                        await fixture.scheduler.discardRetainedCache(retained, conversationKey: key)
                    }
                ),
                fullTokens: incomingTokens + result.outputTokens.map(Int32.init)
            )
            await fixture.scheduler.acknowledgeRetainedCacheDelivery(retainedCache)
            _ = await conversationCache.purgeHot(conversationKey: "conversation-1")
        } else if let lease {
            await conversationCache.abort(lease)
        }
    }

    func testRetainedStickyStopSequenceCommitsCanonicalGeneratedTokens() async throws {
        let bridge = HeadlessRetainedCacheBridge()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let retained = try await makeRetainedSequence(
            allocator: allocator,
            conversationKey: "conversation-1",
            initialCapacityTokens: 40,
            maxLogicalTokens: 48,
            initialTokens: 34
        )
        let backend = ScriptedBackend(scripts: ["sticky-hit": [5, 7, 8]])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: bridge
        )

        let incomingTokens = Array<Int32>(0..<40)
        let result = try await scheduler.submit(.init(
            id: "sticky-hit",
            conversationKey: "conversation-1",
            promptTokens: incomingTokens.map(Int.init),
            maxOutputTokens: 3,
            stopTokenSequences: [[7, 8]],
            temperature: 0.0,
            topP: 1.0,
            cachedPromptTokens: 34,
            retainedPagedKVSequence: retained
        ))

        XCTAssertEqual(result.terminalStatus, .stop)
        XCTAssertEqual(result.generatedTokens, [5, 7, 8])
        XCTAssertEqual(result.outputTokens, [5])
        XCTAssertEqual(result.completionTokens, 3)
        XCTAssertEqual(result.retainedCache?.retainedSequence.logicalTokenCount, 43)
        let terminalCommitTargets = await backend.terminalCommitTargets()
        XCTAssertEqual(terminalCommitTargets, ["sticky-hit": 43])

        let conversationCache = makeConversationCacheForTest(
            config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900)
        )
        if let retainedCache = result.retainedCache {
            let lease = await conversationCache.begin(
                conversationKey: "conversation-1",
                incomingTokens: incomingTokens,
                modelID: "model-a",
                kvBits: nil,
                allowRetainedPagedKVHandoff: true
            )
            XCTAssertNotNil(lease)
            await conversationCache.commit(
                lease!,
                cache: ConversationCacheLayers(
                    retainedCache.layers,
                    retainedPagedKVSequence: retainedCache.retainedSequence,
                    discardRetainedPagedKVSequence: { retained, key in
                        await scheduler.discardRetainedCache(retained, conversationKey: key)
                    }
                ),
                fullTokens: incomingTokens + result.generatedTokens.map(Int32.init)
            )
            await scheduler.acknowledgeRetainedCacheDelivery(retainedCache)
            let next = await conversationCache.begin(
                conversationKey: "conversation-1",
                incomingTokens: incomingTokens + result.generatedTokens.map(Int32.init) + [42],
                modelID: "model-a",
                kvBits: nil,
                allowRetainedPagedKVHandoff: true
            )
            XCTAssertEqual(next?.cachedPromptTokens, 43)
            await conversationCache.abort(next!)
            _ = await conversationCache.purgeHot(conversationKey: "conversation-1")
        } else {
            XCTFail("expected retained sticky cache")
        }
    }

    func testCachedPromptTokensCannotExceedPromptLengthEvenWithRetainedHandoff() async throws {
        let fixture = try await makeRetainedSchedulerFixture(cachedTokens: 6, promptCount: 6)

        do {
            _ = try await fixture.scheduler.submit(.init(
                id: "invalid-cached-range",
                conversationKey: "conversation-1",
                promptTokens: Array(0..<5),
                maxOutputTokens: 1,
                cachedPromptTokens: 6,
                retainedPagedKVSequence: fixture.retained
            ))
            XCTFail("expected invalid cached-token range rejection")
        } catch ContinuousBatchSchedulerError.requestFailed(let reason) {
            XCTAssertEqual(reason, "continuous_batching_invalid_cached_prompt_tokens")
        }
        let retainedInstalls = await fixture.backend.retainedInstalls()
        XCTAssertEqual(retainedInstalls, [:])
    }

    func testNonSettlingReplayResultDropsRetainedCacheOwnership() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 4)
        let handle = try await allocator.allocate(
            conversationKey: "conversation-1",
            initialCapacityTokens: 1,
            maxLogicalTokens: 4,
            initialTokens: 1
        )
        let retained = try await allocator.retain(handle)
        let retainedCache = ContinuousBatchRetainedCache(retainedSequence: retained, layers: [])
        let result = ContinuousBatchSchedulerResult(
            requestID: "sticky-owner",
            conversationKey: "conversation-1",
            generatedTokens: [7],
            outputTokens: [7],
            promptTokens: 2,
            completionTokens: 1,
            emittedTokens: 1,
            cachedPromptTokens: 1,
            terminalStatus: .length,
            errorCode: nil,
            snapshot: nil,
            settlementDisposition: .eligibleOwner,
            retainedCache: retainedCache
        )

        let replay = result.withSettlementDisposition(.nonSettlingReplay)

        XCTAssertEqual(replay.settlementDisposition, .nonSettlingReplay)
        XCTAssertNil(replay.retainedCache)
        try await allocator.discardRetained(retained, conversationKey: "conversation-1")
    }

    func testAC24AdmissionPoolCapacityRejectsWithoutRunningInference() async throws {
        let backend = ScriptedBackend(scripts: [:])
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 1, maxPhysicalBlocks: 1)
        let scheduler = ContinuousBatchScheduler(
            configuration: Self.configuration(
                descriptor: Self.descriptor(blockSizeTokens: 1, maxPhysicalBlocks: 1),
                maxActiveRows: 1,
                decodeHeadroomTokens: 2
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        let result = try await scheduler.submit(.init(
            id: "too-large",
            conversationKey: "",
            promptTokens: [1, 2],
            maxOutputTokens: 2
        ))

        XCTAssertEqual(result.terminalStatus, .rejected)
        XCTAssertEqual(result.errorCode, "continuous_batching_pool_capacity_exhausted")
        XCTAssertEqual(result.promptTokens, 0)
        XCTAssertEqual(result.completionTokens, 0)
        XCTAssertEqual(result.emittedTokens, 0)
        XCTAssertEqual(result.cachedPromptTokens, 0)
        let freeBlocks = await allocator.freeBlockCount()
        let prefillCalls = await backend.prefillCallCount()
        let metrics = await scheduler.metrics()
        XCTAssertEqual(freeBlocks, 1)
        XCTAssertEqual(prefillCalls, 0)
        XCTAssertTrue(metrics.diagnostics.contains(.poolCapacityRejected))
    }

    func testAC20DuplicateRequestMismatchIsRejectedAfterTerminalResult() async throws {
        let backend = ScriptedBackend(scripts: ["same-id": [7]])
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
        _ = try await scheduler.submit(.init(
            id: "same-id",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: 1
        ))

        do {
            _ = try await scheduler.submit(.init(
                id: "same-id",
                conversationKey: "",
                promptTokens: [2],
                maxOutputTokens: 1
            ))
            XCTFail("expected duplicate request mismatch")
        } catch ContinuousBatchSchedulerError.duplicateRequestMismatch {
            // expected
        }
    }

    func testCancellingDuplicateWaiterDoesNotCancelSharedRequest() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["shared": [7, 8]], decodeGate: decodeGate)
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
        let request = ContinuousBatchSchedulerRequest(
            id: "shared",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: 2
        )

        let original = Task { try await scheduler.submit(request) }
        try await eventually { await scheduler.metrics().activeDecodeRows == 1 }
        let duplicate = Task { try await scheduler.submit(request) }
        try await eventually { await scheduler.metrics().attachedWaiters == 2 }
        duplicate.cancel()

        do {
            _ = try await duplicate.value
            XCTFail("expected duplicate waiter cancellation")
        } catch is CancellationError {
            // Only the cancelling attachment is detached.
        }
        await decodeGate.open()
        let result = try await original.value
        let decodeCalls = await backend.decodeCallCount()
        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.outputTokens, [7, 8])
        XCTAssertEqual(decodeCalls, 1)
    }

    /// Studio soak 2026-09-24: ~1 in 400 non-streaming batched requests never
    /// returned. The drain task saw an empty queue and released the lock before
    /// clearing `draining`; an `offer()` in that gap appended a token and
    /// started no drain, so the terminal `finish(afterDraining:)` waited on a
    /// drain that would never run, and the timeout could not fire because
    /// `drainGeneration` was already nil. The seam lands the offer in that gap
    /// deterministically.
    func testOfferRacingDrainExitIsDeliveredAndTerminalCompletes() async throws {
        let delivered = DeliveredTokenLog()
        let delivery = ContinuousBatchTokenDelivery(
            bufferLimit: 16,
            timeoutNanoseconds: 60_000_000_000,
            capacity: ContinuousBatchTokenDeliveryCapacity(limit: 4),
            sink: { event in delivered.append(event.token) }
        )
        let raced = DeliveredTokenLog()
        delivery.afterDrainSawEmptyQueueForTest = { [delivery] in
            guard raced.isEmpty else { return }
            raced.append(1)
            XCTAssertTrue(delivery.offer(Self.deliveryEvent(token: 1)))
        }

        XCTAssertTrue(delivery.offer(Self.deliveryEvent(token: 0)))
        try await eventually { raced.isEmpty == false }

        // An expectation, not a task-group race: a stranded completion never
        // resumes, and a task group would wait on it forever.
        let terminal = expectation(description: "terminal drain completion fires")
        let outcome = DeliveredTokenLog()
        delivery.finish(afterDraining: { completedBeforeTimeout in
            outcome.append(completedBeforeTimeout ? 1 : 0)
            terminal.fulfill()
        })
        await fulfillment(of: [terminal], timeout: 2)
        XCTAssertEqual(outcome.tokens, [1], "the terminal drain completion must fire before its timeout")
        XCTAssertEqual(delivered.tokens, [0, 1], "the racing offer must be delivered, in order")
    }

    func testActiveDrainProgressExtendsDeliveryTimeoutUnderLoad() async throws {
        let delivered = DeliveredTokenLog()
        let delivery = ContinuousBatchTokenDelivery(
            bufferLimit: 32,
            timeoutNanoseconds: 1_000_000_000,
            capacity: ContinuousBatchTokenDeliveryCapacity(limit: 4),
            sink: { event in
                try? await Task.sleep(nanoseconds: 150_000_000)
                delivered.append(event.token)
            }
        )
        for token in 0..<12 {
            XCTAssertTrue(delivery.offer(Self.deliveryEvent(token: token)))
        }
        let terminal = expectation(description: "slow active drain finishes without timing out")
        let outcome = DeliveredTokenLog()
        delivery.finish(afterDraining: { completedBeforeTimeout in
            outcome.append(completedBeforeTimeout ? 1 : 0)
            terminal.fulfill()
        })
        await fulfillment(of: [terminal], timeout: 15)
        XCTAssertEqual(outcome.tokens, [1], "active drain making progress must not trip stall timeout")
        XCTAssertEqual(delivered.tokens, Array(0..<12))
    }

    private static func deliveryEvent(token: Int) -> ContinuousBatchSchedulerTokenEvent {
        ContinuousBatchSchedulerTokenEvent(
            requestID: "race",
            tokenIndex: token,
            token: token,
            replayTokens: nil,
            snapshot: ContinuousBatchSchedulerSnapshot(modelID: "m", modelSHA256: "h", weightsGeneration: 0)
        )
    }

    func testDuplicateSuccessfulWaitersHaveExactlyOneSettlementOwner() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["settlement": [7, 8]], decodeGate: decodeGate)
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
        let request = ContinuousBatchSchedulerRequest(
            id: "settlement",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: 2
        )

        let original = Task { try await scheduler.submit(request) }
        try await eventually { await scheduler.metrics().activeDecodeRows == 1 }
        let duplicate = Task { try await scheduler.submit(request) }
        try await eventually { await scheduler.metrics().attachedWaiters == 2 }
        await decodeGate.open()

        let results = try await [original.value, duplicate.value]
        XCTAssertEqual(
            results.filter { $0.settlementDisposition == .eligibleOwner }.count,
            1
        )
        XCTAssertEqual(
            results.filter { $0.settlementDisposition == .nonSettlingReplay }.count,
            1
        )
        let replay = try await scheduler.submit(request)
        XCTAssertEqual(replay.terminalStatus, .length)
        XCTAssertEqual(replay.settlementDisposition, .nonSettlingReplay)
        let decodeCalls = await backend.decodeCallCount()
        XCTAssertEqual(decodeCalls, 1)
    }

    func testRequestRetentionAndQueueTokenBudgetsRejectBeforeBackendWork() async throws {
        let backend = ScriptedBackend(scripts: [:])
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = ContinuousBatchScheduler(
            configuration: ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxActiveRows: 1,
                queueLimit: 4,
                decodeHeadroomTokens: 1,
                maxRequestIDBytes: 8,
                maxRequestTokens: 8,
                maxQueuedTokens: 8,
                maxStopSequences: 2,
                maxStopSequenceTokens: 2,
                maxTotalStopTokens: 3,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID,
                    modelSHA256: Self.modelSHA,
                    weightsGeneration: 3
                )
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        let invalidRequests = [
            ContinuousBatchSchedulerRequest(
                id: "123456789",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 1
            ),
            ContinuousBatchSchedulerRequest(
                id: "stops",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 1,
                stopTokenSequences: [[2], [3], [4]]
            ),
            ContinuousBatchSchedulerRequest(
                id: "longstop",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 1,
                stopTokenSequences: [[2, 3, 4]]
            ),
        ]

        for request in invalidRequests {
            do {
                _ = try await scheduler.submit(request)
                XCTFail("expected request retention bound rejection for \(request.id)")
            } catch ContinuousBatchSchedulerError.requestFailed("continuous_batching_invalid_request") {
                // Rejected before admission or replay retention.
            }
        }
        // Over the row cap is a context rejection (413), not a 400 invalid
        // request: prompt + output past the cap, and output alone past it.
        for (promptCount, maxOutput) in [(8, 1), (1, 9)] {
            do {
                _ = try await scheduler.submit(ContinuousBatchSchedulerRequest(
                    id: "context",
                    conversationKey: "",
                    promptTokens: Array(repeating: 1, count: promptCount),
                    maxOutputTokens: maxOutput
                ))
                XCTFail("expected context rejection for \(promptCount)+\(maxOutput)")
            } catch let error as ContinuousBatchSchedulerError {
                XCTAssertEqual(error, .contextLengthExceeded(
                    promptTokens: promptCount,
                    maxOutputTokens: maxOutput,
                    contextTokens: 8
                ))
            }
        }
        let metrics = await scheduler.metrics()
        XCTAssertEqual(metrics.waitingCount, 0)
        XCTAssertEqual(metrics.retainedTerminalResults, 0)
        XCTAssertEqual(metrics.retainedDedupeTombstones, 0)
        let prefillCalls = await backend.prefillCallCount()
        let decodeCalls = await backend.decodeCallCount()
        XCTAssertEqual(prefillCalls, 0)
        XCTAssertEqual(decodeCalls, 0)
    }

    func testAggregateQueuedTokenBudgetBackpressuresBeforeRetention() async throws {
        let prefillGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["active": [1], "queued1": [2], "overflow": [3]],
            prefillGate: prefillGate
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = ContinuousBatchScheduler(
            configuration: ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxActiveRows: 1,
                queueLimit: 4,
                decodeHeadroomTokens: 1,
                maxRequestTokens: 8,
                maxQueuedTokens: 8,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID,
                    modelSHA256: Self.modelSHA,
                    weightsGeneration: 3
                )
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )
        func request(_ id: String, promptCount: Int) -> ContinuousBatchSchedulerRequest {
            .init(
                id: id,
                conversationKey: "",
                promptTokens: Array(repeating: 1, count: promptCount),
                maxOutputTokens: 1
            )
        }

        let active = Task { try await scheduler.submit(request("active", promptCount: 2)) }
        try await eventually { await backend.prefillCallCount() == 1 }
        let queued1 = Task { try await scheduler.submit(request("queued1", promptCount: 7)) }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        let overflow = Task { () -> Error? in
            do {
                _ = try await scheduler.submit(request("overflow", promptCount: 2))
                return nil
            } catch {
                return error
            }
        }
        try await Task.sleep(nanoseconds: 20_000_000)

        await prefillGate.open()
        let overflowError = await overflow.value
        guard case ContinuousBatchSchedulerError.backpressure? = overflowError else {
            XCTFail("expected aggregate queue-token backpressure, got \(String(describing: overflowError))")
            _ = try? await active.value
            _ = try? await queued1.value
            return
        }
        // Count capacity remains, but retained token capacity is exhausted.
        _ = try await active.value
        _ = try await queued1.value
        try await eventually { await scheduler.metrics().retainedTerminalResults == 2 }
    }

    func testTokenSinkStreamsDeltasAndFailureRetainsEmittedAccounting() async throws {
        let recorder = TokenEventRecorder()
        let backend = ScriptedBackend(scripts: ["stream": [7, 8]], failDecodeCall: 1)
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)

        let result = try await scheduler.submit(
            .init(
                id: "stream",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 2
            ),
            tokenSink: { recorder.append($0) }
        )

        try await eventually { recorder.events().count == 1 }
        let events = recorder.events()
        XCTAssertEqual(events.map(\.tokenIndex), [0])
        XCTAssertEqual(events.map(\.token), [7])
        XCTAssertEqual(events.map(\.replayTokens), [nil])
        XCTAssertEqual(events.first?.snapshot.modelSHA256, Self.modelSHA)
        XCTAssertEqual(result.terminalStatus, .batchFailed)
        XCTAssertEqual(result.outputTokens, [])
        XCTAssertEqual(result.completionTokens, 0)
        XCTAssertEqual(result.emittedTokens, 1)
        XCTAssertEqual(result.snapshot?.modelSHA256, Self.modelSHA)
    }

    /// SPEC-038 AC-6c: a serial tool turn asks its decoding row to end; the
    /// row finishes as a normal `.stop` at its next token instead of running
    /// to `max_tokens`.
    func testStopEarlyEndsDecodingRowAsStopAtNextToken() async throws {
        let secondDecodeGate = AsyncGate()
        let recorder = TokenEventRecorder()
        let backend = SecondDecodeGateBackend(secondDecodeGate: secondDecodeGate)
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
        let submitted = Task {
            try await scheduler.submit(
                .init(id: "tool-turn", conversationKey: "", promptTokens: [1], maxOutputTokens: 8),
                tokenSink: { recorder.append($0) }
            )
        }
        try await eventually { recorder.events().count == 1 }
        await scheduler.stopEarly(requestID: "tool-turn")
        await secondDecodeGate.open()
        let result = try await submitted.value

        XCTAssertEqual(result.terminalStatus, .stop)
        XCTAssertNil(result.errorCode)
        XCTAssertEqual(result.generatedTokens, [7, 8])
        XCTAssertEqual(result.outputTokens, [7, 8])
        XCTAssertEqual(result.completionTokens, 2)
        XCTAssertEqual(result.settlementDisposition, .eligibleOwner)
        // A stop request for a row that is not decoding is ignored.
        await scheduler.stopEarly(requestID: "tool-turn")
        await scheduler.stopEarly(requestID: "unknown")
    }

    func testTerminalResultWaitsForAcceptedTokenDelivery() async throws {
        let sinkGate = AsyncGate()
        let recorder = TokenEventRecorder()
        let completion = CompletionFlag()
        let duplicateRecorder = TokenEventRecorder()
        let duplicateCompletion = CompletionFlag()
        let backend = ScriptedBackend(scripts: ["ordered": [7]])
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)

        let submission = Task {
            let result = try await scheduler.submit(
                .init(
                    id: "ordered",
                    conversationKey: "",
                    promptTokens: [1],
                    maxOutputTokens: 1
                ),
                tokenSink: { event in
                    recorder.append(event)
                    await sinkGate.wait()
                }
            )
            await completion.markComplete()
            return result
        }

        try await eventually { recorder.events().count == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        let completedBeforeDelivery = await completion.isComplete
        XCTAssertFalse(completedBeforeDelivery)

        let duplicate = Task {
            let result = try await scheduler.submit(
                .init(
                    id: "ordered",
                    conversationKey: "",
                    promptTokens: [1],
                    maxOutputTokens: 1
                ),
                tokenSink: { duplicateRecorder.append($0) }
            )
            await duplicateCompletion.markComplete()
            return result
        }
        try await eventually { duplicateRecorder.events().count == 1 }
        XCTAssertEqual(duplicateRecorder.events().first?.replayTokens, [7])
        duplicate.cancel()
        try await Task.sleep(nanoseconds: 20_000_000)
        let duplicateCompletedBeforeOriginalDelivery = await duplicateCompletion.isComplete
        XCTAssertFalse(duplicateCompletedBeforeOriginalDelivery)

        await sinkGate.open()
        let result = try await submission.value
        let duplicateResult = try await duplicate.value
        let completedAfterDelivery = await completion.isComplete
        XCTAssertTrue(completedAfterDelivery)
        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.outputTokens, [7])
        XCTAssertEqual(duplicateResult.terminalStatus, .length)
        XCTAssertEqual(duplicateResult.settlementDisposition, .nonSettlingReplay)
    }

    func testDrainWaitsForPendingTerminalTokenDelivery() async throws {
        let sinkGate = AsyncGate()
        let recorder = TokenEventRecorder()
        let drainCompletion = CompletionFlag()
        let backend = ScriptedBackend(scripts: ["drain-delivery": [7]])
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)

        let submission = Task {
            try await scheduler.submit(
                .init(
                    id: "drain-delivery",
                    conversationKey: "",
                    promptTokens: [1],
                    maxOutputTokens: 1
                ),
                tokenSink: { event in
                    recorder.append(event)
                    await sinkGate.wait()
                }
            )
        }
        try await eventually { recorder.events().count == 1 }

        let drain = Task {
            let permit = try await scheduler.drain()
            await drainCompletion.markComplete()
            return permit
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        let completedWhileDeliveryBlocked = await drainCompletion.isComplete
        XCTAssertFalse(completedWhileDeliveryBlocked)

        await sinkGate.open()
        let result = try await submission.value
        let permit = try await drain.value
        let permitIsValid = await scheduler.validatesQuiescentDrainPermit(permit)
        let completedAfterDelivery = await drainCompletion.isComplete
        XCTAssertTrue(completedAfterDelivery)
        XCTAssertTrue(permitIsValid)
        XCTAssertEqual(result.terminalStatus, .length)
    }

    func testForcedDrainStopsPendingTerminalDeliveryBeforeReturningTimeout() async throws {
        let sinkGate = AsyncGate()
        let recorder = TokenEventRecorder()
        let backend = ScriptedBackend(scripts: ["forced-drain-delivery": [7]])
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = ContinuousBatchScheduler(
            configuration: ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxActiveRows: 1,
                decodeHeadroomTokens: 1,
                drainTimeoutNanoseconds: 20_000_000,
                drainCancellationGraceNanoseconds: 200_000_000,
                tokenDeliveryTimeoutNanoseconds: 5_000_000_000,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID,
                    modelSHA256: Self.modelSHA,
                    weightsGeneration: 3
                )
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        let submission = Task {
            try await scheduler.submit(
                .init(
                    id: "forced-drain-delivery",
                    conversationKey: "",
                    promptTokens: [1],
                    maxOutputTokens: 1
                ),
                tokenSink: { event in
                    recorder.append(event)
                    await sinkGate.wait()
                }
            )
        }
        try await eventually { recorder.events().count == 1 }
        let drain = Task { try await scheduler.drain() }
        try await eventually {
            await scheduler.metrics().diagnostics.contains(.forcedDrainStarted)
        }

        do {
            _ = try await scheduler.drain()
            XCTFail("a concurrent drain must not mint a permit after forced cancellation starts")
        } catch ContinuousBatchSchedulerError.unsupported(let reason) {
            XCTAssertEqual(reason, "continuous_batching_scheduler_failed_closed")
        }
        await sinkGate.open()

        do {
            _ = try await submission.value
            XCTFail("expected forced drain to cancel the pending terminal waiter")
        } catch is CancellationError {
            // The terminal waiter is exposed only after its sink stops.
        }
        do {
            _ = try await drain.value
            XCTFail("forced drain must not issue a quiescent permit")
        } catch ContinuousBatchSchedulerError.drainTimedOut {
            // A forced drain never authorizes a generation swap.
        }
        let metrics = await scheduler.metrics()
        XCTAssertEqual(metrics.attachedWaiters, 0)
        XCTAssertEqual(metrics.activeDecodeRows, 0)
        XCTAssertEqual(metrics.activePromptRows, 0)
    }

    func testForcedDrainPreservesDeliveredDuplicateAsSettlementOwner() async throws {
        let decodeGate = AsyncGate()
        let blockedSinkGate = AsyncGate()
        let fastSinkReturned = CompletionFlag()
        let fastRecorder = TokenEventRecorder()
        let blockedRecorder = TokenEventRecorder()
        let backend = ScriptedBackend(
            scripts: ["mixed-drain-duplicates": [7, 8]],
            decodeGate: decodeGate
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = ContinuousBatchScheduler(
            configuration: ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxActiveRows: 1,
                decodeHeadroomTokens: 1,
                drainTimeoutNanoseconds: 20_000_000,
                drainCancellationGraceNanoseconds: 200_000_000,
                tokenDeliveryTimeoutNanoseconds: 5_000_000_000,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID,
                    modelSHA256: Self.modelSHA,
                    weightsGeneration: 3
                )
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )
        let request = ContinuousBatchSchedulerRequest(
            id: "mixed-drain-duplicates",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: 2
        )
        let fast = Task {
            try await scheduler.submit(request, tokenSink: { event in
                fastRecorder.append(event)
                await fastSinkReturned.markComplete()
            })
        }
        try await eventually { await scheduler.metrics().activeDecodeRows == 1 }
        let blocked = Task {
            try await scheduler.submit(request, tokenSink: { event in
                blockedRecorder.append(event)
                await blockedSinkGate.wait()
            })
        }
        try await eventually { await scheduler.metrics().attachedWaiters == 2 }
        await decodeGate.open()
        try await eventually {
            await fastSinkReturned.isComplete && blockedRecorder.events().count == 1
        }
        try await Task.sleep(nanoseconds: 10_000_000)

        let drain = Task { try await scheduler.drain() }
        // Release the blocked sink only once the drain has passed its timeout
        // and started forced cancellation; a fixed sleep let a slow executor
        // open the gate first and turn this into a quiescent drain.
        try await eventually {
            await scheduler.metrics().diagnostics.contains(.forcedDrainStarted)
        }
        await blockedSinkGate.open()

        let fastResult = try await fast.value
        XCTAssertEqual(fastRecorder.events().map(\.token), [7, 8])
        XCTAssertEqual(fastResult.terminalStatus, .length)
        XCTAssertEqual(fastResult.settlementDisposition, .eligibleOwner)
        do {
            _ = try await blocked.value
            XCTFail("expected forced drain to cancel only the blocked duplicate")
        } catch is CancellationError {
            // Its already-accepted sink call is acknowledged before cancellation.
        }
        do {
            _ = try await drain.value
            XCTFail("forced drain must not issue a quiescent permit")
        } catch ContinuousBatchSchedulerError.drainTimedOut {
            // The delivered duplicate remains the sole settlement owner.
        }
        do {
            _ = try await scheduler.submit(request)
            XCTFail("forced drain timeout must reject even a terminal replay")
        } catch ContinuousBatchSchedulerError.unsupported(let reason) {
            XCTAssertEqual(reason, "continuous_batching_scheduler_failed_closed")
        }
    }

    func testHangingTokenSinkHardTimeoutKeepsLiveTaskCapacityBounded() async throws {
        let sinkGate = AsyncGate()
        let sinkExited = CompletionFlag()
        let terminalCompletion = CompletionFlag()
        let backend = ScriptedBackend(scripts: [
            "hung": [7],
            "bounded": [8],
            "recovered": [9],
        ])
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = ContinuousBatchScheduler(
            configuration: ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxActiveRows: 1,
                decodeHeadroomTokens: 1,
                tokenDeliveryTaskLimit: 1,
                tokenDeliveryTimeoutNanoseconds: 20_000_000,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID,
                    modelSHA256: Self.modelSHA,
                    weightsGeneration: 3
                )
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        let timedOutSubmission = Task {
            let result = try await scheduler.submit(
                .init(id: "hung", conversationKey: "", promptTokens: [1], maxOutputTokens: 1),
                tokenSink: { _ in
                    await sinkGate.wait()
                    await sinkExited.markComplete()
                }
            )
            await terminalCompletion.markComplete()
            return result
        }
        try await eventually { await terminalCompletion.isComplete }
        let timedOut = try await timedOutSubmission.value
        XCTAssertEqual(timedOut.terminalStatus, .requestFailed)
        XCTAssertEqual(timedOut.errorCode, "continuous_batching_stream_delivery_timed_out")
        XCTAssertEqual(timedOut.outputTokens, [])
        XCTAssertEqual(timedOut.completionTokens, 0)

        do {
            _ = try await scheduler.submit(
                .init(id: "bounded", conversationKey: "", promptTokens: [1], maxOutputTokens: 1),
                tokenSink: { _ in }
            )
            XCTFail("expected the still-live sink task to retain the global delivery slot")
        } catch ContinuousBatchSchedulerError.deliveryBackpressure {
            // Scheduler state completed at the hard deadline, but the actual
            // live task remains counted until the cancellation-insensitive sink exits.
            // Post-token, not pre-admission: this request was admitted and
            // decoded, and the refusal came from the pump trying to hand its
            // first token to a delivery with no task slot left. Inference ran
            // and burned a slot, so it is not blind-retryable.
        }
        try await eventually { await scheduler.metrics().slotsFree == 1 }
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocks, 16)
        await sinkGate.open()
        try await eventually { await sinkExited.isComplete }
        try await Task.sleep(nanoseconds: 5_000_000)
        let recovered = try await scheduler.submit(
            .init(id: "recovered", conversationKey: "", promptTokens: [1], maxOutputTokens: 1),
            tokenSink: { _ in }
        )
        XCTAssertEqual(recovered.outputTokens, [9])
    }

    func testDuplicateDuringDeferredTerminalCompletionIsNotStranded() async throws {
        let sinkGate = AsyncGate()
        let secondDecodeGate = AsyncGate()
        let stopObserved = CompletionFlag()
        let tokenObserved = CompletionFlag()
        let duplicateCompleted = CompletionFlag()
        let backend = SecondDecodeGateBackend(secondDecodeGate: secondDecodeGate)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = ContinuousBatchScheduler(
            configuration: ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxActiveRows: 1,
                decodeHeadroomTokens: 1,
                tokenDeliveryTimeoutNanoseconds: 5_000_000_000,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID,
                    modelSHA256: Self.modelSHA,
                    weightsGeneration: 3
                )
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )
        let request = ContinuousBatchSchedulerRequest(
            id: "deferred-duplicate",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: 2,
            stopTokenSequences: [[8]]
        )

        let original = Task {
            try await scheduler.submit(request, tokenSink: { _ in
                await tokenObserved.markComplete()
                while !Task.isCancelled { await Task.yield() }
                await stopObserved.markComplete()
                await sinkGate.wait()
            })
        }
        try await eventually { await tokenObserved.isComplete }
        try await eventually { await backend.decodeCallCount() == 1 }
        original.cancel()
        try await eventually { await stopObserved.isComplete }

        await secondDecodeGate.open()
        try await eventually { await scheduler.metrics().slotsFree == 1 }
        let duplicate = Task {
            let result = try await scheduler.submit(request)
            await duplicateCompleted.markComplete()
            return result
        }
        defer { duplicate.cancel() }
        try await eventually { await scheduler.metrics().attachedWaiters == 2 }
        await sinkGate.open()
        try await eventually { await duplicateCompleted.isComplete }

        let duplicateResult = try await duplicate.value
        XCTAssertEqual(duplicateResult.outputTokens, [])
        XCTAssertEqual(duplicateResult.terminalStatus, .requestFailed)
        XCTAssertEqual(
            duplicateResult.errorCode,
            ContinuousBatchSchedulerError.deliveryBackpressureCode
        )
        XCTAssertEqual(duplicateResult.settlementDisposition, .notEligible)
        do {
            _ = try await original.value
            XCTFail("expected the cancelled original waiter to fail")
        } catch is CancellationError {
            // The duplicate receives the deferred terminal result instead of
            // being stranded; the stopped original remains non-settling.
        }
    }

    func testCancelledHangingTokenSinkHardTimeoutReleasesSchedulerState() async throws {
        let sinkGate = AsyncGate()
        let secondDecodeGate = AsyncGate()
        let stopObserved = CompletionFlag()
        let tokenObserved = CompletionFlag()
        let originalCompleted = CompletionFlag()
        let backend = SecondDecodeGateBackend(secondDecodeGate: secondDecodeGate)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = ContinuousBatchScheduler(
            configuration: ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxActiveRows: 1,
                decodeHeadroomTokens: 1,
                tokenDeliveryTaskLimit: 1,
                tokenDeliveryTimeoutNanoseconds: 20_000_000,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID,
                    modelSHA256: Self.modelSHA,
                    weightsGeneration: 3
                )
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        let original = Task {
            do {
                _ = try await scheduler.submit(.init(
                    id: "cancelled-hung",
                    conversationKey: "",
                    promptTokens: [1],
                    maxOutputTokens: 2
                ), tokenSink: { _ in
                    await tokenObserved.markComplete()
                    while !Task.isCancelled { await Task.yield() }
                    await stopObserved.markComplete()
                    await sinkGate.wait()
                })
                await originalCompleted.markComplete()
                return false
            } catch is CancellationError {
                await originalCompleted.markComplete()
                return true
            } catch {
                await originalCompleted.markComplete()
                return false
            }
        }
        try await eventually { await tokenObserved.isComplete }
        try await eventually { await backend.decodeCallCount() == 1 }
        original.cancel()
        try await eventually { await stopObserved.isComplete }
        try await eventually { await originalCompleted.isComplete }

        let cancelledAsExpected = await original.value
        XCTAssertTrue(cancelledAsExpected)
        await secondDecodeGate.open()
        await sinkGate.open()
        try await eventually { await scheduler.metrics().slotsFree == 1 }

        let recovered = try await scheduler.submit(.init(
            id: "after-cancelled-hung",
            conversationKey: "",
            promptTokens: [2],
            maxOutputTokens: 1
        ))
        XCTAssertEqual(recovered.outputTokens, [7])
    }

    func testSchedulerContractSharedForwardIsolatesUsageStopsAndSamplers() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(scripts: [
            "r1": [10, 11, 12],
            "r2": [20, 21, 22],
        ], decodeGate: decodeGate)
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            decodeHeadroomTokens: 4,
            maxPromptChunkTokens: 2,
            backend: backend
        )

        let first = Task {
            try await scheduler.submit(.init(
                id: "r1",
                conversationKey: "",
                promptTokens: [1, 2, 3],
                maxOutputTokens: 3,
                samplerSeed: 101
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        let second = Task {
            try await scheduler.submit(.init(
                id: "r2",
                conversationKey: "",
                promptTokens: [7],
                maxOutputTokens: 5,
                stopTokenSequences: [[21]],
                samplerSeed: 202,
                cachedPromptTokens: 0
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let r1 = try await first.value
        let r2 = try await second.value

        XCTAssertEqual(r1.outputTokens, [10, 11, 12])
        XCTAssertEqual(r1.promptTokens, 3)
        XCTAssertEqual(r1.completionTokens, 3)
        XCTAssertEqual(r1.terminalStatus, .length)
        XCTAssertEqual(r2.outputTokens, [20])
        XCTAssertEqual(r2.promptTokens, 1)
        XCTAssertEqual(r2.completionTokens, 2)
        XCTAssertEqual(r2.emittedTokens, 1)
        XCTAssertEqual(r2.terminalStatus, .stop)

        let decodeBatches = await backend.decodeBatches()
        XCTAssertTrue(decodeBatches.contains(["r1", "r2"]))
        let samplerSeeds = await backend.observedSamplerSeeds()
        XCTAssertEqual(samplerSeeds, ["r1": [101, 101], "r2": [202]])
        let samplerSteps = await backend.observedSamplerSteps()
        XCTAssertEqual(samplerSteps, ["r1": [1, 2], "r2": [1]])
        let maxPrefillChunk = await backend.maxObservedPrefillChunkSize()
        XCTAssertEqual(maxPrefillChunk, 2)
        let blockTableLengths = await backend.blockTableLengthsByDecodeBatch()
        XCTAssertEqual(blockTableLengths.first?["r1"], 4)

        let metrics = await scheduler.metrics()
        XCTAssertEqual(metrics.maxObservedBatchDepth, 2)
        XCTAssertTrue(metrics.diagnostics.contains(.decodeFirstStep))
        XCTAssertTrue(metrics.diagnostics.contains(.joinedDecode))
        XCTAssertEqual(metrics.slotsTotal, 2)
        XCTAssertEqual(metrics.slotsFree, 2)
    }

    func testSchedulerContractMatchesReferenceSerialTokenUsageAndStops() async throws {
        func referenceSerial(
            script: [Int],
            maxOutputTokens: Int,
            stops: [[Int]]
        ) -> (output: [Int], completion: Int, status: ContinuousBatchSchedulerTerminalStatus) {
            var sampled: [Int] = []
            for token in script.prefix(maxOutputTokens) {
                sampled.append(token)
                if let stop = stops.first(where: {
                    $0.count <= sampled.count && Array(sampled.suffix($0.count)) == $0
                }) {
                    return (Array(sampled.dropLast(stop.count)), sampled.count, .stop)
                }
            }
            return (sampled, sampled.count, .length)
        }

        let decodeGate = AsyncGate()
        let scripts = ["serial-a": [4, 5, 6], "serial-b": [7, 8]]
        let backend = ScriptedBackend(scripts: scripts, decodeGate: decodeGate)
        let scheduler = try await makeScheduler(maxActiveRows: 2, backend: backend)
        let a = Task {
            try await scheduler.submit(.init(
                id: "serial-a",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 3,
                stopTokenSequences: [[5, 6]],
                samplerSeed: 11
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        let b = Task {
            try await scheduler.submit(.init(
                id: "serial-b",
                conversationKey: "",
                promptTokens: [2],
                maxOutputTokens: 2,
                samplerSeed: 22
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let aResult = try await a.value
        let bResult = try await b.value
        let aReference = referenceSerial(script: scripts["serial-a"]!, maxOutputTokens: 3, stops: [[5, 6]])
        let bReference = referenceSerial(script: scripts["serial-b"]!, maxOutputTokens: 2, stops: [])
        XCTAssertEqual(aResult.outputTokens, aReference.output)
        XCTAssertEqual(aResult.completionTokens, aReference.completion)
        XCTAssertEqual(aResult.emittedTokens, aReference.output.count)
        XCTAssertEqual(aResult.terminalStatus, aReference.status)
        XCTAssertEqual(bResult.outputTokens, bReference.output)
        XCTAssertEqual(bResult.completionTokens, bReference.completion)
        XCTAssertEqual(bResult.emittedTokens, bReference.output.count)
        XCTAssertEqual(bResult.terminalStatus, bReference.status)
        XCTAssertEqual(aResult.snapshot?.modelSHA256, bResult.snapshot?.modelSHA256)
        let batches = await backend.decodeBatches()
        XCTAssertTrue(batches.contains(["serial-a", "serial-b"]))
    }

    // MARK: - SPEC-038 AC-25 API lifecycle

    // One shared scheduler-error map, asserted case by case so the streaming
    // and non-streaming serve paths cannot drift apart again.
    func testAC25SchedulerErrorAPIMappingIsExhaustiveAndNonSettling() {
        let expected: [(ContinuousBatchSchedulerError, Int, String)] = [
            (.backpressure, 503, "continuous_batching_stream_backpressure"),
            (.queueWaitTimedOut, 503, "continuous_batching_queue_wait_timeout"),
            (.duplicateRequestMismatch, 409, "continuous_batching_duplicate_request_mismatch"),
            (.idempotencyWindowExpired, 409, "continuous_batching_idempotency_window_expired"),
            (
                .idempotencyAuthorityUnavailable,
                503,
                "continuous_batching_idempotency_authority_unavailable"
            ),
        ]
        for (error, status, code) in expected {
            guard let apiError = error.asAPIError() else {
                return XCTFail("expected an API mapping for \(error)")
            }
            XCTAssertEqual(apiError.status, status, code)
            XCTAssertEqual(apiError.code, code)
            // Every mapped case rejects before inference, so no receipt.
            XCTAssertFalse(apiError.inferenceRan, code)
            XCTAssertFalse(apiError.settlementRan, code)
        }
        // A queue-wait expiry must never read as queue-full at submit.
        XCTAssertNotEqual(
            ContinuousBatchSchedulerError.queueWaitTimedOut.asAPIError()?.code,
            ContinuousBatchSchedulerError.backpressure.asAPIError()?.code
        )
    }

    // A row over the served context is the serial path's 413, so the relay
    // reports `error_context_exceeded` instead of a retryable provider 502.
    func testContextLengthExceededMapsToSerialContextError() throws {
        let apiError = try XCTUnwrap(ContinuousBatchSchedulerError.contextLengthExceeded(
            promptTokens: 40,
            maxOutputTokens: 199_960,
            contextTokens: 131_072
        ).asAPIError())
        XCTAssertEqual(apiError.status, 413)
        XCTAssertEqual(apiError.type, "context_length_exceeded")
        XCTAssertEqual(apiError.code, "context_length_exceeded")
        XCTAssertEqual(apiError.param, "max_tokens")
        XCTAssertFalse(apiError.inferenceRan)
        XCTAssertFalse(apiError.settlementRan)
        XCTAssertEqual(
            ContinuousBatchScheduler.contextRejectedTelemetryLine(
                promptTokens: 40,
                maxOutputTokens: 199_960,
                cap: 131_072
            ),
            "event=batching_rejected code=context_length_exceeded prompt_tokens=40 max_output_tokens=199960 cap=131072\n"
        )
        // SPEC-049-R010: the on-disk provider log keeps only the bounded
        // code for a privacy-class request.
        XCTAssertEqual(
            ContinuousBatchScheduler.contextRejectedTelemetryLine(
                promptTokens: 40,
                maxOutputTokens: 199_960,
                cap: 131_072,
                provenance: .privacy
            ),
            "event=batching_rejected code=context_length_exceeded\n"
        )
    }

    // Live 2026-09-30: a 200k-context provider with no buyer max_tokens asked
    // for 200k minus prompt of output, over the scheduler's 131,072 cap, and
    // every such request failed. The budget is SPEC-001's remaining context
    // (no provider-side output constant); an explicit max_tokens is kept up
    // to that and clamped past it; a prompt with no room for one output token
    // is the serial 413.
    func testBatchedOutputBudgetIsRemainingContextAndClampsExplicitMaxTokens() throws {
        XCTAssertEqual(
            try ModelRuntime.continuousBatchMaxOutputTokens(requested: nil, promptTokens: 40, maxContextTokens: 200_000),
            199_960
        )
        XCTAssertEqual(
            try ModelRuntime.continuousBatchMaxOutputTokens(requested: 512, promptTokens: 40, maxContextTokens: 200_000),
            512
        )
        XCTAssertEqual(
            try ModelRuntime.continuousBatchMaxOutputTokens(requested: 250_000, promptTokens: 40, maxContextTokens: 200_000),
            199_960
        )
        XCTAssertEqual(
            try ModelRuntime.continuousBatchMaxOutputTokens(requested: nil, promptTokens: 199_999, maxContextTokens: 200_000),
            1
        )
        for requested in [nil, 1, 10] as [Int?] {
            XCTAssertThrowsError(try ModelRuntime.continuousBatchMaxOutputTokens(
                requested: requested,
                promptTokens: 200_000,
                maxContextTokens: 200_000
            )) { error in
                let apiError = error as? APIError
                XCTAssertEqual(apiError?.status, 413)
                XCTAssertEqual(apiError?.code, "context_length_exceeded")
                XCTAssertFalse(apiError?.inferenceRan ?? true)
            }
        }
    }

    // The serve path's configuration (initial load and every rebuild) caps a
    // row at the served context, not the scheduler's 131,072 default.
    func testProductionSchedulerConfigurationCapsRowsAtServedContext() {
        for context in [20_000, 131_072, 200_000] {
            let configuration = ModelRuntime.productionContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxBatch: 8,
                queueLimit: nil,
                queueWaitTimeoutMS: nil,
                prefillTokensPerIteration: nil,
                maxContextTokens: context,
                modelID: Self.modelID,
                modelSHA256: Self.modelSHA,
                weightsGeneration: 1,
                prefillStepSize: 512,
                maxDecodeLockstepWindow: 1,
                nativeMTPRoundByteCapacity: nil,
                nativeMTPStatusSink: nil,
                prefillGrouping: .sortedGatherMoE(numExperts: 256, topK: 8)
            )
            XCTAssertEqual(configuration.maxRequestTokens, context)
            XCTAssertEqual(configuration.prefillGrouping.minimumGroupedChunkTokens, 128)
            XCTAssertGreaterThanOrEqual(configuration.maxQueuedTokens, context)
        }
    }

    // The grouping bound is the smallest chunk that already takes every
    // grouped route by itself: `qmm` for each quantized projection (33, the
    // core fork's largest `get_qmv_batch_limit`), and on MoE models also
    // `gather_qmm_rhs` and the SwitchGLU sort: ceil(max(16, 64, 4 * experts)
    // / top-k). An MoE configuration without both counts, an unquantized
    // configuration, a per-layer quantization exclusion, or no readable
    // configuration never groups.
    /// The decode row bound ports core `get_qmv_batch_limit`
    /// (`v0.32.4-macprovider.4`): a decode forward of `M` rows stays on
    /// `qmv` for every quantized projection while `M` is below the device's
    /// smallest vector limit.
    func testDecodeRouteBoundFollowsTheCoreVectorLimitPerDevice() {
        typealias Bound = ContinuousBatchDecodeRouteBound
        // (architecture, limits for K/N <= 2048, <= 4096, above, decode rows)
        let table: [(String, [Int], Int)] = [
            ("applegpu_g15d", [32, 18, 12], 11), // M3 Ultra (the Studio)
            ("applegpu_g14d", [32, 18, 12], 11), // M2 Ultra
            ("applegpu_g13d", [32, 18, 12], 11), // M1 Ultra
            ("applegpu_g13g", [14, 10, 6], 5), // M1
            ("applegpu_g13s", [14, 10, 7], 6), // M1 Pro
            ("applegpu_g14g", [14, 10, 6], 5), // M2
            ("applegpu_g14s", [14, 10, 6], 5), // M2 Pro
            ("applegpu_g15g", [13, 15, 13], 12), // M3
            ("applegpu_g16s", [13, 15, 13], 12), // M4 Pro
            ("applegpu_g17s", [33, 25, 13], 12), // generation 17
            ("applegpu_g17d", [32, 18, 12], 11),
            ("Unknown", [18, 12, 10], 9),
        ]
        for (architecture, limits, rows) in table {
            XCTAssertEqual(
                [(2048, 2048), (4096, 1024), (2048, 151_936)].map {
                    Bound.quantizedMatmulVectorLimit(inputDims: $0.0, outputDims: $0.1, architecture: architecture)
                },
                limits,
                architecture
            )
            XCTAssertEqual(Bound.maxDecodeRowsPerForward(architecture: architecture), rows, architecture)
            XCTAssertLessThan(
                Bound.maxDecodeRowsPerForward(architecture: architecture),
                limits.min()!,
                "\(architecture): a decode forward must stay below every vector limit"
            )
        }
    }

    /// The FR-CB10 self-check result is keyed by the row-isolation policy: a
    /// decision stored before it (same model, Metal library, kernel,
    /// hardware, OS, MLX pin and window) does not apply. A stored refusal is
    /// re-measured; a stored grant only carries the Mac through the re-run.
    func testSelfCheckKeyCarriesTheRowIsolationPolicy() throws {
        let live = ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 11)
        XCTAssertNotEqual(live, ModelRuntime.continuousBatchingSelfCheckRuntimeBuild(forwardBound: 5))
        XCTAssertTrue(live.hasPrefix(ContinuousBatchingSelfCheckKey.currentRuntimeBuild + "+cb-isolation-v1/"), live)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-isolation-key-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ContinuousBatchingSelfCheckStore(configPath: directory.appendingPathComponent("config.yaml").path)
        let before = ContinuousBatchingSelfCheckKey(
            modelSHA256: "m", metallibSHA256: "x", kernelIdentifier: "k", hardwareClass: "h", osBuild: "o", decodeWindow: 16
        )
        var after = before
        after.runtimeBuild = live
        let target = ContinuousBatchingSelfCheckTarget(key: after, maxRows: 16)
        try store.store(.init(
            key: before, decision: .init(slots: 1, reason: "row_divergence_at_12", verifiedSlots: 11), serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-10T00:00:00Z"
        ))
        XCTAssertNil(store.decision(for: after))
        XCTAssertNil(
            ContinuousBatchingSelfCheckResolution.resolve(store: store, target: target, ownerPinned: nil, provisional: nil),
            "a refusal from before the policy is re-measured, not served"
        )
        try store.store(.init(
            key: before, decision: .init(slots: 8, reason: "granted", verifiedSlots: 8), serialTPS: 1,
            measurements: [], aloneOutputs: [], inProgressSlots: nil, decidedAt: "2026-10-10T00:00:00Z"
        ))
        XCTAssertNil(store.decision(for: after))
        XCTAssertEqual(
            ContinuousBatchingSelfCheckResolution.resolve(store: store, target: target, ownerPinned: nil, provisional: nil)?.servedSlots,
            8,
            "a grant from before the policy carries the Mac through the re-run"
        )
    }

    /// #1971: a kernel-route model whose quantized projections switch from
    /// `qmv` to `qmm` at 12 rows per forward (the M3 Ultra limit) flips a
    /// row's greedy token wherever its top two are 0.125 apart, as on the
    /// Studio. The FR-CB10 exactness probe runs all 12 rows of its cohort in
    /// one decode for at least one serve window. The old 1.0-logit near-tie
    /// rule excuses every flip; the v0.3.19 rule fails the width without the
    /// FR-CB2 row bound and passes it with the bound (11 + 1 forwards).
    func testExactnessProbeCatchesTheQmmFlipAboveTheVectorLimitOnlyWithoutTheRowBound() async throws {
        let rows = 12
        let required = ContinuousBatchingSelfCheck.requiredCohortDecodeTokens(decodeWindow: 16)
        let outputTokens = ContinuousBatchingSelfCheck.exactnessOutputTokens(decodeWindow: 16)
        for bound in [Int.max, 11] {
            let backend = KernelRouteBackend(vectorLimit: 12)
            // Exactness must not depend on when the no-op delivery sink is scheduled.
            let scheduler = try await makeScheduler(
                descriptor: Self.descriptor(maxPhysicalBlocks: 1024),
                maxActiveRows: rows,
                tokenDeliveryBufferLimit: outputTokens,
                maxDecodeLockstepWindow: 16,
                maxDecodeRowsPerForward: bound,
                maxPrefillRowsPerIteration: 4,
                backend: backend,
                allocator: PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 1024)
            )
            var alone: [[Int]] = []
            for seed in 1 ... rows {
                let result = try await scheduler.submit(.init(
                    id: "alone-\(bound)-\(seed)", conversationKey: "", promptTokens: [seed],
                    maxOutputTokens: outputTokens, temperature: 0, selfCheckProbe: true
                ))
                alone.append(result.generatedTokens)
            }
            let aloneForwards = await backend.decodeForwardRows().count
            let batched = try await withThrowingTaskGroup(of: (Int, ContinuousBatchSchedulerResult).self) { group in
                for seed in 1 ... rows {
                    group.addTask {
                        let result = try await scheduler.submit(.init(
                            id: "probe-\(bound)-\(seed)", conversationKey: "", promptTokens: [seed],
                            maxOutputTokens: outputTokens, temperature: 0, selfCheckProbe: true,
                            selfCheckCohort: ContinuousBatchSelfCheckCohort(id: "probe-\(bound)", size: rows)
                        ))
                        return (seed, result)
                    }
                }
                var results = Array(repeating: ContinuousBatchSchedulerResult?.none, count: rows)
                for try await (seed, result) in group { results[seed - 1] = result }
                return results.compactMap { $0 }
            }
            XCTAssertEqual(batched.count, rows)
            XCTAssertTrue(
                batched.allSatisfy { ($0.selfCheckCohortDecodeTokens ?? 0) >= required },
                "every row decoded beside the whole cohort for a serve window: \(batched.map(\.selfCheckCohortDecodeTokens))"
            )
            let forwards = Array(await backend.decodeForwardRows().dropFirst(aloneForwards))
            XCTAssertEqual(forwards.first, min(rows, bound), "the cohort's first forward carries every row the bound allows")

            var oldRuleExcusesAll = true
            var newRuleConformant = true
            var flips = 0
            for (index, result) in batched.enumerated() {
                let seed = index + 1
                guard let step = Array(zip(result.generatedTokens, alone[index])).firstIndex(where: { $0.0 != $0.1 }) else {
                    XCTAssertEqual(result.generatedTokens, alone[index])
                    continue
                }
                flips += 1
                let reference = KernelRouteBackend.serialReference(seed: seed, step: step)
                let others = alone.enumerated().compactMap { other, tokens -> Int? in
                    other != index && tokens.indices.contains(step) ? tokens[step] : nil
                }
                let old = ContinuousBatchingSelfCheck.divergenceVerdict(
                    reference: reference, aloneToken: alone[index][step], batchedToken: result.generatedTokens[step],
                    otherRowsAloneTokens: others, tolerance: PagedKVRuntimeParityProbe.batchedArgmaxLogitTolerance
                )
                let new = ContinuousBatchingSelfCheck.divergenceVerdict(
                    reference: reference, aloneToken: alone[index][step], batchedToken: result.generatedTokens[step],
                    otherRowsAloneTokens: others
                )
                XCTAssertEqual(old.margin, 0.125)
                oldRuleExcusesAll = oldRuleExcusesAll && old.nearTie
                newRuleConformant = newRuleConformant && new.nearTie
            }
            if bound == Int.max {
                XCTAssertTrue(forwards.contains { $0 >= 12 }, "\(forwards)")
                XCTAssertGreaterThan(flips, 0, "12 rows in one forward take qmm and flip near-tied tokens")
                XCTAssertTrue(oldRuleExcusesAll, "the 1.0-logit rule accepted every flip (verified_k 12 on main)")
                XCTAssertFalse(newRuleConformant, "the exactness probe fails k=12 without the row bound")
            } else {
                XCTAssertTrue(forwards.allSatisfy { $0 <= 11 }, "\(forwards)")
                XCTAssertEqual(flips, 0, "with the row bound every row matches its lone run")
            }
        }
    }

    /// An exactness-probe cohort is not admitted until every row of it is
    /// queued. A cohort that never fills runs nothing, does not hold up a
    /// buyer row queued behind it, and its rows end with the bounded queue
    /// wait, so the self-check step fails instead of verifying a width whose
    /// rows did not decode together (fail closed).
    func testExactnessProbeCohortThatNeverFillsRunsNothingAndTimesOut() async throws {
        let backend = KernelRouteBackend(vectorLimit: 12)
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(maxPhysicalBlocks: 256),
            maxActiveRows: 4,
            queueWaitTimeoutNanoseconds: 500_000_000,
            maxDecodeLockstepWindow: 16,
            backend: backend,
            allocator: PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 256)
        )
        let cohort = ContinuousBatchSelfCheckCohort(id: "short-cohort", size: 4)
        let probes = Task {
            await withTaskGroup(of: Bool.self) { group in
                for seed in 1 ... 3 {
                    group.addTask {
                        let result = try? await scheduler.submit(.init(
                            id: "short-cohort-\(seed)", conversationKey: "", promptTokens: [seed],
                            maxOutputTokens: 17, temperature: 0, selfCheckProbe: true, selfCheckCohort: cohort
                        ))
                        return result?.terminalStatus == .stop || result?.terminalStatus == .length
                    }
                }
                var completed: [Bool] = []
                for await value in group { completed.append(value) }
                return completed
            }
        }
        try await eventually { await scheduler.metrics().waitingCount == 3 }
        let buyer = try await scheduler.submit(.init(
            id: "buyer", conversationKey: "", promptTokens: [9], maxOutputTokens: 2
        ))
        XCTAssertEqual(buyer.generatedTokens.count, 2, "a buyer behind an incomplete cohort is served")
        XCTAssertNil(buyer.selfCheckCohortDecodeTokens, "rows outside a cohort carry no cohort count")
        let outcomes = await probes.value
        XCTAssertEqual(outcomes, [false, false, false])
        let forwards = await backend.decodeForwardRows()
        XCTAssertTrue(forwards.allSatisfy { $0 == 1 }, "no row of an incomplete cohort decodes: \(forwards)")
    }

    /// SPEC-038 FR-CB10 v0.3.21: a cohort row reports the wall seconds of
    /// the decode steps it took beside the whole cohort, and only those, so
    /// the self-check's batched rate leaves prefill out of the timed span as
    /// the stock serial denominator does. Prefill here costs 4 x 150 ms;
    /// the cohort's decode about 16 x 5 ms.
    func testCohortDecodeSecondsCoverTheCohortDecodeAndNotPrefill() async throws {
        let backend = TimedCohortBackend(prefillNanoseconds: 150_000_000, decodeNanoseconds: 5_000_000)
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(maxPhysicalBlocks: 256),
            maxActiveRows: 4,
            maxDecodeLockstepWindow: 16,
            backend: backend,
            allocator: PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 256)
        )
        let cohort = ContinuousBatchSelfCheckCohort(id: "timed-cohort", size: 4)
        let started = Date()
        let results = try await withThrowingTaskGroup(of: ContinuousBatchSchedulerResult.self) { group in
            for seed in 1 ... 4 {
                group.addTask {
                    try await scheduler.submit(.init(
                        id: "timed-cohort-\(seed)", conversationKey: "", promptTokens: [seed],
                        maxOutputTokens: 17, temperature: 0, selfCheckProbe: true, selfCheckCohort: cohort
                    ))
                }
            }
            var results: [ContinuousBatchSchedulerResult] = []
            for try await result in group { results.append(result) }
            return results
        }
        let wall = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(wall, 0.6, "four prefills of 150 ms each")
        XCTAssertTrue(results.allSatisfy { $0.selfCheckCohortDecodeTokens == 16 }, "\(results.map(\.selfCheckCohortDecodeTokens))")
        let seconds = results.compactMap(\.selfCheckCohortDecodeSeconds)
        XCTAssertEqual(seconds.count, 4)
        let span = try XCTUnwrap(seconds.max())
        XCTAssertGreaterThanOrEqual(span, 16 * 0.005, "every counted decode step is in the span")
        // Bound by the measured times, not the nominal sleeps: the cohort's
        // decode calls plus scheduler overhead stay under half of the
        // shortest prefill, which any prefill inside the span would exceed.
        let decodeSeconds = await backend.decodeSeconds
        let prefillSeconds = await backend.prefillSeconds
        let shortestPrefill = try XCTUnwrap(prefillSeconds.min())
        XCTAssertLessThan(
            span, decodeSeconds + shortestPrefill / 2,
            "no prefill is in the span: \(seconds), decode \(decodeSeconds), shortest prefill \(shortestPrefill)"
        )
        let rate = ContinuousBatchingSelfCheck.cohortDecodeTPS(
            tokens: results.compactMap(\.selfCheckCohortDecodeTokens), seconds: seconds
        )
        XCTAssertGreaterThan(rate, Double(4 * 17) / wall, "decode-only rate is above the end-to-end rate")

        let buyer = try await scheduler.submit(.init(id: "buyer", conversationKey: "", promptTokens: [9], maxOutputTokens: 2))
        XCTAssertNil(buyer.selfCheckCohortDecodeSeconds, "rows outside a cohort carry no cohort time")
    }

    /// More active rows than the decode row bound decode in consecutive
    /// forwards of at most that many rows, and every row still produces its
    /// own tokens.
    func testDecodeForwardsNeverCarryMoreRowsThanTheDecodeRouteBound() async throws {
        let ids = ["b-0", "b-1", "b-2", "b-3", "b-4"]
        let scripts = Dictionary(uniqueKeysWithValues: ids.enumerated().map { index, id in
            (id, (0 ..< 4).map { 10 * (index + 1) + $0 })
        })
        let backend = ScriptedBackend(scripts: scripts)
        let scheduler = try await makeScheduler(
            maxActiveRows: ids.count,
            maxDecodeRowsPerForward: 2,
            maxPrefillRowsPerIteration: ids.count,
            backend: backend
        )
        let results = try await withThrowingTaskGroup(of: (String, [Int]).self) { group in
            for (index, id) in ids.enumerated() {
                group.addTask {
                    let result = try await scheduler.submit(.init(
                        id: id,
                        conversationKey: "",
                        promptTokens: [index + 1],
                        maxOutputTokens: 4,
                        samplerSeed: index
                    ))
                    return (id, result.outputTokens)
                }
            }
            var outputs: [String: [Int]] = [:]
            for try await (id, tokens) in group {
                outputs[id] = tokens
            }
            return outputs
        }
        XCTAssertEqual(results, scripts)
        let batches = await backend.decodeBatches()
        XCTAssertFalse(batches.isEmpty)
        XCTAssertTrue(batches.allSatisfy { $0.count <= 2 }, "\(batches)")
        XCTAssertTrue(batches.contains { $0.count == 2 }, "\(batches)")
    }

    func testPrefillGroupingRuleFromModelConfiguration() {
        func rule(_ json: String?, modelID: String? = nil) -> Int {
            ContinuousBatchPrefillGroupingRule.fromModelConfiguration(
                json.map { Data($0.utf8) },
                modelID: modelID
            ).minimumGroupedChunkTokens
        }
        let q4 = #""quantization":{"group_size":64,"bits":4,"mode":"affine"}"#
        // Served Qwen3.6-35B-A3B: experts and top-k live in `text_config`;
        // the router and shared expert carry 8-bit overrides.
        XCTAssertEqual(rule(#"""
            {"model_type":"qwen3_5_moe","architectures":["Qwen3_5MoeForConditionalGeneration"],
             "quantization":{"group_size":64,"bits":4,"mode":"affine",
                             "language_model.model.layers.0.mlp.gate":{"group_size":64,"bits":8}},
             "text_config":{"model_type":"qwen3_5_moe_text","num_experts":256,"num_experts_per_tok":8}}
            """#), 128)
        XCTAssertEqual(rule(#"{"model_type":"qwen3_moe","num_experts":128,"num_experts_per_tok":8,\#(q4)}"#), 64)
        XCTAssertEqual(rule(#"{"model_type":"glm4_moe","n_routed_experts":128,"num_experts_per_tok":8,\#(q4)}"#), 64)
        XCTAssertEqual(rule(#"{"model_type":"gpt_oss","num_local_experts":128,"num_experts_per_tok":4,\#(q4)}"#), 128)
        // gpt-oss-20b: the sorted-gather bound (32) is below the dense one.
        XCTAssertEqual(rule(#"""
            {"model_type":"gpt_oss","num_local_experts":32,"experts_per_token":4,
             "quantization_config":{"group_size":32,"bits":4,"mode":"mxfp4"}}
            """#), 33)
        XCTAssertEqual(rule(#"{"model_type":"gemma4","text_config":{"num_experts":128,"top_k_experts":8,\#(q4)}}"#), 64)
        // Few experts: the SwitchGLU sort bound (32) is below the dense one.
        XCTAssertEqual(rule(#"{"model_type":"qwen3_5_moe_text","num_experts":4,"num_experts_per_tok":2,\#(q4)}"#), 33)
        // Dense quantized models (served Qwen3.6-27B) group from 33 tokens.
        XCTAssertEqual(rule(#"{"model_type":"qwen3_5","architectures":["Qwen3_5ForConditionalGeneration"],\#(q4)}"#), 33)
        XCTAssertEqual(rule(#"{"model_type":"llama",\#(q4)}"#, modelID: "meta/llama-3.1-8b"), 33)
        // Unquantized or partly unquantized: never group.
        XCTAssertEqual(rule(#"{"model_type":"llama"}"#, modelID: "meta/llama-3.1-8b"), Int.max)
        XCTAssertEqual(rule(#"{"model_type":"qwen3_5_moe_text","num_experts":256,"num_experts_per_tok":8}"#), Int.max)
        XCTAssertEqual(rule(#"""
            {"model_type":"llama","quantization":{"group_size":64,"bits":4,"model.layers.0.mlp.down_proj":false}}
            """#), Int.max)
        XCTAssertEqual(rule(#"{"model_type":"qwen3_moe","num_experts":128,\#(q4)}"#), Int.max)
        XCTAssertEqual(rule(#"{"model_type":"qwen3_5_moe",\#(q4)}"#), Int.max)
        XCTAssertEqual(rule(#"{"model_type":"custom","num_experts_per_tok":8,\#(q4)}"#), Int.max)
        XCTAssertEqual(rule(#"{"model_type":"custom","moe_intermediate_size":512,\#(q4)}"#), Int.max)
        XCTAssertEqual(rule(nil), Int.max)
        XCTAssertEqual(rule("not json"), Int.max)
        XCTAssertEqual(ContinuousBatchPrefillGroupingRule.sortedGatherMoE(numExperts: 0, topK: 8), .ungrouped)
        XCTAssertEqual(ContinuousBatchPrefillGroupingRule.sortedGatherMoE(numExperts: Int.max, topK: 8), .ungrouped)
        XCTAssertEqual(ContinuousBatchPrefillGroupingRule.denseQuantized.minimumGroupedChunkTokens, 33)
    }

    // A prefill chunk below the grouping bound runs alone even when another
    // row shares its cursor and chunk length; at or above it the rows share
    // one forward, and their short tails split again (7 tokens at a 4-token
    // chunk limit balance to 4 + 3). The equal-offset and the ragged
    // (SPEC-038 FR-CB2) selectors apply the same bound.
    func testPrefillChunksBelowTheGroupingBoundPrefillAlone() async throws {
        for ragged in [false, true] {
            for (length, expectedOrder, expectedChunkTokens) in [
                (3, [["row-a"], ["row-b"]], [3, 3]),
                (7, [["row-a", "row-b"], ["row-a"], ["row-b"]], [8, 3, 3]),
            ] {
                let decodeGate = AsyncGate()
                let backend = ScriptedBackend(
                    scripts: ["active": [90, 91], "row-a": [101], "row-b": [102]],
                    decodeGate: decodeGate
                )
                let scheduler = try await makeScheduler(
                    maxActiveRows: 3,
                    maxPromptChunkTokens: 4,
                    maxPrefillRowsPerIteration: 2,
                    maxPrefillTokensPerIteration: 8,
                    allowsRaggedPrefillOffsets: ragged,
                    prefillGrouping: ContinuousBatchPrefillGroupingRule(minimumGroupedChunkTokens: 4),
                    backend: backend
                )
                let active = Task {
                    try await scheduler.submit(.init(
                        id: "active", conversationKey: "", promptTokens: [1],
                        maxOutputTokens: 2, temperature: 0.0, topP: 1.0
                    ))
                }
                try await eventually { await backend.decodeCallCount() == 1 }
                func queued(_ id: String, base: Int) -> Task<ContinuousBatchSchedulerResult, Error> {
                    Task {
                        try await scheduler.submit(.init(
                            id: id, conversationKey: "", promptTokens: Array(base ..< base + length),
                            maxOutputTokens: 1, temperature: 0.0, topP: 1.0
                        ))
                    }
                }
                let rowA = queued("row-a", base: 10)
                try await eventually { await scheduler.metrics().waitingCount == 1 }
                let rowB = queued("row-b", base: 20)
                try await eventually { await scheduler.metrics().waitingCount == 2 }
                await decodeGate.open()

                _ = try await active.value
                let aResult = try await rowA.value
                let bResult = try await rowB.value
                XCTAssertEqual(aResult.outputTokens, [101], "length \(length)")
                XCTAssertEqual(bResult.outputTokens, [102], "length \(length)")
                let order = await backend.prefillOrder().map { $0.filter { $0 != "active" } }.filter { !$0.isEmpty }
                XCTAssertEqual(order, expectedOrder, "length \(length) ragged \(ragged)")
                let tokens = await backend.prefillTokenCountsByCall().suffix(expectedChunkTokens.count)
                XCTAssertEqual(Array(tokens), expectedChunkTokens, "length \(length) ragged \(ragged)")
            }
        }
    }

    // The production row cap is the served context: a 200k provider batches
    // a prompt + max_tokens between the old 131,072 default and 200k.
    // Admission reserves prompt + decode headroom, so a 2-token prompt with a
    // 199,960-token ceiling still admits on a small pool.
    func testRequestTokenCapAboveLegacyDefaultAdmitsLongRows() async throws {
        let backend = ScriptedBackend(scripts: ["long": [7]])
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = ContinuousBatchScheduler(
            configuration: ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxActiveRows: 2,
                decodeHeadroomTokens: 1,
                maxRequestTokens: 200_000,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID,
                    modelSHA256: Self.modelSHA,
                    weightsGeneration: 3
                )
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )
        let result = try await scheduler.submit(ContinuousBatchSchedulerRequest(
            id: "long",
            conversationKey: "",
            promptTokens: [1, 2],
            maxOutputTokens: 199_960,
            stopTokenSequences: [[7]],
            modelStopTokenIDs: [7]
        ))
        XCTAssertEqual(result.terminalStatus, .stop)
    }

    // `.backpressure` covers only the pre-admission sites — the submit-time
    // and enqueue-time queue/duplicate-waiter guards, none of which has
    // offered its caller an event. The decode pump's post-token failure is
    // `.deliveryBackpressure`: inference ran, partial output may already be
    // with the buyer, so it is a distinct code and not retryable.
    /// A stream that already delivered tokens and then fails (forward,
    /// sampling or stream mismatch inside a per-step window) is post-inference
    /// and not retryable; the same code before any token stays pre-inference.
    func testTerminalFailureAfterStreamedTokensIsPostInference() throws {
        let code = "continuous_batching_decode_stream_mismatch"
        let after = ModelRuntime.terminalFailureError(code: code, streamedTokens: 3)
        XCTAssertEqual(after.status, 503)
        XCTAssertEqual(after.code, code)
        XCTAssertTrue(after.inferenceRan)
        XCTAssertFalse(after.settlementRan)
        let envelope = after.envelope["error"] as? [String: Any]
        XCTAssertEqual(envelope?["retryable"] as? Bool, false)
        XCTAssertEqual(envelope?["inference_ran"] as? Bool, true)

        let before = ModelRuntime.terminalFailureError(code: "continuous_batching_forward_failed", streamedTokens: 0)
        XCTAssertFalse(before.inferenceRan)
        XCTAssertFalse(before.settlementRan)
    }

    func testAC25DeliveryBackpressureIsAPostTokenNonRetryableOutcome() throws {
        let apiError = try XCTUnwrap(ContinuousBatchSchedulerError.deliveryBackpressure.asAPIError())
        XCTAssertEqual(apiError.status, 503)
        XCTAssertEqual(apiError.code, "continuous_batching_stream_delivery_backpressure")
        XCTAssertTrue(apiError.inferenceRan)
        XCTAssertFalse(apiError.settlementRan)

        let envelope = apiError.envelope["error"] as? [String: Any]
        XCTAssertEqual(envelope?["retryable"] as? Bool, false)
        XCTAssertEqual(envelope?["inference_ran"] as? Bool, true)
        XCTAssertEqual(envelope?["settlement_ran"] as? Bool, false)

        // Pinned false at the call site, so adding the code to
        // `APIError.retryableByCode` later cannot silently flip it.
        XCTAssertEqual(
            APIError(
                status: 503,
                message: "m",
                type: "server_error",
                code: ContinuousBatchSchedulerError.deliveryBackpressureCode
            ).envelope["error"].flatMap { ($0 as? [String: Any])?["retryable"] as? Bool },
            false
        )
    }

    // `.drained` / `.drainTimedOut` are harness-only: reachable solely through
    // `drain()`, whose only `Sources/` caller is the MSB benchmark command. A
    // buyer-visible mapping for them would be unreachable code.
    func testAC25UnmappedSchedulerErrorsRethrowUnchanged() {
        let unmapped: [ContinuousBatchSchedulerError] = [
            .drained,
            .drainTimedOut,
        ]
        for error in unmapped {
            XCTAssertNil(error.asAPIError(), "\(error) must not carry an API mapping")
        }
    }

    // `.unsupported` / `.requestFailed` already carry a well-formed code
    // string; the mapping keeps that string verbatim and only decides the
    // status. Codes `ContinuousBatchingUnsupportedReason` already publishes
    // must agree with that reason's status.
    func testAC25CarriedSchedulerCodesMapToStatusByShape() {
        let expected: [(ContinuousBatchSchedulerError, Int, String)] = [
            // Exact `apiCode` of `.stickyCacheHandoffUnavailable`, which the
            // preflight surface publishes as 400.
            (.unsupported("continuous_batching_paged_kv_handoff_unavailable"), 400, "invalid_request_error"),
            // `localCapabilityReason` reports these two without the API
            // prefix; they mirror `.tupleNotAdvertised` /
            // `.moePromotionEvidenceUnavailable`, both 400.
            (.unsupported("local_paged_kv_descriptor_mismatch"), 400, "invalid_request_error"),
            (.unsupported("moe_promotion_evidence_unavailable"), 400, "invalid_request_error"),
            (.unsupported("continuous_batching_cached_tokens_require_conversation_key"), 400, "invalid_request_error"),
            (.requestFailed("continuous_batching_invalid_cached_prompt_tokens"), 400, "invalid_request_error"),
            (.requestFailed("continuous_batching_invalid_request"), 400, "invalid_request_error"),
            (.requestFailed("continuous_batching_request_fingerprint_failed"), 400, "invalid_request_error"),
            (.unsupported("continuous_batching_scheduler_failed_closed"), 503, "server_error"),
            (.unsupported("continuous_batching_admission_sequence_exhausted"), 503, "server_error"),
            (.unsupported("continuous_batching_local_binding_mismatch"), 503, "server_error"),
            // Unknown/future codes fail to a provider-side status rather than
            // blaming the buyer.
            (.unsupported("continuous_batching_some_unseen_code"), 503, "server_error"),
        ]
        for (error, status, type) in expected {
            guard let apiError = error.asAPIError() else {
                return XCTFail("expected an API mapping for \(error)")
            }
            XCTAssertEqual(apiError.status, status, apiError.code)
            XCTAssertEqual(apiError.type, type, apiError.code)
            // Neither case can escape `submit()` after inference ran: the
            // decode/prefill-structure `.requestFailed` codes are converted
            // into a terminal result by the pump and never thrown to a caller.
            XCTAssertFalse(apiError.inferenceRan, apiError.code)
            XCTAssertFalse(apiError.settlementRan, apiError.code)
        }
        XCTAssertEqual(
            ContinuousBatchSchedulerError
                .unsupported("continuous_batching_paged_kv_handoff_unavailable")
                .asAPIError()?.code,
            "continuous_batching_paged_kv_handoff_unavailable"
        )
        XCTAssertEqual(
            ContinuousBatchSchedulerError
                .unsupported("continuous_batching_paged_kv_handoff_unavailable")
                .asAPIError()?.status,
            ContinuousBatchingUnsupportedReason.stickyCacheHandoffUnavailable.status
        )
    }

    // SPEC-038 `:614`: a queue-pressure rejection must carry bounded retry
    // guidance. Both queue-pressure codes therefore serialize `retryable:
    // true`; the other AC-25 codes stay non-retryable.
    func testAC25QueuePressureCodesSerializeAsRetryable() {
        for error in [ContinuousBatchSchedulerError.backpressure, .queueWaitTimedOut] {
            let envelope = try? XCTUnwrap(error.asAPIError()?.envelope["error"] as? [String: Any])
            XCTAssertEqual(envelope?["retryable"] as? Bool, true, "\(error)")
            XCTAssertEqual(envelope?["inference_ran"] as? Bool, false, "\(error)")
            XCTAssertEqual(envelope?["settlement_ran"] as? Bool, false, "\(error)")
        }
        let mismatch = ContinuousBatchSchedulerError.duplicateRequestMismatch.asAPIError()?.envelope["error"] as? [String: Any]
        XCTAssertEqual(mismatch?["retryable"] as? Bool, false)
    }

    func testCallerBoundedAdmissionOutlivesDeadlineAndCancelsCleanly() async throws {
        let gate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["held": [1], "queued": [2]], prefillGate: gate)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1, queueLimit: 4,
            queueWaitTimeoutNanoseconds: 30_000_000, backend: backend
        )
        let held = Task {
            try await scheduler.submit(.init(id: "held", conversationKey: "", promptTokens: [1], maxOutputTokens: 1))
        }
        try await eventually { await backend.prefillCallCount() == 1 }
        let queued = Task {
            try await scheduler.submit(
                .init(id: "queued", conversationKey: "", promptTokens: [2], maxOutputTokens: 1),
                admissionWaitPolicy: .callerBounded
            )
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        let waiting = await scheduler.metrics()
        XCTAssertEqual(waiting.waitingCount, 1)
        XCTAssertFalse(waiting.diagnostics.contains(.queueWaitTimedOut))
        queued.cancel()
        do {
            _ = try await queued.value
            XCTFail("expected caller cancellation")
        } catch is CancellationError {}
        await gate.open()
        _ = try await held.value
        try await scheduler.cancelAndAwaitSelfCheckCleanup(requestIDs: ["queued"])
        let cleaned = await scheduler.metrics()
        XCTAssertEqual(cleaned.waitingCount, 0)
        let quiescent = await scheduler.isQuiescentForNativeMTPProbe()
        XCTAssertTrue(quiescent)
    }

    func testAdmissionWaitPolicyBelongsToFirstOwnerInBothOrders() async throws {
        for callerBoundedOwner in [true, false] {
            let gate = AsyncGate()
            let backend = ScriptedBackend(scripts: ["held": [1], "shared": [2]], prefillGate: gate)
            let scheduler = try await makeScheduler(
                maxActiveRows: 1, queueLimit: 4,
                queueWaitTimeoutNanoseconds: 60_000_000_000, backend: backend
            )
            let held = Task {
                try await scheduler.submit(.init(id: "held", conversationKey: "", promptTokens: [1], maxOutputTokens: 1))
            }
            try await eventually(timeoutNanoseconds: 10_000_000_000) { await backend.prefillCallCount() == 1 }
            let request = ContinuousBatchSchedulerRequest(
                id: "shared", conversationKey: "", promptTokens: [2], maxOutputTokens: 1
            )
            let owner = Task {
                try await scheduler.submit(request, admissionWaitPolicy: callerBoundedOwner ? .callerBounded : .configuredTimeout)
            }
            try await eventually(timeoutNanoseconds: 10_000_000_000) { await scheduler.metrics().waitingCount == 1 }
            let duplicate = Task {
                try await scheduler.submit(request, admissionWaitPolicy: callerBoundedOwner ? .configuredTimeout : .callerBounded)
            }
            try await eventually(timeoutNanoseconds: 10_000_000_000) { await scheduler.metrics().attachedWaiters == 3 }
            // Expire only after both waiters attach, independent of CI scheduling.
            // Caller-bounded ownership has no deadline, so this must be a no-op there.
            await scheduler.expireQueueWait(requestID: "shared", atUptimeNanoseconds: .max)
            if callerBoundedOwner {
                let stillWaiting = await scheduler.metrics()
                XCTAssertEqual(stillWaiting.waitingCount, 1)
                XCTAssertFalse(stillWaiting.diagnostics.contains(.queueWaitTimedOut))
                await gate.open()
                let first = try await owner.value
                let second = try await duplicate.value
                XCTAssertEqual(first.generatedTokens, second.generatedTokens)
                let dispositions = [first.settlementDisposition, second.settlementDisposition]
                XCTAssertEqual(dispositions.filter { $0 == .eligibleOwner }.count, 1)
                XCTAssertEqual(dispositions.filter { $0 == .nonSettlingReplay }.count, 1)
                let calls = await backend.prefillCallCount()
                XCTAssertEqual(calls, 2, "one prefill per request ID")
                let replay = try await scheduler.submit(request, admissionWaitPolicy: .configuredTimeout)
                XCTAssertEqual(replay.settlementDisposition, .nonSettlingReplay)
                let afterReplay = await backend.prefillCallCount()
                XCTAssertEqual(afterReplay, calls)
            } else {
                for task in [owner, duplicate] {
                    do {
                        _ = try await task.value
                        XCTFail("both waiters must retain the owner's configured deadline")
                    } catch ContinuousBatchSchedulerError.queueWaitTimedOut {}
                }
                let calls = await backend.prefillCallCount()
                XCTAssertEqual(calls, 1, "expired request must never run")
                await gate.open()
            }
            _ = try await held.value
            try await scheduler.cancelAndAwaitSelfCheckCleanup(requestIDs: ["shared"])
        }
    }

    func testCompleteReturnedFailureHoldsPermitThroughRetainedDiscard() async throws {
        try await assertReturnedFailureHoldsPermitThroughRetainedDiscard(streamedTokens: 0)
    }

    func testStreamReturnedFailureHoldsPermitThroughRetainedDiscard() async throws {
        try await assertReturnedFailureHoldsPermitThroughRetainedDiscard(streamedTokens: 1)
    }

    private func assertReturnedFailureHoldsPermitThroughRetainedDiscard(streamedTokens: Int) async throws {
        let discardBridge = BlockingRetirementDiscardBridge()
        defer { discardBridge.release() }
        let allocator = try PagedKVBlockAllocator(
            blockSizeTokens: 4, maxPhysicalBlocks: 16, contiguousCacheBridge: discardBridge
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            tokenDeliveryTimeoutNanoseconds: 20_000_000,
            backend: ScriptedBackend(scripts: ["returned-failure": [7]]),
            allocator: allocator,
            contiguousCacheBridge: HeadlessRetainedCacheBridge()
        )
        let gate = AsyncSemaphore(value: 1)
        let sinkGate = AsyncGate()
        defer { Task { await sinkGate.open() } }
        let returned = CompletionFlag()
        let finished = CompletionFlag()
        let buyer = Task {
            defer { Task { await finished.markComplete() } }
            try await gate.withPermit {
                let result = try await scheduler.submit(.init(
                    id: "returned-failure", conversationKey: "conversation-1",
                    promptTokens: [1], maxOutputTokens: 1
                ), tokenSink: { _ in await sinkGate.wait() })
                XCTAssertEqual(result.terminalStatus, .requestFailed)
                XCTAssertEqual(result.errorCode, "continuous_batching_stream_delivery_timed_out")
                XCTAssertNil(result.retainedCache, "discard remains scheduler-owned")
                await returned.markComplete()
                throw await ModelRuntime.continuousBatchFailureAfterRetirement(
                    ModelRuntime.terminalFailureError(
                        code: result.errorCode!, streamedTokens: streamedTokens
                    ),
                    scheduler: scheduler, requestID: result.requestID, gate: gate
                )
            }
        }
        try await eventually { await returned.isComplete && discardBridge.hasEntered }
        let exclusiveEntered = CompletionFlag()
        let exclusive = Task {
            try await gate.withExclusivePermit { await exclusiveEntered.markComplete() }
        }
        try await eventually { await gate.queuedWaiterCount() == 1 }
        buyer.cancel()
        let finishedBeforeDiscard = await finished.isComplete
        let exclusiveBeforeDiscard = await exclusiveEntered.isComplete
        XCTAssertFalse(finishedBeforeDiscard, "returned failure must retain shared admission until discard finishes")
        XCTAssertFalse(exclusiveBeforeDiscard)
        discardBridge.release()
        do {
            try await buyer.value
            XCTFail("expected the original terminal failure")
        } catch let error as APIError {
            XCTAssertEqual(error.code, "continuous_batching_stream_delivery_timed_out")
            XCTAssertEqual(error.inferenceRan, streamedTokens > 0)
        }
        try await exclusive.value
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocks, 16)
    }

    func testCompleteReturnedFailureClosesAdmissionWhenRetirementFails() async throws {
        try await assertReturnedFailureClosesAdmissionWhenRetirementFails(streamedTokens: 0)
    }

    func testStreamReturnedFailureClosesAdmissionWhenRetirementFails() async throws {
        try await assertReturnedFailureClosesAdmissionWhenRetirementFails(streamedTokens: 1)
    }

    private func assertReturnedFailureClosesAdmissionWhenRetirementFails(streamedTokens: Int) async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = ContinuousBatchScheduler(
            configuration: Self.configuration(maxActiveRows: 1), allocator: allocator,
            backend: PrefillReleaseSabotagingBackend(allocator: allocator),
            replayAuthority: TestReplayAuthority()
        )
        let gate = AsyncSemaphore(value: 1)
        let returned = CompletionFlag()
        let continueFailure = AsyncGate()
        defer { Task { await continueFailure.open() } }
        let buyer = Task {
            try await gate.withPermit {
                let result = try await scheduler.submit(.init(
                    id: "cleanup", conversationKey: "", promptTokens: [1, 2], maxOutputTokens: 0
                ))
                XCTAssertEqual(result.terminalStatus, .requestFailed)
                XCTAssertEqual(result.errorCode, "continuous_batching_cleanup_failed")
                await returned.markComplete()
                await continueFailure.wait()
                throw await ModelRuntime.continuousBatchFailureAfterRetirement(
                    ModelRuntime.terminalFailureError(
                        code: result.errorCode!, streamedTokens: streamedTokens
                    ),
                    scheduler: scheduler, requestID: result.requestID, gate: gate
                )
            }
        }
        try await eventually { await returned.isComplete }
        let exclusive = Task { try await gate.withExclusivePermit { XCTFail("cleanup failure must reject queued inference") } }
        try await eventually { await gate.queuedWaiterCount() == 1 }
        await continueFailure.open()
        do {
            try await buyer.value
            XCTFail("retirement failure must supersede the returned failure")
        } catch ContinuousBatchSchedulerError.unsupported(let reason) {
            XCTAssertEqual(reason, "continuous_batching_scheduler_failed_closed")
        }
        do {
            try await exclusive.value
            XCTFail("queued inference must fail closed")
        } catch AsyncSemaphore.AdmissionError.closed {}
        do {
            try await gate.withPermit { XCTFail("failed admission must remain closed") }
            XCTFail("later inference must fail closed")
        } catch AsyncSemaphore.AdmissionError.closed {}
    }

    func testCompleteSuccessfulTerminalClosesAdmissionWhenRetainedDiscardFails() async throws {
        try await assertSuccessfulTerminalRetirement(stream: false, failDiscard: true)
    }

    func testStreamSuccessfulTerminalClosesAdmissionWhenRetainedDiscardFails() async throws {
        try await assertSuccessfulTerminalRetirement(stream: true, failDiscard: true)
    }

    func testHealthySuccessfulTerminalRetirementKeepsAdmissionOpen() async throws {
        try await assertSuccessfulTerminalRetirement(stream: false, failDiscard: false)
        try await assertSuccessfulTerminalRetirement(stream: true, failDiscard: false)
    }

    private func assertSuccessfulTerminalRetirement(stream: Bool, failDiscard: Bool) async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1, backend: ScriptedBackend(scripts: ["success": [7]]),
            allocator: allocator, contiguousCacheBridge: HeadlessRetainedCacheBridge()
        )
        let gate = AsyncSemaphore(value: 1)
        let returned = CompletionFlag()
        let tokenDelivered = CompletionFlag()
        let continueCleanup = AsyncGate()
        defer { Task { await continueCleanup.open() } }
        let buyer = Task {
            try await gate.withPermit {
                let result = try await scheduler.submit(.init(
                    id: "success", conversationKey: "conversation-1",
                    promptTokens: [1], maxOutputTokens: 1
                ), tokenSink: { _ in
                    if stream { await tokenDelivered.markComplete() }
                })
                XCTAssertEqual(result.terminalStatus, .length)
                let retained = try XCTUnwrap(result.retainedCache)
                XCTAssertFalse(ModelRuntime.retainedCacheIsCommittable(
                    retained, modelHasRecurrentLayers: true, canonicalTokenCount: 2
                ), "a missing recurrent checkpoint must take the discard branch")
                await returned.markComplete()
                await continueCleanup.wait()
                if failDiscard {
                    // Drop delivery acknowledgement only in this fault fixture:
                    // the real allocator rejects its mismatched owner key.
                    // cancelRetainedCacheDelivery records rather than throws it.
                    await scheduler.cancelRetainedCacheDelivery(
                        retained.withDeliveryID(nil), conversationKey: "wrong-owner"
                    )
                } else {
                    await scheduler.cancelRetainedCacheDelivery(retained, conversationKey: result.conversationKey)
                }
                try await ModelRuntime.verifyContinuousBatchRequestRetirement(
                    scheduler: scheduler, requestID: result.requestID, gate: gate
                )
            }
        }
        try await eventually { await returned.isComplete }
        let serialEntered = CompletionFlag()
        let serial = Task { try await gate.withPermit { await serialEntered.markComplete() } }
        try await eventually { await gate.queuedWaiterCount() == 1 }
        let exclusiveEntered = CompletionFlag()
        let exclusive = Task { try await gate.withExclusivePermit { await exclusiveEntered.markComplete() } }
        try await eventually { await gate.queuedWaiterCount() == 2 }
        await continueCleanup.open()
        if failDiscard {
            do {
                try await buyer.value
                XCTFail("a successful terminal result cannot hide failed cache retirement")
            } catch ContinuousBatchSchedulerError.unsupported(let reason) {
                XCTAssertEqual(reason, "continuous_batching_scheduler_failed_closed")
            }
            for waiter in [serial, exclusive] {
                do {
                    try await waiter.value
                    XCTFail("shared and exclusive inference must reject failed cleanup")
                } catch AsyncSemaphore.AdmissionError.closed {}
            }
            let serialStarted = await serialEntered.isComplete
            let exclusiveStarted = await exclusiveEntered.isComplete
            XCTAssertFalse(serialStarted)
            XCTAssertFalse(exclusiveStarted)
            do {
                try await gate.withPermit { XCTFail("later inference must remain closed") }
                XCTFail("expected permanently closed admission")
            } catch AsyncSemaphore.AdmissionError.closed {}
        } else {
            try await buyer.value
            try await serial.value
            try await exclusive.value
            let freeBlocks = await allocator.freeBlockCount()
            XCTAssertEqual(freeBlocks, 16)
        }
        let delivered = await tokenDelivered.isComplete
        XCTAssertEqual(delivered, stream, "stream cleanup failure occurs after buyer-visible output")
    }

    func testBuyerRetirementWaitsForItsNativeRowButNotAnotherBuyer() async throws {
        let backend = RequestRetirementGateBackend()
        let scheduler = try await makeScheduler(maxActiveRows: 2, backend: backend)
        // Rejected/unsubmitted IDs do not create a synthetic retirement wait.
        try await scheduler.awaitRequestRetirement(requestID: "never-enqueued")
        let target = Task {
            try await scheduler.submit(.init(id: "target", conversationKey: "", promptTokens: [1], maxOutputTokens: 2))
        }
        try await eventually { await backend.hasEntered("target") }
        target.cancel()
        do {
            _ = try await target.value
            XCTFail("expected canceled buyer")
        } catch is CancellationError {}
        let finished = CompletionFlag()
        let retirement = Task.detached {
            try await scheduler.awaitRequestRetirement(requestID: "target")
            await finished.markComplete()
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let prematurelyFinished = await finished.isComplete
        XCTAssertFalse(prematurelyFinished, "submit cancellation precedes native retirement")
        let survivor = Task {
            try await scheduler.submit(.init(id: "survivor", conversationKey: "", promptTokens: [1], maxOutputTokens: 2))
        }
        await backend.release("target")
        try await eventually { await backend.hasEntered("survivor") }
        try await eventually { await finished.isComplete }
        try await retirement.value
        let stillRunning = await scheduler.metrics()
        XCTAssertEqual(stillRunning.activeDecodeRows, 1)
        let cancellations = await backend.cancellationCount()
        XCTAssertEqual(cancellations, 0, "one buyer must not cancel the shared backend")
        await backend.release("survivor")
        let result = try await survivor.value
        XCTAssertEqual(result.terminalStatus, .length)
    }

    func testCanceledDuplicateRetirementDoesNotCancelSurvivingOwner() async throws {
        let backend = RequestRetirementGateBackend()
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
        let request = ContinuousBatchSchedulerRequest(
            id: "target", conversationKey: "", promptTokens: [1], maxOutputTokens: 2
        )
        let owner = Task { try await scheduler.submit(request) }
        try await eventually { await backend.hasEntered("target") }
        let duplicate = Task { try await scheduler.submit(request) }
        try await eventually { await scheduler.metrics().attachedWaiters == 2 }
        duplicate.cancel()
        do {
            _ = try await duplicate.value
            XCTFail("expected canceled duplicate")
        } catch is CancellationError {}
        let finished = CompletionFlag()
        let retirement = Task.detached {
            try await scheduler.awaitRequestRetirement(requestID: request.id)
            await finished.markComplete()
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let prematurelyFinished = await finished.isComplete
        XCTAssertFalse(prematurelyFinished)
        await backend.release("target")
        let result = try await owner.value
        try await retirement.value
        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.settlementDisposition, .eligibleOwner)
        let decodeCalls = await backend.decodeCallCount()
        let cancellations = await backend.cancellationCount()
        XCTAssertEqual(decodeCalls, 1)
        XCTAssertEqual(cancellations, 0)
    }

    func testSelfCheckCleanupWaitsForNativeCancellationAcknowledgementAndRemainsUsable() async throws {
        let backend = WedgedCancellationBackend()
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
        let active = Task {
            try await scheduler.submit(.init(id: "probe", conversationKey: "", promptTokens: [1], maxOutputTokens: 2))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        active.cancel()
        do {
            _ = try await active.value
            XCTFail("expected canceled submit")
        } catch is CancellationError {}
        let completed = CompletionFlag()
        let cleanup = Task.detached {
            try await scheduler.cancelAndAwaitSelfCheckCleanup(requestIDs: ["probe"])
            await completed.markComplete()
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let finishedBeforeAcknowledgement = await completed.isComplete
        let quiescentBeforeAcknowledgement = await scheduler.isQuiescentForNativeMTPProbe()
        XCTAssertFalse(finishedBeforeAcknowledgement)
        XCTAssertFalse(quiescentBeforeAcknowledgement)
        await backend.acknowledgeCancellation()
        try await cleanup.value
        let quiescent = await scheduler.isQuiescentForNativeMTPProbe()
        XCTAssertTrue(quiescent)
        let next = try await scheduler.submit(.init(id: "next", conversationKey: "", promptTokens: [1], maxOutputTokens: 1))
        XCTAssertEqual(next.terminalStatus, .length, "cleanup must not permanently drain the scheduler")
    }

    func testSelfCheckBackendCancellationThenNewAdmissionsSucceed() async throws {
        let backend = LatchingCancellationBackend()
        let scheduler = try await makeScheduler(maxActiveRows: 2, backend: backend)
        let probe = Task {
            try await scheduler.submit(.init(
                id: "probe", conversationKey: "", promptTokens: [1], maxOutputTokens: 2
            ))
        }
        try await eventually { await backend.probeIsDecoding() }
        probe.cancel()
        do {
            _ = try await probe.value
            XCTFail("expected canceled submit")
        } catch is CancellationError {}

        try await scheduler.cancelAndAwaitSelfCheckCleanup(requestIDs: ["probe"])
        let cancellations = await backend.cancellationCount()
        XCTAssertEqual(cancellations, 1, "the probe must exercise backend cancellation")
        let rearmed = await backend.isRearmed()
        XCTAssertTrue(rearmed, "the barrier must clear its cancellation latch")

        async let first = scheduler.submit(.init(
            id: "first", conversationKey: "", promptTokens: [2], maxOutputTokens: 2
        ))
        async let second = scheduler.submit(.init(
            id: "second", conversationKey: "", promptTokens: [3], maxOutputTokens: 2
        ))
        let results = try await [first, second]
        XCTAssertEqual(results.map(\.terminalStatus), [.length, .length])
        try await eventually { await scheduler.isQuiescentForNativeMTPProbe() }
    }

    // A request that is admitted to the queue but never reaches a slot inside
    // the deadline is rejected pre-admission: distinct error, non-settling, no
    // retained terminal result, no leaked waiter.
    func testAC25QueueWaitDeadlineRejectsUnadmittedRequestAndLeavesNoState() async throws {
        let gate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["held": [1], "late": [2]], prefillGate: gate)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            queueLimit: 4,
            queueWaitTimeoutNanoseconds: 150_000_000,
            backend: backend
        )

        let held = Task {
            try await scheduler.submit(.init(
                id: "held",
                conversationKey: "",
                promptTokens: [1, 11],
                maxOutputTokens: 1
            ))
        }
        try await eventually { await backend.prefillCallCount() == 1 }

        do {
            _ = try await scheduler.submit(.init(
                id: "late",
                conversationKey: "",
                promptTokens: [2, 22],
                maxOutputTokens: 1
            ))
            XCTFail("expected queue-wait timeout")
        } catch ContinuousBatchSchedulerError.queueWaitTimedOut {
            // expected — and specifically not `.backpressure`: the queue had room.
        }

        let afterTimeout = await scheduler.metrics()
        XCTAssertTrue(afterTimeout.diagnostics.contains(.queueWaitTimedOut))
        XCTAssertFalse(afterTimeout.diagnostics.contains(.backpressureRejected))
        XCTAssertEqual(afterTimeout.waitingCount, 0)
        // Only the still-running held row keeps a waiter; the expired one is gone.
        XCTAssertEqual(afterTimeout.attachedWaiters, 1)
        // Non-settling: the expired request produced no terminal result at all,
        // so it can never be replayed or settled.
        XCTAssertEqual(afterTimeout.retainedTerminalResults, 0)
        let prefillCalls = await backend.prefillCallCount()
        XCTAssertEqual(prefillCalls, 1)

        await gate.open()
        let heldResult = try await held.value
        XCTAssertEqual(heldResult.terminalStatus, .length)
        // The expired request never occupied a slot, so the held row keeps the
        // only reservation and releases it normally.
        let afterDrain = await scheduler.metrics()
        XCTAssertEqual(afterDrain.slotsFree, afterDrain.slotsTotal)
    }

    // The deadline bounds queue wait only: a request that reaches a slot in
    // time is unaffected by a short timeout.
    func testAC25QueueWaitDeadlineDoesNotExpireAdmittedRows() async throws {
        let backend = ScriptedBackend(scripts: ["admitted": [7, 8]])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            queueLimit: 2,
            queueWaitTimeoutNanoseconds: 100_000_000,
            backend: backend
        )

        let result = try await scheduler.submit(.init(
            id: "admitted",
            conversationKey: "",
            promptTokens: [1, 2],
            maxOutputTokens: 2
        ))
        XCTAssertEqual(result.outputTokens, [7, 8])
        let metrics = await scheduler.metrics()
        XCTAssertFalse(metrics.diagnostics.contains(.queueWaitTimedOut))
    }

    // A timeout task that wakes while its request is out of `waiting` for an
    // admission attempt must not consume the deadline. `late` is parked inside
    // the backend's retained-cache install — removed from `waiting`, present
    // in `admittingRequests` — while its deadline passes; admission then fails
    // `capacityExceeded` and re-queues it. The original absolute deadline has
    // to survive that round trip and expire the request, or the bounded wait
    // silently becomes unbounded again.
    func testAC25StaleQueueWaitTimeoutDuringAdmissionKeepsTheDeadline() async throws {
        let holdInstall = AsyncGate()
        let lateInstall = AsyncGate()
        let bridge = HeadlessRetainedCacheBridge()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let retainedHold = try await makeRetainedSequence(
            allocator: allocator,
            conversationKey: "conversation-hold",
            initialCapacityTokens: 8,
            maxLogicalTokens: 8,
            initialTokens: 3
        )
        let retainedLate = try await makeRetainedSequence(
            allocator: allocator,
            conversationKey: "conversation-late",
            initialCapacityTokens: 8,
            maxLogicalTokens: 8,
            initialTokens: 3
        )
        let backend = ScriptedBackend(
            scripts: ["hold": [10, 11, 12, 13, 14, 15], "late": [20]],
            retainedInstallGates: ["hold": holdInstall, "late": lateInstall],
            // Raised on every admission attempt for `late`, so the request is
            // re-queued rather than admitted however often the pump retries.
            retainedInstallErrors: [
                "late": PagedKVAllocatorError.capacityExceeded(requiredBlocks: 2, availableBlocks: 0) as any Error,
            ]
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            maxPromptChunkTokens: 4,
            queueWaitTimeoutNanoseconds: 600_000_000,
            maxPrefillRowsPerIteration: 2,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: bridge
        )

        let hold = Task {
            try await scheduler.submit(.init(
                id: "hold",
                conversationKey: "conversation-hold",
                promptTokens: Array(0..<5),
                maxOutputTokens: 6,
                temperature: 0.0,
                topP: 1.0,
                cachedPromptTokens: 3,
                retainedPagedKVSequence: retainedHold
            ))
        }
        try await eventually { await backend.retainedInstallAttempts()["hold"] == 1 }

        let late = Task {
            try await scheduler.submit(.init(
                id: "late",
                conversationKey: "conversation-late",
                promptTokens: Array(10..<15),
                maxOutputTokens: 1,
                temperature: 0.0,
                topP: 1.0,
                cachedPromptTokens: 3,
                retainedPagedKVSequence: retainedLate
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }

        // Releasing `hold` lets the same admit loop reach `late`, which then
        // parks inside its own install.
        await holdInstall.open()
        try await eventually { await backend.retainedInstallAttempts()["late"] == 1 }
        let duringAdmission = await scheduler.metrics()
        XCTAssertEqual(duringAdmission.waitingCount, 0, "`late` must be out of `waiting`, mid-admission")

        // The deadline elapses here, with `late` mid-admission. The armed
        // timeout task cancels out, so drive the stale wake explicitly: this
        // is the timeout task that already woke when `suspendQueueWaitTimeout`
        // cancelled it, reaching the actor with the request no longer queued.
        try await Task.sleep(nanoseconds: 900_000_000)
        await scheduler.expireQueueWait(requestID: "late")

        // Admission now fails `capacityExceeded` and re-queues `late`.
        await lateInstall.open()

        do {
            _ = try await late.value
            XCTFail("expected the original queue-wait deadline to still expire the request")
        } catch ContinuousBatchSchedulerError.queueWaitTimedOut {
            // expected: the re-queued request kept its absolute deadline.
        }

        let metrics = await scheduler.metrics()
        XCTAssertTrue(metrics.diagnostics.contains(.queueWaitTimedOut))
        XCTAssertEqual(metrics.waitingCount, 0)

        let heldResult = try await hold.value
        XCTAssertEqual(heldResult.outputTokens, [10, 11, 12, 13, 14, 15])
    }

    // SPEC-038 AC-25: a queue-wait expiry runs nothing and settles nothing, so
    // the durable replay claim taken at submit is released. A client that
    // honours `retryable: true` and re-sends the same `X-Request-ID` must be
    // able to run, not collect a 409 for work that never happened.
    // SPEC-038 AC-25: an overdue request must never be admitted, even when its
    // timeout task has not run yet. The hook cancels the timer but keeps the
    // absolute deadline, so admission itself has to expire the request.
    func testAC25OverdueRequestIsExpiredAtAdmissionEvenIfItsTimerHasNotRun() async throws {
        let gate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["held": [1], "late": [2]],
            prefillGate: gate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            queueLimit: 4,
            queueWaitTimeoutNanoseconds: 150_000_000,
            backend: backend
        )
        let held = Task {
            try await scheduler.submit(.init(id: "held", conversationKey: "", promptTokens: [1, 11], maxOutputTokens: 1))
        }
        try await eventually { await backend.prefillCallCount() == 1 }
        let late = Task {
            try await scheduler.submit(.init(id: "late", conversationKey: "", promptTokens: [2, 22], maxOutputTokens: 1))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }

        await scheduler.cancelQueueWaitTimerForTest(requestID: "late")
        try await Task.sleep(nanoseconds: 300_000_000)
        let queued = await scheduler.metrics().waitingCount
        XCTAssertEqual(queued, 1, "with its timer cancelled, `late` is still queued and now overdue")

        // Freeing the slot sends the pump to admission with `late` overdue.
        await gate.open()
        _ = try await held.value
        do {
            _ = try await late.value
            XCTFail("an overdue request must not be admitted")
        } catch ContinuousBatchSchedulerError.queueWaitTimedOut {
            // expected
        }
        let prefills = await backend.prefillCallCount()
        XCTAssertEqual(prefills, 1, "`late` must never reach prefill")
    }

    // SPEC-038 AC-25: a request with a free slot of its own that waits only
    // while an earlier row's long prefill runs is not behind a saturated
    // batch. Its admission clock restarts instead of expiring, and it runs
    // once that prefill finishes.
    func testAC25WaitBehindLongPrefillWithFreeSlotDoesNotExpire() async throws {
        let gate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["long": [1], "next": [2]],
            prefillGate: gate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            queueLimit: 4,
            queueWaitTimeoutNanoseconds: 150_000_000,
            backend: backend
        )
        let long = Task {
            try await scheduler.submit(.init(id: "long", conversationKey: "", promptTokens: [1, 11], maxOutputTokens: 1))
        }
        try await eventually { await backend.prefillCallCount() == 1 }
        let next = Task {
            try await scheduler.submit(.init(id: "next", conversationKey: "", promptTokens: [2, 22], maxOutputTokens: 1))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }

        // Several timeout periods pass while `long` is still prefilling.
        try await Task.sleep(nanoseconds: 600_000_000)
        let waiting = await scheduler.metrics()
        XCTAssertEqual(waiting.waitingCount, 1)
        XCTAssertFalse(waiting.diagnostics.contains(.queueWaitTimedOut))

        await gate.open()
        let longResult = try await long.value
        let nextResult = try await next.value
        XCTAssertEqual(longResult.outputTokens, [1])
        XCTAssertEqual(nextResult.outputTokens, [2])
        let after = await scheduler.metrics()
        XCTAssertFalse(after.diagnostics.contains(.queueWaitTimedOut))
    }

    // SPEC-038 AC-25: a long prefill keeps the scheduler busy, so the
    // expiry of the request behind it often runs only after that prefill,
    // on the pass that admits it, while the row ahead decodes. The request
    // still has a free slot of its own and waited only on that prefill, so
    // its clock restarts there too and it runs instead of timing out.
    func testAC25OverdueFreeSlotRequestBehindPrefillIsAdmittedWhileTheRowAheadDecodes() async throws {
        let gate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["long": [1, 1, 1, 1], "next": [2]],
            prefillGate: gate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            queueLimit: 4,
            queueWaitTimeoutNanoseconds: 150_000_000,
            backend: backend
        )
        let long = Task {
            try await scheduler.submit(.init(id: "long", conversationKey: "", promptTokens: [1, 11], maxOutputTokens: 4))
        }
        try await eventually { await backend.prefillCallCount() == 1 }
        let next = Task {
            try await scheduler.submit(.init(id: "next", conversationKey: "", promptTokens: [2, 22], maxOutputTokens: 1))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }

        // The timer never runs during the prefill, so `next` reaches the
        // admission pass overdue, with `long` decoding.
        await scheduler.cancelQueueWaitTimerForTest(requestID: "next")
        try await Task.sleep(nanoseconds: 300_000_000)
        await gate.open()
        let longResult = try await long.value
        let nextResult = try await next.value
        XCTAssertEqual(longResult.outputTokens, [1, 1, 1, 1])
        XCTAssertEqual(nextResult.outputTokens, [2])
        let after = await scheduler.metrics()
        XCTAssertFalse(after.diagnostics.contains(.queueWaitTimedOut))
    }

    // SPEC-049-R010: a privacy-class request through continuous batching
    // writes nothing under the replay-claim store, while its replay claim
    // still guards re-execution in this process. Ordinary requests keep the
    // durable claim.
    func testPrivacyRequestReplayClaimStaysInMemoryAndStillGuardsReplay() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("macprovider-privacy-replay-\(UUID().uuidString)", isDirectory: true)
        let storeURL = root.appendingPathComponent("replay-claims-v1", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = ContinuousBatchRuntimeReplayAuthority(storeURL: storeURL)
        XCTAssertTrue(authority.durableAvailable)
        let private1 = ContinuousBatchSchedulerRequest(
            id: "privacy-1", conversationKey: "", promptTokens: [5, 6], maxOutputTokens: 1,
            ingestProvenance: .privacy
        )

        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            backend: ScriptedBackend(scripts: ["privacy-1": [9]]),
            replayAuthority: authority
        )
        let first = try await scheduler.submit(private1)
        XCTAssertEqual(first.outputTokens, [9])
        XCTAssertEqual(first.settlementDisposition, .eligibleOwner)
        XCTAssertEqual(Self.storeFiles(root), [], "a privacy-class claim must not reach the disk")
        let replay = try await scheduler.submit(private1)
        XCTAssertEqual(replay.settlementDisposition, .nonSettlingReplay)

        // A rebuilt scheduler in the same process (warm swap) has no local
        // result cache; the in-memory claim still refuses re-execution.
        let rebuiltBackend = ScriptedBackend(scripts: ["privacy-1": [9]])
        let rebuilt = try await makeScheduler(
            maxActiveRows: 1,
            backend: rebuiltBackend,
            replayAuthority: authority
        )
        do {
            _ = try await rebuilt.submit(private1)
            XCTFail("a same-process replay of a privacy request must not re-execute")
        } catch ContinuousBatchSchedulerError.idempotencyWindowExpired {
            // expected
        }
        do {
            _ = try await rebuilt.submit(ContinuousBatchSchedulerRequest(
                id: "privacy-1", conversationKey: "", promptTokens: [5, 7], maxOutputTokens: 1,
                ingestProvenance: .privacy
            ))
            XCTFail("a same-ID privacy request with another body must be refused")
        } catch ContinuousBatchSchedulerError.duplicateRequestMismatch {
            // expected
        }
        let rebuiltPrefills = await rebuiltBackend.prefillCallCount()
        XCTAssertEqual(rebuiltPrefills, 0)

        // An ordinary request on the same scheduler still takes a durable claim.
        let ordinary = try await rebuilt.submit(ContinuousBatchSchedulerRequest(
            id: "ordinary-1", conversationKey: "", promptTokens: [1, 2], maxOutputTokens: 1,
            ingestProvenance: .relay
        ))
        XCTAssertEqual(ordinary.settlementDisposition, .eligibleOwner)
        XCTAssertEqual(Self.claimFiles(root).count, 1, "exactly the ordinary claim is on disk")
        let restarted = ContinuousBatchRuntimeReplayAuthority(storeURL: storeURL)
        XCTAssertEqual(try restarted.claim(ContinuousBatchSchedulerReplayKey(
            requestID: "ordinary-1",
            fingerprintSHA256: try XCTUnwrap(Self.storedFingerprint(root))
        )), .duplicateSameRequest, "the ordinary claim survives a restart unchanged")
    }

    func testRuntimeReplayAuthorityKeepsPrivacyClaimsOffDisk() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("macprovider-privacy-authority-\(UUID().uuidString)", isDirectory: true)
        let storeURL = root.appendingPathComponent("replay-claims-v1", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertFalse(ContinuousBatchRuntimeReplayAuthority.persistsClaim(for: .privacy))
        for provenance in KVIngestProvenance.allCases {
            XCTAssertEqual(
                ContinuousBatchRuntimeReplayAuthority.persistsClaim(for: provenance),
                provenance != .privacy,
                "\(provenance)"
            )
        }
        func key(_ id: String, _ byte: UInt8, _ provenance: KVIngestProvenance) -> ContinuousBatchSchedulerReplayKey {
            ContinuousBatchSchedulerReplayKey(
                requestID: id,
                fingerprintSHA256: Data(repeating: byte, count: 32),
                ingestProvenance: provenance
            )
        }
        let authority = ContinuousBatchRuntimeReplayAuthority(storeURL: storeURL)
        XCTAssertEqual(try authority.claim(key("p", 1, .privacy)), .claimed)
        XCTAssertEqual(try authority.claim(key("p", 1, .privacy)), .duplicateSameRequest)
        XCTAssertEqual(try authority.claim(key("p", 2, .privacy)), .duplicateMismatchedRequest)
        XCTAssertEqual(Self.storeFiles(root), [], "privacy claims take no store lock and write no claim")
        // Cross-class same ID in one process is a duplicate either way, and
        // the ordinary attempt on a privacy-held ID writes nothing.
        XCTAssertEqual(try authority.claim(key("p", 1, .relay)), .duplicateSameRequest)
        XCTAssertEqual(try authority.claim(key("o", 3, .relay)), .claimed)
        XCTAssertEqual(try authority.claim(key("o", 3, .privacy)), .duplicateSameRequest)
        XCTAssertEqual(Self.claimFiles(root).count, 1, "only the ordinary claim is on disk")

        // Release is fingerprint-guarded and memory-only for the privacy class.
        authority.release(key("p", 2, .privacy))
        XCTAssertEqual(try authority.claim(key("p", 1, .privacy)), .duplicateSameRequest)
        authority.release(key("p", 1, .privacy))
        XCTAssertEqual(try authority.claim(key("p", 1, .privacy)), .claimed)

        // Nothing privacy-derived survives a restart; the ordinary claim does.
        let restarted = ContinuousBatchRuntimeReplayAuthority(storeURL: storeURL)
        XCTAssertEqual(try restarted.claim(key("p", 1, .privacy)), .claimed)
        XCTAssertEqual(try restarted.claim(key("o", 3, .relay)), .duplicateSameRequest)
        XCTAssertEqual(Self.claimFiles(root).count, 1)
    }

    // The in-memory privacy claims are bounded: the oldest live claim is
    // dropped first, a released claim's stale order entry never evicts a
    // newer claim, and ordinary claims are unaffected.
    func testRuntimeReplayAuthorityBoundsPrivacyClaims() throws {
        func key(_ id: String, _ provenance: KVIngestProvenance = .privacy) -> ContinuousBatchSchedulerReplayKey {
            ContinuousBatchSchedulerReplayKey(
                requestID: id, fingerprintSHA256: Data(repeating: 7, count: 32), ingestProvenance: provenance)
        }
        let authority = ContinuousBatchRuntimeReplayAuthority(storeURL: nil, processOnlyClaimLimit: 2)
        XCTAssertEqual(try authority.claim(key("a")), .claimed)
        XCTAssertEqual(try authority.claim(key("b")), .claimed)
        authority.release(key("a"))
        XCTAssertEqual(try authority.claim(key("a")), .claimed)
        XCTAssertEqual(try authority.claim(key("c")), .claimed)
        // "b" was the oldest live claim; "a" (re-claimed) and "c" remain.
        XCTAssertEqual(try authority.claim(key("a")), .duplicateSameRequest)
        XCTAssertEqual(try authority.claim(key("c")), .duplicateSameRequest)
        XCTAssertEqual(try authority.claim(key("b")), .claimed)
        for index in 0 ..< 50 {
            XCTAssertEqual(try authority.claim(key("bulk-\(index)")), .claimed)
            authority.release(key("bulk-\(index)"))
        }
        XCTAssertEqual(try authority.claim(key("o", .relay)), .claimed)
        XCTAssertEqual(try authority.claim(key("o", .relay)), .duplicateSameRequest)
    }

    // A same-ID request of the other persistence class never attaches to the
    // canonical row: it is a mismatch, and the row runs once.
    func testSameIDOtherClassIsMismatchNotAttach() async throws {
        let backend = ScriptedBackend(scripts: ["shared-id": [4]])
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
        let ordinary = try await scheduler.submit(ContinuousBatchSchedulerRequest(
            id: "shared-id", conversationKey: "", promptTokens: [3, 4], maxOutputTokens: 1,
            ingestProvenance: .relay
        ))
        XCTAssertEqual(ordinary.outputTokens, [4])
        do {
            _ = try await scheduler.submit(ContinuousBatchSchedulerRequest(
                id: "shared-id", conversationKey: "", promptTokens: [3, 4], maxOutputTokens: 1,
                ingestProvenance: .privacy
            ))
            XCTFail("a privacy request must not attach to an ordinary row")
        } catch ContinuousBatchSchedulerError.duplicateRequestMismatch {
            // expected
        }
        let prefills = await backend.prefillCallCount()
        XCTAssertEqual(prefills, 1)
    }

    // SPEC-038 AC-25 for the privacy class: the queue-wait release reaches the
    // in-memory claim, so a same-ID retry is admitted, and nothing is on disk.
    func testPrivacyQueueWaitTimeoutReleasesInMemoryClaim() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("macprovider-privacy-ac25-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = ContinuousBatchRuntimeReplayAuthority(
            storeURL: root.appendingPathComponent("replay-claims-v1", isDirectory: true))
        let gate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["held": [1], "late": [2]], prefillGate: gate)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            queueLimit: 4,
            queueWaitTimeoutNanoseconds: 150_000_000,
            backend: backend,
            replayAuthority: authority
        )
        let held = Task {
            try await scheduler.submit(.init(
                id: "held", conversationKey: "", promptTokens: [1, 11], maxOutputTokens: 1,
                ingestProvenance: .privacy
            ))
        }
        try await eventually { await backend.prefillCallCount() == 1 }
        let late = ContinuousBatchSchedulerRequest(
            id: "late", conversationKey: "", promptTokens: [2, 22], maxOutputTokens: 1,
            ingestProvenance: .privacy
        )
        do {
            _ = try await scheduler.submit(late)
            XCTFail("expected queue-wait timeout")
        } catch ContinuousBatchSchedulerError.queueWaitTimedOut {
            // expected
        }
        await gate.open()
        _ = try await held.value
        let retry = try await scheduler.submit(late)
        XCTAssertEqual(retry.outputTokens, [2])
        XCTAssertEqual(Self.storeFiles(root), [])
    }

    private static func claimFiles(_ root: URL) -> [String] {
        storeFiles(root).filter { $0.hasSuffix(".json") }
    }

    /// Absolute path of every regular file under `root` (claims and the
    /// store lock), sorted.
    private static func storeFiles(_ root: URL) -> [String] {
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return [] }
        return enumerator.compactMap { item -> String? in
            guard let url = item as? URL,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { return nil }
            return url.path
        }.sorted()
    }

    private static func storedFingerprint(_ root: URL) -> Data? {
        guard let path = claimFiles(root).first,
              let data = FileManager.default.contents(atPath: path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hex = object["fingerprint_sha256"] as? String
        else { return nil }
        var bytes = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    func testAC25QueueWaitTimeoutReleasesTheReplayClaimSoTheSameIDCanRetry() async throws {
        let gate = AsyncGate()
        let authority = TestReplayAuthority()
        let backend = ScriptedBackend(
            scripts: ["held": [1], "late": [2]],
            prefillGate: gate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            queueLimit: 4,
            queueWaitTimeoutNanoseconds: 150_000_000,
            backend: backend,
            replayAuthority: authority
        )

        let held = Task {
            try await scheduler.submit(.init(
                id: "held",
                conversationKey: "",
                promptTokens: [1, 11],
                maxOutputTokens: 1
            ))
        }
        try await eventually { await backend.prefillCallCount() == 1 }

        do {
            _ = try await scheduler.submit(.init(
                id: "late",
                conversationKey: "",
                promptTokens: [2, 22],
                maxOutputTokens: 1
            ))
            XCTFail("expected queue-wait timeout")
        } catch ContinuousBatchSchedulerError.queueWaitTimedOut {
            // expected
        }
        XCTAssertEqual(authority.released(), ["late"])

        await gate.open()
        _ = try await held.value

        // The same request ID, same body: the retry the 503 advertised.
        let retry = try await scheduler.submit(.init(
            id: "late",
            conversationKey: "",
            promptTokens: [2, 22],
            maxOutputTokens: 1
        ))
        XCTAssertEqual(retry.outputTokens, [2])
        XCTAssertEqual(retry.terminalStatus, .length)
    }

    // SPEC-038 AC-25 (F-5): the 503 fallback in `carriedCodeStatus` is a
    // runtime safety net, not the classification. Every code the scheduler
    // can carry to the buyer is listed explicitly, so a new serve-path code
    // fails this test instead of silently inheriting 503.
    func testEveryCarriedSchedulerCodeIsClassified() throws {
        let source = try String(contentsOf: Self.schedulerSourceURL, encoding: .utf8)
        let pattern = "ContinuousBatchSchedulerError\\s*\\.\\s*(?:unsupported|requestFailed)\\s*\\(\\s*\"([a-z0-9_]+)\"\\s*\\)"
        let regex = try NSRegularExpression(pattern: pattern)
        let matches = regex.matches(
            in: source,
            range: NSRange(source.startIndex..<source.endIndex, in: source)
        )
        let codes = Set(matches.compactMap { match -> String? in
            guard let range = Range(match.range(at: 1), in: source) else { return nil }
            return String(source[range])
        })
        XCTAssertFalse(codes.isEmpty, "the code-literal scan matched nothing; the pattern has rotted")
        for code in codes.sorted() {
            XCTAssertNotNil(
                ContinuousBatchSchedulerError.carriedCodeStatuses[code],
                "\(code) is thrown by the scheduler but has no explicit status classification"
            )
        }
        // Codes carried through a variable (`localCapabilityReason`) are not
        // literals at the throw site, so they are asserted by name here.
        for code in ["local_paged_kv_descriptor_mismatch", "moe_promotion_evidence_unavailable"] {
            XCTAssertNotNil(ContinuousBatchSchedulerError.carriedCodeStatuses[code], code)
        }
    }

    private static var schedulerSourceURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // macprovider-cliTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // phase3-binary
            .appendingPathComponent("Sources/macprovider-cli/ContinuousBatchScheduler.swift")
    }

    func testSchedulerContractBoundedFCFSQueueRejectsAtBackpressureLimit() async throws {
        let gate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["r1": [1], "r2": [2]], prefillGate: gate)
        let scheduler = try await makeScheduler(maxActiveRows: 1, queueLimit: 1, backend: backend)
        XCTAssertEqual(scheduler.queueLimit, 1)

        let first = Task {
            try await scheduler.submit(.init(id: "r1", conversationKey: "", promptTokens: [1, 11], maxOutputTokens: 1))
        }
        try await eventually { await backend.prefillCallCount() == 1 }
        let second = Task {
            try await scheduler.submit(.init(id: "r2", conversationKey: "", promptTokens: [2, 22], maxOutputTokens: 1))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }

        do {
            _ = try await scheduler.submit(.init(id: "r3", conversationKey: "", promptTokens: [3], maxOutputTokens: 1))
            XCTFail("expected queue backpressure")
        } catch ContinuousBatchSchedulerError.backpressure {
            // expected
        }

        await gate.open()
        _ = try await first.value
        _ = try await second.value
        let prefillOrder = await backend.prefillOrder()
        XCTAssertEqual(prefillOrder, [["r1"], ["r2"]])
        let metrics = await scheduler.metrics()
        XCTAssertTrue(metrics.diagnostics.contains(.backpressureRejected))
    }

    func testAC3CancellationIsIdempotentAndLeavesHealthyRowRunning() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(scripts: [
            "cancel": [1, 2, 3],
            "healthy": [8, 9],
        ], decodeGate: decodeGate)
        let scheduler = try await makeScheduler(maxActiveRows: 2, backend: backend)

        let cancelled = Task {
            try await scheduler.submit(.init(id: "cancel", conversationKey: "", promptTokens: [1], maxOutputTokens: 3))
        }
        let healthy = Task {
            try await scheduler.submit(.init(id: "healthy", conversationKey: "", promptTokens: [2], maxOutputTokens: 2))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        await scheduler.cancel(requestID: "cancel")
        await scheduler.cancel(requestID: "cancel")
        await decodeGate.open()

        let cancelledResult = try await cancelled.value
        let healthyResult = try await healthy.value

        XCTAssertEqual(cancelledResult.terminalStatus, .cancelled)
        XCTAssertEqual(cancelledResult.completionTokens, 0)
        XCTAssertEqual(cancelledResult.outputTokens, [])
        XCTAssertEqual(healthyResult.outputTokens, [8, 9])
        XCTAssertNil(healthyResult.errorCode)
        XCTAssertEqual(healthyResult.terminalStatus, .length)
    }

    func testAC17AC24MidDecodeAllocatorExtensionFailureFailsOnlyThatRowAndReleasesBlocks() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(scripts: [
            "a-healthy": [8, 9, 10, 11, 12, 13],
            "z-fail": [2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13],
        ], decodeGate: decodeGate)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 8, maxPhysicalBlocks: 2)
        let scheduler = ContinuousBatchScheduler(
            configuration: Self.configuration(
                descriptor: Self.descriptor(blockSizeTokens: 8, maxPhysicalBlocks: 2),
                maxActiveRows: 2,
                decodeHeadroomTokens: 1
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        let healthy = Task {
            try await scheduler.submit(.init(
                id: "a-healthy",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 6
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        let failing = Task {
            try await scheduler.submit(.init(
                id: "z-fail",
                conversationKey: "",
                promptTokens: [2, 3, 4, 5, 6, 7, 8],
                maxOutputTokens: 12
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let firstResult = try await healthy.value
        let secondResult = try await failing.value

        XCTAssertEqual(firstResult.terminalStatus, .length)
        XCTAssertEqual(firstResult.outputTokens, [8, 9, 10, 11, 12, 13])
        XCTAssertEqual(secondResult.terminalStatus, .requestFailed)
        XCTAssertEqual(secondResult.errorCode, "continuous_batching_block_extension_failed")
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocks, 2)
        let metrics = await scheduler.metrics()
        XCTAssertTrue(metrics.diagnostics.contains(.localExtensionFailed))
    }

    /// SPEC-038 FR-CB1 / FR-CB17 (v0.3.68): when concurrent rows exhaust the
    /// shared paged pool, deadlock prefers a victim with no buyer-visible
    /// output (`outputTokens.isEmpty`), parks it in `preemptedRows`, and
    /// resumes it once blocks free without duplicating emitted output.
    func testExtensionCapacityDeadlockPreemptsDeterministicallyAndCompletesWithoutError() async throws {
        let decodeGate = AsyncGate()
        let zRecorder = TokenEventRecorder()
        let backend = ScriptedBackend(scripts: [
            "a-healthy": [8, 9, 10, 11, 12, 13, 14, 15, 16, 17],
            "z-preempt": [2, 3, 4, 5],
        ], decodeGate: decodeGate)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 8, maxPhysicalBlocks: 2)
        let scheduler = ContinuousBatchScheduler(
            configuration: Self.configuration(
                descriptor: Self.descriptor(blockSizeTokens: 8, maxPhysicalBlocks: 2),
                maxActiveRows: 2,
                decodeHeadroomTokens: 1
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        let healthy = Task {
            try await scheduler.submit(.init(
                id: "a-healthy",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 10
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        // Tokens `[2, 3]` are buffered as a prefix of stop sequence `[2, 3, 99]`,
        // so `z-preempt` has no buyer-visible output yet when its second decode
        // step needs a second 8-token block and deadlock strikes.
        let preempted = Task {
            try await scheduler.submit(
                .init(
                    id: "z-preempt",
                    conversationKey: "",
                    promptTokens: [2, 3, 4, 5, 6, 7, 8],
                    maxOutputTokens: 4,
                    stopTokenSequences: [[2, 3, 99]]
                ),
                tokenSink: { zRecorder.append($0) }
            )
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let aResult = try await healthy.value
        let zResult = try await preempted.value

        XCTAssertEqual(aResult.terminalStatus, .length)
        XCTAssertEqual(aResult.outputTokens, [8, 9, 10, 11, 12, 13, 14, 15, 16, 17])
        XCTAssertEqual(zResult.terminalStatus, .length)
        XCTAssertEqual(zResult.outputTokens, [2, 3, 4, 5])
        XCTAssertEqual(zRecorder.events().map(\.token), [2, 3, 4, 5])
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocks, 2)
        let metrics = await scheduler.metrics()
        XCTAssertTrue(metrics.diagnostics.contains(.extensionSuspended))
        XCTAssertTrue(metrics.diagnostics.contains(.rowPreempted))
        XCTAssertFalse(metrics.diagnostics.contains(.localExtensionFailed))
    }

    /// SPEC-038 FR-CB17 (v0.3.68): when two rows outgrow the pool and every
    /// active row has already streamed buyer-visible output, the newest row
    /// fails at once with `continuous_batching_pool_capacity_preempted` instead
    /// of being parked past the gateway's content-idle timeout.
    func testDeadlockWithAllRowsHavingOutputFailsNewestAtOnceWithoutParking() async throws {
        let decodeGate = AsyncGate()
        let zRecorder = TokenEventRecorder()
        let backend = ScriptedBackend(scripts: [
            "a-healthy": [8, 9, 10, 11, 12, 13, 14, 15, 16, 17],
            "z-streamed": [2, 3, 4, 5],
        ], decodeGate: decodeGate)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 8, maxPhysicalBlocks: 2)
        let scheduler = ContinuousBatchScheduler(
            configuration: Self.configuration(
                descriptor: Self.descriptor(blockSizeTokens: 8, maxPhysicalBlocks: 2),
                maxActiveRows: 2,
                decodeHeadroomTokens: 1
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        let healthy = Task {
            try await scheduler.submit(.init(
                id: "a-healthy",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 10
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        let streamed = Task {
            try await scheduler.submit(
                .init(
                    id: "z-streamed",
                    conversationKey: "",
                    promptTokens: [2, 3, 4, 5, 6, 7, 8],
                    maxOutputTokens: 4
                ),
                tokenSink: { zRecorder.append($0) }
            )
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let aResult = try await healthy.value
        let zResult = try await streamed.value

        XCTAssertEqual(aResult.terminalStatus, .length)
        XCTAssertEqual(aResult.outputTokens, [8, 9, 10, 11, 12, 13, 14, 15, 16, 17])
        XCTAssertEqual(zResult.terminalStatus, .requestFailed)
        XCTAssertEqual(zResult.errorCode, "continuous_batching_pool_capacity_preempted")
        XCTAssertEqual(zRecorder.events().map(\.token), [2, 3])
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocks, 2)
        let metrics = await scheduler.metrics()
        XCTAssertTrue(metrics.diagnostics.contains(.extensionSuspended))
        XCTAssertTrue(metrics.diagnostics.contains(.localExtensionFailed))
        XCTAssertFalse(metrics.diagnostics.contains(.rowPreempted))
    }

    /// SPEC-038 FR-CB1 / FR-CB11 (v0.3.68): N rows with omitted `max_tokens`
    /// (`maxOutputTokens = context - prompt`) admit and decode concurrently
    /// against the exact paged pool `serve` constructs (`C + (N - 1) x 4,000`).
    func testOmittedMaxTokensAdmitsConcurrentlyAgainstServePagedPool() async throws {
        let cases: [(context: Int, rows: Int)] = [
            (context: 46_319, rows: 2),
            (context: 200_000, rows: 4),
        ]
        for entry in cases {
            let poolTokens = AutotuneModelContextCap.pagedPoolTokens(
                contextTokens: entry.context,
                rows: entry.rows
            )
            let pagedConfig = PagedKVConfig.defaults().sizedToCover(contextTokens: poolTokens)
            let descriptor = Self.descriptor(
                blockSizeTokens: pagedConfig.blockSizeTokens,
                maxPhysicalBlocks: pagedConfig.maxPhysicalBlocks
            )
            let allocator = try PagedKVBlockAllocator(
                blockSizeTokens: pagedConfig.blockSizeTokens,
                maxPhysicalBlocks: pagedConfig.maxPhysicalBlocks
            )
            let decodeGate = AsyncGate()
            var scripts: [String: [Int]] = [:]
            for idx in 0..<entry.rows {
                scripts["row-\(idx)"] = [10, 11, 12]
            }
            let backend = ScriptedBackend(scripts: scripts, decodeGate: decodeGate)
            let scheduler = ContinuousBatchScheduler(
                configuration: ContinuousBatchSchedulerConfiguration(
                    descriptor: descriptor,
                    tuple: Self.tuple(),
                    maxActiveRows: entry.rows,
                    decodeHeadroomTokens: 4,
                    maxPrefillRowsPerIteration: entry.rows,
                    maxPromptChunkTokens: 16,
                    maxRequestTokens: entry.context,
                    snapshot: ContinuousBatchSchedulerSnapshot(
                        modelID: Self.modelID,
                        modelSHA256: Self.modelSHA,
                        weightsGeneration: 3
                    )
                ),
                allocator: allocator,
                backend: backend,
                replayAuthority: TestReplayAuthority()
            )

            let prompt = [1, 2, 3, 4]
            let omittedMaxOutput = entry.context - prompt.count
            let firstTask = Task {
                try await scheduler.submit(.init(
                    id: "row-0",
                    conversationKey: "",
                    promptTokens: prompt,
                    maxOutputTokens: omittedMaxOutput,
                    stopTokenSequences: [[12]],
                    modelStopTokenIDs: [12]
                ))
            }
            try await eventually { await backend.decodeCallCount() == 1 }
            var peerTasks: [Task<ContinuousBatchSchedulerResult, Error>] = []
            for idx in 1..<entry.rows {
                let id = "row-\(idx)"
                peerTasks.append(Task {
                    try await scheduler.submit(.init(
                        id: id,
                        conversationKey: "",
                        promptTokens: prompt,
                        maxOutputTokens: omittedMaxOutput,
                        stopTokenSequences: [[12]],
                        modelStopTokenIDs: [12]
                    ))
                })
            }
            let expectedWaiting = entry.rows - 1
            try await eventually { await scheduler.metrics().waitingCount == expectedWaiting }
            await decodeGate.open()

            var results = [try await firstTask.value]
            for task in peerTasks {
                results.append(try await task.value)
            }
            for result in results {
                XCTAssertEqual(result.terminalStatus, .stop)
                XCTAssertEqual(result.outputTokens, [10, 11])
            }
            let metrics = await scheduler.metrics()
            XCTAssertEqual(
                metrics.maxObservedBatchDepth,
                entry.rows,
                "omitted max_tokens must not serialize CB for \(entry.rows)x\(entry.context)"
            )
            let freeBlocks = await allocator.freeBlockCount()
            XCTAssertEqual(freeBlocks, pagedConfig.maxPhysicalBlocks)
        }
    }

    /// SPEC-038 FR-CB17 (v0.3.68): preemption is bounded by
    /// `maxPreemptionsPerRow`; when every deadlocked row hits the bound, the
    /// newest row fails closed deterministically so the rest progress.
    func testPreemptionBoundFailsClosedDeterministically() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(scripts: [
            "a-healthy": [8, 9, 10, 11, 12, 13, 14, 15, 16, 17],
            "z-bound": [2, 3, 4, 5],
        ], decodeGate: decodeGate)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 8, maxPhysicalBlocks: 2)
        let scheduler = ContinuousBatchScheduler(
            configuration: ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(blockSizeTokens: 8, maxPhysicalBlocks: 2),
                tuple: Self.tuple(),
                maxActiveRows: 2,
                decodeHeadroomTokens: 1,
                maxPrefillRowsPerIteration: 1,
                maxPromptChunkTokens: 2,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID,
                    modelSHA256: Self.modelSHA,
                    weightsGeneration: 3
                ),
                maxPreemptionsPerRow: 0
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        let healthy = Task {
            try await scheduler.submit(.init(
                id: "a-healthy",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 10
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        let bounded = Task {
            try await scheduler.submit(.init(
                id: "z-bound",
                conversationKey: "",
                promptTokens: [2, 3, 4, 5, 6, 7, 8],
                maxOutputTokens: 4,
                stopTokenSequences: [[2, 3, 99]]
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let aResult = try await healthy.value
        let zResult = try await bounded.value

        XCTAssertEqual(aResult.terminalStatus, .length)
        XCTAssertEqual(aResult.outputTokens, [8, 9, 10, 11, 12, 13, 14, 15, 16, 17])
        XCTAssertEqual(zResult.terminalStatus, .requestFailed)
        XCTAssertEqual(zResult.errorCode, "continuous_batching_pool_capacity_preempted")
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocks, 2)
        let metrics = await scheduler.metrics()
        XCTAssertTrue(metrics.diagnostics.contains(.localExtensionFailed))
        XCTAssertFalse(metrics.diagnostics.contains(.rowPreempted))
    }

    /// SPEC-038 FR-CB17 (v0.3.68): a reattached cached-turn row reserves no
    /// extra blocks at reattach; when extending its suffix hits
    /// `capacityExceeded` while a peer occupies the last free block, the
    /// no-output reattached row suspends and is preempted on deadlock, then
    /// resumes at `minCapacity` and completes without error.
    func testReattachedCachedTurnRowSuspendsAndPreemptsInsteadOfFailingExtension() async throws {
        let decodeGate = AsyncGate()
        let turn2Recorder = TokenEventRecorder()
        let bridge = HeadlessRetainedCacheBridge()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 3)
        let backend = ScriptedBackend(
            scripts: [
                "turn-1": [10],
                "peer": [21, 22, 23, 24, 25, 26],
                "turn-2": [40, 41],
            ],
            decodeGate: decodeGate
        )
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 3),
            maxActiveRows: 2,
            decodeHeadroomTokens: 1,
            maxPromptChunkTokens: 4,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: bridge
        )

        let turn1 = try await scheduler.submit(.init(
            id: "turn-1",
            conversationKey: "conv:r2m1",
            promptTokens: [1, 2, 3, 4, 5],
            maxOutputTokens: 1,
            temperature: 0.0
        ))
        XCTAssertEqual(turn1.terminalStatus, .length)
        let retained = try XCTUnwrap(turn1.retainedCache)
        await scheduler.acknowledgeRetainedCacheDelivery(retained)
        let cachedTokens = retained.retainedSequence.logicalTokenCount
        XCTAssertGreaterThanOrEqual(cachedTokens, 5)
        XCTAssertLessThan(cachedTokens, 8)
        let freeAfterRetain = await allocator.freeBlockCount()
        XCTAssertEqual(freeAfterRetain, 1)

        // Peer occupies the last free block and pauses on its first decode step.
        let peerTask = Task {
            try await scheduler.submit(.init(
                id: "peer",
                conversationKey: "",
                promptTokens: [20],
                maxOutputTokens: 6
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }

        // Turn 2 reattaches the 2 retained blocks (capacity 8) with 0 free
        // blocks and needs a 3rd block for its 10-token prompt suffix (before
        // any output streams), suspending and then preempting cleanly on deadlock.
        let suffixCount = 10 - cachedTokens
        let turn2Prefix = Array([1, 2, 3, 4, 5, 10].prefix(cachedTokens))
        let turn2Prompt = turn2Prefix + Array(30..<(30 + suffixCount))
        let turn2Task = Task {
            try await scheduler.submit(
                .init(
                    id: "turn-2",
                    conversationKey: "conv:r2m1",
                    promptTokens: turn2Prompt,
                    maxOutputTokens: 2,
                    temperature: 0.0,
                    cachedPromptTokens: cachedTokens,
                    retainedPagedKVSequence: retained.retainedSequence
                ),
                tokenSink: { turn2Recorder.append($0) }
            )
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let peerResult = try await peerTask.value
        let turn2Result = try await turn2Task.value
        if let turn2Retained = turn2Result.retainedCache {
            await scheduler.discardRetainedCache(turn2Retained.retainedSequence, conversationKey: "conv:r2m1")
        }

        XCTAssertEqual(peerResult.terminalStatus, .length)
        XCTAssertEqual(peerResult.outputTokens, [21, 22, 23, 24, 25, 26])
        XCTAssertEqual(turn2Result.terminalStatus, .length)
        XCTAssertEqual(turn2Result.outputTokens, [40, 41])
        XCTAssertEqual(turn2Recorder.events().map(\.token), [40, 41])
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocks, 3)
        let metrics = await scheduler.metrics()
        XCTAssertTrue(metrics.diagnostics.contains(.extensionSuspended))
        XCTAssertTrue(metrics.diagnostics.contains(.rowPreempted))
        XCTAssertFalse(metrics.diagnostics.contains(.localExtensionFailed))
    }

    /// SPEC-038 FR-CB17 (v0.3.68): when an idle cached turn holds retained
    /// paged blocks in `ConversationCache` and a lone growing row hits
    /// `capacityExceeded`, the scheduler evicts the idle retained entry in LRU
    /// order and retries `extend` so the growing row finishes without error.
    func testIdleRetainedCachedTurnReclaimedUnderPoolPressureForLoneGrowingRow() async throws {
        let conversationCache = makeConversationCacheForTest(
            config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900)
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 3)
        let backend = ScriptedBackend(scripts: [
            "turn-1": [10, 11],
            "lone-chat": [22, 23, 24, 25, 26, 27, 28, 29],
        ])
        let scheduler = ContinuousBatchScheduler(
            configuration: ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 3),
                tuple: Self.tuple(),
                maxActiveRows: 2,
                decodeHeadroomTokens: 1,
                maxPrefillRowsPerIteration: 1,
                maxPromptChunkTokens: 4,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID,
                    modelSHA256: Self.modelSHA,
                    weightsGeneration: 3
                )
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority(),
            contiguousCacheBridge: HeadlessRetainedCacheBridge(),
            reclaimIdleRetainedPagedKV: { excluded in
                await conversationCache.evictOldestIdleRetainedPagedKV(excludingKeys: excluded)
            }
        )

        let idleKey = "conv:idle-retained"
        let firstPrompt = [1, 2, 3, 4, 5, 6]
        let begunLease = await conversationCache.begin(
            conversationKey: idleKey,
            incomingTokens: firstPrompt.map(Int32.init),
            modelID: Self.modelID,
            kvBits: nil,
            allowRetainedPagedKVHandoff: true
        )
        let lease = try XCTUnwrap(begunLease)
        let turn1 = try await scheduler.submit(.init(
            id: "turn-1",
            conversationKey: idleKey,
            promptTokens: firstPrompt,
            maxOutputTokens: 2,
            temperature: 0.0
        ))
        XCTAssertEqual(turn1.terminalStatus, .length)
        let retained = try XCTUnwrap(turn1.retainedCache)
        await conversationCache.commit(
            lease,
            cache: ConversationCacheLayers(
                retained.layers,
                retainedPagedKVSequence: retained.retainedSequence,
                discardRetainedPagedKVSequence: { seq, key in
                    await scheduler.discardRetainedCache(seq, conversationKey: key)
                },
                recurrentCheckpoints: retained.recurrentCheckpoints
            ),
            fullTokens: (firstPrompt + turn1.generatedTokens).map(Int32.init)
        )
        await scheduler.acknowledgeRetainedCacheDelivery(retained)

        let freeWhileIdleRetained = await allocator.freeBlockCount()
        XCTAssertEqual(freeWhileIdleRetained, 1, "idle retained turn holds 2 of 3 blocks")
        let statsBefore = await conversationCache.snapshotStats()
        XCTAssertEqual(statsBefore.entries, 1)

        // Lone growing row needs 10 tokens (3 blocks) and can finish only by
        // reclaiming the idle retained turn's 2 blocks under pool pressure.
        let lone = try await scheduler.submit(.init(
            id: "lone-chat",
            conversationKey: "",
            promptTokens: [20, 21],
            maxOutputTokens: 8
        ))
        XCTAssertEqual(lone.terminalStatus, .length)
        XCTAssertEqual(lone.outputTokens, [22, 23, 24, 25, 26, 27, 28, 29])
        let statsAfter = await conversationCache.snapshotStats()
        XCTAssertEqual(statsAfter.entries, 0, "idle retained entry was evicted under pool pressure")
        let freeAfter = await allocator.freeBlockCount()
        XCTAssertEqual(freeAfter, 3)
        let metrics = await scheduler.metrics()
        XCTAssertFalse(metrics.diagnostics.contains(.localExtensionFailed))
    }

    func testAC11BatchForwardFailureCleansEveryParticipatingRow() async throws {
        let backend = ScriptedBackend(
            scripts: ["a": [1, 3, 5], "b": [2, 4, 6]],
            failDecodeCall: 2
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 4)
        let scheduler = ContinuousBatchScheduler(
            configuration: Self.configuration(
                descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 4),
                maxActiveRows: 2,
                decodeHeadroomTokens: 1
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        let a = Task {
            try await scheduler.submit(.init(id: "a", conversationKey: "", promptTokens: [1], maxOutputTokens: 3))
        }
        let b = Task {
            try await scheduler.submit(.init(id: "b", conversationKey: "", promptTokens: [2], maxOutputTokens: 3))
        }

        let aResult = try await a.value
        let bResult = try await b.value
        XCTAssertEqual(aResult.terminalStatus, .batchFailed)
        XCTAssertEqual(bResult.terminalStatus, .batchFailed)
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocks, 4)
        let metrics = await scheduler.metrics()
        XCTAssertTrue(metrics.diagnostics.contains(.batchForwardFailed))
    }

    func testAC20AC10DrainRejectsQueuedWorkAndDuplicateSubmitReturnsSameTerminal() async throws {
        let gate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["active": [7]], prefillGate: gate)
        let scheduler = try await makeScheduler(maxActiveRows: 1, queueLimit: 2, backend: backend)

        let active = Task {
            try await scheduler.submit(.init(id: "active", conversationKey: "", promptTokens: [1, 11], maxOutputTokens: 1))
        }
        try await eventually { await backend.prefillCallCount() == 1 }
        let queued = Task {
            try await scheduler.submit(.init(id: "queued", conversationKey: "", promptTokens: [2], maxOutputTokens: 1))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }

        let drainTask = Task {
            try await scheduler.drain()
        }
        try await eventually { await scheduler.metrics().diagnostics.contains(.drained) }
        await gate.open()
        _ = try await drainTask.value

        let queuedResult = try await queued.value
        XCTAssertEqual(queuedResult.terminalStatus, .rejected)
        XCTAssertEqual(queuedResult.snapshot, nil)
        XCTAssertEqual(queuedResult.promptTokens, 0)
        XCTAssertEqual(queuedResult.completionTokens, 0)
        XCTAssertEqual(queuedResult.emittedTokens, 0)
        XCTAssertEqual(queuedResult.cachedPromptTokens, 0)

        let activeResult = try await active.value
        let duplicate = try await scheduler.submit(.init(id: "active", conversationKey: "", promptTokens: [1, 11], maxOutputTokens: 1))
        XCTAssertEqual(duplicate.outputTokens, activeResult.outputTokens)
        XCTAssertEqual(duplicate.terminalStatus, activeResult.terminalStatus)
        XCTAssertEqual(activeResult.settlementDisposition, .eligibleOwner)
        XCTAssertEqual(duplicate.settlementDisposition, .nonSettlingReplay)
        XCTAssertEqual(activeResult.snapshot?.modelSHA256, Self.modelSHA)
    }

    func testAC10DrainTimeoutFailsClosedAndLeavesOldWorkOnItsSnapshot() async throws {
        let gate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["active": [7]], prefillGate: gate)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let config = ContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(),
            tuple: Self.tuple(),
            maxActiveRows: 1,
            decodeHeadroomTokens: 2,
            drainTimeoutNanoseconds: 1_000_000,
            drainCancellationGraceNanoseconds: 1_000_000_000,
            snapshot: ContinuousBatchSchedulerSnapshot(
                modelID: Self.modelID,
                modelSHA256: Self.modelSHA,
                weightsGeneration: 3
            )
        )
        let scheduler = ContinuousBatchScheduler(
            configuration: config,
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )
        let active = Task {
            try await scheduler.submit(.init(
                id: "active",
                conversationKey: "",
                promptTokens: [1, 2],
                maxOutputTokens: 1
            ))
        }
        try await eventually { await backend.prefillCallCount() == 1 }

        do {
            _ = try await scheduler.drain()
            XCTFail("expected bounded drain timeout")
        } catch ContinuousBatchSchedulerError.drainTimedOut {
            // The caller must abort the swap; the timed-out request is cancelled
            // and its bindings are released before drain returns.
        }

        let result = try await active.value
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(result.terminalStatus, .cancelled)
        XCTAssertEqual(result.snapshot?.modelSHA256, Self.modelSHA)
        XCTAssertEqual(freeBlocks, 16)

        do {
            _ = try await scheduler.drain()
            XCTFail("a forced-cancellation timeout must permanently reject drain permits")
        } catch ContinuousBatchSchedulerError.unsupported(let reason) {
            XCTAssertEqual(reason, "continuous_batching_scheduler_failed_closed")
        }
    }

    func testDrainGraceDeadlineDoesNotAwaitWedgedBackendCancellation() async throws {
        let backend = WedgedCancellationBackend()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = ContinuousBatchScheduler(
            configuration: ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxActiveRows: 1,
                decodeHeadroomTokens: 1,
                drainTimeoutNanoseconds: 5_000_000,
                drainCancellationGraceNanoseconds: 10_000_000,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID,
                    modelSHA256: Self.modelSHA,
                    weightsGeneration: 3
                )
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )
        let active = Task {
            try await scheduler.submit(.init(
                id: "wedged",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 2
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }

        let started = DispatchTime.now().uptimeNanoseconds
        do {
            _ = try await scheduler.drain()
            XCTFail("expected drain timeout while cancellation acknowledgement is wedged")
        } catch ContinuousBatchSchedulerError.drainTimedOut {
            // The grace deadline is authoritative even though the backend has
            // not yet acknowledged that it stopped touching row bindings.
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        XCTAssertLessThan(elapsed, 500_000_000)
        let timedOutMetrics = await scheduler.metrics()
        XCTAssertEqual(timedOutMetrics.activeDecodeRows, 1)

        await backend.acknowledgeCancellation()
        let result = try await active.value
        XCTAssertEqual(result.terminalStatus, .cancelled)
        XCTAssertEqual(result.snapshot?.modelSHA256, Self.modelSHA)
        let freeBlocksAfterAcknowledgement = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocksAfterAcknowledgement, 16)

        do {
            _ = try await scheduler.drain()
            XCTFail("a timed-out scheduler must never mint a later drain permit")
        } catch ContinuousBatchSchedulerError.unsupported(let reason) {
            XCTAssertEqual(reason, "continuous_batching_scheduler_failed_closed")
        }
    }

    func testSlowTokenSinkCannotBlockSchedulerAndIsBoundedPerWaiter() async throws {
        let sinkGate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["slow": [1, 2, 3, 4]])
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = ContinuousBatchScheduler(
            configuration: ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxActiveRows: 1,
                decodeHeadroomTokens: 1,
                tokenDeliveryBufferLimit: 1,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID,
                    modelSHA256: Self.modelSHA,
                    weightsGeneration: 3
                )
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        let slow = Task {
            try await scheduler.submit(
                .init(id: "slow", conversationKey: "", promptTokens: [1], maxOutputTokens: 4),
                tokenSink: { _ in await sinkGate.wait() }
            )
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await sinkGate.open()
        do {
            _ = try await slow.value
            XCTFail("expected bounded stream-delivery backpressure")
        } catch ContinuousBatchSchedulerError.deliveryBackpressure {
            // Only this waiter/request fails; the scheduler actor never awaits
            // the consumer callback.
        }
        try await eventually { await scheduler.metrics().slotsFree == 1 }
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocks, 16)
    }

    func testLockstepWindowOverflowsDefaultDeliveryBufferWhenSinkCannotDrain() async throws {
        XCTAssertGreaterThan(
            ContinuousBatchSchedulerConfiguration.productionTokenDeliveryBufferLimit,
            ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow
        )
        let sinkGate = AsyncGate()
        let tokens = Array(1...32)
        let backend = ScriptedBackend(scripts: ["lockstep-stream": tokens])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            tokenDeliveryTimeoutNanoseconds: 50_000_000,
            tokenDeliveryBufferLimit: 16,
            maxDecodeLockstepWindow: ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow,
            backend: backend
        )

        let blocked = Task {
            try await scheduler.submit(
                .init(
                    id: "lockstep-stream",
                    conversationKey: "",
                    promptTokens: [1],
                    maxOutputTokens: tokens.count
                ),
                tokenSink: { _ in await sinkGate.wait() }
            )
        }
        do {
            _ = try await blocked.value
            XCTFail("expected lockstep hop 2 to overflow a 16-token delivery buffer")
        } catch ContinuousBatchSchedulerError.deliveryBackpressure {
            // Same fail-closed as live canary: first hop fills the buffer,
            // the waiter is still in sink work, hop 2 cannot offer.
        }
        await sinkGate.open()
        try await eventually { await scheduler.metrics().slotsFree == 1 }
    }

    func testProductionDeliveryBufferAbsorbsLockstepWhileSinkDrains() async throws {
        let tokens = Array(1...32)
        let backend = ScriptedBackend(scripts: ["lockstep-stream": tokens])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            tokenDeliveryBufferLimit: ContinuousBatchSchedulerConfiguration.productionTokenDeliveryBufferLimit,
            maxDecodeLockstepWindow: ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow,
            backend: backend
        )

        let recorder = TokenEventRecorder()
        let result = try await scheduler.submit(
            .init(
                id: "lockstep-stream",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: tokens.count
            ),
            tokenSink: { event in
                recorder.append(event)
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        )
        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.outputTokens, tokens)
        XCTAssertEqual(recorder.events().count, tokens.count)
    }

    func testCancellingDrainKeepsSchedulerFailedClosedUntilOldWorkFinishes() async throws {
        let gate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["active": [7]], prefillGate: gate)
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
        let active = Task {
            try await scheduler.submit(.init(
                id: "active",
                conversationKey: "",
                promptTokens: [1, 2],
                maxOutputTokens: 1
            ))
        }
        try await eventually { await backend.prefillCallCount() == 1 }

        let drainTask = Task { try await scheduler.drain() }
        try await eventually { await scheduler.metrics().diagnostics.contains(.drained) }
        drainTask.cancel()
        do {
            _ = try await drainTask.value
            XCTFail("expected drain cancellation")
        } catch is CancellationError {
            // A cancelled swap remains fail-closed; it is not an admission reset.
        }

        do {
            _ = try await scheduler.submit(.init(
                id: "new",
                conversationKey: "",
                promptTokens: [2],
                maxOutputTokens: 1
            ))
            XCTFail("expected scheduler to remain failed closed")
        } catch ContinuousBatchSchedulerError.drained {
            // Drain cancellation only stops this waiter; scheduler admission
            // remains closed while the old snapshot completes.
        }

        await gate.open()
        let activeResult = try await active.value
        XCTAssertEqual(activeResult.terminalStatus, .length)
    }

    func testLongPrefillIsActuallyChunkedAndDecodeRunsBetweenChunks() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["active": [11, 12, 13, 14], "long": [21]],
            decodeGate: decodeGate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            maxPromptChunkTokens: 2,
            backend: backend
        )
        let active = Task {
            try await scheduler.submit(.init(
                id: "active",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 4
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        let long = Task {
            try await scheduler.submit(.init(
                id: "long",
                conversationKey: "",
                promptTokens: [2, 3, 4, 5, 6, 7],
                maxOutputTokens: 1
            ))
        }
        // The decode gate holds `active` mid-decode; open it only once `long`
        // is queued, or `active` can finish before `long` ever arrives.
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        _ = try await active.value
        _ = try await long.value
        let events = await backend.events()
        let longPrefills = events.enumerated().filter { $0.element.hasPrefix("prefill:long:") }
        XCTAssertEqual(longPrefills.map(\.element), ["prefill:long:2", "prefill:long:2", "prefill:long:2"])
        XCTAssertTrue(events[(longPrefills[0].offset + 1)..<longPrefills[1].offset].contains("decode:active"))
        XCTAssertTrue(events[(longPrefills[1].offset + 1)..<longPrefills[2].offset].contains("decode:active"))
    }

    func testCancellationDuringPrefillWinsForZeroOutputRequest() async throws {
        let gate = AsyncGate()
        let backend = ScriptedBackend(scripts: [:], prefillGate: gate)
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
        let request = Task {
            try await scheduler.submit(.init(
                id: "cancel-prefill",
                conversationKey: "",
                promptTokens: [1, 2],
                maxOutputTokens: 0
            ))
        }
        try await eventually { await backend.prefillCallCount() == 1 }
        await scheduler.cancel(requestID: "cancel-prefill")
        await gate.open()

        let result = try await request.value
        XCTAssertEqual(result.terminalStatus, .cancelled)
        XCTAssertEqual(result.outputTokens, [])
        XCTAssertEqual(result.snapshot?.modelSHA256, Self.modelSHA)
    }

    func testMalformedBackendTokenFailsRowWithoutReturningPartialOutput() async throws {
        let backend = ScriptedBackend(scripts: ["bad": [-1]])
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)

        let result = try await scheduler.submit(.init(
            id: "bad",
            conversationKey: "",
            promptTokens: [1, 2],
            maxOutputTokens: 1
        ))

        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_invalid_prefill_token")
        XCTAssertEqual(result.outputTokens, [])
        XCTAssertEqual(result.completionTokens, 0)
        XCTAssertEqual(result.snapshot?.modelSHA256, Self.modelSHA)
    }

    func testFinalPrefillCommitsWholePromptAndSamplesWithoutDecode() async throws {
        let backend = ScriptedBackend(scripts: ["cursor": [31]])
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)

        let result = try await scheduler.submit(.init(
            id: "cursor",
            conversationKey: "",
            promptTokens: [11, 22, 33],
            maxOutputTokens: 1
        ))

        let prefillCommitted = await backend.prefillCommittedCounts()
        let prefillTargets = await backend.prefillTargetCounts()
        let decodeCommitted = await backend.decodeCommittedCounts()
        let decodeTargets = await backend.decodeTargetCounts()
        let decodeCurrentTokens = await backend.currentTokensByDecodeBatch()
        XCTAssertEqual(result.outputTokens, [31])
        XCTAssertEqual(prefillCommitted, [["cursor": 0], ["cursor": 2]])
        XCTAssertEqual(prefillTargets, [["cursor": 2], ["cursor": 3]])
        XCTAssertEqual(decodeCommitted, [])
        XCTAssertEqual(decodeTargets, [])
        XCTAssertEqual(decodeCurrentTokens, [])
    }

    func testMalformedBackendTokenFailsOnlyItsRow() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["a-healthy": [9, 10, 11], "z-bad": [8, -1]],
            decodeGate: decodeGate
        )
        let scheduler = try await makeScheduler(maxActiveRows: 2, backend: backend)

        let healthy = Task { try await scheduler.submit(.init(
            id: "a-healthy",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: 3
        )) }
        try await eventually { await backend.decodeCallCount() == 1 }
        let bad = Task { try await scheduler.submit(.init(
            id: "z-bad",
            conversationKey: "",
            promptTokens: [2],
            maxOutputTokens: 2
        )) }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let results = try await [healthy.value, bad.value]
        XCTAssertEqual(results.first { $0.requestID == "z-bad" }?.terminalStatus, .requestFailed)
        XCTAssertEqual(results.first { $0.requestID == "a-healthy" }?.outputTokens, [9, 10, 11])
        XCTAssertEqual(results.first { $0.requestID == "a-healthy" }?.terminalStatus, .length)
        let batches = await backend.decodeBatches()
        XCTAssertTrue(batches.contains(["a-healthy", "z-bad"]))
    }

    func testRowLocalSamplerFailureDoesNotFailHealthyRows() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: [
                "sampler-failed": [7, 8],
                "healthy": [9, 10],
            ],
            decodeGate: decodeGate,
            rowFailures: ["sampler-failed"]
        )
        let scheduler = try await makeScheduler(maxActiveRows: 2, backend: backend)
        let healthy = Task {
            try await scheduler.submit(.init(
                id: "healthy",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 2
            ))
        }
        try await eventually { await scheduler.metrics().activeDecodeRows == 1 }
        let failed = Task {
            try await scheduler.submit(.init(
                id: "sampler-failed",
                conversationKey: "",
                promptTokens: [2],
                maxOutputTokens: 2
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let results = try await [failed.value, healthy.value]
        XCTAssertEqual(
            results.first { $0.requestID == "sampler-failed" }?.terminalStatus,
            .requestFailed
        )
        XCTAssertEqual(
            results.first { $0.requestID == "sampler-failed" }?.errorCode,
            "continuous_batching_row_sampling_failed"
        )
        XCTAssertEqual(results.first { $0.requestID == "healthy" }?.outputTokens, [9, 10])
        let decodeCalls = await backend.decodeCallCount()
        XCTAssertEqual(decodeCalls, 2)
    }

    func testStopSequenceWinsWhenItAlsoReachesOutputLimit() async throws {
        let backend = ScriptedBackend(scripts: ["boundary": [7]])
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)

        let result = try await scheduler.submit(.init(
            id: "boundary",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: 1,
            stopTokenSequences: [[7]],
            modelStopTokenIDs: [7]
        ))

        XCTAssertEqual(result.outputTokens, [])
        XCTAssertEqual(result.completionTokens, 1)
        XCTAssertEqual(result.emittedTokens, 0)
        XCTAssertEqual(result.terminalStatus, .stop)
        XCTAssertEqual(result.stopCause, .modelStop)
    }

    func testMultiTokenStopPrefixIsHeldBackUntilMatchedOrDisproved() async throws {
        let stoppedBackend = ScriptedBackend(scripts: ["stopped": [5, 7, 8]])
        let stoppedScheduler = try await makeScheduler(maxActiveRows: 1, backend: stoppedBackend)
        let stopped = try await stoppedScheduler.submit(.init(
            id: "stopped",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: 3,
            stopTokenSequences: [[7, 8]]
        ))
        XCTAssertEqual(stopped.outputTokens, [5])
        XCTAssertEqual(stopped.completionTokens, 3)
        XCTAssertEqual(stopped.terminalStatus, .stop)
        XCTAssertEqual(stopped.stopCause, .requestStop)

        let disprovedBackend = ScriptedBackend(scripts: ["disproved": [5, 7, 9]])
        let disprovedScheduler = try await makeScheduler(maxActiveRows: 1, backend: disprovedBackend)
        let disproved = try await disprovedScheduler.submit(.init(
            id: "disproved",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: 3,
            stopTokenSequences: [[7, 8]]
        ))
        XCTAssertEqual(disproved.outputTokens, [5, 7, 9])
        XCTAssertEqual(disproved.terminalStatus, .length)
    }

    func testCleanupFailureCannotProduceSuccessAndFailsSchedulerClosed() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let backend = PrefillReleaseSabotagingBackend(allocator: allocator)
        let scheduler = ContinuousBatchScheduler(
            configuration: Self.configuration(maxActiveRows: 1),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        let result = try await scheduler.submit(.init(
            id: "cleanup",
            conversationKey: "",
            promptTokens: [1, 2],
            maxOutputTokens: 0
        ))
        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_cleanup_failed")
        XCTAssertEqual(result.outputTokens, [])
        XCTAssertEqual(result.snapshot?.modelSHA256, Self.modelSHA)

        do {
            try await scheduler.awaitRequestRetirement(requestID: "cleanup")
            XCTFail("buyer retirement must fail closed after native cleanup failure")
        } catch ContinuousBatchSchedulerError.unsupported(let reason) {
            XCTAssertEqual(reason, "continuous_batching_scheduler_failed_closed")
        }
        do {
            try await scheduler.cancelAndAwaitSelfCheckCleanup(requestIDs: ["cleanup"])
            XCTFail("cleanup barrier must not report quiescence after retirement failure")
        } catch ContinuousBatchSchedulerError.unsupported(let reason) {
            XCTAssertEqual(reason, "continuous_batching_scheduler_failed_closed")
        }

        do {
            _ = try await scheduler.submit(.init(
                id: "after-cleanup",
                conversationKey: "",
                promptTokens: [2],
                maxOutputTokens: 1
            ))
            XCTFail("expected cleanup failure to close the scheduler")
        } catch ContinuousBatchSchedulerError.unsupported(let reason) {
            XCTAssertEqual(reason, "continuous_batching_scheduler_failed_closed")
        }
    }

    func testCleanupFailureStopsCurrentPumpBeforeAdmittingAnotherRow() async throws {
        let gate = AsyncGate()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let backend = PrefillReleaseSabotagingBackend(allocator: allocator, gate: gate)
        let scheduler = ContinuousBatchScheduler(
            configuration: Self.configuration(maxActiveRows: 1, queueLimit: 2),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        let sabotaged = Task {
            try await scheduler.submit(.init(
                id: "cleanup-first",
                conversationKey: "",
                promptTokens: [1, 2],
                maxOutputTokens: 0
            ))
        }
        try await eventually { await backend.prefillCallCount() == 1 }
        let queued = Task {
            try await scheduler.submit(.init(
                id: "cleanup-second",
                conversationKey: "",
                promptTokens: [2],
                maxOutputTokens: 1
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await gate.open()

        let first = try await sabotaged.value
        let second = try await queued.value
        XCTAssertEqual(first.terminalStatus, .requestFailed)
        XCTAssertEqual(first.errorCode, "continuous_batching_cleanup_failed")
        XCTAssertEqual(second.terminalStatus, .requestFailed)
        XCTAssertEqual(second.errorCode, "continuous_batching_scheduler_failed_closed")
        let prefillCalls = await backend.prefillCallCount()
        XCTAssertEqual(prefillCalls, 1)
    }

    func testPartialDecodeLeaseCleanupFailureStillUnwindsEveryPreparedRow() async throws {
        let firstDecodeGate = AsyncGate()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let backend = DecodeLeaseSabotagingBackend(
            allocator: allocator,
            sabotagedRequestID: "sabotaged",
            firstDecodeGate: firstDecodeGate
        )
        let scheduler = ContinuousBatchScheduler(
            configuration: ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxActiveRows: 2,
                decodeHeadroomTokens: 1,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID,
                    modelSHA256: Self.modelSHA,
                    weightsGeneration: 3
                )
            ),
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )
        let first = Task {
            try await scheduler.submit(.init(
                id: "sabotaged",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 3
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        let second = Task {
            try await scheduler.submit(.init(
                id: "healthy-lease",
                conversationKey: "",
                promptTokens: [2],
                maxOutputTokens: 2
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await firstDecodeGate.open()
        try await eventually {
            await backend.decodeBatches().contains(["sabotaged", "healthy-lease"])
        }

        let results = try await [first.value, second.value]
        XCTAssertTrue(results.allSatisfy { $0.terminalStatus == .requestFailed })
        XCTAssertTrue(results.allSatisfy { $0.settlementDisposition == .notEligible })
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocks, 16)
    }

    func testTerminalAndDiagnosticRetentionAreBounded() async throws {
        let backend = ScriptedBackend(scripts: ["one": [1], "two": [2]])
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let config = ContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(),
            tuple: Self.tuple(),
            maxActiveRows: 1,
            decodeHeadroomTokens: 1,
            terminalResultLimit: 1,
            diagnosticLimit: 3,
            snapshot: ContinuousBatchSchedulerSnapshot(
                modelID: Self.modelID,
                modelSHA256: Self.modelSHA,
                weightsGeneration: 3
            )
        )
        let scheduler = ContinuousBatchScheduler(
            configuration: config,
            allocator: allocator,
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )

        _ = try await scheduler.submit(.init(id: "one", conversationKey: "", promptTokens: [1], maxOutputTokens: 1))
        _ = try await scheduler.submit(.init(id: "two", conversationKey: "", promptTokens: [2], maxOutputTokens: 1))

        do {
            _ = try await scheduler.submit(.init(
                id: "one",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 1
            ))
            XCTFail("expected compact dedupe tombstone to prevent re-execution")
        } catch ContinuousBatchSchedulerError.idempotencyWindowExpired {
            // The full replay payload was evicted, but duplicate execution is
            // still rejected within the configured compact tombstone horizon.
        }

        let metrics = await scheduler.metrics()
        let decodeCalls = await backend.decodeCallCount()
        XCTAssertEqual(metrics.retainedTerminalResults, 1)
        XCTAssertEqual(metrics.retainedDedupeTombstones, 1)
        XCTAssertLessThanOrEqual(metrics.retainedDiagnostics, 3)
        XCTAssertEqual(decodeCalls, 0)
    }

    func testDurableReplayAuthorityAllowsLocalRetentionToRollWithoutReexecution() async throws {
        let backend = ScriptedBackend(scripts: ["one": [1], "two": [2], "three": [3], "four": [4]])
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let replayAuthority = TestReplayAuthority()
        let config = ContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(),
            tuple: Self.tuple(),
            maxActiveRows: 1,
            decodeHeadroomTokens: 1,
            terminalResultLimit: 1,
            dedupeTombstoneLimit: 1,
            snapshot: ContinuousBatchSchedulerSnapshot(
                modelID: Self.modelID,
                modelSHA256: Self.modelSHA,
                weightsGeneration: 3
            )
        )
        let scheduler = ContinuousBatchScheduler(
            configuration: config,
            allocator: allocator,
            backend: backend,
            replayAuthority: replayAuthority
        )

        _ = try await scheduler.submit(.init(id: "one", conversationKey: "", promptTokens: [1], maxOutputTokens: 1))
        _ = try await scheduler.submit(.init(id: "two", conversationKey: "", promptTokens: [2], maxOutputTokens: 1))
        _ = try await scheduler.submit(.init(id: "three", conversationKey: "", promptTokens: [3], maxOutputTokens: 1))
        _ = try await scheduler.submit(.init(id: "four", conversationKey: "", promptTokens: [4], maxOutputTokens: 1))
        do {
            _ = try await scheduler.submit(.init(id: "one", conversationKey: "", promptTokens: [1], maxOutputTokens: 1))
            XCTFail("expected durable authority to reject the locally evicted request ID")
        } catch ContinuousBatchSchedulerError.idempotencyWindowExpired {
            // Local result and tombstone retention rolled, but durable authority
            // still prevents duplicate inference and settlement work.
        }
        let decodeCalls = await backend.decodeCallCount()
        let metrics = await scheduler.metrics()
        XCTAssertEqual(decodeCalls, 0)
        XCTAssertEqual(metrics.retainedTerminalResults, 1)
        XCTAssertEqual(metrics.retainedDedupeTombstones, 1)
    }

    func testSchedulerContractMoERowsFeedTheirOwnCurrentTokenAndTelemetryStaysPerRow() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(scripts: [
            "moe-a": [31, 32, 33],
            "moe-b": [41, 42],
        ], decodeGate: decodeGate)
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(supportsMoE: true),
            tuple: Self.tuple(requiresMoE: true),
            moePromotionEvidenceAvailable: true,
            maxActiveRows: 2,
            backend: backend
        )

        let aTask = Task {
            try await scheduler.submit(.init(
                id: "moe-a",
                conversationKey: "",
                promptTokens: [30],
                maxOutputTokens: 3
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        let bTask = Task {
            try await scheduler.submit(.init(
                id: "moe-b",
                conversationKey: "",
                promptTokens: [40],
                maxOutputTokens: 2
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        try await eventually {
            await backend.decodeBatches().contains(["moe-a", "moe-b"])
        }

        let a = try await aTask.value
        let b = try await bTask.value
        XCTAssertEqual(a.outputTokens, [31, 32, 33])
        XCTAssertEqual(b.outputTokens, [41, 42])
        let currentTokens = await backend.currentTokensByDecodeBatch()
        XCTAssertTrue(currentTokens.contains(["moe-a": 32, "moe-b": 41]))
    }

    func testIdleDecodeUsesLockstepWindowAndAppliesEveryToken() async throws {
        let backend = WindowRecordingBackend(scripts: [
            "solo": [11, 12, 13, 14],
        ])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxDecodeLockstepWindow: 8,
            backend: backend
        )
        let result = try await scheduler.submit(.init(
            id: "solo",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: 4,
            temperature: 0.0,
            topP: 1.0
        ))
        XCTAssertEqual(result.outputTokens, [11, 12, 13, 14])
        XCTAssertEqual(result.terminalStatus, .length)
        let windows = await backend.windowCalls()
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0].ids, ["solo"])
        XCTAssertEqual(windows[0].steps, 3)
        let decodeCalls = await backend.decodeCallCount()
        XCTAssertEqual(decodeCalls, 0)
        let metrics = await scheduler.metrics()
        XCTAssertEqual(metrics.sharedForwardCalls, 1)
    }

    /// SPEC-018 §3.12 (v0.3.30): a reasoning loop is cut on a batched row.
    /// The window before the forced position shrinks so `</think>` is its
    /// last step, and only that one token differs from what was sampled.
    func testReasoningLoopGuardCutsALoopOnTheLastStepOfAWindow() async throws {
        let close = 1500
        let script = (0 ..< 20).map { 1000 + $0 } + Array(repeating: 7, count: 280)
        let backend = WindowRecordingBackend(scripts: ["glm": script])
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 32, maxPhysicalBlocks: 128)
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(blockSizeTokens: 32, maxPhysicalBlocks: 128),
            maxActiveRows: 1,
            maxDecodeLockstepWindow: 8,
            backend: backend,
            allocator: allocator
        )
        let result = try await scheduler.submit(.init(
            id: "glm",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: script.count,
            temperature: 0.0,
            topP: 1.0,
            reasoningLoopGuard: ReasoningLoopGuard(closeTokenID: close)
        ))
        var expected = script
        expected[277] = close
        XCTAssertEqual(result.outputTokens, expected)
        XCTAssertEqual(result.terminalStatus, .length)
        // Prefill samples token 0; windows of 8 cover 1...272, the capped
        // window 273...277 ends on the forced token, and the content after
        // `</think>` (the same repeated token) runs in full windows.
        let windows = await backend.windowCalls()
        XCTAssertEqual(windows.map(\.steps), Array(repeating: 8, count: 34) + [5, 8, 8, 6])
        let decodeCalls = await backend.decodeCallCount()
        XCTAssertEqual(decodeCalls, 0)
        XCTAssertEqual(result.reasoningLoopCutPosition, 277)
    }

    /// SPEC-018 §3.12, audit ADV-5: a row whose model samples `</think>`
    /// itself at the forced position keeps every token and reports no cut.
    func testReasoningLoopGuardReportsNoCutWhenTheModelClosesAtTheForcedPosition() async throws {
        let close = 1500
        let script = (0 ..< 20).map { 1000 + $0 } + Array(repeating: 7, count: 257) + [close]
            + Array(repeating: 42, count: 22)
        let backend = ScriptedBackend(scripts: ["glm": script])
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(maxPhysicalBlocks: 512),
            maxActiveRows: 1,
            tokenDeliveryBufferLimit: 512,
            backend: backend,
            allocator: try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 512)
        )
        let result = try await scheduler.submit(.init(
            id: "glm",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: script.count,
            temperature: 0.0,
            topP: 1.0,
            reasoningLoopGuard: ReasoningLoopGuard(closeTokenID: close)
        ))
        XCTAssertEqual(result.outputTokens, script)
        XCTAssertNil(result.reasoningLoopCutPosition)
    }

    /// SPEC-018 §3.12, audit M1: a native-MTP row held at depth zero by the
    /// load gate rides ordinary decode steps that buffer drafter columns.
    /// When the guard replaces the token sampled at the forced position, the
    /// backend is told to rewrite that position's buffered column, so the
    /// drafter catch-up of the next native round sees `</think>`.
    func testReasoningLoopGuardOnAHeldNativeRowRewritesItsDrafterColumn() async throws {
        let close = 1500
        let gate = AsyncGate()
        let script = (0 ..< 20).map { 1000 + $0 } + Array(repeating: 7, count: 300)
        let backend = ScriptedBackend(
            scripts: ["gated": script, "ordinary": Array(repeating: 31, count: 700)],
            prefillTokens: ["gated": 1000, "ordinary": 31],
            prefillGate: gate
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 512)
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(maxPhysicalBlocks: 512),
            maxActiveRows: 2,
            tokenDeliveryBufferLimit: 1024,
            maxPrefillRowsPerIteration: 2,
            backend: backend,
            allocator: allocator
        )
        let native = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "gated", promptTokens: [10], maxOutputTokens: 300, proposals: [], maximumDepth: 1,
                maximumActiveRows: 1, reasoningLoopGuard: ReasoningLoopGuard(closeTokenID: close)))
        }
        try await eventually { await backend.prefillCallCount() == 1 }
        // The ordinary row outlives the native one, so the load gate holds
        // the native row at depth zero for its whole decode.
        let ordinary = Task {
            try await scheduler.submit(.init(
                id: "ordinary", conversationKey: "", promptTokens: [30], maxOutputTokens: 600,
                temperature: 0.0, topP: 1.0))
        }
        try await eventually { await scheduler.metrics().waitingCount >= 1 }
        await gate.open()
        let nativeResult = try await native.value
        let ordinaryResult = try await ordinary.value

        var expected = Array(script.prefix(300))
        expected[277] = close
        XCTAssertEqual(nativeResult.outputTokens, expected)
        XCTAssertEqual(nativeResult.reasoningLoopCutPosition, 277)
        XCTAssertEqual(ordinaryResult.outputTokens, Array(repeating: 31, count: 600))
        let captures = await backend.decodeCaptureFlags()
        XCTAssertTrue(captures.contains { $0["gated"] == true }, "the native row never rode a held step")
        XCTAssertEqual(
            backend.replacedDrafterColumnTokens(),
            [DrafterColumnToken(requestID: "gated", position: 277, token: close)])
    }

    /// SPEC-018 §3.12, audits L5 / ADV-10: a forced `</think>` in the middle
    /// of a native-MTP round is a correction. Finalize keeps the proposals
    /// before it and the forced token, which is the next round's input.
    func testReasoningLoopGuardMidRoundNativeMTPCutFinalizesAsACorrection() async throws {
        let close = 1500
        // Proposals of 7 are rejected through the distinct prefix (one token
        // per round), then accepted with a bonus (two per round) from
        // position 20, so position 277 is the second of the round at 276.
        let script = (0 ..< 20).map { 1000 + $0 } + Array(repeating: 7, count: 300)
        let backend = ScriptedBackend(scripts: ["mtp": script], repeatedNativeProposals: ["mtp": [7]])
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(maxPhysicalBlocks: 512),
            maxActiveRows: 1,
            tokenDeliveryBufferLimit: 512,
            backend: backend,
            allocator: try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 512)
        )
        let result = try await scheduler.submit(Self.nativeRequest(
            id: "mtp", promptTokens: [1], maxOutputTokens: 300, proposals: [], maximumDepth: 1,
            reasoningLoopGuard: ReasoningLoopGuard(closeTokenID: close)))
        var expected = Array(script.prefix(300))
        expected[277] = close
        XCTAssertEqual(result.outputTokens, expected)
        XCTAssertEqual(result.reasoningLoopCutPosition, 277)

        let forced = await backend.nativeFinalizations().flatMap { $0 }
            .filter { $0.requestID == "mtp" && $0.acceptedTokenIDs.contains(close) }
        XCTAssertEqual(forced.count, 1)
        let finalized = try XCTUnwrap(forced.first)
        XCTAssertEqual(finalized.acceptedTokenIDs, [7, close])
        XCTAssertEqual(finalized.committedProposalTokenCount, 1)
        XCTAssertEqual(finalized.committedInputTokenCount, 2)
        XCTAssertTrue(finalized.shouldCommit)
        let inputs = await backend.nativeVerifyCurrentTokens()
        XCTAssertTrue(inputs.contains { $0["mtp"] == close }, "the next round starts from the forced token")
        XCTAssertTrue(backend.replacedDrafterColumnTokens().isEmpty, "a native round finalizes the forced token itself")
    }

    /// SPEC-018 §3.12, audits L5 / ADV-10: a prefill pause feeds each pause
    /// token to the next pause itself, so a running row's pause budget ends
    /// at the guard's forced position.
    func testReasoningLoopGuardCapsAPrefillPauseAtTheForcedPosition() async throws {
        let close = 1500
        // The guard has already seen 274 reasoning tokens: 20 distinct, then
        // 254 of a period-1 loop. The row's own output continues the loop, so
        // the guard fires at row position 1 and forces row position 3.
        var loopGuard = ReasoningLoopGuard(closeTokenID: close)
        for token in (0 ..< 20).map({ 1000 + $0 }) + Array(repeating: 7, count: 254) {
            _ = loopGuard.commit(token)
        }
        XCTAssertEqual(loopGuard.maximumSampledRun, 4)
        let script = Array(repeating: 7, count: 8)
        let backend = PrefillPauseBackend(scripts: ["running": script, "long": [77]])
        let configuration = ContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(blockSizeTokens: 128, maxPhysicalBlocks: 64),
            tuple: Self.tuple(), maxActiveRows: 2, decodeHeadroomTokens: 1,
            maxPrefillTokensPerIteration: 128, maxPromptChunkTokens: 64,
            referencePrefillStepSize: DeepseekV4ContinuousBatchBackend.prefillChunkTokens,
            tokenDeliveryBufferLimit: 64,
            snapshot: .init(modelID: Self.modelID, modelSHA256: Self.modelSHA, weightsGeneration: 1)
        )
        let scheduler = ContinuousBatchScheduler(
            configuration: configuration,
            allocator: try PagedKVBlockAllocator(blockSizeTokens: 128, maxPhysicalBlocks: 64),
            backend: backend, replayAuthority: TestReplayAuthority()
        )
        let installed = await scheduler.installLabBatchComposition(["running", "long"])
        XCTAssertTrue(installed)
        let running = Task {
            try await scheduler.submit(.init(
                id: "running", conversationKey: "", promptTokens: [1], maxOutputTokens: script.count,
                reasoningLoopGuard: loopGuard))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "",
                promptTokens: Array(repeating: 3, count: 256), maxOutputTokens: 1))
        }
        let runningResult = try await running.value
        _ = try await long.value
        XCTAssertEqual(runningResult.outputTokens, [7, 7, 7, close, 7, 7, 7, 7])
        XCTAssertEqual(runningResult.reasoningLoopCutPosition, 3)
        let tiles = await backend.armedPauseTiles().filter { $0.requestID == "running" }
        XCTAssertFalse(tiles.isEmpty, "the running row never paused")
        for tile in tiles {
            // The forced position is never a pause step that another follows.
            XCTAssertFalse(tile.start <= 3 && 3 < tile.start + tile.steps - 1, "\(tile)")
        }
    }

    /// Buyers see each window step's token when it is sampled, not when the
    /// whole lockstep window returns.
    func testLockstepWindowDeliversEachStepBeforeTheWindowReturns() async throws {
        let afterFirstStep = AsyncGate()
        let recorder = TokenEventRecorder()
        let backend = StreamingWindowBackend(
            scripts: ["solo": [10, 11, 12, 13, 14, 15]],
            gateAfterStep: 0,
            gate: afterFirstStep
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            tokenDeliveryBufferLimit: 64,
            maxDecodeLockstepWindow: 8,
            backend: backend
        )
        let submitted = Task {
            try await scheduler.submit(
                .init(id: "solo", conversationKey: "", promptTokens: [1], maxOutputTokens: 6),
                tokenSink: { recorder.append($0) }
            )
        }
        // Prefill token plus the window's first step, while the window is
        // still blocked inside the backend hop.
        try await eventually { recorder.events().count == 2 }
        let finishedWhileBlocked = await backend.finishedWindowCount()
        XCTAssertEqual(finishedWhileBlocked, 0)
        XCTAssertEqual(recorder.events().map(\.token), [10, 11])

        await afterFirstStep.open()
        let result = try await submitted.value
        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.outputTokens, [10, 11, 12, 13, 14, 15])
        XCTAssertEqual(result.completionTokens, 6)
        let events = recorder.events()
        XCTAssertEqual(events.map(\.token), result.outputTokens)
        XCTAssertEqual(events.map(\.tokenIndex), Array(0 ..< 6))
        let ran = await backend.stepsRunPerWindow()
        XCTAssertEqual(ran, [5])
    }

    /// A stop token mid-window truncates the stream exactly. The window keeps
    /// running: its blocks were extended for every step, so the recorded KV
    /// must cover the whole window for terminal retention.
    func testStopTokenMidWindowTruncatesStreamExactly() async throws {
        let recorder = TokenEventRecorder()
        let backend = StreamingWindowBackend(
            scripts: ["stop": [10, 11, 12, 99, 13, 14, 15, 16, 17]]
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            tokenDeliveryBufferLimit: 64,
            maxDecodeLockstepWindow: 8,
            backend: backend
        )
        let result = try await scheduler.submit(
            .init(
                id: "stop",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 20,
                stopTokenSequences: [[99]],
                modelStopTokenIDs: [99]
            ),
            tokenSink: { recorder.append($0) }
        )
        XCTAssertEqual(result.terminalStatus, .stop)
        XCTAssertEqual(result.generatedTokens, [10, 11, 12, 99])
        XCTAssertEqual(result.outputTokens, [10, 11, 12])
        XCTAssertEqual(result.completionTokens, 4)
        XCTAssertEqual(recorder.events().map(\.token), [10, 11, 12])
        let ran = await backend.stepsRunPerWindow()
        XCTAssertEqual(ran, [8])
    }

    /// Cancelling a row mid-window stops its streamed delivery at once and
    /// ends the window at the next step boundary.
    func testCancelMidWindowStopsDeliveryAndEndsWindowEarly() async throws {
        let afterFirstStep = AsyncGate()
        let recorder = TokenEventRecorder()
        let backend = StreamingWindowBackend(
            scripts: ["cancel": Array(10 ..< 30)],
            gateAfterStep: 0,
            gate: afterFirstStep
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            tokenDeliveryBufferLimit: 64,
            maxDecodeLockstepWindow: 8,
            backend: backend
        )
        let submitted = Task {
            try await scheduler.submit(
                .init(id: "cancel", conversationKey: "", promptTokens: [1], maxOutputTokens: 20),
                tokenSink: { recorder.append($0) }
            )
        }
        try await eventually { recorder.events().count == 2 }
        await scheduler.cancel(requestID: "cancel")
        await afterFirstStep.open()
        let result = try await submitted.value
        XCTAssertEqual(result.terminalStatus, .cancelled)
        XCTAssertEqual(recorder.events().map(\.token), [10, 11])
        let ran = await backend.stepsRunPerWindow()
        XCTAssertEqual(ran, [2])
    }

    /// Two rows share a window: each sees its own tokens per step, a stop on
    /// one row does not end the window for the other, and usage is exact.
    func testLockstepWindowStreamsEveryRowAndKeepsUsageExact() async throws {
        let recorder = TokenEventRecorder()
        let backend = StreamingWindowBackend(scripts: [
            "a": [10, 11, 99, 12, 13, 14],
            "b": [20, 21, 22, 23, 24, 25],
        ])
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            tokenDeliveryBufferLimit: 64,
            maxDecodeLockstepWindow: 8,
            maxPrefillRowsPerIteration: 2,
            backend: backend
        )
        async let a = scheduler.submit(
            .init(
                id: "a",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 6,
                stopTokenSequences: [[99]]
            ),
            tokenSink: { recorder.append($0) }
        )
        async let b = scheduler.submit(
            .init(id: "b", conversationKey: "", promptTokens: [2], maxOutputTokens: 6),
            tokenSink: { recorder.append($0) }
        )
        let (aResult, bResult) = try await (a, b)
        XCTAssertEqual(aResult.terminalStatus, .stop)
        XCTAssertEqual(aResult.outputTokens, [10, 11])
        XCTAssertEqual(aResult.completionTokens, 3)
        XCTAssertEqual(bResult.terminalStatus, .length)
        XCTAssertEqual(bResult.outputTokens, [20, 21, 22, 23, 24, 25])
        XCTAssertEqual(bResult.completionTokens, 6)
        let events = recorder.events()
        XCTAssertEqual(events.filter { $0.requestID == "a" }.map(\.token), [10, 11])
        XCTAssertEqual(events.filter { $0.requestID == "b" }.map(\.token), bResult.outputTokens)
    }

    /// Delivery backpressure reached mid-window decides the row: the waiter's
    /// later stop must not turn it into a cancellation, so a replay carries the
    /// backpressure code exactly as a one-token hop would.
    func testDeliveryBackpressureMidWindowKeepsBackpressureTerminal() async throws {
        let sinkGate = AsyncGate()
        let windowGate = AsyncGate()
        let backend = StreamingWindowBackend(
            scripts: ["slow-sink": Array(10 ..< 30)],
            gateAfterStep: 1,
            gate: windowGate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            tokenDeliveryTimeoutNanoseconds: 50_000_000,
            tokenDeliveryBufferLimit: 1,
            maxDecodeLockstepWindow: 8,
            backend: backend
        )
        let request = ContinuousBatchSchedulerRequest(
            id: "slow-sink",
            conversationKey: "",
            promptTokens: [1],
            maxOutputTokens: 20
        )
        let blocked = Task {
            try await scheduler.submit(request, tokenSink: { _ in await sinkGate.wait() })
        }
        do {
            _ = try await blocked.value
            XCTFail("expected mid-window delivery backpressure")
        } catch ContinuousBatchSchedulerError.deliveryBackpressure {
        }
        // The waiter fails in the same scheduler turn that asks to cancel the
        // row, so that cancel has happened before the window can return.
        await windowGate.open()
        await sinkGate.open()
        try await eventually { await scheduler.metrics().slotsFree == 1 }
        let replay = try await scheduler.submit(request)
        XCTAssertEqual(replay.terminalStatus, .requestFailed)
        XCTAssertEqual(replay.errorCode, ContinuousBatchSchedulerError.deliveryBackpressureCode)
    }

    /// A step of the wrong shape halts streaming for the hop before any of it
    /// is delivered; the window result then delivers the rest unchanged.
    func testMalformedStepHaltsStreamingAndWindowResultDelivers() async throws {
        let windowGate = AsyncGate()
        let recorder = TokenEventRecorder()
        let backend = StreamingWindowBackend(
            scripts: ["shape": [10, 11, 12, 13, 14, 15]],
            gateAfterStep: 2,
            gate: windowGate,
            malformedStep: 1
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            tokenDeliveryBufferLimit: 64,
            maxDecodeLockstepWindow: 8,
            backend: backend
        )
        let submitted = Task {
            try await scheduler.submit(
                .init(id: "shape", conversationKey: "", promptTokens: [1], maxOutputTokens: 6),
                tokenSink: { recorder.append($0) }
            )
        }
        try await eventually { recorder.events().count == 2 }
        try await eventually { await backend.blockedAtGate() }
        for _ in 0 ..< 10 { await Task.yield() }
        // Steps 1 and 2 were emitted before the gate, but step 1 was malformed.
        XCTAssertEqual(recorder.events().map(\.token), [10, 11])
        await windowGate.open()
        let result = try await submitted.value
        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.outputTokens, [10, 11, 12, 13, 14, 15])
        XCTAssertEqual(recorder.events().map(\.token), result.outputTokens)
        XCTAssertEqual(recorder.events().map(\.tokenIndex), Array(0 ..< 6))
    }

    /// A window result longer than the steps the scheduler extended blocks
    /// for fails the row instead of advancing it past its KV capacity.
    func testWindowResultLongerThanWindowFailsTheRow() async throws {
        let backend = StreamingWindowBackend(
            scripts: ["long": Array(10 ..< 30)],
            extraReturnedTokens: 1
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            tokenDeliveryBufferLimit: 64,
            maxDecodeLockstepWindow: 4,
            backend: backend
        )
        let result = try await scheduler.submit(
            .init(id: "long", conversationKey: "", promptTokens: [1], maxOutputTokens: 20)
        )
        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_invalid_decode_token")
    }

    /// A malformed window result is decided before cancellation, so a cancel
    /// landing during the hop cannot turn it into a clean cancellation.
    func testCancelDuringHopDoesNotMaskOverlongWindowResult() async throws {
        let afterFirstStep = AsyncGate()
        let recorder = TokenEventRecorder()
        let backend = StreamingWindowBackend(
            scripts: ["overlong": Array(10 ..< 40)],
            gateAfterStep: 0,
            gate: afterFirstStep,
            extraReturnedTokens: 8
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            tokenDeliveryBufferLimit: 64,
            maxDecodeLockstepWindow: 8,
            backend: backend
        )
        let submitted = Task {
            try await scheduler.submit(
                .init(id: "overlong", conversationKey: "", promptTokens: [1], maxOutputTokens: 20),
                tokenSink: { recorder.append($0) }
            )
        }
        try await eventually { recorder.events().count == 2 }
        await scheduler.cancel(requestID: "overlong")
        await afterFirstStep.open()
        let result = try await submitted.value
        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_invalid_decode_token")
    }

    /// Streamed tokens are already visible, so a window result that does not
    /// extend them exactly fails the row instead of rewriting its history.
    func testStreamedTokensThatDisagreeWithWindowResultFailTheRow() async throws {
        let backend = StreamingWindowBackend(
            scripts: ["drift": [10, 11, 12, 13, 14]],
            streamedTokenOffset: 1
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            tokenDeliveryBufferLimit: 64,
            maxDecodeLockstepWindow: 8,
            backend: backend
        )
        let result = try await scheduler.submit(
            .init(id: "drift", conversationKey: "", promptTokens: [1], maxOutputTokens: 5)
        )
        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_decode_stream_mismatch")
    }

    func testQueuedJoinForcesOneTokenDecodeThenWindowResumes() async throws {
        let decodeGate = AsyncGate()
        let backend = WindowRecordingBackend(
            scripts: [
                "active": [11, 12, 13, 14],
                "queued": [21, 22],
            ],
            decodeGate: decodeGate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxDecodeLockstepWindow: 2,
            backend: backend
        )

        let active = Task {
            try await scheduler.submit(.init(
                id: "active",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 4,
                temperature: 0.0,
                topP: 1.0
            ))
        }
        try await eventually { await backend.windowCallCount() == 1 }
        let queued = Task {
            try await scheduler.submit(.init(
                id: "queued",
                conversationKey: "",
                promptTokens: [2],
                maxOutputTokens: 2,
                temperature: 0.0,
                topP: 1.0
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let activeResult = try await active.value
        let queuedResult = try await queued.value
        XCTAssertEqual(activeResult.outputTokens, [11, 12, 13, 14])
        XCTAssertEqual(queuedResult.outputTokens, [21, 22])

        let windows = await backend.windowCalls()
        XCTAssertGreaterThanOrEqual(windows.count, 3)
        XCTAssertEqual(windows[0].ids, ["active"])
        XCTAssertEqual(windows[0].steps, 2)
        XCTAssertTrue(windows.dropFirst().contains { $0.ids == ["active"] && $0.steps == 1 })
        XCTAssertEqual(windows.last?.ids, ["queued"])
        XCTAssertEqual(windows.last?.steps, 1)
    }

    /// FR-CB2: while a long prompt prefills chunk by chunk, active rows take a
    /// bounded decode window between chunks instead of one token per chunk.
    func testActiveRowsDecodeABoundedWindowBetweenPrefillChunks() async throws {
        let windows = try await decodeWindowsWhileAPromptPrefills(maxDecodeStepsWhilePrefilling: 3)
        let whilePrefilling = windows.dropFirst().prefix { !$0.ids.contains("long") }
        XCTAssertFalse(whilePrefilling.isEmpty)
        XCTAssertTrue(whilePrefilling.contains { $0.steps == 3 })
        XCTAssertFalse(whilePrefilling.contains { $0.steps == 1 })
        XCTAssertFalse(whilePrefilling.contains { $0.steps > 3 })
    }

    /// #2280: at the production 512-token chunk a running row takes 8 decode
    /// steps between a prompt's chunks. 2 steps left running rows at about
    /// 308 ms per token on Qwen3-8B while a long prompt prefilled.
    func testProductionPrefillDecodeWindowGivesRunningRowsEightStepsPerChunk() async throws {
        let steps = ContinuousBatchSchedulerConfiguration.defaultDecodeStepsWhilePrefilling
        XCTAssertEqual(steps, 8)
        XCTAssertEqual(
            ModelRuntime.decodeStepsWhilePrefilling(
                promptChunkTokens: ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens
            ),
            8
        )
        let windows = try await decodeWindowsWhileAPromptPrefills(maxDecodeStepsWhilePrefilling: steps)
        let whilePrefilling = windows.dropFirst().prefix { !$0.ids.contains("long") }
        XCTAssertEqual(whilePrefilling.first?.steps, 8)
        XCTAssertFalse(whilePrefilling.contains { $0.steps > 8 })
    }

    /// The strict alternation the window replaces: one decode token per chunk.
    func testOneStepWhilePrefillingKeepsStrictAlternation() async throws {
        let windows = try await decodeWindowsWhileAPromptPrefills(maxDecodeStepsWhilePrefilling: 1)
        let whilePrefilling = windows.dropFirst().prefix { !$0.ids.contains("long") }
        XCTAssertFalse(whilePrefilling.isEmpty)
        XCTAssertTrue(whilePrefilling.allSatisfy { $0.steps == 1 })
    }

    /// #2100 / SPEC-038 FR-CB2: the serve path's prompt chunk is the backend
    /// family's ceiling (`glm5_next` and hybrid Qwen MoE 2048, every other
    /// family 512), which the
    /// default per-iteration budget does not clamp. An operator
    /// `prefill_step_size` only lowers it, and decode steps while prefilling
    /// scale with the chunk, never below the default.
    func testProductionPromptChunkFollowsTheFamilyCeilingAndTheOperatorOnlyLowersIt() {
        let glm = ModelRuntime.pagedMLAPromptChunkTokens
        XCTAssertEqual(glm, 2_048)
        let qwenMoE = ModelRuntime.hybridQwenMoEPromptChunkTokens
        XCTAssertEqual(qwenMoE, 2_048)
        // (prefill_step_size, family ceiling, chunk, decode steps while prefilling)
        let cases: [(Int?, Int, Int, Int)] = [
            (nil, 512, 512, 8), (512, 512, 512, 8), (4_096, 512, 512, 8), (256, 512, 256, 8),
            (nil, glm, 2_048, 32), (4_096, glm, 2_048, 32), (1_024, glm, 1_024, 16),
            (512, glm, 512, 8), (256, glm, 256, 8),
            (nil, qwenMoE, 2_048, 32), (1_024, qwenMoE, 1_024, 16), (256, qwenMoE, 256, 8),
        ]
        for (step, ceiling, chunk, steps) in cases {
            let configuration = ModelRuntime.productionContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxBatch: 8,
                queueLimit: nil,
                queueWaitTimeoutMS: nil,
                prefillTokensPerIteration: nil,
                maxContextTokens: 131_072,
                modelID: Self.modelID,
                modelSHA256: Self.modelSHA,
                weightsGeneration: 1,
                prefillStepSize: step,
                maxDecodeLockstepWindow: ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow,
                nativeMTPRoundByteCapacity: nil,
                nativeMTPStatusSink: nil,
                prefillGrouping: .ungrouped,
                promptChunkCeiling: ceiling
            )
            let label = "prefill_step_size \(String(describing: step)), ceiling \(ceiling)"
            XCTAssertEqual(configuration.maxPromptChunkTokens, chunk, label)
            XCTAssertEqual(configuration.maxPrefillTokensPerIteration, 2_048, label)
            XCTAssertEqual(
                min(configuration.maxPromptChunkTokens, configuration.maxPrefillTokensPerIteration),
                chunk,
                label
            )
            XCTAssertEqual(configuration.maxDecodeStepsWhilePrefilling, steps, label)
        }
    }

    /// #2100: at the 2048-token `glm5_next` chunk an active row still takes a
    /// full lockstep window (16 steps) between the chunks of a long prompt
    /// (6,144 tokens: three full chunks).
    func testGLMPromptChunkKeepsActiveRowsDecodingBetweenChunks() async throws {
        let decodeGate = AsyncGate()
        let backend = WindowRecordingBackend(
            scripts: ["active": Array(100 ..< 164), "long": [200, 201]],
            decodeGate: decodeGate
        )
        let configuration = ModelRuntime.productionContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(blockSizeTokens: 256, maxPhysicalBlocks: 64),
            tuple: Self.tuple(),
            maxBatch: 2,
            queueLimit: nil,
            queueWaitTimeoutMS: nil,
            prefillTokensPerIteration: nil,
            maxContextTokens: 8_192,
            modelID: Self.modelID,
            modelSHA256: Self.modelSHA,
            weightsGeneration: 3,
            prefillStepSize: nil,
            maxDecodeLockstepWindow: ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow,
            nativeMTPRoundByteCapacity: nil,
            nativeMTPStatusSink: nil,
            prefillGrouping: .ungrouped,
            promptChunkCeiling: ModelRuntime.pagedMLAPromptChunkTokens
        )
        let scheduler = ContinuousBatchScheduler(
            configuration: configuration,
            allocator: try PagedKVBlockAllocator(blockSizeTokens: 256, maxPhysicalBlocks: 64),
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )
        let active = Task {
            try await scheduler.submit(.init(
                id: "active",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 64,
                temperature: 0.0,
                topP: 1.0
            ))
        }
        try await eventually { await backend.windowCallCount() == 1 }
        let long = Task {
            try await scheduler.submit(.init(
                id: "long",
                conversationKey: "",
                promptTokens: Array(1 ... 6_144),
                maxOutputTokens: 2,
                temperature: 0.0,
                topP: 1.0
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let activeResult = try await active.value
        let longResult = try await long.value
        XCTAssertEqual(activeResult.outputTokens, Array(100 ..< 164))
        XCTAssertEqual(longResult.outputTokens, [200, 201])
        let chunks = await backend.prefillChunks(id: "long")
        XCTAssertEqual(chunks, [2_048, 2_048, 2_048])
        let windows = await backend.windowCalls()
        let whilePrefilling = windows.dropFirst().prefix { !$0.ids.contains("long") }
        XCTAssertGreaterThanOrEqual(whilePrefilling.filter { $0.ids == ["active"] && $0.steps == 16 }.count, 2)
        XCTAssertFalse(whilePrefilling.contains { $0.steps > 16 })
    }

    /// #2451 wide prefill: grouping a row's balanced chunks never changes
    /// them. For every span, the wide forwards' slices, concatenated, are
    /// exactly the chunks the row prefills one forward at a time, each wide
    /// forward fits the bound (or is one chunk), and the slices a forward
    /// carries are recovered from its end alone.
    func testWidePrefillSlicesAreTheBalancedChunksInOrder() {
        for chunk in [2_048, 512, 7] {
            for wide in [4_096, chunk, 3 * chunk + 1] {
                for span in Array(1 ... 300) + Array(stride(from: 301, through: 40_000, by: 37)) + [3_673, 14_126] {
                    var serial: [Int] = []
                    var cursor = 0
                    while cursor < span {
                        let end = ContinuousBatchScheduler.balancedPrefillChunkEnd(
                            cursor: cursor, spanEnd: span, maxChunkTokens: chunk)
                        serial.append(end - cursor)
                        cursor = end
                    }
                    var grouped: [Int] = []
                    cursor = 0
                    while cursor < span {
                        let slices = ContinuousBatchScheduler.widePrefillSlices(
                            cursor: cursor, spanEnd: span, maxChunkTokens: chunk, wideTokens: wide)
                        let tokens = slices.reduce(0, +)
                        XCTAssertTrue(slices.count == 1 || tokens <= wide, "span \(span) slices \(slices)")
                        XCTAssertEqual(
                            ContinuousBatchScheduler.prefillSliceTokens(
                                cursor: cursor, end: cursor + tokens, spanEnd: span, maxChunkTokens: chunk),
                            slices.count > 1 ? slices : nil, "span \(span) at \(cursor)")
                        grouped += slices
                        cursor += tokens
                    }
                    XCTAssertEqual(grouped, serial, "chunk \(chunk) wide \(wide) span \(span)")
                }
            }
        }
        // The #2451 cells: 3,673 tokens in one forward of the two balanced
        // chunks; 14,126 in three forwards of two 2,018-token chunks and one.
        XCTAssertEqual(
            ContinuousBatchScheduler.widePrefillSlices(
                cursor: 0, spanEnd: 3_673, maxChunkTokens: 2_048, wideTokens: 4_096), [1_837, 1_836])
        XCTAssertEqual(
            ContinuousBatchScheduler.widePrefillSlices(
                cursor: 12_108, spanEnd: 14_126, maxChunkTokens: 2_048, wideTokens: 4_096), [2_018])
        // A forward that ends inside a chunk carries no slices.
        XCTAssertNil(ContinuousBatchScheduler.prefillSliceTokens(
            cursor: 0, end: 3_000, spanEnd: 3_673, maxChunkTokens: 2_048))
    }

    /// #2451: the wide forward covers at most two chunks, so a lowered
    /// `prefill_step_size` lowers it too.
    func testGLMWidePrefillIsAtMostTwoChunks() {
        func wide(_ step: Int?) -> Int? {
            ModelRuntime.productionContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(blockSizeTokens: 256, maxPhysicalBlocks: 128),
                tuple: Self.tuple(),
                maxBatch: 2,
                queueLimit: nil,
                queueWaitTimeoutMS: nil,
                prefillTokensPerIteration: nil,
                maxContextTokens: 32_768,
                modelID: Self.modelID,
                modelSHA256: Self.modelSHA,
                weightsGeneration: 3,
                prefillStepSize: step,
                maxDecodeLockstepWindow: ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow,
                nativeMTPRoundByteCapacity: nil,
                nativeMTPStatusSink: nil,
                prefillGrouping: .ungrouped,
                promptChunkCeiling: ModelRuntime.pagedMLAPromptChunkTokens,
                widePrefillChunkTokens: ModelRuntime.pagedMLAWidePrefillTokens
            ).widePrefillChunkTokens
        }
        XCTAssertEqual(wide(nil), 4_096)
        XCTAssertEqual(wide(256), 512)
        XCTAssertEqual(wide(1_024), 2_048)
    }

    /// #2451: an idle `glm5_next` row prefills its 2048-token balanced chunks
    /// two per forward, each forward carrying its chunks as slices; the
    /// serial stride and the reference partition keep wide prefill off.
    func testGLMWidePrefillCarriesTheBalancedChunksAsSlices() async throws {
        func run(_ prompt: Int) async throws -> [ContinuousBatchPrefillInput] {
            let backend = ScriptedBackend(scripts: ["long": [7]])
            let configuration = ModelRuntime.productionContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(blockSizeTokens: 256, maxPhysicalBlocks: 128),
                tuple: Self.tuple(),
                maxBatch: 2,
                queueLimit: nil,
                queueWaitTimeoutMS: nil,
                prefillTokensPerIteration: nil,
                maxContextTokens: 32_768,
                modelID: Self.modelID,
                modelSHA256: Self.modelSHA,
                weightsGeneration: 3,
                prefillStepSize: nil,
                maxDecodeLockstepWindow: ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow,
                nativeMTPRoundByteCapacity: nil,
                nativeMTPStatusSink: nil,
                prefillGrouping: .ungrouped,
                promptChunkCeiling: ModelRuntime.pagedMLAPromptChunkTokens,
                widePrefillChunkTokens: ModelRuntime.pagedMLAWidePrefillTokens
            )
            XCTAssertEqual(configuration.widePrefillChunkTokens, 4_096)
            let scheduler = ContinuousBatchScheduler(
                configuration: configuration,
                allocator: try PagedKVBlockAllocator(blockSizeTokens: 256, maxPhysicalBlocks: 128),
                backend: backend,
                replayAuthority: TestReplayAuthority()
            )
            let result = try await scheduler.submit(.init(
                id: "long", conversationKey: "", promptTokens: Array(1 ... prompt), maxOutputTokens: 1,
                temperature: 0.0, topP: 1.0
            ))
            XCTAssertEqual(result.outputTokens, [7])
            return await backend.prefillInputs()
        }
        let short = try await run(3_673)
        XCTAssertEqual(short.map(\.promptTokens.count), [3_673])
        XCTAssertEqual(short.map(\.prefillSliceTokens), [[1_837, 1_836]])
        let long = try await run(14_126)
        XCTAssertEqual(long.map(\.promptTokens.count), [4_036, 4_036, 4_036, 2_018])
        XCTAssertEqual(long.map(\.prefillSliceTokens), [[2_018, 2_018], [2_018, 2_018], [2_018, 2_018], nil])
        XCTAssertEqual(long.map(\.promptTokenOffset), [0, 4_036, 8_072, 12_108])

        for (stride, reference) in [(true, nil), (false, 512)] as [(Bool, Int?)] {
            let off = ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(), tuple: Self.tuple(), maxActiveRows: 1, decodeHeadroomTokens: 2,
                referencePrefillStepSize: reference, serialPrefillStride: stride, widePrefillChunkTokens: 4_096,
                snapshot: ContinuousBatchSchedulerSnapshot(
                    modelID: Self.modelID, modelSHA256: Self.modelSHA, weightsGeneration: 3))
            XCTAssertNil(off.widePrefillChunkTokens)
        }
    }

    /// #2451: while a row decodes, a long prompt keeps one 2048-token chunk
    /// per forward with wide prefill configured, so the decoding row's wait
    /// per decode window is unchanged.
    func testGLMWidePrefillIsOffWhileARowDecodes() async throws {
        let decodeGate = AsyncGate()
        let backend = WindowRecordingBackend(
            scripts: ["active": Array(100 ..< 164), "long": [200, 201]],
            decodeGate: decodeGate
        )
        let configuration = ModelRuntime.productionContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(blockSizeTokens: 256, maxPhysicalBlocks: 64),
            tuple: Self.tuple(),
            maxBatch: 2,
            queueLimit: nil,
            queueWaitTimeoutMS: nil,
            prefillTokensPerIteration: nil,
            maxContextTokens: 8_192,
            modelID: Self.modelID,
            modelSHA256: Self.modelSHA,
            weightsGeneration: 3,
            prefillStepSize: nil,
            maxDecodeLockstepWindow: ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow,
            nativeMTPRoundByteCapacity: nil,
            nativeMTPStatusSink: nil,
            prefillGrouping: .ungrouped,
            promptChunkCeiling: ModelRuntime.pagedMLAPromptChunkTokens,
            widePrefillChunkTokens: ModelRuntime.pagedMLAWidePrefillTokens
        )
        XCTAssertEqual(configuration.tokenDeliveryTaskLimit, ContinuousBatchSchedulerConfiguration.productionTokenDeliveryTaskLimit)
        XCTAssertEqual(configuration.tokenDeliveryTimeoutNanoseconds, ContinuousBatchSchedulerConfiguration.productionTokenDeliveryTimeoutNanoseconds)
        let scheduler = ContinuousBatchScheduler(
            configuration: configuration,
            allocator: try PagedKVBlockAllocator(blockSizeTokens: 256, maxPhysicalBlocks: 64),
            backend: backend,
            replayAuthority: TestReplayAuthority()
        )
        let active = Task {
            try await scheduler.submit(.init(
                id: "active", conversationKey: "", promptTokens: [1], maxOutputTokens: 64,
                temperature: 0.0, topP: 1.0
            ))
        }
        try await eventually { await backend.windowCallCount() == 1 }
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "", promptTokens: Array(1 ... 6_144), maxOutputTokens: 2,
                temperature: 0.0, topP: 1.0
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()
        _ = try await active.value
        let longResult = try await long.value
        XCTAssertEqual(longResult.outputTokens, [200, 201])
        let chunks = await backend.prefillChunks(id: "long")
        XCTAssertEqual(chunks, [2_048, 2_048, 2_048])
    }

    /// Decode time-share and wide-forward bound decisions: the share is half
    /// the prefill time added to what is owed, capped; prefill yields only
    /// while time is owed and the leading prompt has more than one chunk left;
    /// a wide forward needs no waiting arrival and a measured chunk time that
    /// fits the bound for every chunk it carries (none measured yet: wide only
    /// below `widePrefillUnmeasuredCursorLimit`).
    func testDecodeShareAndWidePrefillBoundDecisions() {
        typealias S = ContinuousBatchScheduler
        typealias C = ContinuousBatchSchedulerConfiguration
        let cap = C.maxDecodeShareNanoseconds
        XCTAssertEqual(C.decodeSharePerPrefillTimeNumerator, 1)
        XCTAssertEqual(C.decodeSharePerPrefillTimeDenominator, 2)
        XCTAssertEqual(S.decodeShareNanoseconds(owed: 0, prefillNanoseconds: 6_500_000_000), 3_250_000_000)
        XCTAssertEqual(S.decodeShareNanoseconds(owed: 1_000, prefillNanoseconds: 2_000), 2_000)
        XCTAssertEqual(S.decodeShareNanoseconds(owed: cap - 1, prefillNanoseconds: 4), cap)
        XCTAssertEqual(S.decodeShareNanoseconds(owed: UInt64.max, prefillNanoseconds: 2), cap)
        XCTAssertEqual(S.decodeShareNanoseconds(owed: 0, prefillNanoseconds: UInt64.max), cap)

        XCTAssertTrue(S.prefillYieldsToDecode(owedNanoseconds: 1, shortPromptLeads: false))
        XCTAssertFalse(S.prefillYieldsToDecode(owedNanoseconds: 1, shortPromptLeads: true))
        XCTAssertFalse(S.prefillYieldsToDecode(owedNanoseconds: 0, shortPromptLeads: false))

        let bound = C.widePrefillForwardBoundNanoseconds
        let limit = C.widePrefillUnmeasuredCursorLimit
        XCTAssertEqual(bound, 2_000_000_000)
        XCTAssertTrue(S.widePrefillFitsBound(lastChunkNanoseconds: nil, chunksPerForward: 2, arrivalWaiting: false, prefillCursor: 0))
        XCTAssertTrue(S.widePrefillFitsBound(lastChunkNanoseconds: nil, chunksPerForward: 2, arrivalWaiting: false, prefillCursor: limit - 1))
        // A cached turn or resumed row deep in its prompt measures a chunk first.
        XCTAssertFalse(S.widePrefillFitsBound(lastChunkNanoseconds: nil, chunksPerForward: 2, arrivalWaiting: false, prefillCursor: limit))
        XCTAssertFalse(S.widePrefillFitsBound(lastChunkNanoseconds: nil, chunksPerForward: 2, arrivalWaiting: true, prefillCursor: 0))
        XCTAssertTrue(S.widePrefillFitsBound(lastChunkNanoseconds: bound / 2, chunksPerForward: 2, arrivalWaiting: false, prefillCursor: 50_000))
        XCTAssertFalse(S.widePrefillFitsBound(lastChunkNanoseconds: bound / 2 + 1, chunksPerForward: 2, arrivalWaiting: false, prefillCursor: 0))
        // A 2048-token GLM chunk at a 100K+ offset (about 6.5 s) never goes wide.
        XCTAssertFalse(S.widePrefillFitsBound(lastChunkNanoseconds: 6_500_000_000, chunksPerForward: 2, arrivalWaiting: false, prefillCursor: 100_000))
        XCTAssertFalse(S.widePrefillFitsBound(lastChunkNanoseconds: UInt64.max, chunksPerForward: 2, arrivalWaiting: false, prefillCursor: 0))
        XCTAssertFalse(S.widePrefillFitsBound(lastChunkNanoseconds: 1, chunksPerForward: 2, arrivalWaiting: true, prefillCursor: 0))
    }

    /// Only the attached batched route enters the arrival gauge: a serial,
    /// unsupported or detached (fallback, rejected, disabled paged KV)
    /// request never does.
    func testOnlyTheAttachedBatchedRouteEntersTheArrivalGauge() {
        let descriptor = Self.descriptor(blockSizeTokens: 256, maxPhysicalBlocks: 128)
        let batched = ContinuousBatchingCapability(
            mode: .canary, maxActiveRows: 8, queueLimit: 16, descriptor: descriptor, unsupportedReason: nil)
        let off = ContinuousBatchingCapability(
            mode: .off, maxActiveRows: 8, queueLimit: 16, descriptor: descriptor, unsupportedReason: nil)
        let unsupported = ContinuousBatchingCapability(
            mode: .canary, maxActiveRows: 8, queueLimit: 16, descriptor: descriptor,
            unsupportedReason: .cachedTurnsNotAccepted)
        typealias R = ModelRuntime
        XCTAssertTrue(R.continuousBatchArrivalTracked(capability: batched, attachDecision: .attached(descriptor)))
        XCTAssertFalse(R.continuousBatchArrivalTracked(capability: batched, attachDecision: .fallback(.kernel)))
        XCTAssertFalse(R.continuousBatchArrivalTracked(capability: batched, attachDecision: .rejected(.allocator)))
        XCTAssertFalse(R.continuousBatchArrivalTracked(capability: batched, attachDecision: .disabled))
        XCTAssertFalse(R.continuousBatchArrivalTracked(capability: off, attachDecision: .attached(descriptor)))
        XCTAssertFalse(R.continuousBatchArrivalTracked(capability: unsupported, attachDecision: .attached(descriptor)))
    }

    /// Gauge lifetimes: an entry counts while its request prepares inside its
    /// permit; after preflight hands it off it counts only for the grace, so
    /// a request cancelled after preflight, or waiting for the serving
    /// permit, stops counting; `end` clears it at once; an entry no exit
    /// ended expires; a disabled gauge (other families) records nothing.
    func testArrivalGaugeHandOffEndAndExpiry() {
        let clock = ManualUptimeClock()
        let gauge = ContinuousBatchArrivalGauge(enabled: true, clock: clock.schedulerClock)
        typealias G = ContinuousBatchArrivalGauge
        XCTAssertFalse(gauge.pending)

        gauge.begin("a")
        XCTAssertTrue(gauge.pending)
        gauge.handOff("a")
        clock.advance(by: G.handOffGraceNanoseconds - 1)
        XCTAssertTrue(gauge.pending)
        clock.advance(by: 1)
        XCTAssertFalse(gauge.pending, "a handed-off entry the serving path never resumed still counts")

        // The serving path begins again inside its permit and ends at submit.
        gauge.begin("b")
        gauge.handOff("b")
        gauge.begin("b")
        clock.advance(by: G.handOffGraceNanoseconds * 2)
        XCTAssertTrue(gauge.pending)
        gauge.end("b")
        XCTAssertFalse(gauge.pending)

        gauge.handOff("never-begun")
        XCTAssertFalse(gauge.pending)

        gauge.begin("c")
        clock.advance(by: G.entryLifetimeNanoseconds - 1)
        XCTAssertTrue(gauge.pending)
        clock.advance(by: 1)
        XCTAssertFalse(gauge.pending)

        let disabled = ContinuousBatchArrivalGauge(enabled: false, clock: clock.schedulerClock)
        disabled.begin("d")
        XCTAssertFalse(disabled.pending)
    }

    /// A row already decoding while a long GLM prompt prefills gets decode
    /// time of at least half each prefill chunk's time before the next chunk
    /// (paid in whole 16-step windows), instead of one 16-step window per
    /// chunk; the prompt keeps its 2048-token chunks.
    func testDecodingRowGetsHalfOfEachPrefillChunksTimeBeforeTheNextChunk() async throws {
        let clock = ManualUptimeClock()
        let backend = TimedShareBackend(
            scripts: ["active": Array(repeating: 5, count: 4_000), "long": [200]],
            prefillNanoseconds: 120_000_000, stepNanoseconds: 1_000_000, clock: clock
        )
        let scheduler = try Self.glmTimedShareScheduler(backend: backend, clock: clock)
        let active = Task {
            try await scheduler.submit(.init(
                id: "active", conversationKey: "", promptTokens: [1], maxOutputTokens: 4_000,
                temperature: 0.0, topP: 1.0
            ))
        }
        try await eventually { await backend.decodeWindowCount() >= 1 }
        let longResult = try await scheduler.submit(.init(
            id: "long", conversationKey: "", promptTokens: Array(1 ... 6_144), maxOutputTokens: 1,
            temperature: 0.0, topP: 1.0
        ))
        XCTAssertEqual(longResult.outputTokens, [200])
        await scheduler.cancel(requestID: "active")
        _ = try? await active.value
        let events = await backend.events()
        let chunks = events.filter { $0.kind == .prefill && $0.id == "long" }
        XCTAssertEqual(chunks.map(\.tokens), [2_048, 2_048, 2_048])
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            let decodeBetween = Self.decodeNanoseconds(events, from: previous.end, to: next.start)
            let half = (previous.end - previous.start) / 2
            XCTAssertGreaterThanOrEqual(decodeBetween, half)
            XCTAssertLessThan(decodeBetween, half + 16 * 1_000_000 + 1)
        }
    }

    /// Every family but GLM pagedMLA schedules as before: one decode window
    /// per prefill chunk, no share, and its gauge records nothing.
    func testOtherFamiliesKeepOneDecodeWindowPerPrefillChunk() async throws {
        let clock = ManualUptimeClock()
        let backend = TimedShareBackend(
            scripts: ["active": Array(repeating: 5, count: 4_000), "long": [200]],
            prefillNanoseconds: 120_000_000, stepNanoseconds: 1_000_000, clock: clock
        )
        let scheduler = try Self.glmTimedShareScheduler(backend: backend, clock: clock, prefillTimeShare: false)
        scheduler.arrivalGauge.begin("ghost")
        XCTAssertFalse(scheduler.arrivalGauge.pending)
        let active = Task {
            try await scheduler.submit(.init(
                id: "active", conversationKey: "", promptTokens: [1], maxOutputTokens: 4_000,
                temperature: 0.0, topP: 1.0
            ))
        }
        try await eventually { await backend.decodeWindowCount() >= 1 }
        _ = try await scheduler.submit(.init(
            id: "long", conversationKey: "", promptTokens: Array(1 ... 6_144), maxOutputTokens: 1,
            temperature: 0.0, topP: 1.0
        ))
        await scheduler.cancel(requestID: "active")
        _ = try? await active.value
        let events = await backend.events()
        let chunks = events.filter { $0.kind == .prefill && $0.id == "long" }
        XCTAssertEqual(chunks.count, 3)
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            XCTAssertLessThanOrEqual(Self.decodeNanoseconds(events, from: previous.end, to: next.start), 16 * 1_000_000)
        }
    }

    /// A one-chunk prompt that arrives while a long prompt prefills beside a
    /// decoding row prefills right after the current chunk, before the
    /// decode share and before the long prompt's next chunk.
    func testShortArrivalPrefillsBeforeTheDecodeShareAndTheLongPromptsNextChunk() async throws {
        let (events, prefills) = try await Self.arrivalDuringLongPrefill(
            arrival: .init(id: "short", conversationKey: "", promptTokens: Array(1 ... 173), maxOutputTokens: 1,
                           temperature: 0.0, topP: 1.0))
        XCTAssertEqual(prefills.map(\.id), ["long", "short", "long", "long"])
        guard prefills.count == 4 else { return }
        // The share would be 60 ms of decode; the bypass waits at most a window.
        XCTAssertLessThanOrEqual(Self.decodeNanoseconds(events, from: prefills[0].end, to: prefills[1].start), 16 * 1_000_000)
    }

    /// A shallow cached turn whose uncached part is one chunk counts as short
    /// by what it has left to prefill, not by its whole prompt; a deep cached
    /// follow-up (a long forward at its offset) waits for the decode share.
    func testShallowCachedTurnWithOneChunkLeftLeadsAndADeepOneWaitsForTheShare() async throws {
        func run(cached: Int) async throws -> (UInt64, Int, [String], UInt64) {
            let stored = ContinuousBatchSerialConversationCache(
                layers: [KVCacheSimple()], recurrentCheckpoints: [], tokenCount: cached, promptSnapshot: true)
            let (events, prefills) = try await Self.arrivalDuringLongPrefill(
                arrival: .init(id: "cached", conversationKey: "conv:cached", promptTokens: Array(1 ... cached + 173),
                               maxOutputTokens: 1, temperature: 0.0, cachedPromptTokens: cached,
                               promptSnapshotCache: stored))
            guard prefills.count == 4 else { return (0, 0, prefills.map(\.id), 0) }
            return (Self.decodeNanoseconds(events, from: prefills[0].end, to: prefills[1].start),
                    prefills[1].tokens, prefills.map(\.id), prefills[0].end - prefills[0].start)
        }
        let shallow = try await run(cached: 1_024)
        XCTAssertEqual(shallow.2, ["long", "cached", "long", "long"])
        XCTAssertEqual(shallow.1, 173)
        XCTAssertLessThanOrEqual(shallow.0, 16 * 1_000_000)

        let deep = try await run(cached: 6_144)
        XCTAssertEqual(deep.2, ["long", "cached", "long", "long"])
        XCTAssertEqual(deep.1, 173)
        XCTAssertGreaterThanOrEqual(deep.0, deep.3 / 2)
    }

    /// A request still in runtime preparation when a long prompt's forward
    /// ends (it waits on the model container, which the next forward would
    /// hold) is admitted and prefilled before that prompt's next forward: the
    /// pump holds the long prompt's turn until the request submits.
    func testLongPromptsNextForwardWaitsForARequestStillInPreparation() async throws {
        let clock = ManualUptimeClock()
        let backend = TimedShareBackend(
            scripts: ["long": [200], "short": [300]],
            prefillNanoseconds: 120_000_000, stepNanoseconds: 1_000_000, clock: clock, holdFirstPrefillOf: "long"
        )
        let scheduler = try Self.glmTimedShareScheduler(backend: backend, clock: clock)
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "", promptTokens: Array(1 ... 6_144), maxOutputTokens: 1,
                temperature: 0.0, topP: 1.0
            ))
        }
        try await eventually { await backend.prefillsStarted(id: "long") == 1 }
        scheduler.arrivalGauge.begin("short")
        await backend.releaseHeldPrefill()
        // The pump now holds the long prompt's next turn on the clock.
        try await eventually { clock.sleeperCount == 1 }
        let holdStarted = clock.now()
        let short = Task {
            try await scheduler.submit(.init(
                id: "short", conversationKey: "", promptTokens: Array(1 ... 173), maxOutputTokens: 1,
                temperature: 0.0, topP: 1.0
            ))
        }
        try await eventually {
            clock.advance(by: 2_000_000)
            return await backend.prefillsStarted(id: "short") == 1
        }
        let shortResult = try await short.value
        XCTAssertEqual(shortResult.outputTokens, [300])
        _ = try await long.value
        let order = await backend.events().filter { $0.kind == .prefill }.map(\.id)
        XCTAssertEqual(order, ["long", "short", "long"])
        XCTAssertLessThan(clock.now() - holdStarted,
                          ContinuousBatchSchedulerConfiguration.arrivalPreparationWaitNanoseconds)
        XCTAssertFalse(scheduler.arrivalGauge.pending)
    }

    /// The preparation hold never stalls decode: with a row decoding, a
    /// pending entry does not hold the long prompt (the pump never sleeps).
    func testPreparationHoldNeverRunsWhileARowDecodes() async throws {
        let clock = ManualUptimeClock()
        let backend = TimedShareBackend(
            scripts: ["active": Array(repeating: 5, count: 4_000), "long": [200]],
            prefillNanoseconds: 120_000_000, stepNanoseconds: 1_000_000, clock: clock
        )
        let scheduler = try Self.glmTimedShareScheduler(backend: backend, clock: clock)
        let active = Task {
            try await scheduler.submit(.init(
                id: "active", conversationKey: "", promptTokens: [1], maxOutputTokens: 4_000,
                temperature: 0.0, topP: 1.0
            ))
        }
        try await eventually { await backend.decodeWindowCount() >= 1 }
        scheduler.arrivalGauge.begin("ghost")
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "", promptTokens: Array(1 ... 6_144), maxOutputTokens: 1,
                temperature: 0.0, topP: 1.0
            ))
        }
        try await eventually {
            if clock.sleepCallCount > 0 { return true }
            return await backend.prefillsStarted(id: "long") == 3
        }
        XCTAssertEqual(clock.sleepCallCount, 0)
        guard clock.sleepCallCount == 0 else {
            clock.advance(by: 10_000_000_000)
            await scheduler.cancel(requestID: "active")
            await scheduler.cancel(requestID: "long")
            return
        }
        let longResult = try await long.value
        XCTAssertEqual(longResult.outputTokens, [200])
        await scheduler.cancel(requestID: "active")
        _ = try? await active.value
    }

    /// The preparation hold needs a free row slot: with every slot taken, an
    /// arrival could not be admitted anyway, so the long prompt never waits.
    func testPreparationHoldNeedsAFreeRowSlot() async throws {
        let clock = ManualUptimeClock()
        let backend = TimedShareBackend(
            scripts: ["long": [200]], prefillNanoseconds: 120_000_000, stepNanoseconds: 1_000_000, clock: clock
        )
        let scheduler = try Self.glmTimedShareScheduler(backend: backend, clock: clock, maxBatch: 1)
        scheduler.arrivalGauge.begin("ghost")
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "", promptTokens: Array(1 ... 6_144), maxOutputTokens: 1,
                temperature: 0.0, topP: 1.0
            ))
        }
        try await eventually {
            if clock.sleepCallCount > 0 { return true }
            return await backend.prefillsStarted(id: "long") == 2
        }
        XCTAssertEqual(clock.sleepCallCount, 0)
        guard clock.sleepCallCount == 0 else {
            clock.advance(by: 10_000_000_000)
            await scheduler.cancel(requestID: "long")
            return
        }
        let longResult = try await long.value
        XCTAssertEqual(longResult.outputTokens, [200])
    }

    /// The preparation hold ends on drain, backend cancellation, fail-closed
    /// cleanup or its deadline; a drain started during a hold ends it at the
    /// next wake, not at the deadline.
    func testPreparationHoldEndsOnDrainCancellationOrFailClosed() async throws {
        typealias S = ContinuousBatchScheduler
        XCTAssertTrue(S.preparationHoldMayContinue(
            draining: false, backendCancellationPending: false, cleanupFailedClosed: false, now: 1, deadline: 2))
        XCTAssertFalse(S.preparationHoldMayContinue(
            draining: true, backendCancellationPending: false, cleanupFailedClosed: false, now: 1, deadline: 2))
        XCTAssertFalse(S.preparationHoldMayContinue(
            draining: false, backendCancellationPending: true, cleanupFailedClosed: false, now: 1, deadline: 2))
        XCTAssertFalse(S.preparationHoldMayContinue(
            draining: false, backendCancellationPending: false, cleanupFailedClosed: true, now: 1, deadline: 2))
        XCTAssertFalse(S.preparationHoldMayContinue(
            draining: false, backendCancellationPending: false, cleanupFailedClosed: false, now: 2, deadline: 2))

        let clock = ManualUptimeClock()
        let backend = TimedShareBackend(
            scripts: ["long": [200]], prefillNanoseconds: 120_000_000, stepNanoseconds: 1_000_000, clock: clock,
            holdFirstPrefillOf: "long"
        )
        let scheduler = try Self.glmTimedShareScheduler(backend: backend, clock: clock)
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "", promptTokens: Array(1 ... 6_144), maxOutputTokens: 1,
                temperature: 0.0, topP: 1.0
            ))
        }
        try await eventually { await backend.prefillsStarted(id: "long") == 1 }
        scheduler.arrivalGauge.begin("ghost")
        await backend.releaseHeldPrefill()
        try await eventually { clock.sleeperCount == 1 }
        let holdStarted = clock.now()
        let drain = Task { try await scheduler.drain() }
        try await eventually {
            clock.advance(by: 2_000_000)
            return await backend.prefillsStarted(id: "long") == 2
        }
        let next = await backend.events().filter { $0.kind == .prefill }.dropFirst().first
        XCTAssertLessThan((next?.start ?? .max) - holdStarted, 100_000_000)
        XCTAssertTrue(scheduler.arrivalGauge.pending)
        _ = try await long.value
        _ = try? await drain.value
    }

    /// A wide forward is taken while the row's measured chunk time fits the
    /// bound and stops once a forward shows it would not.
    func testWideForwardStopsAfterASlowChunk() async throws {
        func forwards(prefillNanoseconds: UInt64) async throws -> [Int] {
            let clock = ManualUptimeClock()
            let backend = TimedShareBackend(
                scripts: ["long": [200]], prefillNanoseconds: prefillNanoseconds, stepNanoseconds: 1_000_000,
                clock: clock
            )
            let scheduler = try Self.glmTimedShareScheduler(backend: backend, clock: clock)
            _ = try await scheduler.submit(.init(
                id: "long", conversationKey: "", promptTokens: Array(1 ... 8_192), maxOutputTokens: 1,
                temperature: 0.0, topP: 1.0
            ))
            return await backend.events().filter { $0.kind == .prefill }.map(\.tokens)
        }
        // 4096 tokens in 100 ms: 50 ms a chunk, two fit 2 s.
        let fast = try await forwards(prefillNanoseconds: 100_000_000)
        XCTAssertEqual(fast, [4_096, 4_096])
        // 4096 tokens in 5 s: 2.5 s a chunk, so the rest goes one chunk a forward.
        let slow = try await forwards(prefillNanoseconds: 5_000_000_000)
        XCTAssertEqual(slow, [4_096, 2_048, 2_048])
    }

    /// Parking a row resets its chunk measurement: after its resume at offset
    /// 0 its first forward may be wide again even though its forwards before
    /// the park were slow.
    func testParkAndResumeResetTheChunkMeasurement() async throws {
        let clock = ManualUptimeClock()
        let backend = TimedShareBackend(
            scripts: ["local": [200]], prefillNanoseconds: 5_000_000_000, stepNanoseconds: 1_000_000,
            clock: clock, holdFirstPrefillOf: "local"
        )
        let scheduler = try Self.glmTimedShareScheduler(backend: backend, clock: clock)
        let lease = LocalPreemptionLease()
        let local = Task {
            try await scheduler.submit(.init(
                id: "local", conversationKey: "", promptTokens: Array(1 ... 8_192), maxOutputTokens: 1,
                temperature: 0.0, topP: 1.0, localLease: lease
            ))
        }
        try await eventually { await backend.prefillsStarted(id: "local") == 1 }
        // A native-MTP buyer arrived: local rows park at the next pump pass.
        await scheduler.yieldLocalRowsToNativeMTPBuyer()
        await backend.releaseHeldPrefill()
        let result = try await local.value
        XCTAssertEqual(result.outputTokens, [200])
        let forwards = await backend.events().filter { $0.kind == .prefill }.map(\.tokens)
        // Wide (unmeasured), park; after the resume wide again (measurement
        // reset), then one chunk a forward (measured slow).
        XCTAssertEqual(forwards, [4_096, 4_096, 2_048, 2_048])
    }

    /// Runs `arrival` while a long prompt's first chunk is in its forward
    /// beside a decoding row, and returns the backend events and the
    /// non-decoding prefills in order.
    private static func arrivalDuringLongPrefill(
        arrival: ContinuousBatchSchedulerRequest
    ) async throws -> ([TimedShareBackend.Event], [TimedShareBackend.Event]) {
        let clock = ManualUptimeClock()
        let backend = TimedShareBackend(
            scripts: ["active": Array(repeating: 5, count: 4_000), "long": [200], arrival.id: [300]],
            prefillNanoseconds: 120_000_000, stepNanoseconds: 1_000_000, clock: clock, holdFirstPrefillOf: "long"
        )
        let scheduler = try glmTimedShareScheduler(backend: backend, clock: clock, maxBatch: 3)
        let active = Task {
            try await scheduler.submit(.init(
                id: "active", conversationKey: "", promptTokens: [1], maxOutputTokens: 4_000,
                temperature: 0.0, topP: 1.0
            ))
        }
        try await eventually { await backend.decodeWindowCount() >= 1 }
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "", promptTokens: Array(1 ... 6_144), maxOutputTokens: 1,
                temperature: 0.0, topP: 1.0
            ))
        }
        try await eventually { await backend.prefillsStarted(id: "long") == 1 }
        let arriving = Task { try await scheduler.submit(arrival) }
        try await eventually { await scheduler.arrivingCountForTest() == 1 }
        await backend.releaseHeldPrefill()
        let result = try await arriving.value
        XCTAssertEqual(result.outputTokens, [300])
        _ = try await long.value
        await scheduler.cancel(requestID: "active")
        _ = try? await active.value
        let events = await backend.events()
        return (events, events.filter { $0.kind == .prefill && $0.id != "active" })
    }

    private static func decodeNanoseconds(_ events: [TimedShareBackend.Event], from: UInt64, to: UInt64) -> UInt64 {
        events.filter { $0.kind == .decode && $0.start >= from && $0.end <= to }
            .reduce(UInt64(0)) { $0 + ($1.end - $1.start) }
    }

    private static func glmTimedShareScheduler(
        backend: TimedShareBackend,
        clock: ManualUptimeClock,
        maxBatch: Int = 2,
        prefillTimeShare: Bool = true
    ) throws -> ContinuousBatchScheduler {
        let configuration = ModelRuntime.productionContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(blockSizeTokens: 256, maxPhysicalBlocks: 128),
            tuple: Self.tuple(),
            maxBatch: maxBatch,
            queueLimit: nil,
            queueWaitTimeoutMS: nil,
            prefillTokensPerIteration: nil,
            maxContextTokens: 16_384,
            modelID: Self.modelID,
            modelSHA256: Self.modelSHA,
            weightsGeneration: 3,
            prefillStepSize: nil,
            maxDecodeLockstepWindow: ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow,
            nativeMTPRoundByteCapacity: nil,
            nativeMTPStatusSink: nil,
            prefillGrouping: .ungrouped,
            promptChunkCeiling: ModelRuntime.pagedMLAPromptChunkTokens,
            widePrefillChunkTokens: ModelRuntime.pagedMLAWidePrefillTokens,
            prefillTimeShare: prefillTimeShare
        )
        return ContinuousBatchScheduler(
            configuration: configuration,
            allocator: try PagedKVBlockAllocator(blockSizeTokens: 256, maxPhysicalBlocks: 128),
            backend: backend,
            replayAuthority: TestReplayAuthority(),
            clock: clock.schedulerClock
        )
    }

    /// #2402 / SPEC-038 FR-CB2: four equal 4,096-token prompts arriving
    /// together on an idle hybrid Qwen MoE scheduler (2048-token chunk, idle
    /// cohort sized by 512) prefill one row per forward: no forward carries
    /// more than 2,048 prompt tokens, the shape measured before the chunk
    /// rose, and every row keeps the chunks it prefills alone. Without the
    /// cohort bound the four rows would share 8,192-token forwards.
    func testHybridQwenMoEIdleCohortKeepsEveryPrefillForwardWithinTheMeasuredShape() async throws {
        func run(_ ids: [String], idleCohortChunk: Int?) async throws -> ScriptedBackend {
            let backend = ScriptedBackend(scripts: Dictionary(uniqueKeysWithValues: ids.map { ($0, [7]) }))
            let configuration = ModelRuntime.productionContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(blockSizeTokens: 256, maxPhysicalBlocks: 128),
                tuple: Self.tuple(),
                maxBatch: 4,
                queueLimit: nil,
                queueWaitTimeoutMS: nil,
                prefillTokensPerIteration: nil,
                maxContextTokens: 8_192,
                modelID: Self.modelID,
                modelSHA256: Self.modelSHA,
                weightsGeneration: 3,
                prefillStepSize: nil,
                maxDecodeLockstepWindow: ContinuousBatchSchedulerConfiguration.defaultDecodeLockstepWindow,
                nativeMTPRoundByteCapacity: nil,
                nativeMTPStatusSink: nil,
                prefillGrouping: .unconstrained,
                promptChunkCeiling: ModelRuntime.hybridQwenMoEPromptChunkTokens,
                idlePrefillCohortChunkTokens: idleCohortChunk,
                allowsRaggedPrefillOffsets: true
            )
            let scheduler = ContinuousBatchScheduler(
                configuration: configuration,
                allocator: try PagedKVBlockAllocator(blockSizeTokens: 256, maxPhysicalBlocks: 128),
                backend: backend,
                replayAuthority: TestReplayAuthority()
            )
            let installed = await scheduler.installLabBatchComposition(ids)
            XCTAssertTrue(installed)
            let tasks = ids.map { id in
                Task {
                    try await scheduler.submit(.init(
                        id: id, conversationKey: "", promptTokens: Array(1 ... 4_096), maxOutputTokens: 1
                    ))
                }
            }
            for task in tasks { _ = try await task.value }
            return backend
        }
        let ids = ["r0", "r1", "r2", "r3"]
        let measuredCohortChunk = ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens
        let together = try await run(ids, idleCohortChunk: measuredCohortChunk)
        let alone = try await run(["r0"], idleCohortChunk: measuredCohortChunk)
        let unbounded = try await run(ids, idleCohortChunk: nil)

        let aloneChunks = await alone.prefillInputs().map(\.promptTokens.count)
        XCTAssertEqual(aloneChunks, [2_048, 2_048])
        let forwards = await together.prefillTokenCountsByCall()
        XCTAssertEqual(forwards, Array(repeating: 2_048, count: 8))
        let inputs = await together.prefillInputs()
        for id in ids {
            XCTAssertEqual(inputs.filter { $0.requestID == id }.map(\.promptTokens.count), aloneChunks, id)
        }
        let unboundedForwards = await unbounded.prefillTokenCountsByCall()
        XCTAssertEqual(unboundedForwards, [8_192, 8_192])
    }

    private func decodeWindowsWhileAPromptPrefills(
        maxDecodeStepsWhilePrefilling: Int
    ) async throws -> [(ids: [String], steps: Int)] {
        let decodeGate = AsyncGate()
        let backend = WindowRecordingBackend(
            scripts: [
                "active": Array(100 ..< 124),
                "long": [200, 201],
            ],
            decodeGate: decodeGate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            maxPromptChunkTokens: 2,
            tokenDeliveryBufferLimit: 64,
            maxDecodeLockstepWindow: 8,
            maxDecodeStepsWhilePrefilling: maxDecodeStepsWhilePrefilling,
            backend: backend
        )
        let active = Task {
            try await scheduler.submit(.init(
                id: "active",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 24,
                temperature: 0.0,
                topP: 1.0
            ))
        }
        try await eventually { await backend.windowCallCount() == 1 }
        let long = Task {
            try await scheduler.submit(.init(
                id: "long",
                conversationKey: "",
                promptTokens: Array(1 ... 9),
                maxOutputTokens: 2,
                temperature: 0.0,
                topP: 1.0
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let activeResult = try await active.value
        let longResult = try await long.value
        XCTAssertEqual(activeResult.outputTokens, Array(100 ..< 124))
        XCTAssertEqual(longResult.outputTokens, [200, 201])
        let windows = await backend.windowCalls()
        XCTAssertEqual(windows.first?.ids, ["active"])
        XCTAssertEqual(windows.first?.steps, 8)
        return windows
    }

    func testPrefillBatchesCompatibleChunksWithinRowAndTokenBudgets() async throws {
        let prefillGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: [
                "row-1": [101], "row-2": [102], "row-3": [103], "row-4": [104], "row-5": [105],
            ],
            prefillGate: prefillGate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 5,
            maxPromptChunkTokens: 2,
            maxPrefillRowsPerIteration: 2,
            maxPrefillTokensPerIteration: 4,
            backend: backend
        )

        let first = Task {
            try await scheduler.submit(.init(
                id: "row-1",
                conversationKey: "",
                promptTokens: [1, 2, 3],
                maxOutputTokens: 1,
                temperature: 0.0,
                topP: 1.0
            ))
        }
        try await eventually { await backend.prefillCallCount() == 1 }

        let rest = (2...5).map { index in
            Task {
                try await scheduler.submit(.init(
                    id: "row-\(index)",
                    conversationKey: "",
                    promptTokens: [index * 10 + 1, index * 10 + 2, index * 10 + 3],
                    maxOutputTokens: 1,
                    temperature: 0.0,
                    topP: 1.0
                ))
            }
        }
        try await eventually { await scheduler.metrics().waitingCount >= 4 }
        await prefillGate.open()

        let firstResult = try await first.value
        var restResults: [ContinuousBatchSchedulerResult] = []
        for task in rest {
            restResults.append(try await task.value)
        }

        XCTAssertEqual(firstResult.outputTokens, [101])
        XCTAssertEqual(restResults.map(\.outputTokens), [[102], [103], [104], [105]])

        let prefillOrder = await backend.prefillOrder()
        let pairedPrefills = prefillOrder.filter { $0.count == 2 }
        XCTAssertGreaterThanOrEqual(pairedPrefills.count, 2)
        XCTAssertEqual(
            Set(pairedPrefills.flatMap { $0 }),
            Set(["row-2", "row-3", "row-4", "row-5"])
        )
        XCTAssertTrue(prefillOrder.allSatisfy { $0.count <= 2 })
        let tokenCounts = await backend.prefillTokenCountsByCall()
        XCTAssertTrue(tokenCounts.allSatisfy { $0 <= 4 })

        let committed = await backend.prefillCommittedCounts()
        let pairedCommitted = committed.filter { $0.count == 2 }
        XCTAssertGreaterThanOrEqual(pairedCommitted.count, 2)
        XCTAssertTrue(pairedCommitted.allSatisfy {
            $0.values.allSatisfy { $0 == 0 || $0 == 2 }
        })
        let metrics = await scheduler.metrics()
        XCTAssertEqual(metrics.slotsFree, metrics.slotsTotal)
    }

    /// #2478 (SPEC-038 v0.3.66): rows that arrive while the head's prompt
    /// prefills with no row decoding do not join the head's forwards at
    /// their offset 0. The head's first token pays for no peer chunk, and
    /// the arrivals stay at one offset and prefill together after it.
    func testIdleRaggedArrivalsWaitForTheHeadAndCoalesceAtOneOffset() async throws {
        let prefillGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["row-1": [101], "row-2": [102], "row-3": [103]],
            prefillGate: prefillGate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 3,
            maxPromptChunkTokens: 2,
            maxPrefillRowsPerIteration: 3,
            maxPrefillTokensPerIteration: 6,
            allowsRaggedPrefillOffsets: true,
            backend: backend
        )

        let first = Task {
            try await scheduler.submit(.init(
                id: "row-1",
                conversationKey: "",
                promptTokens: [1, 2, 3, 4],
                maxOutputTokens: 1,
                temperature: 0.0,
                topP: 1.0
            ))
        }
        try await eventually { await backend.prefillCallCount() == 1 }
        let rest = (2...3).map { index in
            Task {
                try await scheduler.submit(.init(
                    id: "row-\(index)",
                    conversationKey: "",
                    promptTokens: [index * 10 + 1, index * 10 + 2, index * 10 + 3, index * 10 + 4],
                    maxOutputTokens: 1,
                    temperature: 0.0,
                    topP: 1.0
                ))
            }
        }
        // waitingCount includes binding checks; wait for both submissions to
        // attach before releasing the in-flight first chunk.
        try await eventually {
            let metrics = await scheduler.metrics()
            return metrics.waitingCount == 2 && metrics.attachedWaiters == 3
        }
        await prefillGate.open()

        let firstResult = try await first.value
        var restResults: [ContinuousBatchSchedulerResult] = []
        for task in rest {
            restResults.append(try await task.value)
        }
        XCTAssertEqual(firstResult.outputTokens, [101])
        XCTAssertEqual(restResults.map(\.outputTokens), [[102], [103]])

        let committed = await backend.prefillCommittedCounts()
        let targets = await backend.prefillTargetCounts()
        XCTAssertEqual(committed.count, targets.count)
        // The head prefills alone; the two arrivals share one forward at
        // offset 0 once the head's prompt is done.
        XCTAssertEqual(Array(committed.prefix(3)), [["row-1": 0], ["row-1": 2], ["row-2": 0, "row-3": 0]])
        XCTAssertFalse(committed.contains { $0["row-1"] != nil && $0.count > 1 }, "\(committed)")
        // Every call advances all of its rows by one shared chunk length.
        for (callCommitted, callTargets) in zip(committed, targets) {
            let lengths = Set(callCommitted.map { id, start in (callTargets[id] ?? start) - start })
            XCTAssertEqual(lengths.count, 1, "\(callCommitted) -> \(callTargets)")
        }
        let tokenCounts = await backend.prefillTokenCountsByCall()
        XCTAssertTrue(tokenCounts.allSatisfy { $0 <= 6 })
        let metrics = await scheduler.metrics()
        XCTAssertEqual(metrics.slotsFree, metrics.slotsTotal)
    }

    func testRaggedPrefillGroupingKeepsTheHeadChunkWhenItAdvancesMostTokens() {
        let group = ContinuousBatchPrefillGrouping.select(
            [
                .init(requestID: "a", promptOffset: 0, naturalChunkTokens: 512, sharesRaggedOffsets: true),
                .init(requestID: "b", promptOffset: 900, naturalChunkTokens: 300, sharesRaggedOffsets: true),
                .init(requestID: "c", promptOffset: 512, naturalChunkTokens: 512, sharesRaggedOffsets: true),
                .init(requestID: "d", promptOffset: 100, naturalChunkTokens: 260, sharesRaggedOffsets: true),
            ],
            maxRows: 4,
            tokenBudget: 1024
        )
        XCTAssertEqual(group, ContinuousBatchPrefillGroup(chunkTokens: 512, requestIDs: ["a", "c"]))
    }

    func testRaggedPrefillGroupingNeverShortensARowsChunkToMeetAPeer() {
        // Shortening the head to b's or d's final chunk would advance more
        // tokens, but it would change a's chunk partition (and its later
        // chunks) from the one a takes alone. Only rows whose own next chunk
        // is the head's join.
        let group = ContinuousBatchPrefillGrouping.select(
            [
                .init(requestID: "a", promptOffset: 600, naturalChunkTokens: 512, sharesRaggedOffsets: true),
                .init(requestID: "b", promptOffset: 900, naturalChunkTokens: 300, sharesRaggedOffsets: true),
                .init(requestID: "c", promptOffset: 1100, naturalChunkTokens: 512, sharesRaggedOffsets: true),
                .init(requestID: "d", promptOffset: 700, naturalChunkTokens: 260, sharesRaggedOffsets: true),
            ],
            maxRows: 4,
            tokenBudget: 2048
        )
        XCTAssertEqual(group, ContinuousBatchPrefillGroup(chunkTokens: 512, requestIDs: ["a", "c"]))
        // A 40-token final head chunk never cuts a peer's chunk either.
        let finalHead = ContinuousBatchPrefillGrouping.select(
            [
                .init(requestID: "head", promptOffset: 1000, naturalChunkTokens: 40, sharesRaggedOffsets: true),
                .init(requestID: "long", promptOffset: 0, naturalChunkTokens: 512, sharesRaggedOffsets: true),
                .init(requestID: "short", promptOffset: 800, naturalChunkTokens: 70, sharesRaggedOffsets: true),
                .init(requestID: "same", promptOffset: 900, naturalChunkTokens: 40, sharesRaggedOffsets: true),
            ],
            maxRows: 4,
            tokenBudget: 1024
        )
        XCTAssertEqual(finalHead, ContinuousBatchPrefillGroup(chunkTokens: 40, requestIDs: ["head", "same"]))
    }

    func testRaggedPrefillGroupingKeepsChunksBelowTheGroupingBoundAlone() {
        func group(_ chunk: Int) -> ContinuousBatchPrefillGroup? {
            ContinuousBatchPrefillGrouping.select(
                [
                    .init(requestID: "a", promptOffset: 40, naturalChunkTokens: chunk, sharesRaggedOffsets: true),
                    .init(requestID: "b", promptOffset: 20, naturalChunkTokens: chunk, sharesRaggedOffsets: true),
                    .init(requestID: "c", promptOffset: 40, naturalChunkTokens: chunk, sharesRaggedOffsets: true),
                ],
                maxRows: 4,
                tokenBudget: 2048,
                minimumGroupedChunkTokens: 33
            )
        }
        // Below the bound neither a ragged peer (b) nor an equal-offset peer
        // (c) shares the head's forward.
        XCTAssertEqual(group(32), ContinuousBatchPrefillGroup(chunkTokens: 32, requestIDs: ["a"]))
        XCTAssertEqual(group(33), ContinuousBatchPrefillGroup(chunkTokens: 33, requestIDs: ["a", "b", "c"]))
    }

    func testRaggedPrefillGroupingCapsTheKeySpread() {
        // A peer joins a ragged group only while (max offset + chunk) <=
        // 2 x (min offset + chunk): the head at offset 0 with a 260-token
        // chunk cannot pad its keys out to a row at offset 900.
        XCTAssertEqual(ContinuousBatchPrefillGrouping.maxRaggedKeySpreadFactor, 2)
        XCTAssertTrue(ContinuousBatchPrefillGrouping.withinKeySpread(minOffset: 0, maxOffset: 512, chunkTokens: 512))
        XCTAssertFalse(ContinuousBatchPrefillGrouping.withinKeySpread(minOffset: 0, maxOffset: 513, chunkTokens: 512))
        let group = ContinuousBatchPrefillGrouping.select(
            [
                .init(requestID: "a", promptOffset: 0, naturalChunkTokens: 512, sharesRaggedOffsets: true),
                .init(requestID: "b", promptOffset: 900, naturalChunkTokens: 300, sharesRaggedOffsets: true),
                .init(requestID: "c", promptOffset: 512, naturalChunkTokens: 512, sharesRaggedOffsets: true),
                .init(requestID: "d", promptOffset: 100, naturalChunkTokens: 260, sharesRaggedOffsets: true),
                .init(requestID: "far", promptOffset: 4000, naturalChunkTokens: 512, sharesRaggedOffsets: true),
            ],
            maxRows: 4,
            tokenBudget: 2048
        )
        // Without the cap the 512-token chunk would also take far.
        XCTAssertEqual(group, ContinuousBatchPrefillGroup(chunkTokens: 512, requestIDs: ["a", "c"]))
        // Equal offsets are never limited by the cap.
        let same = ContinuousBatchPrefillGrouping.select(
            (0 ..< 4).map {
                ContinuousBatchPrefillCandidate(requestID: "s\($0)", promptOffset: 3000, naturalChunkTokens: 256, sharesRaggedOffsets: false)
            },
            maxRows: 4,
            tokenBudget: 2048
        )
        XCTAssertEqual(same?.requestIDs, ["s0", "s1", "s2", "s3"])
    }

    func testRaggedPrefillGroupingKeepsNativeRowsAtTheHeadOffset() {
        let group = ContinuousBatchPrefillGrouping.select(
            [
                .init(requestID: "head", promptOffset: 0, naturalChunkTokens: 4, sharesRaggedOffsets: true),
                .init(requestID: "native-elsewhere", promptOffset: 4, naturalChunkTokens: 4, sharesRaggedOffsets: false),
                .init(requestID: "native-same", promptOffset: 0, naturalChunkTokens: 4, sharesRaggedOffsets: false),
                .init(requestID: "ordinary-elsewhere", promptOffset: 8, naturalChunkTokens: 4, sharesRaggedOffsets: true),
                .init(requestID: "ordinary-same", promptOffset: 0, naturalChunkTokens: 4, sharesRaggedOffsets: true),
            ],
            maxRows: 8,
            tokenBudget: 64
        )
        XCTAssertEqual(
            group,
            ContinuousBatchPrefillGroup(chunkTokens: 4, requestIDs: ["head", "native-same", "ordinary-same"])
        )
    }

    func testQwenNativeRaggedCapabilityPreservesFCFSHeadAndChunkBoundaries() {
        let group = ContinuousBatchPrefillGrouping.select(
            [
                // The FCFS head fixes the group's 64-token chunk even though
                // a later row has more prompt remaining.
                .init(requestID: "head", promptOffset: 128, naturalChunkTokens: 64, sharesRaggedOffsets: true),
                .init(requestID: "native", promptOffset: 64, naturalChunkTokens: 64, sharesRaggedOffsets: true),
                .init(requestID: "short-final", promptOffset: 32, naturalChunkTokens: 32, sharesRaggedOffsets: true),
                .init(requestID: "ordinary", promptOffset: 96, naturalChunkTokens: 64, sharesRaggedOffsets: true),
            ],
            maxRows: 4,
            tokenBudget: 256,
            minimumGroupedChunkTokens: 33
        )
        XCTAssertEqual(
            group,
            ContinuousBatchPrefillGroup(chunkTokens: 64, requestIDs: ["head", "native", "ordinary"])
        )
    }

    /// #2478 (SPEC-038 v0.3.66): the R015 `s4-p1536-o512` gated shape. The
    /// head is one 385-token chunk into its 1540-token prompt when three rows
    /// arrive at offset 0. Without the flag (rows decoding) the leftover
    /// budget takes two of them into the head's forward and leaves the third
    /// behind; with it (no row decoding) none joins, so all three stay at
    /// offset 0. Rows at the head's offset, and a row at another offset that
    /// finishes with the head, are unaffected.
    func testIdleRaggedPeersJoinTheHeadOnlyWhenTheyFinishWithIt() {
        func candidate(_ id: String, offset: Int, remaining: Int) -> ContinuousBatchPrefillCandidate {
            .init(requestID: id, promptOffset: offset, naturalChunkTokens: 385,
                  sharesRaggedOffsets: true, remainingPromptTokens: remaining)
        }
        let arrivals = [
            candidate("head", offset: 385, remaining: 1_155),
            candidate("r1", offset: 0, remaining: 1_540),
            candidate("r2", offset: 0, remaining: 1_540),
            candidate("r3", offset: 0, remaining: 1_540),
        ]
        func select(_ candidates: [ContinuousBatchPrefillCandidate], idle: Bool) -> [String]? {
            ContinuousBatchPrefillGrouping.select(
                candidates, maxRows: 4, tokenBudget: 2_048, cohortTokenBudget: 2_048,
                otherOffsetPeersFinishWithHead: idle
            )?.requestIDs
        }
        XCTAssertEqual(select(arrivals, idle: false), ["head", "r1", "r2"])
        XCTAssertEqual(select(arrivals, idle: true), ["head"])
        // Once the head is done the arrivals are one equal-offset cohort.
        XCTAssertEqual(select(Array(arrivals.dropFirst()), idle: true), ["r1", "r2", "r3"])
        // Same-offset peers keep the v0.3.46 leftover rule; a ragged peer
        // that finishes with the head still shares its forward.
        let mixed = [
            candidate("head", offset: 385, remaining: 1_155),
            candidate("same-offset", offset: 385, remaining: 1_540),
            candidate("finishes", offset: 770, remaining: 1_155),
            candidate("ragged", offset: 200, remaining: 1_340),
        ]
        XCTAssertEqual(select(mixed, idle: true), ["head", "same-offset", "finishes"])
        XCTAssertEqual(select(mixed, idle: false), ["head", "same-offset", "finishes", "ragged"])
    }

    /// #2478 (SPEC-038 v0.3.66): with no row decoding, rows arriving while
    /// a native row's prompt prefills (the R015 gated cells' first native
    /// row) wait for its first token, with or without the Qwen capability,
    /// exactly as ordinary arrivals behind an ordinary head do. They then
    /// prefill together at offset 0 instead of one of them riding the
    /// native head's forwards and leaving the others behind.
    func testIdleArrivalsBehindANativeHeadCoalesceAfterItWithOrWithoutTheCapability() async throws {
        for joins in [true, false] {
            let prefillGate = AsyncGate()
            let backend = ScriptedBackend(
                scripts: ["ordinary-1": [102], "ordinary-2": [103]],
                prefillGate: prefillGate,
                nativeTargetTopTokens: ["native": [5]]
            )
            let scheduler = try await makeScheduler(
                maxActiveRows: 3,
                maxPromptChunkTokens: 2,
                maxPrefillRowsPerIteration: 3,
                maxPrefillTokensPerIteration: 6,
                allowsRaggedPrefillOffsets: true,
                nativeMTPPromptRowsJoinRaggedPrefill: joins,
                backend: backend
            )
            let native = Task {
                try await scheduler.submit(Self.nativeRequest(
                    id: "native",
                    promptTokens: [1, 2, 3, 4],
                    maxOutputTokens: 1,
                    proposals: [5],
                    maximumDepth: 1
                ))
            }
            try await eventually { await backend.prefillCallCount() == 1 }
            let ordinary = (1...2).map { index in
                Task {
                    try await scheduler.submit(.init(
                        id: "ordinary-\(index)",
                        conversationKey: "",
                        promptTokens: [index * 10 + 1, index * 10 + 2, index * 10 + 3, index * 10 + 4],
                        maxOutputTokens: 1,
                        temperature: 0.0,
                        topP: 1.0
                    ))
                }
            }
            try await eventually { await scheduler.metrics().waitingCount >= 2 }
            await prefillGate.open()
            _ = try await native.value
            for task in ordinary { _ = try await task.value }

            let committed = await backend.prefillCommittedCounts()
            XCTAssertEqual(
                Array(committed.prefix(3)),
                [["native": 0], ["native": 2], ["ordinary-1": 0, "ordinary-2": 0]],
                "joins=\(joins) \(committed)"
            )
            XCTAssertFalse(committed.contains { $0["native"] != nil && $0.count > 1 }, "\(committed)")
            let prefills = await backend.prefillInputs()
            XCTAssertTrue(prefills.filter { $0.requestID == "native" }.allSatisfy(\.nativeMTPPromptPrefill))
            XCTAssertFalse(prefills.filter { $0.requestID != "native" }.contains(where: \.nativeMTPPromptPrefill))
            let metrics = await scheduler.metrics()
            XCTAssertEqual(metrics.slotsFree, metrics.slotsTotal)
        }
    }

    /// A row decodes throughout while a native row ("native", 8 tokens) and
    /// a longer ordinary row ("o1", 16 tokens) prefill in 2-token chunks
    /// under an 8-token budget: the shape of
    /// `testBudgetGoesToTheHeadPromptFirstAcrossFourK8K16KArrivals` with a
    /// native head.
    private func nativeHeadBesideADecodingRow(
        joins: Bool,
        prefillRowFailures: Set<String> = []
    ) async throws -> (backend: ScriptedBackend, results: [String: ContinuousBatchSchedulerResult]) {
        let runningOutputTokens = 64
        let backend = ScriptedBackend(
            scripts: ["running": Array(repeating: 1, count: runningOutputTokens), "o1": [103]],
            prefillRowFailures: prefillRowFailures,
            nativeTargetTopTokens: ["native": [5]]
        )
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(maxPhysicalBlocks: 64),
            maxActiveRows: 3,
            maxPromptChunkTokens: 2,
            tokenDeliveryBufferLimit: runningOutputTokens,
            maxDecodeStepsWhilePrefilling: 2,
            maxPrefillRowsPerIteration: 3,
            maxPrefillTokensPerIteration: 8,
            allowsRaggedPrefillOffsets: true,
            nativeMTPPromptRowsJoinRaggedPrefill: joins,
            backend: backend,
            allocator: PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 64)
        )
        let ids = ["running", "native", "o1"]
        let installed = await scheduler.installLabBatchComposition(ids)
        XCTAssertTrue(installed)
        var tasks: [(String, Task<ContinuousBatchSchedulerResult, Error>)] = []
        for (index, id) in ids.enumerated() {
            let request: ContinuousBatchSchedulerRequest
            switch id {
            case "native":
                request = Self.nativeRequest(
                    id: id, promptTokens: Array(1 ... 8), maxOutputTokens: 1, proposals: [5], maximumDepth: 1
                )
            case "o1":
                request = .init(id: id, conversationKey: "", promptTokens: Array(1 ... 16), maxOutputTokens: 1)
            default:
                request = .init(id: id, conversationKey: "", promptTokens: [1], maxOutputTokens: runningOutputTokens)
            }
            tasks.append((id, Task { try await scheduler.submit(request) }))
            if index < ids.count - 1 {
                try await eventually { await scheduler.metrics().waitingCount == index + 1 }
            }
        }
        var results: [String: ContinuousBatchSchedulerResult] = [:]
        for (id, task) in tasks { results[id] = try await task.value }
        let metrics = await scheduler.metrics()
        XCTAssertEqual(metrics.slotsFree, metrics.slotsTotal)
        return (backend, results)
    }

    func testNativePromptRowJoinsARaggedGroupWhileRowsDecodeOnlyWithBackendCapability() async throws {
        // SPEC-048 R015 gated cells: kept out of ragged groups, a native row
        // prefilled alone, ahead of the rows arriving with it, whose prefill
        // then stalled its decode. While a row decodes, the backend
        // capability lets it take its FCFS turn in the group; the longer
        // peer shares only the head's last budget of chunks.
        for joins in [true, false] {
            let (backend, results) = try await nativeHeadBesideADecodingRow(joins: joins)
            XCTAssertEqual(results["native"]?.terminalStatus, .length)
            XCTAssertEqual(results["o1"]?.outputTokens, [103])
            let order = await backend.prefillOrder()
            if joins {
                XCTAssertEqual(
                    order,
                    [["running"], ["native"]] + Array(repeating: ["native", "o1"], count: 3)
                        + Array(repeating: ["o1"], count: 5),
                    "\(order)"
                )
            } else {
                XCTAssertEqual(
                    order,
                    [["running"]] + Array(repeating: ["native"], count: 4) + Array(repeating: ["o1"], count: 8),
                    "\(order)"
                )
            }
            let prefills = await backend.prefillInputs()
            XCTAssertTrue(prefills.filter { $0.requestID == "native" }.allSatisfy(\.nativeMTPPromptPrefill))
            XCTAssertFalse(prefills.filter { $0.requestID != "native" }.contains(where: \.nativeMTPPromptPrefill))
        }
    }

    func testAFailedPeerInARaggedGroupWithANativeRowFailsAlone() async throws {
        let (backend, results) = try await nativeHeadBesideADecodingRow(joins: true, prefillRowFailures: ["o1"])
        let committed = await backend.prefillCommittedCounts()
        XCTAssertTrue(committed.contains(["native": 2, "o1": 0]), "\(committed)")
        XCTAssertEqual(results["native"]?.terminalStatus, .length)
        XCTAssertEqual(results["native"]?.outputTokens.count, 1)
        XCTAssertEqual(results["o1"]?.terminalStatus, .requestFailed)
        XCTAssertEqual(results["o1"]?.errorCode, "continuous_batching_prefill_failed")
        XCTAssertEqual(results["running"]?.terminalStatus, .length)
        let finished = await backend.finishedRequests()
        XCTAssertEqual(Set(finished), ["running", "native", "o1"])
    }

    func testNativeRowsJoinRaggedGroupsOnlyWhenRaggedOffsetsAreAllowed() throws {
        func configuration(ragged: Bool, joins: Bool) -> ContinuousBatchSchedulerConfiguration {
            ContinuousBatchSchedulerConfiguration(
                descriptor: Self.descriptor(),
                tuple: Self.tuple(),
                maxActiveRows: 2,
                decodeHeadroomTokens: 2,
                allowsRaggedPrefillOffsets: ragged,
                nativeMTPPromptRowsJoinRaggedPrefill: joins,
                snapshot: ContinuousBatchSchedulerSnapshot(modelID: "m", modelSHA256: "s", weightsGeneration: 1)
            )
        }
        XCTAssertTrue(configuration(ragged: true, joins: true).nativeMTPPromptRowsJoinRaggedPrefill)
        XCTAssertFalse(configuration(ragged: false, joins: true).nativeMTPPromptRowsJoinRaggedPrefill)
        XCTAssertFalse(configuration(ragged: true, joins: false).nativeMTPPromptRowsJoinRaggedPrefill)
    }

    func testRaggedPrefillGroupingHonoursRowCapAndTokenBudget() {
        let candidates = (0 ..< 6).map {
            ContinuousBatchPrefillCandidate(
                requestID: "r\($0)",
                promptOffset: $0 * 64,
                naturalChunkTokens: 256,
                sharesRaggedOffsets: true
            )
        }
        XCTAssertEqual(
            ContinuousBatchPrefillGrouping.select(candidates, maxRows: 4, tokenBudget: 4096)?.requestIDs,
            ["r0", "r1", "r2", "r3"]
        )
        XCTAssertEqual(
            ContinuousBatchPrefillGrouping.select(candidates, maxRows: 4, tokenBudget: 512)?.requestIDs,
            ["r0", "r1"]
        )
        XCTAssertNil(ContinuousBatchPrefillGrouping.select([], maxRows: 4, tokenBudget: 512))
    }

    // MARK: - FR-CB2 v0.3.36 prefill order (#2253)

    func testPrefillOrderLeadsWithTheShortestRemainingPromptAndKeepsTiesInTurnOrder() {
        typealias Candidate = ContinuousBatchPrefillOrder.Candidate
        XCTAssertEqual(
            ContinuousBatchPrefillOrder.order([
                Candidate(requestID: "d", remainingPromptTokens: 2_048, bypassTurns: 0),
                Candidate(requestID: "c", remainingPromptTokens: 1_536, bypassTurns: 0),
                Candidate(requestID: "b", remainingPromptTokens: 1_024, bypassTurns: 0),
                Candidate(requestID: "a", remainingPromptTokens: 512, bypassTurns: 0),
            ]),
            ["a", "b", "c", "d"]
        )
        // Equal prompts keep the round-robin order exactly.
        XCTAssertEqual(
            ContinuousBatchPrefillOrder.order(["r2", "r0", "r3", "r1"].map {
                Candidate(requestID: $0, remainingPromptTokens: 1_024, bypassTurns: 0)
            }),
            ["r2", "r0", "r3", "r1"]
        )
        XCTAssertEqual(ContinuousBatchPrefillOrder.order([]), [])
    }

    func testPrefillOrderAgedRowLeadsAndBypassCountsOnlyRowsAheadOfTheHead() {
        typealias Candidate = ContinuousBatchPrefillOrder.Candidate
        let aged = ContinuousBatchPrefillOrder.maxBypassTurns
        XCTAssertEqual(
            ContinuousBatchPrefillOrder.order([
                Candidate(requestID: "short", remainingPromptTokens: 16, bypassTurns: 0),
                Candidate(requestID: "long", remainingPromptTokens: 32_768, bypassTurns: aged),
                Candidate(requestID: "older-long", remainingPromptTokens: 65_536, bypassTurns: aged + 3),
                Candidate(requestID: "almost", remainingPromptTokens: 8, bypassTurns: aged - 1),
            ]),
            // Aged rows lead in turn order, whatever they have left.
            ["long", "older-long", "almost", "short"]
        )
        XCTAssertEqual(
            ContinuousBatchPrefillOrder.bypassed(
                roundRobinOrder: ["d", "c", "b", "a"], head: "b", selected: ["b", "c"]
            ),
            ["d"]
        )
        XCTAssertEqual(
            ContinuousBatchPrefillOrder.bypassed(roundRobinOrder: ["a", "b"], head: "a", selected: ["a"]),
            []
        )
        XCTAssertEqual(
            ContinuousBatchPrefillOrder.bypassed(roundRobinOrder: ["a"], head: "gone", selected: []),
            []
        )
    }

    /// Under a continuous stream of shorter prompts a long prompt leads after
    /// at most `maxBypassTurns` turns and then finishes.
    func testPrefillOrderBoundsHowLongAShortPromptStreamDelaysALongOne() {
        typealias Candidate = ContinuousBatchPrefillOrder.Candidate
        var remaining: [String: Int] = ["long": 10]
        var bypass: [String: Int] = ["long": 0]
        var roundRobin = ["long"]
        var longLedAt: [Int] = []
        var nextShort = 0
        var longLedLastTurn = false
        for turn in 0 ..< 120 {
            // A new one-chunk prompt arrives every turn the scheduler can
            // serve one. (A turn the long prompt leads serves no short; an
            // arrival then would build a backlog of shorts queued ahead of the
            // long row in round-robin order, which FR-CB2 serves first.)
            if !longLedLastTurn {
                let id = "short-\(nextShort)"
                nextShort += 1
                remaining[id] = 1
                bypass[id] = 0
                roundRobin.append(id)
            }

            let order = ContinuousBatchPrefillOrder.order(roundRobin.map {
                Candidate(requestID: $0, remainingPromptTokens: remaining[$0]!, bypassTurns: bypass[$0]!)
            })
            let head = order[0]
            for id in ContinuousBatchPrefillOrder.bypassed(roundRobinOrder: roundRobin, head: head, selected: [head]) {
                bypass[id, default: 0] += 1
            }
            if head == "long" { longLedAt.append(turn) }
            longLedLastTurn = head == "long"
            bypass[head] = 0  // the head is served: it counts from zero again (v0.3.55)
            remaining[head]! -= 1
            roundRobin.removeAll { $0 == head }
            if remaining[head]! > 0 { roundRobin.append(head) }
            if remaining["long"] == 0 { break }
        }
        let maxBypass = ContinuousBatchPrefillOrder.maxBypassTurns
        XCTAssertEqual(remaining["long"], 0, "the long prompt must finish")
        // v0.3.55 (#2366): the aged long prompt leads one turn, then yields to
        // the short stream again. The short that waited during its turn is
        // queued ahead of it and goes first uncharged, then 8 charged short
        // turns pass it: it leads every `maxBypassTurns + 2` turns, so it
        // still finishes, and no short prompt waits for its whole remaining
        // prompt.
        XCTAssertEqual(longLedAt.first, maxBypass, "\(longLedAt)")
        XCTAssertEqual(longLedAt.count, 10, "\(longLedAt)")
        let gaps = zip(longLedAt.dropFirst(), longLedAt).map { $0 - $1 }
        XCTAssertTrue(gaps.allSatisfy { $0 <= maxBypass + 2 }, "\(longLedAt)")
        XCTAssertEqual(gaps.dropLast(), Array(repeating: maxBypass + 2, count: 8)[...], "\(longLedAt)")
        XCTAssertLessThanOrEqual(bypass.values.max() ?? 0, maxBypass)
    }

    /// v0.3.45: only a head admitted after a passed-over row charges it.
    func testPrefillBypassChargesOnlyRowsAdmittedBeforeTheHead() {
        let arrival: [String: UInt64] = ["old": 1, "head": 2, "new": 3]
        XCTAssertEqual(
            ContinuousBatchPrefillOrder.bypassed(
                roundRobinOrder: ["new", "old", "head"], head: "head", selected: ["head"], arrival: arrival
            ),
            ["old"]
        )
        // A row without a known admission sequence is still charged.
        XCTAssertEqual(
            ContinuousBatchPrefillOrder.bypassed(
                roundRobinOrder: ["unknown", "head"], head: "head", selected: ["head"], arrival: arrival
            ),
            ["unknown"]
        )
    }

    /// The prefill turns of an earlier 8K prompt and a later 16K prompt
    /// (512-token chunks, one row per turn while rows decode): the earlier
    /// prompt finishes every chunk before the later one leads, and a stream
    /// of later, shorter prompts still ages an earlier long prompt.
    func testEarlierPromptFinishesBeforeALaterLongerPromptAgesPastIt() {
        typealias Candidate = ContinuousBatchPrefillOrder.Candidate
        func run(
            _ initial: [(id: String, chunks: Int)],
            arrivals: [(turn: Int, id: String, chunks: Int)] = [],
            turns: Int
        ) -> [String] {
            var remaining: [String: Int] = [:]
            var bypass: [String: Int] = [:]
            var arrival: [String: UInt64] = [:]
            var roundRobin: [String] = []
            var sequence: UInt64 = 0
            func admit(_ id: String, _ chunks: Int) {
                remaining[id] = chunks
                bypass[id] = 0
                arrival[id] = sequence
                sequence += 1
                roundRobin.append(id)
            }
            initial.forEach { admit($0.id, $0.chunks) }
            var heads: [String] = []
            for turn in 0 ..< turns where !roundRobin.isEmpty {
                arrivals.filter { $0.turn == turn }.forEach { admit($0.id, $0.chunks) }
                let order = ContinuousBatchPrefillOrder.order(roundRobin.map {
                    Candidate(requestID: $0, remainingPromptTokens: remaining[$0]! * 512, bypassTurns: bypass[$0]!)
                })
                let head = order[0]
                for id in ContinuousBatchPrefillOrder.bypassed(
                    roundRobinOrder: roundRobin, head: head, selected: [head], arrival: arrival
                ) {
                    bypass[id, default: 0] += 1
                }
                heads.append(head)
                bypass[head] = 0
                remaining[head]! -= 1
                roundRobin.removeAll { $0 == head }
                if remaining[head]! > 0 { roundRobin.append(head) }
            }
            return heads
        }

        // 16K arrives with 14 of the 8K row's chunks left: 8K keeps the lead
        // for all of them, then 16K runs. Before v0.3.45 the 16K row aged
        // after 8 turns and then led until its prompt was done.
        let heads = run([("8k", 16)], arrivals: [(2, "16k", 32)], turns: 48)
        XCTAssertEqual(Array(heads.prefix(16)), Array(repeating: "8k", count: 16))
        XCTAssertEqual(Array(heads.dropFirst(16)), Array(repeating: "16k", count: 32))
        // 16K admitted first: the shorter, later 8K leads, and 16K, passed by
        // a later head, ages and leads after `maxBypassTurns` turns.
        let aged = run([("16k", 32), ("8k", 16)], turns: 48)
        let maxBypass = ContinuousBatchPrefillOrder.maxBypassTurns
        XCTAssertEqual(Array(aged.prefix(maxBypass)), Array(repeating: "8k", count: maxBypass))
        XCTAssertEqual(aged[maxBypass], "16k")
    }

    func testRaggedPrefillGroupingCohortBudgetAdmitsOnlyRowsFinishingWithTheHead() {
        let candidates = [
            ContinuousBatchPrefillCandidate(
                requestID: "a", promptOffset: 0, naturalChunkTokens: 512, sharesRaggedOffsets: true,
                remainingPromptTokens: 512
            ),
            ContinuousBatchPrefillCandidate(
                requestID: "b", promptOffset: 0, naturalChunkTokens: 512, sharesRaggedOffsets: true,
                remainingPromptTokens: 1_024
            ),
            ContinuousBatchPrefillCandidate(
                requestID: "a2", promptOffset: 512, naturalChunkTokens: 512, sharesRaggedOffsets: true,
                remainingPromptTokens: 512
            ),
        ]
        // Inside the per-iteration budget any compatible peer joins.
        XCTAssertEqual(
            ContinuousBatchPrefillGrouping.select(candidates, maxRows: 4, tokenBudget: 1_024)?.requestIDs,
            ["a", "b"]
        )
        // Past it (the idle cohort turn) only a row finishing with the head joins.
        XCTAssertEqual(
            ContinuousBatchPrefillGrouping.select(
                candidates, maxRows: 4, tokenBudget: 512, cohortTokenBudget: 2_048
            )?.requestIDs,
            ["a", "a2"]
        )
        // The cohort budget never lifts the row cap or the grouping bound.
        XCTAssertEqual(
            ContinuousBatchPrefillGrouping.select(
                candidates, maxRows: 1, tokenBudget: 512, cohortTokenBudget: 2_048
            )?.requestIDs,
            ["a"]
        )
        XCTAssertEqual(
            ContinuousBatchPrefillGrouping.select(
                candidates, maxRows: 4, tokenBudget: 512, cohortTokenBudget: 2_048,
                minimumGroupedChunkTokens: 1_024
            )?.requestIDs,
            ["a"]
        )
    }

    /// v0.3.46: the head's prompt takes the per-iteration budget first; a
    /// peer that cannot finish with it joins only with what the head leaves.
    func testRaggedPrefillGroupingGivesTheHeadsPromptTheBudgetFirst() {
        func candidate(_ id: String, offset: Int = 0, remaining: Int) -> ContinuousBatchPrefillCandidate {
            ContinuousBatchPrefillCandidate(
                requestID: id, promptOffset: offset, naturalChunkTokens: 512, sharesRaggedOffsets: true,
                remainingPromptTokens: remaining
            )
        }
        // The 8K head holds the whole 2048-token budget: the 16K prompt at the
        // same offset no longer halves each of its forwards.
        XCTAssertEqual(
            ContinuousBatchPrefillGrouping.select(
                [candidate("8k", remaining: 8_192), candidate("16k", remaining: 16_384)],
                maxRows: 4, tokenBudget: 2_048
            )?.requestIDs,
            ["8k"]
        )
        // A head with 1024 tokens left leaves 1024: two peers' chunks fit.
        XCTAssertEqual(
            ContinuousBatchPrefillGrouping.select(
                [
                    candidate("1k", remaining: 1_024), candidate("8k", remaining: 8_192),
                    candidate("16k", remaining: 16_384), candidate("32k", remaining: 32_768),
                ],
                maxRows: 4, tokenBudget: 2_048
            )?.requestIDs,
            ["1k", "8k", "16k"]
        )
        // Rows finishing with the head still share its forwards past the
        // leftover, up to the row cap.
        XCTAssertEqual(
            ContinuousBatchPrefillGrouping.select(
                [
                    candidate("a", remaining: 8_192), candidate("b", offset: 512, remaining: 8_192),
                    candidate("long", remaining: 16_384), candidate("c", remaining: 8_192),
                ],
                maxRows: 4, tokenBudget: 2_048
            )?.requestIDs,
            ["a", "b", "c"]
        )
    }

    /// The 4K -> 8K + 16K bench shape through the scheduler, scaled to a
    /// 2-token chunk and an 8-token budget (512 and 2048 on the M5). A row
    /// decodes throughout, so each turn holds the per-iteration budget and
    /// a decode window follows it. Each prompt takes whole turns of its own
    /// chunks, oldest-led first: the 8K row's first token comes after its
    /// own 8 chunks, not after 16 forwards it shares with the 16K row.
    func testBudgetGoesToTheHeadPromptFirstAcrossFourK8K16KArrivals() async throws {
        let ids = ["running", "4k", "8k", "16k"]
        let lengths = ["running": 1, "4k": 8, "8k": 16, "16k": 32]
        // One delivery offer per visible token. ScriptedBackend does not
        // suspend, so the no-op sink's drain Task can stay unscheduled until
        // every offer has landed. The buffer has to hold that whole burst:
        // the 16-event default returned deliveryBackpressure whenever the
        // Task was late.
        let runningOutputTokens = 80
        var scripts: [String: [Int]] = ["4k": [2], "8k": [3], "16k": [4]]
        // The running row decodes through every prompt's prefill.
        scripts["running"] = Array(repeating: 1, count: runningOutputTokens)
        let backend = ScriptedBackend(scripts: scripts)
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(maxPhysicalBlocks: 64),
            maxActiveRows: 4,
            maxPromptChunkTokens: 2,
            tokenDeliveryBufferLimit: runningOutputTokens,
            maxDecodeStepsWhilePrefilling: 2,
            maxPrefillRowsPerIteration: 4,
            maxPrefillTokensPerIteration: 8,
            allowsRaggedPrefillOffsets: true,
            backend: backend,
            allocator: PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 64)
        )
        let installed = await scheduler.installLabBatchComposition(ids)
        XCTAssertTrue(installed)
        // Admission order is arrival order, and the installed composition holds
        // every row until all four are queued, so each submit is confirmed
        // queued before the next starts.
        var tasks: [Task<ContinuousBatchSchedulerResult, Error>] = []
        for (index, id) in ids.enumerated() {
            tasks.append(Task {
                try await scheduler.submit(.init(
                    id: id, conversationKey: "", promptTokens: Array(1 ... lengths[id]!),
                    maxOutputTokens: id == "running" ? runningOutputTokens : 1
                ))
            })
            // The last row completes the composition and may be admitted at once.
            if index < ids.count - 1 {
                try await eventually { await scheduler.metrics().waitingCount == index + 1 }
            }
        }
        for task in tasks { _ = try await task.value }

        // The head's prompt holds min(tokens left, budget) of each turn, so
        // a peer shares only the head's last budget of chunks: the 8K row
        // joins the 4K's last three forwards and never slows its first one.
        let order = await backend.prefillOrder()
        XCTAssertEqual(
            order,
            [["running"], ["4k"]] + Array(repeating: ["4k", "8k"], count: 3) + Array(repeating: ["8k"], count: 5)
                + Array(repeating: ["16k"], count: 16)
        )
        // Turns: runs of prefill forwards between decode windows. While a row
        // decodes the head gets one forward per turn, so a decode window
        // follows every chunk (v0.3.47).
        var turns: [[String]] = []
        var current: [String] = []
        for event in await backend.events() {
            let parts = event.split(separator: ":")
            if parts.first == "prefill" {
                current.append(String(parts[1]))
            } else if parts.first == "decode", !current.isEmpty {
                turns.append(current)
                current = []
            }
        }
        if !current.isEmpty { turns.append(current) }
        XCTAssertEqual(turns.first, ["running"])
        XCTAssertEqual(
            Array(turns.dropFirst()),
            [["4k"]] + Array(repeating: ["4k", "8k"], count: 3) + Array(repeating: ["8k"], count: 5)
                + Array(repeating: ["16k"], count: 16),
            "\(turns)"
        )
    }

    /// Through the scheduler: a long prompt ahead of a stream of shorter
    /// ones is passed over (and charged) once per short turn and leads its
    /// turn after exactly `maxBypassTurns` of them. Leading resets its count
    /// (v0.3.55, #2366), so the shorts still waiting go next, and the long
    /// prompt leads again only after `maxBypassTurns` more short turns or when
    /// no short prompt is left (SPEC-038 FR-CB2 aging).
    func testSchedulerAgedLongPromptLeadsAfterAtMostMaxBypassTurns() async throws {
        let maxBypass = ContinuousBatchPrefillOrder.maxBypassTurns
        let shortIDs = (0 ..< maxBypass + 4).map { "short-\($0)" }
        var scripts: [String: [Int]] = ["held": [1], "long": [2]]
        for id in shortIDs { scripts[id] = [3] }
        let gate = AsyncGate()
        let backend = ScriptedBackend(scripts: scripts, prefillGate: gate)
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(maxPhysicalBlocks: 128),
            maxActiveRows: shortIDs.count + 2,
            queueLimit: shortIDs.count + 2,
            maxPromptChunkTokens: 2,
            maxPrefillRowsPerIteration: 1,
            maxPrefillTokensPerIteration: 2,
            backend: backend,
            allocator: PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 128)
        )
        let held = Task {
            try await scheduler.submit(.init(id: "held", conversationKey: "", promptTokens: [1], maxOutputTokens: 1))
        }
        try await eventually { await backend.prefillCallCount() == 1 }
        var tasks: [Task<ContinuousBatchSchedulerResult, Error>] = []
        for (index, (id, length)) in ([("long", 10)] + shortIDs.map { ($0, 2) }).enumerated() {
            let base = 100 + 20 * index
            tasks.append(Task {
                try await scheduler.submit(.init(
                    id: id, conversationKey: "", promptTokens: Array(base ..< base + length),
                    maxOutputTokens: 1, temperature: 0.0, topP: 1.0
                ))
            })
            try await eventually { await scheduler.metrics().waitingCount == index + 1 }
        }
        await gate.open()
        _ = try await held.value
        for task in tasks { _ = try await task.value }

        let order = await backend.prefillOrder().filter { $0 != ["held"] }
        XCTAssertTrue(order.allSatisfy { $0.count == 1 }, "\(order)")
        let turns = order.compactMap(\.first)
        XCTAssertEqual(turns.filter { $0 == "long" }.count, 5, "\(turns)")
        // 12 one-chunk shorts behind a 5-chunk long prompt admitted first.
        // The long prompt may run chunks while it is alone (before the shorts
        // are admitted); after that: 8 shorts, the aged long's one turn, the
        // 4 shorts left (before v0.3.55 they waited for all of the long's
        // remaining chunks), then the rest of the long prompt.
        let shape = turns.map { $0 == "long" ? "L" : "S" }
        let leadingLong = shape.prefix { $0 == "L" }.count
        XCTAssertLessThan(leadingLong, 4, "\(turns)")
        let expected = Array(repeating: "L", count: leadingLong) + Array(repeating: "S", count: maxBypass) + ["L"]
            + Array(repeating: "S", count: shortIDs.count - maxBypass)
            + Array(repeating: "L", count: 4 - leadingLong)
        XCTAssertEqual(shape, expected, "\(turns)")
        XCTAssertEqual(turns.count, shortIDs.count + 5)
    }

    /// The equal-offset selector (backend without ragged offsets) on an idle
    /// turn: the group may run past `maxPrefillTokensPerIteration` up to the
    /// cohort budget, but only rows with as many prompt tokens left as the
    /// head use those tokens; a row with more left still joins inside the
    /// configured budget (SPEC-038 FR-CB2, #2253 msb03).
    func testEqualOffsetIdleCohortAdmitsOnlyRowsFinishingWithTheHeadPastTheBudget() async throws {
        for (rows, maxRows, expectedFirstGroup) in [
            // An equal-remaining peer joins past the 8-token budget; the
            // longer row does not.
            ([("a", 4), ("d", 4), ("e", 4), ("b", 8)], 4, ["a", "d", "e"]),
            // The longer row joins inside the budget; a second longer row,
            // past it, is compared with the head, not with that peer.
            ([("a", 4), ("b", 8), ("c", 8)], 3, ["a", "b"]),
        ] {
            var scripts: [String: [Int]] = ["held": [1]]
            for (id, _) in rows { scripts[id] = [2] }
            let gate = AsyncGate()
            let backend = ScriptedBackend(scripts: scripts, prefillGate: gate)
            let scheduler = try await makeScheduler(
                descriptor: Self.descriptor(maxPhysicalBlocks: 64),
                maxActiveRows: rows.count + 1,
                queueLimit: rows.count + 1,
                maxPromptChunkTokens: 4,
                maxPrefillRowsPerIteration: maxRows,
                maxPrefillTokensPerIteration: 8,
                allowsRaggedPrefillOffsets: false,
                backend: backend,
                allocator: PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 64)
            )
            let held = Task {
                try await scheduler.submit(.init(id: "held", conversationKey: "", promptTokens: [1], maxOutputTokens: 1))
            }
            try await eventually { await backend.prefillCallCount() == 1 }
            var tasks: [Task<ContinuousBatchSchedulerResult, Error>] = []
            for (index, (id, length)) in rows.enumerated() {
                let base = 100 + 20 * index
                tasks.append(Task {
                    try await scheduler.submit(.init(
                        id: id, conversationKey: "", promptTokens: Array(base ..< base + length),
                        maxOutputTokens: 1, temperature: 0.0, topP: 1.0
                    ))
                })
                try await eventually { await scheduler.metrics().waitingCount == index + 1 }
            }
            await gate.open()
            _ = try await held.value
            for task in tasks { _ = try await task.value }

            let order = await backend.prefillOrder().filter { $0 != ["held"] }
            XCTAssertEqual(order.first, expectedFirstGroup, "\(rows)")
        }
    }

    /// msb03's shape: mixed prompts arrive together, longest first. The
    /// shortest prefills alone first, then each row in order of what it has
    /// left; no row's first token waits for a longer prompt's chunk.
    func testMixedPromptsArrivingTogetherPrefillShortestFirstAndAlone() async throws {
        let backend = ScriptedBackend(scripts: ["a": [1], "b": [2], "c": [3], "d": [4]])
        let scheduler = try await makeScheduler(
            maxActiveRows: 4,
            maxPromptChunkTokens: 2,
            maxPrefillRowsPerIteration: 4,
            backend: backend
        )
        let lengths = ["d": 8, "c": 6, "b": 4, "a": 2]
        let installed = await scheduler.installLabBatchComposition(["d", "c", "b", "a"])
        XCTAssertTrue(installed)
        let tasks = ["d", "c", "b", "a"].map { id in
            Task {
                try await scheduler.submit(.init(
                    id: id, conversationKey: "", promptTokens: Array(1 ... lengths[id]!), maxOutputTokens: 1
                ))
            }
        }
        for task in tasks { _ = try await task.value }

        let prefillOrder = await backend.prefillOrder()
        XCTAssertEqual(
            prefillOrder,
            [["a"], ["b"], ["b"], ["c"], ["c"], ["c"], ["d"], ["d"], ["d"], ["d"]]
        )
    }

    /// #2345, msb03 on GLM-5.3-Flash through the harness: prompts in the
    /// 512/1,024/1,536/2,048 proportion arrive together, longest first, with
    /// the serve path's per-turn budget of four chunks and a serial-cohort
    /// prefill backend (a group past the forward token cap runs each row in
    /// its own forward and returns after the last). The shortest prompt
    /// leads, and its first token is sampled by a prefill call of its own,
    /// before any longer prompt's chunk runs. Each turn keeps the same chunks
    /// in the same row order, so decode windows and makespan are unchanged
    /// (SPEC-038 FR-CB2).
    func testMixedPromptsOnASerialCohortBackendSampleTheShortestFirstTokenAlone() async throws {
        for ragged in [false, true] {
            let ids = ["d", "c", "b", "a"]
            let lengths = ["d": 8, "c": 6, "b": 4, "a": 2]
            let backend = ScriptedBackend(
                scripts: Dictionary(uniqueKeysWithValues: ids.map { ($0, Array(repeating: 5, count: 16)) }),
                prefillForwardTokenCap: 1
            )
            let scheduler = try await makeScheduler(
                descriptor: Self.descriptor(maxPhysicalBlocks: 64),
                maxActiveRows: 4,
                maxPromptChunkTokens: 2,
                maxDecodeStepsWhilePrefilling: 2,
                maxPrefillRowsPerIteration: 4,
                maxPrefillTokensPerIteration: 8,
                allowsRaggedPrefillOffsets: ragged,
                backend: backend,
                allocator: PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 64)
            )
            let installed = await scheduler.installLabBatchComposition(ids)
            XCTAssertTrue(installed)
            let tasks = ids.map { id in
                Task {
                    try await scheduler.submit(.init(
                        id: id, conversationKey: "", promptTokens: Array(1 ... lengths[id]!), maxOutputTokens: 16
                    ))
                }
            }
            for task in tasks { _ = try await task.value }

            // Before #2345 the first call was ["a", "b", "c", "d"]: on a
            // serial-cohort backend the 2-token row's first token waited for
            // all four forwards (3.84x serial TTFT on the Studio).
            let calls = await backend.prefillOrder()
            XCTAssertEqual(
                calls,
                [["a"], ["b", "c", "d"], ["b"], ["c", "d"], ["c"], ["d"], ["d"]],
                "ragged=\(ragged)"
            )
            // Turns (prefill runs between decode windows) hold the same
            // chunks as one group per turn would.
            var turns: [[String]] = []
            var current: [String] = []
            for event in await backend.events() {
                let parts = event.split(separator: ":")
                if parts.first == "prefill" {
                    current.append(String(parts[1]))
                } else if parts.first == "decode", !current.isEmpty {
                    turns.append(current)
                    current = []
                }
            }
            if !current.isEmpty { turns.append(current) }
            XCTAssertEqual(turns, [["a", "b", "c", "d"], ["b", "c", "d"], ["c", "d"], ["d"]], "ragged=\(ragged)")
        }
    }

    /// Equal prompts arriving together still prefill as one cohort per turn,
    /// so their first tokens and decode windows line up.
    func testEqualPromptsArrivingTogetherStillPrefillAsOneCohort() async throws {
        let ids = ["r0", "r1", "r2", "r3"]
        let backend = ScriptedBackend(scripts: Dictionary(uniqueKeysWithValues: ids.map { ($0, [7]) }))
        let scheduler = try await makeScheduler(
            maxActiveRows: 4,
            maxPromptChunkTokens: 2,
            maxPrefillRowsPerIteration: 4,
            backend: backend
        )
        let installed = await scheduler.installLabBatchComposition(ids)
        XCTAssertTrue(installed)
        let tasks = ids.map { id in
            Task {
                try await scheduler.submit(.init(
                    id: id, conversationKey: "", promptTokens: [1, 2, 3, 4], maxOutputTokens: 1
                ))
            }
        }
        for task in tasks { _ = try await task.value }

        let prefillOrder = await backend.prefillOrder()
        XCTAssertEqual(prefillOrder, [ids, ids])
    }

    func testBatchedPrefillPreservesDecodeOrderFallbackFairnessAndCancellationIsolation() async throws {
        let decodeGate = AsyncGate()
        let prefillGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: [
                "active": [90, 91, 92],
                "row-a": [101, 111],
                "row-b": [102, 112],
                "row-c": [103, 113],
                "row-d": [104, 114],
                "cancel-before": [105, 115],
            ],
            prefillGate: prefillGate,
            prefillGateExcludedRequestIDs: ["active"],
            decodeGate: decodeGate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 6,
            maxPromptChunkTokens: 2,
            maxPrefillRowsPerIteration: 3,
            maxPrefillTokensPerIteration: 6,
            backend: backend
        )

        let active = Task {
            try await scheduler.submit(.init(
                id: "active",
                conversationKey: "",
                promptTokens: [1],
                maxOutputTokens: 3,
                temperature: 0.0,
                topP: 1.0
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }

        func queued(_ id: String, promptTokens: [Int]) -> Task<ContinuousBatchSchedulerResult, Error> {
            Task {
                try await scheduler.submit(.init(
                    id: id,
                    conversationKey: "",
                    promptTokens: promptTokens,
                    maxOutputTokens: 2,
                    temperature: 0.0,
                    topP: 1.0
                ))
            }
        }

        let rowA = queued("row-a", promptTokens: [11, 12, 13])
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        let rowB = queued("row-b", promptTokens: [21, 22])
        try await eventually { await scheduler.metrics().waitingCount == 2 }
        let rowC = queued("row-c", promptTokens: [31, 32, 33])
        try await eventually { await scheduler.metrics().waitingCount == 3 }
        let rowD = queued("row-d", promptTokens: [41, 42, 43])
        try await eventually { await scheduler.metrics().waitingCount == 4 }
        let cancelBefore = queued("cancel-before", promptTokens: [51, 52, 53])
        try await eventually { await scheduler.metrics().waitingCount == 5 }
        await scheduler.cancel(requestID: "cancel-before")

        await decodeGate.open()
        try await eventually { await backend.prefillCallCount() == 2 }
        await scheduler.cancel(requestID: "row-c")
        await prefillGate.open()

        let activeResult = try await active.value
        let aResult = try await rowA.value
        let bResult = try await rowB.value
        let cResult = try await rowC.value
        let dResult = try await rowD.value
        let beforeResult = try await cancelBefore.value

        XCTAssertEqual(activeResult.outputTokens, [90, 91, 92])
        XCTAssertEqual(aResult.outputTokens, [101, 111])
        XCTAssertEqual(bResult.outputTokens, [102, 112])
        XCTAssertEqual(dResult.outputTokens, [104, 114])
        XCTAssertEqual(cResult.terminalStatus, .cancelled)
        XCTAssertEqual(beforeResult.terminalStatus, .cancelled)

        let prefillOrder = await backend.prefillOrder()
        let queuedPrefillOrder = prefillOrder.map { $0.filter { $0 != "active" } }.filter { !$0.isEmpty }
        let firstPrefillRows = try XCTUnwrap(queuedPrefillOrder.first)
        XCTAssertGreaterThanOrEqual(firstPrefillRows.count, 2)
        XCTAssertTrue(firstPrefillRows.contains("row-a"), "\(queuedPrefillOrder)")
        XCTAssertTrue(firstPrefillRows.contains("row-c"), "\(queuedPrefillOrder)")
        XCTAssertTrue(queuedPrefillOrder.flatMap { $0 }.contains("row-b"), "\(queuedPrefillOrder)")
        XCTAssertTrue(queuedPrefillOrder.flatMap { $0 }.contains("row-d"), "\(queuedPrefillOrder)")
        XCTAssertFalse(prefillOrder.flatMap { $0 }.contains("cancel-before"))

        let events = await backend.events()
        let firstPrefill = try XCTUnwrap(events.firstIndex(where: {
            $0.hasPrefix("prefill:") && !$0.hasPrefix("prefill:active:")
        }))
        let firstActiveDecode = try XCTUnwrap(events.firstIndex(of: "decode:active"))
        XCTAssertLessThan(firstActiveDecode, firstPrefill)

        let decodedRows = await backend.decodeBatches().flatMap { $0 }
        XCTAssertFalse(decodedRows.contains("row-c"))
        XCTAssertFalse(decodedRows.contains("cancel-before"))
        XCTAssertTrue(decodedRows.contains("row-a"))
        XCTAssertTrue(decodedRows.contains("row-b"))
        XCTAssertTrue(decodedRows.contains("row-d"))
        let finishedRequests = await backend.finishedRequests()
        XCTAssertEqual(finishedRequests.filter { $0 == "row-c" }.count, 1)
        XCTAssertEqual(finishedRequests.filter { $0 == "cancel-before" }.count, 1)
        let terminalCommits = await backend.terminalCommits()
        let retainedInstalls = await backend.retainedInstalls()
        let serialMaterializations = await backend.serialMaterializations()
        XCTAssertNil(terminalCommits["row-c"])
        XCTAssertNil(terminalCommits["cancel-before"])
        XCTAssertNil(retainedInstalls["row-c"])
        XCTAssertNil(retainedInstalls["cancel-before"])
        XCTAssertNil(serialMaterializations["row-c"])
        XCTAssertNil(serialMaterializations["cancel-before"])
        let metrics = await scheduler.metrics()
        XCTAssertEqual(metrics.slotsFree, metrics.slotsTotal)
    }

    func testSerialPrefillFallbackFailureIsRequestLocal() async throws {
        let backend = ScriptedBackend(
            scripts: ["failed": [101], "healthy": [102]],
            prefillRowFailures: ["failed"]
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            maxPromptChunkTokens: 2,
            maxPrefillRowsPerIteration: 2,
            maxPrefillTokensPerIteration: 4,
            backend: backend
        )

        async let failed = scheduler.submit(.init(
            id: "failed",
            conversationKey: "",
            promptTokens: [1, 2, 3],
            maxOutputTokens: 1
        ))
        async let healthy = scheduler.submit(.init(
            id: "healthy",
            conversationKey: "",
            promptTokens: [11, 12, 13],
            maxOutputTokens: 1
        ))

        let (failedResult, healthyResult) = try await (failed, healthy)
        XCTAssertEqual(failedResult.terminalStatus, .requestFailed)
        XCTAssertEqual(failedResult.errorCode, "continuous_batching_prefill_failed")
        XCTAssertNil(healthyResult.errorCode)
        XCTAssertEqual(healthyResult.terminalStatus, .length)
        XCTAssertEqual(healthyResult.outputTokens, [102])
        let metrics = await scheduler.metrics()
        XCTAssertEqual(metrics.slotsFree, metrics.slotsTotal)
    }

    func testCancellationDuringFailingPrefillWinsTerminalRace() async throws {
        let prefillGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["cancelled": [101]],
            prefillGate: prefillGate,
            prefillRowFailures: ["cancelled"]
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxPromptChunkTokens: 2,
            backend: backend
        )
        let request = Task {
            try await scheduler.submit(.init(
                id: "cancelled",
                conversationKey: "",
                promptTokens: [1, 2, 3],
                maxOutputTokens: 1
            ))
        }

        try await eventually { await backend.prefillCallCount() == 1 }
        await scheduler.cancel(requestID: "cancelled")
        await prefillGate.open()

        let result = try await request.value
        XCTAssertEqual(result.terminalStatus, .cancelled)
        XCTAssertEqual(result.errorCode, "request_cancelled")
        let finishedRequests = await backend.finishedRequests()
        let decodeBatches = await backend.decodeBatches()
        XCTAssertEqual(finishedRequests, ["cancelled"])
        XCTAssertTrue(decodeBatches.isEmpty)
        let metrics = await scheduler.metrics()
        XCTAssertEqual(metrics.slotsFree, metrics.slotsTotal)
    }

    func testCancellationDuringThrownGroupPrefillFailureWinsOnlyForCancelledRow() async throws {
        let prefillGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["cancelled": [101], "peer": [102]],
            prefillGate: prefillGate,
            prefillError: BackendFailure()
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            maxPromptChunkTokens: 2,
            maxPrefillRowsPerIteration: 2,
            maxPrefillTokensPerIteration: 4,
            backend: backend
        )
        async let cancelled = scheduler.submit(.init(
            id: "cancelled",
            conversationKey: "",
            promptTokens: [1, 2, 3],
            maxOutputTokens: 1
        ))
        async let peer = scheduler.submit(.init(
            id: "peer",
            conversationKey: "",
            promptTokens: [11, 12, 13],
            maxOutputTokens: 1
        ))

        try await eventually { await backend.prefillCallCount() == 1 }
        await scheduler.cancel(requestID: "cancelled")
        await prefillGate.open()

        let (cancelledResult, peerResult) = try await (cancelled, peer)
        XCTAssertEqual(cancelledResult.terminalStatus, .cancelled)
        XCTAssertEqual(cancelledResult.errorCode, "request_cancelled")
        XCTAssertEqual(peerResult.terminalStatus, .requestFailed)
        XCTAssertEqual(peerResult.errorCode, "continuous_batching_prefill_failed")
        let finishedRequests = await backend.finishedRequests()
        XCTAssertEqual(finishedRequests.filter { $0 == "cancelled" }.count, 1)
        XCTAssertEqual(finishedRequests.filter { $0 == "peer" }.count, 1)
        let metrics = await scheduler.metrics()
        XCTAssertEqual(metrics.slotsFree, metrics.slotsTotal)
    }

    func testPoolPressureWithPromptAndDecodeHeadroomQueuesLongPromptWorkWithoutExtensionFailure() async throws {
        let backend = ScriptedBackend(scripts: [
            "long-1": [101, 111],
            "long-2": [102, 112],
            "long-3": [103, 113],
        ])
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 6)
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 6),
            maxActiveRows: 3,
            queueLimit: 3,
            decodeHeadroomTokens: 2,
            maxPromptChunkTokens: 2,
            maxPrefillRowsPerIteration: 3,
            maxPrefillTokensPerIteration: 6,
            backend: backend,
            allocator: allocator
        )

        let tasks = (1...3).map { index in
            Task {
                try await scheduler.submit(.init(
                    id: "long-\(index)",
                    conversationKey: "",
                    promptTokens: Array((index * 100)..<(index * 100 + 9)),
                    maxOutputTokens: 2,
                    temperature: 0.0,
                    topP: 1.0
                ))
            }
        }

        var results: [ContinuousBatchSchedulerResult] = []
        for task in tasks {
            results.append(try await task.value)
        }

        XCTAssertEqual(results.map(\.terminalStatus), [.length, .length, .length])
        XCTAssertEqual(results.map(\.outputTokens), [[101, 111], [102, 112], [103, 113]])
        XCTAssertFalse(results.contains { $0.errorCode == "continuous_batching_block_extension_failed" })
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocks, 6)
        let metrics = await scheduler.metrics()
        XCTAssertFalse(metrics.diagnostics.contains(.localExtensionFailed))
        XCTAssertTrue(metrics.diagnostics.contains(.promptHeadroomReserved))
    }

    func testLockstepWindowStopSequenceAppliesTokensSequentially() async throws {
        let backend = WindowRecordingBackend(scripts: [
            "stopped": [1, 2, 5, 6, 9],
        ])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxDecodeLockstepWindow: 5,
            backend: backend
        )
        let result = try await scheduler.submit(.init(
            id: "stopped",
            conversationKey: "",
            promptTokens: [10],
            maxOutputTokens: 5,
            stopTokenSequences: [[5, 6]],
            temperature: 0.0,
            topP: 1.0
        ))
        XCTAssertEqual(result.terminalStatus, .stop)
        XCTAssertEqual(result.outputTokens, [1, 2])
        XCTAssertEqual(result.generatedTokens, [1, 2, 5, 6])
        let windows = await backend.windowCalls()
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0].steps, 4)
    }

    func testDeepseekV4ReferencePrefillIgnoresGenericChunkAndTokenBudgets() async throws {
        let backend = WindowRecordingBackend(scripts: ["deepseek": [77]])
        let configuration = ContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(blockSizeTokens: 128, maxPhysicalBlocks: 64),
            tuple: Self.tuple(), maxActiveRows: 2, decodeHeadroomTokens: 1,
            maxPrefillRowsPerIteration: 2, maxPrefillTokensPerIteration: 128,
            maxPromptChunkTokens: 64, referencePrefillStepSize: DeepseekV4ContinuousBatchBackend.prefillChunkTokens,
            allowsRaggedPrefillOffsets: true,
            snapshot: .init(modelID: Self.modelID, modelSHA256: Self.modelSHA, weightsGeneration: 1)
        )
        XCTAssertEqual(configuration.maxPrefillRowsPerIteration, 1)
        XCTAssertFalse(configuration.allowsRaggedPrefillOffsets)
        let scheduler = ContinuousBatchScheduler(
            configuration: configuration,
            allocator: try PagedKVBlockAllocator(blockSizeTokens: 128, maxPhysicalBlocks: 64),
            backend: backend, replayAuthority: TestReplayAuthority()
        )
        let result = try await scheduler.submit(.init(id: "deepseek", conversationKey: "",
            promptTokens: Array(repeating: 3, count: 4096), maxOutputTokens: 1))
        XCTAssertEqual(result.outputTokens, [77])
        let chunks = await backend.prefillChunks(id: "deepseek")
        XCTAssertEqual(chunks, [4096])
    }

    /// A reference prefill is still one chunk. While it runs, a row that is
    /// already decoding receives the tokens the backend yields at tile pauses,
    /// after its own prefill sample and the one decode step that preceded the
    /// new row.
    func testDeepseekV4PrefillPauseDecodesRunningRows() async throws {
        let script = [11, 22, 33, 44, 55, 66, 77, 88]
        let backend = PrefillPauseBackend(scripts: ["running": script, "long": [77]])
        let configuration = ContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(blockSizeTokens: 128, maxPhysicalBlocks: 64),
            tuple: Self.tuple(), maxActiveRows: 2, decodeHeadroomTokens: 1,
            maxPrefillTokensPerIteration: 128, maxPromptChunkTokens: 64,
            referencePrefillStepSize: DeepseekV4ContinuousBatchBackend.prefillChunkTokens,
            tokenDeliveryBufferLimit: 64,
            snapshot: .init(modelID: Self.modelID, modelSHA256: Self.modelSHA, weightsGeneration: 1)
        )
        let scheduler = ContinuousBatchScheduler(
            configuration: configuration,
            allocator: try PagedKVBlockAllocator(blockSizeTokens: 128, maxPhysicalBlocks: 64),
            backend: backend, replayAuthority: TestReplayAuthority()
        )
        let installed = await scheduler.installLabBatchComposition(["running", "long"])
        XCTAssertTrue(installed)
        let running = Task {
            try await scheduler.submit(.init(
                id: "running", conversationKey: "", promptTokens: [1], maxOutputTokens: script.count))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "",
                promptTokens: Array(repeating: 3, count: 256), maxOutputTokens: 1))
        }
        let runningResult = try await running.value
        let longResult = try await long.value
        XCTAssertEqual(runningResult.terminalStatus, .length)
        XCTAssertEqual(Array(runningResult.outputTokens.prefix(4)), [11, 22, 33, 44])
        XCTAssertEqual(runningResult.outputTokens, script)
        XCTAssertEqual(longResult.outputTokens, [77])
        let runningChunks = await backend.prefillChunks(id: "running")
        let longChunks = await backend.prefillChunks(id: "long")
        let pauses = await backend.pauseCallCount()
        let armed = await backend.armedRequestIDs()
        XCTAssertEqual(runningChunks, [1])
        XCTAssertEqual(longChunks, [256])
        XCTAssertEqual(pauses, 2)
        XCTAssertEqual(armed, [["running"]])
    }

    /// A cancel that arrives after a pause token was delivered must not
    /// receive the next pause token, and the row must leave the armed set.
    func testDeepseekV4PrefillPauseCancelDropsTheNextToken() async throws {
        let gate = AsyncGate()
        let recorder = TokenEventRecorder()
        let backend = PrefillPauseBackend(
            scripts: ["running": [11, 22, 33, 44, 55, 66, 77, 88], "long": [77]],
            pauseGate: gate)
        let scheduler = try await makePrefillPauseScheduler(backend: backend)
        let running = Task {
            try await scheduler.submit(.init(
                id: "running", conversationKey: "", promptTokens: [1], maxOutputTokens: 8
            ), tokenSink: { recorder.append($0) })
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "",
                promptTokens: Array(repeating: 3, count: 256), maxOutputTokens: 1))
        }
        try await eventually { recorder.events().count >= 3 }
        await scheduler.cancel(requestID: "running")
        await gate.open()
        let runningResult = try await running.value
        let longResult = try await long.value
        XCTAssertEqual(runningResult.terminalStatus, .cancelled)
        XCTAssertEqual(runningResult.errorCode, "request_cancelled")
        let delivered = recorder.events().map(\.token)
        XCTAssertEqual(Array(delivered.prefix(3)), [11, 22, 33])
        XCTAssertFalse(delivered.contains(44))
        XCTAssertEqual(longResult.outputTokens, [77])
    }

    /// A pause token that already completed the row is a decided length
    /// result. A later cancel must not rewrite it.
    func testDeepseekV4PrefillPauseCancelDoesNotRewriteLength() async throws {
        let gate = AsyncGate()
        let recorder = TokenEventRecorder()
        let backend = PrefillPauseBackend(
            scripts: ["running": [11, 22, 33, 44], "long": [77]],
            pauseGate: gate)
        let scheduler = try await makePrefillPauseScheduler(backend: backend)
        let running = Task {
            try await scheduler.submit(.init(
                id: "running", conversationKey: "", promptTokens: [1], maxOutputTokens: 3
            ), tokenSink: { recorder.append($0) })
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "",
                promptTokens: Array(repeating: 3, count: 256), maxOutputTokens: 1))
        }
        try await eventually { recorder.events().count >= 3 }
        await scheduler.cancel(requestID: "running")
        await gate.open()
        let runningResult = try await running.value
        let longResult = try await long.value
        XCTAssertEqual(runningResult.terminalStatus, .length)
        XCTAssertEqual(runningResult.outputTokens, [11, 22, 33])
        XCTAssertEqual(recorder.events().map(\.token), [11, 22, 33])
        XCTAssertEqual(longResult.outputTokens, [77])
    }

    /// The length decision stays through `finishTerminal`'s block release.
    /// Cancelling on that hop must not rewrite the row.
    func testDeepseekV4PrefillPauseCancelDuringTerminalReleaseKeepsLength() async throws {
        let gate = AsyncGate()
        let recorder = TokenEventRecorder()
        let backend = PrefillPauseBackend(
            scripts: ["running": [11, 22, 33, 44], "long": [77]],
            pauseGate: gate)
        let scheduler = try await makePrefillPauseScheduler(backend: backend)
        let running = Task {
            try await scheduler.submit(.init(
                id: "running", conversationKey: "", promptTokens: [1], maxOutputTokens: 3
            ), tokenSink: { recorder.append($0) })
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "",
                promptTokens: Array(repeating: 3, count: 256), maxOutputTokens: 1))
        }
        try await eventually { recorder.events().count >= 3 }
        await scheduler.setTestCancelAtTerminalRelease("running")
        await gate.open()
        let runningResult = try await running.value
        let longResult = try await long.value
        XCTAssertEqual(runningResult.terminalStatus, .length)
        XCTAssertEqual(runningResult.outputTokens, [11, 22, 33])
        XCTAssertEqual(recorder.events().map(\.token), [11, 22, 33])
        XCTAssertEqual(longResult.outputTokens, [77])
    }

    /// A cancel drops the backend row before the buyer sink finishes draining.
    /// Later pause tiles must not keep the row armed until that drain.
    func testDeepseekV4PrefillPauseCancelFinishesBackendBeforeDrain() async throws {
        let pauseGate = AsyncGate()
        let sinkGate = AsyncGate()
        let recorder = TokenEventRecorder()
        let finishLog = PrefillPauseFinishLog()
        let backend = PrefillPauseBackend(
            scripts: ["running": [11, 22, 33, 44, 55, 66, 77, 88], "long": [77]],
            pauseGate: pauseGate,
            finishLog: finishLog)
        let scheduler = try await makePrefillPauseScheduler(backend: backend)
        let running = Task {
            try await scheduler.submit(.init(
                id: "running", conversationKey: "", promptTokens: [1], maxOutputTokens: 8
            ), tokenSink: { event in
                recorder.append(event)
                if recorder.events().count >= 3 {
                    await sinkGate.wait()
                }
            })
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "",
                promptTokens: Array(repeating: 3, count: 256), maxOutputTokens: 1))
        }
        try await eventually { recorder.events().count >= 3 }
        await scheduler.cancel(requestID: "running")
        await pauseGate.open()
        try await eventually { finishLog.contains("running") }
        await sinkGate.open()
        let runningResult = try await running.value
        let longResult = try await long.value
        XCTAssertEqual(runningResult.terminalStatus, .cancelled)
        XCTAssertFalse(recorder.events().map(\.token).contains(44))
        XCTAssertEqual(longResult.outputTokens, [77])
    }

    /// Cancel lands after the pause step has begun and before its token is
    /// delivered. The in-flight step is ended, and that token is not offered.
    func testDeepseekV4PrefillPauseCancelDuringBeginDropsTheToken() async throws {
        let recorder = TokenEventRecorder()
        let backend = PrefillPauseBackend(
            scripts: ["running": [11, 22, 33, 44, 55, 66, 77, 88], "long": [77]])
        let scheduler = try await makePrefillPauseScheduler(backend: backend)
        await scheduler.setTestCancelDuringPauseExtend("running")
        let running = Task {
            try await scheduler.submit(.init(
                id: "running", conversationKey: "", promptTokens: [1], maxOutputTokens: 8
            ), tokenSink: { recorder.append($0) })
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "",
                promptTokens: Array(repeating: 3, count: 256), maxOutputTokens: 1))
        }
        let runningResult = try await running.value
        let longResult = try await long.value
        XCTAssertEqual(runningResult.terminalStatus, .cancelled)
        XCTAssertEqual(runningResult.errorCode, "request_cancelled")
        XCTAssertEqual(recorder.events().map(\.token), [11, 22])
        XCTAssertEqual(longResult.outputTokens, [77])
    }

    /// A pause step that names a failure retires the row before another token
    /// is delivered. The prefilling row still completes.
    func testDeepseekV4PrefillPauseFailureStepRetiresTheRow() async throws {
        let recorder = TokenEventRecorder()
        let backend = PrefillPauseBackend(
            scripts: ["running": [11, 22, 33, 44], "long": [77]],
            failingRequestIDs: ["running"])
        let scheduler = try await makePrefillPauseScheduler(backend: backend)
        let running = Task {
            try await scheduler.submit(.init(
                id: "running", conversationKey: "", promptTokens: [1], maxOutputTokens: 8
            ), tokenSink: { recorder.append($0) })
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        let long = Task {
            try await scheduler.submit(.init(
                id: "long", conversationKey: "",
                promptTokens: Array(repeating: 3, count: 256), maxOutputTokens: 1))
        }
        let runningResult = try await running.value
        let longResult = try await long.value
        XCTAssertEqual(runningResult.terminalStatus, .requestFailed)
        XCTAssertEqual(runningResult.errorCode, "continuous_batching_row_sampling_failed")
        XCTAssertEqual(recorder.events().map(\.token), [11, 22])
        XCTAssertEqual(longResult.outputTokens, [77])
    }

    private func makePrefillPauseScheduler(
        backend: PrefillPauseBackend
    ) async throws -> ContinuousBatchScheduler {
        let configuration = ContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(blockSizeTokens: 128, maxPhysicalBlocks: 64),
            tuple: Self.tuple(), maxActiveRows: 2, decodeHeadroomTokens: 1,
            maxPrefillTokensPerIteration: 128, maxPromptChunkTokens: 64,
            referencePrefillStepSize: DeepseekV4ContinuousBatchBackend.prefillChunkTokens,
            tokenDeliveryBufferLimit: 64,
            snapshot: .init(modelID: Self.modelID, modelSHA256: Self.modelSHA, weightsGeneration: 1)
        )
        let scheduler = ContinuousBatchScheduler(
            configuration: configuration,
            allocator: try PagedKVBlockAllocator(blockSizeTokens: 128, maxPhysicalBlocks: 64),
            backend: backend, replayAuthority: TestReplayAuthority()
        )
        let installed = await scheduler.installLabBatchComposition(["running", "long"])
        XCTAssertTrue(installed)
        return scheduler
    }

    func testDeepseekV4PrefillPauseStride() {
        XCTAssertFalse(DeepseekV4ContinuousBatchBackend.prefillTilePauses(tileIndex: 0))
        XCTAssertFalse(DeepseekV4ContinuousBatchBackend.prefillTilePauses(tileIndex: 1))
        XCTAssertFalse(DeepseekV4ContinuousBatchBackend.prefillTilePauses(tileIndex: 2))
        XCTAssertFalse(DeepseekV4ContinuousBatchBackend.prefillTilePauses(tileIndex: 3))
        XCTAssertTrue(DeepseekV4ContinuousBatchBackend.prefillTilePauses(tileIndex: 4))
        XCTAssertFalse(DeepseekV4ContinuousBatchBackend.prefillTilePauses(tileIndex: 5))
        XCTAssertTrue(DeepseekV4ContinuousBatchBackend.prefillTilePauses(tileIndex: 8))
    }

    private static let modelID = "mlx-community/Qwen-Test"
    private static let modelSHA = String(repeating: "a", count: 64)
    private static let tokenizerSHA = String(repeating: "b", count: 64)
    private static let chatTemplateSHA = String(repeating: "c", count: 64)
    private static let metallibSHA = String(repeating: "d", count: 64)

    private static func descriptor(
        supportsMoE: Bool = false,
        blockSizeTokens: Int = 4,
        maxPhysicalBlocks: Int = 16
    ) -> PagedKVDescriptor {
        PagedKVDescriptor(
            blockSizeTokens: blockSizeTokens,
            maxPhysicalBlocks: maxPhysicalBlocks,
            modelID: modelID,
            modelSHA256: modelSHA,
            tokenizerSHA256: tokenizerSHA,
            chatTemplateSHA256: chatTemplateSHA,
            supportedModelFamilies: ["qwen"],
            supportsMoEDispatch: supportsMoE,
            hardwareClass: "apple-silicon-test",
            metallibSHA256: metallibSHA,
            kernelIdentifier: "paged_attention_v1",
            parityLabel: "sdpa-parity-v1"
        )
    }

    private static func tuple(requiresMoE: Bool = false) -> ContinuousBatchingRequestedTuple {
        ContinuousBatchingRequestedTuple(
            modelID: modelID,
            modelSHA256: modelSHA,
            tokenizerSHA256: tokenizerSHA,
            chatTemplateSHA256: chatTemplateSHA,
            cacheClass: "KVCacheSimple",
            kvDType: .fp16,
            requiresMoE: requiresMoE,
            hardwareClass: "apple-silicon-test",
            metallibSHA256: metallibSHA,
            kernelIdentifier: "paged_attention_v1",
            parityLabel: "sdpa-parity-v1",
            poolEpoch: 1
        )
    }

    func testOversizedQueueWaitIsClampedNotTurnedIntoAnUnboundedWait() {
        let configuration = ContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(),
            tuple: Self.tuple(),
            maxActiveRows: 1,
            decodeHeadroomTokens: 1,
            queueWaitTimeoutNanoseconds: UInt64.max,
            snapshot: ContinuousBatchSchedulerSnapshot(
                modelID: Self.modelID,
                modelSHA256: Self.modelSHA,
                weightsGeneration: 3
            )
        )
        XCTAssertEqual(
            configuration.queueWaitTimeoutNanoseconds,
            ContinuousBatchSchedulerConfiguration.maximumQueueWaitTimeoutNanoseconds
        )
    }

    func testNativeMTPPackedRoundPartitionsOrdinaryRowsFromRaggedNativeRows() async throws {
        let backend = ScriptedBackend(
            scripts: ["ordinary-b": [31]],
            prefillTokens: ["native-a": 21],
            nativeTargetTopTokens: [
                "native-a": [22, 23],
            ]
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            maxPrefillRowsPerIteration: 2,
            backend: backend
        )

        let native = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "native-a",
                promptTokens: [10],
                maxOutputTokens: 3,
                proposals: [22],
                maximumDepth: 2
            ))
        }
        let ordinary = Task {
            try await scheduler.submit(.init(
                id: "ordinary-b",
                conversationKey: "",
                promptTokens: [30],
                maxOutputTokens: 1,
                temperature: 0.0,
                topP: 1.0
            ))
        }

        let nativeResult = try await native.value
        let ordinaryResult = try await ordinary.value

        XCTAssertEqual(nativeResult.outputTokens, [21, 22, 23])
        XCTAssertEqual(ordinaryResult.outputTokens, [31])
        let decodeCallCount = await backend.decodeCallCount()
        let nativeVerifyBatches = await backend.nativeVerifyBatches()
        let nativeVerifyProposals = await backend.nativeVerifyProposals()
        let nativeVerifyInputTokenCounts = await backend.nativeVerifyInputTokenCounts()
        let decodeBatches = await backend.decodeBatches()
        XCTAssertEqual(decodeCallCount, 0)
        XCTAssertEqual(decodeBatches, [])
        XCTAssertEqual(nativeVerifyBatches.count, 1)
        XCTAssertEqual(nativeVerifyBatches[0], ["native-a"])
        XCTAssertEqual(nativeVerifyProposals, [["native-a": [22]]])
        XCTAssertEqual(nativeVerifyInputTokenCounts, [["native-a": 2]])
        let finalizations = await backend.nativeFinalizations()
        XCTAssertEqual(finalizations.count, 1)
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: finalizations[0].map {
                ($0.requestID, $0.committedProposalTokenCount)
            }),
            ["native-a": 1]
        )
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: finalizations[0].map {
                ($0.requestID, $0.committedInputTokenCount)
            }),
            ["native-a": 2]
        )
    }

    func testNativeMTPPromptLongerThanOneChunkPrefillsEveryChunkWithItsNextPromptToken() async throws {
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["chunked": 4],
            nativeTargetTopTokens: ["chunked": [5]]
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxPromptChunkTokens: 2,
            backend: backend
        )

        let result = try await scheduler.submit(Self.nativeRequest(
            id: "chunked",
            promptTokens: [1, 2, 3, 6, 7],
            maxOutputTokens: 2,
            proposals: [5],
            maximumDepth: 1
        ))

        XCTAssertEqual(result.outputTokens.count, 2)
        let prefills = await backend.prefillInputs()
        XCTAssertEqual(prefills.map(\.promptTokens), [[1, 2], [3, 6], [7]])
        XCTAssertTrue(prefills.allSatisfy(\.nativeMTPPromptPrefill))
        XCTAssertEqual(prefills.map(\.nativeMTPNextPromptToken), [3, 7, nil])
        XCTAssertEqual(prefills.map(\.isFinalChunk), [false, false, true])
        let nativeVerifyBatches = await backend.nativeVerifyBatches()
        XCTAssertFalse(nativeVerifyBatches.isEmpty)
    }

    /// SPEC-048 GLM drafter prompt window: with a 4096-column window and
    /// 2048-token chunks, only chunks ending past `promptTokenCount - 4096`
    /// feed the drafter. Without a window every chunk does.
    func testNativeMTPPromptWindowFlagsOnlyChunksReachingTheWindow() {
        let window = 4_096
        let chunk = 2_048
        func flagged(promptTokenCount: Int, window: Int?, keepsWholePrompt: Bool = false) -> [Bool] {
            let start = ContinuousBatchScheduler.nativeMTPPromptWindowStart(
                promptTokenCount: promptTokenCount,
                window: window,
                keepsWholePrompt: keepsWholePrompt
            )
            return stride(from: 0, to: promptTokenCount, by: chunk).map {
                min($0 + chunk, promptTokenCount) > start
            }
        }
        XCTAssertEqual(flagged(promptTokenCount: 1_024, window: window), [true])
        XCTAssertEqual(flagged(promptTokenCount: 4_096, window: window), [true, true])
        XCTAssertEqual(flagged(promptTokenCount: 5_120, window: window), [true, true, true])
        XCTAssertEqual(
            flagged(promptTokenCount: 32_768, window: window),
            Array(repeating: false, count: 14) + [true, true]
        )
        XCTAssertEqual(
            ContinuousBatchScheduler.nativeMTPPromptWindowStart(
                promptTokenCount: 32_768, window: window, keepsWholePrompt: false),
            28_672
        )
        XCTAssertEqual(
            ContinuousBatchScheduler.nativeMTPPromptWindowStart(
                promptTokenCount: 5_120, window: window, keepsWholePrompt: false),
            1_024
        )
        for count in [1_024, 4_096, 5_120, 32_768] {
            XCTAssertTrue(flagged(promptTokenCount: count, window: nil).allSatisfy { $0 }, "\(count)")
            // A snapshot row keeps the whole prompt on the drafter.
            XCTAssertTrue(
                flagged(promptTokenCount: count, window: window, keepsWholePrompt: true).allSatisfy { $0 },
                "\(count)"
            )
        }
    }

    /// The scheduler hands the backend the window start and flags only the
    /// chunks that reach it; the earlier chunks prefill as ordinary target
    /// work with no next-prompt-token pairing.
    func testNativeMTPPromptWindowSkipsDrafterPrefillOnChunksBeforeTheWindow() async throws {
        for window in [Int?.none, 3] {
            let backend = ScriptedBackend(
                scripts: [:],
                prefillTokens: ["windowed": 4],
                nativeTargetTopTokens: ["windowed": [5]]
            )
            let scheduler = try await makeScheduler(
                maxActiveRows: 1,
                maxPromptChunkTokens: 2,
                nativeMTPDrafterPromptWindow: window,
                backend: backend
            )
            let result = try await scheduler.submit(Self.nativeRequest(
                id: "windowed",
                promptTokens: [1, 2, 3, 6, 7, 8, 9],
                maxOutputTokens: 2,
                proposals: [5],
                maximumDepth: 1
            ))

            XCTAssertEqual(result.outputTokens.count, 2)
            let prefills = await backend.prefillInputs()
            XCTAssertEqual(prefills.map(\.promptTokens), [[1, 2], [3, 6], [7, 8], [9]])
            if window == nil {
                XCTAssertTrue(prefills.allSatisfy(\.nativeMTPPromptPrefill))
                XCTAssertEqual(prefills.map(\.nativeMTPNextPromptToken), [3, 7, 9, nil])
                XCTAssertEqual(prefills.map(\.nativeMTPPromptWindowStart), [0, 0, 0, 0])
            } else {
                // Window start 7 - 3 = 4: chunk [4, 6) starts the drafter.
                XCTAssertEqual(prefills.map(\.nativeMTPPromptPrefill), [false, false, true, true])
                XCTAssertEqual(prefills.map(\.nativeMTPNextPromptToken), [nil, nil, 9, nil])
                XCTAssertEqual(prefills.map(\.nativeMTPPromptWindowStart), [4, 4, 4, 4])
            }
        }
    }

    func testNativeMTPAppliesTerminalFilterBeforeBonusCandidate() async throws {
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["terminal": 7],
            nativeTargetTopTokens: ["terminal": [8, 99]]
        )
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)

        let result = try await scheduler.submit(Self.nativeRequest(
            id: "terminal",
            promptTokens: [1],
            maxOutputTokens: 3,
            stopTokenSequences: [[8]],
            proposals: [8],
            maximumDepth: 2
        ))

        XCTAssertEqual(result.generatedTokens, [7, 8])
        XCTAssertEqual(result.outputTokens, [7])
        XCTAssertEqual(result.terminalStatus, .stop)
        let committedProposalTokenCount = await backend.nativeFinalizations().first?.first?.committedProposalTokenCount
        XCTAssertEqual(committedProposalTokenCount, 1)
    }

    func testNativeMTPRejectionAtEachPositionCommitsOnlyAcceptedPrefix() async throws {
        for testCase in [
            (
                id: "reject-first",
                targetTopByStep: [[5, 6, 6], [6], [6]],
                expectedTokens: [5, 6, 6],
                expectedCommits: [0, 0, 0]
            ),
            (
                id: "reject-second",
                targetTopByStep: [[7, 5, 6], [6]],
                expectedTokens: [7, 5, 6],
                expectedCommits: [1, 0]
            ),
            (
                id: "accept-all",
                targetTopByStep: [[7, 8, 5]],
                expectedTokens: [7, 8, 5],
                expectedCommits: [2]
            ),
        ] {
            let backend = ScriptedBackend(
                scripts: [:],
                prefillTokens: [testCase.id: 1],
                nativeTargetTopTokensByStep: [testCase.id: testCase.targetTopByStep]
            )
            let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)

            let result = try await scheduler.submit(Self.nativeRequest(
                id: testCase.id,
                promptTokens: [1],
                maxOutputTokens: 4,
                proposals: [7, 8],
                maximumDepth: 2
            ))

            XCTAssertEqual(result.outputTokens, [1] + testCase.expectedTokens, testCase.id)
            let committedProposalTokenCounts = await backend.nativeFinalizations()
                .compactMap { $0.first?.committedProposalTokenCount }
            XCTAssertEqual(
                committedProposalTokenCounts,
                testCase.expectedCommits,
                testCase.id
            )
        }
    }

    func testNativeMTPForcedDepthZeroKeepsNativeVerificationIdentity() async throws {
        let directive = NativeMTPAdaptationDirective(
            generation: 1,
            forcedDepth: 0,
            runtimeFailureReason: nil
        )
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["forced-zero": 43],
            nativeTargetTopTokens: ["forced-zero": [44]]
        )
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)

        let result = try await scheduler.submit(Self.nativeRequest(
            id: "forced-zero",
            promptTokens: [4],
            maxOutputTokens: 2,
            proposals: [41, 42],
            maximumDepth: 2,
            directive: directive
        ))

        XCTAssertEqual(result.outputTokens, [43, 44])
        let decodeCallCount = await backend.decodeCallCount()
        let nativeVerifyProposals = await backend.nativeVerifyProposals()
        let committedProposalTokenCount = await backend.nativeFinalizations()
            .first?.first?.committedProposalTokenCount
        XCTAssertEqual(decodeCallCount, 0)
        XCTAssertEqual(nativeVerifyProposals, [["forced-zero": []]])
        XCTAssertEqual(committedProposalTokenCount, 0)
    }

    func testNativeMTPConfidenceParksOnlyRejectingRowAndRetriesAfterThirtyTwoCommits() async throws {
        let gate = AsyncGate()
        let config = try NativeMTPAdaptationConfig(qualifiedMaximumDepth: 1,
            decreaseThresholdPPM: 500_000, increaseThresholdPPM: 900_000,
            maxVerificationPositionsPerCommittedMilli: 4_000)
        let backend = ScriptedBackend(
            scripts: ["low": Array(repeating: 8, count: 400), "high": Array(repeating: 7, count: 400),
                      "ordinary": Array(repeating: 9, count: 400)],
            prefillTokens: ["low": 8, "high": 7, "ordinary": 9], prefillGate: gate,
            repeatedNativeProposals: ["low": [6], "high": [7]])
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 512)
        let scheduler = try await makeScheduler(descriptor: Self.descriptor(maxPhysicalBlocks: 512),
            maxActiveRows: 3, tokenDeliveryBufferLimit: 512, maxPrefillRowsPerIteration: 3,
            backend: backend, allocator: allocator)
        let low = Task { try await scheduler.submit(Self.nativeRequest(id: "low", promptTokens: [1],
            maxOutputTokens: 130, proposals: [], maximumDepth: 1, adaptationConfig: config)) }
        try await eventually { await backend.prefillCallCount() == 1 }
        let high = Task { try await scheduler.submit(Self.nativeRequest(id: "high", promptTokens: [1],
            maxOutputTokens: 220, proposals: [], maximumDepth: 1, adaptationConfig: config)) }
        let ordinary = Task { try await scheduler.submit(ContinuousBatchSchedulerRequest(id: "ordinary",
            conversationKey: "", promptTokens: [1], maxOutputTokens: 220, temperature: 0, topP: 1)) }
        try await eventually { await scheduler.metrics().waitingCount >= 2 }
        await gate.open()
        let lowResult = try await low.value
        let highResult = try await high.value
        let ordinaryResult = try await ordinary.value
        XCTAssertEqual(lowResult.outputTokens, Array(repeating: 8, count: 130))
        XCTAssertEqual(highResult.outputTokens, Array(repeating: 7, count: 220))
        XCTAssertEqual(ordinaryResult.outputTokens, Array(repeating: 9, count: 220))
        let captures = await backend.decodeCaptureFlags()
        XCTAssertTrue(captures.contains { $0["low"] == true && $0["ordinary"] == false })
        // A healthy row only takes ordinary for its last output token, when
        // no proposal plus bonus fits the remaining budget.
        XCTAssertLessThanOrEqual(captures.filter { $0["high"] != nil }.count, 1)
        let proposals = await backend.nativeProposalBatches().flatMap { $0 }.filter { $0.requestID == "low" }
        // First token comes from prefill; 64 rejected commits park this row,
        // and the next 32 ordinary commits restore its positive-depth probe.
        XCTAssertTrue(proposals.contains { $0.samplerStep == 65 - 1 })
        XCTAssertFalse(proposals.contains { (65..<97).contains($0.samplerStep) })
        XCTAssertTrue(proposals.contains { $0.samplerStep == 97 && $0.maximumProposalDepth == 1 })
        XCTAssertNotNil(lowResult.nativeMTPCounters)
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocks, 512)
    }

    func testNativeMTPConfidenceTupleBreakerSurvivesShortRequestsWithoutParkingAnotherTuple() async throws {
        let config = try NativeMTPAdaptationConfig(qualifiedMaximumDepth: 1,
            decreaseThresholdPPM: 500_000, increaseThresholdPPM: 900_000,
            maxVerificationPositionsPerCommittedMilli: 4_000)
        let ids = (0..<193).map { "short-\($0)" }
        let backend = ScriptedBackend(scripts: Dictionary(uniqueKeysWithValues: (ids + ["other", "integrity"]).map { ($0, [8, 8, 8]) }),
            prefillTokens: Dictionary(uniqueKeysWithValues: (ids + ["other", "integrity"]).map { ($0, 8) }),
            repeatedNativeProposals: Dictionary(uniqueKeysWithValues: (ids + ["other", "integrity"]).map { ($0, [6]) }))
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
        let fence = Self.nativeMTPFence()
        for id in ids {
            if id == "short-64" {
                // Deliberate R016 rejection fixtures keep their signed depth
                // even while the buyer tuple is parked in ordinary decode.
                let probe = try await scheduler.submit(Self.nativeRequest(id: "integrity", promptTokens: [1],
                    maxOutputTokens: 3, proposals: [], maximumDepth: 1, nativeMTPTupleFence: fence,
                    adaptationConfig: config, integrityProbe: true))
                XCTAssertEqual(probe.outputTokens, [8, 8, 8])
            }
            let result = try await scheduler.submit(Self.nativeRequest(id: id, promptTokens: [1],
                maxOutputTokens: 3, proposals: [], maximumDepth: 1, nativeMTPTupleFence: fence,
                adaptationConfig: config))
            XCTAssertEqual(result.outputTokens, [8, 8, 8])
        }
        let other = try await scheduler.submit(Self.nativeRequest(id: "other", promptTokens: [1],
            maxOutputTokens: 3, proposals: [], maximumDepth: 1,
            nativeMTPTupleFence: Self.nativeMTPFence(admission: String(repeating: "b", count: 64)),
            adaptationConfig: config))
        XCTAssertEqual(other.outputTokens, [8, 8, 8])
        let proposed = await backend.nativeProposalBatches().flatMap { $0 }.map(\.requestID)
        XCTAssertFalse(proposed.contains("short-64"))
        XCTAssertTrue(proposed.contains("short-128"))
        XCTAssertFalse(proposed.contains("short-192"))
        XCTAssertTrue(proposed.contains("other"))
        XCTAssertTrue(proposed.contains("integrity"))
        let captures = await backend.decodeCaptureFlags()
        XCTAssertTrue(captures.contains { $0["short-64"] == true })
        // A second violating window holds drafting at zero without changing
        // native request identity, failing output, or suppressing another tuple.
        XCTAssertTrue(captures.contains { $0["short-192"] == true })
    }

    func testNativeMTPLoadGateHoldsDepthZeroAboveBoundAndRestoresWithHysteresis() async throws {
        let backend = ScriptedBackend(
            scripts: ["gated": Array(100..<160), "ordinary": [31, 32, 33, 34]],
            prefillTokens: ["gated": 99]
        )
        // The buffer covers every token so a starved drain task under
        // parallel CI load cannot surface as delivery backpressure.
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            tokenDeliveryBufferLimit: 64,
            maxPrefillRowsPerIteration: 2,
            backend: backend
        )

        let native = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "gated",
                promptTokens: [10],
                maxOutputTokens: 30,
                proposals: [],
                maximumDepth: 1,
                maximumActiveRows: 1
            ))
        }
        let ordinary = Task {
            try await scheduler.submit(.init(
                id: "ordinary",
                conversationKey: "",
                promptTokens: [30],
                maxOutputTokens: 4,
                temperature: 0.0,
                topP: 1.0
            ))
        }
        let ordinaryResult = try await ordinary.value
        let nativeResult = try await native.value

        let referenceBackend = ScriptedBackend(
            scripts: ["reference": Array(100..<160)],
            prefillTokens: ["reference": 99]
        )
        // Match the mixed scheduler's delivery isolation: this 30-token
        // reference is parity evidence, not a delivery-scheduling test.
        let referenceScheduler = try await makeScheduler(
            maxActiveRows: 1,
            tokenDeliveryBufferLimit: 64,
            backend: referenceBackend
        )
        let referenceResult = try await referenceScheduler.submit(.init(
            id: "reference",
            conversationKey: "",
            promptTokens: [10],
            maxOutputTokens: 30,
            temperature: 0,
            topP: 1
        ))

        XCTAssertEqual(ordinaryResult.outputTokens, [31, 32, 33, 34])
        XCTAssertEqual(nativeResult.outputTokens, referenceResult.outputTokens)
        // Mixed batch: the ordinary row never entered native verification.
        let verifyBatches = await backend.nativeVerifyBatches()
        XCTAssertFalse(verifyBatches.contains { $0.contains("ordinary") })
        let ordinaryDecodeRows = await backend.decodeBatches().flatMap { $0 }
        XCTAssertTrue(ordinaryDecodeRows.contains("ordinary"))

        // While gated the native row never verifies at depth zero: it rides
        // the ordinary lockstep forward with drafter-column capture, so every
        // native proposal it makes is at full depth.
        let depths = await backend.nativeProposalBatches().flatMap { batch in
            batch.filter { $0.requestID == "gated" }.map(\.maximumProposalDepth)
        }
        XCTAssertTrue(depths.dropLast().allSatisfy { $0 == 1 }, "\(depths)")
        let captures = await backend.decodeCaptureFlags()
        let gatedRounds = captures.filter { $0["gated"] != nil }
        XCTAssertTrue(gatedRounds.allSatisfy { $0["gated"] == true }, "\(captures)")
        XCTAssertTrue(captures.allSatisfy { $0["ordinary"] != true }, "\(captures)")
        // Shape native* fused+ native+: the gate engages once, holds through
        // the overloaded rounds plus the whole calm window, and restores
        // without flapping back to the ordinary forward.
        let allEvents = await backend.events()
        let firstDepthZero = try XCTUnwrap(allEvents.firstIndex(of: "decode:gated"))
        let firstRestored = try XCTUnwrap(
            allEvents[firstDepthZero...].firstIndex { $0.hasPrefix("native_propose:") },
            "native depth never restored: \(allEvents)"
        )
        XCTAssertFalse(
            allEvents[firstDepthZero ..< firstRestored].contains { $0.hasPrefix("native_verify:") },
            "capacity-downgraded depth-zero rounds must not verify: \(allEvents)"
        )
        let events = allEvents.filter {
            $0 == "decode:gated" || $0.hasPrefix("native_propose:") && $0.contains("gated")
        }
        let fusedStart = try XCTUnwrap(events.firstIndex(of: "decode:gated"), "gate never engaged: \(events)")
        let fusedEnd = try XCTUnwrap(
            events[fusedStart...].firstIndex { $0 != "decode:gated" },
            "depth never restored: \(events)"
        )
        XCTAssertFalse(events[fusedEnd...].contains("decode:gated"), "\(events)")
        XCTAssertGreaterThanOrEqual(
            fusedEnd - fusedStart,
            ContinuousBatchScheduler.nativeMTPLoadGateReleaseRounds + 1,
            "\(events)"
        )
    }

    #if DEBUG || MACPROVIDER_LAB_HARNESS
    func testNativeMTPLabPhaseTrapRecordsExactPhaseAndConsumesCancellations() {
        let trap = NativeMTPLabPhaseTrap(cancellations: [
            .beforeFinalize: ["cancelled"],
        ])

        XCTAssertEqual(trap.trigger(phase: .beforeFinalize, requestIDs: ["cancelled", "peer"]), ["cancelled"])
        XCTAssertEqual(trap.trigger(phase: .beforeFinalize, requestIDs: ["cancelled", "peer"]), [])

        XCTAssertEqual(trap.snapshot(), [
            NativeMTPLabPhaseTrap.Event(
                phase: .beforeFinalize,
                requestIDs: ["cancelled", "peer"],
                cancelledRequestIDs: ["cancelled"]
            ),
            NativeMTPLabPhaseTrap.Event(
                phase: .beforeFinalize,
                requestIDs: ["cancelled", "peer"],
                cancelledRequestIDs: []
            ),
        ])
    }

    func testNativeMTPLabCommitTimingObserverRecordsOnlyMetadata() {
        let observer = NativeMTPLabCommittedTokenTimingObserver()

        observer.record(requestID: "row-a", ordinal: 0, outputCount: 1)
        observer.record(requestID: "row-a", ordinal: 1, outputCount: 2)

        let events = observer.snapshot()
        XCTAssertEqual(events.map(\.requestID), ["row-a", "row-a"])
        XCTAssertEqual(events.map(\.ordinal), [0, 1])
        XCTAssertEqual(events.map(\.outputCount), [1, 2])
        XCTAssertGreaterThan(events[0].monotonicNanoseconds, 0)
        XCTAssertGreaterThanOrEqual(events[1].monotonicNanoseconds, events[0].monotonicNanoseconds)
    }

    func testLabDecodeOutputCapStopsOrdinaryAtCapturedCompletionWithoutChangingRequestMax() async throws {
        let backend = ScriptedBackend(scripts: ["ordinary": [31, 32, 33, 34, 35]])
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            maxDecodeLockstepWindow: 4,
            backend: backend
        )
        let timing = NativeMTPLabCommittedTokenTimingObserver()
        await scheduler.installLabNativeMTPCommitTimingObserver(timing)
        await scheduler.installLabNativeMTPDecodeOutputCap(
            NativeMTPLabDecodeOutputCap(capsByRequestID: ["ordinary": 2])
        )

        let result = try await scheduler.submit(.init(
            id: "ordinary",
            conversationKey: "",
            promptTokens: [30],
            maxOutputTokens: 5,
            temperature: 0.0,
            topP: 1.0
        ))

        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.outputTokens, [31, 32])
        XCTAssertEqual(result.generatedTokens, [31, 32])
        XCTAssertEqual(result.completionTokens, 2)
        XCTAssertEqual(result.emittedTokens, 2)
        let decodeCallCount = await backend.decodeCallCount()
        XCTAssertEqual(decodeCallCount, 1)
        let events = timing.snapshot()
        XCTAssertEqual(events.map(\.requestID), ["ordinary", "ordinary"])
        XCTAssertEqual(events.map(\.ordinal), [0, 1])
        XCTAssertEqual(events.map(\.outputCount), [1, 2])
    }

    func testLabDecodeOutputCapLimitsNativeMultiTokenRoundBeforeFinalize() async throws {
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["native": 20],
            nativeTargetTopTokens: ["native": [21, 22]]
        )
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
        let timing = NativeMTPLabCommittedTokenTimingObserver()
        await scheduler.installLabNativeMTPCommitTimingObserver(timing)
        await scheduler.installLabNativeMTPDecodeOutputCap(
            NativeMTPLabDecodeOutputCap(capsByRequestID: ["native": 3])
        )

        let result = try await scheduler.submit(Self.nativeRequest(
            id: "native",
            promptTokens: [2],
            maxOutputTokens: 5,
            proposals: [21],
            maximumDepth: 1
        ))

        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.outputTokens, [20, 21, 22])
        XCTAssertEqual(result.generatedTokens, [20, 21, 22])
        XCTAssertEqual(result.completionTokens, 3)
        XCTAssertEqual(result.emittedTokens, 3)
        let nativeFinalizations = await backend.nativeFinalizations()
        let firstFinalization = try XCTUnwrap(nativeFinalizations.first?.first)
        XCTAssertEqual(firstFinalization.requestID, "native")
        XCTAssertEqual(firstFinalization.shouldCommit, true)
        XCTAssertEqual(firstFinalization.acceptedTokenIDs, [21, 22])
        XCTAssertEqual(firstFinalization.committedProposalTokenCount, 1)
        XCTAssertEqual(firstFinalization.committedInputTokenCount, 2)
        let events = timing.snapshot()
        XCTAssertEqual(events.map(\.requestID), ["native", "native", "native"])
        XCTAssertEqual(events.map(\.ordinal), [0, 1, 2])
        XCTAssertEqual(events.map(\.outputCount), [1, 2, 3])
    }

    private func assertNativeMTPTrapCancelledOnlyAtSelectedPhase(
        _ events: [NativeMTPLabPhaseTrap.Event],
        cancelledID: String,
        phase: NativeMTPLabPhaseTrapPhase,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(
            events.contains { event in
                event.phase == phase && event.cancelledRequestIDs.contains(cancelledID)
            },
            "expected trap cancellation for \(cancelledID) at \(phase); events=\(events)",
            file: file,
            line: line
        )
        for event in events where event.phase == phase && event.requestIDs.contains(cancelledID) {
            XCTAssertTrue(
                event.cancelledRequestIDs.contains(cancelledID),
                "cancelled row reached selected phase without trap cancellation; events=\(events)",
                file: file,
                line: line
            )
        }
        for event in events where Self.nativeMTPPhaseOrder(event.phase) > Self.nativeMTPPhaseOrder(phase) {
            XCTAssertFalse(
                event.requestIDs.contains(cancelledID),
                "cancelled row reached later phase \(event.phase); events=\(events)",
                file: file,
                line: line
            )
            XCTAssertFalse(
                event.cancelledRequestIDs.contains(cancelledID),
                "cancelled row was cancelled again at later phase \(event.phase); events=\(events)",
                file: file,
                line: line
            )
        }
    }

    private static func nativeMTPPhaseOrder(_ phase: NativeMTPLabPhaseTrapPhase) -> Int {
        switch phase {
        case .afterProposal: return 0
        case .afterVerify: return 1
        case .beforeFinalize: return 2
        }
    }

    func testNativeMTPAfterProposalTrapCancelsOnlySelectedRowBeforeVerify() async throws {
        let cancelledRecorder = TokenEventRecorder()
        let peerRecorder = TokenEventRecorder()
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["cancelled": 10, "peer": 20],
            nativeTargetTopTokens: ["cancelled": [11, 12], "peer": [21, 22]]
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            maxPrefillRowsPerIteration: 2,
            backend: backend,
            allocator: allocator
        )
        let trap = NativeMTPLabPhaseTrap(cancellations: [.afterProposal: ["cancelled"]])
        await scheduler.installLabNativeMTPPhaseTrap(trap)

        let cancelled = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "cancelled",
                promptTokens: [1],
                maxOutputTokens: 3,
                proposals: [11],
                maximumDepth: 1
            ), tokenSink: { event in
                cancelledRecorder.append(event)
            })
        }
        let peer = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "peer",
                promptTokens: [2],
                maxOutputTokens: 3,
                proposals: [21],
                maximumDepth: 1
            ), tokenSink: { event in
                peerRecorder.append(event)
            })
        }

        let cancelledResult = try await cancelled.value
        let peerResult = try await peer.value

        XCTAssertEqual(cancelledResult.terminalStatus, .cancelled)
        XCTAssertEqual(cancelledResult.outputTokens, [])
        XCTAssertEqual(cancelledRecorder.events().map(\.token), [10])
        XCTAssertEqual(peerResult.terminalStatus, .length)
        XCTAssertEqual(peerResult.outputTokens, [20, 21, 22])
        XCTAssertEqual(peerRecorder.events().map(\.token), [20, 21, 22])

        let proposalBatches = await backend.nativeProposalBatches()
        XCTAssertTrue(proposalBatches.flatMap { $0.map(\.requestID) }.contains("cancelled"), "\(proposalBatches)")
        XCTAssertTrue(proposalBatches.flatMap { $0.map(\.requestID) }.contains("peer"), "\(proposalBatches)")
        let verifyBatches = await backend.nativeVerifyBatches()
        XCTAssertFalse(verifyBatches.flatMap { $0 }.contains("cancelled"), "\(verifyBatches)")
        XCTAssertTrue(verifyBatches.flatMap { $0 }.contains("peer"), "\(verifyBatches)")
        let nativeFinalizations = await backend.nativeFinalizations().flatMap { $0 }
        let peerFinalization = try XCTUnwrap(nativeFinalizations.first { $0.requestID == "peer" })
        XCTAssertEqual(peerFinalization.shouldCommit, true)
        XCTAssertEqual(peerFinalization.committedProposalTokenCount, 1)
        XCTAssertEqual(peerFinalization.committedInputTokenCount, 2)
        XCTAssertEqual(peerFinalization.acceptedTokenIDs, [21, 22])
        XCTAssertFalse(nativeFinalizations.contains { $0.requestID == "cancelled" && $0.shouldCommit })

        assertNativeMTPTrapCancelledOnlyAtSelectedPhase(
            trap.snapshot(),
            cancelledID: "cancelled",
            phase: .afterProposal
        )
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytes, 0)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    func testNativeMTPAfterVerifyTrapCancelsOnlySelectedRowBeforeFinalize() async throws {
        let cancelledRecorder = TokenEventRecorder()
        let peerRecorder = TokenEventRecorder()
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["cancelled": 10, "peer": 20],
            nativeTargetTopTokens: ["cancelled": [11, 12], "peer": [21, 22]]
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            maxPrefillRowsPerIteration: 2,
            backend: backend,
            allocator: allocator
        )
        let trap = NativeMTPLabPhaseTrap(cancellations: [.afterVerify: ["cancelled"]])
        await scheduler.installLabNativeMTPPhaseTrap(trap)

        let cancelled = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "cancelled",
                promptTokens: [1],
                maxOutputTokens: 3,
                proposals: [11],
                maximumDepth: 1
            ), tokenSink: { event in
                cancelledRecorder.append(event)
            })
        }
        let peer = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "peer",
                promptTokens: [2],
                maxOutputTokens: 3,
                proposals: [21],
                maximumDepth: 1
            ), tokenSink: { event in
                peerRecorder.append(event)
            })
        }

        let cancelledResult = try await cancelled.value
        let peerResult = try await peer.value

        XCTAssertEqual(cancelledResult.terminalStatus, .cancelled)
        XCTAssertEqual(cancelledResult.outputTokens, [])
        XCTAssertEqual(cancelledRecorder.events().map(\.token), [10])
        XCTAssertEqual(peerResult.terminalStatus, .length)
        XCTAssertEqual(peerResult.outputTokens, [20, 21, 22])
        XCTAssertEqual(peerRecorder.events().map(\.token), [20, 21, 22])

        let verifyBatches = await backend.nativeVerifyBatches()
        XCTAssertTrue(verifyBatches.flatMap { $0 }.contains("cancelled"), "\(verifyBatches)")
        XCTAssertTrue(verifyBatches.flatMap { $0 }.contains("peer"), "\(verifyBatches)")
        let nativeFinalizations = await backend.nativeFinalizations().flatMap { $0 }
        let cancelledFinalization = try XCTUnwrap(nativeFinalizations.first { $0.requestID == "cancelled" })
        let peerFinalization = try XCTUnwrap(nativeFinalizations.first { $0.requestID == "peer" })
        XCTAssertEqual(cancelledFinalization.shouldCommit, false)
        XCTAssertEqual(cancelledFinalization.committedProposalTokenCount, 0)
        XCTAssertEqual(cancelledFinalization.committedInputTokenCount, 0)
        XCTAssertEqual(cancelledFinalization.acceptedTokenIDs, [])
        XCTAssertEqual(peerFinalization.shouldCommit, true)
        XCTAssertEqual(peerFinalization.committedProposalTokenCount, 1)
        XCTAssertEqual(peerFinalization.committedInputTokenCount, 2)
        XCTAssertEqual(peerFinalization.acceptedTokenIDs, [21, 22])

        assertNativeMTPTrapCancelledOnlyAtSelectedPhase(
            trap.snapshot(),
            cancelledID: "cancelled",
            phase: .afterVerify
        )
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytes, 0)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    /// JOURNEY step-09 shape (window A2, glm5_next): the cancelled row is
    /// native and its peer is an ordinary row (conversation key) in the same
    /// scheduler. For every trap phase and for decode windows 1 and 16 the
    /// cancelled row ends `cancelled`, the ordinary peer runs to its length,
    /// and no round reservation or block stays held.
    func testNativeMTPPhaseCancelWithOrdinaryPeerFinishesThePeer() async throws {
        let phases: [NativeMTPLabPhaseTrapPhase] = [.afterProposal, .afterVerify, .beforeFinalize]
        for window in [1, 16] {
            for phase in phases {
                let label = "phase \(phase.rawValue) window \(window)"
                let backend = ScriptedBackend(
                    scripts: ["peer": [21, 22, 23, 24, 25, 26, 27]],
                    prefillTokens: ["cancelled": 10, "peer": 20],
                    nativeTargetTopTokens: ["cancelled": [11, 12]]
                )
                let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
                let scheduler = try await makeScheduler(
                    maxActiveRows: 2,
                    maxDecodeLockstepWindow: window,
                    maxPrefillRowsPerIteration: 2,
                    backend: backend,
                    allocator: allocator
                )
                let trap = NativeMTPLabPhaseTrap(cancellations: [phase: ["cancelled"]])
                await scheduler.installLabNativeMTPPhaseTrap(trap)
                let cancelled = Task {
                    try await scheduler.submit(Self.nativeRequest(
                        id: "cancelled", promptTokens: [1], maxOutputTokens: 6, proposals: [11], maximumDepth: 1
                    ))
                }
                let peer = Task {
                    try await scheduler.submit(ContinuousBatchSchedulerRequest(
                        id: "peer", conversationKey: "", promptTokens: [2], maxOutputTokens: 8, temperature: 0
                    ))
                }
                let cancelledResult = try await cancelled.value
                let peerResult = try await peer.value
                XCTAssertEqual(cancelledResult.terminalStatus, .cancelled, label)
                XCTAssertEqual(peerResult.terminalStatus, .length, label)
                XCTAssertEqual(peerResult.generatedTokens.count, 8, label)
                XCTAssertEqual(peerResult.generatedTokens.first, 20, label)
                let reserved = await scheduler.nativeMTPReservedRoundBytesSnapshot()
                XCTAssertEqual(reserved, 0, label)
                try await eventually { await allocator.freeBlockCount() == 16 }
            }
        }
    }

    /// The no-progress guard: decode passes that keep running for a row but
    /// move nothing (no token, no terminal result) make the pump fail that
    /// row loudly after a bounded number of passes instead of spinning
    /// forever. A backend that omits a row's outcome already fails it
    /// (`continuous_batching_row_sampling_failed`), checked here too.
    func testDecodeStepsWithoutProgressFailTheRowInsteadOfSpinning() async throws {
        let silent = SilentDecodeBackend()
        let omitting = try await makeScheduler(
            descriptor: Self.descriptor(maxPhysicalBlocks: 64),
            maxActiveRows: 2,
            backend: silent,
            allocator: PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 64)
        )
        let omitted = try await omitting.submit(.init(
            id: "omitted", conversationKey: "", promptTokens: [1], maxOutputTokens: 4
        ))
        XCTAssertEqual(omitted.errorCode, "continuous_batching_row_sampling_failed")

        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(maxPhysicalBlocks: 64),
            maxActiveRows: 2,
            backend: ScriptedBackend(scripts: ["stuck": [7, 8, 9]], prefillTokens: ["stuck": 6]),
            allocator: PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 64)
        )
        await scheduler.setTestDecodeStepsAreNoOps(true)
        let result = try await scheduler.submit(.init(
            id: "stuck", conversationKey: "", promptTokens: [1], maxOutputTokens: 4
        ))
        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_scheduler_no_progress")
        let metrics = await scheduler.metrics()
        XCTAssertEqual(metrics.activeDecodeRows, 0)
    }

    /// Streamed window tokens are progress for the no-progress guard. With a
    /// 16-step window every token arrives through the streamed path, so 64
    /// healthy windows (about 1024 tokens) must not read as a stall: 4 rows
    /// and 1 row each run past 1025 tokens and end `.length` with the full
    /// count.
    func testStreamedWindowsPast64PassesAreProgress() async throws {
        let backend = StreamingWindowBackend(scripts: [
            "r1": [10, 11], "r2": [20, 21], "r3": [30, 31], "r4": [40, 41],
        ])
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(blockSizeTokens: 16, maxPhysicalBlocks: 512),
            maxActiveRows: 4,
            tokenDeliveryBufferLimit: 4096,
            maxDecodeLockstepWindow: 16,
            maxPrefillRowsPerIteration: 4,
            backend: backend,
            allocator: PagedKVBlockAllocator(blockSizeTokens: 16, maxPhysicalBlocks: 512)
        )
        let results = try await withThrowingTaskGroup(of: ContinuousBatchSchedulerResult.self) { group in
            for id in ["r1", "r2", "r3", "r4"] {
                group.addTask {
                    try await scheduler.submit(.init(
                        id: id, conversationKey: "", promptTokens: [1, 2, 3], maxOutputTokens: 1100, temperature: 0
                    ))
                }
            }
            var out: [ContinuousBatchSchedulerResult] = []
            for try await result in group { out.append(result) }
            return out
        }
        XCTAssertEqual(results.count, 4)
        for result in results {
            XCTAssertEqual(result.terminalStatus, .length, "errorCode=\(String(describing: result.errorCode))")
            XCTAssertNil(result.errorCode)
            XCTAssertEqual(result.completionTokens, 1100)
            XCTAssertEqual(result.outputTokens.count, 1100)
        }
        let windows = await backend.stepsRunPerWindow()
        XCTAssertGreaterThan(windows.count, ContinuousBatchScheduler.decodePassesWithoutProgressLimit)
        XCTAssertTrue(windows.contains(16))

        let single = StreamingWindowBackend(scripts: ["s1": [10, 11]])
        let singleScheduler = try await makeScheduler(
            descriptor: Self.descriptor(blockSizeTokens: 16, maxPhysicalBlocks: 512),
            maxActiveRows: 4,
            tokenDeliveryBufferLimit: 4096,
            maxDecodeLockstepWindow: 16,
            backend: single,
            allocator: PagedKVBlockAllocator(blockSizeTokens: 16, maxPhysicalBlocks: 512)
        )
        let one = try await singleScheduler.submit(.init(
            id: "s1", conversationKey: "", promptTokens: [1, 2, 3], maxOutputTokens: 1100, temperature: 0
        ))
        XCTAssertEqual(one.terminalStatus, .length, "errorCode=\(String(describing: one.errorCode))")
        XCTAssertEqual(one.completionTokens, 1100)
        XCTAssertEqual(one.outputTokens.count, 1100)
        let singleWindows = await single.stepsRunPerWindow()
        XCTAssertGreaterThan(singleWindows.count, ContinuousBatchScheduler.decodePassesWithoutProgressLimit)
    }

    /// Control: a row under 64 windows (1000 tokens) finishes too.
    func testStreamedWindowsUnder64PassesFinish() async throws {
        let backend = StreamingWindowBackend(scripts: ["c1": [10, 11]])
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(blockSizeTokens: 16, maxPhysicalBlocks: 512),
            maxActiveRows: 4,
            tokenDeliveryBufferLimit: 4096,
            maxDecodeLockstepWindow: 16,
            backend: backend,
            allocator: PagedKVBlockAllocator(blockSizeTokens: 16, maxPhysicalBlocks: 512)
        )
        let result = try await scheduler.submit(.init(
            id: "c1", conversationKey: "", promptTokens: [1, 2, 3], maxOutputTokens: 1000, temperature: 0
        ))
        XCTAssertEqual(result.terminalStatus, .length, "errorCode=\(String(describing: result.errorCode))")
        XCTAssertEqual(result.completionTokens, 1000)
    }

    /// A real stall still trips the guard after streamed windows: the row
    /// streams past 64 windows, then the backend halts and later decode
    /// passes stream nothing and apply nothing, so the guard fails the row
    /// after 64 such passes instead of spinning.
    func testStreamedWindowsThatHaltStillTripTheNoProgressGuard() async throws {
        let recorder = TokenEventRecorder()
        let gate = AsyncGate()
        let haltBeforeWindow = 70
        let backend = StreamingWindowBackend(
            scripts: ["halts": [10, 11]],
            gate: gate,
            haltBeforeWindow: haltBeforeWindow
        )
        let scheduler = try await makeScheduler(
            descriptor: Self.descriptor(blockSizeTokens: 16, maxPhysicalBlocks: 512),
            maxActiveRows: 4,
            tokenDeliveryBufferLimit: 4096,
            maxDecodeLockstepWindow: 16,
            backend: backend,
            allocator: PagedKVBlockAllocator(blockSizeTokens: 16, maxPhysicalBlocks: 512)
        )
        let submitted = Task {
            try await scheduler.submit(
                .init(id: "halts", conversationKey: "", promptTokens: [1, 2, 3], maxOutputTokens: 4096, temperature: 0),
                tokenSink: { recorder.append($0) }
            )
        }
        try await eventually(timeoutNanoseconds: 30_000_000_000) { await backend.blockedAtGate() }
        await scheduler.setTestDecodeStepsAreNoOps(true)
        await gate.open()
        let result = try await submitted.value
        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_scheduler_no_progress")
        XCTAssertGreaterThan(result.emittedTokens, 1025)
        XCTAssertLessThan(result.emittedTokens, 4096)
        XCTAssertEqual(recorder.events().count, result.emittedTokens)
        let windows = await backend.finishedWindowCount()
        XCTAssertEqual(windows, haltBeforeWindow + 1)
        let metrics = await scheduler.metrics()
        XCTAssertEqual(metrics.activeDecodeRows, 0)
    }

    func testNativeMTPBeforeFinalizeTrapCancelsOnlySelectedRowBeforeCommit() async throws {
        let cancelledRecorder = TokenEventRecorder()
        let peerRecorder = TokenEventRecorder()
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["cancelled": 10, "peer": 20],
            nativeTargetTopTokens: ["cancelled": [11, 12], "peer": [21, 22]]
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            maxPrefillRowsPerIteration: 2,
            backend: backend,
            allocator: allocator
        )
        let trap = NativeMTPLabPhaseTrap(cancellations: [.beforeFinalize: ["cancelled"]])
        await scheduler.installLabNativeMTPPhaseTrap(trap)

        let cancelled = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "cancelled",
                promptTokens: [1],
                maxOutputTokens: 3,
                proposals: [11],
                maximumDepth: 1
            ), tokenSink: { event in
                cancelledRecorder.append(event)
            })
        }
        let peer = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "peer",
                promptTokens: [2],
                maxOutputTokens: 3,
                proposals: [21],
                maximumDepth: 1
            ), tokenSink: { event in
                peerRecorder.append(event)
            })
        }

        let cancelledResult = try await cancelled.value
        let peerResult = try await peer.value

        XCTAssertEqual(cancelledResult.terminalStatus, .cancelled)
        XCTAssertEqual(cancelledResult.outputTokens, [])
        XCTAssertEqual(cancelledRecorder.events().map(\.token), [10])
        XCTAssertEqual(peerResult.terminalStatus, .length)
        XCTAssertEqual(peerResult.outputTokens, [20, 21, 22])
        XCTAssertEqual(peerRecorder.events().map(\.token), [20, 21, 22])

        let nativeFinalizations = await backend.nativeFinalizations().flatMap { $0 }
        let cancelledFinalization = try XCTUnwrap(nativeFinalizations.first { $0.requestID == "cancelled" })
        let peerFinalization = try XCTUnwrap(nativeFinalizations.first { $0.requestID == "peer" })
        XCTAssertEqual(cancelledFinalization.shouldCommit, false)
        XCTAssertEqual(cancelledFinalization.committedProposalTokenCount, 0)
        XCTAssertEqual(cancelledFinalization.committedInputTokenCount, 0)
        XCTAssertEqual(cancelledFinalization.acceptedTokenIDs, [])
        XCTAssertEqual(peerFinalization.shouldCommit, true)
        XCTAssertEqual(peerFinalization.committedProposalTokenCount, 1)
        XCTAssertEqual(peerFinalization.committedInputTokenCount, 2)
        XCTAssertEqual(peerFinalization.acceptedTokenIDs, [21, 22])

        assertNativeMTPTrapCancelledOnlyAtSelectedPhase(
            trap.snapshot(),
            cancelledID: "cancelled",
            phase: .beforeFinalize
        )
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytes, 0)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    /// SPEC-048-R015 gated-cell evidence comes from the scheduler's own gate:
    /// every fused round of a held native row counts, and the hold ends in a
    /// committed native round once the gate releases.
    func testLoadGateRecorderCountsHeldRoundsAndRestoration() async throws {
        let backend = ScriptedBackend(
            scripts: ["gated": Array(100..<160), "ordinary": [31, 32, 33, 34]],
            prefillTokens: ["gated": 99]
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2, tokenDeliveryBufferLimit: 64, maxPrefillRowsPerIteration: 2, backend: backend
        )
        let recorder = NativeMTPLoadGateRecorder()
        await scheduler.installLabNativeMTPLoadGateRecorder(recorder)
        // Both rows must be admitted together so the native row actually
        // exceeds its one-row bound, regardless of task scheduling order.
        let installed = await scheduler.installLabBatchComposition(["gated", "ordinary"])
        XCTAssertTrue(installed)

        let native = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "gated", promptTokens: [10], maxOutputTokens: 30,
                proposals: [], maximumDepth: 1, maximumActiveRows: 1
            ))
        }
        let ordinary = Task {
            try await scheduler.submit(.init(
                id: "ordinary", conversationKey: "", promptTokens: [30],
                maxOutputTokens: 4, temperature: 0.0, topP: 1.0
            ))
        }
        _ = try await ordinary.value
        let nativeResult = try await native.value
        XCTAssertEqual(nativeResult.terminalStatus, .length)

        let fusedRounds = await backend.events().filter { $0 == "decode:gated" }.count
        let summary = recorder.summary(requestIDs: ["gated", "ordinary"])
        XCTAssertGreaterThan(fusedRounds, 0)
        XCTAssertEqual(summary.depthZeroRounds, fusedRounds)
        XCTAssertEqual(summary.holdEpisodes, 1)
        XCTAssertEqual(summary.depthRestorations, 1)
        XCTAssertEqual(summary.heldFinishesClean, 0)
        XCTAssertEqual(summary.heldUnresolved, 0)
    }

    func testLoadGateRecorderCountsARowThatFinishesWhileHeld() async throws {
        let backend = ScriptedBackend(
            scripts: ["gated": Array(100..<160), "ordinary": Array(31..<61)],
            prefillTokens: ["gated": 99]
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2, tokenDeliveryBufferLimit: 64, maxPrefillRowsPerIteration: 2, backend: backend
        )
        let recorder = NativeMTPLoadGateRecorder()
        await scheduler.installLabNativeMTPLoadGateRecorder(recorder)
        // Both rows must be admitted together so the native row actually
        // exceeds its one-row bound, regardless of task scheduling order.
        let installed = await scheduler.installLabBatchComposition(["gated", "ordinary"])
        XCTAssertTrue(installed)

        let native = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "gated", promptTokens: [10], maxOutputTokens: 4,
                proposals: [], maximumDepth: 1, maximumActiveRows: 1
            ))
        }
        let ordinary = Task {
            try await scheduler.submit(.init(
                id: "ordinary", conversationKey: "", promptTokens: [30],
                maxOutputTokens: 30, temperature: 0.0, topP: 1.0
            ))
        }
        let nativeResult = try await native.value
        _ = try await ordinary.value
        XCTAssertEqual(nativeResult.terminalStatus, .length)

        let summary = recorder.summary(requestIDs: ["gated"])
        XCTAssertGreaterThan(summary.depthZeroRounds, 0)
        XCTAssertEqual(summary.holdEpisodes, summary.depthRestorations + summary.heldFinishesClean)
        XCTAssertEqual(summary.heldFinishesClean, 1)
        XCTAssertEqual(summary.heldUnresolved, 0)
    }
    #endif

    func testNativeMTPLoadGateLeavesMixedBatchWithinBoundAtFullDepth() async throws {
        let backend = ScriptedBackend(
            scripts: ["within": Array(100..<120), "ordinary": [31, 32, 33, 34]],
            prefillTokens: ["within": 99]
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            maxPrefillRowsPerIteration: 2,
            backend: backend
        )

        let native = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "within",
                promptTokens: [10],
                maxOutputTokens: 8,
                proposals: [],
                maximumDepth: 1,
                maximumActiveRows: 2
            ))
        }
        let ordinary = Task {
            try await scheduler.submit(.init(
                id: "ordinary",
                conversationKey: "",
                promptTokens: [30],
                maxOutputTokens: 4,
                temperature: 0.0,
                topP: 1.0
            ))
        }
        _ = try await ordinary.value
        let nativeResult = try await native.value

        XCTAssertEqual(nativeResult.outputTokens.count, 8)
        let depths = await backend.nativeProposalBatches().flatMap { batch in
            batch.filter { $0.requestID == "within" }.map(\.maximumProposalDepth)
        }
        XCTAssertTrue(depths.dropLast().allSatisfy { $0 == 1 }, "\(depths)")
    }

    func testNativeMTPProposalIsNotCalledBeforeCompleteRoundReservation() async throws {
        let proposalGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["reserved": 6],
            nativeTargetTopTokens: ["reserved": [7]],
            nativeProposalGate: proposalGate
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            nativeMTPRoundByteCapacity: 64,
            backend: backend,
            allocator: allocator
        )

        let task = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "reserved",
                promptTokens: [1],
                maxOutputTokens: 2,
                proposals: [7],
                maximumDepth: 1,
                completeWindowBytes: 24
            ))
        }

        try await eventually { await backend.nativeProposalBatches().count == 1 }
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        let freeBlocksWhileReserved = await allocator.freeBlockCount()
        XCTAssertEqual(reservedRoundBytes, 24)
        XCTAssertLessThan(freeBlocksWhileReserved, 16)

        await proposalGate.open()
        let result = try await task.value
        XCTAssertEqual(result.outputTokens, [6, 7])
        let reservedRoundBytesAfterCompletion = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytesAfterCompletion, 0)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    func testNativeMTPConcurrentRowsCannotOvercommitRoundByteBudgetBeforeProposal() async throws {
        let decodeGate = AsyncGate()
        let proposalGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["blocker": [4, 5]],
            prefillTokens: ["a": 6, "b": 8],
            decodeGate: decodeGate,
            nativeTargetTopTokens: ["a": [7], "b": [9]],
            nativeProposalGate: proposalGate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 3,
            maxPrefillRowsPerIteration: 2,
            nativeMTPRoundByteCapacity: 24,
            backend: backend
        )

        let blocker = Task {
            try await scheduler.submit(.init(
                id: "blocker",
                conversationKey: "",
                promptTokens: [0],
                maxOutputTokens: 2
            ))
        }
        try await eventually { await scheduler.metrics().activeDecodeRows == 1 }

        let a = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "a",
                promptTokens: [1],
                maxOutputTokens: 2,
                proposals: [7],
                maximumDepth: 1,
                completeWindowBytes: 16
            ))
        }
        let b = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "b",
                promptTokens: [2],
                maxOutputTokens: 2,
                proposals: [9],
                maximumDepth: 1,
                completeWindowBytes: 16
            ))
        }

        try await eventually { await scheduler.metrics().waitingCount == 2 }
        await decodeGate.open()
        _ = try await blocker.value
        try await eventually { await scheduler.nativeMTPReservedRoundBytesSnapshot() == 16 }
        await proposalGate.open()
        let results = try await [a.value, b.value]
        XCTAssertEqual(results.filter { $0.terminalStatus == .length }.count, 1)
        XCTAssertEqual(
            results.first { $0.terminalStatus == .requestFailed }?.errorCode,
            "continuous_batching_native_mtp_round_memory_exhausted"
        )
        let proposalBatches = await backend.nativeProposalBatches()
        XCTAssertFalse(proposalBatches.contains { $0.count > 1 })
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytes, 0)
    }

    func testNativeMTPByteCapacityFailureReducesDepthBeforeProposal() async throws {
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["fallback-depth": 6],
            nativeTargetTopTokens: ["fallback-depth": [7]]
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            nativeMTPRoundByteCapacity: 24,
            backend: backend
        )

        let result = try await scheduler.submit(Self.nativeRequest(
            id: "fallback-depth",
            promptTokens: [1],
            maxOutputTokens: 3,
            stopTokenSequences: [[7]],
            proposals: [7],
            maximumDepth: 1,
            completeWindowBytesByDepth: [8, 32]
        ))

        XCTAssertEqual(result.outputTokens, [6])
        XCTAssertEqual(result.terminalStatus, .stop)
        let proposalDepths = await backend.nativeProposalBatches().flatMap {
            $0.map(\.maximumProposalDepth)
        }
        XCTAssertEqual(proposalDepths, [0])
        let verifyInputs = await backend.nativeVerifyInputTokenCounts()
        XCTAssertEqual(verifyInputs, [["fallback-depth": 1]])
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytes, 0)
    }

    /// SPEC-048 R012: a glm5_next round reserves the bytes it stages at the
    /// row's own context when they exceed the signed ceiling (a ceiling
    /// derived at a shorter context), so the byte capacity refuses depth 1
    /// (two KDA state sets, about 295 MB) and the row verifies at depth 0
    /// (one set); the same signed ceiling without the family proposes at
    /// depth 1 (whose scripted round this fixture does not complete).
    func testNativeMTPGLMRoundReservesStagedBytesAboveSignedCeiling() async throws {
        for (family, expectedDepths) in [(NativeMTPStagedRoundBytes.glm5NextFamilyAdapter, [0]), (nil, [1])] {
            let backend = ScriptedBackend(
                scripts: [:],
                prefillTokens: ["staged": 6],
                nativeTargetTopTokens: ["staged": [7]]
            )
            let scheduler = try await makeScheduler(
                maxActiveRows: 1,
                nativeMTPRoundByteCapacity: 200_000_000,
                backend: backend
            )
            let result = try await scheduler.submit(Self.nativeRequest(
                id: "staged",
                promptTokens: [1],
                maxOutputTokens: 3,
                stopTokenSequences: [[7]],
                proposals: [7],
                maximumDepth: 1,
                completeWindowBytesByDepth: [16, 16],
                familyAdapter: family
            ))
            if family != nil {
                XCTAssertEqual(result.terminalStatus, .stop)
            }
            let proposalDepths = await backend.nativeProposalBatches().flatMap {
                $0.map(\.maximumProposalDepth)
            }
            XCTAssertEqual(proposalDepths, expectedDepths, "family \(family ?? "nil")")
            let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
            XCTAssertEqual(reservedRoundBytes, 0)
        }
    }

    func testNativeMTPSystemHeadroomFailureReducesDepthBeforeProposal() async throws {
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["headroom-depth": 6],
            nativeTargetTopTokens: ["headroom-depth": [7]]
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            nativeMTPRoundByteCapacity: 64,
            nativeMTPRoundSystemMemoryProbe: Self.nativeMTPMemoryProbe(
                availableBytes: 124,
                physicalBytes: 1_000
            ),
            backend: backend
        )

        let result = try await scheduler.submit(Self.nativeRequest(
            id: "headroom-depth",
            promptTokens: [1],
            maxOutputTokens: 3,
            stopTokenSequences: [[7]],
            proposals: [7],
            maximumDepth: 1,
            completeWindowBytesByDepth: [8, 32]
        ))

        XCTAssertEqual(result.outputTokens, [6])
        XCTAssertEqual(result.terminalStatus, .stop)
        let proposalDepths = await backend.nativeProposalBatches().flatMap {
            $0.map(\.maximumProposalDepth)
        }
        XCTAssertEqual(proposalDepths, [0])
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytes, 0)
    }

    func testNativeMTPSystemHeadroomFailureAtDepthZeroFailsBeforeProposal() async throws {
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["no-headroom": 6],
            nativeTargetTopTokens: ["no-headroom": [7]]
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            nativeMTPRoundByteCapacity: 64,
            nativeMTPRoundSystemMemoryProbe: Self.nativeMTPMemoryProbe(
                availableBytes: 107,
                physicalBytes: 1_000
            ),
            backend: backend
        )

        let result = try await scheduler.submit(Self.nativeRequest(
            id: "no-headroom",
            promptTokens: [1],
            maxOutputTokens: 3,
            proposals: [7],
            maximumDepth: 1,
            completeWindowBytesByDepth: [8, 32]
        ))

        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_native_mtp_round_memory_exhausted")
        let proposalBatches = await backend.nativeProposalBatches()
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(proposalBatches, [])
        XCTAssertEqual(reservedRoundBytes, 0)
    }

    func testNativeMTPConcurrentRowsHonorSystemHeadroomAndRelease() async throws {
        let decodeGate = AsyncGate()
        let proposalGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["blocker": [4, 5]],
            prefillTokens: ["a": 6, "b": 8],
            decodeGate: decodeGate,
            nativeTargetTopTokens: ["a": [7], "b": [9]],
            nativeProposalGate: proposalGate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 3,
            maxPrefillRowsPerIteration: 2,
            nativeMTPRoundByteCapacity: 64,
            nativeMTPRoundSystemMemoryProbe: Self.nativeMTPMemoryProbe(
                availableBytes: 124,
                physicalBytes: 1_000
            ),
            backend: backend
        )

        let blocker = Task {
            try await scheduler.submit(.init(
                id: "blocker",
                conversationKey: "",
                promptTokens: [0],
                maxOutputTokens: 2
            ))
        }
        try await eventually { await scheduler.metrics().activeDecodeRows == 1 }

        let a = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "a",
                promptTokens: [1],
                maxOutputTokens: 2,
                proposals: [7],
                maximumDepth: 1,
                completeWindowBytes: 16
            ))
        }
        let b = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "b",
                promptTokens: [2],
                maxOutputTokens: 2,
                proposals: [9],
                maximumDepth: 1,
                completeWindowBytes: 16
            ))
        }

        try await eventually { await scheduler.metrics().waitingCount == 2 }
        await decodeGate.open()
        _ = try await blocker.value
        try await eventually { await scheduler.nativeMTPReservedRoundBytesSnapshot() == 16 }
        await proposalGate.open()
        let results = try await [a.value, b.value]
        XCTAssertEqual(results.filter { $0.terminalStatus == .length }.count, 1)
        XCTAssertEqual(
            results.first { $0.terminalStatus == .requestFailed }?.errorCode,
            "continuous_batching_native_mtp_round_memory_exhausted"
        )
        let proposalBatches = await backend.nativeProposalBatches()
        XCTAssertFalse(proposalBatches.contains { $0.count > 1 })
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytes, 0)
    }

    func testNativeMTPProposalFailureReleasesCompleteRoundReservation() async throws {
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["throws": 6],
            nativeTargetTopTokens: ["throws": [7]],
            nativeProposalError: BackendFailure()
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            nativeMTPRoundByteCapacity: 64,
            backend: backend,
            allocator: allocator
        )

        let result = try await scheduler.submit(Self.nativeRequest(
            id: "throws",
            promptTokens: [1],
            maxOutputTokens: 2,
            proposals: [7],
            maximumDepth: 1,
            completeWindowBytes: 24
        ))

        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_native_mtp_proposal_failed")
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytes, 0)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    /// #2530 item 2.1: a serial native family's packed proposal cannot run.
    /// The row continues on ordinary decode instead of failing the request.
    func testSerialNativeMTPProposalFailureDowngradesToOrdinaryDecode() async throws {
        let backend = ScriptedBackend(
            scripts: ["serial-fallback": [11, 12]],
            prefillTokens: ["serial-fallback": 6],
            nativeTargetTopTokens: ["serial-fallback": [7]],
            nativeProposalError: BackendFailure()
        )
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)
        let result = try await scheduler.submit(Self.nativeRequest(
            id: "serial-fallback",
            promptTokens: [1],
            maxOutputTokens: 2,
            proposals: [7],
            maximumDepth: 1,
            familyAdapter: "inkling2_dspark_v1"
        ))
        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertNil(result.errorCode)
        XCTAssertEqual(result.generatedTokens.count, 2)
        let decodeCalls = await backend.decodeCallCount()
        XCTAssertGreaterThanOrEqual(decodeCalls, 1)
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytes, 0)
    }

    func testNativeMTPFirstRoundFailureBeforeVisibleOutputDoesNotIncrementPostoutputFailures() async throws {
        let sink = NativeMTPStatusSink(
            supported: true,
            enabled: true,
            family: "test_mtp",
            proposalDepth: 1,
            throughputDeltaPPM: 0,
            resetGeneration: 1,
            lastReason: .active
        )
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["first-round": 6],
            nativeTargetTopTokens: ["first-round": [7]],
            nativeProposalError: BackendFailure()
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            nativeMTPStatusSink: sink,
            backend: backend
        )

        let result = try await scheduler.submit(Self.nativeRequest(
            id: "first-round",
            promptTokens: [1],
            maxOutputTokens: 2,
            stopTokenSequences: [[6, 99]],
            proposals: [7],
            maximumDepth: 1
        ))

        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_native_mtp_proposal_failed")
        XCTAssertEqual(sink.snapshot().postoutputFailures, 0)
    }

    func testNativeMTPLaterRoundFailureAfterVisibleOutputIncrementsPostoutputFailures() async throws {
        let sink = NativeMTPStatusSink(
            supported: true,
            enabled: true,
            family: "test_mtp",
            proposalDepth: 1,
            throughputDeltaPPM: 0,
            resetGeneration: 1,
            lastReason: .active
        )
        let recorder = TokenEventRecorder()
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["later-round": 6],
            nativeTargetTopTokensByStep: ["later-round": [[7, 8]]],
            nativeProposalErrorAfterCall: 2
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            nativeMTPStatusSink: sink,
            backend: backend
        )

        let result = try await scheduler.submit(Self.nativeRequest(
            id: "later-round",
            promptTokens: [1],
            maxOutputTokens: 4,
            proposals: [7],
            maximumDepth: 1
        ), tokenSink: { event in
            recorder.append(event)
        })

        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_native_mtp_proposal_failed")
        XCTAssertEqual(recorder.events().map(\.token), [6, 7, 8])
        XCTAssertEqual(sink.snapshot().postoutputFailures, 1)
    }

    func testNativeMTPDoesNotExposeTransactionalCandidatesBeforeFinalizeAndAbortsOnVerifyThrow() async throws {
        let finalizeGate = AsyncGate()
        let recorder = TokenEventRecorder()
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["held": 6],
            nativeTargetTopTokens: ["held": [7, 8]],
            nativeFinalizeGate: finalizeGate
        )
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)

        let held = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "held",
                promptTokens: [1],
                maxOutputTokens: 3,
                proposals: [7],
                maximumDepth: 1
            ), tokenSink: { event in
                recorder.append(event)
            })
        }
        try await eventually { await backend.nativeFinalizations().count == 1 }
        XCTAssertEqual(recorder.events().map(\.token), [6])
        await finalizeGate.open()
        let heldResult = try await held.value
        XCTAssertEqual(heldResult.outputTokens, [6, 7, 8])
        XCTAssertEqual(recorder.events().map(\.token), [6, 7, 8])

        let throwingBackend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["throwing": 6],
            nativeTargetTopTokens: ["throwing": [7]],
            nativeVerifyError: BackendFailure()
        )
        let throwingScheduler = try await makeScheduler(maxActiveRows: 1, backend: throwingBackend)
        let failed = try await throwingScheduler.submit(Self.nativeRequest(
            id: "throwing",
            promptTokens: [1],
            maxOutputTokens: 2,
            proposals: [7],
            maximumDepth: 1
        ))
        XCTAssertEqual(failed.terminalStatus, .batchFailed)
        XCTAssertEqual(failed.outputTokens, [])
        let shouldCommit = await throwingBackend.nativeFinalizations().first?.first?.shouldCommit
        XCTAssertEqual(shouldCommit, false)
    }

    func testNativeMTPAbortFinalizationErrorFailsClosedAndIsVisible() async throws {
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["abort-throws": 6],
            nativeTargetTopTokens: ["abort-throws": [7]],
            nativeVerifyError: BackendFailure(),
            nativeFinalizeError: BackendFailure()
        )
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)

        let failed = try await scheduler.submit(Self.nativeRequest(
            id: "abort-throws",
            promptTokens: [1],
            maxOutputTokens: 2,
            proposals: [7],
            maximumDepth: 1
        ))

        XCTAssertEqual(failed.terminalStatus, .batchFailed)
        XCTAssertEqual(failed.errorCode, "continuous_batching_native_mtp_abort_failed")
        XCTAssertEqual(failed.outputTokens, [])
        let finalization = await backend.nativeFinalizations().first?.first
        XCTAssertEqual(finalization?.shouldCommit, false)
        XCTAssertEqual(finalization?.committedInputTokenCount, 0)
    }

    func testNativeMTPBackendWithoutFinalizerFailsClosedForNonemptyRows() async throws {
        let backend = NativeVerifyOnlyBackend(
            targetTopTokens: ["no-finalizer": [7]],
            prefillTokens: ["no-finalizer": 6]
        )
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend)

        let failed = try await scheduler.submit(Self.nativeRequest(
            id: "no-finalizer",
            promptTokens: [1],
            maxOutputTokens: 2,
            proposals: [7],
            maximumDepth: 1
        ))

        XCTAssertEqual(failed.terminalStatus, .requestFailed)
        XCTAssertEqual(failed.errorCode, "continuous_batching_native_mtp_finalize_failed")
        XCTAssertEqual(failed.outputTokens, [])
        let verified = await backend.verifiedRows()
        XCTAssertEqual(verified, [["no-finalizer"]])
    }

    func testNativeMTPCancellationBeforeFinalizeRollsBackTransactionalCandidates() async throws {
        let verifyGate = AsyncGate()
        let recorder = TokenEventRecorder()
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["cancelled": 6],
            nativeTargetTopTokens: ["cancelled": [7]],
            nativeVerifyGate: verifyGate
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend, allocator: allocator)

        let task = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "cancelled",
                promptTokens: [1],
                maxOutputTokens: 2,
                proposals: [7],
                maximumDepth: 1
            ), tokenSink: { event in
                recorder.append(event)
            })
        }
        try await eventually { await backend.nativeVerifyBatches().count == 1 }
        await scheduler.cancel(requestID: "cancelled")
        await verifyGate.open()

        let result = try await task.value
        XCTAssertEqual(result.terminalStatus, .cancelled)
        XCTAssertEqual(result.outputTokens, [])
        XCTAssertEqual(recorder.events().map(\.token), [6])
        let finalization = await backend.nativeFinalizations().first?.first
        XCTAssertEqual(finalization?.committedProposalTokenCount, 0)
        XCTAssertEqual(finalization?.committedInputTokenCount, 0)
        XCTAssertEqual(finalization?.shouldCommit, false)
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytes, 0)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    func testNativeMTPDisableWhileVerifyInFlightAbortsWithoutApplyingNativeOutput() async throws {
        let verifyGate = AsyncGate()
        let recorder = TokenEventRecorder()
        let fence = Self.nativeMTPFence()
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["disabled-inflight": 6],
            nativeTargetTopTokens: ["disabled-inflight": [7, 8]],
            nativeVerifyGate: verifyGate
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(maxActiveRows: 1, backend: backend, allocator: allocator)

        let task = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "disabled-inflight",
                promptTokens: [1],
                maxOutputTokens: 3,
                proposals: [7],
                maximumDepth: 1,
                nativeMTPTupleFence: fence
            ), tokenSink: { event in
                recorder.append(event)
            })
        }
        try await eventually { await backend.nativeVerifyBatches().count == 1 }
        await scheduler.disableNativeMTPTuple(fence)
        await verifyGate.open()

        let result = try await task.value
        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_native_mtp_tuple_disabled_postoutput")
        XCTAssertEqual(recorder.events().map(\.token), [6])
        try await eventually { await backend.nativeFinalizations().count == 1 }
        let finalization = await backend.nativeFinalizations().first?.first
        XCTAssertEqual(finalization?.shouldCommit, false)
        XCTAssertEqual(finalization?.committedProposalTokenCount, 0)
        XCTAssertEqual(finalization?.committedInputTokenCount, 0)
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytes, 0)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    /// A tuple disabled while the backend finalize is awaited lands after the
    /// backend published every committing row. Only the disabled row may fail;
    /// its healthy peer must commit that round, not roll it back and replay it
    /// against already-advanced backend state.
    func testNativeMTPDisableDuringFinalizeFailsOnlyStaleRowAndHealthyPeerCommits() async throws {
        let decodeGate = AsyncGate()
        let finalizeGate = AsyncGate()
        let staleRecorder = TokenEventRecorder()
        let healthyRecorder = TokenEventRecorder()
        let staleFence = Self.nativeMTPFence(admission: String(repeating: "a", count: 64))
        let healthyFence = Self.nativeMTPFence(admission: String(repeating: "b", count: 64))
        let backend = ScriptedBackend(
            scripts: ["blocker": [4, 5]],
            prefillTokens: ["stale": 6, "healthy": 6],
            decodeGate: decodeGate,
            nativeTargetTopTokensByStep: [
                "stale": [[7, 8], [9]],
                "healthy": [[7, 8], [9]],
            ],
            nativeFinalizeGate: finalizeGate
        )
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let scheduler = try await makeScheduler(
            maxActiveRows: 3,
            maxPrefillRowsPerIteration: 2,
            backend: backend,
            allocator: allocator
        )

        let blocker = Task {
            try await scheduler.submit(.init(
                id: "blocker",
                conversationKey: "",
                promptTokens: [0],
                maxOutputTokens: 2
            ))
        }
        try await eventually { await scheduler.metrics().activeDecodeRows == 1 }
        let stale = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "stale",
                promptTokens: [1],
                maxOutputTokens: 4,
                proposals: [7],
                maximumDepth: 1,
                nativeMTPTupleFence: staleFence
            ), tokenSink: { event in
                staleRecorder.append(event)
            })
        }
        let healthy = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "healthy",
                promptTokens: [2],
                maxOutputTokens: 4,
                proposals: [7],
                maximumDepth: 1,
                nativeMTPTupleFence: healthyFence
            ), tokenSink: { event in
                healthyRecorder.append(event)
            })
        }
        try await eventually { await scheduler.metrics().waitingCount == 2 }
        await decodeGate.open()
        _ = try await blocker.value

        try await eventually { await backend.nativeFinalizations().count == 1 }
        let firstRound = await backend.nativeFinalizations().first ?? []
        XCTAssertEqual(Set(firstRound.map(\.requestID)), ["stale", "healthy"])
        XCTAssertTrue(firstRound.allSatisfy(\.shouldCommit))
        await scheduler.disableNativeMTPTuple(staleFence)
        await finalizeGate.open()

        let staleResult = try await stale.value
        let healthyResult = try await healthy.value
        XCTAssertEqual(staleResult.terminalStatus, .requestFailed)
        XCTAssertEqual(staleResult.errorCode, "continuous_batching_native_mtp_tuple_disabled_postoutput")
        XCTAssertEqual(staleRecorder.events().map(\.token), [6])

        // Same tokens an undisturbed native (and ordinary) run produces:
        // round 1 accepts 7 and adds bonus 8; fixture proposals are spent, so round 2
        // verifies at depth zero and commits 9.
        XCTAssertEqual(healthyResult.terminalStatus, .length)
        XCTAssertEqual(healthyResult.outputTokens, [6, 7, 8, 9])
        XCTAssertEqual(healthyRecorder.events().map(\.token), [6, 7, 8, 9])
        let verifiedCurrentTokens = await backend.nativeVerifyCurrentTokens().compactMap { $0["healthy"] }
        XCTAssertEqual(verifiedCurrentTokens, [6, 8])
        let healthyCommits = await backend.nativeFinalizations()
            .flatMap { $0 }
            .filter { $0.requestID == "healthy" && $0.shouldCommit }
        XCTAssertEqual(healthyCommits.map(\.committedInputTokenCount), [2, 1])

        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytes, 0)
        try await eventually { await allocator.freeBlockCount() == 16 }
    }

    private static func configuration(
        descriptor: PagedKVDescriptor = descriptor(),
        tuple: ContinuousBatchingRequestedTuple = tuple(),
        maxActiveRows: Int,
        queueLimit: Int? = nil,
        decodeHeadroomTokens: Int = 2
    ) -> ContinuousBatchSchedulerConfiguration {
        ContinuousBatchSchedulerConfiguration(
            descriptor: descriptor,
            tuple: tuple,
            maxActiveRows: maxActiveRows,
            queueLimit: queueLimit,
            decodeHeadroomTokens: decodeHeadroomTokens,
            maxPrefillRowsPerIteration: 1,
            maxPromptChunkTokens: 2,
            snapshot: ContinuousBatchSchedulerSnapshot(
                modelID: modelID,
                modelSHA256: modelSHA,
                weightsGeneration: 3
            )
        )
    }

    private static func nativeRequest(
        id: String,
        promptTokens: [Int],
        maxOutputTokens: Int,
        stopTokenSequences: [[Int]] = [],
        proposals: [Int],
        maximumDepth: Int,
        completeWindowBytes: Int = 16,
        completeWindowBytesByDepth: [Int]? = nil,
        directive: NativeMTPAdaptationDirective? = nil,
        nativeMTPTupleFence: NativeMTPTupleFence? = nil,
        maximumActiveRows: Int = Int.max,
        adaptationConfig: NativeMTPAdaptationConfig? = nil,
        integrityProbe: Bool = false,
        familyAdapter: String? = nil,
        smallMRoute: MacProviderCLILib.SmallMRoute? = nil,
        reasoningLoopGuard: ReasoningLoopGuard? = nil
    ) -> ContinuousBatchSchedulerRequest {
        let bytesByDepth = completeWindowBytesByDepth
            ?? Array(repeating: completeWindowBytes, count: maximumDepth + 1)
        return ContinuousBatchSchedulerRequest(
            id: id,
            conversationKey: "",
            promptTokens: promptTokens,
            maxOutputTokens: maxOutputTokens,
            stopTokenSequences: stopTokenSequences,
            temperature: 0.0,
            topP: 1.0,
            decodePath: .nativeMTP,
            nativeMTPMaximumProposalDepth: maximumDepth,
            nativeMTPCompleteWindowBytesByDepth: bytesByDepth,
            nativeMTPFamilyAdapter: familyAdapter,
            nativeMTPMaximumActiveRows: maximumActiveRows,
            nativeMTPTupleFence: nativeMTPTupleFence,
            nativeMTPIntegrityProbe: integrityProbe,
            nativeMTPProposalTokens: proposals,
            nativeMTPAdaptationDirective: directive,
            nativeMTPAdaptationConfig: adaptationConfig,
            smallMRoute: smallMRoute,
            reasoningLoopGuard: reasoningLoopGuard
        )
    }

    private static func nativeMTPFence(
        admission: String = String(repeating: "a", count: 64),
        snapshot: String = "snapshot",
        generation: UInt64 = 1
    ) -> NativeMTPTupleFence {
        NativeMTPTupleFence(
            admissionTupleSHA256: admission,
            servedSnapshotID: snapshot,
            targetGeneration: generation
        )
    }

    /// SPEC-038 FR-CB2 (v0.3.36): a fixed MLX memory-limit reading.
    private static func mlxMemoryProbe(
        limitBytes: Int, activeBytes: Int, kvBytesPerToken: Int
    ) -> MLXMemoryAdmissionProbe {
        MLXMemoryAdmissionProbe(identity: "test-mlx-\(limitBytes)-\(activeBytes)-\(kvBytesPerToken)") {
            MLXMemoryAdmissionSample(limitBytes: limitBytes, activeBytes: activeBytes, kvBytesPerToken: kvBytesPerToken)
        }
    }

    // MARK: SPEC-038 FR-CB2 (v0.3.36) MLX memory limit

    func testMLXMemoryLimitDefersRowWhileOtherRowsRun() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["blocker": [4, 5, 7], "big": [6]], decodeGate: decodeGate)
        // Initial footprints are prompt + decode headroom (2): blocker 1 + 2
        // tokens (30 bytes) and big 2 + 1 (30 bytes). 100 active + 30 > 125.
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            mlxMemoryAdmissionProbe: Self.mlxMemoryProbe(limitBytes: 125, activeBytes: 100, kvBytesPerToken: 10),
            backend: backend
        )
        // The first row is admitted on an idle scheduler even above the limit.
        let blocker = Task {
            try await scheduler.submit(.init(id: "blocker", conversationKey: "", promptTokens: [0], maxOutputTokens: 3))
        }
        try await eventually { await scheduler.metrics().activeDecodeRows == 1 }
        let big = Task {
            try await scheduler.submit(.init(id: "big", conversationKey: "", promptTokens: [1, 2], maxOutputTokens: 1))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()
        let blockerResult = try await blocker.value
        let bigResult = try await big.value
        XCTAssertEqual(blockerResult.terminalStatus, .length)
        XCTAssertEqual(bigResult.terminalStatus, .length)
        XCTAssertEqual(bigResult.outputTokens, [6])
        // "big" waited while "blocker" decoded, then joined once it finished;
        // it never prefilled beside it.
        let diagnostics = await scheduler.metrics().diagnostics
        XCTAssertEqual(diagnostics.filter { $0 == .memoryLimitDeferred }.count, 1)
        XCTAssertEqual(diagnostics.filter { $0 == .memoryLimitIdleAdmitted }.count, 2)
        let decodeBatches = await backend.decodeBatches()
        XCTAssertFalse(decodeBatches.contains { $0.count > 1 })
        let prefillOrder = await backend.prefillOrder()
        XCTAssertEqual(prefillOrder, [["blocker"], ["big"]])
    }

    func testMLXMemoryLimitAdmitsRowsThatFitWithoutDiagnostics() async throws {
        let backend = ScriptedBackend(scripts: ["a": [4], "b": [5]])
        // 100 + (1 + 2) x 10 per row, plus the other row still prefilling: <= 200.
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            maxPrefillRowsPerIteration: 2,
            mlxMemoryAdmissionProbe: Self.mlxMemoryProbe(limitBytes: 200, activeBytes: 100, kvBytesPerToken: 10),
            backend: backend
        )
        async let a = scheduler.submit(.init(id: "a", conversationKey: "", promptTokens: [1], maxOutputTokens: 1))
        async let b = scheduler.submit(.init(id: "b", conversationKey: "", promptTokens: [2], maxOutputTokens: 1))
        let results = try await [a, b]
        XCTAssertEqual(results.map(\.terminalStatus), [.length, .length])
        let diagnostics = await scheduler.metrics().diagnostics
        XCTAssertFalse(diagnostics.contains(.memoryLimitDeferred))
        XCTAssertFalse(diagnostics.contains(.memoryLimitIdleAdmitted))
    }

    // SPEC-049-R010: requested bytes are KV bytes per token (in the
    // `event=mlx_memory_limit` line) times the row's tokens, so the on-disk
    // provider log drops them, with the request ID, for a privacy-class row,
    // and drops the pending-prefill sum when a privacy-class row is in it.
    func testMLXMemoryLimitTelemetryOmitsPrivacyRowSizes() {
        for idle in [false, true] {
            let event = "event=batching_memory_limit_\(idle ? "idle_admitted" : "deferred") "
            XCTAssertEqual(
                ContinuousBatchScheduler.memoryLimitTelemetryLine(
                    idle: idle, requestID: "req-a", requestedBytes: 640, activeBytes: 100,
                    pendingPrefillBytes: 32, limitBytes: 700, provenance: .relay
                ),
                event + "request_id=req-a requested_bytes=640 active_bytes=100 pending_prefill_bytes=32 limit_bytes=700\n"
            )
            XCTAssertEqual(
                ContinuousBatchScheduler.memoryLimitTelemetryLine(
                    idle: idle, requestID: "req-a", requestedBytes: 640, activeBytes: 100,
                    pendingPrefillBytes: nil, limitBytes: 700, provenance: .relay
                ),
                event + "request_id=req-a requested_bytes=640 active_bytes=100 limit_bytes=700\n"
            )
            let privacy = ContinuousBatchScheduler.memoryLimitTelemetryLine(
                idle: idle, requestID: "req-p", requestedBytes: 640, activeBytes: 100,
                pendingPrefillBytes: 32, limitBytes: 700, provenance: .privacy
            )
            XCTAssertEqual(privacy, event + "active_bytes=100 limit_bytes=700\n")
            XCTAssertFalse(privacy.contains("requested_bytes"))
            XCTAssertFalse(privacy.contains("pending_prefill_bytes"))
            XCTAssertFalse(privacy.contains("req-p"))
        }
    }

    func testMLXMemoryLimitCapsNativeMTPDepthBeforeProposal() async throws {
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["mlx-depth": 6],
            nativeTargetTopTokens: ["mlx-depth": [7]]
        )
        // Depth 1 (32 bytes) passes 100 + 32 > 120; depth 0 (8 bytes) fits.
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            nativeMTPRoundByteCapacity: 64,
            mlxMemoryAdmissionProbe: Self.mlxMemoryProbe(limitBytes: 120, activeBytes: 100, kvBytesPerToken: 0),
            backend: backend
        )
        let result = try await scheduler.submit(Self.nativeRequest(
            id: "mlx-depth",
            promptTokens: [1],
            maxOutputTokens: 3,
            stopTokenSequences: [[7]],
            proposals: [7],
            maximumDepth: 1,
            completeWindowBytesByDepth: [8, 32]
        ))
        XCTAssertEqual(result.terminalStatus, .stop)
        let proposalDepths = await backend.nativeProposalBatches().flatMap { $0.map(\.maximumProposalDepth) }
        XCTAssertEqual(proposalDepths, [0])
        let reservedRoundBytes = await scheduler.nativeMTPReservedRoundBytesSnapshot()
        XCTAssertEqual(reservedRoundBytes, 0)
    }

    func testMLXMemoryLimitRefusesNativeMTPRoundThatCannotFitAtDepthZero() async throws {
        let backend = ScriptedBackend(
            scripts: [:],
            prefillTokens: ["mlx-full": 6],
            nativeTargetTopTokens: ["mlx-full": [7]]
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1,
            nativeMTPRoundByteCapacity: 64,
            mlxMemoryAdmissionProbe: Self.mlxMemoryProbe(limitBytes: 105, activeBytes: 100, kvBytesPerToken: 0),
            backend: backend
        )
        let result = try await scheduler.submit(Self.nativeRequest(
            id: "mlx-full",
            promptTokens: [1],
            maxOutputTokens: 3,
            proposals: [7],
            maximumDepth: 1,
            completeWindowBytesByDepth: [8, 32]
        ))
        XCTAssertEqual(result.terminalStatus, .requestFailed)
        XCTAssertEqual(result.errorCode, "continuous_batching_native_mtp_round_memory_exhausted")
        let proposalBatches = await backend.nativeProposalBatches()
        XCTAssertEqual(proposalBatches, [])
    }

    private static func nativeMTPMemoryProbe(
        availableBytes: Int,
        physicalBytes: Int
    ) -> NativeMTPRoundSystemMemoryProbe {
        NativeMTPRoundSystemMemoryProbe(
            identity: "test-\(availableBytes)-\(physicalBytes)",
            sampleProvider: {
                NativeMTPRoundSystemMemorySample(
                    availableBytes: availableBytes,
                    physicalBytes: physicalBytes
                )
            }
        )
    }

    /// SPEC-038-R011 (v0.3.15): buyer rows never exceed the served slot
    /// count (the self-check's verified grant); self-check rows may use every
    /// scheduler row, and a buyer never batches beside self-check rows.
    func testBuyerRowLimitCapsBatchDepthBelowSchedulerRows() async throws {
        let backend = ScriptedBackend(scripts: ["b1": [1, 2, 3], "b2": [4, 5, 6], "b3": [7, 8, 9]])
        let scheduler = try await makeScheduler(maxActiveRows: 3, maxPrefillRowsPerIteration: 3, backend: backend)
        await scheduler.setBuyerRowLimit(1)
        async let r1 = scheduler.submit(.init(id: "b1", conversationKey: "", promptTokens: [1], maxOutputTokens: 3))
        async let r2 = scheduler.submit(.init(id: "b2", conversationKey: "", promptTokens: [2], maxOutputTokens: 3))
        async let r3 = scheduler.submit(.init(id: "b3", conversationKey: "", promptTokens: [3], maxOutputTokens: 3))
        let results = try await [r1, r2, r3]
        XCTAssertEqual(results.map(\.terminalStatus), [.length, .length, .length])
        let depth = await scheduler.metrics().maxObservedBatchDepth
        XCTAssertEqual(depth, 1)
        let limit = await scheduler.buyerRowLimitForTest()
        XCTAssertEqual(limit, 1)
    }

    func testSelfCheckRowsUseEverySchedulerRow() async throws {
        // The first probe is held in decode until the other two are queued, so
        // all three share a batch whatever order the tasks start in.
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(scripts: ["p1": [1, 2, 3], "p2": [4, 5, 6], "p3": [7, 8, 9]], decodeGate: decodeGate)
        let scheduler = try await makeScheduler(maxActiveRows: 3, maxPrefillRowsPerIteration: 3, backend: backend)
        await scheduler.setBuyerRowLimit(1)
        let r1 = Task { try await scheduler.submit(.init(id: "p1", conversationKey: "", promptTokens: [1], maxOutputTokens: 3, selfCheckProbe: true)) }
        try await eventually { await backend.decodeCallCount() == 1 }
        let r2 = Task { try await scheduler.submit(.init(id: "p2", conversationKey: "", promptTokens: [2], maxOutputTokens: 3, selfCheckProbe: true)) }
        let r3 = Task { try await scheduler.submit(.init(id: "p3", conversationKey: "", promptTokens: [3], maxOutputTokens: 3, selfCheckProbe: true)) }
        try await eventually { await scheduler.metrics().waitingCount == 2 }
        await decodeGate.open()
        let results = [try await r1.value, try await r2.value, try await r3.value]
        XCTAssertEqual(results.map(\.outputTokens), [[1, 2, 3], [4, 5, 6], [7, 8, 9]])
        let depth = await scheduler.metrics().maxObservedBatchDepth
        XCTAssertEqual(depth, 3)
    }

    /// SPEC-001-R011 on the real scheduler: a local row counts against the
    /// served-slot row limit, so a buyer that preempts it queues only until
    /// the row is cancelled through the same `shouldCancel` unwinding
    /// `ModelRuntime.withDrainAndClientCancellation` uses, then runs.
    func testBuyerPreemptsLocalRowAndTakesItsSlot() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(scripts: [
            "local": [1, 2, 3, 4, 5, 6, 7, 8],
            "buyer": [8, 9],
        ], decodeGate: decodeGate)
        let scheduler = try await makeScheduler(maxActiveRows: 2, backend: backend)
        await scheduler.setBuyerRowLimit(1)
        let status = ProviderStatus(
            modelID: "fixture-model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: nil, maxConcurrencyOverride: 1)
        )
        let lease = LocalPreemptionLease()
        guard case .admitted = await status.beginLocalRequest(lease) else { return XCTFail("local not admitted") }

        let local = Task { () -> ContinuousBatchSchedulerResult in
            try await withThrowingTaskGroup(of: ContinuousBatchSchedulerResult.self) { group in
                group.addTask {
                    try await scheduler.submit(.init(id: "local", conversationKey: "", promptTokens: [1], maxOutputTokens: 8))
                }
                group.addTask {
                    while !lease.isPreempted { try await Task.sleep(nanoseconds: 10_000_000) }
                    throw CancellationError()
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
        }
        try await eventually { await backend.decodeCallCount() >= 1 }

        _ = await status.beginRequest()
        XCTAssertTrue(lease.isPreempted)
        let buyer = Task {
            try await scheduler.submit(.init(id: "buyer", conversationKey: "", promptTokens: [2], maxOutputTokens: 2))
        }
        // The local row still holds the only buyer-countable row.
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        do {
            let localResult = try await local.value
            XCTAssertEqual(localResult.terminalStatus, .cancelled)
        } catch is CancellationError {}
        let buyerResult = try await buyer.value
        XCTAssertEqual(buyerResult.outputTokens, [8, 9])
        XCTAssertEqual(buyerResult.terminalStatus, .length)
    }

    /// SPEC-001-R011 (issue #2646): a local row that is decoding waits while a
    /// buyer runs native MTP, then continues with nothing lost or repeated.
    func testLocalRowWaitsForANativeMTPBuyerAndContinues() async throws {
        let decodeGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["local": [1, 2, 3, 4, 5, 6, 7, 8], "buyer": Array(100..<120)],
            prefillTokens: ["buyer": 99],
            decodeGate: decodeGate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2, tokenDeliveryBufferLimit: 64, backend: backend
        )
        let lease = LocalPreemptionLease()
        let recorder = TokenEventRecorder()
        let local = Task {
            try await scheduler.submit(.init(
                id: "local", conversationKey: "", promptTokens: [1], maxOutputTokens: 8, localLease: lease
            ), tokenSink: { recorder.append($0) })
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        let buyer = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "buyer", promptTokens: [10], maxOutputTokens: 8,
                proposals: [], maximumDepth: 1, maximumActiveRows: 1
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()

        let buyerResult = try await buyer.value
        let localResult = try await local.value
        XCTAssertEqual(buyerResult.outputTokens.count, 8)
        XCTAssertEqual(buyerResult.terminalStatus, .length)
        XCTAssertEqual(localResult.outputTokens, [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(localResult.terminalStatus, .length)
        XCTAssertEqual(recorder.events().map(\.token), [1, 2, 3, 4, 5, 6, 7, 8], "each token is delivered once")
        XCTAssertFalse(lease.isPreempted)
        XCTAssertFalse(lease.isWaitingForBuyer)
        try await assertBuyerRanNativeAlone(backend)
    }

    /// The same for a local request that arrives while the buyer is running.
    func testLocalRequestArrivingBesideANativeMTPBuyerWaitsForIt() async throws {
        let verifyGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["local": [1, 2, 3], "buyer": Array(100..<120)],
            prefillTokens: ["buyer": 99],
            nativeVerifyGate: verifyGate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2, tokenDeliveryBufferLimit: 64, backend: backend
        )
        let buyer = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "buyer", promptTokens: [10], maxOutputTokens: 8,
                proposals: [], maximumDepth: 1, maximumActiveRows: 1
            ))
        }
        try await eventually { await backend.nativeVerifyBatches().count == 1 }
        let lease = LocalPreemptionLease()
        let local = Task {
            try await scheduler.submit(.init(
                id: "local", conversationKey: "", promptTokens: [1], maxOutputTokens: 3, localLease: lease
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await verifyGate.open()

        _ = try await buyer.value
        let localResult = try await local.value
        XCTAssertEqual(localResult.outputTokens, [1, 2, 3])
        XCTAssertFalse(lease.isPreempted)
        try await assertBuyerRanNativeAlone(backend)
    }

    /// A buyer ends a running local decode window at its next step, and the
    /// tokens that window produced are kept.
    func testNativeMTPBuyerDoesNotWaitForAFullLocalDecodeWindow() async throws {
        let script = Array(10..<22)
        let (result, tokens) = try await runLocalWindowEndedByABuyer(script: script, stopTokenSequences: [])
        XCTAssertEqual(result.terminalStatus, .length)
        XCTAssertEqual(result.outputTokens, script)
        XCTAssertEqual(tokens, script, "each token is delivered once")
    }

    /// A reply that stops inside the shortened window ends normally, but its
    /// KV is incomplete and is not kept for the next turn.
    func testLocalReplyThatStopsInAWindowEndedByABuyerKeepsNoCache() async throws {
        let (result, tokens) = try await runLocalWindowEndedByABuyer(
            script: Array(10..<22), stopTokenSequences: [[12]]
        )
        XCTAssertEqual(result.terminalStatus, .stop)
        XCTAssertEqual(tokens, result.outputTokens)
        XCTAssertNil(result.retainedCache)
    }

    private func runLocalWindowEndedByABuyer(
        script: [Int], stopTokenSequences: [[Int]]
    ) async throws -> (ContinuousBatchSchedulerResult, [Int]) {
        let gate = AsyncGate()
        let recorder = TokenEventRecorder()
        let backend = StreamingWindowBackend(
            scripts: ["local": script, "buyer": Array(100..<120)], gateAfterStep: 0, gate: gate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 2,
            tokenDeliveryBufferLimit: 64,
            maxDecodeLockstepWindow: 8,
            backend: backend,
            contiguousCacheBridge: HeadlessRetainedCacheBridge()
        )
        let local = Task {
            try await scheduler.submit(.init(
                id: "local", conversationKey: "chat", promptTokens: [1], maxOutputTokens: script.count,
                stopTokenSequences: stopTokenSequences, localLease: LocalPreemptionLease()
            ), tokenSink: { recorder.append($0) })
        }
        try await eventually { await backend.blockedAtGate() }
        let buyer = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "buyer", promptTokens: [10], maxOutputTokens: 4,
                proposals: [], maximumDepth: 1, maximumActiveRows: 1
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await gate.open()
        let buyerResult = try await buyer.value
        XCTAssertEqual(buyerResult.terminalStatus, .length)
        let result = try await local.value
        // The first step was already past its check when the buyer arrived.
        let steps = await backend.stepsRunPerWindow()
        XCTAssertEqual(steps.first, 2, "8 steps were planned")
        return (result, recorder.events().map(\.token))
    }

    private struct ParkedLocal {
        let scheduler: ContinuousBatchScheduler
        let backend: ScriptedBackend
        let verifyGate: AsyncGate
        let local: Task<ContinuousBatchSchedulerResult, any Error>
        let buyer: Task<ContinuousBatchSchedulerResult, any Error>
    }

    /// One slot: a decoding local row is parked, and the native-MTP buyer that
    /// took its place is held in its first verify call.
    private func makeParkedLocal() async throws -> ParkedLocal {
        let decodeGate = AsyncGate()
        let verifyGate = AsyncGate()
        let backend = ScriptedBackend(
            scripts: ["local": [1, 2, 3, 4, 5, 6, 7, 8], "buyer": Array(100..<120), "next": [50, 51]],
            prefillTokens: ["buyer": 99],
            decodeGate: decodeGate,
            nativeVerifyGate: verifyGate
        )
        let scheduler = try await makeScheduler(maxActiveRows: 1, tokenDeliveryBufferLimit: 64, backend: backend)
        let local = Task {
            try await scheduler.submit(.init(
                id: "local", conversationKey: "", promptTokens: [1], maxOutputTokens: 8,
                localLease: LocalPreemptionLease()
            ))
        }
        try await eventually { await backend.decodeCallCount() == 1 }
        let buyer = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "buyer", promptTokens: [10], maxOutputTokens: 8,
                proposals: [], maximumDepth: 1, maximumActiveRows: 1
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        await decodeGate.open()
        try await eventually { await backend.nativeVerifyBatches().count == 1 }
        return ParkedLocal(scheduler: scheduler, backend: backend, verifyGate: verifyGate, local: local, buyer: buyer)
    }

    func testParkedLocalRowIsNotCountedAsARunningRow() async throws {
        let fixture = try await makeParkedLocal()
        let metrics = await fixture.scheduler.metrics()
        XCTAssertEqual(metrics.activeDecodeRows + metrics.activePromptRows, 1)
        XCTAssertEqual(metrics.slotsFree, 0)
        await fixture.verifyGate.open()
        _ = try await fixture.buyer.value
        _ = try await fixture.local.value
    }

    func testParkedLocalRowCanBeCancelled() async throws {
        let fixture = try await makeParkedLocal()
        await fixture.scheduler.cancel(requestID: "local")
        await fixture.verifyGate.open()
        let localResult = try await fixture.local.value
        let buyerResult = try await fixture.buyer.value
        XCTAssertEqual(localResult.terminalStatus, .cancelled)
        XCTAssertEqual(buyerResult.terminalStatus, .length)
        XCTAssertEqual(buyerResult.outputTokens.count, 8)
    }

    func testDrainFinishesAParkedLocalRow() async throws {
        let fixture = try await makeParkedLocal()
        let drain = Task { try await fixture.scheduler.drain() }
        try await eventually { await fixture.scheduler.metrics().diagnostics.contains(.drained) }
        await fixture.verifyGate.open()
        let buyerResult = try await fixture.buyer.value
        let localResult = try await fixture.local.value
        let permit = try await drain.value
        let permitIsValid = await fixture.scheduler.validatesQuiescentDrainPermit(permit)
        XCTAssertEqual(buyerResult.terminalStatus, .length)
        XCTAssertEqual(localResult.outputTokens, [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertTrue(permitIsValid)
    }

    func testBuyerQueuedWhenALocalRowCouldResumeGoesFirst() async throws {
        let fixture = try await makeParkedLocal()
        let next = Task {
            try await fixture.scheduler.submit(.init(
                id: "next", conversationKey: "", promptTokens: [2], maxOutputTokens: 2
            ))
        }
        try await eventually { await fixture.scheduler.metrics().waitingCount == 1 }
        await fixture.verifyGate.open()
        _ = try await fixture.buyer.value
        let nextResult = try await next.value
        let localResult = try await fixture.local.value
        XCTAssertEqual(nextResult.outputTokens, [50, 51])
        XCTAssertEqual(localResult.outputTokens, [1, 2, 3, 4, 5, 6, 7, 8])
        let events = await fixture.backend.events()
        let firstBuyer = try XCTUnwrap(events.firstIndex { $0.contains("buyer") })
        let lastNext = try XCTUnwrap(events.lastIndex { $0.contains("next") })
        XCTAssertFalse(events[firstBuyer...lastNext].contains { $0.contains("local") }, "\(events)")
    }

    /// A local follow-up that waits gives its retained blocks back, then runs
    /// cold, and takes no place in the buyers' queue.
    func testWaitingLocalRequestHoldsNoBlocksAndNoQueuePlace() async throws {
        let verifyGate = AsyncGate()
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let backend = ScriptedBackend(
            scripts: ["local": [5], "buyer": Array(100..<120), "next": [50]],
            prefillTokens: ["buyer": 99],
            nativeVerifyGate: verifyGate
        )
        let scheduler = try await makeScheduler(
            maxActiveRows: 1, queueLimit: 1, tokenDeliveryBufferLimit: 64, backend: backend, allocator: allocator
        )
        let buyer = Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "buyer", promptTokens: [10], maxOutputTokens: 8,
                proposals: [], maximumDepth: 1, maximumActiveRows: 1
            ))
        }
        try await eventually { await backend.nativeVerifyBatches().count == 1 }
        let retained = try await makeRetainedSequence(allocator: allocator)
        let local = Task {
            try await scheduler.submit(.init(
                id: "local", conversationKey: "conversation-1", promptTokens: Array(0..<8), maxOutputTokens: 1,
                cachedPromptTokens: 6, retainedPagedKVSequence: retained, localLease: LocalPreemptionLease()
            ))
        }
        try await eventually { await scheduler.metrics().waitingCount == 1 }
        let next = Task {
            try await scheduler.submit(.init(id: "next", conversationKey: "", promptTokens: [2], maxOutputTokens: 1))
        }
        try await eventually { await scheduler.metrics().waitingCount == 2 }
        await verifyGate.open()

        _ = try await buyer.value
        let nextResult = try await next.value
        let localResult = try await local.value
        XCTAssertEqual(nextResult.terminalStatus, .length)
        // This scheduler has no cache bridge, so only a cold run can succeed.
        XCTAssertEqual(localResult.terminalStatus, .length)
        XCTAssertEqual(localResult.cachedPromptTokens, 0)
        try await assertRetainedDiscarded(retained, allocator: allocator, expectedFreeBlockCount: 16)
    }

    private func assertBuyerRanNativeAlone(_ backend: ScriptedBackend) async throws {
        let events = await backend.events()
        let first = try XCTUnwrap(events.firstIndex { $0.contains("buyer") })
        let last = try XCTUnwrap(events.lastIndex { $0.contains("buyer") })
        XCTAssertFalse(events[first...last].contains { $0.contains("local") }, "\(events)")
        let depths = await backend.nativeProposalBatches().flatMap { $0.map(\.maximumProposalDepth) }
        XCTAssertFalse(depths.isEmpty)
        XCTAssertTrue(depths.dropLast().allSatisfy { $0 == 1 }, "\(depths)")
    }

    private func makeScheduler(
        descriptor: PagedKVDescriptor = descriptor(),
        tuple: ContinuousBatchingRequestedTuple = tuple(),
        moePromotionEvidenceAvailable: Bool = false,
        maxActiveRows: Int,
        queueLimit: Int? = nil,
        decodeHeadroomTokens: Int = 2,
        maxPromptChunkTokens: Int = 2,
        tokenDeliveryTimeoutNanoseconds: UInt64 = 5_000_000_000,
        queueWaitTimeoutNanoseconds: UInt64 = ContinuousBatchSchedulerConfiguration
            .defaultQueueWaitTimeoutNanoseconds,
        tokenDeliveryBufferLimit: Int = 16,
        maxDecodeLockstepWindow: Int = 1,
        maxDecodeStepsWhilePrefilling: Int = 1,
        maxDecodeRowsPerForward: Int = Int.max,
        maxPrefillRowsPerIteration: Int = 1,
        maxPrefillTokensPerIteration: Int? = nil,
        allowsRaggedPrefillOffsets: Bool = false,
        nativeMTPPromptRowsJoinRaggedPrefill: Bool = false,
        nativeMTPDrafterPromptWindow: Int? = nil,
        serialPrefillStride: Bool = false,
        serialPrefillReservesLastToken: Bool = false,
        prefillGrouping: ContinuousBatchPrefillGroupingRule = .unconstrained,
        nativeMTPRoundByteCapacity: Int? = nil,
        nativeMTPStatusSink: NativeMTPStatusSink? = nil,
        nativeMTPRoundSystemMemoryProbe: NativeMTPRoundSystemMemoryProbe = .init(
            identity: "test-default",
            sampleProvider: {
                NativeMTPRoundSystemMemorySample(
                    availableBytes: 1_000_000_000,
                    physicalBytes: 1_000_000_000
                )
            }
        ),
        mlxMemoryAdmissionProbe: MLXMemoryAdmissionProbe = .init(identity: "test-no-limit") { nil },
        backend: any ContinuousBatchSchedulerBackend,
        allocator: PagedKVBlockAllocator? = nil,
        contiguousCacheBridge: (any ContinuousBatchRetainedCacheBridge)? = nil,
        replayAuthority: any ContinuousBatchSchedulerReplayAuthority = TestReplayAuthority()
    ) async throws -> ContinuousBatchScheduler {
        let allocator = try allocator ?? PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let config = ContinuousBatchSchedulerConfiguration(
            descriptor: descriptor,
            tuple: tuple,
            moePromotionEvidenceAvailable: moePromotionEvidenceAvailable,
            maxActiveRows: maxActiveRows,
            queueLimit: queueLimit,
            decodeHeadroomTokens: decodeHeadroomTokens,
            maxPrefillRowsPerIteration: maxPrefillRowsPerIteration,
            prefillGrouping: prefillGrouping,
            maxPrefillTokensPerIteration: maxPrefillTokensPerIteration,
            maxPromptChunkTokens: maxPromptChunkTokens,
            serialPrefillStride: serialPrefillStride,
            serialPrefillReservesLastToken: serialPrefillReservesLastToken,
            allowsRaggedPrefillOffsets: allowsRaggedPrefillOffsets,
            nativeMTPPromptRowsJoinRaggedPrefill: nativeMTPPromptRowsJoinRaggedPrefill,
            nativeMTPDrafterPromptWindow: nativeMTPDrafterPromptWindow,
            tokenDeliveryBufferLimit: tokenDeliveryBufferLimit,
            tokenDeliveryTimeoutNanoseconds: tokenDeliveryTimeoutNanoseconds,
            queueWaitTimeoutNanoseconds: queueWaitTimeoutNanoseconds,
            snapshot: ContinuousBatchSchedulerSnapshot(
                modelID: Self.modelID,
                modelSHA256: Self.modelSHA,
                weightsGeneration: 3
            ),
            maxDecodeLockstepWindow: maxDecodeLockstepWindow,
            maxDecodeStepsWhilePrefilling: maxDecodeStepsWhilePrefilling,
            maxDecodeRowsPerForward: maxDecodeRowsPerForward,
            nativeMTPRoundByteCapacity: nativeMTPRoundByteCapacity,
            nativeMTPRoundSystemMemoryProbe: nativeMTPRoundSystemMemoryProbe,
            nativeMTPStatusSink: nativeMTPStatusSink,
            mlxMemoryAdmissionProbe: mlxMemoryAdmissionProbe
        )
        return ContinuousBatchScheduler(
            configuration: config,
            allocator: allocator,
            backend: backend,
            replayAuthority: replayAuthority,
            contiguousCacheBridge: contiguousCacheBridge
        )
    }

    private func makeRetainedSequence(
        allocator: PagedKVBlockAllocator,
        conversationKey: String = "conversation-1",
        initialCapacityTokens: Int = 8,
        maxLogicalTokens: Int = 8,
        initialTokens: Int = 6
    ) async throws -> PagedKVRetainedSequence {
        let handle = try await allocator.allocate(
            conversationKey: conversationKey,
            initialCapacityTokens: initialCapacityTokens,
            maxLogicalTokens: maxLogicalTokens,
            initialTokens: initialTokens
        )
        return try await allocator.retain(handle)
    }

    private func assertRetainedDiscarded(
        _ retained: PagedKVRetainedSequence,
        allocator: PagedKVBlockAllocator,
        expectedFreeBlockCount: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await eventually(file: file, line: line) {
            await allocator.freeBlockCount() == expectedFreeBlockCount
        }
        do {
            _ = try await allocator.reattach(retained, conversationKey: retained.conversationKey)
            XCTFail("retained sequence should have been discarded", file: file, line: line)
        } catch PagedKVAllocatorError.unknownHandle {
        } catch {
            XCTFail("unexpected retained sequence error: \(error)", file: file, line: line)
        }
    }

    private func makeRetainedSchedulerFixture(
        cachedTokens: Int,
        promptCount: Int,
        retainedTokenCount: Int? = nil,
        scripts: [String: [Int]] = ["sticky-hit": [777]],
        tokenDeliveryTimeoutNanoseconds: UInt64 = 5_000_000_000
    ) async throws -> (
        scheduler: ContinuousBatchScheduler,
        backend: ScriptedBackend,
        retained: PagedKVRetainedSequence,
        pagedCache: PagedKVCache,
        allocator: PagedKVBlockAllocator
    ) {
        let tests = Bundle(for: Self.self)
        guard PagedKVMetallibGate.defaultMetallibExists()
            || PagedKVMetallibGate.defaultMetallibExists(bundleURL: tests.resourceURL, executableURL: tests.executableURL)
        else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }
        let descriptor = Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 32)
        let retainedTokenCount = retainedTokenCount ?? cachedTokens
        let bridge = PagedKVRuntimeContiguousCacheBridge()
        let allocator = try PagedKVBlockAllocator(
            blockSizeTokens: descriptor.blockSizeTokens,
            maxPhysicalBlocks: descriptor.maxPhysicalBlocks,
            physicalBlockOrder: [2, 5, 1, 0, 4, 3, 6, 7] + Array(8..<32),
            contiguousCacheBridge: bridge
        )
        let handle = try await allocator.allocate(
            conversationKey: "conversation-1",
            initialCapacityTokens: max(promptCount, retainedTokenCount),
            maxLogicalTokens: max(promptCount, retainedTokenCount) + 8,
            initialTokens: retainedTokenCount
        )
        let binding = try await allocator.binding(for: handle)
        let keyBytes = Self.fp16Bytes((1...UInt16(retainedTokenCount)).map { $0 })
        let valueBytes = Self.fp16Bytes((1...UInt16(retainedTokenCount)).map { $0 + 100 })
        let paged = PagedKVCache(descriptor: descriptor, binding: binding)
        paged.state = [
            MLXArray(keyBytes, [1, 1, retainedTokenCount, 1], dtype: .float16),
            MLXArray(valueBytes, [1, 1, retainedTokenCount, 1], dtype: .float16),
        ]
        try bridge.record(caches: [paged], binding: binding)
        let retained = try await allocator.retain(handle)
        let backend = ScriptedBackend(
            scripts: scripts,
            terminalCommitBridge: bridge,
            terminalCommitCaches: [paged]
        )
        let scheduler = try await makeScheduler(
            descriptor: descriptor,
            tuple: Self.tuple(),
            maxActiveRows: 1,
            tokenDeliveryTimeoutNanoseconds: tokenDeliveryTimeoutNanoseconds,
            backend: backend,
            allocator: allocator,
            contiguousCacheBridge: bridge
        )
        return (scheduler, backend, retained, paged, allocator)
    }

    private static func fp16Bytes(_ values: [UInt16]) -> Data {
        var data = Data()
        data.reserveCapacity(values.count * 2)
        for value in values {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { bytes in
                data.append(contentsOf: bytes)
            }
        }
        return data
    }
}

private final class TestReplayAuthority: ContinuousBatchSchedulerReplayAuthority, @unchecked Sendable {
    private let lock = NSLock()
    private var fingerprints: [String: Data] = [:]

    func claim(_ key: ContinuousBatchSchedulerReplayKey) throws -> ContinuousBatchSchedulerReplayClaim {
        lock.lock()
        defer { lock.unlock() }
        if let existing = fingerprints[key.requestID] {
            return existing == key.fingerprintSHA256 ? .duplicateSameRequest : .duplicateMismatchedRequest
        }
        fingerprints[key.requestID] = key.fingerprintSHA256
        return .claimed
    }

    func release(_ key: ContinuousBatchSchedulerReplayKey) {
        lock.lock()
        defer { lock.unlock() }
        guard fingerprints[key.requestID] == key.fingerprintSHA256 else { return }
        fingerprints.removeValue(forKey: key.requestID)
        releasedIDs.append(key.requestID)
    }

    /// Release log, so a test can distinguish "claim dropped" from "claim
    /// never taken".
    private(set) var releasedIDs: [String] = []

    func released() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return releasedIDs
    }
}

private final class TokenEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ContinuousBatchSchedulerTokenEvent] = []

    func append(_ event: ContinuousBatchSchedulerTokenEvent) {
        lock.lock()
        stored.append(event)
        lock.unlock()
    }

    func events() -> [ContinuousBatchSchedulerTokenEvent] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private actor CompletionFlag {
    private(set) var isComplete = false

    func markComplete() {
        isComplete = true
    }
}

/// This test's retained terminal owner reaches the allocator bridge after
/// delivery returns its failure. Holding native discard reproduces the residency
/// overlap without loading a model or adding a scheduler-only test hook.
private final class BlockingRetirementDiscardBridge: PagedKVContiguousCacheBridge, @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = false
    private var released = false

    var hasEntered: Bool {
        condition.lock()
        defer { condition.unlock() }
        return entered
    }

    func materializeContiguousByteCache(
        handle: PagedKVBlockTableHandle, table: PagedKVBlockTable
    ) throws -> PagedKVMaterializedByteCache {
        throw BackendFailure()
    }

    func discardContiguousCache(handle: PagedKVBlockTableHandle) {
        condition.lock()
        defer { condition.unlock() }
        entered = true
        let deadline = Date().addingTimeInterval(5)
        while !released {
            if !condition.wait(until: deadline) { break }
        }
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

private actor SecondDecodeGateBackend: ContinuousBatchSchedulerBackend {
    private let secondDecodeGate: AsyncGate
    private var decodeCalls = 0

    init(secondDecodeGate: AsyncGate) {
        self.secondDecodeGate = secondDecodeGate
    }

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        rows.map {
            ContinuousBatchPrefillOutput(
                requestID: $0.requestID,
                sampledToken: $0.sampleFirstToken ? 7 : nil
            )
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        decodeCalls += 1
        if decodeCalls == 1 {
            await secondDecodeGate.wait()
        }
        return rows.map {
            .output(ContinuousBatchDecodeOutput(
                requestID: $0.requestID,
                token: 8
            ))
        }
    }

    func cancelInFlight() async {}
    func decodeCallCount() -> Int { decodeCalls }
}

/// Yields two scripted decode steps from inside the long row's prefill.
/// The running row's script is indexed by generated-token count, the same
/// cursor the real backend advances across pauses.
private final class PrefillPauseFinishLog: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []

    func append(_ id: String) {
        lock.lock()
        ids.append(id)
        lock.unlock()
    }

    func contains(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return ids.contains(id)
    }
}

private actor PrefillPauseBackend: ContinuousBatchSchedulerBackend {
    private let scripts: [String: [Int]]
    private let pauseGate: AsyncGate?
    private let failingRequestIDs: Set<String>
    private let finishLog: PrefillPauseFinishLog?
    private var armed: [ContinuousBatchPrefillPauseRow] = []
    private var sink: (@Sendable ([ContinuousBatchPrefillPauseStep]) -> Void)?
    private var pauseCalls = 0
    private var armedIDs: [[String]] = []
    private var armedTiles: [PrefillPauseTile] = []
    private var prefillLog: [(id: String, tokens: Int)] = []
    private var prefillRouteLog: [String: MacProviderCLILib.SmallMRoute?] = [:]

    init(
        scripts: [String: [Int]],
        pauseGate: AsyncGate? = nil,
        failingRequestIDs: Set<String> = [],
        finishLog: PrefillPauseFinishLog? = nil
    ) {
        self.scripts = scripts
        self.pauseGate = pauseGate
        self.failingRequestIDs = failingRequestIDs
        self.finishLog = finishLog
    }

    nonisolated func finish(requestID: String) {
        finishLog?.append(requestID)
    }

    func armPrefillDecodePause(
        _ rows: [ContinuousBatchPrefillPauseRow],
        sink: @escaping @Sendable ([ContinuousBatchPrefillPauseStep]) -> Void
    ) async {
        armed = rows
        self.sink = rows.isEmpty ? nil : sink
    }

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        prefillLog.append(contentsOf: rows.map { ($0.requestID, $0.promptTokens.count) })
        for row in rows { prefillRouteLog[row.requestID] = SmallMRouteScope.current }
        if let sink, !armed.isEmpty {
            armedIDs.append(armed.map(\.input.requestID))
            armedTiles.append(contentsOf: armed.map {
                PrefillPauseTile(requestID: $0.input.requestID, start: $0.input.generatedTokens.count, steps: $0.stepsLeft)
            })
            var current = armed
            for _ in 0..<2 {
                let steps = current.map { row -> ContinuousBatchPrefillPauseStep in
                    if failingRequestIDs.contains(row.input.requestID) {
                        return ContinuousBatchPrefillPauseStep(
                            requestID: row.input.requestID, token: 0,
                            failureCode: "continuous_batching_row_sampling_failed")
                    }
                    let script = scripts[row.input.requestID] ?? [0]
                    let token = script[min(row.input.generatedTokens.count, script.count - 1)]
                    return ContinuousBatchPrefillPauseStep(requestID: row.input.requestID, token: token)
                }
                pauseCalls += 1
                sink(steps)
                if pauseCalls == 1, let pauseGate {
                    await pauseGate.wait()
                }
                current = current.compactMap { row -> ContinuousBatchPrefillPauseRow? in
                    if failingRequestIDs.contains(row.input.requestID) { return nil }
                    guard row.stepsLeft > 1 else { return nil }
                    let script = scripts[row.input.requestID] ?? [0]
                    let token = script[min(row.input.generatedTokens.count, script.count - 1)]
                    return ContinuousBatchPrefillPauseRow(
                        input: row.input.advanced(token: token), stepsLeft: row.stepsLeft - 1)
                }
                if current.isEmpty { break }
            }
        }
        return rows.map { row in
            ContinuousBatchPrefillOutput(
                requestID: row.requestID,
                sampledToken: row.sampleFirstToken ? (scripts[row.requestID]?.first ?? 0) : nil
            )
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        rows.map { row in
            let script = scripts[row.requestID] ?? [0]
            let token = script[min(row.generatedTokens.count, script.count - 1)]
            return .output(ContinuousBatchDecodeOutput(requestID: row.requestID, token: token))
        }
    }

    func cancelInFlight() async {}

    func pauseCallCount() -> Int { pauseCalls }
    func armedRequestIDs() -> [[String]] { armedIDs }
    func armedPauseTiles() -> [PrefillPauseTile] { armedTiles }
    func prefillRoute(id: String) -> MacProviderCLILib.SmallMRoute?? { prefillRouteLog[id] }
    func prefillChunks(id: String) -> [Int] { prefillLog.filter { $0.id == id }.map(\.tokens) }
}

/// A manual uptime clock: `advance` moves it and wakes sleepers that are due;
/// `sleep` suspends until the clock is advanced past its wake time.
private final class ManualUptimeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 1_000_000_000
    private var sleepers: [(wake: UInt64, continuation: CheckedContinuation<Void, Never>)] = []
    private var sleepCalls = 0

    func now() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return time
    }

    func advance(by nanoseconds: UInt64) {
        lock.lock()
        time += nanoseconds
        let now = time
        let due = sleepers.filter { $0.wake <= now }.map(\.continuation)
        sleepers.removeAll { $0.wake <= now }
        lock.unlock()
        due.forEach { $0.resume() }
    }

    func sleep(_ nanoseconds: UInt64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            sleepCalls += 1
            sleepers.append((wake: time + max(1, nanoseconds), continuation: continuation))
            lock.unlock()
        }
    }

    var sleeperCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sleepers.count
    }

    var sleepCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sleepCalls
    }

    var schedulerClock: ContinuousBatchSchedulerClock {
        ContinuousBatchSchedulerClock(now: { [self] in self.now() }, sleep: { [self] in await self.sleep($0) })
    }
}

/// Prefill forwards and decode windows that advance a manual clock by fixed
/// times, logged with their start and end, for the decode time-share tests.
/// `holdFirstPrefillOf` parks that row's first forward until
/// `releaseHeldPrefill`, so a test can act while it runs.
private actor TimedShareBackend: ContinuousBatchSchedulerBackend {
    enum Kind { case prefill, decode }
    struct Event { let kind: Kind; let id: String; let tokens: Int; let start: UInt64; let end: UInt64 }
    private let scripts: [String: [Int]]
    private let prefillNanoseconds: UInt64
    private let stepNanoseconds: UInt64
    private let clock: ManualUptimeClock
    private var heldID: String?
    private var heldContinuation: CheckedContinuation<Void, Never>?
    private var released = false
    private var log: [Event] = []
    private var started: [String: Int] = [:]

    init(scripts: [String: [Int]], prefillNanoseconds: UInt64, stepNanoseconds: UInt64,
         clock: ManualUptimeClock, holdFirstPrefillOf heldID: String? = nil) {
        self.scripts = scripts
        self.prefillNanoseconds = prefillNanoseconds
        self.stepNanoseconds = stepNanoseconds
        self.clock = clock
        self.heldID = heldID
    }

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        let start = clock.now()
        for row in rows { started[row.requestID, default: 0] += 1 }
        if let heldID, rows.contains(where: { $0.requestID == heldID }) {
            self.heldID = nil
            if !released {
                await withCheckedContinuation { heldContinuation = $0 }
            }
        }
        clock.advance(by: prefillNanoseconds)
        let end = clock.now()
        for row in rows {
            log.append(Event(kind: .prefill, id: row.requestID,
                             tokens: row.targetKVTokenCount - row.committedKVTokenCount, start: start, end: end))
        }
        return rows.map { row in
            ContinuousBatchPrefillOutput(
                requestID: row.requestID,
                sampledToken: row.sampleFirstToken ? scripts[row.requestID]?.first ?? 0 : nil
            )
        }
    }

    func releaseHeldPrefill() {
        released = true
        heldContinuation?.resume()
        heldContinuation = nil
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        try await decodeLockstepWindow(rows: rows, steps: 1, onStep: nil)
    }

    func decodeLockstepWindow(
        rows: [ContinuousBatchDecodeInput],
        steps: Int,
        onStep: ContinuousBatchDecodeWindowStepObserver?
    ) async throws -> [ContinuousBatchDecodeOutcome] {
        let start = clock.now()
        clock.advance(by: stepNanoseconds * UInt64(steps))
        // Pacing only, so a decoding row outlives the test's setup; every
        // time a test asserts on comes from the manual clock.
        try await Task.sleep(nanoseconds: 2_000_000)
        log.append(Event(kind: .decode, id: rows.map(\.requestID).joined(separator: ","), tokens: steps,
                         start: start, end: clock.now()))
        return rows.map { row in
            let script = scripts[row.requestID] ?? []
            let first = row.generatedTokens.count
            let last = min(first + steps, script.count)
            guard first < last else { return .rowFailure(requestID: row.requestID) }
            return .output(ContinuousBatchDecodeOutput(requestID: row.requestID, tokens: Array(script[first..<last])))
        }
    }

    func installPromptSnapshotCache(
        requestID: String,
        snapshot: ContinuousBatchSerialConversationCache,
        binding: PagedKVStorageBinding,
        restoreNativeMTPDrafter: Bool
    ) async throws {}

    func cancelInFlight() async {}

    func events() -> [Event] { log }
    func decodeWindowCount() -> Int { log.filter { $0.kind == .decode }.count }
    func prefillsStarted(id: String) -> Int { started[id] ?? 0 }
}

private actor WindowRecordingBackend: ContinuousBatchSchedulerBackend {
    private let scripts: [String: [Int]]
    private let decodeGate: AsyncGate?
    private var windowLog: [(ids: [String], steps: Int)] = []
    private var prefillLog: [(id: String, tokens: Int)] = []
    private var decodeCalls = 0

    init(scripts: [String: [Int]], decodeGate: AsyncGate? = nil) {
        self.scripts = scripts
        self.decodeGate = decodeGate
    }

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        prefillLog.append(contentsOf: rows.map { ($0.requestID, $0.targetKVTokenCount - $0.committedKVTokenCount) })
        return rows.map { row in
            ContinuousBatchPrefillOutput(
                requestID: row.requestID,
                sampledToken: row.sampleFirstToken
                    ? Self.nextToken(script: scripts[row.requestID] ?? [], generated: 0)
                    : nil
            )
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        decodeCalls += 1
        return rows.map { row in
            .output(ContinuousBatchDecodeOutput(
                requestID: row.requestID,
                token: Self.nextToken(script: scripts[row.requestID] ?? [], generated: row.generatedTokens.count)
            ))
        }
    }

    func decodeLockstepWindow(
        rows: [ContinuousBatchDecodeInput],
        steps: Int,
        onStep: ContinuousBatchDecodeWindowStepObserver?
    ) async throws -> [ContinuousBatchDecodeOutcome] {
        windowLog.append((rows.map(\.requestID), steps))
        if let decodeGate {
            await decodeGate.wait()
        }
        return rows.map { row in
            let script = scripts[row.requestID] ?? []
            let start = row.generatedTokens.count
            let end = min(start + steps, script.count)
            let tokens = start < end ? Array(script[start..<end]) : []
            if tokens.isEmpty {
                return .rowFailure(requestID: row.requestID)
            }
            return .output(ContinuousBatchDecodeOutput(requestID: row.requestID, tokens: tokens))
        }
    }

    func cancelInFlight() async {
        await decodeGate?.open()
    }

    func windowCalls() -> [(ids: [String], steps: Int)] { windowLog }
    func windowCallCount() -> Int { windowLog.count }
    func prefillChunks(id: String) -> [Int] { prefillLog.filter { $0.id == id }.map(\.tokens) }
    func decodeCallCount() -> Int { decodeCalls }

    private static func nextToken(script: [Int], generated: Int) -> Int {
        script[min(generated, max(0, script.count - 1))]
    }
}

/// Scripted lockstep window that reports every step through `onStep` and
/// honours the observer's request to end the window.
private actor StreamingWindowBackend: ContinuousBatchSchedulerBackend {
    private let scripts: [String: [Int]]
    private let gateAfterStep: Int?
    private let gate: AsyncGate?
    private let streamedTokenOffset: Int
    private let malformedStep: Int?
    private let extraReturnedTokens: Int
    private let haltBeforeWindow: Int?
    private var stepsRun: [Int] = []
    private var waitingAtGate = false

    init(
        scripts: [String: [Int]],
        gateAfterStep: Int? = nil,
        gate: AsyncGate? = nil,
        streamedTokenOffset: Int = 0,
        malformedStep: Int? = nil,
        extraReturnedTokens: Int = 0,
        haltBeforeWindow: Int? = nil
    ) {
        self.scripts = scripts
        self.gateAfterStep = gateAfterStep
        self.gate = gate
        self.streamedTokenOffset = streamedTokenOffset
        self.malformedStep = malformedStep
        self.extraReturnedTokens = extraReturnedTokens
        self.haltBeforeWindow = haltBeforeWindow
    }

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        rows.map { row in
            ContinuousBatchPrefillOutput(
                requestID: row.requestID,
                sampledToken: row.sampleFirstToken ? token(for: row.requestID, at: 0) : nil
            )
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        rows.map { row in
            .output(ContinuousBatchDecodeOutput(
                requestID: row.requestID,
                token: token(for: row.requestID, at: row.generatedTokens.count)
            ))
        }
    }

    func decodeLockstepWindow(
        rows: [ContinuousBatchDecodeInput],
        steps: Int,
        onStep: ContinuousBatchDecodeWindowStepObserver?
    ) async throws -> [ContinuousBatchDecodeOutcome] {
        if stepsRun.count == haltBeforeWindow, let gate {
            waitingAtGate = true
            await gate.wait()
            waitingAtGate = false
        }
        var collected: [[Int]] = rows.map { _ in [] }
        var ran = 0
        for step in 0 ..< steps {
            let tokens = rows.map { token(for: $0.requestID, at: $0.generatedTokens.count + step) }
            for index in rows.indices {
                collected[index].append(tokens[index])
            }
            ran += 1
            var streamedTokens = tokens.map { $0 + streamedTokenOffset }
            if step == malformedStep {
                streamedTokens.append(0)
            }
            let keepGoing = onStep?(ContinuousBatchDecodeWindowStep(
                stepIndex: step,
                tokens: streamedTokens
            )) ?? true
            if step == gateAfterStep, let gate {
                waitingAtGate = true
                await gate.wait()
                waitingAtGate = false
            }
            if !keepGoing { break }
        }
        stepsRun.append(ran)
        return zip(rows, collected).map { row, tokens in
            let extra = (0 ..< extraReturnedTokens).map {
                token(for: row.requestID, at: row.generatedTokens.count + ran + $0)
            }
            return .output(ContinuousBatchDecodeOutput(requestID: row.requestID, tokens: tokens + extra))
        }
    }

    func cancelInFlight() async {
        await gate?.open()
    }

    func verifyNativeMTPPackedRound(
        rows: [ContinuousBatchNativeMTPVerifyInput]
    ) async throws -> [NativeMTPVerifiedRow] {
        rows.map { row in
            NativeMTPVerifiedRow(
                schedulerRowID: row.requestID,
                packedRowIndex: row.packedRowIndex,
                proposedTokenIDs: row.proposalTokens,
                targetTopTokenIDs: row.proposalTokens + [99]
            )
        }
    }

    func finalizeNativeMTPPackedRound(rows: [ContinuousBatchNativeMTPFinalizeInput]) async throws {}

    func stepsRunPerWindow() -> [Int] { stepsRun }
    func blockedAtGate() -> Bool { waitingAtGate }
    func finishedWindowCount() -> Int { stepsRun.count }

    private func token(for requestID: String, at index: Int) -> Int {
        let script = scripts[requestID] ?? [0]
        return script[min(index, script.count - 1)]
    }
}

private struct HeadlessRetainedCacheBridge: ContinuousBatchRetainedCacheBridge {
    func reattachPagedKVCache(
        handle: PagedKVBlockTableHandle,
        table: PagedKVBlockTable
    ) throws -> PagedKVPagedCacheHandoff {
        PagedKVPagedCacheHandoff(handle: handle, blockTable: table, caches: [])
    }
}

private actor NativeVerifyOnlyBackend: ContinuousBatchSchedulerBackend {
    private let targetTopTokens: [String: [Int]]
    private let prefillTokens: [String: Int]
    private var verifiedLog: [[String]] = []

    init(targetTopTokens: [String: [Int]], prefillTokens: [String: Int] = [:]) {
        self.targetTopTokens = targetTopTokens
        self.prefillTokens = prefillTokens
    }

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        rows.map {
            ContinuousBatchPrefillOutput(
                requestID: $0.requestID,
                sampledToken: $0.sampleFirstToken ? prefillTokens[$0.requestID] : nil
            )
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        throw BackendFailure()
    }

    nonisolated func finish(requestID: String) {}

    func cancelInFlight() async {}

    func proposeNativeMTPPackedRound(
        rows: [ContinuousBatchNativeMTPProposalInput]
    ) async throws -> [String: [Int]]? {
        nil
    }

    func verifyNativeMTPPackedRound(
        rows: [ContinuousBatchNativeMTPVerifyInput]
    ) async throws -> [NativeMTPVerifiedRow] {
        verifiedLog.append(rows.map(\.requestID))
        return rows.map { row in
            NativeMTPVerifiedRow(
                schedulerRowID: row.requestID,
                packedRowIndex: row.packedRowIndex,
                proposedTokenIDs: row.proposalTokens,
                targetTopTokenIDs: targetTopTokens[row.requestID] ?? []
            )
        }
    }

    func verifiedRows() -> [[String]] {
        verifiedLog
    }
}

private actor ScriptedBackend: ContinuousBatchSchedulerBackend {
    private nonisolated let finishRecorder = RequestFinishRecorder()
    private nonisolated let drafterColumnTokenRecorder = DrafterColumnTokenRecorder()
    /// Acts as a serial-cohort prefill backend (`glm5_next`): a group whose
    /// flattened tokens pass this cap runs each row in its own forward.
    nonisolated let prefillForwardTokenCap: Int?
    private let scripts: [String: [Int]]
    private let prefillTokens: [String: Int]
    private let prefillGate: AsyncGate?
    private let prefillGateExcludedRequestIDs: Set<String>
    private let decodeGate: AsyncGate?
    private let failDecodeCall: Int?
    private let prefillError: (any Error)?
    private let prefillRowFailures: Set<String>
    private let rowFailures: Set<String>
    private let nativeTargetTopTokens: [String: [Int]]
    private let nativeTargetTopTokensByStep: [String: [[Int]]]
    private let repeatedNativeProposals: [String: [Int]]?
    private let nativeProposalGate: AsyncGate?
    private let nativeProposalError: (any Error)?
    private let nativeProposalErrorAfterCall: Int?
    private let nativeVerifyGate: AsyncGate?
    private let nativeFinalizeGate: AsyncGate?
    private let nativeVerifyError: (any Error)?
    private let nativeFinalizeError: (any Error)?
    private let terminalCommitBridge: PagedKVRuntimeContiguousCacheBridge?
    private let terminalCommitCaches: [PagedKVCache]
    /// Per-request hold on the retained-cache install, so a test can park a
    /// request inside admission — out of `waiting`, in `admittingRequests` —
    /// for as long as it needs.
    private let retainedInstallGates: [String: AsyncGate]
    /// Per-request install failure, raised on every attempt for that request.
    private let retainedInstallErrors: [String: any Error]
    /// Acts as a hybrid backend: snapshots and materializes the serial cache.
    private let recurrentCheckpointBackend: Bool
    private let terminalNilRecurrentSnapshots: [String: Set<Int>]
    private var recurrentSnapshotLog: [String: [Int]] = [:]
    /// SPEC-024 FR-CI2a: answers `snapshotPromptCache` with a flagged entry.
    private let promptSnapshotBackend: Bool
    private var promptSnapshotLog: [String: [Int]] = [:]
    private var promptSnapshotInstallLog: [String: [Int]] = [:]
    private let snapshotGate: AsyncGate?
    private let materializeGate: AsyncGate?
    private var serialMaterializeLog: [String: [Int]] = [:]
    private var retainedInstallAttemptLog: [String: Int] = [:]
    private var prefillRowsLog: [[String]] = []
    private var prefillInputLog: [ContinuousBatchPrefillInput] = []
    private var decodeRowsLog: [[String]] = []
    private var decodeCaptureLog: [[String: Bool]] = []
    private var currentTokenLog: [[String: Int]] = []
    private var prefillCommittedLog: [[String: Int]] = []
    private var prefillTargetLog: [[String: Int]] = []
    private var decodeCommittedLog: [[String: Int]] = []
    private var decodeTargetLog: [[String: Int]] = []
    private var blockTableLengthLog: [[String: Int]] = []
    private var nativeVerifyRowsLog: [[String]] = []
    private var nativeProposalRowsLog: [[ContinuousBatchNativeMTPProposalInput]] = []
    private var nativeVerifyProposalLog: [[String: [Int]]] = []
    private var nativeVerifyCurrentTokenLog: [[String: Int]] = []
    private var nativeVerifyInputTokenCountLog: [[String: Int]] = []
    private var nativeVerifyStepByRequest: [String: Int] = [:]
    private var nativeFinalizeLog: [[ContinuousBatchNativeMTPFinalizeInput]] = []
    private var nativeProposalCallCount = 0
    private var samplerSeedLog: [String: [Int]] = [:]
    private var samplerStepLog: [String: [Int]] = [:]
    private var retainedInstallLog: [String: Int] = [:]
    private var retainedCheckpointInstallLog: [String: Int] = [:]
    private var terminalCommitLog: [String: Int] = [:]
    /// SPEC-038 FR-CB9: (call, request, task request route) per single-row call.
    private var routeLog: [(call: String, requestID: String, route: MacProviderCLILib.SmallMRoute?)] = []
    private var promptChunks: [[Int]] = []
    private var promptChunksByCall: [[[Int]]] = []
    private var eventLog: [String] = []
    private var decodeCalls = 0

    init(
        scripts: [String: [Int]],
        prefillTokens: [String: Int] = [:],
        prefillGate: AsyncGate? = nil,
        prefillGateExcludedRequestIDs: Set<String> = [],
        decodeGate: AsyncGate? = nil,
        failDecodeCall: Int? = nil,
        prefillError: (any Error)? = nil,
        prefillRowFailures: Set<String> = [],
        rowFailures: Set<String> = [],
        nativeTargetTopTokens: [String: [Int]] = [:],
        nativeTargetTopTokensByStep: [String: [[Int]]] = [:],
        repeatedNativeProposals: [String: [Int]]? = nil,
        nativeProposalGate: AsyncGate? = nil,
        nativeProposalError: (any Error)? = nil,
        nativeProposalErrorAfterCall: Int? = nil,
        nativeVerifyGate: AsyncGate? = nil,
        nativeFinalizeGate: AsyncGate? = nil,
        nativeVerifyError: (any Error)? = nil,
        nativeFinalizeError: (any Error)? = nil,
        terminalCommitBridge: PagedKVRuntimeContiguousCacheBridge? = nil,
        terminalCommitCaches: [PagedKVCache] = [],
        retainedInstallGates: [String: AsyncGate] = [:],
        retainedInstallErrors: [String: any Error] = [:],
        terminalNilRecurrentSnapshots: [String: Set<Int>] = [:],
        recurrentCheckpointBackend: Bool = false,
        snapshotGate: AsyncGate? = nil,
        materializeGate: AsyncGate? = nil,
        promptSnapshotBackend: Bool = false,
        prefillForwardTokenCap: Int? = nil
    ) {
        self.prefillForwardTokenCap = prefillForwardTokenCap
        self.promptSnapshotBackend = promptSnapshotBackend
        self.materializeGate = materializeGate
        self.recurrentCheckpointBackend = recurrentCheckpointBackend
        self.snapshotGate = snapshotGate
        self.scripts = scripts
        self.prefillTokens = prefillTokens
        self.prefillGate = prefillGate
        self.prefillGateExcludedRequestIDs = prefillGateExcludedRequestIDs
        self.decodeGate = decodeGate
        self.failDecodeCall = failDecodeCall
        self.prefillError = prefillError
        self.prefillRowFailures = prefillRowFailures
        self.rowFailures = rowFailures
        self.nativeTargetTopTokens = nativeTargetTopTokens
        self.nativeTargetTopTokensByStep = nativeTargetTopTokensByStep
        self.repeatedNativeProposals = repeatedNativeProposals
        self.nativeProposalGate = nativeProposalGate
        self.nativeProposalError = nativeProposalError
        self.nativeProposalErrorAfterCall = nativeProposalErrorAfterCall
        self.nativeVerifyGate = nativeVerifyGate
        self.nativeFinalizeGate = nativeFinalizeGate
        self.nativeVerifyError = nativeVerifyError
        self.nativeFinalizeError = nativeFinalizeError
        self.terminalCommitBridge = terminalCommitBridge
        self.terminalCommitCaches = terminalCommitCaches
        self.retainedInstallGates = retainedInstallGates
        self.retainedInstallErrors = retainedInstallErrors
        self.terminalNilRecurrentSnapshots = terminalNilRecurrentSnapshots
    }

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        prefillInputLog.append(contentsOf: rows)
        prefillRowsLog.append(rows.map(\.requestID))
        prefillCommittedLog.append(Dictionary(uniqueKeysWithValues: rows.map {
            ($0.requestID, $0.committedKVTokenCount)
        }))
        prefillTargetLog.append(Dictionary(uniqueKeysWithValues: rows.map {
            ($0.requestID, $0.targetKVTokenCount)
        }))
        promptChunks.append(contentsOf: rows.map(\.promptTokens))
        promptChunksByCall.append(rows.map(\.promptTokens))
        eventLog.append(contentsOf: rows.map { "prefill:\($0.requestID):\($0.promptTokens.count)" })
        if let prefillGate,
           rows.contains(where: { !prefillGateExcludedRequestIDs.contains($0.requestID) }) {
            await prefillGate.wait()
        }
        if let prefillError {
            throw prefillError
        }
        return rows.map {
            ContinuousBatchPrefillOutput(
                requestID: $0.requestID,
                sampledToken: $0.sampleFirstToken && !prefillRowFailures.contains($0.requestID)
                    ? (prefillTokens[$0.requestID] ?? scripts[$0.requestID]?.first ?? 0)
                    : nil,
                failureCode: prefillRowFailures.contains($0.requestID)
                    ? "continuous_batching_prefill_failed"
                    : nil
            )
        }
    }

    func installRetainedPagedKVCache(
        requestID: String,
        handoff: PagedKVPagedCacheHandoff,
        binding: PagedKVStorageBinding,
        recurrentCheckpoint: RecurrentStateCheckpoint?
    ) async throws {
        XCTAssertEqual(handoff.handle, binding.handle)
        XCTAssertEqual(handoff.blockTable, binding.currentTable)
        retainedInstallAttemptLog[requestID, default: 0] += 1
        if let gate = retainedInstallGates[requestID] {
            await gate.wait()
        }
        if let error = retainedInstallErrors[requestID] {
            throw error
        }
        // Mirrors the real hybrid backend: no zero-state install.
        if recurrentCheckpointBackend && recurrentCheckpoint?.tokenCount != handoff.logicalTokenCount {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_retained_hybrid_cache_unavailable")
        }
        retainedInstallLog[requestID] = handoff.logicalTokenCount
        if let recurrentCheckpoint {
            retainedCheckpointInstallLog[requestID] = recurrentCheckpoint.tokenCount
        }
    }

    func retainedCheckpointInstalls() -> [String: Int] {
        retainedCheckpointInstallLog
    }

    func retainedInstallAttempts() -> [String: Int] {
        retainedInstallAttemptLog
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        decodeCalls += 1
        eventLog.append(contentsOf: rows.map { "decode:\($0.requestID)" })
        if let decodeGate {
            await decodeGate.wait()
        }
        if failDecodeCall == decodeCalls {
            throw BackendFailure()
        }
        decodeRowsLog.append(rows.map(\.requestID))
        decodeCaptureLog.append(Dictionary(uniqueKeysWithValues: rows.map {
            ($0.requestID, $0.captureNativeMTPDrafterColumns)
        }))
        currentTokenLog.append(Dictionary(uniqueKeysWithValues: rows.map { ($0.requestID, $0.currentToken) }))
        decodeCommittedLog.append(Dictionary(uniqueKeysWithValues: rows.map {
            ($0.requestID, $0.committedKVTokenCount)
        }))
        decodeTargetLog.append(Dictionary(uniqueKeysWithValues: rows.map {
            ($0.requestID, $0.targetKVTokenCount)
        }))
        blockTableLengthLog.append(Dictionary(uniqueKeysWithValues: rows.map {
            ($0.requestID, $0.blockTable.logicalTokenCount)
        }))
        for row in rows {
            samplerSeedLog[row.requestID, default: []].append(row.samplerSeed)
            samplerStepLog[row.requestID, default: []].append(row.samplerStep)
        }
        return rows.map { row in
            if rowFailures.contains(row.requestID) {
                return .rowFailure(requestID: row.requestID)
            }
            let script = scripts[row.requestID] ?? []
            let index = min(row.generatedTokens.count, max(0, script.count - 1))
            return .output(ContinuousBatchDecodeOutput(requestID: row.requestID, token: script[index]))
        }
    }

    func proposeNativeMTPPackedRound(
        rows: [ContinuousBatchNativeMTPProposalInput]
    ) async throws -> [String: [Int]]? {
        nativeProposalCallCount += 1
        nativeProposalRowsLog.append(rows)
        eventLog.append("native_propose:\(rows.map(\.requestID).joined(separator: ","))")
        if let nativeProposalGate {
            await nativeProposalGate.wait()
        }
        if nativeProposalErrorAfterCall == nativeProposalCallCount {
            throw BackendFailure()
        }
        if let nativeProposalError {
            throw nativeProposalError
        }
        if let repeatedNativeProposals {
            return Dictionary(uniqueKeysWithValues: rows.map {
                ($0.requestID, Array((repeatedNativeProposals[$0.requestID] ?? []).prefix($0.maximumProposalDepth)))
            })
        }
        return nil
    }

    func verifyNativeMTPPackedRound(
        rows: [ContinuousBatchNativeMTPVerifyInput]
    ) async throws -> [NativeMTPVerifiedRow] {
        eventLog.append("native_verify:\(rows.map(\.requestID).joined(separator: ","))")
        nativeVerifyRowsLog.append(rows.map(\.requestID))
        nativeVerifyProposalLog.append(Dictionary(uniqueKeysWithValues: rows.map {
            ($0.requestID, $0.proposalTokens)
        }))
        nativeVerifyCurrentTokenLog.append(Dictionary(uniqueKeysWithValues: rows.map {
            ($0.requestID, $0.currentToken)
        }))
        nativeVerifyInputTokenCountLog.append(Dictionary(uniqueKeysWithValues: rows.map {
            ($0.requestID, $0.verifiedInputTokenCount)
        }))
        for row in rows {
            precondition(row.verifiedInputTokenCount == row.proposalTokens.count + 1)
        }
        if let nativeVerifyGate {
            await nativeVerifyGate.wait()
        }
        if let nativeVerifyError {
            throw nativeVerifyError
        }
        return rows.map { row in
            let fallback = scripts[row.requestID] ?? []
            let stepTargets = nativeTargetTopTokensByStep[row.requestID] ?? []
            let verifyStep = nativeVerifyStepByRequest[row.requestID, default: 0]
            nativeVerifyStepByRequest[row.requestID] = verifyStep + 1
            let targetTop: [Int]
            if stepTargets.indices.contains(verifyStep) {
                targetTop = stepTargets[verifyStep]
            } else {
                targetTop = nativeTargetTopTokens[row.requestID]
                    ?? Array(fallback.dropFirst(row.samplerStep).prefix(row.proposalTokens.count + 1))
            }
            return NativeMTPVerifiedRow(
                schedulerRowID: row.requestID,
                packedRowIndex: row.packedRowIndex,
                proposedTokenIDs: row.proposalTokens,
                targetTopTokenIDs: targetTop
            )
        }
    }

    func finalizeNativeMTPPackedRound(rows: [ContinuousBatchNativeMTPFinalizeInput]) async throws {
        eventLog.append("native_finalize:\(rows.map(\.requestID).joined(separator: ","))")
        nativeFinalizeLog.append(rows)
        if let nativeFinalizeGate {
            await nativeFinalizeGate.wait()
        }
        if let nativeFinalizeError {
            throw nativeFinalizeError
        }
    }

    func commitTerminalKV(_ input: ContinuousBatchTerminalKVCommitInput) async throws {
        terminalCommitLog[input.requestID] = input.targetKVTokenCount
        routeLog.append(("commit_terminal_kv", input.requestID, SmallMRouteScope.current))
        guard let terminalCommitBridge else { return }
        for (layerIndex, cache) in terminalCommitCaches.enumerated() {
            let tokenCount = input.targetKVTokenCount
            let keyBytes = Self.fp16Bytes((0..<tokenCount).map {
                UInt16(truncatingIfNeeded: $0 + 1 + layerIndex * 1_000)
            })
            let valueBytes = Self.fp16Bytes((0..<tokenCount).map {
                UInt16(truncatingIfNeeded: $0 + 101 + layerIndex * 1_000)
            })
            cache.state = [
                MLXArray(keyBytes, [1, 1, tokenCount, 1], dtype: .float16),
                MLXArray(valueBytes, [1, 1, tokenCount, 1], dtype: .float16),
            ]
        }
        try terminalCommitBridge.record(caches: terminalCommitCaches, binding: input.binding)
    }

    func snapshotPromptCache(requestID: String, tokenCount: Int) async -> ContinuousBatchSerialConversationCache? {
        promptSnapshotLog[requestID, default: []].append(tokenCount)
        guard promptSnapshotBackend else { return nil }
        return ContinuousBatchSerialConversationCache(
            layers: [KVCacheSimple()], recurrentCheckpoints: [], tokenCount: tokenCount, promptSnapshot: true)
    }

    func promptSnapshots() -> [String: [Int]] { promptSnapshotLog }

    func installPromptSnapshotCache(
        requestID: String,
        snapshot: ContinuousBatchSerialConversationCache,
        binding: PagedKVStorageBinding,
        restoreNativeMTPDrafter: Bool
    ) async throws {
        routeLog.append(("install_prompt_snapshot", requestID, SmallMRouteScope.current))
        guard promptSnapshotBackend, binding.currentTable.logicalTokenCount == snapshot.tokenCount else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_prompt_snapshot_install_unavailable")
        }
        promptSnapshotInstallLog[requestID, default: []].append(snapshot.tokenCount)
    }

    func promptSnapshotInstalls() -> [String: [Int]] { promptSnapshotInstallLog }

    func snapshotRecurrentState(requestID: String, tokenCount: Int) async -> RecurrentStateCheckpoint? {
        guard recurrentCheckpointBackend else { return nil }
        recurrentSnapshotLog[requestID, default: []].append(tokenCount)
        await snapshotGate?.wait()
        eventLog.append("snapshot:\(requestID):\(tokenCount)")
        if terminalNilRecurrentSnapshots[requestID]?.contains(tokenCount) == true {
            return nil
        }
        return RecurrentStateCheckpoint(tokenCount: tokenCount, states: [1: []])
    }

    func materializeSerialConversationCache(
        requestID: String,
        binding: PagedKVStorageBinding,
        tokenCount: Int,
        recurrentCheckpoints: [RecurrentStateCheckpoint]
    ) async throws -> ContinuousBatchSerialConversationCache? {
        guard recurrentCheckpointBackend else { return nil }
        serialMaterializeLog[requestID] = [tokenCount, binding.currentTable.logicalTokenCount]
        await materializeGate?.wait()
        return ContinuousBatchSerialConversationCache(
            layers: [KVCacheSimple(), MambaCache()],
            recurrentCheckpoints: recurrentCheckpoints,
            tokenCount: tokenCount
        )
    }

    func cancelInFlight() async {
        await prefillGate?.open()
        await decodeGate?.open()
    }

    nonisolated func finish(requestID: String) {
        finishRecorder.record(requestID)
    }

    nonisolated func replaceNativeMTPDrafterColumnToken(requestID: String, position: Int, token: Int) {
        drafterColumnTokenRecorder.record(DrafterColumnToken(requestID: requestID, position: position, token: token))
    }

    nonisolated func replacedDrafterColumnTokens() -> [DrafterColumnToken] {
        drafterColumnTokenRecorder.snapshot()
    }

    func recurrentSnapshots() -> [String: [Int]] { recurrentSnapshotLog }
    func serialMaterializations() -> [String: [Int]] { serialMaterializeLog }
    func prefillCallCount() -> Int { prefillRowsLog.count }
    func decodeCallCount() -> Int { decodeCalls }
    func decodeBatches() -> [[String]] { decodeRowsLog }
    func decodeCaptureFlags() -> [[String: Bool]] { decodeCaptureLog }
    func prefillInputs() -> [ContinuousBatchPrefillInput] { prefillInputLog }
    func prefillOrder() -> [[String]] { prefillRowsLog }
    func observedSamplerSeeds() -> [String: [Int]] { samplerSeedLog }
    func observedSamplerSteps() -> [String: [Int]] { samplerStepLog }
    func currentTokensByDecodeBatch() -> [[String: Int]] { currentTokenLog }
    func prefillCommittedCounts() -> [[String: Int]] { prefillCommittedLog }
    func prefillTargetCounts() -> [[String: Int]] { prefillTargetLog }
    func prefillTokenCountsByCall() -> [Int] { promptChunksByCall.map { $0.reduce(0) { $0 + $1.count } } }
    func decodeCommittedCounts() -> [[String: Int]] { decodeCommittedLog }
    func decodeTargetCounts() -> [[String: Int]] { decodeTargetLog }
    func blockTableLengthsByDecodeBatch() -> [[String: Int]] { blockTableLengthLog }
    func nativeProposalBatches() -> [[ContinuousBatchNativeMTPProposalInput]] { nativeProposalRowsLog }
    func nativeVerifyBatches() -> [[String]] { nativeVerifyRowsLog }
    func nativeVerifyProposals() -> [[String: [Int]]] { nativeVerifyProposalLog }
    func nativeVerifyCurrentTokens() -> [[String: Int]] { nativeVerifyCurrentTokenLog }
    func nativeVerifyInputTokenCounts() -> [[String: Int]] { nativeVerifyInputTokenCountLog }
    func nativeFinalizations() -> [[ContinuousBatchNativeMTPFinalizeInput]] { nativeFinalizeLog }
    func maxObservedPrefillChunkSize() -> Int? { promptChunks.map(\.count).max() }
    func events() -> [String] { eventLog }
    func retainedInstalls() -> [String: Int] { retainedInstallLog }
    func terminalCommits() -> [String: Int] { terminalCommitLog }
    func routeEvents() -> [String] {
        routeLog.map { "\($0.call):\($0.requestID):\($0.route?.rawValue ?? "none")" }
    }
    func finishedRequests() -> [String] { finishRecorder.snapshot() }
    func terminalCommitTargets() -> [String: Int] { terminalCommitLog }

    private static func fp16Bytes(_ values: [UInt16]) -> Data {
        var data = Data()
        data.reserveCapacity(values.count * 2)
        for value in values {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }
}

private final class RequestFinishRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requestIDs: [String] = []

    func record(_ requestID: String) {
        lock.lock()
        requestIDs.append(requestID)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return requestIDs
    }
}

private struct BackendFailure: Error {}

/// One `replaceNativeMTPDrafterColumnToken` call (SPEC-018 §3.12).
private struct DrafterColumnToken: Sendable, Equatable {
    let requestID: String
    let position: Int
    let token: Int
}

private final class DrafterColumnTokenRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [DrafterColumnToken] = []

    func record(_ call: DrafterColumnToken) {
        lock.lock()
        calls.append(call)
        lock.unlock()
    }

    func snapshot() -> [DrafterColumnToken] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

/// One armed prefill-pause row: its next output position and step budget.
private struct PrefillPauseTile: Sendable, Equatable {
    let requestID: String
    let start: Int
    let steps: Int
}

private actor RequestRetirementGateBackend: ContinuousBatchSchedulerBackend {
    private let target = AsyncGate()
    private let survivor = AsyncGate()
    private var entered: Set<String> = []
    private var decodeCalls = 0
    private var cancellations = 0

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        rows.map {
            ContinuousBatchPrefillOutput(requestID: $0.requestID, sampledToken: $0.sampleFirstToken ? 1 : nil)
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        decodeCalls += 1
        for row in rows {
            entered.insert(row.requestID)
            if row.requestID == "target" { await target.wait() }
            if row.requestID == "survivor" { await survivor.wait() }
        }
        return rows.map { .output(ContinuousBatchDecodeOutput(requestID: $0.requestID, token: 2)) }
    }

    func cancelInFlight() async { cancellations += 1 }
    func hasEntered(_ requestID: String) -> Bool { entered.contains(requestID) }
    func decodeCallCount() -> Int { decodeCalls }
    func cancellationCount() -> Int { cancellations }
    func release(_ requestID: String) async {
        if requestID == "target" { await target.open() }
        if requestID == "survivor" { await survivor.open() }
    }
}

private actor WedgedCancellationBackend: ContinuousBatchSchedulerBackend {
    private let decodeRelease = AsyncGate()
    private let decodeFinished = AsyncGate()
    private let cancellationAcknowledgement = AsyncGate()
    private var decodeCalls = 0

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        rows.map {
            ContinuousBatchPrefillOutput(
                requestID: $0.requestID,
                sampledToken: $0.sampleFirstToken ? 1 : nil
            )
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        decodeCalls += 1
        await decodeRelease.wait()
        await decodeFinished.open()
        return rows.map {
            .output(ContinuousBatchDecodeOutput(requestID: $0.requestID, token: 1))
        }
    }

    func cancelInFlight() async {
        await cancellationAcknowledgement.wait()
        await decodeRelease.open()
        await decodeFinished.wait()
    }

    func acknowledgeCancellation() async {
        await cancellationAcknowledgement.open()
    }

    func decodeCallCount() -> Int { decodeCalls }
}

/// Models the production barrier: reject new work while an operation drains,
/// then re-arm before acknowledging cancellation to the scheduler.
private actor LatchingCancellationBackend: ContinuousBatchSchedulerBackend {
    private var cancelled = false
    private var activeOperations = 0
    private var cancellationCalls = 0
    private var probeRelease: CheckedContinuation<Void, Never>?
    private var cancellationWaiters: [CheckedContinuation<Void, Never>] = []

    private func beginOperation() throws {
        guard !cancelled else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_backend_cancelled")
        }
        activeOperations += 1
    }

    private func endOperation() {
        activeOperations -= 1
        if cancelled && activeOperations == 0 {
            cancelled = false
            let waiters = cancellationWaiters
            cancellationWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        try beginOperation()
        defer { endOperation() }
        return rows.map {
            .init(requestID: $0.requestID, sampledToken: $0.sampleFirstToken ? 1 : nil)
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        try beginOperation()
        defer { endOperation() }
        if rows.contains(where: { $0.requestID == "probe" }) {
            await withCheckedContinuation { probeRelease = $0 }
        }
        guard !cancelled else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_backend_cancelled")
        }
        return rows.map { .output(.init(requestID: $0.requestID, token: 1)) }
    }

    func cancelInFlight() async {
        cancellationCalls += 1
        cancelled = true
        probeRelease?.resume()
        probeRelease = nil
        if activeOperations == 0 {
            cancelled = false
        } else {
            await withCheckedContinuation { cancellationWaiters.append($0) }
        }
    }

    func probeIsDecoding() -> Bool { probeRelease != nil }
    func cancellationCount() -> Int { cancellationCalls }
    func isRearmed() -> Bool { !cancelled && activeOperations == 0 }
}

private actor DecodeLeaseSabotagingBackend: ContinuousBatchSchedulerBackend {
    let allocator: PagedKVBlockAllocator
    let sabotagedRequestID: String
    let firstDecodeGate: AsyncGate?
    private var decodeCalls = 0
    private var decodeRowsLog: [[String]] = []

    init(
        allocator: PagedKVBlockAllocator,
        sabotagedRequestID: String,
        firstDecodeGate: AsyncGate? = nil
    ) {
        self.allocator = allocator
        self.sabotagedRequestID = sabotagedRequestID
        self.firstDecodeGate = firstDecodeGate
    }

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        rows.map {
            ContinuousBatchPrefillOutput(
                requestID: $0.requestID,
                sampledToken: $0.sampleFirstToken ? 1 : nil
            )
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        decodeCalls += 1
        decodeRowsLog.append(rows.map(\.requestID))
        if decodeCalls == 1 {
            await firstDecodeGate?.wait()
        }
        if rows.count > 1, let row = rows.first(where: { $0.requestID == sabotagedRequestID }) {
            let handle = PagedKVBlockTableHandle(
                id: row.blockTable.handleID,
                conversationKey: "continuous-batching:\(row.requestID)",
                poolEpoch: row.blockTable.poolEpoch
            )
            try await allocator.endDecodeStep(handle)
        }
        return rows.map {
            .output(ContinuousBatchDecodeOutput(requestID: $0.requestID, token: 1))
        }
    }

    func decodeCallCount() -> Int { decodeCalls }
    func decodeBatches() -> [[String]] { decodeRowsLog }

    func cancelInFlight() async {}
}

private actor PrefillReleaseSabotagingBackend: ContinuousBatchSchedulerBackend {
    let allocator: PagedKVBlockAllocator
    let gate: AsyncGate?
    private var prefillCalls = 0

    init(allocator: PagedKVBlockAllocator, gate: AsyncGate? = nil) {
        self.allocator = allocator
        self.gate = gate
    }

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        prefillCalls += 1
        await gate?.wait()
        for row in rows {
            try await allocator.release(row.binding.handle)
        }
        return rows.map {
            ContinuousBatchPrefillOutput(
                requestID: $0.requestID,
                sampledToken: $0.sampleFirstToken ? 1 : nil
            )
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        []
    }

    func cancelInFlight() async {
        await gate?.open()
    }

    func prefillCallCount() -> Int { prefillCalls }
}

private func eventually(
    timeoutNanoseconds: UInt64 = 1_000_000_000,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @escaping () async -> Bool
) async throws {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
    while DispatchTime.now().uptimeNanoseconds < deadline {
        if await condition() { return }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("condition was not met before timeout", file: file, line: line)
}

private final class DeliveredTokenLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int] = []

    func append(_ value: Int) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var tokens: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }

    var isEmpty: Bool { tokens.isEmpty }
}

/// A kernel-route model for the FR-CB10 exactness probe (#1971). Row `seed`'s
/// greedy token at step `s` is `seed * 100 + s`; its runner-up is that plus
/// 5000, never another row's token. Where `(seed + s) % 4 == 0` the two are 0.125 apart, and a decode
/// forward of `vectorLimit` or more rows (MLX `qmm` instead of `qmv`) picks
/// the runner-up there. Smaller forwards are bit-exact.
/// Fixed per-call cost for prefill and decode, for cohort timing tests.
/// Prefills a first token, then answers every decode step with no outcome
/// for any row.
private actor SilentDecodeBackend: ContinuousBatchSchedulerBackend {
    private var calls = 0

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        rows.map {
            ContinuousBatchPrefillOutput(requestID: $0.requestID, sampledToken: $0.sampleFirstToken ? 5 : nil)
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        calls += 1
        return []
    }

    func cancelInFlight() async {}

    func decodeCalls() -> Int { calls }
}

private actor TimedCohortBackend: ContinuousBatchSchedulerBackend {
    private let prefillNanoseconds: UInt64
    private let decodeNanoseconds: UInt64

    init(prefillNanoseconds: UInt64, decodeNanoseconds: UInt64) {
        self.prefillNanoseconds = prefillNanoseconds
        self.decodeNanoseconds = decodeNanoseconds
    }

    /// Measured wall seconds of each prefill call and of all decode calls:
    /// a loaded host oversleeps, so the test bounds against these.
    private(set) var prefillSeconds: [Double] = []
    private(set) var decodeSeconds: Double = 0

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        let started = DispatchTime.now().uptimeNanoseconds
        try await Task.sleep(nanoseconds: prefillNanoseconds * UInt64(rows.count))
        prefillSeconds.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000)
        return rows.map { row in
            ContinuousBatchPrefillOutput(
                requestID: row.requestID,
                sampledToken: row.sampleFirstToken ? 100 * (row.promptTokens.first ?? 0) : nil
            )
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        let started = DispatchTime.now().uptimeNanoseconds
        try await Task.sleep(nanoseconds: decodeNanoseconds)
        decodeSeconds += Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
        return rows.map { row in
            .output(ContinuousBatchDecodeOutput(
                requestID: row.requestID,
                token: 100 * (row.promptTokens.first ?? 0) + row.generatedTokens.count
            ))
        }
    }

    func cancelInFlight() async {}
}

private actor KernelRouteBackend: ContinuousBatchSchedulerBackend {
    private let vectorLimit: Int
    private var forwardRows: [Int] = []

    init(vectorLimit: Int) {
        self.vectorLimit = vectorLimit
    }

    static func token(seed: Int, step: Int, qmm: Bool) -> Int {
        let top = seed * 100 + step
        return qmm && (seed + step) % 4 == 0 ? top + 5000 : top
    }

    static func serialReference(seed: Int, step: Int) -> PagedKVRuntimeParityProbe.SerialReference {
        let top1 = token(seed: seed, step: step, qmm: false)
        var logits = [Float](repeating: 0, count: 8192)
        logits[top1] = 20
        logits[top1 + 5000] = 19.875
        return PagedKVRuntimeParityProbe.SerialReference(top1: top1, top2: top1 + 5000, logits: logits)
    }

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        rows.map { row in
            ContinuousBatchPrefillOutput(
                requestID: row.requestID,
                sampledToken: row.sampleFirstToken
                    ? Self.token(seed: row.promptTokens.first ?? 0, step: 0, qmm: false)
                    : nil
            )
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        forwardRows.append(rows.count)
        let qmm = rows.count >= vectorLimit
        return rows.map { row in
            .output(ContinuousBatchDecodeOutput(
                requestID: row.requestID,
                token: Self.token(seed: row.promptTokens.first ?? 0, step: row.generatedTokens.count, qmm: qmm)
            ))
        }
    }

    func cancelInFlight() async {}

    func decodeForwardRows() -> [Int] { forwardRows }
}

/// SPEC-038 FR-CB9 (v0.3.61, #2462): in a `mixed` process each forward holds
/// the rows of one small-M route and is built under that route's scope.
extension ContinuousBatchSchedulerTests {
    func testRequestRouteDefaultsFromDecodePathAndStaysExplicit() {
        let ordinary = ContinuousBatchSchedulerRequest(
            id: "o", conversationKey: "", promptTokens: [1], maxOutputTokens: 1
        )
        XCTAssertEqual(ordinary.smallMRoute, MacProviderCLILib.SmallMRoute.requestRoute(nativeAdmitted: false))
        let native = Self.nativeRequest(id: "n", promptTokens: [1], maxOutputTokens: 1, proposals: [], maximumDepth: 1)
        XCTAssertEqual(native.smallMRoute, MacProviderCLILib.SmallMRoute.requestRoute(nativeAdmitted: true))
        // An admitted-native request that runs ordinary keeps its route.
        let downgraded = ContinuousBatchSchedulerRequest(
            id: "d", conversationKey: "", promptTokens: [1], maxOutputTokens: 1,
            decodePath: .ordinary, smallMRoute: .rowInvariant
        )
        XCTAssertEqual(downgraded.decodePath, .ordinary)
        XCTAssertEqual(downgraded.smallMRoute, .rowInvariant)
    }

    func testOrdinaryForwardsSplitBySmallMRoute() async throws {
        let ids = ["ri-a", "so-a", "ri-b", "so-b"]
        let routes: [String: MacProviderCLILib.SmallMRoute] = [
            "ri-a": .rowInvariant, "ri-b": .rowInvariant, "so-a": .stockOrder, "so-b": .stockOrder,
        ]
        let backend = SmallMRouteRecordingBackend()
        let scheduler = try await makeScheduler(maxActiveRows: 4, maxPrefillRowsPerIteration: 4, backend: backend)
        let installed = await scheduler.installLabBatchComposition(ids)
        XCTAssertTrue(installed)
        let tasks = ids.map { id in
            Task {
                try await scheduler.submit(.init(
                    id: id, conversationKey: "", promptTokens: [1, 2], maxOutputTokens: 3,
                    smallMRoute: routes[id]
                ))
            }
        }
        for task in tasks {
            let result = try await task.value
            XCTAssertEqual(result.outputTokens, [5, 5, 5])
        }
        let calls = await backend.recordedCalls()
        try Self.assertOneRoutePerForward(calls, routes: routes)
        XCTAssertEqual(Set(calls.filter { $0.kind == "decode" }.map(\.scope)), [.rowInvariant, .stockOrder])
        XCTAssertEqual(Set(calls.filter { $0.kind == "prefill" }.map(\.scope)), [.rowInvariant, .stockOrder])
    }

    func testNativeMTPRoundsSplitBySmallMRoute() async throws {
        let ids = ["ri-a", "so-a", "ri-b", "so-b"]
        let routes: [String: MacProviderCLILib.SmallMRoute] = [
            "ri-a": .rowInvariant, "ri-b": .rowInvariant, "so-a": .stockOrder, "so-b": .stockOrder,
        ]
        let backend = SmallMRouteRecordingBackend()
        let scheduler = try await makeScheduler(maxActiveRows: 4, maxPrefillRowsPerIteration: 4, backend: backend)
        let installed = await scheduler.installLabBatchComposition(ids)
        XCTAssertTrue(installed)
        let tasks = ids.map { id in
            Task {
                try await scheduler.submit(Self.nativeRequest(
                    id: id, promptTokens: [1, 2], maxOutputTokens: 9, proposals: Array(repeating: 5, count: 8),
                    maximumDepth: 1,
                    smallMRoute: routes[id]
                ))
            }
        }
        for task in tasks {
            let result = try await task.value
            XCTAssertEqual(result.outputTokens, Array(repeating: 5, count: 9))
        }
        let calls = await backend.recordedCalls()
        try Self.assertOneRoutePerForward(calls, routes: routes)
        XCTAssertEqual(Set(calls.filter { $0.kind == "verify" }.map(\.scope)), [.rowInvariant, .stockOrder])
        XCTAssertEqual(Set(calls.filter { $0.kind == "finalize" }.map(\.scope)), [.rowInvariant, .stockOrder])
    }

    /// An admission install (prompt snapshot) and the terminal KV commit run
    /// on the row's own route.
    func testAdmissionInstallAndTerminalCommitRunOnTheRequestRoute() async throws {
        let backend = ScriptedBackend(scripts: ["warm": [7, 8]], promptSnapshotBackend: true)
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 64)
        let scheduler = try await makeScheduler(descriptor: Self.descriptor(blockSizeTokens: 4, maxPhysicalBlocks: 64),
                                                maxActiveRows: 1, maxPromptChunkTokens: 16, backend: backend,
                                                allocator: allocator)
        let stored = ContinuousBatchSerialConversationCache(
            layers: [KVCacheSimple()], recurrentCheckpoints: [], tokenCount: 36, promptSnapshot: true)
        let result = try await scheduler.submit(.init(
            id: "warm", conversationKey: "conv:warm", promptTokens: Array(1...60),
            maxOutputTokens: 2, temperature: 0.0, cachedPromptTokens: 36,
            promptSnapshotTokenCount: 56, promptSnapshotCache: stored, smallMRoute: .stockOrder
        ))
        XCTAssertEqual(result.outputTokens, [7, 8])
        let installs = await backend.routeEvents()
        XCTAssertEqual(installs, ["install_prompt_snapshot:warm:stock_order"])

        let terminalBackend = ScriptedBackend(scripts: ["keyed": [5, 6]])
        let terminalScheduler = try await makeScheduler(
            maxActiveRows: 1, backend: terminalBackend,
            contiguousCacheBridge: PagedKVRuntimeContiguousCacheBridge()
        )
        _ = try await terminalScheduler.submit(.init(
            id: "keyed", conversationKey: "conv:keyed", promptTokens: [1, 2], maxOutputTokens: 2,
            smallMRoute: .stockOrder
        ))
        let commits = await terminalBackend.terminalCommits()
        XCTAssertNotNil(commits["keyed"])
        let events = await terminalBackend.routeEvents()
        XCTAssertEqual(events, ["commit_terminal_kv:keyed:stock_order"])
    }

    /// SPEC-038 FR-CB4/FR-CB9 (v0.3.62): a DeepSeek V4 prefill pause serves
    /// only decoding rows on the prefill's route, and the prefill runs on it.
    func testDeepseekV4PrefillPauseServesOnlyTheRowsOfThePrefillRoute() async throws {
        let script = [11, 22, 33, 44, 55, 66, 77, 88]
        let backend = PrefillPauseBackend(scripts: ["ri-run": script, "so-run": script, "long": [77]])
        let configuration = ContinuousBatchSchedulerConfiguration(
            descriptor: Self.descriptor(blockSizeTokens: 128, maxPhysicalBlocks: 64),
            tuple: Self.tuple(), maxActiveRows: 3, decodeHeadroomTokens: 1,
            maxPrefillTokensPerIteration: 128, maxPromptChunkTokens: 64,
            referencePrefillStepSize: DeepseekV4ContinuousBatchBackend.prefillChunkTokens,
            tokenDeliveryBufferLimit: 64,
            snapshot: .init(modelID: Self.modelID, modelSHA256: Self.modelSHA, weightsGeneration: 1)
        )
        let scheduler = ContinuousBatchScheduler(
            configuration: configuration,
            allocator: try PagedKVBlockAllocator(blockSizeTokens: 128, maxPhysicalBlocks: 64),
            backend: backend, replayAuthority: TestReplayAuthority()
        )
        let installed = await scheduler.installLabBatchComposition(["ri-run", "so-run", "long"])
        XCTAssertTrue(installed)
        let rows: [(String, [Int], Int, MacProviderCLILib.SmallMRoute)] = [
            ("ri-run", [1], script.count, .rowInvariant),
            ("so-run", [1], script.count, .stockOrder),
            ("long", Array(repeating: 3, count: 256), 1, .stockOrder),
        ]
        var tasks: [Task<ContinuousBatchSchedulerResult, Error>] = []
        for (queued, row) in rows.enumerated() {
            tasks.append(Task {
                try await scheduler.submit(.init(
                    id: row.0, conversationKey: "", promptTokens: row.1, maxOutputTokens: row.2,
                    smallMRoute: row.3))
            })
            if queued < rows.count - 1 {
                try await eventually { await scheduler.metrics().waitingCount == queued + 1 }
            }
        }
        for task in tasks { _ = try await task.value }
        let armed = await backend.armedRequestIDs()
        XCTAssertEqual(armed, [["so-run"]])
        let longRoute = await backend.prefillRoute(id: "long")
        XCTAssertEqual(longRoute, .some(.stockOrder))
        let riRoute = await backend.prefillRoute(id: "ri-run")
        XCTAssertEqual(riRoute, .some(.rowInvariant))
    }

    /// SPEC-038 FR-CB9 (v0.3.63): a native row (and the ordinary row
    /// admitted beside it on row-invariant) arriving while stock order rows
    /// decode splits each step into one forward per route; once the stock
    /// order rows finish every forward is row-invariant. No forward ever
    /// holds rows of two routes.
    func testSmallMRouteTransientSplitDrainsToOneRouteOnceStockRowsFinish() async throws {
        let routes: [String: MacProviderCLILib.SmallMRoute] = [
            "so-a": .stockOrder, "so-b": .stockOrder, "ri-n": .rowInvariant, "ri-o": .rowInvariant,
        ]
        let gate = AsyncGate()
        let backend = SmallMRouteRecordingBackend(firstDecodeGate: gate)
        // The gate holds the first decode until all four rows are known; on a
        // slow runner that can outlast the default 5 s delivery timeout. The
        // backend decodes instantly, so a slow runner can also starve the
        // delivery drain: the buffer holds every row's whole output (30 max).
        let scheduler = try await makeScheduler(
            maxActiveRows: 4, tokenDeliveryTimeoutNanoseconds: 60_000_000_000, tokenDeliveryBufferLimit: 64,
            maxPrefillRowsPerIteration: 4, backend: backend
        )
        var tasks: [Task<ContinuousBatchSchedulerResult, Error>] = []
        for id in ["so-a", "so-b"] {
            tasks.append(Task {
                try await scheduler.submit(.init(
                    id: id, conversationKey: "", promptTokens: [1, 2], maxOutputTokens: 6, smallMRoute: routes[id]
                ))
            })
        }
        try await eventually { await backend.firstDecodeIsHeld() }
        tasks.append(Task {
            try await scheduler.submit(Self.nativeRequest(
                id: "ri-n", promptTokens: [1, 2], maxOutputTokens: 9, proposals: Array(repeating: 5, count: 8),
                maximumDepth: 1, smallMRoute: .rowInvariant
            ))
        })
        tasks.append(Task {
            try await scheduler.submit(.init(
                id: "ri-o", conversationKey: "", promptTokens: [1, 2], maxOutputTokens: 30, smallMRoute: .rowInvariant
            ))
        })
        // All four rows known to the scheduler (decoding, prefilling or queued).
        try await eventually {
            let m = await scheduler.metrics()
            return m.waitingCount + m.activeDecodeRows + m.activePromptRows >= 4
        }
        await gate.open()
        for task in tasks { _ = try await task.value }

        let calls = await backend.recordedCalls()
        try Self.assertOneRoutePerForward(calls, routes: routes)
        let forwards = calls.enumerated().filter { ["decode", "verify"].contains($0.element.kind) }
        let lastStock = try XCTUnwrap(forwards.last { $0.element.scope == .stockOrder }?.offset)
        // The split: a row-invariant forward ran while stock order rows still decoded.
        XCTAssertTrue(
            forwards.contains { $0.element.scope == .rowInvariant && $0.offset < lastStock },
            "no row-invariant forward ran beside the stock order rows"
        )
        // Then one route: every forward after the last stock order one is row-invariant.
        let after = forwards.filter { $0.offset > lastStock }
        XCTAssertFalse(after.isEmpty, "the row-invariant rows ended with the stock order rows")
        XCTAssertTrue(after.allSatisfy { $0.element.scope == .rowInvariant })
        XCTAssertTrue(after.contains { $0.element.requestIDs.contains("ri-o") }, "ri-o left row-invariant")
    }

    private static func assertOneRoutePerForward(
        _ calls: [SmallMRouteRecordingBackend.Call],
        routes: [String: MacProviderCLILib.SmallMRoute],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertFalse(calls.isEmpty, file: file, line: line)
        for call in calls {
            let scope = try XCTUnwrap(call.scope, "\(call.kind) ran with no request route", file: file, line: line)
            for id in call.requestIDs {
                XCTAssertEqual(routes[id], scope, "\(call.kind) row \(id) built on the wrong route", file: file, line: line)
            }
        }
    }
}

/// Records the task-local request route of every backend call and the rows
/// it carried. Every row samples token 5.
private actor SmallMRouteRecordingBackend: ContinuousBatchSchedulerBackend {
    struct Call: Sendable {
        let kind: String
        let scope: MacProviderCLILib.SmallMRoute?
        let requestIDs: [String]
    }

    private var calls: [Call] = []
    /// When set, the first decode call waits for it to open.
    private let firstDecodeGate: AsyncGate?
    private var firstDecodeHeld = false

    init(firstDecodeGate: AsyncGate? = nil) {
        self.firstDecodeGate = firstDecodeGate
    }

    func recordedCalls() -> [Call] {
        calls
    }

    func firstDecodeIsHeld() -> Bool { firstDecodeHeld }

    private func record(_ kind: String, _ ids: [String]) {
        calls.append(Call(kind: kind, scope: SmallMRouteScope.current, requestIDs: ids))
    }

    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        record("prefill", rows.map(\.requestID))
        return rows.map {
            ContinuousBatchPrefillOutput(requestID: $0.requestID, sampledToken: $0.sampleFirstToken ? 5 : nil)
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        record("decode", rows.map(\.requestID))
        if let firstDecodeGate, !firstDecodeHeld {
            firstDecodeHeld = true
            await firstDecodeGate.wait()
        }
        return rows.map { .output(ContinuousBatchDecodeOutput(requestID: $0.requestID, token: 5)) }
    }

    nonisolated func finish(requestID: String) {}

    func cancelInFlight() async {}

    func proposeNativeMTPPackedRound(
        rows: [ContinuousBatchNativeMTPProposalInput]
    ) async throws -> [String: [Int]]? {
        record("propose", rows.map(\.requestID))
        return nil
    }

    func verifyNativeMTPPackedRound(
        rows: [ContinuousBatchNativeMTPVerifyInput]
    ) async throws -> [NativeMTPVerifiedRow] {
        record("verify", rows.map(\.requestID))
        return rows.map { row in
            NativeMTPVerifiedRow(
                schedulerRowID: row.requestID,
                packedRowIndex: row.packedRowIndex,
                proposedTokenIDs: row.proposalTokens,
                targetTopTokenIDs: Array(repeating: 5, count: row.proposalTokens.count + 1)
            )
        }
    }

    func finalizeNativeMTPPackedRound(rows: [ContinuousBatchNativeMTPFinalizeInput]) async throws {
        record("finalize", rows.map(\.requestID))
    }
}
