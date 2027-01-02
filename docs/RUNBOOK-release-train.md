# Runbook — Grove Release Train (biweekly QA window)

**Owner:** DevOps (Terra) · **Epic:** GOL-2324 · **Automation issue:** GOL-2326
**Cadence:** biweekly. Freeze **Friday**, train-up **Monday**, promote **Wednesday**, teardown **Thursday**.
**Train #1 anchor:** Mon **2026-09-21** (promote Wed **2026-09-23**, first
teardown **scheduled** Thu **2026-09-24**). The weekday is authoritative —
2026-09-25 is a Friday. **That first teardown actually ran 2026-09-29**, five
days late and five days of QA spend; it is the concrete reason
`release-train-reminder.yml` exists.
**Train #2:** up Mon **2026-10-05**, promote Wed **2026-10-07**, teardown Thu
**2026-10-08** — the *Oct 5* week. (Any "Oct 6 week" wording in an older copy is
wrong.)

The train exists to cut idle QA compute ~70%: the Level 3 QA env
(`infra/terraform/environments/qa-app-platform` — 4 App Platform apps + the
Odoo droplet + 2 volume attachments + the QA Valkey cache) only runs during the ~3-day window, and is
torn down between trains. Durable state (Managed PG data, LE cert volume, DNS
zone, reserved IP) survives every teardown, so a rebuild is unattended.

---

## The one command per leg

Both legs are **local, human-run** (see the design decision below for why).
**Josh runs them, from his own shell** — both resolve `op://` refs out of the
`Goldberry Grove - Admin` vault, which no agent service account can read.
**Terra conducts** the train (bundle, manifest, gate reading, promote PRs,
verification) and executes neither leg.
The Wednesday **promote** leg has no Makefile target and is written up
separately — see "The Wednesday promote leg" below.

| Leg | When | Command | What it does |
|-----|------|---------|--------------|
| **train-up** | Mon | `make train-up` | `= make qa-l3-up`. Idempotent `terraform apply` of the QA env. Droplets re-bootstrap from cloud-init; Odoo reconnects to the surviving Managed PG. **Safe to re-run.** Gated on `train-preflight`, the TF state-lock guard (`scripts/tf-state-lock-check.sh`) and the publish-webhook secret guard — see below. |
| **train-teardown** | Thu | `make train-teardown` | `= make qa-l3-teardown` → `scripts/qa-l3-teardown.sh compute`. Destroys the 4 apps + the Odoo droplet + 2 volume attachments + the QA Valkey cache `grove-qa-l3-valkey` and its firewall (the spend) — GOL-2327 resolved as **Option A: destroy**, not park and not scale-to-zero, so anything live-only on an app (an un-vaulted env secret) is gone. Typed-confirm gated, and the prompt needs a real interactive terminal (see below). **Data/DNS/certs survive.** There is no obs exemption any more — `grove-qa-l3-obs` was retired 2026-09-29 under ADR-010, see below. |

The **promote** leg (Wed) is not a `make` target: it is the odoocker modules-pin
bump (`scripts/prod-modules-promote.sh`, see
[`RUNBOOK-module-upgrade.md`](RUNBOOK-module-upgrade.md)) plus
`promote-storefronts.yml`, and Josh approves the production environment.
Any **per-tenant env flag** a train activates on prod — e.g. the Stripe Tax
cutover `GROVE_STRIPE_TAX_{TENANT}` (GOL-2568) — is a *separate named step*,
because prod's `user_data` is in `ignore_changes` and no `terraform apply`
injects it into the running droplet. `scripts/prod-modules-promote.sh` carries
the ones it knows as env on the same run, with process-level verification:
`GROVE_STRIPE_TAX_{GOLDBERRY,GGG,NURSERY}=0|1` and `PRINTIFY_PASSTHROUGH=1`
(plus `PERENUAL_API_KEY`). Anything else rendered only by cloud-init — the
Discord topic webhooks `DISCORD_{SALES,SUPPORT,SHIPPING}_WEBHOOK_URL` (#967) and
the per-tenant Stripe secret keys (#969) — is a hand edit of
`/etc/grove/docker-compose.yml` + `/etc/grove/.env` and an odoo recreate. The
Discord **calendar** env (Train #5, GOL-3831) has that hand edit scripted:
`scripts/prod-discord-events-apply.sh`, see the gate below.

### Pinned QA: train-up at the freeze SHAs (since Train #5)

By default the QA env floats: `custom_modules_ref` defaults to `main` and
`hub_image_tag` / `tenant_image_tag` default to `latest`
(`qa-app-platform/variables.tf`). For a train, QA is pinned to the Friday freeze
SHAs so a merge during the window cannot change what is under test. None of the
three vars is set in `qa-app-platform/.env.op`, so pass them from the shell and
`op run` hands them through to terraform:

```bash
TF_VAR_custom_modules_ref=<gom freeze sha, 40 chars> \
TF_VAR_hub_image_tag=<grove-sites freeze sha, 40 chars> \
TF_VAR_tenant_image_tag=<same grove-sites sha> \
  make train-up
```

- `custom_modules_ref` accepts only `main` or a full 40-char SHA (TF validation).
- The image tags are the bare commit SHA that grove-sites `docker.yml` pushed
  to GHCR, the same form prod pins.
- **Also pass `TF_VAR_odoo_image_tag`.** QA's `odoo_image_tag` still defaults
  to `latest`, while prod has been pinned since Train #6
  (`production/variables.tf`, `07a3bbe0...`). Pass prod's pinned tag, or the
  new tag when the train moves the image ("Odoo image step" below), so the
  gate runs on the image prod will run.
- **Pass the same three vars on every `make qa-l3-plan` / `make train-up`
  re-run in the window.** A re-run without them plans QA back to `main` /
  `latest` (unless your local `terraform.tfvars` sets them).
- A fix found in the window rides a `train<N>/...` branch cut from the freeze
  SHA; re-pin QA to that branch's head SHA the same way, and promote that SHA.
- After train-up, seed the E2E fixture: `make qa-l3-seed-e2e` is the **live
  run** (since #1030 the Makefile maps anything but `DRY_RUN=1` to live);
  `make qa-l3-seed-e2e DRY_RUN=1` is the read-only plan. The seed script run
  directly is still dry unless `DRY_RUN=0`.

Preview before either (read-only, no spend, no lock-and-leave):

```bash
make qa-l3-plan          # dry-run for train-up  (terraform plan)
```

Teardown's dry-run is its **typed-confirm gate**: `scripts/qa-l3-teardown.sh
compute` prints the exact resource list and refuses to proceed until you type
`destroy-qa-l3-compute`. Any other input aborts before touching infra.
**Run it in a real interactive terminal.** The prompt is a plain `read` on
stdin, so a non-interactive shell (an agent tool call, a pipe, CI) hands it
end-of-file and the script aborts before the destroy (Train #6 teardown).

After the destroy the script reads back the surviving PG allowlist. On
doctl 2.x a script copy older than #1059 prints a false `EXPOSURE` there,
because `doctl databases firewalls list` rejects `--format` / `--no-header`.
The check by hand is `doctl databases firewalls list <pg-id> -o json`, which
must list the `ip_addr` rules.

### If train-up aborts on the publish-webhook secret guard (GOL-2518)

`make train-up` now runs `scripts/check-publish-webhook-secrets-wired.sh` and
**refuses to apply** while any `TF_VAR_grove_publish_webhook_secret_<tenant>`
would resolve empty. That is deliberate: an apply from that state silently zeroes
the live per-tenant HMAC secret on both halves and kills the tenant's publish
path with no error anywhere (it happened to goldberry for ~8 weeks). The abort
names the tenants and the fix.

**Do the 5-minute fix, do not reach for the override.**
`docs/RUNBOOK-publish-webhook-secrets.md` → "Making it durable": create three
1Password items in vault `Grove QA`, then merge PR #731. Both steps need a
human — the ops service account is read-only on every vault, and `.env.op` is a
protected path.

`ALLOW_EMPTY_PUBLISH_SECRETS=1` exists for the case where you genuinely accept
zeroing them. While **GOL-2518** is open it is the wrong button: it re-breaks
nursery, which is the tenant the GOL-1896 sellout verification runs against.

**Teardown is the deadline, not the train.** `make train-teardown` destroys
`digitalocean_app.tenant` and `digitalocean_droplet.odoo`, which are the only
two places an un-vaulted secret lives. Any secret that is live-only and not in
1Password is **gone** after teardown, guard or no guard — the guard covers
applies, not destroys.

### No obs droplet in the QA env (retired 2026-09-29, ADR-010)

The QA-only **grove-qa-l3-obs** droplet and its firewall and `oo.qa` / `keep.qa`
records were retired when the CEO accepted ADR-010
(`docs/ADR/010-observability-droplet-home.md`, GOL-2333). The teardown
exemption (`QA_L3_TEARDOWN_OBS`, pre-flight tripwire, post-destroy state check)
went with it. There is nothing obs-shaped left in `qa-app-platform/` for
`train-up` to create or `train-teardown` to destroy.

> The canonical observability plane, **grove-obs** in
> `infra/terraform/environments/observability/`, has its own Terraform state
> and is never reachable by this script under any flag.

**Never run the DNS script as part of a teardown.** The qa zone and the
Cloudflare NS delegation survive every train; re-creating them burns the
Let's Encrypt issuance budget (ADR-005).

**Between trains, `qa.gatheringatthegrove.com` still resolves. This is expected.**
The `qa` apex A record (`digitalocean_record.qa_apex`) points at the QA
reserved IP (`digitalocean_reserved_ip.odoo`, `134.199.250.37` as of Train #6).
That reserved IP survives teardown on purpose, so DNS stays stable from train
to train. With no droplet attached, 22/80/443 are closed or filtered. The
standalone `odoo.qa` A record (`digitalocean_record.odoo`) survives alongside
the apex — same reserved IP, ports closed. What does disappear is the set of
per-host frontend CNAMEs (`hub.qa`, `goldberry.qa`, `ggg.qa`, `nursery.qa`):
those are managed by App Platform (`apps.tf`), so they go with the app on
teardown. Don't delete the apex record. The takeover risk only appears if the
reserved IP itself is released,
so if you ever release it, delete the `qa` A record in the same change
(GOL-4164).

### Prerequisites (both legs)

- `op` CLI signed in with read access to the **`Goldberry Grove - Admin`** vault
  (Grove Infra item) **and** the **`Grove QA`** vault (Stripe/Shippo per-tenant
  items). Every secret is an `op://` ref in `qa-app-platform/.env.op`; `op run`
  resolves them into `TF_VAR_*` / `AWS_*` for the wrapped terraform. Values
  never touch shell history.
- `terraform ~> 1.10`.

---

## The Wednesday promote leg

`train-up` and `train-teardown` each have a Makefile target; **promote does
not**, and that is deliberate — it is two independent legs against production
with a human approval between them. Train #1 ran this leg ad hoc, which is how
both footguns in "Retired caveats" below were found live on a revenue box. It
is written down here so Train #2 onward runs it the same way twice.

**Who runs it: Josh, from his own shell.** Not an agent, and not CI. The prod
droplet's DO firewall does not admit the agent plane on port 22 — a TCP connect
to the reserved IP hangs to timeout (GOL-2282; re-confirmed 2026-09-30). Leg A
also stops at the `production` GitHub Environment gate, which only a configured
reviewer can release.

### Pin the bundle first

Pin **explicit 40-char SHAs** for both repos before anything runs — one
`grove-odoo-modules` SHA and one `grove-sites` SHA — and put them in the train
issue. Never promote "main at promote time": main moves under you, and an
out-of-train hotfix during the window will ride along unreviewed (it did during
the 2026-09-29/30 GOL-2677 hotfix). Pinning is also what releases any PRs held
back for the next train.

### Order of operations

| # | Step | Command |
|---|------|---------|
| 1 | **Gate on QA, at the pinned modules SHA.** `EXPECT_REF` makes the script refuse a QA box that is not actually on the bundle SHA. | `EXPECT_REF=<modules-sha> scripts/qa-module-upgrade.sh grove_headless` |
| 1b | **Seed the e2e fixtures.** Test inventory, then the six planner-ready nursery fixtures; idempotent, QA-only guarded, and the planner seed fails on a storefront feed that still answers `plants: 0`. Without it the five planner e2e tests skip (GOL-3997 / GOL-4001). Needs only the `Grove QA` vault, so Terra can run it. | `make qa-l3-seed` |
| 2 | **e2e LAST.** Dispatch `e2e-nursery.yml` only after step 1 and after the final merge. Read the skip list — a spec that skipped is not a spec that passed. | — |
| 2b | **Lighthouse (QA perf), alongside e2e.** Dispatch `lighthouse-qa.yml` after step 1 and the final merge; it audits all four storefronts (mobile, median of 3) and writes a median table per leg to the run summary. **Compare that table against the previous train's run before promoting — a regression is a signal to weigh, not a blocker.** Budgets *warn* by default (`lighthouserc.qa.json`); dispatch with `enforce=true` only once the baseline clears them. (Added GOL-3475 with grove-sites#1111; rides Train #4.) | `gh workflow run lighthouse-qa.yml --repo Goldberry-Playground/grove-sites --ref main` |
| 2c | **Ship-time settlement on real Stripe TEST.** The gate pays a $10 deposit but never ships the order, so the off-session balance charge (GOL-2053) is otherwise only unit-tested with Stripe mocked. This ships the newest deposit order the gate created (simulated label, no real one bought) and asserts the balance was captured. Dry run first; it refuses any non-test Stripe key. | `scripts/qa-settlement-check.sh` then `APPLY=1 scripts/qa-settlement-check.sh` |
| 3 | **Leg B pre-flight** (writes nothing; reports the recorded version and whether the tax migration is due). | `TARGET_REF=<modules-sha> scripts/prod-modules-promote.sh` |
| 4 | **Leg B promote.** Rewrites `CUSTOM_MODULES_REF` in the droplet's `/etc/grove/.env`, waits for git-sync, runs the migrations, then **proves** the WV tax bound for every company. | `TARGET_REF=<modules-sha> CONFIRM=PROMOTE scripts/prod-modules-promote.sh` |
| 5 | **Reconcile the committed pin** onto what is now live, or the next droplet rebuild rolls prod back. Drift-only; never touches prod. Merge the PR it opens. The PR is opened by the workflow bot (`GITHUB_TOKEN`), so its required checks can sit held at `action_required`; an approving review does not release them. Approve each held run (`gh api -X POST repos/Goldberry-Playground/odoocker-goldberrygrove/actions/runs/<id>/approve`), then approve and enqueue. The same applies to the Leg A reconcile PR in step 6. | `gh workflow run reconcile-modules-pin.yml -f modules_sha=<modules-sha>` |
| 5b | **Tag the prod pin when it is not on `main`.** If the promoted modules SHA is the head of a `train<N>/...` or hotfix branch (Train #5: `32321e4d`, not an ancestor of `main`), tag it so the rollback target survives branch deletion. Precedent: `prod-pin-2026-10-05-v19.0.1.55.5`, `prod-pin-2026-11-18-v19.0.1.106.2`. Nothing automated creates this tag. Train #6 has none: its pin `5948f959` was the head of `main`, so this step did not apply. | `git tag prod-pin-<date>-v<grove_headless version> <modules-sha> && git push origin <tag>` (in grove-odoo-modules) |
| 6 | **Leg A storefronts.** Then approve the `production` Environment gate, and merge the reconcile PR it opens. | `gh workflow run promote-storefronts.yml -f target_sha=<sites-sha> -f confirm=PROMOTE` |
| 7 | **Named flag step — only if this train carries a per-tenant env flag.** See "Flag flips are conditional" below. Skipping it is a valid outcome. | see `RUNBOOK-module-upgrade.md` |

Steps 3–5 are Leg B (modules) and step 6 is Leg A (storefronts); the script
header explains why they cannot be one workflow.

> **Warnings are muted for 30 minutes from step 4.** The odoo restart makes the
> synthetic journeys and the `/products` RED rule slow for a few minutes, which
> used to page `synthetic-latency-warning` and `odoo-products-latency-warning`
> on every promote. Step 4 now opens a Keep maintenance window for
> **warning-severity alerts only** (`scripts/obs-maintenance-window.sh`);
> criticals still page. It needs the admin IP (Keep's `:8080` on grove-obs) and
> the `obs_keep_webhook_token` field in 1Password. If either is missing, it
> prints a WARNING and the promote carries on unmuted. `OBS_MUTE=0` skips it,
> and `OBS_MUTE_MINUTES=<n>` changes the length. To mute around any other prod
> restart (an image apply, a hand restart), run it yourself first:
> `scripts/obs-maintenance-window.sh 30 "odoo image apply"`.

> **Always pass `target_sha` explicitly at step 6**, as the table does. If you
> ever leave it **blank**, it does **not** mean "grove-sites `main` HEAD": since
> #821 (merged 2026-10-01) a blank input resolves to the newest `main` commit with
> a **green `docker.yml`** run, and all four
> `ghcr.io/goldberry-playground/grove-*:<sha>` tags are verified **before** the
> gate. That replaced the failure mode where blank resolved to a CI-only `main`
> HEAD that `docker.yml`'s path filter never built, so the gate was approved
> against images that did not exist. Blank is the safe default now, but an
> explicit pinned SHA is still what the bundle contract requires. **Order matters when a
storefront change depends on a backend change** — promote modules first, so the
frontend never goes live against an API that does not have its field yet.

### Retired caveats — do NOT carry these forward

Both workarounds that Train #1 needed were fixed on 2026-09-30 and are now
wrong advice:

- **`PROD_HOST` needs no override.** The `scripts/prod-*` scripts default to
  the `grove-prod-odoo` SSH alias, which **must exist in the operator's
  `~/.ssh/config`** (`Host grove-prod-odoo` with `HostName`, `User root`,
  `IdentityFile`). The earlier default, `root@174.138.119.171`, is refused; on
  the Train #5 promote day `prod-discord-events-apply.sh` only worked through
  the alias (GOL-4011).
  The promote script also refuses a Cloudflare-proxied hostname up front
  instead of hanging on a connect that can never complete (#787).
- **The first attempt no longer exits 6.** Bulk-sourcing `.env` used to export
  the *old* `CUSTOM_MODULES_REF` into the payload shell, where compose
  interpolation prefers it over `--env-file`, so git-sync was recreated on the
  stale ref and the 300s wait timed out (#783, GOL-2657).

**So run the promote once. A failure now is a real failure** — stop and
diagnose it. Do not re-run on the assumption that the second attempt sticks;
that assumption is exactly what hid GOL-2657 for a full train.

### Flag flips are conditional — ship inert, flip only if the gates passed

Any **per-tenant env flag** a train activates on prod — e.g. the Stripe Tax
cutover `GROVE_STRIPE_TAX_{TENANT}` (GOL-2568) — is step 7, a *separate named
step*, never a side effect of steps 3–6. prod's `user_data` is in
`ignore_changes`, so no `terraform apply` injects it into the running droplet;
flip it on the Leg B run itself:
`GROVE_STRIPE_TAX_NURSERY=1 TARGET_REF=<40-char sha> CONFIRM=PROMOTE scripts/prod-modules-promote.sh`
(details in [`RUNBOOK-module-upgrade.md`](RUNBOOK-module-upgrade.md) → "Flipping
the Stripe Tax cutover flag on prod").

**The rule (ruled 2026-10-02, GOL-2584):** the flag **ships OFF** regardless of
what merged, and is flipped at the Wednesday promote **only if its QA gates
passed** during the Mon–Wed window.

- Gates green → flip, verify, record it in the train issue.
- Any gate unmet, inconclusive, or not run → **do not flip.** The flip rides the
  next train. **This is a planned outcome, not an incident, and needs no
  escalation.**
- **Rollback = flag off**, which is byte-identical to the pre-flag path.

Note the flip is a *value* change on a key the committed compose already renders,
so it never needs a compose edit — and a container's env is fixed at create time,
so it needs `up -d --force-recreate --no-deps odoo`, never a plain restart.

**State after Train #6:** `GROVE_STRIPE_TAX_NURSERY=1` on prod since
2026-12-03 00:41Z (process env read); `GOLDBERRY` and `GGG` are off. The TF
default `grove_stripe_tax_tenants = ["nursery"]` (#1055) keeps a rebuild from
turning it off, so a rollback is the script with `=0` **and** dropping the slug
from that default.

**A flip cannot be proven on prod with a test order.** Prod runs live Stripe
keys, so test cards are declined, and a deposit order skips Stripe Tax by
design (`automatic_tax = tax_enabled and not is_deposit`); from Oct 16 to
Apr 30 every shipped nursery order is a deposit. The proof is the first balance
settlement after the flip: `grove_stripe_tax_amount` written on the order and
no `Stripe Tax FALLBACK` alert in Discord. That alert is the tell that the
ship-time calculation failed and the balance settled on Odoo's tax. As of
2026-12-03 the nursery flip is unproven on a real charge (Josh ruled: wait for
the first spring settlement).

### Rollback

Leg A rolls back by re-running `promote-storefronts.yml` at the previous pin.

Leg B does not. The script backs `/etc/grove/.env` up before it writes and
prints the exact restore commands on both the failure and success paths, but
**Odoo does not down-migrate**: once the upgrade pass has run, reverting the pin
returns the *code* and not the *schema*. Treat a Leg B rollback as an incident,
not a routine undo — which is why step 3's pre-flight tells you whether a
migration is due before you commit to step 4.

### Verification

- **Step 4 is self-verifying, and its success condition is not "exit 0".**
  `setup_wv_sales_tax` swallows per-company failures at WARNING, so a partial
  bind exits 0 and looks fine while some companies mis-charge tax. The script
  asserts the `WV 6% state sales tax bound for N of N companies` line *and*
  re-reads the tax from the live DB.
- **Read the live pin, not the PR badge.** `/etc/grove/.env`'s
  `CUSTOM_MODULES_REF` is the truth for Leg B; the storefront build fingerprint
  is the truth for Leg A. A merged reconcile PR only means committed HCL now
  agrees with what was already live.
- `scripts/test_prod_modules_promote.py` (hermetic — no droplet) is
  the regression suite for this leg, including the two retired caveats above.

---

## Cadence automation — scheduled reminder (not scheduled apply)

`.github/workflows/release-train-reminder.yml` posts a **Discord** reminder on
the train cadence:

- **Mon 13:00 UTC** → "run `make train-up`"
- **Thu 13:00 UTC** → "run `make train-teardown`"

Biweekly is enforced by a parity guard anchored to Train #1 (`2026-09-21`):
`(days since anchor) / 7` — even week index ⇒ train week; off-train weeks fire
nothing. The guard is stateless (no stored counter) so it self-corrects across
skipped runs. `workflow_dispatch` with `leg=up|down` forces a test reminder.

The workflow reads **only** `DISCORD_OPS_WEBHOOK_URL` (Grove Prod vault, via the
existing read-only `grove-ci-prod-ro` SA — same token qa-health.yml and
terraform-drift.yml already use). **No new secret, no CI ability to spend or
destroy.**

---

## DESIGN DECISION — reminder + local one-command, NOT a CI apply/destroy

**Question (GOL-2326):** should train-up/teardown run *in CI* (with a manual
approval gate) or stay *local one-command* with only a scheduled reminder?

**Decision: local one-command + scheduled reminder.** Rationale:

1. **Creds don't live in CI, and putting them there is the wrong trade.**
   `qa-l3-up` resolves `op://` refs across **two** vaults — `Goldberry Grove -
   Admin` (the master DO token, Cloudflare token, state-backend keys) and
   `Grove QA` (Stripe/Shippo). The only 1Password token CI holds is the
   **read-only** `grove-ci-prod-ro` SA, scoped to **Grove Prod** only. A CI
   apply would require minting a CI SA that reads the Admin vault — i.e. giving
   the CI plane standing read of the token that can create/destroy *all* Grove
   spend. That is a materially larger blast radius than the convenience buys.

2. **Teardown needs a delete-scoped token CI deliberately lacks.** Per
   `scripts/qa-l3-teardown.sh`'s header, "destroys are not CI material: the
   drift workflow's token deliberately can't delete." Codifying teardown as CI
   would mean a *delete-capable* DO token living in CI secrets — the exact
   least-privilege line the current design holds.

3. **Josh approval on spend is intrinsic, not bolted on.** The human who holds
   Admin-vault access is the human who runs `make train-up`. There is no
   unattended path to spend, which is the property the issue asked for. A CI
   `environment:` approval gate would re-create that property at the cost of
   (1) and (2).

4. **Reliability — the real gap — is solved by the reminder.** The failure mode
   the epic worries about is "nobody ran teardown, so QA burned compute all
   fortnight." A cadence-accurate Discord nudge closes that gap without moving
   any credential.

**Rejected alternative — CI `workflow_dispatch` + `environment:` approval:**
technically feasible (the repo already gates `promote-storefronts.yml` behind
`environment: production`; the old `release.yml` was retired in #572), but it forces the Admin-vault-SA and delete-token
expansions above. Revisit only if the reminder proves insufficient *and* a
scoped, delete-only, QA-only DO token + an Admin-read SA scoped to *just* the
QA env's items can be minted — i.e. when least privilege can be preserved. Until
then, local + reminder is the least-privilege answer.

**Confirm with:** CEO / Josh (spend + credential-placement call). Tracked on
GOL-2326.

---

## Verification

- **train-up dry-run:** `make qa-l3-plan` (read-only `terraform plan`). The same
  plan runs green in CI on every `terraform-drift.yml` execution against this
  exact state, so the path is continuously proven.
- **train-teardown dry-run:** run `scripts/qa-l3-teardown.sh compute` and enter
  anything other than `destroy-qa-l3-compute` at the prompt — it aborts without
  calling terraform. That typed-confirm IS the safe dry-run.
- **reminder:** `gh workflow run release-train-reminder.yml -f leg=up` (or
  `down`) posts a test embed to the ops Discord channel immediately.

---

## Gate: Discord calendar env + `grove_calendar` (Train #5, GOL-3831)

Train #5 ships `grove_calendar` (grove-odoo-modules#395 phase B, GOL-3830): the
Monday "Coming up" Discord digest of public `calendar.event` rows, and phase D
native Discord scheduled events (Josh ruled 2026-11-08: all phases ride Train #5). Phase C (this repo) is the plumbing:
compose passthrough for `DISCORD_EVENTS_WEBHOOK_URL`, `DISCORD_BOT_TOKEN`,
`DISCORD_GUILD_ID`, `GROVE_EVENTS_WINDOW_DAYS`, `GROVE_EVENTS_DEFAULT_ROOM`
on prod + QA, `grove_calendar` in both `AUTO_UPGRADE_MODULES` lists, the prod
TF chain (vars → `odoo.tf` → cloud-init `.env`) so a rebuild reproduces promote
day, and the promote-day script for the live box. The hand-installed core
module `google_calendar` (phase A, Josh) is tracked in
[`prod-hand-installed-core-modules.md`](prod-hand-installed-core-modules.md).

**Merge order.** Both compose files add `grove_calendar` to
`AUTO_UPGRADE_MODULES`. QA git-sync floats grove-odoo-modules `main` unless the
train pins it (see "Pinned QA" above), so a QA
train-up on a ref that lacks `grove_calendar/__manifest__.py` crash-loops
odoo on the boot `--init`. Merge the odoocker phase C PR only **after** the
module is on grove-odoo-modules `main`.

```bash
# 0. Done 2026-11-08 (GOL-3829): DISCORD_EVENTS_WEBHOOK_URL, DISCORD_BOT_TOKEN and
#    DISCORD_GUILD_ID exist on op://Grove Prod/odoocker; all three refs are active
#    in scripts/prod-discord-events.env.op and production/.env.op.

# 1. Any time, read-only: three-point report (.env / deployed compose / odoo
#    process env) for the five keys + whether grove_calendar is in the list.
#    Expect "provided (N chars), will be written" for all three secrets.
#    exit 0 = converged, 2 = pending.
op run --env-file=scripts/prod-discord-events.env.op -- scripts/prod-discord-events-apply.sh

# 2. Wed, promote day, BEFORE Leg B. TARGET_REF = the grove-odoo-modules sha you
#    are about to promote; the script refuses to append grove_calendar unless
#    `gh api` proves that sha carries grove_calendar/__manifest__.py.
TARGET_REF=<gom 40-char sha> \
  op run --env-file=scripts/prod-discord-events.env.op -- scripts/prod-discord-events-apply.sh --apply

# 3. Leg B as usual. The revision advance runs --init on the new list, which is
#    what installs grove_calendar (and its `calendar` dependency).
TARGET_REF=<same sha> CONFIRM=PROMOTE scripts/prod-modules-promote.sh

# 4. Josh, in Odoo: tick "publishes to Discord" on his user. That switch is what
#    starts the first live phase D sync -- QA never exercises phase D (no bot
#    token, no Google pairing), so prod is the first run. Watch the guild's
#    Events tab and the odoo log for grove.calendar.discord.
#
# Escape hatch, any later time: SKIP_MODULE=1 re-runs step 2 for env lines only
# (e.g. a rotated bot token) without touching AUTO_UPGRADE_MODULES.
```

### Rider: `grove_schedule_f` auto-install (farm books)

> **Done at Train #6 (2026-12-02).** `grove_schedule_f` 19.0.1.0.0 is installed
> on prod, the live `ADDONS_PATH` carries `third-party-addons`, and the live
> compose `AUTO_UPGRADE_MODULES` is
> `grove_headless,grove_support,grove_calendar,grove_schedule_f`. Do not run
> this rider again for `grove_schedule_f`. The text below is kept as the
> pattern for the next module that needs image addons (`MODULE=` /
> `REQUIRE_ADDONS=` on the same script).

`grove_schedule_f` (grove-odoo-modules#390) is in both `AUTO_UPGRADE_MODULES`
lists in this repo. **It was not installed on prod at the Train #5 promote
(2026-11-18)**, and the committed config does not put its dependencies where
Odoo looks: the module's OCA dependencies (`account_reconcile_oca`,
`account_statement_import_sheet_file`) are baked into the image under
`/usr/lib/python3/dist-packages/odoo/third-party-addons`
(`docker-odoo.yml` `THIRD_PARTY_ADDONS`), and until GOL-3939 the cloud-init
templates rendered
`ADDONS_PATH=/usr/lib/python3/dist-packages/odoo/addons,/workspace/current`,
which does not include that directory. With the module in the list and its
dependencies off the path, the boot `--init` fails and the entrypoint turns
that into a restart loop: that is what took QA down on 2026-11-16 until the
line was edited by hand. The templates now carry the directory
(`scripts/test_addons_path_third_party.py` keeps them and the image smoke in
step), so a QA train-up installs the module. **The live prod box is not
covered by that**: its `.env` only changes through
`scripts/prod-odoo-image-apply.sh` (see "Odoo image step" below), which must
run before this rider. The script below still checks the dependencies against
the running container's addons path before it writes anything.

```bash
# Any time, read-only. exit 0 = already in the list, 2 = pending or refused.
scripts/prod-auto-upgrade-add.sh

# Promote day, between step 1 and step 2 above. NO_RECREATE=1 because step 2
# recreates odoo right after.
NO_RECREATE=1 TARGET_REF=<gom 40-char sha> scripts/prod-auto-upgrade-add.sh --apply
```

If the report says `REFUSED. The running image lacks: ...`, either the box runs
an image older than #986 or (the Train #5 case) the addons are in the image but
not on `ADDONS_PATH`: the "Odoo image step" below has not run on this box.
Skip the rider: the promote is unaffected, and the books module is installed
later (after the image step) with the same script followed by
`scripts/module-upgrade.sh`, or by hand in Apps.

**Image addons (Train #7, GOL-4179).** `account_statement_import_online`,
`account_statement_import_online_stripe` and `account_asset_management` are OCA
addons that ship in the image, not in grove-odoo-modules. Append them with
`MODULE_SOURCE=image`: gate 1 is skipped (no `TARGET_REF`), and gate 2 checks
that each module's own directory is in the running container. Run them at the
same point, before Leg B:

```bash
for M in account_statement_import_online account_statement_import_online_stripe; do
  MODULE=$M MODULE_SOURCE=image REQUIRE_ADDONS="" NO_RECREATE=1 \
    scripts/prod-auto-upgrade-add.sh --apply
done
# last one recreates odoo (drop the recreate with NO_RECREATE=1 only if
# step 2 runs right after and recreates it anyway)
MODULE=account_asset_management MODULE_SOURCE=image \
  REQUIRE_ADDONS="report_xlsx_helper" scripts/prod-auto-upgrade-add.sh --apply
```

Check after Leg B: all three show **Installed** in Apps, and
`seed_asset_profiles.py --dry-run` (grove-odoo-modules `scripts/`) exits 0.

Why step 2 comes first: the recreate it performs happens on the *current*
modules revision, so the entrypoint's marker says "unchanged" and no upgrade
runs; Leg B then advances the pin and the rev-gated pass picks up the longer
list. If the steps were swapped, `grove_calendar` would sit in the list with
nothing to trigger its install until the next train — the recovery is
`scripts/module-upgrade.sh` (clears the marker, restarts odoo).

**QA.** `DISCORD_EVENTS_WEBHOOK_URL` is wired to the QA ops channel through TF
var `discord_events_webhook_url` (`qa-app-platform/.env.op`), so the Monday
digest is visible during the QA window. `DISCORD_BOT_TOKEN` and
`DISCORD_GUILD_ID` are **never** written on QA: the passthrough exists, the
values do not, so the events cron logs once at INFO and QA can never create
scheduled events on the real server. First live check after promote (spec
Rollout): Josh marks the Nov 27 co-op meeting Public in Gmail, confirms it
appears in Odoo with Privacy: Public, and the Monday 11-23 digest lists it.

**Rollback.** The script backs up `/etc/grove/.env` and
`/etc/grove/docker-compose.yml` with a UTC stamp before writing and prints the
exact `cp` + `docker compose up -d --force-recreate --no-deps odoo` that undoes
the run. Removing `grove_calendar` from the list does not uninstall the module;
that is a separate, data-destroying Odoo action.

## Gate: nursery detach, checkout hold and books (Train #7, GOL-4185 / GOL-4191)

Train #7 (freeze Fri 2026-12-11, QA Mon 12-14, promote Wed 12-16, teardown Thu
12-17) carries `grove_schedule_f` 19.0.1.1.x. Its 19.0.1.1.0 post-migrate
detaches At The Grove Nursery from the farm (nursery only; woodworking stays a
branch) and it runs **inside Leg B**, because `grove_schedule_f` is already in
prod `AUTO_UPGRADE_MODULES`. Between that detach and the nursery books
bootstrap a nursery Stripe payment can be captured and fail to post in Odoo.
The steps below bracket Leg B for this train only. The authorities are
`RUNBOOK-nursery-checkout-hold.md` (hold ON / verify / drain / OFF, and the
Cloudflare fallback) and grove-odoo-modules `docs/books-runbook.md` (the
`setup_books.py` runs); this section only fixes the order.

1. **Farm books, any time before promote day.** `setup_books.py --company farm`
   does not need the detach (books runbook section 2). Dry-run first.
2. **Riders, before Leg B** (same point as the other compose edits above):
   the three image addons under "Image addons (Train #7, GOL-4179)", and
   `grove_ops` if the go/no-go puts it on this train:

   ```bash
   # read-only report first
   MODULE=grove_ops REQUIRE_ADDONS="hr_timesheet_sheet project_milestone_status project_timeline project_task_code project_task_pull_request project_hr_expense_analytic account_budget_oca"      scripts/prod-auto-upgrade-add.sh
   # then, with the gom sha being promoted
   MODULE=grove_ops REQUIRE_ADDONS="hr_timesheet_sheet project_milestone_status project_timeline project_task_code project_task_pull_request project_hr_expense_analytic account_budget_oca"      NO_RECREATE=1 TARGET_REF=<gom 40-char sha> scripts/prod-auto-upgrade-add.sh --apply
   ```

   `REQUIRE_ADDONS` is the OCA part of `grove_ops/__manifest__.py` `depends`
   at gom `main`; all seven are in `odoo/third-party-addons.txt`. The script
   refuses if the running prod image lacks any of them (then the image step
   below has to run first). `grove_ops` is in the QA compose
   `AUTO_UPGRADE_MODULES` but **not** in
   `infra/terraform/environments/production/compose/docker-compose.odoo.yml`
   as of 2026-12-11, and the live prod compose is a hand copy, so without this
   rider Leg B does not install it. Drop `NO_RECREATE=1` on whichever rider
   runs last unless another step recreates odoo right after.
3. **Hold ON before Leg B.** The storefront gate (grove-sites#1336) is not in
   the Train #6 prod image `2bd9dd43`, so under the normal order (Leg B then
   Leg A) `CHECKOUT_HOLD` does nothing when the detach runs. Use the order the
   go/no-go recorded on the Train #7 manifest: either Leg A first, then flag
   ON, verify curls and drain open Stripe sessions, then Leg B; or the normal
   order with the Cloudflare WAF rule in place before Leg B.
4. **Leg B.** Then confirm nursery `parent_id` is NULL.
5. **Nursery books, hold still ON.** `setup_books.py --company nursery`
   (dry-run first). It provisions the nursery's own technical accounts,
   journals and WV taxes, re-points the nursery Stripe provider to the
   nursery `STRP` journal, and moves that provider's payment method line off
   the farm's Outstanding Receipts account (gom#473, gom#475).

   **Run the script from a commit that includes gom#477** (`84d6307`, merged
   2026-12-13). From there it re-points the nursery provider in any state, so
   provider 24 can stay `disabled` during the run, and it exits 1 if the nursery
   payment routing is still wrong at the end. Go on only when it exits 0 and the
   output shows `REPOINT provider 24`. Earlier commits, including the module pin
   `ba9d67c0`, skip a provider that is not `enabled` without an error. The script
   is an operator script, so using a later commit does not move the module pin.
   The full step order, including when provider 24 goes back to `enabled`, is on
   GOL-4097.

   **Then check the routing yourself, read-only (step 6b on the Train #7
   manifest).** Over XML-RPC (prod read recipe, uid 12), all of these must hold:

   1. Provider 24's `journal_id.company_id` is 3 (a nursery journal).
   2. Every `account.payment.method.line` on a nursery journal has an empty
      `payment_account_id`, or one that is **both**:
      - **the right company:** company 3 is in the account's `company_ids`; and
      - **the right kind:** `account_type == 'asset_current'` and
        `reconcile == True`, and it is **not** any journal's
        `default_account_id` or `suspense_account_id`.

   The company check alone is not enough. At Train #7 (2026-12-21) the nursery
   Stripe line debited "Square clearing" (code `101403`), the `default_account_id`
   of the nursery `SQR` journal. That account is on company 3, so a company-only
   check passed while Stripe receipts were landing in a bank clearing account
   (GOL-4368). Run `setup_books.py` from a commit with gom#496 or later: its
   built-in check applies the same kind rule (`is_outstanding_account`). The
   books gate (`scripts/books-gate.py`, check 5) applies it on a prod clone. If
   any check fails, stop with the hold ON and provider 24 `disabled`, and
   escalate to Ada.
6. **Hold OFF** only after step 5 is clean. Do not run `promote-storefronts.yml`
   or any other nursery-app apply while the hold is ON: those use `main`,
   where `nursery_checkout_hold` is `false`.

**Valkey on Leg A (superseded 2027-01: the default is now `[]`, cache off and no cluster; see `production/valkey.tf`).** `storefront_cache_apps` on `main` then defaulted to all four
storefronts (#1079). The default before #1079 was goldberry and nursery, which is what the Train #6
promote and the step-2 targeted apply left on prod (not re-read from the live
apps for this note); the Train #7 `promote-storefronts.yml` run applies `main`, so ggg and hub
get `VALKEY_URL` + `GROVE_CACHE_NAMESPACE` at that promote. Rollback is
removing the app from the set (the variable's description has the detail).

## Odoo image step (Train #6, GOL-3939)

> **Done at Train #6 (2026-12-02).** Prod runs
> `ghcr.io/goldberry-playground/grove-odoo:07a3bbe0268dd46a5c33d21b98ba6179d9300f0f`
> (Odoo 19.0-20261102), and `odoo_image_tag` in `production/variables.tf` is
> pinned to it (#1054), no longer `latest`. The "Measured 2026-11-19" figures
> below are the state before that run. **A train that does not move the Odoo
> image skips this whole section**; run the script only with a new `IMAGE_TAG`
> and the digest QA was gated on.

Module promotes (Leg B) never change the Odoo **image**. Terraform ignores
`user_data` on the prod droplet, so `var.odoo_image_tag` and the cloud-init
`ADDONS_PATH` line only reach a rebuilt box; the running one keeps whatever
`ODOO_TAG=latest` resolved to when it was built. Measured 2026-11-19: prod
serves base `19.0-20260513` while `main` builds `19.0-20261102` (#997) with the
OCA accounting addons (#986). `scripts/prod-odoo-image-apply.sh` is the one
path that moves a live box: digest-gated pull, `.env` pin + `ADDONS_PATH`,
recreate, `-u all`, verify, automatic return to the old image on failure.

The image is identified by **two** values, both recorded in the manifest at the
freeze: the odoocker commit sha `docker-odoo.yml` pushed as the tag, and the
registry digest of that tag (the script header shows the `curl` that reads it).
The digest QA was gated on is the only one prod will accept.

```bash
# 0. Fri freeze: record <sha> + <digest> in the manifest (`odoo_image_tag` row).

# 1. Mon train-up: pin QA to the same tag, with the other three pins.
TF_VAR_odoo_image_tag=<odoocker sha> TF_VAR_custom_modules_ref=... make train-up

# 2. Mon, BEFORE qa-module-upgrade.sh: the rehearsal. QA Managed PG survives
#    teardown, so its DB still carries the old base's module data; FORCE_UPGRADE
#    runs the pass even though train-up already put the box on the pinned tag.
#    Read the check output first: it lists the Stripe providers and whether each
#    has a webhook secret (#997: payment_stripe answers a webhook 403 without one).
export PROD_HOST=root@odoo.qa.gatheringatthegrove.com IMAGE_TAG=<sha> EXPECT_DIGEST=sha256:<...>
scripts/prod-odoo-image-apply.sh
FORCE_UPGRADE=1 scripts/prod-odoo-image-apply.sh --apply
#    Clean = exit 0 with "0 CRITICAL, 0 ERROR". Any ERROR line is a finding: fix
#    it, or record it in the manifest and carry MAX_ERROR_LINES=<n> to prod.
#    Then the normal gate (steps 1-2c above) runs on the new image.

# 3. Wed, promote day, FIRST (before the Discord/schedule_f compose edits and
#    Leg B). Unset PROD_HOST so the default alias applies. Odoo is down for the
#    length of the pass; the QA run tells you how long.
unset PROD_HOST
scripts/prod-odoo-image-apply.sh            # read-only; note the Stripe provider lines
scripts/prod-odoo-image-apply.sh --apply    # prints the PITR point + the rollback lines
```

Rollback: the script tags the image the box was running as
`grove-odoo:rollback-<stamp>` and keeps `.env.bak.<stamp>`; a failed recreate,
pass or health check puts the box back on that tag by itself, and the printed
"Rollback by hand" lines do the same later. The DB does not roll back with the
image. Old 19.0 code on a partly upgraded 19.0 DB normally serves; if checkout
or the backend disagrees, restore Managed PG to the printed PITR point (7-day
window) and say so on the train issue.

After a clean prod run, set `odoo_image_tag` in
`infra/terraform/environments/production` to the same sha in a reviewed PR, so
the next rebuild does not go back to the previous pin (Train #6: #1054).

## Gate: live ZIP shipping quotes (planned for Train #6, carried to Train #7; GOL-3927 / GOL-3930)

> **Not run at Train #6.** The client and the
> `grove_headless.zip_live_quotes_enabled` flag (grove-odoo-modules#437) are
> not in the Train #6 prod pin `5948f959`; they are a Train #7 carry-in
> (manifest GOL-4097). The wiring half below (#1039) is merged and takes effect
> at the next QA train-up or prod rebuild.

Checkout can price each box from Pirate Ship's keyless `RatesQuery` behind
`grove_headless.zip_live_quotes_enabled` (default **off**; spec
`grove-odoo-modules/docs/superpowers/specs/2026-10-14-live-zip-shipping-design.md`).
The flag ships off and Josh flips it on prod after promote, so this gate runs
with the flag turned **on by hand on QA only**.

**Wiring (codified).** Alerts post to `DISCORD_SHIPPING_WEBHOOK_URL`, falling
back to ORDERS, then OPS. The compose passthrough has existed on both stacks
since #967; cloud-init now renders the value from TF var
`discord_shipping_webhook_url` (`op://Grove Prod/odoocker/DISCORD_SHIPPING_WEBHOOK_URL`
in both `.env.op` files), so train-up brings QA up with it and a prod rebuild
reproduces it. QA posts land in the real shipping channel with the QA instance
tag. The weekly `pirateship-query-drift` workflow in grove-odoo-modules watches
the pinned hash against upstream.

Run on the QA stack, in this order:

```bash
# 0. The webhook reached the odoo process (expect a non-zero count, ~122).
ssh <qa-odoo> 'cd /etc/grove && docker compose --env-file .env exec -T odoo printenv DISCORD_SHIPPING_WEBHOOK_URL | wc -c'
```

1. **Flag off = no change.** With the parameter unset, a tree checkout charges
   the same shipping as prod does today for that ZIP (code zone table).
2. **Flag on.** Settings -> Technical -> System Parameters, set
   `grove_headless.zip_live_quotes_enabled` = `True`.
3. **Rural and urban quote.** One checkout to a rural ZIP (26651, carries the
   UPS Delivery Area surcharge) and one to an urban ZIP (28401). Each order's
   shipping line equals the pirateship.com/rates calculator for the same box
   and weight **+ $2.50**, and the order shows `grove_shipping_source` = `live`.
4. **Forced fallback.** Point the client at a dead host, then check out again
   to a ZIP that has no cached quote (the cache holds a quote for 24 h):

   ```bash
   ssh <qa-odoo> 'cd /etc/grove && docker compose --env-file .env exec -T -u root odoo sh -c "echo 127.0.0.1 ship.pirateship.com >> /etc/hosts"'
   ```

   The checkout completes, the order records the fallback level (`zip_area`
   once the area table is seeded, else `zone`) and a fallback reason.
5. **Fallback alert.** Five or more box quotes inside an hour with more than
   20% of them fallbacks post **one** message to the shipping channel, tagged
   as QA. Further fallbacks inside the same hour do not post again.
6. **Undo the dead host.** `docker compose --env-file .env up -d --force-recreate odoo`
   (a recreated container gets a fresh `/etc/hosts`), then one more live
   checkout to prove quotes are back.
7. **Drift watch.** In grove-odoo-modules, dispatch `pirateship-query-drift`
   with `expected_hash` = 64 zeros: the run opens the `pirateship-query-drift`
   issue and pings Discord. Dispatch it again with no input: the run is green
   and closes the issue.

**Promote day.** Nothing to apply for this gate: the flag stays off through
Leg B. Before Josh flips it on prod, confirm the live box still carries the
webhook (it was set by hand on 2026-10-30; cloud-init only covers a rebuild):

```bash
ssh grove-prod-odoo 'cd /etc/grove && docker compose --env-file .env exec -T odoo printenv DISCORD_SHIPPING_WEBHOOK_URL | wc -c'
```

A count of 0 or 1 means the alerts would land in the orders channel instead;
they are not lost. Then set `grove_headless.zip_live_quotes_enabled` = `True`
and watch the shipping channel for a day.

**Rollback.** Unset the parameter (or set it to `0`). Checkout is back on the
code zone table on the next request; no deploy. A retired persisted query does
this on its own and posts once a day until the hash is updated.

## Gate: newsletter bulk mail servers (Train #4, GOL-3455 / GOL-3454)

Train #4 brings `mass_mailing` into `grove_headless` (gom#363): Odoo Email
Marketing becomes the newsletter list of record. Bulk mail must go out on the
per-brand Mailgun `news.<domain>` domains, never on the transactional
`send.gatheringatthegrove.com` server. The four `ir.mail_server` rows that make
that happen are declared, not clicked:

```bash
# 0. ONCE, Josh, before the train: mint + store the four SMTP logins on 1P (dry-run first)
scripts/mailgun-mint-news-smtp-creds.sh
scripts/mailgun-mint-news-smtp-creds.sh --apply

# 1. Mon, after train-up and the module upgrade (mass_mailing now installed) — idempotent
op run --env-file=scripts/newsletter-mail-servers.env.op -- \
  python3 scripts/prod-reconfig.py --target qa \
    --spec scripts/newsletter-mail-servers.spec.json --apply

# 2. QA gate 10 (manifest): one test mailing per brand From `…@news.<domain>` to a
#    seed address — headers must show `d=news.<domain>`; an order receipt sent in
#    the same window must still show `d=send.gatheringatthegrove.com`.

# 3. Wed, after promote — verify prod with the PROD env file (never override the
#    QA file's ODOO_* vars: `op run --env-file` values win over the shell, so an
#    override silently keeps talking to QA — measured 2026-11-07)
PROD_RECONFIG_CONFIRM=yes op run --env-file=scripts/newsletter-mail-servers.prod.env.op -- \
  python3 scripts/prod-reconfig.py --target prod \
    --spec scripts/newsletter-mail-servers.spec.json --check

# 3b. If step 3 exits 2 with "exactly one active bulk server per brand" count=0 the
#     rows never reached prod (Train #4 case: the QA leg was skipped, QA torn down
#     2026-11-05, promoted DB had no news rows). Apply on prod directly — same spec,
#     idempotent, board approval on the GOL-3455 thread, Josh's own key (the
#     `Odoo - Prod Drift Readonly` item in the prod env file is for reads only).
#     Swap the key line on the fly; a shell `ODOO_API_KEY=…` would be overridden
#     by the env file, and `${VAR:-op://Grove Prod/…}` defaults fail op's dotenv
#     parser on the vault-name space (both measured 2026-11-07):
PROD_RECONFIG_CONFIRM=yes op run \
  --env-file=<(sed 's#^ODOO_API_KEY=.*#ODOO_API_KEY="op://Grove Prod/<josh prod odoo item>/credential"#' \
                 scripts/newsletter-mail-servers.prod.env.op) -- \
  python3 scripts/prod-reconfig.py --target prod \
    --spec scripts/newsletter-mail-servers.spec.json --apply
#     Then re-run step 3: exit 0. Do not send any newsletter from prod before that.
```

Exit `0` = post-conditions hold, `2` = an assertion failed (transactional server
missing/archived, a bulk row below sequence 20, a bulk row without a login),
`1` = auth/spec/guard error. The spec carries `allowed_targets`; the promotion
spec `prod-reconfig.spec.example.json` now refuses `--target qa` for the same
reason in reverse (it rewrites `web.base.url` to prod).

**Hold rule.** If step 1 cannot run because the 1P fields are missing, the
newsletter line item comes OUT of the Train #4 QA gate list but the train
itself still rolls — the rows are additive and nothing else depends on them.
Details and rationale: `RUNBOOK-mailgun-transactional-email.md` → "Bulk
newsletter sending domains".

## Gate: shop-departments backward compatibility (Train #2, GOL-2584 / GOL-2744)

grove-odoo-modules **#299** restructures `product.public.category` in place —
backfills `grove_slug`, renames one category, reparents the orchard categories
under a new "Orchard & food forest" department root and creates coming-soon
children. The **storefront shipping in Train #2 predates all of that**: it
browses with five hardcoded slugs in
`grove-sites/apps/nursery/data/categories.ts` and matches them against
`product.categories[].slug`. So the backend can silently unhook every pill on
`/shop` while every check stays green. The storefront half (GOL-2745, #892)
rides Train #3.

`scripts/verify-shop-departments-compat.py` turns that into a before/after gate
against the **public** API — no Odoo login, no 1Password, no SSH, so it runs in
CI, on the agent plane, or from a laptop mid-window.

```bash
# 1. BEFORE `scripts/qa-module-upgrade.sh grove_headless`
python3 scripts/verify-shop-departments-compat.py snapshot \
  --base-url https://odoo.qa.gatheringatthegrove.com \
  --out /tmp/qa-cats-before.json

# 2. run the upgrade as usual (RUNBOOK-qa-module-upgrade.md)

# 3. AFTER. The Guilds rename is the ONE intentional slug change; declare it.
python3 scripts/verify-shop-departments-compat.py verify \
  --base-url https://odoo.qa.gatheringatthegrove.com \
  --baseline /tmp/qa-cats-before.json \
  --allow-slug-change food-forest-packages=guilds
```

Exit `0` = compatible, `2` = regression (each problem printed), `1` =
transport/usage. It asserts: no pre-upgrade category disappears; every slug
still resolves to the same category unless declared; each category holds the
same product ids; each of the five hardcoded pills returns the same count
through the server-side `?cat=` filter; and one PDP per category still answers
200 with its own id.

**Hold rule.** A non-zero exit means #299 comes OUT of the bundle — pin
`custom_modules_ref` to the commit before it (`dd8bf32`, the #298 merge) rather
than debugging inside the window.

### What is already known, without QA (verified against live prod 2026-09-30)

Prod carries exactly seven public categories, ids 1-7, and their names slugify
to exactly the five slugs the storefront hardcodes:

| id | name | slugify(name) | published | after #299 |
|----|------|---------------|-----------|------------|
| 1 | Fruit Trees | `fruit-trees` | 10 | unchanged slug, reparented |
| 2 | Native | `native` | 5 | unchanged slug, reparented |
| 3 | Nut Trees | `nut-trees` | 1 | unchanged slug, reparented |
| 4 | Berry & Nut Shrubs | `berry-nut-shrubs` | 1 | unchanged slug, reparented |
| 5 | Fruiting Vines | `fruiting-vines` | 0 | unchanged slug, reparented |
| 6 | Food Forest Packages | `food-forest-packages` | 5 | **renamed Guilds, re-slugged `guilds`** |
| 7 | Mycoforestry | `mycoforestry` | 0 | unchanged slug, becomes a coming-soon department |

Reparenting is invisible to the storefront because `?cat=` resolves an **exact**
slug (non-recursive) and the pills count client-side off `product.categories`,
which the migration never touches. No category is ever unlinked, so all seven
ids survive.

**The one real break is category 6.** `_backfill_public_slugs` preserves its
URL as `food-forest-packages`, then step 2 immediately overwrites it with
`guilds`. `/shop?cat=food-forest-packages` serves 5 products on prod today and
will serve 0 after promote. Nothing in grove-sites links it (the pills are the
other five), so the blast radius is bookmarks and anything indexed — accepted
as an intentional, declared change, not a defect. If Josh wants it preserved,
the cheap fixes are (a) leave `grove_slug = food-forest-packages` and resolve
the Guilds collection by `grove_node_kind` instead of slug, or (b) a Cloudflare
redirect rule on the query string.
