import AudioToolbox
import CoreAudio
import QuartzCore
import os

private let volumeLog = Logger(subsystem: "com.samiareski.openspeak", category: "volume")

/// Opening a Bluetooth headset's mic (AirPods, …) switches it into call mode,
/// which has its own volume and plays louder than normal listening at the
/// same setting. This keeps what you're listening to from jumping up: once
/// the headset has switched, it sets the call-mode volume to a fraction of
/// the listening volume you had just before (`callScale`, set in Settings).
/// macOS remembers that call volume, so later switches start there.
///
/// The switch shows up as the volume briefly reading 0 (the headset going
/// quiet while it changes profile). Only after seeing that does the guard
/// set the lower call volume, and it stops before the mic closes, so the
/// normal listening volume is never touched. When the mic closes the
/// headphones return to normal mode and macOS restores that volume itself.
final class CallVolumeGuard: @unchecked Sendable {
    static let scaleKey = "callVolumeScale"
    static let defaultScale = 0.7

    /// Call-mode volume as a fraction of the listening volume.
    static var callScale: Float32 {
        let stored = UserDefaults.standard.object(forKey: scaleKey) as? Double ?? defaultScale
        return Float32(min(max(stored, 0.2), 1))
    }

    private let queue = DispatchQueue(label: "openspeak.volume")
    private var device: AudioDeviceID = 0
    /// The volume you were listening at before the mic opened.
    private var listening: Float32 = 0
    /// Whether the headset has switched to call mode in this session.
    private var switched = false
    private var sawSilence = false
    /// False right after a session, when a dip may be the headset leaving call mode.
    private var canLower = true
    /// After this, volume changes are the user's own.
    private var deadline: Double = 0
    /// The mic stopped this recently, so the headset may still be in call
    /// mode (or on its way out): don't take its volume as the listening one,
    /// and don't treat its next dip as a switch into call mode.
    private var lastEnd: Double = -.infinity
    private var lastListening: Float32 = 0
    private var listener: AudioObjectPropertyListenerBlock?
    private var poll: DispatchSourceTimer?
    private var endID = 0

    /// How long after the mic opens the headset may take to switch.
    private let switchWindow: Double = 3
    /// How long to hold the call volume once it has switched.
    private let holdAfterSwitch: Double = 2
    private let settle: Double = 1

    /// Call just before the mic starts.
    func begin() {
        queue.async { [self] in
            endID += 1
            let now = CACurrentMediaTime()
            if device != 0 {
                // Still open from a tap a moment ago (a double press): carry on.
                deadline = max(deadline, now + switchWindow)
                return
            }
            guard let output = Self.defaultOutput(), Self.isBluetooth(output),
                  let volume = Self.volume(of: output) else { return }
            let recent = now - lastEnd < settle
            device = output
            listening = recent ? lastListening : volume
            // Right after a session the headset may still be switching back;
            // holding the listening volume is safe, lowering isn't.
            switched = false
            sawSilence = false
            canLower = !recent
            deadline = now + switchWindow
            startWatching(output)
        }
    }

    /// Call when audio starts flowing; catches a jump that happened before
    /// the listener saw it.
    func micStarted() {
        queue.async { [self] in check() }
    }

    /// Call when the mic stops; with `linger`, when it will stop.
    func end(linger: TimeInterval = 0) {
        queue.async { [self] in
            endID += 1
            let id = endID
            guard linger > 0 else { finish(); return }
            queue.asyncAfter(deadline: .now() + linger) { [self] in
                guard endID == id else { return }
                finish()
            }
        }
    }

    private func finish() {
        guard device != 0 else { return }
        lastEnd = CACurrentMediaTime()
        lastListening = listening
        stopWatching()
    }

    private func startWatching(_ output: AudioDeviceID) {
        var address = Self.volumeAddress
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.check() }
        if AudioObjectAddPropertyListenerBlock(output, &address, queue, block) == noErr {
            listener = block
        }
        // macOS doesn't reliably announce volume changes during the switch,
        // so also check every 5 ms.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.check() }
        timer.resume()
        poll = timer
    }

    private func check() {
        guard device != 0 else { return }
        let now = CACurrentMediaTime()
        guard now < deadline else { poll?.cancel(); poll = nil; return }
        guard let current = Self.volume(of: device) else { sawSilence = true; return }
        if current < 0.001 { sawSilence = true; return }
        if sawSilence, !switched, canLower {
            // Back from the dip: the headset is in call mode now.
            switched = true
            deadline = now + holdAfterSwitch
        }
        let target = switched ? listening * Self.callScale : listening
        guard abs(current - target) > 0.005 else { return }
        set(target)
        volumeLog.notice("\(self.switched ? "call-mode" : "listening", privacy: .public) volume \(current, privacy: .public) -> \(target, privacy: .public)")
    }

    private func set(_ volume: Float32) {
        var value = volume
        var address = Self.volumeAddress
        AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
    }

    private func stopWatching() {
        poll?.cancel()
        poll = nil
        if let listener, device != 0 {
            var address = Self.volumeAddress
            AudioObjectRemovePropertyListenerBlock(device, &address, queue, listener)
        }
        listener = nil
        device = 0
    }

    // MARK: - Core Audio

    private static var volumeAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )

    private static func defaultOutput() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return status == noErr && id != 0 ? id : nil
    }

    private static func isBluetooth(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport)
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func volume(of device: AudioDeviceID) -> Float32? {
        var address = volumeAddress
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
    }
}
