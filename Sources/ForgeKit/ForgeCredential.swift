import Foundation

/// A saved sign-in for a forge account.
public struct ForgeCredential: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Source: String, Codable, Sendable {
        case deviceFlow
        case authorizationCode
        case pastedToken
    }

    public let host: ForgeHost
    public let token: String
    public let user: ForgeUser?
    public let scopes: [String]
    /// Local deadline calculated from the lifetime at receipt when available.
    public let expiresAt: Date?
    public let serverExpiresAt: Date?
    public let source: Source
    public let refreshToken: String?
    public let refreshExpiresAt: Date?
    /// A single-use grant was checked out and its replacement has not been saved.
    public private(set) var refreshInProgress: UUID?
    public private(set) var refreshStartedAt: Date?

    public var description: String { "ForgeCredential(\(source))" }
    public var debugDescription: String { description }

    public func isExpired(at date: Date = Date()) -> Bool {
        expiresAt.map { $0 <= date } ?? false
    }

    public func expiresSoon(within seconds: TimeInterval = 60, at date: Date = Date()) -> Bool {
        expiresAt.map { $0.timeIntervalSince(date) <= max(0, seconds) } ?? false
    }

    func checkingOutGrant(owner: UUID, at date: Date = Date()) -> Self {
        var marker = self
        marker.refreshInProgress = owner
        marker.refreshStartedAt = date
        return marker
    }

    public init(host: ForgeHost, token: String, user: ForgeUser?, scopes: [String],
                expiresAt: Date?, source: Source, refreshToken: String? = nil,
                refreshExpiresAt: Date? = nil, serverExpiresAt: Date? = nil) {
        self.host = host
        self.token = token
        self.user = user
        self.scopes = scopes
        self.expiresAt = expiresAt
        self.serverExpiresAt = serverExpiresAt
        self.source = source
        self.refreshToken = refreshToken
        self.refreshExpiresAt = refreshExpiresAt
    }
}

/// The host and case-insensitive login of a saved account.
public struct ForgeAccountID: Hashable, Sendable {
    public let host: ForgeHost
    public let login: String

    public init(host: ForgeHost, login: String) {
        self.host = host
        self.login = login.lowercased().precomposedStringWithCanonicalMapping
    }

    init(_ credential: ForgeCredential) {
        self.init(host: credential.host, login: credential.user?.login ?? "")
    }
}

/// Storage for saved forge accounts.
public protocol ForgeCredentialStoring: Sendable {
    /// Saves a credential and makes the account the default for its host.
    func save(_ credential: ForgeCredential, for account: ForgeAccountID) throws
    func credential(for account: ForgeAccountID) -> ForgeCredentialStore.ReadResult
    /// Reads the default account for this host.
    func credential(for host: ForgeHost) -> ForgeCredentialStore.ReadResult
    func accounts(on host: ForgeHost) -> [ForgeAccountID]
    func allAccounts() -> [ForgeAccountID]
    func remove(_ account: ForgeAccountID) throws
    /// Selects a saved account as the default until another account is saved or selected.
    func setDefault(_ account: ForgeAccountID) throws

    /// Replace only the expected generation. A nil replacement signs out that account.
    func replace(_ expected: ForgeCredential, with replacement: ForgeCredential?) throws

    // Original requirements remain available to single-account conformers.
    func save(_ credential: ForgeCredential) throws
    func read(_ host: ForgeHost) -> ForgeCredentialStore.ReadResult
    func delete(_ host: ForgeHost) throws
    func storedHosts() -> [ForgeHost]
}

// Keep conformers that implement the original single-account API working.
public extension ForgeCredentialStoring {
    func replace(_ expected: ForgeCredential, with replacement: ForgeCredential?) throws {
        let account = ForgeAccountID(expected)
        guard credential(for: account) == .found(expected) else { throw ForgeSessionError.storage }
        if let replacement {
            try save(replacement, for: account)
        } else {
            try remove(account)
        }
    }

    func save(_ credential: ForgeCredential, for account: ForgeAccountID) throws {
        try validateCredential(credential, for: account)
        guard ForgeAccountID(credential) == account,
              accounts(on: account.host).allSatisfy({ $0 == account || $0.login.isEmpty }) else {
            throw ForgeError.validation("This store supports only one account per host.")
        }
        try save(credential)
    }

    func credential(for account: ForgeAccountID) -> ForgeCredentialStore.ReadResult {
        let result = credential(for: account.host)
        if case .found(let credential) = result, ForgeAccountID(credential) != account {
            return .missing
        }
        return result
    }

    func credential(for host: ForgeHost) -> ForgeCredentialStore.ReadResult { read(host) }

    func accounts(on host: ForgeHost) -> [ForgeAccountID] {
        guard case .found(let credential) = self.credential(for: host) else { return [] }
        return [ForgeAccountID(credential)]
    }

    func allAccounts() -> [ForgeAccountID] { storedHosts().flatMap { accounts(on: $0) } }

    func remove(_ account: ForgeAccountID) throws {
        switch credential(for: account) {
        case .found: try delete(account.host)
        case .missing: return
        default: throw ForgeError.validation("The saved account could not be read.")
        }
    }

    func setDefault(_ account: ForgeAccountID) throws {
        guard case .found = credential(for: account) else { throw ForgeError.notFound }
    }
}

private func validateCredential(_ credential: ForgeCredential, for account: ForgeAccountID) throws {
    guard credential.host == account.host else {
        throw ForgeError.validation("The credential and account must use the same host.")
    }
    if let user = credential.user, !user.login.isEmpty, ForgeAccountID(credential) != account {
        throw ForgeError.validation("The credential and account must use the same login.")
    }
}

/// Controls when the Keychain can release a saved credential.
public enum ForgeKeychainAccessibility: Sendable {
    /// Available after the first unlock following a restart.
    case afterFirstUnlockThisDeviceOnly
    /// Available only while the device is unlocked.
    case whenUnlockedThisDeviceOnly
}

/// In-memory credentials for tests or sessions that do not need persistence.
/// Each instance starts empty. Copies share the same credentials.
public struct ForgeInMemoryCredentialStore: AccountCredentialStoring {
    let accountStore = AccountCredentialStore(backend: MemoryCredentialItems(),
                                              accessibility: .afterFirstUnlockThisDeviceOnly)

    public init() {}

    @available(*, deprecated, message: "Use save(_:for:) to select an account.")
    public func save(_ credential: ForgeCredential) throws {
        try save(credential, for: ForgeAccountID(credential))
    }

    @available(*, deprecated, renamed: "credential(for:)")
    public func read(_ host: ForgeHost) -> ForgeCredentialStore.ReadResult { credential(for: host) }

    @available(*, deprecated, message: "Use remove(_:) to select an account.")
    public func delete(_ host: ForgeHost) throws { try accountStore.removeDefault(host) }

    @available(*, deprecated, message: "Use allAccounts() to list saved accounts.")
    public func storedHosts() -> [ForgeHost] { accountStore.hosts() }
}

protocol AccountCredentialStoring: ForgeCredentialStoring {
    var accountStore: AccountCredentialStore { get }
}

extension AccountCredentialStoring {
    public func replace(_ expected: ForgeCredential, with replacement: ForgeCredential?) throws {
        try accountStore.replace(expected, with: replacement)
    }

    public func save(_ credential: ForgeCredential, for account: ForgeAccountID) throws {
        try accountStore.save(credential, for: account)
    }

    public func credential(for account: ForgeAccountID) -> ForgeCredentialStore.ReadResult {
        accountStore.read(account)
    }

    public func credential(for host: ForgeHost) -> ForgeCredentialStore.ReadResult {
        accountStore.readDefault(host)
    }

    public func accounts(on host: ForgeHost) -> [ForgeAccountID] { accountStore.accounts(on: host) }
    public func allAccounts() -> [ForgeAccountID] { accountStore.accounts(on: nil) }
    public func remove(_ account: ForgeAccountID) throws { try accountStore.remove(account) }
    public func setDefault(_ account: ForgeAccountID) throws { try accountStore.setDefault(account) }
}

/// Static access to the default Keychain service.
public enum ForgeCredentialStore {
    public enum ReadResult: Equatable, Sendable {
        case found(ForgeCredential)
        case missing
        case locked
        /// A Keychain failure is not evidence that the credential was removed.
        case unavailable(Int32)
        /// An item exists, but its stored document cannot be decoded.
        case invalidData
    }

    private static let storage = ForgeKeychainCredentialStore.default

    public static func save(_ credential: ForgeCredential, for account: ForgeAccountID) throws {
        try storage.save(credential, for: account)
    }

    public static func credential(for account: ForgeAccountID) -> ReadResult { storage.credential(for: account) }
    public static func credential(for host: ForgeHost) -> ReadResult { storage.credential(for: host) }
    public static func accounts(on host: ForgeHost) -> [ForgeAccountID] { storage.accounts(on: host) }
    public static func allAccounts() -> [ForgeAccountID] { storage.allAccounts() }
    public static func remove(_ account: ForgeAccountID) throws { try storage.remove(account) }
    public static func setDefault(_ account: ForgeAccountID) throws { try storage.setDefault(account) }

    @available(*, deprecated, message: "Use save(_:for:) to select an account.")
    public static func save(_ credential: ForgeCredential) throws { try storage.save(credential) }
    @available(*, deprecated, renamed: "credential(for:)")
    public static func read(_ host: ForgeHost) -> ReadResult { credential(for: host) }
    @available(*, deprecated, message: "Use remove(_:) to select an account.")
    public static func delete(_ host: ForgeHost) throws { try storage.delete(host) }
    @available(*, deprecated, message: "Use allAccounts() to list saved accounts.")
    public static func storedHosts() -> [ForgeHost] { storage.storedHosts() }
}

struct CredentialItem {
    let key: String
    let priority: UInt64
    var revision: String? = nil

    var account: ForgeAccountID? {
        guard let separator = key.firstIndex(of: "|"),
              let host = ForgeHost(credentialID: String(key[..<separator])) else { return nil }
        return ForgeAccountID(host: host, login: String(key[key.index(after: separator)...]))
    }
}

private extension ForgeAccountID {
    var key: String { "\(host.id)|\(login)" }
}

private extension ForgeHost {
    init?(credentialID: String) {
        let parts = credentialID.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let kind = ForgeKind(rawValue: String(parts[0])) else { return nil }
        let domain = String(parts[1])
        guard !domain.isEmpty else { return nil }
        if kind == .gitboy, domain.hasPrefix("http://") {
            guard let host = try? ForgeHost.gitboy(domain: domain, allowInsecureLocalHTTP: true) else {
                return nil
            }
            self = host
        } else {
            self.init(kind: kind, domain: domain)
        }
    }
}

protocol CredentialItems: Sendable {
    func list(legacy: Bool) throws -> [CredentialItem]
    func read(_ key: String) -> ForgeCredentialStore.ReadResult
    /// Returns false when the key already exists.
    func add(_ item: CredentialItem, credential: ForgeCredential,
             accessibility: ForgeKeychainAccessibility) throws -> Bool
    /// A nil credential updates only the priority. Returns false when the key is missing.
    func update(_ item: CredentialItem, credential: ForgeCredential?,
                accessibility: ForgeKeychainAccessibility) throws -> Bool
    func delete(_ key: String) throws
    func delete(_ item: CredentialItem) throws
    func finishMigration(of account: ForgeAccountID) throws
}

extension CredentialItems {
    func delete(_ item: CredentialItem) throws { try delete(item.key) }

    func finishMigration(of account: ForgeAccountID) throws {
        try delete(account.host.id)
    }
}

struct AccountCredentialStore: Sendable {
    let backend: any CredentialItems
    let accessibility: ForgeKeychainAccessibility

    // Serialize read-modify-write and migration across store instances in this process.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var changes: UInt64 = 0
    static var generation: UInt64 { lock.withLock { changes } }

    private typealias ReadResult = ForgeCredentialStore.ReadResult

    func save(_ credential: ForgeCredential, for account: ForgeAccountID) throws {
        try validateCredential(credential, for: account)
        try Self.lock.withLock {
            defer { Self.changes &+= 1 }
            let item = try nextItem(for: account)
            if try !backend.update(item, credential: credential, accessibility: accessibility),
               try !backend.add(item, credential: credential, accessibility: accessibility),
               try !backend.update(item, credential: credential, accessibility: accessibility) {
                throw ForgeError.validation("The saved account changed during the save.")
            }
            let legacy = backend.read(account.host.id)
            if case .found(let old) = legacy {
                let oldAccount = ForgeAccountID(old)
                if oldAccount.host == account.host, oldAccount.login.isEmpty || oldAccount == account {
                    try backend.delete(account.host.id)
                }
            }
            if !account.login.isEmpty {
                try backend.delete(ForgeAccountID(host: account.host, login: "").key)
            }
        }
    }

    func replace(_ expected: ForgeCredential, with replacement: ForgeCredential?) throws {
        let account = ForgeAccountID(expected)
        try Self.lock.withLock {
            defer { Self.changes &+= 1 }
            // Take the revision before comparing the data. A concurrent writer
            // then invalidates the conditional Keychain update or delete.
            guard let item = try backend.list(legacy: false).first(where: { $0.key == account.key }),
                  item.revision?.isEmpty == false,
                  backend.read(account.key) == .found(expected) else { throw ForgeSessionError.storage }
            guard let replacement else {
                try removeAccount(account, matching: item)
                return
            }
            try validateCredential(replacement, for: account)
            // Keep the account's priority, including changes made during the exchange.
            guard try backend.update(item, credential: replacement, accessibility: accessibility) else {
                throw ForgeSessionError.storage
            }
        }
    }

    func read(_ account: ForgeAccountID) -> ForgeCredentialStore.ReadResult {
        Self.lock.withLock {
            let legacy = migrate(account.host)
            let result = backend.read(account.key)
            guard result == .missing else { return result }
            if case .found(let credential) = legacy, ForgeAccountID(credential) != account {
                return .missing
            }
            return legacy
        }
    }

    func readDefault(_ host: ForgeHost) -> ForgeCredentialStore.ReadResult {
        Self.lock.withLock {
            let legacy = migrate(host)
            do {
                if let item = try defaultItem(on: host) {
                    return backend.read(item.key)
                }
            } catch {
                if case .found = legacy { return legacy }
                if legacy != .missing { return legacy }
                return (error as? CredentialKeychainFailure)?.readResult ?? .invalidData
            }
            return legacy
        }
    }

    func accounts(on host: ForgeHost?) -> [ForgeAccountID] {
        Self.lock.withLock {
            let legacyHosts = host.map { [$0] } ?? listedLegacyHosts()
            var accounts = Set(legacyHosts.compactMap { host -> ForgeAccountID? in
                switch migrate(host) {
                case .found(let credential): return ForgeAccountID(credential)
                case .missing: return nil
                default:
                    // A locked legacy item has no exposed login in its attributes.
                    return listedLegacyHosts().contains(host) ? ForgeAccountID(host: host, login: "") : nil
                }
            })
            let saved = (try? backend.list(legacy: false)) ?? []
            accounts.formUnion(saved.compactMap(\.account).filter { host == nil || $0.host == host })
            return accounts.sorted { $0.key < $1.key }
        }
    }

    func hosts() -> [ForgeHost] {
        Self.lock.withLock {
            let saved = (try? backend.list(legacy: false)) ?? []
            return Set(listedLegacyHosts() + saved.compactMap { $0.account?.host }).sorted { $0.id < $1.id }
        }
    }

    func remove(_ account: ForgeAccountID) throws {
        try Self.lock.withLock {
            defer { Self.changes &+= 1 }
            try removeAccount(account)
        }
    }

    func removeDefault(_ host: ForgeHost) throws {
        try Self.lock.withLock {
            defer { Self.changes &+= 1 }
            let legacy = migrate(host)
            if let account = try defaultItem(on: host)?.account {
                try removeAccount(account)
            } else {
                switch legacy {
                case .found, .invalidData: try backend.delete(host.id)
                case .missing: break
                case .locked, .unavailable:
                    throw ForgeError.validation("The older credential could not be read.")
                }
            }
        }
    }

    func setDefault(_ account: ForgeAccountID) throws {
        try Self.lock.withLock {
            _ = migrate(account.host)
            let item = try nextItem(for: account)
            guard try backend.update(item, credential: nil, accessibility: accessibility) else {
                throw ForgeError.notFound
            }
        }
    }

    private func removeAccount(_ account: ForgeAccountID, matching item: CredentialItem? = nil) throws {
        // Clear a matching legacy copy first so it cannot reappear after removal.
        switch backend.read(account.host.id) {
        case .found(let legacy):
            if ForgeAccountID(legacy) == account { try backend.delete(account.host.id) }
        case .invalidData:
            // Only explicit sign-out may discard an undecodable host item.
            try backend.delete(account.host.id)
        case .missing: break
        case .locked, .unavailable:
            throw ForgeError.validation("The older credential could not be read.")
        }
        if let item { try backend.delete(item) } else { try backend.delete(account.key) }
    }

    private func nextItem(for account: ForgeAccountID) throws -> CredentialItem {
        let priority = try backend.list(legacy: false)
            .filter { $0.account?.host == account.host }
            .map(\.priority).max() ?? 0
        guard priority < UInt64.max else {
            throw ForgeError.validation("The saved account priority is out of range.")
        }
        return CredentialItem(key: account.key, priority: priority + 1)
    }

    private func defaultItem(on host: ForgeHost) throws -> CredentialItem? {
        try backend.list(legacy: false)
            .filter { $0.account?.host == host }
            .max { ($0.priority, $0.key) < ($1.priority, $1.key) }
    }

    private func listedLegacyHosts() -> [ForgeHost] {
        ((try? backend.list(legacy: true)) ?? []).compactMap { ForgeHost(credentialID: $0.key) }
    }

    /// Returns the old result when it is still needed as a read fallback.
    private func migrate(_ host: ForgeHost) -> ReadResult {
        let legacy = backend.read(host.id)
        guard case .found(let credential) = legacy else { return legacy }
        guard credential.host == host else { return .invalidData }

        let account = ForgeAccountID(credential)
        // Resolve account keys in both stores before filling an empty shared
        // slot. A previous save may have committed before legacy cleanup.
        var current = backend.read(account.key)
        if current == .missing {
            do {
                _ = try backend.add(CredentialItem(key: account.key, priority: 0), credential: credential,
                                    accessibility: accessibility)
                current = backend.read(account.key)
            } catch {
                return legacy
            }
        }
        guard case .found(let saved) = current, saved.host == host,
              saved.user == nil || ForgeAccountID(saved) == account else { return legacy }
        do {
            try backend.finishMigration(of: account)
            return .missing
        } catch {
            return current
        }
    }
}

struct CredentialKeychainFailure: LocalizedError {
    let status: Int32
    let readResult: ForgeCredentialStore.ReadResult

    var errorDescription: String? { "Keychain listing failed (\(status))." }
}

final class MemoryCredentialItems: CredentialItems, @unchecked Sendable {
    // AccountCredentialStore serializes access to the backend.
    private var items: [String: (CredentialItem, ForgeCredential)] = [:]

    func list(legacy: Bool) throws -> [CredentialItem] {
        legacy ? [] : items.values.map { $0.0 }
    }

    func read(_ key: String) -> ForgeCredentialStore.ReadResult {
        items[key].map { .found($0.1) } ?? .missing
    }

    func add(_ item: CredentialItem, credential: ForgeCredential,
             accessibility: ForgeKeychainAccessibility) throws -> Bool {
        guard items[item.key] == nil else { return false }
        var versioned = item
        versioned.revision = UUID().uuidString
        items[item.key] = (versioned, credential)
        return true
    }

    func update(_ item: CredentialItem, credential: ForgeCredential?,
                accessibility: ForgeKeychainAccessibility) throws -> Bool {
        guard let previous = items[item.key] else { return false }
        var versioned = item
        versioned.revision = UUID().uuidString
        items[item.key] = (versioned, credential ?? previous.1)
        return true
    }

    func delete(_ key: String) throws { items.removeValue(forKey: key) }
}
