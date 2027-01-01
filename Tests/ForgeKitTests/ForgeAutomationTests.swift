import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ForgeKit

/// What 0.3.0 added: starting a workflow or pipeline, and the pull request
/// actions that let a merge happen without someone watching it.
final class ForgeAutomationTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func repo(_ host: ForgeHost) -> ForgeRepo {
        ForgeRepo(host: host, owner: "octo", name: "app", description: nil,
                  isPrivate: false, defaultBranch: "main", isArchived: false,
                  updatedAt: nil,
                  webURL: URL(string: "https://\(host.domain)/octo/app")!)
    }

    private func pull(_ host: ForgeHost, number: Int = 7) -> ForgePullRequest {
        ForgePullRequest(repo: repo(host), number: number, title: "Add pulls", author: "octo",
                         state: .open, isDraft: false, headBranch: "pulls", baseBranch: "main",
                         updatedAt: nil,
                         webURL: URL(string: "https://\(host.domain)/octo/app/pulls/\(number)")!)
    }

    private func makeGitboy() -> GitboyClient {
        GitboyClient(host: .testGitboy, token: "test-token", session: StubURLProtocol.session())
    }

    private func makeGitHub() -> GitHubForge {
        GitHubForge(client: GitHubHTTPTransport(session: StubURLProtocol.session(), token: "test-token"))
    }

    private func lastBody() throws -> [String: Any] {
        let body = try XCTUnwrap(StubURLProtocol.bodies.last)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
    }

    private func forgeError(_ work: () async throws -> Void,
                            file: StaticString = #filePath, line: UInt = #line) async -> ForgeError? {
        do {
            try await work()
            XCTFail("Expected the call to throw", file: file, line: line)
            return nil
        } catch let error as ForgeError {
            return error
        } catch {
            XCTFail("Expected a ForgeError, got \(type(of: error)): \(error)", file: file, line: line)
            return nil
        }
    }

    private let headSHA = "0123456789abcdef0123456789abcdef01234567"
}

// MARK: - Starting a run

extension ForgeAutomationTests {
    func testGitboyListsItsOwnPipelineThenTheWorkflowsThatCanBeStarted() async throws {
        try Fixture.stub("gitboy/workflows")

        let workflows = try await makeGitboy().workflows(in: repo(.testGitboy), ref: "release/1.2")

        XCTAssertEqual(workflows.map(\.name), ["Pipeline", "Release"],
                       "Only what a person can start is listed")
        XCTAssertEqual(workflows[0].workflowID, "")
        XCTAssertNil(workflows[0].path)
        let release = workflows[1]
        XCTAssertEqual(release.workflowID, ".github/workflows/release.yml")
        XCTAssertEqual(release.inputs.map(\.name), ["bare", "channel", "dry_run", "version"])
        let byName = Dictionary(uniqueKeysWithValues: release.inputs.map { ($0.name, $0) })
        XCTAssertEqual(byName["version"]?.isRequired, true)
        XCTAssertEqual(byName["version"]?.description, "Version to tag")
        XCTAssertEqual(byName["dry_run"]?.defaultValue, "false", "A boolean default is read as text")
        XCTAssertEqual(byName["channel"]?.options, ["stable", "preview"])
        XCTAssertEqual(byName["channel"]?.defaultValue, "stable")
        XCTAssertEqual(byName["bare"]?.isRequired, false)
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/ci/workflows?ref=release/1.2")
    }

    func testGitboyStartsAWorkflowWithItsInputs() async throws {
        try Fixture.stub("gitboy/pipeline-start")
        let workflow = ForgeWorkflow(repo: repo(.testGitboy), workflowID: ".github/workflows/release.yml",
                                     name: "Release", path: ".github/workflows/release.yml", inputs: [])

        let run = try await makeGitboy().start(workflow, ref: "main", inputs: ["version": "1.2.0"])

        XCTAssertEqual(run?.runID, "42")
        XCTAssertEqual(run?.status, .queued)
        XCTAssertEqual(run?.branch, "main")
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/pipelines")
        let body = try lastBody()
        XCTAssertEqual(body["ref"] as? String, "main")
        XCTAssertEqual(body["workflow"] as? String, ".github/workflows/release.yml")
        XCTAssertEqual(body["inputs"] as? [String: String], ["version": "1.2.0"])
        XCTAssertNil(body["variables"])
    }

    /// The repository's own pipeline is started by naming no workflow, and
    /// what an Actions workflow calls inputs it takes as variables.
    func testGitboyStartsItsOwnPipelineWithVariables() async throws {
        StubURLProtocol.stub("repos/octo/app/pipelines", status: 201,
                             body: #"{"iid":43,"sha":"abc","status":"queued"}"#)
        let own = ForgeWorkflow(repo: repo(.testGitboy), workflowID: "", name: "Pipeline",
                                path: nil, inputs: [])

        let run = try await makeGitboy().start(own, ref: "main", inputs: ["DEPLOY_ENV": "staging"])

        XCTAssertEqual(run?.runID, "43")
        let body = try lastBody()
        XCTAssertNil(body["workflow"])
        XCTAssertNil(body["inputs"])
        XCTAssertEqual(body["variables"] as? [String: String], ["DEPLOY_ENV": "staging"])
    }

    func testGitboyStartWithNothingToRunSaysWhy() async throws {
        try Fixture.stub("gitboy/error-pipeline-start")
        let own = ForgeWorkflow(repo: repo(.testGitboy), workflowID: "", name: "Pipeline",
                                path: nil, inputs: [])
        let gitboy = makeGitboy()
        let error = await forgeError { _ = try await gitboy.start(own, ref: "main", inputs: [:]) }
        XCTAssertEqual(error, .server(status: 400,
                                      message: "No matching CI workflow exists at this ref or CI is disabled"))
    }

    func testGitHubListsTheWorkflowsThatAreNotDisabled() async throws {
        try Fixture.stub("github/workflows")

        let workflows = try await makeGitHub().workflows(in: repo(.github), ref: nil)

        XCTAssertEqual(workflows.map(\.name), ["CI", "Release"])
        XCTAssertEqual(workflows.map(\.workflowID), ["10", "11"])
        XCTAssertEqual(workflows.first?.path, ".github/workflows/ci.yml")
        XCTAssertTrue(workflows.allSatisfy { $0.inputs.isEmpty })
    }

    func testGitHubStartDispatchesTheWorkflowAndHasNoRunToAnswerWith() async throws {
        StubURLProtocol.stub("actions/workflows/11/dispatches", status: 204, body: "")
        let workflow = ForgeWorkflow(repo: repo(.github), workflowID: "11", name: "Release",
                                     path: ".github/workflows/release.yml", inputs: [])

        let run = try await makeGitHub().start(workflow, ref: "main", inputs: ["version": "1.2.0"])

        XCTAssertNil(run, "GitHub accepts the request and does not say which run it started")
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://api.github.com/repos/octo/app/actions/workflows/11/dispatches")
        let body = try lastBody()
        XCTAssertEqual(body["ref"] as? String, "main")
        XCTAssertEqual(body["inputs"] as? [String: String], ["version": "1.2.0"])
    }

    func testGitHubStartOfAWorkflowWithoutAManualTriggerKeepsGitHubsSentence() async {
        StubURLProtocol.stub("actions/workflows/10/dispatches", status: 422,
                             body: #"{"message":"Workflow does not have 'workflow_dispatch' trigger"}"#)
        let workflow = ForgeWorkflow(repo: repo(.github), workflowID: "10", name: "CI", path: nil, inputs: [])
        let github = makeGitHub()
        let error = await forgeError { _ = try await github.start(workflow, ref: "main", inputs: [:]) }
        XCTAssertEqual(error, .server(status: 422,
                                      message: "Workflow does not have 'workflow_dispatch' trigger"))
    }
}

// MARK: - Capabilities follow the transport

extension ForgeAutomationTests {
    func testBothHostsOfferTheNewActionsWithForgeKitsOwnTransport() {
        let added: ForgeCapabilities = [.startRuns, .autoMerge, .updateBranch, .markReady]
        XCTAssertTrue(makeGitboy().capabilities.isSuperset(of: added))
        XCTAssertTrue(makeGitHub().capabilities.isSuperset(of: added))
    }

    /// An app's own GitHub client that has not added the new requests keeps
    /// compiling. The forge then does not offer what that client cannot do,
    /// and refuses instead of crashing if asked anyway.
    func testAGitHubTransportWithoutTheNewRequestsDoesNotOfferThem() async {
        // GitHubMappedTransport conforms to GitHubTransport only.
        let older = GitHubMappedTransport(base: GitHubHTTPTransport(session: StubURLProtocol.session(),
                                                                    token: "test-token"))
        let github = GitHubForge(client: older)

        for flag: ForgeCapabilities in [.startRuns, .autoMerge, .updateBranch, .markReady] {
            XCTAssertFalse(github.capabilities.contains(flag))
        }
        XCTAssertTrue(github.capabilities.contains(.pullDiffs), "What it can do is still offered")

        let listing = await forgeError { _ = try await github.workflows(in: self.repo(.github), ref: nil) }
        let merging = await forgeError {
            try await github.enableAutoMerge(self.pull(.github), method: .squash,
                                             expectedHeadSHA: self.headSHA)
        }
        for error in [listing, merging] {
            guard case .server(let status, let message) = error else {
                return XCTFail("Expected a refusal, got \(String(describing: error))")
            }
            XCTAssertEqual(status, 0)
            XCTAssertFalse(message.isEmpty)
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty, "Nothing is sent for an unsupported call")
    }
}

// MARK: - Pull requests that move by themselves

extension ForgeAutomationTests {
    func testGitboyQueuesAMergePinnedToTheHead() async throws {
        StubURLProtocol.stub("pulls/7/auto-merge", status: 200,
                             body: #"{"method":"squash","state":"pending","actor_username":"octo"}"#)

        try await makeGitboy().enableAutoMerge(pull(.testGitboy), method: .squash, expectedHeadSHA: headSHA)

        XCTAssertEqual(StubURLProtocol.requests.last?.method, "PUT")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/pulls/7/auto-merge")
        let body = try lastBody()
        XCTAssertEqual(body["method"] as? String, "squash")
        XCTAssertEqual(body["expected_head_sha"] as? String, headSHA)
    }

    func testGitboyRefusesAQueuedRebaseBeforeAskingTheServer() async {
        let gitboy = makeGitboy()
        let error = await forgeError {
            try await gitboy.enableAutoMerge(self.pull(.testGitboy), method: .rebase,
                                             expectedHeadSHA: self.headSHA)
        }
        guard case .validation = error else {
            return XCTFail("Expected a local refusal, got \(String(describing: error))")
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testGitboyHeadThatMovedIsWordedForTheScreen() async throws {
        try Fixture.stub("gitboy/error-auto-merge-head")
        try Fixture.stub("gitboy/error-update-branch-head")
        let gitboy = makeGitboy()

        let queued = await forgeError {
            try await gitboy.enableAutoMerge(self.pull(.testGitboy), method: .merge,
                                             expectedHeadSHA: self.headSHA)
        }
        let updated = await forgeError {
            try await gitboy.updateBranch(of: self.pull(.testGitboy), expectedHeadSHA: self.headSHA)
        }

        XCTAssertEqual(queued, .conflict("The branch moved. Reload and try again."))
        XCTAssertEqual(updated, .conflict("The branch moved. Reload and try again."))
    }

    /// Any other 409 keeps the server's own sentence: it names the fix.
    func testGitboyClosedPullRequestKeepsTheServersSentence() async throws {
        try Fixture.stub("gitboy/error-ready-closed")
        let gitboy = makeGitboy()
        let error = await forgeError { try await gitboy.markReady(self.pull(.testGitboy)) }
        XCTAssertEqual(error, .conflict("Pull request is closed"))
    }

    func testGitboyTakesBackUpdatesAndMarksReady() async throws {
        StubURLProtocol.stub("pulls/7/auto-merge", status: 200, body: "null")
        StubURLProtocol.stub("pulls/7/update-branch", status: 200, body: #"{"index":7}"#)
        StubURLProtocol.stub("pulls/7/ready", status: 200, body: #"{"index":7}"#)
        let gitboy = makeGitboy()

        try await gitboy.disableAutoMerge(pull(.testGitboy))
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "DELETE")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/pulls/7/auto-merge")

        try await gitboy.updateBranch(of: pull(.testGitboy), expectedHeadSHA: headSHA)
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/pulls/7/update-branch")
        XCTAssertEqual(try lastBody()["expected_head_sha"] as? String, headSHA)

        try await gitboy.markReady(pull(.testGitboy))
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/pulls/7/ready")
    }

    /// gitboy keeps the auto-merge row after the merge is made or taken back.
    /// Only a pending one is a merge still to come.
    func testGitboyDetailSaysWhetherAMergeIsQueued() async throws {
        let base = #"{"index":7,"title":"Add pulls","state":"open","head_sha":"abc","head_branch":"","status":"mergeable""#
        StubURLProtocol.stub("pulls/7/reviews", status: 404)
        StubURLProtocol.stub("pulls/7", status: 200, body: base + """
        ,"auto_merge":{"method":"squash","state":"pending","reason":"Waiting for 1 check",
                       "actor_username":"octo"}}
        """)
        let queued = try await makeGitboy().pullRequest(in: repo(.testGitboy), number: 7)
        XCTAssertEqual(queued.autoMerge,
                       ForgeAutoMerge(method: .squash, requestedBy: "octo", reason: "Waiting for 1 check"))

        StubURLProtocol.reset()
        StubURLProtocol.stub("pulls/7/reviews", status: 404)
        StubURLProtocol.stub("pulls/7", status: 200, body: base + """
        ,"auto_merge":{"method":"squash","state":"canceled","reason":"Canceled by octo",
                       "actor_username":"octo"}}
        """)
        let canceled = try await makeGitboy().pullRequest(in: repo(.testGitboy), number: 7)
        XCTAssertNil(canceled.autoMerge)

        StubURLProtocol.reset()
        StubURLProtocol.stub("pulls/7/reviews", status: 404)
        StubURLProtocol.stub("pulls/7", status: 200, body: base + #","auto_merge":null}"#)
        let never = try await makeGitboy().pullRequest(in: repo(.testGitboy), number: 7)
        XCTAssertNil(never.autoMerge)
    }

    private func stubGitHubPull(extra: String = "") {
        StubURLProtocol.stub("repos/octo/app/pulls/7", status: 200, body: """
        {"number":7,"title":"Add pulls","state":"open","node_id":"PR_kwDOexample",
         "head":{"ref":"pulls","sha":"\(headSHA)"},"base":{"ref":"main","sha":"def"}\(extra)}
        """)
    }

    func testAccountChangeDuringNodeLookupPreventsMutationEvenAfterSwitchingBack() async {
        let transport = GitHubHTTPTransport(session: StubURLProtocol.session(), token: "first")
        let github = GitHubForge(client: transport)
        StubURLProtocol.stub("pulls/7", status: 200, body: #"{"number":7,"title":"Test","node_id":"PR_test"}"#) {
            let switched = DispatchSemaphore(value: 0)
            Task {
                await transport.setToken("second")
                await transport.setToken("first")
                switched.signal()
            }
            XCTAssertEqual(switched.wait(timeout: .now() + 3), .success)
        }
        let error = await forgeError {
            try await github.enableAutoMerge(self.pull(.github), method: .merge, expectedHeadSHA: self.headSHA)
        }
        XCTAssertEqual(error, .notSignedIn)
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["GET"])
    }

    func testAutoMergeNeedsAHeadBeforeLookupOrMutation() async throws {
        let clients: [any Forge] = [makeGitHub(), makeGitboy()]
        for forge in clients {
            let error = await forgeError {
                try await forge.enableAutoMerge(self.pull(forge.host), method: .merge, expectedHeadSHA: "")
            }
            guard case .validation? = error else { return XCTFail("Expected an empty head to be refused") }
        }
        let transport = GitHubHTTPTransport(session: StubURLProtocol.session(), token: "test")
        for sha in [nil, "", "  "] as [String?] {
            do {
                try await transport.setPullAutoMerge(pullNodeID: "id", method: .merge, expectedHeadSHA: sha)
                XCTFail("Expected a missing head to be refused")
            } catch GitHubError.invalidResponse {}
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testGitHubQueuesAMergeThroughGraphQLWithThePullRequestsNodeID() async throws {
        stubGitHubPull()
        StubURLProtocol.stub("api.github.com/graphql", status: 200,
                             body: #"{"data":{"enablePullRequestAutoMerge":{"clientMutationId":null}}}"#)

        try await makeGitHub().enableAutoMerge(pull(.github), method: .squash, expectedHeadSHA: headSHA)

        XCTAssertEqual(StubURLProtocol.requests.map(\.url), [
            "https://api.github.com/repos/octo/app/pulls/7",
            "https://api.github.com/graphql",
        ])
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "POST")
        let body = try lastBody()
        XCTAssertTrue((body["query"] as? String ?? "").contains("enablePullRequestAutoMerge"))
        let variables = try XCTUnwrap(body["variables"] as? [String: String])
        XCTAssertEqual(variables, ["id": "PR_kwDOexample", "method": "SQUASH", "oid": headSHA])
    }

    func testMalformedGraphQLSuccessIsNotAQueuedMerge() async {
        for body in ["not json", "{}", #"{"data":null}"#, #"{"data":{}}"#,
                     #"{"data":{"enablePullRequestAutoMerge":null}}"#, #"{"data":{"other":{}}}"#] {
            StubURLProtocol.reset()
            stubGitHubPull()
            StubURLProtocol.stub("api.github.com/graphql", status: 200, body: body)
            let error = await forgeError {
                try await self.makeGitHub().enableAutoMerge(self.pull(.github), method: .merge,
                                                           expectedHeadSHA: self.headSHA)
            }
            XCTAssertEqual(error, .invalidResponse, body)
        }
    }

    /// GitHub answers a refused mutation with 200 and an `errors` list.
    func testGitHubRefusedMutationIsAnErrorInGitHubsWords() async {
        stubGitHubPull()
        StubURLProtocol.stub("api.github.com/graphql", status: 200, body: """
        {"data":{"enablePullRequestAutoMerge":null},
         "errors":[{"type":"UNPROCESSABLE","message":"Pull request is in clean status"}]}
        """)
        let github = makeGitHub()
        let error = await forgeError {
            try await github.enableAutoMerge(self.pull(.github), method: .merge,
                                             expectedHeadSHA: self.headSHA)
        }
        XCTAssertEqual(error, .server(status: 422, message: "Pull request is in clean status"))
    }

    func testGitHubTakesAMergeBackAndMarksReadyThroughGraphQL() async throws {
        stubGitHubPull()
        StubURLProtocol.stub("api.github.com/graphql", status: 200, body: #"{"data":{}}"#)
        let github = makeGitHub()

        try await github.disableAutoMerge(pull(.github))
        var body = try lastBody()
        XCTAssertTrue((body["query"] as? String ?? "").contains("disablePullRequestAutoMerge"))
        XCTAssertEqual(body["variables"] as? [String: String], ["id": "PR_kwDOexample"])

        try await github.markReady(pull(.github))
        body = try lastBody()
        XCTAssertTrue((body["query"] as? String ?? "").contains("markPullRequestReadyForReview"))
        XCTAssertEqual(body["variables"] as? [String: String], ["id": "PR_kwDOexample"])
    }

    func testGitHubUpdatesTheBranchPinnedToTheHead() async throws {
        StubURLProtocol.stub("pulls/7/update-branch", status: 202,
                             body: #"{"message":"Updating pull request branch.","url":"https://github.com/octo/app/pull/7"}"#)

        try await makeGitHub().updateBranch(of: pull(.github), expectedHeadSHA: headSHA)

        XCTAssertEqual(StubURLProtocol.requests.last?.method, "PUT")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://api.github.com/repos/octo/app/pulls/7/update-branch")
        XCTAssertEqual(try lastBody()["expected_head_sha"] as? String, headSHA)
    }

    func testGitHubDetailSaysWhetherAMergeIsQueued() async throws {
        stubGitHubPull(extra: #","auto_merge":{"merge_method":"squash","enabled_by":{"login":"octo"}}"#)
        StubURLProtocol.stub("repos/octo/app/pulls/7/reviews", status: 200, body: "[]")
        StubURLProtocol.stub("check-runs", status: 200, body: #"{"check_runs":[]}"#)

        let queued = try await makeGitHub().pullRequest(in: repo(.github), number: 7)
        XCTAssertEqual(queued.autoMerge, ForgeAutoMerge(method: .squash, requestedBy: "octo", reason: nil))

        StubURLProtocol.reset()
        stubGitHubPull(extra: #","auto_merge":null"#)
        StubURLProtocol.stub("repos/octo/app/pulls/7/reviews", status: 200, body: "[]")
        StubURLProtocol.stub("check-runs", status: 200, body: #"{"check_runs":[]}"#)
        let plain = try await makeGitHub().pullRequest(in: repo(.github), number: 7)
        XCTAssertNil(plain.autoMerge)
    }
}

extension ForgeAutomationTests {
    func testLineReviewChecksHeadBeforePostingOneReview() async throws {
        let forge: any Forge = makeGitHub()
        XCTAssertTrue(forge.capabilities.contains(.lineComments))
        let diff = ForgePullDiff(text: "patch", headSHA: headSHA)
        let comments = [
            ForgeLineComment(position: .init(diff: diff, oldPath: "leaf", oldLine: 4), body: "Deleted"),
            ForgeLineComment(position: .init(diff: diff, oldPath: "old", newPath: "leaf", oldLine: 8, newLine: 9),
                             body: "Range", newStartLine: 6),
        ]
        StubURLProtocol.stub("pulls/7", status: 200, body: #"{"head":{"sha":"moved"}}"#)
        let error = await forgeError {
            try await forge.review(self.pull(.github), verdict: .comment, body: "Notes",
                                   comments: comments)
        }
        guard case .conflict? = error else { return XCTFail("Expected conflict") }
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["GET"])
        StubURLProtocol.reset()
        StubURLProtocol.stub("pulls/7", status: 200, body: #"{"head":{"sha":"\#(headSHA)"}}"#)
        StubURLProtocol.stub("pulls/7/reviews", status: 200,
                             body: #"{"id":1,"state":"CHANGES_REQUESTED","commit_id":"\#(headSHA)"}"#)
        try await forge.review(pull(.github), verdict: .requestChanges, body: "Notes",
                               comments: comments)
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["GET", "POST"])
        let payload = try lastBody()
        XCTAssertEqual(payload["event"] as? String, "REQUEST_CHANGES")
        XCTAssertEqual(payload["commit_id"] as? String, headSHA)
        let rows = try XCTUnwrap(payload["comments"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?["side"] as? String, "LEFT")
        XCTAssertNil(rows.first?["start_line"])
        XCTAssertEqual(rows.last?["path"] as? String, "leaf")
        XCTAssertEqual(rows.last?["line"] as? Int, 9)
        XCTAssertEqual(rows.last?["start_side"] as? String, "RIGHT")
        XCTAssertEqual(rows.last?["start_line"] as? Int, 6)
    }

    func testLineReviewRejectsUnconfirmedWrites() async throws {
        for (status, answer) in [(200, "[]"), (200, "{}"), (200, #"{"id":1,"head":{}}"#),
                                 (200, #"{"id":1,"commit_id":"other","state":"COMMENTED"}"#), (408, "")] {
            StubURLProtocol.reset()
            StubURLProtocol.stub("pulls/7", status: 200, body: #"{"head":{"sha":"\#(headSHA)"}}"#)
            StubURLProtocol.stub("pulls/7/reviews", status: status, body: answer)
            do {
                try await makeGitHub().review(pull(.github), verdict: .comment, body: "Notes",
                    comments: [ForgeLineComment(position: .init(diff: ForgePullDiff(text: "", headSHA: headSHA),
                                                                newPath: "a", newLine: 1), body: "Hi")])
                XCTFail("Unconfirmed review accepted")
            } catch let error as ForgeSubmissionUncertain {
                XCTAssertTrue(error.localizedDescription.contains("may have been sent"))
            }
            XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["GET", "POST"])
        }
    }

    func testReviewWritePolicyDeclinesRedirects() throws {
        let url = try XCTUnwrap(URL(string: "https://api.github.com/graphql"))
        let target = try XCTUnwrap(URL(string: "https://api.github.com/moved"))
        let task = URLSession.shared.dataTask(with: url)
        defer { task.cancel() }
        for status in [302, 307] {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status,
                httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString]))
            let decision = expectation(description: "Reject redirect")
            ReviewWritePolicy().urlSession(.shared, task: task, willPerformHTTPRedirection: response,
                                            newRequest: URLRequest(url: target)) { next in
                XCTAssertNil(next)
                decision.fulfill()
            }
            wait(for: [decision], timeout: 1)
        }
    }

    func testReviewWriteRejectsSameOriginRedirects() async {
        // Corelibs traps on URLProtocol redirect callbacks. Exercise the HTTP
        // response here and the delegate decision separately on those platforms.
        #if canImport(FoundationNetworking)
        let simulateRedirect = false
        #else
        let simulateRedirect = true
        #endif
        for status in [302, 307] {
            StubURLProtocol.reset()
            StubURLProtocol.stub("graphql", status: status,
                                 headers: ["Location": "https://api.github.com/moved"], redirect: simulateRedirect)
            let error = await forgeError { try await self.makeGitHub().reply(to: "t", body: "Hi") }
            guard case .server(status, _)? = error else { return XCTFail("Expected redirect rejection") }
            XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["POST"])
        }
    }

    func testPartialReplyErrorsLeaveSubmissionUncertain() async throws {
        StubURLProtocol.stub("graphql", status: 200, body: """
        {"data":{"addPullRequestReviewThreadReply":{"comment":null}},
         "errors":[{"message":"Unavailable","path":["addPullRequestReviewThreadReply","comment","id"]}]}
        """)
        do {
            try await makeGitHub().reply(to: "t", body: "Hi")
            XCTFail("Reply was not confirmed")
        } catch is ForgeSubmissionUncertain {}
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["POST"])
    }

    func testMalformedMutationAnswers() async throws {
        StubURLProtocol.stub("graphql", status: 200,
                             body: #"{"data":{"addPullRequestReviewThreadReply":{"comment":{"id":" "}}}}"#)
        StubURLProtocol.stub("graphql", status: 200,
                             body: #"{"data":{"resolveReviewThread":{"thread":{"id":"t","isResolved":1}}}}"#)
        do {
            try await makeGitHub().reply(to: "t", body: "Hi")
            XCTFail("Blank comment ID")
        } catch is ForgeSubmissionUncertain {}
        do {
            try await makeGitHub().setReviewThreadResolved("t", resolved: true)
            XCTFail("Non-boolean resolution")
        } catch is ForgeSubmissionUncertain {}
    }

    func testLostMutationAnswer() async throws {
        StubURLProtocol.fail("graphql", with: .networkConnectionLost)
        for reply in [true, false] {
            do {
                if reply { try await makeGitHub().reply(to: "t", body: "Hi") }
                else { try await makeGitHub().setReviewThreadResolved("t", resolved: true) }
                XCTFail("Missing answer")
            } catch let error as ForgeSubmissionUncertain {
                XCTAssertTrue(error.localizedDescription.contains("may have been sent"))
            }
        }
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["POST", "POST"])
    }

    func testUnknownOrMixedDiffHeadsFailLocally() async {
        for heads: [String?] in [[nil], [headSHA, "other"]] {
            let comments = heads.map {
                ForgeLineComment(position: .init(diff: ForgePullDiff(text: "", headSHA: $0),
                                                  newPath: "leaf", newLine: 1), body: "Hi")
            }
            let error = await forgeError {
                try await self.makeGitHub().review(self.pull(.github), verdict: .comment, body: "", comments: comments)
            }
            guard case .validation? = error else { return XCTFail("Expected validation") }
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    private var threadPage: String {
        """
        {"data":{"repository":{"pullRequest":{"reviewThreads":{
          "pageInfo":{"hasNextPage":true,"endCursor":"next"},
          "nodes":[{"id":"t1","path":"leaf","diffSide":"LEFT","line":null,"originalLine":4,
          "isResolved":true,"isOutdated":true,"comments":{
            "nodes":[{"id":"a","author":{"login":"fernfox"},"body":"Root"}],
            "pageInfo":{"hasNextPage":true,"endCursor":"more"}}}]
        }}}}}
        """
    }

    func testOutdatedThreadAndLaterReply() async throws {
        StubURLProtocol.stub("graphql", status: 200, body: threadPage)
        StubURLProtocol.stub("graphql", status: 200, body: """
        {"data":{"node":{"comments":{"nodes":[{"id":"b","author":null,"body":"Reply"}],
          "pageInfo":{"hasNextPage":false}}}}}
        """)
        let page = try await makeGitHub().reviewThreads(on: pull(.github), cursor: "here")
        XCTAssertEqual(page.next, "next")
        let thread = try XCTUnwrap(page.items.first)
        XCTAssertTrue(thread.isOutdated && thread.isResolved)
        XCTAssertEqual(thread.line, 4)
        XCTAssertEqual(thread.position.oldPath, "leaf")
        XCTAssertEqual(thread.position.oldLine, 4)
        XCTAssertNil(thread.position.newLine)
        XCTAssertEqual(thread.author, "fernfox")
        XCTAssertEqual(thread.replies.first?.body, "Reply")
        XCTAssertEqual((try lastBody()["variables"] as? [String: String])?["after"], "more")
    }

    func testFailedReplyPageFailsWholeRead() async {
        StubURLProtocol.stub("graphql", status: 200, body: threadPage)
        StubURLProtocol.stub("graphql", status: 200, body: #"{"data":{"node":null},"errors":[{"message":"Denied"}]}"#)
        let error = await forgeError {
            _ = try await self.makeGitHub().reviewThreads(on: self.pull(.github), cursor: nil)
        }
        XCTAssertNotNil(error)
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
    }

    func testGitboyHasNoLineComments() async {
        let forge: any Forge = makeGitboy()
        XCTAssertFalse(forge.capabilities.contains(.lineComments))
        let error = await forgeError { try await forge.reply(to: "t1", body: "Reply") }
        guard case .server(0, _)? = error else { return XCTFail("Expected unsupported") }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }
}

extension ForgeAutomationTests {
    func testTokenChangeAfterConfirmedReplyPreservesSuccess() async throws {
        let transport = GitHubHTTPTransport(session: StubURLProtocol.session(), token: "first")
        let forge = GitHubForge(client: transport)
        StubURLProtocol.stub("graphql", status: 200, body: """
        {"data":{"addPullRequestReviewThreadReply":{"comment":{"id":"b"}}}}
        """)
        try await forge.github(reviewWrite: true) {
            try await transport.reply(to: "t1", body: "Updated")
            // Switch after validation, before the credential scope returns.
            await transport.setToken("second")
        }
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["POST"])
    }

    func testReplyAndToggleResolutionByThreadID() async throws {
        let forge: any Forge = makeGitHub()
        StubURLProtocol.stub("graphql", status: 200, body: """
        {"data":{"addPullRequestReviewThreadReply":{"comment":{"id":"b"}}}}
        """)
        try await forge.reply(to: "t1", body: "Updated")
        let payload = try lastBody()
        XCTAssertEqual(payload["variables"] as? [String: String], ["id": "t1", "body": "Updated"])
        for resolved in [true, false] {
            let action = resolved ? "resolveReviewThread" : "unresolveReviewThread"
            StubURLProtocol.reset()
            StubURLProtocol.stub("graphql", status: 200, body: """
            {"data":{"\(action)":{"thread":{"id":"t1","isResolved":\(resolved)}}}}
            """)
            try await forge.setReviewThreadResolved("t1", resolved: resolved)
            let query = try XCTUnwrap(try lastBody()["query"] as? String)
            XCTAssertTrue(query.contains(action + "("))
        }
    }
}
