import Foundation
import ForgeKit

extension FixtureForge {
    /// The starting state of a fixture. List rows come from the stored details.
    public struct Data: Sendable {
        public var user: ForgeUser
        public var repos: [ForgeRepo]
        public var pullRequests: [ForgePullRequestDetail]
        /// Conversations keyed by pull request ID, oldest first.
        public var pullComments: [String: [ForgeComment]]
        /// Unified diffs keyed by pull request ID.
        public var pullDiffs: [String: ForgePullDiff]
        public var issues: [ForgeIssueDetail]
        public var runs: [ForgeRunDetail]
        /// Log text keyed by job ID (`ForgeJob.id`).
        public var logs: [String: String]
        public var runners: [ForgeRunner]
        public var computers: [ForgeComputer]
        public var agentSessions: [ForgeAgentSession]
        public var workflows: [ForgeWorkflow]

        public var repositoryLabels: [String: [ForgeLabel]] = [:]
        public var reactions: [String: Set<ForgeReaction>] = [:]
        public var notifications: [ForgeNotification] = []
        public var watchedRepositories: Set<String> = []
        public var code: [String: RepositoryCode] = [:]
        public var branchStatuses: [String: [String: ForgeBranchStatus]] = [:]
        public var rebases: [String: [String: ForgeBranchRebaseResult]] = [:]
        public var snapshotRuns: [String: ForgeRunDetail] = [:]
        public var batchResponses: [String: ForgeBatchResponse] = [:]

        /// Supply just the collections your app needs.
        public init(user: ForgeUser, repos: [ForgeRepo] = [],
                    pullRequests: [ForgePullRequestDetail] = [],
                    pullComments: [String: [ForgeComment]] = [:],
                    pullDiffs: [String: ForgePullDiff] = [:],
                    issues: [ForgeIssueDetail] = [], runs: [ForgeRunDetail] = [],
                    logs: [String: String] = [:], runners: [ForgeRunner] = [],
                    computers: [ForgeComputer] = [], agentSessions: [ForgeAgentSession] = [],
                    workflows: [ForgeWorkflow] = []) {
            self.user = user
            self.repos = repos
            self.pullRequests = pullRequests
            self.pullComments = pullComments
            self.pullDiffs = pullDiffs
            self.issues = issues
            self.runs = runs
            self.logs = logs
            self.runners = runners
            self.computers = computers
            self.agentSessions = agentSessions
            self.workflows = workflows
        }
    }
}

extension FixtureForge {
    /// Code fixtures for one repository. Versions are keyed by ref.
    public struct RepositoryCode: Sendable {
        public var branches: [ForgeBranch] = []
        public var tags: [ForgeTag] = []
        public var files: [String: [ForgeFileContent]] = [:]
        public var readmePaths: [String: String] = [:]
        public var trees: [String: [String: [ForgeTreeEntry]]] = [:]
        public var history: [String: [ForgeCommitDetail]] = [:]
        public var changedPaths: [String: Set<String>] = [:]

        public init() {}
    }
}
