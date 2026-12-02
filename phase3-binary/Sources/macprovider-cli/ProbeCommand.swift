import ArgumentParser
import Foundation
import MacProviderCore

/// Runs a free, rate-limited, ownership-verified end-to-end live probe against
/// the configured Malibu provider (`POST /v1/providers/owner-self-probe`) at
/// $0 buyer charge, $0 provider credit, and 0 MALIBU emission
/// (Related: #2560 Track 4a).
struct ProbeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "probe",
        abstract: "Run a free owner live self-probe against this provider through Malibu."
    )

    @Flag(name: .long, help: "Send a live end-to-end $0 self-probe pinned to this provider.")
    var live: Bool = false

    @Option(name: .long, help: "Provider ID override (defaults to local configured provider ID).")
    var providerID: String?

    @Option(name: .long, help: "Optional model ID override for the live self-probe.")
    var model: String?

    @Option(name: .long, help: "Coordinator base URL override (defaults to configured coordinator_url or https://coordinator.malibu.tech).")
    var coordinatorURL: String?

    @Flag(name: .long, help: "Emit raw JSON response from the coordinator.")
    var json: Bool = false

    func run() async throws {
        guard live else {
            throw ValidationError("Pass --live to run a live end-to-end $0 owner self-probe (e.g. `malibu-cli probe --live`).")
        }
        let resolved = try ConfigLoader.load(
            cli: CLIOverrides(
                model: model,
                coordinatorURL: coordinatorURL
            )
        )
        let rawBase = coordinatorURL
            ?? resolved.coordinatorURL
            ?? "https://coordinator.malibu.tech"
        let trimmedBase = rawBase.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let httpBase: String
        if trimmedBase.hasPrefix("wss://") {
            httpBase = "https://" + trimmedBase.dropFirst("wss://".count)
        } else if trimmedBase.hasPrefix("ws://") {
            httpBase = "http://" + trimmedBase.dropFirst("ws://".count)
        } else {
            httpBase = trimmedBase
        }
        guard let baseComponents = URLComponents(string: httpBase),
              let scheme = baseComponents.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = baseComponents.host?.lowercased(), !host.isEmpty else {
            throw ValidationError("Invalid coordinator URL: \(rawBase)")
        }
        if scheme == "http", host != "127.0.0.1", host != "::1", host != "localhost" {
            throw ValidationError("Refusing to send provider bearer token over plaintext http:// to non-loopback host: \(host)")
        }
        var originComponents = URLComponents()
        originComponents.scheme = scheme
        originComponents.host = host
        originComponents.port = baseComponents.port
        originComponents.path = "/v1/providers/owner-self-probe"
        guard let probeURL = originComponents.url else {
            throw ValidationError("Could not build owner-self-probe URL from: \(rawBase)")
        }

        let token = resolved.providerToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !token.isEmpty else {
            throw ValidationError("No provider token configured. Enroll or sign in before running `malibu-cli probe --live`.")
        }

        var body: [String: Any] = [:]
        if let pid = (providerID ?? resolved.providerID)?.trimmingCharacters(in: .whitespacesAndNewlines), !pid.isEmpty {
            body["provider_id"] = pid
        }
        if let m = (model ?? resolved.model)?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
            body["model"] = m
        }

        var request = URLRequest(url: probeURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ValidationError("Unexpected response from \(probeURL.absoluteString)")
        }
        if json, let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        guard http.statusCode == 200 else {
            let detail = String(data: data, encoding: .utf8) ?? ""
            throw ValidationError("Owner live self-probe failed (HTTP \(http.statusCode)): \(detail)")
        }
        let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let ok = (parsed["ok"] as? Bool) ?? (parsed["allowed"] as? Bool) ?? false
        if !json {
            let pid = (parsed["provider_id"] as? String) ?? ""
            let modelName = (parsed["model"] as? String) ?? ""
            let latency = (parsed["latency_ms"] as? Int) ?? 0
            let preview = (parsed["response_preview"] as? String) ?? ""
            let reqID = (parsed["request_id"] as? String) ?? ""
            print("owner-self-probe: ok=\(ok) provider=\(pid) model=\(modelName) latency_ms=\(latency) owner_self_test=true zero_charge=true request_id=\(reqID) preview=\(preview)")
        }
        if !ok {
            let probeErr = (parsed["probe_error"] as? String) ?? "probe_failed"
            throw ValidationError("Owner live self-probe did not succeed: \(probeErr)")
        }
    }
}
