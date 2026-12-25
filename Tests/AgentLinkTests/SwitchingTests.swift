import AgentLink
@testable import AgentLinkDaemon
import Foundation
import Testing

// Whether agent-link may switch between accounts at all. Intent: its owner turns it on for the Mac, and it is off at
// first; off, a session runs on the account it names, else on the provider's own sign-in, and a limit ends the turn
// with no move; agentlinkd reads the setting at each open and each limit, and no protocol call changes it.
@Suite(.serialized, .timeLimit(.minutes(1))) struct SwitchingTests {
    func open(_ h: Harness, provider: String, account: String? = nil) async throws -> (id: String, account: String?) {
        try await h.client.openSession(model: provider == "claude" ? "claude-haiku-5-5" : nil, account: account, provider: provider)
    }

    /// Nearly fills the provider's own sign-in; the extra account, with no reading, has all its room.
    func nearlyFill(_ h: Harness, _ account: String, _ provider: String) {
        h.daemon.usage.record(account: account, provider: provider, status: "allowed", fiveHour: nil,
                              sevenDay: Window(usedPercent: 95, resetsAt: Date().timeIntervalSince1970 + 86400))
    }

    @Test func offAtFirstAnUnnamedSessionRunsOnTheProvidersOwnSignInWhateverItsRoom() async throws {
        let h = try Harness()
        try await connectClaude(h, "work")
        _ = await connectCodex(h, "team")
        nearlyFill(h, "default", "claude")
        nearlyFill(h, "codex", "codex")
        #expect(try await open(h, provider: "claude").account == "default")
        #expect(try await open(h, provider: "codex").account == "codex")
        #expect(try await open(h, provider: "claude", account: "work").account == "work")
        #expect(try await open(h, provider: "codex", account: "team").account == "team")
    }

    @Test(arguments: ["claude", "codex"]) func offALimitEndsTheTurnAndTheSessionStays(provider: String) async throws {
        let h = try Harness()
        try await connectClaude(h, "work")
        _ = await connectCodex(h, "team")
        let session = try await open(h, provider: provider)
        let limited = await drain(h.client.send(session.id, "LIMIT"))
        #expect(limited.error == nil)
        #expect(limited.events.suffix(2).map(\.event) == [.cutOff, .done])
        let cut = try #require(limited.events.first { $0.event == .cutOff })
        #expect(cut.reason == "limit")
        #expect(cut.movedTo == nil)
        _ = await drain(h.client.send(session.id, "next"))
        // The next turn ran on the provider's own sign-in, and no other account was started.
        #expect(h.logged("launch").allSatisfy { $0["config_dir"] is NSNull })
        #expect(h.logged("input").count == (provider == "claude" ? 2 : 0))
        let turns = h.codexLogged("request", method: "turn/start")
        #expect(turns.count == (provider == "codex" ? 2 : 0))
        #expect(turns.allSatisfy { $0["codex_home"] is NSNull })
    }

    @Test func offANamedAccountAtItsLimitDoesNotGiveWay() async throws {
        let h = try Harness()
        try await connectClaude(h, "work")
        h.daemon.usage.record(account: "work", status: "rejected",
                              fiveHour: Window(usedPercent: 100, resetsAt: Date().timeIntervalSince1970 + 3600), sevenDay: nil)
        #expect(try await open(h, provider: "claude", account: "work").account == "work")
    }

    @Test func theSettingHoldsFromTheNextOpenAndTheNextLimitWithNoRestart() async throws {
        let h = try Harness()
        try await connectClaude(h, "work")
        let openedOff = try await open(h, provider: "claude")
        #expect(openedOff.account == "default")
        try h.setSwitching(true)
        let moved = await drain(h.client.send(openedOff.id, "LIMIT"))
        #expect(moved.events.first { $0.event == .cutOff }?.movedTo == "work")
        // default is at its limit now, so a new session opens on work.
        let openedOn = try await open(h, provider: "claude")
        #expect(openedOn.account == "work")
        try h.daemon.usage.forget("default")
        try h.setSwitching(false)
        let stayed = await drain(h.client.send(openedOn.id, "LIMIT"))
        #expect(stayed.events.first { $0.event == .cutOff }?.reason == "limit")
        #expect(stayed.events.first { $0.event == .cutOff }?.movedTo == nil)
        #expect(try await open(h, provider: "claude").account == "default")
    }

    // A setting that cannot be read is not its owner's yes.
    @Test(arguments: ["", "{}", #"{"switching": "yes"}"#]) func aSettingThatDoesNotSayOnIsOff(contents: String) async throws {
        let h = try Harness(switching: true)
        #expect(try await h.client.switching() == true)
        try contents.write(to: h.home.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        #expect(try await h.client.switching() == false)
    }

    @Test func noCallChangesTheSetting() async throws {
        let h = try Harness()
        #expect(try await h.client.switching() == false)
        let fd = try AgentLinkClient.connect(h.server.path)
        defer { Darwin.close(fd) }
        var reader = LineReader(fd: fd)
        for call in Call.allCases.map(\.rawValue) + ["switching", "set", "settings"] {
            let line = Data(#"{"id":"\#(call)","call":"\#(call)","switching":true,"account":"work","provider":"claude","text":"hi"}"#.utf8) + [0x0A]
            #expect(line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) } == line.count)
            while let got = reader.next(), try !Wire.decode(Event.self, got).ends {}
        }
        #expect(try await h.client.switching() == false)
        #expect(!FileManager.default.fileExists(atPath: h.home.appendingPathComponent("settings.json").path))
    }
}
