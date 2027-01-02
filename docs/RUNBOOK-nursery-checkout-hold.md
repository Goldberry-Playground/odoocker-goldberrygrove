# Runbook: nursery checkout maintenance hold (GOL-4191)

> **Standing hold since 2027-01-01.** Nursery sales are paused (waitlist only)
> until Josh reopens them, so `nursery_checkout_hold` now defaults to `true` on
> `main` and every storefront promote keeps checkout off. The hold was applied
> to prod on 2027-01-02 00:41Z. To reopen: set the default back to `false`,
> merge, and promote. The rest of this runbook describes the short
> maintenance-window use the switch was built for.

A switch that pauses **nursery** checkout before any Stripe money moves. It
exists for the company-3 window in GOL-4185 / GOL-4021: after
`-u grove_schedule_f` detaches At The Grove Nursery (company 3) from the farm,
and before `setup_books.py --company nursery` gives it a chart, journals and a
company-3 Stripe journal. In that window a nursery Stripe payment can succeed
at Stripe while the Odoo `account.payment` post throws
(`The journal ... must belong to the same company`). That is money captured and
not reconciled. The hold stops the charge from starting.

| What | Where |
|---|---|
| Switch | `var.nursery_checkout_hold` (bool, default `false`), `infra/terraform/environments/production/variables.tf` |
| What it sets | `CHECKOUT_HOLD=1` (RUN_TIME) on `digitalocean_app.tenant["nursery"]` only (`apps.tf`) |
| What reads it | the grove-sites nursery app: `/api/checkout` and `/api/checkout/session` answer **503** `{"code":"checkout_paused"}` (seen from outside as **504** with `x-do-orig-status: 503`; see Verify ON) before calling Odoo, and the checkout page shows the paused copy with Pay disabled (grove-sites code, Ada) |
| Not affected | goldberry, GGG and hub apps (different resources), and the Odoo droplet |

**Why it lives on the storefront and not in Odoo (board ruling, Josh 12-04):** the
window includes an Odoo `-u` and restarts. A flag in Odoo (a system parameter, a
module setting or the odoo container env) could be cleared or reloaded by that
step. The nursery App Platform app is not touched by anything on the Odoo
droplet, so its env stays put through the whole window.

## When the window opens: at the Leg B promote, not a separate `-u`

`grove_schedule_f` is in prod `AUTO_UPGRADE_MODULES`
(`scripts/prod-modules-promote.sh`, pre-flight 4). The detach is its
19.0.1.1.0 post-migrate (gom#456), so it runs **as part of the Train #7 Leg B
promote** (`prod-modules-promote.sh`, Wed 2026-12-16). It does not wait for a
hand-run `-u`. That means:

- **Flag ON before the Leg B promote starts**, and confirm it with the verify
  curls.
- The normal promote order is Leg B (modules) **then** Leg A (storefronts). Under
  that order the gate code is not on prod yet when the detach runs. For Train #7,
  pick one of these:
  1. **Recommended:** promote **Leg A first** on 12-16, so the gate code is live.
     Then flag ON and drain. Then Leg B (the detach). Then the books steps. Then
     flag OFF. Leg A has no dependency on the new modules for this train;
     re-check this at go/no-go.
  2. Keep the normal order and use the **edge fallback** below for the window:
     put the CF WAF block rule in before Leg B, and delete it after the books
     steps.
- Whichever is used, the go/no-go (12-10) records the choice on the Train #7
  manifest (GOL-4097).

The same applies to QA: the Train #7 QA bring-up (12-14) runs the detach as
the modules come up. Turn the QA hold ON in the same apply as the bring-up, or
right after it, to rehearse.

## Before the window (once)

1. **The nursery image on prod must carry the gate.** Before the gate code ships,
   `CHECKOUT_HOLD` does nothing. Check the live tag first
   (`doctl apps list -o json | jq -r '.[] | select(.spec.name=="grove-nursery-prod") | .spec.services[0].image.tag'`).
   It must be at or after the grove-sites commit that added the gate.
2. **Rehearse it on QA** while QA is up. QA has the same switch,
   `var.nursery_checkout_hold` in `qa-app-platform`. Apply it with
   `-var nursery_checkout_hold=true`, targeted at the QA nursery app, then roll
   that app. Then work through the four checks under "Verify ON" below. Next,
   restart the QA odoo container (`docker compose ... restart odoo`, or the
   `-u` rehearsal) and check that the hold is **still** in force. This is the
   acceptance check for "survives an Odoo restart".

## Flag ON

Run from a clean checkout of `odoocker` `main`, with the same `.env.op` used
for other manual prod applies:

```bash
cd infra/terraform/environments/production
terraform init -backend-config=backend.hcl
op run --env-file=.env.op -- terraform plan  -target='digitalocean_app.tenant["nursery"]' -var nursery_checkout_hold=true
#   Expect exactly ONE change: digitalocean_app.tenant["nursery"] updated in place,
#   adding the CHECKOUT_HOLD env. If the plan also moves the image tag, STOP:
#   main's pin has drifted from prod; reconcile it first.
op run --env-file=.env.op -- terraform apply -target='digitalocean_app.tenant["nursery"]' -var nursery_checkout_hold=true
# A spec apply alone does not roll GHCR apps (GOL-1607 Lesson 1), so roll it:
doctl apps create-deployment "$(doctl apps list -o json | jq -r '.[] | select(.spec.name=="grove-nursery-prod") | .id')" --wait
```

The nursery app runs 2 instances and rolls them one at a time. Expect a few
minutes; the store stays up the whole time.

### Verify ON (all four checks before `-u grove_schedule_f`)

```bash
# 1. The paused answer. A fake body is fine; the hold answers before it validates.
curl -sS -D - -o /dev/null -X POST https://atthegrovenursery.com/api/checkout/session \
  -H 'Origin: https://atthegrovenursery.com' -H 'Content-Type: application/json' -d '{}' \
  | grep -i -E '^HTTP/|^x-do-orig-status|^retry-after'
#   -> HTTP/2 504, x-do-orig-status: 503, retry-after: 900
# 2. Same for the draft-order route:
curl -sS -D - -o /dev/null -X POST https://atthegrovenursery.com/api/checkout \
  -H 'Origin: https://atthegrovenursery.com' -H 'Content-Type: application/json' -d '{}' \
  | grep -i -E '^HTTP/|^x-do-orig-status|^retry-after'
#   -> HTTP/2 504, x-do-orig-status: 503, retry-after: 900
```

**From outside, the status is 504, not 503.** DigitalOcean's App Platform edge
rewrites the app's 503 to a 504 and may replace the `checkout_paused` body. The
app's own answer is in the headers: `x-do-orig-status: 503` and
`retry-after: 900`. Both headers on both routes = hold ON. A bare 504 **without**
`x-do-orig-status: 503` is a real gateway failure, not the hold. (Seen on the
Train #7 promote, 2026-12-21.)

3. Open `https://atthegrovenursery.com/checkout` with something in the cart. You
   should see the "nursery checkout is briefly paused" message and a disabled Pay
   button.
4. Open a farm or GGG checkout and check that it still gets to the Stripe page.
   Do not pay.

### Drain sessions opened before the flag

The hold stops **new** Stripe Checkout sessions. A shopper who reached Stripe's
hosted page just before the flag went on can still pay. A Checkout session
stays open for up to 24 h. In the nursery Stripe account, before
`-u grove_schedule_f`:

- Dashboard: Payments → Checkout sessions, filter **Open**. Expire each open one.
- Or with the API, using the nursery secret key:
  `GET /v1/checkout/sessions?status=open` and then
  `POST /v1/checkout/sessions/{id}/expire` for each one.

Zero open sessions means nothing can capture money in the window.

## The window

Do the GOL-4185 / GOL-4021 steps from the books runbook (grove-odoo-modules
`docs/books-runbook.md`):

- `-u grove_schedule_f`
- check that nursery `parent_id` IS NULL
- **cancel the synthetic `cart-flow` cart** on the nursery company before
  `setup_books.py`. The `cart-flow.hurl` journey adds a line to that day's
  "Synthetic Canary" draft cart about once a minute, so its total moves under
  the script's "every order total unchanged" guard. Find today's draft
  `sale.order` for the synthetic customer on company 3 and cancel it (Train #7:
  S11694, cancelled just before the run)
- the operator user needs `account.group_account_user` (on Train #7 no user had
  it; Josh's uid 8 was granted it on the day)
- `setup_books.py --company nursery`
- re-point the nursery Stripe provider and its payment method line to the company-3
  journal and account. `setup_books.py` does both, in any provider state, when run from a
  commit that includes gom#477; earlier commits skip a disabled provider without an error.
  See step 5 of the Train #7 gate in `RUNBOOK-release-train.md`
- a nursery test order posts clean: payment on a company-3 journal, tax not zero

The test order needs checkout. Run it from QA's rehearsal, or turn the hold off
only once the Stripe provider is re-pointed. Do not place a real-money test while
the hold is ON.

**Do not run `promote-storefronts.yml` or any other apply that targets the
nursery app during the window.** Those runs use `main`, where
`nursery_checkout_hold` is `false`, so they would quietly turn the hold off.

## Flag OFF

```bash
op run --env-file=.env.op -- terraform plan  -target='digitalocean_app.tenant["nursery"]'
#   Expect one in-place change on the nursery app: CHECKOUT_HOLD removed.
op run --env-file=.env.op -- terraform apply -target='digitalocean_app.tenant["nursery"]'
doctl apps create-deployment "$(doctl apps list -o json | jq -r '.[] | select(.spec.name=="grove-nursery-prod") | .id')" --wait
```

To verify, run the same two curls. Both should now return **400**, a validation
error for the empty body, with no `x-do-orig-status: 503` header. Then the checkout page should show no paused
copy and Pay should be enabled.

**Alert rule to change when the hold comes off for good.**
`rum-checkout-refusal-warning` (`openobserve/alerts.json`) does not count 503 or
504 on `/api/checkout` and `/api/checkout/session`, because a browser cannot
tell the hold from a real gateway error. Once nursery sales are open again,
remove `AND resource_status_code NOT IN (503, 504)` from its SQL, update
`test_the_checkout_hold_does_not_fire` in `scripts/test_rum_alert_rules.py`,
and run `make monitoring-setup` on `grove-obs`. For a short maintenance window
leave the rule alone.

## Rollback / failure

- **Books steps fail (setup_books or the Stripe re-point):** leave the hold
  **ON**. Nursery stays paused and no money is captured until it is fixed. The
  detach can stay in place safely (it is idempotent).
- **The flag-ON deploy fails, or the curls do not show `x-do-orig-status: 503`:** do **not** start
  `-u grove_schedule_f`. Use the edge fallback below, or put off the window.
- **Edge fallback (click-op, Josh, Cloudflare dashboard):** in the
  `atthegrovenursery.com` zone, go to Security → WAF → Custom rules and add a
  rule *"GOL-4191 nursery checkout hold"*. Expression:
  `(http.request.method eq "POST" and starts_with(http.request.uri.path, "/api/checkout"))`,
  action **Block**. This works at once and does not depend on the app image.
  The shopper sees a generic checkout error instead of the friendly copy. Delete
  the rule at flag-OFF time. It is not in Terraform because this root's
  Cloudflare token has no WAF edit scope (see `var.cloudflare_api_token`).
