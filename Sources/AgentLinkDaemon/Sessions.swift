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
    /// Marks the session closed at once, without waiting on anything: no turn starts after it, a running turn
    /// ends, and no usage reading is recorded. Called holding the daemon's lock.
    func beginClose()
    /// Ends the session and what it runs; begins closing first if that has not happened.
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
        /// The interrupt sent and not yet answered by the turn's result; its grace timer acts only while it is.
        var pendingInterrupt: UUID?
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

    private enum Next {
        case steer(String, ClaudeProcess)
        case end(stopped: Bool)
    }

    func send(_ text: String, requestID: String, emit: @escaping Emit) async {
        // The prompt is queued under the lock, so a stop that finds this turn finds its prompt already ahead of
        // the interrupt it sends.
        // A caller already cancelled gets no turn: its stop may have come before there was a turn to stop.
        let started = state.with { s -> ClaudeProcess? in
            guard !s.closed, s.turn == nil, !Task.isCancelled else { return nil }
            if s.process.hasEnded { s.process = launch() }
            s.turn = Turn()
            s.process.write(ClaudeCode.userLine(text))
            return s.process
        }
        guard var process = started else {
            if Task.isCancelled { return emit(.error(requestID, .failed, "The call was cancelled.")) }
            let closed = state.with { $0.closed }
            emit(.error(requestID, closed ? .unknownSession : .busy,
                        closed ? "The session is closed." : "A turn is already running in this session."))
            return
        }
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
                        // Not once closed: the account may be removed by now, and its readings forgotten.
                        let u = state.with { s in
                            s.closed ? nil : usage.record(account: account, status: status, fiveHour: five, sevenDay: seven)
                        }
                        if let u { emit(Event(id: requestID, event: .usage, sessionId: id, usage: [u])) }
                    case .result(let error):
                        result = .some(error)
                        break reading
                    case .other:
                        break
                    }
                }
            }
            // Decided in one step under the lock, so a steer or stop arriving now either joins this turn or finds
            // it over: a steer waiting (and no stop) sends its words and keeps reading into this same send, on a
            // fresh process if the interrupted one had to be replaced; otherwise the turn ends here.
            let next = state.with { s -> Next in
                var turn = s.turn ?? Turn()
                turn.pendingInterrupt = nil
                if !s.closed, !turn.stopping, let words = turn.steer {
                    turn.steer = nil
                    s.turn = turn
                    if s.process.hasEnded || result == nil { s.process.stop(); s.process = launch() }
                    s.process.write(ClaudeCode.userLine(words))
                    return .steer(words, s.process)
                }
                s.turn = nil
                return .end(stopped: turn.stopping || s.closed)
            }
            let stopped: Bool
            switch next {
            case .steer(_, let p):
                process = p
                continue
            case .end(let s):
                stopped = s
            }
            switch result {
            case .some(.none):
                if stopped { emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: "stopped")) }
                emit(Event(id: requestID, event: .done, sessionId: id))
            case .some(.some(let error)):
                if stopped || limited {
                    emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: stopped ? "stopped" : "limit"))
                    emit(Event(id: requestID, event: .done, sessionId: id))
                } else {
                    await fail(requestID: requestID, emit: emit, detail: error)
                }
            case .none:
                // The process ended without a result: replaced on the next send.
                if stopped {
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

    /// Refused once the turn is stopping: a stop wins over every redirect.
    func steer(_ text: String) -> Bool {
        interrupt { turn in
            guard !turn.stopping else { return false }
            turn.steer = (turn.steer.map { $0 + "\n" } ?? "") + text
            return true
        }
    }

    /// Drops any redirect still waiting, so the turn ends stopped.
    func stop() -> Bool {
        interrupt { turn in
            turn.stopping = true
            turn.steer = nil
            return true
        }
    }

    /// Interrupts the running turn through Claude Code's own control request, which ends the turn with a result
    /// and keeps the process warm. If no result comes within the grace, the process is replaced instead. One
    /// interrupt at a time: a second steer joins the one already sent.
    private func interrupt(_ change: (inout Turn) -> Bool) -> Bool {
        let sent = state.with { s -> (ClaudeProcess, UUID)?? in
            guard !s.closed, var turn = s.turn, change(&turn) else { return nil }
            defer { s.turn = turn }
            guard turn.pendingInterrupt == nil else { return .some(nil) }
            let token = UUID()
            turn.pendingInterrupt = token
            s.process.write(ClaudeCode.interruptLine())
            return .some((s.process, token))
        }
        guard let sent else { return false }
        guard let (process, token) = sent else { return true }
        let grace = interruptGrace
        Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard let self else { return }
            // Checked and stopped in one step, so a turn that answers or a process replaced meanwhile is never hit.
            self.state.with { s in
                if s.turn?.pendingInterrupt == token && s.process === process { process.stop() }
            }
        }
        return true
    }

    func beginClose() {
        state.with { s in
            s.closed = true
            s.turn?.steer = nil
        }
    }

    func close() {
        let process = state.with { s -> ClaudeProcess in
            s.closed = true
            s.turn?.steer = nil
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

    private struct State {
        var messages: [[String: String]]
        var task: Task<(reply: String, failure: Error?), Never>?
        var running = false
        var stopping = false
        var steer: String?
        var closed = false
    }

    private let state: Guarded<State>

    init(id: String, account: String, client: OpenAIStyleClient, system: String?) {
        self.id = id
        self.account = account
        self.client = client
        state = Guarded(State(messages: system.map { [["role": "system", "content": $0]] } ?? []))
    }

    private enum Next { case again, end(stopped: Bool) }

    func send(_ text: String, requestID: String, emit: @escaping Emit) async {
        // A caller already cancelled gets no turn: its stop may have come before there was a turn to stop.
        let ok = state.with { s -> Bool in
            guard !s.closed, !s.running, !Task.isCancelled else { return false }
            s.running = true
            s.stopping = false
            s.steer = nil
            s.messages.append(["role": "user", "content": text])
            return true
        }
        guard ok else {
            if Task.isCancelled { return emit(.error(requestID, .failed, "The call was cancelled.")) }
            emit(.error(requestID, .busy, "A turn is already running in this session, or it is closed."))
            return
        }
        let client = self.client
        let id = self.id
        while true {
            // Created under the lock, so a stop or close either sees this request and cancels it, or has already
            // happened and no request starts.
            let task = state.with { s -> Task<(reply: String, failure: Error?), Never>? in
                guard !s.stopping, !s.closed else { return nil }
                // A steer that came while no request was out had nothing to cancel; its words join this request.
                if let words = s.steer {
                    s.steer = nil
                    s.messages.append(["role": "user", "content": words])
                }
                let messages = s.messages
                let t = Task { () -> (reply: String, failure: Error?) in
                    var reply = ""
                    do {
                        // A stop or close that came before this task ran sends nothing.
                        try Task.checkCancellation()
                        for try await piece in client.stream(messages: messages) {
                            reply += piece
                            emit(Event(id: requestID, event: .text, sessionId: id, text: piece))
                        }
                        return (reply, nil)
                    } catch {
                        return (reply, error)
                    }
                }
                s.task = t
                return t
            }
            let outcome: (reply: String, failure: Error?) = await task?.value ?? ("", nil)
            // A steer ends the reply where it was and continues the same send with the added words; a stop wins.
            let next = state.with { s -> Next in
                s.task = nil
                if !outcome.reply.isEmpty { s.messages.append(["role": "assistant", "content": outcome.reply]) }
                if !s.stopping, !s.closed, let words = s.steer {
                    s.steer = nil
                    s.messages.append(["role": "user", "content": words])
                    return .again
                }
                s.running = false
                return .end(stopped: s.stopping || s.closed)
            }
            guard case .end(let stopped) = next else { continue }
            if stopped {
                emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: "stopped"))
                emit(Event(id: requestID, event: .done, sessionId: id))
            } else if outcome.failure is TruncatedReply {
                emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: "exited"))
                emit(Event(id: requestID, event: .done, sessionId: id))
            } else if let failure = outcome.failure {
                emit(.error(requestID, .failed, "\(failure)"))
            } else {
                emit(Event(id: requestID, event: .done, sessionId: id))
            }
            return
        }
    }

    func steer(_ text: String) -> Bool {
        let task = state.with { s -> Task<(reply: String, failure: Error?), Never>?? in
            guard s.running, !s.stopping, !s.closed else { return nil }
            s.steer = (s.steer.map { $0 + "\n" } ?? "") + text
            return .some(s.task)
        }
        guard let task else { return false }
        task?.cancel()
        return true
    }

    func stop() -> Bool {
        let task = state.with { s -> Task<(reply: String, failure: Error?), Never>?? in
            guard s.running else { return nil }
            s.stopping = true
            s.steer = nil
            return .some(s.task)
        }
        guard let task else { return false }
        task?.cancel()
        return true
    }

    func beginClose() {
        state.with { s in
            s.closed = true
            s.steer = nil
        }
    }

    func close() {
        state.with { s -> Task<(reply: String, failure: Error?), Never>? in
            s.closed = true
            s.steer = nil
            return s.task
        }?.cancel()
    }
}
