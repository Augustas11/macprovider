import CryptoKit
import Foundation
import XCTest
@testable import MacProviderCLILib

final class Build1PrivateAuthorityTests: XCTestCase {
    func testCommittedOrcaRouterAuthorityVerifiesAndRemainsPrivate() throws {
        let fixture = Self.committedFixture()
        // This signed authority binds the historical catalog, not the current bake.
        let candidateBytes = Data(try Self.historicalCandidateCatalogJSON().utf8)
        XCTAssertEqual(Build1PrivateAuthorityLoader.sha256Hex(candidateBytes), "559a058f65093b70e1115a152eac4466a4c40eb5854055f61849aea395b0e666")
        let authority = try Build1PrivateAuthorityLoader.load(
            authorityURL: fixture.authority,
            signatureURL: fixture.signature,
            now: Self.date("2026-10-02T00:00:00Z"),
            candidateBytes: candidateBytes
        )

        XCTAssertEqual(authority.catalogKey, Build1PrivatePrepareProfile.modelKey)
        XCTAssertEqual(authority.modelID, Build1PrivatePrepareProfile.modelID)
        XCTAssertEqual(authority.revision, Build1PrivatePrepareProfile.revision)
        XCTAssertEqual(authority.artifactID, Build1PrivatePrepareProfile.artifactID)
        XCTAssertEqual(authority.hashAlgorithm, Build1PrivatePrepareProfile.hashAlgorithm)
        XCTAssertEqual(authority.hash, Build1PrivatePrepareProfile.hash)
        XCTAssertEqual(authority.sizeBytes, Build1PrivatePrepareProfile.sizeBytes)
        XCTAssertEqual(authority.feedSignerKeyID, Build1PrivatePrepareProfile.signerKeyID)

        let catalog = try AutotuneStaticInputs.decodeSignedStaticCandidateCatalog(
            Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
        )
        XCTAssertNil(catalog.rows[Build1PrivatePrepareProfile.modelKey])
    }

    /// The signed authority binds the 2026-10-01 activation catalog: rewind the
    /// current bake's release stamp and drop the rows admitted after it.
    private static func historicalCandidateCatalogJSON() throws -> String {
        let catalog = try AutotuneStaticInputs.decodeCandidateCatalog(
            Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
        )
        var json = AutotuneStaticInputs.bakedCandidateCatalogJSON
            .replacingOccurrences(of: catalog.version, with: "published-2026-10-01-artifact-feed-activation-v1")
            .replacingOccurrences(of: ISO8601DateFormatter.autotuneInternet.string(from: catalog.generatedAt), with: "2026-10-01T04:20:42Z")
        // Venice Uncensored 24B, the first row, was listed after this
        // authority's historical catalog stamp (v305).
        if let start = json.range(of: "\"cognitivecomputations/dolphin-mistral-24b-venice-edition\":"),
           let next = json.range(of: "\"deepseek/deepseek-v4-flash\":", range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<next.lowerBound)
        }
        // The first row (DeepSeek-V4-Flash, listed after the stamp).
        if let start = json.range(of: "\"deepseek/deepseek-v4-flash\":"),
           let next = json.range(of: "\"google-gemma-4-26b-a4b-it\":", range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<next.lowerBound)
        }
        // Sage S2.1 Flash was staged after this authority's historical catalog
        // stamp (#2466 / #2500).
        if let start = json.range(of: "\"hygaard/sage-s2.1-flash-oq4e-mtp\":"),
           let next = json.range(of: "\"liquidai/lfm3-1.7b\":", range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<next.lowerBound)
        }
        // LFM3 1.7B was staged after this authority's historical catalog
        // stamp (#2231).
        if let start = json.range(of: "\"liquidai/lfm3-1.7b\":"),
           let next = json.range(of: "\"meta-llama/llama-3.1-8b-instruct\":", range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<next.lowerBound)
        }
        // MiniMax M3.1-Flash and its abliterated build (#2376) were staged
        // after this authority's historical catalog stamp (#2189).
        if let start = json.range(of: "\"minimaxai/minimax-m3.1-flash\":"),
           let next = json.range(of: "\"mlx-community/qwen2-vl-2b-instruct-4bit\":", range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<next.lowerBound)
        }
        if let start = json.range(of: "\"mlx-community/qwen2-vl-2b-instruct-4bit\":"),
           let next = json.range(of: "\"nvidia/nemotron-3-nano-30b-a3b\":", range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<next.lowerBound)
        }
        // Nemotron 3.5 Bolt was staged after this authority's historical
        // catalog stamp (#2329).
        if let start = json.range(of: "\"nvidia/nemotron-3.5-bolt-74b-a9b\":"),
           let next = json.range(of: "\"nvidia/nemotron-3.5-lightning-30b-a3b\":", range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<next.lowerBound)
        }
        // Nemotron 3.5 Lightning was staged after this authority's historical
        // catalog stamp (#2236).
        if let start = json.range(of: "\"nvidia/nemotron-3.5-lightning-30b-a3b\":"),
           let next = json.range(of: "\"openai/gpt-oss-120b\":", range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<next.lowerBound)
        }
        // Inkling-2-Mini Uncensored was listed after this authority's historical
        // catalog stamp (#2467, v301).
        if let start = json.range(of: "\"openuncensored/inkling-2-mini-uncensored\":"),
           let next = json.range(of: "\"prism-ml/ternary-bonsai-2-2b-mlx-2bit\":", range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<next.lowerBound)
        }
        // #2548 item 4 (v300) lowered openai/gpt-oss-20b min_ram_gb 24 -> 20
        // and appended a note after this authority's historical catalog stamp.
        if let start = json.range(of: "\"openai/gpt-oss-20b\":"),
           let next = json.range(of: "\"prism-ml/ternary-bonsai-2-2b-mlx-2bit\":", range: start.upperBound..<json.endIndex) {
            let row = String(json[start.lowerBound..<next.lowerBound])
                .replacingOccurrences(of: "\"min_ram_gb\":20,", with: "\"min_ram_gb\":24,")
                .replacingOccurrences(of: " 2026-12-02 (#2548 item 4): min_ram_gb 24->20 so 24 GB Macs pass ram_gb-4 gate.", with: "")
            json.replaceSubrange(start.lowerBound..<next.lowerBound, with: row)
        }
        // Bonsai was staged after this authority's historical catalog stamp.
        if let start = json.range(of: "\"prism-ml/ternary-bonsai-2-2b-mlx-2bit\":"),
           let next = json.range(of: "\"qwen/qwen3-30b-a3b-instruct-2507\":", range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<next.lowerBound)
        }
        // The uncensored Qwen3.8-27B build was listed after this authority's
        // historical catalog stamp (v304).
        if let start = json.range(of: "\"qwen/qwen3.8-27b-uncensored\":"),
           let next = json.range(of: "\"qwen2.5-coder-32b-instruct\":", range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<next.lowerBound)
        }
        // DaisyRose-27B was staged after this authority's historical catalog
        // stamp (#2465).
        if let start = json.range(of: "\"radixark/daisyrose-27b\":"),
           let next = json.range(of: "\"ricursiveai/ripple-65b-preview\":", range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<next.lowerBound)
        }
        // Ripple-65B Preview was staged after this authority's historical
        // catalog stamp (#2270).
        if let start = json.range(of: "\"ricursiveai/ripple-65b-preview\":"),
           let next = json.range(of: "\"z-ai/glm-4.5-air\":", range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<next.lowerBound)
        }
        // The last rows (GLM-5.3-Flash and its abliterated build, #2189): drop
        // them with the leading comma, keeping the rows object's brace.
        if let start = json.range(of: ",\"zai-org/glm-5.3-flash\":"),
           let end = json.range(of: "}},\"source\":\"operator_curated_autotune_candidate_catalog\"",
                                range: start.upperBound..<json.endIndex) {
            json.removeSubrange(start.lowerBound..<json.index(after: end.lowerBound))
        }
        return json
    }

    func testCommittedAuthorityRejectsTampering() throws {
        let fixture = Self.committedFixture()
        let temporary = try temporaryFixture()
        var bytes = try Data(contentsOf: fixture.authority)
        let original = Data("94723099062".utf8)
        let replacement = Data("94723099063".utf8)
        let range = try XCTUnwrap(bytes.range(of: original))
        bytes.replaceSubrange(range, with: replacement)
        try bytes.write(to: temporary.authority)
        try Data(contentsOf: fixture.signature).write(to: temporary.signature)

        XCTAssertThrowsError(
            try Build1PrivateAuthorityLoader.load(
                authorityURL: temporary.authority,
                signatureURL: temporary.signature,
                now: Self.date("2026-10-02T00:00:00Z")
            )
        ) { error in
            XCTAssertEqual(error as? Build1PrivateAuthorityError, .invalid("signature_invalid"))
        }
    }

    // expires_at is structural only (#1938): the signed authority keeps
    // verifying after its calendar date; only a future generated_at is refused.
    func testAuthorityRemainsValidPastExpiresAt() throws {
        let fixture = Self.committedFixture()
        let candidateBytes = Data(try Self.historicalCandidateCatalogJSON().utf8)
        let authority = try Build1PrivateAuthorityLoader.load(
            authorityURL: fixture.authority,
            signatureURL: fixture.signature,
            now: Self.date("2027-06-01T00:00:00Z"),
            candidateBytes: candidateBytes
        )
        XCTAssertEqual(authority.hash, Build1PrivatePrepareProfile.hash)

        XCTAssertThrowsError(
            try Build1PrivateAuthorityLoader.load(
                authorityURL: fixture.authority,
                signatureURL: fixture.signature,
                now: Self.date("2026-09-01T00:00:00Z"),
                candidateBytes: candidateBytes
            )
        ) { error in
            XCTAssertEqual(error as? Build1PrivateAuthorityError, .invalid("release_or_freshness_invalid"))
        }
    }

    func testAuthorityRejectsArtifactDriftEvenWithValidSignatureDecision() throws {
        let fixture = try mutableFixture()
        var root = fixture.root
        var artifact = root["artifact"] as! [String: Any]
        artifact["hash"] = String(repeating: "0", count: 64)
        root["artifact"] = artifact
        try Self.write(root, to: fixture.urls.authority)

        XCTAssertThrowsError(
            try Build1PrivateAuthorityLoader.load(
                authorityURL: fixture.urls.authority,
                signatureURL: fixture.urls.signature,
                now: Self.date("2026-10-02T00:00:00Z"),
                verifySignature: { _, _ in true }
            )
        ) { error in
            XCTAssertEqual(error as? Build1PrivateAuthorityError, .invalid("artifact_tuple_mismatch"))
        }
    }

    func testAuthorityRejectsWhenPrivateTupleAppearsInCandidateCatalog() throws {
        let fixture = try mutableFixture()
        var candidate = try JSONSerialization.jsonObject(
            with: Data(AutotuneStaticInputs.bakedCandidateCatalogJSON.utf8)
        ) as! [String: Any]
        var rows = candidate["rows"] as! [String: Any]
        rows[Build1PrivatePrepareProfile.modelKey] = rows[Build1LaneAPrepareProfile.catalogKey]
        candidate["rows"] = rows
        let candidateBytes = try JSONSerialization.data(
            withJSONObject: candidate,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )

        var root = fixture.root
        var guardObject = root["catalog_guard"] as! [String: Any]
        guardObject["candidate_catalog_sha256"] = Build1PrivateAuthorityLoader.sha256Hex(candidateBytes)
        guardObject["candidate_release_id"] = candidate["version"]
        root["catalog_guard"] = guardObject
        try Self.write(root, to: fixture.urls.authority)

        XCTAssertThrowsError(
            try Build1PrivateAuthorityLoader.load(
                authorityURL: fixture.urls.authority,
                signatureURL: fixture.urls.signature,
                now: Self.date("2026-10-02T00:00:00Z"),
                candidateBytes: candidateBytes,
                verifySignature: { _, _ in true }
            )
        ) { error in
            XCTAssertEqual(error as? Build1PrivateAuthorityError, .invalid("public_catalog_guard_failed"))
        }
    }

    func testAuthorityRejectsUnknownFields() throws {
        let fixture = try mutableFixture()
        var root = fixture.root
        root["unexpected"] = true
        try Self.write(root, to: fixture.urls.authority)

        XCTAssertThrowsError(
            try Build1PrivateAuthorityLoader.load(
                authorityURL: fixture.urls.authority,
                signatureURL: fixture.urls.signature,
                now: Self.date("2026-10-02T00:00:00Z"),
                verifySignature: { _, _ in true }
            )
        ) { error in
            XCTAssertEqual(error as? Build1PrivateAuthorityError, .invalid("authority_keys_invalid"))
        }
    }

    func testAuthorityRejectsSymlinkBeforeReading() throws {
        let committed = Self.committedFixture()
        let temporary = try temporaryFixture()
        try FileManager.default.createSymbolicLink(
            at: temporary.authority,
            withDestinationURL: committed.authority
        )
        try Data(contentsOf: committed.signature).write(to: temporary.signature)

        XCTAssertThrowsError(
            try Build1PrivateAuthorityLoader.load(
                authorityURL: temporary.authority,
                signatureURL: temporary.signature,
                now: Self.date("2026-10-02T00:00:00Z")
            )
        ) { error in
            XCTAssertEqual(error as? Build1PrivateAuthorityError, .invalid("authority_unavailable"))
        }
    }

    private typealias FixtureURLs = (authority: URL, signature: URL)

    private static func committedFixture() -> FixtureURLs {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let authority = package
            .appendingPathComponent("catalog/build1-private/orcarouter-qwen3.8-27b-uncensored-authority.json")
        return (authority, authority.appendingPathExtension("sig"))
    }

    private func temporaryFixture() throws -> FixtureURLs {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("build1-private-authority-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (
            directory.appendingPathComponent("authority.json"),
            directory.appendingPathComponent("authority.json.sig")
        )
    }

    private func mutableFixture() throws -> (urls: FixtureURLs, root: [String: Any]) {
        let committed = Self.committedFixture()
        let urls = try temporaryFixture()
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: committed.authority)) as! [String: Any]
        try Self.write(root, to: urls.authority)
        let sidecar: [String: Any] = [
            "alg": "ed25519",
            "key_id": Build1PrivatePrepareProfile.signerKeyID,
            "signature": Data(repeating: 0, count: 64).base64EncodedString(),
        ]
        try Self.write(sidecar, to: urls.signature)
        return (urls, root)
    }

    private static func write(_ object: Any, to url: URL) throws {
        try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ).write(to: url)
    }

    private static func date(_ raw: String) -> Date {
        ISO8601DateFormatter.autotuneInternet.date(from: raw)!
    }

}
