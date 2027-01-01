import Foundation

/// GitHub through the same `Forge` protocol, reusing the existing client so
/// nothing about GitHub sign-in or memory-store sync changes.
public struct GitHubForge: Forge {
    public let host: ForgeHost
    /// `.github`, less what the transport this forge was given cannot do.
    public let capabilities: ForgeCapabilities

    private static let pageSize = 100
    /// How many pages one search call reads before it answers with what it has.
    private static let searchPageLimit = 5

    /// Internal so the extensions in other files can reach the client. Every
    /// call goes through `GitHubMappedTransport`, so what a screen catches is
    /// a `ForgeError` on either host.
    let client: any GitHubTransport
    /// The transport as it was given, to ask what else it can do.
    let base: any GitHubTransport

    public init(client: any GitHubTransport) {
        self.client = GitHubMappedTransport(base: client)
        self.base = client
        self.host = .github
        var capabilities = ForgeCapabilities.github
        if !(client is any GitHubWorkflowTransport) {
            capabilities.remove(.startRuns)
        }
        if !(client is any GitHubPullAutomationTransport) {
            capabilities.subtract([.autoMerge, .updateBranch, .markReady])
        }
        if client is any GitHubAgentSessionTransport {
            capabilities.insert(.watchAgentSessions)
        }
        if !(client is any GitHubIssueTriageTransport) {
            capabilities.remove(.issueTriage)
        }
        if !(client is any GitHubNotificationTransport) {
            capabilities.remove(.notifications)
        }
        if !(client is any GitHubCodeTransport) {
            capabilities.remove(.codeBrowsing)
        }
        if !(client is any GitHubLineReviewTransport) {
            capabilities.remove(.lineComments)
        }
        self.capabilities = capabilities
    }

    func pollWatch<State: Equatable & Sendable>(
        using poller: ForgePoller,
        finished: @escaping @Sendable (State) -> Bool,
        read: @escaping @Sendable () async throws -> State
    ) -> AsyncThrowingStream<State, Error> {
        watchStream { continuation in
            try await poller.poll(into: continuation, finished: finished, read: read)
        }
    }

    func watchStream<State: Sendable>(
        _ work: @escaping @Sendable (AsyncThrowingStream<State, Error>.Continuation) async throws -> Void
    ) -> AsyncThrowingStream<State, Error> {
        let watchers = (base as? GitHubHTTPTransport)?.watchers ?? ForgeWatchers()
        return watchers.stream { continuation in
            try await github { try await work(continuation) }
        }
    }

    /// Runs requests made on `base` directly and rethrows what they fail with
    /// as `ForgeError`, as `client` does for the rest.
    func github<T: Sendable>(reviewWrite: Bool = false, _ work: @Sendable () async throws -> T) async throws -> T {
        do {
            if let transport = base as? GitHubHTTPTransport {
                return try await transport.withCredential(reviewWrite: reviewWrite, work)
            }
            return try await work()
        } catch {
            throw GitHubMappedTransport.forgeError(error)
        }
    }

    public func currentUser() async throws -> ForgeUser {
        let user = try await client.currentUser()
        return ForgeUser(login: user.login, displayName: user.name,
                         avatarURL: user.avatarUrl.flatMap { URL(string: $0) })
    }

    /// The cursor is the page number as a string, so the same paginator works
    /// for both hosts. GitHub's link headers are not used: a full page of
    /// `perPage` items means there may be another, a short page is the end.
    public func repos(cursor: String?, query: String?) async throws -> ForgePage<ForgeRepo> {
        try await github { try await loadRepos(cursor: cursor, query: query) }
    }

    private func loadRepos(cursor: String?, query: String?) async throws -> ForgePage<ForgeRepo> {
        var page = max(1, Int(cursor ?? "") ?? 1)
        let needle = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var read = 0
        while true {
            let batch = try await client.listRepos(page: page, perPage: Self.pageSize)
            read += 1
            var items = batch.map { repo in
                ForgeRepo(host: host,
                          owner: repo.owner.login,
                          name: repo.name,
                          description: nil,
                          isPrivate: repo.isPrivate,
                          defaultBranch: repo.defaultBranch,
                          isArchived: repo.isArchived ?? false,
                          updatedAt: ISO8601Dates.parse(repo.pushedAt),
                          webURL: URL(string: "https://github.com/\(repo.fullName)") ?? host.webBase)
            }
            let next = batch.count < Self.pageSize ? nil : String(page + 1)
            guard !needle.isEmpty else { return ForgePage(items: items, next: next) }
            // GitHub has no name filter on this endpoint, so the filter is
            // applied here. A page with no match is read past, a few pages at
            // most: an empty answer that still offers more reads as the end
            // of the list to the person searching.
            items = items.filter { $0.name.lowercased().contains(needle) }
            if !items.isEmpty || next == nil || read >= Self.searchPageLimit {
                return ForgePage(items: items, next: next)
            }
            page += 1
        }
    }
}
