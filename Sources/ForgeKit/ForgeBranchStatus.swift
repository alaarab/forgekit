import Foundation

/// The tip of a branch, its position against the default branch, and its latest activity.
public struct ForgeBranchStatus: Codable, Hashable, Sendable {
    public let branch: String
    public let sha: String
    public let subject: String
    public let defaultBranch: String
    /// Commit counts are nil when the server cannot compare the two histories.
    public let ahead: Int?
    public let behind: Int?
    public let pullRequest: PullRequest?
    public let pipeline: Pipeline?
    public let isProtected: Bool

    public init(branch: String, sha: String, subject: String, defaultBranch: String,
                ahead: Int? = nil, behind: Int? = nil, pullRequest: PullRequest? = nil,
                pipeline: Pipeline? = nil, isProtected: Bool = false) {
        self.branch = branch
        self.sha = sha
        self.subject = subject
        self.defaultBranch = defaultBranch
        self.ahead = ahead
        self.behind = behind
        self.pullRequest = pullRequest
        self.pipeline = pipeline
        self.isProtected = isProtected
    }

    enum CodingKeys: String, CodingKey {
        case branch, sha, subject, ahead, behind, pipeline
        case defaultBranch = "default_branch"
        case pullRequest = "pull_request"
        case isProtected = "protected"
    }

    /// The newest open pull request from this branch.
    public struct PullRequest: Codable, Hashable, Sendable {
        public let number: Int
        public let title: String
        public let state: String
        public let isDraft: Bool
        public let baseBranch: String
        public let status: String
        /// The head the stored mergeability check describes.
        public let checkedHeadSHA: String
        public let reviewDecision: String
        public let mergeBlockers: [String]
        public let autoMerge: AutoMerge?

        enum CodingKeys: String, CodingKey {
            case number = "index"
            case title, state, status
            case isDraft = "draft"
            case baseBranch = "base_branch"
            case checkedHeadSHA = "checked_head_sha"
            case reviewDecision = "review_decision"
            case mergeBlockers = "merge_blockers"
            case autoMerge = "auto_merge"
        }

        /// A queued merge and its last recorded state.
        public struct AutoMerge: Codable, Hashable, Sendable {
            public let method: String
            public let headSHA: String
            public let state: String
            public let reason: String?
            public let nextAttemptAt: Date?
            public let createdAt: Date
            public let updatedAt: Date
            public let requestedBy: String

            enum CodingKeys: String, CodingKey {
                case method, state, reason
                case headSHA = "head_sha"
                case nextAttemptAt = "next_attempt_at"
                case createdAt = "created_at"
                case updatedAt = "updated_at"
                case requestedBy = "actor_username"
            }
        }
    }

    /// The newest pipeline for the tip commit.
    public struct Pipeline: Codable, Hashable, Sendable {
        public let number: Int
        public let status: String
        public let sha: String
        public let createdAt: Date
        public let jobs: JobCounts

        enum CodingKeys: String, CodingKey {
            case number = "iid"
            case status, sha, jobs
            case createdAt = "created_at"
        }

        /// Counts of each job's latest attempt.
        public struct JobCounts: Codable, Hashable, Sendable {
            public let total: Int
            public let success: Int
            public let failed: Int
            public let running: Int
            public let pending: Int
        }
    }
}

/// The result of rebasing a branch.
public struct ForgeBranchRebaseResult: Codable, Hashable, Sendable {
    public let branch: String
    public let oldSHA: String
    public let newSHA: String
    public let ontoSHA: String
    /// How many commits the server replayed.
    public let commits: Int
    public let wasUpToDate: Bool
    /// Pull request numbers whose queued merges were canceled.
    public let canceledAutoMerges: [Int]

    public init(branch: String, oldSHA: String, newSHA: String, ontoSHA: String,
                commits: Int, wasUpToDate: Bool, canceledAutoMerges: [Int] = []) {
        self.branch = branch
        self.oldSHA = oldSHA
        self.newSHA = newSHA
        self.ontoSHA = ontoSHA
        self.commits = commits
        self.wasUpToDate = wasUpToDate
        self.canceledAutoMerges = canceledAutoMerges
    }

    enum CodingKeys: String, CodingKey {
        case branch, commits
        case oldSHA = "old_sha"
        case newSHA = "new_sha"
        case ontoSHA = "onto_sha"
        case wasUpToDate = "up_to_date"
        case canceledAutoMerges = "canceled_auto_merges"
    }
}
