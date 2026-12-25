extension GitHubForge {
    /// Polls an agent session when the app's transport can read it.
    public func watch(_ session: ForgeAgentSession) -> AsyncThrowingStream<ForgeAgentSession, Error> {
        watch(session, poller: ForgePoller())
    }

    func watch(_ session: ForgeAgentSession, poller: ForgePoller) -> AsyncThrowingStream<ForgeAgentSession, Error> {
        guard let transport = base as? any GitHubAgentSessionTransport else {
            return AsyncThrowingStream {
                $0.finish(throwing: ForgeError.server(status: 0, message: "This host can't watch agent sessions."))
            }
        }
        return pollWatch(using: poller, finished: { !$0.status.isActive }) {
            guard session.host == self.host else { throw ForgeError.invalidHost }
            return try await self.github { try await transport.agentSession(session) }
        }
    }
}
