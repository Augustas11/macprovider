import AppKit

/// Shared presentation helpers for the menu-bar status item (#664).
enum MenuBarPresentation {
    /// Icon-only: never put Serving / earnings / badges beside the glyph.
    static func buttonTitle(for snapshot: AgentSnapshot, dismissedThreshold: Double?) -> String {
        _ = snapshot
        _ = dismissedThreshold
        return ""
    }

    /// A local-only Mac serves no buyers, so buyer status does not describe it.
    static func localOnlyStatus(_ snapshot: AgentSnapshot) -> String {
        switch snapshot.state {
        case .serving: return "Local AI ready"
        case .starting, .reconnecting: return "Starting local AI…"
        default: return AgentSnapshotPresenter.consolidatedStatus(snapshot).label
        }
    }

    /// Variable length sized to the re-cut glyph, so AppKit never shrinks it.
    static var statusItemLength: CGFloat { NSStatusItem.variableLength }

    /// State badge for the glyph. Colour is never the only signal: each state
    /// also has its own VoiceOver label.
    static func badge(for snapshot: AgentSnapshot) -> MalibuMenuBarIcon.Badge {
        if snapshot.state == .paused { return .paused }
        if snapshot.thermalState?.isMenuBarAttention == true { return .attention }
        return AgentSnapshotPresenter.statusPill(snapshot).tone == .attention ? .attention : .none
    }

    static var brandIdentity: String { MalibuBrand.constructionMarkIdentity }
}
