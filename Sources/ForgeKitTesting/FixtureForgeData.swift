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
