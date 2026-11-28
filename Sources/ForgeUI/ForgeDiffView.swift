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
        let title: String
        if let old = file.oldPath, old != path {
            title = "\(old) → \(path)"
        } else {
            title = path.isEmpty ? "File change" : path
        }
        return VStack(alignment: .leading, spacing: 0) {
            label(title, color: theme.text, bold: true)
                .accessibilityAddTraits(.isHeader)
            if file.isBinary {
                label("Binary file", color: theme.secondaryText)
            } else if file.hunks.isEmpty {
                ForEach(file.metadata.indices, id: \.self) { index in
                    label(file.metadata[index], color: theme.secondaryText)
                }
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
