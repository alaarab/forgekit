#!/usr/bin/env node
import assert from "node:assert/strict";
import { readdir, readFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const defaultFixtures = fileURLToPath(new URL("../Fixtures/gitboy/", import.meta.url));
async function json(path) {
  const raw = await readFile(path, "utf8");
  try {
    return JSON.parse(raw);
  } catch {
    throw new Error("file is not valid JSON");
  }
}
const type = (value) => value === null ? "null" : Array.isArray(value) ? "array" : typeof value;

function select(body, path) {
  const tokens = path.match(/\.[A-Za-z_][A-Za-z_0-9]*|\[\*\]/g) ?? [];
  if (path !== "$" + tokens.join("")) throw new Error(`invalid JSON path ${path}`);
  let nodes = [{ value: body, path: "$" }];
  for (const token of tokens) {
    nodes = nodes.flatMap((node) => {
      if (node.problem) return [node];
      const { value, path } = node;
      if (token === "[*]") {
        if (!Array.isArray(value)) return [{ path, problem: "expected an array" }];
        if (!value.length) return [{ path, problem: "empty array, no row to verify" }];
        return value.map((value, index) => ({ value, path: `${path}[${index}]` }));
      }
      const key = token.slice(1);
      if (type(value) !== "object" || !Object.hasOwn(value, key)) {
        return [{ path: path + token, problem: "missing" }];
      }
      return [{ value: value[key], path: path + token }];
    });
  }
  return nodes;
}

function check(fixture, answer) {
  const problems = [];
  if (answer.status !== fixture.response.status) {
    problems.push(`HTTP ${answer.status}, expected ${fixture.response.status}`);
  }
  for (const path of fixture.required) {
    const examples = select(fixture.response.body, path);
    const invalid = examples.find((node) => node.problem);
    if (invalid) throw new Error(`fixture ${path}: ${invalid.path}: ${invalid.problem}`);
    const types = new Set(examples.map(({ value }) => type(value)));
    if (fixture.nullable?.includes(path)) types.add("null");
    for (const node of select(answer.body, path)) {
      const at = node.path === path ? path : `${path} (${node.path})`;
      if (node.problem) problems.push(`${at}: ${node.problem}`);
      else if (!types.has(type(node.value))) {
        problems.push(`${at}: expected ${[...types].join(" or ")}, got ${type(node.value)}`);
      } else if (fixture.match?.includes(path) && !examples.some(({ value }) => value === node.value)) {
        problems.push(`${at}: expected ${examples.map(({ value }) => JSON.stringify(value)).join(" or ")}`);
      }
    }
  }
  return problems;
}

function options(args) {
  const result = {};
  const flags = new Set(["--base-url", "--token", "--fixtures", "--offline"]);
  while (args.length) {
    const flag = args.shift();
    if (flag === "--self-test" && !result[flag]) {
      result[flag] = true;
    } else if (flags.has(flag) && !result[flag] && args[0] && !args[0].startsWith("--")) {
      result[flag] = args.shift();
    } else {
      throw new Error("invalid arguments");
    }
  }
  if (["--base-url", "--offline", "--self-test"].filter((flag) => result[flag]).length !== 1) {
    throw new Error("choose one of --base-url, --offline or --self-test");
  }
  return result;
}

async function liveAnswer(base, token, request) {
  const { method, path, body } = request;
  const url = new URL(path, base);
  if (!path.startsWith("/") || url.origin !== base.origin) {
    throw new Error("request path must stay on the supplied origin");
  }
  const headers = { Accept: "application/json" };
  if (token) headers.Authorization = `Bearer ${token}`;
  if (body !== undefined) headers["Content-Type"] = "application/json";
  const response = await fetch(url, {
    method, headers, body: body === undefined ? undefined : JSON.stringify(body),
    redirect: "error", signal: AbortSignal.timeout(15_000),
  });
  const raw = await response.text();
  try {
    return { status: response.status, body: raw ? JSON.parse(raw) : null };
  } catch {
    throw new Error(`HTTP ${response.status}: response is not JSON`);
  }
}

function negativeControls() {
  const fixture = {
    response: { status: 200, body: [{ agent_harnesses: ["codex"] }] },
    required: ["$[*].agent_harnesses"],
  };
  const compare = (body) => check(fixture, { status: 200, body }).join("\n");
  assert.match(compare([{ renamed: ["codex"] }]), /\$\[0\]\.agent_harnesses.*missing/);
  assert.match(compare([{ agent_harnesses: ["codex"] }, { agent_harnesses: "codex" }]),
    /\$\[1\]\.agent_harnesses.*expected array, got string/);
  assert.match(compare([]), /empty array/);
  const error = { response: { status: 409, body: { error: "Pull request is closed" } },
    required: ["$.error"], match: ["$.error"] };
  assert.match(check(error, { status: 409, body: { error: "Closed pull request" } })[0],
    /Pull request is closed/);
}

async function main() {
  const args = options(process.argv.slice(2));
  const selfTest = args["--self-test"];
  const directory = args["--fixtures"] ?? defaultFixtures;
  const offline = args["--offline"];
  const base = args["--base-url"] && new URL(args["--base-url"]);
  if (base && (!["http:", "https:"].includes(base.protocol) || base.username || base.password)) {
    throw new Error("base URL must be HTTP(S) without credentials");
  }
  const token = args["--token"] ?? process.env.GITBOY_CONTRACT_TOKEN;
  if (selfTest) negativeControls();
  if (selfTest && directory === defaultFixtures) {
    const changelog = await readFile(new URL("../CHANGELOG.md", import.meta.url), "utf8");
    const upgrades = changelog.split(/^### Upgrading.*$/m).slice(1).map((part) => part.split(/^##/m)[0]);
    assert.ok(upgrades.some((notes) => notes.includes("ForgeRunnerScope.global") && /exhaustive/i.test(notes)),
      "The runner scope addition needs an upgrade note for exhaustive switches");
  }
  const names = (await readdir(directory)).filter((name) => name.endsWith(".json")).sort();
  let checked = 0;
  let failures = 0;
  for (const name of names) {
    try {
      const fixture = await json(join(directory, name));
      const { request } = fixture;
      if (base && (fixture.live === false || (request.method !== "GET" && fixture.live !== true))) continue;
      checked++;
      const answer = selfTest ? fixture.response : offline ? await json(join(offline, name))
        : await liveAnswer(base, token, request);
      const problems = check(fixture, answer);
      if (selfTest && fixture.legacy) {
        const legacy = fixture.legacy;
        assert.equal(legacy.status, answer.status);
        assert.ok(!Object.hasOwn(legacy.body, "code"), "legacy response must omit code");
        const oldShape = { ...fixture, required: fixture.required.filter((path) => path !== "$.code") };
        assert.deepEqual(check(oldShape, legacy), [], "legacy response lost a required field");
      }
      if (selfTest && answer.status >= 400 && answer.body?.code !== undefined) {
        const changed = structuredClone(answer);
        if (request.path === "/api/v1/auth/device/token" && "error_description" in answer.body) {
          assert.equal(answer.body.error, answer.body.code, "OAuth error must repeat the polling code");
          const mismatch = structuredClone(answer);
          mismatch.body.error = answer.body.code === "access_denied" ? "authorization_pending" : "access_denied";
          assert.ok(check(fixture, mismatch).some((problem) => problem.startsWith("$.error: expected ")),
            "the contract must reject a mismatched OAuth error");
          changed.body.error_description = "Different description";
        } else {
          changed.body.error = "Different wording";
        }
        assert.deepEqual(check(fixture, changed), [], "coded responses must allow different wording");
        changed.body.code = "unexpected_code";
        assert.ok(check(fixture, changed).some((problem) => problem.startsWith("$.code: expected ")),
          "the contract must match the recorded code");
        delete changed.body.code;
        assert.ok(check(fixture, changed).includes("$.code: missing"), "the contract must require code");
      }
      if (selfTest && request.path === "/api/v1/user/runners" && fixture.response.status === 200) {
        const renamed = structuredClone(answer);
        const row = renamed.body[0];
        row.agent_engines = row.agent_harnesses;
        delete row.agent_harnesses;
        assert.ok(check(fixture, renamed).some((problem) =>
          problem.startsWith("$[*].agent_harnesses ") && problem.endsWith(": missing")),
        "the recorded runner contract must reject a renamed agent_harnesses field");
      }
      for (const problem of problems) console.error(`${name} ${request.method} ${request.path}: ${problem}`);
      failures += problems.length;
    } catch (error) {
      console.error(`${name}: ${error.message}`);
      failures++;
    }
  }
  if (!checked) throw new Error("no fixtures checked");
  console.log(`Checked ${checked} fixtures (${failures} contract failures).`);
  if (failures) process.exitCode = 1;
}

try {
  await main();
} catch (error) {
  console.error(error.message);
  console.error("Usage: node scripts/check-contract.mjs [--fixtures DIR] (--base-url URL [--token TOKEN] | --offline DIR | --self-test)");
  process.exitCode = 1;
}
