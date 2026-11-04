import AVFoundation
import Speech

/// One fn-hold's worth of transcription.
@MainActor
protocol TranscriptionSession: AnyObject {
    var text: String { get }
    var onPartial: ((String) -> Void)? { get set }
    /// Called on the audio thread.
    nonisolated func append(_ buffer: AVAudioPCMBuffer)
    /// End of audio: deliver the final transcript on the main actor.
    func finish(completion: @escaping (String) -> Void)
    func cancel()
}

/// Picks the speech engine and hands out sessions.
///
/// Prefers Apple's SpeechAnalyzer + SpeechTranscriber (macOS 26+, on-device).
/// Falls back to SFSpeechRecognizer while the model is downloading or if the
/// language isn't supported by SpeechTranscriber.
@MainActor
final class TranscriptionEngine {
    enum Mode: Equatable {
        case preparing
        case downloading(Double)
        case analyzer(Locale)
        case legacy
    }

    private(set) var mode: Mode = .preparing
    var onModeChange: (() -> Void)?

    private let preferredLocale: Locale
    private var analyzerFormat: AVAudioFormat?
    private var spare: AnalyzerSession?
    private lazy var legacyRecognizer: SFSpeechRecognizer? =
        SFSpeechRecognizer(locale: preferredLocale) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))

    init() {
        preferredLocale = UserDefaults.standard.string(forKey: "localeIdentifier").map(Locale.init(identifier:)) ?? Locale.current
        Task { await prepare() }
    }

    var statusDescription: String {
        switch mode {
        case .preparing:
            return "Loading speech model…"
        case .downloading(let fraction):
            return "Downloading speech model… \(Int(fraction * 100))%"
        case .analyzer(let locale):
            return "\(Self.languageName(locale)) · SpeechAnalyzer, on-device"
        case .legacy:
            guard let recognizer = legacyRecognizer else { return "Speech recognition unavailable" }
            let where_ = recognizer.supportsOnDeviceRecognition ? "on-device" : "Apple servers"
            return "\(Self.languageName(recognizer.locale)) · legacy recognizer, \(where_)"
        }
    }

    /// A ready-to-use session, or nil if no engine can run.
    func makeSession() -> TranscriptionSession? {
        if case .analyzer(let locale) = mode, let format = analyzerFormat {
            let session = spare ?? AnalyzerSession(locale: locale, format: format)
            spare = nil
            // Warm the next one once this one is underway.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.refillSpare() }
            return session
        }
        guard let recognizer = legacyRecognizer, recognizer.isAvailable else { return nil }
        return SpeechSession(recognizer: recognizer)
    }

    private func refillSpare() {
        guard spare == nil, case .analyzer(let locale) = mode, let format = analyzerFormat else { return }
        spare = AnalyzerSession(locale: locale, format: format)
    }

    private func setMode(_ new: Mode) {
        mode = new
        speechLog.notice("engine: \(self.statusDescription, privacy: .public)")
        onModeChange?()
    }

    private func prepare() async {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: preferredLocale)
        else {
            setMode(.legacy)
            return
        }
        let probe = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
                setMode(.downloading(0))
                let observation = request.progress.observe(\.fractionCompleted) { progress, _ in
                    let fraction = progress.fractionCompleted
                    Task { @MainActor [weak self] in self?.setMode(.downloading(fraction)) }
                }
                try await request.downloadAndInstall()
                observation.invalidate()
            }
            _ = try? await AssetInventory.reserve(locale: locale)
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probe]) else {
                setMode(.legacy)
                return
            }
            analyzerFormat = format
            setMode(.analyzer(locale))
            refillSpare()
        } catch {
            setMode(.legacy)
        }
    }

    private static func languageName(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }
}

/// SpeechAnalyzer-backed session. The analyzer is created and its model
/// prepared up front; audio captured before it's ready simply queues.
@MainActor
final class AnalyzerSession: TranscriptionSession {
    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let converter: BufferConverter
    private var startTask: Task<Void, Error>?
    private var resultsTask: Task<Void, Never>?
    private var finalized = ""
    private var volatile = ""
    private var delivered = false
    private var resultCount = 0
    private let createdAt = Date()

    var onPartial: ((String) -> Void)?
    var text: String { Self.join(finalized, volatile) }

    init(locale: Locale, format: AVAudioFormat) {
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: []
        )
        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: .init(priority: .userInitiated, modelRetention: .processLifetime)
        )
        let (stream, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
        self.transcriber = transcriber
        self.analyzer = analyzer
        self.input = input
        self.converter = BufferConverter(target: format)

        startTask = Task {
            try await analyzer.prepareToAnalyze(in: format)
            try await analyzer.start(inputSequence: stream)
        }
        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self else { return }
                    self.resultCount += 1
                    let piece = String(result.text.characters)
                    if result.isFinal {
                        self.finalized = Self.join(self.finalized, piece)
                        self.volatile = ""
                    } else {
                        self.volatile = piece
                    }
                    self.onPartial?(self.text)
                }
            } catch {
                speechLog.error("results: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    nonisolated func append(_ buffer: AVAudioPCMBuffer) {
        guard let converted = converter.convert(buffer) else { return }
        input.yield(AnalyzerInput(buffer: converted))
    }

    func finish(completion: @escaping (String) -> Void) {
        input.finish()
        let deliver: () -> Void = { [weak self] in
            guard let self, !self.delivered else { return }
            self.delivered = true
            completion(self.text)
        }
        Task {
            do { try await startTask?.value } catch {
                speechLog.error("start failed: \(String(describing: error), privacy: .public)")
            }
            do { try await analyzer.finalizeAndFinishThroughEndOfInput() } catch {
                speechLog.error("finalize failed: \(String(describing: error), privacy: .public)")
            }
            await resultsTask?.value
            speechLog.notice("analyzer finished: results=\(self.resultCount, privacy: .public) chars=\(self.text.count, privacy: .public) age=\(String(format: "%.1f", -self.createdAt.timeIntervalSinceNow), privacy: .public)s")
            deliver()
        }
        // Never leave the user waiting on a stuck model.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { deliver() }
    }

    func cancel() {
        delivered = true
        onPartial = nil
        input.finish()
        resultsTask?.cancel()
        let analyzer = analyzer
        Task { await analyzer.cancelAndFinishNow() }
    }

    private static func join(_ a: String, _ b: String) -> String {
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        if a.last!.isWhitespace || b.first!.isWhitespace { return a + b }
        return a + " " + b
    }
}

/// Converts mic buffers (often 48 kHz float, maybe stereo) to the analyzer's
/// format. Used only from the audio thread.
final class BufferConverter: @unchecked Sendable {
    private let target: AVAudioFormat
    private var converter: AVAudioConverter?

    init(target: AVAudioFormat) {
        self.target = target
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format == target { return buffer }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
            converter?.primeMethod = .none
        }
        guard let converter else { return nil }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error { speechLog.error("convert failed: \(error?.localizedDescription ?? "?", privacy: .public)") }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}
