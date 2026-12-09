import Foundation
import CryptoKit

public enum PagedKVDType: String, Sendable, Equatable, Codable {
    /// IEEE float16. The original SPEC-039 unquantized KV tag.
    case fp16
    /// bfloat16. Same 16-bit unquantized path; mlx-swift models emit this
    /// after the compile/bf16 upgrade. Distinct from quantized `kv_bits`.
    case bf16

    public var byteWidth: Int {
        switch self {
        case .fp16, .bf16: return 2
        }
    }
}

public struct PagedKVDescriptor: Equatable, Sendable, Codable {
    public var blockSizeTokens: Int
    public var maxPhysicalBlocks: Int
    public var modelID: String
    public var modelSHA256: String
    public var tokenizerSHA256: String?
    public var chatTemplateSHA256: String?
    public var supportedModelFamilies: [String]
    public var allowedCacheClasses: [String]
    public var kvDType: PagedKVDType
    public var supportsMoEDispatch: Bool
    public var hardwareClass: String?
    public var metallibSHA256: String
    public var kernelIdentifier: String
    public var parityLabel: String
    public var poolEpoch: Int

    public init(
        blockSizeTokens: Int,
        maxPhysicalBlocks: Int,
        modelID: String,
        modelSHA256: String,
        tokenizerSHA256: String? = nil,
        chatTemplateSHA256: String? = nil,
        supportedModelFamilies: [String],
        allowedCacheClasses: [String] = PagedKVAttachGate.allowedCacheClasses,
        kvDType: PagedKVDType = .fp16,
        supportsMoEDispatch: Bool,
        hardwareClass: String? = nil,
        metallibSHA256: String,
        kernelIdentifier: String,
        parityLabel: String,
        poolEpoch: Int = 1
    ) {
        self.blockSizeTokens = blockSizeTokens
        self.maxPhysicalBlocks = maxPhysicalBlocks
        self.modelID = modelID
        self.modelSHA256 = modelSHA256
        self.tokenizerSHA256 = tokenizerSHA256
        self.chatTemplateSHA256 = chatTemplateSHA256
        self.supportedModelFamilies = supportedModelFamilies
        self.allowedCacheClasses = allowedCacheClasses
        self.kvDType = kvDType
        self.supportsMoEDispatch = supportsMoEDispatch
        self.hardwareClass = hardwareClass
        self.metallibSHA256 = metallibSHA256
        self.kernelIdentifier = kernelIdentifier
        self.parityLabel = parityLabel
        self.poolEpoch = poolEpoch
    }

    public func admits(
        modelID: String,
        modelSHA256: String,
        tokenizerSHA256: String?,
        chatTemplateSHA256: String?,
        cacheClass: String,
        kvDType: PagedKVDType,
        requiresMoE: Bool,
        hardwareClass: String,
        metallibSHA256: String,
        kernelIdentifier: String,
        parityLabel: String,
        poolEpoch: Int
    ) -> Bool {
        guard let descriptorHardwareClass = self.hardwareClass,
              !descriptorHardwareClass.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !hardwareClass.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !self.metallibSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !metallibSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !self.kernelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !kernelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !self.parityLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !parityLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              self.poolEpoch > 0,
              poolEpoch > 0
        else {
            return false
        }

        return self.modelID == modelID
            && self.modelSHA256 == modelSHA256
            && self.tokenizerSHA256 == tokenizerSHA256
            && self.chatTemplateSHA256 == chatTemplateSHA256
            && allowedCacheClasses.contains(cacheClass)
            && self.kvDType == kvDType
            && (!requiresMoE || supportsMoEDispatch)
            && descriptorHardwareClass == hardwareClass
            && self.metallibSHA256 == metallibSHA256
            && self.kernelIdentifier == kernelIdentifier
            && self.parityLabel == parityLabel
            && self.poolEpoch == poolEpoch
    }

    func admits(modelFamily: String, cacheClass: String, kvDType: PagedKVDType, requiresMoE: Bool) -> Bool {
        supportedModelFamilies.contains(modelFamily)
            && allowedCacheClasses.contains(cacheClass)
            && self.kvDType == kvDType
            && (!requiresMoE || supportsMoEDispatch)
    }
}

public struct PagedKVHardwareSizingProof: Equatable, Sendable, Codable {
    public let modelID: String
    public let modelSHA256: String
    public let tokenizerSHA256: String?
    public let chatTemplateSHA256: String?
    public let modelFamily: String
    public let hardwareClass: String
    public let metallibSHA256: String
    public let kernelIdentifier: String
    public let blockSizeTokens: Int
    public let maxPhysicalBlocks: Int
    public let maxResidentTokens: Int
    public let poolEpoch: Int
    public let parityLabel: String

    public init(
        modelID: String,
        modelSHA256: String,
        tokenizerSHA256: String?,
        chatTemplateSHA256: String?,
        modelFamily: String,
        hardwareClass: String,
        metallibSHA256: String,
        kernelIdentifier: String,
        blockSizeTokens: Int,
        maxPhysicalBlocks: Int,
        maxResidentTokens: Int,
        poolEpoch: Int = 1,
        parityLabel: String
    ) {
        self.modelID = modelID
        self.modelSHA256 = modelSHA256
        self.tokenizerSHA256 = tokenizerSHA256
        self.chatTemplateSHA256 = chatTemplateSHA256
        self.modelFamily = modelFamily
        self.hardwareClass = hardwareClass
        self.metallibSHA256 = metallibSHA256
        self.kernelIdentifier = kernelIdentifier
        self.blockSizeTokens = blockSizeTokens
        self.maxPhysicalBlocks = maxPhysicalBlocks
        self.maxResidentTokens = maxResidentTokens
        self.poolEpoch = poolEpoch
        self.parityLabel = parityLabel
    }

    public func covers(
        config: PagedKVConfig,
        modelID: String,
        modelSHA256: String,
        tokenizerSHA256: String?,
        chatTemplateSHA256: String?,
        modelFamily: String,
        observedHardwareClass: String,
        observedMetallibSHA256: String,
        observedKernelIdentifier: String,
        observedParityLabel: String,
        poolEpoch: Int
    ) -> Bool {
        guard !hardwareClass.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !observedHardwareClass.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !metallibSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !observedMetallibSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !kernelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !observedKernelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !parityLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !observedParityLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              self.poolEpoch > 0,
              poolEpoch > 0
        else {
            return false
        }

        return self.modelID == modelID
            && self.modelSHA256 == modelSHA256
            && self.tokenizerSHA256 == tokenizerSHA256
            && self.chatTemplateSHA256 == chatTemplateSHA256
            && self.modelFamily == modelFamily
            && self.hardwareClass == observedHardwareClass
            && self.metallibSHA256 == observedMetallibSHA256
            && self.kernelIdentifier == observedKernelIdentifier
            && self.parityLabel == observedParityLabel
            && blockSizeTokens == config.blockSizeTokens
            && maxPhysicalBlocks >= config.maxPhysicalBlocks
            && maxResidentTokens >= config.maxResidentTokens
            && self.poolEpoch == poolEpoch
    }
}

public enum PagedKVObservedRuntimeIdentitySource: String, Equatable, Sendable, Codable {
    case runtimeMeasurement
    case advertisedDescriptor
    case selfAsserted
}

public struct PagedKVObservedRuntimeIdentity: Equatable, Sendable, Codable {
    public let hardwareClass: String
    public let metallibSHA256: String
    public let kernelIdentifier: String
    public let parityLabel: String
    public let moeDispatchProven: Bool
    public let poolEpoch: Int
    public let source: PagedKVObservedRuntimeIdentitySource

    public init(
        hardwareClass: String,
        metallibSHA256: String,
        kernelIdentifier: String,
        parityLabel: String,
        moeDispatchProven: Bool,
        poolEpoch: Int,
        source: PagedKVObservedRuntimeIdentitySource
    ) {
        self.hardwareClass = hardwareClass
        self.metallibSHA256 = metallibSHA256
        self.kernelIdentifier = kernelIdentifier
        self.parityLabel = parityLabel
        self.moeDispatchProven = moeDispatchProven
        self.poolEpoch = poolEpoch
        self.source = source
    }

    public var isCompleteRuntimeMeasurement: Bool {
        source == .runtimeMeasurement
            && !hardwareClass.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !metallibSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !kernelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !parityLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && poolEpoch > 0
    }
}

public struct PagedKVGates: Equatable, Sendable {
    public let identityAvailable: Bool
    public let observedHardwareClass: String?
    public let metallibAvailable: Bool
    public let kernelRegistered: Bool
    public let parityEstablished: Bool
    public let hardwareSizingProof: PagedKVHardwareSizingProof?
    public let observedMetallibSHA256: String?
    public let observedKernelIdentifier: String?
    public let observedParityLabel: String?
    public let moeDispatchProven: Bool
    public let engineBridgeAvailable: Bool
    public let observedRuntimeIdentity: PagedKVObservedRuntimeIdentity?

    public init(
        identityAvailable: Bool,
        observedHardwareClass: String? = nil,
        metallibAvailable: Bool,
        kernelRegistered: Bool,
        parityEstablished: Bool,
        hardwareSizingProof: PagedKVHardwareSizingProof? = nil,
        observedMetallibSHA256: String? = nil,
        observedKernelIdentifier: String? = nil,
        observedParityLabel: String? = nil,
        moeDispatchProven: Bool = false,
        engineBridgeAvailable: Bool = false,
        observedRuntimeIdentity: PagedKVObservedRuntimeIdentity? = nil
    ) {
        self.identityAvailable = identityAvailable
        self.observedHardwareClass = observedHardwareClass
        self.metallibAvailable = metallibAvailable
        self.kernelRegistered = kernelRegistered
        self.parityEstablished = parityEstablished
        self.hardwareSizingProof = hardwareSizingProof
        self.observedMetallibSHA256 = observedMetallibSHA256
        self.observedKernelIdentifier = observedKernelIdentifier
        self.observedParityLabel = observedParityLabel
        self.moeDispatchProven = moeDispatchProven
        self.engineBridgeAvailable = engineBridgeAvailable
        self.observedRuntimeIdentity = observedRuntimeIdentity
    }

    public static let closed = PagedKVGates(
        identityAvailable: false,
        observedHardwareClass: nil,
        metallibAvailable: false,
        kernelRegistered: false,
        parityEstablished: false,
        hardwareSizingProof: nil,
        observedMetallibSHA256: nil,
        observedKernelIdentifier: nil,
        observedParityLabel: nil,
        moeDispatchProven: false,
        engineBridgeAvailable: false,
        observedRuntimeIdentity: nil
    )

    public static func runtimeClosed(identityAvailable: Bool, observedHardwareClass: String? = nil) -> PagedKVGates {
        PagedKVGates(
            identityAvailable: identityAvailable,
            observedHardwareClass: observedHardwareClass,
            metallibAvailable: false,
            kernelRegistered: false,
            parityEstablished: false,
            hardwareSizingProof: nil,
            observedMetallibSHA256: nil,
            observedKernelIdentifier: nil,
            observedParityLabel: nil,
            moeDispatchProven: false,
            engineBridgeAvailable: false,
            observedRuntimeIdentity: nil
        )
    }
}

public enum PagedKVAttachDecision: Equatable, Sendable {
    case disabled
    case attached(PagedKVDescriptor)
    case fallback(PagedKVFallbackReason)
    case rejected(PagedKVFallbackReason)

    public var descriptor: PagedKVDescriptor? {
        if case .attached(let descriptor) = self { return descriptor }
        return nil
    }

    public var reason: PagedKVFallbackReason? {
        switch self {
        case .fallback(let reason), .rejected(let reason):
            return reason
        case .disabled, .attached:
            return nil
        }
    }
}

public enum PagedKVAttachGate {
    public static let allowedCacheClasses = ["KVCacheSimple"]
    public static let deepseekV4RowPoolBridgeIdentifier = "deepseek-v4-row-pool-decode-v1"
    public static let recognizedModelFamilies = [
        "deepseek_v4", "gemma4", "glm5_next", "gpt_oss", "inkling2", "lfm2", "llama", "minimax_m3", "mistral",
        "qwen", "qwen4_exp",
    ]

    /// Some mixed cache layouts are measured per identity: Qwen hybrid decoders
    /// retain row-local recurrent state while paging only attention KV, and the
    /// gpt-oss and gemma-4-12b tuples mix sliding-window and full-attention
    /// paged KV.
    public static func supportsCacheClass(
        _ runtimeCacheClass: String,
        hybridDecoderArchitectureVerified: Bool = false
    ) -> Bool {
        if allowedCacheClasses.contains(runtimeCacheClass) { return true }
        return runtimeCacheClass == "mixed" && hybridDecoderArchitectureVerified
    }

    public static func decide(
        config: PagedKVConfig,
        runtimeCacheClass: String,
        kvBits: Int?,
        modelID: String,
        modelSHA256: String,
        tokenizerSHA256: String?,
        chatTemplateSHA256: String?,
        modelFamily: String,
        requiresMoEDispatch: Bool,
        hybridDecoderArchitectureVerified: Bool = false,
        blockSizeMultiple: Int = 1,
        gates: PagedKVGates
    ) -> PagedKVAttachDecision {
        guard config.effectiveEnabled else { return .disabled }

        func fail(_ reason: PagedKVFallbackReason) -> PagedKVAttachDecision {
            config.fallbackPolicy == .strict ? .rejected(.preflightReject) : .fallback(reason)
        }

        guard config.blockSizeTokens > 0,
              config.blockSizeTokens <= PagedKVConfig.maximumBlockSizeTokens,
              config.maxPhysicalBlocks > 0,
              config.maxPhysicalBlocks <= PagedKVConfig.maximumPhysicalBlocks,
              // SPEC-039 FR-PKV4 rule 1: a `pagedMLA` pool block holds whole
              // `index_kpool` windows so one block table serves both buffers.
              blockSizeMultiple >= 1,
              config.blockSizeTokens % blockSizeMultiple == 0
        else {
            return fail(.allocator)
        }
        guard kvBits == nil else { return fail(.quantized) }
        guard recognizedModelFamilies.contains(modelFamily) else { return fail(.identity) }
        guard gates.identityAvailable else { return fail(.identity) }
        guard supportsCacheClass(
            runtimeCacheClass,
            hybridDecoderArchitectureVerified: hybridDecoderArchitectureVerified
        ) else { return fail(.cacheClass) }
        guard gates.metallibAvailable else { return fail(.metallib) }
        guard gates.kernelRegistered else { return fail(.kernel) }
        guard gates.parityEstablished else { return fail(.parity) }
        guard let sizingProof = gates.hardwareSizingProof,
              let observedIdentity = gates.observedRuntimeIdentity,
              observedIdentity.isCompleteRuntimeMeasurement,
              gates.observedHardwareClass == observedIdentity.hardwareClass,
              gates.observedMetallibSHA256 == observedIdentity.metallibSHA256,
              gates.observedKernelIdentifier == observedIdentity.kernelIdentifier,
              gates.observedParityLabel == observedIdentity.parityLabel,
              gates.moeDispatchProven == observedIdentity.moeDispatchProven,
              sizingProof.covers(
                  config: config,
                  modelID: modelID,
                  modelSHA256: modelSHA256,
                  tokenizerSHA256: tokenizerSHA256,
                  chatTemplateSHA256: chatTemplateSHA256,
                  modelFamily: modelFamily,
                  observedHardwareClass: observedIdentity.hardwareClass,
                  observedMetallibSHA256: observedIdentity.metallibSHA256,
                  observedKernelIdentifier: observedIdentity.kernelIdentifier,
                  observedParityLabel: observedIdentity.parityLabel,
                  poolEpoch: observedIdentity.poolEpoch
              )
        else {
            return fail(.allocator)
        }
        // DeepSeek uses row-owned pools, never paged Metal gather. Its distinct
        // measured bridge identity prevents a gather descriptor from admitting it.
        if modelFamily == "deepseek_v4" {
            guard hybridDecoderArchitectureVerified,
                  runtimeCacheClass == "mixed",
                  observedIdentity.kernelIdentifier == Self.deepseekV4RowPoolBridgeIdentifier
            else { return fail(.kernel) }
        } else if observedIdentity.kernelIdentifier == Self.deepseekV4RowPoolBridgeIdentifier {
            return fail(.kernel)
        }
        guard !requiresMoEDispatch || observedIdentity.moeDispatchProven else { return fail(.kernel) }
        guard gates.engineBridgeAvailable else { return fail(.kernel) }

        return .attached(PagedKVDescriptor(
            blockSizeTokens: config.blockSizeTokens,
            maxPhysicalBlocks: config.maxPhysicalBlocks,
            modelID: modelID,
            modelSHA256: modelSHA256,
            tokenizerSHA256: tokenizerSHA256,
            chatTemplateSHA256: chatTemplateSHA256,
            supportedModelFamilies: [modelFamily],
            allowedCacheClasses: [runtimeCacheClass],
            kvDType: .fp16,
            supportsMoEDispatch: observedIdentity.moeDispatchProven,
            hardwareClass: observedIdentity.hardwareClass,
            metallibSHA256: observedIdentity.metallibSHA256,
            kernelIdentifier: observedIdentity.kernelIdentifier,
            parityLabel: observedIdentity.parityLabel,
            poolEpoch: observedIdentity.poolEpoch
        ))
    }
}

public struct PagedKVBlockTableHandle: Hashable, Sendable {
    let id: UUID
    let conversationKey: String
    let poolEpoch: Int

    public var handleID: UUID { id }
}

public struct PagedKVBlockTable: Equatable, Sendable, Codable {
    public let handleID: UUID
    public let blockSizeTokens: Int
    public let logicalTokenCount: Int
    public let physicalBlocks: [Int]
    public let tailValidTokenCount: Int
    public let poolEpoch: Int

    public var isEmpty: Bool { logicalTokenCount == 0 }

    /// The table of this sequence's first `logicalTokenCount` tokens: what
    /// the allocator returns when it commits or trims to that length.
    public func prefix(logicalTokenCount count: Int) throws -> PagedKVBlockTable {
        guard count >= 0, count <= logicalTokenCount, blockSizeTokens > 0 else {
            throw PagedKVAllocatorError.invalidBlockTable("prefix length exceeds logical length")
        }
        let blocks = (count + blockSizeTokens - 1) / blockSizeTokens
        return PagedKVBlockTable(
            handleID: handleID,
            blockSizeTokens: blockSizeTokens,
            logicalTokenCount: count,
            physicalBlocks: Array(physicalBlocks.prefix(blocks)),
            tailValidTokenCount: count == 0 ? 0 : ((count - 1) % blockSizeTokens) + 1,
            poolEpoch: poolEpoch
        )
    }
}

public struct PagedKVLayoutMetadata: Equatable, Sendable, Codable {
    public let blockSizeTokens: Int
    public let logicalTokenCount: Int
    public let layerShapes: [[Int]]
    public let layerDTypes: [PagedKVDType]
    public let blockTableVersion: Int
    public let poolEpoch: Int
    public let mlxVersion: String
    public let mlxLMVersion: String
    public let modelID: String
    public let modelSHA256: String?
    public let tokenizerSHA256: String?
    public let chatTemplateSHA256: String?
    public let cacheClass: String
    public let kvBits: Int?
}

public enum PagedKVAllocatorError: Error, Equatable {
    case invalidConfiguration
    case capacityExceeded(requiredBlocks: Int, availableBlocks: Int)
    case unknownHandle
    case conversationMismatch
    case invalidBlockTable(String)
    case retainedHandleStillLive
}

public struct PagedKVStateTopologyComponent: Equatable, Sendable, Codable {
    public let name: String
    public let kind: String
    public let dtype: PagedKVDType
    public let shape: [Int]
    public let logicalExtent: Int

    public init(
        name: String,
        kind: String,
        dtype: PagedKVDType,
        shape: [Int],
        logicalExtent: Int
    ) throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKind = kind.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isCanonicalAtom(trimmedName), Self.isCanonicalAtom(trimmedKind) else {
            throw PagedKVAllocatorError.invalidBlockTable("invalid state topology component")
        }
        guard !shape.isEmpty, shape.allSatisfy({ $0 >= 0 }), logicalExtent >= 0 else {
            throw PagedKVAllocatorError.invalidBlockTable("invalid state topology shape")
        }
        self.name = trimmedName
        self.kind = trimmedKind
        self.dtype = dtype
        self.shape = shape
        self.logicalExtent = logicalExtent
    }

    fileprivate var canonicalRecord: String {
        [
            name,
            kind,
            dtype.rawValue,
            shape.map(String.init).joined(separator: ","),
            String(logicalExtent),
        ].joined(separator: "|")
    }

    private static func isCanonicalAtom(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy { character in
            character.isLetter || character.isNumber || character == "_" || character == "." || character == "-"
        }
    }
}

public struct PagedKVStateTopology: Equatable, Sendable, Codable {
    public let version: Int
    public let components: [PagedKVStateTopologyComponent]
    public let canonicalEncoding: Data
    public let digestSHA256: String

    public init(version: Int = 1, components: [PagedKVStateTopologyComponent]) throws {
        guard version > 0 else {
            throw PagedKVAllocatorError.invalidBlockTable("invalid state topology version")
        }
        guard !components.isEmpty else {
            throw PagedKVAllocatorError.invalidBlockTable("empty state topology")
        }
        guard Set(components.map(\.name)).count == components.count else {
            throw PagedKVAllocatorError.invalidBlockTable("duplicate state topology component")
        }
        self.version = version
        self.components = components
        var lines = ["paged_kv_state_topology.v\(version)"]
        lines.append(contentsOf: components.enumerated().map { index, component in
            "\(index)|\(component.canonicalRecord)"
        })
        lines.append("")
        let encoding = Data(lines.joined(separator: "\n").utf8)
        self.canonicalEncoding = encoding
        self.digestSHA256 = SHA256.hash(data: encoding).map { String(format: "%02x", $0) }.joined()
    }
}

public struct PagedKVNativeMTPTransaction: Equatable, Sendable {
    public let transactionID: UUID
    public let handle: PagedKVBlockTableHandle
    public let rowGeneration: Int
    public let logicalTokenCount: Int
    public let allocatorEpoch: Int
    public let servedSnapshotID: String
    public let topology: PagedKVStateTopology

    public init(
        transactionID: UUID,
        handle: PagedKVBlockTableHandle,
        rowGeneration: Int,
        logicalTokenCount: Int,
        allocatorEpoch: Int,
        servedSnapshotID: String,
        topology: PagedKVStateTopology
    ) {
        self.transactionID = transactionID
        self.handle = handle
        self.rowGeneration = rowGeneration
        self.logicalTokenCount = logicalTokenCount
        self.allocatorEpoch = allocatorEpoch
        self.servedSnapshotID = servedSnapshotID
        self.topology = topology
    }
}

public struct PagedKVNativeMTPStagedMapping: Equatable, Sendable {
    public let transactionID: UUID
    public let committedTable: PagedKVBlockTable
    public let privateStagedTable: PagedKVBlockTable
    public let proposalRange: Range<Int>
    public let stagedTailPhysicalBlocks: [Int]
    public let proposalTokenCount: Int

    public init(
        transactionID: UUID,
        committedTable: PagedKVBlockTable,
        privateStagedTable: PagedKVBlockTable,
        proposalRange: Range<Int>,
        stagedTailPhysicalBlocks: [Int],
        proposalTokenCount: Int
    ) {
        self.transactionID = transactionID
        self.committedTable = committedTable
        self.privateStagedTable = privateStagedTable
        self.proposalRange = proposalRange
        self.stagedTailPhysicalBlocks = stagedTailPhysicalBlocks
        self.proposalTokenCount = proposalTokenCount
    }
}

public struct PagedKVNativeMTPScratchReservation: Equatable, Sendable {
    public let reservationID: UUID
    public let tokenCount: Int
    public let blockCount: Int
    public let allocatorEpoch: Int

    public init(
        reservationID: UUID,
        tokenCount: Int,
        blockCount: Int,
        allocatorEpoch: Int
    ) {
        self.reservationID = reservationID
        self.tokenCount = tokenCount
        self.blockCount = blockCount
        self.allocatorEpoch = allocatorEpoch
    }
}

public struct PagedKVRetainedSequence: Equatable, Sendable {
    public let handle: PagedKVBlockTableHandle
    let conversationKey: String
    public let logicalTokenCount: Int
}

public struct PagedKVStorageBinding: Equatable, Sendable {
    public let handle: PagedKVBlockTableHandle
    public let blockSizeTokens: Int
    public let maxLogicalTokens: Int
    public let rowGeneration: Int
    public let currentTable: PagedKVBlockTable
    public let poolEpoch: Int

    public init(
        handle: PagedKVBlockTableHandle,
        blockSizeTokens: Int,
        maxLogicalTokens: Int,
        rowGeneration: Int = 0,
        currentTable: PagedKVBlockTable,
        poolEpoch: Int
    ) {
        self.handle = handle
        self.blockSizeTokens = blockSizeTokens
        self.maxLogicalTokens = maxLogicalTokens
        self.rowGeneration = rowGeneration
        self.currentTable = currentTable
        self.poolEpoch = poolEpoch
    }
}

struct PagedKVPhysicalLayerBlocks: Equatable, Sendable {
    let layerIndex: Int
    let keyShape: [Int]
    let valueShape: [Int]
    let dtype: PagedKVDType
    let keyBlocks: [Int: Data]
    let valueBlocks: [Int: Data]
    let bytesPerToken: Int

    init(
        layerIndex: Int,
        keyShape: [Int],
        valueShape: [Int],
        dtype: PagedKVDType = .fp16,
        keyBlocks: [Int: Data],
        valueBlocks: [Int: Data],
        bytesPerToken: Int
    ) {
        self.layerIndex = layerIndex
        self.keyShape = keyShape
        self.valueShape = valueShape
        self.dtype = dtype
        self.keyBlocks = keyBlocks
        self.valueBlocks = valueBlocks
        self.bytesPerToken = bytesPerToken
    }
}

public struct PagedKVOrderedLayerBlocks: Equatable, Sendable {
    public let layerIndex: Int
    public let keyShape: [Int]
    public let valueShape: [Int]
    public let dtype: PagedKVDType
    public let keyBlocksInTableOrder: [Data]
    public let valueBlocksInTableOrder: [Data]
    public let bytesPerToken: Int

    public init(
        layerIndex: Int,
        keyShape: [Int],
        valueShape: [Int],
        dtype: PagedKVDType = .fp16,
        keyBlocksInTableOrder: [Data],
        valueBlocksInTableOrder: [Data],
        bytesPerToken: Int
    ) {
        self.layerIndex = layerIndex
        self.keyShape = keyShape
        self.valueShape = valueShape
        self.dtype = dtype
        self.keyBlocksInTableOrder = keyBlocksInTableOrder
        self.valueBlocksInTableOrder = valueBlocksInTableOrder
        self.bytesPerToken = bytesPerToken
    }
}

public struct PagedKVMaterializedByteLayer: Equatable, Sendable {
    public let layerIndex: Int
    public let keyShape: [Int]
    public let valueShape: [Int]
    public let dtype: PagedKVDType
    public let logicalTokenCount: Int
    public let keyBytes: Data
    public let valueBytes: Data

    public init(
        layerIndex: Int,
        keyShape: [Int],
        valueShape: [Int],
        dtype: PagedKVDType,
        logicalTokenCount: Int,
        keyBytes: Data,
        valueBytes: Data
    ) {
        self.layerIndex = layerIndex
        self.keyShape = keyShape
        self.valueShape = valueShape
        self.dtype = dtype
        self.logicalTokenCount = logicalTokenCount
        self.keyBytes = keyBytes
        self.valueBytes = valueBytes
    }
}

/// Runtime-independent K/V bytes reassembled from physical blocks in logical token order.
/// The CLI runtime bridge turns this validated byte surface into the live contiguous
/// `KVCache` handoff consumed by SPEC-024/SPEC-038.
public struct PagedKVMaterializedByteCache: Equatable, Sendable {
    public let handle: PagedKVBlockTableHandle
    public let blockTable: PagedKVBlockTable
    public let layers: [PagedKVMaterializedByteLayer]

    public init(
        handle: PagedKVBlockTableHandle,
        blockTable: PagedKVBlockTable,
        layers: [PagedKVMaterializedByteLayer]
    ) {
        self.handle = handle
        self.blockTable = blockTable
        self.layers = layers
    }
}

/// Runtime bridge surface for logical-order byte extraction from paged physical blocks.
/// The engine keeps MLX types out of Core; callers that need an injectable contiguous
/// `KVCache` restore these bytes through the CLI/runtime bridge.
public protocol PagedKVContiguousCacheBridge: Sendable {
    func materializeContiguousByteCache(
        handle: PagedKVBlockTableHandle,
        table: PagedKVBlockTable
    ) throws -> PagedKVMaterializedByteCache

    func trimRecordedContiguousCache(handle: PagedKVBlockTableHandle, table: PagedKVBlockTable) throws

    func discardContiguousCache(handle: PagedKVBlockTableHandle)
}

public extension PagedKVContiguousCacheBridge {
    func trimRecordedContiguousCache(handle: PagedKVBlockTableHandle, table: PagedKVBlockTable) throws {}

    func discardContiguousCache(handle: PagedKVBlockTableHandle) {}
}

public actor PagedKVBlockAllocator {
    private struct NativeMTPTransactionState: Sendable {
        let transactionID: UUID
        let rowGeneration: Int
        let checkpointLogicalTokenCount: Int
        let checkpointReservedBlockCount: Int
        let servedSnapshotID: String
        let topology: PagedKVStateTopology
        var stagedProposalTokenCount: Int?
    }

    private struct SequenceState: Sendable {
        var conversationKey: String
        var reservedBlocks: [Int]
        var maxLogicalTokens: Int
        var logicalTokenCount: Int
        var rowGeneration: Int
        var inFlightDecodeSteps: Int
        var retained: Bool
        var nativeMTPTransaction: NativeMTPTransactionState?
    }

    public let blockSizeTokens: Int
    public let maxPhysicalBlocks: Int
    public let poolEpoch: Int
    private var freeBlocks: [Int]
    private var sequences: [UUID: SequenceState] = [:]
    private var nativeMTPScratchReservations: [UUID: [Int]] = [:]
    private let contiguousCacheBridge: (any PagedKVContiguousCacheBridge)?

    public init(
        blockSizeTokens: Int,
        maxPhysicalBlocks: Int,
        poolEpoch: Int = 1,
        physicalBlockOrder: [Int]? = nil,
        contiguousCacheBridge: (any PagedKVContiguousCacheBridge)? = nil
    ) throws {
        guard blockSizeTokens > 0,
              blockSizeTokens <= PagedKVConfig.maximumBlockSizeTokens,
              maxPhysicalBlocks > 0,
              maxPhysicalBlocks <= PagedKVConfig.maximumPhysicalBlocks
        else {
            throw PagedKVAllocatorError.invalidConfiguration
        }
        self.blockSizeTokens = blockSizeTokens
        self.maxPhysicalBlocks = maxPhysicalBlocks
        self.poolEpoch = poolEpoch
        self.contiguousCacheBridge = contiguousCacheBridge
        if let physicalBlockOrder {
            guard Set(physicalBlockOrder).count == physicalBlockOrder.count,
                  physicalBlockOrder.allSatisfy({ (0..<maxPhysicalBlocks).contains($0) })
            else {
                throw PagedKVAllocatorError.invalidConfiguration
            }
            self.freeBlocks = physicalBlockOrder.reversed()
        } else {
            self.freeBlocks = Array((0..<maxPhysicalBlocks).reversed())
        }
    }

    private func lookupState(
        for handle: PagedKVBlockTableHandle,
        conversationMismatchError: PagedKVAllocatorError = .unknownHandle
    ) throws -> SequenceState {
        guard handle.poolEpoch == poolEpoch else {
            throw PagedKVAllocatorError.unknownHandle
        }
        guard let state = sequences[handle.id] else {
            throw PagedKVAllocatorError.unknownHandle
        }
        guard state.conversationKey == handle.conversationKey else {
            throw conversationMismatchError
        }
        return state
    }

    public func requiredBlocks(maxTokens: Int) throws -> Int {
        guard maxTokens >= 0 else {
            throw PagedKVAllocatorError.invalidBlockTable("negative logical length")
        }
        guard maxTokens > 0 else { return 0 }
        let (adjusted, overflow) = maxTokens.addingReportingOverflow(blockSizeTokens - 1)
        guard !overflow else {
            throw PagedKVAllocatorError.invalidBlockTable("logical length overflow")
        }
        return adjusted / blockSizeTokens
    }

    private func validateTable(
        handle: PagedKVBlockTableHandle,
        state: SequenceState
    ) throws -> PagedKVBlockTable {
        let logicalBlocks = try requiredBlocks(maxTokens: state.logicalTokenCount)
        guard logicalBlocks <= state.reservedBlocks.count else {
            throw PagedKVAllocatorError.invalidBlockTable("missing physical block")
        }
        let liveBlocks = Array(state.reservedBlocks.prefix(logicalBlocks))
        guard Set(liveBlocks).count == liveBlocks.count else {
            throw PagedKVAllocatorError.invalidBlockTable("duplicate writable block")
        }
        guard liveBlocks.allSatisfy({ (0..<maxPhysicalBlocks).contains($0) }) else {
            throw PagedKVAllocatorError.invalidBlockTable("out-of-range block")
        }
        let tail = state.logicalTokenCount == 0
            ? 0
            : ((state.logicalTokenCount - 1) % blockSizeTokens) + 1
        guard state.logicalTokenCount == 0 || (1...blockSizeTokens).contains(tail) else {
            throw PagedKVAllocatorError.invalidBlockTable("invalid tail token count")
        }
        return PagedKVBlockTable(
            handleID: handle.id,
            blockSizeTokens: blockSizeTokens,
            logicalTokenCount: state.logicalTokenCount,
            physicalBlocks: liveBlocks,
            tailValidTokenCount: tail,
            poolEpoch: poolEpoch
        )
    }

    public func canAdmitBatch1(maxTokens: Int) -> Bool {
        (try? requiredBlocks(maxTokens: maxTokens)).map { $0 <= freeBlocks.count } ?? false
    }

    public func reserveNativeMTPScratchTokens(_ tokenCount: Int) throws -> PagedKVNativeMTPScratchReservation {
        guard tokenCount >= 0 else {
            throw PagedKVAllocatorError.invalidBlockTable("negative native MTP scratch reservation")
        }
        let needed = try requiredBlocks(maxTokens: tokenCount)
        guard needed <= freeBlocks.count else {
            throw PagedKVAllocatorError.capacityExceeded(
                requiredBlocks: needed,
                availableBlocks: freeBlocks.count
            )
        }
        let reservationID = UUID()
        var blocks: [Int] = []
        blocks.reserveCapacity(needed)
        for _ in 0..<needed {
            blocks.append(freeBlocks.removeLast())
        }
        nativeMTPScratchReservations[reservationID] = blocks
        return PagedKVNativeMTPScratchReservation(
            reservationID: reservationID,
            tokenCount: tokenCount,
            blockCount: needed,
            allocatorEpoch: poolEpoch
        )
    }

    public func resizeNativeMTPScratchReservation(
        _ reservation: PagedKVNativeMTPScratchReservation,
        tokenCount: Int
    ) throws -> PagedKVNativeMTPScratchReservation {
        guard reservation.allocatorEpoch == poolEpoch else {
            throw PagedKVAllocatorError.unknownHandle
        }
        guard tokenCount >= 0 else {
            throw PagedKVAllocatorError.invalidBlockTable("negative native MTP scratch reservation")
        }
        guard var blocks = nativeMTPScratchReservations[reservation.reservationID] else {
            throw PagedKVAllocatorError.unknownHandle
        }
        let needed = try requiredBlocks(maxTokens: tokenCount)
        if needed > blocks.count {
            let additional = needed - blocks.count
            guard additional <= freeBlocks.count else {
                throw PagedKVAllocatorError.capacityExceeded(
                    requiredBlocks: needed,
                    availableBlocks: blocks.count + freeBlocks.count
                )
            }
            for _ in 0..<additional {
                blocks.append(freeBlocks.removeLast())
            }
        } else if needed < blocks.count {
            let released = blocks[needed...]
            blocks.removeSubrange(needed...)
            freeBlocks.append(contentsOf: released.reversed())
        }
        nativeMTPScratchReservations[reservation.reservationID] = blocks
        return PagedKVNativeMTPScratchReservation(
            reservationID: reservation.reservationID,
            tokenCount: tokenCount,
            blockCount: needed,
            allocatorEpoch: poolEpoch
        )
    }

    public func releaseNativeMTPScratchReservation(
        _ reservation: PagedKVNativeMTPScratchReservation
    ) throws {
        guard reservation.allocatorEpoch == poolEpoch else {
            throw PagedKVAllocatorError.unknownHandle
        }
        guard let blocks = nativeMTPScratchReservations.removeValue(forKey: reservation.reservationID) else {
            throw PagedKVAllocatorError.unknownHandle
        }
        freeBlocks.append(contentsOf: blocks.reversed())
    }

    public func allocate(conversationKey: String, maxTokens: Int, initialTokens: Int = 0) throws -> PagedKVBlockTableHandle {
        try allocate(
            conversationKey: conversationKey,
            initialCapacityTokens: maxTokens,
            maxLogicalTokens: maxTokens,
            initialTokens: initialTokens
        )
    }

    public func allocate(
        conversationKey: String,
        initialCapacityTokens: Int,
        maxLogicalTokens: Int,
        initialTokens: Int = 0
    ) throws -> PagedKVBlockTableHandle {
        let trimmedKey = conversationKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw PagedKVAllocatorError.conversationMismatch }
        guard initialCapacityTokens >= 0, maxLogicalTokens >= 0 else {
            throw PagedKVAllocatorError.invalidBlockTable("negative reservation")
        }
        guard initialTokens >= 0, initialTokens <= initialCapacityTokens, initialCapacityTokens <= maxLogicalTokens else {
            throw PagedKVAllocatorError.invalidBlockTable("initial length outside reserved range")
        }
        let needed = try requiredBlocks(maxTokens: initialCapacityTokens)
        guard needed <= freeBlocks.count else {
            throw PagedKVAllocatorError.capacityExceeded(requiredBlocks: needed, availableBlocks: freeBlocks.count)
        }
        var reserved: [Int] = []
        reserved.reserveCapacity(needed)
        for _ in 0..<needed {
            reserved.append(freeBlocks.removeLast())
        }
        let handle = PagedKVBlockTableHandle(id: UUID(), conversationKey: trimmedKey, poolEpoch: poolEpoch)
        sequences[handle.id] = SequenceState(
            conversationKey: trimmedKey,
            reservedBlocks: reserved,
            maxLogicalTokens: maxLogicalTokens,
            logicalTokenCount: initialTokens,
            rowGeneration: 0,
            inFlightDecodeSteps: 0,
            retained: false,
            nativeMTPTransaction: nil
        )
        try validate(handle)
        return handle
    }

    private func ensureNoNativeMTPTransaction(_ state: SequenceState) throws {
        guard state.nativeMTPTransaction == nil else {
            throw PagedKVAllocatorError.invalidBlockTable("native MTP transaction in progress")
        }
    }

    private func validateNativeMTPTransaction(
        _ transaction: PagedKVNativeMTPTransaction,
        state: SequenceState
    ) throws -> NativeMTPTransactionState {
        guard transaction.handle.poolEpoch == poolEpoch,
              transaction.allocatorEpoch == poolEpoch
        else {
            throw PagedKVAllocatorError.unknownHandle
        }
        guard transaction.handle.conversationKey == state.conversationKey else {
            throw PagedKVAllocatorError.conversationMismatch
        }
        guard transaction.rowGeneration == state.rowGeneration else {
            throw PagedKVAllocatorError.invalidBlockTable("stale native MTP row generation")
        }
        guard transaction.logicalTokenCount == state.logicalTokenCount else {
            throw PagedKVAllocatorError.invalidBlockTable("stale native MTP logical length")
        }
        guard let staged = state.nativeMTPTransaction,
              staged.transactionID == transaction.transactionID,
              staged.rowGeneration == transaction.rowGeneration,
              staged.checkpointLogicalTokenCount == transaction.logicalTokenCount,
              staged.servedSnapshotID == transaction.servedSnapshotID,
              staged.topology == transaction.topology
        else {
            throw PagedKVAllocatorError.invalidBlockTable("native MTP transaction mismatch")
        }
        return staged
    }

    public func checkpointNativeMTPTransaction(
        handle: PagedKVBlockTableHandle,
        servedSnapshotID: String,
        topology: PagedKVStateTopology
    ) throws -> PagedKVNativeMTPTransaction {
        let trimmedSnapshotID = servedSnapshotID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSnapshotID.isEmpty else {
            throw PagedKVAllocatorError.invalidBlockTable("empty served snapshot")
        }
        var state = try lookupState(for: handle)
        guard !state.retained else {
            throw PagedKVAllocatorError.retainedHandleStillLive
        }
        guard state.inFlightDecodeSteps == 0 else {
            throw PagedKVAllocatorError.retainedHandleStillLive
        }
        try ensureNoNativeMTPTransaction(state)
        let transaction = PagedKVNativeMTPTransaction(
            transactionID: UUID(),
            handle: handle,
            rowGeneration: state.rowGeneration,
            logicalTokenCount: state.logicalTokenCount,
            allocatorEpoch: poolEpoch,
            servedSnapshotID: trimmedSnapshotID,
            topology: topology
        )
        state.nativeMTPTransaction = NativeMTPTransactionState(
            transactionID: transaction.transactionID,
            rowGeneration: transaction.rowGeneration,
            checkpointLogicalTokenCount: state.logicalTokenCount,
            checkpointReservedBlockCount: state.reservedBlocks.count,
            servedSnapshotID: trimmedSnapshotID,
            topology: topology,
            stagedProposalTokenCount: nil
        )
        sequences[handle.id] = state
        return transaction
    }

    public func stageNativeMTPTransaction(
        _ transaction: PagedKVNativeMTPTransaction,
        proposalTokenCount: Int
    ) throws -> PagedKVNativeMTPStagedMapping {
        guard proposalTokenCount >= 0 else {
            throw PagedKVAllocatorError.invalidBlockTable("negative native MTP proposal length")
        }
        var state = try lookupState(for: transaction.handle)
        var staged = try validateNativeMTPTransaction(transaction, state: state)
        guard staged.stagedProposalTokenCount == nil else {
            throw PagedKVAllocatorError.invalidBlockTable("native MTP transaction already staged")
        }
        let (stagedLength, overflow) = staged.checkpointLogicalTokenCount.addingReportingOverflow(proposalTokenCount)
        guard !overflow else {
            throw PagedKVAllocatorError.invalidBlockTable("logical length overflow")
        }
        guard stagedLength <= state.maxLogicalTokens else {
            throw PagedKVAllocatorError.capacityExceeded(
                requiredBlocks: try requiredBlocks(maxTokens: stagedLength),
                availableBlocks: state.reservedBlocks.count
            )
        }
        let needed = try requiredBlocks(maxTokens: stagedLength)
        if needed > state.reservedBlocks.count {
            let additional = needed - state.reservedBlocks.count
            guard additional <= freeBlocks.count else {
                throw PagedKVAllocatorError.capacityExceeded(
                    requiredBlocks: needed,
                    availableBlocks: state.reservedBlocks.count + freeBlocks.count
                )
            }
            for _ in 0..<additional {
                state.reservedBlocks.append(freeBlocks.removeLast())
            }
        }
        staged.stagedProposalTokenCount = proposalTokenCount
        state.nativeMTPTransaction = staged
        sequences[transaction.handle.id] = state
        let committedTable = try validateTable(handle: transaction.handle, state: state)
        var stagedState = state
        stagedState.logicalTokenCount = stagedLength
        let privateStagedTable = try validateTable(handle: transaction.handle, state: stagedState)
        let checkpointBlocks = try requiredBlocks(maxTokens: staged.checkpointLogicalTokenCount)
        let proposalStartBlock = proposalTokenCount == 0 ? checkpointBlocks : staged.checkpointLogicalTokenCount / blockSizeTokens
        let stagedTailBlocks = proposalStartBlock < privateStagedTable.physicalBlocks.count
            ? Array(privateStagedTable.physicalBlocks[proposalStartBlock...])
            : []
        return PagedKVNativeMTPStagedMapping(
            transactionID: transaction.transactionID,
            committedTable: committedTable,
            privateStagedTable: privateStagedTable,
            proposalRange: staged.checkpointLogicalTokenCount..<stagedLength,
            stagedTailPhysicalBlocks: stagedTailBlocks,
            proposalTokenCount: proposalTokenCount
        )
    }

    public func commitNativeMTPTransaction(
        _ transaction: PagedKVNativeMTPTransaction,
        acceptedPrefixTokenCount: Int
    ) throws -> PagedKVBlockTable {
        guard acceptedPrefixTokenCount >= 0 else {
            throw PagedKVAllocatorError.invalidBlockTable("negative native MTP commit length")
        }
        var state = try lookupState(for: transaction.handle)
        let staged = try validateNativeMTPTransaction(transaction, state: state)
        guard let proposalTokenCount = staged.stagedProposalTokenCount else {
            throw PagedKVAllocatorError.invalidBlockTable("native MTP transaction not staged")
        }
        guard acceptedPrefixTokenCount <= proposalTokenCount else {
            throw PagedKVAllocatorError.invalidBlockTable("native MTP commit exceeds staged length")
        }
        let nextLength = staged.checkpointLogicalTokenCount + acceptedPrefixTokenCount
        let needed = try requiredBlocks(maxTokens: nextLength)
        var released: ArraySlice<Int> = []
        if needed < state.reservedBlocks.count {
            released = state.reservedBlocks[needed...]
            state.reservedBlocks.removeSubrange(needed...)
        }
        state.logicalTokenCount = nextLength
        state.rowGeneration += 1
        state.nativeMTPTransaction = nil
        let table = try validateTable(handle: transaction.handle, state: state)
        sequences[transaction.handle.id] = state
        freeBlocks.append(contentsOf: released.reversed())
        return table
    }

    public func abortNativeMTPTransaction(_ transaction: PagedKVNativeMTPTransaction) throws -> PagedKVBlockTable {
        var state = try lookupState(for: transaction.handle)
        let staged = try validateNativeMTPTransaction(transaction, state: state)
        var released: ArraySlice<Int> = []
        if staged.checkpointReservedBlockCount < state.reservedBlocks.count {
            released = state.reservedBlocks[staged.checkpointReservedBlockCount...]
            state.reservedBlocks.removeSubrange(staged.checkpointReservedBlockCount...)
        }
        state.logicalTokenCount = staged.checkpointLogicalTokenCount
        state.nativeMTPTransaction = nil
        let table = try validateTable(handle: transaction.handle, state: state)
        sequences[transaction.handle.id] = state
        freeBlocks.append(contentsOf: released.reversed())
        return table
    }

    public func extend(_ handle: PagedKVBlockTableHandle, by tokens: Int) throws -> PagedKVBlockTable {
        guard tokens >= 0 else { throw PagedKVAllocatorError.invalidBlockTable("negative extension") }
        var state = try lookupState(for: handle)
        guard !state.retained else {
            throw PagedKVAllocatorError.retainedHandleStillLive
        }
        guard state.inFlightDecodeSteps == 0 else {
            throw PagedKVAllocatorError.retainedHandleStillLive
        }
        try ensureNoNativeMTPTransaction(state)
        let (nextLength, overflow) = state.logicalTokenCount.addingReportingOverflow(tokens)
        guard !overflow else {
            throw PagedKVAllocatorError.invalidBlockTable("logical length overflow")
        }
        guard nextLength <= state.maxLogicalTokens else {
            throw PagedKVAllocatorError.capacityExceeded(requiredBlocks: try requiredBlocks(maxTokens: nextLength), availableBlocks: state.reservedBlocks.count)
        }
        let needed = try requiredBlocks(maxTokens: nextLength)
        if needed > state.reservedBlocks.count {
            let additional = needed - state.reservedBlocks.count
            guard additional <= freeBlocks.count else {
                throw PagedKVAllocatorError.capacityExceeded(requiredBlocks: needed, availableBlocks: state.reservedBlocks.count + freeBlocks.count)
            }
            for _ in 0..<additional {
                state.reservedBlocks.append(freeBlocks.removeLast())
            }
        }
        state.logicalTokenCount = nextLength
        state.rowGeneration += 1
        sequences[handle.id] = state
        return try validate(handle)
    }

    public func beginDecodeStep(_ handle: PagedKVBlockTableHandle) throws {
        var state = try lookupState(for: handle)
        guard !state.retained else {
            throw PagedKVAllocatorError.retainedHandleStillLive
        }
        try ensureNoNativeMTPTransaction(state)
        state.inFlightDecodeSteps += 1
        sequences[handle.id] = state
    }

    public func endDecodeStep(_ handle: PagedKVBlockTableHandle) throws {
        var state = try lookupState(for: handle)
        guard state.inFlightDecodeSteps > 0 else {
            throw PagedKVAllocatorError.invalidBlockTable("unbalanced decode step end")
        }
        state.inFlightDecodeSteps -= 1
        sequences[handle.id] = state
    }

    public func trim(_ handle: PagedKVBlockTableHandle, toLogicalTokens tokens: Int) throws -> PagedKVBlockTable {
        guard tokens >= 0 else { throw PagedKVAllocatorError.invalidBlockTable("negative trim length") }
        let state = try lookupState(for: handle)
        guard !state.retained else {
            throw PagedKVAllocatorError.retainedHandleStillLive
        }
        guard state.inFlightDecodeSteps == 0 else {
            throw PagedKVAllocatorError.retainedHandleStillLive
        }
        try ensureNoNativeMTPTransaction(state)
        guard tokens <= state.logicalTokenCount else {
            throw PagedKVAllocatorError.invalidBlockTable("trim length exceeds logical length")
        }
        var nextState = state
        nextState.logicalTokenCount = tokens
        nextState.rowGeneration += 1
        let needed = try requiredBlocks(maxTokens: tokens)
        var released: ArraySlice<Int> = []
        if needed < nextState.reservedBlocks.count {
            released = nextState.reservedBlocks[needed...]
            nextState.reservedBlocks.removeSubrange(needed...)
        }
        let table = try validateTable(handle: handle, state: nextState)
        try contiguousCacheBridge?.trimRecordedContiguousCache(handle: handle, table: table)
        sequences[handle.id] = nextState
        freeBlocks.append(contentsOf: released.reversed())
        return table
    }

    public func table(for handle: PagedKVBlockTableHandle) throws -> PagedKVBlockTable {
        try validate(handle)
    }

    public func binding(for handle: PagedKVBlockTableHandle) throws -> PagedKVStorageBinding {
        let state = try lookupState(for: handle)
        return PagedKVStorageBinding(
            handle: handle,
            blockSizeTokens: blockSizeTokens,
            maxLogicalTokens: state.maxLogicalTokens,
            rowGeneration: state.rowGeneration,
            currentTable: try validate(handle),
            poolEpoch: poolEpoch
        )
    }

    func materialize(
        _ handle: PagedKVBlockTableHandle,
        physicalBlocks: [Int: Data],
        bytesPerToken: Int
    ) throws -> Data {
        try PagedKVMaterializer.materialize(
            table: validate(handle),
            physicalBlocks: physicalBlocks,
            bytesPerToken: bytesPerToken
        )
    }

    func materializeCache(
        _ handle: PagedKVBlockTableHandle,
        layers: [PagedKVPhysicalLayerBlocks]
    ) throws -> PagedKVMaterializedByteCache {
        let table = try validate(handle)
        let materializedLayers = try PagedKVMaterializer.materializeCache(table: table, layers: layers)
        return PagedKVMaterializedByteCache(handle: handle, blockTable: table, layers: materializedLayers)
    }

    public func materializeContiguousByteCache(
        _ handle: PagedKVBlockTableHandle
    ) throws -> PagedKVMaterializedByteCache {
        guard let contiguousCacheBridge else {
            throw PagedKVAllocatorError.invalidBlockTable("paged cache bridge unavailable")
        }
        let table = try validate(handle)
        let cache = try contiguousCacheBridge.materializeContiguousByteCache(handle: handle, table: table)
        guard cache.handle == handle, cache.blockTable == table else {
            throw PagedKVAllocatorError.invalidBlockTable("materialized cache handle mismatch")
        }
        try PagedKVMaterializer.validateMaterializedByteCache(cache, table: table)
        return cache
    }

    func materializeOrderedBytes(
        _ handle: PagedKVBlockTableHandle,
        layers: [PagedKVOrderedLayerBlocks]
    ) throws -> PagedKVMaterializedByteCache {
        let table = try validate(handle)
        let materializedLayers = try PagedKVMaterializer.materializeOrderedCache(table: table, layers: layers)
        return PagedKVMaterializedByteCache(handle: handle, blockTable: table, layers: materializedLayers)
    }

    @discardableResult
    public func validate(_ handle: PagedKVBlockTableHandle) throws -> PagedKVBlockTable {
        let state = try lookupState(for: handle)
        return try validateTable(handle: handle, state: state)
    }

    public func retain(_ handle: PagedKVBlockTableHandle) throws -> PagedKVRetainedSequence {
        var state = try lookupState(for: handle)
        guard state.inFlightDecodeSteps == 0 else {
            throw PagedKVAllocatorError.retainedHandleStillLive
        }
        guard !state.retained else {
            throw PagedKVAllocatorError.retainedHandleStillLive
        }
        try ensureNoNativeMTPTransaction(state)
        state.retained = true
        sequences[handle.id] = state
        return PagedKVRetainedSequence(
            handle: handle,
            conversationKey: state.conversationKey,
            logicalTokenCount: state.logicalTokenCount
        )
    }

    public func reattach(
        _ retained: PagedKVRetainedSequence,
        conversationKey: String,
        trimToLogicalTokens tokens: Int? = nil,
        maxLogicalTokens: Int? = nil
    ) throws -> PagedKVBlockTableHandle {
        guard retained.conversationKey == conversationKey.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw PagedKVAllocatorError.conversationMismatch
        }
        var state = try lookupState(for: retained.handle)
        guard state.retained else {
            throw PagedKVAllocatorError.unknownHandle
        }
        guard state.logicalTokenCount == retained.logicalTokenCount else {
            throw PagedKVAllocatorError.invalidBlockTable("retained logical length mismatch")
        }
        let requestedMaxLogicalTokens = maxLogicalTokens.map { max($0, state.maxLogicalTokens) }
        if let requestedMaxLogicalTokens {
            guard requestedMaxLogicalTokens >= state.logicalTokenCount else {
                throw PagedKVAllocatorError.invalidBlockTable("max logical length below retained length")
            }
        }
        if let tokens {
            guard tokens >= 0 else { throw PagedKVAllocatorError.invalidBlockTable("negative trim length") }
            guard tokens <= state.logicalTokenCount else {
                throw PagedKVAllocatorError.invalidBlockTable("trim length exceeds logical length")
            }
            var nextState = state
            nextState.logicalTokenCount = tokens
            nextState.rowGeneration += 1
            if let requestedMaxLogicalTokens {
                guard requestedMaxLogicalTokens >= tokens else {
                    throw PagedKVAllocatorError.invalidBlockTable("max logical length below trim length")
                }
                nextState.maxLogicalTokens = requestedMaxLogicalTokens
            }
            let needed = try requiredBlocks(maxTokens: tokens)
            var released: ArraySlice<Int> = []
            if needed < nextState.reservedBlocks.count {
                released = nextState.reservedBlocks[needed...]
                nextState.reservedBlocks.removeSubrange(needed...)
            }
            let table = try validateTable(handle: retained.handle, state: nextState)
            try contiguousCacheBridge?.trimRecordedContiguousCache(handle: retained.handle, table: table)
            nextState.retained = false
            sequences[retained.handle.id] = nextState
            freeBlocks.append(contentsOf: released.reversed())
            return retained.handle
        }
        if let requestedMaxLogicalTokens {
            state.maxLogicalTokens = requestedMaxLogicalTokens
        }
        state.retained = false
        sequences[retained.handle.id] = state
        return retained.handle
    }

    public func discardRetained(_ retained: PagedKVRetainedSequence, conversationKey: String) throws {
        guard retained.conversationKey == conversationKey.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw PagedKVAllocatorError.conversationMismatch
        }
        try discardRetained(retained)
    }

    public func discardRetained(_ retained: PagedKVRetainedSequence) throws {
        let state = try lookupState(for: retained.handle)
        guard state.retained else {
            throw PagedKVAllocatorError.unknownHandle
        }
        guard state.conversationKey == retained.conversationKey else {
            throw PagedKVAllocatorError.conversationMismatch
        }
        sequences.removeValue(forKey: retained.handle.id)
        freeBlocks.append(contentsOf: state.reservedBlocks.reversed())
        contiguousCacheBridge?.discardContiguousCache(handle: retained.handle)
    }

    public func release(_ handle: PagedKVBlockTableHandle) throws {
        let state = try lookupState(for: handle, conversationMismatchError: .conversationMismatch)
        guard !state.retained else {
            throw PagedKVAllocatorError.retainedHandleStillLive
        }
        guard state.inFlightDecodeSteps == 0 else {
            throw PagedKVAllocatorError.retainedHandleStillLive
        }
        try ensureNoNativeMTPTransaction(state)
        sequences.removeValue(forKey: handle.id)
        freeBlocks.append(contentsOf: state.reservedBlocks.reversed())
        contiguousCacheBridge?.discardContiguousCache(handle: handle)
    }

    public func freeBlockCount() -> Int { freeBlocks.count }
}

enum PagedKVMaterializer {
    static func validateMaterializedByteCache(
        _ cache: PagedKVMaterializedByteCache,
        table: PagedKVBlockTable
    ) throws {
        guard Set(cache.layers.map(\.layerIndex)).count == cache.layers.count else {
            throw PagedKVAllocatorError.invalidBlockTable("duplicate materialized layer")
        }
        for layer in cache.layers {
            guard layer.dtype == .fp16 || layer.dtype == .bf16 else {
                throw PagedKVAllocatorError.invalidBlockTable("unsupported materialized dtype")
            }
            guard layer.keyShape == layer.valueShape, layer.keyShape.count >= 3 else {
                throw PagedKVAllocatorError.invalidBlockTable("materialized layer shape mismatch")
            }
            guard try sequenceLength(for: layer.keyShape) == table.logicalTokenCount,
                  layer.logicalTokenCount == table.logicalTokenCount
            else {
                throw PagedKVAllocatorError.invalidBlockTable("materialized shape does not match logical length")
            }
            let expectedBytes = try totalBytes(shape: layer.keyShape, dtype: layer.dtype)
            guard layer.keyBytes.count == expectedBytes, layer.valueBytes.count == expectedBytes else {
                throw PagedKVAllocatorError.invalidBlockTable("materialized layer byte count mismatch")
            }
        }
    }

    static func materializeOrderedCache(
        table: PagedKVBlockTable,
        layers: [PagedKVOrderedLayerBlocks]
    ) throws -> [PagedKVMaterializedByteLayer] {
        let physicalBlocks = table.physicalBlocks
        return try materializeCache(
            table: table,
            layers: layers.map { layer in
                guard layer.keyBlocksInTableOrder.count == physicalBlocks.count,
                      layer.valueBlocksInTableOrder.count == physicalBlocks.count
                else {
                    throw PagedKVAllocatorError.invalidBlockTable("ordered materialized block count mismatch")
                }
                return PagedKVPhysicalLayerBlocks(
                    layerIndex: layer.layerIndex,
                    keyShape: layer.keyShape,
                    valueShape: layer.valueShape,
                    dtype: layer.dtype,
                    keyBlocks: Dictionary(uniqueKeysWithValues: zip(physicalBlocks, layer.keyBlocksInTableOrder)),
                    valueBlocks: Dictionary(uniqueKeysWithValues: zip(physicalBlocks, layer.valueBlocksInTableOrder)),
                    bytesPerToken: layer.bytesPerToken
                )
            }
        )
    }

    static func materializeCache(
        table: PagedKVBlockTable,
        layers: [PagedKVPhysicalLayerBlocks]
    ) throws -> [PagedKVMaterializedByteLayer] {
        guard Set(layers.map(\.layerIndex)).count == layers.count else {
            throw PagedKVAllocatorError.invalidBlockTable("duplicate materialized layer")
        }
        return try layers.sorted(by: { $0.layerIndex < $1.layerIndex }).map { layer in
            guard layer.dtype == .fp16 || layer.dtype == .bf16 else {
                throw PagedKVAllocatorError.invalidBlockTable("unsupported materialized dtype")
            }
            guard layer.keyShape == layer.valueShape, layer.keyShape.count >= 3 else {
                throw PagedKVAllocatorError.invalidBlockTable("materialized layer shape mismatch")
            }
            guard try sequenceLength(for: layer.keyShape) == table.logicalTokenCount else {
                throw PagedKVAllocatorError.invalidBlockTable("materialized shape does not match logical length")
            }
            let expectedBytesPerToken = try bytesPerToken(shape: layer.keyShape, dtype: layer.dtype)
            guard layer.bytesPerToken == expectedBytesPerToken else {
                throw PagedKVAllocatorError.invalidBlockTable("materialized bytes_per_token mismatch")
            }
            let keyBytes = try materializeShapedComponent(
                table: table,
                physicalBlocks: layer.keyBlocks,
                shape: layer.keyShape,
                dtype: layer.dtype
            )
            let valueBytes = try materializeShapedComponent(
                table: table,
                physicalBlocks: layer.valueBlocks,
                shape: layer.valueShape,
                dtype: layer.dtype
            )
            let expectedBytes = try totalBytes(shape: layer.keyShape, dtype: layer.dtype)
            guard keyBytes.count == expectedBytes, valueBytes.count == expectedBytes else {
                throw PagedKVAllocatorError.invalidBlockTable("materialized layer byte count mismatch")
            }
            return PagedKVMaterializedByteLayer(
                layerIndex: layer.layerIndex,
                keyShape: layer.keyShape,
                valueShape: layer.valueShape,
                dtype: layer.dtype,
                logicalTokenCount: table.logicalTokenCount,
                keyBytes: keyBytes,
                valueBytes: valueBytes
            )
        }
    }

    private static func materializeShapedComponent(
        table: PagedKVBlockTable,
        physicalBlocks: [Int: Data],
        shape: [Int],
        dtype: PagedKVDType
    ) throws -> Data {
        let sequenceAxis = shape.count - 2
        let logicalTokens = try sequenceLength(for: shape)
        guard logicalTokens == table.logicalTokenCount else {
            throw PagedKVAllocatorError.invalidBlockTable("materialized shape does not match logical length")
        }
        let outerElements = try product(shape.prefix(sequenceAxis))
        let innerElements = try product(shape.suffix(from: sequenceAxis + 1))
        let (innerBytes, innerOverflow) = innerElements.multipliedReportingOverflow(by: dtype.byteWidth)
        guard !innerOverflow else {
            throw PagedKVAllocatorError.invalidBlockTable("materialized byte count overflow")
        }
        let (blockOuterStride, strideOverflow) = table.blockSizeTokens.multipliedReportingOverflow(by: innerBytes)
        guard !strideOverflow else {
            throw PagedKVAllocatorError.invalidBlockTable("materialized block stride overflow")
        }
        let (minimumBlockBytes, blockOverflow) = outerElements.multipliedReportingOverflow(by: blockOuterStride)
        guard !blockOverflow else {
            throw PagedKVAllocatorError.invalidBlockTable("materialized block byte count overflow")
        }
        let expectedBytes = try totalBytes(shape: shape, dtype: dtype)
        var output = Data()
        output.reserveCapacity(expectedBytes)
        for outer in 0..<outerElements {
            for (index, physicalID) in table.physicalBlocks.enumerated() {
                guard let block = physicalBlocks[physicalID] else {
                    throw PagedKVAllocatorError.invalidBlockTable("missing physical block")
                }
                guard block.count >= minimumBlockBytes else {
                    throw PagedKVAllocatorError.invalidBlockTable("short physical block")
                }
                let validTokens = index == table.physicalBlocks.count - 1
                    ? table.tailValidTokenCount
                    : table.blockSizeTokens
                let (validBytes, validOverflow) = validTokens.multipliedReportingOverflow(by: innerBytes)
                guard !validOverflow else {
                    throw PagedKVAllocatorError.invalidBlockTable("block byte count overflow")
                }
                let start = outer * blockOuterStride
                output.append(block[start ..< start + validBytes])
            }
        }
        guard output.count == expectedBytes else {
            throw PagedKVAllocatorError.invalidBlockTable("materialized layer byte count mismatch")
        }
        return output
    }

    private static func sequenceLength(for shape: [Int]) throws -> Int {
        guard shape.count >= 3, shape.allSatisfy({ $0 >= 0 }) else {
            throw PagedKVAllocatorError.invalidBlockTable("invalid materialized shape")
        }
        return shape[shape.count - 2]
    }

    private static func product<S: Sequence>(_ values: S) throws -> Int where S.Element == Int {
        var result = 1
        for value in values {
            guard value > 0 else {
                throw PagedKVAllocatorError.invalidBlockTable("invalid materialized shape")
            }
            let (next, overflow) = result.multipliedReportingOverflow(by: value)
            guard !overflow else {
                throw PagedKVAllocatorError.invalidBlockTable("materialized shape overflow")
            }
            result = next
        }
        return result
    }

    private static func bytesPerToken(shape: [Int], dtype: PagedKVDType) throws -> Int {
        guard shape.count >= 3, shape.allSatisfy({ $0 >= 0 }) else {
            throw PagedKVAllocatorError.invalidBlockTable("invalid materialized shape")
        }
        var elementsPerToken = 1
        for (index, dim) in shape.enumerated() where index != shape.count - 2 {
            guard dim > 0 else {
                throw PagedKVAllocatorError.invalidBlockTable("invalid materialized shape")
            }
            let (next, overflow) = elementsPerToken.multipliedReportingOverflow(by: dim)
            guard !overflow else {
                throw PagedKVAllocatorError.invalidBlockTable("materialized shape overflow")
            }
            elementsPerToken = next
        }
        let (bytes, overflow) = elementsPerToken.multipliedReportingOverflow(by: dtype.byteWidth)
        guard !overflow else {
            throw PagedKVAllocatorError.invalidBlockTable("materialized byte count overflow")
        }
        return bytes
    }

    private static func totalBytes(shape: [Int], dtype: PagedKVDType) throws -> Int {
        let sequence = try sequenceLength(for: shape)
        let perToken = try bytesPerToken(shape: shape, dtype: dtype)
        let (bytes, overflow) = sequence.multipliedReportingOverflow(by: perToken)
        guard !overflow else {
            throw PagedKVAllocatorError.invalidBlockTable("materialized byte count overflow")
        }
        return bytes
    }

    static func materialize(
        table: PagedKVBlockTable,
        physicalBlocks: [Int: Data],
        bytesPerToken: Int
    ) throws -> Data {
        guard bytesPerToken > 0 else {
            throw PagedKVAllocatorError.invalidBlockTable("bytes_per_token must be positive")
        }
        guard table.blockSizeTokens > 0, table.logicalTokenCount >= 0 else {
            throw PagedKVAllocatorError.invalidBlockTable("invalid table dimensions")
        }
        let expectedBlocks: Int
        if table.logicalTokenCount == 0 {
            expectedBlocks = 0
            guard table.tailValidTokenCount == 0 else {
                throw PagedKVAllocatorError.invalidBlockTable("non-empty tail on empty table")
            }
        } else {
            let (adjusted, overflow) = table.logicalTokenCount.addingReportingOverflow(table.blockSizeTokens - 1)
            guard !overflow else {
                throw PagedKVAllocatorError.invalidBlockTable("logical length overflow")
            }
            expectedBlocks = adjusted / table.blockSizeTokens
            let expectedTail = ((table.logicalTokenCount - 1) % table.blockSizeTokens) + 1
            guard table.tailValidTokenCount == expectedTail else {
                throw PagedKVAllocatorError.invalidBlockTable("invalid tail token count")
            }
        }
        guard table.physicalBlocks.count == expectedBlocks else {
            throw PagedKVAllocatorError.invalidBlockTable("physical block count does not match logical length")
        }
        guard Set(table.physicalBlocks).count == table.physicalBlocks.count else {
            throw PagedKVAllocatorError.invalidBlockTable("duplicate physical block")
        }
        guard table.physicalBlocks.allSatisfy({ $0 >= 0 }) else {
            throw PagedKVAllocatorError.invalidBlockTable("negative physical block")
        }
        let (expectedBytes, reserveOverflow) = table.logicalTokenCount.multipliedReportingOverflow(by: bytesPerToken)
        guard !reserveOverflow else {
            throw PagedKVAllocatorError.invalidBlockTable("materialized byte count overflow")
        }
        var output = Data()
        output.reserveCapacity(expectedBytes)
        for (index, physicalID) in table.physicalBlocks.enumerated() {
            guard let block = physicalBlocks[physicalID] else {
                throw PagedKVAllocatorError.invalidBlockTable("missing physical block")
            }
            let validTokens = index == table.physicalBlocks.count - 1
                ? table.tailValidTokenCount
                : table.blockSizeTokens
            let (validBytes, overflow) = validTokens.multipliedReportingOverflow(by: bytesPerToken)
            guard !overflow else {
                throw PagedKVAllocatorError.invalidBlockTable("block byte count overflow")
            }
            guard block.count >= validBytes else {
                throw PagedKVAllocatorError.invalidBlockTable("short physical block")
            }
            output.append(block.prefix(validBytes))
        }
        guard output.count == expectedBytes else {
            throw PagedKVAllocatorError.invalidBlockTable("materialized byte count mismatch")
        }
        return output
    }
}

public enum PagedKVMetallibGate {
    public static func defaultMetallibExists(
        bundleURL: URL? = Bundle.main.resourceURL,
        executableURL: URL? = Bundle.main.executableURL,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        return candidatePaths(bundleURL: bundleURL, executableURL: executableURL).contains(where: fileExists)
    }

    public static func candidatePaths(bundleURL: URL?, executableURL: URL?) -> [String] {
        // The metallib actually shipped by the provider release is named `mlx.metallib`
        // (adjacent to the binary / under Contents/MacOS for the app) plus the mlx-swift
        // resource bundle's `mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib`.
        // These are the two names the release-artifact checker accepts
        // (scripts/check-tier2-provider-artifact.sh:130). Probe those first so the gate
        // matches on real installs. The legacy `default.metallib` /
        // `mlx-swift_Cmlx.bundle/default.metallib` names never matched a shipped macOS
        // layout; they are kept as harmless fallbacks so no other layout regresses.
        let relativeNames = [
            "mlx.metallib",
            "mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib",
            "default.metallib",
            "mlx-swift_Cmlx.bundle/default.metallib",
        ]
        var paths: [String] = []
        if let bundleURL {
            for name in relativeNames {
                paths.append(bundleURL.appendingPathComponent(name).path)
            }
        }
        if let executableURL {
            let dir = executableURL.deletingLastPathComponent()
            for name in relativeNames {
                paths.append(dir.appendingPathComponent(name).path)
            }
        }
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }
}
