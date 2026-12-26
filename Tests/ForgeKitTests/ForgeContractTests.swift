import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ForgeKit

final class ForgeContractTests: XCTestCase {
    private typealias Decode = () async throws -> any Encodable

    func testRecordedResponsesProduceTheExpectedModels() async throws {
        let decoders = gitboyDecoders().merging(githubDecoders()) { first, _ in first }
        let names = try Fixture.names()
        XCTAssertEqual(names, Set(decoders.keys), "Every fixture must have a decoder")
        defer { StubURLProtocol.reset() }
        for name in names.sorted() {
            do {
                let fixture = try Fixture.load(name)
                let decode = try XCTUnwrap(decoders[name], name)
                let answers: [Fixture.Response?] = [fixture.response, fixture.legacy]
                for case let answer? in answers {
                    StubURLProtocol.reset()
                    try fixture.stub(answer)
                    let actual = try await decode()
                    try fixture.assertModel(actual, name: name)
                    let path = URLComponents(string: fixture.request.path)?.percentEncodedPath
                    XCTAssertTrue(StubURLProtocol.requests.contains {
                        $0.method == fixture.request.method &&
                            URLComponents(string: $0.url)?.percentEncodedPath == path
                    }, "The client never requested \(name)")
                }
            } catch {
                XCTFail("\(name): \(error)")
            }
        }
    }

    private func gitboyDecoders() -> [String: Decode] {
        let host = ForgeHost.testGitboy
        let client = GitboyClient(host: host, token: "test-token", session: StubURLProtocol.session())
        let flow = GitboyDeviceFlow(host: host, session: StubURLProtocol.session())
        let repo = Self.repository(host)
        let issue = Self.issueRow(repo, 12)
        let pull = Self.pullRow(repo, 7)

        var cases: [String: Decode] = [
            "user": { try await client.currentUser() },
            "repos": { try await Page(client.repos(cursor: nil, query: nil)) },
            "pulls": { try await Page(client.pullRequests(in: repo, state: .open, cursor: nil)) },
            "pull": {
                try Fixture.stub("gitboy/pull-reviews-legacy")
                return try await client.pullRequest(in: repo, number: 7)
            },
            "pull-reviews": { try await client.pullReviews(in: repo, number: 7) },
            "pull-reviews-legacy": {
                try Fixture.stub("gitboy/pull")
                return try await client.pullReviews(in: repo, number: 7)
            },
            "pull-diff": { try await client.diff(of: pull) },
            "error-pull-diff-large": { try await Self.refusal { _ = try await client.diff(of: pull) } },
            "pull-merge": { try await Merge(client.merge(pull, method: .squash, expectedHeadSHA: "head-sha")) },
            "error-merge-head": { try await Merge(client.merge(pull, method: .merge, expectedHeadSHA: "old")) },
            "error-merge-target": { try await Merge(client.merge(pull, method: .merge, expectedHeadSHA: "head-sha")) },
            "error-merge-blocked": { try await Merge(client.merge(pull, method: .merge, expectedHeadSHA: "head-sha")) },
            "error-review-head": {
                try await Self.refusal { try await client.review(pull, verdict: .approve, body: "", expectedHeadSHA: "old") }
            },
            "error-auto-merge-head": {
                try await Self.refusal { try await client.enableAutoMerge(pull, method: .merge, expectedHeadSHA: "old") }
            },
            "error-update-branch-head": {
                try await Self.refusal { try await client.updateBranch(of: pull, expectedHeadSHA: "old") }
            },
            "error-ready-closed": { try await Self.refusal { try await client.markReady(pull) } },
            "issues": { try await Page(client.issues(in: repo, state: .open, query: nil, cursor: nil)) },
            "issue": {
                try Fixture.stub("gitboy/issue-comments")
                return try await client.issue(in: repo, number: 12)
            },
            "issue-comments": { try await client.comments(on: Self.pullRow(repo, 12)) },
            "pull-comments": { try await client.comments(on: pull) },
            "issue-create": { try await client.createIssue(in: repo, title: "New issue", body: "Please fix") },
            "issue-comment-create": { try await client.comment(on: Self.issueRow(repo, 13), body: "On it") },
            "issue-close": { try await client.setState(of: Self.issueRow(repo, 13), to: .closed) },
            "error-issue-scope": { try await Self.refusal { _ = try await client.comments(on: pull) } },
            "error-issues-scope": {
                try await Self.refusal {
                    _ = try await client.issues(in: repo, state: .open, query: nil, cursor: nil)
                }
            },
            "pipelines": { try await Page(client.runs(in: repo, branch: nil, cursor: nil)) },
            "pipeline": { try await client.run(in: repo, id: "7") },
            "rerun-support": { try await client.checkRerunSupport(in: repo) },
            "rerun-legacy": { try await client.checkRerunSupport(in: repo) },
            "pipeline-finished": {
                try Fixture.stub("gitboy/rerun-support")
                try await client.checkRerunSupport(in: repo)
                return try await client.run(in: repo, id: "8")
            },
            "pipeline-rerun": {
                try Fixture.stub("gitboy/rerun-support")
                try Fixture.stub("gitboy/pipeline-finished")
                try await client.checkRerunSupport(in: repo)
                let detail = try await client.run(in: repo, id: "8")
                try await client.perform(.rerunAll, on: detail.run)
                return client.capabilities.contains(.rerunWholeRun)
            },
            "pull-pipeline": { try await client.run(in: repo, id: "17") },
            "pull-pipelines": {
                try Fixture.stub("gitboy/pull")
                try Fixture.stub("gitboy/pull-pipeline")
                return try await client.pullRequest(in: repo, number: 7).checks
            },
            "pipeline-start": { try await client.start(Self.workflow(repo), ref: "main", inputs: ["version": "1.2.0"]) },
            "error-pipeline-start": {
                try await Self.refusal { _ = try await client.start(Self.workflow(repo), ref: "main", inputs: [:]) }
            },
            "workflows": { try await client.workflows(in: repo, ref: nil) },
            "runners": {
                try await RunnerModels(runners: client.runners(.mine), computers: client.computers())
            },
            "runners-legacy": { try await client.runners(.mine) },
            "fleet": { try await client.runnerFleet() },
            "fleet-legacy": {
                try Fixture.stub("gitboy/runners")
                try Fixture.stub("gitboy/org-runners-legacy")
                try Fixture.stub("gitboy/repo-runners-legacy")
                return try await client.runnerFleet(fallbackScopes: [
                    .mine, .org("acme"), .repo(owner: "acme", name: "app")
                ])
            },
            "org-runners-legacy": { try await client.runners(.org("acme")) },
            "repo-runners-legacy": { try await client.runners(.repo(owner: "acme", name: "app")) },
            "repo-runners": { try await client.runners(.repo(owner: "octo", name: "app")) },
            "org-runners": { try await client.runners(.org("acme")) },
            "runner-pause": { try await client.setPaused(true, runner: Self.runner(host)) },
            "error-runner-scope": { try await Self.refusal { _ = try await client.runners(.mine) } },
            "issue-agent-sessions": { try await client.agentSessions(on: issue) },
            "agent-sessions": { try await client.myAgentSessions() },
            "agent-session-start": {
                try await client.startAgentSession(on: issue, computer: Self.computer(host), harness: "claude")
            },
            "agent-session-cancel": {
                try Fixture.stub("gitboy/issue-agent-sessions")
                let sessions = try await client.agentSessions(on: issue)
                return try await client.cancel(XCTUnwrap(sessions.first))
            },
            "error-agent-limit": {
                try await Self.refusal {
                    _ = try await client.startAgentSession(on: issue, computer: Self.computer(host), harness: "claude")
                }
            },
            "error-agent-active": {
                try await Self.refusal {
                    _ = try await client.startAgentSession(on: issue, computer: Self.computer(host), harness: "claude")
                }
            },
            "tokens": {
                let info = try await client.tokenInfo()
                let token = try XCTUnwrap(info)
                return Token(name: token.name, scopes: token.scopes, expiresAt: token.expiresAt)
            },
            "device-code": { try await flow.requestCode() },
            "oauth-authorize": {
                let browser = try await SessionTests.browser(flow)
                return Approval(userCode: browser.userCode, approvalURL: browser.approvalURL,
                                expiresIn: browser.expiresIn)
            },
            "oauth-code": {
                try Fixture.stub("gitboy/oauth-authorize")
                let browser = try await SessionTests.browser(flow)
                let state = try SessionTests.fields(0)["state"]
                let callback = try SessionTests.callback(state: XCTUnwrap(state))
                return try await browser.complete(callback: callback)
            },
            "oauth-refresh": {
                try await SessionTests.client().currentCredential()
            },
            "oauth-invalid-grant": {
                do {
                    _ = try await SessionTests.client().currentCredential()
                    throw ForgeError.invalidResponse
                } catch ForgeSessionError.refreshRefused {
                    return ["reason": "refreshRefused"]
                }
            },
            "error-sign-in": { try await Self.refusal { _ = try await client.currentUser() } },
        ]
        cases["error-forbidden"] = cases["error-issues-scope"]
        cases["error-agent-throttle"] = cases["error-agent-limit"]
        for name in ["token", "renewable", "authorization-pending", "slow-down", "access-denied", "expired-token", "invalid-grant"] {
            cases["device-" + name] = { try await Poll(flow.poll(deviceCode: "device-1")) }
        }
        return Dictionary(uniqueKeysWithValues: cases.map { ("gitboy/" + $0.key, $0.value) })
    }

    private func githubDecoders() -> [String: Decode] {
        let client = GitHubForge(client: GitHubHTTPTransport(session: StubURLProtocol.session(), token: "test-token"))
        let repo = Self.repository(.github)
        let cases: [String: Decode] = [
            "user": { try await client.currentUser() },
            "repos": { try await Page(client.repos(cursor: nil, query: nil)) },
            "pulls": { try await Page(client.pullRequests(in: repo, state: .open, cursor: nil)) },
            "pull": { try await Self.githubPull(client, repo, testing: "pull") },
            "pull-reviews": { try await Self.githubPull(client, repo, testing: "pull-reviews").reviews },
            "pull-checks": { try await Self.githubPull(client, repo, testing: "pull-checks").checks },
            "pull-merge": {
                try await Merge(client.merge(Self.pullRow(repo, 12), method: .rebase, expectedHeadSHA: "head-sha"))
            },
            "issues": { try await Page(client.issues(in: repo, state: .open, query: nil, cursor: nil)) },
            "issue-search": { try await Page(client.issues(in: repo, state: .open, query: "crash", cursor: nil)) },
            "issue": {
                try Fixture.stub("github/issue-comments")
                return try await client.issue(in: repo, number: 5)
            },
            "issue-comments": { try await client.comments(on: Self.pullRow(repo, 5)) },
            "issue-close": { try await client.setState(of: Self.issueRow(repo, 5), to: .closed) },
            "issue-comment-create": { try await client.comment(on: Self.issueRow(repo, 7), body: "Ship it") },
            "runs": { try await Page(client.runs(in: repo, branch: nil, cursor: nil)) },
            "run": {
                try Fixture.stub("github/run-jobs")
                return try await client.run(in: repo, id: "77").run
            },
            "run-jobs": {
                try Fixture.stub("github/run")
                return try await client.run(in: repo, id: "77").jobs
            },
            "runners": { try await client.runners(.repo(owner: "octo", name: "app")) },
            "error-runner-admin": {
                try await Self.refusal { _ = try await client.runners(.repo(owner: "octo", name: "app")) }
            },
            "workflows": { try await client.workflows(in: repo, ref: nil) },
        ]
        return Dictionary(uniqueKeysWithValues: cases.map { ("github/" + $0.key, $0.value) })
    }

    private static func githubPull(_ client: GitHubForge, _ repo: ForgeRepo,
                                   testing fixture: String) async throws -> ForgePullRequestDetail {
        for name in ["pull", "pull-reviews", "pull-checks"] where name != fixture {
            try Fixture.stub("github/" + name)
        }
        return try await client.pullRequest(in: repo, number: 12)
    }

    private static func repository(_ host: ForgeHost) -> ForgeRepo {
        ForgeRepo(host: host, owner: "octo", name: "app", description: nil, isPrivate: false,
                  defaultBranch: "main", isArchived: false, updatedAt: nil,
                  webURL: host.webBase.appendingPathComponent("octo/app"))
    }

    private static func issueRow(_ repo: ForgeRepo, _ number: Int) -> ForgeIssue {
        ForgeIssue(repo: repo, number: number, title: "Crash on launch", author: "octo",
                   state: .open, labels: [], assignees: [], comments: 0, updatedAt: nil,
                   webURL: repo.webURL.appendingPathComponent("issues/\(number)"))
    }

    private static func pullRow(_ repo: ForgeRepo, _ number: Int) -> ForgePullRequest {
        ForgePullRequest(repo: repo, number: number, title: "Add pulls", author: "octo",
                         state: .open, isDraft: false, headBranch: "pulls", baseBranch: "main",
                         updatedAt: nil, webURL: repo.webURL.appendingPathComponent("pull/\(number)"))
    }

    private static func runner(_ host: ForgeHost) -> ForgeRunner {
        ForgeRunner(host: host, scope: .mine, runnerID: "run-1", name: "mini", labels: [],
                    isOnline: true, isPaused: false, isBusy: false, lastSeenAt: nil,
                    version: nil, os: nil, capacity: nil, isEphemeral: false, currentJobs: [])
    }

    private static func computer(_ host: ForgeHost) -> ForgeComputer {
        ForgeComputer(runner: Self.runner(host), harnesses: ["claude"])
    }

    private static func workflow(_ repo: ForgeRepo) -> ForgeWorkflow {
        let path = ".github/workflows/release.yml"
        return ForgeWorkflow(repo: repo, workflowID: path, name: "Release", path: path, inputs: [])
    }

    private static func refusal(_ operation: () async throws -> Void) async throws -> Refusal {
        do {
            try await operation()
        } catch let error as ForgeError {
            switch error {
            case .unauthorized(let message): return Refusal(kind: "unauthorized", message: message)
            case .missingScope(let scope): return Refusal(kind: "missingScope", scope: scope)
            case .rateLimited: return Refusal(kind: "rateLimited")
            case .conflict(let message): return Refusal(kind: "conflict", message: message)
            case .server(let status, let message): return Refusal(kind: "server", message: message, status: status)
            default: throw error
            }
        }
        throw ContractError.expectedRefusal
    }
}

private enum ContractError: Error { case expectedRefusal }

private struct Page<Item: Encodable & Hashable & Sendable>: Encodable {
    let items: [Item]
    let next: String?

    init(_ page: ForgePage<Item>) {
        items = page.items
        next = page.next
    }
}

private struct RunnerModels: Encodable {
    let runners: [ForgeRunner]
    let computers: [ForgeComputer]
}

private struct Token: Encodable {
    let name: String?
    let scopes: [String]
    let expiresAt: Date?
}

private struct Refusal: Encodable {
    let kind: String
    var message: String?
    var scope: String?
    var status: Int?
}

private struct Merge: Encodable {
    let kind: String
    var sha: String?
    var reasons: [String]?

    init(_ outcome: ForgeMergeOutcome) {
        switch outcome {
        case .merged(let sha): self.kind = "merged"
            self.sha = sha
        case .refused(let reasons): self.kind = "refused"
            self.reasons = reasons
        case .headMoved: self.kind = "headMoved"
        }
    }
}

private struct Poll: Encodable {
    let kind: String
    var credential: ForgeCredential?
    var interval: Int?

    init(_ state: GitboyDeviceFlow.PollState) {
        switch state {
        case .authorized(let credential): self.kind = "authorized"
            self.credential = credential
        case .pending: self.kind = "pending"
        case .slowDown(let interval): self.kind = "slowDown"
            self.interval = interval
        case .expired: self.kind = "expired"
        case .denied: self.kind = "denied"
        }
    }
}

private struct Approval: Encodable {
    let userCode: String
    let approvalURL: URL
    let expiresIn: Int
}
