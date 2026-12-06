import CryptoKit
import Foundation
import XCTest
@testable import MacProviderCLILib

/// SPEC-023 §12.5 Stage A delivery (G3): fetch, pre-check, and private
/// materialization of the native-MTP admission set.
final class NativeMTPAdmissionFeedTests: XCTestCase {
    private let keyID = "streamvc-autotune-static-test"

    private func signedMembers(
        key: Curve25519.Signing.PrivateKey,
        keyID: String? = nil,
        releaseID: String = "release-1",
        signerKeyID: String? = nil
    ) throws -> NativeMTPAdmissionFeed.Members {
        let sidecar = Data(#"{"release_id":"\#(releaseID)","signer_key_id":"\#(signerKeyID ?? self.keyID)","schema_version":"macprovider.native-mtp-admission.v1"}"#.utf8)
        let signature = try key.signature(for: sidecar)
        let envelope = try JSONSerialization.data(withJSONObject: [
            "alg": "ed25519",
            "key_id": keyID ?? self.keyID,
            "signature": signature.base64EncodedString(),
        ])
        return NativeMTPAdmissionFeed.Members(
            sidecar: sidecar,
            signature: envelope,
            manifest: Data(#"{"manifest":1}"#.utf8),
            bank: Data(#"{"bank":1}"#.utf8),
            bankSignature: Data(#"{"alg":"ed25519"}"#.utf8)
        )
    }

    private func keyring(_ key: Curve25519.Signing.PrivateKey) -> [String: String] {
        [keyID: key.publicKey.rawRepresentation.base64EncodedString()]
    }

    private final class AdmissionFetchRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [(String, Int)] = []
        private var attemptsByName: [String: Int] = [:]

        func response(url: URL, maxBytes: Int) -> NativeMTPAdmissionFeed.FetchResponse {
            let name = url.lastPathComponent
            let attempt: Int
            lock.lock()
            requests.append((url.absoluteString, maxBytes))
            attempt = (attemptsByName[name] ?? 0) + 1
            attemptsByName[name] = attempt
            lock.unlock()

            if name == "native-mtp-admission", attempt == 1 {
                return NativeMTPAdmissionFeed.FetchResponse(statusCode: 429, body: Data())
            }
            return NativeMTPAdmissionFeed.FetchResponse(statusCode: 200, body: Data(name.utf8))
        }

        func snapshot() -> [(String, Int)] {
            lock.lock()
            defer { lock.unlock() }
            return requests
        }
    }

    func testPrecheckAcceptsOnlyTheReleaseSignerAndRelease() throws {
        let key = Curve25519.Signing.PrivateKey()
        let members = try signedMembers(key: key)
        XCTAssertNoThrow(try NativeMTPAdmissionFeed.precheck(members, releaseID: "release-1", signerKeyID: keyID, trustedPublicKeys: keyring(key)))
        XCTAssertThrowsError(try NativeMTPAdmissionFeed.precheck(members, releaseID: "release-2", signerKeyID: keyID, trustedPublicKeys: keyring(key))) {
            XCTAssertEqual($0 as? NativeMTPAdmissionFeed.FetchError, .releaseMismatch)
        }
        XCTAssertThrowsError(try NativeMTPAdmissionFeed.precheck(members, releaseID: "release-1", signerKeyID: "other-key", trustedPublicKeys: keyring(key))) {
            XCTAssertEqual($0 as? NativeMTPAdmissionFeed.FetchError, .signerMismatch)
        }
        let foreign = Curve25519.Signing.PrivateKey()
        XCTAssertThrowsError(try NativeMTPAdmissionFeed.precheck(signedMembers(key: foreign), releaseID: "release-1", signerKeyID: keyID, trustedPublicKeys: keyring(key))) {
            XCTAssertEqual($0 as? NativeMTPAdmissionFeed.FetchError, .signatureInvalid)
        }
        let tampered = NativeMTPAdmissionFeed.Members(
            sidecar: Data(members.sidecar.reversed()),
            signature: members.signature,
            manifest: members.manifest,
            bank: members.bank,
            bankSignature: members.bankSignature
        )
        XCTAssertThrowsError(try NativeMTPAdmissionFeed.precheck(tampered, releaseID: "release-1", signerKeyID: keyID, trustedPublicKeys: keyring(key)))
        XCTAssertThrowsError(try NativeMTPAdmissionFeed.precheck(signedMembers(key: key, signerKeyID: "other-key"), releaseID: "release-1", signerKeyID: keyID, trustedPublicKeys: keyring(key))) {
            XCTAssertEqual($0 as? NativeMTPAdmissionFeed.FetchError, .signerMismatch)
        }
    }

    func testFetchMaterializesExactBytesPrivatelyAndDropsOtherReleases() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let members = try signedMembers(key: key)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-mtp-feed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let stale = root.appendingPathComponent("stale-release", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)

        let served: [String: Data] = [
            "native-mtp-admission": members.sidecar,
            "native-mtp-admission.sig": members.signature,
            "native-mtp-artifact-manifest": members.manifest,
            "native-mtp-selftest-bank": members.bank,
            "native-mtp-selftest-bank.sig": members.bankSignature,
        ]
        var requested: [String] = []
        let sidecarURL = try await NativeMTPAdmissionFeed.fetchAndMaterialize(
            releaseID: "release-1",
            signerKeyID: keyID,
            trustedPublicKeys: keyring(key),
            fetch: { url in
                requested.append(url.path)
                guard let data = served[url.lastPathComponent] else { throw URLError(.fileDoesNotExist) }
                return data
            },
            baseURL: URL(string: "https://feeds.example")!,
            root: root
        )

        XCTAssertEqual(Set(requested), Set(served.keys.map { "/v1/\($0)" }))
        let directory = sidecarURL.deletingLastPathComponent()
        XCTAssertEqual(directory, NativeMTPAdmissionFeed.releaseDirectory(root: root, releaseID: "release-1"))
        for (name, data) in [
            ("native-mtp-admission.json", members.sidecar),
            ("native-mtp-admission.json.sig", members.signature),
            ("native-mtp-artifact-manifest.json", members.manifest),
            ("native-mtp-selftest-bank.json", members.bank),
            ("native-mtp-selftest-bank.json.sig", members.bankSignature),
        ] {
            let url = directory.appendingPathComponent(name)
            XCTAssertEqual(try Data(contentsOf: url), data, name)
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600, name)
        }
        for url in [root, directory] {
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o700, url.path)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
    }

    /// #2530 2.2: with the static-feed origin unreachable, startup reuses
    /// the set an earlier fetch materialized for the same release, and only
    /// one that still passes the release, signer and signature precheck.
    func testOfflineStartReusesOnlyTheVerifiedSetOfTheSameRelease() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let members = try signedMembers(key: key)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-mtp-feed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let offline: NativeMTPAdmissionFeed.Fetcher = { _, _ in throw URLError(.notConnectedToInternet) }
        let baseURL = URL(string: "https://feeds.example")!
        func reuse(
            releaseID: String = "release-1",
            keys: [String: String]? = nil
        ) async -> URL? {
            await NativeMTPAdmissionFeed.fetchAndMaterializeOrReuse(
                releaseID: releaseID,
                signerKeyID: keyID,
                trustedPublicKeys: keys ?? keyring(key),
                fetcher: offline,
                baseURL: baseURL,
                root: root
            )
        }

        let nothingOnDisk = await reuse()
        XCTAssertNil(nothingOnDisk, "no set on disk: unresolved, as before")

        let materialized = try NativeMTPAdmissionFeed.materialize(members, releaseID: "release-1", root: root)
        let reused = await reuse()
        XCTAssertEqual(reused, materialized)
        XCTAssertEqual(
            NativeMTPAdmissionFeed.materializedMembers(
                releaseID: "release-1", signerKeyID: keyID, trustedPublicKeys: keyring(key), root: root
            ),
            members
        )

        let otherRelease = await reuse(releaseID: "release-2")
        XCTAssertNil(otherRelease, "another release's set is never reused")
        let foreign = Curve25519.Signing.PrivateKey()
        let untrusted = await reuse(keys: keyring(foreign))
        XCTAssertNil(untrusted, "a set that does not verify under the trusted key is never reused")

        // A member readable by others is refused.
        let bank = materialized.deletingLastPathComponent().appendingPathComponent(NativeMTPAdmissionFeed.bankFileName)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: bank.path)
        let exposed = await reuse()
        XCTAssertNil(exposed)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bank.path)

        // Tampered sidecar bytes no longer match the detached signature.
        try Data(members.sidecar.reversed()).write(to: materialized)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: materialized.path)
        let tampered = await reuse()
        XCTAssertNil(tampered)
    }

    func testMissingMemberOrOversizedMemberWritesNothing() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let members = try signedMembers(key: key)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-mtp-feed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for broken in ["native-mtp-selftest-bank.sig", "native-mtp-admission"] {
            do {
                _ = try await NativeMTPAdmissionFeed.fetchAndMaterialize(
                    releaseID: "release-1",
                    signerKeyID: keyID,
                    trustedPublicKeys: keyring(key),
                    fetch: { url in
                        switch url.lastPathComponent {
                        case broken where broken == "native-mtp-admission":
                            return Data(count: NativeMTPAdmissionSidecar.maxSidecarBytes + 1)
                        case broken:
                            throw URLError(.fileDoesNotExist)
                        case "native-mtp-admission": return members.sidecar
                        case "native-mtp-admission.sig": return members.signature
                        case "native-mtp-artifact-manifest": return members.manifest
                        case "native-mtp-selftest-bank": return members.bank
                        default: return members.bankSignature
                        }
                    },
                    root: root
                )
                XCTFail("\(broken) accepted")
            } catch {
                XCTAssertNotNil(error as? NativeMTPAdmissionFeed.FetchError)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), broken)
        }
    }

    func testRemoteFetchRejectsRedirectedMember() async throws {
        do {
            _ = try await NativeMTPAdmissionFeed.fetchMembers(
                fetcher: { _, _ in
                    NativeMTPAdmissionFeed.FetchResponse(statusCode: 302, body: Data("redirect".utf8), redirected: true)
                },
                baseURL: URL(string: "https://feeds.example")!
            )
            XCTFail("redirected member accepted")
        } catch {
            XCTAssertEqual(error as? NativeMTPAdmissionFeed.FetchError, .redirectRejected)
        }
    }

    func testRemoteFetchRejectsOversizedMemberBeforePrecheck() async throws {
        do {
            _ = try await NativeMTPAdmissionFeed.fetchMembers(
                fetcher: { _, maxBytes in
                    NativeMTPAdmissionFeed.FetchResponse(statusCode: 200, body: Data(count: maxBytes + 1))
                },
                baseURL: URL(string: "https://feeds.example")!
            )
            XCTFail("oversized member accepted")
        } catch {
            XCTAssertEqual(error as? NativeMTPAdmissionFeed.FetchError, .oversized("native-mtp-admission"))
        }
    }

    func testRemoteFetchUsesExactOriginAndBoundedRetry() async throws {
        let baseURL = URL(string: "https://feeds.example:9443/root")!
        let recorder = AdmissionFetchRecorder()
        let members = try await NativeMTPAdmissionFeed.fetchMembers(
            fetcher: { url, maxBytes in
                recorder.response(url: url, maxBytes: maxBytes)
            },
            baseURL: baseURL,
            sleeper: { _ in }
        )
        let requests = recorder.snapshot()

        let expectedCountsByURL = [
            "https://feeds.example:9443/root/v1/native-mtp-admission": 2,
            "https://feeds.example:9443/root/v1/native-mtp-admission.sig": 1,
            "https://feeds.example:9443/root/v1/native-mtp-artifact-manifest": 1,
            "https://feeds.example:9443/root/v1/native-mtp-selftest-bank": 1,
            "https://feeds.example:9443/root/v1/native-mtp-selftest-bank.sig": 1,
        ]
        let countsByURL = Dictionary(grouping: requests, by: { $0.0 }).mapValues(\.count)
        let maxBytesByURL = Dictionary(grouping: requests, by: { $0.0 }).mapValues { Set($0.map { $0.1 }) }

        XCTAssertEqual(String(data: members.sidecar, encoding: .utf8), "native-mtp-admission")
        XCTAssertEqual(countsByURL, expectedCountsByURL)
        XCTAssertTrue(requests.allSatisfy { $0.0.hasPrefix("https://feeds.example:9443/root/v1/") })
        XCTAssertEqual(maxBytesByURL["https://feeds.example:9443/root/v1/native-mtp-admission"], [NativeMTPAdmissionSidecar.maxSidecarBytes])
        XCTAssertEqual(maxBytesByURL["https://feeds.example:9443/root/v1/native-mtp-admission.sig"], [NativeMTPAdmissionSidecar.maxSignatureBytes])
        XCTAssertEqual(maxBytesByURL["https://feeds.example:9443/root/v1/native-mtp-artifact-manifest"], [NativeMTPAdmissionFeed.maxManifestBytes])
        XCTAssertEqual(maxBytesByURL["https://feeds.example:9443/root/v1/native-mtp-selftest-bank"], [NativeMTPAdmissionSidecar.maxSelfTestChallengeBankBytes])
        XCTAssertEqual(maxBytesByURL["https://feeds.example:9443/root/v1/native-mtp-selftest-bank.sig"], [NativeMTPAdmissionSidecar.maxSignatureBytes])
    }

    func testRemoteFetchRejectsInvalidOriginBeforeFetch() async throws {
        var called = false
        do {
            _ = try await NativeMTPAdmissionFeed.fetchMembers(
                fetcher: { _, _ in
                    called = true
                    return NativeMTPAdmissionFeed.FetchResponse(statusCode: 200, body: Data("unused".utf8))
                },
                baseURL: URL(string: "http://feeds.example")!
            )
            XCTFail("invalid origin accepted")
        } catch {
            XCTAssertEqual(error as? NativeMTPAdmissionFeed.FetchError, .invalidOrigin)
            XCTAssertFalse(called)
        }
    }

    func testAdmissionDelegateRejectsOverflowBeforeAppendingTail() async throws {
        let delegate = NativeMTPAdmissionFeed.NoRedirectDelegate()
        delegate.maxBytes = 4
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: URL(string: "https://feeds.example/v1/native-mtp-admission")!)
        let task = session.dataTask(with: request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Length": "4"]
        )!
        var disposition: URLSession.ResponseDisposition?

        do {
            _ = try await withCheckedThrowingContinuation { continuation in
                delegate.continuation = continuation
                delegate.urlSession(session, dataTask: task, didReceive: response) { disposition = $0 }
                delegate.urlSession(session, dataTask: task, didReceive: Data("123".utf8))
                delegate.urlSession(session, dataTask: task, didReceive: Data("45".utf8))
                delegate.urlSession(session, dataTask: task, didReceive: Data(repeating: 0x36, count: 1024 * 1024))
                delegate.urlSession(session, task: task, didCompleteWithError: nil)
            } as NativeMTPAdmissionFeed.FetchResponse
            XCTFail("overflow accepted")
        } catch {
            XCTAssertEqual(error as? NativeMTPAdmissionFeed.FetchError, .oversized("network"))
            XCTAssertEqual(disposition, .allow)
        }
    }

    // MARK: - Store-layout projection (drafter delivery)

    private let targetRevision = String(repeating: "1", count: 40)
    private let drafterRevision = String(repeating: "2", count: 40)
    private let targetSHA = String(repeating: "a", count: 64)
    private let drafterSHA = String(repeating: "b", count: 64)

    private func storeArtifacts(targetPath: String? = nil, mtpPath: String? = nil) -> [String: Any] {
        let target = targetPath ?? "mlx-community--Qwen3.6-35B-A3B-4bit/\(targetRevision)/\(targetSHA)"
        let mtp = mtpPath ?? "mlx-community--Qwen3.6-35B-A3B-MTP-4bit/\(drafterRevision)/\(drafterSHA)"
        return [
            "target": ["path": target, "sha256": targetSHA],
            "mtp": ["path": mtp, "sha256": drafterSHA],
            "tokenizer": ["path": target + "/tokenizer.json", "sha256": String(repeating: "c", count: 64)],
            "manifest": ["path": mtp + "/config.json", "sha256": String(repeating: "d", count: 64)],
        ]
    }

    private func storeManifest(targetPath: String? = nil, mtpPath: String? = nil) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "schema_version": "macprovider.native-mtp-artifact-projection.v1",
            "artifacts": storeArtifacts(targetPath: targetPath, mtpPath: mtpPath),
        ])
    }

    /// A two-model admission set's manifest (SPEC-048 v0.1.35): the Qwen3.6
    /// entry plus a GLM-5.3-Flash entry whose target carries its own MTP head.
    private let glmRevision = String(repeating: "3", count: 40)
    private let glmSHA = String(repeating: "f", count: 64)

    private func twoModelStoreManifest() throws -> Data {
        let glm = "Jundot--GLM-5.3-Flash-oQ4e-mtp/\(glmRevision)/\(glmSHA)"
        return try JSONSerialization.data(withJSONObject: [
            "schema_version": "macprovider.native-mtp-artifact-projection.v2",
            "models": [
                "qwen/qwen3.6-35b-a3b": storeArtifacts(),
                "zai-org/glm-5.3-flash": [
                    "target": ["path": glm, "sha256": glmSHA],
                    "mtp": ["path": glm, "sha256": glmSHA],
                    "tokenizer": ["path": glm + "/tokenizer.json", "sha256": String(repeating: "c", count: 64)],
                    "manifest": ["path": glm + "/config.json", "sha256": String(repeating: "d", count: 64)],
                ],
            ],
        ])
    }

    func testStoreProjectionReadsEachModelOfATwoModelManifest() async throws {
        let manifest = try twoModelStoreManifest()
        XCTAssertEqual(
            NativeMTPStoreProjection.members(manifest: manifest, modelKey: "qwen/qwen3.6-35b-a3b")?.mtp,
            .init(repoID: "mlx-community/Qwen3.6-35B-A3B-MTP-4bit", revision: drafterRevision, sha256: drafterSHA)
        )
        let glm = try XCTUnwrap(NativeMTPStoreProjection.members(manifest: manifest, modelKey: "zai-org/glm-5.3-flash"))
        XCTAssertEqual(glm.target, .init(repoID: "Jundot/GLM-5.3-Flash-oQ4e-mtp", revision: glmRevision, sha256: glmSHA))
        XCTAssertEqual(glm.mtp, glm.target)
        XCTAssertNil(NativeMTPStoreProjection.members(manifest: manifest, modelKey: "qwen/qwen3.6-27b"))

        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("store-\(UUID().uuidString)")
        let resolver = CachedModelArtifactResolver(durableRoot: root)
        let servedGLM = root.appendingPathComponent("Jundot--GLM-5.3-Flash-oQ4e-mtp/\(glmRevision)/\(glmSHA)")
        let prepared = await NativeMTPStoreProjection.prepare(
            manifest: manifest,
            modelKey: "zai-org/glm-5.3-flash",
            servedTargetURL: servedGLM,
            resolver: resolver,
            fetchDrafter: { _, row, _ in
                VerifiedModelArtifact(
                    modelArgument: servedGLM.path, sha256: row.modelSHA256!, sizeBytes: 1,
                    configJSONData: nil, configSHA256: nil
                )
            }
        )
        XCTAssertEqual(prepared?.path, root.standardizedFileURL.path)
        // The served artifact is GLM, so the Qwen3.6 entry does not bind.
        let mismatched = await NativeMTPStoreProjection.prepare(
            manifest: manifest,
            modelKey: "qwen/qwen3.6-35b-a3b",
            servedTargetURL: servedGLM,
            resolver: resolver,
            fetchDrafter: { _, row, _ in
                VerifiedModelArtifact(
                    modelArgument: servedGLM.path, sha256: row.modelSHA256!, sizeBytes: 1,
                    configJSONData: nil, configSHA256: nil
                )
            }
        )
        XCTAssertNil(mismatched)
        // A v1 manifest still names its one model whatever key is asked.
        XCTAssertNotNil(NativeMTPStoreProjection.members(manifest: try storeManifest(), modelKey: "zai-org/glm-5.3-flash"))
    }

    func testStoreProjectionMemberReversesTheStoreEscapingExactly() {
        let path = "mlx-community--Qwen3.6-35B-A3B-MTP-4bit/\(drafterRevision)/\(drafterSHA)"
        XCTAssertEqual(
            NativeMTPStoreProjection.member(path: path, sha256: drafterSHA),
            .init(repoID: "mlx-community/Qwen3.6-35B-A3B-MTP-4bit", revision: drafterRevision, sha256: drafterSHA)
        )
        for bad in [
            "mlx-community--Qwen3.6-MTP/\(drafterRevision)/\(targetSHA)",     // digest is not the member's
            "mlx-community--Qwen3.6-MTP/main/\(drafterSHA)",                  // revision is not pinned
            "mlx-community/Qwen3.6-MTP/\(drafterRevision)/\(drafterSHA)",     // four components
            "mlx-community--a--b/\(drafterRevision)/\(drafterSHA)",          // ambiguous escaping
            "Qwen3.6-MTP/\(drafterRevision)/\(drafterSHA)",                  // no owner
            "..--x/\(drafterRevision)/\(drafterSHA)",                        // traversal
            "mlx-community---x/\(drafterRevision)/\(drafterSHA)",            // owner ends in '-'
        ] {
            XCTAssertNil(NativeMTPStoreProjection.member(path: bad, sha256: drafterSHA), bad)
        }
    }

    func testStoreProjectionFetchesTheDrafterAndReturnsTheStoreRoot() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("store-\(UUID().uuidString)")
        let resolver = CachedModelArtifactResolver(durableRoot: root)
        let served = root.appendingPathComponent("mlx-community--Qwen3.6-35B-A3B-4bit/\(targetRevision)/\(targetSHA)")
        let drafterURL = root.appendingPathComponent("mlx-community--Qwen3.6-35B-A3B-MTP-4bit/\(drafterRevision)/\(drafterSHA)")
        var requested: CandidateCatalog.Row?
        let prepared = await NativeMTPStoreProjection.prepare(
            manifest: try storeManifest(), modelKey: "qwen/qwen3.6-35b-a3b",
            servedTargetURL: served,
            resolver: resolver,
            fetchDrafter: { _, row, _ in
                requested = row
                return VerifiedModelArtifact(
                    modelArgument: drafterURL.path, sha256: row.modelSHA256!, sizeBytes: 1,
                    configJSONData: nil, configSHA256: nil
                )
            }
        )
        XCTAssertEqual(prepared?.path, root.standardizedFileURL.path)
        XCTAssertEqual(requested?.modelID, "mlx-community/Qwen3.6-35B-A3B-MTP-4bit")
        XCTAssertEqual(requested?.modelRevision, drafterRevision)
        XCTAssertEqual(requested?.modelSHA256, drafterSHA)
    }

    func testStoreProjectionStaysOrdinaryUnlessTargetAndDrafterBothBind() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("store-\(UUID().uuidString)")
        let resolver = CachedModelArtifactResolver(durableRoot: root)
        let served = root.appendingPathComponent("mlx-community--Qwen3.6-35B-A3B-4bit/\(targetRevision)/\(targetSHA)")
        let drafterURL = root.appendingPathComponent("mlx-community--Qwen3.6-35B-A3B-MTP-4bit/\(drafterRevision)/\(drafterSHA)")
        func fetched(_ path: URL, sha: String? = nil) -> (CachedModelArtifactResolver, CandidateCatalog.Row, Date) async throws -> VerifiedModelArtifact {
            { _, row, _ in
                VerifiedModelArtifact(modelArgument: path.path, sha256: sha ?? row.modelSHA256!, sizeBytes: 1,
                                      configJSONData: nil, configSHA256: nil)
            }
        }
        // The projection's target is not the artifact being served.
        let other = root.appendingPathComponent("other/\(targetRevision)/\(targetSHA)")
        let notServed = await NativeMTPStoreProjection.prepare(
            manifest: try storeManifest(), modelKey: "qwen/qwen3.6-35b-a3b", servedTargetURL: other, resolver: resolver, fetchDrafter: fetched(drafterURL))
        XCTAssertNil(notServed)
        // The drafter cannot be fetched.
        let unreachable = await NativeMTPStoreProjection.prepare(
            manifest: try storeManifest(), modelKey: "qwen/qwen3.6-35b-a3b", servedTargetURL: served, resolver: resolver,
            fetchDrafter: { _, _, _ in throw AutotuneRecommendError.invalidArtifact("offline") })
        XCTAssertNil(unreachable)
        // The adopted drafter is not at the projected path, or not the projected bytes.
        let misplaced = await NativeMTPStoreProjection.prepare(
            manifest: try storeManifest(), modelKey: "qwen/qwen3.6-35b-a3b", servedTargetURL: served, resolver: resolver,
            fetchDrafter: fetched(root.appendingPathComponent("elsewhere")))
        XCTAssertNil(misplaced)
        let wrongBytes = await NativeMTPStoreProjection.prepare(
            manifest: try storeManifest(), modelKey: "qwen/qwen3.6-35b-a3b", servedTargetURL: served, resolver: resolver,
            fetchDrafter: fetched(drafterURL, sha: String(repeating: "e", count: 64)))
        XCTAssertNil(wrongBytes)
        // A bundle-layout manifest is not a store projection.
        XCTAssertNil(NativeMTPStoreProjection.members(
            manifest: try storeManifest(targetPath: "target", mtpPath: "mtp"), modelKey: "qwen/qwen3.6-35b-a3b"))
    }
}
