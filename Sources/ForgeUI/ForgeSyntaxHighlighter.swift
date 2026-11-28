import Foundation

/// Lightweight, line-oriented highlighting for code and Markdown.
public enum ForgeSyntaxHighlighter {
    public enum Language: String, CaseIterable, Sendable {
        case plain, swift, kotlin, typescript, javascript, python, go, rust
        case json, yaml, shell, markdown

        /// Finds a grammar from a file extension.
        public init(fileExtension: String) {
            switch fileExtension.lowercased() {
            case "swift": self = .swift
            case "kt", "kts": self = .kotlin
            case "ts", "tsx", "mts", "cts": self = .typescript
            case "js", "jsx", "mjs", "cjs": self = .javascript
            case "py", "pyw", "pyi": self = .python
            case "go": self = .go
            case "rs": self = .rust
            case "json", "jsonl", "ndjson": self = .json
            case "yaml", "yml": self = .yaml
            case "sh", "bash", "zsh", "fish": self = .shell
            case "md", "markdown", "mdx": self = .markdown
            default: self = .plain
            }
        }

        public init(path: String) {
            self.init(fileExtension: (path as NSString).pathExtension)
        }

        /// Finds a grammar from the language label on a Markdown code fence.
        public init(fence: String) {
            let name = fence.split(whereSeparator: \.isWhitespace).first?.lowercased() ?? ""
            self = Language(rawValue: name) ?? Language(fileExtension: name)
        }
    }

    public enum Kind: Hashable, Sendable {
        case plain, keyword, string, number, comment, type, punctuation
    }

    public struct Token: Equatable, Sendable {
        public let text: String
        public let kind: Kind
    }

    /// Tokenizes one line. Large lines fall back to a single plain token.
    public static func highlight(_ line: String, language: Language) -> [Token] {
        guard !line.isEmpty else { return [] }
        guard let pattern = patterns[language], line.utf8.prefix(8001).count <= 8000,
              line.prefix(2001).count <= 2000 else {
            return [Token(text: line, kind: .plain)]
        }
        var tokens: [Token] = []
        var start = line.startIndex
        pattern.enumerateMatches(in: line, range: NSRange(line.startIndex..., in: line)) { match, _, _ in
            guard let match, let range = Range(match.range, in: line) else { return }
            if start < range.lowerBound {
                tokens.append(Token(text: String(line[start..<range.lowerBound]), kind: .plain))
            }
            let kinds: [Kind] = [.comment, .string, .number, .keyword, .type, .punctuation]
            let group = kinds.indices.first { match.range(at: $0 + 1).location != NSNotFound }
            tokens.append(Token(text: String(line[range]), kind: group.map { kinds[$0] } ?? .plain))
            start = range.upperBound
        }
        if start < line.endIndex {
            tokens.append(Token(text: String(line[start...]), kind: .plain))
        }
        return tokens
    }

    private static let patterns: [Language: NSRegularExpression] = {
        let never = #"(?!)"#
        let cComment = #"//.*|/\*[^*]*+(?:\*(?!/)[^*]*+)*(?:\*/|$)"#
        let quoted = #""(?:\\.|[^"\\])*+(?:"|$)|'(?:\\.|[^'\\])*+(?:'|$)"#
        let backtick = #"\x60(?:\\.|[^\x60\\])*+(?:\x60|$)"#
        let number = #"\b(?:0[xX][0-9A-Fa-f_]+|0[bB][01_]+|0[oO][0-7_]+|\d[\d_]*(?:\.[\d_]+)?(?:[eE][+-]?[\d_]+)?)\b"#
        let type = #"\b[A-Z][\p{L}\p{N}_]*\b"#
        let punctuation = #"[\[\]{}().,:;=<>!&|+*/%?@#^~\\-]"#

        let javascript = "async await break case catch class const continue debugger default delete do else export extends false finally for from function if import in instanceof let new null of return static super switch this throw true try typeof undefined var void while with yield"
        let rules: [(Language, String, String, String, Bool)] = [
            (.swift, cComment, quoted, "actor any as associatedtype async await break case catch class continue default defer deinit do else enum extension fallthrough false fileprivate for func guard if import in init inout internal is let nil open operator private protocol public repeat rethrows return self some static struct subscript super switch throw throws true try typealias var where while", true),
            (.kotlin, cComment, quoted, "as break by catch class companion continue data do else enum false finally for fun if import in interface internal is null object open override package private protected public return sealed super suspend this throw true try typealias val var when where while", true),
            (.typescript, cComment, quoted + "|" + backtick, javascript + " abstract any as boolean declare enum implements infer interface keyof module namespace never number private protected public readonly satisfies string type unknown", true),
            (.javascript, cComment, quoted + "|" + backtick, javascript, true),
            (.python, "#.*", quoted, "and as assert async await break class continue def del elif else except False finally for from global if import in is lambda None nonlocal not or pass raise return True try while with yield", true),
            (.go, cComment, quoted + "|" + backtick, "break case chan const continue default defer else fallthrough false for func go goto if import interface map nil package range return select struct switch true type var", true),
            (.rust, cComment, quoted, "as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while", true),
            (.json, never, #""(?:\\.|[^"\\])*+(?:"|$)"#, "false null true", false),
            (.yaml, #"(?<!\S)#.*"#, quoted, "false null true yes no on off False Null True", false),
            (.shell, #"(?<!\S)#.*"#, quoted + "|" + backtick, "case do done elif else esac export fi for function if in local readonly return select then time until while", false),
            (.markdown, #"<!--.*?(?:-->|$)"#, backtick, "", false),
        ]
        return Dictionary(uniqueKeysWithValues: rules.map { language, comment, string, words, types in
            let keywords = words.isEmpty ? never : #"\b(?:"# + words.replacingOccurrences(of: " ", with: "|") + #")\b"#
            let punct = language == .markdown ? #"[\[\]()#>*_!~\\-]"# : punctuation
            let groups = [comment, string, number, keywords, types ? type : never, punct]
            let pattern = groups.map { "(" + $0 + ")" }.joined(separator: "|")
            // All patterns are constant grammars defined above.
            return (language, try! NSRegularExpression(pattern: pattern))
        })
    }()
}
