import AgentLink
import Foundation
import Security

/// One account the daemon knows. Claude's account named default is always there and is Claude Code's own sign-in.
public struct Account: Codable, Equatable, Sendable {
    public var name: String
    /// "claude" or "api".
    public var provider: String
    /// api: the OpenAI-style server's base URL.
    public var baseURL: String?

    public init(name: String, provider: String, baseURL: String? = nil) {
        self.name = name; self.provider = provider; self.baseURL = baseURL
    }

    public static let defaultName = "default"
    public var isDefault: Bool { provider == Provider.claude && name == Self.defaultName }
}

public enum Provider {
    public static let claude = "claude"
    public static let api = "api"
}

/// The accounts file and the account folders under the agent-link home. Holds names, providers and base URLs only:
/// a Claude account's sign-in lives in its own folder, kept by Claude Code; an API key lives in the login Keychain.
public final class AccountStore: @unchecked Sendable {
    public let home: URL
    private let lock = NSLock()

    public init(home: URL) { self.home = home }

    var file: URL { home.appendingPathComponent("accounts.json") }

    /// An extra Claude account's folder, its CLAUDE_CONFIG_DIR.
    public func claudeFolder(_ name: String) -> URL {
        home.appendingPathComponent("accounts/claude").appendingPathComponent(name)
    }

    /// The folder a Claude account runs with: nil for default, so Claude Code uses its own sign-in.
    public func configDir(for account: Account) -> URL? {
        account.isDefault ? nil : claudeFolder(account.name)
    }

    /// A name is a folder name, so it is kept to lowercase letters, digits and hyphens.
    public static func validName(_ name: String) -> Bool {
        name.range(of: "^[a-z0-9][a-z0-9-]{0,31}$", options: .regularExpression) != nil
    }

    /// Every account: Claude's default first, then the file's, in the order they were added.
    public func list() -> [Account] {
        lock.withLock { [Account(name: Account.defaultName, provider: Provider.claude)] + saved() }
    }

    public func find(_ name: String) -> Account? { list().first { $0.name == name } }

    public func add(_ account: Account) throws {
        try lock.withLock {
            var all = saved().filter { $0.name != account.name }
            all.append(account)
            try write(all)
        }
    }

    public func remove(_ name: String) throws {
        try lock.withLock { try write(saved().filter { $0.name != name }) }
    }

    private func saved() -> [Account] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([Account].self, from: data)) ?? []
    }

    private func write(_ all: [Account]) throws {
        try Folders.makePrivate(home)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(all).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

enum Folders {
    /// Makes `url` and any missing parents, and sets `url` itself to 0700.
    static func makePrivate(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
}

/// The latest limits each Claude account reported, kept in usage.json so a restarted daemon still knows them.
public final class UsageStore: @unchecked Sendable {
    let file: URL
    private let lock = NSLock()
    private var byAccount: [String: Usage]

    public init(home: URL) {
        file = home.appendingPathComponent("usage.json")
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Usage].self, from: $0) } ?? []
        byAccount = Dictionary(saved.map { ($0.account, $0) }, uniquingKeysWith: { $1 })
    }

    /// Records one rate_limit_event. A window the event left out keeps its last reading.
    @discardableResult
    public func record(account: String, status: String?, fiveHour: Window?, sevenDay: Window?,
                       at: Date = Date()) -> Usage {
        lock.withLock {
            var u = byAccount[account] ?? Usage(account: account, provider: Provider.claude)
            u.status = status ?? u.status
            u.fiveHour = fiveHour ?? u.fiveHour
            u.sevenDay = sevenDay ?? u.sevenDay
            u.readAt = at.timeIntervalSince1970
            byAccount[account] = u
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(Array(byAccount.values).sorted { $0.account < $1.account }) {
                try? data.write(to: file, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
            return u
        }
    }

    /// Each named Claude account's latest reading; windows nil when none has been seen.
    public func usage(for accounts: [String]) -> [Usage] {
        lock.withLock { accounts.map { byAccount[$0] ?? Usage(account: $0, provider: Provider.claude) } }
    }

    public func forget(_ account: String) {
        lock.withLock { _ = byAccount.removeValue(forKey: account) }
    }
}

/// Where API keys are kept. The daemon reads a key only to send it to its own account's server.
public protocol KeyStoring: Sendable {
    func read(_ account: String) -> String?
    func save(_ value: String, account: String) -> Bool
    func delete(_ account: String)
}

/// API keys in the login Keychain under service "agent-link", one item per account; never written to a file.
public struct KeychainKeys: KeyStoring {
    public static let service = "agent-link"
    public init() {}

    private func base(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: account]
    }

    public func read(_ account: String) -> String? {
        var query = base(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func save(_ value: String, account: String) -> Bool {
        SecItemDelete(base(account) as CFDictionary)
        var add = base(account)
        add[kSecValueData as String] = Data(value.utf8)
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    public func delete(_ account: String) {
        SecItemDelete(base(account) as CFDictionary)
    }
}
