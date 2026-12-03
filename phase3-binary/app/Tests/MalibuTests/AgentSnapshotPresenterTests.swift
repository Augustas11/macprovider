import XCTest
@testable import Malibu

// AUDIT R1 ARCHITECT A1: rendering "not reported yet" must remain distinct
// from authoritative "$0.00" when a supported legacy peer omits telemetry.

final class AgentSnapshotPresenterTests: XCTestCase {
    private let prohibitedPublicTerms = [
        "compatibility set",
        "admission identity",
        "watchdog",
        "buyer-serving",
        "spec-023",
        "spec-026",
        "spec-027",
        "migration token",
        "credential custody",
        "coordinator admission",
        "provider cli",
        "macprovider-cli",
        "cli-owned",
        "terminal path",
        "referral_bootstrap_v1",
    ]

    func testEarningsLineShowsUnavailableWhenBothMetricsMissingWhileServing() {
        var s = AgentSnapshot.empty
        s.state = .serving
        XCTAssertEqual(AgentSnapshotPresenter.earningsLine(s), "USDC earnings unavailable")
    }

    func testMissingMalibuDailyIsNotPresentedAsAPendingReport() {
        var s = AgentSnapshot.empty
        s.state = .serving
        s.earningsUsdcToday = 0.04
        s.malibuAccruedToday = nil
        s.malibuAccruedAllTime = 12.5
        s.updateRewardInputs(
            trustTier: .provisional,
            providerEarningsFresh: true,
            malibuProjectionFresh: true,
            malibuHeld: 12.5,
            malibuRewardEligibility: MalibuRewardEligibility(
                earningState: "held",
                withdrawalState: "held",
                primaryReason: "held_provisional_trust_tier",
                reasons: ["held_provisional_trust_tier"]
            )
        )

        XCTAssertEqual(AgentSnapshotPresenter.earningsLine(s), "USDC today (UTC): $0.04")
        let malibu = AgentSnapshotPresenter.earningsCard(s).malibuLines.joined(separator: " ")
        XCTAssertEqual(malibu, "MALIBU balance: 12.50 (beta points) · 12.50 held · 0.00 not held. Held MALIBU is not released and not withdrawable. MALIBU has no withdrawals yet.")
        XCTAssertFalse(malibu.contains("not reported yet"))
        XCTAssertFalse(malibu.contains("locked until eligible"))
    }

    func testRunLineLabelsCurrentRunAndLifetimeRestarts() {
        var s = AgentSnapshot.empty
        s.state = .serving
        s.uptimeSec = 75
        s.restartCount = 2

        XCTAssertEqual(AgentSnapshotPresenter.runLine(s), "1m current run · 2 restarts lifetime")
    }

    func testShortShowsServingWhenNoEarningsYet() {
        var s = AgentSnapshot.empty
        s.state = .serving
        s.coordinatorConnected = true
        s.networkState = "buyer_serving"
        XCTAssertEqual(AgentSnapshotPresenter.short(s), "Serving")
    }

    func testCoordinatorConnectionWithoutNetworkStateIsNotBuyerServing() {
        var s = AgentSnapshot.empty
        s.state = .serving
        s.coordinatorConnected = true
        s.networkState = nil

        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(s))
        XCTAssertEqual(AgentSnapshotPresenter.short(s), "Connected")
        XCTAssertEqual(AgentSnapshotPresenter.dashboardHeadline(s), "Checking customer availability")
        XCTAssertEqual(
            AgentSnapshotPresenter.dashboardSubtitle(s),
            "Malibu has not received a current network approval status yet."
        )
        XCTAssertEqual(AgentSnapshotPresenter.stateLine(s), "Checking customer availability")
    }

    func testPublicStatusPresentsRequiredUserStates() {
        var waiting = AgentSnapshot.empty
        waiting.state = .reconnecting
        waiting.currentModelID = "llama"
        waiting.networkState = "live_verified"
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(waiting).title, "Waiting for network approval")

        var interrupted = AgentSnapshot.empty
        interrupted.state = .reconnecting
        interrupted.currentModelID = "llama"
        interrupted.networkState = "not_buyer_serving"
        XCTAssertEqual(
            AgentSnapshotPresenter.publicStatus(interrupted).title,
            "Customer availability is temporarily interrupted"
        )

        var preparing = AgentSnapshot.empty
        preparing.state = .starting
        preparing.lifecycleState = "loading_model"
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(preparing).title, "Model is preparing")

        var ready = AgentSnapshot.empty
        ready.state = .serving
        ready.networkState = "buyer_serving"
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(ready).title, "Provider is ready")
    }

    func testPublicStatusHoldsReadyAcrossTransientLiveVerifiedBlip() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "qwen3-8b"
        snapshot.networkState = "live_verified"
        snapshot.coordinatorConnected = false
        snapshot.lastBuyerServingAt = Date()
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationID = "obs-hold"
        snapshot.statusObservedAt = Date()
        snapshot.statusObservationValidForMS = 5_000
        snapshot.statusObservationFresh = true

        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Provider is ready")
        XCTAssertEqual(AgentSnapshotPresenter.short(snapshot), "Serving")
    }

    func testPublicStatusHoldsReadyAcrossBuyerServingUnknown() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "qwen3-8b"
        snapshot.networkState = "buyer_serving_unknown"
        snapshot.coordinatorConnected = true
        snapshot.lastBuyerServingAt = Date()
        snapshot.statusObservationFresh = true
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .serveUnresponsive,
                source: .status,
                userMessage: "Provider is not confirmed available for customer work.",
                evidence: "network_state=buyer_serving_unknown",
                observedAt: Date()
            )
        ]

        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Provider is ready")
        XCTAssertEqual(AgentSnapshotPresenter.consolidatedStatus(snapshot).phase, .live)
        XCTAssertNotEqual(
            AgentSnapshotPresenter.consolidatedStatus(snapshot).label,
            "Customer availability is interrupted"
        )
        XCTAssertEqual(AgentSnapshotPresenter.short(snapshot), "Serving")
        XCTAssertEqual(AgentSnapshotPresenter.dashboardHeadline(snapshot), "Provider is ready")
    }

    func testPublicStatusHoldsReadyAcrossCoordinatorUnavailableWithLastServing() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "qwen3-8b"
        snapshot.networkState = "coordinator_unavailable"
        snapshot.coordinatorConnected = false
        snapshot.lastBuyerServingAt = Date()
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .serveUnresponsive,
                source: .status,
                userMessage: "Provider is not confirmed available for customer work.",
                evidence: "network_state=coordinator_unavailable",
                observedAt: Date()
            )
        ]

        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Provider is ready")
        XCTAssertEqual(AgentSnapshotPresenter.consolidatedStatus(snapshot).phase, .live)
        XCTAssertNotEqual(
            AgentSnapshotPresenter.consolidatedStatus(snapshot).label,
            "Customer availability is interrupted"
        )
        XCTAssertNotEqual(
            AgentSnapshotPresenter.consolidatedStatus(snapshot).label,
            "Network unavailable"
        )
        XCTAssertEqual(AgentSnapshotPresenter.short(snapshot), "Serving")
        XCTAssertTrue(
            AgentSnapshotPresenter.advertisedCapacityLine(snapshot).contains("available to customers")
        )
    }

    func testNotBuyerServingDiagnosticDoesNotHoldLive() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "qwen3-8b"
        snapshot.networkState = "not_buyer_serving"
        snapshot.lastBuyerServingAt = Date()
        snapshot.updateBuyerServingHold()
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .serveUnresponsive,
                source: .status,
                userMessage: "Provider is not confirmed available for customer work.",
                evidence: "network_state=not_buyer_serving",
                observedAt: Date()
            )
        ]

        XCTAssertNil(snapshot.lastBuyerServingAt)
        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(
            AgentSnapshotPresenter.publicStatus(snapshot).title,
            "Customer availability is interrupted"
        )
    }

    func testPublicStatusStillWaitsForApprovalOnFirstJoin() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .reconnecting
        snapshot.currentModelID = "qwen3-8b"
        snapshot.networkState = "live_verified"
        snapshot.coordinatorConnected = true
        snapshot.lastBuyerServingAt = nil

        XCTAssertEqual(
            AgentSnapshotPresenter.publicStatus(snapshot).title,
            "Waiting for network approval"
        )
    }

    func testFirstJoinUnknownDiagnosticDoesNotFakeLive() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "qwen3-8b"
        snapshot.networkState = "buyer_serving_unknown"
        snapshot.coordinatorConnected = true
        snapshot.lastBuyerServingAt = nil
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .serveUnresponsive,
                source: .status,
                userMessage: "Provider is not confirmed available for customer work.",
                evidence: "network_state=buyer_serving_unknown",
                observedAt: Date()
            )
        ]

        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertNotEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Provider is ready")
        XCTAssertNotEqual(AgentSnapshotPresenter.consolidatedStatus(snapshot).phase, .live)
    }

    func testPersistedBuyerServingHoldKeepsReadyAfterRelaunchBlip() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-observation-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let providerID = "mp-1962fb3ccb9fa0d227767c3a77b54fbe"
        let servedAt = Date().addingTimeInterval(-120)
        DashboardObservationStore.save(
            DashboardObservationStore.Record(
                providerID: providerID,
                lastBuyerServingAt: servedAt,
                hasObservedProviderEarnings: true,
                earningsUsdcToday: 0.04,
                earningsUsdcWeek: 0.12,
                earningsUsdcPending: 0.01,
                earningsUsdcLifetime: 18.4,
                malibuAccruedToday: 2,
                malibuAccruedAllTime: 8,
                malibuWithdrawable: 8,
                malibuHeld: 0,
                walletBound: true,
                recordedAt: Date()
            ),
            fileURL: fileURL
        )

        let record = DashboardObservationStore.load(providerID: providerID, fileURL: fileURL)
        XCTAssertEqual(
            record?.lastBuyerServingAt?.timeIntervalSince1970 ?? 0,
            servedAt.timeIntervalSince1970,
            accuracy: 1
        )
        XCTAssertEqual(record?.earningsUsdcToday, 0.04)
        XCTAssertNil(DashboardObservationStore.load(providerID: "mp-other", fileURL: fileURL))

        var snapshot = AgentSnapshot.empty
        snapshot.state = .starting
        snapshot.localProviderID = providerID
        snapshot.lastBuyerServingAt = record?.lastBuyerServingAt
        snapshot.hasObservedProviderEarnings = record?.hasObservedProviderEarnings ?? false
        snapshot.earningsUsdcToday = record?.earningsUsdcToday
        snapshot.state = .serving
        snapshot.currentModelID = "qwen3-8b"
        snapshot.networkState = "live_verified"
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationID = "obs-relaunch"
        snapshot.statusObservedAt = Date()
        snapshot.statusObservationValidForMS = 5_000
        snapshot.statusObservationFresh = true

        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Provider is ready")
        XCTAssertTrue(AgentSnapshotPresenter.earningsCard(snapshot).usdcSummary.contains("$0.04 today (UTC)"))
    }

    func testIncumbentJobHistoryHoldsReadyOnFirstLaunchWithoutPersistFile() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "qwen3-8b"
        snapshot.networkState = "live_verified"
        snapshot.coordinatorConnected = false
        snapshot.requestsServedAllTime = 12
        snapshot.earningsUsdcLifetime = 18.4
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationID = "obs-incumbent"
        snapshot.statusObservedAt = Date()
        snapshot.statusObservationValidForMS = 5_000
        snapshot.statusObservationFresh = true
        snapshot.updateBuyerServingHold()

        XCTAssertNotNil(snapshot.lastBuyerServingAt)
        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Provider is ready")
    }

    func testBuyerServingHoldClearsOnCoordinatorNotServing() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "qwen3-8b"
        snapshot.networkState = "not_buyer_serving"
        snapshot.lastBuyerServingAt = Date()
        snapshot.updateBuyerServingHold()

        XCTAssertNil(snapshot.lastBuyerServingAt)
        XCTAssertEqual(
            AgentSnapshotPresenter.publicStatus(snapshot).title,
            "Customer availability is temporarily interrupted"
        )
    }

    func testBuyerServingHoldClearsOnLifecycleNetworkOffline() {
        var snapshot = buyerServingObservationSnapshot(
            observedAt: Date().addingTimeInterval(
                -(LocalStatusObservationPolicy.displayRetentionSeconds + 1)
            )
        )
        snapshot.lastBuyerServingAt = Date().addingTimeInterval(-30)
        XCTAssertTrue(snapshot.isHoldingBuyerServingReady())
        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))

        snapshot.lifecycleState = "network_offline"
        snapshot.updateBuyerServingHold()

        XCTAssertNil(snapshot.lastBuyerServingAt)
        XCTAssertFalse(snapshot.isHoldingBuyerServingReady())
        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot))
    }

    func testBuyerServingHoldClearsOnStatusInvalidation() {
        var snapshot = buyerServingObservationSnapshot(observedAt: Date())
        snapshot.updateBuyerServingHold()
        XCTAssertNotNil(snapshot.lastBuyerServingAt)
        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))

        snapshot.invalidateLocalStatusObservation()

        XCTAssertNil(snapshot.lastBuyerServingAt)
        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertNotEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Provider is ready")
    }

    func testHardFailInvalidationDoesNotReholdFromIncumbentEarnings() {
        var snapshot = buyerServingObservationSnapshot(observedAt: Date())
        snapshot.updateBuyerServingHold()
        snapshot.requestsServedAllTime = 12
        snapshot.earningsUsdcLifetime = 18.4
        XCTAssertNotNil(snapshot.lastBuyerServingAt)

        snapshot.invalidateLocalStatusObservation(clearBuyerServingHold: true)

        XCTAssertNil(snapshot.lastBuyerServingAt)
        XCTAssertTrue(snapshot.hasIncumbentBuyerServingEvidence)
        XCTAssertFalse(snapshot.isHoldingBuyerServingReady())
        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertNotEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Provider is ready")
    }

    @MainActor
    func testHardFailIdentityMismatchDemotesServingSnapshotState() {
        var snapshot = buyerServingObservationSnapshot(observedAt: Date())
        snapshot.currentModelID = "qwen3-8b"
        snapshot.updateBuyerServingHold()
        snapshot.invalidateLocalStatusObservation(clearBuyerServingHold: true)
        let agent = MalibuAgent(initialSnapshot: snapshot)
        XCTAssertEqual(agent.snapshot.state, .serving)

        agent.reconcileNetworkStateForTest(
            localReady: false,
            hardFailClosed: true,
            identityMismatch: true
        )

        XCTAssertEqual(agent.snapshot.state, .error)
        XCTAssertNotEqual(AgentSnapshotPresenter.short(agent.snapshot), "Serving")
        XCTAssertEqual(
            agent.snapshot.lastError,
            "Installed provider identity does not match this Mac."
        )
    }

    @MainActor
    func testHardFailMissingLaunchdPidDemotesServingSnapshotState() {
        var snapshot = buyerServingObservationSnapshot(observedAt: Date())
        snapshot.currentModelID = "qwen3-8b"
        snapshot.updateBuyerServingHold()
        snapshot.invalidateLocalStatusObservation(clearBuyerServingHold: true)
        let agent = MalibuAgent(initialSnapshot: snapshot)
        XCTAssertEqual(agent.snapshot.state, .serving)

        agent.reconcileNetworkStateForTest(
            localReady: false,
            hardFailClosed: true,
            identityMismatch: false
        )

        XCTAssertNotEqual(agent.snapshot.state, .serving)
        XCTAssertNotEqual(AgentSnapshotPresenter.short(agent.snapshot), "Serving")
    }

    @MainActor
    func testIndeterminateLocalMissDoesNotDemoteHeldServingState() {
        var snapshot = buyerServingObservationSnapshot(observedAt: Date())
        snapshot.currentModelID = "qwen3-8b"
        snapshot.updateBuyerServingHold()
        let agent = MalibuAgent(initialSnapshot: snapshot)
        XCTAssertEqual(agent.snapshot.state, .serving)

        agent.reconcileNetworkStateForTest(
            localReady: false,
            hardFailClosed: false,
            identityMismatch: false
        )

        XCTAssertEqual(agent.snapshot.state, .serving)
        XCTAssertEqual(AgentSnapshotPresenter.short(agent.snapshot), "Serving")
    }

    @MainActor
    func testHardFailDoesNotRepersistDashboardBuyerServingHold() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-observation-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let providerID = "mp-hardfail-hold-\(UUID().uuidString.prefix(8))"
        let servedAt = Date().addingTimeInterval(-90)
        DashboardObservationStore.save(
            DashboardObservationStore.Record(
                providerID: providerID,
                lastBuyerServingAt: servedAt,
                hasObservedProviderEarnings: true,
                earningsUsdcToday: 0.04,
                earningsUsdcWeek: 0.12,
                earningsUsdcPending: 0.01,
                earningsUsdcLifetime: 18.4,
                malibuAccruedToday: 2,
                malibuAccruedAllTime: 8,
                malibuWithdrawable: 8,
                malibuHeld: 0,
                walletBound: true,
                recordedAt: Date()
            ),
            fileURL: fileURL
        )

        var snapshot = buyerServingObservationSnapshot(observedAt: Date())
        snapshot.localProviderID = providerID
        snapshot.currentModelID = "qwen3-8b"
        snapshot.updateBuyerServingHold()
        snapshot.invalidateLocalStatusObservation(clearBuyerServingHold: true)
        let agent = MalibuAgent(initialSnapshot: snapshot)
        agent.setDashboardObservationFileURLForTest(fileURL)

        agent.reconcileNetworkStateForTest(
            localReady: false,
            hardFailClosed: true,
            identityMismatch: true
        )

        XCTAssertEqual(agent.snapshot.state, .error)
        XCTAssertNil(agent.snapshot.lastBuyerServingAt)
        XCTAssertNil(DashboardObservationStore.load(providerID: providerID, fileURL: fileURL)?.lastBuyerServingAt)
    }

    @MainActor
    func testPidGoneHardFailDoesNotRepersistDashboardBuyerServingHold() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-observation-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let providerID = "mp-pidgone-hold-\(UUID().uuidString.prefix(8))"
        DashboardObservationStore.save(
            DashboardObservationStore.Record(
                providerID: providerID,
                lastBuyerServingAt: Date().addingTimeInterval(-90),
                hasObservedProviderEarnings: true,
                earningsUsdcToday: 0.04,
                earningsUsdcWeek: 0.12,
                earningsUsdcPending: 0.01,
                earningsUsdcLifetime: 18.4,
                malibuAccruedToday: 2,
                malibuAccruedAllTime: 8,
                malibuWithdrawable: 8,
                malibuHeld: 0,
                walletBound: true,
                recordedAt: Date()
            ),
            fileURL: fileURL
        )

        var snapshot = buyerServingObservationSnapshot(observedAt: Date())
        snapshot.localProviderID = providerID
        snapshot.currentModelID = "qwen3-8b"
        snapshot.updateBuyerServingHold()
        snapshot.networkState = "buyer_serving_unknown"
        snapshot.invalidateLocalStatusObservation(clearBuyerServingHold: true)
        let agent = MalibuAgent(initialSnapshot: snapshot)
        agent.setDashboardObservationFileURLForTest(fileURL)

        agent.reconcileNetworkStateForTest(
            localReady: false,
            hardFailClosed: true,
            identityMismatch: false
        )

        XCTAssertNotEqual(agent.snapshot.state, .serving)
        XCTAssertNil(agent.snapshot.lastBuyerServingAt)
        XCTAssertNil(DashboardObservationStore.load(providerID: providerID, fileURL: fileURL)?.lastBuyerServingAt)
    }

    func testBuyerServingHoldSurvivesPollMissInvalidationWhileLaunchdAlive() {
        var snapshot = buyerServingObservationSnapshot(observedAt: Date())
        snapshot.updateBuyerServingHold()
        XCTAssertNotNil(snapshot.lastBuyerServingAt)
        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))

        snapshot.invalidateLocalStatusObservation(clearBuyerServingHold: false)
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .serveUnresponsive,
                source: .status,
                userMessage: "Provider is not confirmed available for customer work.",
                evidence: "network_state=buyer_serving_unknown",
                observedAt: Date()
            )
        ]

        XCTAssertNotNil(snapshot.lastBuyerServingAt)
        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Provider is ready")
        XCTAssertEqual(AgentSnapshotPresenter.consolidatedStatus(snapshot).phase, .live)
        XCTAssertEqual(AgentSnapshotPresenter.short(snapshot), "Serving")
    }

    func testBuyerServingHoldSurvivesExpiredObservation() {
        var snapshot = buyerServingObservationSnapshot(
            observedAt: Date().addingTimeInterval(
                -(LocalStatusObservationPolicy.displayRetentionSeconds + 1)
            )
        )
        snapshot.lastBuyerServingAt = Date().addingTimeInterval(-30)
        snapshot.networkState = "live_verified"

        XCTAssertFalse(snapshot.isLocalStatusObservationCurrent())
        XCTAssertTrue(snapshot.isHoldingBuyerServingReady())
        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Provider is ready")
        XCTAssertEqual(AgentSnapshotPresenter.short(snapshot), "Serving")
    }

    func testPublicStatusDistinguishesHardwareVerificationFromGenericReconnect() {
        var pending = AgentSnapshot.empty
        pending.state = .reconnecting
        pending.currentModelID = "llama"
        pending.networkState = "live_verified"
        pending.lifecycleState = "coordinator_unavailable"
        pending.lifecycleReason = "autotune_evidence_required"

        let pendingStatus = AgentSnapshotPresenter.publicStatus(pending)
        XCTAssertEqual(pendingStatus.title, "Pending hardware verification")
        XCTAssertEqual(
            pendingStatus.safeNextAction,
            "Keep Malibu online · retry setup if this lasts more than an hour."
        )
        XCTAssertEqual(pendingStatus.executableAction, .retryHardwareVerification)
        XCTAssertFalse(pendingStatus.safeNextAction?.contains("macprovider-cli") == true)
        XCTAssertTrue(pendingStatus.detail?.contains("usually under an hour") == true)
        XCTAssertFalse(pendingStatus.detail?.contains("wait for operator approval") == true)
        XCTAssertEqual(AgentSnapshotPresenter.short(pending), "Pending")
        XCTAssertEqual(AgentSnapshotPresenter.modelLine(pending), "llama")
        XCTAssertEqual(
            AgentSnapshotPresenter.lifecycleLine(pending),
            "Pending hardware verification · Usually under an hour · keep online"
        )

        var rejected = AgentSnapshot.empty
        rejected.state = .reconnecting
        rejected.currentModelID = "llama"
        rejected.lifecycleState = "catalog_incompatible"
        rejected.lifecycleReason = "autotune_evidence_invalid"

        let rejectedStatus = AgentSnapshotPresenter.publicStatus(rejected)
        XCTAssertEqual(rejectedStatus.title, "Not eligible: admission evidence failed")
        XCTAssertEqual(rejectedStatus.safeNextAction, "Retry provider setup while online.")
        XCTAssertEqual(rejectedStatus.executableAction, .retryHardwareVerification)
        XCTAssertFalse(rejectedStatus.safeNextAction?.contains("macprovider-cli") == true)
        XCTAssertEqual(AgentSnapshotPresenter.short(rejected), "Ineligible")
        XCTAssertEqual(AgentSnapshotPresenter.stateLine(rejected), "Not eligible: admission evidence failed")
        XCTAssertEqual(
            AgentSnapshotPresenter.lifecycleLine(rejected),
            "Not eligible: admission evidence failed · Retry provider setup while online"
        )

        var binaryMismatch = rejected
        binaryMismatch.lifecycleReason = "autotune_evidence_binary_version_mismatch"
        XCTAssertEqual(
            AgentSnapshotPresenter.publicStatus(binaryMismatch).title,
            "Not eligible: admission evidence failed"
        )
        XCTAssertEqual(AgentSnapshotPresenter.short(binaryMismatch), "Ineligible")

        var uncatalogued = AgentSnapshot.empty
        uncatalogued.state = .reconnecting
        uncatalogued.currentModelID = "llama"
        uncatalogued.lifecycleState = "catalog_incompatible"
        uncatalogued.lifecycleReason = "autotune_model_uncatalogued"
        let uncataloguedStatus = AgentSnapshotPresenter.publicStatus(uncatalogued)
        XCTAssertEqual(uncataloguedStatus.title, "This Mac is not currently eligible")
        XCTAssertEqual(uncataloguedStatus.safeNextAction, "Retry provider setup while online.")
        XCTAssertEqual(uncataloguedStatus.executableAction, .retryHardwareVerification)
        XCTAssertTrue(uncataloguedStatus.detail?.contains("supported model") == true)
        XCTAssertEqual(AgentSnapshotPresenter.stateLine(uncatalogued), "This Mac is not currently eligible")
        XCTAssertEqual(
            AgentSnapshotPresenter.lifecycleLine(uncatalogued),
            "This Mac is not currently eligible · Retry setup to apply a supported model"
        )

        var capExceeded = AgentSnapshot.empty
        capExceeded.state = .reconnecting
        capExceeded.lifecycleState = "catalog_incompatible"
        capExceeded.lifecycleReason = "autotune_model_cap_exceeded"
        let capStatus = AgentSnapshotPresenter.publicStatus(capExceeded)
        XCTAssertEqual(capStatus.executableAction, .retryHardwareVerification)
        XCTAssertEqual(
            AgentSnapshotPresenter.lifecycleLine(capExceeded),
            "Not eligible: admission evidence failed · Retry setup to apply a smaller admitted model"
        )
    }

    func testBlockedPublicStatesExposeExactlyOneSafeAction() {
        let snapshots: [AgentSnapshot] = [
            {
                var s = AgentSnapshot.empty
                s.state = .reconnecting
                s.currentModelID = "llama"
                s.networkState = "live_verified"
                return s
            }(),
            {
                var s = AgentSnapshot.empty
                s.state = .reconnecting
                s.currentModelID = "llama"
                s.networkState = "not_buyer_serving"
                return s
            }(),
            {
                var s = AgentSnapshot.empty
                s.state = .starting
                s.lifecycleState = "loading_model"
                return s
            }(),
        ]

        for snapshot in snapshots {
            let action = AgentSnapshotPresenter.publicStatus(snapshot).safeNextAction
            XCTAssertEqual([action].compactMap { $0 }.count, 1)
        }
    }

    func testPausedPublicStateTakesPrecedenceOverPreparingFallback() {
        var withoutModel = AgentSnapshot.empty
        withoutModel.state = .paused
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(withoutModel).title, "Provider is paused")
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(withoutModel).safeNextAction, "Choose Resume when ready.")

        var withModel = AgentSnapshot.empty
        withModel.state = .paused
        withModel.currentModelID = "llama"
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(withModel).title, "Provider is paused")
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(withModel).safeNextAction, "Choose Resume when ready.")
    }

    func testPublicStatusDoesNotTreatMissingNetworkStateAsApproval() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "llama"
        snapshot.networkState = nil

        let status = AgentSnapshotPresenter.publicStatus(snapshot)
        XCTAssertEqual(status.title, "Checking customer availability")
        XCTAssertEqual(status.safeNextAction, "Keep Malibu open while status updates.")
    }

    func testStaleBuyerServingUnknownDoesNotClaimNetworkApproval() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "llama"
        snapshot.networkState = "buyer_serving_unknown"
        snapshot.statusObservationFresh = false

        let status = AgentSnapshotPresenter.publicStatus(snapshot)
        XCTAssertEqual(status.title, "Checking customer availability")
        XCTAssertEqual(status.safeNextAction, "Keep Malibu open while status updates.")
    }

    func testOptionalLatestReleaseDoesNotMakeProviderIneligible() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "llama"
        snapshot.networkState = nil
        snapshot.cliVersion = "1.8.40"
        snapshot.latestReleaseVersion = "1.8.41"

        let status = AgentSnapshotPresenter.publicStatus(snapshot)
        XCTAssertEqual(status.title, "Checking customer availability")
        XCTAssertEqual(status.safeNextAction, "Keep Malibu open while status updates.")
        XCTAssertNotEqual(status.title, "This Mac is not currently eligible")
    }

    func testFailedReadinessRefreshInvalidatesPriorServingVerdict() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.networkState = "buyer_serving"

        snapshot.markCoordinatorReadinessUnknown()

        XCTAssertEqual(snapshot.networkState, "buyer_serving_unknown")
        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot))
    }

    func testShortShowsReconnectWhenLocalOnly() {
        var s = AgentSnapshot.empty
        s.state = .reconnecting
        s.coordinatorConnected = false
        s.currentModelID = "model-a"
        XCTAssertEqual(AgentSnapshotPresenter.short(s), "Reconnect")
    }

    func testShortShowsReconnectWhenReconnecting() {
        var s = AgentSnapshot.empty
        s.state = .reconnecting
        XCTAssertEqual(AgentSnapshotPresenter.short(s), "Reconnect")
    }

    func testShortShowsFormattedDollarsWhenPopulated() {
        var s = AgentSnapshot.empty
        s.state = .serving
        s.networkState = "buyer_serving"
        s.earningsUsdcToday = 12.34
        XCTAssertEqual(AgentSnapshotPresenter.short(s), "$12.34")
    }

    func testStateLineIncludesLastErrorOnError() {
        var s = AgentSnapshot.empty
        s.state = .error
        s.lastError = "boom"
        XCTAssertEqual(
            AgentSnapshotPresenter.stateLine(s),
            "Details are available in Diagnostics."
        )
    }

    func testProvisionalMalibuIsKeptOffTheMenuEarningsRow() {
        var s = AgentSnapshot.empty
        s.state = .serving
        s.earningsUsdcToday = 1
        s.malibuAccruedToday = 2
        s.updateRewardInputs(
            trustTier: .provisional,
            providerEarningsFresh: true,
            malibuProjectionFresh: true,
            malibuRewardEligibility: MalibuRewardEligibility(
                earningState: "held",
                withdrawalState: "held",
                primaryReason: "held_provisional_trust_tier",
                reasons: ["held_provisional_trust_tier"]
            )
        )
        XCTAssertEqual(AgentSnapshotPresenter.earningsLine(s), "USDC today (UTC): $1.00")
        XCTAssertFalse(AgentSnapshotPresenter.earningsLine(s).contains("unlocks at Trusted"))
    }

    func testBacklogLineOnlyWhenWalletUnbound() {
        var s = AgentSnapshot.empty
        s.unpaidLedgerBacklogUSDC = 10
        s.unpaidLedgerBacklogMALIBU = 5
        s.walletBound = false
        s.updateRewardInputs(providerEarningsFresh: true, malibuProjectionFresh: true)
        XCTAssertNotNil(AgentSnapshotPresenter.backlogLine(s))
        s.walletBound = true
        XCTAssertNil(AgentSnapshotPresenter.backlogLine(s))
    }

    func testCredentialConditionTableUsesPreciseRecoveryGuidance() {
        let cases: [(state: String, action: String, expected: String, repairable: Bool)] = [
            ("ready", "none", "safe after restart", false),
            ("missing", "repair_from_protected_source", "recovery available", true),
            ("locked", "unlock_keychain", "unlock and retry", false),
            ("not_logged_in", "login", "sign in and retry", false),
            ("permission_denied", "authorize_keychain", "access denied", false),
            ("corrupt", "repair_from_protected_source", "recovery available", true),
            ("conflict", "restore_or_reenroll", "automatic repair refused", false),
            ("keychain_failure", "repair_keychain", "database failure", false),
            ("incompatible", "update_or_reinstall", "update or reinstall", false),
            ("unavailable", "retry", "unavailable", false),
        ]

        for item in cases {
            var snapshot = AgentSnapshot.empty
            snapshot.credentialState = item.state
            snapshot.credentialRecoveryAction = item.action
            snapshot.credentialRestartSafe = item.state == "ready"
            XCTAssertTrue(
                AgentSnapshotPresenter.credentialLine(snapshot).localizedCaseInsensitiveContains(item.expected),
                "unexpected presentation for \(item.state)"
            )
            XCTAssertEqual(AgentSnapshotPresenter.canRepairCredential(snapshot), item.repairable)
        }
    }

    func testAdmissionIdentityDistinguishesProofFromExemption() {
        var snapshot = AgentSnapshot.empty
        snapshot.admissionIdentityState = "ready"

        snapshot.coordinatorIdentityAdmissionMode = "signature"
        XCTAssertEqual(
            AgentSnapshotPresenter.admissionIdentityLine(snapshot),
            "Ready · verified"
        )

        snapshot.coordinatorIdentityAdmissionMode = "exemption"
        XCTAssertEqual(
            AgentSnapshotPresenter.admissionIdentityLine(snapshot),
            "Ready locally · temporary network approval active"
        )
    }

    func testAdmissionIdentityRecoveryShowsCandidateAndOperatorAction() {
        var snapshot = AgentSnapshot.empty
        snapshot.admissionIdentityState = "recovery_pending"
        snapshot.admissionIdentityPendingPublicKeySHA256 = String(repeating: "a", count: 64)

        let line = AgentSnapshotPresenter.admissionIdentityLine(snapshot)
        XCTAssertTrue(line.contains("Approval required"), line)
        XCTAssertTrue(line.contains("aaaaaaaaaaaa…"), line)
        XCTAssertTrue(line.contains("activate in Malibu"), line)
        XCTAssertTrue(AgentSnapshotPresenter.canRepairAdmissionIdentity(snapshot))
        XCTAssertEqual(
            AgentSnapshotPresenter.admissionIdentityRepairButtonTitle(snapshot),
            "Activate approved verification"
        )
    }

    func testAdmissionIdentityRepairStagesWithoutTerminalAndExplainsApprovalGate() {
        var snapshot = AgentSnapshot.empty
        snapshot.admissionIdentityState = "degraded_previous_key"
        snapshot.localStatusCapabilities = []
        XCTAssertTrue(AgentSnapshotPresenter.canRepairAdmissionIdentity(snapshot))
        XCTAssertEqual(
            AgentSnapshotPresenter.admissionIdentityRepairButtonTitle(snapshot),
            "Repair network verification"
        )

        snapshot.admissionIdentityRecoveryApprovalInstruction = "distinct second operator approval required"
        snapshot.admissionIdentityRecoveryJournalState = "approval_required"
        snapshot.statusObservationFresh = false
        XCTAssertTrue(AgentSnapshotPresenter.canRepairAdmissionIdentity(snapshot))
        XCTAssertTrue(
            AgentSnapshotPresenter.admissionIdentityLine(snapshot).contains("Approval required"),
            "the signed CLI-owned journal remains actionable while local HTTP status is unavailable"
        )
        XCTAssertEqual(
            AgentSnapshotPresenter.admissionIdentityRepairButtonTitle(snapshot),
            "Activate approved verification"
        )
    }

    func testDurableRecoveryStatusRehydratesFreshAppSnapshot() throws {
        let candidate = String(repeating: "d", count: 64)
        let data = try JSONSerialization.data(withJSONObject: [
            "contract_version": 1,
            "operation": "admission_identity_recovery_status",
            "provider_id": "provider-a",
            "state": "approval_required",
            "candidate_public_key_sha256": candidate,
            "restart_safe": true,
            "admin_request": [
                "method": "POST",
                "path": "/admin/provider-admission-identity/recover",
                "body": [
                    "provider_id": "provider-a",
                    "candidate_public_key_sha256": candidate,
                    "requested_until": "2026-07-14T13:00:00Z",
                    "reason": "Malibu admission identity recovery",
                    "incident_id": "incident-585",
                ],
                "approval_path_template": "/admin/provider-admission-identity/recover/{pending_id}/approve",
            ],
        ])
        let recovery = try JSONDecoder().decode(
            ProviderCredentialHandoffRunner.AdmissionRecoverySnapshot.self,
            from: data
        )
        var snapshot = AgentSnapshot.empty
        snapshot.localProviderID = "provider-a"
        snapshot.statusObservationFresh = true
        snapshot.applyAdmissionIdentityRecoveryJournal(recovery)

        XCTAssertEqual(snapshot.admissionIdentityRecoveryJournalState, "approval_required")
        XCTAssertEqual(snapshot.admissionIdentityPendingPublicKeySHA256, candidate)
        XCTAssertTrue(try XCTUnwrap(snapshot.admissionIdentityRecoveryOperatorRequest).contains("incident-585"))
        XCTAssertTrue(AgentSnapshotPresenter.canRepairAdmissionIdentity(snapshot))
        XCTAssertEqual(
            AgentSnapshotPresenter.admissionIdentityRepairButtonTitle(snapshot),
            "Activate approved verification"
        )
    }

    func testAdmissionIdentityRecoveryConfigMismatchIsActionable() {
        XCTAssertEqual(
            AgentSnapshotPresenter.admissionIdentityRecoveryConfigError(
                expectedProviderID: "provider-a",
                configuredProviderID: "provider-b"
            ),
            "Network verification repair refused because config provider_id provider-b does not match the active provider provider-a."
        )
        XCTAssertNotNil(AgentSnapshotPresenter.admissionIdentityRecoveryConfigError(
            expectedProviderID: "provider-a",
            configuredProviderID: nil
        ))
    }

    func testAdmissionIdentityPreviousKeyShowsGraceDeadline() {
        var snapshot = AgentSnapshot.empty
        snapshot.admissionIdentityState = "degraded_previous_key"
        snapshot.admissionIdentityPreviousValidUntil = ISO8601DateFormatter().date(
            from: "2026-07-21T12:00:00Z"
        )

        XCTAssertEqual(
            AgentSnapshotPresenter.admissionIdentityLine(snapshot),
            "Using previous verification until 2026-07-21T12:00:00Z · repair network verification"
        )
    }

    func testStatusContractAndLifecycleExposeCLIAuthoredInstance() {
        var snapshot = AgentSnapshot.empty
        snapshot.localStatusContractVersion = 1
        snapshot.localStatusContractCompatible = true
        snapshot.localStatusLifecycleOwner = "macprovider_cli"
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationID = "observation-a"
        snapshot.statusObservedAt = Date()
        snapshot.statusObservationValidForMS = 5_000
        snapshot.statusObservationFresh = true
        snapshot.serviceInstanceID = "abcdef0123456789"
        snapshot.servicePID = 4321
        snapshot.serviceRole = "serve"
        snapshot.lifecycleState = "busy"
        snapshot.lifecycleReason = "request_capacity_full"

        XCTAssertEqual(AgentSnapshotPresenter.statusContractLine(snapshot), "v1 · macprovider_cli")
        XCTAssertEqual(AgentSnapshotPresenter.serviceInstanceLine(snapshot), "serve · PID 4321 · abcdef01")
        XCTAssertEqual(AgentSnapshotPresenter.lifecycleLine(snapshot), "busy · request capacity full")

        snapshot.lifecycleLeaseState = "active"
        snapshot.admissionIdentityPreviousValidUntil = Date()
        snapshot.lifecycleLeaseKind = "maintenance"
        snapshot.lifecycleLeaseOperationID = "provider repair"
        XCTAssertEqual(
            AgentSnapshotPresenter.lifecycleLine(snapshot),
            "Update or repair in progress · provider repair"
        )

        snapshot.lifecycleLeaseState = "invalid"
        XCTAssertEqual(
            AgentSnapshotPresenter.lifecycleLine(snapshot),
            "Provider recovery status needs a restart"
        )

        snapshot.lifecycleLeaseState = nil
        snapshot.lifecycleRecordState = "missing"
        XCTAssertEqual(
            AgentSnapshotPresenter.lifecycleLine(snapshot),
            "Provider history missing · restart required"
        )
        snapshot.lifecycleRecordState = "invalid"
        XCTAssertEqual(
            AgentSnapshotPresenter.lifecycleLine(snapshot),
            "Provider history invalid · restart required"
        )

        snapshot.localStatusContractCompatible = false
        XCTAssertEqual(AgentSnapshotPresenter.statusContractLine(snapshot), "Incompatible · update Malibu")

        snapshot.localStatusContractCompatible = true
        snapshot.statusObservationFresh = false
        XCTAssertEqual(AgentSnapshotPresenter.statusContractLine(snapshot), "Compatible · checking again")
    }

    func testCompatibilitySetLineDistinguishesSignedAndLegacyReleases() {
        var snapshot = AgentSnapshot.empty
        XCTAssertEqual(
            AgentSnapshotPresenter.compatibilitySetLine(snapshot),
            "Status not reported"
        )

        snapshot.cliVersion = "1.9.0"
        snapshot.compatibilitySetID = "Augustas11/macprovider:v1.9.0@0123456789abcdef0123456789abcdef01234567"
        snapshot.compatibilitySetSHA256 = String(repeating: "a", count: 64)
        snapshot.catalogReleaseID = "published-2026-07-14"
        XCTAssertEqual(
            AgentSnapshotPresenter.compatibilitySetLine(snapshot),
            "v1.9.0 · up to date"
        )
    }

    func testLifecycleStatesUsePlainLanguageAndSafeNextActions() {
        var snapshot = AgentSnapshot.empty
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationID = "observation-a"
        snapshot.statusObservedAt = Date()
        snapshot.statusObservationValidForMS = 5_000
        snapshot.statusObservationFresh = true
        snapshot.lifecycleState = "catalog_incompatible"
        snapshot.lifecycleReason = "startup_catalog_incompatible"

        XCTAssertEqual(
            AgentSnapshotPresenter.lifecycleLine(snapshot),
            "Provider software update required · startup catalog incompatible · Install latest provider software, then retry"
        )

        snapshot.lifecycleState = "watchdog_recovery"
        snapshot.lifecycleReason = "watchdog_rollback_post_start_rejoin_timeout"
        XCTAssertEqual(
            AgentSnapshotPresenter.lifecycleLine(snapshot),
            "Provider recovery · provider recovery rollback post start rejoin timeout · No action required while this completes"
        )
    }

    // #1705: a plain catalog_incompatible close is a catalog document
    // rollover; Malibu must not send the operator to a software update.
    func testPlainCatalogIncompatibleSaysCatalogRefreshNotSoftwareUpdate() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .error
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationID = "observation-a"
        snapshot.statusObservedAt = Date()
        snapshot.statusObservationValidForMS = 5_000
        snapshot.statusObservationFresh = true
        snapshot.lifecycleState = "catalog_incompatible"
        snapshot.lifecycleReason = "catalog_incompatible"

        XCTAssertEqual(
            AgentSnapshotPresenter.lifecycleLine(snapshot),
            "Catalog refresh needed · catalog incompatible · Malibu refreshes the catalog automatically; if this persists, restart the provider"
        )
        let status = AgentSnapshotPresenter.publicStatus(snapshot)
        XCTAssertEqual(status.title, "Catalog refresh needed")
        XCTAssertEqual(status.safeNextAction, "If this persists, restart the provider.")
        XCTAssertNotEqual(status.executableAction, .updateProviderSoftware)

        snapshot.lifecycleReason = "binary_version_unsupported"
        XCTAssertEqual(
            AgentSnapshotPresenter.lifecycleLine(snapshot),
            "Provider software update required · binary version unsupported · Install latest provider software, then retry"
        )
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(snapshot).safeNextAction, "Install latest provider software.")
    }

    func testSignificantLifecycleReasonAndAdvertisedCapacityAreOperatorReadable() {
        var snapshot = AgentSnapshot.empty
        snapshot.networkState = "buyer_serving"
        snapshot.advertisedMaxConcurrency = 8
        let event = ProviderLifecycleEventSnapshot(
            sequence: 9,
            transitionID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            transitionAt: Date(timeIntervalSince1970: 1_700_000_000),
            state: "watchdog_recovery",
            reason: "watchdog_rollback_post_start_rejoin_timeout",
            writer: "watchdog",
            compatibilitySetID: "set-1",
            operationID: "watchdog-recovery:update-1"
        )

        XCTAssertEqual(
            AgentSnapshotPresenter.advertisedCapacityLine(snapshot),
            "8 buyer slots · available to customers"
        )
        XCTAssertTrue(
            AgentSnapshotPresenter.lifecycleEventDisplay(event).hasPrefix("Provider recovery · "),
            "a reason code is never rendered as prose"
        )
    }

    func testLaunchdRestartCopyIsOperatorReadable() {
        let event = ProviderLifecycleEventSnapshot(
            sequence: 1,
            transitionID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            transitionAt: Date(timeIntervalSince1970: 1_700_000_000),
            state: "starting_provider",
            reason: "launchd_service_started",
            writer: "serve",
            compatibilitySetID: nil,
            operationID: nil
        )
        XCTAssertTrue(AgentSnapshotPresenter.lifecycleEventDisplay(event).hasPrefix(
            "Provider service started · "
        ))
    }

    func testObservationLeaseShorterThanPollCadenceKeepsBuyerServingStable() {
        // CLI valid_for_ms is 5s; Malibu polls ~15s. Public status must remain
        // Serving across that gap while the same healthy observation is retained.
        let ages: [TimeInterval] = [0, 4.9, 6, 14.9, 19.9]
        let origin = Date(timeIntervalSince1970: 1_800_000_000)
        for age in ages {
            let observedAt = origin
            let now = origin.addingTimeInterval(age)
            let snapshot = buyerServingObservationSnapshot(observedAt: observedAt)
            XCTAssertTrue(
                snapshot.isLocalStatusObservationCurrent(at: now),
                "observation should remain current at age \(age)s"
            )
            XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot, at: now))
            XCTAssertEqual(AgentSnapshotPresenter.short(snapshot, at: now), "Serving")
        }
    }

    func testTenHealthyPollCyclesRemainServingAcrossUnrelatedMetricsPhases() {
        // Simulate Malibu's 15s refresh cadence with a 5s CLI lease for ≥10 cycles.
        // Between polls, only wall-clock advances (unrelated metrics/UI ticks).
        let origin = Date(timeIntervalSince1970: 1_800_000_000)
        for cycle in 0..<10 {
            let observedAt = origin.addingTimeInterval(Double(cycle) * LocalStatusObservationPolicy.pollIntervalSeconds)
            let snapshot = buyerServingObservationSnapshot(observedAt: observedAt)
            let justAfterPoll = observedAt.addingTimeInterval(0.5)
            let beforeNextPoll = observedAt.addingTimeInterval(
                LocalStatusObservationPolicy.pollIntervalSeconds - 0.1
            )
            XCTAssertEqual(
                AgentSnapshotPresenter.short(snapshot, at: justAfterPoll),
                "Serving",
                "cycle \(cycle) just after poll"
            )
            XCTAssertEqual(
                AgentSnapshotPresenter.short(snapshot, at: beforeNextPoll),
                "Serving",
                "cycle \(cycle) before next poll"
            )
            XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot, at: beforeNextPoll))
        }

        // Without a refresh after the final observation, retention expiry demotes.
        let lastObserved = origin.addingTimeInterval(9 * LocalStatusObservationPolicy.pollIntervalSeconds)
        let expired = lastObserved.addingTimeInterval(
            LocalStatusObservationPolicy.displayRetentionSeconds + 0.1
        )
        let stale = buyerServingObservationSnapshot(observedAt: lastObserved)
        XCTAssertEqual(AgentSnapshotPresenter.short(stale, at: expired), "Connected")
    }

    func testObservationRetentionExpiryEventuallyDemotesPublicServing() {
        let snapshot = buyerServingObservationSnapshot(
            observedAt: Date().addingTimeInterval(
                -(LocalStatusObservationPolicy.displayRetentionSeconds + 1)
            )
        )

        XCTAssertFalse(snapshot.isLocalStatusObservationCurrent())
        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(AgentSnapshotPresenter.short(snapshot), "Connected")
        XCTAssertEqual(
            AgentSnapshotPresenter.statusContractLine(snapshot),
            "Compatible · checking again"
        )
    }

    func testHardObservationInvalidationDemotesImmediately() {
        var snapshot = buyerServingObservationSnapshot(observedAt: Date())
        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))

        snapshot.invalidateLocalStatusObservation()

        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(snapshot.networkState, "buyer_serving_unknown")
        XCTAssertEqual(AgentSnapshotPresenter.short(snapshot), "Connected")
    }

    func testAuthoritativeNotBuyerServingDemotesEvenWithinRetention() {
        var snapshot = buyerServingObservationSnapshot(
            observedAt: Date().addingTimeInterval(-6)
        )
        snapshot.networkState = "not_buyer_serving"

        XCTAssertTrue(snapshot.isLocalStatusObservationCurrent())
        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(
            AgentSnapshotPresenter.publicStatus(snapshot).title,
            "Customer availability is temporarily interrupted"
        )
    }

    func testDisplayRetentionStrictlyExceedsSharedPollInterval() {
        XCTAssertEqual(LocalStatusObservationPolicy.pollIntervalSeconds, 15)
        XCTAssertGreaterThan(
            LocalStatusObservationPolicy.displayRetentionSeconds,
            LocalStatusObservationPolicy.pollIntervalSeconds
        )
        XCTAssertEqual(
            LocalStatusObservationPolicy.pollIntervalNanoseconds,
            UInt64(LocalStatusObservationPolicy.pollIntervalSeconds * 1_000_000_000)
        )
    }

    func testLocalPollMissHoldDoesNotInvalidateWhileLaunchdPidAliveInsideRetention() {
        let origin = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(
            LocalStatusObservationPolicy.shouldInvalidateAfterLocalPollMiss(
                missStartedAt: nil,
                now: origin,
                launchdPID: 4242
            )
        )
        XCTAssertFalse(
            LocalStatusObservationPolicy.shouldInvalidateAfterLocalPollMiss(
                missStartedAt: origin,
                now: origin.addingTimeInterval(LocalStatusObservationPolicy.displayRetentionSeconds - 0.1),
                launchdPID: 4242
            )
        )
        XCTAssertTrue(
            LocalStatusObservationPolicy.shouldInvalidateAfterLocalPollMiss(
                missStartedAt: origin,
                now: origin.addingTimeInterval(LocalStatusObservationPolicy.displayRetentionSeconds),
                launchdPID: 4242
            )
        )
        XCTAssertTrue(
            LocalStatusObservationPolicy.shouldInvalidateAfterLocalPollMiss(
                missStartedAt: nil,
                now: origin,
                launchdPID: nil
            )
        )
    }

    func testIdentityMismatchInvalidatesImmediatelyWhilePollMissMayHold() {
        let origin = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(
            LocalStatusObservationPolicy.shouldInvalidateAfterLocalStatusRefreshFailure(
                fetchedStatus: true,
                identityMatched: false,
                missStartedAt: nil,
                now: origin,
                launchdPID: 4242
            )
        )
        XCTAssertFalse(
            LocalStatusObservationPolicy.shouldInvalidateAfterLocalStatusRefreshFailure(
                fetchedStatus: false,
                identityMatched: false,
                missStartedAt: nil,
                now: origin,
                launchdPID: 4242
            )
        )
        XCTAssertFalse(
            LocalStatusObservationPolicy.shouldInvalidateAfterLocalStatusRefreshFailure(
                fetchedStatus: false,
                identityMatched: false,
                missStartedAt: origin,
                now: origin.addingTimeInterval(LocalStatusObservationPolicy.displayRetentionSeconds - 0.1),
                launchdPID: 4242
            )
        )
        XCTAssertTrue(
            LocalStatusObservationPolicy.shouldInvalidateAfterLocalStatusRefreshFailure(
                fetchedStatus: false,
                identityMatched: false,
                missStartedAt: origin,
                now: origin.addingTimeInterval(LocalStatusObservationPolicy.displayRetentionSeconds),
                launchdPID: 4242
            )
        )
    }

    func testStaleServeUnresponsiveDoesNotOverrideReadyPublicStatus() {
        var snapshot = buyerServingObservationSnapshot(observedAt: Date().addingTimeInterval(-6))
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .serveUnresponsive,
                source: .status,
                userMessage: "Provider local status is unavailable or stale.",
                evidence: "observation.id=observation-a",
                observedAt: Date()
            )
        ]

        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Provider is ready")
        XCTAssertEqual(AgentSnapshotPresenter.consolidatedStatus(snapshot).phase, .live)
        XCTAssertNotEqual(
            AgentSnapshotPresenter.consolidatedStatus(snapshot).label,
            "Provider status is unavailable"
        )
    }

    func testStatusServeUnresponsiveWithoutObservationIDDoesNotHoldLive() {
        var snapshot = buyerServingObservationSnapshot(observedAt: Date().addingTimeInterval(-6))
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .serveUnresponsive,
                source: .status,
                userMessage: "Provider local status is unavailable or stale.",
                evidence: nil,
                observedAt: Date()
            )
        ]

        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(
            AgentSnapshotPresenter.publicStatus(snapshot).title,
            "Provider status is unavailable"
        )
        XCTAssertEqual(AgentSnapshotPresenter.consolidatedStatus(snapshot).phase, .needsAttention)
    }

    func testHeldStaleServeUnresponsiveDoesNotHideLowerRankedDiagnostic() {
        var snapshot = buyerServingObservationSnapshot(observedAt: Date().addingTimeInterval(-6))
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .serveUnresponsive,
                source: .status,
                userMessage: "Provider local status is unavailable or stale.",
                evidence: "observation.id=observation-a",
                observedAt: Date()
            ),
            ProviderDiagnosticFinding(
                signatureID: .autoupdateDisabled,
                source: .status,
                userMessage: "Provider automatic updates are disabled.",
                evidence: nil,
                observedAt: Date()
            ),
        ]

        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertEqual(
            AgentSnapshotPresenter.publicStatus(snapshot).title,
            "Provider automatic updates are disabled"
        )
        XCTAssertEqual(AgentSnapshotPresenter.consolidatedStatus(snapshot).phase, .needsAttention)
        XCTAssertEqual(
            AgentSnapshotPresenter.consolidatedStatus(snapshot).label,
            "Provider automatic updates are disabled"
        )
    }

    func testDoctorServeDeadStillDrivesPublicStatusDuringDisplayRetention() {
        var snapshot = buyerServingObservationSnapshot(observedAt: Date().addingTimeInterval(-6))
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .serveUnresponsive,
                source: .status,
                userMessage: "Provider local status is unavailable or stale.",
                evidence: "observation.id=observation-a",
                observedAt: Date()
            ),
            ProviderDiagnosticFinding(
                signatureID: .serveUnresponsive,
                source: .doctorReport,
                userMessage: "doctor report found serve dead",
                evidence: "serve_dead=true",
                observedAt: Date()
            ),
        ]

        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertFalse(snapshot.hasFreshContractValidatedStatusObservation())
        XCTAssertEqual(
            AgentSnapshotPresenter.publicStatus(snapshot).title,
            "Provider status is unavailable"
        )
        XCTAssertEqual(AgentSnapshotPresenter.consolidatedStatus(snapshot).phase, .needsAttention)
        XCTAssertEqual(
            AgentSnapshotPresenter.consolidatedStatus(snapshot).label,
            "Provider status is unavailable"
        )
        XCTAssertNotEqual(AgentSnapshotPresenter.short(snapshot), "Serving")
    }

    @MainActor
    func testObservationExpiryWithoutHoldDemotesServingToConnected() {
        PublicStatusTransitionDiagnostics.resetForTests()
        let fresh = buyerServingObservationSnapshot(observedAt: Date())
        XCTAssertFalse(PublicStatusTransitionDiagnostics.notePresentedSnapshot(fresh))
        XCTAssertEqual(AgentSnapshotPresenter.short(fresh), "Serving")

        let expired = buyerServingObservationSnapshot(
            observedAt: Date().addingTimeInterval(
                -(LocalStatusObservationPolicy.displayRetentionSeconds + 1)
            )
        )
        XCTAssertEqual(AgentSnapshotPresenter.short(expired), "Connected")
        XCTAssertTrue(PublicStatusTransitionDiagnostics.notePresentedSnapshot(expired))
        XCTAssertFalse(PublicStatusTransitionDiagnostics.notePresentedSnapshot(expired))
    }

    func testObservationExpiryWithLastServingHoldKeepsServing() {
        var expired = buyerServingObservationSnapshot(
            observedAt: Date().addingTimeInterval(
                -(LocalStatusObservationPolicy.displayRetentionSeconds + 1)
            )
        )
        expired.lastBuyerServingAt = Date().addingTimeInterval(-30)
        XCTAssertEqual(AgentSnapshotPresenter.short(expired), "Serving")
        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(expired).title, "Provider is ready")
    }

    func testHardFailuresDemoteEvenWhenObservationWouldStillBeWithinRetention() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var snapshot = buyerServingObservationSnapshot(observedAt: now.addingTimeInterval(-1))
        XCTAssertTrue(AgentSnapshotPresenter.isNetworkReady(snapshot, at: now))

        // Failed refresh / provider exit / service-identity mismatch all call
        // invalidateLocalStatusObservation() before reconcile (MalibuAgent).
        snapshot.invalidateLocalStatusObservation()
        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot, at: now))
        XCTAssertEqual(AgentSnapshotPresenter.short(snapshot, at: now), "Connected")

        snapshot = buyerServingObservationSnapshot(observedAt: now.addingTimeInterval(-1))
        snapshot.networkState = "not_buyer_serving"
        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot, at: now))
        XCTAssertEqual(
            AgentSnapshotPresenter.publicStatus(snapshot).title,
            "Customer availability is temporarily interrupted"
        )

        // Coordinator disconnect while still within retention: authoritative
        // network state leaves buyer_serving.
        snapshot = buyerServingObservationSnapshot(observedAt: now.addingTimeInterval(-1))
        snapshot.coordinatorConnected = false
        snapshot.networkState = "live_verified"
        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot, at: now))
        XCTAssertEqual(AgentSnapshotPresenter.short(snapshot, at: now), "Connected")

        // Service-instance change arrives as a fresh observation with a new ID;
        // same buyer_serving verdict stays Serving (identity mismatch would have
        // invalidated instead of applying the new observation).
        snapshot = buyerServingObservationSnapshot(observedAt: now)
        snapshot.serviceInstanceID = "instance-b"
        XCTAssertEqual(AgentSnapshotPresenter.short(snapshot, at: now.addingTimeInterval(1)), "Serving")
    }

    func testObservationExpiryBetweenPollsSuppressesServingRepairAndLifecycle() {
        // Past the display retention floor (poll interval + margin), observation
        // expiry still fail-closes repair/lifecycle surfaces.
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationID = "observation-a"
        snapshot.statusObservedAt = Date().addingTimeInterval(
            -(LocalStatusObservationPolicy.displayRetentionSeconds + 1)
        )
        snapshot.statusObservationValidForMS = 5_000
        snapshot.statusObservationFresh = true
        snapshot.networkState = "buyer_serving"
        snapshot.serviceInstanceID = "instance-a"
        snapshot.lifecycleState = "ready"
        snapshot.credentialState = "missing"
        snapshot.credentialRecoveryAction = "repair_from_protected_source"

        XCTAssertFalse(AgentSnapshotPresenter.isNetworkReady(snapshot))
        XCTAssertFalse(AgentSnapshotPresenter.canRepairCredential(snapshot))
        XCTAssertNil(AgentSnapshotPresenter.serviceInstanceLine(snapshot))
        XCTAssertNil(AgentSnapshotPresenter.lifecycleLine(snapshot))
        XCTAssertEqual(AgentSnapshotPresenter.statusContractLine(snapshot), "Compatible · checking again")
    }

    func testCredentialDiagnosticRejectsFutureTimestamp() {
        var snapshot = AgentSnapshot.empty
        snapshot.credentialState = "ready"
        snapshot.credentialStatusFromDiagnostic = true
        snapshot.credentialStatusObservedAt = Date(timeIntervalSince1970: 120)

        XCTAssertFalse(snapshot.isCredentialStatusCurrent(at: Date(timeIntervalSince1970: 100)))
    }

    func testFailedRefreshClearsEveryObservationBoundField() {
        var snapshot = AgentSnapshot.empty
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationFresh = true
        snapshot.serviceInstanceID = "instance-a"
        snapshot.lifecycleState = "ready"
        snapshot.credentialState = "missing"
        snapshot.credentialRecoveryAction = "repair_from_protected_source"
        snapshot.coordinatorConnected = true
        snapshot.networkState = "buyer_serving"
        snapshot.catalogState = "live_verified"
        snapshot.compatibilitySetID = "set-a"
        snapshot.compatibilitySetSHA256 = String(repeating: "a", count: 64)
        snapshot.lifecycleLeaseState = "active"

        snapshot.invalidateLocalStatusObservation()

        XCTAssertEqual(snapshot.statusObservationFresh, false)
        XCTAssertNil(snapshot.serviceInstanceID)
        XCTAssertNil(snapshot.lifecycleState)
        XCTAssertNil(snapshot.credentialState)
        XCTAssertNil(snapshot.credentialRecoveryAction)
        XCTAssertNil(snapshot.coordinatorConnected)
        XCTAssertEqual(snapshot.networkState, "buyer_serving_unknown")
        XCTAssertNil(snapshot.catalogState)
        XCTAssertNil(snapshot.compatibilitySetID)
        XCTAssertNil(snapshot.compatibilitySetSHA256)
        XCTAssertNil(snapshot.lifecycleLeaseState)
        XCTAssertNil(snapshot.admissionIdentityPreviousValidUntil)
    }

    func testUnclaimedBadgeThresholdsResurfaceAfterDismissal() {
        var s = AgentSnapshot.empty
        s.walletBound = false
        s.unpaidLedgerBacklogUSDC = 9
        s.unpaidLedgerBacklogMALIBU = 0
        s.updateRewardInputs(providerEarningsFresh: true, malibuProjectionFresh: true)
        XCTAssertEqual(AgentSnapshotPresenter.unclaimedBadge(s, dismissedThreshold: nil), "$1+")
        XCTAssertNil(AgentSnapshotPresenter.unclaimedBadge(s, dismissedThreshold: 10))

        s.unpaidLedgerBacklogUSDC = 10
        XCTAssertEqual(AgentSnapshotPresenter.unclaimedBadge(s, dismissedThreshold: 1), "$10+")
        XCTAssertNil(AgentSnapshotPresenter.unclaimedBadge(s, dismissedThreshold: 10))

        s.unpaidLedgerBacklogUSDC = 100
        XCTAssertEqual(AgentSnapshotPresenter.unclaimedBadge(s, dismissedThreshold: 10), "$100+")
    }

    func testProviderEarningsDecodesSpec026ExtendedFields() throws {
        let data = Data("""
        {
          "wallet_bound": false,
          "trust_tier": "Trusted",
          "unpaid_ledger_backlog_usdc": 12.5,
          "unpaid_ledger_backlog_malibu": 7.25,
          "malibu_withdrawable": 3.5,
          "malibu_held": 0.5,
          "malibu_hold_reasons": ["per_wallet_daily_cap"],
          "malibu_daily_cap": 25,
          "malibu_wallet_daily_cap": 100,
          "malibu_reward_eligibility": {
            "schema_version": "malibu_reward_eligibility.v1",
            "earning_state": "capped",
            "withdrawal_state": "capped",
            "primary_reason": "held_wallet_daily_cap",
            "reasons": ["held_wallet_daily_cap"]
          }
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(ProviderEarnings.self, from: data)
        XCTAssertFalse(decoded.walletBound)
        XCTAssertEqual(decoded.trustTier, .trusted)
        XCTAssertEqual(decoded.unpaidLedgerBacklogUSDC, 12.5)
        XCTAssertEqual(decoded.unpaidLedgerBacklogMALIBU, 7.25)
        XCTAssertEqual(decoded.malibuWithdrawable, 3.5)
        XCTAssertEqual(decoded.malibuHeld, 0.5)
        XCTAssertEqual(decoded.malibuHoldReasons, ["per_wallet_daily_cap"])
        XCTAssertEqual(decoded.malibuDailyCap, 25)
        XCTAssertEqual(decoded.malibuWalletDailyCap, 100)
        XCTAssertEqual(decoded.malibuRewardEligibility?.primaryReason, "held_wallet_daily_cap")
        XCTAssertFalse(decoded.malibuProjectionFresh)
        XCTAssertFalse(decoded.earningsProjectionFresh)
    }

    func testProviderEarningsAcceptsProviderDailyCapRewardReason() throws {
        let data = Data("""
        {
          "wallet_bound": true,
          "trust_tier": "trusted",
          "unpaid_ledger_backlog_usdc": 0,
          "unpaid_ledger_backlog_malibu": 4,
          "malibu_withdrawable": 0,
          "malibu_held": 4,
          "malibu_projection_fresh": true,
          "malibu_reward_eligibility": {
            "schema_version": "malibu_reward_eligibility.v1",
            "earning_state": "capped",
            "withdrawal_state": "capped",
            "primary_reason": "held_provider_daily_cap",
            "reasons": ["held_provider_daily_cap"]
          }
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(ProviderEarnings.self, from: data)
        XCTAssertEqual(decoded.malibuRewardEligibility?.earningState, "capped")
        XCTAssertEqual(decoded.malibuRewardEligibility?.withdrawalState, "capped")
        XCTAssertEqual(decoded.malibuRewardEligibility?.primaryReason, "held_provider_daily_cap")
        XCTAssertEqual(decoded.malibuRewardEligibility?.reasons, ["held_provider_daily_cap"])
    }

    func testMalibuAvailabilityAndHoldCopyExplainWithdrawalState() {
        var snapshot = AgentSnapshot.empty
        snapshot.updateRewardInputs(
            trustTier: .provisional,
            providerEarningsFresh: true,
            malibuProjectionFresh: true,
            malibuWithdrawable: 0,
            malibuHeld: 12.5,
            malibuHoldReasons: ["trust_tier_provisional"],
            malibuRewardEligibility: MalibuRewardEligibility(
                earningState: "held",
                withdrawalState: "held",
                primaryReason: "held_provisional_trust_tier",
                reasons: ["held_provisional_trust_tier"]
            ),
            trustCriteriaMet: 2,
            trustCriteriaRequired: 4
        )

        let heldLine = "Held MALIBU is not released and not withdrawable. MALIBU has no withdrawals yet."
        XCTAssertTrue(AgentSnapshotPresenter.earningsCard(snapshot).malibuLines.contains(heldLine))

        snapshot.updateRewardInputs(
            malibuHoldReasons: ["per_wallet_daily_cap"],
            malibuRewardEligibility: MalibuRewardEligibility(
                earningState: "capped",
                withdrawalState: "capped",
                primaryReason: "held_wallet_daily_cap",
                reasons: ["held_wallet_daily_cap"]
            )
        )
        XCTAssertTrue(AgentSnapshotPresenter.earningsCard(snapshot).malibuLines.contains("Wallet daily limit reached."))

        snapshot.updateRewardInputs(
            malibuHoldReasons: [],
            malibuRewardEligibility: MalibuRewardEligibility(
                earningState: "capped",
                withdrawalState: "capped",
                primaryReason: "held_provider_daily_cap",
                reasons: ["held_provider_daily_cap"]
            )
        )
        XCTAssertTrue(AgentSnapshotPresenter.earningsCard(snapshot).malibuLines.contains("Provider daily limit reached."))

        snapshot.updateRewardInputs(
            trustTier: .provisional,
            malibuRewardEligibility: MalibuRewardEligibility(
                earningState: "held",
                withdrawalState: "held",
                primaryReason: "held_demotion_cooldown",
                reasons: ["held_demotion_cooldown"]
            )
        )
        let cooldownLines = AgentSnapshotPresenter.earningsCard(snapshot).malibuLines
        XCTAssertTrue(cooldownLines.contains(heldLine))
        XCTAssertFalse(cooldownLines.joined().contains("in progress"))
        XCTAssertFalse(cooldownLines.joined().contains("review"))
    }

    func testRewardEligibilityV1OverridesLegacyMalibuPresentation() {
        var snapshot = AgentSnapshot.empty
        snapshot.walletBound = true
        snapshot.malibuAccruedToday = 2
        snapshot.malibuAccruedAllTime = 2
        snapshot.updateRewardInputs(
            trustTier: .trusted,
            providerEarningsFresh: true,
            malibuProjectionFresh: true,
            malibuWithdrawable: 2,
            malibuHeld: 0,
            malibuHoldReasons: [],
            malibuRewardEligibility: MalibuRewardEligibility(
                earningState: "held",
                withdrawalState: "held",
                primaryReason: "held_provisional_trust_tier",
                reasons: ["held_provisional_trust_tier"]
            )
        )

        XCTAssertEqual(AgentSnapshotPresenter.rewardVerdict(snapshot).malibuWithdrawal, .held(.heldProvisionalTrustTier))
        let lines = AgentSnapshotPresenter.earningsCard(snapshot).malibuLines
        XCTAssertEqual(lines, ["MALIBU balance: 2.00 (beta points).", "MALIBU has no withdrawals yet."])
        XCTAssertFalse(lines.joined().contains("eligible for withdrawal"))
    }

    func testTrustedSnapshotRetainsAuthoritativeHistoricalHoldCopy() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "qwen3-8b"
        snapshot.networkState = "buyer_serving"
        snapshot.walletBound = true
        snapshot.malibuAccruedToday = 2
        snapshot.malibuAccruedAllTime = 2
        snapshot.updateRewardInputs(
            trustTier: .trusted,
            providerEarningsFresh: true,
            malibuProjectionFresh: true,
            malibuWithdrawable: 2,
            malibuHeld: 12.5,
            malibuHoldReasons: ["trust_tier_provisional", "demotion_cooldown"],
            malibuRewardEligibility: MalibuRewardEligibility(
                earningState: "held",
                withdrawalState: "held",
                primaryReason: "held_provisional_trust_tier",
                reasons: ["held_provisional_trust_tier"]
            )
        )

        let card = AgentSnapshotPresenter.earningsCard(snapshot)
        XCTAssertTrue(card.malibuLines.contains("Held MALIBU is not released and not withdrawable. MALIBU has no withdrawals yet."))
        XCTAssertEqual(card.trustLine, "Trust: Trusted. Trust affects MALIBU only, not USDC.")
        XCTAssertFalse(card.malibuLines.joined().contains("Trust verification"))
        XCTAssertEqual(AgentSnapshotPresenter.statusPill(snapshot).label, "Serving")
    }

    func testRewardEligibilityUsesFreshMalibuProjectionWithoutFreshUSDCProjection() {
        var snapshot = AgentSnapshot.empty
        snapshot.walletBound = true
        snapshot.malibuAccruedToday = 2
        snapshot.malibuAccruedAllTime = 2
        snapshot.updateRewardInputs(
            trustTier: .trusted,
            providerEarningsFresh: false,
            malibuProjectionFresh: true,
            malibuRewardEligibility: MalibuRewardEligibility(
                earningState: "held",
                withdrawalState: "held",
                primaryReason: "held_provisional_trust_tier",
                reasons: ["held_provisional_trust_tier"]
            )
        )

        XCTAssertEqual(AgentSnapshotPresenter.rewardVerdict(snapshot).malibuWithdrawal, .held(.heldProvisionalTrustTier))
        XCTAssertTrue(AgentSnapshotPresenter.earningsCard(snapshot).malibuLines.contains("MALIBU balance: 2.00 (beta points)."))
    }

    func testProviderEarningsUnknownRewardEligibilityPreservesUnknownReason() throws {
        let data = Data("""
        {
          "wallet_bound": true,
          "trust_tier": "trusted",
          "unpaid_ledger_backlog_usdc": 0,
          "unpaid_ledger_backlog_malibu": 0,
          "malibu_reward_eligibility": {
            "schema_version": "malibu_reward_eligibility.v1",
            "earning_state": "earning",
            "withdrawal_state": "withdrawable",
            "primary_reason": "future_reason",
            "reasons": ["future_reason"]
          }
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(ProviderEarnings.self, from: data)
        XCTAssertEqual(decoded.malibuRewardEligibility?.schemaVersion, "malibu_reward_eligibility.v1")
        XCTAssertEqual(decoded.malibuRewardEligibility?.earningState, "earning")
        XCTAssertEqual(decoded.malibuRewardEligibility?.withdrawalState, "withdrawable")
        XCTAssertEqual(decoded.malibuRewardEligibility?.primaryReason, "future_reason")
        XCTAssertEqual(decoded.malibuRewardEligibility?.reasons, ["future_reason"])
    }

    func testFreshProviderEarningsWithoutRewardEligibilityFailsClosed() throws {
        let data = Data("""
        {
          "wallet_bound": false,
          "trust_tier": "trusted",
          "unpaid_ledger_backlog_usdc": 0,
          "unpaid_ledger_backlog_malibu": 8,
          "malibu_withdrawable": 8,
          "malibu_held": 0,
          "malibu_projection_fresh": true
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(ProviderEarnings.self, from: data)
        XCTAssertTrue(decoded.malibuProjectionFresh)
        XCTAssertEqual(decoded.malibuRewardEligibility?.schemaVersion, "malibu_reward_eligibility.v1")
        XCTAssertEqual(decoded.malibuRewardEligibility?.withdrawalState, "unavailable")

        var snapshot = AgentSnapshot.empty
        snapshot.updateRewardInputs(
            walletBound: decoded.walletBound,
            trustTier: decoded.trustTier,
            providerEarningsFresh: decoded.earningsProjectionFresh,
            malibuProjectionFresh: decoded.malibuProjectionFresh,
            malibuWithdrawable: decoded.malibuWithdrawable,
            malibuHeld: decoded.malibuHeld,
            malibuRewardEligibility: decoded.malibuRewardEligibility
        )

        XCTAssertEqual(
            AgentSnapshotPresenter.earningsCard(snapshot).malibuLines,
            ["MALIBU status can't be reached right now. USDC earnings are unaffected."]
        )
    }

    func testUnavailableRewardEligibilityDoesNotRenderLockedAmount() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.earningsUsdcToday = 0.04
        snapshot.malibuAccruedToday = 8
        snapshot.malibuAccruedAllTime = 8
        snapshot.updateRewardInputs(
            providerEarningsFresh: true,
            malibuProjectionFresh: true,
            malibuRewardEligibility: MalibuRewardEligibility.unavailableForMissingObject()
        )

        let earningsLine = AgentSnapshotPresenter.earningsLine(snapshot)
        let lines = AgentSnapshotPresenter.earningsCard(snapshot).malibuLines
        XCTAssertEqual(earningsLine, "USDC today (UTC): $0.04")
        XCTAssertEqual(lines, ["MALIBU status can't be reached right now. USDC earnings are unaffected."])
        XCTAssertFalse(lines.joined().contains("locked"))
    }

    func testDefaultPresenterStringsDoNotExposeInternalTerms() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .reconnecting
        snapshot.currentModelID = "llama"
        snapshot.networkState = "live_verified"
        snapshot.cliVersion = "1.9.0"
        snapshot.advertisedMaxConcurrency = 2
        snapshot.lifecycleState = "watchdog_recovery"
        snapshot.lifecycleReason = "watchdog_rollback_post_start_rejoin_timeout"
        snapshot.credentialState = "ready"
        snapshot.credentialRestartSafe = true
        snapshot.admissionIdentityState = "ready"
        snapshot.coordinatorIdentityAdmissionMode = "signature"

        let publicStrings = [
            AgentSnapshotPresenter.publicStatus(snapshot).title,
            AgentSnapshotPresenter.publicStatus(snapshot).detail,
            AgentSnapshotPresenter.publicStatus(snapshot).safeNextAction,
            AgentSnapshotPresenter.dashboardHeadline(snapshot),
            AgentSnapshotPresenter.dashboardSubtitle(snapshot),
            AgentSnapshotPresenter.stateLine(snapshot),
            AgentSnapshotPresenter.credentialLine(snapshot),
            AgentSnapshotPresenter.admissionIdentityLine(snapshot),
            AgentSnapshotPresenter.lifecycleLine(snapshot),
            AgentSnapshotPresenter.compatibilitySetLine(snapshot),
            AgentSnapshotPresenter.advertisedCapacityLine(snapshot),
            AgentSnapshotPresenter.cliVersionLine(snapshot),
            AgentSnapshotPresenter.cliVersionMenuLine(snapshot),
        ].compactMap { $0 }.joined(separator: "\n").lowercased()

        for term in prohibitedPublicTerms {
            XCTAssertFalse(publicStrings.contains(term), "\(term) leaked in:\n\(publicStrings)")
        }
    }

    func testProviderSoftwareRepairRequiresFreshProtectedSourceCapability() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.networkState = "catalog_update_required"
        snapshot.cliVersion = "1.8.93"
        snapshot.coordinatorRecommendedVersion = "1.8.101"
        snapshot.providerSoftwareRepairRecommended = true

        let status = AgentSnapshotPresenter.publicStatus(snapshot)

        XCTAssertEqual(status.title, "This Mac is not currently eligible")
        XCTAssertEqual(status.safeNextAction, "Install latest provider software.")
        XCTAssertEqual(status.executableAction, .updateProviderSoftware)
        XCTAssertFalse(AgentSnapshotPresenter.canRepairProviderSoftware(snapshot))
    }

    func testProviderSoftwareRepairCapabilityTakesSoftwareUpdateAction() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.networkState = "catalog_update_required"
        snapshot.cliVersion = "1.8.93"
        snapshot.coordinatorRecommendedVersion = "1.8.101"
        snapshot.providerSoftwareRepairRecommended = true
        enableProtectedProviderSoftwareRepair(&snapshot)

        let status = AgentSnapshotPresenter.publicStatus(snapshot)

        XCTAssertEqual(status.title, "Provider software repair available")
        XCTAssertEqual(status.detail, "A permission on your home folder blocked automatic update recovery.")
        XCTAssertEqual(
            status.safeNextAction,
            "Repair provider software. Malibu will reinstall the bundled provider software and watchdog. Your provider identity and downloaded models will be kept."
        )
        XCTAssertEqual(status.executableAction, .repairProviderSoftware)
        XCTAssertTrue(AgentSnapshotPresenter.canRepairProviderSoftware(snapshot))
    }

    func testProviderSoftwareRepairRecommendedTakesReadyStateAction() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.networkState = "buyer_serving"
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationFresh = true
        snapshot.statusObservationID = "obs-ready-repair"
        snapshot.statusObservedAt = Date()
        snapshot.statusObservationValidForMS = 5_000
        snapshot.providerSoftwareRepairRecommended = true
        enableProtectedProviderSoftwareRepair(&snapshot)

        let status = AgentSnapshotPresenter.publicStatus(snapshot)

        XCTAssertEqual(status.title, "Provider is ready")
        XCTAssertEqual(status.executableAction, .repairProviderSoftware)
        XCTAssertTrue(AgentSnapshotPresenter.canRepairProviderSoftware(snapshot))
    }

    func testProviderSoftwareRepairRecommendedTakesPausedStateAction() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .paused
        snapshot.providerSoftwareRepairRecommended = true
        enableProtectedProviderSoftwareRepair(&snapshot)

        let status = AgentSnapshotPresenter.publicStatus(snapshot)

        XCTAssertEqual(status.title, "Provider is paused")
        XCTAssertEqual(status.executableAction, .repairProviderSoftware)
    }

    func testProviderSoftwareRepairCapabilityDoesNotSurviveStatusInvalidation() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.networkState = "buyer_serving"
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationFresh = true
        snapshot.statusObservedAt = Date()
        snapshot.statusObservationValidForMS = 5_000
        snapshot.providerSoftwareRepairRecommended = true
        enableProtectedProviderSoftwareRepair(&snapshot)

        snapshot.invalidateLocalStatusObservation()
        let status = AgentSnapshotPresenter.publicStatus(snapshot)

        XCTAssertNotEqual(status.executableAction, .repairProviderSoftware)
        XCTAssertFalse(AgentSnapshotPresenter.canRepairProviderSoftware(snapshot))
    }

    func testProviderSoftwareUpdateInProgressSurvivesStatusInvalidation() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.networkState = "buyer_serving"
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationFresh = true
        snapshot.statusObservedAt = Date()
        snapshot.statusObservationValidForMS = 5_000
        snapshot.cliUpdateInProgress = true

        snapshot.invalidateLocalStatusObservation()

        XCTAssertTrue(snapshot.cliUpdateInProgress)
        XCTAssertEqual(
            AgentSnapshotPresenter.cliUpdateStatusLine(snapshot),
            "Installing latest provider software…"
        )
    }

    func testProviderSoftwareRepairInProgressKeepsRepairStatus() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.networkState = "catalog_update_required"
        snapshot.cliVersion = "1.8.93"
        snapshot.coordinatorRecommendedVersion = "1.8.101"
        snapshot.providerSoftwareRepairRecommended = true
        enableProtectedProviderSoftwareRepair(&snapshot)
        snapshot.providerSoftwareRepairInProgress = true

        let status = AgentSnapshotPresenter.publicStatus(snapshot)

        XCTAssertEqual(status.title, "Repairing provider software")
        XCTAssertEqual(
            status.detail,
            "Malibu is reinstalling the bundled provider software and watchdog. Keep Malibu open. Your identity, models, and payout stay on this Mac."
        )
        XCTAssertEqual(status.safeNextAction, "Keep Malibu open. You do not need a new invite.")
        XCTAssertNil(status.executableAction)
    }

    func testProviderSoftwareRepairInProgressKeepsReadyWhenStillServing() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.networkState = "buyer_serving"
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationFresh = true
        snapshot.statusObservationID = "obs-repair-live"
        snapshot.statusObservedAt = Date()
        snapshot.statusObservationValidForMS = 5_000
        snapshot.providerSoftwareRepairRecommended = true
        enableProtectedProviderSoftwareRepair(&snapshot)
        snapshot.providerSoftwareRepairInProgress = true

        let status = AgentSnapshotPresenter.publicStatus(snapshot)

        XCTAssertEqual(status.title, "Provider is ready")
        XCTAssertTrue(status.detail?.contains("approved and available") == true)
        XCTAssertTrue(status.detail?.contains("software update") == true)
        XCTAssertEqual(status.safeNextAction, "Keep Malibu open. You do not need a new invite.")
        XCTAssertNil(status.executableAction)
    }

    func testProviderSoftwareRepairStatusLine() {
        var snapshot = AgentSnapshot.empty
        snapshot.providerSoftwareRepairInProgress = true

        XCTAssertEqual(
            AgentSnapshotPresenter.cliUpdateStatusLine(snapshot),
            "Repairing provider software…"
        )
    }

    func testDefaultDashboardAndOnboardingStringsDoNotExposeInternalTerms() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .error
        snapshot.credentialState = "incompatible"
        snapshot.cliUpdateLastError = CLIUpdateRunner.Error.cliNotFound.localizedDescription

        let publicStrings = (
            DashboardCopy.defaultPublicStrings(snapshot) + [
                OnboardingCopy.intro,
                OnboardingCopy.introDetail,
                OnboardingCopy.idleDetail,
                OnboardingCopy.installingFallback,
                OnboardingCopy.importingProviderAccess,
                OnboardingCopy.referralCaption,
                OnboardingCopy.referralChecking,
                OnboardingCopy.referralUnavailable,
                DashboardCopy.resetProviderTitle,
                DashboardCopy.exportDiagnosticsTitle,
                DashboardCopy.recoveryHelpTitle,
                DashboardCopy.resetProviderConfirmTitle,
                DashboardCopy.resetProviderConfirmDetail,
                "Ready for customer work · network is quiet",
                "Ready · work is queued on this Mac",
                "Ready · work ran; paid credits appear when a job settles",
                "Ready for customer work · network is quiet",
                AgentSnapshotPresenter.credentialLine(snapshot),
                AgentSnapshotPresenter.cliUpdateStatusLine(snapshot),
            ].compactMap { $0 }
        ).joined(separator: "\n").lowercased()

        for term in prohibitedPublicTerms {
            XCTAssertFalse(publicStrings.contains(term), "\(term) leaked in:\n\(publicStrings)")
        }
    }

    func testUnknownLifecycleIdentifiersDoNotAppearInDefaultStatusCopy() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .starting
        snapshot.lifecycleState = "coordinator_admission_waiting"
        snapshot.lifecycleReason = "compatibility_set_stale"

        let publicStrings = [
            AgentSnapshotPresenter.stateLine(snapshot),
            AgentSnapshotPresenter.lifecycleLine(snapshot),
        ].compactMap { $0 }.joined(separator: "\n").lowercased()

        XCTAssertFalse(publicStrings.contains("coordinator_admission_waiting"), publicStrings)
        XCTAssertFalse(publicStrings.contains("compatibility_set_stale"), publicStrings)
        XCTAssertFalse(publicStrings.contains("coordinator"), publicStrings)
        XCTAssertFalse(publicStrings.contains("compatibility"), publicStrings)
        XCTAssertTrue(publicStrings.contains("provider status update"), publicStrings)
    }

    func testDashboardShowsNoRawLogLines() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "llama"

        let copy = (DashboardCopy.defaultPublicStrings(snapshot) + DiagnosticsPresentation.screenStrings(snapshot, appVersion: "1.0"))
            .joined(separator: "\n")
            .lowercased()
        XCTAssertFalse(copy.contains("watchdog"), copy)
        XCTAssertFalse(copy.contains("coordinator"), copy)
        XCTAssertFalse(copy.contains("idle_prewarm"), copy)
    }

    func testRawInternalErrorFallsBackToAdvancedDiagnosticsGuidance() {
        let raw = "coordinator join requires model_artifact_sha256 in /tmp/macprovider.err.log"

        XCTAssertEqual(
            AgentSnapshotPresenter.publicErrorDetail(raw),
            "Details are available in Diagnostics."
        )
        XCTAssertEqual(
            LogTailBuffer.redacted(raw),
            "coordinator join requires model_artifact_sha256 in [path]"
        )
    }

    func testStaleLaunchAgentRecoveryMessageRemainsUserVisible() {
        let message =
            "Provider setup is blocked by a previous installation. "
            + "Click Launch Provider to repair the background service. "
            + "Your provider identity and model files will be kept."

        XCTAssertEqual(AgentSnapshotPresenter.publicErrorDetail(message), message)
    }

    func testRepairFailureMessagesRemainUserVisible() {
        let missing =
            "Provider software could not be verified for repair. Your provider identity was not changed."
        let absent =
            "Provider software for repair was not found in Malibu. Your provider identity was not changed."

        XCTAssertEqual(AgentSnapshotPresenter.publicErrorDetail(missing), missing)
        XCTAssertEqual(AgentSnapshotPresenter.publicErrorDetail(absent), absent)

        let failedInstall = CLIInstallRunner.Error.nonZeroExit(5)
        let failedLaunch = CLIInstallRunner.Error.launchFailed("coordinator join /tmp/macprovider.err.log")
        XCTAssertEqual(
            AgentSnapshotPresenter.publicErrorDetail(failedInstall.localizedDescription),
            "Provider software install failed (exit 5). Your provider identity was not changed."
        )
        XCTAssertEqual(
            AgentSnapshotPresenter.publicErrorDetail(failedLaunch.localizedDescription),
            "Provider software could not start the installer. Your provider identity was not changed."
        )
        XCTAssertFalse(failedLaunch.localizedDescription.contains("/tmp"))
    }

    func testOnboardingAdvancedFailureDiagnosticsKeepsRedactedDetails() {
        let details = OnboardingCopy.advancedFailureDiagnostics(
            message: "coordinator join requires model_artifact_sha256 in /tmp/macprovider.err.log",
            installLogLines: ["provider_token: secret-token-value"],
            providerLogLines: ["watchdog recovery started"]
        )

        XCTAssertTrue(details.contains("coordinator join requires model_artifact_sha256 in [path]"))
        XCTAssertFalse(details.contains("/tmp/macprovider.err.log"))
        XCTAssertTrue(details.contains("[redacted]"))
        XCTAssertTrue(details.contains("watchdog recovery started"))
    }

    func testStartupHandoffDiagnosticNamesRecoveryBeforeGenericUnavailableStatus() {
        var snapshot = AgentSnapshot.empty
        snapshot.diagnosticFindings = ProviderDiagnosticFindingAggregator.aggregate(
            snapshot: snapshot,
            providerLogLines: ["provider startup preflight failed: startup handoff expired before adoption"],
            watchdogLogLines: []
        )

        let status = AgentSnapshotPresenter.publicStatus(snapshot)

        XCTAssertEqual(status.title, "Provider update recovery needed")
        XCTAssertTrue(status.safeNextAction?.contains("macprovider-cli recover-update") == true)
        XCTAssertEqual(status.executableAction, .exportDiagnostics)
    }

    func testHistoricalStartupHandoffFailureDoesNotOverrideFreshReadyStatus() {
        var snapshot = buyerServingObservationSnapshot(observedAt: Date())
        snapshot.localStatusContractCompatible = true
        XCTAssertTrue(snapshot.hasCurrentContractValidatedStatusObservation())
        snapshot.diagnosticFindings = ProviderDiagnosticFindingAggregator.aggregate(
            snapshot: snapshot,
            providerLogLines: ["self-update startup reload fence authorization mismatch: startup_handoff"],
            watchdogLogLines: []
        )

        XCTAssertEqual(AgentSnapshotPresenter.publicStatus(snapshot).title, "Provider is ready")
        XCTAssertFalse(AgentSnapshotPresenter.diagnosticFindingLines(snapshot)
            .joined(separator: "\n").contains("macprovider-cli recover-update"))
        XCTAssertFalse(snapshot.diagnosticFindings.contains { $0.signatureID == .startupHandoffRecoveryRequired })
    }

    func testHomeACLDiagnosticFindingShowsRepairPendingWithoutRepairCTA() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.networkState = "buyer_serving"
        snapshot.providerSoftwareRepairRecommended = true
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .autoupdateHomeACLRejected,
                source: .providerLogDiagnostics,
                userMessage: "Provider software repair is pending.",
                evidence: "autoupdate recovery_error=acl_write_rejected:/Users/provider",
                observedAt: Date()
            )
        ]

        let status = AgentSnapshotPresenter.publicStatus(snapshot)

        XCTAssertEqual(status.title, "Provider software repair pending")
        XCTAssertEqual(status.executableAction, .exportDiagnostics)
        XCTAssertFalse(AgentSnapshotPresenter.canRepairProviderSoftware(snapshot))
        XCTAssertFalse(status.safeNextAction?.contains("Repair provider software.") == true)
    }

    func testFreshReadyStatusKeepsPrimaryStateWhenLogFindingSupplementsDiagnostics() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.networkState = "buyer_serving"
        snapshot.localStatusContractCompatible = true
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationID = "ready-observation"
        snapshot.statusObservedAt = Date()
        snapshot.statusObservationValidForMS = 5_000
        snapshot.statusObservationFresh = true
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .staleModelCatalog,
                source: .providerLogDiagnostics,
                userMessage: "Model options changed since this Mac last picked a model.",
                evidence: "model catalog provenance envelope is stale",
                observedAt: Date()
            )
        ]

        let status = AgentSnapshotPresenter.publicStatus(snapshot)
        let diagnosticLines = AgentSnapshotPresenter.diagnosticFindingLines(snapshot)

        XCTAssertEqual(status.title, "Provider is ready")
        XCTAssertNil(status.executableAction)
        XCTAssertTrue(diagnosticLines.joined(separator: "\n").contains("Provider software"))
    }

    func testServeUnresponsiveUnknownCauseIsRenderedHonestly() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .error
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .serveUnresponsive,
                source: .status,
                userMessage: "Provider local status is unavailable or stale.",
                evidence: nil,
                observedAt: Date()
            )
        ]

        let status = AgentSnapshotPresenter.publicStatus(snapshot)
        let diagnosticLines = AgentSnapshotPresenter.diagnosticFindingLines(snapshot)

        XCTAssertEqual(status.title, "Provider status is unavailable")
        XCTAssertEqual(status.detail, "Malibu cannot confirm current provider status. Cause unknown.")
        XCTAssertTrue(diagnosticLines.joined(separator: "\n").contains("Cause unknown"))
        XCTAssertFalse(diagnosticLines.joined(separator: "\n").contains("unknown_cause"))
    }

    func testStaleObservationIDDoesNotFabricateNetworkContext() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .reconnecting
        snapshot.networkState = "coordinator_unavailable"
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .serveUnresponsive,
                source: .status,
                userMessage: "Provider local status is unavailable or stale.",
                evidence: "observation.id=stale-observation",
                observedAt: Date()
            )
        ]

        let status = AgentSnapshotPresenter.publicStatus(snapshot)
        let diagnosticLines = AgentSnapshotPresenter.diagnosticFindingLines(snapshot).joined(separator: "\n")

        XCTAssertEqual(status.title, "Provider status is unavailable")
        XCTAssertEqual(status.detail, "Malibu cannot confirm current provider status. Cause unknown.")
        XCTAssertTrue(diagnosticLines.contains("Cause unknown"))
        XCTAssertFalse(diagnosticLines.contains("Network context:"))
    }

    func testCoordinatorUnavailableIsContextNotRootCause() {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .reconnecting
        snapshot.networkState = "coordinator_unavailable"
        snapshot.diagnosticFindings = [
            ProviderDiagnosticFinding(
                signatureID: .serveUnresponsive,
                source: .status,
                userMessage: "Provider is not confirmed available for customer work.",
                evidence: "network_state=coordinator_unavailable",
                observedAt: Date()
            )
        ]

        let status = AgentSnapshotPresenter.publicStatus(snapshot)
        let diagnosticLines = AgentSnapshotPresenter.diagnosticFindingLines(snapshot)

        XCTAssertEqual(status.title, "Customer availability is interrupted")
        XCTAssertEqual(
            status.detail,
            "Provider local status is current, but customer availability is not confirmed. This is context, not a diagnosed root cause."
        )
        XCTAssertTrue(diagnosticLines.joined(separator: "\n").contains("Network context: network unavailable"))
        XCTAssertFalse(status.detail?.lowercased().contains("coordinator") == true)
    }

    private func buyerServingObservationSnapshot(observedAt: Date) -> AgentSnapshot {
        var snapshot = AgentSnapshot.empty
        snapshot.state = .serving
        snapshot.currentModelID = "qwen3-8b"
        snapshot.localStatusCapabilities = ["status_observation_v1"]
        snapshot.statusObservationID = "observation-a"
        snapshot.statusObservedAt = observedAt
        snapshot.statusObservationValidForMS = 5_000
        snapshot.statusObservationFresh = true
        snapshot.networkState = "buyer_serving"
        snapshot.coordinatorConnected = true
        snapshot.serviceInstanceID = "instance-a"
        return snapshot
    }

    private func enableProtectedProviderSoftwareRepair(_ snapshot: inout AgentSnapshot) {
        snapshot.localStatusContractCompatible = true
        snapshot.localStatusCapabilities = [
            "status_observation_v1",
            ProviderSoftwareRepairCapabilityGate.repairFromProtectedSource,
        ]
        snapshot.statusObservationID = snapshot.statusObservationID ?? "repair-observation"
        snapshot.statusObservedAt = snapshot.statusObservedAt ?? Date()
        snapshot.statusObservationValidForMS = snapshot.statusObservationValidForMS ?? 5_000
        snapshot.statusObservationFresh = true
    }
}
