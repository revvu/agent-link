import Foundation

// The wire format, one home for both sides: docs/protocol.md describes it in words, these types are what the daemon
// and every Swift client encode. One JSON object per line, each way; a request carries an id, and every event that
// answers it carries the same id, so one connection can run several calls at once.

/// Any JSON value: the MCP server table an app hands over, and a tool call's input, pass through untouched.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    /// From JSONSerialization's output (NSNumber booleans are told apart from numbers by their type id).
    public init(any value: Any) {
        switch value {
        case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): self = .bool(n.boolValue)
        case let n as NSNumber: self = .number(n.doubleValue)
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map(JSONValue.init(any:)))
        case let o as [String: Any]: self = .object(o.mapValues(JSONValue.init(any:)))
        default: self = .null
        }
    }

    /// The compact JSON text of this value.
    public var jsonText: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }
}

/// The calls, as their names travel.
public enum Call: String, Codable, Sendable, CaseIterable {
    case accounts, connect, remove, usage, open, send, steer, stop, close, run
}

/// One request line. Fields a call does not use stay nil and are left out of the line.
public struct Request: Codable, Equatable, Sendable {
    public var id: String
    public var call: Call
    /// connect, remove, open, run: which account. On open and run without it, the session runs on the provider's own
    /// sign-in. With switching on, the router picks one of the provider's accounts, and a named one wins while it is
    /// healthy.
    public var account: String?
    /// connect: "claude", "codex" or "api". open, run: "claude" or "codex", the provider whose account the session
    /// runs on when none is named; claude when neither is given.
    public var provider: String?
    /// connect with provider api: the server's base URL, for example https://openrouter.ai/api/v1.
    public var baseURL: String?
    /// connect with provider api: the key, saved in the login Keychain and never written to a file.
    public var key: String?
    /// open, run: the model's full id.
    public var model: String?
    public var system: String?
    /// open, run: Claude Code's mcpServers table, as `--mcp-config` takes it; for Codex it is turned into Codex's own
    /// mcp_servers table.
    public var mcpServers: [String: JSONValue]?
    public var allowedTools: [String]?
    /// open, run: the folder the agent works in; a fresh empty folder when nil.
    public var cwd: String?
    /// open, run: Claude Code's --effort (low, medium, high), or Codex's reasoning effort; the agent's own default
    /// when nil.
    public var effort: String?
    /// send, steer, stop, close.
    public var sessionId: String?
    /// send, steer, run.
    public var text: String?

    public init(id: String, call: Call, account: String? = nil, provider: String? = nil, baseURL: String? = nil,
                key: String? = nil, model: String? = nil, system: String? = nil,
                mcpServers: [String: JSONValue]? = nil, allowedTools: [String]? = nil, cwd: String? = nil,
                effort: String? = nil, sessionId: String? = nil, text: String? = nil) {
        self.id = id; self.call = call; self.account = account; self.provider = provider; self.baseURL = baseURL
        self.key = key; self.model = model; self.system = system; self.mcpServers = mcpServers
        self.allowedTools = allowedTools; self.cwd = cwd; self.effort = effort; self.sessionId = sessionId
        self.text = text
    }
}

/// One account as `accounts` lists it.
public struct AccountInfo: Codable, Equatable, Sendable {
    public var name: String
    public var provider: String
    /// ready, signed_out, not_found or too_old for Claude and Codex, and for Codex also not_plan and unsafe_home;
    /// ready, no_key, not_https or keychain_error for API.
    public var status: String
    /// What to do when not ready, as one line ("Sign in to Claude Code"); nil when ready.
    public var setup: String?
    public var baseURL: String?

    public init(name: String, provider: String, status: String, setup: String? = nil, baseURL: String? = nil) {
        self.name = name; self.provider = provider; self.status = status; self.setup = setup; self.baseURL = baseURL
    }
}

/// One rate-limit window: how much of it is used and when it starts afresh.
public struct Window: Codable, Equatable, Sendable {
    /// Percent used, 0 to 100.
    public var usedPercent: Double
    /// Unix seconds.
    public var resetsAt: Double?
    public init(usedPercent: Double, resetsAt: Double?) { self.usedPercent = usedPercent; self.resetsAt = resetsAt }
}

/// One account's limits as its agent last reported them (Claude Code's rate_limit_event, Codex's rate limits);
/// windows nil until they were reported.
public struct Usage: Codable, Equatable, Sendable {
    public var account: String
    public var provider: String
    /// allowed, allowed_warning or rejected, as the provider said it; nil when unknown.
    public var status: String?
    public var fiveHour: Window?
    public var sevenDay: Window?
    /// Unix seconds when these were read.
    public var readAt: Double?
    /// Unix seconds when the provider last said rejected; nil once it says otherwise.
    public var rejectedAt: Double?

    public init(account: String, provider: String, status: String? = nil, fiveHour: Window? = nil,
                sevenDay: Window? = nil, readAt: Double? = nil, rejectedAt: Double? = nil) {
        self.account = account; self.provider = provider; self.status = status; self.fiveHour = fiveHour
        self.sevenDay = sevenDay; self.readAt = readAt; self.rejectedAt = rejectedAt
    }
}

/// The event kinds, as their names travel.
public enum EventKind: String, Codable, Sendable {
    /// open: the session is running; carries sessionId.
    case opened
    case text
    case toolCall = "tool_call"
    case usage
    /// The reply ended early; reason says why (stopped, limit, exited).
    case cutOff = "cut_off"
    /// connect codex: open this address in a browser to sign in.
    case openURL = "open_url"
    /// connect claude: the person runs this command in a terminal to sign in.
    case runCommand = "run_command"
    case accounts
    /// The call ended. Always the last event of a call that did not fail.
    case done
    /// The call failed; code and message say why. Always the last event of a call that failed.
    case error
}

/// One event line.
public struct Event: Codable, Equatable, Sendable {
    public var id: String
    public var event: EventKind
    public var sessionId: String?
    public var text: String?
    /// tool_call: the tool's name and its input.
    public var name: String?
    public var input: JSONValue?
    public var url: String?
    /// run_command: the shell command, as it is typed.
    public var command: String?
    public var accounts: [AccountInfo]?
    /// accounts: whether switching between accounts is on for this Mac.
    public var switching: Bool?
    /// usage: from a turn, one account; from the usage call, every account.
    public var usage: [Usage]?
    /// cut_off: stopped, limit or exited.
    public var reason: String?
    /// opened: the account the session runs on.
    public var account: String?
    /// cut_off with reason limit: the account the session moved to for its next turn, when switching is on and
    /// another of the same provider had room; nil when it stays where it is.
    public var movedTo: String?
    /// error: a stable code (see docs/protocol.md).
    public var code: String?
    /// error: the sentence saying why; done after connect: a note, when there is one.
    public var message: String?

    public init(id: String, event: EventKind, sessionId: String? = nil, text: String? = nil, name: String? = nil,
                input: JSONValue? = nil, url: String? = nil, command: String? = nil, accounts: [AccountInfo]? = nil,
                switching: Bool? = nil, usage: [Usage]? = nil, reason: String? = nil, account: String? = nil, movedTo: String? = nil, code: String? = nil,
                message: String? = nil) {
        self.id = id; self.event = event; self.sessionId = sessionId; self.text = text; self.name = name
        self.input = input; self.url = url; self.command = command; self.accounts = accounts
        self.switching = switching; self.usage = usage; self.reason = reason
        self.account = account; self.movedTo = movedTo; self.code = code; self.message = message
    }

    public static func error(_ id: String, _ code: ErrorCode, _ message: String) -> Event {
        Event(id: id, event: .error, code: code.rawValue, message: message)
    }

    /// done or error: nothing more comes for this id.
    public var ends: Bool { event == .done || event == .error }
}

/// Error codes a client can act on without reading the sentence.
public enum ErrorCode: String, Codable, Sendable {
    case badRequest = "bad_request"
    case unknownAccount = "unknown_account"
    case unknownSession = "unknown_session"
    case notReady = "not_ready"
    case noKey = "no_key"
    case busy
    case noTurn = "no_turn"
    case refused
    case failed
}

/// One line of the wire: compact JSON with no line break inside (JSONEncoder escapes them in strings).
public enum Wire {
    /// Throws when the value cannot be JSON, for example a number that is not finite.
    public static func line<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    public static func decode<T: Decodable>(_ type: T.Type, _ line: Data) throws -> T {
        try JSONDecoder().decode(type, from: line)
    }

    /// The id of a line that is JSON but not the type expected, so its call can still be ended.
    public static func id(of line: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: line) as? [String: Any])?["id"] as? String
    }
}

/// One connected socket, shared by its reader and its writers. Whole lines are written one at a time under the
/// write lock, so none lands half-interleaved. The descriptor is closed only holding the write lock too, so no
/// write reaches a number the system has since given to another file. Shutdown takes only the short lifetime
/// lock, so it can wake a writer blocked on a peer that stopped reading.
public final class SocketLine: @unchecked Sendable {
    public let fd: Int32
    private let writing = NSLock()
    private let lifetime = NSLock()
    private var closed = false

    public init(fd: Int32) { self.fd = fd }

    /// Writes one whole line; false when the socket is closed or the write failed. A line cut part way cannot be
    /// finished or taken back, so the socket is shut down then and the peer sees the connection end.
    @discardableResult
    public func write(_ data: Data) -> Bool {
        writing.withLock {
            guard lifetime.withLock({ !closed }) else { return false }
            return data.withUnsafeBytes { raw -> Bool in
                var offset = 0
                while offset < raw.count {
                    // MSG_NOSIGNAL on each send, not SO_NOSIGPIPE once on the socket: macOS refuses that option
                    // (EINVAL) when the other end has already closed, and SIGPIPE would then end the process.
                    let n = Darwin.send(fd, raw.baseAddress! + offset, raw.count - offset, MSG_NOSIGNAL)
                    if n < 0, errno == EINTR { continue }
                    if n <= 0 {
                        if offset > 0 { shutdown() }
                        return false
                    }
                    offset += n
                }
                return true
            }
        }
    }

    /// Ends both directions, which wakes a reader or writer blocked on this socket; the descriptor stays open.
    public func shutdown() {
        lifetime.withLock { if !closed { _ = Darwin.shutdown(fd, SHUT_RDWR) } }
    }

    /// Closes the descriptor once, after any write in progress has given up; later writes are refused.
    public func close() {
        shutdown()
        writing.withLock {
            lifetime.withLock {
                guard !closed else { return }
                closed = true
                Darwin.close(fd)
            }
        }
    }
}

/// Where agent-link keeps its socket and folders: AGENT_LINK_HOME when set (tests and checks use a scratch one),
/// else ~/Library/Application Support/agent-link.
public enum AgentLinkHome {
    public static func url(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let home = environment["AGENT_LINK_HOME"], !home.isEmpty { return URL(fileURLWithPath: home) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("agent-link")
    }

    public static func socket(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        url(environment: environment).appendingPathComponent("agent-link.sock")
    }
}
