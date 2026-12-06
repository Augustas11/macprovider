import CryptoKit
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MacProviderCore

enum PagedKVContiguousCacheBridgeError: Error, Equatable {
    case noRecordedBlocks
    case unsupportedDType
    case invalidLayerState
    case blockTableMismatch
    case trimShortfall
}

enum NativeMTPStateDigestPhase: String, Sendable {
    case ordinaryAfterDecode = "ordinary_after_decode"
    case afterProposal = "after_proposal"
    case afterVerify = "after_verify"
    case beforeFinalize = "before_finalize"
    case afterFinalize = "after_finalize"
    case beforeAbort = "before_abort"
    case afterAbort = "after_abort"
    case abort = "abort"
}

struct NativeMTPStateDigestRecord: Equatable, Sendable {
    let requestID: String
    let phase: NativeMTPStateDigestPhase
    let digestSHA256: String
    let cacheDigestSHA256: String
    let drafterDigestSHA256: String?
    let pendingTargetDigestSHA256: String?
    let drafterRecomputeDigestSHA256: String?
    let committedKVTokenCount: Int
    let proposedTokens: Int
    let committedProposalTokens: Int?
    /// The row's committed native-round sequence number (0, 1, 2, ...),
    /// assigned by the bridge when a committing finalize begins and carried by
    /// that round's before- and after-finalize records; nil on other phases.
    #if DEBUG || MACPROVIDER_LAB_HARNESS
    var nativeRound: Int? = nil
    #endif
}

#if DEBUG || MACPROVIDER_LAB_HARNESS
/// Lab only (issue #2143 Window A diagnosis). With
/// `MACPROVIDER_LAB_FIRST_TOKEN_LOGITS=1`, each CB row's first-token logits
/// are logged: their float32 SHA-256 (equal digests mean the prompt state was
/// bit-identical) and the top five `id:logit`, which show how contested the
/// greedy choice was. Absent from release builds.
enum ContinuousBatchLabFirstTokenLogits {
    static let enabled = ProcessInfo.processInfo.environment["MACPROVIDER_LAB_FIRST_TOKEN_LOGITS"] == "1"

    /// `logits`: `[rows, vocabulary]`, one row per `requestIDs` entry.
    static func log(requestIDs: [String], promptTokenCounts: [Int], logits: MLXArray) {
        guard enabled else { return }
        let rows = logits.asType(.float32)
        for (index, requestID) in requestIDs.enumerated() {
            let values = rows[index].asArray(Float.self)
            let digest = values.withUnsafeBytes { SHA256.hash(data: $0) }
                .map { String(format: "%02x", $0) }.joined()
            var top: [(Int, Float)] = []
            for (id, value) in values.enumerated() where top.count < 5 || value > top[4].1 {
                top.append((id, value))
                top.sort { $0.1 > $1.1 }
                if top.count > 5 { top.removeLast() }
            }
            let topText = top.map { "\($0.0):\($0.1)" }.joined(separator: ",")
            try? FileHandle.standardError.write(contentsOf: Data(
                ("[lab-first-logits] request_id=\(requestID) prompt_tokens=\(promptTokenCounts[index]) "
                    + "sha256=\(digest) top5=\(topText)\n").utf8))
        }
    }
}
#endif

final class NativeMTPStateDigestObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [NativeMTPStateDigestRecord] = []

    func record(_ record: NativeMTPStateDigestRecord) {
        lock.lock()
        records.append(record)
        lock.unlock()
    }

    func snapshot() -> [NativeMTPStateDigestRecord] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }
}

struct PagedKVContiguousCacheHandoff {
    let handle: PagedKVBlockTableHandle
    private let blockTable: PagedKVBlockTable
    private(set) var logicalTokenCount: Int
    private(set) var tailValidTokenCount: Int
    let caches: [KVCacheSimple]

    init(materializedByteCache cache: PagedKVMaterializedByteCache) throws {
        self.handle = cache.handle
        self.blockTable = cache.blockTable
        self.logicalTokenCount = cache.blockTable.logicalTokenCount
        self.tailValidTokenCount = cache.blockTable.tailValidTokenCount
        self.caches = try Self.restoreCaches(from: cache)
    }

    mutating func trim(toLogicalTokens tokens: Int) throws {
        guard tokens >= 0, tokens <= logicalTokenCount else {
            throw PagedKVContiguousCacheBridgeError.blockTableMismatch
        }
        let trimCount = logicalTokenCount - tokens
        guard trimCount > 0 else { return }
        for cache in caches {
            guard cache.isTrimmable, cache.trim(trimCount) == trimCount else {
                throw PagedKVContiguousCacheBridgeError.trimShortfall
            }
        }
        logicalTokenCount = tokens
        tailValidTokenCount = tokens == 0 ? 0 : ((tokens - 1) % blockTable.blockSizeTokens) + 1
    }

    private static func restoreCaches(from cache: PagedKVMaterializedByteCache) throws -> [KVCacheSimple] {
        var restored: [KVCacheSimple] = []
        for layer in cache.layers.sorted(by: { $0.layerIndex < $1.layerIndex }) {
            let mlxDType: DType
            switch layer.dtype {
            case .fp16:
                mlxDType = .float16
            case .bf16:
                mlxDType = .bfloat16
            }
            guard layer.keyShape == layer.valueShape,
                  layer.keyShape.count >= 3,
                  layer.keyShape[layer.keyShape.count - 2] == cache.blockTable.logicalTokenCount,
                  layer.logicalTokenCount == cache.blockTable.logicalTokenCount
            else {
                throw PagedKVContiguousCacheBridgeError.blockTableMismatch
            }
            let expectedBytes = try byteCount(shape: layer.keyShape, dtype: layer.dtype)
            guard layer.keyBytes.count == expectedBytes, layer.valueBytes.count == expectedBytes else {
                throw PagedKVContiguousCacheBridgeError.blockTableMismatch
            }
            let key = MLXArray(layer.keyBytes, layer.keyShape, dtype: mlxDType)
            let value = MLXArray(layer.valueBytes, layer.valueShape, dtype: mlxDType)
            let contiguous = KVCacheSimple()
            contiguous.state = [key, value]
            guard contiguous.offset == cache.blockTable.logicalTokenCount else {
                throw PagedKVContiguousCacheBridgeError.blockTableMismatch
            }
            restored.append(contiguous)
        }
        return restored
    }

    private static func byteCount(shape: [Int], dtype: PagedKVDType) throws -> Int {
        guard shape.count >= 3, shape.allSatisfy({ $0 >= 0 }) else {
            throw PagedKVContiguousCacheBridgeError.blockTableMismatch
        }
        var elements = 1
        for dim in shape {
            let (next, overflow) = elements.multipliedReportingOverflow(by: dim)
            guard !overflow else { throw PagedKVContiguousCacheBridgeError.blockTableMismatch }
            elements = next
        }
        let (bytes, overflow) = elements.multipliedReportingOverflow(by: dtype.byteWidth)
        guard !overflow else { throw PagedKVContiguousCacheBridgeError.blockTableMismatch }
        return bytes
    }

}

struct PagedKVPagedCacheHandoff {
    let handle: PagedKVBlockTableHandle
    let blockTable: PagedKVBlockTable
    let logicalTokenCount: Int
    let tailValidTokenCount: Int
    let caches: [PagedKVCache]

    init(handle: PagedKVBlockTableHandle, blockTable: PagedKVBlockTable, caches: [PagedKVCache]) {
        self.handle = handle
        self.blockTable = blockTable
        self.logicalTokenCount = blockTable.logicalTokenCount
        self.tailValidTokenCount = blockTable.tailValidTokenCount
        self.caches = caches
    }
}

struct PagedKVRuntimePhysicalLayerBlocks: Equatable, Sendable {
    let layerIndex: Int
    let keyShape: [Int]
    let valueShape: [Int]
    let dtype: PagedKVDType
    let keyBlocks: [Int: Data]
    let valueBlocks: [Int: Data]
    let bytesPerToken: Int
}

protocol PagedKVRuntimeCacheBridge: Sendable {
    func record(caches: [PagedKVCache], binding: PagedKVStorageBinding) throws
    func discard(handle: PagedKVBlockTableHandle)
    func discardContiguousCache(handle: PagedKVBlockTableHandle)
}

final class PagedKVRuntimeContiguousCacheBridge: PagedKVContiguousCacheBridge, PagedKVRuntimeCacheBridge, @unchecked Sendable {
    private struct Record {
        let version = UUID()
        let handle: PagedKVBlockTableHandle
        var table: PagedKVBlockTable
        let caches: [PagedKVCache]
    }

    private let lock = NSLock()
    private var recordsByHandle: [UUID: Record] = [:]

    func record(caches: [PagedKVCache], binding: PagedKVStorageBinding) throws {
        let table = binding.currentTable
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        if PagedKVLabTrace.enabled { Self.labTraceRecordMismatch(caches: caches, binding: binding) }
        #endif
        try caches.forEach { cache in
            try Self.validateHandle(cache.binding.handle, matches: binding.handle)
            // Same offset/table/shape guards the eager host copy used to
            // enforce, without the copy: that copy was ~40% of every batched
            // decode window and only the FR-PKV10 materialize path reads it.
            try cache.validateRecordable(table: table)
        }
        lock.lock()
        recordsByHandle[binding.handle.handleID] = Record(
            handle: binding.handle,
            table: table,
            caches: caches
        )
        lock.unlock()
    }

    func discard(handle: PagedKVBlockTableHandle) {
        discardContiguousCache(handle: handle)
    }

    func discardContiguousCache(handle: PagedKVBlockTableHandle) {
        lock.lock()
        recordsByHandle.removeValue(forKey: handle.handleID)
        lock.unlock()
    }

    func trimRecordedContiguousCache(
        handle: PagedKVBlockTableHandle,
        table: PagedKVBlockTable
    ) throws {
        lock.lock()
        let existing = recordsByHandle[handle.handleID]
        lock.unlock()
        guard var record = existing else { return }
        try Self.validateHandle(handle, matches: record.handle)
        guard Self.isSameTableIdentity(record.table, table),
              table.logicalTokenCount <= record.table.logicalTokenCount,
              record.table.physicalBlocks.prefix(table.physicalBlocks.count).elementsEqual(table.physicalBlocks)
        else {
            throw PagedKVContiguousCacheBridgeError.blockTableMismatch
        }
        for cache in record.caches {
            guard cache.offset == record.table.logicalTokenCount, cache.isTrimmable else {
                throw PagedKVContiguousCacheBridgeError.blockTableMismatch
            }
        }
        lock.lock()
        let stillCurrent = recordsByHandle[handle.handleID]?.version == record.version
        lock.unlock()
        guard stillCurrent else { return }
        for cache in record.caches {
            let trimCount = cache.offset - table.logicalTokenCount
            if trimCount > 0 {
                guard cache.trim(trimCount) == trimCount else {
                    discardContiguousCache(handle: handle)
                    throw PagedKVContiguousCacheBridgeError.trimShortfall
                }
            }
        }
        if table.logicalTokenCount == 0 {
            discardContiguousCache(handle: handle)
            return
        }
        for cache in record.caches {
            try Self.validateRecordableCache(cache, expectedHandle: handle, table: table)
        }
        record.table = table
        lock.lock()
        if recordsByHandle[handle.handleID]?.version == record.version {
            recordsByHandle[handle.handleID] = record
        }
        lock.unlock()
    }

    func materializeContiguousByteCache(
        handle: PagedKVBlockTableHandle,
        table: PagedKVBlockTable
    ) throws -> PagedKVMaterializedByteCache {
        lock.lock()
        let record = recordsByHandle[handle.handleID]
        lock.unlock()
        guard let record else { throw PagedKVContiguousCacheBridgeError.noRecordedBlocks }
        try Self.validateHandle(handle, matches: record.handle)
        guard table == record.table else {
            throw PagedKVContiguousCacheBridgeError.blockTableMismatch
        }
        // Built on demand from the recorded caches, which the record keeps
        // bound to its handle exactly as `reattachPagedKVCache` relies on.
        // `physicalLayerBlocks` re-checks offset == table, so a cache that
        // moved past the recorded table fails closed instead of returning
        // bytes for a different state.
        let physicalLayers = try record.caches.enumerated().map { layerIndex, cache in
            try cache.physicalLayerBlocks(layerIndex: layerIndex, table: table)
        }
        let materializedLayers = try physicalLayers.sorted(by: { $0.layerIndex < $1.layerIndex }).map { layer in
            guard layer.keyBlocks.count == table.physicalBlocks.count,
                  layer.valueBlocks.count == table.physicalBlocks.count
            else {
                throw PagedKVContiguousCacheBridgeError.blockTableMismatch
            }
            let keyShape = try Self.shape(layer.keyShape, logicalTokens: table.logicalTokenCount)
            let valueShape = try Self.shape(layer.valueShape, logicalTokens: table.logicalTokenCount)
            return PagedKVMaterializedByteLayer(
                layerIndex: layer.layerIndex,
                keyShape: keyShape,
                valueShape: valueShape,
                dtype: layer.dtype,
                logicalTokenCount: table.logicalTokenCount,
                keyBytes: try Self.materializeShapedComponent(
                    table: table,
                    physicalBlocks: layer.keyBlocks,
                    shape: keyShape,
                    dtype: layer.dtype
                ),
                valueBytes: try Self.materializeShapedComponent(
                    table: table,
                    physicalBlocks: layer.valueBlocks,
                    shape: valueShape,
                    dtype: layer.dtype
                )
            )
        }
        return PagedKVMaterializedByteCache(handle: handle, blockTable: table, layers: materializedLayers)
    }

    func materializeContiguousKVCache(
        handle: PagedKVBlockTableHandle,
        table: PagedKVBlockTable
    ) throws -> PagedKVContiguousCacheHandoff {
        try PagedKVContiguousCacheHandoff(materializedByteCache: materializeContiguousByteCache(
            handle: handle,
            table: table
        ))
    }

    func reattachPagedKVCache(
        handle: PagedKVBlockTableHandle,
        table: PagedKVBlockTable
    ) throws -> PagedKVPagedCacheHandoff {
        lock.lock()
        let record = recordsByHandle[handle.handleID]
        lock.unlock()
        guard let record else { throw PagedKVContiguousCacheBridgeError.noRecordedBlocks }
        try Self.validateHandle(handle, matches: record.handle)
        guard table == record.table else {
            throw PagedKVContiguousCacheBridgeError.blockTableMismatch
        }
        try record.caches.forEach { cache in
            try Self.validateRecordableCache(cache, expectedHandle: handle, table: table)
        }
        return PagedKVPagedCacheHandoff(handle: handle, blockTable: table, caches: record.caches)
    }

    private static func validateHandle(
        _ handle: PagedKVBlockTableHandle,
        matches recorded: PagedKVBlockTableHandle
    ) throws {
        guard handle == recorded else {
            throw PagedKVContiguousCacheBridgeError.blockTableMismatch
        }
    }

    #if DEBUG || MACPROVIDER_LAB_HARNESS
    /// Lab trace (#2396): the guards of `record` evaluated without throwing,
    /// one event listing every layer that fails them. Nothing when all pass.
    private static func labTraceRecordMismatch(caches: [PagedKVCache], binding: PagedKVStorageBinding) {
        let table = binding.currentTable
        let layers: [[String: Any]] = caches.enumerated().compactMap { layer, cache in
            let blocks = PagedKVBlockLayout.blockCount(tokens: cache.storedTokens, blockSizeTokens: cache.blockSizeTokens)
            var failed: [String] = []
            if cache.binding.handle != binding.handle { failed.append("handle") }
            if cache.offset != table.logicalTokenCount { failed.append("offset_vs_logical") }
            if cache.blockSizeTokens != table.blockSizeTokens { failed.append("block_size") }
            if blocks != table.physicalBlocks.count { failed.append("stored_blocks_vs_table_blocks") }
            guard !failed.isEmpty else { return nil }
            let slot = cache.labBatchSlot
            return [
                "layer": layer, "failed": failed,
                "offset": cache.offset, "expected_logical": table.logicalTokenCount,
                "stored": cache.storedTokens, "stored_blocks": blocks,
                "expected_blocks": table.physicalBlocks.count,
                "attached": slot != nil, "batch_row": slot?.row ?? -1,
            ]
        }
        guard !layers.isEmpty else { return }
        let signatures = Set(layers.map { "\($0["offset"]!)/\($0["stored"]!)/\($0["batch_row"]!)" })
        PagedKVLabTrace.emit("record_mismatch", [
            "handle": String(binding.handle.handleID.uuidString.prefix(8)),
            "table": PagedKVLabTrace.table(table),
            "layers_total": caches.count,
            "layers_mismatched": layers.count,
            "mismatched_layers_agree": signatures.count == 1,
            "layers": layers,
        ])
    }
    #endif

    private static func isSameTableIdentity(_ lhs: PagedKVBlockTable, _ rhs: PagedKVBlockTable) -> Bool {
        lhs.handleID == rhs.handleID
            && lhs.blockSizeTokens == rhs.blockSizeTokens
            && lhs.poolEpoch == rhs.poolEpoch
    }

    private static func validateRecordableCache(
        _ cache: PagedKVCache,
        expectedHandle: PagedKVBlockTableHandle,
        table: PagedKVBlockTable
    ) throws {
        try validateHandle(cache.binding.handle, matches: expectedHandle)
        guard cache.offset == table.logicalTokenCount else {
            throw PagedKVContiguousCacheBridgeError.blockTableMismatch
        }
        _ = try cache.physicalLayerBlocks(layerIndex: 0, table: table)
    }

    private static func pagedDType(for dtype: DType) throws -> PagedKVDType {
        switch dtype {
        case .float16:
            return .fp16
        case .bfloat16:
            return .bf16
        default:
            throw PagedKVContiguousCacheBridgeError.unsupportedDType
        }
    }

    private static func materializeShapedComponent(
        table: PagedKVBlockTable,
        physicalBlocks: [Int: Data],
        shape: [Int],
        dtype: PagedKVDType
    ) throws -> Data {
        guard try sequenceLength(for: shape) == table.logicalTokenCount else {
            throw PagedKVContiguousCacheBridgeError.blockTableMismatch
        }
        let sequenceAxis = shape.count - 2
        let outerElements = try product(shape.prefix(sequenceAxis))
        let innerBytes = try innerBytesPerToken(shape: shape, dtype: dtype)
        let blockOuterStride = table.blockSizeTokens * innerBytes
        var output = Data()
        output.reserveCapacity(try totalBytes(shape: shape, dtype: dtype))
        for outer in 0..<outerElements {
            for (blockIndex, physicalID) in table.physicalBlocks.enumerated() {
                guard let block = physicalBlocks[physicalID] else {
                    throw PagedKVContiguousCacheBridgeError.blockTableMismatch
                }
                guard block.count >= (outer + 1) * blockOuterStride else {
                    throw PagedKVContiguousCacheBridgeError.blockTableMismatch
                }
                let validTokens = blockIndex == table.physicalBlocks.count - 1
                    ? table.tailValidTokenCount
                    : table.blockSizeTokens
                let byteCount = validTokens * innerBytes
                let sourceStart = outer * blockOuterStride
                output.append(block[sourceStart ..< sourceStart + byteCount])
            }
        }
        guard output.count == (try totalBytes(shape: shape, dtype: dtype)) else {
            throw PagedKVContiguousCacheBridgeError.blockTableMismatch
        }
        return output
    }

    private static func sequenceLength(for shape: [Int]) throws -> Int {
        guard shape.count >= 3, shape.allSatisfy({ $0 >= 0 }) else {
            throw PagedKVContiguousCacheBridgeError.blockTableMismatch
        }
        return shape[shape.count - 2]
    }

    private static func shape(_ shape: [Int], logicalTokens: Int) throws -> [Int] {
        guard logicalTokens >= 0,
              shape.count >= 3,
              try sequenceLength(for: shape) >= logicalTokens
        else {
            throw PagedKVContiguousCacheBridgeError.blockTableMismatch
        }
        var adjusted = shape
        adjusted[adjusted.count - 2] = logicalTokens
        return adjusted
    }

    private static func innerBytesPerToken(shape: [Int], dtype: PagedKVDType) throws -> Int {
        guard shape.count >= 3 else { throw PagedKVContiguousCacheBridgeError.blockTableMismatch }
        let sequenceAxis = shape.count - 2
        var elements = 1
        for dim in shape.suffix(from: sequenceAxis + 1) {
            guard dim > 0 else { throw PagedKVContiguousCacheBridgeError.blockTableMismatch }
            let (next, overflow) = elements.multipliedReportingOverflow(by: dim)
            guard !overflow else { throw PagedKVContiguousCacheBridgeError.blockTableMismatch }
            elements = next
        }
        let (bytes, overflow) = elements.multipliedReportingOverflow(by: dtype.byteWidth)
        guard !overflow else { throw PagedKVContiguousCacheBridgeError.blockTableMismatch }
        return bytes
    }

    private static func bytesPerToken(shape: [Int], dtype: PagedKVDType) throws -> Int {
        guard shape.count >= 3 else { throw PagedKVContiguousCacheBridgeError.blockTableMismatch }
        let sequenceAxis = shape.count - 2
        let outerElements = try product(shape.prefix(sequenceAxis))
        let innerBytes = try innerBytesPerToken(shape: shape, dtype: dtype)
        let (bytes, overflow) = outerElements.multipliedReportingOverflow(by: innerBytes)
        guard !overflow else { throw PagedKVContiguousCacheBridgeError.blockTableMismatch }
        return bytes
    }

    private static func totalBytes(shape: [Int], dtype: PagedKVDType) throws -> Int {
        let tokens = try sequenceLength(for: shape)
        let perToken = try bytesPerToken(shape: shape, dtype: dtype)
        let (bytes, overflow) = tokens.multipliedReportingOverflow(by: perToken)
        guard !overflow else { throw PagedKVContiguousCacheBridgeError.blockTableMismatch }
        return bytes
    }

    private static func product<S: Sequence>(_ values: S) throws -> Int where S.Element == Int {
        var result = 1
        for value in values {
            guard value > 0 else { throw PagedKVContiguousCacheBridgeError.blockTableMismatch }
            let (next, overflow) = result.multipliedReportingOverflow(by: value)
            guard !overflow else { throw PagedKVContiguousCacheBridgeError.blockTableMismatch }
            result = next
        }
        return result
    }
}

extension PagedKVRuntimeContiguousCacheBridge: ContinuousBatchRetainedCacheBridge {}

/// SPEC-039 / SPEC-038 Increment 1 runtime bridge.
///
/// This backend is installable only after the attach gate has separately
/// measured the runtime identity and validated the model's cache topology.
/// Shape and dtype of one recurrent-state slot, checked without reading
/// tensor data.
struct RecurrentStateSlotLayout: Equatable, Sendable {
    let shape: [Int]
    let dtype: DType
}

/// The recurrent state shape is an exact model-topology contract, not a
/// property inferred from whichever Mamba slots happened to be populated.
/// Qwen-family Mamba layers retain convolution and SSM state; LFM2.5 short
/// convolution layers retain only their convolution history.
enum PagedKVRecurrentStateLayout: Equatable, Sendable {
    case mambaTwoSlot
    case lfm25ShortConvOneSlot
    /// Qwen4-Exp (`qwen4_exp`): every gated-delta layer keeps `MambaCache`'s
    /// two float slots (conv, recurrent state), except the PLE layers
    /// (`ple_layer_ids`, here 0-based decoder indices), whose
    /// `ArraysCache(size: 4)` adds the PLE short-conv state (float, slot 2)
    /// and the n-gram history (integer token ids XOR eos, slot 3).
    case qwen4ExpPLEFourSlot(pleLayers: [Int])
    /// Inkling 2 (`inkling2_loop`, #2505): every layer visit's convolution
    /// tails, one `ArraysCache(size: 4)` of float32 `[1, 3, C]` slots (key,
    /// value, attention-output and MLP-output convolutions), the recurrent
    /// half of the visit in the flat cache layout (`PagedKVInkling2Layout`).
    case inkling2ConvTailFourSlot

    /// Slots of an ordinary recurrent layer of this layout.
    var slotCount: Int {
        switch self {
        case .mambaTwoSlot, .qwen4ExpPLEFourSlot: 2
        case .lfm25ShortConvOneSlot: 1
        case .inkling2ConvTailFourSlot: 4
        }
    }

    /// Slots of decoder layer `layer`'s recurrent cache.
    func slotCount(layer: Int) -> Int {
        if case .qwen4ExpPLEFourSlot(let pleLayers) = self, pleLayers.contains(layer) { return 4 }
        return slotCount
    }

    /// The slots of `layer` that hold integer token ids, exactly; every
    /// other slot is floating point.
    func integerSlots(layer: Int) -> Set<Int> {
        if case .qwen4ExpPLEFourSlot(let pleLayers) = self, pleLayers.contains(layer) { return [3] }
        return []
    }

    /// An empty recurrent cache of the class the model builds for `layer`.
    func makeRecurrentCache(layer: Int) -> ArraysCache {
        switch self {
        case .inkling2ConvTailFourSlot:
            ConvolutionTailCache(size: 4)
        default:
            slotCount(layer: layer) == 4 ? ArraysCache(size: 4) : MambaCache()
        }
    }

    /// Whether `slot` of `layer` may be installed: rank >= 2, one row,
    /// positive dimensions, and a float dtype, or an integer one for the
    /// layout's integer slots.
    func slotIsValid(_ slot: RecurrentStateSlotLayout, index: Int, layer: Int) -> Bool {
        let dtypes: [DType] = integerSlots(layer: layer).contains(index)
            ? [.int32, .int64, .uint32]
            : [.float16, .bfloat16, .float32]
        return slot.shape.count >= 2
            && slot.shape[0] == 1
            && slot.shape.allSatisfy { $0 > 0 }
            && dtypes.contains(slot.dtype)
    }

    /// The one-slot LFM2.5 topology ModelRuntime must verify before passing
    /// `.lfm25ShortConvOneSlot` into this bridge.
    static let lfm25ExpectedCacheKinds: [PagedKVSharedForwardBackend.CacheKind] = (0..<40).map {
        ($0 - 2).isMultiple(of: 4) ? .pagedAttention : .recurrentMamba
    }
}

/// Inkling 2 (`inkling2_loop`, #2505) in the paged batch: the model builds
/// one `CacheList(attention, ArraysCache(4))` per layer visit (48 for Mini:
/// the core layers run `num_passes` times, each pass with its own caches).
/// The batch keeps the flat layout, each visit's attention cache followed by
/// its convolution tails, so attention pages (keep-0 sliding window on local
/// layers, full history on global ones) and the tails are per-row recurrent
/// state (`PagedKVRecurrentStateLayout.inkling2ConvTailFourSlot`). The model
/// reads either layout (`Inkling2Model.flatCacheLayout`).
struct PagedKVInkling2Layout: Equatable, Sendable {
    let expectedCacheKinds: [PagedKVSharedForwardBackend.CacheKind]

    /// From the checkpoint `config.json` (its `text_config`); nil unless it
    /// is a fixed-loop `inkling2_loop` text config this layout covers.
    init?(config: [String: Any]) {
        guard let text = config["text_config"] as? [String: Any],
              text["model_type"] as? String == "inkling2_loop_text",
              let layers = Self.integer(text["num_hidden_layers"]), layers > 0,
              let window = Self.integer(text["sliding_window_size"]), window > 0,
              let local = text["local_layer_ids"] as? [Any]
        else { return nil }
        let localLayers = local.compactMap(Self.integer)
        guard localLayers.count == local.count,
              localLayers.allSatisfy({ (0 ..< layers).contains($0) })
        else { return nil }
        var visits = Array(0 ..< layers)
        if let loop = text["loop_config"] as? [String: Any] {
            guard (loop["is_varloop"] as? Bool ?? false) == false,
                  let start = Self.integer(loop["core_start"]),
                  let end = Self.integer(loop["core_end"]),
                  let passes = Self.integer(loop["num_passes"]),
                  0 <= start, start < end, end <= layers, passes >= 1
            else { return nil }
            let core = Array(start ..< end)
            visits = Array(0 ..< start) + Array(repeating: core, count: passes).flatMap { $0 }
                + Array(end ..< layers)
        }
        let localSet = Set(localLayers)
        expectedCacheKinds = visits.flatMap { layer -> [PagedKVSharedForwardBackend.CacheKind] in
            [localSet.contains(layer) ? .slidingWindow(windowTokens: window) : .pagedAttention, .recurrentMamba]
        }
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, String(cString: number.objCType) != "c" else { return nil }
        let double = number.doubleValue
        guard double.rounded() == double else { return nil }
        return Int(exactly: double)
    }

    /// Whether `cache` is a visit's convolution tails: a plain `ArraysCache`,
    /// or the fork's `ConvolutionTailCache` (an `ArraysCache` that can also
    /// record a speculative round; outside a round it is a plain one).
    static func isPlainConvolutionTails(_ cache: KVCache) -> Bool {
        type(of: cache) == ArraysCache.self || type(of: cache) == ConvolutionTailCache.self
    }

    /// `caches` with every Inkling visit `CacheList(attention, ArraysCache)`
    /// unwrapped into its two children; every other cache unchanged. Only a
    /// keep-0 `RotatingKVCache` or a `KVCacheSimple` beside a plain
    /// `ArraysCache` or `ConvolutionTailCache` is a visit (DeepSeek's pool
    /// lists are not).
    static func flattened(_ caches: [KVCache]) -> [KVCache] {
        caches.flatMap { cache -> [KVCache] in
            guard let list = cache as? CacheList else { return [cache] }
            var leaves: [KVCache] = []
            list.mapChildren { leaves.append($0); return $0 }
            guard leaves.count == 2,
                  isPlainConvolutionTails(leaves[1]),
                  leaves[0] is KVCacheSimple
                    || ((leaves[0] as? RotatingKVCache).map { $0.metaState.first == "0" } ?? false)
            else { return [cache] }
            return leaves
        }
    }
}

struct PagedKVMTPPackedCacheExerciseResult: Equatable {
    let batchOffsetsBeforeUpdate: [Int]
    let hostBatchOffsetsBeforeUpdate: [Int]?
    let batchOffsetsAfterUpdate: [Int]
    let hostBatchOffsetsAfterUpdate: [Int]?
    let returnedKeyShape: [Int]
    let rowOffsetsAfterUpdate: [Int]
    let rowStoredTokensAfterUpdate: [Int]
    let rowStateTokenCountsAfterUpdate: [Int]
    let batchTokenCountBeforeFinalize: Int
    let batchTokenCountAfterFinalize: Int
    let rowStateTokenCountsAfterFinalize: [Int]
    let maskShape: [Int]
    let maskValues: [Bool]
}

struct PagedKVMTPPackedCacheResolutionResult: Equatable {
    let rowOffsetsAfterStaging: [Int]
    let rowStoredTokensAfterStaging: [Int]
    let rowStateTokenCountsAfterStaging: [Int]
    let pendingInputCountsBeforeFinalize: [Int]
    let pendingProposalCountsBeforeFinalize: [Int]
    let pendingInputCountsAfterFacadeFinalize: [Int]
    let pendingProposalCountsAfterFacadeFinalize: [Int]
    let rowOffsetsAfterResolution: [Int]
    let rowStoredTokensAfterResolution: [Int]
    let rowStateTokenCountsAfterResolution: [Int]
    /// Each row's flattened keys then values after resolution.
    let rowStateValuesAfterResolution: [[Float]]
}

final class PagedKVSharedForwardBackend: ContinuousBatchSchedulerBackend, @unchecked Sendable {
    /// Legacy cache codecs serialize Qwen Mamba state as exactly two slots.
    /// LFM's typed one-slot layout is selected only through
    /// `recurrentStateLayout` at the ordinary-CB bridge boundary.
    static let mambaCacheSlotCount = PagedKVRecurrentStateLayout.mambaTwoSlot.slotCount

    /// SPEC-038 AC-26: a checkpoint is installable only if it covers exactly the
    /// model's recurrent layers, each with its verified state-slot count, and every
    /// slot is a single-row (batch 1) tensor of rank >= 2, floating point except
    /// the layout's integer slots (Qwen4-Exp's n-gram history). Recurrent layers
    /// of one slot count share one state layout, so every such layer must match
    /// the first; a layer that differs is corrupt or from another model.
    static func recurrentCheckpointLayoutIsValid(
        _ layouts: [Int: [RecurrentStateSlotLayout]],
        recurrentLayerIndices: [Int],
        stateLayout: PagedKVRecurrentStateLayout = .mambaTwoSlot
    ) -> Bool {
        guard !recurrentLayerIndices.isEmpty,
              Set(layouts.keys) == Set(recurrentLayerIndices)
        else { return false }
        var references: [Int: [RecurrentStateSlotLayout]] = [:]
        for layer in recurrentLayerIndices {
            guard let slots = layouts[layer],
                  slots.count == stateLayout.slotCount(layer: layer),
                  slots.enumerated().allSatisfy({ stateLayout.slotIsValid($1, index: $0, layer: layer) })
            else { return false }
            if let reference = references[slots.count] {
                guard slots == reference else { return false }
            } else {
                references[slots.count] = slots
            }
        }
        return true
    }

    enum CacheKind: Equatable, Sendable {
        case pagedAttention
        case recurrentMamba
        /// keep=0 sliding-window attention. Stored as full paged history, then
        /// presented to attention as the rotating-equivalent suffix — not a
        /// ring buffer, and not sink-token keep>0.
        case slidingWindow(windowTokens: Int)
        /// SPEC-039 v0.1.17 `glm5_next` sparse-attention layer: the MLA latent
        /// and the indexer's pooled keys (one per `kpool` tokens) paged on the
        /// row's one block table (`PagedMLALatentCache`).
        case pagedMLA(kpool: Int)
        /// Row-owned DeepSeek compressor plus window (and ratio-4 indexer).
        case deepseekV4Pool(ratio: Int, windowTokens: Int)
        /// MiniMax M3 block-sparse attention layer: attention K/V plus the
        /// lightning indexer's keys of the same tokens, all paged on the
        /// row's one block table (`PagedMiniMaxM3SparseCache`).
        case pagedIndexedKV
        /// Qwen4-Exp (`qwen4_exp`) QSA full-attention layer: attention K/V
        /// plus the QSA indexer's raw keys of the same tokens, all paged on
        /// the row's one block table (`PagedQwen4ExpSparseCache`).
        case pagedQwen4ExpKV

        var usesPagedKVCache: Bool {
            switch self {
            case .pagedAttention, .slidingWindow, .pagedMLA, .pagedIndexedKV, .pagedQwen4ExpKV: true
            case .recurrentMamba, .deepseekV4Pool: false
            }
        }

        var isPagedMLA: Bool {
            if case .pagedMLA = self { return true }
            return false
        }

        var isDeepseekV4Pool: Bool {
            if case .deepseekV4Pool = self { return true }
            return false
        }

        /// A per-row sparse layer whose attention K/V and indexer keys page
        /// together (MiniMax M3, Qwen4-Exp): three gathers per forward, the
        /// serial prefill stride, first-turn/cache-miss rows only.
        var isPagedIndexedKV: Bool { self == .pagedIndexedKV || self == .pagedQwen4ExpKV }

        var hasSlidingWindow: Bool {
            if case .slidingWindow = self { return true }
            return false
        }

        static func recognized(from cache: KVCache) -> CacheKind? {
            if let list = cache as? CacheList {
                var leaves: [KVCache] = []
                list.mapChildren { leaves.append($0); return $0 }
                guard let window = leaves.first as? RotatingKVCache,
                      let windowTokens = window.maxSize, windowTokens > 0,
                      window.metaState.first == "0",
                      leaves.count == 2 || leaves.count == 3,
                      let pool = leaves[1] as? DeepseekV4PoolCache,
                      pool.ratio == 4 || pool.ratio == 128,
                      leaves.count == (pool.ratio == 4 ? 3 : 2),
                      leaves.dropFirst().allSatisfy({ ($0 as? DeepseekV4PoolCache)?.ratio == pool.ratio })
                else { return nil }
                return .deepseekV4Pool(ratio: pool.ratio, windowTokens: windowTokens)
            }

            if let latent = cache as? any GLM5NextLatentCache {
                guard latent.kpool >= 1 else { return nil }
                return .pagedMLA(kpool: latent.kpool)
            }
            if cache is any MiniMaxM3SparseCache { return .pagedIndexedKV }
            if cache is any Qwen4ExpSparseCache { return .pagedQwen4ExpKV }
            if cache is KVCacheSimple { return .pagedAttention }
            if cache is MambaCache { return .recurrentMamba }
            // Qwen4-Exp PLE layers keep a plain four-slot `ArraysCache`; the
            // model's verified recurrent layout carries its slot count.
            // Inkling 2's convolution tails are a `ConvolutionTailCache`.
            if PagedKVInkling2Layout.isPlainConvolutionTails(cache) { return .recurrentMamba }
            if cache is RotatingKVCache {
                guard let window = cache.maxSize, window > 0 else { return nil }
                // RotatingKVCache.metaState is [keep, maxSize, step, offset, idx].
                // keep>0 preserves a sink-token prefix the windowed full-history
                // mask does not reconstruct.
                guard cache.metaState.first == "0" else { return nil }
                return .slidingWindow(windowTokens: window)
            }
            return nil
        }

        static func kinds(from caches: [KVCache]) -> [CacheKind]? {
            guard !caches.isEmpty else { return nil }
            var kinds: [CacheKind] = []
            kinds.reserveCapacity(caches.count)
            for cache in caches {
                guard let kind = recognized(from: cache) else { return nil }
                kinds.append(kind)
            }
            return kinds.contains(where: { $0.usesPagedKVCache || $0.isDeepseekV4Pool }) ? kinds : nil
        }
    }

    private struct RowState {
        var caches: [KVCache]
        var state: LMOutput.State?
        /// Hybrid rows: where the last ordinary decode window left the
        /// recurrent state, plus the stop-boundary checkpoints taken inside it.
        var recurrentWindow: RecurrentWindowRecord? = nil
    }

    /// A multi-step window runs every row for all of its steps, so a row that
    /// stops mid-window ends it with recurrent state past its stop. Paged KV
    /// is trimmed back at terminal; recurrent state cannot be, so the window
    /// keeps the row's state at the stop step and the step after (the
    /// model-stop and request-stop covered lengths, SPEC-038 FR-CB4/AC-26).
    private struct RecurrentWindowRecord {
        /// Tokens the row's recurrent state covers after the window.
        let endTokenCount: Int
        /// The row's recurrent state arrays after the window. Any later
        /// forward replaces them, which retires this record. Held strongly so
        /// a replacement array can never reuse their identity.
        let endState: [MLXArray]
        let checkpoints: [RecurrentStateCheckpoint]
    }

    private struct DecodeSession {
        let id = UUID()
        var requestIDs: [String]
        var batchedCaches: [PagedKVSharedLayerBatch]
        var compiledCaches: [KVCache]
        var compiledStep: CompiledDecodeStep?
    }

    private struct NativeMTPPendingTargetState {
        let lastHidden: MLXArray
        let sharedKV: [String: (MLXArray, MLXArray)]
        let queryOffset: Int
        let positionDeltas: MLXArray?

        init(_ state: MTPPackedVerificationRowState) {
            self.lastHidden = state.lastHidden
            self.sharedKV = state.sharedKV
            self.queryOffset = state.queryOffset
            self.positionDeltas = state.positionDeltas
        }

        init(
            lastHidden: MLXArray,
            sharedKV: [String: (MLXArray, MLXArray)] = [:],
            queryOffset: Int,
            positionDeltas: MLXArray? = nil
        ) {
            self.lastHidden = lastHidden
            self.sharedKV = sharedKV
            self.queryOffset = queryOffset
            self.positionDeltas = positionDeltas
        }
    }

    private struct NativeMTPPendingTransaction {
        let proposalTokenCount: Int
        /// Target token already sampled from the fully committed prompt and
        /// evaluated as the first column of this verification round.
        let currentToken: Int
        let targetState: NativeMTPPendingTargetState
        /// Proposal IDs verified this round; the accepted prefix advances the
        /// drafter at finalize.
        let proposalTokens: [Int]
        let layers: [NativeMTPPendingLayerResolution]
        /// The staged binding and committed KV count from verify; finalize
        /// derives the committed table from them to re-record the row.
        let stagedBinding: PagedKVStorageBinding
        let committedKVTokenCount: Int
    }

    private let container: ModelContainer
    private let drafterContainer: MTPDrafterContainer?
    private let blockSizeTokens: Int
    private let maxPhysicalBlocks: Int
    private let poolEpoch: Int
    let cacheKinds: [CacheKind]
    let recurrentStateLayout: PagedKVRecurrentStateLayout
    private let contiguousCacheBridge: (any PagedKVRuntimeCacheBridge)?
    /// When true, lockstep decode reuses a compiled `[B, 1]` graph over batched
    /// contiguous KV. Tests keep the default off so fake models are not traced.
    let compiledDecode: Bool
    /// SPEC-001-R018: the owning runtime's GPU turn; nil outside a runtime.
    let gpuTurnParticipant: GPUTurnParticipant?
    /// The served model is a hybrid Qwen mixture-of-experts model
    /// (`ModelRuntime.promptChunkFamilyIsHybridQwenMoE`). Its cache kinds
    /// match the dense hybrid Qwen, so the family rides here; it selects the
    /// 2048-token prompt chunk and the 512-sized idle prefill cohort
    /// (SPEC-038 FR-CB2).
    let isHybridQwenMoE: Bool
    private let lock = NSLock()
    /// Holders of this backend's target `container.perform` (exclusive, so
    /// at most one). Every MLX evaluation of the native-MTP round runs
    /// inside one: forwards, sampling, drafter state, lab digests.
    private var targetLockHolders = 0

    fileprivate func enterTargetLock() {
        lock.lock()
        targetLockHolders += 1
        lock.unlock()
    }

    fileprivate func exitTargetLock() {
        lock.lock()
        targetLockHolders -= 1
        lock.unlock()
    }

    /// Fails closed when a native-MTP helper that evaluates MLX arrays runs
    /// outside the target container's lock, where it could evaluate
    /// concurrently with a forward on the shared container.
    func requireTargetLockHeld(_ site: String) throws {
        lock.lock()
        let held = targetLockHolders > 0
        lock.unlock()
        guard held else {
            try? FileHandle.standardError.write(contentsOf: Data(
                "event=native_mtp_target_lock_not_held site=\(site)\n".utf8
            ))
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_target_lock_not_held")
        }
    }

    #if DEBUG
    /// Runs `body` holding this backend's target lock, for tests.
    func withTargetLockForTest<R: Sendable>(_ body: @Sendable () throws -> R) async throws -> R {
        try await container.perform { _ in
            self.enterTargetLock(); defer { self.exitTargetLock() }
            return try body()
        }
    }
    #endif
    private var rows: [String: RowState] = [:]
    /// One decode session per small-M route (SPEC-038 FR-CB9 v0.3.61): in a
    /// `mixed` process the scheduler alternates the two route groups, and
    /// each keeps its own packed batch and compiled step instead of
    /// repacking every window. A request's route never changes, so a row
    /// rides at most one of them, and the routes' rows together hold no
    /// more K/V than one session over all of them.
    private var decodeSessions: [SmallMRoute: DecodeSession] = [:]
    /// Sessions dropped off the model container (`finish`, the native-MTP
    /// verify entry) whose rows may still ride their buffers. The next
    /// container caller releases them (`releaseRetiredDecodeSessions`).
    private var retiredDecodeSessions: [DecodeSession] = []
    private var nativeMTPPendingTransactions: [String: NativeMTPPendingTransaction] = [:]
    /// Row-owned drafter state. Only prompt prefill and a committed finalize
    /// change it, so an aborted or cancelled round leaves the pre-round
    /// state in place.
    private var nativeMTPDrafterStates: [String: MTPDrafterState] = [:]
    /// Each row's next depth-one proposal, read back with the round that
    /// produced it so proposal needs no GPU work.
    private var nativeMTPDrafterSeedTokens: [String: Int] = [:]
    /// Committed (sampled token, target hidden state) pairs a native row
    /// produced while riding the ordinary forward at load-gate depth zero, in
    /// order. They are exactly the columns a depth-zero native finalize would
    /// have fed the drafter, and are flushed into it with one packed advance
    /// only before the row's next proposal, or at a keyed normal terminal when
    /// at most `nativeMTPTerminalFlushMaxColumns` are buffered (SPEC-048
    /// MTP-6, R009 0.1.119). A held row that finishes with more never advances
    /// its drafter and retains no head, so the gate adds no drafter forward to
    /// the shared ordinary rounds (SPEC-048 R015 gated cells). Each column is
    /// one token and its own copied `[1, 1, hidden]` row, never a view of the
    /// batch output. A row holds at most `nativeMTPDrafterColumnCap` columns:
    /// a held row about to pass it catches its drafter up early, before its
    /// next ordinary window. A prompt-free drafter buffers none: its held
    /// rows go straight to the state a flush would give them
    /// (`storePromptFreeHeldDrafterState`).
    private var nativeMTPPendingDrafterColumns: [String: [(token: Int, hidden: MLXArray)]] = [:]
    /// The output position just past a row's last buffered column, set when
    /// a window stores its columns (`replaceNativeMTPDrafterColumnToken`).
    private var nativeMTPPendingDrafterColumnEnd: [String: Int] = [:]
    /// SPEC-018 §3.12 (v0.3.30): a committed token the scheduler put in
    /// place of a sampled one before the window that sampled it stored its
    /// columns; applied when they are stored.
    private var nativeMTPDrafterColumnTokenOverrides: [String: (position: Int, token: Int)] = [:]
    /// SPEC-048-R009 (0.1.119): a native row's target hidden state from its
    /// terminal-token forward (`commitTerminalKV`), an owned `[1, 1, hidden]`
    /// copy at `position`, for the retained head (`snapshotNativeMTPDrafter`).
    private var nativeMTPTerminalHidden: [String: (position: Int, hidden: MLXArray)] = [:]
    /// Target visit indices a DSpark drafter (`Inkling2DSparkDraftModel`) asks
    /// the target to tap when `mtpEmitFlagKey` is set. Resolved once from
    /// `drafterContainer` and cached under `lock`.
    private var cachedNativeMTPTargetLayerIDs: [Int]?
    private var nativeMTPTargetLayerIDsResolved = false

    private func resolvedNativeMTPTargetLayerIDs() async -> [Int]? {
        lock.lock()
        let alreadyResolved = nativeMTPTargetLayerIDsResolved
        let cached = cachedNativeMTPTargetLayerIDs
        lock.unlock()
        if alreadyResolved { return cached }
        guard let drafterContainer else {
            lock.lock()
            nativeMTPTargetLayerIDsResolved = true
            cachedNativeMTPTargetLayerIDs = nil
            lock.unlock()
            return nil
        }
        let ids = await drafterContainer.perform { context in
            (context.model as? Inkling2DSparkDraftModel)?.targetLayerIds
        }
        lock.lock()
        cachedNativeMTPTargetLayerIDs = ids
        nativeMTPTargetLayerIDsResolved = true
        lock.unlock()
        return ids
    }

    private func currentNativeMTPTargetLayerIDs() -> [Int]? {
        lock.lock()
        defer { lock.unlock() }
        return cachedNativeMTPTargetLayerIDs
    }
    /// Far above the R015 cells' 512-token completions, so the cap never
    /// fires in a measured gated cell; it bounds the buffer's memory, which
    /// the paged-KV accounting does not see, for long held completions.
    static let defaultNativeMTPDrafterColumnCap = 1024
    /// SPEC-048 MTP-6 / R009 (0.1.119): the most buffered depth-zero columns
    /// a keyed terminal flushes into the retained head. The tail this flush
    /// exists for is the `remaining - 1` depth cap's final ordinary step (one
    /// column) or a short adaptation park; a flush of at most the deepest
    /// qualifiable depth's worth costs no more than one native round at that
    /// depth. A row the load gate held longer (a gated R015 cell holds all 512
    /// tokens) retains no head and runs no drafter forward, as before.
    static let nativeMTPTerminalFlushMaxColumns = NativeMTPAdaptationConfig.maximumQualifiedDepth
    let nativeMTPDrafterColumnCap: Int
    /// Most target tokens (rows x verify width) one packed native-MTP
    /// verification forward carries. Every quantized projection of that
    /// forward multiplies that many tokens, and MLX switches it from `qmv` to
    /// `qmm` at the projection's vector limit (`ContinuousBatchDecodeRouteBound`),
    /// so a larger round verifies in consecutive forwards and every row keeps
    /// the kernel route of its lone verification (SPEC-038 FR-CB2).
    let maxVerifyTokensPerForward: Int
    static let deviceVerifyTokenBound: Int = {
        let deviceBound = ContinuousBatchDecodeRouteBound.maxDecodeRowsPerForward(
            architecture: PagedKVVectorAttentionRoute.deviceArchitecture
        )
        #if MACPROVIDER_LAB_HARNESS
        // Lab measurement only, shared with the decode row bound override.
        return ProcessInfo.processInfo.environment["MACPROVIDER_LAB_DECODE_ROW_BOUND"]
            .flatMap { Int($0) }
            .flatMap { $0 >= 1 ? $0 : nil } ?? deviceBound
        #else
        return deviceBound
        #endif
    }()

    /// Consecutive packed-verify groups in packed-row order, each carrying at
    /// most `maxTokens` target tokens (rows x the group's widest row), and at
    /// least one row.
    /// Most tokens (rows x tokens per row) one shared `glm5_next` forward
    /// carries. The GLM-5-Next fused decode kernels and quantized projections
    /// keep a batched row bitwise equal to its serial decode only up to this
    /// many flattened tokens; past the core's `qmv` vector limit the
    /// projections switch to `qmm` and rows diverge (SPEC-038 FR-CB2).
    static let pagedMLAMaxFlattenedTokensPerForward = 8

    /// The flattened-token cap of a shared forward over these layers, or nil
    /// when only the device route bound applies. Qwen4-Exp
    /// (`pagedQwen4ExpKV`) decodes through its own fork kernels, not the
    /// GLM-5-Next fused ones, and its decode rows are verified bitwise up to
    /// the device bound, so its decode takes only the device bound.
    static func maxFlattenedTokensPerForward(cacheKinds: [CacheKind]) -> Int? {
        cacheKinds.contains(where: { $0.isPagedMLA || $0.isDeepseekV4Pool || $0 == .pagedIndexedKV })
            ? pagedMLAMaxFlattenedTokensPerForward : nil
    }

    /// The flattened-token cap of a shared prefill forward. Qwen4-Exp keeps
    /// the 8-token cap here, so each of its rows still prefills in its own
    /// forward (the path its CB parity is proven on); only its decode drops
    /// the cap.
    static func maxFlattenedPrefillTokensPerForward(cacheKinds: [CacheKind]) -> Int? {
        maxFlattenedTokensPerForward(cacheKinds: cacheKinds)
            ?? (cacheKinds.contains(.pagedQwen4ExpKV) ? pagedMLAMaxFlattenedTokensPerForward : nil)
    }

    /// Whether every row of a prefill group prefills in its own forward: no
    /// two-row shared forward fits under the flattened-token cap at the
    /// smallest chunk that may group (`glm5_next`: an 8-token cap against
    /// 144-token grouped chunks). On such a backend a native-MTP prompt row
    /// may join a ragged group (SPEC-038 v0.3.24 FR-CB2): it still prefills
    /// alone, on the serial path its drafter seeding is proven on.
    static func prefillsGroupedRowsAlone(cacheKinds: [CacheKind], minimumGroupedChunkTokens: Int) -> Bool {
        guard let cap = maxFlattenedPrefillTokensPerForward(cacheKinds: cacheKinds) else { return false }
        let (tokens, overflow) = max(1, minimumGroupedChunkTokens).multipliedReportingOverflow(by: 2)
        return overflow || tokens > cap
    }

    /// Rows one decode forward may carry beyond the device route bound
    /// (`pagedMLA`: `pagedMLAMaxFlattenedTokensPerForward`); nil when only the
    /// device bound applies. The scheduler splits larger decode steps.
    let maxDecodeRowsPerForward: Int?
    /// Closed backend capability for sharing one ragged target-prefill
    /// forward between native-MTP and ordinary rows. Qwen3.5/3.6 emits
    /// independently sliceable `[B, L, H]` prompt hidden states; other
    /// adapters retain the equal-offset veto unless their grouped rows run
    /// alone under the existing flattened-token rule.
    let nativeMTPPromptRowsJoinRaggedPrefill: Bool

    /// Whether native verification attends each column as its decode step
    /// (`PagedKVBatchLayerCache.columnExactVerification`): Gemma 4 only.
    let nativeMTPColumnExactVerification: Bool

    static func verifiesColumnsAsDecode(familyAdapter: String?) -> Bool {
        familyAdapter == NativeMTPAdmissionSidecar.gemma4MTPFamilyAdapter
    }

    static func supportsNativeMTPPromptRowsInRaggedPrefill(familyAdapter: String?) -> Bool {
        familyAdapter == "qwen3_5_mtp_v1"
    }

    /// Prompt columns this backend's native-MTP drafter prefills, the last
    /// this many, or nil for the whole prompt. The GLM-5-Next head prefills
    /// its default window (NoPE attention, so no absolute positions); the
    /// scheduler skips drafter work on chunks wholly before it.
    let nativeMTPDrafterPromptWindow: Int?

    static func drafterPromptWindow(familyAdapter: String?) -> Int? {
        familyAdapter == NativeMTPStagedRoundBytes.glm5NextFamilyAdapter
            ? GLM5NextMTPDraftModel.defaultPromptWindow
            : nil
    }

    /// The flattened-token cap `sharedForwardFits` applies to a prefill group.
    let prefillForwardTokenCap: Int?

    /// Whether `rows` chunks of `tokensPerRow` tokens fit one shared forward
    /// under `cap` (`prefillForwardTokenCap` or `maxDecodeRowsPerForward`).
    func sharedForwardFits(rows: Int, tokensPerRow: Int, cap: Int?) -> Bool {
        guard let cap else { return true }
        let (tokens, overflow) = rows.multipliedReportingOverflow(by: tokensPerRow)
        return !overflow && tokens <= cap
    }

    static func verifyGroups(widths: [Int], maxTokens: Int) -> [Range<Int>] {
        var groups: [Range<Int>] = []
        var start = 0
        var widest = 0
        for (index, width) in widths.enumerated() {
            let candidate = max(widest, width)
            if index > start, candidate * (index - start + 1) > maxTokens {
                groups.append(start ..< index)
                start = index
                widest = width
            } else {
                widest = candidate
            }
        }
        if start < widths.count { groups.append(start ..< widths.count) }
        return groups
    }
    /// oMLX fused_batch.advance groups equal draft depths before verification.
    /// Keep every row's real width and the vector-kernel token cap. MTP-7
    /// requires oldest-ready rows first, so cohorts stop at a width change
    /// instead of moving a later compatible row ahead of an older row.
    static func packedVerifyGroups(widths: [Int], maxTokens: Int) -> [[Int]] {
        var groups: [[Int]] = []
        var start = 0
        while start < widths.count {
            let width = widths[start]
            // Division avoids overflow even for an unbounded test limit.
            // An individually wider row still runs alone, as before.
            let rowLimit = max(1, maxTokens / max(1, width))
            var end = start + 1
            while end < widths.count, end - start < rowLimit, widths[end] == width {
                end += 1
            }
            groups.append(Array(start..<end))
            start = end
        }
        return groups
    }

    private var activeOperations = 0
    private var cancelRequested = false
    /// Set once a ragged prefill forward attended outside
    /// `PagedKVBatchLayerCache.updateAndAttend` (a model that calls SDPA
    /// itself). That forward's rows are failed before sampling; their
    /// attention depended on the group's padded key length. Later ragged
    /// groups take the serial path.
    private var raggedPrefillAttentionBypassed = false
    private var cancellationWaiters: [CheckedContinuation<Void, Never>] = []
    private var labNativeMTPNumericalOracle: NativeMTPLabNumericalOracle.Binding?
    #if DEBUG || MACPROVIDER_LAB_HARNESS
    private var labNativeMTPStateDigestObserver: NativeMTPStateDigestObserver?
    private var nativeMTPDrafterRecomputeDigests: [String: String] = [:]
    private var labNativeMTPCommittedPrefixTokens: [String: [Int]] = [:]
    private var labNativeMTPCommittedPrefixHidden: [String: [MLXArray]] = [:]
    private var labNativeMTPCommittedPrefixTargetBonus: [String: Int] = [:]
    private var labNativeMTPPrefixPositionDeltasUnsupported: Set<String> = []
    private var labNativeMTPLastFinalizeRecomputePrefixTokens: [String: Int] = [:]
    private var labNativeMTPNextRound: [String: Int] = [:]
    #endif

    init(
        container: ModelContainer,
        blockSizeTokens: Int,
        maxPhysicalBlocks: Int,
        poolEpoch: Int,
        layerCount: Int,
        cacheKinds: [CacheKind]? = nil,
        recurrentStateLayout: PagedKVRecurrentStateLayout = .mambaTwoSlot,
        contiguousCacheBridge: (any PagedKVRuntimeCacheBridge)? = nil,
        compiledDecode: Bool = false,
        drafterContainer: MTPDrafterContainer? = nil,
        nativeMTPFamilyAdapter: String? = nil,
        nativeMTPDrafterColumnCap: Int = PagedKVSharedForwardBackend.defaultNativeMTPDrafterColumnCap,
        maxVerifyTokensPerForward: Int? = nil,
        gpuTurnParticipant: GPUTurnParticipant? = nil,
        isHybridQwenMoE: Bool = false
    ) {
        self.container = container
        self.gpuTurnParticipant = gpuTurnParticipant
        self.isHybridQwenMoE = isHybridQwenMoE
        self.drafterContainer = drafterContainer
        self.nativeMTPPromptRowsJoinRaggedPrefill = Self.supportsNativeMTPPromptRowsInRaggedPrefill(
            familyAdapter: nativeMTPFamilyAdapter
        )
        self.nativeMTPColumnExactVerification = Self.verifiesColumnsAsDecode(familyAdapter: nativeMTPFamilyAdapter)
        self.nativeMTPDrafterPromptWindow = Self.drafterPromptWindow(
            familyAdapter: nativeMTPFamilyAdapter
        )
        self.nativeMTPDrafterColumnCap = max(1, nativeMTPDrafterColumnCap)
        let resolvedKinds = (cacheKinds?.isEmpty == false)
            ? cacheKinds!
            : Array(repeating: CacheKind.pagedAttention, count: max(1, layerCount))
        let flattenedCap = Self.maxFlattenedTokensPerForward(cacheKinds: resolvedKinds)
        self.maxVerifyTokensPerForward = min(
            max(1, maxVerifyTokensPerForward ?? Self.deviceVerifyTokenBound),
            flattenedCap ?? Int.max
        )
        self.maxDecodeRowsPerForward = flattenedCap
        self.prefillForwardTokenCap = Self.maxFlattenedPrefillTokensPerForward(cacheKinds: resolvedKinds)
        self.blockSizeTokens = blockSizeTokens
        self.maxPhysicalBlocks = maxPhysicalBlocks
        self.poolEpoch = poolEpoch
        self.cacheKinds = resolvedKinds
        self.recurrentStateLayout = recurrentStateLayout
        self.contiguousCacheBridge = contiguousCacheBridge
        self.compiledDecode = compiledDecode
    }

    /// Descriptor-sourced convenience initializer. Kept for existing production and test
    /// call sites that still build a full `PagedKVDescriptor`; forwards only the three
    /// primitive fields this backend actually reads. NOT used by the load-time probe seam,
    /// which never constructs a `PagedKVDescriptor` (that memberwise init is internal to
    /// `MacProviderCore` and invisible from this module).
    convenience init(
        container: ModelContainer,
        descriptor: PagedKVDescriptor,
        layerCount: Int,
        cacheKinds: [CacheKind]? = nil,
        recurrentStateLayout: PagedKVRecurrentStateLayout = .mambaTwoSlot,
        contiguousCacheBridge: (any PagedKVRuntimeCacheBridge)? = nil,
        compiledDecode: Bool = false,
        drafterContainer: MTPDrafterContainer? = nil,
        nativeMTPFamilyAdapter: String? = nil,
        nativeMTPDrafterColumnCap: Int = PagedKVSharedForwardBackend.defaultNativeMTPDrafterColumnCap,
        maxVerifyTokensPerForward: Int? = nil,
        gpuTurnParticipant: GPUTurnParticipant? = nil,
        isHybridQwenMoE: Bool = false
    ) {
        self.init(
            container: container,
            blockSizeTokens: descriptor.blockSizeTokens,
            maxPhysicalBlocks: descriptor.maxPhysicalBlocks,
            poolEpoch: descriptor.poolEpoch,
            layerCount: layerCount,
            cacheKinds: cacheKinds,
            recurrentStateLayout: recurrentStateLayout,
            contiguousCacheBridge: contiguousCacheBridge,
            compiledDecode: compiledDecode,
            drafterContainer: drafterContainer,
            nativeMTPFamilyAdapter: nativeMTPFamilyAdapter,
            nativeMTPDrafterColumnCap: nativeMTPDrafterColumnCap,
            maxVerifyTokensPerForward: maxVerifyTokensPerForward,
            gpuTurnParticipant: gpuTurnParticipant,
            isHybridQwenMoE: isHybridQwenMoE
        )
    }

    func prefill(rows inputs: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        guard beginOperation() else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_backend_cancelled")
        }
        defer { endOperation() }
        let targetLayerIDs = inputs.contains(where: \.nativeMTPPromptPrefill)
            ? await resolvedNativeMTPTargetLayerIDs()
            : nil
        CBTrace.logPreparation(
            nil,
            "prefill_group_begin rows=\(inputs.count) ids=\(inputs.map(\.requestID).joined(separator: ",")) offsets=\(inputs.map(\.promptTokenOffset).map(String.init).joined(separator: ",")) chunks=\(inputs.map { $0.promptTokens.count }.map(String.init).joined(separator: ","))"
        )
        let outputs = try await container.perform(nonSendable: inputs) { context, inputs in
            self.enterTargetLock(); defer { self.exitTargetLock() }
            self.releaseRetiredDecodeSessions()
            // SPEC-001-R018: a shared [B, L] forward (one chunk per row) is one
            // GPU turn; the per-row path below takes one turn per row's chunk.
            let gpuTurn = self.gpuTurnParticipant.map(GPUTurnScope.init)
            defer { gpuTurn?.close() }
            let raggedOffsets = Self.hasRaggedPromptOffsets(inputs)
            if Self.canSharePrefillForward(
                inputs,
                nativeMTPPromptRowsJoinRaggedPrefill: self.nativeMTPPromptRowsJoinRaggedPrefill
            ),
               self.sharedForwardFits(
                   rows: inputs.count, tokensPerRow: inputs[0].promptTokens.count, cap: self.prefillForwardTokenCap
               ),
               !raggedOffsets || self.supportsRaggedPrefillOffsets,
               !self.prefillsRowsAlone {
                gpuTurn?.begin(.prefillChunk(tokens: inputs.reduce(0) { $0 + $1.promptTokens.count }))
                let rowStates = inputs.map {
                    self.rowState(
                        for: $0.requestID,
                        binding: $0.binding,
                        initialOffset: $0.committedKVTokenCount
                    )
                }
                // Generic LMOutput.State cannot be split safely by row. The
                // supported paged and hybrid runtimes keep recurrent state in
                // their cache layers; any backend-level state uses the proven
                // serial fallback instead.
                if rowStates.allSatisfy({ $0.state == nil }),
                   let batchedCaches = self.makeBatchedCachesIfCompatible(
                       from: rowStates.map(\.caches),
                       raggedPrefill: raggedOffsets
                   ) {
                    let cachesAsKV = batchedCaches.map(\.cache)
                    let chunkLength = inputs[0].promptTokens.count
                    let prompt = MLXArray(
                        inputs.flatMap(\.promptTokens).map(Int32.init)
                    ).reshaped([inputs.count, chunkLength])
                    let text = LMInput.Text(tokens: prompt)
                    // Native rows join the same [B, L] forward as their
                    // ordinary peers, so every row's target state matches the
                    // MTP-disabled run of this group. The emit flag only adds
                    // the prompt hidden states the drafters are seeded from.
                    let hasNativeRows = inputs.contains(where: \.nativeMTPPromptPrefill)
                    var sharedState: LMOutput.State?
                    if hasNativeRows {
                        var emit = LMOutput.State()
                        emit[mtpEmitFlagKey] = true
                        if let targetLayerIDs { emit[mtpTargetLayerIdsKey] = targetLayerIDs }
                        sharedState = emit
                    }
                    let output = try withPreparedCache(cachesAsKV, lengths: text.sequenceLengths) {
                        try SmallMRouteScope.build { context.model(text, cache: cachesAsKV, state: sharedState) }
                    }
                    let promptHidden = hasNativeRows
                        ? Self.sharedPrefillPromptHidden(output.state, rows: inputs.count, chunkLength: chunkLength)
                        : nil
                    // A ragged forward that attended outside the per-row
                    // path is rejected before anything is sampled or
                    // committed; its rows fail below.
                    let attentionBypassed = raggedOffsets
                        && self.noteRaggedPrefillAttentionBypass(batchedCaches)
                    if !attentionBypassed,
                       hasNativeRows ? promptHidden != nil : output.state == nil,
                       Self.hasValidBatchState(batchedCaches) {
                        let sampledTokens: [Int]?
                        if inputs.contains(where: \.sampleFirstToken) {
                            #if DEBUG || MACPROVIDER_LAB_HARNESS
                            if ContinuousBatchLabFirstTokenLogits.enabled {
                                let sampling = inputs.indices.filter { inputs[$0].sampleFirstToken }
                                ContinuousBatchLabFirstTokenLogits.log(
                                    requestIDs: sampling.map { inputs[$0].requestID },
                                    promptTokenCounts: sampling.map { inputs[$0].targetKVTokenCount },
                                    logits: output.logits[0..., -1, 0...][MLXArray(sampling.map(Int32.init))])
                            }
                            #endif
                            sampledTokens = ContinuousBatchRowSampler.sample(
                                logits: output.logits[0..., -1, 0...],
                                rows: inputs.map(Self.samplerRow)
                            ).asArray(Int.self)
                            guard sampledTokens?.count == inputs.count else {
                                throw ContinuousBatchSchedulerError.unsupported(
                                    "continuous_batching_invalid_logits_shape"
                                )
                            }
                            for (index, input) in inputs.enumerated() where input.sampleFirstToken {
                                self.labCaptureTargetLogits(
                                    requestID: input.requestID, position: input.samplerStep,
                                    tokenIDs: [sampledTokens![index]],
                                    logits: output.logits[index, -1, 0...].reshaped(1, -1))
                            }
                        } else {
                            sampledTokens = nil
                        }
                        eval(cachesAsKV)
                        batchedCaches.forEach { $0.syncRowsFromBatch() }
                        for (index, input) in inputs.enumerated() {
                            try self.setRowState(rowStates[index], for: input.requestID, binding: input.binding)
                        }
                        var drafterFailures = Set<Int>()
                        if let promptHidden {
                            for (index, input) in inputs.enumerated() where input.nativeMTPPromptPrefill {
                                do {
                                    try await self.seedNativeMTPDrafterFromPrefill(
                                        targetModel: context.model,
                                        input: input,
                                        targetHidden: promptHidden.take(MLXArray([Int32(index)]), axis: 0),
                                        positionDeltas: nil,
                                        sampledToken: input.sampleFirstToken ? sampledTokens?[index] : nil
                                    )
                                } catch {
                                    // The shared target forward stays committed
                                    // for every peer; only this row fails.
                                    ContinuousBatchingPolicy.logPrefillFailed(error)
                                    self.removeRowState(for: input.requestID)
                                    drafterFailures.insert(index)
                                }
                            }
                        }
                        self.invalidateDecodeSession(containingAnyOf: inputs.map(\.requestID))
                        CBTrace.log(nil, "prefill_shared rows=\(inputs.count) chunk=\(chunkLength) ragged=\(raggedOffsets)")
                        return inputs.enumerated().map { index, input in
                            drafterFailures.contains(index)
                                ? ContinuousBatchPrefillOutput(
                                    requestID: input.requestID,
                                    failureCode: "continuous_batching_prefill_failed"
                                )
                                : ContinuousBatchPrefillOutput(
                                    requestID: input.requestID,
                                    sampledToken: input.sampleFirstToken ? sampledTokens?[index] : nil
                                )
                        }
                    }
                    // Backend-level LMOutput.State cannot be split safely by
                    // row. The speculative batched caches have not been synced
                    // back, so discard them and use the isolated serial path.
                    // A ragged group is different: each row's paged cache took
                    // its chunk in place during the forward, so a serial retry
                    // would append the chunk twice. Fail those rows instead
                    // (also when the forward bypassed per-row attention).
                    if raggedOffsets {
                        for input in inputs {
                            self.removeRowState(for: input.requestID)
                        }
                        self.invalidateDecodeSession(containingAnyOf: inputs.map(\.requestID))
                        return inputs.map {
                            ContinuousBatchPrefillOutput(
                                requestID: $0.requestID,
                                failureCode: "continuous_batching_prefill_failed"
                            )
                        }
                    }
                }
            }

            var outputs: [ContinuousBatchPrefillOutput] = []
            outputs.reserveCapacity(inputs.count)
            for input in inputs {
                do {
                    var state = self.rowState(
                        for: input.requestID,
                        binding: input.binding,
                        initialOffset: input.committedKVTokenCount
                    )
                    var sampledToken: Int?
                    if !input.promptTokens.isEmpty {
                        gpuTurn?.yield(.prefillChunk(tokens: input.promptTokens.count))
                        let prompt = MLXArray(input.promptTokens.map(Int32.init))
                            .reshaped([1, input.promptTokens.count])
                        let text = LMInput.Text(tokens: prompt)
                        var modelState = state.state
                        if input.nativeMTPPromptPrefill {
                            modelState = modelState ?? LMOutput.State()
                            modelState?[mtpEmitFlagKey] = true
                            if let targetLayerIDs { modelState?[mtpTargetLayerIdsKey] = targetLayerIDs }
                        }
                        // Wide prefill (#2451): the row's balanced chunks as
                        // exact slices of this one forward.
                        if let slices = input.prefillSliceTokens {
                            modelState = modelState ?? LMOutput.State()
                            modelState?[glm5NextPrefillSlicesKey] = slices
                        }
                        let output = try withPreparedCache(state.caches, lengths: text.sequenceLengths) {
                            try SmallMRouteScope.build { context.model(text, cache: state.caches, state: modelState) }
                        }
                        // A model that ran the slices returns logits for its
                        // last slice only, or that slice's last rows (#2474);
                        // full-width logits mean it ran one plain forward,
                        // whose numerics differ: fail the row.
                        if let slices = input.prefillSliceTokens,
                           output.logits.dim(1) > slices[slices.count - 1] {
                            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_prefill_slices_not_run")
                        }
                        if input.sampleFirstToken {
                            #if DEBUG || MACPROVIDER_LAB_HARNESS
                            if ContinuousBatchLabFirstTokenLogits.enabled {
                                ContinuousBatchLabFirstTokenLogits.log(
                                    requestIDs: [input.requestID],
                                    promptTokenCounts: [input.targetKVTokenCount],
                                    logits: output.logits[0..., -1, 0...])
                            }
                            #endif
                            sampledToken = ContinuousBatchRowSampler.sample(
                                logits: output.logits[0..., -1, 0...],
                                rows: [Self.samplerRow(input)]
                            ).asArray(Int.self).first
                            if let sampledToken {
                                self.labCaptureTargetLogits(
                                    requestID: input.requestID, position: input.samplerStep,
                                    tokenIDs: [sampledToken], logits: output.logits[0..., -1, 0...])
                                #if DEBUG || MACPROVIDER_LAB_HARNESS
                                if NativeMTPLabTokenTrace.enabled, input.samplerStep < NativeMTPLabTokenTrace.limit {
                                    let top = NativeMTPLabTokenTrace.topTwo(output.logits[0..., -1, 0...])[0]
                                    NativeMTPLabTokenTrace.write(requestID: input.requestID, path: "prefill", [.init(
                                        index: input.samplerStep, column: 0, width: input.promptTokens.count,
                                        source: "target", token: sampledToken, top1: top.top1, top2: top.top2,
                                        margin: top.margin, kvBefore: input.committedKVTokenCount,
                                        kvAfter: input.targetKVTokenCount
                                    )])
                                }
                                #endif
                            }
                        } else {
                            sampledToken = nil
                        }
                        if input.nativeMTPPromptPrefill {
                            guard let targetHidden = output.state?[mtpLastHiddenStatesKey] else {
                                throw ContinuousBatchSchedulerError.unsupported(
                                    "native_mtp_missing_prompt_hidden_state"
                                )
                            }
                            try await self.seedNativeMTPDrafterFromPrefill(
                                targetModel: context.model,
                                input: input,
                                targetHidden: targetHidden,
                                positionDeltas: output.state?[mtpPositionDeltasKey],
                                sampledToken: sampledToken,
                                sharedKV: output.state?[mtpSharedKVStatesKey]
                            )
                        }
                        // Earlier chunks evaluate only cache state. The final
                        // chunk also evaluates its sampled token, matching
                        // `TokenIterator.prepare` on the serial path.
                        eval(state.caches)
                        // The drafter emission is per-call output, not row
                        // state: a stateless row stays stateless so it can
                        // share later batched forwards with other rows.
                        if !(input.nativeMTPPromptPrefill && state.state == nil) {
                            state.state = output.state
                        }
                    }
                    try self.setRowState(state, for: input.requestID, binding: input.binding)
                    outputs.append(ContinuousBatchPrefillOutput(
                        requestID: input.requestID,
                        sampledToken: input.sampleFirstToken ? sampledToken : nil
                    ))
                } catch {
                    ContinuousBatchingPolicy.logPrefillFailed(error)
                    self.removeRowState(for: input.requestID)
                    outputs.append(ContinuousBatchPrefillOutput(
                        requestID: input.requestID,
                        failureCode: "continuous_batching_prefill_failed"
                    ))
                }
            }
            self.invalidateDecodeSession(containingAnyOf: inputs.map(\.requestID))
            return outputs
        }
        // Match serial serving: release reusable temporary buffers after a
        // whole prompt, while keeping all live row/snapshot arrays intact.
        // Intermediate boundary chunks retain their existing allocation plan.
        ModelRuntime.clearMLXBufferCacheAfterPrefill(
            isFinalChunk: inputs.contains { $0.isFinalChunk })
        CBTrace.logPreparation(
            nil,
            "prefill_group_end rows=\(inputs.count) ids=\(inputs.map(\.requestID).joined(separator: ","))"
        )
        return outputs
    }

    /// The `[B, >=L, hidden]` prompt hidden states of a shared prefill that
    /// carried native rows, or nil when the output state is not exactly the
    /// drafter emission the forward was asked for. Per-row position deltas
    /// (mRoPE models) cannot be split by row here, so their presence keeps
    /// the group on the serial path.
    static func sharedPrefillPromptHidden(
        _ state: LMOutput.State?,
        rows: Int,
        chunkLength: Int
    ) -> MLXArray? {
        guard let state,
              state[mtpPositionDeltasKey] == nil,
              let hidden = state[mtpLastHiddenStatesKey],
              hidden.ndim == 3,
              hidden.dim(0) == rows,
              hidden.dim(1) >= chunkLength
        else {
            return nil
        }
        return hidden
    }

    /// Seeds or advances a native row's drafter over the prompt chunk just
    /// prefilled, from that row's `[1, >=L, hidden]` target hidden states
    /// (MTP-6). The tail token is the sampled first token for the final
    /// chunk and the next prompt token otherwise.
    private func seedNativeMTPDrafterFromPrefill(
        targetModel: any LanguageModel,
        input: ContinuousBatchPrefillInput,
        targetHidden: MLXArray,
        positionDeltas: MLXArray?,
        sampledToken: Int?,
        sharedKV: [String: (MLXArray, MLXArray)]? = nil
    ) async throws {
        try requireTargetLockHeld("seed_drafter_from_prefill")
        let tailToken: Int
        if input.isFinalChunk {
            guard let sampledToken else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_prompt_bonus_token")
            }
            tailToken = sampledToken
        } else {
            guard let nextPromptToken = input.nativeMTPNextPromptToken else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_next_prompt_token")
            }
            tailToken = nextPromptToken
        }
        if input.promptTokenOffset == 0 && input.isFinalChunk {
            try await prepareNativeMTPDrafterState(
                targetModel: targetModel,
                prompt: MLXArray(input.promptTokens.map(Int32.init)).reshaped([1, input.promptTokens.count]),
                targetHidden: targetHidden,
                positionDeltas: positionDeltas,
                firstBonusToken: tailToken,
                requestID: input.requestID
            )
        } else {
            try await advanceNativeMTPDrafterOverPromptChunk(
                targetModel: targetModel,
                input: input,
                targetHidden: targetHidden,
                positionDeltas: positionDeltas,
                tailToken: tailToken
            )
        }
        if input.isFinalChunk, let sharedKV {
            try await seedPromptFreeDrafterFromPrefill(
                targetModel: targetModel,
                input: input,
                targetHidden: targetHidden,
                sharedKV: sharedKV,
                firstBonusToken: tailToken
            )
        }
    }

    /// #2328: a prompt-free drafter (the Gemma 4 assistant attends over the
    /// target's K/V) proposes its first token from the prompt's last hidden
    /// column and the prefill's target K/V, the input
    /// `MTPSpeculativeTokenIterator` gives its first round. Without this seed
    /// the first native round verified one column with no proposal, so a
    /// one-token answer ending at EOS never exercised a proposal (R005
    /// `admission_passed` false on acceptance-short-19). Leaves the row
    /// unseeded, as before, when the K/V does not end exactly at the
    /// committed prefix (shared or padded prefill forwards).
    private func seedPromptFreeDrafterFromPrefill(
        targetModel: any LanguageModel,
        input: ContinuousBatchPrefillInput,
        targetHidden: MLXArray,
        sharedKV: [String: (MLXArray, MLXArray)],
        firstBonusToken: Int
    ) async throws {
        guard let drafterContainer,
              Self.prefillSharedKVSeedsDrafter(sharedKV, committedTokens: input.targetKVTokenCount),
              targetHidden.ndim == 3, targetHidden.dim(0) == 1,
              !input.promptTokens.isEmpty, targetHidden.dim(1) >= input.promptTokens.count,
              let state = nativeMTPDrafterState(for: input.requestID),
              state.cache.isEmpty, nativeMTPDrafterSeedToken(for: input.requestID) == nil
        else { return }
        let column = input.promptTokens.count - 1
        let row = MTPPackedDrafterAdvanceRow(
            targetHidden: targetHidden[0..., column ..< (column + 1), 0...],
            acceptedTokens: [],
            finalToken: firstBonusToken,
            positionDeltas: nil,
            state: state,
            sharedKV: sharedKV,
            sharedKVOffset: input.targetKVTokenCount
        )
        let seeded = try await drafterContainer.perform(
            nonSendable: (targetModel, row)
        ) { drafterContext, values -> (state: MTPDrafterState, seed: Int)? in
            let (targetModel, row) = values
            guard let drafter = drafterContext.model as? any MTPPackedStatefulDrafterModel,
                  !drafter.requiresPromptPrefill, drafter.requiresSharedTargetKV
            else { return nil }
            let advance = try SmallMRouteScope.build {
                try drafter.advanceAndProposePacked(
                    target: targetModel,
                    rows: [row],
                    sampler: GenerateParameters(temperature: 0).sampler()
                )
            }
            let seeds = advance.proposals.asType(.int32)
            eval(advance.states.flatMap { $0.cache.flatMap(\.state) } + [seeds])
            guard let state = advance.states.first, let seed = seeds.asArray(Int32.self).first else { return nil }
            return (state, Int(seed))
        }
        guard let seeded else { return }
        storeNativeMTPDrafterAdvance(requestIDs: [input.requestID], states: [seeded.state], seedTokens: [seeded.seed])
    }

    /// The prefill K/V seeds a drafter only when its full-attention entry is
    /// one row spanning exactly the committed prefix.
    static func prefillSharedKVSeedsDrafter(
        _ sharedKV: [String: (MLXArray, MLXArray)],
        committedTokens: Int
    ) -> Bool {
        guard committedTokens > 0, let full = sharedKV["full_attention"], sharedKV["sliding_attention"] != nil
        else { return false }
        return full.0.ndim == 4 && full.0.dim(0) == 1 && full.0.dim(2) == committedTokens
            && full.0.shape == full.1.shape
    }

    private func makeBatchedCachesIfCompatible(
        from rowCaches: [[KVCache]],
        raggedPrefill: Bool = false
    ) -> [PagedKVSharedLayerBatch]? {
        try? makeBatchedCaches(from: rowCaches, raggedPrefill: raggedPrefill)
    }

    /// True when this ragged forward attended outside
    /// `PagedKVBatchLayerCache.updateAndAttend`; later ragged groups then
    /// take the serial path.
    private func noteRaggedPrefillAttentionBypass(_ batches: [PagedKVSharedLayerBatch]) -> Bool {
        notePaddedAttentionBypass(batches, phase: "prefill")
    }

    /// SPEC-038 FR-CB2: a padded forward (rows of different key extents)
    /// whose model called SDPA itself attended over the padded batch, so its
    /// rows' attention followed the padded route. The caller fails that
    /// forward's rows before sampling. From then on the backend forms no
    /// ragged prefill groups and decodes and verifies rows one per forward
    /// (`serializesPaddedRows`).
    private func notePaddedAttentionBypass(_ batches: [PagedKVSharedLayerBatch], phase: String) -> Bool {
        guard Self.attendedOutsideCachePath(batches) else { return false }
        lock.lock()
        let first = !raggedPrefillAttentionBypassed
        raggedPrefillAttentionBypassed = true
        lock.unlock()
        if first {
            try? FileHandle.standardError.write(contentsOf: Data(
                "event=continuous_batch_ragged_prefill_disabled reason=attention_outside_cache phase=\(phase)\n".utf8
            ))
        }
        return true
    }

    private static func attendedOutsideCachePath(_ batches: [PagedKVSharedLayerBatch]) -> Bool {
        batches.contains { ($0.cache as? PagedKVBatchLayerCache)?.attendedOutsideCachePath == true }
    }

    /// True once a padded forward bypassed per-row attention: the scheduler
    /// then decodes one row per forward and verification runs one row per
    /// packed forward, so no row attends over another row's padding.
    var serializesPaddedRows: Bool {
        lock.lock()
        defer { lock.unlock() }
        return raggedPrefillAttentionBypassed
    }

    private static func hasValidBatchState(_ batches: [PagedKVSharedLayerBatch]) -> Bool {
        do {
            try batches.forEach { try $0.validateBatchState() }
            return true
        } catch {
            return false
        }
    }

    /// Rows share one `[B, L]` prompt forward when every chunk has the same
    /// length `L` and continues exactly from that row's committed KV. Prompt
    /// offsets may differ (SPEC-038 FR-CB2 ragged shared prefill): RoPE takes
    /// each row's own offset and `PagedKVBatchLayerCache.makeMask` builds a
    /// per-row causal mask. Native-MTP rows keep the default equal-offset veto;
    /// only an explicitly admitted backend family may share the ragged forward.
    static func canSharePrefillForward(
        _ inputs: [ContinuousBatchPrefillInput],
        nativeMTPPromptRowsJoinRaggedPrefill: Bool = false
    ) -> Bool {
        guard inputs.count > 1, let first = inputs.first, !first.promptTokens.isEmpty,
              inputs.allSatisfy({ $0.prefillSliceTokens == nil }) else {
            return false
        }
        let chunkLength = first.promptTokens.count
        let shapeCompatible = inputs.allSatisfy {
            $0.promptTokens.count == chunkLength
                && $0.committedKVTokenCount == $0.promptTokenOffset
                && $0.targetKVTokenCount == $0.promptTokenOffset + chunkLength
        }
        guard shapeCompatible else { return false }
        if hasRaggedPromptOffsets(inputs) {
            return nativeMTPPromptRowsJoinRaggedPrefill
                || !inputs.contains(where: \.nativeMTPPromptPrefill)
        }
        return true
    }

    /// Whether every prompt chunk runs as its own one-row forward (#2505). An
    /// Inkling 2 row's prefill routes experts and projects over the chunk's
    /// rows; a shared `[B, L]` forward would run those products over `B * L`
    /// rows, whose kernel and reduction order can differ from serial prefill.
    var prefillsRowsAlone: Bool { recurrentStateLayout == .inkling2ConvTailFourSlot }

    /// SPEC-048 (0.1.140) / `MTPExactVerifyLimitModel`: Inkling 2's sliding-window
    /// visits read the ring in rotated slot order past `slidingWindow` (1024),
    /// while speculative verify presents chronological K/V. Stop native verify
    /// before the first wrap so greedy decode remains bit-identical.
    var nativeMTPExactVerifyPositionLimit: Int? {
        guard recurrentStateLayout == .inkling2ConvTailFourSlot else { return nil }
        return cacheKinds.compactMap {
            if case .slidingWindow(let window) = $0 { return window }
            return nil
        }.min()
    }

    static func hasRaggedPromptOffsets(_ inputs: [ContinuousBatchPrefillInput]) -> Bool {
        Set(inputs.map(\.promptTokenOffset)).count > 1
    }

    /// Whether this backend can run a ragged-offset shared prefill. Sliding
    /// window layers present a per-row trimmed K/V suffix whose columns no
    /// longer line up across rows of different lengths, so those models keep
    /// the equal-offset rule.
    var supportsRaggedPrefillOffsets: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !cacheKinds.contains(where: \.hasSlidingWindow) && !raggedPrefillAttentionBypassed
    }

    func decode(rows inputs: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        guard !inputs.isEmpty else { return [] }
        guard beginOperation() else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_backend_cancelled")
        }
        defer { endOperation() }
        let supportedInputs = inputs.filter(Self.supportsRowSampling)
        var rowFailures = Set(inputs.map(\.requestID)).subtracting(supportedInputs.map(\.requestID))
        guard !supportedInputs.isEmpty else {
            return inputs.map { .rowFailure(requestID: $0.requestID) }
        }

        _ = await resolvedNativeMTPTargetLayerIDs()
        let decoded: [ContinuousBatchDecodeOutcome] = try await container.perform(nonSendable: supportedInputs) { context, supportedInputs in
            self.enterTargetLock(); defer { self.exitTargetLock() }
            let (decodable, capFailures) = await self.catchingUpNativeMTPDrafterColumnsAtCap(
                targetModel: context.model,
                inputs: supportedInputs,
                steps: 1
            )
            guard !decodable.isEmpty else { return capFailures }
            let promptFreeState = await self.promptFreeDrafterStateForHeldRows(decodable)
            let outcomes = try self.performDecode(
                model: context.model,
                supportedInputs: decodable,
                steps: 1,
                capturesDrafterColumns: promptFreeState == nil
            )
            if let promptFreeState {
                self.storePromptFreeHeldDrafterState(promptFreeState, inputs: decodable, outcomes: outcomes)
            }
            return outcomes + capFailures
        }
        for outcome in decoded {
            if case .rowFailure(let requestID) = outcome {
                rowFailures.insert(requestID)
            }
        }
        let byID: [String: ContinuousBatchDecodeOutcome] = Dictionary(
            uniqueKeysWithValues: decoded.map { ($0.requestID, $0) }
        )
        return inputs.map { input in
            if rowFailures.contains(input.requestID) { return .rowFailure(requestID: input.requestID) }
            if let outcome = byID[input.requestID] { return outcome }
            return .rowFailure(requestID: input.requestID)
        }
    }

    /// Lockstep decode of `steps` tokens inside one `container.perform`; each
    /// row samples with its own parameters (`ContinuousBatchRowSampler`).
    /// Returns every sampled token in generation order so the scheduler can
    /// apply stop/stream/receipt without dropping intermediates, and reports
    /// each step's tokens to `onStep` as soon as they are on the host. The
    /// throughput harness uses the same seam.
    func decodeLockstepWindow(
        rows inputs: [ContinuousBatchDecodeInput],
        steps: Int,
        onStep: ContinuousBatchDecodeWindowStepObserver?
    ) async throws -> [ContinuousBatchDecodeOutcome] {
        guard steps >= 1 else { return [] }
        guard !inputs.isEmpty else { return [] }
        guard beginOperation() else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_backend_cancelled")
        }
        defer { endOperation() }
        let supportedInputs = inputs.filter(Self.supportsRowSampling)
        var rowFailures = Set(inputs.map(\.requestID)).subtracting(supportedInputs.map(\.requestID))
        guard !supportedInputs.isEmpty else {
            return inputs.map { .rowFailure(requestID: $0.requestID) }
        }
        _ = await resolvedNativeMTPTargetLayerIDs()
        let decoded: [ContinuousBatchDecodeOutcome] = try await container.perform(nonSendable: supportedInputs) { context, supportedInputs in
            self.enterTargetLock(); defer { self.exitTargetLock() }
            let (decodable, capFailures) = await self.catchingUpNativeMTPDrafterColumnsAtCap(
                targetModel: context.model,
                inputs: supportedInputs,
                steps: steps
            )
            guard !decodable.isEmpty else { return capFailures }
            let promptFreeState = await self.promptFreeDrafterStateForHeldRows(decodable)
            let outcomes = try self.performDecode(
                model: context.model,
                supportedInputs: decodable,
                steps: steps,
                onStep: onStep,
                capturesDrafterColumns: promptFreeState == nil
            )
            if let promptFreeState {
                self.storePromptFreeHeldDrafterState(promptFreeState, inputs: decodable, outcomes: outcomes)
            }
            return outcomes + capFailures
        }
        for outcome in decoded {
            if case .rowFailure(let requestID) = outcome {
                rowFailures.insert(requestID)
            }
        }
        let byID: [String: ContinuousBatchDecodeOutcome] = Dictionary(
            uniqueKeysWithValues: decoded.map { ($0.requestID, $0) }
        )
        return inputs.map { input in
            if rowFailures.contains(input.requestID) { return .rowFailure(requestID: input.requestID) }
            if let outcome = byID[input.requestID] { return outcome }
            return .rowFailure(requestID: input.requestID)
        }
    }

    func proposeNativeMTPPackedRound(
        rows inputs: [ContinuousBatchNativeMTPProposalInput]
    ) async throws -> [String: [Int]]? {
        guard !inputs.isEmpty else { return [:] }
        guard let drafterContainer else { return nil }
        guard beginOperation() else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_backend_cancelled")
        }
        defer { endOperation() }

        // The drafter already proposed each row's next token in the round
        // that last advanced it (prefill or finalize), so proposal is a host
        // lookup for packed drafters. Stateful DSpark drafters
        // (`Inkling2DSparkDraftModel`) draft the requested block on demand
        // without mutating their committed cache state.
        let (isInkling2DSpark, maximumBlockSize) = try await drafterContainer.perform { context -> (Bool, Int?) in
            if context.model is Inkling2DSparkDraftModel {
                return (true, context.model.maximumBlockSize)
            }
            guard context.model is any MTPPackedStatefulDrafterModel else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_drafter_required")
            }
            return (false, context.model.maximumBlockSize)
        }
        // A row returning from load-gate depth zero first catches its drafter
        // up on the columns it committed through the ordinary forward, so
        // its proposal follows the same committed prefix as the target. This
        // runs for every proposing row, depth zero included, because a
        // depth-zero finalize also advances the drafter from its state.
        let pendingIDs = inputs.map(\.requestID).filter { hasPendingNativeMTPDrafterColumns(for: $0) }
        if !pendingIDs.isEmpty {
            try await container.perform { context in
                self.enterTargetLock(); defer { self.exitTargetLock() }
                self.releaseRetiredDecodeSessions()
                // SPEC-001-R018: the drafter catch-up forward is one GPU turn.
                let gpuTurnHeld = self.gpuTurnParticipant?.beginTurn(.decodeStep(rows: pendingIDs.count)) ?? false; defer { if gpuTurnHeld { self.gpuTurnParticipant?.endTurn() } }
                try await self.flushNativeMTPDrafterColumns(
                    targetModel: context.model,
                    requestIDs: pendingIDs,
                    minimumColumns: 1
                )
            }
        }
        if isInkling2DSpark {
            let activeInputs = inputs.filter { $0.maximumProposalDepth > 0 }
            var proposals: [String: [Int]] = Dictionary(
                uniqueKeysWithValues: inputs.filter { $0.maximumProposalDepth == 0 }.map { ($0.requestID, []) }
            )
            guard !activeInputs.isEmpty else { return proposals }
            for input in activeInputs {
                guard NativeMTPProposalBounds.fits(
                    maximumProposalDepth: input.maximumProposalDepth,
                    maximumBlockSize: maximumBlockSize
                ) else {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_proposal_depth_exceeds_drafter")
                }
            }
            let drafted: [String: [Int]] = try await container.perform(nonSendable: activeInputs) { context, activeInputs in
                self.enterTargetLock(); defer { self.exitTargetLock() }
                self.releaseRetiredDecodeSessions()
                let gpuTurnHeld = self.gpuTurnParticipant?.beginTurn(.decodeStep(rows: activeInputs.count)) ?? false
                defer { if gpuTurnHeld { self.gpuTurnParticipant?.endTurn() } }
                let rowStates: [(ContinuousBatchNativeMTPProposalInput, MTPDrafterState)] = try activeInputs.map { input in
                    guard let state = self.nativeMTPDrafterState(for: input.requestID),
                          state.seedHidden != nil
                    else {
                        throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_drafter_state")
                    }
                    return (input, state)
                }
                return try await drafterContainer.perform(
                    nonSendable: (context.model, rowStates)
                ) { drafterContext, values in
                    let (targetModel, rowStates) = values
                    guard let dspark = drafterContext.model as? Inkling2DSparkDraftModel else {
                        throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_drafter_required")
                    }
                    let sampler = GenerateParameters(temperature: 0).sampler()
                    var arrays: [MLXArray] = []
                    arrays.reserveCapacity(rowStates.count)
                    for (input, existingState) in rowStates {
                        var state = existingState
                        let block = try SmallMRouteScope.build {
                            dspark.draftBlock(
                                target: targetModel,
                                lastToken: MLXArray([Int32(input.currentToken)], [1, 1]),
                                lastHidden: MLXArray.zeros([1, 1, 1]),
                                sharedKV: [:],
                                positionDeltas: nil,
                                queryOffset: state.nextPosition,
                                blockSize: input.maximumProposalDepth + 1,
                                state: &state,
                                sampler: sampler
                            )
                        }
                        arrays.append(block.asType(.int32))
                    }
                    eval(arrays)
                    var out: [String: [Int]] = [:]
                    for (index, (input, _)) in rowStates.enumerated() {
                        out[input.requestID] = arrays[index].asArray(Int32.self).map(Int.init)
                    }
                    return out
                }
            }
            for (requestID, tokens) in drafted {
                proposals[requestID] = tokens
            }
            return proposals
        }
        var proposals: [String: [Int]] = [:]
        for input in inputs {
            guard input.maximumProposalDepth > 0 else {
                proposals[input.requestID] = []
                continue
            }
            guard NativeMTPProposalBounds.fits(
                maximumProposalDepth: input.maximumProposalDepth,
                maximumBlockSize: maximumBlockSize
            ) else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_proposal_depth_exceeds_drafter")
            }
            proposals[input.requestID] = nativeMTPDrafterSeedToken(for: input.requestID).map { [$0] } ?? []
        }
        return proposals
    }

    func verifyNativeMTPPackedRound(
        rows inputs: [ContinuousBatchNativeMTPVerifyInput]
    ) async throws -> [NativeMTPVerifiedRow] {
        guard !inputs.isEmpty else { return [] }
        guard beginOperation() else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_backend_cancelled")
        }
        defer { endOperation() }
        guard inputs.allSatisfy({ $0.verifiedInputTokenCount == $0.proposalTokens.count + 1 }) else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_invalid_verification_width")
        }
        guard Set(inputs.map(\.requestID)).count == inputs.count,
              Set(inputs.map(\.packedRowIndex)).count == inputs.count,
              inputs.allSatisfy({ $0.packedRowIndex >= 0 && $0.packedRowIndex < inputs.count })
        else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_duplicate_packed_row")
        }

        // Outside the model container: a window may be repacking the rows.
        // In `mixed` the other route's session (other rows) stays; any other
        // process retires its one session, as before.
        if SmallMRoute.processMixed {
            retireDecodeSessions(containingAnyOf: inputs.map(\.requestID))
        } else {
            retireAllDecodeSessions()
        }
        let ordered = inputs.sorted { $0.packedRowIndex < $1.packedRowIndex }
        let groups = Self.packedVerifyGroups(
            widths: ordered.map(\.verifiedInputTokenCount),
            maxTokens: (serializesPaddedRows || recurrentStateLayout == .inkling2ConvTailFourSlot) ? 1 : maxVerifyTokensPerForward
        )
        guard groups.count > 1 else {
            return try await verifyNativeMTPPackedGroup(rows: ordered)
        }
        var verifiedRows: [NativeMTPVerifiedRow] = []
        for group in groups {
            // Depth cohorts keep each query's serial width, avoiding both
            // wasted padding and batch-shape-dependent kernel selection.
            // Re-index only within the cohort, then restore scheduler identity.
            let groupInputs = group.enumerated().map { index, originalIndex in
                let input = ordered[originalIndex]
                return ContinuousBatchNativeMTPVerifyInput(
                    requestID: input.requestID,
                    currentToken: input.currentToken,
                    proposalTokens: input.proposalTokens,
                    generatedTokens: input.generatedTokens,
                    samplerSeed: input.samplerSeed,
                    binding: input.binding,
                    blockTable: input.blockTable,
                    committedKVTokenCount: input.committedKVTokenCount,
                    verifiedInputTokenCount: input.verifiedInputTokenCount,
                    targetKVTokenCount: input.targetKVTokenCount,
                    packedRowIndex: index,
                    samplerStep: input.samplerStep,
                    temperature: input.temperature,
                    topP: input.topP
                )
            }
            let groupRows = try await verifyNativeMTPPackedGroup(rows: groupInputs)
            verifiedRows += groupRows.map { row in
                NativeMTPVerifiedRow(
                    schedulerRowID: row.schedulerRowID,
                    packedRowIndex: ordered[group[row.packedRowIndex]].packedRowIndex,
                    proposedTokenIDs: row.proposedTokenIDs,
                    targetTopTokenIDs: row.targetTopTokenIDs
                )
            }
        }
        return verifiedRows.sorted { $0.packedRowIndex < $1.packedRowIndex }
    }

    /// One packed verification forward over `inputs` (packed row indices
    /// `0 ..< inputs.count`).
    private func verifyNativeMTPPackedGroup(
        rows inputs: [ContinuousBatchNativeMTPVerifyInput]
    ) async throws -> [NativeMTPVerifiedRow] {
        let targetLayerIDs = recurrentStateLayout == .inkling2ConvTailFourSlot
            ? await resolvedNativeMTPTargetLayerIDs()
            : nil
        let verified: [NativeMTPVerifiedRow] = try await container.perform(nonSendable: inputs) { context, inputs in
            self.enterTargetLock(); defer { self.exitTargetLock() }
            // SPEC-001-R018: one GPU turn per packed verify round.
            let gpuTurnHeld = self.gpuTurnParticipant?.beginTurn(.decodeStep(rows: inputs.count)) ?? false; defer { if gpuTurnHeld { self.gpuTurnParticipant?.endTurn() } }
            // A cancellation between groups of a split round stops before
            // this group touches row state.
            try self.throwIfCancelRequested()
            self.releaseRetiredDecodeSessions()
            let rowStates = inputs.map {
                self.rowState(
                    for: $0.requestID,
                    binding: $0.binding,
                    initialOffset: $0.committedKVTokenCount
                )
            }
            if self.recurrentStateLayout == .inkling2ConvTailFourSlot {
                guard inputs.count == 1 else {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_unsupported_recurrent_layout")
                }
                let input = inputs[0]
                let rowState = rowStates[0]
                let width = input.verifiedInputTokenCount
                if let exactLimit = self.nativeMTPExactVerifyPositionLimit,
                   input.committedKVTokenCount + width > exactLimit {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_sliding_window_verify_limit_exceeded")
                }
                guard rowState.caches.count == self.cacheKinds.count,
                      self.cacheKinds.count > 0,
                      self.cacheKinds.count.isMultiple(of: 2)
                else {
                    throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                }
                let visitCount = self.cacheKinds.count / 2
                var pagedCaches: [PagedKVCache] = []
                var convTails: [ConvolutionTailCache] = []
                pagedCaches.reserveCapacity(visitCount)
                convTails.reserveCapacity(visitCount)
                for visit in 0 ..< visitCount {
                    guard let paged = rowState.caches[2 * visit] as? PagedKVCache,
                          let conv = rowState.caches[2 * visit + 1] as? ConvolutionTailCache
                    else {
                        throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                    }
                    pagedCaches.append(paged)
                    convTails.append(conv)
                }
                let convStorage = try MTPKVCacheStorage(
                    cache: convTails.map { CacheList(KVCacheSimple(), $0) }
                )
                guard let convTransaction = convStorage.beginTransaction(maximumPositions: width) else {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_unsupported_recurrent_layout")
                }
                var committedToPending = false
                defer {
                    if !committedToPending {
                        _ = try? convTransaction.rollback()
                    }
                }
                var stagedAttention: [Inkling2StagedAttentionCache] = []
                var dummyAttention: [KVCache] = []
                var visitCaches: [KVCache] = []
                stagedAttention.reserveCapacity(visitCount)
                dummyAttention.reserveCapacity(visitCount)
                visitCaches.reserveCapacity(visitCount)
                for visit in 0 ..< visitCount {
                    guard let stagedList = convTransaction.cache[visit] as? CacheList else {
                        throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                    }
                    var children: [KVCache] = []
                    stagedList.mapChildren { children.append($0); return $0 }
                    guard children.count == 2 else {
                        throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                    }
                    let attention = Inkling2StagedAttentionCache(
                        rowCache: pagedCaches[visit],
                        inputTokenCount: width,
                        proposalTokenCount: input.proposalTokens.count
                    )
                    stagedAttention.append(attention)
                    dummyAttention.append(children[0])
                    visitCaches.append(CacheList(attention, children[1]))
                }
                let valid = [input.currentToken] + input.proposalTokens
                let tokens = MLXArray(valid.map(Int32.init), [1, width])
                var targetState = LMOutput.State()
                targetState[mtpEmitFlagKey] = true
                if let targetLayerIDs {
                    targetState[mtpTargetLayerIdsKey] = targetLayerIDs
                }
                let modelOutput = try SmallMRouteScope.build {
                    context.model(LMInput.Text(tokens: tokens), cache: visitCaches, state: targetState)
                }
                guard modelOutput.logits.ndim == 3,
                      modelOutput.logits.dim(0) == 1,
                      modelOutput.logits.dim(1) == width,
                      let hidden = modelOutput.state?[mtpLastHiddenStatesKey],
                      hidden.ndim == 3,
                      hidden.dim(0) == 1,
                      hidden.dim(1) >= width
                else {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_continuation_state")
                }
                let attentionResolutions = try stagedAttention.map { cache -> NativeMTPPendingLayerResolution in
                    guard let resolution = cache.pendingResolution else {
                        throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_cache_missing_staged_state")
                    }
                    return .pagedAttention(resolution)
                }
                let convTailTransaction = Inkling2ConvTailTransaction(
                    storage: convStorage,
                    transaction: convTransaction,
                    dummyAttentionCaches: dummyAttention,
                    liveConvTails: convTails,
                    inputCount: width,
                    proposalCount: input.proposalTokens.count
                )
                let continuation = NativeMTPPendingTargetState(
                    lastHidden: hidden[0 ..< 1, 0 ..< width, 0...],
                    queryOffset: input.committedKVTokenCount + width
                )
                let transaction = NativeMTPPendingTransaction(
                    proposalTokenCount: input.proposalTokens.count,
                    currentToken: input.currentToken,
                    targetState: continuation,
                    proposalTokens: input.proposalTokens,
                    layers: attentionResolutions + [.inkling2ConvTails(convTailTransaction)],
                    stagedBinding: input.binding,
                    committedKVTokenCount: input.committedKVTokenCount
                )
                try self.throwIfCancelRequested()
                self.replaceNativeMTPPendingTransactions(
                    requestIDs: [input.requestID],
                    transactions: [input.requestID: transaction]
                )
                committedToPending = true
                #if DEBUG || MACPROVIDER_LAB_HARNESS
                try self.recordNativeMTPStateDigest(
                    phase: .afterVerify,
                    requestIDs: [input.requestID],
                    transactions: [input.requestID: transaction]
                )
                #endif
                try self.setRowState(
                    rowState,
                    for: input.requestID,
                    binding: input.binding,
                    recordContiguousCache: false
                )
                let proposalLogits = width > 1
                    ? modelOutput.logits[0, 0 ..< (width - 1), 0...]
                    : MLXArray.zeros([0, modelOutput.logits.dim(2)], dtype: modelOutput.logits.dtype)
                let bonusLogits = modelOutput.logits[0, (width - 1) ..< width, 0...]
                let topTokenIDs = Self.packedTargetTokenIDs(
                    rows: [(proposalLogits, bonusLogits)],
                    samplers: [ContinuousBatchRowSampler.Row(
                        temperature: input.temperature,
                        topP: input.topP,
                        samplerSeed: input.samplerSeed,
                        samplerStep: input.samplerStep
                    )]
                )[0]
                self.lock.lock()
                let binding = self.labNativeMTPNumericalOracle
                self.lock.unlock()
                if binding?.oracle.wantsCapture(requestID: input.requestID, position: input.samplerStep) == true {
                    self.labCaptureTargetLogits(
                        requestID: input.requestID, position: input.samplerStep, tokenIDs: topTokenIDs,
                        logits: concatenated([proposalLogits, bonusLogits], axis: 0), speculative: true)
                }
                #if DEBUG || MACPROVIDER_LAB_HARNESS
                if NativeMTPLabTokenTrace.enabled, input.samplerStep < NativeMTPLabTokenTrace.limit {
                    let columns = proposalLogits.ndim == 2 && proposalLogits.dim(0) > 0
                        ? concatenated([proposalLogits, bonusLogits], axis: 0)
                        : bonusLogits
                    NativeMTPLabTokenTrace.write(
                        requestID: input.requestID, path: "verify",
                        NativeMTPLabTokenTrace.verifyEntries(
                            samplerStep: input.samplerStep,
                            proposals: input.proposalTokens,
                            targets: topTokenIDs,
                            tops: NativeMTPLabTokenTrace.topTwo(columns),
                            kvBefore: input.committedKVTokenCount
                        )
                    )
                }
                #endif
                return [NativeMTPVerifiedRow(
                    schedulerRowID: input.requestID,
                    packedRowIndex: input.packedRowIndex,
                    proposedTokenIDs: input.proposalTokens,
                    targetTopTokenIDs: topTokenIDs
                )]
            }
            let batchedCaches = try self.makeBatchedCaches(
                from: rowStates.map(\.caches),
                nativeMTP: true
            )
            let width = inputs.map(\.verifiedInputTokenCount).max() ?? 1
            let tokenRows = inputs.flatMap { input -> [Int32] in
                let valid = [input.currentToken] + input.proposalTokens
                return valid.map(Int32.init) + Array(repeating: Int32(0), count: width - valid.count)
            }
            let tokens = MLXArray(tokenRows, [inputs.count, width])
            let rowMaps = inputs.map {
                MTPPackedVerificationRowMap(
                    rowIndex: $0.packedRowIndex,
                    queryOffset: $0.committedKVTokenCount,
                    inputCount: $0.verifiedInputTokenCount,
                    proposalCount: $0.proposalTokens.count
                )
            }
            let output = try SmallMRouteScope.build { try verifyMTPPackedTargets(
                model: context.model,
                tokens: tokens,
                rowMaps: rowMaps,
                cache: batchedCaches.map(\.cache),
                requireContinuationState: true
            ) }
            if self.notePaddedAttentionBypass(batchedCaches, phase: "verify") {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_padded_attention_bypassed")
            }
            let pendingByRequestID = try Dictionary(
                uniqueKeysWithValues: self.pendingNativeMTPTransactions(
                    from: batchedCaches,
                    inputs: inputs,
                    rows: output.rows
                ).map { ($0.0, $0.1) }
            )
            try self.throwIfCancelRequested()
            self.replaceNativeMTPPendingTransactions(
                requestIDs: inputs.map(\.requestID),
                transactions: pendingByRequestID.mapValues { $0 }
            )
            #if DEBUG || MACPROVIDER_LAB_HARNESS
            try self.recordNativeMTPStateDigest(
                phase: .afterVerify,
                requestIDs: inputs.map(\.requestID),
                transactions: pendingByRequestID
            )
            #endif
            // Verify stages draft K/V in the pending transaction and leaves the
            // row caches at the committed count, while `input.binding` carries
            // the staged table (committed + proposal columns). Recording here
            // would fail `offset == logicalTokenCount` on every row; the
            // committed record is refreshed at finalize instead.
            for (index, input) in inputs.enumerated() {
                try self.setRowState(
                    rowStates[index],
                    for: input.requestID,
                    binding: input.binding,
                    recordContiguousCache: false
                )
            }
            // One selection and one host transfer for the whole packed round
            // instead of two blocking GPU round trips per row.
            let topTokenIDsByRow = Self.packedTargetTokenIDs(
                rows: output.rows.map { ($0.proposalLogits, $0.bonusLogits) },
                samplers: output.rows.map { row in
                    let input = inputs[row.map.rowIndex]
                    return ContinuousBatchRowSampler.Row(
                        temperature: input.temperature,
                        topP: input.topP,
                        samplerSeed: input.samplerSeed,
                        samplerStep: input.samplerStep
                    )
                }
            )
            for (row, tokens) in zip(output.rows, topTokenIDsByRow) {
                let input = inputs[row.map.rowIndex]
                // Construct this capture view only when the observer is active.
                self.lock.lock()
                let binding = self.labNativeMTPNumericalOracle
                self.lock.unlock()
                if binding?.oracle.wantsCapture(requestID: input.requestID, position: input.samplerStep) == true {
                    self.labCaptureTargetLogits(
                        requestID: input.requestID, position: input.samplerStep, tokenIDs: tokens,
                        logits: concatenated([row.proposalLogits, row.bonusLogits], axis: 0), speculative: true)
                }
                #if DEBUG || MACPROVIDER_LAB_HARNESS
                if NativeMTPLabTokenTrace.enabled, input.samplerStep < NativeMTPLabTokenTrace.limit {
                    let columns = row.proposalLogits.ndim == 2 && row.proposalLogits.dim(0) > 0
                        ? concatenated([row.proposalLogits, row.bonusLogits], axis: 0)
                        : row.bonusLogits
                    NativeMTPLabTokenTrace.write(
                        requestID: input.requestID, path: "verify",
                        NativeMTPLabTokenTrace.verifyEntries(
                            samplerStep: input.samplerStep,
                            proposals: input.proposalTokens,
                            targets: tokens,
                            tops: NativeMTPLabTokenTrace.topTwo(columns),
                            kvBefore: input.committedKVTokenCount
                        )
                    )
                }
                #endif
            }
            return zip(output.rows, topTokenIDsByRow).map { row, targetTopTokenIDs in
                let input = inputs[row.map.rowIndex]
                return NativeMTPVerifiedRow(
                    schedulerRowID: input.requestID,
                    packedRowIndex: input.packedRowIndex,
                    proposedTokenIDs: input.proposalTokens,
                    targetTopTokenIDs: targetTopTokenIDs
                )
            }
        }
        return verified.sorted { $0.packedRowIndex < $1.packedRowIndex }
    }

    func finalizeNativeMTPPackedRound(rows inputs: [ContinuousBatchNativeMTPFinalizeInput]) async throws {
        guard !inputs.isEmpty else { return }
        guard beginOperation() else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_backend_cancelled")
        }
        defer { endOperation() }
        try await container.perform(nonSendable: inputs) { context, inputs in
            self.enterTargetLock(); defer { self.exitTargetLock() }
            self.releaseRetiredDecodeSessions()
            // SPEC-001-R018: one GPU turn for the round's commit forward.
            let gpuTurnHeld = self.gpuTurnParticipant?.beginTurn(.decodeStep(rows: inputs.count)) ?? false; defer { if gpuTurnHeld { self.gpuTurnParticipant?.endTurn() } }
            if inputs.allSatisfy({ !$0.shouldCommit }) {
                // Proposal never mutates drafter state, so an aborted round
                // only drops its staged target transactions.
                let transactions = self.consumeAvailableNativeMTPPendingTransactions(for: inputs)
                let presentInputs = inputs.filter { transactions[$0.requestID] != nil }
                if !transactions.isEmpty {
                    try self.validateNativeMTPFinalizeInputs(
                        presentInputs,
                        transactions: transactions)
                    for transaction in transactions.values {
                        for layer in transaction.layers {
                            layer.rollback()
                        }
                    }
                }
                #if DEBUG || MACPROVIDER_LAB_HARNESS
                try self.recordNativeMTPStateDigest(
                    phase: .beforeAbort,
                    inputs: inputs,
                    transactions: transactions
                )
                for input in inputs {
                    self.labClearNativeMTPDrafterRecomputeDigest(requestID: input.requestID)
                    try await self.labRecomputeNativeMTPDrafterDigest(
                        targetModel: context.model,
                        requestID: input.requestID
                    )
                }
                try self.recordNativeMTPStateDigest(
                    phase: .afterAbort,
                    inputs: inputs,
                    transactions: [:]
                )
                    #endif
                return
            }
            let transactions = try self.consumeNativeMTPPendingTransactions(for: inputs)
            var finalizeCommitted = false
            defer {
                if !finalizeCommitted {
                    for transaction in transactions.values {
                        for layer in transaction.layers {
                            layer.rollback()
                        }
                    }
                }
            }
            try self.validateNativeMTPFinalizeInputs(inputs, transactions: transactions)
            #if DEBUG || MACPROVIDER_LAB_HARNESS
            let labRounds = self.labBeginNativeMTPCommittedRound(
                requestIDs: inputs.filter(\.shouldCommit).map(\.requestID)
            )
            try self.recordNativeMTPStateDigest(
                phase: .beforeFinalize,
                inputs: inputs,
                transactions: transactions,
                rounds: labRounds
            )
            #endif
            let committing = inputs.filter(\.shouldCommit).compactMap { input in
                transactions[input.requestID].map { (input, $0) }
            }
            for input in inputs where !input.shouldCommit {
                if let transaction = transactions[input.requestID] {
                    for layer in transaction.layers {
                        layer.rollback()
                    }
                }
            }
            // Advance every committing row's drafter with one packed forward
            // that also proposes each row's next token. It validates every
            // row before staging anything, and mutates no stored state.
            let advance = try await self.advanceNativeMTPDrafters(
                targetModel: context.model,
                rows: committing
            )
            // Publish every committing row's target KV and recurrent state for
            // all layers, then evaluate them together with the drafter
            // advance: one GPU wait per round instead of one per row per layer.
            var staged: [MLXArray] = []
            for (input, transaction) in committing {
                for layer in transaction.layers {
                    staged += try layer.stageCommit(inputCount: input.committedInputTokenCount)
                }
            }
            // Convert the seeds inside the same evaluation so the host
            // readback below is a plain copy, not a second GPU submit and wait.
            let seedTokens: MLXArray?
            switch advance {
            case .packed(let packed):
                let seeds = packed.proposals.asType(.int32)
                seedTokens = seeds
                staged += packed.states.flatMap { $0.cache.flatMap(\.state) }
                staged.append(seeds)
            case .stateful(let states):
                seedTokens = nil
                staged += states.flatMap { state in
                    state.cache.flatMap(\.state) + (state.seedHidden.map { [$0] } ?? [])
                }
            case nil:
                seedTokens = nil
            }
            eval(staged)
            finalizeCommitted = true
            switch advance {
            case .packed(let packed):
                if let seedTokens {
                    let seeds = seedTokens.asArray(Int32.self).map(Int.init)
                    self.storeNativeMTPDrafterAdvance(
                        requestIDs: committing.map(\.0.requestID),
                        states: packed.states,
                        seedTokens: seeds
                    )
                }
            case .stateful(let states):
                self.storeNativeMTPDrafterAdvance(
                    requestIDs: committing.map(\.0.requestID),
                    states: states,
                    seedTokens: Array(repeating: nil, count: states.count)
                )
            case nil:
                break
            }
            if advance != nil {
                #if DEBUG || MACPROVIDER_LAB_HARNESS
                for (input, transaction) in committing {
                    let committedProposalTokens = Array(transaction.proposalTokens.prefix(input.committedProposalTokenCount))
                    let committedTokens = [transaction.currentToken] + committedProposalTokens
                    try self.labRecordNativeMTPCommittedPrefix(
                        requestID: input.requestID,
                        tokens: committedTokens,
                        hidden: try Self.labHiddenColumns(
                            transaction.targetState.lastHidden,
                            count: input.committedInputTokenCount
                        ),
                        positionDeltas: transaction.targetState.positionDeltas,
                        targetBonusToken: input.acceptedTokenIDs.last ?? {
                            throw ContinuousBatchSchedulerError.unsupported("native_mtp_finalize_accepted_tokens_mismatch")
                        }()
                    )
                    try await self.labRecomputeNativeMTPDrafterDigest(
                        targetModel: context.model,
                        requestID: input.requestID,
                        sampledAtFinalize: true
                    )
                }
                #endif
            }
            // The commit advanced each row cache past the table it was last
            // recorded against; trim and materialize read that record, so it
            // must move to the committed table now, before the allocator
            // commits the same prefix (`commitNativeMTPTransaction`).
            for (input, transaction) in committing {
                try self.recordCommittedNativeMTPRow(
                    requestID: input.requestID,
                    transaction: transaction,
                    committedInputTokenCount: input.committedInputTokenCount
                )
            }
            for (input, _) in committing {
                self.invalidateDecodeSession(containing: input.requestID)
            }
            self.labResolveNumericalOracleRound(inputs)
            #if DEBUG || MACPROVIDER_LAB_HARNESS
            try self.recordNativeMTPStateDigest(
                phase: .afterFinalize,
                inputs: inputs,
                transactions: transactions,
                rounds: labRounds
            )
            #endif
        }
    }

    func installLabNativeMTPNumericalOracle(_ binding: NativeMTPLabNumericalOracle.Binding?) {
        lock.lock()
        labNativeMTPNumericalOracle = binding
        lock.unlock()
    }

    private func labCaptureTargetLogits(
        requestID: String, position: Int, tokenIDs: [Int], logits makeLogits: @autoclosure () -> MLXArray,
        speculative: Bool = false
    ) {
        lock.lock()
        let binding = labNativeMTPNumericalOracle
        lock.unlock()
        // The decode loops call this per row per step; the row's logits
        // slice is built only when an oracle wants it.
        guard let binding, binding.oracle.wantsCapture(requestID: requestID, position: position) else { return }
        let logits = makeLogits()
        for (offset, token) in tokenIDs.enumerated() {
            let step = position + offset
            guard binding.oracle.wantsCapture(requestID: requestID, position: step) else { break }
            // No extra evaluation, transfer or graph retention unless installed.
            let vector = logits[offset].asType(.float32).asArray(Float.self)
            binding.oracle.capture(
                role: binding.role, requestID: requestID, position: step,
                tokenID: token, logits: vector, speculative: speculative)
        }
    }

    private func labResolveNumericalOracleRound(_ inputs: [ContinuousBatchNativeMTPFinalizeInput]) {
        lock.lock()
        let binding = labNativeMTPNumericalOracle
        lock.unlock()
        guard let binding, binding.role == .native else { return }
        for input in inputs {
            binding.oracle.resolveNativeRound(
                requestID: input.requestID,
                acceptedTokenIDs: input.shouldCommit ? input.acceptedTokenIDs : nil)
        }
    }


    #if DEBUG || MACPROVIDER_LAB_HARNESS
    func installLabNativeMTPStateDigestObserver(_ observer: NativeMTPStateDigestObserver?) {
        lock.lock()
        labNativeMTPStateDigestObserver = observer
        lock.unlock()
    }

    func recordLabNativeMTPOrdinaryStateDigest(requestIDs: [String]) async throws {
        try await recordLabNativeMTPStateDigest(phase: .ordinaryAfterDecode, requestIDs: requestIDs)
    }

    func recordLabNativeMTPStateDigest(
        phase: NativeMTPStateDigestPhase,
        requestIDs: [String]
    ) async throws {
        lock.lock()
        let observer = labNativeMTPStateDigestObserver
        lock.unlock()
        guard let observer, !requestIDs.isEmpty else { return }
        // The digests evaluate the row and drafter state, so they run under
        // the target lock like every forward (window A2: they ran outside it,
        // beside a decode window on the same container).
        try await container.perform(nonSendable: requestIDs) { context, requestIDs in
            self.enterTargetLock(); defer { self.exitTargetLock() }
            if phase == .afterAbort {
                for requestID in requestIDs {
                    self.labClearNativeMTPDrafterRecomputeDigest(requestID: requestID)
                    try await self.labRecomputeNativeMTPDrafterDigest(
                        targetModel: context.model,
                        requestID: requestID
                    )
                }
            }
            for requestID in requestIDs {
                let digest = try self.nativeMTPStateDigest(requestID: requestID, transaction: nil)
                observer.record(NativeMTPStateDigestRecord(
                    requestID: requestID,
                    phase: phase,
                    digestSHA256: digest.combined,
                    cacheDigestSHA256: digest.cache,
                    drafterDigestSHA256: digest.drafter,
                    pendingTargetDigestSHA256: nil,
                    drafterRecomputeDigestSHA256: digest.drafterRecompute,
                    committedKVTokenCount: self.rowStateTokenCount(for: requestID),
                    proposedTokens: 0,
                    committedProposalTokens: nil
                ))
            }
        }
    }
    #endif

    /// Called on the scheduler actor, possibly while a window runs on the
    /// container: it never touches row caches itself (`retireDecodeSession`).
    func finish(requestID: String) {
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        labTraceLiveRows("finish_before", finishing: requestID)
        defer { labTraceLiveRows("finish_after", finishing: requestID) }
        #endif
        retireDecodeSession(containing: requestID)
        removeNativeMTPPendingTransaction(for: requestID)
        removeNativeMTPRowState(for: requestID)
        removeRowState(for: requestID, discardRecordedCache: false)
        releaseRetiredDecodeSessionsOnContainer()
    }

    /// Releases retired sessions on the container even when no further
    /// operation comes, so an idle backend does not keep the last session's
    /// batch buffers resident.
    private func releaseRetiredDecodeSessionsOnContainer() {
        lock.lock()
        let pending = !retiredDecodeSessions.isEmpty
        lock.unlock()
        guard pending else { return }
        Task { [weak self] in
            guard let self, self.beginOperation() else { return }
            defer { self.endOperation() }
            try? await self.container.perform { _ in
                self.enterTargetLock(); defer { self.exitTargetLock() }
                self.releaseRetiredDecodeSessions()
            }
        }
    }

    func installRetainedPagedKVCache(
        requestID: String,
        handoff: PagedKVPagedCacheHandoff,
        binding: PagedKVStorageBinding,
        recurrentCheckpoint: RecurrentStateCheckpoint?
    ) async throws {
        let unavailable = ContinuousBatchSchedulerError.unsupported("continuous_batching_retained_hybrid_cache_unavailable")
        // SPEC-039 FR-PKV12: a `glm5_next` row serves first-turn/cache-miss
        // requests only; no FR-CB10 grant covers a retained MLA handoff.
        guard !cacheKinds.contains(where: { $0.isPagedMLA || $0.isPagedIndexedKV }) else { throw unavailable }
        guard cacheKinds.contains(.recurrentMamba) else {
            guard recurrentCheckpoint == nil else { throw unavailable }
            let state = RowState(caches: handoff.caches, state: nil)
            try setRowState(state, for: requestID, binding: binding)
            return
        }
        // SPEC-038 AC-26 hybrid cached turn: attention layers come from the
        // handoff, recurrent layers from the checkpoint taken at exactly the
        // handoff length. Never a zero recurrent state.
        guard let recurrentCheckpoint,
              recurrentCheckpoint.tokenCount == handoff.logicalTokenCount
        else {
            throw unavailable
        }
        // Validate every recurrent layer's state shape before anything is
        // installed, so a malformed checkpoint fails admission (which releases
        // the reattached blocks) instead of resuming prefill on invalid state.
        let recurrentIndices = cacheKinds.indices.filter { cacheKinds[$0] == .recurrentMamba }
        let layouts = recurrentCheckpoint.states.mapValues { slots in
            slots.map { RecurrentStateSlotLayout(shape: $0.shape, dtype: $0.dtype) }
        }
        guard Self.recurrentCheckpointLayoutIsValid(
            layouts,
            recurrentLayerIndices: recurrentIndices,
            stateLayout: recurrentStateLayout
        ) else {
            throw unavailable
        }
        var attention = handoff.caches.makeIterator()
        var caches: [KVCache] = []
        for (index, kind) in cacheKinds.enumerated() {
            switch kind {
            case .pagedAttention, .slidingWindow:
                guard let cache = attention.next() else { throw unavailable }
                caches.append(cache)
            case .pagedMLA, .deepseekV4Pool, .pagedIndexedKV, .pagedQwen4ExpKV:
                throw unavailable
            case .recurrentMamba:
                guard let state = recurrentCheckpoint.states[index], !state.isEmpty else { throw unavailable }
                let cache = recurrentStateLayout.makeRecurrentCache(layer: index)
                cache.state = state
                caches.append(cache)
            }
        }
        guard attention.next() == nil else { throw unavailable }
        try setRowState(RowState(caches: caches, state: nil), for: requestID, binding: binding)
    }

    func commitTerminalKV(_ input: ContinuousBatchTerminalKVCommitInput) async throws {
        guard beginOperation() else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_backend_cancelled")
        }
        defer { endOperation() }
        let targetLayerIDs = await resolvedNativeMTPTargetLayerIDs()
        try await container.perform(nonSendable: input) { context, input in
            self.enterTargetLock(); defer { self.exitTargetLock() }
            self.releaseRetiredDecodeSessions()
            var state = self.rowState(
                for: input.requestID,
                binding: input.binding,
                initialOffset: input.committedKVTokenCount
            )
            let tokenInput = MLXArray([Int32(input.currentToken)]).reshaped([1, 1])
            let text = LMInput.Text(tokens: tokenInput)
            // SPEC-048-R009 (0.1.119): a native row also asks for the hidden
            // state at the terminal position, which a retained head folds
            // with the next turn's first token. The emission is per-call
            // output, never row state, as in prompt prefill.
            let emitHidden = self.drafterContainer != nil
                && self.nativeMTPDrafterState(for: input.requestID) != nil
            var modelState = state.state
            if emitHidden {
                modelState = modelState ?? LMOutput.State()
                modelState?[mtpEmitFlagKey] = true
                if let targetLayerIDs { modelState?[mtpTargetLayerIdsKey] = targetLayerIDs }
            }
            let output = try withPreparedCache(state.caches, lengths: text.sequenceLengths) {
                try SmallMRouteScope.build { context.model(text, cache: state.caches, state: modelState) }
            }
            var terminalHidden: MLXArray?
            if emitHidden, output.state?[mtpPositionDeltasKey] == nil,
               let hidden = output.state?[mtpLastHiddenStatesKey],
               hidden.ndim == 3, hidden.dim(0) == 1, hidden.dim(1) >= 1 {
                // `+ 0` writes a fresh buffer: the kept column never holds
                // the forward's output.
                let column = hidden[0..., (-1)..., 0...]
                terminalHidden = column + MLXArray.zeros([1], dtype: column.dtype)
            }
            eval([output.logits] + (terminalHidden.map { [$0] } ?? []))
            if !(emitHidden && state.state == nil) {
                state.state = output.state
            }
            try self.setRowState(state, for: input.requestID, binding: input.binding)
            if let terminalHidden {
                self.storeNativeMTPTerminalHidden(
                    requestID: input.requestID, position: input.committedKVTokenCount, hidden: terminalHidden)
            }
            self.invalidateDecodeSession(containing: input.requestID)
        }
    }

    func snapshotRecurrentState(requestID: String, tokenCount: Int) async -> RecurrentStateCheckpoint? {
        guard cacheKinds.contains(.recurrentMamba), beginOperation() else { return nil }
        defer { endOperation() }
        return await container.perform { _ in
            let row = self.existingRowState(for: requestID)
            guard let row else { return nil }
            if let window = row.recurrentWindow,
               window.endTokenCount != tokenCount,
               self.recurrentStateIDs(row.caches) == window.endState.map(ObjectIdentifier.init) {
                // The state is at the window end, past this boundary. Only a
                // checkpoint taken at exactly `tokenCount` is that state; with
                // none, fail closed rather than mislabel (SPEC-038 FR-CB4).
                return window.checkpoints.first { $0.tokenCount == tokenCount }
            }
            var states: [Int: [MLXArray]] = [:]
            for (index, kind) in self.cacheKinds.enumerated() where kind == .recurrentMamba {
                guard row.caches.indices.contains(index) else { return nil }
                let state = row.caches[index].state
                guard !state.isEmpty else { return nil }
                states[index] = state
            }
            eval(states.values.flatMap { $0 })
            return RecurrentStateCheckpoint(tokenCount: tokenCount, states: states)
        }
    }

    /// SPEC-024 FR-CI2a: a GLM-5-Next row (`pagedMLA` plus `recurrentMamba`
    /// layers) in the serial cache format at exactly `tokenCount`. The paged
    /// latent cache holds the `GLM5NextAttentionCache` state layout, so each
    /// sparse layer copies into a serial `GLM5NextAttentionCache`; recurrent
    /// layers copy their state. Every other layout returns nil.
    func snapshotPromptCache(requestID: String, tokenCount: Int) async -> ContinuousBatchSerialConversationCache? {
        await captureGLMPromptSnapshot(requestID: requestID, tokenCount: tokenCount, nextPromptToken: nil)
    }

    /// SPEC-024-R005: on a native-MTP row the snapshot also carries the MTP
    /// head state, copied when the head sits exactly at `tokenCount` with no
    /// tentative proposal (prefill, never mid-verify: the snapshot point is
    /// strictly inside the prompt). Its last entry consumed `nextPromptToken`.
    func snapshotPromptCacheAndHead(
        requestID: String,
        tokenCount: Int,
        nextPromptToken: Int
    ) async -> ContinuousBatchSerialConversationCache? {
        await captureGLMPromptSnapshot(requestID: requestID, tokenCount: tokenCount, nextPromptToken: nextPromptToken)
    }

    private func captureGLMPromptSnapshot(
        requestID: String,
        tokenCount: Int,
        nextPromptToken: Int?
    ) async -> ContinuousBatchSerialConversationCache? {
        guard cacheKinds.contains(where: \.isPagedMLA),
              cacheKinds.allSatisfy({ $0.isPagedMLA || $0 == .recurrentMamba }),
              beginOperation()
        else { return nil }
        defer { endOperation() }
        return await container.perform { _ -> ContinuousBatchSerialConversationCache? in
            guard let row = self.existingRowState(for: requestID),
                  row.caches.count == self.cacheKinds.count,
                  row.recurrentWindow == nil
            else { return nil }
            var layers: [KVCache] = []
            for (index, kind) in self.cacheKinds.enumerated() {
                if kind == .recurrentMamba {
                    let state = row.caches[index].state
                    guard !state.isEmpty else { return nil }
                    let cache = MambaCache()
                    cache.state = state.map { $0[.ellipsis] }
                    layers.append(cache)
                } else {
                    guard let latent = row.caches[index] as? PagedMLALatentCache,
                          latent.offset == tokenCount
                    else { return nil }
                    layers.append(Self.serialAttentionCache(copying: latent))
                }
            }
            var drafter: NativeMTPDrafterPrefixSnapshot?
            if let nextPromptToken,
               let state = self.nativeMTPDrafterState(for: requestID),
               state.nextPosition == tokenCount,
               state.proposalAppended == 0 {
                drafter = NativeMTPDrafterPrefixSnapshot(
                    cache: state.cache.map { $0.copy() },
                    nextPosition: tokenCount,
                    foldedNextToken: nextPromptToken
                )
            }
            eval(layers + (drafter?.cache ?? []))
            return ContinuousBatchSerialConversationCache(
                layers: layers, recurrentCheckpoints: [], tokenCount: tokenCount, promptSnapshot: true,
                nativeMTPDrafter: drafter)
        }
    }

    /// SPEC-024-R005 / SPEC-038 AC-26: the row's caches from a GLM-5-Next
    /// prompt snapshot at exactly `binding`'s logical length. Each sparse layer
    /// takes the snapshot's latent, pooled keys and partial windows; each
    /// recurrent layer its state. The row's arrays alias the snapshot's
    /// immutable MLX buffers until its first write, which writes a new buffer
    /// (`PagedMLALatentCache.adopt`), so the stored entry never changes. A
    /// native row's MTP head resumes from a copy of the snapshot's head state.
    /// Any layout or length mismatch fails admission before a row exists.
    func installPromptSnapshotCache(
        requestID: String,
        snapshot: ContinuousBatchSerialConversationCache,
        binding: PagedKVStorageBinding,
        restoreNativeMTPDrafter: Bool
    ) async throws {
        let unavailable = ContinuousBatchSchedulerError.unsupported("continuous_batching_prompt_snapshot_install_unavailable")
        let tokenCount = snapshot.tokenCount
        guard snapshot.promptSnapshot,
              tokenCount > 0,
              binding.currentTable.logicalTokenCount == tokenCount,
              snapshot.layers.count == cacheKinds.count,
              cacheKinds.contains(where: \.isPagedMLA),
              cacheKinds.allSatisfy({ $0.isPagedMLA || $0 == .recurrentMamba })
        else { throw unavailable }
        let drafter = restoreNativeMTPDrafter ? snapshot.nativeMTPDrafter : nil
        if restoreNativeMTPDrafter {
            guard let drafter, drafter.nextPosition == tokenCount, !drafter.cache.isEmpty else { throw unavailable }
        }
        guard beginOperation() else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_backend_cancelled")
        }
        defer { endOperation() }
        let caches = try Self.promptSnapshotRowCaches(
            snapshot,
            cacheKinds: cacheKinds,
            blockSizeTokens: blockSizeTokens,
            maxPhysicalBlocks: maxPhysicalBlocks,
            poolEpoch: poolEpoch,
            binding: binding
        )
        try setRowState(RowState(caches: caches, state: nil), for: requestID, binding: binding)
        if let drafter {
            storeNativeMTPDrafterAdvance(
                requestIDs: [requestID],
                states: [MTPDrafterState(cache: drafter.cache.map { $0.copy() }, nextPosition: tokenCount)],
                seedTokens: [nil]
            )
        }
    }

    /// Largest MTP head state a retained entry keeps (summed logical bytes);
    /// a larger head is not captured and the next hit serves ordinary.
    static let nativeMTPRetainedDrafterByteCap = 1 << 30

    static func nativeMTPRetainedDrafterFits(
        _ arrays: [MLXArray],
        cap: Int = PagedKVSharedForwardBackend.nativeMTPRetainedDrafterByteCap
    ) -> Bool {
        var total = 0
        for array in arrays {
            let (sum, overflow) = total.addingReportingOverflow(array.nbytes)
            guard !overflow, sum <= cap else { return false }
            total = sum
        }
        return true
    }

    /// SPEC-048-R009 (0.1.118): the row's committed MTP head state at a normal
    /// terminal. Only the shape every committed round leaves: no tentative
    /// proposal, no buffered depth-zero columns, every head layer at
    /// `nextPosition`, and the committed token there known, and at most
    /// `nativeMTPRetainedDrafterByteCap` bytes. Each layer's arrays are
    /// evaluated into new buffers (`+ 0` writes a fresh output; a `copy()`
    /// alone is a view of the live row's buffers), so the entry never holds
    /// the row's arrays.
    ///
    /// #2459: a row whose last steps rode the ordinary forward at depth zero
    /// (the `remaining - 1` depth cap at a length stop, or adaptation parked
    /// at zero) ends with those steps' columns buffered. They are committed
    /// (sampled token, target hidden) pairs, so they are flushed into the
    /// head first, as the row's next proposal round would, leaving the head
    /// where a final native round leaves it: at the last sampled token. A
    /// failed flush, a prompt-free drafter (whose flush leaves its fresh
    /// state at position 0), or more than `nativeMTPTerminalFlushMaxColumns`
    /// buffered columns (checked before any GPU work) retains no head.
    func snapshotNativeMTPDrafter(
        requestID: String,
        committedTokens: [Int],
        checkpointPositions: [Int]
    ) async -> NativeMTPRetainedDrafter? {
        guard drafterContainer != nil,
              pendingNativeMTPDrafterColumnCount(for: requestID) <= Self.nativeMTPTerminalFlushMaxColumns,
              beginOperation()
        else { return nil }
        defer { endOperation() }
        return await container.perform { context -> NativeMTPRetainedDrafter? in
            self.enterTargetLock(); defer { self.exitTargetLock() }
            if self.hasPendingNativeMTPDrafterColumns(for: requestID) {
                self.releaseRetiredDecodeSessions()
                // SPEC-001-R018: the terminal drafter catch-up is one GPU turn.
                let gpuTurnHeld = self.gpuTurnParticipant?.beginTurn(.decodeStep(rows: 1)) ?? false
                defer { if gpuTurnHeld { self.gpuTurnParticipant?.endTurn() } }
                do {
                    try await self.flushNativeMTPDrafterColumns(
                        targetModel: context.model,
                        requestIDs: [requestID],
                        minimumColumns: 1
                    )
                } catch {
                    return nil
                }
            }
            guard let state = self.nativeMTPDrafterState(for: requestID),
                  state.proposalAppended == 0,
                  !self.hasPendingNativeMTPDrafterColumns(for: requestID),
                  state.nextPosition > 0,
                  committedTokens.indices.contains(state.nextPosition),
                  !state.cache.isEmpty,
                  self.recurrentStateLayout == .inkling2ConvTailFourSlot
                    ? state.cache.allSatisfy({ $0.offset > 0 && $0.offset <= state.nextPosition })
                    : state.cache.allSatisfy({ $0.offset == state.nextPosition })
            else { return nil }
            // SPEC-048-R009 (0.1.119): the terminal hidden joins the head only
            // at the head's own position (entry `nextPosition` pairs it with
            // the next turn's token at `nextPosition + 1`).
            let terminal = self.takeNativeMTPTerminalHidden(requestID: requestID)
            let terminalHidden = terminal?.position == state.nextPosition ? terminal?.hidden : nil
            guard Self.nativeMTPRetainedDrafterFits(
                state.cache.flatMap(\.state) + (terminalHidden.map { [$0] } ?? [])
            ) else { return nil }
            var cache: [KVCache] = []
            for layer in state.cache {
                var copy = layer.copy()
                let arrays = copy.state
                guard !arrays.isEmpty else { return nil }
                copy.state = arrays.map { $0 + MLXArray.zeros([1], dtype: $0.dtype) }
                guard copy.offset == layer.offset else { return nil }
                cache.append(copy)
            }
            eval(cache)
            var folded: [Int: Int] = [:]
            for position in checkpointPositions where position > 0 && position <= state.nextPosition {
                folded[position] = committedTokens[position]
            }
            return NativeMTPRetainedDrafter(
                head: NativeMTPDrafterPrefixSnapshot(
                    cache: cache,
                    nextPosition: state.nextPosition,
                    foldedNextToken: committedTokens[state.nextPosition]
                ),
                foldedTokens: folded,
                terminalHidden: terminalHidden
            )
        }
    }

    /// SPEC-048-R009 (0.1.118): the row's MTP head resumes from a copy of
    /// `snapshot` at its `nextPosition`; the next prompt chunk starts there.
    /// **(0.1.119)** A snapshot with `boundaryHidden` holds the head one
    /// entry short: one drafter advance, under the target lock and as one GPU
    /// turn, folds that hidden with `foldedNextToken` (the prompt's token at
    /// `nextPosition`) before the prompt chunk. Nothing is stored unless the
    /// advance lands exactly at `nextPosition`.
    func installNativeMTPDrafter(
        requestID: String,
        snapshot: NativeMTPDrafterPrefixSnapshot
    ) async throws {
        let unavailable = ContinuousBatchSchedulerError.unsupported(
            "continuous_batching_retained_native_mtp_drafter_unavailable"
        )
        let cacheOffset = snapshot.nextPosition - (snapshot.boundaryHidden == nil ? 0 : 1)
        guard let drafterContainer,
              cacheOffset > 0,
              !snapshot.cache.isEmpty,
              recurrentStateLayout == .inkling2ConvTailFourSlot
                ? snapshot.cache.allSatisfy({ $0.offset > 0 && $0.offset <= cacheOffset })
                : snapshot.cache.allSatisfy({ $0.offset == cacheOffset })
        else { throw unavailable }
        guard beginOperation() else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_backend_cancelled")
        }
        defer { endOperation() }
        #if DEBUG
        nativeMTPDrafterInstallObserverForTest?(activeOperationCountForTest())
        #endif
        guard let boundaryShape = snapshot.boundaryHidden?.shape else {
            storeNativeMTPDrafterAdvance(
                requestIDs: [requestID],
                states: [MTPDrafterState(cache: snapshot.cache.map { $0.copy() }, nextPosition: snapshot.nextPosition)],
                seedTokens: [nil]
            )
            return
        }
        guard boundaryShape.count == 3, boundaryShape[0] == 1, boundaryShape[1] == 1 else {
            throw unavailable
        }
        try await container.perform { context in
            self.enterTargetLock(); defer { self.exitTargetLock() }
            self.releaseRetiredDecodeSessions()
            // SPEC-001-R018: the boundary fold is one GPU turn.
            let gpuTurnHeld = self.gpuTurnParticipant?.beginTurn(.decodeStep(rows: 1)) ?? false
            defer { if gpuTurnHeld { self.gpuTurnParticipant?.endTurn() } }
            guard let boundaryHidden = snapshot.boundaryHidden else { throw unavailable }
            let row = MTPPackedDrafterAdvanceRow(
                targetHidden: boundaryHidden,
                acceptedTokens: [],
                finalToken: snapshot.foldedNextToken,
                positionDeltas: nil,
                state: MTPDrafterState(cache: snapshot.cache.map { $0.copy() }, nextPosition: cacheOffset)
            )
            let folded = try await drafterContainer.perform(
                nonSendable: (row, context.model)
            ) { drafterContext, values -> (state: MTPDrafterState, seed: Int?) in
                let (row, targetModel) = values
                if let dspark = drafterContext.model as? Inkling2DSparkDraftModel {
                    #if DEBUG
                    try self.nativeMTPBoundaryFoldHookForTest?()
                    #endif
                    var state = row.state
                    try SmallMRouteScope.build {
                        dspark.commitDrafterState(
                            target: targetModel,
                            targetHidden: row.targetHidden,
                            draftTokens: MLXArray.zeros([1, 0], dtype: .int32),
                            acceptedCount: 0,
                            finalToken: MLXArray([Int32(row.finalToken)], [1, 1]),
                            positionDeltas: nil,
                            state: &state,
                            sampler: GenerateParameters(temperature: 0).sampler()
                        )
                    }
                    eval(state.cache.flatMap(\.state) + (state.seedHidden.map { [$0] } ?? []))
                    return (state, nil)
                }
                guard let drafter = drafterContext.model as? any MTPPackedStatefulDrafterModel,
                      drafter.requiresPromptPrefill, !drafter.requiresSharedTargetKV
                else { throw unavailable }
                #if DEBUG
                try self.nativeMTPBoundaryFoldHookForTest?()
                #endif
                let result = try SmallMRouteScope.build {
                    try drafter.advanceAndProposePacked(
                        target: targetModel,
                        rows: [row],
                        sampler: GenerateParameters(temperature: 0).sampler()
                    )
                }
                let seeds = result.proposals.asType(.int32)
                eval(result.states.flatMap { $0.cache.flatMap(\.state) } + [seeds])
                guard result.states.count == 1, let seed = seeds.asArray(Int32.self).first else { throw unavailable }
                return (result.states[0], Int(seed))
            }
            guard folded.state.nextPosition == snapshot.nextPosition,
                  folded.state.proposalAppended == 0,
                  self.recurrentStateLayout == .inkling2ConvTailFourSlot
                    ? folded.state.cache.allSatisfy({ $0.offset > 0 && $0.offset <= snapshot.nextPosition })
                    : folded.state.cache.allSatisfy({ $0.offset == snapshot.nextPosition })
            else { throw unavailable }
            self.storeNativeMTPDrafterAdvance(
                requestIDs: [requestID],
                states: [folded.state],
                seedTokens: [folded.seed]
            )
        }
    }

    /// Row caches for `installPromptSnapshotCache`, nil-free or throwing.
    static func promptSnapshotRowCaches(
        _ snapshot: ContinuousBatchSerialConversationCache,
        cacheKinds: [CacheKind],
        blockSizeTokens: Int,
        maxPhysicalBlocks: Int,
        poolEpoch: Int,
        binding: PagedKVStorageBinding
    ) throws -> [KVCache] {
        let unavailable = ContinuousBatchSchedulerError.unsupported("continuous_batching_prompt_snapshot_install_unavailable")
        guard snapshot.layers.count == cacheKinds.count else { throw unavailable }
        var caches: [KVCache] = []
        for (index, kind) in cacheKinds.enumerated() {
            let layer = snapshot.layers[index]
            switch kind {
            case .recurrentMamba:
                guard layer is MambaCache else { throw unavailable }
                let state = layer.state
                guard !state.isEmpty, state.allSatisfy({ $0.size > 0 }) else { throw unavailable }
                let cache = MambaCache()
                cache.state = state.map { $0[.ellipsis] }
                caches.append(cache)
            case .pagedMLA(let kpool):
                guard let serial = layer as? GLM5NextAttentionCache,
                      serial.kpool == kpool,
                      serial.offset == snapshot.tokenCount
                else { throw unavailable }
                let cache = PagedMLALatentCache(
                    kpool: kpool,
                    blockSizeTokens: blockSizeTokens,
                    maxPhysicalBlocks: maxPhysicalBlocks,
                    poolEpoch: poolEpoch,
                    binding: binding,
                    initialOffset: 0,
                    reconstructViaGather: false
                )
                cache.state = serial.state
                guard cache.offset == snapshot.tokenCount else { throw unavailable }
                caches.append(cache)
            case .pagedAttention, .slidingWindow, .deepseekV4Pool, .pagedIndexedKV, .pagedQwen4ExpKV:
                throw unavailable
            }
        }
        return caches
    }

    /// The serial `GLM5NextAttentionCache` holding a copy of `latent`'s state
    /// (same layout: latent, pooled keys, pending and folded windows).
    static func serialAttentionCache(copying latent: PagedMLALatentCache) -> GLM5NextAttentionCache {
        let cache = GLM5NextAttentionCache(kpool: latent.kpool, maxTrim: latent.maxTrim)
        cache.state = latent.state.map { $0[.ellipsis] }
        return cache
    }

    /// Reuses the FR-PKV10 materialize path on a throwaway bridge that records
    /// only this row's paged caches, so nothing outlives the call.
    func materializeSerialConversationCache(
        requestID: String,
        binding: PagedKVStorageBinding,
        tokenCount: Int,
        recurrentCheckpoints: [RecurrentStateCheckpoint]
    ) async throws -> ContinuousBatchSerialConversationCache? {
        guard cacheKinds.contains(.recurrentMamba),
              !cacheKinds.contains(where: \.isPagedMLA),
              // Inkling 2's serial cache is a per-visit `CacheList` with ring
              // windows; the flat paged history is not that layout.
              recurrentStateLayout != .inkling2ConvTailFourSlot,
              !recurrentCheckpoints.isEmpty
        else { return nil }
        guard beginOperation() else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_backend_cancelled")
        }
        defer { endOperation() }
        return try await container.perform { _ in
            self.enterTargetLock(); defer { self.exitTargetLock() }
            self.releaseRetiredDecodeSessions()
            self.invalidateDecodeSession(containing: requestID)
            let row = self.existingRowState(for: requestID)
            guard let row, row.caches.count == self.cacheKinds.count else { return nil }
            let bridge = PagedKVRuntimeContiguousCacheBridge()
            try bridge.record(caches: Self.pagedAttentionCaches(in: row.caches), binding: binding)
            var handoff = try bridge.materializeContiguousKVCache(handle: binding.handle, table: binding.currentTable)
            try handoff.trim(toLogicalTokens: tokenCount)
            var attention = handoff.caches.makeIterator()
            // Recurrent layers hold the state at exactly `tokenCount`, matching the
            // serial path's cache. An empty placeholder made the SPEC-037 codec-v2
            // capture reject the entry (`estimate_unavailable`, #2015). Hot reuse
            // overwrites these slots from the selected checkpoint either way.
            let terminal = recurrentCheckpoints.last { $0.tokenCount == tokenCount }
            var layers: [KVCache] = []
            for (index, kind) in self.cacheKinds.enumerated() {
                switch kind {
                case .pagedAttention, .slidingWindow:
                    guard let cache = attention.next() else {
                        throw PagedKVContiguousCacheBridgeError.blockTableMismatch
                    }
                    layers.append(cache)
                case .pagedMLA, .deepseekV4Pool, .pagedIndexedKV, .pagedQwen4ExpKV:
                    throw PagedKVContiguousCacheBridgeError.blockTableMismatch
                case .recurrentMamba:
                    let cache = self.recurrentStateLayout.makeRecurrentCache(layer: index)
                    if let state = terminal?.states[index] {
                        cache.state = state
                    }
                    layers.append(cache)
                }
            }
            return ContinuousBatchSerialConversationCache(
                layers: layers,
                recurrentCheckpoints: recurrentCheckpoints,
                tokenCount: tokenCount
            )
        }
    }

    func cancelInFlight() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            cancelRequested = true
            decodeSessions.removeAll()
            retiredDecodeSessions.removeAll()
            let handlesToDiscard = rows.compactMap { Self.storageHandle(in: $0.value.caches) }
            rows.removeAll()
            let discardedTransactions = Array(nativeMTPPendingTransactions.values)
            nativeMTPPendingTransactions.removeAll()
            nativeMTPDrafterStates.removeAll()
            nativeMTPDrafterSeedTokens.removeAll()
            nativeMTPPendingDrafterColumns.removeAll()
            nativeMTPPendingDrafterColumnEnd.removeAll()
            nativeMTPDrafterColumnTokenOverrides.removeAll()
            nativeMTPTerminalHidden.removeAll()
            #if DEBUG || MACPROVIDER_LAB_HARNESS
            nativeMTPDrafterRecomputeDigests.removeAll()
            labNativeMTPCommittedPrefixTokens.removeAll()
            labNativeMTPCommittedPrefixHidden.removeAll()
            labNativeMTPCommittedPrefixTargetBonus.removeAll()
            labNativeMTPPrefixPositionDeltasUnsupported.removeAll()
            labNativeMTPLastFinalizeRecomputePrefixTokens.removeAll()
            labNativeMTPNextRound.removeAll()
            #endif
            if activeOperations == 0 {
                // Cancellation is a barrier, not a terminal backend state.
                cancelRequested = false
                lock.unlock()
                discardedTransactions.forEach { $0.layers.forEach { $0.rollback() } }
                handlesToDiscard.forEach { contiguousCacheBridge?.discardContiguousCache(handle: $0) }
                continuation.resume()
            } else {
                cancellationWaiters.append(continuation)
                lock.unlock()
                discardedTransactions.forEach { $0.layers.forEach { $0.rollback() } }
                handlesToDiscard.forEach { contiguousCacheBridge?.discardContiguousCache(handle: $0) }
            }
        }
    }

    /// Ends a running window at the next step boundary once `cancelInFlight`
    /// has started, instead of finishing every remaining step.
    private func throwIfCancelRequested() throws {
        lock.lock()
        let cancelled = cancelRequested
        lock.unlock()
        if cancelled {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_backend_cancelled")
        }
    }

    private func beginOperation() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelRequested else { return false }
        activeOperations += 1
        return true
    }

    private func endOperation() {
        let waiters: [CheckedContinuation<Void, Never>]
        lock.lock()
        activeOperations = max(0, activeOperations - 1)
        if cancelRequested && activeOperations == 0 {
            waiters = cancellationWaiters
            cancellationWaiters.removeAll()
            cancelRequested = false
        } else {
            waiters = []
        }
        lock.unlock()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func rowState(
        for requestID: String,
        binding: PagedKVStorageBinding,
        initialOffset: Int
    ) -> RowState {
        lock.lock()
        defer { lock.unlock() }
        if let existing = rows[requestID] {
            return existing
        }
        return RowState(
            caches: cacheKinds.enumerated().map { layer, kind in
                switch kind {
                case .pagedAttention:
                    PagedKVCache(
                        blockSizeTokens: blockSizeTokens,
                        maxPhysicalBlocks: maxPhysicalBlocks,
                        poolEpoch: poolEpoch,
                        binding: binding,
                        initialOffset: initialOffset,
                        reconstructViaGather: false
                    )
                case .slidingWindow(let windowTokens):
                    PagedKVCache(
                        blockSizeTokens: blockSizeTokens,
                        maxPhysicalBlocks: maxPhysicalBlocks,
                        poolEpoch: poolEpoch,
                        binding: binding,
                        initialOffset: initialOffset,
                        reconstructViaGather: false,
                        attentionWindowTokens: windowTokens,
                        rollsSlidingRing: recurrentStateLayout == .inkling2ConvTailFourSlot
                    )
                case .pagedMLA(let kpool):
                    PagedMLALatentCache(
                        kpool: kpool,
                        blockSizeTokens: blockSizeTokens,
                        maxPhysicalBlocks: maxPhysicalBlocks,
                        poolEpoch: poolEpoch,
                        binding: binding,
                        initialOffset: initialOffset,
                        reconstructViaGather: false
                    )
                case .pagedIndexedKV:
                    PagedMiniMaxM3SparseCache(
                        blockSizeTokens: blockSizeTokens,
                        maxPhysicalBlocks: maxPhysicalBlocks,
                        poolEpoch: poolEpoch,
                        binding: binding,
                        initialOffset: initialOffset,
                        reconstructViaGather: false
                    )
                case .pagedQwen4ExpKV:
                    PagedQwen4ExpSparseCache(
                        blockSizeTokens: blockSizeTokens,
                        maxPhysicalBlocks: maxPhysicalBlocks,
                        poolEpoch: poolEpoch,
                        binding: binding,
                        initialOffset: initialOffset,
                        reconstructViaGather: false
                    )
                case .deepseekV4Pool:
                    preconditionFailure("DeepSeek V4 requires DeepseekV4ContinuousBatchBackend")
                case .recurrentMamba:
                    recurrentStateLayout.makeRecurrentCache(layer: layer)
                }
            },
            state: nil
        )
    }

    private func existingRowState(for requestID: String) -> RowState? {
        lock.lock()
        defer { lock.unlock() }
        return rows[requestID]
    }

    private func setRowState(
        _ state: RowState,
        for requestID: String,
        binding: PagedKVStorageBinding,
        recordContiguousCache: Bool = true
    ) throws {
        lock.lock()
        let cancelledBeforeRecord = cancelRequested
        lock.unlock()
        guard !cancelledBeforeRecord else {
            contiguousCacheBridge?.discardContiguousCache(handle: binding.handle)
            return
        }
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        if PagedKVLabTrace.enabled {
            var fields = PagedKVLabTrace.row(requestID: requestID, index: nil, caches: state.caches, binding: binding)
            fields["bridge"] = contiguousCacheBridge != nil
            PagedKVLabTrace.emit("set_row_state", fields)
        }
        do {
            if recordContiguousCache {
                try contiguousCacheBridge?.record(caches: Self.pagedAttentionCaches(in: state.caches), binding: binding)
            }
        } catch {
            var fields = PagedKVLabTrace.row(requestID: requestID, index: nil, caches: state.caches, binding: binding)
            fields["error"] = ContinuousBatchingPolicy.prefillFailureReason(error)
            PagedKVLabTrace.emit("set_row_state_throw", fields)
            throw error
        }
        #else
        if recordContiguousCache {
            try contiguousCacheBridge?.record(caches: Self.pagedAttentionCaches(in: state.caches), binding: binding)
        }
        #endif
        lock.lock()
        if !cancelRequested {
            rows[requestID] = state
            lock.unlock()
        } else {
            lock.unlock()
            contiguousCacheBridge?.discardContiguousCache(handle: binding.handle)
        }
    }

    private func removeRowState(for requestID: String, discardRecordedCache: Bool = true) {
        lock.lock()
        let removed = rows.removeValue(forKey: requestID)
        lock.unlock()
        if discardRecordedCache, let handle = removed.flatMap({ Self.storageHandle(in: $0.caches) }) {
            contiguousCacheBridge?.discard(handle: handle)
        }
    }

    private func performDecode(
        model: any LanguageModel,
        supportedInputs: [ContinuousBatchDecodeInput],
        steps: Int,
        onStep: ContinuousBatchDecodeWindowStepObserver? = nil,
        capturesDrafterColumns: Bool = true
    ) throws -> [ContinuousBatchDecodeOutcome] {
        let decodeSteps = max(1, steps)
        // A capped backend (`pagedMLA`) never forms a wider forward; the
        // scheduler splits decode steps to fit.
        guard sharedForwardFits(rows: supportedInputs.count, tokensPerRow: 1, cap: maxDecodeRowsPerForward) else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_forward_token_cap")
        }
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        let labWindow = PagedKVLabTrace.enabled ? PagedKVLabTrace.beginWindow() : 0
        let labFreshRows = PagedKVLabTrace.enabled
            ? supportedInputs.map { existingRowState(for: $0.requestID) == nil } : []
        #endif
        var rowStates = supportedInputs.map {
            self.rowState(
                for: $0.requestID,
                binding: $0.binding,
                initialOffset: $0.committedKVTokenCount
            )
        }
        let invariantStateModel = model as? any BatchInvariantDecodeStateModel
        let hasBatchedState = supportedInputs.count > 1
            && (invariantStateModel != nil || rowStates.contains(where: { $0.state != nil }))
        if hasBatchedState && invariantStateModel == nil {
            return supportedInputs.map { ContinuousBatchDecodeOutcome.rowFailure(requestID: $0.requestID) }
        }
        // Native rows riding this forward need the target hidden state of
        // every step for their drafter. Capture asks the target to emit it;
        // that output state is diagnostic only and never becomes row state.
        // A prompt-free drafter consumes no columns (the caller passes
        // `capturesDrafterColumns` false), so its held rows ride the forward
        // exactly as ordinary rows do: no emission, pipelined steps.
        let captureIndices = drafterContainer == nil || !capturesDrafterColumns
            ? []
            : supportedInputs.indices.filter { supportedInputs[$0].captureNativeMTPDrafterColumns }
        if !captureIndices.isEmpty && (hasBatchedState || rowStates.contains(where: { $0.state != nil })) {
            return supportedInputs.map { ContinuousBatchDecodeOutcome.rowFailure(requestID: $0.requestID) }
        }
        func discardAdvancedRows() {
            storeDecodeSession(nil)
            for input in supportedInputs { removeRowState(for: input.requestID) }
        }
        var capturedColumns: [Int: [(token: Int, hidden: MLXArray)]] = [:]

        let requestIDs = supportedInputs.map(\.requestID)
        // A row rides at most one session: one of these rows in another
        // route's session leaves it first.
        invalidateDecodeSession(containingAnyOf: requestIDs, exceptRoute: decodeSessionRoute)
        var session = copyDecodeSession()
        let batchedCaches: [PagedKVSharedLayerBatch]
        if let existing = session, existing.requestIDs == requestIDs {
            batchedCaches = existing.batchedCaches
            #if DEBUG || MACPROVIDER_LAB_HARNESS
            labTraceWindowRows("session_reuse", window: labWindow, inputs: supportedInputs,
                               rowStates: rowStates, batches: batchedCaches, fresh: labFreshRows)
            #endif
        } else {
            let previous = session
            #if DEBUG || MACPROVIDER_LAB_HARNESS
            labTraceWindowRows("session_rebuild_begin", window: labWindow, inputs: supportedInputs,
                               rowStates: rowStates, batches: previous?.batchedCaches ?? [], fresh: labFreshRows,
                               extra: ["previous_rids": previous?.requestIDs ?? []])
            #endif
            previous?.batchedCaches.forEach { $0.syncRowsFromBatch() }
            #if DEBUG || MACPROVIDER_LAB_HARNESS
            labTraceWindowRows("session_rebuild_prev_synced", window: labWindow, inputs: supportedInputs,
                               rowStates: rowStates, batches: previous?.batchedCaches ?? [], fresh: labFreshRows)
            #endif
            #if DEBUG
            rebuildObserverForTest?("prev_synced")
            #endif
            // While rows ride the session, its batch buffers are their only
            // K/V. Hybrid (recurrent) sessions are rebuilt every window, so
            // their rows keep their own K/V.
            batchedCaches = try makeBatchedCaches(
                from: rowStates.map(\.caches),
                attachRows: !cacheKinds.contains(.recurrentMamba)
            )
            #if DEBUG
            rebuildObserverForTest?("packed")
            #endif
            // Packing re-attached the rows that ride on; rows that left with
            // the old session get their own K/V back. Build the new batch one
            // layer at a time and drop each replaced layer as soon as its
            // successor is packed: evaluated lazily at the first forward,
            // every layer of the old batch, the joining rows' own K/V and the
            // new batch were resident together (a 16K row joining 1K/4K/8K
            // rows: an estimated 6 GB on top of the new 9 GB batch).
            let replaced = previous?.batchedCaches ?? []
            for index in batchedCaches.indices {
                batchedCaches[index].materializePacked()
                if replaced.indices.contains(index) {
                    replaced[index].releaseRowsAndBuffers()
                }
            }
            if previous != nil { storeDecodeSession(nil) }
            session = DecodeSession(
                requestIDs: requestIDs,
                batchedCaches: batchedCaches,
                compiledCaches: [],
                compiledStep: nil
            )
            #if DEBUG || MACPROVIDER_LAB_HARNESS
            labTraceWindowRows("session_rebuild_end", window: labWindow, inputs: supportedInputs,
                               rowStates: rowStates, batches: batchedCaches, fresh: labFreshRows)
            #endif
        }
        // After packing, so riding rows already left the retired buffers.
        releaseRetiredDecodeSessions(inUse: session?.id)
        let cachesAsKV = batchedCaches.map(\.cache)
        // SPEC-001-R018: one GPU turn per decode step of the window, released
        // before each step's tokens go to the observer.
        let gpuTurn = gpuTurnParticipant.map(GPUTurnScope.init)
        defer { gpuTurn?.close() }
        let decodeTurn = GPUWorkKind.decodeStep(rows: supportedInputs.count)
        let canCompile = compiledDecode
            && !hasBatchedState
            && captureIndices.isEmpty
            && cacheKinds.allSatisfy({ $0 == .pagedAttention })
            && rowStates.allSatisfy({ $0.state == nil })
            && cachesAsKV.allSatisfy { !$0.innerState().isEmpty }

        let sampledByRow: [[Int]]
        // Set when the step observer ends the window because every row in it
        // is cancelled; their partially advanced state is then not recorded.
        var endedEarly = false
        // Hybrid rows that stop mid-window: recurrent state at the stop step
        // and the step after, by row index.
        var windowCheckpoints: [Int: [RecurrentStateCheckpoint]] = [:]
        if canCompile {
            var compiledCaches: [KVCache]
            let step: CompiledDecodeStep
            if let existingStep = session?.compiledStep,
               let existing = session?.compiledCaches,
               existing.count == batchedCaches.count,
               !existing.isEmpty
            {
                compiledCaches = existing
                step = existingStep
            } else {
                compiledCaches = try model.newCache(parameters: nil)
                guard compiledCaches.count == batchedCaches.count else {
                    throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                }
                for index in compiledCaches.indices {
                    let packed = batchedCaches[index].innerState()
                    if packed.count == 2 {
                        compiledCaches[index].state = packed
                    }
                }
                eval(compiledCaches)
                step = CompiledDecodeStep(model: model, cache: compiledCaches, enabled: true)
                session?.compiledCaches = compiledCaches
                session?.compiledStep = step
            }
            var current = MLXArray(supportedInputs.map { Int32($0.currentToken) }).reshaped([supportedInputs.count, 1])
            eval(current)
            var collected: [[Int]] = supportedInputs.map { _ in [] }
            for stepIndex in 0 ..< decodeSteps {
                gpuTurn?.begin(decodeTurn)
                let logits = try SmallMRouteScope.build { step.step(current) }
                current = ContinuousBatchRowSampler.sample(
                    logits: logits[0..., -1, 0...],
                    rows: Self.samplerRows(supportedInputs, step: stepIndex)
                ).reshaped([supportedInputs.count, 1])
                eval(current)
                // Sampler dtype (uint32): no device-side conversion (#2256).
                let stepTokens = current.asArray(UInt32.self).map(Int.init)
                guard stepTokens.count == supportedInputs.count else {
                    throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_logits_shape")
                }
                for index in supportedInputs.indices {
                    labCaptureTargetLogits(
                        requestID: supportedInputs[index].requestID,
                        position: supportedInputs[index].samplerStep + stepIndex,
                        tokenIDs: [stepTokens[index]], logits: logits[index, -1, 0...].reshaped(1, -1))
                }
                for index in supportedInputs.indices {
                    collected[index].append(stepTokens[index])
                }
                try throwIfCancelRequested()
                gpuTurn?.end()
                // The compiled writeback assumes every target step ran, so
                // this path streams but never ends the window early.
                _ = onStep?(ContinuousBatchDecodeWindowStep(stepIndex: stepIndex, tokens: stepTokens))
            }
            Stream().synchronize()
            sampledByRow = collected
            let targets = supportedInputs.map(\.targetKVTokenCount)
            for index in compiledCaches.indices {
                try batchedCaches[index].writebackCompiledInnerState(
                    compiledCaches[index].innerState(),
                    targets: targets
                )
            }
        } else {
            session?.compiledStep = nil
            var currentTokens = supportedInputs.map(\.currentToken)
            var collected: [[Int]] = supportedInputs.map { _ in [] }
            let checkpointStops = decodeSteps > 1 && cacheKinds.contains(.recurrentMamba)
            var stopStepByRow: [Int: Int] = [:]
            // Rows keep each step's sampled tokens on the device as the next
            // step's input and queue that step before the host reads the
            // previous one, so the GPU never waits on the host inside a
            // window; the window end is its one draining sync. Rows with
            // batched model state need host tokens before the next forward,
            // so they read each step before queuing the next. Drafter hidden
            // capture pipelines (#2489: a held native row cost every row of
            // its window about 2.6 ms/step): each step keeps its own emitted
            // hidden state, read with that step's tokens, and the captured
            // columns are lazy gathers evaluated once at the window end.
            // Hybrid rows pipeline too (#2444: a lone Qwen3.8-27B row went
            // from 28.2 to 25.9 ms/token): a stop checkpoint is cut from the
            // recurrent state arrays the step itself produced, kept with the
            // step, not from the cache, which already holds the next step.
            var pipelined = !hasBatchedState
            #if MACPROVIDER_LAB_HARNESS
            // Lab A/B only (#2444): the pre-fix unpipelined hybrid window.
            if checkpointStops, Self.labHybridPipelineOff { pipelined = false }
            #endif
            var deviceTokens: MLXArray?
            var pendingStep: (
                index: Int, sampled: MLXArray, logits: MLXArray, state: LMOutput.State?,
                recurrent: [Int: [MLXArray]]
            )?
            /// Host side of one step. False ends the window early.
            /// `recurrent`: the batch's recurrent state after this step (empty
            /// unless `checkpointStops`).
            func readStep(
                _ stepIndex: Int, sampled: MLXArray, logits: MLXArray, state: LMOutput.State?,
                recurrent: [Int: [MLXArray]]
            ) throws -> Bool {
                // Read in the sampler's own dtype (uint32). `asArray(Int.self)`
                // converts on the device: a new op queued behind the step
                // already in flight, so the host would wait for that step and
                // the GPU would idle while the next step is built (#2256).
                let stepSampled = sampled.asArray(UInt32.self).map(Int.init)
                guard stepSampled.count == supportedInputs.count else {
                    throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_logits_shape")
                }
                for index in supportedInputs.indices {
                    labCaptureTargetLogits(
                        requestID: supportedInputs[index].requestID,
                        position: supportedInputs[index].samplerStep + stepIndex,
                        tokenIDs: [stepSampled[index]], logits: logits[index, -1, 0...].reshaped(1, -1))
                }
                #if DEBUG || MACPROVIDER_LAB_HARNESS
                if NativeMTPLabTokenTrace.enabled {
                    for (index, input) in supportedInputs.enumerated()
                    where input.samplerStep + stepIndex < NativeMTPLabTokenTrace.limit {
                        let top = NativeMTPLabTokenTrace.topTwo(logits[index, -1, 0...].reshaped(1, -1))[0]
                        let kvBefore = input.committedKVTokenCount + stepIndex
                        NativeMTPLabTokenTrace.write(requestID: input.requestID, path: "decode", [.init(
                            index: input.samplerStep + stepIndex, column: 0, width: 1, source: "target",
                            token: stepSampled[index], top1: top.top1, top2: top.top2, margin: top.margin,
                            kvBefore: kvBefore, kvAfter: kvBefore + 1
                        )])
                    }
                }
                #endif
                if !captureIndices.isEmpty {
                    guard let hidden = state?[mtpLastHiddenStatesKey],
                          hidden.ndim == 3,
                          hidden.dim(0) == supportedInputs.count,
                          hidden.dim(1) >= 1
                    else {
                        throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_decode_hidden_state")
                    }
                    for index in captureIndices {
                        capturedColumns[index, default: []].append((
                            token: stepSampled[index],
                            hidden: Self.detachedHiddenColumn(hidden, row: index)
                        ))
                    }
                }
                for index in supportedInputs.indices {
                    collected[index].append(stepSampled[index])
                }
                if checkpointStops && stepIndex + 1 < decodeSteps {
                    for (index, input) in supportedInputs.enumerated() {
                        if stopStepByRow[index] == nil,
                           Self.endsWithStopSequence(
                               history: input.generatedTokens,
                               window: collected[index],
                               stopSequences: input.stopTokenSequences
                           ) {
                            stopStepByRow[index] = stepIndex
                        }
                        // After step i the state covers committed + i + 1
                        // tokens. A model stop at step k is covered through
                        // step k; a request stop also covers its stop token,
                        // which step k + 1 feeds.
                        guard let stopStep = stopStepByRow[index], stepIndex - stopStep <= 1 else { continue }
                        windowCheckpoints[index, default: []].append(recurrentRowCheckpoint(
                            recurrent,
                            row: index,
                            tokenCount: input.committedKVTokenCount + stepIndex + 1
                        ))
                    }
                }
                currentTokens = stepSampled
                try throwIfCancelRequested()
                gpuTurn?.end()
                if let onStep, !onStep(ContinuousBatchDecodeWindowStep(stepIndex: stepIndex, tokens: stepSampled)) {
                    endedEarly = stepIndex + 1 < decodeSteps
                    return false
                }
                return true
            }
            var stopped = false
            for stepIndex in 0 ..< decodeSteps {
                gpuTurn?.begin(decodeTurn)
                let tokenInput = deviceTokens
                    ?? MLXArray(currentTokens.map(Int32.init)).reshaped([supportedInputs.count, 1])
                let text = LMInput.Text(tokens: tokenInput)
                let stepState: LMOutput.State?
                if hasBatchedState, let invariantStateModel {
                    do {
                        stepState = try invariantStateModel.batchDecodeState(
                            rowStates.map(\.state),
                            cacheOffsets: supportedInputs.map { $0.committedKVTokenCount + stepIndex }
                        )
                    } catch {
                        // A later merge failure must not leave an earlier step's
                        // advanced cache available for a retry at the old offset.
                        if stepIndex > 0 { discardAdvancedRows() }
                        return supportedInputs.map { .rowFailure(requestID: $0.requestID) }
                    }
                } else if captureIndices.isEmpty {
                    stepState = supportedInputs.count == 1 ? rowStates[0].state : nil
                } else {
                    var emit = LMOutput.State()
                    emit[mtpEmitFlagKey] = true
                    if let ids = currentNativeMTPTargetLayerIDs() { emit[mtpTargetLayerIdsKey] = ids }
                    stepState = emit
                }
                let stateBefore = checkpointStops && pipelined && stepIndex == 0
                    ? recurrentBatchStates(batchedCaches) : [:]
                let output = try withPreparedCache(cachesAsKV, lengths: text.sequenceLengths) {
                    try SmallMRouteScope.build { model(text, cache: cachesAsKV, state: stepState) }
                }
                let stepRecurrent = checkpointStops ? recurrentBatchStates(batchedCaches) : [:]
                if !stateBefore.isEmpty, Self.recurrentStateReused(before: stateBefore, after: stepRecurrent) {
                    // A layer that updates its state array in place leaves no
                    // per-step arrays to cut a checkpoint from: read each step
                    // before queuing the next, as before #2444.
                    pipelined = false
                }
                if hasBatchedState, let invariantStateModel, let stepState {
                    do {
                        try invariantStateModel.validateBatchDecodeState(output.state, against: stepState)
                    } catch {
                        // Forward already mutated the batch cache. Publish no
                        // tokens, and never reuse that cache with retained state.
                        discardAdvancedRows()
                        return supportedInputs.map { .rowFailure(requestID: $0.requestID) }
                    }
                }
                if notePaddedAttentionBypass(batchedCaches, phase: "decode") {
                    // Fail closed before sampling; the rows' caches already
                    // took this step, so they are released, not retried.
                    storeDecodeSession(nil)
                    for input in supportedInputs {
                        removeRowState(for: input.requestID)
                    }
                    return supportedInputs.map { ContinuousBatchDecodeOutcome.rowFailure(requestID: $0.requestID) }
                }
                try batchedCaches.forEach { try $0.validateBatchState() }
                let logits = output.logits
                let sampled = ContinuousBatchRowSampler.sample(
                    logits: logits[0..., -1, 0...],
                    rows: Self.samplerRows(supportedInputs, step: stepIndex)
                )
                if captureIndices.isEmpty {
                    if supportedInputs.count == 1 {
                        rowStates[0].state = output.state
                    } else if !hasBatchedState && output.state != nil {
                        return supportedInputs.map { ContinuousBatchDecodeOutcome.rowFailure(requestID: $0.requestID) }
                    }
                }
                if pipelined {
                    let next = Self.pipelinedTokenInput(sampled, rows: supportedInputs.count)
                    asyncEval(next)
                    deviceTokens = next
                    if let previous = pendingStep {
                        guard try readStep(
                            previous.index, sampled: previous.sampled, logits: previous.logits, state: previous.state,
                            recurrent: previous.recurrent
                        ) else {
                            stopped = true
                            break
                        }
                    }
                    // readStep reads only the hidden capture from a step's
                    // state; the emitted shared K/V views are not held across
                    // the next forward.
                    var pendingState: LMOutput.State?
                    if !captureIndices.isEmpty, let hidden = output.state?[mtpLastHiddenStatesKey] {
                        pendingState = LMOutput.State()
                        pendingState?[mtpLastHiddenStatesKey] = hidden
                    }
                    pendingStep = (stepIndex, sampled, logits, pendingState, stepRecurrent)
                } else if try !readStep(
                    stepIndex, sampled: sampled, logits: logits, state: output.state, recurrent: stepRecurrent
                ) {
                    stopped = true
                    break
                }
                gpuTurn?.end()
            }
            if !stopped, let last = pendingStep {
                _ = try readStep(
                    last.index, sampled: last.sampled, logits: last.logits, state: last.state, recurrent: last.recurrent
                )
            }
            sampledByRow = collected
            batchedCaches.forEach { $0.syncRowsFromBatch() }
        }

        // Every row ran the same steps: all of them, or fewer only when the
        // step observer ended the window.
        let ranSteps = sampledByRow.first?.count ?? 0
        guard sampledByRow.count == supportedInputs.count,
              ranSteps >= 1,
              ranSteps == decodeSteps || endedEarly,
              sampledByRow.allSatisfy({ $0.count == ranSteps }) else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_logits_shape")
        }
        // Hybrid recurrent decoders (Qwen3.5/Qwen3.8) are exact only when the
        // batched recurrent state is split back to rows at a token boundary.
        // Reusing a packed Mamba batch across windows can carry row-state at the
        // wrong boundary after long prefills, so force the next hybrid window to
        // rebuild from the just-synced row caches. KV-only layouts still keep the
        // reusable session that amortizes contiguous compiled decode. Inside a
        // window the packed state advances one token per step exactly as
        // one-step windows would; the window end is a token boundary.
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        labTraceWindowRows("window_commit_begin", window: labWindow, inputs: supportedInputs,
                           rowStates: rowStates, batches: batchedCaches, fresh: labFreshRows, extra: [
                               "decode_path": canCompile ? "compiled" : "eager",
                               "batched_state": hasBatchedState,
                               "capture_rows": captureIndices.count,
                               "steps": decodeSteps, "ran_steps": ranSteps, "ended_early": endedEarly,
                           ])
        #endif
        if endedEarly {
            // Every row is cancelled, or parked to recompute. Its KV now ends
            // before its block table (extended for the full window), so it
            // must not be recorded for retention or reused as a session.
            storeDecodeSession(nil)
            for input in supportedInputs {
                removeRowState(for: input.requestID)
            }
            return zip(supportedInputs, sampledByRow).map { input, tokens in
                ContinuousBatchDecodeOutcome.output(ContinuousBatchDecodeOutput(
                    requestID: input.requestID,
                    tokens: tokens
                ))
            }
        }
        storeDecodeSession(cacheKinds.contains(.recurrentMamba) ? nil : session)
        if cacheKinds.contains(.recurrentMamba) {
            for (index, input) in supportedInputs.enumerated() {
                rowStates[index].recurrentWindow = RecurrentWindowRecord(
                    endTokenCount: input.committedKVTokenCount + ranSteps,
                    endState: recurrentStateArrays(rowStates[index].caches),
                    checkpoints: windowCheckpoints[index] ?? []
                )
            }
        }
        for (index, input) in supportedInputs.enumerated() {
            try self.setRowState(rowStates[index], for: input.requestID, binding: input.binding)
        }
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        labTraceWindowRows("window_commit_end", window: labWindow, inputs: supportedInputs,
                           rowStates: rowStates, batches: batchedCaches, fresh: labFreshRows)
        #endif
        if !capturedColumns.isEmpty {
            eval(capturedColumns.values.flatMap { $0.map(\.hidden) })
            lock.lock()
            for (index, captured) in capturedColumns {
                let requestID = supportedInputs[index].requestID
                // Column `i` holds the token sampled at output position
                // `samplerStep + i`.
                let start = supportedInputs[index].samplerStep
                var columns = captured
                if let override = nativeMTPDrafterColumnTokenOverrides[requestID],
                   override.position >= start, override.position < start + columns.count {
                    columns[override.position - start].token = override.token
                    nativeMTPDrafterColumnTokenOverrides.removeValue(forKey: requestID)
                }
                nativeMTPPendingDrafterColumns[requestID, default: []].append(contentsOf: columns)
                nativeMTPPendingDrafterColumnEnd[requestID] = start + columns.count
            }
            lock.unlock()
        }
        return zip(supportedInputs, sampledByRow).map { input, tokens in
            ContinuousBatchDecodeOutcome.output(ContinuousBatchDecodeOutput(
                requestID: input.requestID,
                tokens: tokens
            ))
        }
    }

    /// True when the row's history (before the window, then this window's
    /// tokens) ends with one of its stop sequences: the scheduler's stop rule
    /// without copying the whole history every step.
    static func endsWithStopSequence(history: [Int], window: [Int], stopSequences: [[Int]]) -> Bool {
        stopSequences.contains { sequence in
            guard !sequence.isEmpty, sequence.count <= history.count + window.count else { return false }
            let fromHistory = history.suffix(max(0, sequence.count - window.count))
            return Array(fromHistory) + window.suffix(sequence.count - fromHistory.count) == sequence
        }
    }

    /// `row`'s recurrent state from `batchStates` (`recurrentBatchStates`
    /// taken right after the step it covers), as a checkpoint. A gather
    /// allocates its own output, so evaluating it detaches the checkpoint
    /// from the packed state.
    private func recurrentRowCheckpoint(
        _ batchStates: [Int: [MLXArray]],
        row: Int,
        tokenCount: Int
    ) -> RecurrentStateCheckpoint {
        let rowIndex = MLXArray([Int32(row)])
        let states = batchStates.mapValues { $0.map { $0.take(rowIndex, axis: 0) } }
        eval(states.values.flatMap { $0 })
        return RecurrentStateCheckpoint(tokenCount: tokenCount, states: states)
    }

    /// The batch's recurrent state arrays by layer. Recurrent layers store
    /// each step's state as new arrays, so arrays taken after a step keep
    /// that step's values after the next step is queued (#2444);
    /// `recurrentStateReused` detects a layer that does not.
    private func recurrentBatchStates(_ batchedCaches: [PagedKVSharedLayerBatch]) -> [Int: [MLXArray]] {
        var states: [Int: [MLXArray]] = [:]
        for (index, kind) in cacheKinds.enumerated() where kind == .recurrentMamba {
            states[index] = batchedCaches[index].cache.state
        }
        return states
    }

    /// The next step's token input, built on device from the sampler's
    /// uint32 tokens. It is cast to int32, the dtype the host path feeds, so a
    /// model that derives cache state from the token ids (Qwen4-Exp's n-gram
    /// slot) keeps one slot dtype and a row prefilled later still packs.
    static func pipelinedTokenInput(_ sampled: MLXArray, rows: Int) -> MLXArray {
        sampled.reshaped([rows, 1]).asType(.int32)
    }

    /// True when a step left any recurrent layer's state array object the one
    /// it had before the step (an in-place update), or changed its layout.
    static func recurrentStateReused(before: [Int: [MLXArray]], after: [Int: [MLXArray]]) -> Bool {
        guard before.keys.sorted() == after.keys.sorted() else { return true }
        for (layer, arrays) in before {
            guard let next = after[layer], next.count == arrays.count else { return true }
            let previousIDs = Set(arrays.map(ObjectIdentifier.init))
            if next.contains(where: { previousIDs.contains(ObjectIdentifier($0)) }) { return true }
        }
        return false
    }

    #if MACPROVIDER_LAB_HARNESS
    /// Lab A/B only (#2444): `MACPROVIDER_LAB_HYBRID_PIPELINE=off` decodes
    /// hybrid windows unpipelined, as before the fix.
    static let labHybridPipelineOff =
        ProcessInfo.processInfo.environment["MACPROVIDER_LAB_HYBRID_PIPELINE"] == "off"
    #endif

    private func recurrentStateArrays(_ caches: [KVCache]) -> [MLXArray] {
        cacheKinds.indices
            .filter { cacheKinds[$0] == .recurrentMamba && caches.indices.contains($0) }
            .flatMap { caches[$0].state }
    }

    private func recurrentStateIDs(_ caches: [KVCache]) -> [ObjectIdentifier] {
        recurrentStateArrays(caches).map(ObjectIdentifier.init)
    }

    /// The route of the decode session a window on this task uses: the
    /// request route the scheduler set, else the process route.
    private var decodeSessionRoute: SmallMRoute {
        SmallMRouteScope.current ?? SmallMRoute.processRoute
    }

    private func copyDecodeSession() -> DecodeSession? {
        let route = decodeSessionRoute
        lock.lock()
        defer { lock.unlock() }
        return decodeSessions[route]
    }

    /// Per-row target top-1 IDs (`proposalCount` proposal positions, then the
    /// bonus position) from one argmax and one host transfer per packed round.
    static func packedTopTokenIDs(rows: [(proposalLogits: MLXArray, bonusLogits: MLXArray)]) -> [[Int]] {
        var logits: [MLXArray] = []
        var counts: [Int] = []
        logits.reserveCapacity(rows.count * 2)
        counts.reserveCapacity(rows.count)
        for row in rows {
            var count = 0
            if row.proposalLogits.ndim == 2, row.proposalLogits.dim(0) > 0 {
                logits.append(row.proposalLogits)
                count += row.proposalLogits.dim(0)
            }
            logits.append(row.bonusLogits)
            count += row.bonusLogits.dim(0)
            counts.append(count)
        }
        guard !logits.isEmpty else { return rows.map { _ in [] } }
        let flat = argMax(concatenated(logits, axis: 0), axis: -1).asType(.int32).asArray(Int32.self)
        var result: [[Int]] = []
        result.reserveCapacity(rows.count)
        var start = 0
        for count in counts {
            result.append(flat[start ..< start + count].map(Int.init))
            start += count
        }
        return result
    }

    /// Per-row target-selected IDs at every verified position. Greedy rows
    /// take the argmax; a sampled row samples position `i` with its own
    /// sampler at step `samplerStep + i`, exactly the draw ordinary decode
    /// makes for the token at that step. The row sampler is a pure function
    /// of (seed, step, logits), so draws at rejected positions consume no
    /// state that a later emitted token depends on.
    static func packedTargetTokenIDs(
        rows: [(proposalLogits: MLXArray, bonusLogits: MLXArray)],
        samplers: [ContinuousBatchRowSampler.Row]
    ) -> [[Int]] {
        guard samplers.count == rows.count,
              samplers.contains(where: { $0.temperature != 0 }) else {
            return packedTopTokenIDs(rows: rows)
        }
        var logits: [MLXArray] = []
        var positionSamplers: [ContinuousBatchRowSampler.Row] = []
        var counts: [Int] = []
        for (row, sampler) in zip(rows, samplers) {
            var count = 0
            if row.proposalLogits.ndim == 2, row.proposalLogits.dim(0) > 0 {
                logits.append(row.proposalLogits)
                count += row.proposalLogits.dim(0)
            }
            logits.append(row.bonusLogits)
            count += row.bonusLogits.dim(0)
            for position in 0 ..< count {
                positionSamplers.append(ContinuousBatchRowSampler.Row(
                    temperature: sampler.temperature,
                    topP: sampler.topP,
                    samplerSeed: sampler.samplerSeed,
                    samplerStep: sampler.samplerStep + position
                ))
            }
            counts.append(count)
        }
        let flat = ContinuousBatchRowSampler.sample(
            logits: concatenated(logits, axis: 0),
            rows: positionSamplers
        ).asType(.int32).asArray(Int32.self)
        var result: [[Int]] = []
        result.reserveCapacity(rows.count)
        var start = 0
        for count in counts {
            result.append(flat[start ..< start + count].map(Int.init))
            start += count
        }
        return result
    }

    #if DEBUG || MACPROVIDER_LAB_HARNESS
    private func labNativeMTPObserverInstalled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return labNativeMTPStateDigestObserver != nil
    }

    private static func labHiddenColumns(_ hidden: MLXArray, count: Int) throws -> [MLXArray] {
        guard hidden.ndim == 3, hidden.dim(0) == 1, hidden.dim(1) >= count else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_invalid_committed_hidden_history")
        }
        return (0..<count).map { hidden[0..., $0 ... $0, 0...] }
    }

    private func labRecordNativeMTPCommittedPrefix(
        requestID: String,
        tokens: [Int],
        hidden: [MLXArray],
        positionDeltas: MLXArray?,
        targetBonusToken: Int,
        startsFresh: Bool = false
    ) throws {
        try requireTargetLockHeld("lab_record_committed_prefix")
        guard labNativeMTPObserverInstalled(), !tokens.isEmpty else { return }
        guard tokens.count == hidden.count else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_drafter_recompute_shape_mismatch")
        }
        eval(hidden)
        lock.lock()
        if startsFresh {
            labNativeMTPCommittedPrefixTokens.removeValue(forKey: requestID)
            labNativeMTPCommittedPrefixHidden.removeValue(forKey: requestID)
        }
        labNativeMTPCommittedPrefixTokens[requestID, default: []].append(contentsOf: tokens)
        labNativeMTPCommittedPrefixHidden[requestID, default: []].append(contentsOf: hidden)
        labNativeMTPCommittedPrefixTargetBonus[requestID] = targetBonusToken
        if positionDeltas != nil {
            labNativeMTPPrefixPositionDeltasUnsupported.insert(requestID)
        }
        nativeMTPDrafterRecomputeDigests.removeValue(forKey: requestID)
        lock.unlock()
    }

    private func labNativeMTPFlushPrefixTokens(
        requestID: String,
        columns: [(token: Int, hidden: MLXArray)]
    ) throws -> [Int] {
        guard labNativeMTPObserverInstalled(), !columns.isEmpty else { return [] }
        lock.lock()
        let previousTargetBonus = labNativeMTPCommittedPrefixTargetBonus[requestID]
        lock.unlock()
        guard let previousTargetBonus else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_drafter_recompute_missing_target_bonus")
        }
        return [previousTargetBonus] + columns.dropLast().map(\.token)
    }

    private func labSnapshotNativeMTPPendingColumns(
        requestIDs: [String]
    ) -> [String: [(token: Int, hidden: MLXArray)]] {
        lock.lock()
        defer { lock.unlock() }
        var snapshot: [String: [(token: Int, hidden: MLXArray)]] = [:]
        for requestID in requestIDs {
            if let columns = nativeMTPPendingDrafterColumns[requestID], !columns.isEmpty {
                snapshot[requestID] = columns
            }
        }
        return snapshot
    }

    private func labClearNativeMTPDrafterRecomputeDigest(requestID: String) {
        lock.lock()
        nativeMTPDrafterRecomputeDigests.removeValue(forKey: requestID)
        lock.unlock()
    }

    /// The independent recompute re-prepares a drafter over the row's whole
    /// committed prefix, so it costs O(context) per call; run on every
    /// finalize it grew window J's finalize phase from 117 to 168 ms over
    /// ~450 tokens. At finalize (`sampledAtFinalize`) it runs on a row's
    /// first committed round and then once each time the prefix crosses
    /// another multiple of this many tokens (the glm5_next paged-KV block).
    /// Prefill, prompt-chunk, flush and abort sites still recompute on every
    /// call; they run once per request or rarely.
    static let labDrafterRecomputeIntervalTokens = 256

    static func labDrafterRecomputeDue(
        lastRecomputedPrefixTokens: Int?,
        prefixTokens: Int,
        intervalTokens: Int = labDrafterRecomputeIntervalTokens
    ) -> Bool {
        guard let lastRecomputedPrefixTokens else { return true }
        return prefixTokens / intervalTokens > lastRecomputedPrefixTokens / intervalTokens
    }

    private func labRecomputeNativeMTPDrafterDigest(
        targetModel: any LanguageModel,
        requestID: String,
        sampledAtFinalize: Bool = false
    ) async throws {
        try requireTargetLockHeld("lab_recompute_drafter_digest")
        guard labNativeMTPObserverInstalled(), let drafterContainer else { return }
        lock.lock()
        let tokens = labNativeMTPCommittedPrefixTokens[requestID] ?? []
        let hidden = labNativeMTPCommittedPrefixHidden[requestID] ?? []
        let unsupportedPositionDeltas = labNativeMTPPrefixPositionDeltasUnsupported.contains(requestID)
        let targetBonus = labNativeMTPCommittedPrefixTargetBonus[requestID]
        let actualSeed = nativeMTPDrafterSeedTokens[requestID]
        let lastRecomputedPrefixTokens = labNativeMTPLastFinalizeRecomputePrefixTokens[requestID]
        lock.unlock()
        guard actualSeed != nil, let targetBonus, !tokens.isEmpty else { return }
        guard !sampledAtFinalize || Self.labDrafterRecomputeDue(
            lastRecomputedPrefixTokens: lastRecomputedPrefixTokens,
            prefixTokens: tokens.count
        ) else { return }
        guard tokens.count == hidden.count else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_drafter_recompute_shape_mismatch")
        }
        guard !unsupportedPositionDeltas else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_drafter_recompute_position_deltas_unsupported")
        }
        let prompt = MLXArray(tokens.map(Int32.init)).reshaped([1, tokens.count])
        let targetHidden = hidden.count == 1 ? hidden[0] : concatenated(hidden, axis: 1)
        let recomputed = try await drafterContainer.perform(
            nonSendable: (targetModel, prompt, targetHidden, targetBonus)
        ) { drafterContext, values in
            let (targetModel, prompt, targetHidden, targetBonus) = values
            guard let served = drafterContext.model as? any StatefulMTPDrafterModel else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_stateful_drafter_required")
            }
            // The recorded prefix already starts at the drafter's prompt
            // window, and the live drafter keeps every column committed after
            // it; replay all of it rather than window it again.
            let drafter: any StatefulMTPDrafterModel
            if let windowed = served as? GLM5NextMTPDraftModel {
                drafter = GLM5NextMTPDraftModel(
                    windowed.configuration, maximumDepth: windowed.maximumDepth, promptWindow: Int.max)
            } else {
                drafter = served
            }
            var state = drafter.makeState(parameters: nil)
            try SmallMRouteScope.build {
                drafter.prepareDrafterState(
                    target: targetModel,
                    promptTokens: prompt,
                    targetHidden: targetHidden,
                    firstBonus: MLXArray([Int32(targetBonus)]),
                    positionDeltas: nil,
                    state: &state,
                    sampler: GenerateParameters(temperature: 0).sampler()
                )
            }
            eval(state.cache.flatMap(\.state)
                 + (state.seedToken.map { [$0] } ?? [])
                 + (state.seedHidden.map { [$0] } ?? []))
            return (
                state: state,
                seed: state.seedToken?.asType(.int32).asArray(Int32.self).first.map(Int.init)
            )
        }
        let recomputedDigest = try Self.nativeMTPDrafterStateDigest(
            state: recomputed.state,
            seed: recomputed.seed,
            pendingColumns: []
        )
        // Packed advancement and full-prefix preparation use different matmul
        // shapes. SPEC-048 permits accumulation-order drift in drafter state;
        // retain its recomputed digest as evidence without rejecting finalize.
        lock.lock()
        nativeMTPDrafterRecomputeDigests[requestID] = recomputedDigest
        if sampledAtFinalize {
            labNativeMTPLastFinalizeRecomputePrefixTokens[requestID] = tokens.count
        }
        lock.unlock()
    }
    #endif

    private func storeNativeMTPTerminalHidden(requestID: String, position: Int, hidden: MLXArray) {
        lock.lock()
        nativeMTPTerminalHidden[requestID] = (position, hidden)
        lock.unlock()
    }

    private func takeNativeMTPTerminalHidden(requestID: String) -> (position: Int, hidden: MLXArray)? {
        lock.lock()
        defer { lock.unlock() }
        return nativeMTPTerminalHidden.removeValue(forKey: requestID)
    }

    private func nativeMTPDrafterState(for requestID: String) -> MTPDrafterState? {
        lock.lock()
        defer { lock.unlock() }
        return nativeMTPDrafterStates[requestID]
    }

    private func nativeMTPDrafterSeedToken(for requestID: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return nativeMTPDrafterSeedTokens[requestID]
    }

    private func storeNativeMTPDrafterAdvance(
        requestIDs: [String],
        states: [MTPDrafterState],
        seedTokens: [Int?]
    ) {
        lock.lock()
        for (index, requestID) in requestIDs.enumerated() {
            nativeMTPDrafterStates[requestID] = states[index]
            nativeMTPDrafterSeedTokens[requestID] = seedTokens[index]
        }
        lock.unlock()
    }

    private func prepareNativeMTPDrafterState(
        targetModel: any LanguageModel,
        prompt: MLXArray,
        targetHidden: MLXArray,
        positionDeltas: MLXArray?,
        firstBonusToken: Int,
        requestID: String
    ) async throws {
        try requireTargetLockHeld("prepare_drafter_state")
        guard let drafterContainer else { return }
        guard targetHidden.ndim == 3,
              targetHidden.dim(0) == 1,
              targetHidden.dim(1) >= prompt.dim(1)
        else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_invalid_prompt_hidden_state")
        }
        let prepared = try await drafterContainer.perform(
            nonSendable: (targetModel, prompt, targetHidden, firstBonusToken, positionDeltas)
        ) { drafterContext, values in
            let (targetModel, prompt, targetHidden, firstBonusToken, positionDeltas) = values
            guard let statefulDrafter = drafterContext.model as? any StatefulMTPDrafterModel else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_stateful_drafter_required")
            }
            let sampler = GenerateParameters(temperature: 0).sampler()
            var state = statefulDrafter.makeState(parameters: nil)
            try SmallMRouteScope.build {
                statefulDrafter.prepareDrafterState(
                    target: targetModel,
                    promptTokens: prompt,
                    targetHidden: targetHidden,
                    firstBonus: MLXArray([Int32(firstBonusToken)]),
                    positionDeltas: positionDeltas,
                    state: &state,
                    sampler: sampler
                )
            }
            eval(state.cache.flatMap(\.state)
                 + (state.seedToken.map { [$0] } ?? [])
                 + (state.seedHidden.map { [$0] } ?? []))
            return (
                state: state,
                seed: state.seedToken?.asType(.int32).asArray(Int32.self).first.map(Int.init),
                promptWindow: (statefulDrafter as? GLM5NextMTPDraftModel)?.promptWindow
            )
        }
        storeNativeMTPDrafterAdvance(requestIDs: [requestID], states: [prepared.state], seedTokens: [prepared.seed])
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        // Record only the columns the drafter prefilled (its prompt window).
        let recordedStart = prepared.promptWindow.map { max(0, prompt.dim(1) - $0) } ?? 0
        try labRecordNativeMTPCommittedPrefix(
            requestID: requestID,
            tokens: Array(prompt.asArray(Int32.self).map(Int.init).dropFirst(recordedStart)),
            hidden: Array(try Self.labHiddenColumns(targetHidden, count: prompt.dim(1)).dropFirst(recordedStart)),
            positionDeltas: positionDeltas,
            targetBonusToken: firstBonusToken
        )
        try await labRecomputeNativeMTPDrafterDigest(targetModel: targetModel, requestID: requestID)
        #endif
    }

    /// Advances a native row's drafter over one prompt chunk `[c, c+n)` of a
    /// chunked prefill: the drafter consumes `embed(prompt[c+1 ..< c+n+1])`
    /// paired with target hidden states `c ..< c+n`, at position `c`, which
    /// is the slice of the single-pass shifted-prompt seeding this chunk
    /// owns. The tail token is the next prompt token for a non-final chunk
    /// and the sampled first token for the final one. With a prompt window
    /// starting at `w` (`nativeMTPPromptWindowStart`), only columns `>= w`
    /// are fed, as the windowed single-pass seeding does: the chunk holding
    /// `w` starts from an empty drafter state, and each later chunk must find
    /// the state the previous chunk left at exactly position `c - w`.
    private func advanceNativeMTPDrafterOverPromptChunk(
        targetModel: any LanguageModel,
        input: ContinuousBatchPrefillInput,
        targetHidden: MLXArray,
        positionDeltas: MLXArray?,
        tailToken: Int
    ) async throws {
        try requireTargetLockHeld("advance_drafter_prompt_chunk")
        guard let drafterContainer else { return }
        // A drafter that keeps nothing from the prompt (the Gemma 4
        // assistant attends over the target's K/V) is left by single-pass
        // seeding with its fresh state and no seed; every chunk leaves the
        // same. Its packed advance needs the target K/V of a verified round,
        // which a prompt chunk has not got (#2328).
        if let promptFreeState = try await Self.promptFreeDrafterState(drafterContainer) {
            storeNativeMTPDrafterAdvance(
                requestIDs: [input.requestID],
                states: [promptFreeState],
                seedTokens: [nil]
            )
            #if DEBUG || MACPROVIDER_LAB_HARNESS
            try labRecordNativeMTPCommittedPrefix(
                requestID: input.requestID,
                tokens: input.promptTokens,
                hidden: try Self.labHiddenColumns(targetHidden, count: input.promptTokens.count),
                positionDeltas: positionDeltas,
                targetBonusToken: tailToken,
                startsFresh: input.promptTokenOffset == 0
            )
            #endif
            return
        }
        let chunkCount = input.promptTokens.count
        guard targetHidden.ndim == 3,
              targetHidden.dim(0) == 1,
              targetHidden.dim(1) >= chunkCount
        else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_invalid_prompt_hidden_state")
        }
        let windowStart = input.nativeMTPPromptWindowStart
        guard windowStart >= 0, windowStart < input.promptTokenOffset + chunkCount else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_invalid_prompt_window")
        }
        let skipped = Self.nativeMTPPromptChunkSkippedColumns(
            promptTokenOffset: input.promptTokenOffset,
            windowStart: windowStart
        )
        let priorState: MTPDrafterState?
        if input.promptTokenOffset <= windowStart {
            priorState = nil
        } else {
            guard let stored = nativeMTPDrafterState(for: input.requestID),
                  stored.nextPosition == input.promptTokenOffset - windowStart,
                  stored.proposalAppended == 0
            else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_drafter_state")
            }
            priorState = stored
        }
        let row = (
            hidden: targetHidden[0..., skipped ..< chunkCount, 0...],
            acceptedTokens: Array(input.promptTokens.dropFirst(skipped + 1)),
            positionDeltas: positionDeltas
        )
        let advanced = try await drafterContainer.perform(
            nonSendable: (targetModel, row, priorState)
        ) { drafterContext, values -> (state: MTPDrafterState, seed: Int?) in
            let (targetModel, row, priorState) = values
            if let dspark = drafterContext.model as? Inkling2DSparkDraftModel {
                var state = priorState ?? dspark.makeState(parameters: nil)
                let hiddenCount = row.hidden.dim(1)
                guard hiddenCount > 0 else {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_invalid_prompt_hidden_state")
                }
                try SmallMRouteScope.build {
                    dspark.commitDrafterState(
                        target: targetModel,
                        targetHidden: row.hidden,
                        draftTokens: MLXArray.zeros([1, 0], dtype: .int32),
                        acceptedCount: hiddenCount - 1,
                        finalToken: MLXArray([Int32(tailToken)], [1, 1]),
                        positionDeltas: row.positionDeltas,
                        state: &state,
                        sampler: GenerateParameters(temperature: 0).sampler()
                    )
                }
                eval(state.cache.flatMap(\.state) + (state.seedHidden.map { [$0] } ?? []))
                return (state: state, seed: nil)
            }
            guard let drafter = drafterContext.model as? any MTPPackedStatefulDrafterModel else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_drafter_required")
            }
            let result = try SmallMRouteScope.build {
                try drafter.advanceAndProposePacked(
                    target: targetModel,
                    rows: [MTPPackedDrafterAdvanceRow(
                        targetHidden: row.hidden,
                        acceptedTokens: row.acceptedTokens,
                        finalToken: tailToken,
                        positionDeltas: row.positionDeltas,
                        state: priorState ?? drafter.makeState(parameters: nil)
                    )],
                    sampler: GenerateParameters(temperature: 0).sampler()
                )
            }
            guard let state = result.states.first else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_drafter_state")
            }
            eval(state.cache.flatMap(\.state) + [result.proposals])
            return (
                state: state,
                seed: result.proposals.asType(.int32).asArray(Int32.self).first.map(Int.init)
            )
        }
        // Only the final chunk's proposal follows a committed token; an
        // earlier chunk's would be a guess about the next prompt token.
        storeNativeMTPDrafterAdvance(
            requestIDs: [input.requestID],
            states: [advanced.state],
            seedTokens: [input.isFinalChunk ? advanced.seed : nil]
        )
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        try labRecordNativeMTPCommittedPrefix(
            requestID: input.requestID,
            tokens: Array(input.promptTokens.dropFirst(skipped)),
            hidden: Array(try Self.labHiddenColumns(targetHidden, count: chunkCount).dropFirst(skipped)),
            positionDeltas: positionDeltas,
            targetBonusToken: tailToken,
            startsFresh: priorState == nil
        )
        try await labRecomputeNativeMTPDrafterDigest(targetModel: targetModel, requestID: input.requestID)
        #endif
    }

    /// Leading columns of prompt chunk `[promptTokenOffset, ...)` that lie
    /// before the drafter's prompt window and are not fed to it.
    static func nativeMTPPromptChunkSkippedColumns(promptTokenOffset: Int, windowStart: Int) -> Int {
        max(0, windowStart - promptTokenOffset)
    }

    /// The fresh state of a drafter that keeps nothing from committed
    /// columns (`requiresPromptPrefill` false: it attends over the target's
    /// K/V, like the Gemma 4 assistant), or nil for a drafter that must
    /// consume them.
    private static func promptFreeDrafterState(_ drafterContainer: MTPDrafterContainer) async throws -> MTPDrafterState? {
        try await drafterContainer.perform(nonSendable: ()) { drafterContext, _ in
            guard let drafter = drafterContext.model as? any StatefulMTPDrafterModel else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_stateful_drafter_required")
            }
            return drafter.requiresPromptPrefill ? nil : drafter.makeState(parameters: nil)
        }
    }

    /// Row `row`'s last-position hidden state as a `[1, 1, hidden]` array
    /// with its own buffer. A slice would share the whole `[B, T, hidden]`
    /// batch output, so a buffered column would pin every row's state; a
    /// gather always allocates its output, and evaluation detaches it from
    /// the batch output.
    static func detachedHiddenColumn(_ hidden: MLXArray, row: Int) -> MLXArray {
        hidden[0..., (-1)..., 0...].take(MLXArray([Int32(row)]), axis: 0)
    }

    /// Bounds each held row's buffer at `nativeMTPDrafterColumnCap`: a
    /// capturing row that this `steps`-step window would take past the cap
    /// catches its drafter up first, with one packed advance. A row whose
    /// drafter cannot advance fails alone and is left out of the window; its
    /// batch peers decode as usual.
    private func catchingUpNativeMTPDrafterColumnsAtCap(
        targetModel: any LanguageModel,
        inputs: [ContinuousBatchDecodeInput],
        steps: Int
    ) async -> (decodable: [ContinuousBatchDecodeInput], failed: [ContinuousBatchDecodeOutcome]) {
        let minimumColumns = max(1, nativeMTPDrafterColumnCap - steps + 1)
        let dueIDs = inputs.filter(\.captureNativeMTPDrafterColumns).map(\.requestID).filter {
            pendingNativeMTPDrafterColumnCount(for: $0) >= minimumColumns
        }
        guard !dueIDs.isEmpty else { return (inputs, []) }
        do {
            // SPEC-001-R018: the catch-up before a decode window is its own GPU turn.
            let gpuTurnHeld = gpuTurnParticipant?.beginTurn(.decodeStep(rows: dueIDs.count)) ?? false
            defer { if gpuTurnHeld { gpuTurnParticipant?.endTurn() } }
            try await flushNativeMTPDrafterColumns(
                targetModel: targetModel,
                requestIDs: dueIDs,
                minimumColumns: minimumColumns
            )
            return (inputs, [])
        } catch {
            ContinuousBatchingPolicy.logForwardFailed(error)
            let failed = Set(dueIDs)
            return (
                inputs.filter { !failed.contains($0.requestID) },
                dueIDs.map { .rowFailure(requestID: $0) }
            )
        }
    }

    /// #2328 R015 gated cells: the fresh state a prompt-free drafter (the
    /// Gemma 4 assistant) is left with by a held window, or nil when no row
    /// of the window is held or the drafter consumes columns. Buffering
    /// columns for such a drafter made the shared forward emit drafter state
    /// and read every step on the host before queuing the next, costing every
    /// row of the window about 2.3 ms per token (s2/s4 cells 0.949/0.958),
    /// for columns the flush then discarded.
    private func promptFreeDrafterStateForHeldRows(_ inputs: [ContinuousBatchDecodeInput]) async -> MTPDrafterState? {
        guard let drafterContainer, inputs.contains(where: \.captureNativeMTPDrafterColumns) else { return nil }
        return (try? await Self.promptFreeDrafterState(drafterContainer)) ?? nil
    }

    /// Leaves each held row that decoded with the state the column flush
    /// gives a prompt-free drafter (`flushNativeMTPDrafterColumns`): its
    /// fresh state and no seed, as an unseeded prefill also leaves it. Its
    /// next native round proposes nothing and verifies one column, whose
    /// finalize proposes from that round's target hidden state and K/V.
    private func storePromptFreeHeldDrafterState(
        _ state: MTPDrafterState,
        inputs: [ContinuousBatchDecodeInput],
        outcomes: [ContinuousBatchDecodeOutcome]
    ) {
        let decoded = Set(outcomes.compactMap { outcome -> String? in
            if case .output(let output) = outcome { return output.requestID }
            return nil
        })
        lock.lock()
        for input in inputs where input.captureNativeMTPDrafterColumns && decoded.contains(input.requestID)
            && nativeMTPDrafterStates[input.requestID] != nil {
            nativeMTPDrafterStates[input.requestID] = state
            nativeMTPDrafterSeedTokens.removeValue(forKey: input.requestID)
            nativeMTPPendingDrafterColumns.removeValue(forKey: input.requestID)
        }
        lock.unlock()
    }

    /// SPEC-018 §3.12 (v0.3.30): the buffered columns are the row's
    /// consecutive committed positions up to `nativeMTPPendingDrafterColumnEnd`,
    /// so a column already stored is rewritten in place; one not stored yet
    /// (a streamed window step) is rewritten when its window stores it.
    func replaceNativeMTPDrafterColumnToken(requestID: String, position: Int, token: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let end = nativeMTPPendingDrafterColumnEnd[requestID], position < end else {
            nativeMTPDrafterColumnTokenOverrides[requestID] = (position, token)
            return
        }
        guard var columns = nativeMTPPendingDrafterColumns[requestID] else { return }
        let index = columns.count - (end - position)
        guard index >= 0 else { return }
        columns[index].token = token
        nativeMTPPendingDrafterColumns[requestID] = columns
    }

    private func pendingNativeMTPDrafterColumnCount(for requestID: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return nativeMTPPendingDrafterColumns[requestID]?.count ?? 0
    }

    private func hasPendingNativeMTPDrafterColumns(for requestID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !(nativeMTPPendingDrafterColumns[requestID]?.isEmpty ?? true)
    }

    /// Feeds each listed row's buffered depth-zero columns to its drafter
    /// with one packed advance for all rows holding at least
    /// `minimumColumns`: the columns are the row's committed tokens paired
    /// with the target hidden states that produced them, so the drafter ends
    /// where per-round depth-zero finalizes would have left it, and its seed
    /// is the proposal for the row's next token. Buffers clear only after the
    /// advanced states are stored.
    private func flushNativeMTPDrafterColumns(
        targetModel: any LanguageModel,
        requestIDs: [String],
        minimumColumns: Int
    ) async throws {
        try requireTargetLockHeld("flush_drafter_columns")
        guard let drafterContainer, !requestIDs.isEmpty else { return }
        // A prompt-free drafter consumes no columns: its state after them is
        // its fresh state, and the next native round proposes nothing and
        // verifies one column, whose finalize carries the target K/V.
        if let promptFreeState = try await Self.promptFreeDrafterState(drafterContainer) {
            let (flushIDs, _) = try pendingNativeMTPDrafterAdvanceRows(
                requestIDs: requestIDs,
                minimumColumns: minimumColumns
            )
            lock.lock()
            for requestID in flushIDs {
                nativeMTPDrafterStates[requestID] = promptFreeState
                nativeMTPDrafterSeedTokens.removeValue(forKey: requestID)
                nativeMTPPendingDrafterColumns.removeValue(forKey: requestID)
            }
            lock.unlock()
            return
        }
        let (flushIDs, advanceRows) = try pendingNativeMTPDrafterAdvanceRows(
            requestIDs: requestIDs,
            minimumColumns: minimumColumns
        )
        guard !advanceRows.isEmpty else { return }
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        let labPendingColumns = labSnapshotNativeMTPPendingColumns(requestIDs: flushIDs)
        #endif
        let advanced = try await drafterContainer.perform(
            nonSendable: (advanceRows, targetModel)
        ) { drafterContext, values -> (states: [MTPDrafterState], seeds: [Int?]) in
            let (advanceRows, targetModel) = values
            if let dspark = drafterContext.model as? Inkling2DSparkDraftModel {
                let sampler = GenerateParameters(temperature: 0).sampler()
                var states: [MTPDrafterState] = []
                states.reserveCapacity(advanceRows.count)
                for row in advanceRows {
                    let hiddenCount = row.targetHidden.dim(1)
                    guard hiddenCount > 0 else {
                        throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_drafter_column")
                    }
                    var state = row.state
                    try SmallMRouteScope.build {
                        dspark.commitDrafterState(
                            target: targetModel,
                            targetHidden: row.targetHidden,
                            draftTokens: MLXArray.zeros([1, 0], dtype: .int32),
                            acceptedCount: hiddenCount - 1,
                            finalToken: MLXArray([Int32(row.finalToken)], [1, 1]),
                            positionDeltas: row.positionDeltas,
                            state: &state,
                            sampler: sampler
                        )
                    }
                    states.append(state)
                }
                eval(states.flatMap { $0.cache.flatMap(\.state) + ($0.seedHidden.map { [$0] } ?? []) })
                return (states: states, seeds: Array(repeating: nil, count: states.count))
            }
            guard let drafter = drafterContext.model as? any MTPPackedStatefulDrafterModel else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_drafter_required")
            }
            let result = try SmallMRouteScope.build {
                try drafter.advanceAndProposePacked(
                    target: targetModel,
                    rows: advanceRows,
                    sampler: GenerateParameters(temperature: 0).sampler()
                )
            }
            eval(result.states.flatMap { $0.cache.flatMap(\.state) } + [result.proposals])
            return (
                states: result.states,
                seeds: result.proposals.asType(.int32).asArray(Int32.self).map { Int($0) }
            )
        }
        guard advanced.states.count == flushIDs.count, advanced.seeds.count == flushIDs.count else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_drafter_state")
        }
        storeFlushedNativeMTPDrafterColumns(
            requestIDs: flushIDs,
            states: advanced.states,
            seedTokens: advanced.seeds
        )
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        for requestID in flushIDs {
            let columns = labPendingColumns[requestID] ?? []
            try labRecordNativeMTPCommittedPrefix(
                requestID: requestID,
                tokens: try labNativeMTPFlushPrefixTokens(requestID: requestID, columns: columns),
                hidden: columns.map(\.hidden),
                positionDeltas: nil,
                targetBonusToken: columns.last?.token ?? {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_drafter_column")
                }()
            )
            try await labRecomputeNativeMTPDrafterDigest(targetModel: targetModel, requestID: requestID)
        }
        #endif
    }

    private func pendingNativeMTPDrafterAdvanceRows(
        requestIDs: [String],
        minimumColumns: Int
    ) throws -> ([String], [MTPPackedDrafterAdvanceRow]) {
        lock.lock()
        defer { lock.unlock() }
        var flushIDs: [String] = []
        var advanceRows: [MTPPackedDrafterAdvanceRow] = []
        for requestID in requestIDs {
            guard let columns = nativeMTPPendingDrafterColumns[requestID],
                  columns.count >= max(1, minimumColumns)
            else { continue }
            guard let state = nativeMTPDrafterStates[requestID], let last = columns.last else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_drafter_state")
            }
            flushIDs.append(requestID)
            advanceRows.append(MTPPackedDrafterAdvanceRow(
                targetHidden: columns.count == 1
                    ? columns[0].hidden
                    : concatenated(columns.map(\.hidden), axis: 1),
                acceptedTokens: columns.dropLast().map(\.token),
                finalToken: last.token,
                positionDeltas: nil,
                state: state
            ))
        }
        return (flushIDs, advanceRows)
    }

    private func storeFlushedNativeMTPDrafterColumns(
        requestIDs: [String],
        states: [MTPDrafterState],
        seedTokens: [Int?]
    ) {
        lock.lock()
        for (index, requestID) in requestIDs.enumerated() {
            nativeMTPDrafterStates[requestID] = states[index]
            if let seed = seedTokens[index] {
                nativeMTPDrafterSeedTokens[requestID] = seed
            } else {
                nativeMTPDrafterSeedTokens.removeValue(forKey: requestID)
            }
            nativeMTPPendingDrafterColumns.removeValue(forKey: requestID)
        }
        lock.unlock()
    }

    private enum NativeMTPDrafterAdvance {
        case packed(MTPPackedDrafterAdvanceResult)
        case stateful([MTPDrafterState])
    }

    /// One packed drafter forward for every committing row. Returns `nil`
    /// when this backend has no drafter. Fails closed, before any state is
    /// staged, when a committing row has no drafter state.
    private func advanceNativeMTPDrafters(
        targetModel: any LanguageModel,
        rows: [(ContinuousBatchNativeMTPFinalizeInput, NativeMTPPendingTransaction)]
    ) async throws -> NativeMTPDrafterAdvance? {
        try requireTargetLockHeld("advance_drafters")
        guard let drafterContainer, !rows.isEmpty else { return nil }
        let advanceRows = try rows.map { input, transaction -> MTPPackedDrafterAdvanceRow in
            guard let state = nativeMTPDrafterState(for: input.requestID),
                  !hasPendingNativeMTPDrafterColumns(for: input.requestID)
            else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_drafter_state")
            }
            guard let finalTokenID = input.acceptedTokenIDs.last else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_finalize_accepted_tokens_mismatch")
            }
            return MTPPackedDrafterAdvanceRow(
                targetHidden: transaction.targetState.lastHidden,
                acceptedTokens: Array(transaction.proposalTokens.prefix(input.committedProposalTokenCount)),
                finalToken: finalTokenID,
                positionDeltas: transaction.targetState.positionDeltas,
                state: state,
                sharedKV: transaction.targetState.sharedKV,
                sharedKVOffset: transaction.targetState.queryOffset
            )
        }
        return try await drafterContainer.perform(
            nonSendable: (advanceRows, targetModel)
        ) { drafterContext, values -> NativeMTPDrafterAdvance in
            let (advanceRows, targetModel) = values
            if let dspark = drafterContext.model as? Inkling2DSparkDraftModel {
                let sampler = GenerateParameters(temperature: 0).sampler()
                var states: [MTPDrafterState] = []
                states.reserveCapacity(advanceRows.count)
                for row in advanceRows {
                    var state = row.state
                    try SmallMRouteScope.build {
                        dspark.commitDrafterState(
                            target: targetModel,
                            targetHidden: row.targetHidden,
                            draftTokens: MLXArray.zeros([1, 0], dtype: .int32),
                            acceptedCount: row.acceptedTokens.count,
                            finalToken: MLXArray([Int32(row.finalToken)], [1, 1]),
                            positionDeltas: row.positionDeltas,
                            state: &state,
                            sampler: sampler
                        )
                    }
                    states.append(state)
                }
                return .stateful(states)
            }
            guard let drafter = drafterContext.model as? any MTPPackedStatefulDrafterModel else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_drafter_required")
            }
            return .packed(try SmallMRouteScope.build {
                try drafter.advanceAndProposePacked(
                    target: targetModel,
                    rows: advanceRows,
                    sampler: GenerateParameters(temperature: 0).sampler()
                )
            })
        }
    }

    private func pendingNativeMTPTransactions(
        from batchedCaches: [PagedKVSharedLayerBatch],
        inputs: [ContinuousBatchNativeMTPVerifyInput],
        rows: [MTPPackedVerificationRowOutput]
    ) throws -> [(String, NativeMTPPendingTransaction)] {
        let layerResolutions = try batchedCaches.map { try $0.pendingMTPResolutions() }
        guard layerResolutions.allSatisfy({ $0.count == inputs.count }) else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_cache_missing_staged_state")
        }
        let continuationByPackedRow = Dictionary(uniqueKeysWithValues: rows.map { ($0.map.rowIndex, $0.continuationState) })
        return try inputs.enumerated().map { packedIndex, input in
            guard let continuationState = continuationByPackedRow[packedIndex] ?? nil else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_continuation_state")
            }
            let layers = try layerResolutions.map { resolutions in
                let resolution = resolutions[packedIndex]
                guard resolution.proposalTokenCount == input.proposalTokens.count,
                      resolution.inputTokenCount == input.verifiedInputTokenCount
                else {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_cache_staged_state_mismatch")
                }
                return resolution
            }
            return (
                input.requestID,
                NativeMTPPendingTransaction(
                    proposalTokenCount: input.proposalTokens.count,
                    currentToken: input.currentToken,
                    targetState: NativeMTPPendingTargetState(continuationState),
                    proposalTokens: input.proposalTokens,
                    layers: layers,
                    stagedBinding: input.binding,
                    committedKVTokenCount: input.committedKVTokenCount
                )
            )
        }
    }

    private func replaceNativeMTPPendingTransactions(
        requestIDs: [String],
        transactions: [String: NativeMTPPendingTransaction]
    ) {
        lock.lock()
        var replaced: [NativeMTPPendingTransaction] = []
        for requestID in requestIDs {
            if let old = nativeMTPPendingTransactions[requestID] {
                replaced.append(old)
            }
            nativeMTPPendingTransactions[requestID] = transactions[requestID]
        }
        lock.unlock()
        for old in replaced {
            for layer in old.layers {
                layer.rollback()
            }
        }
    }

    private func consumeNativeMTPPendingTransactions(
        for inputs: [ContinuousBatchNativeMTPFinalizeInput]
    ) throws -> [String: NativeMTPPendingTransaction] {
        lock.lock()
        defer { lock.unlock() }
        var consumed: [String: NativeMTPPendingTransaction] = [:]
        for input in inputs {
            guard let transaction = nativeMTPPendingTransactions.removeValue(forKey: input.requestID) else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_pending_transaction")
            }
            consumed[input.requestID] = transaction
        }
        return consumed
    }

    /// Verification can fail before pending target transactions are installed.
    /// A subsequent all-abort cleanup must still be idempotent: row caches were
    /// never mutated, while tentative drafter state still needs rollback.
    private func consumeAvailableNativeMTPPendingTransactions(
        for inputs: [ContinuousBatchNativeMTPFinalizeInput]
    ) -> [String: NativeMTPPendingTransaction] {
        lock.lock()
        defer { lock.unlock() }
        var consumed: [String: NativeMTPPendingTransaction] = [:]
        for input in inputs {
            if let transaction = nativeMTPPendingTransactions.removeValue(forKey: input.requestID) {
                consumed[input.requestID] = transaction
            }
        }
        return consumed
    }

    private func recordCommittedNativeMTPRow(
        requestID: String,
        transaction: NativeMTPPendingTransaction,
        committedInputTokenCount: Int
    ) throws {
        let staged = transaction.stagedBinding
        lock.lock()
        let state = rows[requestID]
        lock.unlock()
        guard let state else {
            contiguousCacheBridge?.discardContiguousCache(handle: staged.handle)
            return
        }
        let committedBinding = PagedKVStorageBinding(
            handle: staged.handle,
            blockSizeTokens: staged.blockSizeTokens,
            maxLogicalTokens: staged.maxLogicalTokens,
            rowGeneration: staged.rowGeneration,
            currentTable: try staged.currentTable.prefix(
                logicalTokenCount: transaction.committedKVTokenCount + committedInputTokenCount
            ),
            poolEpoch: staged.poolEpoch
        )
        try setRowState(state, for: requestID, binding: committedBinding)
    }

    private func removeNativeMTPPendingTransaction(for requestID: String) {
        lock.lock()
        let removed = nativeMTPPendingTransactions.removeValue(forKey: requestID)
        lock.unlock()
        if let removed {
            for layer in removed.layers {
                layer.rollback()
            }
        }
    }

    private func removeNativeMTPRowState(for requestID: String) {
        lock.lock()
        nativeMTPDrafterStates.removeValue(forKey: requestID)
        nativeMTPDrafterSeedTokens.removeValue(forKey: requestID)
        nativeMTPPendingDrafterColumns.removeValue(forKey: requestID)
        nativeMTPPendingDrafterColumnEnd.removeValue(forKey: requestID)
        nativeMTPDrafterColumnTokenOverrides.removeValue(forKey: requestID)
        nativeMTPTerminalHidden.removeValue(forKey: requestID)
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        nativeMTPDrafterRecomputeDigests.removeValue(forKey: requestID)
        labNativeMTPCommittedPrefixTokens.removeValue(forKey: requestID)
        labNativeMTPCommittedPrefixHidden.removeValue(forKey: requestID)
        labNativeMTPCommittedPrefixTargetBonus.removeValue(forKey: requestID)
        labNativeMTPPrefixPositionDeltasUnsupported.remove(requestID)
        labNativeMTPLastFinalizeRecomputePrefixTokens.removeValue(forKey: requestID)
        labNativeMTPNextRound.removeValue(forKey: requestID)
        #endif
        lock.unlock()
    }

    private func validateNativeMTPFinalizeInputs(
        _ inputs: [ContinuousBatchNativeMTPFinalizeInput],
        transactions: [String: NativeMTPPendingTransaction]
    ) throws {
        guard Set(inputs.map(\.requestID)).count == inputs.count else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_duplicate_finalize_row")
        }
        for input in inputs {
            guard let transaction = transactions[input.requestID] else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_missing_pending_transaction")
            }
            guard input.proposalTokenCount == transaction.proposalTokenCount,
                  input.committedProposalTokenCount >= 0,
                  input.committedProposalTokenCount <= input.proposalTokenCount
            else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_finalize_proposal_count_mismatch")
            }
            if input.shouldCommit {
                guard input.committedInputTokenCount == input.committedProposalTokenCount + 1 else {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_finalize_input_count_mismatch")
                }
                guard !input.acceptedTokenIDs.isEmpty,
                      input.acceptedTokenIDs.count >= input.committedProposalTokenCount
                else {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_finalize_accepted_tokens_mismatch")
                }
            } else {
                guard input.committedProposalTokenCount == 0,
                      input.committedInputTokenCount == 0,
                      input.acceptedTokenIDs.isEmpty
                else {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_abort_commits_tokens")
                }
            }
        }
    }

    #if DEBUG || MACPROVIDER_LAB_HARNESS
    private func recordNativeMTPStateDigest(
        phase: NativeMTPStateDigestPhase,
        requestIDs: [String],
        transactions: [String: NativeMTPPendingTransaction]
    ) throws {
        lock.lock()
        let observer = labNativeMTPStateDigestObserver
        lock.unlock()
        guard let observer else { return }
        for requestID in requestIDs {
            guard let transaction = transactions[requestID] else { continue }
            let digest = try nativeMTPStateDigest(
                requestID: requestID,
                transaction: transaction
            )
            observer.record(NativeMTPStateDigestRecord(
                requestID: requestID,
                phase: phase,
                digestSHA256: digest.combined,
                cacheDigestSHA256: digest.cache,
                drafterDigestSHA256: digest.drafter,
                pendingTargetDigestSHA256: digest.pendingTarget,
                drafterRecomputeDigestSHA256: digest.drafterRecompute,
                committedKVTokenCount: rowStateTokenCount(for: requestID),
                proposedTokens: transaction.proposalTokenCount,
                committedProposalTokens: nil
            ))
        }
    }

    /// Assigns each committing row its next native-round sequence number.
    /// Every committing finalize takes one, observer or not, so a round whose
    /// records go missing leaves a gap the journey detects.
    private func labBeginNativeMTPCommittedRound(requestIDs: [String]) -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        var rounds: [String: Int] = [:]
        for requestID in requestIDs {
            let round = labNativeMTPNextRound[requestID, default: 0]
            rounds[requestID] = round
            labNativeMTPNextRound[requestID] = round + 1
        }
        return rounds
    }

    #if DEBUG
    /// The finalize path's lab bookkeeping without a forward: assigns the
    /// committing rows' round numbers and records their before- and
    /// after-finalize digests, as `finalizeNativeMTPPackedRound` does.
    func labRecordCommittedFinalizeForTest(inputs: [ContinuousBatchNativeMTPFinalizeInput]) throws {
        enterTargetLock(); defer { exitTargetLock() }
        let rounds = labBeginNativeMTPCommittedRound(requestIDs: inputs.filter(\.shouldCommit).map(\.requestID))
        try recordNativeMTPStateDigest(phase: .beforeFinalize, inputs: inputs, transactions: [:], rounds: rounds)
        try recordNativeMTPStateDigest(phase: .afterFinalize, inputs: inputs, transactions: [:], rounds: rounds)
    }
    #endif

    private func recordNativeMTPStateDigest(
        phase: NativeMTPStateDigestPhase,
        inputs: [ContinuousBatchNativeMTPFinalizeInput],
        transactions: [String: NativeMTPPendingTransaction],
        rounds: [String: Int] = [:]
    ) throws {
        lock.lock()
        let observer = labNativeMTPStateDigestObserver
        lock.unlock()
        guard let observer else { return }
        for input in inputs {
            let transaction = transactions[input.requestID]
            let digest = try nativeMTPStateDigest(
                requestID: input.requestID,
                transaction: transaction
            )
            observer.record(NativeMTPStateDigestRecord(
                requestID: input.requestID,
                phase: phase,
                digestSHA256: digest.combined,
                cacheDigestSHA256: digest.cache,
                drafterDigestSHA256: digest.drafter,
                pendingTargetDigestSHA256: digest.pendingTarget,
                drafterRecomputeDigestSHA256: digest.drafterRecompute,
                committedKVTokenCount: rowStateTokenCount(for: input.requestID),
                proposedTokens: transaction?.proposalTokenCount ?? input.proposalTokenCount,
                committedProposalTokens: input.committedProposalTokenCount,
                nativeRound: rounds[input.requestID]
            ))
        }
    }

    private func rowStateTokenCount(for requestID: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let row = rows[requestID] else { return 0 }
        return row.caches.map(\.offset).max() ?? 0
    }

    private func nativeMTPStateDigest(
        requestID: String,
        transaction: NativeMTPPendingTransaction?
    ) throws -> (combined: String, cache: String, drafter: String?, pendingTarget: String?, drafterRecompute: String?) {
        let cacheDigest = try rowTargetCacheDigest(requestID: requestID)
        let drafterDigest = try nativeMTPDrafterDigest(requestID: requestID)
        let pendingDigest = try transaction.flatMap { try nativeMTPPendingTargetDigest($0) }
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        lock.lock()
        let recomputeDigest = nativeMTPDrafterRecomputeDigests[requestID]
        lock.unlock()
        #else
        let recomputeDigest: String? = nil
        #endif
        var hasher = SHA256()
        Self.update(&hasher, label: "schema", value: "macprovider.native-mtp-state-observer.v1")
        Self.update(&hasher, label: "request_id", value: requestID)
        Self.update(&hasher, label: "cache", value: cacheDigest)
        Self.update(&hasher, label: "drafter", value: drafterDigest ?? "none")
        Self.update(&hasher, label: "pending_target", value: pendingDigest ?? "none")
        Self.update(&hasher, label: "drafter_recompute", value: recomputeDigest ?? "none")
        return (
            combined: Self.hexString(hasher.finalize()),
            cache: cacheDigest,
            drafter: drafterDigest,
            pendingTarget: pendingDigest,
            drafterRecompute: recomputeDigest
        )
    }

    private func rowTargetCacheDigest(requestID: String) throws -> String {
        try requireTargetLockHeld("row_target_cache_digest")
        lock.lock()
        let row = rows[requestID]
        lock.unlock()
        guard let row else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_observer_missing_row_state")
        }
        // Every layer's state is canonicalized and evaluated together, then
        // hashed in one concurrent pass (one GPU wait, all cores), and fed to
        // the hasher in the same layer/slot order as before.
        // A paged MLA layer contributes its target-oracle view: the state a
        // later forward reads plus the rewind headroom every committed round
        // keeps (`PagedMLALatentCache.observerOracleState`, SPEC-048 MTP-6).
        let layers = try row.caches.map { cache in
            (
                cache: cache,
                shape: try rowTargetCacheDigestShape(for: cache),
                state: (cache as? PagedMLALatentCache)?.observerOracleState ?? cache.state
            )
        }
        let records = try Self.arrayDigestRecords(layers.flatMap { layer in
            layer.state.map { (array: $0, logicalTokens: layer.shape.logicalTokens) }
        })
        var nextRecord = records.makeIterator()
        var hasher = SHA256()
        Self.update(&hasher, label: "kind", value: "row-cache")
        for (layerIndex, layer) in layers.enumerated() {
            Self.update(&hasher, label: "layer", value: String(layerIndex))
            Self.update(&hasher, label: "type", value: String(describing: type(of: layer.cache)))
            Self.update(&hasher, label: "offset", value: String(layer.cache.offset))
            if layer.cache is PagedMLALatentCache {
                Self.update(&hasher, label: "view", value: "paged_mla_oracle_state_v1")
            }
            switch layer.shape {
            case .paged(let storedTokens, let blockSizeTokens):
                Self.update(&hasher, label: "paged_stored_tokens", value: String(storedTokens))
                Self.update(&hasher, label: "paged_block_size_tokens", value: String(blockSizeTokens))
            case .standard:
                break
            }
            Self.update(&hasher, label: "slot_count", value: String(layer.state.count))
            for slotIndex in layer.state.indices {
                guard let record = nextRecord.next() else {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_observer_digest_record_mismatch")
                }
                Self.update(&hasher, label: "slot_\(slotIndex)", record: record)
            }
        }
        return Self.hexString(hasher.finalize())
    }

    private enum RowTargetCacheDigestShape {
        case paged(storedTokens: Int, blockSizeTokens: Int)
        case standard(logicalTokens: Int?)

        var logicalTokens: Int? {
            switch self {
            case .paged(let storedTokens, _): return storedTokens
            case .standard(let logicalTokens): return logicalTokens
            }
        }
    }

    private func rowTargetCacheDigestShape(for cache: KVCache) throws -> RowTargetCacheDigestShape {
        if let paged = cache as? PagedKVCache {
            guard paged.attentionWindowTokens == nil else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_observer_unsupported_sliding_window_state")
            }
            guard paged.offset == paged.storedTokens else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_observer_paged_cache_offset_mismatch")
            }
            return .paged(storedTokens: paged.storedTokens, blockSizeTokens: paged.blockSizeTokens)
        }
        guard let cacheKind = CacheKind.recognized(from: cache) else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_observer_unsupported_cache_kind")
        }
        if case .slidingWindow = cacheKind {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_observer_unsupported_sliding_window_state")
        }
        return .standard(logicalTokens: cacheKind == .pagedAttention ? cache.offset : nil)
    }


    private enum LMOutputStateDigestEntry {
        case array(key: String, array: MLXArray)
        case scalar(key: String, value: String)

        var key: String {
            switch self {
            case .array(let key, _), .scalar(let key, _): return key
            }
        }
    }

    private static func updateLMOutputStateDigest(_ hasher: inout SHA256, state: LMOutput.State) throws {
        var entries: [LMOutputStateDigestEntry] = []
        if let lastHidden = state[mtpLastHiddenStatesKey] {
            entries.append(.array(key: "mtp.lastHiddenStates", array: lastHidden))
        }
        if let positionDeltas = state[mtpPositionDeltasKey] {
            entries.append(.array(key: "mtp.positionDeltas", array: positionDeltas))
        }
        if let sharedKV = state[mtpSharedKVStatesKey] {
            for key in sharedKV.keys.sorted() {
                guard let pair = sharedKV[key] else { continue }
                entries.append(.array(key: "mtp.sharedKVStates.\(key).k", array: pair.0))
                entries.append(.array(key: "mtp.sharedKVStates.\(key).v", array: pair.1))
            }
        }
        if let offsets = state[mtpSharedKVOffsetsKey] {
            for key in offsets.keys.sorted() {
                entries.append(.scalar(key: "mtp.sharedKVOffsets.\(key)", value: String(offsets[key] ?? 0)))
            }
        }
        if let sourceIndices = state[mtpSharedKVSourceIndicesKey] {
            for key in sourceIndices.keys.sorted() {
                entries.append(.scalar(key: "mtp.sharedKVSourceIndices.\(key)", value: String(sourceIndices[key] ?? 0)))
            }
        }
        update(&hasher, label: "lm_state_count", value: String(entries.count))
        for entry in entries.sorted(by: { $0.key < $1.key }) {
            update(&hasher, label: "lm_state_key", value: entry.key)
            switch entry {
            case .array(let key, let array):
                try updateArrayDigest(&hasher, label: "lm_state.\(key)", array: array)
            case .scalar(let key, let value):
                update(&hasher, label: "lm_state.\(key)", value: value)
            }
        }
    }

    private static func nativeMTPDrafterStateDigest(
        state: MTPDrafterState,
        seed: Int?,
        pendingColumns: [(token: Int, hidden: MLXArray)]
    ) throws -> String {
        var hasher = SHA256()
        update(&hasher, label: "kind", value: "drafter")
        update(&hasher, label: "next_position", value: String(state.nextPosition))
        update(&hasher, label: "proposal_appended", value: String(state.proposalAppended))
        guard state.nextPosition >= 0 else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_observer_invalid_drafter_position")
        }
        for (layerIndex, cache) in state.cache.enumerated() {
            update(&hasher, label: "layer", value: String(layerIndex))
            // A glm5_next drafter cache's state is already exactly its logical
            // contents (latent to `offset`, pooled, pending and folded keys,
            // empty slots as [0]), not [.., T, D] KV slabs to cut at the
            // drafter position.
            let logicalTokens: Int? = cache is any GLM5NextLatentCache ? nil : state.nextPosition
            for (slotIndex, array) in cache.state.enumerated() {
                try updateArrayDigest(
                    &hasher,
                    label: "slot_\(slotIndex)",
                    array: array,
                    logicalTokens: logicalTokens
                )
            }
        }
        update(&hasher, label: "seed", value: seed.map(String.init) ?? "none")
        update(&hasher, label: "pending_column_count", value: String(pendingColumns.count))
        for (index, column) in pendingColumns.enumerated() {
            update(&hasher, label: "pending_token_\(index)", value: String(column.token))
            try updateArrayDigest(&hasher, label: "pending_hidden_\(index)", array: column.hidden)
        }
        return hexString(hasher.finalize())
    }

    #if DEBUG
    static func nativeMTPDrafterDigestForTest(
        state: MTPDrafterState,
        seed: Int?,
        pendingColumns: [(token: Int, hidden: MLXArray)] = []
    ) throws -> String {
        try nativeMTPDrafterStateDigest(state: state, seed: seed, pendingColumns: pendingColumns)
    }
    #endif

    private func nativeMTPDrafterDigest(requestID: String) throws -> String? {
        try requireTargetLockHeld("drafter_digest")
        lock.lock()
        let state = nativeMTPDrafterStates[requestID]
        let seed = nativeMTPDrafterSeedTokens[requestID]
        let pendingColumns = nativeMTPPendingDrafterColumns[requestID] ?? []
        lock.unlock()
        guard state != nil || seed != nil || !pendingColumns.isEmpty else { return nil }
        if let state {
            return try Self.nativeMTPDrafterStateDigest(
                state: state,
                seed: seed,
                pendingColumns: pendingColumns
            )
        }
        var hasher = SHA256()
        Self.update(&hasher, label: "kind", value: "drafter")
        Self.update(&hasher, label: "seed", value: seed.map(String.init) ?? "none")
        Self.update(&hasher, label: "pending_column_count", value: String(pendingColumns.count))
        for (index, column) in pendingColumns.enumerated() {
            Self.update(&hasher, label: "pending_token_\(index)", value: String(column.token))
            try Self.updateArrayDigest(&hasher, label: "pending_hidden_\(index)", array: column.hidden)
        }
        return Self.hexString(hasher.finalize())
    }

    private func nativeMTPPendingTargetDigest(_ transaction: NativeMTPPendingTransaction) throws -> String? {
        var hasher = SHA256()
        Self.update(&hasher, label: "kind", value: "pending-target")
        Self.update(&hasher, label: "proposal_count", value: String(transaction.proposalTokenCount))
        Self.update(&hasher, label: "current_token", value: String(transaction.currentToken))
        Self.update(&hasher, label: "proposal_tokens", value: transaction.proposalTokens.map(String.init).joined(separator: ","))
        try Self.updateArrayDigest(&hasher, label: "last_hidden", array: transaction.targetState.lastHidden)
        if let positionDeltas = transaction.targetState.positionDeltas {
            try Self.updateArrayDigest(&hasher, label: "position_deltas", array: positionDeltas)
        } else {
            Self.update(&hasher, label: "position_deltas", value: "none")
        }
        for (layerIndex, layer) in transaction.layers.enumerated() {
            Self.update(&hasher, label: "layer", value: String(layerIndex))
            Self.update(&hasher, label: "input_count", value: String(layer.inputTokenCount))
            Self.update(&hasher, label: "proposal_count", value: String(layer.proposalTokenCount))
        }
        return Self.hexString(hasher.finalize())
    }

    private static func updateArrayDigest(
        _ hasher: inout SHA256,
        label: String,
        array: MLXArray
    ) throws {
        try updateArrayDigest(&hasher, label: label, array: array, logicalTokens: nil)
    }

    private static func updateArrayDigest(
        _ hasher: inout SHA256,
        label: String,
        array: MLXArray,
        logicalTokens: Int?
    ) throws {
        let records = try arrayDigestRecords([(array: array, logicalTokens: logicalTokens)])
        update(&hasher, label: label, record: records[0])
    }

    /// One state array's digest input: its layout and the SHA-256 of each
    /// fixed-size chunk of its logical bytes, in order.
    struct ArrayDigestRecord: Equatable {
        let dType: String
        let dTypeBits: Int
        let shape: [Int]
        let byteCount: Int
        let chunkDigests: Data
    }

    /// A glm5_next row holds ~140 MB of KDA recurrent state (34 layers of
    /// 64x128x128 fp32) besides its MLA latent cache. One serial SHA-256
    /// pass over it took ~50 ms per digest, and the observer takes four per
    /// native round (window J: 52/83/117 ms propose/verify/finalize phases at
    /// 30 tokens of context, against 0/33/3 ms without the observer). The
    /// bytes are now hashed as 1 MiB chunks on every core; equal bytes still
    /// give equal digests and any changed byte changes its chunk digest.
    static let labDigestChunkBytes = 1 << 20

    static func arrayDigestRecords(
        _ arrays: [(array: MLXArray, logicalTokens: Int?)],
        chunkBytes: Int = labDigestChunkBytes
    ) throws -> [ArrayDigestRecord] {
        for entry in arrays {
            switch entry.array.dtype {
            case .float16, .bfloat16, .float32, .int32, .int64, .uint32, .uint64, .bool:
                break
            default:
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_observer_unsupported_dtype")
            }
        }
        let canonical = try arrays.map { try canonicalLogicalArray($0.array, logicalTokens: $0.logicalTokens) }
        // One evaluation for every array instead of one GPU wait per slot.
        eval(canonical)
        return withExtendedLifetime(canonical) {
            // A contiguous array is read in place (the no-copy Data is valid
            // while `canonical` is alive); a strided slice is copied once. An
            // empty array (a GLM latent cache's unused slot) has no backing
            // pointer for the no-copy path.
            let data = canonical.map { $0.size == 0 ? $0.asData(access: .copy) : $0.asData(access: .noCopyIfContiguous) }
            let chunkDigests = concurrentChunkDigests(data.map(\.data), chunkBytes: chunkBytes)
            return canonical.indices.map { index in
                ArrayDigestRecord(
                    dType: String(describing: data[index].dType),
                    dTypeBits: canonical[index].itemSize * 8,
                    shape: data[index].shape,
                    byteCount: data[index].data.count,
                    chunkDigests: chunkDigests[index]
                )
            }
        }
    }

    /// The concatenated SHA-256 digests of each buffer's `chunkBytes`
    /// chunks (empty for an empty buffer), computed concurrently.
    static func concurrentChunkDigests(_ buffers: [Data], chunkBytes: Int) -> [Data] {
        precondition(chunkBytes > 0)
        var work: [(buffer: Int, range: Range<Int>)] = []
        for (index, buffer) in buffers.enumerated() {
            var start = 0
            while start < buffer.count {
                let end = min(start + chunkBytes, buffer.count)
                work.append((index, start ..< end))
                start = end
            }
        }
        let chunks = work
        let digestBytes = SHA256.byteCount
        var flat = [UInt8](repeating: 0, count: chunks.count * digestBytes)
        flat.withUnsafeMutableBytes { output in
            let output = output
            DispatchQueue.concurrentPerform(iterations: chunks.count) { item in
                let (buffer, range) = chunks[item]
                let digest = buffers[buffer].withUnsafeBytes { bytes in
                    var hasher = SHA256()
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[range]))
                    return hasher.finalize()
                }
                digest.withUnsafeBytes { digestBytesPointer in
                    UnsafeMutableRawBufferPointer(
                        rebasing: output[(item * digestBytes) ..< ((item + 1) * digestBytes)]
                    ).copyMemory(from: digestBytesPointer)
                }
            }
        }
        var result = Array(repeating: Data(), count: buffers.count)
        for (item, entry) in chunks.enumerated() {
            result[entry.buffer].append(contentsOf: flat[(item * digestBytes) ..< ((item + 1) * digestBytes)])
        }
        return result
    }

    private static func update(_ hasher: inout SHA256, label: String, record: ArrayDigestRecord) {
        update(&hasher, label: "\(label).dtype", value: record.dType)
        update(&hasher, label: "\(label).dtype_bits", value: String(record.dTypeBits))
        update(&hasher, label: "\(label).shape", value: record.shape.map(String.init).joined(separator: "x"))
        update(&hasher, label: "\(label).byte_count", value: String(record.byteCount))
        update(&hasher, label: "\(label).chunk_sha256", data: record.chunkDigests)
    }

    private static func canonicalLogicalArray(
        _ array: MLXArray,
        logicalTokens: Int?
    ) throws -> MLXArray {
        guard let logicalTokens else { return array }
        guard logicalTokens >= 0, array.ndim >= 3 else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_observer_invalid_kv_shape")
        }
        let sequenceAxis = array.ndim - 2
        guard logicalTokens <= array.dim(sequenceAxis) else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_observer_logical_length_exceeds_state")
        }
        if logicalTokens == array.dim(sequenceAxis) { return array }
        return array[0 ..< logicalTokens, axis: sequenceAxis]
    }

    private static func update(_ hasher: inout SHA256, label: String, value: String) {
        update(&hasher, label: label, data: Data(value.utf8))
    }

    private static func update(_ hasher: inout SHA256, label: String, data: Data) {
        hasher.update(data: Data(label.utf8))
        hasher.update(data: Data([0]))
        var count = UInt64(data.count).littleEndian
        withUnsafeBytes(of: &count) { hasher.update(bufferPointer: $0) }
        hasher.update(data: data)
        hasher.update(data: Data([0xff]))
    }

    private static func hexString<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
    #endif

    private func storeDecodeSession(_ session: DecodeSession?) {
        let route = decodeSessionRoute
        lock.lock()
        decodeSessions[route] = session
        lock.unlock()
    }

    private func invalidateDecodeSession(containing requestID: String) {
        invalidateDecodeSession(containingAnyOf: [requestID])
    }

    /// For callers outside the model container (`finish`, the native-MTP
    /// verify entry; #2396): forgets the decode session (the one holding
    /// `requestID`, or any) without touching a row cache. The scheduler calls
    /// `finish` while the next window runs, and that window may be repacking
    /// these same caches into its new batch: releasing the session here
    /// detached them mid-pack, and a layer packed from a half-detached row
    /// started an empty one-token lockstep buffer. The session's rows stay
    /// attached to its buffers (synced at its window end) until a container
    /// caller repacks them or releases it (`releaseRetiredDecodeSessions`).
    private func retireDecodeSession(containing requestID: String) {
        retireDecodeSessions(containingAnyOf: [requestID])
    }

    /// `retireDecodeSession` for every route's session.
    private func retireAllDecodeSessions() {
        lock.lock()
        retiredDecodeSessions.append(contentsOf: decodeSessions.values)
        decodeSessions.removeAll()
        lock.unlock()
    }

    /// `retireDecodeSession` for every route's session that holds one of
    /// `requestIDs`.
    private func retireDecodeSessions(containingAnyOf requestIDs: [String]) {
        lock.lock()
        for (route, current) in decodeSessions where requestIDs.contains(where: current.requestIDs.contains) {
            decodeSessions[route] = nil
            retiredDecodeSessions.append(current)
        }
        lock.unlock()
    }

    /// Inside the model container only: releases retired sessions, so rows
    /// that left them (a finished row's retained caches) take a copy of
    /// their own history and the batch buffers free. Rows a window already
    /// repacked ride its new batch and are untouched. Skips the stored
    /// session and `inUse` (a window that reused a session `finish` retired
    /// meanwhile stores it back; it is released when replaced).
    private func releaseRetiredDecodeSessions(inUse: UUID? = nil) {
        lock.lock()
        let storedIDs = Set(decodeSessions.values.map(\.id))
        let retired = retiredDecodeSessions
        retiredDecodeSessions.removeAll()
        lock.unlock()
        for session in retired where !storedIDs.contains(session.id) && session.id != inUse {
            session.batchedCaches.forEach { $0.releaseRows() }
        }
    }

    /// Ends the decode session only when one of `requestIDs` rides it. A
    /// prompt chunk for a row outside the session leaves the decoding rows'
    /// caches untouched, so their packed batch stays valid; dropping it made
    /// every decode hop between two prompt chunks repack all decoding rows
    /// (a full copy of their KV) and then copy it again to grow.
    /// Every route's session is checked; `exceptRoute`'s is left alone.
    private func invalidateDecodeSession(containingAnyOf requestIDs: [String], exceptRoute: SmallMRoute? = nil) {
        lock.lock()
        var sessions: [DecodeSession] = []
        for (route, current) in decodeSessions
        where route != exceptRoute && requestIDs.contains(where: current.requestIDs.contains) {
            sessions.append(current)
            decodeSessions[route] = nil
        }
        lock.unlock()
        // Inside a window (`exceptRoute`) with nothing to drop, retired
        // sessions wait for the window's own release after packing.
        if sessions.isEmpty, exceptRoute != nil { return }
        releaseRetiredDecodeSessions()
        for session in sessions {
            session.batchedCaches.forEach { $0.releaseRows() }
        }
    }

    #if DEBUG || MACPROVIDER_LAB_HARNESS
    /// Lab trace (#2396). Ids and counts read under `lock` only: `finish`
    /// can run beside a window, so it never reads row caches.
    private func labTraceLiveRows(_ event: String, finishing requestID: String) {
        guard PagedKVLabTrace.enabled else { return }
        lock.lock()
        let live = rows.keys.sorted()
        let sessionIDs = decodeSessions.isEmpty ? nil : decodeSessions.values.flatMap(\.requestIDs)
        let operations = activeOperations
        lock.unlock()
        PagedKVLabTrace.emit(event, [
            "rid": requestID,
            "live_rids": live,
            "session_rids": sessionIDs ?? [],
            "has_session": sessionIDs != nil,
            "in_session": sessionIDs?.contains(requestID) ?? false,
            "active_operations": operations,
        ])
    }

    /// Lab trace (#2396): one event per row of a decode window, plus the
    /// batch's layer-0 state and whether every layer took the same sync path.
    private func labTraceWindowRows(
        _ event: String,
        window: Int,
        inputs: [ContinuousBatchDecodeInput],
        rowStates: [RowState],
        batches: [PagedKVSharedLayerBatch],
        fresh: [Bool],
        extra: [String: Any] = [:]
    ) {
        guard PagedKVLabTrace.enabled else { return }
        let layers = batches.compactMap { $0.cache as? PagedKVBatchLayerCache }
        let syncPaths = Set(layers.map(\.labLastSyncPath)).sorted()
        for (index, input) in inputs.enumerated() {
            var fields = PagedKVLabTrace.row(
                requestID: input.requestID, index: index,
                caches: rowStates.indices.contains(index) ? rowStates[index].caches : [],
                binding: input.binding
            )
            fields.merge(extra) { current, _ in current }
            fields["window"] = window
            fields["width"] = inputs.count
            fields["rids"] = inputs.map(\.requestID)
            fields["committed"] = input.committedKVTokenCount
            fields["target"] = input.targetKVTokenCount
            fields["fresh_row"] = fresh.indices.contains(index) ? fresh[index] : false
            fields["batch_layers"] = layers.count
            fields["batch_storage"] = layers.first.map { String(UInt(bitPattern: ObjectIdentifier($0.labStorage).hashValue), radix: 16) } ?? ""
            fields["batch_rows_attached"] = layers.first?.labRowsAttached ?? false
            fields["batch_attaches_rows"] = layers.first?.labAttachesRows ?? false
            fields["batch_batched_offset"] = layers.first?.labBatchedOffset ?? -1
            fields["batch_deferred_offsets"] = layers.first?.labDeferredRowOffsets ?? []
            fields["batch_sync_paths"] = syncPaths
            fields["batch_sync_length"] = layers.first?.labLastSyncLength ?? -1
            PagedKVLabTrace.emit(event, fields)
        }
    }
    #endif

    /// A row's stored drafter state, next proposal, and buffered depth-zero
    /// column count.
    func nativeMTPDrafterSnapshotForTest(
        requestID: String
    ) -> (state: MTPDrafterState?, seedToken: Int?, pendingColumns: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (
            nativeMTPDrafterStates[requestID],
            nativeMTPDrafterSeedTokens[requestID],
            nativeMTPPendingDrafterColumns[requestID]?.count ?? 0
        )
    }

    #if DEBUG
    /// A row's buffered depth-zero columns, in commit order.
    func nativeMTPPendingDrafterColumnsForTest(requestID: String) -> [(token: Int, hidden: MLXArray)] {
        lock.lock()
        defer { lock.unlock() }
        return nativeMTPPendingDrafterColumns[requestID] ?? []
    }

    func rowTargetCacheDigestForTest(requestID: String) throws -> String {
        enterTargetLock()
        defer { exitTargetLock() }
        return try rowTargetCacheDigest(requestID: requestID)
    }
    #endif

    #if DEBUG
    /// Tests (#2396): called by a window rebuilding its session, after the
    /// previous session synced (`prev_synced`) and after the new batch packed
    /// its rows (`packed`), on the model container.
    var rebuildObserverForTest: ((String) -> Void)?

    /// Tests: called inside `installNativeMTPDrafter` with the backend's
    /// active operation count.
    var nativeMTPDrafterInstallObserverForTest: ((Int) -> Void)?
    /// Tests: runs inside the boundary fold's drafter advance, under the
    /// target lock; a throw fails the fold there.
    var nativeMTPBoundaryFoldHookForTest: (() throws -> Void)?

    /// Tests (SPEC-038 FR-CB9 v0.3.63): the routes holding a stored decode session.
    func decodeSessionRoutesForTest() -> Set<SmallMRoute> {
        lock.lock()
        defer { lock.unlock() }
        return Set(decodeSessions.keys)
    }

    /// Whether some caller holds this backend's target `container.perform`.
    func targetLockHeldForTest() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return targetLockHolders > 0
    }

    /// A retained row's paged attention layer caches, in layer order.
    func rowPagedCachesForTest(requestID: String) -> [PagedKVCache] {
        existingRowState(for: requestID).map { Self.pagedAttentionCaches(in: $0.caches) } ?? []
    }
    #endif

    func activeOperationCountForTest() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return activeOperations
    }

    func retainedRowCountForTest() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return rows.count
    }

    /// Whether any paged attention layer of a retained row keeps K/V buffers
    /// of its own; nil for an unknown row.
    func rowHoldsOwnKVForTest(requestID: String) -> Bool? {
        existingRowState(for: requestID)?.caches.contains { ($0 as? PagedKVCache)?.holdsOwnKVBuffers == true }
    }

    func installRowStateForTest(
        caches: [KVCache],
        requestID: String,
        binding: PagedKVStorageBinding,
        state: LMOutput.State? = nil
    ) throws {
        try setRowState(RowState(caches: caches, state: state), for: requestID, binding: binding)
    }

    func lockstepInnerStateNonEmptyForTest() -> Bool {
        let route = decodeSessionRoute
        lock.lock()
        defer { lock.unlock() }
        guard let session = decodeSessions[route] else { return false }
        return session.batchedCaches.allSatisfy { !$0.innerState().isEmpty }
    }

    static func validateMTPPackedCacheForTest(
        rowCaches: [PagedKVCache],
        rowMaps: [MTPPackedVerificationRowMap]
    ) throws {
        let cache = PagedKVBatchLayerCache(rowCaches: rowCaches)
        try cache.prepareMTPPackedVerification(rowMaps: rowMaps)
    }

    static func batchLayerCacheForTest(
        rowCaches: [PagedKVCache], attachRows: Bool = false, rowAttention: Bool = false
    ) -> any KVCache {
        PagedKVBatchLayerCache(rowCaches: rowCaches, attachRows: attachRows, rowAttention: rowAttention)
    }

    /// Ends a `batchLayerCacheForTest` batch for its rows, as a decode
    /// session does when it ends.
    static func detachBatchRowsForTest(_ cache: any KVCache) {
        (cache as? PagedKVBatchLayerCache)?.detachRows()
    }

    /// A decode session replacing `cache` evaluates its successor layer and
    /// then this (`PagedKVSharedLayerBatch.releaseRowsAndBuffers`).
    static func releaseBatchForTest(_ cache: any KVCache) {
        (cache as? PagedKVBatchLayerCache)?.detachRowsAndRelease()
    }

    static func materializeBatchForTest(_ cache: any KVCache) {
        (cache as? PagedKVBatchLayerCache)?.materialize()
    }

    /// A decode window end on a `batchLayerCacheForTest` batch.
    static func syncBatchRowsForTest(_ cache: any KVCache) {
        (cache as? PagedKVBatchLayerCache)?.syncRowsFromBatch()
    }

    /// The window-end row sync `performDecode` runs on a batch layer cache.
    static func batchLayerSyncRowsForTest(_ cache: any KVCache) {
        (cache as? PagedKVBatchLayerCache)?.syncRowsFromBatch()
    }

    /// Ragged one-token decode steps that wrote the batch buffer only.
    static var batchLayerDeferredRaggedDecodeStepsForTest: Int {
        PagedKVBatchLayerCache.deferredRaggedDecodeSteps
    }

    static func batchLayerMaskForTest(
        rowCaches: [PagedKVCache],
        n: Int,
        windowSize: Int?
    ) -> MLXFast.ScaledDotProductAttentionMaskMode {
        PagedKVBatchLayerCache(rowCaches: rowCaches).makeMask(
            n: n,
            windowSize: windowSize,
            returnArray: true
        )
    }

    #if DEBUG || MACPROVIDER_LAB_HARNESS
    /// One uncompiled shared decode window over retained rows, as
    /// `performDecode` runs it: the batch caches are built once, `steps`
    /// forwards run on them with each row's greedy token fed back, and rows
    /// are synced at the window end. Returns each step's last-position logits
    /// per row as float32 (`[step][row][vocab]`). Decode-isolation probes
    /// compare these bits against the same rows decoded alone.
    func sharedDecodeLogitsForTest(requestIDs: [String], tokens: [Int], steps: Int = 1) async throws -> [[[Float]]] {
        try await container.perform { context in
            let states = try requestIDs.map { id -> RowState in
                guard let state = self.existingRowState(for: id), state.state == nil else {
                    throw ContinuousBatchSchedulerError.unsupported("decode_probe_missing_row")
                }
                return state
            }
            let batchedCaches = try self.makeBatchedCaches(from: states.map(\.caches))
            let caches = batchedCaches.map(\.cache)
            var current = tokens
            var perStep: [[[Float]]] = []
            for _ in 0 ..< max(1, steps) {
                let text = LMInput.Text(tokens: MLXArray(current.map(Int32.init)).reshaped([current.count, 1]))
                let output = try withPreparedCache(caches, lengths: text.sequenceLengths) {
                    try SmallMRouteScope.build { context.model(text, cache: caches, state: nil) }
                }
                try batchedCaches.forEach { try $0.validateBatchState() }
                let logits = output.logits[0..., -1, 0...].asType(.float32)
                eval(logits)
                let vocabulary = logits.dim(1)
                let flat = logits.asArray(Float.self)
                let rows = (0 ..< requestIDs.count).map { Array(flat[$0 * vocabulary ..< ($0 + 1) * vocabulary]) }
                current = rows.map { row in row.indices.max { row[$0] < row[$1] }! }
                perStep.append(rows)
            }
            batchedCaches.forEach { $0.syncRowsFromBatch() }
            eval(states.flatMap(\.caches))
            return perStep
        }
    }

    /// One packed native-MTP verification forward over retained rows, as
    /// `verifyNativeMTPPackedRound` runs it, returning each row's logits for
    /// its real columns (`[inputCount * vocab]` float32, proposal rows then
    /// the bonus row). Nothing is committed and no transaction is kept, so a
    /// probe compares one verify step per prefilled state.
    func sharedVerifyLogitsForTest(requestIDs: [String], tokenRows: [[Int]]) async throws -> [[Float]] {
        try await container.perform { context in
            let states = try requestIDs.map { id -> RowState in
                guard let state = self.existingRowState(for: id), state.state == nil else {
                    throw ContinuousBatchSchedulerError.unsupported("verify_probe_missing_row")
                }
                return state
            }
            let batchedCaches = try self.makeBatchedCaches(from: states.map(\.caches), nativeMTP: true)
            let width = tokenRows.map(\.count).max() ?? 1
            let tokens = MLXArray(
                tokenRows.flatMap { $0.map(Int32.init) + Array(repeating: Int32(0), count: width - $0.count) },
                [tokenRows.count, width]
            )
            let rowMaps = tokenRows.enumerated().map { index, row in
                MTPPackedVerificationRowMap(
                    rowIndex: index,
                    queryOffset: states[index].caches.lazy.compactMap { ($0 as? PagedKVCache)?.offset ?? ($0 as? PagedMLALatentCache)?.offset }.first ?? 0,
                    inputCount: row.count,
                    proposalCount: row.count - 1
                )
            }
            let output = try SmallMRouteScope.build { try verifyMTPPackedTargets(
                model: context.model,
                tokens: tokens,
                rowMaps: rowMaps,
                cache: batchedCaches.map(\.cache)
            ) }
            let perRow = output.rows.sorted { $0.map.rowIndex < $1.map.rowIndex }.map {
                concatenated([$0.proposalLogits, $0.bonusLogits], axis: 0).asType(.float32)
            }
            eval(perRow)
            return perRow.map { $0.asArray(Float.self) }
        }
    }

    /// One attention layer of a shared forward through the batch cache the
    /// backend builds for it (`raggedPrefill` selects the ragged prefill
    /// cache; `mtpPackedRowMaps` prepares packed MTP verification), with the
    /// mask the model asks that cache for, attended through
    /// `attentionWithCacheUpdate` as the served models do. Packed rows are
    /// not committed; other rows' caches keep the update.
    static func batchAttentionForTest(
        rowCaches: [PagedKVCache],
        queries: MLXArray,
        keys: MLXArray,
        values: MLXArray,
        scale: Float,
        raggedPrefill: Bool = false,
        mtpPackedRowMaps: [MTPPackedVerificationRowMap]? = nil,
        maskOverride: MLXFast.ScaledDotProductAttentionMaskMode? = nil,
        maskWindowSize: Int? = nil
    ) throws -> MLXArray {
        let cache = raggedPrefill
            ? PagedKVRaggedPrefillBatchLayerCache(rowCaches: rowCaches)
            : PagedKVBatchLayerCache(rowCaches: rowCaches)
        if let mtpPackedRowMaps {
            try cache.prepareMTPPackedVerification(rowMaps: mtpPackedRowMaps)
        }
        let mask = maskOverride ?? cache.makeMask(n: queries.dim(2), windowSize: maskWindowSize, returnArray: false)
        let attended = attentionWithCacheUpdate(
            queries: queries,
            keys: keys,
            values: values,
            cache: cache,
            scale: scale,
            mask: mask
        )
        eval(attended)
        cache.syncRowsFromBatch()
        cache.finalize()
        lastBatchAttentionLeftCachePathForTest = cache.attendedOutsideCachePath
        return attended
    }

    /// Whether the last `batchAttentionForTest` call could not isolate its
    /// rows (the backend would fail that forward).
    nonisolated(unsafe) static var lastBatchAttentionLeftCachePathForTest = false

    /// Several consecutive decode steps through ONE shared decode batch
    /// cache, as a lockstep window runs them (rows keep their own lengths and
    /// the cache appends in place between steps). Returns each step's
    /// attention output.
    static func batchAttentionWindowForTest(
        rowCaches: [PagedKVCache],
        steps: [(queries: MLXArray, keys: MLXArray, values: MLXArray)],
        scale: Float
    ) -> [MLXArray] {
        let cache = PagedKVBatchLayerCache(rowCaches: rowCaches)
        let outputs = steps.map { step -> MLXArray in
            let mask = cache.makeMask(n: step.queries.dim(2), windowSize: nil, returnArray: false)
            let attended = attentionWithCacheUpdate(
                queries: step.queries,
                keys: step.keys,
                values: step.values,
                cache: cache,
                scale: scale,
                mask: mask
            )
            eval(attended)
            return attended
        }
        cache.syncRowsFromBatch()
        return outputs
    }
    #endif

    static func exerciseMTPPackedCacheForTest(
        rowCaches: [PagedKVCache],
        rowMaps: [MTPPackedVerificationRowMap],
        width: Int
    ) throws -> PagedKVMTPPackedCacheExerciseResult {
        try Device.withDefaultDevice(.cpu) {
            let cache = PagedKVBatchLayerCache(rowCaches: rowCaches)
            try cache.prepareMTPPackedVerification(rowMaps: rowMaps)
            let batchOffsets = cache.batchOffset.asArray(Int.self)
            let inputCounts = rowMaps.map(\.inputCount)
            cache.prepare(lengths: inputCounts)
            let mask: MLXArray
            switch cache.makeMask(n: width, windowSize: nil, returnArray: true) {
            case .array(let array):
                mask = array
            default:
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_cache_missing_mask")
            }
            let keys = MLXArray.zeros([rowCaches.count, 1, width, 1], dtype: .float32, stream: .cpu)
            let values = MLXArray.zeros([rowCaches.count, 1, width, 1], dtype: .float32, stream: .cpu)
            let hostOffsetsBeforeUpdate = cache.mtpPackedHostBatchOffsets
            let updated = cache.update(keys: keys, values: values)
            let batchOffsetsAfterUpdate = cache.batchOffset.asArray(Int.self)
            let hostOffsetsAfterUpdate = cache.mtpPackedHostBatchOffsets
            let beforeFinalize = cache.innerState().first?.dim(2) ?? 0
            let rowStateCounts = rowCaches.map { row -> Int in
                let state = row.state
                return state.count == 2 ? state[0].dim(2) : 0
            }
            cache.finalize()
            let afterFinalize = cache.innerState().first?.dim(2) ?? 0
            let rowStateCountsAfterFinalize = rowCaches.map { row -> Int in
                let state = row.state
                return state.count == 2 ? state[0].dim(2) : 0
            }
            return PagedKVMTPPackedCacheExerciseResult(
                batchOffsetsBeforeUpdate: batchOffsets,
                hostBatchOffsetsBeforeUpdate: hostOffsetsBeforeUpdate,
                batchOffsetsAfterUpdate: batchOffsetsAfterUpdate,
                hostBatchOffsetsAfterUpdate: hostOffsetsAfterUpdate,
                returnedKeyShape: updated.0.shape,
                rowOffsetsAfterUpdate: rowCaches.map(\.offset),
                rowStoredTokensAfterUpdate: rowCaches.map(\.storedTokens),
                rowStateTokenCountsAfterUpdate: rowStateCounts,
                batchTokenCountBeforeFinalize: beforeFinalize,
                batchTokenCountAfterFinalize: afterFinalize,
                rowStateTokenCountsAfterFinalize: rowStateCountsAfterFinalize,
                maskShape: mask.shape,
                maskValues: mask.asArray(Bool.self)
            )
        }
    }

    static func exerciseMTPPackedCacheResolutionForTest(
        rowCaches: [PagedKVCache],
        rowMaps: [MTPPackedVerificationRowMap],
        width: Int,
        committedInputCounts: [Int?],
        stagedCommit: Bool = false
    ) throws -> PagedKVMTPPackedCacheResolutionResult {
        guard committedInputCounts.count == rowMaps.count else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_cache_resolution_count_mismatch")
        }
        return try Device.withDefaultDevice(.cpu) {
            let cache = PagedKVBatchLayerCache(rowCaches: rowCaches)
            try cache.prepareMTPPackedVerification(rowMaps: rowMaps)
            cache.prepare(lengths: rowMaps.map(\.inputCount))
            let incoming = (0 ..< rowCaches.count * width).map { Float($0 + 1) }
            let keys = MLXArray(incoming, [rowCaches.count, 1, width, 1])
            let values = MLXArray(incoming.map { $0 + 1_000 }, [rowCaches.count, 1, width, 1])
            _ = cache.update(keys: keys, values: values)
            let pendingBeforeFinalize = try cache.pendingMTPResolutions()
            let rowStateCountsAfterStaging = rowCaches.map { row -> Int in
                let state = row.state
                return state.count == 2 ? state[0].dim(2) : 0
            }
            let rowOffsetsAfterStaging = rowCaches.map(\.offset)
            let rowStoredTokensAfterStaging = rowCaches.map(\.storedTokens)
            cache.finalize()
            let pendingAfterFinalize = try cache.pendingMTPResolutions()
            var staged: [MLXArray] = []
            for (index, inputCount) in committedInputCounts.enumerated() {
                guard let inputCount else { continue }
                if stagedCommit {
                    staged += try pendingAfterFinalize[index].stageCommit(inputCount: inputCount)
                } else {
                    try pendingAfterFinalize[index].commit(inputCount: inputCount)
                }
            }
            eval(staged)
            return PagedKVMTPPackedCacheResolutionResult(
                rowOffsetsAfterStaging: rowOffsetsAfterStaging,
                rowStoredTokensAfterStaging: rowStoredTokensAfterStaging,
                rowStateTokenCountsAfterStaging: rowStateCountsAfterStaging,
                pendingInputCountsBeforeFinalize: pendingBeforeFinalize.map(\.inputTokenCount),
                pendingProposalCountsBeforeFinalize: pendingBeforeFinalize.map(\.proposalTokenCount),
                pendingInputCountsAfterFacadeFinalize: pendingAfterFinalize.map(\.inputTokenCount),
                pendingProposalCountsAfterFacadeFinalize: pendingAfterFinalize.map(\.proposalTokenCount),
                rowOffsetsAfterResolution: rowCaches.map(\.offset),
                rowStoredTokensAfterResolution: rowCaches.map(\.storedTokens),
                rowStateTokenCountsAfterResolution: rowCaches.map { row -> Int in
                    let state = row.state
                    return state.count == 2 ? state[0].dim(2) : 0
                },
                rowStateValuesAfterResolution: rowCaches.map { row -> [Float] in
                    row.state.flatMap { $0.asType(.float32).asArray(Float.self) }
                }
            )
        }
    }

    private static func supportsRowSampling(_ input: ContinuousBatchDecodeInput) -> Bool {
        ContinuousBatchRowSampler.supports(temperature: input.temperature, topP: input.topP)
    }

    private static func samplerRow(_ input: ContinuousBatchPrefillInput) -> ContinuousBatchRowSampler.Row {
        ContinuousBatchRowSampler.Row(
            temperature: input.temperature,
            topP: input.topP,
            samplerSeed: input.samplerSeed,
            samplerStep: input.samplerStep,
            grammarConstraint: input.sampleFirstToken ? input.grammarConstraint : nil
        )
    }

    private static func samplerRows(
        _ inputs: [ContinuousBatchDecodeInput],
        step: Int
    ) -> [ContinuousBatchRowSampler.Row] {
        inputs.map {
            ContinuousBatchRowSampler.Row(
                temperature: $0.temperature,
                topP: $0.topP,
                samplerSeed: $0.samplerSeed,
                samplerStep: $0.samplerStep + step,
                grammarConstraint: $0.grammarConstraint
            )
        }
    }

    private func makeBatchedCaches(
        from rowCaches: [[KVCache]],
        nativeMTP: Bool = false,
        raggedPrefill: Bool = false,
        attachRows: Bool = false
    ) throws -> [PagedKVSharedLayerBatch] {
        guard let layerCount = rowCaches.first?.count,
              rowCaches.allSatisfy({ $0.count == layerCount }),
              layerCount == cacheKinds.count,
              recurrentStateLayout != .lfm25ShortConvOneSlot
                || cacheKinds == PagedKVRecurrentStateLayout.lfm25ExpectedCacheKinds
        else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
        }
        // Inkling 2 (#2505) attends each row through the model's own attention
        // (`KVCacheRowAttentionProtocol`); it has no native-MTP batch path.
        let rowAttention = recurrentStateLayout == .inkling2ConvTailFourSlot
        if rowAttention && nativeMTP {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_unsupported_recurrent_layout")
        }
        if rowAttention, rowCaches.count == 1 {
            return try loneRowCaches(rowCaches[0])
        }
        return try (0 ..< layerCount).map { layerIndex in
            switch cacheKinds[layerIndex] {
            case .pagedAttention, .slidingWindow:
                let rows = rowCaches.compactMap { $0[layerIndex] as? PagedKVCache }
                guard rows.count == rowCaches.count else {
                    throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                }
                let cache = raggedPrefill && !rowAttention
                    ? PagedKVRaggedPrefillBatchLayerCache(rowCaches: rows)
                    : PagedKVBatchLayerCache(rowCaches: rows, attachRows: attachRows, rowAttention: rowAttention)
                cache.columnExactVerification = nativeMTP && nativeMTPColumnExactVerification
                return PagedKVSharedLayerBatch(
                    cache: cache,
                    validateBatchStateClosure: {},
                    syncRowsFromBatchClosure: { cache.syncRowsFromBatch() },
                    writebackCompiledInnerStateClosure: { compiledState, targets in
                        try cache.writebackCompiledInnerState(compiledState, targets: targets)
                    },
                    pendingMTPResolutionsClosure: {
                        try cache.pendingMTPResolutions().map {
                            NativeMTPPendingLayerResolution.pagedAttention($0)
                        }
                    }
                )
            case .pagedMLA:
                let rows = rowCaches.compactMap { $0[layerIndex] as? PagedMLALatentCache }
                guard rows.count == rowCaches.count else {
                    throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                }
                // Rows keep their own state; the batch only routes each row of
                // the forward to its cache, so there is nothing to sync.
                let cache = PagedMLABatchLayerCache(rowCaches: rows)
                return PagedKVSharedLayerBatch(
                    cache: cache,
                    validateBatchStateClosure: {},
                    syncRowsFromBatchClosure: {},
                    writebackCompiledInnerStateClosure: { _, _ in
                        throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                    },
                    pendingMTPResolutionsClosure: {
                        try cache.pendingMTPResolutions().map {
                            NativeMTPPendingLayerResolution.pagedMLA($0)
                        }
                    }
                )
            case .pagedIndexedKV:
                let rows = rowCaches.compactMap { $0[layerIndex] as? PagedMiniMaxM3SparseCache }
                guard rows.count == rowCaches.count, !nativeMTP else {
                    throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                }
                let cache = PagedMiniMaxM3BatchLayerCache(rowCaches: rows)
                return PagedKVSharedLayerBatch(
                    cache: cache,
                    validateBatchStateClosure: {},
                    syncRowsFromBatchClosure: {},
                    writebackCompiledInnerStateClosure: { _, _ in
                        throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                    },
                    pendingMTPResolutionsClosure: {
                        throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_cache_missing_staged_state")
                    }
                )
            case .pagedQwen4ExpKV:
                let rows = rowCaches.compactMap { $0[layerIndex] as? PagedQwen4ExpSparseCache }
                guard rows.count == rowCaches.count, !nativeMTP else {
                    throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                }
                // Rows keep their own state; the batch only routes each row of
                // the forward to its cache, so there is nothing to sync.
                let cache = PagedQwen4ExpBatchLayerCache(rowCaches: rows)
                return PagedKVSharedLayerBatch(
                    cache: cache,
                    validateBatchStateClosure: {},
                    syncRowsFromBatchClosure: {},
                    writebackCompiledInnerStateClosure: { _, _ in
                        throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                    },
                    pendingMTPResolutionsClosure: {
                        throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_cache_missing_staged_state")
                    }
                )
            case .deepseekV4Pool:
                throw ContinuousBatchSchedulerError.unsupported("deepseek_v4_backend_required")
            case .recurrentMamba:
                let layout = recurrentStateLayout
                let slotCount = layout.slotCount(layer: layerIndex)
                let recurrentRows = rowCaches.compactMap { $0[layerIndex] as? ArraysCache }
                guard recurrentRows.count == rowCaches.count,
                      recurrentRows.allSatisfy({ ($0 is MambaCache) == (slotCount != 4) })
                else {
                    throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                }
                guard nativeMTP else {
                    let rows = recurrentRows
                    let cache = layout.makeRecurrentCache(layer: layerIndex)
                    try Self.packMambaRows(rows, into: cache, stateLayout: layout, layer: layerIndex)
                    return PagedKVSharedLayerBatch(
                        cache: cache,
                        validateBatchStateClosure: {
                            guard cache.state.count == slotCount,
                                  cache.state.allSatisfy({ $0.ndim >= 1 && $0.dim(0) == rows.count })
                            else {
                                throw ContinuousBatchSchedulerError.unsupported(
                                    "continuous_batching_invalid_mamba_state"
                                )
                            }
                        },
                        syncRowsFromBatchClosure: {
                            Self.syncMambaRows(from: cache, into: rows, stateLayout: layout, layer: layerIndex)
                        },
                        writebackCompiledInnerStateClosure: { compiledState, targets in
                            guard targets.count == rows.count,
                                  compiledState.count == slotCount,
                                  compiledState.allSatisfy({ $0.ndim >= 1 && $0.dim(0) == rows.count })
                            else {
                                throw ContinuousBatchSchedulerError.unsupported(
                                    "continuous_batching_invalid_mamba_state"
                                )
                            }
                            cache.state = compiledState
                            Self.syncMambaRows(from: cache, into: rows, stateLayout: layout, layer: layerIndex)
                            try Self.packMambaRows(rows, into: cache, stateLayout: layout, layer: layerIndex)
                        },
                        pendingMTPResolutionsClosure: {
                            throw ContinuousBatchSchedulerError.unsupported(
                                "native_mtp_missing_recurrent_transaction"
                            )
                        }
                    )
                }
                let rows = recurrentRows.compactMap { $0 as? MambaCache }
                guard recurrentStateLayout == .mambaTwoSlot, rows.count == recurrentRows.count else {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_unsupported_recurrent_layout")
                }
                let cache = try MTPPackedMambaBatchCache(rowCaches: rows)
                return PagedKVSharedLayerBatch(
                    cache: cache,
                    validateBatchStateClosure: {
                        guard cache.state.count == 2,
                              cache.state.allSatisfy({ $0.ndim >= 1 && $0.dim(0) == rows.count })
                        else {
                            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_mamba_state")
                        }
                    },
                    syncRowsFromBatchClosure: { Self.syncMambaRows(from: cache, into: rows) },
                    writebackCompiledInnerStateClosure: { compiledState, targets in
                        guard targets.count == rows.count else {
                            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                        }
                        cache.state = compiledState
                        Self.syncMambaRows(from: cache, into: rows)
                        try Self.packMambaRows(rows, into: cache)
                    },
                    pendingMTPResolutionsClosure: {
                        try cache.rowTransactions().map {
                            NativeMTPPendingLayerResolution.recurrent($0)
                        }
                    }
                )
            }
        }
    }

    private static func pagedAttentionCaches(in caches: [KVCache]) -> [PagedKVCache] {
        caches.compactMap { $0 as? PagedKVCache }
    }

    /// The block-table handle a row's paged layers are bound to.
    private static func storageHandle(in caches: [KVCache]) -> PagedKVBlockTableHandle? {
        if let paged = pagedAttentionCaches(in: caches).first { return paged.binding.handle }
        if let latent = caches.lazy.compactMap({ ($0 as? PagedMLALatentCache)?.binding.handle }).first { return latent }
        if let indexed = caches.lazy.compactMap({ ($0 as? PagedMiniMaxM3SparseCache)?.binding.handle }).first {
            return indexed
        }
        return caches.lazy.compactMap { ($0 as? PagedQwen4ExpSparseCache)?.binding.handle }.first
    }

    /// Inkling 2 (#2505): a lone row runs on its own caches, as a serial
    /// row does. Its paged attention caches attend it through the model
    /// (`KVCacheRowAttentionProtocol`) and the model updates its conv tails
    /// in place, so the forward has no batch view to route through and the
    /// window nothing to pack or sync (a lone row through the batch views
    /// decoded about 3% below serial). A second row joining rebuilds the
    /// batch from these same caches.
    private func loneRowCaches(_ caches: [KVCache]) throws -> [PagedKVSharedLayerBatch] {
        try caches.indices.map { layerIndex in
            let cache = caches[layerIndex]
            switch cacheKinds[layerIndex] {
            case .pagedAttention, .slidingWindow:
                guard cache is PagedKVCache else {
                    throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                }
            case .recurrentMamba:
                guard let conv = cache as? ArraysCache, !(conv is MambaCache),
                      conv.state.isEmpty || conv.state.count == recurrentStateLayout.slotCount(layer: layerIndex)
                else {
                    throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                }
            default:
                throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
            }
            return PagedKVSharedLayerBatch(
                cache: cache,
                validateBatchStateClosure: {},
                syncRowsFromBatchClosure: {},
                writebackCompiledInnerStateClosure: { _, _ in
                    throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
                },
                pendingMTPResolutionsClosure: {
                    throw ContinuousBatchSchedulerError.unsupported("native_mtp_unsupported_recurrent_layout")
                }
            )
        }
    }

    /// Packs the rows' recurrent state of decoder layer `layer` into `batch`,
    /// one row per leading index, slot by slot, in row order. Integer slots
    /// (Qwen4-Exp's n-gram history) pack exactly as float ones do.
    static func packMambaRows(
        _ rows: [ArraysCache],
        into batch: ArraysCache,
        stateLayout: PagedKVRecurrentStateLayout = .mambaTwoSlot,
        layer: Int = 0
    ) throws {
        let slotCount = stateLayout.slotCount(layer: layer)
        let rowStates = rows.map(\.state)
        guard rowStates.allSatisfy({ $0.isEmpty || $0.count == slotCount }) else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_mamba_state")
        }
        guard rowStates.contains(where: { !$0.isEmpty }) else { return }
        for slot in 0 ..< slotCount {
            guard let first = rowStates.first(where: { $0.indices.contains(slot) })?[slot] else {
                throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
            }
            // A one-token joining row has not run prefill, so its recurrent
            // state is empty. Its missing verified slots receive zero state
            // (an all-zero n-gram history reads as eos, a fresh row's start).
            let slotArrays = rowStates.map { states in
                states.indices.contains(slot)
                    ? states[slot]
                    : MLXArray.zeros(first.shape, dtype: first.dtype)
            }
            guard slotArrays.allSatisfy({
                      $0.ndim >= 1
                          && $0.dim(0) == 1
                          && Array($0.shape.dropFirst()) == Array(first.shape.dropFirst())
                          && $0.dtype == first.dtype
                  })
            else {
                throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
            }
            batch[slot] = concatenated(slotArrays, axis: 0)
        }
    }

    static func syncMambaRows(
        from batch: ArraysCache,
        into rows: [ArraysCache],
        stateLayout: PagedKVRecurrentStateLayout = .mambaTwoSlot,
        layer: Int = 0
    ) {
        let batchedState = batch.state
        guard batchedState.count == stateLayout.slotCount(layer: layer),
              batchedState.allSatisfy({ $0.ndim >= 1 && $0.dim(0) == rows.count })
        else { return }
        for rowIndex in rows.indices {
            rows[rowIndex].state = batchedState.map { array in
                return array[rowIndex ..< rowIndex + 1, .ellipsis]
            }
            rows[rowIndex].offset = batch.offset
        }
    }
}

/// Per-row compiled-decode writeback. Compile-with-state can grow the batched
/// KV past each row's committed target; slicing must keep each row's own
/// prefix, not a batch-wide minimum.
enum PagedKVCompiledWriteback {
    static func rowSlices(
        keysValues compiledState: [MLXArray],
        targets: [Int]
    ) throws -> [(MLXArray, MLXArray)] {
        guard compiledState.count == 2 else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
        }
        let keys = compiledState[0]
        let values = compiledState[1]
        guard keys.ndim == 4,
              values.ndim == 4,
              keys.dim(0) == targets.count,
              values.dim(0) == targets.count,
              keys.dim(2) == values.dim(2),
              !targets.isEmpty
        else {
            throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
        }
        let compiledSequence = keys.dim(2)
        return try targets.enumerated().map { rowIndex, target in
            guard target > 0, compiledSequence >= target else {
                throw ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
            }
            return (
                keys[rowIndex ..< rowIndex + 1, 0..., 0..<target, 0...],
                values[rowIndex ..< rowIndex + 1, 0..., 0..<target, 0...]
            )
        }
    }
}

private struct PagedKVSharedLayerBatch {
    let cache: KVCache
    let validateBatchStateClosure: () throws -> Void
    let syncRowsFromBatchClosure: () -> Void
    let writebackCompiledInnerStateClosure: ([MLXArray], [Int]) throws -> Void
    let pendingMTPResolutionsClosure: () throws -> [NativeMTPPendingLayerResolution]

    func innerState() -> [MLXArray] {
        cache.innerState()
    }

    func validateBatchState() throws {
        try validateBatchStateClosure()
    }

    func syncRowsFromBatch() {
        syncRowsFromBatchClosure()
    }

    /// Syncs the rows and, for a batch its rows ride (decode sessions), gives
    /// each row still attached to it its own K/V back.
    func releaseRows() {
        if let cache = cache as? PagedKVBatchLayerCache {
            cache.detachRows()
        } else {
            syncRowsFromBatchClosure()
        }
    }

    /// `releaseRows` for a batch that is being replaced, also dropping its
    /// buffers so a replaced layer frees as soon as nothing reads it.
    func releaseRowsAndBuffers() {
        if let cache = cache as? PagedKVBatchLayerCache {
            cache.detachRowsAndRelease()
        } else {
            syncRowsFromBatchClosure()
        }
    }

    func materializePacked() {
        (cache as? PagedKVBatchLayerCache)?.materialize()
    }

    func writebackCompiledInnerState(_ compiledState: [MLXArray], targets: [Int]) throws {
        try writebackCompiledInnerStateClosure(compiledState, targets)
    }

    func pendingMTPResolutions() throws -> [NativeMTPPendingLayerResolution] {
        try pendingMTPResolutionsClosure()
    }
}

/// Per-row causal mask for a ragged shared prefill (SPEC-038 FR-CB2): row `b`
/// adds `queryTokens` tokens at absolute positions `rowOffsets[b] ..<
/// rowOffsets[b] + queryTokens`, and its keys are stored left-aligned and
/// right-padded to the longest row. Query `q` of row `b` attends key `j` iff
/// `j <= rowOffsets[b] + q` (inside the window, when one is set), which also
/// excludes every padded key of a shorter row. Shape `[B, 1, queryTokens,
/// max(rowOffsets) + queryTokens]`, built with array ops once per forward.
enum PagedKVRaggedPrefillMask {
    static func make(queryTokens: Int, rowOffsets: [Int], windowSize: Int?) -> MLXArray {
        let keyCount = (rowOffsets.max() ?? 0) + queryTokens
        let keyPositions = MLXArray(Int32(0) ..< Int32(keyCount))
            .reshaped([1, 1, 1, keyCount])
        let queryPositions = MLXArray(rowOffsets.map(Int32.init))
            .reshaped([rowOffsets.count, 1, 1, 1])
            + MLXArray(Int32(0) ..< Int32(queryTokens)).reshaped([1, 1, queryTokens, 1])
        var mask = keyPositions .<= queryPositions
        if let windowSize {
            mask = mask .&& (queryPositions .< keyPositions + MLXArray(Int32(windowSize)))
        }
        return mask
    }
}

/// The batch cache of a ragged shared prefill (SPEC-038 FR-CB2). Its rows
/// attend over their own keys like every batch cache
/// (`PagedKVBatchLayerCache.updateAndAttend`); the type marks a ragged
/// forward so the backend can reject it when the model attended outside
/// that path.
private final class PagedKVRaggedPrefillBatchLayerCache: PagedKVBatchLayerCache {}

/// One row's share of a batched attention call: its query columns, its own
/// keys (left-aligned in the batch buffer) and the mask its lone call takes.
struct PagedKVRowAttentionExtent: Equatable {
    let queryTokens: Int
    let keyTokens: Int
}

/// The vector attention route MLX core takes for a call (query length at
/// most 8), ported from core fork `Augustas11/mlx` tag
/// `v0.32.4-macprovider.4`, `mlx/backend/metal/scaled_dot_product_attention.cpp`:
/// vector mode at line 1508 (`q_pre.shape(2) <= 8`), one vs two passes at
/// line 1577, the `_gqa_<factor>` first-pass kernel at lines 754-763 (8x GQA
/// at head dim 64/128, 12x/16x GQA at head dim 128), the partition count at
/// lines 772-812 (with the `MLX_SDPA_BLOCKS` override at 808).
/// Within one route a row's result does not depend on padding: both kernels
/// (`kernels/sdpa_vector.h`) deal key `i` to partition `i mod P`, skip
/// masked keys, and reduce the `P` partials in a fixed order. A rebase that
/// changes that dispatch must update this port; the route-table test and the
/// cache-level bitwise tests fail when a boundary moves (runbook per-rebase
/// gate). An unknown route never shares the padded call.
enum PagedKVVectorAttentionRoute {
    struct Route: Equatable {
        let twoPass: Bool
        let partitions: Int
        let gqaKernel: Bool
    }

    /// The Metal architecture name core reads, and its `MLX_SDPA_BLOCKS`
    /// override (rounded up to 32 as core does).
    static let deviceArchitecture: String = ModelRuntime.metalArchitectureForQuantizedRoutes()
    static let partitionOverride: Int? = {
        guard let raw = ProcessInfo.processInfo.environment["MLX_SDPA_BLOCKS"],
              let value = Int(raw), value > 0
        else { return nil }
        return ((value + 31) / 32) * 32
    }()

    /// Core's `MLX_SDPA_D512_MIN_KL` (default 1024; 0 lifts the head dim
    /// 512 defaults).
    static let d512MinimumKeyTokens: Int = {
        guard let raw = ProcessInfo.processInfo.environment["MLX_SDPA_D512_MIN_KL"],
              let value = Int(raw)
        else { return 1024 }
        return value
    }()

    /// Whether core attends a call of at most 8 query tokens with a vector
    /// kernel (fork core `has_fused_kernel` and `use_fallback`,
    /// scaled_dot_product_attention.cpp). Any other call takes the
    /// composite fallback, whose matmuls depend on the batch: no shared
    /// call is exact for it.
    static func takesVectorKernel(
        keyTokens n: Int,
        queryTokens: Int,
        gqaFactor: Int,
        headDim: Int,
        valueDim: Int,
        hasArrayMask: Bool,
        d512MinimumKeyTokens: Int = d512MinimumKeyTokens
    ) -> Bool {
        guard queryTokens <= n, queryTokens * gqaFactor <= 32 else { return false }
        // 192/192 has a vector kernel, but `use_fallback` prefers the
        // composite for it.
        let supported = (headDim == valueDim && [64, 96, 128, 256, 512].contains(headDim))
            || (headDim == 192 && valueDim == 128)
            || (headDim == 96 && valueDim == 64)
        guard supported else { return false }
        guard headDim == 512 else { return true }
        if d512MinimumKeyTokens != 0, queryTokens != 1 || gqaFactor != 8 || hasArrayMask {
            return false
        }
        return n >= d512MinimumKeyTokens
    }

    static func route(
        keyTokens n: Int,
        queryTokens: Int,
        queryHeads: Int,
        kvHeads: Int,
        headDim: Int,
        valueDim: Int,
        hasArrayMask: Bool,
        architecture: String,
        partitionOverride: Int?
    ) -> Route? {
        guard queryTokens >= 1, queryTokens <= 8, kvHeads > 0, queryHeads % kvHeads == 0,
              takesVectorKernel(
                  keyTokens: n, queryTokens: queryTokens, gqaFactor: queryHeads / kvHeads,
                  headDim: headDim, valueDim: valueDim, hasArrayMask: hasArrayMask
              ),
              let device = architecture.last
        else { return nil }
        let large = device == "d" || device == "s"
        let twoPass = (large && n >= 1024) || (kvHeads < queryHeads && n >= 4096)
        guard twoPass else { return Route(twoPass: false, partitions: 32, gqaKernel: false) }
        let gqaFactor = queryHeads / kvHeads
        let gqaDims = (gqaFactor == 8 && (headDim == 64 || headDim == 128))
            || ((gqaFactor == 12 || gqaFactor == 16) && headDim == 128)
        let gqaKernel = !hasArrayMask && queryTokens == 1 && headDim == valueDim && gqaDims && n >= 8192
        let simdGroups = (queryHeads / kvHeads) * queryTokens
        var partitions: Int
        if device == "s" {
            partitions = 64
            if n > 1024 && simdGroups > 4 {
                partitions = n <= 8192 ? 128 : n <= 32768 ? 256 : n <= 65536 ? 512 : 1024
            }
        } else if device == "d" {
            partitions = 128
            if simdGroups <= 2 && n > 8192 {
                partitions = 256
            } else if simdGroups >= 6 {
                if n >= 16384 && n < 65536 {
                    partitions = 512
                } else if n >= 65536 {
                    partitions = 1024
                }
            }
        } else {
            partitions = simdGroups >= 4 ? 64 : 32
        }
        if let partitionOverride { partitions = partitionOverride }
        return Route(twoPass: true, partitions: partitions, gqaKernel: gqaKernel)
    }

    /// Rows whose lone call takes the padded call's route, so the padded call
    /// gives them their lone bits. Empty when the call is not a vector call,
    /// the padded call has no array mask (it would then attend padding), or
    /// the architecture is unknown.
    static func rowsMatchingPaddedCall(
        extents: [PagedKVRowAttentionExtent],
        queryTokens: Int,
        paddedKeyTokens: Int,
        queryHeads: Int,
        kvHeads: Int,
        headDim: Int,
        valueDim: Int,
        paddedCallHasArrayMask: Bool,
        loneCallHasArrayMask: Bool,
        architecture: String = deviceArchitecture,
        partitionOverride: Int? = partitionOverride
    ) -> Set<Int> {
        guard paddedCallHasArrayMask,
              let padded = route(
                  keyTokens: paddedKeyTokens,
                  queryTokens: queryTokens,
                  queryHeads: queryHeads,
                  kvHeads: kvHeads,
                  headDim: headDim,
                  valueDim: valueDim,
                  hasArrayMask: true,
                  architecture: architecture,
                  partitionOverride: partitionOverride
              )
        else { return [] }
        return Set(extents.indices.filter { row in
            let extent = extents[row]
            return extent.queryTokens == queryTokens
                && route(
                    keyTokens: extent.keyTokens,
                    queryTokens: extent.queryTokens,
                    queryHeads: queryHeads,
                    kvHeads: kvHeads,
                    headDim: headDim,
                    valueDim: valueDim,
                    hasArrayMask: loneCallHasArrayMask,
                    architecture: architecture,
                    partitionOverride: partitionOverride
                ) == padded
        })
    }
}

/// Diagnostic only (off unless a probe turns it on): exact bit
/// fingerprints of one row's inputs and output at every paged attention
/// call, in call order, so a lone run and a shared run of the same row can
/// be compared call by call (#2328).
enum PagedKVAttentionTrace {
    struct Entry: Equatable {
        /// Forward index in the run: prompt chunks first, then decode steps.
        let forward: Int
        /// Order of the row's layer cache among the caches the run attended.
        let layer: Int
        let queryTokens: Int
        let keyTokens: Int
        let kvHeads: Int
        let windowed: Bool
        let queries: [Int64]
        let keys: [Int64]
        let values: [Int64]
        let output: [Int64]
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var enabled = false
    nonisolated(unsafe) private static var layers: [ObjectIdentifier: Int] = [:]
    nonisolated(unsafe) private static var layerCounts: [Int: Int] = [:]
    nonisolated(unsafe) private static var forwards: [Int: Int] = [:]
    nonisolated(unsafe) private static var entries: [Int: [Entry]] = [:]

    /// Starts recording every row of every paged attention call.
    static func begin() {
        lock.lock()
        defer { lock.unlock() }
        enabled = true
        layers = [:]
        layerCounts = [:]
        forwards = [:]
        entries = [:]
    }

    /// Stops recording; the entries of each batch row index, in call order.
    static func end() -> [Int: [Entry]] {
        lock.lock()
        defer { lock.unlock() }
        enabled = false
        let recorded = entries
        entries = [:]
        layers = [:]
        return recorded
    }

    static func record(rowCaches: [PagedKVCache], queries: MLXArray, keys: MLXArray, values: MLXArray, output: MLXArray) {
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return }
        let rows = min(rowCaches.count, queries.dim(0), keys.dim(0), values.dim(0), output.dim(0))
        for row in 0 ..< rows {
            let id = ObjectIdentifier(rowCaches[row])
            let layer: Int
            if let known = layers[id] {
                layer = known
            } else {
                layer = layerCounts[row, default: 0]
                layerCounts[row] = layer + 1
                layers[id] = layer
            }
            if layer == 0 { forwards[row, default: -1] += 1 }
            func own(_ array: MLXArray) -> [Int64] {
                fingerprint(array[row ..< row + 1, 0..., 0..., 0...])
            }
            entries[row, default: []].append(Entry(
                forward: forwards[row, default: 0],
                layer: layer,
                queryTokens: queries.dim(2),
                keyTokens: rowCaches[row].offset,
                kvHeads: keys.dim(1),
                windowed: rowCaches[row].attentionWindowTokens != nil,
                queries: own(queries),
                keys: own(keys),
                values: own(values),
                output: own(output)
            ))
        }
    }

    /// Two exact integer sums over the array's raw bits (plain and
    /// position-weighted): equal arrays give equal sums, and any changed
    /// element changes them.
    static func fingerprint(_ array: MLXArray) -> [Int64] {
        let raw: MLXArray
        switch array.itemSize {
        case 2: raw = array.view(dtype: .uint16)
        case 4: raw = array.view(dtype: .uint32)
        default: raw = array.asType(.float32).view(dtype: .uint32)
        }
        let flat = raw.asType(.int64).reshaped([-1])
        let weights = (MLXArray.arange(flat.dim(0), dtype: .int64) % 65_521) + 1
        let sums = stacked([flat.sum(), (flat * weights).sum()])
        eval(sums)
        return sums.asArray(Int64.self)
    }
}

#if MACPROVIDER_LAB_HARNESS && MACPROVIDER_SECTION_TIMING
/// Lab profiles only (#2469): one stderr line per distinct (query columns,
/// mask kind, kernel) of the batch cache's attention calls, naming the MLX
/// core SDPA kernel the call's shape takes by `PagedKVVectorAttentionRoute`
/// (the ported dispatch). Only while the engine's lab timing is on.
enum PagedKVLabSDPARouteTrace {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen = Set<String>()

    static func kernelName(
        queryTokens: Int, keyTokens: Int, queryHeads: Int, kvHeads: Int,
        headDim: Int, valueDim: Int, hasArrayMask: Bool
    ) -> (name: String, partitions: Int?) {
        // More than 8 query columns: core's full-attention (prefill) kernel or
        // its composite fallback, never a vector kernel.
        guard queryTokens <= 8 else { return ("full_or_fallback", nil) }
        guard let route = PagedKVVectorAttentionRoute.route(
            keyTokens: keyTokens, queryTokens: queryTokens, queryHeads: queryHeads,
            kvHeads: kvHeads, headDim: headDim, valueDim: valueDim, hasArrayMask: hasArrayMask,
            architecture: PagedKVVectorAttentionRoute.deviceArchitecture,
            partitionOverride: PagedKVVectorAttentionRoute.partitionOverride
        ) else { return ("composite_fallback", nil) }
        guard route.twoPass else { return ("sdpa_vector", nil) }
        return (route.gqaKernel ? "sdpa_vector_2pass_1_gqa" : "sdpa_vector_2pass_1", route.partitions)
    }

    static func record(
        queries: MLXArray, keys: MLXArray, values: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode
    ) {
        guard LabSectionTimer.enabled, queries.ndim == 4, keys.ndim == 4, values.ndim == 4 else { return }
        let maskKind: String
        switch mask {
        case .none: maskKind = "none"
        case .causal: maskKind = "causal"
        case .array: maskKind = "array"
        default: maskKind = "other"
        }
        let kernel = kernelName(
            queryTokens: queries.dim(2), keyTokens: keys.dim(2), queryHeads: queries.dim(1),
            kvHeads: keys.dim(1), headDim: queries.dim(3), valueDim: values.dim(3),
            hasArrayMask: maskKind == "array"
        )
        let key = "\(queries.dim(2))/\(maskKind)/\(kernel.name)"
        guard lock.withLock({ seen.insert(key).inserted }) else { return }
        let line = "event=lab_sdpa_route rows=\(queries.dim(0)) q_tokens=\(queries.dim(2)) "
            + "key_tokens=\(keys.dim(2)) q_heads=\(queries.dim(1)) kv_heads=\(keys.dim(1)) "
            + "head_dim=\(queries.dim(3)) value_dim=\(values.dim(3)) mask=\(maskKind) "
            + "arch=\(PagedKVVectorAttentionRoute.deviceArchitecture) kernel=\(kernel.name) "
            + "partitions=\(kernel.partitions.map(String.init) ?? "-")\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}
#endif

enum PagedKVRowAttention {
    /// Whether MLX core reduces a row attended alone in another order than
    /// the same row inside one batched call of equal-length rows, so each row
    /// needs its own call. That holds for a call over a single KV head that
    /// core attends with its composite fallback: every prompt call (more than
    /// 8 query tokens) and every short call no vector kernel takes
    /// (`PagedKVVectorAttentionRoute.route` is nil), such as head dim 512 at
    /// a GQA factor other than 8. Alone, the fallback's two matmuls have one
    /// batch after `collapse_batches`: the query heads fold into the GEMM
    /// rows (fork core `matmul.cpp` batch collapse), and with few rows and a
    /// long history `scores @ V` takes split-K (`steel_gemm_splitk_axpby`,
    /// batch size 1 only), which sums keys in partitions. In a batch of two
    /// each row keeps its own batches: the plain GEMM for a prompt chunk,
    /// GEMV for one decode token. Gemma 4 12B's full-attention layers (16
    /// query heads, 1 KV head, head dim 512) hit this on the 64-token chunk
    /// after 1024 keys (M = 16 x 64, N = 512, K = 1088) and at every decode
    /// step (M = 16, N = 512, K = keys) (#2328). Vector kernels attend each
    /// (row, head) alone and keep one call.
    static func loneCallReducesDifferently(
        rows: Int,
        queryTokens: Int,
        queryHeads: Int,
        kvHeads: Int,
        headDim: Int,
        valueDim: Int,
        keyTokens: Int,
        loneCallHasArrayMask: Bool,
        architecture: String = PagedKVVectorAttentionRoute.deviceArchitecture
    ) -> Bool {
        guard rows > 1, kvHeads == 1 else { return false }
        return queryTokens > 8 || PagedKVVectorAttentionRoute.route(
            keyTokens: keyTokens,
            queryTokens: queryTokens,
            queryHeads: queryHeads,
            kvHeads: kvHeads,
            headDim: headDim,
            valueDim: valueDim,
            hasArrayMask: loneCallHasArrayMask,
            architecture: architecture,
            partitionOverride: nil
        ) == nil
    }

    /// Per-row extents when one batched SDPA call would not give every row
    /// its lone bits, else nil (one call is exact). Rows whose keys or query
    /// columns are padded to a longer neighbour need their own call:
    /// - decode and ragged prefill: row `b` holds `offsetsBefore[b] + L` keys
    ///   and all `L` query columns;
    /// - packed MTP verification: row `b` holds `queryOffset + inputCount`
    ///   keys and its first `inputCount` columns are real.
    static func extents(
        queryTokens: Int,
        offsetsBefore: [Int],
        packedRows: [(queryOffset: Int, inputCount: Int)]?
    ) -> [PagedKVRowAttentionExtent]? {
        guard offsetsBefore.count > 1, queryTokens > 0 else { return nil }
        let extents: [PagedKVRowAttentionExtent]
        if let packedRows {
            guard packedRows.count == offsetsBefore.count,
                  packedRows.allSatisfy({ $0.inputCount >= 1 && $0.inputCount <= queryTokens && $0.queryOffset >= 0 })
            else { return nil }
            extents = packedRows.map {
                PagedKVRowAttentionExtent(queryTokens: $0.inputCount, keyTokens: $0.queryOffset + $0.inputCount)
            }
        } else {
            guard offsetsBefore.allSatisfy({ $0 >= 0 }) else { return nil }
            extents = offsetsBefore.map {
                PagedKVRowAttentionExtent(queryTokens: queryTokens, keyTokens: $0 + queryTokens)
            }
        }
        let padded = Set(extents.map(\.keyTokens)).count > 1
            || extents.contains { $0.queryTokens < queryTokens }
        return padded ? extents : nil
    }
}

/// Stages one Inkling 2 attention visit's K/V during a single-row native-MTP
/// verify round without mutating `rowCache` until finalize. Intentionally does
/// not conform to `KVCacheRowAttentionProtocol` so `Inkling2Model` calls
/// `update(keys:values:)` directly for both multi-token verify (`verify == true`)
/// and depth-0 single-token verify (`width == 1`), receiving chronological K/V.
private final class Inkling2StagedAttentionCache: KVCache, @unchecked Sendable {
    private let rowCache: PagedKVCache
    private let inputTokenCount: Int
    private let proposalTokenCount: Int
    var offset: Int
    private(set) var pendingResolution: PagedKVBatchLayerCache.PendingMTPResolution?

    init(rowCache: PagedKVCache, inputTokenCount: Int, proposalTokenCount: Int) {
        self.rowCache = rowCache
        self.inputTokenCount = inputTokenCount
        self.proposalTokenCount = proposalTokenCount
        self.offset = rowCache.offset
    }

    var maxSize: Int? { rowCache.maxSize }
    var state: [MLXArray] {
        get { rowCache.state }
        set { _ = newValue }
    }
    var metaState: [String] {
        get { [] }
        set { _ = newValue }
    }
    var isTrimmable: Bool { false }
    func innerState() -> [MLXArray] { [] }
    func trim(_ n: Int) -> Int { 0 }
    func makeMask(
        n: Int,
        windowSize: Int?,
        returnArray: Bool
    ) -> MLXFast.ScaledDotProductAttentionMaskMode {
        rowCache.makeMask(n: n, windowSize: windowSize, returnArray: returnArray)
    }
    func copy() -> any KVCache {
        Inkling2StagedAttentionCache(
            rowCache: rowCache,
            inputTokenCount: inputTokenCount,
            proposalTokenCount: proposalTokenCount
        )
    }

    func update(keys: MLXArray, values: MLXArray) -> (MLXArray, MLXArray) {
        let resolvedKeys: MLXArray
        let resolvedValues: MLXArray
        if let staged = rowCache.stageUncommitted(keys: keys, values: values) {
            resolvedKeys = staged.0
            resolvedValues = staged.1
        } else if case let state = rowCache.state, state.count == 2 {
            resolvedKeys = concatenated([state[0], keys], axis: 2)
            resolvedValues = concatenated([state[1], values], axis: 2)
        } else if rowCache.storedTokens == 0 {
            resolvedKeys = keys
            resolvedValues = values
        } else {
            return (keys, values)
        }
        offset += keys.dim(2)
        pendingResolution = PagedKVBatchLayerCache.PendingMTPResolution(
            rowCache: rowCache,
            inputTokenCount: inputTokenCount,
            proposalTokenCount: proposalTokenCount,
            inputKeys: keys,
            inputValues: values,
            keepsRingAnchor: true
        )
        if let window = rowCache.attentionWindowTokens, window > 0 {
            let maxPresented = window + keys.dim(2) - 1
            if resolvedKeys.dim(2) > maxPresented {
                let start = resolvedKeys.dim(2) - maxPresented
                return (
                    resolvedKeys[0..., 0..., start..., 0...],
                    resolvedValues[0..., 0..., start..., 0...]
                )
            }
        }
        return (resolvedKeys, resolvedValues)
    }
}

/// Owns the staged `MTPKVCacheTransaction` over an Inkling 2 row's 48
/// `ConvolutionTailCache` visits for one native-MTP verify round. Each visit
/// pairs a dummy `KVCacheSimple` (satisfied at commit with a minimal zero
/// tensor of length `inputCount`) with the row's live `ConvolutionTailCache`
/// so `KVCacheRound` records and cuts every short-convolution tail exactly as
/// the serial native path does.
private final class Inkling2ConvTailTransaction {
    let inputCount: Int
    let proposalCount: Int
    private let storage: MTPKVCacheStorage
    private let transaction: MTPKVCacheTransaction
    private let dummyAttentionCaches: [KVCache]
    private let liveConvTails: [ConvolutionTailCache]
    private var resolved = false

    init(
        storage: MTPKVCacheStorage,
        transaction: MTPKVCacheTransaction,
        dummyAttentionCaches: [KVCache],
        liveConvTails: [ConvolutionTailCache],
        inputCount: Int,
        proposalCount: Int
    ) {
        self.storage = storage
        self.transaction = transaction
        self.dummyAttentionCaches = dummyAttentionCaches
        self.liveConvTails = liveConvTails
        self.inputCount = inputCount
        self.proposalCount = proposalCount
    }

    func stageCommit(retaining: Int) throws -> [MLXArray] {
        guard !resolved else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_duplicate_finalize_row")
        }
        guard retaining > 0, retaining <= inputCount else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_finalize_input_count_mismatch")
        }
        let dummy = MLXArray.zeros([1, 1, inputCount, 1], dtype: .float16)
        for cache in dummyAttentionCaches {
            _ = cache.update(keys: dummy, values: dummy)
        }
        _ = try transaction.commit(retaining: retaining)
        resolved = true
        return liveConvTails.flatMap(\.state)
    }

    func rollback() {
        guard !resolved else { return }
        _ = try? transaction.rollback()
        resolved = true
    }
}

private enum NativeMTPPendingLayerResolution {
    case pagedAttention(PagedKVBatchLayerCache.PendingMTPResolution)
    case pagedMLA(PagedMLABatchLayerCache.PendingMTPResolution)
    case recurrent(MTPPackedMambaRowTransaction)
    case inkling2ConvTails(Inkling2ConvTailTransaction)

    var inputTokenCount: Int {
        switch self {
        case .pagedAttention(let resolution): resolution.inputTokenCount
        case .pagedMLA(let resolution): resolution.inputTokenCount
        case .recurrent(let resolution): resolution.inputCount
        case .inkling2ConvTails(let resolution): resolution.inputCount
        }
    }

    var proposalTokenCount: Int {
        switch self {
        case .pagedAttention(let resolution): resolution.proposalTokenCount
        case .pagedMLA(let resolution): resolution.proposalTokenCount
        case .recurrent(let resolution): resolution.proposalCount
        case .inkling2ConvTails(let resolution): resolution.proposalCount
        }
    }

    /// Publish this layer's committed row state and return the arrays to
    /// evaluate. Finalize evaluates every row and layer of a round together.
    func stageCommit(inputCount: Int) throws -> [MLXArray] {
        switch self {
        case .pagedAttention(let resolution):
            try resolution.stageCommit(inputCount: inputCount)
        case .pagedMLA(let resolution):
            try resolution.stageCommit(inputCount: inputCount)
        case .recurrent(let resolution):
            try resolution.stageCommit(retaining: inputCount)
        case .inkling2ConvTails(let resolution):
            try resolution.stageCommit(retaining: inputCount)
        }
    }

    func rollback() {
        if case .inkling2ConvTails(let resolution) = self {
            resolution.rollback()
        }
    }
}

private class PagedKVBatchLayerCache: MTPPackedVerificationCache, KVCacheSinkAttentionProtocol, KVCacheAttentionReturningStateProtocol, @unchecked Sendable {
    fileprivate struct PendingMTPResolution {
        let rowCache: PagedKVCache
        let inputTokenCount: Int
        let proposalTokenCount: Int
        let inputKeys: MLXArray
        let inputValues: MLXArray
        /// Column-exact verification: the row keeps the sliding ring its
        /// one-token decode steps would have kept, as if the accepted columns
        /// had been appended one at a time.
        var keepsRingAnchor = false

        func commit(inputCount: Int) throws {
            eval(try stageCommit(inputCount: inputCount))
        }

        /// Write the accepted prefix into the row cache without evaluating it;
        /// returns the arrays `commit` would have evaluated.
        func stageCommit(inputCount: Int) throws -> [MLXArray] {
            guard inputCount >= 0, inputCount <= inputTokenCount else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_finalize_input_count_mismatch")
            }
            guard inputCount > 0 else { return [] }
            let keySlice = inputKeys[0..., 0..., 0 ..< inputCount, 0...]
            let valueSlice = inputValues[0..., 0..., 0 ..< inputCount, 0...]
            let anchor = rowCache.slidingRingAnchor
            let updated = rowCache.update(keys: keySlice, values: valueSlice)
            if keepsRingAnchor { rowCache.slidingRingAnchor = anchor }
            return [updated.0, updated.1]
        }
    }

    fileprivate let rowCaches: [PagedKVCache]
    private var preparedLengths: [Int]?
    fileprivate var preparedMTPPackedRowMaps: [MTPPackedVerificationRowMap]?
    private var mtpPackedForwardDidUpdate = false
    private var pendingMTPResolutionsByRow: [PendingMTPResolution]?
    /// `[B, H, capacity, D]` batch buffers; only `[..<length]` is logical. Rows
    /// shorter than `length` are zero past their own stored tokens, exactly
    /// the padding `concatenatePadded` produced.
    private let storage = PagedKVBatchStorage()
    private var keys: MLXArray? {
        get { storage.keys }
        set { storage.keys = newValue }
    }
    private var values: MLXArray? {
        get { storage.values }
        set { storage.values = newValue }
    }
    /// Decode-session batches hand each row's K/V to the batch buffers
    /// (`PagedKVCache.attachToBatch`) while the rows ride it, so a row's
    /// history is not held twice: once in its own cache and again, padded,
    /// in the batch. Rows get their own copy back when they leave
    /// (`detachRows`) or are next written outside the batch.
    private let attachesRows: Bool
    private var length = 0
    /// Each row's `mutationCount` right after this batch last wrote it. The
    /// in-place ragged path is used only while every row still matches, so a
    /// row changed elsewhere (bridge trim, state writeback) forces a rebuild.
    private var rowMutationCounts: [Int]?
    /// Live lockstep sequence length. When set, `update` concatenates on the
    /// batch tensors instead of looping per row (required for `MLX.compile()`).
    private var batchedOffset: Int?
    /// Ragged one-token decode (#2256): each row's live length while the batch
    /// buffer alone holds the rows' newest tokens, as `batchedOffset` does for
    /// lockstep rows. Set only while the buffer mirrors every row's history
    /// (row `r` in `[..<offset_r]`, zero past it); `syncRowsFromBatch` (or any
    /// path that reads the rows) writes them back first.
    private var deferredRowOffsets: [Int]?
    /// Test diagnostics (DEBUG builds count): one-token ragged steps that
    /// wrote the batch buffer only.
    nonisolated(unsafe) fileprivate static var deferredRaggedDecodeSteps = 0

    /// `attachRows` (decode sessions) attaches rows that hold full, unwindowed
    /// history; sliding-window rows take the per-row update path, where an
    /// attached row would copy its history out every step.
    /// Native MTP verification attends every verify column as the one-token
    /// decode step at its position would (`attendVerificationColumnsAsDecode`).
    /// Set for families whose verify must equal ordinary decode bit for bit
    /// and whose decode attention a multi-column call cannot reproduce
    /// (Gemma 4: sliding-window ring order, head-dim-512 fallback, #2328).
    var columnExactVerification = false

    /// Inkling 2 (#2505): the model attends every row itself through
    /// `updateAndAttendRows`, over the K/V the row's own cache returns, so
    /// the batch keeps no padded buffers and never packs the rows.
    let attendsRowsThroughModel: Bool

    init(rowCaches: [PagedKVCache], attachRows: Bool = false, rowAttention: Bool = false) {
        self.rowCaches = rowCaches
        self.attendsRowsThroughModel = rowAttention
        self.attachesRows = attachRows && !rowAttention
            && rowCaches.allSatisfy { !$0.reconstructViaGather && $0.attentionWindowTokens == nil }
        if !rowAttention { packFromRows() }
    }

    private var rowsAttached: Bool {
        attachesRows && rowCaches.allSatisfy { $0.isAttached(to: storage) }
    }

    #if DEBUG || MACPROVIDER_LAB_HARNESS
    /// Lab trace (#2396): which branch the last `syncRowsFromBatch` took and
    /// the batch length it saw.
    var labLastSyncPath = "never"
    var labLastSyncLength = -1
    var labStorage: PagedKVBatchStorage { storage }
    var labRowsAttached: Bool { rowsAttached }
    var labAttachesRows: Bool { attachesRows }
    var labBatchedOffset: Int { batchedOffset ?? -1 }
    var labDeferredRowOffsets: [Int] { deferredRowOffsets ?? [] }
    #endif

    /// Ends this batch for its rows: syncs them, then gives every row still
    /// attached to it its own copy of its K/V. A row already re-attached to a
    /// newer batch keeps that batch's storage.
    func detachRows() {
        syncRowsFromBatch()
        for cache in rowCaches where cache.isAttached(to: storage) {
            cache.detachFromBatch()
        }
    }

    /// Evaluates the packed batch buffers now, so the arrays they were packed
    /// from (an older batch's buffers, joining rows' own K/V) can be freed
    /// layer by layer instead of all staying resident until the first forward.
    func materialize() {
        guard let keys, let values else { return }
        eval(keys, values)
    }

    /// `detachRows`, then drops this batch's buffers. Rows that left get a
    /// lazy copy of their history first, which keeps only what they need.
    func detachRowsAndRelease() {
        detachRows()
        keys = nil
        values = nil
        length = 0
        rowMutationCounts = nil
        batchedOffset = nil
    }

    var offset: Int {
        batchedOffset ?? deferredRowOffsets?.min() ?? (rowCaches.map(\.offset).min() ?? 0)
    }

    var ropeOffset: RoPEOffset {
        .batch(MLXArray(preUpdateOffsets.map(Int32.init)))
    }

    var batchOffset: MLXArray {
        MLXArray(hostBatchOffsets.map(Int32.init))
    }

    /// Host integers `batchOffset` is built from. The packed-verify facade
    /// validates row positions against these instead of a per-layer device
    /// readback.
    var mtpPackedHostBatchOffsets: [Int]? {
        hostBatchOffsets
    }

    private var hostBatchOffsets: [Int] {
        if mtpPackedForwardDidUpdate, let rowMaps = preparedMTPPackedRowMaps {
            return rowMaps.map { $0.queryOffset + $0.inputCount }
        }
        return preUpdateOffsets
    }

    var maxSize: Int? {
        rowCaches.compactMap(\.maxSize).min()
    }

    /// The rows' allocator block size; batch buffers grow in whole blocks too.
    private var blockSizeTokens: Int {
        rowCaches.first?.blockSizeTokens ?? 1
    }

    func innerState() -> [MLXArray] {
        guard let keys, let values else { return [] }
        return [Self.prefix(keys, length), Self.prefix(values, length)]
    }

    func syncRowsFromBatch() {
        // Only the lockstep-concat path (equal-length rows) writes KV to the
        // batch tensors alone; it is the one that sets `batchedOffset`. Ragged
        // rows take the per-row `update` path, which already wrote each row's
        // own cache and left the batch tensors padded to the longest row.
        // Copying those padded tensors back would give every shorter row the
        // batch-max length and fail the next window with
        // `paged_kv_block_table_mismatch` (Studio, 2+ concurrent rows).
        // Deferred ragged rows write back each row's own prefix instead.
        #if DEBUG || MACPROVIDER_LAB_HARNESS
        labLastSyncPath = deferredRowOffsets != nil ? "deferred_flush"
            : batchedOffset == nil ? "noop_ragged"
            : rowsAttached ? "lockstep_attached_adopt" : "lockstep_state_restore"
        labLastSyncLength = length
        #endif
        if deferredRowOffsets != nil {
            flushDeferredRows()
            return
        }
        guard batchedOffset != nil else { return }
        if rowsAttached {
            // The rows already read their K/V from the batch buffers; only
            // their lengths move, as the `state` restore below would set them.
            rowCaches.forEach { $0.adoptBatchLength(length) }
            batchedOffset = nil
            return
        }
        let state = innerState()
        guard state.count == 2 else { return }
        let keys = state[0]
        let values = state[1]
        guard keys.ndim == 4,
              values.ndim == 4,
              keys.dim(0) == rowCaches.count,
              values.dim(0) == rowCaches.count
        else {
            return
        }
        for (rowIndex, cache) in rowCaches.enumerated() {
            Self.adoptWindowEnd(
                cache,
                keys: keys[rowIndex ..< rowIndex + 1, 0..., 0..., 0...],
                values: values[rowIndex ..< rowIndex + 1, 0..., 0..., 0...]
            )
        }
        batchedOffset = nil
    }

    /// A row takes back the history this batch decoded for it. The row's
    /// ring continues: unlike a restored snapshot, nothing re-linearized it,
    /// so it keeps `slidingRingAnchor` (the state setter would restart the
    /// ring there, and every later window would present its sliding-window
    /// keys in another slot order than its serial `RotatingKVCache`, #2256).
    private static func adoptWindowEnd(_ cache: PagedKVCache, keys: MLXArray, values: MLXArray) {
        let anchor = cache.slidingRingAnchor
        cache.state = [keys, values]
        cache.slidingRingAnchor = anchor
    }

    /// Writes deferred ragged rows back: row `r` takes `[..<offset_r]` of the
    /// buffer, which then still mirrors every row.
    private func flushDeferredRows() {
        guard let offsets = deferredRowOffsets else { return }
        deferredRowOffsets = nil
        guard let keys, let values else { return }
        for (rowIndex, cache) in rowCaches.enumerated() {
            Self.adoptWindowEnd(
                cache,
                keys: keys[rowIndex ..< rowIndex + 1, 0..., ..<offsets[rowIndex], 0...],
                values: values[rowIndex ..< rowIndex + 1, 0..., ..<offsets[rowIndex], 0...]
            )
        }
        rowMutationCounts = rowCaches.map(\.mutationCount)
    }

    func writebackCompiledInnerState(_ compiledState: [MLXArray], targets: [Int]) throws {
        let slices = try PagedKVCompiledWriteback.rowSlices(
            keysValues: compiledState,
            targets: targets
        )
        for (rowIndex, cache) in rowCaches.enumerated() {
            cache.state = [slices[rowIndex].0, slices[rowIndex].1]
        }
        packFromRows()
    }

    /// Set while `updateAndAttend` runs this layer's update.
    private var insideUpdateAndAttend = false
    /// True once a padded update (rows of different key extents) reached
    /// this cache without `updateAndAttend`: the model called SDPA itself
    /// over the padded batch, so its rows' attention followed the padded
    /// route (SPEC-038 FR-CB2). The backend fails that forward.
    private(set) var attendedOutsideCachePath = false

    func update(keys incomingKeys: MLXArray, values incomingValues: MLXArray) -> (MLXArray, MLXArray) {
        if attendsRowsThroughModel {
            // A row-attention batch never presents padded K/V: a model that
            // asks for it would attend outside its rows.
            attendedOutsideCachePath = true
        }
        if !insideUpdateAndAttend,
           incomingKeys.ndim == 4,
           PagedKVRowAttention.extents(
               queryTokens: incomingKeys.dim(2),
               offsetsBefore: preUpdateOffsets,
               packedRows: preparedMTPPackedRowMaps?.map { (queryOffset: $0.queryOffset, inputCount: $0.inputCount) }
           ) != nil
        {
            attendedOutsideCachePath = true
        }
        guard incomingKeys.ndim == 4,
              incomingValues.ndim == 4,
              incomingKeys.dim(0) == rowCaches.count,
              incomingValues.dim(0) == rowCaches.count
        else {
            return (incomingKeys, incomingValues)
        }
        if let rowMaps = preparedMTPPackedRowMaps {
            return updatePackedMTPVerification(keys: incomingKeys, values: incomingValues, rowMaps: rowMaps)
        }
        if allowsLockstepConcat,
           let existingKeys = keys,
           let existingValues = values,
           length == offset
        {
            let start = length
            let incomingTokenCount = incomingKeys.dim(2)
            let newKeys = Self.write(incomingKeys, into: existingKeys, rowStarts: nil, stored: start, maxTokens: maxSize, blockSizeTokens: blockSizeTokens)
                ?? concatenated([Self.prefix(existingKeys, start), incomingKeys], axis: 2)
            let newValues = Self.write(incomingValues, into: existingValues, rowStarts: nil, stored: start, maxTokens: maxSize, blockSizeTokens: blockSizeTokens)
                ?? concatenated([Self.prefix(existingValues, start), incomingValues], axis: 2)
            keys = newKeys
            values = newValues
            length = start + incomingTokenCount
            rowMutationCounts = nil
            batchedOffset = (batchedOffset ?? offset) + incomingTokenCount
            if incomingTokenCount > 1 { rowCaches.forEach { $0.slidingRingAnchor = length } }
            return presentation(
                keys: Self.prefix(newKeys, length),
                values: Self.prefix(newValues, length),
                priorTokens: start,
                incomingTokens: incomingTokenCount
            )
        }
        if allowsLockstepConcat, keys == nil, values == nil {
            keys = Self.prefix(incomingKeys, incomingKeys.dim(2))
            values = Self.prefix(incomingValues, incomingValues.dim(2))
            length = incomingKeys.dim(2)
            rowMutationCounts = nil
            batchedOffset = incomingKeys.dim(2)
            if length > 1 { rowCaches.forEach { $0.slidingRingAnchor = length } }
            return presentation(
                keys: incomingKeys,
                values: incomingValues,
                priorTokens: 0,
                incomingTokens: incomingKeys.dim(2)
            )
        }
        if let updated = updateDeferredRagged(keys: incomingKeys, values: incomingValues) {
            return updated
        }
        if let updated = updateRaggedInPlace(keys: incomingKeys, values: incomingValues) {
            batchedOffset = nil
            return updated
        }
        let countsBefore = rowCaches.map(\.mutationCount)
        var updatedKeys: [MLXArray] = []
        var updatedValues: [MLXArray] = []
        updatedKeys.reserveCapacity(rowCaches.count)
        updatedValues.reserveCapacity(rowCaches.count)
        for (rowIndex, cache) in rowCaches.enumerated() {
            let keySlice = incomingKeys[rowIndex ..< rowIndex + 1, 0..., 0..., 0...]
            let valueSlice = incomingValues[rowIndex ..< rowIndex + 1, 0..., 0..., 0...]
            let updated = cache.update(keys: keySlice, values: valueSlice)
            updatedKeys.append(updated.0)
            updatedValues.append(updated.1)
        }
        let mergedKeys = Self.concatenatePadded(updatedKeys, fallback: incomingKeys)
        let mergedValues = Self.concatenatePadded(updatedValues, fallback: incomingValues)
        length = mergedKeys.dim(2)
        keys = Self.prefix(mergedKeys, length)
        values = Self.prefix(mergedValues, length)
        // The buffer mirrors the rows only if every row accepted the update;
        // a rejected row contributed its raw input instead of its history.
        let countsAfter = rowCaches.map(\.mutationCount)
        rowMutationCounts = zip(countsBefore, countsAfter).allSatisfy { $0 != $1 } ? countsAfter : nil
        batchedOffset = nil
        return (mergedKeys, mergedValues)
    }

    /// SPEC-038 FR-CB2 row isolation for attention. Rows of different lengths
    /// share one buffer, left-aligned and zero-padded to the longest row. One
    /// SDPA call over that buffer masks the padding, so the math is per row,
    /// but MLX core picks its kernel from the padded shape: the vector
    /// (decode/verify) kernels choose one or two passes and the two-pass
    /// partition count from the key length, and the unfused prompt path
    /// (head dims 192/256) blocks its GEMMs by it. Either can change a row's
    /// floating-point reduction order with its neighbours.
    ///
    /// For prompt chunks every padded row attends in its own call over exactly
    /// its own keys. For the vector kernels a padded row keeps its lone bits
    /// whenever its own key length selects the same route as the padded call
    /// (`PagedKVVectorAttentionRoute`): both kernels deal key `i` to partition
    /// `i mod P` and skip masked keys. So one batched call serves every row
    /// whose lone route equals the padded call's, and only the others (a short
    /// row below the two-pass switch, a row in another partition-count class,
    /// a narrower verify row) attend in their own call.
    ///
    /// A split row's mask: for a plain mask this cache built (padding and
    /// causality only), the mask its lone call takes (none for one decode
    /// token, causal for a prompt chunk, its slice of the packed mask for
    /// verification); for any other array mask, its own slice of that mask,
    /// so the mask's semantics are kept. Sliding-window rows (decode only)
    /// attend over their presented suffix. A padded call that cannot be
    /// isolated (rows whose stored keys do not match their extents, an
    /// unmasked multi-token call, an unsupported layout) keeps the single
    /// call and is flagged like a model that calls SDPA itself, so the
    /// backend fails that forward and serializes rows. Rows of one length
    /// keep the single call. Every other operator stays batched.
    func updateAndAttend(
        queries: MLXArray,
        keys incomingKeys: MLXArray,
        values incomingValues: MLXArray,
        scale: Float,
        mask: MLXFast.ScaledDotProductAttentionMaskMode
    ) -> MLXArray {
        let output = attendRows(queries: queries, keys: incomingKeys, values: incomingValues, scale: scale, mask: mask, sinks: nil).output
        PagedKVAttentionTrace.record(
            rowCaches: rowCaches, queries: queries, keys: incomingKeys, values: incomingValues, output: output
        )
        return output
    }

    /// GPT-OSS attention with per-head sinks takes the same per-row route:
    /// every split row's call carries the sinks the model's own call would.
    func updateAndAttend(
        queries: MLXArray,
        keys incomingKeys: MLXArray,
        values incomingValues: MLXArray,
        scale: Float,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        sinks: MLXArray
    ) -> MLXArray {
        let output = attendRows(queries: queries, keys: incomingKeys, values: incomingValues, scale: scale, mask: mask, sinks: sinks).output
        PagedKVAttentionTrace.record(
            rowCaches: rowCaches, queries: queries, keys: incomingKeys, values: incomingValues, output: output
        )
        return output
    }

    /// Gemma 4's layers whose K/V the drafter reads attend here too, so
    /// they take the same route as every other layer, and get the K/V a
    /// plain `update` returns.
    func updateAndAttendReturningState(
        queries: MLXArray,
        keys incomingKeys: MLXArray,
        values incomingValues: MLXArray,
        scale: Float,
        mask: MLXFast.ScaledDotProductAttentionMaskMode
    ) -> (output: MLXArray, keys: MLXArray, values: MLXArray) {
        let attended = attendRows(queries: queries, keys: incomingKeys, values: incomingValues, scale: scale, mask: mask, sinks: nil)
        PagedKVAttentionTrace.record(
            rowCaches: rowCaches, queries: queries, keys: incomingKeys, values: incomingValues, output: attended.output
        )
        return attended
    }

    private func attendRows(
        queries: MLXArray,
        keys incomingKeys: MLXArray,
        values incomingValues: MLXArray,
        scale: Float,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        sinks: MLXArray?
    ) -> (output: MLXArray, keys: MLXArray, values: MLXArray) {
        var updatedKeys = incomingKeys
        var updatedValues = incomingValues
        let output = attendRowsBody(
            queries: queries, keys: incomingKeys, values: incomingValues, scale: scale, mask: mask, sinks: sinks
        ) { updatedKeys = $0; updatedValues = $1 }
        return (output, updatedKeys, updatedValues)
    }

    private func attendRowsBody(
        queries: MLXArray,
        keys incomingKeys: MLXArray,
        values incomingValues: MLXArray,
        scale: Float,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        sinks: MLXArray?,
        updated: (MLXArray, MLXArray) -> Void
    ) -> MLXArray {
        let queryTokens = queries.dim(2)
        let packedRows = preparedMTPPackedRowMaps?.map { (queryOffset: $0.queryOffset, inputCount: $0.inputCount) }
        let offsetsBefore = preUpdateOffsets
        let window = presentationWindowTokens
        let windowed = rowCaches.contains { $0.attentionWindowTokens != nil }
        insideUpdateAndAttend = true
        #if MACPROVIDER_LAB_HARNESS && MACPROVIDER_SECTION_TIMING
        // Lab profiles only (#2469): the cache write as its own section, and
        // the SDPA route of this call's shape. Pass-throughs unless the
        // engine's lab timing is on (`MLX_LM_SECTION_TIMING=1`).
        let (keys, values) = LabSectionTimer.run("fa.cache_update", outputs: { [$0.0, $0.1] }) {
            update(keys: incomingKeys, values: incomingValues)
        }
        PagedKVLabSDPARouteTrace.record(queries: queries, keys: keys, values: values, mask: mask)
        #else
        let (keys, values) = update(keys: incomingKeys, values: incomingValues)
        #endif
        insideUpdateAndAttend = false
        updated(keys, values)
        if columnExactVerification, sinks == nil,
           let rowMaps = preparedMTPPackedRowMaps,
           let exact = attendVerificationColumnsAsDecode(
               queries: queries, keys: keys, values: values, scale: scale, rowMaps: rowMaps
           ) {
            return exact
        }
        func batched() -> MLXArray {
            MLXFast.scaledDotProductAttention(
                queries: queries, keys: keys, values: values, scale: scale, mask: mask, sinks: sinks
            )
        }
        // Each row's keys start at column 0 of the buffer: its whole history,
        // or for a sliding-window row its presented suffix.
        let extentOffsets = windowed && window != nil
            ? offsetsBefore.map { PagedKVCache.slidingWindowPresentationPrefix(priorTokens: $0, windowSize: window) }
            : offsetsBefore
        guard let extents = PagedKVRowAttention.extents(
            queryTokens: queryTokens,
            offsetsBefore: extentOffsets,
            packedRows: packedRows
        ) else {
            // No row is padded: the one call is each row's lone call, except
            // where MLX core reduces a lone row in another order
            // (`PagedKVRowAttention.loneCallReducesDifferently`).
            let unpaddedPlainMask = PagedKVBatchLayerCache.maskIsPlainCacheMask(mask)
            var loneCallHasArrayMask = false
            // Packed verification rows take their slice of the packed mask,
            // as the split path gives them.
            if case .array = mask, !unpaddedPlainMask || packedRows != nil { loneCallHasArrayMask = true }
            guard PagedKVRowAttention.loneCallReducesDifferently(
                rows: queries.dim(0),
                queryTokens: queryTokens,
                queryHeads: queries.dim(1),
                kvHeads: keys.dim(1),
                headDim: queries.dim(3),
                valueDim: values.dim(3),
                keyTokens: keys.dim(2),
                loneCallHasArrayMask: loneCallHasArrayMask
            ), !windowed,
                queries.dim(0) == rowCaches.count, keys.dim(0) == rowCaches.count
            else {
                return batched()
            }
            if packedRows != nil, !loneCallHasArrayMask {
                attendedOutsideCachePath = true
                return batched()
            }
            var loneMask = mask
            if case .array(let array) = mask {
                if unpaddedPlainMask, packedRows == nil {
                    // Padding and causality only, and no row is padded: the
                    // mask the lone call takes (none for one decode token).
                    loneMask = queryTokens > 1 ? .causal : .none
                } else if array.ndim != 4 || (array.dim(0) != 1 && array.dim(0) != rowCaches.count) {
                    attendedOutsideCachePath = true
                    return batched()
                }
            }
            return concatenated((0 ..< rowCaches.count).map { row in
                var rowMask = loneMask
                if case .array(let array) = loneMask, array.dim(0) != 1 {
                    rowMask = .array(array[row ..< row + 1, 0..., 0..., 0...])
                }
                return MLXFast.scaledDotProductAttention(
                    queries: queries[row ..< row + 1, 0..., 0..., 0...],
                    keys: keys[row ..< row + 1, 0..., 0..., 0...],
                    values: values[row ..< row + 1, 0..., 0..., 0...],
                    scale: scale,
                    mask: rowMask,
                    sinks: sinks
                )
            }, axis: 0)
        }
        func notIsolatable() -> MLXArray {
            attendedOutsideCachePath = true
            return batched()
        }
        let storageMatches = packedRows == nil
            ? deferredRowOffsets.map { live in
                // Deferred rows live in the buffer this update just wrote.
                zip(live, offsetsBefore).allSatisfy { $0 == $1 + queryTokens }
            } ?? rowCaches.enumerated().allSatisfy({
                $0.element.offset == offsetsBefore[$0.offset] + queryTokens
                    && $0.element.storedTokens == $0.element.offset
            })
            : mtpPackedForwardDidUpdate && rowCaches.enumerated().allSatisfy({
                $0.element.storedTokens == offsetsBefore[$0.offset] && $0.element.offset == offsetsBefore[$0.offset]
            })
        guard queries.dim(0) == rowCaches.count,
              keys.dim(0) == rowCaches.count,
              keys.dim(2) == extents.map(\.keyTokens).max(),
              storageMatches,
              // Sliding windows: one window for every row, one decode token.
              !windowed || (window != nil && packedRows == nil && queryTokens == 1)
        else {
            return notIsolatable()
        }
        // How each split row is masked.
        let plainMask = PagedKVBatchLayerCache.maskIsPlainCacheMask(mask)
        var suppliedArray: MLXArray?
        if case .array(let array) = mask {
            guard array.ndim == 4,
                  array.dim(0) == rowCaches.count || array.dim(0) == 1,
                  array.dim(2) == queryTokens,
                  array.dim(3) == keys.dim(2)
            else {
                return notIsolatable()
            }
            suppliedArray = array
        } else if packedRows != nil {
            return notIsolatable()
        } else if case .none = mask, queryTokens > 1 {
            // An unmasked prompt chunk over padded keys has no per-row equal.
            return notIsolatable()
        }
        let sliceSupplied = packedRows != nil || (suppliedArray != nil && !plainMask)
        // Rows the one padded call already gives their lone bits.
        let sharedRows = PagedKVVectorAttentionRoute.rowsMatchingPaddedCall(
            extents: extents,
            queryTokens: queryTokens,
            paddedKeyTokens: keys.dim(2),
            queryHeads: queries.dim(1),
            kvHeads: keys.dim(1),
            headDim: queries.dim(3),
            valueDim: values.dim(3),
            // Only a plain cache-built mask (decode, ragged prompt or packed
            // verification) is known to exclude every row's padding; under
            // any other mask every padded row splits and attends over its own
            // keys only.
            paddedCallHasArrayMask: suppliedArray != nil && plainMask,
            loneCallHasArrayMask: sliceSupplied
        )
        let shared = sharedRows.isEmpty ? nil : batched()
        if let shared, sharedRows.count == extents.count {
            // Every row's lone route is the padded call's: it is the result.
            return shared
        }
        return concatenated(extents.enumerated().map { row, extent in
            if let shared, sharedRows.contains(row) {
                return shared[row ..< row + 1, 0..., 0..., 0...]
            }
            let rowMask: MLXFast.ScaledDotProductAttentionMaskMode
            if sliceSupplied, let suppliedArray {
                let maskRow = suppliedArray.dim(0) == 1 ? 0 : row
                rowMask = .array(suppliedArray[maskRow ..< maskRow + 1, 0..., ..<extent.queryTokens, ..<extent.keyTokens])
            } else {
                rowMask = extent.queryTokens > 1 ? .causal : .none
            }
            let attended = MLXFast.scaledDotProductAttention(
                queries: queries[row ..< row + 1, 0..., ..<extent.queryTokens, 0...],
                keys: keys[row ..< row + 1, 0..., ..<extent.keyTokens, 0...],
                values: values[row ..< row + 1, 0..., ..<extent.keyTokens, 0...],
                scale: scale,
                mask: rowMask,
                sinks: sinks
            )
            let paddedColumns = queryTokens - extent.queryTokens
            guard paddedColumns > 0 else { return attended }
            // Padded verify columns attend nothing; one call returned zeros
            // for them too, and their outputs are discarded.
            return concatenated([
                attended,
                MLXArray.zeros([1, attended.dim(1), paddedColumns, attended.dim(3)], dtype: attended.dtype),
            ], axis: 2)
        }, axis: 0)
    }

    /// Column-exact native MTP verification (#2328): column `c` of a row at
    /// query offset `n` attends as the one-token decode step at position
    /// `n + c` does. One query, no mask, and the keys that step's `update`
    /// presents: the whole history `[..<n+c+1]`, or for a sliding window the
    /// last `window` keys in the row's ring order
    /// (`PagedKVCache.presentation`). Every other operator of the forward
    /// treats its rows independently, so the column's logits are the decode
    /// step's. Padded columns attend nothing. Nil when the update did not
    /// stage this verification (the caller keeps its own route).
    private func attendVerificationColumnsAsDecode(
        queries: MLXArray,
        keys: MLXArray,
        values: MLXArray,
        scale: Float,
        rowMaps: [MTPPackedVerificationRowMap]
    ) -> MLXArray? {
        guard mtpPackedForwardDidUpdate,
              rowMaps.count == rowCaches.count,
              queries.dim(0) == rowCaches.count,
              keys.dim(0) == rowCaches.count,
              zip(rowCaches, rowMaps).allSatisfy({ $0.offset == $1.queryOffset }),
              rowMaps.allSatisfy({ $0.queryOffset + $0.inputCount <= keys.dim(2) && $0.inputCount <= queries.dim(2) })
        else {
            return nil
        }
        let window = presentationWindowTokens
        let rows = rowMaps.enumerated().map { row, map -> MLXArray in
            let columns = (0 ..< queries.dim(2)).map { column -> MLXArray in
                guard column < map.inputCount else {
                    return MLXArray.zeros([1, queries.dim(1), 1, values.dim(3)], dtype: queries.dtype)
                }
                let end = map.queryOffset + column + 1
                var rowKeys = keys[row ..< row + 1, 0..., ..<end, 0...]
                var rowValues = values[row ..< row + 1, 0..., ..<end, 0...]
                if let window, window > 0 {
                    let keepPrior = PagedKVCache.slidingWindowPresentationPrefix(priorTokens: end - 1, windowSize: window)
                    let start = max(0, end - keepPrior - 1)
                    if start > 0 {
                        let shift = PagedKVCache.slidingRingShift(
                            postUpdateOffset: end, anchor: rowCaches[row].slidingRingAnchor, windowSize: window
                        )
                        rowKeys = PagedKVCache.ringOrdered(rowKeys[.ellipsis, start..., 0...], shift: shift)
                        rowValues = PagedKVCache.ringOrdered(rowValues[.ellipsis, start..., 0...], shift: shift)
                    }
                }
                return MLXFast.scaledDotProductAttention(
                    queries: queries[row ..< row + 1, 0..., column ..< column + 1, 0...],
                    keys: rowKeys,
                    values: rowValues,
                    scale: scale,
                    mask: .none
                )
            }
            return columns.count == 1 ? columns[0] : concatenated(columns, axis: 2)
        }
        return rows.count == 1 ? rows[0] : concatenated(rows, axis: 0)
    }

    private func updatePackedMTPVerification(
        keys incomingKeys: MLXArray,
        values incomingValues: MLXArray,
        rowMaps: [MTPPackedVerificationRowMap]
    ) -> (MLXArray, MLXArray) {
        guard rowMaps.count == rowCaches.count,
              incomingKeys.ndim == 4,
              incomingValues.ndim == 4,
              incomingKeys.dim(0) == rowCaches.count,
              incomingValues.dim(0) == rowCaches.count,
              incomingKeys.dim(2) == incomingValues.dim(2),
              incomingKeys.dim(2) >= (rowMaps.map(\.inputCount).max() ?? 0),
              zip(rowCaches, rowMaps).allSatisfy({ cache, map in
                  cache.offset == map.queryOffset && map.inputCount == map.proposalCount + 1
              })
        else {
            return (incomingKeys, incomingValues)
        }

        var stagedKeys: [MLXArray] = []
        var stagedValues: [MLXArray] = []
        var pendingResolutions: [PendingMTPResolution] = []
        stagedKeys.reserveCapacity(rowCaches.count)
        stagedValues.reserveCapacity(rowCaches.count)
        pendingResolutions.reserveCapacity(rowCaches.count)
        for (rowIndex, cache) in rowCaches.enumerated() {
            let map = rowMaps[rowIndex]
            let inputRange = 0 ..< map.inputCount
            let inputKeys = incomingKeys[rowIndex ..< rowIndex + 1, 0..., inputRange, 0...]
            let inputValues = incomingValues[rowIndex ..< rowIndex + 1, 0..., inputRange, 0...]
            let resolvedKeys: MLXArray
            let resolvedValues: MLXArray
            // #2475: write the verify columns past the row's stored tokens in
            // its own buffer instead of concatenating a full copy of its
            // history per layer; same values, same shape.
            if let staged = cache.stageUncommitted(keys: inputKeys, values: inputValues) {
                resolvedKeys = staged.0
                resolvedValues = staged.1
            } else if case let state = cache.state, state.count == 2 {
                resolvedKeys = concatenated([state[0], inputKeys], axis: 2)
                resolvedValues = concatenated([state[1], inputValues], axis: 2)
            } else if cache.storedTokens == 0 {
                resolvedKeys = inputKeys
                resolvedValues = inputValues
            } else {
                return (incomingKeys, incomingValues)
            }
            stagedKeys.append(resolvedKeys)
            stagedValues.append(resolvedValues)
            pendingResolutions.append(PendingMTPResolution(
                rowCache: cache,
                inputTokenCount: map.inputCount,
                proposalTokenCount: map.proposalCount,
                inputKeys: inputKeys,
                inputValues: inputValues,
                keepsRingAnchor: columnExactVerification
            ))
        }

        let mergedKeys = Self.concatenatePadded(stagedKeys, fallback: incomingKeys)
        let mergedValues = Self.concatenatePadded(stagedValues, fallback: incomingValues)
        keys = Self.prefix(mergedKeys, mergedKeys.dim(2))
        values = Self.prefix(mergedValues, mergedValues.dim(2))
        length = mergedKeys.dim(2)
        rowMutationCounts = nil
        batchedOffset = nil
        pendingMTPResolutionsByRow = pendingResolutions
        mtpPackedForwardDidUpdate = true
        return (mergedKeys, mergedValues)
    }

    /// Ragged one-token decode step on the batch buffer alone (#2256). The
    /// per-row paths cost several kernels per row per layer each step: each
    /// row cache appends, the buffer is written row by row, and a sliding
    /// window layer slices, ring-orders and re-concatenates every row's
    /// window. Here one scatter writes every row's token at its own length
    /// and, for a sliding window, one gather presents every row's window in
    /// the slot order its own row cache would (`PagedKVCache.presentation`),
    /// so attention sees the same tensor. The rows take their history back at
    /// the window end (`flushDeferredRows`), as lockstep rows do.
    ///
    /// Taken only for ragged rows whose buffer mirrors their history, that
    /// would all accept the token, and (sliding window) whose windows are
    /// full after it. Anything else flushes and returns nil, so the
    /// per-row paths keep handling it.
    private func updateDeferredRagged(keys incomingKeys: MLXArray, values incomingValues: MLXArray) -> (MLXArray, MLXArray)? {
        func decline() -> (MLXArray, MLXArray)? {
            flushDeferredRows()
            return nil
        }
        let window = presentationWindowTokens
        // Decode-session batches that attach rows (#2280) keep the rows' K/V
        // only in this buffer: `updateRaggedInPlace` writes the token once and
        // moves their lengths, while a deferred step would leave attached rows
        // behind their batch until a flush, and the flush would hand each row a
        // view of the buffer and detach it. That holds after an outside write
        // detached some rows too, so this checks the batch, not each row.
        guard !attachesRows,
              incomingKeys.dim(2) == 1,
              incomingValues.dim(2) == 1,
              rowCaches.count > 1,
              batchedOffset == nil,
              rowCaches.allSatisfy({ !$0.reconstructViaGather && $0.attentionWindowTokens == window })
        else {
            return decline()
        }
        let starts: [Int]
        if let deferredRowOffsets {
            starts = deferredRowOffsets
        } else {
            starts = rowCaches.map(\.storedTokens)
            guard Set(starts).count > 1,
                  rowCaches.allSatisfy({ $0.storedTokens > 0 && $0.storedTokens == $0.offset })
            else {
                return nil
            }
        }
        guard zip(rowCaches, starts).allSatisfy({ cache, start in start < (cache.maxSize ?? Int.max) }),
              window.map({ window in starts.allSatisfy { $0 >= window - 1 } }) ?? true
        else {
            return decline()
        }
        if deferredRowOffsets == nil,
           keys == nil || rowMutationCounts != rowCaches.map(\.mutationCount) || starts.max() != length {
            // The buffer no longer mirrors the rows (a sliding window layer
            // kept presented windows, or a row changed elsewhere): rebuild it
            // from the rows once.
            packFromRows()
        }
        guard let existingKeys = keys,
              let existingValues = values,
              deferredRowOffsets != nil || (rowMutationCounts == rowCaches.map(\.mutationCount) && starts.max() == length),
              Self.canWrite(incomingKeys, into: existingKeys),
              Self.canWrite(incomingValues, into: existingValues),
              let newKeys = Self.write(incomingKeys, into: existingKeys, rowStarts: starts, stored: length, maxTokens: maxSize, blockSizeTokens: blockSizeTokens),
              let newValues = Self.write(incomingValues, into: existingValues, rowStarts: starts, stored: length, maxTokens: maxSize, blockSizeTokens: blockSizeTokens)
        else {
            return decline()
        }
        let ends = starts.map { $0 + 1 }
        keys = newKeys
        values = newValues
        length = max(length, ends.max() ?? length)
        rowMutationCounts = nil
        deferredRowOffsets = ends
        #if DEBUG
        Self.deferredRaggedDecodeSteps &+= 1
        #endif
        guard let window, window > 0 else {
            return (Self.prefix(newKeys, length), Self.prefix(newValues, length))
        }
        // Row `r` presents keys `[end - window, end)` rotated right by its
        // ring shift: column `j` holds key `end - window + (j - shift) mod window`.
        var indices: [Int32] = []
        indices.reserveCapacity(rowCaches.count * window)
        for (rowIndex, cache) in rowCaches.enumerated() {
            let end = ends[rowIndex]
            let shift = PagedKVCache.slidingRingShift(
                postUpdateOffset: end,
                anchor: cache.slidingRingAnchor,
                windowSize: window
            )
            for column in 0 ..< window {
                indices.append(Int32(end - window + ((column - shift) % window + window) % window))
            }
        }
        let index = MLXArray(indices, [rowCaches.count, 1, window, 1])
        return (takeAlong(newKeys, index, axis: 2), takeAlong(newValues, index, axis: 2))
    }

    /// Ragged per-row step without re-padding the whole batch: each row's
    /// cache appends in place, and the same tokens are written into the batch
    /// buffer at that row's own stored length. Returns nil (caller takes the
    /// rebuild path) unless the buffer provably mirrors every row: rows
    /// unchanged since this batch last wrote them, matching dims and dtype,
    /// and every row accepting the update. The gather-parity path always
    /// rebuilds so the probe's gather output is what reaches attention.
    private func updateRaggedInPlace(keys incomingKeys: MLXArray, values incomingValues: MLXArray) -> (MLXArray, MLXArray)? {
        guard let existingKeys = keys,
              let existingValues = values,
              let expectedCounts = rowMutationCounts,
              rowCaches.allSatisfy({ !$0.reconstructViaGather }),
              rowCaches.map(\.mutationCount) == expectedCounts,
              existingKeys.ndim == 4,
              existingValues.ndim == 4,
              Self.canWrite(incomingKeys, into: existingKeys),
              Self.canWrite(incomingValues, into: existingValues),
              incomingKeys.dim(2) == incomingValues.dim(2)
        else {
            return nil
        }
        guard presentationWindowTokens == nil else { return nil }
        let starts = rowCaches.map(\.storedTokens)
        guard starts.max() == length else { return nil }
        let n = incomingKeys.dim(2)
        if rowsAttached {
            // The batch buffers are the rows' only K/V: write them, then move
            // each row's length as its own `update` would have.
            guard rowCaches.allSatisfy({ $0.canAppend(n) }),
                  let newKeys = Self.write(incomingKeys, into: existingKeys, rowStarts: starts, stored: length, maxTokens: maxSize, blockSizeTokens: blockSizeTokens),
                  let newValues = Self.write(incomingValues, into: existingValues, rowStarts: starts, stored: length, maxTokens: maxSize, blockSizeTokens: blockSizeTokens)
            else {
                return nil
            }
            keys = newKeys
            values = newValues
            rowCaches.forEach { $0.advanceInBatch(n) }
            length = (starts.map { $0 + n }.max()) ?? length
            rowMutationCounts = rowCaches.map(\.mutationCount)
            return (Self.prefix(newKeys, length), Self.prefix(newValues, length))
        }
        for (rowIndex, cache) in rowCaches.enumerated() {
            let before = cache.mutationCount
            _ = cache.update(
                keys: incomingKeys[rowIndex ..< rowIndex + 1, 0..., 0..., 0...],
                values: incomingValues[rowIndex ..< rowIndex + 1, 0..., 0..., 0...]
            )
            guard cache.mutationCount != before, cache.storedTokens == starts[rowIndex] + n else {
                // A row rejected the update (capacity/overflow guard). Its
                // store is unchanged, but earlier rows already appended, so
                // drop the buffer and return what the rebuild path would.
                return rebuildAfterPartialRaggedUpdate(
                    failedRow: rowIndex,
                    keys: incomingKeys,
                    values: incomingValues
                )
            }
        }
        let newLength = (starts.map { $0 + n }.max()) ?? length
        guard let newKeys = Self.write(incomingKeys, into: existingKeys, rowStarts: starts, stored: length, maxTokens: maxSize, blockSizeTokens: blockSizeTokens),
              let newValues = Self.write(incomingValues, into: existingValues, rowStarts: starts, stored: length, maxTokens: maxSize, blockSizeTokens: blockSizeTokens)
        else {
            // Unreachable: `canWrite` was checked above for both.
            return rebuildAfterPartialRaggedUpdate(failedRow: rowCaches.count, keys: incomingKeys, values: incomingValues)
        }
        keys = newKeys
        values = newValues
        length = newLength
        rowMutationCounts = rowCaches.map(\.mutationCount)
        return (Self.prefix(newKeys, newLength), Self.prefix(newValues, newLength))
    }

    /// Finishes a ragged step that a row rejected partway: rows before
    /// `failedRow` already appended, the failed row returned its input
    /// unchanged, later rows still get their update. The result matches the
    /// per-row rebuild path exactly.
    private func rebuildAfterPartialRaggedUpdate(
        failedRow: Int,
        keys incomingKeys: MLXArray,
        values incomingValues: MLXArray
    ) -> (MLXArray, MLXArray) {
        var updatedKeys: [MLXArray] = []
        var updatedValues: [MLXArray] = []
        for (rowIndex, cache) in rowCaches.enumerated() {
            let keySlice = incomingKeys[rowIndex ..< rowIndex + 1, 0..., 0..., 0...]
            let valueSlice = incomingValues[rowIndex ..< rowIndex + 1, 0..., 0..., 0...]
            if rowIndex < failedRow {
                // Already appended; its state is what its `update` returned.
                let state = cache.state
                updatedKeys.append(state.count == 2 ? state[0] : keySlice)
                updatedValues.append(state.count == 2 ? state[1] : valueSlice)
            } else if rowIndex == failedRow {
                updatedKeys.append(keySlice)
                updatedValues.append(valueSlice)
            } else {
                let updated = cache.update(keys: keySlice, values: valueSlice)
                updatedKeys.append(updated.0)
                updatedValues.append(updated.1)
            }
        }
        let mergedKeys = Self.concatenatePadded(updatedKeys, fallback: incomingKeys)
        let mergedValues = Self.concatenatePadded(updatedValues, fallback: incomingValues)
        length = mergedKeys.dim(2)
        keys = Self.prefix(mergedKeys, length)
        values = Self.prefix(mergedValues, length)
        rowMutationCounts = nil
        return (mergedKeys, mergedValues)
    }

    var state: [MLXArray] {
        get { innerState() }
        set {
            guard newValue.count == 2 else { return }
            flushDeferredRows()
            length = newValue[0].dim(2)
            keys = Self.prefix(newValue[0], length)
            values = Self.prefix(newValue[1], newValue[1].dim(2))
            rowMutationCounts = nil
            batchedOffset = newValue[0].dim(2)
        }
    }

    var metaState: [String] {
        get { ["macprovider_paged_kv_batch_v1"] }
        set { _ = newValue }
    }

    var isTrimmable: Bool {
        rowCaches.allSatisfy(\.isTrimmable)
    }

    @discardableResult
    func trim(_ n: Int) -> Int {
        flushDeferredRows()
        let trimmed = rowCaches.map { $0.trim(n) }.min() ?? 0
        packFromRows()
        return trimmed
    }

    func makeMask(
        n: Int,
        windowSize: Int?,
        returnArray: Bool
    ) -> MLXFast.ScaledDotProductAttentionMaskMode {
        let (mask, plain) = buildMask(n: n, windowSize: windowSize)
        if plain, case .array(let array) = mask {
            Self.plainMasks.lock.lock()
            Self.plainMasks.table.add(array)
            Self.plainMasks.lock.unlock()
        }
        return mask
    }

    /// Array masks this cache type built that only mask padding and keep
    /// causality (no sliding-window restriction), held weakly: the model
    /// passes the full-attention cache's mask to every attention layer of the
    /// forward. Under such a mask a split row's lone mask is equivalent.
    private static let plainMasks = (lock: NSLock(), table: NSHashTable<MLXArray>.weakObjects())

    fileprivate static func maskIsPlainCacheMask(_ mask: MLXFast.ScaledDotProductAttentionMaskMode) -> Bool {
        guard case .array(let array) = mask else { return false }
        plainMasks.lock.lock()
        defer { plainMasks.lock.unlock() }
        return plainMasks.table.contains(array)
    }

    /// The forward's mask, and whether it is plain (see `plainMasks`).
    private func buildMask(n: Int, windowSize: Int?) -> (MLXFast.ScaledDotProductAttentionMaskMode, Bool) {
        if let rowMaps = preparedMTPPackedRowMaps {
            return (.array(Self.makePackedMTPMask(n: n, rowMaps: rowMaps, windowSize: windowSize)), windowSize == nil)
        }
        // `makeMask` runs at the start of the forward, before any layer calls
        // `update`, so these are PRE-update per-row token counts.
        let preUpdateOffsets = self.preUpdateOffsets
        // Equal-length rows have no cross-row padding post-update, so a single query
        // token correctly attends every key (including itself) with no mask — unless
        // a sliding window excludes older keys from that shared history.
        // Prefer the row cache presentation window so mask width matches the
        // K/V suffix returned from update().
        let effectiveWindow = presentationWindowTokens ?? windowSize
        let presentedOffsets = preUpdateOffsets.map {
            PagedKVCache.slidingWindowPresentationPrefix(priorTokens: $0, windowSize: effectiveWindow)
        }
        let presentedPostUpdateLengths = presentedOffsets.map { offset -> Int in
            let (postUpdate, overflow) = offset.addingReportingOverflow(n)
            return overflow ? Int.max : postUpdate
        }
        let needsWindow = effectiveWindow.map { window in presentedPostUpdateLengths.contains { $0 > window } } ?? false
        if n == 1, Set(presentedOffsets).count <= 1, !needsWindow { return (.none, true) }
        // Ragged shared prefill: every row adds the same `n` tokens from its own
        // offset, so query column q of row b sits at `offset_b + q`. The single
        // shared causal offset below cannot express that; build the per-row
        // causal mask instead. The backend only runs this shape for caches
        // without a presentation window (`supportsRaggedPrefillOffsets`), so key
        // column j is absolute position j.
        if n > 1, rowCaches.count > 1, Set(preUpdateOffsets).count > 1 {
            return (.array(PagedKVRaggedPrefillMask.make(
                queryTokens: n,
                rowOffsets: preUpdateOffsets,
                windowSize: windowSize
            )), windowSize == nil)
        }
        // `createCausalMask` masks key position j unless `j < lengths[b]`. `lengths[b]`
        // must therefore be the count of VALID keys row b holds AFTER this forward's
        // update (`offset_b + n`), so each row's own current token(s) stay attendable
        // and only genuine cross-row padding is masked. Passing the pre-update offsets
        // here masked each row's own current token whenever rows differed in length —
        // the SPEC-038 FR-CB6 / SPEC-039 batched-decode correctness bug the MoE
        // input-isolation probe catches. `offset` stays the pre-update max: it only
        // sets the query's absolute position for the causal check, which the per-row
        // `lengths` gate then restricts correctly.
        // Plain when no window applies, or for one decode token whose
        // presented suffix already lies inside the window.
        return (.array(createCausalMask(
            n: n,
            offset: presentedOffsets.max() ?? offset,
            windowSize: effectiveWindow,
            lengths: MLXArray(presentedPostUpdateLengths.map(Int32.init))
        )), effectiveWindow == nil || (n == 1 && !needsWindow))
    }

    func prepare(lengths: [Int]?) {
        preparedLengths = lengths
    }

    func prepare(lengths: MLXArray?) {
        preparedLengths = lengths?.asArray(Int.self)
    }

    func prepareMTPPackedVerification(rowMaps: [MTPPackedVerificationRowMap]) throws {
        flushDeferredRows()
        guard rowMaps.count == rowCaches.count else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_cache_row_count_mismatch")
        }
        var seen = Set<Int>()
        for map in rowMaps {
            guard map.rowIndex >= 0,
                  seen.insert(map.rowIndex).inserted,
                  map.queryOffset >= 0,
                  map.inputCount > 0,
                  map.proposalCount >= 0,
                  map.inputCount == map.proposalCount + 1
            else {
                throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_cache_invalid_row_map")
            }
        }
        guard zip(rowCaches, rowMaps).allSatisfy({ cache, map in
            cache.offset == map.queryOffset
        }) else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_cache_offset_mismatch")
        }
        preparedMTPPackedRowMaps = rowMaps
        pendingMTPResolutionsByRow = nil
        mtpPackedForwardDidUpdate = false
    }

    func finalize() {
        preparedLengths = nil
        if preparedMTPPackedRowMaps != nil {
            preparedMTPPackedRowMaps = nil
            mtpPackedForwardDidUpdate = false
            packFromRows()
        }
    }

    fileprivate func pendingMTPResolutions() throws -> [PendingMTPResolution] {
        guard let pendingMTPResolutionsByRow,
              pendingMTPResolutionsByRow.count == rowCaches.count
        else {
            throw ContinuousBatchSchedulerError.unsupported("native_mtp_packed_cache_missing_staged_state")
        }
        return pendingMTPResolutionsByRow
    }

    func copy() -> any KVCache {
        flushDeferredRows()
        return PagedKVBatchLayerCache(
            rowCaches: rowCaches.map { $0.concreteCopy() }, rowAttention: attendsRowsThroughModel)
    }

    fileprivate var preUpdateOffsets: [Int] {
        if let preparedMTPPackedRowMaps {
            return preparedMTPPackedRowMaps.map(\.queryOffset)
        }
        if let batchedOffset {
            return Array(repeating: batchedOffset, count: rowCaches.count)
        }
        if let deferredRowOffsets {
            return deferredRowOffsets
        }
        return rowCaches.map(\.offset)
    }

    private static func makePackedMTPMask(
        n: Int,
        rowMaps: [MTPPackedVerificationRowMap],
        windowSize: Int?
    ) -> MLXArray {
        let totalKeys = rowMaps.map { $0.queryOffset + $0.inputCount }.max() ?? n
        var maskValues: [Int32] = []
        maskValues.reserveCapacity(rowMaps.count * n * totalKeys)
        for map in rowMaps {
            for queryColumn in 0 ..< n {
                let validQuery = queryColumn < map.inputCount
                let queryPosition = map.queryOffset + queryColumn
                for keyPosition in 0 ..< totalKeys {
                    let validKey = keyPosition < map.queryOffset + map.inputCount
                    let causal = keyPosition <= queryPosition
                    let inWindow = windowSize.map { queryPosition < keyPosition + $0 } ?? true
                    maskValues.append(validQuery && validKey && causal && inWindow ? 1 : 0)
                }
            }
        }
        return MLXArray(maskValues, [rowMaps.count, 1, n, totalKeys]) .!= MLXArray(Int32(0))
    }

    private var allowsLockstepConcat: Bool {
        rowCaches.allSatisfy { !$0.reconstructViaGather }
            && Set(preUpdateOffsets).count <= 1
    }

    private var presentationWindowTokens: Int? {
        let values = rowCaches.map(\.attentionWindowTokens)
        guard values.allSatisfy({ $0 != nil }) else { return nil }
        let windows = Set(values.compactMap { $0 })
        return windows.count == 1 ? windows.first : nil
    }

    private func presentation(
        keys: MLXArray,
        values: MLXArray,
        priorTokens: Int,
        incomingTokens: Int
    ) -> (MLXArray, MLXArray) {
        guard let window = presentationWindowTokens, window > 0 else {
            return (keys, values)
        }
        let keepPrior = PagedKVCache.slidingWindowPresentationPrefix(
            priorTokens: priorTokens,
            windowSize: window
        )
        let end = priorTokens + incomingTokens
        let start = max(0, end - keepPrior - incomingTokens)
        guard start > 0 else { return (keys, values) }
        let windowKeys = keys[.ellipsis, start..., 0...]
        let windowValues = values[.ellipsis, start..., 0...]
        guard incomingTokens == 1 else { return (windowKeys, windowValues) }
        // Lockstep rows share `end` but not their last prefill chunk, so each
        // row takes the ring layout its own serial cache would hold.
        let shifts = rowCaches.map {
            PagedKVCache.slidingRingShift(postUpdateOffset: end, anchor: $0.slidingRingAnchor, windowSize: window)
        }
        if Set(shifts).count == 1 {
            return (
                PagedKVCache.ringOrdered(windowKeys, shift: shifts[0]),
                PagedKVCache.ringOrdered(windowValues, shift: shifts[0])
            )
        }
        func perRow(_ array: MLXArray) -> MLXArray {
            concatenated(shifts.enumerated().map { row, shift in
                PagedKVCache.ringOrdered(array[row ..< row + 1, 0..., 0..., 0...], shift: shift)
            }, axis: 0)
        }
        return (perRow(windowKeys), perRow(windowValues))
    }

    private func packFromRows() {
        // Callers that need deferred rows' tokens flush first; this rebuilds
        // from the rows as they are.
        deferredRowOffsets = nil
        let keyArrays = rowCaches.compactMap { cache -> MLXArray? in
            let state = cache.state
            return state.count == 2 ? state[0] : nil
        }
        let valueArrays = rowCaches.compactMap { cache -> MLXArray? in
            let state = cache.state
            return state.count == 2 ? state[1] : nil
        }
        guard keyArrays.count == rowCaches.count,
              valueArrays.count == rowCaches.count,
              let firstKey = keyArrays.first,
              let firstValue = valueArrays.first
        else {
            keys = nil
            values = nil
            length = 0
            rowMutationCounts = nil
            batchedOffset = nil
            return
        }
        // Pack with room for the next decode tokens, so the first step after
        // a rebuild writes in place instead of copying the whole batch again
        // to grow it. Only `[..<length]` is ever presented.
        let longest = keyArrays.map { $0.dim(2) }.max() ?? 0
        let capacity = PagedKVBlockLayout.amortizedGrownCapacity(
            needed: longest + 1,
            maxTokens: max(longest, maxSize ?? Int.max),
            blockSizeTokens: blockSizeTokens
        )
        keys = Self.concatenatePadded(keyArrays, fallback: firstKey, paddedTo: capacity)
        values = Self.concatenatePadded(valueArrays, fallback: firstValue, paddedTo: capacity)
        length = longest
        rowMutationCounts = rowCaches.map(\.mutationCount)
        // `batchedOffset` asserts every row is at the same length (the
        // lockstep invariant). Setting it to the minimum for ragged rows made
        // the first step of every rebuilt batch treat all rows as that length:
        // `makeMask` returned no mask (shorter rows attended padding) and
        // `ropeOffset` gave longer rows the wrong positions. Studio: ragged
        // concurrent greedy rows diverged from serial or emitted EOS first.
        let offsets = rowCaches.map(\.offset)
        batchedOffset = Set(offsets).count == 1 ? offsets.first : nil
        // Rows whose stored K/V the packed buffers now hold in full drop
        // their own copy (a row with `storedTokens < offset` keeps it).
        // `concatenatePadded` falls back to one row's array when rows differ
        // in shape or dtype; those rows keep their own K/V.
        if attachesRows,
           keys?.dim(0) == rowCaches.count,
           values?.dim(0) == rowCaches.count,
           rowCaches.allSatisfy({ $0.storedTokens == $0.offset }) {
            for (rowIndex, cache) in rowCaches.enumerated() {
                cache.attachToBatch(storage, row: rowIndex)
            }
        }
    }

    /// Always a new slice; see `PagedKVCache.prefix` (in-place slice writes).
    /// Every array this cache adopts or hands out goes through it, so only
    /// objects this cache created are ever written in place.
    private static func prefix(_ buffer: MLXArray, _ tokens: Int) -> MLXArray {
        buffer[.ellipsis, ..<tokens, 0...]
    }

    /// In-place writes need identical batch/head/dim sizes and dtype; slice
    /// assignment would otherwise broadcast or cast where concatenation
    /// promoted, changing what reaches attention.
    private static func canWrite(_ incoming: MLXArray, into buffer: MLXArray) -> Bool {
        incoming.ndim == 4
            && buffer.ndim == 4
            && buffer.dim(0) == incoming.dim(0)
            && buffer.dim(1) == incoming.dim(1)
            && buffer.dim(3) == incoming.dim(3)
            && buffer.dtype == incoming.dtype
    }

    /// Writes `incoming` into the batch buffer in place, growing it by whole
    /// growth steps like `KVCacheSimple` when full. `rowStarts == nil` writes every row at
    /// `stored` (lockstep); otherwise row `r` lands at `rowStarts[r]`. New
    /// capacity is zero-filled, so rows stay zero past their own length.
    /// Returns nil when `canWrite` fails.
    private static func write(
        _ incoming: MLXArray,
        into buffer: MLXArray,
        rowStarts: [Int]?,
        stored: Int,
        maxTokens: Int?,
        blockSizeTokens: Int
    ) -> MLXArray? {
        guard canWrite(incoming, into: buffer) else { return nil }
        let n = incoming.dim(2)
        let needed = (rowStarts?.max() ?? stored) + n
        var target = buffer
        if buffer.dim(2) < needed {
            let capacity = PagedKVBlockLayout.amortizedGrownCapacity(
                needed: needed,
                maxTokens: maxTokens ?? Int.max,
                blockSizeTokens: blockSizeTokens
            )
            let extra = MLXArray.zeros(
                [buffer.dim(0), buffer.dim(1), capacity - stored, buffer.dim(3)],
                dtype: buffer.dtype
            )
            target = concatenated([prefix(buffer, stored), extra], axis: 2)
        }
        guard n > 0 else { return target }
        if let rowStarts, n == 1, rowStarts.count > 1 {
            // One token per row: a single scatter instead of one slice
            // write per row. Pure data movement, so the buffer is the same.
            let index = MLXArray(rowStarts.map(Int32.init), [rowStarts.count, 1, 1, 1])
            return putAlong(target, index, values: incoming, axis: 2)
        }
        if let rowStarts {
            for (rowIndex, start) in rowStarts.enumerated() {
                target[rowIndex ..< rowIndex + 1, 0..., start ..< start + n, 0...] =
                    incoming[rowIndex ..< rowIndex + 1, 0..., 0..., 0...]
            }
        } else {
            target[.ellipsis, stored ..< stored + n, 0...] = incoming
        }
        return target
    }

    /// Rows stacked on the batch axis, each zero-padded on the sequence axis
    /// to the longest row, or to `paddedTo` when that is longer.
    private static func concatenatePadded(_ arrays: [MLXArray], fallback: MLXArray, paddedTo: Int = 0) -> MLXArray {
        guard let first = arrays.first,
              arrays.allSatisfy({
                  $0.ndim == 4
                      && $0.dim(0) == first.dim(0)
                      && $0.dim(1) == first.dim(1)
                      && $0.dim(3) == first.dim(3)
                      && $0.dtype == first.dtype
              })
        else {
            return fallback
        }
        let maxSequenceLength = max(arrays.map { $0.dim(2) }.max() ?? 0, paddedTo)
        let padded = arrays.map { array -> MLXArray in
            let padTokens = maxSequenceLength - array.dim(2)
            guard padTokens > 0 else { return array }
            let pad = MLXArray.zeros([array.dim(0), array.dim(1), padTokens, array.dim(3)], dtype: array.dtype)
            return concatenated([array, pad], axis: 2)
        }
        return concatenated(padded, axis: 0)
    }
}

/// Inkling 2 (#2505, `KVCacheRowAttentionProtocol`): each row writes its new
/// K/V to its own paged cache and the model attends that row alone over what
/// the row cache returns (the sliding ring in `RotatingKVCache`'s slot order,
/// with its rotation), so every row's attention is its one-row attention.
/// Projections, MoE and the convolution tails stay batched.
extension PagedKVBatchLayerCache: KVCacheRowAttentionProtocol {
    var rowOffsets: [Int] { preUpdateOffsets }

    func updateAndAttendRows(
        keys incomingKeys: MLXArray, values incomingValues: MLXArray,
        attend: (_ row: Int, _ view: KVCacheRowAttentionView) -> MLXArray
    ) -> MLXArray {
        guard attendsRowsThroughModel,
              preparedMTPPackedRowMaps == nil,
              incomingKeys.ndim == 4,
              incomingValues.ndim == 4,
              incomingKeys.dim(0) == rowCaches.count,
              incomingValues.dim(0) == rowCaches.count,
              incomingKeys.dim(2) == incomingValues.dim(2)
        else {
            // Not a row-attention batch, or a shape this path does not
            // cover: fail the forward rather than attend across rows.
            attendedOutsideCachePath = true
            let (keys, values) = update(keys: incomingKeys, values: incomingValues)
            return attend(0, KVCacheRowAttentionView(keys: keys, values: values, ringRotation: 0))
        }
        let outputs = rowCaches.enumerated().map { row, cache -> MLXArray in
            let slice = row ..< row + 1
            let (keys, values) = cache.update(
                keys: incomingKeys[slice, 0..., 0..., 0...],
                values: incomingValues[slice, 0..., 0..., 0...]
            )
            return attend(row, KVCacheRowAttentionView(
                keys: keys, values: values, ringRotation: cache.presentedRingRotation
            ))
        }
        return concatenated(outputs, axis: 0)
    }
}
