import AgentLink
@testable import AgentLinkDaemon
import CryptoKit
import Foundation
import Testing

// Intent: the socket is mode 0600, one JSON object per line; the API adapter is an
// OpenAI-style chat client with keys in the login Keychain (here MemoryKeys stands in for it).
@Suite(.serialized, .timeLimit(.minutes(1))) struct SocketTests {
    func mode(_ path: String) throws -> Int {
        try (FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as! NSNumber).intValue
    }

    @Test func theSocketIsPrivateToItsUser() async throws {
        let h = try Harness()
        #expect(try mode(h.server.path) == 0o600)
        #expect(try mode(h.home.path) == 0o700)
    }

    @Test func aSecondDaemonRefusesToTakeALiveSocket() async throws {
        let h = try Harness()
        let second = SocketServer(path: h.server.path, daemon: h.daemon)
        #expect(throws: SocketServer.StartError.self) { try second.start() }
        // The first still owns the socket file: a fresh connection reaches it.
        let fresh = try AgentLinkClient(socket: URL(fileURLWithPath: h.server.path))
        defer { fresh.close() }
        #expect(try await fresh.accounts().count == 1)
    }

    @Test func aStaleSocketFileIsReplaced() async throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("al-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let path = home.appendingPathComponent("agent-link.sock").path
        // What a crashed daemon leaves: a bound socket file with nothing listening.
        var addr = try UnixAddress(path)
        let dead = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &addr.raw) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(dead, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        close(dead)
        #expect(bound == 0)
        #expect(FileManager.default.fileExists(atPath: path))
        let server = SocketServer(path: path, daemon: Daemon(home: home, claude: fakeClaude, keys: MemoryKeys()))
        try server.start()
        defer { server.stop() }
        let client = try AgentLinkClient(socket: URL(fileURLWithPath: path))
        #expect(try await client.usage().count == 1)
    }

    @Test func aClientFindsNothingRunningAsNotRunning() throws {
        let path = NSTemporaryDirectory() + "al-none-\(UUID().uuidString.prefix(6)).sock"
        #expect(throws: AgentLinkError.self) { try AgentLinkClient(socket: URL(fileURLWithPath: path)) }
        do { _ = try AgentLinkClient(socket: URL(fileURLWithPath: path)) } catch let e as AgentLinkError {
            #expect(e.code == AgentLinkError.notRunningCode)
        }
    }

    @Test func aLineThatIsNotARequestGetsABadRequestError() async throws {
        let h = try Harness()
        let fd = try AgentLinkClient.connect(h.server.path)
        defer { close(fd) }
        // A blocking read is out of reach of the suite's time limit, so the socket gives up after 5 s itself.
        var wait = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        let line = Data(#"{"id":"x1","call":"fly"}"#.utf8 + [0x0A])
        _ = line.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
        var reader = LineReader(fd: fd)
        let next = reader.next()
        let reply = try #require(next)
        let event = try Wire.decode(Event.self, reply)
        #expect(event.id == "x1")
        #expect(event.code == "bad_request")
    }
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct APITests {
    /// The stub server on loopback, its port and its request log.
    final class Stub {
        let process = Process()
        let log: URL
        let port: Int

        init(mode: String = "ok") throws {
            log = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("stub-\(UUID().uuidString).jsonl")
            let out = Pipe()
            process.executableURL = fixtures.appendingPathComponent("stub-openai")
            process.arguments = [mode, log.path]
            process.standardOutput = out
            try process.run()
            let first = out.fileHandleForReading.availableData
            port = Int(String(decoding: first, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }

        deinit {
            process.terminate()
            try? FileManager.default.removeItem(at: log)
        }

        var requests: [[String: Any]] {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        }
    }

    func sha256(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }

    func addAccount(_ h: Harness, port: Int, key: String) async throws {
        _ = try await h.client.collect(Request(id: h.client.nextID(), call: .connect, account: "stub", provider: "api",
                                               baseURL: "http://127.0.0.1:\(port)/v1", key: key))
    }

    @Test func anAPIAccountAnswersWithItsKeyAndKeepsTheConversation() async throws {
        let stub = try Stub()
        let h = try Harness()
        try await addAccount(h, port: stub.port, key: "sk-test-123")
        // The key went to the key store, not the accounts file.
        #expect(try h.keys.read("stub") == "sk-test-123")
        let file = try String(contentsOf: h.home.appendingPathComponent("accounts.json"), encoding: .utf8)
        #expect(!file.contains("sk-test-123"))
        #expect(try await h.client.accounts().last == AccountInfo(name: "stub", provider: "api", status: "ready",
                                                                   baseURL: "http://127.0.0.1:\(stub.port)/v1"))
        let id = try await h.client.open(model: "stub-model", system: "Be brief.", account: "stub")
        let first = await drain(h.client.send(id, "hello"))
        #expect(first.error == nil)
        #expect(text(first.events) == "Stub says: hello")
        _ = await drain(h.client.send(id, "again"))
        let sent = stub.requests
        #expect(sent.count == 2)
        #expect(sent[0]["path"] as? String == "/v1/chat/completions")
        #expect(sent[0]["model"] as? String == "stub-model")
        #expect(sent[0]["auth_sha256"] as? String == sha256("Bearer sk-test-123"))
        let messages = try #require(sent[1]["messages"] as? [[String: String]])
        #expect(messages == [["role": "system", "content": "Be brief."], ["role": "user", "content": "hello"],
                             ["role": "assistant", "content": "Stub says: hello"], ["role": "user", "content": "again"]])
    }

    @Test func anAPIAccountWithNoKeyIsRefusedAtOpen() async throws {
        let stub = try Stub()
        let h = try Harness()
        try await addAccount(h, port: stub.port, key: "sk-test-123")
        try h.keys.delete("stub")
        await #expect(throws: AgentLinkError(code: "no_key", message: "No key for stub in the login Keychain.")) {
            _ = try await h.client.open(model: "stub-model", account: "stub")
        }
    }

    @Test func anHTTPErrorEndsTheTurnWithItsStatus() async throws {
        let stub = try Stub(mode: "401")
        let h = try Harness()
        try await addAccount(h, port: stub.port, key: "sk-test-123")
        let id = try await h.client.open(model: "stub-model", account: "stub")
        let r = await drain(h.client.send(id, "hello"))
        #expect(r.error?.code == "failed")
        #expect(r.error?.message.hasPrefix("HTTP 401") == true)
    }

    @Test func removingAnAPIAccountDeletesItsKey() async throws {
        let stub = try Stub()
        let h = try Harness()
        try await addAccount(h, port: stub.port, key: "sk-test-123")
        _ = try await h.client.collect(Request(id: h.client.nextID(), call: .remove, account: "stub"))
        #expect(try h.keys.read("stub") == nil)
        #expect(try await h.client.accounts().map(\.name) == ["default"])
    }

    // Review finding removal-false-success: a key that could not be deleted keeps its account, so remove can be
    // tried again.
    @Test func aKeyThatCannotBeDeletedKeepsItsAccount() async throws {
        let stub = try Stub()
        let h = try Harness()
        try await addAccount(h, port: stub.port, key: "sk-test-123")
        h.keys.deleteFails = true
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "stub")))
        #expect(r.error?.code == "failed")
        #expect(try await h.client.accounts().map(\.name) == ["default", "stub"])
        h.keys.deleteFails = false
        _ = try await h.client.collect(Request(id: h.client.nextID(), call: .remove, account: "stub"))
        #expect(try await h.client.accounts().map(\.name) == ["default"])
    }

    // Intent: require HTTPS except for connections within this Mac.
    @Test func aRemotePlainHTTPServerIsRefusedAndNoKeyIsSaved() async throws {
        let h = try Harness()
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .connect, account: "remote",
                                                  provider: "api", baseURL: "http://api.example.com/v1", key: "sk-test-123")))
        #expect(r.error?.code == "bad_request")
        #expect(try h.keys.read("remote") == nil)
        #expect(try await h.client.accounts().map(\.name) == ["default"])
        _ = try await h.client.collect(Request(id: h.client.nextID(), call: .connect, account: "secure", provider: "api",
                                               baseURL: "https://api.example.com/v1", key: "sk-test-456"))
        #expect(try await h.client.accounts().map(\.name) == ["default", "secure"])
    }

    // Review finding truncated-stream: a stream that stops with no finish_reason and no [DONE] is a reply cut
    // off, not a whole one.
    @Test func aStreamThatStopsEarlyIsCutOff() async throws {
        let stub = try Stub(mode: "truncated")
        let h = try Harness()
        try await addAccount(h, port: stub.port, key: "sk-test-123")
        let id = try await h.client.open(model: "stub-model", account: "stub")
        let r = await drain(h.client.send(id, "hello"))
        #expect(r.error == nil)
        #expect(text(r.events) == "Stub says: ")
        #expect(r.events.first { $0.event == .cutOff }?.reason == "exited")
        #expect(r.events.last?.event == .done)
    }
}
