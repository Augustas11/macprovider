import XCTest
@testable import MacProviderCLILib

final class HostingDXCompleteTests: XCTestCase {
    func testCapabilityProbeEvaluatorNativeVsBYOM() {
        let report = CapabilityProbeEvaluator.evaluateLoadedRuntime(
            wireModelID: "mlx-community/Qwen2.5-7B-Instruct-4bit",
            runtimeSource: nil,
            templateSupportsThinkingToggle: true,
            supportsTools: true,
            probedAtUnix: 1_700_000_000
        )
        XCTAssertNotNil(report)
        XCTAssertEqual(report?.params, ["json_object", "json_schema", "logprobs", "reasoning", "tools"])

        let byomReport = CapabilityProbeEvaluator.evaluateLoadedRuntime(
            wireModelID: "custom/my-model",
            runtimeSource: "ollama_loopback",
            templateSupportsThinkingToggle: true,
            supportsTools: true,
            probedAtUnix: 1_700_000_000
        )
        XCTAssertNil(byomReport)
    }

    func testVerificationTierClassification() {
        XCTAssertEqual(CoordinatorClient.verificationTier(runtimeSource: nil), "verified")
        XCTAssertEqual(CoordinatorClient.verificationTier(runtimeSource: "ollama_loopback"), "custom")
        XCTAssertEqual(CoordinatorClient.verificationTier(runtimeSource: nil, catalogWarmSwapInvalidated: true), "custom")
    }

    func testPrefixCacheShareThresholdAndSecurityInvariants() async {
        let cfg = ConversationCache.Config(
            prefixShareConfig: PrefixCacheShareConfig(
                shareAfterDistinctBuyers: 5,
                sharedPoolIDs: ["trusted-pool-1"]
            )
        )
        let cache = ConversationCache(config: cfg)
        let tokens: [Int32] = Array(1...64)

        // Missing buyerAccountHash must fail closed (prevents single-buyer Sybil bypass)
        let missingBuyer = await cache.resolveSharedPrefixKey(
            incomingTokens: tokens,
            modelID: "model-a",
            prefixShare: ConversationCache.PrefixShareContext(
                buyerAccountHash: nil,
                isPrivacyClass: false,
                isRelayBlind: false
            )
        )
        XCTAssertNil(missingBuyer)

        // First 4 distinct authenticated buyer accounts stay strictly isolated
        for i in 1...4 {
            let shared = await cache.resolveSharedPrefixKey(
                incomingTokens: tokens,
                modelID: "model-a",
                prefixShare: ConversationCache.PrefixShareContext(
                    buyerAccountHash: "acct-\(i)",
                    isPrivacyClass: false,
                    isRelayBlind: false
                )
            )
            XCTAssertNil(shared, "buyer \(i) should not promote before threshold 5")
        }

        // 5th distinct authenticated buyer account promotes to shared prefix key
        let promoted = await cache.resolveSharedPrefixKey(
            incomingTokens: tokens,
            modelID: "model-a",
            prefixShare: ConversationCache.PrefixShareContext(
                buyerAccountHash: "acct-5",
                isPrivacyClass: false,
                isRelayBlind: false
            )
        )
        XCTAssertNotNil(promoted)
        XCTAssertTrue(promoted?.hasPrefix("shared-prefix:model-a:") == true)

        // Trusted pool opt-in promotes immediately even for a brand new prefix
        let otherTokens: [Int32] = Array(100...164)
        let poolCtx = ConversationCache.PrefixShareContext(
            buyerAccountHash: "pool-acct-1",
            isPrivacyClass: false,
            isRelayBlind: false,
            poolID: "trusted-pool-1"
        )
        let poolShared = await cache.resolveSharedPrefixKey(
            incomingTokens: otherTokens,
            modelID: "model-a",
            prefixShare: poolCtx
        )
        XCTAssertNotNil(poolShared)

        // Hard security invariant: SPEC-049 privacy-class and SPEC-041 relay-blind NEVER share
        let privacyCtx = ConversationCache.PrefixShareContext(
            buyerAccountHash: "acct-5",
            isPrivacyClass: true,
            isRelayBlind: false,
            poolID: "trusted-pool-1"
        )
        let relayBlindCtx = ConversationCache.PrefixShareContext(
            buyerAccountHash: "acct-5",
            isPrivacyClass: false,
            isRelayBlind: true,
            poolID: "trusted-pool-1"
        )
        let privacyRes = await cache.resolveSharedPrefixKey(
            incomingTokens: tokens,
            modelID: "model-a",
            prefixShare: privacyCtx
        )
        let relayBlindRes = await cache.resolveSharedPrefixKey(
            incomingTokens: tokens,
            modelID: "model-a",
            prefixShare: relayBlindCtx
        )
        XCTAssertNil(privacyRes)
        XCTAssertNil(relayBlindRes)
    }
}
