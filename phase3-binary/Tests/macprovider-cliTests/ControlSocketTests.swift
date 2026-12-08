import ArgumentParser
import Darwin
import Foundation
import MacProviderCore
import XCTest
@testable import MacProviderCLILib

final class ControlSocketTests: XCTestCase {
    func testEncodeDecodeSwitchRequest() throws {
        try assertRoundTrip(.switchRequest(targetModelID: "model-A", requestedAtMs: 123))
    }

    func testEncodeDecodeStatusRequest() throws {
        try assertRoundTrip(.statusRequest)
    }

    func testEncodeDecodeRewardAuditFrames() throws {
        let page = try JSONDecoder().decode(
            ProviderWalletAuditPageSummary.self,
            from: Data("""
            {
              "events": [{
                "id":"mra_2",
                "occurred_at":"2026-09-10T01:02:03Z",
                "event_type":"malibu_accrual_inserted",
                "amount_malibu":"1.25000000",
                "withdrawal_hold_reason":"per_wallet_daily_cap",
                "source_reason":"malibu_verified_useful_work_v0_2",
                "summary":"Verified useful work reward recorded."
              }],
              "next_before_id":"mra_1"
            }
            """.utf8)
        )

        try assertRoundTrip(.rewardAuditRequest(beforeID: nil))
        try assertRoundTrip(.rewardAuditRequest(beforeID: "mra_2"))
        try assertRoundTrip(.rewardAuditResponse(page))
        try assertRoundTrip(.rewardAuditError(code: .authenticationRequired, retryAfterSeconds: nil))
        try assertRoundTrip(.rewardAuditError(code: .rateLimited, retryAfterSeconds: 15))
    }

    func testDecodeRewardAuditRequestRejectsMalformedCursor() {
        XCTAssertThrowsError(
            try ControlSocketCodec.decode(Data(#"{"type":"reward_audit_request","before_id":"mra_01"}"#.utf8))
        )
    }

    func testDecodeRewardAuditResponseIgnoresUnknownFields() throws {
        let frame = try ControlSocketCodec.decode(Data("""
        {
          "type":"reward_audit_response",
          "events":[{
            "id":"mra_1",
            "occurred_at":"2026-09-10T01:02:03Z",
            "event_type":"malibu_accrual_inserted",
            "source_reason":"malibu_bootstrap_tick",
            "summary":"Bootstrap reward recorded.",
            "future_event_field":true
          }],
          "future_page_field":"ignored"
        }
        """.utf8))
        guard case let .rewardAuditResponse(page) = frame else {
            return XCTFail("expected reward audit response")
        }
        XCTAssertEqual(page.events.map(\.id), ["mra_1"])
    }

    func testEncodeDecodeRotateReceiptKeyRequest() throws {
        try assertRoundTrip(.rotateReceiptKeyRequest(providerID: "provider-a"))
    }

    func testEncodeDecodeRotateReceiptKeyResultAccepted() throws {
        try assertRoundTrip(.rotateReceiptKeyResult(status: .accepted, error: nil))
    }

    func testEncodeDecodeRotateReceiptKeyResultRejected() throws {
        try assertRoundTrip(.rotateReceiptKeyResult(status: .rejected, error: "rotation failed"))
    }

    func testEncodeDecodeRotateReceiptKeyResultCommittedUnconfirmed() throws {
        try assertRoundTrip(.rotateReceiptKeyResult(status: .committedUnconfirmed, error: "publication unconfirmed"))
    }

    func testEncodeDecodeSwitchAckAccepted() throws {
        try assertRoundTrip(.switchAck(accepted: true, reason: nil, currentTarget: nil, secondsRemaining: nil))
    }

    func testEncodeDecodeSwitchAckLoadingInProgress() throws {
        let data = try ControlSocketCodec.encode(.switchAck(
            accepted: false,
            reason: .loadingInProgress,
            currentTarget: "model-B",
            secondsRemaining: nil
        ))
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""current_target":"model-B""#))
        XCTAssertEqual(try ControlSocketCodec.decode(data), .switchAck(
            accepted: false,
            reason: .loadingInProgress,
            currentTarget: "model-B",
            secondsRemaining: nil
        ))
    }

    func testEncodeDecodeSwitchAckCooldown() throws {
        let data = try ControlSocketCodec.encode(.switchAck(
            accepted: false,
            reason: .cooldown,
            currentTarget: nil,
            secondsRemaining: 7
        ))
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""seconds_remaining":7"#))
        XCTAssertEqual(try ControlSocketCodec.decode(data), .switchAck(
            accepted: false,
            reason: .cooldown,
            currentTarget: nil,
            secondsRemaining: 7
        ))
    }

    func testEncodeDecodeSwitchAckNotInSupportedModels() throws {
        try assertRoundTrip(.switchAck(
            accepted: false,
            reason: .notInSupportedModels,
            currentTarget: nil,
            secondsRemaining: nil
        ))
    }

    func testEncodeDecodeSwitchProgressLoading() throws {
        try assertRoundTrip(.switchProgress(state: .loading, elapsedMs: 11, reason: nil))
    }

    func testEncodeDecodeSwitchProgressFailed() throws {
        let data = try ControlSocketCodec.encode(.switchProgress(state: .failed, elapsedMs: 22, reason: "oom"))
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""reason":"oom""#))
        XCTAssertEqual(
            try ControlSocketCodec.decode(data),
            .switchProgress(state: .failed, elapsedMs: 22, reason: "oom")
        )
    }

    func testSwitchProgressLoadedCarriesServedContextOnlyWhenLoaded() throws {
        let loaded = ControlSocketFrame.switchProgress(
            state: .loaded, elapsedMs: 5, reason: nil, maxContextTokens: 200_000, maxContextSource: "recommendation_adoption"
        )
        try assertRoundTrip(loaded)
        let text = String(decoding: try ControlSocketCodec.encode(loaded), as: UTF8.self)
        XCTAssertTrue(text.contains(#""max_context_tokens":200000"#), text)
        XCTAssertTrue(text.contains(#""max_context_source":"recommendation_adoption""#), text)

        // Additive: a loaded frame from an older serve decodes without them,
        // and no other state ever carries them.
        XCTAssertEqual(
            try ControlSocketCodec.decode(Data(#"{"type":"switch_progress","state":"loaded","elapsed_ms":5}"#.utf8)),
            .switchProgress(state: .loaded, elapsedMs: 5, reason: nil)
        )
        let loading = String(decoding: try ControlSocketCodec.encode(.switchProgress(
            state: .loading, elapsedMs: 1, reason: nil, maxContextTokens: 1, maxContextSource: "operator_config"
        )), as: UTF8.self)
        XCTAssertFalse(loading.contains("max_context"), loading)
    }

    func testServerSwitchLoadedFrameReportsTheContextTheRuntimeApplied() async throws {
        let socketPath = try makeSocketPath()
        let providerStatus = ProviderStatus(
            modelID: "old-model",
            modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 32_768, maxConcurrencyOverride: 1, maxContextSource: .recommendationApply),
            modelHash: "hash"
        )
        let runtime = ModelRuntime(
            modelID: "old-model",
            maxContextTokensOverride: 32_768,
            warmSwapEnabled: true,
            switchMaxContextByTarget: ["new-model": 200_000],
            loader: { _ in throw ControlSocketTestError.unexpectedContainerLoader },
            testLoader: { target in (target, "hash") }
        )
        await runtime.setProviderStatus(providerStatus)
        let server = makeServer(socketPath: socketPath, modelRuntime: runtime)
        try await server.start()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.switchRequest(targetModelID: "new-model", requestedAtMs: Int64(Date().timeIntervalSince1970 * 1000)))
        var terminal: ControlSocketFrame?
        for _ in 0..<8 {
            let frame = try await connection.receive(timeout: 5)
            if case let .switchProgress(state, _, _, _, _) = frame, state == .loaded || state == .failed {
                terminal = frame
                break
            }
        }
        await connection.close()
        await server.stop()

        guard case let .switchProgress(state, _, _, tokens, source) = try XCTUnwrap(terminal) else {
            return XCTFail("no terminal switch frame")
        }
        XCTAssertEqual(state, .loaded)
        XCTAssertEqual(tokens, 200_000)
        XCTAssertEqual(source, "recommendation_adoption")
    }

    func testEncodeDecodeStatusResponseReady() throws {
        try assertRoundTrip(.statusResponse(currentModelID: "model-A", runtimeState: .ready))
        try assertRoundTrip(.modelsRequest)
        try assertRoundTrip(.modelsResponse(
            modelIDs: ["model-A"],
            supportedModelIDs: ["model-A", "model-B"]
        ))
    }

    func testEncodeDecodeModelAdoptionFrames() throws {
        let authority = makeAdoptionAuthority()
        try assertRoundTrip(.prepareModelAdoptionRequest(authority))
        try assertRoundTrip(.prepareModelAdoptionResult(ModelAdoptionPrepareResultWire(
            transactionID: authority.transactionID,
            accepted: true,
            reason: nil,
            targetModelID: authority.targetModelID,
            targetArtifactPath: authority.targetArtifactPath,
            targetArtifactSHA256: authority.targetArtifactSHA256,
            targetCatalogRevision: authority.targetCatalogRevision,
            serveKnobsSHA256: authority.serveKnobsSHA256,
            catalogIdentitySHA256: authority.catalogIdentitySHA256
        )))
        try assertRoundTrip(.applyModelAdoptionRequest(transactionID: authority.transactionID, requestedAtMs: 456))
        try assertRoundTrip(.cancelModelAdoptionRequest(transactionID: authority.transactionID, requestedAtMs: 457))
        try assertRoundTrip(.cancelModelAdoptionResult(
            transactionID: authority.transactionID,
            accepted: true,
            reason: nil
        ))
        try assertRoundTrip(.finalizeModelAdoptionRequest(
            transactionID: authority.transactionID,
            requestedAtMs: 458
        ))
        try assertRoundTrip(.finalizeModelAdoptionResult(
            transactionID: authority.transactionID,
            accepted: true,
            reason: nil
        ))
        try assertRoundTrip(.claimModelAdoptionRecoveryRequest(
            transactionID: authority.transactionID,
            fromModelID: authority.expectedIncumbentModelID,
            targetModelID: authority.targetModelID,
            requestedAtMs: 459
        ))
        try assertRoundTrip(.claimModelAdoptionRecoveryResult(
            transactionID: authority.transactionID,
            accepted: true,
            reason: nil,
            currentModelID: authority.targetModelID,
            runtimeState: .ready
        ))
        try assertRoundTrip(.modelAdoptionProgress(ModelAdoptionProgressWire(
            transactionID: authority.transactionID,
            state: "loaded",
            elapsedMS: 7,
            reason: nil,
            targetModelID: authority.targetModelID,
            targetArtifactPath: authority.targetArtifactPath,
            targetArtifactSHA256: authority.targetArtifactSHA256,
            targetCatalogRevision: authority.targetCatalogRevision,
            serveKnobsSHA256: authority.serveKnobsSHA256,
            catalogIdentitySHA256: authority.catalogIdentitySHA256,
            loadedModelID: authority.targetModelID,
            loadedModelSHA256: authority.targetArtifactSHA256
        )))
    }

    func testDecodeRejectsMissingType() {
        XCTAssertThrowsError(try ControlSocketCodec.decode(Data(#"{"target_model_id":"X"}"#.utf8))) { error in
            XCTAssertEqual(error as? ControlSocketError, .missingType)
        }
    }

    func testDecodeRejectsUnknownType() {
        XCTAssertThrowsError(try ControlSocketCodec.decode(Data(#"{"type":"wat"}"#.utf8))) { error in
            XCTAssertEqual(error as? ControlSocketError, .unknownType("wat"))
        }
    }

    func testDecodeRejectsRotateReceiptKeyRequestMissingProviderID() {
        XCTAssertThrowsError(try ControlSocketCodec.decode(Data(#"{"type":"rotate_receipt_key_request"}"#.utf8))) { error in
            XCTAssertEqual(error as? ControlSocketError, .missingRequiredField("provider_id"))
        }
    }

    func testDecodeRejectsSwitchRequestMissingTarget() {
        XCTAssertThrowsError(try ControlSocketCodec.decode(Data(#"{"type":"switch_request","requested_at_ms":1}"#.utf8))) { error in
            XCTAssertEqual(error as? ControlSocketError, .missingRequiredField("target_model_id"))
        }
    }

    func testDecodeRejectsSwitchAckUnknownReason() {
        XCTAssertThrowsError(try ControlSocketCodec.decode(Data(#"{"type":"switch_ack","accepted":false,"reason":"xyz"}"#.utf8))) { error in
            XCTAssertEqual(error as? ControlSocketError, .invalidEnumValue(field: "reason", value: "xyz"))
        }
    }

    // MARK: - SPEC-025 App-track frames

    func testEncodeDecodeMetricsRequest() throws {
        try assertRoundTrip(.metricsRequest)
    }

    func testEncodeDecodeMetricsResponseFull() throws {
        try assertRoundTrip(.metricsResponse(ControlMetricsSnapshot(
            earningsUsdc: 0.42,
            malibuAccrued: 0.14,
            providerEarnings: ProviderEarningsSummary(
                walletBound: true,
                trustTier: "trusted",
                unpaidLedgerBacklogUSDC: 0.5,
                unpaidLedgerBacklogMALIBU: 1.5,
                usdcToday: 0.42,
                usdcWeek: 2,
                usdcPending: 0.25,
                usdcLifetime: 10,
                malibuToday: 0.14,
                malibuAllTime: 5,
                trustCriteriaMet: 4,
                trustCriteriaRequired: 4
            ),
            gpuC: 58.5,
            latencyP50Ms: 180,
            uptimeSec: 3600
        )))
    }

    func testEncodeDecodeMetricsResponseOptionalsOmitted() throws {
        let data = try ControlSocketCodec.encode(.metricsResponse(ControlMetricsSnapshot(
            earningsUsdc: nil,
            malibuAccrued: nil,
            gpuC: nil,
            latencyP50Ms: nil,
            uptimeSec: 0
        )))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("gpu_c"))
        XCTAssertFalse(text.contains("latency_p50_ms"))
        XCTAssertFalse(text.contains("earnings_usdc"))
        XCTAssertFalse(text.contains("malibu_accrued"))
        XCTAssertFalse(text.contains("provider_earnings"))
        XCTAssertEqual(try ControlSocketCodec.decode(data), .metricsResponse(ControlMetricsSnapshot(
            earningsUsdc: nil, malibuAccrued: nil, gpuC: nil, latencyP50Ms: nil, uptimeSec: 0
        )))
    }

    func testEncodeDecodePauseAndResume() throws {
        try assertRoundTrip(.pauseRequest)
        try assertRoundTrip(.pauseAck(accepted: false, reason: "lifecycle_control_unavailable"))
        try assertRoundTrip(.pauseAck(accepted: true, reason: nil))
        try assertRoundTrip(.resumeRequest)
        try assertRoundTrip(.resumeAck(accepted: false, reason: "lifecycle_control_unavailable"))
        try assertRoundTrip(.resumeAck(accepted: true, reason: nil))
    }

    func testEncodeDecodeShutdown() throws {
        try assertRoundTrip(.shutdownRequest(graceSeconds: 30))
        try assertRoundTrip(.shutdownAck)
    }

    func testEncodeDecodeReferralFrames() throws {
        let status = ReferralStatusSnapshot(
            campaign: "prebeta",
            joinBaseURL: "https://join.example/j",
            socialState: "eligible",
            baseCapacity: 1,
            configuredBonusCapacity: 2,
            bonusCapacity: 0,
            redemptions: 0,
            remaining: 1,
            firstServingSeen: true,
            joinLinksEnabled: true,
            socialBonusEnabled: true,
            socialBonusGrantsRemaining: 5,
            inviteCode: "invite-1",
            inviteURL: "https://join.example/j#/invite-1",
            observedAt: "2027-01-15T08:00:00.000Z",
            pendingChallenge: ReferralPendingAdvocacy(
                expiresAt: "2027-01-15T08:10:00.000Z"
            )
        )
        try assertRoundTrip(.referralStatusRequest)
        try assertRoundTrip(.referralStatusResponse(status))
        try assertRoundTrip(.referralChallengeRequest)
        try assertRoundTrip(.referralChallengeResponse(expiresAt: "2027-01-15T08:10:00.000Z"))
        try assertRoundTrip(.referralChallengeReopenRequest)
        try assertRoundTrip(.referralChallengeReopenAck(expiresAt: "2027-01-15T08:10:00.000Z"))
        try assertRoundTrip(.referralVerifyRequest(postURL: "https://x.com/a/status/123"))
        try assertRoundTrip(.referralChallengeCancelRequest)
        try assertRoundTrip(.referralChallengeCancelAck(status: status))
        try assertRoundTrip(.referralChallengeCancelAck(status: nil))
        try assertRoundTrip(.referralError(
            operation: .verify,
            code: .rateLimited,
            retryAfterSeconds: 17
        ))
    }

    func testAckOmitsReasonWhenNil() throws {
        let data = try ControlSocketCodec.encode(.pauseAck(accepted: true, reason: nil))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("reason"))
    }

    func testEncodedBytesHaveNoForwardSlashEscaping() throws {
        let data = try ControlSocketCodec.encode(.switchRequest(
            targetModelID: "mlx-community/Llama",
            requestedAtMs: 123
        ))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("mlx-community/Llama"))
        XCTAssertFalse(text.contains("mlx-community\\/Llama"))
    }

    func testServerHandlesReceiptRotationRequest() async throws {
        let socketPath = try makeSocketPath()
        let rotated = LockedBool()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "ready-model"),
            receiptRotator: { rotated.set(true) },
            receiptRotationProviderID: "provider-a",
            idleTimeoutSeconds: 0.2
        )
        try await server.start()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.rotateReceiptKeyRequest(providerID: "provider-a"))
        let response = try await connection.receive(timeout: 1)
        await connection.close()
        await server.stop()

        XCTAssertEqual(response, .rotateReceiptKeyResult(status: .accepted, error: nil))
        XCTAssertTrue(rotated.get())
    }

    func testServerExecutesPauseAndResumeLifecycleCallbacks() async throws {
        let socketPath = try makeSocketPath()
        let paused = LockedBool()
        let resumed = LockedBool()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "ready-model"),
            idleTimeoutSeconds: 0.2,
            pauseProvider: {
                paused.set(true)
                return .accepted
            },
            resumeProvider: {
                resumed.set(true)
                return .rejected("readiness_unconfirmed")
            }
        )
        try await server.start()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.pauseRequest)
        let pauseResponse = try await connection.receive(timeout: 1)
        XCTAssertEqual(pauseResponse, .pauseAck(accepted: true, reason: nil))
        try await connection.send(.resumeRequest)
        let resumeResponse = try await connection.receive(timeout: 1)
        XCTAssertEqual(
            resumeResponse,
            .resumeAck(accepted: false, reason: "readiness_unconfirmed")
        )
        await connection.close()
        await server.stop()

        XCTAssertTrue(paused.get())
        XCTAssertTrue(resumed.get())
    }

    func testServerReturnsSanitizedReferralAvailabilityWithoutService() async throws {
        let socketPath = try makeSocketPath()
        let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"))
        try await server.start()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.referralStatusRequest)
        let statusResponse = try await connection.receive(timeout: 1)
        XCTAssertEqual(
            statusResponse,
            .referralError(operation: .status, code: .featureUnavailable, retryAfterSeconds: nil)
        )
        try await connection.send(.referralChallengeCancelRequest)
        let cancelResponse = try await connection.receive(timeout: 1)
        XCTAssertEqual(
            cancelResponse,
            .referralError(operation: .cancel, code: .featureUnavailable, retryAfterSeconds: nil)
        )
        await connection.close()
        await server.stop()
    }

    func testServerRejectsReceiptRotationWhenDisabled() async throws {
        let socketPath = try makeSocketPath()
        let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"))
        try await server.start()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.rotateReceiptKeyRequest(providerID: "provider-a"))
        let response = try await connection.receive(timeout: 1)
        await connection.close()
        await server.stop()

        guard case let .rotateReceiptKeyResult(status, error) = response else {
            return XCTFail("unexpected response: \(response)")
        }
        XCTAssertEqual(status, .rejected)
        XCTAssertTrue(error?.contains("not enabled") == true, error ?? "nil")
    }


    func testServerWaitsForReceiptRotationCompletionBeforeResponding() async throws {
        let socketPath = try makeSocketPath()
        let rotated = LockedBool()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "ready-model"),
            receiptRotator: {
                try await Task.sleep(nanoseconds: 50_000_000)
                rotated.set(true)
            },
            receiptRotationProviderID: "provider-a",
            idleTimeoutSeconds: 0.2
        )
        try await server.start()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.rotateReceiptKeyRequest(providerID: "provider-a"))
        let response = try await connection.receive(timeout: 1)
        await connection.close()
        await server.stop()

        XCTAssertEqual(response, .rotateReceiptKeyResult(status: .accepted, error: nil))
        XCTAssertTrue(rotated.get())
    }

    func testServerRejectsReceiptRotationProviderIDMismatch() async throws {
        let socketPath = try makeSocketPath()
        let rotated = LockedBool()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "ready-model"),
            receiptRotator: { rotated.set(true) },
            receiptRotationProviderID: "provider-b",
            idleTimeoutSeconds: 0.2
        )
        try await server.start()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.rotateReceiptKeyRequest(providerID: "provider-a"))
        let response = try await connection.receive(timeout: 1)
        await connection.close()
        await server.stop()

        guard case let .rotateReceiptKeyResult(status, error) = response else {
            return XCTFail("unexpected response: \(response)")
        }
        XCTAssertEqual(status, .rejected)
        XCTAssertTrue(error?.contains("provider_id mismatch") == true, error ?? "nil")
        XCTAssertFalse(rotated.get())
    }


    func testServerBindsAndAcceptsConnection() async throws {
        let socketPath = try makeSocketPath()
        let runtime = makeRuntime(modelID: "ready-model")
        let server = makeServer(socketPath: socketPath, modelRuntime: runtime)
        try await server.start()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.statusRequest)
        let response = try await connection.receive(timeout: 1)
        await connection.close()
        await server.stop()

        XCTAssertEqual(response, .statusResponse(currentModelID: "ready-model", runtimeState: .ready))
    }

    /// A client that closes before its reply must not kill the provider with
    /// SIGPIPE (#2609). The replies overflow the unread socket buffer, so the
    /// server is still writing them when the client closes.
    func testServerSurvivesClientClosingBeforeItsReplies() async throws {
        let previous = signal(SIGPIPE, SIG_DFL)
        defer { signal(SIGPIPE, previous) }
        let socketPath = try makeSocketPath()
        let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"))
        try await server.start()

        let abandoned = try await ControlSocketClient.connect(socketPath: socketPath)
        for _ in 0..<200 { try await abandoned.send(.statusRequest) }
        try await Task.sleep(for: .milliseconds(100))
        await abandoned.close()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.statusRequest)
        let response = try await connection.receive(timeout: 5)
        await connection.close()
        await server.stop()

        XCTAssertEqual(response, .statusResponse(currentModelID: "ready-model", runtimeState: .ready))
    }

    func testServerPreparesAndAppliesTransactionScopedModelAdoption() async throws {
        let socketPath = try makeSocketPath()
        let authority = makeAdoptionAuthority()
        let runtime = makeRuntime(
            modelID: authority.expectedIncumbentModelID,
            targetAuthorities: [
                authority.targetModelID: ModelRuntimeTargetAuthority(
                    modelArgument: authority.targetArtifactPath,
                    artifactSHA256: authority.targetArtifactSHA256,
                    catalogRevision: authority.targetCatalogRevision
                )
            ],
            authorizedSwitchModelIDs: [authority.targetModelID]
        )
        let server = makeServer(
            socketPath: socketPath,
            modelRuntime: runtime,
            supportedModels: [authority.targetModelID]
        )
        try await server.start()

        let prepare = try await ControlSocketClient.connect(socketPath: socketPath)
        try await prepare.send(.prepareModelAdoptionRequest(authority))
        let prepareResponse = try await prepare.receive(timeout: 1)
        await prepare.close()
        guard case let .prepareModelAdoptionResult(result) = prepareResponse else {
            await server.stop()
            return XCTFail("unexpected prepare response: \(prepareResponse)")
        }
        XCTAssertTrue(result.accepted)
        XCTAssertEqual(result.targetArtifactPath, authority.targetArtifactPath)
        XCTAssertEqual(result.targetArtifactSHA256, authority.targetArtifactSHA256)

        let apply = try await ControlSocketClient.connect(socketPath: socketPath)
        try await apply.send(.applyModelAdoptionRequest(transactionID: authority.transactionID, requestedAtMs: nowMs()))
        let loading = try await apply.receive(timeout: 1)
        let draining = try await apply.receive(timeout: 1)
        let loaded = try await apply.receive(timeout: 1)
        await apply.close()

        guard case let .modelAdoptionProgress(loadingProgress) = loading,
              case let .modelAdoptionProgress(drainingProgress) = draining,
              case let .modelAdoptionProgress(loadedProgress) = loaded else {
            return XCTFail("unexpected adoption progress: \(loading), \(draining), \(loaded)")
        }
        XCTAssertEqual(loadingProgress.transactionID, authority.transactionID)
        XCTAssertEqual(loadingProgress.state, "loading")
        XCTAssertEqual(drainingProgress.state, "draining")
        XCTAssertEqual(loadedProgress.state, "loaded")
        XCTAssertEqual(loadedProgress.targetArtifactPath, authority.targetArtifactPath)
        XCTAssertEqual(loadedProgress.targetArtifactSHA256, authority.targetArtifactSHA256)
        XCTAssertEqual(loadedProgress.targetCatalogRevision, authority.targetCatalogRevision)
        XCTAssertEqual(loadedProgress.loadedModelID, authority.targetModelID)
        XCTAssertEqual(loadedProgress.loadedModelSHA256, "hash")

        do {
            _ = try await runtime.beginSwap(targetModelID: "manual-model")
            XCTFail("Expected reservation to block a manual switch until finalize")
        } catch let error as ModelRuntimeAdoptionError {
            XCTAssertEqual(error, .adoptionReservationConflict)
        }
        let finalize = try await ControlSocketClient.connect(socketPath: socketPath)
        try await finalize.send(.finalizeModelAdoptionRequest(
            transactionID: authority.transactionID,
            requestedAtMs: nowMs()
        ))
        let finalizeResponse = try await finalize.receive(timeout: 1)
        await finalize.close()
        await server.stop()
        XCTAssertEqual(finalizeResponse, .finalizeModelAdoptionResult(
            transactionID: authority.transactionID,
            accepted: true,
            reason: nil
        ))
    }

    func testApplyRejectsUnpreparedModelAdoptionTransaction() async throws {
        let socketPath = try makeSocketPath()
        let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"))
        try await server.start()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.applyModelAdoptionRequest(transactionID: "tx-missing", requestedAtMs: nowMs()))
        let response = try await connection.receive(timeout: 1)
        await connection.close()
        await server.stop()

        guard case let .modelAdoptionProgress(progress) = response else {
            return XCTFail("unexpected response: \(response)")
        }
        XCTAssertEqual(progress.state, "failed")
        XCTAssertEqual(progress.reason, ModelRuntimeAdoptionError.transactionNotPrepared.description)
    }

    func testApplyFailurePreservesPreparedAdoptionAuthority() async throws {
        let socketPath = try makeSocketPath()
        let authority = makeAdoptionAuthority()
        let runtime = makeRuntime(
            modelID: authority.expectedIncumbentModelID,
            targetAuthorities: [
                authority.targetModelID: ModelRuntimeTargetAuthority(
                    modelArgument: authority.targetArtifactPath,
                    artifactSHA256: authority.targetArtifactSHA256,
                    catalogRevision: authority.targetCatalogRevision
                )
            ],
            authorizedSwitchModelIDs: [authority.targetModelID],
            warmSwapEnabled: false
        )
        let server = makeServer(
            socketPath: socketPath,
            modelRuntime: runtime,
            supportedModels: [authority.targetModelID]
        )
        try await server.start()

        let prepare = try await ControlSocketClient.connect(socketPath: socketPath)
        try await prepare.send(.prepareModelAdoptionRequest(authority))
        _ = try await prepare.receive(timeout: 1)
        await prepare.close()

        let apply = try await ControlSocketClient.connect(socketPath: socketPath)
        try await apply.send(.applyModelAdoptionRequest(
            transactionID: authority.transactionID,
            requestedAtMs: nowMs()
        ))
        let response = try await apply.receive(timeout: 1)
        await apply.close()
        await server.stop()

        guard case let .modelAdoptionProgress(progress) = response else {
            return XCTFail("unexpected response: \(response)")
        }
        XCTAssertEqual(progress.state, "failed")
        XCTAssertEqual(progress.targetModelID, authority.targetModelID)
        XCTAssertEqual(progress.targetArtifactPath, authority.targetArtifactPath)
        XCTAssertEqual(progress.serveKnobsSHA256, authority.serveKnobsSHA256)
    }

    func testServerCancellationConsumesPreparedModelAdoption() async throws {
        let socketPath = try makeSocketPath()
        let authority = makeAdoptionAuthority()
        let runtime = makeRuntime(
            modelID: authority.expectedIncumbentModelID,
            targetAuthorities: [
                authority.targetModelID: ModelRuntimeTargetAuthority(
                    modelArgument: authority.targetArtifactPath,
                    artifactSHA256: authority.targetArtifactSHA256,
                    catalogRevision: authority.targetCatalogRevision
                )
            ],
            authorizedSwitchModelIDs: [authority.targetModelID]
        )
        let server = makeServer(
            socketPath: socketPath,
            modelRuntime: runtime,
            supportedModels: [authority.targetModelID]
        )
        try await server.start()

        let prepare = try await ControlSocketClient.connect(socketPath: socketPath)
        try await prepare.send(.prepareModelAdoptionRequest(authority))
        _ = try await prepare.receive(timeout: 1)
        try await prepare.send(.cancelModelAdoptionRequest(
            transactionID: authority.transactionID,
            requestedAtMs: nowMs()
        ))
        let cancellation = try await prepare.receive(timeout: 1)
        await prepare.close()

        guard case let .cancelModelAdoptionResult(transactionID, accepted, reason) = cancellation else {
            await server.stop()
            return XCTFail("unexpected cancellation response: \(cancellation)")
        }
        XCTAssertEqual(transactionID, authority.transactionID)
        XCTAssertTrue(accepted)
        XCTAssertNil(reason)

        let apply = try await ControlSocketClient.connect(socketPath: socketPath)
        try await apply.send(.applyModelAdoptionRequest(
            transactionID: authority.transactionID,
            requestedAtMs: nowMs()
        ))
        let response = try await apply.receive(timeout: 1)
        await apply.close()
        await server.stop()

        guard case let .modelAdoptionProgress(progress) = response else {
            return XCTFail("unexpected apply response: \(response)")
        }
        XCTAssertEqual(progress.state, "failed")
        XCTAssertEqual(progress.reason, ModelRuntimeAdoptionError.transactionNotPrepared.description)
    }

    func testServerRefusesStartIfSocketAlreadyExists() async throws {
        let socketPath = try makeSocketPath()
        try FileManager.default.createDirectory(at: socketPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: socketPath.path, contents: Data())
        let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"))

        do {
            try await server.start()
            XCTFail("expected stale socket rejection")
        } catch let error as ControlSocketServerError {
            XCTAssertEqual(error, .staleSocket(path: socketPath.path))
            XCTAssertEqual(error.description, "control socket \(socketPath.path) already exists; remove the stale file and restart serve")
        }
        try? FileManager.default.removeItem(at: socketPath.deletingLastPathComponent())
    }

    func testServerReclaimsOrphanedControlSocketOnStart() async throws {
        let socketPath = try makeSocketPath()
        try FileManager.default.createDirectory(at: socketPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        chmod(socketPath.deletingLastPathComponent().path, 0o700)
        try createOrphanedSocket(at: socketPath)

        let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "reclaimed-model"))
        try await server.start()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.statusRequest)
        let response = try await connection.receive(timeout: 1)
        await connection.close()
        await server.stop()

        XCTAssertEqual(response, .statusResponse(currentModelID: "reclaimed-model", runtimeState: .ready))
        try? FileManager.default.removeItem(at: socketPath.deletingLastPathComponent())
    }

    func testServerFailsClosedWhenControlSocketIsLive() async throws {
        let socketPath = try makeSocketPath()
        let liveServer = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "live-model"))
        try await liveServer.start()

        let contender = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "contender"))
        do {
            try await contender.start()
            XCTFail("expected stale socket rejection while peer is live")
        } catch let error as ControlSocketServerError {
            XCTAssertEqual(error, .staleSocket(path: socketPath.path))
        }

        // The live peer must be completely unaffected by the failed reclaim attempt.
        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.statusRequest)
        let response = try await connection.receive(timeout: 1)
        await connection.close()
        await liveServer.stop()

        XCTAssertEqual(response, .statusResponse(currentModelID: "live-model", runtimeState: .ready))
    }

    func testStaleSocketReclaimPreservesLiveReplacementOnIdentityRace() async throws {
        let socketPath = try makeSocketPath()
        try FileManager.default.createDirectory(at: socketPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        chmod(socketPath.deletingLastPathComponent().path, 0o700)

        // Capture the identity a reclaimer would have observed for a
        // now-orphaned socket before it acted on it.
        let staleIdentityPath = socketPath.deletingLastPathComponent().appendingPathComponent("stale-identity.sock")
        try createOrphanedSocket(at: staleIdentityPath)
        let staleIdentity = try socketIdentity(at: staleIdentityPath)
        try FileManager.default.removeItem(at: staleIdentityPath)

        // A live server now wins the race and legitimately owns socketPath.
        let liveServer = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "winner"))
        try await liveServer.start()

        let parentFD = Darwin.open(socketPath.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(parentFD, 0)
        defer { Darwin.close(parentFD) }

        // Attempting to quarantine using the stale (pre-race) identity must
        // fail and must not disturb the live replacement's socket file.
        XCTAssertFalse(ControlSocketStaleSocketReclaimer.quarantineAndUnlinkForTest(
            parentFD: parentFD,
            socketName: socketPath.lastPathComponent,
            expectedIdentity: staleIdentity
        ))

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.statusRequest)
        let response = try await connection.receive(timeout: 1)
        await connection.close()
        await liveServer.stop()

        XCTAssertEqual(response, .statusResponse(currentModelID: "winner", runtimeState: .ready))
        try? FileManager.default.removeItem(at: socketPath.deletingLastPathComponent())
    }

    func testWatchdogCleanupRemovesOwnedUnixSocket() async throws {
        let socketPath = try makeSocketPath()
        let cleanup = ControlSocketWatchdogCleanup(socketPath: socketPath)
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "ready-model"),
            watchdogCleanup: cleanup
        )
        try await server.start()

        XCTAssertTrue(cleanup.prepareForWatchdogExit())
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath.path))
        await server.stop()
    }

    func testWatchdogCleanupRefusesWhenNotArmed() throws {
        let socketPath = try makeSocketPath()
        let cleanup = ControlSocketWatchdogCleanup(socketPath: socketPath)
        XCTAssertFalse(cleanup.prepareForWatchdogExit())
    }

    func testWatchdogCleanupPreservesRegularFile() throws {
        let socketPath = try makeSocketPath()
        let cleanup = ControlSocketWatchdogCleanup(socketPath: socketPath)
        try FileManager.default.createDirectory(at: socketPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        chmod(socketPath.deletingLastPathComponent().path, 0o700)
        XCTAssertTrue(FileManager.default.createFile(atPath: socketPath.path, contents: Data("keep".utf8)))

        XCTAssertFalse(cleanup.arm())
        XCTAssertFalse(cleanup.prepareForWatchdogExit())
        XCTAssertEqual(try Data(contentsOf: socketPath), Data("keep".utf8))
        try? FileManager.default.removeItem(at: socketPath.deletingLastPathComponent())
    }

    func testWatchdogCleanupPreservesSymlink() throws {
        let socketPath = try makeSocketPath()
        let cleanup = ControlSocketWatchdogCleanup(socketPath: socketPath)
        try FileManager.default.createDirectory(at: socketPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        chmod(socketPath.deletingLastPathComponent().path, 0o700)
        try FileManager.default.createSymbolicLink(atPath: socketPath.path, withDestinationPath: "/tmp/not-a-provider-socket")

        XCTAssertFalse(cleanup.arm())
        XCTAssertFalse(cleanup.prepareForWatchdogExit())
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: socketPath.path), "/tmp/not-a-provider-socket")
        try? FileManager.default.removeItem(at: socketPath.deletingLastPathComponent())
    }

    func testWatchdogCleanupPreservesReplacementSocket() async throws {
        let socketPath = try makeSocketPath()
        let originalPath = socketPath.deletingLastPathComponent().appendingPathComponent("original.sock")
        let cleanup = ControlSocketWatchdogCleanup(socketPath: socketPath)
        let originalServer = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "original"),
            watchdogCleanup: cleanup
        )
        try await originalServer.start()
        try FileManager.default.moveItem(at: socketPath, to: originalPath)

        let replacementServer = makeServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "replacement")
        )
        try await replacementServer.start()

        XCTAssertFalse(cleanup.prepareForWatchdogExit())
        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.statusRequest)
        let response = try await connection.receive(timeout: 1)
        XCTAssertEqual(
            response,
            .statusResponse(currentModelID: "replacement", runtimeState: .ready)
        )
        await connection.close()

        await replacementServer.stop()
        await originalServer.stop()
        try? FileManager.default.removeItem(at: socketPath.deletingLastPathComponent())
    }

    func testServerPreservesSocketPathWhenWatchdogCleanupCannotArm() async throws {
        let socketPath = try makeSocketPath()
        let unrelatedPath = socketPath.deletingLastPathComponent().appendingPathComponent("unrelated.sock")
        let cleanup = ControlSocketWatchdogCleanup(socketPath: unrelatedPath)
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "ready-model"),
            watchdogCleanup: cleanup
        )

        do {
            try await server.start()
            XCTFail("expected watchdog cleanup arming failure")
        } catch let error as ControlSocketServerError {
            XCTAssertEqual(error, .watchdogCleanupFailed(path: socketPath.path))
        }

        var socketInfo = stat()
        XCTAssertEqual(Darwin.lstat(socketPath.path, &socketInfo), 0)
        XCTAssertEqual(socketInfo.st_mode & S_IFMT, S_IFSOCK)
        try? FileManager.default.removeItem(at: socketPath.deletingLastPathComponent())
    }

    func testWatchdogCleanupRefusesUnsafeSocketMode() async throws {
        let socketPath = try makeSocketPath()
        let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"))
        try await server.start()
        chmod(socketPath.path, 0o666)
        let cleanup = ControlSocketWatchdogCleanup(socketPath: socketPath)

        XCTAssertFalse(cleanup.arm())
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath.path))

        chmod(socketPath.path, 0o600)
        await server.stop()
    }

    func testWatchdogCleanupRefusesUnsafeParentMode() async throws {
        let socketPath = try makeSocketPath()
        let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"))
        try await server.start()
        chmod(socketPath.deletingLastPathComponent().path, 0o755)
        let cleanup = ControlSocketWatchdogCleanup(socketPath: socketPath)

        XCTAssertFalse(cleanup.arm())
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath.path))

        chmod(socketPath.deletingLastPathComponent().path, 0o700)
        await server.stop()
    }

    func testServerSocketParentDirIs0700AndSocketIs0600() async throws {
        let socketPath = try makeSocketPath()
        let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"))
        try await server.start()

        XCTAssertEqual(mode(path: socketPath.deletingLastPathComponent().path), 0o700)
        XCTAssertEqual(mode(path: socketPath.path), 0o600)

        await server.stop()
    }

    func testServerStopUnlinksSocket() async throws {
        let socketPath = try makeSocketPath()
        let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"))
        try await server.start()
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath.path))

        await server.stop()

        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath.path))
    }

    func testReceiveRejectsFramesLargerThan64KB() async throws {
        let socketPath = try makeSocketPath()
        let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"))
        try await server.start()
        let fd = try rawConnect(socketPath: socketPath)
        defer { close(fd) }

        let oversized = Data(repeating: 0x61, count: ControlSocketConnection.maxFrameBytes + 1)
        try writeAll(oversized, to: fd)

        XCTAssertTrue(try waitForEOF(fd: fd, timeout: 2.0))
        await server.stop()
    }

    func testReceiveTimesOutAfterConfiguredIdleTimeout() async throws {
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "ready-model"),
            idleTimeoutSeconds: 0.2
        )
        try await server.start()
        let fd = try rawConnect(socketPath: socketPath)
        defer { close(fd) }

        XCTAssertTrue(try waitForEOF(fd: fd, timeout: 1.0))
        await server.stop()
    }

    func testIdleTimeoutClosesQuietlyButMalformedFrameStillLogs() async throws {
        let idleLog = try await captureStderr {
            let socketPath = try makeSocketPath()
            let server = ControlSocketServer(
                socketPath: socketPath,
                modelRuntime: makeRuntime(modelID: "ready-model"),
                idleTimeoutSeconds: 0.2
            )
            try await server.start()
            let fd = try rawConnect(socketPath: socketPath)
            defer { close(fd) }
            XCTAssertTrue(try waitForEOF(fd: fd, timeout: 1.0))
            await server.stop()
        }
        XCTAssertFalse(idleLog.contains("control socket error"), idleLog)

        let partialLog = try await captureStderr {
            let socketPath = try makeSocketPath()
            let server = ControlSocketServer(
                socketPath: socketPath,
                modelRuntime: makeRuntime(modelID: "ready-model"),
                idleTimeoutSeconds: 0.2
            )
            try await server.start()
            let fd = try rawConnect(socketPath: socketPath)
            defer { close(fd) }
            try writeAll(Data(#"{"type":"status_request""#.utf8), to: fd)
            XCTAssertTrue(try waitForEOF(fd: fd, timeout: 1.0))
            await server.stop()
        }
        XCTAssertTrue(partialLog.contains("control socket error: timedOut"), partialLog)

        let malformedLog = try await captureStderr {
            let socketPath = try makeSocketPath()
            let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"))
            try await server.start()
            let fd = try rawConnect(socketPath: socketPath)
            defer { close(fd) }
            try writeAll(Data("not json\n".utf8), to: fd)
            XCTAssertTrue(try waitForEOF(fd: fd, timeout: 2.0))
            await server.stop()
        }
        XCTAssertTrue(malformedLog.contains("control socket error:"), malformedLog)
    }

    private func captureStderr(_ body: () async throws -> Void) async throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stderr-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forWritingTo: url)
        let saved = dup(STDERR_FILENO)
        dup2(file.fileDescriptor, STDERR_FILENO)
        do { try await body() } catch {
            dup2(saved, STDERR_FILENO); close(saved)
            throw error
        }
        dup2(saved, STDERR_FILENO); close(saved)
        try file.close()
        return String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    func testServerStopCancelsActiveClientTasks() async throws {
        let socketPath = try makeSocketPath()
        let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"))
        try await server.start()
        let fd = try rawConnect(socketPath: socketPath)
        defer { close(fd) }
        try writeAll(Data(#"{"type":"status_request""#.utf8), to: fd)
        try await Task.sleep(nanoseconds: 50_000_000)

        await server.stop()

        XCTAssertTrue(try waitForEOF(fd: fd, timeout: 1.0))
    }

    func testClientTasksDoNotLeakOnCompletion() async throws {
        let socketPath = try makeSocketPath()
        let server = makeServer(socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"))
        try await server.start()

        for _ in 0 ..< 50 {
            let connection = try await ControlSocketClient.connect(socketPath: socketPath)
            try await connection.send(.statusRequest)
            _ = try await connection.receive(timeout: 1)
            await connection.close()
        }

        try await waitUntil(timeoutNanoseconds: 500_000_000) {
            await server.clientTasksCountForTest() <= 2
        }
        let taskCount = await server.clientTasksCountForTest()
        await server.stop()

        XCTAssertLessThanOrEqual(taskCount, 2)
    }

    // MARK: - Warm-set control

    func testEncodeDecodeWarmSetFrames() throws {
        try assertRoundTrip(.warmSetRequest(action: "status", modelID: nil))
        try assertRoundTrip(.warmSetRequest(action: "load", modelID: "mlx-community/Model-A"))
        let entry = WarmSetControlEntry(
            modelID: "mlx-community/Model-A", state: "warm", primary: false, pinned: true, leases: 2,
            slotsTotal: 4, slotsFree: 2, maxContextTokens: 32_768, throughputTPSEstimate: 0, modelParamsB: 8,
            modelHash: String(repeating: "a", count: 64), modelHashAlgorithm: "sha256")
        let loading = WarmSetControlEntry(modelID: "B", state: "loading", primary: false, pinned: false, leases: 0, slotsTotal: 0)
        try assertRoundTrip(.warmSetResponse(WarmSetControlReply(
            action: "load", status: "loaded", modelID: "mlx-community/Model-A", entries: [entry, loading])))
        try assertRoundTrip(.warmSetResponse(WarmSetControlReply(
            action: "unload", status: "busy", modelID: "B", detail: nil, entries: [])))

        let text = String(decoding: try ControlSocketCodec.encode(.warmSetResponse(WarmSetControlReply(
            action: "status", status: "ok", entries: [loading]))), as: UTF8.self)
        XCTAssertTrue(text.contains("\"type\":\"warm_set_response\""), text)
        XCTAssertTrue(text.contains("\"slots_total\":0"), text)
        XCTAssertFalse(text.contains("slots_free"), "a loading member carries no slots_free: \(text)")
        XCTAssertThrowsError(try ControlSocketCodec.decode(Data("{\"type\":\"warm_set_request\"}".utf8)))
    }

    func testServerAnswersWarmSetRequestsThroughTheWarmSet() async throws {
        let socketPath = try makeSocketPath()
        let warmSet = RecordingWarmSetControl()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "ready-model"),
            idleTimeoutSeconds: 0.5,
            warmSet: warmSet
        )
        try await server.start()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.warmSetRequest(action: "load", modelID: "model-b"))
        let load = try await connection.receive(timeout: 2)
        try await connection.send(.warmSetRequest(action: "unload", modelID: "model-b"))
        let unload = try await connection.receive(timeout: 2)
        try await connection.send(.warmSetRequest(action: "status", modelID: nil))
        let status = try await connection.receive(timeout: 2)
        await connection.close()
        await server.stop()

        XCTAssertEqual(load, .warmSetResponse(WarmSetControlReply(
            action: "load", status: "insufficient_memory", modelID: "model-b", detail: "needs 9 GiB",
            entries: RecordingWarmSetControl.entries)))
        XCTAssertEqual(unload, .warmSetResponse(WarmSetControlReply(
            action: "unload", status: "busy", modelID: "model-b", entries: RecordingWarmSetControl.entries)))
        XCTAssertEqual(status, .warmSetResponse(WarmSetControlReply(
            action: "status", status: "ok", entries: RecordingWarmSetControl.entries)))
        XCTAssertEqual(warmSet.calls, ["load model-b", "unload model-b"])
    }

    func testServerWithoutAWarmSetAnswersUnavailable() async throws {
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: makeRuntime(modelID: "ready-model"),
            idleTimeoutSeconds: 0.5
        )
        try await server.start()
        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.warmSetRequest(action: "load", modelID: "model-b"))
        let response = try await connection.receive(timeout: 2)
        await connection.close()
        await server.stop()
        XCTAssertEqual(response, .warmSetResponse(WarmSetControlReply(
            action: "load", status: "unavailable", modelID: "model-b", detail: "no_warm_set", entries: [])))
    }

    /// A stopping server shuts its clients' descriptors down; only each
    /// connection closes its own, once. A number the system hands out again
    /// after that close is never closed by the server.
    func testStopNeverClosesADescriptorNumberTwice() async throws {
        let socketPath = try makeSocketPath()
        let server = ControlSocketServer(
            socketPath: socketPath, modelRuntime: makeRuntime(modelID: "ready-model"), idleTimeoutSeconds: 30)
        try await server.start()
        let client = try rawConnect(socketPath: socketPath)
        defer { close(client) }
        try await waitUntil(timeoutNanoseconds: 2_000_000_000) {
            await server.clientDescriptorsForTest().count == 1
        }
        let descriptors = await server.clientDescriptorsForTest()
        let accepted = try XCTUnwrap(descriptors.first)
        let number = try XCTUnwrap(accepted.current)

        await server.stop()
        // The idle client sees end of stream: stop woke the connection.
        XCTAssertTrue(try waitForEOF(fd: client, timeout: 2.0))
        try await waitUntil(timeoutNanoseconds: 2_000_000_000) { accepted.isClosed }

        // The number is free again; whatever takes it next stays open after
        // the descriptor is asked to close or shut down once more.
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        accepted.shutdown()
        accepted.close()
        for fd in pair {
            XCTAssertNotEqual(fcntl(fd, F_GETFD), -1, "descriptor \(fd) (accepted was \(number)) was closed")
        }
        let reply = Data("x".utf8)
        XCTAssertEqual(reply.withUnsafeBytes { write(pair[0], $0.baseAddress, 1) }, 1)
    }

    /// SPEC-011 R-3.10.3: a switch to a warm member is acknowledged and
    /// completes without a load; the status the socket answers afterwards
    /// is the new primary's.
    func testSwitchToAWarmMemberIsAcknowledgedAndCompletesOnTheNewPrimary() async throws {
        let socketPath = try makeSocketPath()
        let providerStatus = ProviderStatus(
            modelID: "ready-model", modelLoaded: true,
            capacity: ProviderCapacity(maxContextOverride: 32_768, maxConcurrencyOverride: 1))
        let primary = makeRuntime(modelID: "ready-model")
        let member = makeRuntime(modelID: "member-model", warmSwapEnabled: false)
        await primary.setProviderStatus(providerStatus)
        let table = WarmModelTable<ModelRuntime>()
        let loader = WarmModelLoader(
            table: table, budget: SharedModelMemoryBudget(), limitBytes: { Int.max / 4 }, idlePollNanoseconds: 1_000_000
        ) { _ in member }
        let boot = WarmSetBoot(
            table: table, loader: loader, supportedModels: ["ready-model", "member-model"],
            loadSpec: { WarmModelLoadSpec(modelID: $0, estimatedResidentBytes: 1, minimumRowKVBytes: 0) },
            memberInfo: { _ in WarmModelMemberInfo(maxContextTokens: 4_096, slotsTotal: 1) },
            primaryHandoff: WarmSetBoot<ModelRuntime>.modelRuntimePrimaryHandoff(providerStatus: providerStatus),
            log: { _ in })
        try await boot.adoptPrimary(modelID: "ready-model", runtime: primary)
        await primary.setWarmSetSwapHooks(boot)
        let loaded = await boot.load("member-model")
        XCTAssertEqual(loaded, .loaded)
        let server = ControlSocketServer(
            socketPath: socketPath, modelRuntime: primary, idleTimeoutSeconds: 0.5, warmSet: boot,
            primaryRuntime: { table.primaryRuntime() })
        try await server.start()

        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.switchRequest(targetModelID: "member-model", requestedAtMs: Int64(Date().timeIntervalSince1970 * 1000)))
        var frames: [ControlSocketFrame] = []
        for _ in 0..<4 {
            let frame = try await connection.receive(timeout: 5)
            frames.append(frame)
            if case let .switchProgress(state, _, _, _, _) = frame, state == .loaded || state == .failed { break }
        }
        await connection.close()
        let status = try await ControlSocketClient.connect(socketPath: socketPath)
        try await status.send(.statusRequest)
        let current = try await status.receive(timeout: 2)
        await status.close()
        await server.stop()

        XCTAssertEqual(frames.first, .switchAck(accepted: true, reason: nil, currentTarget: nil, secondsRemaining: nil))
        guard case let .switchProgress(state, _, _, _, _)? = frames.last else {
            return XCTFail("no terminal switch frame: \(frames)")
        }
        XCTAssertEqual(state, .loaded)
        XCTAssertEqual(current, .statusResponse(currentModelID: "member-model", runtimeState: .ready))
    }

    private func assertRoundTrip(_ frame: ControlSocketFrame) throws {
        XCTAssertEqual(try ControlSocketCodec.decode(try ControlSocketCodec.encode(frame)), frame)
    }

    // MARK: - SPEC-037 FR-KVP8 — disabled-disk-tier RAM purge/status (Finding 2)

    /// With the disk tier DISABLED (kvDiskTier == nil), the serve holds NO KV
    /// namespace flock, so the on-disk crypto-shred is delegated to the standalone
    /// CLI path. A socket-routed single-key purge must (1) still clear the serve-owned
    /// RAM (hot) entry — so we never keep serving a purged prefix from RAM — and
    /// (2) reply `unavailable`/`disk_tier_disabled` so the CLI's `status != "unavailable"`
    /// guard falls THROUGH to the standalone `purge` that actually shreds disk +
    /// Keychain. Replying `purge_ok` here would make the CLI return early and skip the
    /// only disk-shred code.
    func testKVCachePurgeSingleClearsHotRAMWhenDiskTierDisabled() async throws {
        let socketPath = try makeSocketPath()
        let runtime = makeRuntime(modelID: "ready-model")
        let key = "conv:kvs-synth:ram-single"
        let tokens = (0 ..< 40).map(Int32.init)
        await runtime.seedHotConversationForTest(key: key, tokens: tokens, modelID: "ready-model")
        // Prove residency via a non-mutating stats read (begin() would consume the entry).
        let residentBefore = await runtime.hotConversationStats().entries
        XCTAssertEqual(residentBefore, 1, "precondition: hot entry resident")

        let server = makeServer(socketPath: socketPath, modelRuntime: runtime)   // kvDiskTier == nil
        try await server.start()
        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.kvCachePurgeRequest(mode: "single", key: key))
        let response = try await connection.receive(timeout: 2)
        await connection.close()
        await server.stop()

        guard case let .kvCachePurgeResponse(status, _, _, detail) = response else {
            return XCTFail("expected kvCachePurgeResponse, got \(response)")
        }
        // (2) CLI must fall through to the standalone disk shred.
        XCTAssertEqual(status, "unavailable")
        XCTAssertEqual(detail, "disk_tier_disabled")
        // (1) RAM hot residency was cleared by the handler.
        let residentAfter = await runtime.hotConversationStats().entries
        XCTAssertEqual(residentAfter, 0, "hot entry evicted from RAM")
        // A subsequent begin() with a proper superset prompt (which WOULD warm-hit the
        // 40-token entry) is now a cold-start miss — nothing is served from RAM.
        let probe = (0 ..< 44).map(Int32.init)
        let cachedAfter = await runtime.hotCachedPromptTokensForTest(key: key, tokens: probe, modelID: "ready-model")
        XCTAssertEqual(cachedAfter, 0)
    }

    /// With the disk tier disabled, `--all` clears every RAM entry over the socket and
    /// replies `unavailable` so the CLI falls through to the standalone disk shred.
    func testKVCachePurgeAllClearsHotRAMWhenDiskTierDisabled() async throws {
        let socketPath = try makeSocketPath()
        let runtime = makeRuntime(modelID: "ready-model")
        await runtime.seedHotConversationForTest(key: "conv:kvs-synth:a", tokens: (0 ..< 40).map(Int32.init), modelID: "ready-model")
        await runtime.seedHotConversationForTest(key: "conv:kvs-synth:b", tokens: (0 ..< 40).map(Int32.init), modelID: "ready-model")
        let residentBefore = await runtime.hotConversationStats().entries
        XCTAssertEqual(residentBefore, 2)

        let server = makeServer(socketPath: socketPath, modelRuntime: runtime)
        try await server.start()
        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.kvCachePurgeRequest(mode: "all", key: nil))
        let response = try await connection.receive(timeout: 2)
        await connection.close()
        await server.stop()

        guard case let .kvCachePurgeResponse(status, _, _, detail) = response else {
            return XCTFail("expected kvCachePurgeResponse, got \(response)")
        }
        XCTAssertEqual(status, "unavailable")
        XCTAssertEqual(detail, "disk_tier_disabled")
        let residentAfter = await runtime.hotConversationStats().entries
        XCTAssertEqual(residentAfter, 0)
    }

    /// With the disk tier disabled and NO resident hot entry, the handler still replies
    /// `unavailable`/`disk_tier_disabled` (the CLI must delegate the disk shred to the
    /// standalone path regardless of whether RAM held anything to clear).
    func testKVCachePurgeDisabledReportsZeroForAbsentHotEntry() async throws {
        let socketPath = try makeSocketPath()
        let runtime = makeRuntime(modelID: "ready-model")
        let server = makeServer(socketPath: socketPath, modelRuntime: runtime)
        try await server.start()
        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.kvCachePurgeRequest(mode: "single", key: "conv:kvs-synth:absent"))
        let response = try await connection.receive(timeout: 2)
        await connection.close()
        await server.stop()

        guard case let .kvCachePurgeResponse(status, _, _, detail) = response else {
            return XCTFail("expected kvCachePurgeResponse, got \(response)")
        }
        XCTAssertEqual(status, "unavailable")
        XCTAssertEqual(detail, "disk_tier_disabled")
    }

    /// FINDING A — the disabled-tier disk crypto-shred must be IDENTICAL whether or
    /// not a serve is running: both flows converge on the standalone
    /// `purgeAllAndForget` (the CLI fall-through), which deletes on-disk ciphertext +
    /// Keychain DEKs left by a prior enabled run. The socket arm reaches it because the
    /// disabled handler replies `unavailable` (not `purge_ok`) so the CLI does not
    /// short-circuit; the no-serve arm reaches it because `trySocket` finds nothing.
    func testDisabledForgetShredsDiskIdenticallyWithAndWithoutServe() async throws {
        // Arm A — a running serve with the disk tier DISABLED (tier == nil).
        let armA = try await seedPriorEnabledRunResidue()
        let (diskA, kcA) = await residencyCounts(armA)
        XCTAssertEqual(diskA, 1, "precondition: prior enabled run left a disk entry")
        XCTAssertGreaterThan(kcA, 0, "precondition: prior enabled run left Keychain DEK material")

        let socketPath = try makeSocketPath()
        let runtime = makeRuntime(modelID: "ready-model")
        await runtime.seedHotConversationForTest(key: "conv:kvs-synth:armA", tokens: (0 ..< 40).map(Int32.init), modelID: "ready-model")
        let server = makeServer(socketPath: socketPath, modelRuntime: runtime)   // kvDiskTier == nil
        try await server.start()
        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.kvCachePurgeRequest(mode: "all_forget", key: nil))
        let response = try await connection.receive(timeout: 2)
        await connection.close()
        await server.stop()
        guard case let .kvCachePurgeResponse(status, _, _, detail) = response else {
            return XCTFail("expected kvCachePurgeResponse, got \(response)")
        }
        XCTAssertEqual(status, "unavailable", "disabled serve must delegate disk shred to the standalone CLI")
        XCTAssertEqual(detail, "disk_tier_disabled")
        let hotAfterA = await runtime.hotConversationStats().entries
        XCTAssertEqual(hotAfterA, 0, "serve cleared RAM before delegating")
        // The CLI now falls through to the standalone shred.
        _ = await armA.tier.purgeAllAndForget()
        let (diskAfterA, kcAfterA) = await residencyCounts(armA)
        await armA.tier.shutdown()

        // Arm B — no serve at all: the CLI goes straight to the standalone shred.
        let armB = try await seedPriorEnabledRunResidue()
        let (diskB, kcB) = await residencyCounts(armB)
        XCTAssertEqual(diskB, 1)
        XCTAssertGreaterThan(kcB, 0)
        _ = await armB.tier.purgeAllAndForget()
        let (diskAfterB, kcAfterB) = await residencyCounts(armB)
        await armB.tier.shutdown()

        // Identical end state: both arms shredded disk ciphertext + Keychain DEKs.
        XCTAssertEqual(diskAfterA, 0)
        XCTAssertEqual(kcAfterA, 0)
        XCTAssertEqual(diskAfterB, 0)
        XCTAssertEqual(kcAfterB, 0)
        XCTAssertEqual(diskAfterA, diskAfterB, "disk end state identical with/without a running serve")
        XCTAssertEqual(kcAfterA, kcAfterB, "Keychain end state identical with/without a running serve")
    }

    /// A disabled disk tier over a namespace that a prior ENABLED run populated with one
    /// committed entry (ciphertext on disk + a DEK in the shared Keychain). Returns the
    /// disabled tier plus the shared root/keychain for residency assertions.
    private struct DiskResidue {
        let tier: KVDiskTier
        let root: URL
        let keychain: KVInMemoryKeychain
    }

    private func seedPriorEnabledRunResidue() async throws -> DiskResidue {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kvres-\(getpid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let keychain = KVInMemoryKeychain()
        // Prior ENABLED run: write one committed entry, then shut down (releasing the lock).
        let enabled = KVDiskTier(
            config: KVDiskCacheConfig(enabled: true, directory: root.path, minFreeBytes: 1024 * 1024),
            namespaceID: "ns-res", eligibilityTTLSeconds: 900, keychain: keychain, sink: KVRecordingEventSink())
        let activated = await enabled.activateForControlPlane()
        XCTAssertTrue(activated)
        let key = "conv:kvs-synth:residue"
        let seq = 5
        let index = try await enabled.store.currentIndex(rawKey: key)
        let sampled = try await enabled.store.highWatermark(rawKey: key)
        let byteCount = 1 * 2 * seq * 4 * KVCodecDType.f32.byteSize
        let snapshot = KVWriteSnapshot(
            rawKey: key, indexHMAC: try XCTUnwrap(index), tokens: Array(0 ..< Int32(seq)),
            layers: [KVLayerPayload(
                layerIndex: 0, classID: "KVCacheSimple", ndim: 4, dims: [1, 2, seq, 4], dtype: .f32,
                cacheOffset: seq, keyBytes: Data(count: byteCount), valueBytes: Data(count: byteCount))],
            identity: KVWriteIdentity(
                requestModel: "qwen-test", servedModelID: "qwen-test-served",
                modelSHA256: String(repeating: "b", count: 64), catalogRevision: "r1",
                tokenizerID: "tok-1", tokenizerConfigSHA256: String(repeating: "c", count: 64),
                chatTemplateSHA256: String(repeating: "d", count: 64), abiEpoch: 1,
                mlxSwiftLMRevision: "3.31.4", mlxVersion: "0.0.0", cacheClass: "KVCacheSimple",
                layerCount: 1, kvBits: nil, kvGroupSize: nil, kvQuantMode: nil, kvQuantPolicy: nil,
                decodePath: "ordinary", keyEpoch: 1),
            sampledPurgeGeneration: sampled, commitSequence: 1,
            createdAtMillis: 1_000_000, eligibleUntilMillis: 1_900_000,
            incarnation: "inc-\(UUID().uuidString)")
        guard case .committed = try await enabled.store.write(snapshot, nowMillis: 1_000_000) else {
            XCTFail("prior enabled write should commit"); throw ControlSocketTestError.unexpectedContainerLoader
        }
        await enabled.shutdown()
        // Current run has the tier DISABLED, sharing the same on-disk namespace + Keychain.
        let disabled = KVDiskTier(
            config: KVDiskCacheConfig(enabled: false, directory: root.path, minFreeBytes: 1024 * 1024),
            namespaceID: "ns-res", eligibilityTTLSeconds: 900, keychain: keychain, sink: KVRecordingEventSink())
        return DiskResidue(tier: disabled, root: root, keychain: keychain)
    }

    private func residencyCounts(_ residue: DiskResidue) async -> (disk: Int, keychain: Int) {
        let disk = await residue.tier.status()?.entryCount ?? 0
        let keychain = (try? residue.keychain.enumerate(servicePrefix: "").count) ?? -1
        return (disk, keychain)
    }

    /// FINDING B — with the disk tier disabled, the serve holds no KV namespace flock
    /// and cannot see on-disk residue, so `kv-cache status` over the socket must reply
    /// `unavailable`/`disk_tier_disabled` (NOT a hot-only view). The CLI's
    /// `!payloadJSON.contains("\"unavailable\"")` guard then falls THROUGH to the
    /// standalone `tier.status()`, which reports the operator-critical disk residency
    /// (bytes_used / entry_count / keychain_item_count).
    func testKVCacheStatusFallsThroughToStandaloneWhenDiskTierDisabled() async throws {
        let socketPath = try makeSocketPath()
        let runtime = makeRuntime(modelID: "ready-model")
        await runtime.seedHotConversationForTest(key: "conv:kvs-synth:s", tokens: (0 ..< 12).map(Int32.init), modelID: "ready-model")

        let server = makeServer(socketPath: socketPath, modelRuntime: runtime)
        try await server.start()
        let connection = try await ControlSocketClient.connect(socketPath: socketPath)
        try await connection.send(.kvCacheStatusRequest)
        let response = try await connection.receive(timeout: 2)
        await connection.close()
        await server.stop()

        guard case let .kvCacheStatusResponse(payloadJSON) = response else {
            return XCTFail("expected kvCacheStatusResponse, got \(response)")
        }
        XCTAssertTrue(payloadJSON.contains("\"unavailable\""), "disabled tier must reply unavailable so the CLI falls through")
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(payloadJSON.utf8)) as? [String: Any])
        XCTAssertEqual(object["status"] as? String, "unavailable")
        XCTAssertEqual(object["detail"] as? String, "disk_tier_disabled")
    }

    /// REVERIFY LOW — the disabled-tier disk crypto-shred must be reachable by the
    /// REAL parsed CLI command, not just a hand-run `tier.purgeAllAndForget()`. This
    /// drives the actual `KVCachePurgeCommand.run()` (parsed from argv) against a live
    /// DISABLED-tier control socket, so the `status != "unavailable"` fall-through guard
    /// in `KVCacheCommand.swift` executes for real. A regression that treats the socket's
    /// `unavailable`/`disk_tier_disabled` reply as terminal (short-circuiting on the
    /// `control_socket` branch, or bailing before the standalone shred) is caught here.
    ///
    /// UNGATED assertions (always run in CI): the disabled serve cleared RAM (socket was
    /// hit) and the command fell THROUGH to the standalone path (no `control_socket`
    /// route in stdout — the guard did not short-circuit). The deep disk+DEK shred
    /// COMPLETING is keychain-dependent, so it is asserted by OUTCOME: whenever the
    /// standalone path reports `purge_ok`, the on-disk namespace really is gone (0
    /// entries); on a host without the Data-Protection Keychain the standalone
    /// `makeTier` cannot activate and fails closed (`purge_failed`/`io_error`,
    /// non-zero exit) — still the fall-through, still not a short-circuit.
    func testKVCachePurgeCLIParsedFallThroughShredsWhenDiskTierDisabled() async throws {
        let root = try makeKVResidueRoot()
        let providerID = "prov-kvs-fallthrough"
        let keychain = KVInMemoryKeychain()
        // (2) Seed real on-disk KV residue for this namespace via a prior ENABLED run.
        try await seedCommittedEntry(root: root, namespaceID: providerID, keychain: keychain)
        let diskBefore = await diskEntryCount(root: root, namespaceID: providerID, keychain: keychain)
        XCTAssertEqual(diskBefore, 1, "precondition: prior enabled run left one on-disk entry")

        // (1) A running serve with the disk tier DISABLED (tier == nil) + seeded hot RAM.
        let socketPath = try makeSocketPath()
        let runtime = makeRuntime(modelID: "ready-model")
        await runtime.seedHotConversationForTest(
            key: "conv:kvs-synth:cli", tokens: (0 ..< 40).map(Int32.init), modelID: "ready-model")
        let hotBefore = await runtime.hotConversationStats().entries
        XCTAssertEqual(hotBefore, 1)
        let configPath = try writeKVConfig(providerID: providerID, socketPath: socketPath, directory: root)

        let server = makeServer(socketPath: socketPath, modelRuntime: runtime)
        try await server.start()

        // (3) Drive the ACTUAL parsed command — full argv through AsyncParsableCommand.
        let (stdout, error) = await runCLICapturing {
            let command = try KVCachePurgeCommand.parse(["--all", "--forget", "--config", configPath])
            try await command.run()
        }
        await server.stop()

        // (4a) UNGATED: the disabled handler cleared RAM before delegating (socket hit).
        let hotAfter = await runtime.hotConversationStats().entries
        XCTAssertEqual(hotAfter, 0, "serve cleared RAM before delegating")
        // (4b) UNGATED: the guard fell THROUGH to the standalone path — the socket's
        // `unavailable` reply did NOT short-circuit on the `control_socket` branch.
        XCTAssertFalse(stdout.contains("\"route\":\"control_socket\""),
                       "disabled reply must not be treated as a terminal control_socket result")
        XCTAssertTrue(stdout.contains("\"mode\":\"all_forget\""), "standalone branch emitted the purge result")
        XCTAssertTrue(stdout.contains("purge_ok") || stdout.contains("purge_failed"),
                      "standalone purge path produced a result")

        // (4c) OUTCOME-gated deep shred: success ⇒ disk really gone; failure ⇒ fail-closed.
        let diskAfter = await diskEntryCount(root: root, namespaceID: providerID, keychain: keychain)
        if stdout.contains("purge_ok") {
            XCTAssertEqual(diskAfter, 0, "fall-through standalone shred deleted the on-disk namespace")
            XCTAssertNil(error, "successful shred exits cleanly")
        } else {
            XCTAssertTrue(stdout.contains("purge_failed"), "no keychain ⇒ standalone fails closed")
            XCTAssertEqual(diskAfter, 1, "fail-closed standalone left the namespace intact (never a socket short-circuit)")
            XCTAssertTrue(error is ExitCode, "fail-closed standalone purge exits non-zero")
        }
    }

    /// REVERIFY LOW (status arm) — the same fall-through, exercised end-to-end through the
    /// REAL parsed `KVCacheStatusCommand.run()`. With the disk tier disabled, the serve
    /// holds no KV flock and its socket reply is `unavailable`/`disk_tier_disabled`; the
    /// CLI's `!payloadJSON.contains("unavailable")` guard must fall THROUGH to the
    /// standalone `tier.status()`, which surfaces the operator-critical disk residency.
    ///
    /// UNGATED: stdout must NOT be the raw socket reply (`disk_tier_disabled`) — a
    /// short-circuit regression would `emitRaw` that payload. OUTCOME-gated: when the
    /// standalone status succeeds (`status":"ok"`, keychain available) it surfaces the
    /// disk residency fields (`entry_count`); otherwise it fails closed on the namespace
    /// lock — either way it is the standalone path, not the socket's hot-only view.
    func testKVCacheStatusCLIParsedFallThroughSurfacesDiskResidencyWhenDiskTierDisabled() async throws {
        let root = try makeKVResidueRoot()
        let providerID = "prov-kvs-status-fallthrough"
        let keychain = KVInMemoryKeychain()
        try await seedCommittedEntry(root: root, namespaceID: providerID, keychain: keychain)
        let statusDiskBefore = await diskEntryCount(root: root, namespaceID: providerID, keychain: keychain)
        XCTAssertEqual(statusDiskBefore, 1)

        let socketPath = try makeSocketPath()
        let runtime = makeRuntime(modelID: "ready-model")
        await runtime.seedHotConversationForTest(
            key: "conv:kvs-synth:cli-s", tokens: (0 ..< 12).map(Int32.init), modelID: "ready-model")
        let configPath = try writeKVConfig(providerID: providerID, socketPath: socketPath, directory: root)

        let server = makeServer(socketPath: socketPath, modelRuntime: runtime)
        try await server.start()
        let (stdout, error) = await runCLICapturing {
            let command = try KVCacheStatusCommand.parse(["--config", configPath])
            try await command.run()
        }
        await server.stop()

        // UNGATED: the socket's disabled reply did NOT short-circuit as a raw status body.
        XCTAssertFalse(stdout.contains("disk_tier_disabled"),
                       "socket unavailable reply must not be emitted as the terminal status")
        // OUTCOME-gated: standalone status either surfaces disk residency, or fails closed
        // on the namespace lock (no Data-Protection Keychain). Both are the standalone path.
        if stdout.contains("\"status\":\"ok\"") {
            XCTAssertTrue(stdout.contains("\"entry_count\""),
                          "standalone status surfaces the on-disk residency")
            XCTAssertNil(error, "successful standalone status exits cleanly")
        } else {
            XCTAssertTrue(stdout.contains("namespace lock unavailable"),
                          "no keychain ⇒ standalone status fails closed on the namespace lock")
            XCTAssertTrue(error is ExitCode, "fail-closed standalone status exits non-zero")
        }
    }

    // MARK: - REVERIFY LOW helpers (parsed-CLI fall-through)

    /// A fresh absolute root for KV disk residue (perms are set by the tier's own
    /// `ensureDirectories`, exactly as `seedPriorEnabledRunResidue` relies on).
    private func makeKVResidueRoot() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kvcli-\(getpid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// Seed one committed on-disk entry for `namespaceID` under `root` via an ENABLED run
    /// with the injected in-memory keychain, then shut down (releasing the flock). Mirrors
    /// `seedPriorEnabledRunResidue` but lets the caller pin the root + namespace so a later
    /// CLI `makeTier(namespaceID: providerID, directory: root)` targets the SAME namespace.
    private func seedCommittedEntry(root: URL, namespaceID: String, keychain: KVInMemoryKeychain) async throws {
        let enabled = KVDiskTier(
            config: KVDiskCacheConfig(enabled: true, directory: root.path, minFreeBytes: 1024 * 1024),
            namespaceID: namespaceID, eligibilityTTLSeconds: 900, keychain: keychain, sink: KVRecordingEventSink())
        let activated = await enabled.activateForControlPlane()
        XCTAssertTrue(activated, "seed activate")
        let key = "conv:kvs-synth:residue"
        let seq = 5
        let index = try await enabled.store.currentIndex(rawKey: key)
        let sampled = try await enabled.store.highWatermark(rawKey: key)
        let byteCount = 1 * 2 * seq * 4 * KVCodecDType.f32.byteSize
        let snapshot = KVWriteSnapshot(
            rawKey: key, indexHMAC: try XCTUnwrap(index), tokens: Array(0 ..< Int32(seq)),
            layers: [KVLayerPayload(
                layerIndex: 0, classID: "KVCacheSimple", ndim: 4, dims: [1, 2, seq, 4], dtype: .f32,
                cacheOffset: seq, keyBytes: Data(count: byteCount), valueBytes: Data(count: byteCount))],
            identity: KVWriteIdentity(
                requestModel: "qwen-test", servedModelID: "qwen-test-served",
                modelSHA256: String(repeating: "b", count: 64), catalogRevision: "r1",
                tokenizerID: "tok-1", tokenizerConfigSHA256: String(repeating: "c", count: 64),
                chatTemplateSHA256: String(repeating: "d", count: 64), abiEpoch: 1,
                mlxSwiftLMRevision: "3.31.4", mlxVersion: "0.0.0", cacheClass: "KVCacheSimple",
                layerCount: 1, kvBits: nil, kvGroupSize: nil, kvQuantMode: nil, kvQuantPolicy: nil,
                decodePath: "ordinary", keyEpoch: 1),
            sampledPurgeGeneration: sampled, commitSequence: 1,
            createdAtMillis: 1_000_000, eligibleUntilMillis: 1_900_000,
            incarnation: "inc-\(UUID().uuidString)")
        guard case .committed = try await enabled.store.write(snapshot, nowMillis: 1_000_000) else {
            XCTFail("seed enabled write should commit"); throw ControlSocketTestError.unexpectedContainerLoader
        }
        await enabled.shutdown()
    }

    /// Count on-disk entries for `namespaceID` via a DISABLED observer tier (in-memory
    /// keychain, always available headless), releasing the flock before returning so the
    /// CLI's own standalone tier can acquire it.
    private func diskEntryCount(root: URL, namespaceID: String, keychain: KVInMemoryKeychain) async -> Int {
        let tier = KVDiskTier(
            config: KVDiskCacheConfig(enabled: false, directory: root.path, minFreeBytes: 1024 * 1024),
            namespaceID: namespaceID, eligibilityTTLSeconds: 900, keychain: keychain, sink: KVRecordingEventSink())
        let count = await tier.status()?.entryCount ?? -1
        await tier.shutdown()
        return count
    }

    /// Write a minimal YAML config the CLI resolves: provider_id (namespace), the live
    /// control-socket path, and a DISABLED kv_disk_cache pinned to `directory`.
    private func writeKVConfig(providerID: String, socketPath: URL, directory: URL) throws -> String {
        let cfgDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kvcli-cfg-\(getpid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cfgDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: cfgDir) }
        let cfgPath = cfgDir.appendingPathComponent("config.yaml").path
        let yaml = """
        provider_id: "\(providerID)"
        ctl_socket_path: "\(socketPath.path)"
        kv_disk_cache:
          enabled: false
          directory: "\(directory.path)"
        """
        try yaml.write(toFile: cfgPath, atomically: true, encoding: .utf8)
        return cfgPath
    }

    /// Run `body` while capturing whatever it writes to fd 1 (the CLI emits via
    /// `FileHandle.standardOutput`), and surface any thrown error (e.g. `ExitCode`).
    private func runCLICapturing(_ body: () async throws -> Void) async -> (stdout: String, error: Error?) {
        let pipe = Pipe()
        let saved = dup(STDOUT_FILENO)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        var thrown: Error?
        do { try await body() } catch { thrown = error }
        fflush(stdout)
        dup2(saved, STDOUT_FILENO)
        close(saved)
        pipe.fileHandleForWriting.closeFile()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (String(decoding: data, as: UTF8.self), thrown)
    }

    private func makeSocketPath() throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("mpcs-\(getpid())-\(Int.random(in: 0 ... 999_999))")
        return dir.appendingPathComponent("ctl.sock")
    }

    private func mode(path: String) -> mode_t {
        var status = stat()
        XCTAssertEqual(lstat(path, &status), 0)
        return status.st_mode & mode_t(0o777)
    }

    private func makeServer(
        socketPath: URL,
        modelRuntime: ModelRuntime,
        supportedModels: [String]? = nil
    ) -> ControlSocketServer {
        ControlSocketServer(
            socketPath: socketPath,
            modelRuntime: modelRuntime,
            supportedModels: supportedModels,
            idleTimeoutSeconds: 0.2
        )
    }

    /// Binds and listens on `path` like a real serve process would, then
    /// closes the listener without unlinking the file — reproducing the
    /// exact orphaned-inode state left behind when a process dies (SIGKILL,
    /// OOM, power loss) before its watchdog exit cleanup can run.
    private func createOrphanedSocket(at path: URL) throws {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var address = try unixAddress(path: path.path)
        let result = withUnsafePointer(to: &address.sockaddr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, address.length)
            }
        }
        XCTAssertEqual(result, 0)
        chmod(path.path, 0o600)
        XCTAssertEqual(Darwin.listen(fd, 128), 0)
        Darwin.close(fd)
    }

    private func socketIdentity(at path: URL) throws -> ControlSocketFileIdentity {
        var info = stat()
        XCTAssertEqual(Darwin.lstat(path.path, &info), 0)
        return ControlSocketFileIdentity(info)
    }

    private func rawConnect(socketPath: URL) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var address = try unixAddress(path: socketPath.path)
        let result = withUnsafePointer(to: &address.sockaddr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, address.length)
            }
        }
        if result != 0 {
            let err = errno
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        return fd
    }

    private func unixAddress(path: String) throws -> (sockaddr: sockaddr_un, length: socklen_t) {
        let pathBytes = Array(path.utf8)
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG))
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + pathBytes.count + 1)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            for (index, byte) in pathBytes.enumerated() {
                bytes[index] = byte
            }
            bytes[pathBytes.count] = 0
        }
        return (address, socklen_t(address.sun_len))
    }

    private func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var sent = 0
            while sent < rawBuffer.count {
                let count = Darwin.write(fd, base.advanced(by: sent), rawBuffer.count - sent)
                if count < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                sent += count
            }
        }
    }

    private func waitForEOF(fd: Int32, timeout: TimeInterval) throws -> Bool {
        var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let result = Darwin.poll(&pollFD, 1, Int32((timeout * 1000).rounded()))
        guard result > 0 else {
            return false
        }
        var byte: UInt8 = 0
        let count = Darwin.read(fd, &byte, 1)
        if count == 0 {
            return true
        }
        if count < 0 {
            return errno == ECONNRESET || errno == EBADF
        }
        return false
    }

    private func waitUntil(
        timeoutNanoseconds: UInt64,
        _ predicate: () async -> Bool
    ) async throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if await predicate() {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for condition")
    }

    private func makeRuntime(
        modelID: String?,
        targetAuthorities: [String: ModelRuntimeTargetAuthority] = [:],
        authorizedSwitchModelIDs: [String] = [],
        warmSwapEnabled: Bool = true
    ) -> ModelRuntime {
        ModelRuntime(
            modelID: modelID,
            warmSwapEnabled: warmSwapEnabled,
            targetAuthorities: targetAuthorities,
            authorizedSwitchModelIDs: authorizedSwitchModelIDs,
            testConversationCacheMemoryBudget: conversationCacheTestMemoryBudget(),
            loader: { _ in throw ControlSocketTestError.unexpectedContainerLoader },
            testLoader: { target in (target, "hash") }
        )
    }

    private func makeAdoptionAuthority() -> ModelAdoptionAuthorityWire {
        ModelAdoptionAuthorityWire(
            transactionID: "c13c5d4c-3e4f-47ac-b72d-7f8f172747a0",
            recommendationSHA256: String(repeating: "a", count: 64),
            expectedIncumbentModelID: "old-model",
            targetModelID: "new-model",
            targetArtifactPath: "/verified/new-model",
            targetArtifactSHA256: String(repeating: "b", count: 64),
            targetCatalogRevision: "catalog-r1",
            targetKVBits: 4,
            targetMaxContext: 4_000,
            targetMaxBatch: 2,
            targetDonorMode: false,
            serveKnobsSHA256: ModelAdoptionAuthorityWire.serveKnobsDigest(
                kvBits: 4,
                maxContext: 4_000,
                maxBatch: 2,
                donorMode: false
            ),
            catalogIdentitySHA256: String(repeating: "d", count: 64)
        )
    }
}

private enum ControlSocketTestError: Error {
    case unexpectedContainerLoader
}

private func nowMs() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1_000)
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set(_ value: Bool) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class RecordingWarmSetControl: WarmSetControl, @unchecked Sendable {
    static let entries = [
        WarmSetControlEntry(modelID: "ready-model", state: "warm", primary: true, pinned: true, leases: 0, slotsTotal: 4, slotsFree: 4),
    ]
    private let lock = NSLock()
    private var recorded: [String] = []
    var calls: [String] { lock.lock(); defer { lock.unlock() }; return recorded }

    func controlEntries() async -> [WarmSetControlEntry] { Self.entries }

    func check(_ modelID: String, limits: WarmModelLimits?) async -> WarmSetCheckOutcome {
        WarmSetCheckOutcome(status: "fits", detail: nil, report: nil)
    }

    func load(_ modelID: String, limits: WarmModelLimits?) async -> WarmSetLoadOutcome {
        record("load \(modelID)")
        return .insufficientMemory(detail: "needs 9 GiB")
    }

    func unload(_ modelID: String) async -> WarmSetUnloadOutcome {
        record("unload \(modelID)")
        return .busy
    }

    private func record(_ call: String) { lock.lock(); recorded.append(call); lock.unlock() }
}

final class ControlConfigUpdaterAuditTests: XCTestCase {
    func testDoesNotWipeInvalidUTF8ConfigOnUpdate() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctl-cfg-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let configURL = dir.appendingPathComponent("config.yaml")
        let corruptBytes = Data([0xFF, 0xFE, 0xFD, 0x80])
        try corruptBytes.write(to: configURL)
        _ = Darwin.chmod(configURL.path, 0o600)

        let reply = ControlConfigUpdater.apply(
            ControlConfigUpdateRequest(action: .clearLocalOnly),
            configURL: configURL
        )
        XCTAssertEqual(reply.status, "failed")
        XCTAssertEqual(try Data(contentsOf: configURL), corruptBytes)
    }

    func testRejectsOversizedAndInvalidWarmModelsBeforeWrite() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctl-warm-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let configURL = dir.appendingPathComponent("config.yaml")
        let initial = "model: mlx-community/Qwen3-8B-4bit\n"
        try initial.write(to: configURL, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(configURL.path, 0o600)

        let tooMany = (0..<65).map { "org/model-\($0)" }
        XCTAssertEqual(
            ControlConfigUpdater.apply(ControlConfigUpdateRequest(action: .setWarmModels, warmModels: tooMany), configURL: configURL).status,
            "invalid_request"
        )
        let tooLong = [String(repeating: "a", count: 257)]
        XCTAssertEqual(
            ControlConfigUpdater.apply(ControlConfigUpdateRequest(action: .setWarmModels, warmModels: tooLong), configURL: configURL).status,
            "invalid_request"
        )
        let unicodeSep = ["org/model\u{2028}injected: true"]
        XCTAssertEqual(
            ControlConfigUpdater.apply(ControlConfigUpdateRequest(action: .setWarmModels, warmModels: unicodeSep), configURL: configURL).status,
            "invalid_request"
        )
        XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), initial)
    }

    func testUpsertDeduplicatesKeysAndStripsInlineComments() {
        let yaml = """
        local_only: true # comment
        model: "org/a"
        local_only: true
        """
        XCTAssertEqual(ControlConfigUpdater.parseTopLevelValue(named: "local_only", from: yaml), "true")
        let updated = ControlConfigUpdater.upsertTopLevelLine(named: "local_only", line: "local_only: false", into: yaml)
        let occurrences = updated.split(separator: "\n").filter { $0.hasPrefix("local_only:") }
        XCTAssertEqual(occurrences, ["local_only: false"])
    }
}
