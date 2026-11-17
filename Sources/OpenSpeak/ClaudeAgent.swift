import Foundation
import os

private let agentLog = Logger(subsystem: "com.samiareski.openspeak", category: "claude")

/// Sends a spoken prompt to Claude Code (the `claude` CLI, run headless in
/// the workspace folder, with permission checks bypassed so it can edit
/// files and run commands) and streams the reply back. Whether a prompt
/// continues the previous thread, so Claude keeps the context, follows the
/// thread setting (see `ThreadMode`).
@MainActor
final class ClaudeAgent {
    /// How prompts are grouped into Claude Code threads. Set in Settings.
    enum ThreadMode: String, CaseIterable, Identifiable {
        /// One thread for everything; Claude Code compacts it when it gets long.
        case always
        /// Continue if the last exchange was within `threadWindow`.
        case recent
        /// Every prompt starts a new thread.
        case never

        var id: String { rawValue }
        static let key = "claudeThreadMode"

        static var current: ThreadMode {
            UserDefaults.standard.string(forKey: key).flatMap(ThreadMode.init) ?? .recent
        }
    }

    /// Whether a double press reopens the last reply card (listening for a
    /// follow-up) instead of showing the pill. Only what's on screen; it has
    /// no effect on threads. Set in Settings.
    enum ReplyRecall: String, CaseIterable, Identifiable {
        /// Always the waveform pill.
        case never
        /// The last card, if Claude answered within `threadWindow`.
        case recent
        /// The last card, however long ago.
        case always

        var id: String { rawValue }
        static let key = "claudeReplyRecall"

        /// The setting, limited by the thread setting: off when every prompt
        /// starts a new thread, and no longer than 10 minutes when threads
        /// only last that long.
        static var effective: ReplyRecall {
            let chosen = UserDefaults.standard.string(forKey: key).flatMap(ReplyRecall.init) ?? .never
            switch ThreadMode.current {
            case .never: return .never
            case .recent: return chosen == .always ? .recent : chosen
            case .always: return chosen
            }
        }
    }

    enum Event {
        /// More reply text.
        case text(String)
        /// Claude started using a tool (Read, Grep, Bash, …).
        case tool(String)
        /// The reply is complete, or failed with a message.
        case done(error: String?)
    }

    static let workspace = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("workspace")
    /// How long a thread stays open for follow-ups.
    static let threadWindow: TimeInterval = 10 * 60

    private static let instructions = """
        The user is talking to you by voice through a small overlay at the bottom of their Mac's screen. \
        Their prompt is a speech transcript, so allow for misheard words; if a request that would change files \
        or run something risky looks garbled, ask rather than guess. You can read, write and edit files and run \
        commands. Reply briefly in plain sentences, and say what you changed; avoid headings, tables and long \
        code blocks, since the overlay is narrow.
        """

    private static let threadKey = "claudeThreadID"
    private static let activityKey = "claudeLastActivity"
    private static let tokensKey = "claudeThreadTokens"

    // Compaction. A long "always" thread is compacted once the conversation
    // has gone quiet, while Claude Code's prompt cache (kept an hour after
    // the last reply) is still warm: the summary then costs little, and the
    // next prompt starts from it instead of the whole history. Never during
    // a back-and-forth, and not once the cache is cold, when compacting
    // costs as much as it saves.

    /// Compact threads whose context is at least this many tokens.
    private static var compactAbove: Int {
        let override = UserDefaults.standard.integer(forKey: "claudeCompactAbove")
        return override > 0 ? override : 256_000
    }
    /// …after this long without a prompt.
    private static var compactAfterIdle: TimeInterval {
        let override = UserDefaults.standard.double(forKey: "claudeCompactIdleSeconds")
        return override > 0 ? override : 20 * 60
    }
    /// Past this, the cache has expired; leave the thread alone.
    private static let warmCache: TimeInterval = 55 * 60
    private static let compactFocus = "Keep anything still in progress, decisions made, and anything the user asked you to remember."

    /// Kept across launches, so "always" really is one thread.
    private var threadID: String? = UserDefaults.standard.string(forKey: threadKey) {
        didSet { UserDefaults.standard.set(threadID, forKey: Self.threadKey) }
    }
    private var lastActivity = Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: activityKey)) {
        didSet { UserDefaults.standard.set(lastActivity.timeIntervalSince1970, forKey: Self.activityKey) }
    }
    /// Context size of the thread after its last reply.
    private var threadTokens = UserDefaults.standard.integer(forKey: tokensKey) {
        didSet { UserDefaults.standard.set(threadTokens, forKey: Self.tokensKey) }
    }
    private var process: Process?
    private var runID = 0
    private var compactTimer: DispatchWorkItem?
    private var compactor: Process?

    var isRunning: Bool { process?.isRunning == true }

    init() {
        // Pick up a compaction that was pending when the app last quit.
        scheduleCompaction()
    }

    /// Starts a new thread on the next prompt.
    func resetThread() {
        stopCompaction()
        threadID = nil
        threadTokens = 0
        NotificationCenter.default.post(name: Self.threadReset, object: nil)
    }

    /// Posted when the user starts a new thread from Settings.
    static let threadReset = Notification.Name("OpenSpeakClaudeThreadReset")

    func ask(_ prompt: String, onEvent: @escaping (Event) -> Void) {
        cancel()
        // You're back: the conversation isn't over. Interrupting a compaction
        // leaves the thread as it was; it's retried after the next quiet spell.
        stopCompaction()
        let resume: String?
        switch ThreadMode.current {
        case .always: resume = threadID
        case .recent: resume = Date().timeIntervalSince(lastActivity) < Self.threadWindow ? threadID : nil
        case .never: resume = nil
        }
        lastActivity = Date()
        run(prompt, resume: resume, retried: false, onEvent: onEvent)
    }

    func cancel() {
        runID += 1
        if let process, process.isRunning { process.terminate() }
        process = nil
    }

    private func run(_ prompt: String, resume: String?, retried: Bool, onEvent: @escaping (Event) -> Void) {
        guard let cli = Self.cliPath else {
            onEvent(.done(error: "Claude Code isn't installed"))
            return
        }
        runID += 1
        let id = runID

        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        var arguments = ["-p", prompt,
                         "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                         "--permission-mode", "bypassPermissions",
                         "--append-system-prompt", Self.instructions]
        if let resume { arguments += ["--resume", resume] } else { threadTokens = 0 }
        process.arguments = arguments
        process.currentDirectoryURL = Self.workspace
        process.environment = Self.environment
        process.standardInput = FileHandle.nullDevice

        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors

        let parser = StreamParser()
        let state = RunState()

        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            let items = parser.feed(data)
            guard !items.isEmpty else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.runID == id else { return }
                items.forEach { self.apply($0, state, onEvent) }
            }
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            state.appendError(data)
        }

        // Normally the reply ends with Claude's result line (see `apply`).
        // This covers a crash or a failed start. Never read the pipes to the
        // end here: background processes Claude started can hold them open.
        process.terminationHandler = { finished in
            let status = finished.terminationStatus
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                output.fileHandleForReading.readabilityHandler = nil
                errors.fileHandleForReading.readabilityHandler = nil
                guard let self, self.runID == id else { return }
                self.process = nil
                parser.flush().forEach { self.apply($0, state, onEvent) }
                guard !state.finished else { return }
                state.finished = true
                self.lastActivity = Date()
                // A thread that can't be resumed (deleted, expired): start fresh once.
                if status != 0, resume != nil, !state.sawText, !retried {
                    agentLog.notice("resume failed (\(status, privacy: .public)); starting a new thread")
                    self.threadID = nil
                    self.run(prompt, resume: nil, retried: true, onEvent: onEvent)
                    return
                }
                let detail = state.failure ?? state.lastErrorLine ?? "Claude Code stopped (exit \(status))"
                agentLog.error("claude failed: \(detail, privacy: .public)")
                onEvent(.done(error: detail))
            }
        }

        do {
            try process.run()
            self.process = process
            agentLog.notice("asked claude (\(resume == nil ? "new thread" : "same thread", privacy: .public))")
        } catch {
            onEvent(.done(error: error.localizedDescription))
        }
    }

    private func apply(_ item: StreamParser.Item, _ state: RunState, _ onEvent: (Event) -> Void) {
        switch item {
        case .thread(let thread): threadID = thread
        case .text(let text): state.sawText = true; onEvent(.text(text))
        case .tool(let name): onEvent(.tool(name))
        case .failed(let message): state.failure = message
        case .context(let tokens): threadTokens = tokens
        case .compacted: break
        case .finished:
            guard !state.finished else { return }
            state.finished = true
            lastActivity = Date()
            if let failure = state.failure { agentLog.error("claude failed: \(failure, privacy: .public)") }
            onEvent(.done(error: state.failure))
            scheduleCompaction()
        }
    }

    // MARK: - Compaction

    /// Arms the compaction timer for the current thread, if it's due one.
    private func scheduleCompaction() {
        compactTimer?.cancel()
        compactTimer = nil
        guard ThreadMode.current == .always, threadID != nil, threadTokens >= Self.compactAbove else { return }
        let wait = max(lastActivity.addingTimeInterval(Self.compactAfterIdle).timeIntervalSinceNow, 0)
        let timer = DispatchWorkItem { [weak self] in self?.compactIfQuiet() }
        compactTimer = timer
        // Wall time, so a Mac that slept through the deadline checks on waking.
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + wait, execute: timer)
        agentLog.notice("compaction due in \(Int(wait), privacy: .public) s (\(self.threadTokens, privacy: .public) tokens)")
    }

    private func compactIfQuiet() {
        compactTimer = nil
        guard ThreadMode.current == .always, let thread = threadID, threadTokens >= Self.compactAbove,
              !isRunning, compactor == nil else { return }
        let quiet = Date().timeIntervalSince(lastActivity)
        guard quiet >= Self.compactAfterIdle - 1 else { scheduleCompaction(); return }
        guard quiet < Self.warmCache else {
            agentLog.notice("skipping compaction: the cache has gone cold")
            return
        }
        compact(thread)
    }

    private func compact(_ thread: String) {
        guard let cli = Self.cliPath else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = ["-p", "/compact \(Self.compactFocus)", "--resume", thread,
                             "--output-format", "stream-json", "--verbose"]
        process.currentDirectoryURL = Self.workspace
        process.environment = Self.environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output

        let parser = StreamParser()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            for case .compacted(let before, let after) in parser.feed(data) {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.compactor === process, self.threadID == thread else { return }
                    self.threadTokens = after
                    agentLog.notice("compacted thread: \(before, privacy: .public) → \(after, privacy: .public) tokens")
                }
            }
        }
        process.terminationHandler = { finished in
            let status = finished.terminationStatus
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                output.fileHandleForReading.readabilityHandler = nil
                guard let self, self.compactor === finished else { return }
                self.compactor = nil
                if status != 0 { agentLog.error("compaction failed (exit \(status, privacy: .public))") }
            }
        }
        do {
            try process.run()
            compactor = process
            agentLog.notice("compacting thread (\(self.threadTokens, privacy: .public) tokens)")
        } catch {
            agentLog.error("compaction didn't start: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func stopCompaction() {
        compactTimer?.cancel()
        compactTimer = nil
        if let compactor, compactor.isRunning {
            compactor.terminate()
            agentLog.notice("compaction interrupted")
        }
        compactor = nil
    }

    // MARK: - Environment

    private static let cliPath: String? = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin/claude", "\(home)/.local/bin/claude", "/usr/local/bin/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    /// Launch agents get a bare PATH; give Claude's tools the usual one.
    private static let environment: [String: String] = {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = ["\(home)/.local/bin", "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"]
        env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")
        return env
    }()
}

private final class RunState: @unchecked Sendable {
    // Main thread only.
    var sawText = false
    var failure: String?
    var finished = false

    // stderr, written from the pipe's thread.
    private var stderr = Data()
    private let lock = NSLock()

    func appendError(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        if stderr.count < 64_000 { stderr.append(data) }
    }

    var lastErrorLine: String? {
        lock.lock(); defer { lock.unlock() }
        return String(data: stderr, encoding: .utf8)?
            .split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map(String.init)
    }
}

/// Turns Claude Code's `stream-json` lines into reply events.
private final class StreamParser: @unchecked Sendable {
    enum Item {
        case thread(String)
        case text(String)
        case tool(String)
        case failed(String)
        /// Context size in tokens, as of the latest model call.
        case context(Int)
        /// A compaction finished: context size before and after.
        case compacted(Int, Int)
        /// The result line: the reply is complete.
        case finished
    }

    private var buffer = Data()
    private var wroteText = false
    private var needsBreak = false
    private let lock = NSLock()

    func feed(_ data: Data) -> [Item] {
        lock.lock(); defer { lock.unlock() }
        buffer.append(data)
        var items: [Item] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            items += parse(line)
        }
        return items
    }

    func flush() -> [Item] {
        lock.lock(); defer { lock.unlock() }
        let line = buffer
        buffer.removeAll()
        return parse(line)
    }

    private func parse(_ line: Data) -> [Item] {
        guard !line.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = object["type"] as? String else { return [] }
        // Only the main conversation, not subagents.
        if let parent = object["parent_tool_use_id"], !(parent is NSNull) { return [] }

        switch type {
        case "system":
            if object["subtype"] as? String == "init", let thread = object["session_id"] as? String {
                return [.thread(thread)]
            }
            if object["subtype"] as? String == "compact_boundary",
               let meta = object["compact_metadata"] as? [String: Any],
               let before = meta["pre_tokens"] as? Int, let after = meta["post_tokens"] as? Int {
                return [.compacted(before, after)]
            }
        case "stream_event":
            guard let event = object["event"] as? [String: Any], let kind = event["type"] as? String else { return [] }
            if kind == "message_delta", let usage = event["usage"] as? [String: Any] {
                // Everything the next call will send: this call's input plus its output.
                let tokens = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens"]
                    .reduce(0) { $0 + (usage[$1] as? Int ?? 0) }
                return tokens > 0 ? [.context(tokens)] : []
            }
            if kind == "content_block_start", let block = event["content_block"] as? [String: Any] {
                switch block["type"] as? String {
                case "tool_use":
                    needsBreak = wroteText
                    return [.tool(block["name"] as? String ?? "tool")]
                case "text":
                    needsBreak = needsBreak || wroteText
                default: break
                }
            }
            if kind == "content_block_delta", let delta = event["delta"] as? [String: Any],
               delta["type"] as? String == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                // Separate text from before and after tool calls.
                let prefix = needsBreak ? "\n\n" : ""
                needsBreak = false
                wroteText = true
                return [.text(prefix + text)]
            }
        case "result":
            var items: [Item] = []
            if let thread = object["session_id"] as? String { items.append(.thread(thread)) }
            if object["is_error"] as? Bool == true {
                items.append(.failed(object["result"] as? String ?? "Claude Code failed"))
            }
            items.append(.finished)
            return items
        default: break
        }
        return []
    }
}
