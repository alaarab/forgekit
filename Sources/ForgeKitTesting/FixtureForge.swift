import Foundation
import ForgeKit

/// A network-free forge for app demos and UI tests.
public final class FixtureForge: Forge, @unchecked Sendable {
    /// The default origin for the sample repositories.
    public static let sampleHost = ForgeHost(kind: .gitboy, domain: "git.example.com")
    /// Features supported by the in-memory store.
    public static let allCapabilities = ForgeCapabilities.gitboy.union(.github).subtracting(.lineComments)

    public let host: ForgeHost
    public let capabilities: ForgeCapabilities
    /// The simulated delay before each operation and between streamed log chunks.
    public let latency: Duration

    private let lock = NSLock()
    private var data: Data
    private var nextFailure: ForgeError?

    /// The next operation to reach the store throws this error once.
    public var failNext: ForgeError? {
        get { lock.withLock { nextFailure } }
        set { lock.withLock { nextFailure = newValue } }
    }

    /// Start with sample data built for this host.
    public convenience init(host: ForgeHost = FixtureForge.sampleHost,
                            capabilities: ForgeCapabilities = FixtureForge.allCapabilities,
                            latency: Duration = .zero) {
        self.init(host: host, capabilities: capabilities, data: .sample(for: host), latency: latency)
    }

    /// Start with an app's own data. Use the same host in the data's models.
    public init(host: ForgeHost = FixtureForge.sampleHost,
                capabilities: ForgeCapabilities = FixtureForge.allCapabilities,
                data: Data, latency: Duration = .zero) {
        self.host = host
        self.capabilities = capabilities.subtracting(.lineComments)
        self.data = data
        self.latency = latency
    }

    public func currentUser() async throws -> ForgeUser {
        try await access { $0.user }
    }

    public func repos(cursor: String?, query: String?) async throws -> ForgePage<ForgeRepo> {
        try await access { data in
            let items = data.repos.filter { Self.matches(query, in: $0.fullName) }
                .sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
            return ForgePage(items: items, next: nil)
        }
    }

    func delay() async throws {
        if latency > .zero { try await Task.sleep(for: latency) }
        try Task.checkCancellation()
    }

    // Read and write under the same lock so overlapping requests see whole changes.
    func access<T>(_ capability: ForgeCapabilities = [], _ operation: String = "",
                   _ body: (inout Data) throws -> T) async throws -> T {
        try await delay()
        return try lock.withLock {
            if let nextFailure {
                self.nextFailure = nil
                throw nextFailure
            }
            try require(capability, operation)
            return try body(&data)
        }
    }

    func require(_ capability: ForgeCapabilities, _ operation: String) throws {
        guard capabilities.contains(capability) else { throw Self.unsupported(operation) }
    }

    static func unsupported(_ operation: String) -> ForgeError {
        .server(status: 0, message: "This host can't \(operation).")
    }

    static func matches(_ query: String?, in fields: String...) -> Bool {
        let query = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || fields.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    static func matches(_ filter: ForgeStateFilter, isOpen: Bool) -> Bool {
        filter == .all || (filter == .open) == isOpen
    }

    static func requireValue<T>(_ value: T?) throws -> T {
        guard let value else { throw ForgeError.notFound }
        return value
    }

    static func newComment(author: String, body: String) -> ForgeComment {
        .init(id: UUID().uuidString, author: author, body: body, createdAt: Date())
    }
}
