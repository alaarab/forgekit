package forgekit

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

private fun invalid(): Nothing = throw ForgeError.InvalidResponse()
private fun JsonObject.required(key: String) = obj(key) ?: invalid()
private fun JsonObject.nodes() = (get("nodes") as? JsonArray)?.map { it.obj() } ?: invalid()

private fun JsonObject.nextCursor(): String? {
    val info = required("pageInfo")
    if (!(info.flag("hasNextPage") ?: invalid())) return null
    return info.nonEmpty("endCursor") ?: invalid()
}

private fun side(value: String?) = when (value) {
    "LEFT" -> ForgeDiffSide.left
    "RIGHT" -> ForgeDiffSide.right
    else -> invalid()
}

private const val fields = "nodes { id author { login } body } pageInfo { hasNextPage endCursor }"

internal class GitHubLineReviews(private val send: suspend (JsonObject) -> JsonObject) {
    private suspend fun graphQL(query: String, variables: JsonObject): JsonObject {
        val response = send(buildJsonObject {
            put("query", query)
            put("variables", variables)
        })
        response["errors"]?.let {
            val errors = it as? JsonArray ?: invalid()
            if (errors.isNotEmpty()) {
                throw ForgeError.Server(422, errors.first().obj().nonEmpty("message") ?: "Review request failed.")
            }
        }
        return response.required("data")
    }

    suspend fun threads(repo: ForgeRepo, number: Int, cursor: String?): ForgePage<ForgeReviewThread> {
        val data = graphQL("""
            query(${'$'}owner:String!, ${'$'}repo:String!, ${'$'}number:Int!, ${'$'}after:String) {
              repository(owner:${'$'}owner, name:${'$'}repo) { pullRequest(number:${'$'}number) {
                reviewThreads(first:50, after:${'$'}after) {
                  pageInfo { hasNextPage endCursor }
                  nodes {
                    id path diffSide startDiffSide line originalLine startLine originalStartLine isResolved isOutdated
                    comments(first:50) { $fields }
                  }
                }
              }}
            }
        """, buildJsonObject {
            put("owner", repo.owner)
            put("repo", repo.name)
            put("number", number)
            cursor?.let { put("after", it) }
        })
        val page = data.required("repository").required("pullRequest").required("reviewThreads")
        val next = page.nextCursor()
        if (next != null && next == cursor) invalid()
        return ForgePage(page.nodes().map { thread(it) }, next)
    }

    private suspend fun thread(node: JsonObject): ForgeReviewThread {
        val id = node.nonEmpty("id") ?: invalid()
        var page = node.required("comments")
        val seen = mutableSetOf<String>()
        val messages = mutableListOf<ForgeReviewComment>()
        do {
            for (row in page.nodes()) {
                messages += ForgeReviewComment(
                    row.nonEmpty("id") ?: invalid(), row.obj("author")?.text("login"), row.text("body") ?: invalid(),
                )
            }
            val after = page.nextCursor() ?: break
            if (!seen.add(after)) invalid()
            page = graphQL("""
                query(${'$'}id:ID!, ${'$'}after:String!) {
                  node(id:${'$'}id) { ... on PullRequestReviewThread {
                    comments(first:100, after:${'$'}after) { $fields }
                  }}
                }
            """, buildJsonObject {
                put("id", id)
                put("after", after)
            }).required("node").required("comments")
        } while (true)
        return ForgeReviewThread(
            id, node.text("path") ?: invalid(), side(node.text("diffSide")),
            node.int("line") ?: node.int("originalLine"), node.int("startLine") ?: node.int("originalStartLine"),
            node.text("startDiffSide")?.let(::side), node.flag("isOutdated") ?: invalid(),
            node.flag("isResolved") ?: invalid(), messages.firstOrNull() ?: invalid(), messages.drop(1),
        )
    }

    suspend fun reply(id: String, body: String) {
        val data = graphQL("""
            mutation(${'$'}id:ID!, ${'$'}body:String!) {
              addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:${'$'}id, body:${'$'}body}) { comment { id } }
            }
        """, buildJsonObject {
            put("id", id)
            put("body", body)
        })
        data.required("addPullRequestReviewThreadReply").required("comment").nonEmpty("id") ?: invalid()
    }

    suspend fun setResolved(id: String, resolved: Boolean) {
        val action = if (resolved) "resolveReviewThread" else "unresolveReviewThread"
        val data = graphQL("""
            mutation(${'$'}id:ID!) { $action(input:{threadId:${'$'}id}) { thread { id isResolved } } }
        """, buildJsonObject { put("id", id) })
        val thread = data.required(action).required("thread")
        if (thread.text("id") != id || thread.flag("isResolved") != resolved) invalid()
    }
}
