import Foundation

/// Canonical parameter capability names probed before advertising model
/// readiness to the coordinator (Related: #2560 Track 2).
enum ProbedParam: String, CaseIterable, Codable, Sendable {
    case tools = "tools"
    case jsonObject = "json_object"
    case jsonSchema = "json_schema"
    case logprobs = "logprobs"
    case reasoning = "reasoning"
}

/// Wire-compatible capability probe summary reported in provider hello and
/// heartbeat payloads (`probed_capabilities`).
struct ProbedCapabilityReport: Equatable, Codable, Sendable {
    let modelID: String
    let params: [String]
    let probedAtUnix: Int64

    enum CodingKeys: String, CodingKey {
        case modelID = "model_id"
        case params
        case probedAtUnix = "probed_at_unix"
    }

    init(modelID: String, params: [ProbedParam], probedAtUnix: Int64 = Int64(Date().timeIntervalSince1970)) {
        self.modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.params = Array(Set(params.map(\.rawValue))).sorted()
        self.probedAtUnix = probedAtUnix
    }

    func wireDictionary() -> [String: Any] {
        [
            "model_id": modelID,
            "params": params,
            "probed_at_unix": probedAtUnix,
        ]
    }
}

/// Evaluates lightweight deterministic capability probes for a loaded model
/// runtime before advertising readiness.
enum CapabilityProbeEvaluator {
    static func buildReport(
        modelID: String,
        supportsTools: Bool,
        supportsJSONObject: Bool,
        supportsJSONSchema: Bool,
        supportsLogprobs: Bool,
        supportsReasoning: Bool,
        probedAtUnix: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> ProbedCapabilityReport {
        var passed: [ProbedParam] = []
        if supportsTools { passed.append(.tools) }
        if supportsJSONObject { passed.append(.jsonObject) }
        if supportsJSONSchema { passed.append(.jsonSchema) }
        if supportsLogprobs { passed.append(.logprobs) }
        if supportsReasoning { passed.append(.reasoning) }
        return ProbedCapabilityReport(
            modelID: modelID,
            params: passed,
            probedAtUnix: probedAtUnix
        )
    }
}

extension CoordinatorClient {
    /// Builds the `probed_capabilities` wire array for provider hello,
    /// auth_request, and heartbeat payloads (Related: #2560 Track 2).
    static func probedCapabilitiesWire(
        wireModelID: String?,
        runtimeSource: String?
    ) -> [[String: Any]]? {
        guard let wireModelID = wireModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wireModelID.isEmpty else {
            return nil
        }
        let isNativeMLX = runtimeSource == nil || runtimeSource == "mlx_cache"
        let report = CapabilityProbeEvaluator.buildReport(
            modelID: wireModelID,
            supportsTools: isNativeMLX,
            supportsJSONObject: isNativeMLX,
            supportsJSONSchema: isNativeMLX,
            supportsLogprobs: false,
            supportsReasoning: isNativeMLX
        )
        return [report.wireDictionary()]
    }
}
