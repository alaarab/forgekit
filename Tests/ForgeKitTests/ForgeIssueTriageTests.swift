import Foundation
import XCTest
@testable import ForgeKit

final class ForgeIssueTriageTests: XCTestCase {
    private let gitboyBase = "https://gitboy.example.com/api/v1/repos/octo/app"
    private let githubBase = "https://api.github.com/repos/octo/app"
    private let bugID = "601bd003-c4c0-4b2f-a548-808af0240f11"

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    func testGitboyEditsAndTriagesSharedPullRequestNumber() async throws {
        let forge: any Forge = GitboyClient(host: .testGitboy, token: "test-token",
                                            session: StubURLProtocol.session())
        XCTAssertTrue(forge.capabilities.contains(.issueTriage))
        XCTAssertEqual(ForgeCapabilities.issueTriage.rawValue, 1 << 22)
        let issue = makeIssue(host: .testGitboy)
        let path = gitboyBase + "/issues/13"
        let labelsPath = gitboyBase + "/labels"
        let label = """
        {"id":"\(bugID)","name":"bug","color":"#d73a4a","description":"Needs a fix"}
        """
        let editedRow = """
        {"index":13,"kind":"pr","title":"Revised","body":"","state":"open","author_username":"octo"}
        """
        StubURLProtocol.stub(path, status: 200, body: editedRow)
        StubURLProtocol.stub(labelsPath, status: 200, body: "[\(label)]")
        StubURLProtocol.stub(path + "/labels", status: 200, body: """
        {"index":13,"kind":"pr","state":"open","labels":[\(label)]}
        """)
        StubURLProtocol.stub(path + "/assignees", status: 200, body: """
        {"index":13,"kind":"pr","state":"open","assignees":[{"username":"ada"}]}
        """)
        StubURLProtocol.stub(path + "/reactions/+1", status: 200,
                             body: #"{"reactions":{"+1":1},"viewer_reactions":["+1"]}"#)
        StubURLProtocol.stub(path + "/reactions/+1", status: 200,
                             body: #"{"reactions":{},"viewer_reactions":[]}"#)

        let edited = try await forge.edit(issue, title: "Revised", body: "")
        let available = try await forge.labels(in: issue.repo)
        let selected = try await forge.setLabels(["BUG", "bug"], on: issue)
        let assigned = try await forge.setAssignees(["ada"], on: issue)
        try await forge.react(.thumbsUp, to: issue)
        try await forge.unreact(.thumbsUp, from: issue)

        XCTAssertEqual(edited.title, "Revised")
        XCTAssertEqual(edited.author, "octo")
        XCTAssertEqual(edited.webURL.path, "/octo/app/pulls/13")
        let bug = ForgeLabel(name: "bug", colorHex: "d73a4a", description: "Needs a fix")
        XCTAssertEqual(available, [bug])
        XCTAssertEqual(selected, [bug])
        XCTAssertEqual(assigned.assignees, ["ada"])
        try assertRequests([
            ("PATCH", path, ["title": "Revised", "body": ""]),
            ("GET", labelsPath, nil),
            ("GET", labelsPath, nil),
            ("PUT", path + "/labels", ["label_ids": [bugID]]),
            ("PUT", path + "/assignees", ["usernames": ["ada"]]),
            ("PUT", path + "/reactions/+1", nil),
            ("DELETE", path + "/reactions/+1", nil),
        ])
    }

    func testLabelWriteUsesTheGenerationThatRenewedDuringLookup() async throws {
        let client = GitboyClient(credential: SessionTests.valid(), session: StubURLProtocol.session())
        try Fixture.stub("gitboy/oauth-refresh")
        StubURLProtocol.stub(gitboyBase + "/labels", status: 401)
        StubURLProtocol.stub(gitboyBase + "/labels", status: 200, body: """
        [{"id":"\(bugID)","name":"bug","color":"#d73a4a"}]
        """)
        StubURLProtocol.stub(gitboyBase + "/issues/13/labels", status: 200,
                             body: #"{"index":13,"state":"open","labels":[]}"#)
        _ = try await client.setLabels(["bug"], on: makeIssue(host: .testGitboy))
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["GET", "POST", "GET", "PUT"])
        XCTAssertTrue(StubURLProtocol.headers.suffix(2).allSatisfy { $0["Authorization"] == "Bearer fixture-access-2" })
    }

    func testOperationCannotFollowAnAccountSwitch() async throws {
        let client = GitboyClient(credential: SessionTests.valid(), session: StubURLProtocol.session())
        let operation = try await client.authorization()
        await client.setToken("another-account")
        do {
            _ = try await operation.resolve()
            XCTFail("The previous operation acquired the new account")
        } catch ForgeError.notSignedIn {}
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testGitboyClearsLabelsAndAssignees() async throws {
        let forge: any Forge = GitboyClient(host: .testGitboy, token: "test-token",
                                            session: StubURLProtocol.session())
        let issue = makeIssue(host: .testGitboy)
        let path = gitboyBase + "/issues/13"
        let clearedRow = #"{"index":13,"state":"open","labels":[],"assignees":[]}"#
        StubURLProtocol.stub(path + "/labels", status: 200, body: clearedRow)
        StubURLProtocol.stub(path + "/assignees", status: 200, body: clearedRow)

        let labels = try await forge.setLabels([], on: issue)
        let assigned = try await forge.setAssignees([], on: issue)

        XCTAssertTrue(labels.isEmpty)
        XCTAssertTrue(assigned.assignees.isEmpty)
        try assertRequests([
            ("PUT", path + "/labels", ["label_ids": [String]()]),
            ("PUT", path + "/assignees", ["usernames": [String]()]),
        ])
    }

    func testGitHubEditsAndTriagesSharedPullRequestNumber() async throws {
        let forge = makeGitHub()
        XCTAssertTrue(forge.capabilities.contains(.issueTriage))
        let issue = makeIssue(host: .github)
        let path = githubBase + "/issues/13"
        let label = #"{"name":"bug","color":"d73a4a","description":"Needs a fix"}"#
        let labelsFirst = githubBase + "/labels?per_page=100"
        let labelsNext = labelsFirst + "&page=2"
        let reactions = path + "/reactions"
        let reactionsFirst = reactions + "?per_page=100&content=%2B1"
        let reactionsNext = reactionsFirst + "&page=2"
        StubURLProtocol.stub(path, status: 200, body: """
        {"number":13,"title":"Revised","state":"open","pull_request":{},
         "html_url":"https://github.com/octo/app/pull/13"}
        """)
        StubURLProtocol.stub(path, status: 200, body: """
        {"number":13,"title":"Revised","body":"","state":"open","pull_request":{}}
        """)
        StubURLProtocol.stub(labelsFirst, status: 200,
                             headers: ["Link": "<\(labelsNext)>; rel=\"next\", <\(labelsNext)>; rel=\"last\""],
                             body: "[\(label)]")
        StubURLProtocol.stub(labelsNext, status: 200, body: """
        [{"name":"docs","color":"0075ca","description":null}]
        """)
        StubURLProtocol.stub(path + "/labels", status: 200, body: "[\(label)]")
        StubURLProtocol.stub(path, status: 200, body: """
        {"number":13,"state":"open","assignees":[{"login":"ada"}]}
        """)
        StubURLProtocol.stub(reactions, status: 201, body: """
        {"id":22,"user":{"login":"octo"},"content":"+1"}
        """)
        StubURLProtocol.stub("https://api.github.com/user", status: 200, body: #"{"login":"octo"}"#)
        StubURLProtocol.stub(reactionsFirst, status: 200, headers: ["Link": "<\(reactionsNext)>; rel=\"next\""],
                             body: #"[{"id":21,"user":{"login":"ada"},"content":"+1"}]"#)
        StubURLProtocol.stub(reactionsNext, status: 200, body: #"""
        [{"id":23,"user":{"login":"octo"},"content":"heart"},
         {"id":22,"user":{"login":"octo"},"content":"+1"}]
        """#)
        StubURLProtocol.stub(reactions + "/22", status: 204, body: "")

        let edited = try await forge.edit(issue, title: "Revised", body: nil)
        let clearedBody = try await forge.edit(edited, title: nil, body: "")
        let available = try await forge.labels(in: issue.repo)
        let selected = try await forge.setLabels(["bug"], on: issue)
        let assigned = try await forge.setAssignees(["ada"], on: issue)
        try await forge.react(.thumbsUp, to: issue)
        try await forge.unreact(.thumbsUp, from: issue)

        XCTAssertEqual(edited.title, "Revised")
        XCTAssertEqual(edited.webURL.path, "/octo/app/pull/13")
        XCTAssertEqual(clearedBody.title, "Revised")
        let bug = ForgeLabel(name: "bug", colorHex: "d73a4a", description: "Needs a fix")
        XCTAssertEqual(available, [bug, ForgeLabel(name: "docs", colorHex: "0075ca")])
        XCTAssertEqual(selected, [bug])
        XCTAssertEqual(assigned.assignees, ["ada"])
        try assertRequests([
            ("PATCH", path, ["title": "Revised"]),
            ("PATCH", path, ["body": ""]),
            ("GET", labelsFirst, nil),
            ("GET", labelsNext, nil),
            ("PUT", path + "/labels", ["labels": ["bug"]]),
            ("PATCH", path, ["assignees": ["ada"]]),
            ("POST", reactions, ["content": "+1"]),
            ("GET", "https://api.github.com/user", nil),
            ("GET", reactionsFirst, nil),
            ("GET", reactionsNext, nil),
            ("DELETE", reactions + "/22", nil),
        ])
    }

    func testGitHubUnreactLeavesOtherUsersReactionsAlone() async throws {
        let forge = makeGitHub()
        let path = githubBase + "/issues/13/reactions?per_page=100&content=heart"
        StubURLProtocol.stub("https://api.github.com/user", status: 200, body: #"{"login":"octo"}"#)
        StubURLProtocol.stub(path, status: 200,
                             body: #"[{"id":21,"user":{"login":"ada"},"content":"heart"}]"#)

        try await forge.unreact(.heart, from: makeIssue(host: .github))

        try assertRequests([
            ("GET", "https://api.github.com/user", nil),
            ("GET", path, nil),
        ])
    }

    private func makeGitHub() -> any Forge {
        GitHubForge(client: GitHubHTTPTransport(session: StubURLProtocol.session(), token: "test-token"))
    }

    private func makeIssue(host: ForgeHost) -> ForgeIssue {
        let repo = ForgeRepo(host: host, owner: "octo", name: "app", description: nil,
                             isPrivate: false, defaultBranch: "main", isArchived: false,
                             updatedAt: nil, webURL: host.webBase)
        return ForgeIssue(repo: repo, number: 13, title: "Original", author: "octo",
                          state: .open, labels: [], assignees: [], comments: 0,
                          updatedAt: nil, webURL: host.webBase)
    }

    private func assertRequests(_ expected: [(String, String, [String: Any]?)],
                                file: StaticString = #filePath, line: UInt = #line) throws {
        let requests = StubURLProtocol.requests
        let bodies = StubURLProtocol.bodies
        XCTAssertEqual(requests.map(\.method), expected.map { $0.0 }, file: file, line: line)
        XCTAssertEqual(requests.map(\.url), expected.map { $0.1 }, file: file, line: line)
        for (request, body) in zip(expected, bodies) {
            if let fields = request.2 {
                let json = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? NSDictionary
                XCTAssertEqual(json, fields as NSDictionary, file: file, line: line)
            } else {
                XCTAssertTrue(body.isEmpty, file: file, line: line)
            }
        }
    }
}
