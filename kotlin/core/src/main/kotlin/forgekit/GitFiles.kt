package forgekit

import java.io.IOException
import java.time.Instant
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

/**
 * Put into the coroutine context of a write, it can still stop that write up to the moment it is sent, and it
 * turns off redirects and silent retries for it.
 */
class GitWriteGate : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<GitWriteGate>
    class Paused : IOException()
    @Volatile var paused = false

    fun check() {
        if (paused) throw Paused()
    }
}

/** One file at a time in one branch: what a sync needs of a remote, whoever hosts it. */
interface GitFileStore {
    suspend fun readBlob(owner: String, repo: String, path: String, ref: String?, sha: String): ByteArray =
        blob(owner, repo, sha)
    /** The branch's head, or null when it has not moved since the last call. */
    suspend fun headSha(owner: String, repo: String, branch: String): String?
    suspend fun freshHeadSha(owner: String, repo: String, branch: String): String =
        headSha(owner, repo, branch)?.takeIf { it.isNotEmpty() } ?: throw GitHubError.InvalidResponse
    suspend fun tree(owner: String, repo: String, sha: String): GitTree
    suspend fun blob(owner: String, repo: String, sha: String): ByteArray
    suspend fun putFile(owner: String, repo: String, path: String, branch: String, content: ByteArray, message: String, sha: String?): ContentsPutResponse
    suspend fun deleteFile(owner: String, repo: String, path: String, branch: String, message: String, sha: String)
}

data class GitRemoteRepository(val owner: String, val name: String, val defaultBranch: String, val canPush: Boolean)
class GitRemoteFile(val bytes: ByteArray, val sha: String)
data class GitRemoteCommit(val sha: String, val date: Instant)

/** [GitFileStore] with what it takes to set one up and read its history. */
interface GitFiles : GitFileStore {
    suspend fun repository(project: String): GitRemoteRepository
    /** Null when the file is not there at [ref]. */
    suspend fun readFile(owner: String, repo: String, path: String, ref: String): GitRemoteFile?
    suspend fun commits(owner: String, repo: String, branch: String, since: Instant?): List<GitRemoteCommit>
}
