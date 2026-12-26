import Foundation

/// Why a client call failed.
public struct AgentLinkError: Error, Equatable, CustomStringConvertible, Sendable {
    /// An ErrorCode's raw value, or "not_running" when the daemon could not be reached, or "disconnected".
    public var code: String
    public var message: String
    public init(code: String, message: String) { self.code = code; self.message = message }
    public var description: String { "\(code): \(message)" }

    public static let notRunningCode = "not_running"
}

/// A connection to agentlinkd. Each call returns its events as a stream that ends after done, and throws on error.
/// One connection carries any number of calls at once; closing it (or dropping the client) ends them.
public final class AgentLinkClient: @unchecked Sendable {
    private let socket: SocketLine
    private let calls = Calls()
    private let counter = NSLock()
    private var count = 0

    /// The calls waiting for events. Its own object, so the reader thread can end them all even after the client
    /// itself has gone.
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [String: AsyncThrowingStream<Event, Error>.Continuation] = [:]
        private var ended = false

        /// Adds a call; the error to end it with when its id is already waiting or the connection has ended, else nil.
        func add(_ id: String, _ c: AsyncThrowingStream<Event, Error>.Continuation) -> AgentLinkError? {
            lock.withLock {
                if ended { return AgentLinkError(code: "disconnected", message: "The connection to agentlinkd is closed.") }
                if waiting[id] != nil { return AgentLinkError(code: "bad_request", message: "A call with id \(id) is already waiting.") }
                waiting[id] = c
                return nil
            }
        }

        func remove(_ id: String) -> AsyncThrowingStream<Event, Error>.Continuation? {
            lock.withLock { waiting.removeValue(forKey: id) }
        }

        func deliver(_ event: Event) {
            let c = lock.withLock { event.ends ? waiting.removeValue(forKey: event.id) : waiting[event.id] }
            guard let c else { return }
            if event.event == .error {
                c.finish(throwing: AgentLinkError(code: event.code ?? "failed", message: event.message ?? ""))
                return
            }
            c.yield(event)
            if event.ends { c.finish() }
        }

        /// Ends every waiting call with `error`, and refuses new ones.
        func endAll(_ error: AgentLinkError) {
            let all = lock.withLock { () -> [AsyncThrowingStream<Event, Error>.Continuation] in
                ended = true
                defer { waiting = [:] }
                return Array(waiting.values)
            }
            for c in all { c.finish(throwing: error) }
        }
    }

    /// Connects to the daemon's socket; throws not_running when nothing listens there.
    public init(socket path: URL = AgentLinkHome.socket()) throws {
        socket = SocketLine(fd: try Self.connect(path.path))
        let (socket, calls) = (self.socket, self.calls)
        let reader = Thread {
            var lines = LineReader(fd: socket.fd)
            while let line = lines.next() {
                if let e = try? Wire.decode(Event.self, line) {
                    calls.deliver(e)
                } else if let id = Wire.id(of: line) {
                    // An event this client cannot read still ends its call, rather than leaving it waiting.
                    calls.remove(id)?.finish(throwing: AgentLinkError(code: "failed", message: "agentlinkd sent an event this client cannot read."))
                }
            }
            calls.endAll(AgentLinkError(code: "disconnected", message: "agentlinkd closed the connection."))
            socket.close()
        }
        reader.name = "agent-link client reader"
        reader.start()
    }

    deinit { close() }

    /// Ends every waiting call and the connection.
    public func close() {
        calls.endAll(AgentLinkError(code: "disconnected", message: "The connection to agentlinkd was closed."))
        socket.shutdown()
    }

    // MARK: - Calls

    /// Sends one request and streams its events, done included; an error event is thrown instead. An id must be
    /// unique among this connection's waiting calls.
    public func call(_ request: Request) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { continuation in
            let line: Data
            do { line = try Wire.line(request) } catch {
                continuation.finish(throwing: AgentLinkError(code: "bad_request", message: "The request is not JSON: \(error)"))
                return
            }
            if let refused = calls.add(request.id, continuation) {
                continuation.finish(throwing: refused)
                return
            }
            if !socket.write(line) {
                calls.remove(request.id)?.finish(throwing: AgentLinkError(code: "disconnected", message: "Could not write to agentlinkd."))
            }
        }
    }

    /// A fresh request id for this connection.
    public func nextID() -> String { counter.withLock { count += 1; return "c\(count)" } }

    /// Every event of a call, collected; throws on error.
    public func collect(_ request: Request) async throws -> [Event] {
        var out: [Event] = []
        for try await e in call(request) { out.append(e) }
        return out
    }

    public func accounts() async throws -> [AccountInfo] {
        try await collect(Request(id: nextID(), call: .accounts)).first { $0.event == .accounts }?.accounts ?? []
    }

    /// Whether switching between accounts is on for this Mac; nil from an agentlinkd that does not say. Only its
    /// owner sets it, with agent-link switching.
    public func switching() async throws -> Bool? {
        try await collect(Request(id: nextID(), call: .accounts)).first { $0.event == .accounts }?.switching
    }

    public func usage() async throws -> [Usage] {
        try await collect(Request(id: nextID(), call: .usage)).first { $0.event == .usage }?.usage ?? []
    }

    /// Starts a session warm and gives its id.
    public func open(model: String?, system: String? = nil, account: String? = nil, provider: String? = nil,
                     mcpServers: [String: JSONValue]? = nil, allowedTools: [String]? = nil, cwd: String? = nil,
                     effort: String? = nil) async throws -> String {
        try await openSession(model: model, system: system, account: account, provider: provider, mcpServers: mcpServers,
                              allowedTools: allowedTools, cwd: cwd, effort: effort).id
    }

    /// Starts a session warm and gives its id and the account it runs on.
    public func openSession(model: String?, system: String? = nil, account: String? = nil, provider: String? = nil,
                            mcpServers: [String: JSONValue]? = nil, allowedTools: [String]? = nil, cwd: String? = nil,
                            effort: String? = nil) async throws -> (id: String, account: String?) {
        let events = try await collect(Request(id: nextID(), call: .open, account: account, provider: provider, model: model,
                                               system: system, mcpServers: mcpServers, allowedTools: allowedTools, cwd: cwd,
                                               effort: effort))
        guard let opened = events.first(where: { $0.event == .opened }), let id = opened.sessionId else {
            throw AgentLinkError(code: "failed", message: "agentlinkd opened no session.")
        }
        return (id, opened.account)
    }

    /// One turn: text, tool_call, usage and cut_off events, then done.
    public func send(_ sessionId: String, _ text: String) -> AsyncThrowingStream<Event, Error> {
        call(Request(id: nextID(), call: .send, sessionId: sessionId, text: text))
    }

    /// Redirects the running turn with more words; the turn's own send stream carries the rest of the reply.
    public func steer(_ sessionId: String, _ text: String) async throws {
        _ = try await collect(Request(id: nextID(), call: .steer, sessionId: sessionId, text: text))
    }

    /// Stops the running turn; its send stream ends with cut_off (stopped) and done. The session stays open.
    public func stop(_ sessionId: String) async throws {
        _ = try await collect(Request(id: nextID(), call: .stop, sessionId: sessionId))
    }

    public func close(_ sessionId: String) async throws {
        _ = try await collect(Request(id: nextID(), call: .close, sessionId: sessionId))
    }

    /// open, send and close in one call.
    public func run(model: String?, text: String, system: String? = nil, account: String? = nil, provider: String? = nil,
                    mcpServers: [String: JSONValue]? = nil, allowedTools: [String]? = nil, cwd: String? = nil,
                    effort: String? = nil) -> AsyncThrowingStream<Event, Error> {
        call(Request(id: nextID(), call: .run, account: account, provider: provider, model: model, system: system,
                     mcpServers: mcpServers, allowedTools: allowedTools, cwd: cwd, effort: effort, text: text))
    }

    // MARK: - The connection

    public static func connect(_ path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentLinkError(code: AgentLinkError.notRunningCode, message: "No socket: errno \(errno).") }
        var addr = try UnixAddress(path)
        let ok = withUnsafePointer(to: &addr.raw) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else {
            Darwin.close(fd)
            throw AgentLinkError(code: AgentLinkError.notRunningCode,
                                 message: "agentlinkd is not running (nothing listens at \(path)).")
        }
        // Only for a caller that writes to the descriptor itself, and refused when the other end has already closed;
        // SocketLine does not depend on it.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }
}

/// A sockaddr_un for a path, refused when the path is longer than the 104 bytes the field holds.
public struct UnixAddress {
    public var raw = sockaddr_un()

    public init(_ path: String) throws {
        raw.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let room = MemoryLayout.size(ofValue: raw.sun_path)
        guard bytes.count < room else {
            throw AgentLinkError(code: "bad_request", message: "Socket path is \(bytes.count) bytes; the most is \(room - 1).")
        }
        withUnsafeMutableBytes(of: &raw.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        raw.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    }
}

/// Splits what a descriptor gives into lines on line feed alone.
public struct LineReader {
    let fd: Int32
    private var buffer = Data()
    private var ended = false

    public init(fd: Int32) { self.fd = fd }

    /// The next line without its line feed; nil at the end of the stream. A last line with no line feed is dropped:
    /// a peer that went away mid-line sent half an object.
    public mutating func next() -> Data? {
        while true {
            if let i = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<i]
                buffer = Data(buffer[(i + 1)...])
                return Data(line)
            }
            if ended { return nil }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { ended = true; continue }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }
}
