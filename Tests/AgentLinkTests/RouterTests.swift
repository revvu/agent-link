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

    // Intent: a refusal ends only with a window that resets after it. A reset that came
    // before the refusal, as a stale reading's can, leaves it in force; one after it ends it.
    @Test func aRefusalEndsOnlyWithAWindowThatResetsAfterIt() {
        let refusedAt = now.timeIntervalSince1970 - 60
        let stale = Usage(account: "work", provider: "codex", status: "rejected",
                          sevenDay: Window(usedPercent: 100, resetsAt: past), rejectedAt: refusedAt)
        #expect(Router.room(stale, now: now) == 0)
        #expect(Router.room(stale, now: now.addingTimeInterval(86400)) == 0)
        let later = Usage(account: "work", provider: "codex", status: "rejected",
                          sevenDay: Window(usedPercent: 100, resetsAt: ahead), rejectedAt: refusedAt)
        #expect(Router.room(later, now: now) == 0)
        #expect(Router.room(later, now: Date(timeIntervalSince1970: ahead + 1)) == 100)
    }

    // A reading that says no status keeps the refusal and when it was said; one that says another status ends both.
    @Test func whenARefusalWasSaidOutlastsReadingsThatSayNoStatus() {
        let store = UsageStore(home: FileManager.default.temporaryDirectory.appendingPathComponent("al-" + UUID().uuidString.prefix(8)))
        let refused = now.addingTimeInterval(-60)
        store.record(account: "work", provider: "codex", status: "rejected", fiveHour: nil, sevenDay: nil, at: refused)
        let sparse = store.record(account: "work", provider: "codex", status: nil, fiveHour: nil,
                                  sevenDay: Window(usedPercent: 100, resetsAt: past), at: now)
        #expect(sparse.status == "rejected")
        #expect(sparse.rejectedAt == refused.timeIntervalSince1970)
        #expect(Router.room(sparse, now: now) == 0)
        let allowed = store.record(account: "work", provider: "codex", status: "allowed", fiveHour: nil, sevenDay: nil, at: now)
        #expect(allowed.rejectedAt == nil)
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
        // The old account's app-server, the one that ran the turns, has ended; the next turn runs on the
        // app-server the conversation was given to.
        let old = try #require(h.codexLogged("request", method: "turn/start").first?["pid"] as? Int)
        var ended = false
        for _ in 0..<500 where !ended {
            ended = h.codexLogged("ended").contains { $0["pid"] as? Int == old }
            if !ended { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(ended)
        let next = await drain(h.client.send(id, "next"))
        #expect(text(next.events) == "Reply to: next.")
        #expect(h.codexLogged("request", method: "turn/start").last?["pid"] as? Int == injected["pid"] as? Int)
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
        // work was given the turn that ran, and nothing of the refused one.
        let injected = try #require(h.codexLogged("request", method: "thread/inject_items").last)
        #expect(injected["codex_home"] as? String == codexFolder(h, "work").path)
        let items = try #require((injected["params"] as? [String: Any])?["items"] as? [[String: Any]])
        #expect(items.map { ($0["content"] as? [[String: Any]])?.first?["text"] as? String } == ["LIMIT", text(moved.events)])
    }

    // Intent: a session closed while it moves ends there. The account it was moving to gets
    // no thread and none of the conversation, and is free for the next session.
    @Test func aSessionClosedWhileItMovesGivesTheOtherAccountNothing() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        let (id, _) = try await h.client.openSession(model: nil, account: "codex")
        try "yes".write(to: codexFolder(h, "work").appendingPathComponent("slow-initialize"), atomically: true, encoding: .utf8)
        let limited = Task { await drain(h.client.send(id, "LIMIT")) }
        #expect(await h.waitForCodex("initialize-delayed"))
        try await h.client.close(id)
        // A session pinned to work waits for work's gate, which the move holds until it is over.
        #expect(try await open(h, account: "work") == "work")
        _ = await limited.value
        let atWork = { (method: String) in
            h.codexLogged("request", method: method).filter { $0["codex_home"] as? String == codexFolder(h, "work").path }
        }
        #expect(atWork("thread/inject_items").isEmpty)
        #expect(atWork("thread/start").count == 1)
    }

    /// Holds `name`'s gate, runs `start` (a call that waits for that gate), and once it waits, runs `meanwhile`
    /// before letting it go on.
    func whileWaitingForTheGate(_ h: Harness, _ name: String, start: @escaping @Sendable () async -> (events: [Event], error: AgentLinkError?),
                                meanwhile: () throws -> Void) async throws -> (events: [Event], error: AgentLinkError?) {
        #expect(await h.daemon.gates.acquire(name))
        let call = Task { await start() }
        for _ in 0..<500 where await h.daemon.gates.waiters(name) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await h.daemon.gates.waiters(name) == 1)
        try meanwhile()
        await h.daemon.gates.release(name)
        return await call.value
    }

    func connectClaude(_ h: Harness, _ name: String) async throws {
        var it = h.client.call(Request(id: h.client.nextID(), call: .connect, account: name, provider: "claude")).makeAsyncIterator()
        while let e = try await it.next() {
            if e.event == .pasteCode {
                _ = try await h.client.collect(Request(id: h.client.nextID(), call: .connect, account: name,
                                                       provider: "claude", code: "good"))
            }
        }
    }

    // Intent: an account is judged as it is once the session holds its gate. One that ran
    // out while the session waited for it gives way to a healthy sibling.
    @Test func anAccountThatRanOutWhileTheSessionWaitedGivesWay() async throws {
        let h = try Harness()
        try await connectClaude(h, "work")
        h.daemon.usage.record(account: "default", status: "allowed", fiveHour: Window(usedPercent: 50, resetsAt: Date().timeIntervalSince1970 + 3600),
                              sevenDay: nil)
        let client = h.client
        let opened = try await whileWaitingForTheGate(h, "work", start: {
            await drain(client.call(Request(id: client.nextID(), call: .open, model: "claude-haiku-5-5")))
        }) {
            h.daemon.usage.record(account: "work", status: "rejected",
                                  fiveHour: Window(usedPercent: 100, resetsAt: Date().timeIntervalSince1970 + 3600), sevenDay: nil)
        }
        #expect(opened.events.first { $0.event == .opened }?.account == "default")
    }

    // Intent: the provider an open resolved is checked against the account as it is under
    // its gate, so an account replaced meanwhile by one of another provider gets no session.
    @Test func anAccountReplacedByAnotherProvidersWhileTheSessionWaitedIsRefused() async throws {
        let h = try Harness()
        try await connectClaude(h, "work")
        try h.keys.add("sk-test", account: "work.key")
        let client = h.client
        let opened = try await whileWaitingForTheGate(h, "work", start: {
            await drain(client.call(Request(id: client.nextID(), call: .open, account: "work", model: "claude-haiku-5-5")))
        }) {
            try #"[{"name": "work", "provider": "api", "baseURL": "https://api.example.com/v1", "keyItem": "work.key"}]"#
                .write(to: h.home.appendingPathComponent("accounts.json"), atomically: true, encoding: .utf8)
        }
        #expect(opened.error == AgentLinkError(code: "bad_request", message: "work is a api account, not claude."))
    }

    // Intent: the tie goes to the account least recently used, from when its turn started,
    // even before the turn says anything.
    @Test func aTurnCountsAsUseFromItsStartNotItsFirstWords() async throws {
        let h = try Harness()
        _ = await connectCodex(h, "work")
        let (id, account) = try await h.client.openSession(model: nil, provider: "codex")
        #expect(account == "codex")
        async let quiet = drain(h.client.send(id, "SLOW QUIET"))
        #expect(await h.waitForCodex("request", method: "turn/start"))
        // A steer is answered once Codex has the turn, so the turn has started; it still says nothing.
        try await h.client.steer(id, "more")
        #expect(try await open(h) == "work")
        try await h.client.stop(id)
        _ = await quiet
    }

    @Test func aSessionPinnedToAnAccountOfAnotherProviderIsRefused() async throws {
        let h = try Harness()
        let r = await drain(h.client.call(Request(id: h.client.nextID(), call: .open, account: "codex", provider: "claude",
                                                  model: "claude-haiku-5-5")))
        #expect(r.error?.code == "bad_request")
    }
}

/// Opens once; every wait before and after goes on.
final class Latch: @unchecked Sendable {
    private let state = Guarded<(open: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))
    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            if state.with({ s -> Bool in
                if !s.open { s.waiting.append(c) }
                return s.open
            }) { c.resume() }
        }
    }
    func open() {
        let waiting = state.with { s -> [CheckedContinuation<Void, Never>] in
            s.open = true
            defer { s.waiting = [] }
            return s.waiting
        }
        for w in waiting { w.resume() }
    }
}

/// An account's session whose turns and steers do what the test says, when it says.
final class ScriptedSession: AgentSession, @unchecked Sendable {
    let id = "inner"
    let account = "first"
    let onSend: @Sendable (String, String, @escaping Emit, @escaping @Sendable () -> Void) async -> Void
    let onSteer: @Sendable (String) async -> Bool
    init(send: @escaping @Sendable (String, String, @escaping Emit, @escaping @Sendable () -> Void) async -> Void,
         steer: @escaping @Sendable (String) async -> Bool = { _ in false }) {
        onSend = send
        onSteer = steer
    }
    func send(_ text: String, requestID: String, emit: @escaping Emit, accepted: @escaping @Sendable () -> Void) async {
        await onSend(text, requestID, emit, accepted)
    }
    func steer(_ text: String) async -> Bool { await onSteer(text) }
    func stop() -> Bool { false }
    func beginClose() {}
    func close() {}
}

// A routed session's turn, with an account's session the test drives. Intent: the turn is
// the session's until its done or error, and the conversation it carries to another account holds only words the
// account's session took.
@Suite(.timeLimit(.minutes(1))) struct RoutedSessionTests {
    /// A turn that ends on the limit once `end` opens, with a steer answered `answer` once `answered` opens. The
    /// conversation the session moved with, or nil when it did not move.
    func limitedTurnWithASteer(answer: Bool) async -> (steered: Bool, moved: [HistoryEntry]?) {
        let end = Latch(), steering = Latch(), answered = Latch(), took = Latch()
        let inner = ScriptedSession(send: { _, requestID, emit, accepted in
            accepted()
            took.open()
            emit(Event(id: requestID, event: .text, sessionId: "inner", text: "reply"))
            await end.wait()
            emit(Event(id: requestID, event: .cutOff, sessionId: "inner", reason: "limit"))
            emit(Event(id: requestID, event: .done, sessionId: "inner"))
        }, steer: { _ in
            steering.open()
            await answered.wait()
            return answer
        })
        let moved = Guarded<[HistoryEntry]?>(nil)
        let routed = RoutedSession(id: "s", provider: "codex", inner: inner, move: { _, history, _ in
            moved.with { $0 = history }
            return nil
        }, touched: { _ in })
        let turn = Task { await routed.send("first", requestID: "r", emit: { _ in }) }
        await took.wait()
        let steer = Task { await routed.steer("extra") }
        await steering.wait()
        // The account's session ends the turn before it answers the steer.
        end.open()
        try? await Task.sleep(for: .milliseconds(100))
        answered.open()
        let steered = await steer.value
        await turn.value
        return (steered, moved.with { $0 })
    }

    @Test func aSteerRefusedAfterTheTurnEndedIsNotCarried() async {
        let (steered, moved) = await limitedTurnWithASteer(answer: false)
        #expect(!steered)
        #expect(moved == [HistoryEntry(role: .user, text: "first"), HistoryEntry(role: .assistant, text: "reply")])
    }

    @Test func aSteerTakenAfterTheTurnEndedIsCarriedWithIt() async {
        let (steered, moved) = await limitedTurnWithASteer(answer: true)
        #expect(steered)
        #expect(moved == [HistoryEntry(role: .user, text: "first\nextra"), HistoryEntry(role: .assistant, text: "reply")])
    }

    // The error reaches the client only once the session is free: a send made as it arrives is taken, not busy.
    @Test func aTurnsErrorArrivesOnlyOnceTheSessionIsFree() async {
        let returning = Latch(), errored = Latch()
        let sends = Guarded(0)
        let inner = ScriptedSession(send: { _, requestID, emit, accepted in
            accepted()
            guard sends.with({ n -> Int in n += 1; return n }) == 1 else {
                return emit(Event(id: requestID, event: .done, sessionId: "inner"))
            }
            emit(.error(requestID, .failed, "It failed."))
            errored.open()
            await returning.wait()
        })
        let routed = RoutedSession(id: "s", provider: "codex", inner: inner, move: { _, _, _ in nil }, touched: { _ in })
        let next = Guarded<Task<[Event], Never>?>(nil)
        let turn = Task {
            await routed.send("first", requestID: "r1", emit: { event in
                guard event.event == .error else { return }
                next.with { $0 = Task {
                    let got = Guarded<[Event]>([])
                    await routed.send("second", requestID: "r2", emit: { e in got.with { $0.append(e) } })
                    return got.with { $0 }
                } }
            })
        }
        await errored.wait()
        try? await Task.sleep(for: .milliseconds(100))
        returning.open()
        await turn.value
        let second = await next.with { $0 }?.value
        #expect(second?.map(\.event) == [.done])
    }
}
