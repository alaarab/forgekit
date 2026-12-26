import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum GitboyOAuthError: Error, Equatable, Sendable, LocalizedError {
    case invalidRedirect
    case invalidCallback
    case accessDenied
    case invalidGrant
    case invalidRequest
    case invalidScope

    public var errorDescription: String? {
        switch self {
        case .invalidRedirect: return "Use a private reverse-DNS scheme with a single slash."
        case .invalidCallback: return "The callback does not match this sign-in."
        case .accessDenied: return "Sign-in was denied."
        case .invalidGrant: return "The grant is invalid or expired. Sign in again."
        case .invalidRequest: return "The server rejected the token request."
        case .invalidScope: return "The requested permissions were not approved."
        }
    }
}

extension GitboyTransport {
    static let exchangeTimeout: Duration = .seconds(20)

    func exchange(_ fields: [String: String], source: ForgeCredential.Source,
                  deadline: ContinuousClock.Instant? = nil) async throws -> ForgeCredential {
        let end = deadline ?? ContinuousClock().now.advanced(by: Self.exchangeTimeout)
        guard end > ContinuousClock().now else { throw URLError(.timedOut) }
        let body = try JSONEncoder().encode(fields)
        let request = try makeRequest("auth/oauth/token", method: "POST", query: [], body: body)
        let result = try await session.forgeBoundedResponse(for: request, limit: GitboyDeviceFlow.responseLimit,
                                                            redirects: GitboyRedirectPolicy(host: host), deadline: end)
        guard !result.isTruncated else { throw GitboySignInError.responseTooLarge }
        let (data, http) = (result.data, result.http)
        if http.statusCode == 400 {
            let response = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            switch response?["error"] as? String {
            case "invalid_grant": throw GitboyOAuthError.invalidGrant
            case "invalid_scope": throw GitboyOAuthError.invalidScope
            default: throw GitboyOAuthError.invalidRequest
            }
        }
        guard http.statusCode == 200 else {
            // A grant endpoint must never reflect its request into an error.
            throw Self.error(status: http.statusCode, headers: http, data: Data())
        }
        guard let response = try? JSONDecoder().decode(GitboyTokenResponse.self, from: data),
              response.refreshToken != nil else { throw ForgeError.invalidResponse }
        return try response.credential(host: host, source: source)
    }
}

public enum GitboySignIn: Sendable {
    case browser(GitboyAuthorization)
    case device(GitboyDeviceCode)
}

extension GitboyDeviceFlow {
    /// Open the returned approval page in the system browser. Older instances
    /// without native sign-in return a device code to display and poll.
    public func startSignIn(redirectURI: String) async throws -> GitboySignIn {
        guard transport.host.kind == .gitboy else { throw ForgeError.invalidHost }
        guard redirectURI.utf8.count <= 512,
              redirectURI.range(of: #"\A[a-z][a-z0-9-]*(\.[a-z0-9-]+)+:/(?!/)[a-zA-Z0-9._~/-]*\z"#,
                                options: .regularExpression) != nil,
              !redirectURI.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw GitboyOAuthError.invalidRedirect
        }
        let verifier = GitboyPKCE.random()
        let state = GitboyPKCE.random()
        let body = try JSONSerialization.data(withJSONObject: [
            "client_name": clientName, "scopes": scopes, "redirect_uri": redirectURI,
            "state": state, "code_challenge_method": "S256", "code_challenge": GitboyPKCE.challenge(verifier),
        ])
        let (data, http) = try await transport.send("auth/oauth/authorize", method: "POST", body: body,
                                                   bearer: nil, validate: false, limit: Self.responseLimit)
        switch http.statusCode {
        case 404, 405: return .device(try await requestCode(renewable: true))
        case 200: break
        default: throw GitboyTransport.error(status: http.statusCode, headers: http, data: Data())
        }
        guard let page = try? JSONDecoder().decode(GitboyApproval.self, from: data),
              !page.userCode.isEmpty, page.expiresIn > 0 else { throw GitboySignInError.notGitboyServer }
        for url in [page.verificationURI, page.verificationURIComplete]
        where !GitboyRedirectPolicy.allows(url, host: transport.host) {
            throw GitboySignInError.approvalPageElsewhere(url)
        }
        return .browser(GitboyAuthorization(page: page, redirectURI: redirectURI, state: state,
                                            verifier: verifier, transport: transport))
    }
}

struct GitboyApproval: Decodable {
    let verificationURI: URL
    let verificationURIComplete: URL
    let expiresIn: Int
    let userCode: String

    enum CodingKeys: String, CodingKey {
        case verificationURI = "verification_uri"
        case verificationURIComplete = "verification_uri_complete"
        case expiresIn = "expires_in"
        case userCode = "user_code"
    }
}

/// Retain for a single browser round trip. The verifier never enters a URL.
public actor GitboyAuthorization {
    public nonisolated let approvalURL: URL
    public nonisolated let userCode: String
    public nonisolated let expiresIn: Int
    private let redirectURI: String
    private let state: String
    private var verifier: String?
    private let transport: GitboyTransport

    init(page: GitboyApproval, redirectURI: String, state: String, verifier: String, transport: GitboyTransport) {
        approvalURL = page.verificationURIComplete
        userCode = page.userCode
        expiresIn = page.expiresIn
        self.redirectURI = redirectURI
        self.state = state
        self.verifier = verifier
        self.transport = transport
    }

    public func complete(callback: URL) async throws -> ForgeCredential {
        guard let verifier, callback.absoluteString.hasPrefix(redirectURI + "?"),
              let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false), parts.fragment == nil,
              let items = parts.queryItems, items.count == 2,
              items.contains(URLQueryItem(name: "state", value: state)) else {
            throw GitboyOAuthError.invalidCallback
        }
        if items.contains(URLQueryItem(name: "error", value: "access_denied")) {
            self.verifier = nil
            throw GitboyOAuthError.accessDenied
        }
        guard let code = items.first(where: { $0.name == "code" })?.value,
              (1...200).contains(code.utf8.count), code.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw GitboyOAuthError.invalidCallback
        }
        self.verifier = nil
        return try await transport.exchange(["grant_type": "authorization_code", "code": code,
                                             "code_verifier": verifier, "redirect_uri": redirectURI],
                                            source: .authorizationCode)
    }
}
