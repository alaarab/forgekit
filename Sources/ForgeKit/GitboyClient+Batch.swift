import Foundation

extension GitboyClient {
    /// Read up to 20 JSON endpoints in one request. Each read needs its normal token scopes.
    /// Paths start with `/api/v1/` or are relative to that prefix, such as `/user`.
    public func batch(_ paths: [String]) async throws -> [ForgeBatchResponse] {
        if paths.isEmpty { return [] }
        guard paths.count <= 20 else {
            throw ForgeError.validation("A batch can contain at most 20 reads.")
        }
        let requests = try paths.map { ["path": try Self.batchPath($0)] }
        let body = try JSONEncoder().encode(["requests": requests])
        let (data, _) = try await transport.send("batch", method: "POST",
                                                 body: body, bearer: authorization())
        guard let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let responses = envelope["responses"] as? [[String: Any]],
              responses.count == paths.count else {
            throw ForgeError.invalidResponse
        }
        return try responses.map { response in
            guard let status = response["status"] as? Int, (100...599).contains(status),
                  let value = response["body"],
                  let body = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed) else {
                throw ForgeError.invalidResponse
            }
            return ForgeBatchResponse(status: status, body: body)
        }
    }

    private static func batchPath(_ path: String) throws -> String {
        let prefix = "/api/v1/"
        let invalid = ForgeError.validation("Use a relative gitboy API path for each batch read.")
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(CharacterSet(charactersIn: "#\\"))
        guard path.hasPrefix("/"), !path.hasPrefix("//"),
              path.rangeOfCharacter(from: forbidden) == nil else { throw invalid }
        if path.hasPrefix("/api/"), !path.hasPrefix(prefix) { throw invalid }
        let fullPath = path.hasPrefix(prefix) ? path : "/api/v1" + path
        guard fullPath.utf16.count <= 2048,
              let components = URLComponents(string: fullPath),
              components.scheme == nil, components.host == nil,
              components.string == fullPath else { throw invalid }
        for segment in components.percentEncodedPath.split(separator: "/") {
            guard let decoded = segment.removingPercentEncoding,
                  decoded != ".", decoded != ".." else { throw invalid }
        }
        return fullPath
    }
}
