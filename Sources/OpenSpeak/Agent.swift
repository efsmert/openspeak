import Foundation
import os

private let agentLog = Logger(subsystem: "com.samiareski.openspeak", category: "agent")

/// Who a spoken or typed prompt goes to. A triple press of fn switches.
enum Provider: String, CaseIterable, Identifiable {
    /// Claude Code (the `claude` CLI).
    case claude
    /// Muse Ember 1.1, through the OpenCode CLI.
    case muse

    var id: String { rawValue }
    static let key = "promptProvider"

    static var current: Provider {
        get { UserDefaults.standard.string(forKey: key).flatMap(Provider.init) ?? .claude }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    var other: Provider { self == .claude ? .muse : .claude }

    var name: String {
        switch self {
        case .claude: "Claude"
        case .muse: "Muse"
        }
    }

    /// What runs it, for Settings.
    var engine: String {
        switch self {
        case .claude: "Claude Code"
        case .muse: "Muse Ember 1.1 in OpenCode"
        }
    }

    /// The island's color while this provider is selected.
    var rgb: RGB {
        switch self {
        case .claude: RGB(0.851, 0.467, 0.341)
        case .muse: RGB(0.38, 0.62, 1.0)
        }
    }

    /// A per-provider UserDefaults key. Claude's keys predate Muse and keep
    /// their old names.
    func key(_ name: String) -> String { rawValue + name }
}

/// How prompts are grouped into threads, for both providers. Set in Settings.
enum ThreadMode: String, CaseIterable, Identifiable {
    /// One thread for everything; it's compacted when it gets long.
    case always
    /// Continue if the last exchange was within `Agent.threadWindow`.
    case recent
    /// Every prompt starts a new thread.
    case never

    var id: String { rawValue }
    static let key = "claudeThreadMode"

    static var current: ThreadMode {
        UserDefaults.standard.string(forKey: key).flatMap(ThreadMode.init) ?? .recent
    }
}

/// Whether a double press reopens the provider's last reply card (listening
/// for a follow-up) instead of showing the pill. Only what's on screen; it
/// has no effect on threads. Set in Settings.
enum ReplyRecall: String, CaseIterable, Identifiable {
    /// Always the waveform pill.
    case never
    /// The last card, if it was answered within `Agent.threadWindow`.
    case recent
    /// The last card, however long ago.
    case always

    var id: String { rawValue }
    static let key = "claudeReplyRecall"

    /// The setting, limited by the thread setting: off when every prompt
    /// starts a new thread, and no longer than 10 minutes when threads only
    /// last that long.
    static var effective: ReplyRecall {
        let chosen = UserDefaults.standard.string(forKey: key).flatMap(ReplyRecall.init) ?? .never
        switch ThreadMode.current {
        case .never: return .never
        case .recent: return chosen == .always ? .recent : chosen
        case .always: return chosen
        }
    }
}

/// Sends a prompt to one provider's CLI, run headless in the workspace folder
/// with permission checks bypassed (so it can edit files and run commands),
/// and streams the reply back. Each provider has its own `Agent` and its own
/// threads; whether a prompt continues the previous thread follows
/// `ThreadMode`, the same for both.
@MainActor
final class Agent {
    enum Event {
        /// More reply text.
        case text(String)
        /// The provider started using a tool (Read, Grep, Bash, …).
        case tool(String)
        /// The reply is complete, or failed with a message.
        case done(error: String?)
    }

    let provider: Provider

    /// ~/workspace, created on first use so a fresh Mac doesn't fail with
    /// "The file workspace doesn't exist".
    static let workspace: URL = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("workspace")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    /// How long a thread stays open for follow-ups.
    static let threadWindow: TimeInterval = 10 * 60
    /// Posted when the user starts a new thread from Settings; the object is
    /// the provider's raw value.
    static let threadReset = Notification.Name("OpenSpeakThreadReset")

    private static let instructions = """
        The user is talking to you by voice (or typing a quick prompt) through a small overlay at the bottom \
        of their Mac's screen. A spoken prompt is a speech transcript, so allow for misheard words; if a request \
        that would change files or run something risky looks garbled, ask rather than guess. You can read, write \
        and edit files and run commands. Reply briefly in plain sentences, and say what you changed; avoid \
        headings, tables and long code blocks, since the overlay is narrow.
        """

    /// Muse runs on OpenCode Zen. When Zen's endpoint fails, it goes through
    /// OpenRouter instead, and stays there for `zenCooldown`.
    enum MuseRoute {
        case zen, openRouter
        var model: (provider: String, model: String) {
            switch self {
            case .zen: ("opencode", "muse-ember-1.1-free")
            case .openRouter: ("openrouter", "meta/muse-ember-1.1:free")
            }
        }
        var id: String { "\(model.provider)/\(model.model)" }
    }
    private var zenDownUntil = Date.distantPast
    private static let zenCooldown: TimeInterval = 10 * 60
    /// OpenRouter retries on its own (moving between upstream providers);
    /// give up after this many failed attempts with nothing to show.
    private static let openRouterAttempts = 5
    private var museRoute: MuseRoute { Date() < zenDownUntil ? .openRouter : .zen }

    // Compaction. A long "always" thread is compacted once the conversation
    // has gone quiet, while the provider's prompt cache is still warm: the
    // summary then costs little, and the next prompt starts from it instead
    // of the whole history. Never during a back-and-forth, and not once the
    // cache is cold, when compacting costs as much as it saves.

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
    private var threadID: String? {
        didSet { UserDefaults.standard.set(threadID, forKey: provider.key("ThreadID")) }
    }
    private var lastActivity: Date {
        didSet { UserDefaults.standard.set(lastActivity.timeIntervalSince1970, forKey: provider.key("LastActivity")) }
    }
    /// Context size of the thread after its last reply.
    private var threadTokens: Int {
        didSet { UserDefaults.standard.set(threadTokens, forKey: provider.key("ThreadTokens")) }
    }
    private var process: Process?
    private var runID = 0
    /// A reply is on its way (the CLI may outlive it, finishing up).
    private var replying = false
    private var drip: Dripper?
    private var compactTimer: DispatchWorkItem?
    private var compactor: Process?

    var isRunning: Bool { replying }

    init(_ provider: Provider) {
        self.provider = provider
        let defaults = UserDefaults.standard
        threadID = defaults.string(forKey: provider.key("ThreadID"))
        lastActivity = Date(timeIntervalSince1970: defaults.double(forKey: provider.key("LastActivity")))
        threadTokens = defaults.integer(forKey: provider.key("ThreadTokens"))
        // Pick up a compaction that was pending when the app last quit.
        scheduleCompaction()
    }

    /// Starts a new thread on the next prompt.
    func resetThread() {
        stopCompaction()
        threadID = nil
        threadTokens = 0
        NotificationCenter.default.post(name: Self.threadReset, object: provider.rawValue)
    }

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
        replying = false
        drip?.stop()
        drip = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
    }

    // MARK: - Running the CLI

    private var cliPath: String? {
        switch provider {
        case .claude: Self.claudePath
        case .muse: Self.opencodePath
        }
    }

    private func arguments(_ prompt: String, resume: String?, route: MuseRoute) -> [String] {
        switch provider {
        case .claude:
            var arguments = ["-p", prompt,
                             "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                             "--permission-mode", "bypassPermissions",
                             "--append-system-prompt", Self.instructions]
            if let resume { arguments += ["--resume", resume] }
            return arguments
        case .muse:
            // Errors are only in the logs: while an endpoint is down, `run`
            // retries silently forever. See `museStreamError`.
            var arguments = ["run", "--format", "json", "--auto", "--print-logs", "--log-level", "ERROR",
                             "-m", route.id]
            if let resume { arguments += ["-s", resume] }
            // OpenCode has no flag for extra instructions: a new thread
            // carries them at the top of its first message.
            let message = resume == nil ? "(Context for you, not part of the request: \(Self.instructions))\n\n\(prompt)" : prompt
            return arguments + ["--", message]
        }
    }

    private func run(_ prompt: String, resume: String?, retried: Bool, route: MuseRoute? = nil,
                     onEvent: @escaping (Event) -> Void) {
        let route = route ?? museRoute
        guard let cli = cliPath else {
            onEvent(.done(error: "\(provider.engine) isn't installed"))
            return
        }
        runID += 1
        let id = runID
        replying = true
        if resume == nil { threadTokens = 0 }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = arguments(prompt, resume: resume, route: route)
        process.currentDirectoryURL = Self.workspace
        process.environment = Self.environment(for: cli)
        process.standardInput = FileHandle.nullDevice

        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors

        let parser = StreamParser(provider)
        let state = RunState()
        // OpenCode sends each block of text whole; let it run in word by word
        // like Claude's, so the card grows the same way.
        let drip = provider == .muse ? Dripper { [weak self] text in
            guard let self, self.runID == id else { return }
            onEvent(.text(text))
        } : nil
        self.drip = drip

        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            let items = parser.feed(data)
            guard !items.isEmpty else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.runID == id else { return }
                items.forEach { self.apply($0, state, drip, onEvent) }
            }
        }
        let provider = provider
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            let lines = state.appendError(data)
            guard provider == .muse else { return }
            // The main model's failed attempts (not the title model's).
            for line in lines where line.contains("message=\"stream error\"") && line.contains("agent=build") {
                let detail = line.firstMatch(of: try! Regex(#"error\.error="([^"]*)"#))
                    .flatMap { $0.output[1].substring }.map(String.init) ?? "the endpoint failed"
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.runID == id else { return }
                    self.museStreamError(detail, route: route, state: state, prompt: prompt, resume: resume,
                                         retried: retried, onEvent: onEvent)
                }
            }
        }

        // Normally the reply ends with the CLI's own end-of-reply line (see
        // `apply`). This covers a crash or a failed start. Never read the pipes
        // to the end here: background processes it started can hold them open.
        process.terminationHandler = { finished in
            let status = finished.terminationStatus
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                output.fileHandleForReading.readabilityHandler = nil
                errors.fileHandleForReading.readabilityHandler = nil
                guard let self, self.runID == id else { return }
                self.process = nil
                parser.flush().forEach { self.apply($0, state, drip, onEvent) }
                guard !state.finished else { return }
                state.finished = true
                self.lastActivity = Date()
                // A thread that can't be resumed (deleted, expired): start fresh once.
                if status != 0, resume != nil, !state.sawOutput, !retried, state.failure == nil {
                    agentLog.notice("\(self.provider.rawValue, privacy: .public): resume failed (\(status, privacy: .public)); starting a new thread")
                    self.threadID = nil
                    self.run(prompt, resume: nil, retried: true, onEvent: onEvent)
                    return
                }
                let detail = state.failure ?? state.lastErrorLine
                    ?? (status == 0 ? nil : "\(self.provider.engine) stopped (exit \(status))")
                if let detail { agentLog.error("\(self.provider.rawValue, privacy: .public) failed: \(detail, privacy: .public)") }
                self.finish(drip, error: detail, onEvent)
            }
        }

        do {
            try process.run()
            self.process = process
            agentLog.notice("asked \(self.provider.rawValue, privacy: .public) (\(resume == nil ? "new thread" : "same thread", privacy: .public)\(self.provider == .muse ? " via " + route.id : "", privacy: .public))")
        } catch {
            onEvent(.done(error: error.localizedDescription))
        }
    }

    private func apply(_ item: StreamParser.Item, _ state: RunState, _ drip: Dripper?,
                       _ onEvent: @escaping (Event) -> Void) {
        switch item {
        case .thread(let thread): threadID = thread
        case .text(let text):
            state.sawOutput = true
            if let drip { drip.add(text) } else { onEvent(.text(text)) }
        case .tool(let name):
            state.sawOutput = true
            onEvent(.tool(name))
        case .failed(let message): state.failure = message
        case .context(let tokens): threadTokens = tokens
        case .compacted: break
        case .finished:
            guard !state.finished else { return }
            state.finished = true
            lastActivity = Date()
            if let failure = state.failure { agentLog.error("\(self.provider.rawValue, privacy: .public) failed: \(failure, privacy: .public)") }
            finish(drip, error: state.failure, onEvent)
            scheduleCompaction()
        }
    }

    /// A failed attempt at Muse's model, before it has said anything. On Zen,
    /// try OpenRouter at once; on OpenRouter, let it retry a few times.
    private func museStreamError(_ detail: String, route: MuseRoute, state: RunState, prompt: String,
                                 resume: String?, retried: Bool, onEvent: @escaping (Event) -> Void) {
        guard !state.sawOutput, !state.finished else { return }
        state.streamErrors += 1
        switch route {
        case .zen:
            zenDownUntil = Date().addingTimeInterval(Self.zenCooldown)
            agentLog.notice("muse: OpenCode Zen failed (\(detail, privacy: .public)); trying OpenRouter")
            // Stop this attempt (it would retry forever) and ask again. The
            // failed attempt's thread keeps the unanswered prompt; a resumed
            // thread gets it again, which is harmless.
            runID += 1
            drip?.stop()
            if let process, process.isRunning { process.terminate() }
            process = nil
            onEvent(.tool("MuseFallback"))
            run(prompt, resume: resume, retried: retried, route: .openRouter, onEvent: onEvent)
        case .openRouter:
            agentLog.notice("muse: OpenRouter attempt \(state.streamErrors, privacy: .public) failed (\(detail, privacy: .public))")
            guard state.streamErrors >= Self.openRouterAttempts else { return }
            state.failure = "Muse is unavailable right now (\(detail))"
            // The termination handler reports it.
            process?.terminate()
        }
    }

    /// Ends the reply once any text still running in has been shown.
    private func finish(_ drip: Dripper?, error: String?, _ onEvent: @escaping (Event) -> Void) {
        let id = runID
        replying = false
        let done = { [weak self] in
            guard let self, self.runID == id else { return }
            onEvent(.done(error: error))
        }
        if let drip { drip.whenDrained(done) } else { done() }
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
        agentLog.notice("\(self.provider.rawValue, privacy: .public): compaction due in \(Int(wait), privacy: .public) s (\(self.threadTokens, privacy: .public) tokens)")
    }

    private func compactIfQuiet() {
        compactTimer = nil
        guard ThreadMode.current == .always, let thread = threadID, threadTokens >= Self.compactAbove,
              compactor == nil else { return }
        guard !replying else { scheduleCompaction(); return }
        // The CLI can linger after its reply; it must not touch the thread
        // while it's being compacted.
        if let process, process.isRunning { process.terminate() }
        process = nil
        let quiet = Date().timeIntervalSince(lastActivity)
        guard quiet >= Self.compactAfterIdle - 1 else { scheduleCompaction(); return }
        guard quiet < Self.warmCache else {
            agentLog.notice("\(self.provider.rawValue, privacy: .public): skipping compaction, the cache has gone cold")
            return
        }
        switch provider {
        case .claude: compactClaude(thread)
        case .muse: compactMuse(thread)
        }
    }

    private func compactClaude(_ thread: String) {
        guard let cli = Self.claudePath else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = ["-p", "/compact \(Self.compactFocus)", "--resume", thread,
                             "--output-format", "stream-json", "--verbose"]
        process.currentDirectoryURL = Self.workspace
        process.environment = Self.environment(for: cli)
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output

        let parser = StreamParser(.claude)
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            for case .compacted(let before, let after) in parser.feed(data) {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.compactor === process, self.threadID == thread else { return }
                    self.threadTokens = after
                    agentLog.notice("claude: compacted thread, \(before, privacy: .public) → \(after, privacy: .public) tokens")
                }
            }
        }
        process.terminationHandler = { finished in
            let status = finished.terminationStatus
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                output.fileHandleForReading.readabilityHandler = nil
                guard let self, self.compactor === finished else { return }
                self.compactor = nil
                if status != 0 { agentLog.error("claude: compaction failed (exit \(status, privacy: .public))") }
            }
        }
        launchCompactor(process)
    }

    /// `opencode run` can't compact, so start OpenCode's local server for a
    /// moment and ask it to summarize the thread.
    private func compactMuse(_ thread: String) {
        let route = museRoute
        guard let cli = Self.opencodePath, let port = Self.freePort() else { return }
        let password = UUID().uuidString
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = ["serve", "--hostname", "127.0.0.1", "--port", String(port)]
        process.currentDirectoryURL = Self.workspace
        var environment = Self.environment(for: cli)
        environment["OPENCODE_SERVER_PASSWORD"] = password
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { finished in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.compactor === finished else { return }
                self.compactor = nil
            }
        }
        launchCompactor(process)
        guard compactor === process else { return }

        let base = "http://127.0.0.1:\(port)"
        let auth = "Basic " + Data("opencode:\(password)".utf8).base64EncodedString()
        let directory = Self.workspace.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let before = threadTokens
        Task { [weak self] in
            var ok = false
            defer { process.terminate() }
            // Wait for the server to come up.
            for _ in 0..<60 {
                var probe = URLRequest(url: URL(string: "\(base)/doc")!)
                probe.setValue(auth, forHTTPHeaderField: "Authorization")
                if let (_, response) = try? await URLSession.shared.data(for: probe),
                   (response as? HTTPURLResponse)?.statusCode == 200 { ok = true; break }
                guard process.isRunning else { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard ok, process.isRunning else {
                agentLog.error("muse: compaction server didn't start")
                return
            }
            var request = URLRequest(url: URL(string: "\(base)/session/\(thread)/summarize?directory=\(directory)")!)
            request.httpMethod = "POST"
            request.timeoutInterval = 300
            request.setValue(auth, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: [
                "providerID": route.model.provider, "modelID": route.model.model,
            ])
            let status = ((try? await URLSession.shared.data(for: request))?.1 as? HTTPURLResponse)?.statusCode
            await MainActor.run { [weak self] in
                guard let self, self.compactor === process, self.threadID == thread else { return }
                if status == 200 {
                    // The new size is known after the next reply.
                    self.threadTokens = 0
                    agentLog.notice("muse: compacted thread (\(before, privacy: .public) tokens before)")
                } else {
                    agentLog.error("muse: compaction failed (HTTP \(status ?? -1, privacy: .public))")
                }
            }
        }
    }

    private func launchCompactor(_ process: Process) {
        do {
            try process.run()
            compactor = process
            agentLog.notice("\(self.provider.rawValue, privacy: .public): compacting thread (\(self.threadTokens, privacy: .public) tokens)")
        } catch {
            agentLog.error("\(self.provider.rawValue, privacy: .public): compaction didn't start: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func stopCompaction() {
        compactTimer?.cancel()
        compactTimer = nil
        if let compactor, compactor.isRunning {
            compactor.terminate()
            agentLog.notice("\(self.provider.rawValue, privacy: .public): compaction interrupted")
        }
        compactor = nil
    }

    // MARK: - Environment

    /// Looked up on every ask, so a CLI installed after launch is found
    /// without restarting OpenSpeak.
    private static func executable(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let known = ["/opt/homebrew/bin/\(name)", "\(home)/.local/bin/\(name)", "/usr/local/bin/\(name)",
                     "\(home)/.claude/local/\(name)", "\(home)/.npm-global/bin/\(name)",
                     "\(home)/.bun/bin/\(name)", "\(home)/.opencode/bin/\(name)"]
        if let path = known.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return path
        }
        return loginShellLookup(name)
    }

    /// Last resort: ask the user's login shell, which knows nvm/asdf/etc. PATHs.
    private static func loginShellLookup(_ name: String) -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-ilc", "command -v \(name)"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate(); return nil }
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let path = output.split(separator: "\n").last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        return path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    private static var claudePath: String? { executable("claude") }
    private static var opencodePath: String? { executable("opencode") }

    /// The CLI's own folder goes first on PATH, so a node-based install finds its node.
    private static func environment(for cli: String) -> [String: String] {
        var env = environment
        let dir = (cli as NSString).deletingLastPathComponent
        env["PATH"] = dir + ":" + (env["PATH"] ?? "")
        return env
    }

    /// Launch agents get a bare PATH; give the CLIs' tools the usual one.
    private static let environment: [String: String] = {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = ["\(home)/.local/bin", "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"]
        env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")
        // Muse's OpenRouter route needs its key, set with `launchctl setenv`;
        // fetch it if this process was started before that.
        if env["OPENROUTER_API_KEY"] == nil, let key = launchdVariable("OPENROUTER_API_KEY") {
            env["OPENROUTER_API_KEY"] = key
        }
        return env
    }()

    private static func launchdVariable(_ name: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["getenv", name]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        let value = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    /// A local TCP port nothing is listening on.
    private static func freePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        return bound ? Int(UInt16(bigEndian: address.sin_port)) : nil
    }
}

/// Lets text that arrives in whole blocks run in a few words at a time.
@MainActor
private final class Dripper {
    private var pending: [String] = []
    private var timer: Timer?
    private var drained: (() -> Void)?
    private let emit: (String) -> Void

    init(emit: @escaping (String) -> Void) { self.emit = emit }

    func add(_ text: String) {
        // Words with their trailing whitespace, so nothing is lost.
        var word = ""
        for character in text {
            if character.isWhitespace, !word.isEmpty, !(word.last?.isWhitespace ?? true) {
                word.append(character)
                pending.append(word)
                word = ""
            } else {
                word.append(character)
            }
        }
        if !word.isEmpty { pending.append(word) }
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func whenDrained(_ done: @escaping () -> Void) {
        if pending.isEmpty { done() } else { drained = done }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        pending = []
        drained = nil
    }

    private func tick() {
        // Long replies run in faster, so none takes more than a couple of seconds.
        let count = min(pending.count, max(2, pending.count / 50))
        if count > 0 {
            emit(pending.prefix(count).joined())
            pending.removeFirst(count)
        }
        guard pending.isEmpty else { return }
        timer?.invalidate()
        timer = nil
        let done = drained
        drained = nil
        done?()
    }
}

private final class RunState: @unchecked Sendable {
    // Main thread only.
    /// Text or a tool call has arrived.
    var sawOutput = false
    var failure: String?
    var finished = false
    var streamErrors = 0

    // stderr, written from the pipe's thread.
    private var stderr = Data()
    private var partial = ""
    private let lock = NSLock()

    /// Keeps stderr and returns the lines this completed.
    func appendError(_ data: Data) -> [String] {
        lock.lock(); defer { lock.unlock() }
        if stderr.count < 64_000 { stderr.append(data) }
        partial += String(decoding: data, as: UTF8.self)
        var lines = partial.components(separatedBy: "\n")
        partial = lines.removeLast()
        return lines
    }

    var lastErrorLine: String? {
        lock.lock(); defer { lock.unlock() }
        let ansi = try! Regex(#"\x1B\[[0-9;]*[A-Za-z]"#)
        return String(data: stderr, encoding: .utf8)?
            .replacing(ansi, with: "")
            .split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

/// Turns a CLI's JSON lines (Claude Code's `stream-json`, or OpenCode's
/// `--format json`) into reply events.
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
        /// The reply is complete.
        case finished
    }

    private let provider: Provider
    private var buffer = Data()
    private var wroteText = false
    private var needsBreak = false
    private var sawThread = false
    private let lock = NSLock()

    init(_ provider: Provider) { self.provider = provider }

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
        switch provider {
        case .claude: return parseClaude(type, object)
        case .muse: return parseOpenCode(type, object)
        }
    }

    private func parseClaude(_ type: String, _ object: [String: Any]) -> [Item] {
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

    private func parseOpenCode(_ type: String, _ object: [String: Any]) -> [Item] {
        var items: [Item] = []
        if !sawThread, let thread = object["sessionID"] as? String {
            sawThread = true
            items.append(.thread(thread))
        }
        let part = object["part"] as? [String: Any] ?? [:]
        switch type {
        case "text":
            if let text = part["text"] as? String, !text.isEmpty {
                // Each text block is whole; separate it from the one before.
                items.append(.text((wroteText ? "\n\n" : "") + text))
                wroteText = true
            }
        case "tool_use":
            items.append(.tool(Self.toolName(part["tool"] as? String ?? "tool")))
        case "step_finish":
            if let tokens = part["tokens"] as? [String: Any] {
                let cache = tokens["cache"] as? [String: Any] ?? [:]
                let total = (tokens["input"] as? Int ?? 0) + (tokens["output"] as? Int ?? 0)
                    + (cache["read"] as? Int ?? 0) + (cache["write"] as? Int ?? 0)
                if total > 0 { items.append(.context(total)) }
            }
            // A step that ends in tool calls is followed by another step.
            if part["reason"] as? String != "tool-calls" { items.append(.finished) }
        case "error":
            let error = object["error"] as? [String: Any]
            let data = error?["data"] as? [String: Any]
            items.append(.failed(data?["message"] as? String ?? error?["name"] as? String ?? "Muse failed"))
        default: break
        }
        return items
    }

    /// OpenCode's tool names, in Claude Code's terms (the island describes those).
    private static func toolName(_ name: String) -> String {
        switch name {
        case "bash": "Bash"
        case "read": "Read"
        case "edit", "write", "patch", "multiedit", "apply_patch": "Edit"
        case "grep", "glob", "list", "codesearch": "Grep"
        case "webfetch": "WebFetch"
        case "websearch": "WebSearch"
        case "task": "Task"
        case "todowrite", "todoread": "TodoWrite"
        default: name.contains("_") ? "mcp__\(name)" : name.prefix(1).uppercased() + name.dropFirst()
        }
    }
}
