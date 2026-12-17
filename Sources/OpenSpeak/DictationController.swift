import AppKit

/// Hold fn → mic starts → speak → release fn → text is pasted where you were typing.
///
/// Tap fn, then hold it → what you say goes to the selected provider (Claude
/// Code or Muse) instead, and the answer streams into the island.
/// Double-click fn (two quick taps) → the prompt stays open, listening: talk,
/// or start typing (which turns the mic off), then Return or fn to send.
/// A third quick tap switches provider.
@MainActor
final class DictationController {
    enum State { case idle, starting, listening, finishing }
    enum Mode { case dictate, prompt }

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
    /// Quick taps in a row: the second press of a run asks the provider, a
    /// third switches provider.
    private var taps = 0
    /// When the last quick tap ended.
    private var lastTap = Date.distantPast
    /// This press started over an open reply card, which stays up until
    /// the press is held long enough to be a dictation.
    private var coveringReply = false
    /// This press is a follow-up spoken over the open reply card.
    private var followUp = false
    /// The prompt is open after a double click: listening hands-free, or
    /// taking typed text, until Return, fn or Escape.
    private var open = false
    /// What's been typed into the open prompt; nil while it's listening.
    private var typed: String?
    private var openTimeout: DispatchWorkItem?
    /// This fn press was handled when it went down; ignore its release.
    private var ignoreRelease = false

    let engine = TranscriptionEngine()
    let agents: [Provider: Agent] = [.claude: Agent(.claude), .muse: Agent(.muse)]
    /// Turns routing of keystrokes to the open prompt on and off.
    var onCaptureKeys: ((Bool) -> Void)?

    /// Releases shorter than this with nothing transcribed count as a stray tap.
    private let minimumHold: TimeInterval = 0.3
    /// Keep recording briefly after release so the last word isn't clipped.
    private let releaseTail: TimeInterval = 0.15
    /// A press this soon after a tap continues a double or triple press.
    private let doubleTapWindow: TimeInterval = 0.4
    /// An open prompt closes after this long with nothing said or typed…
    private let openIdleTimeout: TimeInterval = 12
    /// …or this long after the last key.
    private let typingTimeout: TimeInterval = 90

    private var provider: Provider { Provider.current }

    init(hud: HUDController, permissions: Permissions) {
        self.hud = hud
        self.permissions = permissions
    }

    func fnDown() {
        let now = Date()
        taps = now.timeIntervalSince(lastTap) < doubleTapWindow ? taps + 1 : 1
        lastTap = .distantPast

        if open {
            ignoreRelease = true
            if taps == 3 {
                // The third click of a triple: switch provider, stay open.
                switchProvider()
            } else {
                // fn again: done, send it.
                submitOpen()
            }
            return
        }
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
        pressedAt = now
        mode = taps >= 2 ? .prompt : .dictate
        if taps >= 3 { switchProviderQuietly() }
        // With a reply open, a tap closes it and a double press asks a
        // follow-up inside the card, which stays readable. A plain hold
        // dictates as usual, but only swaps the card for the pill once it's
        // clearly a hold, so a tap never flashes the pill.
        coveringReply = hud.replyOpen
        followUp = coveringReply && mode == .prompt && hud.replyProvider == provider
        if coveringReply && mode == .prompt && !followUp {
            // A card from the other provider: this prompt gets the pill.
            coveringReply = false
            hud.leaveCard(.starting)
            hud.setAccent(provider)
        } else if followUp {
            coveringReply = false
            hud.beginFollowUp()
        } else if mode == .prompt, !coveringReply, hud.reopenLastReply(ReplyRecall.effective, provider: provider) {
            // Settings: bring back the last reply card and listen over it.
            followUp = true
        } else if coveringReply {
            DispatchQueue.main.asyncAfter(deadline: .now() + minimumHold) { [weak self] in
                guard let self, self.sessionID == id, self.coveringReply,
                      self.state == .starting || self.state == .listening else { return }
                self.coveringReply = false
                self.hud.show(self.state == .listening ? .listening : .starting)
                self.hud.setAccent(self.mode == .prompt ? self.provider : nil)
            }
        } else {
            hud.show(.starting)
            hud.setAccent(mode == .prompt ? provider : nil)
        }

        session.onPartial = { [weak self] text in
            guard let self, self.sessionID == id else { return }
            self.hud.model.transcript = text
            if self.open { self.armOpenTimeout() }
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
        if ignoreRelease {
            ignoreRelease = false
            return
        }
        guard !open, state == .starting || state == .listening, let session else { return }

        if Date().timeIntervalSince(pressedAt) < minimumHold, session.text.isEmpty {
            lastTap = Date()
            if mode == .prompt {
                // A double click: keep the prompt open.
                openPrompt()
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
        finishSpeaking()
    }

    /// Stops listening and sends (or, dictating, types) what was heard.
    private func finishSpeaking() {
        guard let session else { return }
        let id = sessionID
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
                if self.mode == .prompt, !cleaned.isEmpty {
                    self.ask(cleaned)
                    return
                }
                if wasFollowUp {
                    // Nothing was heard: leave the card as it was.
                    self.hud.endFollowUp()
                    return
                }
                self.hud.hide()
                guard self.mode == .dictate, !cleaned.isEmpty else { return }
                // In Claude, route the text to the chat composer even if focus is elsewhere.
                if self.claudeComposer.focusComposerIfNeeded() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { TextInserter.insert(cleaned) }
                } else {
                    TextInserter.insert(cleaned)
                }
            }
        }
    }

    // MARK: - The open prompt (after a double click)

    private func openPrompt() {
        open = true
        typed = nil
        onCaptureKeys?(true)
        hud.setPlaceholder("Ask \(provider.name)")
        armOpenTimeout()
    }

    /// A key pressed while the prompt is open. Returns whether it was used.
    func promptKey(_ key: PromptKey) -> Bool {
        guard open else { return false }
        switch key {
        case .submit:
            submitOpen()
        case .cancel:
            closeOpen()
        case .ignored:
            break
        case .text(let text):
            startTyping()
            typed! += text
            hud.setTyped(typed)
        case .deleteBackward, .deleteWord, .deleteAll:
            startTyping()
            guard var text = typed, !text.isEmpty else { break }
            switch key {
            case .deleteBackward:
                text.removeLast()
            case .deleteWord:
                while text.last?.isWhitespace == true { text.removeLast() }
                while let last = text.last, !last.isWhitespace { text.removeLast() }
            default:
                text = ""
            }
            typed = text
            hud.setTyped(text)
        }
        if open { armOpenTimeout() }
        return true
    }

    /// The first key: stop listening, so the transcript can't run into the
    /// typed text. Words already heard stay, to be edited or kept.
    private func startTyping() {
        guard typed == nil else { return }
        let heard = hud.model.transcript
        typed = heard.isEmpty ? "" : heard + " "
        stopListening()
        hud.setTyped(typed)
    }

    /// Return or fn in the open prompt: send what was typed or said.
    private func submitOpen() {
        guard open else { return }
        let text = typed
        endOpen()
        if let text {
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let wasFollowUp = followUp
            followUp = false
            if !cleaned.isEmpty {
                ask(cleaned)
            } else if wasFollowUp {
                hud.endFollowUp()
            } else {
                hud.hide()
            }
        } else if session != nil {
            finishSpeaking()
        } else {
            closeOpen()
        }
    }

    /// Escape, or nothing happened for a while: close without sending.
    private func closeOpen() {
        let wasOpen = open
        endOpen()
        stopListening()
        guard wasOpen else { return }
        if followUp {
            followUp = false
            hud.endFollowUp()
        } else {
            hud.hide()
        }
    }

    private func endOpen() {
        open = false
        typed = nil
        openTimeout?.cancel()
        openTimeout = nil
        onCaptureKeys?(false)
        hud.setPlaceholder(nil)
    }

    private func armOpenTimeout() {
        openTimeout?.cancel()
        let idle = typed == nil && hud.model.transcript.isEmpty
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.open else { return }
            self.closeOpen()
        }
        openTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (idle ? openIdleTimeout : typingTimeout), execute: work)
    }

    private func stopListening() {
        guard session != nil || state != .idle else { return }
        sessionID += 1
        audio.stop()
        callVolume.end()
        session?.cancel()
        session = nil
        state = .idle
    }

    // MARK: - Providers

    /// Triple click with the prompt open: switch to the other provider.
    private func switchProvider() {
        switchProviderQuietly()
        if hud.replyOpen, hud.replyProvider != provider {
            // That card was the other provider's thread; leave it.
            followUp = false
            hud.leaveCard(typed != nil ? .typing : state == .listening ? .listening : .starting)
        }
        hud.setAccent(provider)
        if open { hud.setPlaceholder("Ask \(provider.name)") }
        if let typed { hud.setTyped(typed) }
    }

    private func switchProviderQuietly() {
        Provider.current = provider.other
        speechLog.notice("provider: \(self.provider.rawValue, privacy: .public)")
    }

    /// Flashes the island at its (new) position, when it isn't in use.
    func previewIsland() {
        guard state == .idle, !open else { return }
        hud.preview()
    }

    /// Sends the prompt to the selected provider and streams the answer into the island.
    private func ask(_ prompt: String) {
        let provider = provider
        guard let agent = agents[provider] else { return }
        // The reply keeps going if its card is hidden (fn tap, click, or the
        // other provider's card), and comes back when it's done.
        hud.showReply(prompt: prompt, provider: provider)
        agent.ask(prompt) { [weak self] event in
            guard let self else { return }
            switch event {
            case .text(let text): self.hud.appendReply(text, provider: provider)
            case .tool(let name): self.hud.replyTool(name, provider: provider)
            case .done(let error): self.hud.finishReply(error: error, provider: provider)
            }
        }
    }

    /// fn was used as part of a shortcut, or something went wrong.
    /// After a stray tap the mic keeps running briefly (`micLinger`) in case
    /// it's the first half of a double press.
    func cancel(hideAfter delay: TimeInterval = 0, micLinger: TimeInterval = 0) {
        if open {
            closeOpen()
            return
        }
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
