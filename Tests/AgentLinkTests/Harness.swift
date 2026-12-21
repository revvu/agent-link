import AgentLink
@testable import AgentLinkDaemon
import Foundation
import Security

let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
let fakeClaude = fixtures.appendingPathComponent("fake-claude").path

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

/// A daemon on a real socket in a fresh scratch home, with the stand-in claude, and a client connected to it.
/// The environment Claude Code would inherit sets CLAUDE_CONFIG_DIR, ANTHROPIC_API_KEY and ANTHROPIC_AUTH_TOKEN on
/// purpose: the adapter must take them away for the default account.
final class Harness {
    let home: URL
    let log: URL
    let keys: MemoryKeys
    let daemon: Daemon
    let server: SocketServer
    let client: AgentLinkClient

    init(interruptGrace: Duration = .seconds(3), keys: MemoryKeys = MemoryKeys()) throws {
        self.keys = keys
        // Short: a socket path holds at most 103 bytes.
        home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("al-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        log = home.appendingPathComponent("claude-log.jsonl")
        var env = ProcessInfo.processInfo.environment
        env["CLAUDE_CONFIG_DIR"] = "/inherited/config/dir"
        env["ANTHROPIC_API_KEY"] = "sk-inherited"
        env["ANTHROPIC_AUTH_TOKEN"] = "inherited-token"
        // Off in the inherited environment, so only the adapter can turn auto memory off.
        env["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] = "0"
        env["FAKE_CLAUDE_LOG"] = log.path
        daemon = Daemon(home: home, claude: fakeClaude, keys: keys, interruptGrace: interruptGrace, environment: env)
        server = SocketServer(path: home.appendingPathComponent("agent-link.sock").path, daemon: daemon)
        try server.start()
        client = try AgentLinkClient(socket: URL(fileURLWithPath: server.path))
    }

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
