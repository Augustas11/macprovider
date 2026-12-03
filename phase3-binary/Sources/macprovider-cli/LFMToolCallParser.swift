import Foundation
import MacProviderCore

/// The vendor's LFM template emits a list of keyword calls, not Python code.
/// Parse that bounded dialect without evaluating expressions or round-tripping
/// JSON numbers through floating point.
enum LFMToolCallParser {
    static let startMarker = "<|tool_call_start|>"
    static let endMarker = "<|tool_call_end|>"

    enum Invalid: Error { case syntax, limit, needMore }

    static func parse(_ text: String) throws -> [ToolCall] {
        do {
            return try parseFrame(text)
        } catch Invalid.needMore {
            // One-shot callers see a finished buffer. End of input there is
            // a syntax error. The streaming framer keeps needMore so it can wait.
            throw Invalid.syntax
        }
    }

    /// Same walk as `parse`. End of input throws `needMore` only while the
    /// open lexeme can still grow into a literal `parse` accepts. A bare
    /// token that cannot, or any other wrong byte, throws `syntax` or `limit`.
    private static func parseFrame(_ text: String) throws -> [ToolCall] {
        guard let start = text.range(of: startMarker) else { return [] }
        // Bound before copying into the byte parser. Argument limits are also
        // enforced independently after conversion and by the common parser.
        let body = text[start.upperBound...]
        guard body.utf8.count <= ToolCallParser.SPEC018_ARGUMENTS_PER_RESPONSE_BYTE_CAP + 65_536 else {
            throw Invalid.limit
        }
        var parser = Parser(bytes: Array(body.utf8))
        return try parser.calls()
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        mutating func calls() throws -> [ToolCall] {
            try require(91) // [
            var result: [ToolCall] = []
            var argumentBytes = 0
            guard !take(93) else { throw Invalid.syntax }
            while true {
                let name = try identifier()
                try require(40) // (
                var fields: [String] = []
                var keys = Set<String>()
                if !take(41) {
                    while true {
                        let key = try identifier()
                        guard keys.insert(key).inserted else { throw Invalid.syntax }
                        try require(61) // =
                        let json = try value(depth: 2, jsonOnly: false)
                        fields.append("\"\(key)\":" + json)
                        if take(41) { break }
                        try require(44)
                    }
                }
                let arguments = "{" + fields.joined(separator: ",") + "}"
                let count = arguments.utf8.count
                argumentBytes += count
                guard count <= ToolCallParser.SPEC018_ARGUMENTS_PER_CALL_BYTE_CAP,
                    argumentBytes <= ToolCallParser.SPEC018_ARGUMENTS_PER_RESPONSE_BYTE_CAP else {
                    throw Invalid.limit
                }
                let parsed = try StrictJSONParser.parse(
                    arguments, maxDepth: ToolCallParser.SPEC018_ARGUMENTS_MAX_JSON_DEPTH)
                guard ToolSelectionPolicy.supportsNumericDomain(parsed) else { throw Invalid.syntax }
                result.append(ToolCall(
                    id: "call_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""),
                    functionName: name, arguments: arguments))
                if take(93) { break }
                try require(44)
            }
            space()
            try literal(LFMToolCallParser.endMarker)
            space()
            guard index == bytes.count else { throw Invalid.syntax }
            return result
        }

        mutating func value(depth: Int, jsonOnly: Bool) throws -> String {
            guard depth <= ToolCallParser.SPEC018_ARGUMENTS_MAX_JSON_DEPTH else { throw Invalid.limit }
            space()
            guard index < bytes.count else { throw Invalid.needMore }
            switch bytes[index] {
            case 34: return try string(singleQuoted: false)
            case 39 where !jsonOnly: return try string(singleQuoted: true)
            case 91:
                index += 1
                var values: [String] = []
                if take(93) { return "[]" }
                while true {
                    values.append(try value(depth: depth + 1, jsonOnly: true))
                    if take(93) { return "[" + values.joined(separator: ",") + "]" }
                    try require(44)
                }
            case 123:
                index += 1
                var fields: [String] = []
                if take(125) { return "{}" }
                while true {
                    space()
                    let key = try string(singleQuoted: false)
                    try require(58)
                    fields.append(key + ":" + (try value(depth: depth + 1, jsonOnly: true)))
                    if take(125) { return "{" + fields.joined(separator: ",") + "}" }
                    try require(44)
                }
            default:
                let start = index
                while index < bytes.count, ![9, 10, 13, 32, 44, 41, 93, 125].contains(bytes[index]) {
                    index += 1
                }
                guard index > start else { throw Invalid.syntax }
                let token = String(decoding: bytes[start..<index], as: UTF8.self)
                // End of input only waits when this token can still grow into
                // a literal parse would accept. `1<|tool_call_end|>` and a
                // jsonOnly `'` cannot, so they must not hide the end marker.
                // `1`, `1e`, `-`, and `Tru` still wait. A delimited token is
                // left for the strict JSON check.
                if index == bytes.count, !Self.extendableLiteral(token, jsonOnly: jsonOnly) {
                    throw Invalid.syntax
                }
                if !jsonOnly {
                    switch token {
                    case "True": return "true"
                    case "False": return "false"
                    case "None": return "null"
                    default: break
                    }
                }
                // The final strict JSON parse rejects expressions, invalid
                // literals, nonfinite numbers and duplicate nested keys.
                return token
            }
        }

        mutating func string(singleQuoted: Bool) throws -> String {
            let quote: UInt8 = singleQuoted ? 39 : 34
            guard index < bytes.count else { throw Invalid.needMore }
            guard bytes[index] == quote else { throw Invalid.syntax }
            index += 1
            var output: [UInt8] = [34]
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                if byte == quote {
                    output.append(34)
                    return String(decoding: output, as: UTF8.self)
                }
                guard byte >= 32 else { throw Invalid.syntax }
                if byte == 92 {
                    guard index < bytes.count else { throw Invalid.needMore }
                    let escaped = bytes[index]
                    index += 1
                    if singleQuoted, escaped == 39 {
                        output.append(39)
                    } else {
                        guard [34, 47, 92, 98, 102, 110, 114, 116, 117].contains(escaped) else {
                            throw Invalid.syntax
                        }
                        output.append(contentsOf: [92, escaped])
                    }
                } else if singleQuoted, byte == 34 {
                    output.append(contentsOf: [92, 34])
                } else {
                    output.append(byte)
                }
            }
            throw Invalid.needMore
        }

        mutating func identifier() throws -> String {
            space()
            guard index < bytes.count else { throw Invalid.needMore }
            guard identifierStart(bytes[index]) else { throw Invalid.syntax }
            let start = index
            index += 1
            while index < bytes.count, identifierStart(bytes[index]) || (48...57).contains(bytes[index]) {
                index += 1
            }
            // The name can still grow. `class` at the end of a chunk may be
            // the prefix of `classic`, so a keyword check waits for a delimiter.
            guard index < bytes.count else { throw Invalid.needMore }
            let name = String(decoding: bytes[start..<index], as: UTF8.self)
            guard ToolCallGrammar.isLFMIdentifier(name) else { throw Invalid.syntax }
            return name
        }

        func identifierStart(_ byte: UInt8) -> Bool {
            byte == 95 || (65...90).contains(byte) || (97...122).contains(byte)
        }

        /// True when `token` is a prefix of a literal this value position accepts.
        /// JSON numbers, `true` / `false` / `null`, and, outside JSON, `True` /
        /// `False` / `None`.
        static func extendableLiteral(_ token: String, jsonOnly: Bool) -> Bool {
            if ["true", "false", "null"].contains(where: { $0.hasPrefix(token) }) {
                return true
            }
            if !jsonOnly, ["True", "False", "None"].contains(where: { $0.hasPrefix(token) }) {
                return true
            }
            return jsonNumberPrefix(token)
        }

        static func jsonNumberPrefix(_ token: String) -> Bool {
            let bytes = Array(token.utf8)
            var index = 0
            if index < bytes.count, bytes[index] == 45 {
                index += 1
                if index == bytes.count { return true }
            }
            guard index < bytes.count else { return false }
            if bytes[index] == 48 {
                index += 1
            } else if (49...57).contains(bytes[index]) {
                repeat {
                    index += 1
                } while index < bytes.count && (48...57).contains(bytes[index])
            } else {
                return false
            }
            if index == bytes.count { return true }
            if bytes[index] == 46 {
                index += 1
                if index == bytes.count { return true }
                guard (48...57).contains(bytes[index]) else { return false }
                repeat {
                    index += 1
                } while index < bytes.count && (48...57).contains(bytes[index])
                if index == bytes.count { return true }
            }
            guard bytes[index] == 101 || bytes[index] == 69 else { return false }
            index += 1
            if index == bytes.count { return true }
            if bytes[index] == 43 || bytes[index] == 45 {
                index += 1
                if index == bytes.count { return true }
            }
            guard index < bytes.count, (48...57).contains(bytes[index]) else { return false }
            repeat {
                index += 1
            } while index < bytes.count && (48...57).contains(bytes[index])
            return index == bytes.count
        }

        mutating func space() {
            while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
        }

        mutating func take(_ byte: UInt8) -> Bool {
            space()
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        mutating func require(_ byte: UInt8) throws {
            space()
            guard index < bytes.count else { throw Invalid.needMore }
            guard bytes[index] == byte else { throw Invalid.syntax }
            index += 1
        }

        mutating func literal(_ text: String) throws {
            let token = Array(text.utf8)
            let available = bytes.count - index
            if available < token.count {
                if bytes[index...].elementsEqual(token.prefix(available)) {
                    throw Invalid.needMore
                }
                throw Invalid.syntax
            }
            guard bytes[index..<(index + token.count)].elementsEqual(token) else {
                throw Invalid.syntax
            }
            index += token.count
        }
    }

    /// Streaming framer for the LFM tool-call dialect. A call is committed
    /// only when the end marker arrives inside the byte cap. A cap breach,
    /// a syntax error, or trailing junk fails closed and stays failed.
    struct StreamingFramer {
        enum Phase: String, Equatable {
            case scanning, inFrame, closed, failed
        }

        struct Step: Equatable {
            var from: Phase
            var to: Phase
        }

        private var buffer = ""
        private var committed: [ToolCall] = []
        private(set) var phase = Phase.scanning
        private(set) var trace: [Step] = []
        var recordTrace = false

        static let byteCap = ToolCallParser.SPEC018_ARGUMENTS_PER_RESPONSE_BYTE_CAP + 65_536

        static func allows(from: Phase, to: Phase) -> Bool {
            switch (from, to) {
            case (.scanning, .scanning), (.scanning, .inFrame), (.scanning, .closed), (.scanning, .failed):
                return true
            case (.inFrame, .inFrame), (.inFrame, .closed), (.inFrame, .failed):
                return true
            case (.closed, .closed), (.closed, .failed):
                return true
            case (.failed, .failed):
                return true
            default:
                return false
            }
        }

        mutating func feed(_ chunk: String) throws -> [ToolCall] {
            let before = phase
            defer {
                if recordTrace {
                    trace.append(Step(from: before, to: phase))
                }
            }
            switch phase {
            case .failed:
                throw Invalid.syntax
            case .closed:
                if chunk.utf8.allSatisfy(Self.isSpace) {
                    return committed
                }
                phase = .failed
                throw Invalid.syntax
            case .scanning, .inFrame:
                break
            }
            buffer += chunk
            return try advance()
        }

        private mutating func advance() throws -> [ToolCall] {
            guard let start = buffer.range(of: startMarker) else {
                buffer = Self.scanningSuffix(buffer)
                phase = .scanning
                return []
            }
            phase = .inFrame
            let body = buffer[start.upperBound...]
            if body.utf8.count > Self.byteCap {
                phase = .failed
                buffer = ""
                throw Invalid.limit
            }
            // The framer runs the same byte walk as parse. End of input waits
            // only while the open lexeme can still grow into a literal parse
            // accepts. A bare token that cannot, including a jsonOnly quote
            // or `1<|tool_call_end|>`, fails closed instead of hiding the marker.
            do {
                let calls = try LFMToolCallParser.parseFrame(buffer)
                committed = calls
                phase = .closed
                buffer = ""
                return calls
            } catch Invalid.needMore {
                return []
            } catch {
                phase = .failed
                buffer = ""
                throw error
            }
        }

        private static func isSpace(_ byte: UInt8) -> Bool {
            byte == 9 || byte == 10 || byte == 13 || byte == 32
        }

        /// Keep only the suffix that can still grow into the start marker.
        private static func scanningSuffix(_ buffer: String) -> String {
            let bytes = Array(buffer.utf8)
            let marker = Array(startMarker.utf8)
            let limit = min(bytes.count, marker.count - 1)
            var size = limit
            while size > 0 {
                if bytes.suffix(size).elementsEqual(marker.prefix(size)) {
                    return String(decoding: bytes.suffix(size), as: UTF8.self)
                }
                size -= 1
            }
            return ""
        }
    }
}
