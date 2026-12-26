# ForgeKit for Android

ForgeKit provides a coroutine-based client for GitHub and self-hosted gitboy.
It requires Android API 26 or newer. Create a client from a personal token or
from a gitboy device-flow credential.

From this checkout, use JDK 21 and Android SDK Platform 37 to build and install
the versioned AAR and Maven metadata in your local Maven repository.

```sh
cd kotlin
./gradlew assembleRelease testDebugUnitTest
./gradlew publishReleasePublicationToMavenLocal
```

Add `mavenLocal()` to the app's dependency repositories and pin the library
version in the app module.

```kotlin
dependencies {
    implementation("dev.gitboy:forgekit:0.1.0")
}
```

The app owns sign-in UI and account selection. A gitboy app requests a device
code, displays the user code and opens the validated verification URL, then
calls `waitForAuthorization` from a cancellable coroutine. Add `write:user`
to the requested scopes when the app lets users mark notifications as read
or watch repositories.

```kotlin
val host = ForgeHost.gitboy("gitboy.example.com")
val flow = GitboyDeviceFlow(host, clientName = "My Android app")
val code = flow.requestCode(renewable = true)
// Show code.userCode and open code.verificationURIComplete ?: code.verificationURI.
when (val result = flow.waitForAuthorization(code)) {
    is GitboyDeviceFlow.PollState.Authorized -> {
        val store = AndroidKeystoreCredentialStore(context)
        store.save(result.credential)
        val forge: Forge = ForgeClient(result.credential, store)
        val repositories = forge.repos()
    }
    else -> { /* Update the sign-in UI for expiry or denial. */ }
}
```

Calling `requestCode()` without arguments keeps the original device grant.
For renewable sign-in, use the same store for initial sign-in and subsequent
rotations. On launch, read the latest saved credential and pass it and the
store to `ForgeClient`. A 401 can retry once after renewal. If another client
removes the saved account, `ForgeSessionError.SignedOut` ends the session.
A temporarily unavailable store still permits requests with a valid token.

For GitHub, construct a `ForgeCredential` with `ForgeHost.github` and a token
supplied by your app. The Keystore-backed store supports multiple accounts and
keeps encrypted credentials in the app's no-backup directory. A token without
a login occupies one account per host, listed with the empty login. Saving
another such token replaces that account. Saving a named account removes
the anonymous one on that host. For multiple accounts, set each credential's
user from the forge's verified login before saving.

`ForgeClient`
captures one credential, so create a new client when changing accounts.

On `CredentialStoreUnavailable`, keep the saved accounts and retry later.
On `CredentialStoreCorrupt`, offer to sign in again. After the user confirms
that all accounts in this namespace can be discarded, call
`AndroidKeystoreCredentialStore.reset()`. It removes the file and key without
reading the damaged document. An unsupported format may still be readable
by a newer app version.

Use `Forge.capabilities` to decide which controls to show. Repository lists,
runners, workflows and runs, pull requests, issues, and notifications use
provider-neutral models. Pull request and issue operations are read-only in
this version. Pass `ForgePage.next` back as the next cursor. Timestamps and
web URLs are represented as ISO 8601 strings and HTTP(S) URL strings.

The JVM unit tests exercise the production client against the same root
[contract fixtures](../Fixtures/README.md) used by Swift and gitboy CI.
