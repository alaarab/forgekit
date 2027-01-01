import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension GitboyClient {
    public func tree(in repo: ForgeRepo, ref: String?, path: String) async throws -> [ForgeTreeEntry] {
        let entries = try await codeJSON(GitboyTree.self, in: repo, route: "tree",
                                         query: codeQuery(ref: ref ?? repo.defaultBranch, path: path))
        return try entries.entries.map { try $0.entry() }
    }

    public func file(in repo: ForgeRepo, ref: String?, path: String, maxBytes: Int) async throws -> ForgeFileContent {
        guard repo.host == host else { throw ForgeError.invalidHost }
        guard maxBytes > 0, !path.isEmpty else {
            throw ForgeError.validation("A file path and a positive byte limit are required.")
        }
        let revision = ref ?? repo.defaultBranch
        let response = try await transport.sendBounded(Self.repoPath(repo) + "/media",
                                                       query: codeQuery(ref: revision, path: path),
                                                       bearer: authorization(), limit: maxBytes)
        return ForgeFileContent(path: path, ref: revision, size: response.size,
                                data: response.data, isTruncated: response.isTruncated)
    }

    public func readme(in repo: ForgeRepo, ref: String?) async throws -> ForgeFileContent? {
        guard repo.host == host else { throw ForgeError.invalidHost }
        let cap = ForgeFileContent.defaultMaxBytes
        let bearer = try authorization()
        let revision = ref ?? repo.defaultBranch
        // Only the resource response can establish that the README is missing.
        let response = try await transport.sendBounded(Self.repoPath(repo) + "/readme", query: codeQuery(ref: revision),
                                                       bearer: bearer, limit: cap * 6 + 32 * 1024, allowMissing: true)
        if response.http.statusCode == 404 { return nil }
        guard !response.isTruncated else { throw ForgeError.invalidResponse }
        let blob = try decodeCode(GitboyReadme.self, from: response.data)
        guard (0...cap).contains(blob.size) else { throw ForgeError.invalidResponse }
        let data: Data
        switch blob.encoding {
        case "base64":
            data = try forgeDecodeBase64(blob.content, size: blob.size)
        case "utf-8":
            guard blob.content.utf8.count == blob.size else { throw ForgeError.invalidResponse }
            data = Data(blob.content.utf8)
        default:
            throw ForgeError.invalidResponse
        }
        return ForgeFileContent(path: blob.path, ref: revision, size: blob.size,
                                data: data, isTruncated: false)
    }

    public func branches(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeBranch> {
        var query = [URLQueryItem(name: "details", value: "true")]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let page = try await codeJSON(GitboyBranches.self, in: repo, route: "branches", query: query)
        return ForgePage(items: page.branches.map {
            ForgeBranch(name: $0.name, sha: $0.commitSHA, isDefault: $0.isDefault, isProtected: $0.isProtected)
        }, next: page.nextCursor?.isEmpty == false ? page.nextCursor : nil)
    }

    public func tags(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeTag> {
        // The server returns all tags, in Git ref order.
        let start = try codeIndex(cursor, default: 0, range: 0...Int.max)
        let all = try await codeJSON(GitboyTags.self, in: repo, route: "tags").tags
        let remaining = all.dropFirst(start)
        let items = remaining.prefix(50).map { ForgeTag(name: $0.name, sha: $0.commitSHA) }
        let next = remaining.count > items.count ? String(start + items.count) : nil
        return ForgePage(items: items, next: next)
    }

    public func commits(in repo: ForgeRepo, ref: String?, path: String?,
                        cursor: String?) async throws -> ForgePage<ForgeCommit> {
        let pageNumber = try codeIndex(cursor, default: 1, range: 1...1_000_000)
        var query = codeQuery(ref: ref, path: path)
        query.append(URLQueryItem(name: "page", value: String(pageNumber)))
        let page = try await codeJSON(GitboyCommits.self, in: repo, route: "commits", query: query)
        let next = page.commits.count == page.perPage && pageNumber < 1_000_000 ? String(pageNumber + 1) : nil
        return ForgePage(items: page.commits.map(\.commit), next: next)
    }

    public func commit(in repo: ForgeRepo, sha: String) async throws -> ForgeCommitDetail {
        let segment: String
        do {
            segment = try GitHubHTTPTransport.encodePath(sha)
        } catch {
            throw ForgeError.validation("A commit ID is required.")
        }
        let detail = try await codeJSON(GitboyCommitDetail.self, in: repo, route: "commit/\(segment)")
        return ForgeCommitDetail(commit: detail.commit.commit, diff: detail.diffTooLarge == true ? nil : detail.diff)
    }

    private func codeQuery(ref: String?, path: String? = nil) -> [URLQueryItem] {
        var query: [URLQueryItem] = []
        if let ref { query.append(URLQueryItem(name: "ref", value: ref)) }
        if let path, !path.isEmpty { query.append(URLQueryItem(name: "path", value: path)) }
        return query
    }

    private func codeIndex(_ cursor: String?, default initial: Int, range: ClosedRange<Int>) throws -> Int {
        guard let cursor else { return initial }
        guard let index = Int(cursor), range.contains(index) else {
            throw ForgeError.validation("Invalid code browsing cursor.")
        }
        return index
    }

    private func codeJSON<T: Decodable>(_ type: T.Type, in repo: ForgeRepo, route: String,
                                        query: [URLQueryItem] = []) async throws -> T {
        guard repo.host == host else { throw ForgeError.invalidHost }
        let (data, _) = try await transport.send(Self.repoPath(repo) + "/" + route,
                                                query: query, bearer: authorization())
        return try decodeCode(type, from: data)
    }

    private func decodeCode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard let value = try? JSONDecoder().decode(type, from: data) else { throw ForgeError.invalidResponse }
        return value
    }
}

private struct GitboyTree: Decodable {
    struct Entry: Decodable {
        let name: String
        let path: String
        let type: String
        let mode: String
        let size: Int?
        let sha: String

        func entry() throws -> ForgeTreeEntry {
            let kind: ForgeTreeEntry.Kind
            switch type {
            case "tree": kind = .dir
            case "blob": kind = mode == "120000" ? .symlink : .file
            case "commit": kind = .submodule
            default: throw ForgeError.invalidResponse
            }
            return ForgeTreeEntry(name: name, path: path, kind: kind, size: size, sha: sha)
        }
    }

    let entries: [Entry]
}

private struct GitboyReadme: Decodable {
    let path: String
    let size: Int
    let encoding: String
    let content: String
}

private struct GitboyBranches: Decodable {
    struct Branch: Decodable {
        let name: String
        let commitSHA: String
        let isDefault: Bool
        let isProtected: Bool

        enum CodingKeys: String, CodingKey {
            case name
            case commitSHA = "commit_sha"
            case isDefault = "default"
            case isProtected = "protected"
        }
    }

    let branches: [Branch]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case branches
        case nextCursor = "next_cursor"
    }
}

private struct GitboyTags: Decodable {
    struct Tag: Decodable {
        let name: String
        let commitSHA: String

        enum CodingKeys: String, CodingKey {
            case name
            case commitSHA = "commit_sha"
        }
    }

    let tags: [Tag]
}

private struct GitboyCommits: Decodable {
    let commits: [GitboyCommit]
    let perPage: Int

    enum CodingKeys: String, CodingKey {
        case commits
        case perPage = "per_page"
    }
}

private struct GitboyCommit: Decodable {
    let sha: String
    let message: String
    let authorName: String
    let authorEmail: String
    let authoredAt: String
    let committedAt: String
    let parents: [String]

    enum CodingKeys: String, CodingKey {
        case sha, message, parents
        case authorName = "author_name"
        case authorEmail = "author_email"
        case authoredAt = "authored_at"
        case committedAt = "committed_at"
    }

    var commit: ForgeCommit {
        ForgeCommit(sha: sha, message: message, authorName: authorName, authorEmail: authorEmail,
                    authoredAt: ISO8601Dates.parse(authoredAt), committedAt: ISO8601Dates.parse(committedAt),
                    parents: parents)
    }
}

private struct GitboyCommitDetail: Decodable {
    let commit: GitboyCommit
    let diff: String
    let diffTooLarge: Bool?

    enum CodingKeys: String, CodingKey {
        case diff
        case diffTooLarge = "diff_too_large"
    }

    init(from decoder: Decoder) throws {
        commit = try GitboyCommit(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        diff = try values.decode(String.self, forKey: .diff)
        diffTooLarge = try values.decodeIfPresent(Bool.self, forKey: .diffTooLarge)
    }
}
