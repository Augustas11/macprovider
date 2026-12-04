import XCTest
import Darwin
import Combine
@testable import Malibu

final class ModelManagementTests: XCTestCase {
    func testRecommendationTargetIdentityIsCaseInsensitive() {
        XCTAssertTrue(ModelManagementStore.recommendationTargetIsCurrent(
            "Org/Model",
            currentModelID: "org/model"
        ))
        XCTAssertFalse(ModelManagementStore.recommendationTargetIsCurrent(
            "Org/Model",
            currentModelID: "org/Other"
        ))
    }

    func testRecommendationAdoptionRequiresActionableReadyRow() {
        let ready = MalibuModelRow(
            row: row(id: "Org/Model", state: "idle", weightsPresentLocally: true, fit: "fits"),
            currentModelID: "org/other",
            warmSwapAvailable: true
        )
        XCTAssertTrue(ModelManagementStore.recommendationTargetIsReadyForAdoption(
            "org/model",
            listState: .ready,
            rows: [ready]
        ))
        XCTAssertFalse(ModelManagementStore.recommendationTargetIsReadyForAdoption(
            "org/model",
            listState: .viewOnly,
            rows: [ready]
        ))

        let unavailable = MalibuModelRow(
            row: row(id: "Org/Model", state: "idle", weightsPresentLocally: false, fit: "fits"),
            currentModelID: "org/other",
            warmSwapAvailable: true
        )
        XCTAssertFalse(ModelManagementStore.recommendationTargetIsReadyForAdoption(
            "org/model",
            listState: .ready,
            rows: [unavailable]
        ))
    }

    func testCatalogValidationAllowsNoCurrentModel() throws {
        let document = MalibuModelsListDocument(
            schemaVersion: "models_list.v1",
            generatedAt: "2026-08-08T00:00:00Z",
            source: "control_socket",
            warmSwapAvailable: true,
            currentModelID: nil,
            rows: [row(id: "org/model", state: "idle", weightsPresentLocally: true, fit: "fits")]
        )

        XCTAssertNoThrow(try document.validated())
    }

    func testCatalogValidationAcceptsCLIResponseWithFractionalTimestamp() throws {
        let document = MalibuModelsListDocument(
            schemaVersion: "models_list.v1",
            generatedAt: ModelTestTimestamp.fractional,
            source: "control_socket",
            warmSwapAvailable: true,
            currentModelID: nil,
            rows: [row(id: "org/model", state: "idle", weightsPresentLocally: true, fit: "fits")]
        )

        XCTAssertNoThrow(try document.validated())
    }

    func testCatalogDecodeRejectsMissingNullableFields() throws {
        let json = """
        {"schema_version":"models_list.v1","generated_at":"2026-08-08T00:00:00Z","source":"control_socket","warm_swap_available":true,"current_model_id":null,"rows":[{"model_id":"org/model","display_id":"org/model","action_model_id":"org/model","state":"idle","weights_present_locally":true,"source":"status_response","estimated_gb":null}]}
        """

        XCTAssertThrowsError(try JSONDecoder().decode(MalibuModelsListDocument.self, from: Data(json.utf8)))
    }

    func testCatalogEconomicsValidationAcceptsTrustedCoordinatorRows() throws {
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [trustedEconomicsRowJSON()]).utf8)
        )

        XCTAssertNoThrow(try document.validated(now: ModelTestTimestamp.date))
        let mapped = try XCTUnwrap(MalibuModelRow(
            economics: document.rows[0],
            currentModelID: "other/model",
            warmSwapAvailable: true
        ))
        XCTAssertEqual(mapped.category, .networkCatalog)
        XCTAssertEqual(mapped.providerCompletionPayoutUSDPerMillionTokens, 0.36)
        XCTAssertEqual(mapped.demandRank, 7)
        XCTAssertEqual(mapped.action, .none)
    }

    func testCatalogEconomicsShowsLocalDefaultBYOMRowsWithWireVerdict() throws {
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [localOnlyBYOMRowJSON()]).utf8)
        )
        let validated = try document.validated(now: ModelTestTimestamp.date)

        let mapped = try XCTUnwrap(MalibuModelRow(
            economics: validated.rows[0],
            currentModelID: "other/model",
            warmSwapAvailable: true
        ))
        XCTAssertEqual(mapped.earningVerdict, "Local only — not offered to the network")
        XCTAssertEqual(mapped.earningDisclosure, "Local only — not offered to the network, so it isn't earning.")
        XCTAssertEqual(mapped.admissionStateLabel, "Local only")
        XCTAssertEqual(mapped.action, .none)
    }

    @MainActor
    func testBYOMActivationRunsEvaluateDryRunAndTypedOffer() async throws {
        let timestamp = Self.recentTimestamp()
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [
                        localOnlyBYOMRowJSON(evaluateAction: availableActionJSON(kind: "evaluate_model", timeout: 10, requiresConfirmation: false)),
                    ],
                    generatedAt: timestamp
                ),
                stderr: ""
            ),
            ModelCLIResult(
                exitCode: 0,
                stdout: Self.byomEvaluationJSON(candidateID: "local-candidate"),
                stderr: ""
            ),
            ModelCLIResult(
                exitCode: 0,
                stdout: Self.byomOfferDryRunJSON(candidateID: "local-candidate"),
                stderr: ""
            ),
            ModelCLIResult(
                exitCode: 0,
                stdout: Self.byomAdmissionStatusJSON(candidateID: "local-candidate"),
                stderr: ""
            ),
            ModelCLIResult(
                exitCode: 0,
                stdout: Self.byomAdmissionStatusJSON(candidateID: "local-candidate"),
                stderr: ""
            ),
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [
                        localOnlyBYOMRowJSON(evaluateAction: availableActionJSON(kind: "evaluate_model", timeout: 10, requiresConfirmation: false)),
                    ],
                    generatedAt: timestamp
                ),
                stderr: ""
            ),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.byomActivation.\(UUID().uuidString)")!
        )
        await store.refresh(
            currentModelID: "other/model",
            peer: peer(for: [MalibuModelCapabilityManifest.readySwitch, MalibuModelCapabilityManifest.catalogEconomics])
        )
        XCTAssertEqual(store.rows.count, 1)
        let row = try XCTUnwrap(store.rows.first { $0.id == "local-candidate" })

        await store.activate(row)

        let configPath = cli.invocations[0][4]
        XCTAssertEqual(cli.invocations[1], ["models", "evaluate", "local-candidate", "--json", "--config", configPath])
        XCTAssertEqual(cli.invocations[2], ["models", "offer", "local-candidate", "--dry-run", "--json", "--config", configPath])
        XCTAssertEqual(cli.invocations[3], ["models", "offer", "local-candidate", "--yes", "--json", "--config", configPath])
        XCTAssertFalse(cli.invocations[3].contains("--evaluation-digest-sha256"))
        XCTAssertEqual(cli.invocations[4], ["models", "admission", "status", "local-candidate", "--json", "--config", configPath])
        XCTAssertEqual(cli.invocations[5].prefix(5), ["models", "catalog-economics", "--json", "--config", configPath])
        XCTAssertEqual(Array(cli.invocations[5].dropLast(2)), ["models", "catalog-economics", "--json", "--config", configPath])
    }

    @MainActor
    func testBYOMActivationRejectsPartialOrMismatchedCandidateJSON() async throws {
        let timestamp = Self.recentTimestamp()
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [
                        localOnlyBYOMRowJSON(evaluateAction: availableActionJSON(kind: "evaluate_model", timeout: 10, requiresConfirmation: false)),
                    ],
                    generatedAt: timestamp
                ),
                stderr: ""
            ),
            ModelCLIResult(
                exitCode: 0,
                stdout: #"{"schema":"provider_byom_evaluation.v1","candidate_id":"local-candidate"}"#,
                stderr: ""
            ),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.byomActivationStrict.\(UUID().uuidString)")!
        )
        await store.refresh(
            currentModelID: "other/model",
            peer: peer(for: [MalibuModelCapabilityManifest.readySwitch, MalibuModelCapabilityManifest.catalogEconomics])
        )
        let row = try XCTUnwrap(store.rows.first { $0.id == "local-candidate" })

        await store.activate(row)

        XCTAssertEqual(cli.invocations.count, 3)
        XCTAssertEqual(cli.invocations[2].prefix(3), ["models", "offer", "local-candidate"])
        guard case .failed = store.operation else {
            return XCTFail("expected activation to fail closed on partial evaluation JSON")
        }
        XCTAssertEqual(store.history.last?.outcome, "failed")
    }

    @MainActor
    func testBYOMActivationRejectsMismatchedCandidateBindingsAtEveryBoundary() async throws {
        let timestamp = Self.recentTimestamp()
        let economics = ModelCLIResult(
            exitCode: 0,
            stdout: catalogEconomicsJSON(
                rows: [
                    localOnlyBYOMRowJSON(evaluateAction: availableActionJSON(kind: "evaluate_model", timeout: 10, requiresConfirmation: false)),
                ],
                generatedAt: timestamp
            ),
            stderr: ""
        )
        let localEvaluation = ModelCLIResult(
            exitCode: 0,
            stdout: Self.byomEvaluationJSON(candidateID: "local-candidate"),
            stderr: ""
        )
        let localDryRun = ModelCLIResult(
            exitCode: 0,
            stdout: Self.byomOfferDryRunJSON(candidateID: "local-candidate"),
            stderr: ""
        )
        let localStatus = ModelCLIResult(
            exitCode: 0,
            stdout: Self.byomAdmissionStatusJSON(candidateID: "local-candidate"),
            stderr: ""
        )
        let otherEvaluation = ModelCLIResult(
            exitCode: 0,
            stdout: Self.byomEvaluationJSON(candidateID: "other-candidate"),
            stderr: ""
        )
        let otherDryRun = ModelCLIResult(
            exitCode: 0,
            stdout: Self.byomOfferDryRunJSON(candidateID: "other-candidate"),
            stderr: ""
        )
        let otherStatus = ModelCLIResult(
            exitCode: 0,
            stdout: Self.byomAdmissionStatusJSON(candidateID: "other-candidate"),
            stderr: ""
        )
        let cases: [(name: String, results: [ModelCLIResult], expectedInvocations: Int)] = [
            ("evaluation", [economics, otherEvaluation, localDryRun], 3),
            ("dry-run", [economics, localEvaluation, otherDryRun], 3),
            ("offer-result", [economics, localEvaluation, localDryRun, otherStatus], 4),
            ("refreshed-status", [economics, localEvaluation, localDryRun, localStatus, otherStatus], 5),
        ]

        for (name, results, expectedInvocations) in cases {
            let cli = FakeModelCLI(results: results)
            let store = ModelManagementStore(
                cli: cli,
                paths: testProviderPaths(),
                defaults: UserDefaults(suiteName: "ModelManagementTests.byomBinding.\(name).\(UUID().uuidString)")!
            )
            await store.refresh(
                currentModelID: "other/model",
                peer: peer(for: [MalibuModelCapabilityManifest.readySwitch, MalibuModelCapabilityManifest.catalogEconomics])
            )
            let row = try XCTUnwrap(store.rows.first { $0.id == "local-candidate" }, name)

            await store.activate(row)

            XCTAssertEqual(cli.invocations.count, expectedInvocations, name)
            guard case .failed = store.operation else {
                XCTFail("expected \(name) to fail closed on a mismatched candidate id")
                continue
            }
            XCTAssertEqual(store.history.last?.outcome, "failed", name)
        }
    }

    @MainActor
    func testBYOMActivationRejectsAmbiguousOrNonClosedEvaluationJSON() async throws {
        let timestamp = Self.recentTimestamp()
        let validEvaluation = Self.byomEvaluationJSON(candidateID: "local-candidate")
        let mutations: [(name: String, evaluation: String)] = [
            (
                "duplicate-key",
                validEvaluation.replacingOccurrences(
                    of: #""candidate_id":"local-candidate""#,
                    with: #""candidate_id":"local-candidate","candidate_id":"other-candidate""#
                )
            ),
            (
                "unknown-capability-field",
                validEvaluation.replacingOccurrences(
                    of: #""reason_code":null}},"fit_estimate_source""#,
                    with: #""reason_code":null,"operator_secret":"x"}},"fit_estimate_source""#
                )
            ),
            (
                "unknown-mutation-field",
                validEvaluation.replacingOccurrences(
                    of: #""coordinator_state_mutated":false"#,
                    with: #""coordinator_state_mutated":false,"operator_secret":true"#
                )
            ),
            (
                "state-mutating-evaluation",
                validEvaluation.replacingOccurrences(
                    of: #""coordinator_state_mutated":false"#,
                    with: #""coordinator_state_mutated":true"#
                )
            ),
        ]

        for (name, evaluation) in mutations {
            let cli = FakeModelCLI(results: [
                ModelCLIResult(
                    exitCode: 0,
                    stdout: catalogEconomicsJSON(
                        rows: [
                            localOnlyBYOMRowJSON(evaluateAction: availableActionJSON(kind: "evaluate_model", timeout: 10, requiresConfirmation: false)),
                        ],
                        generatedAt: timestamp
                    ),
                    stderr: ""
                ),
                ModelCLIResult(exitCode: 0, stdout: evaluation, stderr: ""),
                ModelCLIResult(exitCode: 0, stdout: Self.byomOfferDryRunJSON(candidateID: "local-candidate"), stderr: ""),
            ])
            let store = ModelManagementStore(
                cli: cli,
                paths: testProviderPaths(),
                defaults: UserDefaults(suiteName: "ModelManagementTests.byomStrict.\(name).\(UUID().uuidString)")!
            )
            await store.refresh(
                currentModelID: "other/model",
                peer: peer(for: [MalibuModelCapabilityManifest.readySwitch, MalibuModelCapabilityManifest.catalogEconomics])
            )
            let row = try XCTUnwrap(store.rows.first { $0.id == "local-candidate" }, name)

            await store.activate(row)

            XCTAssertEqual(cli.invocations.count, 3, name)
            guard case .failed = store.operation else {
                XCTFail("expected \(name) to fail closed")
                continue
            }
            XCTAssertEqual(store.history.last?.outcome, "failed", name)
        }
    }

    func testBYOMEvaluationDecodesRealCLIShapeWithoutDigestKey() throws {
        // Regression: the CLI's provider_byom_evaluation.v1 payload never carries
        // evaluation_digest_sha256 (a SPEC-047 offer-package field). The consumer
        // must decode and validate real CLI output that omits it.
        let document = try JSONDecoder().decode(
            MalibuBYOMEvaluationDocument.self,
            from: Data(Self.byomEvaluationJSON(candidateID: "local-candidate").utf8)
        )
        XCTAssertNoThrow(try document.validated(expectedCandidateID: "local-candidate"))
    }

    func testCatalogEconomicsRejectsNullActionModelIDWithAvailableAction() throws {
        // SPEC-044-R006: a row with a null action_model_id has no addressable
        // model and MUST carry no live action. A null-id row that exposes an
        // AVAILABLE action is malformed. validated() checks only the envelope, so
        // the fail-closed boundary is per-row in rowsForMalibu: validate(row:)
        // rejects the malformed row and it is DEMOTED to the unsupported variant
        // — never surviving as a live/earning row that relies on UI-side button
        // suppression.
        let rowJSON = trustedEconomicsRowJSON(
            evaluateAction: availableActionJSON(kind: "evaluate_model", timeout: 10, requiresConfirmation: false)
        ).replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":null"#)
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [rowJSON]).utf8)
        )
        let validated = try document.validated(now: ModelTestTimestamp.date)
        let rows = validated.rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
        // No mapped row is actionable or earning.
        XCTAssertFalse(rows.contains { $0.action == .evaluate || $0.action == .switchModel })
        XCTAssertFalse(rows.contains { $0.earningPathClass == "settlement_capable" })
        XCTAssertFalse(rows.contains { $0.providerPromptPayoutUSDPerMillionTokens != nil })
        XCTAssertFalse(rows.contains { $0.providerCompletionPayoutUSDPerMillionTokens != nil })
        // The malformed row is demoted, not mapped intact: economics blanked.
        let mapped = try XCTUnwrap(rows.first)
        XCTAssertEqual(mapped.action, .none)
        XCTAssertNil(mapped.earningPathClass)
        XCTAssertEqual(mapped.economicsState, "blocked")
    }

    func testCatalogEconomicsAcceptsConformantNullActionModelIDRow() throws {
        // The real CLI catalog-only row (makeCatalogOnlyRow) has action_model_id
        // == null, disabled_reason "no_cli_transaction_available", and every
        // action unavailable (null transaction fields + a nonempty reason). It is
        // VALID and maps via the economics path to a non-actionable, non-earning
        // row — it must NOT be demoted to unsupported. This also proves FIX B:
        // without "no_cli_transaction_available" in closedDisabledReasons,
        // validate(row:) would reject the row and it would be demoted
        // (earningPathClass blanked to nil).
        let rowJSON = localOnlyBYOMRowJSON()
            .replacingOccurrences(of: #""action_model_id":"local-candidate""#, with: #""action_model_id":null"#)
            .replacingOccurrences(of: #""runtime_state":"ready""#, with: #""runtime_state":"catalog""#)
            .replacingOccurrences(of: #""disabled_reason":"local_inventory_only""#, with: #""disabled_reason":"no_cli_transaction_available""#)
            .replacingOccurrences(
                of: #""state":"local_only","source":"local_default""#,
                with: #""state":"not_offered","source":"local_default""#
            )
            .replacingOccurrences(of: #""state_label_key":"byom.local.local_only""#, with: #""state_label_key":"byom.local.not_offered""#)
            .replacingOccurrences(
                of: #""warning_codes":["admission_state_not_settlement_capable"]"#,
                with: #""warning_codes":["admission_state_not_settlement_capable","model_not_local","action_unavailable"]"#
            )
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [rowJSON]).utf8)
        )
        let validated = try document.validated(now: ModelTestTimestamp.date)
        let rows = validated.rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
        let mapped = try XCTUnwrap(rows.first)
        // Mapped via the economics path (NOT demoted): earningPathClass carries
        // the wire value and the row is not tagged projection_unsupported.
        XCTAssertNotNil(mapped.earningPathClass)
        XCTAssertFalse(mapped.warningCodes.contains("projection_unsupported"))
        // Non-actionable + non-earning.
        XCTAssertEqual(mapped.action, .none)
        XCTAssertNotEqual(mapped.earningPathClass, "settlement_capable")
        XCTAssertNil(mapped.providerPromptPayoutUSDPerMillionTokens)
        XCTAssertNil(mapped.providerCompletionPayoutUSDPerMillionTokens)
    }

    func testCatalogEconomicsAcceptsCoordinatorNotOfferedStateLabel() throws {
        // The coordinator emits state_label_key = "byom.admission." + state,
        // including for not_offered. A coordinator-sourced not_offered row whose
        // guidance carries "byom.admission.not_offered" must map via the economics
        // path (NOT be demoted) — the source-aware label check accepts it.
        let rowJSON = localOnlyBYOMRowJSON()
            .replacingOccurrences(
                of: #""state":"local_only","source":"local_default""#,
                with: #""state":"not_offered","source":"coordinator""#
            )
            .replacingOccurrences(
                of: #""state_label_key":"byom.local.local_only""#,
                with: #""state_label_key":"byom.admission.not_offered""#
            )
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [rowJSON]).utf8)
        )
        let validated = try document.validated(now: ModelTestTimestamp.date)
        XCTAssertEqual(validated.rows[0].admission.source, "coordinator")
        XCTAssertEqual(validated.rows[0].admission.state, "not_offered")
        XCTAssertEqual(validated.rows[0].providerGuidance.stateLabelKey, "byom.admission.not_offered")
        let rows = validated.rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
        let mapped = try XCTUnwrap(rows.first)
        // Mapped via the economics path: the coordinator guidance survives, so
        // earningPathClass is the wire value (not nil from demotion) and the row
        // is not tagged projection_unsupported.
        XCTAssertEqual(mapped.admissionState, "not_offered")
        XCTAssertEqual(mapped.earningPathClass, "local_inventory_only")
        XCTAssertFalse(mapped.warningCodes.contains("projection_unsupported"))
    }

    func testCatalogEconomicsRejectsLocalDefaultNotOfferedWithAdmissionPrefixLabel() throws {
        // A local_default not_offered row must use the "byom.local." prefix. A
        // local_default row carrying "byom.admission.not_offered" fails the
        // source-aware label check in validate(row:). validated() does not check
        // labels, so the fail-closed boundary is per-row: rowsForMalibu DEMOTES
        // the row to the unsupported, non-actionable/non-earning variant.
        let rowJSON = localOnlyBYOMRowJSON()
            .replacingOccurrences(of: #""state":"local_only""#, with: #""state":"not_offered""#)
            .replacingOccurrences(
                of: #""state_label_key":"byom.local.local_only""#,
                with: #""state_label_key":"byom.admission.not_offered""#
            )
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [rowJSON]).utf8)
        )
        let validated = try document.validated(now: ModelTestTimestamp.date)
        let rows = validated.rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
        let mapped = try XCTUnwrap(rows.first)
        // Demoted to unsupported: non-actionable, non-earning, economics blanked.
        XCTAssertEqual(mapped.action, .none)
        XCTAssertNil(mapped.earningPathClass)
        XCTAssertEqual(mapped.economicsState, "blocked")
        XCTAssertTrue(mapped.warningCodes.contains("projection_unsupported"))
        XCTAssertNil(mapped.providerPromptPayoutUSDPerMillionTokens)
    }

    func testBYOMEvaluationAcceptsRedactionWarningAndStaysNonEarning() throws {
        // SPEC-046-R007: optional-label redaction codes are non-blocking warnings;
        // the consumer must accept them and they must not confer an earning path.
        let evaluationJSON = Self.byomEvaluationJSON(candidateID: "local-candidate")
            .replacingOccurrences(of: #""warnings":[]"#, with: #""warnings":["model_reference_redacted"]"#)
        let document = try JSONDecoder().decode(
            MalibuBYOMEvaluationDocument.self,
            from: Data(evaluationJSON.utf8)
        )
        XCTAssertNoThrow(try document.validated(expectedCandidateID: "local-candidate"))
        XCTAssertEqual(document.warnings, ["model_reference_redacted"])
        XCTAssertNotEqual(document.providerGuidance.earningPathClass, "settlement_capable")
    }

    func testCatalogEconomicsRowAcceptsRedactionWarningAndStaysNonEarning() throws {
        // SPEC-046-R007 redaction codes must not block admission and must not make
        // a catalog-economics row settlement-capable/earning.
        let rowJSON = localOnlyBYOMRowJSON().replacingOccurrences(
            of: #""warning_codes":["admission_state_not_settlement_capable"]"#,
            with: #""warning_codes":["admission_state_not_settlement_capable","capability_family_redacted"]"#
        )
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [rowJSON]).utf8)
        )
        let validated = try document.validated(now: ModelTestTimestamp.date)
        let mapped = try XCTUnwrap(MalibuModelRow(
            economics: validated.rows[0],
            currentModelID: "other/model",
            warmSwapAvailable: true
        ))
        XCTAssertNotEqual(mapped.earningPathClass, "settlement_capable")
        XCTAssertNil(mapped.providerCompletionPayoutUSDPerMillionTokens)
    }

    func testCatalogEconomicsRejectsDuplicateCanonicalRowIdentity() throws {
        // SPEC-044-R005: the projection MUST contain no duplicate canonical row
        // identity, and a duplicate makes the ENTIRE projection malformed —
        // validated() rejects the whole document (not per-row demotion).
        // Duplicate candidate identity: two rows share action_model_id even with
        // distinct model_keys — the identity keys on (candidate, action_model_id).
        let candidateRowA = trustedEconomicsRowJSON()
        let candidateRowB = trustedEconomicsRowJSON()
            .replacingOccurrences(of: #""model_key":"qwen3-8b""#, with: #""model_key":"qwen3-8b-alt""#)
        let duplicateCandidate = catalogEconomicsJSON(rows: [candidateRowA, candidateRowB])
        XCTAssertThrowsError(try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(duplicateCandidate.utf8)
        ).validated(now: ModelTestTimestamp.date))

        // Duplicate catalog identity: two null-action rows share model_key.
        let catalogRow = localOnlyBYOMRowJSON()
            .replacingOccurrences(of: #""action_model_id":"local-candidate""#, with: #""action_model_id":null"#)
        let duplicateCatalog = catalogEconomicsJSON(rows: [catalogRow, catalogRow])
        XCTAssertThrowsError(try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(duplicateCatalog.utf8)
        ).validated(now: ModelTestTimestamp.date))
    }

    func testCatalogEconomicsAcceptsDistinctCanonicalRowIdentities() throws {
        // Two rows with distinct canonical identities are a valid projection.
        let rowA = trustedEconomicsRowJSON()
        let rowB = trustedEconomicsRowJSON()
            .replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":"candidate-other""#)
            .replacingOccurrences(of: #""model_key":"qwen3-8b""#, with: #""model_key":"other-8b""#)
        let document = catalogEconomicsJSON(rows: [rowA, rowB])
        XCTAssertNoThrow(try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(document.utf8)
        ).validated(now: ModelTestTimestamp.date))
    }

    func testCatalogEconomicsDecodeRejectsUnsupportedEnvelopeKeys() throws {
        let json = catalogEconomicsJSON(rows: [trustedEconomicsRowJSON()])
            .replacingOccurrences(of: #""schema":"model_catalog_economics.v1""#, with: #""schema":"model_catalog_economics.v1","provider_secret_path":"/private/tmp/key""#)

        XCTAssertThrowsError(try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(json.utf8)
        ))
    }

    func testCatalogEconomicsFailsClosedOnAnyMalformedRow() throws {
        // A projection containing ANY malformed row must fail the WHOLE decode
        // (fail-closed / closed-schema), never quarantine the bad row and still
        // render trusted rates from the rest.
        let missingNullable = trustedEconomicsRowJSON()
            .replacingOccurrences(of: #","disabled_reason":null"#, with: "")
        XCTAssertThrowsError(try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [
                missingNullable,
                trustedEconomicsRowJSON(),
            ]).utf8)
        ))

        let unknownKey = trustedEconomicsRowJSON()
            .replacingOccurrences(of: #""model_key":"qwen3-8b""#, with: #""model_key":"qwen3-8b","provider_secret_path":"/private/tmp/key""#)
        XCTAssertThrowsError(try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [
                unknownKey,
                trustedEconomicsRowJSON(),
            ]).utf8)
        ))
    }

    // A row that fails row-level validation is demoted to a non-economics
    // (blocked) row by rowsForMalibu — no provider payout is shown — rather than
    // rendering trusted rates. Returns the rendered provider payout for the row
    // (nil when the row was demoted / shows no economics).
    private func renderedProviderPayout(forRow rowJSON: String) throws -> Double? {
        let rows = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [rowJSON]).utf8)
        )
        .rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
        return rows.first?.providerCompletionPayoutUSDPerMillionTokens ?? nil
    }

    func testCatalogEconomicsRequiresNonEarningDisclosureForNonSettlementTrustedRow() throws {
        // A catalog_priced (non-settlement) trusted row that OMITS the non-earning
        // warning is demoted (no rates shown) — the "No provider credit yet"
        // disclosure must not depend on a possibly-omitted CLI warning.
        XCTAssertNil(try renderedProviderPayout(forRow: trustedEconomicsRowJSON(warningCodesJSON: "[]")))
        // With the warning present, the non-settlement row shows economics.
        XCTAssertNotNil(try renderedProviderPayout(forRow: trustedEconomicsRowJSON()))
        // A settlement_capable row that CONTRADICTORILY carries the non-settlement
        // warning is demoted; without it, it shows economics.
        XCTAssertNil(try renderedProviderPayout(
            forRow: trustedEconomicsRowJSON(admissionState: "settlement_capable", settlementCapable: true)
        ))
        XCTAssertNotNil(try renderedProviderPayout(
            forRow: trustedEconomicsRowJSON(admissionState: "settlement_capable", settlementCapable: true, warningCodesJSON: "[]")
        ))
    }

    func testCatalogEconomicsRejectsActionDescriptorReasonMismatch() throws {
        // An unavailable action with no reason demotes the row (no economics).
        let unavailableNoReason = #"{"available":false,"requires_confirmation":false,"transaction_kind":null,"transaction_id":null,"action_timeout_seconds":null,"estimated_bytes":null,"unavailable_reason":null}"#
        XCTAssertNil(try renderedProviderPayout(forRow: trustedEconomicsRowJSON(switchAction: unavailableNoReason)))
        // An available action carrying an unavailable reason likewise demotes it.
        let availableWithReason = #"{"available":true,"requires_confirmation":true,"transaction_kind":"switch_model","transaction_id":"c23c5d4c-3e4f-47ac-b72d-7f8f172747a0","action_timeout_seconds":20,"estimated_bytes":null,"unavailable_reason":"action_unavailable"}"#
        XCTAssertNil(try renderedProviderPayout(forRow: trustedEconomicsRowJSON(switchAction: availableWithReason)))
    }

    @MainActor
    func testCatalogProjectionRejectsStaleReplyFromOlderProcess() async throws {
        let switchAction = availableActionJSON(kind: "switch_model", timeout: 20)
        let newer = catalogEconomicsJSON(
            rows: [trustedEconomicsRowJSON(switchAction: switchAction)],
            generatedAt: Self.timestamp(offset: -10)
        )
        // A late reply from an OLDER CLI process: different process_launch_id and
        // an earlier generated_at, carrying no rows.
        let olderProcess = catalogEconomicsJSON(rows: [], generatedAt: Self.timestamp(offset: -120))
            .replacingOccurrences(
                of: "c13c5d4c-3e4f-47ac-b72d-7f8f172747a0",
                with: "a1111111-2222-3333-4444-555555555555"
            )
        let cli = FakeModelCLI(results: [
            ModelCLIResult(exitCode: 0, stdout: newer, stderr: ""),
            ModelCLIResult(exitCode: 0, stdout: olderProcess, stderr: ""),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.staleProcess.\(UUID().uuidString)")!
        )
        let peer = peer(for: [
            MalibuModelCapabilityManifest.catalogEconomics,
            MalibuModelCapabilityManifest.readySwitch,
        ])
        await store.refresh(currentModelID: "other/model", peer: peer)
        let firstRows = store.rows.map(\.id)
        XCTAssertFalse(firstRows.isEmpty)

        await store.refresh(currentModelID: "other/model", peer: peer)
        // The older-process reply must be rejected; the newer accepted rows stay,
        // rather than being cleared by the stale empty projection.
        XCTAssertEqual(store.rows.map(\.id), firstRows)
    }

    func testCatalogEconomicsRejectsDuplicateJSONKeys() throws {
        XCTAssertThrowsError(try MalibuStrictJSON.rejectDuplicateKeys(Data(#"{"a":1,"a":2}"#.utf8)))
        XCTAssertThrowsError(try MalibuStrictJSON.rejectDuplicateKeys(Data(#"{"x":{"k":1,"k":2}}"#.utf8)))
        XCTAssertNoThrow(try MalibuStrictJSON.rejectDuplicateKeys(Data(#"{"a":1,"b":2}"#.utf8)))
    }

    func testCatalogEconomicsRowCarriesVerifiedCatalogIdentity() throws {
        let rows = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [trustedEconomicsRowJSON()]).utf8)
        )
        .validated(now: ModelTestTimestamp.date)
        .rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
        // The coordinator-verified catalog identity (model_key) is carried
        // separately from the provider-reported display name.
        XCTAssertEqual(rows.first?.catalogVerifiedModelKey, "qwen3-8b")
        XCTAssertEqual(rows.first?.displayID, "mlx-community/Qwen3-8B-4bit")
    }

    func testSwitchableCatalogPricedRowStillShowsNonEarningDisclosure() throws {
        // A switchable catalog_priced (non-settlement) row shows rates AND is
        // actionable, but must ALSO carry the non-earning disclosure — the caveat
        // cannot be dropped just because the row is .switchModel / not blocked.
        let switchAction = availableActionJSON(kind: "switch_model", timeout: 20)
        let switchable = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [trustedEconomicsRowJSON(switchAction: switchAction)]).utf8)
        )
        .rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
        let row = try XCTUnwrap(switchable.first)
        XCTAssertEqual(row.action, .switchModel)
        XCTAssertNotNil(row.providerCompletionPayoutUSDPerMillionTokens)
        XCTAssertNotNil(row.nonEarningDisclosure)

        // A settlement_capable row shows rates but carries NO non-earning caveat.
        let settlement = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [
                trustedEconomicsRowJSON(admissionState: "settlement_capable", settlementCapable: true, warningCodesJSON: "[]")
            ]).utf8)
        )
        .rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
        XCTAssertNotNil(settlement.first?.providerCompletionPayoutUSDPerMillionTokens)
        XCTAssertNil(settlement.first?.nonEarningDisclosure)
    }

    func testCatalogPricedEconomicsAccessibilityLabelVoicesRatesWithFullDisclosure() throws {
        // #1381 Part C (VoiceOver): a screen-reader user must hear the
        // catalog_priced rates AND the non-earning caveat as one announcement --
        // the caveat can never be dropped from the accessibility label when the
        // rates are voiced. The view applies row.economicsAccessibilityLabel as a
        // single accessibility element (children ignored), so this pins exactly
        // what VoiceOver reads for a non-settlement priced row.
        let switchAction = availableActionJSON(kind: "switch_model", timeout: 20)
        let rows = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [trustedEconomicsRowJSON(switchAction: switchAction)]).utf8)
        )
        .rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
        let row = try XCTUnwrap(rows.first)
        let label = try XCTUnwrap(
            row.economicsAccessibilityLabel,
            "a catalog_priced row that shows rates must expose a VoiceOver economics label"
        )
        // The rates are voiced (decimal separator is locale-dependent, so match
        // the locale-independent phrasing, not a hard-coded "0.36") ...
        XCTAssertTrue(label.contains("Provider share rate: completion"), "label must voice the completion rate: \(label)")
        XCTAssertTrue(label.contains("Provider share rate: prompt"), "label must voice the prompt rate: \(label)")
        XCTAssertTrue(label.contains("per 1M tokens."), "label must voice the rate unit: \(label)")
        // The visible rate rows and the VoiceOver label share one source: every
        // visible rate line is present, verbatim, in the announcement.
        XCTAssertFalse(row.economicsRateLines.isEmpty, "a priced row must have visible rate lines")
        for rateLine in row.economicsRateLines {
            XCTAssertTrue(label.contains(rateLine), "VoiceOver label must include visible rate line '\(rateLine)': \(label)")
        }
        // ... and the FULL non-earning disclosure, verbatim, together with them.
        let disclosure = "No provider credit yet; catalog and receipt checks are still required."
        XCTAssertTrue(label.contains(disclosure), "VoiceOver label must include the full non-earning disclosure: \(label)")
        XCTAssertEqual(row.nonEarningDisclosure, disclosure, "the disclosure text drifted from the fixture")
        // The announcement is EXACTLY the visible rate lines in order followed by
        // the caveat last -- so any regression that interleaved or reordered them
        // (e.g. completion, caveat, prompt) fails, not just one that moved it
        // before the first rate.
        let expected = (row.economicsRateLines + [disclosure]).joined(separator: " ")
        XCTAssertEqual(label, expected, "VoiceOver announcement must be the rate lines in order followed by the caveat")
    }

    func testSettlementCapableEconomicsAccessibilityLabelHasRatesWithoutDisclosure() throws {
        // The settlement_capable counterpart voices its rates but carries NO
        // non-earning caveat -- the caveat is specific to non-settlement rows.
        let rows = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [
                trustedEconomicsRowJSON(admissionState: "settlement_capable", settlementCapable: true, warningCodesJSON: "[]")
            ]).utf8)
        )
        .rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
        let row = try XCTUnwrap(rows.first)
        let label = try XCTUnwrap(row.economicsAccessibilityLabel)
        XCTAssertTrue(label.contains("Provider share rate: completion"), "label must voice the completion rate: \(label)")
        XCTAssertFalse(label.contains("No provider credit yet"), "settlement_capable must NOT carry the non-earning caveat: \(label)")
        XCTAssertNil(row.nonEarningDisclosure)
    }

    func testCatalogEconomicsDegradesUnsafeActionDescriptor() throws {
        let unsafeAction = availableActionJSON(kind: "switch_model", timeout: 20, requiresConfirmation: false)
        let json = trustedEconomicsRowJSON(switchAction: unsafeAction)
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [json]).utf8)
        )

        let row = try XCTUnwrap(document.validated(now: ModelTestTimestamp.date)
            .rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
            .first)
        XCTAssertEqual(row.category, .blocked)
        XCTAssertEqual(row.action, .none)
        XCTAssertNil(row.providerCompletionPayoutUSDPerMillionTokens)
    }

    func testCatalogEconomicsDegradesRowsWithStrongerRateSourceThanProjection() throws {
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(
                rows: [trustedEconomicsRowJSON()],
                rateCardSource: "static_signed"
            ).utf8)
        )

        let row = try XCTUnwrap(document.validated(now: ModelTestTimestamp.date)
            .rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
            .first)
        XCTAssertEqual(row.category, .blocked)
        XCTAssertEqual(row.action, .none)
        XCTAssertNil(row.providerCompletionPayoutUSDPerMillionTokens)
    }

    func testCatalogEconomicsDegradesTrustedRowsWithBlockingWarningsOrStaleAdmission() throws {
        let staleAdmission = "2026-08-01T00:00:00Z"
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [
                trustedEconomicsRowJSON(warningCodesJSON: #"["feed_stale"]"#),
                trustedEconomicsRowJSON(stateObservedAt: staleAdmission)
                    .replacingOccurrences(of: #""model_key":"qwen3-8b""#, with: #""model_key":"qwen3-8b-stale""#)
                    .replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":"candidate-qwen-stale""#),
            ]).utf8)
        )

        let rows = try document.validated(now: ModelTestTimestamp.date)
            .rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.category == .blocked })
        XCTAssertTrue(rows.allSatisfy { $0.action == .none })
        XCTAssertTrue(rows.allSatisfy { $0.providerCompletionPayoutUSDPerMillionTokens == nil })
    }

    func testCatalogEconomicsDegradesProjectionLevelTrustWarnings() throws {
        let action = availableActionJSON(kind: "switch_model", timeout: 20)
        let json = catalogEconomicsJSON(rows: [
            trustedEconomicsRowJSON(switchAction: action),
        ])
            .replacingOccurrences(of: #""warnings":[]"#, with: #""warnings":["projection_unavailable"]"#)
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(json.utf8)
        )

        let row = try XCTUnwrap(document.validated(now: ModelTestTimestamp.date)
            .rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
            .first)
        XCTAssertEqual(row.category, .blocked)
        XCTAssertEqual(row.action, .none)
        XCTAssertNil(row.providerCompletionPayoutUSDPerMillionTokens)
    }

    func testCatalogEconomicsDegradesContradictorySwitchableRows() throws {
        let action = availableActionJSON(kind: "switch_model", timeout: 20)
        let blockedRuntime = trustedEconomicsRowJSON(switchAction: action)
            .replacingOccurrences(of: #""runtime_state":"catalog""#, with: #""runtime_state":"blocked""#)
        let blockingWarning = trustedEconomicsRowJSON(
            switchAction: action,
            warningCodesJSON: #"["model_not_supported"]"#
        )
            .replacingOccurrences(of: "mlx-community/Qwen3-8B-4bit", with: "mlx-community/Warning-Blocked-4bit")
            .replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":"warning-blocked""#)
        let disabledReason = trustedEconomicsRowJSON(switchAction: action)
            .replacingOccurrences(of: "mlx-community/Qwen3-8B-4bit", with: "mlx-community/Disabled-Blocked-4bit")
            .replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":"disabled-blocked""#)
            .replacingOccurrences(of: #""disabled_reason":null"#, with: #""disabled_reason":"model_not_supported""#)
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [
                blockedRuntime,
                blockingWarning,
                disabledReason,
            ]).utf8)
        )

        let rows = try document.validated(now: ModelTestTimestamp.date)
            .rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows.allSatisfy { $0.category == .blocked })
        XCTAssertTrue(rows.allSatisfy { $0.action == .none })
        XCTAssertTrue(rows.allSatisfy { $0.providerCompletionPayoutUSDPerMillionTokens == nil })
    }

    func testCatalogEconomicsRejectsUnsafeProviderVisibleModelText() throws {
        let pathDisplay = trustedEconomicsRowJSON()
            .replacingOccurrences(of: #""display_model_id":"mlx-community/Qwen3-8B-4bit""#, with: #""display_model_id":"/private/tmp/will pay daily""#)
            .replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":"path-display""#)
        let bidiModel = trustedEconomicsRowJSON()
            .replacingOccurrences(of: #""served_model_id":"mlx-community/Qwen3-8B-4bit""#, with: #""served_model_id":"mlx-community/\u202Eevil""#)
            .replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":"bidi-model""#)
        let formatControlDisplay = trustedEconomicsRowJSON()
            .replacingOccurrences(of: "mlx-community/Qwen3-8B-4bit", with: "mlx-community/Hidden\\u200EText-4bit")
            .replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":"format-control""#)
        let rewardClaim = trustedEconomicsRowJSON()
            .replacingOccurrences(of: "mlx-community/Qwen3-8B-4bit", with: "mlx-community/up to higher-paying model")
            .replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":"reward-claim""#)
        let monthlyPayoutClaim = trustedEconomicsRowJSON()
            .replacingOccurrences(of: "mlx-community/Qwen3-8B-4bit", with: "mlx-community/potential earnings $20/month")
            .replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":"monthly-payout-claim""#)
        let dailyPayoutClaim = trustedEconomicsRowJSON()
            .replacingOccurrences(of: "mlx-community/Qwen3-8B-4bit", with: "mlx-community/$20/day")
            .replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":"daily-payout-claim""#)
        let usdHourlyClaim = trustedEconomicsRowJSON()
            .replacingOccurrences(of: "mlx-community/Qwen3-8B-4bit", with: "mlx-community/USD 20 per hour")
            .replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":"usd-hourly-claim""#)
        let dollarsWeeklyClaim = trustedEconomicsRowJSON()
            .replacingOccurrences(of: "mlx-community/Qwen3-8B-4bit", with: "mlx-community/earn 20 dollars every week")
            .replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":"dollars-weekly-claim""#)
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [
                pathDisplay,
                bidiModel,
                formatControlDisplay,
                rewardClaim,
                monthlyPayoutClaim,
                dailyPayoutClaim,
                usdHourlyClaim,
                dollarsWeeklyClaim,
            ]).utf8)
        )

        let rows = try document.validated(now: ModelTestTimestamp.date)
            .rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
        XCTAssertTrue(rows.isEmpty)
    }

    func testCatalogEconomicsSuppressesNonTrustedSwitchActionsAndRawDisabledReasons() throws {
        let action = availableActionJSON(kind: "switch_model", timeout: 20)
        let json = trustedEconomicsRowJSON(switchAction: action, economicsState: "fallback")
            .replacingOccurrences(of: #""disabled_reason":null"#, with: #""disabled_reason":"/private/tmp/provider-token will pay daily""#)
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [json]).utf8)
        )

        let row = try XCTUnwrap(document.validated(now: ModelTestTimestamp.date)
            .rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
            .first)
        XCTAssertEqual(row.category, .blocked)
        XCTAssertEqual(row.action, .none)
        XCTAssertFalse((row.blockReason ?? "").contains("/private"))
        XCTAssertFalse((row.blockReason ?? "").localizedCaseInsensitiveContains("will pay"))
    }

    @MainActor
    func testRefreshUsesCatalogEconomicsProjectionWhenAdvertised() async throws {
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: {
                    let timestamp = Self.recentTimestamp()
                    return catalogEconomicsJSON(rows: [
                        localOnlyBYOMRowJSON(evaluateAction: availableActionJSON(kind: "evaluate_model", timeout: 10, requiresConfirmation: false)),
                        trustedEconomicsRowJSON(
                            rateCardGeneratedAt: timestamp,
                            stateObservedAt: timestamp
                        ),
                    ], generatedAt: timestamp)
                }(),
                stderr: ""
            ),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.catalog.\(UUID().uuidString)")!
        )

        await store.refresh(currentModelID: "other/model", peer: peer(for: MalibuModelCapabilityManifest.catalogEconomics))

        XCTAssertEqual(cli.invocations.first?.prefix(3), ["models", "catalog-economics", "--json"])
        XCTAssertEqual(store.rows.map({ row in row.displayID }), ["mlx-community/Qwen3-8B-4bit", "local/byom"])
        XCTAssertEqual(store.rows.first?.category, .networkCatalog)
        XCTAssertFalse(store.statusLine.localizedCaseInsensitiveContains("discovery failure"))
    }

    @MainActor
    func testRefreshFallsBackToLegacyListWhenCatalogEconomicsCapabilityMissing() async throws {
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: """
                {"schema_version":"models_list.v1","generated_at":"2026-08-08T00:00:00Z","source":"control_socket","warm_swap_available":true,"current_model_id":"org/current","rows":[{"model_id":"org/current","display_id":"org/current","action_model_id":"org/current","state":"warm","weights_present_locally":true,"source":"status_response","fit":"fits","estimated_gb":4.0}]}
                """,
                stderr: ""
            ),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.legacy.\(UUID().uuidString)")!
        )

        await store.refresh(currentModelID: "org/current", peer: peer(for: MalibuModelCapabilityManifest.readySwitch))

        XCTAssertEqual(cli.invocations.first?.prefix(3), ["models", "list", "--json"])
        XCTAssertEqual(store.rows.first?.category, .current)
        XCTAssertEqual(store.listState, .ready)
    }

    @MainActor
    func testLegacyFallbackCancelsPreviousCatalogProjectionExpiry() async throws {
        let expiringAt = Self.timestamp(offset: -299.8)
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [trustedEconomicsRowJSON(
                        rateCardGeneratedAt: expiringAt,
                        stateObservedAt: expiringAt
                    )],
                    generatedAt: expiringAt
                ),
                stderr: ""
            ),
            ModelCLIResult(
                exitCode: 0,
                stdout: """
                {"schema_version":"models_list.v1","generated_at":"2026-08-08T00:00:00Z","source":"control_socket","warm_swap_available":true,"current_model_id":"org/current","rows":[{"model_id":"org/current","display_id":"org/current","action_model_id":"org/current","state":"warm","weights_present_locally":true,"source":"status_response","fit":"fits","estimated_gb":4.0}]}
                """,
                stderr: ""
            ),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.expiry.\(UUID().uuidString)")!
        )

        await store.refresh(currentModelID: "other/model", peer: peer(for: MalibuModelCapabilityManifest.catalogEconomics))
        XCTAssertFalse(store.rows.isEmpty)
        await store.refresh(currentModelID: "org/current", peer: peer(for: MalibuModelCapabilityManifest.readySwitch))
        try await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertEqual(store.rows.map({ row in row.displayID }), ["org/current"])
        XCTAssertEqual(store.listState, .ready)
        XCTAssertFalse(store.catalogProjectionRetryAvailable)
    }

    @MainActor
    func testEqualCatalogProjectionSequenceIsIgnored() async throws {
        let firstTimestamp = Self.recentTimestamp()
        let secondTimestamp = Self.recentTimestamp()
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [trustedEconomicsRowJSON(
                        rateCardGeneratedAt: firstTimestamp,
                        stateObservedAt: firstTimestamp
                    )],
                    generatedAt: firstTimestamp,
                    projectionSequence: 1
                ),
                stderr: ""
            ),
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [
                        trustedEconomicsRowJSON(
                            rateCardGeneratedAt: secondTimestamp,
                            stateObservedAt: secondTimestamp
                        )
                            .replacingOccurrences(of: "mlx-community/Qwen3-8B-4bit", with: "mlx-community/Other-Trusted-4bit")
                    ],
                    generatedAt: secondTimestamp,
                    projectionSequence: 1
                ),
                stderr: ""
            ),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.equalSequence.\(UUID().uuidString)")!
        )
        let peer = peer(for: MalibuModelCapabilityManifest.catalogEconomics)

        await store.refresh(currentModelID: "other/model", peer: peer)
        await store.refresh(currentModelID: "other/model", peer: peer)

        XCTAssertEqual(store.rows.map({ row in row.displayID }), ["mlx-community/Qwen3-8B-4bit"])
        XCTAssertEqual(store.listState, .viewOnly)
    }

    /// #2029 P1-19: a list read that never answers ends in a retryable
    /// "unavailable", never an endless "Checking".
    @MainActor
    func testHungListReadTimesOutToRetryableUnavailable() async throws {
        let cli = HangingModelCLI()
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.timeout.\(UUID().uuidString)")!
        )
        store.listCommandTimeoutSeconds = 0.2

        await store.refresh(currentModelID: "org/current", peer: peer(for: MalibuModelCapabilityManifest.catalogEconomics))

        XCTAssertTrue(cli.cancelled, "the hung subprocess is terminated")
        XCTAssertEqual(store.listState, .unavailable)
        XCTAssertTrue(store.catalogProjectionRetryAvailable)
        XCTAssertFalse(store.statusLine.contains("_"), store.statusLine)
    }

    @MainActor
    func testRefreshFallsBackToStaticCurrentStateWhenProjectionFails() async throws {
        let cli = FakeModelCLI(results: [
            ModelCLIResult(exitCode: 1, stdout: "", stderr: "boom"),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.failure.\(UUID().uuidString)")!
        )

        await store.refresh(currentModelID: "org/current", peer: peer(for: MalibuModelCapabilityManifest.catalogEconomics))

        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertEqual(store.currentModelID, "org/current")
        XCTAssertEqual(store.listState, .unavailable)
        XCTAssertTrue(store.catalogProjectionRetryAvailable)
        XCTAssertEqual(store.statusLine, "Model catalog unavailable right now. The current model remains visible from provider status.")
    }

    /// A refresh behind a still-fresh projection keeps it on screen: the
    /// list never drops to "Checking…" mid-refresh, a failed refresh keeps the
    /// rows with Retry, and the next good refresh clears the failure.
    @MainActor
    func testRefreshKeepsLastGoodProjectionAndRetriesWithoutFlapping() async throws {
        let first = Self.recentTimestamp()
        let third = Self.timestamp(offset: 3)
        let cli = FakeModelCLI(
            results: [
                ModelCLIResult(
                    exitCode: 0,
                    stdout: catalogEconomicsJSON(
                        rows: [trustedEconomicsRowJSON(rateCardGeneratedAt: first, stateObservedAt: first)],
                        generatedAt: first,
                        projectionSequence: 1
                    ),
                    stderr: ""
                ),
                ModelCLIResult(exitCode: 1, stdout: "", stderr: "coordinator slow"),
                ModelCLIResult(
                    exitCode: 0,
                    stdout: catalogEconomicsJSON(
                        rows: [trustedEconomicsRowJSON(rateCardGeneratedAt: third, stateObservedAt: third)],
                        generatedAt: third,
                        projectionSequence: 2
                    ),
                    stderr: ""
                ),
            ],
            returnDelaysNanoseconds: [nil, 300_000_000, nil]
        )
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.cachedProjection.\(UUID().uuidString)")!
        )
        let peer = peer(for: MalibuModelCapabilityManifest.catalogEconomics)
        var observed: [ModelManagementStore.ListState] = []
        let subscription = store.$listState.sink { observed.append($0) }
        defer { subscription.cancel() }

        await store.refresh(currentModelID: "other/model", peer: peer)
        let goodState = store.listState
        let goodRows = store.rows.map(\.displayID)
        XCTAssertNotEqual(goodState, .checking)
        XCTAssertNotEqual(goodState, .unavailable)
        XCTAssertTrue(store.hasUsableCatalogProjection)
        let afterFirst = observed.count

        let refresh = Task { await store.refresh(currentModelID: "other/model", peer: peer) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(store.listState, goodState, "the refresh runs behind the shown projection")
        XCTAssertEqual(store.rows.map(\.displayID), goodRows)
        await refresh.value

        XCTAssertEqual(store.listState, goodState, "a failed refresh keeps the last good projection")
        XCTAssertEqual(store.rows.map(\.displayID), goodRows)
        XCTAssertTrue(store.catalogRefreshFailed)
        XCTAssertTrue(store.catalogProjectionRetryAvailable, "Retry stays available")
        XCTAssertFalse(store.statusLine.contains("_"), store.statusLine)
        XCTAssertEqual(
            DashboardCopy.modelRowStatusLine(currentModelID: "other/model", listState: store.listState),
            DashboardCopy.modelRowStatusLine(currentModelID: "other/model", listState: goodState)
        )

        await store.refresh(currentModelID: "other/model", peer: peer)
        XCTAssertFalse(store.catalogRefreshFailed)
        XCTAssertFalse(store.catalogProjectionRetryAvailable)
        XCTAssertFalse(
            observed[afterFirst...].contains(where: { $0 == .checking || $0 == .unavailable }),
            "no Checking/unavailable flapping once a projection is shown: \(observed)"
        )
    }

    /// "Unavailable" needs a real failure AND no usable cached projection: an
    /// expired projection is not reused.
    @MainActor
    func testFailedRefreshAfterProjectionExpiryIsUnavailable() async throws {
        let expiringAt = Self.timestamp(offset: -299.8)
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [trustedEconomicsRowJSON(rateCardGeneratedAt: expiringAt, stateObservedAt: expiringAt)],
                    generatedAt: expiringAt
                ),
                stderr: ""
            ),
            ModelCLIResult(exitCode: 1, stdout: "", stderr: "boom"),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.cachedExpired.\(UUID().uuidString)")!
        )
        let peer = peer(for: MalibuModelCapabilityManifest.catalogEconomics)

        await store.refresh(currentModelID: "other/model", peer: peer)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertFalse(store.hasUsableCatalogProjection)
        await store.refresh(currentModelID: "other/model", peer: peer)

        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertEqual(store.listState, .unavailable)
        XCTAssertTrue(store.catalogProjectionRetryAvailable)
        XCTAssertEqual(store.statusLine, "Model catalog unavailable right now. The current model remains visible from provider status.")
    }

    /// A rejected (ordering-stale) reply is a failed refresh: a usable
    /// projection stays with the last-update notice and Retry.
    @MainActor
    func testRejectedProjectionKeepsUsableProjectionWithRetry() async throws {
        let first = Self.recentTimestamp()
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [trustedEconomicsRowJSON(rateCardGeneratedAt: first, stateObservedAt: first)],
                    generatedAt: first,
                    projectionSequence: 2
                ),
                stderr: ""
            ),
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [trustedEconomicsRowJSON(rateCardGeneratedAt: first, stateObservedAt: first)],
                    generatedAt: first,
                    projectionSequence: 1
                ),
                stderr: ""
            ),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.rejectedCached.\(UUID().uuidString)")!
        )
        let peer = peer(for: MalibuModelCapabilityManifest.catalogEconomics)
        await store.refresh(currentModelID: "other/model", peer: peer)
        let shown = store.rows.map(\.displayID)
        let state = store.listState

        await store.refresh(currentModelID: "other/model", peer: peer)

        XCTAssertEqual(store.rows.map(\.displayID), shown)
        XCTAssertEqual(store.listState, state)
        XCTAssertTrue(store.catalogRefreshFailed)
        XCTAssertTrue(store.catalogProjectionRetryAvailable)
    }

    /// Actions close at the freshness deadline itself, even before the expiry
    /// task has run (SPEC-044-R003).
    @MainActor
    func testCatalogActionsCloseAtTheFreshnessDeadlineBeforeExpiryRuns() async throws {
        let expiringAt = Self.timestamp(offset: -299.7)
        let action = availableActionJSON(kind: "switch_model", timeout: 20)
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [trustedEconomicsRowJSON(
                        switchAction: action,
                        rateCardGeneratedAt: expiringAt,
                        stateObservedAt: expiringAt
                    )],
                    generatedAt: expiringAt
                ),
                stderr: ""
            ),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.deadlineActions.\(UUID().uuidString)")!
        )
        await store.refresh(currentModelID: "other/model", peer: peer(for: [
            MalibuModelCapabilityManifest.catalogEconomics,
            MalibuModelCapabilityManifest.readySwitch,
        ]))
        XCTAssertTrue(store.canPerformModelAction)
        XCTAssertTrue(store.canPerformBYOMAction)

        // Block the main actor past the deadline so the expiry task cannot run.
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertFalse(store.rows.isEmpty, "the expiry task has not run yet")
        XCTAssertFalse(store.canPerformModelAction)
        XCTAssertFalse(store.canPerformBYOMAction)
        XCTAssertFalse(store.canAdoptRecommendation)
    }

    @MainActor
    func testCatalogReadTimeoutCoversTheCLIBound() {
        let store = ModelManagementStore(
            cli: FakeModelCLI(results: []),
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.timeoutBound.\(UUID().uuidString)")!
        )
        // CLI coordinator ceiling (5 s feeds + 3 s admission status) plus
        // loopback adapters and process launch; the old 10 s cut off a
        // healthy 14 s read and flapped the dashboard.
        XCTAssertGreaterThanOrEqual(store.listCommandTimeoutSeconds, 15)
    }

    @MainActor
    func testStatusDrivenRefreshSkipsARecentProjectionButRetryReads() async throws {
        func projection(_ sequence: UInt64) -> ModelCLIResult {
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [trustedEconomicsRowJSON()],
                    generatedAt: Self.timestamp(offset: -1),
                    projectionSequence: sequence
                ),
                stderr: ""
            )
        }
        let cli = FakeModelCLI(results: [projection(1), projection(2)])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.backgroundRefresh.\(UUID().uuidString)")!
        )
        let peer = peer(for: MalibuModelCapabilityManifest.catalogEconomics)

        await store.refresh(currentModelID: "other/model", peer: peer, background: true)
        XCTAssertEqual(cli.invocations.count, 1, "the first status observation reads the catalog")
        XCTAssertEqual(store.operation, .idle)

        await store.refresh(currentModelID: "other/model", peer: peer, background: true)
        XCTAssertEqual(cli.invocations.count, 1, "a status observation does not re-read a recent projection")
        XCTAssertEqual(store.operation, .idle, "model actions stay open")

        await store.refresh(currentModelID: "other/model", peer: peer)
        XCTAssertEqual(cli.invocations.count, 2, "Retry always reads")
    }

    @MainActor
    func testStatusDrivenRefreshAlsoWaitsAfterAFailedRefresh() async throws {
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(rows: [trustedEconomicsRowJSON()], generatedAt: Self.timestamp(offset: -1)),
                stderr: ""
            ),
            ModelCLIResult(exitCode: 1, stdout: "", stderr: "coordinator unavailable"),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.backgroundAfterFailure.\(UUID().uuidString)")!
        )
        let peer = peer(for: MalibuModelCapabilityManifest.catalogEconomics)
        await store.refresh(currentModelID: "other/model", peer: peer)
        await store.refresh(currentModelID: "other/model", peer: peer)
        XCTAssertTrue(store.catalogRefreshFailed)
        XCTAssertFalse(store.rows.isEmpty, "the last good projection stays")

        await store.refresh(currentModelID: "other/model", peer: peer, background: true)
        XCTAssertEqual(cli.invocations.count, 2, "status polling does not retry a failed refresh every 15 s")
        XCTAssertEqual(store.operation, .idle)
        XCTAssertTrue(store.catalogProjectionRetryAvailable, "Retry stays offered")
    }

    @MainActor
    func testSwitchReportsNotStartedWhenControlsAreNotReady() async throws {
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [trustedEconomicsRowJSON(switchAction: availableActionJSON(kind: "switch_model", timeout: 20))],
                    generatedAt: Self.timestamp(offset: -1)
                ),
                stderr: ""
            ),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.switchNotStarted.\(UUID().uuidString)")!
        )
        // No ready-switch capability: the row is listed but switching is closed.
        await store.refresh(currentModelID: "other/model", peer: peer(for: MalibuModelCapabilityManifest.catalogEconomics))
        let row = try XCTUnwrap(store.rows.first)
        XCTAssertFalse(store.canPerformModelAction)
        let invocationsBefore = cli.invocations.count

        let started = await store.switchTo(row)

        XCTAssertFalse(started, "the switch sheet must leave \"requested\" when nothing started")
        XCTAssertEqual(cli.invocations.count, invocationsBefore, "no switch command runs")
        XCTAssertEqual(store.operation, .idle)
    }

    @MainActor
    func testCatalogProjectionExpiryClearsRowsDuringRuntimeConflict() async throws {
        let expiringAt = Self.timestamp(offset: -299.8)
        let action = availableActionJSON(kind: "switch_model", timeout: 20)
        let transactionID = "c23c5d4c-3e4f-47ac-b72d-7f8f172747a0"
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [trustedEconomicsRowJSON(
                        switchAction: action,
                        rateCardGeneratedAt: expiringAt,
                        stateObservedAt: expiringAt
                    )],
                    generatedAt: expiringAt
                ),
                stderr: ""
            ),
            ModelCLIResult(
                exitCode: 0,
                stdout: """
                {"schema_version":"model_switch_event.v1","type":"accepted","transaction_id":"\(transactionID)","from_model_id":"other/model","target_model_id":"candidate-qwen","phase":"requested","elapsed_ms":1,"cancellable":false,"reason":null,"cooldown_seconds_remaining":null}
                {"schema_version":"model_switch_event.v1","type":"terminal","transaction_id":"\(transactionID)","from_model_id":"other/model","target_model_id":"candidate-qwen","phase":"loaded","elapsed_ms":2,"cancellable":false,"reason":null,"cooldown_seconds_remaining":null}
                """,
                stderr: ""
            ),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.expiryConflict.\(UUID().uuidString)")!
        )
        let peer = peer(for: [
            MalibuModelCapabilityManifest.catalogEconomics,
            MalibuModelCapabilityManifest.readySwitch,
        ])

        await store.refresh(currentModelID: "other/model", peer: peer)
        let row = try XCTUnwrap(store.rows.first)
        await store.switchTo(row)
        await store.refresh(currentModelID: "unexpected/model", peer: peer)
        try await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertEqual(store.listState, .unavailable)
        if case .runtimeConflict(expected: "candidate-qwen", observed: "unexpected/model") = store.operation {
        } else {
            XCTFail("Expected runtime conflict to remain after projection expiry, got \(store.operation)")
        }
        XCTAssertEqual(store.statusLine, "Model catalog unavailable right now. The current model remains visible from provider status.")
    }

    @MainActor
    func testCatalogProjectionExpiryClearsRowsDuringReconciliation() async throws {
        let expiringAt = Self.timestamp(offset: -299.8)
        let action = availableActionJSON(kind: "switch_model", timeout: 20)
        let transactionID = "d575f262-7252-449a-bfda-a16fa7f1ac7d"
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [trustedEconomicsRowJSON(
                        switchAction: action,
                        rateCardGeneratedAt: expiringAt,
                        stateObservedAt: expiringAt
                    )],
                    generatedAt: expiringAt
                ),
                stderr: ""
            ),
            ModelCLIResult(
                exitCode: 0,
                stdout: """
                {"schema_version":"model_switch_event.v1","type":"accepted","transaction_id":"\(transactionID)","from_model_id":"other/model","target_model_id":"candidate-qwen","phase":"requested","elapsed_ms":1,"cancellable":false,"reason":null,"cooldown_seconds_remaining":null}
                {"schema_version":"model_switch_event.v1","type":"terminal","transaction_id":"\(transactionID)","from_model_id":"other/model","target_model_id":"candidate-qwen","phase":"loaded","elapsed_ms":2,"cancellable":false,"reason":null,"cooldown_seconds_remaining":null}
                """,
                stderr: ""
            ),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.expiryReconciling.\(UUID().uuidString)")!
        )
        let peer = peer(for: [
            MalibuModelCapabilityManifest.catalogEconomics,
            MalibuModelCapabilityManifest.readySwitch,
        ])

        await store.refresh(currentModelID: "other/model", peer: peer)
        let row = try XCTUnwrap(store.rows.first)
        XCTAssertEqual(row.action, .switchModel)
        await store.switchTo(row)
        try await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertEqual(store.listState, .unavailable)
        if case .reconciling(target: "candidate-qwen") = store.operation {
        } else {
            XCTFail("Expected reconciliation to remain after projection expiry, got \(store.operation)")
        }
        XCTAssertEqual(store.statusLine, "Model catalog unavailable right now. The current model remains visible from provider status.")
    }

    @MainActor
    func testCatalogProjectionExpiryClearsRowsDuringStalledSwitch() async throws {
        let expiringAt = Self.timestamp(offset: -299.8)
        let action = availableActionJSON(kind: "switch_model", timeout: 20)
        let cli = FakeModelCLI(
            results: [
                ModelCLIResult(
                    exitCode: 0,
                    stdout: catalogEconomicsJSON(
                        rows: [trustedEconomicsRowJSON(
                            switchAction: action,
                            rateCardGeneratedAt: expiringAt,
                            stateObservedAt: expiringAt
                        )],
                        generatedAt: expiringAt
                    ),
                    stderr: ""
                ),
                ModelCLIResult(exitCode: 0, stdout: "", stderr: ""),
            ],
            returnDelaysNanoseconds: [nil, 2_000_000_000]
        )
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.expirySwitching.\(UUID().uuidString)")!
        )
        let peer = peer(for: [
            MalibuModelCapabilityManifest.catalogEconomics,
            MalibuModelCapabilityManifest.readySwitch,
        ])

        await store.refresh(currentModelID: "other/model", peer: peer)
        let row = try XCTUnwrap(store.rows.first)
        XCTAssertEqual(row.action, .switchModel)
        let switchTask = Task { await store.switchTo(row) }
        try await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertEqual(store.listState, .unavailable)
        if case .switching(target: "candidate-qwen", phase: "requested", elapsedMS: 0) = store.operation {
        } else {
            XCTFail("Expected switching operation to remain after projection expiry, got \(store.operation)")
        }
        XCTAssertEqual(store.statusLine, "Model catalog unavailable right now. The current model remains visible from provider status.")

        switchTask.cancel()
        await switchTask.value
    }

    @MainActor
    func testCatalogProjectionExpiryClearsRowsAfterOperationFailure() async throws {
        let expiringAt = Self.timestamp(offset: -299.8)
        let action = availableActionJSON(kind: "switch_model", timeout: 20)
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [trustedEconomicsRowJSON(
                        switchAction: action,
                        rateCardGeneratedAt: expiringAt,
                        stateObservedAt: expiringAt
                    )],
                    generatedAt: expiringAt
                ),
                stderr: ""
            ),
            ModelCLIResult(exitCode: 1, stdout: "", stderr: "switch failed"),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.expiryFailure.\(UUID().uuidString)")!
        )
        let peer = peer(for: [
            MalibuModelCapabilityManifest.catalogEconomics,
            MalibuModelCapabilityManifest.readySwitch,
        ])

        await store.refresh(currentModelID: "other/model", peer: peer)
        let row = try XCTUnwrap(store.rows.first)
        XCTAssertEqual(row.action, .switchModel)
        await store.switchTo(row)
        try await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertEqual(store.listState, .unavailable)
        XCTAssertTrue(store.catalogProjectionRetryAvailable)
        XCTAssertEqual(store.statusLine, "Model catalog unavailable right now. The current model remains visible from provider status.")
    }

    @MainActor
    func testCatalogEconomicsSwitchReconciliationSuspendsCatalogActionsUntilRefresh() async throws {
        let action = availableActionJSON(kind: "switch_model", timeout: 20)
        let transactionID = "c23c5d4c-3e4f-47ac-b72d-7f8f172747a0"
        let timestamp = Self.recentTimestamp()
        let unsupportedRow = trustedEconomicsRowJSON(
            rateCardGeneratedAt: timestamp,
            stateObservedAt: timestamp
        )
            .replacingOccurrences(of: #""runtime_state":"catalog""#, with: #""runtime_state":"future_ready""#)
            .replacingOccurrences(of: "mlx-community/Qwen3-8B-4bit", with: "mlx-community/Unsupported-4bit")
            .replacingOccurrences(of: #""action_model_id":"candidate-qwen""#, with: #""action_model_id":"unsupported-candidate""#)
        let cli = FakeModelCLI(results: [
            ModelCLIResult(
                exitCode: 0,
                stdout: catalogEconomicsJSON(
                    rows: [
                        trustedEconomicsRowJSON(
                            switchAction: action,
                            rateCardGeneratedAt: timestamp,
                            stateObservedAt: timestamp
                        ),
                        unsupportedRow,
                    ],
                    generatedAt: timestamp
                ),
                stderr: ""
            ),
            ModelCLIResult(
                exitCode: 0,
                stdout: """
                {"schema_version":"model_switch_event.v1","type":"accepted","transaction_id":"\(transactionID)","from_model_id":"other/model","target_model_id":"candidate-qwen","phase":"requested","elapsed_ms":1,"cancellable":false,"reason":null,"cooldown_seconds_remaining":null}
                {"schema_version":"model_switch_event.v1","type":"terminal","transaction_id":"\(transactionID)","from_model_id":"other/model","target_model_id":"candidate-qwen","phase":"loaded","elapsed_ms":2,"cancellable":false,"reason":null,"cooldown_seconds_remaining":null}
                """,
                stderr: ""
            ),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.switch.\(UUID().uuidString)")!
        )
        let peer = peer(for: [
            MalibuModelCapabilityManifest.catalogEconomics,
            MalibuModelCapabilityManifest.readySwitch,
        ])

        await store.refresh(currentModelID: "other/model", peer: peer)
        let row = try XCTUnwrap(store.rows.first)
        XCTAssertEqual(row.action, .switchModel)
        await store.switchTo(row)
        await store.refresh(currentModelID: "candidate-qwen", peer: peer)

        XCTAssertEqual(store.rows.first?.category, .current)
        XCTAssertEqual(store.rows.first?.action, MalibuModelRow.Action.none)
        let unsupported = try XCTUnwrap(store.rows.first(where: { $0.displayID == "mlx-community/Unsupported-4bit" }))
        XCTAssertEqual(unsupported.category, .blocked)
        XCTAssertEqual(unsupported.action, MalibuModelRow.Action.none)
    }

    func testCatalogEconomicsDisplayCopyAvoidsForbiddenRewardClaims() {
        let strings = [
            "Catalog rates are informational. Final provider credit depends on eligible demand, uptime, accepted requests, trust state, routing, token mix, settlement, and any active sanctions or probation.",
            "Provider share rate: completion $0.36 per 1M tokens.",
            "Provider share rate: prompt $0.18 per 1M tokens.",
            "No provider credit yet; catalog and receipt checks are still required.",
        ].joined(separator: "\n").lowercased()
        for forbidden in ["guaranteed", "daily revenue", "hourly pay", "will pay", "estimated daily", "up to", "higher-paying"] {
            XCTAssertFalse(strings.contains(forbidden), forbidden)
        }
    }

    /// Several loaded models are accepted only when the current model is
    /// one of them; one loaded model is classified exactly as before.
    func testModelsListAcceptsSeveralLoadedModelsOnlyWithTheCurrentOneAmongThem() throws {
        func document(current: String?, rows: [MalibuModelsListDocument.Row]) -> MalibuModelsListDocument {
            MalibuModelsListDocument(
                schemaVersion: "models_list.v1", generatedAt: "2026-08-08T00:00:00Z", source: "control_socket",
                warmSwapAvailable: true, currentModelID: current, rows: rows)
        }
        let current = row(id: "org/current", state: "warm", weightsPresentLocally: true, fit: "fits")
        let second = row(id: "org/second", state: "warm", weightsPresentLocally: true, fit: "fits")
        let idle = row(id: "org/idle", state: "idle", weightsPresentLocally: true, fit: "fits")

        let several = try document(current: "org/current", rows: [current, second, idle]).validated()
        XCTAssertThrowsError(try document(current: "org/idle", rows: [current, second, idle]).validated(),
                             "a loaded set without the current model is rejected")
        XCTAssertThrowsError(try document(current: nil, rows: [current, second]).validated(),
                             "several loaded models need the current model named")
        XCTAssertThrowsError(try document(current: "org/idle", rows: [current, idle]).validated(),
                             "one loaded model that is not the current one is still rejected")

        XCTAssertFalse(several.isLoadedBesideCurrent(current))
        XCTAssertTrue(several.isLoadedBesideCurrent(second))
        XCTAssertFalse(several.isLoadedBesideCurrent(idle))
        let rows = several.rows.map {
            MalibuModelRow(row: $0, currentModelID: "org/current", warmSwapAvailable: true,
                           loadedBesideCurrent: several.isLoadedBesideCurrent($0))
        }
        XCTAssertEqual(rows.map(\.category), [.current, .ready, .ready])
        XCTAssertEqual(rows[1].action, .switchModel, "a model loaded beside the current one can be switched to")

        // One loaded model: unchanged, its row is the current one.
        let single = try document(current: nil, rows: [current, idle]).validated()
        XCTAssertFalse(single.isLoadedBesideCurrent(current))
        XCTAssertEqual(
            MalibuModelRow(row: current, currentModelID: "org/other", warmSwapAvailable: true,
                           loadedBesideCurrent: single.isLoadedBesideCurrent(current)).category,
            .current)
    }

    @MainActor
    func testKeepLoadedAndUnloadRunTheSavingWarmCommands() async throws {
        let cli = FakeModelCLI(results: [
            ModelCLIResult(exitCode: 0, stdout: "{}", stderr: "saved to config.yaml\nRestart the provider to use it.\n"),
            ModelCLIResult(exitCode: 3, stdout: "{}", stderr: "busy"),
            ModelCLIResult(exitCode: 0, stdout: "{}", stderr: "saved to config.yaml\n"),
        ])
        let paths = testProviderPaths()
        let store = ModelManagementStore(
            makeLoadedModelCLI: { cli }, paths: paths,
            defaults: UserDefaults(suiteName: "ModelManagementTests.alsoLoaded.\(UUID().uuidString)")!)

        await store.runLoadedModelAction(.keep, modelID: "org/second")
        XCTAssertEqual(cli.invocations[0], [
            "models", "warm", "load", "org/second", "--save",
            "--config", paths.configFile.path, "--ctl-socket-path", paths.controlSocket.path,
        ])
        XCTAssertEqual(store.loadedModelActionLine, "org/second is saved. Restart the provider to use it.")

        await store.runLoadedModelAction(.unload, modelID: "org/second")
        XCTAssertEqual(cli.invocations[1][0...4], ["models", "warm", "unload", "org/second", "--save"])
        XCTAssertEqual(store.loadedModelActionLine, "org/second is serving a request. Try again when it is idle.")

        await store.runLoadedModelAction(.unload, modelID: "org/second")
        XCTAssertEqual(store.loadedModelActionLine, "org/second is unloaded.")
        XCTAssertNil(store.loadedModelActionTarget)
    }

    func testCatalogValidationRejectsCaseVariantDuplicateActionIDs() throws {
        let document = MalibuModelsListDocument(
            schemaVersion: "models_list.v1",
            generatedAt: "2026-08-08T00:00:00Z",
            source: "control_socket",
            warmSwapAvailable: true,
            currentModelID: nil,
            rows: [
                row(id: "Org/Model", state: "idle", weightsPresentLocally: true, fit: "fits"),
                row(id: "org/model", state: "idle", weightsPresentLocally: true, fit: "fits"),
            ]
        )

        XCTAssertThrowsError(try document.validated())
    }

    func testRowClassificationKeepsUninstalledModelsOutOfSwitchPath() {
        let row = MalibuModelRow(
            row: row(id: "org/model", state: "idle", weightsPresentLocally: false, fit: "fits"),
            currentModelID: "other/model",
            warmSwapAvailable: true
        )

        XCTAssertEqual(row.category, .needsPreparation)
        XCTAssertEqual(row.action, .none)
    }

    func testRowClassificationBlocksModelsThatDoNotFit() {
        let row = MalibuModelRow(
            row: row(id: "org/model", state: "idle", weightsPresentLocally: true, fit: "wont_fit"),
            currentModelID: "other/model",
            warmSwapAvailable: true
        )

        XCTAssertEqual(row.category, .blocked)
        XCTAssertEqual(row.action, .none)
    }

    func testReclassificationMovesPreviousCurrentModelBackToReady() {
        let row = MalibuModelRow(
            row: row(id: "org/model", state: "warm", weightsPresentLocally: true, fit: "fits"),
            currentModelID: "org/model",
            warmSwapAvailable: true
        )

        let reclassified = row.reclassified(currentModelID: "other/model", warmSwapAvailable: true)

        XCTAssertEqual(reclassified.category, .ready)
        XCTAssertEqual(reclassified.action, .switchModel)
    }

    func testPowerMonitorPreservesObservationTimestamp() {
        let observedAt = Date(timeIntervalSince1970: 1_754_611_200)
        let monitor = MalibuPowerMonitor {
            MalibuPowerSample(state: .external, observedAt: observedAt)
        }

        XCTAssertEqual(monitor.sample(), MalibuPowerSample(state: .external, observedAt: observedAt))
    }

    func testBackgroundSafetyFailsClosedForUnknownOrStaleSignals() {
        let now = Date(timeIntervalSince1970: 1_754_611_200)
        XCTAssertTrue(ModelManagementStore.backgroundSafetyAllows(
            power: MalibuPowerSample(state: .external, observedAt: now.addingTimeInterval(-10)),
            thermalState: .fair,
            now: now
        ))
        XCTAssertFalse(ModelManagementStore.backgroundSafetyAllows(
            power: MalibuPowerSample(state: .external, observedAt: now.addingTimeInterval(-11)),
            thermalState: .nominal,
            now: now
        ))
        XCTAssertFalse(ModelManagementStore.backgroundSafetyAllows(
            power: MalibuPowerSample(state: .external, observedAt: now),
            thermalState: nil,
            now: now
        ))
        XCTAssertFalse(ModelManagementStore.backgroundSafetyAllows(
            power: MalibuPowerSample(state: .unknown, observedAt: now),
            thermalState: .nominal,
            now: now
        ))
        XCTAssertFalse(ModelManagementStore.backgroundSafetyAllows(
            power: MalibuPowerSample(state: .battery, observedAt: now),
            thermalState: .nominal,
            now: now
        ))
    }

    func testCapabilityManifestRequiresFloorVersionAndDeclaredSchemas() throws {
        let manifest = MalibuModelCapabilityManifest.checkedIn
        let tier = try XCTUnwrap(manifest.tiers[MalibuModelCapabilityManifest.readySwitch])
        let capabilities = tier.localStatusCapabilities
            .union(tier.commandSchemas)
            .union(tier.controlFrameSchemas)
        let fresh = MalibuModelPeerEvidence(
            binaryVersion: tier.firstSupportingBinaryVersion,
            capabilities: capabilities,
            contractCompatible: true,
            lifecycleOwner: "macprovider_cli",
            serviceInstanceID: "instance",
            servicePID: Int(getpid()),
            observedAt: Date(),
            observationValidForMS: 5_000,
            observationFresh: true
        )
        XCTAssertTrue(manifest.supports(MalibuModelCapabilityManifest.readySwitch, peer: fresh))

        let belowFloor = MalibuModelPeerEvidence(
            binaryVersion: "1.8.89",
            capabilities: capabilities,
            contractCompatible: true,
            lifecycleOwner: "macprovider_cli",
            serviceInstanceID: "instance",
            servicePID: Int(getpid()),
            observedAt: Date(),
            observationValidForMS: 5_000,
            observationFresh: true
        )
        XCTAssertFalse(manifest.supports(MalibuModelCapabilityManifest.readySwitch, peer: belowFloor))
    }

    func testCapabilityManifestRequiresRecommendationAndAdoptionContracts() throws {
        let manifest = MalibuModelCapabilityManifest.checkedIn
        for capability in [
            MalibuModelCapabilityManifest.catalogEconomics,
            MalibuModelCapabilityManifest.recommendationCheck,
            MalibuModelCapabilityManifest.recommendationAdoption,
        ] {
            let tier = try XCTUnwrap(manifest.tiers[capability])
            let advertised = tier.localStatusCapabilities
                .union(tier.commandSchemas)
                .union(tier.controlFrameSchemas)
            let fresh = MalibuModelPeerEvidence(
                binaryVersion: tier.firstSupportingBinaryVersion,
                capabilities: advertised,
                contractCompatible: true,
                lifecycleOwner: "macprovider_cli",
                serviceInstanceID: "instance",
                servicePID: Int(getpid()),
                observedAt: Date(),
                observationValidForMS: 5_000,
                observationFresh: true
            )
            XCTAssertTrue(manifest.supports(capability, peer: fresh))

            let missingSchema = MalibuModelPeerEvidence(
                binaryVersion: tier.firstSupportingBinaryVersion,
                capabilities: advertised.subtracting(tier.commandSchemas.prefix(1)),
                contractCompatible: true,
                lifecycleOwner: "macprovider_cli",
                serviceInstanceID: "instance",
                servicePID: Int(getpid()),
                observedAt: Date(),
                observationValidForMS: 5_000,
                observationFresh: true
            )
            XCTAssertFalse(manifest.supports(capability, peer: missingSchema))
        }
    }

    func testPeerEvidenceExpiresEvenWhenInitialSnapshotWasFresh() {
        let observedAt = Date(timeIntervalSinceNow: -60)
        let peer = MalibuModelPeerEvidence(
            binaryVersion: "1.8.90",
            capabilities: ["model_status_v1"],
            contractCompatible: true,
            lifecycleOwner: "macprovider_cli",
            serviceInstanceID: "instance",
            servicePID: Int(getpid()),
            observedAt: observedAt,
            observationValidForMS: 5_000,
            observationFresh: true
        )

        XCTAssertFalse(peer.isFresh())
    }

    func testPeerEvidenceUsesProviderLeaseNotDisplayRetention() {
        let observedAt = Date(timeIntervalSinceNow: -6)
        let peer = MalibuModelPeerEvidence(
            binaryVersion: "1.8.90",
            capabilities: ["model_status_v1"],
            contractCompatible: true,
            lifecycleOwner: "macprovider_cli",
            serviceInstanceID: "instance",
            servicePID: Int(getpid()),
            observedAt: observedAt,
            observationValidForMS: 5_000,
            observationFresh: true
        )

        XCTAssertFalse(peer.isFresh())
    }

    @MainActor
    func testBackgroundRecommendationArgumentsAreInstalledOnlyAndNonMutating() {
        let arguments = ModelManagementStore.backgroundRecommendationArguments(
            configURL: URL(fileURLWithPath: "/private/config.yaml"),
            isolatedCacheRoot: URL(fileURLWithPath: "/private/recommendation-checks")
        )

        XCTAssertEqual(arguments, [
            "autotune", "--recommend", "--json", "--check-only", "--progress-json",
            "--installed-only", "--isolated-cache-root", "/private/recommendation-checks",
            "--no-submit-hardware-evidence", "--config", "/private/config.yaml",
        ])
        XCTAssertFalse(arguments.contains("--apply"))
        XCTAssertFalse(arguments.contains("--prefetch"))
    }

    func testRecommendationValidationAcceptsActionableInstalledResult() throws {
        let document = try JSONDecoder().decode(
            MalibuRecommendationDocument.self,
            from: Data(recommendationJSON().utf8)
        )

        XCTAssertNoThrow(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertEqual(document.recommendedModel, "mlx-community/Qwen3-8B-4bit")
        XCTAssertEqual(document.recommendedCandidate?.confidence, "high")
        XCTAssertEqual(document.selectedExplanation?.measuredTPS, 42.5)
        XCTAssertEqual(document.selectedExplanation?.memoryFit.headroomGB, 12)
        XCTAssertEqual(document.selectedExplanation?.demandSignal.supplyDeficitMultiplier, 1.5)
        XCTAssertEqual(document.selectedExplanation?.rateSignal.providerShareBPS, 9000)
        XCTAssertTrue(document.selectedRationale?.contains("best estimated earning potential") == true)
        XCTAssertTrue(document.selectedEvidenceLines.contains { $0.contains("State ready; confidence high") })
        XCTAssertTrue(document.selectedEvidenceLines.contains { $0.contains("Measured 42.50 tok/s") })
        XCTAssertTrue(document.selectedEvidenceLines.contains { $0.contains("not accrued rewards") })
        XCTAssertEqual(document.alternativeExplanations.first?.lostReason, "lower_expected_earning_potential")
    }

    func testRecommendationValidationAcceptsRAMClassDemotedAlternative() throws {
        // SPEC-023 §4.1 (#1483): the demoted 8 GB onboarding SKU on a 16 GB+ Mac
        // carries a new lost_reason and summary; the bundled Malibu validator
        // must accept them (selected row keeps the stable slug).
        let json = recommendationJSON()
            .replacingOccurrences(
                of: "lower_expected_earning_potential",
                with: "deprioritized_ram_class_onboarding_sku"
            )
            .replacingOccurrences(
                of: "Eligible, but another model has stronger estimated earning potential on this Mac.",
                with: "Eligible, but reserved as the 8 GB onboarding model; this Mac has memory for a RAM-class model."
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertNoThrow(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertEqual(document.alternativeExplanations.first?.lostReason, "deprioritized_ram_class_onboarding_sku")
    }

    func testRecommendationValidationRejectsMismatchedSelectedExplanation() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""selected_explanation":\#(Self.explanationJSON())"#,
                with: #""selected_explanation":\#(Self.explanationJSON(summary: "Different model rationale."))"#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsUnpairedSelectedExplanation() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: #","explanation":\#(Self.explanationJSON())"#, with: "")
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsCandidateOnlySelectedExplanation() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: #","selected_explanation":\#(Self.explanationJSON())"#, with: "")
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationEvidenceLabelsCatalogEstimateThroughput() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: #""throughput_source":"measured""#, with: #""throughput_source":"catalog_estimate""#)
            .replacingOccurrences(of: #""warning_state":"ready""#, with: #""warning_state":"advisory""#)
            .replacingOccurrences(of: #""confidence":"high""#, with: #""confidence":"catalog_estimate""#)
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertNoThrow(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertTrue(document.selectedEvidenceLines.contains { $0.contains("Catalog estimate 42.50 tok/s") })
        XCTAssertFalse(document.isActionable)
    }

    func testRecommendationEvidenceLabelsUnavailableThroughput() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: #""throughput_source":"measured""#, with: #""throughput_source":"unavailable""#)
            .replacingOccurrences(of: #""warning_state":"ready""#, with: #""warning_state":"advisory""#)
            .replacingOccurrences(of: #""confidence":"high""#, with: #""confidence":"low""#)
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertNoThrow(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertTrue(document.selectedEvidenceLines.contains { $0.contains("Throughput unavailable; memory headroom") })
        XCTAssertFalse(document.selectedEvidenceLines.contains { $0.contains("Throughput unavailable 42.50 tok/s") })
        XCTAssertFalse(document.selectedEvidenceLines.contains { $0.contains("Measured 42.50 tok/s") })
        XCTAssertFalse(document.isActionable)
    }

    func testRecommendationActionabilityRequiresReadyHighMeasuredExplanation() throws {
        let advisoryJSON = recommendationJSON()
            .replacingOccurrences(of: #""warning_state":"ready""#, with: #""warning_state":"advisory""#)
        let advisory = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(advisoryJSON.utf8))
        XCTAssertNoThrow(try advisory.validated(now: ModelTestTimestamp.date))
        XCTAssertFalse(advisory.isActionable)

        let lowConfidenceJSON = recommendationJSON()
            .replacingOccurrences(of: #""confidence":"high""#, with: #""confidence":"medium""#)
        let lowConfidence = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(lowConfidenceJSON.utf8))
        XCTAssertThrowsError(try lowConfidence.validated(now: ModelTestTimestamp.date))
        XCTAssertFalse(lowConfidence.isActionable)
    }

    func testRecommendationActionabilityRejectsExplanationContradictions() throws {
        let localWarningJSON = recommendationJSON()
            .replacingOccurrences(
                of: #""local_health":{"warnings":[]},"confidence":"high""#,
                with: #""local_health":{"warnings":["swap_observed_under_load"]},"confidence":"high""#
            )
        let localWarning = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(localWarningJSON.utf8))
        XCTAssertThrowsError(try localWarning.validated(now: ModelTestTimestamp.date))
        XCTAssertFalse(localWarning.isActionable)

        let confidenceMismatchJSON = recommendationJSON()
            .replacingOccurrences(
                of: #""eligible":true,"confidence":"high","why":"Best measured provider score.""#,
                with: #""eligible":true,"confidence":"medium","why":"Best measured provider score.""#
            )
        let confidenceMismatch = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(confidenceMismatchJSON.utf8))
        XCTAssertThrowsError(try confidenceMismatch.validated(now: ModelTestTimestamp.date))
        XCTAssertFalse(confidenceMismatch.isActionable)
    }

    func testRecommendationValidationRejectsCandidateEvidenceMismatch() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: #""tokens_per_second":42.5"#, with: #""tokens_per_second":420.0"#)
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertFalse(document.isActionable)
    }

    func testRecommendationValidationRejectsCoordinatedForgedEvidence() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: #""recommendable":true"#, with: #""recommendable":false"#)
            .replacingOccurrences(
                of: #""lost_reason":"selected_best_expected_earning_potential""#,
                with: #""lost_reason":"demand_not_recommendable""#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertFalse(document.isActionable)
    }

    func testRecommendationValidationRejectsExplanationWithoutThroughputSource() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: #""throughput_source":"measured","#, with: "")

        XCTAssertThrowsError(try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8)))
    }

    func testRecommendationValidationRejectsUnknownThroughputSource() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: #""throughput_source":"measured""#, with: #""throughput_source":"untrusted_probe""#)
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsUnsafeExplanationDisplayText() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""summary":"Selected for the best estimated earning potential on this Mac.""#,
                with: #""summary":"Guaranteed $100/day from /private/cache/provider_id.""#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsParaphrasedIncomeClaim() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #"Selected for the best estimated earning potential on this Mac."#,
                with: #"This model will pay 100 USD every 24 hours regardless of demand."#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsSmuggledIncomeClaimTemplate() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #"Selected for the best estimated earning potential on this Mac."#,
                with: #"This model will pay 100 USD every week; qwen is eligible and will be ranked by earning potential."#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsOverflowMemoryFit() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: #""required_gb":8"#, with: #""required_gb":9223372036854775807"#)
            .replacingOccurrences(of: #""safety_margin_gb":4"#, with: #""safety_margin_gb":9223372036854775807"#)
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsControlCharactersInDisplayText() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""summary":"Selected for the best estimated earning potential on this Mac.""#,
                with: #""summary":"Selected for this Mac.\nApprove now.""#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsUnknownExplanationState() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: #""warning_state":"ready""#, with: #""warning_state":"trusted""#)
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsUnsafeAlternativeExplanation() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""summary":"Eligible, but another model has stronger estimated earning potential on this Mac.""#,
                with: #""summary":"Guaranteed hourly provider_identity payout.""#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsUnsafeAlternativeModelID() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""model":"mlx-community/Other-Model-4bit""#,
                with: #""model":"/private/cache/provider_id""#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsUnboundAlternativeExplanation() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""alternative_explanations":[\#(Self.alternativeJSON())]"#,
                with: #""alternative_explanations":[\#(Self.alternativeJSON(model: "mlx-community/Missing-Model-4bit"))]"#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsUnboundDonorFallbackExplanation() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""donor_fallback_explanation":null"#,
                with: #""donor_fallback_explanation":\#(Self.explanationJSON(summary: "Fallback model would be advisory only.", lostReason: "donor_mode_fallback"))"#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsUnknownRootWarning() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""warnings":[]}"#,
                with: #""warnings":["candidate_catalog_integrity_failure "]}"#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertFalse(document.isActionable)
    }

    func testRecommendationValidationRejectsUnsafeRootWarningText() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""warnings":[]}"#,
                with: #""warnings":["/private/cache/provider_id"]}"#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertFalse(document.isActionable)
    }

    func testRecommendationValidationRejectsUnsafeVisibleMetadata() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""chip":"Apple M4 Pro""#,
                with: #""chip":"/private/cache/provider_id""#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsNegativeTopLevelRates() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""recommended_model":"mlx-community/Qwen3-8B-4bit","prompt_rate_usd_per_million_tokens":0.2"#,
                with: #""recommended_model":"mlx-community/Qwen3-8B-4bit","prompt_rate_usd_per_million_tokens":-1"#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsTopLevelRateMismatch() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""prompt_rate_usd_per_million_tokens":0.2,"completion_rate_usd_per_million_tokens":0.4,"serve_config""#,
                with: #""prompt_rate_usd_per_million_tokens":0.2,"completion_rate_usd_per_million_tokens":9.9,"serve_config""#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsSelectedExplanationWithoutRecommendedModel() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""recommended_model":"mlx-community/Qwen3-8B-4bit""#,
                with: #""recommended_model":null"#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationAcceptsDonorServeConfigWithoutRecommendedModel() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""recommended_model":"mlx-community/Qwen3-8B-4bit","prompt_rate_usd_per_million_tokens":0.2,"completion_rate_usd_per_million_tokens":0.4"#,
                with: #""recommended_model":null,"prompt_rate_usd_per_million_tokens":null,"completion_rate_usd_per_million_tokens":null"#
            )
            .replacingOccurrences(of: #""donor_mode":false"#, with: #""donor_mode":true"#)
            .replacingOccurrences(of: #","selected_explanation":\#(Self.explanationJSON())"#, with: "")
            .replacingOccurrences(of: #""eligible":true"#, with: #""eligible":false"#)
            .replacingOccurrences(of: #""warning_state":"ready""#, with: #""warning_state":"blocked""#)
            .replacingOccurrences(of: #"selected_best_expected_earning_potential"#, with: #"demand_not_recommendable"#)
            .replacingOccurrences(of: #"lower_expected_earning_potential"#, with: #"demand_not_recommendable"#)
            .replacingOccurrences(
                of: #"Selected for the best estimated earning potential on this Mac."#,
                with: #"No paid recommendation is available; this donor fallback remains advisory."#
            )
            .replacingOccurrences(
                of: #"Eligible, but another model has stronger estimated earning potential on this Mac."#,
                with: #"No paid recommendation is available for this row."#
            )
            .replacingOccurrences(
                of: #"Best measured provider score."#,
                with: #"No paid recommendation is available for this row."#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertNoThrow(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertFalse(document.isActionable)
        XCTAssertTrue(document.hasVisibleRecommendationFeedback)
    }

    func testRecommendationValidationRejectsNonDonorServeConfigWithoutRecommendedModel() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""recommended_model":"mlx-community/Qwen3-8B-4bit","prompt_rate_usd_per_million_tokens":0.2,"completion_rate_usd_per_million_tokens":0.4"#,
                with: #""recommended_model":null,"prompt_rate_usd_per_million_tokens":null,"completion_rate_usd_per_million_tokens":null"#
            )
            .replacingOccurrences(of: #","selected_explanation":\#(Self.explanationJSON())"#, with: "")
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testNoRecommendationDocumentKeepsWhyNotDisplayFeedback() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""recommended_model":"mlx-community/Qwen3-8B-4bit","prompt_rate_usd_per_million_tokens":0.2,"completion_rate_usd_per_million_tokens":0.4,"serve_config":{"#,
                with: #""recommended_model":null,"prompt_rate_usd_per_million_tokens":null,"completion_rate_usd_per_million_tokens":null,"serve_config":null,"_removed":{"#
            )
            .replacingOccurrences(of: #","selected_explanation":\#(Self.explanationJSON())"#, with: "")
            .replacingOccurrences(of: #""eligible":true"#, with: #""eligible":false"#)
            .replacingOccurrences(of: #""warning_state":"ready""#, with: #""warning_state":"blocked""#)
            .replacingOccurrences(of: #"selected_best_expected_earning_potential"#, with: #"demand_not_recommendable"#)
            .replacingOccurrences(of: #"lower_expected_earning_potential"#, with: #"demand_not_recommendable"#)
            .replacingOccurrences(
                of: #"Selected for the best estimated earning potential on this Mac."#,
                with: #"No paid recommendation is available for this Mac right now."#
            )
            .replacingOccurrences(
                of: #"Eligible, but another model has stronger estimated earning potential on this Mac."#,
                with: #"No paid recommendation is available for this row."#
            )
            .replacingOccurrences(
                of: #"Best measured provider score."#,
                with: #"No paid recommendation is available for this row."#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertNoThrow(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertTrue(document.hasVisibleRecommendationFeedback)
        XCTAssertNil(document.recommendedModel)
        XCTAssertFalse(document.isActionable)
        XCTAssertTrue(document.displayRationale?.contains("No paid recommendation is available") == true)
        XCTAssertTrue(document.displayEvidenceLines.contains { $0.contains("State blocked") })
    }

    func testNoRecommendationDocumentRejectsSelectedLookingFeedback() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""recommended_model":"mlx-community/Qwen3-8B-4bit","prompt_rate_usd_per_million_tokens":0.2,"completion_rate_usd_per_million_tokens":0.4,"serve_config":{"#,
                with: #""recommended_model":null,"prompt_rate_usd_per_million_tokens":null,"completion_rate_usd_per_million_tokens":null,"serve_config":null,"_removed":{"#
            )
            .replacingOccurrences(of: #","selected_explanation":\#(Self.explanationJSON())"#, with: "")
            .replacingOccurrences(of: #""eligible":true"#, with: #""eligible":false"#)
            .replacingOccurrences(of: #""warning_state":"ready""#, with: #""warning_state":"blocked""#)
            .replacingOccurrences(of: #"selected_best_expected_earning_potential"#, with: #"demand_not_recommendable"#)
            .replacingOccurrences(of: #"lower_expected_earning_potential"#, with: #"demand_not_recommendable"#)
            .replacingOccurrences(
                of: #"Eligible, but another model has stronger estimated earning potential on this Mac."#,
                with: #"No paid recommendation is available for this row."#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testNoRecommendationDocumentRejectsLegacySelectedLookingWhy() throws {
        let json = recommendationJSON()
            .replacingOccurrences(
                of: #""recommended_model":"mlx-community/Qwen3-8B-4bit","prompt_rate_usd_per_million_tokens":0.2,"completion_rate_usd_per_million_tokens":0.4,"serve_config":{"#,
                with: #""recommended_model":null,"prompt_rate_usd_per_million_tokens":null,"completion_rate_usd_per_million_tokens":null,"serve_config":null,"_removed":{"#
            )
            .replacingOccurrences(of: #","selected_explanation":\#(Self.explanationJSON())"#, with: "")
            .replacingOccurrences(of: #","alternative_explanations":[\#(Self.alternativeJSON())]"#, with: #","alternative_explanations":[]"#)
            .replacingOccurrences(of: #","explanation":\#(Self.explanationJSON())"#, with: "")
            .replacingOccurrences(of: #","explanation":\#(Self.alternativeCandidateExplanationJSON())"#, with: "")
            .replacingOccurrences(
                of: #",{"rank":2,"model":"mlx-community/Other-Model-4bit","eligible":true,"confidence":"medium","why":"Eligible, but another model has stronger estimated earning potential on this Mac.","prompt_rate_usd_per_million_tokens":0.15,"completion_rate_usd_per_million_tokens":0.25}"#,
                with: ""
            )
            .replacingOccurrences(of: #""eligible":true"#, with: #""eligible":false"#)
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationRejectsDuplicateRecommendedCandidates() throws {
        let duplicateCandidate = #","#
            + #"{"rank":2,"model":"mlx-community/Qwen3-8B-4bit","eligible":true,"confidence":"high","why":"Duplicate provider score.","prompt_rate_usd_per_million_tokens":0.2,"completion_rate_usd_per_million_tokens":0.4,"explanation":\#(Self.explanationJSON())}"#
        let json = recommendationJSON()
            .replacingOccurrences(of: #"}],"warnings":[]}"#, with: #"}\#(duplicateCandidate)],"warnings":[]}"#)
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertFalse(document.isActionable)
        XCTAssertNil(document.recommendedCandidate)
    }

    func testRecommendationValidationRejectsOlderRecommendationWithoutExplanation() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: #","selected_explanation":\#(Self.explanationJSON())"#, with: "")
            .replacingOccurrences(of: #","alternative_explanations":[\#(Self.alternativeJSON())]"#, with: "")
            .replacingOccurrences(of: #","donor_fallback_explanation":null"#, with: "")
            .replacingOccurrences(of: #","explanation":\#(Self.explanationJSON())"#, with: "")
            .replacingOccurrences(of: #","explanation":\#(Self.alternativeCandidateExplanationJSON())"#, with: "")
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertNil(document.selectedExplanation)
        XCTAssertNil(document.selectedRationale)
        XCTAssertTrue(document.selectedEvidenceLines.isEmpty)
        XCTAssertFalse(document.isActionable)
    }

    func testRecommendationValidationRejectsLegacyWeeklyEarnClaim() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: #","selected_explanation":\#(Self.explanationJSON())"#, with: "")
            .replacingOccurrences(of: #","alternative_explanations":[\#(Self.alternativeJSON())]"#, with: "")
            .replacingOccurrences(of: #","donor_fallback_explanation":null"#, with: "")
            .replacingOccurrences(of: #","explanation":\#(Self.explanationJSON())"#, with: "")
            .replacingOccurrences(of: #","explanation":\#(Self.alternativeCandidateExplanationJSON())"#, with: "")
            .replacingOccurrences(
                of: #""why":"Best measured provider score.""#,
                with: #""why":"Earn 100 USD weekly with this model.""#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertNil(document.selectedRationale)
    }

    func testRecommendationValidationRejectsUnsafeLegacyWhyText() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: #","selected_explanation":\#(Self.explanationJSON())"#, with: "")
            .replacingOccurrences(of: #","alternative_explanations":[\#(Self.alternativeJSON())]"#, with: "")
            .replacingOccurrences(of: #","donor_fallback_explanation":null"#, with: "")
            .replacingOccurrences(of: #","explanation":\#(Self.explanationJSON())"#, with: "")
            .replacingOccurrences(of: #","explanation":\#(Self.alternativeCandidateExplanationJSON())"#, with: "")
            .replacingOccurrences(
                of: #""why":"Best measured provider score.""#,
                with: #""why":"Guaranteed $100/day from /private/cache/provider_id.""#
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testRecommendationValidationKeepsUnsupportedDraftAdvisory() throws {
        let json = recommendationJSON().replacingOccurrences(
            of: "\"draft_model\":null,\"draft_model_artifact_sha256\":null",
            with: "\"draft_model\":\"mlx-community/draft\",\"draft_model_artifact_sha256\":\"\(String(repeating: "d", count: 64))\""
        )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertNoThrow(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertFalse(document.isActionable)
        XCTAssertNotNil(document.adoptionAdvisoryReason)
    }

    func testRecommendationValidationKeepsThermalOrSwapWarningAdvisory() throws {
        let json = recommendationJSON()
            .replacingOccurrences(of: "\"warning_state\":\"ready\"", with: "\"warning_state\":\"advisory\"")
            .replacingOccurrences(
                of: "\"warnings\":[]",
                with: "\"warnings\":[\"swap_observed_under_load\"]"
            )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertNoThrow(try document.validated(now: ModelTestTimestamp.date))
        XCTAssertFalse(document.isActionable)

        let thermalJSON = recommendationJSON()
            .replacingOccurrences(of: "\"warning_state\":\"ready\"", with: "\"warning_state\":\"advisory\"")
            .replacingOccurrences(
                of: "\"warnings\":[]",
                with: "\"warnings\":[\"thermal_throttled\"]"
            )
        let thermal = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(thermalJSON.utf8))
        XCTAssertNoThrow(try thermal.validated(now: ModelTestTimestamp.date))
        XCTAssertFalse(thermal.isActionable)
    }

    func testRecommendationValidationKeepsAnyRootWarningAdvisoryOnly() throws {
        for warning in [
            // SPEC-023 §3.7.6 rule 6: the artifact-feed classes decode and never
            // block, even the ones named `_integrity_failure` / `_update_required`.
            "catalog_artifact_feed_fallback_used",
            "catalog_artifact_feed_integrity_failure",
            "catalog_artifact_feed_update_required",
            "catalog_artifact_feed_stale",
            "candidate_catalog_fallback_used",
            "candidate_catalog_stale",
            "demand_rank_fallback_used",
            "demand_rank_stale",
            "hardware_tier_unknown",
            "rate_card_default_tier_used",
            "rate_card_fallback_used",
            "rate_card_stale",
        ] {
            let json = recommendationJSON().replacingOccurrences(
                of: #"}],"warnings":[]}"#,
                with: #"}],"warnings":["\#(warning)"]}"#
            )
            let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

            XCTAssertNoThrow(try document.validated(now: ModelTestTimestamp.date), warning)
            XCTAssertFalse(document.isActionable, warning)
            XCTAssertNotNil(document.adoptionAdvisoryReason, warning)
        }
    }

    func testRecommendationValidationRejectsCatalogModelIdentityMismatch() throws {
        let json = recommendationJSON().replacingOccurrences(
            of: "\"model_catalog_model_id\":\"mlx-community/Qwen3-8B-4bit\"",
            with: "\"model_catalog_model_id\":\"mlx-community/other-model\""
        )
        let document = try JSONDecoder().decode(MalibuRecommendationDocument.self, from: Data(json.utf8))

        XCTAssertThrowsError(try document.validated(now: ModelTestTimestamp.date))
    }

    func testBackgroundCheckEventRejectsDownloadPhase() throws {
        let data = Data("""
        {"schema_version":"model_recommendation_check_event.v1","type":"progress","check_id":"c13c5d4c-3e4f-47ac-b72d-7f8f172747a0","candidate_model_id":"mlx-community/Qwen3-8B-4bit","phase":"downloading","elapsed_ms":10,"cancellable":true,"installed_only":true,"reason":null,"staging_discarded":null}
        """.utf8)
        let event = try JSONDecoder().decode(MalibuRecommendationCheckEvent.self, from: data)

        XCTAssertThrowsError(try event.validatedForBackground())
    }

    func testBackgroundCheckEventAcceptsInstalledOnlyCompletion() throws {
        let data = Data("""
        {"schema_version":"model_recommendation_check_event.v1","type":"completed","check_id":"c13c5d4c-3e4f-47ac-b72d-7f8f172747a0","candidate_model_id":null,"phase":"completed","elapsed_ms":12,"cancellable":false,"installed_only":true,"reason":null,"staging_discarded":true}
        """.utf8)
        let event = try JSONDecoder().decode(MalibuRecommendationCheckEvent.self, from: data)

        XCTAssertNoThrow(try event.validatedForBackground())
    }

    func testBackgroundCheckEventRejectsMissingInstalledOnlyProof() throws {
        let data = Data("""
        {"schema_version":"model_recommendation_check_event.v1","type":"completed","check_id":"c13c5d4c-3e4f-47ac-b72d-7f8f172747a0","candidate_model_id":null,"phase":"completed","elapsed_ms":12,"cancellable":false,"reason":null,"staging_discarded":true}
        """.utf8)
        let event = try JSONDecoder().decode(MalibuRecommendationCheckEvent.self, from: data)

        XCTAssertThrowsError(try event.validatedForBackground())
    }

    func testBackgroundCheckTranscriptRequiresOneAcceptedTransaction() throws {
        let accepted = try JSONDecoder().decode(
            MalibuRecommendationCheckEvent.self,
            from: Data("""
            {"schema_version":"model_recommendation_check_event.v1","type":"accepted","check_id":"c13c5d4c-3e4f-47ac-b72d-7f8f172747a0","candidate_model_id":null,"phase":null,"elapsed_ms":0,"cancellable":false,"installed_only":true,"reason":null,"staging_discarded":null}
            """.utf8)
        )
        let wrongCompletion = try JSONDecoder().decode(
            MalibuRecommendationCheckEvent.self,
            from: Data("""
            {"schema_version":"model_recommendation_check_event.v1","type":"completed","check_id":"d13c5d4c-3e4f-47ac-b72d-7f8f172747a0","candidate_model_id":null,"phase":"completed","elapsed_ms":1,"cancellable":false,"installed_only":true,"reason":null,"staging_discarded":true}
            """.utf8)
        )
        var transcript = MalibuRecommendationCheckTranscript()

        XCTAssertNoThrow(try transcript.consume(accepted))
        XCTAssertThrowsError(try transcript.consume(wrongCompletion))
        XCTAssertNil(transcript.terminalType)
    }

    func testAdoptionEventRejectsMismatchedTargetAndUnknownRollbackState() throws {
        let mismatchedTarget = Data("""
        {"schema_version":"model_adoption_event.v1","type":"completed","transaction_id":"c13c5d4c-3e4f-47ac-b72d-7f8f172747a0","target_model_id":"other/model","from_model_id":"incumbent/model","incumbent_model_id":"incumbent/model","phase":null,"elapsed_ms":12,"cancellable":false,"reason":null,"rollback_state":null,"config_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","backup_path":"redacted"}
        """.utf8)
        let targetEvent = try JSONDecoder().decode(MalibuModelAdoptionEvent.self, from: mismatchedTarget)
        XCTAssertThrowsError(try targetEvent.validated(target: "recommended/model"))

        let unknownRollback = Data("""
        {"schema_version":"model_adoption_event.v1","type":"failed","transaction_id":"c13c5d4c-3e4f-47ac-b72d-7f8f172747a0","target_model_id":"recommended/model","from_model_id":"incumbent/model","incumbent_model_id":"incumbent/model","phase":"failed","elapsed_ms":12,"cancellable":false,"reason":"switch_failed","rollback_state":"unknown"}
        """.utf8)
        let rollbackEvent = try JSONDecoder().decode(MalibuModelAdoptionEvent.self, from: unknownRollback)
        XCTAssertThrowsError(try rollbackEvent.validated(target: "recommended/model"))
    }

    func testAdoptionTranscriptRejectsProgressBeforeAcceptance() throws {
        let progress = try JSONDecoder().decode(
            MalibuModelAdoptionEvent.self,
            from: Data("""
            {"schema_version":"model_adoption_event.v1","type":"progress","transaction_id":"c13c5d4c-3e4f-47ac-b72d-7f8f172747a0","target_model_id":"recommended/model","from_model_id":"incumbent/model","incumbent_model_id":"incumbent/model","phase":"config_apply","elapsed_ms":12,"cancellable":false,"reason":null,"rollback_state":null}
            """.utf8)
        )
        var transcript = MalibuModelAdoptionTranscript()

        XCTAssertThrowsError(try transcript.consume(progress, target: "recommended/model"))
        XCTAssertNil(transcript.transactionID)
    }

    func testRecommendationScheduleUsesDailySuccessAndExponentialFailureBackoff() {
        var schedule = MalibuRecommendationSchedule()
        let start = ModelTestTimestamp.date

        schedule.recordFailure(at: start)
        XCTAssertEqual(schedule.nextEligibleAt, start.addingTimeInterval(60 * 60))
        schedule.recordFailure(at: start)
        XCTAssertEqual(schedule.nextEligibleAt, start.addingTimeInterval(2 * 60 * 60))
        schedule.recordSuccess(at: start)
        XCTAssertEqual(schedule.nextEligibleAt, start.addingTimeInterval(24 * 60 * 60))
        XCTAssertEqual(schedule.consecutiveFailures, 0)
    }

    func testRecommendationSnoozeIsBoundToVisibleIdentity() throws {
        let document = try JSONDecoder().decode(
            MalibuRecommendationDocument.self,
            from: Data(recommendationJSON().utf8)
        )
        let identity = try XCTUnwrap(document.identity(currentModelID: "old-model"))
        var schedule = MalibuRecommendationSchedule()
        schedule.snooze(identity: identity, at: ModelTestTimestamp.date)

        XCTAssertTrue(schedule.suppresses(identity: identity, at: ModelTestTimestamp.date))
        let changed = MalibuRecommendationIdentity(
            recommendedModel: identity.recommendedModel,
            currentModelID: identity.currentModelID,
            rateCardVersion: "rates-v2",
            demandRankVersion: identity.demandRankVersion,
            candidateCatalogVersion: identity.candidateCatalogVersion,
            chip: identity.chip,
            memoryGB: identity.memoryGB,
            bandwidthTier: identity.bandwidthTier,
            binaryVersion: identity.binaryVersion
        )
        XCTAssertFalse(schedule.suppresses(identity: changed, at: ModelTestTimestamp.date))
        XCTAssertTrue(schedule.isEligible(at: ModelTestTimestamp.date))
    }

    @MainActor
    func testActiveRecommendationOperationsBlockRefresh() {
        XCTAssertTrue(ModelManagementStore.Operation.loadingList.blocksRefresh)
        XCTAssertTrue(ModelManagementStore.Operation.checkingRecommendation(phase: "planning").blocksRefresh)
        XCTAssertTrue(ModelManagementStore.Operation.adoptingRecommendation(target: "org/model", phase: "config_apply").blocksRefresh)
        XCTAssertFalse(ModelManagementStore.Operation.idle.blocksRefresh)
    }

    @MainActor
    func testBrowseOtherMLXModelsRunsBrowseOnItsOwnRunnerAndStaysNonActionable() async throws {
        let cli = FakeModelCLI(results: [])
        let browse = FakeModelCLI(results: [
            ModelCLIResult(exitCode: 0, stdout: ShellScreensTests.browseJSON(), stderr: ""),
        ])
        let store = ModelManagementStore(
            cli: cli,
            makeBrowseCLI: { browse },
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.browse.\(UUID().uuidString)")!
        )
        await store.refresh(currentModelID: "org/current", peer: peer(for: MalibuModelCapabilityManifest.catalogJSON))

        await store.browseOtherMLXModels(query: "--qwen")

        XCTAssertEqual(browse.invocations, [["models", "browse", "--json", "--limit", "30", "--family", "qwen"]])
        XCTAssertTrue(cli.invocations.isEmpty, "browse never shares the catalog runner")
        XCTAssertEqual(store.otherMLXState, .loaded)
        XCTAssertEqual(store.otherMLXModels.map(\.id), ["mlx-community/Qwen3-8B-4bit"])
        XCTAssertTrue(store.rows.isEmpty, "browse results never become catalog rows")
    }

    func testOneShotRunnerRefusesALaunchAfterAnEarlyCancel() {
        let oneShot = ModelCLIProcessCancellation(latches: true)
        oneShot.cancel()
        XCTAssertTrue(oneShot.isCancelled)
        XCTAssertFalse(oneShot.install(Process()), "a browse cancelled before launch never launches")

        // The shared runner serves many commands, so an idle cancel is not latched.
        let shared = ModelCLIProcessCancellation()
        shared.cancel()
        XCTAssertFalse(shared.isCancelled)
        XCTAssertTrue(shared.install(Process()))
    }

    @MainActor
    func testBrowseOtherMLXModelsNeedsTheCatalogJSONCapabilityAndTimesOut() async throws {
        let hanging = HangingModelCLI()
        var runnersMade = 0
        let store = ModelManagementStore(
            cli: FakeModelCLI(results: []),
            makeBrowseCLI: {
                runnersMade += 1
                return hanging
            },
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.browse-timeout.\(UUID().uuidString)")!
        )
        await store.browseOtherMLXModels(query: "qwen")
        XCTAssertEqual(store.otherMLXState, .unavailable("Searching other MLX models needs a newer provider."))

        await store.refresh(currentModelID: "org/current", peer: peer(for: MalibuModelCapabilityManifest.catalogJSON))
        store.browseCommandTimeoutSeconds = 0.2
        await store.browseOtherMLXModels(query: "qwen")
        XCTAssertTrue(hanging.cancelled)
        XCTAssertEqual(store.otherMLXState, .unavailable("Hugging Face did not answer in time. Try again."))
        XCTAssertTrue(store.otherMLXModels.isEmpty)

        // A retry gets its own runner, so the timed-out search's cancellation
        // can never reach it.
        await store.browseOtherMLXModels(query: "qwen")
        XCTAssertEqual(runnersMade, 2)
    }

    // MARK: SPEC-044-R014 catalog-only rows, catalog reference rate, download

    private func mappedRows(_ rowJSON: String, warnings: String = "[]") throws -> [MalibuModelRow] {
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(ShellScreensTests.projectionJSON(rows: [rowJSON], warnings: warnings).utf8)
        )
        return try document.validated().rowsForMalibu(currentModelID: "other/model", warmSwapAvailable: true)
    }

    private func isDemoted(_ rowJSON: String, warnings: String = "[]", file: StaticString = #filePath, line: UInt = #line) throws -> Bool {
        let rows = try mappedRows(rowJSON, warnings: warnings)
        let row = try XCTUnwrap(rows.first, file: file, line: line)
        return row.warningCodes == ["projection_unsupported"]
    }

    func testCatalogOnlyRowFromTheR014CLIValidatesWithItsRateAndDownload() throws {
        let rows = try mappedRows(ShellScreensTests.catalogOnlyRowJSON(
            key: "qwen/qwen3-8b", modelID: "mlx-community/Qwen3-8B-4bit", downloadBytes: 4_600_000_000
        ))
        let row = try XCTUnwrap(rows.first)
        XCTAssertFalse(row.warningCodes.contains("projection_unsupported"))
        XCTAssertTrue(row.isCatalogOnly)
        XCTAssertTrue(row.isSignedCatalogEntry)
        XCTAssertNil(row.catalogVerifiedModelKey, "a catalog reference rate is not a verified earning identity")
        XCTAssertEqual(row.economicsState, "catalog_reference")
        XCTAssertEqual(row.providerCompletionPayoutUSDPerMillionTokens, 0.36)
        XCTAssertEqual(row.nonEarningDisclosure, "Network catalog rate. This Mac is not earning it yet.")
        XCTAssertEqual(row.action, .download)
        XCTAssertEqual(row.category, .needsPreparation)
        XCTAssertEqual(row.categoryLabel, "Not downloaded")
        XCTAssertEqual(row.downloadTransaction, MalibuModelRow.DownloadTransaction(
            transactionID: "8d3c5d4c-3e4f-47ac-b72d-7f8f172747a0", timeoutSeconds: 1800, estimatedBytes: 4_600_000_000
        ))
        XCTAssertNotEqual(row.earningPathClass, "settlement_capable")
    }

    /// The real `models catalog-economics --json` output of the R014 CLI,
    /// captured from a lab build with no local models (every catalog row is
    /// catalog-only), decodes and validates without a single demoted row.
    func testRealR014CLIProjectionDecodesWithRatesAndDownloads() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "catalog-economics-r014-lab", withExtension: "json"))
        let data = try Data(contentsOf: url)
        try MalibuStrictJSON.rejectDuplicateKeys(data)
        let document = try JSONDecoder().decode(MalibuModelCatalogEconomicsDocument.self, from: data)
        let generatedAt = try XCTUnwrap(document.generatedAtDate)
        let rows = try document.validated(now: generatedAt.addingTimeInterval(30))
            .rowsForMalibu(currentModelID: nil, warmSwapAvailable: true)
        XCTAssertEqual(rows.count, document.rows.count)
        XCTAssertFalse(rows.isEmpty)
        for row in rows {
            XCTAssertFalse(row.warningCodes.contains("projection_unsupported"), row.id)
            XCTAssertTrue(row.isCatalogOnly, row.id)
            XCTAssertTrue(row.isSignedCatalogEntry, row.id)
            XCTAssertEqual(row.economicsState, "catalog_reference", row.id)
            XCTAssertNotNil(row.providerCompletionPayoutUSDPerMillionTokens, row.id)
            XCTAssertNotNil(row.nonEarningDisclosure, row.id)
            XCTAssertNil(row.catalogVerifiedModelKey, row.id)
            XCTAssertEqual(row.action, .download, row.id)
            XCTAssertEqual(row.category, .needsPreparation, row.id)
            XCTAssertGreaterThan(row.downloadTransaction?.estimatedBytes ?? 0, 0, row.id)
        }
        XCTAssertEqual(DiscoverPresentation.catalogRows(rows).count, rows.count)
        XCTAssertEqual(
            ModelsPresentation.title(try XCTUnwrap(rows.first { $0.modelKey == "qwen3-8b" })),
            "Qwen3 8B · 4-bit"
        )
    }

    func testCatalogReferenceIsRejectedOffCatalogOnlyRowsOrWhenIncompleteOrUntrusted() throws {
        let valid = ShellScreensTests.catalogOnlyRowJSON(key: "qwen/qwen3-8b", modelID: "mlx-community/Qwen3-8B-4bit")
        XCTAssertFalse(try isDemoted(valid))
        for (fault, json) in [
            ("weights local", valid.replacingOccurrences(of: #""weights_present_locally":false"#, with: #""weights_present_locally":true"#)),
            ("missing share", valid.replacingOccurrences(of: #""provider_share_bps":9000"#, with: #""provider_share_bps":null"#)),
            ("static rate", valid.replacingOccurrences(of: #""rate_source":"live_signed""#, with: #""rate_source":"static_signed""#)),
            ("no caveat warning", valid.replacingOccurrences(of: #""admission_state_not_settlement_capable","#, with: "")),
            ("blocking warning", valid.replacingOccurrences(of: #""model_not_local""#, with: #""model_not_local","feed_stale""#)),
            ("coordinator admission", valid.replacingOccurrences(of: #""source":"local_default""#, with: #""source":"coordinator""#)),
            ("candidate id", valid.replacingOccurrences(of: #""action_model_id":null"#, with: #""action_model_id":"byom_abcdefghijklmnopqrstuvwxyz234567abcdefghijklmnopqrst""#)),
            ("evaluate offered", valid.replacingOccurrences(
                of: #""evaluate":{"available":false,"requires_confirmation":false,"transaction_kind":null,"transaction_id":null,"action_timeout_seconds":null,"estimated_bytes":null,"unavailable_reason":"no_cli_transaction_available"}"#,
                with: #""evaluate":{"available":true,"requires_confirmation":false,"transaction_kind":"evaluate_model","transaction_id":"c23c5d4c-3e4f-47ac-b72d-7f8f172747a0","action_timeout_seconds":10,"estimated_bytes":null,"unavailable_reason":null}"#
            )),
        ] {
            XCTAssertNotEqual(json, valid, fault)
            XCTAssertTrue(try isDemoted(json), "catalog_reference with \(fault) must be demoted")
        }
        XCTAssertTrue(try isDemoted(valid, warnings: #"["feed_fallback"]"#), "a projection-level trust warning blocks the rate")
        XCTAssertFalse(try isDemoted(valid, warnings: #"["admission_state_missing"]"#), "a missed admission read does not touch catalog-only rows")
        // catalog_reference on a candidate row is never accepted.
        let candidate = trustedEconomicsRowJSON().replacingOccurrences(of: #""economics_state":"trusted""#, with: #""economics_state":"catalog_reference""#)
        XCTAssertTrue(try isDemoted(candidate))
    }

    func testCatalogDownloadIsAcceptedOnlyOnACatalogOnlyRowThatFits() throws {
        let valid = ShellScreensTests.catalogOnlyRowJSON(key: "qwen/qwen3-8b", modelID: "mlx-community/Qwen3-8B-4bit", downloadBytes: 4_600_000_000)
        XCTAssertFalse(try isDemoted(valid))
        XCTAssertFalse(try isDemoted(ShellScreensTests.catalogOnlyRowJSON(
            key: "qwen/qwen3-8b", modelID: "mlx-community/Qwen3-8B-4bit", downloadBytes: 4_600_000_000, catalogReference: false
        )), "a download does not need a catalog rate")
        for (fault, json) in [
            ("no confirmation", valid.replacingOccurrences(of: #""available":true,"requires_confirmation":true"#, with: #""available":true,"requires_confirmation":false"#)),
            ("no size", valid.replacingOccurrences(of: #""estimated_bytes":4600000000"#, with: #""estimated_bytes":null"#)),
            ("does not fit", valid.replacingOccurrences(of: #""fit":"fits""#, with: #""fit":"does_not_fit""#)),
            ("other action id", valid.replacingOccurrences(of: #""action_model_id":"qwen/qwen3-8b""#, with: #""action_model_id":"qwen/other""#)),
            ("catalog runtime", valid.replacingOccurrences(of: #""runtime_state":"needs_preparation""#, with: #""runtime_state":"catalog""#)),
            ("wrong kind", valid.replacingOccurrences(of: #""transaction_kind":"prepare_model""#, with: #""transaction_kind":"cleanup_staging""#)),
        ] {
            XCTAssertNotEqual(json, valid, fault)
            XCTAssertTrue(try isDemoted(json), "download with \(fault) must be demoted")
        }
        for key in ["--config", "Qwen/Qwen3-8B", "-x"] {
            XCTAssertTrue(try isDemoted(ShellScreensTests.catalogOnlyRowJSON(
                key: key, modelID: "mlx-community/Qwen3-8B-4bit", downloadBytes: 100
            )), "a download key outside the signed catalog grammar (\(key)) is refused")
        }
        // A prepare on any other row stays refused.
        let trustedPrepare = trustedEconomicsRowJSON().replacingOccurrences(
            of: #""prepare":{"available":false,"requires_confirmation":false,"transaction_kind":null,"transaction_id":null,"action_timeout_seconds":null,"estimated_bytes":null,"unavailable_reason":"action_unavailable"}"#,
            with: #""prepare":{"available":true,"requires_confirmation":true,"transaction_kind":"prepare_model","transaction_id":"c23c5d4c-3e4f-47ac-b72d-7f8f172747a0","action_timeout_seconds":1800,"estimated_bytes":100,"unavailable_reason":null}"#
        )
        XCTAssertNotEqual(trustedPrepare, trustedEconomicsRowJSON())
        XCTAssertTrue(try isDemoted(trustedPrepare))
    }

    func testCatalogOnlyRowFromCLI1_8_258IsAcceptedWithAPlainReason() throws {
        // CLI 1.8.258 labels the catalog-only not_offered sentinel local_only.
        let legacy = ShellScreensTests.catalogOnlyRowJSON(
            key: "qwen/qwen3-8b", modelID: "mlx-community/Qwen3-8B-4bit", catalogReference: false, guidanceLabel: "byom.local.local_only"
        )
        let row = try XCTUnwrap(try mappedRows(legacy).first)
        XCTAssertFalse(row.warningCodes.contains("projection_unsupported"))
        XCTAssertEqual(row.category, .needsPreparation)
        XCTAssertEqual(row.action, .none)
        XCTAssertTrue(row.isSignedCatalogEntry)
        XCTAssertEqual(row.blockReason, "Not on this Mac. Update the provider software to download it from Malibu.")
        XCTAssertFalse(row.blockReason?.contains("unsupported") ?? true)

        // The legacy label is accepted on that sentinel only.
        let candidateNotOffered = localOnlyBYOMRowJSON().replacingOccurrences(
            of: #""state":"local_only","source":"local_default""#,
            with: #""state":"not_offered","source":"local_default""#
        )
        XCTAssertTrue(try isDemoted(candidateNotOffered), "a local_only label on another not_offered row stays rejected")
        let withDownload = ShellScreensTests.catalogOnlyRowJSON(
            key: "qwen/qwen3-8b", modelID: "mlx-community/Qwen3-8B-4bit", downloadBytes: 100, guidanceLabel: "byom.local.local_only"
        )
        XCTAssertTrue(try isDemoted(withDownload), "the legacy label is never paired with a download")
    }

    func testDemotedRowsGiveAPlainReason() throws {
        let broken = ShellScreensTests.catalogOnlyRowJSON(key: "qwen/qwen3-8b", modelID: "mlx-community/Qwen3-8B-4bit")
            .replacingOccurrences(of: #""provider_share_bps":9000"#, with: #""provider_share_bps":null"#)
        let row = try XCTUnwrap(try mappedRows(broken).first)
        XCTAssertEqual(row.warningCodes, ["projection_unsupported"])
        XCTAssertEqual(row.blockReason, "Not on this Mac, and Malibu can't read this model's catalog details. Update Malibu or the provider software.")
        let tooBig = broken.replacingOccurrences(of: #""fit":"fits""#, with: #""fit":"does_not_fit""#)
        XCTAssertEqual(try XCTUnwrap(try mappedRows(tooBig).first).blockReason, "Needs more memory than this Mac has.")
    }

    func testDownloadEventDecoderIsStrictAndBounded() throws {
        let tx = "8d3c5d4c-3e4f-47ac-b72d-7f8f172747a0"
        func line(_ state: String, sequence: Int = 1, error: String = "null", progress: String = "null", extra: String = "") -> String {
            #"{"schema":"model_catalog_transaction_event.v1","transaction_id":"\#(tx)","transaction_kind":"prepare_model","model_key":"qwen/qwen3-8b","event_sequence":\#(sequence),"emitted_at":"2027-01-15T08:00:00Z","state":"\#(state)","progress":\#(progress),"error_code":\#(error),"warning_code":null\#(extra)}"#
        }
        let running = try MalibuModelDownloadEvent.decode(line("running", progress: #"{"stage_label_key":"downloading","bytes_completed":10,"bytes_expected":100,"percent_complete":10,"heartbeat":true}"#))
        XCTAssertEqual(running.bytesCompleted, 10)
        XCTAssertEqual(running.bytesExpected, 100)
        XCTAssertEqual(try MalibuModelDownloadEvent.decode(line("failed", error: #""transfer_failed""#)).errorCode, "transfer_failed")
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode(line("failed")), "failed needs an error code")
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode(line("succeeded", error: #""transfer_failed""#)))
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode(line("paused")))
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode(line("queued", extra: #","earning":true"#)))
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode(line("queued", sequence: 0)))
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode(line("queued").replacingOccurrences(of: "model_catalog_transaction_event.v1", with: "model_catalog_transaction_event.v2")))
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode(line("queued") + String(repeating: " ", count: 16_384)))
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode("not json"))
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode(line("queued").replacingOccurrences(of: "2027-01-15T08:00:00Z", with: "yesterday")))
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode(line("failed", error: #""made_up""#)))
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode(line("succeeded", progress: #"{"stage_label_key":"downloading","bytes_completed":1,"bytes_expected":2,"percent_complete":50,"heartbeat":true}"#)),
                             "a terminal event carries no progress")
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode(line("running", progress: #"{"stage_label_key":"downloading","bytes_completed":3,"bytes_expected":2,"percent_complete":50,"heartbeat":true}"#)))
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode(line("running", progress: #"{"stage_label_key":"downloading","bytes_completed":1,"bytes_expected":2,"percent_complete":150,"heartbeat":true}"#)))
        XCTAssertThrowsError(try MalibuModelDownloadEvent.decode(line("cancelled").replacingOccurrences(of: #""warning_code":null"#, with: #""warning_code":"made_up""#)))
    }

    /// The row a refreshed projection shows once the download is on this Mac:
    /// a local candidate carrying the catalog key.
    private func downloadedCandidateRowJSON() -> String {
        localOnlyBYOMRowJSON()
            .replacingOccurrences(of: #""model_key":"local-candidate""#, with: #""model_key":"qwen/qwen3-8b""#)
            .replacingOccurrences(of: #""action_model_id":"local-candidate""#, with: #""action_model_id":"byom_abcdefghijklmnopqrstuvwxyz234567abcdefghijklmnopqrst""#)
    }

    @MainActor
    private func downloadStore(
        downloadBytes: Int64 = 4_600_000_000,
        timeoutSeconds: Int = 1800,
        reconciles: Bool = true,
        downloadCLI: @escaping () -> any MalibuModelCLIRunning
    ) async throws -> (ModelManagementStore, FakeModelCLI, MalibuModelRow) {
        let projection = ModelCLIResult(
            exitCode: 0,
            stdout: ShellScreensTests.projectionJSON(rows: [ShellScreensTests.catalogOnlyRowJSON(
                key: "qwen/qwen3-8b", modelID: "mlx-community/Qwen3-8B-4bit", downloadBytes: downloadBytes, timeoutSeconds: timeoutSeconds
            )]),
            stderr: ""
        )
        let after = reconciles
            ? ModelCLIResult(exitCode: 0, stdout: ShellScreensTests.projectionJSON(rows: [downloadedCandidateRowJSON()], sequence: 2), stderr: "")
            : projection
        let cli = FakeModelCLI(results: [projection, after])
        let store = ModelManagementStore(
            cli: cli,
            makeDownloadCLI: downloadCLI,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.download.\(UUID().uuidString)")!
        )
        await store.refresh(
            currentModelID: "other/model",
            peer: peer(for: [MalibuModelCapabilityManifest.readySwitch, MalibuModelCapabilityManifest.catalogEconomics])
        )
        let row = try XCTUnwrap(store.rows.first { $0.id == "qwen/qwen3-8b" })
        XCTAssertEqual(row.action, .download)
        XCTAssertTrue(store.canStartDownload)
        return (store, cli, row)
    }

    private static func downloadEvent(_ state: String, sequence: Int, transactionID: String = "8d3c5d4c-3e4f-47ac-b72d-7f8f172747a0", modelKey: String = "qwen/qwen3-8b", error: String = "null", progress: String = "null") -> String {
        #"{"schema":"model_catalog_transaction_event.v1","transaction_id":"\#(transactionID)","transaction_kind":"prepare_model","model_key":"\#(modelKey)","event_sequence":\#(sequence),"emitted_at":"2027-01-15T08:00:00Z","state":"\#(state)","progress":\#(progress),"error_code":\#(error),"warning_code":null}"#
    }

    @MainActor
    func testDownloadRunsPrepareCatalogFollowsOnlyItsEventsAndRefreshes() async throws {
        let progress = #"{"stage_label_key":"downloading","bytes_completed":1000000000,"bytes_expected":4600000000,"percent_complete":21.7,"heartbeat":true}"#
        let script = ScriptedDownloadCLI(lines: [
            Self.downloadEvent("queued", sequence: 1),
            Self.downloadEvent("running", sequence: 2, progress: progress),
            Self.downloadEvent("succeeded", sequence: 3, transactionID: "00000000-0000-4000-8000-000000000000"),
            Self.downloadEvent("succeeded", sequence: 3, modelKey: "qwen/other"),
            Self.downloadEvent("running", sequence: 2, progress: progress),
            "garbage",
            Self.downloadEvent("succeeded", sequence: 4),
        ], exitCode: 0)
        var observed: [ModelManagementStore.DownloadState?] = []
        let (store, cli, row) = try await downloadStore(downloadCLI: { script })
        script.onLine = { observed.append(store.download) }

        await store.startDownload(row)

        XCTAssertEqual(script.invocations, [[
            "models", "prepare-catalog", "qwen/qwen3-8b",
            "--transaction-id", "8d3c5d4c-3e4f-47ac-b72d-7f8f172747a0",
            "--json", "--config", cli.invocations[0][4],
        ]])
        XCTAssertEqual(observed[1]?.phase, .running)
        XCTAssertEqual(observed[1]?.bytesCompleted, 1_000_000_000)
        XCTAssertEqual(observed[1]?.bytesExpected, 4_600_000_000)
        XCTAssertNil(store.download)
        XCTAssertEqual(cli.invocations.count, 2, "the projection refreshes after the download")
        XCTAssertEqual(store.downloadResult, .init(modelKey: "qwen/qwen3-8b", message: "Downloaded and verified Qwen3 8B · 4-bit. It's on this Mac now.", succeeded: true))
        XCTAssertTrue(store.rows.contains { $0.modelKey == "qwen/qwen3-8b" && $0.weightsPresentLocally })
        XCTAssertEqual(store.history.last?.operation, "download")
        XCTAssertEqual(store.history.last?.outcome, "success")
    }

    @MainActor
    func testDownloadNeedsASucceededEventAndExitZero() async throws {
        let noTerminal = ScriptedDownloadCLI(lines: [Self.downloadEvent("queued", sequence: 1)], exitCode: 0)
        let (store, _, row) = try await downloadStore(downloadCLI: { noTerminal })
        await store.startDownload(row)
        XCTAssertEqual(store.history.last?.outcome, "failed")
        XCTAssertEqual(store.downloadResult?.message, "The download of Qwen3 8B · 4-bit didn't finish. Check the network connection and try again.")
        XCTAssertEqual(store.downloadResult?.succeeded, false)

        let disk = ScriptedDownloadCLI(lines: [
            Self.downloadEvent("queued", sequence: 1),
            Self.downloadEvent("failed", sequence: 2, error: #""insufficient_disk_space""#),
        ], exitCode: 4)
        let (diskStore, _, diskRow) = try await downloadStore(downloadCLI: { disk })
        await diskStore.startDownload(diskRow)
        XCTAssertEqual(diskStore.downloadResult?.message, "Not enough free disk space to download Qwen3 8B · 4-bit. Free up space and try again.")
    }

    @MainActor
    func testCancelDownloadAsksTheCLIAndReportsCancelled() async throws {
        let hanging = CancellableDownloadCLI()
        let (store, _, row) = try await downloadStore(downloadCLI: { hanging })
        let task = Task { await store.startDownload(row) }
        while store.download == nil { await Task.yield() }
        XCTAssertFalse(store.canStartDownload, "one download at a time")
        store.cancelDownload()
        await task.value
        XCTAssertTrue(hanging.cancelled)
        XCTAssertNil(store.download)
        XCTAssertEqual(store.downloadResult?.message, "Download cancelled. The model you serve is unchanged.")
        XCTAssertEqual(store.history.last?.outcome, "cancelled")
    }

    @MainActor
    func testDownloadSuccessWaitsForTheRefreshedProjection() async throws {
        let script = ScriptedDownloadCLI(lines: [
            Self.downloadEvent("queued", sequence: 1),
            Self.downloadEvent("succeeded", sequence: 2),
        ], exitCode: 0)
        let (store, _, row) = try await downloadStore(reconciles: false, downloadCLI: { script })
        await store.startDownload(row)
        XCTAssertEqual(store.downloadResult?.succeeded, false)
        XCTAssertEqual(store.downloadResult?.needsRefresh, true)
        XCTAssertEqual(store.downloadResult?.message, "The download of Qwen3 8B · 4-bit finished, but Malibu couldn't confirm it in the model list yet. Select Refresh to check again.")
    }

    @MainActor
    func testUnconfirmedDownloadIsConfirmedByTheNextRefreshThatListsIt() async throws {
        let script = ScriptedDownloadCLI(lines: [
            Self.downloadEvent("queued", sequence: 1),
            Self.downloadEvent("succeeded", sequence: 2),
        ], exitCode: 0)
        let projection = ModelCLIResult(exitCode: 0, stdout: ShellScreensTests.projectionJSON(rows: [ShellScreensTests.catalogOnlyRowJSON(
            key: "qwen/qwen3-8b", modelID: "mlx-community/Qwen3-8B-4bit", downloadBytes: 4_600_000_000
        )]), stderr: "")
        let stale = ModelCLIResult(exitCode: 0, stdout: ShellScreensTests.projectionJSON(rows: [ShellScreensTests.catalogOnlyRowJSON(
            key: "qwen/qwen3-8b", modelID: "mlx-community/Qwen3-8B-4bit", downloadBytes: 4_600_000_000
        )], sequence: 2), stderr: "")
        let listed = ModelCLIResult(exitCode: 0, stdout: ShellScreensTests.projectionJSON(rows: [downloadedCandidateRowJSON()], sequence: 3), stderr: "")
        let cli = FakeModelCLI(results: [projection, stale, listed])
        let store = ModelManagementStore(
            cli: cli,
            makeDownloadCLI: { script },
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.download.\(UUID().uuidString)")!
        )
        let peer = peer(for: [MalibuModelCapabilityManifest.readySwitch, MalibuModelCapabilityManifest.catalogEconomics])
        await store.refresh(currentModelID: "other/model", peer: peer)
        let row = try XCTUnwrap(store.rows.first { $0.action == .download })
        await store.startDownload(row)
        XCTAssertEqual(store.downloadResult?.needsRefresh, true)
        XCTAssertFalse(store.downloadResult?.message.contains("It's on this Mac now") ?? true,
                       "no success copy before the list confirms it")
        XCTAssertEqual(store.history.last?.outcome, "failed")
        await store.refreshAfterDownload()
        XCTAssertEqual(store.downloadResult, .init(modelKey: "qwen/qwen3-8b", message: "Downloaded and verified Qwen3 8B · 4-bit. It's on this Mac now.", succeeded: true))
        XCTAssertEqual(store.history.last?.outcome, "success", "the activity entry follows the confirmation")
    }

    func testSettlementCapableStateWithoutTheBooleanIsNeverLabelledEarning() throws {
        let rowJSON = trustedEconomicsRowJSON(economicsState: "blocked", admissionState: "settlement_capable")
            .replacingOccurrences(of: #""catalog_economics_permitted":true"#, with: #""catalog_economics_permitted":false"#)
            .replacingOccurrences(of: #""rate_card_version":"rates-v1","rate_card_generated_at":"2026-08-09T00:00:00Z","rate_card_key":"qwen3-8b","rate_source":"live_signed","prompt_rate_usd_per_million_tokens":0.2,"completion_rate_usd_per_million_tokens":0.4,"provider_share_bps":9000,"provider_prompt_payout_usd_per_million_tokens":0.18,"provider_completion_payout_usd_per_million_tokens":0.36"#,
                                  with: #""rate_card_version":null,"rate_card_generated_at":null,"rate_card_key":null,"rate_source":"none","prompt_rate_usd_per_million_tokens":null,"completion_rate_usd_per_million_tokens":null,"provider_share_bps":null,"provider_prompt_payout_usd_per_million_tokens":null,"provider_completion_payout_usd_per_million_tokens":null"#)
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [rowJSON]).utf8)
        )
        let row = try XCTUnwrap(document.validated(now: ModelTestTimestamp.date).rowsForMalibu(currentModelID: nil, warmSwapAvailable: true).first)
        XCTAssertFalse(row.warningCodes.contains("projection_unsupported"), "the row validates, so its label is rendered")
        XCTAssertEqual(row.admissionStateLabel, "Not eligible to earn here")
        XCTAssertFalse(row.admissionStateMeaning?.contains("Eligible to earn") ?? false)
    }

    @MainActor
    func testTheDownloadSlotIsHeldThroughTheRefresh() async throws {
        let script = ScriptedDownloadCLI(lines: [
            Self.downloadEvent("queued", sequence: 1),
            Self.downloadEvent("succeeded", sequence: 2),
        ], exitCode: 0)
        let (store, cli, row) = try await downloadStore(downloadCLI: { script })
        var phaseDuringRefresh: ModelManagementStore.DownloadState.Phase?
        var canStartDuringRefresh = true
        cli.onRun = {
            phaseDuringRefresh = store.download?.phase
            canStartDuringRefresh = store.canStartDownload
        }
        await store.startDownload(row)
        XCTAssertEqual(phaseDuringRefresh, .finishing)
        XCTAssertFalse(canStartDuringRefresh, "no second download while the first is still being confirmed")
        XCTAssertNil(store.download)
    }

    func testPendingLineDeliveriesAreBounded() {
        let pending = ModelCLIPendingDeliveries()
        for _ in 0..<ModelCLIPendingDeliveries.limit { XCTAssertTrue(pending.tryAcquire()) }
        XCTAssertFalse(pending.tryAcquire())
        pending.release()
        XCTAssertTrue(pending.tryAcquire())
    }

    @MainActor
    func testCancelAfterTheCommitPointIsReportedAsTooLate() async throws {
        let script = ScriptedDownloadCLI(lines: [
            Self.downloadEvent("queued", sequence: 1),
            Self.downloadEvent("succeeded", sequence: 2),
        ], exitCode: 0)
        let (store, _, row) = try await downloadStore(downloadCLI: { script })
        script.onLine = { store.cancelDownload() }
        await store.startDownload(row)
        XCTAssertEqual(store.downloadResult?.succeeded, true)
        XCTAssertEqual(store.downloadResult?.message, "Cancel came too late: the download had already finished. Downloaded and verified Qwen3 8B · 4-bit. It's on this Mac now.")
    }

    @MainActor
    func testCancelBeforeLaunchAndCleanupWarningsAreReportedPlainly() async throws {
        let refused = ThrowingDownloadCLI()
        let (store, _, row) = try await downloadStore(downloadCLI: { refused })
        refused.onRun = { store.cancelDownload() }
        await store.startDownload(row)
        XCTAssertEqual(store.downloadResult?.message, "Download cancelled. The model you serve is unchanged.")

        let tx = "8d3c5d4c-3e4f-47ac-b72d-7f8f172747a0"
        let leftover = ScriptedDownloadCLI(lines: [
            Self.downloadEvent("queued", sequence: 1),
            #"{"schema":"model_catalog_transaction_event.v1","transaction_id":"\#(tx)","transaction_kind":"prepare_model","model_key":"qwen/qwen3-8b","event_sequence":2,"emitted_at":"2027-01-15T08:00:00Z","state":"cancelled","progress":null,"error_code":null,"warning_code":"staging_cleanup_required"}"#,
        ], exitCode: 130)
        let (leftoverStore, _, leftoverRow) = try await downloadStore(downloadCLI: { leftover })
        await leftoverStore.startDownload(leftoverRow)
        XCTAssertEqual(
            leftoverStore.downloadResult?.message,
            "Download cancelled. The model you serve is unchanged. Some partial download files remain. To remove them, run: malibu-cli models prepare qwen/qwen3-8b --repair-cache"
        )
    }

    @MainActor
    func testDownloadStateFollowsTheCatalogKeyAcrossRefreshAndExpiry() async throws {
        let held = CancellableDownloadCLI()
        let (store, _, row) = try await downloadStore(downloadCLI: { held })
        let task = Task { await store.startDownload(row) }
        while store.download == nil { await Task.yield() }
        XCTAssertEqual(store.download?.modelKey, "qwen/qwen3-8b")
        XCTAssertEqual(store.download?.title, "Qwen3 8B · 4-bit")
        // The banner reads the store, not a row: Cancel stays reachable even
        // when no row for the download is on screen.
        XCTAssertTrue(ModelsPresentation.sections([]).isEmpty)
        store.cancelDownload()
        await task.value
        XCTAssertNil(store.download)
    }

    @MainActor
    func testSilentDownloadIsCancelledAfterTheActionTimeout() async throws {
        let silent = CancellableDownloadCLI(emitsOnCancel: false)
        let (store, _, row) = try await downloadStore(timeoutSeconds: 1, downloadCLI: { silent })
        store.downloadWatchdogIntervalSeconds = 0.05
        store.downloadDelayedSeconds = 0.1
        await store.startDownload(row)
        XCTAssertTrue(silent.cancelled)
        XCTAssertEqual(store.downloadResult?.message, "The download of Qwen3 8B · 4-bit stopped reporting progress, so Malibu cancelled it. The model you serve is unchanged. Try again.")
    }

    private func catalogEconomicsJSON(
        rows: [String],
        generatedAt: String = "2026-08-09T00:00:00Z",
        rateCardSource: String = "live_signed",
        projectionSequence: UInt64 = 1
    ) -> String {
        """
        {"schema":"model_catalog_economics.v1","generated_at":"\(generatedAt)","projection_sequence":\(projectionSequence),"source":{"cli_version":"1.8.90","cli_build_commit":"test","process_launch_id":"c13c5d4c-3e4f-47ac-b72d-7f8f172747a0","process_started_at":"\(generatedAt)","projection_protocol_version":"1","rate_card_source":"\(rateCardSource)","rate_card_digest":"\(String(repeating: "a", count: 64))","rate_card_signature_digest":null,"demand_feed_digest":"\(String(repeating: "b", count: 64))","candidate_feed_digest":"\(String(repeating: "c", count: 64))","rate_card_max_age_seconds":604800},"rows":[\(rows.joined(separator: ","))],"warnings":[]}
        """
    }

    private func trustedEconomicsRowJSON(
        switchAction: String? = nil,
        evaluateAction: String? = nil,
        economicsState: String = "trusted",
        admissionState: String = "catalog_priced",
        settlementCapable: Bool = false,
        rateCardGeneratedAt: String = "2026-08-09T00:00:00Z",
        stateObservedAt: String = "2026-08-09T00:00:00Z",
        warningCodesJSON: String = #"["admission_state_not_settlement_capable"]"#
    ) -> String {
        let switchAction = switchAction ?? Self.unavailableActionJSON()
        let evaluateAction = evaluateAction ?? Self.unavailableActionJSON()
        let guidanceNextAction = settlementCapable ? "maintain_runtime" : "withdraw"
        return """
        {"model_key":"qwen3-8b","served_model_id":"mlx-community/Qwen3-8B-4bit","display_model_id":"mlx-community/Qwen3-8B-4bit","action_model_id":"candidate-qwen","is_current":false,"weights_present_locally":true,"runtime_state":"catalog","estimated_gb":4.0,"fit":"fits","disabled_reason":null,"warning_codes":\(warningCodesJSON),"admission":{"state":"\(admissionState)","source":"coordinator","coordinator_event_id":"event-1","state_observed_at":"\(stateObservedAt)","catalog_economics_permitted":true,"settlement_capable":\(settlementCapable)},"provider_guidance":{"state_label_key":"byom.admission.\(admissionState)","state_meaning_key":"byom.admission.not_earning","next_action":"\(guidanceNextAction)","transition_reason_code":null,"earning_path_class":\(settlementCapable ? "\"settlement_capable\"" : "\"not_earning_yet_catalog_or_receipt_path_exists\"")},"rate_card_version":"rates-v1","rate_card_generated_at":"\(rateCardGeneratedAt)","rate_card_key":"qwen3-8b","rate_source":"live_signed","prompt_rate_usd_per_million_tokens":0.2,"completion_rate_usd_per_million_tokens":0.4,"provider_share_bps":9000,"provider_prompt_payout_usd_per_million_tokens":0.18,"provider_completion_payout_usd_per_million_tokens":0.36,"economics_state":"\(economicsState)","demand_rank":7,"demand_weight":0.65,"ready_provider_count":4,"supply_deficit_score":1.5,"switch":\(switchAction),"prepare":\(Self.unavailableActionJSON()),"evaluate":\(evaluateAction),"adopt_recommendation":\(Self.unavailableActionJSON()),"cleanup_staging":\(Self.unavailableActionJSON())}
        """
    }

    private func localOnlyBYOMRowJSON(evaluateAction: String? = nil) -> String {
        """
        {"model_key":"local-candidate","served_model_id":"local/byom","display_model_id":"local/byom","action_model_id":"local-candidate","is_current":false,"weights_present_locally":true,"runtime_state":"ready","estimated_gb":3.0,"fit":"fits","disabled_reason":"local_inventory_only","warning_codes":["admission_state_not_settlement_capable"],"admission":{"state":"local_only","source":"local_default","coordinator_event_id":null,"state_observed_at":null,"catalog_economics_permitted":false,"settlement_capable":false},"provider_guidance":{"state_label_key":"byom.local.local_only","state_meaning_key":"byom.local.local_only_not_earning","next_action":"fix_local_blocker","transition_reason_code":null,"earning_path_class":"local_inventory_only"},"rate_card_version":null,"rate_card_generated_at":null,"rate_card_key":null,"rate_source":"none","prompt_rate_usd_per_million_tokens":null,"completion_rate_usd_per_million_tokens":null,"provider_share_bps":null,"provider_prompt_payout_usd_per_million_tokens":null,"provider_completion_payout_usd_per_million_tokens":null,"economics_state":"blocked","demand_rank":null,"demand_weight":null,"ready_provider_count":null,"supply_deficit_score":null,"switch":\(Self.unavailableActionJSON()),"prepare":\(Self.unavailableActionJSON()),"evaluate":\(evaluateAction ?? Self.unavailableActionJSON()),"adopt_recommendation":\(Self.unavailableActionJSON()),"cleanup_staging":\(Self.unavailableActionJSON())}
        """
    }

    private static func unavailableActionJSON() -> String {
        """
        {"available":false,"requires_confirmation":false,"transaction_kind":null,"transaction_id":null,"action_timeout_seconds":null,"estimated_bytes":null,"unavailable_reason":"action_unavailable"}
        """
    }

    private static func byomEvaluationJSON(candidateID: String) -> String {
        let promptDigest = String(repeating: "a", count: 64)
        return """
        {"schema":"provider_byom_evaluation.v1","generated_at":"2026-09-12T00:00:00Z","cli_version":"1.8.123","candidate_id":"\(candidateID)","runtime_source":"ollama_loopback","served_model_ref":"ollama:llama3.2:3b","catalog_model_key":"llama-3.2-3b","adapter_identity":"openai_compatible_loopback","health_result":"passed","latency_ms":100,"completion_tokens":8,"tokens_per_second":12.5,"request_count":1,"output_bytes":64,"usage_reporting_source":"runtime_reported","capability_results":{"chat_completions":{"result":"passed","source":"evaluation","reason_code":null}},"fit_estimate_source":"discovery_fit_state","mutation_summary":{"production_config_mutated":false,"coordinator_state_mutated":false,"production_model_switched":false,"runtime_started":false,"downloads_started":false,"temporary_files_created":false},"diagnostic_hashes":{"prompt_sha256":"\(promptDigest)","response_body_sha256":null},"provider_guidance":{"state_label_key":"byom.discovery.ready","state_meaning_key":"byom.discovery.local_only","next_action":"offer_dry_run","transition_reason_code":null,"earning_path_class":"local_inventory_only"},"offer_preconditions_appear_satisfied":true,"warnings":[]}
        """
    }

    private static func byomOfferDryRunJSON(candidateID: String) -> String {
        """
        {"schema":"model_admission_offer_dry_run.v1","generated_at":"2026-09-12T00:00:00Z","cli_version":"1.8.123","candidate_id":"\(candidateID)","served_model_ref":"ollama:llama3.2:3b","catalog_model_key":"llama-3.2-3b","would_submit":true,"likely_admission_state":"offerable","likely_admission_state_source":"local_default","provider_guidance":{"state_label_key":"byom.offer_dry_run.would_submit","state_meaning_key":"byom.offer_dry_run.catalog_path_missing_trusted_binding","next_action":"submit_offer","transition_reason_code":null,"earning_path_class":"not_earning_yet_catalog_or_receipt_path_exists"},"reason_code":null,"warnings":[]}
        """
    }

    private static func byomAdmissionStatusJSON(candidateID: String) -> String {
        """
        {"schema":"model_admission_status.v1","generated_at":"2026-09-12T00:00:00Z","cli_version":"1.8.123","provider_id":"provider-1","candidate_id":"\(candidateID)","served_model_ref":"ollama:llama3.2:3b","catalog_model_key":"llama-3.2-3b","admission_state":"offer_submitted","admission_state_source":"coordinator","coordinator_event_id":"event-1","state_observed_at":"2026-09-12T00:00:00Z","provider_guidance":{"state_label_key":"byom.admission.offer_submitted","state_meaning_key":"byom.admission.not_earning","next_action":"wait_for_coordinator","transition_reason_code":null,"earning_path_class":"not_earning_yet_catalog_or_receipt_path_exists"},"allowed_next_states":[],"warnings":[]}
        """
    }

    private func availableActionJSON(
        kind: String,
        timeout: Int,
        requiresConfirmation: Bool = true
    ) -> String {
        """
        {"available":true,"requires_confirmation":\(requiresConfirmation),"transaction_kind":"\(kind)","transaction_id":"c23c5d4c-3e4f-47ac-b72d-7f8f172747a0","action_timeout_seconds":\(timeout),"estimated_bytes":null,"unavailable_reason":null}
        """
    }

    private func peer(for capability: String) -> MalibuModelPeerEvidence {
        let manifest = MalibuModelCapabilityManifest.checkedIn
        let tier = manifest.tiers[capability]!
        return peer(capabilities: tier.localStatusCapabilities
            .union(tier.commandSchemas)
            .union(tier.controlFrameSchemas), binaryVersion: tier.firstSupportingBinaryVersion)
    }

    private func peer(for capabilities: [String]) -> MalibuModelPeerEvidence {
        let manifest = MalibuModelCapabilityManifest.checkedIn
        var declaredCapabilities = Set<String>()
        var binaryVersion: String?
        for capability in capabilities {
            let tier = manifest.tiers[capability]!
            declaredCapabilities.formUnion(tier.localStatusCapabilities)
            declaredCapabilities.formUnion(tier.commandSchemas)
            declaredCapabilities.formUnion(tier.controlFrameSchemas)
            if binaryVersion == nil
                || ProviderCLIVersion.compare(tier.firstSupportingBinaryVersion, binaryVersion!) == .descending {
                binaryVersion = tier.firstSupportingBinaryVersion
            }
        }
        return peer(capabilities: declaredCapabilities, binaryVersion: binaryVersion!)
    }

    private func peer(capabilities: Set<String>, binaryVersion: String) -> MalibuModelPeerEvidence {
        return MalibuModelPeerEvidence(
            binaryVersion: binaryVersion,
            capabilities: capabilities,
            contractCompatible: true,
            lifecycleOwner: "macprovider_cli",
            serviceInstanceID: "instance",
            servicePID: Int(getpid()),
            observedAt: Date(),
            observationValidForMS: 5_000,
            observationFresh: true
        )
    }

    private func testProviderPaths() -> ProviderPaths {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("malibu-model-management-tests-\(UUID().uuidString)", isDirectory: true)
        return ProviderPaths(
            configFile: root.appendingPathComponent("config.yaml"),
            controlSocket: root.appendingPathComponent("ctl.sock"),
            cliLogFile: root.appendingPathComponent("cli.log"),
            launchdStdoutLog: root.appendingPathComponent("out.log"),
            launchdStderrLog: root.appendingPathComponent("err.log"),
            appSupport: root,
            appMarkerFile: root.appendingPathComponent(".installed-by-app"),
            onboardingStateFile: root.appendingPathComponent("onboarding.json"),
            downloadsDirectory: root.appendingPathComponent("Downloads", isDirectory: true)
        )
    }

    private static func recentTimestamp() -> String {
        timestamp(offset: 2)
    }

    private static func timestamp(offset: TimeInterval) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date().addingTimeInterval(offset))
    }

    private func recommendationJSON() -> String {
        let hashA = String(repeating: "a", count: 64)
        let hashB = String(repeating: "b", count: 64)
        let hashC = String(repeating: "c", count: 64)
        return """
        {"schema_version":"autotune_recommend.v1","generated_at":"2026-08-09T00:00:00Z","hardware":{"machine":"Mac15,6","chip":"Apple M4 Pro","memory_gb":24,"bandwidth_tier":"B","detected":true,"os_version":"15.6","binary_version":"1.8.91"},"inputs":{"rate_card_version":"rates-v1","demand_rank_version":"demand-v1","candidate_catalog_version":"catalog-v1"},"recommended_model":"mlx-community/Qwen3-8B-4bit","prompt_rate_usd_per_million_tokens":0.2,"completion_rate_usd_per_million_tokens":0.4,"serve_config":{"model":"mlx-community/Qwen3-8B-4bit","model_artifact_path":"/private/cache/qwen3","model_artifact_sha256":"\(hashA)","model_catalog_key":"qwen3-8b","model_catalog_model_id":"mlx-community/Qwen3-8B-4bit","model_catalog_revision":"revision","model_catalog_sha256":"\(hashB)","model_catalog_version":"catalog-v1","model_catalog_hash":"\(hashC)","kv_bits":4,"max_context_override":4096,"max_concurrency_override":1,"donor_mode":false,"draft_model":null,"draft_model_artifact_sha256":null},"selected_explanation":\(Self.explanationJSON()),"alternative_explanations":[\(Self.alternativeJSON())],"donor_fallback_explanation":null,"candidates":[{"rank":1,"model":"mlx-community/Qwen3-8B-4bit","eligible":true,"confidence":"high","why":"Best measured provider score.","prompt_rate_usd_per_million_tokens":0.2,"completion_rate_usd_per_million_tokens":0.4,"tokens_per_second":42.5,"memory_headroom_gb":12,"raw_score":38250,"explanation":\(Self.explanationJSON())},{"rank":2,"model":"mlx-community/Other-Model-4bit","eligible":true,"confidence":"medium","why":"Eligible, but another model has stronger estimated earning potential on this Mac.","prompt_rate_usd_per_million_tokens":0.15,"completion_rate_usd_per_million_tokens":0.25,"tokens_per_second":42.5,"memory_headroom_gb":12,"raw_score":1000,"explanation":\(Self.alternativeCandidateExplanationJSON())}],"warnings":[]}
        """
    }

    private static func explanationJSON(
        summary: String = "Selected for the best estimated earning potential on this Mac.",
        score: Double = 38_250,
        lostReason: String = "selected_best_expected_earning_potential",
        confidence: String = "high"
    ) -> String {
        """
        {"summary":"\(summary)","warning_state":"ready","measured_tps":42.5,"throughput_source":"measured","memory_fit":{"required_gb":8,"total_gb":24,"safety_margin_gb":4,"headroom_gb":12},"demand_signal":{"rank":7,"weight":0.65,"recommendable":true,"min_provider_target":10,"ready_provider_count":4,"supply_deficit_multiplier":1.5},"rate_signal":{"prompt_rate_usd_per_million_tokens":0.2,"completion_rate_usd_per_million_tokens":0.4,"provider_share_bps":9000,"provider_completion_payout_usd_per_million_tokens":0.36},"earning_potential":{"score":\(score),"kind":"relative_ranking_score","note":"Estimated earning potential only; actual rewards depend on buyer demand, uptime, accepted work, and settlement."},"local_health":{"warnings":[]},"confidence":"\(confidence)","lost_reason":"\(lostReason)"}
        """
    }

    private static func alternativeCandidateExplanationJSON() -> String {
        explanationJSON(
            summary: "Eligible, but another model has stronger estimated earning potential on this Mac.",
            score: 1_000,
            lostReason: "lower_expected_earning_potential",
            confidence: "medium"
        )
    }

    private static func alternativeJSON(model: String = "mlx-community/Other-Model-4bit") -> String {
        """
        {"rank":2,"model":"\(model)","eligible":true,"lost_reason":"lower_expected_earning_potential","summary":"Eligible, but another model has stronger estimated earning potential on this Mac.","expected_earning_potential_score":1000}
        """
    }

    private func row(
        id: String,
        state: String,
        weightsPresentLocally: Bool,
        fit: String
    ) -> MalibuModelsListDocument.Row {
        MalibuModelsListDocument.Row(
            modelID: id,
            displayID: id,
            actionModelID: id,
            state: state,
            weightsPresentLocally: weightsPresentLocally,
            source: "status_response",
            fit: fit,
            estimatedGB: 4.0
        )
    }
}

// MARK: - #1816 Trusted Pool models

extension ModelManagementTests {
    private static let poolID = "AbCdEfGhIjKlMnOpQrStUv"
    private static let poolCandidateID = "byom_" + String(repeating: "a", count: 52)

    private func coordinatorBYOMRowJSON(
        candidateID: String = poolCandidateID,
        state: String,
        nextAction: String,
        earningPath: String,
        observedAt: String
    ) -> String {
        """
        {"model_key":"\(candidateID)","served_model_id":"llamacpp:my-model","display_model_id":"my-model","action_model_id":"\(candidateID)","is_current":false,"weights_present_locally":true,"runtime_state":"ready","estimated_gb":3.0,"fit":"fits","disabled_reason":"admission_state_not_settlement_capable","warning_codes":["admission_state_not_settlement_capable"],"admission":{"state":"\(state)","source":"coordinator","coordinator_event_id":"event-1","state_observed_at":"\(observedAt)","catalog_economics_permitted":false,"settlement_capable":false},"provider_guidance":{"state_label_key":"byom.admission.\(state)","state_meaning_key":"byom.admission.not_earning","next_action":"\(nextAction)","transition_reason_code":null,"earning_path_class":"\(earningPath)"},"rate_card_version":null,"rate_card_generated_at":null,"rate_card_key":null,"rate_source":"none","prompt_rate_usd_per_million_tokens":null,"completion_rate_usd_per_million_tokens":null,"provider_share_bps":null,"provider_prompt_payout_usd_per_million_tokens":null,"provider_completion_payout_usd_per_million_tokens":null,"economics_state":"blocked","demand_rank":null,"demand_weight":null,"ready_provider_count":null,"supply_deficit_score":null,"switch":\(Self.unavailableActionJSON()),"prepare":\(Self.unavailableActionJSON()),"evaluate":\(Self.unavailableActionJSON()),"adopt_recommendation":\(Self.unavailableActionJSON()),"cleanup_staging":\(Self.unavailableActionJSON())}
        """
    }

    // Exactly the coordinator's modelAdmissionPoolBindingObject key set.
    private static func poolBindingJSON(poolModelID: String = "pool/\(poolID)/my-model", scope: String = "pool") -> String {
        """
        {"binding_scope":"\(scope)","pool_id":"\(poolID)","pool_model_id":"\(poolModelID)","manifest_version":3,"manifest_core_digest":"\(String(repeating: "c", count: 64))","artifact_hash_algorithm":"macprovider.gguf-file.v1","artifact_hash":"\(String(repeating: "d", count: 64))","runtime_source":"llamacpp_loopback","prompt_rate_per_mtok":100,"prompt_cache_hit_rate_per_mtok":10,"completion_rate_per_mtok":400,"disclosure_class":"pool_attested_unverified","max_context_tokens":32768,"provider_account_id":"acct-creator","observed_catalog_model_key":null,"probe_evidence_digest":null}
        """
    }

    private static func poolStatusJSON(
        catalogModelKey: String = "null",
        earningPath: String = "pool_attested_earning",
        binding: String? = poolBindingJSON()
    ) -> String {
        let bindingField = binding.map { #","pool_binding":"# + $0 } ?? ""
        return """
        {"schema":"model_admission_status.v1","generated_at":"2026-10-01T00:00:00Z","cli_version":"1.8.208","provider_id":"provider-1","candidate_id":"\(poolCandidateID)","served_model_ref":"llamacpp:my-model","catalog_model_key":\(catalogModelKey),"admission_state":"catalog_priced","admission_state_source":"coordinator","coordinator_event_id":"event-1","state_observed_at":"2026-10-01T00:00:00Z","provider_guidance":{"state_label_key":"byom.admission.catalog_priced","state_meaning_key":"byom.admission.not_earning","next_action":"withdraw","transition_reason_code":null,"earning_path_class":"\(earningPath)"},"allowed_next_states":["withdrawn","revoked"],"warnings":[]\(bindingField)}
        """
    }

    private static func withdrawJSON(candidateID: String) -> String {
        """
        {"schema":"model_admission_withdraw.v1","generated_at":"2026-10-01T00:00:00Z","cli_version":"1.8.208","provider_id":"provider-1","candidate_id":"\(candidateID)","served_model_ref":"llamacpp:my-model","catalog_model_key":null,"idempotency_key":"idem-1","reason_code":"provider_requested","previous_admission_state":"offer_submitted","coordinator_event_id":"event-2","accepted_at":"2026-10-01T00:00:00Z","resulting_admission_state":"withdrawn","provider_guidance":{"state_label_key":"byom.admission.withdrawn","state_meaning_key":"byom.admission.not_earning","next_action":"submit_offer","transition_reason_code":"provider_requested","earning_path_class":"no_earning_path_in_v0_1"},"warnings":[]}
        """
    }

    private static func proposalJSON(candidateID: String, poolID: String = poolID) -> String {
        """
        {"schema":"pool_model_proposal.v1","generated_at":"2026-10-01T00:00:00Z","cli_version":"1.8.208","pool_id":"\(poolID)","provider_id":"provider-1","candidate_id":"\(candidateID)","served_model_ref":"llamacpp:my-model","runtime_source":"llamacpp_loopback","display_name":"my-model","catalog_model_key":null,"model_entry":{"pool_model_id":"pool/\(poolID)/my-model","artifact_hash_algorithm":"macprovider.gguf-file.v1","artifact_hash":"\(String(repeating: "d", count: 64))","allowed_runtime_sources":["llamacpp_loopback"],"license":null,"paid_serving_attested":null,"pricing":null,"disclosure_class":"pool_attested_unverified","max_context_tokens":32768},"creator_requirements":["license_spdx_or_licenseref_required"],"evidence":{"evaluation_digest_sha256":null,"known_answer_probe_evidence_sha256":null},"offer_status":null,"warnings":[]}
        """
    }

    private func decodeStatus(_ json: String) throws -> MalibuBYOMAdmissionStatusDocument {
        try JSONDecoder().decode(MalibuBYOMAdmissionStatusDocument.self, from: Data(json.utf8))
    }

    /// #1816 F1: the coordinator-generated SPEC-047-R011 statuses (shared with
    /// the CLI decoder tests) validate here too, including the pool-scoped
    /// `catalog_priced` next states, which a global status never may claim.
    func testSharedCoordinatorPoolStatusFixtureValidates() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let raw = try Data(contentsOf: repoRoot.appendingPathComponent("testdata/spec047/pool_scoped_status_v1.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let statuses = try XCTUnwrap(root["statuses"] as? [String: [String: Any]])
        for (name, object) in statuses {
            let candidateID = try XCTUnwrap(object["candidate_id"] as? String)
            let document = try JSONDecoder().decode(MalibuBYOMAdmissionStatusDocument.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertNoThrow(try document.validated(expectedCandidateID: candidateID), name)
        }
        var pooled = try XCTUnwrap(statuses["pool_scoped_catalog_priced"])
        let pooledDocument = try JSONDecoder().decode(MalibuBYOMAdmissionStatusDocument.self, from: JSONSerialization.data(withJSONObject: pooled))
        XCTAssertEqual(pooledDocument.allowedNextStates, ["catalog_priced", "withdrawn", "revoked"])
        XCTAssertNotNil(pooledDocument.validPoolBinding)
        pooled["allowed_next_states"] = ["catalog_priced", "settlement_capable"]
        let widened = try JSONDecoder().decode(MalibuBYOMAdmissionStatusDocument.self, from: JSONSerialization.data(withJSONObject: pooled))
        let candidateID = try XCTUnwrap(pooled["candidate_id"] as? String)
        XCTAssertThrowsError(try widened.validated(expectedCandidateID: candidateID))

        let global = Self.poolStatusJSON(catalogModelKey: #""qwen3-8b""#, earningPath: "not_earning_yet_catalog_or_receipt_path_exists", binding: nil)
            .replacingOccurrences(of: #""allowed_next_states":["withdrawn","revoked"]"#, with: #""allowed_next_states":["catalog_priced","withdrawn","revoked"]"#)
        XCTAssertThrowsError(try decodeStatus(global).validated(expectedCandidateID: Self.poolCandidateID))
    }

    func testPoolScopedStatusDecodesAndFailsClosed() throws {
        let status = try decodeStatus(Self.poolStatusJSON())
        XCTAssertNoThrow(try status.validated(expectedCandidateID: Self.poolCandidateID))
        XCTAssertEqual(status.validPoolBinding?.poolID, Self.poolID)
        XCTAssertEqual(status.validPoolBinding?.manifestCoreDigest, String(repeating: "c", count: 64))
        XCTAssertEqual(status.validPoolBinding?.completionRatePerMtok, 400)
        let rejected = [
            Self.poolStatusJSON(binding: nil),
            Self.poolStatusJSON(catalogModelKey: #""qwen3-8b""#),
            Self.poolStatusJSON(binding: Self.poolBindingJSON(poolModelID: "pool/ZZCdEfGhIjKlMnOpQrStUv/my-model")),
            Self.poolStatusJSON(binding: Self.poolBindingJSON(scope: "global")),
        ]
        for json in rejected {
            let document = try decodeStatus(json)
            XCTAssertThrowsError(try document.validated(expectedCandidateID: Self.poolCandidateID), json)
        }
        let extraKey = Self.poolStatusJSON(binding: Self.poolBindingJSON().replacingOccurrences(of: "}", with: #","extra":1}"#))
        XCTAssertThrowsError(try decodeStatus(extraKey))
        let legacyDigestName = Self.poolStatusJSON(binding: Self.poolBindingJSON().replacingOccurrences(of: "manifest_core_digest", with: "core_digest"))
        XCTAssertThrowsError(try decodeStatus(legacyDigestName))
        let missingNullable = Self.poolStatusJSON(binding: Self.poolBindingJSON().replacingOccurrences(of: #","probe_evidence_digest":null"#, with: ""))
        XCTAssertThrowsError(try decodeStatus(missingNullable))
        let topLevelScope = Self.poolStatusJSON().replacingOccurrences(of: #""schema":"#, with: #""binding_scope":"pool","schema":"#)
        XCTAssertThrowsError(try decodeStatus(topLevelScope))
    }

    func testPoolEarningRowUsesPoolCopyAndOnlyForCoordinatorCatalogPriced() throws {
        let observedAt = ModelManagementTests.recentTimestamp()
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [coordinatorBYOMRowJSON(state: "catalog_priced", nextAction: "withdraw", earningPath: "pool_attested_earning", observedAt: observedAt)], generatedAt: observedAt).utf8)
        )
        let row = try XCTUnwrap(try document.validated().rowsForMalibu(currentModelID: nil, warmSwapAvailable: true).first)
        XCTAssertEqual(row.earningPathClass, "pool_attested_earning", "the row passes per-row validation")
        XCTAssertNil(row.earningVerdict, "pool-positive copy must wait for binding-aware status readback so it can name the pool")
        XCTAssertEqual(row.poolEligibilityDisplayLine(binding: nil), "Pool eligibility unavailable; refresh status.")
        XCTAssertTrue(row.earningDisclosure?.contains("not a network catalog model") == true)
        XCTAssertTrue((row.earningDisclosure ?? "").localizedCaseInsensitiveContains("pool-attested"))
        XCTAssertFalse((row.earningDisclosure ?? "").localizedCaseInsensitiveContains("qualifying settled requests"))
        XCTAssertFalse((row.earningVerdict ?? "").localizedCaseInsensitiveContains("current earnings"))
        XCTAssertFalse((row.earningDisclosure ?? "").localizedCaseInsensitiveContains("guaranteed earnings"))
        XCTAssertEqual(row.blockReason, "Pool-priced by its Trusted Pool creator; no network catalog rate applies.")
        XCTAssertTrue(row.canWithdraw)
        XCTAssertFalse(row.canProposeToPool)
        let bindingStatus = try decodeStatus(Self.poolStatusJSON())
        let line = row.poolEligibilityDisplayLine(binding: try XCTUnwrap(bindingStatus.validPoolBinding))
        XCTAssertTrue(try XCTUnwrap(line).contains("Eligible to earn on pool \(Self.poolID)"))
        XCTAssertTrue(try XCTUnwrap(line).contains("qualifying settled requests"))
        XCTAssertTrue(try XCTUnwrap(line).contains("pool-attested, not network-verified"))

        let inactiveDocument = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [coordinatorBYOMRowJSON(state: "catalog_priced", nextAction: "withdraw", earningPath: "no_earning_path_in_v0_1", observedAt: observedAt)], generatedAt: observedAt).utf8)
        )
        let inactiveRow = try XCTUnwrap(try inactiveDocument.validated().rowsForMalibu(currentModelID: nil, warmSwapAvailable: true).first)
        let inactiveLine = inactiveRow.poolEligibilityDisplayLine(binding: try XCTUnwrap(bindingStatus.validPoolBinding))
        XCTAssertTrue(try XCTUnwrap(inactiveLine).contains("not currently eligible on this pool"))
        XCTAssertFalse(try XCTUnwrap(inactiveLine).contains("not earning right now"))

        // Pool eligibility never validates outside a coordinator catalog_priced binding.
        let forged = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [coordinatorBYOMRowJSON(state: "network_admitted_unsettled", nextAction: "withdraw", earningPath: "pool_attested_earning", observedAt: observedAt)], generatedAt: observedAt).utf8)
        )
        let degraded = try XCTUnwrap(try forged.validated().rowsForMalibu(currentModelID: nil, warmSwapAvailable: true).first)
        XCTAssertEqual(degraded.warningCodes, ["projection_unsupported"])
        XCTAssertNil(degraded.earningPathClass)
    }

    func testLocalOnlyRowOffersPoolProposalWithoutCLIOnlyCopy() throws {
        let document = try JSONDecoder().decode(
            MalibuModelCatalogEconomicsDocument.self,
            from: Data(catalogEconomicsJSON(rows: [localOnlyBYOMRowJSON()]).utf8)
        )
        let row = try XCTUnwrap(MalibuModelRow(economics: try document.validated(now: ModelTestTimestamp.date).rows[0], currentModelID: nil, warmSwapAvailable: true))
        XCTAssertTrue(row.canProposeToPool)
        XCTAssertFalse(row.canWithdraw)
        XCTAssertFalse((row.blockReason ?? "").contains("CLI-only"))
    }

    func testAdapterSettingsValidateAndBecomeCLIArguments() throws {
        var settings = MalibuBYOMAdapterSettings()
        XCTAssertEqual(settings.cliArguments, [])
        settings.llamacppModelRoot = " /Users/me/models "
        settings.llamacppOrigin = "http://127.0.0.1:8081"
        settings.openaiCompatibleOrigin = "http://[::1]:8000"
        let valid = try settings.validated()
        XCTAssertEqual(valid.cliArguments, [
            "--llamacpp-model-root", "/Users/me/models",
            "--llamacpp-origin", "http://127.0.0.1:8081",
            "--openai-compatible-origin", "http://[::1]:8000",
        ])
        XCTAssertEqual(valid.proposeArguments, ["--llamacpp-model-root", "/Users/me/models", "--llamacpp-origin", "http://127.0.0.1:8081"])
        for bad in ["http://example.com:80", "https://127.0.0.1:8080", "http://127.0.0.1", "http://127.0.0.1:80/path", "http://user@127.0.0.1:80"] {
            var candidate = MalibuBYOMAdapterSettings()
            candidate.lmstudioOrigin = bad
            XCTAssertThrowsError(try candidate.validated(), bad)
        }
        var relative = MalibuBYOMAdapterSettings()
        relative.llamacppModelPath = "models/x.gguf"
        XCTAssertThrowsError(try relative.validated())
    }

    @MainActor
    func testWithdrawRunsTypedCLIWithdrawalAndAdapterArguments() async throws {
        let timestamp = Self.recentTimestamp()
        let row = coordinatorBYOMRowJSON(state: "offer_submitted", nextAction: "wait_for_coordinator", earningPath: "no_earning_path_in_v0_1", observedAt: timestamp)
        let cli = FakeModelCLI(results: [
            ModelCLIResult(exitCode: 0, stdout: catalogEconomicsJSON(rows: [row], generatedAt: timestamp), stderr: ""),
            ModelCLIResult(exitCode: 0, stdout: Self.withdrawJSON(candidateID: Self.poolCandidateID), stderr: ""),
            ModelCLIResult(exitCode: 0, stdout: catalogEconomicsJSON(rows: [row], generatedAt: timestamp, projectionSequence: 2), stderr: ""),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.withdraw.\(UUID().uuidString)")!
        )
        var settings = MalibuBYOMAdapterSettings()
        settings.llamacppModelRoot = "/Users/me/models"
        try store.setBYOMAdapterSettings(settings)
        await store.refresh(
            currentModelID: "other/model",
            peer: peer(for: [MalibuModelCapabilityManifest.readySwitch, MalibuModelCapabilityManifest.catalogEconomics])
        )
        let target = try XCTUnwrap(store.rows.first { $0.id == Self.poolCandidateID })
        XCTAssertTrue(target.canWithdraw)
        await store.withdraw(target)
        let configPath = cli.invocations[0][4]
        XCTAssertEqual(Array(cli.invocations[0].suffix(2)), ["--llamacpp-model-root", "/Users/me/models"])
        XCTAssertEqual(cli.invocations[1], [
            "models", "admission", "withdraw", Self.poolCandidateID, "--yes", "--json", "--config", configPath,
            "--llamacpp-model-root", "/Users/me/models",
        ])
        XCTAssertEqual(cli.invocations.count, 3, "the store refreshes after a withdrawal")
    }

    @MainActor
    func testProposeRunsTypedCLIProposalAndKeepsTheExactBundle() async throws {
        let cli = FakeModelCLI(results: [
            ModelCLIResult(exitCode: 0, stdout: catalogEconomicsJSON(rows: [localOnlyBYOMRowJSON()], generatedAt: Self.recentTimestamp()), stderr: ""),
            ModelCLIResult(exitCode: 0, stdout: Self.proposalJSON(candidateID: "local-candidate"), stderr: ""),
            ModelCLIResult(exitCode: 0, stdout: catalogEconomicsJSON(rows: [localOnlyBYOMRowJSON()], generatedAt: Self.recentTimestamp(), projectionSequence: 2), stderr: ""),
            ModelCLIResult(exitCode: 2, stdout: "", stderr: "models propose: openai_compatible_loopback has no exact artifact identity a pool entry can name\n"),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.propose.\(UUID().uuidString)")!
        )
        await store.refresh(
            currentModelID: "other/model",
            peer: peer(for: [MalibuModelCapabilityManifest.readySwitch, MalibuModelCapabilityManifest.catalogEconomics])
        )
        let row = try XCTUnwrap(store.rows.first { $0.id == "local-candidate" })
        await store.propose(row, poolID: "not-a-pool")
        XCTAssertEqual(cli.invocations.count, 1, "an invalid pool id never reaches the CLI")

        await store.propose(row, poolID: " \(Self.poolID) ")
        let configPath = cli.invocations[0][4]
        XCTAssertEqual(cli.invocations[1], ["models", "propose", "local-candidate", "--pool", Self.poolID, "--yes", "--json", "--config", configPath])
        let proposal = try XCTUnwrap(store.poolProposal)
        XCTAssertEqual(proposal.poolModelID, "pool/\(Self.poolID)/my-model")
        XCTAssertEqual(proposal.bundleJSON, Self.proposalJSON(candidateID: "local-candidate"))
        XCTAssertEqual(cli.invocations[2].prefix(3), ["models", "catalog-economics", "--json"], "successful proposal refreshes the list before preserving the proposal-ready copy")
        XCTAssertTrue(store.statusLine.contains("signing is required before this model can become eligible to earn on that pool"))
        XCTAssertTrue(store.statusLine.contains("qualifying settled requests"))
        XCTAssertTrue(store.statusLine.contains("while the pool requirements are met"))
        XCTAssertFalse(store.statusLine.localizedCaseInsensitiveContains("guaranteed earnings"))

        store.dismissPoolProposal()
        let refreshed = try XCTUnwrap(store.rows.first { $0.id == "local-candidate" })
        await store.propose(refreshed, poolID: Self.poolID)
        XCTAssertNil(store.poolProposal)
        XCTAssertEqual(store.statusLine, "models propose: openai_compatible_loopback has no exact artifact identity a pool entry can name")
    }

    @MainActor
    func testProposalRefreshDoesNotRestoreDismissedProposalNotice() async throws {
        let cli = FakeModelCLI(
            results: [
                ModelCLIResult(exitCode: 0, stdout: catalogEconomicsJSON(rows: [localOnlyBYOMRowJSON()], generatedAt: Self.recentTimestamp()), stderr: ""),
                ModelCLIResult(exitCode: 0, stdout: Self.proposalJSON(candidateID: "local-candidate"), stderr: ""),
                ModelCLIResult(exitCode: 0, stdout: catalogEconomicsJSON(rows: [localOnlyBYOMRowJSON()], generatedAt: Self.recentTimestamp(), projectionSequence: 2), stderr: ""),
            ],
            returnDelaysNanoseconds: [nil, nil, 100_000_000]
        )
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.proposeDismissed.\(UUID().uuidString)")!
        )
        await store.refresh(
            currentModelID: "other/model",
            peer: peer(for: [MalibuModelCapabilityManifest.readySwitch, MalibuModelCapabilityManifest.catalogEconomics])
        )
        let row = try XCTUnwrap(store.rows.first { $0.id == "local-candidate" })

        let proposeTask = Task { @MainActor in
            await store.propose(row, poolID: Self.poolID)
        }
        for _ in 0..<2_000 {
            if cli.invocations.count >= 3 { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(cli.invocations.count, 3, "proposal reached the delayed list refresh")
        store.dismissPoolProposal()
        await proposeTask.value

        XCTAssertNil(store.poolProposal)
        XCTAssertFalse(store.statusLine.contains("signing is required before this model can become eligible to earn on that pool"))
    }

    @MainActor
    func testRefreshReadsBackThePoolBindingForPoolEarningRows() async throws {
        let timestamp = Self.recentTimestamp()
        let row = coordinatorBYOMRowJSON(state: "catalog_priced", nextAction: "withdraw", earningPath: "pool_attested_earning", observedAt: timestamp)
        let cli = FakeModelCLI(results: [
            ModelCLIResult(exitCode: 0, stdout: catalogEconomicsJSON(rows: [row], generatedAt: timestamp), stderr: ""),
            ModelCLIResult(exitCode: 0, stdout: Self.poolStatusJSON(), stderr: ""),
        ])
        let store = ModelManagementStore(
            cli: cli,
            paths: testProviderPaths(),
            defaults: UserDefaults(suiteName: "ModelManagementTests.poolBinding.\(UUID().uuidString)")!
        )
        await store.refresh(
            currentModelID: "other/model",
            peer: peer(for: [MalibuModelCapabilityManifest.readySwitch, MalibuModelCapabilityManifest.catalogEconomics])
        )
        XCTAssertEqual(cli.invocations[1].prefix(4), ["models", "admission", "status", Self.poolCandidateID])
        XCTAssertEqual(store.poolBindings[Self.poolCandidateID]?.poolModelID, "pool/\(Self.poolID)/my-model")
        let refreshed = try XCTUnwrap(store.rows.first { $0.id == Self.poolCandidateID })
        let displayLine = try XCTUnwrap(refreshed.poolEligibilityDisplayLine(binding: store.poolBindings[Self.poolCandidateID]))
        XCTAssertTrue(displayLine.contains("Eligible to earn on pool \(Self.poolID)"))
        XCTAssertTrue(displayLine.contains("qualifying settled requests"))
        XCTAssertNil(refreshed.earningVerdict)
    }

    @MainActor
    func testPoolBindingReadbackFailuresLeaveBindingAwareUnavailableCopy() async throws {
        let timestamp = Self.recentTimestamp()
        let row = coordinatorBYOMRowJSON(state: "catalog_priced", nextAction: "withdraw", earningPath: "pool_attested_earning", observedAt: timestamp)
        let cases: [(name: String, status: ModelCLIResult)] = [
            ("status failure", ModelCLIResult(exitCode: 2, stdout: "", stderr: "status failed")),
            ("malformed", ModelCLIResult(exitCode: 0, stdout: "{}", stderr: "")),
            ("no binding", ModelCLIResult(exitCode: 0, stdout: Self.poolStatusJSON(binding: nil), stderr: "")),
            ("mismatched eligibility", ModelCLIResult(exitCode: 0, stdout: Self.poolStatusJSON(earningPath: "no_earning_path_in_v0_1"), stderr: "")),
        ]
        for item in cases {
            let cli = FakeModelCLI(results: [
                ModelCLIResult(exitCode: 0, stdout: catalogEconomicsJSON(rows: [row], generatedAt: timestamp), stderr: ""),
                item.status,
            ])
            let store = ModelManagementStore(
                cli: cli,
                paths: testProviderPaths(),
                defaults: UserDefaults(suiteName: "ModelManagementTests.poolBindingFailure.\(item.name).\(UUID().uuidString)")!
            )
            await store.refresh(
                currentModelID: "other/model",
                peer: peer(for: [MalibuModelCapabilityManifest.readySwitch, MalibuModelCapabilityManifest.catalogEconomics])
            )
            let refreshed = try XCTUnwrap(store.rows.first { $0.id == Self.poolCandidateID }, item.name)
            XCTAssertNil(store.poolBindings[Self.poolCandidateID], item.name)
            XCTAssertNil(refreshed.earningVerdict, item.name)
            XCTAssertEqual(refreshed.poolEligibilityDisplayLine(binding: store.poolBindings[Self.poolCandidateID]), "Pool eligibility unavailable; refresh status.", item.name)
        }
    }

    func testSafeCLIReasonStripsControlCharactersAndBoundsLength() {
        XCTAssertNil(ModelManagementStore.safeCLIReason("\n  \n"))
        XCTAssertEqual(ModelManagementStore.safeCLIReason("line\u{1b}[31m one\nline two"), "line[31m one")
        XCTAssertEqual(ModelManagementStore.safeCLIReason(String(repeating: "x", count: 500))?.count, 240)
    }
}

private enum ModelTestTimestamp {
    static let fractional = "2026-08-08T00:00:00.123Z"
    static let date = ISO8601DateFormatter().date(from: "2026-08-09T00:00:00Z")!
}

@MainActor
private final class HangingModelCLI: MalibuModelCLIRunning {
    private(set) var cancelled = false
    private var waiter: CheckedContinuation<ModelCLIResult, Never>?

    func run(
        arguments: [String],
        peer: MalibuModelPeerEvidence?,
        stdinData: Data?,
        priority: ModelCLIWorkPriority,
        onLine: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> ModelCLIResult {
        await withCheckedContinuation { waiter = $0 }
    }

    func cancelCurrentOperation() {
        cancelled = true
        waiter?.resume(returning: ModelCLIResult(exitCode: 15, stdout: "", stderr: ""))
        waiter = nil
    }
}

private final class FakeModelCLI: MalibuModelCLIRunning {
    var invocations: [[String]] = []
    var onRun: (() -> Void)?
    private var results: [ModelCLIResult]
    private let returnDelaysNanoseconds: [UInt64?]

    init(results: [ModelCLIResult], returnDelaysNanoseconds: [UInt64?] = []) {
        self.results = results
        self.returnDelaysNanoseconds = returnDelaysNanoseconds
    }

    func run(
        arguments: [String],
        peer: MalibuModelPeerEvidence?,
        stdinData: Data?,
        priority: ModelCLIWorkPriority,
        onLine: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> ModelCLIResult {
        let invocationIndex = invocations.count
        invocations.append(arguments)
        onRun?()
        guard !results.isEmpty else {
            return ModelCLIResult(exitCode: 1, stdout: "", stderr: "missing fake result")
        }
        let result = results.removeFirst()
        if invocationIndex < returnDelaysNanoseconds.count,
           let delay = returnDelaysNanoseconds[invocationIndex] {
            try await Task.sleep(nanoseconds: delay)
        }
        for line in result.stdout.split(whereSeparator: \.isNewline) {
            onLine(String(line))
        }
        return result
    }
}

/// Delivers fixed `prepare-catalog` lines, one at a time, and records them.
@MainActor
private final class ScriptedDownloadCLI: MalibuModelCLIRunning {
    var invocations: [[String]] = []
    var onLine: (() -> Void)?
    private let lines: [String]
    private let exitCode: Int32

    init(lines: [String], exitCode: Int32) {
        self.lines = lines
        self.exitCode = exitCode
    }

    func run(
        arguments: [String],
        peer: MalibuModelPeerEvidence?,
        stdinData: Data?,
        priority: ModelCLIWorkPriority,
        onLine deliver: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> ModelCLIResult {
        invocations.append(arguments)
        for line in lines {
            deliver(line)
            onLine?()
        }
        return ModelCLIResult(exitCode: exitCode, stdout: lines.joined(separator: "\n"), stderr: "")
    }
}

/// Runs until cancelled; on cancel it reports the CLI's cancelled events.
@MainActor
private final class CancellableDownloadCLI: MalibuModelCLIRunning {
    private(set) var cancelled = false
    private let emitsOnCancel: Bool
    private var waiter: CheckedContinuation<ModelCLIResult, Never>?
    private var deliver: (@MainActor @Sendable (String) -> Void)?

    init(emitsOnCancel: Bool = true) {
        self.emitsOnCancel = emitsOnCancel
    }

    func run(
        arguments: [String],
        peer: MalibuModelPeerEvidence?,
        stdinData: Data?,
        priority: ModelCLIWorkPriority,
        onLine: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> ModelCLIResult {
        deliver = onLine
        return await withCheckedContinuation { waiter = $0 }
    }

    func cancelCurrentOperation() {
        cancelled = true
        let tx = "8d3c5d4c-3e4f-47ac-b72d-7f8f172747a0"
        if emitsOnCancel {
            for (sequence, state) in [(1, "cancel_requested"), (2, "cancelled")] {
                deliver?(#"{"schema":"model_catalog_transaction_event.v1","transaction_id":"\#(tx)","transaction_kind":"prepare_model","model_key":"qwen/qwen3-8b","event_sequence":\#(sequence),"emitted_at":"2027-01-15T08:00:00Z","state":"\#(state)","progress":null,"error_code":null,"warning_code":null}"#)
            }
        }
        waiter?.resume(returning: ModelCLIResult(exitCode: emitsOnCancel ? 130 : 15, stdout: "", stderr: ""))
        waiter = nil
    }
}

/// Throws as a launch refused after Cancel (a latched one-shot runner).
@MainActor
private final class ThrowingDownloadCLI: MalibuModelCLIRunning {
    var onRun: (() -> Void)?

    func run(
        arguments: [String],
        peer: MalibuModelPeerEvidence?,
        stdinData: Data?,
        priority: ModelCLIWorkPriority,
        onLine: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> ModelCLIResult {
        onRun?()
        throw CancellationError()
    }
}
