# Merge-queue enqueue identity — operations runbook (GOL-2524)

## Symptom

A pull request is **approved, mergeable, and every required check is green** —
and it does not merge. It enters the merge queue, sits at `AWAITING_CHECKS`, and
roughly thirty minutes later is silently ejected, still open, with no red check,
no comment, and no notification. Nothing in the PR's own checks looks wrong,
because nothing about the PR *is* wrong.

The tell is the merge group, not the PR: the merge-group commit has **zero
workflow runs**.

```bash
REPO=Goldberry-Playground/odoocker-goldberrygrove
# Who enqueued, and what is the merge-group commit?
gh api graphql -f query='{repository(owner:"Goldberry-Playground",name:"odoocker-goldberrygrove"){
  mergeQueue(branch:"main"){entries(first:10){nodes{
    position state enqueuedAt enqueuer{login} headCommit{oid} pullRequest{number}}}}}}'
# Zero here on an AWAITING_CHECKS entry older than ~2 min == dead group.
gh api "repos/$REPO/actions/runs?head_sha=<GROUP_COMMIT_OID>" -q '.total_count'
```

## Cause

GitHub never creates workflow runs for events triggered by the automatic
`GITHUB_TOKEN`. This is the documented anti-recursion rule — the same rule that
wedged the daily rate-check PR in GOL-2114 (see
`grove-odoo-modules` `scripts/rate_check/RUNBOOK.md`), applied to a different event class.

With a merge queue on `main`, `gh pr merge --squash [--auto]` against an
already-green PR does not merge it — it **enqueues** it. When `auto-approve.yml`
made that call with `GITHUB_TOKEN`, the resulting `merge_group` event was
suppressed: no workflow ran on the `gh-readonly-queue/...` commit, so no required
check ever reported, so the entry waited out GitHub's ~30-minute
`checkResponseTimeout` and was ejected.

Both enqueue paths in this repo were affected, and the GOL-938 fallback
(`gh pr merge --squash` after `--auto` is rejected with "clean status") is the
worse of the two: it only runs *because* the PR is already mergeable, which is
precisely the state that produces an immediate enqueue.

The failure is worst exactly where it should be best. A PR only reaches the
enqueue because the full-CI gate in `auto-approve.yml` already passed, so **the
healthier the PR, the more likely it silently fails to merge**. And because the
enqueue is also the *last* step, nothing downstream ever notices.

**Evidence — every merge-queue entry across all three repos on 2026-09-23. Same
commits, same required checks; the only variable was the enqueuing identity
(`AddedToMergeQueueEvent.enqueuer` on each PR's timeline):**

| repo / PR | enqueued by | result |
| --- | --- | --- |
| grove-sites #821 | `github-actions[bot]` 22:01:17Z | 0 runs, stuck **30 min**, dequeued by hand |
| grove-sites #821 | `agenticos-developer[bot]` 22:31:27Z | merge_group runs 10 s later → **merged 22:34:36Z** |
| odoocker #729 | `github-actions[bot]` 22:05:24Z | 0 runs in ~5.7 min, dequeued by hand |
| odoocker #729 | `agenticos-developer[bot]` 22:11:21Z | **merged 22:11:58Z — 37 s** |
| grove-odoo-modules #275 | `github-actions[bot]` 21:49:50Z, retried 21:57:25Z | 0 runs both times, ~17 min lost |
| grove-odoo-modules #275 | `agenticos-developer[bot]` 22:07:20Z | **merged 22:12:41Z** |
| grove-odoo-modules #277 | `github-actions[bot]` 22:13:30Z | 0 runs in ~3.8 min, dequeued by hand |
| grove-odoo-modules #277 | `agenticos-developer[bot]` 22:17:19Z | **merged 22:22:33Z** |

Four entries enqueued by `github-actions[bot]`: zero merge-group workflow runs,
zero merges. Four re-enqueued by the App: all four merged, the fastest in 37
seconds. Nothing else changed between the pairs.

(This also corrects an earlier note on #275 that "dequeue + requeue does not
fix it" — the timeline shows that retry was made by `github-actions[bot]` too,
so it was the same token, not a failed refutation.)

## Fix

**`auto-approve.yml` never enqueues (GOL-3164, board ruling 2026-12-25).** It
approves as `github-actions[bot]` exactly as before (that identity is distinct
from the PR author, which is what satisfies the review requirement) and then
only *verifies* that the PR is armed. It holds `contents: read`, so it could
not hand a PR to the merge queue even by accident. The enqueue comes from
whoever armed auto-merge, which is the owning agent's broker-minted App token
(next section).

After approving an agent PR on the default branch, the run reads who armed or
enqueued it:

| state | run | what it means |
| --- | --- | --- |
| auto-merge armed, or already queued, by anyone but `github-actions` | green | GitHub enqueues under the arming identity; the merge group gets its runs |
| already merged / closed | green | nothing to do |
| **not armed** | **red** + one PR comment | approved, but nothing will ever merge it — the owner arms it |
| armed or queued by `github-actions` | **red** + one PR comment | the dead-group path; disable and re-arm, or dequeue and re-enqueue (Rescue procedure) |
| state unreadable after 3 tries | **red** | fail-loud rather than a green run on a PR nobody will merge |

The owner action for a red "approved but not armed" run, under a broker token
and never `GITHUB_TOKEN`:

```bash
export GH_TOKEN=$(node /paperclip/agent-git/github-app-token.mjs token "$REPO")
gh pr merge <PR> --repo "$REPO" --squash --auto
# "Pull request is in clean status" == already mergeable, nothing to wait for:
gh pr merge <PR> --repo "$REPO" --squash          # enqueues it, as the App
```

Nothing has to be re-run afterwards: the approval already stands, so the PR
merges as soon as it is armed. The red run stays red in the run list; that is
the record that the PR was opened without being armed.

**What this replaced.** Until GOL-3164 the workflow ended with `gh pr merge
--auto --squash` (plus the GOL-938 direct-merge fallback) on `GITHUB_TOKEN`,
which is the enqueue that builds the dead group, and carried a wedge detector
(GOL-2524) that failed the run a few minutes into the 30-minute stall. Over
2026-11-19 → 12-19 that leg still fired about 9 times across the three repos
and produced 4 `checks_timed_out` ejections, each stalling every entry behind
it. The optional in-workflow App-token mint (`MERGE_QUEUE_APP_*`) went too: the
board ruled on 2026-12-19 (GOL-3337) that the App key never goes into Actions
secrets. `scripts/ci/auto-approve-never-enqueues.test.mjs` runs the real step
body against a fake `gh` and asserts every row of the table above, and that
`gh pr merge` is never called.

Maintainer PRs (approve only, the human merges) and stacked PRs (approve only,
a notice, the owner merges — GOL-3489) exit before this check and are
unchanged.

## The fix that needs no provisioning: arm auto-merge under the App (GOL-3118 / GOL-3150)

**Auto-merge inherits the identity of whoever enabled it.** When auto-merge is
armed on a PR, GitHub performs the eventual enqueue attributed to the identity
that armed it — and that enqueue creates `merge_group` workflow runs normally.

So the enqueue identity does **not** have to come from inside the workflow. It
never did. Agents already hold a non-`GITHUB_TOKEN` identity: every agent PR is
authored by `agenticos-developer[bot]` using a broker-minted installation token
(`GH_TOKEN_BROKER_URL`). Arming auto-merge with that same token makes every
subsequent enqueue healthy — no Actions variable, no Actions secret, no App
private key anywhere.

**Evidence** (`AutoMergeEnabledEvent.actor` vs the resulting
`AddedToMergeQueueEvent.enqueuer`, grove-sites, 2026-09-30):

| PR | armed by | resulting enqueuer | enqueues needed |
| --- | --- | --- | --- |
| #921 | `agenticos-developer` 19:50:49Z | `agenticos-developer[bot]` 20:10:25Z | **1** → merged |
| #923 | `agenticos-developer` 20:12:22Z | `agenticos-developer[bot]` 20:15:45Z | **1** → merged |
| #933 | `agenticos-developer` 20:26:05Z | `agenticos-developer[bot]` 20:31:54Z | **1** → merged |
| #900 | `EngineeringMoonBear` 19:04:58Z | `EngineeringMoonBear` 19:12:20Z | **1** → merged |

#921's twenty-minute gap is the load-bearing detail: arming happened *before*
the checks were green, GitHub did the waiting, and the enqueue it made twenty
minutes later still carried the arming identity.

**This repo's own A/B** (2026-09-23, same commit, same required checks; the
only variable was the enqueuing identity):

| PR | enqueued by | result |
| --- | --- | --- |
| #729 | `github-actions[bot]` 22:05:24Z | 0 runs in ~5.7 min, dequeued by hand |
| #729 | `agenticos-developer[bot]` 22:11:21Z | **merged 22:11:58Z — 37 s** |

### Doing it

The steady state is to arm the PR in the same breath as opening it, with the
broker token already in hand. The sweep script is the backstop and the backlog
drain:

```bash
scripts/ci/merge-queue-arm-automerge.sh              # dry run, lists decisions
scripts/ci/merge-queue-arm-automerge.sh --apply      # arm already-APPROVED agent PRs
ARM_UNAPPROVED=1 scripts/ci/merge-queue-arm-automerge.sh --apply   # steady state
REPO=Goldberry-Playground/grove-sites scripts/ci/merge-queue-arm-automerge.sh --apply
```

It runs **from the agent box**, on a broker-minted App token — never from a
GitHub Actions job on the default `GITHUB_TOKEN`, which is the identity that
causes the wedge in the first place. That is why arming is *not* wired into
`auto-approve.yml`: a workflow arming auto-merge under `GITHUB_TOKEN` would
rebuild exactly the dead group it is meant to prevent.

**Both modes are safe since GOL-3164; they differ only in latency.**
`auto-approve.yml` no longer enqueues, so an approved-but-unarmed PR just waits
(with a red auto-approve run and a PR comment) until it is armed. The
approved-only default drains exactly those PRs. `ARM_UNAPPROVED=1` arms before
approval, so the PR merges the moment the approval lands and the red run never
happens — that is still the steady state to aim for.

Auto-merge is allowed on all three repos and all three have a merge queue on
`main` (re-measured 2026-10-06 — note REST `GET /repos/...` omits
`allow_auto_merge` for a token without admin read, which reads as "disabled";
GraphQL `autoMergeAllowed` is authoritative).

The script **bypasses no gate**: auto-merge still requires every required review
and every required status check, including the protected-paths human review that
`auto-approve.yml` withholds its approval for. Arming decides *who* enqueues,
not *whether* the PR may merge.

Two guardrails worth knowing, both in
`scripts/ci/merge-queue-arm-automerge.test.mjs`:

- **It never arms a PR it did not author.** `auto-approve.yml` approves
  maintainer PRs but deliberately does not enqueue them, so the human keeps
  control over when their own PR merges.
- **It never re-arms a PR someone else armed**, which would mean disabling their
  auto-merge first and silently taking a merge decision from its owner.

### Pre-approval arming and protected paths

`ARM_UNAPPROVED=1` is a semantic no-op for almost every agent PR:
`auto-approve.yml` was going to approve it anyway, so pre-arming only decides
that the merge follows the approval without a second step. There is exactly **one** class where it is
not a no-op — an agent PR that touches a **protected path**. There
`auto-approve.yml` hard-withholds its approval and a human reviews by hand, and
pre-arming would make that human's approval *be* the merge rather than a
reviewer approving and someone then deciding to enqueue.

So `ARM_UNAPPROVED=1` **skips unapproved protected-path PRs.** It evaluates them
against the **target repo's own** base-branch
`scripts/ci/protected-paths-carveout.mjs` — the same definition
`auto-approve.yml` withholds on, and read from the base branch so a PR cannot
edit the carve-out to un-protect itself. This repo's `PROTECTED_GLOBS` are
`.github/workflows/**`, `infra/terraform/**` and `nginx/**`, so a cross-repo sweep gets each repo's real list rather than
grove-sites'.

That is what makes `ARM_UNAPPROVED=1` **safe to automate with no board decision
attached.** `ARM_PROTECTED=1` is the separate, explicit override for the
protected class — do not set it without the board's sign-off.

It is **fail-closed**: a carve-out it cannot fetch, a `node` it cannot run, or a
truncated changed-file list all skip the unapproved PR. An already-APPROVED PR
is unaffected by any of it — its approval already happened, so there is no
approval-timing semantics left to change.

⚠️ The `files` connection caps `first` at **100**, and asking for more trips
`EXCESSIVE_PAGINATION` — which GitHub returns as a **200 with an `errors` array**
and a nulled field, so `curl -f` does not catch it and a partial response reads
like real data. Fail-closed holds, but silently, so the sweep logs GraphQL
`errors` and treats a missing `repository` as fatal.

### Stacked PRs: the workflow approves, the owner merges (GOL-3489)

Since GOL-3489 `auto-approve.yml` no longer merges an agent PR whose base is
any branch other than the repo default branch. On a topic branch there is no
merge queue, so the step's `gh pr merge` call was a DIRECT merge pushed by
`GITHUB_TOKEN` (with or without `--auto`: gh merges an already-clean PR
immediately). That push moved the head of the PARENT PR under a self-triggered
identity, GitHub parked every `pull_request` workflow on the parent at
`action_required`, and the head move dismissed the parent's approving review:
no CI and REVIEW_REQUIRED on the parent, silently (fleet-wide 4th occurrence;
in this repo see the merges of #877 and #799 by `github-actions[bot]`). The
step now **approves only**, logs a `::notice::` naming the base branch, and
exits.

Merging the stacked child is the owning agent's step, under the agent App
identity (the same broker-minted installation token that authored the PR —
see the header of `scripts/ci/merge-queue-arm-automerge.sh`). An App merge
push is an ordinary collaborator push: the parent's `pull_request` workflows
run as `queued`/`in_progress`, never `action_required`, and its approval
survives.

```bash
REPO=Goldberry-Playground/odoocker-goldberrygrove
# App installation token for this repo (never GITHUB_TOKEN, never a PAT).
GH_TOKEN="$(curl -fsS -H "Authorization: Bearer $(cat "${GH_BROKER_API_KEY_FILE:-/paperclip/gh-broker.key}")" \
  "${GH_TOKEN_BROKER_URL:-http://gh-token-broker:9099}/token?owner=${REPO%/*}&repo=${REPO#*/}" | jq -r .token)" \
  gh pr merge <CHILD_PR> --repo "$REPO" --squash
# Then confirm the parent re-ran ungated:
gh api "repos/$REPO/actions/runs?head_sha=$(gh pr view <PARENT_PR> --repo "$REPO" --json headRefOid -q .headRefOid)" \
  --jq '.workflow_runs[] | "\(.name)\t\(.status)\t\(.conclusion)"'
```

Do this only once the child's `auto-approve.yml` run has posted the
`github-actions[bot]` approval (the notice in that run's log is the cue); the
approval records that the agent-review gate was satisfied on the head.

## Provisioning the App identity in Actions (ruled out — kept for the reasoning)

> **Do not do this.** The board ruled on 2026-12-19 (GOL-3337): no
> `MERGE_QUEUE_APP_*` pair. `auto-approve.yml` no longer reads these variables
> at all (GOL-3164); `ci-autofix.yml` and `missing-checks-sweep.yml` still skip
> their App step cleanly while `vars.MERGE_QUEUE_APP_CLIENT_ID` is unset, which
> is the permanent resting state. Kept here so the reasoning does not have to be
> rediscovered. ADR-0001 keeps the App private key in `gh-token-broker` alone
> ("agents never see the root key"); `MERGE_QUEUE_APP_PRIVATE_KEY` would be the
> first long-lived root credential in Actions secrets, in three repos, to buy a
> capability the broker already gives away.

Adding Actions secrets/variables needs repo-admin rights the ops service account
does not have — **Josh / CEO must run this.**

Use the existing agent App, `agenticos-developer` (it already authors the agent
PRs, and it is the identity proven in the A/B above). From the App's settings
page take its **Client ID** and **generate a private key** (`.pem`).

Installation permissions required: **Contents: Read and write** and **Pull
requests: Read and write** — the App already has these in these repos.

```bash
REPO=Goldberry-Playground/odoocker-goldberrygrove
gh variable set MERGE_QUEUE_APP_CLIENT_ID    --repo "$REPO" --body '<APP_CLIENT_ID>'
gh secret   set MERGE_QUEUE_APP_PRIVATE_KEY --repo "$REPO" < /path/to/app-key.pem
```

The client ID is a variable, not a secret — it is not sensitive, and keeping it
a variable is what lets the workflow's `if:` skip the mint step cleanly when the
identity is not provisioned. The minted token is scoped in-workflow to Contents
+ Pull requests write only, so it carries less than the App's full installation. Org-level (`--org Goldberry-Playground --visibility
selected`) covers `odoocker-goldberrygrove`, `grove-odoo-modules` and
`grove-sites` in one step; all three carry the same defect.

Prefer the App over a fine-grained PAT here: PATs expire (max 1 year) and this
code path degrades **silently** back into the bug when they do.

## Verifying the enqueue identity (after arming)

1. Merge any armed agent PR normally and watch the auto-approve run: it should
   log `PR #N approved; armed by 'agenticos-developer'` (or `queued by`) and
   finish green. A red `Approved but not armed` run means the PR was never
   armed — see Fix above.
2. Confirm the enqueuer is the App, not `github-actions`:
   ```bash
   gh api graphql -f query='{repository(owner:"Goldberry-Playground",name:"odoocker-goldberrygrove"){
     mergeQueue(branch:"main"){entries(first:5){nodes{enqueuer{login} headCommit{oid} state}}}}}'
   ```
3. Confirm the merge-group commit gets runs within ~60 s:
   ```bash
   gh api "repos/$REPO/actions/runs?head_sha=<GROUP_COMMIT_OID>" -q '.total_count'   # expect > 0
   ```

## Rescue procedure (for an entry already enqueued by `github-actions`)

Re-enqueue the PR under a non-`GITHUB_TOKEN` identity. This **bypasses no gate**
— it makes the required checks actually run, which the dead group never did.

```bash
NODE_ID=$(gh pr view <PR> --repo "$REPO" --json id -q .id)
gh api graphql -f query="mutation{dequeuePullRequest(input:{id:\"$NODE_ID\"}){mergeQueueEntry{state}}}"
gh api graphql -f query="mutation{enqueuePullRequest(input:{pullRequestId:\"$NODE_ID\"}){mergeQueueEntry{position state enqueuer{login}}}}"
```

Run this with an App installation token or a PAT — **not** `GITHUB_TOKEN`, and
not from inside a workflow using the default token, or you simply build another
dead group. Confirm `enqueuer.login` is not `github-actions`, then check that the
new group commit has a non-zero run count within ~60 s.

## Stuck autofix head: restart the required checks (GOL-3337)

**Symptom.** `ci-autofix.yml` pushed a `[ci-autofix]` commit with
`GITHUB_TOKEN` (author `github-actions[bot]`). GitHub does not start workflows
for that push. The `pull_request` runs on the new head (`CI`, `CI autofix`,
`Required-checks audit`) park at `action_required` (older ones show `failure`)
with **0 jobs**. The required contexts never report, so the PR sits at
`mergeable_state: blocked` / "Expected — waiting for status".

```bash
REPO=Goldberry-Playground/<repo>
PR=<number>
SHA=$(gh pr view "$PR" --repo "$REPO" --json headRefOid -q .headRefOid)
gh api "repos/$REPO/actions/runs?head_sha=$SHA" \
  -q '.workflow_runs[] | [.id, .name, .event, .conclusion, .actor.login] | @tsv'
# stuck == CI / pull_request / action_required (or failure) / github-actions[bot]
```

**Board decision 2026-12-19:** no dedicated push App and no
`MERGE_QUEUE_APP_*` pair. The `agenticos-developer` App has
`Actions: Read & write` (GOL-4335). Its private key stays in the token broker;
**never copy it into repo or org secrets.** Use a broker installation token,
not `GITHUB_TOKEN` and not a workflow:

```bash
export GH_TOKEN=$(node /paperclip/agent-git/github-app-token.mjs token "$REPO")
```

### Fix: rerun the parked `pull_request` runs as the App (all repos)

A rerun by the App starts the same `pull_request` workflow on the same head
SHA, with the App as `triggering_actor`. It runs the PR's own workflow files,
so nothing is bypassed. The new check-runs belong to the PR's own check suite,
so they count in the PR's required-check rollup.

```bash
for RUN in $(gh api "repos/$REPO/actions/runs?head_sha=$SHA&event=pull_request" \
    -q '.workflow_runs[] | select(.conclusion=="action_required" or .conclusion=="failure") | .id'); do
  gh api -X POST "repos/$REPO/actions/runs/$RUN/rerun"     # 201 Created
done
```

`gh run rerun` gives a misleading "workflow file may be broken" message on
403. Use the REST call above to see the real status.

**Proved 2026-12-19/20 on gom#494** (throwaway draft PR):
- A real strand was reproduced. An unformatted probe file made `ci-autofix`
  push `abbe4088` as `github-actions[bot]`. `CI` run 50557004620 parked at
  `action_required` with 0 jobs.
- `POST …/runs/50557004620/rerun` with the App token returned `201`. Within
  45 s, attempt 2 was running 11 jobs with `triggering_actor:
  agenticos-developer[bot]`.
- The required rollup (`isRequired`) went to SUCCESS for all six required
  contexts. The only remaining `BLOCKED` reasons were draft status and review.

### Alternatives if the rerun is refused (no new credential)

- **App empty commit**: `contents: write` only. App pushes fire
  `pull_request: synchronize`, and the full suite starts in about 45 s.
  ```bash
  BRANCH=$(gh pr view "$PR" --repo "$REPO" --json headRefName -q .headRefName)
  git clone --depth 1 --branch "$BRANCH" "https://github.com/$REPO.git" /tmp/rescue && cd /tmp/rescue
  git commit --allow-empty -m "ci: restart required checks on stuck autofix head (GOL-3337)"
  git -c credential.helper= \
    -c "http.https://github.com/.extraheader=AUTHORIZATION: basic $(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w0)" \
    push origin "HEAD:$BRANCH"
  ```
- **App close + reopen** of the PR (`gh pr close` / `gh pr reopen`). This
  rescued gom#391 in November.

### Do NOT rely on `workflow_dispatch` of `ci.yml` for this

gom and odoocker have `workflow_dispatch` on `ci.yml`, and a dispatch does
report every job on the head SHA. But the **PR's required-check rollup does not
use it** when the PR already has a `pull_request` CI run on that head. On
gom#494, dispatch run 50555059314 went fully green, but the rollup kept
reading the (cancelled) `pull_request` runs and stayed `FAILURE`. The dispatch
also shares the `pull_request` concurrency group, so it **cancels** any
in-flight PR CI. A stuck autofix head always has a parked `pull_request` run,
so use the rerun above. (grove-sites `ci.yml` / `perf-budget.yml` have no
`workflow_dispatch` anyway.)

### Confirm

```bash
gh api graphql -f query='query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){
  mergeStateStatus commits(last:1){nodes{commit{statusCheckRollup{state contexts(first:100){nodes{
  ... on CheckRun{name conclusion isRequired(pullRequestNumber:$n)}}}}}}}}}}' \
  -F o=Goldberry-Playground -F r="${REPO#*/}" -F n="$PR" \
  -q '.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[] | select(.isRequired) | [.name,.conclusion] | @tsv'
```

Every required context should show `SUCCESS`. After that, `mergeStateStatus`
depends only on review and approval gates.

## The unattended sweep (GOL-3159)

Everything above is per-incident. The standing prevention is
`scripts/ci/merge-queue-arm-sweep.sh`, run every 5 minutes on the agent plane by
`merge-queue-sweep/` (supercronic sidecar; deploy steps in
`merge-queue-sweep/README.md`). It wraps the per-repo arming script over all
three repos with `ARM_UNAPPROVED=1`, which is the only mode that acts *before*
approval — approval and the wedging enqueue are 6 seconds apart, so a sweep that
waits for approval has already lost.

Run it by hand any time (dry run; arms nothing):

```bash
scripts/ci/merge-queue-arm-sweep.sh
scripts/ci/merge-queue-arm-sweep.sh --apply     # arm for real
```

### What the cadence can and cannot do

Measured over the last 39 agent PRs that were enqueued by `github-actions[bot]`
across the three repos (2026-10-06): open→enqueue window min **1.6 min**, median
23 min, p90 183 min. Expected catch rate at interval `T`: 96% at 5 min, 88% at
10 min, 83% at 15 min, 49% hourly.

So **polling is a backstop, not a guarantee** — odoocker #813 was enqueued 1.6
minutes after opening, and no practical interval beats that reliably. If you are
chasing a wedge that the sweep "should have caught", check the PR's open→enqueue
gap before suspecting the sweep.

The steady state is still for whatever opens an agent PR to arm it in the same
breath. The sweep catches the forgetful case and drains the backlog.

### Is the sweep alive, and is it working?

Two different questions, two different signals — neither detects the other's
failure:

- **alive** — `SWEEP_HEARTBEAT_URL` is pinged on every completed run. A dead
  sweep sends nothing, so only a dead-man's switch can see it. If the
  Healthchecks.io check is late, the sidecar is down: `docker compose logs
  merge-queue-sweep` on the agent-plane host.
- **working** — `DISCORD_OPS_WEBHOOK_URL` fires after 3 consecutive **hard**
  failures on a repo (could not evaluate it at all: broker unreachable, token
  mint failed, GraphQL returned no repository), and once more on recovery. A
  single refused arm is a **soft** failure and is deliberately not paged: the
  script is idempotent and the next tick retries it.

On a hard-failure alert, the first two things to check are the broker and the key:

```bash
curl -fsS -H "Authorization: Bearer $(cat /paperclip/gh-broker.key)" \
  "http://gh-token-broker:9099/token?owner=Goldberry-Playground&repo=odoocker-goldberrygrove"
```
