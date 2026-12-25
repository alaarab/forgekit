/// An appendable UTF-8 line index. Text is sliced from one backing string on
/// demand, and ANSI state is stored only where it changes between lines.
public struct ForgeLogLines: Sendable {
    public struct Section: Equatable, Sendable {
        public let title: String
        public let startLine: Int
        /// The closing marker's line, or nil while the section is open.
        public internal(set) var endLine: Int?
    }

    private var text = ""
    private var starts = [0]
    private var style = ForgeANSIParser.Style()
    private var checkpoints: [(line: Int, style: ForgeANSIParser.Style)] = []
    private var sections: [Section] = []
    private var openSections: [Int] = []
    private var partialHasControl = false
    private var byteCount = 0

    public init(_ text: String = "") {
        append(text)
    }

    public var count: Int {
        starts.count - (starts.last == byteCount ? 1 : 0)
    }

    /// Groups in opening order. An unfinished final line can contain a marker.
    public var groups: [Section] {
        guard let last = starts.last, last < byteCount,
              let marker = Self.marker(slice(last, byteCount), hasControl: partialHasControl)
        else { return sections }
        var groups = sections
        var open = openSections
        Self.record(marker, at: count - 1, in: &groups, open: &open)
        return groups
    }

    /// A raw line without its LF or CRLF terminator.
    public subscript(line: Int) -> Substring {
        precondition((0..<count).contains(line), "Log line index out of range")
        let end = line + 1 < starts.count ? starts[line + 1] - 1 : byteCount
        return slice(starts[line], end, stripCR: line + 1 < starts.count)
    }

    /// ANSI runs for one line, with styles inherited from earlier lines.
    public func styledRuns(at line: Int) -> [ForgeANSIParser.Run] {
        var low = 0
        var high = checkpoints.count
        while low < high {
            let middle = low + (high - low) / 2
            if checkpoints[middle].line <= line {
                low = middle + 1
            } else {
                high = middle
            }
        }
        let initial = low == 0 ? ForgeANSIParser.Style() : checkpoints[low - 1].style
        return ForgeANSIParser.parse(String(self[line]), startingWith: initial)
    }

    /// Bounds live output, including a single very long unterminated line.
    /// On overflow, leave space for more chunks before rebuilding the index.
    @discardableResult
    public mutating func append(_ chunk: String, retainingLastBytes limit: Int) -> Bool {
        let limit = max(0, limit)
        let incoming = chunk.utf8.count
        if incoming <= limit, byteCount <= limit - incoming {
            append(chunk)
            return false
        }
        let keep = limit >= 4096 ? max(incoming, limit - limit / 8) : limit
        if incoming >= limit {
            let suffix = chunk.utf8.suffix(limit).drop { ($0 & 0xC0) == 0x80 }
            self = ForgeLogLines(String(decoding: suffix, as: UTF8.self))
        } else {
            let suffix = text.utf8.suffix(keep - incoming).drop { ($0 & 0xC0) == 0x80 }
            self = ForgeLogLines(String(decoding: suffix, as: UTF8.self))
            append(chunk)
        }
        return true
    }

    /// Indexes only new bytes. A partial line keeps its index across chunks.
    public mutating func append(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        text.append(chunk)
        text.makeContiguousUTF8()

        for byte in chunk.utf8 {
            if byte == 10 {
                finishLine(endingAt: byteCount)
                starts.append(byteCount + 1)
                partialHasControl = false
            } else if byte == 27 || byte == 0xc2 {
                // C1 control characters are encoded as C2 80 through C2 9F.
                partialHasControl = true
            }
            byteCount += 1
        }
    }

    private mutating func finishLine(endingAt end: Int) {
        let line = starts.count - 1
        let raw = slice(starts[line], end, stripCR: true)
        if partialHasControl {
            let previous = style
            ForgeANSIParser.updateStyle(raw, &style)
            if style != previous { checkpoints.append((line + 1, style)) }
        }
        if let marker = Self.marker(raw, hasControl: partialHasControl) {
            Self.record(marker, at: line, in: &sections, open: &openSections)
        }
    }

    private func slice(_ start: Int, _ end: Int, stripCR: Bool = false) -> Substring {
        let bytes = text.utf8
        let lower = bytes.index(bytes.startIndex, offsetBy: start)
        var upper = bytes.index(lower, offsetBy: end - start)
        if stripCR, lower < upper, bytes[bytes.index(before: upper)] == 13 {
            bytes.formIndex(before: &upper)
        }
        return text[lower..<upper]
    }

    private enum Marker {
        case start(String), end
    }

    private static func marker(_ raw: Substring, hasControl: Bool) -> Marker? {
        if hasControl {
            guard raw.contains("::group::") || raw.contains("::endgroup::")
                    || raw.contains("##[group]") || raw.contains("##[endgroup]") else { return nil }
        }
        let text = hasControl
            ? ForgeANSIParser.parse(String(raw)).map(\.text).joined()[...]
            : raw
        var line = text
        // GitHub's job logs can prefix the marker with an ISO 8601 timestamp.
        if line.utf8.starts(with: [50, 48]), let space = line.prefix(40).firstIndex(of: " "),
           line[..<space].hasSuffix("Z"), line[..<space].contains("T") {
            line = line[line.index(after: space)...]
        }
        for prefix in ["::group::", "##[group]"] where line.hasPrefix(prefix) {
            return .start(String(line.dropFirst(prefix.count)))
        }
        if line.hasPrefix("::endgroup::") || line.hasPrefix("##[endgroup]") {
            return .end
        }
        return nil
    }

    private static func record(_ marker: Marker, at line: Int,
                               in groups: inout [Section], open: inout [Int]) {
        switch marker {
        case .start(let title):
            open.append(groups.count)
            groups.append(Section(title: title, startLine: line))
        case .end:
            if let index = open.popLast() { groups[index].endLine = line }
        }
    }
}
