import AgentLink
import Foundation
import Testing

// Accounts: connect, remove and accounts with a stand-in claude. Intent: each extra account
// gets a 0700 folder and runs claude auth login with CLAUDE_CONFIG_DIR set; connect yields open_url, paste_code or
// done). A mistake could sign an account out.
@Suite(.serialized, .timeLimit(.minutes(1))) struct AccountTests {
    func mode(_ path: String) throws -> Int {
        try (FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as! NSNumber).intValue
    }

    /// Signs in `name` with the stand-in: answers paste_code with `code`, and gives the connect call's events.
    func connect(_ h: Harness, _ name: String, code: String) async -> (events: [Event], error: AgentLinkError?) {
        var events: [Event] = []
        do {
            for try await e in h.client.call(Request(id: h.client.nextID(), call: .connect, account: name, provider: "claude")) {
                events.append(e)
                if e.event == .pasteCode {
                    _ = try await h.client.collect(Request(id: h.client.nextID(), call: .connect, account: name,
                                                           provider: "claude", code: code))
                }
            }
            return (events, nil)
        } catch let e as AgentLinkError {
            return (events, e)
        } catch {
            return (events, AgentLinkError(code: "other", message: "\(error)"))
        }
    }

    @Test func theDefaultAccountIsListedAndReadyWithNothingAdded() async throws {
        let h = try Harness()
        #expect(try await h.client.accounts() == [AccountInfo(name: "default", provider: "claude", status: "ready")])
    }

    @Test func connectingAnExtraClaudeAccountSignsInInItsOwnPrivateFolder() async throws {
        let h = try Harness()
        let (events, error) = await connect(h, "work", code: "good")
        #expect(error == nil)
        #expect(events.map(\.event) == [.openURL, .pasteCode, .done])
        #expect(events.first?.url == "https://claude.com/cai/oauth/authorize?code=true&state=test")
        let folder = h.home.appendingPathComponent("accounts/claude/work").path
        #expect(try mode(folder) == 0o700)
        let login = try #require(h.logged("auth").first { ($0["argv"] as? [String]) == ["auth", "login"] })
        #expect(login["config_dir"] as? String == folder)
        #expect(h.logged("code").first?["code"] as? String == "good")
        #expect(try await h.client.accounts().map(\.name) == ["default", "work"])
        #expect(try await h.client.accounts().last?.status == "ready")
        // A session on it runs with its folder.
        _ = try await h.client.open(model: "claude-haiku-5-5", account: "work")
        #expect(await h.waitFor("launch"))
        #expect(h.logged("launch").first?["config_dir"] as? String == folder)
    }

    @Test func aSignInThatFailsLeavesNoAccountAndNoFolder() async throws {
        let h = try Harness()
        let (_, error) = await connect(h, "work", code: "wrong")
        #expect(error?.code == "failed")
        #expect(!FileManager.default.fileExists(atPath: h.home.appendingPathComponent("accounts/claude/work").path))
        #expect(try await h.client.accounts().map(\.name) == ["default"])
    }

    @Test func theDefaultAccountIsNeverSignedInOrOut() async throws {
        let h = try Harness()
        let connected = await connect(h, "default", code: "good")
        #expect(connected.error?.code == "refused")
        await #expect(throws: AgentLinkError.self) {
            _ = try await h.client.collect(Request(id: h.client.nextID(), call: .remove, account: "default"))
        }
        let signIns = h.logged("auth").filter { ($0["argv"] as? [String]).map { $0.count > 1 && $0[1] != "status" } ?? true }
        #expect(signIns.isEmpty)
    }

    @Test func removingAnExtraAccountLogsOutOnlyItsFolderAndDeletesIt() async throws {
        let h = try Harness()
        _ = await connect(h, "work", code: "good")
        let folder = h.home.appendingPathComponent("accounts/claude/work").path
        _ = try await h.client.collect(Request(id: h.client.nextID(), call: .remove, account: "work"))
        let logouts = h.logged("auth").filter { ($0["argv"] as? [String]) == ["auth", "logout"] }
        #expect(logouts.count == 1)
        #expect(logouts.first?["config_dir"] as? String == folder)
        #expect(!FileManager.default.fileExists(atPath: folder))
        #expect(try await h.client.accounts().map(\.name) == ["default"])
    }

    @Test func anAccountNameMustBeAFolderName() async throws {
        let h = try Harness()
        let r = await connect(h, "../escape", code: "good")
        #expect(r.error?.code == "bad_request")
    }

    // Review finding connection-ownership: only the connection that started a sign-in can paste its code.
    @Test func aSignInCodeIsTakenOnlyFromTheConnectionThatStartedIt() async throws {
        let h = try Harness()
        let other = try AgentLinkClient(socket: URL(fileURLWithPath: h.server.path))
        defer { other.close() }
        var events: [Event] = []
        var refused: AgentLinkError?
        for try await e in h.client.call(Request(id: h.client.nextID(), call: .connect, account: "work", provider: "claude")) {
            events.append(e)
            if e.event == .pasteCode {
                do {
                    _ = try await other.collect(Request(id: other.nextID(), call: .connect, account: "work",
                                                        provider: "claude", code: "good"))
                } catch let e as AgentLinkError { refused = e }
                _ = try await h.client.collect(Request(id: h.client.nextID(), call: .connect, account: "work",
                                                       provider: "claude", code: "good"))
            }
        }
        #expect(refused?.code == "bad_request")
        #expect(h.logged("code").map { $0["code"] as? String } == ["good"])
        #expect(events.last?.event == .done)
    }

    // Review finding removal-false-success: a logout that leaves the account signed in keeps the account and its
    // folder, so remove can be tried again.
    @Test func aLogoutThatFailsKeepsTheAccount() async throws {
        let h = try Harness()
        _ = await connect(h, "work", code: "good")
        let folder = h.home.appendingPathComponent("accounts/claude/work")
        try "yes".write(to: folder.appendingPathComponent("keep-signed-in"), atomically: true, encoding: .utf8)
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        #expect(r.error?.code == "failed")
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("signed-in").path))
        #expect(try await h.client.accounts().map(\.name) == ["default", "work"])
    }

    // Review finding account-operation-races: one sign-in per account at a time; a second is refused before it
    // starts anything.
    @Test func aSecondSignInForTheSameAccountIsRefused() async throws {
        let h = try Harness()
        let first = h.client.call(Request(id: h.client.nextID(), call: .connect, account: "work", provider: "claude"))
        var it = first.makeAsyncIterator()
        while let e = try await it.next(), e.event != .pasteCode {}
        let second = await drain(h.client.call(Request(id: h.client.nextID(), call: .connect, account: "work", provider: "claude")))
        #expect(second.error?.code == "busy")
        #expect(h.logged("auth").filter { ($0["argv"] as? [String]) == ["auth", "login"] }.count == 1)
        _ = try await h.client.collect(Request(id: h.client.nextID(), call: .connect, account: "work",
                                               provider: "claude", code: "good"))
        while let _ = try await it.next() {}
        #expect(try await h.client.accounts().map(\.name) == ["default", "work"])
    }
}

