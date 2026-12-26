import AgentLink
import Foundation
import Subprocess
import System

// Why no library: the Swift wrappers of Claude Code either start it afresh for every question or keep it running
// with one maintainer, and Anthropic's Agent SDK has no Swift version. The process layer is Apple's swift-subprocess;
// what is custom is the launch flags and reading the stream's lines.

/// Whether Claude Code can answer for an account.
public enum ClaudeCodeStatus: String, Equatable, Sendable, CaseIterable {
    case notFound = "not_found", tooOld = "too_old", signedOut = "signed_out", ready

    /// What to do, as one line; nil when ready. `configDir` is an extra account's folder, nil for the default one.
    public func setupLine(configDir: URL?) -> String? {
        switch self {
        case .notFound: return "Install Claude Code"
        case .tooOld: return "Update Claude Code"
        case .signedOut:
            return configDir.map { "Run in a terminal: " + ClaudeCode.signInCommand(configDir: $0) } ?? "Sign in to Claude Code"
        case .ready: return nil
        }
    }
}

/// Claude Code as installed on this Mac.
public enum ClaudeCode {
    /// The oldest version whose stream-json, interrupt and rate_limit_event this adapter was checked against;
    /// an older one is "too old".
    public static let minimumVersion = [2, 1, 322]

    /// Runs a program with an environment and gives its exit status and what it printed; nil when it could not
    /// start or ran too long.
    public typealias Run = @Sendable (_ executable: String, _ arguments: [String], _ environment: [String: String]) async
        -> (status: Int32, output: String)?

    /// Where `claude` (or another program, such as `codex`) is and the PATH it needs, asked of the login shell: a
    /// LaunchAgent inherits a bare PATH that holds neither.
    public static func find(_ program: String = "claude", run: Run = run) async -> (claude: String, path: String)? {
        guard let shell = await run("/bin/zsh", ["-lic", "print -r -- \"__PATH__$PATH\"; command -v \(program)"],
                                    ProcessInfo.processInfo.environment) else { return nil }
        let lines = shell.output.split(separator: "\n").map(String.init)
        guard let claude = lines.last(where: { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }),
              let path = lines.last(where: { $0.hasPrefix("__PATH__") }) else { return nil }
        return (claude, String(path.dropFirst(8)))
    }

    /// Not found with no `claude`; too old below `minimumVersion`; signed out when `claude auth status` says so
    /// or fails; else ready. Sends no message, so it costs nothing on the plan. `configDir` nil is the default
    /// account (Claude Code's own sign-in). Reads only the status's loggedIn field, never a token.
    /// `inherited` is the environment before the adapter's own changes, the same one turns and sign-ins start from.
    public static func status(claude: String?, configDir: URL?, path: String? = nil,
                              inherited: [String: String] = ProcessInfo.processInfo.environment,
                              run: Run = run) async -> ClaudeCodeStatus {
        let env = environment(from: inherited, path: path, configDir: configDir)
        guard let claude, let version = await run(claude, ["--version"], env), version.status == 0 else { return .notFound }
        if isBelowMinimum(version.output) { return .tooOld }
        guard let auth = await run(claude, ["auth", "status"], env), auth.status == 0 else { return .signedOut }
        if let obj = (try? JSONSerialization.jsonObject(with: Data(auth.output.utf8))) as? [String: Any],
           obj["loggedIn"] as? Bool == false { return .signedOut }
        return .ready
    }

    /// What `claude auth status` says of loggedIn for `configDir`; nil when it could not be run, ran too long or
    /// printed no loggedIn, so a caller can tell "signed out" from "could not tell".
    public static func loggedIn(claude: String, configDir: URL?, path: String? = nil,
                                inherited: [String: String] = ProcessInfo.processInfo.environment,
                                run: Run = run) async -> Bool? {
        let env = environment(from: inherited, path: path, configDir: configDir)
        guard let auth = await run(claude, ["auth", "status"], env),
              let obj = (try? JSONSerialization.jsonObject(with: Data(auth.output.utf8))) as? [String: Any] else { return nil }
        return obj["loggedIn"] as? Bool
    }

    /// `claude --version` prints "2.1.322 (Claude Code)".
    static func isBelowMinimum(_ printed: String) -> Bool {
        let numbers = printed.split(separator: " ").first?.split(separator: ".").map { Int($0) } ?? []
        guard numbers.count == minimumVersion.count, !numbers.contains(nil) else { return false }
        return numbers.compactMap { $0 }.lexicographicallyPrecedes(minimumVersion)
    }

    /// A program run to its end through swift-subprocess (an argument list, no shell of ours), given 15 s.
    public static let run: Run = { executable, arguments, environment in
        let work = Task { () -> (status: Int32, output: String)? in
            guard let r = try? await Subprocess.run(.path(FilePath(executable)), arguments: Arguments(arguments),
                                                    environment: .custom(keyed(environment)),
                                                    input: .none, output: .string(limit: 1 << 20), error: .discarded),
                  case .exited(let code) = r.terminationStatus else { return nil }
            return (code, r.standardOutput)
        }
        let timer = Task {
            guard (try? await Task.sleep(for: .seconds(15))) != nil else { return }
            work.cancel()
        }
        defer { timer.cancel() }
        return await work.value
    }

    static func keyed(_ env: [String: String]) -> [Environment.Key: String] {
        Dictionary(uniqueKeysWithValues: env.compactMap { k, v in Environment.Key(rawValue: k).map { ($0, v) } })
    }

    /// The command that signs an extra account in, for the person to run in their own terminal: Claude Code does the
    /// whole sign-in, and agent-link sees neither its address nor its code. The folder is spelled exactly as the
    /// daemon passes it, since Claude Code names an account's Keychain item after that text.
    public static func signInCommand(configDir: URL) -> String {
        "CLAUDE_CONFIG_DIR='" + configDir.path.replacingOccurrences(of: "'", with: "'\\''") + "' claude auth login"
    }

    // MARK: - Launch

    /// Claude Code's arguments: its own tools all off, no settings, no MCP server but those the app names, whose
    /// tools in `allowedTools` are allowed up front so nothing ever asks.
    public static func arguments(model: String, systemPrompt: String, mcpServers: [String: JSONValue]?,
                                 allowedTools: [String]?, effort: String?) -> [String] {
        var args = ["-p", "--model", model, "--setting-sources", "", "--strict-mcp-config", "--tools", "",
                    "--system-prompt", systemPrompt]
        if let effort { args += ["--effort", effort] }
        args += ["--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                 "--include-partial-messages", "--no-session-persistence"]
        if let mcpServers, !mcpServers.isEmpty {
            args += ["--mcp-config", JSONValue.object(["mcpServers": .object(mcpServers)]).jsonText]
        }
        if let allowedTools, !allowedTools.isEmpty {
            args += ["--allowedTools"] + allowedTools
        }
        return args
    }

    /// Variables that would make Claude Code use a credential, server or provider other than the account's own
    /// sign-in: a key or token it would bill, another endpoint, or a cloud provider in place of the Claude plan.
    public static let credentialOverrides = [
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_OAUTH_TOKEN",
        "CLAUDE_CODE_OAUTH_REFRESH_TOKEN", "ANTHROPIC_UNIX_SOCKET",
        "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_USE_ANTHROPIC_AWS",
    ]

    /// The environment of every Claude Code the daemon starts (turns, status, sign-in, sign-out): none of the
    /// credential overrides, no thinking, no auto memory, the login shell's PATH when it was asked, and the
    /// account's folder. The default account (`configDir` nil) runs with no CLAUDE_CONFIG_DIR at all, so it is
    /// Claude Code's own sign-in even when the daemon was started from a shell that set one.
    public static func environment(from inherited: [String: String], path: String?, configDir: URL?) -> [String: String] {
        var env = inherited
        for name in credentialOverrides { env[name] = nil }
        env["MAX_THINKING_TOKENS"] = "0"
        env["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] = "1"
        env["CLAUDE_CONFIG_DIR"] = configDir?.path
        if let path { env["PATH"] = path }
        return env
    }

    // MARK: - Reading the stream

    /// What one line of Claude Code's stream means to a turn.
    public enum Line: Equatable {
        case text(String)
        case toolCall(name: String, input: JSONValue)
        /// A rate_limit_event: the request's status and the windows it reported.
        case rateLimit(status: String?, fiveHour: Window?, sevenDay: Window?)
        /// The turn's result line: nil when it succeeded, else its error text.
        case result(error: String?)
        case other
    }

    /// Words come only from a stream event's text delta; tool calls from a whole assistant message's tool_use
    /// blocks (the deltas carry only fragments of the input); limits only from rate_limit_event. Thinking,
    /// tool-result, init and control lines are `other`.
    public static func read(_ line: String) -> [Line] {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return [.other] }
        switch o["type"] as? String {
        case "stream_event":
            guard let event = o["event"] as? [String: Any], event["type"] as? String == "content_block_delta",
                  let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String else { return [.other] }
            return [.text(text)]
        case "assistant":
            let content = (o["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            let calls = content.compactMap { block -> Line? in
                guard block["type"] as? String == "tool_use", let name = block["name"] as? String else { return nil }
                return .toolCall(name: name, input: JSONValue(any: block["input"] ?? NSNull()))
            }
            return calls.isEmpty ? [.other] : calls
        case "rate_limit_event":
            let info = o["rate_limit_info"] as? [String: Any] ?? [:]
            return [rateLimit(info)]
        case "result":
            guard o["is_error"] as? Bool == true else { return [.result(error: nil)] }
            return [.result(error: (o["result"] as? String) ?? (o["subtype"] as? String) ?? "error")]
        default:
            return [.other]
        }
    }

    /// A rate_limit_info: its unifiedWindows give both windows' utilization (a fraction, 0 to 1) and reset time.
    /// Without them, the one window named by rateLimitType, when it carries a utilization.
    static func rateLimit(_ info: [String: Any]) -> Line {
        func window(_ w: [String: Any]?) -> Window? {
            guard let w, let used = (w["utilization"] as? NSNumber)?.doubleValue else { return nil }
            return Window(usedPercent: (used * 1000).rounded() / 10, resetsAt: (w["resetsAt"] as? NSNumber)?.doubleValue)
        }
        let status = info["status"] as? String
        if let windows = info["unifiedWindows"] as? [String: Any] {
            return .rateLimit(status: status, fiveHour: window(windows["five_hour"] as? [String: Any]),
                              sevenDay: window(windows["seven_day"] as? [String: Any]))
        }
        let one = window(info)
        switch info["rateLimitType"] as? String {
        case "five_hour": return .rateLimit(status: status, fiveHour: one, sevenDay: nil)
        case "seven_day": return .rateLimit(status: status, fiveHour: nil, sevenDay: one)
        default: return .rateLimit(status: status, fiveHour: nil, sevenDay: nil)
        }
    }

    /// The line that interrupts the running turn, as Claude Code's stream-json input takes it.
    static func interruptLine() -> String {
        let o: [String: Any] = ["type": "control_request", "request_id": UUID().uuidString,
                                "request": ["subtype": "interrupt"]]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: o)) ?? Data(), as: UTF8.self)
    }

    /// One user message line.
    static func userLine(_ text: String) -> String {
        let o: [String: Any] = ["type": "user", "message": ["role": "user", "content": text]]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: o)) ?? Data(), as: UTF8.self)
    }
}

/// One running Claude Code: its input and its output lines.
final class ClaudeProcess: @unchecked Sendable {
    let lines: AsyncStream<String>
    private let input: AsyncStream<String>.Continuation
    private var process: Task<Void, Never>?
    private let ended = Guarded(false)

    /// How a process is stopped: asked to end, then killed after a second's grace.
    static var stopSequence: [TeardownStep] { [.gracefulShutDown(allowedDurationToNextStep: .seconds(1))] }

    init(claude: String, arguments: [String], environment: [String: String], folder: URL) {
        let (lines, output) = AsyncStream.makeStream(of: String.self)
        let (toWrite, input) = AsyncStream.makeStream(of: String.self)
        self.lines = lines
        self.input = input
        let ended = self.ended
        process = Task.detached {
            defer { ended.with { $0 = true }; output.finish() }
            guard let stdin = try? AgentInput() else { return }
            defer { stdin.close() }
            var options = PlatformOptions()
            // Cancelling this task runs the stop sequence: terminate, then kill after the grace period.
            options.teardownSequence = ClaudeProcess.stopSequence
            _ = try? await Subprocess.run(
                .path(FilePath(claude)), arguments: Arguments(arguments),
                environment: .custom(ClaudeCode.keyed(environment)),
                workingDirectory: FilePath(folder.path), platformOptions: options,
                input: .fileDescriptor(stdin.readEnd, closeAfterSpawningProcess: true), output: .sequence, error: .discarded
            ) { execution in
                async let written: Void = stdin.write(toWrite, orStop: {
                    await execution.teardown(using: ClaudeProcess.stopSequence)
                })
                // One JSON object per line; only a line feed ends one (a reply's text may hold other line breaks).
                let stdout = execution.standardOutput.strings(separatedBy: .unicodeScalarSequence(["\n"]), bufferingPolicy: .unbounded)
                do {
                    for try await line in stdout { output.yield(line) }
                } catch {}
                input.finish()
                await written
            }
        }
    }

    var hasEnded: Bool { ended.with { $0 } }

    func write(_ line: String) { input.yield(line) }

    /// Stops Claude Code, and with it the MCP servers it started.
    func stop() {
        input.finish()
        process?.cancel()
    }
}

/// A value shared between tasks, behind a lock.
final class Guarded<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func with<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}
