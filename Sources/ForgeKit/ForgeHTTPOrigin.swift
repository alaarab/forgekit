import Foundation

/// The origin of an HTTP request, with a normalized host and effective port.
struct ForgeHTTPOrigin: Equatable, Sendable {
    private let scheme: String
    private let host: String
    private let port: Int

    init(scheme: String, address: ForgeHostAddress) {
        self.init(scheme: scheme, host: address.name, port: address.port)
    }

    init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.user == nil, url.password == nil,
              let rawHost = url.host, !rawHost.isEmpty,
              let host = ForgeHostAddress.normalizedURLHost(rawHost) else { return nil }

        let port = url.port
        if let port {
            guard (1...65535).contains(port) else { return nil }
        } else {
            // Foundation can report an unrepresentable explicit port as nil.
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
                  components.rangeOfPort == nil else { return nil }
        }
        self.init(scheme: scheme, host: host, port: port)
    }

    private init(scheme: String, host: String, port: Int?) {
        self.scheme = scheme
        self.host = host
        self.port = port ?? (scheme == "https" ? 443 : 80)
    }
}
