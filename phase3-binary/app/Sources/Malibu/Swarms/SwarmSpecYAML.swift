import Foundation

struct SwarmSpecYAMLError: Error, LocalizedError, Equatable, Sendable {
    let line: Int
    let reason: String

    var errorDescription: String? { "Swarm spec line \(line): \(reason)" }
}

/// The YAML subset a swarm spec needs: `key: value` lines and one level of lists whose
/// items are `key: value` lines. Anchors, tags, flow collections, block text and deeper
/// nesting are refused, so a file never means more than it shows.
enum SwarmSpecYAML {
    static func text(for spec: SwarmSpecPortable) throws -> String {
        guard let root = try JSONSerialization.jsonObject(with: JSONEncoder().encode(spec)) as? [String: Any] else {
            throw SwarmSpecImportError.malformed
        }
        var scalars: [String] = []
        var lists: [String] = []
        for (key, value) in root.sorted(by: { $0.key < $1.key }) {
            guard let items = value as? [[String: Any]] else {
                scalars.append("\(key): \(try quoted(value))")
                continue
            }
            lists.append("\(key):")
            for item in items {
                for (index, entry) in item.sorted(by: { $0.key < $1.key }).enumerated() {
                    lists.append("\(index == 0 ? "  - " : "    ")\(entry.key): \(try quoted(entry.value))")
                }
            }
        }
        return (scalars + lists).joined(separator: "\n") + "\n"
    }

    /// A JSON scalar is also a YAML one, once the characters YAML does not print are escaped.
    private static func quoted(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self).unicodeScalars.map { scalar -> String in
            switch scalar.value {
            case 0x7F ... 0x9F, 0x2028, 0x2029, 0xFEFF: return String(format: "\\u%04x", scalar.value)
            default: return String(scalar)
            }
        }.joined()
    }

    /// Converts a spec to JSON for the one decoder both formats share.
    static func json(from yaml: Data) throws -> Data {
        var root: [String: Any] = [:]
        /// The top-level key without a value: only list items may follow it.
        var openKey: String?
        var items: [[String: Any]] = []
        var dashIndent = 0
        var itemIndent = 0
        var started = false
        func closeList() {
            if let openKey, !items.isEmpty { root[openKey] = items }
            items = []
        }

        for (index, raw) in yaml.split(separator: 0x0A, omittingEmptySubsequences: false).enumerated() {
            let number = index + 1
            var bytes = Array(raw)
            if bytes.last == 0x0D { bytes.removeLast() }
            while bytes.last == 0x20 { bytes.removeLast() }
            let indent = bytes.prefix { $0 == 0x20 }.count
            let content = Array(bytes.dropFirst(indent))
            guard let first = content.first, first != UInt8(ascii: "#") else { continue }
            guard !content.contains(where: { $0 < 0x20 || $0 == 0x7F }) else {
                throw SwarmSpecYAMLError(line: number, reason: "Tabs and control characters are not allowed.")
            }
            defer { started = true }
            if !started, content == Array("---".utf8) { continue }

            if content.starts(with: "- ".utf8) {
                guard openKey != nil else { throw SwarmSpecYAMLError(line: number, reason: "This list does not belong to a key.") }
                guard items.isEmpty || indent == dashIndent else {
                    throw SwarmSpecYAMLError(line: number, reason: "List items must line up.")
                }
                let entry = Array(content.dropFirst().drop { $0 == 0x20 })
                dashIndent = indent
                itemIndent = indent + content.count - entry.count
                var item: [String: Any] = [:]
                _ = try add(entry, to: &item, line: number)
                items.append(item)
            } else if indent == 0 {
                closeList()
                let (key, hasValue) = try add(content, to: &root, line: number)
                openKey = hasValue ? nil : key
            } else {
                guard !items.isEmpty, indent == itemIndent else {
                    throw SwarmSpecYAMLError(line: number, reason: "Unexpected indentation.")
                }
                _ = try add(content, to: &items[items.count - 1], line: number)
            }
        }
        closeList()
        return try JSONSerialization.data(withJSONObject: root)
    }

    private static func add(
        _ entry: [UInt8], to object: inout [String: Any], line: Int
    ) throws -> (key: String, hasValue: Bool) {
        let keyBytes = Array(entry.prefix { $0 != UInt8(ascii: ":") })
        let rest = Array(entry.dropFirst(keyBytes.count + 1))
        guard keyBytes.count < entry.count, !keyBytes.isEmpty,
              keyBytes.allSatisfy({ (0x61 ... 0x7A).contains($0) || $0 == UInt8(ascii: "_") }),
              rest.isEmpty || rest[0] == 0x20
        else { throw SwarmSpecYAMLError(line: line, reason: "Expected \"key: value\".") }
        let key = String(decoding: keyBytes, as: UTF8.self)
        guard object[key] == nil else { throw SwarmSpecYAMLError(line: line, reason: "\"\(key.prefix(64))\" is repeated.") }
        let value = Array(rest.drop { $0 == 0x20 })
        object[key] = try scalar(value, line: line)
        return (key, !value.isEmpty)
    }

    private static func scalar(_ bytes: [UInt8], line: Int) throws -> Any {
        guard let first = bytes.first, let text = String(bytes: bytes, encoding: .utf8) else {
            guard bytes.isEmpty else { throw SwarmSpecYAMLError(line: line, reason: "The text is not UTF-8.") }
            return NSNull()
        }
        if first == UInt8(ascii: "\"") {
            guard let value = try? JSONDecoder().decode(String.self, from: Data(bytes)) else {
                throw SwarmSpecYAMLError(line: line, reason: "The quoted text is not valid.")
            }
            return value
        }
        if first == UInt8(ascii: "'") {
            let inner = String(decoding: bytes.dropFirst().dropLast(), as: UTF8.self)
            guard bytes.count >= 2, bytes.last == first,
                  !inner.replacingOccurrences(of: "''", with: "", options: .literal).utf8.contains(first)
            else { throw SwarmSpecYAMLError(line: line, reason: "The quoted text is not valid.") }
            return inner.replacingOccurrences(of: "''", with: "'", options: .literal)
        }
        switch text {
        case "true": return true
        case "false": return false
        case "null", "~": return NSNull()
        default: break
        }
        if let number = Int(text), String(number) == text { return number }
        // YAML versions disagree on words such as `no` and on other numbers, so those need quotes.
        guard bytes.allSatisfy({ $0 >= 0x80 || !"#&*!|`{}[]\"'%@".utf8.contains($0) }),
              (0x41 ... 0x5A).contains(first) || (0x61 ... 0x7A).contains(first) || first >= 0x80,
              !text.contains(": "), !text.hasSuffix(":"),
              !["y", "n", "yes", "no", "on", "off", "true", "false", "null"].contains(text.lowercased())
        else { throw SwarmSpecYAMLError(line: line, reason: "Put this value in double quotes, on one line.") }
        return text
    }
}
