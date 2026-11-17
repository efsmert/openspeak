import AppKit
import SwiftUI

/// The Settings window, opened from the menu bar icon.
@MainActor
final class SettingsWindow {
    private let agent: ClaudeAgent
    private let previewIsland: () -> Void
    private var window: NSWindow?

    init(agent: ClaudeAgent, previewIsland: @escaping () -> Void) {
        self.agent = agent
        self.previewIsland = previewIsland
    }

    func show() {
        // Fresh content each time, so it reflects the current thread.
        let content = NSHostingController(rootView: SettingsView(agent: agent, previewIsland: previewIsland))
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
    let previewIsland: () -> Void
    @AppStorage(IslandPosition.key) private var position: IslandPosition = .bottom
    @AppStorage(CallVolumeGuard.scaleKey) private var callScale = CallVolumeGuard.defaultScale
    @AppStorage(ClaudeAgent.ThreadMode.key) private var mode: ClaudeAgent.ThreadMode = .recent
    @AppStorage(ClaudeAgent.ReplyRecall.key) private var recall: ClaudeAgent.ReplyRecall = .never
    @State private var threadCleared = false

    var body: some View {
        Form {
            Section {
                Picker("Position on screen", selection: $position) {
                    ForEach(IslandPosition.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: position) {
                    // Let the setting land in defaults before the island reads it.
                    DispatchQueue.main.async { previewIsland() }
                }
            } header: {
                Text("Island")
            } footer: {
                Text("Where the pill and Claude's reply card appear. They grow away from the edges they're placed against.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                LabeledContent("Volume while the mic is on") {
                    HStack(spacing: 8) {
                        Slider(value: $callScale, in: 0.3...1, step: 0.05)
                            .frame(width: 140)
                        Text(callScale >= 0.995 ? "Same" : "\(Int((callScale * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
            } header: {
                Text("Bluetooth headphones")
            } footer: {
                Text("Headphones like AirPods switch to call mode while their mic is on, which plays louder at the same volume. This sets that volume relative to what you were listening at.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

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
            "Every prompt goes to one thread, even across restarts, so context keeps building. Once it passes 256k tokens, it's compacted after you've been quiet for 20 minutes."
        case .recent:
            "A prompt within 10 minutes of the last exchange continues that thread; after a longer pause, a new thread starts."
        case .never:
            "Each prompt starts a new thread with no memory of earlier ones."
        }
    }
}
