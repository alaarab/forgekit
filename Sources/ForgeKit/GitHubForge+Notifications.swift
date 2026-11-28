import Foundation

extension GitHubForge {
    /// Fetch an inbox page with unread threads first.
    public func notifications(unreadOnly: Bool, cursor: String?) async throws -> ForgePage<ForgeNotification> {
        let transport = try notificationTransport()
        let page = try await github { try await transport.notifications(unreadOnly: unreadOnly, cursor: cursor) }
        return ForgePage(items: ForgeNotification.unreadFirst(page.items), next: page.next)
    }

    /// Mark a GitHub thread as read.
    public func markRead(_ id: String) async throws {
        let transport = try notificationTransport()
        try await github { try await transport.markRead(id) }
    }

    /// Ask GitHub to mark the inbox as read. GitHub may finish in the background.
    public func markAllRead() async throws {
        let transport = try notificationTransport()
        try await github { try await transport.markAllRead() }
    }

    /// Start or stop watching a GitHub repository for notifications.
    public func setWatching(_ watching: Bool, repo: ForgeRepo) async throws {
        let transport = try notificationTransport()
        guard repo.host == host else {
            throw ForgeError.validation("This repository belongs to a different forge.")
        }
        try await github { try await transport.setWatching(watching, owner: repo.owner, repo: repo.name) }
    }

    private func notificationTransport() throws -> any GitHubNotificationTransport {
        guard let transport = base as? any GitHubNotificationTransport else {
            throw ForgeError.server(status: 0, message: "This GitHub client can't manage notifications.")
        }
        return transport
    }
}
