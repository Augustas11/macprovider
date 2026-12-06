import SwiftUI

/// ⌘K: go to any screen, model, swarm or setting from the keyboard (#2574).
struct CommandPalette: View {
    struct Item: Identifiable {
        let id: String
        let title: String
        let kind: String
        let systemImage: String
        var keywords: [String] = []
        let run: () -> Void
    }

    let items: [Item]
    /// The chosen item. The caller runs it once the palette has closed.
    let choose: (Item) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var searchFocused: Bool

    private var matches: [Item] { Self.matches(items, query: query) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Go to a screen, model, swarm or setting", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($searchFocused)
                    .onSubmit { select(highlighted) }
                    .onKeyPress(.downArrow) { move(1) }
                    .onKeyPress(.upArrow) { move(-1) }
                    .accessibilityIdentifier("malibu.command-palette.search")
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, item in
                            Button { select(index) } label: { row(item, isHighlighted: index == highlighted) }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(index == highlighted ? .isSelected : [])
                                .id(item.id)
                        }
                        if matches.isEmpty {
                            Text("Nothing matches “\(query)”.")
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 28)
                        }
                    }
                    .padding(6)
                }
                .onChange(of: highlighted) { _, index in
                    if matches.indices.contains(index) { proxy.scrollTo(matches[index].id) }
                }
            }
            .frame(height: 320)
        }
        .frame(width: 520)
        .onAppear { searchFocused = true }
        .onChange(of: query) { _, _ in highlighted = 0 }
        .onExitCommand { dismiss() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("malibu.command-palette")
    }

    private func row(_ item: Item, isHighlighted: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: item.systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(item.title)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(item.kind)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(isHighlighted ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard !matches.isEmpty else { return .handled }
        highlighted = min(max(highlighted + step, 0), matches.count - 1)
        return .handled
    }

    private func select(_ index: Int) {
        guard matches.indices.contains(index) else { return }
        choose(matches[index])
        dismiss()
    }

    /// Every word must match. Titles that start with the query come first.
    static func matches(_ items: [Item], query: String) -> [Item] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        guard let first = words.first else { return items }
        let found = items.filter { item in
            let text = ([item.title, item.kind] + item.keywords).joined(separator: " ").lowercased()
            return words.allSatisfy(text.contains)
        }
        let leading = found.filter { $0.title.lowercased().hasPrefix(first) }
        let rest = found.filter { !$0.title.lowercased().hasPrefix(first) }
        return leading + rest
    }

    @MainActor
    static func items(
        navigation: MalibuNavigation,
        models: [MalibuModelRow],
        canSwitchModel: Bool,
        chatModels: [String],
        swarms: [SwarmDefinition],
        newChat: @escaping () -> Void,
        chatWith: @escaping (ChatRoute) -> Void,
        switchTo: @escaping (MalibuModelRow) -> Void
    ) -> [Item] {
        var items = MalibuSection.allCases.map { section in
            Item(id: "screen.\(section.rawValue)", title: section.title, kind: "Screen",
                 systemImage: section.systemImage, keywords: section.searchKeywords) { navigation.show(section) }
        }
        items.append(Item(id: "chat.new", title: "New chat", kind: "Action", systemImage: "square.and.pencil") {
            navigation.show(.chat)
            newChat()
        })
        items += ModelsHubTab.allCases.map { tab in
            Item(id: "models.\(tab.rawValue)", title: tab.title, kind: "Models", systemImage: "square.stack.3d.up") {
                navigation.showModels(tab)
            }
        }
        items += swarms.map { swarm in
            Item(id: "swarm.\(swarm.id)", title: ShellText.display(swarm.name), kind: "Swarm",
                 systemImage: MalibuSection.automations.systemImage) { navigation.showSwarm(swarm.id) }
        }
        items += MalibuNavigation.AutomationsTab.allCases.map { tab in
            Item(id: "automations.\(tab.rawValue)", title: tab.title, kind: "Automations",
                 systemImage: MalibuSection.automations.systemImage) { navigation.showAutomations(tab) }
        }
        if canSwitchModel {
            items += models.filter { $0.action == .switchModel }.map { row in
                Item(id: "switch.\(row.id)", title: "Switch this Mac to \(ModelsPresentation.title(row))", kind: "Model",
                     systemImage: "arrow.triangle.2.circlepath", keywords: [row.displayID]) { switchTo(row) }
            }
        }
        items += chatModels.map { id in
            Item(id: "chat.\(id)", title: "Chat with \(ShellText.display(ShellSidebarPresentation.shortModelName(id)))",
                 kind: "Malibu Network", systemImage: "network", keywords: [id]) {
                navigation.show(.chat)
                chatWith(.network(id))
            }
        }
        items += SettingsTab.allCases.map { tab in
            Item(id: "settings.\(tab.rawValue)", title: tab.title, kind: "Settings",
                 systemImage: MalibuSection.settings.systemImage, keywords: tab.keywords) { navigation.showSettings(tab) }
        }
        return items
    }
}
