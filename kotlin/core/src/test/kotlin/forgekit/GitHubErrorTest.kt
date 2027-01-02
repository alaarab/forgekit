package forgekit

import org.junit.Test
import java.time.Instant
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Error wording (what a user is told to fix) and the request classification that decides which wording applies. */
class GitHubErrorTest {
    @Test fun notFoundOnRepoPathBlamesTokenScopeNotAMissingRepo() {
        val error = GitHubError.Http(404, "Not Found", "GET", "repos/octo/notes/contents/example.root.yaml")
        val description = error.message.orEmpty()
        assertTrue(description.contains("octo/notes"), description)
        assertTrue(description.contains("Repository access"), description)
        assertTrue(description.contains("Contents: Read and write"), description)
        assertTrue(description.contains("Metadata: Read"), description)
        assertFalse(description.contains("GitHub API error"), description)
    }

    @Test fun forbiddenWriteNamesTheRepoAndTheMissingPermission() {
        val error = GitHubError.Http(403, "Resource not accessible", "PUT", "repos/octo/notes/contents/myproj/tasks.md")
        val description = error.message.orEmpty()
        assertTrue(description.contains("can't write to octo/notes"), description)
        assertTrue(description.contains("Contents: Read and write"), description)
    }

    @Test fun forbiddenReadKeepsTheGenericMessage() {
        val error = GitHubError.Http(403, "Forbidden", "GET", "repos/octo/notes/git/trees/abc")
        assertEquals("GitHub API error 403: Forbidden", error.message)
    }

    @Test fun unauthorizedAlwaysMeansTheTokenIsDead() {
        val error = GitHubError.Http(401, "Bad credentials", "GET", "user")
        val description = error.message.orEmpty()
        assertTrue(description.contains("expired or been revoked"), description)
        assertTrue(description.contains("Sign out"), description)
    }

    @Test fun nonRepoPathsFallBackToTheGenericMessage() {
        val error = GitHubError.Http(404, "Not Found", "GET", "user/repos")
        assertEquals("GitHub API error 404: Not Found", error.message)
        assertNull(GitHubError.repoSlug("user"))
        assertEquals("o/r", GitHubError.repoSlug("repos/o/r/git/trees/x?recursive=1"))
    }

    @Test fun rateLimitDescriptionCarriesTheDelay() {
        val secondary = GitHubError.RateLimited(resetAt = null, retryAfter = 45.0)
        assertEquals("GitHub is throttling requests (secondary rate limit) — retry in 45 seconds.", secondary.message)
        val primary = GitHubError.RateLimited(resetAt = Instant.now().plusSeconds(600), retryAfter = null)
        assertTrue(primary.message.orEmpty().contains("10 minutes"), primary.message)
    }
}
