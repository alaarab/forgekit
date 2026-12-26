package forgekit

import java.time.Instant
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.runBlocking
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
        for (name in listOf("authorization-pending", "slow-down", "expired-token", "invalid-grant", "access-denied", "token")) {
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
