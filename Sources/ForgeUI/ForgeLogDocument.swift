import Foundation

/// The sixteen ANSI foreground roles plus the terminal default. A `ForgeLogTheme` gives
/// each role a colour, so red stays readable on every page instead of being xterm's red.
public enum ForgeLogColor: String, Equatable, Sendable {
    case defaultText
    case black, red, green, yellow, blue, magenta, cyan, white
    case brightBlack, brightRed, brightGreen, brightYellow, brightBlue, brightMagenta, brightCyan, brightWhite
}

/// The emphasis SGR codes a CI log actually uses. Colour is separate.
public struct ForgeLogStyle: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let bold = ForgeLogStyle(rawValue: 1)
    public static let dim = ForgeLogStyle(rawValue: 2)
    public static let underline = ForgeLogStyle(rawValue: 4)
}

/// One stretch of a line in a single style. Lines without escapes keep an empty run
/// list, so the common case costs one string and no attributed text.
public struct ForgeLogRun: Equatable, Sendable {
    public let text: String
    public let color: ForgeLogColor
    public let style: ForgeLogStyle
    public init(text: String, color: ForgeLogColor = .defaultText, style: ForgeLogStyle = []) {
        self.text = text; self.color = color; self.style = style
    }
}

public struct ForgeLogLine: Identifiable, Equatable, Sendable {
    public let id: Int
    public let text: String
    /// Styled spans. Empty means the line draws in the default text colour.
    public let runs: [ForgeLogRun]
    /// The clock the runner printed before the text, without its brackets.
    public let timestamp: String?
    public let timestampSeconds: TimeInterval?
    public let isError: Bool
    /// The section the line belongs to; nil before the first marker.
    public internal(set) var section: Int?
    public var isBlank: Bool { text.trimmingCharacters(in: .whitespaces).isEmpty }
}

public struct ForgeLogSection: Identifiable, Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case command, step, script, workspace
    }
    public internal(set) var id: Int
    public let title: String
    public let kind: Kind
    /// The marker line that opens the section; the header row stands in for it.
    public internal(set) var firstLine: Int
    public internal(set) var lastLine: Int
    public internal(set) var lineCount: Int
    public internal(set) var failed: Bool
    public internal(set) var errorLines: [Int]
    public internal(set) var startSeconds: TimeInterval?
    public internal(set) var endSeconds: TimeInterval?
    public var errorCount: Int { errorLines.count }
    /// Wall or elapsed time between the first and last timestamped line, when the
    /// runner dates its output. Plain logs simply have no duration.
    public var duration: TimeInterval? {
        guard let startSeconds, let endSeconds, endSeconds > startSeconds else { return nil }
        return endSeconds - startSeconds
    }
}

/// An incrementally parsed log. Chunks are appended straight into the document, so a
/// long stream is never re-split or re-coloured from the start, and the view can ask for
/// the visible rows without touching the raw text.
public final class ForgeLogDocument: @unchecked Sendable {
    public private(set) var lines: [ForgeLogLine] = []
    public private(set) var sections: [ForgeLogSection] = []
    /// The incomplete last line, shown live while a progress line is still being written.
    public private(set) var trailing: ForgeLogLine?
    /// The runner that picked the job up, when its prelude says so.
    public private(set) var runner: String?
    public private(set) var truncated = false
    public private(set) var hasTimestamps = false
    public private(set) var hasLongLines = false
    public private(set) var revision = 0
    public private(set) var firstLineID = 0
    public let lineLimit: Int
    public let byteLimit: Int

    private var errorIDs: [Int] = []
    private var contentBytes = 0
    private var pending = ""
    private var style = TerminalStyle()
    private var nextLineID = 0
    private var currentSection: Int?
    private var cachedText = ""
    private var cacheDirty = false

    public init(lineLimit: Int = 50_000, byteLimit: Int = 2 * 1024 * 1024) {
        self.lineLimit = max(1, lineLimit)
        self.byteLimit = max(1, byteLimit)
    }

    public var lineCount: Int { lines.count + (trailing == nil ? 0 : 1) }
    public var errorLineIDs: [Int] { errorIDs }
    public var errorCount: Int { errorIDs.count }
    public var hasSections: Bool { !sections.isEmpty }

    /// The text a person would copy: styled runs stripped, one line per line, newline
    /// terminated. It is cached between chunks; a trim invalidates the cache.
    public var plainText: String {
        if cacheDirty {
            cachedText = lines.map(\.text).joined(separator: "\n")
            if !lines.isEmpty { cachedText += "\n" }
            cacheDirty = false
        }
        // Already newline-terminated, so a share or copy does not rebuild a megabyte
        // of text on every streaming frame. The incomplete trailing line is omitted.
        return cachedText
    }

    public func line(_ id: Int) -> ForgeLogLine? {
        if let trailing, trailing.id == id { return trailing }
        let index = id - firstLineID
        guard index >= 0, index < lines.count, lines[index].id == id else { return nil }
        return lines[index]
    }

    public func section(_ id: Int) -> ForgeLogSection? {
        sections.indices.contains(id) ? sections[id] : nil
    }

    /// The marker line and every line after it in the section.
    public func text(in section: ForgeLogSection) -> String {
        let start = section.firstLine - firstLineID
        guard lines.indices.contains(start) else { return "" }
        var out: [String] = []
        for line in lines[start...] {
            guard line.section == section.id else { break }
            out.append(line.text)
        }
        let text = out.joined(separator: "\n")
        if let trailing, trailing.section == section.id {
            return text.isEmpty ? trailing.text : text + "\n" + trailing.text
        }
        return text
    }

    /// Line IDs whose text contains the query, case-insensitively. One pass, so search
    /// can be re-run after a debounce without blocking the list.
    public func matching(_ query: String) -> [Int] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var ids: [Int] = []
        for line in lines where line.text.range(of: needle, options: options) != nil {
            ids.append(line.id)
        }
        if let trailing, trailing.text.range(of: needle, options: options) != nil {
            ids.append(trailing.id)
        }
        return ids
    }

    public func append(_ text: String) {
        guard !text.isEmpty else { return }
        let combined = pending + text
        // Split on the LF byte, not the "\n" Character: Swift reads a CRLF as one
        // Character, so a Character search would miss it and join the lines once the
        // controls are stripped. The CR stays on the raw line for `strippingLineEnd`.
        let bytes = combined.utf8
        var start = bytes.startIndex
        while let newline = bytes[start...].firstIndex(of: 0x0A) {
            addLine(String(decoding: bytes[start..<newline], as: UTF8.self))
            start = bytes.index(after: newline)
        }
        pending = String(decoding: bytes[start...], as: UTF8.self)
        // A stream with no newline must not grow one line without bound.
        if pending.utf8.count > 128 * 1024 {
            addLine(pending)
            pending = ""
        }
        updateTrailing()
        trimIfNeeded()
        revision += 1
    }

    public func finish() {
        if !pending.isEmpty {
            addLine(pending)
            pending = ""
        }
        trailing = nil
        trimIfNeeded()
        revision += 1
    }

    public func reset() {
        lines = []; sections = []; trailing = nil; runner = nil
        truncated = false; hasTimestamps = false; hasLongLines = false
        firstLineID = 0; nextLineID = 0; currentSection = nil
        errorIDs = []; contentBytes = 0; pending = ""; style = TerminalStyle()
        cachedText = ""; cacheDirty = false
        revision += 1
    }

    // MARK: Parsing

    private func addLine(_ raw: String) {
        let parsed = LogLineParser.parse(Self.strippingLineEnd(raw), state: style)
        style = parsed.style
        var text = parsed.text
        var runs = parsed.runs
        let timestamp = LogTimestamp.detect(text)
        if let timestamp {
            text = String(text.dropFirst(timestamp.length))
            if !runs.isEmpty { runs = Self.trim(runs, by: timestamp.length) }
        }
        if runs.count == 1, runs[0].color == .defaultText, runs[0].style.isEmpty { runs = [] }
        // The detectors only need the line without its surrounding spaces, and nearly
        // every line has none, so this hands them the string instead of a copy.
        let trimmed = LogText.trimmingSpaces(text)
        // The runner announces itself in the prelude; later lines are not worth scanning.
        if runner == nil, nextLineID < 200 { runner = LogRunner.detect(trimmed) }
        // GitHub closes its groups; what follows belongs to no section. The marker draws nothing.
        if trimmed.hasPrefix("##[endgroup]") || trimmed.hasPrefix("::endgroup::") {
            closeSection(seconds: timestamp?.seconds)
            return
        }
        if let marker = LogSectionMarker.detect(trimmed) {
            beginSection(marker, id: nextLineID, seconds: timestamp?.seconds)
        }
        let error = LogErrorDetector.isError(trimmed)
        let line = ForgeLogLine(id: nextLineID, text: text, runs: runs,
                           timestamp: timestamp?.display, timestampSeconds: timestamp?.seconds,
                           isError: error, section: currentSection)
        nextLineID += 1
        lines.append(line)
        contentBytes += text.utf8.count + 1
        if timestamp != nil { hasTimestamps = true }
        // A byte count bounds the character count, so the grapheme walk only runs for a
        // line that could really be long.
        if text.utf8.count > 8000, text.count > 8000 { hasLongLines = true }
        if !cacheDirty {
            cachedText += text
            cachedText += "\n"
        }
        if let index = currentSection, sections.indices.contains(index) {
            sections[index].lastLine = line.id
            sections[index].lineCount += 1
            if let seconds = timestamp?.seconds {
                if sections[index].startSeconds == nil { sections[index].startSeconds = seconds }
                if let start = sections[index].startSeconds, seconds >= start {
                    sections[index].endSeconds = max(sections[index].endSeconds ?? seconds, seconds)
                }
            }
            if error {
                sections[index].failed = true
                sections[index].errorLines.append(line.id)
            }
        }
        if error { errorIDs.append(line.id) }
    }

    private func updateTrailing() {
        guard !pending.isEmpty else { trailing = nil; return }
        let parsed = LogLineParser.parse(Self.strippingLineEnd(pending), state: style)
        var text = parsed.text
        var runs = parsed.runs
        let timestamp = LogTimestamp.detect(text)
        if let timestamp {
            text = String(text.dropFirst(timestamp.length))
            if !runs.isEmpty { runs = Self.trim(runs, by: timestamp.length) }
        }
        if runs.count == 1, runs[0].color == .defaultText, runs[0].style.isEmpty { runs = [] }
        trailing = ForgeLogLine(id: nextLineID, text: text, runs: runs,
                           timestamp: timestamp?.display, timestampSeconds: timestamp?.seconds,
                           isError: LogErrorDetector.isError(text),
                           section: currentSection)
    }

    /// A CRLF terminator is a line ending, not a progress return; the CR inside a
    /// progress line still reaches the parser and collapses it to its last state.
    private static func strippingLineEnd(_ raw: String) -> String {
        let bytes = raw.utf8
        guard bytes.last == 0x0D else { return raw }
        var end = bytes.index(before: bytes.endIndex)
        while end > bytes.startIndex, bytes[bytes.index(before: end)] == 0x0D {
            end = bytes.index(before: end)
        }
        return String(decoding: bytes[bytes.startIndex..<end], as: UTF8.self)
    }

    private func closeSection(seconds: TimeInterval?) {
        if let current = currentSection, sections.indices.contains(current), let seconds,
           let start = sections[current].startSeconds, seconds >= start {
            sections[current].endSeconds = max(sections[current].endSeconds ?? seconds, seconds)
        }
        currentSection = nil
    }

    private func beginSection(_ marker: LogSectionMarker, id: Int, seconds: TimeInterval?) {
        closeSection(seconds: seconds)
        let section = ForgeLogSection(id: sections.count, title: marker.title, kind: marker.kind,
                                 firstLine: id, lastLine: id, lineCount: 0, failed: false,
                                 errorLines: [], startSeconds: seconds, endSeconds: nil)
        sections.append(section)
        currentSection = section.id
    }

    private func trimIfNeeded() {
        guard lines.count > lineLimit || contentBytes > byteLimit else { return }
        // Drop a batch, not one line per chunk, so the remap below is amortised.
        let targetLines = max(1, lineLimit * 9 / 10)
        let targetBytes = max(1, byteLimit * 9 / 10)
        var drop = 0
        while drop < lines.count && (lines.count - drop > targetLines || contentBytes > targetBytes) {
            contentBytes -= lines[drop].text.utf8.count + 1
            drop += 1
        }
        guard drop > 0 else { return }
        lines.removeFirst(drop)
        firstLineID += drop
        truncated = true
        cacheDirty = true
        cachedText = ""
        errorIDs.removeAll { $0 < firstLineID }

        var remap: [Int: Int] = [:]
        var kept: [ForgeLogSection] = []
        for section in sections where section.firstLine >= firstLineID {
            remap[section.id] = kept.count
            var copy = section
            copy.id = kept.count
            kept.append(copy)
        }
        sections = kept
        if let current = currentSection { currentSection = remap[current] }
        for index in lines.indices {
            if let old = lines[index].section { lines[index].section = remap[old] }
        }
        if let trailing, let old = trailing.section { self.trailing?.section = remap[old] }
        for index in sections.indices {
            sections[index].lineCount = 0
            sections[index].errorLines = []
            sections[index].failed = false
        }
        for line in lines {
            guard let index = line.section, sections.indices.contains(index) else { continue }
            sections[index].lineCount += 1
            if line.isError {
                sections[index].failed = true
                sections[index].errorLines.append(line.id)
            }
        }
    }

    private static func trim(_ runs: [ForgeLogRun], by count: Int) -> [ForgeLogRun] {
        guard count > 0 else { return runs }
        var remaining = count
        var out: [ForgeLogRun] = []
        for run in runs {
            if remaining == 0 { out.append(run); continue }
            let length = run.text.count
            if length <= remaining { remaining -= length; continue }
            out.append(ForgeLogRun(text: String(run.text.dropFirst(remaining)), color: run.color, style: run.style))
            remaining = 0
        }
        return out
    }
}

// MARK: - ANSI

struct TerminalStyle: Sendable {
    var color: ForgeLogColor = .defaultText
    var style: ForgeLogStyle = []
}

/// SGR into styled runs; every other escape (CSI cursor work, OSC titles, charset
/// designations) is dropped. A carriage return throws away the progress line's earlier
/// state and keeps what followed it, which is what a terminal shows at the end.
enum LogLineParser {
    struct Result {
        let text: String
        let runs: [ForgeLogRun]
        let style: TerminalStyle
    }

    /// A styled stretch of the decoded line, kept as a byte range so a run costs nothing
    /// until the line really changes style.
    private struct Span {
        var start: Int
        var end: Int
        let style: TerminalStyle
    }

    static func parse(_ raw: String, state: TerminalStyle) -> Result {
        var state = state
        // The overwhelmingly common case: plain text in the default style. One byte
        // scan rules out escapes and controls, and the line is returned untouched.
        if state.color == .defaultText, state.style.isEmpty, !needsInterpretation(raw) {
            return Result(text: raw, runs: [], style: state)
        }
        let bytes = raw.utf8
        var plain = [UInt8]()
        plain.reserveCapacity(raw.utf8.count)
        var spans: [Span] = []
        var flushed = 0
        var index = bytes.startIndex

        func flush(_ style: TerminalStyle) {
            guard plain.count > flushed else { return }
            if let last = spans.last, last.style.color == style.color, last.style.style == style.style {
                spans[spans.count - 1].end = plain.count
            } else {
                spans.append(Span(start: flushed, end: plain.count, style: style))
            }
            flushed = plain.count
        }

        while index < bytes.endIndex {
            let byte = bytes[index]
            if byte == 0x1B {
                index = bytes.index(after: index)
                guard index < bytes.endIndex else { break }
                let kind = bytes[index]
                if kind == 0x5B { // [ : CSI, only SGR means anything
                    index = bytes.index(after: index)
                    var params = [UInt8]()
                    var final: UInt8?
                    while index < bytes.endIndex {
                        let next = bytes[index]
                        index = bytes.index(after: index)
                        if (0x40...0x7E).contains(next) { final = next; break }
                        params.append(next)
                    }
                    if final == 0x6D { // m
                        flush(state)
                        applySGR(String(decoding: params, as: UTF8.self), to: &state)
                    }
                    continue
                }
                if kind == 0x5D || kind == 0x50 || kind == 0x5E || kind == 0x5F || kind == 0x58 { // ] P ^ _ X
                    // OSC and the string sequences run to BEL or ESC \; nothing in them
                    // is text a terminal would draw.
                    index = bytes.index(after: index)
                    while index < bytes.endIndex {
                        let next = bytes[index]
                        if next == 0x07 {
                            index = bytes.index(after: index)
                            break
                        }
                        if next == 0x1B {
                            let after = bytes.index(after: index)
                            if after < bytes.endIndex, bytes[after] == 0x5C {
                                index = bytes.index(after: after)
                                break
                            }
                        }
                        index = bytes.index(after: index)
                    }
                    continue
                }
                if kind == 0x28 || kind == 0x29 || kind == 0x2A || kind == 0x2B { // ( ) * +
                    // A charset designation: the escape, its designator and one scalar.
                    index = bytes.index(after: index)
                    if index < bytes.endIndex {
                        index = bytes.index(after: index)
                        while index < bytes.endIndex, bytes[index] & 0xC0 == 0x80 {
                            index = bytes.index(after: index)
                        }
                    }
                    continue
                }
                // An unknown escape drops one scalar, so step over its continuation bytes too.
                index = bytes.index(after: index)
                while index < bytes.endIndex, bytes[index] & 0xC0 == 0x80 {
                    index = bytes.index(after: index)
                }
                continue
            }
            if byte == 0x0D { // carriage return: the line restarts, its style survives
                plain.removeAll(keepingCapacity: true)
                spans.removeAll(keepingCapacity: true)
                flushed = 0
                index = bytes.index(after: index)
                continue
            }
            if byte == 0x09 { // a tab is four spaces in a log
                for _ in 0..<4 { plain.append(0x20) }
                index = bytes.index(after: index)
                continue
            }
            if byte < 0x20 || byte == 0x7F { // C0 controls and DEL draw nothing
                index = bytes.index(after: index)
                continue
            }
            if byte == 0xC2 {
                let next = bytes.index(after: index)
                if next < bytes.endIndex, (0x80...0x9F).contains(bytes[next]) {
                    index = bytes.index(after: next) // U+0080...U+009F, the C1 controls
                    continue
                }
            }
            if byte == 0xEF {
                let second = bytes.index(after: index)
                if second < bytes.endIndex, bytes[second] == 0xBB {
                    let third = bytes.index(after: second)
                    if third < bytes.endIndex, bytes[third] == 0xBF {
                        index = bytes.index(after: third) // U+FEFF, a stray byte-order mark
                        continue
                    }
                }
            }
            plain.append(byte)
            index = bytes.index(after: index)
        }
        flush(state)
        // One default span is just plain text, which is what a progress line collapses
        // to once the carriage return has thrown its earlier states away.
        if spans.count == 1, spans[0].style.color == .defaultText, spans[0].style.style.isEmpty {
            spans = []
        }
        let text = String(decoding: plain, as: UTF8.self)
        let runs = spans.map { span in
            ForgeLogRun(text: String(decoding: plain[span.start..<span.end], as: UTF8.self),
                   color: span.style.color, style: span.style.style)
        }
        return Result(text: text, runs: runs, style: state)
    }

    /// True when the line holds a control the machine below has to interpret. Checking
    /// the UTF-8 bytes keeps the answer out of scalar arrays and per-character work.
    private static func needsInterpretation(_ raw: String) -> Bool {
        var previous: UInt8 = 0
        var beforePrevious: UInt8 = 0
        for byte in raw.utf8 {
            if byte < 0x20 || byte == 0x7F { return true } // ESC, CR, tab and the rest
            if previous == 0xC2, (0x80...0x9F).contains(byte) { return true }
            if beforePrevious == 0xEF, previous == 0xBB, byte == 0xBF { return true }
            beforePrevious = previous
            previous = byte
        }
        return false
    }

    private static func applySGR(_ params: String, to state: inout TerminalStyle) {
        let values = params.split(separator: ";", omittingEmptySubsequences: true).compactMap { Int($0) }
        if values.isEmpty { state.color = .defaultText; state.style = []; return }
        var index = 0
        while index < values.count {
            switch values[index] {
            case 0:
                state.color = .defaultText; state.style = []
            case 1:
                state.style.insert(.bold)
            case 2:
                state.style.insert(.dim)
            case 4:
                state.style.insert(.underline)
            case 22:
                state.style.remove(.bold); state.style.remove(.dim)
            case 24:
                state.style.remove(.underline)
            case 30...37:
                state.color = ForgeLogColor.palette(values[index] - 30)
            case 39:
                state.color = .defaultText
            case 90...97:
                state.color = ForgeLogColor.palette(values[index] - 90 + 8)
            case 38:
                if index + 1 < values.count, values[index + 1] == 5, index + 2 < values.count {
                    state.color = ForgeLogColor.palette256(values[index + 2]); index += 2
                } else if index + 1 < values.count, values[index + 1] == 2, index + 4 < values.count {
                    state.color = ForgeLogColor.nearest(red: values[index + 2], green: values[index + 3], blue: values[index + 4])
                    index += 4
                }
            case 48:
                // Background colours are noise on a phone; consume their parameters.
                if index + 1 < values.count, values[index + 1] == 5 { index += 2 }
                else if index + 1 < values.count, values[index + 1] == 2 { index += 4 }
            default:
                break
            }
            index += 1
        }
    }
}

extension ForgeLogColor {
    /// The eight basic roles, 0...15.
    static func palette(_ index: Int) -> ForgeLogColor {
        switch index {
        case 0: return .black
        case 1: return .red
        case 2: return .green
        case 3: return .yellow
        case 4: return .blue
        case 5: return .magenta
        case 6: return .cyan
        case 7: return .white
        case 8: return .brightBlack
        case 9: return .brightRed
        case 10: return .brightGreen
        case 11: return .brightYellow
        case 12: return .brightBlue
        case 13: return .brightMagenta
        case 14: return .brightCyan
        case 15: return .brightWhite
        default: return .defaultText
        }
    }

    /// xterm's 256-colour cube and grey ramp, quantised to the nearest of the sixteen
    /// roles. The theme does the rest, so the result is always readable here.
    static func palette256(_ value: Int) -> ForgeLogColor {
        switch value {
        case 0...15:
            return palette(value)
        case 16...231:
            let index = value - 16
            let steps = [0, 95, 135, 175, 215, 255]
            let red = steps[index / 36]
            let green = steps[(index % 36) / 6]
            let blue = steps[index % 6]
            return nearest(red: red, green: green, blue: blue)
        case 232...255:
            let level = 8 + (value - 232) * 10
            return nearest(red: level, green: level, blue: level)
        default:
            return .defaultText
        }
    }

    /// Weighted RGB distance against the xterm sixteen; green counts most because the
    /// eye is most sensitive there.
    static func nearest(red: Int, green: Int, blue: Int) -> ForgeLogColor {
        let reference: [(ForgeLogColor, Int, Int, Int)] = [
            (.black, 0, 0, 0), (.red, 205, 0, 0), (.green, 0, 205, 0), (.yellow, 205, 205, 0),
            (.blue, 0, 0, 238), (.magenta, 205, 0, 205), (.cyan, 0, 205, 205), (.white, 229, 229, 229),
            (.brightBlack, 127, 127, 127), (.brightRed, 255, 0, 0), (.brightGreen, 0, 255, 0),
            (.brightYellow, 255, 255, 0), (.brightBlue, 92, 92, 255), (.brightMagenta, 255, 0, 255),
            (.brightCyan, 0, 255, 255), (.brightWhite, 255, 255, 255),
        ]
        let r = min(255, max(0, red)), g = min(255, max(0, green)), b = min(255, max(0, blue))
        var best = reference[0].0
        var bestDistance = Int.max
        for (color, pr, pg, pb) in reference {
            let dr = r - pr, dg = g - pg, db = b - pb
            let distance = 2 * dr * dr + 4 * dg * dg + 3 * db * db
            if distance < bestDistance { bestDistance = distance; best = color }
        }
        return best
    }
}

// MARK: - Timestamps, sections and errors

struct LogTimestamp: Sendable {
    let display: String
    let seconds: TimeInterval?
    let length: Int

    /// `[21:04:03] text`, `21:04:03 text`, `[2026-11-12T21:04:03Z] text`.
    static func detect(_ text: String) -> LogTimestamp? {
        let bytes = text.utf8
        guard let first = bytes.first else { return nil }
        // A clock or an ISO date opens with "[", an ASCII digit or a sign, so one byte
        // rejects the ordinary line. A non-ASCII first byte can still be a digit
        // (`Character.isNumber`), which the general path below accepts.
        guard first == 0x5B || first == 0x2B || (0x30...0x39).contains(first) || first >= 0x80 else {
            return nil
        }
        if let clock = runnerClock(bytes) { return clock }
        return detectGeneral(text)
    }

    /// `[HH:MM:SS] ` and `HH:MM:SS ` are what CI runners print. Read them straight from
    /// the line's bytes, so the common timestamp costs no substrings and no formatters.
    /// Anything else — fractional seconds, ISO dates, spaced brackets — takes the
    /// general path, which keeps its own, wider rules.
    private static func runnerClock(_ bytes: String.UTF8View) -> LogTimestamp? {
        let base = bytes.startIndex

        func byte(at offset: Int) -> UInt8? {
            guard let index = bytes.index(base, offsetBy: offset, limitedBy: bytes.endIndex),
                  index < bytes.endIndex
            else { return nil }
            return bytes[index]
        }
        func pair(at offset: Int) -> Int? {
            guard let high = byte(at: offset), let low = byte(at: offset + 1),
                  (0x30...0x39).contains(high), (0x30...0x39).contains(low)
            else { return nil }
            return Int(high - 0x30) * 10 + Int(low - 0x30)
        }

        let open = byte(at: 0) == 0x5B ? 1 : 0 // past the "["
        guard let hours = pair(at: open), byte(at: open + 2) == 0x3A, // :
              let minutes = pair(at: open + 3), minutes < 60,
              byte(at: open + 5) == 0x3A,
              let seconds = pair(at: open + 6), seconds < 60
        else { return nil }
        let length: Int
        if open == 1 {
            guard byte(at: 9) == 0x5D else { return nil } // ]
            length = byte(at: 10) == 0x20 ? 11 : 10
        } else {
            guard byte(at: 8) == 0x20 else { return nil } // a bare clock ends at its space
            length = 9
        }
        guard let displayStart = bytes.index(base, offsetBy: open, limitedBy: bytes.endIndex),
              let displayEnd = bytes.index(displayStart, offsetBy: 8, limitedBy: bytes.endIndex),
              displayEnd <= bytes.endIndex
        else { return nil }
        return LogTimestamp(display: String(decoding: bytes[displayStart..<displayEnd], as: UTF8.self),
                            seconds: TimeInterval(hours * 3600 + minutes * 60) + TimeInterval(seconds),
                            length: length)
    }

    private static func detectGeneral(_ text: String) -> LogTimestamp? {
        guard let first = text.first else { return nil }
        if first == "[" {
            guard let close = text.firstIndex(of: "]") else { return nil }
            let inner = String(text[text.index(after: text.startIndex)..<close])
            guard let token = parse(inner) else { return nil }
            var end = text.index(after: close)
            if end < text.endIndex, text[end] == " " { end = text.index(after: end) }
            return LogTimestamp(display: token.display, seconds: token.seconds,
                                length: text.distance(from: text.startIndex, to: end))
        }
        guard let space = text.firstIndex(of: " ") else { return nil }
        guard let token = parse(String(text[..<space])) else { return nil }
        let end = text.index(after: space)
        return LogTimestamp(display: token.display, seconds: token.seconds,
                            length: text.distance(from: text.startIndex, to: end))
    }

    private static func parse(_ inner: String) -> (display: String, seconds: TimeInterval?)? {
        let token = inner.trimmingCharacters(in: .whitespaces)
        guard !token.isEmpty else { return nil }
        if let seconds = clock(token) { return (token, seconds) }
        guard looksLikeDate(token) else { return nil }
        return (clockPart(token), date(token)?.timeIntervalSince1970)
    }

    private static func clock(_ token: String) -> TimeInterval? {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let hours = Int(parts[0]), let minutes = Int(parts[1]),
              let seconds = Double(parts[2].replacingOccurrences(of: ",", with: ".")),
              hours >= 0, minutes >= 0, minutes < 60, seconds >= 0, seconds < 60
        else { return nil }
        return TimeInterval(hours * 3600 + minutes * 60) + seconds
    }

    private static func looksLikeDate(_ token: String) -> Bool {
        guard token.count >= 10 else { return false }
        let head = Array(token.prefix(5))
        return head[0].isNumber && head[1].isNumber && head[2].isNumber && head[3].isNumber
            && head[4] == "-" && (token.contains("T") || token.contains(" "))
    }

    private static func date(_ token: String) -> Date? {
        let normalized = token.contains(" ") ? token.replacingOccurrences(of: " ", with: "T") : token
        return LogClock.isoFractional.date(from: normalized) ?? LogClock.isoWhole.date(from: normalized)
    }

    private static func clockPart(_ token: String) -> String {
        if let split = token.firstIndex(of: "T") ?? token.firstIndex(of: " ") {
            return String(token[token.index(after: split)...].prefix(8))
        }
        return String(token.prefix(8))
    }
}

private enum LogClock {
    static let isoWhole: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

struct LogSectionMarker {
    let title: String
    let kind: ForgeLogSection.Kind

    /// The runner's own boundaries: a command echo, a step header, the workspace note
    /// and the after-script pass. Unknown headers stay body text rather than guessing.
    static func detect(_ line: String) -> LogSectionMarker? {
        guard let first = line.first else { return nil }
        if first == "$" && line.hasPrefix("$ ") {
            return LogSectionMarker(title: line, kind: .command)
        }
        if first == "▶" || first == "▸" {
            return LogSectionMarker(title: stepName(line), kind: .step)
        }
        if first == "#" || first == ":" {
            for prefix in ["##[group]", "::group::"] where line.hasPrefix(prefix) {
                let title = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                return LogSectionMarker(title: title.isEmpty ? "Log group" : title, kind: .step)
            }
            return nil
        }
        // Only lines that can start a header pay for lowercasing.
        switch first {
        case "R", "r", "S", "s", "A", "a", "B", "b", "W", "w":
            break
        default:
            return nil
        }
        let lower = line.lowercased()
        switch first {
        case "R", "r":
            if lower.hasPrefix("running step") { return LogSectionMarker(title: stepName(line), kind: .step) }
            if lower.hasPrefix("running after_script") || lower.hasPrefix("running after script") {
                return LogSectionMarker(title: "after_script", kind: .script)
            }
            if lower.hasPrefix("running before_script") || lower.hasPrefix("running before script") {
                return LogSectionMarker(title: "before_script", kind: .script)
            }
        case "S", "s":
            if lower.hasPrefix("section_start:") {
                let rest = line.dropFirst("section_start:".count)
                let name = rest.split(separator: ":", maxSplits: 1).last.map { String($0) } ?? "section"
                // GitLab appends [collapsed=true]; only the name is the header.
                let title = String(name.prefix(while: { $0 != "[" })).trimmingCharacters(in: .whitespaces)
                return LogSectionMarker(title: title.isEmpty ? "section" : title, kind: .step)
            }
            if lower.hasPrefix("step:") || lower.hasPrefix("step ") {
                return LogSectionMarker(title: stepName(line), kind: .step)
            }
        case "A", "a":
            if lower.hasPrefix("after_script") || lower.hasPrefix("after script") {
                return LogSectionMarker(title: "after_script", kind: .script)
            }
        case "B", "b":
            if lower.hasPrefix("before_script") || lower.hasPrefix("before script") {
                return LogSectionMarker(title: "before_script", kind: .script)
            }
        case "W", "w":
            if lower.contains("workspace ready") { return LogSectionMarker(title: "Workspace ready", kind: .workspace) }
        default:
            return nil
        }
        return nil
    }

    private static func stepName(_ line: String) -> String {
        var body = line[...]
        while let first = body.first, first == "▶" || first == "▸" || first == " " { body = body.dropFirst() }
        if let open = body.firstIndex(of: "\""), let close = body[body.index(after: open)...].firstIndex(of: "\"") {
            let name = body[body.index(after: open)..<close]
            return name.isEmpty ? String(body) : String(name)
        }
        if let colon = body.lastIndex(of: ":") {
            let name = body[body.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { return name }
        }
        return String(body)
    }
}

enum LogRunner {
    /// "runner squids-mac-mini (shell, macos) picked up job ui" and the quieter
    /// "running on <name>" preludes.
    static func detect(_ line: String) -> String? {
        // Detection stops at the first hit, so only the opening lines of a log get here;
        // a cheap byte check keeps lines that never mention a runner from paying for a copy.
        guard line.utf8.contains(where: { $0 == 0x72 || $0 == 0x52 }) else { return nil }
        let lower = line.lowercased()
        if lower.contains("picked up job"),
           let range = line.range(of: "runner ", options: [.caseInsensitive]) {
            return token(line[range.upperBound...])
        }
        for prefix in ["running on ", "runner: "] where lower.hasPrefix(prefix) {
            return token(line.dropFirst(prefix.count))
        }
        return nil
    }
    private static func token(_ rest: Substring) -> String? {
        let name = rest.prefix(while: { $0 != " " && $0 != "(" }).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }
}

/// `trimmingCharacters(in: .whitespaces)` without the copy: a line that opens and closes
/// with ordinary text is handed back untouched, which is nearly every line in a log.
enum LogText {
    static func trimmingSpaces(_ text: String) -> String {
        guard let first = text.utf8.first, let last = text.utf8.last,
              first < 0x80, last < 0x80,
              first != 0x20, first != 0x09, last != 0x20, last != 0x09
        else { return text.trimmingCharacters(in: .whitespaces) }
        return text
    }
}

/// Case-insensitive matching for the ASCII needles in this file. Folding bytes keeps the
/// line out of `lowercased()` and out of Foundation's Unicode search, which allocates on
/// every call.
private enum LogBytes {
    private static func lower(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte | 0x20 : byte
    }

    /// The end of `needle` when it sits at `start`, ignoring ASCII case.
    static func match(at start: Int, in line: [UInt8], _ needle: StaticString) -> Int? {
        let count = needle.utf8CodeUnitCount
        guard start >= 0, start + count <= line.count else { return nil }
        let pattern = needle.utf8Start
        var offset = 0
        while offset < count {
            if lower(line[start + offset]) != pattern[offset] { return nil }
            offset += 1
        }
        return start + count
    }

    static func firstIndex(of needle: StaticString, in line: [UInt8], from start: Int) -> Range<Int>? {
        let count = line.count
        let length = needle.utf8CodeUnitCount
        guard length > 0 else { return nil }
        let first = needle.utf8Start[0]
        var index = start
        while index < count {
            // Check the first byte here so a line that cannot start the needle at this
            // position costs one comparison, not a call into `match`.
            if lower(line[index]) == first, let end = match(at: index, in: line, needle) {
                return index..<end
            }
            index += 1
        }
        return nil
    }

    static func contains(_ line: [UInt8], _ needle: StaticString) -> Bool {
        firstIndex(of: needle, in: line, from: 0) != nil
    }

    static func hasPrefix(_ line: [UInt8], _ needle: StaticString) -> Bool {
        match(at: 0, in: line, needle) != nil
    }

    static func isDigit(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte)
    }
}

enum LogErrorDetector {
    /// The failure lines a phone reader can act on. A command echo, a path, a flag or a
    /// passing count can contain the letters of "error" or "fail" without anything
    /// having failed — `rm -rf`, `--no-error`, `errors.ts`, `0 errors`, `0 failed` — so
    /// only a marker, a positioned diagnostic, a test verdict and a non-zero exit count.
    /// Every needle is ASCII, so the line is matched on its UTF-8 bytes instead of a
    /// lowercased copy, and Foundation's search never runs per line.
    static func isError(_ text: String) -> Bool {
        let line = Array(LogText.trimmingSpaces(text).utf8)
        guard !line.isEmpty else { return false }
        if markerPrefix(line) { return true }
        if positionedError(line) { return true }
        if LogBytes.contains(line, "traceback (most recent call last)") { return true }
        if LogBytes.contains(line, "assertion failed") || LogBytes.contains(line, "assertionerror") { return true }
        if LogBytes.contains(line, "npm err!") || LogBytes.contains(line, "(fail)") { return true }
        if LogBytes.hasPrefix(line, "✗") || LogBytes.hasPrefix(line, "✖")
            || LogBytes.hasPrefix(line, "×") || LogBytes.hasPrefix(line, "❌") { return true }
        if let code = exitCode(line) { return code != 0 }
        return failureWord(line)
    }

    /// A line that opens with a failure marker. "error" must be a word of its own, which
    /// is why `errors.ts` and `--no-error` never reach this.
    private static func markerPrefix(_ line: [UInt8]) -> Bool {
        let prefixes: [StaticString] = ["error:", "error ", "[error]", "fatal:", "[fatal]",
                                        "panic:", "failed:", "failure:", "not ok ", "npm err!",
                                        "##[error]", "::error"]
        for prefix in prefixes where LogBytes.hasPrefix(line, prefix) { return true }
        return LogBytes.contains(line, "panic: ") || LogBytes.contains(line, "fatal error:")
    }

    /// A compiler or linter putting its message after the file position:
    /// `src/lint/console.test.ts:12:5: error: …` or `src/foo.ts(12,3): error TS2345: …`.
    /// A note that merely mentions errors has no position and stays quiet.
    private static func positionedError(_ line: [UInt8]) -> Bool {
        var start = 0
        while let hit = LogBytes.firstIndex(of: "error", in: line, from: start) {
            start = hit.upperBound
            let after: UInt8? = hit.upperBound < line.count ? line[hit.upperBound] : nil
            guard after == 0x3A || after == 0x20 else { continue } // : or a space
            var head = hit.lowerBound
            while head > 0, line[head - 1] == 0x20 || line[head - 1] == 0x3A { head -= 1 }
            // A head with no file name before its first colon is not a position.
            guard head > 0, line[0] != 0x3A else { continue }
            let region = line[0..<head]
            if colonPosition(region) || parenthesisedPosition(region) { return true }
        }
        return false
    }

    /// `src/foo.ts:12:5` — a name, then every colon field a number. `errors.ts` and a
    /// line with no position produce no fields at all.
    private static func colonPosition(_ region: ArraySlice<UInt8>) -> Bool {
        var fields = 0
        var fieldEmpty = true
        var restValid = true
        for byte in region {
            if byte == 0x3A { // :
                if fields > 0, fieldEmpty { restValid = false }
                fields += 1
                fieldEmpty = true
            } else {
                fieldEmpty = false
                if fields > 0, !LogBytes.isDigit(byte) { restValid = false }
            }
        }
        if fields > 0, fieldEmpty { restValid = false } // "12:" ends with an empty field
        return fields > 0 && restValid
    }

    /// `src/foo.ts(12,3)` — a position in parentheses.
    private static func parenthesisedPosition(_ region: ArraySlice<UInt8>) -> Bool {
        guard let open = region.lastIndex(of: 0x28), region.last == 0x29 else { return false } // ( )
        let start = region.index(after: open)
        let end = region.index(before: region.endIndex)
        guard start < end else { return false }
        return region[start..<end].allSatisfy { LogBytes.isDigit($0) || $0 == 0x2C } // ,
    }

    /// "exit code 1", "exit status 2" and "exited with code 143" fail the command they
    /// end; a zero exit is how a command normally finishes. "non-zero exit code" carries
    /// no number but already says it failed.
    private static func exitCode(_ line: [UInt8]) -> Int? {
        let markers: [StaticString] = ["exit code ", "exit status ", "exited with code "]
        for marker in markers {
            guard let hit = LogBytes.firstIndex(of: marker, in: line, from: 0) else { continue }
            var value = 0
            var digits = 0
            var overflow = false
            var index = hit.upperBound
            while index < line.count, LogBytes.isDigit(line[index]) {
                digits += 1
                // A number too long for Int is not an exit code; keep looking, the way
                // `Int(digits)` returning nil did.
                if digits > 18 { overflow = true } else { value = value * 10 + Int(line[index] - 0x30) }
                index += 1
            }
            if digits == 0 { return 1 }
            if !overflow { return value }
        }
        return LogBytes.contains(line, "non-zero exit") || LogBytes.contains(line, "non zero exit") ? 1 : nil
    }

    /// "FAILED tests/test_auth.py::test_login" and "1 failed" fail the run; "0 failed"
    /// is a green summary and "no-fail" is a flag. A number right before the word is the
    /// count, so only a count above zero counts.
    private static func failureWord(_ line: [UInt8]) -> Bool {
        let words: [StaticString] = ["failed", "failure", "fail"]
        for word in words {
            var start = 0
            while let hit = LogBytes.firstIndex(of: word, in: line, from: start) {
                start = hit.upperBound
                let before: UInt8? = hit.lowerBound > 0 ? line[hit.lowerBound - 1] : nil
                let after: UInt8? = hit.upperBound < line.count ? line[hit.upperBound] : nil
                guard isWordStart(before), isWordEnd(after) else { continue }
                guard let token = line[0..<hit.lowerBound].split(separator: 0x20).last else { return true }
                return !(token.count == 1 && token.first == 0x30) // "0 failed" is green
            }
        }
        return false
    }

    /// Space, tab, "(", "[", ":" and "|".
    private static func isWordStart(_ byte: UInt8?) -> Bool {
        guard let byte else { return true }
        switch byte {
        case 0x20, 0x09, 0x28, 0x5B, 0x3A, 0x7C: return true
        default: return false
        }
    }

    /// The same set plus ")", "]", ".", ",", "!".
    private static func isWordEnd(_ byte: UInt8?) -> Bool {
        guard let byte else { return true }
        switch byte {
        case 0x20, 0x09, 0x3A, 0x28, 0x29, 0x5B, 0x5D, 0x2E, 0x2C, 0x21, 0x7C: return true
        default: return false
        }
    }
}

/// "7s", "2m 05s", "1h 04m".
enum ForgeLogDuration {
    static func text(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        func two(_ value: Int) -> String { value < 10 ? "0\(value)" : "\(value)" }
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m \(two(total % 60))s" }
        return "\(total / 3600)h \(two((total % 3600) / 60))m"
    }
}

/// A job's name as the name of a shared file: one path component without controls.
enum ForgeLogFileName {
    static func name(for job: String) -> String {
        let leaf = job.replacingOccurrences(of: "\\", with: "/").components(separatedBy: "/").last ?? ""
        let safe = String(leaf.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init).joined().prefix(120))
        return (safe.isEmpty || safe.allSatisfy { $0 == "." } ? "log" : safe) + ".txt"
    }
}
