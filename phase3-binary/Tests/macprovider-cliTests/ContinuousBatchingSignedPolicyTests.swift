import CryptoKit
import Foundation
import MacProviderCore
import XCTest
@testable import MacProviderCLILib

final class ContinuousBatchingSignedPolicyTests: XCTestCase {
    func testValidSignedPolicyProducesExactCoverage() throws {
        let fixture = try makeFixture()

        let selection = try ContinuousBatchingSignedPolicy.verify(
            policyData: fixture.policyData,
            signatureData: fixture.signatureData,
            catalog: fixture.catalog,
            trustedKeyring: fixture.trustedKeyring,
            now: fixture.now
        )

        XCTAssertEqual(selection.releaseID, "published-2026-09-30-cb-test")
        XCTAssertEqual(selection.policyVersion, "autotune-policy-v1")
        XCTAssertEqual(selection.signerKeyID, fixture.keyID)
        XCTAssertEqual(selection.entries.count, 1)
        XCTAssertEqual(selection.entries.first?.rollout, .on)
        XCTAssertEqual(selection.entries.first?.provenance.status, "qualified")
        XCTAssertTrue(selection.acceptanceCoverage.covers(fixture.requestedTuple))
        XCTAssertTrue(selection.acceptanceCoverage.coversCachedTurns(fixture.requestedTuple))
    }

    func testValidMixedCachePolicyProducesExactCoverage() throws {
        let fixture = try makeFixture(cacheClass: "mixed")

        let selection = try ContinuousBatchingSignedPolicy.verify(
            policyData: fixture.policyData,
            signatureData: fixture.signatureData,
            catalog: fixture.catalog,
            trustedKeyring: fixture.trustedKeyring,
            now: fixture.now
        )

        XCTAssertEqual(selection.entries.first?.tuple.cacheClass, "mixed")
        XCTAssertTrue(selection.acceptanceCoverage.covers(fixture.requestedTuple))
    }

    func testRolloutOffIsVerifiedButDoesNotAuthorizeCoverage() throws {
        let fixture = try makeFixture(mutate: { entry in
            entry["rollout"] = "off"
        })

        let selection = try ContinuousBatchingSignedPolicy.verify(
            policyData: fixture.policyData,
            signatureData: fixture.signatureData,
            catalog: fixture.catalog,
            trustedKeyring: fixture.trustedKeyring,
            now: fixture.now
        )

        XCTAssertTrue(selection.entries.isEmpty)
        XCTAssertFalse(selection.acceptanceCoverage.covers(fixture.requestedTuple))
    }

    /// SPEC-038 v0.3.15: the policy is revocation-only. A `rollout: off`
    /// entry forces serial for its model artifact on its runtime revision on
    /// every Mac; anything else the engine admits stays covered.
    func testRolloutOffRevokesTheModelOnItsRuntimeRevisionOnly() throws {
        let fixture = try makeFixture(mutate: { entry in
            entry["rollout"] = "off"
        })
        let selection = try ContinuousBatchingSignedPolicy.verify(
            policyData: fixture.policyData,
            signatureData: fixture.signatureData,
            catalog: fixture.catalog,
            trustedKeyring: fixture.trustedKeyring,
            now: fixture.now
        )
        XCTAssertEqual(selection.revocations.count, 1)
        let coverage = ContinuousBatchingAcceptanceCoverage.defaultOn(revocations: selection.revocations)
        let tuple = fixture.requestedTuple
        XCTAssertFalse(coverage.covers(tuple))
        XCTAssertTrue(coverage.isRevoked(Self.tuple(tuple, hardwareClass: "apple-silicon:Apple M1:ram-16gb")))
        XCTAssertTrue(coverage.covers(Self.tuple(tuple, metallibSHA256: String(repeating: "9", count: 64))))
        XCTAssertTrue(coverage.covers(Self.tuple(tuple, kernelIdentifier: "macprovider_paged_kv_gather_v2")))
    }

    func testPositiveEntriesDoNotNarrowDefaultOnCoverage() throws {
        let fixture = try makeFixture()
        let selection = try ContinuousBatchingSignedPolicy.verify(
            policyData: fixture.policyData,
            signatureData: fixture.signatureData,
            catalog: fixture.catalog,
            trustedKeyring: fixture.trustedKeyring,
            now: fixture.now
        )
        XCTAssertTrue(selection.revocations.isEmpty)
        let coverage = ContinuousBatchingAcceptanceCoverage.defaultOn(
            revocations: selection.revocations,
            acceptedTuples: selection.entries.map(\.tuple)
        )
        let otherRuntime = Self.tuple(fixture.requestedTuple, metallibSHA256: String(repeating: "9", count: 64))
        XCTAssertTrue(coverage.covers(otherRuntime))
        XCTAssertTrue(coverage.covers(Self.tuple(fixture.requestedTuple, hardwareClass: "apple-silicon:Apple M2:ram-24gb")))
        // The AC-26 cached-turn grant stays exact-tuple.
        XCTAssertTrue(coverage.coversCachedTurns(fixture.requestedTuple))
        XCTAssertFalse(coverage.coversCachedTurns(otherRuntime))
        // An absent or invalid policy revokes nothing.
        XCTAssertTrue(ContinuousBatchingAcceptanceCoverage.defaultOn(
            revocations: ContinuousBatchingPolicySelection.emptyOff.revocations
        ).covers(fixture.requestedTuple))
    }

    private static func tuple(
        _ base: ContinuousBatchingRequestedTuple,
        hardwareClass: String? = nil,
        metallibSHA256: String? = nil,
        kernelIdentifier: String? = nil
    ) -> ContinuousBatchingRequestedTuple {
        ContinuousBatchingRequestedTuple(
            modelID: base.modelID,
            modelSHA256: base.modelSHA256,
            tokenizerSHA256: base.tokenizerSHA256,
            chatTemplateSHA256: base.chatTemplateSHA256,
            cacheClass: base.cacheClass,
            kvDType: base.kvDType,
            requiresMoE: base.requiresMoE,
            hardwareClass: hardwareClass ?? base.hardwareClass,
            metallibSHA256: metallibSHA256 ?? base.metallibSHA256,
            kernelIdentifier: kernelIdentifier ?? base.kernelIdentifier,
            parityLabel: base.parityLabel,
            poolEpoch: base.poolEpoch
        )
    }

    func testProviderCLIIdentityIsRecordedProvenanceNotAGate() throws {
        let fixture = try makeFixture()
        let selection = try ContinuousBatchingSignedPolicy.verify(
            policyData: fixture.policyData,
            signatureData: fixture.signatureData,
            catalog: fixture.catalog,
            trustedKeyring: fixture.trustedKeyring,
            now: fixture.now
        )
        let entry = try XCTUnwrap(selection.entries.first)

        // The entry records the CLI that qualified it; a provider running any
        // other signed CLI release is still covered by the decode-path tuple.
        XCTAssertEqual(entry.provenance.providerCLIVersion, "1.8.208-candidate")
        XCTAssertEqual(entry.provenance.liveExecutableCDHash, String(repeating: "7", count: 40))
        XCTAssertNotEqual(CoordinatorClient.binaryVersion, entry.provenance.providerCLIVersion)
        XCTAssertTrue(selection.acceptanceCoverage.covers(fixture.requestedTuple))

        let requested = fixture.requestedTuple
        func drifted(
            modelSHA256: String? = nil,
            metallibSHA256: String? = nil,
            kernelIdentifier: String? = nil
        ) -> ContinuousBatchingRequestedTuple {
            ContinuousBatchingRequestedTuple(
                modelID: requested.modelID,
                modelSHA256: modelSHA256 ?? requested.modelSHA256,
                tokenizerSHA256: requested.tokenizerSHA256,
                chatTemplateSHA256: requested.chatTemplateSHA256,
                cacheClass: requested.cacheClass,
                kvDType: requested.kvDType,
                requiresMoE: requested.requiresMoE,
                hardwareClass: requested.hardwareClass,
                metallibSHA256: metallibSHA256 ?? requested.metallibSHA256,
                kernelIdentifier: kernelIdentifier ?? requested.kernelIdentifier,
                parityLabel: requested.parityLabel,
                poolEpoch: requested.poolEpoch
            )
        }
        // Decode-path identity stays pinned.
        XCTAssertFalse(selection.acceptanceCoverage.covers(drifted(modelSHA256: String(repeating: "9", count: 64))))
        XCTAssertFalse(selection.acceptanceCoverage.covers(drifted(metallibSHA256: String(repeating: "9", count: 64))))
        XCTAssertFalse(selection.acceptanceCoverage.covers(drifted(kernelIdentifier: "other-kernel")))
    }

    func testRejectsTamperedSignature() throws {
        let fixture = try makeFixture()
        var tampered = fixture.policyData
        tampered.append(0x20)

        XCTAssertThrowsError(try ContinuousBatchingSignedPolicy.verify(
            policyData: tampered,
            signatureData: fixture.signatureData,
            catalog: fixture.catalog,
            trustedKeyring: fixture.trustedKeyring,
            now: fixture.now
        )) { error in
            XCTAssertEqual(error as? ContinuousBatchingSignedPolicyError, .signatureInvalid("verification_failed"))
        }
    }

    func testRejectsUnsignedOrUnexpectedKey() throws {
        let fixture = try makeFixture()
        let otherSigner = Curve25519.Signing.PrivateKey()
        let otherKeyID = "streamvc-autotune-static-other"
        let otherSignature = signatureData(payload: fixture.policyData, signer: otherSigner, keyID: otherKeyID)

        XCTAssertThrowsError(try ContinuousBatchingSignedPolicy.verify(
            policyData: fixture.policyData,
            signatureData: otherSignature,
            catalog: fixture.catalog,
            trustedKeyring: fixture.trustedKeyring,
            now: fixture.now
        )) { error in
            XCTAssertEqual(error as? ContinuousBatchingSignedPolicyError, .signatureInvalid("unexpected_key_id"))
        }
    }

    func testRejectsDuplicateKeysBeforePolicyCanAuthorize() throws {
        let fixture = try makeFixture()
        let duplicate = Data("""
        {"schema_version":"\(ContinuousBatchingSignedPolicy.schemaVersion)","schema_version":"\(ContinuousBatchingSignedPolicy.schemaVersion)"}
        """.utf8)

        XCTAssertThrowsError(try ContinuousBatchingSignedPolicy.verify(
            policyData: duplicate,
            signatureData: signatureData(payload: duplicate, signer: fixture.signer, keyID: fixture.keyID),
            catalog: fixture.catalog,
            trustedKeyring: fixture.trustedKeyring,
            now: fixture.now
        ))
    }

    func testRejectsFutureAndCatalogMismatchedPolicyButNotPastExpiry() throws {
        // A policy past expires_at still authorizes CB: the calendar date is
        // recorded, not enforced.
        let lapsed = try makeFixture(
            generatedAt: "2026-09-28T00:00:00Z",
            expiresAt: "2026-09-29T00:00:00Z"
        )
        XCTAssertLessThan(
            try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-29T00:00:00Z")),
            lapsed.now
        )
        let lapsedSelection = try ContinuousBatchingSignedPolicy.verify(
            policyData: lapsed.policyData,
            signatureData: lapsed.signatureData,
            catalog: lapsed.catalog,
            trustedKeyring: lapsed.trustedKeyring,
            now: lapsed.now
        )
        XCTAssertFalse(lapsedSelection.entries.isEmpty)
        XCTAssertTrue(lapsedSelection.acceptanceCoverage.covers(lapsed.requestedTuple))

        let future = try makeFixture(generatedAt: "2026-10-01T00:00:00Z")
        XCTAssertThrowsError(try ContinuousBatchingSignedPolicy.verify(
            policyData: future.policyData,
            signatureData: future.signatureData,
            catalog: future.catalog,
            trustedKeyring: future.trustedKeyring,
            now: future.now
        )) { error in
            XCTAssertEqual(error as? ContinuousBatchingSignedPolicyError, .futureDated)
        }

        let mismatchedCatalog = try makeFixture()
        var wrongCatalog = mismatchedCatalog.catalog
        wrongCatalog.selectedBytes = Data(#"{"not":"the selected catalog"}"#.utf8)
        XCTAssertThrowsError(try ContinuousBatchingSignedPolicy.verify(
            policyData: mismatchedCatalog.policyData,
            signatureData: mismatchedCatalog.signatureData,
            catalog: wrongCatalog,
            trustedKeyring: mismatchedCatalog.trustedKeyring,
            now: mismatchedCatalog.now
        )) { error in
            XCTAssertEqual(error as? ContinuousBatchingSignedPolicyError, .catalogMismatch)
        }

        let mismatchedGeneratedAt = try makeFixture(
            generatedAt: "2026-09-29T00:00:00Z",
            catalogGeneratedAt: "2026-09-30T00:00:00Z"
        )
        XCTAssertThrowsError(try ContinuousBatchingSignedPolicy.verify(
            policyData: mismatchedGeneratedAt.policyData,
            signatureData: mismatchedGeneratedAt.signatureData,
            catalog: mismatchedGeneratedAt.catalog,
            trustedKeyring: mismatchedGeneratedAt.trustedKeyring,
            now: mismatchedGeneratedAt.now
        )) { error in
            XCTAssertEqual(error as? ContinuousBatchingSignedPolicyError, .rowMismatch("$.generated_at"))
        }
    }

    func testEveryAcceptanceBoundFieldInvalidatesLocalCoverage() throws {
        let cases: [(String, (inout [String: Any]) -> Void)] = [
            ("model_id", { $0["model_id"] = "qwen/other" }),
            ("model_sha256", { $0["model_sha256"] = String(repeating: "1", count: 64) }),
            ("tokenizer_sha256", { $0["tokenizer_sha256"] = String(repeating: "2", count: 64) }),
            ("chat_template_sha256", { $0["chat_template_sha256"] = String(repeating: "3", count: 64) }),
            ("cache_class", { $0["cache_class"] = "OtherCache" }),
            ("kv_dtype", { $0["kv_dtype"] = "bf16" }),
            ("requires_moe", { $0["requires_moe"] = true }),
            ("hardware_class", { $0["hardware_class"] = "apple-silicon:m4-max:ram-128gb" }),
            ("metallib_sha256", { $0["metallib_sha256"] = String(repeating: "4", count: 64) }),
            ("kernel_identifier", { $0["kernel_identifier"] = "macprovider_other_kernel" }),
        ]

        for (field, mutate) in cases {
            let fixture = try makeFixture(mutate: { entry in
                mutate(&entry)
            })
            do {
                let selection = try ContinuousBatchingSignedPolicy.verify(
                    policyData: fixture.policyData,
                    signatureData: fixture.signatureData,
                    catalog: fixture.catalog,
                    trustedKeyring: fixture.trustedKeyring,
                    now: fixture.now
                )
                XCTAssertFalse(selection.acceptanceCoverage.covers(fixture.requestedTuple), field)
            } catch let error as ContinuousBatchingSignedPolicyError {
                switch error {
                case .rowMismatch, .unsupported:
                    break
                default:
                    XCTFail("\(field) rejected with unexpected error \(error)")
                }
            }
        }
    }

    func testMalformedSchemaAndTupleDigestAreRejected() throws {
        let unknown = try makeFixture(mutate: { entry in
            entry["unexpected"] = "nope"
        })
        XCTAssertThrowsError(try ContinuousBatchingSignedPolicy.verify(
            policyData: unknown.policyData,
            signatureData: unknown.signatureData,
            catalog: unknown.catalog,
            trustedKeyring: unknown.trustedKeyring,
            now: unknown.now
        )) { error in
            XCTAssertEqual(error as? ContinuousBatchingSignedPolicyError, .unknownField("$.entries[0].unexpected"))
        }

        let staleTupleDigest = try makeFixture(recomputeTuple: false, mutate: { entry in
            entry["kernel_identifier"] = "macprovider_other_kernel"
        })
        XCTAssertThrowsError(try ContinuousBatchingSignedPolicy.verify(
            policyData: staleTupleDigest.policyData,
            signatureData: staleTupleDigest.signatureData,
            catalog: staleTupleDigest.catalog,
            trustedKeyring: staleTupleDigest.trustedKeyring,
            now: staleTupleDigest.now
        )) { error in
            XCTAssertEqual(error as? ContinuousBatchingSignedPolicyError, .invalidValue("$.entries[0].tuple_sha256"))
        }
    }

    /// SPEC-038 FR-CB11 (v0.3.22): an optional signed served-slot ceiling.
    func testMaxServedSlotsIsParsedAndBoundToTheTupleDigest() throws {
        let capped = try makeFixture(mutate: { entry in
            entry["max_served_slots"] = 4
        })
        let selection = try ContinuousBatchingSignedPolicy.verify(
            policyData: capped.policyData,
            signatureData: capped.signatureData,
            catalog: capped.catalog,
            trustedKeyring: capped.trustedKeyring,
            now: capped.now
        )
        XCTAssertEqual(selection.entries.first?.maxServedSlots, 4)
        let signedFor = "apple-silicon:m4-max:ram-64gb"
        XCTAssertEqual(selection.servedSlotCeiling(modelSHA256: String(repeating: "b", count: 64), hardwareClass: signedFor), 4)
        XCTAssertEqual(selection.servedSlotCeiling(modelKeys: ["qwen/qwen3.5-27b"], hardwareClass: signedFor), 4)
        XCTAssertNil(selection.servedSlotCeiling(modelSHA256: String(repeating: "f", count: 64), hardwareClass: signedFor))
        XCTAssertNil(selection.servedSlotCeiling(modelKeys: ["other/model"], hardwareClass: signedFor))
        // SPEC-038 FR-CB11 (v0.3.73): no inheritance by other or unknown hardware.
        XCTAssertNil(selection.servedSlotCeiling(modelSHA256: String(repeating: "b", count: 64), hardwareClass: nil))
        XCTAssertNil(selection.servedSlotCeiling(modelKeys: ["qwen/qwen3.5-27b"], hardwareClass: nil))
        XCTAssertNil(selection.servedSlotCeiling(modelKeys: ["qwen/qwen3.5-27b"], hardwareClass: "apple-silicon:m4-max:ram-128gb"))

        let absent = try makeFixture()
        let unbounded = try ContinuousBatchingSignedPolicy.verify(
            policyData: absent.policyData,
            signatureData: absent.signatureData,
            catalog: absent.catalog,
            trustedKeyring: absent.trustedKeyring,
            now: absent.now
        )
        XCTAssertNil(unbounded.entries.first?.maxServedSlots)
        XCTAssertNil(unbounded.servedSlotCeiling(modelSHA256: String(repeating: "b", count: 64), hardwareClass: "apple-silicon:m4-max:ram-64gb"))

        // Added after signing: the tuple digest no longer matches.
        let unsignedCeiling = try makeFixture(recomputeTuple: false, mutate: { entry in
            entry["max_served_slots"] = 4
        })
        XCTAssertThrowsError(try ContinuousBatchingSignedPolicy.verify(
            policyData: unsignedCeiling.policyData,
            signatureData: unsignedCeiling.signatureData,
            catalog: unsignedCeiling.catalog,
            trustedKeyring: unsignedCeiling.trustedKeyring,
            now: unsignedCeiling.now
        )) { error in
            XCTAssertEqual(error as? ContinuousBatchingSignedPolicyError, .invalidValue("$.entries[0].tuple_sha256"))
        }
    }

    /// SPEC-038 FR-CB11 (v0.3.73), issue 2530: a ceiling signed for the
    /// M3 Ultra (256 GB) does not cap an M5 Ultra or a Mac of unknown class.
    func testServedSlotCeilingBindsOnlyItsOwnHardwareClass() {
        let m3Ultra = "apple-silicon:Apple M3 Ultra:ram-256gb"
        let m5Ultra = "apple-silicon:Apple M5 Ultra:ram-512gb"
        let modelSHA256 = String(repeating: "9", count: 64)
        let entry = ContinuousBatchingPolicyEntry(
            tupleSHA256: String(repeating: "a", count: 64),
            modelKey: "zai-org/glm-5.3-flash",
            rollout: .on,
            tuple: ContinuousBatchingAcceptedTuple(
                modelID: "zai-org/glm-5.3-flash", modelSHA256: modelSHA256, cacheClass: "", kvDType: .fp16,
                requiresMoE: true, hardwareClass: m3Ultra, metallibSHA256: "", kernelIdentifier: ""
            ),
            provenance: ContinuousBatchingPolicyProvenance(
                source: "", status: "", evidenceID: "", packageManifestSHA256: "",
                studioCampaignSHA256: "", providerCLIVersion: "", liveExecutableCDHash: ""
            ),
            maxServedSlots: 4
        )
        let selection = ContinuousBatchingPolicySelection(
            releaseID: "r", policyVersion: "v", generatedAt: .distantPast, expiresAt: .distantFuture,
            candidateCatalogSHA256: "", signerKeyID: "k", source: "coordinator", entries: [entry]
        )
        let keys: Set<String> = ["zai-org/glm-5.3-flash"]
        XCTAssertEqual(selection.servedSlotCeiling(modelSHA256: modelSHA256, hardwareClass: m3Ultra), 4)
        XCTAssertEqual(selection.servedSlotCeiling(modelKeys: keys, hardwareClass: m3Ultra), 4)
        XCTAssertNil(selection.servedSlotCeiling(modelSHA256: modelSHA256, hardwareClass: m5Ultra))
        XCTAssertNil(selection.servedSlotCeiling(modelKeys: keys, hardwareClass: m5Ultra))
        XCTAssertNil(selection.servedSlotCeiling(modelSHA256: modelSHA256, hardwareClass: nil))
        XCTAssertNil(selection.servedSlotCeiling(modelKeys: keys, hardwareClass: nil))
    }

    /// The same tuple identity scripts/catalog-release.py and the coordinator
    /// derive (continuous_batching_policy_max_served_slots_test.go goldens).
    func testMaxServedSlotsTupleDigestMatchesTheGeneratorGolden() throws {
        var entry: [String: Any] = [
            "model_key": "qwen/qwen3.6-35b-a3b",
            "model_id": "qwen/qwen3.6-35b-a3b",
            "model_sha256": String(repeating: "2", count: 64),
            "tokenizer_sha256": String(repeating: "3", count: 64),
            "chat_template_sha256": String(repeating: "4", count: 64),
            "cache_class": "mixed",
            "kv_dtype": "fp16",
            "requires_moe": true,
            "hardware_class": "apple-silicon:Apple M3 Ultra:ram-256gb",
            "metallib_sha256": String(repeating: "5", count: 64),
            "kernel_identifier": "macprovider_paged_kv_gather_v1",
            "rollout": "canary",
            "cached_turns_accepted": false,
            "provenance": [
                "source": "packaged_studio_campaign",
                "status": "qualified",
                "evidence_id": "cb-test",
                "package_manifest_sha256": String(repeating: "6", count: 64),
                "studio_campaign_sha256": String(repeating: "7", count: 64),
                "provider_cli_version": "1.8.220",
                "live_executable_cdhash": String(repeating: "8", count: 40),
            ],
        ]
        func digest() throws -> String {
            // Round-trip through JSON so numbers arrive as the parser sees them.
            let data = try JSONSerialization.data(withJSONObject: entry)
            let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try ContinuousBatchingSignedPolicy.tupleSHA256(
                releaseID: "release-cb-1",
                policyVersion: "autotune-policy-v1",
                generatedAt: "2026-10-06T00:00:00Z",
                expiresAt: "2026-12-25T00:00:00Z",
                candidateCatalogSHA256: String(repeating: "1", count: 64),
                signerKeyID: "test-key",
                entry: parsed
            )
        }
        XCTAssertEqual(try digest(), "88f96ab3ba6525df8ae0324215ed13132588299145df3cf74f09cf713e35d644")
        entry["max_served_slots"] = 4
        XCTAssertEqual(try digest(), "569a8148ef6551eeb0f63b68c13ced37a20d79396bcddb52c2357582a6f69596")
    }

    func testMalformedMaxServedSlotsIsRejected() throws {
        let cases: [(Any, ContinuousBatchingSignedPolicyError)] = [
            (0, .invalidValue("$.entries[0].max_served_slots")),
            (-1, .invalidValue("$.entries[0].max_served_slots")),
            (ProviderCapacity.maxConcurrencyOverrideLimit + 1, .invalidValue("$.entries[0].max_served_slots")),
            (Int64.max, .invalidValue("$.entries[0].max_served_slots")),
            (4.5, .wrongType("$.entries[0].max_served_slots")),
            (true, .wrongType("$.entries[0].max_served_slots")),
            ("4", .wrongType("$.entries[0].max_served_slots")),
            (NSNull(), .wrongType("$.entries[0].max_served_slots")),
        ]
        for (value, expected) in cases {
            let fixture = try makeFixture(mutate: { entry in
                entry["max_served_slots"] = value
            })
            XCTAssertThrowsError(try ContinuousBatchingSignedPolicy.verify(
                policyData: fixture.policyData,
                signatureData: fixture.signatureData,
                catalog: fixture.catalog,
                trustedKeyring: fixture.trustedKeyring,
                now: fixture.now
            ), "\(value)") { error in
                XCTAssertEqual(error as? ContinuousBatchingSignedPolicyError, expected, "\(value)")
            }
        }
    }

    func testLoaderReturnsLiveVerifiedOrReasonCodedEmptyFallback() async throws {
        let fixture = try makeFixture()
        let baseURL = URL(string: "https://example.invalid")!
        let liveInputs = AutotuneStaticInputs(
            fetch: { url in
                switch url.path {
                case "/v1/continuous-batching-policy":
                    return fixture.policyData
                case "/v1/continuous-batching-policy.sig":
                    return fixture.signatureData
                default:
                    throw URLError(.fileDoesNotExist)
                }
            },
            trustedPublicKeys: fixture.trustedKeyring.publicKeysByKeyID,
            now: { fixture.now }
        )

        let live = await liveInputs.loadContinuousBatchingPolicy(
            candidateCatalog: fixture.catalog,
            baseURL: baseURL
        )
        XCTAssertEqual(live.status, .liveVerified)
        XCTAssertEqual(live.signerKeyID, fixture.keyID)
        XCTAssertTrue(live.selection.acceptanceCoverage.covers(fixture.requestedTuple))

        let absentInputs = AutotuneStaticInputs(
            fetch: { _ in throw URLError(.fileDoesNotExist) },
            trustedPublicKeys: fixture.trustedKeyring.publicKeysByKeyID,
            now: { fixture.now }
        )
        let absent = await absentInputs.loadContinuousBatchingPolicy(
            candidateCatalog: fixture.catalog,
            baseURL: baseURL
        )
        XCTAssertEqual(absent.status, .absentFallback)
        XCTAssertFalse(absent.selection.acceptanceCoverage.covers(fixture.requestedTuple))
    }

    /// SPEC-023 §3.8: a verified release manifest that binds the policy bytes
    /// authenticates them without the per-feed sidecar. A mismatch refetches
    /// the policy once past the local cache (rule 4); bytes that still do not
    /// match are verified by their per-feed sidecar, and only a failed
    /// sidecar is an integrity failure (CB stays on across a rollover).
    func testLoaderUsesVerifiedReleaseManifestInsteadOfSidecar() async throws {
        let fixture = try makeFixture()
        let baseURL = URL(string: "https://example.invalid")!
        func manifest(binding policy: Data) throws -> (Data, Data) {
            let entry: (Data) -> [String: Any] = { body in
                ["bytes": body.count, "sha256": CatalogReleaseManifest.sha256Hex(body),
                 "signer_key_id": fixture.keyID, "version": "published-2026-09-30-cb-test"]
            }
            let root: [String: Any] = [
                "feeds": [
                    "autotune-candidates.json": entry(fixture.catalog.selectedBytes),
                    "continuous-batching-policy.json": entry(policy),
                ],
                "generated_at": "2026-09-30T00:00:00Z",
                "policy_version": "autotune-policy-v1",
                "release_id": "published-2026-09-30-cb-test",
                "schema_version": CatalogReleaseManifest.schemaVersion,
            ]
            let data = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
            return (data, signatureData(payload: data, signer: fixture.signer, keyID: fixture.keyID))
        }
        let stale = Data("stale cached policy bytes".utf8)
        let forged = signatureData(payload: Data("not the policy".utf8), signer: fixture.signer, keyID: fixture.keyID)
        struct Case {
            let bound: Data
            let cachedPolicy: Data
            let refetchedPolicy: Data
            let sidecar: Data?
            let expected: ContinuousBatchingPolicyLoadStatus
        }
        let cases = [
            // Bound bytes: authenticated by digest, no sidecar.
            Case(bound: fixture.policyData, cachedPolicy: fixture.policyData, refetchedPolicy: fixture.policyData,
                 sidecar: nil, expected: .liveVerified),
            // A cached old body meets a fresh manifest; the refetch matches.
            Case(bound: fixture.policyData, cachedPolicy: stale, refetchedPolicy: fixture.policyData,
                 sidecar: nil, expected: .liveVerified),
            // Still mismatching, but the per-feed sidecar is valid.
            Case(bound: Data("other policy bytes".utf8), cachedPolicy: fixture.policyData,
                 refetchedPolicy: fixture.policyData, sidecar: fixture.signatureData, expected: .liveVerified),
            // Still mismatching and the sidecar does not verify.
            Case(bound: Data("other policy bytes".utf8), cachedPolicy: fixture.policyData,
                 refetchedPolicy: fixture.policyData, sidecar: forged, expected: .integrityFailureFallback),
        ]
        for testCase in cases {
            let (manifestData, manifestSignature) = try manifest(binding: testCase.bound)
            func serve(_ url: URL, policy: Data) throws -> Data {
                switch url.path {
                case "/v1/continuous-batching-policy": return policy
                case "/v1/catalog-release": return manifestData
                case "/v1/catalog-release.sig": return manifestSignature
                case "/v1/continuous-batching-policy.sig":
                    guard let sidecar = testCase.sidecar else { throw URLError(.fileDoesNotExist) }
                    return sidecar
                default: throw URLError(.fileDoesNotExist)
                }
            }
            var inputs = AutotuneStaticInputs(
                fetch: { url in try serve(url, policy: testCase.cachedPolicy) },
                trustedPublicKeys: fixture.trustedKeyring.publicKeysByKeyID,
                now: { fixture.now }
            )
            inputs.fetchIgnoringCache = { url in try serve(url, policy: testCase.refetchedPolicy) }
            let result = await inputs.loadContinuousBatchingPolicy(candidateCatalog: fixture.catalog, baseURL: baseURL)
            XCTAssertEqual(result.status, testCase.expected)
            if testCase.expected == .liveVerified {
                XCTAssertEqual(result.signerKeyID, fixture.keyID)
                XCTAssertEqual(result.policySHA256, AutotuneStaticInputs.candidateCatalogSHA256(bytes: fixture.policyData))
                XCTAssertTrue(result.selection.acceptanceCoverage.covers(fixture.requestedTuple))
            }
        }
    }

    /// SPEC-023 §3.8 rule 7 (#2530): a serve start within the feeds'
    /// `max-age` of an earlier fetch, just after a catalog activation. The
    /// local HTTP cache still holds the previous release's candidate catalog
    /// while the CB policy of the new release is fetched fresh, and no
    /// release manifest rescues the pair. Through the cached fetch the boot
    /// pairs the two and resolves CB `update_required_empty_off_fallback`;
    /// the serve-start inputs fetch every feed past the cache and resolve
    /// the new release's policy live.
    func testServeStartFetchesTheCatalogPastTheCacheAndResolvesCBLive() async throws {
        // Far-future dates: the baked catalog of any real cut must stay older than both fixtures.
        let fresh = try makeFixture(generatedAt: "2099-01-01T04:00:00Z", expiresAt: "2099-02-01T04:00:00Z")
        let previous = try makeFixture(generatedAt: "2099-01-01T00:00:00Z", expiresAt: "2099-02-01T00:00:00Z")
        let cachedCatalog = previous.catalog.selectedBytes
        let cachedCatalogSignature = signatureData(payload: cachedCatalog, signer: fresh.signer, keyID: fresh.keyID)
        let freshCatalog = fresh.catalog.selectedBytes
        let freshCatalogSignature = signatureData(payload: freshCatalog, signer: fresh.signer, keyID: fresh.keyID)
        XCTAssertNotEqual(cachedCatalog, freshCatalog)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2099-01-01T05:00:00Z"))
        func serve(_ url: URL, catalog: Data, catalogSignature: Data) throws -> Data {
            // The feed origin is `StaticFeedOrigin.base`; match the route only.
            let path = url.path
            if path.hasSuffix("/v1/autotune-candidates") { return catalog }
            if path.hasSuffix("/v1/autotune-candidates.sig") { return catalogSignature }
            if path.hasSuffix("/v1/continuous-batching-policy") { return fresh.policyData }
            if path.hasSuffix("/v1/continuous-batching-policy.sig") { return fresh.signatureData }
            throw URLError(.fileDoesNotExist)
        }
        var inputs = AutotuneStaticInputs(
            fetch: { url in try serve(url, catalog: cachedCatalog, catalogSignature: cachedCatalogSignature) },
            trustedPublicKeys: fresh.trustedKeyring.publicKeysByKeyID,
            now: { now }
        )
        inputs.fetchIgnoringCache = { url in try serve(url, catalog: freshCatalog, catalogSignature: freshCatalogSignature) }

        func bootPolicy(_ inputs: AutotuneStaticInputs) async -> (catalog: Data, policy: ContinuousBatchingPolicyLoadResult) {
            let catalog = await inputs.loadCandidateCatalog()
            let trust = ServeCommand.CatalogRuntimeTrust(
                state: "live_verified",
                releaseID: catalog.value.version,
                digest: AutotuneStaticInputs.candidateCatalogSHA256(bytes: catalog.selectedBytes),
                signerKeyID: catalog.signerKeyID,
                source: "coordinator"
            )
            let policy = await ServeCommand.loadContinuousBatchingPolicy(catalogTrust: trust, staticInputs: inputs)
            return (catalog.selectedBytes, policy)
        }

        // The cached pair is the defect: the previous catalog beside the new policy.
        let cached = await bootPolicy(inputs)
        XCTAssertEqual(cached.catalog, cachedCatalog)
        XCTAssertEqual(cached.policy.status, .updateRequiredFallback)

        let boot = await bootPolicy(inputs.bypassingLocalCache())
        XCTAssertEqual(boot.catalog, freshCatalog)
        XCTAssertEqual(boot.policy.status, .liveVerified)
        XCTAssertEqual(boot.policy.signerKeyID, fresh.keyID)
        XCTAssertTrue(boot.policy.selection.acceptanceCoverage.covers(fresh.requestedTuple))
    }

    func testBypassingLocalCacheKeepsCompanionsAndLeavesInjectedFetchAlone() async throws {
        let defaults = AutotuneStaticInputs().bypassingLocalCache()
        XCTAssertNotNil(defaults.fetchIgnoringCache)
        XCTAssertNotNil(defaults.releaseManifestFetch)
        // Without a cache-bypassing fetch there is nothing to switch to.
        let injected = AutotuneStaticInputs(fetch: { _ in Data("injected".utf8) }).bypassingLocalCache()
        XCTAssertNil(injected.fetchIgnoringCache)
        let body = try await injected.fetch(URL(string: "https://example.invalid/v1/demand-rank")!)
        XCTAssertEqual(body, Data("injected".utf8))
    }

    private struct Fixture {
        let now: Date
        let signer: Curve25519.Signing.PrivateKey
        let keyID: String
        let trustedKeyring: ContinuousBatchingSignedPolicy.TrustedKeyring
        let catalog: AutotuneStaticSelection<CandidateCatalog>
        let policyData: Data
        let signatureData: Data
        let requestedTuple: ContinuousBatchingRequestedTuple
    }

    private func makeFixture(
        generatedAt: String = "2026-09-30T00:00:00Z",
        catalogGeneratedAt: String? = nil,
        expiresAt: String = "2026-10-30T00:00:00Z",
        cacheClass: String = "KVCacheSimple",
        recomputeTuple: Bool = true,
        mutate: ((inout [String: Any]) -> Void)? = nil,
        mutateRoot: ((inout [String: Any]) -> Void)? = nil
    ) throws -> Fixture {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-30T01:00:00Z"))
        let signer = Curve25519.Signing.PrivateKey()
        let keyID = "streamvc-autotune-static-test"
        let trustedKeyring = ContinuousBatchingSignedPolicy.TrustedKeyring(
            publicKeysByKeyID: [keyID: signer.publicKey.rawRepresentation.base64EncodedString()],
            requiredKeyID: keyID
        )
        let catalogJSON = Data("""
        {
          "version": "published-2026-09-30-cb-test",
          "generated_at": "\(catalogGeneratedAt ?? generatedAt)",
          "source": "operator_curated_autotune_candidate_catalog",
          "policy_version": "autotune-policy-v1",
          "rows": {
            "qwen/qwen3.5-27b": {
              "model_id": "mlx-community/Qwen3.5-27B-4bit",
              "model_revision": "\(String(repeating: "a", count: 40))",
              "model_sha256": "\(String(repeating: "b", count: 64))",
              "min_ram_gb": 64,
              "min_bandwidth_tier": "S",
              "bench_gate": {
                "min_sustained_tps": 1.0,
                "max_4k_ttft_ms": 1000,
                "provenance": {"source": "policy"}
              },
              "runtime_status": "recommendable"
            }
          }
        }
        """.utf8)
        let catalogValue = try AutotuneStaticInputs.decodeCandidateCatalog(catalogJSON)
        let catalog = AutotuneStaticSelection(
            value: catalogValue,
            selectedBytes: catalogJSON,
            warnings: [],
            usedFallback: false,
            signerKeyID: keyID
        )
        let catalogSHA256 = AutotuneStaticInputs.candidateCatalogSHA256(bytes: catalogJSON)
        var entry: [String: Any] = [
            "model_key": "qwen/qwen3.5-27b",
            "model_id": "qwen/qwen3.5-27b",
            "model_sha256": String(repeating: "b", count: 64),
            "tokenizer_sha256": String(repeating: "c", count: 64),
            "chat_template_sha256": String(repeating: "d", count: 64),
            "cache_class": cacheClass,
            "kv_dtype": "fp16",
            "requires_moe": false,
            "hardware_class": "apple-silicon:m4-max:ram-64gb",
            "metallib_sha256": String(repeating: "e", count: 64),
            "kernel_identifier": "macprovider_paged_kv_gather_v1",
            "rollout": "on",
            "cached_turns_accepted": true,
            "provenance": [
                "source": "packaged_studio_campaign",
                "status": "qualified",
                "evidence_id": "studio-cb-qwen35-27b-2026-09-30",
                "package_manifest_sha256": String(repeating: "5", count: 64),
                "studio_campaign_sha256": String(repeating: "6", count: 64),
                "provider_cli_version": "1.8.208-candidate",
                "live_executable_cdhash": String(repeating: "7", count: 40),
            ],
        ]
        let originalTupleSHA256 = try ContinuousBatchingSignedPolicy.tupleSHA256(
            releaseID: "published-2026-09-30-cb-test",
            policyVersion: "autotune-policy-v1",
            generatedAt: generatedAt,
            expiresAt: expiresAt,
            candidateCatalogSHA256: catalogSHA256,
            signerKeyID: keyID,
            entry: entry
        )
        entry["tuple_sha256"] = originalTupleSHA256
        mutate?(&entry)
        if recomputeTuple {
            entry["tuple_sha256"] = try ContinuousBatchingSignedPolicy.tupleSHA256(
                releaseID: "published-2026-09-30-cb-test",
                policyVersion: "autotune-policy-v1",
                generatedAt: generatedAt,
                expiresAt: expiresAt,
                candidateCatalogSHA256: catalogSHA256,
                signerKeyID: keyID,
                entry: entry
            )
        }
        var root: [String: Any] = [
            "schema_version": ContinuousBatchingSignedPolicy.schemaVersion,
            "release_id": "published-2026-09-30-cb-test",
            "policy_version": "autotune-policy-v1",
            "generated_at": generatedAt,
            "expires_at": expiresAt,
            "candidate_catalog_sha256": catalogSHA256,
            "signer_key_id": keyID,
            "entries": [entry],
        ]
        mutateRoot?(&root)
        let policyData = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
        let requestedTuple = ContinuousBatchingRequestedTuple(
            modelID: "qwen/qwen3.5-27b",
            modelSHA256: String(repeating: "b", count: 64),
            tokenizerSHA256: String(repeating: "c", count: 64),
            chatTemplateSHA256: String(repeating: "d", count: 64),
            cacheClass: cacheClass,
            kvDType: .fp16,
            requiresMoE: false,
            hardwareClass: "apple-silicon:m4-max:ram-64gb",
            metallibSHA256: String(repeating: "e", count: 64),
            kernelIdentifier: "macprovider_paged_kv_gather_v1",
            parityLabel: "parity",
            poolEpoch: 1
        )
        return Fixture(
            now: now,
            signer: signer,
            keyID: keyID,
            trustedKeyring: trustedKeyring,
            catalog: catalog,
            policyData: policyData,
            signatureData: signatureData(payload: policyData, signer: signer, keyID: keyID),
            requestedTuple: requestedTuple
        )
    }

    private func signatureData(
        payload: Data,
        signer: Curve25519.Signing.PrivateKey,
        keyID: String
    ) -> Data {
        let signature = try! signer.signature(for: payload).base64EncodedString()
        return Data(#"{"alg":"ed25519","key_id":"\#(keyID)","signature":"\#(signature)"}"#.utf8)
    }
}
