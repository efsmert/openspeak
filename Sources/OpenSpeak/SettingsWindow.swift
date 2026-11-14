import AppKit
import SwiftUI

/// The Settings window, opened from the menu bar icon.
@MainActor
final class SettingsWindow {
    private let agent: ClaudeAgent
    private var window: NSWindow?

    init(agent: ClaudeAgent) {
        self.agent = agent
    }

    func show() {
        // Fresh content each time, so it reflects the current thread.
        let content = NSHostingController(rootView: SettingsView(agent: agent))
        if let window, window.isVisible {
            window.contentViewController = content
        } else {
            let window = self.window ?? NSWindow(
                contentRect: .zero,
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "OpenSpeak Settings"
            window.isReleasedWhenClosed = false
            window.contentViewController = content
            window.setContentSize(content.view.fittingSize)
            window.center()
            self.window = window
        }
        // A menu bar app has to bring itself forward for its window to take focus.
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct SettingsView: View {
    let agent: ClaudeAgent
    @AppStorage(ClaudeAgent.ThreadMode.key) private var mode: ClaudeAgent.ThreadMode = .recent
    @State private var threadCleared = false

    var body: some View {
        Form {
            Section {
                Picker("Claude threads", selection: $mode) {
                    Text("Always continue the same thread").tag(ClaudeAgent.ThreadMode.always)
                    Text("Continue if used in the last 10 minutes").tag(ClaudeAgent.ThreadMode.recent)
                    Text("Start a new thread every time").tag(ClaudeAgent.ThreadMode.never)
                }
                .pickerStyle(.radioGroup)
            } footer: {
                Text(explanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if mode != .never {
                Section {
                    LabeledContent("Current thread") {
                        Button(threadCleared ? "Next prompt starts fresh" : "Start a New Thread") {
                            agent.resetThread()
                            threadCleared = true
                        }
                        .disabled(threadCleared)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize()
        .onChange(of: mode) { threadCleared = false }
    }

    private var explanation: String {
        switch mode {
        case .always:
            "Every prompt goes to one thread, even across restarts, so context keeps building. Claude Code compacts it automatically when it gets long."
        case .recent:
            "A prompt within 10 minutes of the last exchange continues that thread; after a longer pause, a new thread starts."
        case .never:
            "Each prompt starts a new thread with no memory of earlier ones."
        }
    }
}
