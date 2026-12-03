import Darwin
import Foundation

/// Consolidates a Malibu.app swarm run into a secret-redacted ATIF v2.0 `.atif.jsonl`
/// NDJSON document (Harbor PR #4134 RFC 0004) with Malibu usage & receipt extensions.
enum SwarmATIFExport {
    static let schemaVersion = "2.0"

    static func encode(
        swarmID: String,
        swarmName: String,
        topology: SwarmTopology,
        seatStates: [SwarmSeatRunState],
        boardEvents: [SwarmBoardEvent],
        gradeResults: [UUID: SwarmGradeResult],
        winnerSeatID: String?,
        usageRollup: SwarmUsageRollup?,
        exportedAt: Date = Date()
    ) throws -> Data {
        let iso = ISO8601DateFormatter()
        var lines: [String] = []

        func appendJSON(_ object: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            guard let text = String(data: data, encoding: .utf8) else {
                throw SwarmStoreFailure.invalid
            }
            lines.append(text)
        }

        // 1. ATIF v2.0 meta header
        try appendJSON([
            "type": "meta",
            "schema_version": schemaVersion,
            "generator": "malibu-app",
            "swarm_id": swarmID,
            "topology": topology.rawValue,
            "exported_at": iso.string(from: exportedAt),
        ])

        // 2. Session row
        var sessionRow: [String: Any] = [
            "type": "session",
            "session_id": swarmID,
            "swarm_name": redactSecrets(swarmName),
            "seat_count": seatStates.count,
        ]
        if let winnerSeatID {
            sessionRow["winner_seat_id"] = winnerSeatID
        }
        try appendJSON(sessionRow)

        // 3. Per-seat trajectory rows (with Legion grade metadata when present)
        for state in seatStates {
            var traj: [String: Any] = [
                "type": "trajectory",
                "session_id": swarmID,
                "trajectory_id": "\(swarmID):\(state.seatID)",
                "seat_id": state.seatID,
                "agent_name": redactSecrets(state.agentName),
                "target": state.target.rawValue,
                "under_test": state.underTest,
                "is_lead": state.isLead,
                "status": state.status.rawValue,
            ]
            if let grade = gradeResults[state.id] {
                traj["grade_passed"] = grade.passed
                traj["grade_exit_code"] = Int(grade.exitCode)
                if let score = grade.score, score.isFinite {
                    traj["grade_score"] = score
                }
            }
            try appendJSON(traj)
        }

        // 4. Consolidated board step events
        for event in boardEvents {
            var step: [String: Any] = [
                "type": "step",
                "session_id": swarmID,
                "seq": event.seq,
                "event_type": event.type,
                "timestamp": iso.string(from: event.timestamp),
                "message": redactSecrets(event.message),
            ]
            if let seatID = event.seatID {
                step["trajectory_id"] = "\(swarmID):\(seatID)"
                step["seat_id"] = seatID
            }
            try appendJSON(step)
        }

        // 5. Malibu usage & verified receipt extension row
        if let usageRollup {
            var ext: [String: Any] = [
                "type": "extension",
                "extension": "malibu_swarm_usage",
                "session_id": swarmID,
                "usage_complete": usageRollup.usageComplete,
                "requests": usageRollup.requests,
                "completed_requests": usageRollup.completedRequests,
                "failed_requests": usageRollup.failedRequests,
                "prompt_tokens": usageRollup.promptTokens,
                "uncached_prompt_tokens": usageRollup.uncachedPromptTokens,
                "cached_prompt_tokens": usageRollup.cachedPromptTokens,
                "completion_tokens": usageRollup.completionTokens,
                "total_tokens": usageRollup.totalTokens,
                "cache_hit_ratio": usageRollup.cacheHitRatio.isFinite ? min(1.0, max(0.0, usageRollup.cacheHitRatio)) : 0.0,
                "complete_total_tokens": usageRollup.usageComplete ? (usageRollup.completeTotalTokens.map { $0 as Any } ?? NSNull()) : NSNull(),
                "receipt_ids": Array(Set(usageRollup.seats.flatMap(\.receiptIDs))).sorted(),
            ]
            try appendJSON(ext)
        }

        let joined = lines.joined(separator: "\n") + "\n"
        return Data(joined.utf8)
    }

    /// Writes exported ATIF v2.0 bytes atomically with 0600 permissions and O_NOFOLLOW.
    static func write(_ data: Data, to destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        let temp = dir.appendingPathComponent(".atif-export-\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SwarmStoreFailure.unsafeFile }
        var closed = false
        defer {
            if !closed { close(fd) }
            try? FileManager.default.removeItem(at: temp)
        }
        let ok = data.withUnsafeBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return true }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n <= 0 { return false }
                written += n
            }
            return true
        }
        guard ok, fchmod(fd, 0o600) == 0, fsync(fd) == 0 else { throw SwarmStoreFailure.unsafeFile }
        close(fd)
        closed = true
        guard rename(temp.path, destination.path) == 0 else { throw SwarmStoreFailure.unsafeFile }
    }

    /// Strips common API key / bearer token shapes so exported trajectories never leak credentials.
    static func redactSecrets(_ text: String) -> String {
        let rules: [(String, NSRegularExpression.Options)] = [
            ("(?:Bearer|Basic)\\s+[A-Za-z0-9._+/=\\-]{8,}", [.caseInsensitive]),
            ("mp_[A-Za-z0-9_\\-]{8,}", []),
            ("wses_[A-Za-z0-9_\\-]{8,}", []),
            ("sk-[A-Za-z0-9_\\-]{12,}", []),
            ("gh[pousr]_[A-Za-z0-9_]{16,}", []),
            ("github_pat_[A-Za-z0-9_]{16,}", []),
        ]
        var result = text
        for (pattern, options) in rules {
            if let regex = try? NSRegularExpression(pattern: pattern, options: options) {
                let range = NSRange(result.startIndex..., in: result)
                result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "[REDACTED]")
            }
        }
        return result
    }
}
