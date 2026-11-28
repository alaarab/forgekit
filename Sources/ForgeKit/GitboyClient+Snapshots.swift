import Foundation

private struct GitboySnapshotRequest: Encodable {
    let baseSHA: String
    let changes: [ForgeSnapshotChange]
    let message: String?
    let workspace: String?

    enum CodingKeys: String, CodingKey {
        case baseSHA = "base_sha"
        case changes, message, workspace
    }
}

private struct GitboySnapshotResponse: Decodable {
    let sha: String?
    let tree: String
    let ref: String?
    let unchanged: Bool?
    let pipeline: Pipeline?

    struct Pipeline: Decodable {
        let iid: Int
        let status: String
        let htmlURL: String

        enum CodingKeys: String, CodingKey {
            case iid, status
            case htmlURL = "html_url"
        }
    }
}

extension GitboyClient {
    /// Test working-tree changes with an account token that has `write:repo`.
    /// A workspace identifies snapshots that replace one another.
    /// Returns nil for an unchanged tree or a snapshot with no pipeline.
    public func testSnapshot(in repo: ForgeRepo, baseSHA: String, changes: [ForgeSnapshotChange],
                             message: String? = nil, workspace: String? = nil) async throws -> ForgeRun? {
        guard repo.host == host else { throw ForgeError.invalidHost }
        let body = try JSONEncoder().encode(GitboySnapshotRequest(
            baseSHA: baseSHA, changes: changes, message: message, workspace: workspace))
        let (data, _) = try await transport.send(Self.repoPath(repo) + "/snapshots",
                                                 method: "POST", body: body, bearer: authorization())
        guard let result = try? JSONDecoder().decode(GitboySnapshotResponse.self, from: data) else {
            throw ForgeError.invalidResponse
        }
        if result.unchanged == true { return nil }
        guard let sha = result.sha, let ref = result.ref else { throw ForgeError.invalidResponse }
        guard let pipeline = result.pipeline else { return nil }
        return ForgeRun(repo: repo, runID: String(pipeline.iid), number: pipeline.iid,
                        title: "Pipeline #\(pipeline.iid)", workflow: nil, branch: ref,
                        sha: sha, event: "snapshot", actor: nil,
                        status: Self.runStatus(pipeline.status), createdAt: nil, updatedAt: nil,
                        webURL: GitboyRunDTO.webLink(pipeline.htmlURL)
                            ?? GitboyRunURLs.pipeline(host: host, owner: repo.owner,
                                                      name: repo.name, iid: pipeline.iid))
    }
}
