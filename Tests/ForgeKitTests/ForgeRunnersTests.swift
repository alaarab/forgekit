import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ForgeKit

/// Runner fleets over both forges: gitboy's heartbeat-window status and live
/// job rows, GitHub's admin-only list that knows neither.
final class ForgeRunnersTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func makeGitboy() -> GitboyClient {
        GitboyClient(host: .testGitboy, token: "test-token", session: StubURLProtocol.session())
    }

    private func makeGitHub() -> GitHubForge {
        GitHubForge(client: GitHubHTTPTransport(session: StubURLProtocol.session(), token: "test-token"))
    }

    private func gitboyJob() -> ForgeRunnerJob {
        ForgeRunnerJob(jobID: "j1", name: "test", status: "running", repository: "octo/app",
                       runNumber: 42,
                       startedAt: ISO8601Dates.parse("2026-11-03T11:59:00Z"),
                       webURL: URL(string: "https://gitboy.example.com/octo/app/pipelines/42?job=j1")!)
    }

    private func gitboyRunner(scope: ForgeRunnerScope = .mine) -> ForgeRunner {
        ForgeRunner(host: .testGitboy, scope: scope, runnerID: "r1", name: "mini",
                    labels: ["macos", "xcode"], isOnline: true, isPaused: false, isBusy: true,
                    lastSeenAt: ISO8601Dates.parse("2026-11-03T11:59:00Z"), version: "1.2.0",
                    os: "mini.local", capacity: 4, isEphemeral: false,
                    currentJobs: [gitboyJob()])
    }

    private func githubRunner(scope: ForgeRunnerScope) -> ForgeRunner {
        ForgeRunner(host: .github, scope: scope, runnerID: "7", name: "mac-mini",
                    labels: ["self-hosted"], isOnline: true, isPaused: false, isBusy: false,
                    lastSeenAt: nil, version: nil, os: "macOS", capacity: nil,
                    isEphemeral: false, currentJobs: [])
    }

    private func decodeRunnerDTO(_ json: String) throws -> GitboyRunnerDTO {
        try JSONDecoder().decode(GitboyRunnerDTO.self, from: Data(json.utf8))
    }
}

// MARK: - gitboy

extension ForgeRunnersTests {
    func testCombinedFleetKeepsRegistrationScopesAndUsesOneRead() async throws {
        try Fixture.stub("gitboy/fleet")
        let client: any Forge = makeGitboy()
        let rows = try await client.runnerFleet()
        XCTAssertEqual(rows.map(\.scope), [.mine, .org("acme"), .repo(owner: "octo", name: "app"), .global])
        XCTAssertEqual(rows.map(\.canStartSession), [true, false, false, false])
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["GET"])
        XCTAssertTrue(StubURLProtocol.requests.first?.url.hasSuffix("/api/v1/user/fleet") == true)
        let account = rows[1]
        XCTAssertEqual(account.unverifiedAccount, "acme")
        do {
            _ = try await client.setPaused(true, runner: account)
            XCTFail("An account name alone does not establish an organization")
        } catch ForgeError.validation(let message) {
            XCTAssertTrue(message.contains("account kind"))
        }
        do {
            try await client.remove(account)
            XCTFail("Expected a read-only account")
        } catch ForgeError.validation(let message) {
            XCTAssertTrue(message.contains("account kind"))
        }
        let instance = try XCTUnwrap(rows.last)
        do {
            try await client.remove(instance)
            XCTFail("Expected a read-only scope")
        } catch ForgeError.validation { }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testFleetFallsBackOnlyForMissingRouteAndDeduplicatesInheritedRows() async throws {
        try Fixture.stub("gitboy/fleet-legacy")
        try Fixture.stub("gitboy/runners")
        try Fixture.stub("gitboy/org-runners-legacy")
        try Fixture.stub("gitboy/repo-runners-legacy")
        let repo = ForgeRunnerScope.repo(owner: "acme", name: "app")
        let client = makeGitboy()
        let rows = try await client.runnerFleet(fallbackScopes: [.mine, .org("acme"), repo])
        XCTAssertEqual(rows.map(\.runnerID), ["run-1", "run-2", "run-3", "run-4"])
        XCTAssertEqual(rows.map(\.scope), [.mine, .org("acme"), repo, .global])
        XCTAssertEqual(StubURLProtocol.requests.count, 4)

        let reversed = try await client.runnerFleet(fallbackScopes: [repo, .org("acme"), .mine])
        XCTAssertEqual(reversed.map(\.runnerID), ["run-2", "run-3", "run-4", "run-1"])
        XCTAssertEqual(reversed.map(\.scope), [.org("acme"), repo, .global, .mine])
        XCTAssertTrue(reversed.allSatisfy { $0.unverifiedAccount == nil })
        XCTAssertEqual(StubURLProtocol.requests.count, 8)
        StubURLProtocol.stub("orgs/acme/runners/run-2", status: 200)
        try await client.remove(XCTUnwrap(reversed.first))
        XCTAssertEqual(StubURLProtocol.requests.last?.method, "DELETE")
        XCTAssertTrue(StubURLProtocol.requests.last?.url.hasSuffix("/orgs/acme/runners/run-2") == true)
        let personal = try await client.runnerFleet()
        XCTAssertEqual(personal.map(\.runnerID), ["run-1"])
        XCTAssertEqual(personal.map(\.scope), [.mine])
        XCTAssertEqual(StubURLProtocol.requests.count, 11)

        StubURLProtocol.reset()
        StubURLProtocol.stub("user/fleet", status: 403, body: #"{"error":"Token requires read:repo"}"#)
        do {
            _ = try await makeGitboy().runnerFleet()
            XCTFail("Expected a scope error")
        } catch {
            XCTAssertEqual(error as? ForgeError, .missingScope("read:repo"))
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testFleetStopsWhenSignInChangesDuringAnyRead() async throws {
        let routes = ["user/fleet", "user/runners", "orgs/acme/runners"]
        for (index, route) in routes.enumerated() {
            StubURLProtocol.reset()
            let client = makeGitboy()
            for path in routes {
                let status = path == "user/fleet" ? 404 : 200
                StubURLProtocol.stub(path, status: status, body: #"[{"id":"r1"}]"#) {
                    guard route == path else { return }
                    let changed = DispatchSemaphore(value: 0)
                    Task {
                        await client.setToken("second")
                        await client.setToken("test-token")
                        changed.signal()
                    }
                    XCTAssertEqual(changed.wait(timeout: .now() + 3), .success, "Account change timed out")
                }
            }
            do {
                _ = try await client.runnerFleet(fallbackScopes: [.mine, .org("acme")])
                XCTFail("Expected the fleet to discard a previous sign-in")
            } catch {
                XCTAssertEqual(error as? ForgeError, .notSignedIn)
            }
            XCTAssertEqual(StubURLProtocol.requests.count, index + 1)
        }
    }

    func testPublicComputerInitializerUsesTheLegacySessionWindow() async throws {
        let heartbeat = ISO8601Dates.string(from: Date().addingTimeInterval(-90))
        StubURLProtocol.stub("user/runners", status: 200, body: """
        [{"id":"r1","status":"online","last_seen_at":"\(heartbeat)","agent_harnesses":["codex"]}]
        """)
        let client = makeGitboy()
        let runners = try await client.runners(.mine)
        let runner = try XCTUnwrap(runners.first)
        XCTAssertTrue(runner.isOnline)
        let computer = ForgeComputer(runner: runner, harnesses: ["codex"])
        XCTAssertFalse(computer.isOnline)
        let loaded = try await client.computers()
        XCTAssertEqual(loaded.first, computer)
        XCTAssertTrue(ForgeComputer(runner: runner, harnesses: [], isOnline: true).isOnline)
    }

    func testSessionReadinessOverridesBothClockAnswers() async throws {
        let now = ISO8601Dates.string(from: Date())
        StubURLProtocol.stub("user/runners", status: 200, body: """
        [{"id":"r1","status":"online","last_seen_at":"\(now)","can_start_session":false,"agent_harnesses":["codex"]},
         {"id":"r2","status":"online","can_start_session":true,"agent_harnesses":["codex"]}]
        """)
        let computers = try await makeGitboy().computers()
        XCTAssertEqual(computers.map(\.isOnline), [false, true])
        XCTAssertEqual(computers.map { $0.runner.isOnline }, [true, false])
    }

    func testGitboyMineListMapsTheRunnerAndItsJobs() async throws {
        try Fixture.stub("gitboy/runners")

        let runners = try await makeGitboy().runners(.mine)
        let runner = try XCTUnwrap(runners.first)
        XCTAssertEqual(runners.count, 1)
        XCTAssertEqual(runner.id, "gitboy:gitboy.example.com/runner/run-1")
        XCTAssertEqual(runner.scope, .mine)
        XCTAssertEqual(runner.host, .testGitboy)
        XCTAssertEqual(runner.labels, ["macos", "xcode"])
        XCTAssertFalse(runner.isPaused)
        XCTAssertTrue(runner.isBusy)
        XCTAssertEqual(runner.version, "1.2.0")
        XCTAssertEqual(runner.capacity, 4)
        XCTAssertEqual(runner.os, "darwin")
        XCTAssertFalse(runner.isEphemeral)
        XCTAssertEqual(runner.currentJobs, [gitboyJob()])
        XCTAssertEqual(runner.lastSeenAt, ISO8601Dates.parse("2026-11-03T11:59:30Z"))

        XCTAssertEqual(StubURLProtocol.requests.last?.method, "GET")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/user/runners")
    }

    func testGitboyRunnerListAcceptsLegacyHostString() async throws {
        StubURLProtocol.stub("user/runners", status: 200,
                             body: #"[{"id":"r1","host":"mini.local"}]"#)

        let runners = try await makeGitboy().runners(.mine)

        XCTAssertEqual(runners.map(\.os), ["mini.local"])
    }

    func testGitboyOnlineWindowReadsTheInjectedClock() throws {
        let fixed = try XCTUnwrap(ISO8601Dates.parse("2026-11-03T12:00:00Z"))
        let mapping = GitboyRunnerMapping(host: .testGitboy, scope: .mine, now: { fixed })

        let fresh = try decodeRunnerDTO("""
        {"id":"r1","name":"mini","status":"online","last_seen_at":"2026-11-03T11:58:30Z"}
        """)
        let edge = try decodeRunnerDTO("""
        {"id":"r2","name":"edge","status":"online","last_seen_at":"2026-11-03T11:58:00Z"}
        """)
        let paused = try decodeRunnerDTO("""
        {"id":"r5","name":"paused","status":"paused","last_seen_at":"2026-11-03T11:59:59Z"}
        """)
        let stale = try decodeRunnerDTO("""
        {"id":"r3","name":"old","status":"online","last_seen_at":"2026-11-03T11:57:59Z"}
        """)
        let offline = try decodeRunnerDTO("""
        {"id":"r4","name":"off","status":"offline","last_seen_at":"2026-11-03T11:59:59Z"}
        """)

        XCTAssertTrue(try XCTUnwrap(mapping.runner(from: fresh)).isOnline)
        let pausedRunner = try XCTUnwrap(mapping.runner(from: paused))
        XCTAssertTrue(pausedRunner.isPaused)
        XCTAssertTrue(pausedRunner.isOnline)
        XCTAssertTrue(try XCTUnwrap(mapping.runner(from: edge)).isOnline, "exactly 120 s is still online")
        XCTAssertFalse(try XCTUnwrap(mapping.runner(from: stale)).isOnline)
        XCTAssertFalse(try XCTUnwrap(mapping.runner(from: offline)).isOnline,
                       "an offline status wins over a fresh heartbeat")
    }

    func testGitboyOrgAndRepoScopesUseTheirOwnPaths() async throws {
        try Fixture.stub("gitboy/org-runners")
        try Fixture.stub("gitboy/repo-runners")

        _ = try await makeGitboy().runners(.org("acme"))
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/orgs/acme/runners")

        _ = try await makeGitboy().runners(.repo(owner: "octo", name: "app"))
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/repos/octo/app/runners")
    }

    func testGitboySetPausedSendsStatusAndKeepsCurrentJobs() async throws {
        StubURLProtocol.stub("user/runners/r1", status: 200, body: """
        {"id":"r1","name":"mini","labels":["macos","xcode"],"ephemeral":false,
         "last_seen_at":"2026-01-01T00:00:00Z","version":"1.3.0","status":"paused"}
        """)
        StubURLProtocol.stub("user/runners/r1", status: 200, body: """
        {"id":"r1","name":"mini","labels":["macos","xcode"],"ephemeral":false,
         "last_seen_at":"\(ISO8601Dates.string(from: Date().addingTimeInterval(-10)))",
         "version":"1.3.0","status":"online"}
        """)

        let paused = try await makeGitboy().setPaused(true, runner: gitboyRunner())
        let resumed = try await makeGitboy().setPaused(false, runner: gitboyRunner())

        XCTAssertTrue(paused.isPaused)
        XCTAssertFalse(paused.isOnline, "an old heartbeat stays stale")
        XCTAssertEqual(paused.version, "1.3.0", "the answer wins")
        XCTAssertEqual(paused.capacity, 4, "the answer omits capacity")
        XCTAssertEqual(paused.os, "mini.local", "the answer omits the host")
        XCTAssertEqual(paused.labels, ["macos", "xcode"])
        XCTAssertTrue(paused.isBusy, "the answer omits busy")
        XCTAssertEqual(paused.currentJobs, [gitboyJob()], "the answer omits current jobs")

        XCTAssertFalse(resumed.isPaused)
        XCTAssertTrue(resumed.isOnline)
        XCTAssertEqual(resumed.currentJobs, [gitboyJob()])

        XCTAssertEqual(StubURLProtocol.requests.map { $0.method }, ["PATCH", "PATCH"])
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/user/runners/r1")
        XCTAssertEqual(StubURLProtocol.bodies, [
            #"{"status":"paused"}"#,
            #"{"status":"online"}"#,
        ])
    }

    func testGitboyRemoveDeletesTheRunner() async throws {
        StubURLProtocol.stub("user/runners/r1", status: 200, body: "{}")

        try await makeGitboy().remove(gitboyRunner())

        XCTAssertEqual(StubURLProtocol.requests.last?.method, "DELETE")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://gitboy.example.com/api/v1/user/runners/r1")
    }

    func testGitboyRunnerListNeedsReadRepo() async throws {
        try Fixture.stub("gitboy/error-runner-scope")

        do {
            _ = try await makeGitboy().runners(.mine)
            XCTFail("expected .missingScope for a 403 scope refusal")
        } catch {
            XCTAssertEqual(error as? ForgeError, .missingScope("read:repo"))
        }
    }
}

// MARK: - GitHub

extension ForgeRunnersTests {
    private var githubRepoScope: ForgeRunnerScope { .repo(owner: "octo", name: "app") }

    func testGitHubRepoListMapsRunnersAndLabels() async throws {
        try Fixture.stub("github/runners")

        let runners = try await makeGitHub().runners(githubRepoScope)

        XCTAssertEqual(runners.map(\.runnerID), ["7", "8"])
        XCTAssertEqual(runners[0].id, "github:github.com/runner/7")
        XCTAssertEqual(runners[0].host, .github)
        XCTAssertEqual(runners[0].scope, githubRepoScope)
        XCTAssertEqual(runners[0].name, "mac-mini")
        XCTAssertEqual(runners[0].labels, ["self-hosted", "macOS"])
        XCTAssertEqual(runners[0].os, "macOS")
        XCTAssertTrue(runners[0].isOnline)
        XCTAssertTrue(runners[0].isBusy)
        XCTAssertFalse(runners[0].isPaused, "GitHub has no paused runners")
        XCTAssertFalse(runners[0].isEphemeral)
        XCTAssertNil(runners[0].lastSeenAt)
        XCTAssertEqual(runners[0].currentJobs, [], "GitHub never says")

        XCTAssertFalse(runners[1].isOnline)
        XCTAssertFalse(runners[1].isBusy)
        XCTAssertEqual(runners[1].labels, ["linux"])

        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://api.github.com/repos/octo/app/actions/runners?per_page=100")
    }

    func testGitHubOrgListUsesTheOrgPath() async throws {
        StubURLProtocol.stub("orgs/acme/actions/runners", status: 200,
                             body: #"{"total_count":0,"runners":[]}"#)

        let runners = try await makeGitHub().runners(.org("acme"))

        XCTAssertEqual(runners, [])
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://api.github.com/orgs/acme/actions/runners?per_page=100")
    }

    /// One page of the runner list JSON: `count` runners whose ids run from
    /// `start + 1`, all offline and idle so only their count matters here.
    private func githubRunnersJSON(count: Int, start: Int, total: Int) -> String {
        let rows = (1...max(1, count)).prefix(count).map { offset -> String in
            let id = start + offset
            return """
            {"id":\(id),"name":"runner-\(id)","os":"Linux","status":"offline","busy":false,\
            "labels":[{"id":1,"name":"linux","type":"read-only"}]}
            """
        }
        return #"{"total_count":\#(total),"runners":["# + rows.joined(separator: ",") + "]}"
    }

    func testGitHubRunnerFleetReadsEveryPageUpToItsTotal() async throws {
        StubURLProtocol.stub("repos/octo/app/actions/runners", status: 200,
                             body: githubRunnersJSON(count: 100, start: 0, total: 101))
        StubURLProtocol.stub("repos/octo/app/actions/runners", status: 200,
                             body: githubRunnersJSON(count: 1, start: 100, total: 101))

        let runners = try await makeGitHub().runners(githubRepoScope)

        XCTAssertEqual(runners.count, 101, "The fleet does not stop at the first page")
        XCTAssertEqual(runners.first?.runnerID, "1")
        XCTAssertEqual(runners.last?.runnerID, "101")
        XCTAssertEqual(StubURLProtocol.requests.map(\.url), [
            "https://api.github.com/repos/octo/app/actions/runners?per_page=100",
            "https://api.github.com/repos/octo/app/actions/runners?per_page=100&page=2",
        ])
    }

    func testGitHubAdminRefusalNamesAdminAccess() async throws {
        try Fixture.stub("github/error-runner-admin")

        do {
            _ = try await makeGitHub().runners(githubRepoScope)
            XCTFail("expected .unauthorized for a runner list the token can't administer")
        } catch {
            XCTAssertEqual(error as? ForgeError,
                           .unauthorized("You need admin access to see this repository's runners."))
        }
    }

    func testGitHubMineIsNotAListableScope() async {
        do {
            _ = try await makeGitHub().runners(.mine)
            XCTFail("expected .server for GitHub's missing runner scope")
        } catch {
            XCTAssertEqual(error as? ForgeError,
                           .server(status: 0,
                                   message: "GitHub lists runners per repository or organization."))
        }
    }

    func testGitHubSetPausedIsRefused() async {
        do {
            _ = try await makeGitHub().setPaused(true, runner: githubRunner(scope: githubRepoScope))
            XCTFail("expected .server for GitHub's missing pause API")
        } catch {
            XCTAssertEqual(error as? ForgeError,
                           .server(status: 0, message: "GitHub runners can't be paused."))
        }
    }

    func testGitHubRemoveDeletesTheRunner() async throws {
        StubURLProtocol.stub("repos/octo/app/actions/runners/7", status: 204, body: "")

        try await makeGitHub().remove(githubRunner(scope: githubRepoScope))

        XCTAssertEqual(StubURLProtocol.requests.last?.method, "DELETE")
        XCTAssertEqual(StubURLProtocol.requests.last?.url,
                       "https://api.github.com/repos/octo/app/actions/runners/7")
    }
}
