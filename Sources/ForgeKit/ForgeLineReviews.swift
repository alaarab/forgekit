import Foundation

public enum ForgeDiffSide: String, Codable, Sendable {
    case left = "LEFT"
    case right = "RIGHT"
}

/// No reliable acknowledgement arrived. Check the thread or reviews before resubmitting.
public struct ForgeSubmissionUncertain: LocalizedError, Sendable {
    public init() {}
    public var errorDescription: String? { "This change may have been sent. Check before sending again." }
}

/// One-based coordinates in the displayed diff. Context lines can carry both numbers.
public struct ForgeReviewPosition: Codable, Hashable, Sendable {
    public let headSHA, baseSHA, startSHA: String?
    public let oldPath, newPath: String?
    public let oldLine, newLine: Int?

    public init(diff: ForgePullDiff, oldPath: String? = nil, newPath: String? = nil,
                oldLine: Int? = nil, newLine: Int? = nil, baseSHA: String? = nil, startSHA: String? = nil) {
        self.init(headSHA: diff.headSHA, oldPath: oldPath, newPath: newPath, oldLine: oldLine,
                  newLine: newLine, baseSHA: baseSHA, startSHA: startSHA)
    }

    init(headSHA: String?, oldPath: String?, newPath: String?, oldLine: Int?, newLine: Int?,
         baseSHA: String? = nil, startSHA: String? = nil) {
        self.headSHA = headSHA
        self.baseSHA = baseSHA
        self.startSHA = startSHA
        self.oldPath = oldPath
        self.newPath = newPath
        self.oldLine = oldLine
        self.newLine = newLine
    }
}

public struct ForgeLineComment: Hashable, Sendable {
    public let position: ForgeReviewPosition
    public let oldStartLine, newStartLine: Int?
    public let body: String

    public init(position: ForgeReviewPosition, body: String, oldStartLine: Int? = nil, newStartLine: Int? = nil) {
        self.position = position
        self.body = body
        self.oldStartLine = oldStartLine
        self.newStartLine = newStartLine
    }
}

public struct ForgeReviewComment: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let author: String?
    public let body: String

    public init(id: String, author: String?, body: String) {
        self.id = id
        self.author = author
        self.body = body
    }
}

public struct ForgeReviewThread: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let position: ForgeReviewPosition
    public let side: ForgeDiffSide
    public var path: String? { position.newPath ?? position.oldPath }
    public var line: Int? { side == .left ? position.oldLine : position.newLine }
    public let startLine: Int?
    public let startSide: ForgeDiffSide?
    public let isOutdated: Bool
    public let isResolved: Bool
    public let root: ForgeReviewComment
    public let replies: [ForgeReviewComment]
    public var author: String? { root.author }
    public var body: String { root.body }

    public init(id: String, position: ForgeReviewPosition, side: ForgeDiffSide, startLine: Int?,
                startSide: ForgeDiffSide?, isOutdated: Bool, isResolved: Bool,
                root: ForgeReviewComment, replies: [ForgeReviewComment]) {
        self.id = id
        self.position = position
        self.side = side
        self.startLine = startLine
        self.startSide = startSide
        self.isOutdated = isOutdated
        self.isResolved = isResolved
        self.root = root
        self.replies = replies
    }
}

public protocol GitHubLineReviewTransport: Sendable {
    func pinnedDiff(_ pull: ForgePullRequest) async throws -> ForgePullDiff
    func reviewThreads(on pull: ForgePullRequest, cursor: String?) async throws -> ForgePage<ForgeReviewThread>
    /// Cancellation may occur after the review was sent. Check the pull request before retrying.
    func submitLineReview(_ pull: ForgePullRequest, event: String, body: String,
                          comments: [ForgeLineComment]) async throws
    /// Cancellation may occur after the reply was sent. Check the thread before retrying.
    func reply(to threadID: String, body: String) async throws
    /// Cancellation may occur after the change was sent. Check the thread state before retrying.
    func setReviewThreadResolved(_ threadID: String, resolved: Bool) async throws
}

extension GitHubForge {
    private func lineReviews() throws -> any GitHubLineReviewTransport {
        guard let transport = base as? any GitHubLineReviewTransport else {
            throw ForgeError.server(status: 0, message: "This host can't use line comments.")
        }
        return transport
    }

    public func reviewDiff(of pull: ForgePullRequest) async throws -> ForgePullDiff {
        guard pull.repo.host == host else { throw ForgeError.invalidHost }
        return try await github { try await lineReviews().pinnedDiff(pull) }
    }

    public func reviewThreads(on pull: ForgePullRequest, cursor: String?) async throws -> ForgePage<ForgeReviewThread> {
        guard pull.repo.host == host else { throw ForgeError.invalidHost }
        return try await github { try await lineReviews().reviewThreads(on: pull, cursor: cursor) }
    }

    public func review(_ pull: ForgePullRequest, verdict: ForgeReviewVerdict, body: String,
                       comments: [ForgeLineComment]) async throws {
        guard pull.repo.host == host else { throw ForgeError.invalidHost }
        try await github(reviewWrite: true) {
            try await lineReviews().submitLineReview(pull, event: Self.event(verdict), body: body,
                                                     comments: comments)
        }
    }

    public func reply(to threadID: String, body: String) async throws {
        try await github(reviewWrite: true) { try await lineReviews().reply(to: threadID, body: body) }
    }

    public func setReviewThreadResolved(_ threadID: String, resolved: Bool) async throws {
        try await github(reviewWrite: true) { try await lineReviews().setReviewThreadResolved(threadID, resolved: resolved) }
    }
}
