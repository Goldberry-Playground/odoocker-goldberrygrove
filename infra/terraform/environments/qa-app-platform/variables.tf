# === Provider credentials (sensitive — TF_VAR_* via op run) ===

variable "do_token" {
  description = "DigitalOcean API token. Scopes: droplet, domain, ssh-key, firewall, database, app. From GoldberryGrove Infra / do_token. ALSO passed to the Odoo droplet's Caddy container via DO_API_TOKEN env for DNS-01 ACME challenge under the qa zone (domain:write covers this -- no extra scope needed)."
  type        = string
  sensitive   = true
}

variable "cloudflare_api_token" {
  description = "Cloudflare API token scoped to gatheringatthegrove.com with Zone:DNS:Edit. From GoldberryGrove Infra / cloudflare_api_token."
  type        = string
  sensitive   = true
}

# === Operator inputs ===

variable "admin_ip_cidrs" {
  description = "Operator IPv4 CIDRs for the SSH allowlist (Odoo droplet) and the Managed PG trusted-source rule. A LIST so more than one operator address can be authorised at once (GOL-1842) — an ISP-rotated IP no longer locks every operator out. Each entry is a `curl -4 ifconfig.me`/32. Codify a new address by appending it here, never as a hand-added DO rule (removed by the next apply)."
  type        = list(string)
  # 173.84.140.152/32 = Josh's ISP-rotated operator address, kept in step with
  # production so the same machine reaches QA droplets too (GOL-1842).
  # 173.84.141.217/32 = the 2026-10-23 rotation, appended in step with prod.
  # 97.102.229.40/32: Josh's travel address for the Train #6 promote
  # (2026-12-02). Appended per docs/RUNBOOK-refresh-admin-ip-cidrs.md; prune
  # it once he is back on a listed address.
  # 173.80.209.106/32: the operator's address on 2026-12-16 (Train #7 promote
  # day), appended in all three environments.
  default = ["74.47.41.38/32", "173.84.140.152/32", "173.84.141.217/32", "97.102.229.40/32", "173.80.209.106/32"]
  validation {
    condition     = length(var.admin_ip_cidrs) > 0 && alltrue([for c in var.admin_ip_cidrs : can(regex("^[0-9.]+/[0-9]+$", c))])
    error_message = "admin_ip_cidrs must be a non-empty list of IPv4 CIDRs like [\"74.47.41.38/32\"]."
  }
}

variable "ci_ssh_public_key" {
  description = "LONG-LIVED CI SSH public key for the Odoo droplet. Same key + same long-lived rationale as the monolith QA env (var.ci_ssh_public_key in environments/qa/variables.tf): stable string => TF state stable => no replace => deploy token doesn't need ssh_key:delete scope."
  type        = string
  default     = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINZChrLuSKoa9YVmXJ+Mnu599sypAjQRLTQy698R5gdR grove-qa-ci@long-lived-20260624"
}

# === Layout (have defaults; override only if migrating zones/regions) ===

variable "cloudflare_zone_name" {
  description = "Apex zone managed in Cloudflare that delegates the QA subdomain to DO. Must be active in Cloudflare."
  type        = string
  default     = "gatheringatthegrove.com"
}

variable "qa_subdomain" {
  description = "Subdomain under the apex zone. Final FQDN is <qa_subdomain>.<cloudflare_zone_name>. Was `qa-l3` during the ADR-007 parallel-cutover window; flipped to plain `qa` at the accelerated Phase 4 cutover (2026-07-04) once the monolith env released the qa zone. Changing this re-keys EVERYTHING: the delegated zone, NS records, App Platform domains, droplet DNS + Caddy vhosts (droplet replacements!) -- treat as a migration, not a knob."
  type        = string
  default     = "qa"
}

variable "region" {
  description = "DigitalOcean region. Must match the Managed PG region for private-network connectivity (DO Managed DB is regional, not multi-region) AND match grove-tf-state's region for backend latency."
  type        = string
  default     = "nyc3"
}

# === Odoo droplet ===

variable "odoo_droplet_size" {
  description = "Tiny droplet for Odoo only (no frontends, no Postgres). 1 vCPU / 2 GB is the smallest shape that comfortably runs Odoo 19 + workers. Pinned to the -intel slug (~$14/mo while running) because nyc3 refused the generic s-1vcpu-2gb at Train #2 QA-up even though /v2/sizes still lists it (GOL-2735); override with TF_VAR_odoo_droplet_size if that changes. The full QA monolith uses s-2vcpu-4gb because it also runs PG + 4 frontends — Level 3 offloads those, so this can drop to half the size."
  type        = string
  default     = "s-1vcpu-2gb-intel"
}

variable "droplet_image" {
  description = "DigitalOcean droplet OS image slug. Ubuntu 24.04 LTS is the current default in this repo."
  type        = string
  default     = "ubuntu-24-04-x64"
}

variable "odoo_filestore_volume_size_gb" {
  description = "Size (GiB) of the block volume backing the Odoo filestore (/var/lib/odoo). Product photos + all ir.attachment binaries live here and must survive a droplet replace (GOL-93). QA default is modest (~$1/mo); Phase-6 prod copies this pattern and sizes it up. Minimum DO block volume is 1 GiB."
  type        = number
  default     = 10

  validation {
    condition     = var.odoo_filestore_volume_size_gb >= 1
    error_message = "odoo_filestore_volume_size_gb must be at least 1 (DO block-volume minimum)."
  }
}

# === Managed Postgres ===

variable "pg_size" {
  description = "DO Managed Database size slug for the Postgres cluster. db-s-1vcpu-1gb is the dev-tier minimum (~$15/mo). Per ADR-007 D6 budget envelope, QA gets dev-tier (no HA, no PITR) — if it crashes, redeploy. Prod replicates with a basic-tier (db-s-1vcpu-2gb, ~$30/mo, backups + PITR)."
  type        = string
  default     = "db-s-1vcpu-1gb"
}

variable "pg_version" {
  description = "Postgres major version. Odoo 19 requires PG 12+ and is tested through PG 17. Match the monolith QA's odoocker pg image (POSTGRES_VERSION in .env defaults to 17) so behavior is consistent across envs."
  type        = string
  default     = "17"
}

variable "pg_node_count" {
  description = "Managed PG node count. 1 = standalone (no HA). Per ADR-007 D6, QA stays standalone; prod can add a standby later when traffic warrants the $30/mo extra."
  type        = number
  default     = 1
}

# === Image tags for the Odoo droplet's compose stack ===

variable "odoo_image_tag" {
  description = "Tag of the grove-odoo image to deploy (ghcr.io/goldberry-playground/grove-odoo:<tag>). 'latest' tracks main; pin to a SHA for reproducibility."
  type        = string
  default     = "latest"
}

variable "caddy_image_tag" {
  description = "Tag of the grove-caddy image to deploy (ghcr.io/goldberry-playground/grove-caddy:<tag>). Same scheme as var.odoo_image_tag. Caddy in this env fronts ONLY Odoo (the 4 frontends move to App Platform), so the cert-rate-limit class that motivated PR-D's multi-issuer fallback shrinks to one identifier — much harder to trip."
  type        = string
  default     = "latest"
}

variable "custom_modules_ref" {
  description = "grove-odoo-modules git ref the custom-modules-sync (git-sync) sidecar checks out into /workspace/current. Written to /etc/grove/.env as CUSTOM_MODULES_REF and consumed by the compose's GITSYNC_REF=$${CUSTOM_MODULES_REF:-main}. QA INTENTIONALLY floats `main` by default (fast iteration) — unlike prod, which MUST pin a 40-char SHA (GOL-892). Set this to a full commit SHA to pin QA to a reviewed commit without editing the compose file, e.g. to freeze the store for a tester window so a mid-session merge to main can't shift behavior under testers. Accepts `main` or a 40-char lowercase hex SHA."
  type        = string
  default     = "main"

  validation {
    condition     = var.custom_modules_ref == "main" || can(regex("^[0-9a-f]{40}$", var.custom_modules_ref))
    error_message = "custom_modules_ref must be \"main\" (QA floating default) or a full 40-char lowercase hex commit SHA to pin."
  }
}

# Observability droplet vars removed 2026-09-29: grove-qa-l3-obs retired per
# ADR-010 (GOL-2333). The canonical obs plane is environments/observability/.

# === ACME endpoint (Caddy / Let's Encrypt) ===

# === App Platform (Phase 2) ================================================

variable "hub_image_tag" {
  description = "Tag of the grove-hub image on GHCR (ghcr.io/goldberry-playground/grove-hub:<tag>) that App Platform pulls. 'latest' tracks grove-sites CI; pin to a SHA for reproducibility when locking a QA state for a debugging session. See infra/terraform/environments/qa/variables.tf for the same pattern in the monolith env."
  type        = string
  default     = "latest"
}

variable "tenant_image_tag" {
  description = "Tag of the grove-goldberry / grove-ggg / grove-nursery images on GHCR that the tenant App Platform apps pull. One shared tag because grove-sites CI publishes all four images from the same commit -- pinning tenants to different tags would deploy skewed monorepo states."
  type        = string
  default     = "latest"
}

variable "grove_revalidate_secret" {
  description = "Signed-webhook secret for grove-sites' /api/revalidate endpoint. Rotates whenever this TF applies with a new value; consumers (Odoo webhooks, Ghost webhooks) need to be re-seeded when it changes. Length must be >=32 chars; generate with `openssl rand -hex 32`. Read from GoldberryGrove Infra via TF_VAR_grove_revalidate_secret."
  type        = string
  sensitive   = true
  validation {
    condition     = length(var.grove_revalidate_secret) >= 32
    error_message = "grove_revalidate_secret must be at least 32 characters (use `openssl rand -hex 32`)."
  }
}

variable "odoo_api_keys" {
  description = "Per-tenant Odoo API keys (bearer auth for authenticated /grove/api/v1 endpoints, e.g. order creation). Global-scope res.users.apikeys records minted on the QA Odoo -- Odoo 19 bearer auth requires scope NULL keys. Read from 1Password (ODOO_API_KEYS_TF_JSON) via TF_VAR_odoo_api_keys; defaults keep the pre-key qa-stub behavior so plan still works without the secret. OPTIONAL extra key `hub` (GOL-3495): when present it becomes ODOO_API_KEY on grove-hub-qa for the hub newsletter signup; when absent the hub env is omitted and the route answers 503 newsletter_not_configured (the safe gate). Mint with `TENANTS=hub scripts/mint_storefront_keys_shell.py` and MERGE into the existing JSON map."
  type        = map(string)
  sensitive   = true
  default = {
    goldberry = "qa-stub-no-odoo-api-key-yet"
    ggg       = "qa-stub-no-odoo-api-key-yet"
    nursery   = "qa-stub-no-odoo-api-key-yet"
  }
  validation {
    condition     = alltrue([for t in ["goldberry", "ggg", "nursery"] : contains(keys(var.odoo_api_keys), t)])
    error_message = "odoo_api_keys must contain keys: goldberry, ggg, nursery."
  }
}

# === ACME endpoint (Caddy / Let's Encrypt) ==================================

variable "acme_endpoint" {
  description = "ACME directory URL Caddy uses for cert issuance. Default = LE PROD. Set to LE STAGING when iterating heavily; matches the monolith QA env's pattern."
  type        = string
  default     = "https://acme-v02.api.letsencrypt.org/directory"
  validation {
    condition     = contains(["https://acme-v02.api.letsencrypt.org/directory", "https://acme-staging-v02.api.letsencrypt.org/directory"], var.acme_endpoint)
    error_message = "acme_endpoint must be LE prod or staging URL exactly."
  }
}

# === assets-ingest endpoint secrets (GOL-290 / GOL-293) =====================
# All four feed the hub app's env (apps.tf). Empty-string defaults keep
# `terraform plan` working without secrets (same philosophy as odoo_api_keys'
# qa-stubs); real values flow via TF_VAR_* from 1Password `Grove Infra` at
# apply time (`op run --env-file .env.op -- terraform apply`). An empty value
# makes the corresponding endpoint fail SAFE (503 not_configured), never open.

variable "grove_assets_access_key_id" {
  description = "DO Spaces access key id for the grove-assets bucket -- injected as GROVE_ASSETS_KEY, read by grove-sites' spacesConfigFromEnv(). Read from 1Password `Grove Infra`/grove_assets_access_key_id via TF_VAR_grove_assets_access_key_id."
  type        = string
  sensitive   = true
  default     = ""
}

variable "grove_assets_secret_key" {
  description = "DO Spaces secret key for the grove-assets bucket -- injected as GROVE_ASSETS_SECRET. Read from 1Password `Grove Infra`/grove_assets_secret_key via TF_VAR_grove_assets_secret_key."
  type        = string
  sensitive   = true
  default     = ""
}

variable "grove_assets_optimize_token" {
  description = "Shared bearer the discord-plugin presents to POST /api/assets/optimize -- injected as GROVE_ASSETS_OPTIMIZE_TOKEN. Minted per GOL-293; read from 1Password `Grove Infra`/grove_assets_optimize_token via TF_VAR_grove_assets_optimize_token."
  type        = string
  sensitive   = true
  default     = ""
}

variable "grove_brand_pr_token" {
  description = "GitHub token (contents:write + pull_requests:write on grove-sites) the brand-entry handler uses to open @grove/brand PRs -- injected as GROVE_BRAND_PR_TOKEN. Provision gated on a human GitHub account action (GOL-293); read from 1Password `Grove Infra`/grove_brand_pr_token via TF_VAR_grove_brand_pr_token once minted."
  type        = string
  sensitive   = true
  default     = ""
}

# === Stripe sandbox keys (EOM-July QA, per-tenant) ==========================
# Restricted (rk_test_) sandbox keys, one per storefront tenant, minted
# 2026-07-20 and stored in 1Password vault `Grove QA` as items
# stripe-{nursery,ggg,goldberry}-qa (field `secret_key`). Injected as
# STRIPE_SECRET_KEY on the tenant apps. qa-stub defaults keep `terraform
# plan` working without secrets (same philosophy as odoo_api_keys); the
# real values flow via TF_VAR_* from .env.op at plan/apply time.
#
# These are the PER-TENANT App Platform storefront keys (#269); the singular
# stripe_test_* pair below (#270) is the Odoo backend key. Both coexist.

variable "stripe_secret_key_goldberry" {
  description = "Stripe restricted sandbox secret key (rk_test_) for the goldberry storefront. From 1Password `Grove QA`/stripe-goldberry-qa/secret_key via TF_VAR_stripe_secret_key_goldberry."
  type        = string
  sensitive   = true
  default     = "qa-stub-no-stripe-key-yet"
}

variable "stripe_secret_key_ggg" {
  description = "Stripe restricted sandbox secret key (rk_test_) for the ggg storefront. From 1Password `Grove QA`/stripe-ggg-qa/secret_key via TF_VAR_stripe_secret_key_ggg."
  type        = string
  sensitive   = true
  default     = "qa-stub-no-stripe-key-yet"
}

variable "stripe_secret_key_nursery" {
  description = "Stripe restricted sandbox secret key (rk_test_) for the nursery storefront. From 1Password `Grove QA`/stripe-nursery-qa/secret_key via TF_VAR_stripe_secret_key_nursery."
  type        = string
  sensitive   = true
  default     = "qa-stub-no-stripe-key-yet"
}

# Webhook signing secrets do not exist yet (Stripe webhook endpoints land
# later this week). Empty default = wired but inert, same fail-safe pattern
# as grove_brand_pr_token: the env var is present with an empty value and
# webhook signature verification simply fails until the real whsec_ value
# is added to the 1Password items (field `webhook_secret`) and the
# corresponding .env.op lines are uncommented.

variable "stripe_webhook_secret_goldberry" {
  description = "Stripe webhook signing secret (whsec_) for the goldberry storefront. Not minted yet -- will live at 1Password `Grove QA`/stripe-goldberry-qa/webhook_secret; uncomment the .env.op line once the field exists (an op:// ref to a missing field is a hard `op run` failure)."
  type        = string
  sensitive   = true
  default     = ""
}

variable "stripe_webhook_secret_ggg" {
  description = "Stripe webhook signing secret (whsec_) for the ggg storefront. Not minted yet -- will live at 1Password `Grove QA`/stripe-ggg-qa/webhook_secret; uncomment the .env.op line once the field exists."
  type        = string
  sensitive   = true
  default     = ""
}

variable "stripe_webhook_secret_nursery" {
  description = "Stripe webhook signing secret (whsec_) for the nursery storefront. Not minted yet -- will live at 1Password `Grove QA`/stripe-nursery-qa/webhook_secret; uncomment the .env.op line once the field exists."
  type        = string
  sensitive   = true
  default     = ""
}

# === Publish-webhook HMAC secrets (GOL-985/986/1004) ========================
# Shared HMAC-SHA256 secret for the Odoo -> grove-sites "Publish Guide to
# Storefront" webhook. Odoo (the sender, on the Odoo QA droplet) signs the
# raw body with GROVE_PUBLISH_WEBHOOK_SECRET_<TENANT>; the grove-sites tenant
# app (the receiver) verifies with GROVE_PUBLISH_WEBHOOK_SECRET. The two MUST
# be byte-identical or every delivery 401s. Wire contract:
# grove-odoo-modules grove_headless/docs/publish-webhook-contract.md.
#
# Default "" => receiver fails CLOSED (401 on every delivery), sender skips.
# Same "wired-but-empty until provisioned" shape as the stripe_webhook_secret_*
# vars above. The value is provisioned by DevOps (Terra) in 1Password `Grove QA`
# (item grove-publish-webhook-<tenant>-qa, field `secret`); uncomment the
# matching .env.op ref once the item exists.
#
# NOTE (2026-07-30): goldberry was provisioned LIVE first (doctl app env +
# droplet .env) to unblock the GOL-1003 E2E; the 1Password item + .env.op ref
# is the durable follow-up (needs Grove QA vault WRITE, which the ops SA lacks).
# Do NOT `make qa-l3-up` before that item exists or the apply will zero the
# live goldberry secret (default "").
variable "grove_publish_webhook_secret_goldberry" {
  description = "HMAC secret for the goldberry publish webhook (Odoo sender <-> grove-sites receiver). From 1Password `Grove QA`/grove-publish-webhook-goldberry-qa/secret via TF_VAR_grove_publish_webhook_secret_goldberry. Generate with `openssl rand -hex 32`."
  type        = string
  sensitive   = true
  default     = ""
}

variable "grove_publish_webhook_secret_ggg" {
  description = "HMAC secret for the ggg publish webhook. Not provisioned yet; wired-but-empty (receiver 401s) until the 1Password `Grove QA`/grove-publish-webhook-ggg-qa/secret item + .env.op ref exist."
  type        = string
  sensitive   = true
  default     = ""
}

variable "grove_publish_webhook_secret_nursery" {
  description = "HMAC secret for the nursery publish webhook (Odoo sender <-> grove-sites receiver). Provisioned LIVE 2026-09-23 (GOL-2337: droplet /etc/grove/.env + `doctl apps update` on grove-nursery-qa) to make the GOL-1896 sellout fast path testable at Train #1; the durable value still awaits 1Password `Grove QA`/grove-publish-webhook-nursery-qa/secret + the .env.op ref, so an apply with this empty default ZEROES the live pipeline. Generate with `openssl rand -hex 32`."
  type        = string
  sensitive   = true
  default     = ""
}

# === Ghost Content API keys (prod blogs droplet, read-only) =================
# The QA frontends read the PROD Ghost blogs (blog.<brand-zone>, the 4x
# Ghost 6 droplet in environments/production -- see docs/GHOST.md and
# blogs.tf). Content API keys are READ-ONLY by design (Ghost Content API
# is public-content-only), so pointing QA at prod Ghost cannot mutate
# content. Keys come from each Ghost admin -> Settings -> Integrations
# and live in 1Password `Grove Infra`. qa-stub defaults keep plan working
# until the .env.op refs are filled in.
#
# GOL-1013: converged onto the SAME single JSON-map vault field prod reads
# (`ghost_content_keys_tf_json` -> TF_VAR_ghost_content_keys). One secret,
# one representation across both envs -- no silent drift on key rotation.
# Shape mirrors production/variables.tf verbatim.

variable "ghost_content_keys" {
  description = "Per-frontend Ghost Content API keys for the live blog.* hosts on the Track-1 blogs droplet (QA reads prod Ghost per the EOM-July decision; Content API keys are read-only). Read from the single JSON-map 1Password field `ghost_content_keys_tf_json` via TF_VAR_ghost_content_keys -- the same source prod reads, so the two envs can never drift. qa-stub defaults keep `plan` working until the .env.op ref resolves. Content keys are read-only + rotatable in Ghost, so GENERAL scope is fine."
  type        = map(string)
  sensitive   = true
  default = {
    hub       = "qa-stub-no-ghost-key-yet"
    goldberry = "qa-stub-no-ghost-key-yet"
    ggg       = "qa-stub-no-ghost-key-yet"
    nursery   = "qa-stub-no-ghost-key-yet"
  }
  validation {
    condition     = alltrue([for t in ["hub", "goldberry", "ggg", "nursery"] : contains(keys(var.ghost_content_keys), t)])
    error_message = "ghost_content_keys must contain keys: hub, goldberry, ggg, nursery."
  }
}

# === Stripe TEST-mode keys (sandbox checkout — GOL-688/696) =================
# grove_headless reads these from the odoo process environment via
# os.environ.get("stripe_test_secret_key") / os.environ.get("stripe_test_webhook_secret")
# (LOWERCASE names, controllers/main.py). The odoo entrypoint/odoorc.sh
# export every KEY=VALUE line in /etc/grove/.env into that environment, so
# these two vars flow straight through the cloud-init .env write_files block.
#
# RESOLVED 2026-07-30 (GOL-899): wired to the `stripe-nursery-qa` item in the
# `grove-qa` 1Password vault (see .env.op / RUNBOOK-checkout-stripe-guardrails).
# NOTE: an empty default here is NOT "zero regression" — it 503s the checkout
# SESSION route for ALL THREE storefronts, because the thin proxies (GOL-890)
# make this the only key that route reads. Keep the empty default so `plan`
# works without op, but treat an empty resolved value at APPLY time as an
# outage, not a safe no-op. The apply-time `op` account MUST be grove-devops-ro
# (reads grove-qa); the Admin-only SA silently resolves these to "".
variable "stripe_test_secret_key" {
  description = "Stripe TEST-mode secret key (sk_test_...) for grove_headless sandbox checkout. Injected into /etc/grove/.env as lowercase `stripe_test_secret_key`; grove_headless reads it via os.environ. VALUE is an item in the `grove-qa` 1Password vault (GOL-696); read via TF_VAR_stripe_test_secret_key once the CI/TF apply op account can read grove-qa. Empty default keeps apply/plan working and the checkout inert until provisioned."
  type        = string
  sensitive   = true
  default     = ""
}

variable "stripe_test_webhook_secret" {
  description = "Stripe TEST-mode webhook signing secret (whsec_...) for grove_headless webhook verification. Injected into /etc/grove/.env as lowercase `stripe_test_webhook_secret`; grove_headless reads it via os.environ. VALUE is an item in the `grove-qa` 1Password vault (GOL-696); read via TF_VAR_stripe_test_webhook_secret once the CI/TF apply op account can read grove-qa. Empty default keeps apply/plan working and webhook verification inert until provisioned."
  type        = string
  sensitive   = true
  default     = ""
}

# === Mailgun SMTP — transactional email (GOL-248/GOL-995) ==================
# Odoo reads these from /etc/grove/.env (SMTP_SERVER/PORT/SSL/USER/PASSWORD +
# EMAIL_FROM/FROM_FILTER); entrypoint.sh + odoorc.sh substitute them into the
# SMTP group of /etc/odoo/odoo.conf. Only smtp_password is a real secret — the
# server/port/ssl/user/from defaults are the hub Mailgun sending domain
# `send.gatheringatthegrove.com` per docs/RUNBOOK-mailgun-transactional-email.md.
#
# ⚠ NOT `mg.gatheringatthegrove.com` — that hostname has live DNS on our zone
# but belongs to an UNKNOWN/unmanaged Mailgun account (the Mailgun API returns
# 404 for it under our account). The hub was provisioned as `send.*`; the
# GOL-517 provisioning note in the RUNBOOK is authoritative. Do not "fix" these
# back to `mg.*`.
#
# Sending domain + credential are LIVE (GOL-995, verified 2026-08-18):
# `send.gatheringatthegrove.com` state=active with SPF+DKIM valid, and SMTP
# login `transactional@send.gatheringatthegrove.com` authenticates on
# smtp.mailgun.org:587 (STARTTLS). smtp_password VALUE lives in 1Password
# `Goldberry Grove - Admin` → `Mailgun | Goldberry Grove` → `smtp_password_hub`
# (op service account can read it at apply time). Empty default keeps
# plan/apply working and SMTP auth inert (zero regression) until injected via
# TF_VAR_smtp_password at the wiring apply.
variable "smtp_server" {
  description = "Mailgun SMTP relay host for Odoo transactional email. Injected into /etc/grove/.env as SMTP_SERVER. Default is the Mailgun US endpoint; switch to smtp.eu.mailgun.org for an EU account."
  type        = string
  default     = "smtp.mailgun.org"
}

variable "smtp_port" {
  description = "Mailgun SMTP port. 587 => Odoo negotiates STARTTLS (smtp_ssl=False). Injected as SMTP_PORT."
  type        = string
  default     = "587"
}

variable "smtp_ssl" {
  description = "Odoo smtp_ssl (SMTP_SSL). False on port 587 (STARTTLS, not implicit TLS)."
  type        = string
  default     = "False"
}

variable "smtp_user" {
  description = "Mailgun SMTP login for the hub sending domain. Injected as SMTP_USER. Default is the credential stored in 1Password (`Mailgun | Goldberry Grove` → smtp_login_hub) and validated live on smtp.mailgun.org:587."
  type        = string
  default     = "transactional@send.gatheringatthegrove.com"
}

variable "smtp_password" {
  description = "Mailgun SMTP password for smtp_user. Injected as SMTP_PASSWORD. VALUE is in 1Password `Goldberry Grove - Admin` → `Mailgun | Goldberry Grove` → smtp_password_hub; supply via TF_VAR_smtp_password at the wiring apply. Empty default keeps apply/plan working and SMTP auth inert (zero regression) until provisioned."
  type        = string
  sensitive   = true
  default     = ""
}

variable "email_from" {
  description = "Odoo email_from — display-name + address on the hub Mailgun sending domain. Injected as EMAIL_FROM (double-quoted in the .env because it is shell-`source`d and contains spaces + `<>`; odoorc.sh strips one quote layer for odoo.conf). Mailgun rejects a From outside the authenticated domain, so all QA order/shipping mail sends from the hub sending domain (per-brand From is a GOL-248 follow-up)."
  type        = string
  default     = "Gathering at the Grove <orders@send.gatheringatthegrove.com>"
}

variable "from_filter" {
  description = "Odoo from_filter (FROM_FILTER) — the authenticated Mailgun sending domain Odoo is allowed to send From."
  type        = string
  default     = "send.gatheringatthegrove.com"
}

variable "discord_orders_webhook_url" {
  description = "Discord webhook for the dedicated order/pickup-summaries channel (Josh 2026-09-03), mirroring prod: grove_headless _notify_discord() prefers os.environ DISCORD_ORDERS_WEBHOOK_URL over DISCORD_OPS_WEBHOOK_URL (QA plumbs neither today, so empty = alerts stay a silent no-op in QA, current behavior). QA test orders posting to the REAL orders channel is intentional for the post-deploy smoke check; point TF_VAR_discord_orders_webhook_url at a QA-only webhook later if the noise bothers staff. 1P: op://Grove Prod/odoocker/DISCORD_ORDERS_WEBHOOK_URL (via .env.op). Feeds user_data — changing it REPLACES the QA odoo droplet."
  type        = string
  sensitive   = true
  default     = ""
}

# --- Stripe Tax per-tenant cutover flag (GOL-2568 / Train #2 GOL-2584) -------
variable "grove_stripe_tax_tenants" {
  description = "Storefront tenant slugs whose headless checkout hands sales tax to Stripe Tax instead of Odoo's computed WV line (GOL-2568). grove_headless controllers/main.py `_stripe_tax_enabled(order)` reads the per-tenant env flag GROVE_STRIPE_TAX_{TENANT} from os.environ and treats unset/empty/anything-but-a-truthy-value as OFF; OFF is byte-identical to the pre-GOL-2568 checkout and IS the documented rollback (docs/stripe-tax-cutover.md). Declared as ONE set of slugs rather than three booleans so the cutover state is a single reviewable line and no tenant can be half-flipped: cloud-init renders all three GROVE_STRIPE_TAX_* keys unconditionally, ON for the listed slugs and OFF for the rest. Empty default = every tenant on Odoo tax, i.e. today's behaviour; turning a tenant ON is the separate named step at promote, after the QA e2e gate asserts amounts for a WV and a non-WV address. Feeds cloud-init user_data - changing it REPLACES the QA odoo droplet (which is what train-up does anyway)."
  type        = set(string)
  default     = []

  validation {
    condition     = length(setsubtract(var.grove_stripe_tax_tenants, ["goldberry", "ggg", "nursery"])) == 0
    error_message = "grove_stripe_tax_tenants may only contain the storefront tenant slugs goldberry, ggg, nursery (the values website_id.grove_tenant_slug() returns). A typo here would silently leave the intended tenant on Odoo tax."
  }
}

variable "shippo_api_key" {
  description = "Shippo TEST API key for QA label purchase + rate quotes. grove_headless (models/sale_order.py) reads os.environ SHIPPO_API_KEY — raises UserError if unset, so the empty default keeps plan/apply working and label purchase inert until wired. 1P: op://Grove QA/Shippo Key/password (via TF_VAR_shippo_api_key in .env.op). Feeds cloud-init user_data — changing it REPLACES the QA odoo droplet."
  type        = string
  sensitive   = true
  default     = ""
}

# --- Printify print-on-demand merch (GOL-3316, Train #3; spec grove-odoo-modules#340)
# grove_headless reads all four UPPERCASE names from os.environ
# (models/printify_client.py / product_template.py / sale_order.py / the
# /grove/api/v1/printify/webhook route). The odoo process env comes ONLY from the
# compose `environment:` block, so each key is declared here, rendered into
# /etc/grove/.env by cloud-init AND listed in docker-compose.qa.yml -- the same
# three-point chain as SHIPPO_API_KEY (and the GOL-3209 / PERENUAL_API_KEY trap
# when any point is missing). Empty token/shop => the sync action and push cron
# raise a clear error and no Printify call is made; empty webhook secret =>
# verify_signature fails closed (401). Printify has no test mode: QA uses the
# REAL token with PRINTIFY_DRY_RUN=1 so orders are created but never sent to
# production. All four feed cloud-init user_data => changing any REPLACES the QA
# odoo droplet (which is what train-up does anyway). Values are written UNQUOTED
# into the bash-sourced /etc/grove/.env, hence the charset validation.
variable "printify_api_token" {
  description = "Printify personal access token (JWT) for the farm shop. grove_headless printify_client reads os.environ PRINTIFY_API_TOKEN; empty => sync/push raise a clear error, no API call. QA uses the same token as prod (Printify has no test mode) guarded by PRINTIFY_DRY_RUN=1. 1P: op://Grove QA/Printify Key/api_token (via TF_VAR_printify_api_token in .env.op, commented until the item exists). Feeds user_data => REPLACES the QA odoo droplet."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = can(regex("^[A-Za-z0-9._~+/=:-]*$", var.printify_api_token))
    error_message = "printify_api_token must contain no whitespace or shell metacharacters (A-Za-z0-9 . _ ~ + / = : - only): cloud-init writes it unquoted into the bash-sourced /etc/grove/.env, so a bad value breaks the droplet's boot, not the apply."
  }
}

variable "printify_shop_id" {
  description = "Numeric id of the farm's Printify shop (the API / custom-integration sales channel). grove_headless reads os.environ PRINTIFY_SHOP_ID; empty => sync/push raise a clear error. 1P: op://Grove QA/Printify Key/shop_id (commented in .env.op until the item exists). Feeds user_data => REPLACES the QA odoo droplet."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = can(regex("^[A-Za-z0-9._~+/=:-]*$", var.printify_shop_id))
    error_message = "printify_shop_id must contain no whitespace or shell metacharacters (A-Za-z0-9 . _ ~ + / = : - only): it is written unquoted into the bash-sourced /etc/grove/.env."
  }
}

variable "printify_webhook_secret" {
  description = "Shared secret Printify signs webhook bodies with (HMAC-SHA256); grove_headless /grove/api/v1/printify/webhook reads os.environ PRINTIFY_WEBHOOK_SECRET and verify_signature fails CLOSED when it is empty (every webhook => 401). The same value is registered with Printify by scripts/printify_register_webhooks.py (grove-odoo-modules). DISTINCT from prod so revoking one stage never breaks the other. 1P: op://Grove QA/Printify Key/webhook_secret (commented in .env.op until the item exists). Feeds user_data => REPLACES the QA odoo droplet."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = can(regex("^[A-Za-z0-9._~+/=:-]*$", var.printify_webhook_secret))
    error_message = "printify_webhook_secret must contain no whitespace or shell metacharacters (A-Za-z0-9 . _ ~ + / = : - only): it is written unquoted into the bash-sourced /etc/grove/.env."
  }
}

variable "printify_dry_run" {
  description = "Printify dry-run flag. grove_headless sale_order push does `(os.environ.get(\"PRINTIFY_DRY_RUN\") or \"\").strip().lower() in (\"1\",\"true\",\"yes\",\"on\")`: truthy => Printify orders are CREATED but never sent to production; anything else (including empty) => live. QA defaults to \"1\" because QA runs the REAL Printify token (no test mode exists). Restricted to the tokens the module recognises so a typo cannot silently go live. Not secret. Feeds user_data => REPLACES the QA odoo droplet."
  type        = string
  default     = "1"

  validation {
    condition     = contains(["", "1", "true", "yes", "on", "0", "false", "no", "off"], lower(var.printify_dry_run))
    error_message = "printify_dry_run must be one of 1/true/yes/on (dry run: create orders, never send to production), 0/false/no/off or empty (LIVE). grove_headless treats any other string as live WITHOUT COMPLAINING, so a typo here would send real print orders from QA."
  }
}

# --- Carrier tracking poll — UPS Track + USPS Tracking v3 (GOL-2296) ---------
# Pirate Ship C (grove-odoo-modules#232). carrier_tracking.build_clients() reads
# these four UPPERCASE names from os.environ and builds a carrier client only
# when its ID *and* secret are both non-empty; otherwise that carrier is skipped
# and the poll_carrier_tracking cron no-ops for it. Empty defaults keep the QA
# droplet valid until Josh vaults the QA credentials and says go (guardrail: the
# cron may only advance real QA orders once Josh provisions creds). Feed
# user_data — changing any REPLACES the QA odoo droplet. Base URLs are NOT
# wired: carrier_tracking defaults UPS_API_BASE/USPS_API_BASE to the LIVE
# endpoints (required to track a real label from Pirate Ship B).
variable "ups_client_id" {
  description = "UPS Track API OAuth2 client id (client-credentials grant) for QA carrier-event polling (GOL-2296). carrier_tracking.py reads os.environ UPS_CLIENT_ID; empty => UPS client not built, poll skips UPS. 1P: op://Grove QA/UPS Track API/client_id. Feeds user_data — changing it REPLACES the QA odoo droplet."
  type        = string
  sensitive   = true
  default     = ""
}

variable "ups_client_secret" {
  description = "UPS Track API OAuth2 client secret paired with ups_client_id (GOL-2296). carrier_tracking.py reads os.environ UPS_CLIENT_SECRET; empty => UPS client not built. 1P: op://Grove QA/UPS Track API/client_secret. Feeds user_data — changing it REPLACES the QA odoo droplet."
  type        = string
  sensitive   = true
  default     = ""
}

variable "usps_client_id" {
  description = "USPS Tracking v3 OAuth2 client id (client-credentials grant) for QA carrier-event polling (GOL-2296; Web Tools is retired). carrier_tracking.py reads os.environ USPS_CLIENT_ID; empty => USPS client not built, poll skips USPS. 1P: op://Grove QA/USPS Tracking API/client_id. Feeds user_data — changing it REPLACES the QA odoo droplet."
  type        = string
  sensitive   = true
  default     = ""
}

variable "usps_client_secret" {
  description = "USPS Tracking v3 OAuth2 client secret paired with usps_client_id (GOL-2296). carrier_tracking.py reads os.environ USPS_CLIENT_SECRET; empty => USPS client not built. 1P: op://Grove QA/USPS Tracking API/client_secret. Feeds user_data — changing it REPLACES the QA odoo droplet."
  type        = string
  sensitive   = true
  default     = ""
}

variable "grove_ship_from_email" {
  description = "Ship-from (sender) email stamped on QA USPS/UPS labels (GOL-2121, PR grove-odoo-modules#184). USPS Ground Advantage rejects a buy with `sender_info_missing` unless the sender has both email and phone; grove_headless shippo_client.ORIGIN reads it from os.environ GROVE_SHIP_FROM_EMAIL. Not a secret (it prints on every outbound label) — safe committed default matches the module default; override via 1P (op://Grove QA/Shippo Key/ship_from_email) -> TF_VAR. Feeds cloud-init user_data — changing it REPLACES the QA odoo droplet."
  type        = string
  default     = "josh@goldberrygrove.farm"

  validation {
    condition     = can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", var.grove_ship_from_email))
    error_message = "grove_ship_from_email must be a plausible single email address with no spaces (cloud-init writes it into /etc/grove/.env, which is bash-sourced under set -euo pipefail)."
  }
}

variable "grove_ship_from_phone" {
  description = "Ship-from (sender) phone stamped on QA USPS/UPS labels (GOL-2121, PR grove-odoo-modules#184). USPS Ground Advantage HARD-REQUIRES it or the buy fails `sender_info_missing`; grove_headless shippo_client.ORIGIN reads os.environ GROVE_SHIP_FROM_PHONE. Default is EMPTY on purpose — a fabricated number on a real label is worse than a loud failure (Ada), so an unset phone fails the buy loudly instead of shipping a bogus contact. Supply a real reachable number to exercise the USPS-GA buy in QA via 1P (op://Grove QA/Shippo Key/ship_from_phone) -> TF_VAR; empty default keeps plan/apply working until then. Feeds cloud-init user_data — changing it REPLACES the QA odoo droplet."
  type        = string
  default     = ""

  validation {
    condition     = var.grove_ship_from_phone == "" || can(regex("^[0-9()+.\\-]{7,20}$", var.grove_ship_from_phone))
    error_message = "grove_ship_from_phone must be empty or a plain phone number with NO spaces (digits and + ( ) . - only, 7-20 chars, e.g. +13045551212 or 304-555-1212) — cloud-init writes it UNQUOTED into the bash-sourced /etc/grove/.env, so a space or shell metacharacter would break set -euo pipefail."
  }
}

# === Perenual plant-facts enrichment (GOL-2507, parent GOL-2383) =============
# grove_headless 19.0.1.51.0's "Fetch facts" button queues a grove.enrich.job
# per product; the budgeted cron (data/enrich_job_cron.xml) drains the queue by
# calling Perenual v2. services/plant_data/perenual.py reads the key ONLY from
# os.environ["PERENUAL_API_KEY"] (never the repo, never ir.config_parameter) and
# PerenualProvider.configured is `bool(self._key)` — so an EMPTY value is a
# deliberate no-op: _cron_process_enrich_jobs() returns early and leaves every
# job `queued` (rather than draining the backlog into a fake `done`), which is
# the module's "queue now, drain when keyed" contract. Landing this scaffold
# empty therefore changes nothing functionally; the key activates it.
variable "perenual_api_key" {
  description = "Perenual v2 API key for the QA plant-facts enrichment queue (GOL-2507, parent GOL-2383). services/plant_data/perenual.py reads os.environ PERENUAL_API_KEY; empty => PerenualProvider.configured is false and _cron_process_enrich_jobs() no-ops with jobs left queued. 1P: op://Goldberry Grove - Admin/perenual_api_key/credential — a standalone API_CREDENTIAL item, so the value is the item's built-in `credential` field (vaulted by Josh 2026-09-23, GOL-2509); the .env.op ref is LIVE. Budget is 100 calls/UTC day, enforced in the module via ir.config_parameter grove_headless.perenual_daily_budget — NOT here. Feeds cloud-init user_data — changing it REPLACES the QA odoo droplet."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = var.perenual_api_key == "" || can(regex("^[A-Za-z0-9._~+/=:-]{8,200}$", var.perenual_api_key))
    error_message = "perenual_api_key must be empty or a plain API token with NO whitespace or shell metacharacters (A-Z a-z 0-9 and . _ ~ + / = : - only, 8-200 chars) — cloud-init writes it UNQUOTED into the bash-sourced /etc/grove/.env, so a space, quote or $ would break set -euo pipefail at boot."
  }
}

# --- grove_support live chat switch-on (GOL-3302 / GOL-2023, Train #3 gate) --
#
# Same shape as production/variables.tf nursery_livechat_channel_id (read that
# doc for the why-RUN_TIME-not-NEXT_PUBLIC story). QA channel 2 is the nursery
# livechat channel on the QA Odoo (verified 2026-09-21 while building the embed,
# grove-sites #794); it lives in the Managed PG that survives train-teardown, so
# the id is stable across train-ups.
variable "nursery_livechat_channel_id" {
  description = "Integer id of the im_livechat.channel record on the QA Odoo that the nursery QA storefront's support widget loads. Empty string = widget OFF (env omitted). Default 2 = the QA nursery channel (survives teardown in the Managed PG). PUBLIC value, not a secret. Nursery only; RUN_TIME scope; see apps.tf."
  type        = string
  default     = "2"

  validation {
    condition     = can(regex("^[0-9]*$", var.nursery_livechat_channel_id))
    error_message = "nursery_livechat_channel_id must be empty (widget off) or the integer id of the im_livechat.channel record on the QA Odoo."
  }
}

# --- Order builder /plan runtime flag (GOL-3528 / GOL-3547) ------------------
#
# Same shape as production/variables.tf nursery_planner_enabled (read that doc
# for the why). QA pulls the same prebuilt GHCR image as prod, so the old
# build-time NEXT_PUBLIC_PLANNER could never be turned on here (GOL-3527);
# grove-sites #1140 made it a RUN_TIME read. Default true so the Mon 11-02
# QA bring-up serves nursery.qa/plan for Train #4 gate 12.
variable "nursery_planner_enabled" {
  description = "true = emit PLANNER_ENABLED=1 (RUN_TIME) on the QA nursery app so /plan renders for QA gate 12. false = env omitted, /plan 404s. Nursery only."
  type        = bool
  default     = true
}

# Same shape as production/variables.tf nursery_checkout_hold (GOL-4191).
variable "nursery_checkout_hold" {
  description = "true = emit CHECKOUT_HOLD=1 (RUN_TIME) on the QA nursery app, so nursery checkout answers 503 checkout_paused before any Odoo order or Stripe session. Used to rehearse the prod maintenance hold (docs/RUNBOOK-nursery-checkout-hold.md). false (default) = normal checkout. Nursery only."
  type        = bool
  default     = false
}

# grove_support's chat-start Discord ping (grove_support/models/discord.py)
# reads os.environ DISCORD_SUPPORT_WEBHOOK_URL, then DISCORD_OPS_WEBHOOK_URL
# (gom#384) -- it does not fall back to
# DISCORD_ORDERS_WEBHOOK_URL the way grove_headless _notify_discord() does.
# QA plumbed neither ops webhook until now, so the Train #3 live-chat gate
# ("Discord ops ping on chat start") was untestable on QA. Mirrors prod's
# odoo.tf discord_ops_webhook_url = var.discord_webhook_url chain.
variable "discord_ops_webhook_url" {
  description = "Discord webhook grove_support posts the chat-start ping to on QA (os.environ DISCORD_OPS_WEBHOOK_URL; grove_headless _notify_discord() also falls back to it when DISCORD_ORDERS_WEBHOOK_URL is empty). Empty default = ping is a silent no-op in QA. QA chats pinging the REAL #grove-ops channel is intentional for the Train #3 gate, same precedent as discord_orders_webhook_url; point it at a QA-only webhook later if the noise bothers staff. 1P: op://Goldberry Grove - Admin/Grove Infra/discord_webhook_url (via .env.op). BARE url, no /slack suffix. Feeds user_data -- changing it REPLACES the QA odoo droplet (which is what train-up does anyway). Also becomes CAPTURE_ALERT_WEBHOOK_URL on grove-hub-qa / grove-goldberry-qa / grove-nursery-qa (GOL-3495): the storefront newsletter capture 5xx alert, omitted when empty."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = var.discord_ops_webhook_url == "" || can(regex("^https://discord(app)?\\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$", var.discord_ops_webhook_url))
    error_message = "discord_ops_webhook_url must be empty or a bare Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>) with NO /slack suffix and no whitespace -- cloud-init writes it UNQUOTED into the bash-sourced /etc/grove/.env."
  }
}

# Discord calendar (GOL-3831, grove-odoo-modules#395 phase C). grove_calendar
# posts the Monday "Coming up" digest to os.environ DISCORD_EVENTS_WEBHOOK_URL,
# falling back to DISCORD_OPS_WEBHOOK_URL. QA points it at the QA ops channel so
# the digest is visible during the train window. There is deliberately NO QA
# variable for DISCORD_BOT_TOKEN / DISCORD_GUILD_ID: cloud-init never writes
# them, so the phase D events cron is inert on QA and QA can never create
# scheduled events on the real Discord server (spec phase C).
variable "discord_events_webhook_url" {
  description = "Discord webhook grove_calendar posts the Monday 'Coming up' digest to on QA (os.environ DISCORD_EVENTS_WEBHOOK_URL; falls back to DISCORD_OPS_WEBHOOK_URL when empty). Wired to the QA ops channel -- same ref as discord_ops_webhook_url -- so the Train #5 QA gate can see the post. 1P: op://Goldberry Grove - Admin/Grove Infra/discord_webhook_url (via .env.op). BARE url, no /slack suffix. Feeds user_data -- changing it REPLACES the QA odoo droplet (which is what train-up does anyway)."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = var.discord_events_webhook_url == "" || can(regex("^https://discord(app)?\\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$", var.discord_events_webhook_url))
    error_message = "discord_events_webhook_url must be empty or a bare Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>) with NO /slack suffix and no whitespace -- cloud-init writes it UNQUOTED into the bash-sourced /etc/grove/.env."
  }
}

# Shipping topic channel (gom#384; GOL-3930). grove_headless sends carrier,
# Printify and oversell alerts and the live ZIP quote alerts (GOL-3927 /
# GOL-3928) to os.environ DISCORD_SHIPPING_WEBHOOK_URL, falling back to ORDERS,
# then OPS. QA points at the REAL shipping channel, like the orders webhook, so
# the Train #6 gate ("forced fallback alert lands in the shipping channel")
# exercises the same route prod uses; posts carry the QA instance tag.
variable "discord_shipping_webhook_url" {
  description = "Discord webhook for the shipping topic channel on QA (os.environ DISCORD_SHIPPING_WEBHOOK_URL; falls back to DISCORD_ORDERS_WEBHOOK_URL, then DISCORD_OPS_WEBHOOK_URL when empty). Same channel as prod so the live ZIP quote alert gate is visible; posts are instance-tagged. 1P: op://Grove Prod/odoocker/DISCORD_SHIPPING_WEBHOOK_URL (via .env.op). BARE url, no /slack suffix. Feeds user_data -- changing it REPLACES the QA odoo droplet (which is what train-up does anyway)."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = var.discord_shipping_webhook_url == "" || can(regex("^https://discord(app)?\\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$", var.discord_shipping_webhook_url))
    error_message = "discord_shipping_webhook_url must be empty or a bare Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>) with NO /slack suffix and no whitespace -- cloud-init writes it UNQUOTED into the bash-sourced /etc/grove/.env."
  }
}

# === Storefront shared data cache QA gate (GOL-3907) - valkey.tf ============

variable "valkey_outage_mode" {
  description = "Train #5 cache-outage test. \"\" (default) = QA storefronts use the real QA Valkey. \"hang\" = VALKEY_URL points at an unreachable address (connects hang). \"refused\" = VALKEY_URL points at a closed local port (connects refused). Pages must keep serving in both. Set back to \"\" after the test."
  type        = string
  default     = ""

  validation {
    condition     = contains(["", "hang", "refused"], var.valkey_outage_mode)
    error_message = "valkey_outage_mode must be \"\", \"hang\" or \"refused\"."
  }
}

variable "valkey_operator_cidrs" {
  description = "Operator IPs/CIDRs admitted to the QA Valkey firewall so the Train #5 gate can scan for grove:<ns>:d:* keys. Default [] = apps only. QA only; prod has no equivalent."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.valkey_operator_cidrs : can(cidrhost(c, 0)) && c != "0.0.0.0/0"])
    error_message = "valkey_operator_cidrs entries must be CIDRs (e.g. 203.0.113.7/32) and never 0.0.0.0/0."
  }
}

# ── Secret-class app envs (GOL-4314, secret-envs.tf) ────────────────────────
variable "storefront_secret_envs" {
  description = "When true, the secret-class envs listed in secret-envs.tf are type SECRET on App Platform (encrypted; the API and dashboard show only EV[...]). When false the type is left unset, as before, which App Platform treats as GENERAL (plaintext). On in QA: QA is the pilot for the prod flip (GOL-4314). QA apps are recreated every train, so QA runs without stored ciphertexts and a QA plan shows these envs as changed; nothing alerts on QA plans."
  type        = bool
  default     = true
}

variable "app_secret_ciphertexts" {
  description = "app key -> env key -> {ev, sha256, app_id}: the EV[...] ciphertext App Platform holds for a SECRET env, the sha256 of the plaintext it encrypts, and the app it belongs to. Written by scripts/capture_app_secret_ciphertexts.py after an apply, stored in 1Password by an admin. An entry is used only while its sha256 matches the current plaintext (see secret-envs.tf). Empty = send plaintext."
  type = map(map(object({
    ev     = string
    sha256 = string
    app_id = optional(string)
  })))
  sensitive = true
  default   = {}
  validation {
    condition     = alltrue(flatten([for app, envs in var.app_secret_ciphertexts : [for k, e in envs : startswith(e.ev, "EV[") && length(e.sha256) == 64]]))
    error_message = "app_secret_ciphertexts entries need an ev starting with EV[ and a 64-char hex sha256."
  }
}
