package forgekit

import java.time.Instant
import kotlinx.coroutines.test.runTest
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.SocketPolicy
import org.junit.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs

class GitHubDeviceFlowTest {
    private val now = Instant.parse("2027-01-15T12:00:00Z")

    @Test fun expiringGrantAndSecretlessRefreshKeepTheRotatedPair() = runTest {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody(
                """{"access_token":"first","refresh_token":"first-refresh","expires_in":28800}"""))
            server.enqueue(MockResponse().setBody(
                """{"access_token":"second","refresh_token":"second-refresh","expires_in":28800}"""))
            val auth = GitHubDeviceFlow("public-client-123", base = server.url("/").toString(), now = { now })

            val first = assertIs<GitHubDeviceFlow.PollState.Authorized>(auth.poll("device")).grant
            assertEquals("first-refresh", first.refreshToken)
            assertEquals(now.plusSeconds(28_800), first.expiresAt)
            val second = auth.refreshToken(first.refreshToken!!)
            assertEquals("second", second.token)
            assertEquals("second-refresh", second.refreshToken)
            assertEquals(now.plusSeconds(28_800), second.expiresAt)

            val poll = server.takeRequest().body.readUtf8()
            val refresh = server.takeRequest().body.readUtf8()
            kotlin.test.assertTrue(poll.contains("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code"))
            kotlin.test.assertTrue(refresh.contains("grant_type=refresh_token"))
            kotlin.test.assertTrue(refresh.contains("refresh_token=first-refresh"))
        }
    }

    @Test fun expiringGrantWithoutRefreshTokenIsRejected() = runTest {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("""{"access_token":"unrenewable","expires_in":28800}"""))
            val auth = GitHubDeviceFlow("public-client-123", base = server.url("/").toString(), now = { now })
            assertFailsWith<GitHubError.InvalidResponse> { auth.poll("device") }
        }
    }

    private val deviceCodeBody =
        """{"device_code":"device","user_code":"ABCD-EFGH","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"""

    @Test fun gitHubAppSignInAsksForNoScopeAndItsGrantsSayWhichAppIssuedThem() = runTest {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody(deviceCodeBody))
            server.enqueue(MockResponse().setBody(
                """{"access_token":"ghu_fixture","refresh_token":"ghr_fixture","expires_in":28800,"refresh_token_expires_in":15897600}"""))
            server.enqueue(MockResponse().setBody(
                """{"access_token":"ghu_rotated","refresh_token":"ghr_rotated","expires_in":28800}"""))
            val auth = GitHubDeviceFlow("Iv23appclient", GitHubTokenKind.GITHUB_APP,
                base = server.url("/").toString(), now = { now })
            auth.requestCode()
            val grant = assertIs<GitHubDeviceFlow.PollState.Authorized>(auth.poll("device")).grant
            assertEquals(GitHubTokenKind.GITHUB_APP, grant.kind)
            val rotated = auth.refreshToken(grant.refreshToken!!)
            assertEquals(GitHubTokenKind.GITHUB_APP, rotated.kind)
            assertEquals("ghu_rotated", rotated.token)

            val bodies = List(3) { server.takeRequest().body.readUtf8() }
            assertEquals("client_id=Iv23appclient", bodies[0], "a GitHub App takes no scope")
            // The refresh goes to the issuing app's client ID, with no secret.
            kotlin.test.assertTrue(bodies[2].contains("client_id=Iv23appclient"))
            kotlin.test.assertTrue(bodies[2].contains("grant_type=refresh_token"))
            kotlin.test.assertFalse(bodies[2].contains("client_secret"))
        }
    }

    @Test fun oAuthSignInStillAsksForTheRepoScope() = runTest {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody(deviceCodeBody))
            val auth = GitHubDeviceFlow("public-client-123", base = server.url("/").toString(), now = { now })
            assertEquals(GitHubTokenKind.OAUTH, auth.kind)
            auth.requestCode()
            kotlin.test.assertTrue(server.takeRequest().body.readUtf8().contains("scope=repo"))
        }
    }

    @Test fun aGitHubAppWithoutAClientIDNeverReachesGitHub() = runTest {
        MockWebServer().use { server ->
            val app = GitHubDeviceFlow("", GitHubTokenKind.GITHUB_APP, base = server.url("/").toString(), now = { now })
            assertFailsWith<IllegalStateException> { app.requestCode() }
            assertFailsWith<IllegalStateException> { app.refreshToken("fixture") }
            assertEquals(0, server.requestCount)
        }
    }

    @Test fun slugConfigurationAcceptsOnlyGitHubAppSlugs() {
        for (value in listOf(null, "", "$(APP_GITHUB_APP_SLUG)", "REPLACE_WITH_SLUG", "Example", "example/evil", "-example", "example-")) {
            kotlin.test.assertNull(GitHubAppAccess.configuredSlug(value), value.toString())
        }
        assertEquals("example-app", GitHubAppAccess.configuredSlug(" example-app "))
    }

    @Test fun rejectedRefreshGrantHasASeparateError() = runTest {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("""{"error":"bad_refresh_token"}"""))
            val auth = GitHubDeviceFlow("public-client-123", base = server.url("/").toString(), now = { now })
            assertFailsWith<GitHubDeviceFlow.RefreshError.Invalid> { auth.refreshToken("expired-fixture") }
        }
    }

    @Test fun buildConfigurationRejectsUnexpandedAndPlaceholderIDs() {
        for (value in listOf(null, "", "  ", "$(APP_GITHUB_CLIENT_ID)", "YOUR_PUBLIC_OAUTH_CLIENT_ID", "REPLACE_WITH_ID")) {
            kotlin.test.assertNull(GitHubDeviceFlow.configuredClientID(value), value.toString())
        }
        assertEquals("public-client-123", GitHubDeviceFlow.configuredClientID("  public-client-123  "))
    }

    @Test fun missingConfigurationNeverRequestsAnInvalidDeviceCode() = runTest {
        MockWebServer().use { server ->
            val auth = GitHubDeviceFlow("", base = server.url("/").toString(), now = { now })
            kotlin.test.assertFails { auth.requestCode() }
            assertEquals(0, server.requestCount)
        }
    }

    @Test fun configuredFlowRequestsCodeAndHandlesTerminalAndPendingStates() = runTest {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody(deviceCodeBody))
            val responses = listOf(
                """{"error":"authorization_pending"}""" to GitHubDeviceFlow.PollState.Pending,
                """{"error":"slow_down"}""" to GitHubDeviceFlow.PollState.SlowDown(extraSeconds = 5),
                """{"error":"expired_token"}""" to GitHubDeviceFlow.PollState.Expired,
                """{"error":"access_denied"}""" to GitHubDeviceFlow.PollState.Denied,
                """{"access_token":"test-only-token"}""" to GitHubDeviceFlow.PollState.Authorized(GitHubDeviceFlow.Grant(token = "test-only-token")),
            )
            for ((body, _) in responses) server.enqueue(MockResponse().setBody(body))
            val auth = GitHubDeviceFlow("public-client-123", base = server.url("/").toString(), now = { now })
            val code = auth.requestCode()
            assertEquals("ABCD-EFGH", code.userCode)
            for ((_, expected) in responses) assertEquals<GitHubDeviceFlow.PollState>(expected, auth.poll(code.deviceCode))
            val requests = List(server.requestCount) { server.takeRequest() }
            assertEquals(6, requests.size)
            kotlin.test.assertTrue(requests.all { it.method == "POST" && it.requestUrl!!.encodedPath.startsWith("/login/") })
        }
    }

    @Test fun aRenewalIsNeverSentTwice() = runTest {
        MockWebServer().use { server ->
            val auth = GitHubDeviceFlow("public-client-123", base = server.url("/").toString(), now = { now })
            val granted = """{"access_token":"second","refresh_token":"second-refresh","expires_in":28800}"""
            server.enqueue(MockResponse().setBody(granted))
            auth.refreshToken("first")
            // The kept connection dies after the request was sent: GitHub may have spent the token already.
            server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST))
            server.enqueue(MockResponse().setBody(granted))
            assertFailsWith<java.io.IOException> { auth.refreshToken("second") }
            assertEquals(2, server.requestCount)
        }
        MockWebServer().use { server ->
            val auth = GitHubDeviceFlow("public-client-123", base = server.url("/").toString(), now = { now })
            server.enqueue(MockResponse().setResponseCode(307).setHeader("Location", server.url("/elsewhere")))
            server.enqueue(MockResponse().setBody("{}"))
            assertFailsWith<GitHubError.InvalidResponse> { auth.refreshToken("first") }
            assertEquals(1, server.requestCount)
        }
    }

    @Test fun anUnreadableDeviceCodeIsAnInvalidResponse() = runTest {
        MockWebServer().use { server ->
            val auth = GitHubDeviceFlow("public-client-123", base = server.url("/").toString(), now = { now })
            for (body in listOf("<html>", "[]", "{}", """{"device_code":["secret"]}""")) {
                server.enqueue(MockResponse().setBody(body))
                assertFailsWith<GitHubError.InvalidResponse>(body) { auth.requestCode() }
            }
        }
    }

    @Test fun textHoldsNoTokenOrCode() = runTest {
        val grant = GitHubDeviceFlow.Grant("secret-a", "secret-r", now)
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody(deviceCodeBody))
            val code = GitHubDeviceFlow("public-client-123", base = server.url("/").toString(), now = { now }).requestCode()
            kotlin.test.assertFalse("ABCD-EFGH" in "$code" || "device_code" in "$code" || "deviceCode" in "$code", "$code")
        }
        kotlin.test.assertFalse("secret" in "$grant ${GitHubDeviceFlow.PollState.Authorized(grant)}")
    }
}
