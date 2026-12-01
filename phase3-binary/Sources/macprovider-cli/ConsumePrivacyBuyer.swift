import CryptoKit
import Foundation
import MacProviderCore
import Security

/// No predispatch error permits falling back to plaintext. Once the encrypted
/// inference POST is attempted, uncertainty must never cause resubmission.
enum ConsumePrivacyBuyerError: Error, Equatable {
    case preDispatch(code: String)
    case doNotResubmit(code: String)
}

/// Buyer orchestration for the SPEC-041/049 protocol. Request AAD, signed key
/// framing and response key/frame derivation are shared with the provider.
/// As in relay-blind-client, no plaintext is released before the authenticated
/// final frame and the relay's bounded clear usage/disclosures agree.
struct ConsumePrivacyBuyer: Sendable {
    static let maximumResponseBytes = 2 << 20
    let directoryPublicKey: String
    var requiredAssurance: String? = "code_bound_attested"
    var approvedCDHashList: ApprovedCDHashList? = nil
    var expectedAppAttestTeamID: String? = nil
    /// Overrides the compiled Apple App Attestation Root CA DER in unit tests.
    var appAttestRootDER: Data? = nil
    var directoryLogStatePath: String? = nil

    private var assurance: String { requiredAssurance ?? "code_bound_attested" }

    func forward(_ request: ConsumeUpstreamRequest, family: String) async throws -> ConsumeUpstreamResponse {
        var attemptedInference = false
        do {
            guard requiredAssurance == nil || requiredAssurance == "code_bound_attested",
                  ["chat_completions", "responses", "messages"].contains(family),
                  request.body.count > 0, request.body.count <= RelayBlindEnvelope.maxCiphertextBytes,
                  let base = URL(string: request.origin), base.scheme == "https",
                  base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
                  base.host != nil, base.path.isEmpty || base.path == "/",
                  !request.bearerToken.isEmpty,
                  !request.bearerToken.contains(where: { $0.isWhitespace || $0.isNewline }) else {
                throw invalid("local_privacy_configuration_invalid")
            }
            let pinnedKey = try Curve25519.Signing.PublicKey(
                rawRepresentation: RelayBlindBase64URL.decode(directoryPublicKey, exactCount: 32)
            )
            let input = try Self.requestMetadata(request.body, family: family, streaming: request.streaming)
            let unservedTools = Self.unservedToolsDisclosure(family: family, originalBody: request.body)
            guard (unservedTools?.utf8.count ?? 0) <= 4096 else {
                throw invalid("local_privacy_tool_disclosure_too_large")
            }
            let network = ConsumePrivacyHTTP()
            let directoryResponse = try await network.exchange(
                url: base.appendingPathComponent("v1/privacy-class/directory"), method: "GET",
                bearer: request.bearerToken, body: nil, headers: [:], cancellation: request.cancellation,
                limit: 1 << 20
            )
            guard directoryResponse.response.statusCode == 200 else { throw invalid("local_privacy_directory_unavailable") }
            let directory = try Self.verifyDirectory(directoryResponse.data, publicKey: pinnedKey, now: Date())
            let logRootHeader = directoryResponse.response.value(forHTTPHeaderField: "X-MacProvider-Privacy-Directory-Root-Hash")
            let logIndexHeader = directoryResponse.response.value(forHTTPHeaderField: "X-MacProvider-Privacy-Directory-Log-Index")
            if logRootHeader != nil || logIndexHeader != nil || directoryLogStatePath != nil {
                var previousHead: DirectoryLogHead? = nil
                if let statePath = directoryLogStatePath, FileManager.default.fileExists(atPath: statePath) {
                    let prevData = try Data(contentsOf: URL(fileURLWithPath: statePath))
                    previousHead = try Self.parseDirectoryLogHead(prevData)
                }
                var logURL = base.appendingPathComponent("v1/privacy-class/directory/log")
                if let previousHead, var comps = URLComponents(url: logURL, resolvingAgainstBaseURL: false) {
                    comps.queryItems = [URLQueryItem(name: "from_size", value: String(previousHead.treeSize))]
                    if let resolved = comps.url { logURL = resolved }
                }
                let logResponse = try await network.exchange(
                    url: logURL, method: "GET", bearer: request.bearerToken, body: nil, headers: [:],
                    cancellation: request.cancellation, limit: 2 << 20
                )
                guard logResponse.response.statusCode == 200 else { throw invalid("local_privacy_directory_log_unavailable") }
                let newHead = try Self.verifyDirectoryLog(logResponse.data, envelopeBytes: directoryResponse.data, previousHead: previousHead)
                if let logRootHeader, !logRootHeader.isEmpty, logRootHeader != newHead.rootHash {
                    throw invalid("local_privacy_directory_log_root_mismatch")
                }
                if let statePath = directoryLogStatePath {
                    let encodedHead = try Self.encodeDirectoryLogHead(newHead)
                    try encodedHead.write(to: URL(fileURLWithPath: statePath), options: .atomic)
                }
            }
            var paddedRequest = try PrivacyPayloadPadding.padRequest(request.body, maxBytes: RelayBlindEnvelope.maxCiphertextBytes)
            defer { paddedRequest.resetBytes(in: 0..<paddedRequest.count) }
            var reservationBody: [String: Any] = [
                "endpoint_family": family, "model": input.model, "stream": request.streaming,
                "max_output_tokens": input.outputCap, "input_token_upper_bound": input.inputCap,
                "encrypted_request_bytes": paddedRequest.count,
            ]
            if !input.requires.isEmpty { reservationBody["requires"] = input.requires }
            var reservationHeaders = Self.privacyHeaders
            if let requiredAssurance { reservationHeaders["X-MacProvider-Privacy-Assurance-Required"] = requiredAssurance }
            let reserved = try await network.exchange(
                url: base.appendingPathComponent("v1/relay-blind/route-reservations"), method: "POST",
                bearer: request.bearerToken, body: try Self.encode(reservationBody),
                headers: reservationHeaders, cancellation: request.cancellation, limit: 1 << 20
            )
            guard reserved.response.statusCode == 200 else { throw invalid("local_privacy_reservation_unavailable") }
            let reservation = try Self.verifyReservation(
                reserved.data, input: input, family: family, stream: request.streaming,
                assurance: assurance, directory: directory, now: Date(),
                approvedCDHashes: approvedCDHashList, expectedAppAttestTeamID: expectedAppAttestTeamID,
                appAttestRootDER: appAttestRootDER
            )
            let privateKey = Curve25519.KeyAgreement.PrivateKey()
            let secret = try privateKey.sharedSecretFromKeyAgreement(
                with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: reservation.key.publicKey)
            )
            var shared = secret.withUnsafeBytes { Data($0) }
            defer { shared.resetBytes(in: 0..<shared.count) }
            guard shared.contains(where: { $0 != 0 }) else { throw invalid("local_privacy_key_rejected") }
            let requestID = "req_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            // CryptoKit supplies fresh cryptographic entropy for both ephemeral
            // material and the independent request replay nonce.
            var replayNonce = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            defer { replayNonce.resetBytes(in: 0..<replayNonce.count) }
            var envelope: [String: Any] = [
                "version": RelayBlindEnvelope.version, "mode": RelayBlindEnvelope.mode,
                "endpoint_family": family, "model": input.model,
                "provider_model": reservation.providerModel, "stream": request.streaming,
                "request_id": requestID, "max_output_tokens": input.outputCap,
                "input_token_upper_bound": input.inputCap,
                "reservation_token_cap": input.inputCap + input.outputCap,
                "provider_binding": reservation.providerBinding, "buyer_binding": reservation.buyerBinding,
                "key_record_digest": reservation.key.keyRecordDigest, "kid": reservation.key.kid,
                "buyer_ephemeral_public_key": RelayBlindBase64URL.encode(privateKey.publicKey.rawRepresentation),
                "request_replay_nonce": RelayBlindBase64URL.encode(replayNonce),
                "issued_at_unix": Int64(Date().timeIntervalSince1970),
                "algorithm": RelayBlindKeyRecord.algorithm,
                "ciphertext": RelayBlindBase64URL.encode(Data([0])),
                "tag": RelayBlindBase64URL.encode(Data(repeating: 0, count: 16)),
            ]
            if !input.requires.isEmpty { envelope["requires"] = input.requires }
            let parsed = try RelayBlindEnvelope.parse(
                String(decoding: Self.encode(envelope), as: UTF8.self), nowUnix: Int64(Date().timeIntervalSince1970)
            )
            let aad = parsed.aad
            let requestCipher = try parsed.requestCipher(sharedSecret: secret)
            var nonce = requestCipher.nonce
            defer { nonce.resetBytes(in: 0..<nonce.count) }
            let sealed = try AES.GCM.seal(paddedRequest, using: requestCipher.key, nonce: AES.GCM.Nonce(data: nonce), authenticating: aad)
            envelope["ciphertext"] = RelayBlindBase64URL.encode(sealed.ciphertext)
            envelope["tag"] = RelayBlindBase64URL.encode(sealed.tag)
            let encryptedBody = try Self.encode(envelope)
            // Digest exactly the transmitted JSON bytes, never a re-serialization.
            let digest = RelayBlindBase64URL.encode(Data(SHA256.hash(data: encryptedBody)))
            let responseKeys = try PrivacyResponseSealer.derive(sharedSecret: secret, aad: aad)
            guard !Task.isCancelled, request.cancellation?.isCancelled() != true else {
                throw invalid("local_privacy_cancelled")
            }
            let endpoint = family == "chat_completions" ? "chat/completions" : family
            var headers = Self.privacyHeaders
            headers["X-Request-ID"] = requestID
            headers["Accept"] = request.streaming ? "text/event-stream" : "application/json"
            attemptedInference = true
            let response = try await network.exchange(
                url: base.appendingPathComponent("v1/" + endpoint), method: "POST",
                bearer: request.bearerToken, body: encryptedBody, headers: headers,
                cancellation: request.cancellation, limit: Self.maximumResponseBytes
            )
            guard (200..<300).contains(response.response.statusCode) else {
                throw invalid("local_privacy_inference_failed")
            }
            try Self.verifyResponseHeaders(response.response, assurance: assurance)
            let opened = try Self.openResponse(
                response.data, streaming: request.streaming, responseKey: responseKeys.key,
                noncePrefix: responseKeys.noncePrefix, digest: digest, kid: reservation.key.kid,
                requestID: requestID, model: input.model, inputCap: input.inputCap,
                outputCap: input.outputCap, assurance: assurance
            )
            var verifiedHeaders = [
                ("content-type", request.streaming ? "text/event-stream" : "application/json"),
                ("cache-control", "no-store"),
                ("x-macprovider-privacy-class", PrivacyClassConstants.v1),
                ("x-macprovider-privacy-assurance", assurance),
                ("x-macprovider-response-encryption", PrivacyClassConstants.responseEncryption),
                ("x-macprovider-requested-privacy-mode", "relay_blind_required"),
                ("x-macprovider-effective-privacy-outcome", "relay_blind_satisfied"),
                ("x-macprovider-privacy-mode", "relay_blind_required"),
                ("x-macprovider-privacy-mode-disclosure", "content_hidden_from_network_relays; serving_provider_runtime_reads_plaintext; metadata_visible_to_relays"),
            ]
            if let unservedTools {
                verifiedHeaders.append(("x-malibu-unserved-tools", unservedTools))
            }
            return ConsumeUpstreamResponse(statusCode: response.response.statusCode, headers: verifiedHeaders,
                                           body: opened.body, verifiedUsage: opened.usage)
        } catch {
            // Never expose remote error bodies, crypto errors, content, or keys.
            if attemptedInference { throw ConsumePrivacyBuyerError.doNotResubmit(code: "local_privacy_do_not_resubmit") }
            if let classified = error as? ConsumePrivacyBuyerError { throw classified }
            throw invalid("local_privacy_pre_dispatch_rejected")
        }
    }

    private static let privacyHeaders = [
        "X-MacProvider-Privacy-Class": PrivacyClassConstants.v1,
        "X-MacProvider-Privacy-Mode": "relay_blind_required",
    ]

    /// Derived locally only after response authentication; never part of an upstream request.
    static func unservedToolsDisclosure(family: String, originalBody: Data) -> String? {
        guard family == "responses" else { return nil }
        let types = LocalResponsesAdapter.unservedToolTypes(in: originalBody)
        return types.isEmpty ? nil : types.joined(separator: ",")
    }

    private func invalid(_ code: String) -> ConsumePrivacyBuyerError { .preDispatch(code: code) }

    struct RequestMetadata {
        let model: String
        let outputCap: UInt64
        let inputCap: UInt64
        let requires: [String]
    }

    static func requestMetadata(_ data: Data, family: String, streaming: Bool) throws -> RequestMetadata {
        let object = try object(data)
        let model = try string(object, "model")
        try RelayBlindValidation.printableASCII(model, maxBytes: 128)
        if let value = object["stream"] {
            guard let stream = value as? NSNumber, CFGetTypeID(stream) == CFBooleanGetTypeID(),
                  stream.boolValue == streaming else { throw PrivacyClassError.invalidMaterial }
        } else if streaming { throw PrivacyClassError.invalidMaterial }
        let field = family == "responses" ? "max_output_tokens" : "max_tokens"
        let output: UInt64
        if let cap = object[field] {
            guard let parsed = RelayBlindStrictJSON.uint64(cap), parsed > 0 else { throw PrivacyClassError.invalidMaterial }
            output = parsed
        } else if family == "chat_completions", let cap = object["max_completion_tokens"] {
            guard let parsed = RelayBlindStrictJSON.uint64(cap), parsed > 0 else { throw PrivacyClassError.invalidMaterial }
            output = parsed
        } else {
            // The provider bounds an omitted Chat/Responses cap to this
            // envelope cap; the original encrypted body stays byte-identical.
            output = 4096
        }
        let input = UInt64(data.count) + 4096
        guard output <= UInt64(Int32.max), input + output <= UInt64(Int32.max) else { throw PrivacyClassError.invalidMaterial }
        var required: [String] = []
        if let format = object["response_format"] as? [String: Any], format["type"] as? String == "json_schema",
           let schema = format["json_schema"] as? [String: Any], schema["strict"] as? Bool != true {
            required = [RelayBlindEnvelope.capabilityJSONSchemaNonStrict]
        }
        if family == "responses", let text = object["text"] as? [String: Any],
           let format = text["format"] as? [String: Any], format["type"] as? String == "json_schema",
           format["strict"] as? Bool != true {
            required = [RelayBlindEnvelope.capabilityJSONSchemaNonStrict]
        }
        return RequestMetadata(model: model, outputCap: output, inputCap: input, requires: required)
    }

    struct Directory {
        let issuedAt: Int64
        let expiresAt: Int64
        let entries: [[String: Any]]
    }

    static func verifyDirectory(_ raw: Data, publicKey: Curve25519.Signing.PublicKey, now: Date) throws -> Directory {
        let envelope = try object(raw, keys: ["version", "key_id", "payload", "signature"])
        guard try string(envelope, "version") == "privacy-identity-directory-envelope-v1",
              try string(envelope, "key_id") == fingerprint(publicKey.rawRepresentation) else { throw PrivacyClassError.invalidMaterial }
        let payload = try RelayBlindBase64URL.decode(string(envelope, "payload"))
        let signature = try RelayBlindBase64URL.decode(string(envelope, "signature"), exactCount: 64)
        var framed = Data()
        framed.appendFramed(Data("macprovider/spec049/identity-directory/v1".utf8))
        framed.appendFramed(payload)
        guard publicKey.isValidSignature(signature, for: framed) else { throw PrivacyClassError.invalidMaterial }
        let directory = try object(payload, keys: ["version", "privacy_class", "issued_at_unix", "expires_at_unix", "entries"])
        let issued = try signed(directory, "issued_at_unix"), expires = try signed(directory, "expires_at_unix")
        let clock = Int64(now.timeIntervalSince1970)
        guard try string(directory, "version") == "privacy-identity-directory-v1",
              try string(directory, "privacy_class") == PrivacyClassConstants.v1,
              issued >= 0, expires > issued, expires - issued >= 60, expires - issued <= 3600,
              issued <= clock + 60, expires > clock,
              let entries = directory["entries"] as? [[String: Any]], entries.count <= 4096 else { throw PrivacyClassError.invalidMaterial }
        var previous = ""
        for entry in entries {
            try exact(entry, ["identity_public_key", "fingerprint", "se_public_key_fingerprint", "source", "enrolled_at_unix", "revoked"])
            let identity = try RelayBlindBase64URL.decode(string(entry, "identity_public_key"), exactCount: 32)
            let current = try string(entry, "fingerprint")
            _ = try RelayBlindBase64URL.decode(string(entry, "se_public_key_fingerprint"), exactCount: 32)
            guard current == fingerprint(identity), current > previous,
                  try string(entry, "source") == "enrolled",
                  try signed(entry, "enrolled_at_unix") >= 0,
                  let flag = entry["revoked"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw PrivacyClassError.invalidMaterial }
            previous = current
        }
        return Directory(issuedAt: issued, expiresAt: expires, entries: entries)
    }

    struct Reservation {
        let key: RelayBlindKeyRecord
        let providerBinding: String
        let buyerBinding: String
        let providerModel: String
    }

    static func verifyReservation(_ raw: Data, input: RequestMetadata, family: String, stream: Bool,
                                  assurance: String, directory: Directory, now: Date,
                                  approvedCDHashes: ApprovedCDHashList? = nil,
                                  expectedAppAttestTeamID: String? = nil,
                                  appAttestRootDER: Data? = nil) throws -> Reservation {
        let baseExpected: Set<String> = ["version", "provider_binding", "buyer_binding", "key_record_digest", "key_record", "kid",
            "endpoint_family", "model", "provider_model", "stream", "max_encrypted_request_bytes", "max_output_tokens",
            "input_token_upper_bound", "reservation_token_cap", "expires_at_unix", "cache_policy", "failover_policy",
            "privacy_class", "privacy_assurance", "privacy_key_attestation", "privacy_key_attestation_signature", "privacy_posture_verified_at_unix"]
        let reservation = try object(raw)
        var expected = baseExpected
        if reservation["privacy_app_attest_bundle"] != nil {
            expected.insert("privacy_app_attest_bundle")
        }
        try exact(reservation, expected)
        let clock = Int64(now.timeIntervalSince1970)
        guard try string(reservation, "version") == PrivacyClassConstants.reservationVersion,
              try string(reservation, "endpoint_family") == family,
              try string(reservation, "model") == input.model,
              try boolean(reservation, "stream") == stream,
              try unsigned(reservation, "max_output_tokens") == input.outputCap,
              try unsigned(reservation, "input_token_upper_bound") == input.inputCap,
              try unsigned(reservation, "reservation_token_cap") == input.inputCap + input.outputCap,
              try string(reservation, "cache_policy") == "no-store",
              try string(reservation, "failover_policy") == "disabled",
              try string(reservation, "privacy_class") == PrivacyClassConstants.v1,
              try string(reservation, "privacy_assurance") == assurance,
              try signed(reservation, "privacy_posture_verified_at_unix") > 0,
              try signed(reservation, "expires_at_unix") > clock,
              directory.expiresAt > clock,
              let record = reservation["key_record"] as? [String: Any] else { throw PrivacyClassError.invalidMaterial }
        try exact(record, ["alg", "public_key", "identity_fingerprint", "models", "max_encrypted_request_bytes", "endpoint_families",
                           "signature_algorithm", "not_before_unix", "expires_at_unix", "kid", "key_record_digest", "signature"])
        let fingerprint = try string(record, "identity_fingerprint")
        guard let entry = directory.entries.first(where: { $0["fingerprint"] as? String == fingerprint }),
              try !boolean(entry, "revoked"),
              let models = record["models"] as? [String], let families = record["endpoint_families"] as? [String],
              try RelayBlindValidation.canonicalModels(models) == models, models.contains(input.model),
              !families.isEmpty, families == families.sorted(), Set(families).count == families.count,
              Set(families).isSubset(of: ["chat_completions", "responses", "messages"]), families.contains(family),
              try string(record, "alg") == RelayBlindKeyRecord.algorithm,
              try string(record, "signature_algorithm") == RelayBlindKeyRecord.signatureAlgorithm else { throw PrivacyClassError.invalidMaterial }
        let notBefore = try signed(record, "not_before_unix"), expires = try signed(record, "expires_at_unix")
        let capacity = try unsigned(record, "max_encrypted_request_bytes")
        guard notBefore >= 0, notBefore <= clock + 60, expires > clock, expires > notBefore, expires - notBefore <= 3600,
              try signed(reservation, "expires_at_unix") <= expires,
              capacity > 0, capacity <= UInt64(RelayBlindEnvelope.maxCiphertextBytes),
              try unsigned(reservation, "max_encrypted_request_bytes") <= capacity,
              try unsigned(reservation, "max_encrypted_request_bytes") >= input.inputCap - 4096 else { throw PrivacyClassError.invalidMaterial }
        let key = RelayBlindKeyRecord(
            publicKey: try RelayBlindBase64URL.decode(string(record, "public_key"), exactCount: 32),
            identityFingerprint: try RelayBlindBase64URL.decode(fingerprint, exactCount: 32), models: models,
            maxEncryptedRequestBytes: capacity, endpointFamilies: families, notBeforeUnix: notBefore, expiresAtUnix: expires,
            kid: try string(record, "kid"), keyRecordDigest: try string(record, "key_record_digest"),
            signature: try RelayBlindBase64URL.decode(string(record, "signature"), exactCount: 64)
        )
        let immutable = RelayBlindFraming.keyRecordImmutable(publicKey: key.publicKey, identityFingerprint: key.identityFingerprint,
            models: key.models, maxEncryptedRequestBytes: key.maxEncryptedRequestBytes, endpointFamilies: families)
        var signedRecord = immutable
        signedRecord.appendSigned64(notBefore); signedRecord.appendSigned64(expires)
        let identity = try Curve25519.Signing.PublicKey(rawRepresentation: RelayBlindBase64URL.decode(string(entry, "identity_public_key"), exactCount: 32))
        guard key.kid == RelayBlindBase64URL.encode(Data(SHA256.hash(data: immutable).prefix(16))),
              key.keyRecordDigest == Self.fingerprint(signedRecord),
              try string(reservation, "kid") == key.kid,
              try string(reservation, "key_record_digest") == key.keyRecordDigest,
              identity.isValidSignature(key.signature, for: signedRecord),
              let attested = reservation["privacy_key_attestation"] as? [String: Any] else { throw PrivacyClassError.invalidMaterial }
        try exact(attested, ["version", "key_record_digest", "privacy_class", "assurance", "binary_version", "code_cdhash", "not_before_unix", "expires_at_unix"])
        let attestation = PrivacyKeyAttestation(version: try string(attested, "version"), keyRecordDigest: try string(attested, "key_record_digest"),
            privacyClass: try string(attested, "privacy_class"), assurance: try string(attested, "assurance"),
            binaryVersion: try string(attested, "binary_version"), codeCDHash: try string(attested, "code_cdhash"),
            notBeforeUnix: try signed(attested, "not_before_unix"), expiresAtUnix: try signed(attested, "expires_at_unix"))
        let signature = try RelayBlindBase64URL.decode(string(reservation, "privacy_key_attestation_signature"), exactCount: 64)
        guard attestation.privacyClass == PrivacyClassConstants.v1, attestation.assurance == PrivacyClassConstants.assurance,
              attestation.keyRecordDigest == key.keyRecordDigest, attestation.notBeforeUnix == notBefore, attestation.expiresAtUnix == expires,
              identity.isValidSignature(signature, for: try attestation.framing()) else { throw PrivacyClassError.invalidMaterial }
        if let approvedCDHashes, !approvedCDHashes.containsCDHash(attestation.codeCDHash, binaryVersion: attestation.binaryVersion) {
            throw PrivacyClassError.invalidMaterial
        }
        if let bundleObject = reservation["privacy_app_attest_bundle"] as? [String: Any] {
            try Self.verifyAppAttestBundle(
                bundleObject,
                expectedIdentityPublicKey: try string(entry, "identity_public_key"),
                expectedKeyRecordDigest: key.keyRecordDigest,
                expectedCodeCDHash: attestation.codeCDHash,
                expectedBinaryVersion: attestation.binaryVersion,
                expectedTeamID: expectedAppAttestTeamID,
                approvedCDHashes: approvedCDHashes,
                rootDER: appAttestRootDER,
                now: now
            )
        } else if expectedAppAttestTeamID != nil || appAttestRootDER != nil {
            throw PrivacyClassError.invalidMaterial
        }
        let providerBinding = try string(reservation, "provider_binding"), buyerBinding = try string(reservation, "buyer_binding")
        _ = try RelayBlindBase64URL.decode(providerBinding, exactCount: 32)
        _ = try RelayBlindBase64URL.decode(buyerBinding, exactCount: 32)
        let providerModel = try string(reservation, "provider_model")
        try RelayBlindValidation.printableASCII(providerModel, maxBytes: 128)
        return Reservation(key: key, providerBinding: providerBinding, buyerBinding: buyerBinding, providerModel: providerModel)
    }

    private static func verifyResponseHeaders(_ response: HTTPURLResponse, assurance: String) throws {
        for (name, wanted) in [
            "X-MacProvider-Requested-Privacy-Mode": "relay_blind_required",
            "X-MacProvider-Effective-Privacy-Outcome": "relay_blind_satisfied",
            "X-MacProvider-Privacy-Class": PrivacyClassConstants.v1,
            "X-MacProvider-Privacy-Assurance": assurance,
            "X-MacProvider-Response-Encryption": PrivacyClassConstants.responseEncryption,
        ] {
            // Foundation joins duplicate response values with a comma; exact
            // comparison refuses duplicates as well as a changed value.
            guard response.value(forHTTPHeaderField: name) == wanted else { throw PrivacyClassError.invalidMaterial }
        }
    }

    static func openResponse(_ raw: Data, streaming: Bool, responseKey: SymmetricKey, noncePrefix: Data,
                             digest: String, kid: String, requestID: String, model: String,
                             inputCap: UInt64, outputCap: UInt64, assurance: String) throws -> (body: Data, usage: Data) {
        guard raw.count <= maximumResponseBytes, noncePrefix.count == 4 else { throw PrivacyClassError.invalidMaterial }
        var frames: [[String: Any]] = []
        var usage: [String: Any]?
        if streaming {
            guard let text = String(data: raw, encoding: .utf8) else { throw PrivacyClassError.invalidMaterial }
            var done = false, final = false
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = line.last == "\r" ? line.dropLast() : line[...]
                if line.isEmpty { continue }
                guard !done, line.hasPrefix("data:") else { throw PrivacyClassError.invalidMaterial }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" {
                    guard final, usage != nil else { throw PrivacyClassError.invalidMaterial }
                    done = true; continue
                }
                let event = try object(Data(payload.utf8))
                if event["object"] as? String == PrivacyClassConstants.frameObject {
                    guard !final, usage == nil else { throw PrivacyClassError.invalidMaterial }
                    final = try boolean(event, "final")
                    frames.append(event)
                } else {
                    try exact(event, ["object", "model", "choices", "usage"])
                    guard final, usage == nil, event["object"] as? String == "chat.completion.chunk",
                          event["model"] as? String == model,
                          let choices = event["choices"] as? [Any], choices.isEmpty,
                          let value = event["usage"] as? [String: Any] else { throw PrivacyClassError.invalidMaterial }
                    usage = value
                }
            }
            guard done else { throw PrivacyClassError.invalidMaterial }
        } else {
            let response = try object(raw, keys: ["object", "version", "frames", "usage"])
            guard response["object"] as? String == PrivacyClassConstants.responseObject,
                  response["version"] as? String == PrivacyClassConstants.responseVersion,
                  let values = response["frames"] as? [[String: Any]],
                  let value = response["usage"] as? [String: Any] else { throw PrivacyClassError.invalidMaterial }
            frames = values; usage = value
        }
        guard !frames.isEmpty, frames.count < 1 << 20, let usage else { throw PrivacyClassError.invalidMaterial }
        var plaintext = Data(), finalPayload: Data?
        defer { if finalPayload != nil { finalPayload!.resetBytes(in: 0..<finalPayload!.count) } }
        do {
            for (index, frame) in frames.enumerated() {
                try exact(frame, ["object", "version", "seq", "final", "ciphertext"])
                let final = try boolean(frame, "final")
                guard frame["object"] as? String == PrivacyClassConstants.frameObject,
                      frame["version"] as? String == PrivacyClassConstants.responseVersion,
                      try unsigned(frame, "seq") == UInt64(index), final == (index == frames.count - 1) else { throw PrivacyClassError.invalidMaterial }
                let ciphertext = try RelayBlindBase64URL.decode(string(frame, "ciphertext"))
                guard ciphertext.count >= 16, ciphertext.count <= RelayBlindEnvelope.maxCiphertextBytes + 16 else { throw PrivacyClassError.invalidMaterial }
                var nonce = noncePrefix; nonce.appendUnsigned64(UInt64(index))
                let sealed = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16))
                var rawOpened = try AES.GCM.open(sealed, using: responseKey, authenticating: PrivacyResponseSealer.frameAAD(
                    envelopeDigest: digest, kid: kid, requestID: requestID, stream: streaming, seq: UInt64(index), final: final))
                defer { rawOpened.resetBytes(in: 0..<rawOpened.count) }
                var opened = try PrivacyPayloadPadding.unpadResponse(rawOpened)
                defer { opened.resetBytes(in: 0..<opened.count) }
                guard plaintext.count <= maximumResponseBytes - raw.count - opened.count else { throw PrivacyClassError.invalidMaterial }
                if final { finalPayload = opened } else { plaintext.append(opened) }
            }
            guard let finalPayload else { throw PrivacyClassError.invalidMaterial }
            let final = try object(finalPayload, keys: ["version", "status", "prompt_tokens", "completion_tokens"])
            guard finalPayload.count <= 4096, final["version"] as? String == PrivacyClassConstants.finalVersion,
                  final["status"] as? String == "complete" else { throw PrivacyClassError.invalidMaterial }
            let finalPrompt = try signed(final, "prompt_tokens"), finalCompletion = try signed(final, "completion_tokens")
            guard finalPrompt >= 0, finalCompletion >= 0 else { throw PrivacyClassError.invalidMaterial }
            let prompt = min(UInt64(finalPrompt), inputCap), completion = min(UInt64(finalCompletion), outputCap)
            guard try unsigned(usage, "prompt_tokens") == prompt, try unsigned(usage, "completion_tokens") == completion,
                  try unsigned(usage, "total_tokens") == prompt + completion else { throw PrivacyClassError.invalidMaterial }
            try verifyDisclosure(usage, assurance: assurance)
            return (plaintext, try encode(usage))
        } catch {
            plaintext.resetBytes(in: 0..<plaintext.count)
            throw error
        }
    }

    private static func verifyDisclosure(_ usage: [String: Any], assurance: String) throws {
        guard let meta = usage["macprovider"] as? [String: Any],
              meta["requested_privacy_mode"] as? String == "relay_blind_required",
              meta["effective_privacy_outcome"] as? String == "relay_blind_satisfied",
              meta["scope"] as? String == "request_content_hidden_from_relays; provider_reads_request; responses_visible_to_relays",
              let settlement = meta["settlement"] as? [String: Any],
              settlement["verified_model_settlement"] as? String == "unavailable_for_relay_blind_request",
              settlement["usage_settlement"] as? String == "standard_usage_settlement_and_clear_cap_enforcement_still_apply",
              let privacy = meta["privacy"] as? [String: Any] else { throw PrivacyClassError.invalidMaterial }
        try exact(privacy, ["class", "assurance", "scope", "protects", "does_not_protect", "residual_risks", "posture_verified_at_unix"])
        let disclosure = ConsumePrivacyDisclosure(assurance: assurance)
        guard privacy["class"] as? String == PrivacyClassConstants.v1, privacy["assurance"] as? String == assurance,
              privacy["scope"] as? String == disclosure.scope,
              privacy["protects"] as? [String] == disclosure.protects,
              privacy["does_not_protect"] as? [String] == disclosure.doesNotProtect,
              privacy["residual_risks"] as? [String] == disclosure.residualRisks,
              try signed(privacy, "posture_verified_at_unix") > 0 else { throw PrivacyClassError.invalidMaterial }
    }

    private static func object(_ raw: Data, keys: Set<String>? = nil) throws -> [String: Any] {
        guard let text = String(data: raw, encoding: .utf8) else { throw PrivacyClassError.invalidMaterial }
        _ = try StrictJSONParser.parse(text, maxDepth: 128)
        guard let result = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else { throw PrivacyClassError.invalidMaterial }
        if let keys { try exact(result, keys) }
        return result
    }
    private static func exact(_ object: [String: Any], _ keys: Set<String>) throws {
        guard Set(object.keys) == keys else { throw PrivacyClassError.invalidMaterial }
    }
    private static func string(_ object: [String: Any], _ key: String) throws -> String {
        guard let value = object[key] as? String else { throw PrivacyClassError.invalidMaterial }; return value
    }
    private static func signed(_ object: [String: Any], _ key: String) throws -> Int64 {
        guard let value = RelayBlindStrictJSON.int64(object[key]) else { throw PrivacyClassError.invalidMaterial }; return value
    }
    private static func unsigned(_ object: [String: Any], _ key: String) throws -> UInt64 {
        guard let value = RelayBlindStrictJSON.uint64(object[key]) else { throw PrivacyClassError.invalidMaterial }; return value
    }
    private static func boolean(_ object: [String: Any], _ key: String) throws -> Bool {
        guard let value = object[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { throw PrivacyClassError.invalidMaterial }; return value.boolValue
    }
    private static func encode(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) }
    private static func fingerprint(_ bytes: Data) -> String { RelayBlindBase64URL.encode(Data(SHA256.hash(data: bytes))) }
}

/// Only one URLSession task is ever created per exchange. Redirects, cookies,
/// caches and credential challenges are refused; received bytes are capped as
/// they arrive rather than after URLSession has accumulated an unbounded body.
private final class ConsumePrivacyHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Result: Sendable { let data: Data; let response: HTTPURLResponse }
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result, Error>?
    private var body = Data()
    private var response: HTTPURLResponse?
    private var limit = 0
    private var session: URLSession?

    func exchange(url: URL, method: String, bearer: String, body: Data?, headers: [String: String],
                  cancellation: ConsumeUpstreamCancellationHandle?, limit: Int) async throws -> Result {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false; config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 120; config.timeoutIntervalForResource = 300
        config.httpMaximumConnectionsPerHost = 1
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        var request = URLRequest(url: url)
        request.httpMethod = method; request.httpBody = body
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock(); self.continuation = continuation; self.body = Data(); self.response = nil
                self.limit = limit; self.session = session; lock.unlock()
                cancellation?.setCancel { task.cancel() }
                if Task.isCancelled { task.cancel() }
                task.resume()
            }
        }, onCancel: { task.cancel() })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        let valid = (response as? HTTPURLResponse) != nil && (response.expectedContentLength < 0 || response.expectedContentLength <= limit)
        if valid { self.response = response as? HTTPURLResponse }
        lock.unlock()
        completionHandler(valid ? .allow : .cancel)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let overflow = body.count > limit - data.count
        if !overflow { body.append(data) }
        lock.unlock()
        if overflow { dataTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let completion = continuation; continuation = nil
        let data = body, response = response; self.session = nil
        lock.unlock()
        session.finishTasksAndInvalidate()
        if let error { completion?.resume(throwing: error) }
        else if let response { completion?.resume(returning: Result(data: data, response: response)) }
        else { completion?.resume(throwing: PrivacyClassError.invalidMaterial) }
    }
}

/// Fixed SPEC-049-R020 strings, kept equal to the reference buyer client.
struct ConsumePrivacyDisclosure {
    let assurance: String
    var codeBound: Bool { assurance == "code_bound_attested" }
    var scope: String {
        codeBound
            ? "request_and_response_content_hidden_from_relays; provider_runtime_reads_plaintext; ordinary_operator_access_paths_constrained_on_approved_signed_runtime; posture_asserted_by_apple_attested_malibu_app_after_kernel_code_identity_check; label_verified_by_coordinator_not_by_buyer"
            : "request_and_response_content_hidden_from_relays; provider_runtime_reads_plaintext; ordinary_operator_access_paths_constrained_on_approved_signed_runtime; posture_self_attested_device_bound_not_code_bound"
    }
    var protects: [String] {
        ["request_content_from_gateway_and_coordinator", "response_content_from_gateway_and_coordinator",
         "debugger_attach_to_approved_signed_runtime", "core_dumps_of_approved_signed_runtime",
         "prompt_and_completion_in_provider_logs_traces_receipts_and_telemetry", "prompt_and_completion_in_provider_disk_and_conversation_caches",
         "plaintext_proxy_or_subprocess_runtime_hop", "dev_debug_unsigned_or_unapproved_builds_refused_by_routing",
         "sip_disabled_hosts_refused_by_routing"] + (codeBound ? ["modified_or_resigned_runtime_binary_refused_by_attested_app_check",
            "modified_or_resigned_malibu_app_cannot_assert_posture", "posture_replay_refused_by_attested_counter"] : [])
    }
    var doesNotProtect: [String] {
        if codeBound { return ["provider_runtime_reads_plaintext_to_infer", "request_metadata_visible_to_relays",
            "confidential_compute_or_hardware_enclave_execution", "end_to_end_encryption_excluding_the_provider",
            "kernel_or_firmware_compromise_with_sip_on", "compromised_team_signing_key", "pool_scoped_requests"] }
        return ["provider_runtime_reads_plaintext_to_infer", "operator_running_a_modified_runtime_binary",
            "request_metadata_visible_to_relays", "confidential_compute_or_hardware_enclave_execution",
            "end_to_end_encryption_excluding_the_provider", "pool_scoped_requests"]
    }
    var residualRisks: [String] {
        let common = ["physical_or_hardware_attack", "gpu_and_unified_memory_residue", "encrypted_swap_and_hibernation_images",
            "compromise_of_the_live_runtime_process", "malicious_signed_release_or_supply_chain"]
        let tail = ["crash_report_register_and_stack_residue", "secure_boot_level_not_evaluated", "immutable_prompt_strings_not_zeroized",
            "relays_observe_sizes_timing_and_token_counts", "provider_identity_enrolled_on_first_attested_session",
            "coordinator_operator_signs_provider_identity_directory"]
        if codeBound { return ["kernel_or_firmware_compromise_with_sip_on"] + common + ["compromised_team_signing_key",
            "apple_is_root_of_trust_for_app_attest", "sip_and_full_security_attested_when_app_attest_key_was_attested",
            "label_verified_by_coordinator_not_by_buyer"] + tail }
        return ["modified_binary_can_forge_posture_se_key_device_bound_not_code_bound", "root_sip_bypass_kernel_or_firmware_compromise"] + common + tail
    }
}


// MARK: - SPEC-049 v0.9.0 Buyer-Side Trust Root (App Attest, Transparency Log, Offline-Signed CDHash List)

extension ConsumePrivacyBuyer {
    struct ApprovedCDHashEntry: Sendable, Equatable {
        let teamID: String
        let signingIdentifier: String
        let codeCDHash: String
        let binaryVersion: String
    }

    struct ApprovedCDHashList: Sendable, Equatable {
        let sequence: UInt64
        let issuedAtUnix: Int64
        let entries: [ApprovedCDHashEntry]

        func contains(teamID: String, signingIdentifier: String, codeCDHash: String, binaryVersion: String) -> Bool {
            entries.contains {
                $0.teamID == teamID &&
                $0.signingIdentifier == signingIdentifier &&
                $0.codeCDHash == codeCDHash &&
                $0.binaryVersion == binaryVersion
            }
        }

        func containsCDHash(_ codeCDHash: String, binaryVersion: String) -> Bool {
            entries.contains { $0.codeCDHash == codeCDHash && $0.binaryVersion == binaryVersion }
        }
    }

    struct DirectoryLogEntry: Sendable, Equatable {
        let logIndex: UInt64
        let prevEntryHash: String
        let directorySHA256: String
        let issuedAtUnix: Int64
        let entryHash: String
        let rootHash: String
    }

    struct DirectoryLogHead: Sendable, Equatable {
        let treeSize: UInt64
        let logIndex: UInt64
        let entryHash: String
        let rootHash: String
        let directorySHA256: String
    }

    /// Compiled Apple App Attestation Root CA DER (SPEC-033 §5.7.2 / SPEC-049-R016).
    private static let appleAppAttestRootDERBase64 =
        "MIICITCCAaegAwIBAgIQC/O+DvHN0uD7jG5yH2IXmDAKBggqhkjOPQQDAzBSMSYw" +
        "JAYDVQQDDB1BcHBsZSBBcHAgQXR0ZXN0YXRpb24gUm9vdCBDQTETMBEGA1UECgwK" +
        "QXBwbGUgSW5jLjETMBEGA1UECAwKQ2FsaWZvcm5pYTAeFw0yMDAzMTgxODMyNTNa" +
        "Fw00NTAzMTUwMDAwMDBaMFIxJjAkBgNVBAMMHUFwcGxlIEFwcCBBdHRlc3RhdGlv" +
        "biBSb290IENBMRMwEQYDVQQKDApBcHBsZSBJbmMuMRMwEQYDVQQIDApDYWxpZm9y" +
        "bmlhMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAERTHhmLW07ATaFQIEVwTtT4dyctdh" +
        "NbJhFs/Ii2FdCgAHGbpphY3+d8qjuDngIN3WVhQUBHAoMeQ/cLiP1sOUtgjqK9au" +
        "Yen1mMEvRq9Sk3Jm5X8U62H+xTD3FE9TgS41o0IwQDAPBgNVHRMBAf8EBTADAQH/" +
        "MB0GA1UdDgQWBBSskRBTM72+aEH/pwyp5frq5eWKoTAOBgNVHQ8BAf8EBAMCAQYw" +
        "CgYIKoZIzj0EAwMDaAAwZQIwQgFGnByvsiVbpTKwSga0kP0e8EeDS4+sQmTvb7vn" +
        "53O5+FRXgeLhpJ06ysC5PrOyAjEAp5U4xDgEgllF7En3VcE3iexZZtKeYnpqtijV" +
        "oyFraWVIyd/dganmrduC1bmTBGwD"
    private static let appleAppAttestRootFingerprint =
        "1cb9823ba28ba6ad2d33a006941de2ae4f513ef1d4e831b9f7e0fa7b6242c932"
    private static let appleAppAttestRequiredACLBase64 =
        "MEAMAjExMDowCQwCb2uhAwEB/zAJDAJvYaEDAQH/MAsMBG9kZWyhAwEB/zAVDARvc2duoAYMBHJzZWMwBaYDAgEB"
    private static let genesisPrevEntryHash =
        "0000000000000000000000000000000000000000000000000000000000000000"

    static func verifyApprovedCDHashList(_ raw: Data, publicKey: Curve25519.Signing.PublicKey) throws -> ApprovedCDHashList {
        guard !raw.isEmpty, raw.count <= 1 << 20 else { throw PrivacyClassError.invalidMaterial }
        let envelope = try object(raw, keys: ["version", "key_id", "payload", "signature"])
        guard try string(envelope, "version") == "privacy-approved-cdhashes-envelope-v1",
              try string(envelope, "key_id") == fingerprint(publicKey.rawRepresentation) else {
            throw PrivacyClassError.invalidMaterial
        }
        let payload = try RelayBlindBase64URL.decode(string(envelope, "payload"))
        let signature = try RelayBlindBase64URL.decode(string(envelope, "signature"), exactCount: 64)
        var framed = Data()
        framed.appendFramed(Data("macprovider/spec049/approved-cdhashes/v1".utf8))
        framed.appendFramed(payload)
        guard publicKey.isValidSignature(signature, for: framed) else { throw PrivacyClassError.invalidMaterial }
        let body = try object(payload, keys: ["version", "privacy_class", "sequence", "issued_at_unix", "entries"])
        let sequence = try unsigned(body, "sequence")
        let issued = try signed(body, "issued_at_unix")
        guard try string(body, "version") == "privacy-approved-cdhashes-v1",
              try string(body, "privacy_class") == PrivacyClassConstants.v1,
              sequence >= 1, issued >= 0,
              let rawEntries = body["entries"] as? [[String: Any]], rawEntries.count <= 4096 else {
            throw PrivacyClassError.invalidMaterial
        }
        var entries: [ApprovedCDHashEntry] = []
        entries.reserveCapacity(rawEntries.count)
        for item in rawEntries {
            try exact(item, ["team_id", "signing_identifier", "code_cdhash", "binary_version"])
            let entry = ApprovedCDHashEntry(
                teamID: try string(item, "team_id"),
                signingIdentifier: try string(item, "signing_identifier"),
                codeCDHash: try string(item, "code_cdhash"),
                binaryVersion: try string(item, "binary_version")
            )
            guard Self.isValidTeamID(entry.teamID),
                  Self.isValidCDHash(entry.codeCDHash),
                  !entry.signingIdentifier.isEmpty, entry.signingIdentifier.utf8.count <= 128,
                  !entry.binaryVersion.isEmpty, entry.binaryVersion.utf8.count <= 128 else {
                throw PrivacyClassError.invalidMaterial
            }
            if let prev = entries.last {
                let ordered = (prev.codeCDHash, prev.binaryVersion, prev.teamID, prev.signingIdentifier) <
                              (entry.codeCDHash, entry.binaryVersion, entry.teamID, entry.signingIdentifier)
                guard ordered else { throw PrivacyClassError.invalidMaterial }
            }
            entries.append(entry)
        }
        return ApprovedCDHashList(sequence: sequence, issuedAtUnix: issued, entries: entries)
    }

    static func encodeDirectoryLogHead(_ head: DirectoryLogHead) throws -> Data {
        try encode([
            "tree_size": head.treeSize,
            "log_index": head.logIndex,
            "entry_hash": head.entryHash,
            "root_hash": head.rootHash,
            "directory_sha256": head.directorySHA256,
        ])
    }

    static func parseDirectoryLogHead(_ raw: Data) throws -> DirectoryLogHead {
        let obj = try object(raw, keys: ["tree_size", "log_index", "entry_hash", "root_hash", "directory_sha256"])
        let treeSize = try unsigned(obj, "tree_size")
        let logIndex = try unsigned(obj, "log_index")
        let entryHash = try string(obj, "entry_hash")
        let rootHash = try string(obj, "root_hash")
        let dirSHA = try string(obj, "directory_sha256")
        guard treeSize > 0, logIndex == treeSize - 1,
              Self.decodeHexSHA256(entryHash) != nil,
              Self.decodeHexSHA256(rootHash) != nil,
              Self.decodeHexSHA256(dirSHA) != nil else {
            throw PrivacyClassError.invalidMaterial
        }
        return DirectoryLogHead(treeSize: treeSize, logIndex: logIndex, entryHash: entryHash, rootHash: rootHash, directorySHA256: dirSHA)
    }

    static func verifyDirectoryLog(_ raw: Data, envelopeBytes: Data, previousHead: DirectoryLogHead?) throws -> DirectoryLogHead {
        guard !raw.isEmpty, raw.count <= 2 << 20 else { throw PrivacyClassError.invalidMaterial }
        let body = try object(raw)
        var allowed: Set<String> = ["version", "tree_size", "root_hash", "entries", "inclusion_proof"]
        if body["consistency_proof"] != nil { allowed.insert("consistency_proof") }
        try exact(body, allowed)
        let treeSize = try unsigned(body, "tree_size")
        let rootHash = try string(body, "root_hash")
        guard try string(body, "version") == "privacy-directory-log-v1",
              treeSize > 0, Self.decodeHexSHA256(rootHash) != nil,
              let rawEntries = body["entries"] as? [[String: Any]], !rawEntries.isEmpty, rawEntries.count <= 256,
              let inclusionProof = body["inclusion_proof"] as? [String], inclusionProof.count <= 64 else {
            throw PrivacyClassError.invalidMaterial
        }
        var entries: [DirectoryLogEntry] = []
        entries.reserveCapacity(rawEntries.count)
        for item in rawEntries {
            try exact(item, ["log_index", "prev_entry_hash", "directory_sha256", "issued_at_unix", "entry_hash", "root_hash"])
            let entry = DirectoryLogEntry(
                logIndex: try unsigned(item, "log_index"),
                prevEntryHash: try string(item, "prev_entry_hash"),
                directorySHA256: try string(item, "directory_sha256"),
                issuedAtUnix: try signed(item, "issued_at_unix"),
                entryHash: try string(item, "entry_hash"),
                rootHash: try string(item, "root_hash")
            )
            guard entry.logIndex < treeSize, entry.issuedAtUnix >= 0,
                  Self.decodeHexSHA256(entry.prevEntryHash) != nil,
                  Self.decodeHexSHA256(entry.directorySHA256) != nil,
                  Self.decodeHexSHA256(entry.entryHash) != nil,
                  Self.decodeHexSHA256(entry.rootHash) != nil else {
                throw PrivacyClassError.invalidMaterial
            }
            if entry.logIndex == 0 {
                guard entry.prevEntryHash == Self.genesisPrevEntryHash else { throw PrivacyClassError.invalidMaterial }
            }
            let expectedHash = Self.computeDirectoryLogEntryHash(
                logIndex: entry.logIndex, prevEntryHash: entry.prevEntryHash,
                directorySHA256: entry.directorySHA256, issuedAtUnix: entry.issuedAtUnix
            )
            guard expectedHash == entry.entryHash else { throw PrivacyClassError.invalidMaterial }
            if let prev = entries.last {
                guard entry.logIndex == prev.logIndex + 1, entry.prevEntryHash == prev.entryHash else {
                    throw PrivacyClassError.invalidMaterial
                }
            }
            entries.append(entry)
        }
        let latest = entries[entries.count - 1]
        let expectedDirSHA = Self.hexSHA256(envelopeBytes)
        guard latest.logIndex == treeSize - 1,
              latest.rootHash == rootHash,
              latest.directorySHA256 == expectedDirSHA else {
            throw PrivacyClassError.invalidMaterial
        }
        try Self.verifyMerkleInclusion(logIndex: latest.logIndex, treeSize: treeSize, entryHashHex: latest.entryHash, rootHashHex: rootHash, auditPath: inclusionProof)
        if let prevHead = previousHead {
            guard treeSize >= prevHead.treeSize else { throw PrivacyClassError.invalidMaterial }
            if treeSize == prevHead.treeSize {
                guard rootHash == prevHead.rootHash,
                      latest.entryHash == prevHead.entryHash,
                      latest.directorySHA256 == prevHead.directorySHA256 else {
                    throw PrivacyClassError.invalidMaterial
                }
            } else {
                guard let consistencyProof = body["consistency_proof"] as? [String], consistencyProof.count <= 64 else {
                    throw PrivacyClassError.invalidMaterial
                }
                try Self.verifyMerkleConsistency(oldSize: prevHead.treeSize, oldRootHex: prevHead.rootHash, newSize: treeSize, newRootHex: rootHash, proof: consistencyProof)
            }
        }
        return DirectoryLogHead(
            treeSize: treeSize, logIndex: latest.logIndex,
            entryHash: latest.entryHash, rootHash: rootHash, directorySHA256: latest.directorySHA256
        )
    }

    static func verifyAppAttestBundle(
        _ bundle: [String: Any],
        expectedIdentityPublicKey: String,
        expectedKeyRecordDigest: String,
        expectedCodeCDHash: String,
        expectedBinaryVersion: String,
        expectedTeamID: String?,
        approvedCDHashes: ApprovedCDHashList?,
        rootDER: Data?,
        now: Date
    ) throws {
        try exact(bundle, [
            "version", "attestation_object", "client_data_hash", "app_id",
            "key_id", "code_bound_statement", "assertion", "posture_statement",
        ])
        guard try string(bundle, "version") == "privacy-app-attest-bundle-v1" else {
            throw PrivacyClassError.invalidMaterial
        }
        let appID = try string(bundle, "app_id")
        guard let dotIndex = appID.firstIndex(of: ".") else { throw PrivacyClassError.invalidMaterial }
        let teamID = String(appID[..<dotIndex])
        let bundleID = String(appID[appID.index(after: dotIndex)...])
        guard Self.isValidTeamID(teamID), bundleID == "tech.malibu.app" else {
            throw PrivacyClassError.invalidMaterial
        }
        if let expectedTeamID, teamID != expectedTeamID {
            throw PrivacyClassError.invalidMaterial
        }
        let attestationRaw = try RelayBlindBase64URL.decode(string(bundle, "attestation_object"))
        let clientDataHash = try RelayBlindBase64URL.decode(string(bundle, "client_data_hash"), exactCount: 32)
        let keyIDRaw = try RelayBlindBase64URL.decode(string(bundle, "key_id"), exactCount: 32)
        let keyIDB64 = try string(bundle, "key_id")
        let assertionRaw = try RelayBlindBase64URL.decode(string(bundle, "assertion"))
        guard !attestationRaw.isEmpty, attestationRaw.count <= 16384,
              !assertionRaw.isEmpty, assertionRaw.count <= 2048 else {
            throw PrivacyClassError.invalidMaterial
        }

        // 1. Resolve trust anchor: compiled Apple App Attestation Root CA (pinned SHA-256) or test root.
        let anchorDER: Data
        if let rootDER {
            anchorDER = rootDER
        } else {
            guard let compiled = Data(base64Encoded: Self.appleAppAttestRootDERBase64),
                  Self.hexSHA256(compiled) == Self.appleAppAttestRootFingerprint else {
                throw PrivacyClassError.invalidMaterial
            }
            anchorDER = compiled
        }
        guard let anchorCert = SecCertificateCreateWithData(nil, anchorDER as CFData) else {
            throw PrivacyClassError.invalidMaterial
        }

        // 2. Parse CBOR attestation object {fmt, attStmt: {x5c, receipt}, authData}.
        let attCBOR = try ConsumePrivacyCBOR.decode(attestationRaw)
        guard case .map(let attMap) = attCBOR, attMap.count == 3,
              case .text("apple-appattest") = attMap["fmt"],
              case .bytes(let authData) = attMap["authData"],
              case .map(let attStmt) = attMap["attStmt"], attStmt.count == 2,
              case .array(let x5cItems) = attStmt["x5c"], x5cItems.count >= 2,
              case .bytes(let receipt) = attStmt["receipt"], !receipt.isEmpty else {
            throw PrivacyClassError.invalidMaterial
        }
        var certChain: [SecCertificate] = []
        var leafDER = Data()
        for (idx, item) in x5cItems.enumerated() {
            guard case .bytes(let der) = item, let cert = SecCertificateCreateWithData(nil, der as CFData) else {
                throw PrivacyClassError.invalidMaterial
            }
            if idx == 0 { leafDER = der }
            certChain.append(cert)
        }

        // 3. Verify X.509 certificate chain against Apple App Attestation Root CA (or injected test root).
        var trustRef: SecTrust?
        let status = SecTrustCreateWithCertificates(certChain as CFArray, SecPolicyCreateBasicX509(), &trustRef)
        guard status == errSecSuccess, let trust = trustRef,
              SecTrustSetAnchorCertificates(trust, [anchorCert] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetVerifyDate(trust, now as CFDate) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            throw PrivacyClassError.invalidMaterial
        }

        // 4. Extract leaf P-256 uncompressed public key and verify keyId == SHA-256(leafPub).
        guard let secKey = SecCertificateCopyKey(certChain[0]),
              let leafPubData = SecKeyCopyExternalRepresentation(secKey, nil) as Data?,
              leafPubData.count == 65, leafPubData[0] == 0x04,
              Data(SHA256.hash(data: leafPubData)) == keyIDRaw else {
            throw PrivacyClassError.invalidMaterial
        }
        let leafP256Key = try P256.Signing.PublicKey(x963Representation: leafPubData)

        // 5. Verify authData: rpIdHash == SHA-256(appID), AT flag, counter == 0, production AAGUID, credentialId == keyId.
        guard authData.count >= 55 + 32 else { throw PrivacyClassError.invalidMaterial }
        let rpIdHash = Data(SHA256.hash(data: Data(appID.utf8)))
        guard authData.prefix(32) == rpIdHash else { throw PrivacyClassError.invalidMaterial }
        let flags = authData[32]
        let signCount = (UInt32(authData[33]) << 24) | (UInt32(authData[34]) << 16) | (UInt32(authData[35]) << 8) | UInt32(authData[36])
        let productionAAGUID = Data("appattest".utf8) + Data(repeating: 0, count: 7)
        let aaguid = authData.subdata(in: 37..<53)
        let credLen = (UInt16(authData[53]) << 8) | UInt16(authData[54])
        guard (flags & 0x40) != 0, signCount == 0, aaguid == productionAAGUID, credLen == 32 else {
            throw PrivacyClassError.invalidMaterial
        }
        let credID = authData.subdata(in: 55..<87)
        guard credID == keyIDRaw else { throw PrivacyClassError.invalidMaterial }

        // 6. Verify Apple nonce extension (1.2.840.113635.100.8.2) and SIP + Full Security ACL (1.2.840.113635.100.8.6).
        let expectedNonce = Data(SHA256.hash(data: authData + clientDataHash))
        guard let requiredACL = Data(base64Encoded: Self.appleAppAttestRequiredACLBase64),
              ConsumePrivacyDER.leafContainsNonce(leafDER, expectedNonce: expectedNonce),
              ConsumePrivacyDER.leafContainsACL(leafDER, requiredACL: requiredACL) else {
            throw PrivacyClassError.invalidMaterial
        }

        // 7. Parse and verify PostureStatement and CodeBoundStatement bindings.
        guard let postureObj = bundle["posture_statement"] as? [String: Any],
              let cbObj = bundle["code_bound_statement"] as? [String: Any] else {
            throw PrivacyClassError.invalidMaterial
        }
        let posture = try Self.parsePostureStatement(postureObj)
        guard posture.hardenedRuntime, posture.libraryValidation, !posture.getTaskAllow,
              !posture.csDebugged, !posture.pTraced, posture.ptDenyAttachApplied,
              posture.coreDumpsDisabled, posture.sipEnabled, posture.diagnosticEnvClear,
              posture.kvDiskTierDisabled, posture.runtimeSource == PrivacyClassConstants.runtimeSource,
              posture.teamID == teamID,
              posture.signingIdentifier == PrivacyCodeBoundConstants.runtimeSigningIdentifier,
              posture.codeCDHash == expectedCodeCDHash,
              posture.binaryVersion == expectedBinaryVersion,
              posture.privacyKeyRecordDigests.contains(expectedKeyRecordDigest) else {
            throw PrivacyClassError.invalidMaterial
        }
        let postureFraming = try posture.framing()
        let postureDigestB64 = RelayBlindBase64URL.encode(Data(SHA256.hash(data: postureFraming)))
        let cb = try PrivacyCodeBoundStatement(object: cbObj)
        guard cb.providerID == posture.providerID,
              cb.assignedSession == posture.assignedSession,
              cb.nonce == posture.nonce,
              cb.postureDigest == postureDigestB64,
              cb.identityPublicKey == expectedIdentityPublicKey,
              cb.appAttestKeyID == keyIDB64,
              cb.runtimeTeamID == teamID,
              cb.runtimeSigningIdentifier == PrivacyCodeBoundConstants.runtimeSigningIdentifier,
              cb.runtimeCDHash == posture.codeCDHash,
              PrivacyCodeBoundConstants.csFlagsAcceptable(cb.runtimeCSFlags) else {
            throw PrivacyClassError.invalidMaterial
        }

        // 8. Verify App Attest assertion signature over SHA-256(authenticatorData || SHA-256(cb.framing())).
        let assertCBOR = try ConsumePrivacyCBOR.decode(assertionRaw)
        guard case .map(let assertMap) = assertCBOR, assertMap.count == 2,
              case .bytes(let sigDER) = assertMap["signature"], !sigDER.isEmpty, sigDER.count <= 72,
              case .bytes(let assertAuthData) = assertMap["authenticatorData"], assertAuthData.count >= 37, assertAuthData.count <= 512,
              assertAuthData.prefix(32) == rpIdHash else {
            throw PrivacyClassError.invalidMaterial
        }
        let assertCounter = (UInt32(assertAuthData[33]) << 24) | (UInt32(assertAuthData[34]) << 16) | (UInt32(assertAuthData[35]) << 8) | UInt32(assertAuthData[36])
        guard assertCounter > 0 else { throw PrivacyClassError.invalidMaterial }
        let cbClientDataHash = Data(SHA256.hash(data: try cb.framing()))
        let assertNonce = Data(SHA256.hash(data: assertAuthData + cbClientDataHash))
        let ecdsaSig = try P256.Signing.ECDSASignature(derRepresentation: sigDER)
        guard leafP256Key.isValidSignature(ecdsaSig, for: assertNonce) else {
            throw PrivacyClassError.invalidMaterial
        }

        // 9. Verify attested code_cdhash against offline-signed approved cdhash list when present.
        if let approvedCDHashes {
            guard approvedCDHashes.contains(
                teamID: posture.teamID, signingIdentifier: posture.signingIdentifier,
                codeCDHash: posture.codeCDHash, binaryVersion: posture.binaryVersion
            ) else {
                throw PrivacyClassError.invalidMaterial
            }
        }
    }

    private static func parsePostureStatement(_ obj: [String: Any]) throws -> PrivacyPostureStatement {
        try exact(obj, [
            "version", "privacy_class", "provider_id", "assigned_session", "nonce", "sequence",
            "issued_at_unix", "binary_version", "code_cdhash", "team_id", "signing_identifier",
            "hardened_runtime", "library_validation", "get_task_allow", "cs_debugged", "p_traced",
            "pt_deny_attach_applied", "core_dumps_disabled", "sip_enabled", "runtime_source",
            "diagnostic_env_clear", "kv_disk_tier_disabled", "se_key_backend", "privacy_key_record_digests",
        ])
        guard let digests = obj["privacy_key_record_digests"] as? [String] else {
            throw PrivacyClassError.invalidMaterial
        }
        return PrivacyPostureStatement(
            version: try string(obj, "version"),
            privacyClass: try string(obj, "privacy_class"),
            providerID: try string(obj, "provider_id"),
            assignedSession: try string(obj, "assigned_session"),
            nonce: try string(obj, "nonce"),
            sequence: try unsigned(obj, "sequence"),
            issuedAtUnix: try signed(obj, "issued_at_unix"),
            binaryVersion: try string(obj, "binary_version"),
            codeCDHash: try string(obj, "code_cdhash"),
            teamID: try string(obj, "team_id"),
            signingIdentifier: try string(obj, "signing_identifier"),
            hardenedRuntime: try boolean(obj, "hardened_runtime"),
            libraryValidation: try boolean(obj, "library_validation"),
            getTaskAllow: try boolean(obj, "get_task_allow"),
            csDebugged: try boolean(obj, "cs_debugged"),
            pTraced: try boolean(obj, "p_traced"),
            ptDenyAttachApplied: try boolean(obj, "pt_deny_attach_applied"),
            coreDumpsDisabled: try boolean(obj, "core_dumps_disabled"),
            sipEnabled: try boolean(obj, "sip_enabled"),
            runtimeSource: try string(obj, "runtime_source"),
            diagnosticEnvClear: try boolean(obj, "diagnostic_env_clear"),
            kvDiskTierDisabled: try boolean(obj, "kv_disk_tier_disabled"),
            seKeyBackend: try string(obj, "se_key_backend"),
            privacyKeyRecordDigests: digests
        )
    }

    private static func isValidTeamID(_ value: String) -> Bool {
        let utf8 = Array(value.utf8)
        guard utf8.count == 10 else { return false }
        return utf8.allSatisfy { ($0 >= 65 && $0 <= 90) || ($0 >= 48 && $0 <= 57) }
    }

    private static func isValidCDHash(_ value: String) -> Bool {
        let utf8 = Array(value.utf8)
        guard utf8.count == 40 else { return false }
        return utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    private static func hexSHA256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func decodeHexSHA256(_ hex: String) -> Data? {
        let bytes = Array(hex.utf8)
        guard bytes.count == 64 else { return nil }
        var out = Data(capacity: 32)
        var i = 0
        while i < 64 {
            guard let hi = hexNibble(bytes[i]), let lo = hexNibble(bytes[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    private static func hexNibble(_ c: UInt8) -> UInt8? {
        if c >= 48 && c <= 57 { return c - 48 }
        if c >= 97 && c <= 102 { return c - 87 }
        return nil
    }

    private static func computeDirectoryLogEntryHash(logIndex: UInt64, prevEntryHash: String, directorySHA256: String, issuedAtUnix: Int64) -> String {
        var buf = Data()
        buf.appendFramed(Data("macprovider/spec049/directory-log-entry/v1".utf8))
        buf.appendUnsigned64(logIndex)
        buf.appendFramed(Data(prevEntryHash.utf8))
        buf.appendFramed(Data(directorySHA256.utf8))
        buf.appendSigned64(issuedAtUnix)
        return hexSHA256(buf)
    }

    private static func merkleLeafHash(_ entryHash: Data) -> Data {
        var buf = Data([0x00])
        buf.append(entryHash)
        return Data(SHA256.hash(data: buf))
    }

    private static func merkleNodeHash(_ left: Data, _ right: Data) -> Data {
        var buf = Data([0x01])
        buf.append(left)
        buf.append(right)
        return Data(SHA256.hash(data: buf))
    }

    private static func verifyMerkleInclusion(logIndex: UInt64, treeSize: UInt64, entryHashHex: String, rootHashHex: String, auditPath: [String]) throws {
        guard treeSize > 0, logIndex < treeSize,
              let rawEntry = decodeHexSHA256(entryHashHex),
              let expectedRoot = decodeHexSHA256(rootHashHex) else {
            throw PrivacyClassError.invalidMaterial
        }
        var fn = logIndex
        var sn = treeSize - 1
        var r = merkleLeafHash(rawEntry)
        for pHex in auditPath {
            guard sn != 0, let p = decodeHexSHA256(pHex) else { throw PrivacyClassError.invalidMaterial }
            if (fn & 1) == 1 || fn == sn {
                r = merkleNodeHash(p, r)
                while fn != 0 && (fn & 1) == 0 {
                    fn >>= 1
                    sn >>= 1
                }
            } else {
                r = merkleNodeHash(r, p)
            }
            fn >>= 1
            sn >>= 1
        }
        guard sn == 0, r == expectedRoot else { throw PrivacyClassError.invalidMaterial }
    }

    private static func verifyMerkleConsistency(oldSize: UInt64, oldRootHex: String, newSize: UInt64, newRootHex: String, proof: [String]) throws {
        guard oldSize > 0, oldSize <= newSize,
              let first = decodeHexSHA256(oldRootHex),
              let second = decodeHexSHA256(newRootHex) else {
            throw PrivacyClassError.invalidMaterial
        }
        if oldSize == newSize {
            guard proof.isEmpty, first == second else { throw PrivacyClassError.invalidMaterial }
            return
        }
        guard !proof.isEmpty else { throw PrivacyClassError.invalidMaterial }
        let nodes = try proof.map { hex -> Data in
            guard let d = decodeHexSHA256(hex) else { throw PrivacyClassError.invalidMaterial }
            return d
        }
        var fn = oldSize - 1
        var sn = newSize - 1
        var fr: Data
        var sr: Data
        var idx = 0
        if (oldSize & (oldSize - 1)) == 0 {
            fr = first
            sr = first
        } else {
            fr = nodes[0]
            sr = nodes[0]
            idx = 1
        }
        while (fn & 1) == 1 {
            fn >>= 1
            sn >>= 1
        }
        while idx < nodes.count {
            guard sn != 0 else { throw PrivacyClassError.invalidMaterial }
            let c = nodes[idx]
            if (fn & 1) == 1 || fn == sn {
                fr = merkleNodeHash(c, fr)
                sr = merkleNodeHash(c, sr)
                while fn != 0 && (fn & 1) == 0 {
                    fn >>= 1
                    sn >>= 1
                }
            } else {
                sr = merkleNodeHash(sr, c)
            }
            fn >>= 1
            sn >>= 1
            idx += 1
        }
        guard sn == 0, fr == first, sr == second else { throw PrivacyClassError.invalidMaterial }
    }
}

/// Minimal strict definite-length CBOR decoder for Apple App Attest objects.
private enum ConsumePrivacyCBOR {
    indirect enum Value {
        case uint(UInt64)
        case neg(Int64)
        case bytes(Data)
        case text(String)
        case array([Value])
        case map([String: Value])
    }

    static func decode(_ data: Data) throws -> Value {
        var offset = 0
        let value = try readValue(data, offset: &offset, depth: 0)
        guard offset == data.count else { throw PrivacyClassError.invalidMaterial }
        return value
    }

    private static func readUint(_ data: Data, offset: inout Int, additional: UInt8) throws -> UInt64 {
        if additional < 24 { return UInt64(additional) }
        let count: Int
        switch additional {
        case 24: count = 1
        case 25: count = 2
        case 26: count = 4
        case 27: count = 8
        default: throw PrivacyClassError.invalidMaterial
        }
        guard offset + count <= data.count else { throw PrivacyClassError.invalidMaterial }
        var v: UInt64 = 0
        for i in 0..<count {
            v = (v << 8) | UInt64(data[offset + i])
        }
        offset += count
        return v
    }

    private static func readValue(_ data: Data, offset: inout Int, depth: Int) throws -> Value {
        guard depth < 8, offset < data.count else { throw PrivacyClassError.invalidMaterial }
        let initial = data[offset]
        offset += 1
        let major = initial >> 5
        let add = initial & 0x1f
        let arg = try readUint(data, offset: &offset, additional: add)
        switch major {
        case 0:
            return .uint(arg)
        case 1:
            guard arg <= UInt64(Int64.max) else { throw PrivacyClassError.invalidMaterial }
            return .neg(-1 - Int64(arg))
        case 2:
            guard arg <= 65536, offset + Int(arg) <= data.count else { throw PrivacyClassError.invalidMaterial }
            let slice = data.subdata(in: offset..<(offset + Int(arg)))
            offset += Int(arg)
            return .bytes(slice)
        case 3:
            guard arg <= 65536, offset + Int(arg) <= data.count else { throw PrivacyClassError.invalidMaterial }
            let slice = data.subdata(in: offset..<(offset + Int(arg)))
            offset += Int(arg)
            guard let text = String(data: slice, encoding: .utf8) else { throw PrivacyClassError.invalidMaterial }
            return .text(text)
        case 4:
            guard arg <= 64 else { throw PrivacyClassError.invalidMaterial }
            var items: [Value] = []
            for _ in 0..<Int(arg) {
                items.append(try readValue(data, offset: &offset, depth: depth + 1))
            }
            return .array(items)
        case 5:
            guard arg <= 64 else { throw PrivacyClassError.invalidMaterial }
            var dict: [String: Value] = [:]
            for _ in 0..<Int(arg) {
                guard case .text(let k) = try readValue(data, offset: &offset, depth: depth + 1),
                      dict[k] == nil else {
                    throw PrivacyClassError.invalidMaterial
                }
                dict[k] = try readValue(data, offset: &offset, depth: depth + 1)
            }
            return .map(dict)
        default:
            throw PrivacyClassError.invalidMaterial
        }
    }
}

/// Minimal DER scanner for Apple App Attest X.509 leaf certificate extensions
/// (OID 1.2.840.113635.100.8.2 nonce and OID 1.2.840.113635.100.8.6 ACL).
private enum ConsumePrivacyDER {
    // DER-encoded OID 1.2.840.113635.100.8.2: 06 09 2a 86 48 86 f7 63 64 08 02
    private static let nonceOIDBytes = Data([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x63, 0x64, 0x08, 0x02])
    // DER-encoded OID 1.2.840.113635.100.8.6: 06 09 2a 86 48 86 f7 63 64 08 06
    private static let aclOIDBytes = Data([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x63, 0x64, 0x08, 0x06])

    static func leafContainsNonce(_ certDER: Data, expectedNonce: Data) -> Bool {
        guard let extnValue = extractExtensionValue(certDER, oidDER: nonceOIDBytes) else { return false }
        // Apple encodes nonce as SEQUENCE { [1] EXPLICIT OCTET STRING(32) }
        return extnValue.range(of: Data([0x04, 0x20]) + expectedNonce) != nil
    }

    static func leafContainsACL(_ certDER: Data, requiredACL: Data) -> Bool {
        guard let extnValue = extractExtensionValue(certDER, oidDER: aclOIDBytes) else { return false }
        return extnValue.range(of: requiredACL) != nil
    }

    private static func extractExtensionValue(_ certDER: Data, oidDER: Data) -> Data? {
        guard let oidRange = certDER.range(of: oidDER) else { return nil }
        var offset = oidRange.upperBound
        // Optional critical BOOLEAN (tag 0x01)
        if offset < certDER.count && certDER[offset] == 0x01 {
            guard let next = skipTLV(certDER, offset: offset) else { return nil }
            offset = next
        }
        // extnValue OCTET STRING (tag 0x04)
        guard offset < certDER.count, certDER[offset] == 0x04 else { return nil }
        return readTLVContent(certDER, offset: offset)
    }

    private static func readLength(_ data: Data, offset: inout Int) -> Int? {
        guard offset < data.count else { return nil }
        let first = data[offset]
        offset += 1
        if first < 0x80 { return Int(first) }
        let numBytes = Int(first & 0x7f)
        guard numBytes >= 1, numBytes <= 3, offset + numBytes <= data.count else { return nil }
        var length = 0
        for i in 0..<numBytes {
            length = (length << 8) | Int(data[offset + i])
        }
        offset += numBytes
        return length
    }

    private static func skipTLV(_ data: Data, offset: Int) -> Int? {
        var idx = offset + 1
        guard let len = readLength(data, offset: &idx), idx + len <= data.count else { return nil }
        return idx + len
    }

    private static func readTLVContent(_ data: Data, offset: Int) -> Data? {
        var idx = offset + 1
        guard let len = readLength(data, offset: &idx), idx + len <= data.count else { return nil }
        return data.subdata(in: idx..<(idx + len))
    }
}
