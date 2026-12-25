import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Requests

/// The issue half of ForgeKit's built-in GitHub transport.
extension GitHubHTTPTransport {
    public func listIssues(owner: String, repo: String, state: ForgeStateFilter,
                    page: Int, perPage: Int) async throws -> [GitHubIssueDTO] {
        let path = try Self.repoPath(owner: owner, repo: repo)
            + "/issues?state=\(state.rawValue)&per_page=\(perPage)&page=\(max(1, page))"
        return try await get(path, as: [GitHubIssueDTO].self)
    }

    /// GitHub has no text filter on a repo's issue list, so a search query goes
    /// to `search/issues` scoped to this repo and to issues only.
    public func searchIssues(owner: String, repo: String, state: ForgeStateFilter,
                      query: String, page: Int, perPage: Int) async throws -> [GitHubIssueDTO] {
        let text = Self.issueSearchText(owner: owner, repo: repo, state: state, query: query)
        let path = "search/issues?q=\(Self.queryValue(text))"
            + "&per_page=\(perPage)&page=\(max(1, page))"
        return try await get(path, as: GitHubIssueSearchPage.self).items
    }

    public func issue(owner: String, repo: String, number: Int) async throws -> GitHubIssueDTO {
        let path = try Self.repoPath(owner: owner, repo: repo) + "/issues/\(number)"
        return try await get(path, as: GitHubIssueDTO.self)
    }

    /// Oldest first, as GitHub returns them: the order a thread is read in.
    public func issueComments(owner: String, repo: String, number: Int) async throws -> [GitHubIssueCommentDTO] {
        let path = try Self.repoPath(owner: owner, repo: repo) + "/issues/\(number)/comments?per_page=100"
        return try await get(path, as: [GitHubIssueCommentDTO].self)
    }

    public func createIssue(owner: String, repo: String, title: String,
                     body: String) async throws -> GitHubIssueDTO {
        let payload = try JSONSerialization.data(withJSONObject: ["title": title, "body": body])
        let path = try Self.repoPath(owner: owner, repo: repo) + "/issues"
        let (data, http) = try await request(path, method: "POST", body: payload)
        try Self.ensureOK(http, data: data, method: "POST", path: path)
        return try JSONDecoder().decode(GitHubIssueDTO.self, from: data)
    }

    public func createIssueComment(owner: String, repo: String, number: Int,
                            body: String) async throws -> GitHubIssueCommentDTO {
        let payload = try JSONSerialization.data(withJSONObject: ["body": body])
        let path = try Self.repoPath(owner: owner, repo: repo) + "/issues/\(number)/comments"
        let (data, http) = try await request(path, method: "POST", body: payload)
        try Self.ensureOK(http, data: data, method: "POST", path: path)
        return try JSONDecoder().decode(GitHubIssueCommentDTO.self, from: data)
    }

    public func setIssueState(owner: String, repo: String, number: Int,
                       state: ForgeIssueState) async throws -> GitHubIssueDTO {
        let payload = try JSONSerialization.data(withJSONObject: ["state": state.rawValue])
        let path = try Self.repoPath(owner: owner, repo: repo) + "/issues/\(number)"
        let (data, http) = try await request(path, method: "PATCH", body: payload)
        try Self.ensureOK(http, data: data, method: "PATCH", path: path)
        return try JSONDecoder().decode(GitHubIssueDTO.self, from: data)
    }

    /// `repo:<owner>/<name> is:issue [is:<state>] <query>` — GitHub's own
    /// qualifier words, so the search reads like the UI that documents it.
    static func issueSearchText(owner: String, repo: String, state: ForgeStateFilter,
                                query: String) -> String {
        var parts = ["repo:\(owner)/\(repo)", "is:issue"]
        if state != .all { parts.append("is:\(state.rawValue)") }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty { parts.append(needle) }
        return parts.joined(separator: " ")
    }

    static func queryValue(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=?#%")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

extension GitHubHTTPTransport: GitHubIssueTriageTransport {
    public func editIssue(owner: String, repo: String, number: Int, title: String?,
                          body: String?) async throws -> GitHubIssueDTO {
        var fields: [String: String] = [:]
        fields["title"] = title
        fields["body"] = body
        let path = try Self.repoPath(owner: owner, repo: repo) + "/issues/\(number)"
        let data = try await sendIssueTriage(path, method: "PATCH", fields: fields)
        return try JSONDecoder().decode(GitHubIssueDTO.self, from: data)
    }

    public func setIssueLabels(owner: String, repo: String, number: Int,
                               names: [String]) async throws -> [ForgeLabel] {
        let path = try Self.repoPath(owner: owner, repo: repo) + "/issues/\(number)/labels"
        let data = try await sendIssueTriage(path, method: "PUT", fields: ["labels": names])
        return try JSONDecoder().decode([GitHubIssueLabelDTO].self, from: data).compactMap(\.forgeLabel)
    }

    public func setIssueAssignees(owner: String, repo: String, number: Int,
                                  logins: [String]) async throws -> GitHubIssueDTO {
        let path = try Self.repoPath(owner: owner, repo: repo) + "/issues/\(number)"
        let data = try await sendIssueTriage(path, method: "PATCH", fields: ["assignees": logins])
        return try JSONDecoder().decode(GitHubIssueDTO.self, from: data)
    }

    public func listLabels(owner: String, repo: String) async throws -> [ForgeLabel] {
        let expected = generation
        var next: String? = try Self.repoPath(owner: owner, repo: repo) + "/labels?per_page=100"
        var visited: Set<String> = []
        var labels: [ForgeLabel] = []
        while let path = next {
            try checkGeneration(expected)
            guard visited.insert(path).inserted else { throw GitHubError.invalidResponse }
            let (data, http) = try await request(path)
            try Self.ensureOK(http, data: data, path: path)
            labels.append(contentsOf: try JSONDecoder().decode([GitHubIssueLabelDTO].self, from: data)
                .compactMap(\.forgeLabel))
            next = Self.issueNextPage(http)
        }
        return labels
    }

    public func addIssueReaction(owner: String, repo: String, number: Int,
                                 content: ForgeReaction) async throws {
        let path = try Self.repoPath(owner: owner, repo: repo) + "/issues/\(number)/reactions"
        _ = try await sendIssueTriage(path, method: "POST", fields: ["content": content.rawValue])
    }

    public func removeIssueReaction(owner: String, repo: String, number: Int,
                                    content: ForgeReaction) async throws {
        let expected = generation
        let viewer = try await currentUser()
        let base = try Self.repoPath(owner: owner, repo: repo) + "/issues/\(number)/reactions"
        var next: String? = base + "?per_page=100&content=\(Self.queryValue(content.rawValue))"
        var visited: Set<String> = []
        while let path = next {
            try checkGeneration(expected)
            guard visited.insert(path).inserted else { throw GitHubError.invalidResponse }
            let (data, http) = try await request(path)
            try Self.ensureOK(http, data: data, path: path)
            let reactions = try JSONDecoder().decode([GitHubIssueReactionDTO].self, from: data)
            if let reaction = reactions.first(where: { $0.content == content.rawValue && $0.user?.login == viewer.login }) {
                try checkGeneration(expected)
                let target = base + "/\(reaction.id)"
                let (data, response) = try await request(target, method: "DELETE")
                try Self.ensureOK(response, data: data, method: "DELETE", path: target)
                return
            }
            next = Self.issueNextPage(http)
        }
    }

    private func sendIssueTriage(_ path: String, method: String, fields: [String: Any]) async throws -> Data {
        let payload = try JSONSerialization.data(withJSONObject: fields)
        let (data, http) = try await request(path, method: method, body: payload)
        try Self.ensureOK(http, data: data, method: method, path: path)
        return data
    }

    private static func issueNextPage(_ response: HTTPURLResponse) -> String? {
        for link in response.value(forHTTPHeaderField: "Link")?.split(separator: ",") ?? [] {
            guard let start = link.firstIndex(of: "<"), let end = link.firstIndex(of: ">"), start < end,
                  link[link.index(after: end)...].split(separator: ";").contains(where: {
                      $0.trimmingCharacters(in: .whitespaces) == #"rel="next""#
                  }) else { continue }
            return String(link[link.index(after: start)..<end])
        }
        return nil
    }
}

private struct GitHubIssueReactionDTO: Decodable {
    let id: Int
    let user: GitHubPullActor?
    let content: String
}
