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

/// A circular buffer. Only the final read puts the bytes back in order.
struct ForgeLogTail {
    let limit: Int
    private var storage = Data()
    private var start = 0
    private(set) var truncated = false

    init(limit: Int) { self.limit = max(0, limit) }

    var count: Int { storage.count }

    var data: Data {
        guard start > 0 else { return storage }
        return storage[start...] + storage[..<start]
    }

    mutating func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        if chunk.count >= limit {
            truncated = truncated || !storage.isEmpty || chunk.count > limit
            storage = chunk.subdata(in: (chunk.endIndex - limit)..<chunk.endIndex)
            start = 0
            return
        }
        let available = min(limit - count, chunk.count)
        storage.append(contentsOf: chunk.prefix(available))
        let overflow = chunk.dropFirst(available)
        guard !overflow.isEmpty else { return }
        truncated = true
        let first = min(limit - start, overflow.count)
        storage.replaceSubrange(start..<(start + first), with: overflow.prefix(first))
        storage.replaceSubrange(0..<(overflow.count - first), with: overflow.dropFirst(first))
        start = (start + overflow.count) % limit
    }
}

/// The retained portion of a response body.
struct ForgeBoundedResponse: Sendable {
    let data: Data
    let http: HTTPURLResponse
    let isTruncated: Bool

    var logText: String {
        guard isTruncated else { return String(decoding: data, as: UTF8.self) }
        let tail = data.drop { ($0 & 0xC0) == 0x80 }
        return ForgeLogTrim.trimmedPrefix + String(decoding: tail, as: UTF8.self)
    }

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
    /// Prefix reads cancel early. Log reads keep a rolling tail until EOF.
    func forgeBoundedResponse(for request: URLRequest, limit: Int, keepingTail: Bool = false,
                              redirects: any URLSessionTaskDelegate,
                              deadline: ContinuousClock.Instant? = nil) async throws -> ForgeBoundedResponse {
        let (stream, continuation) = AsyncThrowingStream<ForgeBoundedResponse, Error>.makeStream()
        let reader = ForgeBoundedReader(limit: limit, keepingTail: keepingTail, redirects: redirects,
                                        continuation: continuation)
        let configuration = self.configuration
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: reader, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let task = session.dataTask(with: request)
        continuation.onTermination = { termination in
            if case .cancelled = termination { task.cancel() }
        }
        let timeout = deadline.map { end in
            Task {
                do { try await ContinuousClock().sleep(until: end) } catch { return }
                continuation.finish(throwing: URLError(.timedOut))
                task.cancel()
            }
        }
        defer { timeout?.cancel() }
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
    private var tail: ForgeLogTail?
    private var finished = false

    init(limit: Int, keepingTail: Bool, redirects: any URLSessionTaskDelegate,
         continuation: AsyncThrowingStream<ForgeBoundedResponse, Error>.Continuation) {
        self.limit = limit
        if keepingTail { tail = ForgeLogTail(limit: limit) }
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
        if tail != nil, (200..<300).contains(http.statusCode) {
            tail?.append(chunk)
            return
        }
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
        if let tail, (200..<300).contains(http.statusCode) {
            continuation.yield(ForgeBoundedResponse(data: tail.data, http: http, isTruncated: tail.truncated))
        } else {
            continuation.yield(ForgeBoundedResponse(data: data, http: http, isTruncated: truncated))
        }
        continuation.finish()
    }
}
