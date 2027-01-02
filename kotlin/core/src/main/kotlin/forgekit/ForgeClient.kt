package forgekit

import java.io.IOException
import java.time.Instant
import java.util.UUID
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.coroutineContext
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** Authenticated client for either provider. Create a new client when the account changes. */
class ForgeClient internal constructor(
    credential: ForgeCredential,
    private val http: ForgeHttp,
    store: ForgeCredentialStore? = null,
    onExpiry: ((Instant) -> Unit)? = null,
) : Forge, AutoCloseable {
    constructor(credential: ForgeCredential, store: ForgeCredentialStore?, onExpiry: ((Instant) -> Unit)? = null) :
        this(credential, ForgeHttp(credential.host), store, onExpiry)

    constructor(credential: ForgeCredential) : this(credential, ForgeHttp(credential.host))

    override val host: ForgeHost = credential.host
    private val gitboy = host.kind == ForgeKind.gitboy
    private val mapping = ForgeMapping(host)
    @Volatile
    override var capabilities = ForgeCapabilities(
        deviceFlow = gitboy, accountRunners = gitboy, pauseRunners = gitboy,
        rerunWholeRun = !gitboy, retryFailed = true, cancelJob = gitboy, playJob = gitboy,
    )
        private set

    init {
        require(http.host == host)
    }

    private val session = ForgeSession(credential, http, store, onExpiry)

    /** Returns the credential after any due renewal. */
    suspend fun currentCredential(): ForgeCredential = session.credential()

    override fun close() = session.close()

    override suspend fun currentUser(): ForgeUser = mapUser(request(listOf("user")).json().obj(), host)

    override suspend fun repos(cursor: String?, query: String?, limit: Int): ForgePage<ForgeRepo> {
        if (gitboy) {
            val response = request(listOf("repos"), query = gitboyPage(limit, cursor, "q" to query))
            return page(response, map = mapping::repo)
        }
        val response = request(listOf("user", "repos"), query = githubPage(limit, cursor,
            "sort" to "pushed", "affiliation" to "owner,collaborator,organization_member"))
        val result = page(response, map = mapping::repo)
        return if (query.isNullOrBlank()) result else result.copy(
            items = result.items.filter { "${it.owner}/${it.name}".contains(query.trim(), ignoreCase = true) },
        )
    }

    /** Finds the scope and expiry of a pasted gitboy token when the server identifies it uniquely. */
    suspend fun tokenInfo(): ForgeTokenInfo? {
        if (!gitboy) throw ForgeError.Unsupported("Token metadata is only available on gitboy.")
        val (response, token) = authorized { http.send(listOf("user", "tokens"), it) }
        if (response.status !in 200..299) throw response.error(host.kind)
        val suffix = token.takeLast(8)
        val row = response.json().rows().singleOrNull { it.text("last_eight") == suffix } ?: return null
        return ForgeTokenInfo(row.nonEmpty("name"), row.strings("scopes"), row.date("expires_at"))
    }

    override suspend fun runners(scope: ForgeRunnerScope): List<ForgeRunner> {
        val path = runnerPath(scope)
        val rows = if (gitboy) request(path).json().rows() else githubCollection(path, "runners", runners = true)
        return rows.mapNotNull { mapping.runner(it, scope) }
    }

    override suspend fun runnerFleet(fallbackScopes: List<ForgeRunnerScope>): List<ForgeRunner> {
        if (!gitboy) return super.runnerFleet(fallbackScopes)
        val response = try {
            request(listOf("user", "fleet"))
        } catch (_: ForgeError.NotFound) {
            return super.runnerFleet(fallbackScopes)
        } catch (error: ForgeError.Server) {
            if (error.status != 405) throw error
            return super.runnerFleet(fallbackScopes)
        }
        return response.json().rows().mapNotNull(mapping::fleetRunner)
    }

    override suspend fun setPaused(paused: Boolean, runner: ForgeRunner): ForgeRunner {
        requireHost(runner.host)
        if (!gitboy) throw ForgeError.Unsupported("GitHub runners cannot be paused.")
        val body = buildJsonObject { put("status", if (paused) "paused" else "online") }
        val row = request(runnerPath(runner), "PATCH", body = body).json().obj()
        return mapping.runner(row, runner.scope, runner)
            ?.takeIf { it.runnerID == runner.runnerID } ?: throw ForgeError.InvalidResponse()
    }

    override suspend fun remove(runner: ForgeRunner) {
        requireHost(runner.host)
        request(runnerPath(runner), "DELETE")
    }

    override suspend fun workflows(repo: ForgeRepo, ref: String?): List<ForgeWorkflow> {
        val path = repoPath(repo)
        val rows = if (gitboy) {
            request(path + listOf("ci", "workflows"), query = mapOf("ref" to ref?.takeIf(String::isNotBlank))).json().rows()
        } else githubCollection(path + listOf("actions", "workflows"), "workflows")
        return mapping.workflows(rows, repo)
    }

    override suspend fun runs(repo: ForgeRepo, branch: String?, cursor: String?, limit: Int): ForgePage<ForgeRun> {
        val params = if (gitboy) gitboyPage(limit, cursor, "branch" to branch)
        else githubPage(limit, cursor, "branch" to branch)
        return page(request(runPath(repo), query = params), "workflow_runs") { mapping.run(it, repo) }
    }

    /** Check the gitboy POST route explicitly. Zero cannot identify a pipeline. */
    override suspend fun checkRerunSupport(repo: ForgeRepo): Boolean {
        requireHost(repo.host)
        if (!gitboy) return capabilities.rerunWholeRun
        val (response, _) = authorized { http.send(runPath(repo) + listOf("0", "rerun"), it, "POST") }
        val supported = when (response.status) {
            404 -> return false // CI can be unavailable in just this repository.
            405 -> false
            400 -> {
                val error = response.error(host.kind)
                if (error.code != "validation_failed") throw error
                true
            }
            in 200..299 -> throw ForgeError.InvalidResponse()
            else -> throw response.error(host.kind)
        }
        capabilities = capabilities.copy(rerunWholeRun = supported)
        return supported
    }

    override suspend fun run(repo: ForgeRepo, id: String): ForgeRunDetail {
        val path = runPath(repo) + id
        val row = request(path).json().obj()
        val run = mapping.run(row, repo, id.takeIf { gitboy && it.toIntOrNull() != null })
            ?: throw ForgeError.InvalidResponse()
        val rows = if (gitboy) row.rows("jobs")
        else githubCollection(path + "jobs", "jobs", mapOf("filter" to "latest"))
        val jobs = mapping.jobs(rows, run, row.strings("stages"))
        // GitHub displays both approval waits and completed action_required runs as waiting.
        val completed = if (gitboy) run.status.isTerminal else row.text("status").equals("completed", ignoreCase = true)
        val canRerun = capabilities.rerunWholeRun && completed &&
            (!gitboy || (!repo.isArchived && jobs.isNotEmpty() && jobs.all {
                it.status.isTerminal && it.failureReason != "invalid_configuration" && it.failureReason != "superseded"
            }))
        val canRetry = (gitboy || canRerun) && jobs.any { it.status == ForgeRunStatus.failed }
        return ForgeRunDetail(run, jobs, canRerun, canRetry, !completed)
    }

    override suspend fun perform(action: ForgeRunAction, run: ForgeRun) {
        val endpoint = when (action) {
            ForgeRunAction.rerunAll -> "rerun"
            ForgeRunAction.retryFailed -> if (gitboy) "retry-failed" else "rerun-failed-jobs"
            ForgeRunAction.cancel -> "cancel"
        }
        val path = runPath(run.repo) + listOf(run.runID, endpoint)
        if (gitboy && action == ForgeRunAction.rerunAll) {
            val unsupported = ForgeError.Unsupported("gitboy retries individual jobs.")
            if (!capabilities.rerunWholeRun) throw unsupported
            val (response, _) = authorized { http.send(path, it, "POST") }
            when {
                response.status == 201 -> {
                    val jobs = response.json()
                    if (jobs !is JsonArray || jobs.any { it !is JsonObject }) throw ForgeError.InvalidResponse()
                }
                response.status == 405 -> {
                    capabilities = capabilities.copy(rerunWholeRun = false)
                    throw unsupported
                }
                response.status in 200..299 -> throw ForgeError.InvalidResponse()
                else -> throw response.error(host.kind)
            }
        } else request(path, "POST")
    }

    override suspend fun perform(action: ForgeJobAction, job: ForgeJob) {
        if (!gitboy && action != ForgeJobAction.retry) {
            throw ForgeError.Unsupported("GitHub only supports retrying an individual job.")
        }
        val endpoint = if (gitboy) action.name else "rerun"
        request(jobPath(job) + endpoint, "POST")
    }

    override suspend fun log(job: ForgeJob): String {
        val path = jobPath(job) + if (gitboy) "log" else "logs"
        val (response, _) = authorized { http.send(path, it, accept = "text/plain", signedLog = !gitboy) }
        if (response.status !in 200..299) throw response.error(host.kind)
        return response.body
    }

    override suspend fun pullRequests(
        repo: ForgeRepo, state: ForgeStateFilter, cursor: String?, limit: Int,
    ): ForgePage<ForgePullRequest> {
        val query = if (gitboy) gitboyPage(limit, cursor, "state" to state.name)
        else githubPage(limit, cursor, "state" to state.name, "sort" to "updated", "direction" to "desc")
        return page(request(repoPath(repo) + "pulls", query = query)) { mapping.pull(it, repo) }
    }

    override suspend fun pullRequest(repo: ForgeRepo, number: Int): ForgePullRequestDetail {
        val path = pullPath(repo, number)
        val row = request(path).json().obj()
        val pull = mapping.pull(row, repo) ?: throw ForgeError.InvalidResponse()
        val reviews = if (gitboy) {
            val history = try {
                withContext(OptionalDetail) { gitboyReviews(path) }
            } catch (failure: AuthorizationFailure) {
                throw failure.error
            } catch (error: IOException) {
                currentCoroutineContext().ensureActive()
                if (row["reviews"] !is JsonArray) throw error
                null
            }
            history ?: row.rows("reviews").mapNotNull(mapping::review)
        } else optional(emptyList()) { pullReviews(repo, number) }
        currentCoroutineContext().ensureActive()
        val checks = optional(emptyList()) { pullChecks(repo, mapping.headSHA(row), pull.headBranch.takeIf(String::isNotBlank)) }
        currentCoroutineContext().ensureActive()
        return mapping.pullDetail(row, pull, reviews, checks)
    }

    private suspend fun reviewWrite(path: List<String>, payload: JsonObject, status: Int): JsonObject {
        val token = bearer().token
        val result = try {
            http.send(path, token, "POST", body = payload, reviewWrite = true)
        } catch (error: ForgeError.RedirectRejected) {
            throw error
        } catch (error: IOException) {
            throw ForgeSubmissionUncertain(error)
        }
        if (result.status == 408 || result.status >= 500) throw ForgeSubmissionUncertain()
        if (result.status !in 200..299) throw result.error(host.kind)
        if (result.status != status) throw ForgeSubmissionUncertain()
        return try {
            result.json().obj()
        } catch (error: ForgeError.InvalidResponse) {
            throw ForgeSubmissionUncertain(error)
        }
    }

    private val lineReviews = GitHubLineReviews { payload, mutation ->
        if (mutation) reviewWrite(listOf("graphql"), payload, 200)
        else request(listOf("graphql"), method = "POST", body = payload).json().obj()
    }

    override suspend fun reviewThreads(repo: ForgeRepo, number: Int, cursor: String?): ForgePage<ForgeReviewThread> {
        if (!supportsLineComments) return super.reviewThreads(repo, number, cursor)
        requireHost(repo.host)
        return lineReviews.threads(repo, number, cursor)
    }

    override suspend fun review(
        repo: ForgeRepo, number: Int, verdict: ForgeReviewVerdict, body: String,
        comments: List<ForgeLineComment>,
    ) {
        if (!supportsLineComments) return super.review(repo, number, verdict, body, comments)
        val expectedHeadSHA = comments.firstOrNull()?.position?.headSHA?.takeIf(String::isNotBlank)
            ?: throw ForgeError.Validation("Review lines require a diff with a known head.")
        val path = pullPath(repo, number)
        val payload = lineReviewPayload(verdict, body, comments, expectedHeadSHA)
        val sha = request(path).json().obj().obj("head")?.nonEmpty("sha") ?: throw ForgeError.InvalidResponse()
        if (sha != expectedHeadSHA) throw ForgeError.Conflict("The branch moved. Reload before reviewing.")
        val review = reviewWrite(path + "reviews", payload, 200)
        val state = when (verdict) {
            ForgeReviewVerdict.approve -> "APPROVED"
            ForgeReviewVerdict.requestChanges -> "CHANGES_REQUESTED"
            ForgeReviewVerdict.comment -> "COMMENTED"
        }
        if ((review["id"] as? JsonPrimitive)?.isString != false || (review.long("id") ?: 0L) <= 0L ||
            review.text("commit_id") != expectedHeadSHA || review.text("state") != state
        ) throw ForgeSubmissionUncertain()
    }

    override suspend fun reply(threadID: String, body: String) {
        if (!supportsLineComments) return super.reply(threadID, body)
        lineReviews.reply(threadID, body)
    }

    override suspend fun setReviewThreadResolved(threadID: String, resolved: Boolean) {
        if (!supportsLineComments) return super.setReviewThreadResolved(threadID, resolved)
        lineReviews.setResolved(threadID, resolved)
    }

    override suspend fun pullReviews(repo: ForgeRepo, number: Int): List<ForgeReview> {
        val path = pullPath(repo, number)
        if (!gitboy) return githubCollection(path + "reviews").mapNotNull(mapping::review)
        return gitboyReviews(path) ?: request(path).json().obj().rows("reviews").mapNotNull(mapping::review)
    }

    // Only a missing first page means the server needs the embedded list.
    private suspend fun gitboyReviews(pull: List<String>): List<ForgeReview>? {
        val reviews = mutableListOf<ForgeReview>()
        val seen = mutableSetOf<String>()
        var cursor: String? = null
        do {
            val response = try {
                request(pull + "reviews", query = gitboyPage(100, cursor))
            } catch (error: ForgeError.NotFound) {
                if (cursor == null) return null
                throw error
            } catch (error: ForgeError.Server) {
                if (cursor == null && error.status == 405) return null
                throw error
            }
            val json = response.json()
            val items = if (json is JsonObject) json["items"] else json
            if (items !is JsonArray || items.any { it !is JsonObject }) throw ForgeError.InvalidResponse()
            reviews.addAll(json.rows().mapNotNull(mapping::review))
            cursor = if (json is JsonObject && json.containsKey("next_cursor") && json["next_cursor"] != JsonNull) {
                val next = json.text("next_cursor") ?: throw ForgeError.InvalidResponse()
                next.takeIf(String::isNotBlank)
            } else null
            if (cursor != null && !seen.add(cursor)) throw ForgeError.InvalidResponse()
        } while (cursor != null)
        return reviews
    }

    override suspend fun pullChecks(repo: ForgeRepo, headSHA: String): List<ForgeCheck> =
        pullChecks(repo, headSHA, null)

    private suspend fun pullChecks(repo: ForgeRepo, headSHA: String, headBranch: String?): List<ForgeCheck> {
        val path = repoPath(repo)
        if (headSHA.isBlank()) return emptyList()
        val checks = if (gitboy) {
            val filters = mapOf("branch" to headBranch, "sha" to headSHA, "limit" to "20")
            val pipeline = request(path + "pipelines", query = filters).json().rows()
                .filter { it.text("sha") == headSHA && (headBranch == null ||
                    it.text("ref")?.removePrefix("refs/heads/") == headBranch) }
                .mapNotNull { it.int("iid") }.maxOrNull()?.toString() ?: return emptyList()
            val row = request(path + listOf("pipelines", pipeline)).json().obj()
            val run = mapping.run(row, repo) ?: return emptyList()
            if (run.runID != pipeline || run.sha != headSHA ||
                (headBranch != null && run.branch != headBranch)) return emptyList()
            mapping.jobs(row.rows("jobs"), run, row.strings("stages")).map(mapping::jobCheck)
        } else {
            githubCollection(path + listOf("commits", headSHA, "check-runs"), "check_runs").mapNotNull(mapping::check)
        }
        return checks.sortedWith(compareBy<ForgeCheck> { it.state }.thenBy { it.name })
    }

    override suspend fun reviewDiff(repo: ForgeRepo, number: Int): ForgePullDiff {
        if (!supportsLineComments) return super.reviewDiff(repo, number)
        val path = pullPath(repo, number)
        val revision = request(path).json().obj()
        fun sha(ref: String) = revision.obj(ref)?.text("sha")?.takeIf { it.matches(Regex("[0-9a-fA-F]{40}")) }
            ?: throw ForgeError.InvalidResponse()
        val head = sha("head")
        val compare = repoPath(repo) + listOf("compare", "${sha("base")}...$head")
        return ForgePullDiff(request(compare, accept = "application/vnd.github.diff").body, head)
    }

    override suspend fun pullDiff(repo: ForgeRepo, number: Int): ForgePullDiff {
        val path = pullPath(repo, number)
        if (!gitboy) return ForgePullDiff(request(path, accept = "application/vnd.github.diff").body)
        val row = request(path + "diff").json().obj()
        return ForgePullDiff(row.text("diff") ?: throw ForgeError.InvalidResponse(), row.text("head_sha"))
    }

    override suspend fun issues(
        repo: ForgeRepo, state: ForgeStateFilter, query: String?, cursor: String?, limit: Int,
    ): ForgePage<ForgeIssue> {
        val path = repoPath(repo)
        val response = when {
            gitboy -> request(path + "issues", query = gitboyPage(limit, cursor, "state" to state.name, "q" to query))
            query.isNullOrBlank() -> request(path + "issues", query = githubPage(limit, cursor,
                "state" to state.name, "sort" to "updated", "direction" to "desc"))
            else -> {
                val search = "repo:${repo.owner}/${repo.name} is:issue" +
                    (if (state == ForgeStateFilter.all) "" else " is:${state.name}") + " ${query.trim()}"
                request(listOf("search", "issues"), query = githubPage(limit, cursor,
                    "q" to search, "sort" to "updated", "order" to "desc"))
            }
        }
        return page(response) { row -> mapping.issue(row, repo).takeUnless { !gitboy && row.obj("pull_request") != null } }
    }

    override suspend fun issue(repo: ForgeRepo, number: Int): ForgeIssueDetail {
        val row = request(issuePath(repo, number)).json().obj()
        if (!gitboy && row.obj("pull_request") != null) throw ForgeError.NotFound()
        val comments = optional(emptyList()) { comments(repo, number) }
        val issue = mapping.issue(row, repo, comments.size) ?: throw ForgeError.InvalidResponse()
        return ForgeIssueDetail(issue, row.text("body").orEmpty(), comments)
    }

    override suspend fun comments(repo: ForgeRepo, number: Int): List<ForgeComment> {
        val query = if (gitboy) emptyMap() else mapOf("per_page" to "100")
        return request(issuePath(repo, number) + "comments", query = query).json().rows()
            .mapNotNull(mapping::comment).sortedBy { it.createdAt.instant() }
    }

    override suspend fun notifications(unreadOnly: Boolean, cursor: String?): ForgePage<ForgeNotification> {
        val params = if (gitboy) mapOf("unread" to unreadOnly.toString(), "cursor" to cursor?.takeIf(String::isNotBlank))
        else githubPage(50, cursor, "all" to (!unreadOnly).toString(), "participating" to "false")
        val response = request(listOf("notifications"), query = params, notifications = true)
        val result = page(response, map = mapping::notification)
        return result.copy(items = result.items.sortedWith(
            compareByDescending<ForgeNotification> { it.isUnread }.thenByDescending { it.updatedAt.instant() },
        ))
    }

    override suspend fun markRead(id: String) {
        val path = if (gitboy) {
            val canonical = runCatching { UUID.fromString(id).toString() }.getOrNull()
            if (!id.equals(canonical, ignoreCase = true)) throw ForgeError.Validation("A gitboy notification ID must be a UUID.")
            listOf("notifications", id)
        } else listOf("notifications", "threads", id)
        request(path, "PATCH", body = if (gitboy) buildJsonObject { put("read", true) } else null,
            notifications = true, acceptsNotModified = !gitboy)
    }

    override suspend fun markAllRead() {
        if (gitboy) request(listOf("notifications", "read"), "POST", notifications = true)
        else request(listOf("notifications"), "PUT", body = buildJsonObject { put("last_read_at", Instant.now().toString()) },
            notifications = true, acceptsNotModified = true)
    }

    override suspend fun setWatching(watching: Boolean, repo: ForgeRepo) {
        val path = repoPath(repo)
        if (gitboy) request(path + "notifications", "PUT", body = buildJsonObject { put("watching", watching) })
        else if (watching) request(path + "subscription", "PUT", body = buildJsonObject {
            put("subscribed", true)
            put("ignored", false)
        }, notifications = true)
        else request(path + "subscription", "DELETE", notifications = true)
    }

    // Only resource failures are optional. Carry credential errors across the
    // fallback boundary without changing the exception seen by callers.
    private object OptionalDetail : CoroutineContext.Element, CoroutineContext.Key<OptionalDetail> {
        override val key: CoroutineContext.Key<*> get() = this
    }

    private class AuthorizationFailure(val error: IOException) : Exception(error)

    private suspend fun bearer(rejected: String? = null): ForgeCredential = try {
        session.credential(rejected)
    } catch (error: IOException) {
        if (coroutineContext[OptionalDetail] != null) throw AuthorizationFailure(error)
        throw error
    }

    private suspend fun authorized(send: suspend (String) -> ForgeResponse): Pair<ForgeResponse, String> {
        val credential = bearer()
        val response = send(credential.token)
        if (response.status == 401 && gitboy && credential.refreshToken != null) {
            val next = bearer(rejected = credential.token)
            if (next.token != credential.token) return send(next.token) to next.token
        }
        return response to credential.token
    }

    private suspend fun request(
        path: List<String>, method: String = "GET", query: Map<String, String?> = emptyMap(),
        body: JsonObject? = null, accept: String = "application/json",
        runners: Boolean = false, notifications: Boolean = false, acceptsNotModified: Boolean = false,
    ): ForgeResponse {
        val (response, _) = authorized { http.send(path, it, method, query, body, accept) }
        if (response.status !in 200..299 && !(acceptsNotModified && response.status == 304)) {
            throw response.error(host.kind, runners, notifications)
        }
        return response
    }

    private fun <T> page(response: ForgeResponse, githubKey: String = "items", map: (JsonObject) -> T?): ForgePage<T> {
        val json = response.json()
        return ForgePage(json.rows(if (gitboy) "items" else githubKey).mapNotNull(map),
            if (gitboy) (json as? JsonObject)?.nonEmpty("next_cursor") else response.nextPage())
    }

    private suspend fun githubCollection(
        path: List<String>, key: String = "items", query: Map<String, String?> = emptyMap(), runners: Boolean = false,
    ): List<JsonObject> {
        val rows = mutableListOf<JsonObject>()
        var cursor: String? = null
        do {
            val response = request(path, query = githubPage(100, cursor) + query, runners = runners)
            val json = response.json()
            val batch = json.rows(key)
            rows.addAll(batch)
            val total = (json as? JsonObject)?.int("total_count")
            cursor = response.nextPage() ?: if (batch.size == 100 && (total == null || rows.size < total)) {
                (cursor?.toIntOrNull() ?: 1).takeIf { it < Int.MAX_VALUE }?.plus(1)?.toString()
            } else null
        } while (cursor != null)
        return rows
    }

    private fun gitboyPage(limit: Int, cursor: String?, vararg filters: Pair<String, String?>): Map<String, String?> =
        mapOf("paginated" to "true") + filters.toMap().filterValues { !it.isNullOrBlank() } +
            mapOf("limit" to limit.coerceIn(1, 100).toString(), "cursor" to cursor?.takeIf(String::isNotBlank))

    private fun githubPage(limit: Int, cursor: String?, vararg filters: Pair<String, String?>): Map<String, String?> =
        filters.toMap().filterValues { !it.isNullOrBlank() } +
            mapOf("per_page" to limit.coerceIn(1, 100).toString(), "page" to (cursor?.toIntOrNull() ?: 1).coerceAtLeast(1).toString())

    private fun runnerPath(runner: ForgeRunner): List<String> {
        if (runner.unverifiedAccount != null) {
            throw ForgeError.Unsupported("Unknown account kind. Open the account’s runner list to manage this runner.")
        }
        return runnerPath(runner.scope) + runner.runnerID
    }

    private fun runnerPath(scope: ForgeRunnerScope): List<String> {
        if (scope == ForgeRunnerScope.Mine) {
            if (!gitboy) throw ForgeError.Unsupported("GitHub lists runners per repository or organization.")
            return listOf("user", "runners")
        }
        val base = when (scope) {
            is ForgeRunnerScope.Org -> listOf("orgs", scope.org)
            is ForgeRunnerScope.Repo -> listOf("repos", scope.owner, scope.name)
            ForgeRunnerScope.Global -> throw ForgeError.Unsupported("Instance runners are read-only in the combined fleet.")
            ForgeRunnerScope.Mine -> error("Personal runner path already handled.")
        }
        return base + if (gitboy) listOf("runners") else listOf("actions", "runners")
    }

    private fun runPath(repo: ForgeRepo) = repoPath(repo) + if (gitboy) listOf("pipelines") else listOf("actions", "runs")
    private fun jobPath(job: ForgeJob) = repoPath(job.run.repo) +
        (if (gitboy) listOf("jobs") else listOf("actions", "jobs")) + job.jobID
    private fun pullPath(repo: ForgeRepo, number: Int) = repoPath(repo) + listOf("pulls", number.toString())
    private fun issuePath(repo: ForgeRepo, number: Int) = repoPath(repo) + listOf("issues", number.toString())

    private fun repoPath(repo: ForgeRepo): List<String> {
        requireHost(repo.host)
        return listOf("repos", repo.owner, repo.name)
    }

    private fun requireHost(other: ForgeHost) {
        if (other != host) throw ForgeError.Validation("This resource belongs to a different forge.")
    }

    private suspend fun <T> optional(fallback: T, block: suspend () -> T): T = try {
        withContext(OptionalDetail) { block() }
    } catch (failure: AuthorizationFailure) {
        throw failure.error
    } catch (_: IOException) {
        fallback
    }
}

data class ForgeTokenInfo(val name: String?, val scopes: List<String>, val expiresAt: String?)
