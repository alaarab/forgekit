package forgekit

import kotlinx.serialization.Serializable
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

@Serializable
enum class ForgeKind { github, gitboy }

@Serializable
data class ForgeHost private constructor(
    val kind: ForgeKind,
    val domain: String,
    val allowsInsecureLocalHTTP: Boolean = false,
) {
    val id: String get() = "${kind.name}:${if (allowsInsecureLocalHTTP) "http://" else ""}$domain"
    internal val webBase: HttpUrl
        get() = "${if (allowsInsecureLocalHTTP) "http" else "https"}://$domain/".toHttpUrl()
    internal val apiBase: HttpUrl
        get() = if (kind == ForgeKind.github) "https://api.github.com/".toHttpUrl()
        else webBase.newBuilder().addPathSegments("api/v1/").build()

    init {
        if (kind == ForgeKind.github && (domain != "github.com" || allowsInsecureLocalHTTP)) {
            throw ForgeError.InvalidHost()
        }
        val origin = parseOrigin(domain, if (allowsInsecureLocalHTTP) "http" else "https")
        if (authority(origin) != domain || (allowsInsecureLocalHTTP && !isLocal(origin.host))) {
            throw ForgeError.InvalidHost()
        }
    }

    companion object {
        val github = ForgeHost(ForgeKind.github, "github.com")

        fun gitboy(domain: String, allowInsecureLocalHTTP: Boolean = false): ForgeHost {
            val input = domain.trim().lowercase()
            val scheme = when {
                input.startsWith("https://") -> "https"
                input.startsWith("http://") && !allowInsecureLocalHTTP -> throw ForgeError.InvalidHost()
                allowInsecureLocalHTTP -> "http"
                else -> "https"
            }
            val address = input.removePrefix("$scheme://").removeSuffix("/")
            val origin = parseOrigin(address, scheme)
            return ForgeHost(ForgeKind.gitboy, authority(origin), scheme == "http")
        }

        private fun parseOrigin(address: String, scheme: String): HttpUrl {
            if (address.isEmpty() || address.length > 260 || address.any { it.isISOControl() || it in "/\\@?#%" || it.isWhitespace() }) {
                throw ForgeError.InvalidHost()
            }
            return "$scheme://$address/".toHttpUrlOrNull() ?: throw ForgeError.InvalidHost()
        }

        private fun authority(url: HttpUrl): String {
            val host = if (':' in url.host) "[${url.host}]" else url.host
            return if (url.port == HttpUrl.defaultPort(url.scheme)) host else "$host:${url.port}"
        }

        private fun isLocal(host: String): Boolean {
            val octets = host.split('.').mapNotNull(String::toIntOrNull)
            return host == "localhost" || host.endsWith(".local") || host == "::1" ||
                (octets.size == 4 && octets.all { it in 0..255 } &&
                    (octets[0] == 127 || octets[0] == 10 ||
                        (octets[0] == 192 && octets[1] == 168) ||
                        (octets[0] == 172 && octets[1] in 16..31) ||
                        (octets[0] == 169 && octets[1] == 254))) ||
                (':' in host && (host.startsWith("fc") || host.startsWith("fd") ||
                    host.substringBefore(':').toIntOrNull(16)?.let { it in 0xfe80..0xfebf } == true))
        }
    }
}

@Serializable
data class ForgeUser(val login: String, val displayName: String? = null, val avatarURL: String? = null)

@Serializable
data class ForgeRepo(
    val host: ForgeHost,
    val owner: String,
    val name: String,
    val description: String? = null,
    val isPrivate: Boolean = false,
    val defaultBranch: String? = null,
    val isArchived: Boolean = false,
    val pushedAt: String? = null,
    val createdAt: String? = null,
    val cloneURL: String? = null,
    val sshURL: String? = null,
) {
    val fullName: String get() = "$owner/$name"
    val id: String get() = "${host.id}/$fullName"
    val updatedAt: String? get() = pushedAt ?: createdAt
    val webURL: String get() = host.webBase.newBuilder().addPathSegment(segment(owner))
        .addPathSegment(segment(name)).build().toString()
}

@Serializable
data class ForgePage<T>(val items: List<T>, val next: String? = null)

@Serializable
enum class ForgeStateFilter { open, closed, all }

data class ForgeCapabilities(
    val deviceFlow: Boolean,
    val accountRunners: Boolean,
    val pauseRunners: Boolean,
    val repositoryRunners: Boolean = true,
    val organizationRunners: Boolean = true,
    val removeRunners: Boolean = true,
    val pipelines: Boolean = true,
    val workflows: Boolean = true,
    val pullRequests: Boolean = true,
    val pullComments: Boolean = true,
    val pullDiffs: Boolean = true,
    val issues: Boolean = true,
    val notifications: Boolean = true,
    val rerunWholeRun: Boolean,
    val retryFailed: Boolean,
    val cancelJob: Boolean,
    val playJob: Boolean,
)

interface Forge {
    val host: ForgeHost
    val capabilities: ForgeCapabilities
    suspend fun currentUser(): ForgeUser
    suspend fun repos(cursor: String? = null, query: String? = null, limit: Int = 50): ForgePage<ForgeRepo>
    suspend fun runners(scope: ForgeRunnerScope): List<ForgeRunner>
    suspend fun runnerFleet(fallbackScopes: List<ForgeRunnerScope> = listOf(ForgeRunnerScope.Mine)): List<ForgeRunner> {
        val fleet = linkedMapOf<String, ForgeRunner>()
        for (scope in fallbackScopes) {
            for (row in runners(scope)) {
                val previous = fleet[row.id]
                if (previous == null || row.scope == ForgeRunnerScope.Global ||
                    (previous.unverifiedAccount != null && row.unverifiedAccount == null)) {
                    fleet[row.id] = row
                }
            }
        }
        return fleet.values.toList()
    }
    suspend fun setPaused(paused: Boolean, runner: ForgeRunner): ForgeRunner
    suspend fun remove(runner: ForgeRunner)
    suspend fun workflows(repo: ForgeRepo, ref: String? = null): List<ForgeWorkflow>
    suspend fun runs(repo: ForgeRepo, branch: String? = null, cursor: String? = null, limit: Int = 30): ForgePage<ForgeRun>
    suspend fun run(repo: ForgeRepo, id: String): ForgeRunDetail
    /** Explicitly refresh support for rerunning a whole pipeline. */
    suspend fun checkRerunSupport(repo: ForgeRepo): Boolean = capabilities.rerunWholeRun
    suspend fun perform(action: ForgeRunAction, run: ForgeRun)
    suspend fun perform(action: ForgeJobAction, job: ForgeJob)
    suspend fun log(job: ForgeJob): String
    suspend fun pullRequests(
        repo: ForgeRepo, state: ForgeStateFilter = ForgeStateFilter.open, cursor: String? = null, limit: Int = 50,
    ): ForgePage<ForgePullRequest>
    suspend fun pullRequest(repo: ForgeRepo, number: Int): ForgePullRequestDetail
    suspend fun pullReviews(repo: ForgeRepo, number: Int): List<ForgeReview>
    suspend fun reviewDiff(repo: ForgeRepo, number: Int): ForgePullDiff =
        throw ForgeError.Unsupported("This host cannot load a diff for line comments.")
    suspend fun reviewThreads(repo: ForgeRepo, number: Int, cursor: String? = null): ForgePage<ForgeReviewThread> =
        throw ForgeError.Unsupported("This host cannot read review threads.")
    /** Cancellation may occur after the review was sent. Check the pull request before retrying. */
    suspend fun review(
        repo: ForgeRepo, number: Int, verdict: ForgeReviewVerdict, body: String,
        comments: List<ForgeLineComment>,
    ): Unit = throw ForgeError.Unsupported("This host cannot submit line comments.")
    /** Cancellation may occur after the reply was sent. Check the thread before retrying. */
    suspend fun reply(threadID: String, body: String): Unit =
        throw ForgeError.Unsupported("This host cannot reply to a review thread.")
    /** Cancellation may occur after the change was sent. Check the thread state before retrying. */
    suspend fun setReviewThreadResolved(threadID: String, resolved: Boolean): Unit =
        throw ForgeError.Unsupported("This host cannot change review thread resolution.")
    suspend fun pullChecks(repo: ForgeRepo, headSHA: String): List<ForgeCheck>
    suspend fun pullDiff(repo: ForgeRepo, number: Int): ForgePullDiff
    suspend fun issues(
        repo: ForgeRepo, state: ForgeStateFilter = ForgeStateFilter.open, query: String? = null,
        cursor: String? = null, limit: Int = 50,
    ): ForgePage<ForgeIssue>
    suspend fun issue(repo: ForgeRepo, number: Int): ForgeIssueDetail
    suspend fun comments(repo: ForgeRepo, number: Int): List<ForgeComment>
    suspend fun notifications(unreadOnly: Boolean = true, cursor: String? = null): ForgePage<ForgeNotification>
    suspend fun markRead(id: String)
    suspend fun markAllRead()
    suspend fun setWatching(watching: Boolean, repo: ForgeRepo)
}
