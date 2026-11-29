import Foundation
import ForgeKit

extension FixtureForge {
    public func pullRequests(in repo: ForgeRepo, state: ForgeStateFilter,
                             cursor: String?) async throws -> ForgePage<ForgePullRequest> {
        try await access(.pullRequests, "list pull requests") { data in
            let items = data.pullRequests.map(\.pull).filter {
                $0.repo.id == repo.id && Self.matches(state, isOpen: $0.state == .open)
            }.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
            return ForgePage(items: items, next: nil)
        }
    }

    public func pullRequest(in repo: ForgeRepo, number: Int) async throws -> ForgePullRequestDetail {
        try await access(.pullRequests, "show a pull request") { data in
            try Self.requireValue(data.pullRequests.first { $0.pull.repo.id == repo.id && $0.pull.number == number })
        }
    }

    /// A stale expected head throws a conflict before the pull request changes.
    public func merge(_ pull: ForgePullRequest, method: ForgeMergeMethod,
                      expectedHeadSHA: String) async throws -> ForgeMergeOutcome {
        try await access(.pullRequests, "merge a pull request") { data in
            let index = try Self.pullIndex(pull, in: data)
            let detail = data.pullRequests[index]
            try Self.checkHead(expectedHeadSHA, in: detail)
            guard detail.pull.state == .open else { return .refused(["The pull request is closed."]) }
            guard !detail.pull.isDraft else { return .refused(["The pull request is a draft."]) }
            switch detail.mergeability {
            case .blocked(let reasons): return .refused(reasons)
            case .conflicts: return .refused(["Resolve merge conflicts first."])
            case .checking: return .refused(["Mergeability is still being checked."])
            case .notOpen: return .refused(["The pull request is closed."])
            case .clean, .unknown: break
            }
            data.pullRequests[index] = Self.updatedPull(detail, state: .merged, mergeability: .notOpen, autoMerge: nil)
            return .merged(sha: Self.newSHA())
        }
    }

    public func review(_ pull: ForgePullRequest, verdict: ForgeReviewVerdict, body: String,
                       expectedHeadSHA: String) async throws {
        try await access(.pullRequests, "review a pull request") { data in
            let index = try Self.pullIndex(pull, in: data)
            let detail = data.pullRequests[index]
            try Self.checkHead(expectedHeadSHA, in: detail, message: "The branch moved. Reload before reviewing.")
            let state: ForgeReview.State
            switch verdict {
            case .approve: state = .approved
            case .requestChanges: state = .changesRequested
            case .comment: state = .commented
            }
            let review = ForgeReview(reviewer: data.user.login, state: state, body: body, submittedAt: Date())
            let reviews = detail.reviews + [review]
            var decision = detail.reviewDecision
            if state != .commented {
                var reviewers: Set<String> = []
                let latestVerdicts = reviews.reversed().filter {
                    $0.state != .commented && reviewers.insert($0.reviewer).inserted
                }
                decision = latestVerdicts.contains { $0.state == .changesRequested } ? .changesRequested : .approved
            }
            data.pullRequests[index] = Self.updatedPull(detail, reviews: reviews, reviewDecision: decision,
                                                         autoMerge: detail.autoMerge)
        }
    }

    public func comments(on pull: ForgePullRequest) async throws -> [ForgeComment] {
        try await access(.pullComments, "list pull request comments") { data in
            _ = try Self.pullIndex(pull, in: data)
            return data.pullComments[pull.id] ?? []
        }
    }

    public func comment(on pull: ForgePullRequest, body: String) async throws -> ForgeComment {
        try await access(.pullComments, "comment on a pull request") { data in
            let index = try Self.pullIndex(pull, in: data)
            let detail = data.pullRequests[index]
            let comment = Self.newComment(author: data.user.login, body: body)
            data.pullComments[pull.id, default: []].append(comment)
            let count = detail.comments.map { $0 + 1 } ?? data.pullComments[pull.id]?.count
            data.pullRequests[index] = Self.updatedPull(detail, comments: count, autoMerge: detail.autoMerge)
            return comment
        }
    }

    public func diff(of pull: ForgePullRequest) async throws -> ForgePullDiff {
        try await access(.pullDiffs, "show a pull request's changes") { data in
            let index = try Self.pullIndex(pull, in: data)
            return data.pullDiffs[pull.id] ?? .init(text: "", headSHA: data.pullRequests[index].headSHA)
        }
    }

    public func enableAutoMerge(_ pull: ForgePullRequest, method: ForgeMergeMethod,
                                expectedHeadSHA: String) async throws {
        try await access(.autoMerge, "merge a pull request by itself") { data in
            let index = try Self.pullIndex(pull, in: data)
            let detail = data.pullRequests[index]
            try Self.checkHead(expectedHeadSHA, in: detail)
            try Self.requireOpen(detail)
            let queued = ForgeAutoMerge(method: method, requestedBy: data.user.login, reason: nil)
            data.pullRequests[index] = Self.updatedPull(detail, autoMerge: queued)
        }
    }

    public func disableAutoMerge(_ pull: ForgePullRequest) async throws {
        try await access(.autoMerge, "merge a pull request by itself") { data in
            let index = try Self.pullIndex(pull, in: data)
            data.pullRequests[index] = Self.updatedPull(data.pullRequests[index], autoMerge: nil)
        }
    }

    public func updateBranch(of pull: ForgePullRequest, expectedHeadSHA: String) async throws {
        try await access(.updateBranch, "update a pull request's branch") { data in
            let index = try Self.pullIndex(pull, in: data)
            let detail = data.pullRequests[index]
            try Self.checkHead(expectedHeadSHA, in: detail)
            try Self.requireOpen(detail)
            let headSHA = Self.newSHA()
            data.pullRequests[index] = Self.updatedPull(detail, headSHA: headSHA, autoMerge: detail.autoMerge)
            if let diff = data.pullDiffs[pull.id] {
                data.pullDiffs[pull.id] = .init(text: diff.text, headSHA: headSHA)
            }
        }
    }

    public func markReady(_ pull: ForgePullRequest) async throws {
        try await access(.markReady, "mark a pull request ready for review") { data in
            let index = try Self.pullIndex(pull, in: data)
            let detail = data.pullRequests[index]
            try Self.requireOpen(detail)
            data.pullRequests[index] = Self.updatedPull(detail, isDraft: false, autoMerge: detail.autoMerge)
        }
    }

    private static func pullIndex(_ pull: ForgePullRequest, in data: Data) throws -> Int {
        try requireValue(data.pullRequests.firstIndex { $0.pull.id == pull.id })
    }

    private static func checkHead(_ expected: String, in detail: ForgePullRequestDetail,
                                  message: String = "The branch moved. Reload and try again.") throws {
        guard expected == detail.headSHA else { throw ForgeError.conflict(message) }
    }

    private static func requireOpen(_ detail: ForgePullRequestDetail) throws {
        guard detail.pull.state == .open else { throw ForgeError.conflict("The pull request is closed.") }
    }

    static func newSHA() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + "00000000"
    }

    private static func updatedPull(_ detail: ForgePullRequestDetail, state: ForgePullState? = nil,
                                    isDraft: Bool? = nil, headSHA: String? = nil, reviews: [ForgeReview]? = nil,
                                    reviewDecision: ForgeReviewDecision? = nil, mergeability: ForgeMergeability? = nil,
                                    comments: Int? = nil, autoMerge: ForgeAutoMerge?) -> ForgePullRequestDetail {
        let pull = detail.pull
        let updated = ForgePullRequest(repo: pull.repo, number: pull.number, title: pull.title, author: pull.author,
                                       state: state ?? pull.state, isDraft: isDraft ?? pull.isDraft,
                                       headBranch: pull.headBranch, baseBranch: pull.baseBranch,
                                       updatedAt: Date(), webURL: pull.webURL)
        return .init(pull: updated, body: detail.body, headSHA: headSHA ?? detail.headSHA,
                     reviews: reviews ?? detail.reviews, reviewDecision: reviewDecision ?? detail.reviewDecision,
                     mergeability: mergeability ?? detail.mergeability, checks: detail.checks,
                     commits: detail.commits, additions: detail.additions, deletions: detail.deletions,
                     changedFiles: detail.changedFiles, comments: comments ?? detail.comments, autoMerge: autoMerge)
    }
}
