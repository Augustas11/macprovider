import Foundation

enum ProcessEnvironmentSanitizer {
    enum Error: Swift.Error, CustomStringConvertible, Equatable {
        case unsafeValue(String)

        var description: String {
            switch self {
            case let .unsafeValue(key):
                return "unsafe environment value for \(key)"
            }
        }
    }

    static func sanitized(
        from environment: [String: String] = ProcessInfo.processInfo.environment,
        extraEnvironment: [String: String] = [:]
    ) throws -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in environment {
            guard isAllowedInheritedKey(key) else { continue }
            guard isSafeValue(value) else { throw Error.unsafeValue(key) }
            result[key] = value
        }
        for (key, value) in extraEnvironment {
            guard isSafeKey(key), isSafeValue(value) else { throw Error.unsafeValue(key) }
            result[key] = value
        }
        return result
    }

    static func isBlockedEnvironmentKey(_ key: String) -> Bool {
        let upper = key.uppercased()
        if upper.hasPrefix("DYLD_") || upper.hasPrefix("LD_") {
            return true
        }
        return ["BASH_ENV", "ENV", "ZDOTDIR", "IFS"].contains(upper)
    }

    static func isSafeKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.utf8.count <= 128, !isBlockedEnvironmentKey(key) else {
            return false
        }
        let scalars = Array(key.unicodeScalars)
        guard let first = scalars.first else { return false }
        let isAlphaUnderscore: (UnicodeScalar) -> Bool = { s in
            (s.value >= 0x41 && s.value <= 0x5A)
                || (s.value >= 0x61 && s.value <= 0x7A)
                || s == "_"
        }
        let isAlnumUnderscore: (UnicodeScalar) -> Bool = { s in
            isAlphaUnderscore(s) || (s.value >= 0x30 && s.value <= 0x39)
        }
        return isAlphaUnderscore(first) && scalars.dropFirst().allSatisfy(isAlnumUnderscore)
    }

    static func isSafeValue(_ value: String) -> Bool {
        for scalar in value.unicodeScalars {
            if scalar.value == 0 || scalar.value == 0x7f || scalar.value < 0x20 {
                return false
            }
            if ";|&`$<>".unicodeScalars.contains(scalar) {
                return false
            }
        }
        return true
    }

    private static func isAllowedInheritedKey(_ key: String) -> Bool {
        switch key {
        case "PATH", "HOME", "USER", "TMPDIR", "LANG", "NSUnbufferedIO":
            return true
        default:
            return key.hasPrefix("LC_")
        }
    }
}
