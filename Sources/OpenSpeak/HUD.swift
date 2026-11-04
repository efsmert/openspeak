import AppKit
import SwiftUI

enum HUDPhase: Equatable {
    /// fn is down, microphone is spinning up. Don't talk yet.
    case starting
    /// Microphone is live. Talk.
    case listening
    /// fn released, waiting for the final transcript.
    case finishing
    case message(String)
}

@MainActor
final class HUDModel: ObservableObject {
    static let barCount = 18

    @Published var phase: HUDPhase = .starting
    @Published var visible = false
    @Published var transcript = ""
    @Published var levels = [CGFloat](repeating: 0, count: barCount)

    func push(_ newLevels: [Float]) {
        var next = levels
        next.append(contentsOf: newLevels.map { CGFloat($0) })
        levels = Array(next.suffix(Self.barCount))
    }

    func reset() {
        transcript = ""
        levels = [CGFloat](repeating: 0, count: Self.barCount)
    }
}

/// A small pill near the bottom of the screen. It never takes focus or
/// mouse clicks, so text still lands in the app you were typing in.
@MainActor
final class HUDController {
    let model = HUDModel()
    private let panel: NSPanel
    private var hideToken = 0

    private static let size = NSSize(width: 620, height: 84)

    init() {
        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let host = NSHostingView(rootView: HUDView(model: model))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: Self.size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
    }

    func show(_ phase: HUDPhase) {
        hideToken += 1
        if !panel.isVisible || !model.visible {
            if !panel.isVisible { model.reset() }
            placeOnActiveScreen()
            model.phase = phase
            panel.orderFrontRegardless()
            DispatchQueue.main.async {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) { self.model.visible = true }
            }
        } else {
            model.phase = phase
        }
    }

    func flash(_ message: String, for seconds: TimeInterval = 2.2) {
        show(.message(message))
        hide(after: seconds)
    }

    func hide(after delay: TimeInterval = 0) {
        hideToken += 1
        let token = hideToken
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard token == self.hideToken else { return }
            withAnimation(.easeIn(duration: 0.14)) { self.model.visible = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                guard token == self.hideToken else { return }
                self.panel.orderOut(nil)
                self.model.reset()
            }
        }
    }

    private func placeOnActiveScreen() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let origin = NSPoint(x: area.midX - Self.size.width / 2, y: area.minY + 14)
        panel.setFrame(NSRect(origin: origin, size: Self.size), display: false)
    }
}

// MARK: - Views

private struct HUDView: View {
    @ObservedObject var model: HUDModel

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            pill
                .scaleEffect(model.visible ? 1 : 0.86, anchor: .bottom)
                .opacity(model.visible ? 1 : 0)
                .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.colorScheme, .dark)
    }

    private var pill: some View {
        HStack(spacing: 10) {
            indicator
                .frame(width: 10, height: 10)
            content
        }
        .padding(.leading, 13)
        .padding(.trailing, hasText ? 15 : 13)
        .frame(height: 34)
        .background(Capsule().fill(Color(white: 0.07).opacity(0.97)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.13), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: model.phase)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: hasText)
    }

    private var hasText: Bool {
        if case .message = model.phase { return true }
        return !model.transcript.isEmpty
    }

    @ViewBuilder
    private var indicator: some View {
        switch model.phase {
        case .starting:
            PulsingDot()
        case .listening:
            Circle()
                .fill(Color(red: 1, green: 0.27, blue: 0.23))
                .shadow(color: Color(red: 1, green: 0.27, blue: 0.23).opacity(0.8), radius: 4)
                .transition(.scale(scale: 0.4).combined(with: .opacity))
        case .finishing:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.8)
        case .message:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.yellow)
        }
    }

    @ViewBuilder
    private var content: some View {
        if case .message(let text) = model.phase {
            Text(text)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
        } else {
            Waveform(levels: model.levels, live: model.phase == .listening)
            if !model.transcript.isEmpty {
                Text(model.transcript)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(model.phase == .finishing ? 0.6 : 0.9))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: 420, alignment: .leading)
                    .fixedSize(horizontal: model.transcript.count < 40, vertical: false)
                    .transition(.opacity)
            }
        }
    }
}

private struct Waveform: View {
    let levels: [CGFloat]
    let live: Bool

    var body: some View {
        HStack(spacing: 2) {
            ForEach(levels.indices, id: \.self) { i in
                Capsule()
                    .fill(Color.white.opacity(live ? 0.92 : 0.28))
                    .frame(width: 2.5, height: live ? 3 + levels[i] * 15 : 3)
            }
        }
        .frame(height: 18)
        .animation(.linear(duration: 0.06), value: levels)
        .animation(.easeOut(duration: 0.2), value: live)
    }
}

private struct PulsingDot: View {
    @State private var bright = false

    var body: some View {
        Circle()
            .fill(Color.white)
            .opacity(bright ? 0.85 : 0.25)
            .scaleEffect(bright ? 1 : 0.75)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.45).repeatForever(autoreverses: true)) { bright = true }
            }
    }
}
