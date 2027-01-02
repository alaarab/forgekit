package forgekit

import java.util.Base64
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.jsonObject
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

class GitLabTest {
    private val blob = "a".repeat(40)

    private fun MockWebServer.http() = OkHttpClient.Builder().addInterceptor { chain ->
        val request = chain.request()
        val target = url("/").newBuilder().encodedPath(request.url.encodedPath).encodedQuery(request.url.encodedQuery).build()
        chain.proceed(request.newBuilder().url(target).build())
    }.build()

    private fun MockWebServer.files(address: String = "https://gitlab.example.org/code", limit: Int = 1_048_576) =
        GitLabFiles(address.toHttpUrl(), http(), maximumBytes = { limit }) { "fixture" }

    private fun reply(body: String = "{}", status: Int = 200, vararg headers: Pair<String, String>) =
        MockResponse().setResponseCode(status).setBody(body).apply { headers.forEach { (name, value) -> addHeader(name, value) } }

    private fun server(block: (MockWebServer) -> Unit) = MockWebServer().use { it.start(); block(it) }

    @Test fun projectAndFilePathsAreOneSegmentEach() = server { server ->
        val content = Base64.getEncoder().encodeToString("note".toByteArray())
        server.enqueue(reply("""{"blob_id":"$blob","encoding":"base64","content":"$content"}"""))
        val file = runBlocking { server.files().readFile("group/sub", "notes", "a/b + #%.md", "feature/one") }
        assertContentEquals("note".toByteArray(), file?.bytes)
        val request = server.takeRequest()
        assertEquals(listOf("code", "api", "v4", "projects", "group/sub/notes", "repository", "files", "a/b + #%.md"),
            request.requestUrl?.pathSegments)
        assertEquals("feature/one", request.requestUrl?.queryParameter("ref"))
        assertEquals("Bearer fixture", request.getHeader("Authorization"))
    }

    @Test fun aMissingFileIsNullAndAnUnsafePathIsNeverSent() = server { server ->
        server.enqueue(reply(status = 404))
        assertNull(runBlocking { server.files().readFile("group", "notes", "gone.md", "main") })
        for (path in listOf("../x", "/x", "a//b", "a\\b")) {
            assertIs<GitHubError.InvalidResponse>(
                runCatching { runBlocking { server.files().readFile("group", "notes", path, "main") } }.exceptionOrNull())
        }
        assertEquals(1, server.requestCount)
    }

    @Test fun treeFollowsPagesAndRefusesOneThatMoved() = server { server ->
        server.enqueue(reply("""[{"id":"1","type":"blob","path":"a"}]""", headers = arrayOf("X-Next-Page" to "2")))
        server.enqueue(reply("""[{"id":"2","type":"blob","path":"b"}]""", headers = arrayOf("X-Next-Page" to "")))
        assertEquals(listOf("a", "b"), runBlocking { server.files().tree("group", "notes", "tip") }.tree.map { it.path })
        server.enqueue(reply("""[{"id":"1","type":"blob","path":"a"}]""", headers = arrayOf("X-Next-Page" to "2")))
        server.enqueue(reply("""[{"id":"1","type":"blob","path":"a"}]""", headers = arrayOf("X-Next-Page" to "")))
        assertIs<GitHubError.InvalidResponse>(
            runCatching { runBlocking { server.files().tree("group", "notes", "tip") } }.exceptionOrNull())
    }

    @Test fun anArchivedProjectCannotBeWritten() = server { server ->
        fun project(archived: Boolean) = reply("""{"path_with_namespace":"group/sub/notes","default_branch":"main","archived":$archived,
            "permissions":{"project_access":null,"group_access":{"access_level":30}}}""")
        server.enqueue(project(false))
        server.enqueue(project(true))
        val open = runBlocking { server.files().repository("42") }
        assertEquals(GitRemoteRepository("group/sub", "notes", "main", canPush = true), open)
        assertFalse(runBlocking { server.files().repository("42") }.canPush)
    }

    @Test fun aWriteNamesTheCommitItReplaces() = server { server ->
        server.enqueue(reply("", headers = arrayOf("X-Gitlab-Blob-Id" to blob, "X-Gitlab-Last-Commit-Id" to "last")))
        server.enqueue(reply())
        val bytes = "new".toByteArray()
        val written = runBlocking { server.files().putFile("group", "notes", "a.md", "main", bytes, "Update", blob) }
        assertEquals(GitBlob.sha(bytes), written.content?.sha)
        assertEquals("HEAD", server.takeRequest().method)
        val put = server.takeRequest()
        assertEquals("PUT", put.method)
        assertEquals("last", gitHubJson.parseToJsonElement(put.body.readUtf8()).jsonObject.field("last_commit_id"))
    }

    @Test fun aFileThatChangedIsNeverOverwritten() = server { server ->
        server.enqueue(reply("", headers = arrayOf("X-Gitlab-Blob-Id" to "other", "X-Gitlab-Last-Commit-Id" to "last")))
        val write = { runBlocking { server.files().putFile("group", "notes", "a.md", "main", "new".toByteArray(), "Update", blob) } }
        assertIs<GitHubError.ShaConflict>(runCatching(write).exceptionOrNull())
        assertEquals(1, server.requestCount)
        // Moved between the look and the write: GitLab only says 400.
        server.enqueue(reply("", headers = arrayOf("X-Gitlab-Blob-Id" to blob, "X-Gitlab-Last-Commit-Id" to "last")))
        server.enqueue(reply("""{"message":"Commit failed"}""", 400))
        server.enqueue(reply("", headers = arrayOf("X-Gitlab-Blob-Id" to "other", "X-Gitlab-Last-Commit-Id" to "winner")))
        assertIs<GitHubError.ShaConflict>(runCatching(write).exceptionOrNull())
    }

    @Test fun aPausedWriteIsNotSent() = server { server ->
        server.enqueue(reply("", headers = arrayOf("X-Gitlab-Blob-Id" to blob, "X-Gitlab-Last-Commit-Id" to "last")))
        val gate = GitWriteGate().apply { paused = true }
        val error = runCatching {
            runBlocking(gate) { server.files().putFile("group", "notes", "a.md", "main", "new".toByteArray(), "Update", blob) }
        }.exceptionOrNull()
        assertIs<GitWriteGate.Paused>(error)
        assertEquals(1, server.requestCount)
    }

    @Test fun aLargeBlobStopsAtTheLimit() = server { server ->
        server.enqueue(reply("12345"))
        server.enqueue(reply("123456"))
        assertEquals(5, runBlocking { server.files(limit = 5).blob("group", "notes", blob) }.size)
        assertIs<GitFileTooLarge>(runCatching { runBlocking { server.files(limit = 5).blob("group", "notes", blob) } }.exceptionOrNull())
    }

    @Test fun onlyAnHttpsAddressGetsTheToken() {
        for (address in listOf("http://gitlab.example.org", "https://user:pass@gitlab.example.org", "https://gitlab.example.org/?a=b")) {
            assertIs<IllegalArgumentException>(runCatching { GitLabFiles(address.toHttpUrl()) { "fixture" } }.exceptionOrNull())
        }
    }

    @Test fun signInTakesOnlyItsOwnCallback() = server { server ->
        val signIn = GitLabSignIn("https://gitlab.example.org".toHttpUrl(), "client", "app://gitlab/callback", http = server.http())
        val state = signIn.authorizationURL.queryParameter("state")
        assertEquals("S256", signIn.authorizationURL.queryParameter("code_challenge_method"))
        assertTrue(signIn.matches("app://gitlab/callback?code=one&state=$state"))
        for (wrong in listOf("app://gitlab/callback?code=one&state=other", "app://gitlab/callback?code=one&code=two&state=$state",
            "app://gitlab/other?code=one&state=$state", "app://gitlab/callback?state=$state", "other://gitlab/callback?code=one&state=$state")) {
            assertFalse(signIn.matches(wrong), wrong)
        }
        server.enqueue(reply("""{"access_token":"a","refresh_token":"r","expires_in":7200}"""))
        assertEquals("r", runBlocking { signIn.authorize("app://gitlab/callback?code=one&state=$state") }.refreshToken)
        val form = server.takeRequest()
        assertEquals("/oauth/token", form.path)
        val body = form.body.readUtf8()
        assertTrue("grant_type=authorization_code" in body && "code_verifier=" in body && "client_secret" !in body)
        server.enqueue(reply("""{"access_token":"a2","refresh_token":"r2","expires_in":7200}"""))
        val renewed = runBlocking { signIn.refresh("r") }
        assertEquals("a2" to "r2", renewed.accessToken to renewed.refreshToken)
        assertTrue("refresh_token=r" in server.takeRequest().body.readUtf8())
    }

    private fun failure(block: suspend () -> Unit) = runCatching { runBlocking { block() } }.exceptionOrNull()

    @Test fun onlyARefusedRenewalEndsTheSignIn() = server { server ->
        val signIn = GitLabSignIn("https://gitlab.example.org".toHttpUrl(), "client", "app://gitlab/callback", http = server.http())
        for (refused in listOf(reply("""{"error":"invalid_grant"}""", 400), reply("", 401))) {
            server.enqueue(refused)
            assertIs<GitLabSignInRejected>(failure { signIn.refresh("old") })
        }
        server.enqueue(reply("", 429, "Retry-After" to "30"))
        assertEquals(30.0, assertIs<GitHubError.RateLimited>(failure { signIn.refresh("old") }).retryAfter)
        for (passing in listOf(reply("""{"error":"invalid_request"}""", 400), reply("<html>", 503))) {
            server.enqueue(passing)
            val error = assertIs<java.io.IOException>(failure { signIn.refresh("old") })
            assertFalse(error is GitLabSignInRejected)
        }
    }

    @Test fun anUnreadableAnswerIsInvalidAndQuotesNothing() = server { server ->
        val signIn = GitLabSignIn("https://gitlab.example.org".toHttpUrl(), "client", "app://gitlab/callback", http = server.http())
        for (body in listOf("<html>secret</html>", "[]", """{"access_token":"secret","refresh_token":"secret","expires_in":"soon"}""",
            """{"access_token":"secret","refresh_token":"secret","expires_in":9223372036854775807}""")) {
            server.enqueue(reply(body))
            val error = assertIs<GitHubError.InvalidResponse>(failure { signIn.refresh("old") }, body)
            assertNull(error.cause)
        }
        val files = server.files()
        val reads = listOf<Pair<String, suspend () -> Unit>>(
            "<html>" to { files.repository("42") },
            "{}" to { files.tree("group", "notes", "tip") },
            "[1]" to { files.tree("group", "notes", "tip") },
            """[{"id":"1","committed_date":"yesterday"}]""" to { files.commits("group", "notes", "main", null) },
            """{"blob_id":"$blob","encoding":"base64","content":"a"}""" to { files.readFile("group", "notes", "a.md", "main") },
        )
        for ((body, read) in reads) {
            server.enqueue(reply(body))
            assertIs<GitHubError.InvalidResponse>(failure(read), body)
        }
    }
}
