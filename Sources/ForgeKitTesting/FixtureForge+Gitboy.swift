import Foundation
import ForgeKit

extension FixtureForge {
    public func branchStatus(in repo: ForgeRepo, branch: String?) async throws -> ForgeBranchStatus {
        try await access(.hasBranchStatus, "show repository branch status") { data in
            try Self.requireValue(data.branchStatuses[repo.id]?[branch ?? repo.defaultBranch])
        }
    }

    /// Applies a configured rebase result and updates the branch's stored tip.
    public func rebaseBranch(in repo: ForgeRepo, branch: String, onto: String?,
                             expectedHeadSHA: String) async throws -> ForgeBranchRebaseResult {
        try await access(.canRebaseBranch, "rebase a branch") { data in
            let result = try Self.requireValue(data.rebases[repo.id]?[branch])
            let old = data.branchStatuses[repo.id]?[branch]
            let branchSHA = data.code[repo.id]?.branches.first { $0.name == branch }?.sha
            guard (old?.sha ?? branchSHA ?? result.oldSHA) == expectedHeadSHA,
                  result.oldSHA == expectedHeadSHA else {
                throw ForgeError.conflict("The branch head changed. Reload before rebasing.")
            }
            if let ontoStatus = data.branchStatuses[repo.id]?[onto ?? repo.defaultBranch],
               ontoStatus.sha != result.ontoSHA { throw ForgeError.notFound }
            if let old, !result.wasUpToDate {
                data.branchStatuses[repo.id]?[branch] = .init(
                    branch: branch, sha: result.newSHA, subject: old.subject, defaultBranch: old.defaultBranch,
                    ahead: result.commits, behind: 0, pullRequest: old.pullRequest, isProtected: old.isProtected)
            }
            if var code = data.code[repo.id], let index = code.branches.firstIndex(where: { $0.name == branch }) {
                let old = code.branches[index]
                code.branches[index] = .init(name: branch, sha: result.newSHA,
                                             isDefault: old.isDefault, isProtected: old.isProtected)
                data.code[repo.id] = code
            }
            return result
        }
    }

    /// Returns the configured pipeline for this repository's snapshot, if any.
    public func testSnapshot(in repo: ForgeRepo, baseSHA: String, changes: [ForgeSnapshotChange],
                             message: String?, workspace: String?) async throws -> ForgeRun? {
        try await access(.canTestSnapshots, "test a working-tree snapshot") { data in
            _ = try Self.requireValue(data.repos.first { $0.id == repo.id })
            guard let run = data.snapshotRuns[repo.id] else { return nil }
            if !data.runs.contains(where: { $0.run.id == run.run.id }) {
                data.runs.append(run)
            }
            return run.run
        }
    }

    public func batch(_ paths: [String]) async throws -> [ForgeBatchResponse] {
        try await access(.canBatchReads, "batch API reads") { data in
            guard paths.count <= 20 else { throw ForgeError.validation("A batch can contain at most 20 reads.") }
            return paths.map { path in
                let relative = path.hasPrefix("/api/v1/") ? String(path.dropFirst(7)) : path
                return data.batchResponses[relative] ?? ForgeBatchResponse(status: 404, body: Foundation.Data("null".utf8))
            }
        }
    }
}
