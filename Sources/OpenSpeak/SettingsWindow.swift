import AppKit
import SwiftUI

/// The Settings window, opened from the menu bar icon.
@MainActor
final class SettingsWindow {
    private let agents: [Provider: Agent]
    private let previewIsland: () -> Void
    private var window: NSWindow?

    init(agents: [Provider: Agent], previewIsland: @escaping () -> Void) {
        self.agents = agents
        self.previewIsland = previewIsland
    }

    func show() {
        // Fresh content each time, so it reflects the current threads.
        let content = NSHostingController(rootView: SettingsView(agents: agents, previewIsland: previewIsland))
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
    let agents: [Provider: Agent]
    let previewIsland: () -> Void
    @AppStorage(IslandPosition.key) private var position: IslandPosition = .bottom
    @AppStorage(Provider.key) private var provider: Provider = .claude
    @AppStorage(CallVolumeGuard.scaleKey) private var callScale = CallVolumeGuard.defaultScale
    @AppStorage(ThreadMode.key) private var mode: ThreadMode = .recent
    @AppStorage(ReplyRecall.key) private var recall: ReplyRecall = .never
    @State private var cleared: Set<Provider> = []

    var body: some View {
        Form {
            Section {
                Picker("Ask", selection: $provider) {
                    ForEach(Provider.allCases) { Text($0.name).tag($0) }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Prompts")
            } footer: {
                footnote("Double-press fn to ask, and triple-press to switch. Claude runs in Claude Code and turns the island orange; Muse is Muse Ember 1.1 in OpenCode and turns it blue. Each keeps its own threads.")
            }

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
                footnote("Where the pill and reply cards appear. They grow away from the edges they're placed against.")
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
                footnote("Headphones like AirPods switch to call mode while their mic is on, which plays louder at the same volume. This sets that volume relative to what you were listening at.")
            }

            Section {
                Picker("Threads", selection: $mode) {
                    Text("Always continue the same thread").tag(ThreadMode.always)
                    Text("Continue if used in the last 10 minutes").tag(ThreadMode.recent)
                    Text("Start a new thread every time").tag(ThreadMode.never)
                }
                .pickerStyle(.radioGroup)
            } footer: {
                footnote(explanation)
            }

            Section {
                Picker("Reply card", selection: $recall) {
                    Text("Just the waveform and transcript").tag(ReplyRecall.never)
                    Text("Last reply if it was in the last 10 minutes").tag(ReplyRecall.recent)
                    Text("Always the last reply").tag(ReplyRecall.always)
                        // A card shouldn't outlive its thread.
                        .selectionDisabled(mode == .recent)
                }
                .pickerStyle(.radioGroup)
                .disabled(mode == .never)
            } footer: {
                footnote(mode == .never
                         ? "Not available while every prompt starts a new thread."
                         : mode == .recent
                            ? "What you see when you double-press fn: the pill, or the selected provider's last reply card so you can answer it. Showing it always needs threads that always continue."
                            : "What you see when you double-press fn: the pill, or the selected provider's last reply card so you can answer it. Threads follow the setting above.")
            }

            if mode != .never {
                Section {
                    ForEach(Provider.allCases) { provider in
                        LabeledContent("\(provider.name) thread") {
                            Button(cleared.contains(provider) ? "Next prompt starts fresh" : "Start a New Thread") {
                                agents[provider]?.resetThread()
                                cleared.insert(provider)
                            }
                            .disabled(cleared.contains(provider))
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize()
        .onChange(of: mode) {
            cleared = []
            if mode == .recent, recall == .always { recall = .recent }
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var explanation: String {
        switch mode {
        case .always:
            "Every prompt to a provider goes to its one thread, even across restarts, so context keeps building. Once a thread passes 256k tokens, it's compacted after you've been quiet for 20 minutes."
        case .recent:
            "A prompt within 10 minutes of that provider's last exchange continues its thread; after a longer pause, a new thread starts."
        case .never:
            "Each prompt starts a new thread with no memory of earlier ones."
        }
    }
}
