import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

/// The system-wide ⌥Space shortcut. `RegisterEventHotKey` needs no
/// Accessibility or Input Monitoring permission, unlike a keyboard monitor.
@MainActor
final class QuickAskHotKey {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    fileprivate let action: @MainActor () -> Void

    init(action: @escaping @MainActor () -> Void) { self.action = action }

    /// Exclusive, so one press never opens Malibu and another app together.
    /// False when macOS refuses the shortcut because another app holds it.
    func register() -> Bool {
        guard hotKey == nil else { return true }
        if handler == nil {
            var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(
                GetApplicationEventTarget(), quickAskHotKeyPressed, 1, &pressed,
                Unmanaged.passUnretained(self).toOpaque(), &handler
            )
            guard status == noErr else { return false }
        }
        let id = EventHotKeyID(signature: 0x4D4C_4251, id: 1) // "MLBQ"
        return RegisterEventHotKey(
            UInt32(kVK_Space), UInt32(optionKey), id, GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive), &hotKey
        ) == noErr
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
    }
}

/// Carbon delivers application events on the main thread.
private func quickAskHotKeyPressed(
    _: EventHandlerCallRef?, _: EventRef?, _ context: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let context else { return OSStatus(eventNotHandledErr) }
    let owner = Unmanaged<QuickAskHotKey>.fromOpaque(context).takeUnretainedValue()
    MainActor.assumeIsolated { owner.action() }
    return noErr
}

/// A borderless panel that takes typing without activating Malibu.
private final class QuickAskPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// ⌥Space quick ask, answered by this Mac's local model (SPEC-025-R010).
/// Lives as long as the app.
@MainActor
final class QuickAskController {
    private let preferences: AppPreferences
    private lazy var hotKey: QuickAskHotKey = QuickAskHotKey { [weak self] in self?.toggle() }
    private var panel: NSPanel?
    private var store: ChatStore?
    private var cancellable: AnyCancellable?

    init(preferences: AppPreferences) {
        self.preferences = preferences
        cancellable = preferences.$quickAskEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in self?.setEnabled(enabled) }
    }

    private func setEnabled(_ enabled: Bool) {
        if enabled {
            preferences.setQuickAskShortcutUnavailable(!hotKey.register())
        } else {
            hotKey.unregister()
            preferences.setQuickAskShortcutUnavailable(false)
            close()
        }
    }

    private func toggle() {
        guard let panel else { return open() }
        // An open panel that lost the keyboard takes it back.
        if panel.isKeyWindow { close() } else { panel.makeKeyAndOrderFront(nil) }
    }

    private func open() {
        // In memory only, always on this Mac, with no tools or saved settings.
        let store = ChatStore()
        let panel = QuickAskPanel(
            contentRect: NSRect(origin: .zero, size: QuickAskView.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingController(rootView: QuickAskView(store: store) { [weak self] in self?.close() })
        hosting.sizingOptions = []
        panel.contentViewController = hosting
        panel.setContentSize(QuickAskView.size)
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.title = QuickAskPresentation.title
        if let visible = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(
                x: visible.midX - panel.frame.width / 2,
                y: visible.maxY - panel.frame.height - visible.height * 0.18
            ))
        }
        self.store = store
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    private func close() {
        store?.stop()
        store = nil
        panel?.close()
        panel = nil
    }
}
