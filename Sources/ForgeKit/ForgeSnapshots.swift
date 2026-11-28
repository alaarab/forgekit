import Foundation

/// One working-tree change relative to the snapshot's base commit.
public enum ForgeSnapshotChange: Sendable, Hashable, Encodable {
    /// Write a UTF-8 file. A nil executable flag preserves an existing file's mode.
    case text(path: String, content: String, executable: Bool? = nil)
    /// Write a binary file.
    case binary(path: String, content: Data, executable: Bool? = nil)
    /// Write a blob already present in the base commit's tree.
    case blob(path: String, sha: String, executable: Bool? = nil)
    /// Remove an existing file.
    case delete(path: String)

    private enum CodingKeys: String, CodingKey {
        case path, content, encoding, executable, blob, delete
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .text(path, content, executable):
            try values.encode(path, forKey: .path)
            try values.encode(content, forKey: .content)
            try values.encode("utf-8", forKey: .encoding)
            try values.encodeIfPresent(executable, forKey: .executable)
        case let .binary(path, content, executable):
            try values.encode(path, forKey: .path)
            try values.encode(content.base64EncodedString(), forKey: .content)
            try values.encode("base64", forKey: .encoding)
            try values.encodeIfPresent(executable, forKey: .executable)
        case let .blob(path, sha, executable):
            try values.encode(path, forKey: .path)
            try values.encode(sha, forKey: .blob)
            try values.encodeIfPresent(executable, forKey: .executable)
        case let .delete(path):
            try values.encode(path, forKey: .path)
            try values.encode(true, forKey: .delete)
        }
    }
}
