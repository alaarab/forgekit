import Foundation

// MARK: - Runner rows

struct GitboyRunnerJobDTO: Decodable, Sendable {
    let id: String?
    let name: String?
    let status: String?
    let startedAt: String?
    let pipelineIID: Int?
    let repository: String?
    let htmlURL: String?

    enum CodingKeys: String, CodingKey {
        case id, name, status, repository
        case startedAt = "started_at"
        case pipelineIID = "pipeline_iid"
        case htmlURL = "html_url"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(.id)
        name = c.lenient(.name)
        status = c.lenient(.status)
        startedAt = c.lenient(.startedAt)
        pipelineIID = c.lenient(.pipelineIID)
        repository = c.lenient(.repository)
        htmlURL = c.lenient(.htmlURL)
    }
}

/// One fleet row (listRunnerFleet). The PATCH answer is the same shape minus
/// `busy`/`current_jobs`, so every field has to be optional.
struct GitboyRunnerDTO: Decodable, Sendable {
    private struct HostTelemetry: Decodable {
        let os: String?
    }

    let id: String?
    let name: String?
    let labels: [String]?
    let status: String?
    let lastSeenAt: String?
    let version: String?
    let capacity: Int?
    let os: String?
    let ephemeral: Bool?
    let busy: Bool?
    let currentJobs: [GitboyRunnerJobDTO]?
    let scope: String?
    let scopeName: String?
    let canStartSession: Bool?
    let agentHarnesses: [String]?
    let capabilities: GitboyRunnerCapabilitiesDTO?
    let load: ForgeRunnerLoad?
    let loadReportedAt: String?
    let loadScore: Double?
    let placementScore: Double?
    let holdReason: String?

    enum CodingKeys: String, CodingKey {
        case id, name, labels, status, version, capacity, host, ephemeral, busy, capabilities
        case lastSeenAt = "last_seen_at"
        case currentJobs = "current_jobs"
        case scope
        case scopeName = "scope_name"
        case canStartSession = "can_start_session"
        case agentHarnesses = "agent_harnesses"
        case load
        case loadReportedAt = "load_reported_at"
        case loadScore = "load_score"
        case placementScore = "placement_score"
        case holdReason = "hold_reason"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(.id)
        name = c.lenient(.name)
        labels = c.lenient(.labels)
        status = c.lenient(.status)
        lastSeenAt = c.lenient(.lastSeenAt)
        version = c.lenient(.version)
        capacity = c.lenient(.capacity)
        let telemetry: HostTelemetry? = c.lenient(.host)
        os = telemetry?.os ?? c.lenient(.host)
        ephemeral = c.lenient(.ephemeral)
        busy = c.lenient(.busy)
        currentJobs = c.lenient(.currentJobs)
        scope = c.lenient(.scope)
        scopeName = c.lenient(.scopeName)
        canStartSession = c.lenient(.canStartSession)
        agentHarnesses = c.lenient(.agentHarnesses)
        capabilities = c.lenient(.capabilities)
        load = c.lenient(.load)
        loadReportedAt = c.lenient(.loadReportedAt)
        loadScore = c.lenient(.loadScore)
        placementScore = c.lenient(.placementScore)
        holdReason = c.lenient(.holdReason)
    }

    var fleetScope: ForgeRunnerScope? {
        guard let name = GitboyRunnerMapping.nonEmpty(scopeName) else { return nil }
        switch scope {
        case "global": return .global
        case "org": return name == "own" ? .mine : .org(name)
        case "repo":
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
            return .repo(owner: String(parts[0]), name: String(parts[1]))
        default: return nil
        }
    }

    /// The harnesses the runner offers, trimmed, without blanks or repeats,
    /// in the order it lists them.
    var harnesses: [String] {
        var seen = Set<String>()
        return (agentHarnesses ?? []).compactMap { raw -> String? in
            guard let value = GitboyRunnerMapping.nonEmpty(raw), seen.insert(value).inserted else {
                return nil
            }
            return value
        }
    }
}

/// What a runner says it can do. Only the agent flag is read; an older server
/// sends no flags at all, and then the harness list alone decides.
struct GitboyRunnerCapabilitiesDTO: Decodable, Sendable {
    let agentV1: Bool?

    enum CodingKeys: String, CodingKey { case agentV1 = "agent_v1" }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agentV1 = c.lenient(.agentV1)
    }
}

// MARK: - Mapping

/// gitboy's fleet row in the contract's shape. `now` is injected so the
/// 120 s freshness window can be checked without waiting on the clock.
struct GitboyRunnerMapping {
    let host: ForgeHost
    let scope: ForgeRunnerScope
    var now: () -> Date = Date.init

    /// A runner that stopped heartbeating is stale even if its last status
    /// still says online.
    static let onlineWindow: TimeInterval = 120

    /// `previous` fills in what a write's answer leaves out — the PATCH row
    /// carries no busy flag, no current jobs and no capacity.
    func runner(from dto: GitboyRunnerDTO, previous: ForgeRunner? = nil,
                combined: Bool = false) -> ForgeRunner? {
        guard let runnerID = Self.nonEmpty(dto.id) else { return nil }
        let status = (dto.status ?? "").lowercased()
        let lastSeen = ISO8601Dates.parse(dto.lastSeenAt) ?? previous?.lastSeenAt
        let isOnline = status != "offline"
            && lastSeen.map { now().timeIntervalSince($0) <= Self.onlineWindow } == true
        let jobs = dto.currentJobs.map { rows in rows.compactMap { job(from: $0) } }
            ?? previous?.currentJobs ?? []
        var registration = scope
        var unverifiedAccount: String?
        if dto.scope == "global" {
            registration = .global
        } else if case .repo(let owner, _) = scope, dto.scope == "org" {
            registration = .org(owner)
            unverifiedAccount = owner
        } else if combined, case .org(let name) = scope {
            unverifiedAccount = name
        }
        return ForgeRunner(
            host: host,
            scope: registration,
            runnerID: runnerID,
            name: Self.nonEmpty(dto.name) ?? previous?.name ?? "",
            labels: dto.labels ?? previous?.labels ?? [],
            isOnline: isOnline,
            isPaused: status == "paused",
            isBusy: dto.busy ?? previous?.isBusy ?? !jobs.isEmpty,
            lastSeenAt: lastSeen,
            version: Self.nonEmpty(dto.version) ?? previous?.version,
            os: Self.nonEmpty(dto.os) ?? previous?.os,
            capacity: dto.capacity ?? previous?.capacity,
            isEphemeral: dto.ephemeral ?? previous?.isEphemeral ?? false,
            currentJobs: jobs,
            load: dto.load ?? previous?.load,
            loadReportedAt: ISO8601Dates.parse(dto.loadReportedAt) ?? previous?.loadReportedAt,
            loadScore: dto.loadScore ?? previous?.loadScore,
            placementScore: dto.placementScore ?? previous?.placementScore,
            holdReason: Self.nonEmpty(dto.holdReason) ?? previous?.holdReason,
            canStartSession: dto.canStartSession,
            unverifiedAccount: unverifiedAccount)
    }

    func job(from dto: GitboyRunnerJobDTO) -> ForgeRunnerJob? {
        guard let jobID = Self.nonEmpty(dto.id) else { return nil }
        let webURL = Self.webLink(dto.htmlURL)
            ?? Self.pipelineLink(host: host, repository: dto.repository, runNumber: dto.pipelineIID)
        return ForgeRunnerJob(jobID: jobID,
                              name: Self.nonEmpty(dto.name) ?? "",
                              status: dto.status ?? "",
                              repository: Self.nonEmpty(dto.repository),
                              runNumber: dto.pipelineIID,
                              startedAt: ISO8601Dates.parse(dto.startedAt),
                              webURL: webURL)
    }

    static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Only http(s) links are taken from the server; anything else would put an
    /// unchecked scheme behind a tap.
    private static func webLink(_ raw: String?) -> URL? {
        guard let value = nonEmpty(raw), let url = URL(string: value), url.host != nil else {
            return nil
        }
        let lowered = value.lowercased()
        guard lowered.hasPrefix("https://") || lowered.hasPrefix("http://") else { return nil }
        return url
    }

    /// An older fleet row has no `html_url`; "owner/name" plus the pipeline
    /// number still points at the page a person can open.
    private static func pipelineLink(host: ForgeHost, repository: String?,
                                     runNumber: Int?) -> URL? {
        guard let runNumber, let repository else { return nil }
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        return GitboyPullURLs.pipeline(host: host, owner: String(parts[0]),
                                       name: String(parts[1]), iid: runNumber)
    }
}

// MARK: - Client

extension GitboyClient {
    public func runnerFleet(fallbackScopes: [ForgeRunnerScope]) async throws -> [ForgeRunner] {
        let session = watchers.session
        let data: Data
        do {
            data = try await sessionData("user/fleet", session: session)
        } catch ForgeError.notFound, ForgeError.server(status: 405, message: _) {
            var rows: [ForgeRunner] = []
            for scope in fallbackScopes {
                try checkSession(session)
                rows.append(contentsOf: try await runners(scope))
                try checkSession(session)
            }
            return ForgeRunner.uniqueRegistrations(rows)
        }
        guard let page = try? JSONDecoder().decode(GitboyPage<GitboyRunnerDTO>.self, from: data) else {
            throw ForgeError.invalidResponse
        }
        return page.items.compactMap { dto in
            guard let scope = dto.fleetScope else { return nil }
            return GitboyRunnerMapping(host: host, scope: scope).runner(from: dto, combined: true)
        }
    }

    public func runners(_ scope: ForgeRunnerScope) async throws -> [ForgeRunner] {
        let data = try await sessionData(Self.runnersPath(scope), session: watchers.session)
        guard let page = try? JSONDecoder().decode(GitboyPage<GitboyRunnerDTO>.self, from: data) else {
            throw ForgeError.invalidResponse
        }
        let mapping = GitboyRunnerMapping(host: host, scope: scope)
        return page.items.compactMap { mapping.runner(from: $0) }
    }

    private func runnerPath(_ runner: ForgeRunner) throws -> String {
        guard runner.host == host else { throw ForgeError.invalidHost }
        guard runner.unverifiedAccount == nil else {
            throw ForgeError.validation("Unknown account kind. Open the account’s runner list to manage this runner.")
        }
        return try Self.runnersPath(runner.scope) + "/" + Self.segment(runner.runnerID)
    }

    public func setPaused(_ paused: Bool,
                          runner: ForgeRunner) async throws -> ForgeRunner {
        let path = try runnerPath(runner)
        let bearer = try authorization()
        let payload = try JSONSerialization.data(withJSONObject: ["status": paused ? "paused" : "online"])
        let (data, _) = try await transport.send(path, method: "PATCH",
                                                 body: payload, bearer: bearer)
        let mapping = GitboyRunnerMapping(host: host, scope: runner.scope)
        guard let dto = try? JSONDecoder().decode(GitboyRunnerDTO.self, from: data),
              let updated = mapping.runner(from: dto, previous: runner) else {
            throw ForgeError.invalidResponse
        }
        return updated
    }

    public func remove(_ runner: ForgeRunner) async throws {
        let path = try runnerPath(runner)
        let bearer = try authorization()
        _ = try await transport.send(path, method: "DELETE", bearer: bearer)
    }

    /// `.mine` is the owner scope: the runners take jobs from every repository
    /// the account owns, and from no one else's.
    static func runnersPath(_ scope: ForgeRunnerScope) throws -> String {
        switch scope {
        case .global:
            throw ForgeError.validation("Instance runners are read-only in the combined fleet.")
        case .mine:
            return "user/runners"
        case .org(let org):
            return "orgs/\(segment(org))/runners"
        case .repo(let owner, let name):
            return "repos/\(segment(owner))/\(segment(name))/runners"
        }
    }

    private static func segment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
