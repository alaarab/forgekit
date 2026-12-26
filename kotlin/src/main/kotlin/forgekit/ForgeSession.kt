package forgekit

import java.io.IOException
import java.time.Duration
import java.time.Instant
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch

sealed class ForgeSessionError(message: String) : IOException(message) {
    class RefreshRefused : ForgeSessionError("The server refused to renew this session. Sign in again.")
    class Storage : ForgeSessionError("Could not update the saved session. Retry when credential storage is available.")
}

internal class ForgeSession(
    credential: ForgeCredential,
    private val http: ForgeHttp,
    private val store: ForgeCredentialStore?,
    private val onExpiry: ((Instant) -> Unit)?,
) {
    private var current = credential
    private var flight: Deferred<ForgeCredential>? = null
    private val owner = UUID.randomUUID().toString()
    private var pendingMarker: ForgeCredential? = null
    private var retryAfter: Instant? = null
    private var signedOut: ForgeSessionError? = null
    private var closed = false
    private var timer: Job? = null
    private var warned = AtomicBoolean()

    init { schedule(credential) }

    @Synchronized
    private fun schedule(credential: ForgeCredential) {
        timer?.cancel()
        val handler = onExpiry ?: return
        val expiry = credential.expiresAt.instant() ?: return
        if (closed) return
        val once = AtomicBoolean()
        warned = once
        timer = CoroutineScope(Dispatchers.Default).launch {
            val remaining = Duration.between(Instant.now(), expiry).minusSeconds(60)
            delay(remaining.coerceIn(Duration.ZERO, Duration.ofMillis(Long.MAX_VALUE)).toMillis())
            if (once.compareAndSet(false, true)) handler(expiry)
        }
    }

    @Synchronized
    fun close() {
        closed = true
        timer?.cancel()
    }

    suspend fun credential(rejected: String? = null): ForgeCredential {
        currentCoroutineContext().ensureActive()
        val shared = synchronized(this) {
            check(!closed) { "This forge client is closed." }
            flight?.takeUnless { it.isCompleted } ?: run {
                signedOut?.let { throw it }
                if (rejected != null && (current.token != rejected || current.refreshToken == null)) return current
                if (rejected == null && pendingMarker == null && current.refreshInProgress == null &&
                    !current.expiresSoon()) return current
                // No individual caller owns a rotation. Finish storing the result even
                // when the screen that initiated it is dismissed.
                val task = CoroutineScope(Dispatchers.IO).async { renewIfNeeded(rejected != null) }
                flight = task
                task.invokeOnCompletion { synchronized(this) { if (flight === task) flight = null } }
                task
            }
        }
        val result = shared.await()
        synchronized(this) { check(!closed) { "This forge client is closed." } }
        return result
    }

    private suspend fun replace(expected: ForgeCredential, next: ForgeCredential?) {
        val storage = store ?: return
        try {
            storage.replace(expected, next)
        } catch (_: Exception) {
            if (next != null && runCatching { storage.read(expected.account()) }.getOrNull() == next) return
            throw ForgeSessionError.Storage()
        }
    }

    private suspend fun read(): ForgeCredential? {
        val storage = store ?: return current
        val account = current.account()
        val saved = try { storage.read(account) } catch (_: Exception) { throw ForgeSessionError.Storage() }
        if (saved != null && saved.account() != account) throw ForgeError.Validation("The saved account changed.")
        return saved
    }

    private fun adopt(next: ForgeCredential) {
        current = next
        pendingMarker = null
        retryAfter = null
        schedule(next)
    }

    private suspend fun renewIfNeeded(forced: Boolean): ForgeCredential {
        if (current.expiresSoon() && warned.compareAndSet(false, true)) {
            current.expiresAt.instant()?.let { onExpiry?.invoke(it) }
        }
        if (http.host.kind != ForgeKind.gitboy || current.refreshToken == null) return current
        try {
            pendingMarker?.let { marker ->
                val saved = read()
                if (saved != null && saved.token != marker.token) adopt(saved)
                else {
                    replace(marker, current)
                    pendingMarker = null
                }
            }
            if (!forced && !current.isExpired()) {
                if (!current.expiresSoon() && current.refreshInProgress == null) return current
                if (current.refreshExpiresAt != null && current.serverExpiresAt == current.refreshExpiresAt) return current
                if (retryAfter?.isAfter(Instant.now()) == true) return current
            }
            retryAfter?.let {
                delay(Duration.between(Instant.now(), it).toMillis().coerceIn(0, 3000))
                retryAfter = null
            }
            return rotate()
        } catch (failure: IOException) {
            if (forced || failure is ForgeSessionError.RefreshRefused || failure is ForgeError.Validation ||
                current.expiresAt.instant() == null || current.isExpired()) throw failure
            return current
        }
    }

    private suspend fun rotate(): ForgeCredential {
        val started = System.nanoTime()
        for (attempt in 0..120) {
            val saved = read() ?: throw ForgeSessionError.Storage()
            if (saved.token != current.token || saved.refreshToken != current.refreshToken) {
                adopt(saved)
                return saved
            }
            if (saved.refreshInProgress != null && saved.refreshInProgress != owner &&
                saved.refreshStartedAt.instant()?.isAfter(Instant.now().minusSeconds(30)) == true &&
                attempt < 120 && System.nanoTime() - started < 30_000_000_000L) {
                delay(250)
                continue
            }
            val marker = saved.copy(refreshInProgress = owner, refreshStartedAt = Instant.now().toString())
            try {
                replace(saved, marker)
            } catch (failure: ForgeSessionError.Storage) {
                val latest = read() ?: throw failure
                if (latest == saved || latest.refreshInProgress == owner) throw failure
                continue
            }
            return exchange(saved, marker)
        }
        throw ForgeSessionError.Storage()
    }

    private suspend fun exchange(saved: ForgeCredential, marker: ForgeCredential): ForgeCredential {
        val grant = saved.refreshToken ?: throw ForgeError.InvalidResponse()
        val next = try {
            http.exchange(mapOf("grant_type" to "refresh_token", "refresh_token" to grant), saved.source)
        } catch (_: GitboyOAuthError.InvalidGrant) {
            val latest = read()
            if (latest != null && (latest.token != saved.token || latest.refreshToken != grant)) {
                adopt(latest)
                return latest
            }
            try { replace(marker, null) } catch (_: ForgeSessionError.Storage) {
                val replacement = read()
                if (replacement != null && replacement.token != saved.token) {
                    adopt(replacement)
                    return replacement
                }
            }
            timer?.cancel()
            val failure = ForgeSessionError.RefreshRefused()
            signedOut = failure
            throw failure
        } catch (failure: IOException) {
            if (failure is GrantNotSent) {
                try { replace(marker, saved) } catch (_: ForgeSessionError.Storage) {}
            } else {
                retryAfter = Instant.now().plusSeconds(3)
            }
            throw failure
        }
        if (next.refreshToken == grant || next.token == saved.token || next.account() != saved.account()) {
            throw ForgeError.InvalidResponse()
        }
        adopt(next)
        try { replace(marker, next) } catch (_: ForgeSessionError.Storage) { pendingMarker = marker }
        return next
    }
}
