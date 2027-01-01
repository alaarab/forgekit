import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ForgeKit

/// CI runs, jobs, actions and logs over gitboy: the pipeline vocabulary out of
/// the server, the order a screen draws jobs in, and the SSE log stream parsed
/// from a canned byte stream.
final class ForgeRunsTests: XCTestCase {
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

    private func gitboyRepo() -> ForgeRepo {
        ForgeRepo(host: .testGitboy, owner: "octo", name: "app", description: nil,
                  isPrivate: false, defaultBranch: "main", isArchived: false,
                  updatedAt: nil,
                  webURL: URL(string: "https://gitboy.example.com/octo/app")!)
    }

    private func makeGitboy() -> GitboyClient {
        GitboyClient(host: .testGitboy, token: "test-token", session: StubURLProtocol.session())
    }

    private func makeRun(iid: Int = 7, status: ForgeRunStatus = .failed) -> ForgeRun {
        ForgeRun(repo: gitboyRepo(), runID: String(iid), number: iid,
                 title: "Pipeline #\(iid)", workflow: ".github/workflows/ci.yml",
                 branch: "main", sha: "sha-\(iid)", event: "push", actor: "octo",
                 status: status,
                 createdAt: ISO8601Dates.parse("2026-11-03T10:00:00Z"),
                 updatedAt: nil,
                 webURL: URL(string: "https://gitboy.example.com/octo/app/pipelines/\(iid)")!)
    }

    private func makeJob(run: ForgeRun, jobID: String = "j-build-2",
                     name: String = "build", status: ForgeRunStatus = .failed) -> ForgeJob {
        ForgeJob(run: run, jobID: jobID, name: name, stage: "build", status: status,
                 attempt: 1, allowFailure: false, failureReason: nil,
                 startedAt: nil, finishedAt: nil, runnerName: nil,
                 webURL: run.webURL)
    }

    private func queryItems(in url: String) throws -> [URLQueryItem] {
        try XCTUnwrap(URLComponents(string: url)).queryItems ?? []
    }

    private func pipelineRow(iid: Int, status: String,
                             ref: String = "refs/heads/main",
                             htmlURL: String? = nil,
                             finishedAt: String? = nil) -> String {
        let finished = finishedAt.map { #""finished_at":"\#($0)","# } ?? ""
        let link = htmlURL.map { #""html_url":"\#($0)","# } ?? ""
        return """
        {"iid":\(iid),"sha":"sha-\(iid)","ref":"\(ref)","status":"\(status)",\
        "source":"push","author_username":"octo",\
        "workflow_path":".github/workflows/ci.yml",\(link)\(finished)\
        "created_at":"2026-11-03T10:00:00Z","updated_at":"2026-11-03T10:05:00Z"}
        """
    }
}

// MARK: - Runs

extension ForgeRunsTests {
    func testGitboyRunsPageMapsStatusesAndStripsTheBranchRef() async throws {
        let words: [(String, ForgeRunStatus)] = [
            ("created", .queued), ("queued", .queued), ("pending", .queued), ("claimed", .queued),
            ("running", .running), ("success", .success), ("failed", .failed), ("error", .failed),
            ("canceled", .canceled), ("cancelled", .canceled), ("skipped", .skipped),
            ("blocked", .waiting), ("manual", .waiting), ("waiting", .waiting),
        ]
        let rows = words.enumerated()
            .map { pipelineRow(iid: $0.offset + 1, status: $0.element.0) }
            .joined(separator: ",")
        StubURLProtocol.stub("repos/octo/app/pipelines", status: 200,
                             body: #"{"items":[\#(rows)],"next_cursor":"cursor-2"}"#)

        let page = try await makeGitboy().runs(in: gitboyRepo(), branch: "main", cursor: "cursor-1")

        XCTAssertEqual(page.next, "cursor-2")
        XCTAssertEqual(page.items.map(\.status), words.map { $0.1 })
        XCTAssertEqual(page.items.map(\.runID), (1...words.count).map { String($0) })

        let first = try XCTUnwrap(page.items.first)
        XCTAssertEqual(first.id, "gitboy:gitboy.example.com/octo/app/run/1")
        XCTAssertEqual(first.number, 1)
        XCTAssertEqual(first.title, "Pipeline #1")
        XCTAssertEqual(first.workflow, ".github/workflows/ci.yml")
        XCTAssertEqual(first.branch, "main", "refs/heads/ is stripped")
        XCTAssertEqual(first.sha, "sha-1")
        XCTAssertEqual(first.event, "push")
        XCTAssertEqual(first.actor, "octo")
        XCTAssertEqual(first.createdAt, ISO8601Dates.parse("2026-11-03T10:00:00Z"))
        XCTAssertEqual(first.updatedAt, ISO8601Dates.parse("2026-11-03T10:05:00Z"))
        XCTAssertEqual(first.webURL.absoluteString,
                       "https://gitboy.example.com/octo/app/pipelines/1")

        let items = try queryItems(in: try XCTUnwrap(StubURLProtocol.requests.last?.url))
        XCTAssertEqual(items.first { $0.name == "paginated" }?.value, "true")
        XCTAssertEqual(items.first { $0.name == "limit" }?.value, "30")
        XCTAssertEqual(items.first { $0.name == "branch" }?.value, "main")
        XCTAssertEqual(items.first { $0.name == "cursor" }?.value, "cursor-1")
    }

    func testGitboyRunsPreferTheServerLinkAndTheFinishTime() async throws {
        let row = pipelineRow(iid: 9, status: "success", ref: "refs/heads/fix/sync",
                              htmlURL: "https://gitboy.example.com/octo/app/pipelines/9",
                              finishedAt: "2026-11-03T10:09:00Z")
        StubURLProtocol.stub("repos/octo/app/pipelines", status: 200,
                             body: #"{"items":[\#(row)],"next_cursor":null}"#)

        let page = try await makeGitboy().runs(in: gitboyRepo(), branch: nil, cursor: nil)

        let only = try XCTUnwrap(page.items.first)
        XCTAssertEqual(only.branch, "fix/sync")
        XCTAssertEqual(only.webURL.absoluteString, "https://gitboy.example.com/octo/app/pipelines/9")
        XCTAssertEqual(only.updatedAt, ISO8601Dates.parse("2026-11-03T10:09:00Z"))
        XCTAssertNil(page.next, "a null cursor is the last page")

        let items = try queryItems(in: try XCTUnwrap(StubURLProtocol.requests.last?.url))
        XCTAssertFalse(items.contains { $0.name == "branch" })
        XCTAssertFalse(items.contains { $0.name == "cursor" })
    }
}

// MARK: - Run detail

extension ForgeRunsTests {
    func testGitboyRunDetailKeepsTheNewestAttemptInStageOrder() async throws {
        try Fixture.stub("gitboy/pipeline")

        let detail = try await makeGitboy().run(in: gitboyRepo(), id: "7")

        XCTAssertEqual(detail.jobs.map(\.name), ["build", "lint", "deploy", "audit"],
                       "stage order, then name; a stage the pipeline does not list sorts last")
        XCTAssertEqual(detail.jobs.map(\.jobID), ["j-build-2", "j-lint", "j-deploy", "j-audit"])
        XCTAssertEqual(detail.jobs.map(\.status), [.failed, .success, .skipped, .waiting])

        let build = try XCTUnwrap(detail.jobs.first)
        XCTAssertEqual(build.attempt, 2, "the older attempt of build is dropped")
        XCTAssertEqual(build.stage, "build")
        XCTAssertEqual(build.failureReason, "script_failure")
        XCTAssertFalse(build.allowFailure)
        XCTAssertEqual(build.runnerName, "runner-2")
        XCTAssertEqual(build.startedAt, ISO8601Dates.parse("2026-11-03T10:01:10Z"))
        XCTAssertEqual(build.finishedAt, ISO8601Dates.parse("2026-11-03T10:02:00Z"))
        XCTAssertEqual(build.id, "gitboy:gitboy.example.com/octo/app/run/7/job/j-build-2")
        XCTAssertEqual(build.webURL.absoluteString,
                       "https://gitboy.example.com/octo/app/pipelines/7?job=j-build-2")

        XCTAssertEqual(detail.run.title, "Pipeline #7")
        XCTAssertEqual(detail.run.branch, "main")
        XCTAssertFalse(detail.canRerunAll, "gitboy has no whole-run re-run")
        XCTAssertTrue(detail.canRetryFailed, "the newest build failed")
        XCTAssertFalse(detail.canCancel, "a failed pipeline is terminal")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/pipelines/7")
    }

    func testGitboyRunDetailCanCancelARunningPipeline() async throws {
        StubURLProtocol.stub("pipelines/8", status: 200, body: """
        {"iid":8,"sha":"sha-8","ref":"refs/heads/main","status":"running","source":"push",
         "stages":["build"],
         "jobs":[{"id":"j-8","name":"build","stage":"build","status":"running","attempt":1,
                  "allow_failure":false}]}
        """)

        let detail = try await makeGitboy().run(in: gitboyRepo(), id: "8")

        XCTAssertTrue(detail.canCancel)
        XCTAssertFalse(detail.canRetryFailed)
        XCTAssertEqual(detail.jobs.map(\.status), [.running])
        XCTAssertEqual(detail.jobs.first?.webURL.absoluteString,
                       "https://gitboy.example.com/octo/app/pipelines/8?job=j-8")
    }
}

// MARK: - Actions

extension ForgeRunsTests {
    func testGitboyRunActionsPostToTheirEndpoints() async throws {
        StubURLProtocol.stub("pipelines/7/retry-failed", status: 201, body: "[]")
        StubURLProtocol.stub("pipelines/7/cancel", status: 200,
                             body: #"{"status":"cancel_requested"}"#)
        let client = makeGitboy()

        try await client.perform(.retryFailed, on: makeRun())
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/pipelines/7/retry-failed")

        try await client.perform(.cancel, on: makeRun(status: .running))
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/pipelines/7/cancel")
    }

    func testRerunRequiresSupportAndFinishedJobs() async throws {
        try Fixture.stub("gitboy/rerun-support")
        try Fixture.stub("gitboy/pipeline-finished")
        try Fixture.stub("gitboy/pipeline")
        try Fixture.stub("gitboy/pipeline-rerun")
        let client = makeGitboy()
        let before = try await client.run(in: gitboyRepo(), id: "8")
        XCTAssertFalse(before.canRerunAll)
        let supported = try await client.checkRerunSupport(in: gitboyRepo())
        XCTAssertTrue(supported)
        XCTAssertTrue(client.capabilities.contains(.rerunWholeRun))
        let unfinished = try await client.run(in: gitboyRepo(), id: "7")
        XCTAssertFalse(unfinished.canRerunAll)
        let detail = try await client.run(in: gitboyRepo(), id: "8")
        XCTAssertTrue(detail.canRerunAll)
        try await client.perform(.rerunAll, on: detail.run)
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        XCTAssertTrue(StubURLProtocol.requests.last?.url.hasSuffix("/pipelines/8/rerun") == true)
        XCTAssertEqual(StubURLProtocol.bodies.last, "")
        XCTAssertEqual(StubURLProtocol.requests.filter {
            $0.method == "POST" && $0.url.hasSuffix("/pipelines/8/rerun")
        }.count, 1)
        await client.setToken(nil)
        XCTAssertFalse(client.capabilities.contains(.rerunWholeRun))
    }

    func testMissingRerunRouteAndConflictNeverRetryJobs() async throws {
        try Fixture.stub("gitboy/rerun-legacy")
        let client = makeGitboy()
        let supported = try await client.checkRerunSupport(in: gitboyRepo())
        XCTAssertFalse(supported)
        XCTAssertFalse(client.capabilities.contains(.rerunWholeRun))
        do {
            try await client.perform(.rerunAll, on: makeRun())
            XCTFail("An older server cannot rerun")
        } catch ForgeError.server(status: 0, message: _) { }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)

        StubURLProtocol.reset()
        try Fixture.stub("gitboy/rerun-support")
        StubURLProtocol.stub("pipelines/7/rerun", status: 409, body: #"{"error":"Pipeline has not finished","code":"conflict"}"#)
        try await client.checkRerunSupport(in: gitboyRepo())
        do {
            try await client.perform(.rerunAll, on: makeRun())
            XCTFail("Expected a conflict")
        } catch {
            XCTAssertEqual(error as? ForgeError, .conflict("Pipeline has not finished"))
        }
        XCTAssertTrue(client.capabilities.contains(.rerunWholeRun))
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
    }

    func testRerunCheckRequiresValidationAndDistinguishesMissingPipeline() async throws {
        let client: any Forge = makeGitboy()
        StubURLProtocol.stub("pipelines/0/rerun", status: 403,
                             body: #"{"error":"Token requires write:repo","code":"token_scope_required"}"#)
        do {
            _ = try await client.checkRerunSupport(in: gitboyRepo())
            XCTFail("Expected a scope error")
        } catch {
            XCTAssertEqual(error as? ForgeError, .missingScope("write:repo"))
        }
        XCTAssertFalse(client.capabilities.contains(.rerunWholeRun))

        try Fixture.stub("gitboy/rerun-support")
        try await client.checkRerunSupport(in: gitboyRepo())
        StubURLProtocol.stub("pipelines/7/rerun", status: 404,
                             body: #"{"error":"Pipeline not found","code":"not_found"}"#)
        StubURLProtocol.stub("pipelines/7/rerun", status: 404,
                             body: #"{"error":"Not found","code":"not_found"}"#)
        do {
            try await client.perform(.rerunAll, on: makeRun())
            XCTFail("Expected a missing pipeline")
        } catch {
            XCTAssertEqual(error as? ForgeError, .notFound)
        }
        XCTAssertTrue(client.capabilities.contains(.rerunWholeRun))
        do {
            try await client.perform(.rerunAll, on: makeRun())
            XCTFail("Expected a missing pipeline even for a generic 404")
        } catch {
            XCTAssertEqual(error as? ForgeError, .notFound)
        }
        XCTAssertTrue(client.capabilities.contains(.rerunWholeRun))
        XCTAssertEqual(StubURLProtocol.requests.count, 4)
        StubURLProtocol.stub(method: "POST", path: "/api/v1/repos/octo/app/pipelines/7/rerun",
                             status: 405, body: "{}")
        do {
            try await client.perform(.rerunAll, on: makeRun())
            XCTFail("Expected an unsupported method")
        } catch ForgeError.server(status: 0, message: _) { }
        XCTAssertFalse(client.capabilities.contains(.rerunWholeRun))
        XCTAssertEqual(StubURLProtocol.requests.count, 5)
    }

    func testRerunCheckRemembersSupportAcrossRepository404Until405() async throws {
        let client = makeGitboy()
        let other = ForgeRepo(host: .testGitboy, owner: "octo", name: "other", description: nil,
                              isPrivate: false, defaultBranch: "main", isArchived: false,
                              updatedAt: nil, webURL: ForgeHost.testGitboy.webBase)
        try Fixture.stub("gitboy/rerun-support")
        try Fixture.stub("gitboy/pipeline-finished")
        StubURLProtocol.stub("other/pipelines/0/rerun", status: 404, body: #"{"error":"Not found"}"#)
        StubURLProtocol.stub("other/pipelines/0/rerun", status: 405)
        let supported = try await client.checkRerunSupport(in: gitboyRepo())
        XCTAssertTrue(supported)
        let unavailable = try await client.checkRerunSupport(in: other)
        XCTAssertFalse(unavailable)
        XCTAssertTrue(client.capabilities.contains(.rerunWholeRun))
        let detail = try await client.run(in: gitboyRepo(), id: "8")
        XCTAssertTrue(detail.canRerunAll)
        let unsupported = try await client.checkRerunSupport(in: other)
        XCTAssertFalse(unsupported)
        XCTAssertFalse(client.capabilities.contains(.rerunWholeRun))
    }

    func testGitboyRerunAllIsUnsupported() async {
        do {
            try await makeGitboy().perform(.rerunAll, on: makeRun())
            XCTFail("expected gitboy to refuse a whole-run re-run")
        } catch {
            XCTAssertEqual(error as? ForgeError,
                           .server(status: 0, message: "gitboy can't re-run a whole pipeline."))
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty, "an unsupported action sends nothing")
    }

    func testGitboyJobActionsPostToTheirEndpoints() async throws {
        StubURLProtocol.stub("jobs/j-build-2/retry", status: 201, body: "{}")
        StubURLProtocol.stub("jobs/j-build-2/cancel", status: 200,
                             body: #"{"status":"cancel_requested"}"#)
        StubURLProtocol.stub("jobs/j-build-2/play", status: 200, body: #"{"status":"queued"}"#)
        let client = makeGitboy()
        let build = makeJob(run: makeRun())

        try await client.perform(.retry, on: build)
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/jobs/j-build-2/retry")

        try await client.perform(.cancel, on: build)
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/jobs/j-build-2/cancel")

        try await client.perform(.play, on: makeJob(run: makeRun(status: .waiting), status: .waiting))
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/jobs/j-build-2/play")
    }
}

// MARK: - Logs

extension ForgeRunsTests {
    func testGitboyLogReadsPlainTextWithTheBearerToken() async throws {
        ForgeHeaderRecorder.reset(status: 200, body: "line 1\nline 2\n")
        let client = GitboyClient(host: .testGitboy, token: "gb-secret",
                                  session: ForgeHeaderRecorder.session())

        let text = try await client.log(of: makeJob(run: makeRun()))

        XCTAssertEqual(text, "line 1\nline 2\n")
        let request = try XCTUnwrap(ForgeHeaderRecorder.requests.last)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.accept, "text/plain")
        XCTAssertEqual(request.authorization, "Bearer gb-secret")
        XCTAssertEqual(request.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/jobs/j-build-2/log")
    }

    func testLogStreamParserYieldsTextThenFinished() throws {
        // Two log chunks and a done event, with a keepalive comment between
        // them: the comment must not become a chunk.
        let stream = """
        : connected

        event: log
        id: 6
        data: {"offset":0,"text":"Hello "}

        : keepalive

        event: log
        id: 13
        data: {"offset":6,"text":"world\\n"}

        event: done
        data: {"status":"success"}


        """
        var parser = ForgeSSEParser()
        var events: [ForgeLogEvent] = []
        for byte in Array(stream.utf8) {
            guard let event = try parser.feed(byte) else { continue }
            guard let decoded = try ForgeLogStreamEvent(event) else { continue }
            switch decoded {
            case .chunk(_, _, let text):
                events.append(.text(text))
            case .done(let status):
                events.append(.finished(GitboyClient.runStatus(status)))
            }
        }

        XCTAssertEqual(events, [.text("Hello "), .text("world\n"), .finished(.success)])
    }

    func testStreamDoneUsesCodeBeforeLegacyStatus() throws {
        for (data, expected) in [
            (#"{"status":"deleted","code":"access_revoked"}"#, "access_revoked"),
            (#"{"status":"access_revoked","code":"deleted"}"#, "deleted"),
            (#"{"status":"deleted","code":"future_code"}"#, "future_code"),
            (#"{"status":"deleted"}"#, "deleted"),
            (#"{"status":"timeout","offset":6}"#, "timeout"),
        ] {
            let event = ForgeSSEEvent(event: "done", id: nil, data: data)
            XCTAssertEqual(try ForgeLogStreamEvent(event), .done(status: expected))
        }
    }

    func testLiveLogUsesCodedRefusals() async {
        let job = makeJob(run: makeRun())
        let cases: [(String, ForgeError)] = [
            (#"{"status":"deleted","code":"access_revoked"}"#, .unauthorized("Access to this job's log was revoked.")),
            (#"{"status":"success","code":"deleted"}"#, .notFound),
            (#"{"status":"deleted","code":"future_code"}"#, .invalidResponse),
            (#"{"status":"running"}"#, .invalidResponse),
        ]
        for (data, expected) in cases {
            StubURLProtocol.reset()
            StubURLProtocol.stub("jobs/j-build-2/log/stream", status: 200, body: "event: done\ndata: \(data)\n\n")
            do {
                for try await _ in makeGitboy().liveLog(of: job) {
                    XCTFail("A refusal cannot finish a job.")
                }
                XCTFail("Expected a stream refusal.")
            } catch {
                XCTAssertEqual(error as? ForgeError, expected)
            }
            XCTAssertEqual(StubURLProtocol.requests.count, 1)
        }
    }

    func testSSEParserFinishFlushesAnEventWithNoDispatchingBlankLine() throws {
        // A server that closes right after its last event leaves the final
        // `data:` line undelivered until the reader flushes the parser.
        let text = "event: done\ndata: {\"status\":\"failed\"}"
        var parser = ForgeSSEParser()
        var events: [ForgeSSEEvent] = []
        for byte in Array(text.utf8) {
            guard let event = try parser.feed(byte) else { continue }
            events.append(event)
        }
        XCTAssertTrue(events.isEmpty, "no blank line has dispatched an event yet")

        XCTAssertEqual(try parser.finish(),
                       ForgeSSEEvent(event: "done", id: nil, data: #"{"status":"failed"}"#))
        XCTAssertTrue(try parser.finish() == nil, "nothing is left to flush after the event is taken")
    }

    func testReconnectedLogRequiresContiguousByteOffsetsAfterReplays() async throws {
        for offset in [6, 3, 9, 5] {
            StubURLProtocol.reset()
            StubURLProtocol.stub("/log/stream", status: 200, body: """
            event: log
            id: 6
            data: {"offset":0,"text":"abcdé"}
            """)
            StubURLProtocol.stub("/log/stream", status: 200, body: """
            event: log
            id: 6
            data: {"offset":0,"text":"abcdé"}

            event: log
            id: \(offset + 4)
            data: {"offset":\(offset),"text":"😀"}

            event: done
            data: {"status":"success"}
            """)
            let client = makeGitboy()
            var events: [ForgeLogEvent] = []
            do {
                for try await event in client.liveLog(of: makeJob(run: makeRun())) { events.append(event) }
                XCTAssertEqual(offset, 6)
                XCTAssertEqual(events, [.text("abcdé"), .text("😀"), .finished(.success)])
            } catch ForgeError.invalidResponse {
                XCTAssertNotEqual(offset, 6)
                XCTAssertEqual(events, [.text("abcdé")])
            }
            XCTAssertTrue(StubURLProtocol.requests.last?.url.hasSuffix("?offset=6") == true)
        }
    }

    func testGitboyRetriesPartialFinalLogFrameFromTheLastCompleteOffset() async throws {
        ForgeHeaderRecorder.reset(status: 200, body: """
        event: log
        id: 3
        data: {"offset":0,"text":"abc"}

        event: log
        id: 6
        data: {"offset":3,"text":"d
        """)
        ForgeHeaderRecorder.queue(status: 200, body: """
        event: log
        id: 6
        data: {"offset":3,"text":"def"}

        event: done
        data: {"status":"success"}
        """)
        let client = GitboyClient(host: .testGitboy, token: "test-token", session: ForgeHeaderRecorder.session())
        var events: [ForgeLogEvent] = []
        for try await event in client.liveLog(of: makeJob(run: makeRun())) { events.append(event) }
        XCTAssertEqual(events, [.text("abc"), .text("def"), .finished(.success)])
        XCTAssertEqual(ForgeHeaderRecorder.requests.count, 2)
        XCTAssertTrue(try XCTUnwrap(ForgeHeaderRecorder.requests.last).url.hasSuffix("?offset=3"))
    }

    func testRotatedLogResumesAtTheAcknowledgedOffset() async throws {
        let store = ForgeInMemoryCredentialStore()
        let credential = SessionTests.valid()
        let account = ForgeAccountID(credential)
        try store.save(credential, for: account)
        let client = GitboyClient(credential: credential, store: store, session: StubURLProtocol.session())
        StubURLProtocol.stub("/log/stream", status: 200, body: """
        event: log
        id: 3
        data: {"offset":0,"text":"abc"}

        event: done
        data: {"status":"access_revoked"}
        """, beforeResponse: { try? store.save(SessionTests.valid(rotated: true), for: account) })
        StubURLProtocol.stub("/log/stream", status: 200, body: """
        event: log
        id: 6
        data: {"offset":3,"text":"def"}

        event: done
        data: {"status":"success"}
        """)
        var events: [ForgeLogEvent] = []
        for try await event in client.liveLog(of: makeJob(run: makeRun())) { events.append(event) }
        XCTAssertEqual(events, [.text("abc"), .text("def"), .finished(.success)])
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
        XCTAssertTrue(StubURLProtocol.requests.last?.url.hasSuffix("?offset=3") == true)
        XCTAssertTrue(StubURLProtocol.headers.last?["Authorization"] == "Bearer fixture-access-2")
    }

    func testChangingTokensEndsTheActiveLogAndChangesItsSource() async throws {
        let client = makeGitboy()
        let job = makeJob(run: makeRun())
        let source = ForgeLogSource(forge: client, job: job)
        XCTAssertNotEqual(source, ForgeLogSource(forge: makeGitboy(), job: job))
        StubURLProtocol.stub("/log/stream", status: 200, headers: ["Content-Type": "text/event-stream"],
                             body: ": connected\n\n", completes: false)
        let stream = client.liveLog(of: job)
        let ended = expectation(description: "Log ends on account change")
        let consumer = Task {
            do {
                for try await _ in stream { XCTFail("Unexpected output") }
            } catch {
                XCTAssertEqual(error as? ForgeError, .notSignedIn)
                ended.fulfill()
            }
        }
        defer { consumer.cancel() }
        for _ in 0..<200 {
            if !StubURLProtocol.requests.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1, "Timed out starting the stream")
        await client.setToken("test-token")
        XCTAssertEqual(source, ForgeLogSource(forge: client, job: job))
        await client.setToken("replacement")
        XCTAssertNotEqual(source, ForgeLogSource(forge: client, job: job))
        await fulfillment(of: [ended], timeout: 2)
    }

    func testGitboyLiveLogStreamsFromTheRepoScopedPath() async throws {
        // The body ends right after `done`, with no trailing blank line: the
        // reader's flush still has to finish the stream.
        ForgeHeaderRecorder.reset(status: 200, body: """
        : connected

        event: log
        id: 6
        data: {"offset":0,"text":"Hello "}

        event: done
        data: {"status":"success"}
        """)
        let client = GitboyClient(host: .testGitboy, token: "gb-secret",
                                  session: ForgeHeaderRecorder.session())

        var events: [ForgeLogEvent] = []
        for try await event in client.liveLog(of: makeJob(run: makeRun())) {
            events.append(event)
        }

        XCTAssertEqual(events, [.text("Hello "), .finished(.success)])
        let request = try XCTUnwrap(ForgeHeaderRecorder.requests.last)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.accept, "text/event-stream")
        XCTAssertEqual(request.authorization, "Bearer gb-secret")
        XCTAssertEqual(request.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/jobs/j-build-2/log/stream")
    }

    func testStreamingTailNeverRetainsMoreThanTheLimit() {
        var tail = ForgeLogTail(limit: 7)
        var bytes = Data()
        for chunk in ["ab", "cdefg", "h", "ij", "klmnop", "a much longer chunk", "éééé"] {
            let data = Data(chunk.utf8)
            bytes.append(data)
            tail.append(data)
            XCTAssertLessThanOrEqual(tail.count, 7)
            XCTAssertEqual(tail.data, bytes.suffix(7))
            XCTAssertEqual(tail.truncated, bytes.count > 7)
        }
    }

    func testLogDownloadKeepsACompleteUTF8Tail() async throws {
        let end = String(repeating: "a", count: 512 * 1024 - 1)
        StubURLProtocol.stub("jobs/j-build-2/log", status: 200, body: "starté" + end)
        let text = try await makeGitboy().log(of: makeJob(run: makeRun()))
        XCTAssertEqual(text, ForgeLogTrim.trimmedPrefix + end)
    }

    func testLogTrimKeepsTheTailAndMarksTheCut() {
        let text = "start " + String(repeating: "x", count: 100) + " end"
        XCTAssertEqual(ForgeLogTrim.lastBytes(text, limit: 10_000), text,
                       "a log inside the limit is returned untouched")

        let trimmed = ForgeLogTrim.lastBytes(text, limit: 8)
        XCTAssertEqual(trimmed, ForgeLogTrim.trimmedPrefix + "xxxx end")
        XCTAssertEqual(ForgeLogTrim.lastBytes("abc", limit: 0), ForgeLogTrim.trimmedPrefix)
    }

    func testLogTrimNeverSplitsAMultiByteCharacter() {
        // Three two-byte "é"; a three-byte tail starts inside the second one.
        let trimmed = ForgeLogTrim.lastBytes("ééé", limit: 3)

        XCTAssertEqual(trimmed, ForgeLogTrim.trimmedPrefix + "é")
        XCTAssertFalse(trimmed.contains("\u{FFFD}"), trimmed)
    }

    func testRunStatusTerminalSet() {
        for status in [ForgeRunStatus.success, .failed, .canceled, .skipped] {
            XCTAssertTrue(status.isTerminal, status.rawValue)
        }
        for status in [ForgeRunStatus.queued, .running, .waiting] {
            XCTAssertFalse(status.isTerminal, status.rawValue)
        }
    }
}

// MARK: - Watch

extension ForgeRunsTests {
    #if !os(Linux)
    private var eventsRoute: String { "repos/octo/app/pipelines/7/events" }

    func testIdlePipelineTimeoutsDoNotConsumeDisconnectRetries() async throws {
        let headers = ["Content-Type": "text/event-stream"]
        let timeout = "event: done\ndata: {\"status\":\"timeout\"}\n\n"
        StubURLProtocol.stub(eventsRoute, status: 200, headers: headers, body: """
        event: pipeline
        id: initial
        data: {"iid":7,"status":"running","jobs":[]}

        \(timeout)
        """)
        for _ in 0..<8 {
            StubURLProtocol.stub(eventsRoute, status: 200, headers: headers, body: timeout)
        }
        StubURLProtocol.stub(eventsRoute, status: 200, headers: headers, body: """
        event: pipeline
        id: final
        data: {"iid":7,"status":"success","jobs":[]}

        event: done
        data: {"status":"success"}
        """)
        let poller = ForgePoller(sleep: { _ in XCTFail("Unexpected disconnect backoff") })
        var statuses: [ForgeRunStatus] = []
        for try await detail in makeGitboy().watch(makeRun(), poller: poller) {
            statuses.append(detail.run.status)
        }
        XCTAssertEqual(statuses, [.running, .success])
        XCTAssertEqual(StubURLProtocol.requests.count, 10)
        for request in StubURLProtocol.headers.dropFirst() {
            XCTAssertEqual(request.first { $0.key.lowercased() == "last-event-id" }?.value, "initial")
        }
    }

    func testWatchResumesAfterTimeoutAndKeepsJobsAcrossPipelineEvents() async throws {
        StubURLProtocol.stub(eventsRoute, status: 200, headers: ["Content-Type": "text/event-stream"], body: """
        : connected

        event: pipeline
        id: initial
        data: {"iid":7,"status":"running","jobs":[{"id":"build-1","name":"Build","status":"queued"}]}

        event: done
        data: {"status":"timeout"}
        """)
        StubURLProtocol.stub(eventsRoute, status: 200, headers: ["Content-Type": "text/event-stream"], body: """
        : connected

        event: job
        data: {"id":"build-1","name":"Build","status":"success"}

        event: pipeline
        id: complete
        data: {"iid":7,"status":"success"}

        event: done
        data: {"status":"success"}
        """)

        var details: [ForgeRunDetail] = []
        let client = makeGitboy()
        for try await detail in client.watch(makeRun(), poller: ForgePoller(sleep: { _ in })) {
            details.append(detail)
        }

        XCTAssertEqual(details.map(\.run.status), [.running, .running, .success])
        XCTAssertEqual(details.map { $0.jobs.map(\.status) }, [[.queued], [.success], [.success]])
        XCTAssertEqual(details.last?.jobs.first?.run, details.last?.run)
        XCTAssertEqual(StubURLProtocol.requests.map(\.url), Array(repeating:
            "https://gitboy.example.com/api/v1/\(eventsRoute)", count: 2))
        let headers = StubURLProtocol.headers.map { request in
            Dictionary(uniqueKeysWithValues: request.map { ($0.key.lowercased(), $0.value) })
        }
        XCTAssertEqual(headers.first?["accept"], "text/event-stream")
        XCTAssertEqual(headers.first?["authorization"], "Bearer test-token")
        XCTAssertNil(headers.first?["last-event-id"])
        XCTAssertEqual(headers.last?["last-event-id"], "initial")
    }

    func testWatchFallsBackToPollingWhenEventsEndpointIsMissing() async throws {
        StubURLProtocol.stub(eventsRoute, status: 404, body: "")
        StubURLProtocol.stub("repos/octo/app/pipelines/7", status: 200,
                             body: pipelineRow(iid: 7, status: "success"))

        var statuses: [ForgeRunStatus] = []
        for try await detail in makeGitboy().watch(makeRun(), poller: ForgePoller(sleep: { _ in })) {
            statuses.append(detail.run.status)
        }

        XCTAssertEqual(statuses, [.success])
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
    }

    func testWatchRefusalsEndWithoutReconnect() async throws {
        let cases: [(Int, String, ForgeError)] = [
            (200, "event: done\ndata: {\"status\":\"access_revoked\"}", .unauthorized("Access to this pipeline was revoked.")),
            (200, "event: done\ndata: {\"status\":\"deleted\"}", .notFound),
            (200, "event: done\ndata: " + #"{"status":"success","code":"access_revoked"}"#,
             .unauthorized("Access to this pipeline was revoked.")),
            (200, "event: done\ndata: " + #"{"status":"access_revoked","code":"deleted"}"#, .notFound),
            (403, #"{"code":"token_scope_required","error":"Denied"}"#, .missingScope("")),
            (403, #"{"code":"token_scope_required","error":"Token requires read:repo"}"#, .missingScope("read:repo")),
            (401, #"{"error":"Signed out."}"#, .unauthorized("Signed out.")),
        ]
        for (status, body, expected) in cases {
            StubURLProtocol.reset()
            StubURLProtocol.stub(eventsRoute, status: status, body: body)
            do {
                for try await _ in makeGitboy().watch(makeRun(), poller: ForgePoller(sleep: { _ in })) {
                    XCTFail("A refused watch should not yield a state.")
                }
                XCTFail("A refused watch should throw.")
            } catch {
                XCTAssertEqual(error as? ForgeError, expected)
            }
            XCTAssertEqual(StubURLProtocol.requests.count, 1)
        }
    }

    func testRotatedWatchResumesAtTheLastEventID() async throws {
        let store = ForgeInMemoryCredentialStore()
        let credential = SessionTests.valid()
        let account = ForgeAccountID(credential)
        try store.save(credential, for: account)
        let client = GitboyClient(credential: credential, store: store, session: StubURLProtocol.session())
        StubURLProtocol.stub(eventsRoute, status: 200, body: """
        event: pipeline
        id: initial
        data: {"iid":7,"status":"running","jobs":[]}

        event: done
        data: {"status":"access_revoked"}
        """, beforeResponse: { try? store.save(SessionTests.valid(rotated: true), for: account) })
        StubURLProtocol.stub(eventsRoute, status: 200, body: """
        event: pipeline
        id: final
        data: {"iid":7,"status":"success","jobs":[]}

        event: done
        data: {"status":"success"}
        """)
        var statuses: [ForgeRunStatus] = []
        for try await detail in client.watch(makeRun(), poller: ForgePoller(sleep: { _ in })) {
            statuses.append(detail.run.status)
        }
        XCTAssertEqual(statuses, [.running, .success])
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
        let resume = StubURLProtocol.headers.last?.first { $0.key.lowercased() == "last-event-id" }
        XCTAssertEqual(resume?.value, "initial")
        XCTAssertTrue(StubURLProtocol.headers.last?["Authorization"] == "Bearer fixture-access-2")
    }

    func testWatchReconnectsAfterEOFWithTheLastEventID() async throws {
        StubURLProtocol.stub(eventsRoute, status: 200, body: """
        event: pipeline
        id: state-a
        data: {"iid":7,"status":"running","jobs":[]}

        event: job
        data: {"id":"partial","name":"Incomplete update","status":"queued"}

        event: pipeline
        id: incomplete
        data: {"iid":
        """)
        StubURLProtocol.stub(eventsRoute, status: 200, body: """
        event: pipeline
        id: state-b
        data: {"iid":7,"status":"canceled","jobs":[]}

        event: done
        data: {"status":"canceled"}
        """)

        var statuses: [ForgeRunStatus] = []
        for try await detail in makeGitboy().watch(makeRun(), poller: ForgePoller(sleep: { _ in })) {
            statuses.append(detail.run.status)
        }
        XCTAssertEqual(statuses, [.running, .canceled])
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
        let resume = StubURLProtocol.headers.last?.first { $0.key.lowercased() == "last-event-id" }
        XCTAssertEqual(resume?.value, "state-a")
    }
    #else
    func testWatchPollsRunDetailWhenStreamingBytesAreUnavailable() async throws {
        let route = "repos/octo/app/pipelines/7"
        for status in ["running", "success"] {
            StubURLProtocol.stub(route, status: 200, body: pipelineRow(iid: 7, status: status))
        }
        var statuses: [ForgeRunStatus] = []
        for try await detail in makeGitboy().watch(makeRun(), poller: ForgePoller(sleep: { _ in })) {
            statuses.append(detail.run.status)
        }
        XCTAssertEqual(statuses, [.running, .success])
        XCTAssertEqual(StubURLProtocol.requests.map(\.url), Array(repeating:
            "https://gitboy.example.com/api/v1/\(route)", count: 2))
    }
    #endif
}
