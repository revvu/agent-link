import AgentLink
import Foundation
import Subprocess
import System

/// What every call does. The socket server hands each request line here with the connection it came on; the
/// events go back through `emit`. Sessions and sign-ins belong to the connection that started them: only it can
/// drive them, and they end when it goes, so a client that goes away never leaves a warm Claude Code behind.
public final class Daemon: @unchecked Sendable {
    public typealias FindClaude = @Sendable () async -> (claude: String, path: String?)?
    /// Where codex is and the PATH it needs, as for Claude Code.
    public typealias FindCodex = FindClaude

    public let home: URL
    public let accounts: AccountStore
    public let usage: UsageStore
    let keys: KeyStoring
    let findClaude: FindClaude
    let findCodex: FindCodex
    let run: ClaudeCode.Run
    let interruptGrace: Duration
    /// How long the daemon waits for Codex to answer one request.
    let codexAnswerBound: Duration
    let inherited: [String: String]

    private struct Entry {
        let session: AgentSession
        let owner: Int
    }

    /// A sign-in by its account name: the connection that started it, and its process once started.
    private struct LoginEntry {
        let owner: Int
        var login: SignIn?
    }

    /// A Codex account whose turn was refused for a sign-in Codex could not refresh, with the date its sign-in file
    /// had then: a sign-in saved since (a new date) ends the mark. `at` is when it was marked: only a turn started
    /// after it shows the sign-in works again.
    private struct Refused {
        let signInDate: Date?
        let at = Date()
        let id = UUID()
    }

    private struct State {
        var sessions: [String: Entry] = [:]
        var logins: [String: LoginEntry] = [:]
        /// Connections open now, from `opened` to `closeAll`: a session or sign-in that finishes starting for any
        /// other is ended at once.
        var liveOwners: Set<Int> = []
        var shuttingDown = false
        /// When a turn last started on each account, for routing.
        var lastUsed: [String: Date] = [:]
        var refused: [String: Refused] = [:]

        func gone(_ owner: Int) -> Bool { shuttingDown || !liveOwners.contains(owner) }

        /// Takes the session out of the registry and marks it closed under this same lock, so a removal that no
        /// longer finds it can never forget the account's usage before the session stops recording; `close` then
        /// ends its process outside the lock.
        mutating func take(_ id: String) -> AgentSession? {
            let session = sessions.removeValue(forKey: id)?.session
            session?.beginClose()
            return session
        }
    }

    private let state = Guarded(State())
    let gates = AccountGates()

    /// `claude` and `codex` nil ask the login shell once where Claude Code and Codex are. `environment` is what
    /// each agent inherits before the adapter's own changes.
    public init(home: URL, claude: String? = nil, codex: String? = nil, keys: KeyStoring = KeychainKeys(),
                run: @escaping ClaudeCode.Run = ClaudeCode.run, interruptGrace: Duration = .seconds(3),
                codexAnswerBound: Duration = .seconds(60),
                environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.home = home
        accounts = AccountStore(home: home)
        usage = UsageStore(home: home)
        self.keys = keys
        self.run = run
        self.interruptGrace = interruptGrace
        self.codexAnswerBound = codexAnswerBound
        inherited = environment
        if let claude {
            findClaude = { (claude, nil) }
        } else {
            let found = Task { await ClaudeCode.find(run: run) }
            findClaude = { await found.value.map { ($0.claude, $0.path) } }
        }
        if let codex {
            findCodex = { (codex, nil) }
        } else {
            let found = Task { await ClaudeCode.find("codex", run: run) }
            findCodex = { await found.value.map { ($0.claude, $0.path) } }
        }
    }

    /// Called when a connection starts, before any of its requests.
    public func opened(owner: Int) {
        state.with { _ = $0.liveOwners.insert(owner) }
    }

    public func handle(_ r: Request, owner: Int, emit: @escaping Emit) async {
        switch r.call {
        case .accounts: await listAccounts(r, emit)
        case .connect: await connect(r, owner: owner, emit)
        case .remove: await remove(r, emit)
        case .usage:
            do {
                let routed = try accounts.list().filter { Provider.routed.contains($0.provider) }
                emit(Event(id: r.id, event: .usage, usage: usage.usage(for: routed)))
                emit(Event(id: r.id, event: .done))
            } catch {
                emit(.error(r.id, .failed, "Could not read the accounts file: \(error)"))
            }
        case .open:
            if let session = await open(r, owner: owner, emit: emit) {
                emit(Event(id: r.id, event: .opened, sessionId: session.id, account: session.account))
                emit(Event(id: r.id, event: .done, sessionId: session.id))
            }
        case .send:
            guard let session = session(r, owner: owner, emit) else { return }
            guard let text = r.text else { return emit(.error(r.id, .badRequest, "send needs text.")) }
            await session.send(text, requestID: r.id, emit: emit)
        case .steer:
            guard let session = session(r, owner: owner, emit) else { return }
            guard let text = r.text else { return emit(.error(r.id, .badRequest, "steer needs text.")) }
            if await session.steer(text) {
                emit(Event(id: r.id, event: .done, sessionId: session.id))
            } else {
                emit(.error(r.id, .noTurn, "No turn is running in this session."))
            }
        case .stop:
            guard let session = session(r, owner: owner, emit) else { return }
            _ = session.stop()
            emit(Event(id: r.id, event: .done, sessionId: session.id))
        case .close:
            let closing = state.with { s -> AgentSession? in
                guard let id = r.sessionId, s.sessions[id]?.owner == owner else { return nil }
                return s.take(id)
            }
            guard let closing else {
                return emit(.error(r.id, .unknownSession, "No session \(r.sessionId ?? "(none)") on this connection."))
            }
            closing.close()
            emit(Event(id: r.id, event: .done, sessionId: closing.id))
        case .run:
            guard let text = r.text else { return emit(.error(r.id, .badRequest, "run needs text.")) }
            guard let session = await open(r, owner: owner, emit: emit) else { return }
            emit(Event(id: r.id, event: .opened, sessionId: session.id, account: session.account))
            await withTaskCancellationHandler {
                await session.send(text, requestID: r.id, emit: emit)
            } onCancel: {
                _ = session.stop()
            }
            state.with { _ = $0.take(session.id) }
            session.close()
        }
    }

    /// Closes every session the connection opened and cancels its sign-ins. A session or sign-in still starting
    /// for it is ended as soon as it has started.
    public func closeAll(owner: Int) {
        let (mine, logins) = state.with { s -> ([AgentSession], [SignIn]) in
            s.liveOwners.remove(owner)
            let ids = s.sessions.filter { $0.value.owner == owner }.map(\.key)
            let sessions = ids.compactMap { s.take($0) }
            let logins = s.logins.values.filter { $0.owner == owner }.compactMap(\.login)
            return (sessions, logins)
        }
        for s in mine { s.close() }
        for l in logins { l.cancel() }
    }

    /// Closes every session and cancels every sign-in, for the daemon's own shutdown; nothing starts after it.
    public func closeEverything() {
        let (all, logins) = state.with { s -> ([AgentSession], [SignIn]) in
            s.shuttingDown = true
            let ids = Array(s.sessions.keys)
            return (ids.compactMap { s.take($0) }, s.logins.values.compactMap(\.login))
        }
        for s in all { s.close() }
        for l in logins { l.cancel() }
    }

    var openSessionCount: Int { state.with { $0.sessions.count } }

    /// The session, if this connection opened it: another connection's session is unknown here.
    private func session(_ r: Request, owner: Int, _ emit: Emit) -> AgentSession? {
        let found = state.with { s -> AgentSession? in
            guard let id = r.sessionId, let entry = s.sessions[id], entry.owner == owner else { return nil }
            return entry.session
        }
        guard let found else {
            emit(.error(r.id, .unknownSession, "No session \(r.sessionId ?? "(none)") on this connection."))
            return nil
        }
        return found
    }

    /// Runs `body` holding the account's gate; `refused` instead, with a busy error, while a sign-in of the account
    /// runs or when the call was cancelled before its turn came.
    private func withGate<T>(_ name: String, _ r: Request, _ emit: Emit, refused: T, _ body: () async -> T) async -> T {
        guard await gates.acquire(name) else {
            emit(.error(r.id, .busy, "\(name) is being signed in."))
            return refused
        }
        // Handed the gate as the call was cancelled: nothing starts for a caller that has gone.
        guard !Task.isCancelled else {
            await gates.release(name)
            emit(.error(r.id, .failed, "The call was cancelled."))
            return refused
        }
        let result = await body()
        await gates.release(name)
        return result
    }

    // MARK: - Accounts

    func claudeStatus(_ account: Account) async -> ClaudeCodeStatus {
        let found = await findClaude()
        return await ClaudeCode.status(claude: found?.claude, configDir: accounts.configDir(for: account),
                                       path: found?.path, inherited: inherited, run: run)
    }

    private func listAccounts(_ r: Request, _ emit: Emit) async {
        let all: [Account]
        do { all = try accounts.list() } catch {
            return emit(.error(r.id, .failed, "Could not read the accounts file: \(error)"))
        }
        var out: [AccountInfo] = []
        for a in all {
            if a.provider == Provider.claude {
                let s = await claudeStatus(a)
                out.append(AccountInfo(name: a.name, provider: a.provider, status: s.rawValue, setup: s.setupLine))
            } else if a.provider == Provider.codex {
                let s = await codexStatus(a)
                out.append(AccountInfo(name: a.name, provider: a.provider, status: s.wire, setup: s.setupLine(account: a.name)))
            } else if !(a.baseURL.flatMap(URL.init(string:)).map(OpenAIStyleClient.isSecure) ?? false) {
                // As open refuses it, so the list never calls an account ready that cannot answer.
                out.append(AccountInfo(name: a.name, provider: a.provider, status: "not_https",
                                       setup: "Connect it again with an https address", baseURL: a.baseURL))
            } else {
                do {
                    let has = try a.keyItem.flatMap(keys.read) != nil
                    out.append(AccountInfo(name: a.name, provider: a.provider, status: has ? "ready" : "no_key",
                                           setup: has ? nil : "Add the key with agent-link connect api", baseURL: a.baseURL))
                } catch {
                    out.append(AccountInfo(name: a.name, provider: a.provider, status: "keychain_error",
                                           setup: "Unlock the login Keychain (\(error))", baseURL: a.baseURL))
                }
            }
        }
        emit(Event(id: r.id, event: .accounts, accounts: out))
        emit(Event(id: r.id, event: .done))
    }

    private func connect(_ r: Request, owner: Int, _ emit: @escaping Emit) async {
        guard let name = r.account, AccountStore.validName(name) else {
            return emit(.error(r.id, .badRequest, "connect needs an account name of lowercase letters, digits and hyphens."))
        }
        guard name != Account.defaultName else {
            return emit(.error(r.id, .refused, "default is Claude Code's own sign-in; agent-link never signs it in or out."))
        }
        // A Claude or API account named codex saved before Codex accounts existed can still be connected again.
        if name == Account.codexName, r.provider == Provider.codex || (try? accounts.find(name))?.isBuiltIn != false {
            return emit(.error(r.id, .refused, "codex is Codex's own sign-in; agent-link never signs it in or out."))
        }
        switch r.provider ?? Provider.claude {
        case Provider.codex:
            guard await gates.tryAcquireSignIn(name) else {
                return emit(.error(r.id, .busy, "\(name) is being signed in, connected or removed already."))
            }
            await connectCodex(name, owner: owner, r, emit)
            await gates.release(name)
        case Provider.claude:
            if let code = r.code {
                // Only the connection that started the sign-in may finish it.
                let login = state.with { s -> ClaudeLogin? in
                    guard let entry = s.logins[name], entry.owner == owner else { return nil }
                    return entry.login as? ClaudeLogin
                }
                guard let login else {
                    return emit(.error(r.id, .badRequest, "No sign-in for \(name) is waiting on this connection."))
                }
                login.paste(code)
                return emit(Event(id: r.id, event: .done))
            }
            // The gate is taken before anything is made or started, and held until the sign-in is over.
            guard await gates.tryAcquireSignIn(name) else {
                return emit(.error(r.id, .busy, "\(name) is being signed in, connected or removed already."))
            }
            await connectClaude(name, owner: owner, r, emit)
            await gates.release(name)
        case Provider.api:
            guard let base = r.baseURL, let url = URL(string: base), url.host != nil else {
                return emit(.error(r.id, .badRequest, "connect api needs baseURL."))
            }
            guard OpenAIStyleClient.isSecure(url) else {
                return emit(.error(r.id, .badRequest,
                                   "baseURL must be https, or http only to this Mac (localhost, 127.0.0.1 or ::1)."))
            }
            guard let key = r.key, !key.isEmpty else { return emit(.error(r.id, .badRequest, "connect api needs key.")) }
            await withGate(name, r, emit, refused: ()) { connectAPI(name, base: base, key: key, r, emit) }
        default:
            emit(.error(r.id, .badRequest, "provider is claude, codex or api."))
        }
    }

    /// Adds the key as a new Keychain item, then saves the address and that item's name in one write of the
    /// accounts file. The file holds the old pair or the new one, never a mix, whatever fails or stops part way;
    /// what can be left behind is only an item nothing names.
    private func connectAPI(_ name: String, base: String, key: String, _ r: Request, _ emit: Emit) {
        let old: Account?
        do {
            old = try accounts.find(name)
            if let old, old.provider != Provider.api {
                return emit(.error(r.id, .refused, "\(name) is a \(old.provider == Provider.claude ? "Claude" : "Codex") account."))
            }
        } catch {
            return emit(.error(r.id, .failed, "Could not read the accounts file: \(error)"))
        }
        let item = Account.newKeyItem(for: name)
        do { try keys.add(key, account: item) } catch {
            return emit(.error(r.id, .failed, "The login Keychain did not take the key: \(error)"))
        }
        do {
            try accounts.add(Account(name: name, provider: Provider.api, baseURL: base, keyItem: item))
        } catch {
            let cleaned = (try? keys.delete(item)) != nil
            return emit(.error(r.id, .failed, "Could not save the account: \(error). \(name) is as it was."
                               + (cleaned ? "" : " An unused key item \(item) stays in the login Keychain.")))
        }
        // Nothing names the old item now; one that cannot be deleted is an unused item, not a wrong pairing, and
        // the call names it (never its value) so it can be deleted by hand.
        var leftover: String?
        if let previous = old?.keyItem, (try? keys.delete(previous)) == nil {
            leftover = "The old key could not be deleted; it stays in the login Keychain, unused, as service agent-link, "
                + "account \(previous)."
        }
        emit(Event(id: r.id, event: .done, message: leftover))
    }

    /// Called holding the account's gate.
    private func connectClaude(_ name: String, owner: Int, _ r: Request, _ emit: @escaping Emit) async {
        let known: Bool
        do {
            let existing = try accounts.find(name)
            if let existing, existing.provider != Provider.claude {
                return emit(.error(r.id, .refused, "\(name) is \(existing.provider == Provider.api ? "an API" : "a Codex") account."))
            }
            known = existing != nil
        } catch {
            return emit(.error(r.id, .failed, "Could not read the accounts file: \(error)"))
        }
        guard let found = await findClaude() else { return emit(.error(r.id, .notReady, "Install Claude Code")) }
        // Reserved for this connection before the folder is made or the process started.
        let reserved = state.with { s -> Bool in
            guard !s.gone(owner) else { return false }
            s.logins[name] = LoginEntry(owner: owner, login: nil)
            return true
        }
        guard reserved else { return emit(.error(r.id, .failed, "The connection closed before the sign-in started.")) }
        // Runs after the login process has ended (it is awaited below), and before the caller frees the gate.
        defer { state.with { _ = $0.logins.removeValue(forKey: name) } }
        let folder = accounts.claudeFolder(name)
        // A folder already there for an account the file does not name may hold an earlier sign-in that was never
        // saved; this call deletes it only once it is signed out.
        let existed: Bool
        do { existed = try Folders.exists(folder) } catch {
            return emit(.error(r.id, .failed, "Could not check the account's folder: \(error)"))
        }
        do { try Folders.makePrivate(folder) } catch {
            return emit(.error(r.id, .failed, "Could not make the account's folder: \(error)"))
        }
        var env = ClaudeCode.environment(from: inherited, path: found.path, configDir: folder)
        // The client opens the address; the daemon, a background agent, never opens a browser itself.
        env["BROWSER"] = "/usr/bin/true"
        let login = ClaudeLogin(claude: found.claude, environment: env, folder: folder)
        // A connection that went while the process started ends the sign-in now.
        let kept = state.with { s -> Bool in
            guard !s.gone(owner) else { return false }
            s.logins[name]?.login = login
            return true
        }
        if !kept { login.cancel() }
        await withTaskCancellationHandler {
            for await step in login.steps {
                switch step {
                case .openURL(let url): emit(Event(id: r.id, event: .openURL, url: url))
                case .pasteCode: emit(Event(id: r.id, event: .pasteCode))
                }
            }
        } onCancel: {
            login.cancel()
        }
        // The status is the process's own, read once it has ended, so nothing below runs while it can still write
        // into the folder. A cancelled call stops reading the steps early, even after Claude Code saved a sign-in.
        let code = await login.wait()
        var signedIn = false
        if code == 0 {
            signedIn = await ClaudeCode.status(claude: found.claude, configDir: folder, path: found.path,
                                               inherited: inherited, run: run) == .ready
        }
        // Asked again after the last await: a caller that went meanwhile gets no account.
        let stillWanted = !Task.isCancelled && !state.with { $0.gone(owner) }
        guard signedIn, stillWanted else {
            let why = stillWanted ? "The sign-in for \(name) did not finish." : "The call was cancelled before \(name) was saved."
            // An account that was not there before is left as it was: not signed in, and with no folder unless one
            // was there before. A login with no exit status may have saved a sign-in, by a pasted code or in the
            // browser alone, so a folder that was there before stays as it was. A login that exited 0, or a new
            // folder after one with no status, is deleted only once signed out; when that is uncertain the folder
            // stays, and connect then remove can still sign it out.
            if !known {
                if code == 0 || (code == nil && !existed) {
                    if let failed = await signOut(folder: folder, found: found) {
                        return emit(.error(r.id, .failed, "\(why) \(name) may still be signed in (\(failed)): its folder "
                                           + "stays in \(folder.path); connect \(name) again, then remove it to sign it out."))
                    }
                } else if !existed {
                    try? FileManager.default.removeItem(at: folder)
                }
            }
            return emit(.error(r.id, .failed, why))
        }
        do {
            try accounts.add(Account(name: name, provider: Provider.claude))
            emit(Event(id: r.id, event: .done))
        } catch {
            guard !known else {
                return emit(.error(r.id, .failed, "\(name) signed in again, but the accounts file could not be saved: \(error)"))
            }
            // Not in the accounts file, remove could not reach it, so the sign-in is undone here.
            let undone = await signOut(folder: folder, found: found) == nil
            emit(.error(r.id, .failed, "\(name) signed in, but the accounts file could not be saved: \(error). "
                        + (undone ? "The sign-in was undone; connect it again."
                                  : "Its sign-in stays in \(folder.path); connect \(name) again to keep or remove it.")))
        }
    }

    /// Signs the folder's account out and deletes the folder. Signed out means logout succeeded, or Claude Code
    /// said loggedIn false afterwards; a status it could not give keeps the folder. Nil when done, else why not.
    private func signOut(folder: URL, found: (claude: String, path: String?)) async -> String? {
        let env = ClaudeCode.environment(from: inherited, path: found.path, configDir: folder)
        if await run(found.claude, ["auth", "logout"], env)?.status != 0 {
            guard await ClaudeCode.loggedIn(claude: found.claude, configDir: folder, path: found.path,
                                            inherited: inherited, run: run) == false else {
                return "claude auth logout did not sign it out"
            }
        }
        do { try FileManager.default.removeItem(at: folder) } catch {
            return "it is signed out, but its folder stays: \(error)"
        }
        return nil
    }

    private func remove(_ r: Request, _ emit: Emit) async {
        guard let name = r.account else { return emit(.error(r.id, .badRequest, "remove needs account.")) }
        guard name != Account.defaultName else {
            return emit(.error(r.id, .refused, "default is Claude Code's own sign-in; agent-link never signs it out."))
        }
        if name == Account.codexName, (try? accounts.find(name))?.isBuiltIn != false {
            return emit(.error(r.id, .refused, "codex is Codex's own sign-in; agent-link never signs it out."))
        }
        await withGate(name, r, emit, refused: ()) { await removeHolding(name, r, emit) }
    }

    /// The account's record goes only once everything it kept is gone, so a removal that stopped part way can be
    /// tried again.
    private func removeHolding(_ name: String, _ r: Request, _ emit: Emit) async {
        let account: Account
        do {
            guard let found = try accounts.find(name) else {
                return emit(.error(r.id, .unknownAccount, "No account \(name)."))
            }
            account = found
        } catch {
            return emit(.error(r.id, .failed, "Could not read the accounts file: \(error)"))
        }
        let open = state.with { s -> [AgentSession] in
            let ids = s.sessions.filter { $0.value.session.account == name }.map(\.key)
            return ids.compactMap { s.take($0) }
        }
        for s in open { s.close() }
        if account.provider == Provider.claude {
            // Only ever with the account's own folder: a logout without CLAUDE_CONFIG_DIR would sign out the
            // default account.
            guard let folder = accounts.configDir(for: account), AccountStore.validName(name) else {
                return emit(.error(r.id, .refused, "\(name) has no folder of its own."))
            }
            let present: Bool
            do { present = try Folders.exists(folder) } catch {
                return emit(.error(r.id, .failed, "Could not check \(name)'s folder; the account is kept: \(error)"))
            }
            if present {
                guard let found = await findClaude() else {
                    return emit(.error(r.id, .notReady, "Install Claude Code to sign \(name) out; the account is kept."))
                }
                if let why = await signOut(folder: folder, found: found) {
                    return emit(.error(r.id, .failed, "\(name): \(why); the account is kept."))
                }
            }
            // Its sessions are closed above, so no late reading of theirs can bring the old limits back.
            do { try usage.forget(name) } catch {
                return emit(.error(r.id, .failed, "\(name) is signed out, but its usage could not be cleared: \(error)"))
            }
            state.with { _ = $0.lastUsed.removeValue(forKey: name) }
        } else if account.provider == Provider.codex {
            // Only ever with the account's own folder: a logout without CODEX_HOME would sign out ~/.codex.
            guard let folder = accounts.codexHome(for: account), AccountStore.validName(name) else {
                return emit(.error(r.id, .refused, "\(name) has no folder of its own."))
            }
            let present: Bool
            do { present = try Folders.exists(folder) } catch {
                return emit(.error(r.id, .failed, "Could not check \(name)'s folder; the account is kept: \(error)"))
            }
            if present {
                guard let found = await findCodex() else {
                    return emit(.error(r.id, .notReady, "Install Codex to sign \(name) out; the account is kept."))
                }
                if let why = await signOutCodex(folder: folder, found: found) {
                    return emit(.error(r.id, .failed, "\(name): \(why); the account is kept."))
                }
            }
            do { try usage.forget(name) } catch {
                return emit(.error(r.id, .failed, "\(name) is signed out, but its usage could not be cleared: \(error)"))
            }
            state.with { s in
                s.refused[name] = nil
                s.lastUsed[name] = nil
            }
        } else {
            do { try account.keyItem.map(keys.delete) } catch {
                return emit(.error(r.id, .failed, "Could not delete \(name)'s key; the account is kept: \(error)"))
            }
        }
        do {
            try accounts.remove(name)
            emit(Event(id: r.id, event: .done))
        } catch {
            emit(.error(r.id, .failed, "Could not save the accounts file: \(error)"))
        }
    }

    // MARK: - Codex accounts

    /// The sign-in file's date, or nil when there is none or it cannot be read.
    private func signInDate(_ home: URL?) -> Date? {
        let file = Codex.authFile(home: home, inherited: inherited)
        return (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    func codexStatus(_ account: Account) async -> CodexStatus {
        let home = accounts.codexHome(for: account)
        // A refused sign-in stays refused until a sign-in is saved again, which gives its file a new date. A sign-in
        // kept other than in a file (Codex's own, in the Keychain) has no date: Codex is asked to refresh it, and
        // the mark ends only when that refresh works.
        let date = signInDate(home)
        let mark = state.with { s -> Refused? in
            guard let mark = s.refused[account.name] else { return nil }
            if mark.signInDate != nil, mark.signInDate != date {
                s.refused[account.name] = nil
                return nil
            }
            return mark
        }
        let found = await findCodex()
        let status = await Codex.status(codex: found?.claude, home: home, root: accounts.codexRoot, path: found?.path,
                                        inherited: inherited, run: run, answerBound: codexAnswerBound,
                                        refresh: mark != nil && mark?.signInDate == nil)
        // Judged against the mark as it is now: one made while Codex was asked is newer than what it answered, and
        // only a refresh of the mark it was asked about can end that mark.
        return state.with { s -> CodexStatus in
            guard let now = s.refused[account.name] else { return status }
            if now.id == mark?.id, now.signInDate == nil, status == .ready {
                s.refused[account.name] = nil
                return .ready
            }
            return status == .ready || status == .signedOut ? .signInAgain : status
        }
    }

    /// Marks the account to sign in again: Codex refused its sign-in and could not refresh it. `signInDate` is the
    /// sign-in's date as the refused turn started, so a sign-in saved since, with a newer date, is not marked.
    private func markRefused(_ account: Account, signInDate date: Date?) {
        state.with { $0.refused[account.name] = Refused(signInDate: date) }
    }

    private func clearRefused(_ name: String) {
        state.with { _ = $0.refused.removeValue(forKey: name) }
    }

    /// A turn that started at `startedAt` completed: the sign-in worked then, which ends a mark made before it.
    private func turnCompleted(_ name: String, startedAt: Date) {
        state.with { s in if let mark = s.refused[name], mark.at < startedAt { s.refused[name] = nil } }
    }

    /// Signs an extra Codex account in through OpenAI's app-server sign-in (account/login/start, type chatgpt) in a
    /// folder of its own whose config keeps the sign-in in a file there. Called holding the account's gate. What
    /// happens to the folder after a sign-in that did not finish follows Claude's rules (docs/protocol.md).
    private func connectCodex(_ name: String, owner: Int, _ r: Request, _ emit: @escaping Emit) async {
        let known: Bool
        do {
            let existing = try accounts.find(name)
            if let existing, existing.provider != Provider.codex {
                return emit(.error(r.id, .refused, "\(name) is \(existing.provider == Provider.api ? "an API" : "a Claude") account."))
            }
            known = existing != nil
        } catch {
            return emit(.error(r.id, .failed, "Could not read the accounts file: \(error)"))
        }
        guard let found = await findCodex() else { return emit(.error(r.id, .notReady, "Install Codex")) }
        let reserved = state.with { s -> Bool in
            guard !s.gone(owner) else { return false }
            s.logins[name] = LoginEntry(owner: owner, login: nil)
            return true
        }
        guard reserved else { return emit(.error(r.id, .failed, "The connection closed before the sign-in started.")) }
        defer { state.with { _ = $0.logins.removeValue(forKey: name) } }
        let folder = accounts.codexFolder(name)
        let existed: Bool
        do { existed = try Folders.exists(folder) } catch {
            return emit(.error(r.id, .failed, "Could not check the account's folder: \(error)"))
        }
        if let why = Codex.homeProblem(folder, root: accounts.codexRoot) {
            return emit(.error(r.id, .refused, "\(name)'s folder is not used: \(why). It is left as it is."))
        }
        do {
            try Folders.makePrivate(folder)
            let config = folder.appendingPathComponent("config.toml")
            if try !Folders.exists(config) {
                try Folders.replace(config, with: Data(Codex.accountConfig.utf8))
            }
        } catch {
            if !existed { try? FileManager.default.removeItem(at: folder) }
            return emit(.error(r.id, .failed, "Could not make the account's folder: \(error)"))
        }
        var env = Codex.environment(from: inherited, path: found.path, home: folder)
        // The client opens the address; the daemon, a background agent, never opens a browser itself.
        env["BROWSER"] = "/usr/bin/true"
        let server = CodexAppServer(codex: found.claude, environment: env, folder: folder, answerBound: codexAnswerBound)
        let login = CodexLogin(server: server)
        let kept = state.with { s -> Bool in
            guard !s.gone(owner) else { return false }
            s.logins[name]?.login = login
            return true
        }
        if !kept { login.cancel() }
        let refusal = Guarded<String?>(nil)
        // true or false as account/login/completed said; nil when it never said, as when the call was cancelled.
        let completed: Bool? = await withTaskCancellationHandler {
            do {
                try await server.initialize()
                // A config that keeps the sign-in other than in a file in this folder is refused before any sign-in
                // starts: signing out is confirmed by that file being gone, and the folder must hold the whole sign-in.
                // So is one that sends the account's traffic other than to OpenAI, where signing in would go.
                let config = Codex.Inspection(accountType: nil,
                                              config: try await server.request("config/read", .object([:]))["config"]?.objectValue)
                guard config.setting("cli_auth_credentials_store")?.string == "file" else {
                    refusal.with { $0 = "\(name)'s Codex config keeps the sign-in other than in a file in its folder, "
                                       + "so agent-link does not sign it in. Its folder is left as it was." }
                    return false
                }
                guard config.throughOpenAI else {
                    refusal.with { $0 = "\(name)'s Codex config sends its traffic other than to OpenAI's own servers, "
                                       + "so agent-link does not sign it in. Its folder is left as it was." }
                    return false
                }
                let started = try await server.request("account/login/start", .object(["type": .string("chatgpt")]))
                guard let url = started["authUrl"]?.string else { return false }
                let loginID = started["loginId"]?.string
                emit(Event(id: r.id, event: .openURL, url: url))
                for await message in server.notifications where message["method"]?.string == "account/login/completed" {
                    let params = message["params"]
                    if let of = params?["loginId"]?.string, let loginID, of != loginID { continue }
                    return params?["success"]?.bool ?? false
                }
                return nil
            } catch {
                return server.hasEnded ? nil : false
            }
        } onCancel: {
            login.cancel()
        }
        // Nothing below runs while the app-server can still write into the folder.
        server.stop()
        await server.wait()
        if let refused = refusal.with({ $0 }) {
            if !existed { try? FileManager.default.removeItem(at: folder) }
            return emit(.error(r.id, .refused, refused))
        }
        var signedIn = false
        if completed == true {
            signedIn = await Codex.status(codex: found.claude, home: folder, root: accounts.codexRoot, path: found.path,
                                          inherited: inherited, run: run, answerBound: codexAnswerBound) == .ready
        }
        let stillWanted = !Task.isCancelled && !state.with { $0.gone(owner) }
        guard signedIn, stillWanted else {
            let why = stillWanted ? "The sign-in for \(name) did not finish." : "The call was cancelled before \(name) was saved."
            if !known {
                if completed == true || (completed == nil && !existed) {
                    if let failed = await signOutCodex(folder: folder, found: found) {
                        return emit(.error(r.id, .failed, "\(why) \(name) may still be signed in (\(failed)): its folder "
                                           + "stays in \(folder.path); connect \(name) again, then remove it to sign it out."))
                    }
                } else if !existed {
                    try? FileManager.default.removeItem(at: folder)
                }
            }
            return emit(.error(r.id, .failed, why))
        }
        do {
            try accounts.add(Account(name: name, provider: Provider.codex))
            clearRefused(name)
            emit(Event(id: r.id, event: .done))
        } catch {
            guard !known else {
                return emit(.error(r.id, .failed, "\(name) signed in again, but the accounts file could not be saved: \(error)"))
            }
            let undone = await signOutCodex(folder: folder, found: found) == nil
            emit(.error(r.id, .failed, "\(name) signed in, but the accounts file could not be saved: \(error). "
                        + (undone ? "The sign-in was undone; connect it again."
                                  : "Its sign-in stays in \(folder.path); connect \(name) again to keep or remove it.")))
        }
    }

    /// Signs an extra Codex account's folder out and deletes the folder. Signed out means its sign-in file is gone
    /// after codex logout, whatever logout's own status; a file still there keeps the folder. Nil when done, else
    /// why not.
    private func signOutCodex(folder: URL, found: (claude: String, path: String?)) async -> String? {
        if let why = Codex.homeProblem(folder, root: accounts.codexRoot) { return "its folder is not used: \(why)" }
        let env = Codex.environment(from: inherited, path: found.path, home: folder)
        // Signed out is judged by the sign-in file, so only a config keeping the sign-in in that file is signed out.
        // In a task of its own: a sign-in's cleanup runs after its caller was cancelled, and must still finish.
        let bound = codexAnswerBound
        let store = await Task {
            let server = CodexAppServer(codex: found.claude, environment: env, folder: folder, answerBound: bound)
            var store: String?
            if (try? await server.initialize()) != nil {
                store = (try? await server.request("config/read", .object([:])))?["config"]?["cli_auth_credentials_store"]?.string
            }
            server.stop()
            await server.wait()
            return store
        }.value
        guard store == "file" else {
            return "its Codex config does not keep the sign-in in a file in its folder, so signing it out cannot be confirmed"
        }
        let file = Codex.authFile(home: folder, inherited: inherited)
        let had: Bool
        do { had = try Folders.exists(file) } catch { return "its sign-in file could not be checked: \(error)" }
        if had {
            _ = await run(found.claude, ["logout"], env)
            do {
                if try Folders.exists(file) { return "codex logout did not sign it out" }
            } catch {
                return "its sign-in file could not be checked: \(error)"
            }
        }
        do { try FileManager.default.removeItem(at: folder) } catch {
            return "it is signed out, but its folder stays: \(error)"
        }
        return nil
    }

    // MARK: - Sessions

    private func open(_ r: Request, owner: Int, emit: Emit) async -> AgentSession? {
        if let p = r.provider, p != Provider.claude, p != Provider.codex {
            emit(.error(r.id, .badRequest, "\(r.call.rawValue) takes provider claude or codex; an API account is named by account."))
            return nil
        }
        let all: [Account]
        do { all = try accounts.list() } catch {
            emit(.error(r.id, .failed, "Could not read the accounts file: \(error)"))
            return nil
        }
        var provider = r.provider ?? Provider.claude
        // An account not listed yet goes straight to its gate: busy while its first sign-in runs, else unknown.
        var unlisted = false
        if let pinned = r.account {
            if let a = all.first(where: { $0.name == pinned }) {
                if let p = r.provider, p != a.provider {
                    emit(.error(r.id, .badRequest, "\(pinned) is a \(a.provider) account, not \(p)."))
                    return nil
                }
                provider = a.provider
            } else {
                unlisted = true
            }
        }
        if !unlisted, provider != Provider.codex, (r.model ?? "").isEmpty {
            emit(.error(r.id, .badRequest, "\(r.call.rawValue) needs model."))
            return nil
        }
        let id = UUID().uuidString.lowercased()
        func opened(_ result: Result<AgentSession, OpenFailure>) -> AgentSession? {
            switch result {
            case .success(let session): return session
            case .failure(let f):
                emit(.error(r.id, f.code, f.message))
                return nil
            }
        }
        // An unlisted account's provider is known only under its gate, where it is checked against the request's.
        guard !unlisted, Provider.routed.contains(provider) else {
            return opened(await openOn(r.account ?? Account.defaultName, provider: unlisted ? r.provider : provider,
                                       r, owner: owner, id: id, requireRoom: false))
        }
        let order = order(provider, pinned: r.account, excluding: nil, among: all)
        guard order.count > 1 else {
            return opened(await openOn(order.first?.name ?? Account.defaultName, provider: provider, r, owner: owner,
                                       id: id, requireRoom: false))
        }
        // Each account in turn, judged under its gate as it is then (ready, with room, its Codex limits read fresh);
        // one busy, gone, not ready or without room gives way to the next.
        var firstReady: String?
        for account in order {
            let result = await openOn(account.name, provider: provider, r, owner: owner, id: id, requireRoom: true)
            if case .failure(let f) = result, f.givesWay {
                if f.ready, firstReady == nil { firstReady = account.name }
                continue
            }
            return opened(result)
        }
        // None healthy: the first ready account, else the first in order, whose session says what is wrong.
        return opened(await openOn(firstReady ?? order[0].name, provider: provider, r, owner: owner, id: id,
                                   requireRoom: false))
    }

    /// Opens the session on one account, holding the account's gate from reading it to registering the session, so
    /// a removal either ends this session or finds the account gone. `provider` is the one the request resolved
    /// to, checked against the account as it is under the gate.
    private func openOn(_ name: String, provider: String?, _ r: Request, owner: Int, id: String,
                        requireRoom: Bool) async -> Result<AgentSession, OpenFailure> {
        guard await gates.acquire(name) else {
            return .failure(OpenFailure(.busy, "\(name) is being signed in.", givesWay: true))
        }
        let result = await openHolding(name, provider: provider, r, owner: owner, id: id, requireRoom: requireRoom)
        await gates.release(name)
        return result
    }

    private func openHolding(_ name: String, provider: String?, _ r: Request, owner: Int, id: String,
                             requireRoom: Bool) async -> Result<AgentSession, OpenFailure> {
        // Handed the gate as the call was cancelled: nothing starts for a caller that has gone.
        guard !Task.isCancelled else { return .failure(OpenFailure(.failed, "The call was cancelled.")) }
        let found: Account?
        do { found = try accounts.find(name) } catch {
            return .failure(OpenFailure(.failed, "Could not read the accounts file: \(error)"))
        }
        guard let account = found else {
            return .failure(OpenFailure(.unknownAccount, "No account \(name).", givesWay: true))
        }
        if let provider, provider != account.provider {
            return .failure(OpenFailure(.badRequest, "\(name) is a \(account.provider) account, not \(provider)."))
        }
        // Listed only once its sign-in ended: checked here as it was for a listed account.
        if account.provider != Provider.codex, (r.model ?? "").isEmpty {
            return .failure(OpenFailure(.badRequest, "\(r.call.rawValue) needs model."))
        }
        if requireRoom, let refusal = await unhealthy(account) { return .failure(refusal) }
        let made = await makeSession(account, r, history: [], requireRoom: requireRoom)
        guard case .success(let inner) = made else { return made }
        let session: AgentSession
        if Provider.routed.contains(account.provider) {
            session = RoutedSession(id: id, provider: account.provider, inner: inner, move: { [weak self] from, history, install in
                await self?.move(r, provider: account.provider, from: from, history: history, install: install)
            }, touched: { [weak self] name in
                self?.state.with { $0.lastUsed[name] = Date() }
            })
        } else {
            session = inner
        }
        // A connection that went while the session started gets no session; its process ends here.
        let kept = state.with { s -> Bool in
            guard !s.gone(owner) else { return false }
            s.sessions[session.id] = Entry(session: session, owner: owner)
            return true
        }
        guard kept else {
            session.close()
            return .failure(OpenFailure(.failed, "The connection closed while the session opened."))
        }
        return .success(session)
    }

    /// The provider's accounts in the order a session tries them: a pinned one first, then the others in the
    /// router's order.
    private func order(_ provider: String, pinned: String?, excluding: String?, among all: [Account]) -> [Account] {
        let mine = all.filter { $0.provider == provider && $0.name != excluding }
        let readings = Dictionary(usage.usage(for: mine).map { ($0.account, $0) }, uniquingKeysWith: { a, _ in a })
        let used = state.with { $0.lastUsed }
        let others = mine.filter { $0.name != pinned }
        let ranked = Router.rank(others.map { Router.Candidate(name: $0.name, usage: readings[$0.name], lastUsed: used[$0.name]) })
        let names = (pinned.map { [$0] } ?? []) + ranked
        return names.compactMap { name in mine.first { $0.name == name } }
    }

    /// Why a routed account cannot take a session now (not ready, or its last reading leaves no room), as a
    /// failure that gives way; nil when it can. Called holding the account's gate.
    private func unhealthy(_ account: Account) async -> OpenFailure? {
        let ready = account.provider == Provider.codex ? await codexStatus(account) == .ready
                                                       : await claudeStatus(account) == .ready
        guard ready else { return OpenFailure(.notReady, "\(account.name) is not ready.", givesWay: true) }
        guard Router.room(usage.usage(for: [account]).first) > 0 else {
            return OpenFailure(.failed, "\(account.name) has no room.", givesWay: true, ready: true)
        }
        return nil
    }

    /// Moves a routed session to another healthy account of its provider with its conversation, at the end of a turn
    /// that ended on the provider's limit. Each account is tried in the router's order; holding its gate, it is
    /// judged as it is then, its session made with its limits read fresh, and installed, so a removal of it either
    /// ends the moved session or comes after. The account moved to, or nil.
    private func move(_ r: Request, provider: String, from: String, history: [HistoryEntry],
                      install: @escaping @Sendable (AgentSession) -> Bool) async -> String? {
        guard let all = try? accounts.list() else { return nil }
        for candidate in order(provider, pinned: nil, excluding: from, among: all) {
            guard await gates.acquire(candidate.name) else { continue }
            var made: AgentSession?
            if !Task.isCancelled, let account = try? accounts.find(candidate.name), account.provider == provider,
               await unhealthy(account) == nil,
               case .success(let next) = await makeSession(account, r, history: history, requireRoom: true) {
                made = next
            }
            let installed = made.map(install)
            if installed == false { made?.close() }
            await gates.release(candidate.name)
            if installed == true { return candidate.name }
            // The session closed meanwhile: nowhere to move it.
            if installed == false { return nil }
        }
        return nil
    }

    struct OpenFailure: Error {
        let code: ErrorCode
        let message: String
        /// The account cannot take the session now (busy, gone, not ready, no room), so the next one is tried.
        let givesWay: Bool
        /// It gave way only for want of room: it is ready, and takes the session when none has room.
        let ready: Bool
        init(_ code: ErrorCode, _ message: String, givesWay: Bool = false, ready: Bool = false) {
            self.code = code; self.message = message; self.givesWay = givesWay; self.ready = ready
        }
    }

    /// One account's own session, started warm, for an open or a move. Called holding the account's gate.
    /// With `requireRoom`, a Codex account whose fresh limits leave no room gives way before the thread gets anything.
    private func makeSession(_ account: Account, _ r: Request, history: [HistoryEntry],
                             requireRoom: Bool = false) async -> Result<AgentSession, OpenFailure> {
        let id = UUID().uuidString.lowercased()
        let name = account.name
        if account.provider == Provider.api {
            guard let base = account.baseURL.flatMap(URL.init(string:)) else {
                return .failure(OpenFailure(.failed, "\(name) has no base URL."))
            }
            // Also checked here, so an accounts file written by hand never sends the key in the clear.
            guard OpenAIStyleClient.isSecure(base) else {
                return .failure(OpenFailure(.refused, "\(name)'s base URL is not https; connect it again with an https address."))
            }
            let key: String?
            do { key = try account.keyItem.flatMap(keys.read) } catch {
                return .failure(OpenFailure(.failed, "Could not read \(name)'s key: \(error)"))
            }
            guard let key else { return .failure(OpenFailure(.noKey, "No key for \(name) in the login Keychain.")) }
            return .success(APISession(id: id, account: name, client: OpenAIStyleClient(baseURL: base, model: r.model ?? "", token: key),
                                       system: r.system))
        }
        let folder: URL
        let owns: Bool
        if let cwd = r.cwd {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
                return .failure(OpenFailure(.badRequest, "cwd \(cwd) is not a folder."))
            }
            folder = URL(fileURLWithPath: cwd)
            owns = false
        } else {
            // A fresh empty folder, so the agent reads no project's files or instructions.
            folder = home.appendingPathComponent("sessions").appendingPathComponent(id)
            do { try Folders.makePrivate(folder) } catch {
                return .failure(OpenFailure(.failed, "Could not make the session's folder: \(error)"))
            }
            owns = true
        }
        let run = self.run
        let inherited = self.inherited
        if account.provider == Provider.codex {
            guard let codex = await findCodex() else {
                if owns { try? FileManager.default.removeItem(at: folder) }
                return .failure(OpenFailure(.notReady, CodexStatus.notFound.setupLine(account: name)!))
            }
            let codexHome = accounts.codexHome(for: account)
            let root = accounts.codexRoot
            if let codexHome, let why = Codex.homeProblem(codexHome, root: root) {
                if owns { try? FileManager.default.removeItem(at: folder) }
                return .failure(OpenFailure(.notReady, "\(name)'s folder is not used: \(why).", givesWay: true))
            }
            let env = Codex.environment(from: inherited, path: codex.path, home: codexHome)
            if let problem = await Codex.versionProblem(codex: codex.claude, environment: env, run: run) {
                if owns { try? FileManager.default.removeItem(at: folder) }
                return .failure(OpenFailure(.notReady, problem.setupLine(account: name)!, givesWay: true))
            }
            var base: [String: JSONValue] = [
                "cwd": .string(folder.path), "approvalPolicy": .string("never"), "sandbox": .string("read-only"),
                "ephemeral": .bool(true),
            ]
            if let model = r.model, !model.isEmpty { base["model"] = .string(model) }
            if let system = r.system { base["baseInstructions"] = .string(system) }
            let (servers, tools, effort, threadBase, bound) = (r.mcpServers, r.allowedTools, r.effort, base, codexAnswerBound)
            let session = CodexSession(
                id: id, account: name, folder: folder, ownsFolder: owns, extraHome: codexHome != nil, usage: usage,
                history: history, interruptGrace: interruptGrace,
                launch: { CodexAppServer(codex: codex.claude, environment: env, folder: folder, answerBound: bound) },
                threadParams: { configured in
                    var p = threadBase
                    p["config"] = .object(try Codex.configOverrides(mcpServers: servers, allowedTools: tools, effort: effort,
                                                                    configuredServers: configured))
                    return .object(p)
                },
                status: { [weak self] in await self?.codexStatus(account) ?? .notFound },
                signIn: { [weak self] in self?.signInDate(codexHome) },
                refused: { [weak self] date in self?.markRefused(account, signInDate: date) },
                recovered: { [weak self] startedAt in self?.turnCompleted(name, startedAt: startedAt) },
                homeProblem: { codexHome.flatMap { Codex.homeProblem($0, root: root) } })
            do { try await session.start(requireRoom: requireRoom) } catch {
                session.close()
                switch error {
                case is CodexNoRoom:
                    return .failure(OpenFailure(.failed, "\(name) has no room.", givesWay: true, ready: true))
                case let refused as CodexServersRefused:
                    return .failure(OpenFailure(.badRequest, refused.description))
                // A move a close cancelled: each of Codex's requests throws this once its caller is cancelled, so
                // no status check starts another Codex for it.
                case is CancellationError:
                    return .failure(OpenFailure(.failed, "The call was cancelled."))
                case let notReady as CodexNotReady:
                    let st = notReady.status
                    return .failure(OpenFailure(.notReady, st.setupLine(account: name) ?? st.wire, givesWay: true))
                default:
                    let st = await codexStatus(account)
                    if st != .ready { return .failure(OpenFailure(.notReady, st.setupLine(account: name) ?? st.wire, givesWay: true)) }
                    return .failure(OpenFailure(.failed, "Codex did not start the session: \(error)"))
                }
            }
            return .success(session)
        }
        guard let claude = await findClaude() else {
            if owns { try? FileManager.default.removeItem(at: folder) }
            return .failure(OpenFailure(.notReady, ClaudeCodeStatus.notFound.setupLine!))
        }
        let configDir = accounts.configDir(for: account)
        let args = ClaudeCode.arguments(model: r.model ?? "", systemPrompt: r.system ?? "", mcpServers: r.mcpServers,
                                        allowedTools: r.allowedTools, effort: r.effort)
        let env = ClaudeCode.environment(from: inherited, path: claude.path, configDir: configDir)
        return .success(ClaudeSession(id: id, account: name, claude: claude.claude, arguments: args, environment: env,
                                      folder: folder, ownsFolder: owns, usage: usage, interruptGrace: interruptGrace,
                                      history: history) {
            await ClaudeCode.status(claude: claude.claude, configDir: configDir, path: claude.path,
                                    inherited: inherited, run: run)
        })
    }
}

/// A Codex sign-in: the app-server running it. Cancelling stops the app-server, which ends its sign-in.
final class CodexLogin: SignIn, @unchecked Sendable {
    let server: CodexAppServer
    init(server: CodexAppServer) { self.server = server }
    func cancel() { server.stop() }
}
