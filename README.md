# ForgeKit

ForgeKit is a Swift client for code hosts. It speaks one `Forge` protocol to
two hosts, so one set of screens works against either:

- **GitHub**, through a small `GitHubTransport` (ForgeKit ships
  `GitHubHTTPTransport`, a URLSession implementation with bearer auth and
  origin-pinned redirects).
- **gitboy**, through `GitboyClient`, including device-flow sign-in.

What it covers on both hosts: the signed-in user, repositories, issues, pull
requests (detail, reviews, checks, merge, merge when green, update branch,
conversation, diff), CI runs, jobs and logs, starting and watching runs, and runners.
gitboy adds live logs over SSE, pausing runners, and starting and watching
agent sessions on your computers.
`forge.capabilities` says what a host can do, so a screen shows or hides a
control instead of asking which host it is on.

It was extracted from `PhrenKit/Sources/PhrenKit/Forge/` in phren-apps. See
[`PHRENKIT_ADAPTER.md`](PHRENKIT_ADAPTER.md) for the phren-apps changes and
[`CHANGELOG.md`](CHANGELOG.md) for what each version changed.

ForgeKit depends on Foundation only. On Apple platforms it uses Security for
the gitboy credential Keychain; elsewhere it falls back to an in-memory store
for tests.

## Who uses it

- **Phren iOS** (phren-apps): depends on an exact version and conforms its
  existing `GitHubClient` to `GitHubTransport`.
- **gitboy iOS** is planned to adopt it and does not yet. An app other than
  Phren passes its own name, scopes and Keychain service; see below.

## Using it from your own app

The defaults are Phren for iPhone's, because its saved credentials must keep
loading. Another app says who it is:

```swift
// The name gitboy shows on its approval page, and the scopes the token needs.
let flow = GitboyDeviceFlow(host: host,
                            clientName: "Example for iPhone",
                            scopes: ["read:user", "read:repo", "write:repo"])

// Its own Keychain service, so two apps never read each other's accounts.
let store = ForgeKeychainCredentialStore(service: "com.example.app.forge")
```

A token pasted by hand carries no scopes or expiry. Ask the host:

```swift
let info = try await GitboyClient(host: host, token: pasted).tokenInfo()
// info?.scopes, info?.expiresAt
```

For GitHub requests ForgeKit does not make (file contents, refs), extend
`GitHubHTTPTransport` and use its public `request` and `get`, so the auth,
redirect and throttling rules exist once.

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
list while keeping later pages. Items are deduplicated by ID.

## Pin an exact version

Add the package with an exact version, not a range:

```swift
.package(url: "https://github.com/alaarab/forgekit.git", exact: "0.3.2")
```

and the target dependency:

```swift
.product(name: "ForgeKit", package: "forgekit")
```

Use `exact:` rather than `from:` or a branch. An app should only move when a
ForgeKit release has been reviewed and its version bump is in that app's own
pull request.

## Version bumps

A ForgeKit version bump lands in its own PR in each app: update the `exact:`
version in `Package.swift`/`Package.resolved`, run that app's tests, and merge
nothing else with it. Never fold a version bump into a feature PR, and never
point an app at a branch or a local checkout.

## Layout

```
Package.swift
Sources/ForgeKit/       forge models, GitHub transport, gitboy client
Tests/ForgeKitTests/    forge tests
.github/workflows/      CI: macOS and Linux
kotlin/                 placeholder for the Phase 3 Kotlin module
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
