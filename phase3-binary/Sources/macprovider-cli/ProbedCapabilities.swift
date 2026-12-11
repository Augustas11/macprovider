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

    /// Evaluates deterministic capabilities for a loaded native MLX model
    /// runtime (Related: #2560 Track 2).
    ///
    /// Returns `nil` for unprobed external BYOM loopback runtimes so external
    /// engines are never falsely advertised or statically locked out.
    static func evaluateLoadedRuntime(
        wireModelID: String?,
        runtimeSource: String?,
        templateSupportsThinkingToggle: Bool,
        supportsTools: Bool,
        probedAtUnix: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> ProbedCapabilityReport? {
        guard let wireModelID = wireModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wireModelID.isEmpty,
              !CoordinatorClient.isBYOMLoopbackRuntimeSource(runtimeSource) else {
            return nil
        }
        // Native MLX runtimes enforce json_object and json_schema via
        // JSONSchemaValidator. They do not compute or return logprobs, so they
        // must not advertise it: the coordinator then refuses `logprobs: true`
        // instead of routing it here and billing an answer without logprobs.
        return buildReport(
            modelID: wireModelID,
            supportsTools: supportsTools,
            supportsJSONObject: true,
            supportsJSONSchema: true,
            supportsLogprobs: false,
            supportsReasoning: templateSupportsThinkingToggle,
            probedAtUnix: probedAtUnix
        )
    }
}

extension CoordinatorClient {
    /// Returns the provider's two-tier BYOM verification tier (`verified` or
    /// `custom`) for hello, auth_request, heartbeat, and local status payloads
    /// (Related: #2560 Track 1).
    static func verificationTier(
        runtimeSource: String?,
        catalogWarmSwapInvalidated: Bool = false
    ) -> String {
        if isBYOMLoopbackRuntimeSource(runtimeSource) || catalogWarmSwapInvalidated {
            return "custom"
        }
        return "verified"
    }

    /// Builds the `probed_capabilities` wire array for provider hello,
    /// auth_request, and heartbeat payloads (Related: #2560 Track 2).
    ///
    /// Returns `nil` unless an actual live `ProbedCapabilityReport` was
    /// executed for the loaded model so unprobed or external loopback runtimes
    /// are never statically locked out.
    static func probedCapabilitiesWire(
        wireModelID: String?,
        runtimeSource: String?,
        report: ProbedCapabilityReport? = nil
    ) -> [[String: Any]]? {
        _ = runtimeSource
        guard let wireModelID = wireModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wireModelID.isEmpty,
              let report,
              report.modelID.caseInsensitiveCompare(wireModelID) == .orderedSame else {
            return nil
        }
        return [report.wireDictionary()]
    }
}
