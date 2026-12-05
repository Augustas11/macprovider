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

/// What a screen or pane shows when it has nothing to list yet.
struct MalibuEmptyState<Actions: View>: View {
    let systemImage: String
    let title: String?
    let message: String
    let note: String?
    @ViewBuilder let actions: () -> Actions

    init(
        systemImage: String,
        title: String? = nil,
        message: String,
        note: String? = nil,
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.note = note
        self.actions = actions
    }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            if let title {
                Text(title)
                    .font(.title3.weight(.semibold))
            }
            Text(message)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions()
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 480)
        .padding(MalibuDesign.pagePadding)
        .frame(maxWidth: .infinity)
    }
}

extension MalibuEmptyState where Actions == EmptyView {
    init(systemImage: String, title: String? = nil, message: String, note: String? = nil) {
        self.init(systemImage: systemImage, title: title, message: message, note: note) { EmptyView() }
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
                if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .accessibilityHidden(true)
                }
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
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
    }
}

/// The single status pill: colour plus a text label, never colour alone.
struct StatusPillView: View {
    let pill: AgentSnapshotPresenter.StatusPill

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(pill.label)
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.14)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pill.accessibilityLabel)
        .accessibilityIdentifier("malibu.dashboard.status-pill")
    }

    private var color: Color {
        switch pill.tone {
        case .positive: return .green
        case .neutral: return .secondary
        case .attention: return .red
        }
    }
}

/// A flat section used by every screen: a hairline, a heading and content.
/// Sections are never boxed and never nested (#2574).
struct ShellPanel<Content: View>: View {
    let title: String?
    @ViewBuilder let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.headline)
            }
            content
        }
        .flatSection()
    }
}

extension View {
    /// A hairline above the content is the only section chrome.
    func flatSection() -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Divider()
            self
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A label/value pair used by the Provider, Diagnostics and Settings screens.
struct MetricRow: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value)")
    }
}

/// One reported number and its label, without a box.
struct MalibuMetric: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(value)")
    }
}
