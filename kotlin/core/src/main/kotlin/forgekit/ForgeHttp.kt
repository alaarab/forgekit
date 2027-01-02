package forgekit

import java.time.Instant
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull
import okhttp3.Call
import okhttp3.Callback
import okhttp3.Headers
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okio.BufferedSink
import java.io.IOException

internal val forgeJson = Json { ignoreUnknownKeys = true; encodeDefaults = true }

internal fun segment(value: String): String {
    if (value.isBlank() || value == "." || value == ".." || value.any(Char::isISOControl)) {
        throw ForgeError.Validation("Invalid forge path segment.")
    }
    return value
}

internal fun HttpUrl.sameOrigin(other: HttpUrl): Boolean =
    scheme == other.scheme && host == other.host && port == other.port &&
        username.isEmpty() && password.isEmpty() && '@' !in toString().substringAfter("://").substringBefore('/')

internal fun String?.instant(): Instant? = this?.let { runCatching { Instant.parse(it) }.getOrNull() }

internal class ForgeHttp(val host: ForgeHost, client: OkHttpClient = defaultClient) {
    private val http = client.newBuilder().followRedirects(false).followSslRedirects(false).build()

    private val oneShotClient = http.newBuilder().retryOnConnectionFailure(false)
        .callTimeout(grantTimeoutMillis, java.util.concurrent.TimeUnit.MILLISECONDS).build()

    suspend fun send(
        path: List<String>, token: String?, method: String = "GET", query: Map<String, String?> = emptyMap(),
        body: JsonObject? = null, accept: String = "application/json", limit: Long = 16L * 1024 * 1024,
        signedLog: Boolean = false, reviewWrite: Boolean = false,
    ): ForgeResponse {
        val url = host.apiBase.newBuilder().apply {
            path.forEach { addPathSegment(segment(it)) }
            query.forEach { (name, value) -> if (value != null) addQueryParameter(name, value) }
        }.build()
        val grant = path == listOf("auth", "oauth", "token")
        var request = Request.Builder().url(url).header("Accept", accept).apply {
            if (host.kind == ForgeKind.github) header("X-GitHub-Api-Version", "2022-11-28")
            if (token != null) header("Authorization", "Bearer $token")
            val payload = body?.toString() ?: ""
            val requestBody = when (method) {
                "POST", "PATCH", "PUT" -> payload.toRequestBody(jsonMediaType)
                else -> null
            }
            method(method, if ((grant || reviewWrite) && requestBody != null) OneShotBody(requestBody, grant) else requestBody)
        }.build()
        var signedDownload = false
        repeat(6) {
            val response = execute(request, limit)
            if (response.status !in redirects) return response
            val location = response.headers["Location"]?.trim() ?: throw ForgeError.RedirectRejected()
            val target = request.url.resolve(location) ?: throw ForgeError.RedirectRejected()
            if (!signedDownload && method == "GET" && target.sameOrigin(host.apiBase)) {
                request = request.newBuilder().url(target).build()
            } else {
                val blob = if (signedDownload) target else location.takeIf(String::isPlainAbsoluteURL)?.toHttpUrlOrNull()
                if (!signedLog || host.kind != ForgeKind.github || blob == null || !blob.isHttps ||
                    !blob.toString().isPlainAbsoluteURL() || '@' in location.substringBefore('?').substringAfter("://").substringBefore('/')
                ) throw ForgeError.RedirectRejected()
                signedDownload = true
                request = Request.Builder().url(blob).header("Accept", "application/octet-stream").build()
            }
        }
        throw ForgeError.RedirectRejected()
    }

    private suspend fun execute(request: Request, limit: Long): ForgeResponse =
        suspendCancellableCoroutine { continuation ->
            val oneShot = request.body as? OneShotBody
            val call = (if (oneShot == null) http else oneShotClient).newCall(request)
            continuation.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    continuation.resumeWithException(if (oneShot?.grant == true && !oneShot.sent) GrantNotSent(e) else e)
                }

                override fun onResponse(call: Call, response: Response) {
                    val result = runCatching {
                        response.use {
                            val source = it.body.source()
                            if (source.request(limit + 1)) throw ForgeError.ResponseTooLarge()
                            ForgeResponse(it.code, it.headers, source.readUtf8(), it.request.url)
                        }
                    }
                    continuation.resumeWith(result)
                }
            })
        }

    companion object {
        const val grantTimeoutMillis = 20_000L
        private val defaultClient = OkHttpClient()
        private val jsonMediaType = "application/json".toMediaType()
        private val redirects = setOf(301, 302, 303, 307, 308)
    }
}

private val scopeName = Regex("[A-Za-z0-9_]+:[A-Za-z0-9_]+")

internal class GrantNotSent(cause: IOException) : IOException("Could not connect to renew the grant.", cause)

private class OneShotBody(private val body: RequestBody, val grant: Boolean) : RequestBody() {
    @Volatile var sent = false
        private set
    override fun isOneShot() = true
    override fun contentType() = body.contentType()
    override fun contentLength() = body.contentLength()
    @Synchronized
    override fun writeTo(sink: BufferedSink) {
        if (sent) throw IOException("Cannot resend a one-shot body.")
        sent = true
        body.writeTo(sink)
    }
}

internal data class ForgeResponse(val status: Int, val headers: Headers, val body: String, val url: HttpUrl) {
    override fun toString(): String = "ForgeResponse(status=$status)"

    fun json(): JsonElement = try {
        forgeJson.parseToJsonElement(body)
    } catch (_: SerializationException) {
        throw ForgeError.InvalidResponse()
    }

    fun error(kind: ForgeKind, runnerEndpoint: Boolean = false, notifications: Boolean = false): ForgeError {
        val row = (try { json() } catch (_: ForgeError.InvalidResponse) { null }) as? JsonObject
        val code = row?.text("code")
        val message = row?.text("error_description")?.trim()?.takeIf(String::isNotEmpty)
            ?: row?.text("error")?.trim()?.takeIf(String::isNotEmpty)
            ?: row?.text("message")?.trim()?.takeIf(String::isNotEmpty)
        val retryAfter = headers["Retry-After"]?.toLongOrNull()?.takeIf { it >= 0 }
        val reset = headers["X-RateLimit-Reset"]?.toLongOrNull()
        val rateLimited = status == 429 || (status == 403 && kind == ForgeKind.github &&
            (headers["X-RateLimit-Remaining"] == "0" || retryAfter != null))
        if (rateLimited) {
            val until = runCatching {
                retryAfter?.let { Instant.now().plusSeconds(it) } ?: reset?.let(Instant::ofEpochSecond)
            }.getOrNull()
            return ForgeError.RateLimited(until, code)
        }
        if (status == 403 && kind == ForgeKind.github && notifications) {
            val accepted = scopes("X-Accepted-OAuth-Scopes")
            val granted = scopes("X-OAuth-Scopes")
            if ("repo" !in granted && accepted.intersect(granted).isEmpty()) {
                listOf("notifications", "repo").firstOrNull { it in accepted }?.let {
                    return ForgeError.MissingScope(it, code)
                }
            }
        }
        if (kind == ForgeKind.github && runnerEndpoint && status in listOf(403, 404)) {
            return ForgeError.Unauthorized("You need admin access to see this repository's runners.", code)
        }
        if (status == 403 && kind == ForgeKind.gitboy && (code == null || code == "token_scope_required")) {
            val required = row?.text("required_scope")?.trim()?.takeIf(String::isNotEmpty)
            val legacy = message?.takeIf { it.startsWith("Token requires ") }
                ?.removePrefix("Token requires ")?.trim()?.takeIf(String::isNotEmpty)
            if (code == "token_scope_required" || required != null || legacy != null) {
                val name = required ?: legacy?.takeIf(scopeName::matches).orEmpty()
                return ForgeError.MissingScope(name, code)
            }
        }
        return when (status) {
            401 -> ForgeError.Unauthorized(message ?: "The server rejected this token.", code)
            403 -> ForgeError.Unauthorized(message ?: "The server rejected this request.", code)
            404 -> ForgeError.NotFound(code)
            409 -> ForgeError.Conflict(message ?: "The request conflicts with the current state.", code)
            else -> ForgeError.Server(status, message ?: "The forge request failed.", code)
        }
    }

    private fun scopes(header: String): Set<String> = headers[header].orEmpty().split(',').map(String::trim).toSet()

    fun nextPage(): String? = headers["Link"].orEmpty().split(',').firstNotNullOfOrNull { link ->
        val parts = link.trim().split(';').map(String::trim)
        val target = parts.first().takeIf { it.startsWith('<') && it.endsWith('>') }
            ?.let { url.resolve(it.drop(1).dropLast(1)) }
        if ("rel=\"next\"" !in parts || target == null || !target.sameOrigin(url) ||
            target.encodedPath != url.encodedPath
        ) return@firstNotNullOfOrNull null
        target.queryParameter("page")?.toIntOrNull()?.takeIf { it > (url.queryParameter("page")?.toIntOrNull() ?: 1) }
            ?.toString()
    }
}

internal fun JsonElement.obj(): JsonObject = this as? JsonObject ?: throw ForgeError.InvalidResponse()
internal fun JsonObject.obj(key: String): JsonObject? = get(key) as? JsonObject
internal fun JsonObject.text(key: String): String? = (get(key) as? JsonPrimitive)?.takeIf { it.isString }?.content
internal fun JsonObject.id(key: String): String? = (get(key) as? JsonPrimitive)
    ?.takeIf { it.isString || it.longOrNull != null }?.contentOrNull?.takeIf(String::isNotBlank)
internal fun JsonObject.flag(key: String): Boolean? = (get(key) as? JsonPrimitive)?.booleanOrNull
internal fun JsonObject.int(key: String): Int? = (get(key) as? JsonPrimitive)?.intOrNull
internal fun JsonObject.long(key: String): Long? = (get(key) as? JsonPrimitive)?.longOrNull
internal fun JsonObject.double(key: String): Double? = (get(key) as? JsonPrimitive)?.doubleOrNull?.takeIf(Double::isFinite)
internal fun JsonObject.rows(key: String): List<JsonObject> = (get(key) as? JsonArray).orEmpty().filterIsInstance<JsonObject>()
internal fun JsonObject.strings(key: String): List<String> =
    (get(key) as? JsonArray).orEmpty().filterIsInstance<JsonPrimitive>().filter { it.isString }.map { it.content }

internal fun JsonElement.rows(key: String = "items"): List<JsonObject> {
    val array = when (this) {
        is JsonArray -> this
        is JsonObject -> get(key) as? JsonArray
        else -> null
    }
    return (array ?: throw ForgeError.InvalidResponse()).filterIsInstance<JsonObject>()
}

internal fun String.isPlainAbsoluteURL(): Boolean =
    (startsWith("https://", ignoreCase = true) || startsWith("http://", ignoreCase = true)) &&
        none { it == '\\' || it.isWhitespace() || it.isISOControl() } &&
        '@' !in substringAfter("://").takeWhile { it !in "/?#" }

internal fun mapUser(row: JsonObject, host: ForgeHost): ForgeUser {
    val gitboy = host.kind == ForgeKind.gitboy
    val login = row.text(if (gitboy) "username" else "login") ?: throw ForgeError.InvalidResponse()
    val avatar = if (gitboy && login.isNotBlank() && login !in listOf(".", "..")) {
        host.apiBase.newBuilder().addPathSegments("users").addPathSegment(login).addPathSegment("avatar").build().toString()
    } else row.text("avatar_url")
    return ForgeUser(login, row.text(if (gitboy) "display_name" else "name"), avatar)
}
