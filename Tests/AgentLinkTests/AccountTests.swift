import AgentLink
@testable import AgentLinkDaemon
import Foundation
import Testing

// Accounts: connect, remove and accounts with a stand-in claude. Intent: each extra account gets a 0700 folder and
// runs claude auth login with CLAUDE_CONFIG_DIR set; connect yields open_url, paste_code or done. A mistake here
// could sign an account out or strand a sign-in, so removal and failed sign-ins are checked closely.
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
        #expect(try await h.client.accounts() == [AccountInfo(name: "default", provider: "claude", status: "ready"),
                                                   AccountInfo(name: "codex", provider: "codex", status: "ready")])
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
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex", "work"])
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
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex"])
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
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex"])
    }

    @Test func anAccountNameMustBeAFolderName() async throws {
        let h = try Harness()
        let r = await connect(h, "../escape", code: "good")
        #expect(r.error?.code == "bad_request")
    }

    // Only the connection that started a sign-in can paste its code.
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

    // A logout that leaves the account signed in keeps the account and its folder, so remove can be tried again.
    @Test func aLogoutThatFailsKeepsTheAccount() async throws {
        let h = try Harness()
        _ = await connect(h, "work", code: "good")
        let folder = h.home.appendingPathComponent("accounts/claude/work")
        try "yes".write(to: folder.appendingPathComponent("keep-signed-in"), atomically: true, encoding: .utf8)
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        #expect(r.error?.code == "failed")
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("signed-in").path))
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex", "work"])
        // Once logout works, the same remove finishes.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("keep-signed-in"))
        let again = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        #expect(again.error == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex"])
    }

    // A failed logout whose result cannot be read either (auth status fails too) is not taken for signed out: the
    // account and its folder stay.
    @Test func aLogoutWhoseResultIsUnknownKeepsTheAccount() async throws {
        let h = try Harness()
        _ = await connect(h, "work", code: "good")
        let folder = h.home.appendingPathComponent("accounts/claude/work")
        for marker in ["keep-signed-in", "status-fails"] {
            try "yes".write(to: folder.appendingPathComponent(marker), atomically: true, encoding: .utf8)
        }
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        #expect(r.error?.code == "failed")
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("signed-in").path))
        #expect(try await h.client.usage().map(\.account) == ["default", "codex", "work"])
        // Once logout works, the same remove finishes.
        for marker in ["keep-signed-in", "status-fails"] {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(marker))
        }
        let again = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        #expect(again.error == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(try await h.client.usage().map(\.account) == ["default", "codex"])
    }

    // A folder whose presence cannot be read (a folder above it is unreadable) is not taken for absent: remove
    // runs no logout, keeps the account, and finishes once the folder can be read again.
    @Test func aFolderThatCannotBeCheckedKeepsTheAccount() async throws {
        let h = try Harness()
        _ = await connect(h, "work", code: "good")
        let parent = h.home.appendingPathComponent("accounts/claude")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        #expect(r.error?.code == "failed")
        #expect(h.logged("auth").filter { ($0["argv"] as? [String]) == ["auth", "logout"] }.isEmpty)
        #expect(try await h.client.usage().map(\.account) == ["default", "codex", "work"])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        let again = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        #expect(again.error == nil)
        #expect(try await h.client.usage().map(\.account) == ["default", "codex"])
    }

    // An accounts file whose presence cannot be read is not taken for no file, which a later save would overwrite.
    @Test func anAccountsFileThatCannotBeCheckedIsAnError() throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("al-" + UUID().uuidString.prefix(8))
        let store = AccountStore(home: home)
        try store.add(Account(name: "work", provider: Provider.claude))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: home.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
            try? FileManager.default.removeItem(at: home)
        }
        #expect(throws: POSIXError.self) { try store.list() }
    }

    // A folder left by an earlier sign-in that was never saved is not deleted while it may still be signed in:
    // here the login exits 0 but its status cannot be read, and the logout fails, so the folder stays and the
    // error says how to sign it out.
    @Test func aSignInWhoseSignOutIsUncertainKeepsItsFolder() async throws {
        let h = try Harness()
        let folder = h.home.appendingPathComponent("accounts/claude/work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for marker in ["keep-signed-in", "status-fails"] {
            try "yes".write(to: folder.appendingPathComponent(marker), atomically: true, encoding: .utf8)
        }
        let (_, error) = await connect(h, "work", code: "good")
        #expect(error?.code == "failed")
        #expect(error?.message.hasSuffix("connect work again, then remove it to sign it out.") == true)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("signed-in").path))
        #expect(try await h.client.usage().map(\.account) == ["default", "codex"])
    }

    // Signs in in the stand-in's browser, with no code pasted, then closes the connection before the login ends,
    // so the login gives no exit status. Returns once the sign-in holds the account no longer, with remove's answer.
    private func disconnectAfterABrowserSignIn(_ h: Harness, markers: [String]) async throws -> AgentLinkError? {
        let other = try AgentLinkClient(socket: URL(fileURLWithPath: h.server.path))
        let folder = h.home.appendingPathComponent("accounts/claude/work")
        var it = other.call(Request(id: other.nextID(), call: .connect, account: "work", provider: "claude")).makeAsyncIterator()
        while let e = try await it.next(), e.event != .pasteCode {}
        // The marker is cleared before browser-done is written, so the stand-in's own write is the one awaited.
        let signedIn = folder.appendingPathComponent("signed-in").path
        try? FileManager.default.removeItem(atPath: signedIn)
        for marker in markers + ["browser-done"] {
            try "yes".write(to: folder.appendingPathComponent(marker), atomically: true, encoding: .utf8)
        }
        for _ in 0..<250 where !FileManager.default.fileExists(atPath: signedIn) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(FileManager.default.fileExists(atPath: signedIn))
        other.close()
        var removing = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        for _ in 0..<250 where removing.error?.code == "busy" {
            try await Task.sleep(for: .milliseconds(20))
            removing = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        }
        return removing.error
    }

    // A login cut off after Claude Code saved a sign-in gives no exit status, whether the sign-in came by a pasted
    // code or in the browser alone. A folder it made is signed out before it is deleted, and kept when that
    // cannot be confirmed.
    @Test func aDisconnectAfterTheSignInWasSavedKeepsAFolderItCannotSignOut() async throws {
        let h = try Harness()
        let folder = h.home.appendingPathComponent("accounts/claude/work")
        let removing = try await disconnectAfterABrowserSignIn(h, markers: ["keep-signed-in"])
        #expect(removing?.code == "unknown_account")
        let logouts = h.logged("auth").filter { ($0["argv"] as? [String]) == ["auth", "logout"] }
        #expect(logouts.map { $0["config_dir"] as? String } == [folder.path])
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("signed-in").path))
        #expect(try await h.client.usage().map(\.account) == ["default", "codex"])
    }

    // The same cut-off login in a folder that was there before, such as one kept signed in by an earlier sign-in
    // that could not be saved, leaves that folder as it was: not signed out and not deleted.
    @Test func aDisconnectedSignInLeavesAFolderThatWasThereBefore() async throws {
        let h = try Harness()
        let folder = h.home.appendingPathComponent("accounts/claude/work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "yes".write(to: folder.appendingPathComponent("signed-in"), atomically: true, encoding: .utf8)
        let removing = try await disconnectAfterABrowserSignIn(h, markers: [])
        #expect(removing?.code == "unknown_account")
        #expect(h.logged("auth").filter { ($0["argv"] as? [String]) == ["auth", "logout"] }.isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("signed-in").path))
    }

    // A sign-in that fails in a folder that was there before leaves that folder as it was.
    @Test func aFailedSignInLeavesAFolderThatWasThereBefore() async throws {
        let h = try Harness()
        let folder = h.home.appendingPathComponent("accounts/claude/work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "yes".write(to: folder.appendingPathComponent("signed-in"), atomically: true, encoding: .utf8)
        let (_, error) = await connect(h, "work", code: "wrong")
        #expect(error?.code == "failed")
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("signed-in").path))
        #expect(h.logged("auth").filter { ($0["argv"] as? [String]) == ["auth", "logout"] }.isEmpty)
    }

    // A new account that signed in but could not be saved is signed out and its folder deleted, since remove could
    // not find it to clean up.
    @Test func aSignInThatCannotBeSavedIsUndone() async throws {
        let h = try Harness()
        // A folder where the accounts file's replacement is written makes that write fail.
        try FileManager.default.createDirectory(at: h.home.appendingPathComponent(".accounts.json.new"),
                                                withIntermediateDirectories: false)
        let (_, error) = await connect(h, "work", code: "good")
        let folder = h.home.appendingPathComponent("accounts/claude/work").path
        #expect(error?.code == "failed")
        #expect(error?.message.hasSuffix("The sign-in was undone; connect it again.") == true)
        let logouts = h.logged("auth").filter { ($0["argv"] as? [String]) == ["auth", "logout"] }
        #expect(logouts.map { $0["config_dir"] as? String } == [folder])
        #expect(!FileManager.default.fileExists(atPath: folder))
    }

    // One sign-in per account at a time, and nothing waits behind one: a second sign-in, a remove or an open of
    // that account is refused before it starts anything.
    @Test func aSecondSignInForTheSameAccountIsRefused() async throws {
        let h = try Harness()
        let first = h.client.call(Request(id: h.client.nextID(), call: .connect, account: "work", provider: "claude"))
        var it = first.makeAsyncIterator()
        while let e = try await it.next(), e.event != .pasteCode {}
        let second = await drain(h.client.call(Request(id: h.client.nextID(), call: .connect, account: "work", provider: "claude")))
        #expect(second.error?.code == "busy")
        let removing = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        #expect(removing.error?.code == "busy")
        let opening = await drain(h.client.call(Request(id: h.client.nextID(), call: .open, account: "work",
                                                        model: "claude-haiku-5-5")))
        #expect(opening.error?.code == "busy")
        #expect(h.logged("auth").filter { ($0["argv"] as? [String]) == ["auth", "login"] }.count == 1)
        #expect(h.logged("auth").filter { ($0["argv"] as? [String]) == ["auth", "logout"] }.isEmpty)
        _ = try await h.client.collect(Request(id: h.client.nextID(), call: .connect, account: "work",
                                               provider: "claude", code: "good"))
        while let _ = try await it.next() {}
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex", "work"])
    }
}

