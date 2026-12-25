import XCTest
import ForgeKit

final class ForgePagedListTests: XCTestCase {
    private struct Row: Identifiable, Hashable, Sendable {
        let id: Int
        let title: String
    }

    func testRefreshRefetchesAcrossDisplacedPageBoundaries() {
        let rows = (0...5).map { Row(id: $0, title: "row \($0)") }
        var list = ForgePagedList<Row>()
        list.append(ForgePage(items: [rows[1], rows[2]], next: "old second"))
        list.append(ForgePage(items: [rows[3], rows[4]], next: nil))

        list.refresh(with: ForgePage(items: [rows[0], rows[1]], next: "new second"))
        XCTAssertEqual(list.items.map(\.id), [0, 1, 2, 3, 4])
        XCTAssertEqual(list.nextCursor, "new second")
        let updated = Row(id: 2, title: "updated")
        list.append(ForgePage(items: [updated, rows[3]], next: "new third"))
        XCTAssertEqual(list.items, [rows[0], rows[1], updated, rows[3], rows[4]])
        XCTAssertEqual(list.nextCursor, "new third")
        list.append(ForgePage(items: [rows[4], rows[5]], next: nil))
        XCTAssertEqual(list.items.map(\.id), [0, 1, 2, 3, 4, 5])
        XCTAssertFalse(list.hasMore)
    }

    func testRefreshWithoutOverlapKeepsRowsUntilTheNewCursorCatchesUp() {
        let rows = (0...6).map { Row(id: $0, title: "row \($0)") }
        var list = ForgePagedList<Row>()
        list.append(ForgePage(items: [rows[3], rows[4]], next: "old second"))
        list.append(ForgePage(items: [rows[5], rows[6]], next: "old third"))
        list.refresh(with: ForgePage(items: [rows[0], rows[1]], next: "second"))
        XCTAssertEqual(list.nextCursor, "second")
        list.append(ForgePage(items: [rows[2], rows[3]], next: "third"))
        XCTAssertEqual(list.items, rows)
        XCTAssertEqual(list.nextCursor, "third")
        list.append(ForgePage(items: [rows[5]], next: nil))
        XCTAssertEqual(list.items.map(\.id), [0, 1, 2, 3, 5])
    }

    func testAppendAndRefreshPreserveOrderAndPaginationProgress() {
        let one = Row(id: 1, title: "one")
        let two = Row(id: 2, title: "two")
        let newerTwo = Row(id: 2, title: "updated")
        let three = Row(id: 3, title: "three")
        let four = Row(id: 4, title: "four")
        var list = ForgePagedList<Row>()

        list.refresh(with: ForgePage(items: [one, two, one], next: "second"))
        XCTAssertEqual(list.items, [one, two])
        XCTAssertEqual(list.nextCursor, "second")

        list.append(ForgePage(items: [newerTwo, three], next: "third"))
        XCTAssertEqual(list.items, [one, two, three])

        list.refresh(with: ForgePage(items: [four, newerTwo], next: "new second"))
        XCTAssertEqual(list.items, [four, newerTwo, three])
        XCTAssertEqual(list.nextCursor, "third")
        XCTAssertTrue(list.hasMore)

        list.append(ForgePage(items: [three], next: nil))
        XCTAssertEqual(list.items, [four, newerTwo, three])
        XCTAssertFalse(list.hasMore)
    }
}
