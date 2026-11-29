import ForgeKit
import ForgeKitTesting
import XCTest

final class FixtureForgeTests: XCTestCase {
    private let hosts: [ForgeHost] = [.github, FixtureForge.sampleHost]

    func testMergeChecksHeadAndUpdatesListAndDetail() async throws {
        for host in hosts {
            let forge: any Forge = FixtureForge(host: host)
            let repo = try await repository(on: forge)
            let open = try await forge.pullRequests(in: repo, state: .open, cursor: nil)
            let pull = try XCTUnwrap(open.items.first { !$0.isDraft && $0.headBranch == "fix/marker-contrast" })
            let detail = try await forge.pullRequest(in: repo, number: pull.number)

            do {
                _ = try await forge.merge(pull, method: .squash, expectedHeadSHA: "stale-head")
                XCTFail("Expected the stale merge to throw")
            } catch let error as ForgeError {
                guard case .conflict = error else {
                    XCTFail("Expected a conflict, got \(error)")
                    continue
                }
            }

            let outcome = try await forge.merge(pull, method: .squash, expectedHeadSHA: detail.headSHA)
            guard case .merged = outcome else {
                XCTFail("Expected a merge, got \(outcome)")
                continue
            }
            let merged = try await forge.pullRequest(in: repo, number: pull.number)
            let closed = try await forge.pullRequests(in: repo, state: .closed, cursor: nil)
            XCTAssertEqual(merged.pull.state, .merged)
            XCTAssertTrue(closed.items.contains(merged.pull))
        }
    }

    func testCreatedIssueAppearsInFilteredPage() async throws {
        for host in hosts {
            let forge: any Forge = FixtureForge(host: host)
            let repo = try await repository(on: forge)
            let issue = try await forge.createIssue(in: repo, title: "Restore the map",
                                                    body: "Remember the last viewport.")
            let page = try await forge.issues(in: repo, state: .open, query: "VIEWPORT", cursor: nil)
            XCTAssertEqual(page.items, [issue])
            XCTAssertNil(page.next)
        }
    }

    func testInjectedFailureIsConsumedOnce() async throws {
        let forge = FixtureForge()
        forge.failNext = .notSignedIn

        do {
            _ = try await forge.currentUser()
            XCTFail("Expected the injected failure")
        } catch let error as ForgeError {
            XCTAssertEqual(error, .notSignedIn)
        }

        _ = try await forge.currentUser()
    }

    func testLiveLogReplaysStoredTextAndFinishes() async throws {
        let forge: any Forge = FixtureForge()
        let repo = try await repository(on: forge)
        let runs = try await forge.runs(in: repo, branch: nil, cursor: nil)
        let run = try XCTUnwrap(runs.items.first { $0.status.isTerminal })
        let detail = try await forge.run(in: repo, id: run.runID)
        let job = try XCTUnwrap(detail.jobs.first)
        let log = try await forge.log(of: job)
        XCTAssertFalse(log.isEmpty)

        var events: [ForgeLogEvent] = []
        for try await event in forge.liveLog(of: job) {
            events.append(event)
        }
        XCTAssertEqual(events.popLast(), .finished(job.status))
        XCTAssertGreaterThan(events.count, 1)
        let text = events.compactMap { event -> String? in
            if case .text(let chunk) = event { return chunk }
            return nil
        }
        XCTAssertEqual(text.count, events.count)
        XCTAssertEqual(text.joined(), log)
    }

    func testIssueEditsAreVisibleToProtocolConsumers() async throws {
        let forge: any Forge = FixtureForge()
        let repo = try await repository(on: forge)
        let issue = try await forge.issue(in: repo, number: 12).issue

        let edited = try await forge.edit(issue, title: "Restore upload progress", body: "New details")
        _ = try await forge.setLabels([], on: edited)
        _ = try await forge.setAssignees(["casey"], on: edited)
        let detail = try await forge.issue(in: repo, number: issue.number)

        XCTAssertEqual(detail.issue.title, "Restore upload progress")
        XCTAssertEqual(detail.body, "New details")
        XCTAssertEqual(detail.issue.labels, [])
        XCTAssertEqual(detail.issue.assignees, ["casey"])
    }

    func testWatchReportsRunMutationsAndFinishesOnCancel() async throws {
        let forge: any Forge = FixtureForge()
        let repo = try await repository(on: forge)
        let page = try await forge.runs(in: repo, branch: nil, cursor: nil)
        let run = try XCTUnwrap(page.items.first { $0.status == .running })
        var updates = forge.watch(run).makeAsyncIterator()

        let initial = try await updates.next()
        XCTAssertEqual(initial?.run.status, .running)
        try await forge.perform(.cancel, on: run)
        let canceled = try await updates.next()
        XCTAssertEqual(canceled?.run.status, .canceled)
        let end = try await updates.next()
        XCTAssertNil(end)
    }

    private func repository(on forge: any Forge) async throws -> ForgeRepo {
        let page = try await forge.repos(cursor: nil, query: "trail-notes")
        let repo = try XCTUnwrap(page.items.first)
        XCTAssertEqual(repo.host, forge.host)
        return repo
    }
}
