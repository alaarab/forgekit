package forgekit

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

enum class ForgeReviewVerdict { approve, requestChanges, comment }

@Serializable
enum class ForgeDiffSide { left, right }

class ForgeSubmissionUncertain(cause: Throwable? = null) :
    java.io.IOException("This change may have been sent. Check before sending again.", cause)

/** Kept separate from the released ForgeCapabilities constructor and copy methods. */
val Forge.supportsLineComments: Boolean
    get() = this is ForgeClient && host.kind == ForgeKind.github

/** One-based coordinates in the displayed diff. Context lines can carry both numbers. */
@Serializable
class ForgeReviewPosition internal constructor(
    val headSHA: String?,
    val oldPath: String? = null, val newPath: String? = null,
    val oldLine: Int? = null, val newLine: Int? = null,
    val baseSHA: String? = null, val startSHA: String? = null,
) {
    constructor(
        diff: ForgePullDiff,
        oldPath: String? = null, newPath: String? = null,
        oldLine: Int? = null, newLine: Int? = null,
        baseSHA: String? = null, startSHA: String? = null,
    ) : this(diff.headSHA, oldPath, newPath, oldLine, newLine, baseSHA, startSHA)
}

data class ForgeLineComment(
    val position: ForgeReviewPosition, val body: String,
    val oldStartLine: Int? = null, val newStartLine: Int? = null,
)

@Serializable
data class ForgeReviewComment(val id: String, val author: String?, val body: String)

@Serializable
data class ForgeReviewThread(
    val id: String, val position: ForgeReviewPosition, val side: ForgeDiffSide,
    val startLine: Int?, val startSide: ForgeDiffSide?, val isOutdated: Boolean, val isResolved: Boolean,
    val root: ForgeReviewComment, val replies: List<ForgeReviewComment>,
) {
    val path get() = position.newPath ?: position.oldPath
    val line get() = if (side == ForgeDiffSide.left) position.oldLine else position.newLine
    val author get() = root.author
    val body get() = root.body
}

internal fun lineReviewPayload(
    verdict: ForgeReviewVerdict, body: String, comments: List<ForgeLineComment>, sha: String,
) = buildJsonObject {
    put("event", when (verdict) {
        ForgeReviewVerdict.approve -> "APPROVE"
        ForgeReviewVerdict.requestChanges -> "REQUEST_CHANGES"
        ForgeReviewVerdict.comment -> "COMMENT"
    })
    put("body", body)
    put("commit_id", sha)
    put("comments", JsonArray(comments.map { comment ->
        val p = comment.position
        val first = comments.first().position
        val path = p.newPath ?: p.oldPath
        val line = p.newLine ?: p.oldLine
        if (p.headSHA != sha || p.baseSHA != first.baseSHA || p.startSHA != first.startSHA ||
            path.isNullOrEmpty() || line == null ||
            listOfNotNull(p.oldLine, p.newLine, comment.oldStartLine, comment.newStartLine).any { it <= 0 }
        ) throw ForgeError.Validation("Invalid review line or mixed revisions.")
        buildJsonObject {
            put("path", path)
            put("line", line)
            put("body", comment.body)
            put("side", if (p.newLine == null) "LEFT" else "RIGHT")
            (comment.newStartLine ?: comment.oldStartLine)?.let { start ->
                if (start >= line) throw ForgeError.Validation("Invalid review range.")
                put("start_line", start)
                put("start_side", if (comment.newStartLine == null) "LEFT" else "RIGHT")
            }
        }
    }))
}
