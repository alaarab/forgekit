import Foundation

/// The optional code browsing interface for a custom GitHub transport.
public protocol GitHubCodeTransport: GitHubTransport {
    func tree(in repo: ForgeRepo, ref: String?, path: String) async throws -> [ForgeTreeEntry]
    func file(in repo: ForgeRepo, ref: String?, path: String, maxBytes: Int) async throws -> ForgeFileContent
    func readme(in repo: ForgeRepo, ref: String?) async throws -> ForgeFileContent?
    func branches(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeBranch>
    func tags(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeTag>
    func commits(in repo: ForgeRepo, ref: String?, path: String?, cursor: String?) async throws -> ForgePage<ForgeCommit>
    func commit(in repo: ForgeRepo, sha: String) async throws -> ForgeCommitDetail
}

extension GitHubForge {
    private func codeTransport(for repo: ForgeRepo) throws -> any GitHubCodeTransport {
        guard repo.host == host else { throw ForgeError.invalidHost }
        guard let transport = base as? any GitHubCodeTransport else {
            throw ForgeError.server(status: 0, message: "This GitHub transport can't browse repository code.")
        }
        return transport
    }

    public func tree(in repo: ForgeRepo, ref: String?, path: String) async throws -> [ForgeTreeEntry] {
        try await github { try await codeTransport(for: repo).tree(in: repo, ref: ref, path: path) }
    }

    public func file(in repo: ForgeRepo, ref: String?, path: String, maxBytes: Int) async throws -> ForgeFileContent {
        try await github { try await codeTransport(for: repo).file(in: repo, ref: ref, path: path, maxBytes: maxBytes) }
    }

    public func readme(in repo: ForgeRepo, ref: String?) async throws -> ForgeFileContent? {
        try await github { try await codeTransport(for: repo).readme(in: repo, ref: ref) }
    }

    public func branches(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeBranch> {
        try await github { try await codeTransport(for: repo).branches(in: repo, cursor: cursor) }
    }

    public func tags(in repo: ForgeRepo, cursor: String?) async throws -> ForgePage<ForgeTag> {
        try await github { try await codeTransport(for: repo).tags(in: repo, cursor: cursor) }
    }

    public func commits(in repo: ForgeRepo, ref: String?, path: String?,
                        cursor: String?) async throws -> ForgePage<ForgeCommit> {
        try await github { try await codeTransport(for: repo).commits(in: repo, ref: ref, path: path, cursor: cursor) }
    }

    public func commit(in repo: ForgeRepo, sha: String) async throws -> ForgeCommitDetail {
        try await github { try await codeTransport(for: repo).commit(in: repo, sha: sha) }
    }
}
