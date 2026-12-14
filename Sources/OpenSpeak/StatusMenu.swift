import AppKit

/// Menu bar icon: shows readiness, engine, missing permissions, settings, quit.
/// Starting at login is handled by the LaunchAgent (`make install`).
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let permissions: Permissions
    private let controller: DictationController
    private let fnMonitor: FnKeyMonitor
    private lazy var settings = SettingsWindow(agents: controller.agents) { [weak self] in self?.controller.previewIsland() }

    init(permissions: Permissions, controller: DictationController, fnMonitor: FnKeyMonitor) {
        self.permissions = permissions
        self.controller = controller
        self.fnMonitor = fnMonitor
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        refresh()
    }

    func refresh() {
        let ready = permissions.missing.isEmpty && fnMonitor.isRunning
        let image = NSImage(
            systemSymbolName: ready ? "waveform" : "waveform.badge.exclamationmark",
            accessibilityDescription: "OpenSpeak"
        )
        image?.isTemplate = true
        item.button?.image = image
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        menu.removeAllItems()

        let missing = permissions.missing
        let ready = missing.isEmpty && fnMonitor.isRunning
        menu.addItem(disabled(ready ? "Hold fn to dictate" : "OpenSpeak needs permissions"))
        if ready {
            menu.addItem(disabled("Double-press fn to ask \(Provider.current.name) · triple-press to switch"))
        }

        menu.addItem(disabled(controller.engine.statusDescription))

        if !missing.isEmpty {
            menu.addItem(.separator())
            for kind in missing {
                let entry = NSMenuItem(title: "Allow \(kind.title)…", action: #selector(grant(_:)), keyEquivalent: "")
                entry.target = self
                entry.representedObject = kind
                menu.addItem(entry)
            }
        }

        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        let quit = NSMenuItem(title: "Quit OpenSpeak", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        entry.isEnabled = false
        return entry
    }

    @objc private func openSettings() {
        settings.show()
    }

    @objc private func grant(_ sender: NSMenuItem) {
        guard let kind = sender.representedObject as? Permissions.Kind else { return }
        permissions.request(kind) { [weak self] in self?.refresh() }
    }
}
