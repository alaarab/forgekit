import Foundation

/// Which forge a screen is talking to. GitHub stays first-class; a gitboy
/// host is an additional account next to it, never a replacement.
public enum ForgeKind: String, Codable, Sendable, CaseIterable {
    case github
    case gitboy
}

/// A forge origin and the provider that serves it.
public struct ForgeHost: Codable, Hashable, Sendable, Identifiable {
    public let kind: ForgeKind
    /// A lowercase host with optional port. IPv6 literals include brackets.
    public let domain: String
    /// Whether this gitboy host uses plain HTTP.
    public let allowsInsecureLocalHTTP: Bool

    public init(kind: ForgeKind, domain: String) {
        self.init(kind: kind, domain: domain, allowsInsecureLocalHTTP: false)
    }

    private init(kind: ForgeKind, domain: String, allowsInsecureLocalHTTP: Bool) {
        self.kind = kind
        self.domain = domain
        self.allowsInsecureLocalHTTP = allowsInsecureLocalHTTP
    }

    public var id: String {
        allowsInsecureLocalHTTP ? "\(kind.rawValue):http://\(domain)" : "\(kind.rawValue):\(domain)"
    }

    var scheme: String { allowsInsecureLocalHTTP ? "http" : "https" }

    /// The web origin with a trailing slash.
    public var webBase: URL {
        URL(string: "\(scheme)://\(domain)/") ?? Self.placeholderBase
    }

    /// The API base with a trailing slash.
    public var apiBase: URL {
        switch kind {
        case .github:
            return URL(string: "https://api.github.com/")!
        case .gitboy:
            return URL(string: "\(scheme)://\(domain)/api/v1/") ?? Self.placeholderBase
        }
    }

    public static let github = ForgeHost(kind: .github, domain: "github.com")

    private static let placeholderBase = URL(string: "https://localhost/")!

    /// Builds a gitboy HTTPS host from an address, with an optional port.
    public static func gitboy(domain: String) throws -> ForgeHost {
        try gitboy(domain: domain, allowInsecureLocalHTTP: false)
    }

    /// The HTTP opt-in applies to bare addresses and pasted HTTP URLs.
    /// Pasted HTTPS URLs always use HTTPS. IPv6 literals require brackets.
    public static func gitboy(domain: String, allowInsecureLocalHTTP: Bool) throws -> ForgeHost {
        var value = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var useHTTP = allowInsecureLocalHTTP
        if value.hasPrefix("https://") {
            value.removeFirst("https://".count)
            useHTTP = false
        } else if value.hasPrefix("http://") {
            guard allowInsecureLocalHTTP else { throw ForgeError.invalidHost }
            value.removeFirst("http://".count)
        }
        if value.hasSuffix("/") {
            value.removeLast()
        }
        guard let address = ForgeHostAddress(value) else { throw ForgeError.invalidHost }
        guard !useHTTP || address.isLocal else {
            throw ForgeError.validation("Plain HTTP is only available for local gitboy addresses.")
        }
        return ForgeHost(kind: .gitboy, domain: address.domain, allowsInsecureLocalHTTP: useHTTP)
    }

    /// Validates a bare host and optional port. IPv6 literals require brackets.
    public static func isValidHost(_ value: String) -> Bool {
        ForgeHostAddress(value) != nil
    }

    private enum CodingKeys: String, CodingKey {
        case kind, domain, allowsInsecureLocalHTTP
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(ForgeKind.self, forKey: .kind)
        let domain = try container.decode(String.self, forKey: .domain)
        if try container.decodeIfPresent(Bool.self, forKey: .allowsInsecureLocalHTTP) == true {
            guard kind == .gitboy, let address = ForgeHostAddress(domain.lowercased()), address.isLocal else {
                throw DecodingError.dataCorruptedError(forKey: .allowsInsecureLocalHTTP, in: container,
                                                       debugDescription: "Plain HTTP requires a local gitboy address.")
            }
            self.init(kind: kind, domain: address.domain, allowsInsecureLocalHTTP: true)
        } else {
            self.init(kind: kind, domain: domain)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(domain, forKey: .domain)
        if allowsInsecureLocalHTTP {
            try container.encode(true, forKey: .allowsInsecureLocalHTTP)
        }
    }
}

/// The signed-in identity on a forge, normalized from either API's shape.
public struct ForgeUser: Codable, Hashable, Sendable {
    public let login: String
    public let displayName: String?
    public let avatarURL: URL?

    public init(login: String, displayName: String?, avatarURL: URL?) {
        self.login = login
        self.displayName = displayName
        self.avatarURL = avatarURL
    }
}

/// A repository on a forge, normalized so one list renders either host.
public struct ForgeRepo: Codable, Hashable, Sendable, Identifiable {
    public let host: ForgeHost
    public let owner: String
    public let name: String
    public let description: String?
    public let isPrivate: Bool
    public let defaultBranch: String
    public let isArchived: Bool
    public let updatedAt: Date?
    public let webURL: URL

    public init(host: ForgeHost, owner: String, name: String, description: String?,
                isPrivate: Bool, defaultBranch: String, isArchived: Bool,
                updatedAt: Date?, webURL: URL) {
        self.host = host
        self.owner = owner
        self.name = name
        self.description = description
        self.isPrivate = isPrivate
        self.defaultBranch = defaultBranch
        self.isArchived = isArchived
        self.updatedAt = updatedAt
        self.webURL = webURL
    }

    public var fullName: String { "\(owner)/\(name)" }
    public var id: String { "\(host.id)/\(owner)/\(name)" }
}

/// One page of a list. `next` is an opaque cursor; nil means last page.
public struct ForgePage<Item: Sendable & Hashable>: Sendable, Hashable {
    public let items: [Item]
    public let next: String?

    public init(items: [Item], next: String?) {
        self.items = items
        self.next = next
    }
}

/// What a host can do, so screens show or hide controls instead of forking per host.
public struct ForgeCapabilities: OptionSet, Sendable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let issues        = ForgeCapabilities(rawValue: 1 << 0)
    public static let pipelines     = ForgeCapabilities(rawValue: 1 << 1)
    public static let liveLogs      = ForgeCapabilities(rawValue: 1 << 2) // streamed (SSE) job logs
    public static let rerunWholeRun = ForgeCapabilities(rawValue: 1 << 3)
    public static let retryFailed   = ForgeCapabilities(rawValue: 1 << 4)
    public static let runners       = ForgeCapabilities(rawValue: 1 << 5)
    public static let pauseRunners  = ForgeCapabilities(rawValue: 1 << 6)
    public static let pullRequests  = ForgeCapabilities(rawValue: 1 << 7)
    /// Cancel one job and leave the rest of its run going.
    public static let cancelJob     = ForgeCapabilities(rawValue: 1 << 8)
    /// Start a job that is waiting on a person.
    public static let playJob       = ForgeCapabilities(rawValue: 1 << 9)
    /// `ForgeRunnerScope.mine`: the signed-in account's own runners.
    public static let accountRunners = ForgeCapabilities(rawValue: 1 << 10)
    /// Read and write the conversation on a pull request.
    public static let pullComments  = ForgeCapabilities(rawValue: 1 << 11)
    /// Read a pull request's changes as a unified diff.
    public static let pullDiffs     = ForgeCapabilities(rawValue: 1 << 12)
    /// Send an issue to an agent on one of the user's computers.
    public static let agentSessions = ForgeCapabilities(rawValue: 1 << 13)
    /// Start a workflow or pipeline on a branch.
    public static let startRuns     = ForgeCapabilities(rawValue: 1 << 14)
    /// Merge a pull request by itself once its checks and reviews allow.
    public static let autoMerge     = ForgeCapabilities(rawValue: 1 << 15)
    /// Bring a pull request's branch up to date with its base.
    public static let updateBranch  = ForgeCapabilities(rawValue: 1 << 16)
    /// Mark a draft pull request ready for review.
    public static let markReady     = ForgeCapabilities(rawValue: 1 << 17)

    /// Read branch divergence, pull request, pipeline and protection together.
    public static let hasBranchStatus = ForgeCapabilities(rawValue: 1 << 18)
    /// Rebase a branch on the server.
    public static let canRebaseBranch = ForgeCapabilities(rawValue: 1 << 19)

    /// Test working-tree changes in CI without pushing a branch.
    public static let canTestSnapshots = ForgeCapabilities(rawValue: 1 << 20)
    /// Read several JSON endpoints in one request.
    public static let canBatchReads = ForgeCapabilities(rawValue: 1 << 21)

    /// Edit issues, manage labels and assignees, and react to issues.
    public static let issueTriage   = ForgeCapabilities(rawValue: 1 << 22)

    /// List notifications, mark them read, and watch repositories.
    public static let notifications = ForgeCapabilities(rawValue: 1 << 23)

    /// Browse repository files, refs and commit history.
    public static let codeBrowsing  = ForgeCapabilities(rawValue: 1 << 24)

    /// Follow an agent session until it finishes.
    public static let watchAgentSessions = ForgeCapabilities(rawValue: 1 << 25)
    /// Follow a CI run until it finishes.
    public static let watchRuns = ForgeCapabilities(rawValue: 1 << 26)

    public static let lineComments = ForgeCapabilities(rawValue: 1 << 27)

    /// Everything GitHub can do with ForgeKit's own transport. `GitHubForge`
    /// leaves out what the transport it was given cannot do.
    public static let github: ForgeCapabilities = [
        .issues, .pipelines, .rerunWholeRun, .retryFailed, .runners,
        .pullRequests, .pullComments, .pullDiffs,
        .startRuns, .autoMerge, .updateBranch, .markReady, .issueTriage, .notifications,
        .codeBrowsing, .watchRuns, .lineComments,
    ]
    public static let gitboy: ForgeCapabilities = [
        .issues, .pipelines, .liveLogs, .retryFailed, .runners, .pauseRunners,
        .pullRequests, .cancelJob, .playJob, .accountRunners,
        .pullComments, .pullDiffs, .agentSessions,
        .hasBranchStatus, .canRebaseBranch, .canTestSnapshots, .canBatchReads,
        .startRuns, .autoMerge, .updateBranch, .markReady, .issueTriage, .notifications,
        .codeBrowsing, .watchRuns, .watchAgentSessions,
    ]
}

/// Everything the forge layer can fail with, worded for the user rather than
/// for a log: the message a screen shows is the fix the user can apply.
public enum ForgeError: Error, Equatable, Sendable, LocalizedError {
    case invalidHost
    case notSignedIn
    case unauthorized(String)          // 401, or 403 that is not a scope problem; message from server
    case missingScope(String)          // Empty when the host does not identify a single scope.
    case notFound
    case rateLimited(until: Date?)
    case conflict(String)              // 409 with server message
    case server(status: Int, message: String)
    case invalidResponse
    /// Local validation or storage failure (for example a Keychain write).
    case validation(String)

    public var errorDescription: String? {
        switch self {
        case .invalidHost:
            return "That isn't a valid gitboy address. Use a host name like git.example.com or put an IPv6 address in brackets, like [fd00::1]."
        case .notSignedIn:
            return "You're not signed in to this host."
        case .unauthorized(let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "The server rejected this token." : trimmed
        case .missingScope(let scope):
            if scope.isEmpty { return "Your token is missing a required scope." }
            return "Your token needs the \(scope) scope."
        case .notFound:
            return "That item wasn't found. It may have been deleted, or your token can't see it."
        case .rateLimited(let until):
            guard let until, let delay = Int(exactly: until.timeIntervalSinceNow.rounded(.up)) else {
                return "The forge is limiting requests. Try again in a moment."
            }
            let seconds = max(1, delay)
            if seconds >= 120 { return "The forge is limiting requests. Try again in \(seconds / 60) minutes." }
            return "The forge is limiting requests. Try again in \(seconds) seconds."
        case .conflict(let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Someone else changed this first. Reload and try again." : trimmed
        case .server(let status, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "The forge returned an error (\(status))."
                                   : "The forge returned an error (\(status)): \(trimmed)"
        case .invalidResponse:
            return "The forge sent a response this app couldn't read."
        case .validation(let message):
            return message
        }
    }
}

/// One interface for both forges. GitHub keeps its own client and memory-store
/// sync; this is only the app-facing repo/user view of each host.
public protocol Forge: Sendable {
    var host: ForgeHost { get }
    var capabilities: ForgeCapabilities { get }
    func currentUser() async throws -> ForgeUser
    /// Repos the signed-in user can see, newest activity first. `query` filters by name.
    func repos(cursor: String?, query: String?) async throws -> ForgePage<ForgeRepo>
    /// Pull requests in one repo, newest activity first by each host's order.
    func pullRequests(in repo: ForgeRepo, state: ForgeStateFilter, cursor: String?) async throws -> ForgePage<ForgePullRequest>
    /// One pull request with its reviews, mergeability and checks.
    func pullRequest(in repo: ForgeRepo, number: Int) async throws -> ForgePullRequestDetail
    /// Merge as `method`, but only if the head is still `expectedHeadSHA`.
    func merge(_ pull: ForgePullRequest, method: ForgeMergeMethod, expectedHeadSHA: String) async throws -> ForgeMergeOutcome
    /// Submit `verdict` with `body`, pinned to the head the screen read
    /// (`expectedHeadSHA`). A head that moved since then is refused, never
    /// reviewed by accident.
    func review(_ pull: ForgePullRequest, verdict: ForgeReviewVerdict, body: String,
                expectedHeadSHA: String) async throws
    func reviewDiff(of pull: ForgePullRequest) async throws -> ForgePullDiff
    func reviewThreads(on pull: ForgePullRequest, cursor: String?) async throws -> ForgePage<ForgeReviewThread>
    /// Cancellation may occur after the review was sent. Check the pull request before retrying.
    func review(_ pull: ForgePullRequest, verdict: ForgeReviewVerdict, body: String,
                comments: [ForgeLineComment]) async throws
    /// Cancellation may occur after the reply was sent. Check the thread before retrying.
    func reply(to threadID: String, body: String) async throws
    /// Cancellation may occur after the change was sent. Check the thread state before retrying.
    func setReviewThreadResolved(_ threadID: String, resolved: Bool) async throws
    /// Issues in one repo, newest activity first by each host's order. `query`
    /// searches titles and bodies where the host supports it.
    func issues(in repo: ForgeRepo, state: ForgeStateFilter, query: String?, cursor: String?) async throws -> ForgePage<ForgeIssue>
    /// One issue with its body and the first page of comments, oldest first.
    func issue(in repo: ForgeRepo, number: Int) async throws -> ForgeIssueDetail
    /// Open a new issue.
    func createIssue(in repo: ForgeRepo, title: String, body: String) async throws -> ForgeIssue
    /// Add a comment to an issue.
    func comment(on issue: ForgeIssue, body: String) async throws -> ForgeComment
    /// Close or reopen an issue.
    func setState(of issue: ForgeIssue, to state: ForgeIssueState) async throws -> ForgeIssue
    /// CI runs in one repo, newest first by each host's order. `branch` filters
    /// to one branch where the host supports it.
    func runs(in repo: ForgeRepo, branch: String?, cursor: String?) async throws -> ForgePage<ForgeRun>
    /// One run with its jobs, in the order a screen lists them (a job is
    /// unique by its id, not its display name).
    func run(in repo: ForgeRepo, id runID: String) async throws -> ForgeRunDetail
    /// Refresh whole-run support before presenting run actions. On gitboy
    /// this explicitly checks the rerun route with an invalid pipeline number.
    @discardableResult
    func checkRerunSupport(in repo: ForgeRepo) async throws -> Bool
    /// Re-run, retry the failed jobs of, or cancel a whole run.
    func perform(_ action: ForgeRunAction, on run: ForgeRun) async throws
    /// Retry, cancel or start one job.
    func perform(_ action: ForgeJobAction, on job: ForgeJob) async throws
    /// The whole log so far (bounded to the last 512 KB; prefix "… earlier output trimmed\n" when trimmed).
    func log(of job: ForgeJob) async throws -> String
    /// Live log: yields .text chunks as they arrive and ends with .finished. A host without .liveLogs
    /// has no log to read until the job ends: it yields nothing while the job runs, then the whole
    /// log once, then .finished.
    func liveLog(of job: ForgeJob) -> AsyncThrowingStream<ForgeLogEvent, Error>
    /// The runner fleet visible to the signed-in user at `scope`.
    func runners(_ scope: ForgeRunnerScope) async throws -> [ForgeRunner]
    /// One combined fleet on gitboy. Other hosts and older servers use the supplied scopes.
    func runnerFleet(fallbackScopes: [ForgeRunnerScope]) async throws -> [ForgeRunner]
    /// Pause or resume one runner; only hosts with `.pauseRunners` accept it.
    func setPaused(_ paused: Bool, runner: ForgeRunner) async throws -> ForgeRunner
    /// Remove a runner registration from its scope.
    func remove(_ runner: ForgeRunner) async throws

    // Everything below was added after 0.1.0 and has a default that refuses,
    // so a conformer written against 0.1.0 keeps compiling. Check
    // `capabilities` before offering the control.

    /// Edit the title or body. A nil value leaves that field unchanged.
    func edit(_ issue: ForgeIssue, title: String?, body: String?) async throws -> ForgeIssue
    /// Replace an issue's labels by name. Pass an empty array to clear them.
    func setLabels(_ names: [String], on issue: ForgeIssue) async throws -> [ForgeLabel]
    /// Replace an issue's assignees by login. Pass an empty array to clear them.
    func setAssignees(_ logins: [String], on issue: ForgeIssue) async throws -> ForgeIssue
    /// List all labels defined in the repository.
    func labels(in repo: ForgeRepo) async throws -> [ForgeLabel]
    /// Add the signed-in user's reaction to an issue.
    func react(_ content: ForgeReaction, to issue: ForgeIssue) async throws
    /// Remove the signed-in user's reaction from an issue.
    func unreact(_ content: ForgeReaction, from issue: ForgeIssue) async throws

    /// The conversation on a pull request, oldest first (the first page, up
    /// to 100). Review verdicts are in `pullRequest(in:number:)`, not here.
    func comments(on pull: ForgePullRequest) async throws -> [ForgeComment]
    /// Add a conversation comment to a pull request.
    func comment(on pull: ForgePullRequest, body: String) async throws -> ForgeComment
    /// The pull request's changes as one unified diff.
    func diff(of pull: ForgePullRequest) async throws -> ForgePullDiff
    /// The signed-in user's computers that can take an agent session.
    func computers() async throws -> [ForgeComputer]
    /// The agent sessions on one issue, newest first.
    func agentSessions(on issue: ForgeIssue) async throws -> [ForgeAgentSession]
    /// The signed-in user's own agent sessions across repositories, newest first.
    func myAgentSessions() async throws -> [ForgeAgentSession]
    /// Send `issue` to an agent on `computer`, run by `harness` ("claude", "codex").
    func startAgentSession(on issue: ForgeIssue, computer: ForgeComputer,
                           harness: String) async throws -> ForgeAgentSession
    /// Cancel an agent session that has not finished.
    func cancel(_ session: ForgeAgentSession) async throws -> ForgeAgentSession

    // Added in 0.3.0.

    /// What a person can start in `repo`, read at `ref` (nil: the default branch).
    func workflows(in repo: ForgeRepo, ref: String?) async throws -> [ForgeWorkflow]
    /// Start `workflow` on `ref`, a branch or tag name. Answers the new run
    /// when the host says which one it started, nil when it only accepts the
    /// request and the run appears in the list a moment later.
    func start(_ workflow: ForgeWorkflow, ref: String, inputs: [String: String]) async throws -> ForgeRun?
    /// Merge `pull` by `method` as soon as its checks and reviews allow, but
    /// only if the head is still `expectedHeadSHA`.
    func enableAutoMerge(_ pull: ForgePullRequest, method: ForgeMergeMethod,
                         expectedHeadSHA: String) async throws
    /// Take a queued merge back.
    func disableAutoMerge(_ pull: ForgePullRequest) async throws
    /// Bring the pull request's branch up to date with its base, but only if
    /// the head is still `expectedHeadSHA`.
    func updateBranch(of pull: ForgePullRequest, expectedHeadSHA: String) async throws
    /// Mark a draft ready for review.
    func markReady(_ pull: ForgePullRequest) async throws

    /// Where a branch stands. Pass nil for the repository's default branch.
    func branchStatus(in repo: ForgeRepo, branch: String?) async throws -> ForgeBranchStatus
    /// Rebase onto another branch, or the default branch when `onto` is nil.
    /// The branch must still be at `expectedHeadSHA`.
    func rebaseBranch(in repo: ForgeRepo, branch: String, onto: String?,
                      expectedHeadSHA: String) async throws -> ForgeBranchRebaseResult
    /// Test working-tree changes. Nil means the snapshot did not produce a pipeline.
    func testSnapshot(in repo: ForgeRepo, baseSHA: String, changes: [ForgeSnapshotChange],
                      message: String?, workspace: String?) async throws -> ForgeRun?
    /// Read several API paths and return one response per path, in the same order.
    func batch(_ paths: [String]) async throws -> [ForgeBatchResponse]

    /// One inbox page with unread items first, preserving host order within each group.
    func notifications(unreadOnly: Bool, cursor: String?) async throws -> ForgePage<ForgeNotification>
    /// Mark the notification with this host's inbox ID as read.
    func markRead(_ id: String) async throws
    /// Ask the host to mark all notifications as read.
    func markAllRead() async throws
    /// Start or stop watching a repository for notifications.
    func setWatching(_ watching: Bool, repo: ForgeRepo) async throws

    /// List a directory at `ref` (nil uses the default branch). An empty path lists the root.
    func tree(in repo: ForgeRepo, ref: String?, path: String) async throws -> [ForgeTreeEntry]
    /// Read up to `maxBytes` of a file. The byte limit must be positive.
    func file(in repo: ForgeRepo, ref: String?, path: String, maxBytes: Int) async throws -> ForgeFileContent
    /// Read the repository README with the default file limit. A 404 returns nil.
    func readme(in repo: ForgeRepo, ref: String?) async throws -> ForgeFileContent?
    /// List branches, starting after `cursor` when provided.
    func branches(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeBranch>
    /// List tags, starting after `cursor` when provided.
    func tags(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeTag>
    /// List commits at `ref` (nil uses the default branch), optionally filtered by path.
    func commits(in repo: ForgeRepo, ref: String?, path: String?, cursor: String?) async throws -> ForgePage<ForgeCommit>
    /// Read a commit and its diff.
    func commit(in repo: ForgeRepo, sha: String) async throws -> ForgeCommitDetail

    /// Yields the current run detail and subsequent changes through completion.
    func watch(_ run: ForgeRun) -> AsyncThrowingStream<ForgeRunDetail, Error>
    /// Yields the current agent session and subsequent changes through completion.
    func watch(_ session: ForgeAgentSession) -> AsyncThrowingStream<ForgeAgentSession, Error>
}

extension Forge {
    public func reviewDiff(of pull: ForgePullRequest) async throws -> ForgePullDiff {
        try refuse("load a diff for line comments")
    }

    public func reviewThreads(on pull: ForgePullRequest, cursor: String?) async throws -> ForgePage<ForgeReviewThread> {
        try refuse("read review threads")
    }

    public func review(_ pull: ForgePullRequest, verdict: ForgeReviewVerdict, body: String,
                       comments: [ForgeLineComment]) async throws {
        return try refuse("submit line comments")
    }

    public func reply(to threadID: String, body: String) async throws {
        return try refuse("reply to a review thread")
    }

    public func setReviewThreadResolved(_ threadID: String, resolved: Bool) async throws {
        return try refuse("change review thread resolution")
    }

    private func refuse<T>(_ what: String) throws -> T {
        throw ForgeError.server(status: 0, message: "This host can't \(what).")
    }

    @discardableResult
    public func checkRerunSupport(in repo: ForgeRepo) async throws -> Bool {
        guard repo.host == host else { throw ForgeError.invalidHost }
        return capabilities.contains(.rerunWholeRun)
    }

    public func edit(_ issue: ForgeIssue, title: String?, body: String?) async throws -> ForgeIssue {
        try refuse("edit an issue")
    }

    public func setLabels(_ names: [String], on issue: ForgeIssue) async throws -> [ForgeLabel] {
        try refuse("replace an issue's labels")
    }

    public func setAssignees(_ logins: [String], on issue: ForgeIssue) async throws -> ForgeIssue {
        try refuse("replace an issue's assignees")
    }

    public func labels(in repo: ForgeRepo) async throws -> [ForgeLabel] {
        try refuse("list repository labels")
    }

    public func react(_ content: ForgeReaction, to issue: ForgeIssue) async throws {
        let _: Void = try refuse("add an issue reaction")
    }

    public func unreact(_ content: ForgeReaction, from issue: ForgeIssue) async throws {
        let _: Void = try refuse("remove an issue reaction")
    }

    public func tree(in repo: ForgeRepo, ref: String?, path: String) async throws -> [ForgeTreeEntry] {
        try refuse("list repository files")
    }

    public func file(in repo: ForgeRepo, ref: String?, path: String, maxBytes: Int) async throws -> ForgeFileContent {
        try refuse("read repository files")
    }

    /// Read a file with the default 1 MiB limit.
    public func file(in repo: ForgeRepo, ref: String? = nil, path: String) async throws -> ForgeFileContent {
        try await file(in: repo, ref: ref, path: path, maxBytes: ForgeFileContent.defaultMaxBytes)
    }

    public func readme(in repo: ForgeRepo, ref: String?) async throws -> ForgeFileContent? {
        try refuse("read repository READMEs")
    }

    public func branches(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeBranch> {
        try refuse("list branches")
    }

    public func tags(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeTag> {
        try refuse("list tags")
    }

    public func commits(in repo: ForgeRepo, ref: String?, path: String?, cursor: String?) async throws -> ForgePage<ForgeCommit> {
        try refuse("list commits")
    }

    public func commit(in repo: ForgeRepo, sha: String) async throws -> ForgeCommitDetail {
        try refuse("read commits")
    }

    public func comments(on pull: ForgePullRequest) async throws -> [ForgeComment] {
        try refuse("list pull request comments")
    }

    public func comment(on pull: ForgePullRequest, body: String) async throws -> ForgeComment {
        try refuse("comment on a pull request")
    }

    public func diff(of pull: ForgePullRequest) async throws -> ForgePullDiff {
        try refuse("show a pull request's changes")
    }

    public func computers() async throws -> [ForgeComputer] {
        try refuse("list computers")
    }

    public func agentSessions(on issue: ForgeIssue) async throws -> [ForgeAgentSession] {
        try refuse("list agent sessions")
    }

    public func myAgentSessions() async throws -> [ForgeAgentSession] {
        try refuse("list agent sessions")
    }

    public func startAgentSession(on issue: ForgeIssue, computer: ForgeComputer,
                                  harness: String) async throws -> ForgeAgentSession {
        try refuse("send an issue to an agent")
    }

    public func cancel(_ session: ForgeAgentSession) async throws -> ForgeAgentSession {
        try refuse("cancel an agent session")
    }

    public func watch(_ run: ForgeRun) -> AsyncThrowingStream<ForgeRunDetail, Error> {
        AsyncThrowingStream {
            $0.finish(throwing: ForgeError.server(status: 0, message: "This host can't watch runs."))
        }
    }

    public func watch(_ session: ForgeAgentSession) -> AsyncThrowingStream<ForgeAgentSession, Error> {
        AsyncThrowingStream {
            $0.finish(throwing: ForgeError.server(status: 0, message: "This host can't watch agent sessions."))
        }
    }

    public func workflows(in repo: ForgeRepo, ref: String?) async throws -> [ForgeWorkflow] {
        try refuse("list what can be started")
    }

    public func start(_ workflow: ForgeWorkflow, ref: String,
                      inputs: [String: String]) async throws -> ForgeRun? {
        try refuse("start a run")
    }

    public func enableAutoMerge(_ pull: ForgePullRequest, method: ForgeMergeMethod,
                                expectedHeadSHA: String) async throws {
        let _: Void = try refuse("merge a pull request by itself")
    }

    public func disableAutoMerge(_ pull: ForgePullRequest) async throws {
        let _: Void = try refuse("merge a pull request by itself")
    }

    public func updateBranch(of pull: ForgePullRequest, expectedHeadSHA: String) async throws {
        let _: Void = try refuse("update a pull request's branch")
    }

    public func branchStatus(in repo: ForgeRepo, branch: String?) async throws -> ForgeBranchStatus {
        try refuse("show repository branch status")
    }

    public func rebaseBranch(in repo: ForgeRepo, branch: String, onto: String?,
                             expectedHeadSHA: String) async throws -> ForgeBranchRebaseResult {
        try refuse("rebase a branch")
    }

    public func testSnapshot(in repo: ForgeRepo, baseSHA: String, changes: [ForgeSnapshotChange],
                             message: String?, workspace: String?) async throws -> ForgeRun? {
        try refuse("test a working-tree snapshot")
    }

    public func batch(_ paths: [String]) async throws -> [ForgeBatchResponse] {
        try refuse("batch API reads")
    }

    public func markReady(_ pull: ForgePullRequest) async throws {
        let _: Void = try refuse("mark a pull request ready")
    }

    public func notifications(unreadOnly: Bool, cursor: String?) async throws -> ForgePage<ForgeNotification> {
        try refuse("list notifications")
    }

    public func markRead(_ id: String) async throws {
        let _: Void = try refuse("mark a notification as read")
    }

    public func markAllRead() async throws {
        let _: Void = try refuse("mark all notifications as read")
    }

    public func setWatching(_ watching: Bool, repo: ForgeRepo) async throws {
        let _: Void = try refuse("watch repositories")
    }
}

/// Both providers send seconds. Reject values that can't be shown as a wait.
func forgeRateLimitSeconds(_ raw: String) -> TimeInterval? {
    guard let delay = TimeInterval(raw), delay >= 0,
          Int(exactly: delay.rounded(.up)) != nil else { return nil }
    return delay
}
