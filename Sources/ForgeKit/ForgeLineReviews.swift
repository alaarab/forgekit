import Foundation

public enum ForgeDiffSide: String, Codable, Sendable {
    case left = "LEFT"
    case right = "RIGHT"
}

/// One-based diff coordinates. Omit startLine for a single line.
public struct ForgeLineComment: Hashable, Sendable {
    public let path: String
    public let side: ForgeDiffSide
    public let line: Int
    public let startLine: Int?
    public let startSide: ForgeDiffSide?
    public let body: String

    public init(path: String, side: ForgeDiffSide, line: Int, startLine: Int? = nil,
                startSide: ForgeDiffSide? = nil, body: String) {
        self.path = path
        self.side = side
        self.line = line
        self.startLine = startLine
        self.startSide = startSide
        self.body = body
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
    public let path: String
    public let side: ForgeDiffSide
    public let line: Int?
    public let startLine: Int?
    public let startSide: ForgeDiffSide?
    public let isOutdated: Bool
    public let isResolved: Bool
    public let root: ForgeReviewComment
    public let replies: [ForgeReviewComment]
    public var author: String? { root.author }
    public var body: String { root.body }

    public init(id: String, path: String, side: ForgeDiffSide, line: Int?, startLine: Int?,
                startSide: ForgeDiffSide?, isOutdated: Bool, isResolved: Bool,
                root: ForgeReviewComment, replies: [ForgeReviewComment]) {
        self.id = id
        self.path = path
        self.side = side
        self.line = line
        self.startLine = startLine
        self.startSide = startSide
        self.isOutdated = isOutdated
        self.isResolved = isResolved
        self.root = root
        self.replies = replies
    }
}

public protocol GitHubLineReviewTransport: Sendable {
    func reviewThreads(on pull: ForgePullRequest, cursor: String?) async throws -> ForgePage<ForgeReviewThread>
    func submitLineReview(_ pull: ForgePullRequest, event: String, body: String,
                          comments: [ForgeLineComment], expectedHeadSHA: String) async throws
    func reply(to threadID: String, body: String) async throws
    func setReviewThreadResolved(_ threadID: String, resolved: Bool) async throws
}

extension GitHubForge {
    private func lineReviews() throws -> any GitHubLineReviewTransport {
        guard let transport = base as? any GitHubLineReviewTransport else {
            throw ForgeError.server(status: 0, message: "This host can't use line comments.")
        }
        return transport
    }

    public func reviewThreads(on pull: ForgePullRequest, cursor: String?) async throws -> ForgePage<ForgeReviewThread> {
        guard pull.repo.host == host else { throw ForgeError.invalidHost }
        return try await github { try await lineReviews().reviewThreads(on: pull, cursor: cursor) }
    }

    public func review(_ pull: ForgePullRequest, verdict: ForgeReviewVerdict, body: String,
                       comments: [ForgeLineComment], expectedHeadSHA: String) async throws {
        guard pull.repo.host == host else { throw ForgeError.invalidHost }
        try await github {
            try await lineReviews().submitLineReview(pull, event: Self.event(verdict), body: body,
                                                     comments: comments, expectedHeadSHA: expectedHeadSHA)
        }
    }

    public func reply(to threadID: String, body: String) async throws {
        try await github { try await lineReviews().reply(to: threadID, body: body) }
    }

    public func setReviewThreadResolved(_ threadID: String, resolved: Bool) async throws {
        try await github { try await lineReviews().setReviewThreadResolved(threadID, resolved: resolved) }
    }
}
