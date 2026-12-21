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
}
