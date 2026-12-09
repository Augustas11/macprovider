import CryptoKit
import Foundation
import SwiftUI

struct MalibuNewsItem: Identifiable, Codable, Equatable, Sendable {
    enum Category: String, Codable, Sendable {
        case release
        case pricing
        case model
        case upgrade
        case network

        var label: String {
            switch self {
            case .release: return "New"
            case .pricing: return "Pricing"
            case .model: return "Models"
            case .upgrade: return "Upgrade"
            case .network: return "Network"
            }
        }

        var tint: Color {
            switch self {
            case .release: return .accentColor
            case .pricing: return .orange
            case .model: return .green
            case .upgrade: return .purple
            case .network: return .orange
            }
        }
    }

    let id: String
    let title: String
    let summary: String
    let category: Category
    let publishedAt: Date?
    let url: URL?
    let badgeLabel: String?
    let ctaLabel: String?
    let pricePill: String?

    init(
        id: String,
        title: String,
        summary: String,
        category: Category,
        publishedAt: Date? = nil,
        url: URL? = nil,
        badgeLabel: String? = nil,
        ctaLabel: String? = nil,
        pricePill: String? = nil
    ) {
        self.id = id
        self.title = ShellText.display(title, maxLength: 140)
        self.summary = ShellText.display(summary, maxLength: 360)
        self.category = category
        self.publishedAt = publishedAt
        if let url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil {
            self.url = url
        } else {
            self.url = nil
        }
        self.badgeLabel = badgeLabel.map { ShellText.display($0, maxLength: 20) }.flatMap { $0.isEmpty ? nil : $0 }
        self.ctaLabel = ctaLabel.map { ShellText.display($0, maxLength: 32) }.flatMap { $0.isEmpty ? nil : $0 }
        self.pricePill = pricePill.map { ShellText.display($0, maxLength: 36) }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

private final class UpdatesNewsNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Fetches published Malibu announcements, pricing updates, and new models
/// from https://malibu.tech/news.json with a 256 KiB cap, ETag caching,
/// persistent disk cache fallback, and internal-name filtering.
@MainActor
final class UpdatesNewsStore: ObservableObject {
    static let newsFeedURL = URL(string: "https://malibu.tech/news.json")!
    private static let siteBaseURL = URL(string: "https://malibu.tech")!

    // Lowercase SHA-256 digests of internal codenames, host packages, and
    // non-public terms that must never render in user-facing news.
    private static let forbiddenTermHashes: Set<String> = [
        "7f3fa48ca885678134842fa7456f3ece53a97f843b610185d900ac4e467c7490",
        "06cb75f132725b4bb3365dbbe3bed8c53075c49f4fc4b63dc4b91acde5695d3d",
        "1581e27de87bffae0bd4d745cd7964e68528d7a83e2e4c259a782d275df6f558",
        "7b76de4c4c1b010360347fd7ade4fef30dd4f18383ad110827bdec46685525f6",
        "f5a46d562f4068b8db71485cc9d30a7f0fe39da0014d8e785e48a1aea0c2448d",
        "1fd6196b17d25af9de6f0f8d676ed4b27dcb7c9de9a9764a0dd66f5525a16370",
        "d3fa2adc37ff95ea54d9e816e0c4c4ad462b88aa18000c30bc9d2ca1e1b0006d",
        "c618a193ffe9c7cac516f0797f69553f5b5c130637f9de8266a1fe61ff9fe07c",
        "6a9f40e7401ed0c5e3d5bf5afa7cdf14d97ba3e8c87cec141b656da840c98c51",
        "227655881fc8052373149ace0b1846c3ecfccb1c103cb76c616b76be1cf2b870",
        "39812cbf05c235595f09aa8652c42613c70475880da8eb354c9ba0d529ea0b75",
        "75993f3e8f7343272ba994dadcfd769695cec0fb7a23436d7425ead227b90cff",
        "26e3b2a5dc54dd5812fe7e6917172e2c9a70c72a0f5d2e97a5b8eb90434b7ffa",
        "ae78457f4e32bad8c7f25a1cf42f84e5df2e688496fe0085eaf293dbd1e37083",
        "3651d796ae2e5fb52c557ba40596ba5be2d5b5aa4732b4314941dc883fb2bda2",
        "ba9f31ebb8c6be6f435a360ed119d8dda08a0f4ccdf632a64878a2ae95b11426",
        "7f871cbf905f6e0cd598b11609f33f609e60a61892ac6b37e80cf1de282ee367",
        "77c836f4cc6fbe348b300fc638d834d93285e4f6e6c35b3541c847e1eb7d253a",
        "c286c3d354ca13a52014aa6133d8ab004a7985c03a703ac9e0b5a96f8883db23",
        "3ca800b667fe40d7579f7420fa497ccd8106be4581b0c364deacb74ae053ea2c",
    ]

    @Published private(set) var items: [MalibuNewsItem]
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var sourceNote: String?

    private let feedURL: URL
    private let cacheFileURL: URL?
    private let session: URLSession
    private let ownedSession: URLSession?
    private let preferences: AppPreferences
    private var cachedETag: String?
    private var lastFetchAttempt: Date?
    private var hasCachedDiskItems = false

    private static func makeEphemeralSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config, delegate: UpdatesNewsNoRedirect(), delegateQueue: nil)
    }

    static func defaultCacheFileURL() -> URL? {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return nil
        }
        return ProviderPaths.current.appSupport.appendingPathComponent("news-cache.json")
    }

    init(
        feedURL: URL = UpdatesNewsStore.newsFeedURL,
        cacheFileURL: URL? = UpdatesNewsStore.defaultCacheFileURL(),
        session: URLSession? = nil,
        preferences: AppPreferences = .shared
    ) {
        self.feedURL = feedURL
        self.cacheFileURL = cacheFileURL
        if let session {
            self.session = session
            self.ownedSession = nil
        } else {
            let ephemeral = Self.makeEphemeralSession()
            self.session = ephemeral
            self.ownedSession = ephemeral
        }
        self.preferences = preferences
        if let cacheFileURL,
           let cachedData = try? Data(contentsOf: cacheFileURL),
           let cachedItems = Self.parseNewsFeed(cachedData),
           !cachedItems.isEmpty {
            self.items = cachedItems
            self.hasCachedDiskItems = true
        } else {
            self.items = Self.bundledHighlights
            self.hasCachedDiskItems = false
        }
    }

    deinit {
        ownedSession?.invalidateAndCancel()
    }

    var hasUnread: Bool {
        guard let latest = items.first?.id else { return false }
        return preferences.lastSeenNewsID != latest
    }

    func markSeen() {
        guard let latest = items.first?.id else { return }
        if preferences.lastSeenNewsID != latest {
            preferences.setLastSeenNewsID(latest)
        }
    }

    func refresh(force: Bool = false) async {
        guard !isRefreshing else { return }
        if !force, let lastFetchAttempt, Date().timeIntervalSince(lastFetchAttempt) < 300 {
            return
        }
        isRefreshing = true
        lastFetchAttempt = Date()
        defer { isRefreshing = false }

        if let result = await fetchPublishedFeed() {
            items = result.items
            if let data = result.rawData {
                persistCache(data)
                hasCachedDiskItems = true
            }
            lastUpdated = Date()
            sourceNote = nil
            return
        }

        if hasCachedDiskItems {
            sourceNote = lastUpdated == nil ? "Showing cached news (offline)." : nil
        } else {
            sourceNote = items == Self.bundledHighlights ? "Showing bundled highlights (offline)." : nil
        }
    }

    private func persistCache(_ data: Data) {
        guard let cacheFileURL, data.count <= 256 * 1024 else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: cacheFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: cacheFileURL, options: [.atomic])
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheFileURL.path)
        } catch {
            // Non-fatal: in-memory items remain valid for this session.
        }
    }

    private func fetchPublishedFeed() async -> (items: [MalibuNewsItem], rawData: Data?)? {
        var request = URLRequest(url: feedURL)
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let cachedETag, lastUpdated != nil {
            request.setValue(cachedETag, forHTTPHeaderField: "If-None-Match")
        }
        guard let (data, response) = try? await LatestReleaseClient.boundedData(for: request, session: session),
              let http = response as? HTTPURLResponse else {
            return nil
        }
        if http.statusCode == 304 {
            return (lastUpdated != nil || hasCachedDiskItems) && !items.isEmpty ? (items, nil) : nil
        }
        guard (200..<300).contains(http.statusCode),
              let parsed = Self.parseNewsFeed(data),
              !parsed.isEmpty else {
            return nil
        }
        if let etag = http.value(forHTTPHeaderField: "ETag") {
            cachedETag = etag
        }
        return (parsed, data)
    }

    static func validatedExternalURL(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return nil
        }
        if trimmed.hasPrefix("/") {
            guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("/\\"),
                  let resolved = URL(string: trimmed, relativeTo: siteBaseURL)?.absoluteURL,
                  let components = URLComponents(url: resolved, resolvingAgainstBaseURL: false),
                  components.scheme?.lowercased() == "https",
                  components.user == nil,
                  components.password == nil,
                  let host = components.host, !host.isEmpty else {
                return nil
            }
            return components.url
        }
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host, !host.isEmpty else {
            return nil
        }
        return components.url
    }

    static func containsForbiddenTerm(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("/users/") { return true }
        var tokens: [String] = []
        var current = ""
        for ch in lower {
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_") {
                current.append(ch)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }

        for i in tokens.indices {
            let tok = tokens[i]
            if forbiddenTermHashes.contains(sha256Hex(tok)) { return true }
            if tok.contains("-") || tok.contains("_") {
                for part in tok.split(whereSeparator: { $0 == "-" || $0 == "_" }) {
                    if forbiddenTermHashes.contains(sha256Hex(String(part))) { return true }
                }
            }
            if i + 1 < tokens.count {
                let bigram = "\(tok) \(tokens[i + 1])"
                if forbiddenTermHashes.contains(sha256Hex(bigram)) { return true }
            }
        }
        return false
    }

    private static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func parseDate(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = isoFrac.date(from: raw) { return parsed }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let parsed = iso.date(from: raw) { return parsed }

        let dayFmt = DateFormatter()
        dayFmt.locale = Locale(identifier: "en_US_POSIX")
        dayFmt.timeZone = TimeZone(secondsFromGMT: 0)
        dayFmt.dateFormat = "yyyy-MM-dd"
        return dayFmt.date(from: raw)
    }

    private static func mapCategory(badge: String?, legacyCategory: String?) -> MalibuNewsItem.Category {
        if let badgeUpper = badge?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), !badgeUpper.isEmpty {
            switch badgeUpper {
            case "PRICING": return .pricing
            case "MODEL", "MODELS": return .model
            case "UPGRADE": return .upgrade
            case "NEW", "RELEASE", "MAC APP": return .release
            case "LIVE", "SECURITY", "NETWORK": return .network
            default: break
            }
        }
        if let cat = legacyCategory?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let resolved = MalibuNewsItem.Category(rawValue: cat) {
            return resolved
        }
        return .network
    }

    static func parseNewsFeed(_ data: Data) -> [MalibuNewsItem]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawItems = root["items"] as? [[String: Any]] else {
            return nil
        }
        let parsed: [MalibuNewsItem] = rawItems.prefix(20).compactMap { entry in
            if let surfaces = entry["surfaces"] as? [String], !surfaces.contains("macos_app") {
                return nil
            }
            guard let id = (entry["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
                  let title = (entry["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                  let summary = (entry["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return nil
            }
            let badge = (entry["badge"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let ctaLabel = ((entry["cta_label"] as? String) ?? (entry["cta"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let rawUrl = (entry["cta_url"] as? String) ?? (entry["url"] as? String)
            let pricePill = ((entry["price_pill"] as? String) ?? (entry["pill"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let combined = [id, title, summary, badge ?? "", ctaLabel ?? "", rawUrl ?? "", pricePill ?? ""].joined(separator: " ")
            if containsForbiddenTerm(combined) {
                return nil
            }

            let cat = mapCategory(badge: badge, legacyCategory: entry["category"] as? String)
            let date = parseDate((entry["date"] as? String) ?? (entry["published_at"] as? String))
            let url = validatedExternalURL(rawUrl)

            return MalibuNewsItem(
                id: id,
                title: title,
                summary: summary,
                category: cat,
                publishedAt: date,
                url: url,
                badgeLabel: badge,
                ctaLabel: ctaLabel,
                pricePill: pricePill
            )
        }
        return parsed.isEmpty ? nil : parsed
    }

    static let bundledHighlights: [MalibuNewsItem] = [
        MalibuNewsItem(
            id: "deepseek-v41-flash-plans-2026-12-09",
            title: "DeepSeek V4.1 Flash at $0.014/$0.105 per 1M on Malibu Plans",
            summary: "95% off DeepSeek $0.30/$1.20 API, 24/7 on Malibu Plans: deposit $19 for Builder Plan and keep 100% as non-expiring universal credits.",
            category: .pricing,
            publishedAt: parseDate("2026-12-09"),
            url: URL(string: "https://malibu.tech/plans/"),
            badgeLabel: "PRICING",
            ctaLabel: "See Plans",
            pricePill: "$0.014 / 1M"
        ),
        MalibuNewsItem(
            id: "malibu-plans-live-2026-12-09",
            title: "Malibu Plans are live: $9 Starter & $19 Builder",
            summary: "$0 effective fee, and 100% of your Base USDC deposit stays as non-expiring universal credits across 52+ models.",
            category: .release,
            publishedAt: parseDate("2026-12-09"),
            url: URL(string: "https://malibu.tech/plans/"),
            badgeLabel: "NEW",
            ctaLabel: "See Plans",
            pricePill: "$0 fee"
        ),
        MalibuNewsItem(
            id: "glm-53-flash-free-pool-2026-12-09",
            title: "1M free tokens/day on GLM-5.3-Flash Uncensored",
            summary: "Call GLM-5.3-Flash Uncensored immediately in Console or over the API with 1M free tokens per day (no card required).",
            category: .model,
            publishedAt: parseDate("2026-12-09"),
            url: URL(string: "https://malibu.tech/console/"),
            badgeLabel: "MODEL",
            ctaLabel: "Try in Console",
            pricePill: "1M free/day"
        ),
    ]
}

struct UpdatesNewsPopover: View {
    @ObservedObject var agent: MalibuAgent
    @ObservedObject var store: UpdatesNewsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Updates & News")
                    .font(.headline)
                Spacer()
                if store.isRefreshing {
                    ProgressView().controlSize(.small)
                }
                Button {
                    Task { await store.refresh(force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(store.isRefreshing)
                .help("Refresh updates and news")
            }

            // Software auto-update status line + 1-click install when available.
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Malibu \(DiagnosticsPresentation.appVersion)")
                        .font(.callout.weight(.medium))
                    Text(AgentSnapshotPresenter.cliUpdateStatusLine(agent.snapshot) ?? "Updates automatically")
                        .font(.caption)
                        .foregroundStyle(agent.snapshot.cliUpdateLastError == nil ? Color.secondary : Color.red)
                }
                Spacer()
                if AgentSnapshotPresenter.updateAvailable(agent.snapshot) {
                    Button(agent.snapshot.cliUpdateInProgress ? "Installing…" : "Install update") {
                        Task { await agent.updateCLINow() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(agent.snapshot.cliUpdateInProgress || agent.snapshot.providerSoftwareRepairInProgress)
                }
            }
            .padding(10)
            .background(MalibuDesign.quietFill, in: RoundedRectangle(cornerRadius: 8))

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(store.items) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(item.badgeLabel ?? item.category.label)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(item.category.tint)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(item.category.tint.opacity(0.12), in: Capsule())
                                if let pill = item.pricePill {
                                    Text(pill)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(MalibuDesign.quietFill, in: Capsule())
                                }
                                if let date = item.publishedAt {
                                    Text(date.formatted(date: .abbreviated, time: .omitted))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let url = item.url {
                                    Link(item.ctaLabel ?? "Open", destination: url)
                                        .font(.caption2)
                                }
                            }
                            Text(item.title)
                                .font(.callout.weight(.semibold))
                            Text(item.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Divider()
                    }
                }
            }
            .frame(maxHeight: 280)

            if let note = store.sourceNote {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 360)
        .task {
            store.markSeen()
            await store.refresh()
            if !Task.isCancelled {
                store.markSeen()
            }
        }
        .accessibilityIdentifier("malibu.updates.popover")
    }
}
