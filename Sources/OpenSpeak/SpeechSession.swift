import AVFoundation
import Speech
import os

let speechLog = Logger(subsystem: "com.samiareski.openspeak", category: "speech")

/// One fn-hold's worth of speech recognition, using Apple's recognizer
/// (on-device when the language's model is installed).
///
/// Legacy fallback. Callbacks arrive on the main queue (the recognizer's default queue).
@MainActor
final class SpeechSession: TranscriptionSession {
    nonisolated(unsafe) private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private(set) var text = ""
    private var isDone = false
    private var finishHandler: ((String) -> Void)?

    var onPartial: ((String) -> Void)?

    init(recognizer: SFSpeechRecognizer) {
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            MainActor.assumeIsolated {
            guard let self else { return }
            if let result {
                speechLog.debug("result final=\(result.isFinal, privacy: .public) text=\(result.bestTranscription.formattedString, privacy: .public)")
                self.text = result.bestTranscription.formattedString
                self.onPartial?(self.text)
                if result.isFinal { self.markDone() }
            }
            if let error {
                speechLog.debug("error \(error.localizedDescription, privacy: .public)")
                self.markDone()
            }
            }
        }
    }

    /// Safe to call from the audio thread.
    nonisolated func append(_ buffer: AVAudioPCMBuffer) {
        request.append(buffer)
    }

    /// Stops listening and delivers the final transcript once the recognizer
    /// settles, or after `timeout` with the best text so far.
    func finish(completion: @escaping (String) -> Void) {
        let timeout: TimeInterval = 2.0
        finishHandler = completion
        request.endAudio()
        if isDone {
            deliver()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.markDone()
            }
        }
    }

    func cancel() {
        finishHandler = nil
        onPartial = nil
        task?.cancel()
        task = nil
    }

    private func markDone() {
        isDone = true
        deliver()
    }

    private func deliver() {
        guard let handler = finishHandler else { return }
        finishHandler = nil
        task = nil
        handler(text)
    }
}
