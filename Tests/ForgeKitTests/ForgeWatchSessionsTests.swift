import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ForgeKit

final class ForgeWatchSessionsTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func session(on host: ForgeHost, status: ForgeAgentStatus = .queued) -> ForgeAgentSession {
        ForgeAgentSession(host: host, sessionID: "session-1", repository: "octo/app", issueNumber: 12,
                          computerID: nil, computerName: nil, harness: "codex", status: status,
                          branch: nil, requestedBy: nil, pullRequestNumber: nil, pullRequestURL: nil,
                          errorCode: nil, createdAt: nil, updatedAt: nil)
    }

    func testGitboyFollowsTheSelectedSessionFromItsIssueList() async throws {
        let route = "repos/octo/app/issues/12/agent-sessions"
        for status in ["queued", "queued", "needs_you", "done"] {
            StubURLProtocol.stub(route, status: 200, body: """
            [{"id":"other","status":"failed"},{"id":"session-1","status":"\(status)","harness":"codex"}]
            """)
        }
        let client = GitboyClient(host: .testGitboy, token: "test-token", session: StubURLProtocol.session())
        var states: [ForgeAgentSession] = []
        for try await state in client.watch(session(on: .testGitboy), poller: ForgePoller(sleep: { _ in })) {
            states.append(state)
        }

        let statuses: [ForgeAgentStatus] = [.queued, .needsYou, .done]
        XCTAssertEqual(states, statuses.map { session(on: .testGitboy, status: $0) })
        XCTAssertEqual(StubURLProtocol.requests.map(\.url), Array(repeating:
            "https://gitboy.example.com/api/v1/\(route)", count: 4))
    }

    func testInvalidatingGitboyEndsAnActiveSessionWatch() async throws {
        StubURLProtocol.stub("issues/12/agent-sessions", status: 200,
                             body: #"[{"id":"session-1","status":"running"}]"#)
        let client = GitboyClient(host: .testGitboy, token: "test-token", session: StubURLProtocol.session())
        var updates = client.watch(session(on: .testGitboy)).makeAsyncIterator()
        let first = try await updates.next()
        XCTAssertEqual(first?.status, .running)

        await client.invalidate()

        do {
            _ = try await updates.next()
            XCTFail("The watch should end with a sign-out error.")
        } catch {
            XCTAssertEqual(error as? ForgeError, .notSignedIn)
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testGitHubFollowsSessionsSuppliedByAnAppTransport() async throws {
        let initial = session(on: .github)
        let finished = session(on: .github, status: .done)
        for row in [initial, finished] {
            let body = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
            StubURLProtocol.stub("fixture/agent-sessions/session-1", status: 200, body: body)
        }
        let http = GitHubHTTPTransport(session: StubURLProtocol.session(), token: "test-token")
        let forge = GitHubForge(client: GitHubMappedTransport(base: http))

        var states: [ForgeAgentSession] = []
        for try await state in forge.watch(initial, poller: ForgePoller(sleep: { _ in })) {
            states.append(state)
        }

        XCTAssertEqual(states, [initial, finished])
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
    }
}

// Stand in for an app that supplies a session read alongside its usual GitHub calls.
extension ForgeKit.GitHubMappedTransport: ForgeKit.GitHubAgentSessionTransport {
    public func agentSession(_ session: ForgeAgentSession) async throws -> ForgeAgentSession {
        guard let http = base as? GitHubHTTPTransport else { throw ForgeError.invalidResponse }
        return try await http.get("fixture/agent-sessions/\(session.sessionID)", as: ForgeAgentSession.self)
    }
}
