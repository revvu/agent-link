import Foundation

/// Whether agent-link may choose among, and move a session between, a provider's accounts: one setting for this Mac,
/// kept in settings.json under the agent-link home. Only the agent-link command writes it. It is its own target,
/// apart from the AgentLink client apps link, so no app gets a way to change it with the library.
package struct Switching: Sendable {
    package enum State: Equatable, Sendable {
        case on, off
        /// The file is there but does not say; it counts as off.
        case unreadable(String)
    }

    private struct Settings: Codable { var switching: Bool }

    package let file: URL
    private let home: URL

    package init(home: URL) {
        self.home = home
        file = home.appendingPathComponent("settings.json")
    }

    /// Read from the file each time, so a change holds from the next session or limit with no restart.
    package var state: State {
        do {
            guard try Folders.exists(file) else { return .off }
            return try JSONDecoder().decode(Settings.self, from: Data(contentsOf: file)).switching ? .on : .off
        } catch {
            return .unreadable("\(error)")
        }
    }

    package var isOn: Bool { state == .on }

    package func set(_ on: Bool) throws {
        try Folders.makePrivate(home)
        try Folders.replace(file, with: JSONEncoder().encode(Settings(switching: on)))
    }
}
