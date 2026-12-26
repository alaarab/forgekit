import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Paths and links

/// gitboy run links: the pipeline page, the job console behind it, and the
/// fallback for an older server that leaves `html_url` out of its answer.
enum GitboyRunURLs {
    static func pipeline(host: ForgeHost, owner: String, name: String, iid: Int) -> URL {
        URL(string: "\(host.scheme)://\(host.domain)/\(segment(owner))/\(segment(name))/pipelines/\(iid)")
            ?? host.webBase
    }

    static func job(on pipeline: URL, jobID: String) -> URL {
        guard !jobID.isEmpty,
              var components = URLComponents(url: pipeline, resolvingAgainstBaseURL: false) else {
            return pipeline
        }
        components.queryItems = [URLQueryItem(name: "job", value: jobID)]
        return components.url ?? pipeline
    }

    private static func segment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

// MARK: - Requests that are not JSON

extension GitboyTransport {
    /// One API request with an explicit Accept header. `send` is JSON-only;
    /// job logs ask for text and the log stream asks for an event stream.
    /// Same base, bearer and origin check as `send`.
    func makeRequest(_ path: String, method: String = "GET",
                     query: [URLQueryItem] = [],
                     accept: String, bearer: String?) throws -> URLRequest {
        // Not appendingPathComponent: query strings would be percent-encoded.
        guard let base = URL(string: path, relativeTo: host.apiBase)?.absoluteURL,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw ForgeError.invalidResponse
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url, GitboyRedirectPolicy.allows(url, host: host) else {
            throw ForgeError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let bearer {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}

extension GitboyTransport {
    /// Opens an origin-pinned event stream and maps HTTP refusals.
    func eventBytes(for request: URLRequest) async throws -> ForgeResponseBytes {
        let (bytes, response) = try await session.forgeBytes(
            for: request, delegate: GitboyRedirectPolicy(host: host))
        guard let http = response as? HTTPURLResponse else { throw ForgeError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            // A refusal is a small JSON body; read it so the screen can say why.
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count >= 65_536 { break }
            }
            throw GitboyTransport.error(status: http.statusCode, headers: http, data: body)
        }
        return bytes
    }
}

// MARK: - Run rows

struct GitboyRunJobDTO: Decodable, Sendable {
    let id: String?
    let name: String?
    let stage: String?
    let status: String?
    let attempt: Int?
    let allowFailure: Bool?
    let failureReason: String?
    let startedAt: String?
    let finishedAt: String?
    let runnerName: String?

    enum CodingKeys: String, CodingKey {
        case id, name, stage, status, attempt
        case allowFailure = "allow_failure"
        case failureReason = "failure_reason"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case runnerName = "runner_name"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(.id)
        name = c.lenient(.name)
        stage = c.lenient(.stage)
        status = c.lenient(.status)
        attempt = c.lenient(.attempt)
        allowFailure = c.lenient(.allowFailure)
        failureReason = c.lenient(.failureReason)
        startedAt = c.lenient(.startedAt)
        finishedAt = c.lenient(.finishedAt)
        runnerName = c.lenient(.runnerName)
    }
}

/// One pipeline. The list endpoint and the detail endpoint answer the same
/// fields; only the detail carries `jobs` and `stages`.
struct GitboyRunDTO: Decodable, Sendable {
    let iid: Int?
    let sha: String?
    let ref: String?
    let status: String?
    let source: String?
    let authorUsername: String?
    let workflowPath: String?
    let createdAt: String?
    let finishedAt: String?
    let updatedAt: String?
    let htmlURL: String?
    let jobs: [GitboyRunJobDTO]?
    let stages: [String]?

    enum CodingKeys: String, CodingKey {
        case iid, sha, ref, status, source, jobs, stages
        case authorUsername = "author_username"
        case workflowPath = "workflow_path"
        case createdAt = "created_at"
        case finishedAt = "finished_at"
        case updatedAt = "updated_at"
        case htmlURL = "html_url"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        iid = c.lenient(.iid)
        sha = c.lenient(.sha)
        ref = c.lenient(.ref)
        status = c.lenient(.status)
        source = c.lenient(.source)
        authorUsername = c.lenient(.authorUsername)
        workflowPath = c.lenient(.workflowPath)
        createdAt = c.lenient(.createdAt)
        finishedAt = c.lenient(.finishedAt)
        updatedAt = c.lenient(.updatedAt)
        htmlURL = c.lenient(.htmlURL)
        jobs = c.lenient(.jobs)
        stages = c.lenient(.stages)
    }
}

// MARK: - Mapping

extension GitboyRunDTO {
    /// nil only when the row carries no iid at all: nothing can link to it.
    /// The detail endpoint is called with the iid in the path, so that number
    /// stands in for an older server that leaves it out of the body.
    func forgeRun(repo: ForgeRepo, fallbackIID: Int? = nil) -> ForgeRun? {
        guard let iid = iid ?? fallbackIID else { return nil }
        return ForgeRun(repo: repo,
                        runID: String(iid),
                        number: iid,
                        title: "Pipeline #\(iid)",
                        workflow: Self.trimmed(workflowPath, limit: 200),
                        branch: Self.branch(ref),
                        sha: sha ?? "",
                        event: Self.trimmed(source),
                        actor: Self.trimmed(authorUsername),
                        status: GitboyClient.runStatus(status),
                        createdAt: ISO8601Dates.parse(createdAt),
                        // A finished pipeline's finish is its last update; a
                        // running one only has updated_at.
                        updatedAt: ISO8601Dates.parse(finishedAt) ?? ISO8601Dates.parse(updatedAt),
                        webURL: Self.webLink(htmlURL)
                            ?? GitboyRunURLs.pipeline(host: repo.host, owner: repo.owner,
                                                      name: repo.name, iid: iid))
    }

    /// `refs/heads/main` is the branch `main`.
    static func branch(_ ref: String?) -> String? {
        guard let ref, !ref.isEmpty else { return nil }
        return ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
    }

    private static func trimmed(_ raw: String?, limit: Int = 200) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return String(raw.prefix(limit))
    }

    /// Only http(s) links are taken from the server; anything else would put an
    /// unchecked scheme behind a tap.
    static func webLink(_ raw: String?) -> URL? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        let lowered = value.lowercased()
        guard lowered.hasPrefix("https://") || lowered.hasPrefix("http://"),
              let url = URL(string: value), url.host != nil else { return nil }
        return url
    }
}

extension GitboyRunJobDTO {
    func forgeJob(run: ForgeRun, pipelineURL: URL) -> ForgeJob {
        let jobID = (id?.isEmpty == false) ? (id ?? "") : ""
        return ForgeJob(run: run,
                        jobID: jobID,
                        name: Self.trimmed(name) ?? "Job",
                        stage: Self.trimmed(stage),
                        status: GitboyClient.runStatus(status),
                        attempt: attempt,
                        allowFailure: allowFailure == true,
                        failureReason: Self.trimmed(failureReason, limit: 300),
                        startedAt: ISO8601Dates.parse(startedAt),
                        finishedAt: ISO8601Dates.parse(finishedAt),
                        runnerName: Self.trimmed(runnerName),
                        webURL: GitboyRunURLs.job(on: pipelineURL, jobID: jobID))
    }

    private static func trimmed(_ raw: String?, limit: Int = 200) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return String(raw.prefix(limit))
    }
}

// MARK: - Client

/// Forge reads capabilities synchronously, including from outside the client actor.
final class GitboyRerunSupport: @unchecked Sendable {
    private let lock = NSLock()
    private var supported = false

    var enabled: Bool {
        get { lock.withLock { supported } }
        set { lock.withLock { supported = newValue } }
    }
}

extension GitboyClient {
    public func runs(in repo: ForgeRepo, branch: String?, cursor: String?) async throws -> ForgePage<ForgeRun> {
        guard repo.host == host else { throw ForgeError.invalidHost }
        var query = [
            // `paginated=true` asks for {items, next_cursor}; an older gitboy
            // ignores it and answers a bare array, which decodes the same.
            URLQueryItem(name: "paginated", value: "true"),
            URLQueryItem(name: "limit", value: "30"),
        ]
        if let branch, !branch.isEmpty {
            query.append(URLQueryItem(name: "branch", value: branch))
        }
        if let cursor, !cursor.isEmpty {
            query.append(URLQueryItem(name: "cursor", value: cursor))
        }
        let bearer = try authorization()
        let (data, _) = try await transport.send(Self.repoPath(repo) + "/pipelines",
                                                 query: query, bearer: bearer)
        guard let page = try? JSONDecoder().decode(GitboyPage<GitboyRunDTO>.self, from: data) else {
            throw ForgeError.invalidResponse
        }
        // An empty cursor is "no more pages", the same as null.
        let next = (page.nextCursor?.isEmpty == false) ? page.nextCursor : nil
        return ForgePage(items: page.items.compactMap { $0.forgeRun(repo: repo) }, next: next)
    }

    /// Explicitly check the POST route without targeting a pipeline. gitboy
    /// requires a positive iid and rejects zero before looking up any jobs.
    @discardableResult
    public func checkRerunSupport(in repo: ForgeRepo) async throws -> Bool {
        guard repo.host == host else { throw ForgeError.invalidHost }
        let bearer = try authorization()
        let session = watchers.session
        let (data, response) = try await transport.send(
            "\(Self.repoPath(repo))/pipelines/0/rerun", method: "POST", bearer: bearer, validate: false)
        try checkSession(session)
        let supported: Bool
        switch response.statusCode {
        case 400 where (try? JSONDecoder().decode(GitboyValidationError.self, from: data))?.code == "validation_failed":
            supported = true
        case 404:
            // CI can be unavailable in just this repository.
            return false
        case 405:
            supported = false
        case 200..<300:
            throw ForgeError.invalidResponse
        default:
            throw GitboyTransport.error(status: response.statusCode, headers: response, data: data)
        }
        rerunSupport.enabled = supported
        return supported
    }

    private struct GitboyValidationError: Decodable {
        let code: String
    }

    public func run(in repo: ForgeRepo, id runID: String) async throws -> ForgeRunDetail {
        guard repo.host == host else { throw ForgeError.invalidHost }
        let bearer = try authorization()
        let (data, _) = try await transport.send(
            "\(Self.repoPath(repo))/pipelines/\(Self.runSegment(runID))", bearer: bearer)
        guard let dto = try? JSONDecoder().decode(GitboyRunDTO.self, from: data),
              let run = dto.forgeRun(repo: repo, fallbackIID: Int(runID)) else {
            throw ForgeError.invalidResponse
        }
        return Self.runDetail(run, jobs: dto.jobs ?? [], stages: dto.stages ?? [],
                              supportsRerun: rerunSupport.enabled)
    }

    fileprivate static func runDetail(_ run: ForgeRun, jobs rows: [GitboyRunJobDTO],
                                      stages: [String], supportsRerun: Bool) -> ForgeRunDetail {
        let jobs = Self.newestJobs(rows, stages: stages)
            .map { $0.forgeJob(run: run, pipelineURL: run.webURL) }
        let canRerun = supportsRerun && run.status.isTerminal && !run.repo.isArchived && !jobs.isEmpty
            && jobs.allSatisfy {
                $0.status.isTerminal && $0.failureReason != "invalid_configuration" && $0.failureReason != "superseded"
            }
        return ForgeRunDetail(run: run,
                              jobs: jobs,
                              canRerunAll: canRerun,
                              canRetryFailed: jobs.contains { $0.status == .failed },
                              canCancel: !run.status.isTerminal)
    }

    public func perform(_ action: ForgeRunAction, on run: ForgeRun) async throws {
        guard run.repo.host == host else { throw ForgeError.invalidHost }
        switch action {
        case .rerunAll:
            let unsupported = ForgeError.server(status: 0, message: "gitboy can't re-run a whole pipeline.")
            guard rerunSupport.enabled else { throw unsupported }
            let path = "\(Self.repoPath(run.repo))/pipelines/\(Self.runSegment(run.runID))/rerun"
            let session = watchers.session
            let (data, response) = try await transport.send(path, method: "POST", bearer: authorization(),
                                                            validate: false)
            switch response.statusCode {
            case 201:
                guard (try? JSONDecoder().decode([GitboyRunJobDTO].self, from: data)) != nil else {
                    throw ForgeError.invalidResponse
                }
            case 405:
                if watchers.session == session { rerunSupport.enabled = false }
                throw unsupported
            case 200..<300:
                throw ForgeError.invalidResponse
            default:
                throw GitboyTransport.error(status: response.statusCode, headers: response, data: data)
            }
        case .retryFailed:
            try await post("\(Self.repoPath(run.repo))/pipelines/\(Self.runSegment(run.runID))/retry-failed")
        case .cancel:
            try await post("\(Self.repoPath(run.repo))/pipelines/\(Self.runSegment(run.runID))/cancel")
        }
    }

    public func perform(_ action: ForgeJobAction, on job: ForgeJob) async throws {
        guard job.run.repo.host == host else { throw ForgeError.invalidHost }
        guard !job.jobID.isEmpty else { throw ForgeError.invalidResponse }
        let endpoint: String
        switch action {
        case .retry: endpoint = "retry"
        case .cancel: endpoint = "cancel"
        case .play: endpoint = "play"
        }
        try await post("\(Self.repoPath(job.run.repo))/jobs/\(Self.runSegment(job.jobID))/\(endpoint)")
    }

    public func log(of job: ForgeJob) async throws -> String {
        guard job.run.repo.host == host else { throw ForgeError.invalidHost }
        guard !job.jobID.isEmpty else { throw ForgeError.invalidResponse }
        let bearer = try authorization()
        // A job route is repo-scoped in gitboy, the same as the pipeline calls.
        let request = try transport.makeRequest(
            "\(Self.repoPath(job.run.repo))/jobs/\(Self.runSegment(job.jobID))/log",
            accept: "text/plain", bearer: bearer)
        // The same origin pinning as `send`: a log is never fetched from a host
        // the bearer token was not issued for.
        let response = try await transport.session.forgeBoundedResponse(
            for: request, limit: ForgeLogTrim.defaultLimit, keepingTail: true,
            redirects: GitboyRedirectPolicy(host: host))
        let http = response.http
        guard (200..<300).contains(http.statusCode) else {
            throw GitboyTransport.error(status: http.statusCode, headers: http, data: response.data)
        }
        return response.logText
    }

    /// Follows pipeline events until the run finishes.
    public nonisolated func watch(_ run: ForgeRun) -> AsyncThrowingStream<ForgeRunDetail, Error> {
        watch(run, poller: ForgePoller())
    }

    nonisolated func watch(_ run: ForgeRun, poller: ForgePoller) -> AsyncThrowingStream<ForgeRunDetail, Error> {
        watchers.stream { continuation in
            guard run.repo.host == self.host else { throw ForgeError.invalidHost }
            #if os(Linux)
            try await poller.poll(into: continuation, finished: { $0.run.status.isTerminal }) {
                try await self.run(in: run.repo, id: run.runID)
            }
            #else
            do {
                try await self.streamRun(run, into: continuation, poller: poller)
            } catch is GitboyRunEventsUnavailable {
                try await poller.poll(into: continuation, finished: { $0.run.status.isTerminal }) {
                    try await self.run(in: run.repo, id: run.runID)
                }
            }
            #endif
        }
    }

    /// Live log over gitboy's SSE endpoint. The stream is re-opened once, from
    /// the last byte delivered, if the connection drops before `done`.
    public nonisolated func liveLog(of job: ForgeJob) -> AsyncThrowingStream<ForgeLogEvent, Error> {
        guard job.run.repo.host == host else {
            return AsyncThrowingStream { $0.finish(throwing: ForgeError.invalidHost) }
        }
        return watchers.stream { continuation in
            try await self.streamLog(of: job, into: continuation)
        }
    }
}

// MARK: - Internals

extension GitboyClient {
    /// gitboy job status words, in this layer's cases. An unknown word is
    /// queued: it is not a terminal state, so the UI keeps polling.
    static func runStatus(_ raw: String?) -> ForgeRunStatus {
        switch (raw ?? "").lowercased() {
        case "created", "queued", "pending", "claimed": return .queued
        case "running": return .running
        case "success": return .success
        case "failed", "error": return .failed
        case "canceled", "cancelled": return .canceled
        case "skipped": return .skipped
        case "blocked", "manual", "waiting": return .waiting
        default: return .queued
        }
    }

    /// The newest attempt of each job name, in stage order (a stage the
    /// pipeline does not list sorts last), then by name.
    static func newestJobs(_ jobs: [GitboyRunJobDTO],
                           stages: [String]) -> [GitboyRunJobDTO] {
        var newest: [String: GitboyRunJobDTO] = [:]
        for job in jobs {
            let name = Self.jobName(job.name)
            if let seen = newest[name], (job.attempt ?? 0) < (seen.attempt ?? 0) { continue }
            newest[name] = job
        }
        func rank(_ stage: String?) -> Int {
            guard let stage, let index = stages.firstIndex(of: stage) else { return stages.count }
            return index
        }
        return newest.values.sorted { lhs, rhs in
            let left = rank(lhs.stage)
            let right = rank(rhs.stage)
            if left != right { return left < right }
            return Self.jobName(lhs.name) < Self.jobName(rhs.name)
        }
    }

    private static func jobName(_ raw: String?) -> String {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "Job"
        }
        return raw
    }

    private static func runSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func post(_ path: String) async throws {
        let bearer = try authorization()
        _ = try await transport.send(path, method: "POST", bearer: bearer)
    }

    /// Pumps one connection into `continuation`. Returns true when the server
    /// said `done`; false when the connection ended without one.
    private func pumpLog(of job: ForgeJob, bearer: String, from offset: Int,
                         into continuation: AsyncThrowingStream<ForgeLogEvent, Error>.Continuation,
                         lastNext: inout Int) async throws -> Bool {
        var query: [URLQueryItem] = []
        if offset > 0 {
            query.append(URLQueryItem(name: "offset", value: String(offset)))
        }
        let request = try transport.makeRequest(
            "\(Self.repoPath(job.run.repo))/jobs/\(Self.runSegment(job.jobID))/log/stream",
            query: query,
            accept: "text/event-stream", bearer: bearer)
        let bytes = try await transport.eventBytes(for: request)

        var parser = ForgeSSEParser()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard let event = try parser.feed(byte) else { continue }
            if try forward(event, into: continuation, lastNext: &lastNext) { return true }
        }
        // A server that closes right after `done` without the dispatching blank
        // line still ends this stream as finished, not as a dropped socket.
        if let event = try parser.finish() {
            // Only an undispatched event at EOF can be a partial JSON frame.
            // Reconnect at the last complete chunk without advancing its offset.
            guard (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) != nil else {
                return false
            }
            return try forward(event, into: continuation, lastNext: &lastNext)
        }
        return false
    }

    /// One parsed event into the stream. Returns true when the server said
    /// `done` and the stream is finished.
    private func forward(_ event: ForgeSSEEvent,
                         into continuation: AsyncThrowingStream<ForgeLogEvent, Error>.Continuation,
                         lastNext: inout Int) throws -> Bool {
        guard let decoded = try ForgeLogStreamEvent(event) else { return false }
        switch decoded {
        case .chunk(_, let next, let text):
            // After a reconnect an exact replay is harmless; a chunk whose
            // end this client already has is dropped.
            guard next > lastNext else { return false }
            lastNext = next
            continuation.yield(.text(text))
            return false
        case .done(let status):
            // Two of gitboy's closing words are not job statuses: the token
            // lost its access while the log was being read, or the job is gone.
            switch status.lowercased() {
            case "timeout":
                // The server closes a long stream on a time limit. The job is
                // not over: pick the log up again from the last byte read.
                throw GitboyStreamTimeout()
            case "access_revoked":
                throw ForgeError.unauthorized("Access to this job's log was revoked.")
            case "deleted":
                // The job was removed while its log was being read.
                throw ForgeError.notFound
            default:
                break
            }
            let result = Self.runStatus(status)
            guard result.isTerminal else { throw ForgeError.invalidResponse }
            continuation.yield(.finished(result))
            continuation.finish()
            return true
        }
    }

    private func streamLog(of job: ForgeJob,
                           into continuation: AsyncThrowingStream<ForgeLogEvent, Error>.Continuation) async throws {
        guard !job.jobID.isEmpty else { throw ForgeError.invalidResponse }
        let bearer = try authorization()
        var next = 0
        var failures = 0
        while true {
            try Task.checkCancellation()
            do {
                if try await pumpLog(of: job, bearer: bearer, from: next,
                                     into: continuation, lastNext: &next) { return }
                if failures >= 1 { throw ForgeError.invalidResponse }
            } catch is GitboyStreamTimeout {
                continue
            } catch let error as ForgeError {
                throw error
            } catch {
                if failures >= 1 { throw ForgeError.invalidResponse }
            }
            failures += 1
        }
    }
}

/// gitboy closed a stream on its time limit while work was still running.
struct GitboyStreamTimeout: Error {}

#if !os(Linux)
extension GitboyClient {
    private func streamRun(_ run: ForgeRun,
                           into continuation: AsyncThrowingStream<ForgeRunDetail, Error>.Continuation,
                           poller: ForgePoller) async throws {
        var state = GitboyRunWatchState(rerunSupport: rerunSupport)
        var retries = 0
        while true {
            try Task.checkCancellation()
            let previousID = state.lastEventID
            let disconnect: Error
            do {
                if try await pumpRun(run, state: &state, into: continuation) { return }
                disconnect = ForgeError.invalidResponse
            } catch is GitboyStreamTimeout {
                // A normal server rotation is a healthy connection, even
                // when no changes arrived since the last acknowledged ID.
                retries = 0
                continue
            } catch ForgeError.rateLimited(let until) {
                try await poller.waitForRateLimit(until: until, minimum: 1)
                continue
            } catch let error as URLError {
                disconnect = error
            }
            try Task.checkCancellation()
            if previousID != state.lastEventID { retries = 0 }
            guard retries < 6 else { throw disconnect }
            try await poller.sleep(min(pow(2.0, Double(retries)), 30))
            retries += 1
        }
    }

    /// Returns true when the server says the pipeline is finished.
    private func pumpRun(
        _ run: ForgeRun, state: inout GitboyRunWatchState,
        into continuation: AsyncThrowingStream<ForgeRunDetail, Error>.Continuation
    ) async throws -> Bool {
        var request = try transport.makeRequest(
            "\(Self.repoPath(run.repo))/pipelines/\(Self.runSegment(run.runID))/events",
            accept: "text/event-stream", bearer: authorization())
        if let id = state.lastEventID, !id.isEmpty {
            request.setValue(id, forHTTPHeaderField: "Last-Event-ID")
        }
        let bytes: ForgeResponseBytes
        do {
            bytes = try await transport.eventBytes(for: request)
        } catch ForgeError.notFound where state.lastEventID == nil {
            throw GitboyRunEventsUnavailable()
        }
        var parser = ForgeSSEParser()
        // Only the final ID acknowledges a change set. Drop any pending events
        // if the connection ends so a resume starts from the same state as the server.
        var pending: [ForgeSSEEvent] = []
        for try await byte in bytes {
            try Task.checkCancellation()
            if let event = try parser.feed(byte),
               let finished = try state.receive(event, for: run, pending: &pending, into: continuation) {
                return finished
            }
        }
        if let event = try parser.finish() {
            // A dropped connection can leave the last event's JSON incomplete.
            if (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) == nil {
                return false
            }
            return try state.receive(event, for: run, pending: &pending, into: continuation) ?? false
        }
        return false
    }
}

private struct GitboyRunEventsUnavailable: Error {}

private struct GitboyRunWatchState {
    private let rerunSupport: GitboyRerunSupport

    init(rerunSupport: GitboyRerunSupport) {
        self.rerunSupport = rerunSupport
    }

    private var pipeline: GitboyRunDTO?
    private var jobs: [GitboyRunJobDTO] = []
    private var stages: [String] = []
    private var previous: ForgeRunDetail?
    private(set) var lastEventID: String?

    /// A nil result leaves this connection open.
    mutating func receive(
        _ event: ForgeSSEEvent, for run: ForgeRun, pending: inout [ForgeSSEEvent],
        into continuation: AsyncThrowingStream<ForgeRunDetail, Error>.Continuation
    ) throws -> Bool? {
        switch event.event {
        case "pipeline", "job":
            pending.append(event)
            guard let id = event.id else { return nil }
            try flush(&pending, for: run, into: continuation)
            lastEventID = id
            return nil
        case "done":
            guard case .done(let status)? = try ForgeLogStreamEvent(event) else {
                throw ForgeError.invalidResponse
            }
            switch status.lowercased() {
            case "timeout": throw GitboyStreamTimeout()
            case "access_revoked": throw ForgeError.unauthorized("Access to this pipeline was revoked.")
            case "deleted": throw ForgeError.notFound
            default:
                try flush(&pending, for: run, into: continuation)
                guard let previous, previous.run.status == GitboyClient.runStatus(status),
                      previous.run.status.isTerminal else { throw ForgeError.invalidResponse }
                return true
            }
        default:
            return nil
        }
    }

    private mutating func flush(
        _ pending: inout [ForgeSSEEvent], for run: ForgeRun,
        into continuation: AsyncThrowingStream<ForgeRunDetail, Error>.Continuation
    ) throws {
        for event in pending {
            try Task.checkCancellation()
            if event.event == "pipeline" {
                let update: GitboyRunDTO = try decode(event)
                pipeline = update
                if let snapshot = update.jobs {
                    jobs = snapshot
                    stages = update.stages ?? []
                } else if let order = update.stages {
                    stages = order
                }
            } else {
                let job: GitboyRunJobDTO = try decode(event)
                guard pipeline != nil, let id = job.id, !id.isEmpty else {
                    throw ForgeError.invalidResponse
                }
                if let index = jobs.firstIndex(where: { $0.id == id }) {
                    jobs[index] = job
                } else {
                    jobs.append(job)
                }
            }
            guard let current = pipeline?.forgeRun(repo: run.repo, fallbackIID: Int(run.runID)) else {
                throw ForgeError.invalidResponse
            }
            let detail = GitboyClient.runDetail(current, jobs: jobs, stages: stages,
                                                supportsRerun: rerunSupport.enabled)
            if detail != previous {
                previous = detail
                if case .terminated = continuation.yield(detail) { throw CancellationError() }
            }
        }
        pending.removeAll(keepingCapacity: true)
    }

    private func decode<Value: Decodable>(_ event: ForgeSSEEvent) throws -> Value {
        guard let value = try? JSONDecoder().decode(Value.self, from: Data(event.data.utf8)) else {
            throw ForgeError.invalidResponse
        }
        return value
    }
}
#endif
