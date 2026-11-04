import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let permissions = Permissions()
    private let fnMonitor = FnKeyMonitor()
    private var controller: DictationController!
    private var statusMenu: StatusMenu!
    private var accessibilityPoll: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let hud = HUDController()
        if CommandLine.arguments.contains("--hud-demo") {
            runHUDDemo(hud)
            return
        }
        controller = DictationController(hud: hud, permissions: permissions)
        statusMenu = StatusMenu(permissions: permissions, controller: controller, fnMonitor: fnMonitor)

        fnMonitor.onFnDown = { [weak self] in self?.controller.fnDown() }
        fnMonitor.onFnUp = { [weak self] in self?.controller.fnUp() }
        fnMonitor.onInterrupted = { [weak self] in self?.controller.cancel() }

        permissions.requestAudioPermissions { [weak self] in
            self?.startKeyMonitor()
            self?.statusMenu.refresh()
        }
    }

    /// Plays the HUD through its states with fake audio, for checking the design.
    private func runHUDDemo(_ hud: HUDController) {
        hud.show(.starting)
        let words = "Hold fn and just start talking, it types wherever your cursor is.".split(separator: " ")
        var tick = 0
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
            MainActor.assumeIsolated {
                tick += 1
                if tick == 12 { hud.show(.listening) }
                if tick > 12 && tick < 120 {
                    // Fake speech: a wobbling envelope in 10 ms slices.
                    let start = LevelMeter.now
                    let levels = (0..<5).map { i -> Float in
                        let t = Double(tick * 5 + i) * 0.01
                        return Float(max(0, 0.45 + 0.35 * sin(t * 9) * sin(t * 2.3) + Double.random(in: -0.12...0.12)))
                    }
                    hud.model.meter.push(levels, start: start, slice: 0.01)
                    if tick % 6 == 0 { hud.model.transcript = words.prefix((tick - 12) / 6).joined(separator: " ") }
                }
                if tick == 120 { hud.show(.finishing) }
                if tick == 150 { hud.flash("Microphone access needed") }
                if tick == 200 { timer.invalidate(); NSApp.terminate(nil) }
            }
        }
    }

    /// The event tap needs Accessibility. Prompt once, then poll until the
    /// user flips the switch in System Settings.
    private func startKeyMonitor() {
        if permissions.isGranted(.accessibility), fnMonitor.start() {
            statusMenu.refresh()
            return
        }
        permissions.request(.accessibility)
        accessibilityPoll?.invalidate()
        accessibilityPoll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                if self.permissions.isGranted(.accessibility), self.fnMonitor.start() {
                    timer.invalidate()
                    self.statusMenu.refresh()
                }
            }
        }
    }
}

// Only one copy may own the fn key. A clean exit keeps launchd from
// relaunching the duplicate.
let others = NSRunningApplication.runningApplications(withBundleIdentifier: "com.samiareski.openspeak")
    .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
if !others.isEmpty && !CommandLine.arguments.contains("--hud-demo") {
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
