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
    /// passed, counts as empty. A reading the provider marked rejected has no room until a window it reported
    /// resets; with no reset time known it stays at no room.
    public static func room(_ usage: Usage?, now: Date = Date()) -> Double {
        guard let usage else { return 100 }
        let windows = [usage.fiveHour, usage.sevenDay].compactMap { $0 }.filter { w in
            w.resetsAt.map { $0 > now.timeIntervalSince1970 } ?? true
        }
        if usage.status == "rejected" {
            let reported = [usage.fiveHour, usage.sevenDay].compactMap { $0 }
            // Every reported window has reset since: the refusal is over.
            if !reported.isEmpty, windows.isEmpty { return 100 }
            return 0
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
