import CryptoKit
import Foundation
import XCTest
@testable import MacProviderCLILib

private final class RecordingCreatorTransport: CreatorTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    let respond: @Sendable (URLRequest) -> CreatorResponse

    init(respond: @escaping @Sendable (URLRequest) -> CreatorResponse) { self.respond = respond }

    var requests: [URLRequest] { lock.withLock { _requests } }

    func send(_ request: URLRequest) async throws -> CreatorResponse {
        lock.withLock { _requests.append(request) }
        return respond(request)
    }
}

private func jsonResponse(_ status: Int, _ object: [String: Any]) -> CreatorResponse {
    CreatorResponse(status: status, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
}

private func body(_ request: URLRequest) -> [String: Any] {
    guard let data = request.httpBody else { return [:] }
    return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
}

final class CreatorCommandTests: XCTestCase {
    private var homeURL: URL!

    override func setUpWithError() throws {
        homeURL = FileManager.default.temporaryDirectory.appendingPathComponent("creator-home-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: homeURL)
    }

    private func transport() -> RecordingCreatorTransport {
        RecordingCreatorTransport { request in
            let path = request.url?.path ?? ""
            switch (request.httpMethod ?? "", path) {
            case ("GET", "/v1/creator/me"):
                return jsonResponse(200, ["creator": [
                    "creator_account_id": "acct_creator", "approval_record_id": "self-serve:acct_creator",
                    "current_approval_version": "self-serve-1", "allowed_launch_environment": "self_serve_private",
                ]])
            case ("POST", "/v1/creator/root-registration-nonces"):
                return jsonResponse(201, ["root_registration_nonce": [
                    "nonce": "nonce-1", "creator_account_id": "acct_creator", "approval_record_id": "self-serve:acct_creator",
                    "current_approval_version": "self-serve-1", "launch_environment": "self_serve_private",
                    "expires_at_utc": "2026-10-09T12:15:00.5Z", "purpose": "root_issuer_registration",
                ]])
            default:
                return jsonResponse(202, ["event": ["ok": true]])
            }
        }
    }

    func testCreatorFlowSignsLocallyAndSendsOnlyPublicMaterial() async throws {
        let home = CreatorHome(root: homeURL)
        let identity = try CreatorOperations.keygen(home: home)
        let keysPath = home.poolDir(identity.poolID).appendingPathComponent("keys.json").path
        let mode = try FileManager.default.attributesOfItem(atPath: keysPath)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        XCTAssertEqual(try identity.identityCore.poolID(), identity.poolID)

        let fake = transport()
        let client = CreatorClient(login: CreatorLogin(gatewayURL: "http://127.0.0.1:9", apiKey: "mp_test_key"), transport: fake)
        _ = try await CreatorOperations.createPool(home: home, client: client, poolID: identity.poolID)
        _ = try await CreatorOperations.registerRoot(home: home, client: client, poolID: identity.poolID, displayName: "Studio Pool")

        let modelsURL = homeURL.appendingPathComponent("models.json")
        try Data("""
        {"model_entries":[{"pool_model_id":"pool/\(identity.poolID)/my-model","artifact_hash_algorithm":"macprovider.gguf-file.v1",
        "artifact_hash":"\(String(repeating: "a", count: 64))","allowed_runtime_sources":["ollama_loopback","llamacpp_loopback"],
        "license":"Apache-2.0","paid_serving_attested":true,
        "pricing":{"prompt_rate_per_mtok":100,"prompt_cache_hit_rate_per_mtok":50,"completion_rate_per_mtok":200},
        "disclosure_class":"pool_attested_unverified","max_context_tokens":32768}]}
        """.utf8).write(to: modelsURL)
        var options = CreatorOperations.ManifestOptions()
        (options.modelEntries, options.attestedMembers) = try CreatorOperations.loadModelsFile(modelsURL.path)
        let pending = try CreatorOperations.signManifest(home: home, poolID: identity.poolID, options: options)
        XCTAssertEqual(pending.state.manifestVersion, 1)
        XCTAssertTrue(fake.requests.count == 4, "signing must not touch the network")
        _ = try await CreatorOperations.submitManifest(home: home, client: client, poolID: identity.poolID)
        _ = try await CreatorOperations.admit(home: home, client: client, poolID: identity.poolID, providerID: "mp-owned")
        _ = try await CreatorOperations.authorizeBuyer(home: home, client: client, poolID: identity.poolID, accountID: "acct_buyer", remove: false)
        _ = try await CreatorOperations.promote(home: home, client: client, poolID: identity.poolID)

        let requests = fake.requests
        XCTAssertEqual(requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }, [
            "GET /v1/creator/me", "POST /v1/creator/events",
            "POST /v1/creator/root-registration-nonces", "POST /v1/creator/events",
            "POST /v1/creator/events", "POST /v1/creator/events", "POST /v1/creator/events",
            "POST /v1/creator/pools/\(identity.poolID)/promote",
        ])
        for request in requests {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer mp_test_key")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-MacProvider-Creator-Account-ID"))
        }

        // No private key byte appears in any request.
        let keys = try home.keys(identity.poolID)
        for request in requests {
            let raw = request.httpBody ?? Data()
            for secret in [keys.rootIssuerP256, keys.manifestAuthorityEd25519, keys.policySignerEd25519] {
                XCTAssertNil(raw.range(of: secret.base64EncodedData()))
                XCTAssertNil(raw.range(of: secret))
            }
        }

        // Pool creation binds the identity core.
        let create = body(requests[1])
        XCTAssertEqual(create["event_type"] as? String, "pool_created")
        XCTAssertEqual(create["approval_record_id"] as? String, "self-serve:acct_creator")

        // The root registration proof verifies over the canonical message.
        let root = body(requests[3])
        var fields: [String: String] = [:]
        for key in ["approval_record_id", "creator_account_id", "current_approval_version", "environment", "genesis_nonce_digest",
                    "intended_pool_display_name_hash", "launch_environment", "nonce", "nonce_expiry", "purpose", "root_issuer_key_id",
                    "root_issuer_public_key_fingerprint", "root_signature_algorithm", "manifest_authority_root_key_id",
                    "manifest_authority_root_public_key", "structured_key_custody_disclosure_hash"] {
            fields[key] = try XCTUnwrap(root[key] as? String, key)
        }
        XCTAssertEqual(fields["launch_environment"], "self_serve_private")
        XCTAssertEqual(fields["nonce_expiry"], "2026-10-09T12:15:00.5Z")
        let rootKey = try P256.Signing.PublicKey(derRepresentation: identity.rootIssuerPublicKeyDER)
        let proof = try P256.Signing.ECDSASignature(derRepresentation: try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(root["proof_of_possession_signature"] as? String))))
        XCTAssertTrue(rootKey.isValidSignature(proof, for: try CreatorRootSigning.rootRegistrationMessage(fields)))

        // The manifest root signature and policy signature verify; the v2
        // core allowlists exactly the entry's external runtimes.
        let manifest = body(requests[4])
        let snapshot = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(manifest["manifest_snapshot"] as? String)))
        let state = try XCTUnwrap(try home.manifestState(identity.poolID))
        XCTAssertEqual(try state.snapshot.canonicalBytes(), snapshot)
        let core = try XCTUnwrap(state.snapshot.policies.last?.core)
        XCTAssertEqual(core.runtimeAllowlist, ["llamacpp_loopback", "ollama_loopback"])
        XCTAssertEqual(core.modelAllowlist, ["pool/\(identity.poolID)/my-model"])
        XCTAssertEqual(manifest["manifest_core_digest"] as? String, PoolBytes.hex(try core.manifestCoreDigest()))
        let message = try CreatorRootSigning.manifestAcceptanceMessage(
            poolID: identity.poolID, manifestVersion: 1, manifestCoreDigestHex: PoolBytes.hex(try core.manifestCoreDigest()),
            manifestSnapshot: snapshot, rootIssuerKeyID: identity.rootIssuerKeyID, rootFingerprint: identity.rootIssuerPublicKeyFingerprint
        )
        let manifestSig = try P256.Signing.ECDSASignature(derRepresentation: try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(manifest["manifest_signature"] as? String))))
        XCTAssertTrue(rootKey.isValidSignature(manifestSig, for: message))
        let policyKey = try Curve25519.Signing.PublicKey(rawRepresentation: identity.policySignerPublicKey)
        XCTAssertTrue(policyKey.isValidSignature(try XCTUnwrap(state.snapshot.policies.last?.signatures.first?.sig), for: try core.signingMessage()))
        let authorityKey = try Curve25519.Signing.PublicKey(rawRepresentation: identity.manifestAuthorityPublicKey)
        let genesis = try XCTUnwrap(state.snapshot.authorityLog.first)
        XCTAssertTrue(authorityKey.isValidSignature(try XCTUnwrap(genesis.signatures.first?.sig), for: try genesis.signingMessage()))

        // The next version chains to the accepted core.
        let next = try CreatorOperations.signManifest(home: home, poolID: identity.poolID, options: options)
        XCTAssertEqual(next.state.manifestVersion, 2)
        XCTAssertEqual(next.state.snapshot.policies.last?.core.prevManifestCoreHash, try core.manifestCoreDigest())
        // SPEC-042-R001 supersession: v2 takes effect now, inside v1's window.
        let nextNotBefore = try XCTUnwrap(next.state.snapshot.policies.last?.core.notBeforeUnix)
        XCTAssertGreaterThanOrEqual(nextNotBefore, core.notBeforeUnix)
        XCTAssertLessThan(nextNotBefore, core.expiresAtUnix)

        if let out = ProcessInfo.processInfo.environment["MACPROVIDER_CREATOR_CROSSCHECK_OUT"], !out.isEmpty {
            let dump: [String: Any] = ["root_issuer_registered": root, "manifest_accepted": manifest, "pool_created": create]
            try JSONSerialization.data(withJSONObject: dump, options: [.sortedKeys]).write(to: URL(fileURLWithPath: out))
        }
    }

    func testGatewayURLMustBeHTTPSOrLoopback() {
        XCTAssertNoThrow(try CreatorClient.validatedGatewayURL("https://api.malibu.tech"))
        XCTAssertNoThrow(try CreatorClient.validatedGatewayURL("http://127.0.0.1:8080"))
        XCTAssertThrowsError(try CreatorClient.validatedGatewayURL("http://example.com"))
        XCTAssertThrowsError(try CreatorClient.validatedGatewayURL("not a url"))
    }

    func testRetriedWritesReuseTheOperationIDUntilADefinitiveAnswer() async throws {
        final class Flaky: CreatorTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            private(set) var keys: [String] = []
            func send(_ request: URLRequest) async throws -> CreatorResponse {
                let attempt = lock.withLock { () -> Int in
                    calls += 1
                    keys.append(request.value(forHTTPHeaderField: "Idempotency-Key") ?? "")
                    return calls
                }
                switch attempt {
                case 1: throw CreatorCLIError.transport("connection reset")
                case 2: return jsonResponse(503, ["error": ["code": "unavailable"]])
                default: return jsonResponse(202, ["event": ["ok": true]])
                }
            }
        }
        let fake = Flaky()
        let home = CreatorHome(root: homeURL)
        let client = CreatorClient(login: CreatorLogin(gatewayURL: "https://api.malibu.tech", apiKey: "k"), transport: fake)
        let pool = "AAAAAAAAAAAAAAAAAAAAAA"
        do { _ = try await CreatorOperations.admit(home: home, client: client, poolID: pool, providerID: "mp-owned"); XCTFail("expected transport error") } catch {}
        do { _ = try await CreatorOperations.admit(home: home, client: client, poolID: pool, providerID: "mp-owned"); XCTFail("expected 503") } catch {}
        _ = try await CreatorOperations.admit(home: home, client: client, poolID: pool, providerID: "mp-owned")
        _ = try await CreatorOperations.admit(home: home, client: client, poolID: pool, providerID: "mp-owned")
        XCTAssertEqual(fake.keys.count, 4)
        XCTAssertEqual(Set(fake.keys[0...2]).count, 1, "retries before a definitive answer must reuse one operation id")
        XCTAssertNotEqual(fake.keys[3], fake.keys[2], "a new run after success is a new operation")
    }

    func testRootRegistrationRetryResendsTheCommittedEventUnchanged() async throws {
        final class LossyCoordinator: CreatorTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var committed: (key: String, body: Data)?
            private(set) var nonces = 0
            private(set) var rootAttempts = 0
            func send(_ request: URLRequest) async throws -> CreatorResponse {
                let path = request.url?.path ?? ""
                if path == "/v1/creator/root-registration-nonces" {
                    let n = lock.withLock { () -> Int in nonces += 1; return nonces }
                    return jsonResponse(201, ["root_registration_nonce": [
                        "nonce": "nonce-\(n)", "creator_account_id": "acct_creator", "approval_record_id": "self-serve:acct_creator",
                        "current_approval_version": "self-serve-1", "launch_environment": "self_serve_private",
                        "expires_at_utc": "2026-10-09T12:15:00.5Z", "purpose": "root_issuer_registration",
                    ]])
                }
                let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
                let payload = request.httpBody ?? Data()
                let outcome = lock.withLock { () -> Int in
                    rootAttempts += 1
                    guard let committed else {
                        self.committed = (key, payload)
                        return 0 // committed, response lost
                    }
                    return committed.key == key && committed.body == payload ? 202 : 409
                }
                if outcome == 0 { throw CreatorCLIError.transport("connection reset after commit") }
                return jsonResponse(outcome, outcome == 202 ? ["event": ["ok": true]] : ["error": ["code": "conflicting_operation_id"]])
            }
        }
        let fake = LossyCoordinator()
        let home = CreatorHome(root: homeURL)
        let client = CreatorClient(login: CreatorLogin(gatewayURL: "https://api.malibu.tech", apiKey: "k"), transport: fake)
        let identity = try CreatorOperations.keygen(home: home)
        do {
            _ = try await CreatorOperations.registerRoot(home: home, client: client, poolID: identity.poolID, displayName: "Studio Pool")
            XCTFail("expected the lost response to surface")
        } catch {}
        _ = try await CreatorOperations.registerRoot(home: home, client: client, poolID: identity.poolID, displayName: "Studio Pool")
        XCTAssertEqual(fake.nonces, 1, "a retry must not mint a new nonce or re-sign")
        XCTAssertEqual(fake.rootAttempts, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.poolDir(identity.poolID).appendingPathComponent("root-registration-pending.json").path))
    }

    func testRateLimitedRetryKeepsThePendingRootRegistration() async throws {
        final class RateLimitedCoordinator: CreatorTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var committed: (key: String, body: Data)?
            private(set) var nonces = 0
            private(set) var rootAttempts = 0
            func send(_ request: URLRequest) async throws -> CreatorResponse {
                if request.url?.path == "/v1/creator/root-registration-nonces" {
                    lock.withLock { nonces += 1 }
                    return jsonResponse(201, ["root_registration_nonce": [
                        "nonce": "nonce-1", "creator_account_id": "acct_creator", "approval_record_id": "self-serve:acct_creator",
                        "current_approval_version": "self-serve-1", "launch_environment": "self_serve_private",
                        "expires_at_utc": "2026-10-09T12:15:00.5Z", "purpose": "root_issuer_registration",
                    ]])
                }
                let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
                let payload = request.httpBody ?? Data()
                let attempt = lock.withLock { () -> Int in
                    rootAttempts += 1
                    if committed == nil { committed = (key, payload) }
                    return rootAttempts
                }
                switch attempt {
                case 1: throw CreatorCLIError.transport("connection reset after commit")
                case 2: return jsonResponse(429, ["error": ["code": "rate_limited"]])
                default:
                    let same = lock.withLock { committed?.key == key && committed?.body == payload }
                    return jsonResponse(same ? 202 : 409, same ? ["event": ["ok": true]] : ["error": ["code": "conflicting_operation_id"]])
                }
            }
        }
        let fake = RateLimitedCoordinator()
        let home = CreatorHome(root: homeURL)
        let client = CreatorClient(login: CreatorLogin(gatewayURL: "https://api.malibu.tech", apiKey: "k"), transport: fake)
        let identity = try CreatorOperations.keygen(home: home)
        let pending = home.poolDir(identity.poolID).appendingPathComponent("root-registration-pending.json")
        do { _ = try await CreatorOperations.registerRoot(home: home, client: client, poolID: identity.poolID, displayName: "Studio Pool"); XCTFail("expected lost response") } catch {}
        do { _ = try await CreatorOperations.registerRoot(home: home, client: client, poolID: identity.poolID, displayName: "Studio Pool"); XCTFail("expected 429") } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path), "a 429 must keep the signed registration")
        _ = try await CreatorOperations.registerRoot(home: home, client: client, poolID: identity.poolID, displayName: "Studio Pool")
        XCTAssertEqual(fake.nonces, 1)
        XCTAssertEqual(fake.rootAttempts, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        XCTAssertFalse(CreatorOperations.isDefinitive(429))
        XCTAssertFalse(CreatorOperations.isDefinitive(401))
        XCTAssertTrue(CreatorOperations.isDefinitive(409))
    }

    func testOptionalPoolMustBeAWellFormedPoolID() {
        XCTAssertThrowsError(try CreatorStatusCommand.parse(["--pool", "../me"]))
        XCTAssertThrowsError(try CreatorEarningsCommand.parse(["--pool", "short"]))
        XCTAssertNoThrow(try CreatorStatusCommand.parse(["--pool", "AAAAAAAAAAAAAAAAAAAAAA"]))
        XCTAssertNoThrow(try CreatorEarningsCommand.parse([]))
    }

    func testHTTPErrorsSurfaceTheGatewayBody() async throws {
        let fake = RecordingCreatorTransport { _ in jsonResponse(409, ["error": ["code": "promotion_precondition_failed", "reason": "member_missing"]]) }
        let client = CreatorClient(login: CreatorLogin(gatewayURL: "https://api.malibu.tech", apiKey: "k"), transport: fake)
        do {
            _ = try await CreatorOperations.promote(home: CreatorHome(root: homeURL), client: client, poolID: "AAAAAAAAAAAAAAAAAAAAAA")
            XCTFail("expected an error")
        } catch let error as CreatorCLIError {
            XCTAssertTrue(error.description.contains("member_missing"))
        }
    }

    func testRevokeMemberAndLifecycleUseTheCreatorRoutes() async throws {
        let fake = RecordingCreatorTransport { _ in jsonResponse(202, ["event": ["ok": true]]) }
        let home = CreatorHome(root: homeURL)
        let client = CreatorClient(login: CreatorLogin(gatewayURL: "https://api.malibu.tech", apiKey: "k"), transport: fake)
        let pool = "AAAAAAAAAAAAAAAAAAAAAA"
        _ = try await CreatorOperations.revokeMember(home: home, client: client, poolID: pool, providerID: "mp-owned")
        _ = try await CreatorOperations.setLifecycle(home: home, client: client, poolID: pool, lifecycle: "draining", reason: "maintenance")
        let requests = fake.requests
        XCTAssertEqual(requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }, [
            "POST /v1/creator/events", "POST /v1/creator/pools/\(pool)/lifecycle",
        ])
        XCTAssertEqual(body(requests[0])["event_type"] as? String, "member_revoked")
        XCTAssertEqual(body(requests[0])["provider_id"] as? String, "mp-owned")
        XCTAssertEqual(body(requests[1])["lifecycle"] as? String, "draining")
        XCTAssertEqual(body(requests[1])["reason"] as? String, "maintenance")
        for request in requests { XCTAssertNotNil(request.value(forHTTPHeaderField: "Idempotency-Key")) }
        do {
            _ = try await CreatorOperations.setLifecycle(home: home, client: client, poolID: pool, lifecycle: "active", reason: nil)
            XCTFail("active must go through promote")
        } catch {}
        XCTAssertEqual(fake.requests.count, 2)
        XCTAssertThrowsError(try CreatorLifecycleCommand.parse(["--pool", pool, "--set", "active"]))
        XCTAssertNoThrow(try CreatorLifecycleCommand.parse(["--pool", pool, "--set", "retired"]))
        XCTAssertThrowsError(try CreatorRevokeCommand.parse(["--pool", pool]))
        XCTAssertThrowsError(try CreatorRevokeCommand.parse(["--pool", pool, "--provider", "a", "--model", "b"]))
        XCTAssertNoThrow(try CreatorRevokeCommand.parse(["--pool", pool, "--model", "pool/x/y"]))
    }

    func testRevokeModelSignsTheNextManifestWithoutTheEntry() throws {
        let home = CreatorHome(root: homeURL)
        let identity = try CreatorOperations.keygen(home: home)
        let pool = identity.poolID
        func entry(_ slug: String) -> PoolModelEntry {
            PoolModelEntry(
                poolModelID: "pool/\(pool)/\(slug)", artifactHashAlgorithm: "macprovider.gguf-file.v1", artifactHash: String(repeating: "b", count: 64),
                allowedRuntimeSources: ["llamacpp_loopback"], license: "MIT", paidServingAttested: true,
                pricing: PoolModelPricing(promptRatePerMtok: 1, promptCacheHitRatePerMtok: 1, completionRatePerMtok: 2),
                disclosureClass: "pool_attested_unverified", maxContextTokens: 8192
            )
        }
        var options = CreatorOperations.ManifestOptions()
        options.models = ["catalog-model"]
        options.modelEntries = [entry("a"), entry("b")]
        options.attestedMembers = [PoolAttestedMember(providerAccountID: "acct_m", runtimeClasses: ["llamacpp_loopback"])]
        options.validityDays = 30
        let v1 = try CreatorOperations.signManifest(home: home, poolID: pool, options: options)
        try home.write(v1.state, to: home.poolDir(pool).appendingPathComponent("manifest-state.json"), mode: 0o600)

        let v2 = try CreatorOperations.signModelRevocation(home: home, poolID: pool, poolModelID: "pool/\(pool)/a")
        XCTAssertEqual(v2.state.manifestVersion, 2)
        let core = try XCTUnwrap(v2.state.snapshot.policies.last?.core)
        XCTAssertEqual(Set(core.modelAllowlist), ["catalog-model", "pool/\(pool)/b"])
        let entries = try PoolExtensions.decodeModelEntries(try XCTUnwrap(core.extensions.first { $0.id == PoolExtensions.modelEntriesV1 }).body)
        XCTAssertEqual(entries, [entry("b")])
        let members = try PoolExtensions.decodeAttestedMembers(try XCTUnwrap(core.extensions.first { $0.id == PoolExtensions.attestedMembersV1 }).body)
        XCTAssertEqual(members, options.attestedMembers)
        XCTAssertEqual((core.expiresAtUnix - core.notBeforeUnix) / 86400, 30)
        XCTAssertThrowsError(try CreatorOperations.signModelRevocation(home: home, poolID: pool, poolModelID: "pool/\(pool)/missing"))
    }

    private func proposal(pool: String, pricing: Bool = false, maxContext: Bool = true, license: String = "null", paidServing: String = "null") -> Data {
        let pricingJSON = pricing ? #"{"prompt_rate_per_mtok":10,"prompt_cache_hit_rate_per_mtok":5,"completion_rate_per_mtok":20}"# : "null"
        return Data("""
        {"schema":"pool_model_proposal.v1","generated_at":"2026-10-09T00:00:00Z","cli_version":"x","pool_id":"\(pool)",
        "provider_id":null,"candidate_id":"c","served_model_ref":"lmstudio:m","runtime_source":"lmstudio_loopback","display_name":"m",
        "catalog_model_key":null,"model_entry":{"pool_model_id":"pool/\(pool)/m","artifact_hash_algorithm":"macprovider.gguf-file.v1",
        "artifact_hash":"\(String(repeating: "c", count: 64))","allowed_runtime_sources":["lmstudio_loopback"],"license":\(license),
        "paid_serving_attested":\(paidServing),"pricing":\(pricingJSON),"disclosure_class":"pool_attested_unverified",
        "max_context_tokens":\(maxContext ? "4096" : "null")},"creator_requirements":[],"evidence":{"evaluation_digest_sha256":null,
        "known_answer_probe_evidence_sha256":null},"offer_status":null,"warnings":[]}
        """.utf8)
    }

    func testManifestSignFromProposalTakesCreatorFieldsOnlyFromFlags() throws {
        let pool = "AAAAAAAAAAAAAAAAAAAAAA"
        var completion = CreatorOperations.ProposalCompletion()
        XCTAssertThrowsError(try CreatorOperations.modelEntry(fromProposal: proposal(pool: pool), poolID: pool, completion: completion)) {
            XCTAssertTrue(String(describing: $0).contains("--license"))
        }
        completion.license = "Apache-2.0"
        XCTAssertThrowsError(try CreatorOperations.modelEntry(fromProposal: proposal(pool: pool), poolID: pool, completion: completion)) {
            XCTAssertTrue(String(describing: $0).contains("--attest-paid-serving"))
        }
        completion.paidServingAttested = true
        // A provider-suggested price is shown, never signed.
        XCTAssertThrowsError(try CreatorOperations.modelEntry(fromProposal: proposal(pool: pool, pricing: true), poolID: pool, completion: completion)) {
            let message = String(describing: $0)
            XCTAssertTrue(message.contains("--prompt-rate-per-mtok") && message.contains("suggests"), message)
        }
        completion.pricing = PoolModelPricing(promptRatePerMtok: 1, promptCacheHitRatePerMtok: 1, completionRatePerMtok: 3)
        // A provider-reported context limit is shown, never signed.
        XCTAssertThrowsError(try CreatorOperations.modelEntry(fromProposal: proposal(pool: pool), poolID: pool, completion: completion)) {
            let message = String(describing: $0)
            XCTAssertTrue(message.contains("--max-context-tokens") && message.contains("4096"), message)
        }
        completion.maxContextTokens = 8192
        let entry = try CreatorOperations.modelEntry(fromProposal: proposal(pool: pool, pricing: true), poolID: pool, completion: completion)
        XCTAssertEqual(entry.pricing, PoolModelPricing(promptRatePerMtok: 1, promptCacheHitRatePerMtok: 1, completionRatePerMtok: 3))
        XCTAssertEqual(entry.maxContextTokens, 8192)
        XCTAssertEqual(entry.license, "Apache-2.0")
        XCTAssertTrue(entry.paidServingAttested)
        XCTAssertEqual(entry.artifactHash, String(repeating: "c", count: 64))
        XCTAssertThrowsError(try CreatorOperations.modelEntry(fromProposal: proposal(pool: pool), poolID: "BBBBBBBBBBBBBBBBBBBBBB", completion: completion))
        XCTAssertNoThrow(try CreatorManifestSignCommand.parse(["--pool", pool, "--from-proposal", "a.json", "--from-proposal", "b.json", "--license", "MIT", "--attest-paid-serving"]))
    }

    func testManifestSignFromProposalRefusesProviderSetCreatorFields() throws {
        let pool = "AAAAAAAAAAAAAAAAAAAAAA"
        var completion = CreatorOperations.ProposalCompletion()
        completion.license = "Apache-2.0"
        completion.pricing = PoolModelPricing(promptRatePerMtok: 1, promptCacheHitRatePerMtok: 1, completionRatePerMtok: 3)
        completion.maxContextTokens = 8192
        // Even with every flag passed, a modified proposal is refused.
        completion.paidServingAttested = true
        for tampered in [proposal(pool: pool, license: #""MIT""#), proposal(pool: pool, paidServing: "true"), proposal(pool: pool, paidServing: "false")] {
            XCTAssertThrowsError(try CreatorOperations.modelEntry(fromProposal: tampered, poolID: pool, completion: completion)) {
                XCTAssertTrue(String(describing: $0).contains("creator-owned"), String(describing: $0))
            }
        }
        // A tampered paid_serving_attested never replaces --attest-paid-serving.
        completion.paidServingAttested = false
        XCTAssertThrowsError(try CreatorOperations.modelEntry(fromProposal: proposal(pool: pool, paidServing: "true"), poolID: pool, completion: completion))
    }

    func testManifestWindowReportsEffectiveFromAndExpiry() throws {
        let home = CreatorHome(root: homeURL)
        let identity = try CreatorOperations.keygen(home: home)
        var options = CreatorOperations.ManifestOptions()
        options.models = ["m"]
        options.notBefore = Date(timeIntervalSince1970: 1_800_000_000)
        options.validityDays = 1
        let pending = try CreatorOperations.signManifest(home: home, poolID: identity.poolID, options: options)
        let window = try XCTUnwrap(CreatorOperations.manifestWindow(pending.state))
        XCTAssertEqual(window.effectiveFrom, "2027-01-15T08:00:00Z")
        XCTAssertEqual(window.expiresAt, "2027-01-16T08:00:00Z")
    }

    func testCreatorHelpNamesTheMemberSteps() {
        let help = CreatorCommand.configuration.discussion
        for needle in ["macprovider-cli claim", "models propose", "pool_model_id", "macprovider-cli restart", "--mlx-cache-dir",
                       "models offer <served-model-ref> --yes --json", "--from-proposal", "replay_conflict", "creator lifecycle", "creator revoke"] {
            XCTAssertTrue(help.contains(needle), needle)
        }
        XCTAssertTrue(BYOMModelAdmissionError.httpStatus(409).description.contains("models admission withdraw"))
    }

    func testPricingBoundsAreCheckedBeforeSigningAndNamedOnSubmit() async throws {
        let boundsJSON: [String: Any] = [
            "min_prompt_rate_per_mtok": 10, "max_prompt_rate_per_mtok": 100,
            "min_prompt_cache_hit_rate_per_mtok": 0, "max_prompt_cache_hit_rate_per_mtok": 50,
            "min_completion_rate_per_mtok": 5, "max_completion_rate_per_mtok": 200,
        ]
        let fake = RecordingCreatorTransport { _ in jsonResponse(200, ["pool_model_pricing_bounds": boundsJSON]) }
        let client = CreatorClient(login: CreatorLogin(gatewayURL: "https://api.malibu.tech", apiKey: "k"), transport: fake)
        let fetched = await CreatorOperations.fetchPricingBounds(client)
        XCTAssertEqual(fake.requests.first?.url?.path, "/v1/creator/pricing-bounds")
        let bounds = try XCTUnwrap(try XCTUnwrap(fetched))
        func entry(_ prompt: UInt64, _ hit: UInt64, _ completion: UInt64) -> PoolModelEntry {
            PoolModelEntry(poolModelID: "pool/AAAAAAAAAAAAAAAAAAAAAA/m", artifactHashAlgorithm: "macprovider.gguf-file.v1", artifactHash: String(repeating: "a", count: 64),
                           allowedRuntimeSources: ["llamacpp_loopback"], license: "MIT", paidServingAttested: true,
                           pricing: PoolModelPricing(promptRatePerMtok: prompt, promptCacheHitRatePerMtok: hit, completionRatePerMtok: completion),
                           disclosureClass: "pool_attested_unverified", maxContextTokens: 4096)
        }
        XCTAssertNoThrow(try CreatorOperations.checkPricingBounds([entry(50, 10, 100)], bounds: .some(bounds)))
        XCTAssertThrowsError(try CreatorOperations.checkPricingBounds([entry(101, 10, 100)], bounds: .some(bounds))) {
            XCTAssertTrue(String(describing: $0).contains("max_prompt_rate_per_mtok=100"))
        }
        XCTAssertThrowsError(try CreatorOperations.checkPricingBounds([entry(50, 10, 4)], bounds: .some(bounds))) {
            XCTAssertTrue(String(describing: $0).contains("min_completion_rate_per_mtok=5"))
        }
        XCTAssertThrowsError(try CreatorOperations.checkPricingBounds([entry(50, 10, 100)], bounds: .some(nil)), "no bounds configured refuses every entry")
        XCTAssertNoThrow(try CreatorOperations.checkPricingBounds([entry(999, 10, 100)], bounds: nil), "unknown bounds defer to submit")

        // Submit maps the coordinator's named refusal and keeps the pending manifest.
        let home = CreatorHome(root: homeURL)
        let identity = try CreatorOperations.keygen(home: home)
        var options = CreatorOperations.ManifestOptions()
        options.models = ["m"]
        _ = try CreatorOperations.signManifest(home: home, poolID: identity.poolID, options: options)
        let refusing = RecordingCreatorTransport { _ in
            jsonResponse(400, ["error": ["code": "pool_model_pricing_out_of_bounds", "pool_model_id": "pool/x/m", "bound": "max_completion_rate_per_mtok", "limit": "200"]])
        }
        do {
            _ = try await CreatorOperations.submitManifest(home: home, client: CreatorClient(login: CreatorLogin(gatewayURL: "https://api.malibu.tech", apiKey: "k"), transport: refusing), poolID: identity.poolID)
            XCTFail("expected the bounds refusal")
        } catch {
            let text = String(describing: error)
            XCTAssertTrue(text.contains("pool/x/m completion_rate_per_mtok is above the maximum (max_completion_rate_per_mtok=200"), text)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.poolDir(identity.poolID).appendingPathComponent("manifest-pending.json").path))

        // Bounds removed before submit: an actionable refusal, manifest kept.
        let unset = RecordingCreatorTransport { _ in
            jsonResponse(400, ["error": ["code": "pool_model_pricing_bounds_unset"]])
        }
        do {
            _ = try await CreatorOperations.submitManifest(home: home, client: CreatorClient(login: CreatorLogin(gatewayURL: "https://api.malibu.tech", apiKey: "k"), transport: unset), poolID: identity.poolID)
            XCTFail("expected the bounds-unset refusal")
        } catch {
            let text = String(describing: error)
            XCTAssertTrue(text.contains("no pool-model pricing bounds configured") && text.contains("creator manifest submit"), text)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.poolDir(identity.poolID).appendingPathComponent("manifest-pending.json").path))
    }
}
