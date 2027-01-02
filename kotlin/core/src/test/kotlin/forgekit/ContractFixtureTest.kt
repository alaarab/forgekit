package forgekit

import java.time.Instant
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.decodeFromJsonElement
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
import kotlin.test.assertFalse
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
            for (answer in listOfNotNull(record.response, record.legacy)) {
                val poll = GitboyDeviceFlow(transport(gitboy, record.copy(response = answer)), "ForgeKit Test", emptyList())
                val result = poll.poll("device-1")
                val json = forgeJsonPoll.encodeToJsonElement<GitboyDeviceFlow.PollState>(result)
                record.assertModel(json)
            }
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
    fun combinedFleetPreservesScopesAndFallsBackOnOlderServers() = runBlocking {
        val fleet = fixture("gitboy/fleet")
        val forge: Forge = client(gitboy, fleet)
        val rows = forge.runnerFleet()
        fleet.assertModel(forgeJson.encodeToJsonElement(rows))
        assertEquals(listOf(ForgeRunnerScope.Mine, ForgeRunnerScope.Org("acme"), scope, ForgeRunnerScope.Global),
            rows.map { it.scope })
        assertFailsWith<ForgeError.Unsupported> { forge.remove(rows.last()) }
        val account = rows[1]
        assertEquals("acme", account.unverifiedAccount)
        assertTrue(assertFailsWith<ForgeError.Unsupported> { forge.setPaused(true, account) }
            .message.orEmpty().contains("account kind"))
        assertTrue(assertFailsWith<ForgeError.Unsupported> { forge.remove(account) }
            .message.orEmpty().contains("account kind"))

        val missing = fixture("gitboy/fleet-legacy")
        val organization = fixture("gitboy/org-runners-legacy")
        val repository = fixture("gitboy/repo-runners-legacy")
        val old = client(gitboy, missing, fixture("gitboy/runners"), organization, repository)
        val repo = ForgeRunnerScope.Repo("acme", "app")
        val org = ForgeRunnerScope.Org("acme")
        organization.assertModel(forgeJson.encodeToJsonElement(old.runners(org)))
        repository.assertModel(forgeJson.encodeToJsonElement(old.runners(repo)))
        val personal = old.runnerFleet()
        assertEquals(listOf("run-1"), personal.map { it.runnerID })
        assertEquals(ForgeRunnerScope.Mine, personal.single().scope)
        val fallback = old.runnerFleet(listOf(ForgeRunnerScope.Mine, org, repo))
        missing.assertModel(forgeJson.encodeToJsonElement(fallback))
        assertEquals(listOf("run-1", "run-2", "run-3", "run-4"), fallback.map { it.runnerID })
        assertEquals(listOf(ForgeRunnerScope.Mine, org, repo, ForgeRunnerScope.Global), fallback.map { it.scope })
        val reversed = old.runnerFleet(listOf(repo, org, ForgeRunnerScope.Mine))
        assertEquals(listOf("run-2", "run-3", "run-4", "run-1"), reversed.map { it.runnerID })
        assertEquals(listOf(org, repo, ForgeRunnerScope.Global, ForgeRunnerScope.Mine), reversed.map { it.scope })
        assertTrue(reversed.all { it.unverifiedAccount == null })
        val removal = organization.copy(request = ContractFixture.Request("DELETE", "/api/v1/orgs/acme/runners/run-2"))
        client(gitboy, removal).remove(reversed.first())
        val denied = fixture("gitboy/error-runner-scope")
        val restricted = client(gitboy, denied.copy(request = fleet.request))
        assertEquals("read:repo", assertFailsWith<ForgeError.MissingScope> { restricted.runnerFleet() }.scope)
    }

    @Test
    fun sessionReadinessOverridesTheLegacyWindowInBothDirections() = runBlocking {
        val legacy = fixture("gitboy/runners-legacy")
        val old = client(gitboy, legacy).runners(ForgeRunnerScope.Mine)
        legacy.assertModel(forgeJson.encodeToJsonElement(old))
        assertNull(old.single().canStartSession)
        val now = Instant.now()
        val forge = ForgeClient(ForgeCredential(gitboy, fakeToken), http(gitboy) { _, response ->
            val body = """[
                {"id":"r1","status":"online","last_seen_at":"$now","agent_harnesses":["codex"],"can_start_session":false},
                {"id":"r2","status":"online","agent_harnesses":["codex"],"can_start_session":true},
                {"id":"r3","status":"online","last_seen_at":"$now","agent_harnesses":["codex"]},
                {"id":"r4","status":"online","last_seen_at":"${now.minusSeconds(90)}","agent_harnesses":["codex"]},
                {"id":"r5","status":"paused","last_seen_at":"$now","agent_harnesses":["codex"]}
            ]"""
            response.code(200).body(body.toResponseBody(jsonMediaType)).build()
        })
        val rows = forge.runners(ForgeRunnerScope.Mine)
        assertEquals(listOf(false, true, true, false, false), rows.computers().map { it.isOnline })
        assertEquals(listOf(true, false, true, true, true), rows.map { it.isOnline })
    }

    @Test
    fun savedRunnersWithoutStatusUseTheirFlagsAndHeartbeat() {
        val now = Instant.now()
        val runner = ForgeRunner(gitboy, ForgeRunnerScope.Mine, "r1", "runner-1", isOnline = true,
            lastSeenAt = now.minusSeconds(10).toString(), agentHarnesses = listOf("codex"))
        val saved = forgeJson.encodeToJsonElement(runner).obj()
        val restored = forgeJson.decodeFromJsonElement<ForgeRunner>(JsonObject(saved - "status" - "canStartSession"))
        val rows = listOf(restored, restored.copy(isPaused = true), restored.copy(isOnline = false),
            restored.copy(lastSeenAt = now.minusSeconds(90).toString()), restored.copy(status = "offline"),
            restored.copy(canStartSession = false), restored.copy(isPaused = true, canStartSession = true))
        assertEquals(listOf(true, false, false, false, false, false, true), rows.computers().map { it.isOnline })
    }

    @Test
    fun wholeRunUsesOnlyTheSupportedRouteOnFinishedPipelines() = runBlocking {
        val repo = ForgeRepo(gitboy, "octo", "app")
        val support = fixture("gitboy/rerun-support")
        val finished = fixture("gitboy/pipeline-finished")
        val rerun = fixture("gitboy/pipeline-rerun")
        val submissions = AtomicInteger()
        val http = transport(gitboy, support, finished, rerun, fixture("gitboy/pipeline")) { request ->
            if (request.method == "POST" && request.url.encodedPath == "/api/v1/repos/octo/app/pipelines/8/rerun") {
                submissions.incrementAndGet()
            }
        }
        val forge = ForgeClient(ForgeCredential(gitboy, fakeToken), http)
        assertFalse(forge.capabilities.rerunWholeRun)
        assertFalse(forge.run(repo, "8").canRerunAll)
        support.assertModel(forgeJson.encodeToJsonElement(forge.checkRerunSupport(repo)))
        assertTrue(forge.capabilities.rerunWholeRun)
        assertFalse(forge.run(repo, "7").canRerunAll)
        val detail = forge.run(repo, "8")
        finished.assertModel(forgeJson.encodeToJsonElement(detail))
        forge.perform(ForgeRunAction.rerunAll, detail.run)
        assertEquals(1, submissions.get())
        rerun.assertModel(forgeJson.encodeToJsonElement(forge.capabilities.rerunWholeRun))

        val missing = fixture("gitboy/rerun-legacy")
        val old = client(gitboy, missing, finished)
        missing.assertModel(forgeJson.encodeToJsonElement(old.checkRerunSupport(repo)))
        assertFalse(old.capabilities.rerunWholeRun)
        assertFalse(old.run(repo, "8").canRerunAll)
        assertFailsWith<ForgeError.Unsupported> { old.perform(ForgeRunAction.rerunAll, detail.run) }

        val conflict = rerun.copy(response = ContractFixture.Response(409,
            forgeJson.parseToJsonElement("""{"error":"Pipeline has not finished","code":"conflict"}""")))
        val busy = client(gitboy, support, conflict)
        busy.checkRerunSupport(repo)
        assertEquals("conflict", assertFailsWith<ForgeError.Conflict> {
            busy.perform(ForgeRunAction.rerunAll, detail.run)
        }.code)
        assertTrue(busy.capabilities.rerunWholeRun)
    }

    @Test
    fun rerunCheckPreservesScopeErrorsAndDistinguishesDeletedPipelines() = runBlocking {
        val repo = ForgeRepo(gitboy, "octo", "app")
        val support = fixture("gitboy/rerun-support")
        val denied = support.copy(response = ContractFixture.Response(403,
            forgeJson.parseToJsonElement("""{"error":"Token requires write:repo","code":"token_scope_required"}""")))
        val restricted: Forge = client(gitboy, denied)
        assertEquals("write:repo", assertFailsWith<ForgeError.MissingScope> { restricted.checkRerunSupport(repo) }.scope)
        assertFalse(restricted.capabilities.rerunWholeRun)

        val action = fixture("gitboy/pipeline-rerun")
        val deleted = action.copy(response = ContractFixture.Response(404,
            forgeJson.parseToJsonElement("""{"error":"Pipeline not found","code":"not_found"}""")))
        val forge = client(gitboy, support, fixture("gitboy/pipeline-finished"), deleted)
        forge.checkRerunSupport(repo)
        val run = forge.run(repo, "8").run
        assertFailsWith<ForgeError.NotFound> { forge.perform(ForgeRunAction.rerunAll, run) }
        assertTrue(forge.capabilities.rerunWholeRun)

        val missing = action.copy(response = fixture("gitboy/rerun-legacy").response)
        val generic = client(gitboy, support, missing)
        generic.checkRerunSupport(repo)
        assertFailsWith<ForgeError.NotFound> { generic.perform(ForgeRunAction.rerunAll, run) }
        assertTrue(generic.capabilities.rerunWholeRun)
        val downgraded = client(gitboy, support, missing.copy(response = missing.response.copy(status = 405)))
        downgraded.checkRerunSupport(repo)
        assertFailsWith<ForgeError.Unsupported> { downgraded.perform(ForgeRunAction.rerunAll, run) }
        assertFalse(downgraded.capabilities.rerunWholeRun)
    }

    @Test
    fun rerunSupportSurvivesRepository404ButNot405() = runBlocking {
        val repo = ForgeRepo(gitboy, "octo", "app")
        val other = repo.copy(name = "other")
        val support = fixture("gitboy/rerun-support")
        val missing = fixture("gitboy/rerun-legacy").copy(request =
            ContractFixture.Request("POST", "/api/v1/repos/octo/other/pipelines/0/rerun"))
        val disabled = missing.copy(request = ContractFixture.Request("POST", "/api/v1/repos/octo/off/pipelines/0/rerun"),
            response = missing.response.copy(status = 405))
        val forge = client(gitboy, support, missing, disabled, fixture("gitboy/pipeline-finished"))
        assertTrue(forge.checkRerunSupport(repo))
        assertFalse(forge.checkRerunSupport(other))
        assertTrue(forge.capabilities.rerunWholeRun)
        assertTrue(forge.run(repo, "8").canRerunAll)
        assertFalse(forge.checkRerunSupport(repo.copy(name = "off")))
        assertFalse(forge.capabilities.rerunWholeRun)
    }

    @Test
    fun reviewHistoryUsesItsOwnRouteAndOnlyFallsBackWhenMissing() = runBlocking {
        val repo = ForgeRepo(gitboy, "octo", "app")
        val pull = fixture("gitboy/pull")
        val reviews = fixture("gitboy/pull-reviews")
        val forge = client(gitboy, pull, reviews, fixture("gitboy/pull-pipelines"), fixture("gitboy/pull-pipeline"))
        reviews.assertModel(forgeJson.encodeToJsonElement(forge.pullReviews(repo, 7)))
        reviews.assertModel(forgeJson.encodeToJsonElement(forge.pullRequest(repo, 7).reviews))
        val missing = fixture("gitboy/pull-reviews-legacy")
        missing.assertModel(forgeJson.encodeToJsonElement(client(gitboy, missing, pull).pullReviews(repo, 7)))
        val denied = fixture("gitboy/error-runner-scope").copy(request = reviews.request)
        assertEquals("read:repo", assertFailsWith<ForgeError.MissingScope> {
            client(gitboy, denied, pull).pullReviews(repo, 7)
        }.scope)
        val fallback = client(gitboy, denied, pull, fixture("gitboy/pull-pipelines"), fixture("gitboy/pull-pipeline"))
        missing.assertModel(forgeJson.encodeToJsonElement(fallback.pullRequest(repo, 7).reviews))
        val deniedDetail = denied.copy(request = pull.request)
        assertEquals("read:repo", assertFailsWith<ForgeError.MissingScope> {
            client(gitboy, missing, deniedDetail).pullReviews(repo, 7)
        }.scope)
        val empty = reviews.copy(response = ContractFixture.Response(200, forgeJson.parseToJsonElement("[]")))
        assertTrue(client(gitboy, pull, empty, fixture("gitboy/pull-pipelines"), fixture("gitboy/pull-pipeline"))
            .pullRequest(repo, 7).reviews.isEmpty())
    }

    @Test
    fun embeddedReviewsSurviveFailedAndMalformedHistoryPages() = runBlocking {
        val repo = ForgeRepo(gitboy, "octo", "app")
        val pull = fixture("gitboy/pull")
        val history = fixture("gitboy/pull-reviews")
        for (failure in listOf("server", "timeout", "bad page", "bad cursor")) {
            val calls = AtomicInteger()
            val forge = ForgeClient(ForgeCredential(gitboy, fakeToken), http(gitboy) { request, response ->
                response.code(200)
                val body = when (request.url.pathSegments.last()) {
                    "7" -> pull.response.body.toString()
                    "pipelines" -> "[]"
                    "reviews" -> {
                        calls.incrementAndGet()
                        when (failure) {
                            "server" -> {
                                response.code(500)
                                "{}"
                            }
                            "timeout" -> throw java.net.SocketTimeoutException()
                            "bad cursor" -> """{"items":[],"next_cursor":false}"""
                            else -> if (request.url.queryParameter("cursor") == null) {
                                """{"items":${history.response.body},"next_cursor":"next"}"""
                            } else """{"items":"bad"}"""
                        }
                    }
                    else -> error("Unexpected request")
                }
                response.body(body.toResponseBody(jsonMediaType)).build()
            })
            val detail = forge.pullRequest(repo, 7)
            assertEquals(listOf(ForgeReview.State.approved), detail.reviews.map { it.state })
            assertEquals(if (failure == "bad page") 2 else 1, calls.get())
        }
    }

    @Test
    fun reviewHistoryFollowsOpaqueCursorsAndRejectsCycles() = runBlocking {
        val repo = ForgeRepo(gitboy, "octo", "app")
        val reviews = fixture("gitboy/pull-reviews").response.body.rows()
        fun paged(repeatCursor: Boolean) = ForgeClient(ForgeCredential(gitboy, fakeToken), http(gitboy) { request, response ->
            assertEquals("/api/v1/repos/octo/app/pulls/7/reviews", request.url.encodedPath)
            assertEquals("true", request.url.queryParameter("paginated"))
            assertEquals("100", request.url.queryParameter("limit"))
            val body = when (request.url.queryParameter("cursor")) {
                null -> """{"items":[${reviews[0]}],"next_cursor":"a+b"}"""
                "a+b" -> if (repeatCursor) """{"items":[],"next_cursor":"a+b"}"""
                    else """{"items":[${reviews[1]}],"next_cursor":null}"""
                else -> error("Unexpected cursor")
            }
            response.code(200).body(body.toResponseBody(jsonMediaType)).build()
        })
        assertEquals(listOf(ForgeReview.State.approved, ForgeReview.State.changesRequested),
            paged(false).pullReviews(repo, 7).map { it.state })
        assertFailsWith<ForgeError.InvalidResponse> { paged(true).pullReviews(repo, 7) }
        Unit
    }

    @Test
    fun githubStartupFailureWithoutJobsOnlyAllowsRerunningAll() = runBlocking {
        val repo = ForgeRepo(ForgeHost.github, "octo", "app")
        val client = ForgeClient(ForgeCredential(repo.host, fakeToken), http(repo.host) { request, response ->
            val body = if (request.url.encodedPath.endsWith("/jobs")) """{"jobs":[]}"""
            else """{"id":7,"status":"completed","conclusion":"startup_failure"}"""
            response.code(200).body(body.toResponseBody(jsonMediaType)).build()
        })
        val detail = client.run(repo, "7")
        assertEquals(ForgeRunStatus.failed, detail.run.status)
        assertTrue(detail.canRerunAll)
        assertFalse(detail.canRetryFailed)
        assertFalse(detail.canCancel)
    }

    @Test
    fun githubRunActionsDistinguishApprovalFromCompletedActionRequired() = runBlocking {
        val repo = ForgeRepo(ForgeHost.github, "octo", "app")
        for (completed in listOf(false, true)) {
            val run = if (completed) """{"id":7,"status":"completed","conclusion":"action_required"}"""
            else """{"id":7,"status":"waiting","conclusion":null}"""
            val client = ForgeClient(ForgeCredential(repo.host, fakeToken), http(repo.host) { request, response ->
                val body = if (request.url.encodedPath.endsWith("/jobs")) """{"jobs":[]}""" else run
                response.code(200).body(body.toResponseBody(jsonMediaType)).build()
            })
            val detail = client.run(repo, "7")
            assertEquals(ForgeRunStatus.waiting, detail.run.status)
            assertEquals(!completed, detail.canCancel)
            assertEquals(completed, detail.canRerunAll)
        }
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
        val forge = client(gitboy, run, issue, comments, pulls, checks, diff, pullPipeline,
            fixture("gitboy/pull-reviews-legacy"))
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
                    "reviews" -> fixture("gitboy/pull-reviews").response.body.toString()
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
        for (answer in listOf(denied.response, checkNotNull(denied.legacy))) {
            val error = assertFailsWith<ForgeError.Unauthorized> {
                client(gitboy, denied.copy(response = answer)).currentUser()
            }
            assertEquals(denied.expected.obj().text("message"), error.message)
            assertEquals(answer.body.obj().text("code"), error.code)
        }
        val scope = fixture("gitboy/error-issues-scope")
        for (answer in listOf(scope.response, checkNotNull(scope.legacy))) {
            val error = assertFailsWith<ForgeError.MissingScope> {
                client(gitboy, scope.copy(response = answer)).issues(repo)
            }
            assertEquals(scope.expected.obj().text("scope"), error.scope)
            assertEquals(answer.body.obj().text("code"), error.code)
        }
        val forbidden = fixture("gitboy/error-forbidden")
        assertEquals("forbidden", assertFailsWith<ForgeError.Unauthorized> {
            client(gitboy, forbidden).issues(repo)
        }.code)
        val admin = fixture("github/error-runner-admin")
        assertEquals(admin.expected.obj().text("message"),
            assertFailsWith<ForgeError.Unauthorized> { client(ForgeHost.github, admin).runners(Companion.scope) }.message)
    }

    @Test
    fun gitboyCodesTakePrecedenceOverLegacyFields() = runBlocking {
        fun changed(name: String, code: String, error: String): ContractFixture {
            val record = fixture("gitboy/$name")
            val body = buildJsonObject {
                put("code", code)
                put("error", error)
            }
            return record.copy(response = record.response.copy(body = body))
        }
        val repo = ForgeRepo(gitboy, "octo", "app")
        val issues = changed("error-issues-scope", "token_scope_required", "Permission denied")
        assertEquals("", assertFailsWith<ForgeError.MissingScope> {
            client(gitboy, issues).issues(repo)
        }.scope)
        for (code in listOf("forbidden", "future_code")) {
            val record = changed("error-forbidden", code, "Token requires read:issue")
            assertEquals(code, assertFailsWith<ForgeError.Unauthorized> {
                client(gitboy, record).issues(repo)
            }.code)
        }
        val device = changed("device-access-denied", "access_denied", "authorization_pending")
        val flow = GitboyDeviceFlow(transport(gitboy, device), "ForgeKit Test", emptyList())
        assertEquals(GitboyDeviceFlow.PollState.Denied, flow.poll("device-1"))
    }

    @Test
    fun codedScopeNamesComeFromTheResponseOnEveryWrite() = runBlocking {
        val personal = fixture("gitboy/runners")
        val runner = client(gitboy, personal).runners(ForgeRunnerScope.Mine).single()
        for ((body, name) in listOf(
            """{"code":"token_scope_required","required_scope":"write:ci","error":"Token requires read:repo"}""" to "write:ci",
            """{"code":"token_scope_required","error":"Token requires write:user"}""" to "write:user",
            """{"code":"token_scope_required","error":"Token requires a permission"}""" to "",
            """{"code":"token_scope_required","error":"Token requires read:issue extra"}""" to "",
            """{"code":"token_scope_required","error":"Token requires :issue"}""" to "",
            """{"code":"token_scope_required","error":"Denied"}""" to "",
        )) {
            val forge = ForgeClient(ForgeCredential(gitboy, fakeToken), http(gitboy) { _, response ->
                response.code(403).body(body.toResponseBody(jsonMediaType)).build()
            })
            assertEquals(name, assertFailsWith<ForgeError.MissingScope> { forge.setPaused(true, runner) }.scope)
            assertEquals(name, assertFailsWith<ForgeError.MissingScope> { forge.markAllRead() }.scope)
            assertEquals(name, assertFailsWith<ForgeError.MissingScope> {
                forge.setWatching(true, ForgeRepo(gitboy, "octo", "app"))
            }.scope)
        }
    }

    @Test
    fun unknownDeviceCodesKeepTheHttpError() = runBlocking {
        fun flow(body: String): GitboyDeviceFlow {
            val transport = http(gitboy) { _, response ->
                response.code(400).body(body.toResponseBody(jsonMediaType)).build()
            }
            return GitboyDeviceFlow(transport, "ForgeKit Test", emptyList())
        }
        val invalid = assertFailsWith<ForgeError.Server> {
            flow("""{"code":"validation_failed","error":"Validation failed","details":[]}""").poll("")
        }
        assertEquals(400, invalid.status)
        assertEquals("validation_failed", invalid.code)
        assertEquals("Validation failed", invalid.message)
        val rejected = assertFailsWith<ForgeError.Server> {
            flow("""{"code":"future_code","error":"authorization_pending","error_description":"Rejected"}""").poll("device-1")
        }
        assertEquals(400, rejected.status)
        assertEquals("future_code", rejected.code)
        assertEquals("Rejected", rejected.message)
        assertFailsWith<ForgeError.InvalidResponse> { flow("""{"error":"unknown"}""").poll("device-1") }
        Unit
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

    @Test
    fun releasedCapabilitySignaturesRemainAvailable() {
        val type = ForgeCapabilities::class.java
        assertTrue(type.declaredConstructors.any { it.parameterCount == 19 && it.isSynthetic })
        assertTrue(type.declaredMethods.any { it.name == "copy" && it.parameterCount == 17 })
        assertTrue(type.declaredMethods.any { it.name == "copy\$default" && it.parameterCount == 20 })
    }

    @Test
    fun cancellationAfterSendingAReplyStaysCancellation() = runBlocking {
        val host = ForgeHost.github
        val sent = CompletableDeferred<Unit>()
        val release = CountDownLatch(1)
        val calls = AtomicInteger()
        val forge = ForgeClient(ForgeCredential(host, fakeToken), http(host) { req, res ->
            calls.incrementAndGet()
            req.body!!.writeTo(Buffer())
            sent.complete(Unit)
            check(release.await(4, TimeUnit.SECONDS)) { "Timed out waiting to release reply" }
            res.code(200).body("""{"data":{"addPullRequestReviewThreadReply":{"comment":{"id":"b"}}}}""".toResponseBody()).build()
        })
        val writer = async {
            assertFailsWith<CancellationException> { forge.reply("t1", "Hi") }
        }
        try {
            withTimeout(2_000) { sent.await() }
            writer.cancel()
            withTimeout(1_000) { writer.join() }
            assertTrue(writer.isCancelled)
            assertEquals(1, calls.get())
        } finally {
            release.countDown()
        }
    }

    @Test
    fun lostReviewAnswersAndTimeoutsAreUncertain() = runBlocking {
        val host = ForgeHost.github
        var calls = 0
        val forge = ForgeClient(ForgeCredential(host, fakeToken), http(host) { req, res ->
            assertTrue(req.body!!.isOneShot())
            req.body!!.writeTo(Buffer())
            assertFailsWith<java.io.IOException> { req.body!!.writeTo(Buffer()) }
            calls++
            if (calls == 1) throw java.io.IOException("lost")
            res.code(408).body("".toResponseBody()).build()
        })
        assertFailsWith<ForgeSubmissionUncertain> { forge.reply("t1", "Hi") }
        assertFailsWith<ForgeSubmissionUncertain> { forge.setReviewThreadResolved("t1", true) }
        assertEquals(2, calls)
    }

    @Test
    fun rejectRedirectAndMalformedMutationAnswers() = runBlocking {
        val host = ForgeHost.github
        var calls = 0
        val forge = ForgeClient(ForgeCredential(host, fakeToken), http(host) { _, res ->
            when (++calls) {
                1 -> res.code(302).header("Location", "/moved").body("".toResponseBody()).build()
                2 -> res.code(200).body("""{"data":{"addPullRequestReviewThreadReply":{"comment":{"id":" "}}}}""".toResponseBody()).build()
                else -> res.code(200).body("""{"data":{"resolveReviewThread":{"thread":{"id":"t","isResolved":1}}}}""".toResponseBody()).build()
            }
        })
        assertFailsWith<ForgeError.RedirectRejected> { forge.reply("t", "Hi") }
        assertFailsWith<ForgeSubmissionUncertain> { forge.reply("t", "Hi") }
        assertFailsWith<ForgeSubmissionUncertain> { forge.setReviewThreadResolved("t", true) }
        assertEquals(3, calls)
    }

    @Test
    fun partialReplyErrorsLeaveSubmissionUncertain() = runBlocking {
        val host = ForgeHost.github
        var calls = 0
        val forge = ForgeClient(ForgeCredential(host, fakeToken), http(host) { _, res ->
            calls++
            val answer = """{"data":{"addPullRequestReviewThreadReply":{"comment":null}},
                "errors":[{"message":"Unavailable","path":["addPullRequestReviewThreadReply","comment","id"]}]}"""
            res.code(200).body(answer.toResponseBody(jsonMediaType)).build()
        })
        assertFailsWith<ForgeSubmissionUncertain> { forge.reply("t", "Hi") }
        assertEquals(1, calls)
    }

    @Test
    fun pullDiffNeedsOnlyPullRequestReadAccess() = runBlocking {
        val repo = ForgeRepo(ForgeHost.github, "fernfox", "grove")
        var calls = 0
        val forge = ForgeClient(ForgeCredential(repo.host, fakeToken), http(repo.host) { req, res ->
            calls++
            assertEquals("GET", req.method)
            assertEquals("/repos/fernfox/grove/pulls/7", req.url.encodedPath)
            assertEquals("application/vnd.github.diff", req.header("Accept"))
            res.code(200).body("patch".toResponseBody()).build()
        })
        val diff = forge.pullDiff(repo, 7)
        assertEquals("patch", diff.text)
        assertNull(diff.headSHA)
        assertEquals(1, calls)
    }

    @Test
    fun lineCommentsShareOnePinnedReview() = runBlocking {
        val repo = ForgeRepo(ForgeHost.github, "fernfox", "grove")
        val calls = mutableListOf<String>()
        val head = "b".repeat(40)
        val base = "a".repeat(40)
        var sha = head
        var posted: JsonObject? = null
        var answer = """{"id":1,"commit_id":"$head","state":"CHANGES_REQUESTED"}"""
        val forge: Forge = ForgeClient(ForgeCredential(repo.host, fakeToken), http(repo.host) { req, res ->
            calls += req.method + " " + req.url.encodedPath
            val content = when {
                req.method == "POST" -> {
                    assertTrue(req.body!!.isOneShot())
                    posted = forgeJson.parseToJsonElement(Buffer().apply { req.body!!.writeTo(this) }.readUtf8()).obj()
                    answer
                }
                req.url.encodedPath.endsWith("/compare/$base...$head") -> "patch"
                else -> """{"head":{"sha":"$sha"},"base":{"sha":"$base"}}"""
            }
            res.code(200).body(content.toResponseBody(jsonMediaType)).build()
        })
        val diff = forge.reviewDiff(repo, 7)
        assertEquals(head, diff.headSHA)
        assertEquals("patch", diff.text)
        calls.clear()
        val comments = listOf(
            ForgeLineComment(ForgeReviewPosition(diff, oldPath = "leaf", oldLine = 4, baseSHA = base, startSHA = head), "Deleted"),
            ForgeLineComment(ForgeReviewPosition(diff, "old", "leaf", 8, 9, base, head), "Range", newStartLine = 6),
        )
        assertTrue(forge.supportsLineComments)
        assertFailsWith<ForgeError.Validation> {
            forge.review(repo, 7, ForgeReviewVerdict.comment, "", listOf(
                ForgeLineComment(ForgeReviewPosition(ForgePullDiff("patch"), newPath = "a", newLine = 1), "Hi")))
        }
        assertFailsWith<ForgeError.Validation> {
            val other = ForgeReviewPosition(ForgePullDiff("patch", "other"), newPath = "a", newLine = 1)
            forge.review(repo, 7, ForgeReviewVerdict.comment, "", comments + ForgeLineComment(other, "Hi"))
        }
        assertTrue(calls.isEmpty())
        sha = "moved"
        assertFailsWith<ForgeError.Conflict> {
            forge.review(repo, 7, ForgeReviewVerdict.comment, "Notes", comments)
        }
        assertEquals(listOf("GET /repos/fernfox/grove/pulls/7"), calls)
        sha = head
        forge.review(repo, 7, ForgeReviewVerdict.requestChanges, "Notes", comments)
        assertEquals(3, calls.size)
        assertEquals("POST /repos/fernfox/grove/pulls/7/reviews", calls.last())
        assertEquals(head, posted?.text("commit_id"))
        for (bad in listOf("{}", "[]", """{"id":1,"head":{}}""", """{"id":1,"commit_id":"other","state":"CHANGES_REQUESTED"}""")) {
            answer = bad
            assertFailsWith<ForgeSubmissionUncertain> {
                forge.review(repo, 7, ForgeReviewVerdict.requestChanges, "Notes", comments)
            }
        }
        assertEquals("REQUEST_CHANGES", posted?.text("event"))
        val rows = posted!!.rows("comments")
        assertEquals(2, rows.size)
        assertEquals("LEFT", rows.first().text("side"))
        assertNull(rows.first()["start_line"])
        assertEquals("leaf", rows.last().text("path"))
        assertEquals(9, rows.last().int("line"))
        assertEquals("RIGHT", rows.last().text("start_side"))
        assertEquals(6, rows.last().int("start_line"))
    }

    @Test
    fun outdatedThreadPagesRepliesOrFailsAsAWhole() = runBlocking {
        val repo = ForgeRepo(ForgeHost.github, "fernfox", "grove")
        val first = """{"data":{"repository":{"pullRequest":{"reviewThreads":{
          "pageInfo":{"hasNextPage":true,"endCursor":"next"},
          "nodes":[{"id":"t1","path":"leaf","diffSide":"LEFT","line":null,"originalLine":4,
          "isResolved":true,"isOutdated":true,"comments":{
            "nodes":[{"id":"a","author":{"login":"fernfox"},"body":"Root"}],
            "pageInfo":{"hasNextPage":true,"endCursor":"more"}}}]
        }}}}}"""
        val replies = """{"data":{"node":{"comments":{"nodes":[{"id":"b","author":null,"body":"Reply"}],
          "pageInfo":{"hasNextPage":false}}}}}"""
        val answers = ArrayDeque(listOf(first, replies, first, """{"errors":[{"message":"Denied"}]}"""))
        val forge = ForgeClient(ForgeCredential(repo.host, fakeToken), http(repo.host) { _, res ->
            res.code(200).body(answers.removeFirst().toResponseBody(jsonMediaType)).build()
        })
        val page = forge.reviewThreads(repo, 7, "here")
        assertEquals("next", page.next)
        val thread = page.items.single()
        assertTrue(thread.isOutdated && thread.isResolved)
        assertEquals(4, thread.line)
        assertEquals("leaf", thread.position.oldPath)
        assertEquals(4, thread.position.oldLine)
        assertNull(thread.position.newLine)
        assertEquals("fernfox", thread.author)
        assertEquals("Reply", thread.replies.single().body)
        assertFailsWith<ForgeError> { forge.reviewThreads(repo, 7) }
        assertTrue(answers.isEmpty())
        val other = client(gitboy)
        assertFalse(other.supportsLineComments)
        assertFailsWith<ForgeError.Unsupported> { other.reply("t1", "Reply") }
        Unit
    }

    @Test
    fun replyAndToggleResolutionByThreadID() = runBlocking {
        val host = ForgeHost.github
        val actions = mutableListOf<String>()
        val forge: Forge = ForgeClient(ForgeCredential(host, fakeToken), http(host) { req, res ->
            val payload = forgeJson.parseToJsonElement(Buffer().apply { req.body!!.writeTo(this) }.readUtf8()).obj()
            val query = payload.text("query")!!
            val variables = payload.obj("variables")!!
            assertEquals("t1", variables.text("id"))
            val action = listOf("addPullRequestReviewThreadReply", "unresolveReviewThread", "resolveReviewThread")
                .first { query.contains("$it(") }
            actions += action
            val result = if (action == "addPullRequestReviewThreadReply") {
                assertEquals("Updated", variables.text("body"))
                """{"comment":{"id":"b"}}"""
            } else """{"thread":{"id":"t1","isResolved":${action == "resolveReviewThread"}}}"""
            res.code(200).body("""{"data":{"$action":$result}}""".toResponseBody(jsonMediaType)).build()
        })
        forge.reply("t1", "Updated")
        forge.setReviewThreadResolved("t1", true)
        forge.setReviewThreadResolved("t1", false)
        assertEquals(listOf("addPullRequestReviewThreadReply", "resolveReviewThread", "unresolveReviewThread"), actions)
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
    fun failedRenewalUsesCompetingSignInForPendingRequest() = runBlocking {
        assertCompetingSignIn(status = 500, body = "{}")
    }

    @Test
    fun unusableRenewalUsesCompetingSignInForPendingRequest() = runBlocking {
        assertCompetingSignIn(body = "{}")
    }

    @Test
    fun reusedRefreshTokenUsesCompetingSignInForPendingRequest() = runBlocking {
        val body = fixture("gitboy/oauth-refresh").response.body.toString()
            .replace("fixture-grant-2", "fixture-grant-1")
        assertCompetingSignIn(body = body)
    }

    @Test
    fun malformedRenewalUsesCompetingSignInForPendingRequest() = runBlocking {
        assertCompetingSignIn(body = "{")
    }

    private suspend fun assertCompetingSignIn(status: Int = 200, body: String) {
        val original = valid(45)
        val storage = SessionStore(original)
        val newer = valid().copy(token = "second", refreshToken = "next")
        val token = fixture("gitboy/oauth-refresh")
        val client = ForgeClient(original, http(gitboy) { request, response ->
            if (request.url.encodedPath == token.request.path) {
                storage.saved = newer
                response.code(status).body(body.toResponseBody(jsonMediaType)).build()
            } else {
                assertEquals("Bearer second", request.header("Authorization"))
                response.code(200).body(fixture("gitboy/user").response.body.toString().toResponseBody(jsonMediaType)).build()
            }
        }, storage)
        client.currentUser()
        assertEquals(newer, storage.saved)
    }

    @Test
    fun successfulRenewalUsesCompetingSignInForPendingRequest() = runBlocking {
        val storage = SessionStore(expiring())
        val newer = valid().copy(token = "second", refreshToken = "next")
        val token = fixture("gitboy/oauth-refresh")
        val client = ForgeClient(expiring(), http(gitboy) { request, response ->
            val record = if (request.url.encodedPath == token.request.path) {
                storage.saved = newer
                token
            } else {
                assertEquals("Bearer second", request.header("Authorization"))
                fixture("gitboy/user")
            }
            response.code(200).body(record.response.body.toString().toResponseBody(jsonMediaType)).build()
        }, storage)
        client.currentUser()
        assertEquals(newer, storage.saved)
        assertEquals(newer, client.currentCredential())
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
    fun refusedRenewalWhileReadingReviewsEndsThePullRequest() = runBlocking {
        val calls = AtomicInteger()
        val client = ForgeClient(valid(), http(gitboy) { request, response ->
            calls.incrementAndGet()
            when {
                request.url.encodedPath.endsWith("reviews") -> response.code(401).body("{}".toResponseBody()).build()
                request.url.encodedPath.endsWith("token") -> response.code(502).body("{}".toResponseBody()).build()
                else -> response.code(200).body("""{"index":7,"title":"Change","state":"open","head_branch":"topic",
                    "base_branch":"main","author_username":"octo","reviews":[]}""".toResponseBody()).build()
            }
        })
        assertFailsWith<ForgeError.Server> { client.pullRequest(ForgeRepo(gitboy, "octo", "app"), 7) }
        assertEquals(3, calls.get())
    }

    @Test
    fun rerunCheckRenewsAnExpiredSignIn() = runBlocking {
        val sent = mutableListOf<String?>()
        val client = ForgeClient(expiring(), http(gitboy) { request, response ->
            if (request.url.encodedPath.endsWith("token")) {
                val answer = fixture("gitboy/oauth-refresh").response
                response.code(answer.status).body(answer.body.toString().toResponseBody()).build()
            } else {
                sent += request.header("Authorization")
                response.code(405).body("{}".toResponseBody()).build()
            }
        })
        assertTrue(!client.checkRerunSupport(ForgeRepo(gitboy, "octo", "app")))
        assertEquals(listOf<String?>("Bearer fixture-access-2"), sent)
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

    private fun transport(
        host: ForgeHost, vararg fixtures: ContractFixture, onRequest: (okhttp3.Request) -> Unit = {},
    ): ForgeHttp = http(host) { request, response ->
        onRequest(request)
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
