package forgekit

import java.time.Instant
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.put
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ContractFixtureTest {
    @Test
    fun deviceFlowUsesTheSharedCodeAndPollStates() = runBlocking {
        val code = fixture("gitboy/device-code")
        val flow = GitboyDeviceFlow(transport(gitboy, code), "ForgeKit Test", listOf("read:user"))
        code.assertModel(forgeJson.encodeToJsonElement(flow.requestCode()))
        for (name in listOf("renewable", "authorization-pending", "slow-down", "expired-token", "invalid-grant", "access-denied", "token")) {
            val record = fixture(if (name == "token") "gitboy/device-token" else "gitboy/device-$name")
            val poll = GitboyDeviceFlow(transport(gitboy, record), "ForgeKit Test", emptyList())
            val result = poll.poll("device-1")
            val json = forgeJsonPoll.encodeToJsonElement<GitboyDeviceFlow.PollState>(result)
            record.assertModel(json)
        }
    }

    @Test
    fun authenticatedListsDecodeProviderPagesAndLegacyArrays() = runBlocking {
        for (host in listOf(gitboy, ForgeHost.github)) {
            val provider = host.kind.name
            val user = fixture("$provider/user")
            val repos = fixture("$provider/repos")
            val pulls = fixture("$provider/pulls")
            val issues = fixture("$provider/issues")
            val runs = fixture(if (host == gitboy) "gitboy/pipelines" else "github/runs")
            val workflows = fixture("$provider/workflows")
            val forge = client(host, user, repos, pulls, issues, runs, workflows)
            val repo = ForgeRepo(host, "octo", "app")
            user.assertModel(forgeJson.encodeToJsonElement(forge.currentUser()))
            repos.assertModel(forgeJson.encodeToJsonElement(forge.repos(limit = 3)))
            pulls.assertModel(forgeJson.encodeToJsonElement(forge.pullRequests(repo, limit = 1)))
            issues.assertModel(forgeJson.encodeToJsonElement(forge.issues(repo, limit = 2)))
            runs.assertModel(forgeJson.encodeToJsonElement(forge.runs(repo, limit = 2)))
            workflows.assertModel(forgeJson.encodeToJsonElement(forge.workflows(repo)))
        }
        val search = fixture("github/issue-search")
        val github = ForgeHost.github
        search.assertModel(forgeJson.encodeToJsonElement(client(github, search).issues(ForgeRepo(github, "octo", "app"), query = "crash")))
    }

    @Test
    fun runnerFleetAndPartialPauseReturnTheSharedModels() = runBlocking {
        val personal = fixture("gitboy/runners")
        val organization = fixture("gitboy/org-runners")
        val repository = fixture("gitboy/repo-runners")
        val pause = fixture("gitboy/runner-pause")
        val forge = client(gitboy, personal, organization, repository, pause)
        val runners = forge.runners(ForgeRunnerScope.Mine)
        personal.assertModel(buildJsonObject {
            put("runners", forgeJson.encodeToJsonElement(runners))
            put("computers", forgeJson.encodeToJsonElement(runners.computers()))
        })
        organization.assertModel(forgeJson.encodeToJsonElement(forge.runners(ForgeRunnerScope.Org("acme"))))
        repository.assertModel(forgeJson.encodeToJsonElement(forge.runners(scope)))
        val paused = forge.setPaused(true, runners.single())
        pause.assertModel(forgeJson.encodeToJsonElement(paused))
        assertEquals(runners.single().currentJobs, paused.currentJobs)
        val github = fixture("github/runners")
        github.assertModel(forgeJson.encodeToJsonElement(client(ForgeHost.github, github).runners(scope)))
    }

    @Test
    fun detailRequestsResolveJobsChecksReviewsAndIssueComments() = runBlocking {
        val repo = ForgeRepo(gitboy, "octo", "app")
        val run = fixture("gitboy/pipeline")
        val issue = fixture("gitboy/issue")
        val comments = fixture("gitboy/issue-comments")
        val pulls = fixture("gitboy/pull")
        val checks = fixture("gitboy/pull-pipelines")
        val diff = fixture("gitboy/pull-diff")
        val pullPipeline = fixture("gitboy/pull-pipeline")
        val forge = client(gitboy, run, issue, comments, pulls, checks, diff, pullPipeline)
        pullPipeline.assertModel(forgeJson.encodeToJsonElement(forge.run(repo, "17")))
        run.assertModel(forgeJson.encodeToJsonElement(forge.run(repo, "7")))
        issue.assertModel(forgeJson.encodeToJsonElement(forge.issue(repo, 12)))
        comments.assertModel(forgeJson.encodeToJsonElement(forge.comments(repo, 12)))
        val detail = forge.pullRequest(repo, 7)
        pulls.assertModel(forgeJson.encodeToJsonElement(detail))
        checks.assertModel(forgeJson.encodeToJsonElement(detail.checks))
        checks.assertModel(forgeJson.encodeToJsonElement(forge.pullChecks(repo, "head-sha")))
        diff.assertModel(forgeJson.encodeToJsonElement(forge.pullDiff(repo, 7)))

        val github = ForgeHost.github
        val ghRepo = repo.copy(host = github)
        val ghRun = fixture("github/run")
        val ghJobs = fixture("github/run-jobs")
        val ghIssue = fixture("github/issue")
        val ghComments = fixture("github/issue-comments")
        val ghPull = fixture("github/pull")
        val ghReviews = fixture("github/pull-reviews")
        val ghChecks = fixture("github/pull-checks")
        val gh = client(github, ghRun, ghJobs, ghIssue, ghComments, ghPull, ghReviews, ghChecks)
        val runDetail = gh.run(ghRepo, "77")
        ghRun.assertModel(forgeJson.encodeToJsonElement(runDetail.run))
        ghJobs.assertModel(forgeJson.encodeToJsonElement(runDetail.jobs))
        val issueDetail = gh.issue(ghRepo, 5)
        ghIssue.assertModel(forgeJson.encodeToJsonElement(issueDetail))
        ghComments.assertModel(forgeJson.encodeToJsonElement(issueDetail.comments))
        val pull = gh.pullRequest(ghRepo, 12)
        ghPull.assertModel(forgeJson.encodeToJsonElement(pull))
        ghReviews.assertModel(forgeJson.encodeToJsonElement(pull.reviews))
        ghChecks.assertModel(forgeJson.encodeToJsonElement(pull.checks))
        val logClient = ForgeClient(ForgeCredential(github, fakeToken), http(github) { request, response ->
            when (request.url.host) {
                "api.github.com" -> {
                    assertEquals("Bearer $fakeToken", request.header("Authorization"))
                    assertEquals("/repos/octo/app/actions/jobs/903/logs", request.url.encodedPath)
                    response.code(302).header("Location", "https://logs.example/job").body("".toResponseBody()).build()
                }
                "logs.example" -> {
                    assertNull(request.header("Authorization"))
                    response.code(200).body("build failed".toResponseBody()).build()
                }
                else -> error("Unexpected log origin.")
            }
        })
        assertEquals("build failed", logClient.log(runDetail.jobs.first()))
    }

    @Test
    fun pullChecksFilterAndVerifyTheNewestPipelineOnThePullBranch() = runBlocking {
        val repo = ForgeRepo(gitboy, "octo", "app")
        for ((iid, sha, branch) in listOf(Triple(17, "head-sha", "pulls"), Triple(17, "wrong", "pulls"),
            Triple(17, "head-sha", "main"), Triple(18, "head-sha", "pulls"))) {
            val forge = ForgeClient(ForgeCredential(gitboy, fakeToken), http(gitboy) { request, response ->
                val body = when (request.url.pathSegments.last()) {
                    "7" -> fixture("gitboy/pull").response.body.toString()
                    "pipelines" -> {
                        assertEquals("head-sha", request.url.queryParameter("sha"))
                        assertEquals("pulls", request.url.queryParameter("branch"))
                        """[{"iid":21,"ref":"refs/heads/main","sha":"head-sha"},
                            {"iid":3,"ref":"refs/heads/pulls","sha":"head-sha"},
                            {"iid":17,"ref":"refs/heads/pulls","sha":"head-sha"},
                            {"iid":22,"ref":"refs/heads/pulls","sha":"old"}]"""
                    }
                    "17" -> """{"iid":$iid,"sha":"$sha","ref":"refs/heads/$branch",
                        "jobs":[{"id":"test","name":"test","status":"failed"}]}"""
                    else -> error("Unexpected pipeline")
                }
                response.code(200).body(body.toResponseBody(jsonMediaType)).build()
            })
            val expected = if (iid == 17 && sha == "head-sha" && branch == "pulls") listOf("test") else emptyList()
            assertEquals(expected, forge.pullRequest(repo, 7).checks.map { it.name })
        }
    }

    @Test
    fun authorizationFailuresRetainTheirTypedMeaning() = runBlocking {
        val repo = ForgeRepo(gitboy, "octo", "app")
        val denied = fixture("gitboy/error-sign-in")
        assertEquals(denied.expected.obj().text("message"),
            assertFailsWith<ForgeError.Unauthorized> { client(gitboy, denied).currentUser() }.message)
        val scope = fixture("gitboy/error-issues-scope")
        assertEquals(scope.expected.obj().text("scope"),
            assertFailsWith<ForgeError.MissingScope> { client(gitboy, scope).issues(repo) }.scope)
        val admin = fixture("github/error-runner-admin")
        assertEquals(admin.expected.obj().text("message"),
            assertFailsWith<ForgeError.Unauthorized> { client(ForgeHost.github, admin).runners(Companion.scope) }.message)
    }

    @Test
    fun bearerAndApprovalCodesStayOnTheConfiguredOrigin() = runBlocking {
        val forge = ForgeClient(ForgeCredential(gitboy, fakeToken), http(gitboy) { request, response ->
            assertEquals("Bearer $fakeToken", request.header("Authorization"))
            response.code(302).header("Location", "https://another.example/user").body("".toResponseBody()).build()
        })
        assertFailsWith<ForgeError.RedirectRejected> { forge.currentUser() }

        val original = fixture("gitboy/device-code")
        val body = JsonObject(original.response.body.obj() +
            ("verification_uri_complete" to kotlinx.serialization.json.JsonPrimitive("https://other.example/device")))
        val flow = GitboyDeviceFlow(transport(gitboy, original.copy(response = original.response.copy(body = body))),
            "ForgeKit Test", emptyList())
        assertFailsWith<GitboySignInError.ApprovalPageElsewhere> { flow.requestCode() }
        Unit
    }

    @Test
    fun inboxPaginatesAndResolvesOnlyOwnedSubjectLinks() = runBlocking {
        val host = ForgeHost.github
        val forge = ForgeClient(ForgeCredential(host, fakeToken), http(host) { request, response ->
            when (request.method) {
                "GET" -> {
                    assertEquals("/notifications", request.url.encodedPath)
                    assertEquals("false", request.url.queryParameter("all"))
                    response.code(200).header("Link", "<https://api.github.com/notifications?page=2>; rel=\"next\"")
                        .body(
                            """[
                              {"id":"1","repository":{"full_name":"octo/app"},"subject":{"title":"PR","type":"PullRequest","url":"https://api.github.com/repos/octo/app/pulls/12"},"unread":true},
                              {"id":"2","repository":{"full_name":"octo/app"},"subject":{"title":"Run","type":"WorkflowRun","url":"https://other.example/repos/octo/app/actions/runs/22"},"unread":false}
                            ]""".trimIndent().toResponseBody(jsonMediaType),
                        ).build()
                }
                "PATCH" -> {
                    assertEquals("/notifications/threads/1", request.url.encodedPath)
                    response.code(304).body("".toResponseBody()).build()
                }
                else -> error("Unexpected inbox operation.")
            }
        })
        val page = forge.notifications()
        assertEquals("2", page.next)
        assertEquals("https://github.com/octo/app/pull/12", page.items.first().webURL)
        assertNull(page.items.last().webURL)
        forge.markRead("1")
    }

    @Test
    fun browserChecksStateRedirectAndVerifierBeforeExchangingOnce() = runBlocking {
        assertEquals("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
            GitboyPKCE.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"))
        val start = fixture("gitboy/oauth-authorize")
        val success = fixture("gitboy/oauth-code")
        val requests = mutableListOf<JsonObject>()
        val transport = http(gitboy) { request, response ->
            val record = if (requests.isEmpty()) start else success
            assertEquals(record.request.path, request.url.encodedPath)
            assertEquals("POST", request.method)
            assertNull(request.header("Authorization"))
            val buffer = Buffer()
            checkNotNull(request.body).writeTo(buffer)
            requests.add(forgeJson.parseToJsonElement(buffer.readUtf8()).obj())
            response.code(200).body(record.response.body.toString().toResponseBody(jsonMediaType)).build()
        }
        val flow = GitboyDeviceFlow(transport, "Mobile", listOf("read:user", "read:repo"))
        val redirect = "com.example.mobile:/return"
        assertFailsWith<GitboyOAuthError.InvalidRedirect> { flow.startSignIn("com.example.mobile://return") }
        val browser = flow.startSignIn(redirect) as GitboySignIn.Browser
        start.assertModel(buildJsonObject {
            put("userCode", browser.userCode)
            put("approvalURL", browser.approvalURL)
            put("expiresIn", browser.expiresIn)
        })
        val auth = requests.single()
        val state = checkNotNull(auth.text("state"))
        assertEquals(43, state.length)
        assertTrue(auth.text("code_verifier") == null)
        assertEquals("S256", auth.text("code_challenge_method"))
        assertEquals(redirect, auth.text("redirect_uri"))
        val callback = "$redirect?code=example&state=$state"
        for (bad in listOf("$redirect?code=x&state=wrong", "$callback&state=$state", callback.replace("return", "other"))) {
            assertFailsWith<GitboyOAuthError.InvalidCallback> { browser.complete(bad) }
        }
        assertEquals(1, requests.size)
        val credential = browser.complete(callback)
        success.assertModel(forgeJson.encodeToJsonElement(credential))
        assertTrue(credential.refreshToken != null)
        val other = ForgeCredential(ForgeHost.github, fakeToken)
        val stored = forgeJson.encodeToString(listOf(other, credential))
        val legacy = forgeJson.decodeFromString<List<LegacyCredential>>(stored)
        assertEquals(listOf(LegacySource.personalToken, LegacySource.deviceFlow), legacy.map { it.source })
        val exchange = requests.last()
        assertEquals("authorization_code", exchange.text("grant_type"))
        assertTrue(exchange.text("code") == "example")
        assertEquals(redirect, exchange.text("redirect_uri"))
        val verifier = checkNotNull(exchange.text("code_verifier"))
        assertTrue(verifier.length == 43 && verifier != state)
        assertTrue(GitboyPKCE.challenge(verifier) == auth.text("code_challenge"))
        assertFailsWith<GitboyOAuthError.InvalidCallback> { browser.complete(callback) }
        assertEquals(2, requests.size)
    }

    @Test
    fun oldServerFallsBackToDeviceAndOldCredentialHasNoGrant() = runBlocking {
        val transport = http(gitboy) { request, response ->
            if (request.url.encodedPath.endsWith("authorize")) {
                response.code(404).body("{}".toResponseBody()).build()
            } else {
                val buffer = Buffer()
                checkNotNull(request.body).writeTo(buffer)
                assertTrue(forgeJson.parseToJsonElement(buffer.readUtf8()).obj().flag("renewable") == true)
                response.code(200).body(fixture("gitboy/device-code").response.body.toString().toResponseBody()).build()
            }
        }
        val flow = GitboyDeviceFlow(transport, "Mobile", listOf("read:user"))
        assertTrue(flow.startSignIn("com.example.mobile:/return") is GitboySignIn.Device)
        val old = forgeJson.decodeFromString<ForgeCredential>(
            """{"host":{"kind":"gitboy","domain":"gitboy.example.com"},"source":"deviceFlow","token":"sample"}""",
        )
        assertNull(old.refreshToken)
        assertNull(old.refreshInProgress)
        assertTrue(!old.expiresSoon())
        assertTrue("fixture-" !in expiring().toString())
    }

    private fun expiring() = ForgeCredential(gitboy, "fixture-access-1", ForgeUser("octo"), listOf("read:user"),
        "2000-01-01T01:00:00Z", ForgeCredential.Source.deviceFlow, "fixture-grant-1", "2099-04-01T00:00:00Z")

    @Test
    fun simultaneousReadsShareTheSavedRotation() = runBlocking {
        val token = fixture("gitboy/oauth-refresh")
        val user = fixture("gitboy/user")
        val count = AtomicInteger()
        val warnings = AtomicInteger()
        val storage = SessionStore(expiring())
        val transport = http(gitboy) { request, response ->
            val record = if (request.url.encodedPath == token.request.path) {
                assertNull(request.header("Authorization"))
                assertTrue(request.body?.isOneShot() == true)
                val buffer = Buffer()
                checkNotNull(request.body).writeTo(buffer)
                val body = forgeJson.parseToJsonElement(buffer.readUtf8()).obj()
                assertEquals(setOf("grant_type", "refresh_token"), body.keys)
                assertTrue(body.text("refresh_token") == expiring().refreshToken)
                count.incrementAndGet()
                token
            } else {
                assertEquals(user.request.path, request.url.encodedPath)
                assertTrue(request.header("Authorization") == "Bearer fixture-access-2")
                user
            }
            response.code(200).body(record.response.body.toString().toResponseBody(jsonMediaType)).build()
        }
        val client = ForgeClient(expiring(), transport, storage) { warnings.incrementAndGet() }
        withTimeout(10_000) { awaitAll(async { client.currentUser() }, async { client.currentUser() }) }
        assertEquals(1, count.get())
        assertEquals(1, warnings.get())
        val saved = checkNotNull(storage.saved)
        assertTrue(saved.refreshToken == "fixture-grant-2")
        token.assertModel(forgeJson.encodeToJsonElement(saved))
        assertEquals(saved, client.currentCredential())
        client.close()
    }

    @Test
    fun failedWriteKeepsTheNewPairAndRetriesOnlyStorage() = runBlocking {
        val count = AtomicInteger()
        val storage = SessionStore(expiring()).apply { failOnce = true }
        val transport = http(gitboy) { _, response ->
            count.incrementAndGet()
            response.code(200).body(fixture("gitboy/oauth-refresh").response.body.toString().toResponseBody()).build()
        }
        val client = ForgeClient(expiring(), transport, storage)
        val usable = client.currentCredential()
        assertTrue(usable.token == "fixture-access-2")
        val marker = checkNotNull(storage.saved)
        assertTrue(marker.refreshToken == expiring().refreshToken)
        assertTrue(marker.refreshStartedAt != null)
        val restored = forgeJson.decodeFromString<ForgeCredential>(forgeJson.encodeToString(marker))
        assertEquals(marker, restored)
        assertTrue(client.currentCredential().refreshToken == "fixture-grant-2")
        assertEquals(storage.saved, client.currentCredential())
        assertEquals(1, count.get())
    }

    @Test
    fun theFollowingLifetimeUsesOnlyTheRotatedGrant() = runBlocking {
        val record = fixture("gitboy/oauth-refresh").response.body.obj()
        val count = AtomicInteger()
        val client = ForgeClient(expiring(), http(gitboy) { request, response ->
            val generation = count.incrementAndGet()
            val buffer = Buffer()
            checkNotNull(request.body).writeTo(buffer)
            val grant = forgeJson.parseToJsonElement(buffer.readUtf8()).obj().text("refresh_token")
            assertTrue(grant == "fixture-grant-$generation")
            val result = buildJsonObject {
                record.forEach { (key, value) -> put(key, value) }
                put("access_token", "fixture-access-${generation + 1}")
                put("refresh_token", "fixture-grant-${generation + 1}")
                if (generation == 1) {
                    put("expires_in", 45)
                    put("expires_at", Instant.now().plusSeconds(45).toString())
                }
            }
            response.code(200).body(result.toString().toResponseBody()).build()
        })
        client.currentCredential()
        assertTrue(client.currentCredential().refreshToken == "fixture-grant-3")
        assertEquals(2, count.get())
    }

    @Test
    fun offlineKeepsTheGrantButRefusalSignsOut() = runBlocking {
        val refusal = fixture("gitboy/oauth-invalid-grant")
        val count = AtomicInteger()
        val storage = SessionStore(expiring())
        val transport = http(gitboy) { _, response ->
            if (count.incrementAndGet() == 1) throw java.io.IOException("offline")
            response.code(refusal.response.status).body(refusal.response.body.toString().toResponseBody()).build()
        }
        val client = ForgeClient(expiring(), transport, storage)
        assertFailsWith<GrantNotSent> { client.currentUser() }
        assertEquals(expiring(), storage.saved)
        assertFailsWith<ForgeSessionError.RefreshRefused> { client.currentUser() }
        refusal.assertModel(buildJsonObject { put("reason", "refreshRefused") })
        assertNull(storage.saved)
        assertFailsWith<ForgeSessionError.RefreshRefused> { client.currentUser() }
        assertEquals(2, count.get())
    }

    @Test
    fun aMissingCheckoutStopsTheSendAndALostReplyRetriesAfterDelay() = runBlocking {
        val sends = AtomicInteger()
        val storage = SessionStore(null)
        val transport = http(gitboy) { request, response ->
            checkNotNull(request.body).writeTo(Buffer())
            if (sends.incrementAndGet() == 1) throw java.io.IOException("Lost reply")
            response.code(200).body(fixture("gitboy/oauth-refresh").response.body.toString().toResponseBody()).build()
        }
        val client = ForgeClient(expiring(), transport, storage)
        assertFailsWith<ForgeSessionError.SignedOut> { client.currentCredential() }
        assertEquals(0, sends.get())
        storage.saved = expiring()
        assertFailsWith<java.io.IOException> { client.currentCredential() }
        assertTrue(checkNotNull(storage.saved).refreshToken == expiring().refreshToken)
        assertEquals(1, sends.get())
        val start = System.nanoTime()
        val recovered = withTimeout(8_000) { client.currentCredential() }
        assertTrue(System.nanoTime() - start >= 2_000_000_000L)
        assertTrue(recovered.refreshToken == "fixture-grant-2")
        assertEquals(2, sends.get())
    }

    private fun valid(seconds: Long = 600) = expiring().copy(expiresAt = Instant.now().plusSeconds(seconds).toString())

    @Test
    fun restartAndUnverifiedCheckoutRecoverTheGrant() = runBlocking {
        val count = AtomicInteger()
        val storage = SessionStore(expiring()).apply { failVerification = true }
        val transport = http(gitboy) { _, response ->
            count.incrementAndGet()
            response.code(200).body(fixture("gitboy/oauth-refresh").response.body.toString().toResponseBody()).build()
        }
        val client = ForgeClient(expiring(), transport, storage)
        assertFailsWith<ForgeSessionError.Storage> { client.currentCredential() }
        assertEquals(0, count.get())
        val marker = checkNotNull(storage.saved)
        assertTrue(marker.refreshInProgress != null && marker.refreshToken == expiring().refreshToken)
        assertTrue(withTimeout(2_000) { client.currentCredential() }.token == "fixture-access-2")
        val stale = marker.copy(refreshStartedAt = Instant.now().minusSeconds(31).toString())
        val restored = forgeJson.decodeFromString<ForgeCredential>(forgeJson.encodeToString(stale))
        storage.saved = restored
        val restart = ForgeClient(restored, transport, storage)
        assertTrue(withTimeout(2_000) { restart.currentCredential() }.refreshToken == "fixture-grant-2")
        assertEquals(2, count.get())
    }

    @Test
    fun staleForeignCheckoutKeepsValidAccessUntilTheOwnerSaves() = runBlocking {
        val original = valid(45)
        val marker = original.copy(refreshInProgress = "other", refreshStartedAt = Instant.now().minusSeconds(31).toString())
        val storage = SessionStore(marker)
        val count = AtomicInteger()
        val client = ForgeClient(original, http(gitboy) { _, _ ->
            count.incrementAndGet()
            error("Unexpected exchange")
        }, storage)
        assertEquals(marker, client.currentCredential())
        assertEquals(marker, storage.saved)
        val newer = valid().copy(token = "new-access", refreshToken = "new-grant")
        storage.replace(marker, newer)
        assertEquals(newer, client.currentCredential())
        assertEquals(0, count.get())
    }

    @Test
    fun refusedGrantIsNotRepeatedAfterLockedVerification() = runBlocking {
        val refusal = fixture("gitboy/oauth-invalid-grant").response
        for (replaced in listOf(false, true)) {
            val original = valid(45)
            val storage = SessionStore(original)
            val count = AtomicInteger()
            val client = ForgeClient(original, http(gitboy) { _, response ->
                count.incrementAndGet()
                storage.locked = true
                response.code(refusal.status).body(refusal.body.toString().toResponseBody()).build()
            }, storage)
            assertTrue(client.currentCredential().token == original.token)
            if (replaced) {
                val newer = valid().copy(token = "new-access", refreshToken = "new-grant")
                storage.saved = newer
                assertEquals(newer, client.currentCredential())
            } else {
                assertFailsWith<ForgeSessionError.RefreshRefused> { client.currentCredential() }
                assertNull(storage.saved)
            }
            assertEquals(1, count.get())
        }
    }

    @Test
    fun sharedAccountAdoptsANewerPairBeforeRenewalAndAfterRefusal() = runBlocking {
        val newer = valid().copy(token = "new-access", refreshToken = "new-grant")
        val storage = SessionStore(newer)
        val count = AtomicInteger()
        val transport = http(gitboy) { _, response ->
            count.incrementAndGet()
            storage.saved = newer
            response.code(400).body(fixture("gitboy/oauth-invalid-grant").response.body.toString().toResponseBody()).build()
        }
        assertEquals(newer, ForgeClient(expiring(), transport, storage).currentCredential())
        storage.saved = expiring().copy(refreshInProgress = "other", refreshStartedAt = Instant.now().toString())
        val writer = async {
            delay(100)
            storage.saved = newer
        }
        withTimeout(3_000) {
            assertEquals(newer, ForgeClient(expiring(), transport, storage).currentCredential())
            writer.await()
        }
        assertEquals(0, count.get())
        storage.saved = expiring()
        assertEquals(newer, ForgeClient(expiring(), transport, storage).currentCredential())
        assertEquals(newer, storage.saved)
        assertEquals(1, count.get())
    }

    @Test
    fun offlineOrLockedStorageStillAllowsRequestsBeforeExpiry() = runBlocking {
        val credential = valid(45)
        val storage = SessionStore(credential).apply { locked = true }
        val renewals = AtomicInteger()
        val reads = AtomicInteger()
        val client = ForgeClient(credential, http(gitboy) { request, response ->
            val record = if (request.method == "POST") {
                if (renewals.incrementAndGet() == 1) throw java.io.IOException("offline")
                fixture("gitboy/oauth-refresh")
            } else {
                val expected = if (reads.incrementAndGet() == 3) "fixture-access-2" else "fixture-access-1"
                assertTrue(request.header("Authorization") == "Bearer $expected")
                fixture("gitboy/user")
            }
            response.code(200).body(record.response.body.toString().toResponseBody()).build()
        }, storage)
        repeat(3) { client.currentUser() }
        assertEquals(2, renewals.get())
        assertEquals(3, reads.get())
    }

    @Test
    fun gatewayFailureRetainsTheGrantAndDefersAnotherAttempt() = runBlocking {
        val credential = valid(45)
        val storage = SessionStore(credential)
        val count = AtomicInteger()
        val client = ForgeClient(credential, http(gitboy) { _, response ->
            count.incrementAndGet()
            response.code(504).body("{}".toResponseBody()).build()
        }, storage)
        repeat(2) { assertTrue(client.currentCredential().token == credential.token) }
        val marker = checkNotNull(storage.saved)
        assertTrue(marker.refreshToken == credential.refreshToken && marker.refreshInProgress != null)
        assertEquals(1, count.get())
    }

    @Test
    fun deviceOptInAndRelativeLifetime() = runBlocking {
        val starts = AtomicInteger()
        val flow = GitboyDeviceFlow(http(gitboy) { request, response ->
            val record = if (request.url.encodedPath.endsWith("code")) {
                val buffer = Buffer()
                checkNotNull(request.body).writeTo(buffer)
                val body = forgeJson.parseToJsonElement(buffer.readUtf8()).obj()
                if (starts.incrementAndGet() == 1) assertTrue("renewable" !in body)
                else assertTrue(body.flag("renewable") == true)
                fixture("gitboy/device-code")
            } else fixture("gitboy/device-renewable")
            response.code(200).body(record.response.body.toString().toResponseBody()).build()
        }, "Mobile", listOf("read:user"))
        flow.requestCode()
        val code = flow.requestCode(renewable = true)
        val credential = (flow.poll(code.deviceCode) as GitboyDeviceFlow.PollState.Authorized).credential
        assertEquals(2, starts.get())
        assertEquals("2099-01-01T01:00:00Z", credential.serverExpiresAt)
        assertTrue(java.time.Duration.between(Instant.now(), checkNotNull(credential.expiresAt.instant())).seconds in 3595..3600)
        assertTrue(credential.refreshToken == "fixture-grant-1")
        val sends = AtomicInteger()
        val client = ForgeClient(credential, http(gitboy) { request, response ->
            when (sends.incrementAndGet()) {
                1 -> response.code(401).body("{}".toResponseBody()).build()
                2 -> {
                    val buffer = Buffer()
                    checkNotNull(request.body).writeTo(buffer)
                    val body = forgeJson.parseToJsonElement(buffer.readUtf8()).obj()
                    assertTrue(body.text("refresh_token") == credential.refreshToken)
                    response.code(200).body(fixture("gitboy/oauth-refresh").response.body.toString().toResponseBody()).build()
                }
                else -> {
                    assertTrue(request.header("Authorization") == "Bearer fixture-access-2")
                    response.code(200).body(fixture("gitboy/user").response.body.toString().toResponseBody()).build()
                }
            }
        })
        client.currentUser()
        assertTrue(client.currentCredential().refreshToken == "fixture-grant-2")
        assertEquals(3, sends.get())
    }

    @Test
    fun onlyOneRetryOnUnauthorizedAndOptionalCommentsPropagateRefusal() = runBlocking {
        val count = AtomicInteger()
        val client = ForgeClient(valid(), http(gitboy) { request, response ->
            val attempt = count.incrementAndGet()
            if (attempt == 2) {
                assertEquals("POST", request.method)
                response.code(200).body(fixture("gitboy/oauth-refresh").response.body.toString().toResponseBody()).build()
            } else {
                if (attempt == 3) assertTrue(request.header("Authorization") == "Bearer fixture-access-2")
                response.code(401).body("{}".toResponseBody()).build()
            }
        })
        assertFailsWith<ForgeError.Unauthorized> { client.currentUser() }
        assertEquals(3, count.get())
        val storage = SessionStore(valid())
        val detail = ForgeClient(checkNotNull(storage.saved), http(gitboy) { request, response ->
            val path = request.url.encodedPath
            if (path.endsWith("comments")) response.code(401).body("{}".toResponseBody()).build()
            else {
                val record = fixture(if (path.endsWith("token")) "gitboy/oauth-invalid-grant" else "gitboy/issue")
                response.code(record.response.status).body(record.response.body.toString().toResponseBody()).build()
            }
        }, storage)
        val repo = ForgeRepo(gitboy, "octo", "app")
        detail.currentCredential()
        storage.locked = true
        assertFailsWith<ForgeSessionError.Storage> { detail.issue(repo, 12) }
        assertFailsWith<ForgeSessionError.RefreshRefused> { detail.issue(repo, 12) }
        assertNull(storage.saved)
    }

    @Test
    fun grantDeadlineAndWaiterCancellationPreserveTheSharedExchange() = runBlocking {
        val started = CompletableDeferred<Long>()
        val release = CountDownLatch(1)
        val count = AtomicInteger()
        val transport = ForgeHttp(gitboy, OkHttpClient.Builder().addInterceptor { chain ->
            count.incrementAndGet()
            started.complete(chain.call().timeout().timeoutNanos())
            if (!release.await(4, TimeUnit.SECONDS)) throw java.io.IOException("Timed out waiting to release exchange")
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).message("fixture").code(200)
                .body(fixture("gitboy/oauth-refresh").response.body.toString().toResponseBody()).build()
        }.build())
        assertFailsWith<java.net.SocketTimeoutException> {
            transport.exchange(emptyMap(), ForgeCredential.Source.deviceFlow,
                started = System.nanoTime() - TimeUnit.SECONDS.toNanos(21))
        }
        assertEquals(0, count.get())
        val storage = SessionStore(expiring())
        val client = ForgeClient(expiring(), transport, storage)
        val waiter = async { client.currentCredential() }
        try {
            assertEquals(TimeUnit.SECONDS.toNanos(20), withTimeout(2_000) { started.await() })
            waiter.cancel()
            withTimeout(1_000) { waiter.join() }
            assertTrue(waiter.isCancelled)
        } finally {
            release.countDown()
        }
        val credential = withTimeout(2_000) { client.currentCredential() }
        assertTrue(credential.refreshToken == "fixture-grant-2")
        assertEquals(credential, storage.saved)
        assertEquals(1, count.get())
    }

    @Test
    fun removalDuringRenewalDoesNotResurrectTheAccount() = runBlocking {
        val storage = SessionStore(expiring())
        val client = ForgeClient(expiring(), http(gitboy) { _, response ->
            storage.saved = null
            response.code(200).body(fixture("gitboy/oauth-refresh").response.body.toString().toResponseBody()).build()
        }, storage)
        assertFailsWith<ForgeSessionError.SignedOut> { client.currentCredential() }
        assertNull(storage.saved)
    }

    @Test
    fun freshCacheReadsAreThrottledAnd401AlwaysChecksForReplacement() = runBlocking {
        val first = valid()
        val newer = first.copy(token = "second", refreshToken = "next")
        val storage = SessionStore(first)
        val count = AtomicInteger()
        val client = ForgeClient(first, http(gitboy) { request, response ->
            if (count.incrementAndGet() == 1) {
                storage.saved = newer
                response.code(401).body("{}".toResponseBody()).build()
            } else {
                assertTrue(request.header("Authorization") == "Bearer second")
                response.code(200).body(fixture("gitboy/user").response.body.toString().toResponseBody()).build()
            }
        }, storage)
        repeat(2) { assertEquals(first, client.currentCredential()) }
        assertEquals(1, storage.reads.get())
        client.currentUser()
        assertEquals(newer, client.currentCredential())
        assertEquals(2, storage.reads.get())
        assertEquals(2, count.get())
    }

    @Test
    fun adoptedExpiredCredentialIsRenewedBeforeReturningEvenAfterRefusal() = runBlocking {
        for (refused in listOf(false, true)) {
            val old = expiring().copy(token = "old", refreshToken = "old-grant")
            val storage = SessionStore(if (refused) old else expiring())
            val count = AtomicInteger()
            val client = ForgeClient(old, http(gitboy) { request, response ->
                val buffer = Buffer()
                checkNotNull(request.body).writeTo(buffer)
                val grant = forgeJson.parseToJsonElement(buffer.readUtf8()).obj().text("refresh_token")
                val record = if (count.incrementAndGet() == 1 && refused) {
                    assertTrue(grant == old.refreshToken)
                    storage.saved = expiring()
                    fixture("gitboy/oauth-invalid-grant")
                } else {
                    assertTrue(grant == expiring().refreshToken)
                    fixture("gitboy/oauth-refresh")
                }
                response.code(record.response.status).body(record.response.body.toString().toResponseBody()).build()
            }, storage)
            val result = client.currentCredential()
            assertTrue(!result.isExpired() && result.refreshToken == "fixture-grant-2")
            assertEquals(result, storage.saved)
            assertEquals(if (refused) 2 else 1, count.get())
        }
    }

    @Test
    fun optionalCommentsPropagateGatewayFailureDuringRenewal() = runBlocking {
        val calls = AtomicInteger()
        val client = ForgeClient(valid(), http(gitboy) { request, response ->
            calls.incrementAndGet()
            when {
                request.url.encodedPath.endsWith("comments") -> response.code(401).body("{}".toResponseBody()).build()
                request.url.encodedPath.endsWith("token") -> response.code(502).body("{}".toResponseBody()).build()
                else -> response.code(200).body(fixture("gitboy/issue").response.body.toString().toResponseBody()).build()
            }
        })
        assertFailsWith<ForgeError.Server> { client.issue(ForgeRepo(gitboy, "octo", "app"), 12) }
        assertEquals(3, calls.get())
    }

    @Test
    fun knownExpiryWarnsBeforeTheBoundaryWithoutAGrant() = runBlocking {
        val expiry = java.time.Instant.now().plusSeconds(45)
        val credential = ForgeCredential(gitboy, fakeToken, expiresAt = expiry.toString())
        assertTrue(!credential.expiresSoon(at = expiry.minusSeconds(61)))
        assertTrue(credential.expiresSoon(at = expiry.minusSeconds(60)))
        assertTrue(credential.isExpired(expiry))
        val warning = kotlinx.coroutines.CompletableDeferred<java.time.Instant>()
        val client = ForgeClient(credential, store = null) { warning.complete(it) }
        assertEquals(credential, client.currentCredential())
        assertEquals(expiry, withTimeout(2_000) { warning.await() })
        client.close()
    }

    @kotlinx.serialization.Serializable
    private enum class LegacySource { personalToken, deviceFlow }

    @kotlinx.serialization.Serializable
    private data class LegacyCredential(val source: LegacySource)

    private class SessionStore(@Volatile var saved: ForgeCredential?) : ForgeCredentialStore {
        val reads = AtomicInteger()
        var failOnce = false
        var failVerification = false
        var locked = false
        override suspend fun save(credential: ForgeCredential) {
            if (failOnce && credential.refreshToken == "fixture-grant-2") {
                failOnce = false
                throw java.io.IOException("Write failed")
            }
            saved = credential
            if (failVerification && credential.refreshInProgress != null) {
                failVerification = false
                locked = true
                throw java.io.IOException("Unverified write")
            }
        }
        override suspend fun read(host: ForgeHost) = saved?.takeIf { it.host == host }
        override suspend fun read(account: ForgeAccountID): ForgeCredential? {
            reads.incrementAndGet()
            if (locked) {
                locked = false
                throw java.io.IOException("Locked")
            }
            return saved?.takeIf { it.account() == account }
        }
        override suspend fun accounts(host: ForgeHost?) = listOfNotNull(saved?.account())
        override suspend fun setDefault(account: ForgeAccountID) = Unit
        override suspend fun remove(account: ForgeAccountID) { saved = null }
        override suspend fun delete(host: ForgeHost) { saved = null }
    }

    private fun fixture(name: String) = ContractFixture.load(name)

    private fun client(host: ForgeHost, vararg fixtures: ContractFixture): ForgeClient =
        ForgeClient(ForgeCredential(host, fakeToken), transport(host, *fixtures))

    private fun transport(host: ForgeHost, vararg fixtures: ContractFixture): ForgeHttp = http(host) { request, response ->
        val fixture = fixtures.firstOrNull { record ->
            val expected = "https://fixture.example${record.request.path}".toHttpUrl()
            request.method == record.request.method && request.url.encodedPath == expected.encodedPath &&
                expected.queryParameterNames.all { request.url.queryParameter(it) == expected.queryParameter(it) }
        } ?: error("No fixture for ${request.method} ${request.url.encodedPath}.")
        assertEquals(host.apiBase.host, request.url.host)
        if (request.url.encodedPath.startsWith("/api/v1/auth/device/")) {
            assertNull(request.header("Authorization"))
            assertTrue(request.body != null)
        } else assertEquals("Bearer $fakeToken", request.header("Authorization"))
        response.code(fixture.response.status)
            .body(fixture.response.body.toString().toResponseBody(jsonMediaType)).build()
    }

    private fun http(
        host: ForgeHost, responder: (okhttp3.Request, Response.Builder) -> Response,
    ): ForgeHttp = ForgeHttp(host, OkHttpClient.Builder().callTimeout(5, TimeUnit.SECONDS).addInterceptor { chain ->
        val request = chain.request()
        try {
            responder(request, Response.Builder().request(request).protocol(Protocol.HTTP_1_1).message("fixture"))
        } catch (failure: Throwable) {
            throw java.io.IOException("Fixture request failed.", failure)
        }
    }.build())

    private companion object {
        const val fakeToken = "fixture-token"
        val gitboy = ForgeHost.gitboy("gitboy.example.com")
        val scope = ForgeRunnerScope.Repo("octo", "app")
        val jsonMediaType = "application/json".toMediaType()
        val forgeJsonPoll = kotlinx.serialization.json.Json(forgeJson) { classDiscriminator = "kind" }
    }
}
