import Foundation
import XCTest
@testable import Malibu

final class EngineSplitUXTests: XCTestCase {
    func testDecodeStatusParsesSplitEngineRuntime() throws {
        let now = Date()
        let timestamp = ISO8601DateFormatter().string(from: now)
        let data = Data("""
        {
          "provider_id": "provider-split",
          "binary_version": "3.33.0",
          "network_state": "buyer_serving",
          "local_status_contract": {
            "version": 1, "minimum_reader_version": 1,
            "lifecycle_owner": "macprovider_cli",
            "capabilities": ["service_instance_v1", "status_observation_v1", "buyer_serving_authority_v1", "model_status_v1", "split_engine_v1"]
          },
          "observation": {"id": "obs-1", "observed_at": "\(timestamp)", "valid_for_ms": 5000},
          "service_instance": {
            "instance_id": "cli-1", "pid": 4201, "boot_session": "boot-a",
            "started_at": "\(timestamp)", "role": "serve"
          },
          "engine_runtime": {
            "instance_id": "eng-99",
            "pid": 3100,
            "binary_version": "3.33.0",
            "started_at": "\(timestamp)",
            "uptime_s": 1200,
            "state": "warm",
            "model_id": "mlx-community/Qwen3-8B-4bit",
            "model_loaded": true,
            "kv_cache_warm": true,
            "kv_cache_entries": 4,
            "kv_ram_bytes": 1048576,
            "external_requests_in_flight": 1,
            "external_slots_occupied": 1,
            "engine_port": 18080,
            "slots_total": 2,
            "slots_free": 1
          },
          "model_id": "mlx-community/Qwen3-8B-4bit",
          "model_loaded": true
        }
        """.utf8)

        let decoded = try XCTUnwrap(
            InstalledProviderMonitor.decodeStatus(data, now: now, currentBootSession: "boot-a")
        )
        XCTAssertTrue(decoded.supportsSplitEngine)
        XCTAssertEqual(decoded.engineRuntime?.instanceID, "eng-99")
        XCTAssertEqual(decoded.engineRuntime?.pid, 3100)
        XCTAssertEqual(decoded.engineRuntime?.state, "warm")
        XCTAssertEqual(decoded.engineRuntime?.modelLoaded, true)
        XCTAssertEqual(decoded.engineRuntime?.kvCacheWarm, true)
        XCTAssertEqual(decoded.engineRuntime?.kvCacheEntries, 4)
        XCTAssertEqual(decoded.engineRuntime?.externalSlotsOccupied, 1)
        XCTAssertEqual(decoded.engineRuntime?.enginePort, 18080)
    }

    func testControlPlaneRestartGraceHoldsForFiveSecondsWhileEngineAlive() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(
            LocalStatusObservationPolicy.shouldInvalidateAfterLocalStatusRefreshFailure(
                fetchedStatus: false,
                identityMatched: false,
                missStartedAt: start,
                now: start.addingTimeInterval(2.5),
                launchdPID: nil,
                engineAlive: true
            )
        )
        XCTAssertTrue(
            LocalStatusObservationPolicy.shouldInvalidateAfterLocalStatusRefreshFailure(
                fetchedStatus: false,
                identityMatched: false,
                missStartedAt: start,
                now: start.addingTimeInterval(5.1),
                launchdPID: nil,
                engineAlive: true
            )
        )
        XCTAssertTrue(
            LocalStatusObservationPolicy.shouldInvalidateAfterLocalStatusRefreshFailure(
                fetchedStatus: false,
                identityMatched: false,
                missStartedAt: start,
                now: start.addingTimeInterval(0.5),
                launchdPID: nil,
                engineAlive: false
            )
        )
    }

    @MainActor
    func testControlPlaneRestartPreservesWarmEngineAndSuppressesLoadingFlash() async throws {
        defer { ProviderConfig.updateSplitEnginePort(nil) }
        let now = Date()
        let timestamp = ISO8601DateFormatter().string(from: now)
        func statusPayload(cliInstance: String, cliPID: Int) throws -> InstalledProviderMonitor.StatusSnapshot {
            let data = Data("""
            {
              "provider_id": "provider-split",
              "binary_version": "3.33.0",
              "network_state": "buyer_serving",
              "local_status_contract": {
                "version": 1, "minimum_reader_version": 1,
                "lifecycle_owner": "macprovider_cli",
                "capabilities": ["service_instance_v1", "status_observation_v1", "buyer_serving_authority_v1", "model_status_v1", "split_engine_v1"]
              },
              "observation": {"id": "obs-\(cliInstance)", "observed_at": "\(timestamp)", "valid_for_ms": 5000},
              "service_instance": {
                "instance_id": "\(cliInstance)", "pid": \(cliPID), "boot_session": "boot-a",
                "started_at": "\(timestamp)", "role": "serve"
              },
              "engine_runtime": {
                "instance_id": "eng-steady",
                "pid": 8800,
                "state": "warm",
                "model_id": "mlx-community/Qwen3-8B-4bit",
                "model_loaded": true,
                "kv_cache_warm": true,
                "kv_cache_entries": 2,
                "external_slots_occupied": 1,
                "engine_port": 18180
              },
              "coordinator": {"connected": true},
              "model_id": "mlx-community/Qwen3-8B-4bit",
              "model_loaded": true
            }
            """.utf8)
            return try XCTUnwrap(InstalledProviderMonitor.decodeStatus(data, now: now, currentBootSession: "boot-a"))
        }

        let agent = MalibuAgent()
        await agent.applyInstalledProviderObservation(
            status: try statusPayload(cliInstance: "cli-1", cliPID: 1001),
            health: nil,
            expectedProviderID: "provider-split",
            launchdPID: 1001,
            enginePID: 8800,
            liveCodeMatches: { $0 == 1001 }
        )
        XCTAssertEqual(ProviderConfig.readDirectInferencePort(), 18180)

        // Simulate a transient control-plane miss while live.malibu.engine PID 8800 stays alive.
        await agent.applyInstalledProviderObservation(
            status: nil,
            health: nil,
            expectedProviderID: "provider-split",
            launchdPID: nil,
            enginePID: 8800,
            liveCodeMatches: { _ in false }
        )
        XCTAssertEqual(agent.snapshot.engineRuntime?.pid, 8800)
        XCTAssertFalse(AgentSnapshotPresenter.isStartingOrLoadingModel(agent.snapshot))

        // Simulate CLI relaunch with a new CLI PID (1002) attaching to the same warm engine (8800).
        await agent.applyInstalledProviderObservation(
            status: try statusPayload(cliInstance: "cli-2", cliPID: 1002),
            health: nil,
            expectedProviderID: "provider-split",
            launchdPID: 1002,
            enginePID: 8800,
            liveCodeMatches: { $0 == 1002 }
        )
        XCTAssertEqual(agent.snapshot.servicePID, 1002)
        XCTAssertEqual(agent.snapshot.engineRuntime?.instanceID, "eng-steady")
        XCTAssertEqual(agent.snapshot.engineRuntime?.pid, 8800)
        XCTAssertFalse(AgentSnapshotPresenter.isStartingOrLoadingModel(agent.snapshot))

        let providerRows = ProviderScreenPresentation.rows(agent.snapshot)
        XCTAssertTrue(providerRows.contains { $0.title == "Engine" && $0.value.contains("PID 8800") && $0.value.contains("KV warm (2)") })
        XCTAssertTrue(providerRows.contains { $0.title == "Control plane" && $0.value.contains("PID 1002") })

        let diagRows = DiagnosticsPresentation.statusRows(agent.snapshot, appVersion: "3.33.0")
        XCTAssertTrue(diagRows.contains { $0.title == "Engine" && $0.value.contains(":18180") })
        XCTAssertTrue(diagRows.contains { $0.title == "Control plane" && $0.value.contains("PID 1002") })

        // Verify demotion when CLI dies past 5s grace while engine PID stays alive.
        agent.localStatusMissStartedAt = Date().addingTimeInterval(-6)
        await agent.applyInstalledProviderObservation(
            status: nil,
            health: nil,
            expectedProviderID: "provider-split",
            launchdPID: nil,
            enginePID: 8800,
            liveCodeMatches: { _ in false }
        )
        XCTAssertNotEqual(agent.snapshot.state, .serving)
        XCTAssertEqual(agent.snapshot.engineRuntime?.pid, 8800)
        XCTAssertEqual(ProviderConfig.readDirectInferencePort(), 18180)

        // Verify stale cached engineRuntime and port clear completely when BOTH CLI and engine stop.
        await agent.applyInstalledProviderObservation(
            status: nil,
            health: nil,
            expectedProviderID: "provider-split",
            launchdPID: nil,
            enginePID: nil,
            liveCodeMatches: { _ in false }
        )
        XCTAssertNil(agent.snapshot.engineRuntime)
        XCTAssertNotEqual(ProviderConfig.readDirectInferencePort(), 18180)
        XCTAssertEqual(ProviderConfig.readDirectInferencePort(), ProviderConfig.readHTTPPort())
        XCTAssertNotEqual(agent.snapshot.state, .serving)
    }
}
