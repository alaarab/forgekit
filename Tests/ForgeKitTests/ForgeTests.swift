import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ForgeKit

/// Snapshot of one request a forge made. `StubURLProtocol` answers bodies but
/// keeps no headers, and the bearer token is one of the things under test.
final class ForgeHeaderRecorder: URLProtocol {
    struct Recorded: Equatable {
        let method: String
        let url: String
        let authorization: String?
        let accept: String?
        let contentType: String?
        let body: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var recordedRequests: [Recorded] = []
    nonisolated(unsafe) private static var status = 200
    nonisolated(unsafe) private static var responseBody = "{}"
    /// Answers for the requests after the first, in order; the last one
    /// repeats once the queue runs out.
    nonisolated(unsafe) private static var queued: [(status: Int, body: String)] = []

    static func reset(status: Int = 200, body: String = "{}") {
        lock.lock(); defer { lock.unlock() }
        recordedRequests = []
        queued = []
        self.status = status
        self.responseBody = body
    }

    static func queue(status: Int, body: String) {
        lock.lock(); defer { lock.unlock() }
        queued.append((status, body))
    }

    static var requests: [Recorded] {
        lock.lock(); defer { lock.unlock() }
        return recordedRequests
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ForgeHeaderRecorder.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.recordedRequests.append(Recorded(
            method: request.httpMethod ?? "GET",
            url: request.url?.absoluteString ?? "",
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            accept: request.value(forHTTPHeaderField: "Accept"),
            contentType: request.value(forHTTPHeaderField: "Content-Type"),
            body: Self.bodyText(request)))
        let status = Self.status
        let payload = Self.responseBody
        if !Self.queued.isEmpty {
            let next = Self.queued.removeFirst()
            Self.status = next.status
            Self.responseBody = next.body
        }
        Self.lock.unlock()

        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status,
                                             httpVersion: "HTTP/1.1", headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func bodyText(_ request: URLRequest) -> String {
        if let body = request.httpBody { return String(decoding: body, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return String(decoding: data, as: UTF8.self)
    }
}

private func queryItems(in url: String) throws -> [URLQueryItem] {
    let components = try XCTUnwrap(URLComponents(string: url))
    return components.queryItems ?? []
}

// MARK: - Hosts

final class ForgeHostTests: XCTestCase {
    func testGitboyHostNormalizationAcceptsPlainAndPastedAddresses() throws {
        XCTAssertEqual(try ForgeHost.gitboy(domain: "gitboy.example.com").domain, "gitboy.example.com")
        XCTAssertEqual(try ForgeHost.gitboy(domain: " https://GitBoy.example.com/ ").domain, "gitboy.example.com")
        XCTAssertEqual(try ForgeHost.gitboy(domain: "https://gitboy.example.com").domain, "gitboy.example.com")
        XCTAssertEqual(try ForgeHost.gitboy(domain: "git.example.com:8443").domain, "git.example.com:8443")

        let pasted = try ForgeHost.gitboy(domain: " https://GitBoy.example.com/ ")
        XCTAssertEqual(pasted.kind, .gitboy)
        XCTAssertEqual(pasted.id, "gitboy:gitboy.example.com")
    }

    func testGitboyHostNormalizationRejectsAnythingButAHost() {
        for input in ["", "http://gitboy.example.com", "gitboy.example.com/x", "a@gitboy.example.com", "git boy.dev",
                      "gitboy.example.com?x=1", "gitboy.example.com#top", "gitboy.example.com:0", "gitboy.example.com:70000"] {
            XCTAssertThrowsError(try ForgeHost.gitboy(domain: input), input) { error in
                XCTAssertEqual(error as? ForgeError, .invalidHost, input)
            }
        }
    }

    func testKnownHostsExposeTheirBases() {
        XCTAssertEqual(ForgeHost.github.kind, .github)
        XCTAssertEqual(ForgeHost.github.domain, "github.com")
        XCTAssertEqual(ForgeHost.github.id, "github:github.com")
        XCTAssertEqual(ForgeHost.github.webBase.absoluteString, "https://github.com/")
        XCTAssertEqual(ForgeHost.github.apiBase.absoluteString, "https://api.github.com/")

        XCTAssertEqual(ForgeHost.testGitboy.kind, .gitboy)
        XCTAssertEqual(ForgeHost.testGitboy.webBase.absoluteString, "https://gitboy.example.com/")
        XCTAssertEqual(ForgeHost.testGitboy.apiBase.absoluteString, "https://gitboy.example.com/api/v1/")
    }

    func testHostWithPortKeepsItInBothBases() throws {
        let host = try ForgeHost.gitboy(domain: "git.example.com:8443")
        XCTAssertEqual(host.webBase.absoluteString, "https://git.example.com:8443/")
        XCTAssertEqual(host.apiBase.absoluteString, "https://git.example.com:8443/api/v1/")
    }

    /// `AgentSendLink` lives in the app and calls this directly, so its strict
    /// bare-host rule is public contract, not an implementation detail.
    func testBareHostValidationAcceptsOnlyAHostAndOptionalPort() {
        for input in ["git.example.com", "git.example.com:8443", "internal_host", "a-b.example.com"] {
            XCTAssertTrue(ForgeHost.isValidHost(input), input)
        }
        for input in ["", "https://git.example.com", "http://git.example.com",
                      "git.example.com/path", "git.example.com?x=1", "git.example.com#top",
                      "a@git.example.com", "git boy.example.com", "git.example.com:0",
                      "git.example.com:70000", "-git.example.com", "git-.example.com",
                      "git.example.com:http"] {
            XCTAssertFalse(ForgeHost.isValidHost(input), input)
        }
    }

    func testCapabilitiesDifferPerHost() {
        let gitboy = GitboyClient(host: .testGitboy, token: nil)
        XCTAssertTrue(gitboy.capabilities.isSuperset(of: [
            .issues, .pipelines, .liveLogs, .retryFailed, .runners, .pauseRunners,
            .pullRequests, .cancelJob, .playJob, .accountRunners,
            .pullComments, .pullDiffs, .agentSessions,
            .startRuns, .autoMerge, .updateBranch, .markReady,
        ]))
        XCTAssertFalse(gitboy.capabilities.contains(.rerunWholeRun))

        let github = GitHubForge(client: GitHubHTTPTransport(session: StubURLProtocol.session()))
        XCTAssertTrue(github.capabilities.isSuperset(of: [
            .issues, .pipelines, .rerunWholeRun, .retryFailed, .runners,
            .pullRequests, .pullComments, .pullDiffs,
            .startRuns, .autoMerge, .updateBranch, .markReady,
        ]))
        XCTAssertFalse(github.capabilities.contains(.liveLogs))
        XCTAssertFalse(github.capabilities.contains(.pauseRunners))
        // What a screen used to decide by asking which host it was on.
        for gitboyOnly: ForgeCapabilities in [.cancelJob, .playJob, .accountRunners, .agentSessions] {
            XCTAssertTrue(gitboy.capabilities.contains(gitboyOnly))
            XCTAssertFalse(github.capabilities.contains(gitboyOnly))
        }
        XCTAssertEqual(github.host, .github)
    }
}

// MARK: - Gitboy client

final class GitboyClientTests: XCTestCase {
    private func makeClient(token: String? = "test-token") -> GitboyClient {
        GitboyClient(host: .testGitboy, token: token, session: StubURLProtocol.session())
    }

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        ForgeHeaderRecorder.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        ForgeHeaderRecorder.reset()
        super.tearDown()
    }

    func testCurrentUserDecodesProfileAndAvatar() async throws {
        try Fixture.stub("gitboy/user")
        let user = try await makeClient().currentUser()
        XCTAssertEqual(user.login, "octo")
        XCTAssertEqual(user.displayName, "Octo Cat")
        XCTAssertEqual(user.avatarURL?.absoluteString, "https://gitboy.example.com/api/v1/users/octo/avatar")
        XCTAssertEqual(StubURLProtocol.requests.last?.url, "https://gitboy.example.com/api/v1/user")
    }

    func testRequestsCarryTheBearerTokenAndJSONAccept() async throws {
        ForgeHeaderRecorder.reset(status: 200, body: #"{"username":"octo"}"#)
        let client = GitboyClient(host: .testGitboy, token: "gb-secret",
                                  session: ForgeHeaderRecorder.session())
        _ = try await client.currentUser()

        let request = try XCTUnwrap(ForgeHeaderRecorder.requests.first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.authorization, "Bearer gb-secret")
        XCTAssertEqual(request.accept, "application/json")
        XCTAssertEqual(request.url, "https://gitboy.example.com/api/v1/user")
    }

    func testNoTokenIsNotSignedInAndSendsNothing() async {
        for token in [nil, ""] {
            do {
                _ = try await makeClient(token: token).currentUser()
                XCTFail("expected .notSignedIn for token \(String(describing: token))")
            } catch {
                XCTAssertEqual(error as? ForgeError, .notSignedIn)
            }
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    /// An explicit :443 is the same origin as no port at all. The request side
    /// drops 443 to nil, so a host configured as "name:443" must normalize it
    /// too, or every request to that host is refused before it is sent.
    func testAHostWithAnExplicit443StillReachesItsOwnOrigin() async throws {
        let host = try ForgeHost.gitboy(domain: "gitboy.example.com:443")
        XCTAssertTrue(GitboyRedirectPolicy.allows(
            URL(string: "https://gitboy.example.com/api/v1/user")!, host: host))
        XCTAssertTrue(GitboyRedirectPolicy.allows(
            URL(string: "https://gitboy.example.com:443/api/v1/user")!, host: host))
        XCTAssertFalse(GitboyRedirectPolicy.allows(
            URL(string: "https://gitboy.example.com:8443/api/v1/user")!, host: host),
            "Another port is another origin")
        XCTAssertFalse(GitboyRedirectPolicy.allows(
            URL(string: "https://other.example.com:443/api/v1/user")!, host: host))
        XCTAssertTrue(GitboyRedirectPolicy.allows(
            URL(string: "https://gitboy.example.com:443/api/v1/user")!, host: .testGitboy),
            "A :443 URL is the same origin as the host without a port")

        StubURLProtocol.stub("api/v1/user", status: 200, body: #"{"username":"octo"}"#)
        let client = GitboyClient(host: host, token: "gb-secret",
                                  session: StubURLProtocol.session())
        let user = try await client.currentUser()
        XCTAssertEqual(user.login, "octo")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com:443/api/v1/user")
    }

    func testInvalidateDropsTheTokenAndEveryLaterCall() async throws {
        StubURLProtocol.stub("api/v1/user", status: 200, body: #"{"username":"octo"}"#)
        let client = makeClient()
        _ = try await client.currentUser()
        XCTAssertEqual(StubURLProtocol.requests.count, 1)

        await client.invalidate()

        do {
            _ = try await client.currentUser()
            XCTFail("expected .notSignedIn after invalidate()")
        } catch {
            XCTAssertEqual(error as? ForgeError, .notSignedIn)
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1, "The refused call sends nothing")
    }

    func testReposMapsVisibilityActivityAndCursor() async throws {
        try Fixture.stub("gitboy/repos")

        let page = try await makeClient().repos(cursor: "cursor-1", query: "octo repos")
        XCTAssertEqual(page.next, "eyJhdCI6IjIwMjYtMDEtMzBUMDA6MDA6MDAuMDAwMDAwWiIsImlkIjoiMDAwMDAwMDAtMDAwMC00MDAwLTgwMDAtMDAwMDAwMDAwMDAzIn0")
        XCTAssertEqual(page.items.map(\.name), ["public-repo", "secret", "inner"])

        let publicRepo = page.items[0]
        XCTAssertEqual(publicRepo.host, .testGitboy)
        XCTAssertEqual(publicRepo.fullName, "octo/public-repo")
        XCTAssertFalse(publicRepo.isPrivate)
        XCTAssertEqual(publicRepo.description, "A repo")
        XCTAssertEqual(publicRepo.defaultBranch, "main")
        XCTAssertFalse(publicRepo.isArchived)
        XCTAssertEqual(publicRepo.webURL.absoluteString, "https://gitboy.example.com/octo/public-repo")
        XCTAssertEqual(publicRepo.updatedAt, try XCTUnwrap(ISO8601Dates.parse("2026-11-03T10:00:00.123Z")))

        // Non-public visibilities are private to the picker; a missing
        // pushed_at falls back to created_at.
        XCTAssertTrue(page.items[1].isPrivate)
        XCTAssertTrue(page.items[1].isArchived)
        XCTAssertEqual(page.items[1].defaultBranch, "trunk")
        XCTAssertEqual(page.items[1].updatedAt, ISO8601Dates.parse("2026-02-02T00:00:00Z"))
        XCTAssertTrue(page.items[2].isPrivate)
        XCTAssertEqual(page.items[2].updatedAt, ISO8601Dates.parse("2026-01-30T00:00:00.000000Z"))

        let items = try queryItems(in: try XCTUnwrap(StubURLProtocol.requests.last?.url))
        XCTAssertEqual(items.first { $0.name == "paginated" }?.value, "true")
        XCTAssertEqual(items.first { $0.name == "limit" }?.value, "50")
        XCTAssertEqual(items.first { $0.name == "cursor" }?.value, "cursor-1")
        XCTAssertEqual(items.first { $0.name == "query" }?.value, "octo repos")
    }

    func testReposWithoutCursorHasNoCursorItemAndNullCursorEndsPaging() async throws {
        StubURLProtocol.stub("api/v1/repos", status: 200, body: #"{"items":[],"next_cursor":null}"#)
        let page = try await makeClient().repos(cursor: nil, query: nil)
        XCTAssertNil(page.next)
        XCTAssertTrue(page.items.isEmpty)

        let items = try queryItems(in: try XCTUnwrap(StubURLProtocol.requests.last?.url))
        XCTAssertFalse(items.contains { $0.name == "cursor" })
        XCTAssertFalse(items.contains { $0.name == "query" })
    }

    func testErrorResponsesMapToForgeErrors() async {
        let cases: [(Int, String, ForgeError)] = [
            (401, #"{"error":"Bad credentials"}"#, .unauthorized("Bad credentials")),
            (403, #"{"error":"Token requires read:issue"}"#, .missingScope("read:issue")),
            (403, #"{"error":"Forbidden"}"#, .unauthorized("Forbidden")),
            (404, #"{"error":"Not found"}"#, .notFound),
            (409, #"{"error":"Branch changed on the server"}"#, .conflict("Branch changed on the server")),
            (500, #"{"error":"boom"}"#, .server(status: 500, message: "boom")),
        ]
        for (status, body, expected) in cases {
            StubURLProtocol.reset()
            StubURLProtocol.stub("api/v1/user", status: status, body: body)
            do {
                _ = try await makeClient().currentUser()
                XCTFail("expected \(expected) for HTTP \(status)")
            } catch let error as ForgeError {
                XCTAssertEqual(error, expected)
            } catch {
                XCTFail("unexpected error \(error)")
            }
        }
    }

    func testUnrepresentableRateLimitDelaysAreIgnoredAndSafeToDisplay() throws {
        for raw in ["1e30", "inf", "nan", "-1", "9223372036854775808"] {
            let http = try XCTUnwrap(HTTPURLResponse(url: ForgeHost.github.apiBase, statusCode: 429,
                                                    httpVersion: nil, headerFields: ["Retry-After": raw,
                                                                                   "X-RateLimit-Reset": raw]))
            let gitboy = GitboyTransport.error(status: 429, headers: http, data: Data())
            XCTAssertEqual(gitboy, .rateLimited(until: nil))
            guard case .rateLimited(nil, nil)? = GitHubHTTPTransport.rateLimitError(http, data: Data()) else {
                return XCTFail("Accepted an invalid rate limit")
            }
        }
        for delay in [1e30, Double.infinity, Double.nan] {
            let date = Date(timeIntervalSince1970: delay)
            XCTAssertEqual(ForgeError.rateLimited(until: date).errorDescription,
                           ForgeError.rateLimited(until: nil).errorDescription)
            XCTAssertEqual(GitHubError.rateLimited(resetAt: date, retryAfter: delay).errorDescription,
                           GitHubError.rateLimited(resetAt: nil, retryAfter: nil).errorDescription)
        }
    }

    func testMissingScopeErrorSaysWhatToFix() {
        XCTAssertEqual(ForgeError.missingScope("read:issue").errorDescription,
                       "Your token needs the read:issue scope.")
    }

    /// The same errors are shown on GitHub screens and in other apps, so the
    /// shared wording names neither a host kind nor an app.
    func testSharedErrorWordingNamesNoHostKindOrApp() {
        let shared: [ForgeError] = [.notSignedIn, .unauthorized(""), .missingScope("read:repo"),
                                    .notFound, .rateLimited(until: nil), .conflict(""),
                                    .server(status: 500, message: ""), .invalidResponse]
        for error in shared {
            let text = error.errorDescription ?? ""
            XCTAssertFalse(text.isEmpty, "\(error)")
            XCTAssertNil(text.range(of: "gitboy", options: .caseInsensitive), text)
            XCTAssertNil(text.range(of: "phren", options: .caseInsensitive), text)
        }
    }
}

// MARK: - Gitboy device flow

final class GitboyDeviceFlowTests: XCTestCase {
    private func makeFlow() -> GitboyDeviceFlow {
        GitboyDeviceFlow(host: .testGitboy, session: StubURLProtocol.session())
    }

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    func testRequestCodePostsClientNameAndScopes() async throws {
        try Fixture.stub("gitboy/device-code")

        let code = try await makeFlow().requestCode()
        XCTAssertEqual(code.deviceCode, "device-1")
        XCTAssertEqual(code.userCode, "ABCD-1234")
        XCTAssertEqual(code.verificationURI.absoluteString, "https://gitboy.example.com/device")
        XCTAssertEqual(code.verificationURIComplete?.absoluteString,
                       "https://gitboy.example.com/device?code=ABCD-1234")
        XCTAssertEqual(code.expiresIn, 600)
        XCTAssertEqual(code.interval, 5)

        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.last?.url, "https://gitboy.example.com/api/v1/auth/device/code")
        let body = try XCTUnwrap(StubURLProtocol.bodies.last)
        XCTAssertTrue(body.contains(GitboyDeviceFlow.clientName), body)
        for scope in GitboyDeviceFlow.scopes {
            XCTAssertTrue(body.contains(scope), body)
        }
    }

    /// Another app signs in under its own name and asks for its own scopes.
    func testRequestCodeSendsTheAppsOwnNameAndScopes() async throws {
        StubURLProtocol.stub("auth/device/code", status: 200, body: """
        {"device_code":"device-1","user_code":"ABCD-1234",
         "verification_uri":"https://gitboy.example.com/device","expires_in":600,"interval":5}
        """)
        let flow = GitboyDeviceFlow(host: .testGitboy, session: StubURLProtocol.session(),
                                    clientName: "Example for iPad",
                                    scopes: ["read:user", "write:user", "read:org"])

        _ = try await flow.requestCode()

        let body = try XCTUnwrap(StubURLProtocol.bodies.last)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        XCTAssertEqual(json["client_name"] as? String, "Example for iPad")
        XCTAssertEqual(json["scopes"] as? [String], ["read:user", "write:user", "read:org"])
        XCTAssertFalse(body.contains(GitboyDeviceFlow.clientName), body)
    }

    private func deviceCodeJSON(page: String, complete: String? = nil) -> String {
        let completeField = complete.map { #","verification_uri_complete":"\#($0)""# } ?? ""
        return #"{"device_code":"device-1","user_code":"ABCD-1234","verification_uri":"\#(page)""#
            + completeField + #","expires_in":600,"interval":5}"#
    }

    private func requestCodeError() async -> Error? {
        do {
            _ = try await makeFlow().requestCode()
            XCTFail("Expected requestCode to throw")
            return nil
        } catch {
            return error
        }
    }

    /// The page a person approves the code on must be the instance they
    /// typed. Anything else is a site they did not choose.
    func testApprovalPageOnAnotherOriginStopsSignIn() async {
        let foreign = [
            "https://evil.example.com/device",
            "http://gitboy.example.com/device",
            "https://gitboy.example.com:8443/device",
            "https://user:pass@gitboy.example.com/device",
            "https://gitboy.example.com.evil.example.com/device",
        ]
        for page in foreign {
            StubURLProtocol.reset()
            StubURLProtocol.stub("auth/device/code", status: 200, body: deviceCodeJSON(page: page))
            let error = await requestCodeError()
            XCTAssertEqual(error as? GitboySignInError, .approvalPageElsewhere(URL(string: page)!), page)
        }

        // The short link is checked too, not only the page.
        StubURLProtocol.reset()
        StubURLProtocol.stub("auth/device/code", status: 200,
                             body: deviceCodeJSON(page: "https://gitboy.example.com/device",
                                                  complete: "https://evil.example.com/device?code=ABCD-1234"))
        let error = await requestCodeError()
        XCTAssertEqual(error as? GitboySignInError,
                       .approvalPageElsewhere(URL(string: "https://evil.example.com/device?code=ABCD-1234")!))
        XCTAssertTrue(error?.localizedDescription.contains("evil.example.com") == true,
                      "The message names the address it was sent to")
    }

    /// A host name that reaches some other server is told apart from a
    /// gitboy that refused: the fix is the address, not the account.
    func testAnAddressThatIsNotGitboySaysSo() async {
        let answers: [(status: Int, body: String)] = [
            (404, "<html>Not Found</html>"),
            (405, #"{"message":"Method Not Allowed"}"#),
            (200, "<html>Welcome to nginx</html>"),
            (200, #"{"hello":"world"}"#),
        ]
        for answer in answers {
            StubURLProtocol.reset()
            StubURLProtocol.stub("auth/device/code", status: answer.status, body: answer.body)
            let error = await requestCodeError()
            XCTAssertEqual(error as? GitboySignInError, .notGitboyServer, "HTTP \(answer.status) \(answer.body)")
        }
    }

    /// A gitboy that is busy or broken still says so in its own terms.
    func testRequestCodeKeepsThrottlingAndServerErrorsDistinct() async {
        StubURLProtocol.stub("auth/device/code", status: 429, headers: ["Retry-After": "60"],
                             body: #"{"error":"Too many requests"}"#)
        guard case .rateLimited(let until) = await requestCodeError() as? ForgeError else {
            return XCTFail("Expected .rateLimited")
        }
        XCTAssertNotNil(until)

        StubURLProtocol.reset()
        StubURLProtocol.stub("auth/device/code", status: 503, body: #"{"error":"Database unavailable"}"#)
        let error = await requestCodeError()
        XCTAssertEqual(error as? ForgeError, .server(status: 503, message: "Database unavailable"))
    }

    /// Sign-in answers are a few hundred bytes. One that keeps coming is cut
    /// off at the limit instead of being read into memory.
    func testASignInAnswerPastTheSizeLimitIsRefused() async {
        let padding = String(repeating: "x", count: GitboyDeviceFlow.responseLimit + 1)
        StubURLProtocol.stub("auth/device/code", status: 200, body: #"{"padding":"\#(padding)"}"#)
        let onCode = await requestCodeError()
        XCTAssertEqual(onCode as? GitboySignInError, .responseTooLarge)

        StubURLProtocol.reset()
        StubURLProtocol.stub("auth/device/token", status: 400, body: #"{"error":"\#(padding)"}"#)
        do {
            _ = try await makeFlow().poll(deviceCode: "device-1")
            XCTFail("Expected the oversized poll answer to be refused")
        } catch {
            XCTAssertEqual(error as? GitboySignInError, .responseTooLarge)
        }
    }

    func testDeviceWaitStopsAtExpiryWithoutPollingEvenWithAnOversizedInterval() async throws {
        for interval in [60, 20_000_000_000] {
            let code = GitboyDeviceCode(deviceCode: "d", userCode: "U", verificationURI: ForgeHost.testGitboy.webBase,
                                        verificationURIComplete: nil, expiresIn: 5, interval: interval)
            let start = ContinuousClock().now
            var time = start
            let result = try await makeFlow().waitForAuthorization(code, now: { time }) { wake in
                XCTAssertEqual(wake, start.advanced(by: .seconds(5)))
                time = wake
            }
            XCTAssertEqual(result, .expired)
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testSlowDownCannotOverflow() async throws {
        StubURLProtocol.stub("auth/device/token", status: 400, body: #"{"error":"slow_down"}"#)
        do {
            _ = try await makeFlow().poll(deviceCode: "d", currentInterval: .max)
            XCTFail("Expected an unrepresentable interval to be refused")
        } catch ForgeError.invalidResponse {}
    }

    /// RFC 8628: the interval may be left out (5 seconds), and `slow_down`
    /// without one adds 5 seconds to the interval in use.
    func testIntervalDefaultsAndSlowDownAddsFiveSeconds() async throws {
        let code = try JSONDecoder().decode(GitboyDeviceCode.self, from: Data(#"""
        {"device_code":"d","user_code":"U","verification_uri":"https://gitboy.example.com/device","expires_in":600}
        """#.utf8))
        XCTAssertEqual(code.interval, 5)

        StubURLProtocol.stub("auth/device/token", status: 400, body: #"{"error":"slow_down"}"#)
        let slower = try await makeFlow().poll(deviceCode: "d", currentInterval: 7)
        XCTAssertEqual(slower, .slowDown(interval: 12))
        let standalone = try await makeFlow().poll(deviceCode: "d")
        XCTAssertEqual(standalone, .slowDown(interval: 5))
    }

    /// OAuth error bodies put the code word in `error` and the sentence in
    /// `error_description`; the sentence is what a person reads.
    func testErrorDescriptionIsTheMessageShown() {
        let data = Data(#"{"error":"temporarily_unavailable","error_description":"Sign-in is paused for maintenance."}"#.utf8)
        XCTAssertEqual(GitboyTransport.message(from: data), "Sign-in is paused for maintenance.")
        XCTAssertEqual(GitboyTransport.message(from: Data(#"{"error":"Token requires read:issue"}"#.utf8)),
                       "Token requires read:issue")
    }

    func testPollAuthorizedReturnsScopesAndParsesExpiry() async throws {
        try Fixture.stub("gitboy/device-token")

        let state = try await makeFlow().poll(deviceCode: "device-1")
        guard case .authorized(let credential) = state else {
            return XCTFail("expected .authorized, got \(state)")
        }
        XCTAssertEqual(credential.host, .testGitboy)
        XCTAssertEqual(credential.token, "gb-token")
        XCTAssertEqual(credential.scopes, ["read:user", "read:repo"])
        XCTAssertEqual(credential.expiresAt, ISO8601Dates.parse("2026-11-03T10:00:00.123Z"))
        XCTAssertEqual(credential.source, .deviceFlow)
        XCTAssertEqual(credential.user?.login, "octo")
        XCTAssertNil(credential.user?.displayName)

        let body = try XCTUnwrap(StubURLProtocol.bodies.last)
        XCTAssertTrue(body.contains("device-1"), body)
        XCTAssertTrue(body.contains("urn:ietf:params:oauth:grant-type:device_code"), body)
    }

    func testPollAcceptsMissingExpiryAndWholeSecondDates() async throws {
        StubURLProtocol.stub("auth/device/token", status: 200, body: """
        {"access_token":"gb-token","scope":"read:user","expires_at":null,
         "user":{"username":"octo"}}
        """)
        var state = try await makeFlow().poll(deviceCode: "device-1")
        guard case .authorized(let noExpiry) = state else {
            return XCTFail("expected .authorized, got \(state)")
        }
        XCTAssertNil(noExpiry.expiresAt)
        XCTAssertEqual(noExpiry.scopes, ["read:user"])
        XCTAssertNil(noExpiry.user?.displayName)

        StubURLProtocol.reset()
        StubURLProtocol.stub("auth/device/token", status: 200, body: """
        {"access_token":"gb-token","scope":"read:user","expires_at":"2026-11-03T10:00:00Z",
         "user":{"username":"octo"}}
        """)
        state = try await makeFlow().poll(deviceCode: "device-1")
        guard case .authorized(let whole) = state else {
            return XCTFail("expected .authorized, got \(state)")
        }
        XCTAssertEqual(whole.expiresAt, ISO8601Dates.parse("2026-11-03T10:00:00Z"))
    }

    func testPollMapsEveryDeviceFlow400() async throws {
        for name in ["authorization-pending", "slow-down", "access-denied", "expired-token", "invalid-grant"] {
            try Fixture.stub("gitboy/device-" + name)
        }

        let flow = makeFlow()
        let pending = try await flow.poll(deviceCode: "device-1")
        XCTAssertEqual(pending, .pending)

        let slowed = try await flow.poll(deviceCode: "device-1")
        guard case .slowDown(let interval) = slowed else {
            return XCTFail("expected .slowDown, got \(slowed)")
        }
        XCTAssertEqual(interval, 10)

        let denied = try await flow.poll(deviceCode: "device-1")
        XCTAssertEqual(denied, .denied)

        let expired = try await flow.poll(deviceCode: "device-1")
        XCTAssertEqual(expired, .expired)

        // invalid_grant means the device code is gone: same terminal state.
        let invalid = try await flow.poll(deviceCode: "device-1")
        XCTAssertEqual(invalid, .expired)
    }

    func testSlowDownWithoutIntervalUsesTheSpecDefault() async throws {
        StubURLProtocol.stub("auth/device/token", status: 400, body: #"{"error":"slow_down"}"#)
        let state = try await makeFlow().poll(deviceCode: "device-1")
        guard case .slowDown(let interval) = state else {
            return XCTFail("expected .slowDown, got \(state)")
        }
        XCTAssertEqual(interval, 5)
    }
}

// MARK: - GitHub through the same protocol

final class GitHubForgeTests: XCTestCase {
    private func makeForge() -> GitHubForge {
        GitHubForge(client: GitHubHTTPTransport(session: StubURLProtocol.session(), token: "test-token"))
    }

    private func reposJSON(_ names: [String]) -> String {
        let items = names.enumerated().map { index, name in
            """
            {"id":\(index + 1),"full_name":"octo/\(name)","name":"\(name)","owner":{"login":"octo"},\
            "private":\(name.hasPrefix("hidden") ? "true" : "false"),"default_branch":"main",\
            "pushed_at":"2026-11-03T10:00:00Z"}
            """
        }
        return "[" + items.joined(separator: ",") + "]"
    }

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    func testPageCursorBecomesThePageParameter() async throws {
        StubURLProtocol.stub("user/repos", status: 200,
                             body: reposJSON((1...100).map { "repo-\($0)" }))
        let page = try await makeForge().repos(cursor: "2", query: nil)

        XCTAssertEqual(page.items.count, 100)
        XCTAssertEqual(page.next, "3", "A full page may have another page behind it")
        let url = try XCTUnwrap(StubURLProtocol.requests.last?.url)
        XCTAssertTrue(url.contains("page=2"), url)
    }

    func testShortPageEndsPagingAndMapsRepos() async throws {
        try Fixture.stub("github/repos")
        let page = try await makeForge().repos(cursor: nil, query: nil)

        XCTAssertNil(page.next)
        XCTAssertEqual(page.items.map(\.name), ["phren-core", "hidden-store"])
        let url = try XCTUnwrap(StubURLProtocol.requests.last?.url)
        XCTAssertTrue(url.contains("page=1"), url)

        let core = try XCTUnwrap(page.items.first)
        XCTAssertEqual(core.host, .github)
        XCTAssertEqual(core.owner, "octo")
        XCTAssertEqual(core.fullName, "octo/phren-core")
        XCTAssertEqual(core.webURL.absoluteString, "https://github.com/octo/phren-core")
        XCTAssertFalse(core.isPrivate)
        XCTAssertEqual(core.defaultBranch, "main")
        XCTAssertEqual(core.updatedAt, ISO8601Dates.parse("2026-11-03T10:00:00Z"))
        XCTAssertTrue(page.items[1].isPrivate)
    }

    func testQueryFiltersByNameCaseInsensitively() async throws {
        StubURLProtocol.stub("user/repos", status: 200,
                             body: reposJSON(["phren-core", "website"]))
        let page = try await makeForge().repos(cursor: nil, query: "PHREN")
        XCTAssertEqual(page.items.map(\.name), ["phren-core"])
    }

    func testCurrentUserMapsToForgeUser() async throws {
        try Fixture.stub("github/user")
        let user = try await makeForge().currentUser()
        XCTAssertEqual(user.login, "octo")
        XCTAssertEqual(user.displayName, "Octo Cat")
        XCTAssertEqual(user.avatarURL?.absoluteString, "https://avatars.githubusercontent.com/u/1")
    }
}

// MARK: - Credential storage

final class ForgeCredentialStoreTests: XCTestCase {
    private var host: ForgeHost!

    override func setUp() {
        super.setUp()
        // Unique per run so a real account on the machine is never overwritten.
        host = ForgeHost(kind: .gitboy,
                         domain: "unit-test-\(UUID().uuidString.lowercased()).example.com")
    }

    override func tearDown() {
        if let host { try? ForgeCredentialStore.delete(host) }
        super.tearDown()
    }

    func testSaveReadStoredHostsAndDelete() throws {
        let user = ForgeUser(login: "octo", displayName: "Octo Cat",
                             avatarURL: URL(string: "https://gitboy.example.com/api/v1/users/octo/avatar"))
        let credential = ForgeCredential(host: host, token: "gb-secret", user: user,
                                         scopes: ["read:user", "read:repo"],
                                         expiresAt: nil, source: .pastedToken)

        do {
            try ForgeCredentialStore.save(credential)
        } catch {
            try skipIfKeychainUnavailable(error)
        }

        switch ForgeCredentialStore.read(host) {
        case .found(let stored):
            XCTAssertEqual(stored, credential)
        case .unavailable(let status) where status == -34018:
            throw XCTSkip("The test host has no Keychain entitlement (\(status)).")
        case .unavailable(let status):
            throw XCTSkip("The Keychain is unavailable in this test host (\(status)).")
        case .locked:
            throw XCTSkip("The Keychain is locked in this test host.")
        default:
            XCTFail("Expected the saved credential back")
        }

        let hosts = ForgeCredentialStore.storedHosts()
        XCTAssertEqual(hosts.map(\.id), hosts.map(\.id).sorted(), "storedHosts is sorted by host id")
        XCTAssertTrue(hosts.contains(host))

        try ForgeCredentialStore.delete(host)
        XCTAssertEqual(ForgeCredentialStore.read(host), .missing)
        XCTAssertFalse(ForgeCredentialStore.storedHosts().contains(host))
    }

    func testSavingAgainReplacesTheCredential() throws {
        var credential = ForgeCredential(host: host, token: "first", user: nil,
                                         scopes: [], expiresAt: nil, source: .deviceFlow)
        do {
            try ForgeCredentialStore.save(credential)
            credential = ForgeCredential(host: host, token: "second", user: nil,
                                         scopes: [], expiresAt: nil, source: .deviceFlow)
            try ForgeCredentialStore.save(credential)
        } catch {
            try skipIfKeychainUnavailable(error)
        }
        switch ForgeCredentialStore.read(host) {
        case .found(let stored):
            XCTAssertEqual(stored.token, "second")
        case .unavailable(let status):
            throw XCTSkip("The Keychain is unavailable in this test host (\(status)).")
        case .locked:
            throw XCTSkip("The Keychain is locked in this test host.")
        default:
            XCTFail("Expected the replacement credential back")
        }
    }

    /// Two apps on one device each file their accounts under their own
    /// Keychain service and never see the other's.
    func testStoresUnderDifferentServicesDoNotShareAccounts() throws {
        let first = ForgeKeychainCredentialStore(service: "com.example.forgekit.tests.first")
        let second = ForgeKeychainCredentialStore(service: "com.example.forgekit.tests.second")
        let credential = ForgeCredential(host: .testGitboy, token: "first-token", user: nil,
                                         scopes: ["read:repo"], expiresAt: nil, source: .pastedToken)
        do {
            try first.save(credential)
        } catch {
            try skipIfKeychainUnavailable(error)
        }
        defer { try? first.delete(.testGitboy) }

        XCTAssertEqual(first.read(.testGitboy), .found(credential))
        XCTAssertEqual(first.storedHosts(), [.testGitboy])
        XCTAssertEqual(second.read(.testGitboy), .missing)
        XCTAssertEqual(second.storedHosts(), [])
        XCTAssertEqual(ForgeKeychainCredentialStore.default.service, "com.phren.ios.forge",
                       "Phren's saved credentials stay where they were written")
    }

    /// The SPM test host is not always entitled for Keychain access, and a
    /// headless CI runner has no unlocked Keychain. Both are environment gaps,
    /// not storage bugs.
    private func skipIfKeychainUnavailable(_ error: Error) throws {
        if error.localizedDescription.contains("-34018") {
            throw XCTSkip("The test host has no Keychain entitlement (-34018).")
        }
        if error.localizedDescription.contains("-25308") {
            throw XCTSkip("The runner's Keychain is locked (-25308).")
        }
        throw error
    }
}

extension ForgeHost {
    /// A gitboy host for tests; real instance names stay out of the source.
    static let testGitboy = try! ForgeHost.gitboy(domain: "gitboy.example.com")
}
