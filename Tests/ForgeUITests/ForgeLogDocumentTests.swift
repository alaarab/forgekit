import XCTest
import Foundation
@testable import ForgeUI

/// The log parser is the part of the log screen that can be pinned without a simulator:
/// escape handling, sections, error lines and the cost of a very long tail.
final class ForgeLogDocumentTests: XCTestCase {
    private func document(_ text: String, finish: Bool = true) -> ForgeLogDocument {
        let document = ForgeLogDocument()
        document.append(text)
        if finish { document.finish() }
        return document
    }

    func testSGRStylesAndResets() throws {
        let log = document("\u{1b}[1;31mError\u{1b}[0m plain \u{1b}[32mok\u{1b}[0m\n")
        let line = try XCTUnwrap(log.lines.first)
        XCTAssertEqual(line.text, "Error plain ok")
        XCTAssertEqual(line.runs.count, 3)
        XCTAssertEqual(line.runs[0].text, "Error")
        XCTAssertEqual(line.runs[0].color, .red)
        XCTAssertTrue(line.runs[0].style.contains(.bold))
        XCTAssertEqual(line.runs[1].text, " plain ")
        XCTAssertEqual(line.runs[1].color, .defaultText)
        XCTAssertTrue(line.runs[1].style.isEmpty)
        XCTAssertEqual(line.runs[2].text, "ok")
        XCTAssertEqual(line.runs[2].color, .green)
    }

    func testStyleStateCarriesAcrossLines() throws {
        let log = document("\u{1b}[2mdim start\nstill dim\u{1b}[0m\nplain\n")
        XCTAssertTrue(try XCTUnwrap(log.lines.first).runs[0].style.contains(.dim))
        XCTAssertTrue(try XCTUnwrap(log.lines.dropFirst().first).runs[0].style.contains(.dim))
        XCTAssertTrue(try XCTUnwrap(log.lines.last).runs.isEmpty)
    }

    func test256AndTrueColourMapToTheNearestRole() throws {
        let log = document("\u{1b}[38;5;196mbright\u{1b}[0m \u{1b}[38;2;0;200;0mgreen\u{1b}[0m\n")
        let runs = try XCTUnwrap(log.lines.first).runs
        XCTAssertEqual(runs.map(\.text), ["bright", " ", "green"])
        XCTAssertEqual(runs[0].color, .brightRed)
        XCTAssertEqual(runs[2].color, .green)
    }

    func testOtherEscapesAndControlsAreDropped() throws {
        let input = "\u{1b}]0;window title\u{07}\u{1b}[2K\u{1b}[1A\u{1b}[?25lHello\u{07} world\u{1b}[0m\n"
        let line = try XCTUnwrap(document(input).lines.first)
        XCTAssertEqual(line.text, "Hello world")
        XCTAssertTrue(line.runs.isEmpty)
    }

    func testCarriageReturnsKeepTheLastState() {
        let log = document("download 10%\rdownload 55%\rdownload 100%\nprogress 3/9\rdone\n")
        XCTAssertEqual(log.lines.map(\.text), ["download 100%", "done"])
    }

    func testCRLFTerminatorsAreLineEndings() {
        let log = document("first\r\nsecond\r\n")
        XCTAssertEqual(log.lines.map(\.text), ["first", "second"])
    }

    /// A line that is nothing but terminators is an empty line, not a lost one.
    func testCROnlyTerminatorsLeaveAnEmptyLine() {
        let log = document("\r\n\r\n")
        XCTAssertEqual(log.lines.map(\.text), ["", ""])
        XCTAssertEqual(log.lines.map(\.isBlank), [true, true])
    }

    /// Tabs, the C1 controls and a stray byte-order mark all flatten the same way the
    /// scalar parser flattened them, and a carriage return keeps the style the line
    /// carried into it.
    func testTabsC1ControlsAndByteOrderMarks() throws {
        let log = document("col1\tcol2\n" + "a\u{85}b\n" + "a\u{feff}b\n"
                           + "\u{1b}[31mred\rgreen\n" + "x\r\u{1b}[0mplain\n")
        XCTAssertEqual(log.lines[0].text, "col1    col2")
        XCTAssertTrue(log.lines[0].runs.isEmpty)
        XCTAssertEqual(log.lines[1].text, "ab")
        XCTAssertEqual(log.lines[2].text, "ab")
        XCTAssertEqual(log.lines[3].text, "green")
        XCTAssertEqual(try XCTUnwrap(log.lines[3].runs.first).color, .red)
        XCTAssertEqual(log.lines[4].text, "plain")
        XCTAssertTrue(log.lines[4].runs.isEmpty)
    }

    func testTrailingProgressLineIsVisibleBeforeItsNewline() throws {
        let log = ForgeLogDocument()
        log.append("Uploading artifacts 10%\rUploading artifacts 60%")
        XCTAssertEqual(log.lines.count, 0)
        XCTAssertEqual(try XCTUnwrap(log.trailing).text, "Uploading artifacts 60%")
        log.append("\n")
        XCTAssertNil(log.trailing)
        XCTAssertEqual(log.lines.map(\.text), ["Uploading artifacts 60%"])
    }

    func testTimestampsAndSectionDurations() throws {
        let log = document("""
        [21:04:02] runner squids-mac-mini (shell, macos) picked up job lint
        [21:04:03] $ git fetch --depth 50 origin +refs/heads/feat/ios-console-ui
        [21:04:05] From demo.gitboy.dev:alaarab/gitboy
        [21:04:06] $ pnpm --filter @gitboy/lint test
        [21:04:12]  ✗ src/lint/console.test.ts (3 tests | 1 failed) 51ms
        [21:04:13] ERROR: Job failed: exit code 1
        """)
        XCTAssertEqual(log.runner, "squids-mac-mini")
        XCTAssertEqual(try XCTUnwrap(log.lines.first).timestamp, "21:04:02")
        XCTAssertEqual(try XCTUnwrap(log.lines.first).text.hasPrefix("runner"), true)
        XCTAssertEqual(try XCTUnwrap(log.lines.dropFirst().first).text, "$ git fetch --depth 50 origin +refs/heads/feat/ios-console-ui")
        XCTAssertEqual(log.sections.count, 2)
        XCTAssertEqual(log.sections[0].title, "$ git fetch --depth 50 origin +refs/heads/feat/ios-console-ui")
        XCTAssertEqual(log.sections[0].duration ?? 0, 3, accuracy: 0.001)
        XCTAssertEqual(log.sections[1].duration ?? 0, 7, accuracy: 0.001)
        XCTAssertTrue(log.sections[1].failed)
        XCTAssertEqual(log.sections[1].errorCount, 2)
        XCTAssertEqual(log.errorLineIDs, [4, 5])
    }

    /// Every timestamp shape the runner prints, through the byte fast path and through
    /// the general parser, strips exactly the clock and nothing else.
    func testTimestampShapesStripExactlyTheClock() {
        let log = document("""
        [21:04:03] bracketed
        [21:04:03]tight
        [21:04:03]
        21:04:03 bare
        21:04:03.500 fraction
        [21:04:03,250] comma
        [2026-11-12T21:04:03Z] iso
        [ 21:04:03 ] spaced
        [21:60:00] not a clock
        [INFO] still text
        ✗ not a timestamp
        """)
        XCTAssertEqual(log.lines.map(\.timestamp),
                       ["21:04:03", "21:04:03", "21:04:03", "21:04:03", "21:04:03.500",
                        "21:04:03,250", "21:04:03", "21:04:03", nil, nil, nil])
        XCTAssertEqual(log.lines.map(\.text),
                       ["bracketed", "tight", "", "bare", "fraction", "comma", "iso",
                        "spaced", "[21:60:00] not a clock", "[INFO] still text",
                        "✗ not a timestamp"])
        XCTAssertEqual(log.lines[0].timestampSeconds ?? 0, 75843, accuracy: 0.001)
        XCTAssertEqual(log.lines[4].timestampSeconds ?? 0, 75843.5, accuracy: 0.001)
        XCTAssertEqual(log.lines[5].timestampSeconds ?? 0, 75843.25, accuracy: 0.001)
        XCTAssertNotNil(log.lines[6].timestampSeconds)
    }

    func testSectionMarkersAndKinds() {
        let log = document("""
        Workspace ready in 412ms
        $ git fetch
        $ pnpm test
        Failed
        Running after_script
        $ rm -rf /builds/alaarab/gitboy
        """)
        XCTAssertEqual(log.sections.map(\.title),
                       ["Workspace ready", "$ git fetch", "$ pnpm test", "after_script", "$ rm -rf /builds/alaarab/gitboy"])
        XCTAssertEqual(log.sections.map(\.kind), [.workspace, .command, .command, .script, .command])
    }

    func testSectionStartHeaderDropsItsOptions() {
        let log = document("section_start:1731000000:build_script[collapsed=true]\n")
        XCTAssertEqual(log.sections.first?.title, "build_script")
    }

    func testErrorDetectionStaysOffGreenSummaries() {
        let log = document("""
        Tests 118 passed (118)
        Test Files 0 failed | 4 passed (4)
        1 failed | 118 passed
        panic: runtime error
        Traceback (most recent call last):
        command (fail)
        ERROR: Job failed: exit code 1
        """)
        XCTAssertEqual(log.errorLineIDs, [2, 3, 4, 5, 6])
    }

    /// A command is never its own error: the letters of "error" and "fail" hide in flags,
    /// paths and passing counts, and a cleanup line must not turn its section red.
    func testCommandsPathsFlagsAndPassingCountsAreNotErrors() {
        let log = document("""
        $ rm -rf /builds/alaarab/gitboy
        pnpm lint --no-error-on-unmatched-pattern src/errors.ts
        src/errors.ts
        Tests 118 passed, 0 errors
        Test Files 0 failed | 4 passed (4)
        exit code 0
        Finished with exit code 0
        Cleaning up project directory and file based variables
        """)
        XCTAssertEqual(log.errorLineIDs, [])
        XCTAssertEqual(log.errorCount, 0)
    }

    func testErrorMarkersAtALineStartOrAfterAPosition() {
        let log = document("""
        error: cannot find module 'left-pad'
        ERROR: Job failed: exit code 1
        Error: connect ECONNREFUSED
        src/lint/console.test.ts:12:5: error: 'x' is not assignable
        src/foo.ts(12,3): error TS2345: Argument of type
        FAILED tests/test_auth.py::test_login
        fail: one assertion failed
        ✗ src/ui/keyboard.test.ts (5 tests | 1 failed)
        Traceback (most recent call last):
        panic: runtime error: index out of range
        fatal: not a git repository
        script exited with exit code 2
        command (fail)
        """)
        XCTAssertEqual(log.errorLineIDs, Array(0..<13))
    }

    /// Counts and case still read at the word boundary: a tab-indented marker counts,
    /// "0 FAILED" is green, and a mixed-case verdict is a failure like any other.
    func testFailureCountsCaseAndIndentStillReadAtTheWordBoundary() {
        let log = document("""
        3 failed | 1 passed
        0 FAILED
        Failure: one test
        NOT OK build
        \tERROR: boom
        —failed
        """)
        XCTAssertEqual(log.errorLineIDs, [0, 2, 3, 4])
    }

    /// The detectors see the line without the Unicode whitespace around it, even though
    /// the fast path hands most lines back untouched.
    func testUnicodeWhitespaceEdgesAreTrimmedBeforeDetection() throws {
        let log = document("\u{3000}error: cannot find module\u{3000}\n")
        XCTAssertEqual(log.errorLineIDs, [0])
        let line = try XCTUnwrap(log.lines.first)
        XCTAssertEqual(line.text, "\u{3000}error: cannot find module\u{3000}")
        XCTAssertFalse(line.isBlank)
    }

    func testChunksSplitAnywhere() {
        let log = ForgeLogDocument()
        log.append("hel")
        log.append("lo\nwor")
        log.append("ld\n")
        XCTAssertEqual(log.lines.map(\.text), ["hello", "world"])
        log.append("partial")
        XCTAssertEqual(log.trailing?.text, "partial")
        log.finish()
        XCTAssertEqual(log.lines.map(\.text), ["hello", "world", "partial"])
    }

    func testStyleSurvivesAChunkBoundary() throws {
        let log = ForgeLogDocument()
        log.append("\u{1b}[31mred")
        log.append(" still red\n")
        let line = try XCTUnwrap(log.lines.first)
        XCTAssertEqual(line.text, "red still red")
        XCTAssertEqual(line.runs.first?.color, .red)
    }

    func testSearchAndCopyText() {
        let log = document("alpha\nbeta\nALPHA beta\n")
        XCTAssertEqual(log.matching("alpha"), [0, 2])
        XCTAssertEqual(log.plainText, "alpha\nbeta\nALPHA beta\n")
    }

    func testPlainTextKeepsBlankLines() {
        let log = document("\nfoo\n\nbar\n")
        XCTAssertEqual(log.plainText, "\nfoo\n\nbar\n")
    }

    func testCopySectionKeepsTheMarkerLine() {
        let log = document("$ pnpm test\n ✓ one\n ✗ two\n")
        let section = log.sections[0]
        XCTAssertEqual(log.text(in: section), "$ pnpm test\n ✓ one\n ✗ two")
    }

    func testBoundedDocumentDropsWholeLeadingSections() {
        let log = ForgeLogDocument(lineLimit: 10, byteLimit: 1_000_000)
        log.append((0..<100).map { "line \($0)" }.joined(separator: "\n"))
        log.finish()
        XCTAssertTrue(log.truncated)
        XCTAssertLessThanOrEqual(log.lines.count, 10)
        XCTAssertEqual(log.lines.last?.text, "line 99")
    }

    /// The long-line flag still counts characters: a line of wide glyphs is not "long"
    /// until it is long on screen.
    func testLongLineFlagCountsCharactersNotBytes() {
        let wide = String(repeating: "é", count: 4_000) // 8,000 bytes, 4,000 characters
        let long = String(repeating: "é", count: 9_000)
        XCTAssertFalse(document(wide + "\n").hasLongLines)
        XCTAssertTrue(document(long + "\n").hasLongLines)
    }

    func testFiftyThousandLinesParseInASaneBound() {
        var input = ""
        input.reserveCapacity(3_000_000)
        for index in 0..<50_000 {
            if index % 500 == 0 {
                input += "\u{1b}[1;32m[21:04:03] $ pnpm --filter @gitboy/verify test \(index)\u{1b}[0m\n"
            } else {
                input += "[21:04:03] line \(index) with ordinary log text\rprogress \(index)\n"
            }
        }
        let started = Date()
        let log = ForgeLogDocument()
        log.append(input)
        log.finish()
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(log.lines.count, 50_000)
        XCTAssertEqual(log.sections.count, 100)
        // Eight seconds is for the debug simulator build CI runs, which is far slower
        // than a release build; the parser should stay well inside it.
        XCTAssertLessThan(elapsed, 8, "parsing 50,000 lines took \(elapsed)s")
    }

    func testGitHubGroupsOpenAndCloseSections() {
        let log = document("""
        2026-12-01T10:00:00.1000000Z ##[group]Run tests
        2026-12-01T10:00:01.0000000Z one
        2026-12-01T10:00:09.1000000Z ##[endgroup]
        2026-12-01T10:00:10.0000000Z between
        ::group::
        ##[error]It broke
        ::endgroup::

        """)
        XCTAssertEqual(log.sections.map(\.title), ["Run tests", "Log group"])
        XCTAssertEqual(log.sections.map(\.failed), [false, true])
        XCTAssertEqual(log.sections.first?.duration.map { Int($0) }, 9)
        XCTAssertEqual(log.lines.map(\.text), ["##[group]Run tests", "one", "between", "::group::", "##[error]It broke"])
        XCTAssertEqual(log.lines.map(\.section), [0, 0, nil, 1, 1])
    }

    func testDurationsAndSharedFileNames() {
        XCTAssertEqual([7, 125, 3_840].map { ForgeLogDuration.text($0) }, ["7s", "2m 05s", "1h 04m"])
        XCTAssertEqual(ForgeLogFileName.name(for: "ios / unit\u{07}"), " unit.txt")
        XCTAssertEqual(ForgeLogFileName.name(for: ".."), "log.txt")
    }
}
