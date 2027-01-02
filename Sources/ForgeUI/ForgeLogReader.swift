#if canImport(SwiftUI)
import CoreTransferable
import ForgeKit
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The log of one job: sections that fold, error lines to step through, search, ranges to
/// copy, and a tail that is followed until the reader scrolls away.
///
/// The app gives the model its text and says what the job is doing. `status` is drawn above
/// the reading tools and `menu` opens the actions menu; both may be empty.
public struct ForgeLogReader<Status: View, MenuItems: View>: View {
    @ObservedObject private var model: ForgeLogModel
    private let name: String
    private let isLive: Bool
    private let failed: Bool
    private let status: Status
    private let menuItems: MenuItems
    private let copy: ((String) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @LogThemed private var theme
    @AppStorage private var wrap: Bool
    @AppStorage private var lineNumbers: Bool
    @AppStorage private var timestamps: Bool
    @AppStorage private var textSizeRaw: String
    @State private var following = true
    @State private var searchActive = false
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    @State private var matches: [Int] = []
    @State private var matchIndex = 0
    @State private var searchTask: Task<Void, Never>?
    @State private var lastMatchScan = Date.distantPast
    @State private var errorPosition = 0
    @State private var collapsedSections: Set<Int> = []
    @State private var didConfigureFailure = false
    @State private var configuredSections: Set<Int> = []
    @State private var lastFirstLineID = 0
    @State private var selecting = false
    @State private var selectionAnchor: Int?
    @State private var selectionEnd: Int?

    /// - Parameters:
    ///   - name: The job's name, used for a shared file.
    ///   - isLive: The job still writes, so the tail can be followed.
    ///   - failed: The job failed, so the reader opens on the failing section.
    ///   - settings: Where the reader's choices are kept in the app's defaults.
    ///   - copy: Replaces the plain copy to the clipboard.
    public init(model: ForgeLogModel, name: String, isLive: Bool, failed: Bool = false,
                settings: String = "forge.log", copy: ((String) -> Void)? = nil,
                @ViewBuilder status: () -> Status, @ViewBuilder menu: () -> MenuItems) {
        _model = ObservedObject(wrappedValue: model)
        self.name = name
        self.isLive = isLive
        self.failed = failed
        self.copy = copy
        self.status = status()
        menuItems = menu()
        _wrap = AppStorage(wrappedValue: false, settings + ".wrap")
        _lineNumbers = AppStorage(wrappedValue: true, settings + ".line-numbers")
        _timestamps = AppStorage(wrappedValue: true, settings + ".timestamps")
        _textSizeRaw = AppStorage(wrappedValue: LogTextSize.regular.rawValue, settings + ".text-size")
    }

    private var textSize: LogTextSize { LogTextSize(rawValue: textSizeRaw) ?? .regular }
    private var selectedRange: ClosedRange<Int>? {
        guard let anchor = selectionAnchor else { return nil }
        guard let end = selectionEnd else { return anchor...anchor }
        return min(anchor, end)...max(anchor, end)
    }
    private var selectedCount: Int {
        guard let range = selectedRange else { return 0 }
        return range.upperBound - range.lowerBound + 1
    }
    private var failingSection: ForgeLogSection? { model.document.sections.first { $0.failed } }

    public var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                status
                if searchActive { searchBar(proxy) }
                readingToolbar(proxy)
                notices
                logSurface(proxy)
            }
            .padding(.top, 4)
            .safeAreaInset(edge: .bottom, spacing: 0) { selectionBar }
            .onAppear {
                configureFailureIfNeeded(proxy)
                if following { scrollTail(proxy) }
            }
            .onChange(of: model.revision) { _ in handleRevision(proxy) }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) { actionsMenu() }
        }
        .onDisappear { searchTask?.cancel() }
    }

    @ViewBuilder
    private var notices: some View {
        let truncated = model.document.truncated
        if truncated || model.document.hasLongLines {
            VStack(alignment: .leading, spacing: 4) {
                if truncated {
                    Text("Showing the latest \(model.lineCount) lines. Earlier output left this view's tail.")
                        .foregroundStyle(theme.warning)
                }
                if model.document.hasLongLines {
                    Text("Very long lines are clipped to 8,000 characters.").foregroundStyle(theme.muted)
                }
            }
            .font(.footnote)
            .padding(.horizontal, 16)
        }
    }

    // MARK: Reading tools

    private func readingToolbar(_ proxy: ScrollViewProxy) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                LogToolButton(icon: "magnifyingglass", label: searchActive ? "Close search" : "Search log",
                              active: searchActive) {
                    if searchActive { closeSearch() } else { searchActive = true }
                }
                if model.errorCount > 0 { errorStepper(proxy) }
                LogToolButton(icon: "text.alignleft", label: wrap ? "Disable line wrapping" : "Wrap lines",
                              active: wrap) { wrap.toggle() }
                textSizeMenu()
                if isLive {
                    LogToolButton(icon: following ? "pause.fill" : "arrow.down.to.line",
                                  label: following ? "Pause following" : "Follow output",
                                  active: following) {
                        following.toggle()
                        if following { scrollTail(proxy) }
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func errorStepper(_ proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 0) {
            Button { goToError(-1, proxy: proxy) } label: {
                Image(systemName: "chevron.up").font(.system(size: 12, weight: .bold))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Previous error")
            Text(verbatim: errorPosition == 0 ? "\(model.errorCount)" : "\(errorPosition)/\(model.errorCount)")
                .font(theme.smallFont).foregroundStyle(theme.failure)
                .accessibilityLabel("\(model.errorCount) errors")
            Button { goToError(1, proxy: proxy) } label: {
                Image(systemName: "chevron.down").font(.system(size: 12, weight: .bold))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Next error")
        }
        .foregroundStyle(theme.failure)
        .background(theme.failure.opacity(0.14), in: Capsule())
        .accessibilityElement(children: .contain)
    }

    /// Text size keeps its own control: it is the one setting a reader changes while
    /// reading, so it should not be two taps deep.
    private func textSizeMenu() -> some View {
        Menu {
            Picker("Text size", selection: $textSizeRaw) {
                ForEach(LogTextSize.allCases) { size in Text(size.title).tag(size.rawValue) }
            }
        } label: {
            LogToolLabel(icon: "textformat.size", text: textSize.short)
        }
        .accessibilityLabel("Text size")
    }

    private func actionsMenu() -> some View {
        Menu {
            menuItems
            ShareLink(item: LogFile(name: name, document: model.document), preview: SharePreview(name + ".txt")) {
                Label("Share log (.txt)", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("forge.log.share")
            Divider()
            Button("Copy failing section") { copyFailingSection() }
                .disabled(failingSection == nil)
            Button("Copy log tail") { copyText(model.document.plainText, message: "Log copied") }
                .accessibilityIdentifier("forge.log.copy")
            Button("Select a range…") {
                selecting = true; selectionAnchor = nil; selectionEnd = nil; following = false
            }
            Divider()
            if model.document.hasTimestamps { Toggle("Timestamps", isOn: $timestamps) }
            Toggle("Line numbers", isOn: $lineNumbers)
            Divider()
            Button("Expand all sections") { collapsedSections.removeAll() }
            Button("Collapse successful sections") { collapseSuccessful() }
                .disabled(model.document.sections.allSatisfy(\.failed))
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 16, weight: .medium))
                .frame(minWidth: 30, minHeight: 30)
        }
        .accessibilityLabel("More log actions")
        .accessibilityIdentifier("forge.log.actions")
    }

    private func searchBar(_ proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.muted).accessibilityHidden(true)
            TextField("Search log", text: $searchText)
                .font(textSize.font)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit { stepMatch(1, proxy: proxy) }
            if !searchText.isEmpty {
                Text(verbatim: matchLabel).font(theme.smallFont).foregroundStyle(theme.muted)
                    .accessibilityLabel("\(matches.count) matches")
            }
            Button { stepMatch(-1, proxy: proxy) } label: {
                Image(systemName: "chevron.up").font(.system(size: 12, weight: .bold))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Previous match")
            Button { stepMatch(1, proxy: proxy) } label: {
                Image(systemName: "chevron.down").font(.system(size: 12, weight: .bold))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Next match")
            Button { closeSearch() } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 15))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Close search")
        }
        .foregroundStyle(theme.secondary)
        .padding(.leading, 12).padding(.trailing, 2)
        .frame(minHeight: 44)
        .background(theme.control, in: Capsule())
        .padding(.horizontal, 16)
        .onAppear { searchFocused = true }
        .onChange(of: searchText) { _ in scheduleSearch(proxy) }
    }

    private var matchLabel: String {
        if matches.isEmpty { return "none" }
        return "\(min(matchIndex + 1, matches.count))/\(matches.count)"
    }

    private func scheduleSearch(_ proxy: ScrollViewProxy) {
        searchTask?.cancel()
        let query = searchText
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            matches = []; matchIndex = 0
            return
        }
        searchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            let found = model.document.matching(query)
            guard !Task.isCancelled else { return }
            matches = found
            matchIndex = 0
            lastMatchScan = Date()
            if !found.isEmpty { reveal(found[0], proxy: proxy) }
        }
    }
    private func refreshMatches() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { matches = []; matchIndex = 0; return }
        let found = model.document.matching(query)
        matches = found
        if found.isEmpty { matchIndex = 0 }
        else if matchIndex >= found.count { matchIndex = found.count - 1 }
    }
    private func stepMatch(_ delta: Int, proxy: ScrollViewProxy) {
        guard !matches.isEmpty else { return }
        matchIndex = (matchIndex + delta + matches.count) % matches.count
        reveal(matches[matchIndex], proxy: proxy)
    }
    private func closeSearch() {
        searchTask?.cancel()
        searchActive = false; searchFocused = false
        searchText = ""; matches = []; matchIndex = 0
    }
    private func reveal(_ id: Int, proxy: ScrollViewProxy) {
        following = false
        expandSection(for: id)
        // Expanding a folded section adds rows; scroll on the next turn of the runloop
        // so the target line exists and can be measured. The leading anchor keeps the
        // start of a wrapped-off line on screen instead of centring the middle of it.
        DispatchQueue.main.async {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                proxy.scrollTo(scrollID(for: id), anchor: .leading)
            }
        }
    }
    private func expandSection(for lineID: Int) {
        guard let line = model.document.line(lineID), let index = line.section else { return }
        collapsedSections.remove(index)
    }
    private func scrollID(for lineID: Int) -> Int {
        if let line = model.document.line(lineID), let index = line.section,
           let section = model.document.section(index), section.firstLine == lineID {
            return -1 - section.id
        }
        return lineID
    }

    private func goToError(_ delta: Int, proxy: ScrollViewProxy) {
        let ids = model.document.errorLineIDs
        guard !ids.isEmpty else { return }
        if errorPosition == 0 {
            errorPosition = delta > 0 ? 1 : ids.count
        } else {
            errorPosition = ((errorPosition - 1 + delta + ids.count) % ids.count) + 1
        }
        errorPosition = min(errorPosition, ids.count)
        reveal(ids[errorPosition - 1], proxy: proxy)
    }

    // MARK: Log body

    private func logSurface(_ proxy: ScrollViewProxy) -> some View {
        Group {
            if model.lineCount == 0 {
                VStack(spacing: 4) {
                    Text(isLive ? "No log output yet" : "No log output").font(.headline).foregroundStyle(theme.text)
                    if isLive {
                        Text("Output appears here as the runner sends it.").font(.footnote).foregroundStyle(theme.muted)
                    }
                }
                    .multilineTextAlignment(.center).padding(24)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("forge.log.waiting")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let rows = makeRows()
                let axes: Axis.Set = wrap ? .vertical : [.horizontal, .vertical]
                ScrollView(axes) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in rowView(row) }
                        Color.clear.frame(height: 1).id(Int.max)
                    }
                    .padding(.vertical, 8)
                    .padding(.trailing, 12)
                    // A two-axis scroll view proposes no width, so this frame keeps its
                    // leading edge at the card's gutter however wide the lines get.
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { value in
                    if value.translation.height < -8 && following { following = false }
                })
                .onAppear { if following { scrollTail(proxy) } }
                .overlay(alignment: .bottomTrailing) {
                    // Only a live job can be followed back to its tail; on a finished
                    // job the pill would just cover the last lines.
                    if isLive && !following {
                        Button { following = true; scrollTail(proxy) } label: {
                            Label("Jump to latest", systemImage: "arrow.down.circle.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(theme.control, in: Capsule())
                                .overlay(Capsule().strokeBorder(theme.line, lineWidth: 0.5))
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.accent)
                        .padding(12)
                        .accessibilityLabel("Jump to latest output")
                    }
                }
            }
        }
        .background(theme.page, in: RoundedRectangle(cornerRadius: theme.cornerRadius, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: theme.cornerRadius, style: .continuous)
            .strokeBorder(theme.line, lineWidth: 0.5))
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func makeRows() -> [LogRow] {
        var rows: [LogRow] = []
        rows.reserveCapacity(model.document.lines.count + model.document.sections.count)
        var current: Int?
        for line in model.document.lines {
            if let index = line.section, index != current, model.document.section(index) != nil {
                current = index
                rows.append(.section(index))
            }
            if let index = line.section, let section = model.document.section(index) {
                if section.firstLine == line.id { continue }
                if collapsedSections.contains(index) { continue }
            }
            rows.append(.line(line.id))
        }
        if let trailing = model.document.trailing,
           !(trailing.section.map { collapsedSections.contains($0) } ?? false) {
            rows.append(.line(trailing.id))
        }
        return rows
    }

    @ViewBuilder
    private func rowView(_ row: LogRow) -> some View {
        switch row {
        case .section(let index):
            if let section = model.document.section(index) {
                LogSectionHeader(section: section, collapsed: collapsedSections.contains(index), textSize: textSize) {
                    toggleSection(index, lineCount: section.lineCount)
                }
                .id(row.id)
            }
        case .line(let id):
            if let line = model.document.line(id) {
                LogLineRow(line: line, textSize: textSize, showNumbers: lineNumbers,
                           showTimestamp: timestamps, wrap: wrap,
                           selected: selecting && isSelected(id), selecting: selecting,
                           query: searchText, highlighted: matches.contains(id),
                           currentMatch: matches.indices.contains(matchIndex) && matches[matchIndex] == id)
                    .id(row.id)
                    .modifier(LogTapAction(enabled: selecting) { tapLine(id) })
                    .contextMenu { lineMenu(line) }
            }
        }
    }

    private func toggleSection(_ index: Int, lineCount: Int) {
        following = false
        let collapse = !collapsedSections.contains(index)
        // A very large section swaps its rows for one header; animating that many rows
        // would drop frames, so it changes immediately.
        if lineCount > 2_000 {
            if collapse { collapsedSections.insert(index) } else { collapsedSections.remove(index) }
        } else {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                if collapse { collapsedSections.insert(index) } else { collapsedSections.remove(index) }
            }
        }
    }

    private func isSelected(_ id: Int) -> Bool { selectedRange?.contains(id) ?? false }

    private func tapLine(_ id: Int) {
        guard selecting else { return }
        if selectionAnchor == nil {
            selectionAnchor = id; selectionEnd = nil
        } else if selectionEnd == nil {
            selectionEnd = id
        } else {
            selectionAnchor = id; selectionEnd = nil
        }
    }

    @ViewBuilder
    private var selectionBar: some View {
        if selecting {
            HStack(spacing: 12) {
                Text(verbatim: selectionHint).font(.footnote).foregroundStyle(theme.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Copy") { copySelection() }
                    .font(.subheadline.weight(.semibold)).buttonStyle(.borderless)
                    .frame(minHeight: 44).disabled(selectedCount == 0)
                Button("Done") { selecting = false; selectionAnchor = nil; selectionEnd = nil }
                    .font(.subheadline.weight(.semibold)).buttonStyle(.borderless)
                    .frame(minHeight: 44)
            }
            .padding(.horizontal, 16)
            .background(theme.control)
            .overlay(alignment: .top) { Rectangle().fill(theme.line).frame(height: 0.5) }
        }
    }
    private var selectionHint: String {
        if selectionAnchor == nil { return "Tap the first line" }
        if selectionEnd == nil { return "Tap the last line" }
        return "\(selectedCount) line" + (selectedCount == 1 ? "" : "s") + " selected"
    }
    private func copySelection() {
        guard let range = selectedRange else { return }
        let text = range.compactMap { model.document.line($0)?.text }.joined(separator: "\n")
        guard !text.isEmpty else { return }
        copyText(text, message: "\(selectedCount) lines copied")
    }

    // MARK: Menus and copies

    @ViewBuilder
    private func lineMenu(_ line: ForgeLogLine) -> some View {
        Button { copyText(line.text, message: "Line copied") } label: {
            Label("Copy line", systemImage: "doc.on.doc")
        }
        Button {
            selecting = true
            selectionAnchor = line.id
            selectionEnd = nil
            following = false
            LogPlatform.announce("Select the last line")
        } label: {
            Label("Select from here", systemImage: "checkmark.circle")
        }
        if let section = line.section.flatMap({ model.document.section($0) }) {
            Button { copyText(model.document.text(in: section), message: "Section copied") } label: {
                Label("Copy section", systemImage: "square.on.square")
            }
        }
    }
    private func copyText(_ text: String, message: String) {
        if let copy { copy(text) } else { LogPlatform.copy(text) }
        LogPlatform.announce(message)
    }
    private func copyFailingSection() {
        guard let section = failingSection else { return }
        copyText(model.document.text(in: section), message: "Failing section copied")
    }
    private func collapseSuccessful() {
        collapsedSections = Set(model.document.sections.filter { !$0.failed }.map(\.id))
    }

    // MARK: Following and failures

    private func handleRevision(_ proxy: ScrollViewProxy) {
        if model.lineCount == 0 || model.document.firstLineID != lastFirstLineID {
            // Section ids are renumbered when the tail drops; stale folds would hide
            // the wrong sections, so start the fold state over.
            lastFirstLineID = model.document.firstLineID
            collapsedSections.removeAll(); configuredSections.removeAll(); didConfigureFailure = false
        }
        if !searchText.isEmpty, Date().timeIntervalSince(lastMatchScan) > 0.5 {
            lastMatchScan = Date()
            refreshMatches()
        }
        if errorPosition > model.errorCount { errorPosition = model.errorCount }
        configureFailureIfNeeded(proxy)
        if following { scrollTail(proxy) }
    }
    private func scrollTail(_ proxy: ScrollViewProxy) {
        // A leading-bottom anchor, never `.bottom`: in a two-axis scroll view the
        // centred anchor scrolls horizontally too, and every line started a couple of
        // characters left of the card's gutter.
        proxy.scrollTo(Int.max, anchor: .bottomLeading)
    }
    /// On a failed job the useful part is the failing section: keep every successful
    /// section folded and put the failure under the reader's eyes once. Sections that
    /// arrive later still start folded, without overriding a fold the reader changed.
    private func configureFailureIfNeeded(_ proxy: ScrollViewProxy) {
        guard failed, model.document.hasSections else { return }
        let sections = model.document.sections
        let failed = sections.filter(\.failed)
        if !didConfigureFailure {
            guard let first = failed.first else { return }
            didConfigureFailure = true
            collapsedSections = Set(sections.filter { !$0.failed }.map(\.id))
            configuredSections = Set(sections.map(\.id))
            following = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                proxy.scrollTo(-1 - first.id, anchor: .topLeading)
            }
            return
        }
        for section in sections where !configuredSections.contains(section.id) {
            configuredSections.insert(section.id)
            if section.failed { collapsedSections.remove(section.id) }
            else { collapsedSections.insert(section.id) }
        }
    }
}

private enum LogRow: Identifiable {
    case section(Int)
    case line(Int)
    /// Lines stay positive; a section header gets a negative id so both fit one ForEach.
    var id: Int {
        switch self {
        case .section(let index): return -1 - index
        case .line(let id): return id
        }
    }
}

/// One log line: gutters, styled runs, search highlight, the quiet error bar.
private struct LogLineRow: View {
    let line: ForgeLogLine
    let textSize: LogTextSize
    let showNumbers: Bool
    let showTimestamp: Bool
    let wrap: Bool
    let selected: Bool
    let selecting: Bool
    let query: String
    let highlighted: Bool
    let currentMatch: Bool
    @LogThemed private var theme

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            if selecting {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(selected ? theme.accent : theme.muted)
                    .frame(width: 18, alignment: .center).padding(.top, 1)
                    .accessibilityHidden(true)
            }
            if showNumbers {
                Text(verbatim: String(line.id + 1))
                    .font(.system(textSize.numberSize, design: .monospaced))
                    .foregroundStyle(theme.muted)
                    .frame(minWidth: 30, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            if showTimestamp, let timestamp = line.timestamp {
                Text(verbatim: timestamp)
                    .font(textSize.font).foregroundStyle(theme.muted)
                    .accessibilityLabel("At \(timestamp)")
            }
            text
                .font(textSize.font)
                .modifier(LogTextSelectability(enabled: !selecting))
                .fixedSize(horizontal: !wrap, vertical: false)
                .frame(maxWidth: wrap ? .infinity : nil, alignment: .leading)
        }
        // The gutter is inside the card: a line's first character sits 12 points in,
        // whether or not the log scrolls horizontally.
        .padding(.horizontal, 12)
        .padding(.vertical, 1)
        .frame(minHeight: selecting ? CGFloat(44) : nil, alignment: .top)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background)
        .overlay(alignment: .leading) {
            if line.isError { Rectangle().fill(theme.failure.opacity(0.7)).frame(width: 2) }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(.isStaticText)
    }

    private var text: Text {
        let clipped = line.text.count > 8000 ? String(line.text.prefix(8000)) : line.text
        guard !line.runs.isEmpty || highlighted else {
            return Text(verbatim: clipped.isEmpty ? " " : clipped)
        }
        var attributed = AttributedString()
        if line.runs.isEmpty {
            attributed += AttributedString(clipped.isEmpty ? " " : clipped)
        } else {
            var remaining = 8000
            for run in line.runs {
                guard remaining > 0 else { break }
                let value = run.text.count > remaining ? String(run.text.prefix(remaining)) : run.text
                remaining -= value.count
                var part = AttributedString(value)
                part.font = run.style.contains(.bold) ? textSize.font.weight(.semibold) : textSize.font
                let color = theme.color(run.color)
                // Dim text keeps its own hue when the log coloured it; plain dim text
                // steps down to the muted token rather than fading a status colour
                // below a readable contrast.
                part.foregroundColor = run.style.contains(.dim) && run.color == .defaultText ? theme.muted : color
                if run.style.contains(.underline) { part.underlineStyle = Text.LineStyle.single }
                attributed += part
            }
            if attributed.characters.isEmpty { attributed += AttributedString(" ") }
        }
        if highlighted { highlight(&attributed, plain: clipped) }
        return Text(attributed)
    }

    private func highlight(_ attributed: inout AttributedString, plain: String) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard highlighted, !needle.isEmpty, !plain.isEmpty else { return }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var start = plain.startIndex
        while let range = plain.range(of: needle, options: options, range: start..<plain.endIndex) {
            let lower = plain.distance(from: plain.startIndex, to: range.lowerBound)
            let length = plain.distance(from: range.lowerBound, to: range.upperBound)
            let characters = attributed.characters
            if let aStart = characters.index(attributed.startIndex, offsetBy: lower, limitedBy: attributed.endIndex),
               let aEnd = characters.index(aStart, offsetBy: length, limitedBy: attributed.endIndex) {
                attributed[aStart..<aEnd].backgroundColor = theme.text.opacity(0.14)
            }
            start = range.upperBound
        }
    }

    private var background: Color {
        if currentMatch { return theme.accent.opacity(0.14) }
        if line.isError { return theme.failure.opacity(0.07) }
        if selected { return theme.accent.opacity(0.12) }
        return .clear
    }
    private var accessibilityText: String {
        var parts: [String] = []
        if showTimestamp, let timestamp = line.timestamp { parts.append(timestamp) }
        parts.append(line.text.isEmpty ? "blank line" : line.text)
        if line.isError { parts.append("error") }
        return parts.joined(separator: ", ")
    }
}

/// A section header stands in for its marker line: command, duration, failure mark and
/// the collapsed line count. Tapping the 44-point row folds the section.
private struct LogSectionHeader: View {
    let section: ForgeLogSection
    let collapsed: Bool
    let textSize: LogTextSize
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @LogThemed private var theme

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .bold))
                    .rotationEffect(.degrees(collapsed ? -90 : 0))
                    .foregroundStyle(theme.muted)
                    .frame(width: 14)
                if section.failed {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.failure).frame(width: 16)
                } else {
                    Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.accent).frame(width: 16)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: section.title)
                        .font(textSize.font.weight(.semibold))
                        .foregroundStyle(section.failed ? theme.failure : theme.text)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                    metadata
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(section.failed ? theme.failure.opacity(0.08) : theme.control)
        .overlay(alignment: .leading) {
            Rectangle().fill(section.failed ? theme.failure : theme.line).frame(width: 2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
        .accessibilityHint(collapsed ? "Double-tap to expand" : "Double-tap to collapse")
        .accessibilityAddTraits([.isHeader, .isButton])
    }

    /// "COMMAND · 7s · 4 lines": the kind label and the counts keep the leading edge and
    /// the duration sits hard right, so the line is one row that never breaks apart.
    private var metadata: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: section.kind.label)
                .font(.caption2.weight(.semibold)).tracking(0.8)
                .foregroundStyle(theme.muted)
                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            if section.errorCount > 0 {
                Text(verbatim: "\(section.errorCount) error" + (section.errorCount == 1 ? "" : "s"))
                    .font(theme.smallFont).foregroundStyle(theme.failure)
                    .lineLimit(1).layoutPriority(1)
            }
            if collapsed {
                Text(verbatim: "\(section.lineCount) line" + (section.lineCount == 1 ? "" : "s"))
                    .font(theme.smallFont).foregroundStyle(theme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let duration = section.duration {
                Text(verbatim: ForgeLogDuration.text(duration))
                    .font(theme.smallFont).foregroundStyle(theme.muted)
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }
        }
    }

    private var icon: String {
        switch section.kind {
        case .command: return "terminal"
        case .step: return "square.stack.3d.up"
        case .script: return "arrow.uturn.backward"
        case .workspace: return "shippingbox"
        }
    }
    private var accessibilityLabel: String {
        var parts = [section.kind.label, section.title]
        if section.failed { parts.append("failed") }
        if section.errorCount > 0 { parts.append("\(section.errorCount) errors") }
        if let duration = section.duration { parts.append(ForgeLogDuration.text(duration)) }
        return parts.joined(separator: ", ")
    }
}

private extension ForgeLogSection.Kind {
    var label: String {
        switch self {
        case .command: return "COMMAND"
        case .step: return "STEP"
        case .script: return "SCRIPT"
        case .workspace: return "WORKSPACE"
        }
    }
}

private enum LogTextSize: String, CaseIterable, Identifiable {
    case small, regular, large, extraLarge
    var id: String { rawValue }
    var title: String {
        switch self {
        case .small: return "Small"
        case .regular: return "Regular"
        case .large: return "Large"
        case .extraLarge: return "Extra large"
        }
    }
    var short: String {
        switch self {
        case .small: return "S"
        case .regular: return "M"
        case .large: return "L"
        case .extraLarge: return "XL"
        }
    }
    var font: Font {
        switch self {
        case .small: return .system(.caption2, design: .monospaced)
        case .regular: return .system(.caption, design: .monospaced)
        case .large: return .system(.footnote, design: .monospaced)
        case .extraLarge: return .system(.subheadline, design: .monospaced)
        }
    }
    /// The gutter stays a step lighter than the line so it cannot compete with the text.
    var numberSize: Font.TextStyle {
        switch self {
        case .small, .regular: return .caption2
        case .large: return .caption
        case .extraLarge: return .footnote
        }
    }
}

private struct LogToolLabel: View {
    @LogThemed private var theme
    let icon: String
    var text: String? = nil
    var active = false
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 13, weight: .semibold))
            if let text { Text(verbatim: text).font(theme.smallFont.weight(.semibold)) }
        }
        .foregroundStyle(active ? theme.accent : theme.secondary)
        .padding(.horizontal, 9)
        .frame(minWidth: 44, minHeight: 32)
        .background(active ? theme.accent.opacity(0.14) : theme.control, in: Capsule())
        .padding(.vertical, 6)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

private struct LogToolButton: View {
    let icon: String
    let label: String
    var text: String? = nil
    var active = false
    let action: () -> Void
    var body: some View {
        Button(action: action) { LogToolLabel(icon: icon, text: text, active: active) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct LogTextSelectability: ViewModifier {
    let enabled: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.textSelection(.enabled) } else { content.textSelection(.disabled) }
    }
}

/// Taps only become selection taps in range mode, so normal reading keeps the text
/// selection behaviour and the row's own context menu.
private struct LogTapAction: ViewModifier {
    let enabled: Bool
    let action: () -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.onTapGesture(perform: action) } else { content }
    }
}

/// Shares the current tail as a real `.txt` file, not a text snippet. The document is
/// read on the main actor when the share sheet exports.
private struct LogFile: Transferable, Sendable {
    let name: String
    let document: ForgeLogDocument

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { file in
            let text = await MainActor.run { file.document.plainText }
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("log-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let url = folder.appendingPathComponent(ForgeLogFileName.name(for: file.name))
            try text.write(to: url, atomically: true, encoding: .utf8)
            return SentTransferredFile(url)
        }
    }
}

private enum LogPlatform {
    static func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    @MainActor static func announce(_ message: String) {
        #if canImport(UIKit)
        UIAccessibility.post(notification: .announcement, argument: message)
        #endif
    }
}
#endif
