import AudioToolbox
import CoreAudio
import QuartzCore
import os

private let volumeLog = Logger(subsystem: "com.samiareski.openspeak", category: "volume")

/// Opening a Bluetooth headset's mic switches it into call mode, which has
/// its own volume, often much louder than what you were listening at. While
/// the mic is starting up, this snaps the call-mode volume back to the
/// listening volume you had just before. When the mic closes the headphones
/// return to normal mode and macOS restores that volume on its own.
final class CallVolumeGuard: @unchecked Sendable {
    private let queue = DispatchQueue(label: "openspeak.volume")
    private var device: AudioDeviceID = 0
    private var target: Float32 = 0
    private var deadline: Double = 0
    private var listener: AudioObjectPropertyListenerBlock?
    private var poll: DispatchSourceTimer?

    /// How long after the mic opens to keep correcting the volume. The switch
    /// to call mode can lag the mic start by up to a second or so; after this
    /// window, volume changes are the user's own.
    private let window: Double = 2.5

    /// Call just before the mic starts.
    func begin() {
        queue.async { [self] in
            stopListening()
            guard let output = Self.defaultOutput(), Self.isBluetooth(output),
                  let volume = Self.volume(of: output) else { return }
            device = output
            target = volume
            deadline = CACurrentMediaTime() + window
            var address = Self.volumeAddress
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.enforce() }
            if AudioObjectAddPropertyListenerBlock(output, &address, queue, block) == noErr {
                listener = block
            }
            // macOS doesn't reliably announce the call-mode volume, so also
            // check every 10 ms until the window closes.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                if CACurrentMediaTime() >= self.deadline { self.poll?.cancel(); self.poll = nil; return }
                self.enforce()
            }
            timer.resume()
            poll = timer
        }
    }

    /// Call when audio starts flowing; catches a jump that happened before
    /// the listener saw it.
    func micStarted() {
        queue.async { [self] in enforce() }
    }

    /// Call when the mic stops.
    func end() {
        queue.async { [self] in stopListening() }
    }

    private func enforce() {
        guard device != 0, CACurrentMediaTime() < deadline,
              let current = Self.volume(of: device), abs(current - target) > 0.01 else { return }
        var value = target
        var address = Self.volumeAddress
        let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
        volumeLog.notice("call-mode volume \(current, privacy: .public) -> \(self.target, privacy: .public) (status \(status, privacy: .public))")
    }

    private func stopListening() {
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
