import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ForgeKit

final class SessionTests: XCTestCase {
    private static let redirect = "com.example.mobile:/return"

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private static var original: ForgeCredential {
        ForgeCredential(host: .testGitboy, token: "fixture-access-1",
                        user: ForgeUser(login: "octo", displayName: nil, avatarURL: nil),
                        scopes: ["read:user"], expiresAt: Date(timeIntervalSince1970: 1), source: .deviceFlow,
                        refreshToken: "fixture-grant-1", refreshExpiresAt: Date(timeIntervalSince1970: 4_100_000_000))
    }

    static func valid(_ seconds: TimeInterval = 600, rotated: Bool = false) -> ForgeCredential {
        ForgeCredential(host: .testGitboy, token: rotated ? "fixture-access-2" : original.token,
                        user: original.user, scopes: original.scopes, expiresAt: Date().addingTimeInterval(seconds),
                        source: .deviceFlow, refreshToken: rotated ? "fixture-grant-2" : original.refreshToken,
                        refreshExpiresAt: original.refreshExpiresAt)
    }

    static func client(store: (any ForgeCredentialStoring)? = nil) -> GitboyClient {
        GitboyClient(credential: original, store: store, session: StubURLProtocol.session())
    }

    static func browser(_ flow: GitboyDeviceFlow) async throws -> GitboyAuthorization {
        guard case .browser(let browser) = try await flow.startSignIn(redirectURI: redirect) else {
            throw ForgeError.invalidResponse
        }
        return browser
    }

    static func callback(state: String) throws -> URL {
        try XCTUnwrap(URL(string: "\(redirect)?code=example&state=\(state)"))
    }

    static func fields(_ index: Int) throws -> [String: String] {
        let body = try XCTUnwrap(StubURLProtocol.bodies.dropFirst(index).first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        return json.compactMapValues { $0 as? String }
    }

    func testPKCEAndSingleUseCallback() async throws {
        XCTAssertEqual(GitboyPKCE.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        try Fixture.stub("gitboy/oauth-authorize")
        try Fixture.stub("gitboy/oauth-code")
        let flow = GitboyDeviceFlow(host: .testGitboy, session: StubURLProtocol.session())
        do {
            _ = try await flow.startSignIn(redirectURI: "com.example.mobile://return")
            XCTFail("Accepted a callback with authority")
        } catch GitboyOAuthError.invalidRedirect {}
        let browser = try await Self.browser(flow)
        let fields = try Self.fields(0)
        let state = try XCTUnwrap(fields["state"])
        XCTAssertEqual(state.count, 43)
        XCTAssertTrue(fields["code_verifier"] == nil)
        XCTAssertEqual(fields["code_challenge_method"], "S256")
        XCTAssertEqual(fields["redirect_uri"], Self.redirect)
        let callback = try Self.callback(state: state)
        for url in [try Self.callback(state: "other"), try Self.callback(state: state + "&state=" + state),
                    try XCTUnwrap(URL(string: "com.example.other:/return?code=x&state=\(state)"))] {
            do {
                _ = try await browser.complete(callback: url)
                XCTFail("Accepted an invalid callback")
            } catch GitboyOAuthError.invalidCallback {}
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        let credential = try await browser.complete(callback: callback)
        XCTAssertNotNil(credential.refreshToken)
        let sent = try Self.fields(1)
        XCTAssertEqual(sent["grant_type"], "authorization_code")
        XCTAssertTrue(sent["code"] == "example")
        XCTAssertEqual(sent["redirect_uri"], Self.redirect)
        let verifier = try XCTUnwrap(sent["code_verifier"])
        XCTAssertEqual(verifier.count, 43)
        XCTAssertTrue(GitboyPKCE.challenge(verifier) == fields["code_challenge"])
        XCTAssertTrue(verifier != state)
        do {
            _ = try await browser.complete(callback: callback)
            XCTFail("Reused callback")
        } catch GitboyOAuthError.invalidCallback {}
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
        XCTAssertTrue(StubURLProtocol.headers.allSatisfy { $0["Authorization"] == nil })
    }

    func testDenialConsumesOnlyMatchingState() async throws {
        try Fixture.stub("gitboy/oauth-authorize")
        let browser = try await Self.browser(GitboyDeviceFlow(host: .testGitboy, session: StubURLProtocol.session()))
        let state = try XCTUnwrap(Self.fields(0)["state"])
        let denied = try XCTUnwrap(URL(string: "\(Self.redirect)?error=access_denied&state=\(state)"))
        do {
            _ = try await browser.complete(callback: denied)
            XCTFail("Expected denial")
        } catch GitboyOAuthError.accessDenied {}
        do {
            _ = try await browser.complete(callback: Self.callback(state: state))
            XCTFail("Reused a denied sign-in")
        } catch GitboyOAuthError.invalidCallback {}
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testEarlyWarningAndNonRenewableCredential() async throws {
        let expiry = Date().addingTimeInterval(45)
        let credential = ForgeCredential(host: .testGitboy, token: "sample", user: nil, scopes: [],
                                         expiresAt: expiry, source: .pastedToken)
        XCTAssertFalse(credential.expiresSoon(at: expiry.addingTimeInterval(-61)))
        XCTAssertTrue(credential.expiresSoon(at: expiry.addingTimeInterval(-60)))
        XCTAssertTrue(credential.isExpired(at: expiry))
        let warning = expectation(description: "One expiry warning")
        warning.assertForOverFulfill = true
        let client = GitboyClient(credential: credential, session: StubURLProtocol.session()) { date in
            XCTAssertEqual(date, expiry)
            warning.fulfill()
        }
        _ = try await client.currentCredential()
        _ = try await client.currentCredential()
        await fulfillment(of: [warning], timeout: 2)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testOldServerAndOldSavedCredential() async throws {
        StubURLProtocol.stub("auth/oauth/authorize", status: 404)
        try Fixture.stub("gitboy/device-code")
        try Fixture.stub("gitboy/device-token")
        let flow = GitboyDeviceFlow(host: .testGitboy, session: StubURLProtocol.session())
        guard case .device(let code) = try await flow.startSignIn(redirectURI: Self.redirect),
              case .authorized(let credential) = try await flow.poll(deviceCode: code.deviceCode) else {
            return XCTFail("Expected device sign-in")
        }
        XCTAssertTrue(StubURLProtocol.bodies[1].contains("renewable"))
        XCTAssertNil(credential.refreshToken)
        let old = """
        {"host":{"kind":"gitboy","domain":"gitboy.example.com"},"source":"deviceFlow","token":"sample","scopes":[]}
        """
        let saved = try JSONDecoder().decode(ForgeCredential.self, from: Data(old.utf8))
        XCTAssertFalse(saved.expiresSoon())
        XCTAssertNil(saved.refreshToken)
        XCTAssertNil(saved.refreshInProgress)
        XCTAssertFalse(String(reflecting: Self.original).contains("fixture-"))
    }

    func testConcurrentReadsSaveOneRotationAndKeepDefault() async throws {
        let store = ForgeInMemoryCredentialStore()
        let account = ForgeAccountID(Self.original)
        try store.save(Self.original, for: account)
        let other = ForgeCredential(host: .testGitboy, token: "other",
                                    user: ForgeUser(login: "other", displayName: nil, avatarURL: nil),
                                    scopes: [], expiresAt: nil, source: .pastedToken)
        try store.save(other, for: ForgeAccountID(other))
        try Fixture.stub("gitboy/oauth-refresh")
        try Fixture.stub("gitboy/user")
        let client = Self.client(store: store)
        async let first = client.currentUser()
        async let second = client.currentUser()
        _ = try await (first, second)
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["POST", "GET", "GET"])
        XCTAssertNil(StubURLProtocol.headers[0]["Authorization"])
        XCTAssertTrue(StubURLProtocol.headers.dropFirst().allSatisfy { $0["Authorization"] == "Bearer fixture-access-2" })
        let fields = try Self.fields(0)
        XCTAssertEqual(Set(fields.keys), ["grant_type", "refresh_token"])
        XCTAssertTrue(fields["refresh_token"] == Self.original.refreshToken)
        guard case .found(let rotated) = store.credential(for: account) else { return XCTFail("Missing rotation") }
        XCTAssertTrue(rotated.refreshToken == "fixture-grant-2")
        XCTAssertNil(rotated.refreshInProgress)
        XCTAssertEqual(store.credential(for: account.host), .found(other))
    }

    func testNextLifetimeUsesOnlyTheRotatedGrant() async throws {
        let first = try Fixture.load("gitboy/oauth-refresh")
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: first.data) as? [String: Any])
        body["expires_in"] = 45
        body["expires_at"] = ISO8601DateFormatter().string(from: Date().addingTimeInterval(45))
        let nearExpiry = try JSONSerialization.data(withJSONObject: body)
        StubURLProtocol.stub("auth/oauth/token", status: 200, body: String(decoding: nearExpiry, as: UTF8.self))
        body["access_token"] = "fixture-access-3"
        body["refresh_token"] = "fixture-grant-3"
        body["expires_in"] = 3600
        body["expires_at"] = "2099-01-01T03:00:00Z"
        let later = try JSONSerialization.data(withJSONObject: body)
        StubURLProtocol.stub("auth/oauth/token", status: 200, body: String(decoding: later, as: UTF8.self))
        let client = Self.client()
        _ = try await client.currentCredential()
        let latest = try await client.currentCredential()
        XCTAssertTrue(latest.refreshToken == "fixture-grant-3")
        XCTAssertTrue(try Self.fields(0)["refresh_token"] == "fixture-grant-1")
        XCTAssertTrue(try Self.fields(1)["refresh_token"] == "fixture-grant-2")
    }

    func testOfflineKeepsAccountAndRefusalRemovesIt() async throws {
        let store = ForgeInMemoryCredentialStore()
        let account = ForgeAccountID(Self.original)
        try store.save(Self.original, for: account)
        StubURLProtocol.fail("POST /api/v1/auth/oauth/token", with: .notConnectedToInternet)
        try Fixture.stub("gitboy/oauth-invalid-grant")
        let client = Self.client(store: store)
        do {
            _ = try await client.currentUser()
            XCTFail("Expected offline failure")
        } catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
        XCTAssertEqual(store.credential(for: account), .found(Self.original))
        do {
            _ = try await client.currentUser()
            XCTFail("Expected refusal")
        } catch ForgeSessionError.refreshRefused {}
        XCTAssertEqual(store.credential(for: account), .missing)
        do {
            _ = try await client.currentUser()
            XCTFail("Expected sign-out")
        } catch ForgeError.notSignedIn {}
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
    }

    func testMissingCheckoutNeverSendsAndLostResponseRetriesAfterDelay() async throws {
        let store = ForgeInMemoryCredentialStore()
        let client = Self.client(store: store)
        do {
            _ = try await client.currentCredential()
            XCTFail("Expected a storage failure")
        } catch ForgeSessionError.storage {}
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        try store.save(Self.original, for: ForgeAccountID(Self.original))
        StubURLProtocol.fail("POST /api/v1/auth/oauth/token", with: .networkConnectionLost)
        try Fixture.stub("gitboy/oauth-refresh")
        do {
            _ = try await client.currentCredential()
            XCTFail("Expected transport failure")
        } catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        guard case .found(let marker) = store.credential(for: ForgeAccountID(Self.original)) else {
            return XCTFail("Lost the saved grant")
        }
        XCTAssertTrue(marker.refreshToken == Self.original.refreshToken)
        XCTAssertNotNil(marker.refreshStartedAt)
        let clock = ContinuousClock()
        let start = clock.now
        let recovered = try await client.currentCredential()
        XCTAssertGreaterThanOrEqual(start.duration(to: clock.now), .seconds(2))
        XCTAssertTrue(recovered.refreshToken == "fixture-grant-2")
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
    }

    func testFailedSaveUsesNewAccessAndRetriesOnlyStorage() async throws {
        let store = FailingStore()
        try store.save(Self.original)
        try Fixture.stub("gitboy/oauth-refresh")
        try Fixture.stub("gitboy/user")
        let client = Self.client(store: store)
        _ = try await client.currentUser()
        XCTAssertTrue(StubURLProtocol.headers.last?["Authorization"] == "Bearer fixture-access-2")
        guard case .found(let marker) = store.read(.testGitboy) else { return XCTFail("Missing marker") }
        XCTAssertTrue(marker.refreshToken == Self.original.refreshToken)
        let restored = try JSONDecoder().decode(ForgeCredential.self, from: JSONEncoder().encode(marker))
        XCTAssertEqual(restored, marker)
        let saved = try await client.currentCredential()
        XCTAssertTrue(saved.refreshToken == "fixture-grant-2")
        XCTAssertEqual(store.read(.testGitboy), .found(saved))
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["POST", "GET"])
    }

    func testRestartAndUnverifiedCheckoutRecoverTheGrant() async throws {
        let store = FailingStore()
        try store.save(Self.original)
        store.failVerification()
        let client = Self.client(store: store)
        try Fixture.stub("gitboy/oauth-refresh")
        do {
            _ = try await client.currentCredential()
            XCTFail("Expected failed checkout verification")
        } catch ForgeSessionError.storage {}
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        let result = try await client.currentCredential()
        XCTAssertTrue(result.token == "fixture-access-2")
        XCTAssertEqual(StubURLProtocol.requests.count, 1)

        let stale = Self.original.checkingOutGrant(owner: UUID(), at: Date().addingTimeInterval(-31))
        let restored = try JSONDecoder().decode(ForgeCredential.self, from: JSONEncoder().encode(stale))
        try store.save(restored)
        let restart = GitboyClient(credential: restored, store: store, session: StubURLProtocol.session())
        let rotated = try await restart.currentCredential()
        XCTAssertTrue(rotated.refreshToken == "fixture-grant-2")
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
    }

    func testForeignWriterAndStaleRefusalUseTheSavedPair() async throws {
        let storage = ForgeInMemoryCredentialStore()
        let account = ForgeAccountID(Self.original)
        let newer = Self.valid(rotated: true)
        try storage.save(newer, for: account)
        let adopted = try await Self.client(store: storage).currentCredential()
        XCTAssertEqual(adopted, newer)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)

        let marker = Self.original.checkingOutGrant(owner: UUID())
        try storage.save(marker, for: account)
        let writer = Task {
            try await Task.sleep(for: .milliseconds(100))
            try storage.replace(marker, with: newer)
        }
        let waited = try await Self.client(store: storage).currentCredential()
        try await writer.value
        XCTAssertEqual(waited, newer)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)

        try storage.save(Self.original, for: account)
        let refusal = try Fixture.load("gitboy/oauth-invalid-grant")
        StubURLProtocol.stub("auth/oauth/token", status: 400, body: String(decoding: try refusal.data, as: UTF8.self),
                             beforeResponse: { try? storage.save(newer, for: account) })
        let recovered = try await Self.client(store: storage).currentCredential()
        XCTAssertEqual(recovered, newer)
        XCTAssertEqual(storage.credential(for: account), .found(newer))
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testValidBearerSurvivesOfflineAndLockedStorage() async throws {
        let credential = Self.valid(45)
        let store = FailingStore()
        try store.save(credential)
        store.lockNextRead()
        let client = GitboyClient(credential: credential, store: store, session: StubURLProtocol.session())
        try Fixture.stub("gitboy/user")
        StubURLProtocol.fail("POST /api/v1/auth/oauth/token", with: .notConnectedToInternet)
        try Fixture.stub("gitboy/oauth-refresh")
        _ = try await client.currentUser()
        _ = try await client.currentUser()
        _ = try await client.currentUser()
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["GET", "POST", "GET", "POST", "GET"])
        let headers = StubURLProtocol.headers.compactMap { $0["Authorization"] }
        XCTAssertTrue(headers == ["Bearer fixture-access-1", "Bearer fixture-access-1", "Bearer fixture-access-2"])
    }

    func testGatewayFailureRetainsGrantAndDefersAnotherAttempt() async throws {
        let original = Self.valid(45)
        let store = ForgeInMemoryCredentialStore()
        let account = ForgeAccountID(original)
        try store.save(original, for: account)
        let client = GitboyClient(credential: original, store: store, session: StubURLProtocol.session())
        StubURLProtocol.stub("auth/oauth/token", status: 502)
        for _ in 0..<2 {
            let result = try await client.currentCredential()
            XCTAssertTrue(result.token == original.token)
        }
        guard case .found(let marker) = store.credential(for: account) else { return XCTFail("Missing grant") }
        XCTAssertTrue(marker.refreshToken == original.refreshToken)
        XCTAssertNotNil(marker.refreshInProgress)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testCertificateFailureKeepsTheGrantForRepair() async throws {
        let store = ForgeInMemoryCredentialStore()
        try store.save(Self.original, for: ForgeAccountID(Self.original))
        let client = Self.client(store: store)
        StubURLProtocol.fail("POST /api/v1/auth/oauth/token", with: .serverCertificateHasBadDate)
        try Fixture.stub("gitboy/oauth-refresh")
        do {
            _ = try await client.currentCredential()
            XCTFail("Expected certificate failure")
        } catch let error as URLError { XCTAssertEqual(error.code, .serverCertificateHasBadDate) }
        XCTAssertEqual(store.credential(for: ForgeAccountID(Self.original)), .found(Self.original))
        let result = try await client.currentCredential()
        XCTAssertTrue(result.token == "fixture-access-2")
    }

    func testDeviceOptInAndRelativeLifetime() async throws {
        try Fixture.stub("gitboy/device-code")
        try Fixture.stub("gitboy/device-renewable")
        let flow = GitboyDeviceFlow(host: .testGitboy, session: StubURLProtocol.session())
        _ = try await flow.requestCode()
        let code = try await flow.requestCode(renewable: true)
        XCTAssertFalse(StubURLProtocol.bodies[0].contains("renewable"))
        XCTAssertTrue(StubURLProtocol.bodies[1].contains("renewable"))
        guard case .authorized(let credential) = try await flow.poll(deviceCode: code.deviceCode) else {
            return XCTFail("Expected authorization")
        }
        XCTAssertEqual(try XCTUnwrap(credential.expiresAt).timeIntervalSinceNow, 3600, accuracy: 5)
        XCTAssertEqual(credential.serverExpiresAt, ISO8601Dates.parse("2099-01-01T01:00:00Z"))
    }

    func testOneRetryOn401AndNoneOnSecondRefusal() async throws {
        let client = GitboyClient(credential: Self.valid(), session: StubURLProtocol.session())
        try Fixture.stub("gitboy/oauth-refresh")
        StubURLProtocol.stub("/user", status: 401)
        do {
            _ = try await client.currentUser()
            XCTFail("Expected the second refusal")
        } catch ForgeError.unauthorized {}
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["GET", "POST", "GET"])
        XCTAssertTrue(StubURLProtocol.headers.last?["Authorization"] == "Bearer fixture-access-2")
    }

    func testMissingRefreshEndpointIsNotAMissingReadme() async throws {
        let repo = ForgeRepo(host: .testGitboy, owner: "octo", name: "app", description: nil, isPrivate: false,
                             defaultBranch: "main", isArchived: false, updatedAt: nil, webURL: ForgeHost.testGitboy.webBase)
        StubURLProtocol.stub("auth/oauth/token", status: 404)
        do {
            _ = try await Self.client().readme(in: repo, ref: nil)
            XCTFail("Swallowed the missing authorization endpoint")
        } catch ForgeError.notFound {}
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }
}

private final class FailingStore: ForgeCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var fail = true
    private var unverified = false
    private var locked = false

    func lockNextRead() { lock.withLock { locked = true } }
    func failVerification() { lock.withLock { unverified = true } }
    private var value: ForgeCredential?

    func save(_ credential: ForgeCredential) throws {
        try lock.withLock {
            if fail && credential.refreshToken == "fixture-grant-2" {
                fail = false
                throw ForgeSessionError.storage
            }
            value = credential
            if unverified && credential.refreshInProgress != nil {
                unverified = false
                locked = true
                throw ForgeSessionError.storage
            }
        }
    }

    func read(_ host: ForgeHost) -> ForgeCredentialStore.ReadResult {
        lock.withLock {
            if locked {
                locked = false
                return .locked
            }
            return value.map(ForgeCredentialStore.ReadResult.found) ?? .missing
        }
    }

    func delete(_ host: ForgeHost) throws { lock.withLock { value = nil } }
    func storedHosts() -> [ForgeHost] { [.testGitboy] }
}
