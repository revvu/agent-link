import AgentLink
import Foundation

/// Hands one event of a call back to the connection that made it.
public typealias Emit = @Sendable (Event) -> Void

/// A session kept open between turns. One turn runs at a time.
protocol AgentSession: AnyObject, Sendable {
    var id: String { get }
    var account: String { get }
    /// One turn: streams text, tool_call, usage and cut_off events for `requestID`, then done (or error).
    /// `accepted` is called once if the turn reaches the agent, never for a turn refused before it.
    func send(_ text: String, requestID: String, emit: @escaping Emit, accepted: @escaping @Sendable () -> Void) async
    /// Redirects the running turn; false when no turn runs.
    func steer(_ text: String) async -> Bool
    /// Stops the running turn; false when no turn runs.
    func stop() -> Bool
    /// Marks the session closed at once, without waiting on anything: no turn starts after it, a running turn
    /// ends, and no usage reading is recorded. Called holding the daemon's lock.
    func beginClose()
    /// Ends the session and what it runs; begins closing first if that has not happened.
    func close()
}

extension AgentSession {
    func send(_ text: String, requestID: String, emit: @escaping Emit) async {
        await send(text, requestID: requestID, emit: emit, accepted: {})
    }
}

/// A session on Claude Code: one warm `claude -p` process, kept between turns, replaced only when it ends.
final class ClaudeSession: AgentSession, @unchecked Sendable {
    let id: String
    let account: String
    private let claude: String
    private let arguments: [String]
    private let environment: [String: String]
    /// The account's folder; nil for the default account.
    private let configDir: URL?
    let folder: URL
    /// Whether `folder` was made for this session (and is removed at close).
    private let ownsFolder: Bool
    private let usage: UsageStore
    /// Asked when a turn fails, to tell a signed-out or missing Claude Code from any other failure.
    private let status: @Sendable () async -> ClaudeCodeStatus
    /// How long a stop or steer waits for the interrupted turn's result before replacing the process.
    private let interruptGrace: Duration
    /// Earlier turns from another account, put before the first turn's words: Claude Code takes only user lines as
    /// input, so a conversation reaches a new process as words.
    private let preface: Guarded<String?>

    private struct Turn {
        var stopping = false
        /// Words a steer is waiting to send once the interrupted turn has ended.
        var steer: String?
        /// The interrupt sent and not yet answered by the turn's result; its grace timer acts only while it is.
        var pendingInterrupt: UUID?
    }

    private let state: Guarded<(process: ClaudeProcess, turn: Turn?, closed: Bool)>

    init(id: String, account: String, claude: String, arguments: [String], environment: [String: String],
         configDir: URL?, folder: URL, ownsFolder: Bool, usage: UsageStore, interruptGrace: Duration = .seconds(3),
         history: [HistoryEntry] = [], status: @escaping @Sendable () async -> ClaudeCodeStatus) {
        self.id = id
        self.account = account
        self.claude = claude
        self.arguments = arguments
        self.environment = environment
        self.configDir = configDir
        self.folder = folder
        self.ownsFolder = ownsFolder
        self.usage = usage
        self.interruptGrace = interruptGrace
        self.status = status
        preface = Guarded(HistoryEntry.preface(history))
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

    func send(_ text: String, requestID: String, emit: @escaping Emit, accepted: @escaping @Sendable () -> Void) async {
        // The prompt is queued under the lock, so a stop that finds this turn finds its prompt already ahead of
        // the interrupt it sends.
        // A caller already cancelled gets no turn: its stop may have come before there was a turn to stop.
        let started = state.with { s -> ClaudeProcess? in
            guard !s.closed, s.turn == nil, !Task.isCancelled else { return nil }
            if s.process.hasEnded { s.process = launch() }
            s.turn = Turn()
            let first = preface.with { p -> String? in defer { p = nil }; return p }
            s.process.write(ClaudeCode.userLine((first ?? "") + text))
            return s.process
        }
        guard var process = started else {
            if Task.isCancelled { return emit(.error(requestID, .failed, "The call was cancelled.")) }
            let closed = state.with { $0.closed }
            emit(.error(requestID, closed ? .unknownSession : .busy,
                        closed ? "The session is closed." : "A turn is already running in this session."))
            return
        }
        accepted()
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
                        emit(.error(requestID, .notReady, s.setupLine(configDir: configDir) ?? s.rawValue))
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
            emit(.error(requestID, .notReady, s.setupLine(configDir: configDir) ?? s.rawValue))
        } else {
            emit(.error(requestID, .failed, detail))
        }
    }

    /// Refused once the turn is stopping: a stop wins over every redirect.
    func steer(_ text: String) async -> Bool {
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

    func send(_ text: String, requestID: String, emit: @escaping Emit, accepted: @escaping @Sendable () -> Void) async {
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
        accepted()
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

    func steer(_ text: String) async -> Bool {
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

extension HistoryEntry {
    /// Earlier turns as words before a new account's first message; nil when there are none.
    static func preface(_ history: [HistoryEntry]) -> String? {
        guard !history.isEmpty else { return nil }
        let turns = history.map { ($0.role == .user ? "User: " : "Assistant: ") + $0.text }.joined(separator: "\n\n")
        return "This conversation continues from another session. It went so far:\n\n" + turns
            + "\n\n(End of the earlier conversation.)\n\n"
    }
}

/// A session on a provider whose accounts the router chooses among (Claude, Codex): it runs on one account's
/// session at a time and keeps the conversation's words, so that when a turn ends on the provider's typed limit it
/// can move to another account of the same provider for the next turn, the conversation carried along. Events keep
/// this session's id whichever account's session sent them.
final class RoutedSession: AgentSession, @unchecked Sendable {
    let id: String
    let provider: String
    /// Opens a session on another healthy account of the provider with the history given and hands it to
    /// `install`, which takes it in or says no (the session closed meanwhile). The account moved to, or nil.
    typealias Move = @Sendable (_ from: String, _ history: [HistoryEntry],
                                _ install: @escaping @Sendable (AgentSession) -> Bool) async -> String?
    private let move: Move
    /// Told the account a turn starts on, for least-recently-used routing.
    private let touched: @Sendable (String) -> Void

    private struct State {
        var inner: AgentSession
        var history: [HistoryEntry] = []
        /// The turn this session runs, from its send's start until its history is kept and any move is done.
        var turn: UUID?
        /// That turn's steer words the account's session took, kept with its user words.
        var steers: [String] = []
        /// Steers of the turn still waiting for the account's session's answer; the turn's words are kept only
        /// once none is, so each counts as it was answered, and none reaches a later turn.
        var steering = 0
        var steered: [CheckedContinuation<Void, Never>] = []
        /// The account's session has ended the turn: no steer starts.
        var ending = false
        /// The move under way, ended by a close.
        var moving: Task<String?, Never>?
        var closed = false
    }

    private let state: Guarded<State>

    init(id: String, provider: String, inner: AgentSession, move: @escaping Move, touched: @escaping @Sendable (String) -> Void) {
        self.id = id
        self.provider = provider
        self.move = move
        self.touched = touched
        state = Guarded(State(inner: inner))
    }

    var account: String { state.with { $0.inner.account } }

    private struct Seen {
        var reply = ""
        var limited = false
        var ended = false
        var done = false
        /// The turn's error, which ends the request like done.
        var error: Event?
    }

    func send(_ text: String, requestID: String, emit: @escaping Emit, accepted: @escaping @Sendable () -> Void) async {
        // The turn is this session's from here to its done, a move included: a second send meanwhile is refused,
        // and never reaches the account's session the move replaces.
        let turn = UUID()
        let begun = state.with { s -> AgentSession? in
            guard !s.closed, s.turn == nil else { return nil }
            s.turn = turn
            s.steers = []
            return s.inner
        }
        guard let inner = begun else {
            let closed = state.with { $0.closed }
            return emit(.error(requestID, closed ? .unknownSession : .busy,
                               closed ? "The session is closed." : "A turn is already running in this session."))
        }
        let id = self.id
        let touched = self.touched
        let seen = Guarded(Seen())
        let took = Guarded(false)
        // done, or the error that ends the request instead, is held until the turn's words are kept and any move
        // is over, so the next send finds the session free; a limit's cut_off is held too, so it can name where
        // the session moved.
        // Only a turn the account's session took counts as its use, from when it took it.
        await inner.send(text, requestID: requestID, emit: { event in
            var e = event
            if e.sessionId != nil { e.sessionId = id }
            let pass = seen.with { s -> Bool in
                switch e.event {
                case .text: s.reply += e.text ?? ""
                case .cutOff where e.reason == "limit": s.limited = true; s.ended = true; return false
                case .cutOff: s.ended = true
                case .done: s.ended = true; s.done = true; return false
                case .error: s.error = e; return false
                default: break
                }
                return true
            }
            if pass { emit(e) }
        }, accepted: {
            took.with { $0 = true }
            touched(inner.account)
            accepted()
        })
        let result = seen.with { $0 }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            state.with { s in
                s.ending = true
                if s.steering == 0 { c.resume() } else { s.steered.append(c) }
            }
        }
        // Only a turn the account's session took joins the conversation; a refused one, or one stopped before its
        // words were sent, does not.
        let history = state.with { s -> [HistoryEntry] in
            if result.ended, took.with({ $0 }) {
                let words = ([text] + s.steers).joined(separator: "\n")
                s.history.append(HistoryEntry(role: .user, text: words))
                if !result.reply.isEmpty { s.history.append(HistoryEntry(role: .assistant, text: result.reply)) }
            }
            s.steers = []
            return s.history
        }
        var movedTo: String?
        if result.limited {
            let move = self.move
            // In a task of its own, so a close cancels it: nothing more starts for a closed session, and the account
            // it was moving to gets no conversation.
            let moving = Task { [state] in
                await move(inner.account, history) { next in
                    state.with { s -> Bool in
                        guard !s.closed, s.inner === inner else { return false }
                        s.inner = next
                        return true
                    }
                }
            }
            if !state.with({ s -> Bool in
                if !s.closed { s.moving = moving }
                return !s.closed
            }) { moving.cancel() }
            movedTo = await moving.value
            // The old account's session ends once the new one is in.
            if movedTo != nil { inner.close() }
        }
        state.with { s in
            s.moving = nil
            if s.turn == turn {
                s.turn = nil
                s.ending = false
            }
        }
        if result.limited { emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: "limit", movedTo: movedTo)) }
        if result.done { emit(Event(id: requestID, event: .done, sessionId: id)) }
        if let error = result.error { emit(error) }
    }

    /// The words join the turn's only once the account's session took them; the turn's words wait to be kept
    /// until every steer of it has its answer.
    func steer(_ text: String) async -> Bool {
        guard let (inner, turn) = state.with({ s -> (AgentSession, UUID)? in
            guard !s.closed, !s.ending, let turn = s.turn else { return nil }
            s.steering += 1
            return (s.inner, turn)
        }) else { return false }
        let took = await inner.steer(text)
        let waiting = state.with { s -> [CheckedContinuation<Void, Never>] in
            if took, s.turn == turn { s.steers.append(text) }
            s.steering -= 1
            guard s.steering == 0 else { return [] }
            defer { s.steered = [] }
            return s.steered
        }
        for w in waiting { w.resume() }
        return took
    }

    func stop() -> Bool { state.with { $0.inner }.stop() }

    func beginClose() {
        state.with { s in
            s.closed = true
            s.moving?.cancel()
            s.inner.beginClose()
        }
    }

    func close() {
        let inner = state.with { s -> AgentSession in
            s.closed = true
            s.moving?.cancel()
            return s.inner
        }
        inner.close()
    }
}
