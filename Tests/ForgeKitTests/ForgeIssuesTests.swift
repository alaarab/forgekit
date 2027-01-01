import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ForgeKit

/// Issues over both forges: one screen's shapes out of two JSON vocabularies,
/// including the places they disagree (gitboy's "#colour", event rows in the
/// comment stream, GitHub listing pull requests as issues).
final class ForgeIssuesTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func gitboyRepo() -> ForgeRepo {
        ForgeRepo(host: .testGitboy, owner: "octo", name: "app", description: nil,
                  isPrivate: false, defaultBranch: "main", isArchived: false,
                  updatedAt: nil,
                  webURL: URL(string: "https://gitboy.example.com/octo/app")!)
    }

    private func githubRepo() -> ForgeRepo {
        ForgeRepo(host: .github, owner: "octo", name: "app", description: nil,
                  isPrivate: false, defaultBranch: "main", isArchived: false,
                  updatedAt: nil,
                  webURL: URL(string: "https://github.com/octo/app")!)
    }

    private func makeGitboy() -> GitboyClient {
        GitboyClient(host: .testGitboy, token: "test-token", session: StubURLProtocol.session())
    }

    private func makeGitHub() -> GitHubForge {
        GitHubForge(client: GitHubHTTPTransport(session: StubURLProtocol.session(), token: "test-token"))
    }

    private func gitboyIssue(number: Int) -> ForgeIssue {
        ForgeIssue(repo: gitboyRepo(), number: number, title: "Crash on launch", author: "octo",
                   state: .open, labels: [], assignees: [], comments: 0, updatedAt: nil,
                   webURL: URL(string: "https://gitboy.example.com/octo/app/issues/\(number)")!)
    }

    private func githubIssue(number: Int) -> ForgeIssue {
        ForgeIssue(repo: githubRepo(), number: number, title: "Crash on launch", author: "octo",
                   state: .open, labels: [], assignees: [], comments: 0, updatedAt: nil,
                   webURL: URL(string: "https://github.com/octo/app/issues/\(number)")!)
    }

    func testOtherHostCannotReadOrCloseRetainedIssue() async throws {
        let other = GitboyClient(host: try .gitboy(domain: "other.example.com"),
                                 token: "other", session: StubURLProtocol.session())
        let clients: [any Forge] = [other, makeGitHub()]
        let issue = gitboyIssue(number: 12)
        for client in clients {
            do {
                _ = try await client.setState(of: issue, to: .closed)
                XCTFail("Closed an issue on a different host")
            } catch ForgeError.invalidHost {}
            do {
                _ = try await client.issue(in: issue.repo, number: issue.number)
                XCTFail("Read an issue on a different host")
            } catch ForgeError.invalidHost {}
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    private func queryItems(in url: String) throws -> [URLQueryItem] {
        try XCTUnwrap(URLComponents(string: url)).queryItems ?? []
    }
}

// MARK: - gitboy

extension ForgeIssuesTests {
    func testGitboyListPagesStripsTheLabelHashAndSendsTheQuery() async throws {
        try Fixture.stub("gitboy/issues")

        let page = try await makeGitboy().issues(in: gitboyRepo(), state: .open,
                                                 query: "crash", cursor: "cursor-1")

        XCTAssertEqual(page.next, "12")
        XCTAssertEqual(page.items.map(\.number), [12, 11])
        XCTAssertEqual(page.items.map(\.state), [.open, .open])
        XCTAssertEqual(page.items[0].id, "gitboy:gitboy.example.com/octo/app#12")
        XCTAssertEqual(page.items[0].author, "octo")
        XCTAssertEqual(page.items[0].labels.map(\.name), ["bug", "ui"])
        XCTAssertEqual(page.items[0].labels.compactMap(\.colorHex), ["d73a4a", "7ba95b"])
        XCTAssertEqual(page.items[0].assignees, ["ada"])
        XCTAssertEqual(page.items[0].comments, 3)
        XCTAssertEqual(page.items[0].updatedAt, ISO8601Dates.parse("2026-11-03T10:00:00Z"))
        XCTAssertEqual(page.items[0].webURL.absoluteString,
                       "https://gitboy.example.com/octo/app/issues/12")
        // A missing updated_at falls back to created_at.
        XCTAssertEqual(page.items[1].updatedAt, ISO8601Dates.parse("2026-02-02T00:00:00Z"))

        let items = try queryItems(in: try XCTUnwrap(StubURLProtocol.requests.last?.url))
        XCTAssertEqual(items.first { $0.name == "paginated" }?.value, "true")
        XCTAssertEqual(items.first { $0.name == "state" }?.value, "open")
        XCTAssertEqual(items.first { $0.name == "limit" }?.value, "50")
        XCTAssertEqual(items.first { $0.name == "q" }?.value, "crash")
        XCTAssertEqual(items.first { $0.name == "cursor" }?.value, "cursor-1")
    }

    func testGitboyDetailKeepsCommentsAndSkipsEventRows() async throws {
        try Fixture.stub("gitboy/issue")
        try Fixture.stub("gitboy/issue-comments")

        let detail = try await makeGitboy().issue(in: gitboyRepo(), number: 12)

        XCTAssertEqual(detail.issue.number, 12)
        XCTAssertEqual(detail.body, "Steps to reproduce: open the app.")
        XCTAssertEqual(detail.issue.labels.map(\.name), ["bug"])
        XCTAssertEqual(detail.issue.assignees, ["ada"])
        XCTAssertEqual(detail.issue.comments, 2)
        XCTAssertEqual(detail.comments.map(\.id), ["c1", "c2"], "event rows are not comments")
        XCTAssertEqual(detail.comments.map(\.author), ["ada", "octo"])
        XCTAssertEqual(detail.comments.last?.createdAt, ISO8601Dates.parse("2026-11-03T09:00:00Z"))
    }

    func testGitboyCreateSendsTitleAndBody() async throws {
        try Fixture.stub("gitboy/issue-create")

        let created = try await makeGitboy().createIssue(in: gitboyRepo(),
                                                         title: "New issue", body: "Please fix")

        XCTAssertEqual(created.number, 13)
        XCTAssertEqual(created.state, .open)
        XCTAssertEqual(created.webURL.absoluteString,
                       "https://gitboy.example.com/octo/app/issues/13")
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/issues")
        let body = try XCTUnwrap(StubURLProtocol.bodies.last)
        XCTAssertTrue(body.contains(#""title":"New issue""#), body)
        XCTAssertTrue(body.contains(#""body":"Please fix""#), body)
    }

    func testGitboyCommentSendsItsBody() async throws {
        try Fixture.stub("gitboy/issue-comment-create")

        let comment = try await makeGitboy().comment(on: gitboyIssue(number: 13), body: "On it")

        XCTAssertEqual(comment.id, "c9")
        XCTAssertEqual(comment.author, "ada")
        XCTAssertEqual(comment.body, "On it")
        XCTAssertEqual(comment.createdAt, ISO8601Dates.parse("2026-11-03T11:00:00Z"))
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/issues/13/comments")
        XCTAssertEqual(try XCTUnwrap(StubURLProtocol.bodies.last), #"{"body":"On it"}"#)
    }

    func testGitboyCloseSendsTheState() async throws {
        try Fixture.stub("gitboy/issue-close")

        let closed = try await makeGitboy().setState(of: gitboyIssue(number: 13), to: .closed)

        XCTAssertEqual(closed.state, .closed)
        XCTAssertEqual(closed.number, 13)
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "PATCH")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/issues/13")
        XCTAssertEqual(try XCTUnwrap(StubURLProtocol.bodies.last), #"{"state":"closed"}"#)
    }

    func testGitboyMissingIssueScopeMapsToMissingScope() async throws {
        try Fixture.stub("gitboy/error-issues-scope")

        do {
            _ = try await makeGitboy().issues(in: gitboyRepo(), state: .open,
                                              query: nil, cursor: nil)
            XCTFail("expected .missingScope for a 403 scope refusal")
        } catch {
            XCTAssertEqual(error as? ForgeError, .missingScope("read:issue"))
        }
    }
}

// MARK: - GitHub

extension ForgeIssuesTests {
    func testGitHubIssueDetailRejectsPullBeforeLoadingComments() async throws {
        StubURLProtocol.stub("/issues/42", status: 200, body: #"{"number":42,"state":"open","pull_request":{}}"#)
        StubURLProtocol.stub("/issues/42/comments", status: 200, body: "[]")
        do {
            _ = try await makeGitHub().issue(in: githubRepo(), number: 42)
            XCTFail("Returned a pull request as an issue")
        } catch ForgeError.notFound {}
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testGitHubListDropsPullRequests() async throws {
        try Fixture.stub("github/issues")

        let page = try await makeGitHub().issues(in: githubRepo(), state: .open, query: nil, cursor: nil)

        XCTAssertEqual(page.items.map(\.number), [5], "a row with pull_request is a pull request")
        XCTAssertNil(page.next, "a short page is the end")
        XCTAssertEqual(page.items[0].labels.compactMap(\.colorHex), ["d73a4a"])
        XCTAssertEqual(page.items[0].assignees, ["ada"])
        XCTAssertEqual(page.items[0].comments, 2)
        XCTAssertEqual(page.items[0].author, "octo")
        XCTAssertEqual(page.items[0].webURL.absoluteString,
                       "https://github.com/octo/app/issues/5")

        let url = try XCTUnwrap(StubURLProtocol.requests.last?.url)
        XCTAssertTrue(url.contains("repos/octo/app/issues"), url)
        XCTAssertTrue(url.contains("state=open"), url)
        XCTAssertTrue(url.contains("per_page=50"), url)
        XCTAssertTrue(url.contains("page=1"), url)
    }

    func testGitHubQueryGoesToIssueSearch() async throws {
        try Fixture.stub("github/issue-search")

        let page = try await makeGitHub().issues(in: githubRepo(), state: .open,
                                                 query: "crash", cursor: nil)

        XCTAssertEqual(page.items.map(\.number), [5])
        let url = try XCTUnwrap(StubURLProtocol.requests.last?.url)
        XCTAssertTrue(url.contains("search/issues"), url)
        XCTAssertFalse(url.contains("repos/octo/app/issues"), url)

        let q = try XCTUnwrap(queryItems(in: url).first { $0.name == "q" }?.value)
        XCTAssertTrue(q.contains("repo:octo/app"), q)
        XCTAssertTrue(q.contains("is:issue"), q)
        XCTAssertTrue(q.contains("is:open"), q)
        XCTAssertTrue(q.contains("crash"), q)
    }

    func testGitHubDetailReadsBodyAndComments() async throws {
        try Fixture.stub("github/issue")
        try Fixture.stub("github/issue-comments")

        let detail = try await makeGitHub().issue(in: githubRepo(), number: 5)

        XCTAssertEqual(detail.body, "Steps to reproduce.")
        XCTAssertEqual(detail.comments.map(\.id), ["101"])
        XCTAssertEqual(detail.comments[0].author, "ada")
        XCTAssertEqual(detail.comments[0].body, "Same here")
        XCTAssertEqual(detail.comments[0].createdAt, ISO8601Dates.parse("2026-11-02T10:00:00Z"))
    }

    func testGitHubCloseSendsTheStateInThePatchBody() async throws {
        try Fixture.stub("github/issue-close")

        let closed = try await makeGitHub().setState(of: githubIssue(number: 5), to: .closed)

        XCTAssertEqual(closed.state, .closed)
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "PATCH")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://api.github.com/repos/octo/app/issues/5")
        XCTAssertEqual(try XCTUnwrap(StubURLProtocol.bodies.last), #"{"state":"closed"}"#)
    }
}
