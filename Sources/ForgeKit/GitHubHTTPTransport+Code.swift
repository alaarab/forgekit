import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension GitHubHTTPTransport: GitHubCodeTransport {
    private static let rawContentsMediaType = "application/vnd.github.raw+json"
    private static let jsonMediaType = "application/vnd.github+json"

    public func tree(in repo: ForgeRepo, ref: String?, path: String) async throws -> [ForgeTreeEntry] {
        let route = try Self.contentsRoute(in: repo, path: path)
        let revision = ref ?? repo.defaultBranch
        let entries = try await get(Self.withQuery(route, [("ref", revision)]), as: [GitHubTreeEntry].self)
        return try entries.map { try $0.entry() }
    }

    public func file(in repo: ForgeRepo, ref: String?, path: String, maxBytes: Int) async throws -> ForgeFileContent {
        let expected = generation
        guard maxBytes > 0, !path.isEmpty else {
            throw ForgeError.validation("A file path and a positive byte limit are required.")
        }
        let route = try Self.contentsRoute(in: repo, path: path)
        let revision = ref ?? repo.defaultBranch
        let endpoint = Self.withQuery(route, [("ref", revision)])
        let file = try await inlineFile(endpoint, maxBytes: maxBytes, accept: "application/vnd.github.object+json")
        if let result = try file?.preview(ref: revision, maxBytes: maxBytes) { return result }
        try checkGeneration(expected)
        return try await rawFile(endpoint, path: file?.path ?? path, ref: revision, maxBytes: maxBytes)
    }

    public func readme(in repo: ForgeRepo, ref: String?) async throws -> ForgeFileContent? {
        let expected = generation
        let route = try Self.repoPath(repo) + "/readme"
        let revision = ref ?? repo.defaultBranch
        let endpoint = Self.withQuery(route, [("ref", revision)])
        let maxBytes = ForgeFileContent.defaultMaxBytes
        do {
            guard let file = try await inlineFile(endpoint, maxBytes: maxBytes, accept: Self.jsonMediaType) else {
                throw ForgeError.invalidResponse
            }
            if let result = try file.preview(ref: revision, maxBytes: maxBytes) { return result }
            let contents = try Self.contentsRoute(in: repo, path: file.path)
            try checkGeneration(expected)
            return try await rawFile(Self.withQuery(contents, [("ref", revision)]), path: file.path,
                                     ref: revision, maxBytes: maxBytes)
        } catch ForgeError.notFound {
            return nil
        }
    }

    public func branches(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeBranch> {
        let route = try Self.repoPath(repo) + "/branches"
        let (branches, next) = try await codePage([GitHubBranch].self, route: route, cursor: cursor)
        return ForgePage(items: branches.map {
            ForgeBranch(name: $0.name, sha: $0.commit.sha, isDefault: $0.name == repo.defaultBranch,
                        isProtected: $0.isProtected)
        }, next: next)
    }

    public func tags(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeTag> {
        let route = try Self.repoPath(repo) + "/tags"
        let (tags, next) = try await codePage([GitHubTag].self, route: route, cursor: cursor)
        return ForgePage(items: tags.map { ForgeTag(name: $0.name, sha: $0.commit.sha) }, next: next)
    }

    public func commits(in repo: ForgeRepo, ref: String?, path: String?,
                        cursor: String?) async throws -> ForgePage<ForgeCommit> {
        let route = try Self.repoPath(repo) + "/commits"
        let (commits, next) = try await codePage([GitHubCommit].self, route: route,
                                                 filters: [("sha", ref), ("path", path)], cursor: cursor)
        return ForgePage(items: commits.map(\.value), next: next)
    }

    public func commit(in repo: ForgeRepo, sha: String) async throws -> ForgeCommitDetail {
        let expected = generation
        let route = try Self.repoPath(repo) + "/commits/"
        let detail = try await get(route + Self.encodePath(sha), as: GitHubCommit.self)
        // Use the returned SHA for the diff even if the caller passed a moving ref.
        try checkGeneration(expected)
        let diffRoute = try route + Self.encodePath(detail.sha)
        let (data, http) = try await request(diffRoute, accept: "application/vnd.github.diff")
        try Self.ensureOK(http, data: data, path: diffRoute)
        return ForgeCommitDetail(commit: detail.value, diff: String(decoding: data, as: UTF8.self))
    }

    private static func repoPath(_ repo: ForgeRepo) throws -> String {
        guard repo.host == .github else { throw ForgeError.invalidHost }
        return try repoPath(owner: repo.owner, repo: repo.name)
    }

    private static func contentsRoute(in repo: ForgeRepo, path: String) throws -> String {
        let root = try repoPath(repo) + "/contents"
        return path.isEmpty ? root : try root + "/" + encodePath(path, nested: true)
    }

    private static func withQuery(_ route: String, _ fields: [(String, String?)]) -> String {
        let query = fields.compactMap { name, value in value.map { "\(name)=\(queryValue($0))" } }
        return query.isEmpty ? route : route + "?" + query.joined(separator: "&")
    }

    private func inlineFile(_ endpoint: String, maxBytes: Int, accept: String) async throws -> GitHubInlineFile? {
        // GitHub inlines at most 1 MiB. Allow for base64, line breaks and JSON metadata.
        let limit = min(maxBytes, ForgeFileContent.defaultMaxBytes) * 7 / 5 + 16 * 1024
        let response = try await boundedRequest(endpoint, accept: accept, limit: limit)
        if response.http.statusCode == 404 { throw ForgeError.notFound }
        try Self.ensureOK(response.http, data: response.data, path: endpoint)
        guard !response.isTruncated else { return nil }
        return try JSONDecoder().decode(GitHubInlineFile.self, from: response.data)
    }

    private func rawFile(_ endpoint: String, path: String, ref: String,
                         maxBytes: Int) async throws -> ForgeFileContent {
        let response = try await boundedRequest(endpoint, accept: Self.rawContentsMediaType, limit: maxBytes)
        if response.http.statusCode == 404 { throw ForgeError.notFound }
        try Self.ensureOK(response.http, data: response.data, path: endpoint)
        return ForgeFileContent(path: path, ref: ref, size: response.size,
                                data: response.data, isTruncated: response.isTruncated)
    }

    private func codePage<T: Decodable>(_ type: T.Type, route: String, filters: [(String, String?)] = [],
                                        cursor: String?) async throws -> (T, String?) {
        let page = cursor ?? "1"
        guard let pageNumber = Int(page), pageNumber > 0 else {
            throw ForgeError.validation("Invalid code browsing cursor.")
        }
        let endpoint = Self.withQuery(route, filters + [("per_page", "50"), ("page", page)])
        let (data, http) = try await request(endpoint)
        try Self.ensureOK(http, data: data, path: endpoint)
        return (try JSONDecoder().decode(type, from: data), Self.nextCodePage(http, after: pageNumber))
    }

    private static func nextCodePage(_ http: HTTPURLResponse, after current: Int) -> String? {
        guard let header = http.value(forHTTPHeaderField: "Link") else { return nil }
        for link in header.split(separator: ",") {
            let parts = link.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let target = parts.first, target.hasPrefix("<"), target.hasSuffix(">"),
                  parts.dropFirst().contains(#"rel="next""#),
                  let url = URL(string: String(target.dropFirst().dropLast())),
                  GitHubRedirectPolicy.allows(url),
                  let page = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                      .queryItems?.first(where: { $0.name == "page" })?.value,
                  let index = Int(page), index > current else { continue }
            // Only carry the page number forward, keeping the original route and filters.
            return String(index)
        }
        return nil
    }
}

private struct GitHubTreeEntry: Decodable {
    let name: String
    let path: String
    let type: String
    let size: Int?
    let sha: String?
    let isSubmodule: Bool

    enum CodingKeys: String, CodingKey {
        case name, path, type, size, sha
        case submoduleURL = "submodule_git_url"
        case downloadURL = "download_url"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        name = try fields.decode(String.self, forKey: .name)
        path = try fields.decode(String.self, forKey: .path)
        type = try fields.decode(String.self, forKey: .type)
        size = try fields.decodeIfPresent(Int.self, forKey: .size)
        sha = try fields.decodeIfPresent(String.self, forKey: .sha)
        let submoduleURL = try fields.decodeIfPresent(String.self, forKey: .submoduleURL)
        // Legacy directory responses describe a gitlink as a zero-byte file
        // with an explicitly null download URL.
        let gitlink = type == "file" && size == 0 && fields.contains(.downloadURL)
        isSubmodule = try submoduleURL != nil || (gitlink && fields.decodeNil(forKey: .downloadURL))
    }

    func entry() throws -> ForgeTreeEntry {
        let kind: ForgeTreeEntry.Kind
        if isSubmodule {
            kind = .submodule
        } else {
            guard let entryKind = ForgeTreeEntry.Kind(rawValue: type) else { throw ForgeError.invalidResponse }
            kind = entryKind
        }
        return ForgeTreeEntry(name: name, path: path, kind: kind,
                              size: kind == .dir || kind == .submodule ? nil : size, sha: sha)
    }
}

private struct GitHubInlineFile: Decodable {
    let type: String
    let path: String
    let size: Int
    let encoding: String?
    let content: String?

    func preview(ref: String, maxBytes: Int) throws -> ForgeFileContent? {
        guard size >= 0, type == "file" || type == "symlink" else {
            throw ForgeError.validation("The path does not name a file.")
        }
        guard size <= maxBytes, encoding != "none" else { return nil }
        if type == "symlink", encoding == nil { return nil }
        guard encoding == "base64", let content else { throw ForgeError.invalidResponse }
        let data = try forgeDecodeBase64(content, size: size)
        return ForgeFileContent(path: path, ref: ref, size: size, data: data, isTruncated: false)
    }
}

private struct GitHubCommitID: Decodable {
    let sha: String
}

private struct GitHubBranch: Decodable {
    let name: String
    let commit: GitHubCommitID
    let isProtected: Bool?

    enum CodingKeys: String, CodingKey {
        case name, commit
        case isProtected = "protected"
    }
}

private struct GitHubTag: Decodable {
    let name: String
    let commit: GitHubCommitID
}

private struct GitHubCommit: Decodable {
    struct Metadata: Decodable {
        struct Signature: Decodable {
            let name: String?
            let email: String?
            let date: String?
        }

        let message: String
        let author: Signature?
        let committer: Signature?
    }

    let sha: String
    let commit: Metadata
    let parents: [GitHubCommitID]

    var value: ForgeCommit {
        ForgeCommit(sha: sha, message: commit.message, authorName: commit.author?.name, authorEmail: commit.author?.email,
                    authoredAt: ISO8601Dates.parse(commit.author?.date), committedAt: ISO8601Dates.parse(commit.committer?.date),
                    parents: parents.map(\.sha))
    }
}
