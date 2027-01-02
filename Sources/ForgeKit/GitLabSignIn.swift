import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A GitLab access token with the one-use token that renews it.
public struct GitLabGrant: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let accessToken: String
    public let refreshToken: String
    public let expiresAt: Date

    /// Without the tokens, so a log line cannot hold them.
    public var description: String { "GitLabGrant(expires \(expiresAt))" }
    public var debugDescription: String { description }
}

/// Signs in to a GitLab instance in the browser, with PKCE and no secret.
/// Open `url`, then give the address GitLab returns to to `grant(from:session:)`.
/// One value is one sign-in attempt.
public struct GitLabSignIn: Sendable {
    public let url: URL
    private let instance: URL
    private let clientID: String
    private let redirectURI: String
    private let verifier: String
    private let state: String

    public init(instance: URL, clientID: String, redirectURI: String, scope: String = "api") throws {
        guard !clientID.isEmpty else { throw GitLabError.authorizationRejected }
        self.instance = try GitLabHTTP.instance(instance)
        self.clientID = clientID
        self.redirectURI = redirectURI
        verifier = GitboyPKCE.random()
        state = GitboyPKCE.random()
        let query = [("client_id", clientID), ("redirect_uri", redirectURI), ("response_type", "code"), ("scope", scope),
                     ("state", state), ("code_challenge", GitboyPKCE.challenge(verifier)), ("code_challenge_method", "S256")]
        guard let url = URL(string: self.instance.absoluteString + "/oauth/authorize?"
            + query.map { $0.0 + "=" + GitLabHTTP.escape($0.1) }.joined(separator: "&")) else { throw GitLabError.invalidAddress }
        self.url = url
    }

    private func code(in callback: URL) -> String? {
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              let expected = URLComponents(string: redirectURI),
              parts.scheme == expected.scheme, parts.host == expected.host, parts.port == expected.port,
              parts.path == expected.path, parts.user == nil, parts.password == nil, parts.fragment == nil else { return nil }
        let states = parts.queryItems?.filter { $0.name == "state" } ?? []
        let codes = parts.queryItems?.filter { $0.name == "code" } ?? []
        guard states.count == 1, states[0].value == state, codes.count == 1, let code = codes[0].value, !code.isEmpty else { return nil }
        return code
    }

    /// Whether `callback` answers this attempt and not an older one or somebody else's.
    public func matches(_ callback: URL) -> Bool { code(in: callback) != nil }

    public func grant(from callback: URL, session: URLSession) async throws -> GitLabGrant {
        guard let code = code(in: callback) else { throw GitLabError.authorizationRejected }
        return try await Self.exchange(instance: instance, session: session, fields: [
            ("grant_type", "authorization_code"), ("client_id", clientID), ("redirect_uri", redirectURI),
            ("code", code), ("code_verifier", verifier)
        ])
    }

    /// Both tokens change; save the result before using it. Only `.authorizationRejected`
    /// means the sign-in is over; every other failure can pass.
    public static func refresh(_ refreshToken: String, instance: URL, clientID: String, redirectURI: String,
                               session: URLSession) async throws -> GitLabGrant {
        try await exchange(instance: GitLabHTTP.instance(instance), session: session, fields: [
            ("grant_type", "refresh_token"), ("client_id", clientID), ("redirect_uri", redirectURI),
            ("refresh_token", refreshToken)
        ])
    }

    private static func exchange(instance: URL, session: URLSession, fields: [(String, String)]) async throws -> GitLabGrant {
        struct Reply: Decodable {
            let access_token: String
            let refresh_token: String
            let expires_in: TimeInterval
        }
        guard let url = URL(string: instance.absoluteString + "/oauth/token") else { throw GitLabError.invalidAddress }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(fields.map { $0.0 + "=" + GitLabHTTP.escape($0.1) }.joined(separator: "&").utf8)
        let (data, http) = try await GitLabHTTP.send(request, session: session)
        guard (200..<300).contains(http.statusCode) else {
            let error = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            switch http.statusCode {
            case 401: throw GitLabError.authorizationRejected
            case 400 where error == "invalid_grant": throw GitLabError.authorizationRejected
            case 429:
                throw GitLabError.rateLimited(retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
            default: throw GitLabError.server(status: http.statusCode, message: nil)
            }
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw GitLabError.invalidResponse }
        return GitLabGrant(accessToken: reply.access_token, refreshToken: reply.refresh_token,
                           expiresAt: Date().addingTimeInterval(reply.expires_in))
    }
}
