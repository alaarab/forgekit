package forgekit

import java.io.IOException
import java.net.URI
import java.time.Instant
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import okhttp3.FormBody
import okhttp3.OkHttpClient
import okhttp3.Request

/** How a GitHub token was made. The serial names are saved on phones: never change one. */
@Serializable
enum class GitHubTokenKind {
    /** Device sign-in through an OAuth App: every repository its scope covers. */
    @SerialName("oauth") OAUTH,
    /** A token made on GitHub and pasted. */
    @SerialName("pat") PAT,
    /** Device sign-in through a GitHub App: only the repositories the user chose. */
    @SerialName("githubApp") GITHUB_APP,
}

/**
 * GitHub's device sign-in for an OAuth App or a GitHub App. It needs no client secret: the registration has
 * "Device Flow" enabled. Grants carry [kind], so a renewal goes to the registration that issued them.
 */
class GitHubDeviceFlow(
    private val clientID: String,
    val kind: GitHubTokenKind = GitHubTokenKind.OAUTH,
    http: OkHttpClient = gitHubHttp,
    private val base: String = "https://github.com/",
    private val now: () -> Instant = Instant::now,
    /** Asked for by an OAuth App. A GitHub App takes none: its installation bounds the token. */
    private val scope: String = "repo",
) {
    // A renewal spends its token, so it is never silently sent twice.
    private val http = http.newBuilder().followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false).build()

    sealed interface PollState {
        data class Authorized(val grant: Grant) : PollState
        data object Pending : PollState
        data class SlowDown(val extraSeconds: Int) : PollState
        data object Expired : PollState
        data object Denied : PollState
    }

    /** One OAuth access grant. GitHub rotates both tokens on refresh. */
    data class Grant(
        val token: String,
        val refreshToken: String? = null,
        val expiresAt: Instant? = null,
        val kind: GitHubTokenKind = GitHubTokenKind.OAUTH,
    ) {
        /** Without the tokens, so a log line cannot hold them. */
        override fun toString() = "Grant($kind)"
    }

    sealed class RefreshError(message: String) : IOException(message) {
        data object Invalid : RefreshError("GitHub rejected the saved refresh token.")
    }

    private suspend fun post(path: String, params: Map<String, String>): JsonObject {
        val form = FormBody.Builder().apply { params.forEach { (k, v) -> add(k, v) } }.build()
        val request = Request.Builder().url(base + path).header("Accept", "application/json").post(form).build()
        val (code, data) = withContext(Dispatchers.IO) {
            http.newCall(request).execute().use { it.code to it.body.bytes() }
        }
        if (code !in 200..299) throw GitHubError.InvalidResponse
        return try {
            Json.parseToJsonElement(data.decodeToString()).jsonObject
        } catch (_: Exception) {
            throw GitHubError.InvalidResponse
        }
    }

    /** An unregistered app (a GitHub App that is not registered yet) never reaches GitHub. */
    private fun checkConfigured() =
        check(configuredClientID(clientID) != null) { "GitHub sign-in isn't configured for this build." }

    /** Step 1: request a device + user code to display. */
    suspend fun requestCode(): DeviceCodeResponse {
        checkConfigured()
        val params = buildMap {
            put("client_id", clientID)
            if (kind != GitHubTokenKind.GITHUB_APP) put("scope", scope)
        }
        val json = post("login/device/code", params)
        return readable { gitHubJson.decodeFromJsonElement(DeviceCodeResponse.serializer(), json) }
    }

    private fun grant(json: JsonObject): Grant? {
        val token = (json["access_token"] as? JsonPrimitive)?.contentOrNull ?: return null
        val refresh = (json["refresh_token"] as? JsonPrimitive)?.contentOrNull
        val expires = (json["expires_in"] as? JsonPrimitive)?.intOrNull
        // An expiring token without a refresh token would strand the app at
        // the next expiry. A refresh token without its lifetime is malformed.
        if (expires != null && (expires <= 0 || refresh.isNullOrEmpty())) throw GitHubError.InvalidResponse
        if (expires == null && refresh != null) throw GitHubError.InvalidResponse
        return Grant(token, refresh, expires?.let { now().plusSeconds(it.toLong()) }, kind)
    }

    /** Step 2: one poll of the token endpoint. */
    suspend fun poll(deviceCode: String): PollState {
        val json = post(
            "login/oauth/access_token",
            mapOf(
                "client_id" to clientID,
                "device_code" to deviceCode,
                "grant_type" to "urn:ietf:params:oauth:grant-type:device_code",
            ),
        )
        grant(json)?.let { return PollState.Authorized(it) }
        return when ((json["error"] as? JsonPrimitive)?.contentOrNull) {
            "authorization_pending" -> PollState.Pending
            "slow_down" -> PollState.SlowDown(5)
            "expired_token" -> PollState.Expired
            "access_denied" -> PollState.Denied
            else -> throw GitHubError.InvalidResponse
        }
    }

    /**
     * Refreshes an expiring device-flow grant without a client secret, for OAuth
     * Apps and GitHub Apps alike. GitHub rotates both tokens.
     */
    suspend fun refreshToken(refreshToken: String): Grant {
        checkConfigured()
        val json = post(
            "login/oauth/access_token",
            mapOf(
                "client_id" to clientID,
                "grant_type" to "refresh_token",
                "refresh_token" to refreshToken,
            ),
        )
        if ((json["error"] as? JsonPrimitive)?.contentOrNull == "bad_refresh_token") throw RefreshError.Invalid
        return grant(json)?.takeIf { it.refreshToken != null } ?: throw GitHubError.InvalidResponse
    }

    /** Run the full poll loop until a terminal state. */
    suspend fun waitForAuthorization(code: DeviceCodeResponse): PollState {
        var interval = code.interval.toLong()
        val deadline = System.currentTimeMillis() + code.expiresIn * 1000L
        while (System.currentTimeMillis() < deadline) {
            delay(interval * 1000)
            when (val state = poll(code.deviceCode)) {
                is PollState.Authorized -> return state
                PollState.Pending -> continue
                is PollState.SlowDown -> interval += state.extraSeconds
                PollState.Expired, PollState.Denied -> return state
            }
        }
        return PollState.Expired
    }

    companion object {
        private val clientIDPattern = Regex("^[A-Za-z0-9._-]+$")

        /** [value] trimmed, unless it is empty, an unexpanded build setting or a placeholder. */
        fun configuredClientID(value: String?): String? =
            value?.trim()?.takeIf { it.isNotEmpty() && !it.startsWith("REPLACE_WITH_") && !it.startsWith("YOUR_") && clientIDPattern.matches(it) }
    }
}

/**
 * What a GitHub App sign-in can reach, and how to send the user to GitHub to
 * change it. Pure logic; [GitHubClient] fetches the installations.
 */
object GitHubAppAccess {
    private val slugPattern = Regex("^[a-z0-9]+(-[a-z0-9]+)*$")

    /** [value] trimmed, if it is a valid GitHub App slug. */
    fun configuredSlug(value: String?): String? = value?.trim()?.takeIf { slugPattern.matches(it) }

    /** Where the user installs the app on an account and picks its repos. */
    fun installUrl(slug: String): String? =
        configuredSlug(slug)?.let { "https://github.com/apps/$it/installations/new" }

    /** An installation's settings page, only if it's really on github.com. */
    fun settingsUrl(installation: GitHubInstallation): String? {
        val uri = runCatching { URI(installation.htmlUrl) }.getOrNull() ?: return null
        if (uri.scheme?.lowercase() != "https" || uri.host?.lowercase() != "github.com") return null
        if (uri.rawUserInfo != null) return null
        return installation.htmlUrl
    }

    /** The one thing the user can do about a repository the GitHub App can't see. */
    sealed interface Remedy {
        /** The app is installed on the owner's account; add the repo there. */
        data class AddRepo(val url: String) : Remedy
        /** The repository is the user's own and the app isn't installed on it yet. */
        data class Install(val url: String) : Remedy
        /**
         * Someone else's account (another person or an org). Its owner has to
         * install the app, though an org member can request it from [url].
         */
        data class AskOwner(val owner: String, val url: String) : Remedy
    }

    fun remedy(owner: String, user: String?, installations: List<GitHubInstallation>, slug: String): Remedy? {
        installations.firstOrNull { it.account.login.equals(owner, ignoreCase = true) }
            ?.let(::settingsUrl)?.let { return Remedy.AddRepo(it) }
        val install = installUrl(slug) ?: return null
        if (user != null && user.equals(owner, ignoreCase = true)) return Remedy.Install(install)
        return Remedy.AskOwner(owner, install)
    }
}
