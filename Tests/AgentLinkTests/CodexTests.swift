import AgentLink
@testable import AgentLinkDaemon
import Foundation
import Testing

/// Signs in an extra Codex account with the stand-in: once the sign-in address is out, a browser-done file in the
/// account's folder stands for the browser step (browser-fails for a sign-in the browser refused).
func connectCodex(_ h: Harness, _ name: String, marker: String = "browser-done") async -> (events: [Event], error: AgentLinkError?) {
    var events: [Event] = []
    do {
        for try await e in h.client.call(Request(id: h.client.nextID(), call: .connect, account: name, provider: "codex")) {
            events.append(e)
            if e.event == .openURL {
                try "yes".write(to: h.home.appendingPathComponent("accounts/codex/\(name)/\(marker)"), atomically: true,
                                encoding: .utf8)
            }
        }
        return (events, nil)
    } catch let e as AgentLinkError {
        return (events, e)
    } catch {
        return (events, AgentLinkError(code: "other", message: "\(error)"))
    }
}

/// The params of the stand-in's newest thread/start.
func threadStart(_ h: Harness) -> [String: Any]? {
    h.codexLogged("request", method: "thread/start").last?["params"] as? [String: Any]
}

// Codex sessions with the stand-in codex. Intent: Codex runs as codex app-server over stdio;
// the account named codex is the existing ~/.codex; the app's MCP servers pass through config overrides; turns use
// the thread and turn methods; a turn's error is classified by its typed field, never by its words.
@Suite(.serialized, .timeLimit(.minutes(1))) struct CodexSessionTests {
    @Test func aCodexSessionRunsOnCodexsOwnSignInAndStaysWarm() async throws {
        let h = try Harness()
        let (id, account) = try await h.client.openSession(model: nil, provider: "codex")
        #expect(account == "codex")
        let one = await drain(h.client.send(id, "one"))
        let two = await drain(h.client.send(id, "two"))
        #expect(text(one.events) == "Reply to: one.")
        #expect(text(two.events) == "Reply to: two.")
        #expect(two.events.last?.event == .done)
        let launches = h.codexLogged("launch")
        #expect(launches.count == 1)
        // The inherited CODEX_HOME and OPENAI_API_KEY are taken away: Codex's own ~/.codex and its sign-in pay.
        #expect(launches.first?["codex_home"] is NSNull)
        #expect(launches.first?["has_api_key"] as? Bool == false)
        #expect(h.codexLogged("request", method: "thread/start").count == 1)
        let p = try #require(threadStart(h))
        #expect(p["approvalPolicy"] as? String == "never")
        #expect(p["sandbox"] as? String == "read-only")
        #expect(p["ephemeral"] as? Bool == true)
        // No model named: the account's own default model.
        #expect(p["model"] == nil)
        #expect((p["cwd"] as? String)?.hasPrefix(h.home.appendingPathComponent("sessions").path) == true)
    }

    @Test func theAppsMCPServersPassThroughConfigOverridesAndTheAccountsOwnAreTurnedOff() async throws {
        let h = try Harness()
        try #"{"mine": {"command": "/bin/mine"}, "app": {"command": "/bin/old"}}"#
            .write(to: h.codexHome.appendingPathComponent("mcp-servers.json"), atomically: true, encoding: .utf8)
        let servers: [String: JSONValue] = [
            "app": .object(["command": .string("/bin/app"), "args": .array([.string("--stdio")]),
                            "env": .object(["K": .string("v")])]),
            "web": .object(["type": .string("http"), "url": .string("https://example.com/mcp"),
                            "headers": .object(["X-A": .string("b")])]),
        ]
        _ = try await h.client.open(model: "gpt-6-luna", system: "Be brief.", provider: "codex", mcpServers: servers,
                                    allowedTools: ["mcp__app__one", "mcp__web__two", "Read"], effort: "low")
        let p = try #require(threadStart(h))
        #expect(p["model"] as? String == "gpt-6-luna")
        #expect(p["baseInstructions"] as? String == "Be brief.")
        let config = try #require(p["config"] as? [String: Any])
        // The account's own server is off; the app's server of the same name replaces the account's.
        #expect(config["mcp_servers.mine.enabled"] as? Bool == false)
        #expect(config["mcp_servers.app.enabled"] == nil)
        let app = try #require(config["mcp_servers.app"] as? [String: Any])
        #expect(app["command"] as? String == "/bin/app")
        #expect(app["args"] as? [String] == ["--stdio"])
        #expect(app["env"] as? [String: String] == ["K": "v"])
        #expect(app["enabled_tools"] as? [String] == ["one"])
        #expect(app["default_tools_approval_mode"] as? String == "approve")
        let web = try #require(config["mcp_servers.web"] as? [String: Any])
        #expect(web["url"] as? String == "https://example.com/mcp")
        #expect(web["http_headers"] as? [String: String] == ["X-A": "b"])
        #expect(web["enabled_tools"] as? [String] == ["two"])
        // Codex's own tools are off.
        #expect(config["features.shell_tool"] as? Bool == false)
        #expect(config["web_search"] as? String == "disabled")
        #expect(config["project_doc_max_bytes"] as? Int == 0)
        #expect(config["model_reasoning_effort"] as? String == "low")
    }

    // A recorded codex-cli 0.177.4 turn (gpt-6-luna calling an MCP tool, then answering), replayed whole.
    @Test func aRecordedCodexTurnYieldsItsToolCallItsTextAndItsUsage() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: nil, provider: "codex")
        let replay = fixtures.appendingPathComponent("codex-luna-tool-turn.jsonl").path
        let turn = await drain(h.client.send(id, "REPLAY:" + replay))
        #expect(turn.error == nil)
        let calls = turn.events.filter { $0.event == .toolCall }
        #expect(calls.map(\.name) == ["mcp__echo__echo"])
        #expect(calls.first?.input == .object(["text": .string("agent-link-check")]))
        #expect(text(turn.events) == "The echo tool returned: `agent-link-check`.")
        let usage = turn.events.filter { $0.event == .usage }.compactMap(\.usage?.first)
        #expect(usage.count == 3)
        // This plan reports one window, the seven-day one.
        #expect(usage.last?.sevenDay == Window(usedPercent: 0, resetsAt: 1798474789))
        #expect(usage.last?.fiveHour == nil)
        #expect(!turn.events.contains { $0.event == .cutOff })
        #expect(turn.events.last?.event == .done)
    }

    @Test func openingASessionReadsTheAccountsLimits() async throws {
        let h = try Harness()
        _ = try await h.client.open(model: nil, provider: "codex")
        let codex = try #require(try await h.client.usage().first { $0.account == "codex" })
        #expect(codex.status == "allowed")
        #expect(codex.sevenDay == Window(usedPercent: 0, resetsAt: 1798474785))
        #expect(codex.fiveHour == nil)
    }

    @Test func stopInterruptsTheTurnAndTheSessionGoesOn() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: nil, provider: "codex")
        async let slow = drain(h.client.send(id, "SLOW"))
        #expect(await h.waitForCodex("request", method: "turn/start"))
        try await h.client.stop(id)
        let stopped = await slow
        #expect(stopped.events.first { $0.event == .cutOff }?.reason == "stopped")
        #expect(stopped.events.last?.event == .done)
        #expect(h.codexLogged("request", method: "turn/interrupt").count == 1)
        let after = await drain(h.client.send(id, "after"))
        #expect(text(after.events) == "Reply to: after.")
        #expect(h.codexLogged("launch").count == 1)
    }

    @Test func aTurnThatIgnoresItsInterruptEndsWithItsAppServer() async throws {
        let h = try Harness(interruptGrace: .milliseconds(300))
        let id = try await h.client.open(model: nil, provider: "codex")
        async let slow = drain(h.client.send(id, "SLOW IGNORE"))
        #expect(await h.waitForCodex("request", method: "turn/start"))
        try await h.client.stop(id)
        let stopped = await slow
        #expect(stopped.events.first { $0.event == .cutOff }?.reason == "stopped")
        #expect(await h.waitForCodex("ended"))
        let after = await drain(h.client.send(id, "after"))
        #expect(text(after.events) == "Reply to: after.")
        #expect(h.codexLogged("launch").count == 2)
    }

    @Test func steerAddsWordsToTheRunningTurn() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: nil, provider: "codex")
        async let slow = drain(h.client.send(id, "SLOW"))
        #expect(await h.waitForCodex("request", method: "turn/start"))
        try await h.client.steer(id, "more")
        let steered = await slow
        #expect(text(steered.events) == "Reply to: Steered: more.")
        #expect(steered.events.last?.event == .done)
        #expect(h.codexLogged("request", method: "turn/steer").count == 1)
    }

    @Test func aSteerWithNoTurnRunningIsRefused() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: nil, provider: "codex")
        await #expect(throws: AgentLinkError(code: "no_turn", message: "No turn is running in this session.")) {
            try await h.client.steer(id, "more")
        }
    }

    // Nothing here asks a person: Codex's request to run a command gets no.
    @Test func codexsRequestToRunACommandIsDeclined() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: nil, provider: "codex")
        let turn = await drain(h.client.send(id, "ASK"))
        #expect(turn.events.last?.event == .done)
        let answer = h.codexLogged("approval-answer").first?["answer"] as? [String: Any]
        #expect(answer?["decision"] as? String == "decline")
    }

    @Test func aUsageLimitWithNoOtherAccountCutsTheTurnOffAsLimit() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: nil, provider: "codex")
        let limited = await drain(h.client.send(id, "LIMIT"))
        #expect(limited.error == nil)
        let cut = try #require(limited.events.first { $0.event == .cutOff })
        #expect(cut.reason == "limit")
        #expect(cut.movedTo == nil)
        #expect(limited.events.last?.event == .done)
    }

    // Only a refused refresh marks an account to sign in again: the typed unauthorized does, and
    // another failure in the same words does not.
    @Test func onlyTheTypedUnauthorizedErrorMarksTheAccountToSignInAgain() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: nil, provider: "codex")
        func codex() async throws -> AccountInfo? { try await h.client.accounts().first { $0.name == "codex" } }
        let overloaded = await drain(h.client.send(id, "OVERLOAD"))
        #expect(overloaded.error == AgentLinkError(code: "failed", message: "Your access token could not be refreshed."))
        #expect(try await codex()?.status == "ready")
        let refused = await drain(h.client.send(id, "UNAUTH"))
        #expect(refused.error == AgentLinkError(code: "not_ready", message: "Sign in to Codex again"))
        #expect(try await codex() == AccountInfo(name: "codex", provider: "codex", status: "signed_out",
                                                 setup: "Sign in to Codex again"))
        // A fresh sign-in writes the sign-in file anew, which clears the mark.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: h.codexHome.appendingPathComponent("auth.json").path)
        #expect(try await codex()?.status == "ready")
    }

    @Test func aSignedOutCodexIsListedWithWhatToDo() async throws {
        let h = try Harness()
        try FileManager.default.removeItem(at: h.codexHome.appendingPathComponent("auth.json"))
        let codex = try await h.client.accounts().first { $0.name == "codex" }
        #expect(codex == AccountInfo(name: "codex", provider: "codex", status: "signed_out", setup: "Sign in to Codex"))
    }

    @Test func aCodexThatEndsMidTurnIsReplacedOnTheNextTurn() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: nil, provider: "codex")
        let died = await drain(h.client.send(id, "DIE"))
        #expect(died.events.first { $0.event == .cutOff }?.reason == "exited")
        #expect(died.events.last?.event == .done)
        let after = await drain(h.client.send(id, "after"))
        #expect(text(after.events) == "Reply to: after.")
        #expect(h.codexLogged("launch").count == 2)
        #expect(h.codexLogged("request", method: "thread/start").count == 2)
    }
}

// Extra Codex accounts with the stand-in. Intent: each extra account has its own CODEX_HOME
// folder with cli_auth_credentials_store="file", signed in through account/login/start, OpenAI's documented
// app-server sign-in; the account named codex is the existing ~/.codex, never signed in or out by agent-link.
@Suite(.serialized, .timeLimit(.minutes(1))) struct CodexAccountTests {
    func mode(_ url: URL) throws -> Int {
        try (FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber).intValue
    }

    @Test func connectingACodexAccountSignsInThroughTheAppServerInItsOwnPrivateFolder() async throws {
        let h = try Harness()
        let (events, error) = await connectCodex(h, "work")
        #expect(error == nil)
        #expect(events.map(\.event) == [.openURL, .done])
        #expect(events.first?.url?.hasPrefix("https://auth.openai.com/oauth/authorize?") == true)
        let folder = h.home.appendingPathComponent("accounts/codex/work")
        #expect(try mode(folder) == 0o700)
        #expect(try String(contentsOf: folder.appendingPathComponent("config.toml"), encoding: .utf8)
                == "cli_auth_credentials_store = \"file\"\n")
        let start = try #require(h.codexLogged("request", method: "account/login/start").first)
        #expect(start["codex_home"] as? String == folder.path)
        #expect((start["params"] as? [String: Any])?["type"] as? String == "chatgpt")
        // The client opens the address; the daemon's Codex opens no browser itself.
        #expect(h.codexLogged("launch").first?["browser"] as? String == "/usr/bin/true")
        #expect(try await h.client.accounts().last == AccountInfo(name: "work", provider: "codex", status: "ready"))
        let (_, account) = try await h.client.openSession(model: nil, account: "work")
        #expect(account == "work")
        #expect(h.codexLogged("launch").last?["codex_home"] as? String == folder.path)
        #expect(FileManager.default.fileExists(atPath: h.codexHome.appendingPathComponent("auth.json").path))
    }

    @Test func aSignInTheBrowserRefusedLeavesNoAccountAndNoFolder() async throws {
        let h = try Harness()
        let (_, error) = await connectCodex(h, "work", marker: "browser-fails")
        #expect(error == AgentLinkError(code: "failed", message: "The sign-in for work did not finish."))
        #expect(!FileManager.default.fileExists(atPath: h.home.appendingPathComponent("accounts/codex/work").path))
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex"])
    }

    @Test func aSignInCancelledAtItsAddressLeavesNothing() async throws {
        let h = try Harness()
        let other = try AgentLinkClient(socket: URL(fileURLWithPath: h.server.path))
        var it = other.call(Request(id: other.nextID(), call: .connect, account: "work", provider: "codex")).makeAsyncIterator()
        while let e = try await it.next(), e.event != .openURL {}
        other.close()
        // The sign-in holds the account until its cleanup has ended.
        var removing = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        for _ in 0..<250 where removing.error?.code == "busy" {
            try await Task.sleep(for: .milliseconds(20))
            removing = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        }
        #expect(removing.error?.code == "unknown_account")
        #expect(!FileManager.default.fileExists(atPath: h.home.appendingPathComponent("accounts/codex/work").path))
        #expect(await h.waitForCodex("ended"))
        #expect(h.codexLogged("logout").isEmpty)
    }

    @Test func removingACodexAccountLogsOutOnlyItsFolderAndDeletesIt() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        let folder = h.home.appendingPathComponent("accounts/codex/work")
        _ = try await h.client.collect(Request(id: h.client.nextID(), call: .remove, account: "work"))
        #expect(h.codexLogged("logout").map { $0["codex_home"] as? String } == [folder.path])
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex"])
        #expect(FileManager.default.fileExists(atPath: h.codexHome.appendingPathComponent("auth.json").path))
    }

    @Test func aLogoutThatLeavesTheSignInKeepsTheAccount() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        let folder = h.home.appendingPathComponent("accounts/codex/work")
        try "yes".write(to: folder.appendingPathComponent("keep-signed-in"), atomically: true, encoding: .utf8)
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        #expect(r.error?.code == "failed")
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("auth.json").path))
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex", "work"])
        try FileManager.default.removeItem(at: folder.appendingPathComponent("keep-signed-in"))
        let again = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        #expect(again.error == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func codexsOwnSignInIsNeverSignedInOrOut() async throws {
        let h = try Harness()
        let connected = await drain(h.client.call(Request(id: h.client.nextID(), call: .connect, account: "codex",
                                                          provider: "codex")))
        #expect(connected.error?.code == "refused")
        let removed = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "codex")))
        #expect(removed.error?.code == "refused")
        #expect(h.codexLogged("request", method: "account/login/start").isEmpty)
        #expect(h.codexLogged("logout").isEmpty)
        #expect(FileManager.default.fileExists(atPath: h.codexHome.appendingPathComponent("auth.json").path))
    }
}
