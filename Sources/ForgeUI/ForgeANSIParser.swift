/// Decodes terminal styles without depending on a platform color type.
public enum ForgeANSIParser {
    public enum Color: Hashable, Sendable {
        case indexed(UInt8)
        case rgb(UInt8, UInt8, UInt8)
    }

    public struct Style: Hashable, Sendable {
        public var foreground: Color?
        public var background: Color?
        public var bold = false
        public var dim = false
        public var italic = false
        public var underline = false

        public init() {}
    }

    public struct Run: Equatable, Sendable {
        public internal(set) var text: String
        public let style: Style
    }

    /// Strips terminal controls and models carriage return as a move to column zero.
    /// A shorter overwrite leaves the original suffix in place.
    public static func parse(_ text: String, startingWith initialStyle: Style = Style()) -> [Run] {
        var style = initialStyle
        var output: [Run] = []
        var line: [Run] = []
        var cells: [(Character, Style)]?
        var column = 0

        func append(_ text: String, style: Style, to runs: inout [Run]) {
            guard !text.isEmpty else { return }
            if runs.last?.style == style {
                runs[runs.count - 1].text += text
            } else {
                runs.append(Run(text: text, style: style))
            }
        }

        func flushLine() {
            if let cells {
                var text = ""
                var current = cells.first?.1 ?? Style()
                for (character, style) in cells {
                    if style != current {
                        append(text, style: current, to: &output)
                        text = ""
                        current = style
                    }
                    text.append(character)
                }
                append(text, style: current, to: &output)
            } else {
                for run in line { append(run.text, style: run.style, to: &output) }
            }
            line.removeAll(keepingCapacity: true)
            cells = nil
        }

        scan(text[...], style: &style) { event, style in
            switch event {
            case .text(let text):
                if cells != nil {
                    for character in text {
                        if column < cells!.count {
                            cells![column] = (character, style)
                        } else {
                            cells!.append((character, style))
                        }
                        column += 1
                    }
                } else {
                    append(String(text), style: style, to: &line)
                }
            case .returnToStart:
                if cells == nil {
                    cells = line.flatMap { run in run.text.map { ($0, run.style) } }
                }
                column = 0
            case .newline:
                flushLine()
                append("\n", style: style, to: &output)
            }
        }
        flushLine()
        return output
    }

    static func updateStyle(_ text: Substring, _ style: inout Style) {
        scan(text, style: &style) { _, _ in }
    }

    private enum Event {
        case text(Substring), returnToStart, newline
    }

    private static func scan(_ text: Substring, style: inout Style,
                             emit: (Event, Style) -> Void) {
        let scalars = text.unicodeScalars
        var index = scalars.startIndex
        var start = index

        while index < scalars.endIndex {
            let scalar = scalars[index].value
            if scalar == 9 || (scalar >= 32 && !(127...159).contains(scalar)) {
                scalars.formIndex(after: &index)
                continue
            }
            if start < index { emit(.text(text[start..<index]), style) }
            scalars.formIndex(after: &index)
            switch scalar {
            case 10: emit(.newline, style)
            case 13:
                if index == scalars.endIndex || scalars[index].value != 10 {
                    emit(.returnToStart, style)
                }
            case 27:
                if index < scalars.endIndex {
                    let next = scalars[index].value
                    switch next {
                    case 0x5b, 0x5d, 0x50, 0x58, 0x5e, 0x5f:
                        scalars.formIndex(after: &index)
                        if next == 0x5b {
                            consumeCSI(scalars, index: &index, style: &style)
                        } else {
                            consumeString(scalars, index: &index, bellTerminates: next == 0x5d)
                        }
                    case 0x20...0x7e:
                        while index < scalars.endIndex, (0x20...0x2f).contains(scalars[index].value) {
                            scalars.formIndex(after: &index)
                        }
                        if index < scalars.endIndex, (0x30...0x7e).contains(scalars[index].value) {
                            scalars.formIndex(after: &index)
                        }
                    default: break
                    }
                }
            case 0x9b: consumeCSI(scalars, index: &index, style: &style)
            case 0x90, 0x98, 0x9d, 0x9e, 0x9f:
                consumeString(scalars, index: &index, bellTerminates: scalar == 0x9d)
            default: break
            }
            start = index
        }
        if start < index { emit(.text(text[start..<index]), style) }
    }

    private static func consumeCSI(_ scalars: Substring.UnicodeScalarView,
                                   index: inout String.Index, style: inout Style) {
        let start = index
        while index < scalars.endIndex {
            let byte = scalars[index].value
            if (0x40...0x7e).contains(byte) {
                if byte == 0x6d {
                    applySGR(String(scalars[start..<index]), to: &style)
                }
                scalars.formIndex(after: &index)
                return
            }
            guard (0x20...0x3f).contains(byte) else { return }
            scalars.formIndex(after: &index)
        }
    }

    private static func consumeString(_ scalars: Substring.UnicodeScalarView,
                                      index: inout String.Index, bellTerminates: Bool) {
        while index < scalars.endIndex {
            let value = scalars[index].value
            scalars.formIndex(after: &index)
            if value == 0x9c || (bellTerminates && value == 7) { return }
            if value == 27, index < scalars.endIndex, scalars[index].value == 0x5c {
                scalars.formIndex(after: &index)
                return
            }
        }
    }

    private static func applySGR(_ parameters: String, to style: inout Style) {
        if parameters.isEmpty {
            style = Style()
            return
        }
        guard parameters.utf8.allSatisfy({ (48...59).contains($0) }) else { return }
        let fields = parameters.split(separator: ";", omittingEmptySubsequences: false)
        var index = 0
        while index < fields.count {
            let parts = fields[index].split(separator: ":", omittingEmptySubsequences: false)
            let first = parts.first ?? ""
            guard let code = Int(first.isEmpty ? "0" : first) else {
                index += 1
                continue
            }
            index += 1

            if code == 38 || code == 48 || code == 58 {
                let color: Color?
                if parts.count > 1 {
                    let values = parts.dropFirst()
                    let mode = values.first.flatMap { Int($0) }
                    let components = values.dropFirst()
                    // The colon form can carry a color-space field before RGB.
                    let rgb = mode == 2 && components.count == 4 ? components.dropFirst() : components
                    color = extendedColor(mode: mode, components: rgb)
                } else if index < fields.count {
                    let mode = Int(fields[index])
                    index += 1
                    let count = mode == 2 ? 3 : mode == 5 ? 1 : 0
                    let end = min(index + count, fields.count)
                    color = extendedColor(mode: mode, components: fields[index..<end])
                    index = end
                } else {
                    color = nil
                }
                if let color, code == 38 { style.foreground = color }
                if let color, code == 48 { style.background = color }
                continue
            }

            switch code {
            case 0: style = Style()
            case 1: style.bold = true
            case 2: style.dim = true
            case 3: style.italic = true
            case 4, 21: style.underline = true
            case 22: style.bold = false; style.dim = false
            case 23: style.italic = false
            case 24: style.underline = false
            case 30...37: style.foreground = .indexed(UInt8(code - 30))
            case 39: style.foreground = nil
            case 40...47: style.background = .indexed(UInt8(code - 40))
            case 49: style.background = nil
            case 90...97: style.foreground = .indexed(UInt8(code - 82))
            case 100...107: style.background = .indexed(UInt8(code - 92))
            default: break
            }
        }
    }

    private static func extendedColor(mode: Int?, components: ArraySlice<Substring>) -> Color? {
        let bytes = components.compactMap { UInt8($0) }
        guard bytes.count == components.count else { return nil }
        switch (mode, bytes.count) {
        case (5, 1): return .indexed(bytes[0])
        case (2, 3): return .rgb(bytes[0], bytes[1], bytes[2])
        default: return nil
        }
    }
}
