import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A small URLSession-backed GitHub REST transport: exactly the requests
/// `GitHubForge` makes, with a bearer token and origin-pinned redirects.
///
/// This is the client ForgeKit can use alone. An app with GitHub requests of
/// its own builds them on the public `request`
/// and `get` in an extension, so there is one copy of the auth, redirect and
/// throttling rules. An app's existing client can conform to
/// `GitHubTransport` instead; see `PHRENKIT_ADAPTER.md`.
public actor GitHubHTTPTransport: GitHubTransport {
    /// Trailing slash matters: relative paths resolve against it directly,
    /// avoiding `//`-doubling from appendingPathComponent normalization.
    public static let apiBase = URL(string: "https://api.github.com/")!

    private let session: URLSession
    private var token: String?
    private var expiryWarning: ForgeExpiryWarning?
    private var credential: ForgeCredential?

    private(set) var generation = UUID()
    @TaskLocal private static var operationGeneration: UUID?
    nonisolated let watchers = ForgeWatchers()
    /// Runs before every request; throwing refuses it. An app's demo mode
    /// uses this to keep sample screens off the network.
    private let preflight: (@Sendable () throws -> Void)?
    /// ETag cache for conditional requests: an answer of 304 does not count
    /// against the REST rate limit.
    private var etags: [String: String] = [:]

    public init(credential: ForgeCredential, session: URLSession = GitHubHTTPTransport.privateSession(),
                onExpiry: (@Sendable (Date) -> Void)? = nil,
                preflight: (@Sendable () throws -> Void)? = nil) throws {
        guard credential.host == .github else { throw ForgeError.invalidHost }
        self.session = session
        self.token = credential.token
        self.preflight = preflight
        self.credential = credential
        expiryWarning = ForgeExpiryWarning(credential, handler: onExpiry)
    }

    public init(session: URLSession = GitHubHTTPTransport.privateSession(), token: String? = nil,
                preflight: (@Sendable () throws -> Void)? = nil) {
        self.session = session
        self.token = token
        self.preflight = preflight
    }

    /// The same session, exposed to the other transport extensions (job logs
    /// need it for the credential-free signed-blob fetch).
    var networkSession: URLSession { session }

    /// GitHub credentials and responses must never enter the disk URL cache.
    public nonisolated static func privateSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    public func setToken(_ token: String?) {
        if self.token != token {
            expiryWarning = nil
            credential = nil
            generation = UUID()
            watchers.signOut()
        }
        self.token = token
        // An ETag belongs to what the old token could see.
        etags.removeAll()
    }

    func checkGeneration(_ expected: UUID) throws {
        guard generation == expected else { throw GitHubError.notAuthenticated }
    }

    /// Keep an operation's account across actor hops, including the gap
    /// between reading a pull's node ID and submitting its mutation.
    func withCredential<T: Sendable>(reviewWrite: Bool = false,
                                     _ work: @Sendable () async throws -> T) async throws -> T {
        let expected = Self.operationGeneration ?? generation
        try checkGeneration(expected)
        let result = try await Self.$operationGeneration.withValue(expected, operation: work)
        // A validated review write has already succeeded under the original account.
        if !reviewWrite { try checkGeneration(expected) }
        return result
    }

    // MARK: - Request plumbing

    /// Dynamic values are path data, never URL syntax. In particular, Git
    /// permits `#` and `%` in branch names; resolving those raw reads another
    /// ref while contents writes still use the original branch from JSON.
    public static func encodePath(_ value: String, nested: Bool = false) throws -> String {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard (nested || parts.count == 1),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !value.contains("\\"), value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw GitHubError.invalidResponse
        }
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return try parts.map { part in
            guard let encoded = String(part).addingPercentEncoding(withAllowedCharacters: unreserved) else {
                throw GitHubError.invalidResponse
            }
            return encoded
        }.joined(separator: "/")
    }

    public static func repoPath(owner: String, repo: String) throws -> String {
        try "repos/\(encodePath(owner))/\(encodePath(repo))"
    }

    /// `method`/`path` are carried into the error so `errorDescription` can
    /// explain a 403/404 as the token-scope problem it usually is.
    public static func ensureOK(_ http: HTTPURLResponse, data: Data,
                         method: String = "GET", path: String? = nil) throws {
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
            throw GitHubError.http(status: http.statusCode, message: message ?? "request failed",
                                   method: method, path: path)
        }
    }

    /// One authenticated API request. The answer is returned whatever its
    /// status (throttling aside), so a caller can read a 304, a 404 or a 409
    /// as the outcome it is; `ensureOK` turns the rest into errors.
    ///
    /// `etagKey` makes the request conditional: the ETag last seen under that
    /// key is sent as `If-None-Match`, and the new one is remembered. A 304
    /// has no body, so the caller keeps what the last 200 carried.
    @discardableResult
    public func request(_ path: String, method: String = "GET",
                        accept: String = "application/vnd.github+json",
                        etagKey: String? = nil,
                        body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        let expected = generation
        let req = try makeRequest(path, method: method, accept: accept, etagKey: etagKey, body: body)
        let (data, response) = try await session.forgeData(for: req, delegate: GitHubRedirectPolicy.shared)
        try checkGeneration(expected)
        guard let http = response as? HTTPURLResponse else { throw GitHubError.invalidResponse }

        try Self.checkRateLimit(http, data: data)
        if let etagKey, let etag = http.value(forHTTPHeaderField: "Etag") {
            etags[etagKey] = etag
        }
        return (data, http)
    }

    /// Preflight failures are definite. Once handed to URLSession a lost answer is ambiguous.
    func reviewWrite(_ path: String, body: Data, status: Int) async throws -> Data {
        let expected = generation
        var req = try makeRequest(path, method: "POST", accept: "application/vnd.github+json",
                                  etagKey: nil, body: body)
        req.httpBodyStream = InputStream(data: body)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.forgeData(for: req, delegate: ReviewWritePolicy())
            try checkGeneration(expected)
        } catch {
            throw ForgeSubmissionUncertain()
        }
        guard let http = response as? HTTPURLResponse, http.statusCode != 408, http.statusCode < 500 else {
            throw ForgeSubmissionUncertain()
        }
        try Self.checkRateLimit(http, data: data)
        try Self.ensureOK(http, data: data, method: "POST", path: path)
        guard http.statusCode == status else { throw ForgeSubmissionUncertain() }
        return data
    }

    func boundedRequest(_ path: String, accept: String, limit: Int,
                        keepingTail: Bool = false) async throws -> ForgeBoundedResponse {
        let expected = generation
        let request = try makeRequest(path, method: "GET", accept: accept, etagKey: nil, body: nil)
        let response = try await session.forgeBoundedResponse(for: request, limit: limit, keepingTail: keepingTail,
                                                              redirects: GitHubRedirectPolicy.shared)
        try checkGeneration(expected)
        try Self.checkRateLimit(response.http, data: response.data)
        return response
    }

    private func makeRequest(_ path: String, method: String, accept: String,
                             etagKey: String?, body: Data?) throws -> URLRequest {
        try Task.checkCancellation()
        try preflight?()
        if let credential { expiryWarning?.check(credential) }
        if let expected = Self.operationGeneration { try checkGeneration(expected) }
        guard let token else { throw GitHubError.notAuthenticated }
        // Not appendingPathComponent — several paths carry query strings
        // ("?recursive=1"), which it would percent-encode.
        guard let url = URL(string: path, relativeTo: Self.apiBase)?.absoluteURL,
              GitHubRedirectPolicy.allows(url) else {
            throw GitHubError.invalidResponse
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(accept, forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let etagKey, let etag = etags[etagKey] {
            req.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        return req
    }

    private static func checkRateLimit(_ http: HTTPURLResponse, data: Data) throws {
        if http.statusCode == 403 || http.statusCode == 429,
           let throttled = Self.rateLimitError(http, data: data) {
            throw throttled
        }
    }

    /// GitHub throttles in three shapes, and only one of them zeroes the
    /// remaining counter:
    ///
    /// - primary limit: 403/429 with `x-ratelimit-remaining: 0`
    /// - secondary ("abuse") limit: 403/429 with a **non-zero** remaining, a
    ///   `retry-after` header and a "secondary rate limit" message
    /// - 429 without either header
    ///
    /// `x-ratelimit-reset` rides *every* response, so it is read for timing
    /// but never used as the signal — treating its presence as throttling
    /// would relabel every permissions 403 as a rate limit.
    public static func rateLimitError(_ http: HTTPURLResponse, data: Data) -> GitHubError? {
        let reset = http.value(forHTTPHeaderField: "x-ratelimit-reset")
            .flatMap(forgeRateLimitSeconds)
            .map { Date(timeIntervalSince1970: $0) }
        let retryAfter = http.value(forHTTPHeaderField: "retry-after").flatMap(forgeRateLimitSeconds)

        if http.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0" {
            return .rateLimited(resetAt: reset, retryAfter: retryAfter)
        }
        if let retryAfter {
            // The reset header describes the hourly window, not this backoff.
            return .rateLimited(resetAt: Date().addingTimeInterval(retryAfter), retryAfter: retryAfter)
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if !(json?["code"] is String), let message = (json?["message"] as? String)?.lowercased(),
           message.contains("secondary rate limit") || message.contains("abuse detection") {
            return .rateLimited(resetAt: reset, retryAfter: nil)
        }
        if http.statusCode == 429 {
            return .rateLimited(resetAt: reset, retryAfter: nil)
        }
        return nil
    }

    public func get<T: Decodable>(_ path: String, as type: T.Type) async throws -> T {
        let (data, http) = try await request(path)
        try Self.ensureOK(http, data: data, path: path)
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Identity + repos

    public func currentUser() async throws -> GitHubUser {
        try await get("user", as: GitHubUser.self)
    }

    /// Most recently pushed repos visible to the token (owner + collaborator + org).
    public func listRepos(page: Int = 1, perPage: Int = 100) async throws -> [GitHubRepo] {
        try await get("user/repos?sort=pushed&per_page=\(perPage)&page=\(page)&affiliation=owner,collaborator,organization_member",
                      as: [GitHubRepo].self)
    }
}
