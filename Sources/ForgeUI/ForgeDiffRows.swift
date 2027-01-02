#if canImport(SwiftUI)
import SwiftUI

enum DiffMetrics {
    static let numberWidth: CGFloat = 34
    static let compactNumberWidth: CGFloat = 26

    static func sign(_ kind: ForgeDiffDocument.Kind) -> String {
        kind == .added ? "+" : kind == .removed ? "−" : " "
    }
}

/// The note affordance on one diff line: the row's bubble opens the editor,
/// and its label names the side and line for VoiceOver.
public struct ForgeDiffNoteAction {
    let label: String
    let hasNote: Bool
    let add: () -> Void

    public init(label: String, hasNote: Bool, add: @escaping () -> Void) {
        self.label = label
        self.hasNote = hasNote
        self.add = add
    }
}

/// One unified-view row: old and new line numbers in the gutter, the sign,
/// then the line with its inner change highlighted.
public struct ForgeDiffRow: View {
    let row: ForgeDiffDocument.Row
    let numbered: Bool
    let runStart: Bool
    let runEnd: Bool
    let wrap: Bool
    let compact: Bool
    let widestNumber: String
    let note: ForgeDiffNoteAction?
    let highlight: (String) -> AttributedString
    @DiffThemed private var theme

    /// - Parameters:
    ///   - runStart: The row opens a run of inserted or removed lines; see `ForgeDiffDocument.run`.
    ///   - wrap: Long lines wrap under their own first character instead of scrolling.
    ///   - compact: One narrow number column with the sign in it, instead of two.
    ///   - widestNumber: The document's widest line number, which reserves the column.
    ///   - note: The line's note button, where the app collects notes.
    ///   - highlight: Colours one line of code.
    public init(row: ForgeDiffDocument.Row, numbered: Bool = true, runStart: Bool = true, runEnd: Bool = true,
                wrap: Bool = false, compact: Bool = false, widestNumber: String = "99",
                note: ForgeDiffNoteAction? = nil,
                highlight: @escaping (String) -> AttributedString = { AttributedString($0) }) {
        self.row = row
        self.numbered = numbered
        self.runStart = runStart
        self.runEnd = runEnd
        self.wrap = wrap
        self.compact = compact
        self.widestNumber = widestNumber
        self.note = note
        self.highlight = highlight
    }

    public var body: some View {
        if row.kind == .hunk {
            ForgeDiffHunkRow(text: row.text, compact: compact)
        } else if row.kind == .header {
            Text(row.text.isEmpty ? " " : row.text)
                .font(theme.font.weight(.semibold)).foregroundStyle(theme.secondary)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.raised)
        } else {
            HStack(alignment: .top, spacing: 0) {
                if numbered, compact {
                    // The line's number on its side of the change and the sign
                    // beside it, in one narrow column.
                    HStack(spacing: 3) {
                        DiffGutterNumber(value: row.new ?? row.old, widest: widestNumber, minimumWidth: DiffMetrics.compactNumberWidth)
                            .foregroundStyle(theme.dim)
                        Text(DiffMetrics.sign(row.kind)).frame(width: 10, alignment: .center)
                            .foregroundStyle(row.kind == .added ? theme.added : row.kind == .removed ? theme.removed : theme.dim)
                    }
                    .padding(.leading, 2).padding(.trailing, 4).padding(.vertical, 1.5)
                    .background(theme.gutterShape(row.kind, runStart: runStart, runEnd: runEnd))
                } else {
                    if numbered {
                        // The tint spans the row's full height, so a run of lines
                        // shares one unbroken block.
                        HStack(spacing: 0) {
                            DiffGutterNumber(value: row.old, widest: widestNumber, minimumWidth: DiffMetrics.numberWidth)
                            DiffGutterNumber(value: row.new, widest: widestNumber, minimumWidth: DiffMetrics.numberWidth)
                        }
                        .font(theme.numberFont)
                        .foregroundStyle(theme.dim).padding(.trailing, 6).padding(.vertical, 1.5)
                        .background(theme.gutterShape(row.kind, runStart: runStart, runEnd: runEnd))
                    }
                    Text(DiffMetrics.sign(row.kind))
                        .foregroundStyle(row.kind == .added ? theme.added : row.kind == .removed ? theme.removed : theme.dim)
                        .frame(width: 14, alignment: .center).padding(.vertical, 1.5)
                }
                if let note {
                    Button(action: note.add) {
                        Image(systemName: note.hasNote ? "text.bubble.fill" : "text.bubble")
                            .font(.system(size: 11)).frame(width: 26, height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(note.hasNote ? theme.accent : theme.dim)
                    .accessibilityHidden(true)
                }
                code
                Spacer(minLength: 0)
            }
            .font(theme.font)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Rectangle().fill(theme.row(row.kind)))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.spoken(row))
            .accessibilityAddTraits(.isStaticText)
            .accessibilityActions { if let note { Button(note.label, action: note.add) } }
        }
    }

    private var code: some View {
        Text(Self.attributed(row, tint: theme.inner(row.kind), highlight: highlight))
            .foregroundStyle(theme.text)
            .fixedSize(horizontal: !wrap, vertical: true)
            .padding(.leading, compact ? 4 : 0).padding(.trailing, 12).padding(.vertical, 1.5)
    }

    /// The line without its leading sign, syntax-coloured, with the changed
    /// words tinted on top — GitHub's two layers.
    public static func attributed(_ row: ForgeDiffDocument.Row, tint: Color = .clear,
                                  highlight: (String) -> AttributedString = { AttributedString($0) }) -> AttributedString {
        let body = row.kind == .context || row.kind == .added || row.kind == .removed ? String(row.text.dropFirst()) : row.text
        var text = body.isEmpty ? AttributedString(" ") : highlight(body)
        guard !row.inner.isEmpty else { return text }
        // `inner` addresses the row text; the attributed string drops the sign.
        let sign = row.text.isEmpty ? 0 : 1
        for range in row.inner {
            let start = row.text.distance(from: row.text.startIndex, to: range.lowerBound) - sign
            let length = row.text.distance(from: range.lowerBound, to: range.upperBound)
            let remaining = text.characters.count - start
            guard start >= 0, length > 0, remaining > 0 else { continue }
            let from = text.index(text.startIndex, offsetByCharacters: start)
            let to = text.index(from, offsetByCharacters: min(length, remaining))
            text[from..<to].backgroundColor = tint
        }
        return text
    }

    /// "+let accent = purple" — the sign is what a screen reader needs first.
    public static func spoken(_ row: ForgeDiffDocument.Row) -> String {
        switch row.kind {
        case .added: return "+" + row.text.dropFirst()
        case .removed: return "-" + row.text.dropFirst()
        default: return String(row.text.dropFirst())
        }
    }
}

/// One gutter number: a clear copy of the document's widest number reserves
/// the column, and the row's own number right-aligns over it. The copy is
/// monospaced and fixed horizontally, so a three-digit number never wraps.
private struct DiffGutterNumber: View {
    let value: Int?
    let widest: String
    let minimumWidth: CGFloat

    var body: some View {
        ZStack(alignment: .trailing) {
            Text(widest).monospacedDigit().foregroundStyle(.clear)
            Text(value.map(String.init) ?? "").monospacedDigit()
        }
        .fixedSize(horizontal: true, vertical: false)
        .frame(minWidth: minimumWidth, alignment: .trailing)
        .accessibilityHidden(true)
    }
}

/// The boundary between hunks — VS Code draws a dotted rule with the hunk's
/// context; here the `@@` header sits on a hairline band.
struct ForgeDiffHunkRow: View {
    let text: String
    var compact = false
    @DiffThemed private var theme
    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(theme.border).frame(width: compact ? DiffMetrics.compactNumberWidth + 16 : 2 * DiffMetrics.numberWidth + 6, height: 1)
            Text(text).font(theme.font).foregroundStyle(theme.accent.opacity(0.9)).lineLimit(1)
                .truncationMode(.tail)
            Rectangle().fill(theme.border).frame(height: 1)
        }
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.row(.hunk))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// One side-by-side row: the old line on the left, the new on the right,
/// each with its own number column; an empty side is a blank cell.
struct ForgeDiffSplitRow: View {
    let row: ForgeDiffDocument.SplitRow
    let columnWidth: CGFloat
    var runStart = true
    var runEnd = true
    var leftNote: ForgeDiffNoteAction? = nil
    var rightNote: ForgeDiffNoteAction? = nil
    let highlight: (String) -> AttributedString
    @DiffThemed private var theme

    var body: some View {
        if let hunk = row.hunk {
            ForgeDiffHunkRow(text: hunk.text)
        } else if row.left?.kind == .header, let header = row.left {
            ForgeDiffRow(row: header)
        } else {
            HStack(alignment: .top, spacing: 0) {
                cell(row.left, number: row.left?.old, note: leftNote)
                Rectangle().fill(theme.border).frame(width: 1)
                cell(row.right, number: row.right?.new, note: rightNote)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([row.left, row.right].compactMap { $0 }.map(ForgeDiffRow.spoken).joined(separator: ", "))
            .accessibilityAddTraits(.isStaticText)
            .accessibilityActions {
                if let leftNote { Button(leftNote.label, action: leftNote.add) }
                if let rightNote { Button(rightNote.label, action: rightNote.add) }
            }
        }
    }

    private func cell(_ line: ForgeDiffDocument.Row?, number: Int?, note: ForgeDiffNoteAction?) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Text(number.map(String.init) ?? "").frame(width: DiffMetrics.numberWidth, alignment: .trailing)
                .foregroundStyle(theme.dim).padding(.trailing, 6).padding(.vertical, 1.5)
                .background(line.map { theme.gutterShape($0.kind, runStart: runStart, runEnd: runEnd) })
            if let line {
                Text(DiffMetrics.sign(line.kind))
                    .foregroundStyle(line.kind == .added ? theme.added : line.kind == .removed ? theme.removed : theme.dim)
                    .frame(width: 14)
            }
            if let note {
                Button(action: note.add) {
                    Image(systemName: note.hasNote ? "text.bubble.fill" : "text.bubble")
                        .font(.system(size: 11)).frame(width: 24, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(note.hasNote ? theme.accent : theme.dim)
                .accessibilityHidden(true)
            }
            if let line {
                Text(ForgeDiffRow.attributed(line, tint: theme.inner(line.kind), highlight: highlight)).foregroundStyle(theme.text).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .font(theme.font)
        .frame(width: columnWidth, alignment: .leading)
        .background(Rectangle().fill(line.map { theme.row($0.kind) } ?? theme.surface.opacity(0.4)))
    }
}
#endif
