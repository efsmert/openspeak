import AppKit

/// Hold fn → mic starts → speak → release fn → text is pasted where you were typing.
@MainActor
final class DictationController {
    enum State { case idle, starting, listening, finishing }

    private(set) var state = State.idle
    private let hud: HUDController
    private let permissions: Permissions
    private let audio = AudioCapture()
    private let callVolume = CallVolumeGuard()
    private let claudeComposer = ClaudeComposer()
    private var session: TranscriptionSession?
    private var sessionID = 0
    private var pressedAt = Date.distantPast

    let engine = TranscriptionEngine()

    /// Releases shorter than this with nothing transcribed count as a stray tap.
    private let minimumHold: TimeInterval = 0.3
    /// Keep recording briefly after release so the last word isn't clipped.
    private let releaseTail: TimeInterval = 0.15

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
        hud.show(.starting)

        session.onPartial = { [weak self] text in
            guard let self, self.sessionID == id else { return }
            self.hud.model.transcript = text
        }
        self.session = session

        callVolume.begin()
        claudeComposer.prepare()
        audio.start(
            onBuffer: { buffer in session.append(buffer) },
            onFirstBuffer: {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.sessionID == id, self.state == .starting else { return }
                    self.state = .listening
                    self.hud.show(.listening)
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
            cancel()
            return
        }

        state = .finishing
        hud.show(.finishing)

        DispatchQueue.main.asyncAfter(deadline: .now() + releaseTail) { [weak self] in
            guard let self, self.sessionID == id else { return }
            self.audio.stop()
            self.callVolume.end()
            session.finish { [weak self] text in
                guard let self, self.sessionID == id else { return }
                self.session = nil
                self.state = .idle
                self.hud.hide()
                let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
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

    /// fn was used as part of a shortcut, or something went wrong.
    func cancel() {
        guard state != .idle else { return }
        sessionID += 1
        audio.stop()
        callVolume.end()
        session?.cancel()
        session = nil
        state = .idle
        hud.hide()
    }
}
