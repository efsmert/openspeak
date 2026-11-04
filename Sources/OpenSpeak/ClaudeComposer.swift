import AppKit
import ApplicationServices
import os

private let composerLog = Logger(subsystem: "com.samiareski.openspeak", category: "composer")

/// In the Claude desktop app, dictation always lands in the chat composer,
/// even if focus is somewhere else in the window (the transcript, a button,
/// a side pane).
///
/// The composer is a TipTap/ProseMirror editor that Accessibility reports as
/// an `AXTextArea` described "Prompt". With split view there can be several;
/// we follow focus changes in Claude and use the one you last typed in.
@MainActor
final class ClaudeComposer {
    static let bundleID = "com.anthropic.claudefordesktop"

    private var pid: pid_t = 0
    private var app: AXUIElement?
    private var observer: AXObserver?
    private var lastComposer: AXUIElement?

    /// Call when dictation starts, so we're watching the current Claude process.
    func prepare() {
        guard let running = frontmostClaude() else { return }
        attach(to: running)
        if let focused = focusedElement(), Self.isComposer(focused) { lastComposer = focused }
    }

    /// If Claude is frontmost and its composer doesn't have focus, focuses it
    /// with the cursor at the end of the draft. Returns true when focus moved
    /// (the caller should give the app a moment before pasting).
    func focusComposerIfNeeded() -> Bool {
        guard let running = frontmostClaude() else { return false }
        attach(to: running)
        if let focused = focusedElement(), Self.isComposer(focused) {
            lastComposer = focused
            return false
        }
        guard let composer = usableLastComposer() ?? findComposer() else {
            composerLog.notice("Claude is frontmost but no composer was found")
            return false
        }
        lastComposer = composer
        guard AXUIElementSetAttributeValue(composer, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
            return false
        }
        if let draft = Self.string(composer, kAXValueAttribute) {
            var end = CFRange(location: (draft as NSString).length, length: 0)
            if let range = AXValueCreate(.cfRange, &end) {
                AXUIElementSetAttributeValue(composer, kAXSelectedTextRangeAttribute as CFString, range)
            }
        }
        composerLog.notice("focused Claude composer before inserting")
        return true
    }

    // MARK: - Tracking

    private func frontmostClaude() -> NSRunningApplication? {
        guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == Self.bundleID else { return nil }
        return front
    }

    private func attach(to running: NSRunningApplication) {
        guard running.processIdentifier != pid || app == nil else { return }
        detach()
        pid = running.processIdentifier
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.3)
        // Electron only builds its accessibility tree once a client asks.
        AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        app = element

        var created: AXObserver?
        let callback: AXObserverCallback = { _, element, _, refcon in
            guard let refcon else { return }
            let me = Unmanaged<ClaudeComposer>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated {
                if ClaudeComposer.isComposer(element) { me.lastComposer = element }
            }
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(created, element, kAXFocusedUIElementChangedNotification as CFString, refcon)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
        observer = created
    }

    private func detach() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observer = nil
        app = nil
        lastComposer = nil
        pid = 0
    }

    // MARK: - Finding the composer

    private func focusedElement() -> AXUIElement? {
        guard let app else { return nil }
        return Self.element(app, kAXFocusedUIElementAttribute)
    }

    /// The remembered composer, if it still exists and is in the front window.
    private func usableLastComposer() -> AXUIElement? {
        guard let composer = lastComposer, Self.isComposer(composer) else { return nil }
        if let app, let front = Self.element(app, kAXFocusedWindowAttribute),
           let window = Self.element(composer, kAXWindowAttribute), !CFEqual(front, window) {
            return nil
        }
        return composer
    }

    /// Breadth-first search of the front window, with a budget so a huge
    /// transcript can't stall dictation.
    private func findComposer() -> AXUIElement? {
        guard let app, let window = Self.element(app, kAXFocusedWindowAttribute) else { return nil }
        var queue = [window]
        var index = 0
        let started = Date()
        while index < queue.count, index < 8000, Date().timeIntervalSince(started) < 0.25 {
            let node = queue[index]
            index += 1
            if Self.isComposer(node) { return node }
            if let children = Self.attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: children)
            }
        }
        return nil
    }

    private static func isComposer(_ element: AXUIElement) -> Bool {
        guard string(element, kAXRoleAttribute) == kAXTextAreaRole as String else { return false }
        if string(element, kAXDescriptionAttribute) == "Prompt" { return true }
        let classes = attribute(element, "AXDOMClassList") as? [String] ?? []
        return classes.contains("ProseMirror")
    }

    // MARK: - AX helpers

    private static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func string(_ element: AXUIElement, _ name: String) -> String? {
        attribute(element, name) as? String
    }

    private static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
}
