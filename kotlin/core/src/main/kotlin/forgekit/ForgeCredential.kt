package forgekit

import java.io.IOException
import java.time.Duration
import java.time.Instant
import kotlinx.serialization.Serializable

/** Shared between ForgeKit's own parts. It can change in any version. */
@RequiresOptIn
@Retention(AnnotationRetention.BINARY)
annotation class ForgeKitInternal

@Serializable
data class ForgeCredential(
    val host: ForgeHost,
    val token: String,
    val user: ForgeUser? = null,
    val scopes: List<String> = emptyList(),
    val expiresAt: String? = null,
    val source: Source = Source.personalToken,
    val refreshToken: String? = null,
    val refreshExpiresAt: String? = null,
    val refreshInProgress: String? = null,
    val refreshStartedAt: String? = null,
    val serverExpiresAt: String? = null,
) {
    @Serializable
    enum class Source { personalToken, deviceFlow }

    fun isExpired(at: Instant = Instant.now()): Boolean = expiresAt.instant()?.let { it <= at } ?: false

    fun expiresSoon(withinSeconds: Long = 60, at: Instant = Instant.now()): Boolean =
        expiresAt.instant()?.let { Duration.between(at, it) <= Duration.ofSeconds(withinSeconds.coerceAtLeast(0)) } ?: false

    init {
        require(token.isNotBlank() && token.none { it.isWhitespace() || it.isISOControl() }) { "Invalid forge token." }
    }

    override fun toString(): String = "ForgeCredential(host=${host.id}, source=$source)"
}

@Serializable
data class ForgeAccountID(val host: ForgeHost, val login: String)

@ForgeKitInternal
fun ForgeCredential.account() = ForgeAccountID(host, user?.login?.lowercase()?.ifBlank { "" } ?: "")

@ForgeKitInternal
fun List<ForgeCredential>.saving(credential: ForgeCredential): List<ForgeCredential> {
    val account = credential.account()
    return filterNot {
        val stored = it.account()
        stored == account || (stored.host == account.host && stored.login.isEmpty())
    } + credential
}

interface ForgeCredentialStore {
    /** Grows with every change this process makes to the store, so a client looks again at once. */
    val generation: Long get() = 0L

    /** Override for atomic comparison when multiple clients share a store. */
    suspend fun replace(expected: ForgeCredential, replacement: ForgeCredential?) {
        if (read(expected.account()) != expected) throw ForgeSessionError.Storage()
        if (replacement == null) remove(expected.account()) else save(replacement)
    }

    suspend fun save(credential: ForgeCredential)
    suspend fun read(host: ForgeHost): ForgeCredential?
    suspend fun read(account: ForgeAccountID): ForgeCredential?
    suspend fun accounts(host: ForgeHost? = null): List<ForgeAccountID>
    suspend fun setDefault(account: ForgeAccountID)
    suspend fun remove(account: ForgeAccountID)
    suspend fun delete(host: ForgeHost)
}

/** This namespace cannot be read with the stored data and key. Never reset automatically. */
class CredentialStoreCorrupt : IOException("The saved forge credentials cannot be recovered.")

/** Access failed. Keep the file and retry when storage and the Keystore are available. */
class CredentialStoreUnavailable(cause: Throwable) : IOException("The forge credential store is unavailable.", cause)
