#if canImport(SwiftUI)
import SwiftUI

/// A scrollable, syntax-highlighted source file.
public struct ForgeCodeView: View {
    private let lines: ForgeLogLines
    private let language: ForgeSyntaxHighlighter.Language

    public init(text: String, language: ForgeSyntaxHighlighter.Language) {
        self.lines = ForgeLogLines(text)
        self.language = language
    }

    public var body: some View {
        ScrollView([.horizontal, .vertical]) {
            ForgeCodeRows(lines: lines, language: language)
        }
    }
}

struct ForgeCodeRows: View {
    let lines: ForgeLogLines
    let language: ForgeSyntaxHighlighter.Language

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(0..<lines.count, id: \.self) { index in
                ForgeCodeLine(text: String(lines[index]), language: language)
                    .padding(.horizontal, 8)
            }
        }
        .padding(.vertical, 6)
        .textSelection(.enabled)
    }
}

struct ForgeCodeLine: View {
    let text: String
    let language: ForgeSyntaxHighlighter.Language

    @ScaledForgeTheme private var theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text(highlighted)
            .font(theme.codeFont.font(monospaced: true))
            .fixedSize(horizontal: true, vertical: false)
    }

    private var highlighted: AttributedString {
        if text.isEmpty { return AttributedString(" ") }
        return ForgeSyntaxHighlighter.attributed(text, language: language, theme: theme, scheme: scheme)
    }
}

extension ForgeSyntaxHighlighter {
    static func attributed(_ line: String, language: Language, theme: ForgeUITheme,
                           scheme: ColorScheme) -> AttributedString {
        var output = AttributedString()
        for token in highlight(line, language: language) {
            var span = AttributedString(token.text)
            span.foregroundColor = (theme.tokenColors[token.kind] ?? theme.text).resolve(scheme)
            output.append(span)
        }
        return output
    }
}
#endif
