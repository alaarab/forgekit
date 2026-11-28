import Foundation
import ForgeKit

extension FixtureForge {
    public func tree(in repo: ForgeRepo, ref: String?, path: String) async throws -> [ForgeTreeEntry] {
        try await repositoryCode(repo) { code in
            try Self.requireValue(code.trees[ref ?? repo.defaultBranch]?[path])
        }
    }

    public func file(in repo: ForgeRepo, ref: String?, path: String, maxBytes: Int) async throws -> ForgeFileContent {
        try await repositoryCode(repo) { code in
            guard maxBytes > 0 else { throw ForgeError.validation("The file byte limit must be positive.") }
            let file = try Self.requireValue(code.files[ref ?? repo.defaultBranch]?.first { $0.path == path })
            return Self.preview(file, maxBytes: maxBytes)
        }
    }

    public func readme(in repo: ForgeRepo, ref: String?) async throws -> ForgeFileContent? {
        try await repositoryCode(repo) { code in
            let ref = ref ?? repo.defaultBranch
            guard let path = code.readmePaths[ref],
                  let file = code.files[ref]?.first(where: { $0.path == path }) else { return nil }
            return Self.preview(file, maxBytes: ForgeFileContent.defaultMaxBytes)
        }
    }

    public func branches(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeBranch> {
        try await repositoryCode(repo) { ForgePage(items: $0.branches, next: nil) }
    }

    public func tags(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeTag> {
        try await repositoryCode(repo) { ForgePage(items: $0.tags, next: nil) }
    }

    public func commits(in repo: ForgeRepo, ref: String?, path: String?, cursor: String?) async throws -> ForgePage<ForgeCommit> {
        try await repositoryCode(repo) { code in
            let entries = code.history[ref ?? repo.defaultBranch] ?? []
            let items = entries.map(\.commit).filter { commit in
                guard let path, !path.isEmpty else { return true }
                return code.changedPaths[commit.sha]?.contains(path) == true
            }
            return ForgePage(items: items, next: nil)
        }
    }

    public func commit(in repo: ForgeRepo, sha: String) async throws -> ForgeCommitDetail {
        try await repositoryCode(repo) { code in
            try Self.requireValue(code.history.values.lazy.flatMap { $0 }.first { $0.commit.sha == sha })
        }
    }

    private func repositoryCode<T>(_ repo: ForgeRepo, body: (RepositoryCode) throws -> T) async throws -> T {
        try await access(.codeBrowsing, "browse repository code") { data in
            _ = try Self.requireValue(data.repos.first { $0.id == repo.id })
            return try body(data.code[repo.id] ?? RepositoryCode())
        }
    }

    private static func preview(_ file: ForgeFileContent, maxBytes: Int) -> ForgeFileContent {
        .init(path: file.path, ref: file.ref, size: file.size,
              data: file.data.prefix(maxBytes), isTruncated: file.isTruncated || file.data.count > maxBytes)
    }
}
