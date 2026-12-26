# Contract fixtures

Each JSON file under `gitboy/` or `github/` describes one response to a client
request. The examples use synthetic data and credentials.

- `request` contains the HTTP `method` and an origin-relative `path`, including
  the query string when it selects a particular response shape. It can contain
  a JSON `body` for an opted-in live request.
- `response` contains the recorded HTTP `status` and JSON `body`. An optional
  `legacy` records the same request on a server without error codes. The
  client tests replay both answers against the same expected model.
- `expected` contains the model fields the client must produce. Swift and Kotlin
  compare the listed object fields and require arrays to match in length and
  order. Dates in model fields use ISO 8601.
- `required` lists response JSON paths. Use `$` for the root, `.key` for a member,
  and `[*]` to check every array element. The checker requires the recorded JSON
  types. It reports an empty wildcard array because there is no example to
  validate. Require the array itself when zero elements is meaningful, as for
  `$[*].agent_harnesses`.
- `nullable` optionally allows JSON null at selected required paths.
  `match` optionally requires the recorded literal value at selected required
  paths. For coded gitboy errors, match `$.code` and check the types of the
  display fields. Device polling refusals also match `$.error`, which repeats
  the OAuth code. Only `$.error_description` is display text in those bodies.
  The self-test rejects changed codes and accepts changed wording.
- `live` defaults to true for GET and false for other methods. Set it to true
  for a safe non-GET probe, or false for cases that need a separately seeded
  state or credential. Offline mode checks every fixture in the selected set.

Run the gitboy checks with Node 20 or newer:

```sh
node scripts/check-contract.mjs --self-test
node scripts/check-contract.mjs --base-url http://localhost:3000
node scripts/check-contract.mjs --offline path/to/answers
```

Set `GITBOY_CONTRACT_TOKEN` in the live job environment. The script also accepts
`--token`. Use `--fixtures DIR` to select a set other than `Fixtures/gitboy`.
For offline checks, save each answer as `{"status": 200, "body": ...}` in a file
with the same basename as its fixture. Capture refusal cases with the scopes
and state indicated by the fixture and redact credential values.

For live checks, seed an isolated instance with `octo/app`, pull request 7 with a review and at least one comment,
issue 12 with comments and an agent session, pipeline 7 with jobs,
and a dispatchable workflow. Add enough rows for each paginated list to
return a cursor so CI exercises its string type. Use an `octo` personal token with `read:user`,
`read:repo`, and `read:issue` and repository admin access for the repository
runner endpoint. Seed the personal, repository, and `acme` organization
runner lists and give the token's owner access to the organization fleet.
Supply nonempty lists and populated nested session fields where the required
paths traverse them. The read probes compare types, so seed data can have
different IDs and names from the recorded values.

The combined fleet needs at least one visible runner. Runner rows include
`can_start_session`, and combined rows add `scope_name`. The review list
currently returns an array even when asked for pages. Client tests also
exercise cursor pages. Legacy responses, the rerun support check and the
rerun action run offline only.

When changing a contract, update its recording and expected fields together.
Add a decoder entry to `ForgeContractTests.swift` for each new fixture and use
the fixture in existing request tests when they exercise the same response.
