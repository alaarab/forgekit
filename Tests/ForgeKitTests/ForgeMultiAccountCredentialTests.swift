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

    func testExplicitSignOutCanClearDamagedLegacyDataButPreservesUnavailableItems() throws {
        let host = ForgeHost.testGitboy
        let saved = credential(host: host, login: "Alice", token: "current")
        let account = ForgeAccountID(saved)
        for byHost in [false, true] {
            let keychain = TestCredentialKeychain()
            let store = keychain.store()
            keychain.seedDamagedLegacy(host)
            try store.save(saved, for: account)
            XCTAssertTrue(keychain.containsLegacy(host))
            for status in [errSecInteractionNotAllowed, errSecNotAvailable] {
                keychain.legacyReadStatus = status
                XCTAssertThrowsError(try store.remove(account))
                XCTAssertThrowsError(try store.accountStore.removeDefault(host))
                XCTAssertTrue(keychain.containsLegacy(host))
                XCTAssertEqual(store.credential(for: account), .found(saved))
            }
            keychain.legacyReadStatus = errSecSuccess
            if byHost { try store.accountStore.removeDefault(host) }
            else { try store.remove(account) }
            XCTAssertEqual(store.credential(for: host), .missing)
            XCTAssertFalse(keychain.containsLegacy(host))
        }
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

    func testUnversionedKeychainItemRequiresOrdinarySaveBeforeReplacementOrDeletion() throws {
        let keychain = TestCredentialKeychain()
        let store = keychain.store()
        let original = SessionTests.valid()
        let account = ForgeAccountID(original)
        let marker = original.checkingOutGrant(owner: UUID())
        try store.save(original, for: account)
        keychain.removeRevisions()
        XCTAssertThrowsError(try store.replace(original, with: marker))
        XCTAssertThrowsError(try store.replace(original, with: nil))
        XCTAssertEqual(store.credential(for: account), .found(original))
        try store.save(original, for: account)
        try store.replace(original, with: marker)
        try store.replace(marker, with: nil)
        XCTAssertEqual(store.credential(for: account), .missing)
    }

    func testConcurrentKeychainUpdateCannotBeOverwrittenOrDeletedByAStaleWriter() throws {
        let keychain = TestCredentialKeychain()
        let store = keychain.store()
        let original = SessionTests.valid()
        let account = ForgeAccountID(original)
        let newer = SessionTests.valid(rotated: true)
        let replacements: [ForgeCredential?] = [original.checkingOutGrant(owner: UUID()), nil]
        for replacement in replacements {
            try store.save(original, for: account)
            keychain.concurrentWrite = try JSONEncoder().encode(newer)
            XCTAssertThrowsError(try store.replace(original, with: replacement))
            XCTAssertEqual(store.credential(for: account), .found(newer))
        }
    }

    func testSharedKeychainMigratesPrivateAccountsAndPreservesTheirDefault() throws {
        let keychain = TestCredentialKeychain()
        let privateStore = keychain.store(service: "old-service", accessGroup: "team.private")
        let upgraded = keychain.store(accessGroup: "team.shared", legacyAccessGroup: "team.private",
                                      legacyService: "old-service")
        let otherApp = keychain.store(accessGroup: "team.shared")
        let host = ForgeHost.testGitboy
        let alice = credential(host: host, login: "Alice", token: "first")
        let bob = credential(host: host, login: "Bob", token: "second")
        try privateStore.save(alice, for: ForgeAccountID(alice))
        try privateStore.save(bob, for: ForgeAccountID(bob))

        XCTAssertTrue(otherApp.allAccounts().isEmpty)
        XCTAssertEqual(upgraded.allAccounts(), [ForgeAccountID(alice), ForgeAccountID(bob)])
        XCTAssertEqual(upgraded.credential(for: host), .found(bob))
        XCTAssertEqual(upgraded.credential(for: ForgeAccountID(alice)), .found(alice))
        XCTAssertTrue(privateStore.allAccounts().isEmpty)
        XCTAssertEqual(otherApp.credential(for: host), .found(bob))
        XCTAssertEqual(otherApp.credential(for: ForgeAccountID(alice)), .found(alice))
    }

    func testSharedKeychainKeepsPrivateSignInOnFailureAndDoesNotReplaceSharedSignIn() throws {
        let keychain = TestCredentialKeychain()
        let privateStore = keychain.store(accessGroup: "team.private")
        let upgraded = keychain.store(accessGroup: "team.shared", legacyAccessGroup: "team.private")
        let otherApp = keychain.store(accessGroup: "team.shared")
        let host = ForgeHost.testGitboy
        let old = credential(host: host, login: "Alice", token: "old")
        let current = credential(host: host, login: "Alice", token: "current")
        let account = ForgeAccountID(old)
        try privateStore.save(old, for: account)

        keychain.addStatus = errSecNotAvailable
        XCTAssertEqual(upgraded.credential(for: host), .found(old))
        XCTAssertEqual(privateStore.credential(for: account), .found(old))
        XCTAssertEqual(otherApp.credential(for: host), .missing)

        keychain.addStatus = errSecSuccess
        try otherApp.save(current, for: account)
        XCTAssertEqual(upgraded.credential(for: account), .found(current))
        try upgraded.remove(account)
        XCTAssertEqual(upgraded.credential(for: host), .missing)
        XCTAssertEqual(otherApp.credential(for: host), .missing)
    }

    func testSharedSignOutDoesNotReimportPrivateCopyEvenIfCleanupFailed() throws {
        for deletionStatus in [errSecSuccess, errSecNotAvailable] {
            let keychain = TestCredentialKeychain()
            let old = credential(host: .testGitboy, login: "Alice", token: "old")
            let current = credential(host: old.host, login: "Alice", token: "current")
            let account = ForgeAccountID(old)
            let source = keychain.store(accessGroup: "team.private")
            let shared = keychain.store(accessGroup: "team.shared")
            try source.save(old, for: account)
            try shared.save(current, for: account)
            keychain.privateDeleteStatus = deletionStatus

            let upgraded = keychain.store(accessGroup: "team.shared", legacyAccessGroup: "team.private")
            XCTAssertEqual(upgraded.credential(for: account), .found(current))
            try shared.remove(account)

            let reopened = keychain.store(accessGroup: "team.shared", legacyAccessGroup: "team.private")
            XCTAssertEqual(reopened.credential(for: account), .missing)
            XCTAssertTrue(reopened.allAccounts().isEmpty)
            XCTAssertEqual(source.credential(for: account), .missing)
        }
    }

    func testSharedUpgradePrefersCommittedPrivateAccountOverItsLegacyCopy() throws {
        let keychain = TestCredentialKeychain()
        let host = ForgeHost.testGitboy
        let current = credential(host: host, login: "Alice", token: "current")
        let account = ForgeAccountID(current)
        let source = keychain.store(accessGroup: "team.private")
        try keychain.seedLegacy(credential(host: host, login: "Alice", token: "old"), accessGroup: "team.private")
        keychain.privateDeleteStatus = errSecNotAvailable
        XCTAssertThrowsError(try source.save(current, for: account))
        XCTAssertTrue(keychain.containsLegacy(host, accessGroup: "team.private"))

        keychain.privateDeleteStatus = errSecSuccess
        let upgraded = keychain.store(accessGroup: "team.shared", legacyAccessGroup: "team.private")
        XCTAssertEqual(upgraded.credential(for: host), .found(current))
        XCTAssertEqual(keychain.store(accessGroup: "team.shared").credential(for: account), .found(current))
        XCTAssertFalse(keychain.containsLegacy(host, accessGroup: "team.private"))
    }

    func testDefaultDeletionRequiresBothKeychainListings() throws {
        let keychain = TestCredentialKeychain()
        let host = ForgeHost.testGitboy
        let source = keychain.store(accessGroup: "team.private")
        let shared = keychain.store(accessGroup: "team.shared")
        let alice = credential(host: host, login: "Alice", token: "one")
        let bob = credential(host: host, login: "Bob", token: "two")
        try source.save(alice, for: ForgeAccountID(alice))
        try shared.save(bob, for: ForgeAccountID(bob))
        try shared.setDefault(ForgeAccountID(bob))
        let upgraded = keychain.store(accessGroup: "team.shared", legacyAccessGroup: "team.private")
        for group in ["team.shared", "team.private"] {
            keychain.failNextListing = group
            XCTAssertThrowsError(try upgraded.accountStore.removeDefault(host))
            XCTAssertEqual(source.credential(for: host), .found(alice))
            XCTAssertEqual(shared.credential(for: host), .found(bob))
        }
    }

    func testSharedMigrationResumesAfterVerificationOrLegacyCleanupFailure() throws {
        for failVerification in [false, true] {
            let keychain = TestCredentialKeychain()
            let host = ForgeHost.testGitboy
            let saved = credential(host: host, login: "Alice", token: "legacy")
            let account = ForgeAccountID(saved)
            try keychain.seedLegacy(saved, accessGroup: "team.private")
            let otherApp = keychain.store(accessGroup: "team.shared")
            func reopen() -> ForgeKeychainCredentialStore {
                keychain.store(accessGroup: "team.shared", legacyAccessGroup: "team.private")
            }

            keychain.failSharedVerification = failVerification
            keychain.privateDeleteStatus = errSecNotAvailable
            let firstRead = reopen().credential(for: host)
            if failVerification {
                XCTAssertEqual(firstRead, .unavailable(errSecNotAvailable))
                XCTAssertEqual(keychain.legacyCredential(host, accessGroup: "team.private"), saved)
            } else {
                XCTAssertEqual(firstRead, .found(saved))
            }
            keychain.failSharedVerification = false
            XCTAssertEqual(otherApp.credential(for: account), .found(saved))
            if failVerification {
                XCTAssertEqual(reopen().credential(for: account), .found(saved))
            }
            XCTAssertNil(keychain.legacyCredential(host, accessGroup: "team.private"))
            try otherApp.remove(account)
            keychain.privateDeleteStatus = errSecSuccess
            XCTAssertEqual(reopen().credential(for: account), .missing)
            XCTAssertTrue(reopen().allAccounts().isEmpty)
        }
    }

    func testSharedSignOutPreservesAnotherAccountsPrivateLegacyItem() throws {
        let keychain = TestCredentialKeychain()
        let host = ForgeHost.testGitboy
        let alice = credential(host: host, login: "Alice", token: "one")
        let bob = credential(host: host, login: "Bob", token: "two")
        try keychain.seedLegacy(alice, accessGroup: "team.shared")
        try keychain.seedLegacy(bob, accessGroup: "team.private")
        let upgraded = keychain.store(accessGroup: "team.shared", legacyAccessGroup: "team.private")
        try upgraded.remove(ForgeAccountID(alice))
        XCTAssertFalse(keychain.containsLegacy(host, accessGroup: "team.shared"))
        XCTAssertEqual(keychain.legacyCredential(host, accessGroup: "team.private"), bob)
        XCTAssertEqual(upgraded.credential(for: host), .found(bob))
    }

    func testSharedMigrationKeepsAnotherAccountsPrivateHostItem() throws {
        let keychain = TestCredentialKeychain()
        let host = ForgeHost.testGitboy
        let alice = credential(host: host, login: "Alice", token: "one")
        let bob = credential(host: host, login: "Bob", token: "two")
        try keychain.seedLegacy(alice, accessGroup: "team.shared")
        try keychain.seedLegacy(bob, accessGroup: "team.private")
        let upgraded = keychain.store(accessGroup: "team.shared", legacyAccessGroup: "team.private")
        XCTAssertEqual(upgraded.credential(for: ForgeAccountID(alice)), .found(alice))
        XCTAssertEqual(upgraded.credential(for: ForgeAccountID(bob)), .found(bob))
        XCTAssertEqual(upgraded.accounts(on: host), [ForgeAccountID(alice), ForgeAccountID(bob)])
    }

    func testSharedKeychainMigratesAHostOnlyPrivateCredential() throws {
        let keychain = TestCredentialKeychain()
        let upgraded = keychain.store(accessGroup: "team.shared", legacyAccessGroup: "team.private")
        let otherApp = keychain.store(accessGroup: "team.shared")
        let saved = credential(host: .testGitboy, login: "Alice", token: "legacy")
        try keychain.seedLegacy(saved, accessGroup: "team.private")

        XCTAssertEqual(upgraded.allAccounts(), [ForgeAccountID(saved)])
        XCTAssertEqual(otherApp.credential(for: saved.host), .found(saved))
        XCTAssertFalse(keychain.containsLegacy(saved.host, accessGroup: "team.private"))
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
        let accessGroup: String?
    }

    private static let service = "com.example.forgekit.tests.accounts"
    private var items: [Key: [String: Any]] = [:]
    var concurrentWrite: Data?
    var failSharedVerification = false
    var failNextListing: String?
    var addStatus = errSecSuccess
    var privateDeleteStatus = errSecSuccess
    var legacyReadStatus = errSecSuccess
    var legacyDeleteStatus = errSecSuccess

    func store(accessibility: ForgeKeychainAccessibility = .afterFirstUnlockThisDeviceOnly,
               service: String = TestCredentialKeychain.service, accessGroup: String? = nil,
               legacyAccessGroup: String? = nil, legacyService: String? = nil) -> ForgeKeychainCredentialStore {
        ForgeKeychainCredentialStore(service: service, accessibility: accessibility, accessGroup: accessGroup,
                                     legacyAccessGroup: legacyAccessGroup, legacyService: legacyService, keychain: self)
    }

    func removeRevisions() {
        for key in Array(items.keys) { items[key]?[kSecAttrComment as String] = nil }
    }

    func seedLegacy(_ credential: ForgeCredential, accessGroup: String? = nil) throws {
        let key = Key(service: Self.service, account: credential.host.id, protected: accessGroup != nil,
                      accessGroup: accessGroup)
        items[key] = [
            kSecAttrAccount as String: key.account,
            kSecValueData as String: try JSONEncoder().encode(credential),
        ]
    }

    func seedDamagedLegacy(_ host: ForgeHost) {
        let key = Key(service: Self.service, account: host.id, protected: false, accessGroup: nil)
        items[key] = [kSecAttrAccount as String: key.account, kSecValueData as String: Data("broken".utf8)]
    }

    func legacyCredential(_ host: ForgeHost, accessGroup: String) -> ForgeCredential? {
        let key = Key(service: Self.service, account: host.id, protected: true, accessGroup: accessGroup)
        guard let data = items[key]?[kSecValueData as String] as? Data else { return nil }
        return try? JSONDecoder().decode(ForgeCredential.self, from: data)
    }

    func containsLegacy(_ host: ForgeHost, accessGroup: String? = nil) -> Bool {
        items[Key(service: Self.service, account: host.id, protected: accessGroup != nil,
                  accessGroup: accessGroup)] != nil
    }

    func accessibility(_ account: String) -> String? {
        items[Key(service: Self.service, account: account, protected: true,
                  accessGroup: nil)]?[kSecAttrAccessible as String] as? String
    }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, Any?) {
        if let key = key(in: query) {
            if !key.protected, legacyReadStatus != errSecSuccess { return (legacyReadStatus, nil) }
            guard let item = items[key] else { return (errSecItemNotFound, nil) }
            if failSharedVerification, key.accessGroup == "team.shared", key.account.contains("|") {
                return (errSecNotAvailable, nil)
            }
            return (errSecSuccess, item[kSecValueData as String])
        }
        if let group = failNextListing, query[kSecAttrAccessGroup as String] as? String == group {
            failNextListing = nil
            return (errSecNotAvailable, nil)
        }
        let rows = items.filter { key, _ in
            key.service == query[kSecAttrService as String] as? String
                && key.protected == usesProtection(query)
                && (query[kSecAttrAccessGroup as String] == nil || key.accessGroup == query[kSecAttrAccessGroup as String] as? String)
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

    private func matchesRevision(_ query: [String: Any]) -> Bool {
        guard let key = key(in: query) else { return false }
        if let concurrentWrite {
            items[key]?[kSecValueData as String] = concurrentWrite
            items[key]?[kSecAttrComment as String] = UUID().uuidString
            self.concurrentWrite = nil
        }
        guard let expected = query[kSecAttrComment as String] as? String else { return true }
        return items[key]?[kSecAttrComment as String] as? String == expected
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        guard matchesRevision(query) else { return errSecItemNotFound }
        guard let key = key(in: query), let previous = items[key] else { return errSecItemNotFound }
        items[key] = previous.merging(attributes) { _, new in new }
        return errSecSuccess
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        guard matchesRevision(query) else { return errSecItemNotFound }
        guard let key = key(in: query) else { return errSecParam }
        if key.accessGroup == "team.private", privateDeleteStatus != errSecSuccess { return privateDeleteStatus }
        if !key.protected, legacyDeleteStatus != errSecSuccess { return legacyDeleteStatus }
        return items.removeValue(forKey: key) == nil ? errSecItemNotFound : errSecSuccess
    }

    private func key(in attributes: [String: Any]) -> Key? {
        guard let service = attributes[kSecAttrService as String] as? String,
              let account = attributes[kSecAttrAccount as String] as? String else { return nil }
        return Key(service: service, account: account, protected: usesProtection(attributes),
                   accessGroup: attributes[kSecAttrAccessGroup as String] as? String)
    }

    private func usesProtection(_ attributes: [String: Any]) -> Bool {
        attributes[kSecUseDataProtectionKeychain as String] as? Bool == true
    }
}
#endif
