import Foundation
import ForgeKit

extension FixtureForge {
    public func computers() async throws -> [ForgeComputer] {
        try await access(.agentSessions, "list computers") { $0.computers }
    }

    public func agentSessions(on issue: ForgeIssue) async throws -> [ForgeAgentSession] {
        try await access(.agentSessions, "list agent sessions") { data in
            Self.newestSessions(data.agentSessions.filter {
                $0.host == issue.repo.host && $0.repository == issue.repo.fullName && $0.issueNumber == issue.number
            })
        }
    }

    public func myAgentSessions() async throws -> [ForgeAgentSession] {
        try await access(.agentSessions, "list agent sessions") { data in
            Self.newestSessions(data.agentSessions.filter { $0.requestedBy == data.user.login })
        }
    }

    public func startAgentSession(on issue: ForgeIssue, computer: ForgeComputer,
                                  harness: String) async throws -> ForgeAgentSession {
        try await access(.agentSessions, "send an issue to an agent") { data in
            let storedIssue = try Self.requireValue(data.issues.first { $0.issue.id == issue.id }).issue
            let storedComputer = try Self.requireValue(data.computers.first { $0.id == computer.id })
            guard storedComputer.isOnline else { throw ForgeError.conflict("The computer is offline.") }
            guard storedComputer.harnesses.contains(harness) else {
                throw ForgeError.validation("The computer doesn't offer that harness.")
            }
            let now = Date()
            let session = ForgeAgentSession(host: storedIssue.repo.host, sessionID: UUID().uuidString,
                                            repository: storedIssue.repo.fullName, issueNumber: storedIssue.number,
                                            computerID: storedComputer.runner.runnerID, computerName: storedComputer.name,
                                            harness: harness, status: .queued, branch: nil, requestedBy: data.user.login,
                                            pullRequestNumber: nil, pullRequestURL: nil, errorCode: nil,
                                            createdAt: now, updatedAt: now)
            data.agentSessions.append(session)
            return session
        }
    }

    public func cancel(_ session: ForgeAgentSession) async throws -> ForgeAgentSession {
        try await access(.agentSessions, "cancel an agent session") { data in
            let index = try Self.requireValue(data.agentSessions.firstIndex { $0.id == session.id })
            let current = data.agentSessions[index]
            guard current.status.isActive else { throw ForgeError.conflict("The agent session has finished.") }
            let canceled = ForgeAgentSession(host: current.host, sessionID: current.sessionID,
                                             repository: current.repository, issueNumber: current.issueNumber,
                                             computerID: current.computerID, computerName: current.computerName,
                                             harness: current.harness, status: .canceled, branch: current.branch,
                                             requestedBy: current.requestedBy, pullRequestNumber: current.pullRequestNumber,
                                             pullRequestURL: current.pullRequestURL, errorCode: current.errorCode,
                                             createdAt: current.createdAt, updatedAt: Date())
            data.agentSessions[index] = canceled
            return canceled
        }
    }

    private static func newestSessions(_ sessions: [ForgeAgentSession]) -> [ForgeAgentSession] {
        sessions.sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }
}
