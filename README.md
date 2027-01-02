# ForgeKit

ForgeKit is a Swift and Kotlin client for code hosts. It speaks one `Forge` protocol to
two hosts, so one set of screens works against either:

- **GitHub**, through a small `GitHubTransport` (ForgeKit ships
  `GitHubHTTPTransport`, a URLSession implementation with bearer auth and
  origin-pinned redirects).
- **gitboy**, through `GitboyClient`, including browser and device sign-in, IPv6
  addresses, and opt-in HTTP for local hosts.

Both hosts support the signed-in user, repositories, and issues, including
editing the title and body, replacing labels and assignees, listing repository
labels, and adding or removing reactions. Both also support pull requests
(detail, reviews, checks, merge, merge when green, update branch, conversation,
diff), directory trees, file previews, READMEs, branches, tags, commit history
and diffs, CI runs, jobs and logs, starting and watching runs, runners, and
notifications (paged inbox, mark one or all as read, watch or unwatch a
repository).
gitboy adds live logs over SSE, pausing runners, and starting and watching
agent sessions on your computers. On gitboy 0.2.0, ForgeKit
also reads branch status and runner load and hold details, rebases branches,
tests working-tree snapshots in CI, and batches API reads.
`forge.capabilities` says what a host can do, so a screen shows or hides a
control instead of asking which host it is on.

The public `ForgeCapabilities.rawValue` uses these bit positions:

| Capability | Bit |
| --- | ---: |
| `.hasBranchStatus` | 18 |
| `.canRebaseBranch` | 19 |
| `.canTestSnapshots` | 20 |
| `.canBatchReads` | 21 |
| `.issueTriage` | 22 |
| `.notifications` | 23 |
| `.codeBrowsing` | 24 |
| `.watchAgentSessions` | 25 |
| `.watchRuns` | 26 |
| `.lineComments` | 27 |

It was extracted from `PhrenKit/Sources/PhrenKit/Forge/` in phren-apps. See
[`PHRENKIT_ADAPTER.md`](PHRENKIT_ADAPTER.md) for the phren-apps changes and
[`CHANGELOG.md`](CHANGELOG.md) for what each version changed.

ForgeKit depends on Foundation only. On Apple platforms it uses Security for
the credential Keychain. An in-memory credential store is available on every
platform. The separate ForgeUI product adds reusable SwiftUI views for diffs,
Markdown, source code, and job logs.

## Install the released library

ForgeKit supports iOS 16 and macOS 13. Pin the released library in your
package dependencies.

```swift
.package(url: "https://github.com/alaarab/forgekit.git", exact: "0.4.0")
```

Add this product to your target dependencies.

```swift
.product(name: "ForgeKit", package: "forgekit")
```

Use `exact:` rather than `from:` or a branch. An app should only move when a
ForgeKit release has been reviewed and its version bump is in that app's own
pull request.

Two more products are optional: `ForgeUI` has the SwiftUI views, and
`ForgeKitTesting` has an in-memory forge for demos and UI tests. For Android,
see [the Kotlin library](kotlin/README.md).

## Browsing code

Check `forge.capabilities.contains(.codeBrowsing)` before offering code browsing.
An empty tree path lists the root, and a nil ref uses the default branch.
Pass `ForgePage.next` back as the cursor to continue listing branches, tags
or commits. Commit history can be filtered by path. GitHub limits directory
listings to 1,000 entries.

`file(in:ref:path:)` reads a preview of up to 1 MiB. Pass `maxBytes` to
choose another limit. The result contains the bytes, the full size when known,
and a truncation flag. `text` is available for UTF-8 previews. Binary
detection covers the bytes read. gitboy file previews use its media route,
which can serve linked Git LFS objects. Host file size limits still apply.

`readme(in:ref:)` returns nil when the host responds with a 404. Other errors
are thrown. A commit detail's diff can be nil when the host omits a large diff.

gitboy tokens need `read:repo` and fine-grained GitHub tokens need repository
Contents read permission. Apps with a custom GitHub transport can implement
`GitHubCodeTransport` to enable code browsing.

## Who uses it

- **Phren iOS** (phren-apps): depends on an exact version and conforms its
  existing `GitHubClient` to `GitHubTransport`.
- **gitboy iOS** depends on an exact version for browser sign-in. An app other
  than Phren passes its own name, scopes and Keychain service; see below.
- **gitboy Android** carries a copy of the Kotlin source, because no Android
  package is published yet.

## Using it from your own app

gitboy hosts use HTTPS by default. Put IPv6 literals in brackets and add a
port when needed. For a trusted local instance, explicitly opt in to HTTP.

```swift
let host = try ForgeHost.gitboy(domain: "[fd00::1]:8443")
let localHost = try ForgeHost.gitboy(domain: "http://gitboy.local:8080",
                                   allowInsecureLocalHTTP: true)
```

The HTTP option accepts loopback, private and link-local addresses, `.local`
names, and single-label names. The server's configured external URL must match
the chosen scheme, host, and port for device-flow approval.

The defaults are Phren for iPhone's, because its saved credentials must keep
loading. Another app says who it is:

```swift
// The name gitboy shows on its approval page, and the scopes the token needs.
let flow = GitboyDeviceFlow(host: host,
                            clientName: "Example for iPhone",
                            scopes: ["read:user", "read:repo", "write:repo"])
```

For gitboy notifications, listing uses `read:user`. Repository items also
need `read:repo`, and issue and pull request items need `read:issue`. Add
`write:user` to your requested scopes to mark notifications as read or change
repository watches. Changing a watch also requires `read:repo`.

ForgeKit takes a caller-supplied GitHub token. For notifications, use a classic
token with the `notifications` scope. The classic `repo` scope includes that
access. Check `.notifications` in `forge.capabilities`. If you supply your
own GitHub transport, it must conform to `GitHubNotificationTransport` to
expose the inbox.

A token pasted by hand carries no scopes or expiry. Ask the host:

```swift
let info = try await GitboyClient(host: host, token: pasted).tokenInfo()
// info?.scopes, info?.expiresAt
```

Branch status and runner lists use `read:repo`. Rebasing and testing a
snapshot use an account token with `write:repo`. Batch reads use the scopes
of their individual endpoints. Pass paths such as `/user` and
`/repos/octo/app/status?branch=main` to `batch(_:)` and check each response's
status before decoding its JSON body.

### Native sign-in and renewal

Register a private reverse-DNS URL scheme in your app. Pass the exact callback
with **one slash**, such as `com.example.mobile:/return`. Keep the sign-in
object in memory while the system browser is open. Show the user code for
comparison and open the approval URL on the chosen instance.

```swift
let signIn = try await flow.startSignIn(redirectURI: "com.example.mobile:/return")
switch signIn {
case .browser(let approval):
    // The app supplies the browser presentation and receives the callback URL.
    let callback = try await openBrowser(approval.approvalURL, showing: approval.userCode)
    let credential = try await approval.complete(callback: callback)
case .device(let code):
    // Display code.userCode and code.verificationURI, then handle the poll result.
    let result = try await flow.waitForAuthorization(code)
}
```

Kotlin exposes the same flow through `GitboyDeviceFlow.startSignIn(redirectURI)`.
For `GitboySignIn.Browser`, pass the callback string to `complete(callback)`.
For `GitboySignIn.Device`, display its `code` and call `waitForAuthorization(code)`.
The library generates state and an S256 PKCE challenge, checks the full
callback address and state, and exchanges a code once. Never log callbacks,
credentials, authorization headers, or token request and response bodies.

A 404 or 405 on native authorization starts the existing device flow.
This fallback requests renewal. Direct calls to `requestCode()` keep the
original nonrenewable behavior. To opt in directly, use
`let code = try await flow.requestCode(renewable: true)` in Swift or
`val code = flow.requestCode(renewable = true)` in Kotlin. Pass the credential
from `waitForAuthorization` to the store-backed client below. Older servers can
return a regular token. Saved credentials without refresh fields
still load, and the client uses their bearer token as before.

Save the approved credential first and use **one client per account**. On
relaunch, construct the client from the latest saved record. Passing only
the access token to the Swift client discards the renewal information.

```swift
let code = try await flow.requestCode(renewable: true)
// Display the code and open the verification URL.
if case .authorized(let credential) = try await flow.waitForAuthorization(code) {
    let account = ForgeAccountID(host: credential.host, login: credential.user?.login ?? "")
    try store.save(credential, for: account)
    let client = GitboyClient(credential: credential, store: store) { expiry in
        // Update the app's expiry indicator on the main actor.
    }
    let user = try await client.currentUser()
}
```

```kotlin
store.save(credential)
val client = ForgeClient(credential, store) { expiry ->
    // Update the app's expiry indicator on the UI thread.
}
val user = client.currentUser()
```

Use the same credential store for initial sign-in and renewal. Omitting it
keeps rotations in memory only. Call `close()` when retiring a Kotlin client.
`isExpired` and `expiresSoon` treat an unknown expiry as unknown. The optional
`onExpiry` callback reports a known access deadline one minute ahead, or
immediately inside that window. It runs off the UI thread. GitHub also accepts
expiry metadata through `GitHubHTTPTransport(credential:onExpiry:)` in Swift
and `ForgeClient` in Kotlin. GitHub tokens remain caller-supplied.

The first request in that minute, or after waking past expiry, renews a
gitboy grant. Concurrent requests share the exchange. `currentCredential()`
also checks for renewal. When present, `expires_in` sets the local deadline
from receipt time. `serverExpiresAt` retains the server's absolute timestamp.
A 401 with a renewable credential triggers one renewal and at most one retry
of that request. A server refusal (`400 invalid_grant`) signs out the account
unless another writer has already saved a newer credential.

Clients check the saved account before using a cached renewable token, then
at most once every three seconds during ordinary requests. A local store
change, a 401 or a revoked stream prompts an immediate check. Removing the
account ends the session. A locked store still allows a valid access token.

The store marks a renewal in progress without removing the grant. The exchange
has a 20-second deadline. Cancelling a waiter leaves the shared exchange running.
Other clients wait up to 30 seconds for the result. An interrupted exchange can
retry the saved grant after a short delay. If the server already rotated it,
reuse can revoke that sign-in. Keep the client alive after a storage failure.
It uses the valid access token and retries saving a new pair on later requests.
Custom stores shared by multiple writers should implement atomic `replace`.
Keychain items saved before revisions were added need an ordinary save
before a conditional replacement or deletion can succeed.

### Line comments in pull request reviews

Check `capabilities.contains(.lineComments)` in Swift or
`forge.supportsLineComments` in Kotlin (import `forgekit.supportsLineComments`). GitHub supports this with the built-in
client. gitboy supports whole reviews and conversation comments only.

Call `reviewThreads` with a nil or null cursor, then pass each page’s `next`
to get more threads. Each thread includes the root comment and all replies.
An error loading replies fails the page. Outdated threads use the original
line numbers when current coordinates are missing.

For viewing, `diff(of:)` in Swift and `pullDiff` in Kotlin use GitHub’s pull
request endpoint. Pull requests read access is sufficient. The returned
patch has no known head.

For line comments, display the patch from `reviewDiff(of:)` in Swift or
`reviewDiff(repo, number)` in Kotlin. Comparing the base and head commits
requires Contents read access on private repositories. Submitting a review
requires Pull requests write access. Build each
`ForgeReviewPosition` from that displayed `ForgePullDiff`. A diff without
a known head is read-only for line comments.

Supply one-based `oldLine` for a deletion or `newLine` for an addition.
Keep both for context and both `oldPath` and `newPath` for a rename.
Positions also preserve optional `baseSHA` and `startSHA` from the original
comparison. GitHub uses the new path and line when available and falls back
to the old path or line independently. Wrap the position and body in a
`ForgeLineComment`. For an inclusive range, also set `oldStartLine` or
`newStartLine` on the comment.

Pass `comments` to `review` with the verdict and body. All comments must
share one revision. ForgeKit checks the current head and posts one review
with the displayed commit as `commit_id`. Use the thread’s `id` with
`reply` or `setReviewThreadResolved`. Pass `false` to reopen a thread.

Catch `ForgeSubmissionUncertain` separately in both languages. A lost or
unverifiable answer means the change may have been sent. Read the reviews
or thread before deciding whether to submit again. These writes never
follow redirects or retry automatically.

### gitboy runners, reviews and reruns

A monitoring token with `read:repo` can call `runnerFleet()` to list personal,
organization, repository and visible instance runners in one request. Account
permissions still apply. Instance runners are read-only. A named account in
the server's organization scope can be a user or an organization. When
`unverifiedAccount` is present, show that name and disable pause and removal.
Use the account's own runner list to manage its registrations.

For an older server, pass the scopes to read separately with
`runnerFleet(fallbackScopes:)` in Swift or `runnerFleet(fallbackScopes)` in
Kotlin. The default fallback reads personal runners. The scoped `runners`
calls still work independently.

`ForgeRunner.canStartSession` is the server's answer for the signed-in user.
`ForgeComputer.isOnline` uses it even when the local clock disagrees. When
the field is missing, a computer needs an online status and a heartbeat
within 60 seconds. Runner reachability still uses its own 120-second window.

Pull details use the review list, including an empty list, and follow any
`next_cursor` returned by the server. To read reviews alone, use
`GitboyClient.pullReviews(in:number:)` or Kotlin's `pullReviews(repo, number)`.
Both use the embedded reviews if the list route is missing. If another
list error occurs, pull details retain any embedded reviews. A standalone
review request reports the error. Cancellation and account changes stop
the operation.

Whole-pipeline reruns need repository write access and `write:repo`. The
server has no capability field for this action. Call `checkRerunSupport`
explicitly with a writable repository before loading the run. The check
posts to the rerun route with pipeline number zero, which gitboy rejects
with `400 validation_failed` before looking up a pipeline. A 404 answers
false for the checked repository while retaining previously confirmed
support. A 405 disables reruns. Ordinary reads never send this check.

```swift
let supported = try await client.checkRerunSupport(in: repo)
let detail = try await client.run(in: repo, id: runID)
if supported, detail.canRerunAll {
    // On confirmation
    try await client.perform(.rerunAll, on: detail.run)
}
```

In Kotlin, check the result of `client.checkRerunSupport(repo)`, then check
`client.capabilities.rerunWholeRun` and `detail.canRerunAll`. A rerun creates
new attempts in the same pipeline. A conflict is returned to the caller.
Retrying failed jobs remains a separate action.

### Saving credentials

Pass a Keychain service specific to your app, and use the login verified by the
forge to identify the account:

```swift
let store = ForgeKeychainCredentialStore(
    service: "com.example.app.forge",
    accessibility: .whenUnlockedThisDeviceOnly
)
let account = ForgeAccountID(host: host, login: user.login)
try store.save(credential, for: account)
let accounts = store.accounts(on: host)
let saved = store.credential(for: account)
```

Account logins are case-insensitive. `credential(for: host)` reads the most
recently saved account on that host, or the account last selected with
`setDefault(_:)` if no account has been saved since. Use `remove(_:)` to sign
out of one account. The older host-based methods still work. A host-based
delete removes the default account, and a host-based save uses the login in
the credential, with an empty login for credentials without a user.

Keep the same service when upgrading. Existing Keychain credentials move on
first access. A credential with no login remains available under the empty
login until a named account is successfully saved on that host.

The default protection is `.afterFirstUnlockThisDeviceOnly`. Use
`.whenUnlockedThisDeviceOnly` to limit access to when the device is unlocked.
Saving an account again applies the configured protection to its existing
item. On macOS, new items use the data-protection Keychain, which uses the
app's code-signing entitlements to determine access.

Use `ForgeInMemoryCredentialStore()` for storage that lasts only as long as
the store is retained.

For additional GitHub requests, extend
`GitHubHTTPTransport` and use its public `request` and `get`, so the auth,
redirect and throttling rules exist once.

## Files in a GitLab project

`GitLabFiles` reads and writes single files in one branch, for apps that keep
their data in a repository. Every write names the version it replaces and
throws `GitLabError.conflict` when the file has changed. `GitLabSignIn` signs
in to gitlab.com or an instance of your own with PKCE and no secret. ForgeKit
does not store GitLab grants; save both tokens after every renewal.

## Issue triage

Use `.issueTriage` to show issue editing controls. On GitHub, a custom
transport can provide these operations by conforming to
`GitHubIssueTriageTransport`. Both hosts accept pull request numbers in
`issue(in:number:)`, so the returned issue can also be edited, assigned,
labeled or reacted to.

Gitboy tokens need `read:issue` to list repository labels and `write:issue`
for changes. Replacing labels by name uses both scopes. Editing a pull
request's title or body also requires `write:repo`.

## ForgeUI

Add `.product(name: "ForgeUI", package: "forgekit")` to your app target.
ForgeUI views support iOS 16 and macOS 13. The diff parser, ANSI parser,
syntax highlighter, log line index, and theme values also work on Linux.

```swift
import ForgeKit
import ForgeUI
import SwiftUI

struct ReviewOutput: View {
    let diff: ForgePullDiff
    let log: String

    var body: some View {
        TabView {
            ForgeDiffView(diff: diff)
                .tabItem { Label("Changes", systemImage: "doc.text") }
            ForgeLogView(text: log)
                .tabItem { Label("Log", systemImage: "terminal") }
        }
        .forgeUITheme(theme)
    }

    private var theme: ForgeUITheme {
        var theme = ForgeUITheme.default
        theme.codeFont = ForgeUIFont(size: 14)
        theme.additionBackground = ForgeUIColor(0xe1f5eb, dark: 0x153629)
        theme.tokenColors[.keyword] = ForgeUIColor(0x2456a6, dark: 0x92baff)
        theme.ansiPalette[6] = ForgeUIColor(0x2456a6, dark: 0x92baff)
        return theme
    }
}
```

Use `ForgeMarkdownView(markdown:)` for descriptions and comments, and
`ForgeCodeView(text:language:)` for source files. Markdown links use the
surrounding SwiftUI `openURL` action.

Use `ForgeLiveLogView(forge:job:)` to consume `Forge.liveLog(of:)`.
The view follows incoming output until you scroll up and offers a jump
back. It retains up to 512 KiB by default and drops older output in batches.
Pass `maxBytes` to set a different limit. Both log views show ANSI styles,
fold sections, step through error lines and search.

To place your own status line and menu items around a log, give a
`ForgeLogModel` its text and show it in a `ForgeLogReader`. For one file's
changes use `ForgeDiffReader(document:)` with a `ForgeDiffDocument(patch:)`;
it can show both sides, step between changes and draw your notes under a line.
`forgeLogTheme(_:)` and `forgeDiffTheme(_:)` take SwiftUI colors directly.

The two macOS apps in `Examples/ForgeUIDemo` show the same diff and log with
different code fonts, diff colors, and terminal palettes. Run either from
the repository root.

```sh
swift run --package-path Examples/ForgeUIDemo ReviewDemo
swift run --package-path Examples/ForgeUIDemo BuildDemo
```

## gitboy errors

Swift and Kotlin use gitboy's `code` to identify a missing token scope and
to handle device sign-in. A 403 with `token_scope_required` produces
`missingScope` in Swift and `MissingScope` in Kotlin. For display, ForgeKit
uses `required_scope` when supplied, then a scope name in a message such as
`Token requires read:issue`. If neither gives a name, the scope is empty
and the error still identifies a missing permission.

In Swift, a 409 with `pr_head_changed` or `pr_target_changed` during a merge
returns `.headMoved`. A blocked merge keeps all nonempty reasons from `details`.
Starting an agent session can return a 429 for the active session limit
(`.conflict`) or for throttling (`.rateLimited`, with `Retry-After` when
available). Live logs and pipeline watches read `code` on terminal events
for revoked access and deletion.

Unknown HTTP error codes keep the usual HTTP status handling. Only responses
without a code use the older message checks, device `error`, or stream
`status` to recognize these conditions.

## Contract fixtures

[Fixtures](Fixtures/README.md) records the JSON responses ForgeKit decodes and
the model fields clients depend on. Swift tests replay them through ForgeKit,
and the Kotlin fixture tests read the same files.

Run `node scripts/check-contract.mjs --self-test` with Node 20 or newer. gitboy
CI can check responses from a seeded instance with `--base-url` or from saved
answers with `--offline`. The checker compares required paths and JSON types
and reports changes to required fields and stable error codes.

## Watch runs and agent sessions

`forge.watch(run)` yields the current run detail, including jobs, and then each
change through completion. gitboy streams pipeline events on Apple platforms.
GitHub and gitboy on Linux poll with backoff and wait out rate limits.

```swift
for try await detail in forge.watch(run) {
    render(detail)
}
```

`forge.watch(session)` follows the same pattern for agent sessions. Check
`.watchAgentSessions` before offering it. GitHub apps can supply a session read
by conforming their adapter to `GitHubAgentSessionTransport`. Cancel the
consumer's task to stop the underlying work.

For paginated lists, append each `ForgePage` to a `ForgePagedList` and use its
`nextCursor` to fetch more. Refresh with the first page to update the top of the
list while keeping later rows visible. If the first page ends on a different
item, continue from the new `nextCursor` to pick up displaced rows. Items are
deduplicated by ID.

## Demo mode and UI tests

Add `.product(name: "ForgeKitTesting", package: "forgekit")` to your app's
demo or UI test target. Use `FixtureForge` anywhere your app accepts a
`Forge`. Each instance starts with its own state and runs entirely in memory.

```swift
import ForgeKit
import ForgeKitTesting

var data = FixtureForge.Data.sample
data.user = ForgeUser(login: "alex", displayName: "Alex", avatarURL: nil)
let fixture = FixtureForge(data: data, latency: .milliseconds(150))
let forge: any Forge = fixture

// In a UI test, make the next operation fail once.
fixture.failNext = .notSignedIn
```

Use `FixtureForge()` for the built-in sample or pass your own
`FixtureForge.Data`. To demo a specific host, pass its `host` and
`capabilities` (for example, `.github` for both). The default enables all
features, and log streams replay stored output and finish with the job's
current status. Run and agent-session watches also follow mutations made in
the fixture.

## Version bumps

A ForgeKit version bump lands in its own PR in each app: update the `exact:`
version in `Package.swift`/`Package.resolved`, run that app's tests, and merge
nothing else with it. Never fold a version bump into a feature PR, and never
point an app at a branch or a local checkout.

## Layout

```
Package.swift
Sources/ForgeKit/       forge models, GitHub transport, gitboy client
Sources/ForgeUI/        rendering core and SwiftUI views
Sources/ForgeKitTesting/ in-memory forge and sample data
Tests/ForgeKitTests/    forge tests
Tests/ForgeUITests/     rendering core tests
Examples/ForgeUIDemo/   two themed macOS apps
.github/workflows/      CI: macOS and Linux
kotlin/                 the Android library
```

`AgentSendLink.swift` intentionally stays in PhrenKit: it depends on
`WorktreeBranch`, which is not part of the forge layer.

## Build and test

```sh
swift build
swift test
```

The package supports iOS 16 and macOS 13. It also builds and tests on Linux,
which is what CI's second job runs: there the Keychain is an in-memory store,
a live log is read whole instead of streamed, and the three job-log redirect
tests are skipped. Every push and pull request runs both jobs
(`.github/workflows/ci.yml`).
