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
    @AppStorage(ClaudeAgent.ReplyRecall.key) private var recall: ClaudeAgent.ReplyRecall = .never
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

            Section {
                Picker("Reply card", selection: $recall) {
                    Text("Just the waveform and transcript").tag(ClaudeAgent.ReplyRecall.never)
                    Text("Last reply if Claude was used in the last 10 minutes").tag(ClaudeAgent.ReplyRecall.recent)
                    Text("Always the last reply").tag(ClaudeAgent.ReplyRecall.always)
                        // A card shouldn't outlive its thread.
                        .selectionDisabled(mode == .recent)
                }
                .pickerStyle(.radioGroup)
                .disabled(mode == .never)
            } footer: {
                Text(mode == .never
                     ? "Not available while every prompt starts a new thread."
                     : mode == .recent
                        ? "What you see when you double-press fn: the pill, or your last reply card so you can answer it. Showing it always needs threads that always continue."
                        : "What you see when you double-press fn: the pill, or your last reply card so you can answer it. Threads follow the setting above.")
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
        .onChange(of: mode) {
            threadCleared = false
            if mode == .recent, recall == .always { recall = .recent }
        }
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
