package forgekit

import java.time.Instant
import kotlinx.serialization.Serializable

@Serializable
sealed interface ForgeRunnerScope {
    @Serializable data object Mine : ForgeRunnerScope
    @Serializable data object Global : ForgeRunnerScope
    @Serializable data class Org(val org: String) : ForgeRunnerScope
    @Serializable data class Repo(val owner: String, val name: String) : ForgeRunnerScope
}

@Serializable
data class ForgeRunnerJob(
    val jobID: String, val name: String, val status: String, val repository: String? = null,
    val runNumber: Int? = null, val startedAt: String? = null, val webURL: String? = null,
)

@Serializable
data class ForgeRunnerLoad(
    val cpus: Int, val load1: Double, val memoryTotal: Long, val memoryAvailable: Long? = null,
    val runningJobs: Int, val capacity: Int, val interactive: Boolean? = null, val onBattery: Boolean? = null,
)

@Serializable
data class ForgeRunner(
    val host: ForgeHost, val scope: ForgeRunnerScope, val runnerID: String, val name: String,
    val labels: List<String> = emptyList(), val isOnline: Boolean = false, val isPaused: Boolean = false,
    val isBusy: Boolean = false, val lastSeenAt: String? = null, val version: String? = null, val os: String? = null,
    val capacity: Int? = null, val isEphemeral: Boolean = false, val currentJobs: List<ForgeRunnerJob> = emptyList(),
    val load: ForgeRunnerLoad? = null, val loadReportedAt: String? = null, val loadScore: Double? = null,
    val placementScore: Double? = null, val holdReason: String? = null, val agentHarnesses: List<String> = emptyList(),
    val canStartSession: Boolean? = null, val status: String? = null,
    /** The server supplied a name but did not identify the account kind. */
    val unverifiedAccount: String? = null,
) {
    val id: String get() = "${host.id}/runner/$runnerID"
}

@Serializable
data class ForgeComputer(
    val runner: ForgeRunner, val harnesses: List<String>,
    val isOnline: Boolean = runner.canStartSession ?: (
        (runner.status?.let { it == "online" } ?: (runner.isOnline && !runner.isPaused)) &&
            runner.lastSeenAt.instant()?.let { it >= Instant.now().minusSeconds(60) } == true
    ),
)

fun List<ForgeRunner>.computers(): List<ForgeComputer> =
    filter { it.agentHarnesses.isNotEmpty() }.map { ForgeComputer(it, it.agentHarnesses) }

@Serializable
enum class ForgeRunStatus {
    queued, running, success, failed, canceled, skipped, waiting;

    val isTerminal: Boolean get() = this in setOf(success, failed, canceled, skipped)
}

@Serializable
data class ForgeRun(
    val repo: ForgeRepo, val runID: String, val number: Int?, val title: String, val workflow: String?,
    val branch: String?, val sha: String, val event: String?, val actor: String?, val status: ForgeRunStatus,
    val createdAt: String?, val updatedAt: String?, val webURL: String,
) {
    val id: String get() = "${repo.id}/run/$runID"
}

@Serializable
data class ForgeJob(
    val run: ForgeRun, val jobID: String, val name: String, val stage: String?, val status: ForgeRunStatus,
    val attempt: Int?, val allowFailure: Boolean, val failureReason: String?, val startedAt: String?,
    val finishedAt: String?, val runnerName: String?, val webURL: String,
) {
    val id: String get() = "${run.id}/job/$jobID"
}

@Serializable
data class ForgeRunDetail(
    val run: ForgeRun, val jobs: List<ForgeJob>, val canRerunAll: Boolean, val canRetryFailed: Boolean, val canCancel: Boolean,
)

@Serializable
data class ForgeWorkflow(
    val repo: ForgeRepo, val workflowID: String, val name: String, val path: String? = null,
    val inputs: List<ForgeWorkflowInput> = emptyList(),
) {
    val id: String get() = "${repo.id}/workflow/$workflowID"
}

@Serializable
data class ForgeWorkflowInput(
    val name: String, val description: String? = null, val isRequired: Boolean = false,
    val defaultValue: String? = null, val options: List<String> = emptyList(),
)

@Serializable
enum class ForgePullState { open, closed, merged }

@Serializable
enum class ForgeCheckState { failing, pending, passing, skipped, neutral }

@Serializable
enum class ForgeReviewDecision { approved, changesRequested, reviewRequired }

@Serializable
data class ForgePullRequest(
    val repo: ForgeRepo, val number: Int, val title: String, val author: String, val state: ForgePullState,
    val isDraft: Boolean, val headBranch: String, val baseBranch: String, val updatedAt: String?, val webURL: String,
) {
    val id: String get() = "${repo.id}#$number"
}

@Serializable
data class ForgeReview(val reviewer: String, val state: State, val body: String? = null, val submittedAt: String? = null) {
    @Serializable enum class State { approved, changesRequested, commented, dismissed, pending }
}

@Serializable
data class ForgeCheck(
    val name: String, val state: ForgeCheckState, val group: String? = null, val webURL: String? = null,
    val seconds: Int? = null, val detail: String? = null,
)

@Serializable
sealed interface ForgeMergeability {
    @Serializable data object Unknown : ForgeMergeability
    @Serializable data object Mergeable : ForgeMergeability
    @Serializable data class Blocked(val reasons: List<String>) : ForgeMergeability
}

@Serializable
data class ForgeAutoMerge(val method: String?, val requestedBy: String?, val reason: String?)

@Serializable
data class ForgePullRequestDetail(
    val pull: ForgePullRequest, val body: String, val headSHA: String, val reviews: List<ForgeReview>,
    val reviewDecision: ForgeReviewDecision?, val mergeability: ForgeMergeability, val checks: List<ForgeCheck>,
    val commits: Int?, val additions: Int?, val deletions: Int?, val changedFiles: Int?, val comments: Int?,
    val autoMerge: ForgeAutoMerge? = null,
)

@Serializable
data class ForgePullDiff(val text: String, val headSHA: String? = null)

@Serializable
enum class ForgeIssueState { open, closed }

@Serializable
data class ForgeLabel(val name: String, val colorHex: String? = null, val description: String? = null)

@Serializable
data class ForgeIssue(
    val repo: ForgeRepo, val number: Int, val title: String, val author: String, val state: ForgeIssueState,
    val labels: List<ForgeLabel>, val assignees: List<String>, val comments: Int, val updatedAt: String?,
    val webURL: String,
) {
    val id: String get() = "${repo.id}#$number"
}

@Serializable
data class ForgeComment(val id: String, val author: String, val body: String, val createdAt: String? = null)

@Serializable
data class ForgeIssueDetail(val issue: ForgeIssue, val body: String, val comments: List<ForgeComment>)

@Serializable
enum class ForgeNotificationKind { issue, pull, run, release, other }

@Serializable
data class ForgeNotification(
    val id: String, val repo: String?, val title: String, val kind: ForgeNotificationKind, val number: Int?,
    val reason: String, val isUnread: Boolean, val updatedAt: String?, val webURL: String?,
)

enum class ForgeRunAction { rerunAll, retryFailed, cancel }
enum class ForgeJobAction { retry, cancel, play }
