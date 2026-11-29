import Foundation
import MLX
import MLXLMCommon
import MacProviderCore

/// On-device, load-time self-measurement of the paged-attention runtime.
///
/// SPEC-039 proves — in gated real-model XCTest fixtures
/// (`Tests/macprovider-cliTests/PagedKVParityTests.swift`) — that the packaged
/// Metal gather reconstructs logical K/V bit-for-bit against stock
/// `KVCacheSimple`, and that a batched `[B,1]` shared forward keeps MoE rows
/// isolated. These probes port that proven harness into PRODUCTION code so the
/// attach gate is fed GENUINELY MEASURED evidence on the resident model instead
/// of a hardcoded placeholder. Every probe fails CLOSED: any thrown error, any
/// divergence, or any degenerate layout yields a non-established result, and the
/// attach gate then correctly refuses.
///
/// These probes run only at model load / warm-swap adoption, BEFORE the runtime
/// is marked ready and BEFORE any buyer request is served — a single-threaded
/// window. Reading `PagedKVCache`'s `nonisolated(unsafe)` global gather
/// diagnostics is safe only in that window; the caches built here are never
/// injected into the concurrent serve path.
struct PagedKVRuntimeParityProbeResult: Sendable, Equatable {
    let established: Bool
    let nLayers: Int
    let nNew: Int
    /// Model forwards of the paged run: the leading 512-token prompt chunks
    /// plus one per generated token. Every paged layer gathers twice in each.
    let nForwards: Int
    /// Gathered buffers per paged layer per forward: K and V (or GLM latent
    /// and pooled keys), plus MiniMax M3's indexer keys.
    let gathersPerLayerForward: Int
    let gatherKernelCalls: Int
    let maxLogicalBlocks: Int
    let nonIdentityPermutation: Bool
    /// Distinct proof for row-owned DeepSeek pools; never gather evidence.
    let rowPoolProof: DeepseekV4RowPoolParityProof?
    /// Nil for cache families without contiguous K/V buffers (MLA/row pools).
    let contiguousCacheRecordable: Bool?

    init(
        established: Bool,
        nLayers: Int,
        nNew: Int,
        nForwards: Int? = nil,
        gathersPerLayerForward: Int = 2,
        gatherKernelCalls: Int,
        maxLogicalBlocks: Int,
        nonIdentityPermutation: Bool,
        rowPoolProof: DeepseekV4RowPoolParityProof? = nil,
        contiguousCacheRecordable: Bool? = nil
    ) {
        self.established = established
        self.nLayers = nLayers
        self.nNew = nNew
        self.nForwards = nForwards ?? nNew
        self.gathersPerLayerForward = gathersPerLayerForward
        self.gatherKernelCalls = gatherKernelCalls
        self.maxLogicalBlocks = maxLogicalBlocks
        self.nonIdentityPermutation = nonIdentityPermutation
        self.rowPoolProof = rowPoolProof
        self.contiguousCacheRecordable = contiguousCacheRecordable
    }

    static func failClosed(nNew: Int) -> PagedKVRuntimeParityProbeResult {
        PagedKVRuntimeParityProbeResult(
            established: false,
            nLayers: 0,
            nNew: nNew,
            gatherKernelCalls: 0,
            maxLogicalBlocks: 0,
            nonIdentityPermutation: false
        )
    }
}

struct PagedKVRuntimeMoEProbeResult: Sendable, Equatable {
    let proven: Bool
    let rowsDecodedInSharedForward: Int
    let rowFailures: Int
    let crossRowDivergences: Int
    /// Exact serial-vs-production shared-forward token parity over the full
    /// final-prefill + decode lifecycle. This catches one-row divergences where
    /// row isolation is intact but the prompt/decode partition changed logits.
    let sharedForwardParityProven: Bool
    let parityTokensCompared: Int
    /// True only when the two challenge rows have DIFFERENT serial reference tokens, so
    /// that a shared forward which swapped or leaked one row's logits into the other would
    /// register as a divergence. A non-distinguishing challenge (identical references) can
    /// never prove isolation, so `proven` requires this to hold.
    let challengeDistinguishing: Bool

    init(
        proven: Bool,
        rowsDecodedInSharedForward: Int,
        rowFailures: Int,
        crossRowDivergences: Int,
        sharedForwardParityProven: Bool = false,
        parityTokensCompared: Int = 0,
        challengeDistinguishing: Bool
    ) {
        self.proven = proven
        self.rowsDecodedInSharedForward = rowsDecodedInSharedForward
        self.rowFailures = rowFailures
        self.crossRowDivergences = crossRowDivergences
        self.sharedForwardParityProven = sharedForwardParityProven
        self.parityTokensCompared = parityTokensCompared
        self.challengeDistinguishing = challengeDistinguishing
    }

    static let failClosed = PagedKVRuntimeMoEProbeResult(
        proven: false,
        rowsDecodedInSharedForward: 0,
        rowFailures: 0,
        crossRowDivergences: 0,
        sharedForwardParityProven: false,
        parityTokensCompared: 0,
        challengeDistinguishing: false
    )
}

enum PagedKVRuntimeParityProbe {
    /// SPEC-038 FR-CB6 "accepted numerical tolerance" for the load-time batched isolation
    /// self-test: the maximum logit gap below a row's OWN serial argmax at which that row's
    /// batched greedy token — when it is the row's own serial runner-up — counts as a
    /// floating-point tie rather than a divergence. Batched vs serial differ only in fp
    /// accumulation order (batched matmuls / MoE routing); observed reorder ties on MoE are
    /// a few tenths of a logit, while a leaked other-row token lands many logits below a
    /// row's own argmax — so this bound admits genuine ties without admitting leaks. It is
    /// paired with a hard "must be this row's own runner-up" rank gate and an explicit
    /// other-row-token guard, so relaxing exact argmax does not relax cross-row isolation.
    static let batchedArgmaxLogitTolerance: Float = 1.0
    static let sharedForwardParityPromptTokens = 513
    static let sharedForwardParityTokens = 48

    /// A row's stock serial next-token distribution: greedy argmax, runner-up, and the full
    /// last-position logits (so a candidate token's gap below the argmax can be measured).
    struct SerialReference: Sendable {
        let top1: Int
        let top2: Int
        let logits: [Float]
    }

    /// SPEC-038 FR-CB6 conformance test for one batched row's greedy token against that
    /// row's own serial distribution. Conformant iff the token is the row's own serial
    /// argmax, or its own serial runner-up within `tolerance` logits of its serial argmax
    /// (an own-distribution numerical tie). An explicit leak guard rejects a token equal to
    /// the OTHER row's serial argmax even if it happens to also be this row's runner-up, so
    /// admitting numerical ties never admits a cross-row leak. Pure and side-effect-free so
    /// the isolation-preserving behavior is unit-tested without a model.
    static func batchedTokenIsConformant(
        decoded: Int,
        own: SerialReference,
        otherRowSerialTop1: Int?,
        tolerance: Float
    ) -> Bool {
        if decoded == own.top1 { return true }
        if let other = otherRowSerialTop1, decoded == other { return false }
        guard decoded == own.top2,
              own.logits.indices.contains(decoded),
              own.logits.indices.contains(own.top1)
        else { return false }
        return (own.logits[own.top1] - own.logits[decoded]) <= tolerance
    }

    /// AC-1/AC-2 self-test: greedy-generate `nNew` tokens on a fixed canned prompt
    /// through stock `KVCacheSimple` vs `PagedKVCache` (whose `update()` round-trips
    /// logical K/V through the REAL Metal gather over a reversed, boundary-crossing
    /// physical block order). `established` is token-for-token argmax equality AND
    /// equal token count. The gather diagnostics (call count, max logical blocks,
    /// non-identity permutation) are reported for the measurement seam to gate on.
    static func runParityProbe(
        container: ModelContainer,
        modelID: String,
        blockSizeTokens: Int,
        maxPhysicalBlocks: Int,
        promptTokens: [Int],
        nNew: Int
    ) async -> PagedKVRuntimeParityProbeResult {
        guard nNew > 0, blockSizeTokens > 0, maxPhysicalBlocks > 0, !promptTokens.isEmpty else {
            return .failClosed(nNew: nNew)
        }
        do {
            // Metadata-only binding: `PagedKVCache.update()` holds K/V in-tensor and never
            // touches the allocator, so one value-type binding is reused for every layer
            // (mirrors the proven parity harness). No `PagedKVDescriptor` is constructed
            // here — its memberwise init is internal to `MacProviderCore` and invisible
            // from this module; the cache's descriptor-free primitives init is used
            // instead (this probe measures gather CORRECTNESS, not identity — identity
            // binding is the attach gate's job).
            let allocator = try PagedKVBlockAllocator(
                blockSizeTokens: blockSizeTokens,
                maxPhysicalBlocks: maxPhysicalBlocks
            )
            let handle = try await allocator.allocate(
                conversationKey: "paged-kv-parity-probe",
                maxTokens: blockSizeTokens * maxPhysicalBlocks,
                initialTokens: 0
            )
            let binding = try await allocator.binding(for: handle)

            return try await container.perform { context in
                let model = context.model
                // Inkling 2's visit lists in the flat layout the paged batch
                // keeps (#2505); the model reads either layout.
                let stockLayout = PagedKVInkling2Layout.flattened(try model.newCache(parameters: nil))
                guard let kinds = PagedKVSharedForwardBackend.CacheKind.kinds(from: stockLayout) else {
                    return .failClosed(nNew: nNew)
                }
                let nLayers = kinds.filter(\.usesPagedKVCache).count
                guard nLayers > 0 else { return .failClosed(nNew: nNew) }

                let stock = try Self.greedyGenerate(model: model, promptTokens: promptTokens, nNew: nNew) {
                    try model.newCache(parameters: nil)
                }

                PagedKVCache.resetGatherDiagnostics()
                var probeCaches: [KVCache] = []
                let paged = try Self.greedyGenerate(model: model, promptTokens: promptTokens, nNew: nNew) {
                    probeCaches = zip(stockLayout, kinds).map { stock, kind in
                        // A fresh recurrent cache of the class the model built
                        // (Qwen4-Exp PLE layers: a four-slot `ArraysCache`).
                        if case .recurrentMamba = kind { return stock.copy() }
                        if case .pagedIndexedKV = kind {
                            return PagedMiniMaxM3SparseCache(
                                blockSizeTokens: blockSizeTokens,
                                maxPhysicalBlocks: maxPhysicalBlocks,
                                poolEpoch: 1,
                                binding: binding,
                                reconstructViaGather: true
                            ) as KVCache
                        }
                        if case .pagedQwen4ExpKV = kind {
                            return PagedQwen4ExpSparseCache(
                                blockSizeTokens: blockSizeTokens,
                                maxPhysicalBlocks: maxPhysicalBlocks,
                                poolEpoch: 1,
                                binding: binding,
                                reconstructViaGather: true
                            ) as KVCache
                        }
                        if case .pagedMLA(let kpool) = kind {
                            return PagedMLALatentCache(
                                kpool: kpool,
                                blockSizeTokens: blockSizeTokens,
                                maxPhysicalBlocks: maxPhysicalBlocks,
                                poolEpoch: 1,
                                binding: binding,
                                reconstructViaGather: true
                            ) as KVCache
                        }
                        let window: Int?
                        if case .slidingWindow(let windowTokens) = kind {
                            window = windowTokens
                        } else {
                            window = nil
                        }
                        return PagedKVCache(
                            blockSizeTokens: blockSizeTokens,
                            maxPhysicalBlocks: maxPhysicalBlocks,
                            poolEpoch: 1,
                            binding: binding,
                            attentionWindowTokens: window
                        )
                    }
                    return probeCaches
                }
                let contiguousCaches = probeCaches.compactMap { $0 as? PagedKVCache }
                let contiguousCacheRecordable: Bool? = contiguousCaches.isEmpty ? nil : contiguousCaches.allSatisfy {
                    (try? $0.validateContiguousMaterializationLayout()) != nil
                }
                let calls = PagedKVCache.gatherKernelCalls
                let maxBlocks = PagedKVCache.maxLogicalBlocksObserved
                let nonIdentity = PagedKVCache.observedNonIdentityPermutation

                let established = stock.count == paged.count && Self.firstDivergence(stock, paged) == nil
                return PagedKVRuntimeParityProbeResult(
                    established: established,
                    nLayers: nLayers,
                    nNew: nNew,
                    nForwards: Self.prefillChunkForwards(promptTokens: promptTokens.count) + nNew,
                    gathersPerLayerForward: kinds.contains(where: \.isPagedIndexedKV) ? 3 : 2,
                    gatherKernelCalls: calls,
                    maxLogicalBlocks: maxBlocks,
                    nonIdentityPermutation: nonIdentity,
                    contiguousCacheRecordable: contiguousCacheRecordable
                )
            }
        } catch {
            PagedKVRuntimeDiagnostics.log("parity-probe threw, failing closed: \(error)")
            return .failClosed(nNew: nNew)
        }
    }

    /// AC-3 MoE input-isolation self-test: prefill two distinct prompts as two rows,
    /// sample each row's first token from the final prompt position, then run a batched
    /// `[B,1]` shared-forward decode step. Recurrent mixed-cache layouts run that first
    /// decode as one lockstep window of the serve path's length
    /// (`ModelRuntime.servePathDecodeLockstepWindow`), then remove one peer, join a fresh
    /// peer, and run a second batched `[B,1]` shared-forward step. Each sampled token is compared to an independent
    /// production `TokenIterator` reference for the exact row continuation being decoded.
    ///
    /// `PagedKVSharedForwardBackend.decode` returns ALL `.rowFailure` if the multi-row
    /// path is degenerate (a single-row fallback or a carried `LMOutput.State`), so
    /// two `.output` outcomes is itself proof the real `[B,1]` shared forward ran. The
    /// second shared step proves retained recurrent row state survives peer leave/join
    /// membership churn, but only runs for `.recurrentMamba` cache layouts. `proven`
    /// requires every required shared forward to decode both rows, zero row failures,
    /// zero divergences, and distinguishing serial references.
    static func runMoEInputIsolationProbe(
        container: ModelContainer,
        blockSizeTokens: Int,
        maxPhysicalBlocks: Int,
        poolEpoch: Int,
        layerCount: Int,
        promptA: [Int],
        promptB: [Int],
        parityPromptA: [Int]? = nil,
        parityPromptB: [Int]? = nil,
        cacheKinds: [PagedKVSharedForwardBackend.CacheKind]? = nil,
        recurrentStateLayout: PagedKVRecurrentStateLayout = .mambaTwoSlot
    ) async -> PagedKVRuntimeMoEProbeResult {
        guard layerCount > 0, promptA.count >= 1, promptB.count >= 1 else {
            return .failClosed
        }
        // SPEC-038 FR-CB9 (v0.3.61): the attach probe compares a shared
        // forward with serial decode on one route, the process route unless
        // the caller set one. Outside a request route a `mixed` build fails
        // closed, which would refuse attach on every start.
        return await SmallMRouteScope.run(SmallMRouteScope.current ?? SmallMRoute.processRoute) {
        () async -> PagedKVRuntimeMoEProbeResult in
        do {
            let sharedForwardParityProven = try await Self.runSharedForwardExactParityProbe(
                container: container,
                blockSizeTokens: blockSizeTokens,
                maxPhysicalBlocks: maxPhysicalBlocks,
                poolEpoch: poolEpoch,
                layerCount: layerCount,
                promptA: parityPromptA ?? promptA,
                promptB: parityPromptB ?? promptB,
                cacheKinds: cacheKinds,
                recurrentStateLayout: recurrentStateLayout,
                nNew: sharedForwardParityTokens
            )
            let backend = PagedKVSharedForwardBackend(
                container: container,
                blockSizeTokens: blockSizeTokens,
                maxPhysicalBlocks: maxPhysicalBlocks,
                poolEpoch: poolEpoch,
                layerCount: layerCount,
                cacheKinds: cacheKinds,
                recurrentStateLayout: recurrentStateLayout
            )
            let allocator = try PagedKVBlockAllocator(
                blockSizeTokens: blockSizeTokens,
                maxPhysicalBlocks: maxPhysicalBlocks
            )

            let needsRecurrentMembershipProbe = cacheKinds?.contains(.recurrentMamba) == true
            let usesProductionIteratorReference = Self.usesProductionIteratorReference(cacheKinds: cacheKinds)
            // Hybrids run the first shared decode in the serve path's lockstep
            // window, the multi-step packed recurrent window production serves,
            // then hand row state back across the leave/join transition.
            let firstSteps = cacheKinds.flatMap { kinds in
                needsRecurrentMembershipProbe ? ModelRuntime.servePathDecodeLockstepWindow(cacheKinds: kinds) : nil
            } ?? 1
            let rowA = try await Self.makeMoEProbeRow(
                requestID: "moe-probe-a",
                prompt: promptA,
                allocator: allocator,
                decodeSteps: firstSteps
            )
            let rowB = try await Self.makeMoEProbeRow(
                requestID: "moe-probe-b",
                prompt: promptB,
                allocator: allocator,
                decodeSteps: firstSteps
            )

            let reservesLastToken = ModelRuntime.schedulerSerialPrefillReservesLastToken(backend: backend)
            let firstPrefill = try await Self.runMoEProbePrefill(
                backend: backend, rows: [rowA, rowB], allocator: allocator, reservesLastToken: reservesLastToken
            )
            let firstPrefillTokens = Self.sampledTokensByID(from: firstPrefill)
            guard let initialA = firstPrefillTokens["moe-probe-a"],
                  let initialB = firstPrefillTokens["moe-probe-b"]
            else {
                return PagedKVRuntimeMoEProbeResult(
                    proven: false,
                    rowsDecodedInSharedForward: 0,
                    rowFailures: firstPrefill.filter { $0.failureCode != nil }.count,
                    crossRowDivergences: 0,
                    sharedForwardParityProven: sharedForwardParityProven,
                    parityTokensCompared: Self.sharedForwardParityTokens,
                    challengeDistinguishing: false
                )
            }
            let rowAFirst = try await Self.makeMoEProbeContinuationRow(
                requestID: "moe-probe-a",
                prompt: promptA,
                generatedTokens: [initialA],
                currentToken: initialA,
                handle: rowA.handle,
                allocator: allocator,
                decodeSteps: firstSteps
            )
            let rowBFirst = try await Self.makeMoEProbeContinuationRow(
                requestID: "moe-probe-b",
                prompt: promptB,
                generatedTokens: [initialB],
                currentToken: initialB,
                handle: rowB.handle,
                allocator: allocator,
                decodeSteps: firstSteps
            )
            let firstOutcomes: [ContinuousBatchDecodeOutcome]
            if needsRecurrentMembershipProbe {
                firstOutcomes = try await backend.decodeLockstepWindow(
                    rows: [rowAFirst.decode, rowBFirst.decode],
                    steps: firstSteps
                )
            } else {
                firstOutcomes = try await backend.decode(rows: [rowAFirst.decode, rowBFirst.decode])
            }
            try await allocator.endDecodeStep(rowA.handle)
            try await allocator.endDecodeStep(rowB.handle)

            let first = Self.decodedTokensByID(from: firstOutcomes)
            guard let firstA = first.tokens["moe-probe-a"],
                  let firstB = first.tokens["moe-probe-b"],
                  firstA.count == firstSteps,
                  firstB.count == firstSteps
            else {
                return PagedKVRuntimeMoEProbeResult(
                    proven: false,
                    rowsDecodedInSharedForward: first.rowsDecoded,
                    rowFailures: first.rowFailures,
                    crossRowDivergences: 0,
                    sharedForwardParityProven: sharedForwardParityProven,
                    parityTokensCompared: Self.sharedForwardParityTokens,
                    challengeDistinguishing: false
                )
            }

            let serialReferenceCount = firstSteps + (needsRecurrentMembershipProbe ? 2 : 1)
            let serialA = try await Self.serialContinuationReferences(
                container: container,
                prompt: promptA,
                nNew: serialReferenceCount,
                useProductionIterator: usesProductionIteratorReference
            )
            let serialB = try await Self.serialContinuationReferences(
                container: container,
                prompt: promptB,
                nNew: serialReferenceCount,
                useProductionIterator: usesProductionIteratorReference
            )
            guard serialA.count == serialReferenceCount,
                  serialB.count == serialReferenceCount
            else {
                return PagedKVRuntimeMoEProbeResult(
                    proven: false,
                    rowsDecodedInSharedForward: first.rowsDecoded,
                    rowFailures: first.rowFailures,
                    crossRowDivergences: 0,
                    sharedForwardParityProven: sharedForwardParityProven,
                    parityTokensCompared: Self.sharedForwardParityTokens,
                    challengeDistinguishing: false
                )
            }
            let referenceA1 = Array(serialA.dropFirst().prefix(firstSteps))
            let referenceB1 = Array(serialB.dropFirst().prefix(firstSteps))
            PagedKVRuntimeDiagnostics.log(
                "moe-isolation first prefill=[\(initialA),\(initialB)] serial=[\(serialA[0].top1),\(serialB[0].top1)] "
                    + "decodeA=\(firstA) serialA=\(referenceA1.map(\.top1)) "
                    + "decodeB=\(firstB) serialB=\(referenceB1.map(\.top1))"
            )
            let prefillDivergences = [
                (initialA, serialA[0]),
                (initialB, serialB[0]),
            ].filter { decoded, reference in
                !Self.batchedTokenIsConformant(
                    decoded: decoded,
                    own: reference,
                    otherRowSerialTop1: nil,
                    tolerance: Self.batchedArgmaxLogitTolerance
                )
            }.count
            let firstCrossRowDivergences = Self.divergenceCount(
                decodedByID: first.tokens,
                referencesByID: [
                    "moe-probe-a": referenceA1,
                    "moe-probe-b": referenceB1,
                ]
            ) + prefillDivergences
            // Distinct references at the window's first step give the same
            // leak-detecting challenge as a one-step window; every later window
            // step must still equal the row's own serial reference.
            let firstChallengeDistinguishing = Self.challengeDistinguishing([
                Array(referenceA1.prefix(1)),
                Array(referenceB1.prefix(1)),
            ])

            guard needsRecurrentMembershipProbe else {
                let proven = firstChallengeDistinguishing
                    && first.rowsDecoded == 2
                    && first.rowFailures == 0
                    && firstCrossRowDivergences == 0
                return PagedKVRuntimeMoEProbeResult(
                    proven: proven,
                    rowsDecodedInSharedForward: first.rowsDecoded,
                    rowFailures: first.rowFailures,
                    crossRowDivergences: firstCrossRowDivergences,
                    sharedForwardParityProven: sharedForwardParityProven,
                    parityTokensCompared: Self.sharedForwardParityTokens,
                    challengeDistinguishing: firstChallengeDistinguishing
                )
            }

            backend.finish(requestID: "moe-probe-b")
            let rowBRejoin = try await Self.makeMoEProbeRow(requestID: "moe-probe-b-rejoin", prompt: promptB, allocator: allocator)
            let rejoinPrefill = try await Self.runMoEProbePrefill(
                backend: backend, rows: [rowBRejoin], allocator: allocator, reservesLastToken: reservesLastToken
            )
            guard let rejoinInitialB = Self.sampledTokensByID(from: rejoinPrefill)["moe-probe-b-rejoin"] else {
                return PagedKVRuntimeMoEProbeResult(
                    proven: false,
                    rowsDecodedInSharedForward: first.rowsDecoded,
                    rowFailures: first.rowFailures + rejoinPrefill.filter { $0.failureCode != nil }.count,
                    crossRowDivergences: firstCrossRowDivergences,
                    sharedForwardParityProven: sharedForwardParityProven,
                    parityTokensCompared: Self.sharedForwardParityTokens,
                    challengeDistinguishing: false
                )
            }
            let rowASecond = try await Self.makeMoEProbeContinuationRow(
                requestID: "moe-probe-a",
                prompt: promptA,
                generatedTokens: [initialA] + firstA,
                currentToken: firstA[firstA.count - 1],
                handle: rowA.handle,
                allocator: allocator
            )
            let rowBRejoinDecode = try await Self.makeMoEProbeContinuationRow(
                requestID: "moe-probe-b-rejoin",
                prompt: promptB,
                generatedTokens: [rejoinInitialB],
                currentToken: rejoinInitialB,
                handle: rowBRejoin.handle,
                allocator: allocator
            )
            let secondOutcomes = try await backend.decode(rows: [rowASecond.decode, rowBRejoinDecode.decode])
            try await allocator.endDecodeStep(rowA.handle)
            try await allocator.endDecodeStep(rowBRejoin.handle)

            let second = Self.decodedTokensByID(from: secondOutcomes)

            // The second A reference includes A's full first-window continuation, so it
            // validates retained recurrent row state across the B leave / B' join churn.
            let referenceA2 = Array(serialA.dropFirst(firstSteps + 1).prefix(1))
            let referenceB2 = Array(serialB.dropFirst().prefix(1))
            let secondA = second.tokens["moe-probe-a"] ?? []
            let secondB = second.tokens["moe-probe-b-rejoin"] ?? []
            PagedKVRuntimeDiagnostics.log(
                "moe-isolation rejoin decodeA=\(secondA) "
                    + "serialA=\(referenceA2.map(\.top1)) "
                    + "decodeB=\(secondB) "
                    + "serialB=\(referenceB2.map(\.top1))"
            )

            // SPEC-038 FR-CB6 requires the batched temperature-0 output to match the serial
            // path "within the accepted numerical tolerance" — NOT bit-exactly. Batched and
            // serial differ only in floating-point ACCUMULATION ORDER (batched matmuls / MoE
            // expert routing vs a single row), which can flip greedy argmax between two
            // near-tied tokens of the SAME row's own distribution. Such a numerical tie is
            // conformant; a token the row's own distribution did not nearly choose — most
            // importantly the OTHER row's token — is a genuine divergence/leak and must fail.
            //
            // A row's batched token is conformant iff:
            //   (a) it equals the row's own serial argmax (exact), or
            //   (b) it equals the row's own serial RUNNER-UP and is within
            //       `batchedArgmaxLogitTolerance` logits of the row's serial argmax
            //       (a genuine own-distribution near-tie),
            // AND, as an explicit leak guard, it is not the OTHER row's serial argmax.
            var crossRowDivergences = firstCrossRowDivergences
            crossRowDivergences += Self.divergenceCount(
                decodedByID: second.tokens,
                referencesByID: [
                    "moe-probe-a": referenceA2,
                    "moe-probe-b-rejoin": referenceB2,
                ]
            )

            // The challenge only proves isolation if the two rows have DIFFERENT serial
            // argmax tokens: with identical references a shared forward that swapped/leaked
            // one row's logits into the other would still match both references and hide
            // the leak. Require distinct references for both shared forwards and fail
            // closed otherwise.
            let challengeDistinguishing = firstChallengeDistinguishing
                && Self.challengeDistinguishing([referenceA2, referenceB2])
            let rowsDecoded = min(first.rowsDecoded, second.rowsDecoded)
            let rowFailures = first.rowFailures + second.rowFailures
            let proven = challengeDistinguishing
                && first.rowsDecoded == 2
                && second.rowsDecoded == 2
                && rowFailures == 0
                && crossRowDivergences == 0
            return PagedKVRuntimeMoEProbeResult(
                proven: proven,
                rowsDecodedInSharedForward: rowsDecoded,
                rowFailures: rowFailures,
                crossRowDivergences: crossRowDivergences,
                sharedForwardParityProven: sharedForwardParityProven,
                parityTokensCompared: Self.sharedForwardParityTokens,
                challengeDistinguishing: challengeDistinguishing
            )
        } catch {
            PagedKVRuntimeDiagnostics.log("moe-isolation-probe threw, failing closed: \(error)")
            return .failClosed
        }
        }
    }

    // MARK: - Harness (ported from PagedKVParityTests)

    private static func runSharedForwardExactParityProbe(
        container: ModelContainer,
        blockSizeTokens: Int,
        maxPhysicalBlocks: Int,
        poolEpoch: Int,
        layerCount: Int,
        promptA: [Int],
        promptB: [Int],
        cacheKinds: [PagedKVSharedForwardBackend.CacheKind]?,
        recurrentStateLayout: PagedKVRecurrentStateLayout,
        nNew: Int
    ) async throws -> Bool {
        guard nNew > 0 else { return false }
        let serial = try await container.perform { context in
            (
                try Self.greedyGenerate(
                    model: context.model,
                    promptTokens: promptA,
                    nNew: nNew,
                    makeCache: { try context.model.newCache(parameters: nil) }
                ),
                try Self.greedyGenerate(
                    model: context.model,
                    promptTokens: promptB,
                    nNew: nNew,
                    makeCache: { try context.model.newCache(parameters: nil) }
                )
            )
        }
        let (serialA, serialB) = serial
        let oneRow = try await sharedForwardGeneratedTokens(
            container: container,
            blockSizeTokens: blockSizeTokens,
            maxPhysicalBlocks: maxPhysicalBlocks,
            poolEpoch: poolEpoch,
            layerCount: layerCount,
            cacheKinds: cacheKinds,
            recurrentStateLayout: recurrentStateLayout,
            rows: [("shared-parity-a", promptA)],
            nNew: nNew
        )
        guard oneRow["shared-parity-a"] == serialA else {
            Self.logParityDivergence(stage: "one-row", row: "a", serial: serialA, shared: oneRow["shared-parity-a"])
            return false
        }
        let twoRow = try await sharedForwardGeneratedTokens(
            container: container,
            blockSizeTokens: blockSizeTokens,
            maxPhysicalBlocks: maxPhysicalBlocks,
            poolEpoch: poolEpoch,
            layerCount: layerCount,
            cacheKinds: cacheKinds,
            recurrentStateLayout: recurrentStateLayout,
            rows: [
                ("shared-parity-a", promptA),
                ("shared-parity-b", promptB),
            ],
            nNew: nNew
        )
        Self.logParityDivergence(stage: "two-row", row: "a", serial: serialA, shared: twoRow["shared-parity-a"])
        Self.logParityDivergence(stage: "two-row", row: "b", serial: serialB, shared: twoRow["shared-parity-b"])
        let proven = twoRow["shared-parity-a"] == serialA && twoRow["shared-parity-b"] == serialB
        if !proven, twoRow["shared-parity-b"] != serialB {
            // Diagnostic only, after the verdict: whether row b also leaves
            // its serial reference alone (paged numerics) or only beside a
            // peer (batching).
            let oneRowB = try await sharedForwardGeneratedTokens(
                container: container,
                blockSizeTokens: blockSizeTokens,
                maxPhysicalBlocks: maxPhysicalBlocks,
                poolEpoch: poolEpoch,
                layerCount: layerCount,
                cacheKinds: cacheKinds,
                recurrentStateLayout: recurrentStateLayout,
                rows: [("shared-parity-b", promptB)],
                nNew: nNew
            )
            Self.logParityDivergence(stage: "one-row", row: "b", serial: serialB, shared: oneRowB["shared-parity-b"])
            if oneRowB["shared-parity-b"] == serialB {
                PagedKVRuntimeDiagnostics.log("shared-parity one-row row=b matches serial")
            } else if oneRowB["shared-parity-b"] == twoRow["shared-parity-b"] {
                PagedKVRuntimeDiagnostics.log("shared-parity one-row row=b equals two-row row=b")
            }
            // The failing comparison itself: row b through the paged path
            // alone versus as row 1 of the two-row run, both fed the same
            // tokens up to the divergence, compared call by call.
            if let oneRowTokens = oneRowB["shared-parity-b"], let twoRowTokens = twoRow["shared-parity-b"] {
                let common = min(oneRowTokens.count, twoRowTokens.count)
                let divergence = (0 ..< common).first { oneRowTokens[$0] != twoRowTokens[$0] } ?? common
                defer { _ = PagedKVAttentionTrace.end() }
                PagedKVAttentionTrace.begin()
                let tracedLone = try await sharedForwardGeneratedTokens(
                    container: container, blockSizeTokens: blockSizeTokens, maxPhysicalBlocks: maxPhysicalBlocks,
                    poolEpoch: poolEpoch, layerCount: layerCount, cacheKinds: cacheKinds,
                    recurrentStateLayout: recurrentStateLayout,
                    rows: [("shared-parity-b", promptB)], nNew: nNew
                )
                let loneTrace = PagedKVAttentionTrace.end()[0] ?? []
                PagedKVAttentionTrace.begin()
                let tracedPair = try await sharedForwardGeneratedTokens(
                    container: container, blockSizeTokens: blockSizeTokens, maxPhysicalBlocks: maxPhysicalBlocks,
                    poolEpoch: poolEpoch, layerCount: layerCount, cacheKinds: cacheKinds,
                    recurrentStateLayout: recurrentStateLayout,
                    rows: [("shared-parity-a", promptA), ("shared-parity-b", promptB)], nNew: nNew
                )
                // Row b's own batch row: the one whose first call (prompt
                // chunk 0, layer 0) has the lone run's query bits.
                let pairTraces = PagedKVAttentionTrace.end()
                let pairTrace = pairTraces.keys.sorted()
                    .compactMap { pairTraces[$0] }
                    .first { $0.first?.queries == loneTrace.first?.queries } ?? []
                let margin = try await container.perform { context in
                    try Self.loneTopTwoMargin(
                        model: context.model, prompt: promptB, tokens: oneRowTokens, token: divergence,
                        makeCache: { try context.model.newCache(parameters: nil) }
                    )
                }
                Self.logPagedBitDivergence(
                    lone: loneTrace, pair: pairTrace,
                    prefillChunks: Self.prefillChunkForwards(promptTokens: promptB.count) + 1,
                    divergence: divergence,
                    reproduced: tracedLone["shared-parity-b"] == oneRowTokens
                        && tracedPair["shared-parity-b"] == twoRowTokens,
                    loneMargin: margin
                )
            }
            // Both rows through the stock serial caches in one [2, L]
            // forward: no paged code, no ring presentation, only the model's
            // own batch-of-two numerics. Row b leaving its lone serial result
            // here puts the cause in a batch-size-dependent op, not the
            // paged batch layer cache.
            if promptA.count == promptB.count {
                let serialPair = try await container.perform { context in
                    try Self.greedyGenerateEqualLengthBatch(
                        model: context.model,
                        prompts: [promptA, promptB],
                        nNew: nNew,
                        makeCache: { try context.model.newCache(parameters: nil) }
                    )
                }
                Self.logParityDivergence(stage: "serial-batch-of-two", row: "a", serial: serialA, shared: serialPair.first)
                Self.logParityDivergence(stage: "serial-batch-of-two", row: "b", serial: serialB, shared: serialPair.last)
                if serialPair.last == twoRow["shared-parity-b"] {
                    PagedKVRuntimeDiagnostics.log("shared-parity serial-batch-of-two row=b equals two-row row=b")
                } else if serialPair.last == serialB {
                    PagedKVRuntimeDiagnostics.log("shared-parity serial-batch-of-two row=b matches serial")
                }
                if serialPair.last != serialB {
                    let common = min(serialB.count, serialPair.last?.count ?? 0)
                    let divergence = (0 ..< common).first { serialB[$0] != serialPair.last?[$0] } ?? common
                    try await container.perform { context in
                        try Self.logBatchOfTwoBitDivergence(
                            model: context.model,
                            promptA: promptA, promptB: promptB,
                            tokensA: serialA, tokensB: serialB,
                            throughStep: divergence,
                            makeCache: { try context.model.newCache(parameters: nil) }
                        )
                    }
                }
            }
        }
        return proven
    }

    /// Names where a shared-forward row first left its serial reference
    /// (diagnostic text only; logs nothing when the row matches).
    private static func logParityDivergence(stage: String, row: String, serial: [Int], shared: [Int]?) {
        guard shared != serial else { return }
        guard let shared else {
            PagedKVRuntimeDiagnostics.log("shared-parity \(stage) row=\(row) produced no tokens")
            return
        }
        let common = min(serial.count, shared.count)
        let first = (0 ..< common).first { serial[$0] != shared[$0] } ?? common
        PagedKVRuntimeDiagnostics.log(
            "shared-parity \(stage) row=\(row) first_divergence=\(first) serial_len=\(serial.count) shared_len=\(shared.count) serial=\(Array(serial.prefix(first + 2).suffix(4))) shared=\(Array(shared.prefix(first + 2).suffix(4)))")
    }

    private static func sharedForwardGeneratedTokens(
        container: ModelContainer,
        blockSizeTokens: Int,
        maxPhysicalBlocks: Int,
        poolEpoch: Int,
        layerCount: Int,
        cacheKinds: [PagedKVSharedForwardBackend.CacheKind]?,
        recurrentStateLayout: PagedKVRecurrentStateLayout,
        rows: [(id: String, prompt: [Int])],
        nNew: Int
    ) async throws -> [String: [Int]] {
        guard let promptCount = rows.first?.prompt.count,
              promptCount > 0,
              rows.allSatisfy({ $0.prompt.count == promptCount })
        else { return [:] }
        let backend = PagedKVSharedForwardBackend(
            container: container,
            blockSizeTokens: blockSizeTokens,
            maxPhysicalBlocks: maxPhysicalBlocks,
            poolEpoch: poolEpoch,
            layerCount: layerCount,
            cacheKinds: cacheKinds,
            recurrentStateLayout: recurrentStateLayout
        )
        let allocator = try PagedKVBlockAllocator(
            blockSizeTokens: blockSizeTokens,
            maxPhysicalBlocks: maxPhysicalBlocks
        )
        var handles: [String: PagedKVBlockTableHandle] = [:]
        for row in rows {
            let maxTokens = row.prompt.count + nNew
            let handle = try await allocator.allocate(
                conversationKey: row.id,
                maxTokens: max(maxTokens, 1),
                initialTokens: 0
            )
            handles[row.id] = handle
        }
        var generated: [String: [Int]] = [:]
        let prefillStepSize = ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens
        var promptOffset = 0
        while promptOffset < promptCount {
            var prefillInputs: [ContinuousBatchPrefillInput] = []
            prefillInputs.reserveCapacity(rows.count)
            for row in rows {
                guard let handle = handles[row.id] else { return [:] }
                let end = min(row.prompt.count, promptOffset + prefillStepSize)
                let chunk = Array(row.prompt[promptOffset..<end])
                _ = try await allocator.extend(handle, by: chunk.count)
                let binding = try await allocator.binding(for: handle)
                let isFinalChunk = end == row.prompt.count
                prefillInputs.append(ContinuousBatchPrefillInput(
                    requestID: row.id,
                    promptTokens: chunk,
                    binding: binding,
                    promptTokenOffset: promptOffset,
                    committedKVTokenCount: promptOffset,
                    targetKVTokenCount: end,
                    isFinalChunk: isFinalChunk,
                    sampleFirstToken: isFinalChunk,
                    samplerSeed: 0,
                    temperature: 0,
                    topP: 1,
                    samplerStep: 0
                ))
            }
            let prefillOutputs = try await backend.prefill(rows: prefillInputs)
            let finalRequestIDs = Set(prefillInputs.filter(\.isFinalChunk).map(\.requestID))
            for output in prefillOutputs where finalRequestIDs.contains(output.requestID) {
                guard let token = output.sampledToken else { return [:] }
                generated[output.requestID] = [token]
            }
            promptOffset += prefillInputs.first?.promptTokens.count ?? 0
        }
        guard nNew > 1 else {
            for row in rows {
                backend.finish(requestID: row.id)
            }
            return generated
        }

        // Hybrids decode in the serve path's window so the parity covers the
        // served multi-step recurrent windows (SPEC-038 FR-CB2).
        let hybridWindow = cacheKinds.flatMap { kinds in
            kinds.contains(.recurrentMamba) ? ModelRuntime.servePathDecodeLockstepWindow(cacheKinds: kinds) : nil
        }
        var remaining = nNew - 1
        while remaining > 0 {
            let window = min(hybridWindow ?? remaining, remaining)
            var decodeInputs: [ContinuousBatchDecodeInput] = []
            for row in rows {
                guard let handle = handles[row.id],
                      let rowGenerated = generated[row.id],
                      let currentToken = rowGenerated.last
                else { return [:] }
                let committed = row.prompt.count - 1 + rowGenerated.count
                _ = try await allocator.extend(handle, by: window)
                try await allocator.beginDecodeStep(handle)
                let binding = try await allocator.binding(for: handle)
                decodeInputs.append(ContinuousBatchDecodeInput(
                    requestID: row.id,
                    currentToken: currentToken,
                    generatedTokens: rowGenerated,
                    promptTokens: row.prompt,
                    samplerSeed: 0,
                    temperature: 0,
                    topP: 1,
                    presencePenalty: 0,
                    frequencyPenalty: 0,
                    binding: binding,
                    blockTable: binding.currentTable,
                    committedKVTokenCount: committed,
                    targetKVTokenCount: committed + window,
                    samplerStep: rowGenerated.count
                ))
            }
            let outcomes = try await backend.decodeLockstepWindow(rows: decodeInputs, steps: window)
            for row in rows {
                if let handle = handles[row.id] {
                    try await allocator.endDecodeStep(handle)
                }
            }
            for outcome in outcomes {
                guard case .output(let output) = outcome,
                      output.tokens.count == window
                else { return [:] }
                generated[output.requestID, default: []].append(contentsOf: output.tokens)
            }
            remaining -= window
        }
        for row in rows {
            backend.finish(requestID: row.id)
        }
        return generated
    }

    /// Prompt chunks `greedyGenerate` runs before its generation loop (the
    /// last, possibly partial, chunk produces the first token).
    static func prefillChunkForwards(
        promptTokens: Int,
        chunkSize: Int = ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens
    ) -> Int {
        guard promptTokens > 0 else { return 0 }
        return (promptTokens - 1) / max(1, chunkSize)
    }

    private static func greedyGenerate(
        model: any LanguageModel,
        promptTokens: [Int],
        nNew: Int,
        prefillStepSize: Int = ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens,
        makeCache: () throws -> [KVCache]
    ) throws -> [Int] {
        let cache = try makeCache()
        var out: [Int] = []
        out.reserveCapacity(nNew)
        let chunkSize = max(1, prefillStepSize)
        var promptOffset = 0
        // Wrapper models may implement only the primary text/state interface.
        // Keep all per-sequence state (including rotary deltas) across chunks.
        var state: LMOutput.State?
        while promptTokens.count - promptOffset > chunkSize {
            let end = promptOffset + chunkSize
            let chunk = MLXArray(promptTokens[promptOffset..<end].map { Int32($0) })
                .reshaped([1, chunkSize])
            let output = model(LMInput.Text(tokens: chunk), cache: cache, state: state)
            state = output.state
            eval(cache.flatMap { $0.state })
            promptOffset = end
        }
        let remainder = Array(promptTokens[promptOffset...])
        var y = MLXArray(remainder.map { Int32($0) }).reshaped([1, remainder.count])
        for _ in 0 ..< nNew {
            let output = model(LMInput.Text(tokens: y), cache: cache, state: state)
            state = output.state
            let next = lastTokenArgmax(output.logits)
            eval(cache.flatMap { $0.state })
            out.append(Int(next))
            y = MLXArray([next]).reshaped([1, 1])
        }
        return out
    }

    /// `greedyGenerate` for equal-length prompts decoded as one batch on the
    /// stock serial caches, chunked the same way (diagnostic only).
    private static func greedyGenerateEqualLengthBatch(
        model: any LanguageModel,
        prompts: [[Int]],
        nNew: Int,
        prefillStepSize: Int = ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens,
        makeCache: () throws -> [KVCache]
    ) throws -> [[Int]] {
        let rows = prompts.count
        guard rows > 0, let length = prompts.first?.count, length > 0,
              prompts.allSatisfy({ $0.count == length })
        else { return [] }
        let cache = try makeCache()
        var out = [[Int]](repeating: [], count: rows)
        let chunkSize = max(1, prefillStepSize)
        var promptOffset = 0
        var state: LMOutput.State?
        func batch(_ range: Range<Int>) -> MLXArray {
            MLXArray(prompts.flatMap { $0[range].map { Int32($0) } }).reshaped([rows, range.count])
        }
        while length - promptOffset > chunkSize {
            let end = promptOffset + chunkSize
            let output = model(LMInput.Text(tokens: batch(promptOffset ..< end)), cache: cache, state: state)
            state = output.state
            eval(cache.flatMap { $0.state })
            promptOffset = end
        }
        var y = batch(promptOffset ..< length)
        for _ in 0 ..< nNew {
            let output = model(LMInput.Text(tokens: y), cache: cache, state: state)
            state = output.state
            let logits = output.logits
            let last = logits[0..., logits.dim(1) - 1, 0...]
            let next = argMax(last, axis: -1).asType(.int32)
            eval(cache.flatMap { $0.state })
            let tokens = next.asArray(Int32.self)
            for row in 0 ..< rows { out[row].append(Int(tokens[row])) }
            y = next.reshaped([rows, 1])
        }
        return out
    }

    /// Diagnostic only: row b decoded alone versus as row 1 of a batch of two
    /// on the stock serial caches, both teacher-forced with the rows' lone
    /// greedy tokens so their inputs stay identical. Logs where the bits
    /// first differ: after which prefill chunk or decode step, in which
    /// layer's cached K/V (the first differing layer's K/V projection reads
    /// the output of the layer before it), the logits' max abs difference,
    /// and row b's top-2 logit margin at each differing step up to
    /// `throughStep` (a near-tie flip versus a real numeric fault).
    private static func logBatchOfTwoBitDivergence(
        model: any LanguageModel,
        promptA: [Int],
        promptB: [Int],
        tokensA: [Int],
        tokensB: [Int],
        throughStep: Int,
        prefillStepSize: Int = ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens,
        makeCache: () throws -> [KVCache]
    ) throws {
        guard promptA.count == promptB.count, !promptB.isEmpty,
              tokensA.count == tokensB.count, throughStep < tokensB.count
        else { return }
        let one = try makeCache()
        let two = try makeCache()
        var stateOne: LMOutput.State?
        var stateTwo: LMOutput.State?
        func maxAbsDiff(_ a: MLXArray, _ b: MLXArray) -> Float {
            guard a.shape == b.shape else { return .infinity }
            return (a.asType(.float32) - b.asType(.float32)).abs().max().item(Float.self)
        }
        func topTwoMargin(_ row: MLXArray) -> Float {
            let sortedRow = sorted(row.asType(.float32), axis: -1)
            let n = sortedRow.dim(0)
            return (sortedRow[n - 1] - sortedRow[n - 2]).item(Float.self)
        }
        // Compares row b's logits and every layer's cached K/V; logs and
        // returns true when any bit differs.
        func compare(_ label: String, _ logitsOne: MLXArray, _ logitsTwo: MLXArray, step: Int?) -> Bool {
            let rowOne = logitsOne[0, logitsOne.dim(1) - 1, 0...]
            let rowTwo = logitsTwo[1, logitsTwo.dim(1) - 1, 0...]
            var firstLayer: (index: Int, keys: Float, values: Float)?
            var differingLayers = 0
            for (index, (cacheOne, cacheTwo)) in zip(one, two).enumerated() {
                let kvOne = cacheOne.state
                let kvTwo = cacheTwo.state
                guard kvOne.count >= 2, kvTwo.count >= 2 else { continue }
                let keys = maxAbsDiff(kvOne[0], kvTwo[0][1 ..< 2, 0..., 0..., 0...])
                let values = maxAbsDiff(kvOne[1], kvTwo[1][1 ..< 2, 0..., 0..., 0...])
                if keys != 0 || values != 0 {
                    differingLayers += 1
                    if firstLayer == nil { firstLayer = (index, keys, values) }
                }
            }
            let logits = arrayEqual(rowOne, rowTwo).item(Bool.self) ? 0 : maxAbsDiff(rowOne, rowTwo)
            guard logits != 0 || firstLayer != nil else { return false }
            var line = "batch-bits \(label) logits_max_abs_diff=\(logits) kv_layers_differing=\(differingLayers)/\(one.count)"
            if let firstLayer {
                line += " first_kv_layer=\(firstLayer.index) k_diff=\(firstLayer.keys) v_diff=\(firstLayer.values)"
            }
            if let step, step <= throughStep {
                line += " margin_one=\(topTwoMargin(rowOne)) margin_two=\(topTwoMargin(rowTwo))"
            }
            PagedKVRuntimeDiagnostics.log(line)
            return true
        }

        let chunkSize = max(1, prefillStepSize)
        var start = 0
        var chunk = 0
        var reported = 0
        while start < promptB.count {
            let end = min(promptB.count, start + chunkSize)
            let inputOne = MLXArray(promptB[start ..< end].map { Int32($0) }).reshaped([1, end - start])
            let inputTwo = MLXArray((promptA[start ..< end] + promptB[start ..< end]).map { Int32($0) })
                .reshaped([2, end - start])
            let outOne = model(LMInput.Text(tokens: inputOne), cache: one, state: stateOne)
            let outTwo = model(LMInput.Text(tokens: inputTwo), cache: two, state: stateTwo)
            stateOne = outOne.state
            stateTwo = outTwo.state
            eval(outOne.logits, outTwo.logits)
            if compare("prefill_chunk=\(chunk) tokens=\(start)..<\(end)", outOne.logits, outTwo.logits, step: nil) {
                reported += 1
            }
            start = end
            chunk += 1
        }
        // Decode step t feeds the lone greedy token t (token 0 came from the
        // prefill logits) and yields the logits for token t + 1.
        for step in 0 ..< throughStep where reported < 6 {
            let inputOne = MLXArray([Int32(tokensB[step])]).reshaped([1, 1])
            let inputTwo = MLXArray([Int32(tokensA[step]), Int32(tokensB[step])]).reshaped([2, 1])
            let outOne = model(LMInput.Text(tokens: inputOne), cache: one, state: stateOne)
            let outTwo = model(LMInput.Text(tokens: inputTwo), cache: two, state: stateTwo)
            stateOne = outOne.state
            stateTwo = outTwo.state
            eval(outOne.logits, outTwo.logits)
            if compare("decode_step=\(step) yields_token=\(step + 1)", outOne.logits, outTwo.logits, step: step + 1) {
                reported += 1
            }
        }
        PagedKVRuntimeDiagnostics.log("batch-bits done chunks=\(chunk) decode_steps=\(throughStep) reported=\(reported)")
    }

    /// Row b's top-2 logit margin for generated token `token`, teacher-forced
    /// with its lone tokens on the stock serial caches (diagnostic only).
    private static func loneTopTwoMargin(
        model: any LanguageModel,
        prompt: [Int],
        tokens: [Int],
        token: Int,
        prefillStepSize: Int = ContinuousBatchSchedulerConfiguration.defaultPromptChunkTokens,
        makeCache: () throws -> [KVCache]
    ) throws -> Float? {
        guard !prompt.isEmpty, token >= 0, token <= tokens.count else { return nil }
        let cache = try makeCache()
        var state: LMOutput.State?
        let chunkSize = max(1, prefillStepSize)
        var offset = 0
        while prompt.count - offset > chunkSize {
            let chunk = MLXArray(prompt[offset ..< offset + chunkSize].map { Int32($0) }).reshaped([1, chunkSize])
            let output = model(LMInput.Text(tokens: chunk), cache: cache, state: state)
            state = output.state
            eval(cache.flatMap { $0.state })
            offset += chunkSize
        }
        var y = MLXArray(prompt[offset...].map { Int32($0) }).reshaped([1, prompt.count - offset])
        for step in 0 ... token {
            let output = model(LMInput.Text(tokens: y), cache: cache, state: state)
            state = output.state
            if step == token {
                let logits = output.logits
                let row = sorted(logits[0, logits.dim(1) - 1, 0...].asType(.float32), axis: -1)
                let n = row.dim(0)
                return (row[n - 1] - row[n - 2]).item(Float.self)
            }
            eval(cache.flatMap { $0.state })
            y = MLXArray([Int32(tokens[step])]).reshaped([1, 1])
        }
        return nil
    }

    /// Logs the first paged attention call whose row-b bits differ between
    /// the lone and the two-row run: the forward (prompt chunk or decode
    /// step), the layer, which of its inputs (queries, keys, values: the
    /// layer's norm and projections of the residual stream) and output
    /// differ, and whether the previous call's output still matched. Inputs
    /// differing after an equal previous output put the cause between the
    /// two calls (output projection, norms, MLP, residual, the next layer's
    /// projections and rotary); equal inputs with a differing output put it
    /// in the attention call. Always logs one line.
    private static func logPagedBitDivergence(
        lone: [PagedKVAttentionTrace.Entry],
        pair: [PagedKVAttentionTrace.Entry],
        prefillChunks: Int,
        divergence: Int,
        reproduced: Bool,
        loneMargin: Float?
    ) {
        func stage(_ forward: Int) -> String {
            forward < prefillChunks
                ? "prefill_chunk=\(forward)"
                : "decode_step=\(forward - prefillChunks) yields_token=\(forward - prefillChunks + 1)"
        }
        let marginText = loneMargin.map { "\($0)" } ?? "nil"
        let head = "paged-bits token_divergence=\(divergence) reproduced=\(reproduced) calls_lone=\(lone.count) calls_pair=\(pair.count) lone_margin_at_divergence=\(marginText)"
        guard !lone.isEmpty, !pair.isEmpty else {
            PagedKVRuntimeDiagnostics.log("\(head) first_diff=no_trace")
            return
        }
        guard let index = (0 ..< min(lone.count, pair.count)).first(where: { lone[$0] != pair[$0] }) else {
            PagedKVRuntimeDiagnostics.log("\(head) first_diff=none")
            return
        }
        let one = lone[index]
        let two = pair[index]
        guard one.forward == two.forward, one.layer == two.layer, one.queryTokens == two.queryTokens else {
            PagedKVRuntimeDiagnostics.log(
                "\(head) first_diff=call_sequence index=\(index) lone=(\(stage(one.forward)) layer=\(one.layer) q=\(one.queryTokens)) pair=(\(stage(two.forward)) layer=\(two.layer) q=\(two.queryTokens))")
            return
        }
        let previousOutputEqual = index == 0 ? true : lone[index - 1].output == pair[index - 1].output
        PagedKVRuntimeDiagnostics.log(
            "\(head) first_diff=\(stage(one.forward)) layer=\(one.layer) windowed=\(one.windowed) kv_heads=\(one.kvHeads) query_tokens=\(one.queryTokens) keys_before=\(one.keyTokens - one.queryTokens) queries_equal=\(one.queries == two.queries) keys_equal=\(one.keys == two.keys) values_equal=\(one.values == two.values) output_equal=\(one.output == two.output) previous_output_equal=\(previousOutputEqual) cause=\(one.queries == two.queries && one.keys == two.keys && one.values == two.values ? "attention_call" : "between_calls")")
    }

    private static func lastTokenArgmax(_ logits: MLXArray) -> Int32 {
        let v = logits.dim(logits.ndim - 1)
        let flat = logits.reshaped([-1, v])
        let row = flat[flat.dim(0) - 1]
        return argMax(row, axis: -1).item(Int32.self)
    }

    private static func firstDivergence(_ a: [Int], _ b: [Int]) -> Int? {
        for i in 0 ..< min(a.count, b.count) where a[i] != b[i] { return i }
        return a.count == b.count ? nil : min(a.count, b.count)
    }

    private struct MoEPrefillRow {
        let requestID: String
        let prompt: [Int]
        let handle: PagedKVBlockTableHandle
    }

    private struct MoEDecodeRow {
        let handle: PagedKVBlockTableHandle
        let decode: ContinuousBatchDecodeInput
    }

    private struct DecodedProbeTokens {
        let rowsDecoded: Int
        let rowFailures: Int
        let tokens: [String: [Int]]
    }

    /// Allocates the block table of one isolation-challenge row; `runMoEProbePrefill`
    /// commits its prompt.
    private static func makeMoEProbeRow(
        requestID: String,
        prompt: [Int],
        allocator: PagedKVBlockAllocator,
        decodeSteps: Int = 1
    ) async throws -> MoEPrefillRow {
        let targetKVTokenCount = prompt.count + max(1, decodeSteps)
        let handle = try await allocator.allocate(
            conversationKey: requestID,
            maxTokens: max(targetKVTokenCount + 1, 1),
            initialTokens: 0
        )
        return MoEPrefillRow(requestID: requestID, prompt: prompt, handle: handle)
    }

    /// The prompt chunks the isolation challenge prefills a row in: the
    /// partition the serve scheduler gives that row, which is the serial
    /// `TokenIterator` partition the row is compared against. A model that
    /// reserves the logits position in its serial `prepare` (Inkling 2,
    /// `ModelRuntime.schedulerSerialPrefillReservesLastToken`) prefills
    /// `prompt[..<n-1]`, then the last token alone, which samples the first
    /// token; chunk boundaries change its floating-point result, so a whole
    /// prompt in one forward leaves its serial greedy tokens (#2531). Every
    /// other model prefills the whole prompt in one forward. The probe prompts
    /// are shorter than any serial prefill stride.
    static func moeProbePrefillChunks(promptCount: Int, reservesLastToken: Bool) -> [Range<Int>] {
        guard promptCount > 0 else { return [] }
        guard reservesLastToken, promptCount > 1 else { return [0 ..< promptCount] }
        return [0 ..< promptCount - 1, promptCount - 1 ..< promptCount]
    }

    /// Prefills `rows` on `moeProbePrefillChunks`, chunk `k` of every row in
    /// one `prefill(rows:)` call, and returns each row's final-chunk output.
    /// A row whose earlier chunk failed reports that failure instead.
    private static func runMoEProbePrefill(
        backend: PagedKVSharedForwardBackend,
        rows: [MoEPrefillRow],
        allocator: PagedKVBlockAllocator,
        reservesLastToken: Bool
    ) async throws -> [ContinuousBatchPrefillOutput] {
        let chunks = rows.map { moeProbePrefillChunks(promptCount: $0.prompt.count, reservesLastToken: reservesLastToken) }
        var finals: [String: ContinuousBatchPrefillOutput] = [:]
        for stage in 0 ..< (chunks.map(\.count).max() ?? 0) {
            var inputs: [ContinuousBatchPrefillInput] = []
            for (index, row) in rows.enumerated() where chunks[index].indices.contains(stage) && finals[row.requestID] == nil {
                let chunk = chunks[index][stage]
                _ = try await allocator.extend(row.handle, by: chunk.count)
                let isFinalChunk = chunk.upperBound == row.prompt.count
                let binding = try await allocator.binding(for: row.handle)
                inputs.append(ContinuousBatchPrefillInput(
                    requestID: row.requestID,
                    promptTokens: Array(row.prompt[chunk]),
                    binding: binding,
                    promptTokenOffset: chunk.lowerBound,
                    committedKVTokenCount: chunk.lowerBound,
                    targetKVTokenCount: chunk.upperBound,
                    isFinalChunk: isFinalChunk,
                    sampleFirstToken: isFinalChunk
                ))
            }
            guard !inputs.isEmpty else { continue }
            let finalIDs = Set(inputs.filter(\.isFinalChunk).map(\.requestID))
            for output in try await backend.prefill(rows: inputs)
            where finalIDs.contains(output.requestID) || output.failureCode != nil {
                finals[output.requestID] = output
            }
        }
        return rows.compactMap { finals[$0.requestID] }
    }

    private static func makeMoEProbeContinuationRow(
        requestID: String,
        prompt: [Int],
        generatedTokens: [Int],
        currentToken: Int,
        handle: PagedKVBlockTableHandle,
        allocator: PagedKVBlockAllocator,
        decodeSteps: Int = 1
    ) async throws -> MoEDecodeRow {
        let committedKVTokenCount = prompt.count - 1 + generatedTokens.count
        _ = try await allocator.extend(handle, by: max(1, decodeSteps))
        try await allocator.beginDecodeStep(handle)
        let binding = try await allocator.binding(for: handle)
        let decode = ContinuousBatchDecodeInput(
            requestID: requestID,
            currentToken: currentToken,
            generatedTokens: generatedTokens,
            promptTokens: prompt,
            samplerSeed: 0,
            temperature: 0,
            topP: 1,
            presencePenalty: 0,
            frequencyPenalty: 0,
            binding: binding,
            blockTable: binding.currentTable,
            committedKVTokenCount: committedKVTokenCount,
            targetKVTokenCount: committedKVTokenCount + max(1, decodeSteps),
            samplerStep: generatedTokens.count
        )
        return MoEDecodeRow(
            handle: handle,
            decode: decode
        )
    }

    private static func sampledTokensByID(
        from outputs: [ContinuousBatchPrefillOutput]
    ) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: outputs.compactMap { output in
            guard output.failureCode == nil, let token = output.sampledToken else { return nil }
            return (output.requestID, token)
        })
    }

    /// Serial references for a greedy continuation. Recurrent hybrids must use the
    /// production `TokenIterator` because `model.prepare` may establish recurrent state
    /// differently from a direct full-prompt forward even when the first argmax agrees.
    /// Iterator references intentionally require exact token equality: the iterator does
    /// not expose processed logits, so manufacturing a runner-up from another forward
    /// would make the tolerance test unsound. Attention-only layouts retain the existing
    /// full-distribution oracle so legitimate batched accumulation near-ties remain
    /// eligible under FR-CB6.
    /// Whether the isolation probe compares each row against the production
    /// iterator's tokens instead of a full-prompt recompute. Hybrids need it
    /// for their recurrent state. A MiniMax M3 (pagedIndexedKV) row's
    /// incremental decode is not a full-prompt recompute: the mlx-vlm
    /// reference model itself picks different tokens for the two on the probe
    /// prompts. Its serial path is the production iterator, so each row must
    /// equal that token for token, without the recompute's near-tie tolerance.
    static func usesProductionIteratorReference(cacheKinds: [PagedKVSharedForwardBackend.CacheKind]?) -> Bool {
        guard let cacheKinds else { return false }
        return cacheKinds.contains(.recurrentMamba) || cacheKinds.contains(where: \.isPagedIndexedKV)
    }

    private static func serialContinuationReferences(
        container: ModelContainer,
        prompt: [Int],
        nNew: Int,
        useProductionIterator: Bool
    ) async throws -> [SerialReference] {
        try await container.perform { context in
            guard useProductionIterator else {
                var promptAndGenerated = prompt
                var references: [SerialReference] = []
                references.reserveCapacity(nNew)
                for _ in 0 ..< nNew {
                    let reference = try Self.serialReference(
                        model: context.model,
                        prompt: promptAndGenerated
                    )
                    references.append(reference)
                    promptAndGenerated.append(reference.top1)
                }
                return references
            }
            let parameters = GenerateParameters(
                maxTokens: nNew,
                temperature: 0,
                topP: 1,
                prefill: .legacyRemainder(stepSize: nil)
            )
            let cache = try context.model.newCache(parameters: parameters)
            // `TokenIterator` owns the batch-axis insertion; production processor
            // output is a one-dimensional prompt token vector.
            let tokens = MLXArray(prompt.map(Int32.init))
            let input = LMInput(text: LMInput.Text(tokens: tokens))
            var iterator = try TokenIterator(
                input: input,
                model: context.model,
                cache: cache,
                parameters: parameters
            )
            var references: [SerialReference] = []
            references.reserveCapacity(nNew)
            for _ in 0 ..< nNew {
                guard let token = iterator.next() else { break }
                references.append(SerialReference(top1: token, top2: token, logits: []))
            }
            return references
        }
    }

    static func serialReference(
        model: any LanguageModel,
        prompt: [Int]
    ) throws -> SerialReference {
        try Task.checkCancellation()
        let cache = try model.newCache(parameters: nil)
        let tokens = MLXArray(prompt.map(Int32.init)).reshaped([1, prompt.count])
        let logits = model(LMInput.Text(tokens: tokens), cache: cache, state: nil).logits
        try Task.checkCancellation()
        let vocab = logits.dim(logits.ndim - 1)
        let flat = logits.reshaped([-1, vocab])
        let row = flat[flat.dim(0) - 1]
        let order = argSort(row, axis: -1)
        let count = order.dim(0)
        let top1 = count >= 1 ? Int(order[count - 1].item(Int32.self)) : 0
        try Task.checkCancellation()
        let top2 = count >= 2 ? Int(order[count - 2].item(Int32.self)) : top1
        let reference = SerialReference(top1: top1, top2: top2, logits: row.asArray(Float.self))
        try Task.checkCancellation()
        return reference
    }

    private static func decodedTokensByID(from outcomes: [ContinuousBatchDecodeOutcome]) -> DecodedProbeTokens {
        var rowsDecoded = 0
        var rowFailures = 0
        var decodedTokenByID: [String: [Int]] = [:]
        for outcome in outcomes {
            switch outcome {
            case .output(let output):
                rowsDecoded += 1
                decodedTokenByID[output.requestID] = output.tokens
            case .rowFailure:
                rowFailures += 1
            }
        }
        return DecodedProbeTokens(
            rowsDecoded: rowsDecoded,
            rowFailures: rowFailures,
            tokens: decodedTokenByID
        )
    }

    private static func divergenceCount(
        decodedByID: [String: [Int]],
        referencesByID: [String: [SerialReference]]
    ) -> Int {
        var divergences = 0
        for (requestID, refs) in referencesByID {
            guard let decoded = decodedByID[requestID],
                  decoded.count == refs.count
            else {
                divergences += max(1, refs.count)
                continue
            }
            for index in refs.indices {
                let otherTop1 = referencesByID
                    .filter { $0.key != requestID }
                    .compactMap { $0.value.indices.contains(index) ? $0.value[index].top1 : nil }
                    .first
                if !Self.batchedTokenIsConformant(
                    decoded: decoded[index],
                    own: refs[index],
                    otherRowSerialTop1: otherTop1,
                    tolerance: Self.batchedArgmaxLogitTolerance
                ) {
                    divergences += 1
                }
            }
        }
        return divergences
    }

    private static func challengeDistinguishing(_ referencesByRow: [[SerialReference]]) -> Bool {
        guard let first = referencesByRow.first, !first.isEmpty else { return false }
        for step in first.indices {
            let top1s = referencesByRow.compactMap { row in
                row.indices.contains(step) ? row[step].top1 : nil
            }
            guard top1s.count == referencesByRow.count, Set(top1s).count == top1s.count else {
                return false
            }
        }
        return true
    }
}
