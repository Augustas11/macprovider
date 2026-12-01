import CryptoKit
import CoreFoundation
import Foundation
import MacProviderCore

struct ContinuousBatchingPolicyProvenance: Sendable, Equatable {
    let source: String
    let status: String
    let evidenceID: String
    let packageManifestSHA256: String
    let studioCampaignSHA256: String
    let providerCLIVersion: String
    let liveExecutableCDHash: String
}

struct ContinuousBatchingPolicyEntry: Sendable, Equatable {
    let tupleSHA256: String
    let modelKey: String
    let rollout: ContinuousBatchingMode
    let tuple: ContinuousBatchingAcceptedTuple
    let provenance: ContinuousBatchingPolicyProvenance
    /// SPEC-038 FR-CB11 (v0.3.22, hardware-scoped v0.3.73): the most slots
    /// this model artifact may serve on the entry's hardware class, from the
    /// signed evidence; it binds only that hardware class. Nil: no ceiling.
    var maxServedSlots: Int? = nil
}

/// SPEC-038 FR-CB10 (v0.3.15): the signed policy only revokes. A
/// `rollout: off` entry forces serial for its model artifact on its runtime
/// revision (Metal library + paged-KV kernel) on every Mac; hardware class and
/// the other recorded tuple fields do not narrow it. Positive entries no longer
/// authorize anything beyond the provisional pre-self-check grant and the
/// AC-26 cached-turn grant.
struct ContinuousBatchingRevocation: Sendable, Equatable {
    let modelKey: String
    let modelSHA256: String
    let metallibSHA256: String
    let kernelIdentifier: String

    func revokes(modelSHA256: String, metallibSHA256: String, kernelIdentifier: String) -> Bool {
        self.modelSHA256 == modelSHA256
            && self.metallibSHA256 == metallibSHA256
            && self.kernelIdentifier == kernelIdentifier
    }

    func revokes(_ tuple: ContinuousBatchingRequestedTuple) -> Bool {
        revokes(
            modelSHA256: tuple.modelSHA256,
            metallibSHA256: tuple.metallibSHA256,
            kernelIdentifier: tuple.kernelIdentifier
        )
    }
}

struct ContinuousBatchingPolicySelection: Sendable, Equatable {
    let releaseID: String
    let policyVersion: String
    let generatedAt: Date
    let expiresAt: Date
    let candidateCatalogSHA256: String
    let signerKeyID: String
    let source: String
    let entries: [ContinuousBatchingPolicyEntry]
    var revocations: [ContinuousBatchingRevocation] = []

    static let emptyOff = ContinuousBatchingPolicySelection(
        releaseID: "baked-empty-off",
        policyVersion: "",
        generatedAt: .distantPast,
        expiresAt: .distantFuture,
        candidateCatalogSHA256: "",
        signerKeyID: "",
        source: "baked_empty_off",
        entries: []
    )

    var acceptanceCoverage: ContinuousBatchingAcceptanceCoverage {
        ContinuousBatchingAcceptanceCoverage(acceptedTuples: entries.map(\.tuple))
    }

    /// Whether a positive, unrevoked signed entry names this exact DeepSeek V4
    /// tuple. Since SPEC-038 v0.3.74 only the lab harness's signed-policy
    /// check requires it; serve admission does not (`admitsContinuousBatching`).
    func admitsDeepseekV4Pool(_ tuple: ContinuousBatchingRequestedTuple) -> Bool {
        ContinuousBatchingAcceptanceCoverage(
            acceptedTuples: entries.filter { $0.rollout != .off }.map(\.tuple)
        ).covers(tuple) && !revocations.contains { $0.revokes(tuple) }
    }

    /// SPEC-038 FR-CB11 (v0.3.73): the lowest `max_served_slots` among the
    /// positive entries for this model artifact signed for `hardwareClass`;
    /// nil when none of them carries one, when no positive entry matches this
    /// hardware, or when the hardware class is unknown. Entries signed for
    /// other hardware never cap this Mac: the on-device self-check and the
    /// memory fit bound its rows.
    func servedSlotCeiling(modelSHA256: String, hardwareClass: String?) -> Int? {
        Self.hardwareScopedCeiling(
            entries.filter { $0.rollout != .off && $0.tuple.modelSHA256 == modelSHA256 },
            hardwareClass: hardwareClass
        )
    }

    /// The same ceiling by catalog model key, before the artifact is loaded;
    /// only entries signed for `hardwareClass` count.
    func servedSlotCeiling(modelKeys: Set<String>, hardwareClass: String?) -> Int? {
        Self.hardwareScopedCeiling(
            entries.filter { $0.rollout != .off && modelKeys.contains($0.modelKey) },
            hardwareClass: hardwareClass
        )
    }

    /// Only entries signed for this Mac's hardware class carry a ceiling. With
    /// no match, or an unknown hardware class, there is none: a ceiling signed
    /// for other hardware is not evidence about this Mac.
    static func hardwareScopedCeiling(
        _ positive: [ContinuousBatchingPolicyEntry],
        hardwareClass: String?
    ) -> Int? {
        guard let hardwareClass else { return nil }
        return positive
            .filter { $0.tuple.hardwareClass == hardwareClass }
            .compactMap(\.maxServedSlots)
            .min()
    }

    /// The hardware class a policy tuple records for a Mac, as the runtime
    /// identity builds it: `apple-silicon:<chip>:ram-<N>gb`.
    static func hardwareClass(chip: String, ramGB: Int) -> String {
        "apple-silicon:\(chip.trimmingCharacters(in: .whitespacesAndNewlines)):ram-\(ramGB)gb"
    }

    /// This Mac's hardware class (fixed for the process).
    static let thisMacHardwareClass: String = {
        let fingerprint = MachineFingerprinter().sample()
        return hardwareClass(chip: fingerprint.chip, ramGB: fingerprint.ramGB)
    }()

    /// A rollout-off revocation of this running build. The match is the model
    /// artifact, the Metal library, and the paged-KV kernel. A catalog key
    /// alone does not withhold: a stale-build revocation must not force one row.
    /// A missing digest does not withhold.
    func revokesRunningBuild(
        modelSHA256: String?,
        modelFamily: String?,
        metallibSHA256: String?
    ) -> Bool {
        guard let modelSHA256, !modelSHA256.isEmpty,
              let metallibSHA256, !metallibSHA256.isEmpty
        else { return false }
        let kernel = modelFamily == "deepseek_v4"
            ? PagedKVAttachGate.deepseekV4RowPoolBridgeIdentifier
            : PagedKVGatherKernel.registeredKernelName
        return revocations.contains {
            $0.revokes(
                modelSHA256: modelSHA256,
                metallibSHA256: metallibSHA256,
                kernelIdentifier: kernel
            )
        }
    }
}

enum ContinuousBatchingPolicyLoadStatus: String, Sendable, Equatable {
    case liveVerified = "live_verified"
    case absentFallback = "absent_empty_off_fallback"
    case integrityFailureFallback = "integrity_failure_empty_off_fallback"
    case updateRequiredFallback = "update_required_empty_off_fallback"
}

struct ContinuousBatchingPolicyLoadResult: Sendable, Equatable {
    let selection: ContinuousBatchingPolicySelection
    let status: ContinuousBatchingPolicyLoadStatus
    let policySHA256: String?
    let signerKeyID: String?

    /// SPEC-038 v0.3.74: every family, DeepSeek V4 included, is admitted
    /// to continuous batching by default (v0.3.15); the on-device self-check
    /// verifies exactness and gain per width, and a signed revocation still
    /// switches a tuple off (`ContinuousBatchingAcceptanceCoverage.defaultOn`). DeepSeek
    /// V4 no longer fails closed on hardware no signed entry names: its row
    /// pool passed CB parity at 1, 2, 4 and 8 rows and measured 1.96x at 4
    /// rows (#2151). It always admits now; it is kept as the seam its
    /// callers (capability and admission checks) already route through.
    func admitsContinuousBatching(modelFamily: String?, tuple: ContinuousBatchingRequestedTuple?) -> Bool {
        true
    }
}

enum ContinuousBatchingSignedPolicyError: Error, Equatable, CustomStringConvertible {
    case invalidJSON(String)
    case unknownField(String)
    case missingField(String)
    case wrongType(String)
    case invalidValue(String)
    case unsupported(String)
    case signatureInvalid(String)
    case catalogMismatch
    case rowMismatch(String)
    case futureDated

    var description: String {
        switch self {
        case .invalidJSON(let reason): return "invalid JSON: \(reason)"
        case .unknownField(let field): return "unknown field: \(field)"
        case .missingField(let field): return "missing field: \(field)"
        case .wrongType(let field): return "wrong type: \(field)"
        case .invalidValue(let field): return "invalid value: \(field)"
        case .unsupported(let field): return "unsupported: \(field)"
        case .signatureInvalid(let reason): return "signature invalid: \(reason)"
        case .catalogMismatch: return "candidate catalog mismatch"
        case .rowMismatch(let field): return "catalog row mismatch: \(field)"
        case .futureDated: return "policy generated_at is in the future"
        }
    }
}

enum ContinuousBatchingSignedPolicy {
    static let schemaVersion = "macprovider.continuous-batching-policy.v1"
    static let maxPolicyBytes = 512 * 1024
    static let maxSignatureBytes = 16 * 1024
    static let tupleIdentitySchemaVersion = "macprovider.continuous-batching-policy-tuple.v1"
    private static let tupleIdentityDomain = "macprovider.continuous-batching-policy-tuple.v1\n"
    private static let maxClockSkew: TimeInterval = 10 * 60

    struct TrustedKeyring: Sendable, Equatable {
        let publicKeysByKeyID: [String: String]
        let requiredKeyID: String

        init(
            publicKeysByKeyID: [String: String] = AutotuneStaticInputs.defaultTrustedPublicKeys,
            requiredKeyID: String = AutotuneStaticInputs.keyID
        ) {
            self.publicKeysByKeyID = publicKeysByKeyID
            self.requiredKeyID = requiredKeyID
        }
    }

    static func verify(
        policyData: Data,
        signatureData: Data,
        catalog: AutotuneStaticSelection<CandidateCatalog>,
        trustedKeyring: TrustedKeyring = TrustedKeyring(),
        now: Date = Date(),
        source: String = "coordinator"
    ) throws -> ContinuousBatchingPolicySelection {
        guard policyData.count <= maxPolicyBytes else {
            throw ContinuousBatchingSignedPolicyError.invalidValue("$.bytes")
        }
        guard signatureData.count <= maxSignatureBytes else {
            throw ContinuousBatchingSignedPolicyError.signatureInvalid("too_large")
        }
        try AutotuneStrictJSON.rejectDuplicateKeys(policyData)
        let signatureKeyID = try verifyDetachedSignature(
            payload: policyData,
            signatureData: signatureData,
            trustedKeyring: trustedKeyring
        )
        return try verifyAuthenticated(
            policyData: policyData,
            signerKeyID: signatureKeyID,
            catalog: catalog,
            trustedKeyring: trustedKeyring,
            now: now,
            source: source
        )
    }

    /// Validates policy bytes whose signer is already authenticated: by the
    /// per-feed sidecar (`verify`) or by a verified release manifest that
    /// binds these exact bytes (SPEC-023 §3.8). Every non-signature check is
    /// the same on both paths.
    static func verifyAuthenticated(
        policyData: Data,
        signerKeyID signatureKeyID: String,
        catalog: AutotuneStaticSelection<CandidateCatalog>,
        trustedKeyring: TrustedKeyring = TrustedKeyring(),
        now: Date = Date(),
        source: String = "coordinator"
    ) throws -> ContinuousBatchingPolicySelection {
        guard policyData.count <= maxPolicyBytes else {
            throw ContinuousBatchingSignedPolicyError.invalidValue("$.bytes")
        }
        guard signatureKeyID == trustedKeyring.requiredKeyID,
              trustedKeyring.publicKeysByKeyID[signatureKeyID] != nil else {
            throw ContinuousBatchingSignedPolicyError.signatureInvalid("unexpected_key_id")
        }
        try AutotuneStrictJSON.rejectDuplicateKeys(policyData)
        guard let root = try JSONSerialization.jsonObject(with: policyData) as? [String: Any] else {
            throw ContinuousBatchingSignedPolicyError.wrongType("$")
        }
        let parsed = try parseRoot(root, signatureKeyID: signatureKeyID)
        guard parsed.candidateCatalogSHA256 == AutotuneStaticInputs.candidateCatalogSHA256(bytes: catalog.selectedBytes) else {
            throw ContinuousBatchingSignedPolicyError.catalogMismatch
        }
        guard parsed.releaseID == catalog.value.version else {
            throw ContinuousBatchingSignedPolicyError.rowMismatch("$.release_id")
        }
        guard parsed.policyVersion == catalog.value.policyVersion else {
            throw ContinuousBatchingSignedPolicyError.rowMismatch("$.policy_version")
        }
        guard parsed.generatedAt == catalog.value.generatedAt else {
            throw ContinuousBatchingSignedPolicyError.rowMismatch("$.generated_at")
        }
        guard let catalogSignerKeyID = catalog.signerKeyID,
              parsed.signerKeyID == catalogSignerKeyID else {
            throw ContinuousBatchingSignedPolicyError.signatureInvalid("catalog_signer_mismatch")
        }
        guard parsed.generatedAt <= now.addingTimeInterval(maxClockSkew) else {
            throw ContinuousBatchingSignedPolicyError.futureDated
        }
        // expires_at is structural only (generated_at < expires_at): a signed
        // tuple keeps authorizing CB after the calendar date so a missed
        // renewal cannot turn CB off fleet-wide. Emergency-off and a new
        // release that omits the tuple remain the rollback paths.
        try validateCatalogRows(parsed.entries, catalog: catalog.value)
        return ContinuousBatchingPolicySelection(
            releaseID: parsed.releaseID,
            policyVersion: parsed.policyVersion,
            generatedAt: parsed.generatedAt,
            expiresAt: parsed.expiresAt,
            candidateCatalogSHA256: parsed.candidateCatalogSHA256,
            signerKeyID: parsed.signerKeyID,
            source: source,
            entries: parsed.entries.filter { $0.rollout != .off },
            revocations: parsed.entries.filter { $0.rollout == .off }.map {
                ContinuousBatchingRevocation(
                    modelKey: $0.modelKey,
                    modelSHA256: $0.tuple.modelSHA256,
                    metallibSHA256: $0.tuple.metallibSHA256,
                    kernelIdentifier: $0.tuple.kernelIdentifier
                )
            }
        )
    }

    static func tupleSHA256(
        releaseID: String,
        policyVersion: String,
        generatedAt: String,
        expiresAt: String,
        candidateCatalogSHA256: String,
        signerKeyID: String,
        entry: [String: Any]
    ) throws -> String {
        var entryWithoutDigest = entry
        entryWithoutDigest.removeValue(forKey: "tuple_sha256")
        let identity = try CanonicalJSON.fromJSONLike([
            "schema_version": tupleIdentitySchemaVersion,
            "release_id": releaseID,
            "policy_version": policyVersion,
            "generated_at": generatedAt,
            "expires_at": expiresAt,
            "candidate_catalog_sha256": candidateCatalogSHA256,
            "signer_key_id": signerKeyID,
            "entry": entryWithoutDigest,
        ])
        let canonical = try CanonicalJSON.canonicalString(identity)
        return sha256Hex(Data((tupleIdentityDomain + canonical).utf8))
    }

    private struct Parsed {
        let releaseID: String
        let policyVersion: String
        let generatedAt: Date
        let generatedAtRaw: String
        let expiresAt: Date
        let expiresAtRaw: String
        let candidateCatalogSHA256: String
        let signerKeyID: String
        let entries: [ContinuousBatchingPolicyEntry]
    }

    private static func parseRoot(_ root: [String: Any], signatureKeyID: String) throws -> Parsed {
        try exactKeys(
            root,
            allowed: ["schema_version", "release_id", "policy_version", "generated_at", "expires_at", "candidate_catalog_sha256", "signer_key_id", "entries"],
            required: ["schema_version", "release_id", "policy_version", "generated_at", "expires_at", "candidate_catalog_sha256", "signer_key_id", "entries"],
            path: "$"
        )
        try requireString(root, "schema_version", path: "$", equals: schemaVersion)
        let releaseID = try requireASCIIString(root, "release_id", path: "$", range: 1...128)
        let policyVersion = try requireASCIIString(root, "policy_version", path: "$", range: 1...128)
        let generatedAtRaw = try requireRFC3339UTCSecondsString(root, "generated_at", path: "$")
        let expiresAtRaw = try requireRFC3339UTCSecondsString(root, "expires_at", path: "$")
        let generatedAt = try parseRFC3339UTCSeconds(generatedAtRaw, path: "$.generated_at")
        let expiresAt = try parseRFC3339UTCSeconds(expiresAtRaw, path: "$.expires_at")
        guard generatedAt < expiresAt else {
            throw ContinuousBatchingSignedPolicyError.invalidValue("$.expires_at")
        }
        let candidateCatalogSHA256 = try requireSHA256(root, "candidate_catalog_sha256", path: "$")
        let signerKeyID = try requireASCIIString(root, "signer_key_id", path: "$", range: 1...128)
        guard signerKeyID == signatureKeyID else {
            throw ContinuousBatchingSignedPolicyError.signatureInvalid("signer_key_id_mismatch")
        }
        guard let rawEntries = root["entries"] as? [Any], (0...10_000).contains(rawEntries.count) else {
            throw ContinuousBatchingSignedPolicyError.wrongType("$.entries")
        }
        let entries = try rawEntries.enumerated().map { index, rawEntry -> ContinuousBatchingPolicyEntry in
            guard let entry = rawEntry as? [String: Any] else {
                throw ContinuousBatchingSignedPolicyError.wrongType("$.entries[\(index)]")
            }
            return try parseEntry(
                entry,
                path: "$.entries[\(index)]",
                releaseID: releaseID,
                policyVersion: policyVersion,
                generatedAtRaw: generatedAtRaw,
                expiresAtRaw: expiresAtRaw,
                candidateCatalogSHA256: candidateCatalogSHA256,
                signerKeyID: signerKeyID
            )
        }
        guard Set(entries.map(\.tupleSHA256)).count == entries.count else {
            throw ContinuousBatchingSignedPolicyError.invalidValue("$.entries.tuple_sha256")
        }
        return Parsed(
            releaseID: releaseID,
            policyVersion: policyVersion,
            generatedAt: generatedAt,
            generatedAtRaw: generatedAtRaw,
            expiresAt: expiresAt,
            expiresAtRaw: expiresAtRaw,
            candidateCatalogSHA256: candidateCatalogSHA256,
            signerKeyID: signerKeyID,
            entries: entries
        )
    }

    private static func parseEntry(
        _ entry: [String: Any],
        path: String,
        releaseID: String,
        policyVersion: String,
        generatedAtRaw: String,
        expiresAtRaw: String,
        candidateCatalogSHA256: String,
        signerKeyID: String
    ) throws -> ContinuousBatchingPolicyEntry {
        try exactKeys(
            entry,
            allowed: [
                "tuple_sha256", "model_key", "model_id", "model_sha256", "tokenizer_sha256",
                "chat_template_sha256", "cache_class", "kv_dtype", "requires_moe", "hardware_class",
                "metallib_sha256", "kernel_identifier", "rollout", "cached_turns_accepted", "provenance",
                "max_served_slots",
            ],
            required: [
                "tuple_sha256", "model_key", "model_id", "model_sha256", "tokenizer_sha256",
                "chat_template_sha256", "cache_class", "kv_dtype", "requires_moe", "hardware_class",
                "metallib_sha256", "kernel_identifier", "rollout", "cached_turns_accepted", "provenance",
            ],
            path: path
        )
        let expectedTupleSHA256 = try tupleSHA256(
            releaseID: releaseID,
            policyVersion: policyVersion,
            generatedAt: generatedAtRaw,
            expiresAt: expiresAtRaw,
            candidateCatalogSHA256: candidateCatalogSHA256,
            signerKeyID: signerKeyID,
            entry: entry
        )
        let tupleSHA256 = try requireSHA256(entry, "tuple_sha256", path: path)
        guard tupleSHA256 == expectedTupleSHA256 else {
            throw ContinuousBatchingSignedPolicyError.invalidValue("\(path).tuple_sha256")
        }
        let rawRollout = try requireString(entry, "rollout", path: path, allowed: ["off", "canary", "on"])
        let kvDTypeRaw = try requireString(entry, "kv_dtype", path: path, allowed: ["fp16", "bf16"])
        let provenance = try parseProvenance(try requireObject(entry, "provenance", path: path), path: "\(path).provenance")
        return ContinuousBatchingPolicyEntry(
            tupleSHA256: tupleSHA256,
            modelKey: try requireShortString(entry, "model_key", path: path),
            rollout: ContinuousBatchingMode(rawValue: rawRollout)!,
            tuple: ContinuousBatchingAcceptedTuple(
                modelID: try requireShortString(entry, "model_id", path: path),
                modelSHA256: try requireSHA256(entry, "model_sha256", path: path),
                tokenizerSHA256: try requireSHA256(entry, "tokenizer_sha256", path: path),
                chatTemplateSHA256: try requireSHA256(entry, "chat_template_sha256", path: path),
                cacheClass: try requireString(
                    entry,
                    "cache_class",
                    path: path,
                    allowed: ["KVCacheSimple", "mixed"]
                ),
                kvDType: PagedKVDType(rawValue: kvDTypeRaw)!,
                requiresMoE: try requireBool(entry, "requires_moe", path: path),
                hardwareClass: try requireShortString(entry, "hardware_class", path: path),
                metallibSHA256: try requireSHA256(entry, "metallib_sha256", path: path),
                kernelIdentifier: try requireShortString(entry, "kernel_identifier", path: path),
                cachedTurnsAccepted: try requireBool(entry, "cached_turns_accepted", path: path)
            ),
            provenance: provenance,
            maxServedSlots: try optionalServedSlots(entry, "max_served_slots", path: path)
        )
    }

    /// An optional JSON integer in 1...`ProviderCapacity.maxConcurrencyOverrideLimit`;
    /// booleans and fractional numbers are rejected.
    private static func optionalServedSlots(_ object: [String: Any], _ key: String, path: String) throws -> Int? {
        guard let value = object[key] else { return nil }
        // Integer encodings only, as `CanonicalJSON` reads them for the tuple digest.
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              ["q", "l", "i", "s", "c", "Q", "L", "I", "S", "C"].contains(String(cString: number.objCType)) else {
            throw ContinuousBatchingSignedPolicyError.wrongType("\(path).\(key)")
        }
        guard number.compare(NSNumber(value: 1)) != .orderedAscending,
              number.compare(NSNumber(value: ProviderCapacity.maxConcurrencyOverrideLimit)) != .orderedDescending else {
            throw ContinuousBatchingSignedPolicyError.invalidValue("\(path).\(key)")
        }
        return number.intValue
    }

    private static func parseProvenance(
        _ provenance: [String: Any],
        path: String
    ) throws -> ContinuousBatchingPolicyProvenance {
        try exactKeys(
            provenance,
            allowed: [
                "source", "status", "evidence_id", "package_manifest_sha256",
                "studio_campaign_sha256", "provider_cli_version", "live_executable_cdhash",
            ],
            required: [
                "source", "status", "evidence_id", "package_manifest_sha256",
                "studio_campaign_sha256", "provider_cli_version", "live_executable_cdhash",
            ],
            path: path
        )
        let source = try requireString(
            provenance,
            "source",
            path: path,
            allowed: ["packaged_studio_campaign", "release_review", "operator_review"]
        )
        let status = try requireString(provenance, "status", path: path, allowed: ["qualified"])
        return ContinuousBatchingPolicyProvenance(
            source: source,
            status: status,
            evidenceID: try requireShortString(provenance, "evidence_id", path: path),
            packageManifestSHA256: try requireSHA256(provenance, "package_manifest_sha256", path: path),
            studioCampaignSHA256: try requireSHA256(provenance, "studio_campaign_sha256", path: path),
            providerCLIVersion: try requireShortString(provenance, "provider_cli_version", path: path),
            liveExecutableCDHash: try requireHex(provenance, "live_executable_cdhash", path: path, bytes: 20)
        )
    }

    private static func validateCatalogRows(
        _ entries: [ContinuousBatchingPolicyEntry],
        catalog: CandidateCatalog
    ) throws {
        for entry in entries {
            guard let row = catalog.rows[entry.modelKey] else {
                throw ContinuousBatchingSignedPolicyError.rowMismatch("\(entry.modelKey).missing")
            }
            guard entry.tuple.modelID == entry.modelKey else {
                throw ContinuousBatchingSignedPolicyError.rowMismatch("\(entry.modelKey).tuple_model_id")
            }
            guard row.modelSHA256 == entry.tuple.modelSHA256 else {
                throw ContinuousBatchingSignedPolicyError.rowMismatch("\(entry.modelKey).model_sha256")
            }
            guard ["candidate", "listed", "recommendable"].contains(row.runtimeStatus) else {
                throw ContinuousBatchingSignedPolicyError.rowMismatch("\(entry.modelKey).runtime_status")
            }
        }
    }

    private static func verifyDetachedSignature(
        payload: Data,
        signatureData: Data,
        trustedKeyring: TrustedKeyring
    ) throws -> String {
        try AutotuneStrictJSON.rejectDuplicateKeys(signatureData)
        guard let object = try JSONSerialization.jsonObject(with: signatureData) as? [String: Any] else {
            throw ContinuousBatchingSignedPolicyError.signatureInvalid("sidecar_type")
        }
        try exactKeys(
            object,
            allowed: ["key_id", "alg", "signature"],
            required: ["key_id", "alg", "signature"],
            path: "$.signature"
        )
        let keyID = try requireShortString(object, "key_id", path: "$.signature")
        guard keyID == trustedKeyring.requiredKeyID else {
            throw ContinuousBatchingSignedPolicyError.signatureInvalid("unexpected_key_id")
        }
        try requireString(object, "alg", path: "$.signature", equals: "ed25519")
        guard let encodedPublicKey = trustedKeyring.publicKeysByKeyID[keyID],
              let publicKeyBytes = Data(base64Encoded: encodedPublicKey),
              publicKeyBytes.count == 32,
              publicKeyBytes.base64EncodedString() == encodedPublicKey,
              let signatureEncoded = object["signature"] as? String,
              let signature = Data(base64Encoded: signatureEncoded),
              signature.count == 64,
              signature.base64EncodedString() == signatureEncoded,
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyBytes),
              publicKey.isValidSignature(signature, for: payload) else {
            throw ContinuousBatchingSignedPolicyError.signatureInvalid("verification_failed")
        }
        return keyID
    }

    private static func exactKeys(
        _ object: [String: Any],
        allowed: Set<String>,
        required: Set<String>,
        path: String
    ) throws {
        let actual = Set(object.keys)
        for key in actual.subtracting(allowed) {
            throw ContinuousBatchingSignedPolicyError.unknownField("\(path).\(key)")
        }
        for key in required.subtracting(actual) {
            throw ContinuousBatchingSignedPolicyError.missingField("\(path).\(key)")
        }
    }

    private static func requireObject(_ object: [String: Any], _ key: String, path: String) throws -> [String: Any] {
        guard let value = object[key] else { throw ContinuousBatchingSignedPolicyError.missingField("\(path).\(key)") }
        guard let fields = value as? [String: Any] else { throw ContinuousBatchingSignedPolicyError.wrongType("\(path).\(key)") }
        return fields
    }

    @discardableResult
    private static func requireString(
        _ object: [String: Any],
        _ key: String,
        path: String,
        equals expected: String
    ) throws -> String {
        let value = try requireShortString(object, key, path: path)
        guard value == expected else { throw ContinuousBatchingSignedPolicyError.invalidValue("\(path).\(key)") }
        return value
    }

    private static func requireString(
        _ object: [String: Any],
        _ key: String,
        path: String,
        allowed: Set<String>
    ) throws -> String {
        let value = try requireShortString(object, key, path: path)
        guard allowed.contains(value) else { throw ContinuousBatchingSignedPolicyError.unsupported("\(path).\(key)") }
        return value
    }

    private static func requireShortString(_ object: [String: Any], _ key: String, path: String) throws -> String {
        guard let value = object[key] else { throw ContinuousBatchingSignedPolicyError.missingField("\(path).\(key)") }
        guard let string = value as? String else { throw ContinuousBatchingSignedPolicyError.wrongType("\(path).\(key)") }
        guard (1...256).contains(string.utf8.count),
              string == string.trimmingCharacters(in: .whitespacesAndNewlines),
              !string.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
            throw ContinuousBatchingSignedPolicyError.invalidValue("\(path).\(key)")
        }
        return string
    }

    private static func requireASCIIString(
        _ object: [String: Any],
        _ key: String,
        path: String,
        range: ClosedRange<Int>
    ) throws -> String {
        let value = try requireShortString(object, key, path: path)
        guard range.contains(value.utf8.count),
              value.unicodeScalars.allSatisfy({ (0x21...0x7e).contains($0.value) }) else {
            throw ContinuousBatchingSignedPolicyError.invalidValue("\(path).\(key)")
        }
        return value
    }

    private static func requireSHA256(_ object: [String: Any], _ key: String, path: String) throws -> String {
        try requireHex(object, key, path: path, bytes: 32)
    }

    private static func requireHex(_ object: [String: Any], _ key: String, path: String, bytes: Int) throws -> String {
        let value = try requireShortString(object, key, path: path)
        guard value.utf8.count == bytes * 2,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw ContinuousBatchingSignedPolicyError.invalidValue("\(path).\(key)")
        }
        return value
    }

    private static func requireBool(_ object: [String: Any], _ key: String, path: String) throws -> Bool {
        guard let value = object[key] else { throw ContinuousBatchingSignedPolicyError.missingField("\(path).\(key)") }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw ContinuousBatchingSignedPolicyError.wrongType("\(path).\(key)")
        }
        return number.boolValue
    }

    private static func requireRFC3339UTCSecondsString(
        _ object: [String: Any],
        _ key: String,
        path: String
    ) throws -> String {
        let value = try requireShortString(object, key, path: path)
        guard value.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$"#, options: .regularExpression) != nil else {
            throw ContinuousBatchingSignedPolicyError.invalidValue("\(path).\(key)")
        }
        return value
    }

    private static func parseRFC3339UTCSeconds(_ value: String, path: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: value) else {
            throw ContinuousBatchingSignedPolicyError.invalidValue(path)
        }
        return date
    }

    private static func sha256Hex(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).map { String(format: "%02x", $0) }.joined()
    }
}

extension AutotuneStaticInputs {
    func loadContinuousBatchingPolicy(
        candidateCatalog catalog: AutotuneStaticSelection<CandidateCatalog>,
        baseURL: URL = StaticFeedOrigin.base
    ) async -> ContinuousBatchingPolicyLoadResult {
        guard !catalog.usedFallback,
              catalog.signerKeyID != nil,
              catalog.warnings.isDisjoint(with: [.candidateCatalogIntegrityFailure, .candidateCatalogUpdateRequired])
        else {
            return ContinuousBatchingPolicyLoadResult(
                selection: .emptyOff,
                status: .updateRequiredFallback,
                policySHA256: nil,
                signerKeyID: nil
            )
        }
        let policyURL = Self.staticFeedURL(baseURL: baseURL, name: "continuous-batching-policy")
        let signatureURL = Self.staticFeedURL(baseURL: baseURL, name: "continuous-batching-policy.sig")
        let keyring = ContinuousBatchingSignedPolicy.TrustedKeyring(
            publicKeysByKeyID: trustedPublicKeys,
            requiredKeyID: catalog.signerKeyID ?? Self.keyID
        )
        let fetchedPolicyData: Data
        do {
            fetchedPolicyData = try await fetch(policyURL)
        } catch {
            return ContinuousBatchingPolicyLoadResult(
                selection: .emptyOff,
                status: .absentFallback,
                policySHA256: nil,
                signerKeyID: nil
            )
        }
        // SPEC-023 §3.8: a verified release manifest that binds these bytes
        // authenticates them. A mismatch refetches once past the local cache
        // (rule 4); otherwise the per-feed sidecar verifies the exact bytes.
        let resolved = await resolveReleaseManifest(
            routeName: "continuous-batching-policy",
            body: fetchedPolicyData,
            baseURL: baseURL
        )
        let policyData = resolved.body
        let manifestSignerKeyID = resolved.manifestSignerKeyID
        var signatureData = Data()
        if manifestSignerKeyID == nil {
            do {
                signatureData = try await fetchSidecar(signatureURL, ignoringCache: resolved.refetched)
            } catch {
                return ContinuousBatchingPolicyLoadResult(
                    selection: .emptyOff,
                    status: .integrityFailureFallback,
                    policySHA256: Self.candidateCatalogSHA256(bytes: policyData),
                    signerKeyID: nil
                )
            }
        }
        do {
            let selection: ContinuousBatchingPolicySelection
            if let manifestSignerKeyID {
                selection = try ContinuousBatchingSignedPolicy.verifyAuthenticated(
                    policyData: policyData,
                    signerKeyID: manifestSignerKeyID,
                    catalog: catalog,
                    trustedKeyring: keyring,
                    now: now(),
                    source: "coordinator"
                )
            } else {
                selection = try ContinuousBatchingSignedPolicy.verify(
                    policyData: policyData,
                    signatureData: signatureData,
                    catalog: catalog,
                    trustedKeyring: keyring,
                    now: now(),
                    source: "coordinator"
                )
            }
            return ContinuousBatchingPolicyLoadResult(
                selection: selection,
                status: .liveVerified,
                policySHA256: Self.candidateCatalogSHA256(bytes: policyData),
                signerKeyID: selection.signerKeyID
            )
        } catch let error as ContinuousBatchingSignedPolicyError {
            let status: ContinuousBatchingPolicyLoadStatus
            switch error {
            case .futureDated, .catalogMismatch, .rowMismatch:
                status = .updateRequiredFallback
            case .invalidJSON, .unknownField, .missingField, .wrongType, .invalidValue, .unsupported, .signatureInvalid:
                status = .integrityFailureFallback
            }
            return ContinuousBatchingPolicyLoadResult(
                selection: .emptyOff,
                status: status,
                policySHA256: Self.candidateCatalogSHA256(bytes: policyData),
                signerKeyID: nil
            )
        } catch {
            return ContinuousBatchingPolicyLoadResult(
                selection: .emptyOff,
                status: .integrityFailureFallback,
                policySHA256: Self.candidateCatalogSHA256(bytes: policyData),
                signerKeyID: nil
            )
        }
    }
}
