import AVFoundation
import QuartzCore

/// Microphone capture. The engine only runs while fn is held, so the macOS
/// mic indicator is never on otherwise. All engine work happens on a private
/// serial queue so starting the mic never stalls the UI.
final class AudioCapture {
    enum CaptureError: LocalizedError {
        case noInputDevice
        var errorDescription: String? { "No microphone found" }
    }

    private let queue = DispatchQueue(label: "openspeak.audio", qos: .userInteractive)
    private var engine: AVAudioEngine?

    /// - onFirstBuffer: called once, when real audio is flowing (mic is live).
    /// - onBuffer / onLevels: called on the audio thread.
    func start(
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
        onFirstBuffer: @escaping () -> Void,
        onLevels: @escaping (_ levels: [Float], _ start: Double, _ slice: Double) -> Void,
        onError: @escaping (Error) -> Void
    ) {
        queue.async {
            self.teardown()
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                onError(CaptureError.noInputDevice)
                return
            }
            let firstBuffer = OnceFlag()
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, when in
                if firstBuffer.fire() { onFirstBuffer() }
                onBuffer(buffer)
                let rate = buffer.format.sampleRate
                let start = when.isHostTimeValid
                    ? AVAudioTime.seconds(forHostTime: when.hostTime)
                    : CACurrentMediaTime() - Double(buffer.frameLength) / rate
                onLevels(AudioCapture.levels(of: buffer), start, Double(AudioCapture.sliceFrames(rate)) / rate)
            }
            do {
                engine.prepare()
                try engine.start()
                self.engine = engine
            } catch {
                input.removeTap(onBus: 0)
                onError(error)
            }
        }
    }

    func stop() {
        queue.async { self.teardown() }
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
