import Foundation

/// The kind of subject a notification points to.
public enum ForgeNotificationKind: String, Codable, Hashable, Sendable {
    case issue, pull, run, release, other
}

/// One item in the signed-in user's inbox.
public struct ForgeNotification: Codable, Hashable, Sendable, Identifiable {
    /// The host's notification ID, suitable for passing to markRead.
    public let id: String
    /// The repository's owner/name, if the notification belongs to one.
    public let repo: String?
    public let title: String
    public let kind: ForgeNotificationKind
    /// The issue, pull request or run number when the host provides it.
    public let number: Int?
    /// The host's reason for the notification.
    public let reason: String
    public let isUnread: Bool
    public let updatedAt: Date?
    public let webURL: URL?

    public init(id: String, repo: String?, title: String, kind: ForgeNotificationKind, number: Int?,
                reason: String, isUnread: Bool, updatedAt: Date?, webURL: URL?) {
        self.id = id
        self.repo = repo
        self.title = title
        self.kind = kind
        self.number = number
        self.reason = reason
        self.isUnread = isUnread
        self.updatedAt = updatedAt
        self.webURL = webURL
    }

    static func unreadFirst(_ items: [Self]) -> [Self] {
        items.filter(\.isUnread) + items.filter { !$0.isUnread }
    }
}
