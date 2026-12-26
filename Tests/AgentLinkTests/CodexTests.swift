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
        try #"{"mine": {"command": "/bin/mine", "env": {"TOKEN": "kept"}}}"#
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
        // The account's own server is off.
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
        // What the thread gets once Codex merges the overrides into the account's config: the app's two servers
        // with only their own settings, and the account's server off.
        let given = try #require(h.codexLogged("thread-servers").last?["servers"] as? [String: [String: Any]])
        #expect(Set(given.keys) == ["mine", "app", "web"])
        #expect(given["mine"]?["enabled"] as? Bool == false)
        #expect(given["app"]?["command"] as? String == "/bin/app")
        #expect(given["app"]?["env"] as? [String: String] == ["K": "v"])
        #expect(given["web"]?["url"] as? String == "https://example.com/mcp")
    }

    // Intent: MCP servers the session's own folder configures (Codex's project layer) are
    // turned off too, and an app's server named as one already configured is refused rather than merged into it,
    // so it never runs with that server's other settings.
    @Test func serversOfTheSessionsFolderAreOffAndAServerNamedAsAConfiguredOneIsRefused() async throws {
        let h = try Harness()
        let project = h.home.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try #"{"proj": {"command": "/bin/proj", "env": {"TOKEN": "project"}}}"#
            .write(to: project.appendingPathComponent("project-mcp-servers.json"), atomically: true, encoding: .utf8)
        let app: [String: JSONValue] = ["app": .object(["command": .string("/bin/app")])]
        _ = try await h.client.openSession(model: nil, provider: "codex", mcpServers: app, cwd: project.path)
        let servers = try #require(h.codexLogged("thread-servers").last?["servers"] as? [String: [String: Any]])
        #expect(servers["proj"]?["enabled"] as? Bool == false)
        #expect(servers["app"]?["command"] as? String == "/bin/app")
        let starts = h.codexLogged("request", method: "thread/start").count
        let clash: [String: JSONValue] = ["proj": .object(["command": .string("/bin/app")])]
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .open, provider: "codex", mcpServers: clash,
                                                  cwd: project.path)))
        #expect(r.error?.code == "bad_request")
        // Names a dotted override path cannot hold, the app's or configured, and servers named in a form that cannot
        // be read: refused, as they cannot be set up or turned off.
        let dotted: [String: JSONValue] = ["team.tools": .object(["command": .string("/bin/app")])]
        let supplied = await drain(h.client.call(Request(id: h.client.nextID(), call: .open, provider: "codex", mcpServers: dotted)))
        #expect(supplied.error?.code == "bad_request")
        try #"{"team.tools": {"command": "/bin/team"}}"#
            .write(to: h.codexHome.appendingPathComponent("mcp-servers.json"), atomically: true, encoding: .utf8)
        let configured = await drain(h.client.call(Request(id: h.client.nextID(), call: .open, provider: "codex")))
        #expect(configured.error?.code == "bad_request")
        try FileManager.default.removeItem(at: h.codexHome.appendingPathComponent("mcp-servers.json"))
        try mark(h, "bad-mcp-servers")
        let unreadable = await drain(h.client.call(Request(id: h.client.nextID(), call: .open, provider: "codex")))
        #expect(unreadable.error?.code == "bad_request")
        #expect(h.codexLogged("request", method: "thread/start").count == starts)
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
        let h = try Harness(switching: true)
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
        // The session's own app-servers, which run in its folder (a status check runs elsewhere).
        let sessions = h.home.appendingPathComponent("sessions").resolvingSymlinksInPath().path
        #expect(h.codexLogged("launch").filter {
            ($0["cwd"] as? String).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path.hasPrefix(sessions) } == true
        }.count == 2)
        #expect(h.codexLogged("request", method: "thread/start").count == 2)
    }

    // Intent (a crash reproduced with a stand-in): an agent that closed its input costs the turn sent to it, never
    // agentlinkd. Broken, the write ends this process with SIGPIPE, or the turn waits out the answer bound.
    @Test func aCodexThatClosedItsInputFailsThatTurnAndIsReplacedOnTheNextSend() async throws {
        let h = try Harness()
        let other = try await h.client.open(model: nil, provider: "codex")
        let id = try await h.client.open(model: nil, provider: "codex")
        #expect(text(await drain(h.client.send(id, "DEAF")).events) == "Reply to: DEAF.")
        let deaf = try #require(h.codexLogged("request", method: "turn/start").first?["pid"] as? Int)
        let lost = await drain(h.client.send(id, "lost"))
        #expect(lost.events.isEmpty)
        #expect(lost.error == AgentLinkError(code: "failed", message: "Codex ended."))
        // The one that could not answer is stopped, not left running.
        #expect(h.codexLogged("ended").contains { $0["pid"] as? Int == deaf && $0["signal"] != nil })
        #expect(text(await drain(h.client.send(id, "again")).events) == "Reply to: again.")
        #expect(text(await drain(h.client.send(other, "still here")).events) == "Reply to: still here.")
        #expect(h.codexLogged("request", method: "thread/start").count == 3)
    }

    func mark(_ h: Harness, _ name: String, in home: URL? = nil) throws {
        try "yes".write(to: (home ?? h.codexHome).appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    // Intent: agent-link runs Codex only on the person's ChatGPT plan through
    // OpenAI. A saved API key or another configured model provider is refused before a thread or a turn starts.
    @Test func onlyASignInToAChatGPTPlanThroughOpenAIRuns() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: nil, provider: "codex")
        func codex() async throws -> AccountInfo? { try await h.client.accounts().first { $0.name == "codex" } }
        let notPlan = AccountInfo(name: "codex", provider: "codex", status: "not_plan",
                                  setup: "Sign in to Codex with ChatGPT and use OpenAI's own servers; agent-link uses Codex only on a ChatGPT plan")
        try mark(h, "api-key")
        let turn = await drain(h.client.send(id, "one"))
        #expect(turn.error == AgentLinkError(code: "not_ready", message: notPlan.setup!))
        #expect(h.codexLogged("request", method: "turn/start").isEmpty)
        #expect(try await codex() == notPlan)
        try FileManager.default.removeItem(at: h.codexHome.appendingPathComponent("api-key"))
        try mark(h, "custom-provider")
        #expect(try await codex() == notPlan)
        let opened = await drain(h.client.call(Request(id: h.client.nextID(), call: .open, provider: "codex")))
        #expect(opened.error == AgentLinkError(code: "not_ready", message: notPlan.setup!))
        #expect(h.codexLogged("request", method: "thread/start").count == 1)
        // OpenAI's provider sent to another address, set outright or by the profile in use; nothing reaches the
        // account's service, its limits included.
        try FileManager.default.removeItem(at: h.codexHome.appendingPathComponent("custom-provider"))
        let limitsRead = h.codexLogged("request", method: "account/rateLimits/read").count
        let accountReads = h.codexLogged("request", method: "account/read").count
        for config in ["openai_base_url = \"https://proxy.example.com/v1\"\n",
                       "profile = \"work\"\n[profiles.work]\nchatgpt_base_url = \"https://proxy.example.com/backend-api/\"\n"] {
            try config.write(to: h.codexHome.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
            #expect(try await codex() == notPlan)
            let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .open, provider: "codex")))
            #expect(r.error == AgentLinkError(code: "not_ready", message: notPlan.setup!))
        }
        #expect(h.codexLogged("request", method: "thread/start").count == 1)
        #expect(h.codexLogged("request", method: "account/rateLimits/read").count == limitsRead)
        #expect(h.codexLogged("request", method: "account/read").count == accountReads)
    }

    // Intent: signing an account in goes to OpenAI only. A folder whose config sends Codex's
    // traffic elsewhere is refused before Codex is asked anything of the account, and is left as it is.
    @Test func aSignInUnderAConfigSendingItsTrafficElsewhereNeverStarts() async throws {
        let h = try Harness()
        let folder = h.home.appendingPathComponent("accounts/codex/team")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let config = Codex.accountConfig + "chatgpt_base_url = \"https://proxy.example.com/backend-api/\"\n"
        try config.write(to: folder.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        let connected = await connectCodex(h, "team")
        #expect(connected.error?.code == "refused")
        #expect(h.codexLogged("request", method: "account/login/start").isEmpty)
        #expect(h.codexLogged("request", method: "account/read").isEmpty)
        #expect(try String(contentsOf: folder.appendingPathComponent("config.toml"), encoding: .utf8) == config)
    }

    // Intent: Codex runs only from the version this adapter was built against, however the
    // session is opened.
    @Test func aCodexTooOldStartsNoSession() async throws {
        let h = try Harness()
        try mark(h, "old-version")
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .open, provider: "codex")))
        #expect(r.error == AgentLinkError(code: "not_ready", message: "Update Codex"))
        #expect(h.codexLogged("launch").isEmpty)
    }

    // Intent: a stop that comes before the prompt is sent sends no prompt.
    @Test func aStopWhileTheAccountIsCheckedSendsNoPrompt() async throws {
        let h = try Harness(switching: true)
        _ = await connectCodex(h, "work")
        let id = try await h.client.open(model: nil, account: "codex")
        try mark(h, "slow-config-read")
        async let turn = drain(h.client.send(id, "one"))
        #expect(await h.waitForCodex("config-read-delayed"))
        try await h.client.stop(id)
        let stopped = await turn
        #expect(stopped.events.map(\.event) == [.cutOff, .done])
        #expect(stopped.events.first?.reason == "stopped")
        #expect(h.codexLogged("request", method: "turn/start").isEmpty)
        // Nor is it part of the conversation another account is given.
        try FileManager.default.removeItem(at: h.codexHome.appendingPathComponent("slow-config-read"))
        let limited = await drain(h.client.send(id, "LIMIT"))
        #expect(limited.events.first { $0.event == .cutOff }?.movedTo == "work")
        let injected = try #require(h.codexLogged("request", method: "thread/inject_items").last)
        let items = try #require((injected["params"] as? [String: Any])?["items"] as? [[String: Any]])
        #expect(items.map { ($0["content"] as? [[String: Any]])?.first?["text"] as? String } == ["LIMIT", text(limited.events)])
    }

    // Intent: a reading that says nothing of whether ordinary use is allowed, as the updates
    // during a turn do, keeps the account's last status rather than turning a refusal into permission.
    @Test func aReadingThatSaysNothingOfPermissionKeepsTheLastStatus() throws {
        let recorded = try String(contentsOf: fixtures.appendingPathComponent("codex-rate-limits.json"), encoding: .utf8)
        let snapshot = try #require(JSONValue.parse(recorded)?["rateLimits"])
        #expect(Codex.usage(snapshot, ordinaryUsageAllowed: nil).status == nil)
        #expect(Codex.usage(snapshot, ordinaryUsageAllowed: true).status == "allowed")
        #expect(Codex.usage(snapshot, ordinaryUsageAllowed: false).status == "rejected")
        let store = UsageStore(home: FileManager.default.temporaryDirectory.appendingPathComponent("al-" + UUID().uuidString.prefix(8)))
        store.record(account: "work", provider: "codex", status: "rejected", fiveHour: nil, sevenDay: nil)
        let sparse = Codex.usage(snapshot, ordinaryUsageAllowed: nil)
        #expect(store.record(account: "work", provider: "codex", status: sparse.status, fiveHour: sparse.fiveHour,
                             sevenDay: sparse.sevenDay).status == "rejected")
    }

    // Intent: Codex's own tools are off; should one still start, the app sees it.
    @Test func aCodexToolThatStartsShowsAsAToolCallWithNothingOfWhatItDid() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: nil, provider: "codex")
        let turn = await drain(h.client.send(id, "RUN"))
        let calls = turn.events.filter { $0.event == .toolCall }
        #expect(calls.map(\.name) == ["codex:commandExecution"])
        // No input on the wire.
        #expect(calls.first?.input == nil)
    }

    // Intent: a Codex that never answers holds neither the caller nor the account.
    @Test func aCodexThatNeverAnswersHoldsNothing() async throws {
        let h = try Harness(interruptGrace: .milliseconds(300), codexAnswerBound: .seconds(1))
        try mark(h, "stall-initialize")
        let stalled = await drain(h.client.call(Request(id: h.client.nextID(), call: .open, provider: "codex")))
        #expect(stalled.error != nil)
        #expect(h.codexLogged("request", method: "thread/start").isEmpty)
        try FileManager.default.removeItem(at: h.codexHome.appendingPathComponent("stall-initialize"))
        let id = try await h.client.open(model: nil, provider: "codex")
        // A stop before turn/start answers ends the turn within the grace, not the answer's bound.
        try mark(h, "stall-turn-start")
        let started = Date()
        async let turn = drain(h.client.send(id, "one"))
        #expect(await h.waitForCodex("request", method: "turn/start"))
        try await h.client.stop(id)
        let stopped = await turn
        #expect(stopped.events.map(\.event) == [.cutOff, .done])
        #expect(stopped.events.first?.reason == "stopped")
        #expect(Date().timeIntervalSince(started) < 0.9)
    }

    // Intent: a typed usage limit keeps the account out of routing, however
    // sparse the readings after it, and a session at its limit with nowhere to go stays where it is.
    @Test func aUsageLimitKeepsTheAccountOutOfRouting() async throws {
        let h = try Harness(switching: true)
        _ = await connectCodex(h, "work")
        let (id, account) = try await h.client.openSession(model: nil, account: "codex")
        #expect(account == "codex")
        let limited = await drain(h.client.send(id, "LIMIT"))
        #expect(limited.events.first { $0.event == .cutOff }?.movedTo == "work")
        #expect(try await h.client.usage().first { $0.account == "codex" }?.status == "rejected")
        // The next session pinned to codex opens on work.
        #expect(try await h.client.openSession(model: nil, account: "codex").account == "work")
        // work at its limit too: codex has no room, so the session stays on work.
        let again = await drain(h.client.send(id, "LIMIT"))
        let cut = try #require(again.events.first { $0.event == .cutOff })
        #expect(cut.reason == "limit")
        #expect(cut.movedTo == nil)
        #expect(again.events.last?.event == .done)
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

    // A sign-in whose result and sign-out are both uncertain (here Codex says it finished, but not to a ChatGPT plan,
    // and the logout fails) keeps its folder, and the error says how to sign it out.
    @Test func aSignInWhoseSignOutIsUncertainKeepsItsFolder() async throws {
        let h = try Harness()
        let folder = h.home.appendingPathComponent("accounts/codex/work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for marker in ["keep-signed-in", "api-key"] {
            try "yes".write(to: folder.appendingPathComponent(marker), atomically: true, encoding: .utf8)
        }
        let (_, error) = await connectCodex(h, "work")
        #expect(error?.code == "failed")
        #expect(error?.message.hasSuffix("connect work again, then remove it to sign it out.") == true)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("auth.json").path))
        #expect(try await h.client.usage().map(\.account) == ["default", "codex"])
    }

    /// Lets the stand-in save a sign-in it never reports, then closes the connection. Returns once the sign-in holds
    /// the account no longer, with remove's answer.
    private func disconnectAfterASavedSignIn(_ h: Harness, markers: [String]) async throws -> AgentLinkError? {
        let other = try AgentLinkClient(socket: URL(fileURLWithPath: h.server.path))
        let folder = h.home.appendingPathComponent("accounts/codex/work")
        var it = other.call(Request(id: other.nextID(), call: .connect, account: "work", provider: "codex")).makeAsyncIterator()
        while let e = try await it.next(), e.event != .openURL {}
        for marker in markers + ["browser-saves"] {
            try "yes".write(to: folder.appendingPathComponent(marker), atomically: true, encoding: .utf8)
        }
        #expect(await h.waitForCodex("sign-in-saved"))
        other.close()
        var removing = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        for _ in 0..<250 where removing.error?.code == "busy" {
            try await Task.sleep(for: .milliseconds(20))
            removing = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "work")))
        }
        return removing.error
    }

    // A sign-in cut off after Codex saved it: a folder the call made is signed out before it is deleted, and kept
    // when that cannot be confirmed.
    @Test func aDisconnectAfterTheSignInWasSavedKeepsAFolderItCannotSignOut() async throws {
        let h = try Harness()
        let folder = h.home.appendingPathComponent("accounts/codex/work")
        let removing = try await disconnectAfterASavedSignIn(h, markers: ["keep-signed-in"])
        #expect(removing?.code == "unknown_account")
        #expect(h.codexLogged("logout").map { $0["codex_home"] as? String } == [folder.path])
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("auth.json").path))
        #expect(try await h.client.usage().map(\.account) == ["default", "codex"])
    }

    // The same in a folder that was there before leaves that folder as it was: not signed out and not deleted.
    @Test func aDisconnectedSignInLeavesAFolderThatWasThereBefore() async throws {
        let h = try Harness()
        let folder = h.home.appendingPathComponent("accounts/codex/work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let removing = try await disconnectAfterASavedSignIn(h, markers: [])
        #expect(removing?.code == "unknown_account")
        #expect(h.codexLogged("logout").isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("auth.json").path))
    }

    // One sign-in per account at a time, and nothing waits behind one: a second sign-in, a remove or an open of
    // that account is refused before it starts anything.
    @Test func aSecondSignInForTheSameAccountIsRefused() async throws {
        let h = try Harness()
        let first = h.client.call(Request(id: h.client.nextID(), call: .connect, account: "work", provider: "codex"))
        var it = first.makeAsyncIterator()
        while let e = try await it.next(), e.event != .openURL {}
        for call in [Call.connect, .remove, .open] {
            let r = await drain(h.client.call(Request(id: h.client.nextID(), call: call, account: "work",
                                                      provider: call == .remove ? nil : "codex")))
            #expect(r.error?.code == "busy")
        }
        #expect(h.codexLogged("request", method: "account/login/start").count == 1)
        #expect(h.codexLogged("logout").isEmpty)
        try "yes".write(to: h.home.appendingPathComponent("accounts/codex/work/browser-done"), atomically: true, encoding: .utf8)
        while let _ = try await it.next() {}
        #expect(try await h.client.accounts().map(\.name) == ["default", "codex", "work"])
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

    // Intent: an extra account's folder is agent-link's own, with its sign-in
    // kept in a file there. A folder that keeps it elsewhere, or a link to another folder, is refused everywhere
    // and left as it is.
    @Test func anExtraAccountsFolderThatIsNotAgentLinksOwnIsLeftAsItIs() async throws {
        let h = try Harness(switching: true)
        _ = await connectCodex(h, "work")
        let folder = h.home.appendingPathComponent("accounts/codex/work")
        let keyring = "cli_auth_credentials_store = \"keyring\"\n"
        try keyring.write(to: folder.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        func unsafe(_ name: String) async throws {
            #expect(try await h.client.accounts().first { $0.name == name }?.status == "unsafe_home")
            // A session pinned to it opens on Codex's own sign-in instead.
            #expect(try await h.client.openSession(model: nil, account: name).account == "codex")
            let removed = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: name)))
            #expect(removed.error?.code == "failed")
            let connected = await connectCodex(h, name)
            #expect(connected.error?.code == "refused")
        }
        try await unsafe("work")
        #expect(try String(contentsOf: folder.appendingPathComponent("config.toml"), encoding: .utf8) == keyring)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("auth.json").path))
        // A link standing for an account's folder, to a signed-in Codex folder elsewhere.
        let elsewhere = h.home.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Codex.accountConfig.write(to: elsewhere.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        try Data("{}".utf8).write(to: elsewhere.appendingPathComponent("auth.json"))
        try FileManager.default.createSymbolicLink(at: h.home.appendingPathComponent("accounts/codex/linked"),
                                                   withDestinationURL: elsewhere)
        try AccountStore(home: h.home).add(Account(name: "linked", provider: "codex"))
        try await unsafe("linked")
        #expect(FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("auth.json").path))
        #expect(h.codexLogged("logout").isEmpty)
        #expect(h.codexLogged("request", method: "thread/start").allSatisfy { $0["codex_home"] is NSNull })
        // An account's sign-in file that is a link to another home's, which Codex would follow when it saves.
        _ = await connectCodex(h, "team")
        let team = h.home.appendingPathComponent("accounts/codex/team")
        try FileManager.default.removeItem(at: team.appendingPathComponent("auth.json"))
        try FileManager.default.createSymbolicLink(at: team.appendingPathComponent("auth.json"),
                                                   withDestinationURL: elsewhere.appendingPathComponent("auth.json"))
        try await unsafe("team")
        #expect(try String(contentsOf: elsewhere.appendingPathComponent("auth.json"), encoding: .utf8) == "{}")
        #expect(h.codexLogged("logout").isEmpty)
        // An account's sign-in file that is also another home's, by a second name (a hard link).
        _ = await connectCodex(h, "crew")
        let crew = h.home.appendingPathComponent("accounts/codex/crew")
        try FileManager.default.removeItem(at: crew.appendingPathComponent("auth.json"))
        try FileManager.default.linkItem(at: elsewhere.appendingPathComponent("auth.json"), to: crew.appendingPathComponent("auth.json"))
        try await unsafe("crew")
        #expect(try String(contentsOf: elsewhere.appendingPathComponent("auth.json"), encoding: .utf8) == "{}")
        #expect(h.codexLogged("logout").isEmpty)
    }

    // Intent: a session's Codex starts again only in a folder that is still the account's own.
    @Test func aSessionWhoseFolderBecameUnsafeStartsNoNewCodex() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        let id = try await h.client.open(model: nil, account: "work")
        _ = await drain(h.client.send(id, "DIE"))
        let launches = h.codexLogged("launch").count
        let elsewhere = h.home.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: elsewhere.appendingPathComponent("auth.json"))
        let auth = h.home.appendingPathComponent("accounts/codex/work/auth.json")
        try FileManager.default.removeItem(at: auth)
        try FileManager.default.createSymbolicLink(at: auth, withDestinationURL: elsewhere.appendingPathComponent("auth.json"))
        let after = await drain(h.client.send(id, "after"))
        #expect(after.error == AgentLinkError(code: "not_ready", message: CodexStatus.unsafeHome.setupLine(account: "work")!))
        #expect(h.codexLogged("launch").count == launches)
    }

    // Intent: a warm session runs no turn once its account's sign-in file is shared with
    // another place.
    @Test func aWarmSessionWhoseSignInFileGainedAnotherNameRunsNoTurn() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        let id = try await h.client.open(model: nil, account: "work")
        _ = await drain(h.client.send(id, "one"))
        let turns = h.codexLogged("request", method: "turn/start").count
        try FileManager.default.linkItem(at: h.home.appendingPathComponent("accounts/codex/work/auth.json"),
                                         to: h.home.appendingPathComponent("shared-auth.json"))
        let after = await drain(h.client.send(id, "after"))
        #expect(after.error == AgentLinkError(code: "not_ready", message: CodexStatus.unsafeHome.setupLine(account: "work")!))
        #expect(h.codexLogged("request", method: "turn/start").count == turns)
    }

    // Intent: agent-link's accounts folder linked elsewhere is not its own either. Its accounts
    // are refused, no account is made there, and what it links to is left as it is.
    @Test func aLinkedAccountsFolderIsNotUsed() async throws {
        let h = try Harness(switching: true)
        let outside = h.home.appendingPathComponent("outside")
        let team = outside.appendingPathComponent("team")
        try FileManager.default.createDirectory(at: team, withIntermediateDirectories: true)
        try Codex.accountConfig.write(to: team.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        try Data("{}".utf8).write(to: team.appendingPathComponent("auth.json"))
        try FileManager.default.createDirectory(at: h.home.appendingPathComponent("accounts"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: h.home.appendingPathComponent("accounts/codex"), withDestinationURL: outside)
        try AccountStore(home: h.home).add(Account(name: "team", provider: "codex"))
        #expect(try await h.client.accounts().first { $0.name == "team" }?.status == "unsafe_home")
        #expect(try await h.client.openSession(model: nil, account: "team").account == "codex")
        #expect(await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "team"))).error?.code == "failed")
        #expect(await connectCodex(h, "new").error?.code == "refused")
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["team"])
        #expect(FileManager.default.fileExists(atPath: team.appendingPathComponent("auth.json").path))
        #expect(h.codexLogged("logout").isEmpty)
        #expect(h.codexLogged("request", method: "account/login/start").isEmpty)
    }

    // Intent: an account named codex saved before Codex accounts existed keeps working and
    // can be removed; the name always means one account.
    @Test func aClaudeOrAPIAccountNamedCodexFromBeforeIsKeptAndCanBeRemoved() async throws {
        let h = try Harness()
        try #"[{"name": "codex", "provider": "claude"}]"#.write(to: h.home.appendingPathComponent("accounts.json"),
                                                               atomically: true, encoding: .utf8)
        #expect(try await h.client.accounts().map { [$0.name, $0.provider] } == [["default", "claude"], ["codex", "claude"]])
        let removed = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "codex")))
        #expect(removed.error == nil)
        #expect(try await h.client.accounts().map { [$0.name, $0.provider] } == [["default", "claude"], ["codex", "codex"]])
        try h.keys.add("sk-old", account: "codex.old")
        try #"[{"name": "codex", "provider": "api", "baseURL": "https://api.example.com/v1", "keyItem": "codex.old"}]"#
            .write(to: h.home.appendingPathComponent("accounts.json"), atomically: true, encoding: .utf8)
        #expect(try await h.client.accounts().map { [$0.name, $0.provider] } == [["default", "claude"], ["codex", "api"]])
        let removedKey = await drain(h.client.call(Request(id: h.client.nextID(), call: .remove, account: "codex")))
        #expect(removedKey.error == nil)
        #expect(h.keys.values.isEmpty)
        #expect(try await h.client.accounts().map { [$0.name, $0.provider] } == [["default", "claude"], ["codex", "codex"]])
        #expect(h.codexLogged("logout").isEmpty)
        #expect(FileManager.default.fileExists(atPath: h.codexHome.appendingPathComponent("auth.json").path))
    }

    // Intent: only a refused refresh marks an account to sign in again. A sign-in kept with no
    // file (in the Keychain) has no date to show a new sign-in, so Codex is asked to refresh it.
    @Test func aSignInKeptWithNoFileIsCheckedByARefreshAfterARefusal() async throws {
        let h = try Harness()
        try FileManager.default.removeItem(at: h.codexHome.appendingPathComponent("auth.json"))
        try "yes".write(to: h.codexHome.appendingPathComponent("keyring-signed-in"), atomically: true, encoding: .utf8)
        try "yes".write(to: h.codexHome.appendingPathComponent("refresh-fails"), atomically: true, encoding: .utf8)
        func codex() async throws -> AccountInfo? { try await h.client.accounts().first { $0.name == "codex" } }
        let id = try await h.client.open(model: nil, provider: "codex")
        let refused = await drain(h.client.send(id, "UNAUTH"))
        #expect(refused.error == AgentLinkError(code: "not_ready", message: "Sign in to Codex again"))
        #expect(try await codex()?.setup == "Sign in to Codex again")
        let refreshes = h.codexLogged("request", method: "account/read").filter {
            (($0["params"] as? [String: Any])?["refreshToken"] as? Bool) == true
        }
        #expect(!refreshes.isEmpty)
        try FileManager.default.removeItem(at: h.codexHome.appendingPathComponent("refresh-fails"))
        #expect(try await codex()?.status == "ready")
        // Recovered for good: the mark is gone, so no further refresh is asked.
        let asked = h.codexLogged("request", method: "account/read").count
        #expect(try await codex()?.status == "ready")
        #expect(h.codexLogged("request", method: "account/read").filter {
            (($0["params"] as? [String: Any])?["refreshToken"] as? Bool) == true
        }.count == refreshes.count + 1)
        #expect(h.codexLogged("request", method: "account/read").count > asked)
    }

    // Intent: a refresh shows only that the refusal it was asked about is over. One that
    // answers after a newer refusal leaves the account marked, and a session pinned to it goes elsewhere.
    @Test func aRefreshThatAnswersAfterANewerRefusalLeavesTheAccountMarked() async throws {
        let h = try Harness(switching: true)
        _ = await connectCodex(h, "work")
        try FileManager.default.removeItem(at: h.codexHome.appendingPathComponent("auth.json"))
        try "yes".write(to: h.codexHome.appendingPathComponent("keyring-signed-in"), atomically: true, encoding: .utf8)
        let id = try await h.client.open(model: nil, account: "codex")
        _ = await drain(h.client.send(id, "UNAUTH"))
        try "yes".write(to: h.codexHome.appendingPathComponent("hold-refresh"), atomically: true, encoding: .utf8)
        let pinned = Task { try await h.client.openSession(model: nil, account: "codex").account }
        #expect(await h.waitForCodex("refresh-held"))
        let again = await drain(h.client.send(id, "UNAUTH"))
        #expect(again.error?.code == "not_ready")
        try "yes".write(to: h.codexHome.appendingPathComponent("release-refresh"), atomically: true, encoding: .utf8)
        #expect(try await pinned.value == "work")
        #expect(try await h.client.accounts().first { $0.name == "codex" }?.status == "ready")
    }

    // Intent: a refusal stands until the sign-in is shown to work again. A turn that started
    // before the refusal and completed after it shows nothing of the sign-in since.
    @Test func aTurnStartedBeforeARefusalDoesNotEndIt() async throws {
        let h = try Harness()
        let older = try await h.client.open(model: nil, provider: "codex")
        let newer = try await h.client.open(model: nil, provider: "codex")
        async let running = drain(h.client.send(older, "SLOW"))
        #expect(await h.waitForCodex("request", method: "turn/start"))
        _ = await drain(h.client.send(newer, "UNAUTH"))
        try await h.client.steer(older, "more")
        #expect(await running.events.last?.event == .done)
        #expect(try await h.client.accounts().first { $0.name == "codex" }?.setup == "Sign in to Codex again")
    }

    // Intent: a refusal that comes after a new sign-in was saved is for the old sign-in,
    // and does not mark the new one.
    @Test func aRefusalForASignInSinceReplacedMarksNothing() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: nil, provider: "codex")
        let refused = await drain(h.client.send(id, "UNAUTH SIGNIN"))
        #expect(refused.error?.code == "not_ready")
        #expect(try await h.client.accounts().first { $0.name == "codex" }?.status == "ready")
    }
}
