package forgekit

import java.time.Instant
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

internal class ForgeMapping(private val host: ForgeHost) {
    private val gitboy = host.kind == ForgeKind.gitboy

    fun repo(row: JsonObject): ForgeRepo? {
        val owner = if (gitboy) row.text("owner_username") else row.obj("owner")?.text("login")
        val name = row.text("name")
        if (owner.isNullOrBlank() || name.isNullOrBlank()) return null
        return ForgeRepo(
            host, owner, name, row.text("description"),
            if (gitboy) row.text("visibility") != "public" else row.flag("private") == true,
            row.text("default_branch") ?: "main", row.flag(if (gitboy) "is_archived" else "archived") ?: false,
            row.date("pushed_at"), row.date("created_at"), row.link("clone_url"), row.text("ssh_url"),
        )
    }

    fun fleetRunner(row: JsonObject): ForgeRunner? {
        val name = row.nonEmpty("scope_name") ?: return null
        val scope = when (row.text("scope")) {
            "org" -> if (name == "own") ForgeRunnerScope.Mine else ForgeRunnerScope.Org(name)
            "repo" -> {
                val parts = name.split('/')
                if (parts.size != 2 || parts.any(String::isBlank)) return null
                ForgeRunnerScope.Repo(parts[0], parts[1])
            }
            "global" -> ForgeRunnerScope.Global
            else -> return null
        }
        val runner = runner(row, scope) ?: return null
        return if (scope is ForgeRunnerScope.Org) runner.copy(unverifiedAccount = name) else runner
    }

    fun runner(row: JsonObject, scope: ForgeRunnerScope, previous: ForgeRunner? = null): ForgeRunner? {
        val id = row.id("id") ?: return null
        val status = row.text("status")?.lowercase()
        val seen = row.date("last_seen_at") ?: previous?.lastSeenAt
        val jobs = if (row["current_jobs"] is JsonArray) {
            row.rows("current_jobs").mapNotNull(::runnerJob)
        } else previous?.currentJobs.orEmpty()
        val labels = when {
            row["labels"] == null -> previous?.labels.orEmpty()
            gitboy -> row.strings("labels")
            else -> row.rows("labels").mapNotNull { it.text("name") }
        }
        val harnesses = when {
            row.obj("capabilities")?.flag("agent_v1") == false -> emptyList()
            row["agent_harnesses"] != null -> row.strings("agent_harnesses").map(String::trim).filter(String::isNotEmpty).distinct()
            else -> previous?.agentHarnesses.orEmpty()
        }
        val inheritedOwner = if (gitboy && scope is ForgeRunnerScope.Repo && row.text("scope") == "org") {
            scope.owner
        } else null
        val registration = when {
            gitboy && row.text("scope") == "global" -> ForgeRunnerScope.Global
            inheritedOwner != null -> ForgeRunnerScope.Org(inheritedOwner)
            else -> scope
        }
        return ForgeRunner(
            host, registration, id, row.nonEmpty("name") ?: previous?.name.orEmpty(), labels,
            if (gitboy) status != "offline" && seen.instant()?.let { it >= Instant.now().minusSeconds(120) } == true
            else status == "online",
            status == "paused", row.flag("busy") ?: previous?.isBusy ?: jobs.isNotEmpty(), seen,
            row.nonEmpty("version") ?: previous?.version,
            row.nonEmpty("os") ?: row.obj("host")?.nonEmpty("os") ?: row.nonEmpty("host") ?: previous?.os,
            row.int("capacity") ?: previous?.capacity, row.flag("ephemeral") ?: previous?.isEphemeral ?: false, jobs,
            row.obj("load")?.let(::runnerLoad) ?: previous?.load,
            row.date("load_reported_at") ?: previous?.loadReportedAt,
            row.double("load_score") ?: previous?.loadScore, row.double("placement_score") ?: previous?.placementScore,
            row.nonEmpty("hold_reason") ?: previous?.holdReason, harnesses,
            if (gitboy) row.flag("can_start_session") else null, status,
            inheritedOwner,
        )
    }

    private fun runnerJob(row: JsonObject): ForgeRunnerJob? {
        val id = row.id("id") ?: return null
        val repo = row.nonEmpty("repository")
        val number = row.int("pipeline_iid")
        val parts = repo.orEmpty().split('/')
        val fallback = if (number != null && parts.size == 2 && parts.all { it.isNotBlank() && it !in listOf(".", "..") }) {
            ForgeRepo(host, parts[0], parts[1]).url("pipelines", number.toString())
        } else null
        return ForgeRunnerJob(id, row.nonEmpty("name").orEmpty(), row.text("status").orEmpty(), repo, number,
            row.date("started_at"), row.link("html_url") ?: fallback)
    }

    private fun runnerLoad(row: JsonObject): ForgeRunnerLoad? {
        return ForgeRunnerLoad(
            row.int("cpus") ?: return null, row.double("load1") ?: return null,
            row.long("memory_total") ?: return null, row.long("memory_available"),
            row.int("running_jobs") ?: return null, row.int("capacity") ?: return null,
            row.flag("interactive"), row.flag("on_battery"),
        )
    }

    fun run(row: JsonObject, repo: ForgeRepo, fallback: String? = null): ForgeRun? {
        val id = row.id(if (gitboy) "iid" else "id") ?: fallback ?: return null
        val number = if (gitboy) id.toIntOrNull() else row.int("run_number")
        val workflow = row.nonEmpty(if (gitboy) "workflow_path" else "name")
        return ForgeRun(
            repo, id, number,
            if (gitboy) "Pipeline #$id" else row.nonEmpty("display_title") ?: workflow ?: "Run ${number ?: id}",
            workflow, row.nonEmpty(if (gitboy) "ref" else "head_branch")?.removePrefix("refs/heads/"),
            row.text(if (gitboy) "sha" else "head_sha").orEmpty(), row.nonEmpty(if (gitboy) "source" else "event"),
            if (gitboy) row.nonEmpty("author_username") else row.obj("actor")?.text("login"),
            status(row), row.date("created_at"),
            (if (gitboy) row.date("finished_at") else null) ?: row.date("updated_at"),
            row.link("html_url") ?: if (gitboy) repo.url("pipelines", id) else repo.url("actions", "runs", id),
        )
    }

    fun jobs(rows: List<JsonObject>, run: ForgeRun, stages: List<String>): List<ForgeJob> {
        val jobs = rows.mapNotNull { row ->
            val id = row.id("id") ?: return@mapNotNull null
            ForgeJob(
                run, id, row.nonEmpty("name") ?: "Job", row.nonEmpty("stage"), status(row),
                row.int(if (gitboy) "attempt" else "run_attempt"), row.flag("allow_failure") == true,
                row.nonEmpty("failure_reason"), row.date("started_at"),
                row.date(if (gitboy) "finished_at" else "completed_at"), row.nonEmpty("runner_name"),
                if (gitboy) run.webURL.toHttpUrl().newBuilder().setQueryParameter("job", id).build().toString()
                else row.link("html_url") ?: run.webURL,
            )
        }
        if (!gitboy) return jobs.sortedWith(compareBy<ForgeJob> { it.name }.thenBy { it.startedAt.instant() }.thenBy { it.jobID })
        val stageOrder = stages.withIndex().associate { (index, name) -> name to index }
        return jobs.sortedBy { it.attempt ?: 0 }.associateBy { it.name }.values.sortedWith(compareBy<ForgeJob> { stageOrder[it.stage] ?: Int.MAX_VALUE }.thenBy { it.name })
    }

    private fun status(row: JsonObject): ForgeRunStatus {
        val status = row.text("status")?.lowercase()
        val value = if (!gitboy && status == "completed") row.text("conclusion")?.lowercase() else status
        return when (value) {
            "running", "in_progress" -> ForgeRunStatus.running
            "success" -> ForgeRunStatus.success
            "failed", "error", "failure", "timed_out", "startup_failure", "stale" -> ForgeRunStatus.failed
            "canceled", "cancelled" -> ForgeRunStatus.canceled
            "skipped", "neutral" -> ForgeRunStatus.skipped
            "waiting", "manual", "blocked", "action_required" -> ForgeRunStatus.waiting
            else -> if (status == "completed") ForgeRunStatus.failed else ForgeRunStatus.queued
        }
    }

    fun workflows(rows: List<JsonObject>, repo: ForgeRepo): List<ForgeWorkflow> {
        if (!gitboy) return rows.filter { it.text("state") == "active" }.mapNotNull { row ->
            val id = row.id("id") ?: return@mapNotNull null
            ForgeWorkflow(repo, id, row.text("name") ?: "Workflow $id", row.text("path"))
        }.sortedBy { it.name.lowercase() }
        val dispatchable = rows.filter { it.flag("dispatch") == true && it.flag("enabled") != false && it.rows("errors").isEmpty() }
            .mapNotNull { row ->
                val path = row.text("path") ?: return@mapNotNull null
                val inputs = row.obj("inputs").orEmpty().mapNotNull { (name, value) ->
                    val input = value as? JsonObject ?: return@mapNotNull null
                    ForgeWorkflowInput(name, input.text("description"), input.flag("required") == true,
                        (input["default"] as? JsonPrimitive)?.contentOrNull, input.strings("options"))
                }.sortedBy { it.name }
                ForgeWorkflow(repo, path, row.nonEmpty("name") ?: path, path, inputs)
            }.sortedBy { it.name.lowercase() }
        return listOf(ForgeWorkflow(repo, "", "Pipeline")) + dispatchable
    }

    fun pull(row: JsonObject, repo: ForgeRepo): ForgePullRequest? {
        val number = row.int(if (gitboy) "index" else "number") ?: return null
        val state = when {
            row.date("merged_at") != null || row.text("state") == "merged" -> ForgePullState.merged
            row.text("state") == "closed" -> ForgePullState.closed
            else -> ForgePullState.open
        }
        return ForgePullRequest(
            repo, number, row.text("title").orEmpty(), author(row), state,
            (row.flag("draft") ?: row.flag("is_draft")) == true,
            (if (gitboy) row.text("head_branch") else row.obj("head")?.text("ref")).orEmpty(),
            (if (gitboy) row.text("base_branch") else row.obj("base")?.text("ref")).orEmpty(),
            row.date("updated_at"), row.link("html_url") ?: repo.url(if (gitboy) "pulls" else "pull", number.toString()),
        )
    }

    fun headSHA(row: JsonObject): String =
        (if (gitboy) row.text("head_sha") else row.obj("head")?.text("sha")).orEmpty()

    fun review(row: JsonObject): ForgeReview? {
        val reviewer = row.obj("user")?.text("login") ?: row.text("author_username")
            ?: row.text("reviewer_username") ?: row.text("reviewer") ?: return null
        val state = when (row.text("state")?.lowercase()) {
            "approved" -> ForgeReview.State.approved
            "changes_requested", "request_changes" -> ForgeReview.State.changesRequested
            "dismissed" -> ForgeReview.State.dismissed
            "pending" -> ForgeReview.State.pending
            else -> ForgeReview.State.commented
        }
        return ForgeReview(reviewer, state, row.text("body"), row.date("submitted_at") ?: row.date("created_at"))
    }

    fun pullDetail(
        row: JsonObject, pull: ForgePullRequest, reviews: List<ForgeReview>, checks: List<ForgeCheck>,
    ): ForgePullRequestDetail {
        val decision = if (gitboy) when (row.text("review_decision")?.lowercase()) {
            "approved" -> ForgeReviewDecision.approved
            "changes_requested" -> ForgeReviewDecision.changesRequested
            "review_required", "review_requested" -> ForgeReviewDecision.reviewRequired
            else -> null
        } else {
            val decisive = reviews.filter {
                it.state == ForgeReview.State.approved || it.state == ForgeReview.State.changesRequested ||
                    it.state == ForgeReview.State.dismissed
            }.sortedBy { it.submittedAt.instant() }.associateBy { it.reviewer.lowercase() }.values
            when {
                decisive.any { it.state == ForgeReview.State.changesRequested } -> ForgeReviewDecision.changesRequested
                decisive.any { it.state == ForgeReview.State.approved } -> ForgeReviewDecision.approved
                !row.rows("requested_reviewers").isEmpty() || !row.rows("requested_teams").isEmpty() -> ForgeReviewDecision.reviewRequired
                else -> null
            }
        }
        val reasons = row.strings("merge_blockers")
        val status = row.text(if (gitboy) "status" else "mergeable_state")?.lowercase()
        val mergeability = when {
            pull.state != ForgePullState.open -> ForgeMergeability.Blocked(listOf(pull.state.name))
            gitboy && reasons.isNotEmpty() -> ForgeMergeability.Blocked(reasons)
            gitboy && status in listOf("conflict", "conflicting", "blocked") ->
                ForgeMergeability.Blocked(listOfNotNull(status))
            !gitboy && status in listOf("dirty", "blocked", "behind", "draft") ->
                ForgeMergeability.Blocked(listOfNotNull(status))
            gitboy && status in listOf("checking", "empty", "ancestor", "error") -> ForgeMergeability.Unknown
            gitboy && status == "mergeable" -> ForgeMergeability.Mergeable
            row.flag("mergeable") == false -> ForgeMergeability.Blocked(listOfNotNull(status))
            row.flag("mergeable") == true -> ForgeMergeability.Mergeable
            else -> ForgeMergeability.Unknown
        }
        val comments = if (gitboy) row.int("comment_count")
            ?: row.rows("comments").takeIf { "comments" in row }?.size
        else row.int("comments")?.plus(row.int("review_comments") ?: 0)
        return ForgePullRequestDetail(
            pull, row.text("body").orEmpty(), headSHA(row), reviews, decision, mergeability, checks,
            row.int(if (gitboy) "commits_ahead" else "commits"), row.int("additions"), row.int("deletions"),
            row.int("changed_files"), comments, row.obj("auto_merge")
                ?.takeIf { !gitboy || it.text("state").equals("pending", ignoreCase = true) }
                ?.let {
                    val requester = if (gitboy) it.nonEmpty("actor_username") else it.obj("enabled_by")?.nonEmpty("login")
                    ForgeAutoMerge(it.text("method") ?: it.text("merge_method"),
                        requester ?: it.nonEmpty("requested_by"), it.text("reason"))
                },
        )
    }

    fun check(row: JsonObject): ForgeCheck? {
        val name = row.text("name") ?: return null
        val state = if (row.text("status") != "completed") ForgeCheckState.pending else when (row.text("conclusion")) {
            "success" -> ForgeCheckState.passing
            "failure", "timed_out", "cancelled", "action_required", "startup_failure", "stale" -> ForgeCheckState.failing
            "skipped" -> ForgeCheckState.skipped
            "neutral" -> ForgeCheckState.neutral
            else -> ForgeCheckState.pending
        }
        return ForgeCheck(name, state, webURL = row.link("html_url") ?: row.link("details_url"),
            seconds = elapsed(row.date("started_at"), row.date("completed_at")))
    }

    fun jobCheck(job: ForgeJob): ForgeCheck = ForgeCheck(
        job.name, when (job.status) {
            ForgeRunStatus.success -> ForgeCheckState.passing
            ForgeRunStatus.failed, ForgeRunStatus.canceled ->
                if (job.allowFailure) ForgeCheckState.neutral else ForgeCheckState.failing
            ForgeRunStatus.skipped -> ForgeCheckState.skipped
            else -> ForgeCheckState.pending
        }, job.stage, job.webURL, elapsed(job.startedAt, job.finishedAt), job.failureReason,
    )

    private fun elapsed(start: String?, end: String?): Int? {
        val from = start.instant()?.epochSecond ?: return null
        val to = end.instant()?.epochSecond ?: return null
        return (to - from).coerceIn(0, Int.MAX_VALUE.toLong()).toInt()
    }

    fun issue(row: JsonObject, repo: ForgeRepo, fallbackComments: Int = 0): ForgeIssue? {
        val number = row.int(if (gitboy) "index" else "number") ?: return null
        val labels = row.rows("labels").mapNotNull {
            ForgeLabel(it.text("name") ?: return@mapNotNull null,
                (it.text("color") ?: it.text("color_hex"))?.removePrefix("#"), it.text("description"))
        }
        return ForgeIssue(
            repo, number, row.text("title").orEmpty(), author(row),
            if (row.text("state") == "closed") ForgeIssueState.closed else ForgeIssueState.open,
            labels, row.rows("assignees").mapNotNull { it.text(if (gitboy) "username" else "login") },
            row.int(if (gitboy) "comment_count" else "comments") ?: row.int("comments_count")
                ?: row.int("comments") ?: fallbackComments,
            row.date("updated_at"), row.link("html_url") ?: repo.url("issues", number.toString()),
        )
    }

    fun comment(row: JsonObject): ForgeComment? {
        if (gitboy && row.text("kind") !in listOf(null, "comment")) return null
        return ForgeComment(row.id("id") ?: return null, author(row), row.text("body") ?: return null, row.date("created_at"))
    }

    fun notification(row: JsonObject): ForgeNotification? {
        val id = row.id("id") ?: return null
        if (gitboy) {
            val raw = row.text("url")
            val target = raw?.takeIf { it.startsWith('/') && !it.startsWith("//") && '\\' !in it }
                ?.let(host.webBase::resolve)?.takeIf { it.sameOrigin(host.webBase) }
            val kind = when (row.text("event")) {
                "issues", "issue_comment" -> if (target?.pathSegments?.dropLast(1)?.lastOrNull() == "pulls") {
                    ForgeNotificationKind.pull
                } else ForgeNotificationKind.issue
                "pull_request", "pull_request_review", "pull_request_review_comment" -> ForgeNotificationKind.pull
                "pipeline" -> ForgeNotificationKind.run
                else -> ForgeNotificationKind.other
            }
            return ForgeNotification(id, row.text("repository"), row.text("title").orEmpty(), kind,
                target?.pathSegments?.lastOrNull()?.toIntOrNull()?.takeIf { kind != ForgeNotificationKind.other },
                row.text("action").orEmpty(), row.text("read_at") == null, row.date("created_at"), target?.toString())
        }
        val repo = row.obj("repository")?.text("full_name")
        val subject = row.obj("subject") ?: return null
        val kind = when (subject.text("type")) {
            "Issue" -> ForgeNotificationKind.issue
            "PullRequest" -> ForgeNotificationKind.pull
            "CheckSuite", "WorkflowRun" -> ForgeNotificationKind.run
            "Release" -> ForgeNotificationKind.release
            else -> ForgeNotificationKind.other
        }
        val target = subject.text("url")?.toHttpUrlOrNull()?.takeIf { it.sameOrigin(host.apiBase) }
        val resource = when (kind) {
            ForgeNotificationKind.issue -> listOf("issues")
            ForgeNotificationKind.pull -> listOf("pulls")
            ForgeNotificationKind.run -> listOf("actions", "runs")
            else -> emptyList()
        }
        val parts = repo.orEmpty().split('/')
        val number = target?.pathSegments?.lastOrNull()?.toLongOrNull()?.takeIf { it > 0 }
        val web = if (target != null && number != null && resource.isNotEmpty() && parts.size == 2 &&
            target.pathSegments.dropLast(1).map(String::lowercase) == (listOf("repos") + parts + resource).map(String::lowercase) &&
            parts.all { it.isNotBlank() && it !in listOf(".", "..") }
        ) {
            val webResource = if (kind == ForgeNotificationKind.pull) listOf("pull") else resource
            ForgeRepo(host, parts[0], parts[1]).url(*(webResource + number.toString()).toTypedArray())
        } else null
        return ForgeNotification(id, repo, subject.text("title").orEmpty(), kind,
            number?.takeIf { it <= Int.MAX_VALUE }?.toInt()?.takeIf { web != null && kind in listOf(ForgeNotificationKind.issue, ForgeNotificationKind.pull) },
            row.text("reason").orEmpty(), row.flag("unread") == true, row.date("updated_at"), web)
    }

    private fun author(row: JsonObject): String =
        (if (gitboy) row.text("author_username") else row.obj("user")?.text("login")).orEmpty()
}

internal fun ForgeRepo.url(vararg path: String): String =
    webURL.toHttpUrl().newBuilder().apply { path.forEach { addPathSegment(segment(it)) } }.build().toString()

internal fun JsonObject.date(key: String): String? = text(key).instant()?.toString()
internal fun JsonObject.nonEmpty(key: String): String? = text(key)?.trim()?.takeIf(String::isNotEmpty)
internal fun JsonObject.link(key: String): String? = nonEmpty(key)
    ?.takeIf(String::isPlainAbsoluteURL)?.toHttpUrlOrNull()?.toString()
