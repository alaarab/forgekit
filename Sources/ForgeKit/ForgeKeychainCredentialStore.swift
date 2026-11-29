import Foundation
#if canImport(Security)
import Security
#endif

/// Keychain storage for saved forge accounts. Apps can share a service by using
/// the same entitled access group. Platforms without Security use in-memory storage.
public struct ForgeKeychainCredentialStore: AccountCredentialStoring {
    public static let `default` = ForgeKeychainCredentialStore()
    /// The service used by Phren for iPhone.
    public static let defaultService = "com.phren.ios.forge"

    public let service: String
    public let accessibility: ForgeKeychainAccessibility
    public let accessGroup: String?
    let accountStore: AccountCredentialStore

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

    /// Pass the fully qualified private access group to migrate existing items.
    /// Pass `legacyService` if the private store used a different service name.
    public init(service: String = ForgeKeychainCredentialStore.defaultService,
                accessibility: ForgeKeychainAccessibility = .afterFirstUnlockThisDeviceOnly,
                accessGroup: String? = nil, legacyAccessGroup: String? = nil, legacyService: String? = nil) {
#if canImport(Security)
        self.init(service: service, accessibility: accessibility, accessGroup: accessGroup,
                  legacyAccessGroup: legacyAccessGroup, legacyService: legacyService,
                  keychain: SystemCredentialKeychain())
#else
        self.service = service
        self.accessibility = accessibility
        self.accessGroup = accessGroup
        let namespace = MemoryNamespace(service: service, accessGroup: accessGroup)
        let backend = Self.memoryLock.withLock {
            if let existing = Self.memoryServices[namespace] { return existing }
            let backend = MemoryCredentialItems()
            Self.memoryServices[namespace] = backend
            return backend
        }
        accountStore = AccountCredentialStore(backend: backend, accessibility: accessibility)
#endif
    }

#if canImport(Security)
    init(service: String, accessibility: ForgeKeychainAccessibility, accessGroup: String? = nil,
         legacyAccessGroup: String? = nil, legacyService: String? = nil, keychain: any CredentialKeychain) {
        self.service = service
        self.accessibility = accessibility
        self.accessGroup = accessGroup
        let destination = KeychainCredentialItems(service: service, accessGroup: accessGroup, keychain: keychain)
        if let accessGroup, let legacyAccessGroup,
           legacyAccessGroup != accessGroup || (legacyService ?? service) != service {
            let source = KeychainCredentialItems(service: legacyService ?? service,
                                                 accessGroup: legacyAccessGroup, keychain: keychain)
            accountStore = AccountCredentialStore(backend: MigratingKeychainItems(destination: destination,
                                                                                  source: source,
                                                                                  accessibility: accessibility),
                                                  accessibility: accessibility)
        } else {
            accountStore = AccountCredentialStore(backend: destination, accessibility: accessibility)
        }
    }
#else
    private struct MemoryNamespace: Hashable {
        let service: String
        let accessGroup: String?
    }

    private static let memoryLock = NSLock()
    private static var memoryServices: [MemoryNamespace: MemoryCredentialItems] = [:]
#endif
}

#if canImport(Security)
protocol CredentialKeychain: Sendable {
    func copyMatching(_ query: [String: Any]) -> (OSStatus, Any?)
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

private struct SystemCredentialKeychain: CredentialKeychain {
    func copyMatching(_ query: [String: Any]) -> (OSStatus, Any?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }

    func add(_ attributes: [String: Any]) -> OSStatus { SecItemAdd(attributes as CFDictionary, nil) }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }
    func delete(_ query: [String: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
}

private struct KeychainCredentialItems: CredentialItems {
    let service: String
    let accessGroup: String?
    let keychain: any CredentialKeychain

    func list(legacy: Bool) throws -> [CredentialItem] {
        var query = baseQuery(legacy: legacy)
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = true
        let (status, result) = keychain.copyMatching(query)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else {
            throw CredentialKeychainFailure(status: status, readResult: Self.readResult(for: status))
        }
        let rows = result as? [[String: Any]] ?? (result as? [String: Any]).map { [$0] } ?? []
        return rows.compactMap { attributes in
            guard let key = attributes[kSecAttrAccount as String] as? String,
                  key.contains("|") != legacy else { return nil }
            let data = attributes[kSecAttrGeneric as String] as? Data
            let priority = data.flatMap { String(data: $0, encoding: .utf8) }.flatMap { UInt64($0) } ?? 0
            return CredentialItem(key: key, priority: priority)
        }
    }

    func read(_ key: String) -> ForgeCredentialStore.ReadResult {
        var query = itemQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, result) = keychain.copyMatching(query)
        guard status == errSecSuccess else { return Self.readResult(for: status) }
        guard let data = result as? Data,
              let credential = try? JSONDecoder().decode(ForgeCredential.self, from: data) else { return .invalidData }
        return .found(credential)
    }

    func add(_ item: CredentialItem, credential: ForgeCredential,
             accessibility: ForgeKeychainAccessibility) throws -> Bool {
        var attributes = itemQuery(item.key)
        try attributes.merge(values(for: item, credential: credential, accessibility: accessibility)) { _, value in value }
        let status = keychain.add(attributes)
        if status == errSecDuplicateItem { return false }
        try check(status, operation: "save")
        return true
    }

    func update(_ item: CredentialItem, credential: ForgeCredential?,
                accessibility: ForgeKeychainAccessibility) throws -> Bool {
        let attributes = try values(for: item, credential: credential, accessibility: accessibility)
        let status = keychain.update(itemQuery(item.key), attributes: attributes)
        if status == errSecItemNotFound { return false }
        try check(status, operation: "save")
        return true
    }

    func delete(_ key: String) throws {
        let status = keychain.delete(itemQuery(key))
        if status != errSecItemNotFound { try check(status, operation: "delete") }
    }

    private func values(for item: CredentialItem, credential: ForgeCredential?,
                        accessibility: ForgeKeychainAccessibility) throws -> [String: Any] {
        var attributes: [String: Any] = [kSecAttrGeneric as String: Data(String(item.priority).utf8)]
        if let credential {
            attributes[kSecValueData as String] = try JSONEncoder().encode(credential)
            switch accessibility {
            case .afterFirstUnlockThisDeviceOnly:
                attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            case .whenUnlockedThisDeviceOnly:
                attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            }
        }
        return attributes
    }

    private func baseQuery(legacy: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        // Older macOS releases of ForgeKit used the file-based Keychain.
        if !legacy || accessGroup != nil { query[kSecUseDataProtectionKeychain as String] = true }
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    private func itemQuery(_ key: String) -> [String: Any] {
        var query = baseQuery(legacy: !key.contains("|"))
        query[kSecAttrAccount as String] = key
        return query
    }

    private static func readResult(for status: OSStatus) -> ForgeCredentialStore.ReadResult {
        switch status {
        case errSecInteractionNotAllowed: return .locked
        case errSecItemNotFound: return .missing
        default: return .unavailable(status)
        }
    }

    private func check(_ status: OSStatus, operation: String) throws {
        guard status == errSecSuccess else {
            throw ForgeError.validation("Keychain \(operation) failed (\(status)).")
        }
    }
}

/// Runs under the account store's lock. Keychain add is atomic across apps, so
/// a second app racing to migrate an account can only fill an empty slot.
private struct MigratingKeychainItems: CredentialItems {
    let destination: KeychainCredentialItems
    let source: KeychainCredentialItems
    let accessibility: ForgeKeychainAccessibility

    func list(legacy: Bool) throws -> [CredentialItem] {
        let privateItems = (try? source.list(legacy: legacy)) ?? []
        do {
            let sharedItems = try destination.list(legacy: legacy)
            let sharedKeys = Set(sharedItems.map(\.key))
            return sharedItems + privateItems.filter { !sharedKeys.contains($0.key) }
        } catch {
            guard !privateItems.isEmpty else { throw error }
            return privateItems
        }
    }

    func read(_ key: String) -> ForgeCredentialStore.ReadResult {
        let shared = destination.read(key)
        if case .found = shared { return shared }

        let original = source.read(key)
        guard case .found(let credential) = original else {
            return shared == .missing ? original : shared
        }
        // The account store handles the old host-only format and removes it
        // after the account-keyed destination is readable.
        guard shared == .missing, key.contains("|") else { return original }
        guard let item = (try? source.list(legacy: false))?.first(where: { $0.key == key }),
              let account = item.account, credential.host == account.host,
              credential.user == nil || ForgeAccountID(credential) == account else { return original }

        do {
            _ = try destination.add(item, credential: credential, accessibility: accessibility)
            let written = destination.read(key)
            guard case .found(let saved) = written, saved.host == account.host,
                  saved.user == nil || ForgeAccountID(saved) == account else { return original }
            try? source.delete(key)
            return written
        } catch {
            return original
        }
    }

    func add(_ item: CredentialItem, credential: ForgeCredential,
             accessibility: ForgeKeychainAccessibility) throws -> Bool {
        try destination.add(item, credential: credential, accessibility: accessibility)
    }

    func update(_ item: CredentialItem, credential: ForgeCredential?,
                accessibility: ForgeKeychainAccessibility) throws -> Bool {
        if credential == nil { _ = read(item.key) }
        return try destination.update(item, credential: credential, accessibility: accessibility)
    }

    func delete(_ key: String) throws {
        try source.delete(key)
        try destination.delete(key)
    }
}
#endif
