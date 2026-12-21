import AgentLink
import Foundation
import Subprocess
import System

// Codex through its app-server: one `codex app-server` per session, JSON-RPC over its standard input and output.
// The methods used, and the fields read, are those of the protocol codex-cli 0.177.4 generates
// (`codex app-server generate-json-schema`); every decision is taken from a typed field, never from a message's
// words.

/// Whether Codex can answer for an account.
public enum CodexStatus: Equatable, Sendable {
    case notFound, tooOld, signedOut
    /// Signed in, but its last turn was refused for a sign-in Codex could not refresh: it needs a fresh sign-in.
    case signInAgain
    case ready

    /// As accounts lists it.
    public var wire: String {
        switch self {
        case .notFound: return "not_found"
        case .tooOld: return "too_old"
        case .signedOut, .signInAgain: return "signed_out"
        case .ready: return "ready"
        }
    }

    /// What to do, as one line; nil when ready.
    public func setupLine(account: String) -> String? {
        switch self {
        case .notFound: return "Install Codex"
        case .tooOld: return "Update Codex"
        case .signedOut where account == Account.codexName: return "Sign in to Codex"
        case .signedOut: return "Sign in with agent-link connect codex \(account)"
        case .signInAgain where account == Account.codexName: return "Sign in to Codex again"
        case .signInAgain: return "Sign in again with agent-link connect codex \(account)"
        case .ready: return nil
        }
    }
}

public enum Codex {
    /// The version whose app-server protocol this adapter was built and checked against; an older one is too old.
    public static let minimumVersion = [0, 177, 4]

    /// Not found with no `codex`; too old below `minimumVersion`; signed out when `codex login status` fails, which
    /// reads only the account's own saved sign-in and sends nothing. `home` nil is the account named codex, Codex's
    /// own ~/.codex.
    public static func status(codex: String?, home: URL?, path: String? = nil,
                              inherited: [String: String] = ProcessInfo.processInfo.environment,
                              run: ClaudeCode.Run = ClaudeCode.run) async -> CodexStatus {
        let env = environment(from: inherited, path: path, home: home)
        guard let codex, let version = await run(codex, ["--version"], env), version.status == 0 else { return .notFound }
        if isBelowMinimum(version.output) { return .tooOld }
        guard let login = await run(codex, ["login", "status"], env), login.status == 0 else { return .signedOut }
        return .ready
    }

    /// `codex --version` prints "codex-cli 0.177.4".
    static func isBelowMinimum(_ printed: String) -> Bool {
        let word = printed.split(whereSeparator: \.isWhitespace).first { $0.first?.isNumber == true } ?? ""
        let numbers = word.split(separator: ".").map { Int($0) }
        guard numbers.count == minimumVersion.count, !numbers.contains(nil) else { return false }
        return numbers.compactMap { $0 }.lexicographicallyPrecedes(minimumVersion)
    }

    /// Variables that would make Codex use a key, token, server or sign-in other than the account's own: the plan
    /// pays, never a key it finds.
    public static let credentialOverrides = [
        "OPENAI_API_KEY", "OPENAI_BASE_URL", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN", "CODEX_AUTH", "CODEX_AUTHAPI_BASE_URL",
        "CODEX_REFRESH_TOKEN_URL_OVERRIDE", "CODEX_APP_SERVER_LOGIN_CLIENT_ID", "CODEX_APP_SERVER_LOGIN_ISSUER",
        "OPENAI_IDENTITY_TOKEN_FILE", "OPENAI_IDENTITY_TOKEN_SOURCE", "CODEX_SQLITE_HOME", "CODEX_THREAD_ID",
        "CODEX_SESSION_ID",
    ]

    /// The environment of every Codex the daemon starts: none of the credential overrides, the login shell's PATH
    /// when it was asked, and the account's folder as CODEX_HOME. The account named codex runs with no CODEX_HOME at
    /// all, so it is Codex's own ~/.codex even when the daemon was started from a shell that set one.
    public static func environment(from inherited: [String: String], path: String?, home: URL?) -> [String: String] {
        var env = inherited
        for name in credentialOverrides { env[name] = nil }
        env["CODEX_HOME"] = home?.path
        if let path { env["PATH"] = path }
        return env
    }

    /// The file a Codex home keeps its sign-in in when it keeps it in a file, as agent-link's own accounts do. Its
    /// date, never its contents, tells a fresh sign-in from the one that was refused.
    static func authFile(home: URL?, inherited: [String: String]) -> URL {
        let folder = home ?? URL(fileURLWithPath: inherited["HOME"] ?? NSHomeDirectory()).appendingPathComponent(".codex")
        return folder.appendingPathComponent("auth.json")
    }

    /// What an extra account's folder starts with: its sign-in kept in a file in that folder, never in the login
    /// Keychain, where every account's would share one item.
    static let accountConfig = "cli_auth_credentials_store = \"file\"\n"

    // MARK: - A session's settings

    /// Codex's own tools and extras, all off, so the model has only the MCP servers the app names. The same set
    /// Codex itself turns off for a thread of its own that must not act.
    static let toolsOff: [String: JSONValue] = [
        "features.shell_tool": .bool(false), "features.unified_exec": .bool(false), "features.view_image": .bool(false),
        "features.apps": .bool(false), "features.plugins": .bool(false), "features.image_generation": .bool(false),
        "features.multi_agent": .bool(false), "features.multi_agent_v2": .bool(false), "features.memories": .bool(false),
        "features.hooks": .bool(false), "features.browser_use": .bool(false), "features.computer_use": .bool(false),
        "features.in_app_browser": .bool(false), "features.tool_suggest": .bool(false), "features.sleep_tool": .bool(false),
        "features.code_mode": .bool(false), "features.code_mode_only": .bool(false),
        "features.request_permissions_tool": .bool(false), "features.goals": .bool(false),
        "features.standalone_web_search": .bool(false), "features.shell_snapshot": .bool(false),
        "features.enable_fanout": .bool(false),
        "web_search": .string("disabled"),
        "tools.update_plan.enabled": .bool(false), "tools.experimental_request_user_input.enabled": .bool(false),
        "skills.include_instructions": .bool(false), "cloud.skills.enabled": .bool(false),
        "include_apps_instructions": .bool(false),
        // No project's AGENTS.md from the working folder.
        "project_doc_max_bytes": .number(0),
    ]

    /// The config overrides of a session's thread: Codex's own tools off; the app's MCP servers, each turned from
    /// Claude Code's mcpServers form into Codex's mcp_servers form, with only `allowedTools` enabled when given and
    /// every call approved up front; and every MCP server the account's own config names turned off. Override keys
    /// are dotted paths, so only these leaves change and the rest of the account's config stays as it is.
    static func configOverrides(mcpServers: [String: JSONValue]?, allowedTools: [String]?, effort: String?,
                                configuredServers: [String]) -> [String: JSONValue] {
        var config = toolsOff
        let servers = mcpServers ?? [:]
        for (name, value) in servers {
            config["mcp_servers.\(name)"] = .object(mcpServer(value, name: name, allowedTools: allowedTools))
        }
        for name in configuredServers where servers[name] == nil {
            config["mcp_servers.\(name).enabled"] = .bool(false)
        }
        if let effort { config["model_reasoning_effort"] = .string(effort) }
        return config
    }

    /// One MCP server in Codex's form. stdio: command, args, env, cwd; streamable HTTP: url and http_headers.
    static func mcpServer(_ value: JSONValue, name: String, allowedTools: [String]?) -> [String: JSONValue] {
        guard case .object(let o) = value else { return [:] }
        var out: [String: JSONValue] = ["default_tools_approval_mode": .string("approve")]
        if let command = o["command"] { out["command"] = command }
        if let args = o["args"] { out["args"] = args }
        if let env = o["env"] { out["env"] = env }
        if let cwd = o["cwd"] { out["cwd"] = cwd }
        if let url = o["url"] { out["url"] = url }
        if let headers = o["headers"] { out["http_headers"] = headers }
        // Claude Code names an MCP tool mcp__<server>__<tool>; an app's allowed list in that form says which of this
        // server's tools the model gets.
        if let allowedTools {
            let prefix = "mcp__\(name)__"
            out["enabled_tools"] = .array(allowedTools.filter { $0.hasPrefix(prefix) }.map { .string(String($0.dropFirst(prefix.count))) })
        }
        return out
    }

    /// Prior turns as raw Responses API messages, for thread/inject_items.
    static func historyItems(_ history: [HistoryEntry]) -> [JSONValue] {
        history.map { entry in
            .object(["type": .string("message"), "role": .string(entry.role.rawValue),
                     "content": .array([.object(["type": .string(entry.role == .user ? "input_text" : "output_text"),
                                                 "text": .string(entry.text)])])])
        }
    }

    // MARK: - Reading the app-server

    /// How a turn ended, from turn/completed's turn.status and turn.error.codexErrorInfo.
    enum Outcome: Equatable {
        case completed
        case interrupted
        /// The plan's usage limit: no room left on this account.
        case noHeadroom
        /// The sign-in was refused and could not be refreshed.
        case unauthorized
        case failed(String)
    }

    /// What one notification means to a turn.
    enum Line: Equatable {
        case text(turn: String, String)
        case toolCall(turn: String, name: String, input: JSONValue)
        case rateLimits(status: String?, fiveHour: Window?, sevenDay: Window?)
        case turnCompleted(turn: String, Outcome)
        case other
    }

    /// Words come only from item/agentMessage/delta; tool calls from an mcpToolCall item as it starts; limits from
    /// account/rateLimits/updated; a turn's end from turn/completed. Lines of another thread are `other`.
    static func read(_ message: JSONValue, thread: String?) -> Line {
        guard let method = message["method"]?.string, let params = message["params"] else { return .other }
        if let thread, let of = params["threadId"]?.string, of != thread { return .other }
        switch method {
        case "item/agentMessage/delta":
            guard let turn = params["turnId"]?.string, let delta = params["delta"]?.string else { return .other }
            return .text(turn: turn, delta)
        case "item/started":
            guard let turn = params["turnId"]?.string, let item = params["item"], item["type"]?.string == "mcpToolCall",
                  let server = item["server"]?.string, let tool = item["tool"]?.string else { return .other }
            return .toolCall(turn: turn, name: "mcp__\(server)__\(tool)", input: item["arguments"] ?? .null)
        case "account/rateLimits/updated":
            guard let snapshot = params["rateLimits"] else { return .other }
            let u = usage(snapshot, ordinaryUsageAllowed: nil)
            return .rateLimits(status: u.status, fiveHour: u.fiveHour, sevenDay: u.sevenDay)
        case "turn/completed":
            guard let turn = params["turn"], let id = turn["id"]?.string else { return .other }
            return .turnCompleted(turn: id, outcome(turn))
        default:
            return .other
        }
    }

    static func outcome(_ turn: JSONValue) -> Outcome {
        switch turn["status"]?.string {
        case "completed": return .completed
        case "interrupted": return .interrupted
        default:
            let error = turn["error"]
            // codexErrorInfo is a bare string for most kinds, and an object keyed by its kind for the rest.
            switch error?["codexErrorInfo"]?.string {
            case "usageLimitExceeded": return .noHeadroom
            case "unauthorized": return .unauthorized
            default: return .failed(error?["message"]?.string ?? "The Codex turn failed.")
            }
        }
    }

    /// A RateLimitSnapshot's windows by their length (300 minutes is the five-hour window, 10080 the seven-day one),
    /// and its status: rejected when Codex says its limit is reached or ordinary usage is not allowed, else allowed.
    static func usage(_ snapshot: JSONValue, ordinaryUsageAllowed: Bool?) -> (status: String?, fiveHour: Window?, sevenDay: Window?) {
        var five: Window?, seven: Window?
        for key in ["primary", "secondary"] {
            guard let w = snapshot[key], let used = w["usedPercent"]?.number else { continue }
            let window = Window(usedPercent: used, resetsAt: w["resetsAt"]?.number)
            switch w["windowDurationMins"]?.number {
            case 300: five = window
            case 10080: seven = window
            default: break
            }
        }
        let reached = snapshot["rateLimitReachedType"].map { $0 != .null } ?? false
        let status: String? = (reached || ordinaryUsageAllowed == false) ? "rejected"
            : (five == nil && seven == nil && ordinaryUsageAllowed == nil ? nil : "allowed")
        return (status, five, seven)
    }
}

/// One turn of a conversation as a session keeps it, to carry it to another account.
struct HistoryEntry: Equatable, Sendable {
    enum Role: String, Sendable { case user, assistant }
    let role: Role
    let text: String
}

extension JSONValue {
    subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }
    var string: String? { if case .string(let s) = self { return s }; return nil }
    var number: Double? { if case .number(let n) = self { return n }; return nil }
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    var objectValue: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }

    /// One JSON text, parsed; nil when it is not JSON.
    static func parse(_ text: String) -> JSONValue? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])).map(JSONValue.init(any:))
    }
}

/// A JSON-RPC error the app-server answered with.
struct CodexRPCError: Error, CustomStringConvertible {
    let code: Int
    let message: String
    var description: String { message }
}

/// The app-server ended before it answered.
struct CodexEnded: Error, CustomStringConvertible {
    var description: String { "Codex ended." }
}

/// One running `codex app-server`: requests out and their answers back by id, its notifications as a stream, and a
/// refusal for every request it makes of agent-link (approvals, questions), since nothing here asks a person.
final class CodexAppServer: @unchecked Sendable {
    let notifications: AsyncStream<JSONValue>
    private let input: AsyncStream<String>.Continuation
    private var process: Task<Void, Never>?

    private struct State {
        var next = 0
        var waiting: [Int: CheckedContinuation<JSONValue, Error>] = [:]
        var ended = false
    }

    private let state = Guarded(State())

    init(codex: String, environment: [String: String], folder: URL) {
        let (notifications, out) = AsyncStream.makeStream(of: JSONValue.self)
        let (toWrite, input) = AsyncStream.makeStream(of: String.self)
        self.notifications = notifications
        self.input = input
        let state = self.state
        process = Task.detached {
            defer {
                let waiting = state.with { s -> [CheckedContinuation<JSONValue, Error>] in
                    s.ended = true
                    defer { s.waiting = [:] }
                    return Array(s.waiting.values)
                }
                for w in waiting { w.resume(throwing: CodexEnded()) }
                out.finish()
            }
            var options = PlatformOptions()
            options.teardownSequence = ClaudeProcess.stopSequence
            _ = try? await Subprocess.run(
                .path(FilePath(codex)), arguments: ["app-server"],
                environment: .custom(ClaudeCode.keyed(environment)),
                workingDirectory: FilePath(folder.path), platformOptions: options,
                input: .inputWriter, output: .sequence, error: .discarded
            ) { execution in
                let writer = execution.standardInputWriter
                async let written: Void = {
                    for await line in toWrite { _ = try? await writer.write(line + "\n") }
                    try? await writer.finish()
                }()
                let stdout = execution.standardOutput.strings(separatedBy: .unicodeScalarSequence(["\n"]), bufferingPolicy: .unbounded)
                do {
                    for try await line in stdout {
                        guard let message = JSONValue.parse(line) else { continue }
                        if message["method"] == nil, let id = message["id"]?.number {
                            let w = state.with { $0.waiting.removeValue(forKey: Int(id)) }
                            if let error = message["error"] {
                                w?.resume(throwing: CodexRPCError(code: Int(error["code"]?.number ?? 0),
                                                                  message: error["message"]?.string ?? "Codex refused the request."))
                            } else {
                                w?.resume(returning: message["result"] ?? .null)
                            }
                        } else if message["method"] != nil, let id = message["id"] {
                            input.yield(Self.refusal(of: message, id: id))
                        } else {
                            out.yield(message)
                        }
                    }
                } catch {}
                input.finish()
                await written
            }
        }
    }

    /// The answer to a request the app-server makes: no to every approval and question, and an error for any other.
    static func refusal(of message: JSONValue, id: JSONValue) -> String {
        let result: JSONValue?
        switch message["method"]?.string {
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
            result = .object(["decision": .string("decline")])
        case "execCommandApproval", "applyPatchApproval":
            result = .object(["decision": .object(["denied": .object(["rejection": .string("agent-link runs no commands.")])])])
        case "item/tool/requestUserInput":
            result = .object(["answers": .object([:])])
        case "mcpServer/elicitation/request":
            result = .object(["action": .string("decline"), "content": .null, "_meta": .null])
        default:
            result = nil
        }
        if let result { return JSONValue.object(["id": id, "result": result]).jsonText }
        return JSONValue.object(["id": id, "error": .object(["code": .number(-32601),
                                                             "message": .string("agent-link does not answer this request.")])]).jsonText
    }

    var hasEnded: Bool { state.with { $0.ended } }

    /// Sends one request and waits for its answer; throws CodexRPCError when refused, CodexEnded when the process
    /// ended first.
    func request(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSONValue, Error>) in
            let id = state.with { s -> Int? in
                guard !s.ended else { return nil }
                s.next += 1
                s.waiting[s.next] = c
                return s.next
            }
            guard let id else { return c.resume(throwing: CodexEnded()) }
            input.yield(JSONValue.object(["id": .number(Double(id)), "method": .string(method), "params": params]).jsonText)
        }
    }

    func notify(_ method: String) {
        input.yield(JSONValue.object(["method": .string(method)]).jsonText)
    }

    /// The handshake every connection starts with.
    func initialize() async throws {
        _ = try await request("initialize", .object([
            "clientInfo": .object(["name": .string("agent-link"), "title": .null, "version": .string("1")]),
            "capabilities": .object(["experimentalApi": .bool(false), "requestAttestation": .bool(false)]),
        ]))
        notify("initialized")
    }

    /// Stops the app-server, and with it the MCP servers it started.
    func stop() {
        input.finish()
        process?.cancel()
    }

    /// Returns once the process has ended.
    func wait() async { await process?.value }
}
