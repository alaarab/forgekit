import ForgeKit
import Foundation

/// Parses Git's unified diff, including file changes without textual hunks.
public enum ForgeDiffParser {
    public struct File: Equatable, Sendable {
        public enum Change: Equatable, Sendable {
            case modified, added, deleted, renamed, copied
        }

        public internal(set) var oldPath: String?
        public internal(set) var newPath: String?
        public internal(set) var change: Change = .modified
        public internal(set) var isBinary = false
        public internal(set) var metadata: [String] = []
        public internal(set) var hunks: [Hunk] = []
    }

    public struct Hunk: Equatable, Sendable {
        public let header: String
        public let oldStart: Int
        public let oldCount: Int
        public let newStart: Int
        public let newCount: Int
        public internal(set) var lines: [Line] = []
    }

    public struct Line: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case add, delete, context, meta
        }

        public let kind: Kind
        public let text: String
        public let oldNumber: Int?
        public let newNumber: Int?
    }

    /// Parses the unified text returned by either forge.
    public static func parse(_ diff: ForgePullDiff) -> [File] {
        parse(diff.text)
    }

    /// Parses a Git patch or a unified diff with bare file headers.
    public static func parse(_ text: String) -> [File] {
        var files: [File] = []
        var file: File?
        var hunk: Hunk?
        var oldRemaining = 0
        var newRemaining = 0
        var fileHeadersSeen = false
        var binaryPayload = false

        func finishHunk() {
            if let hunk { file?.hunks.append(hunk) }
            hunk = nil
        }

        func finishFile() {
            finishHunk()
            if let file { files.append(file) }
            file = nil
            fileHeadersSeen = false
            binaryPayload = false
        }

        for line in text.unicodeScalars.split(separator: "\n") {
            var raw = text[line.startIndex..<line.endIndex]
            if raw.unicodeScalars.last == "\r" {
                raw = raw[..<raw.unicodeScalars.index(before: raw.endIndex)]
            }
            if raw.hasPrefix("diff --git ") {
                finishFile()
                let paths = gitPaths(raw.dropFirst(11))
                file = File(oldPath: paths.0, newPath: paths.1)
                continue
            }
            if binaryPayload { continue }
            if let header = parseHunk(raw) {
                finishHunk()
                if file == nil { file = File() }
                oldRemaining = header.oldCount
                newRemaining = header.newCount
                hunk = header
                continue
            }

            if let header = hunk, let prefix = raw.unicodeScalars.first {
                let old = header.oldStart + (header.oldCount - oldRemaining)
                let new = header.newStart + (header.newCount - newRemaining)
                switch prefix {
                case " " where oldRemaining > 0 && newRemaining > 0:
                    hunk?.lines.append(Line(kind: .context, text: String(raw.unicodeScalars.dropFirst()),
                                            oldNumber: old, newNumber: new))
                    oldRemaining -= 1
                    newRemaining -= 1
                    continue
                case "-" where oldRemaining > 0:
                    hunk?.lines.append(Line(kind: .delete, text: String(raw.unicodeScalars.dropFirst()),
                                            oldNumber: old, newNumber: nil))
                    oldRemaining -= 1
                    continue
                case "+" where newRemaining > 0:
                    hunk?.lines.append(Line(kind: .add, text: String(raw.unicodeScalars.dropFirst()),
                                            oldNumber: nil, newNumber: new))
                    newRemaining -= 1
                    continue
                case "\\":
                    hunk?.lines.append(Line(kind: .meta, text: String(raw),
                                            oldNumber: nil, newNumber: nil))
                    continue
                default: finishHunk()
                }
            }
            if raw.hasPrefix("--- ") {
                if fileHeadersSeen { finishFile() }
                if file == nil { file = File() }
                file?.oldPath = filePath(raw.dropFirst(4), prefix: "a/")
                if file?.oldPath == nil { file?.change = .added }
                fileHeadersSeen = true
                continue
            }
            if raw.hasPrefix("+++ ") {
                file?.newPath = filePath(raw.dropFirst(4), prefix: "b/")
                if file?.newPath == nil { file?.change = .deleted }
                continue
            }
            guard file != nil, !raw.isEmpty else { continue }
            switch raw {
            case _ where raw.hasPrefix("rename from "):
                file?.oldPath = filePath(raw.dropFirst(12))
                file?.change = .renamed
            case _ where raw.hasPrefix("rename to "):
                file?.newPath = filePath(raw.dropFirst(10))
                file?.change = .renamed
            case _ where raw.hasPrefix("copy from "):
                file?.oldPath = filePath(raw.dropFirst(10))
                file?.change = .copied
            case _ where raw.hasPrefix("copy to "):
                file?.newPath = filePath(raw.dropFirst(8))
                file?.change = .copied
            case _ where raw.hasPrefix("new file mode "):
                file?.oldPath = nil
                file?.change = .added
            case _ where raw.hasPrefix("deleted file mode "):
                file?.newPath = nil
                file?.change = .deleted
            case "GIT binary patch":
                file?.isBinary = true
                binaryPayload = true
            case _ where raw.hasPrefix("Binary files ") && raw.hasSuffix(" differ"):
                file?.isBinary = true
            default: break
            }
            file?.metadata.append(String(raw))
        }
        finishFile()
        return files
    }

    private static func parseHunk(_ line: Substring) -> Hunk? {
        guard line.hasPrefix("@@ -") else { return nil }
        let fields = line.split(separator: " ", maxSplits: 4)
        guard fields.count >= 4, fields[2].first == "+", fields[3] == "@@",
              let old = hunkRange(fields[1].dropFirst()),
              let new = hunkRange(fields[2].dropFirst()) else { return nil }
        return Hunk(header: String(line), oldStart: old.0, oldCount: old.1,
                    newStart: new.0, newCount: new.1)
    }

    private static func hunkRange(_ field: Substring) -> (Int, Int)? {
        let values = field.split(separator: ",", omittingEmptySubsequences: false)
        guard values.count <= 2, let first = values.first, let start = Int(first), start >= 0,
              let count = values.count == 2 ? Int(values[1]) : 1,
              count >= 0, count <= Int.max - start else { return nil }
        return (start, count)
    }

    private static func gitPaths(_ header: Substring) -> (String?, String?) {
        if let (path, rest) = quotedPath(header) {
            return (removingPrefix("a/", from: path),
                    filePath(rest.drop(while: { $0 == " " }), prefix: "b/"))
        }

        // Git leaves spaces unquoted. For unchanged paths, match both sides
        // before falling back to the separator (rename/copy headers refine it).
        var separator: Range<Substring.Index>?
        var search = header.startIndex
        while let candidate = header.range(of: " b/", range: search..<header.endIndex) {
            separator = separator ?? candidate
            let left = header[..<candidate.lowerBound].dropFirst(2)
            let right = header[candidate.upperBound...]
            if left == right { separator = candidate; break }
            search = candidate.upperBound
        }
        if let quoted = header.range(of: " \"b/"), separator == nil {
            separator = quoted
        }
        guard let separator else { return (nil, nil) }
        let right = header.index(after: separator.lowerBound)
        return (filePath(header[..<separator.lowerBound], prefix: "a/"),
                filePath(header[right...], prefix: "b/"))
    }

    private static func filePath(_ field: Substring, prefix: String = "") -> String? {
        // Bare unified headers can include a tab-separated timestamp.
        let path = quotedPath(field)?.0 ?? String(field.prefix(while: { $0 != "\t" }))
        return path == "/dev/null" || path.isEmpty ? nil : removingPrefix(prefix, from: path)
    }

    private static func removingPrefix(_ prefix: String, from path: String) -> String {
        path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    private static func quotedPath(_ field: Substring) -> (String, Substring)? {
        let bytes = field.utf8
        guard bytes.first == 34 else { return nil }
        var index = bytes.index(after: bytes.startIndex)
        var decoded: [UInt8] = []
        while index < bytes.endIndex {
            let byte = bytes[index]
            bytes.formIndex(after: &index)
            if byte == 34 {
                return (String(decoding: decoded, as: UTF8.self), field[index...])
            }
            guard byte == 92 else { decoded.append(byte); continue }
            guard index < bytes.endIndex else { return nil }
            let escaped = bytes[index]
            bytes.formIndex(after: &index)
            switch escaped {
            case 48...55:
                var value = Int(escaped - 48)
                for _ in 0..<2 where index < bytes.endIndex && (48...55).contains(bytes[index]) {
                    value = value * 8 + Int(bytes[index] - 48)
                    bytes.formIndex(after: &index)
                }
                decoded.append(UInt8(truncatingIfNeeded: value))
            case 97: decoded.append(7)
            case 98: decoded.append(8)
            case 102: decoded.append(12)
            case 110: decoded.append(10)
            case 114: decoded.append(13)
            case 116: decoded.append(9)
            case 118: decoded.append(11)
            default: decoded.append(escaped)
            }
        }
        return nil
    }
}
