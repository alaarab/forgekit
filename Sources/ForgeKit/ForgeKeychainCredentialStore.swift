import Foundation
#if canImport(Security)
import Security
#endif

/// Keychain storage for saved forge accounts. Stores using the same service
/// share credentials. Platforms without Security use an in-memory fallback.
public struct ForgeKeychainCredentialStore: AccountCredentialStoring {
    public static let `default` = ForgeKeychainCredentialStore()
    /// The service used by Phren for iPhone.
    public static let defaultService = "com.phren.ios.forge"

    public let service: String
    public let accessibility: ForgeKeychainAccessibility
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

    public init(service: String = ForgeKeychainCredentialStore.defaultService,
                accessibility: ForgeKeychainAccessibility = .afterFirstUnlockThisDeviceOnly) {
#if canImport(Security)
        self.init(service: service, accessibility: accessibility, keychain: SystemCredentialKeychain())
#else
        self.service = service
        self.accessibility = accessibility
        let backend = Self.memoryLock.withLock {
            if let existing = Self.memoryServices[service] { return existing }
            let backend = MemoryCredentialItems()
            Self.memoryServices[service] = backend
            return backend
        }
        accountStore = AccountCredentialStore(backend: backend, accessibility: accessibility)
#endif
    }

#if canImport(Security)
    init(service: String, accessibility: ForgeKeychainAccessibility, keychain: any CredentialKeychain) {
        self.service = service
        self.accessibility = accessibility
        accountStore = AccountCredentialStore(backend: KeychainCredentialItems(service: service, keychain: keychain),
                                              accessibility: accessibility)
    }
#else
    private static let memoryLock = NSLock()
    private static var memoryServices: [String: MemoryCredentialItems] = [:]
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
        if !legacy { query[kSecUseDataProtectionKeychain as String] = true }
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
#endif
