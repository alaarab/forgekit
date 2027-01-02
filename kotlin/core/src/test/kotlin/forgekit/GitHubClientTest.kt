package forgekit

import java.net.URLDecoder
import java.time.Instant
import kotlinx.coroutines.runBlocking
import okhttp3.HttpUrl
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

class GitHubClientTest {
    private inline fun withServer(captured: MutableList<HttpUrl>? = null, block: (MockWebServer, GitHubClient) -> Unit) {
        val server = MockWebServer()
        server.start()
        val http = OkHttpClient.Builder().followRedirects(false).addInterceptor { chain ->
            captured?.add(chain.request().url)
            chain.proceed(chain.request())
        }.build()
        try { block(server, GitHubClient("test-token", http = http, apiBase = server.url("/").toString())) }
        finally { server.shutdown() }
    }

    @Test fun branchNamesKeepLiteralFragmentsAndPercentEscapes() {
        val captured = mutableListOf<HttpUrl>()
        withServer(captured) { server, client ->
            for (branch in listOf("release#preview", "release%2Fpreview", "feature/mobile#preview")) {
                server.enqueue(MockResponse().setBody("""{"object":{"sha":"branch-sha","type":"commit"}}"""))
                assertEquals("branch-sha", runBlocking { client.headSha("octo", "store", branch) })
                val url = assertNotNull(server.takeRequest().requestUrl)
                assertEquals("/repos/octo/store/git/ref/heads/$branch", URLDecoder.decode(url.encodedPath, "UTF-8"))
                assertEquals(null, captured.last().query)
                assertEquals(null, captured.last().fragment)
            }
        }
    }

    @Test fun contentsRequestsKeepReservedCharactersInTheFileName() {
        val captured = mutableListOf<HttpUrl>()
        withServer(captured) { server, client ->
            server.enqueue(MockResponse().setBody("{}"))
            val path = "project/notes/plan#1%2Fpart?.md"
            runBlocking { client.deleteFile("octo", "store", path, "main", "test", "blob-sha") }
            val request = server.takeRequest()
            assertEquals("DELETE", request.method)
            val url = assertNotNull(request.requestUrl)
            assertEquals("/repos/octo/store/contents/$path", URLDecoder.decode(url.encodedPath, "UTF-8"))
            assertEquals(null, captured.last().query)
            assertEquals(null, captured.last().fragment)
        }
    }

    @Test fun invalidPathSegmentsAreRejectedBeforeSendingRequests() = withServer { server, client ->
        for (path in listOf("../other/tasks.md", "/project/tasks.md", "project//tasks.md", "project/../tasks.md", "project\\tasks.md"))
            assertIs<GitHubError.InvalidResponse>(runCatching { runBlocking { client.deleteFile("octo", "store", path, "main", "test", "blob-sha") } }.exceptionOrNull())
        assertEquals(0, server.requestCount)
    }

    @Test fun secondaryRateLimitIsReportedAsThrottlingNotPermissions() = withServer { server, client ->
        server.enqueue(MockResponse().setResponseCode(403).setHeader("retry-after", "60").setHeader("x-ratelimit-remaining", "4987")
            .setBody("""{"message":"You have exceeded a secondary rate limit."}"""))
        val error = assertIs<GitHubError.RateLimited>(runCatching { runBlocking { client.listRepos() } }.exceptionOrNull())
        assertEquals(60.0, error.retryAfter)
        assertTrue(error.message.orEmpty().contains("throttling"))
    }

    @Test fun secondaryRateLimitWithoutRetryAfterIsStillThrottling() = withServer { server, client ->
        server.enqueue(MockResponse().setResponseCode(403).setHeader("x-ratelimit-remaining", "4987")
            .setBody("""{"message":"You have exceeded a secondary rate limit. Please wait."}"""))
        assertIs<GitHubError.RateLimited>(runCatching { runBlocking { client.listRepos() } }.exceptionOrNull())
    }

    @Test fun primaryRateLimitCarriesTheResetTime() = withServer { server, client ->
        val reset = Instant.now().plusSeconds(300).epochSecond
        server.enqueue(MockResponse().setResponseCode(403).setHeader("x-ratelimit-remaining", "0").setHeader("x-ratelimit-reset", reset)
            .setBody("""{"message":"API rate limit exceeded"}"""))
        val error = assertIs<GitHubError.RateLimited>(runCatching { runBlocking { client.listRepos() } }.exceptionOrNull())
        assertNotNull(error.resetAt)
    }

    @Test fun permissionForbiddenStaysAnHTTPErrorWithTheRequestAttached() = withServer { server, client ->
        val reset = Instant.now().plusSeconds(1800).epochSecond
        server.enqueue(MockResponse().setResponseCode(403).setHeader("x-ratelimit-remaining", "4987").setHeader("x-ratelimit-reset", reset)
            .setBody("""{"message":"Resource not accessible by personal access token"}"""))
        val error = assertIs<GitHubError.Http>(runCatching { runBlocking { client.putFile("octo", "notes", "myproj/tasks.md", "main", "x".toByteArray(), "m", null) } }.exceptionOrNull())
        assertEquals(403, error.status)
        assertEquals("PUT", error.method)
        assertEquals("repos/octo/notes/contents/myproj/tasks.md", error.path)
        assertTrue(error.message.orEmpty().contains("can't write to octo/notes"))
        assertEquals(1, server.requestCount)
    }

    @Test fun aRefusedRequestNeverLeaves() = withServer { server, _ ->
        val client = GitHubClient("test-token", apiBase = server.url("/").toString(), beforeRequest = { throw IllegalStateException("closed") })
        assertIs<IllegalStateException>(runCatching { runBlocking { client.currentUser() } }.exceptionOrNull())
        assertEquals(0, server.requestCount)
    }

    @Test fun aPausedWriteNeverLeavesButReadsDo() = withServer { server, client ->
        val gate = GitWriteGate().apply { paused = true }
        assertIs<GitWriteGate.Paused>(runCatching { runBlocking(gate) { client.deleteFile("octo", "notes", "a.md", "main", "m", "sha") } }.exceptionOrNull())
        assertEquals(0, server.requestCount)
        server.enqueue(MockResponse().setBody("""{"login":"octo"}"""))
        assertEquals("octo", runBlocking(gate) { client.currentUser() }.login)
    }

    @Test fun probingAFileTellsMissingFromHidden() = withServer { server, client ->
        fun answer(vararg codes: Int) = codes.forEach { server.enqueue(MockResponse().setResponseCode(it).setBody("{}")) }
        answer(200)
        assertEquals(GitHubClient.FileProbe.Present, runBlocking { client.probeFile("octo", "notes", "a.yaml") })
        answer(404, 200)
        assertEquals(GitHubClient.FileProbe.Absent, runBlocking { client.probeFile("octo", "notes", "a.yaml") })
        answer(404, 404)
        assertEquals(GitHubClient.FileProbe.NoAccess, runBlocking { client.probeFile("octo", "notes", "a.yaml") })
        answer(404)
        assertEquals(GitHubClient.FileProbe.Absent, runBlocking { client.probeFile("octo", "notes", "a.yaml", disambiguate404 = false) })
    }
}
