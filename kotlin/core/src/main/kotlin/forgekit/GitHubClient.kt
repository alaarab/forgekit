package forgekit

import java.io.IOException
import java.time.Instant
import java.util.Base64
import java.util.concurrent.TimeUnit
import kotlin.math.max
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import okhttp3.HttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody

internal val gitHubJson = Json { ignoreUnknownKeys = true; explicitNulls = false }

/** No HTTP cache, and no redirect is followed without a look at where it goes. */
internal val gitHubHttp: OkHttpClient by lazy {
    OkHttpClient.Builder()
        .followRedirects(false)
        .followSslRedirects(false)
        .cache(null)
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .build()
}

/**
 * GitHub as a store of files: the user's repositories, ref, tree and blob reads, and per-file writes that
 * name the version they replace. [beforeRequest] runs before every request and may throw to refuse it.
 * For issues, pull requests and runs use [ForgeClient].
 */
class GitHubClient(
    token: String? = null,
    http: OkHttpClient = gitHubHttp,
    private val apiBase: String = API_BASE,
    private val beforeRequest: () -> Unit = {},
) : GitFiles {
    private val redirectSafeHttp = http.newBuilder().followRedirects(false).followSslRedirects(false).build()
    private val storeWriteHttp = redirectSafeHttp.newBuilder().retryOnConnectionFailure(false).build()
    private val lock = Mutex()
    private var token: String? = token
    /** ETag cache for cheap ref polling: 304s don't count against the rate limit. */
    private val etags = mutableMapOf<String, String>()

    suspend fun setToken(token: String?) = lock.withLock {
        this.token = token
        etags.clear()
    }

    private class Reply(val status: Int, val data: ByteArray, val headers: okhttp3.Headers)

    private suspend fun request(
        path: String,
        method: String = "GET",
        accept: String = "application/vnd.github+json",
        etagKey: String? = null,
        body: String? = null,
    ): Reply {
        beforeRequest()
        val (tok, etag) = lock.withLock { token to etagKey?.let { etags[it] } }
        if (tok == null) throw GitHubError.NotAuthenticated
        val builder = Request.Builder()
            .url(apiBase + path)
            .header("Authorization", "Bearer $tok")
            .header("Accept", accept)
            .header("X-GitHub-Api-Version", "2022-11-28")
        etag?.let { builder.header("If-None-Match", it) }
        val requestBody = body?.toRequestBody("application/json".toMediaType())
        builder.method(method, requestBody)
        val initial = builder.build()
        if (initial.url.username.isNotEmpty() || initial.url.password.isNotEmpty()) throw GitHubError.InvalidResponse
        val reply = withContext(Dispatchers.IO) {
            var current = initial
            var hops = 0
            var result: Reply? = null
            val gate = if (method != "GET" && method != "HEAD") currentCoroutineContext()[GitWriteGate] else null
            while (result == null) {
                gate?.check()
                val connection = if (gate == null) redirectSafeHttp else storeWriteHttp
                val response = connection.newCall(current).execute()
                result = response.use { r ->
                    val next = r.header("Location")?.let(current.url::resolve)
                    // The bearer token and the write body stay on GitHub's API origin.
                    // 307 and 308 keep the method and body.
                    if (gate == null && r.code in listOf(307, 308) && next != null &&
                        sameOrigin(initial.url, next) && hops < 5) {
                        current = current.newBuilder().url(next).build()
                        null
                    } else Reply(r.code, r.body.bytes(), r.headers)
                }
                if (result == null) hops++
            }
            result ?: error("No GitHub response")
        }
        if (reply.status == 403 || reply.status == 429) {
            rateLimitError(reply.status, reply.headers, reply.data)?.let { throw it }
        }
        if (etagKey != null) {
            reply.headers["ETag"]?.let { e -> lock.withLock { etags[etagKey] = e } }
        }
        return reply
    }

    private fun sameOrigin(source: HttpUrl, target: HttpUrl): Boolean =
        target.scheme == source.scheme && target.host == source.host && target.port == source.port &&
            target.username.isEmpty() && target.password.isEmpty()

    private suspend inline fun <reified T> get(path: String): T {
        val reply = request(path)
        ensureOK(reply.status, reply.data, path = path)
        return gitHubJson.decodeFromString(reply.data.decodeToString())
    }

    // Identity + repos

    suspend fun currentUser(): GitHubUser = get("user")

    /** Most recently pushed repos visible to the token. */
    suspend fun listRepos(page: Int = 1, perPage: Int = 100): List<GitHubRepo> =
        get("user/repos?sort=pushed&per_page=$perPage&page=$page&affiliation=owner,collaborator,organization_member")

    /** Every page of [listRepos], stopping at the first short page or the cap. */
    suspend fun listAllRepos(maxPages: Int = 5, perPage: Int = 100): List<GitHubRepo> {
        val all = mutableListOf<GitHubRepo>()
        val seen = mutableSetOf<Long>()
        for (page in 1..max(1, maxPages)) {
            val batch = listRepos(page, perPage)
            batch.filter { seen.add(it.id) }.let(all::addAll)
            if (batch.size < perPage) break
        }
        return all
    }

    /**
     * GitHub App sign-ins: the installations this user can see — their own,
     * their orgs', and ones covering repos shared with them.
     */
    suspend fun userInstallations(maxPages: Int = 5, perPage: Int = 100): List<GitHubInstallation> {
        val all = mutableListOf<GitHubInstallation>()
        for (page in 1..max(1, maxPages)) {
            val batch = get<GitHubInstallationsPage>("user/installations?per_page=$perPage&page=$page").installations
            all.addAll(batch)
            if (batch.size < perPage) break
        }
        return all
    }

    suspend fun installationRepos(installationId: Long, page: Int = 1, perPage: Int = 100): List<GitHubRepo> =
        get<GitHubInstallationReposPage>("user/installations/$installationId/repositories?per_page=$perPage&page=$page")
            .repositories

    /** The installations plus the repos the user gave the app across all of them. */
    data class InstalledRepos(val installations: List<GitHubInstallation>, val repos: List<GitHubRepo>)

    /**
     * The repo picker's list for a GitHub App sign-in: exactly the repos the
     * user gave the app, across every installation, capped per installation like
     * [listAllRepos]. Returned with the installations so the picker can link to them.
     */
    suspend fun listInstalledRepos(maxPages: Int = 5, perPage: Int = 100): InstalledRepos {
        val installations = userInstallations()
        val repos = mutableListOf<GitHubRepo>()
        val seen = mutableSetOf<Long>()
        for (installation in installations) {
            for (page in 1..max(1, maxPages)) {
                val batch = installationRepos(installation.id, page, perPage)
                batch.filter { seen.add(it.id) }.let(repos::addAll)
                if (batch.size < perPage) break
            }
        }
        return InstalledRepos(installations, repos)
    }

    suspend fun repo(owner: String, name: String): GitHubRepo = get(repoPath(owner, name))

    /** What looking for one file learned; `NoAccess` because GitHub answers 404 both for "no file" and "can't read". */
    sealed interface FileProbe {
        data object Present : FileProbe
        data object Absent : FileProbe
        data object NoAccess : FileProbe
        data class Error(val message: String) : FileProbe
    }

    /**
     * Whether [path] is on the default branch. With [disambiguate404] a second request tells a missing file from a
     * repository the token cannot read; leave it out for a repository the caller has already listed.
     */
    suspend fun probeFile(owner: String, name: String, path: String, disambiguate404: Boolean = true): FileProbe = try {
        val endpoint = repoPath(owner, name) + "/contents/" + encodePath(path, nested = true)
        val reply = request(endpoint)
        when (reply.status) {
            in 200..299 -> FileProbe.Present
            401, 403 -> FileProbe.NoAccess
            404 -> if (!disambiguate404) FileProbe.Absent
            else if (repoIsReadable(owner, name)) FileProbe.Absent else FileProbe.NoAccess
            else -> FileProbe.Error(GitHubError.Http(reply.status, "request failed", "GET", endpoint).message ?: "")
        }
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        FileProbe.Error(e.message ?: e.toString())
    }

    private suspend fun repoIsReadable(owner: String, name: String): Boolean = try {
        request(repoPath(owner, name)).status in 200..299
    } catch (e: CancellationException) {
        throw e
    } catch (_: Exception) {
        false
    }

    // Git data reads

    /** Head commit SHA for a branch; null on 304 (nothing changed, the poll was free). */
    override suspend fun repository(project: String): GitRemoteRepository {
        require(project.count { it == '/' } == 1)
        val repo = repo(project.substringBefore('/'), project.substringAfter('/'))
        return GitRemoteRepository(repo.owner.login, repo.name, repo.defaultBranch, repo.permissions?.push ?: true)
    }

    override suspend fun readFile(owner: String, repo: String, path: String, ref: String): GitRemoteFile? {
        val endpoint = repoPath(owner, repo) + "/contents/" + encodePath(path, nested = true)
        val reply = request(endpoint + "?ref=" + encodePath(ref, nested = true))
        if (reply.status == 404) return null
        ensureOK(reply.status, reply.data, path = endpoint)
        val blob = gitHubJson.decodeFromString<GitBlob>(reply.data.decodeToString())
        return GitRemoteFile(blob.decoded ?: throw GitHubError.InvalidResponse, blob.sha)
    }

    override suspend fun commits(owner: String, repo: String, branch: String, since: Instant?): List<GitRemoteCommit> {
        val commits = mutableListOf<GitRemoteCommit>()
        val endpoint = repoPath(owner, repo) + "/commits"
        val ref = encodePath(branch, nested = true)
        val cutoff = since?.let { "&since=" + encodePath(it.toString()) }.orEmpty()
        var page = 1
        while (true) {
            val batch = get<JsonArray>("$endpoint?sha=$ref&per_page=100&page=$page$cutoff")
            commits += batch.map { element ->
                val commit = element.jsonObject
                val date = commit.getValue("commit").jsonObject.getValue("committer").jsonObject.getValue("date")
                GitRemoteCommit(commit.getValue("sha").jsonPrimitive.content, Instant.parse(date.jsonPrimitive.content))
            }
            if (batch.size < 100) return commits
            page++
        }
    }

    override suspend fun headSha(owner: String, repo: String, branch: String): String? =
        fetchHead(owner, repo, branch, "ref:$owner/$repo/$branch")

    override suspend fun freshHeadSha(owner: String, repo: String, branch: String): String =
        fetchHead(owner, repo, branch, null)?.takeIf { it.isNotEmpty() } ?: throw GitHubError.InvalidResponse

    private suspend fun fetchHead(owner: String, repo: String, branch: String, etagKey: String?): String? {
        val path = repoPath(owner, repo) + "/git/ref/heads/" + encodePath(branch, nested = true)
        val reply = request(path, etagKey = etagKey)
        if (reply.status == 304) return null
        ensureOK(reply.status, reply.data, path = path)
        return gitHubJson.decodeFromString<GitRef>(reply.data.decodeToString()).`object`.sha
    }

    override suspend fun tree(owner: String, repo: String, sha: String): GitTree {
        val tree: GitTree = get(repoPath(owner, repo) + "/git/trees/" + encodePath(sha) + "?recursive=1")
        if (tree.truncated) throw GitHubError.TreeTruncated
        return tree
    }

    override suspend fun blob(owner: String, repo: String, sha: String): ByteArray {
        val blob: GitBlob = get(repoPath(owner, repo) + "/git/blobs/" + encodePath(sha))
        return blob.decoded ?: throw GitHubError.InvalidResponse
    }

    // Contents writes

    override suspend fun putFile(owner: String, repo: String, path: String, branch: String, content: ByteArray, message: String, sha: String?): ContentsPutResponse {
        val payload = buildJsonObject {
            put("message", message)
            put("content", Base64.getEncoder().encodeToString(content))
            put("branch", branch)
            if (sha != null) put("sha", sha)
        }
        val endpoint = repoPath(owner, repo) + "/contents/" + encodePath(path, nested = true)
        val reply = request(endpoint, method = "PUT", body = payload.toString())
        if (reply.status == 409 || reply.status == 422) throw GitHubError.ShaConflict(path)
        ensureOK(reply.status, reply.data, "PUT", endpoint)
        return gitHubJson.decodeFromString(reply.data.decodeToString())
    }

    override suspend fun deleteFile(owner: String, repo: String, path: String, branch: String, message: String, sha: String) {
        val payload = buildJsonObject {
            put("message", message)
            put("sha", sha)
            put("branch", branch)
        }
        val endpoint = repoPath(owner, repo) + "/contents/" + encodePath(path, nested = true)
        val reply = request(endpoint, method = "DELETE", body = payload.toString())
        if (reply.status == 404) {
            val tip = try {
                freshHeadSha(owner, repo, branch)
            } catch (error: GitHubError.Http) {
                if (error.status != 404) throw error
                throw IOException("Could not verify the original branch after GitHub returned 404.")
            }
            if (readFile(owner, repo, path, tip) == null) return
            throw GitHubError.ShaConflict(path)
        }
        if (reply.status == 409 || reply.status == 422) throw GitHubError.ShaConflict(path)
        ensureOK(reply.status, reply.data, "DELETE", endpoint)
    }

    companion object {
        const val API_BASE = "https://api.github.com/"
        private const val UNRESERVED = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"

        /** Percent-encodes each segment; refuses traversal, backslashes and control characters. */
        internal fun encodePath(value: String, nested: Boolean = false): String {
            val parts = value.split("/")
            if ((!nested && parts.size != 1) || parts.any { it.isEmpty() || it == "." || it == ".." } ||
                value.contains('\\') || value.any { it.isISOControl() }
            ) throw GitHubError.InvalidResponse
            return parts.joinToString("/") { part ->
                buildString {
                    for (b in part.toByteArray(Charsets.UTF_8)) {
                        val c = b.toInt().toChar()
                        if (b >= 0 && c in UNRESERVED) append(c) else append("%%%02X".format(b.toInt() and 0xFF))
                    }
                }
            }
        }

        internal fun repoPath(owner: String, repo: String) = "repos/${encodePath(owner)}/${encodePath(repo)}"

        private fun messageOf(data: ByteArray): String? = try {
            (Json.parseToJsonElement(data.decodeToString()).jsonObject["message"] as? JsonPrimitive)?.contentOrNull
        } catch (_: Exception) {
            null
        }

        /**
         * GitHub throttles in three shapes:
         * primary (`x-ratelimit-remaining: 0`), secondary (retry-after and/or a
         * "secondary rate limit" message), and a bare 429. `x-ratelimit-reset`
         * rides every response, so it's timing, never the signal.
         */
        internal fun rateLimitError(status: Int, headers: okhttp3.Headers, data: ByteArray): GitHubError? {
            val reset = headers["x-ratelimit-reset"]?.toDoubleOrNull()?.let { Instant.ofEpochSecond(it.toLong()) }
            val retryAfter = headers["retry-after"]?.toDoubleOrNull()
            if (headers["x-ratelimit-remaining"] == "0") return GitHubError.RateLimited(reset, retryAfter)
            if (retryAfter != null) {
                return GitHubError.RateLimited(Instant.now().plusMillis((retryAfter * 1000).toLong()), retryAfter)
            }
            val lowered = (messageOf(data) ?: "").lowercase()
            if (lowered.contains("secondary rate limit") || lowered.contains("abuse detection")) {
                return GitHubError.RateLimited(reset, null)
            }
            if (status == 429) return GitHubError.RateLimited(reset, null)
            return null
        }

        internal fun ensureOK(status: Int, data: ByteArray, method: String = "GET", path: String? = null) {
            if (status !in 200..299) {
                throw GitHubError.Http(status, messageOf(data) ?: "request failed", method, path)
            }
        }
    }
}
