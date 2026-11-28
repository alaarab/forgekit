# ForgeKit for Kotlin

The Kotlin fixture tests read the same root [Fixtures](../Fixtures/README.md)
as Swift and gitboy CI. They check Kotlin deserialization against the shared
expected user and runner/computer models. The Android client is planned for
Phase 3.

Run the fixture tests with JDK 21 and Gradle 9.3:

```sh
gradle -p kotlin test
```
