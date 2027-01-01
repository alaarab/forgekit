import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ForgeKit

final class ForgeCodeTests: XCTestCase {
    private let ref = "work/café+docs"
    private let path = "café files/guide +#.md"
    private let diff = "diff --git a/guide.md b/guide.md\n@@ -1 +1 @@\n-old\n+new\n"

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func makeForge(_ host: ForgeHost) -> (any Forge, ForgeRepo) {
        let repo = ForgeRepo(host: host, owner: "octo", name: "app", description: nil, isPrivate: true,
                             defaultBranch: "main", isArchived: false, updatedAt: nil, webURL: host.webBase)
        let session = StubURLProtocol.session()
        if host.kind == .gitboy {
            return (GitboyClient(host: host, token: "test-token", session: session), repo)
        }
        return (GitHubForge(client: GitHubHTTPTransport(session: session, token: "test-token")), repo)
    }

    private func query(_ requestIndex: Int) throws -> [String: String] {
        let request = StubURLProtocol.requests[requestIndex]
        let parts = try XCTUnwrap(URLComponents(string: request.url))
        return Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }

    private func gitboyCommit(_ sha: String) -> String {
        """
        {"sha":"\(sha)","message":"Update guide","parents":["parent"],
         "author_name":"Ada","author_email":"ada@example.com","authored_at":"2026-10-01T12:00:00.000Z",
         "committer_name":"Grace","committer_email":"grace@example.com","committed_at":"2026-10-02T12:00:00.000Z"}
        """
    }

    private func githubCommit(_ sha: String) -> String {
        """
        {"sha":"\(sha)","parents":[{"sha":"parent"}],"author":null,
         "commit":{"message":"Update guide","author":{"name":"Ada","email":"ada@example.com","date":"2026-10-01T12:00:00Z"},
                   "committer":{"name":"Grace","email":"grace@example.com","date":"2026-10-02T12:00:00Z"}}}
        """
    }

    func testGitboyTreeAndMediaPreservePathsAndBoundBytes() async throws {
        let (forge, repo) = makeForge(.testGitboy)
        StubURLProtocol.stub("/api/v1/repos/octo/app/tree", status: 200, body: """
        {"path":"café files","ref":"refs/heads/work/café+docs","sha":"head","readme":null,"entries":[
           {"name":"guide +#.md","path":"\(path)","type":"blob","mode":"100644","size":6,"sha":"blob"},
           {"name":"src","path":"café files/src","type":"tree","mode":"040000","size":null,"sha":"tree"},
           {"name":"link","path":"café files/link","type":"blob","mode":"120000","size":8,"sha":"link"},
           {"name":"lib","path":"café files/lib","type":"commit","mode":"160000","size":null,"sha":"submodule"}]}
        """)
        let media = "/api/v1/repos/octo/app/media"
        StubURLProtocol.stub(media, status: 200, headers: ["Content-Length": "6"], body: "a😀b")
        StubURLProtocol.stub(media, status: 200, body: "a\0b")
        StubURLProtocol.stub(media, status: 200, body: "1234")

        let entries = try await forge.tree(in: repo, ref: ref, path: "café files")
        XCTAssertTrue(forge.capabilities.contains(.codeBrowsing))
        XCTAssertEqual(ForgeCapabilities.codeBrowsing.rawValue, 1 << 24)
        XCTAssertEqual(entries.map(\.kind), [.file, .dir, .symlink, .submodule])
        XCTAssertEqual(entries.first, ForgeTreeEntry(name: "guide +#.md", path: path, kind: .file, size: 6, sha: "blob"))
        XCTAssertEqual(try query(0), ["ref": ref, "path": "café files"])

        let preview = try await forge.file(in: repo, ref: ref, path: path, maxBytes: 4)
        XCTAssertEqual(preview.data, Data("a😀b".utf8.prefix(4)))
        XCTAssertEqual(preview.size, 6)
        XCTAssertEqual(preview.text, "a")
        XCTAssertTrue(preview.isTruncated)
        XCTAssertFalse(preview.isBinary)
        XCTAssertEqual(try query(1), ["ref": ref, "path": path])
        XCTAssertTrue(StubURLProtocol.requests[1].url.contains("%2B"))

        let binary = try await forge.file(in: repo, path: "binary")
        XCTAssertEqual(binary.data, Data([97, 0, 98]))
        XCTAssertEqual(binary.ref, "main")
        XCTAssertTrue(binary.isBinary)
        XCTAssertFalse(binary.isTruncated)
        XCTAssertNil(binary.text)
        let exact = try await forge.file(in: repo, ref: nil, path: "exact", maxBytes: 4)
        XCTAssertEqual(exact.data.count, 4)
        XCTAssertFalse(exact.isTruncated)
    }

    func testGitHubTreeAndInlineFileDecodeContentsAndEncodePathSegments() async throws {
        let (forge, repo) = makeForge(.github)
        let directory = "/repos/octo/app/contents/caf%C3%A9%20files"
        let file = directory + "/guide%20%2B%23.md"
        StubURLProtocol.stub(directory + "?", status: 200, body: """
        [{"name":"guide +#.md","path":"\(path)","type":"file","size":3,"sha":"blob"},
         {"name":"src","path":"café files/src","type":"dir","size":0,"sha":"tree"},
         {"name":"link","path":"café files/link","type":"symlink","size":8,"sha":"link"},
         {"name":"lib","path":"café files/lib","type":"file","size":0,"sha":"submodule","download_url":null},
         {"name":"empty","path":"café files/empty","type":"file","size":0,"sha":"empty","download_url":"https://raw.example/empty"}]
        """)
        StubURLProtocol.stub(file + "?", status: 200, body: """
        {"type":"file","path":"\(path)","size":3,"encoding":"base64","content":"w6kK\\n"}
        """)
        StubURLProtocol.stub("/contents/binary", status: 200, body: """
        {"type":"file","path":"binary","size":3,"encoding":"base64","content":"YQBi"}
        """)
        let entries = try await forge.tree(in: repo, ref: ref, path: "café files")
        XCTAssertTrue(forge.capabilities.contains(.codeBrowsing))
        XCTAssertEqual(entries.map(\.kind), [.file, .dir, .symlink, .submodule, .file])
        XCTAssertNil(entries[1].size)
        XCTAssertEqual(try query(0), ["ref": ref])

        let text = try await forge.file(in: repo, ref: ref, path: path, maxBytes: 3)
        XCTAssertEqual(text.path, path)
        XCTAssertEqual(text.text, "é\n")
        XCTAssertEqual(text.size, 3)
        XCTAssertFalse(text.isTruncated)
        XCTAssertEqual(try query(1), ["ref": ref])

        let binary = try await forge.file(in: repo, path: "binary")
        XCTAssertEqual(binary.data, Data([97, 0, 98]))
        XCTAssertTrue(binary.isBinary)
    }

    func testGitHubRawFallbackReadsOnlyTheFilePrefix() async throws {
        let (forge, repo) = makeForge(.github)
        let route = "/repos/octo/app/contents/archive"
        StubURLProtocol.stub(route, status: 200, body: """
        {"type":"file","path":"archive","size":2000000,"encoding":"none","content":""}
        """)
        // The server has more bytes to send but keeps the response open.
        StubURLProtocol.stub(route, status: 200, headers: ["Content-Length": "2000000"],
                             body: "0123" + String(repeating: "x", count: 64 * 1024), completes: false)
        let returned = expectation(description: "The preview returns before the server finishes")
        let ref = self.ref
        let request = Task {
            defer { returned.fulfill() }
            return try await forge.file(in: repo, ref: ref, path: "archive", maxBytes: 4)
        }
        await fulfillment(of: [returned], timeout: 3)
        request.cancel()
        let preview = try await request.value
        XCTAssertEqual(preview.data, Data("0123".utf8))
        XCTAssertTrue(preview.isTruncated)
        XCTAssertEqual(preview.size, 2_000_000)
        XCTAssertEqual(StubURLProtocol.headers.map { $0["Accept"] },
                       ["application/vnd.github.object+json", "application/vnd.github.raw+json"])
        XCTAssertEqual(try query(1), ["ref": ref])
    }

    func testReadmeReturnsNilFor404AndDecodesEachHostsContent() async throws {
        let gitboy = makeForge(.testGitboy)
        let github = makeForge(.github)
        let gitboyRoute = "gitboy.example.com/api/v1/repos/octo/app/readme"
        let githubRoute = "api.github.com/repos/octo/app/readme"
        StubURLProtocol.stub(gitboyRoute, status: 404, body: #"{"message":"README not found"}"#)
        StubURLProtocol.stub(githubRoute, status: 404, body: #"{"message":"Not Found"}"#)
        StubURLProtocol.stub(gitboyRoute, status: 200, body: """
        {"path":"README.md","sha":"blob","size":6,"encoding":"utf-8","binary":false,"content":"# App\\n"}
        """)
        StubURLProtocol.stub(githubRoute, status: 200, body: """
        {"type":"file","path":"docs/README.md","size":6,"encoding":"base64","content":"IyBBcHAK"}
        """)

        for (forge, repo) in [gitboy, github] {
            let missing = try await forge.readme(in: repo, ref: nil)
            XCTAssertNil(missing)
        }
        let gitboyReadme = try await gitboy.0.readme(in: gitboy.1, ref: ref)
        XCTAssertEqual(gitboyReadme?.path, "README.md")
        XCTAssertEqual(gitboyReadme?.text, "# App\n")
        let githubReadme = try await github.0.readme(in: github.1, ref: ref)
        XCTAssertEqual(githubReadme?.path, "docs/README.md")
        XCTAssertEqual(githubReadme?.text, "# App\n")
        XCTAssertEqual(try query(2), ["ref": ref])
        XCTAssertEqual(try query(3), ["ref": ref])

        StubURLProtocol.stub(gitboyRoute + "?ref=denied", status: 403, body: #"{"error":"Token requires read:repo"}"#)
        do {
            _ = try await gitboy.0.readme(in: gitboy.1, ref: "denied")
            XCTFail("Expected the repository scope error")
        } catch let error as ForgeError {
            XCTAssertEqual(error, .missingScope("read:repo"))
        }
    }

    func testGitboyEmptyCursorsEndPagination() async throws {
        let (forge, repo) = makeForge(.testGitboy)
        StubURLProtocol.stub("/branches", status: 200, body: #"{"branches":[],"next_cursor":""}"#)
        StubURLProtocol.stub("/notifications", status: 200, body: #"{"items":[],"next_cursor":""}"#)
        let branches = try await forge.branches(in: repo, cursor: nil)
        XCTAssertNil(branches.next)
        let inbox = try await forge.notifications(unreadOnly: false, cursor: nil)
        XCTAssertNil(inbox.next)
        var list = ForgePagedList<ForgeNotification>()
        list.append(inbox)
        XCTAssertFalse(list.hasMore)
    }

    func testTreeAndPreviewsPinTheReportedDefaultEvenWhenTheServerDefaultChanges() async throws {
        for host in [ForgeHost.testGitboy, .github] {
            StubURLProtocol.reset()
            let (forge, repo) = makeForge(host)
            let tree = host == .github ? "/contents" : "/tree"
            StubURLProtocol.stub(tree, status: 200, body: host == .github ? "[]" : #"{"entries":[]}"#)
            _ = try await forge.tree(in: repo, ref: nil, path: "")
            XCTAssertEqual(try query(0)["ref"], "main")
            let file = host == .github ? "/contents/doc" : "/media"
            for branch in ["release", "main"] {
                let suffix = branch == "main" ? "?ref=main" : ""
                let encoded = Data(branch.utf8).base64EncodedString()
                let blob = """
                {"type":"file","path":"doc","size":\(branch.utf8.count),"encoding":"base64","content":"\(encoded)"}
                """
                StubURLProtocol.stub(file + suffix, status: 200, body: host == .github ? blob : branch)
                StubURLProtocol.stub("/readme" + suffix, status: 200, body: blob)
            }
            let preview = try await forge.file(in: repo, ref: nil, path: "doc", maxBytes: 32)
            let readme = try await forge.readme(in: repo, ref: nil)
            for (index, result) in [preview, try XCTUnwrap(readme)].enumerated() {
                XCTAssertEqual(try query(index + 1)["ref"], "main")
                XCTAssertEqual(result.ref, "main")
                XCTAssertEqual(result.text, "main")
            }
        }
    }

    func testGitHubRawReadmeUsesTheSameDefaultAsMetadata() async throws {
        let (forge, repo) = makeForge(.github)
        StubURLProtocol.stub("/readme", status: 200, body: """
        {"type":"file","path":"docs/README.md","size":4,"encoding":"none"}
        """)
        StubURLProtocol.stub("/contents/docs/README.md?ref=main", status: 200, body: "main")
        let readme = try await forge.readme(in: repo, ref: nil)
        XCTAssertEqual(readme?.text, "main")
        XCTAssertEqual(readme?.ref, "main")
        XCTAssertEqual(try query(0)["ref"], "main")
        XCTAssertEqual(try query(1)["ref"], "main")
    }

    func testGitboyPagesBranchesAndPeeledTags() async throws {
        let (forge, repo) = makeForge(.testGitboy)
        StubURLProtocol.stub("/branches", status: 200, body: """
        {"branches":[{"name":"\(ref)","sha":"tip","commit_sha":"tip","default":false,"protected":false}],"next_cursor":"\(ref)"}
        """)
        StubURLProtocol.stub("/branches", status: 200, body: """
        {"branches":[{"name":"main","sha":"head","commit_sha":"head","default":true,"protected":true}],"next_cursor":null}
        """)
        let tags = (0...50).map { #"{"name":"release-\#($0)","sha":"tag-object","commit_sha":"commit-\#($0)"}"# }
        for _ in 0..<2 {
            StubURLProtocol.stub("/tags", status: 200, body: #"{"tags":[\#(tags.joined(separator: ","))]}"#)
        }

        let branches = try await forge.branches(in: repo, cursor: nil)
        XCTAssertEqual(branches.next, ref)
        let moreBranches = try await forge.branches(in: repo, cursor: try XCTUnwrap(branches.next))
        XCTAssertEqual(moreBranches.items, [ForgeBranch(name: "main", sha: "head", isDefault: true, isProtected: true)])
        XCTAssertNil(moreBranches.next)
        XCTAssertEqual(try query(1), ["cursor": ref, "details": "true"])

        let first = try await forge.tags(in: repo, cursor: nil)
        XCTAssertEqual(first.items.count, 50)
        let last = try await forge.tags(in: repo, cursor: try XCTUnwrap(first.next))
        XCTAssertEqual(last.items, [ForgeTag(name: "release-50", sha: "commit-50")])
        XCTAssertNil(last.next)
    }

    func testGitHubPagesShortBranchAndTagListsUsingLinkHeaders() async throws {
        let (forge, repo) = makeForge(.github)
        for route in ["branches", "tags"] {
            let link = "<https://api.github.com/repositories/15/\(route)?page=2&per_page=50>; rel=\"next\""
            StubURLProtocol.stub("/\(route)?per_page=50&page=1", status: 200, headers: ["Link": link],
                                 body: #"[{"name":"main","commit":{"sha":"head"},"protected":true}]"#)
            StubURLProtocol.stub("/\(route)?per_page=50&page=2", status: 200,
                                 body: #"[{"name":"other","commit":{"sha":"tip"},"protected":false}]"#)
        }

        let branches = try await forge.branches(in: repo, cursor: nil)
        XCTAssertEqual(branches.items, [ForgeBranch(name: "main", sha: "head", isDefault: true, isProtected: true)])
        let nextBranches = try await forge.branches(in: repo, cursor: try XCTUnwrap(branches.next))
        XCTAssertEqual(nextBranches.items.first?.name, "other")
        XCTAssertNil(nextBranches.next)

        let tags = try await forge.tags(in: repo, cursor: nil)
        XCTAssertEqual(tags.items, [ForgeTag(name: "main", sha: "head")])
        let nextTags = try await forge.tags(in: repo, cursor: try XCTUnwrap(tags.next))
        XCTAssertEqual(nextTags.items, [ForgeTag(name: "other", sha: "tip")])
        XCTAssertNil(nextTags.next)
    }

    func testGitboyCommitPagesAndInlineDiffUseTheServerFields() async throws {
        let (forge, repo) = makeForge(.testGitboy)
        let commits = (0..<30).map { gitboyCommit("commit-\($0)") }.joined(separator: ",")
        StubURLProtocol.stub("/commits?", status: 200, body: """
        {"commits":[\(commits)],"page":1,"per_page":30}
        """)
        StubURLProtocol.stub("/commits?", status: 200, body: """
        {"commits":[\(gitboyCommit("last"))],"page":2,"per_page":30}
        """)
        let detail = String(gitboyCommit("last").dropLast()) + #","diff":"diff --git a/guide.md b/guide.md\n@@ -1 +1 @@\n-old\n+new\n","files":[{"status":"M","path":"guide.md"}]}"#
        StubURLProtocol.stub("/commit/last", status: 200, body: detail)

        let first = try await forge.commits(in: repo, ref: ref, path: path, cursor: nil)
        XCTAssertEqual(first.items.count, 30)
        let last = try await forge.commits(in: repo, ref: ref, path: path, cursor: try XCTUnwrap(first.next))
        XCTAssertEqual(last.items.map(\.sha), ["last"])
        XCTAssertNil(last.next)
        XCTAssertEqual(try query(1), ["ref": ref, "path": path, "page": "2"])
        let result = try await forge.commit(in: repo, sha: "last")
        XCTAssertEqual(result.commit, last.items.first)
        XCTAssertEqual(result.commit.authorEmail, "ada@example.com")
        XCTAssertEqual(result.commit.parents, ["parent"])
        XCTAssertEqual(result.commit.authoredAt?.timeIntervalSince1970, 1_790_856_000)
        XCTAssertEqual(result.commit.committedAt?.timeIntervalSince(result.commit.authoredAt ?? .distantPast), 86_400)
        XCTAssertEqual(result.diff, diff)
    }

    func testGitHubKeepsCommitFiltersAndNegotiatesDiffAtTheResolvedSHA() async throws {
        let (forge, repo) = makeForge(.github)
        let link = "<https://api.github.com/repos/octo/app/commits?page=2>; rel=\"next\""
        StubURLProtocol.stub("/commits?", status: 200, headers: ["Link": link], body: "[\(githubCommit("first"))]")
        StubURLProtocol.stub("/commits?", status: 200, body: "[\(githubCommit("last"))]")
        StubURLProtocol.stub("/commits/short", status: 200, body: githubCommit("last"))
        StubURLProtocol.stub("/commits/last", status: 200, body: diff)

        let first = try await forge.commits(in: repo, ref: ref, path: path, cursor: nil)
        let last = try await forge.commits(in: repo, ref: ref, path: path, cursor: try XCTUnwrap(first.next))
        XCTAssertEqual(last.items.map(\.sha), ["last"])
        XCTAssertNil(last.next)
        XCTAssertEqual(try query(1), ["sha": ref, "path": path, "per_page": "50", "page": "2"])
        let result = try await forge.commit(in: repo, sha: "short")
        XCTAssertEqual(result.commit, last.items.first)
        XCTAssertEqual(result.commit.authorName, "Ada")
        XCTAssertEqual(result.commit.authorEmail, "ada@example.com")
        XCTAssertEqual(result.commit.parents, ["parent"])
        XCTAssertEqual(result.commit.committedAt?.timeIntervalSince(result.commit.authoredAt ?? .distantPast), 86_400)
        XCTAssertEqual(result.diff, diff)
        XCTAssertEqual(StubURLProtocol.headers.last?["Accept"], "application/vnd.github.diff")
    }
}
