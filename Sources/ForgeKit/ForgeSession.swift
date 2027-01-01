import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum ForgeSessionError: Error, Sendable, Equatable, LocalizedError {
    case refreshRefused
    case storage

    public var errorDescription: String? {
        switch self {
        case .refreshRefused: return "The server refused to renew this session. Sign in again."
        case .storage: return "Could not update the saved session. Retry when credential storage is available."
        }
    }
}

/// A warning also fires when the client is idle. A request checks the deadline
/// again on resume in case the system suspended the timer.
final class ForgeExpiryWarning: Sendable {
    private let timer: Task<Void, Never>?
    private let once = Once()

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var sent = false
        func claim() -> Bool {
            lock.withLock {
                guard !sent else { return false }
                sent = true
                return true
            }
        }
    }

    private let notify: @Sendable () -> Void

    init(_ credential: ForgeCredential, handler: (@Sendable (Date) -> Void)?) {
        guard let expiry = credential.expiresAt, let handler else {
            timer = nil
            notify = {}
            return
        }
        let send: @Sendable () -> Void = { [once] in
            if once.claim() { handler(expiry) }
        }
        notify = send
        let delay = expiry.timeIntervalSinceNow - 60
        timer = Task {
            if delay > 0 {
                guard delay < Double(Int64.max) / 1_000_000_000 else { return }
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            if !Task.isCancelled { send() }
        }
    }

    func check(_ credential: ForgeCredential) {
        if credential.expiresSoon() { notify() }
    }

    deinit { timer?.cancel() }
}

/// One instance per signed-in client. The exchange outlives cancellation of
/// any one waiter so a returned single-use grant always reaches storage.
actor GitboySession {
    private let transport: GitboyTransport
    private let store: (any ForgeCredentialStoring)?
    private let onExpiry: (@Sendable (Date) -> Void)?
    private var warning: ForgeExpiryWarning?
    private var current: ForgeCredential
    private var flight: Task<ForgeCredential, Error>?
    private var checked: (time: ContinuousClock.Instant, generation: UInt64)?
    private let owner = UUID()
    private var pendingMarker: ForgeCredential?
    private var retryAfter: Date?
    private var refusedGrants = Set<String>()
    private var signedOut: (any Error)?
    var isSignedOut: Bool { signedOut != nil }

    init(_ credential: ForgeCredential, transport: GitboyTransport, store: (any ForgeCredentialStoring)?,
         onExpiry: (@Sendable (Date) -> Void)?) {
        current = credential
        self.transport = transport
        self.store = store
        self.onExpiry = onExpiry
        warning = ForgeExpiryWarning(credential, handler: onExpiry)
    }

    func credential(rejected: String? = nil, checkStore: Bool = false) async throws -> ForgeCredential {
        try Task.checkCancellation()
        if let signedOut { throw signedOut }
        warning?.check(current)
        if let flight {
            let result = try await wait(for: flight)
            // A 401 can join an ordinary cache check. Share the ensuing forced renewal too.
            guard rejected == result.token, result.refreshToken != nil else { return result }
            if let next = self.flight { return try await wait(for: next) }
            if let signedOut { throw signedOut }
        }
        guard let grant = current.refreshToken else { return current }
        if rejected == nil, !refusedGrants.contains(grant), pendingMarker == nil,
           current.refreshInProgress == nil, !current.expiresSoon() {
            guard store != nil else { return current }
            if !checkStore, let checked, checked.time.duration(to: ContinuousClock().now) < .seconds(3),
               checked.generation == AccountCredentialStore.generation { return current }
        }
        let task = Task { try await renew(rejected: rejected) }
        flight = task
        return try await wait(for: task)
    }

    private func wait(for task: Task<ForgeCredential, Error>) async throws -> ForgeCredential {
        // Cancellation ends just this iterator, leaving the grant and its save in flight.
        let (stream, continuation) = AsyncStream<Result<ForgeCredential, Error>>.makeStream()
        Task {
            continuation.yield(await task.result)
            continuation.finish()
        }
        var iterator = stream.makeAsyncIterator()
        guard let result = await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return try result.get()
    }

    private func read() throws -> ForgeCredential {
        guard let store else { return current }
        let account = ForgeAccountID(current)
        switch store.credential(for: account) {
        case .found(let saved):
            guard ForgeAccountID(saved) == account else { throw ForgeError.notSignedIn }
            return saved
        case .missing: throw ForgeError.notSignedIn
        default: throw ForgeSessionError.storage
        }
    }

    private func adopt(_ next: ForgeCredential) {
        current = next
        pendingMarker = nil
        retryAfter = nil
        warning = ForgeExpiryWarning(next, handler: onExpiry)
    }

    private func replace(_ expected: ForgeCredential, with next: ForgeCredential?) throws {
        do {
            try store?.replace(expected, with: next)
        } catch {
            if let next, try read() == next { return }
            throw ForgeSessionError.storage
        }
    }

    private func renew(rejected: String?) async throws -> ForgeCredential {
        defer { flight = nil }
        do {
            return try await rotate(rejected: rejected)
        } catch ForgeSessionError.refreshRefused {
            throw ForgeSessionError.refreshRefused
        } catch ForgeError.notSignedIn {
            if checked != nil {
                warning = nil
                signedOut = ForgeError.notSignedIn
            }
            throw ForgeError.notSignedIn
        } catch {
            guard rejected != current.token, current.expiresAt != nil, !current.isExpired() else { throw error }
            return current
        }
    }

    private func rotate(rejected: String?) async throws -> ForgeCredential {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(30))
        for attempt in 0...120 {
            let generation = AccountCredentialStore.generation
            let saved = try read()
            checked = (clock.now, generation)
            if let marker = pendingMarker, saved == marker {
                try saveRotation(marker)
                continue
            }
            if pendingMarker != nil || saved.token != current.token || saved.refreshToken != current.refreshToken {
                adopt(saved)
            } else {
                current = saved
            }
            guard let grant = saved.refreshToken else { return saved }
            if refusedGrants.contains(grant) {
                do { try replace(saved, with: nil) }
                catch {
                    if try read().refreshToken != grant { continue }
                }
                warning = nil
                signedOut = ForgeSessionError.refreshRefused
                throw ForgeSessionError.refreshRefused
            }
            if let writer = saved.refreshInProgress, writer != owner {
                if let started = saved.refreshStartedAt, started.timeIntervalSinceNow > -30 {
                    guard attempt < 120, clock.now < deadline else { throw ForgeSessionError.storage }
                    try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(250))))
                    continue
                }
                // The owner may still be trying to save a successful rotation.
                if !saved.isExpired() { return saved }
            }
            if rejected != saved.token && !saved.isExpired() {
                if !saved.expiresSoon() && saved.refreshInProgress == nil { return saved }
                if let end = saved.refreshExpiresAt, saved.serverExpiresAt == end { return saved }
                if let retryAfter, retryAfter > Date() { return saved }
            }
            if let retryAfter {
                try await Task.sleep(for: .seconds(min(3, max(0, retryAfter.timeIntervalSinceNow))))
                self.retryAfter = nil
                continue
            }
            let exchangeDeadline = clock.now.advanced(by: GitboyTransport.exchangeTimeout)
            let marker = saved.checkingOutGrant(owner: owner)
            do {
                try replace(saved, with: marker)
            } catch {
                // A competing writer may have won since the read above.
                let latest = try read()
                guard latest != saved, latest.refreshInProgress != owner else { throw error }
                continue
            }
            if let next = try await exchange(saved, marker: marker, deadline: exchangeDeadline) { return next }
        }
        throw ForgeSessionError.storage
    }

    private func exchange(_ saved: ForgeCredential, marker: ForgeCredential,
                          deadline: ContinuousClock.Instant) async throws -> ForgeCredential? {
        guard let grant = saved.refreshToken, !grant.isEmpty, transport.host.kind == .gitboy else {
            throw ForgeError.invalidResponse
        }
        let next: ForgeCredential
        do {
            next = try await transport.exchange(["grant_type": "refresh_token", "refresh_token": grant],
                                                source: saved.source, deadline: deadline)
            guard next.refreshToken != grant, next.token != saved.token,
                  ForgeAccountID(next) == ForgeAccountID(saved) else { throw ForgeError.invalidResponse }
        } catch GitboyOAuthError.invalidGrant {
            refusedGrants.insert(grant)
            return nil
        } catch {
            if let network = error as? URLError,
               [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                .clientCertificateRequired, .clientCertificateRejected].contains(network.code) {
                do { try replace(marker, with: saved) } catch ForgeSessionError.storage {}
            } else {
                retryAfter = Date().addingTimeInterval(3)
            }
            let latest = try read()
            if latest != marker && latest != saved {
                adopt(latest)
                return nil
            }
            throw error
        }
        adopt(next)
        do { try saveRotation(marker) }
        catch ForgeSessionError.storage { pendingMarker = marker }
        return current == next ? next : nil
    }

    private func saveRotation(_ marker: ForgeCredential) throws {
        do {
            try store?.replace(marker, with: current)
        } catch {
            let latest = try read()
            guard latest != marker else { throw ForgeSessionError.storage }
            // A different sign-in won. Recheck its lifetime in the rotation loop.
            if latest != current { adopt(latest) }
        }
        pendingMarker = nil
    }
}
