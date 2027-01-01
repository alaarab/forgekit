import Foundation

extension GitboyClient {
    /// Fetch a page of the user's gitboy inbox.
    public func notifications(unreadOnly: Bool, cursor: String?) async throws -> ForgePage<ForgeNotification> {
        var query = [URLQueryItem(name: "unread", value: String(unreadOnly))]
        if let cursor, !cursor.isEmpty {
            query.append(URLQueryItem(name: "cursor", value: cursor))
        }
        let (data, _) = try await transport.send("notifications", query: query, bearer: authorization())
        guard let page = try? JSONDecoder().decode(GitboyPage<GitboyNotificationDTO>.self, from: data) else {
            throw ForgeError.invalidResponse
        }
        let items = ForgeNotification.unreadFirst(page.items.map { $0.notification(host: host) })
        return ForgePage(items: items, next: page.nextCursor?.isEmpty == false ? page.nextCursor : nil)
    }

    /// Mark a gitboy inbox item as read. Requires write:user.
    public func markRead(_ id: String) async throws {
        guard UUID(uuidString: id) != nil else {
            throw ForgeError.validation("A gitboy notification ID must be a UUID.")
        }
        let body = try JSONEncoder().encode(["read": true])
        _ = try await transport.send("notifications/\(id)", method: "PATCH",
                                     body: body, bearer: authorization())
    }

    /// Mark every gitboy inbox item as read. Requires write:user.
    public func markAllRead() async throws {
        _ = try await transport.send("notifications/read", method: "POST", bearer: authorization())
    }

    /// Start or stop watching a gitboy repository. Requires write:user and read:repo.
    public func setWatching(_ watching: Bool, repo: ForgeRepo) async throws {
        guard repo.host == host else {
            throw ForgeError.validation("This repository belongs to a different forge.")
        }
        let body = try JSONEncoder().encode(["watching": watching])
        _ = try await transport.send(Self.repoPath(repo) + "/notifications", method: "PUT",
                                     body: body, bearer: authorization())
    }
}

private struct GitboyNotificationDTO: Decodable {
    let id: String
    let event: String
    let action: String
    let title: String
    let url: String
    let repository: String?
    let readAt: String?
    let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, event, action, title, url, repository
        case readAt = "read_at"
        case createdAt = "created_at"
    }

    func notification(host: ForgeHost) -> ForgeNotification {
        let kind: ForgeNotificationKind
        switch event {
        case "issues", "issue_comment": kind = .issue
        case "pull_request", "pull_request_review", "pull_request_review_comment": kind = .pull
        case "pipeline": kind = .run
        default: kind = .other
        }
        let webURL = url.hasPrefix("/") ? URL(string: url, relativeTo: host.webBase)?.absoluteURL : nil
        let target = webURL.flatMap { GitboyRedirectPolicy.allows($0, host: host) ? $0 : nil }
        // Comments on a pull request can arrive as issue_comment events.
        let subjectKind: ForgeNotificationKind
        if kind == .issue && target?.pathComponents.dropLast().last == "pulls" {
            subjectKind = .pull
        } else {
            subjectKind = kind
        }
        let number = subjectKind == .other ? nil : target.flatMap { Int($0.lastPathComponent) }
        return ForgeNotification(id: id, repo: repository, title: title, kind: subjectKind, number: number,
                                 reason: action, isUnread: readAt == nil,
                                 updatedAt: ISO8601Dates.parse(createdAt), webURL: target)
    }
}
