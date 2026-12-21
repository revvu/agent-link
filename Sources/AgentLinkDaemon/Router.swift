import AgentLink
import Foundation

/// How the daemon orders one provider's accounts for a session: the most room first, counting what is not known as
/// room, then the one used longest ago. Room is read from the limits each account last reported; a pinned account
/// and each account's sign-in are judged by the daemon, which asks this order only which to try first.
public enum Router {
    public struct Candidate: Equatable, Sendable {
        public var name: String
        public var usage: Usage?
        /// When a turn last started on it; nil when never since the daemon started.
        public var lastUsed: Date?

        public init(name: String, usage: Usage?, lastUsed: Date?) {
            self.name = name; self.usage = usage; self.lastUsed = lastUsed
        }
    }

    /// Percent left in the fuller of the two windows, 0 to 100. A window not reported, or whose reset time has
    /// passed, counts as empty. A refusal (a reading the provider marked rejected) can end only with a window that
    /// resets after it; one that reset before it is stale and says nothing. The refusal holds while the window that
    /// ran out (one at 100%) among those has not reset, and once it has, the room is what the other windows leave.
    /// One that no full window explains holds until every such window resets, and with none it holds until a
    /// reading says otherwise.
    public static func room(_ usage: Usage?, now: Date = Date()) -> Double {
        guard let usage else { return 100 }
        let reported = [usage.fiveHour, usage.sevenDay].compactMap { $0 }
        func unexpired(_ w: Window) -> Bool { w.resetsAt.map { $0 > now.timeIntervalSince1970 } ?? true }
        let windows = reported.filter(unexpired)
        if usage.status == "rejected" {
            let after = reported.filter { w in usage.rejectedAt.map { at in w.resetsAt.map { $0 > at } ?? true } ?? true }
            let full = after.filter { $0.usedPercent >= 100 }
            if after.isEmpty || (full.isEmpty ? after : full).contains(where: unexpired) { return 0 }
        }
        let used = windows.map(\.usedPercent).max() ?? 0
        return max(0, min(100, 100 - used))
    }

    /// The candidates' names, best first: more room, then least recently used (never used first), then name, so
    /// the order is the same every time for the same readings.
    public static func rank(_ candidates: [Candidate], now: Date = Date()) -> [String] {
        candidates.sorted { a, b in
            let (ra, rb) = (room(a.usage, now: now), room(b.usage, now: now))
            if ra != rb { return ra > rb }
            let (ua, ub) = (a.lastUsed?.timeIntervalSince1970 ?? -.infinity, b.lastUsed?.timeIntervalSince1970 ?? -.infinity)
            if ua != ub { return ua < ub }
            return a.name < b.name
        }.map(\.name)
    }
}
