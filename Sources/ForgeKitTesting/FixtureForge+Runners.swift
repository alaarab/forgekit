import Foundation
import ForgeKit

extension FixtureForge {
    public func runners(_ scope: ForgeRunnerScope) async throws -> [ForgeRunner] {
        try await access(Self.runnerCapability(scope), "list runners in this scope") { data in
            data.runners.filter { $0.scope == scope }
        }
    }

    public func setPaused(_ paused: Bool, runner: ForgeRunner) async throws -> ForgeRunner {
        try await access([.pauseRunners, Self.runnerCapability(runner.scope)], "pause or resume a runner") { data in
            let index = try Self.runnerIndex(runner, in: data)
            let current = data.runners[index]
            let updated = ForgeRunner(host: current.host, scope: current.scope, runnerID: current.runnerID,
                                      name: current.name, labels: current.labels, isOnline: current.isOnline,
                                      isPaused: paused, isBusy: current.isBusy, lastSeenAt: current.lastSeenAt,
                                      version: current.version, os: current.os, capacity: current.capacity,
                                      isEphemeral: current.isEphemeral, currentJobs: current.currentJobs,
                                      load: current.load, loadReportedAt: current.loadReportedAt,
                                      loadScore: current.loadScore, placementScore: current.placementScore,
                                      holdReason: current.holdReason)
            data.runners[index] = updated
            if let index = data.computers.firstIndex(where: { $0.runner.id == current.id && $0.runner.scope == current.scope }) {
                data.computers[index] = .init(runner: updated, harnesses: data.computers[index].harnesses)
            }
            return updated
        }
    }

    public func remove(_ runner: ForgeRunner) async throws {
        try await access(Self.runnerCapability(runner.scope), "remove a runner") { data in
            let index = try Self.runnerIndex(runner, in: data)
            data.runners.remove(at: index)
            data.computers.removeAll { $0.runner.id == runner.id && $0.runner.scope == runner.scope }
        }
    }

    private static func runnerCapability(_ scope: ForgeRunnerScope) -> ForgeCapabilities {
        scope == .mine ? .accountRunners : .runners
    }

    private static func runnerIndex(_ runner: ForgeRunner, in data: Data) throws -> Int {
        try requireValue(data.runners.firstIndex { $0.id == runner.id && $0.scope == runner.scope })
    }
}
