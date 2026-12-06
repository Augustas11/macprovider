import CryptoKit
import Foundation
import XCTest
@testable import MacProviderCLILib

final class ConsumePrivacyBuyerTests: XCTestCase {
    func testDeepUntrustedJSONIsRejectedBeforeFoundationOrToolTraversal() throws {
        let nested = String(repeating: "[", count: 1024) + "0" + String(repeating: "]", count: 1024)
        let request = Data((#"{"model":"model-a","input":"hello","tools":"# + nested + "}").utf8)
        XCTAssertThrowsError(try ConsumePrivacyBuyer.requestMetadata(request, family: "responses", streaming: false))

        let signer = Curve25519.Signing.PrivateKey()
        let now = Int64(Date().timeIntervalSince1970)
        let outer = Data((#"{"version":"privacy-identity-directory-envelope-v1","payload":"# + nested + "}").utf8)
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyDirectory(outer, publicKey: signer.publicKey, now: Date()))
        let payload = Data("""
        {"version":"privacy-identity-directory-v1","privacy_class":"\(PrivacyClassConstants.v1)","issued_at_unix":\(now),"expires_at_unix":\(now + 300),"entries":\(nested)}
        """.utf8)
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyDirectory(
            directory(signer: signer, payload: payload), publicKey: signer.publicKey, now: Date()))
    }

    func testLocalHostedToolDisclosurePreservesRequestAndEndpointScope() throws {
        let body = Data(#"{"model":"model-a","input":"hello","tools":[{"type":"web_search"},{"type":"namespace","name":"nested","tools":[{"type":"web_search"},{"type":"file_search"}]},{"type":"custom","name":"apply_patch"},{"type":"function","name":"lookup"},{"type":"bad\r\nheader"}]}"#.utf8)
        let original = body
        XCTAssertEqual(ConsumePrivacyBuyer.unservedToolsDisclosure(family: "responses", originalBody: body), "file_search,web_search")
        XCTAssertNil(ConsumePrivacyBuyer.unservedToolsDisclosure(family: "messages", originalBody: body))
        XCTAssertNil(ConsumePrivacyBuyer.unservedToolsDisclosure(family: "chat_completions", originalBody: body))
        XCTAssertNil(ConsumePrivacyBuyer.unservedToolsDisclosure(family: "responses", originalBody: Data(#"{"tools":[{"type":"custom","name":"apply_patch"}]}"#.utf8)))
        XCTAssertEqual(body, original)
    }

    func testDirectoryChecksPinnedSignerFreshnessAndExactPayload() throws {
        let signer = Curve25519.Signing.PrivateKey()
        let now = Int64(Date().timeIntervalSince1970)
        let fresh = try directory(signer: signer, issued: now, expires: now + 300)
        XCTAssertNoThrow(try ConsumePrivacyBuyer.verifyDirectory(fresh, publicKey: signer.publicKey, now: Date()))
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyDirectory(fresh, publicKey: Curve25519.Signing.PrivateKey().publicKey, now: Date()))
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyDirectory(
            directory(signer: signer, issued: now - 301, expires: now - 1), publicKey: signer.publicKey, now: Date()))
        var altered = try XCTUnwrap(JSONSerialization.jsonObject(with: fresh) as? [String: Any])
        let differentPayload = try directoryPayload(issued: now, expires: now + 301)
        altered["payload"] = RelayBlindBase64URL.encode(differentPayload)
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyDirectory(json(altered), publicKey: signer.publicKey, now: Date()))
        let duplicate = Data("{\"version\":\"first\",\"version\":\"second\",\"key_id\":\"x\",\"payload\":\"x\",\"signature\":\"x\"}".utf8)
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyDirectory(duplicate, publicKey: signer.publicKey, now: Date()))
    }

    func testResponseReturnsOriginalWireOnlyAfterFinalAuthentication() throws {
        for stream in [false, true] {
            let fixture = try ResponseFixture(stream: stream)
            let wire = stream ? Data("event: response.completed\ndata: {\"type\":\"response.completed\"}\n\n".utf8)
                : Data("{\"id\":\"msg_1\",\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"answer\"}]}".utf8)
            let frames = try fixture.frames(plaintext: wire)
            let raw = try fixture.response(frames: frames)
            let opened = try fixture.open(raw)
            XCTAssertEqual(opened.body, wire)
            let usage = try XCTUnwrap(JSONSerialization.jsonObject(with: opened.usage) as? [String: Any])
            XCTAssertEqual(usage["prompt_tokens"] as? Int, 7)

            XCTAssertThrowsError(try fixture.open(fixture.response(frames: Array(frames.dropLast()))))
            XCTAssertThrowsError(try fixture.open(fixture.response(frames: Array(frames.reversed()))))
            var tampered = frames
            tampered[0]["ciphertext"] = RelayBlindBase64URL.encode(Data(repeating: 0, count: 32))
            XCTAssertThrowsError(try fixture.open(fixture.response(frames: tampered)))
            XCTAssertThrowsError(try fixture.open(fixture.response(frames: frames, promptTokens: 8)))
            XCTAssertThrowsError(try fixture.open(fixture.response(frames: frames, assurance: "code_bound_attested")))
            XCTAssertThrowsError(try fixture.open(raw, requestID: "different_request"))
        }
    }

    func testStreamRequiresCompleteOuterProtocolAndRejectsClearContent() throws {
        let fixture = try ResponseFixture(stream: true)
        let frames = try fixture.frames(plaintext: Data("data: {\"choices\":[]}\n\n".utf8))
        let raw = try fixture.response(frames: frames)
        let missingDone = Data(String(decoding: raw, as: UTF8.self).replacingOccurrences(of: "data: [DONE]\n\n", with: "").utf8)
        XCTAssertThrowsError(try fixture.open(missingDone))
        var appended = raw
        appended.append(Data("data: {\"content\":\"plaintext\"}\n\n".utf8))
        XCTAssertThrowsError(try fixture.open(appended))
        let injected = Data("data: {\"object\":\"chat.completion.chunk\",\"model\":\"model-a\",\"choices\":[{\"content\":\"plaintext\"}]}\n\n".utf8) + raw
        XCTAssertThrowsError(try fixture.open(injected))
    }

    func testOriginalRequestMetadataRejectsDuplicateAndConflictingStream() throws {
        let body = Data("{\"model\":\"model-a\",\"input\":\"hello\",\"max_output_tokens\":32,\"stream\":true}".utf8)
        let copy = body
        let metadata = try ConsumePrivacyBuyer.requestMetadata(body, family: "responses", streaming: true)
        XCTAssertEqual(metadata.model, "model-a")
        XCTAssertEqual(metadata.outputCap, 32)
        XCTAssertEqual(body, copy)
        XCTAssertThrowsError(try ConsumePrivacyBuyer.requestMetadata(body, family: "responses", streaming: false))
        XCTAssertThrowsError(try ConsumePrivacyBuyer.requestMetadata(
            Data("{\"model\":\"model-a\",\"model\":\"other\",\"input\":\"x\"}".utf8), family: "responses", streaming: false))
    }

    func testReservationRejectsFamilySubstitutionRevocationAndAssuranceDowngrade() throws {
        let now = Int64(Date().timeIntervalSince1970)
        let identity = Curve25519.Signing.PrivateKey()
        let key = try RelayBlindKeyRecord.make(identityKey: identity, encryptionKey: Curve25519.KeyAgreement.PrivateKey(),
            models: ["model-a"], maxEncryptedRequestBytes: 1 << 20, notBeforeUnix: now, expiresAtUnix: now + 300,
            endpointFamilies: ["chat_completions", "messages", "responses"])
        let input = try ConsumePrivacyBuyer.requestMetadata(
            Data("{\"model\":\"model-a\",\"input\":\"x\",\"max_output_tokens\":32}".utf8), family: "responses", streaming: false)
        let attestation = PrivacyKeyAttestation(version: PrivacyClassConstants.keyAttestationVersion,
            keyRecordDigest: key.keyRecordDigest, privacyClass: PrivacyClassConstants.v1,
            assurance: PrivacyClassConstants.assurance, binaryVersion: "test", codeCDHash: String(repeating: "a", count: 40),
            notBeforeUnix: now, expiresAtUnix: now + 300)
        let entry: [String: Any] = ["identity_public_key": RelayBlindBase64URL.encode(identity.publicKey.rawRepresentation),
            "fingerprint": RelayBlindBase64URL.encode(key.identityFingerprint), "revoked": false]
        let directory = ConsumePrivacyBuyer.Directory(issuedAt: now, expiresAt: now + 300, entries: [entry])
        let reservation: [String: Any] = [
            "version": PrivacyClassConstants.reservationVersion,
            "provider_binding": RelayBlindBase64URL.encode(Data(repeating: 1, count: 32)),
            "buyer_binding": RelayBlindBase64URL.encode(Data(repeating: 2, count: 32)),
            "key_record_digest": key.keyRecordDigest, "key_record": key.wireObject, "kid": key.kid,
            "endpoint_family": "responses", "model": "model-a", "provider_model": "model-a", "stream": false,
            "max_encrypted_request_bytes": key.maxEncryptedRequestBytes,
            "max_output_tokens": input.outputCap, "input_token_upper_bound": input.inputCap,
            "reservation_token_cap": input.inputCap + input.outputCap,
            "expires_at_unix": now + 60, "cache_policy": "no-store", "failover_policy": "disabled",
            "privacy_class": PrivacyClassConstants.v1, "privacy_assurance": PrivacyClassConstants.assurance,
            "privacy_key_attestation": attestation.wireObject,
            "privacy_key_attestation_signature": RelayBlindBase64URL.encode(try attestation.sign(identityKey: identity)),
            "privacy_posture_verified_at_unix": now,
        ]
        func verify(_ raw: [String: Any], assurance: String = PrivacyClassConstants.assurance,
                    directory: ConsumePrivacyBuyer.Directory? = nil) throws {
            _ = try ConsumePrivacyBuyer.verifyReservation(json(raw), input: input, family: "responses", stream: false,
                assurance: assurance, directory: directory ?? ConsumePrivacyBuyer.Directory(issuedAt: now, expiresAt: now + 300, entries: [entry]), now: Date())
        }
        XCTAssertNoThrow(try verify(reservation))
        XCTAssertThrowsError(try verify(reservation, assurance: "code_bound_attested"))
        var changed = reservation
        changed["endpoint_family"] = "messages"
        XCTAssertThrowsError(try verify(changed))
        changed = reservation
        var record = key.wireObject
        record["endpoint_families"] = ["chat_completions", "messages"]
        changed["key_record"] = record
        XCTAssertThrowsError(try verify(changed))
        var revoked = entry
        revoked["revoked"] = true
        XCTAssertThrowsError(try verify(reservation, directory: ConsumePrivacyBuyer.Directory(
            issuedAt: directory.issuedAt, expiresAt: directory.expiresAt, entries: [revoked])))
    }

    private func directory(signer: Curve25519.Signing.PrivateKey, issued: Int64, expires: Int64) throws -> Data {
        let payload = try directoryPayload(issued: issued, expires: expires)
        return try directory(signer: signer, payload: payload)
    }

    private func directory(signer: Curve25519.Signing.PrivateKey, payload: Data) throws -> Data {
        var signed = Data()
        signed.appendFramed(Data("macprovider/spec049/identity-directory/v1".utf8))
        signed.appendFramed(payload)
        return try json(["version": "privacy-identity-directory-envelope-v1",
            "key_id": RelayBlindBase64URL.encode(Data(SHA256.hash(data: signer.publicKey.rawRepresentation))),
            "payload": RelayBlindBase64URL.encode(payload), "signature": RelayBlindBase64URL.encode(signer.signature(for: signed))])
    }

    private func directoryPayload(issued: Int64, expires: Int64) throws -> Data {
        try json(["version": "privacy-identity-directory-v1", "privacy_class": PrivacyClassConstants.v1,
                  "issued_at_unix": issued, "expires_at_unix": expires, "entries": []])
    }
    private func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }

    private struct ResponseFixture {
        let stream: Bool
        let secret: SharedSecret
        let aad = Data("buyer-test-aad".utf8)
        let digest = RelayBlindBase64URL.encode(Data(repeating: 3, count: 32))
        let kid = RelayBlindBase64URL.encode(Data(repeating: 4, count: 16))
        let requestID = "req_consume_buyer_test"

        init(stream: Bool) throws {
            self.stream = stream
            let provider = Curve25519.KeyAgreement.PrivateKey(), buyer = Curve25519.KeyAgreement.PrivateKey()
            secret = try provider.sharedSecretFromKeyAgreement(with: buyer.publicKey)
        }

        func frames(plaintext: Data) throws -> [[String: Any]] {
            var sealer = try PrivacyResponseSealer(sharedSecret: secret, aad: aad, envelopeDigest: digest,
                                                  kid: kid, requestID: requestID, stream: stream)
            var content = plaintext
            let frame = try sealer.seal(&content, final: false)
            var final = try JSONSerialization.data(withJSONObject: ["version": PrivacyClassConstants.finalVersion,
                "status": "complete", "prompt_tokens": 7, "completion_tokens": 3])
            return [frame, try sealer.seal(&final, final: true)]
        }

        func response(frames: [[String: Any]], promptTokens: Int = 7,
                      assurance: String = PrivacyClassConstants.assurance) throws -> Data {
            let labels = ConsumePrivacyDisclosure(assurance: assurance)
            let usage: [String: Any] = ["prompt_tokens": promptTokens, "completion_tokens": 3, "total_tokens": promptTokens + 3,
                "macprovider": ["requested_privacy_mode": "relay_blind_required", "effective_privacy_outcome": "relay_blind_satisfied",
                    "scope": "request_content_hidden_from_relays; provider_reads_request; responses_visible_to_relays",
                    "settlement": ["verified_model_settlement": "unavailable_for_relay_blind_request",
                                   "usage_settlement": "standard_usage_settlement_and_clear_cap_enforcement_still_apply"],
                    "privacy": ["class": PrivacyClassConstants.v1, "assurance": assurance, "scope": labels.scope,
                        "protects": labels.protects, "does_not_protect": labels.doesNotProtect,
                        "residual_risks": labels.residualRisks, "posture_verified_at_unix": 1]]]
            if !stream {
                return try JSONSerialization.data(withJSONObject: ["object": PrivacyClassConstants.responseObject,
                    "version": PrivacyClassConstants.responseVersion, "frames": frames, "usage": usage])
            }
            var result = Data()
            for frame in frames { result.append(Data("data: ".utf8)); result.append(try JSONSerialization.data(withJSONObject: frame)); result.append(Data("\n\n".utf8)) }
            result.append(Data("data: ".utf8))
            result.append(try JSONSerialization.data(withJSONObject: ["object": "chat.completion.chunk", "model": "model-a", "choices": [], "usage": usage]))
            result.append(Data("\n\ndata: [DONE]\n\n".utf8))
            return result
        }

        func open(_ raw: Data, requestID: String? = nil) throws -> (body: Data, usage: Data) {
            let keys = try PrivacyResponseSealer.derive(sharedSecret: secret, aad: aad)
            return try ConsumePrivacyBuyer.openResponse(raw, streaming: stream, responseKey: keys.key,
                noncePrefix: keys.noncePrefix, digest: digest, kid: kid, requestID: requestID ?? self.requestID,
                model: "model-a", inputCap: 100, outputCap: 32, assurance: PrivacyClassConstants.assurance)
        }
    }

    // MARK: - SPEC-049 v0.9.0 Trust Root Tests (App Attest, Transparency Log + STH, Approved CDHash, operator_pin Rejection)

    func testDirectoryRejectsOperatorPinSource() throws {
        let signer = Curve25519.Signing.PrivateKey()
        let identity = Curve25519.Signing.PrivateKey()
        let now = Int64(Date().timeIntervalSince1970)
        let entry: [String: Any] = [
            "identity_public_key": RelayBlindBase64URL.encode(identity.publicKey.rawRepresentation),
            "fingerprint": RelayBlindBase64URL.encode(Data(SHA256.hash(data: identity.publicKey.rawRepresentation))),
            "se_public_key_fingerprint": RelayBlindBase64URL.encode(Data(repeating: 0x33, count: 32)),
            "source": "operator_pin",
            "enrolled_at_unix": now,
            "revoked": false,
        ]
        let payload = try json([
            "version": "privacy-identity-directory-v1",
            "privacy_class": PrivacyClassConstants.v1,
            "issued_at_unix": now,
            "expires_at_unix": now + 300,
            "entries": [entry],
        ])
        let env = try directory(signer: signer, payload: payload)
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyDirectory(env, publicKey: signer.publicKey, now: Date()))
    }

    func testOfflineSignedApprovedCDHashList() throws {
        let signer = Curve25519.Signing.PrivateKey()
        let now = Int64(Date().timeIntervalSince1970)
        let cdhashA = String(repeating: "a", count: 40)
        let cdhashB = String(repeating: "b", count: 40)
        let entries: [[String: Any]] = [
            ["team_id": "TEAM123456", "signing_identifier": PrivacyCodeBoundConstants.runtimeSigningIdentifier, "code_cdhash": cdhashA, "binary_version": "1.8.305"],
            ["team_id": "TEAM123456", "signing_identifier": PrivacyCodeBoundConstants.runtimeSigningIdentifier, "code_cdhash": cdhashB, "binary_version": "1.8.306"],
        ]
        func signList(_ rawEntries: [[String: Any]], key: Curve25519.Signing.PrivateKey = signer) throws -> Data {
            let payload = try json([
                "version": "privacy-approved-cdhashes-v1",
                "privacy_class": PrivacyClassConstants.v1,
                "sequence": 1,
                "issued_at_unix": now,
                "entries": rawEntries,
            ])
            var framed = Data()
            framed.appendFramed(Data("macprovider/spec049/approved-cdhashes/v1".utf8))
            framed.appendFramed(payload)
            return try json([
                "version": "privacy-approved-cdhashes-envelope-v1",
                "key_id": RelayBlindBase64URL.encode(Data(SHA256.hash(data: key.publicKey.rawRepresentation))),
                "payload": RelayBlindBase64URL.encode(payload),
                "signature": RelayBlindBase64URL.encode(try key.signature(for: framed)),
            ])
        }

        let validRaw = try signList(entries)
        let verified = try ConsumePrivacyBuyer.verifyApprovedCDHashList(validRaw, publicKey: signer.publicKey)
        XCTAssertTrue(verified.contains(teamID: "TEAM123456", signingIdentifier: PrivacyCodeBoundConstants.runtimeSigningIdentifier, codeCDHash: cdhashA, binaryVersion: "1.8.305"))
        XCTAssertFalse(verified.contains(teamID: "TEAM123456", signingIdentifier: PrivacyCodeBoundConstants.runtimeSigningIdentifier, codeCDHash: String(repeating: "c", count: 40), binaryVersion: "1.8.305"))

        // Wrong signing key rejected
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyApprovedCDHashList(validRaw, publicKey: Curve25519.Signing.PrivateKey().publicKey))
        // Unsorted entries rejected
        let unsortedRaw = try signList(Array(entries.reversed()))
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyApprovedCDHashList(unsortedRaw, publicKey: signer.publicKey))
    }

    func testDirectoryTransparencyLogSTHInclusionConsistencyRollbackAndEquivocation() throws {
        let dirKey = Curve25519.Signing.PrivateKey()
        let now = Int64(Date().timeIntervalSince1970)
        let genesis = String(repeating: "0", count: 64)

        func hexSHA(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        func computeEntryHash(index: UInt64, prev: String, dirSHA: String, issued: Int64) -> String {
            var buf = Data()
            buf.appendFramed(Data("macprovider/spec049/directory-log-entry/v1".utf8))
            buf.appendUnsigned64(index)
            buf.appendFramed(Data(prev.utf8))
            buf.appendFramed(Data(dirSHA.utf8))
            buf.appendSigned64(issued)
            return hexSHA(buf)
        }
        func leafHash(_ hexStr: String) -> Data {
            var raw = Data([0x00])
            raw.append(decodeHex(hexStr))
            return Data(SHA256.hash(data: raw))
        }
        func nodeHash(_ l: Data, _ r: Data) -> Data {
            var raw = Data([0x01])
            raw.append(l)
            raw.append(r)
            return Data(SHA256.hash(data: raw))
        }
        func decodeHex(_ s: String) -> Data {
            var out = Data()
            let chars = Array(s)
            for i in stride(from: 0, to: chars.count, by: 2) {
                if let b = UInt8(String(chars[i...i + 1]), radix: 16) { out.append(b) }
            }
            return out
        }
        func hexString(_ d: Data) -> String {
            d.map { String(format: "%02x", $0) }.joined()
        }
        func signSTH(treeSize: UInt64, rootHash: String, key: Curve25519.Signing.PrivateKey = dirKey) throws -> (String, String) {
            var framed = Data()
            framed.appendFramed(Data("macprovider/spec049/directory-sth/v1".utf8))
            framed.appendFramed(Data("privacy-directory-log-v1".utf8))
            framed.appendUnsigned64(treeSize)
            framed.appendFramed(Data(rootHash.utf8))
            let sig = try key.signature(for: framed)
            return (RelayBlindBase64URL.encode(Data(SHA256.hash(data: key.publicKey.rawRepresentation))), RelayBlindBase64URL.encode(sig))
        }

        let env0 = try directory(signer: dirKey, issued: now, expires: now + 300)
        let sha0 = hexSHA(env0)
        let eh0 = computeEntryHash(index: 0, prev: genesis, dirSHA: sha0, issued: now)
        let root0 = hexString(leafHash(eh0))
        let entry0: [String: Any] = [
            "log_index": 0, "prev_entry_hash": genesis, "directory_sha256": sha0,
            "issued_at_unix": now, "entry_hash": eh0, "root_hash": root0,
        ]
        let (kid0, sig0) = try signSTH(treeSize: 1, rootHash: root0)
        let resp0 = try json([
            "version": "privacy-directory-log-v1", "tree_size": 1, "root_hash": root0,
            "key_id": kid0, "sth_signature": sig0, "entries": [entry0], "inclusion_proof": [],
        ])

        let head0 = try ConsumePrivacyBuyer.verifyDirectoryLog(
            resp0, envelopeBytes: env0, publicKey: dirKey.publicKey, previousHead: nil,
            expectedLogIndex: 0, expectedRootHash: root0, expectedEntryHash: eh0
        )
        XCTAssertEqual(head0.treeSize, 1)
        XCTAssertEqual(head0.rootHash, root0)

        // Wrong STH public key rejected
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyDirectoryLog(
            resp0, envelopeBytes: env0, publicKey: Curve25519.Signing.PrivateKey().publicKey, previousHead: nil
        ))
        // Mismatched header rejected
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyDirectoryLog(
            resp0, envelopeBytes: env0, publicKey: dirKey.publicKey, previousHead: nil,
            expectedEntryHash: String(repeating: "f", count: 64)
        ))

        // Tree size 2: consistency proof from 1 -> 2 is [leafHash(eh1)]
        let env1 = try directory(signer: dirKey, issued: now + 20, expires: now + 320)
        let sha1 = hexSHA(env1)
        let eh1 = computeEntryHash(index: 1, prev: eh0, dirSHA: sha1, issued: now + 20)
        let l0 = leafHash(eh0)
        let l1 = leafHash(eh1)
        let root1 = hexString(nodeHash(l0, l1))
        let entry1: [String: Any] = [
            "log_index": 1, "prev_entry_hash": eh0, "directory_sha256": sha1,
            "issued_at_unix": now + 20, "entry_hash": eh1, "root_hash": root1,
        ]
        let (kid1, sig1) = try signSTH(treeSize: 2, rootHash: root1)
        let resp1 = try json([
            "version": "privacy-directory-log-v1", "tree_size": 2, "root_hash": root1,
            "key_id": kid1, "sth_signature": sig1, "entries": [entry0, entry1],
            "inclusion_proof": [hexString(l0)], "consistency_proof": [hexString(l1)],
        ])

        let head1 = try ConsumePrivacyBuyer.verifyDirectoryLog(
            resp1, envelopeBytes: env1, publicKey: dirKey.publicKey, previousHead: head0,
            expectedLogIndex: 1, expectedRootHash: root1, expectedEntryHash: eh1
        )
        XCTAssertEqual(head1.treeSize, 2)

        // 15s cache rollover: env0 (log_index=0) verified against tree_size 2
        let headRollover = try ConsumePrivacyBuyer.verifyDirectoryLog(
            resp1, envelopeBytes: env0, publicKey: dirKey.publicKey, previousHead: head0,
            expectedLogIndex: 0, expectedRootHash: root0, expectedEntryHash: eh0
        )
        XCTAssertEqual(headRollover.treeSize, 2)

        // Rollback from tree_size 2 to tree_size 1 rejected
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyDirectoryLog(
            resp0, envelopeBytes: env0, publicKey: dirKey.publicKey, previousHead: head1
        ))

        // Equivocation at tree_size 2 (different root for same size) rejected
        let badHead = ConsumePrivacyBuyer.DirectoryLogHead(
            treeSize: 2, logIndex: 1, entryHash: eh1,
            rootHash: String(repeating: "e", count: 64), directorySHA256: sha1
        )
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyDirectoryLog(
            resp1, envelopeBytes: env1, publicKey: dirKey.publicKey, previousHead: badHead
        ))
    }

    func testAppAttestBundleVerificationAndStrictRejections() throws {
        let enrolledAt: Int64 = 1_800_000_000
        let now = Date(timeIntervalSince1970: TimeInterval(enrolledAt))
        let teamID = "TEAM123456"
        let appID = "\(teamID).tech.malibu.app"
        let cdhash = "0123456789abcdef0123456789abcdef01234567"
        let binaryVersion = "1.8.305"

        let rootKey = P256.Signing.PrivateKey()
        let interKey = P256.Signing.PrivateKey()
        let leafKey = P256.Signing.PrivateKey()
        let leafPubX963 = leafKey.publicKey.x963Representation
        let keyIDRaw = Data(SHA256.hash(data: leafPubX963))
        let keyIDB64 = RelayBlindBase64URL.encode(keyIDRaw)

        let idKey = Curve25519.Signing.PrivateKey()
        let idB64 = RelayBlindBase64URL.encode(idKey.publicKey.rawRepresentation)
        let seRaw = Data(repeating: 0x42, count: 64)
        let seB64 = seRaw.base64EncodedString()
        let seFingerprint = RelayBlindBase64URL.encode(Data(SHA256.hash(data: seRaw)))
        let keyDigestB64 = RelayBlindBase64URL.encode(Data(SHA256.hash(data: Data("key-record-1".utf8))))

        let rpIDHash = Data(SHA256.hash(data: Data(appID.utf8)))
        let aaguid = Data("appattest".utf8) + Data(repeating: 0, count: 7)
        let coseKey = testCBORMap([
            (testCBORUint(1), testCBORUint(2)),
            (testCBORUint(3), testCBORNeg(-7)),
            (testCBORNeg(-1), testCBORUint(1)),
            (testCBORNeg(-2), testCBORBytes(leafPubX963.subdata(in: 1..<33))),
            (testCBORNeg(-3), testCBORBytes(leafPubX963.subdata(in: 33..<65))),
        ])
        var authData = Data()
        authData.append(rpIDHash)
        authData.append(0x40) // AT flag
        authData.append(contentsOf: [0, 0, 0, 0]) // signCount == 0
        authData.append(aaguid)
        authData.append(contentsOf: [0, 32]) // credID length == 32
        authData.append(keyIDRaw)
        authData.append(coseKey)

        let clientDataHash = Data(SHA256.hash(data: Data("onboarding-challenge".utf8)))
        let expectedNonce = Data(SHA256.hash(data: authData + clientDataHash))
        let requiredACL = try XCTUnwrap(Data(base64Encoded: "MEAMAjExMDowCQwCb2uhAwEB/zAJDAJvYaEDAQH/MAsMBG9kZWyhAwEB/zAVDARvc2duoAYMBHJzZWMwBaYDAgEB"))

        let caBasicConstraints = testDERSequence([
            testDEROID([0x55, 0x1d, 0x13]),
            testDERTLV(0x01, Data([0xff])),
            testDEROctetString(testDERSequence([testDERTLV(0x01, Data([0xff]))])),
        ])
        let caKeyUsage = testDERSequence([
            testDEROID([0x55, 0x1d, 0x0f]),
            testDERTLV(0x01, Data([0xff])),
            testDEROctetString(testDERBitString(Data([0x04]), unusedBits: 2)),
        ])
        let rootDER = try testSignCert(
            serial: 1, issuerCN: "Test App Attest Root CA", subjectCN: "Test App Attest Root CA",
            notBefore: enrolledAt - 3600, notAfter: enrolledAt + 365 * 24 * 3600,
            subjectPub: rootKey.publicKey, extensions: [caBasicConstraints, caKeyUsage], signer: rootKey
        )
        let interDER = try testSignCert(
            serial: 2, issuerCN: "Test App Attest Root CA", subjectCN: "Test App Attest Inter CA",
            notBefore: enrolledAt - 3600, notAfter: enrolledAt + 365 * 24 * 3600,
            subjectPub: interKey.publicKey, extensions: [caBasicConstraints, caKeyUsage], signer: rootKey
        )
        let nonceExt = testDERSequence([
            testDEROID([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x63, 0x64, 0x08, 0x02]),
            testDEROctetString(testDERSequence([testDERTLV(0xA1, testDEROctetString(expectedNonce))])),
        ])
        let aclExt = testDERSequence([
            testDEROID([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x63, 0x64, 0x08, 0x06]),
            testDEROctetString(testDERSequence([testDEROctetString(requiredACL)])),
        ])
        // Real Apple App Attest leaf cert expires 72 hours after enrollment!
        let leafDER = try testSignCert(
            serial: 3, issuerCN: "Test App Attest Inter CA", subjectCN: "Test App Attest Leaf",
            notBefore: enrolledAt - 60, notAfter: enrolledAt + 72 * 3600,
            subjectPub: leafKey.publicKey, extensions: [nonceExt, aclExt], signer: interKey
        )

        func buildAttestationObject(leaf: Data, auth: Data = authData) -> Data {
            testCBORMap([
                (testCBORText("fmt"), testCBORText("apple-appattest")),
                (testCBORText("attStmt"), testCBORMap([
                    (testCBORText("x5c"), testCBORArray([testCBORBytes(leaf), testCBORBytes(interDER)])),
                    (testCBORText("receipt"), testCBORBytes(Data("receipt".utf8))),
                ])),
                (testCBORText("authData"), testCBORBytes(auth)),
            ])
        }

        func buildBundle(at checkUnix: Int64, leaf: Data = leafDER, auth: Data = authData, trailingAssertBytes: Data = Data(), version: PrivacyCodeBoundStatementVersion = .v1) throws -> [String: Any] {
            let posture = PrivacyPostureStatement(
                version: PrivacyClassConstants.postureVersion,
                privacyClass: PrivacyClassConstants.v1,
                providerID: "provider-1",
                assignedSession: "sess-1",
                nonce: RelayBlindBase64URL.encode(Data(repeating: 7, count: 32)),
                sequence: 1,
                issuedAtUnix: checkUnix,
                binaryVersion: binaryVersion,
                codeCDHash: cdhash,
                teamID: teamID,
                signingIdentifier: PrivacyCodeBoundConstants.runtimeSigningIdentifier,
                hardenedRuntime: true,
                libraryValidation: true,
                getTaskAllow: false,
                csDebugged: false,
                pTraced: false,
                ptDenyAttachApplied: true,
                coreDumpsDisabled: true,
                sipEnabled: true,
                runtimeSource: PrivacyClassConstants.runtimeSource,
                diagnosticEnvClear: true,
                kvDiskTierDisabled: true,
                seKeyBackend: "keychain",
                privacyKeyRecordDigests: [keyDigestB64]
            )
            let postureFraming = try posture.framing()
            let postureDigest = RelayBlindBase64URL.encode(Data(SHA256.hash(data: postureFraming)))
            let cb = PrivacyCodeBoundStatement(
                version: version,
                request: PrivacyCodeBoundRequest(
                    providerID: posture.providerID, assignedSession: posture.assignedSession,
                    nonce: posture.nonce, postureDigest: postureDigest,
                    sePublicKey: seB64, identityPublicKey: idB64
                ),
                appAttestKeyID: keyIDB64,
                runtimeTeamID: teamID,
                runtimeSigningIdentifier: PrivacyCodeBoundConstants.runtimeSigningIdentifier,
                runtimeCDHash: cdhash,
                runtimeCSFlags: PrivacyCodeBoundConstants.requiredCSFlags,
                checkedAtUnix: checkUnix
            )
            var assertAuth = Data()
            assertAuth.append(rpIDHash)
            assertAuth.append(0x40)
            assertAuth.append(contentsOf: [0, 0, 0, 1]) // counter == 1
            assertAuth.append(trailingAssertBytes)
            let cbHash = Data(SHA256.hash(data: try cb.framing()))
            let assertNonce = Data(SHA256.hash(data: assertAuth + cbHash))
            let sigDER = try leafKey.signature(for: assertNonce).derRepresentation
            let assertionCBOR = testCBORMap([
                (testCBORText("signature"), testCBORBytes(sigDER)),
                (testCBORText("authenticatorData"), testCBORBytes(assertAuth)),
            ])
            return [
                "version": "privacy-app-attest-bundle-v1",
                "attestation_object": RelayBlindBase64URL.encode(buildAttestationObject(leaf: leaf, auth: auth)),
                "client_data_hash": RelayBlindBase64URL.encode(clientDataHash),
                "enrolled_at_unix": enrolledAt,
                "app_id": appID,
                "key_id": keyIDB64,
                "code_bound_statement": cb.wireObject,
                "assertion": RelayBlindBase64URL.encode(assertionCBOR),
                "posture_statement": posture.wireObject,
            ]
        }

        let approved = ConsumePrivacyBuyer.ApprovedCDHashList(
            sequence: 1, issuedAtUnix: enrolledAt,
            entries: [.init(teamID: teamID, signingIdentifier: PrivacyCodeBoundConstants.runtimeSigningIdentifier, codeCDHash: cdhash, binaryVersion: binaryVersion)]
        )
        let validBundle = try buildBundle(at: enrolledAt)

        // 1. Valid bundle at enrollment time passes, with either statement version
        for bundle in [validBundle, try buildBundle(at: enrolledAt, version: .v2)] {
            XCTAssertNoThrow(try ConsumePrivacyBuyer.verifyAppAttestBundle(
                bundle,
                expectedIdentityPublicKey: idB64,
                expectedSEPublicKeyFingerprint: seFingerprint,
                expectedKeyRecordDigest: keyDigestB64,
                expectedCodeCDHash: cdhash,
                expectedBinaryVersion: binaryVersion,
                expectedTeamID: teamID,
                approvedCDHashes: approved,
                rootDER: rootDER,
                now: now
            ))
        }

        // 2. 10 days after enrollment (72h leaf cert expired relative to now, but valid at enrolled_at_unix!)
        let tenDaysLaterUnix = enrolledAt + 10 * 24 * 3600
        let laterBundle = try buildBundle(at: tenDaysLaterUnix)
        XCTAssertNoThrow(try ConsumePrivacyBuyer.verifyAppAttestBundle(
            laterBundle,
            expectedIdentityPublicKey: idB64,
            expectedSEPublicKeyFingerprint: seFingerprint,
            expectedKeyRecordDigest: keyDigestB64,
            expectedCodeCDHash: cdhash,
            expectedBinaryVersion: binaryVersion,
            expectedTeamID: teamID,
            approvedCDHashes: approved,
            rootDER: rootDER,
            now: Date(timeIntervalSince1970: TimeInterval(tenDaysLaterUnix))
        ))

        // 3. Stale posture / checked_at_unix rejected
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyAppAttestBundle(
            validBundle,
            expectedIdentityPublicKey: idB64,
            expectedSEPublicKeyFingerprint: seFingerprint,
            expectedKeyRecordDigest: keyDigestB64,
            expectedCodeCDHash: cdhash,
            expectedBinaryVersion: binaryVersion,
            expectedTeamID: teamID,
            approvedCDHashes: approved,
            rootDER: rootDER,
            now: Date(timeIntervalSince1970: TimeInterval(enrolledAt + 600))
        ))

        // 4. Nil (wildcard) Team ID rejected
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyAppAttestBundle(
            validBundle,
            expectedIdentityPublicKey: idB64,
            expectedSEPublicKeyFingerprint: seFingerprint,
            expectedKeyRecordDigest: keyDigestB64,
            expectedCodeCDHash: cdhash,
            expectedBinaryVersion: binaryVersion,
            expectedTeamID: nil,
            approvedCDHashes: approved,
            rootDER: rootDER,
            now: now
        ))

        // 5. Wrong SE public key fingerprint rejected
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyAppAttestBundle(
            validBundle,
            expectedIdentityPublicKey: idB64,
            expectedSEPublicKeyFingerprint: RelayBlindBase64URL.encode(Data(repeating: 0x99, count: 32)),
            expectedKeyRecordDigest: keyDigestB64,
            expectedCodeCDHash: cdhash,
            expectedBinaryVersion: binaryVersion,
            expectedTeamID: teamID,
            approvedCDHashes: approved,
            rootDER: rootDER,
            now: now
        ))

        // 6. Real Apple root rejects test-signed cert
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyAppAttestBundle(
            validBundle,
            expectedIdentityPublicKey: idB64,
            expectedSEPublicKeyFingerprint: seFingerprint,
            expectedKeyRecordDigest: keyDigestB64,
            expectedCodeCDHash: cdhash,
            expectedBinaryVersion: binaryVersion,
            expectedTeamID: teamID,
            approvedCDHashes: approved,
            rootDER: nil,
            now: now
        ))

        // 7. Trailing non-map garbage in assertAuthData rejected
        let badTrailingBundle = try buildBundle(at: enrolledAt, trailingAssertBytes: Data([0x01, 0x02, 0x03]))
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyAppAttestBundle(
            badTrailingBundle,
            expectedIdentityPublicKey: idB64,
            expectedSEPublicKeyFingerprint: seFingerprint,
            expectedKeyRecordDigest: keyDigestB64,
            expectedCodeCDHash: cdhash,
            expectedBinaryVersion: binaryVersion,
            expectedTeamID: teamID,
            approvedCDHashes: approved,
            rootDER: rootDER,
            now: now
        ))

        // 8. CA leaf cert rejected
        let caLeafDER = try testSignCert(
            serial: 4, issuerCN: "Test App Attest Inter CA", subjectCN: "Evil CA Leaf",
            notBefore: enrolledAt - 60, notAfter: enrolledAt + 72 * 3600,
            subjectPub: leafKey.publicKey, extensions: [caBasicConstraints, nonceExt, aclExt], signer: interKey
        )
        let caLeafBundle = try buildBundle(at: enrolledAt, leaf: caLeafDER)
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyAppAttestBundle(
            caLeafBundle,
            expectedIdentityPublicKey: idB64,
            expectedSEPublicKeyFingerprint: seFingerprint,
            expectedKeyRecordDigest: keyDigestB64,
            expectedCodeCDHash: cdhash,
            expectedBinaryVersion: binaryVersion,
            expectedTeamID: teamID,
            approvedCDHashes: approved,
            rootDER: rootDER,
            now: now
        ))

        // 9. Reservation with "privacy_app_attest_bundle": null is rejected
        let recKey = try RelayBlindKeyRecord.make(
            identityKey: idKey, encryptionKey: Curve25519.KeyAgreement.PrivateKey(),
            models: ["model-a"], maxEncryptedRequestBytes: 1 << 20,
            notBeforeUnix: enrolledAt, expiresAtUnix: enrolledAt + 300,
            endpointFamilies: ["chat_completions", "messages", "responses"]
        )
        let reqInput = try ConsumePrivacyBuyer.requestMetadata(
            Data("{\"model\":\"model-a\",\"input\":\"x\",\"max_output_tokens\":32}".utf8),
            family: "responses", streaming: false
        )
        let keyAtt = PrivacyKeyAttestation(
            version: PrivacyClassConstants.keyAttestationVersion,
            keyRecordDigest: recKey.keyRecordDigest, privacyClass: PrivacyClassConstants.v1,
            assurance: PrivacyClassConstants.assurance, binaryVersion: binaryVersion,
            codeCDHash: cdhash, notBeforeUnix: enrolledAt, expiresAtUnix: enrolledAt + 300
        )
        let dirEntry: [String: Any] = [
            "identity_public_key": idB64,
            "fingerprint": RelayBlindBase64URL.encode(recKey.identityFingerprint),
            "se_public_key_fingerprint": seFingerprint,
            "revoked": false,
        ]
        let dir = ConsumePrivacyBuyer.Directory(issuedAt: enrolledAt, expiresAt: enrolledAt + 300, entries: [dirEntry])
        let nullBundleReservation: [String: Any] = [
            "version": PrivacyClassConstants.reservationVersion,
            "provider_binding": RelayBlindBase64URL.encode(Data(repeating: 1, count: 32)),
            "buyer_binding": RelayBlindBase64URL.encode(Data(repeating: 2, count: 32)),
            "key_record_digest": recKey.keyRecordDigest, "key_record": recKey.wireObject, "kid": recKey.kid,
            "endpoint_family": "responses", "model": "model-a", "provider_model": "model-a", "stream": false,
            "max_encrypted_request_bytes": recKey.maxEncryptedRequestBytes,
            "max_output_tokens": reqInput.outputCap, "input_token_upper_bound": reqInput.inputCap,
            "reservation_token_cap": reqInput.inputCap + reqInput.outputCap,
            "expires_at_unix": enrolledAt + 60, "cache_policy": "no-store", "failover_policy": "disabled",
            "privacy_class": PrivacyClassConstants.v1, "privacy_assurance": "code_bound_attested",
            "privacy_key_attestation": keyAtt.wireObject,
            "privacy_key_attestation_signature": RelayBlindBase64URL.encode(try keyAtt.sign(identityKey: idKey)),
            "privacy_posture_verified_at_unix": enrolledAt,
            "privacy_app_attest_bundle": NSNull(),
        ]
        XCTAssertThrowsError(try ConsumePrivacyBuyer.verifyReservation(
            json(nullBundleReservation), input: reqInput, family: "responses", stream: false,
            assurance: "code_bound_attested", directory: dir, now: now,
            approvedCDHashes: approved, expectedAppAttestTeamID: teamID, appAttestRootDER: rootDER
        ))
    }

    // MARK: - Minimal DER & CBOR Test Builders

    private func testDERTLV(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        let n = content.count
        if n < 0x80 {
            out.append(UInt8(n))
        } else if n < 0x100 {
            out.append(0x81)
            out.append(UInt8(n))
        } else {
            out.append(0x82)
            out.append(UInt8((n >> 8) & 0xff))
            out.append(UInt8(n & 0xff))
        }
        out.append(content)
        return out
    }

    private func testDERSequence(_ items: [Data]) -> Data {
        var body = Data()
        for item in items { body.append(item) }
        return testDERTLV(0x30, body)
    }

    private func testDEROID(_ bytes: [UInt8]) -> Data { testDERTLV(0x06, Data(bytes)) }
    private func testDEROctetString(_ data: Data) -> Data { testDERTLV(0x04, data) }
    private func testDERBitString(_ data: Data, unusedBits: UInt8 = 0) -> Data {
        testDERTLV(0x03, Data([unusedBits]) + data)
    }
    private func testDERName(cn: String) -> Data {
        let attr = testDERSequence([testDEROID([0x55, 0x04, 0x03]), testDERTLV(0x0c, Data(cn.utf8))])
        return testDERSequence([testDERTLV(0x31, attr)])
    }
    private func testDERUTCTime(_ unix: Int64) -> Data {
        let df = DateFormatter()
        df.calendar = Calendar(identifier: .gregorian)
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "yyMMddHHmmss'Z'"
        let str = df.string(from: Date(timeIntervalSince1970: TimeInterval(unix)))
        return testDERTLV(0x17, Data(str.utf8))
    }
    private func testSignCert(
        serial: UInt8, issuerCN: String, subjectCN: String,
        notBefore: Int64, notAfter: Int64, subjectPub: P256.Signing.PublicKey,
        extensions: [Data], signer: P256.Signing.PrivateKey
    ) throws -> Data {
        let algID = testDERSequence([testDEROID([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02])])
        let spki = testDERSequence([
            testDERSequence([
                testDEROID([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]),
                testDEROID([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]),
            ]),
            testDERBitString(subjectPub.x963Representation),
        ])
        let tbs = testDERSequence([
            testDERTLV(0xA0, testDERTLV(0x02, Data([0x02]))),
            testDERTLV(0x02, Data([serial])),
            algID,
            testDERName(cn: issuerCN),
            testDERSequence([testDERUTCTime(notBefore), testDERUTCTime(notAfter)]),
            testDERName(cn: subjectCN),
            spki,
            testDERTLV(0xA3, testDERSequence(extensions)),
        ])
        let sig = try signer.signature(for: tbs).derRepresentation
        return testDERSequence([tbs, algID, testDERBitString(sig)])
    }

    private func testCBORHead(_ major: UInt8, _ arg: UInt64) -> Data {
        let prefix = major << 5
        if arg < 24 { return Data([prefix | UInt8(arg)]) }
        if arg <= 0xff { return Data([prefix | 24, UInt8(arg)]) }
        if arg <= 0xffff { return Data([prefix | 25, UInt8((arg >> 8) & 0xff), UInt8(arg & 0xff)]) }
        return Data([prefix | 26, UInt8((arg >> 24) & 0xff), UInt8((arg >> 16) & 0xff), UInt8((arg >> 8) & 0xff), UInt8(arg & 0xff)])
    }
    private func testCBORUint(_ u: UInt64) -> Data { testCBORHead(0, u) }
    private func testCBORNeg(_ n: Int64) -> Data { testCBORHead(1, UInt64(-1 - n)) }
    private func testCBORBytes(_ d: Data) -> Data { testCBORHead(2, UInt64(d.count)) + d }
    private func testCBORText(_ s: String) -> Data { let d = Data(s.utf8); return testCBORHead(3, UInt64(d.count)) + d }
    private func testCBORArray(_ items: [Data]) -> Data {
        var out = testCBORHead(4, UInt64(items.count))
        for item in items { out.append(item) }
        return out
    }
    private func testCBORMap(_ pairs: [(Data, Data)]) -> Data {
        var out = testCBORHead(5, UInt64(pairs.count))
        for (k, v) in pairs { out.append(k); out.append(v) }
        return out
    }
}
