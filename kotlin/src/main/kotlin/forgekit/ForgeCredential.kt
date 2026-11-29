package forgekit

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.security.KeyStore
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
) {
    @Serializable
    enum class Source { personalToken, deviceFlow }

    init {
        require(token.isNotBlank() && token.none { it.isWhitespace() || it.isISOControl() }) { "Invalid forge token." }
    }

    override fun toString(): String = "ForgeCredential(host=${host.id}, source=$source)"
}

@Serializable
data class ForgeAccountID(val host: ForgeHost, val login: String)

interface ForgeCredentialStore {
    suspend fun save(credential: ForgeCredential)
    suspend fun read(host: ForgeHost): ForgeCredential?
    suspend fun read(account: ForgeAccountID): ForgeCredential?
    suspend fun accounts(host: ForgeHost? = null): List<ForgeAccountID>
    suspend fun setDefault(account: ForgeAccountID)
    suspend fun remove(account: ForgeAccountID)
    suspend fun delete(host: ForgeHost)
}

/** App-private, atomic storage encrypted with a non-exportable Android Keystore key. */
class AndroidKeystoreCredentialStore(context: Context, namespace: String = "default") : ForgeCredentialStore {
    init {
        require(namespace.matches(Regex("[A-Za-z0-9_-]{1,64}"))) { "Invalid credential store namespace." }
    }

    private val alias = "forgekit.credentials.$namespace"
    private val file = AtomicFile(File(context.noBackupFilesDir, alias))

    override suspend fun save(credential: ForgeCredential) = update { entries ->
        val account = credential.account()
        entries.filterNot { it.host == credential.host && it.account() == account } + credential
    }

    override suspend fun read(host: ForgeHost): ForgeCredential? = access { entries ->
        entries.lastOrNull { it.host == host }
    }

    override suspend fun read(account: ForgeAccountID): ForgeCredential? = access { entries ->
        entries.lastOrNull { it.account() == account.normalized() }
    }

    override suspend fun accounts(host: ForgeHost?): List<ForgeAccountID> = access { entries ->
        entries.asReversed().filter { host == null || it.host == host }.mapNotNull { it.account() }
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

    private fun ForgeCredential.account(): ForgeAccountID? =
        user?.login?.takeIf(String::isNotBlank)?.let { ForgeAccountID(host, it.lowercase()) }

    private fun ForgeAccountID.normalized() = copy(login = login.lowercase())

    private suspend fun update(transform: (List<ForgeCredential>) -> List<ForgeCredential>) = access { entries ->
        val updated = transform(entries)
        if (updated != entries) write(updated)
    }

    private suspend fun <T> access(action: (List<ForgeCredential>) -> T): T = withContext(Dispatchers.IO) {
        synchronized(lock) { action(load()) }
    }

    private fun load(): List<ForgeCredential> {
        val bytes = try {
            file.openRead().use { it.readBytes() }
        } catch (failure: FileNotFoundException) {
            if (file.baseFile.exists()) throw failure
            return emptyList()
        }
        if (bytes.size < 29 || bytes[0] != formatVersion) throw IOException("Invalid forge credential store.")
        val cipher = Cipher.getInstance(transformation)
        cipher.init(Cipher.DECRYPT_MODE, key(create = false), GCMParameterSpec(128, bytes, 1, 12))
        cipher.updateAAD(alias.toByteArray())
        val plaintext = cipher.doFinal(bytes, 13, bytes.size - 13)
        return try {
            forgeJson.decodeFromString<List<ForgeCredential>>(plaintext.decodeToString())
        } catch (_: IllegalArgumentException) {
            throw IOException("Invalid forge credential store.")
        } finally {
            plaintext.fill(0)
        }
    }

    private fun write(credentials: List<ForgeCredential>) {
        val cipher = Cipher.getInstance(transformation)
        cipher.init(Cipher.ENCRYPT_MODE, key(create = true))
        cipher.updateAAD(alias.toByteArray())
        val plaintext = forgeJson.encodeToString(credentials).toByteArray()
        val encrypted = try { cipher.doFinal(plaintext) } finally { plaintext.fill(0) }
        check(cipher.iv.size == 12)
        val stream = file.startWrite()
        try {
            stream.write(formatVersion.toInt())
            stream.write(cipher.iv)
            stream.write(encrypted)
            file.finishWrite(stream)
        } catch (failure: Throwable) {
            file.failWrite(stream)
            throw failure
        }
    }

    private fun key(create: Boolean): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        if (!create) throw IOException("The forge credential key is unavailable.")
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build())
            generateKey()
        }
    }

    private companion object {
        val lock = Any()
        const val transformation = "AES/GCM/NoPadding"
        const val formatVersion: Byte = 1
    }
}
