import Foundation
import ForgeKit

extension FixtureForge {
    public func issues(in repo: ForgeRepo, state: ForgeStateFilter, query: String?,
                       cursor: String?) async throws -> ForgePage<ForgeIssue> {
        try await access(.issues, "list issues") { data in
            let items = data.issues.filter {
                $0.issue.repo.id == repo.id && Self.matches(state, isOpen: $0.issue.state == .open)
                    && Self.matches(query, in: $0.issue.title, $0.body)
            }.map(\.issue).sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
            return ForgePage(items: items, next: nil)
        }
    }

    public func issue(in repo: ForgeRepo, number: Int) async throws -> ForgeIssueDetail {
        try await access(.issues, "show an issue") { data in
            try Self.requireValue(data.issues.first { $0.issue.repo.id == repo.id && $0.issue.number == number })
        }
    }

    public func createIssue(in repo: ForgeRepo, title: String, body: String) async throws -> ForgeIssue {
        try await access(.issues, "open an issue") { data in
            let storedRepo = try Self.requireValue(data.repos.first { $0.id == repo.id })
            let issueNumber = data.issues.lazy.filter { $0.issue.repo.id == storedRepo.id }.map(\.issue.number).max() ?? 0
            // GitHub shares its sequence between issues and pull requests.
            let pullNumber = storedRepo.host.kind == .github
                ? data.pullRequests.lazy.filter { $0.pull.repo.id == storedRepo.id }.map(\.pull.number).max() ?? 0
                : 0
            let number = max(issueNumber, pullNumber) + 1
            let issue = ForgeIssue(repo: storedRepo, number: number, title: title, author: data.user.login,
                                   state: .open, labels: [], assignees: [], comments: 0, updatedAt: Date(),
                                   webURL: storedRepo.webURL.appendingPathComponent("issues/\(number)"))
            data.issues.append(.init(issue: issue, body: body, comments: []))
            return issue
        }
    }

    public func comment(on issue: ForgeIssue, body: String) async throws -> ForgeComment {
        try await access(.issues, "comment on an issue") { data in
            let index = try Self.requireValue(data.issues.firstIndex { $0.issue.id == issue.id })
            let detail = data.issues[index]
            let comment = Self.newComment(author: data.user.login, body: body)
            let updated = Self.updatedIssue(detail.issue, state: detail.issue.state, count: detail.issue.comments + 1)
            data.issues[index] = .init(issue: updated, body: detail.body, comments: detail.comments + [comment])
            return comment
        }
    }

    public func setState(of issue: ForgeIssue, to state: ForgeIssueState) async throws -> ForgeIssue {
        try await access(.issues, "change an issue's state") { data in
            let index = try Self.requireValue(data.issues.firstIndex { $0.issue.id == issue.id })
            let detail = data.issues[index]
            let updated = Self.updatedIssue(detail.issue, state: state, count: detail.issue.comments)
            data.issues[index] = .init(issue: updated, body: detail.body, comments: detail.comments)
            return updated
        }
    }

    public func edit(_ issue: ForgeIssue, title: String?, body: String?) async throws -> ForgeIssue {
        try await updateIssue(issue) { current, _ in
            Self.issueDetail(current, title: title, body: body)
        }
    }

    public func setLabels(_ names: [String], on issue: ForgeIssue) async throws -> [ForgeLabel] {
        try await updateIssue(issue) { current, data in
            let available = data.repositoryLabels[issue.repo.id] ?? []
            var seen: Set<String> = []
            let labels = try names.filter { seen.insert($0).inserted }.map { name in
                try Self.requireValue(available.first { $0.name == name })
            }
            return Self.issueDetail(current, labels: labels)
        }.labels
    }

    public func setAssignees(_ logins: [String], on issue: ForgeIssue) async throws -> ForgeIssue {
        try await updateIssue(issue) { current, _ in
            var seen: Set<String> = []
            return Self.issueDetail(current, assignees: logins.filter { seen.insert($0).inserted })
        }
    }

    public func labels(in repo: ForgeRepo) async throws -> [ForgeLabel] {
        try await access(.issueTriage, "list repository labels") { data in
            _ = try Self.requireValue(data.repos.first { $0.id == repo.id })
            return data.repositoryLabels[repo.id] ?? []
        }
    }

    public func react(_ content: ForgeReaction, to issue: ForgeIssue) async throws {
        try await access(.issueTriage, "add an issue reaction") { data in
            _ = try Self.requireValue(data.issues.first { $0.issue.id == issue.id })
            data.reactions[issue.id, default: []].insert(content)
        }
    }

    public func unreact(_ content: ForgeReaction, from issue: ForgeIssue) async throws {
        try await access(.issueTriage, "remove an issue reaction") { data in
            _ = try Self.requireValue(data.issues.first { $0.issue.id == issue.id })
            data.reactions[issue.id]?.remove(content)
        }
    }

    private func updateIssue(_ issue: ForgeIssue,
                             transform: (ForgeIssueDetail, Data) throws -> ForgeIssueDetail) async throws -> ForgeIssue {
        try await access(.issueTriage, "edit an issue") { data in
            let index = try Self.requireValue(data.issues.firstIndex { $0.issue.id == issue.id })
            let result = try transform(data.issues[index], data)
            data.issues[index] = result
            return result.issue
        }
    }

    private static func issueDetail(_ current: ForgeIssueDetail, title: String? = nil, body: String? = nil,
                                    labels: [ForgeLabel]? = nil, assignees: [String]? = nil) -> ForgeIssueDetail {
        let old = current.issue
        let issue = ForgeIssue(repo: old.repo, number: old.number, title: title ?? old.title, author: old.author,
                               state: old.state, labels: labels ?? old.labels, assignees: assignees ?? old.assignees,
                               comments: old.comments, updatedAt: Date(), webURL: old.webURL)
        return .init(issue: issue, body: body ?? current.body, comments: current.comments)
    }

    private static func updatedIssue(_ issue: ForgeIssue, state: ForgeIssueState, count: Int) -> ForgeIssue {
        .init(repo: issue.repo, number: issue.number, title: issue.title, author: issue.author, state: state,
              labels: issue.labels, assignees: issue.assignees, comments: count,
              updatedAt: Date(), webURL: issue.webURL)
    }
}
