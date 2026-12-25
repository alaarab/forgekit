import Foundation

struct ForgePoller: Sendable {
    var now: @Sendable () -> Date = { Date() }
    var sleep: @Sendable (TimeInterval) async throws -> Void = { delay in
        try await Task.sleep(for: .seconds(delay))
    }

    func waitForRateLimit(until: Date?, minimum: TimeInterval) async throws {
        let wait = until.map { $0.timeIntervalSince(now()) } ?? 60
        try await sleep(wait.isFinite ? max(minimum, wait) : 60)
    }

    func poll<State: Equatable & Sendable>(
        into continuation: AsyncThrowingStream<State, Error>.Continuation,
        finished: @Sendable (State) -> Bool,
        read: @Sendable () async throws -> State
    ) async throws {
        var previous: State?
        var delay: TimeInterval = 3
        while true {
            try Task.checkCancellation()
            do {
                let state = try await read()
                try Task.checkCancellation()
                if state != previous {
                    if case .terminated = continuation.yield(state) { return }
                    if finished(state) { return }
                    previous = state
                    delay = 3
                } else {
                    delay = min(delay * 2, 30)
                }
            } catch ForgeError.rateLimited(let until) {
                try await waitForRateLimit(until: until, minimum: delay)
                continue
            }
            try await sleep(delay)
        }
    }
}

/// Active watches owned by the client whose credentials they use.
final class ForgeWatchers: @unchecked Sendable {
    // Stream creation is synchronous. Register before returning so a token
    // change also ends a worker that has not reached its first request yet.
    private let lock = NSLock()
    private var active: [UUID: @Sendable () -> Void] = [:]
    private var currentSession = UUID()

    /// Changes with the signed-in account, so a view can drop the old
    /// account's output. It says nothing about the credential itself.
    var session: UUID { lock.withLock { currentSession } }

    func signOut() {
        let watches = lock.withLock {
            currentSession = UUID()
            defer { active.removeAll() }
            return active
        }
        for finish in watches.values { finish() }
    }

    func stream<State: Sendable>(
        _ work: @escaping @Sendable (AsyncThrowingStream<State, Error>.Continuation) async throws -> Void
    ) -> AsyncThrowingStream<State, Error> {
        AsyncThrowingStream { continuation in
            let id = UUID()
            lock.withLock {
                active[id] = { continuation.finish(throwing: ForgeError.notSignedIn) }
                let worker = Task {
                    defer { self.lock.withLock { self.active[id] = nil } }
                    do {
                        try Task.checkCancellation()
                        try await work(continuation)
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: Task.isCancelled ? nil : error)
                    }
                }
                continuation.onTermination = { _ in worker.cancel() }
            }
        }
    }
}
