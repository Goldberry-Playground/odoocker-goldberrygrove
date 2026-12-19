# Runbook: App Platform secret envs as type SECRET (GOL-4314)

**Why:** the storefront apps (`grove-{hub,goldberry,ggg,nursery}-{qa,prod}`,
`grove-consult-prod`) held their secrets as `GENERAL` envs, so any DO token with
app read scope, and any dashboard user, could read them in cleartext.
Josh chose option A on 2026-12-18: switch them to `SECRET` and pass the
`EV[...]` ciphertext back to Terraform, so plans stay clean.

How it works: `infra/terraform/environments/<env>/secret-envs.tf` (header comment).

| piece | where |
|---|---|
| switch | `var.storefront_secret_envs` (QA default `true`, prod default `false` until the pilot passes) |
| stored ciphertexts | `var.app_secret_ciphertexts`, prod from `op://Grove Prod/odoocker/APP_SECRET_CIPHERTEXTS_TF_JSON` (wired in the prod-flip PR) |
| capture | `scripts/capture_app_secret_ciphertexts.py` (prints names and counts only) |
| promote carry-through | `scripts/ci/hub-assets-env.sh` passes a `SECRET` env's `EV[...]` back unchanged |

Never print a value, a ciphertext, or a hash. Delete plan files after use;
they hold every secret.

## 1. QA pilot (first QA train-up after the merge)

QA apps are recreated every train, so QA does not store ciphertexts in
1Password. The pilot proves the round trip in one sitting:

1. Normal train-up apply. The QA apps come up with the secret envs as `SECRET`.
2. Check: `GET /v2/apps` shows `EV[...]` for every key in `secret-envs.tf`, and
   the storefronts pass the QA smoke (checkout, newsletter, revalidate).
3. Capture:
   `op run --env-file=.env.op -- python3 ../../../../scripts/capture_app_secret_ciphertexts.py --tf-dir . --out /tmp/qa-ct.json`
4. Re-plan with the ciphertexts:
   `TF_VAR_app_secret_ciphertexts="$(cat /tmp/qa-ct.json)" op run --env-file=.env.op -- terraform plan -target=digitalocean_app.hub -target='digitalocean_app.tenant'`
   **Pass = no env changes on the four apps.** Then `rm /tmp/qa-ct.json`.

## 2. Prod flip (its own PR, after the pilot; the apply needs Josh's yes)

**Josh, before that PR merges (one-time, 1 minute):** create the field the
workflows will read. An empty map is valid; the CI service account is
read-only, so this has to be you.

```
op item edit "odoocker" --vault "Grove Prod" 'APP_SECRET_CIPHERTEXTS_TF_JSON[password]={}'
```

The PR then sets `storefront_secret_envs = true` and maps the field in
`production/.env.op`, `prod-plan-guard.yml`, and `promote-storefronts.yml`.

1. Operator apply, targeted at the storefront apps + consult (same targets as
   promote-storefronts). Each app redeploys once.
2. Verify `EV[...]` on every key, and the prod storefronts serve (home, PDP,
   checkout session create, revalidate webhook).
3. Terra runs the capture (read-only access is enough) and hands Josh the file.
4. **Josh:**
   `op item edit "odoocker" --vault "Grove Prod" "APP_SECRET_CIPHERTEXTS_TF_JSON[password]=$(cat /tmp/prod-ct.json)" && rm /tmp/prod-ct.json`
5. prod-plan-guard on any PR now shows no env diff on the apps.

## 3. Rotate the prod ODOO_API_KEYs (Josh ruling 2026-12-18)

They were readable through the DO API while `GENERAL`. Do this after step 2.
It needs prod Odoo shell access (GOL-2956 / December credential window GOL-3802).

1. Mint new keys, old ones still active:
   `TENANTS=goldberry,ggg,nursery,hub scripts/mint_storefront_keys_shell.py`
   (consult falls back to the nursery key unless a `consult` key exists).
2. **Josh:** replace the values in `op://Grove Prod/odoocker/ODOO_API_KEYS_TF_JSON`.
3. Targeted apply. The hashes no longer match, so Terraform sends the new
   plaintext (as `SECRET`). Each app redeploys.
4. Verify authenticated storefront calls succeed (checkout, newsletter subscribe).
5. Revoke the old keys in Odoo (Settings → Users → API Keys).
6. Re-capture and have Josh update `APP_SECRET_CIPHERTEXTS_TF_JSON` (step 2.3–2.4).
   Until then, plans show one diff on the rotated keys. That is expected.

## 4. Rotate the grove-assets Spaces key (Josh ruling 2026-12-19)

This is the hub's `GROVE_ASSETS_KEY` / `GROVE_ASSETS_SECRET`. Do it after step 3,
with Josh's go on the day. Josh chose **not** to rotate `GROVE_ASSETS_OPTIMIZE_TOKEN`,
the revalidate/publish secrets, the Valkey password or the Discord webhooks.
Those only move to `SECRET`.

The key is `digitalocean_spaces_key.assets_rw` in `environments/assets`. It has
more than one consumer: prod hub, QA hub (same `Grove Infra` 1P item) and
`scripts/upload-assets.sh`. **Do not `-replace` it in place.** That resource
has no `create_before_destroy`, so the old key would be revoked before the hub
gets the new one, and asset uploads would 403 until the app re-apply finished.
Do it side by side instead:

1. PR in `environments/assets`: add `digitalocean_spaces_key.assets_rw_v2`
   (same bucket, `readwrite`) and its outputs. Apply. Both keys are now live.
2. **Josh:** write the v2 id and secret into `Grove Infra`
   `grove_assets_access_key_id` / `grove_assets_secret_key`
   (`terraform output -raw ...` piped straight into `op item edit`, never echoed).
3. Prod operator apply, targeted at `digitalocean_app.hub`. The hash no longer
   matches, so Terraform sends the new plaintext as `SECRET`. The hub redeploys.
   (The promote job carries the hub's live values through, so after this it
   carries the new `EV[...]`. No workflow change is needed.)
4. Verify: an authenticated `POST /api/assets/optimize` upload lands in the
   bucket and its CDN URL serves 200. Existing asset URLs are unaffected, since
   reads are public.
5. Re-capture the hub ciphertext, then Josh updates `APP_SECRET_CIPHERTEXTS_TF_JSON`
   (steps 2.3 and 2.4).
6. PR removing `assets_rw`, then apply. The old key is now revoked. QA picks up
   v2 on its next train-up, and `upload-assets.sh` reads it from 1P.

Rollback before step 6: put the old values back in 1P and re-apply the hub. The
old key is still live.

Rollback at any point: set `storefront_secret_envs = false` and apply.
The envs go back to plaintext with the same values.

## After an app is recreated

A ciphertext belongs to one app. If an app is recreated, the
`secret_ciphertexts_match_apps` check warns at plan time. Re-run the capture
and update the field before relying on a clean plan.
