import Foundation
@testable import MacProviderCLILib
import XCTest

/// #2530: a switch or adoption target verified after startup resolves under
/// the startup rules: a configured supported model, a row in the verified
/// candidate catalog, and a locally verified artifact for that row.
final class ServeLateSwitchTargetTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("late-switch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var emptyResolver: CachedModelArtifactResolver {
        CachedModelArtifactResolver(
            hubRoot: root.appendingPathComponent("hub", isDirectory: true),
            durableRoot: root.appendingPathComponent("durable", isDirectory: true)
        )
    }

    private func bakedCatalog() throws -> CandidateCatalog {
        try AutotuneStaticInputs.decodeSignedStaticCandidateCatalog(
            Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8))
    }

    func testTargetOutsideSupportedModelsNeverLoadsACatalog() async throws {
        let catalog = try bakedCatalog()
        let rowID = try XCTUnwrap(catalog.rows.keys.sorted().first)
        var loads = 0
        let authorities = await ServeCommand.lateSwitchTargetAuthorities(
            target: rowID,
            supportedModels: ["some-other-model"],
            artifactResolver: emptyResolver,
            loadCatalog: { loads += 1; return catalog }
        )
        XCTAssertTrue(authorities.isEmpty)
        XCTAssertEqual(loads, 0)
    }

    func testSupportedTargetWithoutAVerifiedLocalArtifactIsNotATarget() async throws {
        let catalog = try bakedCatalog()
        let rowID = try XCTUnwrap(catalog.rows.keys.sorted().first)
        var loads = 0
        let authorities = await ServeCommand.lateSwitchTargetAuthorities(
            target: rowID.uppercased(),
            supportedModels: [rowID],
            artifactResolver: emptyResolver,
            loadCatalog: { loads += 1; return catalog }
        )
        XCTAssertTrue(authorities.isEmpty)
        XCTAssertEqual(loads, 1)
    }

    /// #2530 4.2: the native-MTP binding of a late target applies the same
    /// rules, and binds its admission to the selection it was resolved from.
    func testLateTargetNativeMTPBindingFollowsTheSameRulesAndBindsItsSelection() async throws {
        let bytes = Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
        let catalog = try bakedCatalog()
        let selection = AutotuneStaticSelection(
            value: catalog, selectedBytes: bytes, warnings: [], usedFallback: false, signerKeyID: "k-live")
        let rowID = try XCTUnwrap(catalog.rows.keys.sorted().first)
        var loads = 0
        let unsupported = await ServeCommand.lateSwitchTargetBinding(
            target: rowID, supportedModels: ["some-other-model"], artifactResolver: emptyResolver,
            loadSelection: { loads += 1; return selection })
        XCTAssertNil(unsupported)
        XCTAssertEqual(loads, 0)
        let unverified = await ServeCommand.lateSwitchTargetBinding(
            target: rowID, supportedModels: [rowID], artifactResolver: emptyResolver,
            loadSelection: { loads += 1; return selection })
        XCTAssertNil(unverified, "no locally verified artifact: not a target")
        XCTAssertEqual(loads, 1)

        let trust = ServeCommand.lateSwitchTargetCatalogTrust(selection)
        XCTAssertEqual(trust.releaseID, catalog.version)
        XCTAssertEqual(trust.digest, AutotuneStaticInputs.candidateCatalogSHA256(bytes: bytes))
        XCTAssertEqual(trust.signerKeyID, "k-live")
        XCTAssertEqual(trust.state, "live_verified")
        var fallback = selection
        fallback.usedFallback = true
        XCTAssertEqual(ServeCommand.lateSwitchTargetCatalogTrust(fallback).state, "safe_offline_fallback")
    }
}
