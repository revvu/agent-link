import AgentLink
@testable import AgentLinkDaemon
import Foundation
import Testing

// The router's order. Intent: pick the account with the most room, count unknown as room,
// then the least recently used.
@Suite struct RouterTests {
    let now = Date(timeIntervalSince1970: 1_797_869_989)
    var ahead: Double { now.timeIntervalSince1970 + 3600 }
    var past: Double { now.timeIntervalSince1970 - 3600 }

    @Test func anAccountWithNoReadingHasAllItsRoom() {
        #expect(Router.room(nil, now: now) == 100)
        #expect(Router.room(Usage(account: "work", provider: "codex"), now: now) == 100)
    }

    @Test func roomIsWhatTheFullerWindowLeaves() {
        let u = Usage(account: "work", provider: "claude", status: "allowed",
                      fiveHour: Window(usedPercent: 30, resetsAt: ahead), sevenDay: Window(usedPercent: 60, resetsAt: ahead))
        #expect(Router.room(u, now: now) == 40)
    }

    @Test func aWindowThatHasResetSinceItsReadingCountsAsEmpty() {
        let u = Usage(account: "work", provider: "claude", status: "allowed",
                      fiveHour: Window(usedPercent: 90, resetsAt: past), sevenDay: Window(usedPercent: 20, resetsAt: ahead))
        #expect(Router.room(u, now: now) == 80)
    }

    @Test func aRejectedReadingHasNoRoomUntilItsWindowsReset() {
        let waiting = Usage(account: "work", provider: "codex", status: "rejected",
                            sevenDay: Window(usedPercent: 100, resetsAt: ahead))
        #expect(Router.room(waiting, now: now) == 0)
        let reset = Usage(account: "work", provider: "codex", status: "rejected",
                          sevenDay: Window(usedPercent: 100, resetsAt: past))
        #expect(Router.room(reset, now: now) == 100)
        // With no window to say when it ends, the refusal stands.
        #expect(Router.room(Usage(account: "work", provider: "codex", status: "rejected"), now: now) == 0)
    }

    // Intent: once the window that ran out resets, the room is what the other windows leave.
    @Test func onceTheWindowThatRanOutResetsTheOtherWindowsSayTheRoom() {
        let u = Usage(account: "work", provider: "claude", status: "rejected",
                      fiveHour: Window(usedPercent: 100, resetsAt: past), sevenDay: Window(usedPercent: 40, resetsAt: ahead))
        #expect(Router.room(u, now: now) == 60)
        let stillOut = Usage(account: "work", provider: "claude", status: "rejected",
                             fiveHour: Window(usedPercent: 30, resetsAt: past), sevenDay: Window(usedPercent: 100, resetsAt: ahead))
        #expect(Router.room(stillOut, now: now) == 0)
    }

    // A refusal no full window explains (Codex's typed usage limit, or ordinary usage not allowed) holds until every
    // window it reported resets.
    @Test func aRefusalNoFullWindowExplainsHoldsUntilEveryWindowResets() {
        let held = Usage(account: "work", provider: "codex", status: "rejected",
                         fiveHour: Window(usedPercent: 20, resetsAt: past), sevenDay: Window(usedPercent: 40, resetsAt: ahead))
        #expect(Router.room(held, now: now) == 0)
        let over = Usage(account: "work", provider: "codex", status: "rejected",
                         sevenDay: Window(usedPercent: 40, resetsAt: past))
        #expect(Router.room(over, now: now) == 100)
    }

    @Test func theOrderIsMostRoomThenLeastRecentlyUsedThenName() {
        func used(_ percent: Double) -> Usage {
            Usage(account: "", provider: "codex", status: "allowed", sevenDay: Window(usedPercent: percent, resetsAt: ahead))
        }
        let candidates = [
            Router.Candidate(name: "full", usage: used(100), lastUsed: nil),
            Router.Candidate(name: "half", usage: used(50), lastUsed: nil),
            Router.Candidate(name: "recent", usage: nil, lastUsed: now),
            Router.Candidate(name: "older", usage: used(0), lastUsed: now.addingTimeInterval(-60)),
            Router.Candidate(name: "never-b", usage: nil, lastUsed: nil),
            Router.Candidate(name: "never-a", usage: nil, lastUsed: nil),
        ]
        #expect(Router.rank(candidates, now: now) == ["never-a", "never-b", "older", "recent", "half", "full"])
    }
}

/// Makes `home`'s stand-in codex report the recorded limits reading with its one window at `used` percent, ending
/// in a day, and the limit reached when `reached`.
func reportLimits(_ home: URL, used: Double, reached: Bool = false) throws {
    let recorded = try Data(contentsOf: fixtures.appendingPathComponent("codex-rate-limits.json"))
    var reading = try #require(try JSONSerialization.jsonObject(with: recorded) as? [String: Any])
    var limits = try #require(reading["rateLimits"] as? [String: Any])
    limits["primary"] = ["usedPercent": used, "windowDurationMins": 10080, "resetsAt": Date().timeIntervalSince1970 + 86400]
    limits["rateLimitReachedType"] = reached ? "rate_limit_reached" : NSNull()
    reading["rateLimits"] = limits
    try JSONSerialization.data(withJSONObject: reading).write(to: home.appendingPathComponent("rate-limits.json"))
}

// Routing through the daemon, with the stand-ins. Intent: a session opens on the account
// with the most room, unknown counted as room, then the least recently used; a pinned account wins while it is
// healthy; on a typed no-headroom the session moves to another account of the same provider at the turn's end.
@Suite(.serialized, .timeLimit(.minutes(1))) struct RoutingTests {
    func codexFolder(_ h: Harness, _ name: String) -> URL { h.home.appendingPathComponent("accounts/codex/\(name)") }

    /// Opens a session pinned to `account`, which reads the account's limits, and closes it.
    func readLimits(_ h: Harness, _ account: String) async throws {
        let id = try await h.client.open(model: nil, account: account)
        try await h.client.close(id)
    }

    func open(_ h: Harness, provider: String = "codex", account: String? = nil) async throws -> String? {
        try await h.client.openSession(model: provider == "claude" ? "claude-haiku-5-5" : nil, account: account,
                                       provider: provider).account
    }

    @Test func aSessionOpensOnTheAccountWithTheMostRoom() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        try reportLimits(h.codexHome, used: 80)
        try reportLimits(codexFolder(h, "work"), used: 50)
        try await readLimits(h, "codex")
        try await readLimits(h, "work")
        #expect(try await open(h) == "work")
        try reportLimits(codexFolder(h, "work"), used: 90)
        try await readLimits(h, "work")
        #expect(try await open(h) == "codex")
    }

    @Test func anAccountWithNoReadingCountsAsHavingRoom() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        try reportLimits(h.codexHome, used: 10)
        try await readLimits(h, "codex")
        #expect(try await open(h) == "work")
    }

    @Test func withTheSameRoomTheAccountUsedLongestAgoWins() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        // Neither has a reading yet, and neither was used: the first by name.
        let first = try await h.client.openSession(model: nil, provider: "codex")
        #expect(first.account == "codex")
        _ = await drain(h.client.send(first.id, "one"))
        let second = try await h.client.openSession(model: nil, provider: "codex")
        #expect(second.account == "work")
        _ = await drain(h.client.send(second.id, "two"))
        #expect(try await open(h) == "codex")
    }

    @Test func aHealthyPinnedAccountWinsOverMoreRoom() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        try reportLimits(h.codexHome, used: 90)
        try await readLimits(h, "codex")
        #expect(try await open(h, account: "codex") == "codex")
    }

    @Test func aPinnedAccountThatIsSignedOutGivesWay() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        try FileManager.default.removeItem(at: codexFolder(h, "work").appendingPathComponent("auth.json"))
        #expect(try await open(h, account: "work") == "codex")
    }

    @Test func aPinnedAccountAtItsLimitGivesWay() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        try reportLimits(h.codexHome, used: 100, reached: true)
        try await readLimits(h, "codex")
        #expect(try await open(h, account: "codex") == "work")
    }

    @Test func aCodexSessionAtItsLimitMovesToAnotherCodexAccountWithItsConversation() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        let (id, account) = try await h.client.openSession(model: nil, provider: "codex")
        #expect(account == "codex")
        let hello = await drain(h.client.send(id, "hello"))
        let limited = await drain(h.client.send(id, "LIMIT"))
        let cut = try #require(limited.events.first { $0.event == .cutOff })
        #expect(cut.reason == "limit")
        #expect(cut.movedTo == "work")
        #expect(cut.sessionId == id)
        #expect(limited.events.last?.event == .done)
        let folder = codexFolder(h, "work").path
        // The new account's thread starts with the conversation so far, as Responses API messages.
        let injected = try #require(h.codexLogged("request", method: "thread/inject_items").last)
        #expect(injected["codex_home"] as? String == folder)
        let items = try #require((injected["params"] as? [String: Any])?["items"] as? [[String: Any]])
        func said(_ item: [String: Any]) -> [String] {
            let content = (item["content"] as? [[String: Any]])?.first
            return [item["role"] as? String ?? "", content?["type"] as? String ?? "", content?["text"] as? String ?? ""]
        }
        #expect(items.map(said) == [["user", "input_text", "hello"], ["assistant", "output_text", text(hello.events)],
                                    ["user", "input_text", "LIMIT"], ["assistant", "output_text", text(limited.events)]])
        // The old account's app-server has ended; the next turn runs on the new account's.
        #expect(await h.waitForCodex("ended"))
        #expect(h.codexLogged("ended").contains { $0["codex_home"] is NSNull })
        let next = await drain(h.client.send(id, "next"))
        #expect(text(next.events) == "Reply to: next.")
        #expect(h.codexLogged("request", method: "turn/start").last?["codex_home"] as? String == folder)
    }

    @Test func aClaudeSessionAtItsLimitMovesToAnotherClaudeAccountWithItsConversation() async throws {
        let h = try Harness()
        var it = h.client.call(Request(id: h.client.nextID(), call: .connect, account: "work", provider: "claude")).makeAsyncIterator()
        while let e = try await it.next() {
            if e.event == .pasteCode {
                _ = try await h.client.collect(Request(id: h.client.nextID(), call: .connect, account: "work",
                                                       provider: "claude", code: "good"))
            }
        }
        let (id, account) = try await h.client.openSession(model: "claude-haiku-5-5")
        #expect(account == "default")
        let hello = await drain(h.client.send(id, "hello"))
        let limited = await drain(h.client.send(id, "LIMIT"))
        let cut = try #require(limited.events.first { $0.event == .cutOff })
        #expect(cut.reason == "limit")
        #expect(cut.movedTo == "work")
        _ = await drain(h.client.send(id, "next"))
        let folder = h.home.appendingPathComponent("accounts/claude/work").path
        let input = try #require(h.logged("input").last)
        #expect(input["config_dir"] as? String == folder)
        // The new account's first message carries the conversation so far, then the new words.
        #expect(input["content"] as? String == "This conversation continues from another session. It went so far:\n\n"
                + "User: hello\n\nAssistant: \(text(hello.events))\n\nUser: LIMIT\n\nAssistant: \(text(limited.events))"
                + "\n\n(End of the earlier conversation.)\n\nnext")
    }

    // Intent: the account a session picks is checked as it is now. One whose fresh limits
    // say it ran out, or one busy with a sign-in, gives way to the next in order.
    @Test func anAccountFoundFullOrBusyGivesWayToTheNext() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        _ = await connectCodex(h, "play")
        try reportLimits(h.codexHome, used: 10)
        try reportLimits(codexFolder(h, "work"), used: 20)
        try reportLimits(codexFolder(h, "play"), used: 30)
        for name in ["codex", "work", "play"] { try await readLimits(h, name) }
        // codex runs out after its last reading.
        try reportLimits(h.codexHome, used: 100, reached: true)
        #expect(try await open(h) == "work")
        // work is being signed in again, which holds it.
        let other = try AgentLinkClient(socket: URL(fileURLWithPath: h.server.path))
        var it = other.call(Request(id: other.nextID(), call: .connect, account: "work", provider: "codex")).makeAsyncIterator()
        while let e = try await it.next(), e.event != .openURL {}
        #expect(try await open(h) == "play")
        other.close()
    }

    // Intent: a pinned account wins only while it is healthy; one marked to sign in again gives
    // way to another of its provider.
    @Test func aPinnedAccountMarkedToSignInAgainGivesWay() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        let id = try await h.client.open(model: nil, account: "codex")
        _ = await drain(h.client.send(id, "UNAUTH"))
        #expect(try await open(h, account: "codex") == "work")
    }

    // Intent: only the typed limit moves a session; any other failure leaves it where it is,
    // even with another account ready.
    @Test func aFailureOtherThanTheLimitDoesNotMoveTheSession() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        let (id, account) = try await h.client.openSession(model: nil, account: "codex")
        #expect(account == "codex")
        let failed = await drain(h.client.send(id, "OVERLOAD"))
        #expect(failed.error?.code == "failed")
        #expect(!failed.events.contains { $0.event == .cutOff })
        // The session is free once the error arrives, and still on codex.
        let next = await drain(h.client.send(id, "next"))
        #expect(next.error == nil)
        #expect(text(next.events) == "Reply to: next.")
        #expect(h.codexLogged("request", method: "turn/start").last?["codex_home"] is NSNull)
    }

    // Intent: a turn is the session's until its done, a move included. A second send while
    // the session moves is refused, and the next turn after done runs on the new account with the whole conversation.
    @Test func aSendWhileTheSessionMovesIsRefusedAndTheMoveKeepsTheConversation() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        let (id, _) = try await h.client.openSession(model: nil, account: "codex")
        // work answers its handshake slowly, so the move takes a while.
        try "yes".write(to: codexFolder(h, "work").appendingPathComponent("slow-initialize"), atomically: true, encoding: .utf8)
        async let limited = drain(h.client.send(id, "LIMIT"))
        // The move has begun: work's Codex is answering its handshake.
        #expect(await h.waitForCodex("initialize-delayed"))
        let overlapping = await drain(h.client.send(id, "overlap"))
        #expect(overlapping.error == AgentLinkError(code: "busy", message: "A turn is already running in this session."))
        let moved = await limited
        #expect(moved.events.suffix(2).map(\.event) == [.cutOff, .done])
        #expect(moved.events.first { $0.event == .cutOff }?.movedTo == "work")
        _ = await drain(h.client.send(id, "next"))
        #expect(h.codexLogged("request", method: "turn/start").last?["codex_home"] as? String == codexFolder(h, "work").path)
        let texts = h.codexLogged("request", method: "turn/start").compactMap {
            ((($0["params"] as? [String: Any])?["input"] as? [[String: Any]])?.first?["text"]) as? String
        }
        #expect(!texts.contains("overlap"))
    }

    @Test func aSessionPinnedToAnAccountOfAnotherProviderIsRefused() async throws {
        let h = try Harness()
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .open, account: "codex", provider: "claude",
                                                  model: "claude-haiku-5-5")))
        #expect(r.error?.code == "bad_request")
    }
}
