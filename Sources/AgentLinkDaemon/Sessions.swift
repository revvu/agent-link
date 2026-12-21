import AgentLink
import Foundation

/// Hands one event of a call back to the connection that made it.
public typealias Emit = @Sendable (Event) -> Void

/// A session kept open between turns. One turn runs at a time.
protocol AgentSession: AnyObject, Sendable {
    var id: String { get }
    var account: String { get }
    /// One turn: streams text, tool_call, usage and cut_off events for `requestID`, then done (or error).
    func send(_ text: String, requestID: String, emit: @escaping Emit) async
    /// Redirects the running turn; false when no turn runs.
    func steer(_ text: String) -> Bool
    /// Stops the running turn; false when no turn runs.
    func stop() -> Bool
    /// Ends the session and what it runs.
    func close()
}

/// A session on Claude Code: one warm `claude -p` process, kept between turns, replaced only when it ends.
final class ClaudeSession: AgentSession, @unchecked Sendable {
    let id: String
    let account: String
    private let claude: String
    private let arguments: [String]
    private let environment: [String: String]
    let folder: URL
    /// Whether `folder` was made for this session (and is removed at close).
    private let ownsFolder: Bool
    private let usage: UsageStore
    /// Asked when a turn fails, to tell a signed-out or missing Claude Code from any other failure.
    private let status: @Sendable () async -> ClaudeCodeStatus
    /// How long a stop or steer waits for the interrupted turn's result before replacing the process.
    private let interruptGrace: Duration

    private struct Turn {
        var stopping = false
        /// Words a steer is waiting to send once the interrupted turn has ended.
        var steer: String?
        var interrupts = 0
    }

    private let state: Guarded<(process: ClaudeProcess, turn: Turn?, closed: Bool)>

    init(id: String, account: String, claude: String, arguments: [String], environment: [String: String],
         folder: URL, ownsFolder: Bool, usage: UsageStore, interruptGrace: Duration = .seconds(3),
         status: @escaping @Sendable () async -> ClaudeCodeStatus) {
        self.id = id
        self.account = account
        self.claude = claude
        self.arguments = arguments
        self.environment = environment
        self.folder = folder
        self.ownsFolder = ownsFolder
        self.usage = usage
        self.interruptGrace = interruptGrace
        self.status = status
        // Started now, so the first turn finds it warm.
        state = Guarded((ClaudeProcess(claude: claude, arguments: arguments, environment: environment, folder: folder), nil, false))
    }

    private func launch() -> ClaudeProcess {
        ClaudeProcess(claude: claude, arguments: arguments, environment: environment, folder: folder)
    }

    func send(_ text: String, requestID: String, emit: @escaping Emit) async {
        let started = state.with { s -> ClaudeProcess? in
            guard !s.closed, s.turn == nil else { return nil }
            if s.process.hasEnded { s.process = launch() }
            s.turn = Turn()
            return s.process
        }
        guard var process = started else {
            let closed = state.with { $0.closed }
            emit(.error(requestID, closed ? .unknownSession : .busy,
                        closed ? "The session is closed." : "A turn is already running in this session."))
            return
        }
        defer { state.with { $0.turn = nil } }
        process.write(ClaudeCode.userLine(text))
        var limited = false
        while true {
            var result: String?? = .none
            reading: for await line in process.lines {
                for meaning in ClaudeCode.read(line) {
                    switch meaning {
                    case .text(let piece):
                        emit(Event(id: requestID, event: .text, sessionId: id, text: piece))
                    case .toolCall(let name, let input):
                        emit(Event(id: requestID, event: .toolCall, sessionId: id, name: name, input: input))
                    case .rateLimit(let status, let five, let seven):
                        if status == "rejected" { limited = true }
                        let u = usage.record(account: account, status: status, fiveHour: five, sevenDay: seven)
                        emit(Event(id: requestID, event: .usage, sessionId: id, usage: [u]))
                    case .result(let error):
                        result = .some(error)
                        break reading
                    case .other:
                        break
                    }
                }
            }
            // A steer waiting on this turn's end sends its words now and keeps reading into the same send,
            // on a fresh process if the interrupted one had to be replaced.
            let next = state.with { s -> (steer: String, process: ClaudeProcess)? in
                guard var turn = s.turn, let words = turn.steer, !s.closed else { return nil }
                turn.steer = nil
                turn.stopping = false
                s.turn = turn
                if s.process.hasEnded || result == nil { s.process.stop(); s.process = launch() }
                return (words, s.process)
            }
            if let next {
                process = next.process
                process.write(ClaudeCode.userLine(next.steer))
                continue
            }
            let stopping = state.with { $0.turn?.stopping ?? false }
            switch result {
            case .some(.none):
                if stopping { emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: "stopped")) }
                emit(Event(id: requestID, event: .done, sessionId: id))
            case .some(.some(let error)):
                if stopping {
                    emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: "stopped"))
                    emit(Event(id: requestID, event: .done, sessionId: id))
                } else if limited {
                    emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: "limit"))
                    emit(Event(id: requestID, event: .done, sessionId: id))
                } else {
                    await fail(requestID: requestID, emit: emit, detail: error)
                }
            case .none:
                // The process ended without a result: replaced on the next send.
                if stopping || state.with({ $0.closed }) {
                    emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: "stopped"))
                    emit(Event(id: requestID, event: .done, sessionId: id))
                } else {
                    let s = await status()
                    if s != .ready {
                        emit(.error(requestID, .notReady, s.setupLine ?? s.rawValue))
                    } else {
                        emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: "exited"))
                        emit(Event(id: requestID, event: .done, sessionId: id))
                    }
                }
            }
            return
        }
    }

    /// An error result: a Claude Code that is not ready says so by its setup line, else the result's own text.
    private func fail(requestID: String, emit: Emit, detail: String) async {
        let s = await status()
        if s != .ready {
            emit(.error(requestID, .notReady, s.setupLine ?? s.rawValue))
        } else {
            emit(.error(requestID, .failed, detail))
        }
    }

    func steer(_ text: String) -> Bool {
        interrupt { $0.steer = ($0.steer.map { $0 + "\n" } ?? "") + text }
    }

    func stop() -> Bool {
        interrupt { $0.stopping = true }
    }

    /// Interrupts the running turn through Claude Code's own control request, which ends the turn with a result
    /// and keeps the process warm. If no result comes within the grace, the process is replaced instead.
    private func interrupt(_ change: (inout Turn) -> Void) -> Bool {
        let sent = state.with { s -> (ClaudeProcess, Int)? in
            guard !s.closed, var turn = s.turn else { return nil }
            change(&turn)
            turn.interrupts += 1
            s.turn = turn
            s.process.write(ClaudeCode.interruptLine())
            return (s.process, turn.interrupts)
        }
        guard let (process, count) = sent else { return false }
        let grace = interruptGrace
        Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard let self else { return }
            // Still the same turn's same interrupt, on the same process: it did not end the turn.
            let stale = self.state.with { s in s.turn?.interrupts == count && s.process === process }
            if stale { process.stop() }
        }
        return true
    }

    func close() {
        let process = state.with { s -> ClaudeProcess in
            s.closed = true
            return s.process
        }
        process.stop()
        if ownsFolder { try? FileManager.default.removeItem(at: folder) }
    }
}

/// A session on an OpenAI-style server: its conversation is kept here between turns, and each turn sends it whole.
final class APISession: AgentSession, @unchecked Sendable {
    let id: String
    let account: String
    private let client: OpenAIStyleClient
    private let state: Guarded<(messages: [[String: String]], task: Task<Void, Never>?, stopping: Bool,
                                steer: String?, running: Bool, closed: Bool)>

    init(id: String, account: String, client: OpenAIStyleClient, system: String?) {
        self.id = id
        self.account = account
        self.client = client
        let first = system.map { [["role": "system", "content": $0]] } ?? []
        state = Guarded((first, nil, false, nil, false, false))
    }

    func send(_ text: String, requestID: String, emit: @escaping Emit) async {
        let ok = state.with { s -> Bool in
            guard !s.closed, !s.running else { return false }
            s.running = true
            s.stopping = false
            s.messages.append(["role": "user", "content": text])
            return true
        }
        guard ok else {
            emit(.error(requestID, .busy, "A turn is already running in this session, or it is closed."))
            return
        }
        defer { state.with { $0.running = false; $0.task = nil } }
        while true {
            let messages = state.with { $0.messages }
            var reply = ""
            var failure: Error?
            let task = Task {
                do {
                    for try await piece in client.stream(messages: messages) {
                        reply += piece
                        emit(Event(id: requestID, event: .text, sessionId: id, text: piece))
                    }
                } catch {
                    failure = error
                }
            }
            state.with { $0.task = task }
            await task.value
            // A steer ends the reply where it was and continues the same send with the added words.
            let steer = state.with { s -> String? in
                if !reply.isEmpty { s.messages.append(["role": "assistant", "content": reply]) }
                guard let words = s.steer else { return nil }
                s.steer = nil
                s.messages.append(["role": "user", "content": words])
                return words
            }
            if steer != nil { continue }
            if state.with({ $0.stopping }) {
                emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: "stopped"))
                emit(Event(id: requestID, event: .done, sessionId: id))
            } else if let failure {
                emit(.error(requestID, .failed, "\(failure)"))
            } else {
                emit(Event(id: requestID, event: .done, sessionId: id))
            }
            return
        }
    }

    func steer(_ text: String) -> Bool {
        state.with { s -> Task<Void, Never>?? in
            guard s.running else { return nil }
            s.steer = (s.steer.map { $0 + "\n" } ?? "") + text
            return .some(s.task)
        }.map { $0?.cancel(); return true } ?? false
    }

    func stop() -> Bool {
        state.with { s -> Task<Void, Never>?? in
            guard s.running else { return nil }
            s.stopping = true
            return .some(s.task)
        }.map { $0?.cancel(); return true } ?? false
    }

    func close() {
        state.with { s -> Task<Void, Never>? in
            s.closed = true
            return s.task
        }?.cancel()
    }
}
