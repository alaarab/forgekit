import XCTest
@testable import ForgeKit

final class ForgeNotificationsTests: XCTestCase {
    private let gitboyID = "762dfaa9-79f2-47ff-8e11-8f75231d42e1"
    private let gitboyCursor = "b78a477e-c1c7-40ce-90a3-bdf0821ff129"

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    func testGitboyInboxUsesServerCursorAndPreservesRepositorylessItems() async throws {
        StubURLProtocol.stub("/api/v1/notifications?", status: 200, body: """
        {"items":[
          {"id":"\(gitboyCursor)","event":"issue_comment","action":"created","title":"Fix paging",
           "repository":"octo/app","url":"/octo/app/pulls/4","read_at":"2026-11-03T12:00:00Z",
           "created_at":"2026-11-03T10:00:00Z"},
          {"id":"\(gitboyID)","event":"pipeline","action":"failed","title":"Pipeline #27 · main",
           "repository":"octo/app","url":"/octo/app/pipelines/27","read_at":null,
           "created_at":"2026-11-02T08:00:00.123Z"},
          {"id":"d22990ef-9d77-4de8-96ac-15beaf7821c4","event":"weekly_report","action":"published",
           "title":"Weekly report","repository":null,"url":"/reports/weekly/2026-11-02",
           "read_at":null,"created_at":"2026-11-02T07:00:00Z"}
        ],"next_cursor":"\(gitboyCursor)"}
        """)
        // A server page can be empty after access checks and still have a next cursor.
        StubURLProtocol.stub("cursor=\(gitboyCursor)", status: 200, body: """
        {"items":[],"next_cursor":"\(gitboyID)"}
        """)
        StubURLProtocol.stub("/api/v1/notifications?unread=true", status: 200, body: #"{"items":[],"next_cursor":null}"#)

        let forge = makeGitboy()
        XCTAssertTrue(forge.capabilities.contains(.notifications))
        XCTAssertEqual(ForgeCapabilities.notifications.rawValue, 1 << 23)
        let page = try await forge.notifications(unreadOnly: false, cursor: nil)
        XCTAssertEqual(page.next, gitboyCursor)
        XCTAssertEqual(page.items.map(\.kind), [.run, .other, .pull])
        XCTAssertEqual(page.items.map(\.isUnread), [true, true, false])
        XCTAssertEqual(page.items.map(\.number), [27, nil, 4])
        XCTAssertEqual(page.items.map(\.repo), ["octo/app", nil, "octo/app"])
        XCTAssertEqual(page.items.map { $0.webURL?.absoluteString }, [
            "https://gitboy.example.com/octo/app/pipelines/27",
            "https://gitboy.example.com/reports/weekly/2026-11-02",
            "https://gitboy.example.com/octo/app/pulls/4",
        ])
        let run = try XCTUnwrap(page.items.first)
        XCTAssertEqual(run.id, gitboyID)
        XCTAssertEqual(run.title, "Pipeline #27 · main")
        XCTAssertEqual(run.reason, "failed")
        let timestamp = try XCTUnwrap(run.updatedAt).timeIntervalSince1970
        XCTAssertEqual(timestamp, 1_793_606_400.123, accuracy: 0.0005)

        let second = try await forge.notifications(unreadOnly: false, cursor: page.next)
        XCTAssertTrue(second.items.isEmpty)
        XCTAssertEqual(second.next, gitboyID)
        let unread = try await forge.notifications(unreadOnly: true, cursor: nil)
        XCTAssertNil(unread.next)
        XCTAssertEqual(try queries(), [
            ["unread": "false"],
            ["unread": "false", "cursor": gitboyCursor],
            ["unread": "true"],
        ])
    }

    func testGitHubInboxUsesLinkPaginationAndNormalizesThreadSubjects() async throws {
        StubURLProtocol.stub("/notifications?", status: 200, headers: [
            "Link": #"<https://api.github.com/notifications?all=true&page=3>; rel="next", <https://api.github.com/notifications?page=8>; rel="last""#,
        ], body: """
        [
          {"id":"56","repository":{"full_name":"octo/app"},"unread":false,"reason":"subscribed",
           "updated_at":"2026-11-03T10:00:00Z",
           "subject":{"title":"Upgrade","type":"Release","url":"https://api.github.com/repos/octo/app/releases/12"}},
          {"id":"52","repository":{"full_name":"octo/app"},"unread":true,"reason":"review_requested",
           "updated_at":"2026-11-02T08:00:00Z",
           "subject":{"title":"Fix paging","type":"PullRequest","url":"https://api.github.com/repos/octo/app/pulls/4"}},
          {"id":"51","repository":{"full_name":"octo/app"},"unread":true,"reason":"mention",
           "updated_at":"2026-11-01T08:00:00Z",
           "subject":{"title":"Missing badge","type":"Issue","url":"https://api.github.com/repos/octo/app/issues/21"}},
          {"id":"50","repository":{"full_name":"octo/app"},"unread":false,"reason":"ci_activity",
           "updated_at":"2026-11-01T07:00:00Z",
           "subject":{"title":"Build","type":"CheckSuite","url":null}}
        ]
        """)
        StubURLProtocol.stub("&page=3", status: 200, headers: [
            "Link": #"<https://api.github.com/notifications?page=1>; rel="prev""#,
        ], body: "[]")
        StubURLProtocol.stub("all=false", status: 200, body: "[]")

        let forge = makeGitHub()
        XCTAssertTrue(forge.capabilities.contains(.notifications))
        let page = try await forge.notifications(unreadOnly: false, cursor: nil)
        XCTAssertEqual(page.next, "3")
        XCTAssertEqual(page.items.map(\.id), ["52", "51", "56", "50"])
        XCTAssertEqual(page.items.map(\.kind), [.pull, .issue, .release, .run])
        XCTAssertEqual(page.items.map(\.number), [4, 21, nil, nil])
        XCTAssertEqual(page.items.map { $0.webURL?.absoluteString }, [
            "https://github.com/octo/app/pull/4", "https://github.com/octo/app/issues/21", nil, nil,
        ])
        let pull = try XCTUnwrap(page.items.first)
        XCTAssertEqual(pull.repo, "octo/app")
        XCTAssertEqual(pull.title, "Fix paging")
        XCTAssertEqual(pull.reason, "review_requested")
        XCTAssertTrue(pull.isUnread)
        XCTAssertEqual(pull.updatedAt, Date(timeIntervalSince1970: 1_793_606_400))

        let second = try await forge.notifications(unreadOnly: false, cursor: page.next)
        XCTAssertNil(second.next)
        _ = try await forge.notifications(unreadOnly: true, cursor: nil)
        XCTAssertEqual(try queries(), [
            ["all": "true", "participating": "false", "per_page": "50", "page": "1"],
            ["all": "true", "participating": "false", "per_page": "50", "page": "3"],
            ["all": "false", "participating": "false", "per_page": "50", "page": "1"],
        ])
        let headers = try XCTUnwrap(StubURLProtocol.headers.first)
        XCTAssertEqual(headers.first { $0.key.lowercased() == "accept" }?.value, "application/vnd.github+json")
    }

    func testGitboyMarkReadAndWatchRoutes() async throws {
        StubURLProtocol.stub("notifications/\(gitboyID)", status: 200)
        StubURLProtocol.stub("notifications/read", status: 200)
        StubURLProtocol.stub("repos/octo/app/notifications", status: 200, body: #"{"watching":true}"#)
        StubURLProtocol.stub("repos/octo/app/notifications", status: 200, body: #"{"watching":false}"#)

        let forge = makeGitboy()
        let repo = makeRepo(host: forge.host)
        try await forge.markRead(gitboyID)
        try await forge.markAllRead()
        try await forge.setWatching(true, repo: repo)
        try await forge.setWatching(false, repo: repo)

        XCTAssertEqual(requestRoutes(), [
            "PATCH /api/v1/notifications/\(gitboyID)", "POST /api/v1/notifications/read",
            "PUT /api/v1/repos/octo/app/notifications", "PUT /api/v1/repos/octo/app/notifications",
        ])
        XCTAssertEqual(StubURLProtocol.bodies, [#"{"read":true}"#, "", #"{"watching":true}"#, #"{"watching":false}"#])
    }

    func testGitHubMarkReadAndWatchRoutes() async throws {
        StubURLProtocol.stub("notifications/threads/52", status: 205, body: "")
        StubURLProtocol.stub("notifications/threads/52", status: 304, body: "")
        StubURLProtocol.stub("/notifications", status: 202, body: #"{"message":"Accepted"}"#)
        StubURLProtocol.stub("repos/octo/app/subscription", status: 200, body: #"{"subscribed":true,"ignored":false}"#)
        StubURLProtocol.stub("repos/octo/app/subscription", status: 204, body: "")

        let forge = makeGitHub()
        let repo = makeRepo(host: forge.host)
        try await forge.markRead("52")
        try await forge.markRead("52")
        let before = Date()
        try await forge.markAllRead()
        try await forge.setWatching(true, repo: repo)
        try await forge.setWatching(false, repo: repo)

        XCTAssertEqual(requestRoutes(), [
            "PATCH /notifications/threads/52", "PATCH /notifications/threads/52", "PUT /notifications",
            "PUT /repos/octo/app/subscription", "DELETE /repos/octo/app/subscription",
        ])
        let bodies = StubURLProtocol.bodies
        XCTAssertEqual(Array(bodies.prefix(2)), ["", ""])
        XCTAssertEqual(bodies.last, "")
        let markAllBody = try XCTUnwrap(bodies.dropFirst(2).first)
        let timestamps = try JSONDecoder().decode([String: String].self, from: Data(markAllBody.utf8))
        let date = try XCTUnwrap(timestamps["last_read_at"].flatMap { ISO8601DateFormatter().date(from: $0) })
        XCTAssertGreaterThanOrEqual(date, before.addingTimeInterval(-1))
        XCTAssertLessThanOrEqual(date, Date())
        let watchBody = try XCTUnwrap(bodies.dropFirst(3).first)
        XCTAssertEqual(try JSONDecoder().decode([String: Bool].self, from: Data(watchBody.utf8)),
                       ["subscribed": true, "ignored": false])
    }

    func testGitboyMarkAllReadReportsMissingWriteUserScope() async {
        StubURLProtocol.stub("notifications/read", status: 403, body: #"{"error":"Token requires write:user"}"#)
        do {
            try await makeGitboy().markAllRead()
            XCTFail("Expected a missing scope error")
        } catch {
            XCTAssertEqual(error as? ForgeError, .missingScope("write:user"))
        }
    }

    func testGitHubDistinguishesMissingNotificationScopeFromOtherRefusals() async {
        StubURLProtocol.stub("notifications/threads/52", status: 403, headers: [
            "X-Accepted-OAuth-Scopes": "notifications, repo", "X-OAuth-Scopes": "read:user",
        ], body: #"{"message":"Forbidden"}"#)
        StubURLProtocol.stub("notifications/threads/52", status: 403, headers: [
            "X-Accepted-OAuth-Scopes": "notifications", "X-OAuth-Scopes": "repo",
        ], body: #"{"message":"Forbidden"}"#)

        let forge = makeGitHub()
        for expected in [ForgeError.missingScope("notifications"), .unauthorized("Forbidden")] {
            do {
                try await forge.markRead("52")
                XCTFail("Expected a permissions error")
            } catch {
                XCTAssertEqual(error as? ForgeError, expected)
            }
        }
    }

    private func makeGitboy() -> any Forge {
        GitboyClient(host: .testGitboy, token: "test-token", session: StubURLProtocol.session())
    }

    private func makeGitHub() -> any Forge {
        GitHubForge(client: GitHubHTTPTransport(session: StubURLProtocol.session(), token: "test-token"))
    }

    private func makeRepo(host: ForgeHost) -> ForgeRepo {
        ForgeRepo(host: host, owner: "octo", name: "app", description: nil,
                  isPrivate: false, defaultBranch: "main", isArchived: false,
                  updatedAt: nil, webURL: host.webBase.appendingPathComponent("octo/app"))
    }

    private func queries() throws -> [[String: String]] {
        try StubURLProtocol.requests.map { request in
            XCTAssertEqual(request.method, "GET")
            let query = try XCTUnwrap(URLComponents(string: request.url)?.queryItems)
            return Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
        }
    }

    private func requestRoutes() -> [String] {
        StubURLProtocol.requests.map { "\($0.method) \(URL(string: $0.url)?.path ?? $0.url)" }
    }
}
