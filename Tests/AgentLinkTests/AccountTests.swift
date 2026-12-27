import AgentLink
@testable import AgentLinkDaemon
import Foundation
import Testing

// Accounts: connect, remove and accounts with a stand-in claude. Intent: each extra account gets a 0700 folder and
// is signed in by the claude auth login command connect gives, which the person runs in a terminal: Claude Code does
// the whole sign-in, and agent-link never sees its address or code. A mistake here could sign an account out or strand
// a sign-in, so removal and unfinished sign-ins are checked closely.
@Suite(.serialized, .timeLimit(.minutes(1))) struct AccountTests {
    func mode(_ path: String) throws -> Int {
        try (FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as! NSNumber).intValue
    }

    @Test func theDefaultAccountIsListedAndReadyWithNothingAdded() async throws {
        let h = try Harness()
        #expect(try await h.client.accounts() == [AccountInfo(name: "default", provider: "claude", status: "ready"),
                                                   AccountInfo(name: "codex", provider: "codex", status: "ready")])
    }

    @Test func connectingAnExtraClaudeAccountGivesTheCommandThatSignsItsOwnPrivateFolderIn() async throws {
        let h = try Harness()
        let folder = h.home.appendingPathComponent("accounts/claude/work").path
        let command = "CLAUDE_CONFIG_DIR='\(folder)' claude auth login"
        let events = try await h.client.collect(Request(id: h.client.nextID(), call: .connect, account: "work", provider: "claude"))
        #expect(events.map(\.event) == [.runCommand, .done])
        #expect(events.first?.command == command)
        #expect(try mode(folder) == 0o700)
        // Until the person runs it, agentlinkd has started no sign-in, and the account says what to do.
        #expect(h.logged("auth").filter { ($0["argv"] as? [String]) == ["auth", "login"] }.isEmpty)
        #expect(try await h.client.accounts().last == AccountInfo(name: "work", provider: "claude", status: "signed_out",
                                                                  setup: "Run in a terminal: " + command))
        #expect(try await runInShell(h, command, code: "good") == 0)
        #expect(try await h.client.accounts().last == AccountInfo(name: "work", provider: "claude", status: "ready"))
        // A session on it runs with its folder.
        _ = try await h.client.open(model: "claude-haiku-5-5", account: "work")
        #expect(await h.waitFor("launch"))
        #expect(h.logged("launch").first?["config_dir"] as? String == folder)
    }

    // The command is typed into a shell, so a home whose path holds a space and an apostrophe must survive it.
    @Test func theSignInCommandNamesTheFolderWhateverItsPathHolds() async throws {
        let h = try Harness()
        let folder = h.home.appendingPathComponent("it's a home")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(try await runInShell(h, ClaudeCode.signInCommand(configDir: folder), code: "good") == 0)
        #expect(h.logged("auth").map { $0["config_dir"] as? String } == [folder.path])
    }

    @Test func aSignInThatFailsLeavesTheAccountSignedOutAndRemovable() async throws {
        let h = try Harness()
        try await connectClaude(h, "work", code: "wrong")
        #expect(try await h.client.accounts().last?.status == "signed_out")
        _ = try await h.client.collect(Request(id: h.client.nextID(), call: .remove, account: "work"))
        #expect(!FileManager.default.fileExists(atPath: h.home.appendingPathComponent("accounts/claude/work").path))
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex"])
    }

    // Intent (a bug: a client that closed while agentlinkd was still looking for Claude Code left an account and its
    // folder behind): nothing is made for a connection that has gone.
    @Test func aConnectionThatClosesWhileClaudeCodeIsLookedForLeavesNoAccount() async throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("al-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let (found, find) = AsyncStream<Void>.makeStream()
        // The login shell's answer, held back until the connection has closed.
        let daemon = Daemon(home: home, codex: fakeCodex, keys: MemoryKeys(), run: { _, _, _ in
            for await _ in found {}
            return (0, "__PATH__/usr/bin\n/usr/bin/true\n")
        })
        daemon.opened(owner: 1)
        let events = Guarded<[Event]>([])
        let call = Task {
            await daemon.handle(Request(id: "c1", call: .connect, account: "work", provider: "claude"), owner: 1) { e in
                events.with { $0.append(e) }
            }
        }
        daemon.closeAll(owner: 1)
        find.finish()
        await call.value
        #expect(events.with { $0.map(\.event) } == [.error])
        #expect(try AccountStore(home: home).find("work") == nil)
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("accounts/claude/work").path))
    }

    @Test func theDefaultAccountIsNeverSignedInOrOut() async throws {
        let h = try Harness()
        let connected = await drain(h.client.call(Request(id: h.client.nextID(), call: .connect, account: "default",
                                                          provider: "claude")))
        #expect(connected.error?.code == "refused")
        await #expect(throws: AgentLinkError.self) {
            _ = try await h.client.collect(Request(id: h.client.nextID(), call: .remove, account: "default"))
        }
        let signIns = h.logged("auth").filter { ($0["argv"] as? [String]).map { $0.count > 1 && $0[1] != "status" } ?? true }
        #expect(signIns.isEmpty)
    }

    @Test func removingAnExtraAccountLogsOutOnlyItsFolderAndDeletesIt() async throws {
        let h = try Harness()
        try await connectClaude(h, "work")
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
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .connect, account: "../escape", provider: "claude")))
        #expect(r.error?.code == "bad_request")
    }

    // A client from before still sends the code on a second connect: it reaches no sign-in.
    @Test func aSignInCodeSentToAgentLinkGoesNowhere() async throws {
        let h = try Harness()
        try await connectClaude(h, "work", code: "wrong")
        let fd = try AgentLinkClient.connect(h.server.path)
        defer { Darwin.close(fd) }
        let line = Data(#"{"id":"1","call":"connect","provider":"claude","account":"work","code":"good"}"#.utf8) + [0x0A]
        #expect(line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) } == line.count)
        var reader = LineReader(fd: fd)
        while let got = reader.next(), try !Wire.decode(Event.self, got).ends {}
        #expect(h.logged("code").map { $0["code"] as? String } == ["wrong"])
        #expect(h.logged("auth").filter { ($0["argv"] as? [String]) == ["auth", "login"] }.count == 1)
        #expect(try await h.client.accounts().last?.status == "signed_out")
    }

    // A logout that leaves the account signed in keeps the account and its folder, so remove can be tried again.
    @Test func aLogoutThatFailsKeepsTheAccount() async throws {
        let h = try Harness()
        try await connectClaude(h, "work")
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
        try await connectClaude(h, "work")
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
        try await connectClaude(h, "work")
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

    // Connecting again, or connecting a folder an earlier version left behind, keeps the sign-in it holds.
    @Test func connectingAFolderThatIsSignedInKeepsItsSignIn() async throws {
        let h = try Harness()
        let folder = h.home.appendingPathComponent("accounts/claude/work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "yes".write(to: folder.appendingPathComponent("signed-in"), atomically: true, encoding: .utf8)
        for _ in 0..<2 {
            _ = try await h.client.collect(Request(id: h.client.nextID(), call: .connect, account: "work", provider: "claude"))
            #expect(try await h.client.accounts().map { [$0.name, $0.status] }
                    == [["default", "ready"], ["codex", "ready"], ["work", "ready"]])
        }
    }

    // An account that cannot be saved could not be removed either, so no folder stays and no command is given.
    @Test func anAccountThatCannotBeSavedLeavesNoFolder() async throws {
        let h = try Harness()
        // A folder where the accounts file's replacement is written makes that write fail.
        try FileManager.default.createDirectory(at: h.home.appendingPathComponent(".accounts.json.new"),
                                                withIntermediateDirectories: false)
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .connect, account: "work", provider: "claude")))
        #expect(r.error?.code == "failed")
        #expect(r.events.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h.home.appendingPathComponent("accounts/claude/work").path))
    }
}
