import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension GitHubHTTPTransport: GitHubNotificationTransport {
    public func notifications(unreadOnly: Bool, cursor: String?) async throws -> ForgePage<ForgeNotification> {
        let page = max(1, Int(cursor ?? "") ?? 1)
        let path = "notifications?all=\(!unreadOnly)&participating=false&per_page=50&page=\(page)"
        let (data, http) = try await notificationRequest(path)
        let rows = try JSONDecoder().decode([GitHubNotificationDTO].self, from: data)
        return ForgePage(items: rows.map(\.notification), next: Self.nextNotificationPage(http, after: page))
    }

    public func markRead(_ id: String) async throws {
        let path = try "notifications/threads/\(Self.encodePath(id))"
        _ = try await notificationRequest(path, method: "PATCH", acceptsNotModified: true)
    }

    public func markAllRead() async throws {
        let body = try JSONEncoder().encode(["last_read_at": ISO8601Dates.string(from: Date())])
        _ = try await notificationRequest("notifications", method: "PUT", body: body, acceptsNotModified: true)
    }

    public func setWatching(_ watching: Bool, owner: String, repo: String) async throws {
        let path = try Self.repoPath(owner: owner, repo: repo) + "/subscription"
        if watching {
            let body = try JSONEncoder().encode(["subscribed": true, "ignored": false])
            _ = try await notificationRequest(path, method: "PUT", body: body)
        } else {
            _ = try await notificationRequest(path, method: "DELETE")
        }
    }

    private func notificationRequest(_ path: String, method: String = "GET",
                                     body: Data? = nil, acceptsNotModified: Bool = false) async throws -> (Data, HTTPURLResponse) {
        let (data, http) = try await request(path, method: method, body: body)
        if http.statusCode == 403 {
            let accepted = Self.oauthScopes("X-Accepted-OAuth-Scopes", in: http)
            let granted = Self.oauthScopes("X-OAuth-Scopes", in: http)
            if !granted.contains("repo"), accepted.isDisjoint(with: granted),
               let scope = ["notifications", "repo"].first(where: accepted.contains) {
                throw ForgeError.missingScope(scope)
            }
        }
        // GitHub also reports 304 when there is nothing to mark as read.
        if !acceptsNotModified || http.statusCode != 304 {
            try Self.ensureOK(http, data: data, method: method, path: path)
        }
        return (data, http)
    }

    private static func oauthScopes(_ header: String, in http: HTTPURLResponse) -> Set<String> {
        let value = http.value(forHTTPHeaderField: header) ?? ""
        return Set(value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
    }

    private static func nextNotificationPage(_ http: HTTPURLResponse, after page: Int) -> String? {
        guard let value = http.value(forHTTPHeaderField: "Link") else { return nil }
        for link in value.split(separator: ",") {
            let fields = link.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.dropFirst().contains(#"rel="next""#),
                  let target = fields.first, target.hasPrefix("<"), target.hasSuffix(">"),
                  let url = URL(string: String(target.dropFirst().dropLast()), relativeTo: http.url)?.absoluteURL,
                  GitHubRedirectPolicy.allows(url), url.path == "/notifications",
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let number = components.queryItems?.first(where: { $0.name == "page" })?.value,
                  let next = Int(number), next > page else { continue }
            return String(next)
        }
        return nil
    }
}

private struct GitHubNotificationDTO: Decodable {
    struct Repository: Decodable {
        let fullName: String

        enum CodingKeys: String, CodingKey { case fullName = "full_name" }
    }

    struct Subject: Decodable {
        let title: String
        let type: String
        let url: URL?

        var kind: ForgeNotificationKind {
            switch type {
            case "Issue": return .issue
            case "PullRequest": return .pull
            case "CheckSuite", "WorkflowRun": return .run
            case "Release": return .release
            default: return .other
            }
        }
    }

    let id: String
    let repository: Repository?
    let subject: Subject
    let reason: String
    let unread: Bool
    let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id, repository, subject, reason, unread
        case updatedAt = "updated_at"
    }

    var notification: ForgeNotification {
        let target = webTarget
        return ForgeNotification(id: id, repo: repository?.fullName, title: subject.title,
                                 kind: subject.kind, number: target.number, reason: reason,
                                 isUnread: unread, updatedAt: ISO8601Dates.parse(updatedAt), webURL: target.url)
    }

    private var webTarget: (url: URL?, number: Int?) {
        guard let apiURL = subject.url, GitHubRedirectPolicy.allows(apiURL),
              let fullName = repository?.fullName else { return (nil, nil) }
        let repo = fullName.split(separator: "/", omittingEmptySubsequences: false)
        guard repo.count == 2,
              let owner = try? GitHubHTTPTransport.encodePath(String(repo[0])),
              let name = try? GitHubHTTPTransport.encodePath(String(repo[1])) else { return (nil, nil) }

        let prefix = "/repos/\(fullName)/"
        let path = apiURL.path
        guard path.lowercased().hasPrefix(prefix.lowercased()) else { return (nil, nil) }
        let resource = path.dropFirst(prefix.count)
        guard let slash = resource.lastIndex(of: "/"),
              let id = Int(resource[resource.index(after: slash)...]), id > 0 else { return (nil, nil) }
        let webPath: String
        let number: Int?
        switch (subject.kind, resource[..<slash]) {
        case (.issue, "issues"):
            webPath = "issues"
            number = id
        case (.pull, "pulls"):
            webPath = "pull"
            number = id
        case (.run, "actions/runs"):
            webPath = "actions/runs"
            number = nil
        default:
            // Check suite and release IDs cannot identify a web run or release tag.
            return (nil, nil)
        }
        let url = URL(string: "\(owner)/\(name)/\(webPath)/\(id)", relativeTo: ForgeHost.github.webBase)?.absoluteURL
        return (url, number)
    }
}
