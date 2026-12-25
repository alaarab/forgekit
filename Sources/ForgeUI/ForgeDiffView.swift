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

/// A unified pull request diff with old and new line numbers.
public struct ForgeDiffView: View {
    private let files: [ForgeDiffParser.File]

    @Environment(\.forgeUITheme) private var theme
    @Environment(\.colorScheme) private var scheme

    public init(diff: ForgePullDiff) {
        files = ForgeDiffParser.parse(diff)
    }

    public var body: some View {
        GeometryReader { viewport in
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(files.indices, id: \.self) { index in
                        let file = files[index]
                        let path = file.newPath ?? file.oldPath ?? ""
                        let language = ForgeSyntaxHighlighter.Language(path: path)
                        let gutterWidth = gutterWidth(for: file)
                        fileHeader(file, path: path)
                            .frame(minWidth: viewport.size.width, alignment: .leading)
                            .background(theme.surface.resolve(scheme))
                        ForEach(file.hunks.indices, id: \.self) { index in
                            let hunk = file.hunks[index]
                            label(hunk.header, color: theme.secondaryText)
                                .frame(minWidth: viewport.size.width, alignment: .leading)
                                .background(theme.surface.resolve(scheme))
                            ForEach(hunk.lines.indices, id: \.self) { index in
                                row(hunk.lines[index], language: language, gutterWidth: gutterWidth,
                                    minimumWidth: viewport.size.width)
                            }
                        }
                    }
                }
                .textSelection(.enabled)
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
        return VStack(alignment: .leading, spacing: 0) {
            label(title, color: theme.text, bold: true)
                .accessibilityAddTraits(.isHeader)
            ForEach(details.indices, id: \.self) { index in
                label(details[index], color: theme.secondaryText)
            }
        }
        .padding(.vertical, 4)
    }

    private func label(_ text: String, color: ForgeUIColor, bold: Bool = false) -> some View {
        Text(verbatim: text)
            .font(theme.codeFont.font(monospaced: true, bold: bold))
            .foregroundStyle(color.resolve(scheme))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func gutterWidth(for file: ForgeDiffParser.File) -> CGFloat {
        let last = file.hunks.reduce(0) {
            max($0, $1.oldStart + $1.oldCount, $1.newStart + $1.newCount)
        }
        return max(2, CGFloat(String(last).count)) * theme.codeFont.size * 0.65 + 12
    }

    private func row(_ line: ForgeDiffParser.Line, language: ForgeSyntaxHighlighter.Language,
                     gutterWidth: CGFloat, minimumWidth: CGFloat) -> some View {
        let marker = line.kind == .add ? "+" : line.kind == .delete ? "−" : " "
        let gutter = line.kind == .add ? theme.additionGutter : line.kind == .delete ? theme.deletionGutter : nil
        let fill = line.kind == .add ? theme.additionBackground : line.kind == .delete ? theme.deletionBackground : nil
        return HStack(spacing: 0) {
            HStack(spacing: 0) {
                number(line.oldNumber, width: gutterWidth)
                number(line.newNumber, width: gutterWidth)
            }
            .background(gutter?.resolve(scheme) ?? .clear)
            Text(verbatim: marker)
                .foregroundStyle(theme.secondaryText.resolve(scheme))
                .font(theme.codeFont.font(monospaced: true))
                .padding(.horizontal, 5)
            ForgeCodeLine(text: line.text, language: line.kind == .meta ? .plain : language)
                .padding(.trailing, 8)
            Spacer(minLength: 0)
        }
        .frame(minWidth: minimumWidth, alignment: .leading)
        .background(fill?.resolve(scheme) ?? .clear)
    }

    private func number(_ value: Int?, width: CGFloat) -> some View {
        Text(verbatim: value.map(String.init) ?? " ")
            .font(theme.codeFont.font(monospaced: true))
            .foregroundStyle(theme.secondaryText.resolve(scheme))
            .padding(.trailing, 5)
            .frame(width: width, alignment: .trailing)
    }
}
#endif
