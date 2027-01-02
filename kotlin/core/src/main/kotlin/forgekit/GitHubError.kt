package forgekit

import java.io.IOException
import java.time.Duration
import java.time.Instant
import kotlin.math.ceil
import kotlin.math.max

/** What went wrong on GitHub's Git data and contents endpoints, in words a person can act on. */
sealed class GitHubError(message: String) : IOException(message) {
    /** Carries the failing request: a bare 404 on a `repos/…` path is usually token scope. */
    class Http(val status: Int, val msg: String, val method: String, val path: String?) :
        GitHubError(describe(status, msg, method, path))

    /** 409/422 sha mismatch on a contents PUT — the file changed remotely. */
    class ShaConflict(val path: String) : GitHubError("$path changed on GitHub while editing.")

    /** Primary or secondary/abuse limit; the latter carries `retry-after`. */
    class RateLimited(val resetAt: Instant?, val retryAfter: Double?) : GitHubError(rateLimitMessage(resetAt, retryAfter))

    object NotAuthenticated : GitHubError("Not signed in to GitHub.")
    object InvalidResponse : GitHubError("Unexpected response from GitHub.")
    object TreeTruncated : GitHubError("Repository tree too large to enumerate.")

    val isShaConflict: Boolean get() = this is ShaConflict

    /**
     * GitHub refused the repository itself: its 404 for a private repo the token
     * can't see, or a 403 on a write. A GitHub App sign-in gets this for any
     * repo left out of the installation.
     */
    val isRepoAccessDenied: Boolean
        get() = this is Http && repoSlug(path) != null &&
            (status == 404 || (status == 403 && (method == "PUT" || method == "DELETE")))

    companion object {
        private fun wait(seconds: Int) = if (seconds >= 120) "${seconds / 60} minutes" else "${max(seconds, 1)} seconds"

        private fun rateLimitMessage(resetAt: Instant?, retryAfter: Double?): String {
            if (retryAfter != null) {
                return "GitHub is throttling requests (secondary rate limit) — retry in ${wait(ceil(retryAfter).toInt())}."
            }
            if (resetAt != null) {
                // Whole seconds rounded up: a reset 600 s away reads "10 minutes", never "9".
                val millis = Duration.between(Instant.now(), resetAt).toMillis()
                if (millis > 0) return "GitHub rate limit reached — try again in about ${wait(ceil(millis / 1000.0).toInt())}."
            }
            return "GitHub rate limit reached — try again shortly."
        }

        internal fun describe(status: Int, message: String, method: String, path: String?): String {
            val generic = "GitHub API error $status: $message"
            if (status == 401) {
                return "Your GitHub token has expired or been revoked. Sign out in Settings, then sign in again with a new token."
            }
            val slug = repoSlug(path) ?: return generic
            return when {
                status == 404 ->
                    "GitHub can't see $slug. It answers \"not found\" for private repositories a token isn't allowed to read, " +
                        "so this is usually token access rather than a missing repository. A fine-grained token must list " +
                        "$slug under Repository access, with Contents: Read and write and Metadata: Read."
                status == 403 && (method == "PUT" || method == "DELETE") ->
                    "Your GitHub token can't write to $slug. It needs Contents: Read and write on that repository. " +
                        "Fix the token on GitHub, then retry from Settings."
                else -> generic
            }
        }

        /** `repos/<owner>/<name>/…` → `<owner>/<name>`; null for user/auth paths. */
        fun repoSlug(path: String?): String? {
            if (path == null) return null
            val parts = path.substringBefore("?").split("/").filter { it.isNotEmpty() }
            if (parts.size < 3 || parts[0] != "repos") return null
            return "${parts[1]}/${parts[2]}"
        }
    }
}
