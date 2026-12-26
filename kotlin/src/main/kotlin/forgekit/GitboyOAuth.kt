package forgekit

import java.security.MessageDigest
import java.security.SecureRandom
import java.time.Instant
import java.util.Base64
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

sealed class GitboyOAuthError(message: String) : java.io.IOException(message) {
    class InvalidRedirect : GitboyOAuthError("Use a private reverse-DNS scheme with a single slash.")
    class InvalidCallback : GitboyOAuthError("The callback does not match this sign-in.")
    class AccessDenied : GitboyOAuthError("Sign-in was denied.")
    class InvalidGrant : GitboyOAuthError("The grant is invalid or expired. Sign in again.")
    class InvalidRequest : GitboyOAuthError("The server rejected the token request.")
    class InvalidScope : GitboyOAuthError("The requested permissions were not approved.")
}

internal fun ForgeResponse.credential(host: ForgeHost, source: ForgeCredential.Source): ForgeCredential {
    val row = json().obj()
    val token = row.text("access_token")?.takeIf { it.isNotEmpty() && it.all { c -> c.code in 33..126 } }
        ?: throw ForgeError.InvalidResponse()
    val user = row.obj("user")?.let { mapUser(it, host) }
    val serverEnd = row.text("expires_at").instant()
    val expiry = row.int("expires_in")?.let { Instant.now().plusSeconds(it.toLong()) } ?: serverEnd
    val refresh = row.text("refresh_token")
    val end = row.text("refresh_expires_at").instant()
    if (refresh != null && (refresh.length !in 1..200 || refresh.any { it.code !in 33..126 } ||
            row.text("token_type") != "Bearer" || row.text("scope") == null ||
            expiry == null || end == null || user?.login.isNullOrBlank())
    ) throw ForgeError.InvalidResponse()
    return ForgeCredential(
        host, token, user, row.text("scope").orEmpty().split(' ').filter(String::isNotEmpty),
        expiry?.toString(), source, refresh, end?.toString(), serverExpiresAt = serverEnd?.toString(),
    )
}

internal suspend fun ForgeHttp.exchange(
    fields: Map<String, String>, source: ForgeCredential.Source, started: Long = System.nanoTime(),
): ForgeCredential {
    val payload = buildJsonObject { fields.forEach { (key, value) -> put(key, value) } }
    // Include checkout and time queued in the dispatcher in the grant budget.
    val remaining = ForgeHttp.grantTimeoutMillis - (System.nanoTime() - started) / 1_000_000
    val response = withTimeoutOrNull(remaining) {
        send(listOf("auth", "oauth", "token"), null, "POST", body = payload, limit = GitboyDeviceFlow.responseLimit)
    } ?: throw java.net.SocketTimeoutException("Token exchange timed out.")
    if (response.status == 400) {
        when (response.json().obj().text("error")) {
            "invalid_grant" -> throw GitboyOAuthError.InvalidGrant()
            "invalid_scope" -> throw GitboyOAuthError.InvalidScope()
            else -> throw GitboyOAuthError.InvalidRequest()
        }
    }
    if (response.status != 200) throw response.copy(body = "{}").error(host.kind)
    return response.credential(host, source).also {
        if (it.refreshToken == null) throw ForgeError.InvalidResponse()
    }
}

internal object GitboyPKCE {
    private val generator = SecureRandom()
    private val encoder = Base64.getUrlEncoder().withoutPadding()

    fun random(): String = encoder.encodeToString(ByteArray(32).also(generator::nextBytes))

    fun challenge(verifier: String): String =
        encoder.encodeToString(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray()))
}

sealed interface GitboySignIn {
    class Device(val code: GitboyDeviceCode) : GitboySignIn

    /** Retain this object until the browser returns the private-scheme URL. */
    class Browser internal constructor(
        val approvalURL: String, val userCode: String, val expiresIn: Int,
        private val http: ForgeHttp, private val redirectURI: String, private val state: String, verifier: String,
    ) : GitboySignIn {
        private val verifier = AtomicReference<String?>(verifier)

        suspend fun complete(callback: String): ForgeCredential {
            if (!callback.startsWith("$redirectURI?") || '#' in callback) throw GitboyOAuthError.InvalidCallback()
            val fields = callback.substringAfter('?').split('&')
            if (fields.size != 2 || "state=$state" !in fields) throw GitboyOAuthError.InvalidCallback()
            val result = fields.firstOrNull { it != "state=$state" } ?: throw GitboyOAuthError.InvalidCallback()
            if (result == "error=access_denied") {
                verifier.getAndSet(null) ?: throw GitboyOAuthError.InvalidCallback()
                throw GitboyOAuthError.AccessDenied()
            }
            if (!result.matches(Regex("code=[a-zA-Z0-9._~-]{1,200}"))) throw GitboyOAuthError.InvalidCallback()
            val secret = verifier.getAndSet(null) ?: throw GitboyOAuthError.InvalidCallback()
            return http.exchange(mapOf(
                "grant_type" to "authorization_code", "code" to result.substringAfter('='),
                "redirect_uri" to redirectURI, "code_verifier" to secret,
            ), ForgeCredential.Source.authorizationCode)
        }
    }
}

suspend fun GitboyDeviceFlow.startSignIn(redirectURI: String): GitboySignIn {
    val scheme = Regex("""[a-z][a-z0-9-]*(\.[a-z0-9-]+)+:/(?!/)[a-zA-Z0-9._~/-]*""")
    if (redirectURI.length > 512 || !scheme.matches(redirectURI) || redirectURI.split('/').any { it == "." || it == ".." }) {
        throw GitboyOAuthError.InvalidRedirect()
    }
    val state = GitboyPKCE.random()
    val verifier = GitboyPKCE.random()
    val payload = buildJsonObject {
        put("client_name", clientName)
        putJsonArray("scopes") { scopes.forEach { add(it) } }
        put("state", state)
        put("redirect_uri", redirectURI)
        put("code_challenge_method", "S256")
        put("code_challenge", GitboyPKCE.challenge(verifier))
    }
    val response = http.send(listOf("auth", "oauth", "authorize"), null, "POST", body = payload,
        limit = GitboyDeviceFlow.responseLimit)
    if (response.status == 404 || response.status == 405) return GitboySignIn.Device(requestCode(renewable = true))
    if (response.status != 200) throw response.copy(body = "{}").error(http.host.kind)
    val page = response.json().obj()
    fun url(key: String): String {
        val text = page.text(key) ?: throw GitboySignInError.NotGitboyServer()
        if (!text.isPlainAbsoluteURL() || text.toHttpUrlOrNull()?.sameOrigin(http.host.webBase) != true) {
            throw GitboySignInError.ApprovalPageElsewhere()
        }
        return text
    }
    url("verification_uri")
    return GitboySignIn.Browser(
        url("verification_uri_complete"),
        page.text("user_code")?.takeIf { it.isNotBlank() } ?: throw GitboySignInError.NotGitboyServer(),
        page.int("expires_in")?.takeIf { it > 0 } ?: throw GitboySignInError.NotGitboyServer(),
        http, redirectURI, state, verifier,
    )
}
