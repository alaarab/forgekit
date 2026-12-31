# Adopting ForgeKit in phren-apps (PhrenKit)

ForgeKit is the forge layer that used to live in
`apps/ios/PhrenKit/Sources/PhrenKit/Forge/`. This is the exact list of changes
PhrenKit needs to depend on it. The goal is no copy of the forge layer left in
PhrenKit and no duplicate public type names.

## 1. Add the package dependency

In `apps/ios/PhrenKit/Package.swift` (or the Xcode project's package
references), pin an exact version:

```swift
dependencies: [
    .package(url: "https://github.com/alaarab/forgekit.git", exact: "0.1.0"),
],
targets: [
    .target(
        name: "PhrenKit",
        dependencies: [
            .product(name: "ForgeKit", package: "forgekit"),
        ]
    ),
]
```

Never use a branch or a local path for a shipping app. A version bump is its
own PR in phren-apps.

## 2. Delete the moved files

Delete every file in `Sources/PhrenKit/Forge/` **except**
`AgentSendLink.swift`. That file stays in PhrenKit because it depends on
`WorktreeBranch`. Add `import ForgeKit` to it; it uses `ForgeHost`,
`ForgeRepo`, `ForgeIssueDetail`, `ForgeKind` and friends, all unchanged.

The moved files are:

```
Forge.swift
ForgeCredential.swift
ForgeIssues.swift
ForgePulls.swift
ForgeRunners.swift
ForgeRuns.swift
ForgeSSE.swift
GitboyClient.swift
GitboyClient+Issues.swift
GitboyClient+Pulls.swift
GitboyClient+Runs.swift
GitboyClient+Runners.swift
GitboyDeviceFlow.swift
GitHubForge.swift
GitHubForge+Issues.swift
GitHubForge+Pulls.swift
GitHubForge+Runs.swift
GitHubForge+Runners.swift
```

## 3. Change imports

Any file that used the moved types now needs `import ForgeKit`: the Forge
screens, `AgentSendLink.swift`, and the GitHub client files that name the
shared DTOs or errors (see below). `ForgeHost`, `ForgeRepo`, `ForgeIssue`,
`ForgePullRequest`, `ForgeRun`, `ForgeRunner`, `ForgeError`, `GitboyClient`,
`GitboyDeviceFlow`, `GitHubForge`, `ForgeCredential` and
`ForgeCredentialStore` keep their names, initializers and methods.

## 4. Delete the copied public types

ForgeKit now owns these. Delete PhrenKit's definitions, or the app will have
two public types with the same name and ForgeKit's errors/DTOs will not match
what PhrenKit catches.

- `GitHubError` — delete from `Sources/PhrenKit/GitHub/GitHubModels.swift`.
  ForgeKit's copy is public and identical. `GitHubError.http`,
  `.shaConflict`, `.rateLimited`, `.notAuthenticated`, `.invalidResponse`,
  `.treeTruncated`, `isShaConflict`, `isRepoAccessDenied` and the error wording
  are unchanged.
- `GitHubRedirectPolicy` — delete
  `Sources/PhrenKit/GitHub/GitHubRedirectPolicy.swift`. ForgeKit's copy is
  public. Keep using `GitHubRedirectPolicy.shared` and
  `.allows(_:)` exactly as before. ForgeKit also exports
  `GitHubHTTPSOnlyRedirectPolicy` and `GitHubLogURL`, so PhrenKit's job-log
  code can use those too.
- `GitHubUser` and `GitHubRepo` — delete from
  `Sources/PhrenKit/GitHub/GitHubModels.swift`; ForgeKit's copies carry the
  same fields and public memberwise initializers (`GitHubUser(login:name:
  avatarUrl:)`, `GitHubRepo(id:fullName:name:owner:isPrivate:defaultBranch:
  pushedAt:permissions:)`, `GitHubRepo.Owner(login:)` and
  `GitHubRepo.Permissions(push:)`), so `GitHubReposTests` and
  `SessionRecoveryTests` keep compiling unchanged. Keep `GitRef`, `GitTree`,
  `GitBlob`, `ContentsPutResponse` and `DeviceCodeResponse` in PhrenKit; they
  are not part of the forge layer.
- GitHub wire DTOs — delete these definitions from PhrenKit and use
  ForgeKit's public copies:
  - `GitHubClient+Issues.swift`: `GitHubIssueDTO`,
    `GitHubIssueCommentDTO`
  - `GitHubClient+Pulls.swift`: `GitHubPullDTO`, `GitHubPullActor`,
    `GitHubPullBranchRef`, `GitHubPullReviewDTO`, `GitHubCheckRunDTO`
  - `GitHubClient+Actions.swift`: `GitHubRunDTO`, `GitHubJobDTO`
  - `GitHubClient+Runners.swift`: `GitHubRunnerDTO`

  Keep PhrenKit's page wrappers (`GitHubIssueSearchPage`,
  `GitHubCheckRunsPage`, `GitHubRunsPage`, `GitHubJobsPage`,
  `GitHubRunnersPage`) and any label helper; they are private to the client
  and can refer to ForgeKit's DTOs. If you keep `GitHubRunnerLabelDTO`, keep it
  internal.

`ISO8601Dates` is **not** exported by ForgeKit (its parser is internal), so
PhrenKit keeps its own `Sessions/ISO8601Dates.swift` unchanged.

### Symbols that stay public for PhrenKit

These are used by PhrenKit code or tests that stay in the app. Keep them in
your call sites and do not delete the tests that exercise them:

- `ForgeHost.isValidHost(_:)` — public static; `AgentSendLink.swift` calls it
  to validate the bare host it parsed from an `agent-send://` URL.
- `GitHubError.repoSlug(from:)` — public static;
  `PhrenKitTests/GitHubClientTests.swift` asserts the path classification
  directly (lines 163–164). It is also what `errorDescription` uses.
- `GitHubUser(login:name:avatarUrl:)`,
  `GitHubRepo(id:fullName:name:owner:isPrivate:defaultBranch:pushedAt:
  permissions:)`, `GitHubRepo.Owner(login:)` and
  `GitHubRepo.Permissions(push:)` — public memberwise initializers;
  `GitHubReposTests.swift:91` and `SessionRecoveryTests.swift:396` construct
  these. The synthesized parameter labels and order are unchanged.

All other `Forge*` models already had public initializers in PhrenKit and keep
them in ForgeKit.

## 5. Conform GitHubClient to GitHubTransport

ForgeKit's `GitHubForge` now takes `any GitHubTransport`:

```swift
public struct GitHubForge: Forge {
    public init(client: any GitHubTransport)
}
```

`GitHubClient` should satisfy that protocol with its existing methods. Make
the witness methods `public` (they are currently internal) in:

- `GitHubClient.swift`: `currentUser()`, `listRepos(page:perPage:)`
- `GitHubClient+Issues.swift`: `listIssues`, `searchIssues`, `issue`,
  `issueComments`, `createIssue`, `createIssueComment`, `setIssueState`
- `GitHubClient+Pulls.swift`: `listPulls`, `pull`, `pullReviews`,
  `checkRuns`, `mergePull`, `submitPullReview`
- `GitHubClient+Actions.swift`: `workflowRuns`, `workflowRun`,
  `workflowRunJobs`, `rerunRun`, `rerunFailedJobs`, `cancelRun`, `rerunJob`,
  `jobLog`
- `GitHubClient+Runners.swift`: `runners(scope:)`,
  `removeRunner(scope:runnerID:)`

Then the exact extension is empty, because the methods already have the
required names, labels, argument types and return types:

```swift
import ForgeKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension GitHubClient: GitHubTransport {}
```

The protocol's requirements are all `async`; an actor's isolated methods can
witness them, so no `nonisolated` wrappers are needed. `request`,
`encodePath`, `repoPath`, `ensureOK` and the page wrappers stay internal.

Call sites do not change:

```swift
GitHubForge(client: githubClient)
```

## 6. Keychain and saved credentials

ForgeKit's `ForgeCredentialStore` keeps the existing storage contract:
generic password, service `com.phren.ios.forge`, account = `host.id`,
`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. Credentials saved by the
old PhrenKit code load without migration.

The static API is unchanged:

```swift
try ForgeCredentialStore.save(credential)
let result = ForgeCredentialStore.read(host)   // .found/.missing/.locked/.unavailable/.invalidData
try ForgeCredentialStore.delete(host)
let hosts = ForgeCredentialStore.storedHosts()
```

For testability, ForgeKit also publishes `ForgeCredentialStoring` and
`ForgeKeychainCredentialStore` (the default Security implementation). The
static `ForgeCredentialStore` façade is what the app calls; use the protocol
only if you want to inject fake storage.

GitHub tokens are untouched: they remain in PhrenKit's `KeychainStore` with
service `com.phren.ios.github`. ForgeKit does not read or write that item.

## 7. Errors

ForgeKit's `ForgeError` replaces every use of `PhrenKitError` inside the forge
layer. It has the existing cases plus one new case:

```swift
case validation(String)   // local validation or Keychain failure
```

If PhrenKit has an exhaustive `switch` over `ForgeError`, add `.validation`
(or a `default`). The gitboy `ForgeError` cases and their
`errorDescription` wording are otherwise unchanged.

`GitHubError` is ForgeKit's copy (see step 4); its cases and wording are
unchanged.

## 8. Demo mode

PhrenKit's `DemoGate` was an app-level check called by `GitHubClient` and by
the gitboy transport. ForgeKit has no dependency on `DemoGate`:

- PhrenKit's own `GitHubClient` still calls `DemoGate.check()` in its
  `request` method, so GitHub requests keep the demo refusal.
- ForgeKit's `GitboyClient` no longer calls `DemoGate`. If Phren still needs
  gitboy requests to refuse in demo mode, gate at the screen/service layer
  that owns the demo switch, or wrap `GitboyClient` behind a PhrenKit façade
  that checks `DemoGate` first. Do not add a `DemoGate` dependency back into
  ForgeKit.

## 9. Tests

PhrenKit's forge tests move with ForgeKit and are deleted from PhrenKit:
`ForgeTests.swift`, `ForgeIssuesTests.swift`, `ForgePullsTests.swift`,
`ForgeRunsTests.swift`, `ForgeGitHubRunsTests.swift`,
`ForgeRunnersTests.swift`. The `StubURLProtocol` helper they used lived in
`GitHubClientTests.swift`; ForgeKit carries its own copy in
`Tests/ForgeKitTests/TestSupport.swift`, so PhrenKit's
`GitHubClientTests.swift` keeps its version for the client tests that stayed.

---

# Moving phren-apps from 0.1.0 to 0.2.0

Everything above describes the 0.1.0 adoption, which is done. These are the
changes the 0.2.0 version bump needs, in its own pull request.

## Required

1. **Bump the pin** to `exact: "0.2.0"` in `PhrenKit/Package.swift`,
   `PhrenLive/Package.swift` and `project.yml`.

2. **Add `pullDiff` to `GitHubClient`.** `GitHubTransport` has one new
   requirement. In `GitHubClient+Pulls.swift`:

   ```swift
   public func pullDiff(owner: String, repo: String, number: Int) async throws -> String {
       let path = try Self.repoPath(owner: owner, repo: repo) + "/pulls/\(number)"
       let (data, http) = try await request(path, accept: "application/vnd.github.diff")
       try Self.ensureOK(http, data: data, path: path)
       return String(decoding: data, as: UTF8.self)
   }
   ```

3. **Error wording in tests.** Any test that asserts "You're not signed in to
   this gitboy host.", "Your gitboy token needs the … scope." or "The forge
   sent a response Phren couldn't read." needs the new sentences (`Forge.swift`,
   `ForgeError.errorDescription`).

4. **Narrow `FixtureForge.capabilities`.** It answers with the `.github` or
   `.gitboy` preset, and the presets now include `.pullComments`, `.pullDiffs`
   and `.agentSessions`. `FixtureForge` keeps compiling, because every new
   `Forge` method has a default implementation, but those defaults refuse. So
   until the fixture implements them, subtract the three flags; otherwise the
   first screen that gates on one shows a control the demo cannot back.

## What the app can now delete or simplify

- **GitHub errors.** `GitHubForge` throws `ForgeError`, so the screens'
  `ForgeError` handling (`ForgeRetryView`, `ForgeRunnersView.accessSentence`)
  now sees GitHub failures too. Two limits:
  - GitHub does not name the scope it wants, so a GitHub 403 arrives as
    `.unauthorized` with GitHub's message, never as `.missingScope`. The
    "Required scope" link stays gitboy-only.
  - Keep the 403/404 rewrite in `GitHubClient+Runners.swift`. It is what
    gives the runners screen its "You need admin access…" sentence; without
    it a 404 there arrives with the general repository-access explanation.
- **Host checks become capability checks.**
  - `ForgeRunDetailView`: job cancel and play are `.cancelJob` and `.playJob`.
  - `ForgeHubView`: the account-wide runners link is `.accountRunners`.
  - `ForgeRepoView`: the pull requests row is `.pullRequests`.
- **Pasted tokens.** `GitboySignInView` saves a pasted token with
  `scopes: []`. Call `GitboyClient.tokenInfo()` after `currentUser()` and save
  its scopes and expiry instead. It needs `read:user` and answers nil when the
  host cannot tell which token this is, so treat a thrown error or nil as
  "scopes unknown" (`try?`), not as a failed sign-in.
- **The second copy of the GitHub client.** `GitHubHTTPTransport` now has
  what `GitHubClient.request` added on top of it: `preflight` (pass
  `{ try DemoGate.check() }`) and `etagKey`. `request`, `get`, `ensureOK`,
  `encodePath` and `repoPath` are public. `GitHubClient` can become an
  extension of `GitHubHTTPTransport` that adds only what ForgeKit does not
  have (`headSha`, `tree`, `blob`, `putFile`, `deleteFile`, `probeStore`, the
  GitHub App installation calls), and the duplicated endpoint files
  (`GitHubClient+Issues/Pulls/Actions/Runners.swift`) can be deleted.

## New screens the layer can now back

- The pull request conversation: `forge.comments(on:)`, `forge.comment(on:body:)`.
- The pull request's changes: `forge.diff(of:)` returns unified diff text.
- Agent sessions on gitboy: `forge.computers()`, `forge.agentSessions(on:)`,
  `forge.startAgentSession(on:computer:harness:)`, `forge.cancel(_:)`,
  `forge.myAgentSessions()`. Gate them on `.agentSessions`.

  `computers()` needs a gitboy server whose runner list includes
  `agent_harnesses`. As of 2026-11-09 gitboy's `GET /api/v1/user/runners`
  leaves it out, so the list comes back empty until the server sends it.

---

# Moving phren-apps from 0.2.0 to 0.3.0

Nothing is required beyond the pin. An app can go from 0.1.0 straight to
0.3.0 by doing the 0.2.0 steps above with `exact: "0.3.0"`.

- **`FixtureForge.capabilities`**: the presets also include `.startRuns`,
  `.autoMerge`, `.updateBranch` and `.markReady` now. Subtract them with the
  three from 0.2.0 until the fixture implements them.
- **GitHub screens get the new actions only when `GitHubClient` can make the
  requests.** `GitHubTransport` did not grow. The new requests are
  `GitHubWorkflowTransport` (list and start workflows) and
  `GitHubPullAutomationTransport` (update branch, auto-merge and ready for
  review; the last two are GraphQL mutations). Until `GitHubClient` conforms,
  or is rebuilt on `GitHubHTTPTransport`, which conforms already,
  `GitHubForge.capabilities` leaves those four flags out and gitboy screens
  have them alone.
- **What a screen can add**, each gated on its flag:
  - `forge.workflows(in:ref:)` and `forge.start(_:ref:inputs:)`.
  - `forge.enableAutoMerge(_:method:expectedHeadSHA:)`,
    `forge.disableAutoMerge(_:)`, and `detail.autoMerge` to show a queued
    merge. gitboy queues a merge or a squash, not a rebase.
  - `forge.updateBranch(of:expectedHeadSHA:)` and `forge.markReady(_:)`.

---

# Moving from 0.3.0 to 0.3.1

Only the pin changes: `exact: "0.3.1"` in the three places, and the resolved
files. 0.3.1 hardens gitboy sign-in (the approval page must be on the
instance, sign-in answers are bounded, a wrong address gets a clear error)
and changes no API.

---

# Moving from 0.3.1 to 0.3.2

Only the pin changes for phren-apps: `GitboySignInView` shows
`error.localizedDescription` and does not catch the sign-in errors by type.

---

# Moving from 0.3.2 or later to 0.4.0

Pin `exact: "0.4.0"` everywhere the version is named and update the resolved
files. 0.3.3 only lowered the minimum platforms and 0.3.4 only made
`GitboyDeviceFlow.poll(deviceCode:currentInterval:)` public.

- **`ForgeRunnerScope` has a new case, `.global`** (instance runners, read-only).
  An exhaustive `switch` needs a branch for it, for example in an app that seeds
  runners in its demo data.
- **Keep the same Keychain service.** Saved credentials move from host keys to
  account keys on first access and stay readable if the move fails. Test it with
  an app that was signed in before the update.
- **Sharing a sign-in between apps** is optional. Pass `accessGroup` to
  `ForgeKeychainCredentialStore`, with `legacyAccessGroup` and `legacyService`
  for credentials saved before, and add the group to each app's Keychain
  entitlement. Without it, sign-in works as before.
- `ForgeKitTesting` has its own `FixtureForge`. An app with a type of that name
  that imports the product must write the module name in front of it.
