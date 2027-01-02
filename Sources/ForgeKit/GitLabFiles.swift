import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum GitLabError: Error, Equatable, Sendable, LocalizedError {
    /// The file changed on GitLab since the version the write names.
    case conflict(path: String)
    case tooLarge(limit: Int)
    case rateLimited(retryAfter: TimeInterval?)
    case server(status: Int, message: String?)
    case noDefaultBranch
    case authorizationRejected
    case invalidAddress
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .conflict(let path): return "\(path) changed on GitLab while editing."
        case .tooLarge(let limit): return "This file exceeds the \(limit / 1_048_576) MiB file limit."
        case .rateLimited: return "GitLab is limiting requests. Try again in a moment."
        case .server(let status, let message):
            return "GitLab returned HTTP \(status)" + (message.map { " – " + $0 } ?? "") + "."
        case .noDefaultBranch: return "Choose a GitLab project with an existing default branch."
        case .authorizationRejected: return "GitLab did not accept the authorization. Check the app settings or sign in again."
        case .invalidAddress: return "Enter the HTTPS address of your GitLab instance."
        case .invalidResponse: return "GitLab sent a response this app couldn't read."
        }
    }
}

/// GitLab as a store of files, for apps that keep their data in a repository.
/// The owner is the full group path; an empty owner lets the name be a project ID.
public struct GitLabFiles: Sendable {
    public struct Project: Equatable, Sendable {
        public let owner: String
        public let name: String
        public let defaultBranch: String
        public let canPush: Bool
    }

    public struct Entry: Equatable, Sendable {
        public let path: String
        public let type: String
        public let id: String
    }

    public struct File: Equatable, Sendable {
        public let data: Data
        public let id: String
    }

    public struct Commit: Equatable, Sendable {
        public let id: String
        public let date: Date
    }

    /// The Files API confirms a write without naming its commit, so `commit`
    /// is only set when the file already had this content.
    public struct Receipt: Equatable, Sendable {
        public let blob: String?
        public let commit: String?
    }

    public typealias BlobID = @Sendable (_ content: Data, _ matching: String?) -> String

    private let base: URL
    private let session: URLSession
    private let blobID: BlobID
    private let beforeRequest: @Sendable (_ isWrite: Bool) throws -> Void
    private let credential: @Sendable () async throws -> String

    /// - Parameters:
    ///   - instance: The HTTPS address people open, with its path if it has one.
    ///   - blobID: Git's identity for a file, in the hash `matching` uses: SHA-256 for a
    ///     64-digit identity, otherwise SHA-1.
    ///   - beforeRequest: Runs right before every request and may throw to refuse it.
    ///   - credential: Asked before every request, so it may renew.
    public init(instance: URL, session: URLSession, blobID: @escaping BlobID,
                beforeRequest: @escaping @Sendable (_ isWrite: Bool) throws -> Void = { _ in },
                credential: @escaping @Sendable () async throws -> String) throws {
        base = try GitLabHTTP.instance(instance).appendingPathComponent("api/v4", isDirectory: true)
        self.session = session
        self.blobID = blobID
        self.beforeRequest = beforeRequest
        self.credential = credential
    }

    // MARK: Requests

    private func request(_ path: String, query: [(String, String)] = [], method: String = "GET",
                         body: Data? = nil, limit: Int? = nil) async throws -> (Data, HTTPURLResponse) {
        let token = try await credential()
        guard var url = URLComponents(string: base.absoluteString + path) else { throw GitLabError.invalidResponse }
        if !query.isEmpty {
            url.percentEncodedQuery = query.map { $0.0 + "=" + GitLabHTTP.escape($0.1) }.joined(separator: "&")
        }
        guard let target = url.url else { throw GitLabError.invalidResponse }
        var request = URLRequest(url: target)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        try beforeRequest(method != "GET" && method != "HEAD")
        let (data, http) = try await GitLabHTTP.send(request, session: session, limit: limit)
        let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
        if http.statusCode == 429 || (http.statusCode == 403 && wait != nil) { throw GitLabError.rateLimited(retryAfter: wait) }
        return (data, http)
    }

    private func check(_ data: Data, _ http: HTTPURLResponse) throws {
        guard !(200..<300).contains(http.statusCode) else { return }
        let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
        throw GitLabError.server(status: http.statusCode, message: message)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw GitLabError.invalidResponse }
    }

    private func get<T: Decodable>(_ path: String, as type: T.Type) async throws -> T {
        let (data, http) = try await request(path)
        try check(data, http)
        return try decode(type, data)
    }

    private func pages<T: Decodable>(_ path: String, as type: T.Type, query: [(String, String)]) async throws -> [T] {
        var page = 1
        var all: [T] = []
        while true {
            let (data, http) = try await request(path, query: query + [("per_page", "100"), ("page", String(page))])
            try check(data, http)
            let batch = try decode([T].self, data)
            all += batch
            if batch.isEmpty { return all }
            // GitLab.com can leave the paging headers out; a full page then means there may be another.
            guard let next = http.value(forHTTPHeaderField: "X-Next-Page") else {
                if batch.count < 100 { return all }
                page += 1
                continue
            }
            if next.isEmpty { return all }
            guard let number = Int(next), number > page else { throw GitLabError.invalidResponse }
            page = number
        }
    }

    private func repository(_ owner: String, _ name: String) throws -> String {
        try "projects/" + GitLabHTTP.segment(owner.isEmpty ? name : owner + "/" + name) + "/repository"
    }

    // MARK: Reading

    public func project(_ path: String) async throws -> Project {
        struct Reply: Decodable {
            struct Permissions: Decodable {
                struct Access: Decodable { let access_level: Int }
                let project_access: Access?
                let group_access: Access?
            }
            let path_with_namespace: String
            let default_branch: String?
            let archived: Bool?
            let permissions: Permissions?
        }
        let reply = try await get("projects/" + GitLabHTTP.segment(path), as: Reply.self)
        guard let branch = reply.default_branch, !branch.isEmpty else { throw GitLabError.noDefaultBranch }
        guard let slash = reply.path_with_namespace.lastIndex(of: "/") else { throw GitLabError.invalidResponse }
        let level = max(reply.permissions?.project_access?.access_level ?? 0,
                        reply.permissions?.group_access?.access_level ?? 0)
        // 30 is GitLab's Developer role, the lowest that may push.
        return Project(owner: String(reply.path_with_namespace[..<slash]),
                       name: String(reply.path_with_namespace[reply.path_with_namespace.index(after: slash)...]),
                       defaultBranch: branch, canPush: reply.archived != true && level >= 30)
    }

    public func head(owner: String, repo: String, branch: String) async throws -> String {
        struct Reply: Decodable {
            struct Tip: Decodable { let id: String }
            let commit: Tip
        }
        return try await get(repository(owner, repo) + "/branches/" + GitLabHTTP.segment(branch), as: Reply.self).commit.id
    }

    public func tree(owner: String, repo: String, ref: String) async throws -> [Entry] {
        struct Reply: Decodable { let id: String; let type: String; let path: String }
        let entries = try await pages(repository(owner, repo) + "/tree", as: Reply.self,
                                      query: [("ref", ref), ("recursive", "true")])
        // The same path twice means the pages moved while they were read.
        guard Set(entries.map(\.path)).count == entries.count else { throw GitLabError.invalidResponse }
        return entries.map { Entry(path: $0.path, type: $0.type, id: $0.id) }
    }

    /// A file's bytes by its identity. Larger than `limit` throws `.tooLarge`.
    public func blob(owner: String, repo: String, id: String, limit: Int) async throws -> Data {
        let path = try repository(owner, repo) + "/blobs/" + GitLabHTTP.segment(id) + "/raw"
        let (data, http) = try await request(path, limit: limit)
        try check(data, http)
        return data
    }

    /// nil when the file is not there at `ref`.
    public func file(owner: String, repo: String, path: String, ref: String) async throws -> File? {
        struct Reply: Decodable { let blob_id: String; let content: String; let encoding: String }
        let (data, http) = try await request(repository(owner, repo) + "/files/" + GitLabHTTP.segment(path),
                                             query: [("ref", ref)])
        if http.statusCode == 404 { return nil }
        try check(data, http)
        let reply = try decode(Reply.self, data)
        guard reply.encoding == "base64",
              let bytes = Data(base64Encoded: reply.content, options: .ignoreUnknownCharacters) else {
            throw GitLabError.invalidResponse
        }
        return File(data: bytes, id: reply.blob_id)
    }

    public func commits(owner: String, repo: String, branch: String, since: Date?) async throws -> [Commit] {
        struct Reply: Decodable { let id: String; let committed_date: String }
        var query = [("ref_name", branch)]
        if let since { query.append(("since", ISO8601Dates.string(from: since))) }
        return try await pages(repository(owner, repo) + "/commits", as: Reply.self, query: query).map {
            guard let date = ISO8601Dates.parse($0.committed_date) else { throw GitLabError.invalidResponse }
            return Commit(id: $0.id, date: date)
        }
    }

    // MARK: Writing

    private struct Revision: Equatable {
        let blob: String
        let commit: String
    }

    private func revision(_ path: String, branch: String) async throws -> Revision? {
        let (data, http) = try await request(path, query: [("ref", branch)], method: "HEAD")
        if http.statusCode == 404 { return nil }
        try check(data, http)
        guard let blob = http.value(forHTTPHeaderField: "X-Gitlab-Blob-Id"),
              let commit = http.value(forHTTPHeaderField: "X-Gitlab-Last-Commit-Id") else { throw GitLabError.invalidResponse }
        return Revision(blob: blob, commit: commit)
    }

    /// Writes one file, or deletes it when `content` is nil. `replacing` is the identity of the
    /// version this replaces, nil for a new file; any other version there throws `.conflict`.
    @discardableResult
    public func write(owner: String, repo: String, path: String, branch: String, content: Data?,
                      message: String, replacing: String?) async throws -> Receipt {
        let endpoint = try repository(owner, repo) + "/files/" + GitLabHTTP.segment(path)
        let current = try await revision(endpoint, branch: branch)
        var format = current?.blob
        // A new file has no blob to show which hash the repository uses; its head does.
        if current == nil && (content == nil || replacing == nil) {
            format = try await head(owner: owner, repo: repo, branch: branch)
        }
        let desired = content.map { blobID($0, format) }
        if desired == current?.blob { return Receipt(blob: desired, commit: current?.commit) }
        guard current?.blob == replacing else { throw GitLabError.conflict(path: path) }
        var payload = ["branch": branch, "commit_message": message]
        if let content {
            payload["content"] = content.base64EncodedString()
            payload["encoding"] = "base64"
        }
        if let current { payload["last_commit_id"] = current.commit }
        let (data, http) = try await request(endpoint, method: content == nil ? "DELETE" : current == nil ? "POST" : "PUT",
                                             body: JSONSerialization.data(withJSONObject: payload))
        if http.statusCode == 409 { throw GitLabError.conflict(path: path) }
        // GitLab answers a plain 400 when the branch moved during the write, so the file itself is asked.
        if [400, 404].contains(http.statusCode), try await revision(endpoint, branch: branch) != current {
            throw GitLabError.conflict(path: path)
        }
        try check(data, http)
        return Receipt(blob: desired, commit: nil)
    }
}

enum GitLabHTTP {
    /// Credentials only go to an HTTPS address that carries nothing but a place.
    static func instance(_ url: URL) throws -> URL {
        guard url.scheme?.lowercased() == "https", ForgeHTTPOrigin(url) != nil,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              parts.query == nil, parts.fragment == nil else { throw GitLabError.invalidAddress }
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        guard let result = parts.url else { throw GitLabError.invalidAddress }
        return result
    }

    static func escape(_ value: String) -> String {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: plain) ?? ""
    }

    /// A whole path as one URL segment, the way GitLab names projects, branches and files.
    static func segment(_ value: String) throws -> String {
        guard value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !value.contains("\\"), value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw GitLabError.invalidResponse
        }
        return escape(value)
    }

    /// Redirects are never followed: the token and the body stay with the instance.
    static func send(_ request: URLRequest, session: URLSession, limit: Int? = nil) async throws -> (Data, HTTPURLResponse) {
        if let limit {
            // The caller's session, so a first sync of many files keeps its connection.
            let (bytes, response) = try await session.forgeBytes(for: request, delegate: ReviewWritePolicy())
            guard let http = response as? HTTPURLResponse else { throw GitLabError.invalidResponse }
            let most = (200..<300).contains(http.statusCode) ? limit : min(limit, 32_768)
            guard http.expectedContentLength <= Int64(most) else { throw GitLabError.tooLarge(limit: most) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < most else { throw GitLabError.tooLarge(limit: most) }
                data.append(byte)
            }
            return (data, http)
        }
        let (data, response) = try await session.forgeData(for: request, delegate: ReviewWritePolicy())
        guard let http = response as? HTTPURLResponse else { throw GitLabError.invalidResponse }
        return (data, http)
    }
}
