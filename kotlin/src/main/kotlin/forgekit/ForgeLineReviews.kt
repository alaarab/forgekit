package forgekit

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

enum class ForgeReviewVerdict { approve, requestChanges, comment }

@Serializable
enum class ForgeDiffSide { left, right }

/** One-based diff coordinates. Omit startLine for a single line. */
data class ForgeLineComment(
    val path: String, val side: ForgeDiffSide, val line: Int, val body: String,
    val startLine: Int? = null, val startSide: ForgeDiffSide? = null,
)

@Serializable
data class ForgeReviewComment(val id: String, val author: String?, val body: String)

@Serializable
data class ForgeReviewThread(
    val id: String, val path: String, val side: ForgeDiffSide, val line: Int?,
    val startLine: Int?, val startSide: ForgeDiffSide?, val isOutdated: Boolean, val isResolved: Boolean,
    val root: ForgeReviewComment, val replies: List<ForgeReviewComment>,
) {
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
        if (comment.line <= 0 || (comment.startLine == null && comment.startSide != null))
            throw ForgeError.Validation("Invalid review line.")
        buildJsonObject {
            put("path", comment.path)
            put("line", comment.line)
            put("body", comment.body)
            put("side", comment.side.name.uppercase())
            comment.startLine?.let { start ->
                if (start !in 1 until comment.line) throw ForgeError.Validation("Invalid review range.")
                put("start_line", start)
                put("start_side", (comment.startSide ?: comment.side).name.uppercase())
            }
        }
    }))
}
