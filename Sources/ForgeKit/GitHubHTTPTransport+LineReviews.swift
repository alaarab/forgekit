import CoreFoundation
import Foundation

private struct ReviewConnection<Node: Decodable>: Decodable {
    struct PageInfo: Decodable {
        let hasNextPage: Bool
        let endCursor: String?
    }
    let nodes: [Node]
    let pageInfo: PageInfo

    func next() throws -> String? {
        guard pageInfo.hasNextPage else { return nil }
        guard let cursor = pageInfo.endCursor, !cursor.isEmpty else { throw GitHubError.invalidResponse }
        return cursor
    }
}

private struct ReviewMessage: Decodable {
    struct Author: Decodable { let login: String }
    let id: String
    let author: Author?
    let body: String

    var comment: ForgeReviewComment {
        ForgeReviewComment(id: id, author: author?.login, body: body)
    }
}

private struct ReviewThreadNode: Decodable {
    let id, path: String
    let diffSide: ForgeDiffSide
    let startDiffSide: ForgeDiffSide?
    let line, originalLine, startLine, originalStartLine: Int?
    let isResolved, isOutdated: Bool
    let comments: ReviewConnection<ReviewMessage>
}

extension GitHubHTTPTransport: GitHubLineReviewTransport {
    private static let commentFields = "nodes { id author { login } body } pageInfo { hasNextPage endCursor }"

    public func reviewThreads(on pull: ForgePullRequest, cursor: String?) async throws -> ForgePage<ForgeReviewThread> {
        var variables: [String: Any] = ["owner": pull.repo.owner, "repo": pull.repo.name, "number": pull.number]
        variables["after"] = cursor
        let data = try await graphQLData("""
        query($owner:String!, $repo:String!, $number:Int!, $after:String) {
          repository(owner:$owner, name:$repo) { pullRequest(number:$number) {
            reviewThreads(first:50, after:$after) {
              pageInfo { hasNextPage endCursor }
              nodes {
                id path diffSide startDiffSide line originalLine startLine originalStartLine isResolved isOutdated
                comments(first:50) { \(Self.commentFields) }
              }
            }
          }}
        }
        """, variables: variables)
        guard let repo = data["repository"] as? [String: Any],
              let pr = repo["pullRequest"] as? [String: Any],
              let rows = pr["reviewThreads"] as? [String: Any] else { throw GitHubError.invalidResponse }
        let page = try JSONDecoder().decode(ReviewConnection<ReviewThreadNode>.self,
                                            from: JSONSerialization.data(withJSONObject: rows))
        let next = try page.next()
        if let next, next == cursor { throw GitHubError.invalidResponse }
        var threads: [ForgeReviewThread] = []
        for node in page.nodes {
            let messages = try await allComments(node)
            guard let root = messages.first else { throw GitHubError.invalidResponse }
            let left = node.diffSide == .left
            let line = node.line ?? node.originalLine
            let position = ForgeReviewPosition(headSHA: nil, oldPath: left ? node.path : nil,
                                               newPath: left ? nil : node.path, oldLine: left ? line : nil,
                                               newLine: left ? nil : line)
            threads.append(ForgeReviewThread(
                id: node.id, position: position, side: node.diffSide,
                startLine: node.startLine ?? node.originalStartLine, startSide: node.startDiffSide,
                isOutdated: node.isOutdated, isResolved: node.isResolved,
                root: root, replies: Array(messages.dropFirst())))
        }
        return ForgePage(items: threads, next: next)
    }

    private func allComments(_ thread: ReviewThreadNode) async throws -> [ForgeReviewComment] {
        var page = thread.comments
        var messages = page.nodes.map(\.comment)
        var seen = Set<String>()
        while let after = try page.next() {
            guard seen.insert(after).inserted else { throw GitHubError.invalidResponse }
            let data = try await graphQLData("""
            query($id:ID!, $after:String!) {
              node(id:$id) { ... on PullRequestReviewThread {
                comments(first:100, after:$after) { \(Self.commentFields) }
              }}
            }
            """, variables: ["id": thread.id, "after": after])
            guard let node = data["node"] as? [String: Any],
                  let rows = node["comments"] as? [String: Any] else { throw GitHubError.invalidResponse }
            page = try JSONDecoder().decode(ReviewConnection<ReviewMessage>.self,
                                            from: JSONSerialization.data(withJSONObject: rows))
            messages += page.nodes.map(\.comment)
        }
        return messages
    }

    private struct Revision: Decodable {
        struct Ref: Decodable { let sha: String }
        let head: Ref
        let base: Ref?
    }

    public func pinnedDiff(_ pull: ForgePullRequest) async throws -> ForgePullDiff {
        let repo = try Self.repoPath(owner: pull.repo.owner, repo: pull.repo.name)
        let revision = try await get(repo + "/pulls/\(pull.number)", as: Revision.self)
        let head = revision.head.sha
        guard let base = revision.base?.sha,
              [base, head].allSatisfy({ $0.count == 40 && $0.allSatisfy(\.isHexDigit) }) else {
            throw GitHubError.invalidResponse
        }
        let path = repo + "/compare/\(base)...\(head)"
        let (data, http) = try await request(path, accept: "application/vnd.github.diff")
        try Self.ensureOK(http, data: data, path: path)
        return ForgePullDiff(text: String(decoding: data, as: UTF8.self), headSHA: head)
    }

    public func submitLineReview(_ pull: ForgePullRequest, event: String, body: String,
                                 comments: [ForgeLineComment]) async throws {
        guard let first = comments.first?.position, let expectedHeadSHA = first.headSHA,
              !expectedHeadSHA.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ForgeError.validation("Review lines require a diff with a known head.")
        }
        let path = try Self.repoPath(owner: pull.repo.owner, repo: pull.repo.name) + "/pulls/\(pull.number)"
        let rows = try comments.map { comment -> [String: Any] in
            let p = comment.position
            guard p.headSHA == expectedHeadSHA, p.baseSHA == first.baseSHA, p.startSHA == first.startSHA,
                  let file = p.newPath ?? p.oldPath, !file.isEmpty, let line = p.newLine ?? p.oldLine,
                  [p.oldLine, p.newLine, comment.oldStartLine, comment.newStartLine].compactMap({ $0 }).allSatisfy({ $0 > 0 })
            else { throw ForgeError.validation("Invalid review line or mixed revisions.") }
            var row: [String: Any] = ["path": file, "side": p.newLine == nil ? "LEFT" : "RIGHT",
                                      "line": line, "body": comment.body]
            if let start = comment.newStartLine ?? comment.oldStartLine {
                guard start < line else { throw ForgeError.validation("Invalid review range.") }
                row["start_line"] = start
                row["start_side"] = comment.newStartLine == nil ? "LEFT" : "RIGHT"
            }
            return row
        }
        let payload = try JSONSerialization.data(withJSONObject: [
            "event": event, "body": body, "commit_id": expectedHeadSHA, "comments": rows
        ])
        guard try await get(path, as: Revision.self).head.sha == expectedHeadSHA else {
            throw ForgeError.conflict("The branch moved. Reload before reviewing.")
        }
        let reviews = path + "/reviews"
        let data = try await reviewWrite(reviews, body: payload, status: 201)
        struct CreatedReview: Decodable {
            let id: Int64
            let commit_id, state: String
        }
        let states = ["COMMENT": "COMMENTED", "REQUEST_CHANGES": "CHANGES_REQUESTED", "APPROVE": "APPROVED"]
        guard let review = try? JSONDecoder().decode(CreatedReview.self, from: data),
              review.id > 0, review.commit_id == expectedHeadSHA, review.state == states[event] else {
            throw ForgeSubmissionUncertain()
        }
    }

    private func reviewMutation(_ query: String, variables: [String: String]) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        let data = try await reviewWrite("graphql", body: body, status: 200)
        do { return try Self.graphQLPayload(data) }
        catch GitHubError.invalidResponse { throw ForgeSubmissionUncertain() }
    }

    public func reply(to threadID: String, body: String) async throws {
        let data = try await reviewMutation("""
        mutation($id:ID!, $body:String!) {
          addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:$id, body:$body}) { comment { id } }
        }
        """, variables: ["id": threadID, "body": body])
        guard let result = data["addPullRequestReviewThreadReply"] as? [String: Any],
              let comment = result["comment"] as? [String: Any], let id = comment["id"] as? String,
              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ForgeSubmissionUncertain()
        }
    }

    public func setReviewThreadResolved(_ threadID: String, resolved: Bool) async throws {
        let action = resolved ? "resolveReviewThread" : "unresolveReviewThread"
        let data = try await reviewMutation("""
        mutation($id:ID!) { \(action)(input:{threadId:$id}) { thread { id isResolved } } }
        """, variables: ["id": threadID])
        guard let result = data[action] as? [String: Any], let thread = result["thread"] as? [String: Any],
              !threadID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, thread["id"] as? String == threadID,
              let flag = thread["isResolved"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
              flag.boolValue == resolved else {
            throw ForgeSubmissionUncertain()
        }
    }
}
