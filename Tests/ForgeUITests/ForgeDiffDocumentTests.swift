import XCTest
@testable import ForgeUI

final class ForgeDiffDocumentTests: XCTestCase {
    func testChangeBlocksPairRemovedWithAddedAndTintOnlyTheDifference() {
        let document = ForgeDiffDocument(patch: "@@ -1,3 +1,3 @@\n import SwiftUI\n-let accent = green\n+let accent = purple\n let radius = 12")
        XCTAssertEqual(document.changeStarts, [2])
        XCTAssertEqual(document.added, 1); XCTAssertEqual(document.removed, 1)
        let removed = document.rows[2], added = document.rows[3]
        XCTAssertEqual(removed.change, 0); XCTAssertEqual(added.change, 0); XCTAssertNil(document.rows[1].change)
        XCTAssertEqual(removed.inner.map { String(removed.text[$0]) }, ["green"])
        XCTAssertEqual(added.inner.map { String(added.text[$0]) }, ["purple"])
        #if canImport(SwiftUI)
        XCTAssertEqual(ForgeDiffRow.spoken(added), "+let accent = purple")
        XCTAssertEqual(String(ForgeDiffRow.attributed(added).characters), "let accent = purple")
        #endif
    }

    func testWhollyDifferentLinesGetNoInnerRangeAndLoneAdditionsAreABlock() {
        let document = ForgeDiffDocument(patch: "@@ -1,2 +1,3 @@\n-alpha\n+zzzzzzzzzzzz\n context\n+new line")
        XCTAssertEqual(document.changeStarts, [1, 4])
        XCTAssertTrue(document.rows[1].inner.isEmpty); XCTAssertTrue(document.rows[2].inner.isEmpty)
        XCTAssertEqual(document.rows[4].change, 1)
    }

    func testSplitAlignsRemovedBesideAddedAndPadsTheShorterSide() {
        let document = ForgeDiffDocument(patch: "@@ -1,3 +1,2 @@\n-one\n-two\n+uno\n keep")
        let split = document.split
        XCTAssertEqual(split.count, 4) // hunk, one|uno, two|—, keep|keep
        XCTAssertEqual(split[1].left?.text, "-one"); XCTAssertEqual(split[1].right?.text, "+uno")
        XCTAssertEqual(split[2].left?.text, "-two"); XCTAssertNil(split[2].right)
        XCTAssertEqual(split[3].left?.text, " keep"); XCTAssertEqual(split[3].right?.text, " keep")
    }

    func testFoldBarsSitAboveTheirHunk() {
        let document = ForgeDiffDocument(patch: "@@ -2,3 +2,4 @@\n context\n+added\n context\n@@ -10,2 +11,2 @@\n-old\n+new")
        XCTAssertEqual(document.folds.map(\.count), [1, 5])
        XCTAssertEqual(document.folds.map(\.beforeRow), [0, 4])
    }

    func testBlankContextLinesKeepLineNumbersAndNoNewlineMarkerIsNotARow() {
        let document = ForgeDiffDocument(patch: "@@ -1,4 +1,4 @@\n one\n\n-three\n\\ No newline at end of file\n+tres\n\\ No newline at end of file\n")
        XCTAssertEqual(document.rows.map(\.kind), [.hunk, .context, .context, .removed, .added])
        XCTAssertEqual(document.rows.map(\.old), [nil, 1, 2, 3, nil])
        XCTAssertEqual(document.rows.map(\.new), [nil, 1, 2, nil, 3])
        #if canImport(SwiftUI)
        XCTAssertEqual(String(ForgeDiffRow.attributed(document.rows[2]).characters), " ")
        #endif
    }

    func testAParsedFileMakesTheSameRowsAsItsPatch() throws {
        let patch = "@@ -999,2 +1000,2 @@ tail\n-old word\n\\ No newline at end of file\n+new word\n context"
        let file = try XCTUnwrap(ForgeDiffParser.parse("--- a/x\n+++ b/x\n" + patch).first)
        let parsed = ForgeDiffDocument(file: file), plain = ForgeDiffDocument(patch: patch)
        XCTAssertEqual(parsed.rows.map(\.text), plain.rows.map(\.text))
        XCTAssertEqual(parsed.rows.map(\.old), plain.rows.map(\.old))
        XCTAssertEqual(parsed.rows.map(\.new), plain.rows.map(\.new))
        XCTAssertEqual(parsed.rows[1].inner.map { String(parsed.rows[1].text[$0]) }, ["old"])
        XCTAssertEqual(parsed.widestNumber, "1001")
        XCTAssertEqual(parsed.rows.map(\.side), [nil, .old, .new, .new])
    }

    func testSteppingStartsAtTheNearestEndAndStopsAtTheLastChange() {
        let document = ForgeDiffDocument(patch: "@@ -1,3 +1,3 @@\n-a\n+b\n same\n-c\n+d")
        var position = ForgeDiffPosition()
        position.step(1, in: document); XCTAssertEqual(position.change, 0); XCTAssertEqual(position.row, 1)
        position.step(1, in: document); position.step(1, in: document)
        XCTAssertEqual(position.change, 1); XCTAssertEqual(position.row, 4)
        var back = ForgeDiffPosition()
        back.step(-1, in: document); XCTAssertEqual(back.change, 1)
        var none = ForgeDiffPosition()
        none.step(1, in: ForgeDiffDocument(patch: "")); XCTAssertNil(none.row)
    }
}
