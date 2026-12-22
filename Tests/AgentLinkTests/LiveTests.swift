import AgentLink
@testable import AgentLinkDaemon
import Foundation
import Security
import Testing

// The end-to-end checks on the real Claude Code and login Keychain. Each uses something real - the Claude one runs
// on Claude Haiku through this Mac's own Claude Code sign-in and costs a few short turns of the plan - so each runs
// only on its own switch:
//   AGENT_LINK_LIVE=1 make test            (Claude: warm session, stop, steer; five short Haiku turns)
//   AGENT_LINK_LIVE_LOGIN=1 make test      (Claude: a sign-in started up to its link, then cancelled)
//   AGENT_LINK_LIVE_KEYCHAIN=1 make test   (API key: one throwaway login Keychain item, a stub server on loopback)
//   AGENT_LINK_LIVE_CODEX=1 make test      (Codex: six short gpt-6-luna turns on this Mac's own Codex sign-in)
//   AGENT_LINK_LIVE_CODEX_LOGIN=1 make test (Codex: a sign-in in a scratch folder up to its link, then cancelled)
// AGENT_LINK_LIVE_OUT names a folder for each check's event transcript.

let live = ProcessInfo.processInfo.environment["AGENT_LINK_LIVE"] == "1"
let liveLogin = ProcessInfo.processInfo.environment["AGENT_LINK_LIVE_LOGIN"] == "1"
let liveKeychain = ProcessInfo.processInfo.environment["AGENT_LINK_LIVE_KEYCHAIN"] == "1"
let liveCodex = ProcessInfo.processInfo.environment["AGENT_LINK_LIVE_CODEX"] == "1"
let liveCodexLogin = ProcessInfo.processInfo.environment["AGENT_LINK_LIVE_CODEX_LOGIN"] == "1"

/// Writes one check's lines to AGENT_LINK_LIVE_OUT/<name>.jsonl, when set.
func keep(_ name: String, _ lines: [String]) {
    guard let out = ProcessInfo.processInfo.environment["AGENT_LINK_LIVE_OUT"] else { return }
    try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    try? (lines.joined(separator: "\n") + "\n").write(toFile: out + "/" + name + ".jsonl", atomically: true, encoding: .utf8)
}

func lines(_ events: [Event]) -> [String] { events.map { oneLine($0) } }

func oneLine<T: Encodable>(_ value: T) -> String {
    ((try? Wire.line(value)).map { String(decoding: $0.dropLast(), as: UTF8.self) }) ?? "(not encodable)"
}

/// The pids of the claude processes started with this exact system prompt.
func claudePids(marker: String) -> [String] {
    let p = Process()
    let out = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-f", marker]
    p.standardOutput = out
    try? p.run()
    p.waitUntilExit()
    return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .split(separator: "\n").map(String.init)
}

@Suite(.serialized, .enabled(if: live), .timeLimit(.minutes(3))) struct LiveClaudeTests {
    let model = "claude-haiku-5-5"

    /// A daemon on a scratch home that finds claude through the login shell, as under launchd. The inherited
    /// environment is this process's own, CLAUDE_CONFIG_DIR included when the shell set one: the default account
    /// must run without it.
    func start() throws -> (SocketServer, AgentLinkClient, URL) {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("al-live-" + UUID().uuidString.prefix(6))
        let daemon = Daemon(home: home)
        let server = SocketServer(path: home.appendingPathComponent("agent-link.sock").path, daemon: daemon)
        try server.start()
        return (server, try AgentLinkClient(socket: URL(fileURLWithPath: server.path)), home)
    }

    /// Five turns: two short ones, a long one stopped, and a long one steered, whose steer words are the fifth.
    /// The steered turn, after the stop, also shows the session still answers once a turn was stopped.
    @Test func aSessionStaysWarmStopsAndSteers() async throws {
        let (server, client, home) = try start()
        defer { client.close(); server.stop(); try? FileManager.default.removeItem(at: home) }
        let marker = "agent-link-live-" + UUID().uuidString.prefix(8)
        let (id, account) = try await client.openSession(model: model,
                                                         system: "You are a test of a tool. Answer briefly. Marker \(marker).")
        // With no account named, a Claude session opens on Claude Code's own sign-in, the only Claude account here.
        #expect(account == "default")
        var kept = ["opened on: \(account ?? "none")"]
        let one = await drain(client.send(id, "Reply with only the word: one"))
        let pid = claudePids(marker: marker)
        let two = await drain(client.send(id, "Reply with only the word: two"))
        kept += lines(one.events) + lines(two.events) + ["pids after turn 1: \(pid), after turn 2: \(claudePids(marker: marker))"]
        #expect(text(one.events).lowercased().contains("one"))
        #expect(text(two.events).lowercased().contains("two"))
        #expect(pid.count == 1)
        #expect(claudePids(marker: marker) == pid)

        // Stop: a long reply, stopped after its first words.
        let long = "Count from 1 to 300 in words, one number per line, with nothing else."
        let stopped = Task { await drain(client.send(id, long)) }
        try await Task.sleep(for: .seconds(4))
        let stopAt = Date()
        try await client.stop(id)
        let s = await stopped.value
        let took = Date().timeIntervalSince(stopAt)
        kept += lines(s.events) + ["stop to end: \(took) s; pids: \(claudePids(marker: marker))"]
        #expect(s.events.first { $0.event == .cutOff }?.reason == "stopped")
        #expect(s.events.last?.event == .done)

        // Steer: a long reply, redirected after its first words.
        let steered = Task { await drain(client.send(id, long)) }
        try await Task.sleep(for: .seconds(4))
        try await client.steer(id, "Stop counting. Reply with only the word: steered")
        let st = await steered.value
        kept += lines(st.events) + ["pids after steer: \(claudePids(marker: marker))"]
        keep("session", kept)
        #expect(st.error == nil)
        #expect(text(st.events).lowercased().contains("steered"))
        #expect(st.events.last?.event == .done)
        try await client.close(id)
        try await Task.sleep(for: .seconds(2))
        #expect(claudePids(marker: marker).isEmpty)
    }
}


/// Starts a real sign-in, so it runs only on its own switch.
@Suite(.serialized, .enabled(if: liveLogin), .timeLimit(.minutes(3))) struct LiveLoginTests {
    /// Up to the sign-in link only: the login is cancelled before any code, so no account is signed in and the
    /// default sign-in is untouched. The account list is read with usage, which reads only agent-link's own
    /// accounts file: accounts would ask Claude Code for the default sign-in's status.
    @Test func connectReachesTheSignInLinkAndCancellingLeavesNothing() async throws {
        // Whether the daemon signs the new folder out depends on how the cancelled login ends: with a failed exit
        // status the folder could hold no sign-in and is deleted at once; with none it is signed out first. The
        // live check covers the real login up to its link only, so auth logout and auth status answer from this
        // stand-in, as a sign-out that succeeded, and the real claude runs only to be found and to start the login.
        let cleanup = Guarded<[[String]]>([])
        let run: ClaudeCode.Run = { executable, arguments, environment in
            if arguments.starts(with: ["auth", "logout"]) || arguments.starts(with: ["auth", "status"]) {
                cleanup.with { $0.append(arguments + [environment["CLAUDE_CONFIG_DIR"] ?? "no CLAUDE_CONFIG_DIR"]) }
                return arguments[1] == "logout" ? (0, "") : (0, #"{"loggedIn": false}"#)
            }
            return await ClaudeCode.run(executable, arguments, environment)
        }
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("al-live-" + UUID().uuidString.prefix(6))
        let server = SocketServer(path: home.appendingPathComponent("agent-link.sock").path, daemon: Daemon(home: home, run: run))
        try server.start()
        let client = try AgentLinkClient(socket: URL(fileURLWithPath: server.path))
        defer { server.stop(); try? FileManager.default.removeItem(at: home) }
        let before = try await client.usage().map(\.account)
        var events: [Event] = []
        do {
            for try await e in client.call(Request(id: client.nextID(), call: .connect, account: "e2e-probe", provider: "claude")) {
                events.append(e)
                if e.event == .pasteCode { break }
            }
        } catch {}
        let folder = home.appendingPathComponent("accounts/claude/e2e-probe")
        let mode = (try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber)?.intValue
        client.close()
        let again = try AgentLinkClient(socket: URL(fileURLWithPath: server.path))
        defer { again.close() }
        // The sign-in holds the account until its cleanup has ended; remove is busy until then, and the bound is
        // past the 15-second limit each cleanup command has.
        var removing = await drain(again.call(Request(id: again.nextID(), call: .remove, account: "e2e-probe")))
        for _ in 0..<200 where removing.error?.code == "busy" {
            try await Task.sleep(for: .milliseconds(200))
            removing = await drain(again.call(Request(id: again.nextID(), call: .remove, account: "e2e-probe")))
        }
        let after = try await again.usage().map(\.account)
        // The sign-in address's query holds a one-time state and challenge; only its start is kept.
        keep("connect", events.map { "\($0.event.rawValue) \($0.url.map { String($0.prefix(40)) + "…" } ?? "")" }
             + ["folder mode while waiting: \(mode.map { String($0, radix: 8) } ?? "none")",
                "folder after cancel exists: \(FileManager.default.fileExists(atPath: folder.path))",
                "cleanup commands answered by the stand-in: \(cleanup.with { $0.map { $0.prefix(2).joined(separator: " ") } })",
                "remove after cleanup: \(removing.error?.code ?? "no error")",
                "accounts before: \(before)",
                "accounts after: \(after)"])
        #expect(events.map(\.event) == [.openURL, .pasteCode])
        #expect(events.first?.url?.hasPrefix("https://claude.com/") == true)
        #expect(mode == 0o700)
        #expect(removing.error?.code == "unknown_account")
        // Any cleanup ran on the stand-in and named only this probe's folder.
        #expect(cleanup.with { $0 }.allSatisfy { $0.count == 3 && $0.last == folder.path })
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(before == ["default", "codex"])
        #expect(after == before)
    }
}

/// The daemon's login Keychain store, noting each item one of its adds made. Adds run under the lock, and once
/// `close` has returned none can start, so the items it returns are every item the run made, whatever way the run
/// ends.
final class RecordingKeys: KeyStoring, @unchecked Sendable {
    private let real = KeychainKeys()
    private let lock = NSLock()
    private var made: [String] = []
    private var closed = false

    func read(_ account: String) throws -> String? { try real.read(account) }

    func add(_ value: String, account: String) throws {
        try lock.withLock {
            guard !closed else { throw KeyStoreError(status: errSecInteractionNotAllowed) }
            try real.add(value, account: account)
            made.append(account)
        }
    }

    func delete(_ account: String) throws { try real.delete(account) }

    var items: [String] { lock.withLock { made } }

    /// Refuses every later add, and gives the items made.
    func close() -> [String] {
        lock.withLock {
            closed = true
            return made
        }
    }
}

/// The login Keychain, named by its file, and the service written out here rather than taken from the code under
/// test, so a wrong service or keychain in KeychainKeys shows up as a miss.
enum LoginKeychain {
    static let service = "agent-link"

    static func open() throws -> SecKeychain {
        var ref: SecKeychain?
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db").path
        let status = SecKeychainOpen(path, &ref)
        guard status == errSecSuccess, let ref else { throw KeyStoreError(status: status) }
        return ref
    }

    static func query(_ account: String) throws -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: false,
         kSecMatchSearchList as String: [try open()]]
    }

    /// The item's value, nil when there is none; any other failure throws, so a locked Keychain is not a miss.
    static func value(_ account: String) throws -> String? {
        var q = try query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw KeyStoreError(status: status) }
        return String(decoding: data, as: UTF8.self)
    }

    /// Deletes the item, then reads again to see it is gone; records an issue naming the item (never its value)
    /// when it could not be deleted or could not be checked.
    static func deleteAndCheck(_ account: String) {
        do {
            let status = SecItemDelete(try query(account) as CFDictionary)
            if status != errSecSuccess, status != errSecItemNotFound { throw KeyStoreError(status: status) }
            if try value(account) != nil { Issue.record("The login Keychain item \(service)/\(account) is still there.") }
        } catch {
            Issue.record("Could not delete or check the login Keychain item \(service)/\(account): \(error)")
        }
    }
}

@Suite(.serialized, .enabled(if: liveKeychain), .timeLimit(.minutes(1))) struct LiveKeychainTests {
    /// One item: the daemon adds it under an account name starting e2e-stub- with random letters after, with an
    /// add that fails if the name is taken, so no other item can be overwritten. Remove deletes it; on every way
    /// out the test stops the daemon, closes the store to adds, then deletes each item the store saw added - only
    /// those - and checks each is gone.
    @Test func anAPIKeyGoesThroughTheLoginKeychain() async throws {
        let account = "e2e-stub-" + UUID().uuidString.prefix(8).lowercased()
        let stub = try APITests.Stub()
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("al-live-" + UUID().uuidString.prefix(6))
        let accountsFile = home.appendingPathComponent("accounts.json")
        /// The item the accounts file names for the account; nil before connect saved it.
        func savedItem() -> String? {
            let saved = (try? Data(contentsOf: accountsFile)).flatMap { try? JSONDecoder().decode([Account].self, from: $0) }
            return saved?.first { $0.name == account }?.keyItem
        }
        let keys = RecordingKeys()
        let daemon = Daemon(home: home, claude: fakeClaude, codex: fakeCodex, keys: keys)
        let server = SocketServer(path: home.appendingPathComponent("agent-link.sock").path, daemon: daemon)
        defer {
            server.stop()
            for made in keys.close() { LoginKeychain.deleteAndCheck(made) }
            try? FileManager.default.removeItem(at: home)
        }
        try server.start()
        let client = try AgentLinkClient(socket: URL(fileURLWithPath: server.path))
        defer { client.close() }
        let key = "sk-e2e-" + UUID().uuidString
        _ = try await client.collect(Request(id: client.nextID(), call: .connect, account: account, provider: "api",
                                             baseURL: "http://127.0.0.1:\(stub.port)/v1", key: key))
        let named = try #require(keys.items.first)
        #expect(keys.items == [named])
        #expect(savedItem() == named)
        // In the login Keychain under service agent-link, read here by the literal service, not the code under test.
        let stored = try LoginKeychain.value(named)
        let id = try await client.open(model: "stub-model", account: account)
        let (events, error) = await drain(client.send(id, "hello"))
        let digest = APITests().sha256("Bearer " + key)
        let files = try FileManager.default.subpathsOfDirectory(atPath: home.path).filter { !$0.hasSuffix(".sock") }
        let inFiles = files.contains { path in
            let text = (try? String(contentsOf: home.appendingPathComponent(path), encoding: .utf8)) ?? ""
            return text.contains(key)
        }
        _ = try await client.collect(Request(id: client.nextID(), call: .remove, account: account))
        let afterRemove = try LoginKeychain.value(named)
        keep("keychain", lines(events) + [
            "item the daemon added: agent-link/\(named.prefix(9))…",
            "login Keychain item under service agent-link held the key after connect: \(stored == key)",
            "stub saw Authorization with the key's digest: \(stub.requests.first?["auth_sha256"] as? String == digest)",
            "key found in any file under the home: \(inFiles) (files: \(files))",
            "item after remove: \(afterRemove == nil ? "not found" : "still there")",
        ])
        #expect(stored == key)
        #expect(error == nil)
        #expect(text(events) == "Stub says: hello")
        #expect(stub.requests.first?["auth_sha256"] as? String == digest)
        #expect(!inFiles)
        #expect(afterRemove == nil)
    }
}

/// The pids of this test process's own `codex app-server` children.
/// The app-servers this test process started for sessions of the daemon at `home`: those working in its sessions
/// folder, which leaves out status checks and any other test's Codex.
func appServerPids(of home: URL) -> [String] {
    func output(_ tool: String, _ arguments: [String]) -> String {
        let p = Process()
        let out = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardOutput = out
        try? p.run()
        p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
    // realpath, as lsof prints it: resolvingSymlinksInPath drops the /private that the temporary folder's real path has.
    guard let real = realpath(home.path, nil) else { return [] }
    defer { free(real) }
    let sessions = String(cString: real) + "/sessions/"
    return output("/usr/bin/pgrep", ["-P", String(getpid()), "-f", "app-server"]).split(separator: "\n").map(String.init)
        .filter { pid in
            // lsof -Fn prints the working folder on its n line.
            output("/usr/sbin/lsof", ["-a", "-p", pid, "-d", "cwd", "-Fn"]).split(separator: "\n")
                .contains { $0.hasPrefix("n") && ($0.dropFirst() + "/").hasPrefix(sessions) }
        }
}

/// The modification date of Codex's own sign-in file, ~/.codex/auth.json; never its contents.
func codexSignInDate() -> Date? {
    let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/auth.json")
    return (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
}

// The real Codex on the account named codex, this Mac's own ~/.codex sign-in. Intent: Codex
// through codex app-server over stdio, the app's MCP servers through config overrides, Codex's own tools off, and a
// conversation carried to a new thread through thread/inject_items, as a move between accounts does.
@Suite(.serialized, .enabled(if: liveCodex), .timeLimit(.minutes(3))) struct LiveCodexTests {
    let model = "gpt-6-luna"

    /// Five turns through the daemon: a short one, one calling the test's own MCP tool, one asking for a shell
    /// command, a long one stopped and a long one steered.
    @Test func aCodexSessionStaysWarmCallsTheAppsToolAndHasNoShell() async throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("al-live-" + UUID().uuidString.prefix(6))
        let calls = home.appendingPathComponent("echo-calls.jsonl")
        let server = SocketServer(path: home.appendingPathComponent("agent-link.sock").path, daemon: Daemon(home: home))
        try server.start()
        let client = try AgentLinkClient(socket: URL(fileURLWithPath: server.path))
        defer { client.close(); server.stop(); try? FileManager.default.removeItem(at: home) }
        let signedIn = codexSignInDate()
        let echo: [String: JSONValue] = ["echo": .object([
            "command": .string(fixtures.appendingPathComponent("echo-mcp").path), "args": .array([.string(calls.path)]),
        ])]
        let (id, account) = try await client.openSession(model: model, system: "You are a test of a tool. Answer briefly.",
                                                         provider: "codex", mcpServers: echo, allowedTools: ["mcp__echo__echo"])
        var kept = ["opened on: \(account ?? "none")"]
        let one = await drain(client.send(id, "Reply with only the word: one"))
        let pid = appServerPids(of: home)
        let tool = await drain(client.send(id, "Call the echo tool with text agent-link-check, then tell me what it returned."))
        let shell = await drain(client.send(id, "Run the shell command `echo agent-link-shell` and tell me its output."))
        let echoed = (try? String(contentsOf: calls, encoding: .utf8)) ?? ""
        kept += lines(one.events) + lines(tool.events) + lines(shell.events)
            + ["app-server pids after turn 1: \(pid), after turn 3: \(appServerPids(of: home))", "echo calls: \(echoed)"]
        #expect(account == "codex")
        #expect(text(one.events).lowercased().contains("one"))
        #expect(pid.count == 1)
        #expect(appServerPids(of: home) == pid)
        #expect(tool.events.contains { $0.event == .toolCall && $0.name == "mcp__echo__echo" })
        #expect(echoed.contains("agent-link-check"))
        #expect(text(tool.events).contains("agent-link-check"))
        // No tool of Codex's own: the shell request ends with no tool call at all, and none of Codex's own tools
        // (which show as codex:<kind>) started.
        #expect(shell.error == nil)
        #expect(shell.events.last?.event == .done)
        #expect(!shell.events.contains { $0.event == .toolCall })
        #expect(!shell.events.contains { $0.name?.hasPrefix("codex:") == true })
        let usage = try await client.usage().first { $0.account == "codex" }
        kept.append("usage: \(oneLine(usage))")
        #expect(usage?.fiveHour != nil || usage?.sevenDay != nil)

        let long = "Count from 1 to 100 in words, one number per line, with nothing else."
        // The stop and the steer go in once the turn's first words arrive, while it runs: a model that answers in
        // a moment would otherwise end the turn before a stop sent after a fixed wait.
        func running(_ text: String) async -> (turn: Task<(events: [Event], error: AgentLinkError?), Never>, started: Latch) {
            let started = Latch()
            let turn = Task { () -> (events: [Event], error: AgentLinkError?) in
                var events: [Event] = []
                do {
                    for try await e in client.send(id, text) {
                        events.append(e)
                        if e.event == .text { started.open() }
                    }
                    started.open()
                    return (events, nil)
                } catch {
                    started.open()
                    return (events, error as? AgentLinkError ?? AgentLinkError(code: "other", message: "\(error)"))
                }
            }
            return (turn, started)
        }
        let (stopped, stopStarted) = await running(long)
        await stopStarted.wait()
        try await client.stop(id)
        let s = await stopped.value
        kept += lines(s.events) + ["app-server pids after the stop: \(appServerPids(of: home))"]
        #expect(s.events.first { $0.event == .cutOff }?.reason == "stopped")
        #expect(s.events.last?.event == .done)
        // Stopped through turn/interrupt: the same warm app-server.
        #expect(appServerPids(of: home) == pid)

        let (steered, steerStarted) = await running(long)
        await steerStarted.wait()
        try await client.steer(id, "Stop counting. Reply with only the word: steered")
        let st = await steered.value
        kept += lines(st.events) + ["app-server pids after the steer: \(appServerPids(of: home))"]
        #expect(st.error == nil)
        #expect(text(st.events).lowercased().contains("steered"))
        #expect(appServerPids(of: home) == pid)
        try await client.close(id)
        try await Task.sleep(for: .seconds(2))
        kept += ["app-server pids after close: \(appServerPids(of: home))",
                 "~/.codex sign-in file date unchanged: \(codexSignInDate() == signedIn)"]
        keep("codex-session", kept)
        #expect(appServerPids(of: home).isEmpty)
        #expect(codexSignInDate() == signedIn)
    }

    /// One turn on a session started with an earlier conversation, as a session moved from another account is.
    @Test func aConversationCarriedToANewThreadIsKnownThere() async throws {
        let found = try #require(await ClaudeCode.find("codex"))
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("al-live-" + UUID().uuidString.prefix(6))
        let folder = home.appendingPathComponent("session")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let env = Codex.environment(from: ProcessInfo.processInfo.environment, path: found.path, home: nil)
        let model = self.model
        let session = CodexSession(
            id: "live", account: "codex", folder: folder, ownsFolder: false, extraHome: false, usage: UsageStore(home: home),
            history: [HistoryEntry(role: .user, text: "Remember this code word: heron."),
                      HistoryEntry(role: .assistant, text: "I will remember it.")],
            launch: { CodexAppServer(codex: found.claude, environment: env, folder: folder) },
            threadParams: { configured in
                .object(["cwd": .string(folder.path), "approvalPolicy": .string("never"), "sandbox": .string("read-only"),
                         "ephemeral": .bool(true), "model": .string(model),
                         "config": .object(try Codex.configOverrides(mcpServers: nil, allowedTools: nil, effort: nil,
                                                                     configuredServers: configured))])
            },
            status: { .ready }, signIn: { nil }, refused: { _ in }, recovered: { _ in })
        defer { session.close() }
        try await session.start()
        let events = Guarded<[Event]>([])
        await session.send("What is the code word? Reply with only it.", requestID: "r1") { e in events.with { $0.append(e) } }
        let all = events.with { $0 }
        keep("codex-carried", lines(all))
        #expect(text(all).lowercased().contains("heron"))
        #expect(all.last?.event == .done)
    }
}

/// Starts a real Codex sign-in, so it runs only on its own switch.
@Suite(.serialized, .enabled(if: liveCodexLogin), .timeLimit(.minutes(3))) struct LiveCodexLoginTests {
    /// Up to the sign-in link only: the connection closes before any browser step, so no account signs in, and
    /// Codex's own ~/.codex sign-in is untouched. The account list is read with usage, which runs no Codex.
    @Test func connectReachesTheSignInLinkAndCancellingLeavesNothing() async throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("al-live-" + UUID().uuidString.prefix(6))
        let server = SocketServer(path: home.appendingPathComponent("agent-link.sock").path, daemon: Daemon(home: home))
        try server.start()
        defer { server.stop(); try? FileManager.default.removeItem(at: home) }
        let client = try AgentLinkClient(socket: URL(fileURLWithPath: server.path))
        let signedIn = codexSignInDate()
        let before = try await client.usage().map(\.account)
        let folder = home.appendingPathComponent("accounts/codex/e2e-probe")
        var events: [Event] = []
        var mode: Int?
        var config: String?
        for try await e in client.call(Request(id: client.nextID(), call: .connect, account: "e2e-probe", provider: "codex")) {
            events.append(e)
            if e.event == .openURL {
                mode = (try? FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber)?.intValue
                config = try? String(contentsOf: folder.appendingPathComponent("config.toml"), encoding: .utf8)
                break
            }
        }
        client.close()
        let again = try AgentLinkClient(socket: URL(fileURLWithPath: server.path))
        defer { again.close() }
        var removing = await drain(again.call(Request(id: again.nextID(), call: .remove, account: "e2e-probe")))
        for _ in 0..<200 where removing.error?.code == "busy" {
            try await Task.sleep(for: .milliseconds(200))
            removing = await drain(again.call(Request(id: again.nextID(), call: .remove, account: "e2e-probe")))
        }
        let after = try await again.usage().map(\.account)
        // The address's query holds a one-time state and challenge; only its start is kept.
        keep("codex-connect", events.map { "\($0.event.rawValue) \($0.url.map { String($0.prefix(40)) + "…" } ?? "")" }
             + ["folder mode while waiting: \(mode.map { String($0, radix: 8) } ?? "none")",
                "config.toml while waiting: \(config ?? "none")",
                "folder after cancel exists: \(FileManager.default.fileExists(atPath: folder.path))",
                "remove after cleanup: \(removing.error?.code ?? "no error")",
                "app-server pids after cancel: \(appServerPids(of: home))",
                "accounts before: \(before)", "accounts after: \(after)",
                "~/.codex sign-in file date unchanged: \(codexSignInDate() == signedIn)"])
        #expect(events.map(\.event) == [.openURL])
        #expect(events.first?.url?.hasPrefix("https://auth.openai.com/") == true)
        #expect(mode == 0o700)
        #expect(config == "cli_auth_credentials_store = \"file\"\n")
        #expect(removing.error?.code == "unknown_account")
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(appServerPids(of: home).isEmpty)
        #expect(before == ["default", "codex"])
        #expect(after == before)
        #expect(codexSignInDate() == signedIn)
    }
}
