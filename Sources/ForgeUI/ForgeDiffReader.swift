#if canImport(SwiftUI)
import SwiftUI

/// The changes of one file: numbered rows, inline or side by side, with the changed words
/// marked and a position that steps from change to change.
///
/// An app can offer a note on a line with `note`, draw something under a line with `below`
/// (its notes, say) and end the file with `footer`.
public struct ForgeDiffReader<Below: View, Footer: View>: View {
    public typealias Row = ForgeDiffDocument.Row
    public typealias Side = ForgeDiffDocument.Side

    private let document: ForgeDiffDocument
    private let position: ForgeDiffPosition
    private let sideBySide: Bool
    private let wrap: Bool
    private let highlight: (String) -> AttributedString
    private let note: (Row, Side) -> ForgeDiffNoteAction?
    private let below: (Row, Side) -> Below
    private let footer: () -> Footer
    @DiffThemed private var theme

    public init(document: ForgeDiffDocument, position: ForgeDiffPosition = ForgeDiffPosition(),
                sideBySide: Bool = false, wrap: Bool = false,
                highlight: @escaping (String) -> AttributedString = { AttributedString($0) },
                note: @escaping (Row, Side) -> ForgeDiffNoteAction? = { _, _ in nil },
                @ViewBuilder below: @escaping (Row, Side) -> Below,
                @ViewBuilder footer: @escaping () -> Footer) {
        self.document = document
        self.position = position
        self.sideBySide = sideBySide
        self.wrap = wrap
        self.highlight = highlight
        self.note = note
        self.below = below
        self.footer = footer
    }

    public var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView(sideBySide || wrap ? [.vertical] : [.horizontal, .vertical]) {
                    let split = sideBySide ? document.split : []
                    DiffRowStack(lazy: (sideBySide ? split.count : document.rows.count) > DiffRowStack<EmptyView>.eagerLimit) {
                        if sideBySide {
                            splitRows(split, column: max(180, (geometry.size.width - 1) / 2))
                        } else {
                            inlineRows
                        }
                        if document.truncated {
                            Text("Preview truncated. Copy the patch for all supplied lines.")
                                .font(.caption).foregroundStyle(theme.secondary).padding(12)
                        }
                        footer()
                    }
                    .frame(minWidth: geometry.size.width, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(.bottom, 24)
                }
                .modifier(StartsAtTop())
                .onChange(of: position) { target in
                    guard let row = target.row else { return }
                    withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(row, anchor: .top) }
                }
            }
        }
        .accessibilityIdentifier("diff-editor")
    }

    private var inlineRows: some View {
        ForEach(Array(document.rows.enumerated()), id: \.element.id) { index, row in
            let run = ForgeDiffDocument.run(document.rows, at: index)
            VStack(alignment: .leading, spacing: 0) {
                ForgeDiffRow(row: row, runStart: run.start, runEnd: run.end, wrap: wrap, compact: true,
                             widestNumber: document.widestNumber, note: row.side.flatMap { note(row, $0) },
                             highlight: highlight)
                    .id(row.id)
                    .overlay(alignment: .leading) { focusMarker(row.change) }
                if let side = row.side { below(row, side) }
            }
        }
    }

    private func splitRows(_ rows: [ForgeDiffDocument.SplitRow], column: CGFloat) -> some View {
        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
            // An unchanged line stands in both columns; it is noted once, on the new side.
            let left = row.left?.kind == .removed ? row.left : nil
            let right = row.right
            VStack(alignment: .leading, spacing: 0) {
                ForgeDiffSplitRow(row: row, columnWidth: column,
                                  runStart: index == 0 || !Self.same(rows[index - 1], row),
                                  runEnd: index == rows.count - 1 || !Self.same(rows[index + 1], row),
                                  leftNote: left.flatMap { note($0, .old) }, rightNote: right.flatMap { note($0, .new) },
                                  highlight: highlight)
                    .id(row.id)
                    .overlay(alignment: .leading) { focusMarker(row.left?.change ?? row.right?.change) }
                if let left { below(left, .old) }
                if let right { below(right, .new) }
            }
        }
    }

    private static func same(_ one: ForgeDiffDocument.SplitRow, _ other: ForgeDiffDocument.SplitRow) -> Bool {
        one.left?.kind == other.left?.kind && one.right?.kind == other.right?.kind && one.hunk == nil
    }

    /// A thin bar beside the change the reader stepped to.
    @ViewBuilder
    private func focusMarker(_ change: Int?) -> some View {
        if let change, change == position.change, position.row != nil {
            Rectangle().fill(theme.accent).frame(width: 2)
        }
    }
}

public extension ForgeDiffReader where Below == EmptyView, Footer == EmptyView {
    init(document: ForgeDiffDocument, position: ForgeDiffPosition = ForgeDiffPosition(),
         sideBySide: Bool = false, wrap: Bool = false,
         highlight: @escaping (String) -> AttributedString = { AttributedString($0) }) {
        self.init(document: document, position: position, sideBySide: sideBySide, wrap: wrap, highlight: highlight,
                  below: { _, _ in EmptyView() }, footer: { EmptyView() })
    }
}

/// A lazy stack inside a view that scrolls sideways takes the viewport's width, not its widest
/// row's, and clips long lines. So rows are laid out at once up to a size where that is cheap.
struct DiffRowStack<Content: View>: View {
    static var eagerLimit: Int { 1_500 }
    let lazy: Bool
    @ViewBuilder var content: Content

    var body: some View {
        if lazy {
            LazyVStack(alignment: .leading, spacing: 0) { content }
        } else {
            VStack(alignment: .leading, spacing: 0) { content }
        }
    }
}

struct StartsAtTop: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            content.defaultScrollAnchor(.topLeading)
        } else {
            content
        }
    }
}
#endif
