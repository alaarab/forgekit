import ForgeKit

extension FixtureForge {
    public func notifications(unreadOnly: Bool, cursor: String?) async throws -> ForgePage<ForgeNotification> {
        try await access(.notifications, "list notifications") { data in
            let unread = data.notifications.filter(\.isUnread)
            let items = unreadOnly ? unread : unread + data.notifications.filter { !$0.isUnread }
            return ForgePage(items: items, next: nil)
        }
    }

    public func markRead(_ id: String) async throws {
        try await access(.notifications, "mark a notification read") { data in
            let index = try Self.requireValue(data.notifications.firstIndex { $0.id == id })
            data.notifications[index] = Self.read(data.notifications[index])
        }
    }

    public func markAllRead() async throws {
        try await access(.notifications, "mark all notifications read") { data in
            data.notifications = data.notifications.map(Self.read)
        }
    }

    public func setWatching(_ watching: Bool, repo: ForgeRepo) async throws {
        try await access(.notifications, "change a repository watch") { data in
            _ = try Self.requireValue(data.repos.first { $0.id == repo.id })
            if watching {
                data.watchedRepositories.insert(repo.id)
            } else {
                data.watchedRepositories.remove(repo.id)
            }
        }
    }

    private static func read(_ item: ForgeNotification) -> ForgeNotification {
        .init(id: item.id, repo: item.repo, title: item.title, kind: item.kind, number: item.number,
              reason: item.reason, isUnread: false, updatedAt: item.updatedAt, webURL: item.webURL)
    }
}
