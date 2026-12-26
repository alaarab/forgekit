import Foundation

/// Where a runner fleet is registered. gitboy scopes a runner to one person,
/// an organization, a repository or the instance. GitHub lists org and repo runners.
public enum ForgeRunnerScope: Codable, Hashable, Sendable {
    /// gitboy: the signed-in user's own runners (/api/v1/user/runners).
    case mine
    /// Instance runners visible in the combined gitboy fleet. Read-only here.
    case global
    case repo(owner: String, name: String)
    case org(String)
}

/// A job a runner is executing right now, in the host's own words. GitHub
/// doesn't say, so its runners always carry an empty list.
public struct ForgeRunnerJob: Codable, Hashable, Sendable, Identifiable {
    public let jobID: String
    public let name: String
    /// The host's status word: "running", "claimed", …
    public let status: String
    /// "owner/name"
    public let repository: String?
    /// gitboy's pipeline_iid; the `?job=` page a person can open.
    public let runNumber: Int?
    public let startedAt: Date?
    public let webURL: URL?

    public var id: String { jobID }

    public init(jobID: String, name: String, status: String, repository: String?,
                runNumber: Int?, startedAt: Date?, webURL: URL?) {
        self.jobID = jobID
        self.name = name
        self.status = status
        self.repository = repository
        self.runNumber = runNumber
        self.startedAt = startedAt
        self.webURL = webURL
    }
}

/// The machine load a gitboy runner last reported for job placement.
public struct ForgeRunnerLoad: Codable, Hashable, Sendable {
    public let cpus: Int
    /// The machine's one-minute load average.
    public let load1: Double
    public let memoryTotal: Int64
    public let memoryAvailable: Int64?
    public let runningJobs: Int
    public let capacity: Int
    public let interactive: Bool?
    public let onBattery: Bool?

    public init(cpus: Int, load1: Double, memoryTotal: Int64, memoryAvailable: Int64? = nil,
                runningJobs: Int, capacity: Int, interactive: Bool? = nil, onBattery: Bool? = nil) {
        self.cpus = cpus
        self.load1 = load1
        self.memoryTotal = memoryTotal
        self.memoryAvailable = memoryAvailable
        self.runningJobs = runningJobs
        self.capacity = capacity
        self.interactive = interactive
        self.onBattery = onBattery
    }

    enum CodingKeys: String, CodingKey {
        case cpus, load1, capacity, interactive
        case memoryTotal = "memory_total"
        case memoryAvailable = "memory_available"
        case runningJobs = "running_jobs"
        case onBattery = "on_battery"
    }
}

/// One CI runner, normalized so a fleet list renders either host.
public struct ForgeRunner: Codable, Hashable, Sendable, Identifiable {
    public let host: ForgeHost
    public let scope: ForgeRunnerScope
    /// An account name in the org scope whose user or organization kind
    /// the server did not identify. Fetch its own list before editing.
    public let unverifiedAccount: String?
    public let runnerID: String
    public let name: String
    public let labels: [String]
    /// gitboy: `last_seen_at` within 120 s and status != "offline";
    /// GitHub: status == "online".
    public let isOnline: Bool
    /// gitboy: status == "paused"; GitHub: always false.
    public let isPaused: Bool
    /// The server's session readiness for this caller, when reported.
    public let canStartSession: Bool?
    public let isBusy: Bool
    public let lastSeenAt: Date?
    public let version: String?
    /// GitHub's `os`; gitboy's `host.os` or legacy `host` string.
    public let os: String?
    public let capacity: Int?
    public let isEphemeral: Bool
    /// GitHub: always empty — the API doesn't say.
    public let currentJobs: [ForgeRunnerJob]
    /// gitboy load telemetry, when the server and runner report it.
    public let load: ForgeRunnerLoad?
    public let loadReportedAt: Date?
    public let loadScore: Double?
    /// The score the server uses to compare runners for placement.
    public let placementScore: Double?
    /// Why the runner is holding off on claiming jobs, when reported.
    public let holdReason: String?

    public var id: String { "\(host.id)/runner/\(runnerID)" }

    public init(host: ForgeHost, scope: ForgeRunnerScope, runnerID: String, name: String,
                labels: [String], isOnline: Bool, isPaused: Bool, isBusy: Bool,
                lastSeenAt: Date?, version: String?, os: String?, capacity: Int?,
                isEphemeral: Bool, currentJobs: [ForgeRunnerJob],
                load: ForgeRunnerLoad? = nil, loadReportedAt: Date? = nil,
                loadScore: Double? = nil, placementScore: Double? = nil, holdReason: String? = nil,
                canStartSession: Bool? = nil, unverifiedAccount: String? = nil) {
        self.host = host
        self.scope = scope
        self.unverifiedAccount = unverifiedAccount
        self.runnerID = runnerID
        self.name = name
        self.labels = labels
        self.isOnline = isOnline
        self.isPaused = isPaused
        self.canStartSession = canStartSession
        self.isBusy = isBusy
        self.lastSeenAt = lastSeenAt
        self.version = version
        self.os = os
        self.capacity = capacity
        self.isEphemeral = isEphemeral
        self.currentJobs = currentJobs
        self.load = load
        self.loadReportedAt = loadReportedAt
        self.loadScore = loadScore
        self.placementScore = placementScore
        self.holdReason = holdReason
    }
}

public extension Forge {
    func runnerFleet() async throws -> [ForgeRunner] {
        try await runnerFleet(fallbackScopes: [.mine])
    }

    func runnerFleet(fallbackScopes: [ForgeRunnerScope]) async throws -> [ForgeRunner] {
        var rows: [ForgeRunner] = []
        for scope in fallbackScopes {
            rows.append(contentsOf: try await runners(scope))
        }
        return ForgeRunner.uniqueRegistrations(rows)
    }
}

extension ForgeRunner {
    /// Keep the first display position, but prefer a direct registration over
    /// an account runner inherited by a repository.
    static func uniqueRegistrations(_ rows: [ForgeRunner]) -> [ForgeRunner] {
        var result: [ForgeRunner] = []
        var positions: [String: Int] = [:]
        for row in rows {
            if let index = positions[row.id] {
                if row.scope == .global || (result[index].unverifiedAccount != nil && row.unverifiedAccount == nil) {
                    result[index] = row
                }
            } else {
                positions[row.id] = result.count
                result.append(row)
            }
        }
        return result
    }
}
