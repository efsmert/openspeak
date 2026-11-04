import AppKit
import CoreGraphics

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

    var suppressSystemFnAction = true
    var isRunning: Bool { tap != nil }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var fnIsDown = false

    private static let fnKeyCodes: Set<Int64> = [63, 179] // kVK_Function, Globe on newer keyboards
    private static let otherModifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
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
            }

        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }
}
