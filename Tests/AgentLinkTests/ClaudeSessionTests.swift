import AgentLink
@testable import AgentLinkDaemon
import Foundation
import Testing

// The Claude adapter through the whole path an app uses: AgentLinkClient, the socket, agentlinkd, a stand-in
// claude. Intent: the session calls (open, send, steer, stop, close, run; sessions warm between turns;
// default account is the existing sign-in with no CLAUDE_CONFIG_DIR; CLAUDE_CODE_DISABLE_AUTO_MEMORY=1; usage only
// from rate_limit_event).
@Suite(.serialized, .timeLimit(.minutes(1))) struct ClaudeSessionTests {
    @Test func runOnTheDefaultAccountUsesClaudeCodesOwnSignInAndNoKey() async throws {
        let h = try Harness()
        let (events, error) = await drain(h.client.run(model: "claude-haiku-5-5", text: "hello"))
        #expect(error == nil)
        #expect(events.first?.event == .opened)
        #expect(text(events) == "Reply to: hello.")
        #expect(events.last?.event == .done)
        let launch = try #require(h.logged("launch").first)
        #expect(launch["config_dir"] is NSNull)
        #expect(launch["has_api_key"] as? Bool == false)
        #expect(launch["has_auth_token"] as? Bool == false)
        #expect(launch["auto_memory_off"] as? String == "1")
        // run closes its session: its claude is stopped and its folder removed.
        #expect(await h.waitFor("ended"))
        // The stand-in logs its end as it is stopped, before close goes on to remove the folder.
        let cwd = try #require(launch["cwd"] as? String)
        for _ in 0..<250 where FileManager.default.fileExists(atPath: cwd) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!FileManager.default.fileExists(atPath: cwd))
    }

    @Test func openLaunchesWithTheAppsModelPromptMCPServersAndAllowedTools() async throws {
        let h = try Harness()
        let servers: [String: JSONValue] = ["app": .object(["command": .string("/bin/app-tools"),
                                                              "args": .array([.string("app.json")])])]
        let id = try await h.client.open(model: "claude-opus-5-5", system: "Be brief.", mcpServers: servers,
                                         allowedTools: ["mcp__app__run_app"], effort: "low")
        #expect(await h.waitFor("launch"))
        let argv = try #require(h.logged("launch").first?["argv"] as? [String])
        func after(_ flag: String) -> String? { argv.firstIndex(of: flag).map { argv[$0 + 1] } }
        #expect(after("--model") == "claude-opus-5-5")
        #expect(after("--system-prompt") == "Be brief.")
        #expect(after("--effort") == "low")
        #expect(after("--tools") == "")
        #expect(after("--allowedTools") == "mcp__app__run_app")
        #expect(after("--mcp-config") == #"{"mcpServers":{"app":{"args":["app.json"],"command":"/bin/app-tools"}}}"#)
        #expect(argv.contains("--strict-mcp-config"))
        #expect(argv.contains("--no-session-persistence"))
        try await h.client.close(id)
    }

    @Test func aSessionStaysWarmAcrossTurns() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: "claude-haiku-5-5")
        // Started at open, before anything is sent.
        #expect(await h.waitFor("launch"))
        let first = await drain(h.client.send(id, "one"))
        let second = await drain(h.client.send(id, "two"))
        #expect(text(first.events) == "Reply to: one.")
        #expect(text(second.events) == "Reply to: two.")
        #expect(h.logged("launch").count == 1)
        let pids = Set(h.logged("input").compactMap { $0["pid"] as? Int })
        #expect(pids.count == 1)
        try await h.client.close(id)
        #expect(await h.waitFor("ended"))
    }

    @Test func stopCutsTheTurnOffAndTheSameProcessAnswersNext() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: "claude-haiku-5-5")
        let turn = Task { await drain(h.client.send(id, "SLOW")) }
        #expect(await h.waitFor("input"))
        try await h.client.stop(id)
        let stopped = await turn.value
        #expect(stopped.error == nil)
        #expect(stopped.events.suffix(2).map(\.event) == [.cutOff, .done])
        #expect(stopped.events.first { $0.event == .cutOff }?.reason == "stopped")
        #expect(h.logged("interrupt").count == 1)
        let next = await drain(h.client.send(id, "after"))
        #expect(text(next.events) == "Reply to: after.")
        #expect(h.logged("launch").count == 1)
    }

    @Test func aStopTheProcessIgnoresReplacesItAfterTheGrace() async throws {
        let h = try Harness(interruptGrace: .milliseconds(300))
        let id = try await h.client.open(model: "claude-haiku-5-5")
        let turn = Task { await drain(h.client.send(id, "SLOW IGNORE")) }
        #expect(await h.waitFor("input"))
        try await h.client.stop(id)
        let stopped = await turn.value
        #expect(stopped.events.first { $0.event == .cutOff }?.reason == "stopped")
        #expect(stopped.events.last?.event == .done)
        let next = await drain(h.client.send(id, "after"))
        #expect(text(next.events) == "Reply to: after.")
        #expect(h.logged("launch").count == 2)
    }

    @Test func steerRedirectsTheRunningTurnInTheSameSend() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: "claude-haiku-5-5")
        let turn = Task { await drain(h.client.send(id, "SLOW")) }
        #expect(await h.waitFor("input"))
        try await h.client.steer(id, "turn left")
        let steered = await turn.value
        #expect(steered.error == nil)
        #expect(text(steered.events) == "Reply to: Reply to: turn left.")
        #expect(!steered.events.contains { $0.event == .cutOff })
        #expect(steered.events.last?.event == .done)
        #expect(h.logged("input").compactMap { $0["content"] as? String } == ["SLOW", "turn left"])
        #expect(h.logged("launch").count == 1)
    }

    @Test func steerWithNoTurnRunningIsRefused() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: "claude-haiku-5-5")
        await #expect(throws: AgentLinkError(code: "no_turn", message: "No turn is running in this session.")) {
            try await h.client.steer(id, "anything")
        }
    }

    @Test func aClaudeThatDiesMidTurnIsCutOffAndReplacedOnTheNextSend() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: "claude-haiku-5-5")
        let died = await drain(h.client.send(id, "DIE"))
        #expect(died.events.first { $0.event == .cutOff }?.reason == "exited")
        #expect(died.events.last?.event == .done)
        let next = await drain(h.client.send(id, "again"))
        #expect(text(next.events) == "Reply to: again.")
        #expect(h.logged("launch").count == 2)
    }

    // Intent (a crash reproduced with a stand-in): an agent that closed its input costs the turn sent to it, never
    // agentlinkd. Broken, the write ends this process with SIGPIPE, or the turn waits for good.
    @Test func aClaudeThatClosedItsInputFailsThatTurnAndIsReplacedOnTheNextSend() async throws {
        let h = try Harness()
        let other = try await h.client.open(model: "claude-haiku-5-5")
        let id = try await h.client.open(model: "claude-haiku-5-5")
        #expect(text(await drain(h.client.send(id, "DEAF")).events) == "Reply to: DEAF.")
        let deaf = try #require(h.logged("input").first?["pid"] as? Int)
        let lost = await drain(h.client.send(id, "lost"))
        #expect(lost.events.map(\.event) == [.cutOff, .done])
        #expect(lost.events.first?.reason == "exited")
        // The one that could not answer is stopped, not left running.
        #expect(h.logged("ended").compactMap { $0["pid"] as? Int } == [deaf])
        #expect(text(await drain(h.client.send(id, "again")).events) == "Reply to: again.")
        #expect(text(await drain(h.client.send(other, "still here")).events) == "Reply to: still here.")
        #expect(h.logged("launch").count == 3)
    }

    @Test func aRejectedRateLimitCutsTheReplyOffAsLimit() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: "claude-haiku-5-5")
        let limited = await drain(h.client.send(id, "LIMIT"))
        #expect(limited.events.first { $0.event == .cutOff }?.reason == "limit")
        #expect(limited.events.last?.event == .done)
    }

    @Test func anErrorResultFromAReadyClaudeIsAFailedError() async throws {
        let h = try Harness()
        let id = try await h.client.open(model: "claude-haiku-5-5")
        let broken = await drain(h.client.send(id, "BROKEN"))
        #expect(broken.error == AgentLinkError(code: "failed", message: "broken"))
    }

    // A recorded Claude Code turn (Haiku 5.5 calling an MCP tool, then answering), replayed whole.
    @Test func aRecordedTurnYieldsItsToolCallItsTextAndItsUsage() async throws {
        let h = try Harness()
        #expect(try await h.client.usage() == [Usage(account: "default", provider: "claude"),
                                               Usage(account: "codex", provider: "codex")])
        let id = try await h.client.open(model: "claude-haiku-5-5")
        let replay = fixtures.appendingPathComponent("claude-haiku-tool-turn.jsonl").path
        let turn = await drain(h.client.send(id, "REPLAY:" + replay))
        #expect(turn.error == nil)
        let call = try #require(turn.events.first { $0.event == .toolCall })
        #expect(call.name == "mcp__app__run_app")
        #expect(call.input == .object(["args": .array([.string("+%A")])]))
        #expect(text(turn.events) == "It's Wednesday, December 2nd. Hope your week is off to a good start!")
        // The fixture's rate_limit_event: five_hour utilization 0.75 resetting at 1796261400, seven_day 0.59 at 1796317200.
        let reported = try #require(turn.events.first { $0.event == .usage }?.usage?.first)
        #expect(reported.fiveHour == Window(usedPercent: 75, resetsAt: 1796261400))
        #expect(reported.sevenDay == Window(usedPercent: 59, resetsAt: 1796317200))
        #expect(reported.status == "allowed")
        let after = try #require(try await h.client.usage().first)
        #expect(after.fiveHour == reported.fiveHour)
        #expect(after.sevenDay == reported.sevenDay)
    }

    @Test func closingTheConnectionClosesItsSessions() async throws {
        let h = try Harness()
        let other = try AgentLinkClient(socket: URL(fileURLWithPath: h.server.path))
        _ = try await other.open(model: "claude-haiku-5-5")
        #expect(await h.waitFor("launch"))
        other.close()
        #expect(await h.waitFor("ended"))
    }

    @Test func sendToAnUnknownSessionIsRefused() async throws {
        let h = try Harness()
        let r = await drain(h.client.send("nope", "hi"))
        #expect(r.error?.code == "unknown_session")
    }

    // A session answers only the connection that opened it.
    @Test func anotherConnectionCannotDriveASession() async throws {
        let h = try Harness()
        let owner = try AgentLinkClient(socket: URL(fileURLWithPath: h.server.path))
        defer { owner.close() }
        let id = try await owner.open(model: "claude-haiku-5-5")
        #expect(await drain(h.client.send(id, "hi")).error?.code == "unknown_session")
        await #expect(throws: AgentLinkError.self) { try await h.client.steer(id, "x") }
        await #expect(throws: AgentLinkError.self) { try await h.client.stop(id) }
        await #expect(throws: AgentLinkError.self) { try await h.client.close(id) }
        let r = await drain(owner.send(id, "hello"))
        #expect(r.error == nil)
        #expect(text(r.events) == "Reply to: hello.")
    }

    // A send whose call was cancelled before its turn started gives Claude Code no prompt, and the session takes
    // the next send as usual.
    @Test func aCancelledSendStartsNoTurn() async throws {
        let h = try Harness()
        let owner = 4_243
        h.daemon.opened(owner: owner)
        defer { h.daemon.closeAll(owner: owner) }
        let events = Guarded<[Event]>([])
        await h.daemon.handle(Request(id: "o1", call: .open, model: "claude-haiku-5-5"), owner: owner) { e in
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
        let next = Guarded<[Event]>([])
        await h.daemon.handle(Request(id: "s2", call: .send, sessionId: id, text: "again"), owner: owner) { e in
            next.with { $0.append(e) }
        }
        #expect(text(next.with { $0 }) == "Reply to: again.")
    }

    // A session that finishes opening after its connection went is closed, not kept.
    @Test func aSessionOpenedForAConnectionThatWentIsClosed() async throws {
        let h = try Harness()
        let gone = 9_999
        h.daemon.opened(owner: gone)
        h.daemon.closeAll(owner: gone)
        let events = Guarded<[Event]>([])
        await h.daemon.handle(Request(id: "o1", call: .open, model: "claude-haiku-5-5"), owner: gone) { e in
            events.with { $0.append(e) }
        }
        #expect(events.with { $0.map(\.event) } == [.error])
        #expect(h.daemon.openSessionCount == 0)
        // The process was stopped at once, possibly before the stand-in logged anything; any it did start is gone.
        for pid in h.logged("launch").compactMap({ $0["pid"] as? Int }) {
            #expect(await processEnded(pid_t(pid)))
        }
    }

    // open takes the app's system prompt, MCP servers, allowed tools and cwd. A folder the app
    // names is the app's: the session runs there, and close leaves it and its files alone.
    @Test func aSessionInTheAppsFolderCallsToolsAndCloseLeavesTheFolder() async throws {
        let h = try Harness()
        let folder = h.home.appendingPathComponent("app-project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("notes.txt")
        try "keep me".write(to: file, atomically: true, encoding: .utf8)
        let servers: [String: JSONValue] = ["app": .object(["command": .string("/bin/app-tools")])]
        let id = try await h.client.open(model: "claude-haiku-5-5", system: "Use the tool.", mcpServers: servers,
                                         allowedTools: ["mcp__app__run_app"], cwd: folder.path)
        let replay = fixtures.appendingPathComponent("claude-haiku-tool-turn.jsonl").path
        let turn = await drain(h.client.send(id, "REPLAY:" + replay))
        #expect(turn.error == nil)
        #expect(turn.events.first { $0.event == .toolCall }?.name == "mcp__app__run_app")
        let launch = try #require(h.logged("launch").first)
        let ran = try #require(launch["cwd"] as? String)
        #expect(URL(fileURLWithPath: ran).resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path)
        try await h.client.close(id)
        #expect(await h.waitFor("ended"))
        #expect(try String(contentsOf: file, encoding: .utf8) == "keep me")
        // A cwd that is not a folder is refused before anything starts.
        let notAFolder = await drain(h.client.call(Request(id: h.client.nextID(), call: .open, model: "claude-haiku-5-5",
                                                           cwd: file.path)))
        #expect(notAFolder.error?.code == "bad_request")
        #expect(h.logged("launch").count == 1)
    }
}

/// Waits up to 5 s for the process to be gone.
func processEnded(_ pid: pid_t) async -> Bool {
    for _ in 0..<250 {
        if kill(pid, 0) != 0, errno == ESRCH { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}
