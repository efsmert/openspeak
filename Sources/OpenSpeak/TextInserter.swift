import AppKit
import Carbon.HIToolbox
import os

private let insertLog = Logger(subsystem: "com.samiareski.openspeak", category: "insert")

/// Puts text into whatever has keyboard focus — text fields, editors,
/// terminals, browsers — by pasting it, then restoring the user's clipboard.
enum TextInserter {
    /// iPhone Mirroring doesn't paste the Mac's clipboard reliably, but it
    /// forwards key presses to the phone, so there we type the text instead.
    private static let iPhoneMirroring = "com.apple.ScreenContinuity"

    static func insert(_ text: String) {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        insertLog.notice("inserting \(text.count, privacy: .public) chars into \(front ?? "?", privacy: .public)")
        if front == iPhoneMirroring {
            KeyTyper.type(text)
            return
        }

        let pasteboard = NSPasteboard.general
        let saved = snapshot(pasteboard)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        // Ask clipboard managers not to record this temporary entry.
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        let ourChange = pasteboard.changeCount

        pressCommandV()

        // Give the target app time to read the clipboard before restoring it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard pasteboard.changeCount == ourChange else { return } // user copied something meanwhile
            restore(saved, to: pasteboard)
        }
    }

    /// A full ⌘V: Command down, V down/up, Command up. Some apps track
    /// modifiers from the Command key's own events rather than the flags on
    /// the V, and would otherwise just type "v".
    private static func pressCommandV() {
        let source = CGEventSource(stateID: .hidSystemState)
        let command = CGKeyCode(kVK_Command)
        let v = CGKeyCode(kVK_ANSI_V)
        let events: [(CGKeyCode, Bool, CGEventFlags)] = [
            (command, true, .maskCommand),
            (v, true, .maskCommand),
            (v, false, .maskCommand),
            (command, false, []),
        ]
        for (key, down, flags) in events {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { continue }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
    }

    private typealias Snapshot = [[(NSPasteboard.PasteboardType, Data)]]

    private static func snapshot(_ pasteboard: NSPasteboard) -> Snapshot {
        (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
    }

    private static func restore(_ snapshot: Snapshot, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !snapshot.isEmpty else { return }
        let items = snapshot.map { entries -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in entries { item.setData(data, forType: type) }
            return item
        }
        pasteboard.writeObjects(items)
    }
}
