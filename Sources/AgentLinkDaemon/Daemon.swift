import AgentLink
import Foundation
import Subprocess
import System

/// What every call does. The socket server hands each request line here with the connection it came on; the
/// events go back through `emit`. Sessions belong to the connection that opened them and are closed with it, so a
/// client that goes away never leaves a warm Claude Code behind.
public final class Daemon: @unchecked Sendable {
    public typealias FindClaude = @Sendable () async -> (claude: String, path: String?)?

    public let home: URL
    public let accounts: AccountStore
    public let usage: UsageStore
    let keys: KeyStoring
    let findClaude: FindClaude
    let run: ClaudeCode.Run
    let interruptGrace: Duration
    let inherited: [String: String]

    private let sessions = Guarded<[String: (session: AgentSession, owner: Int)]>([:])
    private let logins = Guarded<[String: ClaudeLogin]>([:])

    /// `claude` nil asks the login shell once where Claude Code is. `environment` is what Claude Code inherits
    /// before the adapter's own changes.
    public init(home: URL, claude: String? = nil, keys: KeyStoring = KeychainKeys(), run: @escaping ClaudeCode.Run = ClaudeCode.run,
                interruptGrace: Duration = .seconds(3),
                environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.home = home
        accounts = AccountStore(home: home)
        usage = UsageStore(home: home)
        self.keys = keys
        self.run = run
        self.interruptGrace = interruptGrace
        inherited = environment
        if let claude {
            findClaude = { (claude, nil) }
        } else {
            let found = Task { await ClaudeCode.find(run: run) }
            findClaude = { await found.value.map { ($0.claude, $0.path) } }
        }
    }

    public func handle(_ r: Request, owner: Int, emit: @escaping Emit) async {
        switch r.call {
        case .accounts: await listAccounts(r, emit)
        case .connect: await connect(r, emit)
        case .remove: await remove(r, emit)
        case .usage:
            let names = accounts.list().filter { $0.provider == Provider.claude }.map(\.name)
            emit(Event(id: r.id, event: .usage, usage: usage.usage(for: names)))
            emit(Event(id: r.id, event: .done))
        case .open:
            if let session = await open(r, owner: owner, emit: emit) {
                emit(Event(id: r.id, event: .opened, sessionId: session.id))
                emit(Event(id: r.id, event: .done, sessionId: session.id))
            }
        case .send:
            guard let session = session(r, emit) else { return }
            guard let text = r.text else { return emit(.error(r.id, .badRequest, "send needs text.")) }
            await session.send(text, requestID: r.id, emit: emit)
        case .steer:
            guard let session = session(r, emit) else { return }
            guard let text = r.text else { return emit(.error(r.id, .badRequest, "steer needs text.")) }
            if session.steer(text) {
                emit(Event(id: r.id, event: .done, sessionId: session.id))
            } else {
                emit(.error(r.id, .noTurn, "No turn is running in this session."))
            }
        case .stop:
            guard let session = session(r, emit) else { return }
            _ = session.stop()
            emit(Event(id: r.id, event: .done, sessionId: session.id))
        case .close:
            guard let id = r.sessionId, let entry = sessions.with({ $0.removeValue(forKey: id) }) else {
                return emit(.error(r.id, .unknownSession, "No session \(r.sessionId ?? "(none)")."))
            }
            entry.session.close()
            emit(Event(id: r.id, event: .done, sessionId: id))
        case .run:
            guard let text = r.text else { return emit(.error(r.id, .badRequest, "run needs text.")) }
            guard let session = await open(r, owner: owner, emit: emit) else { return }
            emit(Event(id: r.id, event: .opened, sessionId: session.id))
            await withTaskCancellationHandler {
                await session.send(text, requestID: r.id, emit: emit)
            } onCancel: {
                _ = session.stop()
            }
            sessions.with { _ = $0.removeValue(forKey: session.id) }
            session.close()
        }
    }

    /// Closes every session the connection opened and cancels its pending logins' calls.
    public func closeAll(owner: Int) {
        let mine = sessions.with { all -> [AgentSession] in
            let ids = all.filter { $0.value.owner == owner }.map(\.key)
            return ids.compactMap { all.removeValue(forKey: $0)?.session }
        }
        for s in mine { s.close() }
    }

    /// Closes every session, for the daemon's own shutdown.
    public func closeEverything() {
        let all = sessions.with { all -> [AgentSession] in defer { all = [:] }; return all.values.map(\.session) }
        for s in all { s.close() }
        for l in logins.with({ Array($0.values) }) { l.cancel() }
    }

    var openSessionCount: Int { sessions.with { $0.count } }

    private func session(_ r: Request, _ emit: Emit) -> AgentSession? {
        guard let id = r.sessionId, let s = sessions.with({ $0[id]?.session }) else {
            emit(.error(r.id, .unknownSession, "No session \(r.sessionId ?? "(none)")."))
            return nil
        }
        return s
    }

    // MARK: - Accounts

    func claudeStatus(_ account: Account) async -> ClaudeCodeStatus {
        let found = await findClaude()
        return await ClaudeCode.status(claude: found?.claude, configDir: accounts.configDir(for: account),
                                       path: found?.path, run: run)
    }

    private func listAccounts(_ r: Request, _ emit: Emit) async {
        var out: [AccountInfo] = []
        for a in accounts.list() {
            if a.provider == Provider.claude {
                let s = await claudeStatus(a)
                out.append(AccountInfo(name: a.name, provider: a.provider, status: s.rawValue, setup: s.setupLine))
            } else {
                let has = keys.read(a.name) != nil
                out.append(AccountInfo(name: a.name, provider: a.provider, status: has ? "ready" : "no_key",
                                       setup: has ? nil : "Add the key with agent-link connect api", baseURL: a.baseURL))
            }
        }
        emit(Event(id: r.id, event: .accounts, accounts: out))
        emit(Event(id: r.id, event: .done))
    }

    private func connect(_ r: Request, _ emit: @escaping Emit) async {
        guard let name = r.account, AccountStore.validName(name) else {
            return emit(.error(r.id, .badRequest, "connect needs an account name of lowercase letters, digits and hyphens."))
        }
        guard name != Account.defaultName else {
            return emit(.error(r.id, .refused, "default is Claude Code's own sign-in; agent-link never signs it in or out."))
        }
        switch r.provider ?? Provider.claude {
        case Provider.claude:
            if let code = r.code {
                guard let login = logins.with({ $0[name] }) else {
                    return emit(.error(r.id, .badRequest, "No sign-in is waiting for \(name)."))
                }
                login.paste(code)
                return emit(Event(id: r.id, event: .done))
            }
            await connectClaude(name, r, emit)
        case Provider.api:
            guard accounts.find(name)?.provider != Provider.claude else {
                return emit(.error(r.id, .refused, "\(name) is a Claude account."))
            }
            guard let base = r.baseURL, let url = URL(string: base), url.scheme == "https" || url.scheme == "http" else {
                return emit(.error(r.id, .badRequest, "connect api needs baseURL."))
            }
            guard let key = r.key, !key.isEmpty else { return emit(.error(r.id, .badRequest, "connect api needs key.")) }
            guard keys.save(key, account: name) else {
                return emit(.error(r.id, .failed, "The login Keychain did not take the key."))
            }
            do {
                try accounts.add(Account(name: name, provider: Provider.api, baseURL: base))
                emit(Event(id: r.id, event: .done))
            } catch {
                emit(.error(r.id, .failed, "Could not save the account: \(error)"))
            }
        default:
            emit(.error(r.id, .badRequest, "provider is claude or api."))
        }
    }

    private func connectClaude(_ name: String, _ r: Request, _ emit: @escaping Emit) async {
        if let existing = accounts.find(name), existing.provider != Provider.claude {
            return emit(.error(r.id, .refused, "\(name) is an API account."))
        }
        guard let found = await findClaude() else { return emit(.error(r.id, .notReady, "Install Claude Code")) }
        let folder = accounts.claudeFolder(name)
        let known = accounts.find(name) != nil
        do { try Folders.makePrivate(folder) } catch {
            return emit(.error(r.id, .failed, "Could not make the account's folder: \(error)"))
        }
        var env = ClaudeCode.environment(from: inherited, path: found.path, configDir: folder)
        // The client opens the address; the daemon, a background agent, never opens a browser itself.
        env["BROWSER"] = "/usr/bin/true"
        let login = ClaudeLogin(claude: found.claude, environment: env, folder: folder)
        let raced = logins.with { all -> Bool in
            if all[name] != nil { return true }
            all[name] = login
            return false
        }
        if raced {
            login.cancel()
            return emit(.error(r.id, .busy, "A sign-in for \(name) is already running."))
        }
        defer { logins.with { _ = $0.removeValue(forKey: name) } }
        var status: Int32?? = .none
        await withTaskCancellationHandler {
            for await step in login.steps {
                switch step {
                case .openURL(let url): emit(Event(id: r.id, event: .openURL, url: url))
                case .pasteCode: emit(Event(id: r.id, event: .pasteCode))
                case .ended(let s): status = .some(s)
                }
            }
        } onCancel: {
            login.cancel()
        }
        let signedIn: Bool
        if case .some(.some(0)) = status {
            let account = Account(name: name, provider: Provider.claude)
            signedIn = await ClaudeCode.status(claude: found.claude, configDir: folder, path: found.path, run: run) == .ready
            if signedIn { try? accounts.add(account) }
        } else {
            signedIn = false
        }
        if signedIn {
            emit(Event(id: r.id, event: .done))
        } else {
            // A sign-in that did not finish leaves nothing behind for an account that was not there before.
            if !known { try? FileManager.default.removeItem(at: folder) }
            emit(.error(r.id, .failed, "The sign-in for \(name) did not finish."))
        }
    }

    private func remove(_ r: Request, _ emit: Emit) async {
        guard let name = r.account else { return emit(.error(r.id, .badRequest, "remove needs account.")) }
        guard name != Account.defaultName else {
            return emit(.error(r.id, .refused, "default is Claude Code's own sign-in; agent-link never signs it out."))
        }
        guard let account = accounts.find(name) else { return emit(.error(r.id, .unknownAccount, "No account \(name).")) }
        let open = sessions.with { all -> [AgentSession] in
            let ids = all.filter { $0.value.session.account == name }.map(\.key)
            return ids.compactMap { all.removeValue(forKey: $0)?.session }
        }
        for s in open { s.close() }
        if account.provider == Provider.claude {
            // Only ever with the account's own folder: a logout without CLAUDE_CONFIG_DIR would sign out the
            // default account.
            guard let folder = accounts.configDir(for: account), AccountStore.validName(name) else {
                return emit(.error(r.id, .refused, "\(name) has no folder of its own."))
            }
            if let found = await findClaude() {
                let env = ClaudeCode.environment(from: inherited, path: found.path, configDir: folder)
                _ = await run(found.claude, ["auth", "logout"], env)
            }
            try? FileManager.default.removeItem(at: folder)
            usage.forget(name)
        } else {
            keys.delete(name)
        }
        do {
            try accounts.remove(name)
            emit(Event(id: r.id, event: .done))
        } catch {
            emit(.error(r.id, .failed, "Could not save the accounts: \(error)"))
        }
    }

    // MARK: - Sessions

    private func open(_ r: Request, owner: Int, emit: Emit) async -> AgentSession? {
        let name = r.account ?? Account.defaultName
        guard let account = accounts.find(name) else {
            emit(.error(r.id, .unknownAccount, "No account \(name)."))
            return nil
        }
        guard let model = r.model, !model.isEmpty else {
            emit(.error(r.id, .badRequest, "\(r.call.rawValue) needs model."))
            return nil
        }
        let id = UUID().uuidString.lowercased()
        let session: AgentSession
        if account.provider == Provider.claude {
            guard let found = await findClaude() else {
                emit(.error(r.id, .notReady, ClaudeCodeStatus.notFound.setupLine!))
                return nil
            }
            let folder: URL
            let owns: Bool
            if let cwd = r.cwd {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
                    emit(.error(r.id, .badRequest, "cwd \(cwd) is not a folder."))
                    return nil
                }
                folder = URL(fileURLWithPath: cwd)
                owns = false
            } else {
                // A fresh empty folder, so Claude Code reads no project's files or instructions.
                folder = home.appendingPathComponent("sessions").appendingPathComponent(id)
                do { try Folders.makePrivate(folder) } catch {
                    emit(.error(r.id, .failed, "Could not make the session's folder: \(error)"))
                    return nil
                }
                owns = true
            }
            let configDir = accounts.configDir(for: account)
            let args = ClaudeCode.arguments(model: model, systemPrompt: r.system ?? "", mcpServers: r.mcpServers,
                                            allowedTools: r.allowedTools, effort: r.effort)
            let env = ClaudeCode.environment(from: inherited, path: found.path, configDir: configDir)
            let run = self.run
            session = ClaudeSession(id: id, account: name, claude: found.claude, arguments: args, environment: env,
                                    folder: folder, ownsFolder: owns, usage: usage, interruptGrace: interruptGrace) {
                await ClaudeCode.status(claude: found.claude, configDir: configDir, path: found.path, run: run)
            }
        } else {
            guard let base = account.baseURL.flatMap(URL.init(string:)) else {
                emit(.error(r.id, .failed, "\(name) has no base URL."))
                return nil
            }
            guard let key = keys.read(name) else {
                emit(.error(r.id, .noKey, "No key for \(name) in the login Keychain."))
                return nil
            }
            session = APISession(id: id, account: name, client: OpenAIStyleClient(baseURL: base, model: model, token: key),
                                 system: r.system)
        }
        sessions.with { $0[id] = (session, owner) }
        return session
    }
}
