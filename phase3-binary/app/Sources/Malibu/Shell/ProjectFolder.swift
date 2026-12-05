import AppKit
import SwiftUI

/// The project folder the user picked once for Chat, Terminal and coding
/// swarms. Only a path is stored; files are read when a feature uses the folder.
@MainActor
final class ProjectFolderStore: ObservableObject {
    static let shared = ProjectFolderStore()
    static let selectedKey = "malibu.project.selected"
    static let recentsKey = "malibu.project.recents"
    static let recentLimit = 8

    @Published private(set) var selected: URL?
    /// Newest first.
    @Published private(set) var recents: [URL]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selected = defaults.string(forKey: Self.selectedKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
        recents = (defaults.stringArray(forKey: Self.recentsKey) ?? [])
            .prefix(Self.recentLimit)
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// The folder features start in: nil without a project, or while its
    /// folder is missing (moved, deleted or on an unmounted disk).
    var activeFolder: URL? {
        guard let selected else { return nil }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: selected.path, isDirectory: &isDirectory) && isDirectory.boolValue
            ? selected : nil
    }

    var isSelectedMissing: Bool { selected != nil && activeFolder == nil }

    /// nil means no project: each feature uses its own default folder.
    func select(_ folder: URL?) {
        selected = folder
        defaults.set(folder?.path, forKey: Self.selectedKey)
        guard let folder else { return }
        recents = Array(([folder] + recents.filter { $0.path != folder.path }).prefix(Self.recentLimit))
        defaults.set(recents.map(\.path), forKey: Self.recentsKey)
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = activeFolder
        panel.prompt = String(localized: "Choose project", comment: "Project folder picker button")
        if panel.runModal() == .OK, let url = panel.url { select(url) }
    }
}

enum ProjectPresentation {
    static let noProject = String(localized: "No project", comment: "Project switcher without a project")
    static let help = String(localized: "The project folder for Chat, Terminal and coding swarms", comment: "Project switcher help")

    static func title(_ folder: URL?) -> String {
        folder.map { ShellText.display($0.lastPathComponent, maxLength: 60) } ?? noProject
    }

    static func switcherTitle(_ folder: URL?, isMissing: Bool) -> String {
        isMissing
            ? String(localized: "\(title(folder)) (missing)", comment: "Project switcher when the project folder is gone")
            : title(folder)
    }

    static func switcherHelp(_ folder: URL?, isMissing: Bool) -> String {
        guard let folder else { return help }
        let path = ShellText.display(folder.path)
        return isMissing
            ? String(localized: "This folder is missing, so no project is used: \(path)", comment: "Project switcher help when the project folder is gone")
            : path
    }

    /// Two recent folders with one name also show the folder that holds them.
    static func menuTitle(_ folder: URL, among folders: [URL]) -> String {
        let repeated = folders.filter { $0.lastPathComponent == folder.lastPathComponent }.count > 1
        guard repeated else { return title(folder) }
        return title(folder) + " — " + ShellText.display(folder.deletingLastPathComponent().lastPathComponent, maxLength: 60)
    }
}

/// The sidebar's project menu (SPEC-025-R001).
struct ProjectSwitcher: View {
    @ObservedObject var store: ProjectFolderStore

    var body: some View {
        let isMissing = store.isSelectedMissing
        let title = ProjectPresentation.switcherTitle(store.selected, isMissing: isMissing)
        Menu {
            ForEach(store.recents, id: \.path) { folder in
                Toggle(ProjectPresentation.menuTitle(folder, among: store.recents), isOn: Binding(
                    get: { store.selected?.path == folder.path },
                    set: { _ in store.select(folder) }
                ))
            }
            if !store.recents.isEmpty { Divider() }
            Button(String(localized: "Choose folder…", comment: "Project switcher action")) { store.chooseFolder() }
            if store.selected != nil {
                Button(ProjectPresentation.noProject) { store.select(nil) }
            }
        } label: {
            Label(title, systemImage: isMissing ? "questionmark.folder" : "folder")
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .menuStyle(.borderlessButton)
        .help(ProjectPresentation.switcherHelp(store.selected, isMissing: isMissing))
        .accessibilityLabel(String(localized: "Project: \(title)", comment: "Project switcher accessibility label"))
        .accessibilityIdentifier("malibu.sidebar.project")
        // The folder can be moved or deleted while another app is in front.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.objectWillChange.send()
        }
    }
}
