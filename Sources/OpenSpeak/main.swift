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
        if CommandLine.arguments.contains("--hud-demo-claude") {
            runClaudeDemo(hud)
            return
        }
        if CommandLine.arguments.contains("--hud-demo") {
            runHUDDemo(hud)
            return
        }
        controller = DictationController(hud: hud, permissions: permissions)
        statusMenu = StatusMenu(permissions: permissions, controller: controller, fnMonitor: fnMonitor)

        fnMonitor.onFnDown = { [weak self] in self?.controller.fnDown() }
        fnMonitor.onFnUp = { [weak self] in self?.controller.fnUp() }
        fnMonitor.onInterrupted = { [weak self] in self?.controller.cancel() }
        fnMonitor.onPromptKey = { [weak self] key in self?.controller.promptKey(key) ?? false }
        controller.onCaptureKeys = { [weak fnMonitor] on in fnMonitor?.capturingKeys = on }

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
                if tick == 220 { timer.invalidate(); NSApp.terminate(nil) }
            }
        }
    }

    /// Plays a prompt exchange through the HUD with canned text (`--muse`
    /// for Muse's colors, `--long` for a reply that overflows the card).
    private func runClaudeDemo(_ hud: HUDController) {
        let provider: Provider = CommandLine.arguments.contains("--muse") ? .muse : .claude
        hud.show(.starting)
        hud.setAccent(provider)
        let prompt = "What does the call volume guard in openspeak do?"
        let answer = """
            It keeps **Bluetooth headphones** from getting loud when the mic opens. Opening the mic switches \
            them into call mode, which has its own volume; for the first 2.5 seconds `CallVolumeGuard` snaps \
            that volume back to what you were listening at, checking every 10 ms because macOS doesn't \
            always announce the change.

            When the mic closes the headphones go back to normal mode and macOS restores the volume itself.
            """
        // `--long` makes the answer overflow the card, to check scrolling.
        let text = CommandLine.arguments.contains("--long")
            ? Array(repeating: answer, count: 4).joined(separator: "\n\n") : answer
        let chunks = text.split(separator: " ", omittingEmptySubsequences: false).map { $0 + " " }
        let followUp = "And does it ever change my volume after the mic is open?"
        let chunks2 = "Only during the first 2.5 seconds. After that any change is yours, so it leaves the volume alone until the next time you dictate."
            .split(separator: " ").map { $0 + " " }
        var tick = 0
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
            MainActor.assumeIsolated {
                tick += 1
                if tick == 10 { hud.show(.listening) }
                if tick > 10 && tick < 70 {
                    let levels = (0..<5).map { i -> Float in
                        let t = Double(tick * 5 + i) * 0.01
                        return Float(max(0, 0.45 + 0.35 * sin(t * 9) * sin(t * 2.3)))
                    }
                    hud.model.meter.push(levels, start: LevelMeter.now, slice: 0.01)
                    if tick % 5 == 0 {
                        hud.model.transcript = prompt.split(separator: " ").prefix((tick - 10) / 5).joined(separator: " ")
                    }
                }
                if tick == 70 { hud.show(.finishing) }
                if tick == 78 { hud.showReply(prompt: prompt, provider: provider) }
                if tick == 100 { hud.replyTool("Read", provider: provider) }
                if tick >= 120, tick - 120 < chunks.count { hud.appendReply(String(chunks[tick - 120]), provider: provider) }
                if tick == 120 + chunks.count { hud.finishReply(error: nil, provider: provider) }
                // A follow-up spoken over the open card.
                let f = 120 + chunks.count + 40
                if tick == f { hud.beginFollowUp() }
                if tick == f + 6 { hud.followUpLive(true) }
                if tick > f + 6 && tick < f + 60 {
                    let levels = (0..<5).map { i -> Float in
                        let t = Double(tick * 5 + i) * 0.01
                        return Float(max(0, 0.45 + 0.35 * sin(t * 9) * sin(t * 2.3)))
                    }
                    hud.model.meter.push(levels, start: LevelMeter.now, slice: 0.01)
                    if tick % 5 == 0 {
                        hud.model.transcript = followUp.split(separator: " ").prefix((tick - f - 6) / 5).joined(separator: " ")
                    }
                }
                if tick == f + 60 { hud.followUpLive(false) }
                if tick == f + 66 { hud.showReply(prompt: followUp, provider: provider) }
                if tick >= f + 90, tick - f - 90 < chunks2.count { hud.appendReply(String(chunks2[tick - f - 90]), provider: provider) }
                if tick == f + 90 + chunks2.count { hud.finishReply(error: nil, provider: provider) }
                if tick == f + 90 + chunks2.count + 160 { hud.hide() }
                if tick == f + 90 + chunks2.count + 190 { timer.invalidate(); NSApp.terminate(nil) }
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
if !others.isEmpty && !CommandLine.arguments.contains(where: { $0.hasPrefix("--hud-demo") }) {
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
