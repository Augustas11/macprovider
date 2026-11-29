import Foundation
@testable import macprovider_cli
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
}
