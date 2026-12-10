import Foundation

/// 2-Surface Product Boundary (AGENTS.md): buyer and API account screens live
/// in the Malibu Console on the web. Malibu.app links there instead of
/// rebuilding them in SwiftUI. The routes below are a contract with
/// `MalibuAI/malibu` (`test/console-deep-links.test.mjs`).
enum MalibuConsoleLink: String, CaseIterable, Identifiable {
    case balance
    case keys
    case activity
    case models

    static let base = URL(string: "https://malibu.tech/console/")!
    static let openInConsole = "Open in Malibu Console"

    var id: String { rawValue }

    var url: URL { Self.base.appendingPathComponent(rawValue) }

    var title: String {
        switch self {
        case .balance: return "Add credits & billing"
        case .keys: return "API keys & budgets"
        case .activity: return "Activity & spend"
        case .models: return "Full model catalog"
        }
    }

    /// Opens Console chat with `model` selected (`/console/?model=<id>`).
    static func chat(model: String) -> URL {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#")
        let value = model.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return URL(string: base.absoluteString + "?model=" + value)!
    }
}
