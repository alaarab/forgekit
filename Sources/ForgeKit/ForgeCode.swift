import Foundation

/// An entry in a repository directory.
public struct ForgeTreeEntry: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case file, dir, symlink, submodule
    }

    public let name: String
    public let path: String
    public let kind: Kind
    public let size: Int?
    public let sha: String?

    public init(name: String, path: String, kind: Kind, size: Int? = nil, sha: String? = nil) {
        self.name = name
        self.path = path
        self.kind = kind
        self.size = size
        self.sha = sha
    }
}

/// A bounded prefix of a repository file.
public struct ForgeFileContent: Codable, Hashable, Sendable {
    public static let defaultMaxBytes = 1024 * 1024

    public let path: String
    public let ref: String
    /// Full file size in bytes, when reported or when the complete file was read.
    public let size: Int?
    public let data: Data
    public let isTruncated: Bool
    /// Whether the bytes read contain NUL or cannot be displayed as UTF-8.
    public var isBinary: Bool { text == nil }

    /// UTF-8 preview text. An incomplete character at the byte limit is dropped.
    public var text: String? {
        guard !data.contains(0) else { return nil }
        if let text = String(data: data, encoding: .utf8) { return text }
        guard isTruncated, let suffix = Self.incompleteUTF8Suffix(in: data) else { return nil }
        return String(data: data.dropLast(suffix), encoding: .utf8)
    }

    public init(path: String, ref: String, size: Int?, data: Data, isTruncated: Bool) {
        self.path = path
        self.ref = ref
        self.size = size
        self.data = data
        self.isTruncated = isTruncated
    }

    private static func incompleteUTF8Suffix(in data: Data) -> Int? {
        let tail = Array(data.suffix(3))
        guard let start = tail.lastIndex(where: { !(0x80...0xbf).contains($0) }) else { return nil }
        let lead = tail[start]
        let length = tail.count - start
        switch lead {
        case 0xc2...0xdf where length == 1:
            return length
        case 0xe0...0xef where length < 3, 0xf0...0xf4 where length < 4:
            if length > 1 {
                let second = tail[start + 1]
                if (lead == 0xe0 && second < 0xa0) || (lead == 0xed && second > 0x9f)
                    || (lead == 0xf0 && second < 0x90) || (lead == 0xf4 && second > 0x8f) {
                    return nil
                }
            }
            return length
        default:
            return nil
        }
    }
}

/// A branch and the commit at its tip.
public struct ForgeBranch: Codable, Hashable, Sendable {
    public let name: String
    public let sha: String
    public let isDefault: Bool?
    public let isProtected: Bool?

    public init(name: String, sha: String, isDefault: Bool? = nil, isProtected: Bool? = nil) {
        self.name = name
        self.sha = sha
        self.isDefault = isDefault
        self.isProtected = isProtected
    }
}

/// A tag and the commit it points to.
public struct ForgeTag: Codable, Hashable, Sendable {
    public let name: String
    public let sha: String

    public init(name: String, sha: String) {
        self.name = name
        self.sha = sha
    }
}

/// A commit as recorded in Git, including its parent commit IDs.
public struct ForgeCommit: Codable, Hashable, Sendable {
    public let sha: String
    public let message: String
    public let authorName: String?
    public let authorEmail: String?
    public let authoredAt: Date?
    public let committedAt: Date?
    public let parents: [String]

    public init(sha: String, message: String, authorName: String?, authorEmail: String?,
                authoredAt: Date?, committedAt: Date?, parents: [String]) {
        self.sha = sha
        self.message = message
        self.authorName = authorName
        self.authorEmail = authorEmail
        self.authoredAt = authoredAt
        self.committedAt = committedAt
        self.parents = parents
    }
}

/// A commit and its unified diff as supplied by the host.
public struct ForgeCommitDetail: Codable, Hashable, Sendable {
    public let commit: ForgeCommit
    /// Nil when the host omits an oversized diff.
    public let diff: String?

    public init(commit: ForgeCommit, diff: String?) {
        self.commit = commit
        self.diff = diff
    }
}

/// Decode inline file bytes only when their encoded length matches the bounded size.
func forgeDecodeBase64(_ content: String, size: Int) throws -> Data {
    let encoded = content.utf8.filter { $0 != 10 && $0 != 13 }
    let padding = encoded.suffix(2).filter { $0 == 61 }.count
    guard encoded.count % 4 == 0, encoded.count / 4 * 3 - padding == size,
          let data = Data(base64Encoded: Data(encoded)), data.count == size else {
        throw ForgeError.invalidResponse
    }
    return data
}
