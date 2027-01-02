@file:OptIn(ForgeKitInternal::class)

package forgekit

import java.io.IOException
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertEquals

class CredentialStoreTest {
    private class MemoryFile : CredentialFile {
        var bytes: ByteArray? = null
        var unavailable = false
        var failWrite = false
        override fun read(): ByteArray? {
            if (unavailable) throw IOException("offline")
            return bytes
        }
        override fun write(bytes: ByteArray) {
            if (failWrite) throw IOException("disk full")
            this.bytes = bytes
        }
        override fun delete() { bytes = null }
    }

    private class MemoryKeys : CredentialKeys {
        var key: SecretKey? = null
        var unavailable = false
        override fun key(alias: String, create: Boolean): SecretKey? {
            if (unavailable) throw java.security.KeyStoreException("offline")
            if (key == null && create) key = KeyGenerator.getInstance("AES").generateKey()
            return key
        }
        override fun delete(alias: String) { key = null }
    }

    @Test
    fun fileLockRetriesContentionAndTimesOutWhenStillBusy() {
        var attempts = 0
        val lock = acquireCredentialLock { if (++attempts == 3) "acquired" else null }
        assertEquals("acquired", lock)
        assertEquals(3, attempts)
        assertFailsWith<IOException> { acquireCredentialLock<String>(timeoutMillis = 15) { null } }
    }

    @Test
    fun cachedCredentialObservesSavesAndRemovalFromAnotherStore() = runBlocking {
        val file = MemoryFile()
        val keys = MemoryKeys()
        val writer = AndroidKeystoreCredentialStore("test", file, keys)
        val reader = AndroidKeystoreCredentialStore("test", file, keys)
        val credential = ForgeCredential(ForgeHost.gitboy("gitboy.example.com"), "first", ForgeUser("one"),
            expiresAt = "2099-01-01T00:00:00Z", refreshToken = "grant")
        val next = credential.copy(token = "second", refreshToken = "replacement")
        val client = ForgeClient(credential, reader)
        assertFailsWith<ForgeSessionError.SignedOut> { client.currentCredential() }
        writer.save(credential)
        assertEquals(credential, client.currentCredential())
        writer.save(next)
        assertEquals(next, client.currentCredential())
        writer.remove(next.account())
        assertFailsWith<ForgeSessionError.SignedOut> { client.currentCredential() }
        writer.save(next)
        assertFailsWith<ForgeSessionError.SignedOut> { client.currentCredential() }
        client.close()
    }

    @Test
    fun replacingAGrantPreservesTheDefaultAndRejectsStaleWriters() = runBlocking {
        val file = MemoryFile()
        val keys = MemoryKeys()
        val host = ForgeHost.gitboy("gitboy.example.com")
        val store = AndroidKeystoreCredentialStore("test", file, keys)
        val first = ForgeCredential(host, "first", ForgeUser("one"), refreshToken = "grant")
        val second = ForgeCredential(host, "second", ForgeUser("two"))
        val marker = first.copy(refreshInProgress = "pending", refreshStartedAt = "2026-01-01T00:00:00Z")
        store.save(first)
        store.save(second)
        store.replace(first, marker)
        val reopened = AndroidKeystoreCredentialStore("test", file, keys)
        assertEquals(marker, reopened.read(first.account()))
        assertEquals(second, reopened.read(host))
        assertFailsWith<java.io.IOException> { reopened.replace(first, null) }
        assertEquals(marker, reopened.read(first.account()))
    }

    @Test
    fun failedWritesAndTemporaryKeyOutagesKeepTheLastCommittedAccountAfterRestart() = runBlocking {
        val file = MemoryFile()
        val keys = MemoryKeys()
        fun reopen() = AndroidKeystoreCredentialStore("test", file, keys)
        val host = ForgeHost.github
        val anonymous = ForgeCredential(host, "one")
        val named = ForgeCredential(host, "two", ForgeUser("Alice"))

        file.failWrite = true
        assertFailsWith<CredentialStoreUnavailable> { reopen().save(anonymous) }
        assertNull(reopen().read(host))
        file.failWrite = false
        reopen().save(anonymous)
        assertEquals(listOf(ForgeAccountID(host, "")), reopen().accounts())
        file.failWrite = true
        assertFailsWith<CredentialStoreUnavailable> { reopen().save(named) }
        assertEquals(anonymous, reopen().read(ForgeAccountID(host, "")))

        file.failWrite = false
        keys.unavailable = true
        assertFailsWith<CredentialStoreUnavailable> { reopen().delete(host) }
        keys.unavailable = false
        assertEquals(anonymous, reopen().read(host))
        reopen().save(named)
        assertEquals(listOf(named.account()), reopen().accounts())
        reopen().remove(named.account())
        assertNull(reopen().read(host))
    }

    @Test
    fun damagedDocumentsArePreservedUntilResetAndRecoverySurvivesRestart() = runBlocking {
        val file = MemoryFile()
        val keys = MemoryKeys()
        fun reopen() = AndroidKeystoreCredentialStore("test", file, keys)
        val credential = ForgeCredential(ForgeHost.github, "one")
        reopen().save(credential)
        val saved = file.bytes!!
        for (damaged in listOf(saved.copyOf(3), saved.copyOf(saved.size - 1))) {
            file.bytes = damaged
            assertFailsWith<CredentialStoreCorrupt> { reopen().read(credential.host) }
            assertFailsWith<CredentialStoreCorrupt> { reopen().remove(credential.account()) }
            assertEquals(damaged, file.bytes)
        }
        reopen().reset()
        reopen().save(credential)
        assertEquals(credential, reopen().read(credential.host))
    }

    @Test
    fun onlyExplicitResetDiscardsAnUnreadableNamespace() = runBlocking {
        val file = MemoryFile()
        val keys = MemoryKeys()
        val store = AndroidKeystoreCredentialStore("test", file, keys)
        val credential = ForgeCredential(ForgeHost.github, "one")
        file.bytes = ByteArray(32) { 9 }
        file.unavailable = true
        assertFailsWith<CredentialStoreUnavailable> { store.accounts() }
        file.unavailable = false
        assertFailsWith<CredentialStoreCorrupt> { store.save(credential) }
        assertEquals(9, file.bytes!!.first().toInt())
        store.reset()
        store.save(credential)
        keys.key = null
        assertFailsWith<CredentialStoreCorrupt> { store.delete(credential.host) }
        store.reset()
        assertNull(store.read(credential.host))
        store.save(credential)
        assertEquals(credential, store.read(credential.host))
    }


    @Test
    fun anonymousAccountIsAddressableAndRetiredByANamedSaveOnTheSameHost() {
        val host = ForgeHost.github
        val first = ForgeCredential(host, "one")
        val second = ForgeCredential(host, "two")
        val other = ForgeCredential(ForgeHost.gitboy("other.example"), "other")
        val named = ForgeCredential(host, "three", ForgeUser("Alice"))

        val entries = listOf(other, first).saving(second)
        assertEquals(listOf(other, second), entries)
        assertEquals(ForgeAccountID(host, ""), entries.last().account())
        assertEquals(listOf(other, named), entries.saving(named))
        assertEquals(ForgeAccountID(host, "alice"), named.account())
    }
}
