import CryptoKit
import Foundation
import MLX
import MLXLMCommon
import MacProviderCore

/// Recurrent (`ArraysCache`/`MambaCache`) layer states captured right after the
/// prompt was prefilled to exactly `tokenCount` tokens. Recurrent state cannot be
/// trimmed, so a hybrid entry is reusable only from one of these (SPEC-024 FR-CI2).
/// `@unchecked Sendable` for the same reason `ConversationCacheLayers` is: the
/// batched scheduler hands it across actors and nothing mutates the arrays.
struct RecurrentStateCheckpoint: @unchecked Sendable {
    let tokenCount: Int
    /// Layer index → that layer's `state` arrays. MLX arrays are immutable values
    /// and `ArraysCache` replaces (never mutates) its slots, so holding the
    /// references is a valid snapshot.
    let states: [Int: [MLXArray]]
}

/// Identity equality: the same snapshot, i.e. the same length and the very same
/// state arrays per layer. Lets scheduler requests that carry a checkpoint stay
/// `Equatable` without comparing tensor contents.
extension RecurrentStateCheckpoint: Equatable {
    static func == (lhs: RecurrentStateCheckpoint, rhs: RecurrentStateCheckpoint) -> Bool {
        guard lhs.tokenCount == rhs.tokenCount, lhs.states.count == rhs.states.count else { return false }
        return lhs.states.allSatisfy { index, arrays in
            guard let other = rhs.states[index], other.count == arrays.count else { return false }
            return zip(arrays, other).allSatisfy { $0 === $1 }
        }
    }
}

/// SPEC-048-R009 (0.1.57) / SPEC-024-R005: the native-MTP head's state at a
/// GLM-5-Next prompt snapshot, captured on a native continuous-batching row
/// right after its prefill reached the snapshot length `nextPosition`. The
/// head's cache entry for position `p` pairs the target hidden state at `p`
/// with prompt token `p + 1`, so the last entry consumed `foldedNextToken`
/// (prompt token `nextPosition`). A later turn may restore it only when its
/// own prompt has that token at `nextPosition` (oMLX `_MtpPrefixSnapshot`,
/// adapted: the GLM role marker there is fixed, so the boundary pair is folded
/// at capture instead of carrying a pending hidden column). The cache layers
/// are copies that nothing mutates; a restore copies them again.
struct NativeMTPDrafterPrefixSnapshot: @unchecked Sendable {
    let cache: [KVCache]
    let nextPosition: Int
    let foldedNextToken: Int
    /// SPEC-048-R009 (0.1.119): nil, or the `[1, 1, hidden]` target hidden
    /// state at `nextPosition - 1` that the install still folds. Then `cache`
    /// sits at `nextPosition - 1`, and the install pairs this hidden with
    /// `foldedNextToken` in one drafter advance to reach `nextPosition`.
    var boundaryHidden: MLXArray? = nil

    /// The token check a restoring prompt must pass.
    func restores(into incomingTokens: [Int32], at tokenCount: Int) -> Bool {
        nextPosition == tokenCount
            && incomingTokens.indices.contains(tokenCount)
            && Int(incomingTokens[tokenCount]) == foldedNextToken
    }
}

/// Identity equality, as `RecurrentStateCheckpoint`: a scheduler request that
/// carries head state to install stays `Equatable` without comparing tensors.
extension NativeMTPDrafterPrefixSnapshot: Equatable {
    static func == (lhs: NativeMTPDrafterPrefixSnapshot, rhs: NativeMTPDrafterPrefixSnapshot) -> Bool {
        lhs.nextPosition == rhs.nextPosition
            && lhs.foldedNextToken == rhs.foldedNextToken
            && lhs.boundaryHidden.map(ObjectIdentifier.init) == rhs.boundaryHidden.map(ObjectIdentifier.init)
            && lhs.cache.count == rhs.cache.count
            && zip(lhs.cache, rhs.cache).allSatisfy { ($0 as AnyObject) === ($1 as AnyObject) }
    }
}

/// SPEC-048-R009 (0.1.118): the native-MTP head state a native hybrid CB row
/// hands back with its retained paged-KV entry. `head` is the head's committed
/// cache after the row's last committed round (no tentative proposal, no
/// buffered columns): entry `p` pairs target hidden `p` with committed token
/// `p + 1`. A later turn resumes at a recurrent checkpoint `r`, so
/// `foldedTokens` records the committed token at every retained checkpoint
/// position the head covers; a resume at `r` trims the head to `r` entries
/// and requires the incoming prompt to carry that token at `r`.
/// **(0.1.119)** `terminalHidden`, when present, is the target hidden state
/// at `head.nextPosition` from the terminal-token forward of a length-stopped
/// row (an owned `[1, 1, hidden]` copy). It lets a resume at
/// `r = head.nextPosition + 1`, the full turn, fold one more entry: that
/// hidden paired with the incoming prompt's token at `r`.
struct NativeMTPRetainedDrafter: @unchecked Sendable {
    let head: NativeMTPDrafterPrefixSnapshot
    let foldedTokens: [Int: Int]
    var terminalHidden: MLXArray? = nil

    /// The head state at resume point `tokenCount`, or nil when the head
    /// does not cover it or the incoming prompt's token there differs. The
    /// stored cache is never mutated: the result trims fresh copies.
    /// **(0.1.119)** One past the head, with `terminalHidden` present and
    /// the incoming token at `tokenCount - 1` equal to the head's folded
    /// token, the result is an untrimmed copy at `head.nextPosition` whose
    /// install folds `terminalHidden` with the incoming token at `tokenCount`.
    func resumed(at tokenCount: Int, incomingTokens: [Int32]) -> NativeMTPDrafterPrefixSnapshot? {
        if tokenCount == head.nextPosition + 1 {
            guard let terminalHidden,
                  head.nextPosition > 0,
                  incomingTokens.indices.contains(tokenCount),
                  Int(incomingTokens[tokenCount - 1]) == head.foldedNextToken,
                  !head.cache.isEmpty,
                  head.cache.allSatisfy({ $0.offset == head.nextPosition })
            else { return nil }
            return NativeMTPDrafterPrefixSnapshot(
                cache: head.cache.map { $0.copy() },
                nextPosition: tokenCount,
                foldedNextToken: Int(incomingTokens[tokenCount]),
                boundaryHidden: terminalHidden
            )
        }
        guard tokenCount > 0, tokenCount <= head.nextPosition,
              let folded = foldedTokens[tokenCount],
              incomingTokens.indices.contains(tokenCount),
              Int(incomingTokens[tokenCount]) == folded,
              !head.cache.isEmpty,
              head.cache.allSatisfy({ $0.offset == head.nextPosition })
        else { return nil }
        let excess = head.nextPosition - tokenCount
        var caches: [KVCache] = []
        for layer in head.cache {
            let copy = layer.copy()
            if excess > 0 {
                guard copy.isTrimmable, copy.trim(excess) == excess else { return nil }
            }
            guard copy.offset == tokenCount else { return nil }
            caches.append(copy)
        }
        return NativeMTPDrafterPrefixSnapshot(cache: caches, nextPosition: tokenCount, foldedNextToken: folded)
    }
}

final class ConversationCacheLayers: @unchecked Sendable {
    let layers: [KVCache]
    let retainedPagedKVSequence: PagedKVRetainedSequence?
    /// Ascending by `tokenCount`; bounded to scaffold end, last turn start, and
    /// the covered reply end for hybrid recurrent reuse.
    let recurrentCheckpoints: [RecurrentStateCheckpoint]
    /// SPEC-024 FR-CI2a: a deep copy of every layer taken when prefill reached
    /// exactly the committed canonical tokens (a prompt prefix). Its layers may
    /// be rotating, pooled or recurrent and are never trimmed, so the entry
    /// serves only an incoming prompt that extends all of its tokens.
    let promptSnapshot: Bool
    /// SPEC-024-R005: the native-MTP head state at this prompt snapshot, when a
    /// native GLM-5-Next CB row published it. Nil for every other entry.
    let nativeMTPDrafter: NativeMTPDrafterPrefixSnapshot?
    /// SPEC-024-R005: a prompt snapshot a GLM-5-Next CB row took on the resume
    /// boundary chunk plan. Only such an entry may resume a CB row; a serial
    /// snapshot ran another chunk plan. False for every other entry.
    let resumeBoundaryPlan: Bool
    /// SPEC-048-R009 (0.1.118): the native-MTP head state a native hybrid CB
    /// row handed back with this retained paged-KV entry. Nil otherwise.
    let retainedNativeMTPDrafter: NativeMTPRetainedDrafter?
    private let discardRetainedPagedKVSequence: (@Sendable (PagedKVRetainedSequence, String) async -> Void)?

    init(
        _ layers: [KVCache],
        retainedPagedKVSequence: PagedKVRetainedSequence? = nil,
        discardRetainedPagedKVSequence: (@Sendable (PagedKVRetainedSequence, String) async -> Void)? = nil,
        recurrentCheckpoints: [RecurrentStateCheckpoint] = [],
        promptSnapshot: Bool = false,
        nativeMTPDrafter: NativeMTPDrafterPrefixSnapshot? = nil,
        resumeBoundaryPlan: Bool = false,
        retainedNativeMTPDrafter: NativeMTPRetainedDrafter? = nil
    ) {
        self.layers = layers
        self.retainedNativeMTPDrafter = retainedPagedKVSequence == nil ? nil : retainedNativeMTPDrafter
        self.retainedPagedKVSequence = retainedPagedKVSequence
        self.discardRetainedPagedKVSequence = discardRetainedPagedKVSequence
        self.recurrentCheckpoints = recurrentCheckpoints.sorted { $0.tokenCount < $1.tokenCount }
        self.promptSnapshot = promptSnapshot
        self.nativeMTPDrafter = promptSnapshot ? nativeMTPDrafter : nil
        self.resumeBoundaryPlan = promptSnapshot && resumeBoundaryPlan
    }

    static func hasRecurrentLayers(_ layers: [KVCache]) -> Bool {
        layers.contains { $0 is ArraysCache }
    }

    func discardRetainedPagedKV(conversationKey: String) async {
        guard let retainedPagedKVSequence, let discardRetainedPagedKVSequence else { return }
        await discardRetainedPagedKVSequence(retainedPagedKVSequence, conversationKey)
    }
}

final class ConversationCacheLease: @unchecked Sendable {
    let key: String
    let keyHash: String
    let incomingTokens: [Int32]
    let modelID: String
    let kvBits: Int?
    let reusableCache: ConversationCacheLayers?
    let cachedPromptTokens: Int
    let lcp: Int
    let trimBy: Int
    /// SPEC-037 FR-KVP8 stamping rule: the cold-tier store's live purge-generation
    /// high-watermark sampled at `begin()`, carried immutably into the disk
    /// snapshot at commit. 0 when no cold tier is active.
    let sampledPurgeGeneration: Int
    /// Within-process single-key purge counter for this key sampled at `begin()`.
    /// A `commit()` whose stamp is below the live value reinserts nothing.
    let localPurgeStamp: Int
    /// Within-process purge-all counter sampled at `begin()`. A `commit()` after a
    /// purge-all reinserts nothing.
    let globalPurgeStamp: Int
    let fleetGrant: FleetConversationCacheGrant?
    let originalStoredAt: Date?
    /// True when this hit reuses cold-tier-promoted layers (FR-KVP9). Advisory,
    /// used only for telemetry attribution.
    let promotedFromCold: Bool
    let reusableCanonicalPromptTokens: [Int32]?
    /// SPEC-038 AC-26 hybrid cached turn: the recurrent checkpoint a retained
    /// paged-KV hit resumes from (`cachedPromptTokens == tokenCount`). Nil for
    /// every other lease; the batched scheduler installs it into the row.
    let recurrentCheckpoint: RecurrentStateCheckpoint?
    /// SPEC-037 v0.2.8: the small-row route of the request holding the lease;
    /// an entry it commits carries it.
    let smallMRoute: SmallMRoute

    init(
        key: String,
        keyHash: String,
        incomingTokens: [Int32],
        modelID: String,
        kvBits: Int?,
        reusableCache: ConversationCacheLayers?,
        cachedPromptTokens: Int,
        lcp: Int,
        trimBy: Int,
        sampledPurgeGeneration: Int = 0,
        localPurgeStamp: Int = 0,
        globalPurgeStamp: Int = 0,
        promotedFromCold: Bool = false,
        reusableCanonicalPromptTokens: [Int32]? = nil,
        recurrentCheckpoint: RecurrentStateCheckpoint? = nil,
        fleetGrant: FleetConversationCacheGrant? = nil,
        originalStoredAt: Date? = nil,
        smallMRoute: SmallMRoute = SmallMRoute.processRoute
    ) {
        self.smallMRoute = smallMRoute
        self.key = key
        self.keyHash = keyHash
        self.incomingTokens = incomingTokens
        self.modelID = modelID
        self.kvBits = kvBits
        self.reusableCache = reusableCache
        self.cachedPromptTokens = cachedPromptTokens
        self.lcp = lcp
        self.trimBy = trimBy
        self.sampledPurgeGeneration = sampledPurgeGeneration
        self.localPurgeStamp = localPurgeStamp
        self.fleetGrant = fleetGrant
        self.originalStoredAt = originalStoredAt
        self.globalPurgeStamp = globalPurgeStamp
        self.promotedFromCold = promotedFromCold
        self.reusableCanonicalPromptTokens = reusableCanonicalPromptTokens
        self.recurrentCheckpoint = recurrentCheckpoint
    }
}

/// Opportunistic retention uses only memory left after full serving capacity.
/// Counting every tensor reference separately is conservative when snapshots share
/// immutable buffers. Pool buffers grow on demand: reserve full served rows, not
/// unused logical pool capacity; draft state is charged alongside target state.
final class ConversationCacheMemoryBudget: @unchecked Sendable {
    static let system = ConversationCacheMemoryBudget()
    private let lock = NSLock()
    private let probe: NativeMTPRoundSystemMemoryProbe
    private var contextTokens = 0
    private var slots = 0
    private var residentTokens = 0
    private var verifyBytes = 0
    private var bytesPerToken = 0
    private var fixedRowBytes = 0
    private var windowedBytesPerToken = 0
    private var windowTokens = 0
    private var pagedRows = true
    private var doublesRowStateForNativeHead = true

    init(probe: NativeMTPRoundSystemMemoryProbe = .system) {
        self.probe = probe
    }

    /// `pagedRows` is false whenever requests serve serially (no continuous-
    /// batching scheduler is attached, or the effective CB mode is `.off`):
    /// every row is then a serial cache whose sliding-window visits are rings
    /// that never hold more than their window.
    /// `doublesRowStateForNativeHead` reserves a second target-sized row state
    /// when `verifyBytes > 0` for target-topology-proportional native heads
    /// (such as GLM); small sliding-window DSpark heads (`inkling2_dspark_v1`)
    /// pass `false` so their verify window does not double target KV.
    func configure(maxContextTokens: Int, slots: Int, residentTokens: Int, verifyBytes: Int,
                   pagedRows: Bool = true, doublesRowStateForNativeHead: Bool = true) {
        lock.lock(); defer { lock.unlock() }
        self.contextTokens = max(0, maxContextTokens)
        self.slots = max(0, slots)
        self.residentTokens = max(0, residentTokens)
        self.verifyBytes = max(0, verifyBytes)
        self.pagedRows = pagedRows
        self.doublesRowStateForNativeHead = doublesRowStateForNativeHead
    }

    /// Hot residency never exceeds an eighth of physical memory (8 GiB at
    /// most). A thirty-second (1 GiB on 32 GB) evicted every agent-sized
    /// Inkling 2 Mini turn (#2542); headroom below still bounds it.
    static func retentionCap(physicalBytes: Int) -> Int {
        min(8 * 1024 * 1024 * 1024, max(0, physicalBytes) / 8)
    }

    /// Idle disk-staging allowance kept free beside hot residency: twice the
    /// per-direction staging tier cap below 64 GiB (256 MiB each), else the
    /// 1 GiB-per-direction baseline.
    static func idleStagingAllowance(physicalBytes: Int) -> Int {
        physicalBytes < 64 * 1024 * 1024 * 1024 ? 512 * 1024 * 1024 : 2 * 1024 * 1024 * 1024
    }

    /// Call only after the previous model's requests have drained and its hot
    /// entries have been purged. Geometry is conservative within one model
    /// generation; carrying its maxima into another family can disable reuse.
    func resetGeometryForModelChange() {
        lock.lock(); defer { lock.unlock() }
        bytesPerToken = 0
        fixedRowBytes = 0
        windowedBytesPerToken = 0
        windowTokens = 0
    }

    static func tensorBytes(_ layers: ConversationCacheLayers) -> Int {
        // `state` may expose only a valid-token slice; `innerState()` also
        // includes the cache's retained allocation padding (e.g. GLM latent).
        var arrays = layers.layers.flatMap { $0.innerState() }
        arrays += layers.recurrentCheckpoints.flatMap { $0.states.values.flatMap { $0 } }
        arrays += layers.nativeMTPDrafter?.cache.flatMap { $0.innerState() } ?? []
        arrays += layers.retainedNativeMTPDrafter?.head.cache.flatMap { $0.innerState() } ?? []
        arrays += layers.retainedNativeMTPDrafter?.terminalHidden.map { [$0] } ?? []
        return arrays.reduce(0) { saturatedAdd($0, $1.nbytes) }
    }

    struct Geometry {
        var fixedRowBytes = 0
        var bytesPerToken = 0
        /// Sliding-window attention: a serial `RotatingKVCache` row keeps at
        /// most `windowTokens` of it; a paged row keeps its history but never
        /// more than its resident token bound. Never charged per context token.
        var windowedBytesPerToken = 0
        var windowTokens = 0
    }

    /// GLM latent columns and pooled keys grow; raw indexer keys/gates do not.
    /// Reserve the maximum pending + rewind window even for a short seed, and
    /// one allocation step of latent padding. Only metadata is inspected.
    static func glmGeometry(
        latentBytesPerToken: Int, pooledBytesPerKey: Int,
        rawKeyBytesPerToken: Int, rawGateBytesPerToken: Int,
        kpool: Int, maxTrim: Int, step: Int
    ) -> Geometry {
        guard kpool > 0, maxTrim >= 0, step > 0 else {
            return Geometry(fixedRowBytes: Int.max, bytesPerToken: Int.max)
        }
        let rawCapacity = saturatedAdd(saturatedMultiply(kpool - 1, 2), maxTrim)
        let rawWidth = saturatedAdd(rawKeyBytesPerToken, rawGateBytesPerToken)
        let padding = saturatedMultiply(step - 1, latentBytesPerToken)
        let pooledDensity = pooledBytesPerKey / kpool + (pooledBytesPerKey % kpool == 0 ? 0 : 1)
        return Geometry(
            fixedRowBytes: saturatedAdd(padding, saturatedMultiply(rawCapacity, rawWidth)),
            bytesPerToken: saturatedAdd(latentBytesPerToken, pooledDensity))
    }

    func observe(geometry: Geometry) {
        lock.lock(); defer { lock.unlock() }
        fixedRowBytes = max(fixedRowBytes, geometry.fixedRowBytes)
        bytesPerToken = max(bytesPerToken, geometry.bytesPerToken)
        windowedBytesPerToken = max(windowedBytesPerToken, geometry.windowedBytesPerToken)
        windowTokens = max(windowTokens, geometry.windowTokens)
    }

    /// Leaf caches: a `CacheList` (an Inkling 2 visit's attention beside its
    /// convolution tails) is charged by its children, not as one opaque layer.
    private static func leaves(_ layers: [KVCache]) -> [KVCache] {
        layers.flatMap { layer -> [KVCache] in
            guard let list = layer as? CacheList else { return [layer] }
            var children: [KVCache] = []
            list.mapChildren { children.append($0); return $0 }
            return children
        }
    }

    private static func attentionWindow(of layer: KVCache) -> Int? {
        if let paged = layer as? PagedKVCache { return paged.attentionWindowTokens }
        if let ring = layer as? RotatingKVCache { return ring.maxSize }
        return nil
    }

    func observe(layers: ConversationCacheLayers, tokenCount: Int) {
        guard tokenCount > 0 else { return }
        var geometry = Geometry()
        let targetAndDraft = Self.leaves(layers.layers + (layers.nativeMTPDrafter?.cache ?? [])
            + (layers.retainedNativeMTPDrafter?.head.cache ?? []))
        for layer in targetAndDraft {
            let backing = layer.innerState().reduce(0) { Self.saturatedAdd($0, $1.nbytes) }
            let part: Geometry
            if layer is ArraysCache {
                part = Geometry(fixedRowBytes: backing)
            } else if let glm = layer as? GLM5NextAttentionCache {
                let state = glm.state
                func rowBytes(_ index: Int) -> Int {
                    let array = state[index]
                    return array.size > 0 && array.ndim == 3 && array.dim(1) > 0
                        ? array.nbytes / array.dim(1) : 0
                }
                let latentWidth = glm.offset > 0 ? state[0].nbytes / glm.offset : 0
                let pooledWidth = rowBytes(1)
                // A seed before the first full pool has only pending raw keys.
                // A pool-aligned seed may have only folded keys. Their widths
                // are identical; pooled width is a conservative fallback.
                let rawKeyWidth = max(rowBytes(2), rowBytes(4), pooledWidth)
                let rawGateWidth = max(rowBytes(3), rowBytes(5), pooledWidth)
                part = Self.glmGeometry(
                    latentBytesPerToken: latentWidth, pooledBytesPerKey: max(pooledWidth, rawKeyWidth),
                    rawKeyBytesPerToken: rawKeyWidth, rawGateBytesPerToken: rawGateWidth,
                    kpool: glm.kpool, maxTrim: glm.maxTrim, step: glm.step)
            } else if let window = Self.attentionWindow(of: layer), window > 0,
                      let keys = layer.state.first, keys.ndim == 4, keys.dim(2) > 0 {
                let logical = layer.state.reduce(0) { Self.saturatedAdd($0, $1.nbytes) }
                let stored = keys.dim(2)
                part = Geometry(
                    fixedRowBytes: max(0, backing - logical),
                    windowedBytesPerToken: logical / stored + (logical % stored == 0 ? 0 : 1),
                    windowTokens: window)
            } else {
                let logical = layer.state.reduce(0) { Self.saturatedAdd($0, $1.nbytes) }
                part = Geometry(
                    fixedRowBytes: max(0, backing - logical),
                    bytesPerToken: logical / tokenCount + (logical % tokenCount == 0 ? 0 : 1))
            }
            geometry.fixedRowBytes = Self.saturatedAdd(geometry.fixedRowBytes, part.fixedRowBytes)
            geometry.bytesPerToken = Self.saturatedAdd(geometry.bytesPerToken, part.bytesPerToken)
            geometry.windowedBytesPerToken = Self.saturatedAdd(
                geometry.windowedBytesPerToken, part.windowedBytesPerToken)
            geometry.windowTokens = max(geometry.windowTokens, part.windowTokens)
        }
        observe(geometry: geometry)
    }

    /// Preserve the idle disk-staging allowance while idle. Larger adaptive
    /// staging separately protects the full hot allowance before admitting a
    /// copy, using the current measured headroom below.
    func hotByteLimit() -> Int {
        availableRetentionBytes(stagingBytes: 0)
    }

    func admitsStaging(bytes: Int) -> Bool {
        guard bytes >= 0 else { return false }
        return availableRetentionBytes(stagingBytes: bytes) > 0
    }

    /// Per-direction disk staging headroom. Protect the full hot allowance as
    /// well as serving capacity, then split the remainder equally between the
    /// one aggregate writer and the one promotion. Never extrapolate a laptop's
    /// small staging allowance from a large Studio's physical memory.
    /// `creditingBytes` adds back memory the caller already holds for the
    /// staging being checked (a captured write snapshot's deep copy), so that
    /// copy is not charged against its own limit when re-measured at write.
    func stagingByteLimit(creditingBytes: Int = 0) -> Int {
        guard let measured = measuredHeadroom() else { return 0 }
        let headroom = (physical: measured.physical,
                        bytes: Self.saturatedAdd(measured.bytes, max(0, creditingBytes)))
        let hotAllowance = Self.retentionCap(physicalBytes: headroom.physical)
        guard headroom.bytes > hotAllowance else { return 0 }
        let tierCap = headroom.physical < 64 * 1024 * 1024 * 1024
            ? 256 * 1024 * 1024 : 4 * 1024 * 1024 * 1024
        return min(tierCap, headroom.physical / 32, (headroom.bytes - hotAllowance) / 2)
    }

    private func availableRetentionBytes(stagingBytes: Int) -> Int {
        guard let headroom = measuredHeadroom() else { return 0 }
        let additionalBytes = max(Self.idleStagingAllowance(physicalBytes: headroom.physical), stagingBytes)
        guard headroom.bytes > additionalBytes else { return 0 }
        return min(Self.retentionCap(physicalBytes: headroom.physical), headroom.bytes - additionalBytes)
    }

    /// Free-memory measurement after the system floor and all reachable rows,
    /// before either retention or disk staging. Unknown geometry fails closed.
    private func measuredHeadroom() -> (physical: Int, bytes: Int)? {
        guard let sample = probe.sample(), sample.physicalBytes > 0, sample.availableBytes >= 0 else { return nil }
        lock.lock()
        // The paged pool is a logical admission ceiling, not an eager allocation.
        // At most `slots` rows can grow to `contextTokens` concurrently. A larger
        // pool cannot create extra rows; retained entries are charged separately.
        // Keep full-row capacity even for a smaller pool (contiguous fallback),
        // and retain the pool bound when serving dimensions are not configured.
        let slotTokens = Self.saturatedMultiply(contextTokens, slots)
        // Rows that share a paged pool covering a full row are bounded by the
        // pool together; no row needs a contiguous fallback then (#2542).
        let poolBoundsRows = pagedRows && slots > 1 && contextTokens > 0 && residentTokens >= contextTokens
        let servedTokens = poolBoundsRows ? min(slotTokens, residentTokens) : slotTokens
        let poolTokens = servedTokens > 0 ? servedTokens : residentTokens
        // Before the first observed state, decline speculative allocations for a
        // configured serving runtime. Geometry seeding can establish the bound.
        let unknown = poolTokens > 0 && bytesPerToken == 0 && fixedRowBytes == 0 && windowedBytesPerToken == 0
        // A windowed row holds at most its window (serial ring) or its resident
        // bound (paged history), and never more than a full context row.
        // Without a scheduler every row is serial, so a ring holds its window.
        let windowedRowTokens = !pagedRows && windowTokens > 0
            ? min(contextTokens > 0 ? contextTokens : windowTokens, windowTokens)
            : (residentTokens > 0
                ? min(contextTokens > 0 ? contextTokens : residentTokens, max(windowTokens, residentTokens))
                : contextTokens)
        let windowedSlotTokens = Self.saturatedMultiply(windowedRowTokens, slots)
        let windowedTokens = servedTokens > 0
            ? (poolBoundsRows ? min(windowedSlotTokens, residentTokens) : windowedSlotTokens)
            : residentTokens
        let rowStateBytes = Self.saturatedAdd(
            Self.saturatedAdd(
                Self.saturatedMultiply(poolTokens, bytesPerToken), Self.saturatedMultiply(fixedRowBytes, slots)),
            Self.saturatedMultiply(windowedTokens, windowedBytesPerToken))
        // A load-time seed has only target state. The native head is strictly a
        // subset of GLM target topology; reserve another target-sized copy until
        // (and conservatively after) a complete snapshot is observed, except for
        // small sliding-window DSpark heads (`doublesRowStateForNativeHead == false`).
        let targetAndHeadBytes = (verifyBytes > 0 && doublesRowStateForNativeHead)
            ? Self.saturatedMultiply(rowStateBytes, 2)
            : rowStateBytes
        let servingBytes = Self.saturatedAdd(targetAndHeadBytes, verifyBytes)
        lock.unlock()
        guard !unknown else { return nil }
        let floor = sample.physicalBytes / 10 + (sample.physicalBytes % 10 == 0 ? 0 : 1)
        let servingWithSlack = Self.saturatedAdd(servingBytes, servingBytes / 20)
        let reserved = Self.saturatedAdd(floor, servingWithSlack)
        guard sample.availableBytes > reserved else { return nil }
        return (sample.physicalBytes, sample.availableBytes - reserved)
    }

    private static func saturatedAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : value
    }

    private static func saturatedMultiply(_ lhs: Int, _ rhs: Int) -> Int {
        let (value, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        return overflow ? Int.max : value
    }
}

/// Cumulative counters live on the cache actor; snapshots contain no tensors or keys.
struct ConversationCacheModelCounters: Sendable {
    var modelID: String
    var lookups: UInt64 = 0
    var hits: UInt64 = 0
    var cachedPromptTokens: UInt64 = 0
    var misses: [String: UInt64] = [:]
    var evictions: [String: UInt64] = [:]
    var coldSnapshotSkips: UInt64 = 0
    var diskHits: UInt64 = 0
    var diskWrites: UInt64 = 0
    var entries = 0
    var tokens = 0
    var bytes = 0
    var hotByteLimit = 0

    var jsonObject: [String: Any] {
        ["model_id": modelID, "lookups": lookups, "hits": hits,
         "cached_prompt_tokens": cachedPromptTokens, "misses": misses, "evictions": evictions,
         "cold_snapshot_skips": coldSnapshotSkips, "disk_hits": diskHits, "disk_writes": diskWrites,
         "entries": entries, "tokens": tokens, "bytes": bytes, "hot_byte_limit": hotByteLimit]
    }
}

struct ConversationCacheCountersSnapshot: Sendable {
    static let processID = UUID().uuidString.lowercased()
    var models: [ConversationCacheModelCounters] = []
    var jsonObject: [String: Any] {
        ["process_id": Self.processID, "models": models.map(\.jsonObject)]
    }
}

actor ConversationCache {
    static let lcpThreshold = 32

    struct Config: Sendable {
        let maxConversations: Int
        let maxTokens: Int
        let ttlSeconds: TimeInterval
        let prefixShareConfig: PrefixCacheShareConfig

        init(
            maxConversations: Int = 64,
            maxTokens: Int = 2_000_000,
            ttlSeconds: TimeInterval = 4_320 * 60,
            prefixShareConfig: PrefixCacheShareConfig = PrefixCacheShareConfig()
        ) {
            self.maxConversations = maxConversations
            self.maxTokens = maxTokens
            self.ttlSeconds = ttlSeconds
            self.prefixShareConfig = prefixShareConfig
        }

        static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Config {
            let shareAfter = Self.positiveInt(environment["MACPROVIDER_CACHE_SHARE_AFTER"]) ?? 5
            let sharedPools = Set(
                (environment["MACPROVIDER_SHARED_CACHE_POOL_IDS"] ?? "")
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
            return Config(
                maxConversations: Self.positiveInt(environment["MACPROVIDER_CONV_CACHE_MAX_CONVERSATIONS"]) ?? 64,
                maxTokens: Self.positiveInt(environment["MACPROVIDER_CONV_CACHE_MAX_TOKENS"]) ?? 2_000_000,
                ttlSeconds: TimeInterval(Self.positiveInt(environment["MACPROVIDER_CONV_CACHE_TTL_MINUTES"]) ?? 4_320) * 60,
                prefixShareConfig: PrefixCacheShareConfig(
                    shareAfterDistinctBuyers: shareAfter,
                    sharedPoolIDs: sharedPools
                )
            )
        }

        private static func positiveInt(_ value: String?) -> Int? {
            guard let value, let parsed = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)), parsed > 0 else {
                return nil
            }
            return parsed
        }
    }

    /// Per-request context governing threshold-based cross-buyer prefix sharing
    /// (Related: #2560 Track 3).
    ///
    /// Security invariants:
    /// - `buyerAccountHash` must be an authenticated buyer/account identity hash
    ///   (never a per-conversation key) so a single buyer cannot Sybil-promote a
    ///   prefix across `shareAfterDistinctBuyers`.
    /// - `isPrivacyClass` (SPEC-049) and `isRelayBlind` (SPEC-041) strictly
    ///   disable cross-buyer prefix sharing and never touch the tracker.
    struct PrefixShareContext: Sendable, Equatable {
        let buyerAccountHash: String?
        let isPrivacyClass: Bool
        let isRelayBlind: Bool
        let poolID: String?

        init(
            buyerAccountHash: String? = nil,
            isPrivacyClass: Bool,
            isRelayBlind: Bool,
            poolID: String? = nil
        ) {
            self.buyerAccountHash = buyerAccountHash
            self.isPrivacyClass = isPrivacyClass
            self.isRelayBlind = isRelayBlind
            self.poolID = poolID
        }
    }

    private struct Entry {
        var canonicalPromptTokens: [Int32]
        var kvCache: ConversationCacheLayers
        var modelID: String
        var kvBits: Int?
        var storedAt: Date
        var lastUsedAt: Date
        var tokenCount: Int
        /// SPEC-037 v0.2.8: the small-row route of the request that wrote it.
        var smallMRoute: SmallMRoute
    }

    private let config: Config
    private let prefixShareTracker: PrefixCacheShareTracker
    nonisolated let memoryBudget: ConversationCacheMemoryBudget
    private var entries: [String: Entry] = [:]
    private var busyKeys: Set<String> = []
    private var waiters: [String: [(id: UUID, continuation: CheckedContinuation<Void, Never>)]] = [:]

    /// SPEC-037 stage 5 — optional encrypted disk cold tier. Nil ⇒ the hot tier
    /// behaves byte-identically to today (FR-KVP1 non-gated-key invariant).
    private var coldTier: (any ConversationColdTier)?
    /// Within-process single-key purge generation (FR-KVP8 hot-lease fencing).
    private var localPurgeGen: [String: Int] = [:]
    /// Within-process purge-all generation.
    private var globalPurgeGen = 0
    private var counters: [String: ConversationCacheModelCounters] = [:]

    /// SPEC-018-R011: the owning runtime's reasoning history, purged with
    /// the conversations it belongs to.
    nonisolated let reasoningHistory: AssistantReasoningHistory

    init(config: Config = .fromEnvironment(), coldTier: (any ConversationColdTier)? = nil,
         memoryBudget: ConversationCacheMemoryBudget = ConversationCacheMemoryBudget(),
         reasoningHistory: AssistantReasoningHistory = AssistantReasoningHistory()) {
        self.config = config
        self.prefixShareTracker = PrefixCacheShareTracker(config: config.prefixShareConfig)
        self.memoryBudget = memoryBudget
        self.coldTier = coldTier
        self.reasoningHistory = reasoningHistory
    }

    /// Attach the cold tier after construction (the serve process activates the
    /// disk tier only once it holds the namespace lock, FR-KVP7).
    func attachColdTier(_ tier: any ConversationColdTier) {
        coldTier = tier
    }

    /// SPEC-038 FR-CB9 (v0.3.65): the hot entry a keyed turn could reuse at
    /// admission: its small-row route and the prompt tokens `begin` would
    /// reuse from it.
    struct StoredSmallMRoute: Sendable, Equatable {
        let route: SmallMRoute
        let reusableCachedTokens: Int
        /// The lease's handoff, for the admission AC-26 cached-hit fence
        /// (ModelRuntime.storedRouteCachedHitFenceReason): the facts
        /// `leaseHasUsableRetainedHandoff` and `leaseHasAttachablePromptSnapshot`
        /// read from the lease `begin` would return.
        var hasRetainedPagedKV = false
        var retainedCheckpointTokens: Int?
        var promptSnapshot = false
        var resumeBoundaryPlan = false
    }

    /// SPEC-038 FR-CB9 (v0.3.63, v0.3.65): the hot entry stored for
    /// `conversationKey`, read at admission so a keyed conversation's next
    /// turn can take the route its KV was written on. Nil when `begin` would
    /// not reuse the entry: no hot entry (an entry leased to an in-flight
    /// turn is not stored), an expired one, or any miss of `reusePlan`, the
    /// same predicate `begin` runs (model, KV bits, prefix, retained handoff,
    /// recurrent checkpoint, prompt snapshot and its resume boundary, window
    /// and trimmable layer classes), with the request's own
    /// `allowRetainedPagedKVHandoff` and `promptSnapshotResumeBoundaries`. An
    /// ordinary request is the only caller, so the native drafter check never
    /// applies. `fleetGrant` is checked as `begin` checks it. The caller
    /// applies the AC-26 cached-hit fence to the returned handoff facts
    /// (`ModelRuntime.storedRouteCachedHitFenceReason`, the same
    /// `cachedHitFenceReason` the lease path runs). What can still miss
    /// (logged `stored_route_stale`, one turn each): a trim underflow, an
    /// eviction or expiry before `begin`, and two turns of one key admitted
    /// before either begins (the second waits for the first and finds the
    /// entry it stored, or none). The cold tier
    /// is not read here: its lookup is disk I/O on the admission path, so a
    /// turn whose entry lives only on disk is admitted as if it had none.
    func storedSmallMRoute(
        conversationKey: String?, incomingTokens: [Int32], modelID: String, kvBits: Int?,
        allowRetainedPagedKVHandoff: Bool = true, promptSnapshotResumeBoundaries: [Int]? = nil,
        fleetGrant: FleetConversationCacheGrant? = nil, now: Date = Date()
    ) -> StoredSmallMRoute? {
        guard let key = conversationKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty,
              // `begin` returns no lease for an invalid grant or one for another key.
              fleetGrant.map({ $0.isValid && $0.conversationKey == key }) ?? true,
              let entry = entries[key],
              now.timeIntervalSince(entry.storedAt) <= config.ttlSeconds
        else {
            return nil
        }
        switch Self.reusePlan(
            entry: entry, incomingTokens: incomingTokens, modelID: modelID, kvBits: kvBits,
            smallMRoute: entry.smallMRoute, allowRetainedPagedKVHandoff: allowRetainedPagedKVHandoff,
            requireNativeMTPDrafterSnapshot: false, promptSnapshotResumeBoundaries: promptSnapshotResumeBoundaries
        ) {
        case .miss:
            return nil
        case let .reuse(_, reuseLength, _, retainedCheckpoint):
            return StoredSmallMRoute(
                route: entry.smallMRoute, reusableCachedTokens: min(reuseLength, incomingTokens.count),
                hasRetainedPagedKV: entry.kvCache.retainedPagedKVSequence != nil,
                retainedCheckpointTokens: retainedCheckpoint?.tokenCount,
                promptSnapshot: entry.kvCache.promptSnapshot, resumeBoundaryPlan: entry.kvCache.resumeBoundaryPlan)
        }
    }

    /// What `begin` would do with `entry` for this request, without touching
    /// it: the miss reason (and its log detail) or the reuse length and the
    /// recurrent checkpoint to restore. `begin` and the admission lookup
    /// (`storedSmallMRoute`, SPEC-038 FR-CB9 v0.3.65) both call it, so they
    /// cannot disagree. A trim underflow is only found by trimming, in `begin`.
    private enum ReusePlan {
        case miss(reason: String, detail: String)
        case reuse(lcp: Int, reuseLength: Int, restoreCheckpoint: RecurrentStateCheckpoint?,
                   retainedCheckpoint: RecurrentStateCheckpoint?)
    }

    private static func reusePlan(
        entry: Entry, incomingTokens: [Int32], modelID: String, kvBits: Int?, smallMRoute: SmallMRoute,
        allowRetainedPagedKVHandoff: Bool, requireNativeMTPDrafterSnapshot: Bool,
        promptSnapshotResumeBoundaries: [Int]?
    ) -> ReusePlan {
        guard entry.modelID == modelID else {
            return .miss(reason: "model_swap", detail: " stored_model=\(entry.modelID) incoming_model=\(modelID)")
        }
        guard entry.kvBits == kvBits else {
            return .miss(reason: "kvbits_swap", detail: "")
        }
        // SPEC-037 v0.2.8: KV written on one small-row route is a miss for a
        // request on the other, before the prefix predicate runs.
        guard entry.smallMRoute == smallMRoute else {
            return .miss(reason: "small_m_route_mismatch", detail: " stored_route=\(entry.smallMRoute.rawValue) incoming_route=\(smallMRoute.rawValue)")
        }

        let lcp = longestCommonPrefix(entry.canonicalPromptTokens, incomingTokens)
        guard lcp >= lcpThreshold else {
            return .miss(reason: "prefix_diverged", detail: " lcp=\(lcp) threshold=\(lcpThreshold)")
        }
        guard lcp < incomingTokens.count else {
            return .miss(reason: "nothing_new", detail: " lcp=\(lcp) prompt_tokens=\(incomingTokens.count)")
        }

        let retainedPagedKV = entry.kvCache.retainedPagedKVSequence != nil
        if retainedPagedKV && !allowRetainedPagedKVHandoff {
            return .miss(reason: "retained_paged_kv_requires_handoff", detail: "")
        }
        // Tokens of the stored prefix actually reused: `lcp`, or the chosen recurrent
        // checkpoint's length for a hybrid entry.
        var reuseLength = lcp
        var restoreCheckpoint: RecurrentStateCheckpoint?
        var retainedCheckpoint: RecurrentStateCheckpoint?
        if retainedPagedKV, !entry.kvCache.recurrentCheckpoints.isEmpty {
            // SPEC-038 AC-26 hybrid retained entry: its recurrent state is only
            // reusable at a checkpoint, so the hit resumes from the largest one
            // within the shared prefix. The scheduler's reattach trims the paged
            // attention KV to exactly that length.
            guard let checkpoint = selectRecurrentCheckpoint(entry.kvCache.recurrentCheckpoints, lcp: lcp) else {
                return .miss(reason: "recurrent_checkpoint_diverged", detail: " lcp=\(lcp) checkpoints=\(entry.kvCache.recurrentCheckpoints.map(\.tokenCount))")
            }
            reuseLength = checkpoint.tokenCount
            retainedCheckpoint = checkpoint
        }
        if !retainedPagedKV, entry.kvCache.promptSnapshot {
            // SPEC-024 FR-CI2a: a prompt snapshot is reused only by extension. Its
            // window, pool or recurrent layers cannot be rewound, so any prompt
            // that diverges inside the stored tokens misses.
            guard lcp == entry.canonicalPromptTokens.count else {
                return .miss(reason: "prompt_snapshot_diverged", detail: " lcp=\(lcp) snapshot_tokens=\(entry.canonicalPromptTokens.count)")
            }
            // SPEC-024-R005: a native-MTP row reuses a snapshot only together
            // with the MTP head state taken at it; otherwise it stays native
            // and prefills from zero (never an ordinary reselection).
            if requireNativeMTPDrafterSnapshot,
               entry.kvCache.nativeMTPDrafter?.restores(into: incomingTokens, at: lcp) != true {
                return .miss(reason: "prompt_snapshot_drafter_unavailable", detail: " snapshot_tokens=\(entry.canonicalPromptTokens.count)")
            }
            // SPEC-024-R005: a CB row resumes only a snapshot another CB row
            // took on the resume-boundary plan, and only on one of its own
            // prompt's boundaries, so the resumed and a cold prefill of this
            // prompt run the same chunks (bit-identical state).
            if let promptSnapshotResumeBoundaries,
               !entry.kvCache.resumeBoundaryPlan || !promptSnapshotResumeBoundaries.contains(lcp) {
                return .miss(reason: "prompt_snapshot_off_resume_boundary", detail: " snapshot_tokens=\(entry.canonicalPromptTokens.count)")
            }
        } else if !retainedPagedKV {
            // SPEC-024-R001: RotatingKVCache is trimmable only while offset < maxSize,
            // and even then trim is windowed — not full-prefix reuse. Reject the class
            // rather than treating a temporarily-trimmable rotating cache as a hit.
            if entry.kvCache.layers.contains(where: { $0 is RotatingKVCache }) {
                return .miss(reason: "rotating_window_cache", detail: "")
            }
            if !entry.kvCache.recurrentCheckpoints.isEmpty,
               ConversationCacheLayers.hasRecurrentLayers(entry.kvCache.layers) {
                guard let checkpoint = selectRecurrentCheckpoint(entry.kvCache.recurrentCheckpoints, lcp: lcp) else {
                    return .miss(reason: "recurrent_checkpoint_diverged", detail: " lcp=\(lcp) checkpoints=\(entry.kvCache.recurrentCheckpoints.map(\.tokenCount))")
                }
                let covered = entry.kvCache.layers.indices.allSatisfy { index in
                    let layer = entry.kvCache.layers[index]
                    return layer.isTrimmable || (layer is ArraysCache && checkpoint.states[index] != nil)
                }
                guard covered else {
                    return .miss(reason: "cache_not_trimmable", detail: "")
                }
                reuseLength = checkpoint.tokenCount
                restoreCheckpoint = checkpoint
            } else {
                guard entry.kvCache.layers.allSatisfy(\.isTrimmable) else {
                    return .miss(reason: "cache_not_trimmable", detail: "")
                }
            }
        }
        return .reuse(lcp: lcp, reuseLength: reuseLength, restoreCheckpoint: restoreCheckpoint,
                      retainedCheckpoint: retainedCheckpoint)
    }

    static let sharedPrefixMaxTokens = 512

    static func prefixTokenWindowHash(_ tokens: [Int32], maxTokens: Int = sharedPrefixMaxTokens) -> String? {
        guard tokens.count >= Self.lcpThreshold else { return nil }
        let count = min(tokens.count, maxTokens)
        var data = Data(capacity: count * MemoryLayout<Int32>.size)
        for idx in 0..<count {
            var le = tokens[idx].littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        let digest = SHA256.hash(data: data)
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Evaluates whether the leading `<= 512`-token prefix of `incomingTokens`
    /// is eligible for read-only cross-buyer prefix sharing.
    ///
    /// Fails closed (returns `nil`) when `buyerAccountHash` is absent/empty,
    /// when `isPrivacyClass` (SPEC-049) or `isRelayBlind` (SPEC-041) is true,
    /// or before `shareAfterDistinctBuyers` distinct authenticated buyer
    /// accounts have observed the prefix (unless opted in via a Trusted Pool).
    func resolveSharedPrefixKey(
        incomingTokens: [Int32],
        modelID: String,
        prefixShare: PrefixShareContext
    ) -> String? {
        guard !prefixShare.isPrivacyClass, !prefixShare.isRelayBlind else {
            return nil
        }
        guard let buyerAccountHash = prefixShare.buyerAccountHash?.trimmingCharacters(in: .whitespacesAndNewlines),
              !buyerAccountHash.isEmpty else {
            return nil
        }
        guard let prefixHash = Self.prefixTokenWindowHash(incomingTokens) else {
            return nil
        }
        guard prefixShareTracker.canSharePrefix(
            prefixHash: "\(modelID):\(prefixHash)",
            buyerKeyHash: buyerAccountHash,
            isPrivacyClass: prefixShare.isPrivacyClass,
            isRelayBlind: prefixShare.isRelayBlind,
            poolID: prefixShare.poolID
        ) else {
            return nil
        }
        return "shared-prefix:\(modelID):\(prefixHash)"
    }

    func begin(
        conversationKey: String?,
        incomingTokens: [Int32],
        modelID: String,
        kvBits: Int?,
        now: Date = Date(),
        cold: ConversationColdContext? = nil,
        allowRetainedPagedKVHandoff: Bool = false,
        fleetGrant: FleetConversationCacheGrant? = nil,
        requireNativeMTPDrafterSnapshot: Bool = false,
        promptSnapshotResumeBoundaries: [Int]? = nil,
        smallMRoute: SmallMRoute = SmallMRoute.processRoute,
        prefixShare: PrefixShareContext? = nil
    ) async -> ConversationCacheLease? {
        guard let key = conversationKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            return nil
        }
        // Per-buyer conversation keys are NEVER rewritten to a shared mutable
        // slot (prevents cross-buyer post-prefix leakage, multi-turn cache
        // clobbering, and concurrent-buyer serialization behind waitForTurn).
        // When an authenticated buyerAccountHash is supplied on non-privacy /
        // non-relay-blind traffic, record prefix popularity in the tracker.
        if fleetGrant == nil, let prefixShare {
            _ = resolveSharedPrefixKey(
                incomingTokens: incomingTokens,
                modelID: modelID,
                prefixShare: prefixShare
            )
        }
        func authorized() -> Bool {
            fleetGrant.map { $0.isValid && $0.conversationKey == key } ?? true
        }
        guard authorized() else { return nil }
        guard await waitForTurn(key) else { return nil }
        busyKeys.insert(key)
        guard authorized() else { releaseTurn(key); return nil }

        let keyHash = Self.keyHash(key)
        let expired = entries[key].map { now.timeIntervalSince($0.storedAt) > config.ttlSeconds } ?? false
        await sweepExpired(now: now)
        await enforceLimits()
        guard authorized() else { releaseTurn(key); return nil }

        // SPEC-037 FR-KVP8 — sample the purge stamps at lease acquisition. The
        // store high-watermark is stamped into any disk write; the local counters
        // fence a `commit()` racing a purge that lands before it.
        let localPurgeStamp = localPurgeGen[key] ?? 0
        let globalPurgeStamp = globalPurgeGen
        var sampledPurgeGeneration = 0
        let gated = (cold?.eligible ?? false) && coldTier != nil
        if gated, let coldTier {
            sampledPurgeGeneration = await coldTier.sampledPurgeGeneration(conversationKey: key)
        }
        guard authorized() else { releaseTurn(key); return nil }
        func stampedLease(
            reusableCache: ConversationCacheLayers?, cachedPromptTokens: Int, lcp: Int, trimBy: Int,
            promotedFromCold: Bool = false,
            reusableCanonicalPromptTokens: [Int32]? = nil,
            recurrentCheckpoint: RecurrentStateCheckpoint? = nil,
            originalStoredAt: Date? = nil
        ) -> ConversationCacheLease {
            ConversationCacheLease(
                key: key, keyHash: keyHash, incomingTokens: incomingTokens, modelID: modelID, kvBits: kvBits,
                reusableCache: reusableCache, cachedPromptTokens: cachedPromptTokens, lcp: lcp, trimBy: trimBy,
                sampledPurgeGeneration: sampledPurgeGeneration, localPurgeStamp: localPurgeStamp,
                globalPurgeStamp: globalPurgeStamp, promotedFromCold: promotedFromCold,
                reusableCanonicalPromptTokens: reusableCanonicalPromptTokens,
                recurrentCheckpoint: recurrentCheckpoint, fleetGrant: fleetGrant,
                originalStoredAt: originalStoredAt, smallMRoute: smallMRoute)
        }

        // Acquire a candidate entry from the hot tier, or — for a gated key that
        // missed hot — lazily promote a validated cold entry (FR-KVP9). A promoted
        // candidate is fed through the SAME predicate below (no second predicate).
        var entry: Entry
        var promotionCandidate: ColdPromotionCandidate?
        if let hot = entries.removeValue(forKey: key) {
            entry = hot
        } else if gated, let coldTier, let cold,
                  let candidate = await coldTier.promoteCandidate(conversationKey: key, identity: cold.identity) {
            // CRITICAL-1(d): `promoteCandidate` suspended this actor. Recheck the purge
            // stamps sampled at `begin()` — a single-key `purgeHot` or a `purgeAllHot` that
            // ran on this actor DURING the suspension bumped `localPurgeGen[key]` /
            // `globalPurgeGen`, revoking the state the store just promoted. A bumped stamp
            // ⇒ reject the candidate as a miss rather than seating layers the purge already
            // invalidated (defense in depth alongside the store's own post-decode re-fence).
            let promoFencedLocal = (localPurgeGen[key] ?? 0) > localPurgeStamp
            let promoFencedGlobal = globalPurgeGen > globalPurgeStamp
            if promoFencedLocal || promoFencedGlobal || !authorized() {
                await coldTier.finishPromotion(candidate, accepted: false, rejectionReason: "purged_during_promotion")
                recordMiss(modelID: modelID, reason: "purged_during_promotion")
                log("event=conv_cache action=miss key_hash=\(keyHash) reason=purged_during_promotion")
                return stampedLease(reusableCache: nil, cachedPromptTokens: 0, lcp: 0, trimBy: 0)
            }
            promotionCandidate = candidate
            // A restore changes residency, not the original reuse deadline.
            let createdAt = candidate.createdAtMillis.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? now
            let deadlineBound = candidate.eligibleUntilMillis.map {
                Date(timeIntervalSince1970: Double($0) / 1000).addingTimeInterval(-config.ttlSeconds)
            } ?? createdAt
            let originalStoredAt = min(createdAt, deadlineBound)
            guard now.timeIntervalSince(originalStoredAt) <= config.ttlSeconds else {
                recordMiss(modelID: modelID, reason: "ttl")
                await coldTier.finishPromotion(candidate, accepted: false, rejectionReason: "expired_during_promotion")
                return stampedLease(reusableCache: nil, cachedPromptTokens: 0, lcp: 0, trimBy: 0)
            }
            entry = Entry(
                canonicalPromptTokens: candidate.canonicalTokens,
                kvCache: candidate.layers,
                modelID: modelID,
                kvBits: kvBits,
                storedAt: originalStoredAt,
                lastUsedAt: now,
                tokenCount: candidate.canonicalTokens.count,
                // The tier promotes only an envelope of this request's class.
                smallMRoute: smallMRoute)
            log("event=conv_cache action=promote key_hash=\(keyHash) canonical_tokens=\(candidate.canonicalTokens.count)")
        } else {
            // FR-KVP12: a gated request whose live identity is unavailable emits
            // disk_miss_identity_unavailable on this cold-read attempt (hot missed)
            // before failing safe to a normal miss — no silent no-op, no promotion.
            if let coldTier, let cold, cold.identityUnavailableReason != nil {
                await coldTier.noteReadIdentityUnavailable(conversationKey: key)
            }
            recordMiss(modelID: modelID, reason: expired ? "ttl" : "cold_start")
            log("event=conv_cache action=miss key_hash=\(keyHash) reason=cold_start")
            return stampedLease(reusableCache: nil, cachedPromptTokens: 0, lcp: 0, trimBy: 0)
        }

        // Predicate miss on a promoted candidate is `disk_promote_rejected` (§5
        // row 25); on a resident hot candidate it is the shipped hot miss.
        func predicateMiss(_ reason: String) async -> ConversationCacheLease {
            recordMiss(modelID: modelID, reason: reason)
            if let promotionCandidate {
                await coldTier?.finishPromotion(promotionCandidate, accepted: false, rejectionReason: reason)
            }
            await entry.kvCache.discardRetainedPagedKV(conversationKey: key)
            return stampedLease(reusableCache: nil, cachedPromptTokens: 0, lcp: 0, trimBy: 0)
        }

        let reuseLength: Int
        let restoreCheckpoint: RecurrentStateCheckpoint?
        let retainedCheckpoint: RecurrentStateCheckpoint?
        let lcp: Int
        switch Self.reusePlan(
            entry: entry, incomingTokens: incomingTokens, modelID: modelID, kvBits: kvBits, smallMRoute: smallMRoute,
            allowRetainedPagedKVHandoff: allowRetainedPagedKVHandoff,
            requireNativeMTPDrafterSnapshot: requireNativeMTPDrafterSnapshot,
            promptSnapshotResumeBoundaries: promptSnapshotResumeBoundaries
        ) {
        case let .miss(reason, detail):
            log("event=conv_cache action=miss key_hash=\(keyHash) reason=\(reason)\(detail)")
            return await predicateMiss(reason)
        case let .reuse(planLCP, planReuseLength, planRestore, planRetained):
            lcp = planLCP
            reuseLength = planReuseLength
            restoreCheckpoint = planRestore
            retainedCheckpoint = planRetained
        }
        let retainedPagedKV = entry.kvCache.retainedPagedKVSequence != nil
        let trimBy = entry.canonicalPromptTokens.count - reuseLength
        if trimBy > 0 && !retainedPagedKV {
            for layer in entry.kvCache.layers where layer.isTrimmable || restoreCheckpoint == nil {
                let trimmed = layer.trim(trimBy)
                if trimmed != trimBy {
                    log("event=conv_cache action=miss key_hash=\(keyHash) reason=trim_underflow requested=\(trimBy) actual=\(trimmed)")
                    return await predicateMiss("trim_underflow")
                }
            }
        }
        if let restoreCheckpoint {
            for (index, state) in restoreCheckpoint.states where entry.kvCache.layers.indices.contains(index) {
                (entry.kvCache.layers[index] as? ArraysCache)?.state = state
            }
        }
        entry.lastUsedAt = now
        if let promotionCandidate {
            await coldTier?.finishPromotion(promotionCandidate, accepted: true, rejectionReason: nil)
        }
        guard authorized(),
              (localPurgeGen[key] ?? 0) == localPurgeStamp,
              globalPurgeGen == globalPurgeStamp else {
            await entry.kvCache.discardRetainedPagedKV(conversationKey: key)
            releaseTurn(key)
            return nil
        }
        updateCounters(modelID: modelID) {
            Self.increment(&$0.lookups)
            Self.increment(&$0.hits)
            Self.increment(&$0.cachedPromptTokens, by: UInt64(min(reuseLength, incomingTokens.count)))
            if promotionCandidate != nil { Self.increment(&$0.diskHits) }
        }
        let stats = currentStats()
        let checkpointField = (restoreCheckpoint ?? retainedCheckpoint).map { " recurrent_checkpoint=\($0.tokenCount)" }
            ?? (entry.kvCache.promptSnapshot ? " prompt_snapshot=true" : "")
        log("event=conv_cache action=hit key_hash=\(keyHash) cached_prompt_tokens=\(reuseLength) prompt_tokens=\(incomingTokens.count) lcp=\(lcp) trim_by=\(trimBy)\(checkpointField) conv_cache_entries=\(stats.entries) conv_cache_tokens=\(stats.tokens)")
        return stampedLease(
            reusableCache: entry.kvCache,
            cachedPromptTokens: min(reuseLength, incomingTokens.count),
            lcp: reuseLength,
            trimBy: trimBy,
            promotedFromCold: promotionCandidate != nil,
            reusableCanonicalPromptTokens: Array(entry.canonicalPromptTokens.prefix(reuseLength)),
            recurrentCheckpoint: retainedCheckpoint, originalStoredAt: entry.storedAt)
    }

    /// `isCancelled` is the request's own cancel signal (SPEC-001-R013): a request
    /// cancelled before its entry is inserted publishes nothing. It is checked
    /// with the purge fence, the second time with no suspension before insertion.
    func commit(
        _ lease: ConversationCacheLease, cache: ConversationCacheLayers, fullTokens: [Int32], now: Date = Date(),
        cold: ConversationColdContext? = nil, isCancelled: @Sendable () -> Bool = { false }
    ) async {
        // SPEC-037 FR-KVP8 — a `commit()` whose stamps predate a purge that landed
        // during the request reinserts nothing (neither RAM nor disk).
        guard !Task.isCancelled, !isCancelled(), !isFenced(lease) else {
            log("event=conv_cache action=commit_fenced key_hash=\(lease.keyHash)")
            await cache.discardRetainedPagedKV(conversationKey: lease.key)
            releaseTurn(lease.key)
            return
        }
        let checkpointTokenCounts = cache.recurrentCheckpoints.map(\.tokenCount)
        guard checkpointTokenCounts.allSatisfy({ $0 <= fullTokens.count }) else {
            log("event=conv_cache action=commit_rejected key_hash=\(lease.keyHash) reason=recurrent_checkpoint_beyond_canonical_tokens tokens=\(fullTokens.count) checkpoints=\(checkpointTokenCounts)")
            await cache.discardRetainedPagedKV(conversationKey: lease.key)
            releaseTurn(lease.key)
            return
        }

        if let old = entries.removeValue(forKey: lease.key),
           old.kvCache.retainedPagedKVSequence?.handle != cache.retainedPagedKVSequence?.handle {
            await old.kvCache.discardRetainedPagedKV(conversationKey: lease.key)
        }
        guard !Task.isCancelled, !isCancelled(), !isFenced(lease) else {
            log("event=conv_cache action=commit_fenced key_hash=\(lease.keyHash)")
            await cache.discardRetainedPagedKV(conversationKey: lease.key)
            releaseTurn(lease.key)
            return
        }
        memoryBudget.observe(layers: cache, tokenCount: fullTokens.count)
        entries[lease.key] = Entry(
            canonicalPromptTokens: fullTokens,
            kvCache: cache,
            modelID: lease.modelID,
            kvBits: lease.kvBits,
            storedAt: now,
            lastUsedAt: now,
            tokenCount: fullTokens.count,
            smallMRoute: lease.smallMRoute
        )
        await enforceLimits()
        guard !Task.isCancelled, !isFenced(lease) else {
            log("event=conv_cache action=commit_fenced key_hash=\(lease.keyHash)")
            if let current = entries[lease.key], current.kvCache === cache {
                entries.removeValue(forKey: lease.key)
                await current.kvCache.discardRetainedPagedKV(conversationKey: lease.key)
            }
            releaseTurn(lease.key)
            return
        }

        // SPEC-037 FR-KVP3 — snapshot-at-commit while the lease is still held: the
        // synchronous deep copy is the only hot-path cost; the disk write is
        // deferred so the hot commit never blocks on I/O.
        if let coldTier, let cold, cold.eligible,
           let snapshot = coldTier.captureSnapshot(
               conversationKey: lease.key, layers: cache, fullTokens: fullTokens,
               sampledPurgeGeneration: lease.sampledPurgeGeneration, identity: cold.identity,
               nowMillis: Int(now.timeIntervalSince1970 * 1000)) {
            // The adapter owns the persist Task (one pending per index, purge-all
            // cancellation, bounded shutdown drain). Non-blocking (CRITICAL-2/HIGH-5).
            var observedSnapshot = snapshot
            // Capture only identity: the lease can retain live GPU cache arrays.
            let persistedModelID = lease.modelID
            observedSnapshot.onPersisted = { [weak self] in
                await self?.recordDiskWrite(modelID: persistedModelID)
            }
            coldTier.enqueuePersist(observedSnapshot)
        } else if let coldTier, let cold, cold.identityUnavailableReason != nil {
            // FR-KVP12: a gated commit whose live identity is unavailable emits
            // disk_write_skipped(identity_unavailable) before failing safe to skip.
            updateCounters(modelID: lease.modelID) { Self.increment(&$0.coldSnapshotSkips) }
            await coldTier.noteWriteSkippedIdentityUnavailable(conversationKey: lease.key)
        } else if coldTier == nil {
            updateCounters(modelID: lease.modelID) { Self.increment(&$0.coldSnapshotSkips) }
            log("event=conv_cache action=cold_unattached key_hash=\(lease.keyHash)")
        } else if let cold, !cold.eligible {
            updateCounters(modelID: lease.modelID) { Self.increment(&$0.coldSnapshotSkips) }
            log("event=conv_cache action=cold_ineligible key_hash=\(lease.keyHash) gated_identity_missing=\(cold.identityUnavailableReason != nil)")
        } else {
            updateCounters(modelID: lease.modelID) { Self.increment(&$0.coldSnapshotSkips) }
            log("event=conv_cache action=cold_snapshot_skipped key_hash=\(lease.keyHash)")
        }
        releaseTurn(lease.key)
    }

    // MARK: - SPEC-037 FR-KVP8 hot-tier purge callbacks (wired from KVDiskTier)

    /// Remove the matching hot entry, cancel any queued/in-flight cold-tier persist
    /// for the key, and bump the within-process single-key purge generation so any
    /// outstanding lease's `commit()` reinserts nothing. Returns whether the hot tier
    /// held live state (a resident entry OR a pending persist) so the store's purge
    /// path never no-ops a purge that had hot/pending state (FR-KVP8 (a)).
    @discardableResult
    func purgeHot(conversationKey: String) async -> Bool {
        // Key on the trimmed form so a purge matches `begin()`'s entry keying.
        let key = conversationKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }
        // SPEC-018-R011: restored reasoning goes with the conversation.
        reasoningHistory.purge(conversationKey: key)
        localPurgeGen[key, default: 0] += 1
        let removed = entries.removeValue(forKey: key)
        if let removed { recordEviction(modelID: removed.modelID, reason: "purge") }
        await removed?.kvCache.discardRetainedPagedKV(conversationKey: key)
        let hadHot = removed != nil
        let hadPending = await coldTier?.cancelPendingPersist(conversationKey: key) ?? false
        return hadHot || hadPending
    }

    /// Clear every hot entry and invalidate every outstanding lease's pending
    /// commit (purge-all / epoch rotation, FR-KVP8). Also cancels queued cold-tier
    /// persist work so no pre-rotation snapshot publishes into the new epoch
    /// (CRITICAL-2).
    func purgeAllHot() async {
        reasoningHistory.removeAll()
        globalPurgeGen += 1
        let removed = entries
        entries.removeAll()
        for (key, entry) in removed {
            recordEviction(modelID: entry.modelID, reason: "purge_all")
            await entry.kvCache.discardRetainedPagedKV(conversationKey: key)
        }
        await coldTier?.cancelPendingPersists()
    }

    /// Drain queued cold-tier persist work on graceful shutdown (HIGH-5).
    func drainColdWrites(timeoutSeconds: Int) async {
        await coldTier?.drainPendingPersists(timeoutSeconds: timeoutSeconds)
    }

    /// `reason` names why a turn that held a lease publishes nothing; the
    /// line it logs is the only trace of an otherwise silent abort.
    func abort(_ lease: ConversationCacheLease, reason: String? = nil) async {
        if let reason {
            log("event=conv_cache action=abort key_hash=\(lease.keyHash) reason=\(reason)")
        }
        await lease.reusableCache?.discardRetainedPagedKV(conversationKey: lease.key)
        releaseTurn(lease.key)
    }

    /// SPEC-001-R013 (v1.9.50): a continuous-batching row cut or cancelled
    /// during decode keeps the prompt snapshot it captured when prefill reached
    /// it, instead of losing the conversation's whole entry. The snapshot is a
    /// deep copy taken before decode, so no state that was mid-write is
    /// published; only the uncommitted decode tail is dropped. The request's
    /// own cancel is the reason this runs, so unlike `commit` it does not
    /// refuse a cancelled task; purge fences still apply. Anything but an
    /// unretained prompt snapshot over a prefix of the leased prompt is an
    /// ordinary abort.
    func keepPromptSnapshotAfterCancel(
        _ lease: ConversationCacheLease, snapshot: ConversationCacheLayers, snapshotTokens: [Int32], now: Date = Date()
    ) async {
        await lease.reusableCache?.discardRetainedPagedKV(conversationKey: lease.key)
        defer { releaseTurn(lease.key) }
        guard snapshot.promptSnapshot,
              snapshot.retainedPagedKVSequence == nil,
              snapshotTokens.count >= Self.lcpThreshold,
              snapshotTokens.count < lease.incomingTokens.count,
              lease.incomingTokens.starts(with: snapshotTokens)
        else {
            log("event=conv_cache action=cancel_snapshot_rejected key_hash=\(lease.keyHash) tokens=\(snapshotTokens.count)")
            return
        }
        guard !isFenced(lease) else {
            log("event=conv_cache action=cancel_snapshot_fenced key_hash=\(lease.keyHash)")
            return
        }
        if let old = entries.removeValue(forKey: lease.key) {
            await old.kvCache.discardRetainedPagedKV(conversationKey: lease.key)
        }
        memoryBudget.observe(layers: snapshot, tokenCount: snapshotTokens.count)
        entries[lease.key] = Entry(
            canonicalPromptTokens: snapshotTokens,
            kvCache: snapshot,
            modelID: lease.modelID,
            kvBits: lease.kvBits,
            storedAt: now,
            lastUsedAt: now,
            tokenCount: snapshotTokens.count,
            smallMRoute: lease.smallMRoute
        )
        await enforceLimits()
        if isFenced(lease), let current = entries[lease.key], current.kvCache === snapshot {
            entries.removeValue(forKey: lease.key)
            log("event=conv_cache action=cancel_snapshot_fenced key_hash=\(lease.keyHash)")
            return
        }
        log("event=conv_cache action=cancel_kept_prompt_snapshot key_hash=\(lease.keyHash) tokens=\(snapshotTokens.count)")
    }

    /// A retained paged-KV entry (including a hybrid one with recurrent
    /// checkpoints) cannot serve the serial path, so it is discarded here and the
    /// serial request misses; only a serial-format entry is put back.
    func abortForSerialFallback(_ lease: ConversationCacheLease, now: Date = Date()) async {
        defer { releaseTurn(lease.key) }
        guard let reusableCache = lease.reusableCache,
              reusableCache.retainedPagedKVSequence == nil,
              lease.cachedPromptTokens > 0,
              let reusableCanonicalPromptTokens = lease.reusableCanonicalPromptTokens
        else {
            await lease.reusableCache?.discardRetainedPagedKV(conversationKey: lease.key)
            return
        }
        guard !isFenced(lease) else {
            log("event=conv_cache action=serial_fallback_fenced key_hash=\(lease.keyHash)")
            return
        }
        entries[lease.key] = Entry(
            canonicalPromptTokens: reusableCanonicalPromptTokens,
            kvCache: reusableCache,
            modelID: lease.modelID,
            kvBits: lease.kvBits,
            storedAt: lease.originalStoredAt ?? now,
            lastUsedAt: now,
            tokenCount: reusableCanonicalPromptTokens.count,
            smallMRoute: lease.smallMRoute
        )
        await enforceLimits()
        if isFenced(lease), let current = entries[lease.key], current.kvCache === reusableCache {
            entries.removeValue(forKey: lease.key)
            log("event=conv_cache action=serial_fallback_fenced key_hash=\(lease.keyHash)")
        }
    }

    func snapshotStats() -> (entries: Int, tokens: Int) {
        currentStats()
    }

    /// Test-only: the resident entry's ledger length, per-layer offsets and
    /// cache classes for one key (#965 ledger checks).
    func entryLedgerForTest(conversationKey: String) -> (tokens: Int, offsets: [Int], classes: [String])? {
        entries[conversationKey].map { entry in
            (entry.canonicalPromptTokens.count, entry.kvCache.layers.map(\.offset),
             entry.kvCache.layers.map { String(describing: type(of: $0)) })
        }
    }

    /// One actor turn copies counters and gauges without evaluating MLX arrays.
    func countersSnapshot() -> ConversationCacheCountersSnapshot {
        var models = counters
        let limit = memoryBudget.hotByteLimit()
        for entry in entries.values {
            var model = models[entry.modelID] ?? ConversationCacheModelCounters(modelID: entry.modelID)
            model.entries += 1
            model.tokens += entry.tokenCount
            let tensorBytes = ConversationCacheMemoryBudget.tensorBytes(entry.kvCache)
            let (tokenBytes, overflow) = entry.canonicalPromptTokens.count.multipliedReportingOverflow(by: MemoryLayout<Int32>.stride)
            let (entryBytes, entryOverflow) = tensorBytes.addingReportingOverflow(tokenBytes)
            let (total, totalOverflow) = model.bytes.addingReportingOverflow(entryBytes)
            model.bytes = overflow || entryOverflow || totalOverflow ? Int.max : total
            models[entry.modelID] = model
        }
        return ConversationCacheCountersSnapshot(models: models.keys.sorted().map {
            var model = models[$0]!
            model.hotByteLimit = limit
            return model
        })
    }

    private static func increment(_ value: inout UInt64, by amount: UInt64 = 1) {
        let (sum, overflow) = value.addingReportingOverflow(amount)
        value = overflow ? UInt64.max : sum
    }

    private func updateCounters(modelID: String, _ update: (inout ConversationCacheModelCounters) -> Void) {
        var model = counters[modelID] ?? ConversationCacheModelCounters(modelID: modelID)
        update(&model)
        counters[modelID] = model
    }

    private func recordMiss(modelID: String, reason: String) {
        updateCounters(modelID: modelID) {
            Self.increment(&$0.lookups)
            Self.increment(&$0.misses[reason, default: 0])
        }
    }

    private func recordEviction(modelID: String, reason: String) {
        updateCounters(modelID: modelID) { Self.increment(&$0.evictions[reason, default: 0]) }
    }

    private func recordDiskWrite(modelID: String) {
        updateCounters(modelID: modelID) { Self.increment(&$0.diskWrites) }
    }

    /// The largest checkpoint the incoming prompt still shares (`tokenCount <= lcp`).
    static func selectRecurrentCheckpoint(_ checkpoints: [RecurrentStateCheckpoint], lcp: Int) -> RecurrentStateCheckpoint? {
        checkpoints
            .filter { $0.tokenCount >= lcpThreshold && $0.tokenCount <= lcp }
            .max { $0.tokenCount < $1.tokenCount }
    }

    /// Recurrent-state prefill checkpoint positions for a ChatML prompt on a
    /// hybrid model, ascending, deduplicated, each `>= lcpThreshold`:
    /// - C1: the first `<|im_start|>` that opens a `user` turn — the end of the
    ///   system/tools scaffold that gateway auto-prefix keys hash, so a new
    ///   conversation under a shared key still reuses it.
    /// - C2: the last `<|im_start|>` — the history the next turn repeats; the
    ///   generation prompt and re-rendered assistant turn after it may differ.
    /// The reply-end checkpoint is captured after decode because it is outside
    /// the rendered prompt this helper inspects.
    /// The role is detected by decoding up to three tokens after the marker and
    /// requiring the text to start with `user\n`, which is independent of how the
    /// tokenizer splits `user` and the newline.
    static func recurrentCheckpointPositions(
        promptTokenIds: [Int32],
        imStartTokenID: Int32?,
        hybrid: Bool,
        decode: ([Int]) -> String
    ) -> [Int] {
        guard hybrid, let imStartTokenID else { return [] }
        let starts = promptTokenIds.indices.filter { promptTokenIds[$0] == imStartTokenID }
        guard let last = starts.last else { return [] }
        let firstUser = starts.first { index in
            let roleTokens = promptTokenIds[(index + 1)..<min(index + 4, promptTokenIds.count)].map(Int.init)
            return decode(roleTokens).hasPrefix("user\n")
        }
        return Array(Set([firstUser, last].compactMap { $0 }.filter { $0 >= lcpThreshold })).sorted()
    }

    static func longestCommonPrefix(_ lhs: [Int32], _ rhs: [Int32]) -> Int {
        let limit = min(lhs.count, rhs.count)
        var index = 0
        while index < limit, lhs[index] == rhs[index] {
            index += 1
        }
        return index
    }

    /// False when the waiting task is cancelled while the key is still busy
    /// (SPEC-001-R013): a cancelled request stops waiting for another
    /// request's turn and takes no lease. A waiter that `releaseTurn` resumed
    /// takes the free turn even if cancelled, so the turn is never lost.
    private func waitForTurn(_ key: String) async -> Bool {
        while busyKeys.contains(key) {
            if Task.isCancelled { return false }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume()
                    } else {
                        waiters[key, default: []].append((id, continuation))
                    }
                }
            } onCancel: {
                Task { await self.cancelTurnWaiter(key: key, id: id) }
            }
        }
        return true
    }

    private func cancelTurnWaiter(key: String, id: UUID) {
        guard var keyWaiters = waiters[key],
              let index = keyWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = keyWaiters.remove(at: index)
        waiters[key] = keyWaiters.isEmpty ? nil : keyWaiters
        waiter.continuation.resume()
    }

    private func releaseTurn(_ key: String) {
        busyKeys.remove(key)
        guard var keyWaiters = waiters[key], !keyWaiters.isEmpty else {
            waiters.removeValue(forKey: key)
            return
        }
        let next = keyWaiters.removeFirst()
        waiters[key] = keyWaiters.isEmpty ? nil : keyWaiters
        next.continuation.resume()
    }

    private func sweepExpired(now: Date) async {
        let expired = entries.compactMap { key, entry -> (String, Entry)? in
            now.timeIntervalSince(entry.storedAt) > config.ttlSeconds ? (key, entry) : nil
        }
        for (key, entry) in expired {
            guard let current = entries[key], current.kvCache === entry.kvCache else { continue }
            entries.removeValue(forKey: key)
            recordEviction(modelID: entry.modelID, reason: "ttl")
            await entry.kvCache.discardRetainedPagedKV(conversationKey: key)
            log("event=conv_cache action=evict key_hash=\(Self.keyHash(key)) reason=ttl_\(Int(config.ttlSeconds / 60))min")
        }
    }

    private func enforceLimits() async {
        while entries.count > config.maxConversations || currentStats().tokens > config.maxTokens
            || residentBytes() > memoryBudget.hotByteLimit() {
            guard let victim = entries.min(by: { lhs, rhs in
                if lhs.value.lastUsedAt != rhs.value.lastUsedAt {
                    return lhs.value.lastUsedAt < rhs.value.lastUsedAt
                }
                if lhs.value.tokenCount != rhs.value.tokenCount {
                    return lhs.value.tokenCount < rhs.value.tokenCount
                }
                return lhs.key < rhs.key
            })?.key else {
                return
            }
            let reason = entries.count > config.maxConversations ? "lru_count_limit"
                : (currentStats().tokens > config.maxTokens ? "lru_token_limit" : "lru_byte_limit")
            let evicted = entries.removeValue(forKey: victim)
            if let evicted { recordEviction(modelID: evicted.modelID, reason: reason) }
            await evicted?.kvCache.discardRetainedPagedKV(conversationKey: victim)
            log("event=conv_cache action=evict key_hash=\(Self.keyHash(victim)) reason=\(reason)")
        }
    }

    /// SPEC-038 FR-CB17 (v0.3.68): evicts one idle (not currently leased) hot
    /// entry holding a retained paged-KV sequence in deterministic LRU order
    /// and discards its retained blocks so the paged-KV pool can reclaim them
    /// under capacity pressure. Returns `true` if a retained entry was evicted.
    func evictOldestIdleRetainedPagedKV(excludingKeys: Set<String> = []) async -> Bool {
        let candidates = entries.filter { key, entry in
            !busyKeys.contains(key)
                && !excludingKeys.contains(key)
                && entry.kvCache.retainedPagedKVSequence != nil
        }
        guard let victim = candidates.min(by: { lhs, rhs in
            if lhs.value.lastUsedAt != rhs.value.lastUsedAt {
                return lhs.value.lastUsedAt < rhs.value.lastUsedAt
            }
            if lhs.value.tokenCount != rhs.value.tokenCount {
                return lhs.value.tokenCount < rhs.value.tokenCount
            }
            return lhs.key < rhs.key
        })?.key else {
            return false
        }
        guard let evicted = entries.removeValue(forKey: victim) else {
            return false
        }
        recordEviction(modelID: evicted.modelID, reason: "paged_pool_pressure")
        await evicted.kvCache.discardRetainedPagedKV(conversationKey: victim)
        log("event=conv_cache action=evict key_hash=\(Self.keyHash(victim)) reason=paged_pool_pressure")
        return true
    }

    private func residentBytes() -> Int {
        entries.values.reduce(0) { total, entry in
            let tensors = ConversationCacheMemoryBudget.tensorBytes(entry.kvCache)
            let (tokenBytes, tokenOverflow) = entry.canonicalPromptTokens.count.multipliedReportingOverflow(by: MemoryLayout<Int32>.stride)
            let (entryBytes, entryOverflow) = tensors.addingReportingOverflow(tokenBytes)
            if tokenOverflow || entryOverflow { return Int.max }
            let (bytes, overflow) = total.addingReportingOverflow(entryBytes)
            return overflow ? Int.max : bytes
        }
    }

    private func currentStats() -> (entries: Int, tokens: Int) {
        (entries.count, entries.values.reduce(0) { $0 + $1.tokenCount })
    }

    private func isFenced(_ lease: ConversationCacheLease) -> Bool {
        (lease.fleetGrant.map { !$0.isValid } ?? false) ||
            (localPurgeGen[lease.key] ?? 0) > lease.localPurgeStamp || globalPurgeGen > lease.globalPurgeStamp
    }

    private static func keyHash(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8))
            .prefix(4)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private nonisolated func log(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}
