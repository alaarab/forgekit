package forgekit

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs

class PullMappingTest {
    private val gitboy = ForgeHost.gitboy("gitboy.example.com")
    private val github = ForgeHost.github

    private fun detail(host: ForgeHost, fields: String, reviews: List<ForgeReview> = emptyList()): ForgePullRequestDetail {
        val mapping = ForgeMapping(host)
        val row = forgeJson.parseToJsonElement("""{"number":7,"index":7,$fields}""").obj()
        val pull = checkNotNull(mapping.pull(row, ForgeRepo(host, "octo", "app")))
        return mapping.pullDetail(row, pull, reviews, emptyList())
    }

    @Test
    fun dismissalClearsOnlyThatReviewersEarlierVerdict() {
        val approved = ForgeReview("Octo", ForgeReview.State.approved, submittedAt = "2026-01-01T00:00:00Z")
        val dismissed = ForgeReview("octo", ForgeReview.State.dismissed, submittedAt = "2026-01-02T00:00:00Z")
        fun decision(vararg reviews: ForgeReview) = detail(github, """"state":"open"""", reviews.toList()).reviewDecision
        assertEquals(null, decision(dismissed, approved))
        assertEquals(null, decision(approved.copy(state = ForgeReview.State.changesRequested), dismissed))
        assertEquals(ForgeReviewDecision.approved, decision(approved, dismissed, approved.copy(reviewer = "another")))
        assertEquals(ForgeReviewDecision.approved, decision(approved, dismissed.copy(state = ForgeReview.State.commented)))
    }

    @Test
    fun onlyPendingMergesShowTheirRequester() {
        val pending = """"auto_merge":{"state":"pending","actor_username":"octo","method":"squash"}"""
        val enabled = """"auto_merge":{"enabled_by":{"login":"octo"},"merge_method":"squash"}"""
        val expected = ForgeAutoMerge("squash", "octo", null)
        assertEquals(expected, detail(gitboy, pending).autoMerge)
        assertEquals(expected, detail(github, enabled).autoMerge)
        assertEquals(null, detail(gitboy, pending.replace("pending", "canceled")).autoMerge)
        assertEquals(null, detail(gitboy, pending.replace("pending", "merged")).autoMerge)
    }

    @Test
    fun allowedFailuresAndCancellationsAreNeutral() {
        val mapping = ForgeMapping(gitboy)
        val row = ContractFixture.load("gitboy/pipeline").response.body.obj()
        val run = checkNotNull(mapping.run(row, ForgeRepo(gitboy, "octo", "app")))
        val job = mapping.jobs(row.rows("jobs"), run, row.strings("stages")).first()
        for (status in listOf(ForgeRunStatus.failed, ForgeRunStatus.canceled)) {
            assertEquals(ForgeCheckState.neutral, mapping.jobCheck(job.copy(status = status, allowFailure = true)).state)
            assertEquals(ForgeCheckState.failing, mapping.jobCheck(job.copy(status = status, allowFailure = false)).state)
        }
    }

    @Test
    fun providerBlockersAndClosedPullsOverrideMergeable() {
        for (state in listOf("blocked", "behind", "dirty", "draft")) {
            val fields = """"state":"open","mergeable":true,"mergeable_state":"$state""""
            assertEquals(ForgeMergeability.Blocked(listOf(state)), detail(github, fields).mergeability)
        }
        for (state in listOf("closed", "merged")) {
            val fields = """"state":"$state","status":"mergeable","mergeable":true"""
            assertIs<ForgeMergeability.Blocked>(detail(gitboy, fields).mergeability)
            assertIs<ForgeMergeability.Blocked>(detail(github, fields).mergeability)
        }
        assertEquals(ForgeMergeability.Mergeable, detail(github, """"state":"open","mergeable":true""").mergeability)
    }
}
