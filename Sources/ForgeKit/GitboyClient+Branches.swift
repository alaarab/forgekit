import Foundation

extension GitboyClient {
    /// Read the branch's repository status. The token needs `read:repo`.
    public func branchStatus(in repo: ForgeRepo, branch: String? = nil) async throws -> ForgeBranchStatus {
        guard repo.host == host else { throw ForgeError.invalidHost }
        var query = URLComponents()
        if let branch { query.queryItems = [URLQueryItem(name: "branch", value: branch)] }
        // gitboy's query parser treats a bare plus as a space.
        let suffix = query.percentEncodedQuery.map { "?" + $0.replacingOccurrences(of: "+", with: "%2B") } ?? ""
        let (data, _) = try await transport.send(Self.repoPath(repo) + "/status" + suffix,
                                                 bearer: authorization())
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer()
            guard let date = ISO8601Dates.parse(try value.decode(String.self)) else {
                throw ForgeError.invalidResponse
            }
            return date
        }
        guard let status = try? decoder.decode(ForgeBranchStatus.self, from: data) else {
            throw ForgeError.invalidResponse
        }
        return status
    }

    /// Rebase a branch using an account token with `write:repo`.
    public func rebaseBranch(in repo: ForgeRepo, branch: String, onto: String? = nil,
                             expectedHeadSHA: String) async throws -> ForgeBranchRebaseResult {
        guard repo.host == host else { throw ForgeError.invalidHost }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        guard let segment = branch.addingPercentEncoding(withAllowedCharacters: allowed),
              !segment.isEmpty, segment != ".", segment != ".." else {
            throw ForgeError.validation("Use a valid branch name.")
        }
        var payload = ["expected_head_sha": expectedHeadSHA]
        payload["onto"] = onto
        let body = try JSONEncoder().encode(payload)
        let path = "\(Self.repoPath(repo))/branches/\(segment)/rebase"
        let (data, _) = try await transport.send(path, method: "POST", body: body,
                                                 bearer: authorization())
        guard let result = try? JSONDecoder().decode(ForgeBranchRebaseResult.self, from: data) else {
            throw ForgeError.invalidResponse
        }
        return result
    }
}
