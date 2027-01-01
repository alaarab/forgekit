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
        struct LegacyCredential: Decodable {
            enum Source: String, Decodable { case pastedToken, deviceFlow }
            let source: Source
        }
        let stored = try JSONEncoder().encode(credential)
        let legacy = try JSONDecoder().decode(LegacyCredential.self, from: stored)
        XCTAssertEqual(legacy.source, .deviceFlow)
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
            XCTFail("Expected a missing initial save")
        } catch ForgeError.notSignedIn {}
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

    func testStaleForeignCheckoutKeepsValidAccessUntilTheOwnerSaves() async throws {
        let store = ForgeInMemoryCredentialStore()
        let original = Self.valid(45)
        let account = ForgeAccountID(original)
        let marker = original.checkingOutGrant(owner: UUID(), at: Date().addingTimeInterval(-31))
        try store.save(marker, for: account)
        let client = GitboyClient(credential: original, store: store, session: StubURLProtocol.session())
        let usable = try await client.currentCredential()
        XCTAssertEqual(usable, marker)
        XCTAssertEqual(store.credential(for: account), .found(marker))
        let newer = Self.valid(rotated: true)
        try store.replace(marker, with: newer)
        let adopted = try await client.currentCredential()
        XCTAssertEqual(adopted, newer)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testRefusedGrantIsNotRepeatedAfterLockedVerification() async throws {
        let refusal = try Fixture.load("gitboy/oauth-invalid-grant").data
        for replaced in [false, true] {
            StubURLProtocol.reset()
            let store = FailingStore(failFirstRotation: false)
            let original = Self.valid(45)
            try store.save(original)
            StubURLProtocol.stub("auth/oauth/token", status: 400, body: String(decoding: refusal, as: UTF8.self),
                                 beforeResponse: { store.lockNextRead() })
            let client = GitboyClient(credential: original, store: store, session: StubURLProtocol.session())
            let usable = try await client.currentCredential()
            XCTAssertTrue(usable.token == original.token)
            if replaced {
                let newer = Self.valid(rotated: true)
                try store.save(newer)
                let adopted = try await client.currentCredential()
                XCTAssertEqual(adopted, newer)
            } else {
                do {
                    _ = try await client.currentCredential()
                    XCTFail("Reused the refused grant")
                } catch ForgeSessionError.refreshRefused {}
                XCTAssertEqual(store.read(.testGitboy), .missing)
            }
            XCTAssertEqual(StubURLProtocol.requests.count, 1)
        }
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
        XCTAssertTrue(credential.refreshToken == "fixture-grant-1")
        StubURLProtocol.stub("GET /api/v1/user", status: 401)
        try Fixture.stub("gitboy/user")
        try Fixture.stub("gitboy/oauth-refresh")
        let client = GitboyClient(credential: credential, session: StubURLProtocol.session())
        _ = try await client.currentUser()
        XCTAssertTrue(try Self.fields(4)["refresh_token"] == credential.refreshToken)
        let renewed = try await client.currentCredential()
        XCTAssertTrue(renewed.refreshToken == "fixture-grant-2")
        XCTAssertTrue(StubURLProtocol.headers.last?["Authorization"] == "Bearer fixture-access-2")
    }

    func testExchangeHasOneDeadlineEvenAfterReceivingBytes() async throws {
        XCTAssertEqual(GitboyTransport.exchangeTimeout, .seconds(20))
        StubURLProtocol.stub("auth/oauth/token", status: 200, body: "{", completes: false)
        let transport = GitboyTransport(host: .testGitboy, session: StubURLProtocol.session())
        do {
            let deadline = ContinuousClock().now.advanced(by: .milliseconds(200))
            _ = try await transport.exchange([:], source: .deviceFlow, deadline: deadline)
            XCTFail("Accepted an incomplete response")
        } catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testCancelledWaiterReturnsBeforeSharedExchangeFinishes() async throws {
        let started = expectation(description: "Exchange started")
        let cancelled = expectation(description: "Waiter returned")
        let release = DispatchSemaphore(value: 0)
        let body = try Fixture.load("gitboy/oauth-refresh").data
        StubURLProtocol.stub("auth/oauth/token", status: 200, body: String(decoding: body, as: UTF8.self),
                             beforeResponse: {
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 4), .success, "Timed out waiting to finish exchange")
        })
        let store = ForgeInMemoryCredentialStore()
        try store.save(Self.original, for: ForgeAccountID(Self.original))
        let client = Self.client(store: store)
        let waiter = Task {
            do {
                _ = try await client.currentCredential()
                XCTFail("Cancelled waiter received a credential")
            } catch is CancellationError { cancelled.fulfill() }
            catch { XCTFail("Unexpected cancellation error") }
        }
        await fulfillment(of: [started], timeout: 2)
        async let other = client.currentCredential()
        waiter.cancel()
        await fulfillment(of: [cancelled], timeout: 1)
        release.signal()
        let result = try await other
        XCTAssertTrue(result.refreshToken == "fixture-grant-2")
        XCTAssertEqual(store.credential(for: ForgeAccountID(result)), .found(result))
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testStreamCheckRetriesPendingSaveWithoutSpendingTheOldGrant() async throws {
        let store = FailingStore()
        try store.save(Self.original)
        try Fixture.stub("gitboy/oauth-refresh")
        let client = Self.client(store: store)
        let bearer = try await client.authorization()
        let token = try await bearer.resolve()
        let changed = try await client.rotated(bearer, since: token)
        XCTAssertFalse(changed)
        guard case .found(let saved) = store.read(.testGitboy) else { return XCTFail("Missing renewal") }
        XCTAssertTrue(saved.token == token && saved.refreshToken == "fixture-grant-2")
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testStreamCheckWaitsForAnExternalRotationEvenWithFreshCache() async throws {
        let store = ForgeInMemoryCredentialStore()
        let original = Self.valid()
        let account = ForgeAccountID(original)
        try store.save(original, for: account)
        let client = GitboyClient(credential: original, store: store, session: StubURLProtocol.session())
        let bearer = try await client.authorization()
        let token = try await bearer.resolve()
        let marker = original.checkingOutGrant(owner: UUID())
        try store.replace(original, with: marker)
        let newer = Self.valid(rotated: true)
        let writer = Task {
            try await Task.sleep(for: .milliseconds(100))
            try store.replace(marker, with: newer)
        }
        let changed = try await client.rotated(bearer, since: token)
        try await writer.value
        XCTAssertTrue(changed)
        let current = try await bearer.resolve()
        XCTAssertTrue(current == newer.token)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testIdleStreamCheckRenewsExpiredBearer() async throws {
        try Fixture.stub("gitboy/oauth-refresh")
        let client = Self.client()
        let bearer = try await client.authorization()
        let changed = try await client.rotated(bearer, since: Self.original.token)
        XCTAssertTrue(changed)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testFreshCacheObservesReplacementAndPermanentRemoval() async throws {
        let store = ForgeInMemoryCredentialStore()
        let first = Self.valid()
        let account = ForgeAccountID(first)
        let client = GitboyClient(credential: first, store: store, session: StubURLProtocol.session())
        do {
            _ = try await client.currentCredential()
            XCTFail("Used a credential before its initial save")
        } catch ForgeError.notSignedIn {}
        try store.save(first, for: account)
        let initial = try await client.currentCredential()
        XCTAssertEqual(initial, first)
        let next = Self.valid(rotated: true)
        try store.save(next, for: account)
        let result = try await client.currentCredential()
        XCTAssertEqual(result, next)
        try store.remove(account)
        for _ in 0..<2 {
            do {
                _ = try await client.currentCredential()
                XCTFail("Reused a signed-out session")
            } catch ForgeError.notSignedIn {}
            try store.save(first, for: account)
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testFailedRenewalUsesCompetingSignInForPendingRequest() async throws {
        try await assertCompetingSignIn(status: 500, body: "{}")
    }

    func testUnusableRenewalUsesCompetingSignInForPendingRequest() async throws {
        try await assertCompetingSignIn(body: "{}")
    }

    func testReusedRefreshTokenUsesCompetingSignInForPendingRequest() async throws {
        let data = try Fixture.load("gitboy/oauth-refresh").data
        let body = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "fixture-grant-2", with: "fixture-grant-1")
        try await assertCompetingSignIn(body: body)
    }

    func testMalformedRenewalUsesCompetingSignInForPendingRequest() async throws {
        try await assertCompetingSignIn(body: "{")
    }

    private func assertCompetingSignIn(status: Int = 200, body: String) async throws {
        let original = Self.valid(45)
        let newer = ForgeCredential(host: .testGitboy, token: "second", user: original.user,
                                    scopes: original.scopes, expiresAt: nil, source: .pastedToken)
        let store = ForgeInMemoryCredentialStore()
        let account = ForgeAccountID(original)
        try store.save(original, for: account)
        StubURLProtocol.stub("auth/oauth/token", status: status, body: body,
                             beforeResponse: { try? store.save(newer, for: account) })
        try Fixture.stub("gitboy/user")
        let client = GitboyClient(credential: original, store: store, session: StubURLProtocol.session())
        _ = try await client.currentUser()
        XCTAssertEqual(StubURLProtocol.headers.last?["Authorization"], "Bearer second")
        XCTAssertEqual(store.credential(for: account), .found(newer))
    }

    func testSuccessfulRenewalUsesCompetingSignInForPendingRequest() async throws {
        let store = ForgeInMemoryCredentialStore()
        let account = ForgeAccountID(Self.original)
        let newer = ForgeCredential(host: .testGitboy, token: "second", user: Self.original.user,
                                    scopes: Self.original.scopes, expiresAt: nil, source: .pastedToken)
        try store.save(Self.original, for: account)
        let data = try Fixture.load("gitboy/oauth-refresh").data
        StubURLProtocol.stub("auth/oauth/token", status: 200, body: String(decoding: data, as: UTF8.self),
                             beforeResponse: { try? store.save(newer, for: account) })
        try Fixture.stub("gitboy/user")
        let client = Self.client(store: store)
        _ = try await client.currentUser()
        XCTAssertEqual(StubURLProtocol.headers.last?["Authorization"], "Bearer second")
        XCTAssertEqual(store.credential(for: account), .found(newer))
        let current = try await client.currentCredential()
        XCTAssertEqual(current, newer)
    }

    func testRemovalDuringRenewalDoesNotResurrectTheAccount() async throws {
        let store = ForgeInMemoryCredentialStore()
        let account = ForgeAccountID(Self.original)
        try store.save(Self.original, for: account)
        let data = try Fixture.load("gitboy/oauth-refresh").data
        StubURLProtocol.stub("auth/oauth/token", status: 200, body: String(decoding: data, as: UTF8.self),
                             beforeResponse: { try? store.remove(account) })
        let client = Self.client(store: store)
        do {
            _ = try await client.currentCredential()
            XCTFail("Returned a token after sign-out")
        } catch ForgeError.notSignedIn {}
        XCTAssertEqual(store.credential(for: account), .missing)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testCachedReadsAreThrottledBut401ChecksTheStoreAgain() async throws {
        let first = Self.valid()
        let store = FailingStore()
        try store.save(first)
        let client = GitboyClient(credential: first, store: store, session: StubURLProtocol.session())
        let bearer = try await client.authorization()
        _ = try await bearer.resolve()
        _ = try await bearer.resolve()
        XCTAssertEqual(store.readCount, 1)
        store.lockNextRead()
        do {
            _ = try await bearer.resolve(rejected: first.token)
            XCTFail("Ignored the forced store check")
        } catch ForgeSessionError.storage {}
        let token = try await bearer.resolve()
        XCTAssertTrue(token == first.token)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testAdoptedExpiredCredentialIsRenewedBeforeReturning() async throws {
        let store = ForgeInMemoryCredentialStore()
        let stale = Self.valid(-5, rotated: true)
        let account = ForgeAccountID(stale)
        let expired = Self.original
        let refusal = try Fixture.load("gitboy/oauth-invalid-grant").data
        for refused in [true, false] {
            try store.save(refused ? stale : expired, for: account)
            if refused {
                StubURLProtocol.stub("POST /api/v1/auth/oauth/token", status: 400,
                                     body: String(decoding: refusal, as: UTF8.self),
                                     beforeResponse: { try? store.save(expired, for: account) })
            }
            try Fixture.stub("gitboy/oauth-refresh")
            let client = GitboyClient(credential: stale, store: store, session: StubURLProtocol.session())
            let result = try await client.currentCredential()
            XCTAssertFalse(result.isExpired())
            XCTAssertEqual(store.credential(for: account), .found(result))
            XCTAssertTrue(try Self.fields(refused ? 1 : 2)["refresh_token"] == expired.refreshToken)
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 3)
    }

    func testAccountChangeDiscardsSuccessfulInitialAndRetriedResponses() async throws {
        for retry in [false, true] {
            let session = StubURLProtocol.session()
            let client = retry ? GitboyClient(credential: Self.valid(), session: session)
                               : GitboyClient(host: .testGitboy, token: "sample", session: session)
            if retry { try Fixture.stub("gitboy/oauth-refresh") }
            let transport = GitboyTransport(host: .testGitboy, session: session)
            let request = URLRequest(url: ForgeHost.testGitboy.apiBase)
            let bearer = try await client.authorization()
            do {
                _ = try await transport.perform(request, bearer: bearer) { sent in
                    let refused = retry && sent.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-access-1"
                    if !refused { await client.setToken("replacement") }
                    let response = try XCTUnwrap(HTTPURLResponse(url: ForgeHost.testGitboy.apiBase,
                        statusCode: refused ? 401 : 200, httpVersion: nil, headerFields: nil))
                    return (Data(), response)
                }
                XCTFail("Returned the previous account's response")
            } catch ForgeError.notSignedIn {}
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testPlainTokenHasANonRenewableCredential() async throws {
        try Fixture.stub("gitboy/user")
        let client = GitboyClient(host: .testGitboy, token: "sample", session: StubURLProtocol.session())
        _ = try await client.currentUser()
        let result = try await client.currentCredential()
        XCTAssertTrue(result.token == "sample")
        XCTAssertEqual(result.host, .testGitboy)
        XCTAssertEqual(result.source, .pastedToken)
        XCTAssertNil(result.expiresAt)
        XCTAssertNil(result.refreshToken)
    }

    func testOptionalCommentsPropagateGatewayFailureDuringRenewal() async throws {
        let repo = ForgeRepo(host: .testGitboy, owner: "octo", name: "app", description: nil, isPrivate: false,
                             defaultBranch: "main", isArchived: false, updatedAt: nil, webURL: ForgeHost.testGitboy.webBase)
        try Fixture.stub("gitboy/issue")
        StubURLProtocol.stub("/comments", status: 401)
        StubURLProtocol.stub("auth/oauth/token", status: 502)
        let client = GitboyClient(credential: Self.valid(), session: StubURLProtocol.session())
        do {
            _ = try await client.issue(in: repo, number: 12)
            XCTFail("Swallowed a renewal failure")
        } catch ForgeError.server(let status, _) { XCTAssertEqual(status, 502) }
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["GET", "GET", "POST"])
    }

    func testRefusedRenewalWhileReadingReviewsEndsThePullRequest() async throws {
        let repo = ForgeRepo(host: .testGitboy, owner: "octo", name: "app", description: nil, isPrivate: false,
                             defaultBranch: "main", isArchived: false, updatedAt: nil, webURL: ForgeHost.testGitboy.webBase)
        StubURLProtocol.stub("/pulls/7/reviews", status: 401)
        StubURLProtocol.stub("/pulls/7", status: 200, body: #"""
        {"number":7,"title":"Change","state":"open","head_branch":"topic","base_branch":"main",
         "author_username":"octo","updated_at":"2026-07-01T00:00:00Z",
         "reviews":[]}
        """#)
        try Fixture.stub("gitboy/oauth-invalid-grant")
        let client = GitboyClient(credential: Self.valid(), session: StubURLProtocol.session())
        do {
            _ = try await client.pullRequest(in: repo, number: 7)
            XCTFail("Swallowed a refused renewal")
        } catch ForgeSessionError.refreshRefused {}
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["GET", "GET", "POST"])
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
    private var fail: Bool
    private var unverified = false
    private var locked = false
    private var reads = 0
    var readCount: Int { lock.withLock { reads } }

    init(failFirstRotation: Bool = true) { fail = failFirstRotation }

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
            reads += 1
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
