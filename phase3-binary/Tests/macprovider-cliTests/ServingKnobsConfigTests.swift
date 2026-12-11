import ArgumentParser
import Foundation
@testable import MacProviderCore
import XCTest
@testable import MacProviderCLILib

// SPEC-013 autoresearch serving knobs: covers --kv-bits / --max-context
// / --max-batch end-to-end — config resolution (CLI > env > YAML),
// defaults preserved when omitted, preflight rejects invalid values,
// runtime threading reaches the actor, and the existing
// context_length_exceeded gate honors the new override.

final class ServingKnobsConfigTests: XCTestCase {
    // MARK: - Defaults preserved

    func testDefaultsUnchangedWhenAllKnobsOmitted() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in false },
            readFile: { _ in "" }
        )
        XCTAssertNil(config.kvBitsOverride)
        XCTAssertNil(config.maxContextOverride)
        XCTAssertNil(config.maxConcurrencyOverride)
        XCTAssertEqual(config.continuousBatching, .off)
        XCTAssertFalse(config.continuousBatchingExplicitlyConfigured)
        XCTAssertNil(config.continuousBatchQueueLimit)
        XCTAssertFalse(config.enableReceipts)
        XCTAssertFalse(config.pagedKV.enabled)
        XCTAssertFalse(config.pagedKV.effectiveEnabled)
        XCTAssertFalse(config.pagedKVEnabledExplicitlyConfigured)
        XCTAssertNil(config.modelArtifactRoot)
    }

    func testContinuousBatchingAndPagedKVExplicitOffAreTrackedAsEmergencyOverrides() throws {
        let yaml = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batching: off\npaged_kv:\n  enabled: false\n" }
        )
        XCTAssertEqual(yaml.continuousBatching, .off)
        XCTAssertTrue(yaml.continuousBatchingExplicitlyConfigured)
        XCTAssertFalse(yaml.pagedKV.enabled)
        XCTAssertTrue(yaml.pagedKVEnabledExplicitlyConfigured)

        let environment = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [
                "MACPROVIDER_CONTINUOUS_BATCHING": "off",
                "MACPROVIDER_PAGED_KV_ENABLED": "false",
            ],
            fileExists: { _ in false },
            readFile: { _ in "" }
        )
        XCTAssertTrue(environment.continuousBatchingExplicitlyConfigured)
        XCTAssertTrue(environment.pagedKVEnabledExplicitlyConfigured)

        let cli = try ConfigLoader.load(
            cli: CLIOverrides(
                continuousBatching: "off",
                pagedKV: PagedKVCLIOverrides(enabled: false)
            ),
            environment: [:],
            fileExists: { _ in false },
            readFile: { _ in "" }
        )
        XCTAssertTrue(cli.continuousBatchingExplicitlyConfigured)
        XCTAssertTrue(cli.pagedKVEnabledExplicitlyConfigured)
    }

    /// SPEC-038 FR-CB2: only an operator-set `prefill_step_size` lowers the
    /// family's CB prompt chunk; the 512 default does not.
    func testPrefillStepSizeIsTrackedAsExplicitOnlyWhenConfigured() throws {
        let defaults = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in false },
            readFile: { _ in "" }
        )
        XCTAssertEqual(defaults.prefillStepSize, 512)
        XCTAssertFalse(defaults.prefillStepSizeExplicitlyConfigured)

        let yaml = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "prefill_step_size: 512\n" }
        )
        XCTAssertEqual(yaml.prefillStepSize, 512)
        XCTAssertTrue(yaml.prefillStepSizeExplicitlyConfigured)

        let yamlNull = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "prefill_step_size: null\n" }
        )
        XCTAssertEqual(yamlNull.prefillStepSize, 512)
        XCTAssertFalse(yamlNull.prefillStepSizeExplicitlyConfigured)

        let environment = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: ["MACPROVIDER_PREFILL_STEP_SIZE": "1024"],
            fileExists: { _ in false },
            readFile: { _ in "" }
        )
        XCTAssertEqual(environment.prefillStepSize, 1_024)
        XCTAssertTrue(environment.prefillStepSizeExplicitlyConfigured)

        let cli = try ConfigLoader.load(
            cli: CLIOverrides(prefillStepSize: 256),
            environment: [:],
            fileExists: { _ in false },
            readFile: { _ in "" }
        )
        XCTAssertEqual(cli.prefillStepSize, 256)
        XCTAssertTrue(cli.prefillStepSizeExplicitlyConfigured)

        // Every ModelRuntime initializer (serve, test, hardware harness)
        // resolves the CB chunk override this way.
        XCTAssertNil(ModelRuntime.resolvedContinuousBatchPromptChunkOverride(
            prefillStepSize: defaults.prefillStepSize,
            explicitlyConfigured: defaults.prefillStepSizeExplicitlyConfigured
        ))
        XCTAssertEqual(ModelRuntime.resolvedContinuousBatchPromptChunkOverride(
            prefillStepSize: cli.prefillStepSize,
            explicitlyConfigured: cli.prefillStepSizeExplicitlyConfigured
        ), 256)
    }

    func testModelArtifactRootYAMLAndEnvironment() throws {
        let yaml = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "model_artifact_root: /tmp/macprovider-models\n" }
        )
        XCTAssertEqual(yaml.modelArtifactRoot, "/tmp/macprovider-models")

        let env = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: ["MACPROVIDER_MODEL_ARTIFACT_ROOT": "/tmp/env-models"],
            fileExists: { _ in true },
            readFile: { _ in "model_artifact_root: /tmp/macprovider-models\n" }
        )
        XCTAssertEqual(env.modelArtifactRoot, "/tmp/env-models")
    }

    func testEnableReceiptsCLIOverridesEnvironmentOverridesYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(enableReceipts: false),
            environment: ["MACPROVIDER_ENABLE_RECEIPTS": "true"],
            fileExists: { _ in true },
            readFile: { _ in "enable_receipts: true\n" }
        )
        XCTAssertFalse(config.enableReceipts)
    }

    func testEnableReceiptsEnvironmentOverridesYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: ["MACPROVIDER_ENABLE_RECEIPTS": "true"],
            fileExists: { _ in true },
            readFile: { _ in "enable_receipts: false\n" }
        )
        XCTAssertTrue(config.enableReceipts)
    }

    func testEnableReceiptsYAMLApplied() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "enable_receipts: true\n" }
        )
        XCTAssertTrue(config.enableReceipts)
    }

    // MARK: - --kv-bits

    func testKvBitsCLIOverridesEnvironmentOverridesYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(kvBits: 8),
            environment: ["MACPROVIDER_KV_BITS": "4"],
            fileExists: { _ in true },
            readFile: { _ in "kv_bits: 4\n" }
        )
        XCTAssertEqual(config.kvBitsOverride, 8)
    }

    func testKvBitsEnvironmentOverridesYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: ["MACPROVIDER_KV_BITS": "4"],
            fileExists: { _ in true },
            readFile: { _ in "kv_bits: 8\n" }
        )
        XCTAssertEqual(config.kvBitsOverride, 4)
    }

    func testKvBitsYAMLApplied() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "kv_bits: 4\n" }
        )
        XCTAssertEqual(config.kvBitsOverride, 4)
    }

    // MARK: - SPEC-039 paged_kv

    func testPagedKVCLIOverridesEnvironmentOverridesYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(pagedKV: PagedKVCLIOverrides(
                maxPhysicalBlocks: 64,
                fallbackPolicy: "strict"
            )),
            environment: [
                "MACPROVIDER_PAGED_KV_ENABLED": "true",
                "MACPROVIDER_PAGED_KV_BLOCK_SIZE_TOKENS": "16",
                "MACPROVIDER_PAGED_KV_MAX_PHYSICAL_BLOCKS": "32",
                "MACPROVIDER_PAGED_KV_FALLBACK_POLICY": "permissive",
            ],
            fileExists: { _ in true },
            readFile: { _ in """
            paged_kv:
              enabled: false
              block_size_tokens: 8
              max_physical_blocks: 12
              fallback_policy: permissive
            """ }
        )
        XCTAssertTrue(config.pagedKV.enabled)
        XCTAssertEqual(config.pagedKV.blockSizeTokens, 16)
        XCTAssertEqual(config.pagedKV.maxPhysicalBlocks, 64)
        XCTAssertEqual(config.pagedKV.fallbackPolicy, .strict)
        XCTAssertTrue(config.pagedKV.errors.isEmpty)
    }

    func testPagedKVInvalidConfigDisablesInsteadOfThrowing() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: ["MACPROVIDER_PAGED_KV_ENABLED": "true"],
            fileExists: { _ in true },
            readFile: { _ in """
            paged_kv:
              block_size_tokens: 0
            """ }
        )
        XCTAssertFalse(config.pagedKV.enabled)
        XCTAssertFalse(config.pagedKV.effectiveEnabled)
        XCTAssertEqual(config.pagedKV.errors.count, 1)
    }

    func testPagedKVInvalidTopLevelShapeDisablesWithoutHigherPrecedenceSource() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "paged_kv: true\n" }
        )
        XCTAssertFalse(config.pagedKV.enabled)
        XCTAssertFalse(config.pagedKV.effectiveEnabled)
        XCTAssertEqual(config.pagedKV.errors.count, 1)
    }

    func testPagedKVInvalidTopLevelShapeAlwaysDisablesEvenWithEnvironmentOrCLI() throws {
        // A malformed `paged_kv:` block (scalar/list where a map is required) is a config
        // SHAPE error: it must never be silently dropped. It always surfaces the warning and
        // fails closed (paged disabled), regardless of any env or CLI enable override.
        let envConfig = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: ["MACPROVIDER_PAGED_KV_ENABLED": "true"],
            fileExists: { _ in true },
            readFile: { _ in "paged_kv: true\n" }
        )
        XCTAssertFalse(envConfig.pagedKV.enabled)
        XCTAssertFalse(envConfig.pagedKV.effectiveEnabled)
        XCTAssertEqual(envConfig.pagedKV.errors.count, 1)

        let cliConfig = try ConfigLoader.load(
            cli: CLIOverrides(pagedKV: PagedKVCLIOverrides(enabled: true)),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "paged_kv: true\n" }
        )
        XCTAssertFalse(cliConfig.pagedKV.enabled)
        XCTAssertFalse(cliConfig.pagedKV.effectiveEnabled)
        XCTAssertEqual(cliConfig.pagedKV.errors.count, 1)
    }

    // MARK: - --max-context

    func testMaxContextCLIOverridesEnvironmentOverridesYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(maxContext: 8192),
            environment: ["MACPROVIDER_MAX_CONTEXT_OVERRIDE": "16384"],
            fileExists: { _ in true },
            readFile: { _ in "max_context_override: 4096\n" }
        )
        XCTAssertEqual(config.maxContextOverride, 8192)
    }

    func testMaxContextYAMLApplied() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "max_context_override: 4096\n" }
        )
        XCTAssertEqual(config.maxContextOverride, 4096)
    }

    // MARK: - --max-batch

    func testMaxBatchCLIOverridesEnvironmentOverridesYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(maxBatch: 4),
            environment: ["MACPROVIDER_MAX_CONCURRENCY_OVERRIDE": "2"],
            fileExists: { _ in true },
            readFile: { _ in "max_concurrency_override: 1\n" }
        )
        XCTAssertEqual(config.maxConcurrencyOverride, 4)
    }

    func testMaxBatchYAMLApplied() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "max_concurrency_override: 2\n" }
        )
        XCTAssertEqual(config.maxConcurrencyOverride, 2)
    }

    func testMaxConcurrencyDepthOverrideWinsOverRollbackSafeKey() throws {
        // #1906: a depth above 8 lives in max_concurrency_depth_override;
        // max_concurrency_override stays <= 8 so a pre-#1906 CLI still starts.
        let yaml = "max_concurrency_override: 8\nmax_concurrency_depth_override: 16\n"
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in yaml }
        )
        XCTAssertEqual(config.maxConcurrencyOverride, 16)
        let env = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: ["MACPROVIDER_MAX_CONCURRENCY_OVERRIDE": "2"],
            fileExists: { _ in true },
            readFile: { _ in yaml }
        )
        XCTAssertEqual(env.maxConcurrencyOverride, 2, "environment still overrides the file")
        let cli = try ConfigLoader.load(
            cli: CLIOverrides(maxBatch: 3),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in yaml }
        )
        XCTAssertEqual(cli.maxConcurrencyOverride, 3, "--max-batch still overrides the file")
    }

    func testLegacyMaxConcurrencyOverrideChangedAfterDepthWins() throws {
        // #1906 round-2 audit: an older CLI's apply or an operator edit that
        // moves max_concurrency_override off 8 (e.g. 1 for a draft model) must
        // not be silently overridden by a stale depth key.
        for (legacy, expected) in [(1, 1), (4, 4)] {
            let yaml = "max_concurrency_override: \(legacy)\nmax_concurrency_depth_override: 16\n"
            let config = try ConfigLoader.load(
                cli: CLIOverrides(),
                environment: [:],
                fileExists: { _ in true },
                readFile: { _ in yaml }
            )
            XCTAssertEqual(config.maxConcurrencyOverride, expected)
        }
        let depthOnly = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "max_concurrency_depth_override: 12\n" }
        )
        XCTAssertEqual(depthOnly.maxConcurrencyOverride, 12)
    }

    // MARK: - continuous batching controls

    func testContinuousBatchingCLIOverridesEnvironmentOverridesYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(continuousBatching: "on", continuousBatchQueueLimit: 7),
            environment: [
                "MACPROVIDER_CONTINUOUS_BATCHING": "canary",
                "MACPROVIDER_CONTINUOUS_BATCH_QUEUE_LIMIT": "5",
            ],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batching: off\ncontinuous_batch_queue_limit: 3\n" }
        )
        XCTAssertEqual(config.continuousBatching, .on)
        XCTAssertEqual(config.continuousBatchQueueLimit, 7)
    }

    func testContinuousBatchingEnvironmentOverridesYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [
                "MACPROVIDER_CONTINUOUS_BATCHING": "canary",
                "MACPROVIDER_CONTINUOUS_BATCH_QUEUE_LIMIT": "6",
            ],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batching: off\ncontinuous_batch_queue_limit: 2\n" }
        )
        XCTAssertEqual(config.continuousBatching, .canary)
        XCTAssertEqual(config.continuousBatchQueueLimit, 6)
    }

    func testContinuousBatchingYAMLApplied() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batching: canary\ncontinuous_batch_queue_limit: 4\n" }
        )
        XCTAssertEqual(config.continuousBatching, .canary)
        XCTAssertEqual(config.continuousBatchQueueLimit, 4)
    }

    // SPEC-038 AC-25 bounded admission wait. Same triple source as the queue
    // limit: CLI over env over YAML, absent ⇒ the scheduler's 30s default.
    func testContinuousBatchQueueWaitTimeoutCLIOverridesEnvironmentOverridesYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(continuousBatchQueueWaitTimeoutMS: 9_000),
            environment: ["MACPROVIDER_CONTINUOUS_BATCH_QUEUE_WAIT_TIMEOUT_MS": "5000"],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batch_queue_wait_timeout_ms: 3000\n" }
        )
        XCTAssertEqual(config.continuousBatchQueueWaitTimeoutMS, 9_000)
    }

    func testMLXCacheLimitReadsYAMLAndEnvironmentOverridesIt() throws {
        let fromYAML = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "mlx_cache_limit_mb: 4096\n" }
        )
        XCTAssertEqual(fromYAML.mlxCacheLimitMB, 4096)
        let fromEnvironment = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: ["MACPROVIDER_MLX_CACHE_LIMIT_MB": "0"],
            fileExists: { _ in true },
            readFile: { _ in "mlx_cache_limit_mb: 4096\n" }
        )
        XCTAssertEqual(fromEnvironment.mlxCacheLimitMB, 0, "0 is valid: it disables the MLX cache")
        let unset = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "" }
        )
        XCTAssertNil(unset.mlxCacheLimitMB, "unset preserves operator intent; runtime selects the RAM default")
    }

    func testMLXCacheDefaultUsesExactPhysicalMemoryBoundaryWithoutOverflow() {
        let gib: UInt64 = 1024 * 1024 * 1024
        // SPEC-038 v0.3.36: every Mac above 8 GiB (and unknown RAM) gets 2048 MiB.
        for (ram, expected) in [(UInt64(0), 2048), (4 * gib, 128), (8 * gib, 256),
                                (8 * gib + 1, 2048), (16 * gib, 2048), (256 * gib, 2048),
                                (UInt64.max, 2048)] as [(UInt64, Int?)] {
            XCTAssertEqual(ModelRuntime.resolvedMLXCacheLimitMB(
                configured: nil, physicalMemoryBytes: ram), expected, "RAM bytes=\(ram)")
        }
    }

    func testLFM25ModelCacheCapPreservesSmallerLimitsAndOtherModels() {
        let mib = 1024 * 1024
        for baseline in [0, 128 * mib, 512 * mib, 4096 * mib, Int.max] {
            for lfm in ["liquidai/lfm2.5-24b-a2b", "LiquidAI/LFM2.5-24B-A2B-MLX-4bit"] {
                XCTAssertEqual(ModelRuntime.modelScopedMLXCacheLimitBytes(
                    modelID: lfm, baselineBytes: baseline), min(baseline, 512 * mib))
            }
            for other in [nil, "mlx-community/Llama-3.2-3B-Instruct-4bit", "glm5_next",
                          "qwen", "deepseek_v4", "other/LFM2.5-24B-A2B",
                          "LiquidAI/LFM2.5-24B-A2B-MLX-8bit"] as [String?] {
                XCTAssertEqual(ModelRuntime.modelScopedMLXCacheLimitBytes(
                    modelID: other, baselineBytes: baseline), baseline)
            }
        }
    }

    func testLFM25CachePolicyUsesVerifiedAliasOnlyForItsConfiguredLocalPath() {
        let lfm = "liquidai/lfm2.5-24b-a2b"
        let path = "/local/snapshot"
        XCTAssertEqual(ModelRuntime.modelCachePolicyID(
            target: path, configuredModelID: path, verifiedCatalogModelID: lfm), lfm)
        XCTAssertEqual(ModelRuntime.modelCachePolicyID(
            target: path, configuredModelID: path, verifiedCatalogModelID: nil), path)
        XCTAssertEqual(ModelRuntime.modelCachePolicyID(
            target: "qwen", configuredModelID: path, verifiedCatalogModelID: lfm), "qwen")
        XCTAssertEqual(ModelRuntime.modelCachePolicyID(
            target: lfm, configuredModelID: path, verifiedCatalogModelID: "qwen"), lfm)
        XCTAssertNil(ModelRuntime.modelCachePolicyID(
            target: nil, configuredModelID: nil, verifiedCatalogModelID: lfm))
    }

    func testExplicitMLXCacheSelectionIsNeverReplacedByRAMDefault() {
        for ram: UInt64 in [0, 8 * 1024 * 1024 * 1024, UInt64.max] {
            for explicit in [0, 1, 256, 4096, ModelRuntime.maximumMLXCacheLimitMB, -1, Int.max] {
                XCTAssertEqual(ModelRuntime.resolvedMLXCacheLimitMB(
                    configured: explicit, physicalMemoryBytes: ram), explicit)
            }
        }
    }

    func testNilModelRetainsCacheSelectionForFirstSignedWarmLoadWithoutMetal() async throws {
        for configured in [nil, 0, 256] as [Int?] {
            let runtime = try await ModelRuntime(modelID: nil, mlxCacheLimitMB: configured)
            let deferred = await runtime.mlxCacheLimitMBForLoading
            XCTAssertEqual(deferred, ModelRuntime.resolvedMLXCacheLimitMB(
                configured: configured, physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory))
        }
    }

    func testInvalidNativeMLXCacheLimitFailsBeforeAnyModelOrMetalLoad() async {
        for invalid in [-1, ModelRuntime.maximumMLXCacheLimitMB + 1, Int.max] {
            do {
                _ = try await ModelRuntime(modelID: nil, mlxCacheLimitMB: invalid)
                XCTFail("Invalid explicit cache limit must be rejected: \(invalid)")
            } catch {
                XCTAssertTrue(error is ModelRuntimeLoadError)
            }
        }
    }

    func testApplyMLXCacheLimitIgnoresUnsetOrOutOfRange() {
        XCTAssertNil(ModelRuntime.applyMLXCacheLimit(megabytes: nil))
        XCTAssertNil(ModelRuntime.applyMLXCacheLimit(megabytes: -1))
        XCTAssertNil(ModelRuntime.applyMLXCacheLimit(megabytes: Int.max), "an overflowing value must not be converted")
    }

    /// SPEC-039 FR-PKV5 v0.1.33: explicit kv_bits for a gpt-oss model fails
    /// serve preflight; other models and an unset kv_bits pass.
    func testServingKnobsPreflightRefusesExplicitKVBitsForGptOss() throws {
        var config = AppConfig.defaults()
        config.model = "openai/gpt-oss-120b"
        XCTAssertNoThrow(try ServeCommand.runServingKnobsPreflight(config))
        config.kvBitsOverride = 8
        XCTAssertThrowsError(try ServeCommand.runServingKnobsPreflight(config))
        config.model = "meta-llama/llama-3.1-8b-instruct"
        XCTAssertNoThrow(try ServeCommand.runServingKnobsPreflight(config))
        config.modelCatalogModelID = "mlx-community/gpt-oss-20b-MXFP4-Q8"
        XCTAssertThrowsError(try ServeCommand.runServingKnobsPreflight(config))
    }

    func testMLXCacheLimitPreflightRejectsOutOfRangeWhateverTheBatchingMode() throws {
        for mode in [ContinuousBatchingMode.off, .canary] {
            var config = AppConfig.defaults()
            config.continuousBatching = mode
            for invalid in [-1, ModelRuntime.maximumMLXCacheLimitMB + 1, Int.max] {
                config.mlxCacheLimitMB = invalid
                XCTAssertThrowsError(try ServeCommand.runServingKnobsPreflight(config), "mode=\(mode) value=\(invalid)")
            }
            for valid in [0, 2048, ModelRuntime.maximumMLXCacheLimitMB] {
                config.mlxCacheLimitMB = valid
                XCTAssertNoThrow(try ServeCommand.runServingKnobsPreflight(config), "mode=\(mode) value=\(valid)")
            }
        }
    }

    func testApplyMLXCacheLimitConvertsMegabytes() throws {
        // Setting the limit initializes the Metal device.
        let bundle = Bundle(for: Self.self)
        guard PagedKVMetallibGate.defaultMetallibExists()
            || PagedKVMetallibGate.defaultMetallibExists(
                bundleURL: bundle.resourceURL, executableURL: bundle.executableURL)
        else {
            throw XCTSkip("MLX default metallib is unavailable in this test host")
        }
        XCTAssertEqual(ModelRuntime.applyMLXCacheLimit(megabytes: 2), 2 * 1024 * 1024)
    }

    func testPostPrefillBufferCacheHelperClearsExactlyOnce() {
        var clearCount = 0

        ModelRuntime.clearMLXBufferCacheAfterPrefill {
            clearCount += 1
        }

        XCTAssertEqual(clearCount, 1)
    }

    func testChunkedPrefillClearsTemporaryBuffersOnlyAtPromptCompletion() {
        var clearCount = 0
        // A boundary-only chunk and its unchanged continuation must not flush
        // allocations between forwards. The final prompt chunk releases them,
        // matching serial prefill before decode starts.
        for final in [false, false, false, true] {
            ModelRuntime.clearMLXBufferCacheAfterPrefill(isFinalChunk: final) {
                clearCount += 1
            }
            XCTAssertEqual(clearCount, final ? 1 : 0)
        }
        XCTAssertEqual(clearCount, 1)
    }

    func testContinuousBatchQueueWaitTimeoutEnvironmentOverridesYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: ["MACPROVIDER_CONTINUOUS_BATCH_QUEUE_WAIT_TIMEOUT_MS": "5000"],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batch_queue_wait_timeout_ms: 3000\n" }
        )
        XCTAssertEqual(config.continuousBatchQueueWaitTimeoutMS, 5_000)
    }

    func testContinuousBatchQueueWaitTimeoutYAMLAppliedAndDefaultsToUnset() throws {
        let yaml = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batch_queue_wait_timeout_ms: 3000\n" }
        )
        XCTAssertEqual(yaml.continuousBatchQueueWaitTimeoutMS, 3_000)
        XCTAssertNil(AppConfig.defaults().continuousBatchQueueWaitTimeoutMS)
    }

    func testContinuousBatchQueueWaitTimeoutPreflightRejectsOutOfRangeWhateverTheBatchingMode() throws {
        let maximum = ContinuousBatchSchedulerConfiguration.maximumQueueWaitTimeoutMS
        for mode in [ContinuousBatchingMode.off, .canary] {
            var config = AppConfig.defaults()
            config.continuousBatching = mode
            for invalid in [0, -1, maximum + 1, Int.max] {
                config.continuousBatchQueueWaitTimeoutMS = invalid
                XCTAssertThrowsError(try ServeCommand.runServingKnobsPreflight(config), "mode=\(mode) value=\(invalid)")
            }
            for valid in [1, 600_000, maximum] {
                config.continuousBatchQueueWaitTimeoutMS = valid
                XCTAssertNoThrow(try ServeCommand.runServingKnobsPreflight(config), "mode=\(mode) value=\(valid)")
            }
        }
    }

    func testContinuousBatchPrefillTokensPerIterationCLIOverridesEnvironmentOverridesYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(continuousBatchPrefillTokensPerIteration: 4_096),
            environment: ["MACPROVIDER_CONTINUOUS_BATCH_PREFILL_TOKENS_PER_ITERATION": "3072"],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batch_prefill_tokens_per_iteration: 1024\n" }
        )
        XCTAssertEqual(config.continuousBatchPrefillTokensPerIteration, 4_096)
    }

    func testContinuousBatchPrefillTokensPerIterationEnvironmentOverridesYAML() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: ["MACPROVIDER_CONTINUOUS_BATCH_PREFILL_TOKENS_PER_ITERATION": "3072"],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batch_prefill_tokens_per_iteration: 1024\n" }
        )
        XCTAssertEqual(config.continuousBatchPrefillTokensPerIteration, 3_072)
    }

    func testContinuousBatchPrefillTokensPerIterationYAMLAppliedAndDefaultsToUnset() throws {
        let yaml = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batch_prefill_tokens_per_iteration: 1024\n" }
        )
        XCTAssertEqual(yaml.continuousBatchPrefillTokensPerIteration, 1_024)
        XCTAssertNil(AppConfig.defaults().continuousBatchPrefillTokensPerIteration)
    }

    func testContinuousBatchPrefillTokensPerIterationPreflightRejectsOutOfRangeWhateverTheBatchingMode() throws {
        let maximum = ContinuousBatchSchedulerConfiguration.maximumPrefillTokensPerIteration
        for mode in [ContinuousBatchingMode.off, .canary] {
            var config = AppConfig.defaults()
            config.continuousBatching = mode
            for invalid in [0, -1, maximum + 1, Int.max] {
                config.continuousBatchPrefillTokensPerIteration = invalid
                XCTAssertThrowsError(try ServeCommand.runServingKnobsPreflight(config), "mode=\(mode) value=\(invalid)")
            }
            for valid in [1, 2_048, maximum] {
                config.continuousBatchPrefillTokensPerIteration = valid
                XCTAssertNoThrow(try ServeCommand.runServingKnobsPreflight(config), "mode=\(mode) value=\(valid)")
            }
        }
    }

    func testContinuousBatchingPlainYAMLOnAndOffPreserveRawThreeStateMode() throws {
        for (raw, expected) in [("on", ContinuousBatchingMode.on), ("off", .off)] {
            let config = try ConfigLoader.load(
                cli: CLIOverrides(),
                environment: [:],
                fileExists: { _ in true },
                readFile: { _ in "continuous_batching: \(raw)\n" }
            )
            XCTAssertEqual(config.continuousBatching, expected)
        }
    }

    func testContinuousBatchingRejectsInvalidMode() throws {
        XCTAssertThrowsError(try ConfigLoader.load(
            cli: CLIOverrides(continuousBatching: "maybe"),
            environment: [:],
            fileExists: { _ in false },
            readFile: { _ in "" }
        ))
    }

    func testContinuousBatchingRejectsInvalidModeFromEnvironment() throws {
        XCTAssertThrowsError(try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: ["MACPROVIDER_CONTINUOUS_BATCHING": "maybe"],
            fileExists: { _ in false },
            readFile: { _ in "" }
        ))
    }

    func testContinuousBatchingRejectsInvalidModeFromYAML() throws {
        XCTAssertThrowsError(try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batching: maybe\n" }
        ))
    }

    func testContinuousBatchingRejectsBooleanYAMLMode() throws {
        XCTAssertThrowsError(try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batching: true\n" }
        ))
    }

    // MARK: - Preflight validation

    func testKvBitsPreflightRejectsInvalidValue() throws {
        var config = AppConfig.defaults()
        config.kvBitsOverride = 5
        XCTAssertThrowsError(try ServeCommand.runServingKnobsPreflight(config))
    }

    func testKvBitsPreflightAcceptsFour() throws {
        var config = AppConfig.defaults()
        config.kvBitsOverride = 4
        XCTAssertNoThrow(try ServeCommand.runServingKnobsPreflight(config))
    }

    func testKvBitsPreflightAcceptsEight() throws {
        var config = AppConfig.defaults()
        config.kvBitsOverride = 8
        XCTAssertNoThrow(try ServeCommand.runServingKnobsPreflight(config))
    }

    func testKvBitsPreflightAcceptsNil() throws {
        let config = AppConfig.defaults()
        XCTAssertNoThrow(try ServeCommand.runServingKnobsPreflight(config))
    }

    func testPagedKVStrictModeRejectsAtServeStartupWhileRuntimeProofUnavailable() throws {
        var config = AppConfig.defaults()
        config.pagedKV = PagedKVConfig(enabled: true, fallbackPolicy: .strict)
        XCTAssertTrue(ServeCommand.pagedKVStrictStartupRejectEvent.contains("reason=paged_preflight_reject"))
        XCTAssertThrowsError(try ServeCommand.runServingKnobsPreflight(config)) { error in
            XCTAssertEqual(error as? ExitCode, ExitCode(2))
        }
    }

    func testPagedKVModelCapabilitiesDetectMoEFromConfigAndExpertIDPattern() {
        let config = Data("""
        {"model_type":"qwen3","architectures":["Qwen3ForCausalLM"],"num_experts":128}
        """.utf8)
        let metadata = ModelRuntime.pagedKVModelCapabilities(
            modelID: "mlx-community/Qwen-Expert-Test",
            configJSONData: config
        )
        XCTAssertEqual(metadata.modelFamily, "qwen")
        XCTAssertTrue(metadata.requiresMoEDispatch)

        let patternFallback = ModelRuntime.pagedKVModelCapabilities(
            modelID: "mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit",
            configJSONData: Data("{}".utf8)
        )
        XCTAssertTrue(patternFallback.requiresMoEDispatch)

        let dense = ModelRuntime.pagedKVModelCapabilities(
            modelID: "mlx-community/Qwen3-8B-4bit",
            configJSONData: Data(#"{"model_type":"qwen3"}"#.utf8)
        )
        XCTAssertFalse(dense.requiresMoEDispatch)
    }

    func testPagedKVModelCapabilitiesDeriveAdmittedGPTOSSFamilyFromConfig() {
        let gptOSS = ModelRuntime.pagedKVModelCapabilities(
            modelID: "mlx-community/gpt-oss-20b-MXFP4-Q8",
            configJSONData: Data("""
            {
              "model_type": "gpt_oss",
              "architectures": ["GptOssForCausalLM"],
              "num_local_experts": 32,
              "num_experts_per_tok": 4
            }
            """.utf8)
        )
        XCTAssertEqual(gptOSS.modelFamily, "gpt_oss")
        XCTAssertTrue(gptOSS.requiresMoEDispatch)

        let gemma4 = ModelRuntime.pagedKVModelCapabilities(
            modelID: "mlx-community/gemma-4-26b-a4b-it-4bit",
            configJSONData: Data(#"{"model_type":"gemma4","architectures":["Gemma4ForConditionalGeneration"]}"#.utf8)
        )
        XCTAssertEqual(gemma4.modelFamily, "gemma4")
        // SPEC-039 v0.1.35 recognizes the family for the exact 12B mixed
        // class only; this artifact is no verified layout.
        XCTAssertTrue(PagedKVAttachGate.recognizedModelFamilies.contains(gemma4.modelFamily))
        XCTAssertFalse(gemma4.hybridDecoderArchitectureVerified)
        XCTAssertNil(gemma4.slidingWindowAttention)

        // Ripple-65B Preview (#2270) is labelled, and is not a paged-KV family.
        let ripple = ModelRuntime.pagedKVModelCapabilities(
            modelID: "frogggias/Ripple-65B-Preview-MLX-4bit",
            configJSONData: Data(#"{"model_type":"ricursive","architectures":["RicursiveForCausalLM"]}"#.utf8)
        )
        XCTAssertEqual(ripple.modelFamily, "ricursive")
        XCTAssertFalse(PagedKVAttachGate.recognizedModelFamilies.contains(ripple.modelFamily))

        // LFM3 1.7B (#2231) is labelled, and is not a paged-KV family.
        let lfm3 = ModelRuntime.pagedKVModelCapabilities(
            modelID: "LiquidAI/LFM3-1.7B-MLX-4bit",
            configJSONData: Data(#"{"model_type":"lfm3","architectures":["Lfm3ForCausalLM"]}"#.utf8)
        )
        XCTAssertEqual(lfm3.modelFamily, "lfm3")
        XCTAssertFalse(PagedKVAttachGate.recognizedModelFamilies.contains(lfm3.modelFamily))

        // Qwen3.8-Flash-Next (#2409) is labelled apart from `qwen`. It is a
        // paged-KV family, but a config without the verified layer layout
        // stays unverified, so attach fails closed on the cache class.
        let qwen4Exp = ModelRuntime.pagedKVModelCapabilities(
            modelID: "latent-variable/Qwen3.8-Flash-Next-heretic-2-oQ4e-mtp",
            configJSONData: Data(#"{"model_type":"qwen4_exp","architectures":["Qwen4ExpForConditionalGeneration"],"text_config":{"model_type":"qwen4_exp_text"}}"#.utf8)
        )
        XCTAssertEqual(qwen4Exp.modelFamily, "qwen4_exp")
        XCTAssertTrue(PagedKVAttachGate.recognizedModelFamilies.contains(qwen4Exp.modelFamily))
        XCTAssertFalse(qwen4Exp.hybridDecoderArchitectureVerified)
        XCTAssertNil(qwen4Exp.qwen4ExpAttention)

        // DeepSeek V4-Flash has its own row-owned pool bridge. Recognizing
        // the family never admits an unverified raw artifact or layout;
        // V4.1 (`deepseek_v41`) is a different model.
        let dsv4 = ModelRuntime.pagedKVModelCapabilities(
            modelID: "TensorFold/DeepSeek-V4-Flash-0731-MXFP4-MLX",
            configJSONData: Data(#"{"model_type":"deepseek_v4","architectures":["DeepseekV4ForCausalLM"],"n_routed_experts":256,"num_experts_per_tok":6}"#.utf8)
        )
        XCTAssertEqual(dsv4.modelFamily, "deepseek_v4")
        XCTAssertTrue(PagedKVAttachGate.recognizedModelFamilies.contains(dsv4.modelFamily))
        XCTAssertFalse(dsv4.hybridDecoderArchitectureVerified)
        XCTAssertNil(dsv4.deepseekV4Pool)
        let dsv41 = ModelRuntime.pagedKVModelCapabilities(
            modelID: "deepseek-ai/DeepSeek-V4.1-Flash",
            configJSONData: Data(#"{"model_type":"deepseek_v41","architectures":["DeepseekV41ForConditionalGeneration"]}"#.utf8)
        )
        XCTAssertNotEqual(dsv41.modelFamily, "deepseek_v4")

        // GLM-5.3-Flash: the SPEC-039 v0.1.17 paged family, MoE from the
        // expert counts under `text_config`.
        let glm5Next = ModelRuntime.pagedKVModelCapabilities(
            modelID: "Jundot/GLM-5.3-Flash-oQ4e-mtp",
            configJSONData: Data(#"""
            {"model_type":"glm5_next","architectures":["Glm5NextForConditionalGeneration"],
             "text_config":{"model_type":"glm5_next_text","n_routed_experts":288,"num_experts_per_tok":8}}
            """#.utf8)
        )
        XCTAssertEqual(glm5Next.modelFamily, "glm5_next")
        XCTAssertTrue(glm5Next.requiresMoEDispatch)
        // A path-style artifact id is not the allowlisted catalog identity.
        XCTAssertFalse(glm5Next.hybridDecoderArchitectureVerified)
        XCTAssertNil(glm5Next.sparseAttention)
        XCTAssertTrue(PagedKVAttachGate.recognizedModelFamilies.contains(glm5Next.modelFamily))
        let glm5NextText = ModelRuntime.pagedKVModelCapabilities(
            modelID: nil,
            configJSONData: Data(#"{"model_type":"glm5_next_text","n_routed_experts":288}"#.utf8)
        )
        XCTAssertEqual(glm5NextText.modelFamily, "glm5_next")
        XCTAssertTrue(glm5NextText.requiresMoEDispatch)

        let invalidJSONDoesNotFallBackToModelID = ModelRuntime.pagedKVModelCapabilities(
            modelID: "mlx-community/Qwen3-8B-4bit",
            configJSONData: Data(#"{"model_type": Infinity}"#.utf8)
        )
        XCTAssertEqual(invalidJSONDoesNotFallBackToModelID.modelFamily, "unknown")
        XCTAssertFalse(PagedKVAttachGate.recognizedModelFamilies.contains(invalidJSONDoesNotFallBackToModelID.modelFamily))

        let unknownConfigDoesNotFallBackToModelID = ModelRuntime.pagedKVModelCapabilities(
            modelID: "mlx-community/Llama-3.2-3B-Instruct-4bit",
            configJSONData: Data(#"{"model_type":"surprise","architectures":["SurpriseForCausalLM"]}"#.utf8)
        )
        XCTAssertEqual(unknownConfigDoesNotFallBackToModelID.modelFamily, "unknown")
        XCTAssertFalse(PagedKVAttachGate.recognizedModelFamilies.contains(unknownConfigDoesNotFallBackToModelID.modelFamily))
    }

    func testPagedKVAttachedDecisionPassesPreflightWhenRuntimeBridgeOwnsRequestReservation() throws {
        let proof = PagedKVHardwareSizingProof(
            modelID: "mlx-community/Qwen-Test",
            modelSHA256: String(repeating: "a", count: 64),
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            modelFamily: "qwen",
            hardwareClass: "apple-silicon-test",
            metallibSHA256: String(repeating: "b", count: 64),
            kernelIdentifier: "macprovider_paged_kv_gather_v1",
            blockSizeTokens: 32,
            maxPhysicalBlocks: 64,
            maxResidentTokens: 2048,
            parityLabel: "sdpa-parity-v1"
        )
        let observedIdentity = PagedKVObservedRuntimeIdentity(
            hardwareClass: proof.hardwareClass,
            metallibSHA256: proof.metallibSHA256,
            kernelIdentifier: proof.kernelIdentifier,
            parityLabel: proof.parityLabel,
            moeDispatchProven: false,
            poolEpoch: proof.poolEpoch,
            source: .runtimeMeasurement
        )
        let decision = PagedKVAttachGate.decide(
            config: PagedKVConfig(enabled: true, blockSizeTokens: 32, maxPhysicalBlocks: 64),
            runtimeCacheClass: "KVCacheSimple",
            kvBits: nil,
            modelID: proof.modelID,
            modelSHA256: proof.modelSHA256,
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            modelFamily: "qwen",
            requiresMoEDispatch: false,
            gates: PagedKVGates(
                identityAvailable: true,
                observedHardwareClass: proof.hardwareClass,
                metallibAvailable: true,
                kernelRegistered: true,
                parityEstablished: true,
                hardwareSizingProof: proof,
                observedMetallibSHA256: proof.metallibSHA256,
                observedKernelIdentifier: proof.kernelIdentifier,
                observedParityLabel: proof.parityLabel,
                engineBridgeAvailable: true,
                observedRuntimeIdentity: observedIdentity
            )
        )
        XCTAssertNotNil(decision.descriptor)
        XCTAssertNoThrow(try ModelRuntime.enforcePagedKVPreflight(decision))
    }

    func testMaxContextPreflightRejectsZero() throws {
        var config = AppConfig.defaults()
        config.maxContextOverride = 0
        XCTAssertThrowsError(try ServeCommand.runServingKnobsPreflight(config))
    }

    func testMaxBatchPreflightRejectsZero() throws {
        var config = AppConfig.defaults()
        config.maxConcurrencyOverride = 0
        XCTAssertThrowsError(try ServeCommand.runServingKnobsPreflight(config))
    }

    func testMaxBatchPreflightRejectsAboveThreadLimit() throws {
        var config = AppConfig.defaults()
        config.maxConcurrencyOverride = ProviderCapacity.maxConcurrencyOverrideLimit + 1
        XCTAssertThrowsError(try ServeCommand.runServingKnobsPreflight(config))
    }

    func testContinuousBatchQueueLimitPreflightRejectsZero() throws {
        var config = AppConfig.defaults()
        config.continuousBatching = .canary
        config.continuousBatchQueueLimit = 0
        XCTAssertThrowsError(try ServeCommand.runServingKnobsPreflight(config))
    }

    func testContinuousBatchQueueLimitPreflightClampsExcessiveQueue() throws {
        var config = AppConfig.defaults()
        config.continuousBatching = .canary
        config.maxConcurrencyOverride = 2
        config.continuousBatchQueueLimit = 17
        XCTAssertNoThrow(try ServeCommand.runServingKnobsPreflight(config))
        XCTAssertEqual(
            ContinuousBatchingPolicy.queueLimitClampEvent(configured: 17, maxActiveRows: 2),
            "event=cb_queue_limit_clamped configured=17 effective=16 rows=2"
        )
    }

    /// #2078: a provider configured with queue limit 16 whose owner pin is
    /// removed under a signed `max_served_slots` ceiling of 4 starts and
    /// serves. Preflight sees one unpinned row (bound 8) and clamps instead
    /// of exiting; the scheduler then builds the ceiling's 4 rows.
    func testQueueLimitAboveBoundUnderSignedCeilingStartsAndServes() throws {
        var config = AppConfig.defaults()
        config.continuousBatching = .canary
        config.maxConcurrencyOverride = nil
        config.continuousBatchQueueLimit = 16
        XCTAssertNoThrow(try ServeCommand.runServingKnobsPreflight(config))
        XCTAssertEqual(ContinuousBatchingPolicy.queueLimit(configured: 16, maxActiveRows: 1), 8)
        XCTAssertEqual(
            ContinuousBatchingPolicy.queueLimitClampEvent(configured: 16, maxActiveRows: 1),
            "event=cb_queue_limit_clamped configured=16 effective=8 rows=1"
        )

        // The signed ceiling permits four rows on the Studio tier, while
        // the 8 GiB physical-memory bound keeps the same policy at three.
        for (memoryGiB, expectedRows) in [(256, 4), (8, 3)] {
            let plan = AutoServedSlots.plan(
                configuredSlots: nil,
                source: nil,
                draftConfigured: false,
                emergencyOff: false,
                provisionalPolicyEntry: true,
                recommendedSlots: { 8 },
                memoryFitKnown: true,
                policyCeiling: 4,
                physicalMemoryBytes: UInt64(memoryGiB) * 1_073_741_824
            )
            XCTAssertEqual(plan.rows, expectedRows)
            let capability = ContinuousBatchingPolicy.configurationCapability(
                mode: .canary,
                maxBatch: plan.rows,
                queueLimit: 16,
                kvBits: nil,
                draftConfigured: false
            )
            XCTAssertEqual(capability.maxActiveRows, expectedRows)
            XCTAssertEqual(capability.queueLimit, 16, "the configured value serves once the rows hold it")
            XCTAssertNil(ContinuousBatchingPolicy.queueLimitClampEvent(configured: 16, maxActiveRows: expectedRows))
        }
        XCTAssertNil(ContinuousBatchingPolicy.queueLimitClampEvent(configured: nil, maxActiveRows: 1))
    }

    func testContinuousBatchQueueLimitIsInertWhenContinuousBatchingIsOff() throws {
        var config = AppConfig.defaults()
        config.continuousBatching = .off
        config.maxConcurrencyOverride = 2
        config.continuousBatchQueueLimit = 0
        XCTAssertNoThrow(try ServeCommand.runServingKnobsPreflight(config))

        config.continuousBatchQueueLimit = 17
        XCTAssertNoThrow(try ServeCommand.runServingKnobsPreflight(config))
    }

    func testContinuousBatchingPolicyBoundsConfiguredQueueToActiveRows() {
        XCTAssertEqual(
            ContinuousBatchingPolicy.queueLimit(configured: Int.max, maxActiveRows: 2),
            16
        )
    }

    func testContinuousBatchingStrictOnRejectsBeforeProviderReadinessWithoutRuntimeBridge() throws {
        var config = AppConfig.defaults()
        config.continuousBatching = .on
        config.maxConcurrencyOverride = 2
        XCTAssertThrowsError(try ServeCommand.runContinuousBatchingPreflight(config, schedulerBackendAvailable: false))
        // With the production scheduler bridge installed, valid strict `on`
        // proceeds to model load and post-load descriptor/scheduler validation,
        // while config-level incompatibilities still fail before model load.
        XCTAssertNoThrow(try ServeCommand.runContinuousBatchingPreflight(config))

        var quantized = config
        quantized.kvBitsOverride = 4
        XCTAssertThrowsError(try ServeCommand.runContinuousBatchingPreflight(quantized))

        var drafted = config
        drafted.draftModel = "mlx-community/draft-model"
        XCTAssertThrowsError(try ServeCommand.runContinuousBatchingPreflight(drafted))
    }

    // Lock the fail-closed strict-mode error contract (status + code), not just
    // that it throws — a future regression could keep "throws" while silently
    // changing the client-visible status or reason code.
    func testValidateStrictStartupErrorContract() throws {
        func assertStrictError(
            kvBits: Int?,
            draftConfigured: Bool,
            expectedStatus: Int,
            expectedCode: String,
            line: UInt = #line
        ) {
            let capability = ContinuousBatchingPolicy.capability(
                mode: .on,
                maxBatch: 2,
                queueLimit: nil,
                kvBits: kvBits,
                draftConfigured: draftConfigured,
                schedulerBackendAvailable: false,
                pagedKVDecision: .disabled,
                requestedTuple: nil,
                acceptanceCoverage: .unrestrictedForTests
            )
            XCTAssertThrowsError(
                try ContinuousBatchingPolicy.validateStrictStartup(capability),
                line: line
            ) { error in
                guard let apiError = error as? APIError else {
                    return XCTFail("expected APIError, got \(error)", line: line)
                }
                XCTAssertEqual(apiError.status, expectedStatus, line: line)
                XCTAssertEqual(apiError.code, expectedCode, line: line)
                XCTAssertFalse(apiError.message.isEmpty, line: line)
            }
        }

        // Missing local engine capability => fail closed before inference.
        assertStrictError(
            kvBits: nil,
            draftConfigured: false,
            expectedStatus: 503,
            expectedCode: "continuous_batching_local_capability_unavailable"
        )
        // kv_bits requested => 400 continuous_batching_unsupported_kv_bits.
        assertStrictError(
            kvBits: 4,
            draftConfigured: false,
            expectedStatus: 400,
            expectedCode: "continuous_batching_unsupported_kv_bits"
        )
        // Draft model requested => 400 draft_model_capacity_shortfall (draft takes precedence).
        assertStrictError(
            kvBits: nil,
            draftConfigured: true,
            expectedStatus: 400,
            expectedCode: "draft_model_capacity_shortfall"
        )
    }

    // Off mode is inert: strict validation never throws regardless of otherwise-
    // unsupported inputs (FR-CB9 flag-off parity).
    func testValidateStrictStartupOffModeIsInert() throws {
        let capability = ContinuousBatchingPolicy.capability(
            mode: .off,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: 4,
            draftConfigured: true,
            schedulerBackendAvailable: false,
            pagedKVDecision: .disabled,
            requestedTuple: nil,
            acceptanceCoverage: .unrestrictedForTests
        )
        XCTAssertNil(capability.unsupportedReason)
        XCTAssertNoThrow(try ContinuousBatchingPolicy.validateStrictStartup(capability))
    }

    func testContinuousBatchingCanaryAllowsRuntimeReasonCodedSerialRouting() throws {
        var config = AppConfig.defaults()
        config.continuousBatching = .canary
        config.maxConcurrencyOverride = 2
        XCTAssertNoThrow(try ServeCommand.runContinuousBatchingPreflight(config))
    }

    // SPEC-038 AC-26: a positive cached hit batches only with the flag on, a
    // usable retained handoff, AND `cached_turns_accepted` on the covering
    // accepted tuple. Every other combination keeps the fence, with a reason
    // that says which condition failed.
    func testUnsupportedMaterializationRoutesColdAndWarmKeyedRequestsWithoutDisablingOrdinaryCB() throws {
        for mode in [ContinuousBatchingMode.canary, .on] {
            let ordinary = ContinuousBatchingCapability(
                mode: mode, maxActiveRows: 4, queueLimit: 8, descriptor: nil, unsupportedReason: nil)
            for key in [nil, "", " \n\t"] as [String?] {
                let unkeyed = ModelRuntime.keyedMaterializationCapability(
                    ordinary, conversationKey: key, supportsMaterialization: false)
                XCTAssertNil(unkeyed.unsupportedReason)
                XCTAssertEqual(unkeyed.maxActiveRows, 4)
            }
            // The admission fence intentionally has no cache-hit input: both
            // the first turn and a warm continuation need the same safe route.
            let keyed = ModelRuntime.keyedMaterializationCapability(
                ordinary, conversationKey: "conv:cold-or-warm", supportsMaterialization: false)
            XCTAssertEqual(keyed.unsupportedReason, .stickyCacheHandoffUnavailable)
            XCTAssertEqual(keyed.maxActiveRows, 4)
            if mode == .on {
                XCTAssertThrowsError(try ContinuousBatchingPolicy.validateStrictStartup(keyed)) { error in
                    XCTAssertEqual((error as? APIError)?.code, "continuous_batching_paged_kv_handoff_unavailable")
                }
            } else {
                XCTAssertNoThrow(try ContinuousBatchingPolicy.validateStrictStartup(keyed))
                XCTAssertTrue(ContinuousBatchingPolicy.serialRouteTelemetryLine(keyed)?.contains("sticky_cache_handoff_unavailable") == true)
            }
            XCTAssertNil(ModelRuntime.keyedMaterializationCapability(
                ordinary, conversationKey: "conv:recordable", supportsMaterialization: true).unsupportedReason)
        }
    }

    func testCachedTurnsFenceNeedsFlagHandoffAndAcceptedTuple() {
        for mode in [ContinuousBatchingMode.canary, .on] {
            func reason(handoff: Bool, flag: Bool, accepted: Bool, cached: Int = 32) -> ContinuousBatchingUnsupportedReason? {
                ModelRuntime.cachedHitFenceReason(
                    mode: mode, cachedPromptTokens: cached, hasRetainedPagedKVHandoff: handoff,
                    cachedTurnsEnabled: flag, cachedTurnsAccepted: accepted)
            }
            XCTAssertNil(reason(handoff: true, flag: true, accepted: true), "flag on + accepted tuple admits in \(mode)")
            XCTAssertEqual(reason(handoff: true, flag: true, accepted: false), .cachedTurnsNotAccepted,
                           "flag on but tuple not accepted stays fenced in \(mode)")
            XCTAssertEqual(reason(handoff: true, flag: false, accepted: true), .stickyCacheHandoffUnavailable,
                           "tuple accepted but flag off stays fenced in \(mode)")
            XCTAssertEqual(reason(handoff: false, flag: true, accepted: true), .stickyCacheHandoffUnavailable,
                           "no usable handoff stays fenced in \(mode)")
            XCTAssertNil(reason(handoff: false, flag: false, accepted: false, cached: 0))
            XCTAssertTrue(ModelRuntime.canaryShouldSerialRouteCachedHitMissingRetainedHandoff(
                mode: mode, cachedPromptTokens: 32, hasRetainedPagedKVHandoff: true, cachedTurnsEnabled: true
            ), "the accepted-tuple grant defaults to absent")
        }
        XCTAssertNil(ModelRuntime.cachedHitFenceReason(
            mode: .off, cachedPromptTokens: 32, hasRetainedPagedKVHandoff: false,
            cachedTurnsEnabled: false, cachedTurnsAccepted: false))

        let notAccepted = ContinuousBatchingCapability(
            mode: .canary, maxActiveRows: 2, queueLimit: 4, descriptor: nil,
            unsupportedReason: .cachedTurnsNotAccepted)
        XCTAssertEqual(
            ContinuousBatchingPolicy.serialRouteTelemetryLine(notAccepted),
            "event=batching_unsupported action=serial_routed reason=cached_turns_not_accepted\n")
        let strict = ContinuousBatchingCapability(
            mode: .on, maxActiveRows: 2, queueLimit: 4, descriptor: nil,
            unsupportedReason: .cachedTurnsNotAccepted)
        XCTAssertThrowsError(try ContinuousBatchingPolicy.validateStrictStartup(strict)) { error in
            XCTAssertEqual((error as? APIError)?.code, "continuous_batching_cached_turns_not_accepted")
        }
    }

    /// SPEC-038 v0.3.44: the self-check's leg (a) result decides cached
    /// turns; a signed grant only stands in before it runs, and a failed leg
    /// (a) overrides a signed grant (the turn re-prefills cold in the batch).
    func testCachedTurnsSelfCheckResultOverridesTheSignedGrant() {
        XCTAssertTrue(ModelRuntime.cachedTurnsAdmitted(selfCheck: true, signedGrant: false, probeKey: false))
        XCTAssertFalse(ModelRuntime.cachedTurnsAdmitted(selfCheck: false, signedGrant: true, probeKey: false))
        XCTAssertTrue(ModelRuntime.cachedTurnsAdmitted(selfCheck: nil, signedGrant: true, probeKey: false))
        XCTAssertFalse(ModelRuntime.cachedTurnsAdmitted(selfCheck: nil, signedGrant: false, probeKey: false))
        // The leg (a) probe's own key resumes before any result exists.
        XCTAssertTrue(ModelRuntime.cachedTurnsAdmitted(selfCheck: nil, signedGrant: false, probeKey: true))
        XCTAssertTrue(ModelRuntime.cachedTurnsAdmitted(selfCheck: false, signedGrant: false, probeKey: true))
    }

    func testCachedTurnsAcceptanceIsPerTupleAndRevisionBound() {
        let tuple = Self.continuousBatchingTuple()
        func accepted(metallib: String, grant: Bool) -> ContinuousBatchingAcceptedTuple {
            ContinuousBatchingAcceptedTuple(
                modelID: tuple.modelID, modelSHA256: tuple.modelSHA256, cacheClass: tuple.cacheClass,
                kvDType: tuple.kvDType, requiresMoE: tuple.requiresMoE, hardwareClass: tuple.hardwareClass,
                metallibSHA256: metallib, kernelIdentifier: tuple.kernelIdentifier, cachedTurnsAccepted: grant)
        }
        let granted = ContinuousBatchingAcceptanceCoverage(acceptedTuples: [accepted(metallib: tuple.metallibSHA256, grant: true)])
        XCTAssertTrue(granted.covers(tuple))
        XCTAssertTrue(granted.coversCachedTurns(tuple))
        let firstTurnOnly = ContinuousBatchingAcceptanceCoverage(acceptedTuples: [accepted(metallib: tuple.metallibSHA256, grant: false)])
        XCTAssertTrue(firstTurnOnly.covers(tuple))
        XCTAssertFalse(firstTurnOnly.coversCachedTurns(tuple))
        let otherRevision = ContinuousBatchingAcceptanceCoverage(acceptedTuples: [
            accepted(metallib: String(repeating: "e", count: 64), grant: true),
            accepted(metallib: tuple.metallibSHA256, grant: false),
        ])
        XCTAssertFalse(otherRevision.coversCachedTurns(tuple), "a grant on another runtime revision does not carry over")
        XCTAssertFalse(ContinuousBatchingAcceptanceCoverage.empty.coversCachedTurns(tuple))
    }

    func testConfigLoaderParsesOptionalCachedTurnsAccepted() throws {
        func yaml(_ extra: String) -> String {
            """
            continuous_batching_accepted_tuples:
              - model_id: mlx-community/Qwen-Test
                model_sha256: \(String(repeating: "a", count: 64))
                cache_class: KVCacheSimple
                kv_dtype: fp16
                requires_moe: false
                hardware_class: apple-silicon-test
                metallib_sha256: \(String(repeating: "b", count: 64))
                kernel_identifier: macprovider_paged_kv_gather_v1
            \(extra)
            """
        }
        func load(_ extra: String) throws -> AppConfig {
            try ConfigLoader.load(cli: CLIOverrides(), environment: [:], fileExists: { _ in true }, readFile: { _ in yaml(extra) })
        }
        XCTAssertEqual(try load("").continuousBatchingAcceptedTuples.first?.cachedTurnsAccepted, false, "absent means false")
        XCTAssertEqual(try load("    cached_turns_accepted: true").continuousBatchingAcceptedTuples.first?.cachedTurnsAccepted, true)
        XCTAssertEqual(try load("    cached_turns_accepted: false").continuousBatchingAcceptedTuples.first?.cachedTurnsAccepted, false)
        for invalid in ["    cached_turns_accepted: \"true\"", "    cached_turns_accepted: yes please", "    cached_turns_accepted: 1"] {
            XCTAssertThrowsError(try load(invalid), invalid)
        }
    }

    func testUsableRetainedHandoffRequiresCheckpointAtCachedLengthOnHybridModels() async throws {
        let allocator = try PagedKVBlockAllocator(blockSizeTokens: 4, maxPhysicalBlocks: 16)
        let handle = try await allocator.allocate(
            conversationKey: "conv", initialCapacityTokens: 40, maxLogicalTokens: 48, initialTokens: 40)
        let retained = try await allocator.retain(handle)
        let checkpoint = RecurrentStateCheckpoint(tokenCount: 36, states: [1: []])
        func lease(
            retained: PagedKVRetainedSequence?, checkpoints: [RecurrentStateCheckpoint], chosen: RecurrentStateCheckpoint?
        ) -> ConversationCacheLease {
            ConversationCacheLease(
                key: "conv", keyHash: "h", incomingTokens: [], modelID: "m", kvBits: nil,
                reusableCache: ConversationCacheLayers([], retainedPagedKVSequence: retained, recurrentCheckpoints: checkpoints),
                cachedPromptTokens: 36, lcp: 36, trimBy: 4, recurrentCheckpoint: chosen)
        }
        let hybridHit = lease(retained: retained, checkpoints: [checkpoint], chosen: checkpoint)
        XCTAssertTrue(ModelRuntime.leaseHasUsableRetainedHandoff(hybridHit, modelHasRecurrentLayers: true))
        XCTAssertEqual(ModelRuntime.retainedRecurrentCheckpoints(for: hybridHit), [checkpoint])
        let noCheckpoint = lease(retained: retained, checkpoints: [], chosen: nil)
        XCTAssertFalse(ModelRuntime.leaseHasUsableRetainedHandoff(noCheckpoint, modelHasRecurrentLayers: true))
        XCTAssertTrue(ModelRuntime.leaseHasUsableRetainedHandoff(noCheckpoint, modelHasRecurrentLayers: false))
        XCTAssertTrue(ModelRuntime.retainedRecurrentCheckpoints(for: noCheckpoint).isEmpty)
        let serialFormat = lease(retained: nil, checkpoints: [checkpoint], chosen: nil)
        XCTAssertFalse(ModelRuntime.leaseHasUsableRetainedHandoff(serialFormat, modelHasRecurrentLayers: true))
        XCTAssertFalse(ModelRuntime.leaseHasUsableRetainedHandoff(serialFormat, modelHasRecurrentLayers: false))
        XCTAssertTrue(ModelRuntime.retainedRecurrentCheckpoints(for: serialFormat).isEmpty)

        let bare = ContinuousBatchRetainedCache(retainedSequence: retained, layers: [])
        XCTAssertFalse(ModelRuntime.retainedCacheIsCommittable(
            bare,
            modelHasRecurrentLayers: true,
            canonicalTokenCount: 36
        ))
        XCTAssertTrue(ModelRuntime.retainedCacheIsCommittable(
            bare,
            modelHasRecurrentLayers: false,
            canonicalTokenCount: 36
        ))
        let withCheckpoint = ContinuousBatchRetainedCache(
            retainedSequence: retained, layers: [], recurrentCheckpoints: [checkpoint])
        XCTAssertTrue(ModelRuntime.retainedCacheIsCommittable(
            withCheckpoint,
            modelHasRecurrentLayers: true,
            canonicalTokenCount: 36
        ))
        XCTAssertFalse(ModelRuntime.retainedCacheIsCommittable(
            withCheckpoint,
            modelHasRecurrentLayers: true,
            canonicalTokenCount: 37
        ))
        XCTAssertEqual(withCheckpoint.withDeliveryID(UUID()).recurrentCheckpoints, [checkpoint])
        try await allocator.discardRetained(retained)
    }

    /// SPEC-038 v0.3.44: on by default (the self-check's leg (a) decides per
    /// Mac); `false` stays the operator kill switch at every layer.
    func testContinuousBatchingCachedTurnsDefaultsOnAndResolvesCLIOverEnvironmentOverYAML() throws {
        XCTAssertTrue(AppConfig.defaults().continuousBatchingCachedTurns)
        let yaml = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batching_cached_turns: false\n" }
        )
        XCTAssertFalse(yaml.continuousBatchingCachedTurns)
        let environment = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: ["MACPROVIDER_CONTINUOUS_BATCHING_CACHED_TURNS": "false"],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batching_cached_turns: true\n" }
        )
        XCTAssertFalse(environment.continuousBatchingCachedTurns)
        let cli = try ConfigLoader.load(
            cli: CLIOverrides(continuousBatchingCachedTurns: true),
            environment: ["MACPROVIDER_CONTINUOUS_BATCHING_CACHED_TURNS": "false"],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batching_cached_turns: false\n" }
        )
        XCTAssertTrue(cli.continuousBatchingCachedTurns)
        XCTAssertThrowsError(try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batching_cached_turns: sometimes\n" }
        ))
    }

    /// SPEC-038 FR-CB9 (v0.3.56): `small_m_route` accepts only
    /// `row_invariant`; absent leaves the route to serve's decision.
    func testSmallMRouteAcceptsOnlyRowInvariant() throws {
        XCTAssertFalse(AppConfig.defaults().smallMRouteRowInvariant)
        let absent = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batching: on\n" }
        )
        XCTAssertFalse(absent.smallMRouteRowInvariant)
        let accepted = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "continuous_batching: on\nsmall_m_route: row_invariant\n" }
        )
        XCTAssertTrue(accepted.smallMRouteRowInvariant)
        XCTAssertEqual(accepted.continuousBatching, .on)
        for rejected in ["stock_order", "serial_only", "true", "1", "\"\"", "[row_invariant]"] {
            XCTAssertThrowsError(try ConfigLoader.load(
                cli: CLIOverrides(),
                environment: [:],
                fileExists: { _ in true },
                readFile: { _ in "small_m_route: \(rejected)\n" }
            ), rejected) { error in
                guard case let .invalidValue(key, _, expected)? = error as? ConfigError else {
                    return XCTFail("\(rejected): \(error)")
                }
                XCTAssertEqual(key, "small_m_route", rejected)
                XCTAssertEqual(expected, "row_invariant", rejected)
            }
        }
    }

    func testContinuousBatchingCachedTurnsCLIFlagAndPreflightLine() throws {
        XCTAssertNil(try ServeCommand.parse([]).continuousBatchingCachedTurns)
        XCTAssertEqual(try ServeCommand.parse(["--continuous-batching-cached-turns"]).continuousBatchingCachedTurns, true)
        XCTAssertEqual(try ServeCommand.parse(["--no-continuous-batching-cached-turns"]).continuousBatchingCachedTurns, false)

        var config = AppConfig.defaults()
        config.continuousBatchingCachedTurns = false
        XCTAssertNil(ServeCommand.continuousBatchingCachedTurnsPreflightLine(config))
        config.continuousBatchingCachedTurns = true
        XCTAssertEqual(
            ServeCommand.continuousBatchingCachedTurnsPreflightLine(config),
            "event=batching_cached_turns action=inert reason=continuous_batching_off\n"
        )
        config.continuousBatching = .canary
        config.maxConcurrencyOverride = 2
        XCTAssertEqual(
            ServeCommand.continuousBatchingCachedTurnsPreflightLine(config),
            "event=batching_cached_turns action=enabled mode=canary\n"
        )
        XCTAssertNoThrow(try ServeCommand.runContinuousBatchingPreflight(config))
    }

    func testCanarySerialRoutesCachedHitWithoutRetainedPagedHandoff() {
        XCTAssertTrue(ModelRuntime.canaryShouldSerialRouteCachedHitMissingRetainedHandoff(
            mode: .canary,
            cachedPromptTokens: 32,
            hasRetainedPagedKVHandoff: false
        ))
        XCTAssertTrue(ModelRuntime.canaryShouldSerialRouteCachedHitMissingRetainedHandoff(
            mode: .on,
            cachedPromptTokens: 32,
            hasRetainedPagedKVHandoff: false
        ))
        XCTAssertFalse(ModelRuntime.canaryShouldSerialRouteCachedHitMissingRetainedHandoff(
            mode: .canary,
            cachedPromptTokens: 0,
            hasRetainedPagedKVHandoff: false
        ))
        XCTAssertTrue(ModelRuntime.canaryShouldSerialRouteCachedHitMissingRetainedHandoff(
            mode: .canary,
            cachedPromptTokens: 32,
            hasRetainedPagedKVHandoff: true
        ))
        XCTAssertTrue(ModelRuntime.canaryShouldSerialRouteCachedHitMissingRetainedHandoff(
            mode: .on,
            cachedPromptTokens: 32,
            hasRetainedPagedKVHandoff: true
        ))
        XCTAssertFalse(ModelRuntime.canaryShouldSerialRouteCachedHitMissingRetainedHandoff(
            mode: .off,
            cachedPromptTokens: 32,
            hasRetainedPagedKVHandoff: false
        ))

        let capability = ContinuousBatchingCapability(
            mode: .canary,
            maxActiveRows: 2,
            queueLimit: 4,
            descriptor: nil,
            unsupportedReason: .stickyCacheHandoffUnavailable
        )
        XCTAssertEqual(
            ContinuousBatchingPolicy.serialRouteTelemetryLine(capability),
            "event=batching_unsupported action=serial_routed reason=sticky_cache_handoff_unavailable\n"
        )

        let strictBlocked = ContinuousBatchingCapability(
            mode: .on,
            maxActiveRows: 2,
            queueLimit: 4,
            descriptor: nil,
            unsupportedReason: .stickyCacheHandoffUnavailable
        )
        XCTAssertNil(ContinuousBatchingPolicy.serialRouteTelemetryLine(strictBlocked))
        XCTAssertThrowsError(try ContinuousBatchingPolicy.validateStrictStartup(strictBlocked)) { error in
            guard let api = error as? APIError else {
                XCTFail("expected APIError")
                return
            }
            XCTAssertEqual(api.code, "continuous_batching_paged_kv_handoff_unavailable")
            XCTAssertEqual(api.status, 400)
        }
    }

    func testPrefillFailureTelemetryIsReasonCodedAndDoesNotEchoErrorText() {
        XCTAssertEqual(
            ContinuousBatchingPolicy.prefillFailureTelemetryLine(
                ContinuousBatchSchedulerError.unsupported("continuous_batching_invalid_cache_layout")
            ),
            "event=batching_prefill_failed action=fail_closed reason=continuous_batching_invalid_cache_layout\n"
        )
        XCTAssertEqual(
            ContinuousBatchingPolicy.prefillFailureReason(PagedKVContiguousCacheBridgeError.blockTableMismatch),
            "paged_kv_block_table_mismatch"
        )
        XCTAssertEqual(
            ContinuousBatchingPolicy.prefillFailureReason(PagedKVContiguousCacheBridgeError.invalidLayerState),
            "paged_kv_invalid_layer_state"
        )
        struct PromptBearingError: Error, LocalizedError {
            var errorDescription: String? { "prompt token dump sk-secret" }
        }
        let line = ContinuousBatchingPolicy.prefillFailureTelemetryLine(PromptBearingError())
        XCTAssertTrue(line.hasPrefix("event=batching_prefill_failed action=fail_closed reason="))
        XCTAssertFalse(line.contains("sk-secret"))
        XCTAssertFalse(line.contains("prompt token dump"))
        let forwardLine = ContinuousBatchingPolicy.forwardFailureTelemetryLine(
            PagedKVContiguousCacheBridgeError.unsupportedDType
        )
        XCTAssertEqual(
            forwardLine,
            "event=batching_forward_failed action=fail_closed reason=paged_kv_unsupported_dtype\n"
        )
        XCTAssertFalse(forwardLine.contains("sk-secret"))
    }

    func testRuntimePolicyAdmitsKeyedFirstTurnWhenSchedulerIsAttached() {
        let canaryCapability = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(Self.pagedKVDescriptor()),
            requestedTuple: Self.continuousBatchingTuple(),
            acceptanceCoverage: .unrestrictedForTests
        )
        XCTAssertNil(canaryCapability.unsupportedReason)
        XCTAssertFalse(canaryCapability.shouldUseSerialPath)
        XCTAssertNil(ContinuousBatchingPolicy.serialRouteTelemetryLine(canaryCapability))

        let strictCapability = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(Self.pagedKVDescriptor()),
            requestedTuple: Self.continuousBatchingTuple(),
            acceptanceCoverage: .unrestrictedForTests
        )
        XCTAssertNil(strictCapability.unsupportedReason)
        XCTAssertFalse(strictCapability.shouldUseSerialPath)
        XCTAssertNoThrow(try ContinuousBatchingPolicy.validateStrictStartup(strictCapability))
    }

    func testContinuousBatchingPolicyReportsKvBitsBeforeLocalCapability() {
        let capability = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: 4,
            draftConfigured: false,
            schedulerBackendAvailable: false,
            pagedKVDecision: .disabled,
            requestedTuple: nil,
            acceptanceCoverage: .unrestrictedForTests
        )
        XCTAssertEqual(capability.queueLimit, 4)
        XCTAssertEqual(capability.unsupportedReason, .kvBitsUnsupported)
    }

    func testContinuousBatchingPolicyReportsDraftMutualExclusion() {
        let capability = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 2,
            queueLimit: 9,
            kvBits: nil,
            draftConfigured: true,
            schedulerBackendAvailable: false,
            pagedKVDecision: .disabled,
            requestedTuple: nil,
            acceptanceCoverage: .unrestrictedForTests
        )
        XCTAssertEqual(capability.queueLimit, 9)
        XCTAssertEqual(capability.unsupportedReason, .draftSpecDecodeMutualExclusion)
    }

    func testDraftEnabledDepthOneStrictOnUsesExistingSerialPath() {
        let capability = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 1,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: true,
            schedulerBackendAvailable: false,
            pagedKVDecision: .disabled,
            requestedTuple: nil,
            acceptanceCoverage: .unrestrictedForTests
        )

        XCTAssertEqual(capability.unsupportedReason, .draftSpecDecodeMutualExclusion)
        XCTAssertTrue(capability.shouldUseSerialPath)
        XCTAssertNoThrow(try ContinuousBatchingPolicy.validateStrictStartup(capability))
    }

    func testContinuousBatchingActivationIsDescriptorMembership() throws {
        let descriptor = PagedKVDescriptor(
            blockSizeTokens: 16,
            maxPhysicalBlocks: 32,
            modelID: "catalog/model",
            modelSHA256: String(repeating: "a", count: 64),
            tokenizerSHA256: String(repeating: "b", count: 64),
            chatTemplateSHA256: String(repeating: "c", count: 64),
            supportedModelFamilies: ["qwen"],
            supportsMoEDispatch: false,
            hardwareClass: "m4-max-64gb",
            metallibSHA256: String(repeating: "d", count: 64),
            kernelIdentifier: "paged-attention-v1",
            parityLabel: "dense-greedy-parity"
        )
        let exact = ContinuousBatchingRequestedTuple(
            modelID: "catalog/model",
            modelSHA256: String(repeating: "a", count: 64),
            tokenizerSHA256: String(repeating: "b", count: 64),
            chatTemplateSHA256: String(repeating: "c", count: 64),
            cacheClass: "KVCacheSimple",
            kvDType: .fp16,
            requiresMoE: false,
            hardwareClass: "m4-max-64gb",
            metallibSHA256: String(repeating: "d", count: 64),
            kernelIdentifier: "paged-attention-v1",
            parityLabel: "dense-greedy-parity",
            poolEpoch: 1
        )
        let supported = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: exact,
            acceptanceCoverage: Self.acceptanceCoverage(for: exact)
        )
        XCTAssertNil(supported.unsupportedReason)
        XCTAssertFalse(supported.shouldUseSerialPath)

        let mismatch = ContinuousBatchingRequestedTuple(
            modelID: exact.modelID,
            modelSHA256: String(repeating: "e", count: 64),
            tokenizerSHA256: exact.tokenizerSHA256,
            chatTemplateSHA256: exact.chatTemplateSHA256,
            cacheClass: exact.cacheClass,
            kvDType: exact.kvDType,
            requiresMoE: exact.requiresMoE,
            hardwareClass: exact.hardwareClass,
            metallibSHA256: exact.metallibSHA256,
            kernelIdentifier: exact.kernelIdentifier,
            parityLabel: exact.parityLabel,
            poolEpoch: exact.poolEpoch
        )
        let rejected = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: mismatch,
            acceptanceCoverage: Self.acceptanceCoverage(for: exact)
        )
        XCTAssertEqual(rejected.unsupportedReason, .tupleNotAdvertised)
        XCTAssertTrue(rejected.shouldUseSerialPath)
    }

    func testStickyCacheEligibleRequestUsesLocalCapabilityGateAfterFRPKV10() {
        let descriptor = PagedKVDescriptor(
            blockSizeTokens: 16,
            maxPhysicalBlocks: 32,
            modelID: "catalog/model",
            modelSHA256: String(repeating: "a", count: 64),
            tokenizerSHA256: String(repeating: "b", count: 64),
            chatTemplateSHA256: String(repeating: "c", count: 64),
            supportedModelFamilies: ["qwen"],
            supportsMoEDispatch: false,
            hardwareClass: "m4-max-64gb",
            metallibSHA256: String(repeating: "d", count: 64),
            kernelIdentifier: "paged-attention-v1",
            parityLabel: "dense-greedy-parity"
        )
        let tuple = ContinuousBatchingRequestedTuple(
            modelID: descriptor.modelID,
            modelSHA256: descriptor.modelSHA256,
            tokenizerSHA256: descriptor.tokenizerSHA256,
            chatTemplateSHA256: descriptor.chatTemplateSHA256,
            cacheClass: "KVCacheSimple",
            kvDType: .fp16,
            requiresMoE: false,
            hardwareClass: "m4-max-64gb",
            metallibSHA256: descriptor.metallibSHA256,
            kernelIdentifier: descriptor.kernelIdentifier,
            parityLabel: descriptor.parityLabel,
            poolEpoch: 1
        )
        let supported = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: tuple,
            acceptanceCoverage: Self.acceptanceCoverage(for: tuple)
        )
        XCTAssertNil(supported.unsupportedReason)
        XCTAssertFalse(supported.shouldUseSerialPath)

        let capability = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: false,
            pagedKVDecision: .disabled,
            requestedTuple: nil,
            acceptanceCoverage: .unrestrictedForTests
        )
        XCTAssertEqual(capability.unsupportedReason, .pagedKVDisabled)
        XCTAssertTrue(capability.shouldUseSerialPath)
    }

    func testUnrepresentableRequestStateSerialRoutesInCanary() {
        let capability = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            requestStateRepresentable: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .disabled,
            requestedTuple: nil,
            acceptanceCoverage: .unrestrictedForTests
        )
        XCTAssertEqual(capability.unsupportedReason, .requestStateUnrepresented)
        XCTAssertTrue(capability.shouldUseSerialPath)
    }

    func testUnrepresentableRequestStateFailsClosedInStrict() {
        // The gate must win even when the backend is available and the tuple
        // would otherwise be admitted: row-local generation state the shared
        // forward cannot represent must never enter a batch.
        let capability = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 4,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            requestStateRepresentable: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .disabled,
            requestedTuple: nil,
            acceptanceCoverage: .unrestrictedForTests
        )
        XCTAssertEqual(capability.unsupportedReason, .requestStateUnrepresented)
        XCTAssertThrowsError(try ContinuousBatchingPolicy.validateStrictStartup(capability)) { error in
            guard let apiError = error as? APIError else {
                return XCTFail("expected APIError, got \(error)")
            }
            XCTAssertEqual(apiError.code, "continuous_batching_request_state_unsupported")
            XCTAssertEqual(apiError.status, 400)
        }
    }

    private func parsedRequest(_ body: [String: Any]) throws -> ChatCompletionRequest {
        var dict = body
        dict["model"] = dict["model"] ?? "catalog/model"
        dict["messages"] = dict["messages"] ?? [["role": "user", "content": "hi"]]
        let data = try JSONSerialization.data(withJSONObject: dict)
        return try ChatCompletionRequest.parse(data: data)
    }

    func testActiveExtendedSamplingControlsPreserveOffCanaryAndStrictRouting() throws {
        for controls: [String: Any] in [
            ["top_k": 20], ["repetition_penalty": 1.05],
            ["top_k": 20, "repetition_penalty": 1.05],
        ] {
            let request = try parsedRequest(controls)
            for mode in [ContinuousBatchingMode.off, .canary, .on] {
                let capability = ContinuousBatchingPolicy.capability(
                    mode: mode, maxBatch: 4, queueLimit: nil, kvBits: nil,
                    draftConfigured: false,
                    requestStateRepresentable: ModelRuntime.requestStateRepresentable(request),
                    schedulerBackendAvailable: true, pagedKVDecision: .disabled,
                    requestedTuple: nil, acceptanceCoverage: .unrestrictedForTests)
                if mode == .on {
                    XCTAssertEqual(capability.unsupportedReason, .requestStateUnrepresented)
                    XCTAssertThrowsError(try ContinuousBatchingPolicy.validateStrictStartup(capability)) { error in
                        XCTAssertEqual((error as? APIError)?.code, "continuous_batching_request_state_unsupported")
                    }
                } else {
                    XCTAssertTrue(capability.shouldUseSerialPath)
                    XCTAssertNoThrow(try ContinuousBatchingPolicy.validateStrictStartup(capability))
                    if mode == .canary {
                        XCTAssertEqual(capability.unsupportedReason, .requestStateUnrepresented)
                    }
                }
            }
        }
    }

    func testRequestStateRepresentableGateOnParsedRequests() throws {
        // SPEC-038 AC-6b: sampled rows batch with the serial path's sampler and a
        // row-local seed, so plain sampling parameters no longer force serial.
        XCTAssertTrue(ModelRuntime.requestStateRepresentable(try parsedRequest([:])))
        XCTAssertTrue(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "top_k": 0, "repetition_penalty": 1
        ])))
        for controls: [String: Any] in [
            ["top_k": 20], ["repetition_penalty": 1.05],
            ["top_k": 20, "repetition_penalty": 1.05],
        ] {
            XCTAssertFalse(ModelRuntime.requestStateRepresentable(try parsedRequest(controls)))
        }

        let greedy: [String: Any] = ["temperature": 0, "top_p": 1.0]
        XCTAssertTrue(ModelRuntime.requestStateRepresentable(try parsedRequest(greedy)))
        XCTAssertTrue(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "temperature": 0.7, "top_p": 0.9
        ])))
        // Native runtime admission rejects non-default buyer penalties before a
        // row reaches this representability gate.
        XCTAssertTrue(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "temperature": 0.7, "presence_penalty": 0.5, "frequency_penalty": 0.5
        ])))

        // SPEC-038 AC-6c: structured output and tools constrain no logit; the
        // batched row reuses the serial prompt rendering and finalize.
        let jsonSchema: [String: Any] = ["type": "json_schema",
                                         "json_schema": ["name": "s",
                                                         "schema": ["type": "object",
                                                                    "additionalProperties": false]]]
        let tools: [[String: Any]] = [["type": "function",
                                       "function": ["name": "f", "parameters": ["type": "object"]]]]
        XCTAssertTrue(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "temperature": 0, "top_p": 1.0, "response_format": jsonSchema
        ])))
        XCTAssertTrue(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "temperature": 0.7, "response_format": ["type": "json_object"]
        ])))
        // Tools present WITHOUT tool_choice, and with a serial or parallel tool turn.
        XCTAssertTrue(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "temperature": 0, "top_p": 1.0, "tools": tools
        ])))
        XCTAssertTrue(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "temperature": 0, "tools": tools, "parallel_tool_calls": true
        ])))
        // Harmony (gpt-oss) with tools or structured output stays serial: the
        // batched stream has no Harmony channel parser. Plain Harmony is unchanged.
        let harmony = "mlx-community/gpt-oss-20b-MXFP4-Q8"
        XCTAssertFalse(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "model": harmony, "temperature": 0, "tools": tools
        ])))
        XCTAssertFalse(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "model": harmony, "temperature": 0, "response_format": jsonSchema
        ])))
        // SPEC-019 v0.3.0 §1a: non-strict json_schema skips validation but is
        // still structured output, so Harmony keeps it serial (#1570).
        XCTAssertFalse(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "model": harmony, "temperature": 0, "response_format": [
                "type": "json_schema",
                "json_schema": ["name": "loose", "strict": false, "schema": ["type": "object"]],
            ] as [String: Any],
        ])))
        XCTAssertTrue(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "model": harmony, "temperature": 0
        ])))
        XCTAssertFalse(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "model": harmony, "temperature": 0, "stop": ["STOP"]
        ])))
        XCTAssertTrue(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "model": "catalog/plain-model", "temperature": 0, "stop": ["STOP"]
        ])))
        // logit_bias / logprobs stay gated even alongside tools or structured output.
        XCTAssertFalse(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "temperature": 0, "tools": tools, "logit_bias": ["123": -100]
        ])))
        XCTAssertFalse(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "temperature": 0, "response_format": jsonSchema, "logprobs": true
        ])))

        // Explicit JSON null tool_choice, no tools → representable (must NOT false-positive).
        var explicitNullToolChoice = greedy
        explicitNullToolChoice["tool_choice"] = NSNull()
        XCTAssertTrue(ModelRuntime.requestStateRepresentable(try parsedRequest(explicitNullToolChoice)))

        // logit_bias → not representable; logprobs:false → representable.
        XCTAssertFalse(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "temperature": 0,
            "top_p": 1.0,
            "logit_bias": ["123": -100]
        ])))
        var logprobsFalse = greedy
        logprobsFalse["logprobs"] = false
        XCTAssertTrue(ModelRuntime.requestStateRepresentable(try parsedRequest(logprobsFalse)))
        XCTAssertFalse(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "temperature": 0,
            "top_p": 1.0,
            "logprobs": true
        ])))
        // top_logprobs (response metadata) is rejected too so the gate is provably complete.
        XCTAssertFalse(ModelRuntime.requestStateRepresentable(try parsedRequest([
            "temperature": 0,
            "top_p": 1.0,
            "logprobs": true, "top_logprobs": 5
        ])))
    }

    func testRepresentableRequestStateDoesNotTripTheGate() {
        // Default representable=true path must be unaffected by the new gate.
        let capability = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            requestStateRepresentable: true,
            schedulerBackendAvailable: false,
            pagedKVDecision: .disabled,
            requestedTuple: nil,
            acceptanceCoverage: .unrestrictedForTests
        )
        XCTAssertNotEqual(capability.unsupportedReason, .requestStateUnrepresented)
    }

    func testStableRequestIDGateOnlyTripsWhenSchedulerWouldOtherwiseAttach() {
        let descriptor = Self.pagedKVDescriptor()
        let tuple = Self.continuousBatchingTuple()
        let canary = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            requestHasStableRequestID: false,
            schedulerBackendAvailable: true,
            durableReplayAuthorityAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: tuple,
            acceptanceCoverage: Self.acceptanceCoverage(for: tuple)
        )
        XCTAssertEqual(canary.unsupportedReason, .stableRequestIDUnavailable)
        XCTAssertTrue(canary.shouldUseSerialPath)
        XCTAssertEqual(
            ContinuousBatchingPolicy.serialRouteTelemetryLine(canary),
            "event=batching_unsupported action=serial_routed reason=stable_request_id_unavailable\n"
        )

        let strict = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            requestHasStableRequestID: false,
            schedulerBackendAvailable: true,
            durableReplayAuthorityAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: tuple,
            acceptanceCoverage: Self.acceptanceCoverage(for: tuple)
        )
        XCTAssertEqual(strict.unsupportedReason, .stableRequestIDUnavailable)
        XCTAssertThrowsError(try ContinuousBatchingPolicy.validateStrictStartup(strict)) { error in
            guard let apiError = error as? APIError else {
                return XCTFail("expected APIError, got \(error)")
            }
            XCTAssertEqual(apiError.status, 400)
            XCTAssertEqual(apiError.code, "continuous_batching_request_id_unavailable")
        }

        let missingLocalCapability = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            requestHasStableRequestID: false,
            schedulerBackendAvailable: false,
            pagedKVDecision: .disabled,
            requestedTuple: nil,
            acceptanceCoverage: .unrestrictedForTests
        )
        XCTAssertEqual(missingLocalCapability.unsupportedReason, .pagedKVDisabled)
    }

    func testMoETupleRemainsUnsupportedWhenPromotionEvidenceIsExplicitlyFalse() {
        let descriptor = PagedKVDescriptor(
            blockSizeTokens: 16,
            maxPhysicalBlocks: 32,
            modelID: "catalog/moe-model",
            modelSHA256: String(repeating: "a", count: 64),
            tokenizerSHA256: String(repeating: "b", count: 64),
            chatTemplateSHA256: String(repeating: "c", count: 64),
            supportedModelFamilies: ["qwen3_moe"],
            supportsMoEDispatch: true,
            hardwareClass: "m4-max-128gb",
            metallibSHA256: String(repeating: "d", count: 64),
            kernelIdentifier: "paged-attention-v1",
            parityLabel: "moe-greedy-parity"
        )
        let tuple = ContinuousBatchingRequestedTuple(
            modelID: descriptor.modelID,
            modelSHA256: descriptor.modelSHA256,
            tokenizerSHA256: descriptor.tokenizerSHA256,
            chatTemplateSHA256: descriptor.chatTemplateSHA256,
            cacheClass: "KVCacheSimple",
            kvDType: .fp16,
            requiresMoE: true,
            hardwareClass: "m4-max-128gb",
            metallibSHA256: String(repeating: "d", count: 64),
            kernelIdentifier: "paged-attention-v1",
            parityLabel: "moe-greedy-parity",
            poolEpoch: 1
        )

        let canary = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: tuple,
            acceptanceCoverage: Self.acceptanceCoverage(for: tuple),
            moePromotionEvidenceAvailable: false
        )
        XCTAssertEqual(canary.unsupportedReason, .moePromotionEvidenceUnavailable)
        XCTAssertTrue(canary.shouldUseSerialPath)
        XCTAssertEqual(
            ContinuousBatchingPolicy.serialRouteTelemetryLine(canary),
            "event=batching_unsupported action=serial_routed reason=moe_promotion_evidence_unavailable\n"
        )

        let strict = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: tuple,
            acceptanceCoverage: Self.acceptanceCoverage(for: tuple),
            moePromotionEvidenceAvailable: false
        )
        XCTAssertEqual(strict.unsupportedReason, .moePromotionEvidenceUnavailable)
        XCTAssertFalse(strict.shouldUseSerialPath)
        XCTAssertThrowsError(try ContinuousBatchingPolicy.validateStrictStartup(strict)) { error in
            guard let apiError = error as? APIError else {
                return XCTFail("expected APIError, got \(error)")
            }
            XCTAssertEqual(apiError.status, 400)
            XCTAssertEqual(apiError.code, "continuous_batching_moe_promotion_evidence_unavailable")
        }
    }

    func testProductionMoEPromotionEvidenceOpensDescriptorAdmittedTuple() {
        XCTAssertTrue(ContinuousBatchingPolicy.productionMoEPromotionEvidenceAvailable)
        let descriptor = PagedKVDescriptor(
            blockSizeTokens: 16,
            maxPhysicalBlocks: 32,
            modelID: "catalog/moe-model",
            modelSHA256: String(repeating: "a", count: 64),
            tokenizerSHA256: String(repeating: "b", count: 64),
            chatTemplateSHA256: String(repeating: "c", count: 64),
            supportedModelFamilies: ["qwen3_moe"],
            supportsMoEDispatch: true,
            hardwareClass: "m4-max-128gb",
            metallibSHA256: String(repeating: "d", count: 64),
            kernelIdentifier: "paged-attention-v1",
            parityLabel: "moe-greedy-parity"
        )
        let tuple = ContinuousBatchingRequestedTuple(
            modelID: descriptor.modelID,
            modelSHA256: descriptor.modelSHA256,
            tokenizerSHA256: descriptor.tokenizerSHA256,
            chatTemplateSHA256: descriptor.chatTemplateSHA256,
            cacheClass: "KVCacheSimple",
            kvDType: .fp16,
            requiresMoE: true,
            hardwareClass: "m4-max-128gb",
            metallibSHA256: String(repeating: "d", count: 64),
            kernelIdentifier: "paged-attention-v1",
            parityLabel: "moe-greedy-parity",
            poolEpoch: 1
        )

        let canary = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: tuple,
            acceptanceCoverage: Self.acceptanceCoverage(for: tuple)
        )
        XCTAssertNil(canary.unsupportedReason)
        XCTAssertFalse(canary.shouldUseSerialPath)

        let strict = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: tuple,
            acceptanceCoverage: Self.acceptanceCoverage(for: tuple)
        )
        XCTAssertNil(strict.unsupportedReason)
        XCTAssertNoThrow(try ContinuousBatchingPolicy.validateStrictStartup(strict))
    }

    func testDescriptorMembershipAloneDoesNotPromoteMoETuple() {
        let descriptor = PagedKVDescriptor(
            blockSizeTokens: 16,
            maxPhysicalBlocks: 32,
            modelID: "catalog/moe-model",
            modelSHA256: String(repeating: "a", count: 64),
            tokenizerSHA256: String(repeating: "b", count: 64),
            chatTemplateSHA256: String(repeating: "c", count: 64),
            supportedModelFamilies: ["qwen3_moe"],
            supportsMoEDispatch: true,
            hardwareClass: "m4-max-128gb",
            metallibSHA256: String(repeating: "d", count: 64),
            kernelIdentifier: "paged-attention-v1",
            parityLabel: "moe-greedy-parity"
        )
        let tuple = ContinuousBatchingRequestedTuple(
            modelID: descriptor.modelID,
            modelSHA256: String(repeating: "f", count: 64),
            tokenizerSHA256: descriptor.tokenizerSHA256,
            chatTemplateSHA256: descriptor.chatTemplateSHA256,
            cacheClass: "KVCacheSimple",
            kvDType: .fp16,
            requiresMoE: true,
            hardwareClass: "m4-max-128gb",
            metallibSHA256: String(repeating: "d", count: 64),
            kernelIdentifier: "paged-attention-v1",
            parityLabel: "moe-greedy-parity",
            poolEpoch: 1
        )

        let canary = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: tuple,
            acceptanceCoverage: Self.acceptanceCoverage(for: tuple)
        )
        XCTAssertEqual(canary.unsupportedReason, .tupleNotAdvertised)
        XCTAssertTrue(canary.shouldUseSerialPath)
    }

    func testStrictOnRejectsStickyRequestWhenPagedKVUnavailable() {
        let capability = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: false,
            pagedKVDecision: .disabled,
            requestedTuple: nil,
            acceptanceCoverage: .unrestrictedForTests
        )
        XCTAssertEqual(capability.unsupportedReason, .pagedKVDisabled)
        XCTAssertFalse(capability.shouldUseSerialPath)
        XCTAssertThrowsError(try ContinuousBatchingPolicy.validateStrictStartup(capability)) { error in
            guard let apiError = error as? APIError else {
                return XCTFail("expected APIError, got \(error)")
            }
            XCTAssertEqual(apiError.status, 503)
            XCTAssertEqual(apiError.code, "continuous_batching_local_capability_unavailable")
        }
        XCTAssertNil(ContinuousBatchingPolicy.serialRouteTelemetryLine(capability))
    }

    func testStrictOnNeverSilentlySerialRoutesMissingLocalCapability() {
        let capability = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: false,
            pagedKVDecision: .disabled,
            requestedTuple: nil,
            acceptanceCoverage: .unrestrictedForTests
        )
        XCTAssertEqual(capability.unsupportedReason, .pagedKVDisabled)
        XCTAssertFalse(capability.shouldUseSerialPath)
        XCTAssertThrowsError(try ContinuousBatchingPolicy.validateStrictStartup(capability))
    }

    // MARK: - FR-CB10 per-tuple acceptance coverage

    func testCoveredTupleWithEveryOtherGateGreenIsSupported() {
        let descriptor = Self.pagedKVDescriptor()
        let tuple = Self.continuousBatchingTuple()
        let capability = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: tuple,
            acceptanceCoverage: Self.acceptanceCoverage(for: tuple)
        )
        XCTAssertNil(capability.unsupportedReason)
        XCTAssertFalse(capability.shouldUseSerialPath)
        XCTAssertNoThrow(try ContinuousBatchingPolicy.validateStrictStartup(capability))
    }

    func testDescriptorAdmittedTupleWithoutAcceptanceCoverageIsUnsupported() {
        let descriptor = Self.pagedKVDescriptor()
        let tuple = Self.continuousBatchingTuple()
        let capability = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: tuple,
            acceptanceCoverage: .empty
        )
        XCTAssertEqual(capability.unsupportedReason, .tupleAcceptanceCoverageUnavailable)
    }

    // A coverage entry that differs in exactly one evidence field must not
    // cover the request: acceptance evidence is tuple-bound, not approximate.
    func testAcceptanceCoverageRequiresEveryEvidenceFieldToMatch() {
        let descriptor = Self.pagedKVDescriptor()
        let tuple = Self.continuousBatchingTuple()
        let mutations: [(String, ContinuousBatchingAcceptedTuple)] = [
            ("model_id", ContinuousBatchingAcceptedTuple(
                modelID: "mlx-community/Other-Test",
                modelSHA256: tuple.modelSHA256,
                cacheClass: tuple.cacheClass,
                kvDType: tuple.kvDType,
                requiresMoE: tuple.requiresMoE,
                hardwareClass: tuple.hardwareClass,
                metallibSHA256: tuple.metallibSHA256,
                kernelIdentifier: tuple.kernelIdentifier
            )),
            ("model_sha256", ContinuousBatchingAcceptedTuple(
                modelID: tuple.modelID,
                modelSHA256: String(repeating: "e", count: 64),
                cacheClass: tuple.cacheClass,
                kvDType: tuple.kvDType,
                requiresMoE: tuple.requiresMoE,
                hardwareClass: tuple.hardwareClass,
                metallibSHA256: tuple.metallibSHA256,
                kernelIdentifier: tuple.kernelIdentifier
            )),
            ("cache_class", ContinuousBatchingAcceptedTuple(
                modelID: tuple.modelID,
                modelSHA256: tuple.modelSHA256,
                cacheClass: "KVCacheQuantized",
                kvDType: tuple.kvDType,
                requiresMoE: tuple.requiresMoE,
                hardwareClass: tuple.hardwareClass,
                metallibSHA256: tuple.metallibSHA256,
                kernelIdentifier: tuple.kernelIdentifier
            )),
            ("kv_dtype", ContinuousBatchingAcceptedTuple(
                modelID: tuple.modelID,
                modelSHA256: tuple.modelSHA256,
                cacheClass: tuple.cacheClass,
                kvDType: .bf16,
                requiresMoE: tuple.requiresMoE,
                hardwareClass: tuple.hardwareClass,
                metallibSHA256: tuple.metallibSHA256,
                kernelIdentifier: tuple.kernelIdentifier
            )),
            ("requires_moe", ContinuousBatchingAcceptedTuple(
                modelID: tuple.modelID,
                modelSHA256: tuple.modelSHA256,
                cacheClass: tuple.cacheClass,
                kvDType: tuple.kvDType,
                requiresMoE: !tuple.requiresMoE,
                hardwareClass: tuple.hardwareClass,
                metallibSHA256: tuple.metallibSHA256,
                kernelIdentifier: tuple.kernelIdentifier
            )),
            ("hardware_class", ContinuousBatchingAcceptedTuple(
                modelID: tuple.modelID,
                modelSHA256: tuple.modelSHA256,
                cacheClass: tuple.cacheClass,
                kvDType: tuple.kvDType,
                requiresMoE: tuple.requiresMoE,
                hardwareClass: "apple-silicon-other",
                metallibSHA256: tuple.metallibSHA256,
                kernelIdentifier: tuple.kernelIdentifier
            )),
            ("metallib_sha256", ContinuousBatchingAcceptedTuple(
                modelID: tuple.modelID,
                modelSHA256: tuple.modelSHA256,
                cacheClass: tuple.cacheClass,
                kvDType: tuple.kvDType,
                requiresMoE: tuple.requiresMoE,
                hardwareClass: tuple.hardwareClass,
                metallibSHA256: String(repeating: "c", count: 64),
                kernelIdentifier: tuple.kernelIdentifier
            )),
            ("kernel_identifier", ContinuousBatchingAcceptedTuple(
                modelID: tuple.modelID,
                modelSHA256: tuple.modelSHA256,
                cacheClass: tuple.cacheClass,
                kvDType: tuple.kvDType,
                requiresMoE: tuple.requiresMoE,
                hardwareClass: tuple.hardwareClass,
                metallibSHA256: tuple.metallibSHA256,
                kernelIdentifier: "macprovider_paged_kv_gather_v2"
            ))
        ]
        for (field, accepted) in mutations {
            let capability = ContinuousBatchingPolicy.capability(
                mode: .on,
                maxBatch: 2,
                queueLimit: nil,
                kvBits: nil,
                draftConfigured: false,
                schedulerBackendAvailable: true,
                pagedKVDecision: .attached(descriptor),
                requestedTuple: tuple,
                acceptanceCoverage: ContinuousBatchingAcceptanceCoverage(acceptedTuples: [accepted])
            )
            XCTAssertEqual(
                capability.unsupportedReason,
                .tupleAcceptanceCoverageUnavailable,
                "coverage differing in \(field) must not cover the requested tuple"
            )
        }
    }

    func testCanarySerialRoutesUncoveredTuple() {
        let capability = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(Self.pagedKVDescriptor()),
            requestedTuple: Self.continuousBatchingTuple(),
            acceptanceCoverage: .empty
        )
        XCTAssertEqual(capability.unsupportedReason, .tupleAcceptanceCoverageUnavailable)
        XCTAssertTrue(capability.shouldUseSerialPath)
        XCTAssertEqual(
            ContinuousBatchingPolicy.serialRouteTelemetryLine(capability),
            "event=batching_unsupported action=serial_routed reason=tuple_acceptance_coverage_unavailable\n"
        )
    }

    /// SPEC-038 v0.3.15: production coverage is default-on; only a signed
    /// revocation of the model on this runtime revision serial-routes.
    func testDefaultOnCoverageBatchesUnlessRevoked() {
        let tuple = Self.continuousBatchingTuple()
        func capability(_ coverage: ContinuousBatchingAcceptanceCoverage) -> ContinuousBatchingCapability {
            ContinuousBatchingPolicy.capability(
                mode: .canary,
                maxBatch: 4,
                queueLimit: nil,
                kvBits: nil,
                draftConfigured: false,
                schedulerBackendAvailable: true,
                pagedKVDecision: .attached(Self.pagedKVDescriptor()),
                requestedTuple: tuple,
                acceptanceCoverage: coverage
            )
        }
        let open = capability(.defaultOn(revocations: []))
        XCTAssertNil(open.unsupportedReason)
        XCTAssertFalse(open.shouldUseSerialPath)
        let revoked = capability(.defaultOn(revocations: [
            ContinuousBatchingRevocation(
                modelKey: tuple.modelID,
                modelSHA256: tuple.modelSHA256,
                metallibSHA256: tuple.metallibSHA256,
                kernelIdentifier: tuple.kernelIdentifier
            ),
        ]))
        XCTAssertEqual(revoked.unsupportedReason, .tupleAcceptanceCoverageUnavailable)
        XCTAssertTrue(revoked.shouldUseSerialPath)
    }

    /// A withheld row count matches the running build, not the catalog key.
    /// A stale revocation of another Metal library must not force one row.
    func testRevocationWithholdsOnlyTheRunningBuild() {
        let sha = String(repeating: "a", count: 64)
        let metallib = String(repeating: "b", count: 64)
        let other = String(repeating: "c", count: 64)
        let selection = ContinuousBatchingPolicySelection(
            releaseID: "r",
            policyVersion: "v",
            generatedAt: .distantPast,
            expiresAt: .distantFuture,
            candidateCatalogSHA256: "",
            signerKeyID: "k",
            source: "test",
            entries: [],
            revocations: [
                ContinuousBatchingRevocation(
                    modelKey: "thinkingmachines/inkling-2-mini",
                    modelSHA256: sha,
                    metallibSHA256: metallib,
                    kernelIdentifier: PagedKVGatherKernel.registeredKernelName
                ),
            ]
        )
        XCTAssertTrue(selection.revokesRunningBuild(
            modelSHA256: sha, modelFamily: "inkling2", metallibSHA256: metallib
        ))
        XCTAssertFalse(selection.revokesRunningBuild(
            modelSHA256: sha, modelFamily: "inkling2", metallibSHA256: other
        ))
        XCTAssertFalse(selection.revokesRunningBuild(
            modelSHA256: nil, modelFamily: "inkling2", metallibSHA256: metallib
        ))
        XCTAssertFalse(selection.revokesRunningBuild(
            modelSHA256: sha, modelFamily: "deepseek_v4", metallibSHA256: metallib
        ))
    }

    func testStrictOnFailsClosedOnUncoveredTuple() {
        let capability = ContinuousBatchingPolicy.capability(
            mode: .on,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(Self.pagedKVDescriptor()),
            requestedTuple: Self.continuousBatchingTuple(),
            acceptanceCoverage: .empty
        )
        XCTAssertEqual(capability.unsupportedReason, .tupleAcceptanceCoverageUnavailable)
        XCTAssertFalse(capability.shouldUseSerialPath)
        XCTAssertThrowsError(try ContinuousBatchingPolicy.validateStrictStartup(capability)) { error in
            guard let apiError = error as? APIError else {
                return XCTFail("expected APIError, got \(error)")
            }
            XCTAssertEqual(apiError.status, 400)
            XCTAssertEqual(apiError.code, "continuous_batching_tuple_acceptance_coverage_unavailable")
            XCTAssertFalse(apiError.inferenceRan)
        }
    }

    // Gate ordering: the descriptor gate is evaluated first, so a tuple that is
    // both unadvertised and uncovered reports the descriptor reason.
    func testDescriptorGateIsReportedBeforeAcceptanceCoverage() {
        let descriptor = Self.pagedKVDescriptor()
        let base = Self.continuousBatchingTuple()
        let unadvertised = ContinuousBatchingRequestedTuple(
            modelID: base.modelID,
            modelSHA256: String(repeating: "e", count: 64),
            tokenizerSHA256: base.tokenizerSHA256,
            chatTemplateSHA256: base.chatTemplateSHA256,
            cacheClass: base.cacheClass,
            kvDType: base.kvDType,
            requiresMoE: base.requiresMoE,
            hardwareClass: base.hardwareClass,
            metallibSHA256: base.metallibSHA256,
            kernelIdentifier: base.kernelIdentifier,
            parityLabel: base.parityLabel,
            poolEpoch: base.poolEpoch
        )
        let capability = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: unadvertised,
            acceptanceCoverage: .empty
        )
        XCTAssertEqual(capability.unsupportedReason, .tupleNotAdvertised)
    }

    // The two gates are independent: FR-CB10 coverage does not substitute for
    // the AC-23 MoE promotion decision.
    func testCoveredMoETupleStillNeedsMoEPromotionEvidence() {
        let descriptor = PagedKVDescriptor(
            blockSizeTokens: 16,
            maxPhysicalBlocks: 32,
            modelID: "catalog/moe-model",
            modelSHA256: String(repeating: "a", count: 64),
            tokenizerSHA256: String(repeating: "b", count: 64),
            chatTemplateSHA256: String(repeating: "c", count: 64),
            supportedModelFamilies: ["qwen3_moe"],
            supportsMoEDispatch: true,
            hardwareClass: "m4-max-128gb",
            metallibSHA256: String(repeating: "d", count: 64),
            kernelIdentifier: "paged-attention-v1",
            parityLabel: "moe-greedy-parity"
        )
        let tuple = ContinuousBatchingRequestedTuple(
            modelID: descriptor.modelID,
            modelSHA256: descriptor.modelSHA256,
            tokenizerSHA256: descriptor.tokenizerSHA256,
            chatTemplateSHA256: descriptor.chatTemplateSHA256,
            cacheClass: "KVCacheSimple",
            kvDType: .fp16,
            requiresMoE: true,
            hardwareClass: "m4-max-128gb",
            metallibSHA256: String(repeating: "d", count: 64),
            kernelIdentifier: "paged-attention-v1",
            parityLabel: "moe-greedy-parity",
            poolEpoch: 1
        )
        let capability = ContinuousBatchingPolicy.capability(
            mode: .canary,
            maxBatch: 2,
            queueLimit: nil,
            kvBits: nil,
            draftConfigured: false,
            schedulerBackendAvailable: true,
            pagedKVDecision: .attached(descriptor),
            requestedTuple: tuple,
            acceptanceCoverage: Self.acceptanceCoverage(for: tuple),
            moePromotionEvidenceAvailable: false
        )
        XCTAssertEqual(capability.unsupportedReason, .moePromotionEvidenceUnavailable)
    }

    // MARK: - FR-CB10 configuration parsing

    func testConfigLoaderReadsAcceptedTuplesFromYAML() throws {
        let yaml = """
        continuous_batching_accepted_tuples:
          - model_id: mlx-community/Qwen-Test
            model_sha256: \(String(repeating: "a", count: 64))
            cache_class: KVCacheSimple
            kv_dtype: fp16
            requires_moe: false
            hardware_class: apple-silicon-test
            metallib_sha256: \(String(repeating: "b", count: 64))
            kernel_identifier: macprovider_paged_kv_gather_v1
        """
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in yaml })
        XCTAssertEqual(config.continuousBatchingAcceptedTuples, [
            ContinuousBatchingAcceptedTuple(
                modelID: "mlx-community/Qwen-Test",
                modelSHA256: String(repeating: "a", count: 64),
                cacheClass: "KVCacheSimple",
                kvDType: .fp16,
                requiresMoE: false,
                hardwareClass: "apple-silicon-test",
                metallibSHA256: String(repeating: "b", count: 64),
                kernelIdentifier: "macprovider_paged_kv_gather_v1"
            )
        ])
    }

    func testConfigLoaderRejectsMalformedAcceptedTupleEntry() throws {
        let yaml = """
        continuous_batching_accepted_tuples:
          - model_id: mlx-community/Qwen-Test
            model_sha256: \(String(repeating: "a", count: 64))
            cache_class: KVCacheSimple
            kv_dtype: int4
            requires_moe: false
            hardware_class: apple-silicon-test
            metallib_sha256: \(String(repeating: "b", count: 64))
            kernel_identifier: macprovider_paged_kv_gather_v1
        """
        XCTAssertThrowsError(try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in yaml }))

        let missingField = """
        continuous_batching_accepted_tuples:
          - model_id: mlx-community/Qwen-Test
            model_sha256: \(String(repeating: "a", count: 64))
            cache_class: KVCacheSimple
            kv_dtype: fp16
            requires_moe: false
        """
        XCTAssertThrowsError(try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in missingField }))
    }

    /// A declaration that parses but can never match the exact coverage
    /// comparison is a silent false negative: the operator believes the tuple
    /// is qualified and the provider serial-routes anyway. These shapes must
    /// fail at load, not at first request.
    func testConfigLoaderRejectsNonCanonicalAcceptedTupleSHA() throws {
        func yaml(sha: String) -> String {
            """
            continuous_batching_accepted_tuples:
              - model_id: mlx-community/Qwen-Test
                model_sha256: \(sha)
                cache_class: KVCacheSimple
                kv_dtype: fp16
                requires_moe: false
                hardware_class: apple-silicon-test
                metallib_sha256: \(String(repeating: "b", count: 64))
                kernel_identifier: macprovider_paged_kv_gather_v1
            """
        }
        for sha in [
            String(repeating: "A", count: 64),
            String(repeating: "a", count: 63),
            String(repeating: "a", count: 65),
            String(repeating: "z", count: 64),
            // Unicode confusables: `Character.isHexDigit` is true for these and
            // they are not uppercase, so a Character-level test would admit a
            // digest that can never equal the ASCII runtime hash.
            String(repeating: "\u{FF41}", count: 64),
            String(repeating: "\u{FF11}", count: 64)
        ] {
            XCTAssertThrowsError(try ConfigLoader.load(
                cli: CLIOverrides(),
                environment: [:],
                fileExists: { _ in true },
                readFile: { _ in yaml(sha: sha) }), "expected rejection for sha \(sha.prefix(4))…\(sha.count)")
        }
    }

    func testConfigLoaderRejectsPaddedAcceptedTupleIdentityFields() throws {
        let yaml = """
        continuous_batching_accepted_tuples:
          - model_id: mlx-community/Qwen-Test
            model_sha256: \(String(repeating: "a", count: 64))
            cache_class: KVCacheSimple
            kv_dtype: fp16
            requires_moe: false
            hardware_class: "apple-silicon-test "
            metallib_sha256: \(String(repeating: "b", count: 64))
            kernel_identifier: macprovider_paged_kv_gather_v1
        """
        XCTAssertThrowsError(try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in yaml }))
    }

    /// Acceptance evidence is bound to the runtime revision it was measured
    /// on; an entry that omits it must not load as if it covered every build.
    func testConfigLoaderRequiresAcceptedTupleRuntimeRevision() throws {
        let base = """
        continuous_batching_accepted_tuples:
          - model_id: mlx-community/Qwen-Test
            model_sha256: \(String(repeating: "a", count: 64))
            cache_class: KVCacheSimple
            kv_dtype: fp16
            requires_moe: false
            hardware_class: apple-silicon-test
        """
        for yaml in [
            base + "\n    kernel_identifier: macprovider_paged_kv_gather_v1\n",
            base + "\n    metallib_sha256: \(String(repeating: "b", count: 64))\n",
            base + "\n    metallib_sha256: \(String(repeating: "B", count: 64))\n    kernel_identifier: macprovider_paged_kv_gather_v1\n"
        ] {
            XCTAssertThrowsError(try ConfigLoader.load(
                cli: CLIOverrides(),
                environment: [:],
                fileExists: { _ in true },
                readFile: { _ in yaml }))
        }
    }

    func testConfigLoaderDefaultsAcceptedTuplesToEmpty() throws {
        let config = try ConfigLoader.load(
            cli: CLIOverrides(),
            environment: [:],
            fileExists: { _ in true },
            readFile: { _ in "port: 8080" })
        XCTAssertTrue(config.continuousBatchingAcceptedTuples.isEmpty)
    }

    // MARK: - Runtime threading

    func testRuntimeReceivesKvBitsOverride() async throws {
        let runtime = ModelRuntime(
            modelID: "test-model",
            kvBitsOverride: 4,
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected }
        )
        let observed = await runtime.kvBitsOverrideForTest()
        XCTAssertEqual(observed, 4)
    }

    func testRuntimeDefaultKvBitsIsNil() async throws {
        let runtime = ModelRuntime(
            modelID: "test-model",
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected }
        )
        let observed = await runtime.kvBitsOverrideForTest()
        XCTAssertNil(observed)
    }

    func testRuntimeKeepsPagedKVInertWhenGatesAreClosed() async throws {
        let runtime = ModelRuntime(
            modelID: "mlx-community/Llama-3.2-3B-Instruct-4bit",
            modelHash: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            pagedKVConfig: PagedKVConfig(enabled: true),
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected }
        )
        let decision = await runtime.pagedKVDecisionForTest()
        XCTAssertEqual(decision, .fallback(.cacheClass))
    }

    func testRuntimeStrictPagedKVRejectsBeforeCompletionRuns() async throws {
        let runtime = ModelRuntime(
            modelID: "fixture-model",
            modelHash: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            pagedKVConfig: PagedKVConfig(enabled: true, fallbackPolicy: .strict),
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected },
            testCompletion: { _, _ in
                XCTFail("strict paged KV rejection must happen before inference")
                return CompletionResult(content: "unexpected", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
            }
        )
        let request = try Self.request(model: "fixture-model")
        do {
            _ = try await runtime.complete(request)
            XCTFail("expected paged KV strict preflight rejection")
        } catch let error as APIError {
            XCTAssertEqual(error.status, 503)
            XCTAssertEqual(error.code, "internal_error")
            XCTAssertFalse(error.message.localizedCaseInsensitiveContains("paged"))
            XCTAssertFalse(error.message.localizedCaseInsensitiveContains("kv"))
        }
    }

    func testRuntimeRejectsNonDefaultPresencePenaltyBeforeCompletionRuns() async throws {
        let runtime = ModelRuntime(
            modelID: "fixture-model",
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected },
            testCompletion: { _, _ in
                XCTFail("unsupported penalty rejection must happen before inference")
                return CompletionResult(content: "unexpected", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
            }
        )
        let request = try Self.request(model: "fixture-model", extra: ["presence_penalty": 0.25])

        do {
            _ = try await runtime.complete(request)
            XCTFail("expected unsupported sampling penalty rejection")
        } catch let error as APIError {
            XCTAssertEqual(error.status, 400)
            XCTAssertEqual(error.code, "unsupported_sampling_penalty")
            XCTAssertEqual(error.param, "presence_penalty")
            XCTAssertFalse(error.inferenceRan)
            XCTAssertFalse(error.settlementRan)
        }
    }

    func testRuntimeRejectsUnappliedSamplingControlsBeforeCompletionRuns() async throws {
        let cases: [(String, [String: Any])] = [
            ("logit_bias", ["logit_bias": ["42": -100]]),
            ("top_logprobs", ["top_logprobs": 5]),
            ("min_p", ["min_p": 0.2]),
        ]
        for (param, extra) in cases {
            let runtime = ModelRuntime(
                modelID: "fixture-model",
                warmSwapEnabled: false,
                loader: { _ in throw TestRuntimeError.notExpected },
                testCompletion: { _, _ in
                    XCTFail("\(param) rejection must happen before inference")
                    return CompletionResult(content: "unexpected", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
                }
            )
            let request = try Self.request(model: "fixture-model", extra: extra)
            do {
                _ = try await runtime.complete(request)
                XCTFail("expected \(param) rejection")
            } catch let error as APIError {
                XCTAssertEqual(error.status, 400, param)
                XCTAssertEqual(error.code, "unsupported_sampling_parameter", param)
                XCTAssertEqual(error.param, param)
                XCTAssertFalse(error.inferenceRan, param)
                XCTAssertFalse(error.settlementRan, param)
            }
        }
    }

    func testNeutralSamplingControlsAndIgnoredLogprobsStayAccepted() throws {
        let neutral: [[String: Any]] = [
            ["logit_bias": [String: Any]()],
            ["logit_bias": NSNull()],
            ["top_logprobs": 0],
            ["top_logprobs": NSNull()],
            ["min_p": 0],
            ["min_p": 0.0],
            ["logprobs": true],
            ["logprobs": false],
        ]
        for extra in neutral {
            let request = try Self.request(model: "fixture-model", extra: extra)
            XCTAssertNoThrow(try ModelRuntime.validateNativeUnsupportedSamplingControls(request), "\(extra)")
        }
    }

    func testRuntimeRejectsNonDefaultFrequencyPenaltyDuringStreamingAdmission() async throws {
        let runtime = ModelRuntime(
            modelID: "fixture-model",
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected },
            testCompletion: { _, _ in
                XCTFail("unsupported penalty rejection must happen before inference")
                return CompletionResult(content: "unexpected", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
            }
        )
        let request = try Self.request(
            model: "fixture-model",
            stream: true,
            extra: ["frequency_penalty": -0.25]
        )

        do {
            _ = try await runtime.acquireRequestHandle(request)
            XCTFail("expected unsupported sampling penalty rejection")
        } catch let error as APIError {
            XCTAssertEqual(error.status, 400)
            XCTAssertEqual(error.code, "unsupported_sampling_penalty")
            XCTAssertEqual(error.param, "frequency_penalty")
            XCTAssertFalse(error.inferenceRan)
            XCTAssertFalse(error.settlementRan)
        }
    }

    func testRuntimeRejectsUnappliedSamplingControlsDuringStreamingAdmission() async throws {
        let cases: [(String, [String: Any])] = [
            ("logit_bias", ["logit_bias": ["42": -100]]),
            ("top_logprobs", ["top_logprobs": 5]),
            ("min_p", ["min_p": 0.2]),
        ]
        for (param, extra) in cases {
            let runtime = ModelRuntime(
                modelID: "fixture-model",
                warmSwapEnabled: false,
                loader: { _ in throw TestRuntimeError.notExpected },
                testCompletion: { _, _ in
                    XCTFail("\(param) rejection must happen before inference")
                    return CompletionResult(content: "unexpected", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
                }
            )
            let request = try Self.request(model: "fixture-model", stream: true, extra: extra)
            do {
                _ = try await runtime.acquireRequestHandle(request)
                XCTFail("expected \(param) streaming rejection")
            } catch let error as APIError {
                XCTAssertEqual(error.status, 400, param)
                XCTAssertEqual(error.code, "unsupported_sampling_parameter", param)
                XCTAssertEqual(error.param, param)
                XCTAssertFalse(error.inferenceRan, param)
                XCTAssertFalse(error.settlementRan, param)
            }
        }
    }

    func testRuntimeStrictPagedKVRejectsDuringStreamingPreflight() async throws {
        let runtime = ModelRuntime(
            modelID: "fixture-model",
            modelHash: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            pagedKVConfig: PagedKVConfig(enabled: true, fallbackPolicy: .strict),
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected },
            testCompletion: { _, _ in
                CompletionResult(content: "unexpected", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
            }
        )
        let request = try Self.request(model: "fixture-model", stream: true)
        let handle = try await runtime.acquireRequestHandle(request)
        do {
            try await runtime.preflight(request, with: handle)
            await runtime.unregisterInFlight(handle.registrationID)
            XCTFail("expected paged KV strict preflight rejection")
        } catch let error as APIError {
            await runtime.unregisterInFlight(handle.registrationID)
            XCTAssertEqual(error.status, 503)
            XCTAssertEqual(error.code, "internal_error")
            XCTAssertFalse(error.message.localizedCaseInsensitiveContains("paged"))
            XCTAssertFalse(error.message.localizedCaseInsensitiveContains("kv"))
        }
    }

    func testRuntimeCanaryKeyedFirstTurnStillServesWhenSchedulerIsUnavailable() async throws {
        let runtime = ModelRuntime(
            modelID: "fixture-model",
            maxBatch: 2,
            continuousBatchingMode: .canary,
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected },
            testCompletion: { _, _ in
                CompletionResult(content: "ok", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
            }
        )
        let request = try Self.request(model: "fixture-model", conversationKey: "conv:first-rollout-scope")
        let handle = try await runtime.acquireRequestHandle(request)
        do {
            try await runtime.preflight(request, with: handle)
            await runtime.unregisterInFlight(handle.registrationID)
        } catch {
            await runtime.unregisterInFlight(handle.registrationID)
            throw error
        }
    }

    func testRuntimeStrictDoesNotRejectKeyedFirstTurnForRolloutScope() async throws {
        let runtime = ModelRuntime(
            modelID: "fixture-model",
            maxBatch: 2,
            continuousBatchingMode: .on,
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected },
            testCompletion: { _, _ in
                XCTFail("strict keyed continuous batching rejection must happen before inference")
                return CompletionResult(content: "unexpected", finishReason: "stop", promptTokens: 1, completionTokens: 1, settlementDisposition: .eligibleOwner)
            }
        )
        let request = try Self.request(model: "fixture-model", conversationKey: "conv:first-rollout-scope")
        let handle = try await runtime.acquireRequestHandle(request)
        do {
            try await runtime.preflight(request, with: handle)
            await runtime.unregisterInFlight(handle.registrationID)
            XCTFail("expected fail-closed local-capability rejection, not conversation-key rollout")
        } catch let error as APIError {
            await runtime.unregisterInFlight(handle.registrationID)
            XCTAssertNotEqual(error.code, "continuous_batching_conversation_key_rollout_unavailable")
            // A default (sampled) request is representable since SPEC-038 AC-6b,
            // so strict `on` now fails closed on the missing local capability
            // (503) rather than on request representability (400).
            XCTAssertEqual(error.status, 503)
        }
    }

    func testRuntimeReceivesMaxBatch() async throws {
        let runtime = ModelRuntime(
            modelID: "test-model",
            maxBatch: 3,
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected }
        )
        let observed = await runtime.maxBatchForTest()
        XCTAssertEqual(observed, 3)
    }

    func testRuntimeCapsMaxBatchAtThreadLimit() async throws {
        let runtime = ModelRuntime(
            modelID: "test-model",
            maxBatch: ProviderCapacity.maxConcurrencyOverrideLimit + 100,
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected }
        )
        let observed = await runtime.maxBatchForTest()
        XCTAssertEqual(observed, ProviderCapacity.maxConcurrencyOverrideLimit)
    }

     func testRuntimeReceivesContinuousBatchingControls() async throws {
        let runtime = ModelRuntime(
            modelID: "test-model",
            maxBatch: 3,
            continuousBatchingMode: .canary,
            continuousBatchQueueLimit: 5,
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected }
        )
        let observed = await runtime.continuousBatchingCapabilityForTest()
        XCTAssertEqual(observed.mode, .canary)
        XCTAssertEqual(observed.maxActiveRows, 3)
         XCTAssertEqual(observed.queueLimit, 5)
         XCTAssertEqual(observed.unsupportedReason, .pagedKVDisabled)
     }

    func testRuntimeContinuousBatchingCapabilityAttachesOnlyWithMeasuredIdentityAndBackend() async throws {
        let modelID = "mlx-community/Qwen-Test"
        let modelSHA = String(repeating: "a", count: 64)
        let proof = PagedKVHardwareSizingProof(
            modelID: modelID,
            modelSHA256: modelSHA,
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            modelFamily: "qwen",
            hardwareClass: "apple-silicon-test",
            metallibSHA256: String(repeating: "b", count: 64),
            kernelIdentifier: "macprovider_paged_kv_gather_v1",
            blockSizeTokens: 32,
            maxPhysicalBlocks: 64,
            maxResidentTokens: 2048,
            parityLabel: "sdpa-parity-v1"
        )
        let observedIdentity = PagedKVObservedRuntimeIdentity(
            hardwareClass: proof.hardwareClass,
            metallibSHA256: proof.metallibSHA256,
            kernelIdentifier: proof.kernelIdentifier,
            parityLabel: proof.parityLabel,
            moeDispatchProven: false,
            poolEpoch: proof.poolEpoch,
            source: .runtimeMeasurement
        )

        let attached = ModelRuntime(
            modelID: modelID,
            modelHash: modelSHA,
            pagedKVConfig: PagedKVConfig(enabled: true, blockSizeTokens: 32, maxPhysicalBlocks: 64),
            maxBatch: 2,
            continuousBatchingMode: .on,
            continuousBatchingDurableReplayAuthorityAvailable: true,
            warmSwapEnabled: false,
            pagedKVObservedRuntimeIdentity: observedIdentity,
            pagedKVHardwareSizingProof: proof,
            pagedKVRuntimeCacheClass: "KVCacheSimple",
            pagedKVSchedulerBackendInstalled: true,
            continuousBatchingBackend: ServingKnobsContinuousBatchingBackend(),
            loader: { _ in throw TestRuntimeError.notExpected }
        )
        let attachedDecision = await attached.pagedKVDecisionForTest()
        let attachedCapability = await attached.continuousBatchingCapabilityForTest()
        XCTAssertNotNil(attachedDecision.descriptor)
        XCTAssertNil(attachedCapability.unsupportedReason)

        let nilObservation = ModelRuntime(
            modelID: modelID,
            modelHash: modelSHA,
            pagedKVConfig: PagedKVConfig(enabled: true, blockSizeTokens: 32, maxPhysicalBlocks: 64),
            maxBatch: 2,
            continuousBatchingMode: .on,
            warmSwapEnabled: false,
            pagedKVHardwareSizingProof: proof,
            pagedKVRuntimeCacheClass: "KVCacheSimple",
            pagedKVSchedulerBackendInstalled: true,
            loader: { _ in throw TestRuntimeError.notExpected }
        )
        let nilObservationDecision = await nilObservation.pagedKVDecisionForTest()
        let nilObservationCapability = await nilObservation.continuousBatchingCapabilityForTest()
        XCTAssertNil(nilObservationDecision.descriptor)
        XCTAssertNotNil(nilObservationCapability.unsupportedReason)

        let noBackend = ModelRuntime(
            modelID: modelID,
            modelHash: modelSHA,
            pagedKVConfig: PagedKVConfig(enabled: true, blockSizeTokens: 32, maxPhysicalBlocks: 64),
            maxBatch: 2,
            continuousBatchingMode: .on,
            warmSwapEnabled: false,
            pagedKVObservedRuntimeIdentity: observedIdentity,
            pagedKVHardwareSizingProof: proof,
            pagedKVRuntimeCacheClass: "KVCacheSimple",
            pagedKVSchedulerBackendInstalled: false,
            loader: { _ in throw TestRuntimeError.notExpected }
        )
        let noBackendDecision = await noBackend.pagedKVDecisionForTest()
        let noBackendCapability = await noBackend.continuousBatchingCapabilityForTest()
        XCTAssertNil(noBackendDecision.descriptor)
        XCTAssertNotNil(noBackendCapability.unsupportedReason)
    }

    func testRuntimeContinuousBatchingRequiresDurableReplayAuthorityBeforeAttachCapability() async throws {
        let modelID = "mlx-community/Qwen-Test"
        let modelSHA = String(repeating: "a", count: 64)
        let proof = PagedKVHardwareSizingProof(
            modelID: modelID,
            modelSHA256: modelSHA,
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            modelFamily: "qwen",
            hardwareClass: "apple-silicon-test",
            metallibSHA256: String(repeating: "b", count: 64),
            kernelIdentifier: "macprovider_paged_kv_gather_v1",
            blockSizeTokens: 32,
            maxPhysicalBlocks: 64,
            maxResidentTokens: 2048,
            parityLabel: "sdpa-parity-v1"
        )
        let observedIdentity = PagedKVObservedRuntimeIdentity(
            hardwareClass: proof.hardwareClass,
            metallibSHA256: proof.metallibSHA256,
            kernelIdentifier: proof.kernelIdentifier,
            parityLabel: proof.parityLabel,
            moeDispatchProven: false,
            poolEpoch: proof.poolEpoch,
            source: .runtimeMeasurement
        )
        let runtime = ModelRuntime(
            modelID: modelID,
            modelHash: modelSHA,
            pagedKVConfig: PagedKVConfig(enabled: true, blockSizeTokens: 32, maxPhysicalBlocks: 64),
            maxBatch: 2,
            continuousBatchingMode: .on,
            warmSwapEnabled: false,
            pagedKVObservedRuntimeIdentity: observedIdentity,
            pagedKVHardwareSizingProof: proof,
            pagedKVRuntimeCacheClass: "KVCacheSimple",
            pagedKVSchedulerBackendInstalled: true,
            continuousBatchingBackend: ServingKnobsContinuousBatchingBackend(),
            loader: { _ in throw TestRuntimeError.notExpected }
        )
        let capability = await runtime.continuousBatchingCapabilityForTest()
        XCTAssertEqual(capability.unsupportedReason, .durableReplayAuthorityUnavailable)
        XCTAssertThrowsError(try ContinuousBatchingPolicy.validateStrictStartup(capability)) { error in
            let apiError = error as? APIError
            XCTAssertEqual(apiError?.status, 503)
            XCTAssertEqual(apiError?.code, "continuous_batching_durable_replay_authority_unavailable")
        }
    }

    func testRuntimeDefaultMaxBatchIsOne() async throws {
        let runtime = ModelRuntime(
            modelID: "test-model",
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected }
        )
        let observed = await runtime.maxBatchForTest()
        XCTAssertEqual(observed, 1)
    }

    func testRuntimeReceivesMaxContext() async throws {
        let runtime = ModelRuntime(
            modelID: "test-model",
            maxContextTokensOverride: 4096,
            warmSwapEnabled: false,
            loader: { _ in throw TestRuntimeError.notExpected }
        )
        let observed = await runtime.maxContextTokensForTest()
        XCTAssertEqual(observed, 4096)
    }

    // MARK: - --max-context gates prompts at the documented boundary

    func testValidatePromptTokenCountRejectsOversize() throws {
        XCTAssertThrowsError(try ModelRuntime.validatePromptTokenCount(4097, maxContextTokens: 4096)) { error in
            guard let apiError = error as? APIError else {
                XCTFail("expected APIError, got \(error)")
                return
            }
            XCTAssertEqual(apiError.status, 413)
            XCTAssertEqual(apiError.code, "context_length_exceeded")
            XCTAssertEqual(apiError.type, "context_length_exceeded")
        }
    }

    func testValidatePromptTokenCountAcceptsAtBoundary() throws {
        XCTAssertNoThrow(try ModelRuntime.validatePromptTokenCount(4096, maxContextTokens: 4096))
    }

    private static func pagedKVDescriptor() -> PagedKVDescriptor {
        PagedKVDescriptor(
            blockSizeTokens: 32,
            maxPhysicalBlocks: 64,
            modelID: "mlx-community/Qwen-Test",
            modelSHA256: String(repeating: "a", count: 64),
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            supportedModelFamilies: ["qwen"],
            supportsMoEDispatch: false,
            hardwareClass: "apple-silicon-test",
            metallibSHA256: String(repeating: "b", count: 64),
            kernelIdentifier: "macprovider_paged_kv_gather_v1",
            parityLabel: "sdpa-parity-v1"
        )
    }

    /// FR-CB10 coverage that exactly matches `tuple` on the eight evidence
    /// fields, so a gating test proves the descriptor gate rather than the
    /// acceptance gate.
    private static func acceptanceCoverage(
        for tuple: ContinuousBatchingRequestedTuple
    ) -> ContinuousBatchingAcceptanceCoverage {
        ContinuousBatchingAcceptanceCoverage(acceptedTuples: [
            ContinuousBatchingAcceptedTuple(
                modelID: tuple.modelID,
                modelSHA256: tuple.modelSHA256,
                cacheClass: tuple.cacheClass,
                kvDType: tuple.kvDType,
                requiresMoE: tuple.requiresMoE,
                hardwareClass: tuple.hardwareClass,
                metallibSHA256: tuple.metallibSHA256,
                kernelIdentifier: tuple.kernelIdentifier
            )
        ])
    }

    private static func continuousBatchingTuple() -> ContinuousBatchingRequestedTuple {
        ContinuousBatchingRequestedTuple(
            modelID: "mlx-community/Qwen-Test",
            modelSHA256: String(repeating: "a", count: 64),
            tokenizerSHA256: nil,
            chatTemplateSHA256: nil,
            cacheClass: "KVCacheSimple",
            kvDType: .fp16,
            requiresMoE: false,
            hardwareClass: "apple-silicon-test",
            metallibSHA256: String(repeating: "b", count: 64),
            kernelIdentifier: "macprovider_paged_kv_gather_v1",
            parityLabel: "sdpa-parity-v1",
            poolEpoch: 1
        )
    }

    // GLM-5.3-Flash, DeepSeek V4-Flash and MiniMax M3.1-Flash are served with
    // the wired limit at the resident weights' size, capped at the recommended
    // working set; every other family keeps the default (#2249).
    func testResidentWeightsTicketSizedToResidentWeightsForResidentFamilies() {
        let recommended = 239_143_780_352
        let weights = 184_730_671_328
        let ticket = ModelRuntime.residentWeightsTicket(
            modelFamily: "glm5_next", recommendedWorkingSetBytes: recommended, residentBytes: weights)
        XCTAssertEqual(ticket?.size, weights, "temporaries must not fit under the wired limit")
        XCTAssertEqual(ticket?.policy.limit(baseline: 0, activeSizes: [weights]), weights)
        XCTAssertEqual(
            ticket?.policy.canAdmit(baseline: weights, activeSizes: [weights], newSize: weights),
            true, "admission must never suspend a model load")
        XCTAssertEqual(
            ModelRuntime.residentWeightsTicket(
                modelFamily: "glm5_next", recommendedWorkingSetBytes: recommended, residentBytes: recommended + 1)?.size,
            recommended, "MLX rejects a wired limit above the working set")
        for family in ["qwen", "llama", "gpt_oss", "gemma4", "glm4_moe", "nemotron_h", "ricursive", "lfm3", "qwen4_exp", "unknown"] {
            XCTAssertNil(
                ModelRuntime.residentWeightsTicket(
                    modelFamily: family, recommendedWorkingSetBytes: recommended, residentBytes: weights),
                family)
        }
        for family in ["deepseek_v4", "minimax_m3"] {
            XCTAssertEqual(
                ModelRuntime.residentWeightsTicket(
                    modelFamily: family, recommendedWorkingSetBytes: recommended, residentBytes: weights)?.size,
                weights, family)
        }
        XCTAssertNil(ModelRuntime.residentWeightsTicket(
            modelFamily: "glm5_next", recommendedWorkingSetBytes: nil, residentBytes: weights))
        XCTAssertNil(ModelRuntime.residentWeightsTicket(
            modelFamily: "glm5_next", recommendedWorkingSetBytes: 0, residentBytes: weights))
        XCTAssertNil(ModelRuntime.residentWeightsTicket(
            modelFamily: "glm5_next", recommendedWorkingSetBytes: recommended, residentBytes: 0))
    }

    // glm5_next decode commits command buffers by MLX's op limit, not its
    // byte budget; an operator-set MLX_MAX_MB_PER_BUFFER is kept, and other
    // families keep MLX's default.
    func testCommandBufferBudgetOnlyForGLM5NextAndNeverOverridesOperator() {
        XCTAssertEqual(ModelRuntime.commandBufferBudgetMB(modelFamily: "glm5_next", configured: nil), 65536)
        XCTAssertEqual(ModelRuntime.commandBufferBudgetMB(modelFamily: "glm5_next", configured: ""), 65536)
        XCTAssertNil(ModelRuntime.commandBufferBudgetMB(modelFamily: "glm5_next", configured: "40"))
        XCTAssertEqual(ModelRuntime.commandBufferBudgetMB(modelFamily: "deepseek_v4", configured: nil), 65536)
        for family in ["qwen", "llama", "gpt_oss", "gemma4", "glm4_moe", "nemotron_h", "ricursive", "lfm3", "unknown"] {
            XCTAssertNil(ModelRuntime.commandBufferBudgetMB(modelFamily: family, configured: nil), family)
        }
    }

    private static func request(
        model: String,
        stream: Bool = false,
        conversationKey: String? = nil,
        extra: [String: Any] = [:]
    ) throws -> ChatCompletionRequest {
        var body: [String: Any] = [
            "model": model,
            "messages": [["role": "user", "content": "Say hi"]],
            "max_tokens": 1,
            "stream": stream,
        ]
        for (key, value) in extra {
            body[key] = value
        }
        let parsed = try ChatCompletionRequest.parse(data: try JSONSerialization.data(withJSONObject: body))
        return parsed.withConversationKey(conversationKey)
    }
}

private enum TestRuntimeError: Error {
    case notExpected
}

private actor ServingKnobsContinuousBatchingBackend: ContinuousBatchSchedulerBackend {
    func prefill(rows: [ContinuousBatchPrefillInput]) async throws -> [ContinuousBatchPrefillOutput] {
        rows.map {
            ContinuousBatchPrefillOutput(
                requestID: $0.requestID,
                sampledToken: $0.sampleFirstToken ? ($0.promptTokens.last ?? 0) : nil
            )
        }
    }

    func decode(rows: [ContinuousBatchDecodeInput]) async throws -> [ContinuousBatchDecodeOutcome] {
        rows.map {
            .output(ContinuousBatchDecodeOutput(requestID: $0.requestID, token: $0.currentToken))
        }
    }

    func cancelInFlight() async {}
}
