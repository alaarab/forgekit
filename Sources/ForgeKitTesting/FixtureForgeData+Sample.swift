import Foundation
import ForgeKit

extension FixtureForge.Data {
    /// Sample repositories, conversations, and CI activity on the default host.
    public static var sample: Self { sample(for: FixtureForge.sampleHost) }

    /// The same sample data with IDs and links for the supplied host.
    public static func sample(for host: ForgeHost) -> Self {
        let now = Date()
        let user = ForgeUser(login: "morgan", displayName: "Morgan Lee", avatarURL: nil)
        let owner = "fieldwork"
        let app = ForgeRepo(host: host, owner: owner, name: "trail-notes",
                           description: "An offline field notebook.", isPrivate: false, defaultBranch: "main",
                           isArchived: false, updatedAt: now.addingTimeInterval(-600),
                           webURL: host.webBase.appendingPathComponent("\(owner)/trail-notes"))
        let site = ForgeRepo(host: host, owner: owner, name: "trail-guide",
                            description: "Documentation for Trail Notes.", isPrivate: true, defaultBranch: "main",
                            isArchived: false, updatedAt: now.addingTimeInterval(-86_400),
                            webURL: host.webBase.appendingPathComponent("\(owner)/trail-guide"))

        let sha = "a1b2c3d4e5f6789012345678901234567890abc"
        let workflow = ForgeWorkflow(repo: app, workflowID: "ci.yml", name: "Continuous integration",
                                     path: host.kind == .github ? ".github/workflows/ci.yml" : ".gitboy/ci.yml",
                                     inputs: [])
        let running = makeRun(workflow, number: 43, title: "Build map search", branch: "feature/map-search",
                              sha: sha + "1", status: .running, at: now.addingTimeInterval(-600))
        let failed = makeRun(workflow, number: 42, title: "Test offline sync", branch: "fix/offline-sync",
                             sha: sha + "2", status: .failed, at: now.addingTimeInterval(-1800))

        let brokenPull = makePull(in: app, number: 18, title: "Retry offline sync",
                                  body: "Retry failed uploads with backoff after the device reconnects.",
                                  branch: "fix/offline-sync", sha: failed.run.sha, state: .open, at: now.addingTimeInterval(-1500),
                                  check: .init(name: "Build and test", group: workflow.name, state: .failing,
                                               webURL: failed.run.webURL, seconds: 74, detail: "OfflineSyncTests failed."),
                                  mergeability: .blocked(["Required check Build and test failed."]))
        let readyPull = makePull(in: app, number: 17, title: "Improve trail marker contrast",
                                 body: "Use a darker outline for markers on the default map.",
                                 branch: "fix/marker-contrast", sha: sha + "3", state: .open, at: now.addingTimeInterval(-3600))
        let draft = makePull(in: app, number: 16, title: "Add map search",
                             body: "Search saved trails by name directly from the map.",
                             branch: "feature/map-search", sha: running.run.sha, state: .open,
                             draft: true, at: now.addingTimeInterval(-7200),
                             check: .init(name: "Build and test", group: workflow.name, state: .pending,
                                          webURL: running.run.webURL, seconds: nil, detail: nil),
                             mergeability: .blocked(["Required check Build and test is still running."]))
        let merged = makePull(in: app, number: 15, title: "Document offline maps",
                              body: "Explain how to download a map before leaving coverage.",
                              branch: "docs/offline-maps", sha: sha + "4", state: .merged,
                              at: now.addingTimeInterval(-86_400))

        let conversation = ForgeComment(id: "sync-comment", author: user.login,
                                        body: "I reproduced the failure after turning airplane mode off.",
                                        createdAt: now.addingTimeInterval(-1500))
        let diff = ForgePullDiff(text: """
            diff --git a/Sync.swift b/Sync.swift
            --- a/Sync.swift
            +++ b/Sync.swift
            @@ -1 +1 @@
            -try await upload()
            +try await retryWithBackoff { try await upload() }
            """ + "\n", headSHA: brokenPull.headSHA)
        let issue = makeIssue(in: app, number: 12, title: "Uploads stall after reconnecting",
                              body: "Queue an upload in airplane mode, then reconnect. The upload stays pending.",
                              state: .open, at: now.addingTimeInterval(-5400), assignees: [user.login],
                              comments: [conversation])
        let closedIssue = makeIssue(in: app, number: 10, title: "Map legend clips at large text sizes",
                                    body: "The final legend entry was clipped at the largest accessibility text size.",
                                    state: .closed, at: now.addingTimeInterval(-172_800))
        let guideIssue = makeIssue(in: site, number: 9, title: "Add a keyboard shortcuts page",
                                   body: "List the shortcuts for switching views and finding a trail.",
                                   state: .open, at: now.addingTimeInterval(-90_000))
        let computerRunner = makeRunner(host: host, scope: .mine, id: "1", name: "morgan-workstation", at: now)
        let repoRunner = makeRunner(host: host, scope: .repo(owner: app.owner, name: app.name),
                                    id: "2", name: "linux-build", at: now)
        let orgRunner = makeRunner(host: host, scope: .org(owner), id: "3", name: "shared-build", at: now)
        let computer = ForgeComputer(runner: computerRunner, harnesses: ["codex", "claude"])
        let sessionTime = now.addingTimeInterval(-1200)
        let session = ForgeAgentSession(host: host, sessionID: "1", repository: app.fullName,
                                        issueNumber: issue.issue.number, computerID: computerRunner.runnerID,
                                        computerName: computer.name, harness: "codex", status: .running,
                                        branch: "fix/offline-sync", requestedBy: user.login, pullRequestNumber: nil,
                                        pullRequestURL: nil, errorCode: nil, createdAt: sessionTime, updatedAt: sessionTime)

        var fixture = Self(user: user, repos: [app, site], pullRequests: [brokenPull, readyPull, draft, merged],
                    pullComments: [brokenPull.pull.id: [conversation]], pullDiffs: [brokenPull.pull.id: diff],
                    issues: [issue, closedIssue, guideIssue], runs: [running, failed],
                    logs: [
                        running.jobs[0].id: "Checking out feature/map-search\nResolving packages\nBuilding Trail Notes…\n",
                        failed.jobs[0].id: "Building Trail Notes\nRunning OfflineSyncTests\nerror: Upload was never retried.\n",
                    ],
                    runners: [computerRunner, repoRunner, orgRunner], computers: [computer],
                    agentSessions: [session], workflows: [workflow])
        fixture.repositoryLabels = [
            app.id: issue.issue.labels,
            site.id: guideIssue.issue.labels,
        ]
        fixture.notifications = [
            .init(id: "issue-12", repo: app.fullName, title: issue.issue.title, kind: .issue,
                  number: issue.issue.number, reason: "assign", isUnread: true,
                  updatedAt: issue.issue.updatedAt, webURL: issue.issue.webURL),
        ]
        let readme = Foundation.Data("# Trail Notes\nAn offline field notebook.\n".utf8)
        let main = app.defaultBranch
        var code = FixtureForge.RepositoryCode()
        code.branches = [.init(name: main, sha: sha, isDefault: true)]
        code.files[main] = [.init(path: "README.md", ref: main, size: readme.count, data: readme, isTruncated: false)]
        code.readmePaths[main] = "README.md"
        code.trees[main] = ["": [.init(name: "README.md", path: "README.md", kind: .file, size: readme.count)]]
        let commit = ForgeCommit(sha: sha, message: "Start Trail Notes", authorName: user.displayName,
                                 authorEmail: nil, authoredAt: now, committedAt: now, parents: [])
        code.history[main] = [.init(commit: commit, diff: nil)]
        code.changedPaths[sha] = ["README.md"]
        fixture.code[app.id] = code
        fixture.branchStatuses[app.id] = [main: .init(branch: main, sha: sha, subject: commit.message,
                                                       defaultBranch: main, ahead: 0, behind: 0)]
        return fixture
    }

    private static func makePull(in repo: ForgeRepo, number: Int, title: String, body: String, branch: String,
                                 sha: String, state: ForgePullState, draft: Bool = false, at date: Date,
                                 check: ForgeCheck? = nil, mergeability: ForgeMergeability = .clean) -> ForgePullRequestDetail {
        let path = repo.host.kind == .github ? "pull" : "pulls"
        let pull = ForgePullRequest(repo: repo, number: number, title: title, author: "riley", state: state,
                                    isDraft: draft, headBranch: branch, baseBranch: repo.defaultBranch, updatedAt: date,
                                    webURL: repo.webURL.appendingPathComponent("\(path)/\(number)"))
        let review = ForgeReview(reviewer: "morgan", state: .approved,
                                 body: "The new markers are much easier to read.", submittedAt: date)
        let approved = number == 17
        return .init(pull: pull, body: body, headSHA: sha, reviews: approved ? [review] : [],
                     reviewDecision: approved ? .approved : .reviewRequired,
                     mergeability: state == .open ? mergeability : .notOpen, checks: check.map { [$0] } ?? [],
                     commits: 2, additions: 24, deletions: 6, changedFiles: 2, comments: number == 18 ? 1 : 0)
    }

    private static func makeIssue(in repo: ForgeRepo, number: Int, title: String, body: String,
                                  state: ForgeIssueState, at date: Date, assignees: [String] = [],
                                  comments: [ForgeComment] = []) -> ForgeIssueDetail {
        let issue = ForgeIssue(repo: repo, number: number, title: title, author: "riley", state: state,
                               labels: [.init(name: repo.name == "trail-notes" ? "bug" : "documentation", colorHex: "D73A4A")],
                               assignees: assignees, comments: comments.count, updatedAt: date,
                               webURL: repo.webURL.appendingPathComponent("issues/\(number)"))
        return .init(issue: issue, body: body, comments: comments)
    }

    private static func makeRun(_ workflow: ForgeWorkflow, number: Int, title: String, branch: String,
                                sha: String, status: ForgeRunStatus, at date: Date) -> ForgeRunDetail {
        let id = String(number)
        let url = FixtureForge.runURL(in: workflow.repo, id: id)
        let finished = status.isTerminal ? date.addingTimeInterval(74) : nil
        let run = ForgeRun(repo: workflow.repo, runID: id, number: number, title: title,
                           workflow: workflow.name, branch: branch, sha: sha, event: "push", actor: "riley",
                           status: status, createdAt: date, updatedAt: finished ?? date, webURL: url)
        let job = ForgeJob(run: run, jobID: "build", name: "Build and test",
                           stage: workflow.repo.host.kind == .gitboy ? "test" : nil, status: status,
                           attempt: 1, allowFailure: false, failureReason: status == .failed ? "OfflineSyncTests failed." : nil,
                           startedAt: date, finishedAt: finished, runnerName: "linux-build", webURL: url)
        var jobs = [job]
        if status == .running {
            jobs.append(.init(run: run, jobID: "preview", name: "Publish preview", stage: "deploy", status: .waiting,
                              attempt: 1, allowFailure: false, failureReason: nil, startedAt: nil,
                              finishedAt: nil, runnerName: nil, webURL: url))
        }
        return .init(run: run, jobs: jobs, canRerunAll: status.isTerminal,
                     canRetryFailed: status == .failed, canCancel: !status.isTerminal)
    }

    private static func makeRunner(host: ForgeHost, scope: ForgeRunnerScope, id: String,
                                   name: String, at date: Date) -> ForgeRunner {
        .init(host: host, scope: scope, runnerID: id, name: name, labels: ["self-hosted", "linux"],
              isOnline: true, isPaused: false, isBusy: false, lastSeenAt: date, version: "1.2.0",
              os: "Linux", capacity: 1, isEphemeral: false, currentJobs: [])
    }
}
