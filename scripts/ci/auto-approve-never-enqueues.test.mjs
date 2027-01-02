#!/usr/bin/env node
// Behavioral test for auto-approve.yml's "approve, then verify the PR is armed"
// tail (GOL-3164).
//
// What it protects:
//   An enqueue performed by the Actions default `GITHUB_TOKEN` builds a merge
//   group that no `merge_group` workflow reacts to: zero runs, a ~30-minute
//   stall for every entry behind it, then a silent ejection (GOL-2524). The
//   workflow used to make exactly that enqueue (`gh pr merge --auto --squash`
//   plus the GOL-938 direct-merge fallback) whenever the owning agent had not
//   armed auto-merge first.
//
//   The invariants, since GOL-3164:
//     1. The workflow NEVER calls `gh pr merge`, in any outcome, and holds no
//        `contents: write` permission to do it with.
//     2. An approved agent PR that is armed (or already queued) by a
//        non-default-token identity is a green run.
//     3. An approved agent PR that nobody armed, or that the default token
//        armed/enqueued, is a RED run that names the owner action in an
//        `::error::` line and in one PR comment. Unreadable state is red too:
//        a green run on a PR nobody will merge is the failure this replaces.
//
//   The step's shell body is read out of the real workflow (no copy of it lives
//   here) and executed under bash with a fake `gh` on PATH that answers the
//   calls the step makes and records every invocation. `sleep` is faked so the
//   step's poll loops do not wait.
//
// node builtins only — run by the `CI scripts` job (scripts/ci/*.test.mjs).

import { readFileSync, writeFileSync, mkdtempSync, mkdirSync, chmodSync, rmSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { join, dirname } from "node:path";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";

const repoRoot = join(dirname(fileURLToPath(import.meta.url)), "..", "..");
const workflow = readFileSync(join(repoRoot, ".github", "workflows", "auto-approve.yml"), "utf8");

const PR = "4242";
const REPO = "Goldberry-Playground/odoocker-goldberrygrove";
const HEAD = "f877825f1ee4ba2a9e2c1df0f94de8db1b0b7a21";
const APP = "agenticos-developer";

let failures = 0;
function check(name, fn) {
  try {
    fn();
    console.log(`  ok   ${name}`);
  } catch (err) {
    failures++;
    console.log(`  FAIL ${name}\n       ${err && err.message}`);
  }
}
function assert(cond, msg) {
  if (!cond) throw new Error(msg);
}

// The step whose name starts with "Approve" and carries a `run: |` block; the
// block's lines are indented 10 spaces and it ends at the first non-blank line
// indented less than that.
function extractApproveStep(yml) {
  const lines = yml.split("\n");
  const nameAt = lines.findIndex((l) => /^ {6}- name: Approve/.test(l));
  if (nameAt === -1) return null;
  const runAt = lines.findIndex((l, i) => i > nameAt && /^ {8}run: \|/.test(l));
  if (runAt === -1) return null;
  const body = [];
  for (let i = runAt + 1; i < lines.length; i++) {
    const l = lines[i];
    if (l.trim() === "") {
      body.push("");
      continue;
    }
    if (!l.startsWith("          ")) break;
    body.push(l.slice(10));
  }
  return { name: lines[nameAt].trim(), script: body.join("\n") };
}

const step = extractApproveStep(workflow);
if (!step) {
  console.log(
    "FAIL could not find the `- name: Approve...` step with a `run: |` block in " +
      ".github/workflows/auto-approve.yml.\n" +
      "     If the step was renamed or reshaped, update this extractor — do not delete the test.",
  );
  process.exit(1);
}

// `gh` logs every argv line to $FAKE_GH_LOG and answers reads through the real
// `jq`, so the step's own jq programs run unchanged. The GraphQL answer (the
// PR's state / auto-merge request / queue entry) comes from $FAKE_PR_JSON;
// FAKE_GRAPHQL_FAIL=1 makes that call fail instead.
const FAKE_GH = `#!/usr/bin/env bash
set -u
printf '%s\\n' "$*" >> "$FAKE_GH_LOG"
args=("$@")
n=\${#args[@]}
jqprog=""
for ((i=0;i<n;i++)); do
  case "\${args[i]}" in
    -q|--jq) jqprog="\${args[i+1]:-}" ;;
  esac
done
emit() {
  if [ -n "$jqprog" ]; then printf '%s' "$1" | jq -r "$jqprog"; else printf '%s\\n' "$1"; fi
}
case "\${1:-} \${2:-}" in
  "pr view")
    emit "$(jq -n --arg a "$FAKE_AUTHOR" --arg h "$FAKE_HEAD" \\
      '{author:{login:$a},files:[{path:"scripts/ops/example.sh"}],headRefOid:$h,baseRefName:"main",state:"OPEN"}')" ;;
  "pr comment")
    for ((i=0;i<n;i++)); do
      [ "\${args[i]}" = "--body" ] && printf '%s\\n' "\${args[i+1]:-}" >> "$FAKE_GH_COMMENTS"
    done ;;
  "api graphql")
    [ "\${FAKE_GRAPHQL_FAIL:-0}" = "1" ] && exit 1
    emit "{\\"data\\":{\\"repository\\":{\\"pullRequest\\":$FAKE_PR_JSON}}}" ;;
  "api "*)
    case "\${2:-}" in
      *check-runs*) emit '{"check_runs":[{"name":"agent-review/ada","status":"completed","conclusion":"success"}]}' ;;
      *reviews*)    emit '[]' ;;
      *issues/*/comments*) emit "\${FAKE_EXISTING_COMMENTS:-[]}" ;;
      *) emit '{}' ;;
    esac ;;
esac
exit 0
`;

function runStep({ pr, author = `app/${APP}`, graphqlFail = false, existingComments = "[]" }) {
  const dir = mkdtempSync(join(tmpdir(), "auto-approve-armed-"));
  const bin = join(dir, "bin");
  mkdirSync(bin);
  writeFileSync(join(bin, "gh"), FAKE_GH);
  writeFileSync(join(bin, "sleep"), "#!/usr/bin/env bash\nexit 0\n");
  chmodSync(join(bin, "gh"), 0o755);
  chmodSync(join(bin, "sleep"), 0o755);
  const script = join(dir, "step.sh");
  writeFileSync(script, step.script);
  const log = join(dir, "gh.log");
  const comments = join(dir, "comments.log");
  writeFileSync(log, "");
  writeFileSync(comments, "");
  const res = spawnSync("bash", [script], {
    cwd: repoRoot,
    encoding: "utf8",
    env: {
      ...process.env,
      PATH: `${bin}:${process.env.PATH}`,
      GH_TOKEN: "fake-github-token",
      REPO,
      DEFAULT_BRANCH: "main",
      PR,
      FAKE_GH_LOG: log,
      FAKE_GH_COMMENTS: comments,
      FAKE_AUTHOR: author,
      FAKE_HEAD: HEAD,
      FAKE_PR_JSON: JSON.stringify(pr),
      FAKE_GRAPHQL_FAIL: graphqlFail ? "1" : "0",
      FAKE_EXISTING_COMMENTS: existingComments,
    },
  });
  const calls = readFileSync(log, "utf8").split("\n").filter(Boolean);
  const comment = readFileSync(comments, "utf8");
  rmSync(dir, { recursive: true, force: true });
  return { status: res.status, stdout: res.stdout || "", stderr: res.stderr || "", calls, comment };
}

const approvals = (r) => r.calls.filter((c) => c.startsWith("pr review ") && c.includes("--approve"));
const merges = (r) => r.calls.filter((c) => c.startsWith("pr merge "));
const commentCalls = (r) => r.calls.filter((c) => c.startsWith("pr comment "));
const errors = (r) => r.stdout.split("\n").filter((l) => l.startsWith("::error"));
const dump = (r) => `exit ${r.status}\n${r.stdout}\n${r.stderr}`;

const open = (extra) => ({ state: "OPEN", autoMergeRequest: null, mergeQueueEntry: null, ...extra });
const armedBy = (login) => open({ autoMergeRequest: { enabledBy: { login } } });
const queuedBy = (login) => open({ mergeQueueEntry: { enqueuer: { login } } });

console.log(`auto-approve never enqueues (GOL-3164) — step "${step.name}"`);

// ── Static: the capability is gone, not just unused ─────────────────────────
check("the workflow holds no `contents: write` (it cannot enqueue even by accident)", () => {
  assert(/^permissions:\n {2}contents: read\n {2}pull-requests: write\n/m.test(workflow),
    "top-level permissions are not exactly contents: read + pull-requests: write");
  assert(!/contents:\s*write/.test(workflow.replace(/^\s*#.*$/gm, "")), "a `contents: write` grant is back");
});

check("the step body never calls `gh pr merge` or an enqueue/auto-merge mutation", () => {
  const code = step.script.split("\n").filter((l) => !/^\s*#/.test(l)).join("\n");
  // The owner's command is quoted in messages as text; what must not exist is an
  // invocation: `gh pr merge` at the start of a command or after `$(` / `;` / `&&` / `||` / `if`.
  assert(!/(^|[;&|(]|\bif|\bthen|\belse)\s*(GH_TOKEN=\S+\s+)?gh pr merge\b/m.test(code), "the step invokes `gh pr merge`");
  assert(!/enqueuePullRequest|enablePullRequestAutoMerge/.test(code), "the step runs an enqueue / auto-merge mutation");
});

check("no App-token mint step and no MERGE_QUEUE_APP_* reference outside comments (GOL-3337 ruling)", () => {
  const code = workflow.replace(/^\s*#.*$/gm, "");
  assert(!/create-github-app-token|MERGE_QUEUE_APP_|ENQUEUE_TOKEN/.test(code), "an App-token path is back in the workflow");
});

// ── Green outcomes ──────────────────────────────────────────────────────────
for (const [name, pr] of [
  ["armed by the agent App", armedBy(APP)],
  ["already in the merge queue, enqueued by the agent App", queuedBy(APP)],
  ["armed by a human maintainer on the agent's behalf", armedBy("EngineeringMoonBear")],
  ["already merged", { state: "MERGED", autoMergeRequest: null, mergeQueueEntry: null }],
  ["closed without merging", { state: "CLOSED", autoMergeRequest: null, mergeQueueEntry: null }],
]) {
  const r = runStep({ pr });
  check(`${name}: approved, green, no merge call, no comment`, () => {
    assert(r.status === 0, dump(r));
    assert(approvals(r).length === 1, `approve calls: ${JSON.stringify(approvals(r))}`);
    assert(merges(r).length === 0, `merge calls: ${JSON.stringify(merges(r))}`);
    assert(commentCalls(r).length === 0, `unexpected PR comment: ${r.comment}`);
    assert(errors(r).length === 0, `unexpected ::error: ${errors(r).join("\n")}`);
  });
}

// ── Red outcomes ────────────────────────────────────────────────────────────
const unarmed = runStep({ pr: open() });
check("unarmed: the approval still lands (review gate cleared, as before)", () => {
  assert(approvals(unarmed).length === 1, `approve calls: ${JSON.stringify(approvals(unarmed))}`);
});
check("unarmed: the run FAILS and never calls `gh pr merge` (the whole fix)", () => {
  assert(unarmed.status === 1, dump(unarmed));
  assert(merges(unarmed).length === 0, `merge calls: ${JSON.stringify(merges(unarmed))}`);
});
check("unarmed: the ::error:: names the PR, the App identity and the owner's arm command", () => {
  const e = errors(unarmed).join("\n");
  assert(e.includes(`PR #${PR}`) && e.includes("not armed"), `error does not say what happened: ${e}`);
  assert(e.includes(`gh pr merge ${PR} --repo ${REPO} --squash --auto`), `error does not give the arm command: ${e}`);
  assert(/never GITHUB_TOKEN/.test(e), `error does not say which identity must not arm: ${e}`);
});
check("unarmed: exactly one PR comment, carrying the dedupe marker and the arm command", () => {
  assert(commentCalls(unarmed).length === 1, `comment calls: ${JSON.stringify(commentCalls(unarmed))}`);
  assert(unarmed.comment.includes("auto-approve:unarmed (GOL-3164)"), `no marker in comment: ${unarmed.comment}`);
  assert(unarmed.comment.includes(`gh pr merge ${PR}`), `no arm command in comment: ${unarmed.comment}`);
});
check("unarmed: re-read before failing (3 reads), so a just-consumed auto-merge request is not a false red", () => {
  const reads = unarmed.calls.filter((c) => c.startsWith("api graphql")).length;
  assert(reads === 3, `expected 3 GraphQL reads, got ${reads}`);
});
check("unarmed, comment already on the PR: still red, but no second comment", () => {
  const r = runStep({ pr: open(), existingComments: '[{"body":"<!-- auto-approve:unarmed (GOL-3164) -->\\nold"}]' });
  assert(r.status === 1, dump(r));
  assert(commentCalls(r).length === 0, `duplicate comment posted: ${r.comment}`);
});

for (const login of ["github-actions", "github-actions[bot]"]) {
  const armed = runStep({ pr: armedBy(login) });
  check(`armed by ${login}: red, tells the owner to disable and re-arm as the App`, () => {
    assert(armed.status === 1, dump(armed));
    assert(merges(armed).length === 0, `merge calls: ${JSON.stringify(merges(armed))}`);
    const e = errors(armed).join("\n");
    assert(e.includes("--disable-auto") && e.includes("GITHUB_TOKEN"), `error lacks the re-arm instruction: ${e}`);
    assert(commentCalls(armed).length === 1, "no PR comment");
  });
  const queued = runStep({ pr: queuedBy(login) });
  check(`enqueued by ${login}: red, points at the dequeue/re-enqueue rescue`, () => {
    assert(queued.status === 1, dump(queued));
    const e = errors(queued).join("\n");
    assert(e.includes("Rescue procedure") && e.includes("RUNBOOK-merge-queue-enqueue-identity.md"), `error lacks the rescue pointer: ${e}`);
  });
}

check("arming state unreadable: red (never a green run on a PR nobody will merge), no merge call", () => {
  const r = runStep({ pr: open(), graphqlFail: true });
  assert(r.status === 1, dump(r));
  assert(approvals(r).length === 1, "approval should still have landed");
  assert(merges(r).length === 0, `merge calls: ${JSON.stringify(merges(r))}`);
  assert(errors(r).some((l) => l.includes("could not be read")), `no unreadable-state error: ${errors(r).join("\n")}`);
});

// ── Untouched paths ─────────────────────────────────────────────────────────
check("maintainer PR: approve only, exits before the armed check (the human merges)", () => {
  const r = runStep({ pr: open(), author: "EngineeringMoonBear" });
  assert(r.status === 0, dump(r));
  assert(approvals(r).length === 1, `approve calls: ${JSON.stringify(approvals(r))}`);
  assert(!r.calls.some((c) => c.startsWith("api graphql")), "a maintainer PR reached the armed check");
  assert(commentCalls(r).length === 0, "a maintainer PR got the 'not armed' comment");
});

check("external author: skipped entirely (no approval, no armed check)", () => {
  const r = runStep({ pr: open(), author: "someone-else" });
  assert(r.status === 0, dump(r));
  assert(approvals(r).length === 0, "an external PR was approved");
  assert(!r.calls.some((c) => c.startsWith("api graphql")), "an external PR reached the armed check");
});

if (failures > 0) {
  console.log(`\n${failures} check(s) failed`);
  process.exit(1);
}
console.log("\nall checks passed");
