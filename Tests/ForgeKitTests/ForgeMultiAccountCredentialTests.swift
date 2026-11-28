import Foundation
import XCTest
@testable import ForgeKit
#if os(macOS) && canImport(Security)
import Security
#endif

final class ForgeMultiAccountCredentialTests: XCTestCase {
    func testMemoryKeepsAccountsAndDefaultsIndependentByHost() throws {
        let store: any ForgeCredentialStoring = ForgeInMemoryCredentialStore()
        for host in [ForgeHost.testGitboy, .github] {
            let alice = ForgeAccountID(host: host, login: "ALICE")
            let bob = ForgeAccountID(host: host, login: "bob")
            let first = credential(host: host, login: "Alice", token: "first")
            let second = credential(host: host, login: "Bob", token: "second")
            try store.save(first, for: alice)
            try store.save(second, for: bob)

            XCTAssertEqual(alice.login, "alice")
            XCTAssertEqual(store.accounts(on: host), [alice, bob])
            XCTAssertEqual(store.credential(for: alice), .found(first))
            XCTAssertEqual(store.credential(for: host), .found(second))

            try store.setDefault(alice)
            XCTAssertEqual(store.credential(for: host), .found(first))
            try store.save(second, for: bob)
            XCTAssertEqual(store.credential(for: host), .found(second))
            try store.remove(bob)
            XCTAssertEqual(store.credential(for: bob), .missing)
            XCTAssertEqual(store.credential(for: host), .found(first))
        }
        XCTAssertEqual(Set(store.allAccounts()), [
            ForgeAccountID(host: .testGitboy, login: "alice"),
            ForgeAccountID(host: .github, login: "alice"),
        ])
        XCTAssertTrue(ForgeInMemoryCredentialStore().allAccounts().isEmpty)
    }

    func testMemoryRejectsMismatchedCredentialHostAndLogin() throws {
        let store = ForgeInMemoryCredentialStore()
        let saved = credential(host: .testGitboy, login: "Alice", token: "first")
        let wrongHost = ForgeAccountID(host: .github, login: "Alice")
        let wrongLogin = ForgeAccountID(host: .testGitboy, login: "Bob")

        XCTAssertThrowsError(try store.save(saved, for: wrongHost))
        XCTAssertThrowsError(try store.save(saved, for: wrongLogin))
        XCTAssertTrue(store.allAccounts().isEmpty)
    }

#if os(macOS) && canImport(Security)
    func testSystemKeychainUpdatesAnExistingItemsProtection() throws {
        let service = "com.example.forgekit.tests.\(UUID().uuidString)"
        let host = ForgeHost.testGitboy
        let account = ForgeAccountID(host: host, login: "alice")
        let firstStore = ForgeKeychainCredentialStore(service: service)
        let strictStore = ForgeKeychainCredentialStore(service: service, accessibility: .whenUnlockedThisDeviceOnly)
        let saved = credential(host: host, login: "Alice", token: "first")
        defer { try? firstStore.remove(account) }

        do {
            try firstStore.save(saved, for: account)
        } catch {
            let unavailable = [errSecMissingEntitlement, errSecInteractionNotAllowed, errSecNotAvailable]
            if unavailable.contains(where: { error.localizedDescription.contains("(\($0))") }) {
                throw XCTSkip("This test host cannot access the data-protection Keychain.")
            }
            throw error
        }

        try strictStore.save(saved, for: account)
        XCTAssertEqual(strictStore.credential(for: account), .found(saved))
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "\(host.id)|alice",
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let attributes = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }

    func testKeychainSavesTwoAccountsAndRewritesProtectionOnSave() throws {
        let keychain = TestCredentialKeychain()
        let firstStore = keychain.store()
        let strictStore = keychain.store(accessibility: .whenUnlockedThisDeviceOnly)
        let host = ForgeHost.testGitboy
        let alice = ForgeAccountID(host: host, login: "Alice")
        let bob = ForgeAccountID(host: host, login: "BOB")
        let first = credential(host: host, login: "alice", token: "first")
        let second = credential(host: host, login: "bob", token: "second")

        try firstStore.save(first, for: alice)
        XCTAssertEqual(keychain.accessibility("\(host.id)|alice"), kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        try strictStore.save(second, for: bob)
        try strictStore.save(first, for: alice)
        XCTAssertEqual(keychain.accessibility("\(host.id)|alice"), kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertEqual(keychain.accessibility("\(host.id)|bob"), kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)

        let reopened = keychain.store()
        XCTAssertEqual(reopened.accounts(on: host), [alice, bob])
        XCTAssertEqual(reopened.credential(for: alice), .found(first))
        XCTAssertEqual(reopened.credential(for: bob), .found(second))
        XCTAssertEqual(reopened.credential(for: host), .found(first))
        try reopened.setDefault(bob)
        XCTAssertEqual(keychain.store().credential(for: host), .found(second))
        XCTAssertEqual(keychain.accessibility("\(host.id)|bob"), kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }

    func testKeychainMigratesLegacyCredentialAndKeepsItWhenTheWriteFails() throws {
        let keychain = TestCredentialKeychain()
        let store = keychain.store(accessibility: .whenUnlockedThisDeviceOnly)
        let host = ForgeHost.testGitboy
        let account = ForgeAccountID(host: host, login: "ALICE")
        let saved = credential(host: host, login: "Alice", token: "legacy")
        try keychain.seedLegacy(saved)

        keychain.addStatus = errSecNotAvailable
        XCTAssertEqual(store.credential(for: host), .found(saved))
        XCTAssertEqual(store.credential(for: account), .found(saved))
        XCTAssertTrue(keychain.containsLegacy(host))
        XCTAssertNil(keychain.accessibility("\(host.id)|alice"))

        keychain.addStatus = errSecSuccess
        XCTAssertEqual(store.credential(for: account), .found(saved))
        XCTAssertFalse(keychain.containsLegacy(host))
        XCTAssertEqual(keychain.accessibility("\(host.id)|alice"), kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertEqual(store.allAccounts(), [account])
        XCTAssertEqual(store.credential(for: host), .found(saved))
    }

    func testKeychainRetriesLegacyDeletionWithoutOverwritingASavedAccount() throws {
        let keychain = TestCredentialKeychain()
        let store = keychain.store()
        let host = ForgeHost.testGitboy
        let account = ForgeAccountID(host: host, login: "Alice")
        let legacy = credential(host: host, login: "Alice", token: "legacy")
        let current = credential(host: host, login: "Alice", token: "current")
        try keychain.seedLegacy(legacy)
        keychain.legacyDeleteStatus = errSecNotAvailable

        XCTAssertEqual(store.credential(for: account), .found(legacy))
        XCTAssertTrue(keychain.containsLegacy(host))
        // The credential update commits even when legacy cleanup cannot finish.
        XCTAssertThrowsError(try store.save(current, for: account))
        keychain.legacyDeleteStatus = errSecSuccess

        XCTAssertEqual(store.credential(for: account), .found(current))
        XCTAssertFalse(keychain.containsLegacy(host))
        try store.remove(account)
        XCTAssertEqual(store.credential(for: host), .missing)
    }

    func testKeychainRekeysAnAnonymousLegacyCredentialAfterANamedSave() throws {
        let keychain = TestCredentialKeychain()
        let store = keychain.store()
        let host = ForgeHost.testGitboy
        let anonymous = ForgeAccountID(host: host, login: "")
        let alice = ForgeAccountID(host: host, login: "Alice")
        let legacy = credential(host: host, login: nil, token: "legacy")
        let current = credential(host: host, login: "Alice", token: "current")
        try keychain.seedLegacy(legacy)

        XCTAssertEqual(store.credential(for: host), .found(legacy))
        XCTAssertFalse(keychain.containsLegacy(host))
        XCTAssertEqual(store.accounts(on: host), [anonymous])

        keychain.addStatus = errSecNotAvailable
        XCTAssertThrowsError(try store.save(current, for: alice))
        XCTAssertEqual(store.credential(for: anonymous), .found(legacy))

        keychain.addStatus = errSecSuccess
        try store.save(current, for: alice)
        XCTAssertEqual(store.credential(for: anonymous), .missing)
        XCTAssertEqual(store.credential(for: host), .found(current))
        XCTAssertEqual(store.accounts(on: host), [alice])
    }
#endif

    private func credential(host: ForgeHost, login: String?, token: String) -> ForgeCredential {
        let user = login.map { ForgeUser(login: $0, displayName: nil, avatarURL: nil) }
        return ForgeCredential(host: host, token: token, user: user, scopes: [],
                               expiresAt: nil, source: .pastedToken)
    }
}

#if os(macOS) && canImport(Security)
private final class TestCredentialKeychain: CredentialKeychain, @unchecked Sendable {
    private struct Key: Hashable {
        let service: String
        let account: String
        let protected: Bool
    }

    private let service = "com.example.forgekit.tests.accounts"
    private var items: [Key: [String: Any]] = [:]
    var addStatus = errSecSuccess
    var legacyDeleteStatus = errSecSuccess

    func store(accessibility: ForgeKeychainAccessibility = .afterFirstUnlockThisDeviceOnly) -> ForgeKeychainCredentialStore {
        ForgeKeychainCredentialStore(service: service, accessibility: accessibility, keychain: self)
    }

    func seedLegacy(_ credential: ForgeCredential) throws {
        let key = Key(service: service, account: credential.host.id, protected: false)
        items[key] = [
            kSecAttrAccount as String: key.account,
            kSecValueData as String: try JSONEncoder().encode(credential),
        ]
    }

    func containsLegacy(_ host: ForgeHost) -> Bool {
        items[Key(service: service, account: host.id, protected: false)] != nil
    }

    func accessibility(_ account: String) -> String? {
        items[Key(service: service, account: account, protected: true)]?[kSecAttrAccessible as String] as? String
    }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, Any?) {
        if let key = key(in: query) {
            guard let item = items[key] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, item[kSecValueData as String])
        }
        let rows = items.filter { key, _ in
            key.service == query[kSecAttrService as String] as? String
                && key.protected == usesProtection(query)
        }.values.map { $0.filter { $0.key != kSecValueData as String } }
        return rows.isEmpty ? (errSecItemNotFound, nil) : (errSecSuccess, rows)
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        guard let key = key(in: attributes) else { return errSecParam }
        if addStatus != errSecSuccess { return addStatus }
        guard items[key] == nil else { return errSecDuplicateItem }
        items[key] = attributes
        return errSecSuccess
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        guard let key = key(in: query), let previous = items[key] else { return errSecItemNotFound }
        items[key] = previous.merging(attributes) { _, new in new }
        return errSecSuccess
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        guard let key = key(in: query) else { return errSecParam }
        if !key.protected, legacyDeleteStatus != errSecSuccess { return legacyDeleteStatus }
        return items.removeValue(forKey: key) == nil ? errSecItemNotFound : errSecSuccess
    }

    private func key(in attributes: [String: Any]) -> Key? {
        guard let service = attributes[kSecAttrService as String] as? String,
              let account = attributes[kSecAttrAccount as String] as? String else { return nil }
        return Key(service: service, account: account, protected: usesProtection(attributes))
    }

    private func usesProtection(_ attributes: [String: Any]) -> Bool {
        attributes[kSecUseDataProtectionKeychain as String] as? Bool == true
    }
}
#endif
