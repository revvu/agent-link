import AgentLink
import Foundation

/// A session on Codex: one warm `codex app-server` holding one thread, kept between turns, replaced only when it
/// ends. Codex keeps the conversation in the thread; the thread is ephemeral, so nothing of it is saved to disk.
final class CodexSession: AgentSession, @unchecked Sendable {
    let id: String
    let account: String
    let folder: URL
    private let ownsFolder: Bool
    /// An extra account's own folder (its sign-in kept in a file there), not Codex's ~/.codex.
    private let extraHome: Bool
    private let launch: @Sendable () -> CodexAppServer
    /// thread/start's params, given the MCP servers the thread's config names (all turned off); throws when one
    /// clashes with the app's.
    private let threadParams: @Sendable (_ configuredServers: [String]) throws -> JSONValue
    private let usage: UsageStore
    /// Asked when a turn ends without an answer, to tell a signed-out or missing Codex from any other failure.
    private let status: @Sendable () async -> CodexStatus
    /// The sign-in's identity as a turn starts (its file's date), so a refusal marks only the sign-in it was for.
    private let signIn: @Sendable () -> Date?
    /// Called when a turn was refused for a sign-in Codex could not refresh, with `signIn` from that turn's start.
    private let refused: @Sendable (Date?) -> Void
    /// Called when a turn completed, which shows the sign-in works, with when that turn started.
    private let recovered: @Sendable (Date) -> Void
    /// Why the account's folder is not agent-link's own, checked before any app-server starts in it; nil when fine.
    private let homeProblem: @Sendable () -> String?
    /// How long a stop waits for the interrupted turn to end before the app-server is replaced.
    private let interruptGrace: Duration
    /// Earlier turns from another account, given to the first thread only.
    private let history: [HistoryEntry]

    private struct Turn {
        /// Codex's id for the turn, once turn/start has answered.
        var id: String?
        var stopping = false
        /// Steers waiting for the turn's id.
        var waiters: [CheckedContinuation<String?, Never>] = []
        /// The interrupt sent and not yet answered by the turn's end; its grace timer acts only while it is.
        var pendingInterrupt: UUID?
    }

    private struct State {
        var server: CodexAppServer
        var thread: String?
        var turn: Turn?
        var closed = false
        var historyGiven = false

        /// Ends the turn: steers still waiting for its id get none.
        mutating func endTurn() -> Turn? {
            let t = turn
            turn = nil
            for w in t?.waiters ?? [] { w.resume(returning: nil) }
            return t
        }
    }

    private let state: Guarded<State>

    init(id: String, account: String, folder: URL, ownsFolder: Bool, extraHome: Bool, usage: UsageStore,
         history: [HistoryEntry] = [], interruptGrace: Duration = .seconds(3),
         launch: @escaping @Sendable () -> CodexAppServer, threadParams: @escaping @Sendable ([String]) throws -> JSONValue,
         status: @escaping @Sendable () async -> CodexStatus, signIn: @escaping @Sendable () -> Date?,
         refused: @escaping @Sendable (Date?) -> Void, recovered: @escaping @Sendable (Date) -> Void,
         homeProblem: @escaping @Sendable () -> String? = { nil }) {
        self.id = id
        self.account = account
        self.folder = folder
        self.ownsFolder = ownsFolder
        self.extraHome = extraHome
        self.usage = usage
        self.history = history
        self.interruptGrace = interruptGrace
        self.launch = launch
        self.threadParams = threadParams
        self.status = status
        self.signIn = signIn
        self.refused = refused
        self.recovered = recovered
        self.homeProblem = homeProblem
        state = Guarded(State(server: launch()))
    }

    /// Readies the first app-server: the handshake, the account's limits and the thread. Throws when Codex refuses,
    /// CodexNotReady when the account is not one agent-link runs, and with `requireRoom` CodexNoRoom when its
    /// fresh limits leave no room, before anything is given to the thread.
    func start(requireRoom: Bool = false) async throws {
        try await prepare(state.with { $0.server }, requireRoom: requireRoom)
    }

    /// Checks the account as Codex sees it: signed in to a ChatGPT plan through OpenAI, and for an extra account
    /// its sign-in kept in a file in its folder. The config is read as the thread will see it, from its folder.
    private func check(_ server: CodexAppServer) async throws -> Codex.Inspection {
        let found = try await Codex.inspect(server, cwd: folder)
        let s = found.status(extraHome: extraHome)
        guard s == .ready else { throw CodexNotReady(status: s) }
        return found
    }

    private func prepare(_ server: CodexAppServer, requireRoom: Bool = false) async throws {
        try await server.initialize()
        // Checked before anything else reaches the account's service.
        let found = try await check(server)
        guard let configured = found.configuredServers else {
            throw CodexServersRefused("The account's Codex config names MCP servers agent-link cannot read, so it cannot turn them off.")
        }
        // The account's limits as Codex reads them, so the router knows them before the first turn. A read Codex
        // cannot make leaves them unknown.
        if let read = try? await server.request("account/rateLimits/read", .null), let snapshot = read["rateLimits"] {
            let u = Codex.usage(snapshot, ordinaryUsageAllowed: read["ordinaryUsageAllowed"]?.bool)
            state.with { s in
                if !s.closed { usage.record(account: account, provider: Provider.codex, status: u.status,
                                            fiveHour: u.fiveHour, sevenDay: u.sevenDay) }
            }
        }
        if requireRoom, let reading = usage.usage(for: [Account(name: account, provider: Provider.codex)]).first,
           Router.room(reading) == 0 {
            throw CodexNoRoom()
        }
        let started = try await server.request("thread/start", try threadParams(configured))
        guard let thread = started["thread"]?["id"]?.string else {
            throw CodexRPCError(code: 0, message: "Codex started no thread.")
        }
        let give = state.with { s -> Bool in
            defer { s.historyGiven = true }
            return !s.historyGiven && !history.isEmpty
        }
        if give {
            _ = try await server.request("thread/inject_items", .object([
                "threadId": .string(thread), "items": .array(Codex.historyItems(history)),
            ]))
        }
        state.with { s in if s.server === server { s.thread = thread } }
    }

    func send(_ text: String, requestID: String, emit: @escaping Emit, accepted: @escaping @Sendable () -> Void) async {
        // A caller already cancelled gets no turn: its stop may have come before there was a turn to stop.
        let begun = state.with { s -> (CodexAppServer, String?)? in
            guard !s.closed, s.turn == nil, !Task.isCancelled else { return nil }
            s.turn = Turn()
            return (s.server, s.thread)
        }
        guard var (server, thread) = begun else {
            if Task.isCancelled { return emit(.error(requestID, .failed, "The call was cancelled.")) }
            let closed = state.with { $0.closed }
            emit(.error(requestID, closed ? .unknownSession : .busy,
                        closed ? "The session is closed." : "A turn is already running in this session."))
            return
        }
        // The folder is checked again before each turn, as its files may have changed while Codex ran.
        if homeProblem() != nil {
            _ = state.with { $0.endTurn() }
            return emit(.error(requestID, .notReady, CodexStatus.unsafeHome.setupLine(account: account)!))
        }
        // An app-server that ended (or never readied a thread) is replaced, with a new thread.
        if server.hasEnded || thread == nil {
            let fresh = launch()
            let kept = state.with { s -> Bool in
                guard !s.closed else { return false }
                s.server.stop()
                s.server = fresh
                s.thread = nil
                return true
            }
            guard kept else {
                fresh.stop()
                _ = state.with { $0.endTurn() }
                return emit(.error(requestID, .unknownSession, "The session is closed."))
            }
            do { try await prepare(fresh) } catch {
                fresh.stop()
                let stopped = state.with { s -> Bool in
                    let t = s.endTurn()
                    return (t?.stopping ?? false) || s.closed
                }
                if stopped {
                    emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: "stopped"))
                    return emit(Event(id: requestID, event: .done, sessionId: id))
                }
                if let notReady = error as? CodexNotReady {
                    return emit(.error(requestID, .notReady, notReady.status.setupLine(account: account) ?? notReady.status.wire))
                }
                return await fail(requestID: requestID, emit: emit, detail: "\(error)")
            }
            server = fresh
            thread = state.with { $0.thread }
        }
        guard let thread else {
            _ = state.with { $0.endTurn() }
            return emit(.error(requestID, .failed, "Codex has no thread for this session."))
        }
        let signedIn = signIn()
        let startedAt = Date()
        let started: JSONValue
        do {
            _ = try await check(server)
            // A stop during the check sends no prompt.
            if state.with({ s in (s.turn?.stopping ?? false) || s.closed }) { throw CodexStoppedBeforeTurn() }
            started = try await server.request("turn/start", .object([
                "threadId": .string(thread), "input": .array([Self.input(text)]),
            ]))
        } catch {
            // A Codex that did not answer may still start the turn: it is stopped, and replaced on the next send.
            if !(error is CodexRPCError) && !(error is CodexNotReady) && !(error is CodexStoppedBeforeTurn) { server.stop() }
            let stopped = state.with { s -> Bool in
                let t = s.endTurn()
                return (t?.stopping ?? false) || s.closed
            }
            if stopped {
                emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: "stopped"))
                return emit(Event(id: requestID, event: .done, sessionId: id))
            }
            if let notReady = error as? CodexNotReady {
                return emit(.error(requestID, .notReady, notReady.status.setupLine(account: account) ?? notReady.status.wire))
            }
            return await fail(requestID: requestID, emit: emit, detail: "\(error)")
        }
        guard let turnID = started["turn"]?["id"]?.string else {
            _ = state.with { $0.endTurn() }
            return emit(.error(requestID, .failed, "Codex started no turn."))
        }
        // Steers waiting for the id get it; a stop that came first interrupts now.
        let interruptNow = state.with { s -> Bool in
            guard var t = s.turn else { return false }
            t.id = turnID
            for w in t.waiters { w.resume(returning: turnID) }
            t.waiters = []
            s.turn = t
            return t.stopping
        }
        accepted()
        if interruptNow { interrupt() }

        var outcome: Codex.Outcome?
        reading: for await message in server.notifications {
            switch Codex.read(message, thread: thread) {
            case .text(let turn, let piece) where turn == turnID:
                emit(Event(id: requestID, event: .text, sessionId: id, text: piece))
            case .toolCall(let turn, let name, let input) where turn == turnID:
                emit(Event(id: requestID, event: .toolCall, sessionId: id, name: name, input: input))
            case .rateLimits(let status, let five, let seven):
                // Not once closed: the account may be removed by now, and its readings forgotten.
                let u = state.with { s in
                    s.closed ? nil : usage.record(account: account, provider: Provider.codex, status: status,
                                                  fiveHour: five, sevenDay: seven)
                }
                if let u { emit(Event(id: requestID, event: .usage, sessionId: id, usage: [u])) }
            case .turnCompleted(let turn, let result) where turn == turnID:
                outcome = result
                break reading
            default:
                break
            }
        }
        let stopped = state.with { s -> Bool in
            let t = s.endTurn()
            return (t?.stopping ?? false) || s.closed
        }
        func end(_ reason: String?) {
            if let reason { emit(Event(id: requestID, event: .cutOff, sessionId: id, reason: reason)) }
            emit(Event(id: requestID, event: .done, sessionId: id))
        }
        switch outcome {
        case .completed:
            recovered(startedAt)
            end(stopped ? "stopped" : nil)
        case .interrupted: end(stopped ? "stopped" : "exited")
        case .noHeadroom:
            // Codex's typed refusal for the account's limit: kept, so the router leaves the account until a window
            // resets, however sparse the readings after it.
            state.with { s in
                if !s.closed { usage.record(account: account, provider: Provider.codex, status: "rejected",
                                            fiveHour: nil, sevenDay: nil) }
            }
            end(stopped ? "stopped" : "limit")
        case .unauthorized:
            refused(signedIn)
            emit(.error(requestID, .notReady, CodexStatus.signInAgain.setupLine(account: account)!))
        case .failed(let message):
            if stopped { end("stopped") } else { emit(.error(requestID, .failed, message)) }
        case nil:
            // The app-server ended without ending the turn: replaced on the next send.
            if stopped { return end("stopped") }
            let s = await status()
            if s != .ready {
                emit(.error(requestID, .notReady, s.setupLine(account: account) ?? s.wire))
            } else {
                end("exited")
            }
        }
    }

    static func input(_ text: String) -> JSONValue {
        .object(["type": .string("text"), "text": .string(text), "text_elements": .array([])])
    }

    /// A failure before the turn ran: a Codex that is not ready says so by its setup line, else the detail.
    private func fail(requestID: String, emit: Emit, detail: String) async {
        let s = await status()
        if s != .ready {
            emit(.error(requestID, .notReady, s.setupLine(account: account) ?? s.wire))
        } else {
            emit(.error(requestID, .failed, detail))
        }
    }

    /// Adds the words to the running turn through Codex's own turn/steer, which keeps the turn going; its reply
    /// comes on the turn's send. Waits for the turn's id when turn/start has not answered yet.
    func steer(_ text: String) async -> Bool {
        let turnID = await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            state.with { s in
                guard !s.closed, var t = s.turn, !t.stopping else { return c.resume(returning: nil) }
                if let id = t.id { return c.resume(returning: id) }
                t.waiters.append(c)
                s.turn = t
            }
        }
        guard let turnID, let (server, thread) = state.with({ s -> (CodexAppServer, String)? in
            s.thread.map { (s.server, $0) }
        }) else { return false }
        do {
            _ = try await server.request("turn/steer", .object([
                "threadId": .string(thread), "input": .array([Self.input(text)]), "expectedTurnId": .string(turnID),
            ]))
            return true
        } catch {
            return false
        }
    }

    /// Ends the running turn through Codex's own turn/interrupt; before turn/start has answered, the interrupt goes
    /// as soon as it does.
    func stop() -> Bool {
        let known = state.with { s -> Bool? in
            guard var t = s.turn else { return nil }
            t.stopping = true
            for w in t.waiters { w.resume(returning: nil) }
            t.waiters = []
            s.turn = t
            return t.id != nil
        }
        guard let known else { return false }
        if known { interrupt() } else { stopUnstarted() }
        return true
    }

    /// A stop before turn/start has answered: if it still has not within the grace, the app-server is stopped,
    /// which ends the request and the turn.
    private func stopUnstarted() {
        guard let server = state.with({ s in s.turn.map { _ in s.server } }) else { return }
        let grace = interruptGrace
        Task { [weak self] in
            try? await Task.sleep(for: grace)
            self?.state.with { s in
                if let t = s.turn, t.id == nil, t.stopping, s.server === server { server.stop() }
            }
        }
    }

    /// One interrupt at a time. If the turn has not ended within the grace, the app-server is stopped, which ends
    /// the turn; the next send starts a new one.
    private func interrupt() {
        let sent = state.with { s -> (CodexAppServer, String, String, UUID)? in
            guard var t = s.turn, let turn = t.id, let thread = s.thread, t.pendingInterrupt == nil else { return nil }
            let token = UUID()
            t.pendingInterrupt = token
            s.turn = t
            return (s.server, thread, turn, token)
        }
        guard let (server, thread, turn, token) = sent else { return }
        Task { _ = try? await server.request("turn/interrupt", .object(["threadId": .string(thread), "turnId": .string(turn)])) }
        let grace = interruptGrace
        Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard let self else { return }
            // Checked and stopped in one step, so a turn that ended or a server replaced meanwhile is never hit.
            self.state.with { s in
                if s.turn?.pendingInterrupt == token && s.server === server { server.stop() }
            }
        }
    }

    func beginClose() {
        state.with { s in
            s.closed = true
            if var t = s.turn {
                for w in t.waiters { w.resume(returning: nil) }
                t.waiters = []
                s.turn = t
            }
        }
    }

    func close() {
        beginClose()
        state.with { $0.server }.stop()
        if ownsFolder { try? FileManager.default.removeItem(at: folder) }
    }
}

/// The account is not one agent-link runs Codex on, as Codex's typed answers say.
struct CodexNotReady: Error, CustomStringConvertible {
    let status: CodexStatus
    var description: String { "Codex is not ready: \(status.wire)." }
}

/// A stop came before the turn was sent.
struct CodexStoppedBeforeTurn: Error {}

/// The account's fresh limits leave it no room.
struct CodexNoRoom: Error, CustomStringConvertible {
    var description: String { "The account has no room." }
}
