#if canImport(SwiftUI)
import ForgeKit
import SwiftUI

/// A finished job's log in a `ForgeLogReader`.
public struct ForgeLogView: View {
    private let text: String

    public init(text: String) {
        self.text = text
    }

    public var body: some View {
        FinishedLog(text: text).id(text)
    }
}

private struct FinishedLog: View {
    @StateObject private var log: ForgeLogModel

    init(text: String) {
        _log = StateObject(wrappedValue: ForgeLogModel(text: text))
    }

    var body: some View {
        ForgeLogReader(model: log, name: "log", isLive: false) {} menu: {}
    }
}

/// A job log that collects its stream while the view is visible, in a `ForgeLogReader`.
public struct ForgeLiveLogView: View {
    private let source: ForgeLogSource?
    private let maxBytes: Int
    private let events: @Sendable () -> AsyncThrowingStream<ForgeLogEvent, Error>

    public init(forge: any Forge, job: ForgeJob) {
        self.init(forge: forge, job: job, maxBytes: ForgeLogTrim.defaultLimit)
    }

    public init(forge: any Forge, job: ForgeJob, maxBytes: Int) {
        self.maxBytes = maxBytes
        source = ForgeLogSource(forge: forge, job: job)
        events = { forge.liveLog(of: job) }
    }

    /// Opens a fresh stream each time the view starts collecting events.
    public init(events: @escaping @Sendable () -> AsyncThrowingStream<ForgeLogEvent, Error>) {
        self.init(maxBytes: ForgeLogTrim.defaultLimit, events: events)
    }

    public init(maxBytes: Int, events: @escaping @Sendable () -> AsyncThrowingStream<ForgeLogEvent, Error>) {
        self.maxBytes = maxBytes
        source = nil
        self.events = events
    }

    public var body: some View {
        LiveLogCollection(events: events, maxBytes: maxBytes)
            .id(maxBytes)
            .id(source)
    }
}

private struct LiveLogCollection: View {
    let events: @Sendable () -> AsyncThrowingStream<ForgeLogEvent, Error>
    @StateObject private var log: ForgeLogModel

    init(events: @escaping @Sendable () -> AsyncThrowingStream<ForgeLogEvent, Error>, maxBytes: Int) {
        self.events = events
        _log = StateObject(wrappedValue: ForgeLogModel(byteLimit: maxBytes))
    }

    var body: some View {
        ForgeLogReader(model: log, name: "log", isLive: !log.finished && log.error == nil) {
            if let error = log.error {
                Text(verbatim: error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
        } menu: {}
        .task { await log.collect(events()) }
    }
}
#endif
