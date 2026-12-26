package forgekit

import java.util.concurrent.TimeUnit
import kotlinx.coroutines.runBlocking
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
