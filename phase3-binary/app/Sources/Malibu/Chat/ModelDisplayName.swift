import Foundation

/// Formats raw Hugging Face artifact slugs and API model IDs into concise,
/// human-readable names for the Malibu chat UI while leaving the canonical
/// model ID intact for routing and API requests.
enum ModelDisplayName {
    private static let droppedPackagingTokens: Set<String> = [
        "mlx", "gguf", "bf16", "fp16", "fp8", "mxfp4",
        "oq4", "oq4e", "oq8", "q4", "q8",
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

    static let maxExplicitDisplayNameUTF8Bytes = 256

    static func format(_ modelID: String, explicitDisplayName: String? = nil) -> String {
        if let explicit = sanitizedExplicitDisplayName(explicitDisplayName) {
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

        // Split on '-' first so multi-segment GGUF quant tags like Q4_K_M or
        // Q8_0 are recognized intact before splitting remaining '_' tokens.
        let hyphenSegments = basename
            .split(separator: "-")
            .map(String.init)
            .filter { !$0.isEmpty }

        guard !hyphenSegments.isEmpty else { return basename }

        var parts: [String] = []
        var bitSuffix: String?

        for segment in hyphenSegments {
            if isGGUFQuantSegment(segment.lowercased()) {
                continue
            }
            for token in segment.split(separator: "_").map(String.init) where !token.isEmpty {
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
        }

        if parts.isEmpty {
            return basename
        }
        if let bitSuffix {
            parts.append(bitSuffix)
        }
        return parts.joined(separator: " ")
    }

    /// Computes picker labels for a list of network models, disambiguating any
    /// distinct model IDs whose formatted names collide.
    static func pickerLabels(for models: [ConnectedModel]) -> [String: String] {
        var counts: [String: Int] = [:]
        var base: [String: String] = [:]
        for model in models {
            let label = model.humanReadableName
            base[model.id] = label
            counts[label, default: 0] += 1
        }
        var result: [String: String] = [:]
        for model in models {
            let label = base[model.id] ?? model.id
            if (counts[label] ?? 0) > 1 {
                result[model.id] = "\(label) (\(model.id))"
            } else {
                result[model.id] = label
            }
        }
        return result
    }

    /// Validates an explicit `display_name` from gateway metadata or callers,
    /// rejecting empty strings, overlong values, control characters, and Unicode
    /// format/bidi scalars (general category Cf) that could spoof picker labels.
    static func sanitizedExplicitDisplayName(_ value: String?) -> String? {
        guard let raw = value else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxExplicitDisplayNameUTF8Bytes else {
            return nil
        }
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) {
                return nil
            }
            let category = scalar.properties.generalCategory
            if category == .control || category == .format {
                return nil
            }
        }
        return trimmed
    }

    /// Matches GGUF quantization tags such as `q4_k_m`, `q5_k_s`, `q6_k`, `q8_0`, `iq4_xs`.
    private static func isGGUFQuantSegment(_ lower: String) -> Bool {
        let parts = lower.split(separator: "_")
        guard parts.count >= 2, let head = parts.first else { return false }
        let isQuantHead: Bool
        if head.hasPrefix("iq"), head.count >= 3, head.dropFirst(2).allSatisfy(\.isNumber) {
            isQuantHead = true
        } else if head.hasPrefix("q"), head.count >= 2, head.dropFirst().allSatisfy(\.isNumber) {
            isQuantHead = true
        } else {
            isQuantHead = false
        }
        guard isQuantHead else { return false }
        let tail = parts.dropFirst()
        let allowedTail: Set<Substring> = ["0", "1", "k", "s", "m", "l", "xl", "xs", "xxs", "nl"]
        return tail.allSatisfy { allowedTail.contains($0) }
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
