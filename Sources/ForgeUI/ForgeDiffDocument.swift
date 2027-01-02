import Foundation

/// The values a folded patch row draws. Computing them avoids the word-level
/// comparison and full row model until someone opens that file.
public struct ForgeDiffSummary: Sendable {
    public let header: String?
    public let added: Int
    public let removed: Int
    public let truncated: Bool
    public let rowCount: Int

    public init(patch: String) {
        let preview = ForgePatchLines(patch)
        header = preview.lines.first { $0.kind == .header }?.text
        added = preview.added
        removed = preview.removed
        truncated = preview.truncated
        rowCount = preview.lines.count
    }
}

/// A unified patch prepared the way VS Code's diff editor presents one: full
/// rows with old/new line numbers, changed blocks (a run of removed lines
/// followed by the added lines that replaced them) for next/previous
/// navigation, the word runs that actually differ when a removed line pairs
/// with an added one, and the unmodified lines the patch folded away.
public struct ForgeDiffDocument: Sendable {
    public enum Kind: Sendable { case context, added, removed, hunk, header }

    public enum Side: Hashable, Sendable { case old, new }

    public struct Row: Identifiable, Sendable {
        public let id: Int
        public let kind: Kind
        public let old: Int?
        public let new: Int?
        /// The line with its sign; a hunk or file header as it is.
        public let text: String
        /// Ranges (in `text`) that differ word-by-word from the paired line —
        /// VS Code's stronger "inserted/removed text" tint.
        public internal(set) var inner: [Range<String.Index>] = []
        /// The change block this row belongs to; context rows have none.
        public internal(set) var change: Int?

        /// A removed line belongs to the old file, an added or unchanged one to the new.
        public var side: Side? {
            switch kind {
            case .removed: return .old
            case .added, .context: return new != nil ? .new : .old
            case .hunk, .header: return nil
            }
        }

        public func number(on side: Side) -> Int? { side == .old ? old : new }
    }

    /// A run of unmodified lines `git diff` left out, drawn as a fold bar
    /// before `beforeRow`.
    public struct Fold: Identifiable, Sendable {
        public let id: Int
        public let count: Int
        public let oldStart: Int
        public let beforeRow: Int
    }

    /// One side-by-side line: at most one row per column.
    public struct SplitRow: Identifiable, Sendable {
        public let id: Int
        public let left: Row?
        public let right: Row?
        public var hunk: Row? { left?.kind == .hunk ? left : nil }
    }

    public let rows: [Row]
    /// Fold bars in document order.
    public let folds: [Fold]
    /// Row index where each change block starts, in order.
    public let changeStarts: [Int]
    public let added: Int
    public let removed: Int
    public let truncated: Bool
    /// Gutter width is shared by every row, including paged chat previews.
    public let widestNumber: String

    public init(patch: String) {
        let preview = ForgePatchLines(patch)
        self.init(rows: preview.lines.map { line in
            Row(id: line.id, kind: Self.kind(line.kind), old: line.old, new: line.new, text: line.text)
        }, truncated: preview.truncated)
    }

    /// One file of a parsed diff, whatever its length. The file's own header is not a row.
    public init(file: ForgeDiffParser.File) {
        var rows: [Row] = []
        for hunk in file.hunks {
            rows.append(Row(id: rows.count, kind: .hunk, old: nil, new: nil, text: hunk.header))
            for line in hunk.lines {
                let kind: Kind, sign: String
                switch line.kind {
                case .add: kind = .added; sign = "+"
                case .delete: kind = .removed; sign = "-"
                case .context: kind = .context; sign = " "
                // "\ No newline at end of file" describes the line above; it is not a line itself.
                case .meta: continue
                }
                rows.append(Row(id: rows.count, kind: kind, old: line.oldNumber, new: line.newNumber,
                                text: sign + line.text))
            }
        }
        self.init(rows: rows, truncated: false)
    }

    private init(rows source: [Row], truncated: Bool) {
        var rows = source
        var starts: [Int] = []
        var index = 0
        while index < rows.count {
            guard rows[index].kind == .removed || rows[index].kind == .added else { index += 1; continue }
            let start = index
            var removedEnd = index
            while removedEnd < rows.count, rows[removedEnd].kind == .removed { removedEnd += 1 }
            var addedEnd = removedEnd
            while addedEnd < rows.count, rows[addedEnd].kind == .added { addedEnd += 1 }
            // A lone run of added lines is a block on its own.
            if addedEnd == start { addedEnd = removedEnd }
            let change = starts.count
            starts.append(start)
            for row in start..<addedEnd { rows[row].change = change }
            // Pair removed with added line-for-line, like VS Code's inner diff.
            let pairs = min(removedEnd - start, addedEnd - removedEnd)
            for offset in 0..<pairs {
                let left = start + offset, right = removedEnd + offset
                let oldBody = String(rows[left].text.dropFirst())
                let newBody = String(rows[right].text.dropFirst())
                let highlight = ForgeDiffWords.highlight(old: oldBody, new: newBody)
                // Nothing shared: the whole-line tint already says so.
                guard highlight.matched > 0 else { continue }
                rows[left].inner = Self.shifted(highlight.old, body: oldBody, in: rows[left].text)
                rows[right].inner = Self.shifted(highlight.new, body: newBody, in: rows[right].text)
            }
            index = addedEnd
        }
        self.rows = rows
        self.changeStarts = starts
        self.added = rows.filter { $0.kind == .added }.count
        self.removed = rows.filter { $0.kind == .removed }.count
        self.truncated = truncated
        self.folds = Self.folds(rows: rows)
        self.widestNumber = String(max(1, rows.reduce(0) { max($0, $1.old ?? 0, $1.new ?? 0) }))
    }

    /// Rows paired into two columns: context on both sides, a change block's
    /// removed lines on the left beside the added lines on the right.
    public var split: [SplitRow] {
        var result: [SplitRow] = []
        var index = 0
        while index < rows.count {
            let row = rows[index]
            if row.kind == .removed || row.kind == .added {
                var removedRows: [Row] = [], addedRows: [Row] = []
                while index < rows.count, rows[index].kind == .removed { removedRows.append(rows[index]); index += 1 }
                while index < rows.count, rows[index].kind == .added { addedRows.append(rows[index]); index += 1 }
                for line in 0..<max(removedRows.count, addedRows.count) {
                    let left = line < removedRows.count ? removedRows[line] : nil
                    let right = line < addedRows.count ? addedRows[line] : nil
                    result.append(SplitRow(id: (left ?? right)!.id, left: left, right: right))
                }
            } else {
                result.append(SplitRow(id: row.id, left: row, right: row.kind == .context ? row : nil))
                index += 1
            }
        }
        return result
    }

    /// Whether the row at `index` begins or ends a run of inserted or removed lines. A removed
    /// block followed by its replacement reads as one change.
    public static func run(_ rows: [Row], at index: Int) -> (start: Bool, end: Bool) {
        let changed = { (kind: Kind) in kind == .added || kind == .removed }
        guard changed(rows[index].kind) else { return (true, true) }
        return (index == 0 || !changed(rows[index - 1].kind), index == rows.count - 1 || !changed(rows[index + 1].kind))
    }

    private static func kind(_ kind: ForgePatchLines.Kind) -> Kind {
        switch kind {
        case .context: return .context
        case .added: return .added
        case .removed: return .removed
        case .hunk: return .hunk
        case .header: return .header
        }
    }

    /// The word runs are computed on the body (the line without its sign), so
    /// carry them over to the stored row text by character offset — a `String.Index`
    /// belongs to the string that made it, not to an equal copy.
    private static func shifted(_ ranges: [Range<String.Index>], body: String, in text: String) -> [Range<String.Index>] {
        ranges.compactMap { range in
            let lower = body.distance(from: body.startIndex, to: range.lowerBound) + 1
            let upper = body.distance(from: body.startIndex, to: range.upperBound) + 1
            guard let start = text.index(text.startIndex, offsetBy: lower, limitedBy: text.endIndex),
                  let end = text.index(text.startIndex, offsetBy: upper, limitedBy: text.endIndex) else { return nil }
            return start..<end
        }
    }

    /// Where the fold bars sit: the gap before a hunk lives directly above it.
    private static func folds(rows: [Row]) -> [Fold] {
        var hunks: [(row: Int, hunk: ForgeDiffFolds.Hunk)] = []
        for (index, row) in rows.enumerated() where row.kind == .hunk {
            if let hunk = hunkHeader(row.text) { hunks.append((index, hunk)) }
        }
        guard !hunks.isEmpty else { return [] }
        return ForgeDiffFolds.gaps(hunks.map { $0.hunk }).enumerated().map { order, gap in
            let before = gap.afterHunk < 0 ? 0 : gap.afterHunk + 1
            return Fold(id: order, count: gap.count, oldStart: gap.oldStart, beforeRow: hunks[min(before, hunks.count - 1)].row)
        }
    }

    /// `@@ -12,3 +14,2 @@` — the old side is all a fold needs. A missing count
    /// means one line; a missing old range (`@@ -0,0 +…`) means zero.
    static func hunkHeader(_ text: String) -> ForgeDiffFolds.Hunk? {
        guard let match = text.range(of: #"^@@ -([0-9]+)(?:,([0-9]+))? "#, options: .regularExpression) else { return nil }
        let numbers = text[match].dropFirst(4).prefix { $0.isNumber || $0 == "," }.split(separator: ",")
        guard let start = numbers.first.flatMap({ Int($0) }) else { return nil }
        let count = numbers.count > 1 ? Int(numbers[1]) ?? 1 : 1
        return ForgeDiffFolds.Hunk(oldStart: start, oldCount: count)
    }
}

/// Where a reader stands among a document's changes.
public struct ForgeDiffPosition: Equatable, Sendable {
    public private(set) var change = 0
    /// The row to bring to the top; nil until the first step.
    public private(set) var row: Int?

    public init() {}

    /// The first step lands on the first change, or on the last one when it goes back.
    public mutating func step(_ delta: Int, in document: ForgeDiffDocument) {
        guard !document.changeStarts.isEmpty else { return }
        let from = row == nil ? (delta > 0 ? -1 : document.changeStarts.count) : change
        change = min(max(0, from + delta), document.changeStarts.count - 1)
        row = document.rows[document.changeStarts[change]].id
    }
}

/// A patch as numbered lines: a unified diff, or the patch text coding agents write. It stops
/// after 160,000 characters or 4,000 lines.
public struct ForgePatchLines: Sendable {
    public enum Kind: Sendable { case context, added, removed, hunk, header }
    public struct Line: Identifiable, Sendable {
        public let id: Int
        public let text: String
        public let kind: Kind
        public let old: Int?
        public let new: Int?
    }
    public let lines: [Line]
    public let truncated: Bool
    public var added: Int { lines.filter { $0.kind == .added }.count }
    public var removed: Int { lines.filter { $0.kind == .removed }.count }

    public init(_ patch: String) {
        var old: Int?, new: Int?, inside = false
        var lines: [Line] = []
        let bounded = String(patch.prefix(160_000))
        let split = bounded.components(separatedBy: "\n").prefix(4_000)
        let lastText = split.lastIndex { !$0.isEmpty } ?? -1
        for (index, line) in split.enumerated() {
            if ["*** Begin Patch", "*** End Patch", "*** End of File"].contains(line) { continue }
            // Git's "\ No newline at end of file" describes the line above; it is not a line itself.
            if inside && line.hasPrefix("\\") { continue }
            // A blank line inside a hunk is a context line whose leading space was trimmed;
            // dropping it would shift every later line number.
            if line.isEmpty && (!inside || index > lastText) { continue }
            let kind: Kind
            if line.hasPrefix("@@") {
                let parts = line.split(separator: " ")
                old = parts.count > 2 ? parts[1].dropFirst().split(separator: ",").first.flatMap { Int($0) } : nil
                new = parts.count > 2 ? parts[2].dropFirst().split(separator: ",").first.flatMap { Int($0) } : nil
                inside = true; kind = .hunk
            } else if line.hasPrefix("diff --git ") || line.hasPrefix("*** ") || line.hasPrefix("--- ") && !inside || line.hasPrefix("+++ ") && !inside {
                inside = line.hasPrefix("*** Add File:"); old = nil; new = inside ? 1 : nil; kind = .header
            } else if inside && line.hasPrefix("+") { kind = .added }
            else if inside && line.hasPrefix("-") { kind = .removed }
            else { kind = inside && (line.hasPrefix(" ") || line.isEmpty) ? .context : .header }
            if line == "@@" { continue } // Edit tools do not report source line numbers.
            let display = line.replacingOccurrences(of: "*** Update File: ", with: "")
                .replacingOccurrences(of: "*** Add File: ", with: "New file · ")
                .replacingOccurrences(of: "*** Delete File: ", with: "Deleted file · ")
            lines.append(.init(id: index, text: display, kind: kind,
                               old: kind == .context || kind == .removed ? old : nil,
                               new: kind == .context || kind == .added ? new : nil))
            if kind == .context || kind == .removed { old = old.map { $0 + 1 } }
            if kind == .context || kind == .added { new = new.map { $0 + 1 } }
        }
        self.lines = lines; truncated = patch.count > 160_000 || bounded.components(separatedBy: "\n").count > 4_000
    }
}
