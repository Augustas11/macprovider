import Foundation

/// Formats raw Hugging Face artifact slugs and API model IDs into concise,
/// human-readable names for the Malibu chat UI while leaving the canonical
/// model ID intact for routing and API requests.
enum ModelDisplayName {
    private static let droppedPackagingTokens: Set<String> = [
        "mlx", "gguf", "bf16", "fp16", "fp8", "mxfp4",
        "oq4", "oq4e", "oq8", "q4", "q8", "q4_k_m", "q8_0",
        "mtp", "dflash", "dflash2", "dspark", "dwq", "gs32", "gs64",
    ]

    private static let canonicalCasing: [String: String] = [
        "ai": "AI",
        "claude": "Claude",
        "codestral": "Codestral",
        "deepseek": "DeepSeek",
        "devstral": "Devstral",
        "gemini": "Gemini",
        "gemma": "Gemma",
        "glm": "GLM",
        "gpt": "GPT",
        "kimi": "Kimi",
        "llama": "Llama",
        "llm": "LLM",
        "minimax": "MiniMax",
        "mistral": "Mistral",
        "moe": "MoE",
        "oss": "OSS",
        "qwen": "Qwen",
        "qwen2": "Qwen2",
        "qwen2.5": "Qwen2.5",
        "qwen3": "Qwen3",
        "qwen3.5": "Qwen3.5",
        "r1": "R1",
        "v2": "V2",
        "v3": "V3",
        "v4": "V4",
        "vl": "VL",
    ]

    static func format(_ modelID: String, explicitDisplayName: String? = nil) -> String {
        if let explicit = sanitizedExplicit(explicitDisplayName) {
            return explicit
        }

        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return modelID }

        if let starter = LocalStarterModel.catalog.first(where: { $0.id == trimmed })
            ?? LocalStarterModel.catalog.first(where: { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return starter.displayName
        }

        let basename: String
        if let slash = trimmed.lastIndex(of: "/") {
            let suffix = trimmed[trimmed.index(after: slash)...]
            basename = suffix.isEmpty ? trimmed : String(suffix)
        } else {
            basename = trimmed
        }

        let rawTokens = basename
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map(String.init)
            .filter { !$0.isEmpty }

        guard !rawTokens.isEmpty else { return basename }

        var parts: [String] = []
        var bitSuffix: String?

        for token in rawTokens {
            let lower = token.lowercased()
            if droppedPackagingTokens.contains(lower) {
                continue
            }
            if let bits = parseBitQuantToken(lower) {
                bitSuffix = "(\(bits)-bit)"
                continue
            }
            parts.append(formatToken(token, lower: lower))
        }

        if parts.isEmpty {
            return basename
        }
        if let bitSuffix {
            parts.append(bitSuffix)
        }
        return parts.joined(separator: " ")
    }

    private static func sanitizedExplicit(_ value: String?) -> String? {
        guard let raw = value else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return trimmed
    }

    private static func parseBitQuantToken(_ lower: String) -> String? {
        guard lower.hasSuffix("bit"), lower.count > 3 else { return nil }
        let digits = lower.dropLast(3)
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber) else { return nil }
        return String(digits)
    }

    private static func formatToken(_ token: String, lower: String) -> String {
        if let known = canonicalCasing[lower] {
            return known
        }
        if isParameterSizeToken(lower) {
            return token.uppercased()
        }
        let letters = token.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return token }

        let allLower = letters.allSatisfy { CharacterSet.lowercaseLetters.contains($0) }
        let allUpper = letters.allSatisfy { CharacterSet.uppercaseLetters.contains($0) }
        if allLower || (allUpper && letters.count >= 4) {
            return token.prefix(1).uppercased() + token.dropFirst().lowercased()
        }
        return token
    }

    private static func isParameterSizeToken(_ lower: String) -> Bool {
        guard lower.hasSuffix("b"), lower.count >= 2 else { return false }
        var body = lower.dropLast()
        if body.first == "a", body.count >= 2 {
            body = body.dropFirst()
        }
        guard !body.isEmpty, body.contains(where: \.isNumber) else { return false }
        return body.allSatisfy { $0.isNumber || $0 == "." }
    }
}
