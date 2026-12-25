@testable import ForgeUI
import XCTest
#if canImport(SwiftUI) && os(iOS)
import SwiftUI

extension ForgeUITests {
    @MainActor
    func testCodeLineFollowsPreferredTextSize() async throws {
        func size(_ category: DynamicTypeSize) throws -> CGSize {
            let line = ForgeCodeLine(text: "let value = 42", language: .swift)
                .fixedSize()
                .environment(\.dynamicTypeSize, category)
            return try XCTUnwrap(ImageRenderer(content: line).uiImage).size
        }
        let normal = try size(.large)
        let larger = try size(.xLarge)
        XCTAssertGreaterThan(larger.width, normal.width)
        XCTAssertGreaterThan(larger.height, normal.height)
    }
}
#endif

final class ForgeUITests: XCTestCase {
    func testCombiningScalarsAfterDiffMarkersStayInTheHunk() throws {
        let accent = "\u{301}"
        let files = ForgeDiffParser.parse("""
        @@ -0,0 +1,2 @@
        +\(accent)first
        +second
        @@ -1,2 +1,1 @@
        -\(accent)deleted
         \(accent)context
        """)
        let hunks = try XCTUnwrap(files.first).hunks
        XCTAssertEqual(hunks.first?.lines.map(\.text), [accent + "first", "second"])
        XCTAssertEqual(hunks.first?.lines.map(\.newNumber), [1, 2])
        XCTAssertEqual(hunks.last?.lines.map(\.text), [accent + "deleted", accent + "context"])
        XCTAssertEqual(hunks.last?.lines.map(\.kind), [.delete, .context])
    }

    func testUnifiedDiffTracksPathsAndBothLineNumbers() throws {
        let files = ForgeDiffParser.parse(#"""
        diff --git "a/old \303\251.swift" "b/new \303\251.swift"
        similarity index 77%
        rename from "old \303\251.swift"
        rename to "new \303\251.swift"
        --- "a/old \303\251.swift"
        +++ "b/new \303\251.swift"
        @@ -8,3 +10,3 @@ section
         context
        ---- looks like a file header
        ++++ looks like a file header
         last
        \ No newline at end of file
        @@ -25 +27,2 @@
        -old
        +new
        +second
        diff --git a/icon.png b/icon.png
        new file mode 100644
        Binary files /dev/null and b/icon.png differ
        diff --git a/deleted file.txt b/deleted file.txt
        deleted file mode 100644
        --- a/deleted file.txt
        +++ /dev/null
        @@ -1 +0,0 @@
        -removed
        """#)

        XCTAssertEqual(files.map(\.change), [.renamed, .added, .deleted])
        let renamed = try XCTUnwrap(files.first)
        XCTAssertEqual(renamed.oldPath, "old é.swift")
        XCTAssertEqual(renamed.newPath, "new é.swift")
        XCTAssertEqual(renamed.hunks.count, 2)
        let lines = try XCTUnwrap(renamed.hunks.first).lines
        XCTAssertEqual(lines.map(\.kind), [.context, .delete, .add, .context, .meta])
        XCTAssertEqual(lines.map(\.oldNumber), [8, 9, nil, 10, nil])
        XCTAssertEqual(lines.map(\.newNumber), [10, nil, 11, 12, nil])
        XCTAssertEqual(lines[1].text, "--- looks like a file header")
        XCTAssertEqual(lines[2].text, "+++ looks like a file header")
        XCTAssertEqual(lines.last?.text, #"\ No newline at end of file"#)
        XCTAssertEqual(renamed.hunks.last?.lines.map(\.newNumber), [nil, 27, 28])
        XCTAssertTrue(files[1].isBinary)
        XCTAssertNil(files[1].oldPath)
        XCTAssertEqual(files[1].newPath, "icon.png")
        XCTAssertEqual(files[2].oldPath, "deleted file.txt")
        XCTAssertNil(files[2].newPath)
        XCTAssertEqual(files[2].hunks.first?.lines.first?.oldNumber, 1)
    }

    func testBareDiffAndBinaryPatchBoundaries() throws {
        let text = """
        --- /dev/null
        +++ first.txt
        @@ -0,0 +1 @@
        +first\u{2028}line
        --- second.txt\t2026-11-28
        +++ second.txt\t2026-11-28
        @@ -3 +3 @@
        -before
        +after
        diff --git a/bin b/bin
        GIT binary patch
        literal 3
        abc
        diff --git a/mode b/mode
        old mode 100644
        new mode 100755
        """
        let files = ForgeDiffParser.parse(text.replacingOccurrences(of: "\n", with: "\r\n"))
        XCTAssertEqual(files.map(\.newPath), ["first.txt", "second.txt", "bin", "mode"])
        XCTAssertEqual(files[0].hunks.first?.lines.first?.text, "first\u{2028}line")
        XCTAssertEqual(files[1].hunks.first?.lines.map(\.newNumber), [nil, 3])
        XCTAssertTrue(files[2].isBinary)
        XCTAssertTrue(files[2].hunks.isEmpty)
        XCTAssertEqual(files[3].metadata, ["old mode 100644", "new mode 100755"])
    }

    func testFileHeadersKeepModeChangesWithEditsAndDescribeBinaryChanges() {
        let files = ForgeDiffParser.parse("""
        diff --git a/run b/run
        old mode 100644
        new mode 100755
        index 111..222
        --- a/run
        +++ b/run
        @@ -1 +1 @@
        -old
        +new
        diff --git a/icon b/icon
        new file mode 100644
        Binary files /dev/null and b/icon differ
        diff --git a/logo b/logo
        deleted file mode 100644
        Binary files a/logo and /dev/null differ
        """)
        XCTAssertEqual(files.map(\.headerDetails), [
            ["old mode 100644", "new mode 100755"],
            ["Binary file added", "new file mode 100644"],
            ["Binary file deleted", "deleted file mode 100644"],
        ])
    }

    func testANSIStylesAndTerminalControls() throws {
        let esc = "\u{1b}"
        let runs = ForgeANSIParser.parse(
            "\(esc)[1;2;3;4;38;5;202;48;2;10;20;30mcolor\(esc)[0m plain"
            + "\(esc)[2K\(esc)]0;window title\u{7}"
            + "\(esc)]8;;https://example.com\(esc)\\ link\(esc)]8;;\(esc)\\"
            + "\(esc)[31;104m bright\(esc)[39;49m default\(esc)[m!"
        )

        XCTAssertEqual(runs.map(\.text), ["color", " plain link", " bright", " default!"])
        let first = try XCTUnwrap(runs.first)
        XCTAssertEqual(first.style.foreground, .indexed(202))
        XCTAssertEqual(first.style.background, .rgb(10, 20, 30))
        XCTAssertTrue(first.style.bold && first.style.dim && first.style.italic && first.style.underline)
        XCTAssertEqual(runs[1].style, ForgeANSIParser.Style())
        XCTAssertEqual(runs[2].style.foreground, .indexed(1))
        XCTAssertEqual(runs[2].style.background, .indexed(12))
        XCTAssertEqual(runs[3].style, ForgeANSIParser.Style())

        let colon = ForgeANSIParser.parse("\(esc)[38:2::12:34:56;48:5:232mX")
        XCTAssertEqual(colon.first?.style.foreground, .rgb(12, 34, 56))
        XCTAssertEqual(colon.first?.style.background, .indexed(232))
    }

    func testCarriageReturnOverwritesColumnsAndKeepsStyling() throws {
        let runs = ForgeANSIParser.parse("\u{1b}[31m🦊ello\r\u{1b}[32mgo\r\nnext")
        XCTAssertEqual(runs.map(\.text), ["go", "llo", "\nnext"])
        XCTAssertEqual(runs.map { $0.style.foreground }, [.indexed(2), .indexed(1), .indexed(2)])
    }

    func testSyntaxTokensPreserveSourceAndBoundLongLines() {
        let swift = "let value: String = \"//\" // a comment"
        let swiftTokens = ForgeSyntaxHighlighter.highlight(swift, language: .swift)
        XCTAssertEqual(swiftTokens.map(\.text).joined(), swift)
        XCTAssertEqual(swiftTokens.filter { $0.kind == .keyword }.map(\.text), ["let"])
        XCTAssertEqual(swiftTokens.filter { $0.kind == .type }.map(\.text), ["String"])
        XCTAssertEqual(swiftTokens.filter { $0.kind == .string }.map(\.text), ["\"//\""])
        XCTAssertEqual(swiftTokens.filter { $0.kind == .comment }.map(\.text), ["// a comment"])

        let python = "return {'x': 0x12, 'ok': True} # details"
        let pythonTokens = ForgeSyntaxHighlighter.highlight(python, language: .init(path: "test.PY"))
        XCTAssertEqual(pythonTokens.map(\.text).joined(), python)
        XCTAssertEqual(pythonTokens.filter { $0.kind == .keyword }.map(\.text), ["return", "True"])
        XCTAssertEqual(pythonTokens.filter { $0.kind == .number }.map(\.text), ["0x12"])
        XCTAssertEqual(pythonTokens.filter { $0.kind == .punctuation }.map(\.text), ["{", ":", ",", ":", "}"])

        let long = String(repeating: "let ", count: 501)
        let fallback = ForgeSyntaxHighlighter.highlight(long, language: .swift)
        XCTAssertEqual(fallback.map(\.text), [long])
        XCTAssertEqual(fallback.map(\.kind), [.plain])
    }

    func testLiveLogEvictionRebuildsLineAndGroupIndexesWithinTheByteLimit() {
        var lines = ForgeLogLines("::group::Old\nstale\n")
        XCTAssertTrue(lines.append("éééé\nok\n", retainingLastBytes: 7))
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0], "é")
        XCTAssertEqual(lines[1], "ok")
        XCTAssertTrue(lines.groups.isEmpty)
        for _ in 0..<1_000 {
            lines.append("aa\n", retainingLastBytes: 12)
            XCTAssertLessThanOrEqual(lines.count, 5)
        }
        XCTAssertEqual(lines[lines.count - 1], "aa")
        XCTAssertTrue(lines.append("discard", retainingLastBytes: 0))
        XCTAssertEqual(lines.count, 0)
    }

    func testLargeLogSupportsRandomAccessAndIncrementalChunks() {
        let line = String(repeating: "0123456789", count: 50)
        var log = ForgeLogLines(String(repeating: line + "\n", count: 100_000))
        XCTAssertEqual(log.count, 100_000)
        XCTAssertEqual(log[0], Substring(line))
        XCTAssertEqual(log[73_205], Substring(line))
        XCTAssertEqual(log[99_999], Substring(line))

        log.append("::gro")
        log.append("up::Build\r")
        log.append("\n\u{1b}[3")
        log.append("4mcompiling 🦊\n2026-11-28T12:00:00.123Z ##[group]Nested\n")
        log.append("linking\u{1b}[0m\n##[endgroup]\n::endgroup::")
        XCTAssertEqual(log.count, 100_006)
        XCTAssertEqual(log[100_000], "::group::Build")
        XCTAssertEqual(log.styledRuns(at: 100_001).first?.text, "compiling 🦊")
        XCTAssertEqual(log.styledRuns(at: 100_003).first?.style.foreground, .indexed(4))
        XCTAssertEqual(log.styledRuns(at: 100_004).first?.style.foreground, nil)
        XCTAssertEqual(log.groups.map(\.title), ["Build", "Nested"])
        XCTAssertEqual(log.groups.map(\.startLine), [100_000, 100_002])
        XCTAssertEqual(log.groups.map(\.endLine), [100_005, 100_004])
    }
}
