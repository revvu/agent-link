import AgentLink
import Foundation
import Security

/// One account the daemon knows. Two are built in: default, Claude Code's own sign-in, and codex, Codex's own
/// sign-in in ~/.codex, unless an account saved before Codex accounts existed already has that name.
public struct Account: Codable, Equatable, Sendable {
    public var name: String
    /// "claude", "codex" or "api".
    public var provider: String
    /// api: the OpenAI-style server's base URL.
    public var baseURL: String?
    /// api: the login Keychain item (its account attribute, under service agent-link) holding this account's key.
    /// Each connect makes a new item with a fresh name and saves it here beside baseURL, so the address and the
    /// key are bound in one record: an open never pairs one with the other's predecessor, and two agent-link
    /// homes never share an item.
    public var keyItem: String?

    public init(name: String, provider: String, baseURL: String? = nil, keyItem: String? = nil) {
        self.name = name; self.provider = provider; self.baseURL = baseURL; self.keyItem = keyItem
    }

    /// A fresh Keychain item name for a key of account `name`.
    public static func newKeyItem(for name: String) -> String {
        name + "." + UUID().uuidString.prefix(8).lowercased()
    }

    public static let defaultName = "default"
    /// Codex's own sign-in, the account Codex uses in a terminal.
    public static let codexName = "codex"
    public var isDefault: Bool { provider == Provider.claude && name == Self.defaultName }
    /// One of the two sign-ins agent-link finds and never signs in or out.
    public var isBuiltIn: Bool { isDefault || (provider == Provider.codex && name == Self.codexName) }
    /// Names an added account can never take.
    public static let reservedNames: Set<String> = [defaultName, codexName]
}

public enum Provider {
    public static let claude = "claude"
    public static let codex = "codex"
    public static let api = "api"
    /// The providers whose accounts are agent sign-ins the router can choose among and move a session between.
    public static let routed: Set<String> = [claude, codex]
}

/// The accounts file and the account folders under the agent-link home. Holds names, providers, base URLs and key
/// item names only: a Claude account's sign-in lives in its own folder, kept by Claude Code; an API key lives in
/// the login Keychain, in the item its account names.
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

    /// The folder holding every extra Codex account's folder.
    public var codexRoot: URL { home.appendingPathComponent("accounts/codex") }

    /// An extra Codex account's folder, its CODEX_HOME.
    public func codexFolder(_ name: String) -> URL {
        codexRoot.appendingPathComponent(name)
    }

    /// The CODEX_HOME a Codex account runs with: nil for codex, so Codex uses its own ~/.codex.
    public func codexHome(for account: Account) -> URL? {
        account.isBuiltIn ? nil : codexFolder(account.name)
    }

    /// A name is a folder name, so it is kept to lowercase letters, digits and hyphens.
    public static func validName(_ name: String) -> Bool {
        name.range(of: "^[a-z0-9][a-z0-9-]{0,31}$", options: .regularExpression) != nil
    }

    /// Every account: Claude's default first, then Codex's codex, then the file's, in the order they were added.
    /// An account named codex saved by a version before Codex accounts keeps its name, and Codex's own sign-in is
    /// not listed until it is removed, so the name always means one account. Throws when the file is there but
    /// cannot be read, so a damaged file is never taken for an empty one and overwritten.
    public func list() throws -> [Account] {
        try lock.withLock {
            let saved = try saved()
            let codex = saved.contains { $0.name == Account.codexName }
                ? [] : [Account(name: Account.codexName, provider: Provider.codex)]
            return [Account(name: Account.defaultName, provider: Provider.claude)] + codex + saved
        }
    }

    public func find(_ name: String) throws -> Account? { try list().first { $0.name == name } }

    public func add(_ account: Account) throws {
        try lock.withLock {
            var all = try saved().filter { $0.name != account.name }
            all.append(account)
            try write(all)
        }
    }

    public func remove(_ name: String) throws {
        try lock.withLock { try write(try saved().filter { $0.name != name }) }
    }

    private func saved() throws -> [Account] {
        guard try Folders.exists(file) else { return [] }
        return try JSONDecoder().decode([Account].self, from: Data(contentsOf: file))
    }

    private func write(_ all: [Account]) throws {
        try Folders.makePrivate(home)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try Folders.replace(file, with: try encoder.encode(all))
    }
}

enum Folders {
    /// Whether something is at `url`. Only a lookup that says no such file means absent; any other failure, such
    /// as a folder above it that cannot be read, throws, so it is never taken for nothing there.
    static func exists(_ url: URL) throws -> Bool {
        var st = stat()
        if lstat(url.path, &st) == 0 { return true }
        let code = errno
        if code == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO, userInfo: [NSFilePathErrorKey: url.path])
    }

    /// Makes `url` and any missing parents, and sets `url` itself to 0700.
    static func makePrivate(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// Replaces `file` with `data` in one rename, from a file made 0600 before it holds anything: when this
    /// throws, `file` is as it was.
    static func replace(_ file: URL, with data: Data) throws {
        let temporary = file.deletingLastPathComponent().appendingPathComponent("." + file.lastPathComponent + ".new")
        unlink(temporary.path)
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
        }
        guard rename(temporary.path, file.path) == 0 else {
            let code = errno
            unlink(temporary.path)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}

/// The latest limits each Claude and Codex account reported, kept in usage.json so a restarted daemon still knows them.
public final class UsageStore: @unchecked Sendable {
    let file: URL
    private let lock = NSLock()
    private var byAccount: [String: Usage]

    public init(home: URL) {
        file = home.appendingPathComponent("usage.json")
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Usage].self, from: $0) } ?? []
        byAccount = Dictionary(saved.map { ($0.account, $0) }, uniquingKeysWith: { $1 })
    }

    /// Records one reading: a rate_limit_event, or Codex's rate limits. A window or status the reading left out keeps
    /// its last value; a rejected status keeps when it was said.
    @discardableResult
    public func record(account: String, provider: String = Provider.claude, status: String?, fiveHour: Window?,
                       sevenDay: Window?, at: Date = Date()) -> Usage {
        lock.withLock {
            var u = byAccount[account].flatMap { $0.provider == provider ? $0 : nil } ?? Usage(account: account, provider: provider)
            u.status = status ?? u.status
            if let status { u.rejectedAt = status == "rejected" ? at.timeIntervalSince1970 : nil }
            u.fiveHour = fiveHour ?? u.fiveHour
            u.sevenDay = sevenDay ?? u.sevenDay
            u.readAt = at.timeIntervalSince1970
            byAccount[account] = u
            // A reading that cannot be saved is still served; the next one saves both.
            try? save()
            return u
        }
    }

    /// Each account's latest reading; windows nil when none has been seen. A reading of another provider under
    /// the same name, left from an account removed by hand, is not its.
    public func usage(for accounts: [Account]) -> [Usage] {
        lock.withLock {
            accounts.map { a in
                byAccount[a.name].flatMap { $0.provider == a.provider ? $0 : nil } ?? Usage(account: a.name, provider: a.provider)
            }
        }
    }

    /// Forgets a removed account's readings, in the file too, so a new account of the same name starts unknown.
    /// Throws when the file could not be saved without them.
    public func forget(_ account: String) throws {
        try lock.withLock {
            let removed = byAccount.removeValue(forKey: account)
            do { try save() } catch {
                byAccount[account] = removed
                throw error
            }
        }
    }

    /// Called under the lock.
    private func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try Folders.replace(file, with: try encoder.encode(Array(byAccount.values).sorted { $0.account < $1.account }))
    }
}

/// Where API keys are kept.
public protocol KeyStoring: Sendable {
    /// The key, or nil when there is none; throws when the store could not be read.
    func read(_ account: String) throws -> String?
    /// Adds a new item; throws if an item of that name is already there, which is left as it was.
    func add(_ value: String, account: String) throws
    /// Deletes the key; succeeds when there was none.
    func delete(_ account: String) throws
}

public struct KeyStoreError: Error, CustomStringConvertible {
    public let status: OSStatus
    public var description: String {
        "login Keychain error \(status): " + ((SecCopyErrorMessageString(status, nil) as String?) ?? "unknown")
    }
}

/// API keys in the login Keychain under service "agent-link", one item per connect of an API account, named by
/// that account's keyItem; never written to a file.
/// Every query names the login Keychain itself, not whatever the default keychain or search list is.
public struct KeychainKeys: KeyStoring {
    public static let service = "agent-link"

    /// Opened only when a key is read, added or deleted, so a daemon that never handles an API account never
    /// touches the Keychain.
    public init() {}

    private func loginKeychain() throws -> SecKeychain {
        var ref: SecKeychain?
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Keychains/login.keychain-db").path
        // SecKeychainOpen is deprecated, but it is the one way to name the login Keychain file itself.
        let status = SecKeychainOpen(path, &ref)
        guard status == errSecSuccess, let ref else { throw KeyStoreError(status: status) }
        return ref
    }

    private func base(_ account: String) throws -> [String: Any] {
        let keychain = try loginKeychain()
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: Self.service,
                kSecAttrAccount as String: account,
                kSecUseDataProtectionKeychain as String: false,
                kSecMatchSearchList as String: [keychain]]
    }

    public func read(_ account: String) throws -> String? {
        var query = try base(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw KeyStoreError(status: status) }
        return String(data: data, encoding: .utf8)
    }

    public func add(_ value: String, account: String) throws {
        var add = try base(account)
        add.removeValue(forKey: kSecMatchSearchList as String)
        add[kSecUseKeychain as String] = try loginKeychain()
        add[kSecValueData as String] = Data(value.utf8)
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeyStoreError(status: added) }
    }

    public func delete(_ account: String) throws {
        let status = SecItemDelete(try base(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeyStoreError(status: status) }
    }
}
