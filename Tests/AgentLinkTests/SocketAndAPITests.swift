import AgentLink
@testable import AgentLinkDaemon
import CryptoKit
import Foundation
import Testing

// Intent: the socket is mode 0600 and carries one JSON object per line; the API adapter is an OpenAI-style chat
// client with keys in the login Keychain (here MemoryKeys stands in for it), and it sends a key and prompts only
// over https, or over plain http only to this Mac.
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
        #expect(try await fresh.accounts().count == 2)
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
        let server = SocketServer(path: path, daemon: Daemon(home: home, claude: fakeClaude, codex: fakeCodex, keys: MemoryKeys()))
        try server.start()
        defer { server.stop() }
        let client = try AgentLinkClient(socket: URL(fileURLWithPath: path))
        #expect(try await client.usage().count == 2)
    }

    @Test func aClientFindsNothingRunningAsNotRunning() throws {
        let path = NSTemporaryDirectory() + "al-none-\(UUID().uuidString.prefix(6)).sock"
        #expect(throws: AgentLinkError.self) { try AgentLinkClient(socket: URL(fileURLWithPath: path)) }
        do { _ = try AgentLinkClient(socket: URL(fileURLWithPath: path)) } catch let e as AgentLinkError {
            #expect(e.code == AgentLinkError.notRunningCode)
        }
    }

    // A daemon that starts never deletes a file it did not make.
    @Test func aFileThatIsNotASocketIsLeftAlone() throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("al-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let path = home.appendingPathComponent("agent-link.sock").path
        try "notes".write(toFile: path, atomically: false, encoding: .utf8)
        let server = SocketServer(path: path, daemon: Daemon(home: home, claude: fakeClaude, codex: fakeCodex, keys: MemoryKeys()))
        #expect(throws: SocketServer.StartError.self) { try server.start() }
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "notes")
    }

    // A socket file the probe cannot connect to for any reason but refusal (here, no permission) might still have
    // a daemon behind it, so it is left alone and the server does not start.
    @Test func aSocketThatCannotBeProbedIsLeftAlone() throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("al-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let path = home.appendingPathComponent("agent-link.sock").path
        var addr = try UnixAddress(path)
        let dead = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &addr.raw) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(dead, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        close(dead)
        #expect(bound == 0)
        #expect(chmod(path, 0o000) == 0)
        var before = stat()
        lstat(path, &before)
        let server = SocketServer(path: path, daemon: Daemon(home: home, claude: fakeClaude, codex: fakeCodex, keys: MemoryKeys()))
        #expect(throws: SocketServer.StartError.self) { try server.start() }
        var after = stat()
        #expect(lstat(path, &after) == 0)
        #expect(after.st_ino == before.st_ino)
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

    // Intent (a bug: an app that closed early ended agentlinkd, and an agentlinkd that closed early ended the app):
    // the client and the daemon both write through SocketLine, and a write after the other end closed only fails.
    // Without that, SIGPIPE ends this test process.
    @Test func aWriteAfterTheOtherEndClosedFailsAndTheProcessGoesOn() throws {
        var ends: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        let line = SocketLine(fd: ends[0])
        defer { line.close() }
        // The read below gives up after 5 s by itself, as the suite's time limit cannot end it. Set while the other
        // end is open: macOS refuses it afterwards.
        var wait = timeval(tv_sec: 5, tv_usec: 0)
        try #require(setsockopt(ends[0], SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size)) == 0)
        close(ends[1])
        // A program another test is starting holds that end too until it runs; the end of the stream says none does.
        var byte: UInt8 = 0
        try #require(read(ends[0], &byte, 1) == 0)
        #expect(!line.write(try Wire.line(Request(id: "x1", call: .accounts))))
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

    /// The accounts file as saved, by account name.
    func saved(_ h: Harness) throws -> [String: Account] {
        let data = try Data(contentsOf: h.home.appendingPathComponent("accounts.json"))
        return Dictionary(uniqueKeysWithValues: try JSONDecoder().decode([Account].self, from: data).map { ($0.name, $0) })
    }

    @Test func anAPIAccountAnswersWithItsKeyAndKeepsTheConversation() async throws {
        let stub = try Stub()
        let h = try Harness()
        try await addAccount(h, port: stub.port, key: "sk-test-123")
        // The key went to the key store, not the accounts file.
        #expect(h.keys.values == ["sk-test-123"])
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
        h.keys.removeAll()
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
        #expect(h.keys.values.isEmpty)
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex"])
    }

    // A key that could not be deleted keeps its account, so remove can be tried again.
    @Test func aKeyThatCannotBeDeletedKeepsItsAccount() async throws {
        let stub = try Stub()
        let h = try Harness()
        try await addAccount(h, port: stub.port, key: "sk-test-123")
        h.keys.deleteFails = true
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "stub")))
        #expect(r.error?.code == "failed")
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex", "stub"])
        h.keys.deleteFails = false
        _ = try await h.client.collect(Request(id: h.client.nextID(), call: .remove, account: "stub"))
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex"])
    }

    // Keys and prompts go over https, or plain http only to this Mac.
    @Test func aRemotePlainHTTPServerIsRefusedAndNoKeyIsSaved() async throws {
        let h = try Harness()
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .connect, account: "remote",
                                                  provider: "api", baseURL: "http://api.example.com/v1", key: "sk-test-123")))
        #expect(r.error?.code == "bad_request")
        #expect(h.keys.values.isEmpty)
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex"])
        _ = try await h.client.collect(Request(id: h.client.nextID(), call: .connect, account: "secure", provider: "api",
                                               baseURL: "https://api.example.com/v1", key: "sk-test-456"))
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex", "secure"])
    }

    // An account saved with a remote plain-http address, as an older or hand-edited accounts file could hold, is
    // listed as not ready and refused at open, so its key is never read or sent.
    @Test func aSavedRemotePlainHTTPAccountIsNotReadyAndIsRefused() async throws {
        let h = try Harness()
        try h.keys.add("sk-test-123", account: "old.0000aaaa")
        try h.daemon.accounts.add(Account(name: "old", provider: "api", baseURL: "http://api.example.com/v1",
                                          keyItem: "old.0000aaaa"))
        let listed = try await h.client.accounts().last
        #expect(listed?.status == "not_https")
        #expect(listed?.setup == "Connect it again with an https address")
        let opened = await drain(h.client.call(Request(id: h.client.nextID(), call: .open, account: "old", model: "stub-model")))
        #expect(opened.error == AgentLinkError(code: "refused",
                                               message: "old's base URL is not https; connect it again with an https address."))
    }

    // A redirect is held to the same rule as the address it came from: one to plain http off this Mac is not
    // followed, so nothing is sent there; one that stays on this Mac is.
    @Test func aRedirectToRemotePlainHTTPIsNotFollowed() async throws {
        let stub = try Stub(mode: "redirect-remote")
        let h = try Harness()
        try await addAccount(h, port: stub.port, key: "sk-test-123")
        let id = try await h.client.open(model: "stub-model", account: "stub")
        let r = await drain(h.client.send(id, "hello"))
        #expect(r.error?.code == "failed")
        #expect(r.error?.message == "The server redirected to http://agent-link-redirect.invalid, which is not https; nothing was sent there.")
        #expect(stub.requests.count == 1)

        let local = try Stub(mode: "redirect-local")
        let h2 = try Harness()
        try await addAccount(h2, port: local.port, key: "sk-test-123")
        let id2 = try await h2.client.open(model: "stub-model", account: "stub")
        let r2 = await drain(h2.client.send(id2, "hello"))
        #expect(r2.error == nil)
        #expect(text(r2.events) == "Stub says: hello")
        #expect(local.requests.map { $0["path"] as? String } == ["/v1/chat/completions", "/v1/redirected"])
    }

    // A server that echoes the key in its error body never gets any of it into the error, even where the
    // shortened message would cut the key.
    @Test func anEchoedKeyNeverReachesTheError() async throws {
        let stub = try Stub(mode: "401-echo")
        let h = try Harness()
        try await addAccount(h, port: stub.port, key: "sk-test-123")
        let id = try await h.client.open(model: "stub-model", account: "stub")
        let r = await drain(h.client.send(id, "hello"))
        // The body is 290 x's and then "Bearer sk-test-123": the key starts at its 298th character, so cutting to
        // 300 before redacting would keep "sk-". Redacted first, the cut falls inside the mask instead.
        #expect(r.error?.message == "HTTP 401: " + String(repeating: "x", count: 290) + "Bearer [ke")
    }

    // Two agent-link homes share the one login Keychain: an account of the same name in each keeps its own key,
    // and removing it in one leaves the other's key and server pairing as they were.
    @Test func twoHomesKeepTheirOwnKeysForTheSameName() async throws {
        let shared = MemoryKeys()
        let stub = try Stub()
        let a = try Harness(keys: shared)
        let b = try Harness(keys: shared)
        try await addAccount(a, port: stub.port, key: "sk-home-a")
        try await addAccount(b, port: stub.port, key: "sk-home-b")
        _ = try await b.client.collect(Request(id: b.client.nextID(), call: .remove, account: "stub"))
        #expect(shared.values == ["sk-home-a"])
        let id = try await a.client.open(model: "stub-model", account: "stub")
        #expect(await drain(a.client.send(id, "hello")).error == nil)
        #expect(stub.requests.map { $0["auth_sha256"] as? String } == [sha256("Bearer sk-home-a")])
    }

    // A reconnect whose old key cannot be deleted still binds the new key, and names the old item - never its
    // value - so it can be deleted by hand.
    @Test func anOldKeyThatCannotBeDeletedIsNamed() async throws {
        let stub = try Stub()
        let h = try Harness()
        try await addAccount(h, port: stub.port, key: "sk-old")
        let oldItem = try #require(try saved(h)["stub"]?.keyItem)
        h.keys.deleteFails = true
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .connect, account: "stub", provider: "api",
                                                  baseURL: "http://127.0.0.1:\(stub.port)/v1", key: "sk-new")))
        #expect(r.error == nil)
        #expect(r.events.last?.event == .done)
        #expect(r.events.last?.message == "The old key could not be deleted; it stays in the login Keychain, unused, "
                + "as service agent-link, account \(oldItem).")
        let newItem = try #require(try saved(h)["stub"]?.keyItem)
        #expect(newItem != oldItem)
        #expect(Set(h.keys.values) == ["sk-old", "sk-new"])
        // A session opened after the replacement sends the new key, read through the item the account now names.
        let id = try await h.client.open(model: "stub-model", account: "stub")
        #expect(await drain(h.client.send(id, "hello")).error == nil)
        #expect(stub.requests.map { $0["auth_sha256"] as? String } == [sha256("Bearer sk-new")])
    }

    // A send whose call was cancelled before its turn started sends nothing: the stop that cancelling brings
    // found no turn yet, so the turn must not start after it.
    @Test func aCancelledSendStartsNoTurn() async throws {
        let stub = try Stub()
        let h = try Harness()
        try await addAccount(h, port: stub.port, key: "sk-test-123")
        let owner = 4_242
        h.daemon.opened(owner: owner)
        let events = Guarded<[Event]>([])
        await h.daemon.handle(Request(id: "o1", call: .open, account: "stub", model: "stub-model"), owner: owner) { e in
            events.with { $0.append(e) }
        }
        let id = try #require(events.with { $0.first?.sessionId })
        let sent = Guarded<[Event]>([])
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await h.daemon.handle(Request(id: "s1", call: .send, sessionId: id, text: "hello"), owner: owner) { e in
                sent.with { $0.append(e) }
            }
        }.value
        #expect(sent.with { $0.map(\.event) } == [.error])
        #expect(sent.with { $0.first?.message } == "The call was cancelled.")
        #expect(stub.requests.isEmpty)
        // The session itself is untouched: the next send on it, not cancelled, answers as usual.
        let next = Guarded<[Event]>([])
        await h.daemon.handle(Request(id: "s2", call: .send, sessionId: id, text: "hello"), owner: owner) { e in
            next.with { $0.append(e) }
        }
        #expect(next.with { $0.last?.event } == .done)
        #expect(next.with { $0.contains { $0.event == .error } } == false)
        #expect(stub.requests.count == 1)
        h.daemon.closeAll(owner: owner)
    }

    // A reconnect whose accounts file cannot be saved leaves the account with its old address and its old key,
    // and no new key behind.
    @Test func aReplacementThatCannotBeSavedKeepsTheOldPair() async throws {
        let stub = try Stub()
        let h = try Harness()
        try await addAccount(h, port: stub.port, key: "sk-old")
        let before = try saved(h)["stub"]
        // A folder where the accounts file's replacement is written makes that write fail.
        try FileManager.default.createDirectory(at: h.home.appendingPathComponent(".accounts.json.new"),
                                                withIntermediateDirectories: false)
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .connect, account: "stub", provider: "api",
                                                  baseURL: "https://api.example.com/v1", key: "sk-new")))
        #expect(r.error?.code == "failed")
        #expect(try saved(h)["stub"] == before)
        #expect(h.keys.values == ["sk-old"])
        let id = try await h.client.open(model: "stub-model", account: "stub")
        #expect(await drain(h.client.send(id, "hello")).error == nil)
        #expect(stub.requests.first?["auth_sha256"] as? String == sha256("Bearer sk-old"))
    }

    // A stream that stops with no finish_reason and no [DONE] is a reply cut off, not a whole one.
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
