extension ForgeDiffParser.File {
    /// File operations and mode changes are independent of textual hunks.
    var headerDetails: [String] {
        var details: [String] = []
        let kind = isBinary ? "Binary file" : "File"
        switch change {
        case .added: details.append(kind + " added")
        case .deleted: details.append(kind + " deleted")
        case .renamed: details.append(kind + " renamed")
        case .copied: details.append(kind + " copied")
        case .modified: if isBinary { details.append("Binary file modified") }
        }
        if hunks.isEmpty && !isBinary {
            details += metadata
        } else {
            details += metadata.filter {
                $0.hasPrefix("old mode ") || $0.hasPrefix("new mode ") ||
                $0.hasPrefix("new file mode ") || $0.hasPrefix("deleted file mode ")
            }
        }
        return details
    }
}

#if canImport(SwiftUI)
import ForgeKit
import SwiftUI

/// A whole diff on one page: each file under its name, with the rows `ForgeDiffReader` draws.
public struct ForgeDiffView: View {
    private let text: String
    @State private var cache = ParsedDiff()
    @DiffThemed private var theme
    @ScaledForgeTheme private var shared
    @Environment(\.colorScheme) private var scheme

    public init(diff: ForgePullDiff) {
        self.init(text: diff.text)
    }

    /// Text without a hunk, such as a few lines of context, is shown as it is.
    public init(text: String) {
        self.text = text
    }

    public var body: some View {
        let files = cache.files(in: text)
        let long = files.reduce(0) { $0 + $1.document.rows.count } > DiffRowStack<EmptyView>.eagerLimit
        GeometryReader { viewport in
            // A very long diff has to be lazy, and then only wrapped lines stay whole.
            ScrollView(long ? [.vertical] : [.horizontal, .vertical]) {
                DiffRowStack(lazy: long) {
                    if files.isEmpty {
                        ForgeCodeRows(lines: ForgeLogLines(text), language: .plain)
                    }
                    ForEach(files.indices, id: \.self) { index in
                        fileHeader(files[index].file, path: files[index].path)
                        rows(of: files[index], wrap: long)
                    }
                }
                .frame(minWidth: viewport.size.width, alignment: .leading)
                .textSelection(.enabled)
            }
            .modifier(StartsAtTop())
        }
    }

    private func rows(of file: ParsedDiff.File, wrap: Bool) -> some View {
        let language = ForgeSyntaxHighlighter.Language(path: file.path)
        return ForEach(file.document.rows) { row in
            let run = ForgeDiffDocument.run(file.document.rows, at: row.id)
            ForgeDiffRow(row: row, runStart: run.start, runEnd: run.end, wrap: wrap, compact: true,
                         widestNumber: file.document.widestNumber) { line in
                ForgeSyntaxHighlighter.attributed(line, language: language, theme: shared, scheme: scheme)
            }
        }
    }

    private func fileHeader(_ file: ForgeDiffParser.File, path: String) -> some View {
        let details = file.headerDetails
        let title: String
        if let old = file.oldPath, old != path {
            title = "\(old) → \(path)"
        } else {
            title = path.isEmpty ? "File change" : path
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title)
                .fontWeight(.semibold)
                .foregroundStyle(theme.text)
                .accessibilityAddTraits(.isHeader)
            ForEach(details.indices, id: \.self) { index in
                Text(verbatim: details[index]).foregroundStyle(theme.secondary)
            }
        }
        .font(theme.font)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.raised)
    }
}

/// The parsed files, kept between body passes.
private final class ParsedDiff {
    struct File {
        let file: ForgeDiffParser.File
        let path: String
        let document: ForgeDiffDocument
    }

    private var text: String?
    private var files: [File] = []

    func files(in text: String) -> [File] {
        if self.text == text { return files }
        self.text = text
        files = ForgeDiffParser.parse(text).map {
            File(file: $0, path: $0.newPath ?? $0.oldPath ?? "", document: ForgeDiffDocument(file: $0))
        }
        return files
    }
}
#endif
