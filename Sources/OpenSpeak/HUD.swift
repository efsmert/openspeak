import AppKit
import SwiftUI

enum HUDPhase: Equatable {
    /// fn is down, microphone is spinning up. Don't talk yet.
    case starting
    /// Microphone is live. Talk.
    case listening
    /// fn released, waiting for the final transcript.
    case finishing
    /// An open prompt the user is typing into; the mic is off.
    case typing
    case message(String)
}

/// Where on the screen the island sits. Set in Settings.
enum IslandPosition: String, CaseIterable, Identifiable {
    case bottom, bottomLeft, bottomRight, top, topLeft, topRight

    var id: String { rawValue }
    static let key = "islandPosition"

    static var current: IslandPosition {
        UserDefaults.standard.string(forKey: key).flatMap(IslandPosition.init) ?? .bottom
    }

    var title: String {
        switch self {
        case .bottom: "Bottom center"
        case .bottomLeft: "Bottom left"
        case .bottomRight: "Bottom right"
        case .top: "Top center"
        case .topLeft: "Top left"
        case .topRight: "Top right"
        }
    }

    var atTop: Bool { self == .top || self == .topLeft || self == .topRight }
    var atLeft: Bool { self == .bottomLeft || self == .topLeft }
    var atRight: Bool { self == .bottomRight || self == .topRight }

    /// The island hugs this corner or edge of its panel and grows away from it.
    var alignment: Alignment {
        switch self {
        case .bottom: .bottom
        case .bottomLeft: .bottomLeading
        case .bottomRight: .bottomTrailing
        case .top: .top
        case .topLeft: .topLeading
        case .topRight: .topTrailing
        }
    }

    /// Space between the island and the screen edges it hugs.
    var margins: EdgeInsets {
        EdgeInsets(top: atTop ? 10 : 0, leading: atLeft ? 14 : 0,
                   bottom: atTop ? 0 : 14, trailing: atRight ? 14 : 0)
    }
}

/// A color as three 0...1 components, so it can be blended per frame.
struct RGB: Equatable {
    var r: Double, g: Double, b: Double
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    static let white = RGB(1, 1, 1)
    var color: Color { Color(red: r, green: g, blue: b) }

    func mixed(with other: RGB, _ amount: Double) -> RGB {
        RGB(r + (other.r - r) * amount, g + (other.g - g) * amount, b + (other.b - b) * amount)
    }
}

/// The waveform's color, easing from one to another since `at`.
struct Tint {
    var from = RGB.white
    var to = RGB.white
    var at: Double = 0
    static func steady(_ color: RGB) -> Tint { Tint(from: color, to: color, at: 0) }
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
                // The bounce is for the pill; an open reply card stays still.
                if live, reply == nil { listenPulse += 1 }
            }
        }
    }
    enum Stage { case hidden, blob, expanded }
    /// hidden → blob (pops into existence) → expanded (springs open), and back.
    @Published var stage: Stage = .hidden
    var visible: Bool { stage != .hidden }
    /// Bumped when the mic goes live; drives the island's little bounce.
    @Published private(set) var listenPulse = 0
    @Published private(set) var words: [String] = []
    /// Index of the first word that arrived in the latest update; words from
    /// here on reveal one after another.
    @Published private(set) var revealFrom = 0
    /// When the waveform last switched between idle and live, so it can ease.
    private(set) var liveChange: (live: Bool, at: Double) = (false, 0)

    /// This press goes to a provider (its color), or nil to dictate (white).
    @Published var accent: Provider? {
        didSet {
            guard accent != oldValue else { return }
            let now = LevelMeter.now
            // Start from wherever a switch in progress had got to.
            let p = min(max((now - tint.at) / 0.3, 0), 1)
            tint = Tint(from: tint.from.mixed(with: tint.to, p), to: accent?.rgb ?? .white, at: now)
        }
    }
    /// The waveform's color, easing between white and the providers' colors.
    private(set) var tint = Tint()
    var accentColor: RGB { accent?.rgb ?? .white }
    /// Text typed into an open prompt (nil while it's listening instead).
    @Published var typed: String?
    /// Shown dimmed in an open prompt before anything is said or typed.
    @Published var placeholder: String?
    /// The provider's answer, streaming into the opened island.
    struct Reply: Equatable {
        var provider: Provider
        var prompt: String
        var text = ""
        var status: String? = "Thinking"
        var done = false
        var failed = false
        /// The previous answer, dimmed while a follow-up waits for its own.
        var stale = false
    }
    @Published var reply: Reply?
    /// A follow-up is being spoken over the open card.
    @Published var replyListening = false
    /// The pointer is over the island (it then takes scrolls and clicks).
    @Published var hovered = false
    /// Where the island sits; read each time it appears.
    @Published var position = IslandPosition.bottom
    /// The island's frame in the panel, top-left origin.
    var islandFrame: CGRect = .zero
    /// Clicking an open reply dismisses it.
    var onReplyTap: (() -> Void)?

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
        clearTranscript()
        liveChange = (false, 0)
        accent = nil
        typed = nil
        placeholder = nil
        reply = nil
        replyListening = false
        hovered = false
    }

    func clearTranscript() {
        words = []
        revealFrom = 0
        meter.reset()
    }
}

/// A small pill near the bottom of the screen. It never takes focus, and
/// ignores the mouse except over an open Claude reply (to scroll or dismiss
/// it), so text still lands in the app you were typing in.
@MainActor
final class HUDController {
    let model = HUDModel()
    private let panel: NSPanel
    private var hideToken = 0
    private var hoverTimer: Timer?
    /// When a finished reply folds away by itself (pushed back while hovered).
    private var replyDeadline: Date?
    /// Each provider's latest reply, kept up to date while its card is
    /// hidden: hiding a card doesn't stop the reply.
    private var replies: [Provider: HUDModel.Reply] = [:]

    /// Room for the tallest reply; everything outside the island is clear
    /// and click-through.
    private static let size = NSSize(width: 620, height: 480)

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
        model.onReplyTap = { [weak self] in self?.hide() }
        NotificationCenter.default.addObserver(forName: Agent.threadReset, object: nil, queue: .main) { [weak self] note in
            let provider = (note.object as? String).flatMap(Provider.init)
            MainActor.assumeIsolated { if let provider { self?.forgetLastReply(provider) } }
        }
    }

    func show(_ phase: HUDPhase) {
        hideToken += 1
        let token = hideToken
        if panel.isVisible, model.stage == .expanded {
            if model.reply != nil { stopHoverTracking() }
            withAnimation(model.reply != nil ? IslandMotion.expand : IslandMotion.resize) {
                model.reply = nil
                model.phase = phase
            }
            return
        }
        if !panel.isVisible {
            model.reset()
            model.stage = .hidden
            placeOnActiveScreen()
            panel.orderFrontRegardless()
        }
        // Reopening while a dismissed reply card is still shrinking away.
        if model.reply != nil {
            stopHoverTracking()
            model.reply = nil
        }
        model.phase = phase
        DispatchQueue.main.async {
            guard token == self.hideToken else { return }
            // A small solid blob pops into existence…
            if self.model.stage == .hidden {
                withAnimation(IslandMotion.spawn) { self.model.stage = .blob }
            }
            // …and immediately springs open.
            DispatchQueue.main.asyncAfter(deadline: .now() + IslandMotion.spawnHold) {
                guard token == self.hideToken else { return }
                withAnimation(IslandMotion.expand) { self.model.stage = .expanded }
            }
        }
    }

    /// A reply card is on screen.
    var replyOpen: Bool { panel.isVisible && model.stage == .expanded && model.reply != nil }

    /// The provider of the reply card on screen, if any.
    var replyProvider: Provider? { replyOpen ? model.reply?.provider : nil }

    /// Colors the waveform for a provider (or white for dictation).
    func setAccent(_ provider: Provider?) {
        guard model.accent != provider else { return }
        withAnimation(IslandMotion.resize) { model.accent = provider }
    }

    /// Shows what's being typed into an open prompt (nil: back to listening).
    func setTyped(_ text: String?) {
        if text != nil, model.phase != .typing { model.phase = .typing }
        withAnimation(.easeOut(duration: 0.15)) { model.typed = text }
    }

    func setPlaceholder(_ text: String?) {
        withAnimation(.easeOut(duration: 0.2)) { model.placeholder = text }
    }

    /// Swaps an open reply card for the pill (the provider was switched).
    func leaveCard(_ phase: HUDPhase) {
        guard model.reply != nil else { return }
        stopHoverTracking()
        withAnimation(IslandMotion.expand) {
            model.reply = nil
            model.replyListening = false
            model.phase = phase
        }
    }

    // MARK: Claude replies

    // MARK: The last reply

    /// Where each provider's last reply is kept. Claude's keys predate Muse.
    private static func lastReplyKeys(_ provider: Provider) -> (prompt: String, text: String, at: String) {
        provider == .claude
            ? ("lastReplyPrompt", "lastReplyText", "lastReplyAt")
            : (provider.key("LastReplyPrompt"), provider.key("LastReplyText"), provider.key("LastReplyAt"))
    }

    /// Each provider's most recent finished reply, kept (across launches) so
    /// a double press can bring it back.
    private func rememberReply(_ reply: HUDModel.Reply) {
        guard !reply.failed, !reply.text.isEmpty else { return }
        let defaults = UserDefaults.standard
        let keys = Self.lastReplyKeys(reply.provider)
        defaults.set(reply.prompt, forKey: keys.prompt)
        defaults.set(reply.text, forKey: keys.text)
        defaults.set(Date().timeIntervalSince1970, forKey: keys.at)
    }

    private func forgetLastReply(_ provider: Provider) {
        let keys = Self.lastReplyKeys(provider)
        [keys.prompt, keys.text, keys.at].forEach(UserDefaults.standard.removeObject)
    }

    /// Opens the provider's reply card, listening for a follow-up: one still
    /// coming in (always), or the last one if `recall` allows it. Returns
    /// false to show the pill.
    func reopenLastReply(_ recall: ReplyRecall, provider: Provider) -> Bool {
        if let live = replies[provider], !live.done {
            present(live, listening: true)
            return true
        }
        let defaults = UserDefaults.standard
        let keys = Self.lastReplyKeys(provider)
        guard recall != .never,
              let prompt = defaults.string(forKey: keys.prompt),
              let text = defaults.string(forKey: keys.text) else { return false }
        let age = Date().timeIntervalSince1970 - defaults.double(forKey: keys.at)
        if recall == .recent, age > Agent.threadWindow { return false }

        var reply = HUDModel.Reply(provider: provider, prompt: prompt, text: text)
        reply.status = nil
        reply.done = true
        present(reply, listening: true)
        return true
    }

    /// Opens the island straight into a reply card.
    private func present(_ reply: HUDModel.Reply, listening: Bool) {
        hideToken += 1
        replyDeadline = nil
        if !panel.isVisible {
            model.reset()
            placeOnActiveScreen()
            panel.orderFrontRegardless()
        }
        model.clearTranscript()
        model.phase = .starting
        withAnimation(IslandMotion.expand) {
            model.stage = .expanded
            model.accent = reply.provider
            model.reply = reply
            model.replyListening = listening
        }
        startHoverTracking()
        if reply.done, !listening { scheduleReplyDismissal(reply) }
    }

    // MARK: Follow-ups over an open card

    /// Starts listening for a follow-up without hiding the card: its top
    /// line shows a small waveform and the words as they're heard.
    func beginFollowUp() {
        hideToken += 1 // a tap may have scheduled the card to close
        replyDeadline = nil
        model.clearTranscript()
        model.phase = .starting
        withAnimation(IslandMotion.resize) { model.replyListening = true }
    }

    /// The mic is live, or (false) the follow-up was released.
    func followUpLive(_ live: Bool) {
        guard model.replyListening, model.phase != .typing else { return }
        model.phase = live ? .listening : .finishing
    }

    /// Back to the card as it was (nothing was said, or it was cancelled).
    func endFollowUp() {
        guard model.replyListening else { return }
        withAnimation(IslandMotion.resize) {
            model.replyListening = false
            model.typed = nil
        }
        if let reply = model.reply, reply.done { scheduleReplyDismissal(reply) }
    }

    /// Opens the island into a reply card for `prompt`. On a card that's
    /// already open, the prompt line swaps and the old answer dims until the
    /// new one starts arriving.
    func showReply(prompt: String, provider: Provider) {
        hideToken += 1
        replyDeadline = nil
        model.typed = nil
        model.placeholder = nil
        if replyOpen, var reply = model.reply, reply.provider == provider {
            reply.prompt = prompt
            reply.status = "Thinking"
            reply.done = false
            reply.failed = false
            reply.stale = !reply.text.isEmpty
            withAnimation(IslandMotion.resize) {
                model.replyListening = false
                model.reply = reply
            }
            replies[provider] = reply
            startHoverTracking()
            return
        }
        if !panel.isVisible {
            model.reset()
            placeOnActiveScreen()
            panel.orderFrontRegardless()
        }
        withAnimation(IslandMotion.expand) {
            model.stage = .expanded
            model.accent = provider
            model.replyListening = false
            model.reply = HUDModel.Reply(provider: provider, prompt: prompt)
        }
        replies[provider] = model.reply
        startHoverTracking()
    }

    /// The provider's card is the one on screen.
    private func showing(_ provider: Provider) -> Bool {
        panel.isVisible && model.stage != .hidden && model.reply?.provider == provider
    }

    /// Changes the provider's latest reply, and its card if it's on screen.
    private func updateReply(_ provider: Provider, _ animation: Animation, _ change: (inout HUDModel.Reply) -> Void) {
        guard var reply = replies[provider] else { return }
        change(&reply)
        replies[provider] = reply
        if showing(provider) { withAnimation(animation) { model.reply = reply } }
    }

    func appendReply(_ text: String, provider: Provider) {
        updateReply(provider, IslandMotion.resize) { reply in
            if reply.stale {
                reply.text = ""
                reply.stale = false
            }
            reply.text += text
            reply.status = nil
        }
    }

    func replyTool(_ name: String, provider: Provider) {
        updateReply(provider, .easeOut(duration: 0.2)) { $0.status = Self.describe(tool: name) }
    }

    func finishReply(error: String?, provider: Provider) {
        let visible = showing(provider)
        updateReply(provider, IslandMotion.resize) { reply in
            reply.done = true
            reply.status = nil
            if let error, reply.text.isEmpty || reply.stale {
                reply.text = error
                reply.failed = true
            }
            reply.stale = false
        }
        guard let reply = replies[provider] else { return }
        rememberReply(reply)
        if visible {
            if !model.replyListening { scheduleReplyDismissal(reply) }
        } else if !panel.isVisible {
            // It finished while hidden: bring it back to be read. (With the
            // island in use for something else, it waits for a double press.)
            present(reply, listening: false)
        }
    }

    /// Leave time to read it, about 3.5 words a second.
    private func scheduleReplyDismissal(_ reply: HUDModel.Reply) {
        let words = Double(reply.text.split(whereSeparator: \.isWhitespace).count)
        replyDeadline = Date().addingTimeInterval(min(max(6 + words / 3.5, 8), 45))
    }

    private static func describe(tool name: String) -> String {
        switch name {
        case "Read": return "Reading"
        case "Grep", "Glob": return "Searching"
        case "Bash": return "Running a command"
        case "Edit", "Write", "NotebookEdit": return "Editing"
        case "WebSearch": return "Searching the web"
        case "WebFetch": return "Reading the web"
        case "Task", "Agent": return "Delegating"
        case "TodoWrite": return "Planning"
        case "MuseFallback": return "Trying OpenRouter"
        default: return name.hasPrefix("mcp__") ? "Using a connector" : "Using \(name)"
        }
    }

    /// While a reply is open, let the pointer interact with the island only
    /// when it's over it, and fold the reply away once its time is up.
    private func startHoverTracking() {
        guard hoverTimer == nil else { return }
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.trackHover() }
        }
    }

    private func stopHoverTracking() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        replyDeadline = nil
        panel.ignoresMouseEvents = true
        if model.hovered { model.hovered = false }
    }

    private func trackHover() {
        let f = model.islandFrame
        let rect = NSRect(x: panel.frame.minX + f.minX, y: panel.frame.maxY - f.maxY, width: f.width, height: f.height)
        let inside = model.reply != nil && rect.contains(NSEvent.mouseLocation)
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        if model.hovered != inside { model.hovered = inside }
        guard let deadline = replyDeadline else { return }
        if inside {
            replyDeadline = max(deadline, Date().addingTimeInterval(2.5))
        } else if Date() >= deadline {
            hide()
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
            self.stopHoverTracking()
            // Pull back into the blob (a reply card goes straight there; its
            // content blurs away as it shrinks)…
            withAnimation(IslandMotion.collapse) { self.model.stage = .blob }
            DispatchQueue.main.asyncAfter(deadline: .now() + IslandMotion.collapseHold) {
                guard token == self.hideToken else { return }
                // …then shrink it away to nothing.
                withAnimation(IslandMotion.vanish) { self.model.stage = .hidden }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    guard token == self.hideToken else { return }
                    self.panel.orderOut(nil)
                    self.model.reset()
                }
            }
        }
    }

    /// Shows the island for a moment where it will appear (after the
    /// position setting changes), unless it's in use.
    func preview() {
        guard !panel.isVisible else { return }
        show(.starting)
        hide(after: 1.3)
    }

    private func placeOnActiveScreen() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let position = IslandPosition.current
        model.position = position
        // The panel sits against the chosen edges; the island hugs the same
        // edges inside it (see `IslandPosition.margins`).
        let x = position.atLeft ? area.minX
            : position.atRight ? area.maxX - Self.size.width
            : area.midX - Self.size.width / 2
        let y = position.atTop ? area.maxY - Self.size.height : area.minY
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: Self.size), display: false)
    }
}

// MARK: - Views

/// SF Pro, the Dynamic Island's typeface.
private let wordFont = Font.system(size: 13, weight: .medium)
private let wordNSFont = NSFont.systemFont(ofSize: 13, weight: .medium)

/// Springs tuned to feel like the Dynamic Island: quick, with a little give.
enum IslandMotion {
    /// Dot → blob, with a little overshoot.
    static let spawn = Animation.spring(response: 0.26, dampingFraction: 0.58)
    /// How long the blob exists before it starts opening.
    static let spawnHold: TimeInterval = 0.08
    static let expand = Animation.spring(response: 0.5, dampingFraction: 0.72)
    static let resize = Animation.spring(response: 0.44, dampingFraction: 0.8)
    /// A reply card growing as text streams in: smooth, no overshoot.
    static let grow = Animation.spring(response: 0.38, dampingFraction: 1)
    static let collapse = Animation.spring(response: 0.34, dampingFraction: 0.86)
    static let collapseHold: TimeInterval = 0.2
    /// Blob → nothing.
    static let vanish = Animation.spring(response: 0.22, dampingFraction: 0.95)
}

private struct HUDView: View {
    @ObservedObject var model: HUDModel

    private static let height: CGFloat = 34
    /// The blob it grows out of and shrinks back into.
    private static let blob = CGSize(width: 30, height: 22)

    var body: some View {
        island
            .padding(model.position.margins)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: model.position.alignment)
            .environment(\.colorScheme, .dark)
    }

    private var island: some View {
        let expanded = model.stage == .expanded
        let present = model.stage != .hidden
        let reply = expanded ? model.reply : nil
        let radius: CGFloat = !expanded ? Self.blob.height / 2 : reply != nil ? 22 : Self.height / 2
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let pulseAnchor: UnitPoint = model.position.atTop ? .top : .bottom
        // One container for both contents, so there is a single black shape
        // that morphs between them. (A Group would give each content its own
        // shape: one would vanish while the other popped in at its own size.)
        return IslandStack(current: reply != nil ? .card : .pill) {
            if let reply {
                ReplyView(reply: reply, hovered: model.hovered, model: model)
                    .frame(width: 452)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutValue(key: IslandRole.self, value: .card)
                    .transition(.blurReplace)
            } else {
                HStack(spacing: 10) { content }
                    .padding(.horizontal, 14)
                    .frame(height: Self.height)
                    .fixedSize()
                    .layoutValue(key: IslandRole.self, value: .pill)
                    .transition(.blurReplace)
            }
        }
            // Content lives only in the opened island; it un-blurs as the
            // shape grows and blurs away as it pulls back.
            .blur(radius: expanded ? 0 : 6)
            .scaleEffect(expanded ? 1 : 0.6)
            .opacity(expanded ? 1 : 0)
            .frame(width: expanded ? nil : Self.blob.width,
                   height: expanded ? (reply != nil ? nil : Self.height) : Self.blob.height)
            .background(shape.fill(Color.black))
            .clipShape(shape)
            .contentShape(shape)
            .onTapGesture { if model.reply != nil { model.onReplyTap?() } }
            // The shape never fades: it grows from a point and shrinks back to one.
            .scaleEffect(present ? 1 : 0.06)
            .animation(present ? nil : .linear(duration: 0.01).delay(0.13)) {
                $0.opacity(present ? 1 : 0)
            }
            .keyframeAnimator(initialValue: 1.0, trigger: model.listenPulse) { [pulseAnchor] view, scale in
                view.scaleEffect(scale, anchor: pulseAnchor)
            } keyframes: { _ in
                SpringKeyframe(1.055, duration: 0.12, spring: .snappy)
                SpringKeyframe(1.0, duration: 0.45, spring: .bouncy(duration: 0.45, extraBounce: 0.12))
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { model.islandFrame = $0 }
            .animation(IslandMotion.resize, value: model.words)
            .animation(IslandMotion.resize, value: model.typed)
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
            Waveform(meter: model.meter, liveChange: model.liveChange, running: model.visible,
                     tint: model.tint)
            if let typed = model.typed {
                TypedRow(text: typed, caret: model.accentColor.color, font: wordNSFont, maxWidth: 420)
                    .transition(.opacity)
            } else if !model.words.isEmpty {
                TranscriptRow(words: model.words, revealFrom: model.revealFrom, dimmed: model.phase == .finishing)
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .leading)))
            } else if let placeholder = model.placeholder {
                Text(placeholder)
                    .font(wordFont)
                    .foregroundStyle(.white.opacity(0.4))
                    .transition(.opacity)
            }
        }
    }
}

enum IslandRole: LayoutValueKey {
    case pill, card
    static let defaultValue = IslandRole.pill
}

/// Stacks the island's contents and takes the size of the current one only.
/// While one content fades out and the other fades in, the outgoing one
/// doesn't hold the island open, so the shape glides straight to the new size.
private struct IslandStack: Layout {
    let current: IslandRole

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let live = subviews.last { $0[IslandRole.self] == current } ?? subviews.last
        return live?.sizeThatFits(proposal) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            let size = subview.sizeThatFits(subview[IslandRole.self] == current ? ProposedViewSize(bounds.size) : .unspecified)
            subview.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: ProposedViewSize(size))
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
    var bars = 18
    /// Its color; eases over `ease` from a switch.
    var tint = Tint()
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

                let blend = min(max((now - tint.at) / Self.ease, 0), 1)
                let color = tint.from.mixed(with: tint.to, blend).color

                let t = now - meter.delay
                let newest = (t / Self.slot).rounded(.down)
                let phase = CGFloat(t / Self.slot - newest) * amount // freeze scroll when idle
                let midY = size.height / 2

                for k in 0...bars {
                    let x = size.width - Self.barWidth - (CGFloat(k) + phase) * Self.pitch
                    guard x > -Self.barWidth else { continue }
                    var level: CGFloat = 0
                    if amount > 0 {
                        let end = (newest - Double(k) + 1) * Self.slot
                        level = CGFloat(pow(meter.peak(from: end - Self.slot, to: end), 0.85))
                    }
                    var height = 3 + level * 15 * amount
                    if liveChange.live {
                        let column = Double(bars - k) // 0 = leftmost
                        height += CGFloat(Self.bounce(since - column * Self.rippleStagger)) * 11
                    }
                    // Soften bars as they reach either edge.
                    let edge = min(x / 10, (size.width - x - Self.barWidth) / 4 + 0.4, 1)
                    let alpha = (0.3 + 0.65 * Double(amount)) * Double(max(edge, 0))
                    let rect = CGRect(x: x, y: midY - height / 2, width: Self.barWidth, height: height)
                    context.fill(Capsule().path(in: rect), with: .color(color.opacity(alpha)))
                }
            }
        }
        .frame(width: CGFloat(bars) * Self.pitch, height: 20)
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

// MARK: - Claude

/// A thin gray arc with a fading tail, turning while Claude works.
private struct Spinner: View {
    private static let period: Double = 0.85 // seconds per turn

    var body: some View {
        TimelineView(.animation) { timeline in
            let turn = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.period) / Self.period
            Circle()
                .trim(from: 0, to: 0.72)
                .stroke(
                    AngularGradient(
                        colors: [.white.opacity(0), .white.opacity(0.55)],
                        center: .center,
                        startAngle: .degrees(0),
                        endAngle: .degrees(0.72 * 360)
                    ),
                    style: StrokeStyle(lineWidth: 1.6, lineCap: .round)
                )
                .rotationEffect(.degrees(turn * 360))
        }
        .padding(1)
    }
}

/// The opened island: the prompt on top, Claude's answer streaming below.
/// Follows the newest text while it streams; scrolls when hovered.
private struct ReplyView: View {
    let reply: HUDModel.Reply
    let hovered: Bool
    @ObservedObject var model: HUDModel
    @State private var textHeight: CGFloat = 0
    /// Whether there's text scrolled out of view above / below.
    @State private var moreAbove = false
    @State private var moreBelow = false

    private static let maxBody: CGFloat = 320
    private static let fade: CGFloat = 18

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                if !reply.done && !model.replyListening {
                    Spinner()
                        .frame(width: 13, height: 13)
                        .transition(.opacity.combined(with: .scale(scale: 0.5)))
                }
                if model.replyListening, let typed = model.typed {
                    // A follow-up being typed.
                    TypedRow(text: typed, caret: reply.provider.rgb.color,
                             font: .systemFont(ofSize: 12, weight: .medium), maxWidth: 440)
                        .transition(.opacity)
                    Spacer(minLength: 6)
                } else if model.replyListening {
                    // A follow-up being spoken: the words as they're heard,
                    // and a small waveform, all on this one line.
                    Text(model.words.isEmpty ? model.placeholder ?? "Listening" : model.words.joined(separator: " "))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(model.words.isEmpty ? 0.45 : 0.85))
                        .lineLimit(1)
                        .truncationMode(.head)
                        .contentTransition(.opacity)
                        .animation(.easeOut(duration: 0.2), value: model.words)
                        .transition(.opacity)
                    Spacer(minLength: 6)
                    Waveform(meter: model.meter, liveChange: model.liveChange, running: model.visible, bars: 11,
                             tint: .steady(reply.provider.rgb))
                        .scaleEffect(0.8, anchor: .trailing)
                        .frame(height: 15)
                        .transition(.opacity.combined(with: .scale(scale: 0.6, anchor: .trailing)))
                } else {
                    Text(reply.prompt)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                        .truncationMode(.head)
                        .transition(.opacity)
                    Spacer(minLength: 6)
                }
                if let status = reply.status, !model.replyListening {
                    Text(status)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                        .phaseAnimator([false, true]) { view, bright in
                            view.opacity(bright ? 1 : 0.45)
                        } animation: { _ in .easeInOut(duration: 0.75) }
                        .transition(.opacity)
                }
            }
            if !reply.text.isEmpty {
                answer(reply.text)
                    .transition(.opacity)
            }
        }
    }

    private func answer(_ text: String) -> some View {
        let overflowing = textHeight > Self.maxBody
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: hovered) {
                VStack(spacing: 0) {
                    Text(Self.render(text))
                        .font(.system(size: 13))
                        .foregroundStyle(reply.failed ? Color.yellow : Color.white.opacity(reply.stale ? 0.4 : 0.92))
                        .animation(.easeOut(duration: 0.3), value: reply.stale)
                        .lineSpacing(2.5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        // Measured after layout, outside any animation, so
                        // animate here: the card then glides open line by line.
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            withAnimation(IslandMotion.grow) { textHeight = height }
                        }
                    Color.clear.frame(height: 1).id("end")
                }
            }
            .scrollDisabled(!overflowing)
            .frame(height: min(textHeight + 1, Self.maxBody))
            .onScrollGeometryChange(for: [Bool].self) { geometry in
                let top = geometry.contentOffset.y + geometry.contentInsets.top
                let bottom = geometry.contentSize.height - geometry.visibleRect.maxY
                return [top > 1, bottom > 2]
            } action: { _, edges in
                withAnimation(.easeOut(duration: 0.18)) {
                    moreAbove = edges[0]
                    moreBelow = edges[1]
                }
            }
            // Fade an edge only where there's more text past it.
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: overflowing && moreAbove ? Self.fade : 0)
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: overflowing && moreBelow ? Self.fade : 0)
                }
            }
            .onChange(of: textHeight) {
                // Once it's taller than the card, follow the newest line.
                guard overflowing, !hovered else { return }
                withAnimation(IslandMotion.grow) { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }

    private static let heading = try! Regex(#"^#{1,6}\s+"#)
    private static let bullet = try! Regex(#"^(\s*)[-*]\s+"#)

    /// Inline markdown (bold, italics, code, links); block syntax made plain.
    private static func render(_ markdown: String) -> AttributedString {
        let plain = markdown.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            var line = String(line)
            if let match = line.firstMatch(of: heading) { line.removeSubrange(match.range) }
            if let match = line.firstMatch(of: bullet), let indent = match.output[1].substring {
                line.replaceSubrange(match.range, with: indent + "• ")
            }
            return line
        }.joined(separator: "\n")
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: plain, options: options)) ?? AttributedString(plain)
    }
}

// MARK: - Transcript

/// One line of words, newest on the right. Each new word fades in on its
/// own; older words slide left and fade out under the leading edge.
/// Typed text with a blinking caret; a long line keeps its end in view.
private struct TypedRow: View {
    let text: String
    let caret: Color
    let font: NSFont
    let maxWidth: CGFloat

    var body: some View {
        let natural = (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        HStack(spacing: 1) {
            Text(text)
                .font(Font(font))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.head)
            RoundedRectangle(cornerRadius: 0.75)
                .fill(caret)
                .frame(width: 1.5, height: font.pointSize + 2)
                .phaseAnimator([1.0, 0.15]) { view, opacity in
                    view.opacity(opacity)
                } animation: { _ in .easeInOut(duration: 0.5) }
        }
        .frame(width: min(natural + 3, maxWidth), alignment: .trailing)
    }
}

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
