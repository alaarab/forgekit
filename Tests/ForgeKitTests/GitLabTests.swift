import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ForgeKit

final class GitLabTests: XCTestCase {
    private let blob = String(repeating: "a", count: 40)

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    private func files(_ address: String = "https://gitlab.example.org:8443/code/",
                       beforeRequest: @escaping @Sendable (Bool) throws -> Void = { _ in }) throws -> GitLabFiles {
        try GitLabFiles(instance: XCTUnwrap(URL(string: address)), session: StubURLProtocol.session(),
                        blobID: { data, _ in "id-" + String(decoding: data, as: UTF8.self) },
                        beforeRequest: beforeRequest) { "fixture" }
    }

    private func assertThrows(_ expected: GitLabError, _ work: () async throws -> Void, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("Expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? GitLabError, expected, line: line)
        }
    }

    func testProjectAndFilePathsAreOneSegmentEach() async throws {
        StubURLProtocol.stub("/files/", status: 200,
                             body: #"{"blob_id":"one","encoding":"base64","content":"\#(Data("note".utf8).base64EncodedString())"}"#)
        let file = try await files().file(owner: "group/sub", repo: "notes", path: "a/b + #%.md", ref: "feature/+1")
        XCTAssertEqual(file, GitLabFiles.File(data: Data("note".utf8), id: "one"))
        XCTAssertEqual(StubURLProtocol.requests.first?.url, "https://gitlab.example.org:8443/code/api/v4/projects/"
            + "group%2Fsub%2Fnotes/repository/files/a%2Fb%20%2B%20%23%25.md?ref=feature%2F%2B1")
        XCTAssertEqual(StubURLProtocol.headers.first?["Authorization"], "Bearer fixture")
    }

    func testMissingFileIsNilAndUnsafePathIsNeverSent() async throws {
        let client = try files()
        let missing = try await client.file(owner: "group", repo: "notes", path: "gone.md", ref: "main")
        XCTAssertNil(missing)
        for path in ["../x", "/x", "a//b", "a\\b"] {
            await assertThrows(.invalidResponse) {
                _ = try await client.file(owner: "group", repo: "notes", path: path, ref: "main")
            }
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testTreeFollowsPagesAndRefusesOneThatMoved() async throws {
        let client = try files()
        StubURLProtocol.stub("&page=1", status: 200, headers: ["X-Next-Page": "2"], body: #"[{"id":"1","type":"blob","path":"a"}]"#)
        StubURLProtocol.stub("&page=2", status: 200, headers: ["X-Next-Page": ""], body: #"[{"id":"2","type":"blob","path":"b"}]"#)
        StubURLProtocol.stub("&page=2", status: 200, headers: ["X-Next-Page": ""], body: #"[{"id":"1","type":"blob","path":"a"}]"#)
        let tree = try await client.tree(owner: "group", repo: "notes", ref: "tip")
        XCTAssertEqual(tree.map(\.path), ["a", "b"])
        await assertThrows(.invalidResponse) { _ = try await client.tree(owner: "group", repo: "notes", ref: "tip") }
    }

    func testWriteNamesTheCommitItReplaces() async throws {
        StubURLProtocol.stub("/files/", status: 200, headers: ["X-Gitlab-Blob-Id": blob, "X-Gitlab-Last-Commit-Id": "last"])
        StubURLProtocol.stub("/files/", status: 200)
        let receipt = try await files().write(owner: "group", repo: "notes", path: "a.md", branch: "main",
                                              content: Data("new".utf8), message: "Update", replacing: blob)
        XCTAssertEqual(receipt, GitLabFiles.Receipt(blob: "id-new", commit: nil))
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["HEAD", "PUT"])
        let body = try JSONSerialization.jsonObject(with: Data(StubURLProtocol.bodies[1].utf8)) as? [String: String]
        XCTAssertEqual(body?["last_commit_id"], "last")
    }

    func testChangedFileIsNeverOverwritten() async throws {
        let client = try files()
        let blob = blob
        let write = {
            _ = try await client.write(owner: "group", repo: "notes", path: "a.md", branch: "main",
                                       content: Data("new".utf8), message: "Update", replacing: blob)
        }
        StubURLProtocol.stub("/files/", status: 200, headers: ["X-Gitlab-Blob-Id": "other", "X-Gitlab-Last-Commit-Id": "last"])
        await assertThrows(.conflict(path: "a.md"), write)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)

        // Moved between the look and the write: GitLab only says 400.
        StubURLProtocol.reset()
        StubURLProtocol.stub("/files/", status: 200, headers: ["X-Gitlab-Blob-Id": blob, "X-Gitlab-Last-Commit-Id": "last"])
        StubURLProtocol.stub("/files/", status: 400)
        StubURLProtocol.stub("/files/", status: 200, headers: ["X-Gitlab-Blob-Id": "other", "X-Gitlab-Last-Commit-Id": "winner"])
        await assertThrows(.conflict(path: "a.md"), write)
    }

    func testRefusedWriteIsNotSent() async throws {
        struct Paused: Error {}
        StubURLProtocol.stub("/files/", status: 200, headers: ["X-Gitlab-Blob-Id": blob, "X-Gitlab-Last-Commit-Id": "last"])
        let client = try files { isWrite in if isWrite { throw Paused() } }
        do {
            try await client.write(owner: "group", repo: "notes", path: "a.md", branch: "main", content: nil,
                                   message: "Delete", replacing: blob)
            XCTFail("The write was sent")
        } catch is Paused {}
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["HEAD"])
    }

    func testLargeBlobStopsAtTheLimit() async throws {
        StubURLProtocol.stub("/raw", status: 200, body: "12345")
        StubURLProtocol.stub("/raw", status: 200, body: "123456")
        let client = try files()
        let data = try await client.blob(owner: "group", repo: "notes", id: blob, limit: 5)
        XCTAssertEqual(data.count, 5)
        await assertThrows(.tooLarge(limit: 5)) {
            _ = try await client.blob(owner: "group", repo: "notes", id: self.blob, limit: 5)
        }
    }

    func testOnlyAnHTTPSAddressGetsTheToken() {
        for address in ["http://gitlab.example.org", "https://user:pass@gitlab.example.org", "https://gitlab.example.org/?a=b"] {
            XCTAssertThrowsError(try files(address), address)
        }
    }

    func testSignInTakesOnlyItsOwnCallback() async throws {
        let signIn = try GitLabSignIn(instance: XCTUnwrap(URL(string: "https://gitlab.example.org")), clientID: "client",
                                      redirectURI: "app://gitlab/callback")
        let query = URLComponents(url: signIn.url, resolvingAgainstBaseURL: false)?.queryItems
        let state = try XCTUnwrap(query?.first { $0.name == "state" }?.value)
        for wrong in ["app://gitlab/callback?code=one&state=other", "app://gitlab/callback?code=one&code=two&state=\(state)",
                      "app://gitlab/other?code=one&state=\(state)", "app://gitlab/callback?state=\(state)",
                      "other://gitlab/callback?code=one&state=\(state)"] {
            XCTAssertFalse(signIn.matches(try XCTUnwrap(URL(string: wrong))), wrong)
        }
        StubURLProtocol.stub("/oauth/token", status: 200, body: #"{"access_token":"a","refresh_token":"r","expires_in":7200}"#)
        let callback = try XCTUnwrap(URL(string: "app://gitlab/callback?code=one&state=\(state)"))
        let grant = try await signIn.grant(from: callback, session: StubURLProtocol.session())
        XCTAssertEqual(grant.refreshToken, "r")
        XCTAssertTrue(StubURLProtocol.bodies[0].contains("code_verifier="))
        XCTAssertFalse(StubURLProtocol.bodies[0].contains("client_secret"))
    }

    func testOnlyARefusedRenewalEndsTheSignIn() async throws {
        let instance = try XCTUnwrap(URL(string: "https://gitlab.example.org"))
        let cases: [(Int, String, [String: String], GitLabError)] = [
            (400, #"{"error":"invalid_grant"}"#, [:], .authorizationRejected),
            (401, "", [:], .authorizationRejected),
            (400, #"{"error":"invalid_request"}"#, [:], .server(status: 400, message: nil)),
            (429, "", ["Retry-After": "30"], .rateLimited(retryAfter: 30)),
            (503, "<html>", [:], .server(status: 503, message: nil))
        ]
        for (status, body, headers, expected) in cases {
            StubURLProtocol.reset()
            StubURLProtocol.stub("/oauth/token", status: status, headers: headers, body: body)
            await assertThrows(expected) {
                _ = try await GitLabSignIn.refresh("old", instance: instance, clientID: "client",
                                                   redirectURI: "app://gitlab/callback", session: StubURLProtocol.session())
            }
        }
    }

    func testAGrantInTextHoldsNoToken() {
        let grant = GitLabGrant(accessToken: "secret-a", refreshToken: "secret-r", expiresAt: Date())
        for text in ["\(grant)", String(reflecting: grant), "\([grant])"] { XCTAssertFalse(text.contains("secret"), text) }
    }
}
