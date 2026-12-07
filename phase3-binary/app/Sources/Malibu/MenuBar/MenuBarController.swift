import AppKit
import Combine
import SwiftUI

@MainActor
final class MenuBarController {
    enum Action {
        case openDashboard
        case quickChat
        case openUsage
        case openEarnings
        case openOnboarding
        case pause
        case resume
        case checkForAppUpdates
        case checkForUpdates
        case updateCLI
        case repairProviderSoftware
        case exportDiagnostics
        case resetProviderService
        case openSettings
        case quitAndUninstall
    }

    private let statusItem: NSStatusItem
    private let glance = NSPopover()
    private let agent: MalibuAgent
    private let onAction: (Action) -> Void
    private var dismissalStore: UnclaimedBadgeDismissalStore
    private var glanceClosedAt = Date.distantPast
    private var cancellables: Set<AnyCancellable> = []
    private var latestSnapshot: AgentSnapshot = .empty
    private var dismissedUnclaimedThreshold: Double?
    private var renderedBadge: MalibuMenuBarIcon.Badge?

    init(
        agent: MalibuAgent,
        dismissalStore: UnclaimedBadgeDismissalStore = UnclaimedBadgeDismissalStore(),
        isVisible: Bool = true,
        onAction: @escaping (Action) -> Void
    ) {
        self.agent = agent
        self.dismissalStore = dismissalStore
        self.dismissedUnclaimedThreshold = dismissalStore.dismissedThreshold
        self.onAction = onAction
        self.statusItem = NSStatusBar.system.statusItem(withLength: MenuBarPresentation.statusItemLength)
        self.statusItem.isVisible = isVisible
        configureButton()
        subscribeToState()
    }

    func setVisible(_ visible: Bool) {
        statusItem.isVisible = visible
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        applyIcon(.none, to: button)
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        button.title = ""
        button.target = self
        button.action = #selector(statusBarButtonClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    @objc private func statusBarButtonClicked(_ sender: NSStatusBarButton?) {
        guard let button = sender ?? statusItem.button else { return }
        guard let event = NSApp.currentEvent else {
            onAction(.openDashboard)
            return
        }
        let isMenuClick = event.type == .rightMouseUp
            || (event.type == .leftMouseUp && event.modifierFlags.contains(.control))
        if isMenuClick {
            let menu = buildMenu()
            updateMenu(menu, snapshot: latestSnapshot)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 2), in: button)
        } else {
            toggleGlance(from: button)
        }
    }

    private func toggleGlance(from button: NSStatusBarButton) {
        if glance.isShown {
            glance.performClose(nil)
            return
        }
        // The click that dismisses a transient popover also reaches this button.
        guard Date().timeIntervalSince(glanceClosedAt) > 0.3 else { return }
        glance.behavior = .transient
        glance.contentViewController = NSHostingController(rootView: MenuBarGlance(agent: agent) { [weak self] action in
            self?.glance.performClose(nil)
            self?.onAction(action)
        })
        glance.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        glance.contentViewController?.view.window?.makeKey()
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let activeModelItem = NSMenuItem(title: "Model: None loaded", action: nil, keyEquivalent: "")
        activeModelItem.identifier = .activeModelRow
        activeModelItem.isEnabled = false
        menu.addItem(activeModelItem)

        let statusItem = NSMenuItem(title: "Idle", action: nil, keyEquivalent: "")
        statusItem.identifier = .statusRow
        statusItem.isEnabled = false
        menu.addItem(statusItem)

        let earningsItem = NSMenuItem(title: "Today: $0.00", action: nil, keyEquivalent: "")
        earningsItem.identifier = .earningsRow
        earningsItem.isEnabled = false
        menu.addItem(earningsItem)

        let cliVersionItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        cliVersionItem.identifier = .cliVersionRow
        cliVersionItem.isEnabled = false
        cliVersionItem.isHidden = true
        menu.addItem(cliVersionItem)

        let appUpdateItem = action("Check for App Updates…", key: "") {
            self.onAction(.checkForAppUpdates)
        }
        appUpdateItem.identifier = .appUpdateAction
        menu.addItem(appUpdateItem)

        let updateItem = action("Check for Updates…", key: "") {
            if AgentSnapshotPresenter.canRepairProviderSoftware(self.latestSnapshot) {
                self.onAction(.repairProviderSoftware)
            } else {
                self.onAction(.checkForUpdates)
            }
        }
        updateItem.identifier = .updateAction
        menu.addItem(updateItem)

        let backlogItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        backlogItem.identifier = .backlogRow
        backlogItem.isEnabled = false
        backlogItem.isHidden = true
        menu.addItem(backlogItem)

        let dismissBadgeItem = action("Dismiss Unclaimed Badge", key: "") { self.dismissUnclaimedBadge() }
        dismissBadgeItem.identifier = .dismissBacklogBadge
        dismissBadgeItem.isHidden = true
        menu.addItem(dismissBadgeItem)

        menu.addItem(.separator())
        menu.addItem(action("Open Malibu", key: "d") { self.onAction(.openDashboard) })
        menu.addItem(action("Quick Chat", key: "") { self.onAction(.quickChat) })
        menu.addItem(action("Serving Stats", key: "") { self.onAction(.openUsage) })
        menu.addItem(action("Earn", key: "") { self.onAction(.openEarnings) })
        menu.addItem(action(String(localized: "Settings…", comment: "Menu bar settings action"), key: ",") { self.onAction(.openSettings) })
        menu.addItem(action("Set up…", key: "o") { self.onAction(.openOnboarding) })
        menu.addItem(action("Reset Provider Service…", key: "") { self.onAction(.resetProviderService) })
        menu.addItem(action("Export Diagnostics…", key: "") { self.onAction(.exportDiagnostics) })
        menu.addItem(.separator())
        let pauseItem = action("Pause Earning…", key: "") { self.onAction(.pause) }
        pauseItem.identifier = .pauseAction
        menu.addItem(pauseItem)
        let resumeItem = action("Resume Earning", key: "") { self.onAction(.resume) }
        resumeItem.identifier = .resumeAction
        menu.addItem(resumeItem)
        menu.addItem(.separator())
        menu.addItem(action("Quit and Uninstall…", key: "") { self.onAction(.quitAndUninstall) })
        menu.addItem(action("Quit", key: "q") { NSApp.terminate(nil) })
        return menu
    }

    private func action(_ title: String, key: String, handler: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(dispatch(_:)), keyEquivalent: key)
        item.target = self
        item.representedObject = handler
        return item
    }

    @objc private func dispatch(_ sender: NSMenuItem) {
        (sender.representedObject as? () -> Void)?()
    }

    private func subscribeToState() {
        NotificationCenter.default.publisher(for: NSPopover.willCloseNotification, object: glance)
            .sink { [weak self] _ in self?.glanceClosedAt = Date() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSPopover.didCloseNotification, object: glance)
            .sink { [weak self] _ in
                guard let self, !self.glance.isShown else { return }
                // Ends the popover's live polling.
                self.glance.contentViewController = nil
            }
            .store(in: &cancellables)
        agent.$snapshot
            .receive(on: RunLoop.main)
            .sink { [weak self] snapshot in
                self?.render(snapshot)
            }
            .store(in: &cancellables)
    }

    private func render(_ snapshot: AgentSnapshot) {
        // AUDIT R1 ARCHITECT A5: view strings live in the presenter, not the
        // snapshot data type. This lets locale/currency work touch one place.
        // #664: menu bar stays icon-only; status/earnings/badges live in
        // tooltip + right-click menu + dashboard.
        latestSnapshot = snapshot
        PublicStatusTransitionDiagnostics.notePresentedSnapshot(snapshot)
        if let button = statusItem.button {
            button.title = MenuBarPresentation.buttonTitle(
                for: snapshot,
                dismissedThreshold: dismissedUnclaimedThreshold
            )
            button.imagePosition = .imageOnly
        }
        statusItem.button?.toolTip = menuTooltip(snapshot)
        if let button = statusItem.button {
            applyIcon(MenuBarPresentation.badge(for: snapshot), to: button)
        }
    }

    private func applyIcon(_ badge: MalibuMenuBarIcon.Badge, to button: NSStatusBarButton) {
        guard renderedBadge != badge else { return }
        renderedBadge = badge
        button.image = MalibuMenuBarIcon.make(badge: badge)
        button.setAccessibilityLabel(MalibuMenuBarIcon.accessibilityLabel(for: badge))
    }

    private func updateMenu(_ menu: NSMenu, snapshot: AgentSnapshot) {
        let rewardVerdict = AgentSnapshotPresenter.rewardVerdict(snapshot)
        let status = AgentSnapshotPresenter.consolidatedStatus(snapshot)
        let badge = AgentSnapshotPresenter.unclaimedBadge(
            snapshot,
            verdict: rewardVerdict,
            dismissedThreshold: dismissedUnclaimedThreshold
        )
        let isLocalOnly = ProviderConfig.readLocalOnly()
        let activeModelName = ShellSidebarPresentation.footerModel(snapshot)
        let localOnlyStatus = MenuBarPresentation.localOnlyStatus(snapshot)
        menu.item(withIdentifier: .activeModelRow)?.title = isLocalOnly
            ? "Model: \(activeModelName) · Local only"
            : "Model: \(activeModelName)"
        menu.item(withIdentifier: .statusRow)?.title = isLocalOnly ? localOnlyStatus : status.label
        menu.item(withIdentifier: .earningsRow)?.title = AgentSnapshotPresenter.earningsLine(snapshot, verdict: rewardVerdict)
        menu.item(withIdentifier: .earningsRow)?.isHidden = isLocalOnly
        menu.item(withIdentifier: .pauseAction)?.isHidden = isLocalOnly
        menu.item(withIdentifier: .resumeAction)?.isHidden = isLocalOnly
        if let cliLine = AgentSnapshotPresenter.cliVersionMenuLine(snapshot),
           let item = menu.item(withIdentifier: .cliVersionRow) {
            item.title = cliLine
            item.isHidden = false
        } else {
            menu.item(withIdentifier: .cliVersionRow)?.isHidden = true
        }
        if let updateItem = menu.item(withIdentifier: .updateAction) {
            updateItem.isHidden = false
            if snapshot.providerSoftwareRepairInProgress {
                updateItem.title = "Repairing provider software…"
                updateItem.isEnabled = false
            } else if AgentSnapshotPresenter.canRepairProviderSoftware(snapshot) {
                updateItem.title = "Repair provider software…"
                updateItem.isEnabled = true
            } else if AgentSnapshotPresenter.updateAvailable(snapshot) {
                updateItem.title = snapshot.cliUpdateInProgress
                    ? "Installing latest provider software…"
                    : "Install latest provider software…"
                updateItem.isEnabled = !snapshot.cliUpdateInProgress
            } else {
                updateItem.title = "Provider software is current"
                updateItem.isEnabled = false
            }
        }
        if let backlog = AgentSnapshotPresenter.backlogLine(snapshot, verdict: rewardVerdict),
           let item = menu.item(withIdentifier: .backlogRow) {
            item.title = backlog
            item.isHidden = false
        } else {
            menu.item(withIdentifier: .backlogRow)?.isHidden = true
        }
        menu.item(withIdentifier: .dismissBacklogBadge)?.isHidden = badge == nil
    }

    private func dismissUnclaimedBadge() {
        guard let total = AgentSnapshotPresenter.unclaimedBacklogTotal(latestSnapshot),
              let threshold = UnclaimedBadgePolicy.nextDismissedThreshold(totalBacklog: total) else {
            return
        }
        dismissedUnclaimedThreshold = threshold
        dismissalStore.dismissedThreshold = threshold
        render(latestSnapshot)
    }

    private func menuTooltip(_ snapshot: AgentSnapshot) -> String {
        let isLocalOnly = ProviderConfig.readLocalOnly()
        let activeModelName = ShellSidebarPresentation.footerModel(snapshot)
        let rewardVerdict = AgentSnapshotPresenter.rewardVerdict(snapshot)
        let status = AgentSnapshotPresenter.consolidatedStatus(snapshot)
        let localOnlyStatus = MenuBarPresentation.localOnlyStatus(snapshot)
        var lines = [
            "Model: \(activeModelName)",
            isLocalOnly ? localOnlyStatus : status.label,
        ]
        if !isLocalOnly {
            lines.append(AgentSnapshotPresenter.earningsLine(snapshot, verdict: rewardVerdict))
        }
        if let cliLine = AgentSnapshotPresenter.cliVersionMenuLine(snapshot) {
            lines.append(cliLine)
        }
        lines.append("Click for status · Right-click for menu")
        return lines.joined(separator: "\n")
    }
}

private extension NSUserInterfaceItemIdentifier {
    static let activeModelRow = NSUserInterfaceItemIdentifier("malibu.menubar.activeModel")
    static let statusRow = NSUserInterfaceItemIdentifier("malibu.menubar.status")
    static let earningsRow = NSUserInterfaceItemIdentifier("malibu.menubar.earnings")
    static let cliVersionRow = NSUserInterfaceItemIdentifier("malibu.menubar.cliVersion")
    static let appUpdateAction = NSUserInterfaceItemIdentifier("malibu.menubar.appUpdate")
    static let updateAction = NSUserInterfaceItemIdentifier("malibu.menubar.update")
    static let backlogRow = NSUserInterfaceItemIdentifier("malibu.menubar.backlog")
    static let dismissBacklogBadge = NSUserInterfaceItemIdentifier("malibu.menubar.dismissBacklogBadge")
    static let pauseAction = NSUserInterfaceItemIdentifier("malibu.menubar.pause")
    static let resumeAction = NSUserInterfaceItemIdentifier("malibu.menubar.resume")
}

private extension NSMenu {
    func item(withIdentifier id: NSUserInterfaceItemIdentifier) -> NSMenuItem? {
        items.first { $0.identifier == id }
    }
}
