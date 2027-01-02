package forgekit

import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

/** API renames may redirect without leaking credentials or contents. */
class GitHubRedirectTest {
    @Test fun sameOrigin307PreservesAuthAndMethod() = runBlocking {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setResponseCode(307).addHeader("Location", server.url("/renamed-user")))
            server.enqueue(MockResponse().setResponseCode(200).setBody("""{"login":"octo","id":1}"""))
            val client = GitHubClient("secret", OkHttpClient(), server.url("/").toString())
            assertEquals("octo", client.currentUser().login)
            val before = server.takeRequest()
            val after = server.takeRequest()
            assertEquals("/user", before.path)
            assertEquals("/renamed-user", after.path)
            assertEquals("Bearer secret", after.getHeader("Authorization"))

            server.enqueue(MockResponse().setResponseCode(307).addHeader("Location", server.url("/renamed-write")))
            server.enqueue(MockResponse().setResponseCode(204))
            client.deleteFile("octo", "store", "project/tasks.md", "main", "private change", "blob-sha")
            val write = server.takeRequest()
            val redirected = server.takeRequest()
            assertEquals("DELETE", redirected.method)
            assertEquals(write.body.readUtf8(), redirected.body.readUtf8())
            assertEquals("Bearer secret", redirected.getHeader("Authorization"))
        }
    }

    @Test fun offOrigin307NeverSendsContentsWrite() = runBlocking {
        MockWebServer().use { server ->
            MockWebServer().use { outside ->
                val targets = listOf(
                    outside.url("/upload").toString(),
                    "https://${server.hostName}:${server.port}/upload",
                    "http://${server.hostName}:${server.port + 1}/upload",
                    "http://${server.hostName}.outside.example:${server.port}/upload",
                    "http://user@${server.hostName}:${server.port}/upload",
                )
                val client = GitHubClient("secret", OkHttpClient(), server.url("/").toString())
                targets.forEachIndexed { index, target ->
                    server.enqueue(MockResponse().setResponseCode(307).addHeader("Location", target))
                    val error = assertFailsWith<GitHubError.Http> {
                        client.deleteFile("octo", "store", "project/tasks.md", "main", "private change", "blob-sha")
                    }
                    assertEquals(307, error.status)
                    assertTrue(server.takeRequest().path!!.contains("/contents/"))
                    assertEquals(index + 1, server.requestCount)
                    assertEquals(0, outside.requestCount)
                }
            }
        }
    }
}
