import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// A response body read one byte at a time, for the live-log event stream.
//
// Apple platforms stream it as it arrives (`URLSession.AsyncBytes`).
// swift-corelibs-foundation has no `bytes(for:)`, so on Linux the body is read
// whole and then iterated: the same events in the same order, delivered when
// the response ends. Linux only builds and tests this package; no app ships
// from it, so nothing there waits on a live stream.

#if canImport(FoundationNetworking)
struct ForgeResponseBytes: AsyncSequence {
    typealias Element = UInt8

    let data: Data

    struct AsyncIterator: AsyncIteratorProtocol {
        var iterator: Data.Iterator

        mutating func next() async throws -> UInt8? {
            iterator.next()
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(iterator: data.makeIterator())
    }
}

extension URLSession {
    func forgeBytes(for request: URLRequest,
                    delegate: any URLSessionTaskDelegate) async throws -> (ForgeResponseBytes, URLResponse) {
        let (data, response) = try await forgeData(for: request, delegate: delegate)
        return (ForgeResponseBytes(data: data), response)
    }
}
#else
typealias ForgeResponseBytes = URLSession.AsyncBytes

extension URLSession {
    func forgeBytes(for request: URLRequest,
                    delegate: any URLSessionTaskDelegate) async throws -> (ForgeResponseBytes, URLResponse) {
        try await bytes(for: request, delegate: delegate)
    }
}
#endif

extension URLSession {
    func forgeData(for request: URLRequest,
                   delegate: any URLSessionTaskDelegate) async throws -> (Data, URLResponse) {
#if canImport(FoundationNetworking)
        // Corelibs checks the task's delegate when deciding whether to follow a redirect.
        // Swift 6.1's async data(for:delegate:) does not set that property.
        try Task.checkCancellation()
        let (stream, continuation) = AsyncThrowingStream<(Data, URLResponse), Error>.makeStream()
        let task = dataTask(with: request) { data, response, error in
            if let error {
                continuation.finish(throwing: error)
            } else if let data, let response {
                continuation.yield((data, response))
                continuation.finish()
            } else {
                continuation.finish(throwing: ForgeError.invalidResponse)
            }
        }
        task.delegate = delegate
        continuation.onTermination = { [weak task] termination in
            if case .cancelled = termination { task?.cancel() }
        }
        task.resume()
        var iterator = stream.makeAsyncIterator()
        guard let result = try await iterator.next() else { throw CancellationError() }
        return result
#else
        return try await data(for: request, delegate: delegate)
#endif
    }
}

/// The part of a response read before reaching its byte limit.
struct ForgeBoundedResponse: Sendable {
    let data: Data
    let http: HTTPURLResponse
    let isTruncated: Bool

    var size: Int? {
        isTruncated ? Self.contentLength(http) : data.count
    }

    static func contentLength(_ http: HTTPURLResponse) -> Int? {
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard encoding == nil || encoding == "identity",
              let value = http.value(forHTTPHeaderField: "Content-Length"),
              let size = Int(value), size >= 0 else { return nil }
        return size
    }
}

extension URLSession {
    /// Retains at most the requested prefix and cancels as soon as it can tell
    /// there is more. A data delegate streams on Linux as well as on Apple platforms.
    func forgeBoundedResponse(for request: URLRequest, limit: Int,
                              redirects: any URLSessionTaskDelegate) async throws -> ForgeBoundedResponse {
        let (stream, continuation) = AsyncThrowingStream<ForgeBoundedResponse, Error>.makeStream()
        let reader = ForgeBoundedReader(limit: limit, redirects: redirects, continuation: continuation)
        let configuration = self.configuration
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: reader, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let task = session.dataTask(with: request)
        continuation.onTermination = { termination in
            if case .cancelled = termination { task.cancel() }
        }
        task.resume()

        var results = stream.makeAsyncIterator()
        if let result = try await results.next() { return result }
        try Task.checkCancellation()
        throw ForgeError.invalidResponse
    }
}

/// URLSession calls this delegate on its serial delegate queue.
private final class ForgeBoundedReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let redirects: any URLSessionTaskDelegate
    private let continuation: AsyncThrowingStream<ForgeBoundedResponse, Error>.Continuation
    private var data = Data()
    private var finished = false

    init(limit: Int, redirects: any URLSessionTaskDelegate,
         continuation: AsyncThrowingStream<ForgeBoundedResponse, Error>.Continuation) {
        self.limit = limit
        self.redirects = redirects
        self.continuation = continuation
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        #if canImport(FoundationNetworking)
        redirects.urlSession(session, task: task, willPerformHTTPRedirection: response,
                             newRequest: request, completionHandler: completionHandler)
        #else
        if redirects.urlSession?(session, task: task, willPerformHTTPRedirection: response,
                                 newRequest: request, completionHandler: completionHandler) == nil {
            completionHandler(nil)
        }
        #endif
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard !finished, let http = dataTask.response as? HTTPURLResponse else { return }
        let bodyLimit = (200..<300).contains(http.statusCode) ? limit : 8 * 1024
        let remaining = bodyLimit - data.count
        data.append(contentsOf: chunk.prefix(remaining))
        if chunk.count > remaining || (data.count == bodyLimit
            && (ForgeBoundedResponse.contentLength(http) ?? 0) > bodyLimit) {
            finish(http, truncated: true)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished else { return }
        if let error {
            continuation.finish(throwing: error)
        } else if let http = task.response as? HTTPURLResponse {
            finish(http, truncated: false)
        } else {
            continuation.finish(throwing: ForgeError.invalidResponse)
        }
    }

    private func finish(_ http: HTTPURLResponse, truncated: Bool) {
        finished = true
        continuation.yield(ForgeBoundedResponse(data: data, http: http, isTruncated: truncated))
        continuation.finish()
    }
}
