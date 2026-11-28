# ForgeKit

ForgeKit is a Swift client for code hosts. It speaks one `Forge` protocol to
two hosts, so one set of screens works against either:

- **GitHub**, through a small `GitHubTransport` (ForgeKit ships
  `GitHubHTTPTransport`, a URLSession implementation with bearer auth and
  origin-pinned redirects).
- **gitboy**, through `GitboyClient`, including device-flow sign-in.

What it covers on both hosts: the signed-in user, repositories, issues, pull
requests (detail, reviews, checks, merge, merge when green, update branch,
conversation, diff), CI runs, jobs and logs, starting a run, and runners.
gitboy adds live logs over SSE, pausing runners, and agent sessions (sending
an issue to an agent on one of your computers).
`forge.capabilities` says what a host can do, so a screen shows or hides a
control instead of asking which host it is on.

It was extracted from `PhrenKit/Sources/PhrenKit/Forge/` in phren-apps. See
[`PHRENKIT_ADAPTER.md`](PHRENKIT_ADAPTER.md) for the phren-apps changes and
[`CHANGELOG.md`](CHANGELOG.md) for what each version changed.

ForgeKit depends on Foundation only. On Apple platforms it uses Security for
the gitboy credential Keychain; elsewhere it falls back to an in-memory store
for tests. The separate ForgeUI product adds reusable SwiftUI views for diffs,
Markdown, source code, and job logs.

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
The view follows incoming output while you're at the bottom and offers a
jump back when you scroll up. Both log views show ANSI styles and support
collapsible groups.

The two macOS apps in `Examples/ForgeUIDemo` show the same diff and log with
different code fonts, diff colors, and terminal palettes. Run either from
the repository root.

```sh
swift run --package-path Examples/ForgeUIDemo ReviewDemo
swift run --package-path Examples/ForgeUIDemo BuildDemo
```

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
Sources/ForgeUI/        rendering core and SwiftUI views
Tests/ForgeKitTests/    forge tests
Tests/ForgeUITests/     rendering core tests
Examples/ForgeUIDemo/   two themed macOS apps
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
