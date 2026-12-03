import AppKit
import SwiftUI

/// Flat, native macOS design tokens and primitives for Malibu.app (#2574).
///
/// Follows a Hermes-inspired "flat, not boxed" visual grammar using dynamic
/// AppKit system colors so Light Mode, Dark Mode, and macOS accent colors
/// adapt automatically without hardcoded hex literals.
enum MalibuDesign {
    static let pagePadding: CGFloat = 20
    static let sectionSpacing: CGFloat = 18
    static let cardPadding: CGFloat = 14
    static let cardRadius: CGFloat = 10
    static let controlRadius: CGFloat = 8

    static var surfaceBg: Color { Color(nsColor: .controlBackgroundColor).opacity(0.55) }
    static var hairline: Color { Color(nsColor: .separatorColor).opacity(0.65) }
    static var quietFill: Color { Color.primary.opacity(0.05) }
}

/// Compact uppercase section label aligned with content below.
struct MalibuSectionHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let trailing: () -> Trailing

    init(
        _ title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .kerning(0.5)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
            trailing()
        }
    }
}

extension MalibuSectionHeader where Trailing == EmptyView {
    init(_ title: String, subtitle: String? = nil) {
        self.init(title, subtitle: subtitle) { EmptyView() }
    }
}

/// Segmented picker that always hides its visible label so constrained
/// toolbars never wrap a label vertically one character per line (#2574).
struct MalibuSegmentedPicker<SelectionValue: Hashable, Content: View>: View {
    let title: String
    @Binding var selection: SelectionValue
    @ViewBuilder let content: () -> Content

    init(
        _ title: String,
        selection: Binding<SelectionValue>,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self._selection = selection
        self.content = content
    }

    var body: some View {
        Picker(title, selection: $selection) {
            content()
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel(title)
    }
}

/// Compact toggle chip for the Chat composer bar (replaces stacked header rows).
struct MalibuComposerChip: View {
    let title: String
    let systemImage: String
    let isActive: Bool
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.caption.weight(isActive ? .semibold : .regular))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
            .background(
                Capsule(style: .continuous)
                    .fill(isActive ? Color.accentColor.opacity(0.14) : MalibuDesign.quietFill)
            )
            .overlay(
                Capsule(style: .continuous)
                    .stroke(isActive ? Color.accentColor.opacity(0.35) : MalibuDesign.hairline, lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
    }
}

/// Lightweight Cmd+K Command Palette for instant keyboard navigation (#2574).
struct MalibuCommandPaletteSheet: View {
    @Binding var isPresented: Bool
    let onSelectSection: (MalibuSection) -> Void

    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var filtered: [MalibuSection] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return MalibuSection.allCases }
        return MalibuSection.allCases.filter { section in
            section.title.lowercased().contains(trimmed)
                || section.rawValue.lowercased().contains(trimmed)
                || section.searchKeywords.contains { $0.contains(trimmed) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Jump to screen, Swarms, Local API, Settings…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .focused($searchFocused)
                    .onSubmit {
                        if let first = filtered.first {
                            select(first)
                        }
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
                Text("esc")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(MalibuDesign.quietFill, in: RoundedRectangle(cornerRadius: 4))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if filtered.isEmpty {
                        Text("No matching screens")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 24)
                    } else {
                        ForEach(filtered) { section in
                            Button {
                                select(section)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: section.systemImage)
                                        .frame(width: 18)
                                        .foregroundStyle(.secondary)
                                    Text(section.title)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text(section.sidebarGroupTitle)
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 280)
        }
        .frame(width: 440)
        .onAppear { searchFocused = true }
        .onExitCommand { isPresented = false }
        .accessibilityIdentifier("malibu.command-palette")
    }

    private func select(_ section: MalibuSection) {
        onSelectSection(section)
        isPresented = false
    }
}
