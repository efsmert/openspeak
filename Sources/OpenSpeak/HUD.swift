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
    /// Written from the audio thread, read every display frame. Deliberately
    /// not @Published: the waveform pulls from it on its own clock.
    let meter = LevelMeter()

    @Published var phase: HUDPhase = .starting {
        didSet {
            let live = phase == .listening
            if live != liveChange.live {
                liveChange = (live, LevelMeter.now)
                if live { listenPulse += 1 }
            }
        }
    }
    @Published var visible = false
    /// Bumped when the mic goes live; drives the island's little bounce.
    @Published private(set) var listenPulse = 0
    @Published private(set) var words: [String] = []
    /// Index of the first word that arrived in the latest update; words from
    /// here on reveal one after another.
    @Published private(set) var revealFrom = 0
    /// When the waveform last switched between idle and live, so it can ease.
    private(set) var liveChange: (live: Bool, at: Double) = (false, 0)

    var transcript: String {
        get { words.joined(separator: " ") }
        set {
            let next = newValue.split(whereSeparator: \.isWhitespace).map(String.init)
            guard next != words else { return }
            // Keep the reveal anchor on the first word that actually changed.
            let common = zip(words, next).prefix { $0 == $1 }.count
            revealFrom = min(common, words.count)
            words = next
        }
    }

    func reset() {
        words = []
        revealFrom = 0
        meter.reset()
        liveChange = (false, 0)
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
                withAnimation(IslandMotion.expand) { self.model.visible = true }
            }
        } else {
            withAnimation(IslandMotion.resize) { model.phase = phase }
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
            withAnimation(IslandMotion.collapse) { self.model.visible = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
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

/// SF Pro, the Dynamic Island's typeface.
private let wordFont = Font.system(size: 13, weight: .medium)
private let wordNSFont = NSFont.systemFont(ofSize: 13, weight: .medium)

/// Springs tuned to feel like the Dynamic Island: quick, with a little give.
enum IslandMotion {
    static let expand = Animation.spring(response: 0.48, dampingFraction: 0.74)
    static let collapse = Animation.spring(response: 0.36, dampingFraction: 0.92)
    static let resize = Animation.spring(response: 0.44, dampingFraction: 0.8)
}

private struct HUDView: View {
    @ObservedObject var model: HUDModel

    private static let height: CGFloat = 34
    /// Size of the capsule it grows out of and shrinks back into.
    private static let seed = CGSize(width: 44, height: 20)

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            island
                .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.colorScheme, .dark)
    }

    private var island: some View {
        HStack(spacing: 10) { content }
            .padding(.horizontal, 14)
            .frame(height: Self.height)
            .fixedSize()
            // Content arrives slightly after the shape starts growing and
            // leaves before it finishes shrinking.
            .blur(radius: model.visible ? 0 : 7)
            .scaleEffect(model.visible ? 1 : 0.7)
            .opacity(model.visible ? 1 : 0)
            .frame(width: model.visible ? nil : Self.seed.width, height: model.visible ? Self.height : Self.seed.height)
            .background(Capsule(style: .continuous).fill(Color.black))
            .clipShape(Capsule(style: .continuous))
            // The black shape itself pops in fast and fades only at the very end.
            .animation(model.visible ? .easeOut(duration: 0.1) : .easeIn(duration: 0.16).delay(0.14)) {
                $0.opacity(model.visible ? 1 : 0)
            }
            .keyframeAnimator(initialValue: 1.0, trigger: model.listenPulse) { view, scale in
                view.scaleEffect(scale, anchor: .bottom)
            } keyframes: { _ in
                SpringKeyframe(1.055, duration: 0.12, spring: .snappy)
                SpringKeyframe(1.0, duration: 0.45, spring: .bouncy(duration: 0.45, extraBounce: 0.12))
            }
            .animation(IslandMotion.resize, value: model.words)
    }

    @ViewBuilder
    private var content: some View {
        if case .message(let text) = model.phase {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.yellow)
            Text(text)
                .font(wordFont)
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
        } else {
            Waveform(meter: model.meter, liveChange: model.liveChange, running: model.visible)
            if !model.words.isEmpty {
                TranscriptRow(words: model.words, revealFrom: model.revealFrom, dimmed: model.phase == .finishing)
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .leading)))
            }
        }
    }
}

/// Scrolling level bars drawn every display frame. Bars sit on a time grid
/// and glide left continuously; each bar's height is the loudest moment in
/// its slot. When the mic goes live the bars ripple-bounce once, left to
/// right, as the cue to start talking.
private struct Waveform: View {
    let meter: LevelMeter
    let liveChange: (live: Bool, at: Double)
    let running: Bool

    private static let bars = 18
    private static let barWidth: CGFloat = 2.5
    private static let pitch: CGFloat = 4.5
    private static let slot: Double = 0.05 // seconds of audio per bar
    private static let ease: Double = 0.3 // idle <-> live transition
    private static let rippleStagger: Double = 0.016
    private static let hop: Double = 0.24

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: !running)) { timeline in
            // Reading the frame's date makes SwiftUI redraw the canvas every frame.
            let now = LevelMeter.time(of: timeline.date)
            Canvas { context, size in
                let since = now - liveChange.at
                let p = min(max(since / Self.ease, 0), 1)
                let eased = 1 - pow(1 - p, 3)
                let amount = CGFloat(liveChange.live ? eased : 1 - eased)

                let t = now - meter.delay
                let newest = (t / Self.slot).rounded(.down)
                let phase = CGFloat(t / Self.slot - newest) * amount // freeze scroll when idle
                let midY = size.height / 2

                for k in 0...Self.bars {
                    let x = size.width - Self.barWidth - (CGFloat(k) + phase) * Self.pitch
                    guard x > -Self.barWidth else { continue }
                    var level: CGFloat = 0
                    if amount > 0 {
                        let end = (newest - Double(k) + 1) * Self.slot
                        level = CGFloat(pow(meter.peak(from: end - Self.slot, to: end), 0.85))
                    }
                    var height = 3 + level * 15 * amount
                    if liveChange.live {
                        let column = Double(Self.bars - k) // 0 = leftmost
                        height += CGFloat(Self.bounce(since - column * Self.rippleStagger)) * 11
                    }
                    // Soften bars as they reach either edge.
                    let edge = min(x / 10, (size.width - x - Self.barWidth) / 4 + 0.4, 1)
                    let alpha = (0.3 + 0.65 * Double(amount)) * Double(max(edge, 0))
                    let rect = CGRect(x: x, y: midY - height / 2, width: Self.barWidth, height: height)
                    context.fill(Capsule().path(in: rect), with: .color(.white.opacity(alpha)))
                }
            }
        }
        .frame(width: CGFloat(Self.bars) * Self.pitch, height: 20)
    }

    /// One hop and a smaller rebound, 0...1, over about 0.4 s.
    private static func bounce(_ t: Double) -> Double {
        guard t > 0 else { return 0 }
        let u = t / hop
        if u < 1 { return sin(.pi * u) }
        if u < 1.6 { return 0.3 * sin(.pi * (u - 1) / 0.6) }
        return 0
    }
}

// MARK: - Transcript

/// One line of words, newest on the right. Each new word fades in on its
/// own; older words slide left and fade out under the leading edge.
private struct TranscriptRow: View {
    let words: [String]
    let revealFrom: Int
    let dimmed: Bool

    private static let maxWidth: CGFloat = 420
    private static let spacing: CGFloat = 3.6

    var body: some View {
        TailRow(spacing: Self.spacing, maxWidth: Self.maxWidth) {
            ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                Text(word)
                    .font(wordFont)
                    .foregroundStyle(.white.opacity(dimmed ? 0.6 : 0.92))
                    .contentTransition(.opacity) // revised words cross-fade in place
                    .transition(.asymmetric(
                        insertion: .modifier(active: WordReveal(progress: 0), identity: WordReveal(progress: 1))
                            .animation(.easeOut(duration: 0.42).delay(Double(max(0, index - revealFrom)) * 0.055)),
                        removal: .identity
                    ))
            }
        }
        .mask(alignment: .trailing) { fadeMask }
        .animation(.easeOut(duration: 0.25), value: dimmed)
    }

    /// Fade the leading edge only once the line overflows.
    private var fadeMask: some View {
        let overflowing = Self.naturalWidth(words) > Self.maxWidth
        return HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: overflowing ? 28 : 0)
            Rectangle()
        }
    }

    private static func naturalWidth(_ words: [String]) -> CGFloat {
        let attributes: [NSAttributedString.Key: Any] = [.font: wordNSFont]
        let text = words.reduce(CGFloat(0)) { $0 + ($1 as NSString).size(withAttributes: attributes).width }
        return text + spacing * CGFloat(max(0, words.count - 1))
    }
}

private struct WordReveal: ViewModifier {
    let progress: Double

    func body(content: Content) -> some View {
        content
            .opacity(progress)
            .blur(radius: (1 - progress) * 5)
            .offset(y: (1 - progress) * 4)
            .scaleEffect(0.94 + 0.06 * progress, anchor: .bottomLeading)
    }
}

/// Lays words out in a row and right-aligns them, so when the row is wider
/// than `maxWidth` the oldest words run off the leading edge.
private struct TailRow: Layout {
    var spacing: CGFloat
    var maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let total = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, sizes.count - 1))
        return CGSize(width: min(total, maxWidth), height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let total = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, sizes.count - 1))
        var x = bounds.maxX - total
        for (subview, size) in zip(subviews, sizes) {
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
            x += size.width + spacing
        }
    }
}
