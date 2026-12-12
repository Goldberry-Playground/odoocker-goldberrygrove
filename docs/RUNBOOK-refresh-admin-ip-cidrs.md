# RUNBOOK — refresh the operator SSH allowlist (`admin_ip_cidrs`)

**Owner:** DevOps (Terra) applies; Engineering (Ada) codifies. **Escalation:** CEO for the apply gate.
**Origin:** GOL-1842 — an ISP-rotated home IP closed port 22 on every Grove droplet for the CEO on launch day.

## When to use this

You (or the CEO) can no longer `ssh`/`scp` to a Grove droplet and the failure is a **connection timeout on port 22** (not `Permission denied`). That means the source address is not in the firewall allowlist — almost always because a home/office ISP rotated the public IP. Symptoms:

- `ssh -v root@<droplet>` hangs at `Connecting to <ip> port 22` then times out.
- Affected hosts share one allowlist, so it fails on **all** of them at once: `grove-prod-odoo`, `grove-prod-blogs`, `grove-obs`, `agenticos-droplet` (fenced by `grove-agent-plane-fw` since 2026-10-15), `grove-qa-l3-odoo`. (`grove-qa-l3-obs` was in this list until it was retired on 2026-09-29 under ADR-010 — it no longer exists, so do not go hunting for it. `grove-qa-l3-odoo` only exists inside a release-train window, so outside one the list is the other four hosts.) If it fails on only some of them, the firewalls have drifted apart: an append that was applied to one firewall and not the others, or a hand-added rule on one.

> **Not this runbook:** if you get `Permission denied (publickey)` you *reached* sshd — the allowlist is fine and it's a key problem. See "The key/hostname trap" below.

## The allowlist lives in code

`admin_ip_cidrs` is a `list(string)` consumed by every droplet SSH firewall **and** the managed-Postgres trusted-source rule. It is defined per environment:

- `infra/terraform/environments/production/variables.tf`
- `infra/terraform/environments/qa-app-platform/variables.tf`
- `infra/terraform/environments/observability/variables.tf` (grove-obs, GOL-2333). This env's operator-local `terraform.tfvars` must **not** set `admin_ip_cidrs`, because a tfvars value overrides the codified default. Apply here with `-target=digitalocean_firewall.obs`.

Terraform is **authoritative** over these firewalls. A rule added by hand in the DigitalOcean console (or via the DO API) is **silently removed by the next `terraform apply`**. So a hand-added rule is only ever a stopgap; the durable fix is to codify the address here.

## Procedure

### 1. Find your current public IPv4

```
curl -4 ifconfig.me
```

Append `/32`. Example: `173.84.140.152/32`.

### 2. (Optional, urgent) restore access out-of-band

If you're locked out *right now* and can't wait for a PR + apply, add an **additive** inbound TCP/22 rule for your `/32` on the droplet's firewall via the DO console/API. **This is a stopgap only** — record that you did it and still do step 3, or the next apply re-locks you.

### 3. Codify the address (durable fix)

Edit **all three** env `variables.tf` files. **Append** to the list default — do **not** replace the existing entries blind (a second operator may depend on one):

```hcl
# before (illustrative; read the real list from the file)
default = ["<existing-1>/32", "<existing-2>/32"]
# after — append the new address
default = ["<existing-1>/32", "<existing-2>/32", "<new>/32"]
```

Keep prod, QA and observability in step so the same machine reaches all of them. Open a PR.

### 4. Confirm it's an in-place update, not a replace

The `Prod plan must not destroy or replace a live resource` check (prod-plan-guard) **must be green** on the PR. Appending to an existing list default converges the firewall **in place**; that green check is the proof. If it's red, the change would destroy/replace a live firewall — stop and investigate before merging.

`Terraform fmt + validate` must also pass on all three envs.

### 5. Merge, then apply

Merge the PR. The codified list is not live until `terraform apply` runs against the environment (prod apply is board/CEO-gated — see GOL-1844). Apply **every** firewall that uses the list, not only the one you are locked out of: in `production` that is the Odoo, blogs and agent-plane firewalls and the managed-Postgres trusted sources; `observability` has its own. A hand-added stopgap rule from step 2 survives only until the next apply that includes that firewall.

> `promote-storefronts.yml` does **not** touch these firewalls. Its apply is `-target`ed to the storefront and consult apps only, so it neither applies a newly codified address nor strips a hand-added one. An untargeted prod apply, or a targeted apply of the firewall itself, does.

**QA:** the QA droplet and its firewall are created at each train-up from the `qa-app-platform` default. If your current address is not in that list before `make train-up`, the new QA box will refuse your SSH.

### 6. Verify the applied firewall matches the code

An apply that "succeeded" is not proof the allowlist is what the PR said — the
`observability` env drifted for weeks exactly this way (ADR-010). Assert live vs.
declared, read-only, no Terraform or state needed:

```
DO_TOKEN=<read-only DO token> \
  infra/terraform/environments/observability/scripts/check-firewall.sh
```

Exit 0 = live `grove-obs-fw` matches what the code declares; exit 1 prints each
drifting port with `MISSING` (declared, not live) vs. `UNEXPECTED` (live, not
declared); **exit 2 means the check itself could not run** — no token, the DO API
unreachable, no such firewall, or a variable it mirrors was renamed/lost its
default. Treat exit 2 as "unknown", never as "clean" and never as drift: the
nightly watcher retries exit 2 but never exit 1, so a broken check must not be
able to impersonate a drift page.

The script resolves each source list the way Terraform does — an assignment in
that env's `terraform.tfvars` **wins** over the `variables.tf` default — and
prints the provenance it used on its first line:

```
declared sources: admin<-variables.tf default  automation<-variables.tf default  ...
```

If that line says `admin<-terraform.tfvars`, a local tfvars value is shadowing
the codified default, and the tfvars value is what an apply will push. That
shadowing is precisely how `grove-obs-fw` drifted to the lone stale
`74.47.41.38/32` while prod and QA carried the rotated address, so the script
calls it out explicitly — fold the value into `variables.tf` and drop it from
tfvars.

The script reads that env's HCL, so it covers **grove-obs only** — prod and QA
are still verified by their own `terraform plan` being empty.

Regression tests for the exit-code contract and the precedence rule (no network,
no DO, no Terraform):

```
python3 scripts/test_obs_firewall_check.py
```

### 7. Prune stale addresses (housekeeping)

Once a rotated address is confirmed dead and no operator uses it, remove it from the list in a follow-up PR (same in-place check applies). Don't prune and add in the same panic — add first, prune later.

## The key/hostname trap

Reaching sshd but getting `Permission denied (publickey)` is **not** an allowlist problem. On the Grove droplets the authorized key is `grove-qa-admin` (see `odoo.tf` `ssh_keys`), and `~/.ssh/config` matches on **hostname, not IP** — so connecting by bare IP offers your default key instead. Force the right key explicitly:

```
ssh -i ~/.ssh/grove-qa-admin root@<droplet-ip>
scp -i ~/.ssh/grove-qa-admin <file> root@<droplet-ip>:/path
```

## Why not a gitignored tfvars / `TF_VAR_admin_ip_cidrs`

The address is kept in the checked-in `variables.tf` default (not a gitignored tfvars) on purpose: it makes the SSH rule reproducible purely from code (GOL-385) so a clean `terraform apply` never drops operator access. The tradeoff is that refreshing an IP is a code PR rather than a config edit — that PR is this runbook.
