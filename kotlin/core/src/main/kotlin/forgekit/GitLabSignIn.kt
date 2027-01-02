package forgekit

import java.io.IOException
import java.net.URI
import java.security.MessageDigest
import java.security.SecureRandom
import java.time.Instant
import java.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.jsonObject
import okhttp3.FormBody
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request

/** A GitLab access token with the one-use token that renews it. */
class GitLabGrant(val accessToken: String, val refreshToken: String, val expiresAt: Instant)

/** GitLab refused the code or the saved renewal token: only a new sign-in helps. Every other failure can pass. */
class GitLabSignInRejected : IOException("GitLab rejected the authorization. Check the application settings or sign in again.")

/**
 * Signs in to a GitLab instance in the browser, with PKCE and no secret. Open [authorizationURL], then give
 * the address GitLab returns to as [redirectURI] to [authorize]. One instance is one sign-in attempt.
 */
class GitLabSignIn(
    instance: HttpUrl,
    private val clientID: String,
    private val redirectURI: String,
    private val scope: String = "api",
    http: OkHttpClient = gitHubHttp,
    private val beforeRequest: () -> Unit = {},
) {
    // A renewal spends its token, so it is never silently sent twice.
    private val http = http.newBuilder().followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false).build()
    private val base = gitLabInstance(instance).newBuilder().addPathSegment("oauth").build()
    private val verifier = randomValue()
    private val state = randomValue()

    val authorizationURL: HttpUrl
        get() = base.newBuilder().addPathSegment("authorize")
            .addQueryParameter("client_id", clientID)
            .addQueryParameter("redirect_uri", redirectURI)
            .addQueryParameter("scope", scope)
            .addQueryParameter("response_type", "code")
            .addQueryParameter("state", state)
            .addQueryParameter("code_challenge", Base64.getUrlEncoder().withoutPadding().encodeToString(
                MessageDigest.getInstance("SHA-256").digest(verifier.encodeToByteArray())))
            .addQueryParameter("code_challenge_method", "S256")
            .build()

    /** Whether [callback] answers this attempt and not an older one or somebody else's. */
    fun matches(callback: String): Boolean = code(callback) != null

    private fun code(callback: String): String? {
        val uri = runCatching { URI(callback) }.getOrNull() ?: return null
        val expected = URI(redirectURI)
        if (uri.scheme != expected.scheme || uri.rawAuthority != expected.rawAuthority || uri.rawPath != expected.rawPath ||
            uri.fragment != null) return null
        // HttpUrl decodes each value on its own and keeps repeated names.
        val query = ("https://callback.invalid/?" + (uri.rawQuery ?: return null)).toHttpUrlOrNull() ?: return null
        if (query.queryParameterValues("state").singleOrNull() != state) return null
        return query.queryParameterValues("code").singleOrNull()?.takeIf { it.isNotBlank() }
    }

    suspend fun authorize(callback: String): GitLabGrant {
        val code = code(callback) ?: throw GitLabSignInRejected()
        return exchange("authorization_code", "code" to code, "code_verifier" to verifier)
    }

    /** Both tokens change; save the result before using it. Only [GitLabSignInRejected] means the sign-in is over. */
    suspend fun refresh(refreshToken: String): GitLabGrant = exchange("refresh_token", "refresh_token" to refreshToken)

    private suspend fun exchange(type: String, vararg fields: Pair<String, String>): GitLabGrant {
        beforeRequest()
        val form = FormBody.Builder().add("grant_type", type).add("client_id", clientID).add("redirect_uri", redirectURI)
        fields.forEach { (name, value) -> form.add(name, value) }
        val request = Request.Builder().url(base.newBuilder().addPathSegment("token").build())
            .header("Accept", "application/json").post(form.build()).build()
        val (response, body) = withContext(Dispatchers.IO) { http.newCall(request).execute().use { it to it.body.string() } }
        if (!response.isSuccessful) {
            val error = runCatching { gitHubJson.parseToJsonElement(body).jsonObject.plain("error") }.getOrNull()
            throw when {
                response.code == 401 || (response.code == 400 && error == "invalid_grant") -> GitLabSignInRejected()
                response.code == 429 -> GitHubError.RateLimited(null, response.header("Retry-After")?.toDoubleOrNull())
                else -> IOException("GitLab returned HTTP ${response.code}.")
            }
        }
        return readable {
            val token = gitHubJson.parseToJsonElement(body).jsonObject
            GitLabGrant(token.field("access_token"), token.field("refresh_token"),
                Instant.now().plusSeconds(token.field("expires_in").toLong()))
        }
    }

    private companion object {
        fun randomValue(): String =
            Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32).also { SecureRandom().nextBytes(it) })
    }
}
