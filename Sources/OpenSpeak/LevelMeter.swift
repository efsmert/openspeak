import Foundation
import QuartzCore

/// Timestamped microphone loudness, written by the audio thread and read by
/// the waveform every display frame. Audio arrives in bursts; drawing a
/// little behind real time (`delay`) lets the waveform scroll at a steady
/// speed instead of jumping whenever a buffer lands.
final class LevelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [Double] = []
    private var values: [Float] = []
    private var _delay: Double = 0.04

    private static let capacity = 800 // ~8 s at 10 ms slices

    /// Host time in seconds, same clock as `CACurrentMediaTime()`.
    static var now: Double { CACurrentMediaTime() }

    /// A display frame's date on the same clock.
    static func time(of date: Date) -> Double {
        CACurrentMediaTime() + date.timeIntervalSinceNow
    }

    var delay: Double {
        lock.lock(); defer { lock.unlock() }
        return _delay
    }

    /// Audio thread.
    func push(_ levels: [Float], start: Double, slice: Double) {
        guard !levels.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        for (i, level) in levels.enumerated() {
            times.append(start + Double(i) * slice)
            values.append(level)
        }
        // Stay behind by about one buffer so there's always data to draw.
        let burst = Double(levels.count) * slice
        _delay = max(_delay, min(burst + 0.015, 0.2))
        if times.count > Self.capacity {
            let drop = times.count - Self.capacity
            times.removeFirst(drop)
            values.removeFirst(drop)
        }
    }

    /// Loudest slice in [from, to); 0 when there's no audio there.
    func peak(from: Double, to: Double) -> Float {
        lock.lock(); defer { lock.unlock() }
        var best: Float = 0
        var i = times.count - 1
        while i >= 0, times[i] >= from {
            if times[i] < to { best = max(best, values[i]) }
            i -= 1
        }
        return best
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        times.removeAll(keepingCapacity: true)
        values.removeAll(keepingCapacity: true)
        _delay = 0.04
    }
}
