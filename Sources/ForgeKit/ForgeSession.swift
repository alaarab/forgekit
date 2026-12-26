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
    private let owner = UUID()
    private var pendingMarker: ForgeCredential?
    private var retryAfter: Date?
    private var signedOut: ForgeSessionError?

    init(_ credential: ForgeCredential, transport: GitboyTransport, store: (any ForgeCredentialStoring)?,
         onExpiry: (@Sendable (Date) -> Void)?) {
        current = credential
        self.transport = transport
        self.store = store
        self.onExpiry = onExpiry
        warning = ForgeExpiryWarning(credential, handler: onExpiry)
    }

    func credential(rejected: String? = nil) async throws -> ForgeCredential {
        if let signedOut { throw signedOut }
        warning?.check(current)
        if let flight { return try await flight.value }
        if let rejected, rejected != current.token { return current }
        guard current.refreshToken != nil else { return current }
        let forced = rejected != nil
        guard forced || pendingMarker != nil || current.expiresSoon() || current.refreshInProgress != nil else {
            return current
        }
        let task = Task { try await renew(forced: forced) }
        flight = task
        return try await task.value
    }

    /// A stream can lose its original bearer when another request or process rotates it.
    func rotated(since token: String) async throws -> Bool {
        if let flight { return try await flight.value.token != token }
        if token != current.token { return true }
        guard current.refreshToken != nil, let saved = try read(), saved.token != token else { return false }
        adopt(saved)
        return true
    }

    private func read() throws -> ForgeCredential? {
        guard let store else { return current }
        let account = ForgeAccountID(current)
        switch store.credential(for: account) {
        case .found(let saved):
            guard ForgeAccountID(saved) == account else { throw ForgeError.notSignedIn }
            return saved
        case .missing: return nil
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

    private func renew(forced: Bool) async throws -> ForgeCredential {
        defer { flight = nil }
        do {
            if let marker = pendingMarker {
                if let saved = try read(), saved.token != marker.token {
                    adopt(saved)
                } else {
                    try replace(marker, with: current)
                    pendingMarker = nil
                }
            }
            if !forced && !current.isExpired() {
                if !current.expiresSoon() && current.refreshInProgress == nil { return current }
                if let end = current.refreshExpiresAt, current.serverExpiresAt == end { return current }
                if let retryAfter, retryAfter > Date() { return current }
            }
            if let retryAfter {
                try await Task.sleep(for: .seconds(min(3, max(0, retryAfter.timeIntervalSinceNow))))
                self.retryAfter = nil
            }
            return try await rotate()
        } catch ForgeSessionError.refreshRefused {
            throw ForgeSessionError.refreshRefused
        } catch ForgeError.notSignedIn {
            throw ForgeError.notSignedIn
        } catch {
            guard !forced, current.expiresAt != nil, !current.isExpired() else { throw error }
            return current
        }
    }

    private func rotate() async throws -> ForgeCredential {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(30))
        for attempt in 0...120 {
            guard let saved = try read() else { throw ForgeSessionError.storage }
            if saved.token != current.token || saved.refreshToken != current.refreshToken {
                adopt(saved)
                return saved
            }
            if let writer = saved.refreshInProgress, writer != owner, let started = saved.refreshStartedAt,
               started.timeIntervalSinceNow > -30, attempt < 120, clock.now < deadline {
                try await Task.sleep(for: .milliseconds(250))
                continue
            }
            let marker = saved.checkingOutGrant(owner: owner)
            do {
                try replace(saved, with: marker)
            } catch {
                // A competing writer may have won since the read above.
                guard let latest = try read(), latest != saved, latest.refreshInProgress != owner else { throw error }
                continue
            }
            return try await exchange(saved, marker: marker)
        }
        throw ForgeSessionError.storage
    }

    private func exchange(_ saved: ForgeCredential, marker: ForgeCredential) async throws -> ForgeCredential {
        guard let grant = saved.refreshToken, !grant.isEmpty, transport.host.kind == .gitboy else {
            throw ForgeError.invalidResponse
        }
        let next: ForgeCredential
        do {
            next = try await transport.exchange(["grant_type": "refresh_token", "refresh_token": grant],
                                                source: saved.source)
        } catch GitboyOAuthError.invalidGrant {
            if let latest = try read(), latest.token != saved.token || latest.refreshToken != grant {
                adopt(latest)
                return latest
            }
            do { try replace(marker, with: nil) }
            catch {
                if let latest = try read(), latest.token != saved.token {
                    adopt(latest)
                    return latest
                }
            }
            warning = nil
            signedOut = .refreshRefused
            throw ForgeSessionError.refreshRefused
        } catch {
            if let network = error as? URLError,
               [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                .clientCertificateRequired, .clientCertificateRejected].contains(network.code) {
                try? replace(marker, with: saved)
            } else {
                retryAfter = Date().addingTimeInterval(3)
            }
            throw error
        }
        guard next.refreshToken != grant, next.token != saved.token,
              ForgeAccountID(next) == ForgeAccountID(saved) else { throw ForgeError.invalidResponse }
        adopt(next)
        do { try replace(marker, with: next) }
        catch { pendingMarker = marker }
        return next
    }
}
