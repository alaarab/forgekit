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
    class SignedOut : ForgeSessionError("This account was signed out. Sign in again.")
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
    private var checkedAt: Long? = null
    private var checkedGeneration = 0L
    private val generation get() = (store as? AndroidKeystoreCredentialStore)?.generation ?: 0L
    private val owner = UUID.randomUUID().toString()
    private var pendingMarker: ForgeCredential? = null
    private var retryAfter: Instant? = null
    private val refusedGrants = mutableSetOf<String>()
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

    private fun cacheIsFresh(): Boolean {
        if (pendingMarker != null || current.refreshInProgress != null || current.expiresSoon()) return false
        val grant = current.refreshToken ?: return true
        if (grant in refusedGrants) return false
        if (store == null) return true
        val checked = checkedAt ?: return false
        return checkedGeneration == generation && System.nanoTime() - checked < 3_000_000_000L
    }

    suspend fun credential(rejected: String? = null): ForgeCredential {
        currentCoroutineContext().ensureActive()
        val result = sharedCredential(rejected)
        // A 401 can join an ordinary cache check. Share the ensuing forced renewal too.
        return if (rejected == result.token && result.refreshToken != null) sharedCredential(rejected) else result
    }

    private suspend fun sharedCredential(rejected: String?): ForgeCredential {
        val shared = synchronized(this) {
            check(!closed) { "This forge client is closed." }
            flight?.takeUnless { it.isCompleted } ?: run {
                signedOut?.let { throw it }
                if (rejected == null && cacheIsFresh()) return current
                // A cancelled waiter must not cancel the exchange or its save.
                val task = CoroutineScope(Dispatchers.IO).async { renewIfNeeded(rejected) }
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
            if (next != null && read() == next) return
            throw ForgeSessionError.Storage()
        }
    }

    private suspend fun read(): ForgeCredential {
        val storage = store ?: return current
        val account = current.account()
        val saved = try { storage.read(account) } catch (_: Exception) { throw ForgeSessionError.Storage() }
        if (saved == null) {
            val failure = ForgeSessionError.SignedOut()
            if (checkedAt != null) {
                timer?.cancel()
                signedOut = failure
            }
            throw failure
        }
        if (saved.account() != account) throw ForgeError.Validation("The saved account changed.")
        return saved
    }

    private fun adopt(next: ForgeCredential) {
        current = next
        pendingMarker = null
        retryAfter = null
        schedule(next)
    }

    private suspend fun renewIfNeeded(rejected: String?): ForgeCredential {
        if (current.expiresSoon() && warned.compareAndSet(false, true)) {
            current.expiresAt.instant()?.let { onExpiry?.invoke(it) }
        }
        if (http.host.kind != ForgeKind.gitboy || current.refreshToken == null) return current
        try {
            return rotate(rejected)
        } catch (failure: IOException) {
            if (rejected == current.token || failure is ForgeSessionError.RefreshRefused ||
                failure is ForgeSessionError.SignedOut || failure is ForgeError.Validation ||
                current.expiresAt.instant() == null || current.isExpired()) throw failure
            return current
        }
    }

    private suspend fun rotate(rejected: String?): ForgeCredential {
        val started = System.nanoTime()
        for (attempt in 0..120) {
            val revision = generation
            val saved = read()
            checkedGeneration = revision
            checkedAt = System.nanoTime()
            val pending = pendingMarker
            if (saved == pending) {
                saveRotation(saved)
                continue
            }
            if (pending != null || saved.token != current.token || saved.refreshToken != current.refreshToken) adopt(saved)
            else current = saved
            val grant = saved.refreshToken ?: return saved
            if (grant in refusedGrants) {
                try { replace(saved, null) } catch (_: ForgeSessionError.Storage) {
                    if (read().refreshToken != grant) continue
                }
                timer?.cancel()
                val failure = ForgeSessionError.RefreshRefused()
                signedOut = failure
                throw failure
            }
            if (saved.refreshInProgress != null && saved.refreshInProgress != owner) {
                if (saved.refreshStartedAt.instant()?.isAfter(Instant.now().minusSeconds(30)) == true) {
                    val remaining = 30_000 - (System.nanoTime() - started) / 1_000_000
                    if (attempt == 120 || remaining <= 0) throw ForgeSessionError.Storage()
                    delay(minOf(250L, remaining))
                    continue
                }
                // The owner may still be trying to save a successful rotation.
                if (!saved.isExpired()) return saved
            }
            if (rejected != saved.token && !saved.isExpired()) {
                if (!saved.expiresSoon() && saved.refreshInProgress == null) return saved
                if (saved.refreshExpiresAt != null && saved.serverExpiresAt == saved.refreshExpiresAt) return saved
                if (retryAfter?.isAfter(Instant.now()) == true) return saved
            }
            val retry = retryAfter
            if (retry != null) {
                delay(Duration.between(Instant.now(), retry).toMillis().coerceIn(0, 3000))
                retryAfter = null
                continue
            }
            val checkout = System.nanoTime()
            val marker = saved.copy(refreshInProgress = owner, refreshStartedAt = Instant.now().toString())
            try {
                replace(saved, marker)
            } catch (failure: ForgeSessionError.Storage) {
                val latest = read()
                if (latest == saved || latest.refreshInProgress == owner) throw failure
                continue
            }
            exchange(saved, marker, checkout)?.let { return it }
        }
        throw ForgeSessionError.Storage()
    }

    private suspend fun exchange(saved: ForgeCredential, marker: ForgeCredential, checkout: Long): ForgeCredential? {
        val grant = saved.refreshToken ?: throw ForgeError.InvalidResponse()
        val next: ForgeCredential
        try {
            next = http.exchange(mapOf("grant_type" to "refresh_token", "refresh_token" to grant), saved.source, checkout)
            if (next.refreshToken == grant || next.token == saved.token || next.account() != saved.account()) {
                throw ForgeError.InvalidResponse()
            }
        } catch (_: GitboyOAuthError.InvalidGrant) {
            refusedGrants.add(grant)
            return null
        } catch (failure: IOException) {
            if (failure is GrantNotSent) {
                try { replace(marker, saved) } catch (_: ForgeSessionError.Storage) {}
            } else {
                retryAfter = Instant.now().plusSeconds(3)
            }
            val latest = read()
            if (latest != marker && latest != saved) {
                adopt(latest)
                return null
            }
            throw failure
        }
        adopt(next)
        try { saveRotation(marker) } catch (_: ForgeSessionError.Storage) { pendingMarker = marker }
        return next.takeIf { current == next }
    }

    private suspend fun saveRotation(marker: ForgeCredential) {
        try {
            store?.replace(marker, current)
        } catch (_: Exception) {
            val latest = read()
            if (latest == marker) throw ForgeSessionError.Storage()
            // A different sign-in won. Recheck its lifetime in the rotation loop.
            if (latest != current) adopt(latest)
        }
        pendingMarker = null
    }
}
