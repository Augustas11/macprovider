import SwiftUI

/// Earn retains the Dashboard cards and exposes the complete R007 details on demand.
struct EarnScreen: View {
    @ObservedObject var agent: MalibuAgent
    let navigate: (MalibuSection) -> Void
    var openDiagnostics: (() -> Void)? = nil
    let browseModels: () -> Void
    let onThisMacModels: () -> Void
    var openInvites: (() -> Void)? = nil
    let onExportDiagnostics: () -> Void
    let onResetProvider: () -> Void

    var body: some View {
        dashboard.accessibilityIdentifier("malibu.earn")
    }

    var dashboard: DashboardView {
        DashboardView(
            agent: agent,
            navigate: navigate,
            openDiagnostics: openDiagnostics,
            onExportDiagnostics: onExportDiagnostics,
            onResetProvider: onResetProvider,
            browseModels: browseModels,
            onThisMacModels: onThisMacModels,
            openInvites: openInvites,
            includesProviderDetails: true
        )
    }
}
