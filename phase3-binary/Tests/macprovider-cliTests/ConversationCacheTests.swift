import Foundation
import MLX
import MLXLMCommon
@testable import MacProviderCore
@testable import macprovider_cli
import XCTest

final class ConversationCacheTests: XCTestCase {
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

    func testCountersAccumulateHitsMissesAndPreserveModelsAfterPurge() async throws {
        let cache = makeConversationCacheForTest()
        let tokens = int32Range(0..<64)
        let seedValue = await cache.begin(
            conversationKey: "private-conversation", incomingTokens: tokens, modelID: "model-a", kvBits: nil)
        let seed = try XCTUnwrap(seedValue)
        await cache.commit(seed, cache: ConversationCacheLayers([trimmableCache(offset: 64)]), fullTokens: tokens)
        let resident = await cache.countersSnapshot()
        XCTAssertEqual(resident.models.first?.entries, 1)
        XCTAssertEqual(resident.models.first?.tokens, 64)
        XCTAssertGreaterThanOrEqual(resident.models.first?.bytes ?? 0, 256)
        XCTAssertGreaterThan(resident.models.first?.hotByteLimit ?? 0, 0)
        let hitValue = await cache.begin(conversationKey: "private-conversation", incomingTokens: tokens + [65], modelID: "model-a", kvBits: nil)
        let hit = try XCTUnwrap(hitValue)
        await cache.commit(hit, cache: ConversationCacheLayers([trimmableCache(offset: 65)]), fullTokens: tokens + [65])
        await cache.purgeAllHot()
        let nextValue = await cache.begin(conversationKey: "other", incomingTokens: tokens, modelID: "model-b", kvBits: nil)
        let next = try XCTUnwrap(nextValue)
        await cache.abort(next)
        let snapshot = await cache.countersSnapshot()
        let model = try XCTUnwrap(snapshot.models.first { $0.modelID == "model-a" })
        XCTAssertEqual(model.lookups, 2)
        XCTAssertEqual(model.hits, 1)
        XCTAssertEqual(model.cachedPromptTokens, 64)
        XCTAssertEqual(model.misses, ["cold_start": 1])
        XCTAssertEqual(model.evictions, ["purge_all": 1])
        XCTAssertEqual(model.coldSnapshotSkips, 2)
        XCTAssertEqual(model.entries, 0)
        XCTAssertEqual(model.bytes, 0)
        XCTAssertEqual(snapshot.models.map(\.modelID), ["model-a", "model-b"])
        XCTAssertFalse(String(describing: snapshot.jsonObject).contains("private-conversation"))
        XCTAssertEqual(snapshot.jsonObject["process_id"] as? String, resident.jsonObject["process_id"] as? String)
    }

    func testCountersDistinguishCapacityEvictionsAndTTLMisses() async throws {
        let tokens = int32Range(0..<64)
        let noMemory = ConversationCacheMemoryBudget(probe: .init(identity: "no-headroom") {
            NativeMTPRoundSystemMemorySample(availableBytes: 0, physicalBytes: 64 * 1024 * 1024 * 1024)
        })
        let fixtures: [(ConversationCache.Config, ConversationCacheMemoryBudget, String, Int)] = [
            (.init(maxConversations: 1, maxTokens: 1000, ttlSeconds: 60), conversationCacheTestMemoryBudget(), "lru_count_limit", 2),
            (.init(maxConversations: 8, maxTokens: 63, ttlSeconds: 60), conversationCacheTestMemoryBudget(), "lru_token_limit", 1),
            (.init(maxConversations: 8, maxTokens: 1000, ttlSeconds: 60), noMemory, "lru_byte_limit", 1),
        ]
        for (config, budget, reason, count) in fixtures {
            let cache = makeConversationCacheForTest(config: config, memoryBudget: budget)
            for index in 0..<count {
                let value = await cache.begin(conversationKey: "key-\(index)", incomingTokens: tokens, modelID: "m", kvBits: nil)
                let lease = try XCTUnwrap(value)
                await cache.commit(lease, cache: ConversationCacheLayers([trimmableCache(offset: 64)]), fullTokens: tokens)
            }
            let snapshot = await cache.countersSnapshot()
            XCTAssertEqual(snapshot.models.first?.evictions, [reason: 1])
        }
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 1000, ttlSeconds: 60))
        let start = Date(timeIntervalSince1970: 1000)
        let seedValue = await cache.begin(conversationKey: "ttl", incomingTokens: tokens, modelID: "m", kvBits: nil, now: start)
        let seed = try XCTUnwrap(seedValue)
        await cache.commit(seed, cache: ConversationCacheLayers([trimmableCache(offset: 64)]), fullTokens: tokens, now: start)
        let missValue = await cache.begin(conversationKey: "ttl", incomingTokens: tokens + [65], modelID: "m", kvBits: nil, now: start.addingTimeInterval(61))
        let miss = try XCTUnwrap(missValue)
        await cache.abort(miss)
        let snapshot = await cache.countersSnapshot()
        XCTAssertEqual(snapshot.models.first?.misses, ["cold_start": 1, "ttl": 1])
        XCTAssertEqual(snapshot.models.first?.evictions, ["ttl": 1])
    }

    func testRevokedFleetGrantCannotBeginOrPublishAfterPurge() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = FleetConversationCacheAuthority(storageURL: root.appendingPathComponent("floors.json"))
        let key = "conv:fleet-a"
        let grant = try authority.authorize(conversationKey: key, generation: 1)
        let cache = makeConversationCacheForTest()
        let tokens = int32Range(0..<64)
        let lease = await cache.begin(conversationKey: key, incomingTokens: tokens,
                                      modelID: "model-a", kvBits: nil, fleetGrant: grant)
        let active = try XCTUnwrap(lease)
        _ = try await authority.revokeAndPurge(conversationKey: key, through: 1) { key in
            _ = await cache.purgeHot(conversationKey: key)
            return true
        }
        await cache.commit(active, cache: ConversationCacheLayers([trimmableCache(offset: 64)]), fullTokens: tokens)
        let stale = await cache.begin(conversationKey: key, incomingTokens: tokens + [99],
                                      modelID: "model-a", kvBits: nil, fleetGrant: grant)
        XCTAssertNil(stale)
        let next = try authority.authorize(conversationKey: key, generation: 2)
        let fresh = await cache.begin(conversationKey: key, incomingTokens: tokens + [99],
                                      modelID: "model-a", kvBits: nil, fleetGrant: next)
        XCTAssertEqual(fresh?.cachedPromptTokens, 0)
        if let fresh { await cache.abort(fresh) }
    }

    func testFleetGrantCannotSelectDifferentConversation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = FleetConversationCacheAuthority(storageURL: root.appendingPathComponent("floors.json"))
        let grant = try authority.authorize(conversationKey: "conv:account-a", generation: 1)
        let cache = makeConversationCacheForTest()
        let lease = await cache.begin(conversationKey: "conv:account-b", incomingTokens: [1, 2],
                                      modelID: "model-a", kvBits: nil, fleetGrant: grant)
        XCTAssertNil(lease)
    }

    func testKeyedKVBitsStayOffWithoutSerialOwnership() {
        XCTAssertNil(ModelRuntime.effectiveKVBits(configured: 8, conversationKey: "conv:buyer-1"))
        XCTAssertNil(ModelRuntime.effectiveKVBits(configured: 4, conversationKey: "   "))
        XCTAssertEqual(ModelRuntime.effectiveKVBits(configured: 8, conversationKey: nil), 8)
    }

    func testLongestCommonPrefixCases() {
        XCTAssertEqual(ConversationCache.longestCommonPrefix([], []), 0)
        XCTAssertEqual(ConversationCache.longestCommonPrefix([1, 2, 3], [1, 2, 3]), 3)
        XCTAssertEqual(ConversationCache.longestCommonPrefix([1, 2, 3], [1, 2, 9]), 2)
        XCTAssertEqual(ConversationCache.longestCommonPrefix([1, 2], [1, 2, 3]), 2)
        XCTAssertEqual(ConversationCache.longestCommonPrefix([1, 2], [9, 2]), 0)
    }

    func testHitTrimsCacheAndPreservesUsageInvariant() async {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let seedTokens = int32Range(0..<64)
        let seed = await cache.begin(conversationKey: "conv:test", incomingTokens: seedTokens, modelID: "model-a", kvBits: nil)
        let layer = trimmableCache(offset: seedTokens.count)
        await cache.commit(seed!, cache: ConversationCacheLayers([layer]), fullTokens: seedTokens)

        let incoming = int32Range(0..<57) + int32Range(100..<112)
        let hit = await cache.begin(conversationKey: "conv:test", incomingTokens: incoming, modelID: "model-a", kvBits: nil)

        XCTAssertEqual(hit?.cachedPromptTokens, 57)
        XCTAssertEqual(hit?.trimBy, 7)
        XCTAssertEqual(layer.offset, 57)
        XCTAssertLessThanOrEqual(hit?.cachedPromptTokens ?? 0, incoming.count)
        await cache.abort(hit!)
    }

    func testModelAndKVBitsSwapMiss() async {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let tokens = int32Range(0..<64)
        let seed = await cache.begin(conversationKey: "conv:test", incomingTokens: tokens, modelID: "model-a", kvBits: 4)
        await cache.commit(seed!, cache: ConversationCacheLayers([trimmableCache(offset: tokens.count)]), fullTokens: tokens)

        let modelSwap = await cache.begin(conversationKey: "conv:test", incomingTokens: tokens + [99], modelID: "model-b", kvBits: 4)
        XCTAssertEqual(modelSwap?.cachedPromptTokens, 0)
        await cache.abort(modelSwap!)

        let bitsSeed = await cache.begin(conversationKey: "conv:test", incomingTokens: tokens, modelID: "model-a", kvBits: 4)
        await cache.commit(bitsSeed!, cache: ConversationCacheLayers([trimmableCache(offset: tokens.count)]), fullTokens: tokens)
        let bitsSwap = await cache.begin(conversationKey: "conv:test", incomingTokens: tokens + [99], modelID: "model-a", kvBits: 8)
        XCTAssertEqual(bitsSwap?.cachedPromptTokens, 0)
        await cache.abort(bitsSwap!)
        let counters = await cache.countersSnapshot()
        XCTAssertEqual(counters.models.first { $0.modelID == "model-b" }?.misses["model_swap"], 1)
        XCTAssertEqual(counters.models.first { $0.modelID == "model-a" }?.misses["kvbits_swap"], 1)
    }

    /// SPEC-037 v0.2.8 (SPEC-038 FR-CB9 v0.3.61, Related: #2462): KV written
    /// on one small-row route is a miss on the other and a hit on its own.
    func testSmallMRouteSwapMiss() async throws {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let tokens = int32Range(0..<64)
        let seedValue = await cache.begin(
            conversationKey: "conv:route", incomingTokens: tokens, modelID: "model-a", kvBits: nil,
            smallMRoute: .rowInvariant)
        let seed = try XCTUnwrap(seedValue)
        XCTAssertEqual(seed.smallMRoute, .rowInvariant)
        await cache.commit(seed, cache: ConversationCacheLayers([trimmableCache(offset: tokens.count)]), fullTokens: tokens)

        let sameValue = await cache.begin(
            conversationKey: "conv:route", incomingTokens: tokens + [99], modelID: "model-a", kvBits: nil,
            smallMRoute: .rowInvariant)
        let same = try XCTUnwrap(sameValue)
        XCTAssertEqual(same.cachedPromptTokens, tokens.count)
        await cache.commit(same, cache: ConversationCacheLayers([trimmableCache(offset: tokens.count + 1)]), fullTokens: tokens + [99])

        let swapValue = await cache.begin(
            conversationKey: "conv:route", incomingTokens: tokens + [99, 100], modelID: "model-a", kvBits: nil,
            smallMRoute: .stockOrder)
        let swap = try XCTUnwrap(swapValue)
        XCTAssertEqual(swap.cachedPromptTokens, 0)
        XCTAssertEqual(swap.smallMRoute, .stockOrder)
        await cache.commit(swap, cache: ConversationCacheLayers([trimmableCache(offset: tokens.count + 2)]), fullTokens: tokens + [99, 100])

        // The entry now holds stock order KV: a row-invariant turn misses.
        let backValue = await cache.begin(
            conversationKey: "conv:route", incomingTokens: tokens + [99, 100, 101], modelID: "model-a", kvBits: nil,
            smallMRoute: .rowInvariant)
        let back = try XCTUnwrap(backValue)
        XCTAssertEqual(back.cachedPromptTokens, 0)
        await cache.abort(back)
        let counters = await cache.countersSnapshot()
        XCTAssertEqual(counters.models.first { $0.modelID == "model-a" }?.misses["small_m_route_mismatch"], 2)
    }

    func testTTLAndNonTrimmableMiss() async {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 60))
        let tokens = int32Range(0..<64)
        let old = Date(timeIntervalSince1970: 1_000)
        let seed = await cache.begin(conversationKey: "conv:ttl", incomingTokens: tokens, modelID: "model-a", kvBits: nil, now: old)
        await cache.commit(seed!, cache: ConversationCacheLayers([trimmableCache(offset: tokens.count)]), fullTokens: tokens, now: old)
        let expired = await cache.begin(conversationKey: "conv:ttl", incomingTokens: tokens + [99], modelID: "model-a", kvBits: nil, now: old.addingTimeInterval(61))
        XCTAssertEqual(expired?.cachedPromptTokens, 0)
        await cache.abort(expired!)

        let nonTrimSeed = await cache.begin(conversationKey: "conv:nontrim", incomingTokens: tokens, modelID: "model-a", kvBits: nil)
        await cache.commit(nonTrimSeed!, cache: ConversationCacheLayers([nonTrimmableCache(offset: tokens.count)]), fullTokens: tokens)
        let nonTrim = await cache.begin(conversationKey: "conv:nontrim", incomingTokens: tokens + [99], modelID: "model-a", kvBits: nil)
        XCTAssertEqual(nonTrim?.cachedPromptTokens, 0)
        await cache.abort(nonTrim!)
    }

    func testSerialFallbackAbortRestoresNonRetainedCacheForBillingParity() async {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let seedTokens = int32Range(0..<64)
        let seed = await cache.begin(conversationKey: "conv:fallback", incomingTokens: seedTokens, modelID: "model-a", kvBits: nil)
        let layer = trimmableCache(offset: seedTokens.count)
        await cache.commit(seed!, cache: ConversationCacheLayers([layer]), fullTokens: seedTokens)

        let incoming = int32Range(0..<57) + int32Range(100..<112)
        let canaryLease = await cache.begin(
            conversationKey: "conv:fallback",
            incomingTokens: incoming,
            modelID: "model-a",
            kvBits: nil,
            allowRetainedPagedKVHandoff: true
        )
        XCTAssertEqual(canaryLease?.cachedPromptTokens, 57)
        XCTAssertEqual(layer.offset, 57)

        await cache.abortForSerialFallback(canaryLease!)

        let serialLease = await cache.begin(
            conversationKey: "conv:fallback",
            incomingTokens: incoming,
            modelID: "model-a",
            kvBits: nil
        )
        XCTAssertEqual(serialLease?.cachedPromptTokens, 57)
        XCTAssertEqual(serialLease?.trimBy, 0)
        XCTAssertEqual(layer.offset, 57)
        await cache.abort(serialLease!)
    }

    func testSerialFallbackAbortDoesNotRestoreAfterPurge() async {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let seedTokens = int32Range(0..<64)
        let seed = await cache.begin(conversationKey: "conv:fallback-purge", incomingTokens: seedTokens, modelID: "model-a", kvBits: nil)
        let layer = trimmableCache(offset: seedTokens.count)
        await cache.commit(seed!, cache: ConversationCacheLayers([layer]), fullTokens: seedTokens)

        let incoming = int32Range(0..<57) + int32Range(100..<112)
        let canaryLease = await cache.begin(
            conversationKey: "conv:fallback-purge",
            incomingTokens: incoming,
            modelID: "model-a",
            kvBits: nil,
            allowRetainedPagedKVHandoff: true
        )
        XCTAssertEqual(canaryLease?.cachedPromptTokens, 57)

        _ = await cache.purgeHot(conversationKey: "conv:fallback-purge")
        await cache.abortForSerialFallback(canaryLease!)

        let serialLease = await cache.begin(
            conversationKey: "conv:fallback-purge",
            incomingTokens: incoming,
            modelID: "model-a",
            kvBits: nil
        )
        XCTAssertEqual(serialLease?.cachedPromptTokens, 0)
        await cache.abort(serialLease!)
    }

    func testRotatingKVCacheStopsBeingTrimmableOnceFilled() {
        let rotating = RotatingKVCache(maxSize: 8, keep: 0)
        rotating.offset = 7
        XCTAssertTrue(rotating.isTrimmable, "below the serve cap the rotating cache still trims")
        rotating.offset = 8
        XCTAssertFalse(rotating.isTrimmable, "at maxSize FR-CI2 would miss with cache_not_trimmable")
        let simple = KVCacheSimple()
        simple.offset = 8
        XCTAssertTrue(simple.isTrimmable, "KVCacheSimple stays trimmable after the same offset")
    }

    func testRotatingWindowCacheMissesEvenWhenTemporarilyTrimmable() async {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let tokens = int32Range(0..<64)
        let seed = await cache.begin(conversationKey: "conv:windowed", incomingTokens: tokens, modelID: "model-a", kvBits: nil)
        let rotating = RotatingKVCache(maxSize: 256, keep: 0)
        rotating.offset = tokens.count
        XCTAssertTrue(rotating.isTrimmable)
        await cache.commit(seed!, cache: ConversationCacheLayers([rotating]), fullTokens: tokens)

        let hit = await cache.begin(
            conversationKey: "conv:windowed",
            incomingTokens: tokens + int32Range(100..<112),
            modelID: "model-a",
            kvBits: nil
        )
        XCTAssertEqual(hit?.cachedPromptTokens, 0, "sliding-window RotatingKVCache must miss, not reuse a temporary trim")
        await cache.abort(hit!)
    }

    /// Eligible prompt snapshots pass through the same encrypted cold-tier bridge.
    func testPromptSnapshotIsCapturedByTheColdTier() async {
        let coldTier = FakeConversationColdTier()
        let cache = makeConversationCacheForTest(
            config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900), coldTier: coldTier)
        let tokens = int32Range(0..<64)
        let snapshotLease = await cache.begin(conversationKey: "conv:snapshot-cold", incomingTokens: tokens,
                                              modelID: "model-a", kvBits: nil, cold: coldContext(eligible: true))
        await cache.commit(snapshotLease!, cache: ConversationCacheLayers(
            [RotatingKVCache(maxSize: 8, keep: 0), DeepseekV4PoolCache(ratio: 4)], promptSnapshot: true),
            fullTokens: tokens, cold: coldContext(eligible: true))
        XCTAssertEqual(coldTier.captureCount, 1)
        let ordinaryLease = await cache.begin(conversationKey: "conv:ordinary-cold", incomingTokens: tokens,
                                              modelID: "model-a", kvBits: nil, cold: coldContext(eligible: true))
        await cache.commit(ordinaryLease!, cache: ConversationCacheLayers([trimmableCache(offset: 64)]),
                           fullTokens: tokens, cold: coldContext(eligible: true))
        XCTAssertEqual(coldTier.captureCount, 2)
    }

    func testKeyedSerialSimpleCacheHitSkipsPrefillTokens() async {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let seedTokens = int32Range(0..<64)
        let seed = await cache.begin(conversationKey: "conv:auto.prefix.hit", incomingTokens: seedTokens, modelID: "model-a", kvBits: nil)
        let layer = KVCacheSimple()
        layer.offset = seedTokens.count
        await cache.commit(seed!, cache: ConversationCacheLayers([layer]), fullTokens: seedTokens)

        let incoming = int32Range(0..<64) + int32Range(100..<112)
        let hit = await cache.begin(conversationKey: "conv:auto.prefix.hit", incomingTokens: incoming, modelID: "model-a", kvBits: nil)
        XCTAssertEqual(hit?.cachedPromptTokens, 64)
        XCTAssertEqual(hit?.lcp, 64)
        XCTAssertEqual(hit?.trimBy, 0)
        XCTAssertEqual(layer.offset, 64)
        XCTAssertTrue(layer.isTrimmable)
        await cache.abort(hit!)
    }

    func testTTLSweepDoesNotRemoveEntryCommittedDuringRetainedDiscard() async throws {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 60))
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let oldRetained = try await retainedSequence(
            allocator: allocator,
            conversationKey: "conv:ttl-race",
            tokenCount: 64
        )
        let newTokens = int32Range(0..<64)
        let replacementCommitted = CacheCompletionFlag()
        let oldTokens = int32Range(100..<164)
        let oldSeed = await cache.begin(
            conversationKey: "conv:ttl-race",
            incomingTokens: oldTokens,
            modelID: "model-a",
            kvBits: nil,
            now: Date(timeIntervalSince1970: 1_000)
        )
        await cache.commit(
            oldSeed!,
            cache: ConversationCacheLayers(
                [trimmableCache(offset: oldTokens.count)],
                retainedPagedKVSequence: oldRetained,
                discardRetainedPagedKVSequence: { retained, key in
                    try? await allocator.discardRetained(retained, conversationKey: key)
                    let replacementSeed = await cache.begin(
                        conversationKey: "conv:ttl-race",
                        incomingTokens: newTokens,
                        modelID: "model-a",
                        kvBits: nil,
                        now: Date(timeIntervalSince1970: 1_100)
                    )
                    await cache.commit(
                        replacementSeed!,
                        cache: ConversationCacheLayers([self.trimmableCache(offset: newTokens.count)]),
                        fullTokens: newTokens,
                        now: Date(timeIntervalSince1970: 1_100)
                    )
                    await replacementCommitted.markComplete()
                }
            ),
            fullTokens: oldTokens,
            now: Date(timeIntervalSince1970: 1_000)
        )

        let trigger = await cache.begin(
            conversationKey: "conv:trigger",
            incomingTokens: [1, 2, 3],
            modelID: "model-a",
            kvBits: nil,
            now: Date(timeIntervalSince1970: 1_061)
        )
        await cache.abort(trigger!)
        let didCommitReplacement = await replacementCommitted.isComplete
        XCTAssertTrue(didCommitReplacement)

        let hit = await cache.begin(
            conversationKey: "conv:ttl-race",
            incomingTokens: newTokens + [64],
            modelID: "model-a",
            kvBits: nil,
            now: Date(timeIntervalSince1970: 1_100)
        )
        XCTAssertEqual(hit?.cachedPromptTokens, 64)
        await cache.abort(hit!)
    }

    func testLRUAndTokenCapEviction() async {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 2, maxTokens: 10_000, ttlSeconds: 900))
        for index in 0..<3 {
            let tokens = int32Range(0..<64).map { $0 + Int32(index * 100) }
            let lease = await cache.begin(conversationKey: "conv:\(index)", incomingTokens: tokens, modelID: "model-a", kvBits: nil)
            await cache.commit(lease!, cache: ConversationCacheLayers([trimmableCache(offset: tokens.count)]), fullTokens: tokens)
        }
        let stats = await cache.snapshotStats()
        XCTAssertEqual(stats.entries, 2)

        let tokenCapped = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 100, ttlSeconds: 900))
        for index in 0..<3 {
            let tokens = int32Range(0..<64).map { $0 + Int32(index * 100) }
            let lease = await tokenCapped.begin(conversationKey: "conv:t\(index)", incomingTokens: tokens, modelID: "model-a", kvBits: nil)
            await tokenCapped.commit(lease!, cache: ConversationCacheLayers([trimmableCache(offset: tokens.count)]), fullTokens: tokens)
        }
        let cappedStats = await tokenCapped.snapshotStats()
        XCTAssertLessThanOrEqual(cappedStats.tokens, 100)
    }

    func testAgentDefaultsRetainMoreThanEightConversationsPastOldTTL() async throws {
        let config = ConversationCache.Config.fromEnvironment([:])
        XCTAssertEqual(config.maxConversations, 64)
        XCTAssertEqual(config.maxTokens, 2_000_000)
        XCTAssertEqual(config.ttlSeconds, 3 * 24 * 60 * 60)
        let cache = makeConversationCacheForTest(config: config)
        let start = Date(timeIntervalSince1970: 1_000)
        let tokens = int32Range(0..<64)
        for index in 0..<12 {
            let lease = await cache.begin(conversationKey: "conv:agent-\(index)", incomingTokens: tokens,
                                          modelID: "model-a", kvBits: nil, now: start)
            await cache.commit(try XCTUnwrap(lease), cache: ConversationCacheLayers(
                [trimmableCache(offset: 64)], promptSnapshot: true), fullTokens: tokens, now: start)
        }
        let hit = await cache.begin(conversationKey: "conv:agent-0", incomingTokens: tokens + [65],
                                    modelID: "model-a", kvBits: nil, now: start.addingTimeInterval(901))
        XCTAssertEqual(hit?.cachedPromptTokens, 64)
        if let hit { await cache.abort(hit) }
    }

    /// SPEC-001-R013 (v1.9.50): a CB turn cut during decode keeps its prompt
    /// snapshot, so the retry of the same turn hits the cache; the decode
    /// tail is never stored. A fenced lease or a snapshot that is not a strict
    /// prefix of this turn's prompt is dropped, as `abort` would.
    func testCancelledTurnKeepsItsPromptSnapshotForTheRetry() async throws {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 10_000, ttlSeconds: 900))
        let now = Date(timeIntervalSince1970: 1_000)
        func begin(_ key: String, _ tokens: [Int32]) async throws -> ConversationCacheLease {
            let lease = await cache.begin(conversationKey: key, incomingTokens: tokens,
                                          modelID: "model-a", kvBits: nil, now: now)
            return try XCTUnwrap(lease)
        }
        let first = int32Range(0..<40)
        let turn = int32Range(0..<64)
        let firstLease = try await begin("conv:cut", first)
        await cache.commit(firstLease, cache: ConversationCacheLayers(
            [trimmableCache(offset: 40)], promptSnapshot: true), fullTokens: first, now: now)

        let cut = try await begin("conv:cut", turn)
        XCTAssertEqual(cut.cachedPromptTokens, 40)
        await cache.keepPromptSnapshotAfterCancel(
            cut, snapshot: ConversationCacheLayers([trimmableCache(offset: 60)], promptSnapshot: true),
            snapshotTokens: Array(turn.prefix(60)), now: now)
        let retry = try await begin("conv:cut", turn)
        XCTAssertEqual(retry.cachedPromptTokens, 60, "the retry resumes from the cut turn's prompt snapshot")
        await cache.abort(retry)

        // Not a strict prefix of the turn's prompt: rejected, nothing kept.
        let diverged = try await begin("conv:bad", turn)
        await cache.keepPromptSnapshotAfterCancel(
            diverged, snapshot: ConversationCacheLayers([trimmableCache(offset: 60)], promptSnapshot: true),
            snapshotTokens: Array(turn.prefix(59)) + [9_999], now: now)
        let afterDiverged = try await begin("conv:bad", turn)
        XCTAssertEqual(afterDiverged.cachedPromptTokens, 0)
        await cache.abort(afterDiverged)

        // Not a prompt snapshot (a decode-time cache): rejected.
        let tail = try await begin("conv:tail", turn)
        await cache.keepPromptSnapshotAfterCancel(
            tail, snapshot: ConversationCacheLayers([trimmableCache(offset: 60)]),
            snapshotTokens: Array(turn.prefix(60)), now: now)
        let afterTail = try await begin("conv:tail", turn)
        XCTAssertEqual(afterTail.cachedPromptTokens, 0)
        await cache.abort(afterTail)

        // A purge during the turn fences it: nothing kept.
        let fenced = try await begin("conv:fenced", turn)
        await cache.purgeAllHot()
        await cache.keepPromptSnapshotAfterCancel(
            fenced, snapshot: ConversationCacheLayers([trimmableCache(offset: 60)], promptSnapshot: true),
            snapshotTokens: Array(turn.prefix(60)), now: now)
        let afterFence = try await begin("conv:fenced", turn)
        XCTAssertEqual(afterFence.cachedPromptTokens, 0)
        await cache.abort(afterFence)
    }

    func testLRUProtectsLongPrefixOnRecencyTie() async throws {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 2, maxTokens: 10_000, ttlSeconds: 900))
        let now = Date(timeIntervalSince1970: 1_000)
        for (key, count) in [("long", 128), ("short", 64), ("new", 96)] {
            let tokens = int32Range(0..<count)
            let lease = await cache.begin(conversationKey: key, incomingTokens: tokens,
                                          modelID: "model-a", kvBits: nil, now: now)
            await cache.commit(try XCTUnwrap(lease), cache: ConversationCacheLayers(
                [trimmableCache(offset: count)]), fullTokens: tokens, now: now)
        }
        let hit = await cache.begin(conversationKey: "long", incomingTokens: int32Range(0..<129),
                                    modelID: "model-a", kvBits: nil, now: now)
        XCTAssertEqual(hit?.cachedPromptTokens, 128)
        if let hit { await cache.abort(hit) }
        let miss = await cache.begin(conversationKey: "short", incomingTokens: int32Range(0..<65),
                                     modelID: "model-a", kvBits: nil, now: now)
        XCTAssertEqual(miss?.cachedPromptTokens, 0)
        if let miss { await cache.abort(miss) }
    }

    func testRetentionByteLimitProtectsServingAndStagingHeadroom() async throws {
        let gib = 1024 * 1024 * 1024
        let physical = 64 * gib
        let available = physical / 10 + 2 * gib + 4_096
        let budget = ConversationCacheMemoryBudget(probe: .init(identity: "bounded-test") {
            NativeMTPRoundSystemMemorySample(availableBytes: available, physicalBytes: physical)
        })
        XCTAssertEqual(budget.hotByteLimit(), 4_095)
        let cache = makeConversationCacheForTest(memoryBudget: budget)
        let tokens = int32Range(0..<64)
        // Host-data initializers use MLX's Metal allocator even for CPU
        // operations. Lazy CPU arrays provide the same byte metadata without
        // allocating/evaluating tensors or requiring a metallib in CI.
        let layer = KVCacheSimple()
        layer.state = [
            MLXArray.arange(1_024, dtype: .float32, stream: .cpu)
                .reshaped(1, 1, 64, 16, stream: .cpu),
            MLXArray.arange(1_024, dtype: .float32, stream: .cpu)
                .reshaped(1, 1, 64, 16, stream: .cpu),
        ]
        let lease = await cache.begin(conversationKey: "conv:bytes", incomingTokens: tokens,
                                      modelID: "model-a", kvBits: nil)
        await cache.commit(try XCTUnwrap(lease), cache: ConversationCacheLayers([layer]), fullTokens: tokens)
        let stats = await cache.snapshotStats()
        XCTAssertEqual(stats.entries, 0, "tensor bytes evict before retention consumes serving headroom")
        budget.configure(maxContextTokens: 131_072, slots: 4, residentTokens: 65_536, verifyBytes: gib)
        XCTAssertEqual(budget.hotByteLimit(), 0)
        XCTAssertFalse(budget.admitsStaging(bytes: gib))
    }

    // CPU metadata fixtures: no tensor allocation, evaluation or model load.
    func testShortGLMSeedDoesNotExtrapolateBoundedIndexerWindows() {
        let gib = 1024 * 1024 * 1024
        let budget = ConversationCacheMemoryBudget(probe: .init(identity: "short-glm-seed") {
            .init(availableBytes: 80 * gib, physicalBytes: 256 * gib)
        })
        budget.configure(maxContextTokens: 200_000, slots: 4, residentTokens: 65_536, verifyBytes: 0)
        // Representative sparse-layer geometry: bf16 latent 512, index width
        // 128, pool 4, rewind 16. Thirty-token seeds already fill rewind state.
        let layer = ConversationCacheMemoryBudget.glmGeometry(
            latentBytesPerToken: 1_024, pooledBytesPerKey: 256,
            rawKeyBytesPerToken: 256, rawGateBytesPerToken: 256,
            kpool: 4, maxTrim: 16, step: 256)
        XCTAssertEqual(layer.bytesPerToken, 1_088)
        XCTAssertEqual(layer.fixedRowBytes, 272_384)
        budget.observe(geometry: .init(fixedRowBytes: layer.fixedRowBytes * 48,
                                       bytesPerToken: layer.bytesPerToken * 48))
        XCTAssertEqual(budget.hotByteLimit(), 8 * gib,
                       "the 30-token seed must leave useful retention after full four-slot reserve")
        // Old classification scales all 22 raw columns by 800k/30. That
        // fictitious state alone is 13.4 GiB and drives this same guard to zero.
        let oldDensity = ((30 * 1_024 + 7 * 256 + 22 * 512) * 48 + 29) / 30
        let oldReserve = 800_000 * oldDensity + (256 - 30) * 1_024 * 48 * 4
        XCTAssertGreaterThan(oldReserve + oldReserve / 20 + 256 * gib / 10 + 2 * gib, 80 * gib)
    }

    // CPU metadata fixtures: lazy CPU arrays, no tensor evaluation or model load.
    func testInklingWindowedVisitsAreNotChargedPerContextToken() {
        let gib = 1024 * 1024 * 1024
        // Inkling 2 Mini: 48 layer visits, 40 sliding (window 1024), eight
        // bf16 KV heads of width 128 (4 KiB per visit per token).
        func kv(_ tokens: Int) -> [MLXArray] {
            (0..<2).map { _ in
                MLXArray.arange(8 * tokens * 128, dtype: .bfloat16, stream: .cpu)
                    .reshaped(1, 8, tokens, 128, stream: .cpu)
            }
        }
        func visits(slidingAsRing: Bool) -> ConversationCacheLayers {
            ConversationCacheLayers((0..<48).map { index in
                let attention: KVCache
                if slidingAsRing, index % 6 != 5 {
                    let ring = RotatingKVCache(maxSize: 1_024, keep: 0)
                    ring.state = kv(64)
                    ring.metaState = ["0", "1024", "256", "64", "64"]
                    attention = ring
                } else {
                    let simple = KVCacheSimple()
                    simple.state = kv(64)
                    attention = simple
                }
                return CacheList(attention, ConvolutionTailCache(size: 4))
            })
        }
        func budget(_ layers: ConversationCacheLayers) -> ConversationCacheMemoryBudget {
            let budget = ConversationCacheMemoryBudget(probe: .init(identity: "inkling-windowed") {
                .init(availableBytes: 200 * gib, physicalBytes: 256 * gib)
            })
            // The swap e2e: six granted rows at the 200k RAM-tier context.
            budget.configure(maxContextTokens: 200_000, slots: 6, residentTokens: 16_384, verifyBytes: 0)
            budget.observe(layers: layers, tokenCount: 64)
            return budget
        }
        // Old charge: all 48 visits per context token, 6 x 200k x 192 KiB
        // = 220 GiB of serving reserve on a 256 GiB host, so no retention.
        XCTAssertEqual(budget(visits(slidingAsRing: false)).hotByteLimit(), 0)
        // Sliding visits hold at most their resident bound: 8 global visits x
        // 6 x 200k x 4 KiB + 40 x 6 x 16k x 4 KiB = 52 GiB, which leaves the
        // full hot allowance for the cached-turns probe.
        XCTAssertEqual(budget(visits(slidingAsRing: true)).hotByteLimit(), 8 * gib)
    }

    /// #2542: a 32 GB M5 serving Inkling 2 Mini (15.7 GiB of weights) kept no
    /// turn: hot_byte_limit 0, 17 cold misses, 16 lru_byte_limit evictions.
    /// Serial rows hold sliding visits in 1,024-token rings, and the cap is an
    /// eighth of physical memory, so a 35k-token agent turn stays hot and
    /// turn 2 reuses it. Lazy CPU metadata only: no tensor evaluation.
    func testThirtyTwoGBInklingKeepsA35kTurnAndTurnTwoHits() async throws {
        try await Device.withDefaultDevice(Device(.cpu)) {
            let gib = 1024 * 1024 * 1024
            let physical = 32 * gib
            let weights = 16_873_811_514
            let tokens = int32Range(0..<35_000)
            func kv(_ count: Int) -> [MLXArray] {
                (0..<2).map { _ in
                    MLXArray.arange(8 * count * 128, dtype: .bfloat16, stream: .cpu)
                        .reshaped(1, 8, count, 128, stream: .cpu)
                }
            }
            // 48 visits: 40 sliding (window 1,024) and 8 global, 4 KiB per
            // visit per token.
            let layers: [KVCache] = (0..<48).map { index in
                if index % 6 != 5 {
                    let ring = RotatingKVCache(maxSize: 1_024, keep: 0)
                    ring.state = kv(1_024)
                    ring.metaState = ["0", "1024", "256", "35000", "1024"]
                    return ring
                }
                let simple = KVCacheSimple()
                simple.state = kv(35_000)
                return simple
            }
            // Serial sliding-window rows publish a prompt snapshot (as
            // ModelRuntime does); a plain ring entry is never reused.
            let snapshot = ConversationCacheLayers(layers, promptSnapshot: true)
            let entryBytes = ConversationCacheMemoryBudget.tensorBytes(snapshot) + tokens.count * 4
            XCTAssertEqual(entryBytes, 8 * 35_000 * 4_096 + 40 * 1_024 * 4_096 + 140_000)
            XCTAssertGreaterThan(entryBytes, physical / 32, "the old 1 GiB cap evicted this turn")
            // Free memory with the entry resident: weights and a 4 GiB system
            // share are gone too.
            let available = physical - weights - 4 * gib - entryBytes
            func budget(pagedRows: Bool) -> ConversationCacheMemoryBudget {
                let budget = ConversationCacheMemoryBudget(probe: .init(identity: "m5-inkling-\(pagedRows)") {
                    .init(availableBytes: available, physicalBytes: physical)
                })
                // The RAM-tier default context the M5 served, one serial row.
                budget.configure(maxContextTokens: 120_000, slots: 1, residentTokens: 124_000,
                                 verifyBytes: 0, pagedRows: pagedRows)
                budget.observe(layers: snapshot, tokenCount: tokens.count)
                return budget
            }
            // Old charge: every sliding visit at the full pool, 22 GiB.
            XCTAssertEqual(budget(pagedRows: true).hotByteLimit(), 0)
            let serial = budget(pagedRows: false)
            let serving = 120_000 * 8 * 4_096 + 1_024 * 40 * 4_096
            let reserved = (physical + 9) / 10 + serving + serving / 20
            let expected = min(physical / 8, available - reserved - 512 * 1024 * 1024)
            XCTAssertEqual(serial.hotByteLimit(), expected)
            XCTAssertLessThanOrEqual(serial.hotByteLimit(), ConversationCacheMemoryBudget.retentionCap(physicalBytes: physical))
            XCTAssertGreaterThanOrEqual(serial.hotByteLimit(), entryBytes)

            let cache = makeConversationCacheForTest(memoryBudget: serial)
            let first = await cache.begin(conversationKey: "conv:m5-agent", incomingTokens: tokens,
                                          modelID: "inkling", kvBits: nil)
            XCTAssertEqual(first?.cachedPromptTokens, 0)
            await cache.commit(try XCTUnwrap(first), cache: snapshot, fullTokens: tokens)
            let stats = await cache.snapshotStats()
            XCTAssertEqual(stats.entries, 1, "the 35k-token turn is kept")
            let second = await cache.begin(conversationKey: "conv:m5-agent", incomingTokens: tokens + [7],
                                           modelID: "inkling", kvBits: nil)
            XCTAssertEqual(second?.cachedPromptTokens, 35_000)
            XCTAssertGreaterThan(second?.cachedPromptTokens ?? 0, 0)
            if let second { await cache.abort(second) }
            let counters = await cache.countersSnapshot()
            XCTAssertEqual(counters.models.first?.hits, 1)
            XCTAssertNil(counters.models.first?.evictions["lru_byte_limit"])

            // The cap still protects serving memory: less free memory than the
            // entry needs evicts it.
            let tight = ConversationCacheMemoryBudget(probe: .init(identity: "m5-inkling-tight") {
                .init(availableBytes: reserved + 512 * 1024 * 1024 + entryBytes - 1, physicalBytes: physical)
            })
            tight.configure(maxContextTokens: 120_000, slots: 1, residentTokens: 124_000,
                            verifyBytes: 0, pagedRows: false)
            tight.observe(layers: snapshot, tokenCount: tokens.count)
            XCTAssertEqual(tight.hotByteLimit(), entryBytes - 1)
        }
    }

    /// #2542 / #2530 AC-26 window 20261129T163843Z: 1.8.301 on the 256 GB
    /// Studio served Inkling 2 Mini under CB at 6 rows x the 200k RAM-tier
    /// context, with the paged pool sized to cover them (200k + 5 x 4k). Every
    /// committed entry was evicted at once (lru_byte_limit, hot_byte_limit 0):
    /// each row's 40 sliding visits were charged their full 200k history, about
    /// 220 GiB in all. Rows that share the pool are bounded by it together.
    func testCBInklingRowsSharingTheirPoolLeaveRetentionOn256GB() {
        let gib = 1024 * 1024 * 1024
        let physical = 256 * gib
        let available = 242_000_000_000
        let pool = 200_000 + 5 * 4_000
        let geometry = ConversationCacheMemoryBudget.Geometry(
            fixedRowBytes: 0, bytesPerToken: 8 * 4_096,
            windowedBytesPerToken: 40 * 4_096, windowTokens: 1_024)
        let budget = ConversationCacheMemoryBudget(probe: .init(identity: "studio-inkling-cb") {
            .init(availableBytes: available, physicalBytes: physical)
        })
        budget.configure(maxContextTokens: 200_000, slots: 6, residentTokens: pool, verifyBytes: 0)
        budget.observe(geometry: geometry)
        XCTAssertEqual(budget.hotByteLimit(), 8 * gib)
        // The old charge: six full rows of global and sliding history.
        let oldServing = 6 * 200_000 * (8 + 40) * 4_096
        XCTAssertGreaterThan((physical + 9) / 10 + oldServing + oldServing / 20, available)
        // The pool bound is exactly the pool's tokens at full density.
        let serving = pool * (8 + 40) * 4_096
        let tight = ConversationCacheMemoryBudget(probe: .init(identity: "studio-inkling-cb-tight") {
            .init(availableBytes: (physical + 9) / 10 + serving + serving / 20 + 2 * gib + 4_096,
                  physicalBytes: physical)
        })
        tight.configure(maxContextTokens: 200_000, slots: 6, residentTokens: pool, verifyBytes: 0)
        tight.observe(geometry: geometry)
        XCTAssertEqual(tight.hotByteLimit(), 4_096, "serving rows and the floor are still reserved first")
        // A pool smaller than one row keeps every slot at full context.
        let small = ConversationCacheMemoryBudget(probe: .init(identity: "studio-inkling-cb-small-pool") {
            .init(availableBytes: available, physicalBytes: physical)
        })
        small.configure(maxContextTokens: 200_000, slots: 6, residentTokens: 16_384, verifyBytes: 0)
        small.observe(geometry: geometry)
        let smallServing = 6 * 200_000 * 8 * 4_096 + 6 * 16_384 * 40 * 4_096
        XCTAssertEqual(small.hotByteLimit(),
                       min(8 * gib, available - (physical + 9) / 10 - smallServing - smallServing / 20 - 2 * gib))
    }

    /// AC-26 leg (a): turn 1's reasoning travels on the assistant turn, so the
    /// warm key (which would restore it by key) and the new cold key render
    /// the same turn-2 prompt.
    func testCachedTurnsProbeSendsTurnOneReasoningOnTheAssistantTurn() throws {
        let reasoned = CompletionResult(content: "Paris.", finishReason: "stop", promptTokens: 10,
                                        completionTokens: 4, settlementDisposition: .eligibleOwner,
                                        reasoningContent: "The capital is Paris.")
        let message = ModelRuntime.cachedTurnsProbeAssistantMessage(reasoned)
        XCTAssertEqual(message, ["role": "assistant", "content": "Paris.",
                                 "reasoning_content": "The capital is Paris."])
        let body: [String: Any] = ["model": "m", "messages": [["role": "user", "content": "Capital?"], message]]
        let parsed = try ChatCompletionRequest.parse(data: JSONSerialization.data(withJSONObject: body))
        XCTAssertEqual(parsed.messages.last?.reasoningContent, "The capital is Paris.")
        let plain = CompletionResult(content: "Paris.", finishReason: "stop", promptTokens: 10, completionTokens: 1,
                                     settlementDisposition: .eligibleOwner)
        XCTAssertEqual(ModelRuntime.cachedTurnsProbeAssistantMessage(plain), ["role": "assistant", "content": "Paris."])
    }

    /// AC-26 leg (a), v0.3.74: the cold turn ends a chunk at each position the
    /// warm row fed alone. Inkling reserves the last prompt token; other
    /// families feed only the generated tokens alone; a hit inside turn 1's
    /// prompt (a prompt snapshot) splits at the hit only.
    func testCachedTurnsProbeColdBoundariesFollowTheWarmRow() {
        XCTAssertEqual(ModelRuntime.cachedTurnsProbeColdResumeBoundaries(
            turnOnePromptTokens: 228, cachedTokens: 243, reservesLastPromptToken: true), Array(227...243))
        XCTAssertEqual(ModelRuntime.cachedTurnsProbeColdResumeBoundaries(
            turnOnePromptTokens: 228, cachedTokens: 243, reservesLastPromptToken: false), Array(228...243))
        XCTAssertEqual(ModelRuntime.cachedTurnsProbeColdResumeBoundaries(
            turnOnePromptTokens: 228, cachedTokens: 200, reservesLastPromptToken: false), [200])
        XCTAssertEqual(ModelRuntime.cachedTurnsProbeColdResumeBoundaries(
            turnOnePromptTokens: 228, cachedTokens: 0, reservesLastPromptToken: true), [])
    }

    /// v0.3.76: a GLM-5-Next cold probe turn needs the same admission as the
    /// warm one. Without it the row has no `<|assistant|>` chunk plan and
    /// misses the split the warm row makes at turn 2's own marker.
    func testGLMProbeWarmAndColdTurnsShareOneChunkPlan() {
        let marker: Int32 = 61
        var prompt = [Int32](repeating: 1, count: 391)
        prompt[361] = marker
        prompt[389] = marker
        let keys = ModelRuntime.cachedTurnsProbeKeys(nonce: "n")
        XCTAssertNotEqual(keys.warm, keys.cold)
        func plan(_ key: String) -> [Int] {
            ModelRuntime.continuousBatchPromptResumeBoundaries(
                promptTokenIds: prompt,
                policy: ModelRuntime.continuousBatchPromptSnapshotPolicy(
                    .lastRoleMarker(tokenIDs: [marker], resumeTokenID: marker),
                    cachedTurnsAttachable: ModelRuntime.cachedTurnsAdmitted(
                        selfCheck: nil, signedGrant: false, probeKey: keys.admitted.contains(key))))
        }
        XCTAssertEqual(plan(keys.warm), [361, 389])
        XCTAssertEqual(plan(keys.cold), [361, 389])
        XCTAssertEqual(plan("conv:buyer"), [])
    }

    #if DEBUG || MACPROVIDER_LAB_HARNESS
    /// Lab-only HTTP leg (a): a cold key names its warm twin's chunk ends;
    /// anything malformed names none, so the row prefills unsplit and parity
    /// fails rather than passing on a misread split.
    func testCachedTurnsProbeLabColdSplitMarker() {
        XCTAssertEqual(LabColdPrefillSplit.boundaries(conversationKey: "conv:run-cold-0-1~labsplit:226-229,300"),
                       [226, 227, 228, 229, 300])
        XCTAssertEqual(LabColdPrefillSplit.boundaries(conversationKey: "conv:run-cold-0-2~labsplit:243,1059-1060"),
                       [243, 1059, 1060])
        XCTAssertNil(LabColdPrefillSplit.boundaries(conversationKey: "conv:run-warm-0"))
        for bad in ["~labsplit:", "~labsplit:5-3", "~labsplit:01", "~labsplit:1,,2", "~labsplit:-4",
                    "~labsplit:1-2-3", "~labsplit:x", "~labsplit:0-9000", "~labsplit:99999999"] {
            XCTAssertNil(LabColdPrefillSplit.boundaries(conversationKey: "conv:k" + bad), bad)
        }
    }
    #endif

    /// AC-26 leg (a) still fails a wrong restore. A stale checkpoint (one
    /// below the cached length) is no usable handoff, so the hit never
    /// resumes; a restored state that is wrong changes the warm output, which
    /// no longer equals the cold turn's.
    func testCachedTurnsProbeFailsAStaleOrWrongRestore() {
        XCTAssertFalse(ModelRuntime.hasUsableRetainedHandoff(
            retainedPagedKV: true, retainedCheckpointTokens: 227, cachedPromptTokens: 243,
            modelHasRecurrentLayers: true))
        XCTAssertTrue(ModelRuntime.hasUsableRetainedHandoff(
            retainedPagedKV: true, retainedCheckpointTokens: 243, cachedPromptTokens: 243,
            modelHasRecurrentLayers: true))
        func turn(_ reasoning: String, cached: Int, prompt: Int = 256) -> CompletionResult {
            CompletionResult(content: "", finishReason: "length", promptTokens: prompt, cachedPromptTokens: cached,
                             completionTokens: 16, settlementDisposition: .eligibleOwner,
                             reasoningContent: reasoning)
        }
        let cold = turn("The capital is Paris", cached: 0)
        XCTAssertTrue(ModelRuntime.cachedTurnsProbePassed(
            warm: turn("The capital is Paris", cached: 243), cold: cold, batched: true))
        XCTAssertFalse(ModelRuntime.cachedTurnsProbePassed(
            warm: turn("The capital is Lyon", cached: 243), cold: cold, batched: true), "wrong restored state")
        XCTAssertFalse(ModelRuntime.cachedTurnsProbePassed(
            warm: turn("The capital is Paris", cached: 243, prompt: 257), cold: cold, batched: true),
                       "different prompts")
        XCTAssertFalse(ModelRuntime.cachedTurnsProbePassed(
            warm: turn("The capital is Paris", cached: 0), cold: cold, batched: true), "no resume")
        XCTAssertFalse(ModelRuntime.cachedTurnsProbePassed(
            warm: turn("The capital is Paris", cached: 243), cold: cold, batched: false), "serial resume")
        XCTAssertFalse(ModelRuntime.cachedTurnsProbePassed(
            warm: turn("The capital is Paris", cached: 243), cold: turn("The capital is Paris", cached: 13),
            batched: true), "cold turn hit a cache")
    }

    func testGLMBudgetPreservesVerifyStagingAndFreeFloorAtFullSlots() {
        let gib = 1024 * 1024 * 1024
        let layer = ConversationCacheMemoryBudget.glmGeometry(
            latentBytesPerToken: 1_024, pooledBytesPerKey: 256,
            rawKeyBytesPerToken: 256, rawGateBytesPerToken: 256,
            kpool: 4, maxTrim: 16, step: 256)
        for available in [24 * gib, 26 * gib, 80 * gib] {
            let budget = ConversationCacheMemoryBudget(probe: .init(identity: "full-slots-\(available)") {
                .init(availableBytes: available, physicalBytes: 256 * gib)
            })
            budget.configure(maxContextTokens: 200_000, slots: 4, residentTokens: 65_536, verifyBytes: gib)
            budget.observe(geometry: .init(fixedRowBytes: layer.fixedRowBytes * 48,
                                           bytesPerToken: layer.bytesPerToken * 48))
            XCTAssertEqual(budget.hotByteLimit(), 0,
                           "even corrected geometry cannot spend full-slot/head/verify/floor reserves")
            XCTAssertFalse(budget.admitsStaging(bytes: gib))
        }
    }

    func testLiveGLMSnapshotSurvivesOversizedLogicalPoolAtFourSlots() async throws {
        // XCTest async tasks need their own task-local CPU device scope.
        try await Device.withDefaultDevice(Device(.cpu)) {
            let gib = 1024 * 1024 * 1024
            // 256 GiB Studio, ~175 GB resident model. Free + inactive + purgeable
            // pages from the live defect sample; no model or tensor evaluation.
            let available = (4_223_692 + 371_987 + 28_736) * 16_384
            let tokens = int32Range(0..<4_598)
            var layers: [KVCache] = []
            for index in 0..<45 {
                if index % 4 == 3 {
                    // Preserve the GLM tensor layouts in a metadata-only container:
                    // GLM's state getter creates an empty scalar-backed array
                    // that requires Metal even when only reading byte counts.
                    let layer = ArraysCache(size: 6)
                    layer.state = [
                        MLXArray.arange(2_359_296, dtype: .float32, stream: .cpu)
                            .asType(.bfloat16, stream: .cpu).reshaped([1, 1, 4_608, 512], stream: .cpu),
                        MLXArray.arange(147_072, dtype: .float32, stream: .cpu)
                            .asType(.bfloat16, stream: .cpu).reshaped([1, 1_149, 128], stream: .cpu),
                        MLXArray.arange(256, dtype: .float32, stream: .cpu)
                            .asType(.bfloat16, stream: .cpu).reshaped([1, 2, 128], stream: .cpu),
                        MLXArray.arange(256, dtype: .float32, stream: .cpu)
                            .asType(.bfloat16, stream: .cpu).reshaped([1, 2, 128], stream: .cpu),
                        MLXArray.arange(2_432, dtype: .float32, stream: .cpu)
                            .asType(.bfloat16, stream: .cpu).reshaped([1, 19, 128], stream: .cpu),
                        MLXArray.arange(2_432, dtype: .float32, stream: .cpu)
                            .asType(.bfloat16, stream: .cpu).reshaped([1, 19, 128], stream: .cpu),
                    ]
                    layer.offset = tokens.count
                    layers.append(layer)
                } else {
                    let layer = MambaCache()
                    layer.state = [
                        MLXArray.arange(73_728, dtype: .float32, stream: .cpu)
                            .asType(.bfloat16, stream: .cpu).reshaped([1, 3, 24_576], stream: .cpu),
                        MLXArray.arange(1_048_576, dtype: .float32, stream: .cpu)
                            .asType(.float32, stream: .cpu).reshaped([1, 64, 128, 128], stream: .cpu),
                    ]
                    layer.offset = tokens.count
                    layers.append(layer)
                }
            }
            let snapshot = ConversationCacheLayers(layers, promptSnapshot: true, resumeBoundaryPlan: true)
            let entryBytes = ConversationCacheMemoryBudget.tensorBytes(snapshot) + tokens.count * 4
            XCTAssertEqual(entryBytes, 202_896_600)
            // Live ordinary CB has no admitted native capability. Also exercise a
            // native verify window: its existing target/head reserve must survive.
            for verifyBytes in [0, gib] {
                let budget = ConversationCacheMemoryBudget(probe: .init(identity: "live-glm-\(verifyBytes)") {
                    .init(availableBytes: available, physicalBytes: 256 * gib)
                })
                budget.configure(maxContextTokens: 200_000, slots: 4,
                                 residentTokens: 102_400 * 256, verifyBytes: verifyBytes)
                let sparse = ConversationCacheMemoryBudget.glmGeometry(
                    latentBytesPerToken: 1_024, pooledBytesPerKey: 256,
                    rawKeyBytesPerToken: 256, rawGateBytesPerToken: 256,
                    kpool: 4, maxTrim: 16, step: 256)
                budget.observe(geometry: .init(
                    fixedRowBytes: 34 * (3 * 24_576 * 2 + 64 * 128 * 128 * 4) + 11 * sparse.fixedRowBytes,
                    bytesPerToken: 11 * sparse.bytesPerToken))
                XCTAssertEqual(budget.hotByteLimit(), 8 * gib)
                XCTAssertTrue(budget.admitsStaging(bytes: gib))
                let cache = makeConversationCacheForTest(memoryBudget: budget)
                let lease = await cache.begin(conversationKey: "conv:live-glm", incomingTokens: tokens,
                                              modelID: "glm-live", kvBits: nil)
                await cache.commit(try XCTUnwrap(lease), cache: snapshot, fullTokens: tokens)
                let stats = await cache.snapshotStats()
                XCTAssertEqual(stats.entries, 1)
                let warm = await cache.begin(conversationKey: "conv:live-glm", incomingTokens: tokens + [7],
                                             modelID: "glm-live", kvBits: nil)
                XCTAssertEqual(warm?.cachedPromptTokens, tokens.count)
                if let warm { await cache.abort(warm) }
            }
        }
    }

    func testReported108kGLMEntryFitsDefaultHotRetentionAfter2185() {
        let gib = 1 << 30
        let physical = 256 * gib
        let available = (4_223_692 + 371_987 + 28_736) * 16_384
        let fixed = 150_616_064 // recurrent state + GLM padding/raw windows
        let density = 11_968
        let reachableRowBytes = 800_000 * density + 4 * fixed
        let reserved = (physical + 9) / 10 + reachableRowBytes + reachableRowBytes / 20 + 2 * gib
        XCTAssertEqual(reachableRowBytes, 10_176_864_256)
        XCTAssertEqual(reserved, 40_320_981_811)
        let config = ConversationCache.Config.fromEnvironment([:])
        XCTAssertEqual(config.maxConversations, 64)
        XCTAssertEqual(config.maxTokens, 2_000_000)
        let budget = ConversationCacheMemoryBudget(probe: .init(identity: "reported-108k") {
            .init(availableBytes: available, physicalBytes: physical)
        })
        budget.configure(maxContextTokens: 200_000, slots: 4,
                         residentTokens: 26_214_400, verifyBytes: 0)
        budget.observe(geometry: .init(fixedRowBytes: fixed, bytesPerToken: density))
        XCTAssertEqual(budget.hotByteLimit(), 8 * gib)
        // The emitted decoded length includes codec metadata. Either this exact
        // measured entry or the padded tensor estimate fits the hot byte bound.
        XCTAssertLessThan(1_445_244_936, budget.hotByteLimit())
        for tokens in [108_380, 114_000] {
            XCTAssertLessThan(fixed + tokens * (density + 4), budget.hotByteLimit())
            XCTAssertLessThan(tokens, config.maxTokens)
        }
        // Before #2185, reserving the logical pool instead of reachable rows
        // consumed over 300 GB: the same measured host had no hot allowance.
        XCTAssertGreaterThan(26_214_400 * density, available)
    }

    func testLongGLMConversationBudgetPreservesServingFloors() {
        let gib = 1024 * 1024 * 1024
        let physical = 256 * gib
        let available = (4_223_692 + 371_987 + 28_736) * 16_384
        let sparse = ConversationCacheMemoryBudget.glmGeometry(
            latentBytesPerToken: 512 * 2, pooledBytesPerKey: 128 * 2,
            rawKeyBytesPerToken: 128 * 2, rawGateBytesPerToken: 128 * 2,
            kpool: 4, maxTrim: 16, step: 256)
        let recurrentBytes = 34 * (3 * 24_576 * 2 + 64 * 128 * 128 * 4)
        let density = 11 * sparse.bytesPerToken
        let fixed = recurrentBytes + 11 * sparse.fixedRowBytes
        XCTAssertEqual(recurrentBytes, 147_619_840)
        XCTAssertEqual(density, 11_968)
        let serving = 800_000 * density + fixed * 4
        let reserved = physical / 10 + 1 + serving + serving / 20 + 2 * gib
        for (tokens, expectedBytes) in [(100_000, 1_347_816_064), (128_000, 1_683_032_064)] {
            let entryBytes = fixed + tokens * (density + MemoryLayout<Int32>.stride)
            XCTAssertEqual(entryBytes, expectedBytes)
            XCTAssertGreaterThan(2 * (recurrentBytes + tokens * (density + 4)),
                                 KVDiskCacheStoreConfig.promotionCeilingHardMax)
            for (freeBytes, expectedLimit) in [(available, 8 * gib), (reserved, 0),
                                              (reserved + entryBytes - 1, entryBytes - 1),
                                              (reserved + entryBytes, entryBytes)] {
                let budget = ConversationCacheMemoryBudget(probe: .init(identity: "long-glm-\(tokens)-\(freeBytes)") {
                    .init(availableBytes: freeBytes, physicalBytes: physical)
                })
                budget.configure(maxContextTokens: 200_000, slots: 4,
                                 residentTokens: 26_214_400, verifyBytes: 0)
                budget.observe(geometry: .init(fixedRowBytes: fixed, bytesPerToken: density))
                XCTAssertEqual(budget.hotByteLimit(), expectedLimit)
                XCTAssertEqual(entryBytes <= budget.hotByteLimit(), expectedLimit >= entryBytes)
            }
        }
        let overflow = ConversationCacheMemoryBudget(probe: .init(identity: "long-glm-overflow") {
            .init(availableBytes: physical, physicalBytes: physical)
        })
        overflow.configure(maxContextTokens: Int.max, slots: 4, residentTokens: 26_214_400, verifyBytes: 0)
        overflow.observe(geometry: .init(fixedRowBytes: fixed, bytesPerToken: density))
        XCTAssertEqual(overflow.hotByteLimit(), 0)
    }

    func testLongPromptRemainsHotWhenColdCaptureIsRefused() async throws {
        try await Device.withDefaultDevice(Device(.cpu)) {
            let gib = 1024 * 1024 * 1024
            for (count, expectedBytes) in [(100_000, 1_347_816_064), (128_000, 1_683_032_064)] {
                let budget = ConversationCacheMemoryBudget(probe: .init(identity: "long-refused-cold-\(count)") {
                    .init(availableBytes: (4_223_692 + 371_987 + 28_736) * 16_384,
                          physicalBytes: 256 * gib)
                })
                budget.configure(maxContextTokens: 200_000, slots: 4,
                                 residentTokens: 26_214_400, verifyBytes: 0)
                let coldTier = FakeConversationColdTier(refuseCapture: true)
                let cache = makeConversationCacheForTest(coldTier: coldTier, memoryBudget: budget)
                let tokens = int32Range(0..<count)
                // Lazy CPU metadata carriers reproduce the GLM byte geometry;
                // no tensor values are evaluated or model loaded.
                let attention = KVCacheSimple()
                attention.state = (0..<2).map { _ in
                    MLXArray.arange(count * 1_496, dtype: .float32, stream: .cpu)
                        .reshaped([1, 1, count, 1_496], stream: .cpu)
                }
                let fixed = ArraysCache(size: 1)
                fixed.state = [MLXArray.arange(150_616_064 / 4, dtype: .float32, stream: .cpu)]
                let snapshot = ConversationCacheLayers([attention, fixed], promptSnapshot: true,
                                                       resumeBoundaryPlan: true)
                XCTAssertEqual(ConversationCacheMemoryBudget.tensorBytes(snapshot) + count * 4, expectedBytes)
                let lease = await cache.begin(conversationKey: "conv:long-refused", incomingTokens: tokens,
                                              modelID: "model-a", kvBits: nil, cold: coldContext(eligible: true))
                await cache.commit(try XCTUnwrap(lease), cache: snapshot, fullTokens: tokens,
                                   cold: coldContext(eligible: true))
                XCTAssertEqual(coldTier.captureAttemptCount, 1)
                XCTAssertEqual(coldTier.enqueueCount, 0)
                let stats = await cache.snapshotStats()
                XCTAssertEqual(stats.entries, 1)
                let hit = await cache.begin(conversationKey: "conv:long-refused", incomingTokens: tokens + [7],
                                            modelID: "model-a", kvBits: nil, cold: coldContext(eligible: true))
                XCTAssertEqual(hit?.cachedPromptTokens, count)
                if let hit { await cache.abort(hit) }
            }
        }
    }

    func testLogicalPoolCapStillReservesFullRowsAndFailsClosedUnderPressure() {
        let gib = 1024 * 1024 * 1024
        let physical = 256 * gib
        let floor = physical / 10 + 1
        // Full four-row GLM geometry from the live model, not 48 sparse layers.
        let fixed = 34 * (3 * 24_576 * 2 + 64 * 128 * 128 * 4) + 11 * 272_384
        let density = 11 * 1_088
        let serving = 800_000 * density + fixed * 4
        let reserved = floor + serving + serving / 20 + 2 * gib
        for pool in [65_536, 800_000, 26_214_400, Int.max] {
            for extra in [0, 1, 4_096] {
                let budget = ConversationCacheMemoryBudget(probe: .init(identity: "pool-floor-\(pool)-\(extra)") {
                    .init(availableBytes: reserved + extra, physicalBytes: physical)
                })
                budget.configure(maxContextTokens: 200_000, slots: 4, residentTokens: pool, verifyBytes: 0)
                budget.observe(geometry: .init(fixedRowBytes: fixed, bytesPerToken: density))
                XCTAssertEqual(budget.hotByteLimit(), extra)
                XCTAssertEqual(budget.admitsStaging(bytes: gib), extra > 0)
            }
        }
        let overflow = ConversationCacheMemoryBudget(probe: .init(identity: "row-overflow") {
            .init(availableBytes: physical, physicalBytes: physical)
        })
        overflow.configure(maxContextTokens: Int.max, slots: 4, residentTokens: 1, verifyBytes: 0)
        overflow.observe(geometry: .init(bytesPerToken: density))
        XCTAssertEqual(overflow.hotByteLimit(), 0)
    }

    func testGLMPromptSnapshotBudgetCountsPaddedTargetAndHeadBuffers() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KV_ENABLE_MLX_TESTS"] == "1",
                          "requires MLX runtime (set KV_ENABLE_MLX_TESTS=1 on a capable host)")
        let target = GLM5NextAttentionCache(kpool: 4)
        let head = GLM5NextAttentionCache(kpool: 4)
        _ = target.appendLatent(MLXArray([Float(1), 2, 3], [1, 1, 3, 1]))
        _ = head.appendLatent(MLXArray([Float(4), 5, 6], [1, 1, 3, 1]))
        let snapshot = ConversationCacheLayers([target], promptSnapshot: true,
            nativeMTPDrafter: NativeMTPDrafterPrefixSnapshot(
                cache: [head.copy()], nextPosition: 3, foldedNextToken: 7), resumeBoundaryPlan: true)
        let logicalBytes = (target.state + head.state).reduce(0) { $0 + $1.nbytes }
        let backingBytes = (target.innerState() + head.innerState()).reduce(0) { $0 + $1.nbytes }
        XCTAssertGreaterThan(backingBytes, logicalBytes, "the fixture must retain step-rounded padding")
        XCTAssertEqual(ConversationCacheMemoryBudget.tensorBytes(snapshot), backingBytes,
                       "both the target and copied MTP head must charge their complete retained buffers")
        let gib = 1024 * 1024 * 1024
        let physical = 64 * gib
        let available = physical / 10 + 2 * gib + 1_000_000
        let budget = ConversationCacheMemoryBudget(probe: .init(identity: "glm-padding-test") {
            NativeMTPRoundSystemMemorySample(availableBytes: available, physicalBytes: physical)
        })
        budget.configure(maxContextTokens: 3_000, slots: 1, residentTokens: 3_000, verifyBytes: 0)
        budget.observe(layers: snapshot, tokenCount: 3)
        let variableBytes = logicalBytes / 3 * 3_000
        let servingBytes = 255 * 4 * 2 + variableBytes
        let expected = available - (physical / 10 + 1) - 2 * gib - servingBytes - servingBytes / 20
        XCTAssertEqual(budget.hotByteLimit(), expected,
                       "padding is reserved once per row while valid-token state scales to full context")
        XCTAssertGreaterThan(budget.hotByteLimit(), 900_000,
                             "short warmup padding must not inflate per-token density")
    }

    func testUnknownMemorySampleDeclinesOpportunisticAllocations() {
        let budget = ConversationCacheMemoryBudget(probe: .init(identity: "unavailable") { nil })
        XCTAssertEqual(budget.hotByteLimit(), 0)
        XCTAssertFalse(budget.admitsStaging(bytes: 1))
    }

    func testCompletionResultClampsCachedTokensToPromptTokens() {
        let completion = CompletionResult(
            content: "ok",
            finishReason: "stop",
            promptTokens: 10,
            cachedPromptTokens: 11,
            kvCacheBytesReused: 123,
            completionTokens: 1,
            settlementDisposition: .eligibleOwner
        )
        XCTAssertEqual(completion.cachedPromptTokens, 10)
        XCTAssertEqual(completion.kvCacheReuseRatio, 1.0)
        XCTAssertEqual(completion.kvCacheBytesReused, 123)
    }

    func testCompletionResultZerosReuseTelemetryWithoutCachedTokens() {
        let completion = CompletionResult(
            content: "ok",
            finishReason: "stop",
            promptTokens: 0,
            cachedPromptTokens: 4,
            kvCacheBytesReused: 123,
            completionTokens: 1,
            settlementDisposition: .eligibleOwner
        )
        XCTAssertEqual(completion.cachedPromptTokens, 0)
        XCTAssertEqual(completion.kvCacheReuseRatio, 0)
        XCTAssertEqual(completion.kvCacheBytesReused, 0)
    }

    func testCachedPromptUTF8BytesUsesDecodedCachedPrefix() {
        let bytes = ModelRuntime.cachedPromptUTF8Bytes(
            promptTokenIds: [1, 2, 3, 4],
            cachedPromptTokens: 3,
            decode: { tokens in
                XCTAssertEqual(tokens, [1, 2, 3])
                return "hi µ"
            }
        )
        XCTAssertEqual(bytes, "hi µ".utf8.count)
    }

    func testCommitReplacingConsumedRetainedHandleDoesNotDiscardNewOwner() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let handle = try await allocator.allocate(
            conversationKey: "conv:retained",
            initialCapacityTokens: 64,
            maxLogicalTokens: 80,
            initialTokens: 64
        )
        let oldRetained = try await allocator.retain(handle)
        let recorder = RetainedDiscardRecorder()
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let seedTokens = int32Range(0..<64)
        let seed = await cache.begin(
            conversationKey: "conv:retained",
            incomingTokens: seedTokens,
            modelID: "model-a",
            kvBits: nil
        )
        await cache.commit(
            seed!,
            cache: ConversationCacheLayers(
                [trimmableCache(offset: seedTokens.count)],
                retainedPagedKVSequence: oldRetained,
                discardRetainedPagedKVSequence: { retained, _ in
                    await recorder.record(retained)
                }
            ),
            fullTokens: seedTokens
        )

        let hit = await cache.begin(
            conversationKey: "conv:retained",
            incomingTokens: seedTokens + [64],
            modelID: "model-a",
            kvBits: nil,
            allowRetainedPagedKVHandoff: true
        )
        _ = try await allocator.reattach(oldRetained, conversationKey: "conv:retained", trimToLogicalTokens: 64)
        let newRetained = try await allocator.retain(handle)
        await cache.commit(
            hit!,
            cache: ConversationCacheLayers(
                [trimmableCache(offset: 65)],
                retainedPagedKVSequence: newRetained,
                discardRetainedPagedKVSequence: { retained, _ in
                    await recorder.record(retained)
                }
            ),
            fullTokens: seedTokens + [64]
        )

        let discardCount = await recorder.count()
        XCTAssertEqual(discardCount, 0)
        let reattached = try await allocator.reattach(
            newRetained,
            conversationKey: "conv:retained",
            trimToLogicalTokens: 64
        )
        try await allocator.release(reattached)
    }

    func testRetainedPagedKVRequiresExplicitHandoffOptIn() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let retained = try await retainedSequence(
            allocator: allocator,
            conversationKey: "conv:handoff",
            tokenCount: 64
        )
        let recorder = RetainedDiscardRecorder()
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let seedTokens = int32Range(0..<64)
        let seed = await cache.begin(
            conversationKey: "conv:handoff",
            incomingTokens: seedTokens,
            modelID: "model-a",
            kvBits: nil
        )
        await cache.commit(
            seed!,
            cache: ConversationCacheLayers(
                [trimmableCache(offset: seedTokens.count)],
                retainedPagedKVSequence: retained,
                discardRetainedPagedKVSequence: { retained, key in
                    await recorder.record(retained)
                    try? await allocator.discardRetained(retained, conversationKey: key)
                }
            ),
            fullTokens: seedTokens
        )

        let hit = await cache.begin(
            conversationKey: "conv:handoff",
            incomingTokens: seedTokens + [64],
            modelID: "model-a",
            kvBits: nil
        )

        XCTAssertEqual(hit?.cachedPromptTokens, 0)
        let discardCount = await recorder.count()
        XCTAssertEqual(discardCount, 1)
        await cache.abort(hit!)
        await assertRetainedSequenceDiscarded(retained, allocator: allocator, conversationKey: "conv:handoff")
    }

    func testPurgeHotDiscardsRetainedPagedKVOwner() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let retained = try await retainedSequence(
            allocator: allocator,
            conversationKey: "conv:purge",
            tokenCount: 64
        )
        let recorder = RetainedDiscardRecorder()
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let tokens = int32Range(0..<64)
        let seed = await cache.begin(
            conversationKey: "conv:purge",
            incomingTokens: tokens,
            modelID: "model-a",
            kvBits: nil
        )
        await cache.commit(
            seed!,
            cache: ConversationCacheLayers(
                [trimmableCache(offset: tokens.count)],
                retainedPagedKVSequence: retained,
                discardRetainedPagedKVSequence: { retained, key in
                    await recorder.record(retained)
                    try? await allocator.discardRetained(retained, conversationKey: key)
                }
            ),
            fullTokens: tokens
        )

        let hadHot = await cache.purgeHot(conversationKey: "conv:purge")

        XCTAssertTrue(hadHot)
        let discardCount = await recorder.count()
        XCTAssertEqual(discardCount, 1)
        await assertRetainedSequenceDiscarded(retained, allocator: allocator, conversationKey: "conv:purge")
    }

    func testFencedCommitDiscardsNewRetainedPagedKVOwner() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let retained = try await retainedSequence(
            allocator: allocator,
            conversationKey: "conv:fenced",
            tokenCount: 64
        )
        let recorder = RetainedDiscardRecorder()
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let tokens = int32Range(0..<64)
        let lease = await cache.begin(
            conversationKey: "conv:fenced",
            incomingTokens: tokens,
            modelID: "model-a",
            kvBits: nil
        )
        _ = await cache.purgeHot(conversationKey: "conv:fenced")

        await cache.commit(
            lease!,
            cache: ConversationCacheLayers(
                [trimmableCache(offset: tokens.count)],
                retainedPagedKVSequence: retained,
                discardRetainedPagedKVSequence: { retained, key in
                    await recorder.record(retained)
                    try? await allocator.discardRetained(retained, conversationKey: key)
                }
            ),
            fullTokens: tokens
        )

        let discardCount = await recorder.count()
        XCTAssertEqual(discardCount, 1)
        await assertRetainedSequenceDiscarded(retained, allocator: allocator, conversationKey: "conv:fenced")
    }

    func testCommitFencedDuringReplacementDiscardDoesNotPublishOrLeakNewRetainedOwner() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 64)
        let oldRetained = try await retainedSequence(
            allocator: allocator,
            conversationKey: "conv:commit-race",
            tokenCount: 64
        )
        let newRetained = try await retainedSequence(
            allocator: allocator,
            conversationKey: "conv:commit-race",
            tokenCount: 65
        )
        let oldDiscardGate = RetainedDiscardGate()
        let newRecorder = RetainedDiscardRecorder()
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let seedTokens = int32Range(0..<64)
        let seed = await cache.begin(
            conversationKey: "conv:commit-race",
            incomingTokens: seedTokens,
            modelID: "model-a",
            kvBits: nil
        )
        await cache.commit(
            seed!,
            cache: ConversationCacheLayers(
                [trimmableCache(offset: seedTokens.count)],
                retainedPagedKVSequence: oldRetained,
                discardRetainedPagedKVSequence: { retained, key in
                    try? await allocator.discardRetained(retained, conversationKey: key)
                    await oldDiscardGate.pauseUntilReleased()
                }
            ),
            fullTokens: seedTokens
        )

        let staleLease = ConversationCacheLease(
            key: "conv:commit-race",
            keyHash: "commit-race",
            incomingTokens: seedTokens + [64],
            modelID: "model-a",
            kvBits: nil,
            reusableCache: nil,
            cachedPromptTokens: 0,
            lcp: 0,
            trimBy: 0,
            localPurgeStamp: 0,
            globalPurgeStamp: 0
        )
        let commitTask = Task {
            await cache.commit(
                staleLease,
                cache: ConversationCacheLayers(
                    [self.trimmableCache(offset: seedTokens.count + 1)],
                    retainedPagedKVSequence: newRetained,
                    discardRetainedPagedKVSequence: { retained, key in
                        await newRecorder.record(retained)
                        try? await allocator.discardRetained(retained, conversationKey: key)
                    }
                ),
                fullTokens: seedTokens + [64]
            )
        }
        await oldDiscardGate.waitUntilPaused()
        _ = await cache.purgeHot(conversationKey: "conv:commit-race")
        await oldDiscardGate.release()
        await commitTask.value

        let stats = await cache.snapshotStats()
        XCTAssertEqual(stats.entries, 0)
        let newDiscardCount = await newRecorder.count()
        XCTAssertEqual(newDiscardCount, 1)
        await assertRetainedSequenceDiscarded(newRetained, allocator: allocator, conversationKey: "conv:commit-race")
    }

    func testCommitFencedDuringLimitEnforcementSkipsColdPersist() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 32)
        let victimRetained = try await retainedSequence(
            allocator: allocator,
            conversationKey: "conv:victim",
            tokenCount: 64
        )
        let currentRetained = try await retainedSequence(
            allocator: allocator,
            conversationKey: "conv:cold-race",
            tokenCount: 64
        )
        let victimDiscardGate = RetainedDiscardGate()
        let currentRecorder = RetainedDiscardRecorder()
        let coldTier = FakeConversationColdTier()
        let cache = makeConversationCacheForTest(
            config: .init(maxConversations: 1, maxTokens: 200_000, ttlSeconds: 900),
            coldTier: coldTier
        )
        let victimTokens = int32Range(0..<64)
        let victimSeed = await cache.begin(
            conversationKey: "conv:victim",
            incomingTokens: victimTokens,
            modelID: "model-a",
            kvBits: nil,
            now: Date(timeIntervalSince1970: 1_000)
        )
        await cache.commit(
            victimSeed!,
            cache: ConversationCacheLayers(
                [trimmableCache(offset: victimTokens.count)],
                retainedPagedKVSequence: victimRetained,
                discardRetainedPagedKVSequence: { retained, key in
                    try? await allocator.discardRetained(retained, conversationKey: key)
                    await victimDiscardGate.pauseUntilReleased()
                }
            ),
            fullTokens: victimTokens,
            now: Date(timeIntervalSince1970: 1_000)
        )

        let currentTokens = int32Range(100..<164)
        let currentLease = await cache.begin(
            conversationKey: "conv:cold-race",
            incomingTokens: currentTokens,
            modelID: "model-a",
            kvBits: nil,
            now: Date(timeIntervalSince1970: 1_100),
            cold: coldContext(eligible: true)
        )
        let commitTask = Task {
            await cache.commit(
                currentLease!,
                cache: ConversationCacheLayers(
                    [self.trimmableCache(offset: currentTokens.count)],
                    retainedPagedKVSequence: currentRetained,
                    discardRetainedPagedKVSequence: { retained, key in
                        await currentRecorder.record(retained)
                        try? await allocator.discardRetained(retained, conversationKey: key)
                    }
                ),
                fullTokens: currentTokens,
                now: Date(timeIntervalSince1970: 1_100),
                cold: self.coldContext(eligible: true)
            )
        }
        await victimDiscardGate.waitUntilPaused()
        _ = await cache.purgeHot(conversationKey: "conv:cold-race")
        await victimDiscardGate.release()
        await commitTask.value

        let currentDiscardCount = await currentRecorder.count()
        XCTAssertEqual(currentDiscardCount, 1)
        XCTAssertEqual(coldTier.captureCount, 0)
        XCTAssertEqual(coldTier.enqueueCount, 0)
        await assertRetainedSequenceDiscarded(currentRetained, allocator: allocator, conversationKey: "conv:cold-race")
    }

    private func coldContext(eligible: Bool) -> ConversationColdContext {
        ConversationColdContext(
            eligible: eligible,
            identity: KVIdentityCore(
                requestModel: "model-a",
                servedModelID: "model-a",
                modelSHA256: String(repeating: "b", count: 64),
                catalogRevision: "r",
                tokenizerID: "model-a",
                tokenizerConfigSHA256: String(repeating: "c", count: 64),
                chatTemplateSHA256: String(repeating: "d", count: 64),
                kvBits: nil,
                kvGroupSize: nil,
                kvQuantMode: nil,
                kvQuantPolicy: nil
            )
        )
    }

    private func int32Range(_ range: Range<Int>) -> [Int32] {
        range.map(Int32.init)
    }

    private func retainedSequence(
        allocator: PagedKVBlockAllocator,
        conversationKey: String,
        tokenCount: Int
    ) async throws -> PagedKVRetainedSequence {
        let handle = try await allocator.allocate(
            conversationKey: conversationKey,
            initialCapacityTokens: tokenCount,
            maxLogicalTokens: tokenCount + 16,
            initialTokens: tokenCount
        )
        return try await allocator.retain(handle)
    }

    private func assertRetainedSequenceDiscarded(
        _ retained: PagedKVRetainedSequence,
        allocator: PagedKVBlockAllocator,
        conversationKey: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await allocator.reattach(retained, conversationKey: conversationKey)
            XCTFail("retained sequence was still reattachable", file: file, line: line)
        } catch PagedKVAllocatorError.unknownHandle {
        } catch {
            XCTFail("unexpected retained sequence error: \(error)", file: file, line: line)
        }
    }

    // MARK: - Hybrid (recurrent) checkpoint reuse

    private static let imStart: Int32 = 7
    private static let vocabulary: [Int: String] = [100: "system", 101: "user", 102: "assistant", 103: "us", 104: "er", 10: "\n"]

    private func decodeFake(_ ids: [Int]) -> String {
        ids.map { Self.vocabulary[$0] ?? "x" }.joined()
    }

    private func turn(_ role: Int32, filler: Int) -> [Int32] {
        [Self.imStart, role, 10] + Array(repeating: Int32(1), count: filler)
    }

    func testRecurrentCheckpointPositionsPickScaffoldEndAndLastTurnStart() {
        // system(40) | user(20) | assistant(10) | user(5) | assistant header
        let prompt = turn(100, filler: 40) + turn(101, filler: 20) + turn(102, filler: 10) + turn(101, filler: 5) + [Self.imStart, 102, 10]
        let positions = ConversationCache.recurrentCheckpointPositions(
            promptTokenIds: prompt, imStartTokenID: Self.imStart, hybrid: true, decode: decodeFake)
        XCTAssertEqual(positions, [43, 87])
        XCTAssertEqual(prompt[43], Self.imStart)
        XCTAssertEqual(prompt[87], Self.imStart)
    }

    func testRecurrentCheckpointPositionsDetectUserRoleAcrossTokenSplits() {
        let prompt = turn(100, filler: 40) + [Self.imStart, 103, 104, 10] + Array(repeating: Int32(1), count: 5) + [Self.imStart, 102, 10]
        let positions = ConversationCache.recurrentCheckpointPositions(
            promptTokenIds: prompt, imStartTokenID: Self.imStart, hybrid: true, decode: decodeFake)
        XCTAssertEqual(positions, [43, 52])
    }

    func testRecurrentCheckpointPositionsEmptyWhenInapplicable() {
        let prompt = turn(100, filler: 40) + turn(101, filler: 20) + [Self.imStart, 102, 10]
        XCTAssertEqual(ConversationCache.recurrentCheckpointPositions(
            promptTokenIds: prompt, imStartTokenID: Self.imStart, hybrid: false, decode: decodeFake), [], "non-hybrid")
        XCTAssertEqual(ConversationCache.recurrentCheckpointPositions(
            promptTokenIds: prompt, imStartTokenID: nil, hybrid: true, decode: decodeFake), [], "no <|im_start|> id")
        XCTAssertEqual(ConversationCache.recurrentCheckpointPositions(
            promptTokenIds: Array(repeating: 1, count: 80), imStartTokenID: Self.imStart, hybrid: true, decode: decodeFake), [], "absent")
        let short = turn(100, filler: 5) + turn(101, filler: 5) + [Self.imStart, 102, 10]
        XCTAssertEqual(ConversationCache.recurrentCheckpointPositions(
            promptTokenIds: short, imStartTokenID: Self.imStart, hybrid: true, decode: decodeFake), [], "below lcpThreshold")
        // First user turn IS the last marker (no generation header): one checkpoint.
        let single = turn(100, filler: 40) + turn(101, filler: 5)
        XCTAssertEqual(ConversationCache.recurrentCheckpointPositions(
            promptTokenIds: single, imStartTokenID: Self.imStart, hybrid: true, decode: decodeFake), [43])
    }

    func testSelectRecurrentCheckpointTakesLargestWithinCommonPrefix() {
        let checkpoints = [40, 70, 89].map { RecurrentStateCheckpoint(tokenCount: $0, states: [:]) }
        XCTAssertEqual(ConversationCache.selectRecurrentCheckpoint(checkpoints, lcp: 89)?.tokenCount, 89, "reply-end match")
        XCTAssertEqual(ConversationCache.selectRecurrentCheckpoint(checkpoints, lcp: 75)?.tokenCount, 70, "full-history match")
        XCTAssertEqual(ConversationCache.selectRecurrentCheckpoint(checkpoints, lcp: 70)?.tokenCount, 70)
        XCTAssertEqual(ConversationCache.selectRecurrentCheckpoint(checkpoints, lcp: 69)?.tokenCount, 40, "scaffold-only match")
        XCTAssertNil(ConversationCache.selectRecurrentCheckpoint(checkpoints, lcp: 39))
        XCTAssertNil(ConversationCache.selectRecurrentCheckpoint(
            [RecurrentStateCheckpoint(tokenCount: 20, states: [:])], lcp: 64), "below lcpThreshold")
    }

    private func seedHybridEntry(
        _ cache: ConversationCache, key: String, tokens: [Int32], checkpoints: [Int]
    ) async -> (attention: KVCacheSimple, recurrent: MambaCache) {
        let seed = await cache.begin(conversationKey: key, incomingTokens: tokens, modelID: "hybrid", kvBits: nil)
        let attention = trimmableCache(offset: tokens.count)
        let recurrent = MambaCache()
        let stored = checkpoints.map { RecurrentStateCheckpoint(tokenCount: $0, states: [1: []]) }
        await cache.commit(seed!, cache: ConversationCacheLayers([attention, recurrent], recurrentCheckpoints: stored), fullTokens: tokens)
        return (attention, recurrent)
    }

    func testHybridEntryHitsFullHistoryCheckpoint() async {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let stored = int32Range(0..<90)
        let layers = await seedHybridEntry(cache, key: "conv:hybrid", tokens: stored, checkpoints: [40, 70])

        let incoming = int32Range(0..<75) + int32Range(500..<520)
        let hit = await cache.begin(conversationKey: "conv:hybrid", incomingTokens: incoming, modelID: "hybrid", kvBits: nil)
        XCTAssertEqual(hit?.cachedPromptTokens, 70)
        XCTAssertEqual(hit?.lcp, 70)
        XCTAssertEqual(hit?.trimBy, 20)
        XCTAssertEqual(layers.attention.offset, 70, "attention layers trimmed to the checkpoint")
        XCTAssertEqual(hit?.reusableCanonicalPromptTokens, int32Range(0..<70))
        XCTAssertEqual(hit?.reusableCache?.recurrentCheckpoints.map(\.tokenCount), [40, 70])
        await cache.abort(hit!)
    }

    func testHybridEntryScaffoldOnlyMatchHitsFirstCheckpoint() async {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let stored = int32Range(0..<90)
        let layers = await seedHybridEntry(cache, key: "conv:hybrid", tokens: stored, checkpoints: [40, 70])

        let incoming = int32Range(0..<50) + int32Range(500..<540)
        let hit = await cache.begin(conversationKey: "conv:hybrid", incomingTokens: incoming, modelID: "hybrid", kvBits: nil)
        XCTAssertEqual(hit?.cachedPromptTokens, 40)
        XCTAssertEqual(hit?.lcp, 40)
        XCTAssertEqual(layers.attention.offset, 40)
        await cache.abort(hit!)
    }

    func testHybridEntryMissesWhenPrefixStopsBeforeEveryCheckpoint() async {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let stored = int32Range(0..<90)
        let layers = await seedHybridEntry(cache, key: "conv:hybrid", tokens: stored, checkpoints: [40, 70])

        let incoming = int32Range(0..<36) + int32Range(500..<540)
        let miss = await cache.begin(conversationKey: "conv:hybrid", incomingTokens: incoming, modelID: "hybrid", kvBits: nil)
        XCTAssertEqual(miss?.cachedPromptTokens, 0)
        XCTAssertNil(miss?.reusableCache, "recurrent_checkpoint_diverged is a miss")
        XCTAssertEqual(layers.attention.offset, 90, "a miss trims nothing")
        await cache.abort(miss!)
    }

    func testHybridEntryWithoutCheckpointStaysNotTrimmable() async {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let stored = int32Range(0..<90)
        _ = await seedHybridEntry(cache, key: "conv:hybrid", tokens: stored, checkpoints: [])

        let miss = await cache.begin(conversationKey: "conv:hybrid", incomingTokens: stored + [999], modelID: "hybrid", kvBits: nil)
        XCTAssertEqual(miss?.cachedPromptTokens, 0)
        XCTAssertNil(miss?.reusableCache)
        await cache.abort(miss!)
    }

    func testHybridCheckpointHitRestoresRecurrentState() async throws {
        guard PagedKVMetallibGate.defaultMetallibExists() else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let stored = int32Range(0..<90)
        let seed = await cache.begin(conversationKey: "conv:hybrid", incomingTokens: stored, modelID: "hybrid", kvBits: nil)
        let attention = trimmableCache(offset: stored.count)
        let recurrent = MambaCache()
        recurrent.state = [MLXArray([Float(9)]), MLXArray([Float(9)])]
        let checkpointState = [MLXArray([Float(1)]), MLXArray([Float(2)])]
        await cache.commit(
            seed!,
            cache: ConversationCacheLayers([attention, recurrent], recurrentCheckpoints: [
                RecurrentStateCheckpoint(tokenCount: 70, states: [1: checkpointState]),
            ]),
            fullTokens: stored)

        let hit = await cache.begin(conversationKey: "conv:hybrid", incomingTokens: int32Range(0..<80) + [999], modelID: "hybrid", kvBits: nil)
        XCTAssertEqual(hit?.cachedPromptTokens, 70)
        XCTAssertEqual(recurrent.state.count, 2)
        XCTAssertTrue(recurrent.state[0] === checkpointState[0])
        XCTAssertTrue(recurrent.state[1] === checkpointState[1])
        await cache.abort(hit!)
    }

    /// Issue 2430: a serial hybrid turn that ended on the model's own stop
    /// publishes its prompt checkpoints only. A later turn that extends past
    /// the whole stored history (lcp = 1,500) still resumes from the prompt
    /// checkpoint (1,100), never from the live recurrent state that saw EOS.
    /// Empty checkpoint states keep the test free of MLX allocations, so it
    /// runs on hosts without a metallib; `testHybridCheckpointHitRestoresRecurrentState`
    /// covers restoring the checkpoint's tensors.
    func testSerialHybridModelStopEntryResumesFromPromptCheckpoint() async throws {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let stored = int32Range(0..<1500)
        let seedValue = await cache.begin(
            conversationKey: "conv:hybrid-eos", incomingTokens: int32Range(0..<1200), modelID: "hybrid", kvBits: nil)
        let seed = try XCTUnwrap(seedValue)
        let attention = trimmableCache(offset: stored.count)
        let recurrent = MambaCache()
        guard case .commit(let checkpoints) = ModelRuntime.serialConversationCacheCheckpoints(
            promptCheckpoints: [RecurrentStateCheckpoint(tokenCount: 1100, states: [1: []])],
            cache: [attention, recurrent],
            tokenCount: stored.count,
            terminalModelStopStripped: true,
            unreturnedTokenCount: 1
        ) else {
            return XCTFail("prompt checkpoint must be committed")
        }
        XCTAssertEqual(checkpoints.map(\.tokenCount), [1100], "no terminal checkpoint at 1500")
        await cache.commit(
            seed, cache: ConversationCacheLayers([attention, recurrent], recurrentCheckpoints: checkpoints),
            fullTokens: stored)

        let hitValue = await cache.begin(
            conversationKey: "conv:hybrid-eos", incomingTokens: stored + int32Range(5000..<5040), modelID: "hybrid", kvBits: nil)
        let hit = try XCTUnwrap(hitValue)
        XCTAssertEqual(hit.cachedPromptTokens, 1100, "resume at the prompt checkpoint, not the post-stop live state")
        XCTAssertEqual(hit.lcp, 1100)
        XCTAssertEqual(hit.trimBy, 400)
        XCTAssertEqual(attention.offset, 1100, "attention trimmed onto the checkpoint")
        XCTAssertEqual(hit.reusableCanonicalPromptTokens, int32Range(0..<1100))
        XCTAssertEqual(hit.reusableCache?.recurrentCheckpoints.map(\.tokenCount), [1100])
        await cache.abort(hit)
    }

    func testAbortWithReasonLogsOneLine() async throws {
        let cache = makeConversationCacheForTest()
        let leaseValue = await cache.begin(
            conversationKey: "conv:abort-reason", incomingTokens: int32Range(0..<64), modelID: "m", kvBits: nil)
        let lease = try XCTUnwrap(leaseValue)
        let logged = try await captureStderr {
            await cache.abort(lease, reason: "hybrid_terminal_stop_stripped")
        }
        XCTAssertTrue(
            logged.contains("event=conv_cache action=abort key_hash=\(lease.keyHash) reason=hybrid_terminal_stop_stripped"),
            logged)
        let silentValue = await cache.begin(
            conversationKey: "conv:abort-reason", incomingTokens: int32Range(0..<64), modelID: "m", kvBits: nil)
        let silent = try XCTUnwrap(silentValue)
        let none = try await captureStderr { await cache.abort(silent) }
        XCTAssertFalse(none.contains("action=abort"), "an abort without a reason stays silent")
    }

    private func captureStderr(_ operation: () async -> Void) async throws -> String {
        let pipe = Pipe()
        let savedStderr = dup(STDERR_FILENO)
        guard savedStderr >= 0 else { throw POSIXError(.EBADF) }
        defer {
            _ = dup2(savedStderr, STDERR_FILENO)
            close(savedStderr)
            pipe.fileHandleForReading.closeFile()
        }
        guard dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO) >= 0 else { throw POSIXError(.EBADF) }
        await operation()
        guard dup2(savedStderr, STDERR_FILENO) >= 0 else { throw POSIXError(.EBADF) }
        pipe.fileHandleForWriting.closeFile()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    func testSerialConversationCacheCommitTokensCutToCoveredLength() {
        let canonical = int32Range(0..<90)
        XCTAssertEqual(ModelRuntime.serialConversationCacheCommitTokens(canonicalTokens: canonical, coveredTokenCount: 89), int32Range(0..<89))
        XCTAssertEqual(ModelRuntime.serialConversationCacheCommitTokens(canonicalTokens: canonical, coveredTokenCount: 90), canonical)
        XCTAssertNil(ModelRuntime.serialConversationCacheCommitTokens(canonicalTokens: canonical, coveredTokenCount: 91))
    }

    /// A row stopped early at a serial tool boundary still publishes its prompt
    /// snapshot (prompt tokens only); a cache covering generated tokens does not.
    func testSerialStopTruncationKeepsOnlyPromptSnapshotCommittable() {
        XCTAssertTrue(ModelRuntime.serialConversationCacheCommittable(
            truncatedAtSerialStop: false, promptSnapshot: false, coveredTokenCount: 120, promptTokenCount: 100))
        XCTAssertTrue(ModelRuntime.serialConversationCacheCommittable(
            truncatedAtSerialStop: true, promptSnapshot: true, coveredTokenCount: 98, promptTokenCount: 100))
        XCTAssertTrue(ModelRuntime.serialConversationCacheCommittable(
            truncatedAtSerialStop: true, promptSnapshot: true, coveredTokenCount: 100, promptTokenCount: 100))
        XCTAssertFalse(ModelRuntime.serialConversationCacheCommittable(
            truncatedAtSerialStop: true, promptSnapshot: true, coveredTokenCount: 101, promptTokenCount: 100))
        XCTAssertFalse(ModelRuntime.serialConversationCacheCommittable(
            truncatedAtSerialStop: true, promptSnapshot: false, coveredTokenCount: 90, promptTokenCount: 100))
    }

    /// A batched hybrid first turn commits attention covering all but the last
    /// sampled token, empty recurrent layers and its checkpoints; `begin` must
    /// trim the attention layers exactly onto the largest checkpoint, including
    /// the reply-end checkpoint when the next turn repeats the answer.
    func testBatchedHybridEntryTrimsAttentionOntoCheckpoint() async {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let canonical = int32Range(0..<90)
        let seed = await cache.begin(conversationKey: "conv:batched", incomingTokens: int32Range(0..<80), modelID: "hybrid", kvBits: nil)
        let attention = trimmableCache(offset: 89)
        let fullTokens = ModelRuntime.serialConversationCacheCommitTokens(canonicalTokens: canonical, coveredTokenCount: 89)!
        await cache.commit(
            seed!,
            cache: ConversationCacheLayers([attention, MambaCache()], recurrentCheckpoints: [40, 70, 89].map {
                RecurrentStateCheckpoint(tokenCount: $0, states: [1: []])
            }),
            fullTokens: fullTokens)

        let hit = await cache.begin(conversationKey: "conv:batched", incomingTokens: int32Range(0..<89) + [999], modelID: "hybrid", kvBits: nil)
        XCTAssertEqual(hit?.cachedPromptTokens, 89)
        XCTAssertEqual(attention.offset, 89)
        await cache.abort(hit!)
    }

    private func seedRetainedHybridEntry(
        _ cache: ConversationCache,
        allocator: PagedKVBlockAllocator,
        recorder: RetainedDiscardRecorder,
        tokens: [Int32],
        checkpoints: [Int]
    ) async throws -> PagedKVRetainedSequence {
        let retained = try await retainedSequence(allocator: allocator, conversationKey: "conv:hybrid", tokenCount: tokens.count)
        let seed = await cache.begin(conversationKey: "conv:hybrid", incomingTokens: tokens, modelID: "hybrid", kvBits: nil)
        await cache.commit(
            seed!,
            cache: ConversationCacheLayers(
                [],
                retainedPagedKVSequence: retained,
                discardRetainedPagedKVSequence: { retained, key in
                    await recorder.record(retained)
                    try? await allocator.discardRetained(retained, conversationKey: key)
                },
                recurrentCheckpoints: checkpoints.map { RecurrentStateCheckpoint(tokenCount: $0, states: [1: []]) }
            ),
            fullTokens: tokens)
        return retained
    }

    /// SPEC-038 AC-26: a retained hybrid entry resumes from the largest
    /// checkpoint inside the shared prefix. The lease carries that checkpoint and
    /// reports it as the cached length, and the trim stays with the scheduler.
    func testRetainedHybridEntryLeasesLargestCheckpointAndLeavesTrimToScheduler() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 32)
        let recorder = RetainedDiscardRecorder()
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let retained = try await seedRetainedHybridEntry(
            cache, allocator: allocator, recorder: recorder, tokens: int32Range(0..<90), checkpoints: [40, 70])

        let hit = await cache.begin(
            conversationKey: "conv:hybrid",
            incomingTokens: int32Range(0..<75) + int32Range(500..<520),
            modelID: "hybrid",
            kvBits: nil,
            allowRetainedPagedKVHandoff: true)

        XCTAssertEqual(hit?.cachedPromptTokens, 70, "the serial checkpoint hit reports the same length")
        XCTAssertEqual(hit?.lcp, 70)
        XCTAssertEqual(hit?.trimBy, 20)
        XCTAssertEqual(hit?.recurrentCheckpoint?.tokenCount, 70)
        XCTAssertEqual(hit?.reusableCache?.retainedPagedKVSequence, retained)
        XCTAssertTrue(ModelRuntime.leaseHasUsableRetainedHandoff(hit!, modelHasRecurrentLayers: true))
        XCTAssertEqual(ModelRuntime.retainedRecurrentCheckpoints(for: hit).map(\.tokenCount), [40, 70])
        let discardsBeforeAbort = await recorder.count()
        XCTAssertEqual(discardsBeforeAbort, 0)
        await cache.abort(hit!)
        await assertRetainedSequenceDiscarded(retained, allocator: allocator, conversationKey: "conv:hybrid")
    }

    func testRetainedHybridEntryMissesWithoutCheckpointInPrefixAndDiscardsOwner() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 32)
        let recorder = RetainedDiscardRecorder()
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let retained = try await seedRetainedHybridEntry(
            cache, allocator: allocator, recorder: recorder, tokens: int32Range(0..<90), checkpoints: [40, 70])

        let miss = await cache.begin(
            conversationKey: "conv:hybrid",
            incomingTokens: int32Range(0..<36) + int32Range(500..<540),
            modelID: "hybrid",
            kvBits: nil,
            allowRetainedPagedKVHandoff: true)

        XCTAssertEqual(miss?.cachedPromptTokens, 0, "recurrent_checkpoint_diverged is a miss")
        XCTAssertNil(miss?.reusableCache)
        XCTAssertNil(miss?.recurrentCheckpoint)
        let discards = await recorder.count()
        XCTAssertEqual(discards, 1, "the retained owner is discarded exactly like other retained misses")
        await cache.abort(miss!)
        await assertRetainedSequenceDiscarded(retained, allocator: allocator, conversationKey: "conv:hybrid")
        let freeBlocks = await allocator.freeBlockCount()
        XCTAssertEqual(freeBlocks, 32)
        let next = await cache.begin(
            conversationKey: "conv:hybrid", incomingTokens: int32Range(0..<90), modelID: "hybrid", kvBits: nil)
        XCTAssertNil(next?.reusableCache, "no entry survives the miss")
        await cache.abort(next!)
    }

    private func trimmableCache(offset: Int) -> KVCacheSimple {
        let cache = KVCacheSimple()
        cache.offset = offset
        return cache
    }

    private func nonTrimmableCache(offset: Int) -> ArraysCache {
        let cache = ArraysCache(size: 1)
        cache.offset = offset
        return cache
    }
}

private actor RetainedDiscardRecorder {
    private var retained: [PagedKVRetainedSequence] = []

    func record(_ sequence: PagedKVRetainedSequence) {
        retained.append(sequence)
    }

    func count() -> Int {
        retained.count
    }
}

private actor CacheCompletionFlag {
    private(set) var isComplete = false

    func markComplete() {
        isComplete = true
    }
}

private actor RetainedDiscardGate {
    private var paused = false
    private var released = false
    private var pausedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilPaused() async {
        if paused { return }
        await withCheckedContinuation { continuation in
            pausedWaiters.append(continuation)
        }
    }

    func pauseUntilReleased() async {
        paused = true
        let waiters = pausedWaiters
        pausedWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private final class FakeConversationColdTier: ConversationColdTier, @unchecked Sendable {
    private let lock = NSLock()
    private let refuseCapture: Bool
    private var captureAttempts = 0
    private var captures: [ConversationColdSnapshot] = []
    private var enqueues: [ConversationColdSnapshot] = []

    init(refuseCapture: Bool = false) {
        self.refuseCapture = refuseCapture
    }

    var captureAttemptCount: Int {
        lock.lock(); defer { lock.unlock() }
        return captureAttempts
    }

    var captureCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return captures.count
    }

    var enqueueCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return enqueues.count
    }

    func sampledPurgeGeneration(conversationKey: String) async -> Int { 0 }

    func promoteCandidate(conversationKey: String, identity: KVIdentityCore) async -> ColdPromotionCandidate? { nil }

    func finishPromotion(_ candidate: ColdPromotionCandidate, accepted: Bool, rejectionReason: String?) async {}

    func captureSnapshot(
        conversationKey: String,
        layers: ConversationCacheLayers,
        fullTokens: [Int32],
        sampledPurgeGeneration: Int,
        identity: KVIdentityCore,
        nowMillis: Int
    ) -> ConversationColdSnapshot? {
        lock.lock(); defer { lock.unlock() }
        captureAttempts += 1
        guard !refuseCapture else { return nil }
        let snapshot = ConversationColdSnapshot(
            rawKey: conversationKey,
            tokens: fullTokens,
            layers: [],
            identity: Self.writeIdentity,
            sampledPurgeGeneration: sampledPurgeGeneration,
            commitSequence: captures.count + 1,
            createdAtMillis: nowMillis,
            eligibleUntilMillis: nowMillis,
            incarnation: "test"
        )
        captures.append(snapshot)
        return snapshot
    }

    func enqueuePersist(_ snapshot: ConversationColdSnapshot) {
        lock.lock()
        enqueues.append(snapshot)
        lock.unlock()
    }

    func cancelPendingPersist(conversationKey: String) async -> Bool { false }

    func cancelPendingPersists() async {}

    func drainPendingPersists(timeoutSeconds: Int) async {}

    func noteReadIdentityUnavailable(conversationKey: String) async {}

    func noteWriteSkippedIdentityUnavailable(conversationKey: String) async {}

    private static let writeIdentity = KVWriteIdentity(
        requestModel: "model-a",
        servedModelID: "model-a",
        modelSHA256: String(repeating: "b", count: 64),
        catalogRevision: "r",
        tokenizerID: "model-a",
        tokenizerConfigSHA256: String(repeating: "c", count: 64),
        chatTemplateSHA256: String(repeating: "d", count: 64),
        abiEpoch: 1,
        mlxSwiftLMRevision: "x",
        mlxVersion: "y",
        cacheClass: "KVCacheSimple",
        layerCount: 1,
        kvBits: nil,
        kvGroupSize: nil,
        kvQuantMode: nil,
        kvQuantPolicy: nil,
        decodePath: "ordinary",
        keyEpoch: 1
    )
}

/// SPEC-038 FR-CB9 v0.3.65 (Related: #2462): an ordinary turn takes the route
/// of its key's reusable stored entry, so a keyed conversation whose first turn
/// ran beside a native row keeps its KV on the next turn, and one whose entry
/// is stock order keeps stock order beside a native row when the cost rule
/// keeps it. An entry the turn's prompt does not extend decides nothing.
final class SmallMRouteConversationAdmissionTests: XCTestCase {
    func testOrdinaryTurnTakesTheStoredEntryRouteWhateverIsInFlight() async throws {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let counter = SmallMRouteRequestCounter()
        let tokens: [Int32] = (0 ..< 64).map(Int32.init)
        func admit(
            _ key: String?, _ incoming: [Int32], native: Bool = false, maxOut: Int = 64
        ) async -> SmallMRouteRequestCounter.Ticket {
            var stored: ConversationCache.StoredSmallMRoute?
            if !native {
                stored = await cache.storedSmallMRoute(
                    conversationKey: key, incomingTokens: incoming, modelID: "model-a", kvBits: nil)
            }
            return counter.admit(nativeAdmitted: native, storedRoute: stored?.route,
                                 reusableCachedTokens: stored?.reusableCachedTokens ?? 0, maxOutputTokens: maxOut,
                                 processRoute: .stockOrder, mixed: true, log: { _ in })
        }
        func layers(_ offset: Int) -> ConversationCacheLayers {
            let layer = KVCacheSimple()
            layer.offset = offset
            return ConversationCacheLayers([layer])
        }
        let none = await cache.storedSmallMRoute(
            conversationKey: "conv:turns", incomingTokens: tokens, modelID: "model-a", kvBits: nil)
        XCTAssertNil(none)

        // Turn 1 runs beside a native row: row-invariant, and so is its entry.
        let native = await admit(nil, tokens, native: true, maxOut: 1_024)
        let turn1 = await admit("conv:turns", tokens)
        XCTAssertEqual(turn1.route, .rowInvariant)
        XCTAssertEqual(turn1.reason, .nativeActive)
        let lease1Value = await cache.begin(
            conversationKey: "conv:turns", incomingTokens: tokens, modelID: "model-a", kvBits: nil,
            smallMRoute: turn1.route)
        let lease1 = try XCTUnwrap(lease1Value)
        await cache.commit(lease1, cache: layers(tokens.count), fullTokens: tokens)
        turn1.end()
        native.end()
        let storedAfterTurn1 = await cache.storedSmallMRoute(
            conversationKey: " conv:turns ", incomingTokens: tokens + [99], modelID: "model-a", kvBits: nil)
        XCTAssertEqual(storedAfterTurn1, ConversationCache.StoredSmallMRoute(route: .rowInvariant, reusableCachedTokens: tokens.count))
        // The same checks as `begin`: another model, KV bit width or an expired entry decides nothing.
        let otherModel = await cache.storedSmallMRoute(
            conversationKey: "conv:turns", incomingTokens: tokens + [99], modelID: "model-b", kvBits: nil)
        XCTAssertNil(otherModel)
        let otherBits = await cache.storedSmallMRoute(
            conversationKey: "conv:turns", incomingTokens: tokens + [99], modelID: "model-a", kvBits: 8)
        XCTAssertNil(otherBits)
        let expired = await cache.storedSmallMRoute(
            conversationKey: "conv:turns", incomingTokens: tokens + [99], modelID: "model-a", kvBits: nil,
            now: Date().addingTimeInterval(1_000))
        XCTAssertNil(expired)
        // v0.3.65: nor does a prompt `begin` would not reuse it for: a shared
        // prefix under the threshold, or nothing new after the stored prompt.
        let diverged: [Int32] = Array(tokens.prefix(ConversationCache.lcpThreshold - 1)) + [9_999, 9_998]
        let shortPrefix = await cache.storedSmallMRoute(
            conversationKey: "conv:turns", incomingTokens: diverged, modelID: "model-a", kvBits: nil)
        XCTAssertNil(shortPrefix)
        let nothingNew = await cache.storedSmallMRoute(
            conversationKey: "conv:turns", incomingTokens: tokens, modelID: "model-a", kvBits: nil)
        XCTAssertNil(nothingNew)
        let shortTurn = await admit("conv:turns", diverged)
        XCTAssertEqual(shortTurn.route, .stockOrder)
        XCTAssertEqual(shortTurn.reason, .idle)
        shortTurn.end()

        // Turn 2 runs idle: it takes the entry's route and hits.
        let turn2 = await admit("conv:turns", tokens + [99])
        XCTAssertEqual(turn2.route, .rowInvariant)
        XCTAssertEqual(turn2.reason, .conversationCache)
        let lease2Value = await cache.begin(
            conversationKey: "conv:turns", incomingTokens: tokens + [99], modelID: "model-a", kvBits: nil,
            smallMRoute: turn2.route)
        let lease2 = try XCTUnwrap(lease2Value)
        XCTAssertEqual(lease2.cachedPromptTokens, tokens.count)
        await cache.abort(lease2)
        turn2.end()

        // A key with no entry is idle on stock order.
        let fresh = await admit("conv:fresh", tokens)
        XCTAssertEqual(fresh.route, .stockOrder)
        XCTAssertEqual(fresh.reason, .idle)
        let soLeaseValue = await cache.begin(
            conversationKey: "conv:fresh", incomingTokens: tokens, modelID: "model-a", kvBits: nil,
            smallMRoute: fresh.route)
        let soLease = try XCTUnwrap(soLeaseValue)
        await cache.commit(soLease, cache: layers(tokens.count), fullTokens: tokens)
        fresh.end()

        // Its stock order entry keeps it on stock order beside a native row
        // (64 cached > min(4, 1024) x 8), and it hits.
        let nativeAgain = await admit(nil, tokens, native: true, maxOut: 1_024)
        let beside = await admit("conv:fresh", tokens + [7], maxOut: 4)
        XCTAssertEqual(beside.route, .stockOrder)
        XCTAssertEqual(beside.reason, .conversationCache)
        let besideLeaseValue = await cache.begin(
            conversationKey: "conv:fresh", incomingTokens: tokens + [7], modelID: "model-a", kvBits: nil,
            smallMRoute: beside.route)
        let besideLease = try XCTUnwrap(besideLeaseValue)
        XCTAssertEqual(besideLease.cachedPromptTokens, tokens.count)
        // `begin` took the entry; the commit stores it again (stock order).
        await cache.commit(besideLease, cache: layers(tokens.count + 1), fullTokens: tokens + [7])
        beside.end()
        // With a longer budget the split costs more (65 <= min(64, 1024) x 8): it joins.
        let joins = await admit("conv:fresh", tokens + [7, 8])
        XCTAssertEqual(joins.route, .rowInvariant)
        XCTAssertEqual(joins.reason, .conversationCacheJoin)
        joins.end()
        // A keyless request beside the native row still joins row-invariant.
        let keyless = await admit(nil, tokens)
        XCTAssertEqual(keyless.route, .rowInvariant)
        XCTAssertEqual(keyless.reason, .nativeActive)
        keyless.end()
        nativeAgain.end()
        let idle = await admit("conv:fresh", tokens + [7, 8])
        XCTAssertEqual(idle.route, .stockOrder)
        XCTAssertEqual(idle.reason, .conversationCache)
        idle.end()
        XCTAssertEqual(counter.snapshot(), ["stock_order": 0, "row_invariant": 0])
    }

    /// v0.3.65: the admission lookup and `begin` run one predicate
    /// (`reusePlan`), so they agree on every entry class `commit` stores.
    func testStoredRouteLookupAgreesWithBeginOnEveryEntryClass() async throws {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 16, maxTokens: 200_000, ttlSeconds: 900))
        let tokens: [Int32] = (0 ..< 64).map(Int32.init)
        let incoming = tokens + [500, 501, 502]
        func simple(_ offset: Int) -> KVCacheSimple {
            let layer = KVCacheSimple()
            layer.offset = offset
            return layer
        }
        /// Stores `layers` under `key`, then returns (lookup reusable tokens, begin cached tokens).
        func agree(_ key: String, _ layers: ConversationCacheLayers, boundaries: [Int]? = nil) async throws -> (Int?, Int) {
            let seedValue = await cache.begin(
                conversationKey: key, incomingTokens: tokens, modelID: "model-a", kvBits: nil,
                allowRetainedPagedKVHandoff: true, smallMRoute: .stockOrder)
            let seed = try XCTUnwrap(seedValue)
            await cache.commit(seed, cache: layers, fullTokens: tokens)
            let looked = await cache.storedSmallMRoute(
                conversationKey: key, incomingTokens: incoming, modelID: "model-a", kvBits: nil,
                allowRetainedPagedKVHandoff: true, promptSnapshotResumeBoundaries: boundaries)
            let leaseValue = await cache.begin(
                conversationKey: key, incomingTokens: incoming, modelID: "model-a", kvBits: nil,
                allowRetainedPagedKVHandoff: true, promptSnapshotResumeBoundaries: boundaries,
                smallMRoute: .stockOrder)
            let lease = try XCTUnwrap(leaseValue)
            await cache.abort(lease)
            if let looked { XCTAssertEqual(looked.route, .stockOrder, key) }
            XCTAssertEqual(looked?.reusableCachedTokens ?? 0, lease.cachedPromptTokens, key)
            return (looked?.reusableCachedTokens, lease.cachedPromptTokens)
        }
        // An ordinary hit: both reuse the whole stored prompt.
        let hit = try await agree("conv:agree-hit", ConversationCacheLayers([simple(tokens.count)]))
        XCTAssertEqual(hit.0, tokens.count)
        XCTAssertEqual(hit.1, tokens.count)
        // A sliding-window entry: both miss (rotating_window_cache).
        let rotating = RotatingKVCache(maxSize: 256, keep: 0)
        rotating.offset = tokens.count
        let windowed = try await agree("conv:agree-window", ConversationCacheLayers([rotating]))
        XCTAssertNil(windowed.0)
        XCTAssertEqual(windowed.1, 0)
        // A recurrent entry with no checkpoint: both miss (cache_not_trimmable), because a
        // recurrent layer does not trim today; if that changes this case must be revisited.
        XCTAssertFalse(ArraysCache(size: 1).isTrimmable)
        let recurrent = try await agree(
            "conv:agree-recurrent", ConversationCacheLayers([simple(tokens.count), ArraysCache(size: 1)]))
        XCTAssertNil(recurrent.0)
        XCTAssertEqual(recurrent.1, 0)
        // A prompt snapshot off the request's resume boundaries: both miss
        // (prompt_snapshot_off_resume_boundary).
        let offBoundary = try await agree(
            "conv:agree-snapshot",
            ConversationCacheLayers([simple(tokens.count)], promptSnapshot: true, resumeBoundaryPlan: true),
            boundaries: [32])
        XCTAssertNil(offBoundary.0)
        XCTAssertEqual(offBoundary.1, 0)
    }

    /// v0.3.65: a retained paged-KV entry: the lookup and `begin` agree with
    /// and without the retained handoff, and the admission AC-26 fence
    /// (`storedRouteCachedHitFenceReason`) drops a hit the lease path would
    /// re-begin cold.
    func testStoredRouteLookupAgreesOnRetainedEntriesAndAppliesTheCachedHitFence() async throws {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 64)
        let tokens: [Int32] = (0 ..< 64).map(Int32.init)
        let incoming = tokens + [500]
        func storeRetained(_ key: String) async throws {
            let handle = try await allocator.allocate(
                conversationKey: key, initialCapacityTokens: tokens.count, maxLogicalTokens: tokens.count + 16,
                initialTokens: tokens.count)
            let retained = try await allocator.retain(handle)
            let seedValue = await cache.begin(conversationKey: key, incomingTokens: tokens, modelID: "model-a", kvBits: nil)
            let seed = try XCTUnwrap(seedValue)
            let layer = KVCacheSimple()
            layer.offset = tokens.count
            await cache.commit(seed, cache: ConversationCacheLayers(
                [layer], retainedPagedKVSequence: retained,
                discardRetainedPagedKVSequence: { retained, key in
                    try? await allocator.discardRetained(retained, conversationKey: key)
                }), fullTokens: tokens)
        }
        // Without the retained handoff both miss (retained_paged_kv_requires_handoff).
        try await storeRetained("conv:retained-no-handoff")
        let withHandoff = await cache.storedSmallMRoute(
            conversationKey: "conv:retained-no-handoff", incomingTokens: incoming, modelID: "model-a", kvBits: nil,
            allowRetainedPagedKVHandoff: true)
        XCTAssertEqual(withHandoff?.hasRetainedPagedKV, true)
        let noHandoff = await cache.storedSmallMRoute(
            conversationKey: "conv:retained-no-handoff", incomingTokens: incoming, modelID: "model-a", kvBits: nil,
            allowRetainedPagedKVHandoff: false)
        XCTAssertNil(noHandoff)
        let missValue = await cache.begin(
            conversationKey: "conv:retained-no-handoff", incomingTokens: incoming, modelID: "model-a", kvBits: nil,
            allowRetainedPagedKVHandoff: false)
        let miss = try XCTUnwrap(missValue)
        XCTAssertEqual(miss.cachedPromptTokens, 0)
        await cache.abort(miss)
        // With it both hit the whole stored prompt.
        try await storeRetained("conv:retained-handoff")
        let lookedValue = await cache.storedSmallMRoute(
            conversationKey: "conv:retained-handoff", incomingTokens: incoming, modelID: "model-a", kvBits: nil,
            allowRetainedPagedKVHandoff: true)
        let looked = try XCTUnwrap(lookedValue)
        let hitValue = await cache.begin(
            conversationKey: "conv:retained-handoff", incomingTokens: incoming, modelID: "model-a", kvBits: nil,
            allowRetainedPagedKVHandoff: true)
        let hit = try XCTUnwrap(hitValue)
        XCTAssertEqual(looked.reusableCachedTokens, hit.cachedPromptTokens)
        XCTAssertEqual(hit.cachedPromptTokens, tokens.count)
        XCTAssertEqual(looked.hasRetainedPagedKV, true)
        let prepared = ContinuousBatchPreparedRequest(
            promptTokens: incoming.map(Int.init), stopTokenSequences: [], modelStopTokenIDs: [],
            recurrentCheckpointPositions: [], modelHasRecurrentLayers: false, toolCallPrefill: nil)
        // The fence on the lookup equals the fence on the lease.
        for (enabled, accepted) in [(true, true), (true, false), (false, true)] {
            XCTAssertEqual(
                ModelRuntime.storedRouteCachedHitFenceReason(
                    looked, mode: .canary, prepared: prepared, cachedTurnsEnabled: enabled, cachedTurnsAccepted: accepted),
                ModelRuntime.cachedHitFenceReason(
                    mode: .canary, cachedPromptTokens: hit.cachedPromptTokens,
                    hasRetainedPagedKVHandoff: ModelRuntime.leaseHasUsableRetainedHandoff(hit, modelHasRecurrentLayers: false),
                    cachedTurnsEnabled: enabled, cachedTurnsAccepted: accepted))
        }
        XCTAssertNil(ModelRuntime.storedRouteCachedHitFenceReason(
            looked, mode: .canary, prepared: prepared, cachedTurnsEnabled: true, cachedTurnsAccepted: true))
        await cache.abort(hit)
        // A plain KVCacheSimple hit has no handoff: the fence drops it, so admission takes no stored route.
        let plain = ConversationCache.StoredSmallMRoute(route: .stockOrder, reusableCachedTokens: tokens.count)
        XCTAssertEqual(ModelRuntime.storedRouteCachedHitFenceReason(
            plain, mode: .canary, prepared: prepared, cachedTurnsEnabled: true, cachedTurnsAccepted: true),
            .stickyCacheHandoffUnavailable)
        XCTAssertEqual(ModelRuntime.storedRouteCachedHitFenceReason(
            looked, mode: .canary, prepared: prepared, cachedTurnsEnabled: true, cachedTurnsAccepted: false),
            .cachedTurnsNotAccepted)
        XCTAssertNil(ModelRuntime.storedRouteCachedHitFenceReason(
            plain, mode: .off, prepared: prepared, cachedTurnsEnabled: false, cachedTurnsAccepted: false))
    }

    /// v0.3.65: an invalid fleet grant, or one for another key, gives no stored route, as `begin` gives no lease.
    func testStoredRouteLookupAppliesTheFleetGrantCheck() async throws {
        let cache = makeConversationCacheForTest(config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900))
        let tokens: [Int32] = (0 ..< 64).map(Int32.init)
        let seedValue = await cache.begin(conversationKey: "conv:granted", incomingTokens: tokens, modelID: "model-a", kvBits: nil)
        let layer = KVCacheSimple()
        layer.offset = tokens.count
        let seed = try XCTUnwrap(seedValue)
        await cache.commit(seed, cache: ConversationCacheLayers([layer]), fullTokens: tokens)
        let ungranted = await cache.storedSmallMRoute(
            conversationKey: "conv:granted", incomingTokens: tokens + [1], modelID: "model-a", kvBits: nil)
        XCTAssertNotNil(ungranted)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = FleetConversationCacheAuthority(storageURL: root.appendingPathComponent("floors.json"))
        let grant = try authority.authorize(conversationKey: "conv:other", generation: 1)
        let otherKey = await cache.storedSmallMRoute(
            conversationKey: "conv:granted", incomingTokens: tokens + [1], modelID: "model-a", kvBits: nil,
            fleetGrant: grant)
        XCTAssertNil(otherKey)
        let lease = await cache.begin(
            conversationKey: "conv:granted", incomingTokens: tokens + [1], modelID: "model-a", kvBits: nil,
            fleetGrant: grant)
        XCTAssertNil(lease)
    }

    /// v0.3.65 L3: a conversation_cache admission whose lease missed logs
    /// `stored_route_stale`; a hit or another reason logs nothing.
    func testStoredRouteStaleIsLoggedOnlyForAConversationCacheMiss() {
        let counter = SmallMRouteRequestCounter()
        let keyed = counter.admit(nativeAdmitted: false, storedRoute: .stockOrder, reusableCachedTokens: 100,
                                  maxOutputTokens: 64, processRoute: .stockOrder, mixed: true, log: { _ in })
        XCTAssertEqual(keyed.reason, .conversationCache)
        var lines: [String] = []
        ModelRuntime.logSmallMRouteStoredRouteStale(ticket: keyed, lease: nil, log: { lines.append($0) })
        XCTAssertEqual(lines, ["event=small_m_route_admission_miss route=stock_order reason=stored_route_stale\n"])
        keyed.end()
        let unkeyed = counter.admit(nativeAdmitted: false, processRoute: .stockOrder, mixed: true, log: { _ in })
        ModelRuntime.logSmallMRouteStoredRouteStale(ticket: unkeyed, lease: nil, log: { lines.append($0) })
        XCTAssertEqual(lines.count, 1)
        unkeyed.end()
    }

    /// #2587: on a 32 GB M5 Mac serving Inkling 2 Mini on the serial path
    /// (46,319 context cap, ~12.29 GiB free after weights and 4 GiB system
    /// share), a CB-attached runtime whose effective CB mode is `.off` must
    /// pass `pagedRows: false`, inactive native MTP must pass `verifyBytes: 0`,
    /// and active Inkling DSpark must not double target `rowStateBytes`.
    func testInkling32GBSerialBudgetRetainsConversationWhenNativeMTPInactive() async throws {
        MLXTestDevice.pinProcessCPUDefaultWithoutMetallib()
        try await Device.withDefaultDevice(Device(.cpu)) {
            let gib = 1024 * 1024 * 1024
            let mib = 1024 * 1024
            let physicalBytes = 32 * gib
            let weights = 16_873_811_514
            let availableBytes = physicalBytes - weights - 4 * gib // ~12.29 GiB
            let contextCap = 46_319
            let residentTokens = 46_336
            let geometry = ConversationCacheMemoryBudget.Geometry(
                fixedRowBytes: 0,
                bytesPerToken: 32_768,
                windowedBytesPerToken: 163_840,
                windowTokens: 1_024
            )
            let realSignedWindowBytes = [1_024, 2_048, 3_072, 4_096, 5_120, 6_144, 7_168]

            let admission = NativeMTPAdmissionCapability(
                tupleSHA256: String(repeating: "c", count: 64),
                sidecarSHA256: String(repeating: "0", count: 64),
                modelID: "mlx-community/Inkling-2-Mini-oQ4e-mtp",
                modelRevision: String(repeating: "a", count: 64),
                targetArtifactSHA256: String(repeating: "a", count: 64),
                mtpArtifactSHA256: String(repeating: "b", count: 64),
                tokenizerSHA256: String(repeating: "3", count: 64),
                mtpManifestSHA256: String(repeating: "4", count: 64),
                familyAdapter: NativeMTPAdmissionSidecar.inkling2DSparkFamilyAdapter,
                sourceLayout: "checkpoint_mtp",
                predictionLayerCount: 3,
                maxProposalDepth: 6,
                completeWindowBytesByDepth: realSignedWindowBytes,
                throughputDeltaPPM: 150_000,
                maxPromptTokens: contextCap,
                maxCompletionTokens: 4_096,
                cacheClass: "serial_native",
                stateClass: "hybrid_stageable_rewindable",
                quantization: NativeMTPAdmissionSidecar.Quantization(target: "mlx_affine_4bit", mtp: "mlx_affine_4bit"),
                providerRevision: String(repeating: "a", count: 40),
                upstreamMLXSwiftLMRevision: KVBuildIdentity.mlxSwiftLMRevision,
                qualifiedSlots: 1,
                maxNativeActiveRows: 1,
                spec023ReleaseID: "native-mtp-test",
                spec023SourceCommit: String(repeating: "a", count: 40),
                spec023BuildDigestSHA256: String(repeating: "b", count: 64),
                spec023LiveExecutableCDHash: String(repeating: "1", count: 40),
                evidenceArtifactSHA256: [String(repeating: "5", count: 64)],
                challengeBankSignerKeyID: "native-mtp-selftest-test",
                revocationSignerKeyID: "native-mtp-revocation-test",
                selfTestChallengeBank: NativeMTPSelfTestChallengeBank(
                    releaseID: "native-mtp-test",
                    challengeBankPath: "native-mtp-selftest-bank.json",
                    challengeBankSHA256: String(repeating: "d", count: 64),
                    signaturePath: "native-mtp-selftest-bank.json.sig",
                    signerKeyID: "native-mtp-selftest-test",
                    signatureSHA256: String(repeating: "e", count: 64)
                ),
                capturedArtifacts: nil
            )
            func makeCapability(
                admitted: Bool = true,
                revoked: Bool = false,
                revocationStateAvailable: Bool = true,
                supportsCurrentProcessor: Bool = true,
                supportsCurrentStateCache: Bool = true,
                supportsStreaming: Bool = true,
                supportsNonStreaming: Bool = true,
                hasQualifiedRowMappedTransactions: Bool = true,
                maximumProposalDepth: Int = 6,
                maximumPromptTokens: Int = contextCap,
                maximumCompletionTokens: Int = 4_096
            ) -> NativeMTPCapability {
                NativeMTPCapability(
                    admitted: admitted,
                    revoked: revoked,
                    revocationStateAvailable: revocationStateAvailable,
                    supportsCurrentProcessor: supportsCurrentProcessor,
                    supportsCurrentStateCache: supportsCurrentStateCache,
                    supportsStreaming: supportsStreaming,
                    supportsNonStreaming: supportsNonStreaming,
                    supportsStopSequences: true,
                    hasQualifiedRowMappedTransactions: hasQualifiedRowMappedTransactions,
                    maximumProposalDepth: maximumProposalDepth,
                    maximumPromptTokens: maximumPromptTokens,
                    maximumCompletionTokens: maximumCompletionTokens,
                    completeWindowBytesByDepth: admission.completeWindowBytesByDepth,
                    family: admission.familyAdapter,
                    maximumNativeActiveRows: 1
                )
            }
            let activeCapability = makeCapability()

            let expectedActiveVerifyBytes = try XCTUnwrap(ModelRuntime.nativeMTPRoundByteCapacity(from: admission))
            XCTAssertEqual(expectedActiveVerifyBytes, 7_168)

            // Inactive / rejected / gated cases must all yield verifyBytes = 0.
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .auto, capability: nil, admissionCapability: admission, servePathSupportsNativeMTP: false),
                0)
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .auto, capability: nil, admissionCapability: admission, servePathSupportsNativeMTP: true),
                0)
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .off, capability: activeCapability, admissionCapability: admission, servePathSupportsNativeMTP: true),
                0)
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .auto, capability: activeCapability, admissionCapability: admission, servePathSupportsNativeMTP: false),
                0)
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .auto, capability: activeCapability, admissionCapability: admission,
                    servePathSupportsNativeMTP: true, draftConfigured: true),
                0)
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .auto, capability: makeCapability(revoked: true),
                    admissionCapability: admission, servePathSupportsNativeMTP: true),
                0)
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .auto, capability: makeCapability(revocationStateAvailable: false),
                    admissionCapability: admission, servePathSupportsNativeMTP: true),
                0)
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .auto, capability: makeCapability(hasQualifiedRowMappedTransactions: false),
                    admissionCapability: admission, servePathSupportsNativeMTP: true),
                0)
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .auto, capability: makeCapability(supportsCurrentProcessor: false),
                    admissionCapability: admission, servePathSupportsNativeMTP: true),
                0)
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .auto, capability: makeCapability(supportsCurrentStateCache: false),
                    admissionCapability: admission, servePathSupportsNativeMTP: true),
                0)
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .auto,
                    capability: makeCapability(supportsStreaming: false, supportsNonStreaming: false),
                    admissionCapability: admission, servePathSupportsNativeMTP: true),
                0)
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .auto, capability: makeCapability(maximumPromptTokens: 0),
                    admissionCapability: admission, servePathSupportsNativeMTP: true),
                0)
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .auto, capability: makeCapability(maximumCompletionTokens: 0),
                    admissionCapability: admission, servePathSupportsNativeMTP: true),
                0)
            XCTAssertEqual(
                ModelRuntime.conversationCacheVerifyBytes(
                    nativeMTPMode: .auto, capability: activeCapability, admissionCapability: admission, servePathSupportsNativeMTP: true),
                expectedActiveVerifyBytes)

            // DSpark does not double target rowStateBytes; GLM preserves conservative doubling.
            XCTAssertFalse(ModelRuntime.conversationCacheDoublesRowStateForNativeHead(
                familyAdapter: NativeMTPAdmissionSidecar.inkling2DSparkFamilyAdapter))
            XCTAssertTrue(ModelRuntime.conversationCacheDoublesRowStateForNativeHead(
                familyAdapter: NativeMTPAdmissionSidecar.embeddedMTPFamilyAdapter))

            let budget = ConversationCacheMemoryBudget(probe: .init(identity: "inkling-32gb-serial-2587") {
                NativeMTPRoundSystemMemorySample(availableBytes: availableBytes, physicalBytes: physicalBytes)
            })
            budget.observe(geometry: geometry)

            // (a) Old bug: CB scheduler attached with effective mode .off passed pagedRows: true,
            // charging all 40 sliding layers at 46,319 tokens (8.48 GiB) and collapsing both
            // hotByteLimit() and stagingByteLimit() to 0 on 32 GB (~12.29 GiB free).
            budget.configure(
                maxContextTokens: contextCap,
                slots: 1,
                residentTokens: residentTokens,
                verifyBytes: 0,
                pagedRows: true,
                doublesRowStateForNativeHead: false
            )
            XCTAssertEqual(budget.hotByteLimit(), 0)
            XCTAssertEqual(budget.stagingByteLimit(), 0)

            // (b) Fix: serial serve path (effective CB mode == .off) passes pagedRows: false.
            // Both inactive MTP (verifyBytes == 0) and active Inkling DSpark (verifyBytes == 7,168,
            // doublesRowStateForNativeHead == false) keep multi-GiB hot retention and 256 MiB staging.
            let inactiveVerifyBytes = ModelRuntime.conversationCacheVerifyBytes(
                nativeMTPMode: .auto,
                capability: nil,
                admissionCapability: admission,
                servePathSupportsNativeMTP: false
            )
            XCTAssertEqual(inactiveVerifyBytes, 0)
            budget.configure(
                maxContextTokens: contextCap,
                slots: 1,
                residentTokens: residentTokens,
                verifyBytes: inactiveVerifyBytes,
                pagedRows: false,
                doublesRowStateForNativeHead: false
            )
            XCTAssertEqual(budget.hotByteLimit(), 4 * gib)
            XCTAssertEqual(budget.stagingByteLimit(), 256 * mib)

            budget.configure(
                maxContextTokens: contextCap,
                slots: 1,
                residentTokens: residentTokens,
                verifyBytes: expectedActiveVerifyBytes,
                pagedRows: false,
                doublesRowStateForNativeHead: ModelRuntime.conversationCacheDoublesRowStateForNativeHead(
                    familyAdapter: admission.familyAdapter
                )
            )
            XCTAssertEqual(budget.hotByteLimit(), 4 * gib)
            XCTAssertEqual(budget.stagingByteLimit(), 256 * mib)

            // Restore inactive MTP config and verify a realistic 48-layer Inkling 2-turn
            // 1,232-token conversation retains turn 1 with cachedPromptTokens == 1,232
            // and zero lru_byte_limit evictions.
            budget.configure(
                maxContextTokens: contextCap,
                slots: 1,
                residentTokens: residentTokens,
                verifyBytes: 0,
                pagedRows: false,
                doublesRowStateForNativeHead: false
            )
            let cache = ConversationCache(
                config: .init(maxConversations: 8, maxTokens: 200_000, ttlSeconds: 900),
                memoryBudget: budget
            )
            let turn1Tokens = (0 ..< 1_232).map(Int32.init)
            func kv(_ length: Int) -> [MLXArray] {
                (0 ..< 2).map { _ in
                    MLXArray.arange(8 * length * 128, dtype: .bfloat16, stream: .cpu)
                        .reshaped(1, 8, length, 128, stream: .cpu)
                }
            }
            let layers: [KVCache] = (0 ..< 48).map { index in
                if index % 6 != 5 {
                    let ring = RotatingKVCache(maxSize: 1_024, keep: 0)
                    ring.state = kv(1_024)
                    ring.metaState = ["0", "1024", "256", "\(turn1Tokens.count)", "1024"]
                    return ring
                }
                let simple = KVCacheSimple()
                simple.state = kv(turn1Tokens.count)
                return simple
            }
            let turn1Snapshot = ConversationCacheLayers(layers, promptSnapshot: true)

            let turn1LeaseValue = await cache.begin(
                conversationKey: "conv:inkling-2587",
                incomingTokens: turn1Tokens,
                modelID: admission.modelID,
                kvBits: nil
            )
            let turn1Lease = try XCTUnwrap(turn1LeaseValue)
            await cache.commit(turn1Lease, cache: turn1Snapshot, fullTokens: turn1Tokens)

            let statsAfterTurn1 = await cache.countersSnapshot()
            let modelStats = try XCTUnwrap(statsAfterTurn1.models.first(where: { $0.modelID == admission.modelID }))
            XCTAssertNil(modelStats.evictions["lru_byte_limit"])
            XCTAssertEqual(modelStats.entries, 1)

            let turn2Tokens = turn1Tokens + (1_232 ..< 1_400).map(Int32.init)
            let turn2LeaseValue = await cache.begin(
                conversationKey: "conv:inkling-2587",
                incomingTokens: turn2Tokens,
                modelID: admission.modelID,
                kvBits: nil
            )
            let turn2Lease = try XCTUnwrap(turn2LeaseValue)
            XCTAssertEqual(turn2Lease.cachedPromptTokens, 1_232)
            await cache.abort(turn2Lease)
        }
    }
}
