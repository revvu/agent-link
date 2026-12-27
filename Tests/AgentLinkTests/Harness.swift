import AgentLink
@testable import AgentLinkDaemon
import AgentLinkSettings
import Foundation
import Security

let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
let fakeClaude = fixtures.appendingPathComponent("fake-claude").path
let fakeCodex = fixtures.appendingPathComponent("fake-codex").path

/// API keys held in memory, standing in for the login Keychain; one store can serve two daemons, as the one login
/// Keychain serves every agent-link home.
final class MemoryKeys: KeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String: String] = [:]
    func read(_ account: String) -> String? { lock.withLock { keys[account] } }
    /// Throws on a name already there, as SecItemAdd does.
    func add(_ value: String, account: String) throws {
        try lock.withLock {
            guard keys[account] == nil else { throw KeyStoreError(status: errSecDuplicateItem) }
            keys[account] = value
        }
    }
    /// Every key held, sorted.
    var values: [String] { lock.withLock { keys.values.sorted() } }
    func removeAll() { lock.withLock { keys = [:] } }
    /// Set to make delete fail as a locked Keychain does.
    var deleteFails = false
    func delete(_ account: String) throws {
        try lock.withLock {
            if deleteFails { throw KeyStoreError(status: errSecInteractionNotAllowed) }
            _ = keys.removeValue(forKey: account)
        }
    }
}

/// A daemon on a real socket in a fresh scratch home, with the stand-in claude and codex, and a client connected
/// to it. The environment the agents would inherit sets CLAUDE_CONFIG_DIR, ANTHROPIC_API_KEY, ANTHROPIC_AUTH_TOKEN,
/// CODEX_HOME and OPENAI_API_KEY on purpose: the adapters must take them away for the built-in accounts. The
/// account named codex is the stand-in's scratch `codexHome`, signed in. Switching between accounts is off, as on a
/// new Mac, unless `switching` turns it on.
final class Harness {
    let home: URL
    let log: URL
    let codexLog: URL
    /// What ~/.codex is to the stand-in codex: the account named codex's home.
    let codexHome: URL
    let keys: MemoryKeys
    let daemon: Daemon
    let server: SocketServer
    let client: AgentLinkClient

    init(interruptGrace: Duration = .seconds(3), codexAnswerBound: Duration = .seconds(5), keys: MemoryKeys = MemoryKeys(),
         switching: Bool = false) throws {
        self.keys = keys
        // Short: a socket path holds at most 103 bytes.
        home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("al-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        log = home.appendingPathComponent("claude-log.jsonl")
        codexLog = home.appendingPathComponent("codex-log.jsonl")
        codexHome = home.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: codexHome.appendingPathComponent("auth.json"))
        var env = ProcessInfo.processInfo.environment
        env["CLAUDE_CONFIG_DIR"] = "/inherited/config/dir"
        env["ANTHROPIC_API_KEY"] = "sk-inherited"
        env["ANTHROPIC_AUTH_TOKEN"] = "inherited-token"
        // Off in the inherited environment, so only the adapter can turn auto memory off.
        env["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] = "0"
        env["FAKE_CLAUDE_LOG"] = log.path
        env["CODEX_HOME"] = "/inherited/codex/home"
        env["OPENAI_API_KEY"] = "sk-inherited-openai"
        env["FAKE_CODEX_LOG"] = codexLog.path
        env["FAKE_CODEX_DEFAULT_HOME"] = codexHome.path
        // Where the daemon looks for the account named codex's sign-in file, as Codex does under HOME.
        env["HOME"] = home.path
        daemon = Daemon(home: home, claude: fakeClaude, codex: fakeCodex, keys: keys, interruptGrace: interruptGrace,
                        codexAnswerBound: codexAnswerBound, environment: env)
        server = SocketServer(path: home.appendingPathComponent("agent-link.sock").path, daemon: daemon)
        try server.start()
        client = try AgentLinkClient(socket: URL(fileURLWithPath: server.path))
        if switching { try setSwitching(true) }
    }

    /// Writes the setting as agent-link switching on and off do.
    func setSwitching(_ on: Bool) throws { try Switching(home: home).set(on) }

    deinit {
        client.close()
        server.stop()
        try? FileManager.default.removeItem(at: home)
    }

    /// The stand-in's log lines, oldest first.
    func logged(_ event: String? = nil) -> [[String: Any]] {
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }.filter { event == nil || $0["event"] as? String == event }
    }

    /// Waits up to `seconds` for the stand-in to log `count` lines of `event`.
    func waitFor(_ event: String, count: Int = 1, seconds: Double = 10) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if logged(event).count >= count { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// The stand-in codex's log lines, oldest first; `method` keeps only requests of that method.
    func codexLogged(_ event: String? = nil, method: String? = nil) -> [[String: Any]] {
        let text = (try? String(contentsOf: codexLog, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }.filter {
            (event == nil || $0["event"] as? String == event) && (method == nil || $0["method"] as? String == method)
        }
    }

    /// Waits up to `seconds` for the stand-in codex to log `count` matching lines.
    func waitForCodex(_ event: String, method: String? = nil, count: Int = 1, seconds: Double = 10) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if codexLogged(event, method: method).count >= count { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

/// Every event of a stream, and the error it ended with if any.
func drain(_ stream: AsyncThrowingStream<Event, Error>) async -> (events: [Event], error: AgentLinkError?) {
    var events: [Event] = []
    do {
        for try await e in stream { events.append(e) }
        return (events, nil)
    } catch let e as AgentLinkError {
        return (events, e)
    } catch {
        return (events, AgentLinkError(code: "other", message: "\(error)"))
    }
}

func text(_ events: [Event]) -> String { events.filter { $0.event == .text }.compactMap(\.text).joined() }

/// Starts a program and waits for its end without holding a thread: the daemon that answers it runs in this process,
/// on the same few threads the tests do.
func runToEnd(_ process: Process) async throws {
    try await withCheckedThrowingContinuation { (ended: CheckedContinuation<Void, Error>) in
        process.terminationHandler = { _ in ended.resume() }
        do { try process.run() } catch {
            process.terminationHandler = nil
            ended.resume(throwing: error)
        }
    }
}

/// Runs a sign-in command as a person's shell does, with the stand-in as the claude on its PATH, typing `code` at the
/// prompt. The exit status.
func runInShell(_ h: Harness, _ command: String, code: String) async throws -> Int32 {
    let bin = h.home.appendingPathComponent("bin")
    if !FileManager.default.fileExists(atPath: bin.path) {
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: bin.appendingPathComponent("claude").path, withDestinationPath: fakeClaude)
    }
    let shell = Process(), input = Pipe()
    shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
    shell.arguments = ["-fc", command]
    shell.environment = ["PATH": bin.path + ":/usr/bin:/bin", "FAKE_CLAUDE_LOG": h.log.path]
    shell.standardInput = input
    shell.standardOutput = FileHandle.nullDevice
    // Written before the shell starts: one line fits the pipe's buffer.
    try input.fileHandleForWriting.write(contentsOf: Data((code + "\n").utf8))
    try input.fileHandleForWriting.close()
    try await runToEnd(shell)
    return shell.terminationStatus
}

/// Adds an extra Claude account and signs it in as its person does: connect gives the command, their shell runs it.
@discardableResult
func connectClaude(_ h: Harness, _ name: String, code: String = "good") async throws -> [Event] {
    let events = try await h.client.collect(Request(id: h.client.nextID(), call: .connect, account: name, provider: "claude"))
    guard let command = events.first(where: { $0.event == .runCommand })?.command else { return events }
    _ = try await runInShell(h, command, code: code)
    return events
}
