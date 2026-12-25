/// Loaded pages of a list, in display order with each ID shown once.
public struct ForgePagedList<Item: Identifiable & Hashable & Sendable>: Sendable {
    private var pages: [ForgePage<Item>] = []
    // Previously loaded rows still on screen while the caller follows a
    // refreshed cursor. They never determine the next request.
    private var retained: [Item] = []

    public private(set) var items: [Item] = []
    /// The cursor after the last loaded page.
    public var nextCursor: String? { pages.last?.next }
    public var hasMore: Bool { nextCursor != nil }

    public init() {}

    /// Adds a page, keeping the first occurrence of each ID.
    public mutating func append(_ page: ForgePage<Item>) {
        if page.next == nil {
            retained.removeAll()
        } else if !retained.isEmpty {
            let ids = Set(page.items.map(\.id))
            if let overlap = retained.lastIndex(where: { ids.contains($0.id) }) {
                retained.removeFirst(overlap + 1)
            }
        }
        pages.append(page)
        rebuildItems()
    }

    /// Keeps pagination progress when the last distinct row of the first
    /// page is unchanged. Otherwise continue from the fresh cursor so rows
    /// pushed across the boundary can be loaded again.
    public mutating func refresh(with firstPage: ForgePage<Item>) {
        if pages.count > 1, firstPage.next != nil, let boundary = lastID(in: firstPage),
           lastID(in: pages[0]) == boundary {
            pages[0] = firstPage
            rebuildItems()
            return
        }
        if pages.count > 1 || !retained.isEmpty { retained = items }
        pages.removeAll()
        append(firstPage)
    }

    private func lastID(in page: ForgePage<Item>) -> Item.ID? {
        var seen: Set<Item.ID> = []
        return page.items.filter { seen.insert($0.id).inserted }.last?.id
    }

    private mutating func rebuildItems() {
        var seen: Set<Item.ID> = []
        items = pages.flatMap { page in page.items.filter { seen.insert($0.id).inserted } }
        items += retained.filter { seen.insert($0.id).inserted }
    }
}
