import AppKit
import CoreGraphics

/// A key typed into an open prompt.
enum PromptKey {
    case text(String)
    case deleteBackward, deleteWord, deleteAll
    case submit, cancel
    /// Swallowed but does nothing (arrows, Tab, …), so it doesn't reach the app below.
    case ignored
}

/// Watches the fn / 🌐 key system-wide with a Quartz event tap.
///
/// The tap needs Accessibility permission. While it runs, fn presses are
/// swallowed (when `suppressSystemFnAction` is on) so macOS doesn't also open
/// the emoji picker or switch input source when the key is released.
final class FnKeyMonitor {
    var onFnDown: (() -> Void)?
    var onFnUp: (() -> Void)?
    /// Another key or modifier was pressed while fn was held: the user is
    /// doing a fn+key shortcut, not dictating.
    var onInterrupted: (() -> Void)?
    /// While set, keys go to the open prompt instead of the frontmost app.
    /// Return true to swallow the key.
    var onPromptKey: ((PromptKey) -> Bool)?
    var capturingKeys = false

    var suppressSystemFnAction = true
    var isRunning: Bool { tap != nil }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var fnIsDown = false
    /// Keys whose keyDown went to the prompt; their keyUp is swallowed too.
    private var swallowed: Set<Int64> = []

    private static let fnKeyCodes: Set<Int64> = [63, 179] // kVK_Function, Globe on newer keyboards
    private static let otherModifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, refcon in
                let monitor = Unmanaged<FnKeyMonitor>.fromOpaque(refcon!).takeUnretainedValue()
                return monitor.handle(type: type, event: event)
            },
            userInfo: refcon
        ) else { return false }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        return true
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }

        case .flagsChanged:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if Self.fnKeyCodes.contains(keyCode) {
                let down = event.flags.contains(.maskSecondaryFn)
                if down != fnIsDown {
                    fnIsDown = down
                    let otherHeld = !event.flags.intersection(Self.otherModifiers).isEmpty
                    DispatchQueue.main.async {
                        if down {
                            if otherHeld { return } // e.g. ctrl+fn shortcut
                            self.onFnDown?()
                        } else {
                            self.onFnUp?()
                        }
                    }
                }
                return suppressSystemFnAction ? nil : Unmanaged.passUnretained(event)
            }
            if fnIsDown, !event.flags.intersection(Self.otherModifiers).isEmpty {
                DispatchQueue.main.async { self.onInterrupted?() }
            }

        case .keyDown:
            if fnIsDown {
                DispatchQueue.main.async { self.onInterrupted?() }
            } else if capturingKeys, let key = Self.promptKey(event),
                      MainActor.assumeIsolated({ onPromptKey?(key) }) == true {
                swallowed.insert(event.getIntegerValueField(.keyboardEventKeycode))
                return nil
            }

        case .keyUp:
            if swallowed.remove(event.getIntegerValueField(.keyboardEventKeycode)) != nil { return nil }

        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    /// What a keyDown means in an open prompt, or nil to let it through
    /// (⌘ and ⌃ shortcuts other than paste and delete-all).
    private static func promptKey(_ event: CGEvent) -> PromptKey? {
        let flags = event.flags
        let command = flags.contains(.maskCommand)
        let control = flags.contains(.maskControl)
        switch event.getIntegerValueField(.keyboardEventKeycode) {
        case 36, 76: return .submit // Return, Enter
        case 53: return .cancel // Escape
        case 51: return command ? .deleteAll : flags.contains(.maskAlternate) ? .deleteWord : .deleteBackward
        case 9 where command: // ⌘V
            let text = NSPasteboard.general.string(forType: .string)?
                .replacingOccurrences(of: "\n", with: " ") ?? ""
            return text.isEmpty ? .ignored : .text(text)
        default: break
        }
        if command || control { return nil }
        guard let characters = NSEvent(cgEvent: event)?.characters, !characters.isEmpty else { return .ignored }
        // Arrows, function keys, Tab, …: nothing to type.
        let printable = characters.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
        }
        return printable ? .text(characters) : .ignored
    }
}
