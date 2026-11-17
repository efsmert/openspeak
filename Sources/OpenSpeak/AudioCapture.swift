import AVFoundation
import QuartzCore
import os

/// Microphone capture. The engine only runs while fn is held (plus a moment
/// after a tap, see `stop(linger:)`), so the macOS mic indicator is never on
/// otherwise. All engine work happens on a private serial queue so starting
/// the mic never stalls the UI.
final class AudioCapture {
    enum CaptureError: LocalizedError {
        case noInputDevice
        var errorDescription: String? { "No microphone found" }
    }

    private let queue = DispatchQueue(label: "openspeak.audio", qos: .userInteractive)
    private var engine: AVAudioEngine?
    /// Where buffers go; nil while the engine lingers after a stop.
    private let sink = SinkBox()
    private var onError: ((Error) -> Void)?
    private var lingerID = 0
    private var restarts = 0
    private var configObserver: NSObjectProtocol?

    init() {
        // A Bluetooth headset switching to its call profile (AirPods, …), or
        // the input device changing, stops the engine. Rebuild it if we're
        // still recording.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil
        ) { [weak self] note in
            guard let self else { return }
            self.queue.async {
                guard let engine = self.engine, note.object as? AVAudioEngine === engine else { return }
                guard self.sink.current != nil else { self.teardown(); return }
                guard self.restarts < 3 else { return }
                self.restarts += 1
                audioLog.notice("audio configuration changed; restarting the mic")
                self.build()
            }
        }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
    }

    /// - onFirstBuffer: called once, when real audio is flowing (mic is live).
    /// - onBuffer / onLevels: called on the audio thread.
    func start(
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
        onFirstBuffer: @escaping () -> Void,
        onLevels: @escaping (_ levels: [Float], _ start: Double, _ slice: Double) -> Void,
        onError: @escaping (Error) -> Void
    ) {
        queue.async {
            self.lingerID += 1
            self.restarts = 0
            self.onError = onError
            self.sink.current = Sink(onBuffer: onBuffer, onFirstBuffer: onFirstBuffer, onLevels: onLevels)
            // Still running from a tap a moment ago: just take its audio.
            // Restarting instead would interrupt a Bluetooth headset that is
            // still switching to its microphone, and it stalls.
            if let engine = self.engine, engine.isRunning { return }
            self.build()
        }
    }

    /// Stops delivering audio. With `linger`, the mic keeps running that long
    /// in case another `start` follows right away (a double press).
    func stop(linger: TimeInterval = 0) {
        queue.async {
            self.sink.current = nil
            self.lingerID += 1
            let id = self.lingerID
            guard linger > 0 else { self.teardown(); return }
            self.queue.asyncAfter(deadline: .now() + linger) {
                guard self.lingerID == id else { return }
                self.teardown()
            }
        }
    }

    /// (Re)creates the engine and taps it into the current sink.
    private func build() {
        teardown()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            onError?(CaptureError.noInputDevice)
            return
        }
        let sink = self.sink
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, when in
            guard let current = sink.current else { return }
            if current.firstBuffer.fire() { current.onFirstBuffer() }
            current.onBuffer(buffer)
            let rate = buffer.format.sampleRate
            let start = when.isHostTimeValid
                ? AVAudioTime.seconds(forHostTime: when.hostTime)
                : CACurrentMediaTime() - Double(buffer.frameLength) / rate
            current.onLevels(AudioCapture.levels(of: buffer), start, Double(AudioCapture.sliceFrames(rate)) / rate)
        }
        do {
            engine.prepare()
            try engine.start()
            self.engine = engine
        } catch {
            input.removeTap(onBus: 0)
            onError?(error)
        }
    }

    private func teardown() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }

    static func sliceFrames(_ sampleRate: Double) -> Int { max(64, Int(sampleRate / 100)) }

    /// Loudness of 10 ms slices of the buffer, normalised to 0...1.
    static func levels(of buffer: AVAudioPCMBuffer) -> [Float] {
        guard let channels = buffer.floatChannelData else { return [] }
        let samples = channels[0]
        let count = Int(buffer.frameLength)
        let slice = sliceFrames(buffer.format.sampleRate)
        var out: [Float] = []
        var start = 0
        while start < count {
            let end = min(start + slice, count)
            var sum: Float = 0
            for i in start..<end { sum += samples[i] * samples[i] }
            let rms = (sum / Float(end - start)).squareRoot()
            let db = 20 * log10(max(rms, 1e-7))
            out.append(min(max((db + 50) / 40, 0), 1))
            start = end
        }
        return out
    }
}

private let audioLog = Logger(subsystem: "com.samiareski.openspeak", category: "audio")

/// One recording's callbacks.
private struct Sink {
    let onBuffer: (AVAudioPCMBuffer) -> Void
    let onFirstBuffer: () -> Void
    let onLevels: ([Float], Double, Double) -> Void
    let firstBuffer = OnceFlag()
}

/// The current sink, swapped from the audio queue and read on the audio thread.
private final class SinkBox: @unchecked Sendable {
    private var value: Sink?
    private let lock = NSLock()
    var current: Sink? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

private final class OnceFlag: @unchecked Sendable {
    private var fired = false
    private let lock = NSLock()
    /// Returns true the first time it is called.
    func fire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}
