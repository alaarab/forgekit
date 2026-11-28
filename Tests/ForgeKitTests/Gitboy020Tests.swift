import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ForgeKit

final class Gitboy020Tests: XCTestCase {
    private let headSHA = String(repeating: "a", count: 40)
    private let newSHA = String(repeating: "b", count: 40)
    private let baseSHA = String(repeating: "c", count: 40)
    private let api = "https://gitboy.example.com/api/v1"

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func repo(_ host: ForgeHost = .testGitboy) -> ForgeRepo {
        ForgeRepo(host: host, owner: "octo", name: "app", description: nil,
                  isPrivate: false, defaultBranch: "main", isArchived: false, updatedAt: nil,
                  webURL: host.webBase.appendingPathComponent("octo/app"))
    }

    private func gitboy() -> GitboyClient {
        GitboyClient(host: .testGitboy, token: "test-token", session: StubURLProtocol.session())
    }

    private func body(at index: Int = 0) throws -> [String: Any] {
        let recorded = try XCTUnwrap(StubURLProtocol.bodies.dropFirst(index).first)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(recorded.utf8)) as? [String: Any])
    }

    func testBranchStatusReadsTheNamedBranchAndItsActivity() async throws {
        let branch = "topic/ship+ci"
        let path = "/repos/octo/app/status?branch=topic/ship%2Bci"
        StubURLProtocol.stub(path, status: 200, body: """
        {"branch":"\(branch)","sha":"\(headSHA)","subject":"Ship CI","default_branch":"main",
         "ahead":3,"behind":null,"protected":true,
         "pull_request":{"index":23,"title":"Ship CI","state":"open","draft":true,"base_branch":"main",
          "status":"mergeable","checked_head_sha":"\(baseSHA)","review_decision":"review_required",
          "merge_blockers":["Review required"],"auto_merge":{"method":"squash","head_sha":"\(headSHA)",
          "state":"pending","reason":null,"next_attempt_at":null,"created_at":"2026-11-01T00:00:00.000Z",
          "updated_at":"2026-11-01T00:00:00.000Z","actor_username":"octo"}},
         "pipeline":{"iid":41,"status":"running","sha":"\(headSHA)","created_at":"2026-11-01T00:00:00.000Z",
          "jobs":{"total":5,"success":2,"failed":1,"running":1,"pending":1}}}
        """)
        let client: any Forge = gitboy()
        XCTAssertTrue(client.capabilities.contains(.hasBranchStatus))
        XCTAssertEqual(ForgeCapabilities.hasBranchStatus.rawValue, 1 << 18)

        let status = try await client.branchStatus(in: repo(), branch: branch)

        XCTAssertEqual(StubURLProtocol.requests.first?.method, "GET")
        XCTAssertEqual(StubURLProtocol.requests.first?.url, api + path)
        XCTAssertEqual(status.branch, branch)
        XCTAssertEqual(status.sha, headSHA)
        XCTAssertEqual(status.subject, "Ship CI")
        XCTAssertEqual(status.defaultBranch, "main")
        XCTAssertEqual(status.ahead, 3)
        XCTAssertNil(status.behind)
        XCTAssertTrue(status.isProtected)
        XCTAssertEqual(status.pullRequest?.number, 23)
        XCTAssertEqual(status.pullRequest?.checkedHeadSHA, baseSHA)
        XCTAssertEqual(status.pullRequest?.mergeBlockers, ["Review required"])
        XCTAssertEqual(status.pullRequest?.autoMerge?.requestedBy, "octo")
        XCTAssertEqual(status.pipeline?.number, 41)
        XCTAssertEqual(status.pipeline?.jobs.pending, 1)
        XCTAssertEqual(status.pipeline?.createdAt.timeIntervalSince1970, 1793491200)
    }

    func testRebasePinsTheExpectedHeadAndDecodesTheResult() async throws {
        let path = "/repos/octo/app/branches/topic%2Fship/rebase"
        StubURLProtocol.stub(path, status: 200, body: """
        {"branch":"topic/ship","old_sha":"\(headSHA)","new_sha":"\(newSHA)","onto_sha":"\(baseSHA)",
         "commits":2,"up_to_date":false,"canceled_auto_merges":[23]}
        """)
        let client: any Forge = gitboy()
        XCTAssertTrue(client.capabilities.contains(.canRebaseBranch))
        XCTAssertEqual(ForgeCapabilities.canRebaseBranch.rawValue, 1 << 19)

        let result = try await client.rebaseBranch(in: repo(), branch: "topic/ship", onto: "next",
                                                   expectedHeadSHA: headSHA)

        XCTAssertEqual(StubURLProtocol.requests.first?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.first?.url, api + path)
        XCTAssertEqual(try body() as? [String: String], ["onto": "next", "expected_head_sha": headSHA])
        XCTAssertEqual(result.branch, "topic/ship")
        XCTAssertEqual(result.oldSHA, headSHA)
        XCTAssertEqual(result.newSHA, newSHA)
        XCTAssertEqual(result.ontoSHA, baseSHA)
        XCTAssertEqual(result.commits, 2)
        XCTAssertFalse(result.wasUpToDate)
        XCTAssertEqual(result.canceledAutoMerges, [23])
    }

    func testRunnerListDecodesLoadAndHoldFromNewRowsAndToleratesOldRows() async throws {
        StubURLProtocol.stub("/user/runners", status: 200, body: """
        [{"id":"mac","name":"Mac","status":"online","load_reported_at":"2026-11-01T00:00:00.000Z",
          "load_score":1.25,"placement_score":1.75,"hold_reason":"on battery",
          "load":{"cpus":10,"load1":2.5,"memory_total":34359738368,"memory_available":17179869184,
                  "running_jobs":1,"capacity":2,"interactive":false,"on_battery":true}},
         {"id":"older","name":"Older runner","status":"offline"}]
        """)
        let runners = try await gitboy().runners(.mine)

        XCTAssertEqual(StubURLProtocol.requests.first?.url, api + "/user/runners")
        let loaded = try XCTUnwrap(runners.first { $0.runnerID == "mac" })
        XCTAssertEqual(loaded.load, ForgeRunnerLoad(cpus: 10, load1: 2.5, memoryTotal: 34359738368,
                                                    memoryAvailable: 17179869184, runningJobs: 1,
                                                    capacity: 2, interactive: false, onBattery: true))
        XCTAssertEqual(loaded.loadReportedAt?.timeIntervalSince1970, 1793491200)
        XCTAssertEqual(loaded.loadScore, 1.25)
        XCTAssertEqual(loaded.placementScore, 1.75)
        XCTAssertEqual(loaded.holdReason, "on battery")
        let older = try XCTUnwrap(runners.first { $0.runnerID == "older" })
        XCTAssertNil(older.load)
        XCTAssertNil(older.loadReportedAt)
        XCTAssertNil(older.loadScore)
        XCTAssertNil(older.placementScore)
        XCTAssertNil(older.holdReason)
    }

    func testSnapshotSendsWorkingTreeChangesAndReturnsThePipeline() async throws {
        let path = "/repos/octo/app/snapshots"
        let webURL = "https://gitboy.example.com/octo/app/pipelines/42"
        StubURLProtocol.stub(path, status: 201, body: """
        {"sha":"\(newSHA)","tree":"\(headSHA)","ref":"snapshot/laptop",
         "pipeline":{"iid":42,"status":"queued","html_url":"\(webURL)"},"reused":false}
        """)
        let client: any Forge = gitboy()
        XCTAssertTrue(client.capabilities.contains(.canTestSnapshots))
        XCTAssertEqual(ForgeCapabilities.canTestSnapshots.rawValue, 1 << 20)
        let run = try await client.testSnapshot(in: repo(), baseSHA: baseSHA, changes: [
            .text(path: "script.sh", content: "exit 0", executable: true),
            .binary(path: "binary.dat", content: Data([0, 255])),
            .blob(path: "copied.txt", sha: headSHA),
            .delete(path: "obsolete.txt"),
        ], message: "Test locally", workspace: "laptop")

        XCTAssertEqual(StubURLProtocol.requests.first?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.first?.url, api + path)
        let payload = try body()
        XCTAssertEqual(Set(payload.keys), ["base_sha", "changes", "message", "workspace"])
        XCTAssertEqual(payload["base_sha"] as? String, baseSHA)
        XCTAssertEqual(payload["message"] as? String, "Test locally")
        XCTAssertEqual(payload["workspace"] as? String, "laptop")
        let changes = try XCTUnwrap(payload["changes"] as? [[String: Any]]).map(NSDictionary.init(dictionary:))
        XCTAssertEqual(changes, [
            ["path": "script.sh", "content": "exit 0", "encoding": "utf-8", "executable": true],
            ["path": "binary.dat", "content": "AP8=", "encoding": "base64"],
            ["path": "copied.txt", "blob": headSHA],
            ["path": "obsolete.txt", "delete": true],
        ].map(NSDictionary.init(dictionary:)))
        XCTAssertEqual(run?.runID, "42")
        XCTAssertEqual(run?.sha, newSHA)
        XCTAssertEqual(run?.branch, "snapshot/laptop")
        XCTAssertEqual(run?.event, "snapshot")
        XCTAssertEqual(run?.status, .queued)
        XCTAssertEqual(run?.webURL.absoluteString, webURL)
    }

    func testSnapshotCanSucceedWithoutAPipeline() async throws {
        let path = "/repos/octo/app/snapshots"
        StubURLProtocol.stub(path, status: 200, body: #"{"unchanged":true,"tree":"base-tree"}"#)
        StubURLProtocol.stub(path, status: 201, body: """
        {"sha":"\(newSHA)","tree":"new-tree","ref":"snapshot/default","pipeline":null,"reused":false}
        """)
        let client = gitboy()
        for _ in 0..<2 {
            let run = try await client.testSnapshot(in: repo(), baseSHA: baseSHA,
                                                    changes: [.text(path: "file", content: "text")])
            XCTAssertNil(run)
        }
        XCTAssertEqual(Set(try body().keys), ["base_sha", "changes"])
    }

    func testBatchKeepsReadOrderStatusesAndJSONBodies() async throws {
        StubURLProtocol.stub("/api/v1/batch", status: 200, body: """
        {"responses":[{"status":200,"body":[{"id":"abc"}]},
                      {"status":403,"body":{"error":"Token requires read:repo"}},
                      {"status":200,"body":false},{"status":204,"body":null}]}
        """)
        let client: any Forge = gitboy()
        XCTAssertTrue(client.capabilities.contains(.canBatchReads))
        XCTAssertEqual(ForgeCapabilities.canBatchReads.rawValue, 1 << 21)
        let paths = ["/user/runners", "/api/v1/repos/octo/app/status?branch=next%2Bci",
                     "/repos/octo/app/feature", "/repos/octo/app/empty"]
        let responses = try await client.batch(paths)

        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        XCTAssertEqual(StubURLProtocol.requests.first?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.first?.url, api + "/batch")
        XCTAssertEqual(try body()["requests"] as? [[String: String]], [
            ["path": "/api/v1/user/runners"], ["path": paths[1]],
            ["path": "/api/v1/repos/octo/app/feature"], ["path": "/api/v1/repos/octo/app/empty"],
        ])
        XCTAssertEqual(responses.map(\.status), [200, 403, 200, 204])
        let payloads = try responses.map { try JSONSerialization.jsonObject(with: $0.body, options: .fragmentsAllowed) }
        XCTAssertEqual(payloads[0] as? [[String: String]], [["id": "abc"]])
        XCTAssertEqual(payloads[1] as? [String: String], ["error": "Token requires read:repo"])
        XCTAssertEqual(payloads[2] as? Bool, false)
        XCTAssertTrue(payloads[3] is NSNull)
    }

    func testBatchRejectsPathsOutsideTheAPIWithoutSendingARequest() async throws {
        let client = gitboy()
        for path in ["https://another.example/api/v1/user", "//another.example/api/v1/user",
                     "/api/v1/%2e%2e/user", "/api/v2/user", "/api/v1/user#fragment"] {
            do {
                _ = try await client.batch(["/user", path])
                XCTFail("Accepted \(path)")
            } catch ForgeError.validation {
                continue
            }
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testGitHubRefusesGitboy020OperationsWithoutSendingRequests() async {
        let forge: any Forge = GitHubForge(client: GitHubHTTPTransport(
            session: StubURLProtocol.session(), token: "test-token"))
        let repository = repo(.github)
        let gitboyOnly: ForgeCapabilities = [.hasBranchStatus, .canRebaseBranch, .canTestSnapshots, .canBatchReads]
        XCTAssertTrue(forge.capabilities.intersection(gitboyOnly).isEmpty)
        let operations: [(String, () async throws -> Void)] = [
            ("show repository branch status", { _ = try await forge.branchStatus(in: repository, branch: nil) }),
            ("rebase a branch", { _ = try await forge.rebaseBranch(in: repository, branch: "topic", onto: nil,
                                                                  expectedHeadSHA: self.headSHA) }),
            ("test a working-tree snapshot", { _ = try await forge.testSnapshot(
                in: repository, baseSHA: self.baseSHA, changes: [.delete(path: "old")], message: nil, workspace: nil) }),
            ("batch API reads", { _ = try await forge.batch(["/user"]) }),
        ]
        for (operation, work) in operations {
            do {
                try await work()
                XCTFail("Expected GitHub to refuse to \(operation)")
            } catch {
                XCTAssertEqual(error as? ForgeError, .server(status: 0, message: "This host can't \(operation)."))
            }
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }
}
