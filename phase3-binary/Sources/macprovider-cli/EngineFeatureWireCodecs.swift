import Foundation
import MacProviderCore

/// Codable IPC control payloads bridging `malibu-engine` and `macprovider-cli`
/// for native MTP telemetry/canary/reoffer (L10), ComputeScore (SPEC-036 FR-21),
/// fleet KV revocation (SPEC-037-R014), and privacy-class/relay-blind preparation (SPEC-049).

struct NativeMTPPublishedTupleOfferWire: Codable, Sendable, Equatable {
    struct RuntimeTupleWire: Codable, Sendable, Equatable {
        let modelID: String
        let modelHash: String
        let modelHashAlgorithm: String
        let providerRevision: String
        let runtimeRevision: String
        let tokenizerDigest: String
        let artifactDigest: String
        let manifestDigest: String
        let sidecarDigest: String
        let providerBinarySHA256: String
        let runtimeCDHash: String
        let cacheNamespace: String
        let stateDigest: String
        let proposalDepth: Int

        init(_ value: NativeMTPPublishedRuntimeTuple) {
            self.modelID = value.modelID
            self.modelHash = value.modelHash
            self.modelHashAlgorithm = value.modelHashAlgorithm
            self.providerRevision = value.providerRevision
            self.runtimeRevision = value.runtimeRevision
            self.tokenizerDigest = value.tokenizerDigest
            self.artifactDigest = value.artifactDigest
            self.manifestDigest = value.manifestDigest
            self.sidecarDigest = value.sidecarDigest
            self.providerBinarySHA256 = value.providerBinarySHA256
            self.runtimeCDHash = value.runtimeCDHash
            self.cacheNamespace = value.cacheNamespace
            self.stateDigest = value.stateDigest
            self.proposalDepth = value.proposalDepth
        }

        var runtimeValue: NativeMTPPublishedRuntimeTuple {
            NativeMTPPublishedRuntimeTuple(
                modelID: modelID,
                modelHash: modelHash,
                modelHashAlgorithm: modelHashAlgorithm,
                providerRevision: providerRevision,
                runtimeRevision: runtimeRevision,
                tokenizerDigest: tokenizerDigest,
                artifactDigest: artifactDigest,
                manifestDigest: manifestDigest,
                sidecarDigest: sidecarDigest,
                providerBinarySHA256: providerBinarySHA256,
                runtimeCDHash: runtimeCDHash,
                cacheNamespace: cacheNamespace,
                stateDigest: stateDigest,
                proposalDepth: proposalDepth
            )
        }
    }

    let targetGeneration: UInt64
    let providerRevision: String
    let runtimeRevision: String
    let runtimeTuple: RuntimeTupleWire
    let nativeMTPAdmissionTupleSHA256: String
    let servedSnapshotID: String
    let sidecarDigest: String
    let challengeBankReleaseID: String
    let challengeBankSHA256: String
    let challengeCorpusSHA256: String
    let selftestProfile: String
    let selftestPassDigest: String
    let selftestObservedAt: Date

    init(_ offer: NativeMTPPublishedTupleOffer) {
        self.targetGeneration = offer.targetGeneration
        self.providerRevision = offer.providerRevision
        self.runtimeRevision = offer.runtimeRevision
        self.runtimeTuple = RuntimeTupleWire(offer.runtimeTuple)
        self.nativeMTPAdmissionTupleSHA256 = offer.nativeMTPAdmissionTupleSHA256
        self.servedSnapshotID = offer.servedSnapshotID
        self.sidecarDigest = offer.sidecarDigest
        self.challengeBankReleaseID = offer.challengeBankReleaseID
        self.challengeBankSHA256 = offer.challengeBankSHA256
        self.challengeCorpusSHA256 = offer.challengeCorpusSHA256
        self.selftestProfile = offer.selftestProfile
        self.selftestPassDigest = offer.selftestPassDigest
        self.selftestObservedAt = offer.selftestObservedAt
    }

    var offerValue: NativeMTPPublishedTupleOffer {
        NativeMTPPublishedTupleOffer(
            targetGeneration: targetGeneration,
            providerRevision: providerRevision,
            runtimeRevision: runtimeRevision,
            runtimeTuple: runtimeTuple.runtimeValue,
            nativeMTPAdmissionTupleSHA256: nativeMTPAdmissionTupleSHA256,
            servedSnapshotID: servedSnapshotID,
            sidecarDigest: sidecarDigest,
            challengeBankReleaseID: challengeBankReleaseID,
            challengeBankSHA256: challengeBankSHA256,
            challengeCorpusSHA256: challengeCorpusSHA256,
            selftestProfile: selftestProfile,
            selftestPassDigest: selftestPassDigest,
            selftestObservedAt: selftestObservedAt
        )
    }
}

struct NativeMTPRuntimeTupleWire: Codable, Sendable, Equatable {
    let modelID: String
    let modelHash: String
    let modelHashAlgorithm: String
    let providerRevision: String
    let runtimeRevision: String
    let tokenizerDigest: String
    let artifactDigest: String
    let manifestDigest: String
    let sidecarDigest: String
    let providerBinarySHA256: String
    let runtimeCDHash: String
    let cacheNamespace: String
    let stateDigest: String
    let proposalDepth: Int

    init(_ value: CoordinatorClient.NativeMTPRuntimeTuplePayload) {
        self.modelID = value.modelID
        self.modelHash = value.modelHash
        self.modelHashAlgorithm = value.modelHashAlgorithm
        self.providerRevision = value.providerRevision
        self.runtimeRevision = value.runtimeRevision
        self.tokenizerDigest = value.tokenizerDigest
        self.artifactDigest = value.artifactDigest
        self.manifestDigest = value.manifestDigest
        self.sidecarDigest = value.sidecarDigest
        self.providerBinarySHA256 = value.providerBinarySHA256
        self.runtimeCDHash = value.runtimeCDHash
        self.cacheNamespace = value.cacheNamespace
        self.stateDigest = value.stateDigest
        self.proposalDepth = value.proposalDepth
    }

    var payloadValue: CoordinatorClient.NativeMTPRuntimeTuplePayload {
        CoordinatorClient.NativeMTPRuntimeTuplePayload(
            modelID: modelID,
            modelHash: modelHash,
            modelHashAlgorithm: modelHashAlgorithm,
            providerRevision: providerRevision,
            runtimeRevision: runtimeRevision,
            tokenizerDigest: tokenizerDigest,
            artifactDigest: artifactDigest,
            manifestDigest: manifestDigest,
            sidecarDigest: sidecarDigest,
            providerBinarySHA256: providerBinarySHA256,
            runtimeCDHash: runtimeCDHash,
            cacheNamespace: cacheNamespace,
            stateDigest: stateDigest,
            proposalDepth: proposalDepth
        )
    }
}

struct NativeMTPCanaryRequestWire: Codable, Sendable, Equatable {
    struct CountersWire: Codable, Sendable, Equatable {
        let acceptedTokens: UInt64
        let rejectedTokens: UInt64
        let bonusTokens: UInt64
        let committedTokens: UInt64
    }

    let requestID: String
    let providerID: String
    let assignedID: String
    let modelID: String
    let modelHash: String
    let modelHashAlgorithm: String
    let providerRevision: String
    let runtimeRevision: String
    let targetGeneration: UInt64
    let tokenizerDigest: String
    let artifactDigest: String
    let manifestDigest: String
    let sidecarDigest: String
    let providerBinarySHA256: String
    let runtimeCDHash: String
    let cacheNamespace: String
    let stateDigest: String
    let runtimeTuple: NativeMTPRuntimeTupleWire
    let challengeID: String
    let challengeCorpusSHA256: String
    let challengeBankSHA256: String
    let nativeMTPAdmissionTupleSHA256: String
    let servedSnapshotID: String
    let nativeMTPRuntimeTupleSHA256: String
    let expectedTokenIDSHA256: String
    let expectedTerminalReason: String
    let expectedCounters: CountersWire
    let expectedCommittedStateSHA256: String
    let nonce: String
    let requestDigest: String
    let issuedAt: String
    let expiresAt: String
    let promptTokenIDs: [Int]
    let maxCompletionTokens: Int
    let proposalDepth: Int

    init(_ request: CoordinatorClient.NativeMTPCanaryRequestPayload) {
        self.requestID = request.requestID
        self.providerID = request.providerID
        self.assignedID = request.assignedID
        self.modelID = request.modelID
        self.modelHash = request.modelHash
        self.modelHashAlgorithm = request.modelHashAlgorithm
        self.providerRevision = request.providerRevision
        self.runtimeRevision = request.runtimeRevision
        self.targetGeneration = request.targetGeneration
        self.tokenizerDigest = request.tokenizerDigest
        self.artifactDigest = request.artifactDigest
        self.manifestDigest = request.manifestDigest
        self.sidecarDigest = request.sidecarDigest
        self.providerBinarySHA256 = request.providerBinarySHA256
        self.runtimeCDHash = request.runtimeCDHash
        self.cacheNamespace = request.cacheNamespace
        self.stateDigest = request.stateDigest
        self.runtimeTuple = NativeMTPRuntimeTupleWire(request.runtimeTuple)
        self.challengeID = request.challengeID
        self.challengeCorpusSHA256 = request.challengeCorpusSHA256
        self.challengeBankSHA256 = request.challengeBankSHA256
        self.nativeMTPAdmissionTupleSHA256 = request.nativeMTPAdmissionTupleSHA256
        self.servedSnapshotID = request.servedSnapshotID
        self.nativeMTPRuntimeTupleSHA256 = request.nativeMTPRuntimeTupleSHA256
        self.expectedTokenIDSHA256 = request.expectedTokenIDSHA256
        self.expectedTerminalReason = request.expectedTerminalReason
        self.expectedCounters = CountersWire(
            acceptedTokens: request.expectedCounters.acceptedTokens,
            rejectedTokens: request.expectedCounters.rejectedTokens,
            bonusTokens: request.expectedCounters.bonusTokens,
            committedTokens: request.expectedCounters.committedTokens
        )
        self.expectedCommittedStateSHA256 = request.expectedCommittedStateSHA256
        self.nonce = request.nonce
        self.requestDigest = request.requestDigest
        self.issuedAt = request.issuedAt
        self.expiresAt = request.expiresAt
        self.promptTokenIDs = request.promptTokenIDs
        self.maxCompletionTokens = request.maxCompletionTokens
        self.proposalDepth = request.proposalDepth
    }

    var payloadValue: CoordinatorClient.NativeMTPCanaryRequestPayload {
        CoordinatorClient.NativeMTPCanaryRequestPayload(
            requestID: requestID,
            providerID: providerID,
            assignedID: assignedID,
            modelID: modelID,
            modelHash: modelHash,
            modelHashAlgorithm: modelHashAlgorithm,
            providerRevision: providerRevision,
            runtimeRevision: runtimeRevision,
            targetGeneration: targetGeneration,
            tokenizerDigest: tokenizerDigest,
            artifactDigest: artifactDigest,
            manifestDigest: manifestDigest,
            sidecarDigest: sidecarDigest,
            providerBinarySHA256: providerBinarySHA256,
            runtimeCDHash: runtimeCDHash,
            cacheNamespace: cacheNamespace,
            stateDigest: stateDigest,
            runtimeTuple: runtimeTuple.payloadValue,
            challengeID: challengeID,
            challengeCorpusSHA256: challengeCorpusSHA256,
            challengeBankSHA256: challengeBankSHA256,
            nativeMTPAdmissionTupleSHA256: nativeMTPAdmissionTupleSHA256,
            servedSnapshotID: servedSnapshotID,
            nativeMTPRuntimeTupleSHA256: nativeMTPRuntimeTupleSHA256,
            expectedTokenIDSHA256: expectedTokenIDSHA256,
            expectedTerminalReason: expectedTerminalReason,
            expectedCounters: CoordinatorClient.NativeMTPCanaryCountersPayload(
                acceptedTokens: expectedCounters.acceptedTokens,
                rejectedTokens: expectedCounters.rejectedTokens,
                bonusTokens: expectedCounters.bonusTokens,
                committedTokens: expectedCounters.committedTokens
            ),
            expectedCommittedStateSHA256: expectedCommittedStateSHA256,
            nonce: nonce,
            requestDigest: requestDigest,
            issuedAt: issuedAt,
            expiresAt: expiresAt,
            promptTokenIDs: promptTokenIDs,
            maxCompletionTokens: maxCompletionTokens,
            proposalDepth: proposalDepth
        )
    }
}

struct NativeMTPCanaryResultWire: Codable, Sendable, Equatable {
    let requestID: String
    let providerID: String
    let assignedID: String
    let requestDigest: String
    let resultDigest: String
    let targetGeneration: UInt64
    let providerRevision: String
    let runtimeRevision: String
    let challengeID: String
    let challengeBankSHA256: String
    let nonce: String
    let nativeMTPRuntimeTupleSHA256: String
    let expectedTokenIDSHA256: String
    let actualTokenIDSHA256: String
    let terminalReason: String
    let counters: NativeMTPCanaryRequestWire.CountersWire
    let committedStateSHA256: String
    let actualDecodePath: String
    let fallbackUsed: Bool
    let runtimeTuple: NativeMTPRuntimeTupleWire
    let diagnostic: String?

    init(_ result: CoordinatorClient.NativeMTPCanaryResultPayload) {
        self.requestID = result.requestID
        self.providerID = result.providerID
        self.assignedID = result.assignedID
        self.requestDigest = result.requestDigest
        self.resultDigest = result.resultDigest
        self.targetGeneration = result.targetGeneration
        self.providerRevision = result.providerRevision
        self.runtimeRevision = result.runtimeRevision
        self.challengeID = result.challengeID
        self.challengeBankSHA256 = result.challengeBankSHA256
        self.nonce = result.nonce
        self.nativeMTPRuntimeTupleSHA256 = result.nativeMTPRuntimeTupleSHA256
        self.expectedTokenIDSHA256 = result.expectedTokenIDSHA256
        self.actualTokenIDSHA256 = result.actualTokenIDSHA256
        self.terminalReason = result.terminalReason
        self.counters = NativeMTPCanaryRequestWire.CountersWire(
            acceptedTokens: result.counters.acceptedTokens,
            rejectedTokens: result.counters.rejectedTokens,
            bonusTokens: result.counters.bonusTokens,
            committedTokens: result.counters.committedTokens
        )
        self.committedStateSHA256 = result.committedStateSHA256
        self.actualDecodePath = result.actualDecodePath
        self.fallbackUsed = result.fallbackUsed
        self.runtimeTuple = NativeMTPRuntimeTupleWire(result.runtimeTuple)
        self.diagnostic = result.diagnostic
    }

    var payloadValue: CoordinatorClient.NativeMTPCanaryResultPayload {
        CoordinatorClient.NativeMTPCanaryResultPayload(
            requestID: requestID,
            providerID: providerID,
            assignedID: assignedID,
            requestDigest: requestDigest,
            resultDigest: resultDigest,
            targetGeneration: targetGeneration,
            providerRevision: providerRevision,
            runtimeRevision: runtimeRevision,
            challengeID: challengeID,
            challengeBankSHA256: challengeBankSHA256,
            nonce: nonce,
            nativeMTPRuntimeTupleSHA256: nativeMTPRuntimeTupleSHA256,
            expectedTokenIDSHA256: expectedTokenIDSHA256,
            actualTokenIDSHA256: actualTokenIDSHA256,
            terminalReason: terminalReason,
            counters: CoordinatorClient.NativeMTPCanaryCountersPayload(
                acceptedTokens: counters.acceptedTokens,
                rejectedTokens: counters.rejectedTokens,
                bonusTokens: counters.bonusTokens,
                committedTokens: counters.committedTokens
            ),
            committedStateSHA256: committedStateSHA256,
            actualDecodePath: actualDecodePath,
            fallbackUsed: fallbackUsed,
            runtimeTuple: runtimeTuple.payloadValue,
            diagnostic: diagnostic
        )
    }
}

struct ComputeScoreRequestWire: Codable, Sendable, Equatable {
    let scoreID: String
    let providerID: String
    let assignedID: String
    let modelID: String
    let weightsManifestSHA256: String
    let body: String
    let outputText: String
    let reasoningText: String
    let issuedAt: Date
    let expiresAt: Date

    init(_ req: ComputeScoreProtocol.Request) {
        self.scoreID = req.scoreID
        self.providerID = req.providerID
        self.assignedID = req.assignedID
        self.modelID = req.modelID
        self.weightsManifestSHA256 = req.weightsManifestSHA256
        self.body = req.body
        self.outputText = req.outputText
        self.reasoningText = req.reasoningText
        self.issuedAt = req.issuedAt
        self.expiresAt = req.expiresAt
    }

    var requestValue: ComputeScoreProtocol.Request {
        ComputeScoreProtocol.Request(
            scoreID: scoreID,
            providerID: providerID,
            assignedID: assignedID,
            modelID: modelID,
            weightsManifestSHA256: weightsManifestSHA256,
            body: body,
            outputText: outputText,
            reasoningText: reasoningText,
            issuedAt: issuedAt,
            expiresAt: expiresAt
        )
    }
}

struct ComputeScoreResultWire: Codable, Sendable, Equatable {
    let scoreID: String
    let providerID: String
    let assignedID: String
    let modelID: String
    let weightsManifestSHA256: String
    let status: String
    let promptTokens: Int
    let scoredTokens: Int
    let top1Matches: Int
    let sumLogprob: Double

    init(_ res: ComputeScoreProtocol.Result) {
        self.scoreID = res.scoreID
        self.providerID = res.providerID
        self.assignedID = res.assignedID
        self.modelID = res.modelID
        self.weightsManifestSHA256 = res.weightsManifestSHA256
        self.status = res.status.rawValue
        self.promptTokens = res.promptTokens
        self.scoredTokens = res.scoredTokens
        self.top1Matches = res.top1Matches
        self.sumLogprob = res.sumLogprob
    }

    func resultValue(for request: ComputeScoreProtocol.Request) -> ComputeScoreProtocol.Result {
        ComputeScoreProtocol.Result(
            request: request,
            status: ComputeScoreProtocol.Status(rawValue: status) ?? .unavailable,
            promptTokens: promptTokens,
            scoredTokens: scoredTokens,
            top1Matches: top1Matches,
            sumLogprob: sumLogprob
        )
    }
}

struct RelayBlindPreparedMetadataWire: Codable, Sendable, Equatable {
    let inputTokens: Int
    let modelID: String?
    let modelHash: String?
    let modelHashAlgorithm: String?
    let weightsManifestSHA256: String?
    let weightsManifestAlgorithm: String?
    let templateSupportsThinkingToggle: Bool
    let templateSupportsPreserveThinking: Bool
    let specDecodeGeneration: Int
}
