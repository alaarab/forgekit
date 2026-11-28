import Foundation
import ForgeKit

extension FixtureForge {
    public func runs(in repo: ForgeRepo, branch: String?, cursor: String?) async throws -> ForgePage<ForgeRun> {
        try await access(.pipelines, "list runs") { data in
            let items = data.runs.map(\.run).filter {
                $0.repo.id == repo.id && (branch == nil || $0.branch == branch)
            }.sorted {
                let left = $0.createdAt ?? .distantPast
                let right = $1.createdAt ?? .distantPast
                return left == right ? ($0.number ?? 0) > ($1.number ?? 0) : left > right
            }
            return ForgePage(items: items, next: nil)
        }
    }

    public func run(in repo: ForgeRepo, id runID: String) async throws -> ForgeRunDetail {
        try await access(.pipelines, "show a run") { data in
            let detail = try Self.requireValue(data.runs.first { $0.run.repo.id == repo.id && $0.run.runID == runID })
            return ForgeRunDetail(run: detail.run, jobs: detail.jobs,
                                  canRerunAll: detail.canRerunAll && capabilities.contains(.rerunWholeRun),
                                  canRetryFailed: detail.canRetryFailed && capabilities.contains(.retryFailed),
                                  canCancel: detail.canCancel)
        }
    }

    public func perform(_ action: ForgeRunAction, on run: ForgeRun) async throws {
        try await access(.pipelines, "change a run") { data in
            let index = try Self.runIndex(run, in: data)
            let detail = data.runs[index]
            let jobs: [ForgeJob]
            let status: ForgeRunStatus
            switch action {
            case .cancel:
                guard detail.canCancel else { throw Self.unsupported("cancel this run") }
                jobs = detail.jobs.map { $0.status.isTerminal ? $0 : Self.updatedJob($0, status: .canceled) }
                status = .canceled
            case .retryFailed:
                try require(.retryFailed, "retry failed jobs")
                guard detail.canRetryFailed else { throw Self.unsupported("retry this run's failed jobs") }
                jobs = detail.jobs.map { $0.status == .failed ? Self.restart($0, in: &data) : $0 }
                status = .running
            case .rerunAll:
                try require(.rerunWholeRun, "rerun a whole run")
                guard detail.canRerunAll else { throw Self.unsupported("rerun this run") }
                jobs = detail.jobs.map { Self.restart($0, in: &data) }
                status = .running
            }
            data.runs[index] = Self.updatedRun(detail.run, jobs: jobs, status: status)
        }
    }

    public func perform(_ action: ForgeJobAction, on job: ForgeJob) async throws {
        try await access(.pipelines, "change a job") { data in
            let index = try Self.runIndex(job.run, in: data)
            let detail = data.runs[index]
            var jobs = detail.jobs
            let jobIndex = try Self.requireValue(jobs.firstIndex { $0.id == job.id })
            let current = jobs[jobIndex]
            switch action {
            case .cancel:
                try require(.cancelJob, "cancel a single job")
                guard !current.status.isTerminal else { throw Self.unsupported("cancel this job") }
                jobs[jobIndex] = Self.updatedJob(current, status: .canceled)
            case .retry:
                try require(.retryFailed, "retry a job")
                guard current.status == .failed || current.status == .canceled else {
                    throw Self.unsupported("retry this job")
                }
                jobs[jobIndex] = Self.restart(current, in: &data)
            case .play:
                try require(.playJob, "start a waiting job")
                guard current.status == .waiting else { throw Self.unsupported("start this job") }
                data.logs[current.id] = "Starting \(current.name)…\n"
                jobs[jobIndex] = Self.updatedJob(current, status: .running, startedAt: Date())
            }
            data.runs[index] = Self.updatedRun(detail.run, jobs: jobs, status: Self.runStatus(jobs))
        }
    }

    public func log(of job: ForgeJob) async throws -> String {
        try await logSnapshot(of: job).text
    }

    /// Replay a snapshot of the log and end with the job's stored status.
    public func liveLog(of job: ForgeJob) -> AsyncThrowingStream<ForgeLogEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (text, status) = try await logSnapshot(of: job)
                    if !text.isEmpty {
                        let size = capabilities.contains(.liveLogs) ? (text.count + 2) / 3 : text.count
                        var remaining = text[...]
                        while !remaining.isEmpty {
                            let chunk = remaining.prefix(size)
                            continuation.yield(.text(String(chunk)))
                            remaining = remaining.dropFirst(chunk.count)
                            if !remaining.isEmpty { try await delay() }
                        }
                    }
                    continuation.yield(.finished(status))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func logSnapshot(of job: ForgeJob) async throws -> (text: String, status: ForgeRunStatus) {
        try await access(.pipelines, "read job logs") { data in
            let index = try Self.runIndex(job.run, in: data)
            let current = try Self.requireValue(data.runs[index].jobs.first { $0.id == job.id })
            let text = capabilities.contains(.liveLogs) || current.status.isTerminal ? data.logs[job.id] ?? "" : ""
            return (ForgeLogTrim.lastBytes(text), current.status)
        }
    }

    private static func runIndex(_ run: ForgeRun, in data: Data) throws -> Int {
        try requireValue(data.runs.firstIndex { $0.run.id == run.id })
    }

    private static func restart(_ job: ForgeJob, in data: inout Data) -> ForgeJob {
        data.logs[job.id] = "Starting \(job.name)…\n"
        return updatedJob(job, status: .running, attempt: (job.attempt ?? 1) + 1, startedAt: Date())
    }

    private static func runStatus(_ jobs: [ForgeJob]) -> ForgeRunStatus {
        if jobs.contains(where: { $0.status == .running }) { return .running }
        if jobs.contains(where: { $0.status == .queued }) { return .queued }
        if jobs.contains(where: { $0.status == .waiting }) { return .waiting }
        if jobs.contains(where: { $0.status == .failed && !$0.allowFailure }) { return .failed }
        if jobs.contains(where: { $0.status == .canceled }) { return .canceled }
        return jobs.allSatisfy { $0.status == .skipped } ? .skipped : .success
    }

    private static func updatedJob(_ job: ForgeJob, status: ForgeRunStatus, attempt: Int? = nil,
                                   startedAt: Date? = nil) -> ForgeJob {
        .init(run: job.run, jobID: job.jobID, name: job.name, stage: job.stage, status: status,
              attempt: attempt ?? job.attempt, allowFailure: job.allowFailure,
              failureReason: status == .failed ? job.failureReason : nil,
              startedAt: startedAt ?? job.startedAt, finishedAt: status.isTerminal ? Date() : nil,
              runnerName: job.runnerName, webURL: job.webURL)
    }

    private static func updatedRun(_ run: ForgeRun, jobs: [ForgeJob], status: ForgeRunStatus) -> ForgeRunDetail {
        let updated = ForgeRun(repo: run.repo, runID: run.runID, number: run.number, title: run.title,
                               workflow: run.workflow, branch: run.branch, sha: run.sha, event: run.event,
                               actor: run.actor, status: status, createdAt: run.createdAt, updatedAt: Date(),
                               webURL: run.webURL)
        let updatedJobs = jobs.map { job in
            ForgeJob(run: updated, jobID: job.jobID, name: job.name, stage: job.stage, status: job.status,
                     attempt: job.attempt, allowFailure: job.allowFailure, failureReason: job.failureReason,
                     startedAt: job.startedAt, finishedAt: job.finishedAt, runnerName: job.runnerName, webURL: job.webURL)
        }
        return .init(run: updated, jobs: updatedJobs, canRerunAll: status.isTerminal,
                     canRetryFailed: jobs.contains { $0.status == .failed }, canCancel: !status.isTerminal)
    }

    public func workflows(in repo: ForgeRepo, ref: String?) async throws -> [ForgeWorkflow] {
        try await access(.startRuns, "list what can be started") { data in
            data.workflows.filter { $0.repo.id == repo.id }
        }
    }

    public func start(_ workflow: ForgeWorkflow, ref: String, inputs: [String: String]) async throws -> ForgeRun? {
        try await access(.startRuns, "start a run") { data in
            let stored = try Self.requireValue(data.workflows.first { $0.id == workflow.id })
            for input in stored.inputs {
                let value = inputs[input.name] ?? input.defaultValue
                if input.isRequired && (value ?? "").isEmpty {
                    throw ForgeError.validation("Enter a value for \(input.name).")
                }
                if let value, !input.options.isEmpty, !input.options.contains(value) {
                    throw ForgeError.validation("Choose a valid value for \(input.name).")
                }
            }
            let runs = data.runs.lazy.map(\.run).filter { $0.repo.id == stored.repo.id }
            let number = (runs.compactMap(\.number).max() ?? 0) + 1
            let runID = UUID().uuidString
            let now = Date()
            let run = ForgeRun(repo: stored.repo, runID: runID, number: number, title: stored.name,
                               workflow: stored.path ?? stored.name, branch: ref, sha: Self.newSHA(),
                               event: "manual", actor: data.user.login, status: .queued,
                               createdAt: now, updatedAt: now,
                               webURL: Self.runURL(in: stored.repo, id: runID))
            let job = ForgeJob(run: run, jobID: "build", name: "Build", stage: nil, status: .queued,
                               attempt: 1, allowFailure: false, failureReason: nil, startedAt: nil,
                               finishedAt: nil, runnerName: nil, webURL: run.webURL)
            data.runs.append(.init(run: run, jobs: [job], canRerunAll: false, canRetryFailed: false, canCancel: true))
            return run
        }
    }

    static func runURL(in repo: ForgeRepo, id: String) -> URL {
        let path = repo.host.kind == .github ? "actions/runs" : "pipelines"
        return repo.webURL.appendingPathComponent("\(path)/\(id)")
    }
}
