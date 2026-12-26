import AgentLink
import AgentLinkSettings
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
    /// Signed in other than to a ChatGPT plan through OpenAI's own servers (an API key, another model provider or
    /// another OpenAI or ChatGPT address configured, or a config Codex did not give): agent-link runs Codex only on
    /// the person's plan.
    case notPlan
    /// An extra account's folder that agent-link cannot vouch for: a link, outside its accounts folder, or a config
    /// that keeps the sign-in other than in a file there. It is left as it is.
    case unsafeHome
    case ready

    /// As accounts lists it.
    public var wire: String {
        switch self {
        case .notFound: return "not_found"
        case .tooOld: return "too_old"
        case .signedOut, .signInAgain: return "signed_out"
        case .notPlan: return "not_plan"
        case .unsafeHome: return "unsafe_home"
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
        case .notPlan where account == Account.codexName:
            return "Sign in to Codex with ChatGPT and use OpenAI's own servers; agent-link uses Codex only on a ChatGPT plan"
        case .notPlan:
            return "Sign in again with agent-link connect codex \(account) and use OpenAI's own servers; agent-link uses Codex only on a ChatGPT plan"
        case .unsafeHome: return "\(account)'s folder is not one agent-link made; move it away by hand, then connect \(account) again"
        case .ready: return nil
        }
    }
}

public enum Codex {
    /// The version whose app-server protocol this adapter was built and checked against; an older one is too old.
    public static let minimumVersion = [0, 177, 4]

    /// Not found with no `codex`; too old below `minimumVersion`; for an extra account (`home` set), unsafe when its
    /// folder is a link or outside `root`, or its config keeps the sign-in other than in a file there; then what
    /// the app-server's own typed account/read and config/read say (`inspect`). `home` nil is the account named
    /// codex, Codex's own ~/.codex. `refresh` asks Codex to refresh the sign-in first, which proves it works.
    static func status(codex: String?, home: URL?, root: URL, path: String? = nil, inherited: [String: String],
                       run: ClaudeCode.Run, answerBound: Duration, refresh: Bool = false) async -> CodexStatus {
        let env = environment(from: inherited, path: path, home: home)
        if let problem = await versionProblem(codex: codex, environment: env, run: run) { return problem }
        guard let codex else { return .notFound }
        if let home {
            if homeProblem(home, root: root) != nil { return .unsafeHome }
            guard (try? Folders.exists(home)) == true else { return .signedOut }
        }
        let server = CodexAppServer(codex: codex, environment: env, folder: URL(fileURLWithPath: NSTemporaryDirectory()),
                                    answerBound: answerBound)
        defer { server.stop() }
        guard (try? await server.initialize()) != nil,
              let found = try? await inspect(server, cwd: nil, refresh: refresh) else { return .signedOut }
        let status = found.status(extraHome: home != nil)
        // Codex answers a refresh with the identity it already had, even when the refresh failed; reading the
        // limits needs the sign-in to work, so only that read shows the refresh worked.
        if refresh, status == .ready, (try? await server.request("account/rateLimits/read", .null)) == nil { return .signedOut }
        return status
    }

    /// notFound with no `codex` or one that does not run, tooOld below `minimumVersion`, else nil.
    static func versionProblem(codex: String?, environment env: [String: String], run: ClaudeCode.Run) async -> CodexStatus? {
        guard let codex, let version = await run(codex, ["--version"], env), version.status == 0 else { return .notFound }
        return isBelowMinimum(version.output) ? .tooOld : nil
    }

    /// What Codex says of an account, from typed fields only.
    struct Inspection {
        /// account/read's account.type: chatgpt, apiKey and so on; nil when signed out.
        let accountType: String?
        /// config/read's config; nil when Codex gave none.
        let config: [String: JSONValue]?

        /// Settings that send Codex's model or account traffic somewhere: the provider (nil is OpenAI), and the
        /// addresses Codex's built-in OpenAI provider and its ChatGPT sign-in use when set.
        static let destinations = ["model_provider", "openai_base_url", "chatgpt_base_url"]

        /// A setting as the thread uses it: the selected profile's own value first, as Codex reads profiles.
        func setting(_ key: String) -> JSONValue? {
            let chosen = config?["profile"]?.string.flatMap { config?["profiles"]?[$0]?[key] }
            return [chosen, config?[key]].compactMap { $0 }.first { $0 != .null }
        }

        /// The config sends the model's and the account's traffic only to OpenAI's own servers. Codex always
        /// reports its ChatGPT address, so OpenAI's own counts as unset.
        var throughOpenAI: Bool {
            let provider = setting("model_provider")
            let chatGPT = setting("chatgpt_base_url")
            return config != nil && (provider == nil || provider?.string == "openai")
                && setting("openai_base_url") == nil
                && (chatGPT == nil || chatGPT?.string.map(Self.openAIChatGPT.contains) == true)
        }

        /// Codex's own ChatGPT address, as codex-cli 0.177.4 reports it when none is configured.
        static let openAIChatGPT: Set = ["https://chatgpt.com/backend-api/", "https://chatgpt.com/backend-api"]

        func status(extraHome: Bool) -> CodexStatus {
            if extraHome, setting("cli_auth_credentials_store")?.string != "file" { return .unsafeHome }
            guard throughOpenAI else { return .notPlan }
            guard let accountType else { return .signedOut }
            return accountType == "chatgpt" ? .ready : .notPlan
        }

        /// The names of the MCP servers the config names; nil when it names them in a form that cannot be read.
        var configuredServers: [String]? {
            guard let servers = config?["mcp_servers"], servers != .null else { return [] }
            return servers.objectValue.map { Array($0.keys) }
        }
    }

    /// Reads the effective config as seen from `cwd` (its project layers included), then the account. The account is
    /// not read under a config that sends its traffic elsewhere: reading it can reach the ChatGPT address.
    static func inspect(_ server: CodexAppServer, cwd: URL?, refresh: Bool = false) async throws -> Inspection {
        let read = try await server.request("config/read", .object(cwd.map { ["cwd": .string($0.path)] } ?? [:]))
        let configOnly = Inspection(accountType: nil, config: read["config"]?.objectValue)
        guard configOnly.throughOpenAI else { return configOnly }
        let account = try await server.request("account/read", .object(["refreshToken": .bool(refresh)]))
        return Inspection(accountType: account["account"]?["type"]?.string, config: configOnly.config)
    }

    /// Why an extra account's folder is not agent-link's own, or nil. Codex follows links, its sign-in file's too
    /// when it saves one, so a link anywhere from agent-link's accounts folder down to that file could reach another
    /// home's sign-in; a second name for its sign-in or config file (a hard link) shares it with another place too;
    /// and the folder's real place must be directly in `root`. A folder not there yet has no problem.
    static func homeProblem(_ home: URL, root: URL) -> String? {
        let places = [(root.deletingLastPathComponent(), "agent-link's accounts folder is a link"),
                      (root, "agent-link's Codex accounts folder is a link"), (home, "it is a link"),
                      (home.appendingPathComponent("auth.json"), "its sign-in file is a link"),
                      (home.appendingPathComponent("config.toml"), "its config file is a link")]
        for (place, why) in places
        where (try? place.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
            return why
        }
        for (file, why) in [("auth.json", "its sign-in file has another name elsewhere"),
                            ("config.toml", "its config file has another name elsewhere")] {
            let names = (try? FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(file).path))?[.referenceCount]
            if let names = names as? Int, names > 1 { return why }
        }
        let real = home.resolvingSymlinksInPath().deletingLastPathComponent().standardizedFileURL.path
        guard real == root.resolvingSymlinksInPath().standardizedFileURL.path else { return "it is not in agent-link's accounts folder" }
        return nil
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

    /// What an extra account's folder starts with: its sign-in kept in a file in that folder, so the sign-in lives
    /// and goes with the folder, signing out can be confirmed by the file being gone, and a new sign-in gives the
    /// file a new date.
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
    /// Refused: an app's server named as one the account's config already names, since overrides merge into that
    /// server's settings and its other settings (environment, headers) would go with the app's; and any server
    /// name a dotted path cannot hold, since Codex splits the path at every dot and the override would reach
    /// another server, or none.
    static func configOverrides(mcpServers: [String: JSONValue]?, allowedTools: [String]?, effort: String?,
                                configuredServers: [String]) throws -> [String: JSONValue] {
        var config = toolsOff
        let servers = mcpServers ?? [:]
        if let clash = configuredServers.filter({ servers[$0] != nil }).sorted().first {
            throw CodexServersRefused("The account's Codex config already has an MCP server named \(clash); give the app's server another name.")
        }
        if let bad = servers.keys.filter({ !isPlainName($0) }).sorted().first {
            throw CodexServersRefused("Codex cannot take an MCP server named \(bad); use letters, digits, - and _ only.")
        }
        if let bad = configuredServers.filter({ !isPlainName($0) }).sorted().first {
            throw CodexServersRefused("The account's Codex config has an MCP server named \(bad), which agent-link cannot turn off; rename it there.")
        }
        for (name, value) in servers {
            config["mcp_servers.\(name)"] = .object(mcpServer(value, name: name, allowedTools: allowedTools))
        }
        for name in configuredServers {
            config["mcp_servers.\(name).enabled"] = .bool(false)
        }
        if let effort { config["model_reasoning_effort"] = .string(effort) }
        return config
    }

    /// A name a dotted override path holds as one key.
    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }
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

    /// Codex's own tool items (codex-cli 0.177.4's ThreadItem kinds that act). Its tools are off, so none should start;
    /// one that does shows as a tool_call named codex:<kind>, with nothing of what it did.
    static let nativeTools: Set<String> = ["commandExecution", "fileChange", "webSearch", "imageView", "imageGeneration",
                                           "dynamicToolCall", "collabAgentToolCall"]

    /// Words come only from item/agentMessage/delta; tool calls from an item as it starts; limits from
    /// account/rateLimits/updated; a turn's end from turn/completed. Lines of another thread are `other`.
    static func read(_ message: JSONValue, thread: String?) -> Line {
        guard let method = message["method"]?.string, let params = message["params"] else { return .other }
        if let thread, let of = params["threadId"]?.string, of != thread { return .other }
        switch method {
        case "item/agentMessage/delta":
            guard let turn = params["turnId"]?.string, let delta = params["delta"]?.string else { return .other }
            return .text(turn: turn, delta)
        case "item/started":
            guard let turn = params["turnId"]?.string, let item = params["item"], let type = item["type"]?.string else { return .other }
            if nativeTools.contains(type) { return .toolCall(turn: turn, name: "codex:" + type, input: .null) }
            guard type == "mcpToolCall", let server = item["server"]?.string, let tool = item["tool"]?.string else { return .other }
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
    /// and its status: rejected when Codex says its limit is reached or ordinary usage is not allowed, allowed only
    /// when it says ordinary usage is allowed, and nil (the last status stands) when a reading says neither, as
    /// the updates during a turn do.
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
            : (ordinaryUsageAllowed == true ? "allowed" : nil)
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

/// The app-server did not answer within the bound.
struct CodexTimedOut: Error, CustomStringConvertible {
    let method: String
    var description: String { "Codex did not answer \(method) in time." }
}

/// The MCP servers cannot be set up as the session needs: only the app's on, and only with their own settings.
struct CodexServersRefused: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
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
        /// Requests sent or about to be, not yet answered or given up.
        var open: Set<Int> = []
        /// Requests given up (cancelled or timed out) before they were waited on, with why.
        var abandoned: [Int: Error] = [:]
        var ended = false
    }

    private let state = Guarded(State())
    /// How long a request waits for its answer: a silent app-server never holds a caller, or an account's gate.
    let answerBound: Duration

    init(codex: String, environment: [String: String], folder: URL, answerBound: Duration = .seconds(60)) {
        self.answerBound = answerBound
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
            guard let stdin = try? AgentInput() else { return }
            defer { stdin.close() }
            var options = PlatformOptions()
            options.teardownSequence = ClaudeProcess.stopSequence
            _ = try? await Subprocess.run(
                .path(FilePath(codex)), arguments: ["app-server"],
                environment: .custom(ClaudeCode.keyed(environment)),
                workingDirectory: FilePath(folder.path), platformOptions: options,
                input: .fileDescriptor(stdin.readEnd, closeAfterSpawningProcess: true), output: .sequence, error: .discarded
            ) { execution in
                async let written: Void = stdin.write(toWrite, orStop: {
                    await execution.teardown(using: ClaudeProcess.stopSequence)
                })
                let stdout = execution.standardOutput.strings(separatedBy: .unicodeScalarSequence(["\n"]), bufferingPolicy: .unbounded)
                do {
                    for try await line in stdout {
                        guard let message = JSONValue.parse(line) else { continue }
                        if message["method"] == nil, let id = message["id"]?.number {
                            let w = state.with { s in
                                s.open.remove(Int(id))
                                return s.waiting.removeValue(forKey: Int(id))
                            }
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
    /// ended first, CodexTimedOut past `answerBound`, and CancellationError when the caller was cancelled.
    func request(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        let id = state.with { s -> Int in
            s.next += 1
            s.open.insert(s.next)
            return s.next
        }
        let bound = answerBound
        // An app-server that leaves a request unanswered is stopped, so whatever it holds (a turn, MCP servers) ends.
        let timer = Task { [weak self] in
            try await Task.sleep(for: bound)
            self?.abandon(id, CodexTimedOut(method: method))
            self?.stop()
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSONValue, Error>) in
                let refusal = state.with { s -> Error? in
                    if let why = s.abandoned.removeValue(forKey: id) { return why }
                    if s.ended { return CodexEnded() }
                    s.waiting[id] = c
                    return nil
                }
                if let refusal { return c.resume(throwing: refusal) }
                input.yield(JSONValue.object(["id": .number(Double(id)), "method": .string(method), "params": params]).jsonText)
            }
        } onCancel: {
            abandon(id, CancellationError())
        }
    }

    /// Gives up on a request: its waiter, if any, gets `why` once; a waiter not there yet gets it on arrival.
    private func abandon(_ id: Int, _ why: Error) {
        let waiter = state.with { s -> CheckedContinuation<JSONValue, Error>? in
            guard s.open.remove(id) != nil else { return nil }
            if let w = s.waiting.removeValue(forKey: id) { return w }
            s.abandoned[id] = why
            return nil
        }
        waiter?.resume(throwing: why)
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
