import AppKit
import Carbon.HIToolbox
import os

private let typerLog = Logger(subsystem: "com.samiareski.openspeak", category: "insert")

/// Types text as real key presses, for targets that only take keystrokes
/// (iPhone Mirroring forwards them to the phone as a hardware keyboard).
/// Each character is mapped to a key on the current keyboard layout, and
/// Shift/Option are pressed as keys of their own, since the phone tracks
/// modifiers from their own events.
enum KeyTyper {
    private static let queue = DispatchQueue(label: "openspeak.typer", qos: .userInteractive)

    /// Pause after each event. The phone drops keys that arrive too fast.
    private static let gap: useconds_t = 6_000

    static func type(_ text: String) {
        let text = plain(text)
        guard let map = layoutMap() else {
            typerLog.error("no keyboard layout; can't type")
            return
        }
        queue.async {
            let source = CGEventSource(stateID: .hidSystemState)
            var skipped = 0
            for character in text {
                if character == "\n" { tap(CGKeyCode(kVK_Return), [], source); continue }
                guard let stroke = map[character] else { skipped += 1; continue }
                tap(stroke.key, stroke.modifiers, source)
            }
            if skipped > 0 { typerLog.notice("skipped \(skipped, privacy: .public) characters with no key") }
        }
    }

    private struct Stroke {
        let key: CGKeyCode
        let modifiers: [(CGKeyCode, CGEventFlags)]
    }

    private static func tap(_ key: CGKeyCode, _ modifiers: [(CGKeyCode, CGEventFlags)], _ source: CGEventSource?) {
        var flags: CGEventFlags = []
        for (modifier, flag) in modifiers {
            flags.insert(flag)
            post(modifier, down: true, flags: flags, source)
        }
        post(key, down: true, flags: flags, source)
        post(key, down: false, flags: flags, source)
        for (modifier, flag) in modifiers.reversed() {
            flags.remove(flag)
            post(modifier, down: false, flags: flags, source)
        }
    }

    private static func post(_ key: CGKeyCode, down: Bool, flags: CGEventFlags, _ source: CGEventSource?) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { return }
        event.flags = flags
        event.post(tap: .cghidEventTap)
        usleep(gap)
    }

    /// Typographic punctuation the recognizer may produce, as plain keys.
    private static func plain(_ text: String) -> String {
        var out = text
        for (fancy, simple) in ["’": "'", "‘": "'", "“": "\"", "”": "\"", "—": " - ", "–": "-", "…": "...", "\u{00A0}": " "] {
            out = out.replacingOccurrences(of: fancy, with: simple)
        }
        return out
    }

    /// Character → key on the current layout, preferring the fewest modifiers.
    private static func layoutMap() -> [Character: Stroke]? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
                ?? TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        let shift = (CGKeyCode(kVK_Shift), CGEventFlags.maskShift)
        let option = (CGKeyCode(kVK_Option), CGEventFlags.maskAlternate)
        let combos: [(UInt32, [(CGKeyCode, CGEventFlags)])] = [
            (0, []),
            (UInt32(shiftKey >> 8), [shift]),
            (UInt32(optionKey >> 8), [option]),
            (UInt32((shiftKey | optionKey) >> 8), [shift, option]),
        ]
        var map: [Character: Stroke] = [:]
        data.withUnsafeBytes { buffer in
            guard let layout = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
            for (state, modifiers) in combos {
                for key in 0..<128 {
                    var dead: UInt32 = 0
                    var length = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    let status = UCKeyTranslate(layout, UInt16(key), UInt16(kUCKeyActionDown), state,
                                                UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                                                &dead, chars.count, &length, &chars)
                    guard status == noErr, length == 1, chars[0] >= 0x20, chars[0] != 0x7F else { continue }
                    let character = Character(String(utf16CodeUnits: chars, count: 1))
                    if map[character] == nil { map[character] = Stroke(key: CGKeyCode(key), modifiers: modifiers) }
                }
            }
        }
        return map
    }
}
