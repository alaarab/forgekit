package forgekit

import java.io.IOException
import java.time.DateTimeException
import java.time.Instant
import java.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put
import okhttp3.Headers
import okhttp3.HttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody

/** A file is larger than the caller said it would take. */
class GitFileTooLarge(val limit: Int) : IOException("This file exceeds the ${limit / 1_048_576} MiB file limit.")

/**
 * GitLab as a store of files. [instance] is the HTTPS address people open, with its path if it has one.
 * The owner is the full group path; an empty owner lets the name be a project ID. [credential] is asked
 * before every request, so it may renew. [beforeRequest] runs first and may throw to refuse the request.
 * [maximumBytes] is the largest blob to take for a path, null when only its identity is known.
 */
class GitLabFiles(
    instance: HttpUrl,
    http: OkHttpClient = gitHubHttp,
    private val maximumBytes: (path: String?) -> Int = { 16 * 1_048_576 },
    private val beforeRequest: () -> Unit = {},
    private val credential: suspend () -> String,
) : GitFiles {
    private val reads = http.newBuilder().followRedirects(false).followSslRedirects(false).build()
    private val writes = reads.newBuilder().retryOnConnectionFailure(false).build()
    private val base = gitLabInstance(instance).newBuilder().addPathSegments("api/v4").build()

    private class Reply(val status: Int, val bytes: ByteArray, val headers: Headers) {
        private fun json() = gitHubJson.parseToJsonElement(bytes.decodeToString())
        fun body(): JsonObject = readable { json().jsonObject }
        fun list(): List<JsonObject> = readable { json().jsonArray.map { it.jsonObject } }
    }

    private data class Revision(val blob: String, val commit: String)

    private fun checked(value: String): String {
        val parts = value.split('/')
        if (parts.any { it.isEmpty() || it == "." || it == ".." } || value.any { it == '\\' || it.isISOControl() }) {
            throw GitHubError.InvalidResponse
        }
        return value
    }

    private fun HttpUrl.at(vararg segments: String, query: List<Pair<String, String>> = emptyList()): HttpUrl =
        newBuilder().apply {
            segments.forEach { addPathSegment(checked(it)) }
            query.forEach { (name, value) -> addQueryParameter(name, value) }
        }.build()

    private fun repository(owner: String, name: String): HttpUrl =
        base.at("projects", if (owner.isEmpty()) name else "$owner/$name", "repository")

    private suspend fun request(url: HttpUrl, method: String = "GET", body: JsonObject? = null, limit: Int? = null): Reply {
        beforeRequest()
        val request = Request.Builder().url(url).header("Accept", "application/json")
            .header("Authorization", "Bearer ${credential()}")
            .method(method, body?.toString()?.toRequestBody("application/json".toMediaType())).build()
        val write = method != "GET" && method != "HEAD"
        return withContext(Dispatchers.IO) {
            if (write) currentCoroutineContext()[GitWriteGate]?.check()
            (if (write) writes else reads).newCall(request).execute().use { response ->
                val bytes = if (limit == null) response.body.bytes() else {
                    val most = if (response.isSuccessful) limit else minOf(limit, 32_768)
                    val source = response.body.source()
                    if (response.body.contentLength() > most || source.request(most.toLong() + 1)) throw GitFileTooLarge(most)
                    source.readByteArray()
                }
                Reply(response.code, bytes, response.headers)
            }
        }
    }

    private fun check(reply: Reply) {
        if (reply.status in 200..299) return
        if (reply.status == 429) throw GitHubError.RateLimited(null, reply.headers["Retry-After"]?.toDoubleOrNull())
        val message = runCatching { reply.body().plain("message") }.getOrNull()
        throw IOException("GitLab returned HTTP ${reply.status}${message?.let { ": $it" } ?: ""}.")
    }

    private suspend fun get(url: HttpUrl): JsonObject = request(url).also(::check).body()

    private suspend fun pages(url: HttpUrl): List<JsonObject> {
        val all = mutableListOf<JsonObject>()
        var page = 1
        while (true) {
            val reply = request(url.newBuilder().addQueryParameter("per_page", "100").addQueryParameter("page", "$page").build())
            check(reply)
            val batch = reply.list()
            all += batch
            // GitLab.com can leave the paging headers out; a full page then means there may be another.
            val next = reply.headers["X-Next-Page"]
            if (batch.isEmpty() || next == "" || (next == null && batch.size < 100)) return all
            page = if (next == null) page + 1 else next.toIntOrNull()?.takeIf { it > page } ?: throw GitHubError.InvalidResponse
        }
    }

    override suspend fun repository(project: String): GitRemoteRepository {
        val url = runCatching { base.at("projects", project) }.getOrNull()
            ?: throw IOException("Enter a repository path or GitLab project ID.")
        val data = get(url)
        val fullName = data.field("path_with_namespace")
        val branch = data.plain("default_branch")?.takeIf { it.isNotEmpty() }
            ?: throw IOException("Choose a GitLab project with an existing default branch.")
        val permissions = data["permissions"] as? JsonObject
        val access = listOf("project_access", "group_access").maxOf { key ->
            ((permissions?.get(key) as? JsonObject)?.get("access_level") as? JsonPrimitive)?.intOrNull ?: 0
        }
        return GitRemoteRepository(fullName.substringBeforeLast('/'), fullName.substringAfterLast('/'), branch,
            canPush = data.plain("archived") != "true" && access >= DEVELOPER)
    }

    override suspend fun headSha(owner: String, repo: String, branch: String): String? =
        (get(repository(owner, repo).at("branches", branch))["commit"] as? JsonObject)?.field("id")
            ?: throw GitHubError.InvalidResponse

    override suspend fun tree(owner: String, repo: String, sha: String): GitTree {
        val entries = pages(repository(owner, repo).at("tree", query = listOf("ref" to sha, "recursive" to "true")))
            .map { GitTree.Entry(it.field("path"), it.field("type"), it.field("id")) }
        // The same path twice means the pages moved while they were read.
        if (entries.mapTo(HashSet()) { it.path }.size != entries.size) throw GitHubError.InvalidResponse
        return GitTree(sha, tree = entries)
    }

    override suspend fun commits(owner: String, repo: String, branch: String, since: Instant?): List<GitRemoteCommit> {
        val query = listOf("ref_name" to branch) + listOfNotNull(since?.let { "since" to it.toString() })
        return pages(repository(owner, repo).at("commits", query = query))
            .map { GitRemoteCommit(it.field("id"), readable { Instant.parse(it.field("committed_date")) }) }
            .filter { since == null || it.date >= since }
    }

    override suspend fun blob(owner: String, repo: String, sha: String): ByteArray = raw(owner, repo, sha, maximumBytes(null))

    override suspend fun readBlob(owner: String, repo: String, path: String, ref: String?, sha: String): ByteArray =
        raw(owner, repo, sha, maximumBytes(path))

    private suspend fun raw(owner: String, repo: String, sha: String, limit: Int): ByteArray =
        request(repository(owner, repo).at("blobs", sha, "raw"), limit = limit).also(::check).bytes

    override suspend fun readFile(owner: String, repo: String, path: String, ref: String): GitRemoteFile? {
        val reply = request(repository(owner, repo).at("files", path, query = listOf("ref" to ref)))
        if (reply.status == 404) return null
        check(reply)
        val file = reply.body()
        if (file.field("encoding") != "base64") throw GitHubError.InvalidResponse
        return GitRemoteFile(readable { Base64.getMimeDecoder().decode(file.field("content")) }, file.field("blob_id"))
    }

    override suspend fun putFile(owner: String, repo: String, path: String, branch: String, content: ByteArray,
                                 message: String, sha: String?) = write(owner, repo, path, branch, content, message, sha)

    override suspend fun deleteFile(owner: String, repo: String, path: String, branch: String, message: String, sha: String) {
        write(owner, repo, path, branch, null, message, sha)
    }

    private suspend fun write(owner: String, repo: String, path: String, branch: String,
                              content: ByteArray?, message: String, sha: String?): ContentsPutResponse {
        val file = repository(owner, repo).at("files", path)
        val current = revision(file, branch)
        // A new file has no blob to show which hash the repository uses; its head does.
        val format = current?.blob ?: if (content == null || sha == null) freshHeadSha(owner, repo, branch) else null
        val desired = content?.let { GitBlob.sha(it, matching = format) }
        if (desired == current?.blob) return receipt(path, desired, current?.commit.orEmpty())
        if (current?.blob != sha) throw GitHubError.ShaConflict(path)
        val method = if (content == null) "DELETE" else if (current == null) "POST" else "PUT"
        val reply = request(file, method, buildJsonObject {
            put("branch", branch)
            put("commit_message", message)
            if (current != null) put("last_commit_id", current.commit)
            if (content != null) {
                put("content", Base64.getEncoder().encodeToString(content))
                put("encoding", "base64")
            }
        })
        // GitLab answers a plain 400 when the branch moved during the write, so the file itself is asked.
        if (reply.status == 409 || (reply.status in listOf(400, 404) && revision(file, branch) != current)) {
            throw GitHubError.ShaConflict(path)
        }
        check(reply)
        // The Files API confirms a write without naming its commit.
        return receipt(path, desired, "")
    }

    private suspend fun revision(file: HttpUrl, branch: String): Revision? {
        val reply = request(file.newBuilder().addQueryParameter("ref", branch).build(), "HEAD")
        if (reply.status == 404) return null
        check(reply)
        return Revision(reply.headers["X-Gitlab-Blob-Id"] ?: throw GitHubError.InvalidResponse,
            reply.headers["X-Gitlab-Last-Commit-Id"] ?: throw GitHubError.InvalidResponse)
    }

    private fun receipt(path: String, sha: String?, commit: String) =
        ContentsPutResponse(sha?.let { ContentsPutResponse.ContentInfo(it, path) }, ContentsPutResponse.CommitInfo(commit))

    private companion object {
        /** GitLab's Developer role, the lowest that may push. */
        const val DEVELOPER = 30
    }
}

/** Credentials only go to an HTTPS address that carries nothing but a place. */
internal fun gitLabInstance(url: HttpUrl): HttpUrl {
    require(url.isHttps && url.username.isEmpty() && url.password.isEmpty() && url.query == null && url.fragment == null) {
        "Enter the HTTPS address of your GitLab instance."
    }
    val path = url.encodedPath.trimEnd('/')
    return url.newBuilder().encodedPath(path.ifEmpty { "/" }).build()
}

/**
 * Reads an answer that may be anything, such as a login page in between. The parser's own error is dropped:
 * it is no [IOException], and its text can quote the answer, which may hold a token.
 */
internal inline fun <T> readable(read: () -> T): T = try {
    read()
} catch (_: IllegalArgumentException) {
    throw GitHubError.InvalidResponse
} catch (_: DateTimeException) {
    throw GitHubError.InvalidResponse
} catch (_: ArithmeticException) {
    throw GitHubError.InvalidResponse
}

/** Any plain value as text: GitLab sends `expires_in` as a number and `archived` as a boolean. */
internal fun JsonObject.plain(key: String): String? = (get(key) as? JsonPrimitive)?.contentOrNull
internal fun JsonObject.field(key: String): String = plain(key) ?: throw GitHubError.InvalidResponse
