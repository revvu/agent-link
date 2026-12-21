import AgentLink
@testable import AgentLinkDaemon
import Foundation
import Testing

// The one end-to-end check on the real Claude Code: it runs on Claude Haiku through
// this Mac's own Claude Code sign-in and costs a few short turns of the plan, so it runs only when asked:
//   AGENT_LINK_LIVE=1 make test            (Claude: run, warm session, stop, steer, usage, sign-in up to its link)
//   AGENT_LINK_LIVE_KEYCHAIN=1 make test   (API key: one throwaway login Keychain item, a stub server on loopback)
// AGENT_LINK_LIVE_OUT names a folder for each check's event transcript.

let live = ProcessInfo.processInfo.environment["AGENT_LINK_LIVE"] == "1"
let liveKeychain = ProcessInfo.processInfo.environment["AGENT_LINK_LIVE_KEYCHAIN"] == "1"

/// Writes one check's lines to AGENT_LINK_LIVE_OUT/<name>.jsonl, when set.
func keep(_ name: String, _ lines: [String]) {
    guard let out = ProcessInfo.processInfo.environment["AGENT_LINK_LIVE_OUT"] else { return }
    try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    try? (lines.joined(separator: "\n") + "\n").write(toFile: out + "/" + name + ".jsonl", atomically: true, encoding: .utf8)
}

func lines(_ events: [Event]) -> [String] { events.map { String(decoding: Wire.line($0).dropLast(), as: UTF8.self) } }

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

    @Test func runAnswersOnTheDefaultSignIn() async throws {
        let (server, client, home) = try start()
        defer { client.close(); server.stop(); try? FileManager.default.removeItem(at: home) }
        let (events, error) = await drain(client.run(model: model, text: "Reply with exactly these words: hello from agent-link"))
        keep("run", lines(events) + [error.map { "error: \($0)" } ?? "no error"])
        #expect(error == nil)
        #expect(text(events).lowercased().contains("hello from agent-link"))
        #expect(events.last?.event == .done)
        let usage = try await client.usage()
        keep("usage-after-run", [String(decoding: Wire.line(usage).dropLast(), as: UTF8.self)])
        #expect(usage.first?.fiveHour != nil)
    }

    @Test func aSessionStaysWarmStopsAndSteers() async throws {
        let (server, client, home) = try start()
        defer { client.close(); server.stop(); try? FileManager.default.removeItem(at: home) }
        let marker = "agent-link-live-" + UUID().uuidString.prefix(8)
        let id = try await client.open(model: model, system: "You are a test of a tool. Answer briefly. Marker \(marker).")
        var kept: [String] = []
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
        let after = await drain(client.send(id, "Reply with only the word: after"))
        kept += lines(after.events) + ["pids after stop: \(claudePids(marker: marker))"]
        #expect(text(after.events).lowercased().contains("after"))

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

    /// Up to the sign-in link only: the login is cancelled before any code, so no account is signed in and the
    /// default sign-in is untouched.
    @Test func connectReachesTheSignInLinkAndCancellingLeavesNothing() async throws {
        let (server, client, home) = try start()
        defer { server.stop(); try? FileManager.default.removeItem(at: home) }
        let before = try await client.accounts()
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
        try await Task.sleep(for: .seconds(2))
        let again = try AgentLinkClient(socket: URL(fileURLWithPath: server.path))
        defer { again.close() }
        let after = try await again.accounts()
        // The sign-in address's query holds a one-time state and challenge; only its start is kept.
        keep("connect", events.map { "\($0.event.rawValue) \($0.url.map { String($0.prefix(40)) + "…" } ?? "")" }
             + ["folder mode while waiting: \(mode.map { String($0, radix: 8) } ?? "none")",
                "folder after cancel exists: \(FileManager.default.fileExists(atPath: folder.path))",
                "accounts before: \(before.map { "\($0.name) \($0.status)" })",
                "accounts after: \(after.map { "\($0.name) \($0.status)" })"])
        #expect(events.map(\.event) == [.openURL, .pasteCode])
        #expect(events.first?.url?.hasPrefix("https://claude.com/") == true)
        #expect(mode == 0o700)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(after == before)
        #expect(after.first?.status == "ready")
    }
}

@Suite(.serialized, .enabled(if: liveKeychain), .timeLimit(.minutes(1))) struct LiveKeychainTests {
    @Test func anAPIKeyGoesThroughTheLoginKeychain() async throws {
        let stub = try APITests.Stub()
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("al-live-" + UUID().uuidString.prefix(6))
        let daemon = Daemon(home: home, claude: fakeClaude)
        let server = SocketServer(path: home.appendingPathComponent("agent-link.sock").path, daemon: daemon)
        try server.start()
        let client = try AgentLinkClient(socket: URL(fileURLWithPath: server.path))
        let keychain = KeychainKeys()
        defer {
            keychain.delete("e2e-stub")
            client.close(); server.stop(); try? FileManager.default.removeItem(at: home)
        }
        let key = "sk-e2e-" + UUID().uuidString
        _ = try await client.collect(Request(id: client.nextID(), call: .connect, account: "e2e-stub", provider: "api",
                                             baseURL: "http://127.0.0.1:\(stub.port)/v1", key: key))
        let stored = keychain.read("e2e-stub")
        let id = try await client.open(model: "stub-model", account: "e2e-stub")
        let (events, error) = await drain(client.send(id, "hello"))
        let digest = APITests().sha256("Bearer " + key)
        let files = try FileManager.default.subpathsOfDirectory(atPath: home.path).filter { !$0.hasSuffix(".sock") }
        let inFiles = files.contains { path in
            let text = (try? String(contentsOf: home.appendingPathComponent(path), encoding: .utf8)) ?? ""
            return text.contains(key)
        }
        _ = try await client.collect(Request(id: client.nextID(), call: .remove, account: "e2e-stub"))
        let afterRemove = keychain.read("e2e-stub")
        keep("keychain", lines(events) + [
            "keychain item under service agent-link held the key: \(stored == key)",
            "stub saw Authorization with the key's digest: \(stub.requests.first?["auth_sha256"] as? String == digest)",
            "key found in any file under the home: \(inFiles) (files: \(files))",
            "keychain item after remove: \(afterRemove == nil ? "gone" : "still there")",
        ])
        #expect(stored == key)
        #expect(error == nil)
        #expect(text(events) == "Stub says: hello")
        #expect(stub.requests.first?["auth_sha256"] as? String == digest)
        #expect(!inFiles)
        #expect(afterRemove == nil)
    }
}
