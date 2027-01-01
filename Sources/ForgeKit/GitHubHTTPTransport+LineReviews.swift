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
            threads.append(ForgeReviewThread(
                id: node.id, path: node.path, side: node.diffSide, line: node.line ?? node.originalLine,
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

    public func submitLineReview(_ pull: ForgePullRequest, event: String, body: String,
                                 comments: [ForgeLineComment], expectedHeadSHA: String) async throws {
        struct Pull: Decodable {
            struct Head: Decodable { let sha: String }
            let head: Head
        }
        let path = try Self.repoPath(owner: pull.repo.owner, repo: pull.repo.name) + "/pulls/\(pull.number)"
        let rows = try comments.map { comment -> [String: Any] in
            guard comment.line > 0, comment.startLine != nil || comment.startSide == nil else {
                throw ForgeError.validation("Invalid review line.")
            }
            var row: [String: Any] = ["path": comment.path, "side": comment.side.rawValue,
                                      "line": comment.line, "body": comment.body]
            if let start = comment.startLine {
                guard start > 0, start < comment.line else { throw ForgeError.validation("Invalid review range.") }
                row["start_line"] = start
                row["start_side"] = (comment.startSide ?? comment.side).rawValue
            }
            return row
        }
        let payload = try JSONSerialization.data(withJSONObject: [
            "event": event, "body": body, "commit_id": expectedHeadSHA, "comments": rows
        ])
        guard !expectedHeadSHA.isEmpty, try await get(path, as: Pull.self).head.sha == expectedHeadSHA else {
            throw ForgeError.conflict("The branch moved. Reload before reviewing.")
        }
        let reviews = path + "/reviews"
        let (data, http) = try await request(reviews, method: "POST", body: payload)
        try Self.ensureOK(http, data: data, method: "POST", path: reviews)
    }

    public func reply(to threadID: String, body: String) async throws {
        let data = try await graphQLData("""
        mutation($id:ID!, $body:String!) {
          addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:$id, body:$body}) { comment { id } }
        }
        """, variables: ["id": threadID, "body": body])
        guard let result = data["addPullRequestReviewThreadReply"] as? [String: Any],
              let comment = result["comment"] as? [String: Any], comment["id"] is String else {
            throw GitHubError.invalidResponse
        }
    }

    public func setReviewThreadResolved(_ threadID: String, resolved: Bool) async throws {
        let action = resolved ? "resolveReviewThread" : "unresolveReviewThread"
        let data = try await graphQLData("""
        mutation($id:ID!) { \(action)(input:{threadId:$id}) { thread { id isResolved } } }
        """, variables: ["id": threadID])
        guard let result = data[action] as? [String: Any], let thread = result["thread"] as? [String: Any],
              thread["id"] as? String == threadID, thread["isResolved"] as? Bool == resolved else {
            throw GitHubError.invalidResponse
        }
    }
}
