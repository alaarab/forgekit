import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Keeps redirects on the configured gitboy origin, including its scheme.
final class GitboyRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    private let origin: ForgeHTTPOrigin?

    init(host: ForgeHost) {
        self.origin = Self.origin(for: host)
        super.init()
    }

    static func allows(_ url: URL, host: ForgeHost) -> Bool {
        guard let origin = origin(for: host) else { return false }
        return ForgeHTTPOrigin(url) == origin
    }

    private static func origin(for host: ForgeHost) -> ForgeHTTPOrigin? {
        guard let address = ForgeHostAddress(host.domain.lowercased()) else { return nil }
        return ForgeHTTPOrigin(scheme: host.scheme, address: address)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard task.originalRequest?.url?.path != "/api/v1/auth/oauth/token",
              let origin, let url = request.url, ForgeHTTPOrigin(url) == origin else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// Path builders for gitboy links. Segments come from the server, so they are
/// percent-encoded instead of being pasted into a path.
enum GitboyURLs {
    static func web(host: ForgeHost, owner: String, name: String) -> URL {
        URL(string: "\(host.scheme)://\(host.domain)/\(segment(owner))/\(segment(name))") ?? host.webBase
    }

    static func avatar(host: ForgeHost, username: String) -> URL {
        URL(string: "\(host.scheme)://\(host.domain)/api/v1/users/\(segment(username))/avatar") ?? host.webBase
    }

    private static func segment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

/// An operation retains the sign-in it started with. Resolve its token at each send.
struct GitboyBearer: Sendable {
    let client: GitboyClient
    let generation: UUID

    func resolve(rejected: String? = nil) async throws -> String {
        try await client.resolve(generation, rejected: rejected)
    }
}

/// Shared request plumbing for gitboy's REST API: bearer auth, JSON accept,
/// origin-pinned redirects, and the contract's error mapping.
struct GitboyTransport: Sendable {
    let host: ForgeHost
    let session: URLSession
    private let redirects: GitboyRedirectPolicy

    init(host: ForgeHost, session: URLSession) {
        self.host = host
        self.session = session
        self.redirects = GitboyRedirectPolicy(host: host)
    }

    /// A 401 did not execute the request. Retry exactly once with a different bearer.
    func perform<T>(_ request: URLRequest, bearer: GitboyBearer?,
                    fetch: (URLRequest) async throws -> (T, HTTPURLResponse)) async throws -> (T, HTTPURLResponse, String?) {
        var request = request
        let token = try await bearer?.resolve()
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (value, http) = try await fetch(request)
        if let bearer { try await bearer.client.checkGeneration(bearer.generation) }
        if http.statusCode == 401, let bearer, let token {
            let next = try await bearer.resolve(rejected: token)
            if next != token {
                request.setValue("Bearer \(next)", forHTTPHeaderField: "Authorization")
                let (retry, answer) = try await fetch(request)
                try await bearer.client.checkGeneration(bearer.generation)
                return (retry, answer, next)
            }
        }
        return (value, http, token)
    }

    /// `validate: false` lets device-flow polling read an expected 400 body
    /// (authorization_pending, slow_down, …) instead of throwing on it.
    ///
    /// `limit` bounds the answer in bytes. Sign-in talks to an address a
    /// person typed, before anything says it is a gitboy server, so its
    /// answers are read up to a small limit and no further.
    func send(_ path: String, method: String = "GET",
              query: [URLQueryItem] = [],
              body: Data? = nil,
              bearer: GitboyBearer?,
              validate: Bool = true,
              limit: Int? = nil) async throws -> (Data, HTTPURLResponse) {
        let (data, http, _) = try await sendWithToken(path, method: method, query: query, body: body,
                                                      bearer: bearer, validate: validate, limit: limit)
        return (data, http)
    }

    /// Optional comments and checks can be unavailable. An account change or
    /// failed renewal must still end the enclosing operation.
    func optionalData(_ path: String, query: [URLQueryItem] = [], bearer: GitboyBearer) async throws -> Data? {
        let request = try makeRequest(path, method: "GET", query: query, body: nil)
        do {
            let (data, http, _) = try await perform(request, bearer: bearer) { request in
                do { return try await read(request, limit: nil) }
                catch {
                    try Task.checkCancellation()
                    throw OptionalResourceUnavailable()
                }
            }
            return (200..<300).contains(http.statusCode) ? data : nil
        } catch is OptionalResourceUnavailable {
            return nil
        }
    }

    private struct OptionalResourceUnavailable: Error {}

    func sendWithToken(_ path: String, method: String = "GET", query: [URLQueryItem] = [],
                       body: Data? = nil, bearer: GitboyBearer?, validate: Bool = true,
                       limit: Int? = nil) async throws -> (Data, HTTPURLResponse, String?) {
        let request = try makeRequest(path, method: method, query: query, body: body)
        let (data, http, token) = try await perform(request, bearer: bearer) { request in
            try await read(request, limit: limit)
        }
        if validate, !(200..<300).contains(http.statusCode) {
            throw Self.error(status: http.statusCode, headers: http, data: data)
        }
        return (data, http, token)
    }

    private func read(_ request: URLRequest, limit: Int?) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        if let limit {
            let (bytes, answer) = try await session.forgeBytes(for: request, delegate: redirects)
            var read = Data()
            for try await byte in bytes {
                read.append(byte)
                if read.count > limit { throw GitboySignInError.responseTooLarge }
            }
            data = read
            response = answer
        } else {
            (data, response) = try await session.forgeData(for: request, delegate: redirects)
        }
        guard let http = response as? HTTPURLResponse else { throw ForgeError.invalidResponse }
        return (data, http)
    }

    func sendBounded(_ path: String, query: [URLQueryItem], bearer: GitboyBearer,
                     limit: Int, allowMissing: Bool = false, log: Bool = false) async throws -> ForgeBoundedResponse {
        var request = try makeRequest(path, method: "GET", query: query, body: nil)
        if log { request.setValue("text/plain", forHTTPHeaderField: "Accept") }
        let (response, http, _) = try await perform(request, bearer: bearer) { request in
            let result = try await session.forgeBoundedResponse(for: request, limit: limit,
                                                               keepingTail: log, redirects: redirects)
            return (result, result.http)
        }
        guard (200..<300).contains(http.statusCode) || (allowMissing && http.statusCode == 404) else {
            throw Self.error(status: http.statusCode, headers: http, data: response.data)
        }
        return response
    }

    func makeRequest(_ path: String, method: String, query: [URLQueryItem], body: Data?) throws -> URLRequest {
        // Not appendingPathComponent: query strings would be percent-encoded.
        guard let base = URL(string: path, relativeTo: host.apiBase)?.absoluteURL,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw ForgeError.invalidResponse
        }
        if !query.isEmpty {
            components.queryItems = query
            // URLComponents leaves plus signs literal, but the server decodes them as spaces.
            components.percentEncodedQuery = components.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url, GitboyRedirectPolicy.allows(url, host: host) else {
            throw ForgeError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        return request
    }

    static func error(status: Int, headers: HTTPURLResponse, data: Data) -> ForgeError {
        GitboyFailure(data).error(status: status, headers: headers)
    }

    static func message(from data: Data) -> String {
        GitboyFailure(data).message
    }
}

/// Keep the discriminator separate from display text. Only legacy responses
/// without a code can identify an error by its wording.
struct GitboyFailure: Sendable {
    let code: String?
    private let requiredScope: String?
    let message: String
    let details: [String]

    init(_ data: Data) {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        code = json?["code"] as? String
        requiredScope = (json?["required_scope"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = (json?["error_description"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = description.flatMap { $0.isEmpty ? nil : $0 }
            ?? (json?["error"] as? String) ?? (json?["message"] as? String) ?? ""
        message = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        details = ((json?["details"] as? [Any]) ?? []).compactMap { $0 as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var headChanged: Bool {
        if let code { return code == "pr_head_changed" }
        return message.lowercased().hasPrefix("pull request head changed")
    }

    var targetChanged: Bool {
        if let code { return code == "pr_target_changed" }
        return message.lowercased().hasPrefix("pull request target changed")
    }

    func error(status: Int, headers: HTTPURLResponse) -> ForgeError {
        switch status {
        case 401:
            return .unauthorized(message.isEmpty ? "The server rejected this token." : message)
        case 403:
            if code == "token_scope_required" { return .missingScope(scopeName ?? "") }
            if code == nil, let scopeName { return .missingScope(scopeName) }
            return .unauthorized(message.isEmpty ? "The server rejected this request." : message)
        case 404:
            return .notFound
        case 409:
            return .conflict(message)
        case 429:
            let until = headers.value(forHTTPHeaderField: "Retry-After")
                .flatMap(forgeRateLimitSeconds)
                .map { Date().addingTimeInterval($0) }
            return .rateLimited(until: until)
        default:
            return .server(status: status, message: message.isEmpty ? "request failed" : message)
        }
    }

    // Only a code-free response needs the legacy prefix to classify the error.
    private var scopeName: String? {
        if let requiredScope, !requiredScope.isEmpty { return requiredScope }
        let prefix = "Token requires "
        guard message.hasPrefix(prefix) else { return nil }
        let name = message.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return name.range(of: #"^[A-Za-z0-9_]+:[A-Za-z0-9_]+$"#, options: .regularExpression) == nil ? "" : name
    }
}

/// The user half of `GET user`. Kept private to the forge layer: screens see
/// `ForgeUser`, which both hosts produce.
struct GitboyUserDTO: Decodable, Sendable {
    let username: String
    let displayName: String?

    enum CodingKeys: String, CodingKey {
        case username
        case displayName = "display_name"
    }

    func forgeUser(host: ForgeHost) -> ForgeUser {
        ForgeUser(login: username, displayName: displayName,
                  avatarURL: GitboyURLs.avatar(host: host, username: username))
    }
}

/// One repo in `GET repos`. `isPrivate` is deliberately "not public": the
/// internal visibility must not be shown as a public repo.
struct GitboyRepoDTO: Decodable, Sendable {
    let ownerUsername: String
    let name: String
    let description: String?
    let visibility: String
    let defaultBranch: String
    let isArchived: Bool
    let pushedAt: String?
    let createdAt: String?

    enum CodingKeys: String, CodingKey {
        case name, description, visibility
        case ownerUsername = "owner_username"
        case defaultBranch = "default_branch"
        case isArchived = "is_archived"
        case pushedAt = "pushed_at"
        case createdAt = "created_at"
    }

    func forgeRepo(host: ForgeHost) -> ForgeRepo {
        ForgeRepo(host: host,
                  owner: ownerUsername,
                  name: name,
                  description: description,
                  isPrivate: visibility != "public",
                  defaultBranch: defaultBranch,
                  isArchived: isArchived,
                  updatedAt: ISO8601Dates.parse(pushedAt) ?? ISO8601Dates.parse(createdAt),
                  webURL: GitboyURLs.web(host: host, owner: ownerUsername, name: name))
    }
}

struct GitboyReposPage: Decodable, Sendable {
    let items: [GitboyRepoDTO]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursor = "next_cursor"
    }
}

/// A self-hosted gitboy instance. Thin: the transport does the request work,
/// this type only knows where the two read endpoints are and what they return.
public actor GitboyClient: Forge {
    public nonisolated let host: ForgeHost
    nonisolated let rerunSupport = GitboyRerunSupport()
    public nonisolated var capabilities: ForgeCapabilities {
        rerunSupport.enabled ? ForgeCapabilities.gitboy.union(.rerunWholeRun) : .gitboy
    }

    /// Internal, not private: the pulls extension in another file reads these.
    let transport: GitboyTransport
    var token: String?
    private var signIn: GitboySession?
    nonisolated let watchers = ForgeWatchers()
    private var invalidated = false
    private var generation = UUID()

    /// Pass the store containing this account to persist rotations across launches.
    public init(credential: ForgeCredential, store: (any ForgeCredentialStoring)? = nil,
                session: URLSession = GitHubHTTPTransport.privateSession(),
                onExpiry: (@Sendable (Date) -> Void)? = nil) {
        let transport = GitboyTransport(host: credential.host, session: session)
        self.host = credential.host
        self.transport = transport
        self.signIn = GitboySession(credential, transport: transport, store: store, onExpiry: onExpiry)
    }

    public init(host: ForgeHost, token: String?, session: URLSession = GitHubHTTPTransport.privateSession()) {
        self.host = host
        self.token = token
        self.transport = GitboyTransport(host: host, session: session)
    }

    public func setToken(_ token: String?) {
        guard !invalidated else { return }
        if signIn != nil || self.token != token {
            generation = UUID()
            watchers.signOut()
            rerunSupport.enabled = false
        }
        signIn = nil
        self.token = token
    }

    /// Drops the token permanently and ends active live logs and watches.
    /// Later calls fail with `.notSignedIn`.
    public func invalidate() {
        invalidated = true
        generation = UUID()
        signIn = nil
        rerunSupport.enabled = false
        token = nil
        watchers.signOut()
    }

    public func currentUser() async throws -> ForgeUser {
        let bearer = try authorization()
        let (data, _) = try await transport.send("user", bearer: bearer)
        guard let user = try? JSONDecoder().decode(GitboyUserDTO.self, from: data) else {
            throw ForgeError.invalidResponse
        }
        return user.forgeUser(host: host)
    }

    public func repos(cursor: String?, query: String?) async throws -> ForgePage<ForgeRepo> {
        var items = [
            URLQueryItem(name: "paginated", value: "true"),
            URLQueryItem(name: "limit", value: "50"),
        ]
        if let cursor, !cursor.isEmpty {
            items.append(URLQueryItem(name: "cursor", value: cursor))
        }
        if let query, !query.isEmpty {
            items.append(URLQueryItem(name: "query", value: query))
        }
        let bearer = try authorization()
        let (data, _) = try await transport.send("repos", query: items, bearer: bearer)
        guard let page = try? JSONDecoder().decode(GitboyReposPage.self, from: data) else {
            throw ForgeError.invalidResponse
        }
        let repos = page.items.map { $0.forgeRepo(host: host) }
        // An empty cursor is "no more pages", the same as null.
        let next = (page.nextCursor?.isEmpty == false) ? page.nextCursor : nil
        return ForgePage(items: repos, next: next)
    }

    func checkSession(_ session: UUID) throws {
        try Task.checkCancellation()
        guard watchers.session == session else { throw ForgeError.notSignedIn }
    }

    /// Keep every read in a multi-request operation on its original sign-in,
    /// including when a failed request might trigger a fallback.
    func sessionData(_ path: String, query: [URLQueryItem] = [], session: UUID) async throws -> Data {
        try checkSession(session)
        let data: Data
        do {
            data = try await transport.send(path, query: query, bearer: authorization()).0
        } catch let error as ForgeSessionError {
            throw error
        } catch {
            try checkSession(session)
            throw error
        }
        try checkSession(session)
        return data
    }

    /// The same, for a resource whose absence is no error. A failed sign-in still is.
    func optionalSessionData(_ path: String, query: [URLQueryItem] = [], session: UUID) async throws -> Data? {
        try checkSession(session)
        let data = try await transport.optionalData(path, query: query, bearer: authorization())
        try checkSession(session)
        return data
    }

    /// Checks the expiry and shares any renewal with pending requests.
    public func currentCredential() async throws -> ForgeCredential {
        if let token, !token.isEmpty {
            return ForgeCredential(host: host, token: token, user: nil, scopes: [], expiresAt: nil, source: .pastedToken)
        }
        return try await credential(rejected: nil)
    }

    private func credential(rejected: String?, checkStore: Bool = false) async throws -> ForgeCredential {
        try Task.checkCancellation()
        guard let signIn else { throw ForgeError.notSignedIn }
        guard host.kind == .gitboy else { throw ForgeError.invalidHost }
        do {
            let result = try await signIn.credential(rejected: rejected, checkStore: checkStore)
            try Task.checkCancellation()
            guard self.signIn === signIn else { throw ForgeError.notSignedIn }
            return result
        } catch ForgeError.notSignedIn {
            if await signIn.isSignedOut, self.signIn === signIn { invalidate() }
            throw ForgeError.notSignedIn
        } catch ForgeSessionError.refreshRefused {
            if self.signIn === signIn { invalidate() }
            throw ForgeSessionError.refreshRefused
        }
    }

    func authorization() throws -> GitboyBearer {
        try Task.checkCancellation()
        guard signIn != nil || token?.isEmpty == false else { throw ForgeError.notSignedIn }
        return GitboyBearer(client: self, generation: generation)
    }

    fileprivate func checkGeneration(_ expected: UUID) throws {
        try Task.checkCancellation()
        guard generation == expected else { throw ForgeError.notSignedIn }
    }

    fileprivate func resolve(_ expected: UUID, rejected: String?) async throws -> String {
        try checkGeneration(expected)
        if let token { return token }
        let bearer = try await credential(rejected: rejected).token
        guard !bearer.isEmpty, generation == expected else { throw ForgeError.notSignedIn }
        return bearer
    }

    func rotated(_ bearer: GitboyBearer, since token: String) async throws -> Bool {
        guard generation == bearer.generation, signIn != nil else { return false }
        return try await credential(rejected: nil, checkStore: true).token != token
    }
}
