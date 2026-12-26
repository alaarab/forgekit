package forgekit

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.io.RandomAccessFile
import java.security.GeneralSecurityException
import java.security.KeyStore
import java.security.ProviderException
import java.time.Duration
import java.time.Instant
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable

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
    enum class Source { personalToken, deviceFlow, authorizationCode }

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

internal fun ForgeCredential.account() = ForgeAccountID(host, user?.login?.lowercase()?.ifBlank { "" } ?: "")

internal fun List<ForgeCredential>.saving(credential: ForgeCredential): List<ForgeCredential> {
    val account = credential.account()
    return filterNot {
        val stored = it.account()
        stored == account || (stored.host == account.host && stored.login.isEmpty())
    } + credential
}

interface ForgeCredentialStore {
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

internal interface CredentialFile {
    fun <T> access(action: () -> T): T = action()
    fun read(): ByteArray?
    fun write(bytes: ByteArray)
    fun delete()
}

internal interface CredentialKeys {
    fun key(alias: String, create: Boolean): SecretKey?
    fun delete(alias: String)
}

/** App-private, atomic storage encrypted with a non-exportable Android Keystore key. */
class AndroidKeystoreCredentialStore internal constructor(
    private val alias: String,
    private val file: CredentialFile,
    private val keys: CredentialKeys,
) : ForgeCredentialStore {
    constructor(context: Context, namespace: String = "default") : this(
        credentialAlias(namespace),
        AndroidCredentialFile(File(context.noBackupFilesDir, credentialAlias(namespace))),
        AndroidCredentialKeys,
    )

    internal val generation: Long get() = changes.get()

    /** Permanently discard every account in this namespace, even when it cannot be decrypted. */
    suspend fun reset() = storage {
        file.delete()
        changes.incrementAndGet()
        keys.delete(alias)
    }

    override suspend fun replace(expected: ForgeCredential, replacement: ForgeCredential?) = update { entries ->
        val index = entries.indexOf(expected)
        if (index < 0 || (replacement != null && replacement.account() != expected.account())) {
            throw ForgeSessionError.Storage()
        }
        entries.toMutableList().apply {
            if (replacement == null) removeAt(index) else set(index, replacement)
        }
    }

    override suspend fun save(credential: ForgeCredential) = update { entries ->
        entries.saving(credential)
    }

    override suspend fun read(host: ForgeHost): ForgeCredential? = access { entries ->
        entries.lastOrNull { it.host == host }
    }

    override suspend fun read(account: ForgeAccountID): ForgeCredential? = access { entries ->
        entries.lastOrNull { it.account() == account.normalized() }
    }

    override suspend fun accounts(host: ForgeHost?): List<ForgeAccountID> = access { entries ->
        entries.asReversed().filter { host == null || it.host == host }.map { it.account() }
    }

    override suspend fun setDefault(account: ForgeAccountID) = update { entries ->
        val credential = entries.firstOrNull { it.account() == account.normalized() }
            ?: throw ForgeError.Validation("The forge account is not stored.")
        entries.filterNot { it.account() == account.normalized() } + credential
    }

    override suspend fun remove(account: ForgeAccountID) = update { entries ->
        entries.filterNot { it.account() == account.normalized() }
    }

    override suspend fun delete(host: ForgeHost) = update { entries ->
        val current = entries.lastOrNull { it.host == host }
        entries.filterNot { it === current }
    }

    private fun ForgeAccountID.normalized() = copy(login = login.lowercase())

    private suspend fun update(transform: (List<ForgeCredential>) -> List<ForgeCredential>) = access { entries ->
        val updated = transform(entries)
        if (updated != entries) write(updated)
    }

    private suspend fun <T> access(action: (List<ForgeCredential>) -> T): T = storage { action(load()) }

    private suspend fun <T> storage(action: () -> T): T = withContext(Dispatchers.IO) {
        try {
            synchronized(lock) { file.access(action) }
        } catch (failure: ForgeError) {
            throw failure
        } catch (failure: CredentialStoreCorrupt) {
            throw failure
        } catch (_: AEADBadTagException) {
            throw CredentialStoreCorrupt()
        } catch (_: KeyPermanentlyInvalidatedException) {
            throw CredentialStoreCorrupt()
        } catch (failure: GeneralSecurityException) {
            throw CredentialStoreUnavailable(failure)
        } catch (failure: ProviderException) {
            throw CredentialStoreUnavailable(failure)
        } catch (failure: SecurityException) {
            throw CredentialStoreUnavailable(failure)
        } catch (failure: IOException) {
            throw CredentialStoreUnavailable(failure)
        }
    }

    private fun load(): List<ForgeCredential> {
        val bytes = file.read() ?: return emptyList()
        if (bytes.size < 29 || bytes[0] != formatVersion) throw CredentialStoreCorrupt()
        val cipher = Cipher.getInstance(transformation)
        val key = keys.key(alias, create = false) ?: throw CredentialStoreCorrupt()
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 1, 12))
        cipher.updateAAD(alias.toByteArray())
        val plaintext = cipher.doFinal(bytes, 13, bytes.size - 13)
        return try {
            forgeJson.decodeFromString<List<ForgeCredential>>(plaintext.decodeToString())
        } catch (_: IllegalArgumentException) {
            throw CredentialStoreCorrupt()
        } finally {
            plaintext.fill(0)
        }
    }

    private fun write(credentials: List<ForgeCredential>) {
        val cipher = Cipher.getInstance(transformation)
        cipher.init(Cipher.ENCRYPT_MODE, keys.key(alias, create = true) ?: throw IOException("Missing credential key."))
        cipher.updateAAD(alias.toByteArray())
        val plaintext = forgeJson.encodeToString(credentials).toByteArray()
        val encrypted = try { cipher.doFinal(plaintext) } finally { plaintext.fill(0) }
        check(cipher.iv.size == 12)
        val record = byteArrayOf(formatVersion) + cipher.iv + encrypted
        file.write(record)
        changes.incrementAndGet()
        // AtomicFile can report a failed rename only through a subsequent read.
        if (!record.contentEquals(file.read())) throw IOException("Credential update was not saved.")
    }

    private companion object {
        val lock = Any()
        val changes = java.util.concurrent.atomic.AtomicLong()
        const val transformation = "AES/GCM/NoPadding"
        const val formatVersion: Byte = 1

        fun credentialAlias(namespace: String): String {
            require(namespace.matches(Regex("[A-Za-z0-9_-]{1,64}"))) { "Invalid credential store namespace." }
            return "forgekit.credentials.$namespace"
        }
    }
}

internal fun <T : Any> acquireCredentialLock(timeoutMillis: Long = 2_000, attempt: () -> T?): T {
    val deadline = System.nanoTime() + timeoutMillis * 1_000_000
    for (retry in 0..27) {
        val remaining = (deadline - System.nanoTime()) / 1_000_000
        if (remaining <= 0) break
        attempt()?.let { return it }
        Thread.sleep(minOf(remaining, 10L shl retry.coerceAtMost(3)))
    }
    throw IOException("Timed out waiting for credential storage.")
}

private class AndroidCredentialFile(path: File) : CredentialFile {
    private val file = AtomicFile(path)
    private val lockFile = File(path.parentFile, path.name + ".lock")

    // AtomicFile requires readers and writers to serialize across processes.
    override fun <T> access(action: () -> T): T = RandomAccessFile(lockFile, "rw").use { handle ->
        val lock = acquireCredentialLock { handle.channel.tryLock() }
        try { action() } finally { lock.release() }
    }

    override fun read(): ByteArray? = try {
        file.openRead().use { it.readBytes() }
    } catch (failure: FileNotFoundException) {
        if (file.baseFile.exists()) throw failure
        null
    }

    override fun write(bytes: ByteArray) {
        val stream = file.startWrite()
        try {
            stream.write(bytes)
            file.finishWrite(stream)
        } catch (failure: Throwable) {
            file.failWrite(stream)
            throw failure
        }
    }

    override fun delete() {
        file.delete()
        if (file.baseFile.exists()) throw IOException("Could not reset the forge credential file.")
    }
}

private object AndroidCredentialKeys : CredentialKeys {
    override fun delete(alias: String) {
        KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(alias)
    }

    override fun key(alias: String, create: Boolean): SecretKey? {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        if (!create) return null
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build())
            generateKey()
        }
    }
}
