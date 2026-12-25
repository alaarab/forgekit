#if canImport(SwiftUI)
import ForgeKit
import SwiftUI

/// A scrollable job log with terminal styles and collapsible groups.
public struct ForgeLogView: View {
    private let lines: ForgeLogLines

    public init(text: String) {
        lines = ForgeLogLines(text)
    }

    public var body: some View {
        ForgeLogContent(count: lines.count, groups: lines.groups, runs: lines.styledRuns)
    }
}

/// A job log that appends chunks while the view is visible and follows the
/// tail whenever the viewer is already at the bottom.
public struct ForgeLiveLogView: View {
    private let source: ForgeLogSource?
    private let maxBytes: Int
    private let events: @Sendable () -> AsyncThrowingStream<ForgeLogEvent, Error>

    public init(forge: any Forge, job: ForgeJob) {
        self.init(forge: forge, job: job, maxBytes: ForgeLogTrim.defaultLimit)
    }

    public init(forge: any Forge, job: ForgeJob, maxBytes: Int) {
        self.maxBytes = maxBytes
        source = ForgeLogSource(forge: forge, job: job)
        events = { forge.liveLog(of: job) }
    }

    /// Opens a fresh stream each time the view starts collecting events.
    public init(events: @escaping @Sendable () -> AsyncThrowingStream<ForgeLogEvent, Error>) {
        self.init(maxBytes: ForgeLogTrim.defaultLimit, events: events)
    }

    public init(maxBytes: Int, events: @escaping @Sendable () -> AsyncThrowingStream<ForgeLogEvent, Error>) {
        self.maxBytes = maxBytes
        source = nil
        self.events = events
    }

    public var body: some View {
        LiveLogCollection(events: events, maxBytes: maxBytes)
            .id(maxBytes)
            .id(source)
    }
}

private struct LiveLogCollection: View {
    let events: @Sendable () -> AsyncThrowingStream<ForgeLogEvent, Error>
    let maxBytes: Int
    @StateObject private var log = LiveLog()
    @State private var nearTail = true

    var body: some View {
        VStack(spacing: 0) {
            ForgeLogContent(count: log.count, groups: log.groups, runs: log.runs,
                            trims: log.trims, tailRequest: log.tailRequest, onNearTailChanged: { nearTail = $0 })
            if let error = log.error {
                Text(verbatim: error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
        }
        .task {
            await collect()
        }
    }

    @MainActor
    private func collect() async {
        nearTail = true
        log.reset()
        do {
            for try await event in events() {
                try Task.checkCancellation()
                switch event {
                case .text(let chunk): log.append(chunk, following: nearTail, maxBytes: maxBytes)
                case .finished: return
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            // The previous account's output must not stay on screen.
            if error as? ForgeError == .notSignedIn { log.reset() }
            log.error = error.localizedDescription
        }
    }
}

private final class LiveLog: ObservableObject {
    private var lines = ForgeLogLines()
    @Published var error: String?
    private(set) var tailRequest = 0
    private(set) var trims = 0

    var count: Int { lines.count }
    var groups: [ForgeLogLines.Section] { lines.groups }

    func runs(at line: Int) -> [ForgeANSIParser.Run] {
        // SwiftUI can keep an old row alive while replacing the stream.
        guard (0..<lines.count).contains(line) else { return [] }
        return lines.styledRuns(at: line)
    }

    func reset() {
        tailRequest += 1
        lines = ForgeLogLines()
        trims = 0
        error = nil
    }

    func append(_ chunk: String, following: Bool, maxBytes: Int) {
        guard !chunk.isEmpty else { return }
        objectWillChange.send()
        if following || lines.count == 0 { tailRequest += 1 }
        if lines.append(chunk, retainingLastBytes: maxBytes) { trims += 1 }
    }
}

private struct ForgeLogContent: View {
    let count: Int
    let groups: [ForgeLogLines.Section]
    let runs: (Int) -> [ForgeANSIParser.Run]
    var trims = 0
    var tailRequest: Int?
    var onNearTailChanged: ((Bool) -> Void)?

    @ScaledForgeTheme private var theme
    @Environment(\.colorScheme) private var scheme
    @State private var collapsed: Set<Int> = []
    @State private var atBottom = true

    private enum Anchor: Hashable { case bottom, viewport }

    var body: some View {
        let headers = Dictionary(uniqueKeysWithValues: groups.map { ($0.startLine, $0) })
        let visible = VisibleLogLines(count: count, groups: groups, collapsed: collapsed)
        return GeometryReader { viewport in
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if trims > 0 {
                            Text("… earlier output trimmed")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(visible, id: \.self) { line in
                            if let group = headers[line] {
                                groupHeader(group)
                            } else {
                                logLine(runs(line))
                            }
                        }
                        Color.clear.frame(height: 1)
                            .background {
                                if tailRequest != nil {
                                    GeometryReader { bottom in
                                        Color.clear.preference(
                                            key: TailPosition.self,
                                            value: bottom.frame(in: .named(Anchor.viewport)).maxY
                                        )
                                    }
                                }
                            }
                            .id(Anchor.bottom)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .coordinateSpace(name: Anchor.viewport)
                .onChange(of: trims) { _ in collapsed.removeAll() }
                .onChange(of: tailRequest) { _ in
                    scroll.scrollTo(Anchor.bottom, anchor: .bottom)
                }
                .onPreferenceChange(TailPosition.self) { position in
                    let near = count == 0 || position.map { $0 <= viewport.size.height + 24 } == true
                    atBottom = near
                    onNearTailChanged?(near)
                }
                .overlay(alignment: .bottomTrailing) {
                    if tailRequest != nil, !atBottom {
                        Button {
                            atBottom = true
                            onNearTailChanged?(true)
                            scroll.scrollTo(Anchor.bottom, anchor: .bottom)
                        } label: {
                            Label("Jump to bottom", systemImage: "arrow.down")
                        }
                        .buttonStyle(.borderedProminent)
                        .padding(8)
                    }
                }
            }
        }
    }

    private func groupHeader(_ group: ForgeLogLines.Section) -> some View {
        let isCollapsed = collapsed.contains(group.startLine)
        return Button {
            if isCollapsed {
                collapsed.remove(group.startLine)
            } else {
                collapsed.insert(group.startLine)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .accessibilityHidden(true)
                Text(verbatim: group.title.isEmpty ? "Log group" : group.title)
            }
            .font(theme.codeFont.font(monospaced: true, bold: true))
            .foregroundStyle(theme.text.resolve(scheme))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(theme.surface.resolve(scheme))
        .accessibilityValue(isCollapsed ? Text("Collapsed") : Text("Expanded"))
    }

    private func logLine(_ runs: [ForgeANSIParser.Run]) -> some View {
        var text = AttributedString()
        for run in runs {
            var span = AttributedString(run.text)
            let style = run.style
            let foreground = style.foreground.map { theme.color(for: $0) } ?? theme.text
            span.foregroundColor = foreground.resolve(scheme).opacity(style.dim ? 0.65 : 1)
            if let background = style.background {
                span.backgroundColor = theme.color(for: background).resolve(scheme)
            }
            span.font = theme.codeFont.font(monospaced: true, bold: style.bold, italic: style.italic)
            if style.underline { span.underlineStyle = .single }
            text.append(span)
        }
        return Text(text.characters.isEmpty ? AttributedString(" ") : text)
            .font(theme.codeFont.font(monospaced: true))
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }
}

private struct TailPosition: PreferenceKey {
    static let defaultValue: CGFloat? = nil

    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        value = nextValue() ?? value
    }
}

// Store visible ranges so collapsing a group does not visit every line in it.
private struct VisibleLogLines: RandomAccessCollection {
    private struct Span {
        let rows: Range<Int>
        let endIndex: Int
    }

    private let spans: [Span]
    let startIndex = 0
    let endIndex: Int

    init(count: Int, groups: [ForgeLogLines.Section], collapsed: Set<Int>) {
        let hidden = groups.compactMap { group -> Range<Int>? in
            if collapsed.contains(group.startLine) {
                return (group.startLine + 1)..<(group.endLine.map { $0 + 1 } ?? count)
            }
            return group.endLine.map { $0..<($0 + 1) }
        }.sorted { $0.lowerBound < $1.lowerBound }

        var spans: [Span] = []
        var next = 0
        var visible = 0
        for range in hidden {
            if next < range.lowerBound {
                visible += range.lowerBound - next
                spans.append(Span(rows: next..<range.lowerBound, endIndex: visible))
            }
            next = Swift.max(next, range.upperBound)
        }
        if next < count {
            visible += count - next
            spans.append(Span(rows: next..<count, endIndex: visible))
        }
        self.spans = spans
        endIndex = visible
    }

    subscript(index: Int) -> Int {
        var low = 0
        var high = spans.count
        while low < high {
            let middle = low + (high - low) / 2
            if spans[middle].endIndex <= index {
                low = middle + 1
            } else {
                high = middle
            }
        }
        let span = spans[low]
        return span.rows.upperBound - (span.endIndex - index)
    }
}
#endif
