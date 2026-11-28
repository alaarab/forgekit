import Foundation

/// One read's HTTP status and JSON body. An empty server response has a JSON null body.
public struct ForgeBatchResponse: Hashable, Sendable {
    public let status: Int
    public let body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}
