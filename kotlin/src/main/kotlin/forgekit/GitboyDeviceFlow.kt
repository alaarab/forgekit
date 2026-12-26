package forgekit

import kotlinx.coroutines.delay
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

@Serializable
data class GitboyDeviceCode(
    @SerialName("device_code") val deviceCode: String,
    @SerialName("user_code") val userCode: String,
    @SerialName("verification_uri") val verificationURI: String,
    @SerialName("verification_uri_complete") val verificationURIComplete: String? = null,
    @SerialName("expires_in") val expiresIn: Int,
    val interval: Int = 5,
) {
    override fun toString(): String = "GitboyDeviceCode(expiresIn=$expiresIn, interval=$interval)"
}

class GitboyDeviceFlow internal constructor(
    private val http: ForgeHttp,
    val clientName: String,
    val scopes: List<String>,
) {
    constructor(host: ForgeHost, clientName: String, scopes: List<String> = defaultScopes) :
        this(ForgeHttp(host), clientName, scopes.toList())

    init {
        require(http.host.kind == ForgeKind.gitboy) { "Device flow requires a gitboy host." }
    }

    @Serializable
    sealed interface PollState {
        @Serializable @SerialName("authorized") data class Authorized(val credential: ForgeCredential) : PollState
        @Serializable @SerialName("pending") data object Pending : PollState
        @Serializable @SerialName("slowDown") data class SlowDown(val interval: Int) : PollState
        @Serializable @SerialName("expired") data object Expired : PollState
        @Serializable @SerialName("denied") data object Denied : PollState
    }

    suspend fun requestCode(): GitboyDeviceCode {
        val payload = buildJsonObject {
            put("client_name", clientName)
            putJsonArray("scopes") { scopes.forEach { add(it) } }
        }
        val response = http.send(listOf("auth", "device", "code"), null, "POST", body = payload, limit = responseLimit)
        if (response.status in listOf(404, 405)) throw GitboySignInError.NotGitboyServer()
        if (response.status !in 200..299) throw response.error(http.host.kind)
        val code = try {
            forgeJson.decodeFromString<GitboyDeviceCode>(response.body)
        } catch (_: IllegalArgumentException) {
            throw GitboySignInError.NotGitboyServer()
        }
        if (code.deviceCode.isBlank() || code.userCode.isBlank()) throw GitboySignInError.NotGitboyServer()
        for (page in listOfNotNull(code.verificationURI, code.verificationURIComplete)) {
            val url = page.toHttpUrlOrNull()
            if (url == null || !url.sameOrigin(http.host.webBase) || !page.isPlainAbsoluteURL()) {
                throw GitboySignInError.ApprovalPageElsewhere()
            }
        }
        return code
    }

    suspend fun poll(deviceCode: String, currentInterval: Int? = null): PollState {
        val payload = buildJsonObject {
            put("device_code", deviceCode)
            put("grant_type", "urn:ietf:params:oauth:grant-type:device_code")
        }
        val response = http.send(listOf("auth", "device", "token"), null, "POST", body = payload, limit = responseLimit)
        return when (response.status) {
            in 200..299 -> {
                val row = response.json().obj()
                val token = row.text("access_token")?.takeIf { it.isNotBlank() && it.none { c -> c.isWhitespace() || c.isISOControl() } }
                    ?: throw ForgeError.InvalidResponse()
                PollState.Authorized(ForgeCredential(
                    http.host, token, row.obj("user")?.let { mapUser(it, http.host) },
                    row.text("scope").orEmpty().split(' ').filter(String::isNotEmpty),
                    row.text("expires_at").instant()?.toString(), ForgeCredential.Source.deviceFlow,
                ))
            }
            400 -> {
                val row = response.json().obj()
                val code = row.text("code")
                when (code ?: row.text("error")) {
                    "authorization_pending" -> PollState.Pending
                    "slow_down" -> PollState.SlowDown(row.int("interval") ?: currentInterval?.coerceIn(0, Int.MAX_VALUE - 5)?.plus(5) ?: 5)
                    "expired_token", "invalid_grant" -> PollState.Expired
                    "access_denied" -> PollState.Denied
                    else -> {
                        if (code == null) throw ForgeError.InvalidResponse()
                        throw response.error(http.host.kind)
                    }
                }
            }
            else -> throw response.error(http.host.kind)
        }
    }

    suspend fun waitForAuthorization(code: GitboyDeviceCode): PollState {
        val started = System.nanoTime()
        val duration = code.expiresIn.coerceAtLeast(0) * 1_000_000_000L
        var interval = code.interval.coerceAtLeast(1)
        while (true) {
            val wait = interval * 1_000L
            val remaining = (duration - (System.nanoTime() - started)) / 1_000_000L
            if (remaining <= 0) return PollState.Expired
            delay(minOf(remaining, wait))
            if (remaining <= wait || System.nanoTime() - started >= duration) return PollState.Expired
            when (val state = poll(code.deviceCode, interval)) {
                PollState.Pending -> continue
                is PollState.SlowDown -> interval = state.interval.coerceAtLeast(1)
                else -> return state
            }
        }
    }

    companion object {
        val defaultScopes = listOf("read:user", "read:repo", "write:repo", "read:issue", "write:issue")
        private const val responseLimit = 64L * 1024
    }
}
