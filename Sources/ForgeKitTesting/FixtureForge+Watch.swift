import ForgeKit

extension FixtureForge {
    public func watch(_ run: ForgeRun) -> AsyncThrowingStream<ForgeRunDetail, Error> {
        watch(.watchRuns, "watch runs", finished: { $0.run.status.isTerminal }) {
            try await self.run(in: run.repo, id: run.runID)
        }
    }

    public func watch(_ session: ForgeAgentSession) -> AsyncThrowingStream<ForgeAgentSession, Error> {
        watch(.watchAgentSessions, "watch agent sessions", finished: { !$0.status.isActive }) {
            try await self.access {
                try Self.requireValue($0.agentSessions.first { $0.id == session.id })
            }
        }
    }

    private func watch<State: Equatable & Sendable>(
        _ capability: ForgeCapabilities, _ operation: String,
        finished: @escaping @Sendable (State) -> Bool,
        read: @escaping @Sendable () async throws -> State
    ) -> AsyncThrowingStream<State, Error> {
        AsyncThrowingStream { continuation in
            let worker = Task {
                do {
                    try require(capability, operation)
                    var previous: State?
                    while !Task.isCancelled {
                        let state = try await read()
                        try Task.checkCancellation()
                        if state != previous {
                            if case .terminated = continuation.yield(state) { break }
                            if finished(state) { break }
                            previous = state
                        }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }
}
