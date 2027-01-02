variable "do_token" {
  description = "DigitalOcean API token (deploy-scoped). Injected as TF_VAR_do_token via op run."
  type        = string
  sensitive   = true
}

variable "cloudflare_api_token" {
  description = "Cloudflare API token covering all four brand zones. Required permission groups (Zone scope, all 4 zones): Zone.DNS edit (cloudflare_record) + Zone.Zone read (data.cloudflare_zone) + Zone.Zone Settings edit (cloudflare_zone_settings_override, tls.tf) + Zone.SSL and Certificates edit (cloudflare_origin_ca_certificate mints via THIS token, not the legacy Origin CA Key that Cloudflare deprecated 2026-09-30; Origin CA auth verified live on this token 2026-09-29, GOL-2317) + Zone.Dynamic Redirect edit (cloudflare_ruleset http_request_dynamic_redirect, redirects.tf). NOTE: Zone Settings and Dynamic Redirect are DISTINCT groups from WAF/Transform — a token with everything else still fails plan on tls.tf (9109) and redirects.tf ('request is not authorized') without them. 1P ref: op://Grove Prod/Cloudflare API Token/credential (repointed GOL-1770 after the old account_cloudflare_api_token field expired 2026-08-19)."
  type        = string
  sensitive   = true
}

variable "prod_admin_ssh_key_name" {
  description = "Name (in DO → Settings → Security → SSH keys) of the out-of-band operator/admin key trusted by grove-prod-odoo and grove-prod-blogs. Referenced via a data source, never managed. Default is the historical `grove-qa-admin`; the December 2026 credential window (GOL-3802 / GOL-2306) flips this to the Josh-held `grove-prod-admin` once that key exists in DO. Changing it is a NO-OP plan on the running droplets because `ssh_keys` is in ignore_changes (the DO provider force-REPLACES a droplet when ssh_keys changes); the live authorized_keys edit is a manual step (docs/RUNBOOK-dec-2026-credential-window-GOL-3802.md item 1) and the new name takes effect on the next board-gated rebuild."
  type        = string
  default     = "grove-qa-admin"
}

variable "spaces_access_id" {
  description = "DO Spaces access key (plumbing key, All Buckets) for the digitalocean provider's S3-protocol bucket operations AND the droplet's rclone backup uploads."
  type        = string
  sensitive   = true
}

variable "spaces_secret_key" {
  description = "DO Spaces secret key paired with spaces_access_id."
  type        = string
  sensitive   = true
}

variable "admin_ip_cidrs" {
  description = "Operator IPv4 CIDRs for the blogs/Odoo SSH allowlist AND the managed-PG trusted-source rule. A LIST so more than one operator address can be authorised at once (GOL-1842): an ISP-rotated home IP no longer locks every operator out of every droplet, and a second address can be added without dropping the first. Every entry is a `curl -4 ifconfig.me`/32. Keeping the codified entry here rather than in a gitignored tfvars is what makes the SSH rule reproducible from code (GOL-385). Codify a NEW address by adding it to this list (do not replace the existing one blind); an out-of-band DO rule added by hand is silently removed by the next apply, so it must land here to be durable."
  type        = list(string)
  # Both addresses are live on grove-prod-odoo-fw port-22 today (verified
  # 2026-08-31): 74.47.41.38/32 preexisting, 173.84.140.152/32 is Josh's
  # ISP-rotated operator address, added out-of-band via the DO API and now
  # codified here so the next apply converges onto -- rather than removes --
  # it (GOL-1842). Append future operator CIDRs; do not replace the existing
  # entries blind -- the recurrence this issue exists to stop.
  # 173.84.141.217/32: Josh's ISP rotated again (seen 2026-10-23, still live
  # 2026-10-26); appended per docs/RUNBOOK-refresh-admin-ip-cidrs.md. Prune
  # 173.84.140.152/32 in a follow-up once it is confirmed dead.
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

variable "healthchecks_ping_url" {
  description = "Healthchecks.io ping URL for the nightly blogs backup dead-man's switch. Empty string disables pings. Feeds the blogs droplet's user_data, so a placeholder here does not merely misconfigure the backup ping -- it changes the user_data hash and forces a droplet REPLACE (GOL-385)."
  type        = string
  default     = ""
  # A placeholder in user_data is invisible until it detonates: the plan just
  # says "must be replaced" with a (sensitive value) diff and no hint why.
  # Fail loudly at plan time instead.
  validation {
    condition     = !can(regex("REPLACE-UUID", var.healthchecks_ping_url))
    error_message = "healthchecks_ping_url still holds the REPLACE-UUID placeholder. Set the real ping URL (1P: Goldberry Grove - Admin/Grove Infra/healthchecks_ping_url) or \"\" to disable pings -- a placeholder forces a blogs droplet replace."
  }
}

variable "odoo_backup_healthchecks_ping_url" {
  description = "Healthchecks.io ping URL for the nightly Odoo FILESTORE backup dead-man's switch (GOL-99). Deliberately a SEPARATE check from var.healthchecks_ping_url: one check per job, else a green blogs ping masks a dead Odoo backup. The script pings only on success, so a silent failure trips the check. Empty string disables pings - acceptable for `plan`, but an unmonitored backup is not a backup: populate this before the prod apply (GOL-382)."
  type        = string
  default     = ""
}

variable "region" {
  description = "DO region for all production resources."
  type        = string
  default     = "nyc3"
}

variable "blogs_droplet_size" {
  description = "Blogs droplet size. 4x Ghost 6 + MySQL 8 + Caddy. Measured 2026-11-03: Ghost runs well above the ~150MB first assumed and the box sat at 82-93% used uncapped, so it fits 2GB only with the compose caps (Ghost heap 256MB, MySQL performance_schema off) plus the 1G swapfile from cloud-init."
  type        = string
  default     = "s-2vcpu-2gb"
}

variable "droplet_image" {
  description = "Base image for droplets."
  type        = string
  default     = "ubuntu-24-04-x64"
}

variable "ghost_tag" {
  description = "Ghost image tag. Pin to a specific 6.x digest after first apply (Renovate bumps it)."
  type        = string
  default     = "6-alpine"
}

variable "mysql_tag" {
  description = "MySQL image tag (Ghost 6 requires MySQL 8)."
  type        = string
  default     = "8.4"
}

variable "caddy_tag" {
  description = "Official Caddy image tag. No DO-DNS plugin needed - TLS uses CF Origin CA cert files, not ACME. Shared by the blogs droplet (blogs.tf) and the Odoo droplet (odoo.tf) - both terminate TLS with Origin CA cert files."
  type        = string
  default     = "2-alpine"
}

# === Track 2 (ADR-007 Phase 6, GOL-105) - Managed Postgres ==================

variable "pg_size" {
  description = "DO Managed Postgres size slug. Prod runs BASIC tier (db-s-1vcpu-2gb, ~$30/mo) for automatic daily backups + 7-day PITR, per ADR-007 D3/D6. QA L3 runs dev tier (db-s-1vcpu-1gb) - the size-up is the whole point of the prod spend envelope."
  type        = string
  default     = "db-s-1vcpu-2gb"
}

variable "pg_version" {
  description = "Postgres major version. Odoo 19 is tested through PG 17; match the QA L3 + odoocker pg image (POSTGRES_VERSION=17) so behavior is consistent across envs."
  type        = string
  default     = "17"
}

variable "pg_node_count" {
  description = "Managed PG node count. 1 = standalone (no HA). Per ADR-007 D6 an HA standby (+$30/mo) is deferred until traffic warrants it - flip to 2 to add one."
  type        = number
  default     = 1
}

# === Track 2 (ADR-007 Phase 6, GOL-105) - Odoo droplet ======================

variable "odoo_droplet_size" {
  description = "Odoo droplet size. Prod runs s-2vcpu-4gb (~$24/mo per ADR-007 D6) - double the QA L3 s-1vcpu-2gb so Odoo 19 + workers have headroom under real market-season load. Only stateful compute Level 3 keeps on a droplet (Postgres -> Managed PG, frontends -> App Platform)."
  type        = string
  default     = "s-2vcpu-4gb"
}

variable "odoo_filestore_volume_size_gb" {
  description = "Size (GiB) of the durable block volume backing the Odoo filestore (/var/lib/odoo): every product photo + all ir.attachment binaries. Must survive a droplet replace (GOL-93). Sized up from QA L3's 10 GiB. This is the resource GOL-99 wires its nightly backup into."
  type        = number
  default     = 50

  validation {
    condition     = var.odoo_filestore_volume_size_gb >= 1
    error_message = "odoo_filestore_volume_size_gb must be at least 1 (DO block-volume minimum)."
  }
}

variable "odoo_image_tag" {
  description = "Tag of the grove-odoo image to deploy (ghcr.io/goldberry-playground/grove-odoo:<tag>). 'latest' tracks main; pin to a SHA for a reproducible prod release. PINNED 2026-12-02 (Train #6): prod was moved to this tag by scripts/prod-odoo-image-apply.sh (digest sha256:a890dd07e1e852d182c3bc4321a03cc505c88154b5219b7b1d06e936f771505d, Odoo 19.0-20261102); this default is a catch-up so the next rebuild does not go back to 'latest' (docs/RUNBOOK-release-train.md)."
  type        = string
  default     = "07a3bbe0268dd46a5c33d21b98ba6179d9300f0f"
}

variable "custom_modules_ref" {
  description = "grove-odoo-modules git ref the prod custom-modules-sync (git-sync) sidecar checks out into /workspace/current. MUST be a pinned 40-char commit SHA -- prod NEVER tracks a moving branch (a merge to grove-odoo-modules main would otherwise auto-deploy to prod within GITSYNC_PERIOD with no review gate). Same reproducible-release rationale as var.odoo_image_tag. Bumping this is a reviewed infra PR (see the 'Custom modules' section of the repo README). GOL-484 checkout go-live (board-approved 2026-08-07, interaction 5b2c6abb): bumped to 8accb94 -- the first checkout-capable grove_headless HEAD (checkout d565b58 + 3-tenant Stripe webhook verify ff8eefb/GOL-1020 + per-unit deposit split 6f62dd5/GOL-1036 + destination WV tax c44e72c/GOL-1021 + itemized line_items 56dcdf4/GOL-1057). Confirmed exposes /grove/api/v1/products|cart|shipping|stripe/webhook, which the prior pin f8ef75d1 (and the live root-compose pin 515dcb3f) predate -- live prod 404s on those routes today (GOL-484 recon). Prod grove_headless is UNINSTALLED (GOL-1258 prod-DB check), so on the go-live rebuild the entrypoint's revision-advance path runs --init=base,grove_headless (a FRESH install, not an upgrade -- GOL-1214 sign-off); no migration, no data-loss risk (bare managed PG, only default company id 1). BUMPED 2026-08-27 to 31e641e6 (+23 commits) for the 08-28 launch: ships the checkout money-path fixes merged 2026-08-24 that reach prod via no other artifact -- #93 gate checkout charging on the shipping calendar (GOL-1309), #110 in-window bareroot preorder charges the $10 deposit not 100% (GOL-1666 s1), #113 farm-pickup bareroot window derives from the FARM zone (GOL-1669); also #83 WV tax on pickup (GOL-1303), #92 fail-open shipping calendar on wrong-shape JSON (GOL-1311), #98 per-zone fulfillment in the rate feed (GOL-1386), #109 preorder-deposit email lines (GOL-1666). CORRECTION: the GOL-1258 'grove_headless is UNINSTALLED' statement above is STALE -- verified 2026-08-27 by public probe (/grove/api/v1/health, /products, /cart, /shipping/options, /zone all 200 on odoo.gatheringatthegrove.com), so the entrypoint's revision-advance path runs --update=grove_headless, NOT a fresh --init install. RETARGET 2026-08-30 (GOL-461, Josh directive): default moved 31e641e6 -> 528dc73 (grove-odoo-modules main HEAD) so the pin also carries the Shippo fixes #123 (query-token webhook auth + real ship-from street, replacing SET_AT_DEPLOY) which are NOT ancestors of 31e641e6. Reviewed HEAD at prep time; re-pin to main HEAD at apply. PRICING IMPACT: this pin also carries rate-checker refreshes #107 (08-15) and #111 (08-24) -- all 30 zone/box rates rise ~80-120% (e.g. zone_2/b32 31.00 -> 68.00). Prod verified serving the OLD rate table on 2026-08-27 (GET /grove/api/v1/shipping/rates), so merging this CHANGES LIVE CUSTOMER SHIPPING PRICES. BUMPED 2026-09-03 to 0f978e0d (+17 commits over 528dc73): ships the GOL-1933 post-purchase ops chain (#140 -- new-order Discord + merchant-email alerts, persisted grove_fulfillment) that prod needs for order alerting and pickup-vs-ship visibility; also carries #139 least-cost ground selection (GOL-1906) and the 2026-08-31 zone-rate refresh #129 -- live shipping rates CHANGE again, review the rate diff before apply. Re-pin to grove-odoo-modules main HEAD at apply so the fulfilment-badge follow-up (grove-odoo-modules #174) rides the same rebuild. BUMPED 2026-09-07 to 2c4b1b88 (+24 commits over 0f978e0d = grove-odoo-modules main HEAD) for the FLATWOODS promo go-live (CEO directive GOL-2088, Josh session 2026-09-07): ships #179 headless promo-code redemption (grove_headless applies sale_loyalty `with_code` at checkout) -- the backend that makes the FLATWOODS code advertised from Mon 09-07 and offered by grove-sites #700 actually redeem; also the USPS Ground Advantage sender+recipient contact fix 411bd9d3 (GOL-1906, resolves `sender_info_missing`). This delta ALSO carries: deposit-only checkout backend 8365cea1 (GOL-2052) -- INERT in prod until grove-sites #172 lands the frontend that exercises it; bareroot shared-potted-pool 396771c7 (GOL-2031); terminal fulfilment state machine 150042603f (GOL-1981); branded shipment notice abaabb27 (GOL-1975); and the 09-01/09-05 zone-rate refreshes 1f851b39/2249dfd8 -- the prior rate-change concern is RETIRED (GOL-1906 finding: the published table is already cheapest-of-both). Review the full 24-commit delta and rate diff before the board-gated droplet rebuild; re-pin to main HEAD at apply if newer QA-soaked commits have landed. BUMPED 2026-09-08 to 34cc4548 (GOL-2230, spun out of the GOL-2134 P0 incident): this is a DEFAULT-CATCH-UP, not a roll-forward. The GOL-2134 xmlid-severance incident was resolved by hand-editing /etc/grove/.env CUSTOM_MODULES_REF on the running prod droplet to 34cc4548 (grove_headless 33.0 -- #187 severed-xmlid repair, ancestor of main) while ignore_changes kept `terraform apply` off the box. The tfvars default, however, still lagged at 2c4b1b88 (grove_headless 32.x, the pre-repair pin), so the NEXT droplet REBUILD -- the one that activates GOL-2125 ship-from env, the Discord orders webhook, and the dedicated Stripe key -- would have rolled grove_headless BACK to 2c4b1b88 unless run with an easy-to-forget `-var custom_modules_ref=34cc4548...` override, re-opening the exact incident (out-of-state checkout 500s + un-deployable severed-xmlid state). Bumping the default to match the prod-live pin makes that override UNNECESSARY and the rebuild rollback-safe. Deliberately pinned to EXACTLY 34cc4548 (the running SHA), NOT main HEAD (10 commits ahead as of 2026-09-08) -- the point is to converge the default onto what prod is already serving, not to ship un-staged commits on the next rebuild. Verified 34cc4548 exists and is a direct ancestor of grove-odoo-modules main (compare 34cc4548...main = 10 ahead, 0 behind). BUMPED 2026-09-14 to 22fbb71ead189c4da627528b8b86b5ced6fdaefa (grove-odoo-modules main HEAD; GOL-2278, DRIFT FIX over the #650 reconcile). Terra deployed the shipping/compliance batch #216 (squash of grove-odoo-modules #214/#218/#219 -- the bareroot-overcharge fix: TN -> zone_7, AR/MO/IA -> zone_6) live to prod on 2026-09-14 (GOL-2276/GOL-2268) by hand-editing /etc/grove/.env CUSTOM_MODULES_REF 098422d2 -> 22fbb71 on the running droplet; live registry confirmed the overcharge stopped. The #650 reconcile (merged 2026-09-14) had pinned the tfvars default to 098422d2 -- the pre-fix baseline that was live at #650 authoring time -- so the NEXT prod TF apply / droplet rebuild would have git-sync-reverted grove_headless BACK to 098422d2 and re-opened the TN/AR/MO/IA overcharge. This bump converges the default onto the prod-live SHA so the rebuild is rollback-safe (no easy-to-forget -var override needed), same DEFAULT-CATCH-UP rationale as the 34cc4548 entry above. Verified 22fbb71 exists and IS grove-odoo-modules main HEAD (compare 22fbb71...main = identical, 0 ahead / 0 behind). Only custom_modules_ref changes -- hub/tenant image tags are unaffected. BUMPED 2026-09-14 (later same day) to 0b36ecfa7dfc27ad7f17f5917652a3287221f124 (grove-odoo-modules main HEAD; GOL-2238 / GOL-2125 rebuild prep). Prod was hand-bumped 22fbb71 -> 0b36ecfa live on 2026-09-14 (GOL-2238 P1: #235 retires zone_6/7, TN -> zone_1, AR/MO/IA -> zone_5), so the tfvars default (still 22fbb71) again lagged the running droplet -- the imminent GOL-2125 money-flow rebuild (activates the dedicated Discord ORDERS webhook, the dedicated Stripe backend key env, ship-from contact #644, and web.base.url GOL-1875) would have git-sync-reverted grove_headless BACK to 22fbb71 and re-opened the zone_6/7 overcharge unless run with an easy-to-forget -var custom_modules_ref override. Same DEFAULT-CATCH-UP rationale as the 34cc4548 / 22fbb71 entries above: converge the default onto the prod-live SHA so the rebuild is rollback-safe with NO -var override. Verified 0b36ecfa exists, IS grove-odoo-modules main HEAD, and is a clean descendant of 22fbb71 (compare 22fbb71...0b36ecfa = 3 ahead / 0 behind). RECONCILE 2026-09-29: converge the committed default onto the live git-sync pin 19b1cbfbed3c (drift-only, no roll-forward). Train 1 promote 2026-09-23; live SHA read from /etc/grove/.env on grove-prod-odoo 2026-09-29 RECONCILE 2026-09-30: converge the committed default onto the live git-sync pin bbb580e09218 (drift-only, no roll-forward). GOL-2677 P1 promote (Leg B) RECONCILE 2026-10-02: converge the committed default onto the live git-sync pin 8f0da18890ef (drift-only, no roll-forward). pre-Train-2 reconcile, live grove_headless 19.0.1.55.3 (#297) RECONCILE 2026-10-05: converge the committed default onto the live git-sync pin 4b9042e0d45f (drift-only, no roll-forward). GOL-3014: the committed default lagged the running grove-prod-odoo droplet by FIVE commits (8f0da188 / 19.0.1.55.3 vs live 4b9042e0 / 19.0.1.55.5, hand-bumped 19:19Z), so the next prod TF apply or droplet rebuild would have git-sync-reverted grove_headless and re-opened FOUR money-path fixes that are already live: 219de32e deposit PICKUP settle on collection (GOL-2893 #303), 082ab575 deposit settle on Pirate Ship label import (GOL-2901 #305), 5502c651 wave + hand-bought label + mark-shipped for deposit SHIP (GOL-2895 #304), fa8455ef off-session settlement accepting the saved method TYPE not card-only (S00357 Stripe Link #313). Same DEFAULT-CATCH-UP rationale as the 34cc4548 / 22fbb71 / 0b36ecfa entries above. 4b9042e0 is NOT an ancestor of grove-odoo-modules main -- it is the tip of hotfix/deposit-settlement-prod-pin, so it is additionally tagged prod-pin-2026-10-05-v19.0.1.55.5 to keep the rollback target durable against deletion of that branch. Rolling prod FORWARD to main (19.0.1.63.0, the GOL-3007 consult gate) is a separate CEO-gated money-flow deploy tracked on GOL-3014 and is deliberately NOT folded in here. RECONCILE 2026-10-07: converge the committed default onto the live git-sync pin 0f09f5ec8fe5 (drift-only, no roll-forward). Train #2 promote (Leg B) RECONCILE 2026-10-08: converge the committed default onto the live git-sync pin 4da9ca1c2d0e (drift-only, no roll-forward). Hotfix promote: pre-order waves + fall pickup (gom #326, #330) RECONCILE 2026-10-14: converge the committed default onto the live git-sync pin da63b7897793 (drift-only, no roll-forward). Hotfix promote (Leg B): bareroot p-boxes + label + flat $2.50 rates (GOL-3285, Josh 2026-10-13) RECONCILE 2026-10-21: converge the committed default onto the live git-sync pin c58fa05a38f7 (drift-only, no roll-forward). gom #359 storefront-capture hotfix promoted to prod 2026-10-21 10:08Z (grove_headless 19.0.1.80.0); found by prod-modules-pin-drift run 39645731189 RECONCILE 2026-10-30: converge the committed default onto the live git-sync pin 1f8af7decc53 (drift-only, no roll-forward). Printify quote hotfix (Leg B) RECONCILE 2026-10-30: converge the committed default onto the live git-sync pin 969226bb0ef3 (drift-only, no roll-forward). Abandoned API-cart autovacuum hotfix RECONCILE 2026-11-05: converge the committed default onto the live git-sync pin 714a601627a8 (drift-only, no roll-forward). Train #4 release promote (Leg B) RECONCILE 2026-11-18: converge the committed default onto the live git-sync pin 32321e4d3323 (drift-only, no roll-forward). Train #5 promote (Leg B) RECONCILE 2026-12-02: converge the committed default onto the live git-sync pin 5948f959695b (drift-only, no roll-forward). Train #6 promote (Leg B) RECONCILE 2026-12-12: converge the committed default onto the live git-sync pin abf5923dc645 (drift-only, no roll-forward). Calendar evening-series hotfix (grove-odoo-modules 472 + 474), live 2026-12-12 RECONCILE 2026-12-21: converge the committed default onto the live git-sync pin 0f447ba5224c (drift-only, no roll-forward). Train #7 promote (Leg B)"
  type        = string
  default     = "0f447ba5224ce80880580d022d3f33e3ae7bdabc"

  validation {
    condition     = can(regex("^[0-9a-f]{40}$", var.custom_modules_ref))
    error_message = "custom_modules_ref must be a full 40-char lowercase hex commit SHA -- branch names like 'main'/'HEAD' are rejected so prod can never track a moving ref (GOL-892)."
  }
}

# === Track 2 (ADR-007 Phase 6, GOL-105/GOL-116) - App Platform frontends =====

variable "app_instance_size_slug" {
  description = "App Platform instance size for all four frontends. Prod runs the PROFESSIONAL (dedicated-CPU) tier apps-d-1vcpu-0.5gb (~$12/mo each => ~$48/mo for 4, ADR-007 D6) vs QA L3's basic apps-s-1vcpu-0.5gb (~$5/mo). The pro tier buys dedicated CPU + zero-downtime deploys under real market-season load. Free-form string passed to the DO API; validate against `doctl apps tier instance-size list` before changing."
  type        = string
  default     = "apps-d-1vcpu-0.5gb"
}

variable "hub_image_tag" {
  description = "Tag of the grove-hub image on GHCR (ghcr.io/goldberry-playground/grove-hub:<tag>) that App Platform pulls. GOL-1304 Option-A ruling (ratified 2026-08-12, launch-gate Aug 20): prod pins a 40-char grove-sites commit SHA -- it NEVER tracks a moving 'latest'. Same reproducible-release rationale + validation as var.custom_modules_ref: a 'latest' retag from grove-sites CI must not silently ship to prod (and with GHCR-sourced apps deploy_on_push never even fires -- GOL-1607 -- so an unpinned 'latest' is BOTH un-gated and unobservable). Bumping this is a reviewed infra PR whose deploy step is an explicit `doctl apps create-deployment` (grove-sites do-app-redeploy primitive, PR #547). The default below is the live pin; promote-storefronts.yml rewrites it on every promote (Train #6, 2026-12-02: 2bd9dd43). History, first pin 2436786c: grove-sites main HEAD as of 2026-08-31 (docker.yml built+pushed all four images at this SHA, run success 2026-08-31T11:11Z). GOL-1850 promotion of record -- the grove-nursery-prod app was already rolled live to this SHA out-of-band on 2026-08-31T13:10Z to clear the P0 GOL-1822 shipping under-quote; applying this pin converges hub/goldberry/ggg to the same reviewed commit and makes nursery's live state match SoR (no-op deploy for nursery). Supersedes the never-applied e77fcb0f pin (live prod is still on the earlier b84d7678 for the three non-nursery apps)."
  type        = string
  default     = "4355174bf64a827a39b7a20e9c59ca96686df1c7"

  validation {
    condition     = can(regex("^[0-9a-f]{40}$", var.hub_image_tag))
    error_message = "hub_image_tag must be a full 40-char lowercase hex grove-sites commit SHA -- 'latest'/branch names are rejected so prod can never track a moving GHCR tag (GOL-1304 Option-A)."
  }
}

variable "tenant_image_tag" {
  description = "Tag of the grove-goldberry / grove-ggg / grove-nursery images on GHCR that the tenant App Platform apps pull. One shared tag because grove-sites CI publishes all four images from the same commit -- pinning tenants to different tags would deploy skewed monorepo states. GOL-1304 Option-A: a pinned 40-char SHA, same rationale + validation as var.hub_image_tag / var.custom_modules_ref. The default below is the live pin and always equals var.hub_image_tag (Train #6, 2026-12-02: 2bd9dd43). History, first pin 2436786c == the same commit as var.hub_image_tag (grove-sites main HEAD 2026-08-31; carries the GOL-1822 Format-card per-box-floor shipping fix, PR #587). GOL-1850: grove-nursery-prod was moved to this SHA live on 2026-08-31T13:10Z to clear the P0 shipping under-quote and is ALREADY serving it -- applying this pin is a no-op for nursery and rolls goldberry/ggg forward from the live b84d7678 to the same reviewed commit."
  type        = string
  default     = "4355174bf64a827a39b7a20e9c59ca96686df1c7"

  validation {
    condition     = can(regex("^[0-9a-f]{40}$", var.tenant_image_tag))
    error_message = "tenant_image_tag must be a full 40-char lowercase hex grove-sites commit SHA -- 'latest'/branch names are rejected so prod can never track a moving GHCR tag (GOL-1304 Option-A)."
  }
}

variable "grove_revalidate_secret" {
  description = "Signed-webhook secret for grove-sites' /api/revalidate endpoint (all four apps share it). Rotates whenever this TF applies with a new value; consumers (Odoo webhooks, Ghost webhooks) need re-seeding when it changes. GENERAL (not SECRET) scope on the app, same provider-drift reason as odoo_api_keys. >=32 chars; generate with `openssl rand -hex 32`. Read from 1Password via TF_VAR_grove_revalidate_secret -- no default so a bare apply cannot ship a placeholder secret to prod."
  type        = string
  sensitive   = true
  validation {
    condition     = length(var.grove_revalidate_secret) >= 32
    error_message = "grove_revalidate_secret must be at least 32 characters (use `openssl rand -hex 32`)."
  }
}

variable "odoo_api_keys" {
  description = "Per-tenant Odoo API keys (bearer auth for authenticated /grove/api/v1 endpoints, e.g. order creation). Global-scope res.users.apikeys records minted on the PROD Odoo -- Odoo 19 bearer auth requires scope NULL keys. GENERAL (not SECRET) scope on the app: DO returns SECRET envs encrypted, so the provider re-diffs them every plan (upstream provider issues #869/#514) and would fire the nightly drift alert forever. The value lives in TF state regardless of type; state stays in the Spaces backend, never in the repo. Keys are revocable in Odoo (Settings -> Users -> API Keys). Read from TF_VAR_odoo_api_keys (op://Grove Prod/odoocker/ODOO_API_KEYS_TF_JSON, in CI and in .env.op). REQUIRED, no default: the old prod-stub default meant a run that forgot to map the var shipped a stub instead of failing (2026-10-19). OPTIONAL extra key `hub` (GOL-3495): when present it becomes ODOO_API_KEY on grove-hub-prod for the hub newsletter signup; when absent the hub env is omitted and the route answers 503 newsletter_not_configured (the safe gate). Mint on the prod Odoo with `TENANTS=hub scripts/mint_storefront_keys_shell.py` and MERGE into the existing JSON map."
  type        = map(string)
  sensitive   = true
  validation {
    condition     = alltrue([for t in ["goldberry", "ggg", "nursery"] : contains(keys(var.odoo_api_keys), t)])
    error_message = "odoo_api_keys must contain keys: goldberry, ggg, nursery."
  }
  validation {
    condition     = alltrue([for v in values(var.odoo_api_keys) : trimspace(v) != "" && !startswith(v, "prod-stub")])
    error_message = "odoo_api_keys has an empty or prod-stub* value. Map TF_VAR_odoo_api_keys from op://Grove Prod/odoocker/ODOO_API_KEYS_TF_JSON."
  }
}

variable "ghost_content_keys" {
  description = "Per-frontend Ghost Content API keys for the live blog.* hosts on the Track-1 blogs droplet. Read from TF_VAR_ghost_content_keys (op://Grove Prod/odoocker/GHOST_CONTENT_KEYS_TF_JSON, in CI and in .env.op). REQUIRED, no default: CI never mapped this var, so every promote shipped the old prod-stub default and every blog Content API call 401'd (found 2026-10-19). Content keys are read-only + rotatable in Ghost (Admin -> Settings -> Integrations), so GENERAL scope is fine."
  type        = map(string)
  sensitive   = true
  validation {
    condition     = alltrue([for t in ["hub", "goldberry", "ggg", "nursery"] : contains(keys(var.ghost_content_keys), t)])
    error_message = "ghost_content_keys must contain keys: hub, goldberry, ggg, nursery."
  }
  validation {
    condition     = alltrue([for v in values(var.ghost_content_keys) : trimspace(v) != "" && !startswith(v, "prod-stub")])
    error_message = "ghost_content_keys has an empty or prod-stub* value. Map TF_VAR_ghost_content_keys from op://Grove Prod/odoocker/GHOST_CONTENT_KEYS_TF_JSON."
  }
}

variable "ghost_smtp_host" {
  description = "Mailgun SMTP relay host for Ghost transactional email (GOL-248). US region default; use smtp.eu.mailgun.org for an EU account."
  type        = string
  default     = "smtp.mailgun.org"
}

variable "ghost_smtp_port" {
  description = "Mailgun SMTP submission port. 587 = STARTTLS (mail__options__secure=false)."
  type        = string
  default     = "587"
}

variable "ghost_staff_device_verification" {
  description = "Ghost 6 staff-login device-verification (GOL-248). Kept false until Mailgun SMTP is populated + verified live, then flipped to \"true\" via TF_VAR_ghost_staff_device_verification so a broken transport can't 500 staff logins."
  type        = string
  default     = "false"
}

variable "ghost_smtp" {
  description = "Per-tenant Mailgun SMTP credentials for Ghost transactional email (GOL-248). Each tenant sends from a distinct mg.<domain> sending subdomain. Empty stub creds keep `plan` working until Mailgun is provisioned (GOL-248 API-key step); with empty user/pass the SMTP transport is inert and staffDeviceVerification stays false, so no regression pre-cutover. Read from TF_VAR_ghost_smtp (sourced from 1Password) at cutover."
  type = map(object({
    user = string
    pass = string
    from = string
  }))
  sensitive = true
  # `from` is a bare address (no display name): the droplet backup script
  # sources this .env in bash, so spaces/<> would break `set -euo pipefail`.
  # Ghost falls back to the publication title as the sender display name.
  default = {
    # hub sends from `send.`, NOT `mg.` — mg.gatheringatthegrove.com is
    # registered to a Mailgun account we do not control and carries live DNS
    # (see scripts note 9 in mailgun-domains.sh). Verified 2026-08-07: the
    # Mailgun account holds send.gatheringatthegrove.com (active) and has no
    # mg.gatheringatthegrove.com. Using `mg.` here silently fails to deliver.
    hub       = { user = "", pass = "", from = "noreply@send.gatheringatthegrove.com" }
    goldberry = { user = "", pass = "", from = "noreply@mg.goldberrygrove.farm" }
    ggg       = { user = "", pass = "", from = "noreply@mg.woodworkingeorge.com" }
    nursery   = { user = "", pass = "", from = "noreply@mg.atthegrovenursery.com" }
  }
  validation {
    condition     = alltrue([for t in ["hub", "goldberry", "ggg", "nursery"] : contains(keys(var.ghost_smtp), t)])
    error_message = "ghost_smtp must contain keys: hub, goldberry, ggg, nursery."
  }
}

# === Observability — platform plane (GOL-381) ===============================

variable "discord_webhook_url" {
  description = "Discord webhook for #grove-ops paging. observability.tf appends Discord's Slack-compat suffix (`/slack`) so DigitalOcean's Slack-shaped alert payload is accepted — DO has no native Discord target. Secret: never inline it; injected as TF_VAR_discord_webhook_url via `op run` (1P field: discord_webhook_url). Empty string is NOT valid: it would silently produce alerts that page nowhere. Also shipped BARE as CAPTURE_ALERT_WEBHOOK_URL on grove-hub-prod / grove-goldberry-prod / grove-nursery-prod (GOL-3495): the storefront newsletter capture 5xx alert posts a Discord-native payload to it directly."
  type        = string
  sensitive   = true

  validation {
    # A malformed/blank webhook does not fail the apply — DO accepts the alert
    # and simply never delivers. That is a silent monitoring outage, so it is
    # caught here at plan time instead.
    condition     = can(regex("^https://(discord\\.com|discordapp\\.com)/api/webhooks/[0-9]+/[A-Za-z0-9_.-]+$", var.discord_webhook_url))
    error_message = "discord_webhook_url must be a bare Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>) with NO trailing /slack — observability.tf appends that itself."
  }
}

variable "alert_emails" {
  description = "Email recipients for production platform-plane alerts. Kept as a second delivery path alongside Discord on every alert: email does not depend on the webhook being valid or on anyone having Discord open."
  type        = list(string)
  default     = ["joshua_dunbar@me.com"]

  validation {
    condition     = length(var.alert_emails) > 0
    error_message = "alert_emails must not be empty — Discord alone is a single delivery path."
  }
}

variable "alert_discord_channel" {
  description = "Human-readable channel label carried in DO's Slack payload. Inert for delivery (Discord routes by webhook, not by this field) but the provider requires it; it shows up in the alert body, so it should name where the page is expected to land."
  type        = string
  default     = "#grove-ops"
}

variable "uptime_check_targets" {
  description = "Public URLs probed by DO's global uptime network, keyed by a short name used in the check/alert names. Defaults cover ONLY hosts verified serving HTTP 200 (blogs 2026-07-15; storefront apexes + prod Odoo /health 2026-10-22, GOL-3589); blog.gatheringatthegrove.com + blog.goldberrygrove.farm are deliberately excluded while they return 404, because a permanently-red alert trains responders to ignore the channel. Add them here once they serve."
  type        = map(string)
  default = {
    blog-ggg     = "https://blog.woodworkingeorge.com/"
    blog-nursery = "https://blog.atthegrovenursery.com/"

    # GOL-3589: the revenue surface. Storefront apexes = local.tenants (the same
    # map apps.tf registers as App Platform PRIMARY domains); Odoo via the
    # grove_headless health route, which answers {"status":"ok"} without an
    # X-Grove-Tenant header. All five verified 200 in <1s on 2026-10-22.
    hub         = "https://gatheringatthegrove.com/"
    goldberry   = "https://goldberrygrove.farm/"
    ggg         = "https://woodworkingeorge.com/"
    nursery     = "https://atthegrovenursery.com/"
    odoo-health = "https://odoo.gatheringatthegrove.com/grove/api/v1/health"
  }
}

variable "uptime_latency_threshold_ms" {
  description = "Response-time ceiling (ms) for the per-check latency alert (observability.tf). 2000ms is ~10x the steady-state edge latency measured 2026-10-22 (100-800ms): it pages on a genuinely degraded origin, not on CF/App Platform jitter. Raise it here (not per-alert) if storefront cold starts prove noisy."
  type        = number
  default     = 2000
}

variable "blog_apex_redirects_enabled" {
  description = "Enable the narrow apex/content/* → blog.<apex>/content/* 301 asset redirect (redirects.tf). Default true POST-CUTOVER (GOL-1545, applied 2026-08-14): both hub + goldberry apexes serve App Platform and blog.* is healthy, so the /content/* asset redirect is permanently on. Pre-cutover this was default false and gated ON with -var=blog_apex_redirects_enabled=true (see docs/RUNBOOK-apex-launch-cutover.md Step 3) so it could not shadow an un-cutover apex; that gate is now spent. Flipping the default codifies the live state so a bare apply cannot silently DISABLE the redirect. This is a NARROW /content/* rule only — the apex root and storefront routes must reach the App Platform origin, so it must never match `/`."
  type        = bool
  default     = true
}

variable "blog_headless_demote_enabled" {
  description = "Demote the blog.* Caddy vhosts on the blogs droplet to headless (blogs.tf → compose/Caddyfile-blogs.tpl). Default true POST-ACTIVATION (GOL-1530, applied 2026-08-17 via the board-approved standalone `-replace=digitalocean_droplet.blogs` window — see GOL-1618): each blog.* vhost passes through ONLY the headless surface (/ghost/*, /content/*, /members/*) and 301-redirects every other path to the brand's React blog route on the apex (hub → /journal/{slug}, goldberry → /blog/{slug}, ggg+nursery → apex root). This is the blog.* mirror of var.blog_apex_redirects_enabled (the apex /content/* side). Pre-activation this was default false and gated ON with -var=blog_headless_demote_enabled=true in the droplet-replace window (docs/RUNBOOK-apex-launch-cutover.md Step 2b) so it could not flip before the apex DNS repoint (else readers loop apex 302 → blog 301 → apex); that gate is now spent — all 4 apexes serve App Platform. Flipping the default codifies the live state so a future droplet REPLACE re-renders user_data with the demote ON (feeds cloud-init user_data ⇒ ForceNew; under lifecycle ignore_changes[user_data] a bare plan stays a no-op, so this default only takes effect on the next -replace). Rollback = set back to false and -replace."
  type        = bool
  default     = true
}

variable "apex_cutover_live_keys" {
  description = "Per-apex switch for the App Platform Host-override Origin Rule (apex-cutover.tf). Each tenant key (hub/goldberry/ggg/nursery) listed here gets its http_request_origin Host-rewrite rule CREATED. Default [] (empty) ⇒ no rule, no CF API call ⇒ merge is inert. This is deliberately per-apex, NOT a single bool: the rule fires for every request to <apex> regardless of DNS, so enabling it for an apex still pointed at Ghost breaks that apex. Add a key ONLY in lockstep with flipping that apex's DNS to the proxied CNAME (canary order for GOL-1279/GOL-1390: [\"ggg\"] validation apex → then hub/goldberry/nursery). CONVERGENCE INVARIANT (finding #1, review 2026-08-12): this committed default is the SOURCE OF TRUTH and MUST equal the set of apexes currently live on the rule. Advance it (in a committed PR) immediately after each apex verifies — do NOT rely on the in-window `-var` override alone. prod-plan-guard.yml and every var-less `terraform apply` plan against THIS default; if it lags reality they plan DESTRUCTION of the live rule → flipped apex 403s and the guard goes permanently red. Requires the CF token to carry Origin/Config Rules Edit on the brand zones (see apex-cutover.tf token-scope note). See docs/RUNBOOK-apex-launch-cutover.md."
  type        = set(string)
  default     = ["ggg", "hub", "goldberry", "nursery"] # GOL-1279/GOL-1390: ggg + hub/gatheringatthegrove.com + goldberry/goldberrygrove.farm cut over to App Platform 2026-08-14. GOL-1545 item #4 (2026-08-18): nursery/atthegrovenursery.com reconciled into state — it was registered out-of-band with apex PRIMARY + www ALIAS; both are now codified on digitalocean_app.tenant["nursery"] (apps.tf: PRIMARY via this key, www ALIAS via the nursery-only domain block), so this key is safe to include. All four verified live (200 + x-do-orig-status:200 + x-do-app-origin, apex root reaches the app). CONVERGENCE INVARIANT: this committed default MUST equal the set of apexes live on the App Platform domain registration; do not let it lag reality or a var-less apply plans DESTRUCTION of the live domain(s).

  validation {
    condition     = alltrue([for k in var.apex_cutover_live_keys : contains(["hub", "goldberry", "ggg", "nursery"], k)])
    error_message = "apex_cutover_live_keys may only contain tenant keys: hub, goldberry, ggg, nursery."
  }
}

# --- Grove assets (ADR-009 amendment 2026-08-02, GOL-1122) -------------------
# ADR-009 states the hub "already holds" these in its deploy env. It did not:
# verified 2026-08-03 via `doctl apps spec get d5fa7795-...` that none of the
# three were on grove-hub-prod, so /api/assets/optimize was returning 503
# not_configured to every caller. These three variables are what put them there.
# GENERAL (not SECRET) app scope for the same provider re-diff reason documented
# on odoo_api_keys. No defaults, per grove_revalidate_secret's precedent: a bare
# apply must not be able to ship a placeholder credential to prod.

variable "grove_assets_key" {
  description = "Spaces access key ID for the grove-assets bucket, read by packages/assets spacesConfigFromEnv() on the hub's /api/assets/optimize upload path (and the social/ re-host seam per ADR-009). Minted by environments/assets as digitalocean_spaces_key.assets_rw and copied into 1Password by hand. Read from TF_VAR_grove_assets_key -- note the 1P field is named grove_assets_access_key_id, not grove_assets_key."
  type        = string
  sensitive   = true
}

variable "grove_assets_secret" {
  description = "Spaces secret key paired with grove_assets_key (same digitalocean_spaces_key.assets_rw). Read from TF_VAR_grove_assets_secret -- 1P field is grove_assets_secret_key."
  type        = string
  sensitive   = true
}

variable "grove_assets_optimize_token" {
  description = "Shared bearer token the discord-bridge presents to the hub's /api/assets/optimize. apps/hub/lib/assets/service.ts checkAuth() returns 503 not_configured when this is empty rather than failing loudly -- which is exactly how the unset prod value went unnoticed. The SAME value must also be set on the grove-discord-bridge App Platform app (DO UI; its committed spec is all REPLACE_ME placeholders, so never `doctl apps update --spec` that file)."
  type        = string
  sensitive   = true
}

# --- Prod checkout Stripe keys (GOL-973) -------------------------------------
# DEDICATED backend key, NOT a storefront key. Runbook §4 (docs/RUNBOOK-
# checkout-stripe-guardrails.md): QA shares one stripe-nursery-qa key between
# the storefront and grove_headless as an accepted QA-only shortcut; prod must
# not repeat it, or revoking a storefront key would also kill checkout (a
# self-inflicted revenue outage). These resolve from their OWN 1Password item
# (see .env.op). The global var.stripe_test_secret_key fallback was RETIRED in
# GOL-3802: prod secret keys are per-tenant only (stripe_secret_key_{tenant}
# below). Empty default keeps plan/apply working and
# checkout INERT until CFO mints the live keys AND the board greenlights a
# prod-checkout rebuild (activation replaces the droplet — board-gated per
# GOL-920). Sensitive so the value never prints in plan/apply output.
variable "web_base_url" {
  description = "GOL-1859: the prod host Odoo bakes into every ABSOLUTE URL it generates — password-reset / set-password links, sale-order + customer-portal links, e-commerce/website links, and report.url. odoo/entrypoint.sh seed_web_base_url() upserts `web.base.url` + `web.base.url.freeze=True` (and report.url) from this value on every boot, so an immutable droplet rebuild (GOL-920) never silently reverts to Odoo's http://localhost:8069 default. NOT a secret; NO trailing slash (e.g. https://odoo.gatheringatthegrove.com pre-apex-cutover, or the hub apex per GOL-287 once cut over — decision pending, see GOL-1859). Empty default keeps apply/plan working and the seed inert until the launch host is confirmed and the value is populated (read via TF_VAR_web_base_url / op:// ref). user_data is in ignore_changes, so landing this is inert until a board-gated rebuild."
  type        = string
  default     = ""
  validation {
    condition     = var.web_base_url == "" || can(regex("^https?://[^/]+$", var.web_base_url))
    error_message = "web_base_url must be empty or an absolute origin with NO trailing slash (e.g. https://odoo.gatheringatthegrove.com)."
  }
}

variable "stripe_test_webhook_secret" {
  description = "LEGACY single-tenant webhook signing secret (whsec_...) — DELIBERATELY LEFT UNSET IN PROD (Josh directive 2026-08-27, GOL-973). With three separate live Stripe accounts a single fallback secret can only bind ONE, the exact failure mode Gap A identified. grove_headless `_configured_webhook_secrets()` filters empties before building the verify try-list, so an unset legacy var is simply skipped. Prod verifies exclusively via the three per-tenant `stripe_webhook_secret_{tenant}` vars below. Var retained (empty default) only so the shared cloud-init/compose template still resolves; do NOT wire an op:// ref for it."
  type        = string
  sensitive   = true
  default     = ""
}

# Per-tenant Stripe webhook signing secrets (GOL-973 Gap A, mirrors QA GOL-1016).
# grove_headless controllers/main.py `_configured_webhook_secrets()` tries EACH
# non-empty secret against the incoming Stripe-Signature (GOL-1020) so all three
# LLC storefronts can sign the ONE prod Odoo endpoint
# (odoo.gatheringatthegrove.com/grove/api/v1/stripe/webhook). Each resolves from
# its OWN field on the `op://Grove Prod/stripe` item (registered + vaulted by
# Josh 2026-08-27; see .env.op). Empty default => that tenant's secret is simply
# not tried, so this scaffold is inert until a board-gated rebuild activates it.
variable "stripe_webhook_secret_nursery" {
  description = "Stripe LIVE webhook signing secret (whsec_...) for the At The Grove Nursery prod Stripe account — the launch revenue path. Its own field `stripe_webhook_secret_nursery` on `op://Grove Prod/stripe`; read via TF_VAR_stripe_webhook_secret_nursery. Injected into /etc/grove/.env lowercase; grove_headless reads it via os.environ. Empty default keeps apply/plan working and this tenant's webhook verification inert until provisioned + board-greenlit."
  type        = string
  sensitive   = true
  default     = ""
}

variable "stripe_webhook_secret_ggg" {
  description = "Stripe LIVE webhook signing secret (whsec_...) for the G3 / Woodworking George prod Stripe account. Its own field `stripe_webhook_secret_ggg` on `op://Grove Prod/stripe`; read via TF_VAR_stripe_webhook_secret_ggg. Staged but inert at launch (GGG has nothing sellable yet — Josh 2026-08-27). Empty default keeps apply/plan working until provisioned + board-greenlit."
  type        = string
  sensitive   = true
  default     = ""
}

variable "stripe_webhook_secret_goldberry" {
  description = "Stripe LIVE webhook signing secret (whsec_...) for the Goldberry Grove prod Stripe account (stickers). Its own field `stripe_webhook_secret_goldberry` on `op://Grove Prod/stripe`; read via TF_VAR_stripe_webhook_secret_goldberry. Injected into /etc/grove/.env lowercase; grove_headless reads it via os.environ. Empty default keeps apply/plan working until provisioned + board-greenlit."
  type        = string
  sensitive   = true
  default     = ""
}

variable "stripe_secret_key_goldberry" {
  description = "Stripe LIVE restricted secret key (rk_live_...) for the goldberry storefront's checkout, charging into Goldberry Grove LLC (acct_1RbD4BIYoWGe7JHE). From `op://Grove Prod/stripe/goldberry_stripe_key` via TF_VAR_stripe_secret_key_goldberry. Rendered into /etc/grove/.env lowercase; grove_headless _tenant_secret_key() reads it; there is no global fallback key in prod (retired GOL-3802). All three per-tenant keys must be set together (a tenant without one 503s once any is set). user_data input => droplet-replace semantics; the running droplet was converged by hand 2026-10-30."
  type        = string
  sensitive   = true
  default     = ""
}

variable "stripe_secret_key_nursery" {
  description = "Stripe LIVE restricted secret key (rk_live_...) for the nursery storefront's checkout, charging into At The Grove Nursery (acct_16cKwAEkDEtb2GgD). From `op://Grove Prod/stripe/atthegrovenursery_stripe_key` via TF_VAR_stripe_secret_key_nursery. Rendered into /etc/grove/.env lowercase; grove_headless _tenant_secret_key() reads it; there is no global fallback key in prod (retired GOL-3802). All three per-tenant keys must be set together (a tenant without one 503s once any is set). user_data input => droplet-replace semantics; the running droplet was converged by hand 2026-10-30."
  type        = string
  sensitive   = true
  default     = ""
}

variable "stripe_secret_key_ggg" {
  description = "Stripe LIVE restricted secret key (rk_live_...) for the ggg storefront's checkout, charging into GGG Woodworking (acct_1Ttsj9IJGb3xPPqT). From `op://Grove Prod/stripe/ggg_stripe_key` via TF_VAR_stripe_secret_key_ggg. Rendered into /etc/grove/.env lowercase; grove_headless _tenant_secret_key() reads it; there is no global fallback key in prod (retired GOL-3802). All three per-tenant keys must be set together (a tenant without one 503s once any is set). user_data input => droplet-replace semantics; the running droplet was converged by hand 2026-10-30."
  type        = string
  sensitive   = true
  default     = ""
}

variable "discord_orders_webhook_url" {
  description = "Discord webhook for the DEDICATED order/pickup-summaries channel (Josh 2026-09-03): new-order and oversell alerts must land separately from the #grove-ops bot-logs/observability channel that var.discord_webhook_url pages. grove_headless _notify_discord() PREFERS os.environ DISCORD_ORDERS_WEBHOOK_URL and falls back to DISCORD_OPS_WEBHOOK_URL, so the empty default keeps plan/apply working and simply misroutes order alerts into #grove-ops (visible, prompting a fix) instead of dropping them. Create the webhook in the orders channel (Discord channel settings -> Integrations -> Webhooks), store it as field discord_orders_webhook_url on op://Grove Prod/odoocker, inject via TF_VAR_discord_orders_webhook_url. BARE url, no /slack suffix. user_data input => same droplet-replace semantics as shippo_api_key."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = var.discord_orders_webhook_url == "" || can(regex("^https://(discord\\.com|discordapp\\.com)/api/webhooks/[0-9]+/[A-Za-z0-9_.-]+$", var.discord_orders_webhook_url))
    error_message = "discord_orders_webhook_url must be empty or a bare Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>) with NO trailing /slack."
  }
}

# === Discord calendar (GOL-3831, phase C of grove-odoo-modules#395) ==========
# grove_calendar (Train #5) posts the Monday "Coming up" digest to a Discord
# channel webhook; phase D (Train #5) mirrors public calendar.event rows into
# native Discord scheduled events with a bot token. The module reads all of
# these from os.environ, so each needs BOTH the cloud-init /etc/grove/.env line
# AND the odoo compose passthrough (the GOL-1935 footgun). user_data is in
# ignore_changes, so merging this does NOT touch the running droplet: the live
# box gets its lines from scripts/prod-discord-events-apply.sh on promote day,
# and the next rebuild reproduces them from here with no hand step.
variable "discord_events_webhook_url" {
  description = "Discord webhook for the events channel that receives grove_calendar's Monday 'Coming up' digest (spec open question 1 picks the channel; GOL-3829 creates the webhook). The module falls back to DISCORD_OPS_WEBHOOK_URL when this is empty, so an unset value misroutes the digest visibly into #grove-ops instead of dropping it. BARE url, no /slack suffix. 1P: op://Grove Prod/odoocker/DISCORD_EVENTS_WEBHOOK_URL (via .env.op once the field exists). user_data input => same droplet-replace semantics as discord_orders_webhook_url."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = var.discord_events_webhook_url == "" || can(regex("^https://(discord\\.com|discordapp\\.com)/api/webhooks/[0-9]+/[A-Za-z0-9_.-]+$", var.discord_events_webhook_url))
    error_message = "discord_events_webhook_url must be empty or a bare Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>) with NO trailing /slack and no whitespace -- cloud-init writes it UNQUOTED into the bash-sourced /etc/grove/.env."
  }
}

# Shipping topic channel (Josh 2026-10-30, gom#384; GOL-3930). Carrier, Printify
# and oversell alerts already post here, and the live ZIP quote alerts (fallback
# rate, retired persisted query, nightly ZIP-area refresh: GOL-3927 / GOL-3928)
# join them. The #967 wiring put the value on the live box by hand and never
# rendered it from cloud-init, so a rebuild silently sent every shipping alert
# back to the orders channel. This variable closes that gap. user_data is in
# ignore_changes, so merging this does NOT touch the running droplet.
variable "discord_shipping_webhook_url" {
  description = "Discord webhook for the shipping topic channel: carrier, Printify and oversell alerts plus the live ZIP quote alerts (GOL-3927 / GOL-3928). grove_headless falls back to DISCORD_ORDERS_WEBHOOK_URL, then DISCORD_OPS_WEBHOOK_URL when this is empty, so an unset value misroutes visibly instead of dropping. BARE url, no /slack suffix. 1P: op://Grove Prod/odoocker/DISCORD_SHIPPING_WEBHOOK_URL (via .env.op). user_data input => same droplet-replace semantics as discord_orders_webhook_url."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = var.discord_shipping_webhook_url == "" || can(regex("^https://(discord\\.com|discordapp\\.com)/api/webhooks/[0-9]+/[A-Za-z0-9_.-]+$", var.discord_shipping_webhook_url))
    error_message = "discord_shipping_webhook_url must be empty or a bare Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>) with NO trailing /slack and no whitespace -- cloud-init writes it UNQUOTED into the bash-sourced /etc/grove/.env."
  }
}

variable "discord_bot_token" {
  description = "Discord bot token with the Manage Events permission on the Grove guild (phase D, Train #5; GOL-3829 minted it, joins the December rotation batch). grove_calendar's 15-minute events cron creates/patches/deletes guild scheduled events with it; empty => the cron logs once at INFO and does nothing, and the digest webhook above keeps working without it. 1P: op://Grove Prod/odoocker/DISCORD_BOT_TOKEN. PROD ONLY -- QA never sets it, so QA can never write events to the real server."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = var.discord_bot_token == "" || can(regex("^[A-Za-z0-9_.-]+$", var.discord_bot_token))
    error_message = "discord_bot_token must be empty or a bare Discord bot token (letters, digits, '.', '_', '-'; no 'Bot ' prefix, no whitespace) -- cloud-init writes it UNQUOTED into the bash-sourced /etc/grove/.env."
  }
}

variable "discord_guild_id" {
  description = "Snowflake id of the Grove Discord server, the guild grove_calendar's phase D cron syncs scheduled events into (Server Settings -> Widget -> Server ID, or Copy Server ID with developer mode on). Not a secret, kept beside the bot token because the two are useless apart. Empty => the events cron is inert. 1P: op://Grove Prod/odoocker/DISCORD_GUILD_ID."
  type        = string
  default     = ""

  validation {
    condition     = var.discord_guild_id == "" || can(regex("^[0-9]{17,20}$", var.discord_guild_id))
    error_message = "discord_guild_id must be empty or a 17-20 digit Discord snowflake."
  }
}

# === Stripe Tax per-tenant cutover flag (GOL-2568 / Train #2 GOL-2584) =======
variable "grove_stripe_tax_tenants" {
  description = "Storefront tenant slugs whose PROD headless checkout hands sales tax to Stripe Tax instead of Odoo's computed WV line (GOL-2568). grove_headless controllers/main.py `_stripe_tax_enabled(order)` reads GROVE_STRIPE_TAX_{TENANT} from os.environ; unset/empty/anything-but-truthy is OFF, and OFF is byte-identical to the pre-GOL-2568 checkout AND the documented rollback (grove-odoo-modules docs/stripe-tax-cutover.md). ONE set of slugs rather than three booleans so the live cutover state is a single reviewable line and no tenant can be half-flipped; cloud-init renders all three GROVE_STRIPE_TAX_* keys unconditionally. An empty set = every tenant on Odoo tax, which was prod's behaviour until the 2026-12-03 nursery cutover noted at the end of this description. THIS IS A MONEY PATH: turning a slug on changes what customers are charged, so it is a separate, named, board-approved promote step taken only after the QA e2e gate asserted amounts for a WV and a non-WV address. user_data input and user_data is in ignore_changes (GOL-385), so landing this scaffold does NOT touch the running droplet and a plain apply will NOT activate it - activation is the GOL-1772 Option B env-file upsert (see docs/RUNBOOK-release-train.md) or a droplet REPLACE. CUTOVER 2026-12-03 (Train #6, GOL-3801): nursery flipped live on prod by scripts/prod-modules-promote.sh with GROVE_STRIPE_TAX_NURSERY=1 (process env verified); this default is the catch-up so a droplet rebuild does not render the flag back to off. Rollback = that script with =0, then drop the slug here."
  type        = set(string)
  default     = ["nursery"]

  validation {
    condition     = length(setsubtract(var.grove_stripe_tax_tenants, ["goldberry", "ggg", "nursery"])) == 0
    error_message = "grove_stripe_tax_tenants may only contain the storefront tenant slugs goldberry, ggg, nursery (the values website_id.grove_tenant_slug() returns). A typo here would silently leave the intended tenant charging Odoo tax while the operator believed Stripe Tax was live."
  }
}

variable "shippo_api_key" {
  description = "Shippo LIVE API key for prod label purchase + rate quotes (grove_headless models/sale_order.py reads os.environ SHIPPO_API_KEY; UserError when empty, so the empty default keeps plan/apply working and fulfillment inert). 1P: op://Grove Prod/Shippo Prod Key/password. Feeds cloud-init user_data => activating requires a droplet REPLACE — rides the board-approved GOL-484 go-live rebuild, not a standalone apply."
  type        = string
  sensitive   = true
  default     = ""
}

# === Printify print-on-demand merch (GOL-3316, Train #3; spec gom#340) =======
# grove_headless reads all four UPPERCASE names from os.environ
# (models/printify_client.py / product_template.py / sale_order.py / the
# /grove/api/v1/printify/webhook route). The odoo process env comes ONLY from
# the compose `environment:` block, so each key is declared here, rendered into
# /etc/grove/.env by cloud-init AND listed in docker-compose.odoo.yml -- the
# same three-point chain as SHIPPO_API_KEY. Empty token/shop => sync and push
# raise a clear error and no Printify call is made; empty webhook secret =>
# verify_signature fails closed (401). All four are user_data inputs and
# user_data is in ignore_changes, so landing this scaffold does NOT touch the
# running droplet: the RUNNING box gets the passthrough from Leg B
# (scripts/prod-modules-promote.sh, PRINTIFY_PASSTHROUGH=1) and the values from
# Josh's /etc/grove/.env edit; the next rebuild reproduces both from code.
# Values are written UNQUOTED into the bash-sourced .env, hence the charset
# validation.
variable "printify_api_token" {
  description = "Printify personal access token (JWT) for the farm shop. grove_headless printify_client reads os.environ PRINTIFY_API_TOKEN; empty => sync/push raise a clear error, no API call. 1P: op://Grove Prod/Printify Prod Key/api_token (commented in .env.op until the item exists). user_data input (ignore_changes) => activates on a rebuild; the running box is converged by Leg B + Josh's .env edit."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = can(regex("^[A-Za-z0-9._~+/=:-]*$", var.printify_api_token))
    error_message = "printify_api_token must contain no whitespace or shell metacharacters (A-Za-z0-9 . _ ~ + / = : - only): cloud-init writes it unquoted into the bash-sourced /etc/grove/.env, so a bad value breaks the droplet's boot, not the apply."
  }
}

variable "printify_shop_id" {
  description = "Numeric id of the farm's Printify shop (the API / custom-integration sales channel). grove_headless reads os.environ PRINTIFY_SHOP_ID; empty => sync/push raise a clear error. 1P: op://Grove Prod/Printify Prod Key/shop_id (commented in .env.op until the item exists). user_data input, same semantics as printify_api_token."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = can(regex("^[A-Za-z0-9._~+/=:-]*$", var.printify_shop_id))
    error_message = "printify_shop_id must contain no whitespace or shell metacharacters (A-Za-z0-9 . _ ~ + / = : - only): it is written unquoted into the bash-sourced /etc/grove/.env."
  }
}

variable "printify_webhook_secret" {
  description = "Shared secret Printify signs webhook bodies with (HMAC-SHA256); grove_headless /grove/api/v1/printify/webhook reads os.environ PRINTIFY_WEBHOOK_SECRET and verify_signature fails CLOSED when it is empty (every webhook => 401). Registered with Printify by scripts/printify_register_webhooks.py against the prod URL. DISTINCT from the QA secret so revoking one stage never breaks the other. 1P: op://Grove Prod/Printify Prod Key/webhook_secret (commented in .env.op until the item exists). user_data input, same semantics as printify_api_token."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = can(regex("^[A-Za-z0-9._~+/=:-]*$", var.printify_webhook_secret))
    error_message = "printify_webhook_secret must contain no whitespace or shell metacharacters (A-Za-z0-9 . _ ~ + / = : - only): it is written unquoted into the bash-sourced /etc/grove/.env."
  }
}

variable "printify_dry_run" {
  description = "Printify dry-run flag. grove_headless sale_order push does `(os.environ.get(\"PRINTIFY_DRY_RUN\") or \"\").strip().lower() in (\"1\",\"true\",\"yes\",\"on\")`: truthy => Printify orders are CREATED but never sent to production; anything else (including empty) => LIVE. Prod defaults to EMPTY (live) per the spec; a truthy value here is the one-line way to hold prod in dry run (e.g. during the first sync). Restricted to the tokens the module recognises so a typo cannot silently go live. Not secret. user_data input (ignore_changes)."
  type        = string
  default     = ""

  validation {
    condition     = contains(["", "1", "true", "yes", "on", "0", "false", "no", "off"], lower(var.printify_dry_run))
    error_message = "printify_dry_run must be one of 1/true/yes/on (dry run: create orders, never send to production), 0/false/no/off or empty (LIVE). grove_headless treats any other string as live WITHOUT COMPLAINING."
  }
}

# === Carrier tracking poll — UPS Track + USPS Tracking v3 (GOL-2296) =========
# Pirate Ship C (grove-odoo-modules#232). carrier_tracking.build_clients() reads
# these four UPPERCASE names from os.environ and builds a carrier client only
# when its ID *and* secret are both non-empty; otherwise that carrier is skipped
# and the poll_carrier_tracking cron no-ops for it. Empty defaults keep
# plan/apply working and tracking inert until Josh vaults the live OAuth
# client-credentials per stage (see .env.op) and the board greenlights the
# rebuild that carries them. Both feed cloud-init user_data => activating
# requires a droplet REPLACE (rides the board-approved go-live rebuild, same
# semantics as shippo_api_key), and user_data is in ignore_changes so landing
# this scaffold does NOT touch the running droplet. Base URLs are NOT wired:
# carrier_tracking defaults UPS_API_BASE/USPS_API_BASE to the LIVE endpoints
# (required to track real labels).
variable "ups_client_id" {
  description = "UPS Track API OAuth2 client id (client-credentials grant) for prod carrier-event polling (GOL-2296). carrier_tracking.py reads os.environ UPS_CLIENT_ID; empty => UPS client not built, poll skips UPS. 1P: op://Grove Prod/UPS Track API/client_id (Josh mints under the prod UPS developer app). user_data input — droplet-REPLACE semantics like shippo_api_key."
  type        = string
  sensitive   = true
  default     = ""
}

variable "ups_client_secret" {
  description = "UPS Track API OAuth2 client secret paired with ups_client_id (GOL-2296). carrier_tracking.py reads os.environ UPS_CLIENT_SECRET; empty => UPS client not built. 1P: op://Grove Prod/UPS Track API/client_secret. user_data input — droplet-REPLACE semantics like shippo_api_key."
  type        = string
  sensitive   = true
  default     = ""
}

variable "usps_client_id" {
  description = "USPS Tracking v3 OAuth2 client id (client-credentials grant) for prod carrier-event polling (GOL-2296; Web Tools is retired). carrier_tracking.py reads os.environ USPS_CLIENT_ID; empty => USPS client not built, poll skips USPS. 1P: op://Grove Prod/USPS Tracking API/client_id. user_data input — droplet-REPLACE semantics like shippo_api_key."
  type        = string
  sensitive   = true
  default     = ""
}

variable "usps_client_secret" {
  description = "USPS Tracking v3 OAuth2 client secret paired with usps_client_id (GOL-2296). carrier_tracking.py reads os.environ USPS_CLIENT_SECRET; empty => USPS client not built. 1P: op://Grove Prod/USPS Tracking API/client_secret. user_data input — droplet-REPLACE semantics like shippo_api_key."
  type        = string
  sensitive   = true
  default     = ""
}

# === Mailgun SMTP — Odoo transactional email (GOL-988) =======================
# Order-confirmation + shipping-notification email for the storefront. Prod Odoo
# reads these from /etc/grove/.env (SMTP_SERVER/PORT/SSL/USER/PASSWORD +
# EMAIL_FROM/FROM_FILTER); the grove-odoo image's odoorc.sh substitutes them into
# the SMTP group of /etc/odoo/odoo.conf at container start (same image + path
# QA proved live under GOL-995/GOL-988). This is the Odoo storefront transport —
# DISTINCT from the Ghost-blog SMTP (var.ghost_smtp / GOL-248) above.
#
# LANDMINE (board correction 2026-08-18): the sending domain is
# send.gatheringatthegrove.com — NOT mg.gatheringatthegrove.com, which is held by
# a Mailgun account we do not control (see var.ghost_smtp note + mailgun-domains.sh
# note 9). send.* is DNS-verified (SPF + DKIM krs._domainkey) and is the only
# authenticated domain Odoo may send From.
#
# Only smtp_password is a real secret (read from TF_VAR_smtp_password / .env.op);
# the empty default keeps plan/apply working and SMTP auth inert (zero regression)
# until the value is provided. Like stripe_test_*/shippo_*, these feed cloud-init
# user_data, which is in ignore_changes (odoo.tf) — landing this scaffold does NOT
# touch the running droplet; activation rides a board-gated rebuild/hand-inject.
variable "smtp_server" {
  description = "Mailgun SMTP relay host for Odoo transactional email. Injected into /etc/grove/.env as SMTP_SERVER. US endpoint; switch to smtp.eu.mailgun.org for an EU account."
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
  description = "Mailgun SMTP login on the verified send.* sending domain (GOL-995 QA-verified value). Injected as SMTP_USER. Same login as the QA transport (1P item 'Mailgun | Goldberry Grove' -> smtp_login_hub)."
  type        = string
  default     = "transactional@send.gatheringatthegrove.com"
}

variable "smtp_password" {
  description = "Mailgun SMTP password for smtp_user. Injected as SMTP_PASSWORD. VALUE = the verified send.* hub credential: 1P 'Goldberry Grove - Admin' item 'Mailgun | Goldberry Grove' field smtp_password_hub, read via TF_VAR_smtp_password (see .env.op). Empty default keeps apply/plan working and SMTP auth inert (zero regression) until provided."
  type        = string
  sensitive   = true
  default     = ""
}

variable "email_from" {
  description = "Odoo email_from — display-name + address on the verified send.* sending domain. Injected as EMAIL_FROM (double-quoted in the .env because it is shell-`source`d and contains spaces + <>; odoorc.sh strips one quote layer for odoo.conf). Mailgun rejects a From outside the authenticated domain, so all prod order/shipping mail sends From send.gatheringatthegrove.com. NOTE: this is the transport-level fallback From; per-brand display (e.g. At The Grove Nursery) is set on the Odoo company's email and overrides this on the sale-confirmation template — a launch-config decision, not a transport change."
  type        = string
  default     = "Gathering at the Grove <orders@send.gatheringatthegrove.com>"
}

variable "from_filter" {
  description = "Odoo from_filter (FROM_FILTER) — the authenticated Mailgun sending domain Odoo is allowed to send From. Must stay send.gatheringatthegrove.com (the DNS-verified domain), never mg.*."
  type        = string
  default     = "send.gatheringatthegrove.com"
}

variable "grove_ship_from_email" {
  description = "Ship-from (sender) email stamped on prod USPS/UPS labels (GOL-2125, PR grove-odoo-modules#184). USPS Ground Advantage rejects a buy with `sender_info_missing` unless the sender has both email and phone; grove_headless shippo_client.ORIGIN reads it from os.environ GROVE_SHIP_FROM_EMAIL. Not a secret (it prints on every outbound label). VALUE CONFIRMED by CEO (Josh) 2026-09-09 on GOL-2125 confirmation card 6810743e: sales@atthegrovenursery.com is the correct label contact (the sales inbox), NOT the josh@ personal default it replaces. Committed as the reproducible default; a 1P override (op://Grove Prod/odoocker/GROVE_SHIP_FROM_EMAIL) -> TF_VAR remains available for future changes. user_data input: activation rides the board-gated rebuild (GOL-920), not a live apply."
  type        = string
  default     = "sales@atthegrovenursery.com"

  validation {
    condition     = can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", var.grove_ship_from_email))
    error_message = "grove_ship_from_email must be a plausible single email address with no spaces (cloud-init writes it into /etc/grove/.env, which is bash-sourced under set -euo pipefail)."
  }
}

variable "grove_ship_from_phone" {
  description = "Ship-from (sender) phone stamped on prod USPS/UPS labels (GOL-2125, PR grove-odoo-modules#184). USPS Ground Advantage HARD-REQUIRES it or the buy fails `sender_info_missing`; grove_headless shippo_client.ORIGIN reads os.environ GROVE_SHIP_FROM_PHONE. Default was EMPTY on purpose while no real number existed — a fabricated number on a real customer label is worse than a loud failure (Ada). RESOLVED: CEO (Josh) supplied the REAL Grove ship-from number 2026-09-09 on GOL-2125 confirmation card 6810743e, so the safety-against-fabrication rationale for the empty default no longer applies; the number is committed here as the reproducible default (it prints on every outbound label — not a secret). A 1P override (op://Grove Prod/odoocker/GROVE_SHIP_FROM_PHONE) -> TF_VAR remains available for future changes. user_data input: activation rides the board-gated rebuild (GOL-920)."
  type        = string
  default     = "4457875140"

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
# the module's "queue now, drain when keyed" contract. user_data is in
# ignore_changes (odoo.tf), so landing this scaffold does NOT touch the running
# prod droplet; activation rides a board-gated -target'ed rebuild (Josh).
variable "perenual_api_key" {
  description = "Perenual v2 API key for the prod plant-facts enrichment queue (GOL-2507, parent GOL-2383). services/plant_data/perenual.py reads os.environ PERENUAL_API_KEY; empty => PerenualProvider.configured is false and _cron_process_enrich_jobs() no-ops with jobs left queued. 1P: op://Goldberry Grove - Admin/perenual_api_key/credential — a standalone API_CREDENTIAL item, so the value is the item's built-in `credential` field (vaulted by Josh 2026-09-23, GOL-2509); the .env.op ref is LIVE. Budget is 100 calls/UTC day, enforced in the module via ir.config_parameter grove_headless.perenual_daily_budget — NOT here; a key SHARED with QA splits that one vendor quota across two databases (see .env.op). user_data input — droplet-REPLACE semantics like shippo_api_key, activation is Josh's -target'ed apply."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = var.perenual_api_key == "" || can(regex("^[A-Za-z0-9._~+/=:-]{8,200}$", var.perenual_api_key))
    error_message = "perenual_api_key must be empty or a plain API token with NO whitespace or shell metacharacters (A-Z a-z 0-9 and . _ ~ + / = : - only, 8-200 chars) — cloud-init writes it UNQUOTED into the bash-sourced /etc/grove/.env, so a space, quote or $ would break set -euo pipefail at boot."
  }
}

# --- grove_support live chat switch-on (GOL-3302 / GOL-2023, Train #3) -------
#
# The nursery storefront embeds Odoo's im_livechat widget (grove-sites
# apps/nursery/app/support-chat.tsx, PRs #669 + #794) and stays INERT until it
# is handed a channel id. The id is read at RUNTIME by the root layout (a
# Server Component) from LIVECHAT_CHANNEL_ID / LIVECHAT_ODOO_URL (grove-sites
# #1058) -- NOT from a NEXT_PUBLIC_* build arg, because the storefront images
# are built once in grove-sites CI and pulled prebuilt from GHCR, so a
# NEXT_PUBLIC_ value on the app spec (any scope) never reaches the bundle.
# RUN_TIME scope therefore suffices, and flipping the value is an app-spec
# update + redeploy of the SAME pinned image, no rebuild.
#
# Nursery ONLY (grove_support phase 1). Empty => the env is not emitted at all
# and the widget stays dark; that is the rollback.
variable "nursery_livechat_channel_id" {
  description = "Integer id of the im_livechat.channel record on the prod Odoo that the nursery storefront's support widget loads (/im_livechat/loader/<id>). Empty string = widget OFF (env omitted from the app spec) -- the documented rollback. Default 1: verified 2026-10-13 that channel 1 is the ONLY livechat channel on prod (loader/1 -> 200, loader/2 + /3 -> 404 'Record does not exist'); Josh confirms it is the At The Grove Nursery channel (company 3) in review. PUBLIC value (it is in the page source), not a secret. Nursery only; RUN_TIME scope; see apps.tf."
  type        = string
  default     = "1"

  validation {
    condition     = can(regex("^[0-9]*$", var.nursery_livechat_channel_id))
    error_message = "nursery_livechat_channel_id must be empty (widget off) or the integer id of the im_livechat.channel record on the prod Odoo."
  }
}

# --- Order builder /plan public winter beta (GOL-3547 / planner beta F) ------
#
# Josh's ruling 2026-10-21: the nursery storefront's /plan page (grove-sites
# #1138, GOL-3383) ships as a standalone PUBLIC winter beta at the Train #4
# promote (Wed 2026-11-04) so experts and buyers can train it over the winter.
# The storefront reads PLANNER_ENABLED at RUNTIME on force-dynamic server
# routes (grove-sites #1140, GOL-3527): same prebuilt GHCR image, no rebuild;
# flipping it is an app-spec update + redeploy of the pinned image, exactly
# like the livechat vars above. Pre-#1138 images (the Train #3 pin) have no
# /plan route and ignore the env, so carrying it before the promote is inert.
#
# Nursery ONLY. false => the env is omitted from the app spec and /plan is a
# 404 again after the redeploy; that is the documented rollback (flip to
# false, re-run promote-storefronts.yml on the same SHA).
# The home-page planner section is a separate storefront gate and stays off
# for the beta regardless of this var.
variable "nursery_planner_enabled" {
  description = "true = emit PLANNER_ENABLED=1 (RUN_TIME) on the prod nursery app so /plan serves the public winter beta (GOL-3547). false = env omitted, /plan 404s -- the rollback. Nursery only; needs the Train #4 (post grove-sites #1140) image to have any effect."
  type        = bool
  default     = true
}

variable "nursery_checkout_hold" {
  description = "Maintenance hold on PROD nursery checkout (GOL-4191). true = emit CHECKOUT_HOLD=1 (RUN_TIME) on the nursery app only; the nursery /api/checkout and /api/checkout/session routes then answer 503 code=checkout_paused BEFORE calling Odoo, so no order is created and no Stripe Checkout session or charge can start, and the checkout page shows the paused copy. false (default) = env omitted = normal checkout. Lives on the storefront app, not in Odoo, so an Odoo restart or -u during the company-3 detach -> books bootstrap window (GOL-4185 / GOL-4021) cannot clear it. A flip is a same-image redeploy of the nursery app only (farm / GGG / hub untouched). Needs a nursery image that carries the grove-sites gate code to have any effect. Normally flipped with -var on a targeted apply for a short window and left false in code. Since 2027-01-01 the default is TRUE: sales are paused for a legal reason, not a maintenance window, and promote-storefronts applies this app from main on every train, so a false default would reopen checkout at the next promote. Reopening = set false here, merge, promote; see docs/RUNBOOK-nursery-checkout-hold.md."
  type        = bool
  default     = true # 2027-01-01: nursery sales paused (waitlist only) until Josh reopens them. Do not set false without his say.
}

variable "nursery_rum_enabled" {
  description = "true = emit the browser-tracking env (RUM_ENABLED, RUM_ENV, TENANT_ID, OO_RUM_SITE, OO_RUM_CLIENT_TOKEN; RUN_TIME) on the prod nursery app, so shoppers' page-speed and cart/checkout events reach grove-obs OpenObserve (GOL-2331). false = env omitted, tracker fully inert -- the rollback. Flip it here, not with a local -var: promote-storefronts applies the app from main on every train. Nursery only."
  type        = bool
  default     = true
}

variable "oo_rum_client_token" {
  description = "OpenObserve RUM client token the nursery storefront hands to browsers. Publishable by design (it is in the page source and only allows sending RUM events), but kept out of this public repo. Read from TF_VAR_oo_rum_client_token (op://Grove Prod/odoocker/OO_RUM_CLIENT_TOKEN, in CI and in .env.op). REQUIRED, no default: a run that forgets to map it must fail, not silently turn tracking off. Must equal the token OpenObserve holds (GET /api/default/rumtoken)."
  type        = string
  sensitive   = true
  validation {
    condition     = length(trimspace(var.oo_rum_client_token)) > 0
    error_message = "oo_rum_client_token is empty: map TF_VAR_oo_rum_client_token from op://Grove Prod/odoocker/OO_RUM_CLIENT_TOKEN."
  }
}

# === Marketing tags: GA4 + Meta Pixel (GOL-4074 / GOL-4078) ================
# Prod storefronts only; qa-app-platform deliberately has none of these, so QA
# never sends data. The IDs are PUBLIC (every visitor's browser gets them in
# the page source), so they are committed here, not read from 1Password: no CI
# secret mapping to forget, and a plan shows the exact value going out. The
# server-side secrets (GA4 Measurement Protocol, Meta CAPI) are NOT here; they
# belong to the Odoo box (GOL-4081).

variable "marketing_tags_enabled" {
  description = "Master switch for GA4 + Meta Pixel on the PROD storefronts (GOL-4080 sinks). true = each app that has an ID in ga4_measurement_ids / meta_pixel_ids gets MARKETING_TAGS_ENABLED=true plus its IDs (RUN_TIME, read per request by @grove/analytics, so a flip is a same-image redeploy). An app with no IDs gets nothing. false = all three env keys omitted on every app = tags fully off: that is the rollback. Independent of nursery_rum_enabled. Flip it here, not with a local -var: promote-storefronts applies the apps from main on every train."
  type        = bool
  default     = false
}

variable "ga4_measurement_ids" {
  description = "GA4 web-stream measurement ID per prod app (keys: hub, goldberry, nursery, ggg; one property 'Grove (all brands)', four streams). Public value, committed. Missing or empty key = that app gets no GA4_MEASUREMENT_ID. Values arrive from Josh on GOL-4078."
  type        = map(string)
  default     = {}
  validation {
    condition = alltrue([for k, v in var.ga4_measurement_ids :
    contains(["hub", "goldberry", "nursery", "ggg"], k) && (v == "" || can(regex("^G-[A-Z0-9]{4,16}$", v)))])
    error_message = "ga4_measurement_ids: keys must be hub/goldberry/nursery/ggg and values G-XXXXXXXX (or empty)."
  }
}

variable "meta_pixel_ids" {
  description = "Meta Pixel (dataset) ID per prod app; nursery first, the other brands stay empty until they get a dataset. Public value, committed. Missing or empty key = that app gets no META_PIXEL_ID. Values arrive from Josh on GOL-4078."
  type        = map(string)
  default     = {}
  validation {
    condition = alltrue([for k, v in var.meta_pixel_ids :
    contains(["hub", "goldberry", "nursery", "ggg"], k) && (v == "" || can(regex("^[0-9]{10,20}$", v)))])
    error_message = "meta_pixel_ids: keys must be hub/goldberry/nursery/ggg and values all digits (or empty)."
  }
}

# === Consult phase 2 E (GOL-3577) - grove-consult-prod, consult.tf ==========

variable "consult_enabled" {
  description = "Gate for digitalocean_app.consult + cloudflare_record.consult (consult.tf). false (default) = no app, no DNS record: an App Platform app with an unpullable image sits in ERROR, so the gate stays off until var.consult_image_tag pins an AgriforestryOS SHA whose grove-consult image is on GHCR and the Access app exists (first enable was planned for Train #6 and had not happened as of 2026-12-03). Flipping back to false is the codified kill switch: destroys the consult app + CNAME only, never the nursery (docs/RUNBOOK-consult-host.md). The Spaces prefix README is NOT gated (it is the settled path, harmless to create early)."
  type        = bool
  default     = false
}

variable "consult_image_tag" {
  description = "Tag of the grove-consult image on GHCR (ghcr.io/goldberry-playground/grove-consult:<tag>) that grove-consult-prod pulls. A 40-char AgriforestryOS commit SHA -- NOT a grove-sites SHA: since the consult platform restructure (AgriforestryOS docs/superpowers/specs/2026-11-01-consult-platform-restructure-design.md §C, GOL-3722/GOL-3723) the image is built by AgriforestryOS' consult-image.yml from apps/consult, so it no longer shares var.tenant_image_tag with the storefronts. Same GOL-1304 Option-A rule as the storefront pins: never a moving 'latest'. Moved by promote-storefronts.yml's optional `consult_tag` input (blank = this pin is left alone) or a reviewed PR. Inert while var.consult_enabled is false. Current pin 01c34e21: AgriforestryOS main at the apps/consult move (#45), first grove-consult image published from that repo (consult-image.yml run 44584111355, 2026-11-22)."
  type        = string
  default     = "01c34e2134f848fdfc3073c76b56f8cb142fb7a7"

  validation {
    condition     = can(regex("^[0-9a-f]{40}$", var.consult_image_tag))
    error_message = "consult_image_tag must be a full 40-char lowercase hex AgriforestryOS commit SHA -- 'latest'/branch names are rejected so prod can never track a moving tag."
  }
}

variable "consult_instance_size_slug" {
  description = "App Platform instance size for grove-consult-prod. BASIC apps-s-1vcpu-0.5gb (~$5/mo): an internal staff tool with a handful of sessions, no checkout, no market-season load -- unlike the four revenue frontends on var.app_instance_size_slug (pro, ~$12/mo). Validate against `doctl apps tier instance-size list` before changing."
  type        = string
  default     = "apps-s-1vcpu-0.5gb"
}

variable "consult_access_team_domain" {
  description = "Cloudflare Zero Trust team name (the <team> in https://<team>.cloudflareaccess.com), the issuer the consult BFF verifies Access JWTs against. Same value AgenticOS' var.cloudflare_access_team_domain carries for the dashboard. Public, not a secret."
  type        = string
  default     = "goldberrygrove"
}

variable "consult_access_aud" {
  description = "AUD tag of the Cloudflare Access application for consult.gatheringatthegrove.com -- `terraform output -raw consult_access_aud` in AgenticOS infra/terraform after the Access app is applied there. Wired to the consult app as CF_ACCESS_AUD so the BFF can verify the Cf-Access-Jwt-Assertion header (the app's *.ondigitalocean.app default ingress bypasses Access, so the app must check the JWT itself). Empty default = env omitted; the app must then fail closed. Not a secret (the AUD is in every Access JWT), so a committed default is fine once known."
  type        = string
  default     = ""

  validation {
    condition     = var.consult_access_aud == "" || can(regex("^[0-9a-f]{64}$", var.consult_access_aud))
    error_message = "consult_access_aud must be empty or the 64-char hex AUD tag from the Cloudflare Access application."
  }
}

# === Storefront shared data cache (GOL-3907) - valkey.tf, apps.tf ===========

variable "storefront_cache_apps" {
  description = "Storefront apps that get the shared Valkey cache env (VALKEY_URL + GROVE_CACHE_NAMESPACE, RUN_TIME). Members: goldberry, ggg, nursery, hub. [] = no env on any app. The default IS the rollout state: promote-storefronts applies the four apps from main on every train, so a local -var override would be reverted by the next promote. Rollout (Josh decides each step): goldberry, then nursery, then ggg + hub, 24h soak between, each as a targeted apply. Rollback = remove the app from the set; @grove/next-cache falls back to the local cache when VALKEY_URL is unset."
  type        = set(string)
  default     = ["goldberry", "ggg", "hub", "nursery"] # rollout step 3 (GOL-3907): all four storefronts
  validation {
    condition     = alltrue([for a in var.storefront_cache_apps : contains(["goldberry", "ggg", "nursery", "hub"], a)])
    error_message = "storefront_cache_apps members must be goldberry, ggg, nursery or hub."
  }
}
