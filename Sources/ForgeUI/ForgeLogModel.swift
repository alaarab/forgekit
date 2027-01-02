#if canImport(Combine)
import Combine
import ForgeKit

/// A job log as it arrives. The parsed document is a reference the reader looks into;
/// the counters publish each change, so a chunk never copies the whole log.
@MainActor
public final class ForgeLogModel: ObservableObject {
    public let document: ForgeLogDocument
    @Published public private(set) var revision = 0
    @Published public private(set) var lineCount = 0
    @Published public private(set) var errorCount = 0
    /// True once the host has said that nothing more will follow.
    @Published public private(set) var finished = false
    @Published public var error: String?

    public init(lineLimit: Int = 50_000, byteLimit: Int = 2 * 1024 * 1024) {
        document = ForgeLogDocument(lineLimit: lineLimit, byteLimit: byteLimit)
    }

    public convenience init(text: String) {
        self.init()
        append(text)
        finish()
    }

    public func append(_ text: String) {
        guard !text.isEmpty else { return }
        document.append(text)
        sync()
    }

    public func finish() {
        document.finish()
        finished = true
        sync()
    }

    public func reset() {
        document.reset()
        finished = false
        error = nil
        sync()
    }

    /// Reads a stream from its start until it ends, fails or the task is cancelled.
    public func collect(_ events: AsyncThrowingStream<ForgeLogEvent, Error>) async {
        reset()
        do {
            for try await event in events {
                try Task.checkCancellation()
                switch event {
                case .text(let chunk): append(chunk)
                case .finished:
                    finish()
                    return
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            // The previous account's output must not stay on screen.
            if error as? ForgeError == .notSignedIn { reset() }
            self.error = error.localizedDescription
        }
    }

    private func sync() {
        revision = document.revision
        lineCount = document.lineCount
        errorCount = document.errorCount
    }
}
#endif
