import AppKit

/// Hold fn → mic starts → speak → release fn → text is pasted where you were typing.
/// Tap fn, then hold it → what you say goes to Claude Code instead, and the
/// answer streams into the island.
@MainActor
final class DictationController {
    enum State { case idle, starting, listening, finishing }
    enum Mode { case dictate, claude }

    private(set) var state = State.idle
    private let hud: HUDController
    private let permissions: Permissions
    private let audio = AudioCapture()
    private let callVolume = CallVolumeGuard()
    private let claudeComposer = ClaudeComposer()
    private var session: TranscriptionSession?
    private var sessionID = 0
    private var pressedAt = Date.distantPast
    private var mode = Mode.dictate
    /// When the last stray tap ended; a press right after it asks Claude.
    private var lastTap = Date.distantPast
    /// This press started over an open reply card, which stays up until
    /// the press is held long enough to be a dictation.
    private var coveringReply = false
    /// This press is a follow-up spoken over the open reply card.
    private var followUp = false

    let engine = TranscriptionEngine()
    let agent = ClaudeAgent()

    /// Releases shorter than this with nothing transcribed count as a stray tap.
    private let minimumHold: TimeInterval = 0.3
    /// Keep recording briefly after release so the last word isn't clipped.
    private let releaseTail: TimeInterval = 0.15
    /// A press this soon after a tap is a double press.
    private let doubleTapWindow: TimeInterval = 0.4

    init(hud: HUDController, permissions: Permissions) {
        self.hud = hud
        self.permissions = permissions
    }

    func fnDown() {
        guard state == .idle else { return }

        if let missing = permissions.missing.first(where: { $0 != .accessibility }) {
            hud.flash("\(missing.title) access needed")
            permissions.request(missing)
            return
        }
        guard let session = engine.makeSession() else {
            hud.flash("Speech recognition unavailable")
            return
        }

        speechLog.notice("session: \(String(describing: type(of: session)), privacy: .public)")
        sessionID += 1
        let id = sessionID
        state = .starting
        pressedAt = Date()
        mode = pressedAt.timeIntervalSince(lastTap) < doubleTapWindow ? .claude : .dictate
        lastTap = .distantPast
        // With a Claude reply open, a tap closes it and a double press asks
        // a follow-up inside the card, which stays readable. A plain hold
        // dictates as usual, but only swaps the card for the pill once it's
        // clearly a hold, so a tap never flashes the pill.
        coveringReply = hud.replyOpen
        followUp = coveringReply && mode == .claude
        if followUp {
            coveringReply = false
            hud.beginFollowUp()
        } else if mode == .claude, !coveringReply, hud.reopenLastReply(ClaudeAgent.ReplyRecall.effective) {
            // Settings: bring back the last reply card and listen over it.
            followUp = true
        } else if coveringReply {
            DispatchQueue.main.asyncAfter(deadline: .now() + minimumHold) { [weak self] in
                guard let self, self.sessionID == id, self.coveringReply,
                      self.state == .starting || self.state == .listening else { return }
                self.coveringReply = false
                self.hud.show(self.state == .listening ? .listening : .starting)
                self.hud.setClaude(self.mode == .claude)
            }
        } else {
            hud.show(.starting)
            hud.setClaude(mode == .claude)
        }

        session.onPartial = { [weak self] text in
            guard let self, self.sessionID == id else { return }
            self.hud.model.transcript = text
        }
        self.session = session

        callVolume.begin()
        if mode == .dictate { claudeComposer.prepare() }
        audio.start(
            onBuffer: { buffer in session.append(buffer) },
            onFirstBuffer: {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.sessionID == id, self.state == .starting else { return }
                    self.state = .listening
                    if self.followUp {
                        self.hud.followUpLive(true)
                    } else if !self.coveringReply {
                        self.hud.show(.listening)
                    }
                    self.callVolume.micStarted()
                }
            },
            onLevels: { [meter = hud.model.meter] levels, start, slice in
                meter.push(levels, start: start, slice: slice) // audio thread; drawn per frame
            },
            onError: { error in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.sessionID == id else { return }
                    self.cancel()
                    self.hud.flash(error.localizedDescription)
                }
            }
        )
    }

    func fnUp() {
        guard state == .starting || state == .listening, let session else { return }
        let id = sessionID

        if Date().timeIntervalSince(pressedAt) < minimumHold, session.text.isEmpty {
            lastTap = Date()
            if followUp {
                // Tap-tap over a card: close it.
                followUp = false
                cancel(micLinger: doubleTapWindow + 0.1)
            } else if coveringReply {
                // Closing a reply card, unless a second press follows to
                // ask a follow-up; it stays up that long.
                coveringReply = false
                cancel(hideAfter: doubleTapWindow, micLinger: doubleTapWindow + 0.1)
            } else {
                // Maybe the first half of a double press: linger briefly so
                // the island doesn't blink out and back.
                cancel(hideAfter: doubleTapWindow, micLinger: doubleTapWindow + 0.1)
            }
            return
        }

        coveringReply = false
        state = .finishing
        if followUp {
            hud.followUpLive(false)
        } else {
            hud.show(.finishing)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + releaseTail) { [weak self] in
            guard let self, self.sessionID == id else { return }
            self.audio.stop()
            self.callVolume.end()
            session.finish { [weak self] text in
                guard let self, self.sessionID == id else { return }
                self.session = nil
                self.state = .idle
                let wasFollowUp = self.followUp
                self.followUp = false
                let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if self.mode == .claude, !cleaned.isEmpty {
                    self.ask(cleaned)
                    return
                }
                if wasFollowUp {
                    // Nothing was heard: leave the card as it was.
                    self.hud.endFollowUp()
                    return
                }
                self.hud.hide()
                guard !cleaned.isEmpty else { return }
                // In Claude, route the text to the chat composer even if focus is elsewhere.
                if self.claudeComposer.focusComposerIfNeeded() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { TextInserter.insert(cleaned) }
                } else {
                    TextInserter.insert(cleaned)
                }
            }
        }
    }

    /// Flashes the island at its (new) position, when it isn't in use.
    func previewIsland() {
        guard state == .idle else { return }
        hud.preview()
    }

    /// Sends the prompt to Claude Code and streams the answer into the island.
    private func ask(_ prompt: String) {
        hud.showReply(prompt: prompt)
        agent.ask(prompt) { [weak self] event in
            guard let self else { return }
            switch event {
            case .text(let text): self.hud.appendReply(text)
            case .tool(let name): self.hud.replyTool(name)
            case .done(let error): self.hud.finishReply(error: error)
            }
        }
    }

    /// fn was used as part of a shortcut, or something went wrong.
    /// After a stray tap the mic keeps running briefly (`micLinger`) in case
    /// it's the first half of a double press.
    func cancel(hideAfter delay: TimeInterval = 0, micLinger: TimeInterval = 0) {
        guard state != .idle else { return }
        speechLog.notice("dictation cancelled (state \(String(describing: self.state), privacy: .public))")
        if followUp {
            // Leave the card up; just stop listening.
            followUp = false
            sessionID += 1
            audio.stop(linger: micLinger)
            callVolume.end(linger: micLinger)
            session?.cancel()
            session = nil
            state = .idle
            hud.endFollowUp()
            return
        }
        sessionID += 1
        audio.stop(linger: micLinger)
        callVolume.end(linger: micLinger)
        session?.cancel()
        session = nil
        state = .idle
        hud.hide(after: delay)
    }
}
