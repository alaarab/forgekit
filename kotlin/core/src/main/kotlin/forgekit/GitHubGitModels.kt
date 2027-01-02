package forgekit

import java.security.MessageDigest
import java.util.Base64
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

@Serializable
data class GitHubUser(
    val login: String,
    val name: String? = null,
    @SerialName("avatar_url") val avatarUrl: String? = null,
)

@Serializable
data class GitHubRepo(
    val id: Long,
    @SerialName("full_name") val fullName: String,
    val name: String,
    val owner: Owner,
    @SerialName("private") val isPrivate: Boolean = false,
    @SerialName("default_branch") val defaultBranch: String = "main",
    @SerialName("pushed_at") val pushedAt: String? = null,
    val permissions: Permissions? = null,
) {
    @Serializable data class Owner(val login: String)
    @Serializable data class Permissions(val push: Boolean = false)
}

/**
 * One installation of a GitHub App: the account it's installed on and
 * whether it covers all of that account's repos or a chosen few.
 */
@Serializable
data class GitHubInstallation(
    val id: Long,
    val account: Account,
    /** "all" or "selected". */
    @SerialName("repository_selection") val repositorySelection: String,
    /** The installation's settings page, where the user adds or removes repos. */
    @SerialName("html_url") val htmlUrl: String,
) {
    /** [type] is "User" or "Organization". */
    @Serializable data class Account(val login: String, val type: String? = null)
}

@Serializable
internal data class GitHubInstallationsPage(
    @SerialName("total_count") val totalCount: Int = 0,
    val installations: List<GitHubInstallation>,
)

@Serializable
internal data class GitHubInstallationReposPage(
    @SerialName("total_count") val totalCount: Int = 0,
    val repositories: List<GitHubRepo>,
)

@Serializable
data class GitRef(val `object`: Obj) {
    @Serializable data class Obj(val sha: String)
}

@Serializable
data class GitTree(val sha: String, val truncated: Boolean = false, val tree: List<Entry>) {
    @Serializable
    data class Entry(val path: String, val type: String, val sha: String? = null, val size: Int? = null)
}

@Serializable
data class GitBlob(val sha: String, val content: String? = null, val encoding: String) {
    val decoded: ByteArray?
        get() {
            if (encoding != "base64" || content == null) return null
            return try {
                Base64.getMimeDecoder().decode(content)
            } catch (_: IllegalArgumentException) {
                null
            }
        }

    companion object {
        /**
         * Git's content identity for a file: `sha1("blob <byteCount>\0" + bytes)`,
         * the same value the Contents API returns as a file's `sha`. Lets a
         * caller see that the bytes it is about to write are already there.
         */
        fun sha(text: String): String = sha(text.toByteArray(Charsets.UTF_8))

        fun sha(data: ByteArray): String = sha(data, matching = null)

        /** In the hash [matching] uses: SHA-256 for a 64-digit identity, otherwise SHA-1. */
        fun sha(data: ByteArray, matching: String?): String {
            val md = MessageDigest.getInstance(if (matching?.length == 64) "SHA-256" else "SHA-1")
            md.update("blob ${data.size}\u0000".toByteArray(Charsets.UTF_8))
            md.update(data)
            return md.digest().joinToString("") { "%02x".format(it.toInt() and 0xFF) }
        }
    }
}

@Serializable
data class ContentsPutResponse(val content: ContentInfo? = null, val commit: CommitInfo) {
    @Serializable data class ContentInfo(val sha: String, val path: String)
    @Serializable data class CommitInfo(val sha: String)
}

@Serializable
data class DeviceCodeResponse(
    @SerialName("device_code") val deviceCode: String,
    @SerialName("user_code") val userCode: String,
    @SerialName("verification_uri") val verificationUri: String,
    @SerialName("expires_in") val expiresIn: Int,
    val interval: Int,
) {
    /** Without the codes: whoever has the device code gets the sign-in. */
    override fun toString() = "DeviceCodeResponse($verificationUri)"
}
