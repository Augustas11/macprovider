import Foundation
import SwiftUI

struct MalibuNewsItem: Identifiable, Codable, Equatable, Sendable {
    enum Category: String, Codable, Sendable {
        case release
        case model
        case network

        var label: String {
            switch self {
            case .release: return "Release"
            case .model: return "Models"
            case .network: return "Network"
            }
        }

        var tint: Color {
            switch self {
            case .release: return .accentColor
            case .model: return .green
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

    init(
        id: String,
        title: String,
        summary: String,
        category: Category,
        publishedAt: Date? = nil,
        url: URL? = nil
    ) {
        self.id = id
        self.title = ShellText.display(title, maxLength: 120)
        self.summary = ShellText.display(summary, maxLength: 320)
        self.category = category
        self.publishedAt = publishedAt
        if let url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil {
            self.url = url
        } else {
            self.url = nil
        }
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

/// Fetches published Malibu network news, new models, and release highlights
/// with a 256 KiB cap, ETag caching, and graceful GitHub Releases + offline fallback.
@MainActor
final class UpdatesNewsStore: ObservableObject {
    static let newsFeedURL = URL(string: "https://www.malibu.tech/news.json")!
    static let gitHubReleasesURL = URL(string: "https://api.github.com/repos/Augustas11/macprovider/releases?per_page=8")!

    @Published private(set) var items: [MalibuNewsItem] = UpdatesNewsStore.bundledHighlights
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var sourceNote: String?

    private let feedURL: URL
    private let releasesURL: URL
    private let session: URLSession
    private let ownedSession: URLSession?
    private let preferences: AppPreferences
    private var cachedETag: String?
    private var lastFetchAttempt: Date?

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

    init(
        feedURL: URL = UpdatesNewsStore.newsFeedURL,
        releasesURL: URL = UpdatesNewsStore.gitHubReleasesURL,
        session: URLSession? = nil,
        preferences: AppPreferences = .shared
    ) {
        self.feedURL = feedURL
        self.releasesURL = releasesURL
        if let session {
            self.session = session
            self.ownedSession = nil
        } else {
            let ephemeral = Self.makeEphemeralSession()
            self.session = ephemeral
            self.ownedSession = ephemeral
        }
        self.preferences = preferences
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

        if let feedItems = await fetchPublishedFeed(), !feedItems.isEmpty {
            items = feedItems
            lastUpdated = Date()
            sourceNote = nil
            return
        }
        if let releaseItems = await fetchGitHubReleases(), !releaseItems.isEmpty {
            items = releaseItems
            cachedETag = nil
            lastUpdated = Date()
            sourceNote = "Showing release notes from GitHub."
            return
        }
        sourceNote = items == Self.bundledHighlights ? "Showing bundled highlights (offline)." : nil
    }

    private func fetchPublishedFeed() async -> [MalibuNewsItem]? {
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
            return lastUpdated != nil ? items : nil
        }
        guard (200..<300).contains(http.statusCode),
              let parsed = Self.parseNewsFeed(data),
              !parsed.isEmpty else {
            return nil
        }
        if let etag = http.value(forHTTPHeaderField: "ETag") {
            cachedETag = etag
        }
        return parsed
    }

    private func fetchGitHubReleases() async -> [MalibuNewsItem]? {
        var request = URLRequest(url: releasesURL)
        request.timeoutInterval = 10
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await LatestReleaseClient.boundedData(for: request, session: session),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        return Self.parseGitHubReleases(data)
    }

    static func validatedExternalURL(_ raw: String?) -> URL? {
        guard let raw, !raw.isEmpty,
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host, !host.isEmpty else {
            return nil
        }
        return components.url
    }

    static func parseNewsFeed(_ data: Data) -> [MalibuNewsItem]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawItems = root["items"] as? [[String: Any]] else {
            return nil
        }
        let iso = ISO8601DateFormatter()
        let parsed: [MalibuNewsItem] = rawItems.prefix(20).compactMap { entry in
            guard let id = entry["id"] as? String, !id.isEmpty,
                  let title = entry["title"] as? String, !title.isEmpty,
                  let summary = entry["summary"] as? String else {
                return nil
            }
            let cat = (entry["category"] as? String).flatMap(MalibuNewsItem.Category.init(rawValue:)) ?? .network
            let date = (entry["published_at"] as? String).flatMap { iso.date(from: $0) }
            let url = validatedExternalURL(entry["url"] as? String)
            return MalibuNewsItem(id: id, title: title, summary: summary, category: cat, publishedAt: date, url: url)
        }
        return parsed.isEmpty ? nil : parsed
    }

    static func parseGitHubReleases(_ data: Data) -> [MalibuNewsItem]? {
        guard let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        let iso = ISO8601DateFormatter()
        let parsed: [MalibuNewsItem] = entries.prefix(10).compactMap { entry in
            guard (entry["draft"] as? Bool) != true,
                  let tag = entry["tag_name"] as? String, !tag.isEmpty else {
                return nil
            }
            let name = (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tag
            let body = (entry["body"] as? String)?
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
                .prefix(2)
                .joined(separator: " ") ?? "Provider software and Malibu app release."
            let date = (entry["published_at"] as? String).flatMap { iso.date(from: $0) }
            let url = validatedExternalURL(entry["html_url"] as? String)
            return MalibuNewsItem(
                id: "release-\(tag)",
                title: name,
                summary: body.isEmpty ? "Signed Malibu release \(tag)." : body,
                category: .release,
                publishedAt: date,
                url: url
            )
        }
        return parsed.isEmpty ? nil : parsed
    }

    static let bundledHighlights: [MalibuNewsItem] = [
        MalibuNewsItem(
            id: "highlight-local-apps",
            title: "Unified Coding Apps & Local API",
            summary: "Launch Claude Code, Codex, OpenCode, Cursor, Pi, or Hermes directly against this Mac or the Malibu Network from Apps.",
            category: .release,
            publishedAt: nil,
            url: URL(string: "https://www.malibu.tech")
        ),
        MalibuNewsItem(
            id: "highlight-models",
            title: "Explore Supported Models",
            summary: "Check memory fit, catalog demand, and warm-swap readiness in Models.",
            category: .model,
            publishedAt: nil,
            url: URL(string: "https://www.malibu.tech")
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
                                Text(item.category.label)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(item.category.tint)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(item.category.tint.opacity(0.12), in: Capsule())
                                if let date = item.publishedAt {
                                    Text(date.formatted(date: .abbreviated, time: .omitted))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let url = item.url {
                                    Link("Open", destination: url)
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
