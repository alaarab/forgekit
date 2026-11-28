/// Loaded pages of a list, in display order with each ID shown once.
public struct ForgePagedList<Item: Identifiable & Hashable & Sendable>: Sendable {
    private var pages: [ForgePage<Item>] = []

    public private(set) var items: [Item] = []
    /// The cursor after the last loaded page.
    public var nextCursor: String? { pages.last?.next }
    public var hasMore: Bool { nextCursor != nil }

    public init() {}

    /// Adds a page, keeping the first occurrence of each ID.
    public mutating func append(_ page: ForgePage<Item>) {
        pages.append(page)
        rebuildItems()
    }

    /// Replaces the first page and keeps later pages and their pagination progress.
    public mutating func refresh(with firstPage: ForgePage<Item>) {
        if pages.isEmpty {
            append(firstPage)
        } else {
            pages[0] = firstPage
            rebuildItems()
        }
    }

    private mutating func rebuildItems() {
        var seen: Set<Item.ID> = []
        items = pages.flatMap { page in page.items.filter { seen.insert($0.id).inserted } }
    }
}
