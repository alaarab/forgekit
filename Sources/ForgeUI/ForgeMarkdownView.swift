#if canImport(SwiftUI)
import Foundation
import SwiftUI

/// Renders Markdown blocks and uses the surrounding SwiftUI openURL action for links.
public struct ForgeMarkdownView: View {
    private let blocks: [Block]

    @Environment(\.forgeUITheme) private var theme
    @Environment(\.colorScheme) private var scheme

    public init(markdown: String) {
        blocks = Self.parse(markdown)
    }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(blocks.indices, id: \.self) { index in
                    blockView(blocks[index])
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .textSelection(.enabled)
        }
    }

    private func blockView(_ block: Block) -> some View {
        HStack(alignment: .top, spacing: 8) {
            if let marker = block.listMarker {
                Text(verbatim: marker)
                    .font(theme.bodyFont.font())
                    .foregroundStyle(theme.secondaryText.resolve(scheme))
            }
            contents(block)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, block.quoteDepth > 0 ? 12 : 0)
        .overlay(alignment: .leading) {
            if block.quoteDepth > 0 {
                Rectangle()
                    .fill(theme.divider.resolve(scheme))
                    .frame(width: 3)
                    .accessibilityHidden(true)
            }
        }
        .padding(.leading, CGFloat(max(0, block.listDepth - 1) + max(0, block.quoteDepth - 1)) * 16)
    }

    @ViewBuilder
    private func contents(_ block: Block) -> some View {
        switch block.kind {
        case .header(let level):
            let size = max(theme.bodyFont.size, theme.headingFont.size - Double(max(0, level - 1)) * 2)
            Text(block.text)
                .font(ForgeUIFont(size: size, weight: theme.headingFont.weight).font())
                .foregroundStyle(theme.text.resolve(scheme))
                .accessibilityAddTraits(.isHeader)
        case .codeBlock:
            if let code = block.code {
                ScrollView(.horizontal) {
                    ForgeCodeRows(lines: code.lines, language: code.language)
                }
                .background(theme.surface.resolve(scheme))
            }
        case .thematicBreak:
            Rectangle().fill(theme.divider.resolve(scheme)).frame(height: 1)
        default:
            Text(block.text)
                .font(theme.bodyFont.font())
                .foregroundStyle(theme.text.resolve(scheme))
        }
    }

    private struct Block {
        let identity: Int?
        let kind: PresentationIntent.Kind
        var text = AttributedString()
        var listMarker: String?
        var listDepth = 0
        var quoteDepth = 0
        var code: (lines: ForgeLogLines, language: ForgeSyntaxHighlighter.Language)?
    }

    private static func parse(_ markdown: String) -> [Block] {
        guard let attributed = try? AttributedString(markdown: markdown) else {
            return [Block(identity: nil, kind: .paragraph, text: AttributedString(markdown))]
        }
        var blocks: [Block] = []
        var seenItems: Set<Int> = []
        for run in attributed.runs {
            let components = run.presentationIntent?.components ?? []
            let intent = components.first
            if blocks.isEmpty || blocks.last?.identity != intent?.identity {
                var block = Block(identity: intent?.identity, kind: intent?.kind ?? .paragraph)
                var item: (identity: Int, ordinal: Int)?
                for component in components {
                    switch component.kind {
                    case .blockQuote: block.quoteDepth += 1
                    case .listItem(let ordinal) where item == nil:
                        item = (component.identity, ordinal)
                    case .orderedList, .unorderedList:
                        block.listDepth += 1
                        if let current = item {
                            if seenItems.insert(current.identity).inserted {
                                block.listMarker = component.kind == .orderedList ? "\(current.ordinal)." : "•"
                            }
                            item = nil
                        }
                    default: break
                    }
                }
                blocks.append(block)
            }
            var span = AttributedString(attributed[run.range])
            span.presentationIntent = nil
            blocks[blocks.count - 1].text.append(span)
        }
        for index in blocks.indices {
            if case .codeBlock(let hint) = blocks[index].kind {
                blocks[index].code = (ForgeLogLines(String(blocks[index].text.characters)),
                                      .init(fence: hint ?? ""))
                blocks[index].text = AttributedString()
            }
        }
        return blocks
    }
}
#endif
