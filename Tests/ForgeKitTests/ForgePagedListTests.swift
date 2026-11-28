import XCTest
import ForgeKit

final class ForgePagedListTests: XCTestCase {
    private struct Row: Identifiable, Hashable, Sendable {
        let id: Int
        let title: String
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
