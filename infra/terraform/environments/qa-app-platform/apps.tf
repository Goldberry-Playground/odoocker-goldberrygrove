###############################################################################
# App Platform apps — Level 3 QA Phase 2.
#
# Each of the 4 frontends (hub, goldberry, ggg, nursery) lives as its own
# digitalocean_app resource so a broken deploy in one tenant can't cascade
# to the others (App Platform's concurrency model is per-app, not per-spec).
#
# Image source: GHCR (grove-sites CI publishes on push to main). App Platform
# redeploys on tag change via `deploy_on_push`, so a `latest` retag from
# grove-sites CI is enough to trigger a rollout -- no rebuild inside App
# Platform, no ~5-min compile per push. Same pattern as the monolith QA env
# which uses these images with a compose HUB_TAG env.
#
# Domain routing: each app gets its own <name>.qa-l3.<apex> vanity host.
# App Platform issues + rotates the cert; we don't manage cert lifecycles
# here. The DNS CNAME lives inside the DO-managed qa-l3 zone (which was
# delegated from Cloudflare via main.tf's `cloudflare_record.qa_ns`).
#
# Phase 2 landing plan:
#   - PoC: hub only (this file, initial commit).
#   - Then: goldberry / ggg / nursery, one PR each -- copy the hub resource
#     and swap tenant-specific bits (image, port, ODOO_URL scoping,
#     GHOST_URL, secrets). Bundling all 4 in one PR is possible but the
#     failure surface for a first-time App Platform apply is unknown; one
#     PR at a time makes rollback surgical.
###############################################################################

# ── Hub (proof-of-concept for the Phase 2 pattern) ─────────────────────────
#
# gatheringatthegrove.com's Level 3 QA equivalent: hub.qa-l3.gatheringatthegrove.com.
# Reads from the L3 Odoo droplet (odoo.qa-l3.*) over its public URL --
# App Platform apps and DO Droplets do NOT share a private network by default,
# so all Odoo/Ghost fetches go over TLS on the public internet. Rate-limit
# and latency implications live inside grove-sites' KeyDB cache TTL config,
# not here.
#
# HUB_GHOST_URL points at a stub for now because L3 has no Ghost instance
# (Phase C's per-tenant Ghost landed on the MONOLITH QA droplet only --
# whether L3 adds Ghost as public-facing droplets or a managed service is
# tracked as a separate follow-up). Journal pages render empty state until
# the follow-up ships. Cart / product / storefront pages work fully.

resource "digitalocean_app" "hub" {
  spec {
    name   = "grove-hub-qa"
    region = "nyc"

    service {
      name               = "hub"
      instance_size_slug = "apps-s-1vcpu-0.5gb"
      instance_count     = 1
      http_port          = 3000

      # Pull the prebuilt image from GHCR. grove-sites CI publishes on push to
      # main; a tag rotation there triggers this app's redeploy automatically.
      image {
        registry_type = "GHCR"
        registry      = "goldberry-playground"
        repository    = "grove-hub"
        tag           = var.hub_image_tag
        deploy_on_push {
          enabled = true
        }
      }

      health_check {
        http_path             = "/"
        initial_delay_seconds = 30
        period_seconds        = 30
        timeout_seconds       = 5
        success_threshold     = 1
        failure_threshold     = 3
      }

      # Hub's marketplace.ts reads process.env.GROVE_ODOO_URL. Level 3 Odoo
      # is on its own droplet with a public URL; the app pulls over TLS.
      env {
        key   = "GROVE_ODOO_URL"
        value = "https://odoo.${local.qa_zone}"
        scope = "RUN_AND_BUILD_TIME"
      }

      # Hub's journal (apps/hub/app/journal/*.tsx) uses HUB_GHOST_URL +
      # HUB_GHOST_CONTENT_API_KEY. QA reads the PROD Ghost hub instance at
      # blog.gatheringatthegrove.com (EOM-July decision 2026-07-20: QA reads
      # prod Ghost -- apexes 302 to blog.* now, 301 at cutover). The blog.*
      # vhost is live on the blogs droplet (Caddyfile-blogs.tpl) but serves
      # 404 until production's ghost_urls flip lands (same PR, separate
      # commit) -- journal renders empty-state until that apply, exactly as
      # it did with the stub. Content API keys are read-only by design.
      env {
        key   = "HUB_GHOST_URL"
        value = "https://blog.gatheringatthegrove.com"
        scope = "RUN_AND_BUILD_TIME"
      }

      # Read-only content key; SECRET type via secret-envs.tf (GOL-4314).
      env {
        key   = "HUB_GHOST_CONTENT_API_KEY"
        value = local.secret_env.hub.HUB_GHOST_CONTENT_API_KEY
        type  = local.secret_env_type
        scope = "RUN_AND_BUILD_TIME"
      }

      # Hub newsletter signup -> grove_headless POST /grove/api/v1/newsletter/
      # subscribe (GOL-3456 / GOL-3495, Train #4). The hub never had a capture
      # form, so it never carried a bearer key. apps/hub's subscribe route reads
      # GROVE_ODOO_URL (above) + ODOO_API_KEY and answers 503
      # newsletter_not_configured while the key is absent -- that 503 is the
      # safe pre-provision gate, so the env is OMITTED (not stubbed) until the
      # OPTIONAL `hub` entry exists in var.odoo_api_keys. Mint it on the QA
      # Odoo droplet with `TENANTS=hub scripts/mint_storefront_keys_shell.py`
      # and MERGE the printed {"hub": "..."} into the existing
      # odoo_api_keys_tf_json field (op://Grove QA/Gather At the Grove QA Odoo)
      # -- never replace the three tenant keys. RUN_TIME: the image is prebuilt
      # on GHCR and the route reads the key per request. 
      # SECRET type via secret-envs.tf (GOL-4314).
      dynamic "env" {
        for_each = lookup(var.odoo_api_keys, "hub", "") != "" ? [1] : []
        content {
          key   = "ODOO_API_KEY"
          value = local.secret_env.hub.ODOO_API_KEY
          type  = local.secret_env_type
          scope = "RUN_TIME"
        }
      }

      # Capture-outage alert (GOL-3456 / GOL-3495). When a newsletter capture
      # route 5xx's, @grove/newsletter logs `[grove-capture] ALERT ...` and,
      # when this is set, POSTs a short message to the Discord webhook
      # (throttled to one post per app+route per 10 min). Optional: omitted
      # while the var is empty, so the route stays log-only. Reuses the
      # #grove-ops webhook QA already plumbs into the Odoo droplet. BARE URL,
      # no /slack suffix -- the package posts a Discord-native payload.
      dynamic "env" {
        for_each = var.discord_ops_webhook_url != "" ? [1] : []
        content {
          key   = "CAPTURE_ALERT_WEBHOOK_URL"
          value = local.secret_env.hub.CAPTURE_ALERT_WEBHOOK_URL
          type  = local.secret_env_type
          scope = "RUN_TIME"
        }
      }

      # Shared Valkey data cache (GOL-3907, valkey.tf), always on in QA.
      # VALKEY_URL is the QA cluster's rediss:// URI and carries the password
      # -- never print it. Namespace keeps the hub's entries apart from the others.
      env {
        key   = "VALKEY_URL"
        value = local.secret_env.hub.VALKEY_URL
        type  = local.secret_env_type
        scope = "RUN_TIME"
      }

      env {
        key   = "GROVE_CACHE_NAMESPACE"
        value = "hub"
        scope = "RUN_TIME"
      }

      # Signed webhook secret so grove-sites' /api/revalidate can be poked by
      # Odoo / Ghost when their content changes. Rotates whenever this TF
      # applies with a new var value. Sensitive: never printed by outputs.
      # SECRET type via secret-envs.tf (GOL-4314).
      env {
        key   = "GROVE_REVALIDATE_SECRET"
        value = local.secret_env.hub.GROVE_REVALIDATE_SECRET
        type  = local.secret_env_type
        scope = "RUN_AND_BUILD_TIME"
      }

      # assets-ingest endpoints (GOL-290 / GOL-293). The hub's
      # apps/hub/lib/assets/* handlers back the discord-plugin's assets-ingest
      # job: POST /api/assets/optimize (Spaces-backed @grove/assets pipeline)
      # and POST /api/assets/brand-entry (@grove/brand typed-entry PRs). Each
      # var reads lazily inside a route handler (optimizeDepsFromEnv /
      # brandEntryDepsFromEnv via withConfig), so a missing/empty value fails
      # SAFE as a 503 "not_configured" -- never an open door -- rather than
      # breaking the build. SECRET type via secret-envs.tf (GOL-4314).
      #
      # Env-var names are grove-sites' contract (spacesConfigFromEnv reads
      # GROVE_ASSETS_KEY/SECRET; the other GROVE_ASSETS_* have code defaults);
      # the TF var names mirror the 1Password `Grove Infra` field names.
      env {
        key   = "GROVE_ASSETS_KEY"
        value = local.secret_env.hub.GROVE_ASSETS_KEY
        type  = local.secret_env_type
        scope = "RUN_AND_BUILD_TIME"
      }

      env {
        key   = "GROVE_ASSETS_SECRET"
        value = local.secret_env.hub.GROVE_ASSETS_SECRET
        type  = local.secret_env_type
        scope = "RUN_AND_BUILD_TIME"
      }

      # Shared bearer the discord-plugin presents to POST /api/assets/optimize.
      # Minted per GOL-293 and stored in 1Password `Grove Infra`.
      env {
        key   = "GROVE_ASSETS_OPTIMIZE_TOKEN"
        value = local.secret_env.hub.GROVE_ASSETS_OPTIMIZE_TOKEN
        type  = local.secret_env_type
        scope = "RUN_AND_BUILD_TIME"
      }

      # GitHub token (contents:write + pull_requests:write on grove-sites) the
      # brand-entry handler uses to open @grove/brand typed-entry PRs. Provision
      # gated on a human GitHub account action (GOL-293); until populated, the
      # /api/assets/brand-entry endpoint returns 503 while /optimize still works.
      env {
        key   = "GROVE_BRAND_PR_TOKEN"
        value = local.secret_env.hub.GROVE_BRAND_PR_TOKEN
        type  = local.secret_env_type
        scope = "RUN_AND_BUILD_TIME"
      }

      env {
        key   = "NEXT_TELEMETRY_DISABLED"
        value = "1"
        scope = "RUN_AND_BUILD_TIME"
      }

      # Client-visible QA banner so operators poking around L3 don't confuse
      # it with prod. NEXT_PUBLIC_ prefix is inlined into the client bundle
      # at build time -- App Platform surfaces this from BUILD_TIME scope.
      env {
        key   = "NEXT_PUBLIC_QA_BANNER"
        value = "QA (Level 3)"
        scope = "BUILD_TIME"
      }
    }

    # Custom domain. App Platform provisions a LE cert + writes a CNAME into
    # the DO-managed qa-l3 zone pointing at the app's default URL. No manual
    # digitalocean_record needed.
    domain {
      name = "hub.${local.qa_zone}"
      type = "PRIMARY"
      zone = digitalocean_domain.qa.name
    }

    # Alerts fire into DO's built-in email channel by default. If we want
    # Discord routing, that's a separate wiring step through Keep (which
    # already runs in the L3 obs droplet).
    alert {
      rule = "DEPLOYMENT_FAILED"
    }
    alert {
      rule = "DOMAIN_FAILED"
    }
  }
}

# ── Tenant storefronts ──────────────────────────────────────────────────────
#
# Same shape as the hub PoC above (validated 2026-07-02: GHCR pull worked,
# app ACTIVE + HTTP 200 within ~2 min of apply), stamped out per tenant via
# for_each. The original plan was one PR per tenant to keep first-apply risk
# surgical -- the hub PoC retired that risk, so all three land together.
#
# Env-var shape mirrors the monolith QA compose (environments/qa/compose/
# docker-compose.qa.yml): tenants read ODOO_URL (not the hub's
# GROVE_ODOO_URL) and their tenant.secrets.ts requireEnv() throws on
# empty values in production, so Odoo-key placeholders use the same
# qa-stub-* sentinels. Ghost is no longer stubbed: QA reads the PROD
# blogs droplet at blog.<brand-zone> (EOM-July decision 2026-07-20 --
# there is no QA Ghost; Content API is read-only so prod content is safe).
#
# All three tenant images listen on container port 3001 (ENV PORT=3001 in
# each Dockerfile); only the hub differs (3000).

locals {
  # Tenants whose storefront ships a newsletter capture route (GOL-3456);
  # CAPTURE_ALERT_WEBHOOK_URL is only set on these.
  capture_alert_tenants = ["goldberry", "nursery"]

  # ghost_url: per-tenant PROD Ghost blog (blog.<brand-zone>, the 4x Ghost
  # droplet in environments/production -- hostnames match its
  # Caddyfile-blogs.tpl vhosts exactly). QA reads prod Ghost per the
  # EOM-July decision; Content API keys are read-only by design.
  tenant_apps = {
    goldberry = {
      image                  = "grove-goldberry"
      ghost_url              = "https://blog.goldberrygrove.farm"
      ghost_content_key      = var.ghost_content_keys["goldberry"]
      stripe_secret_key      = var.stripe_secret_key_goldberry
      stripe_webhook_secret  = var.stripe_webhook_secret_goldberry
      publish_webhook_secret = var.grove_publish_webhook_secret_goldberry
    }
    ggg = {
      image                  = "grove-ggg"
      ghost_url              = "https://blog.woodworkingeorge.com"
      ghost_content_key      = var.ghost_content_keys["ggg"]
      stripe_secret_key      = var.stripe_secret_key_ggg
      stripe_webhook_secret  = var.stripe_webhook_secret_ggg
      publish_webhook_secret = var.grove_publish_webhook_secret_ggg
    }
    nursery = {
      image                  = "grove-nursery"
      ghost_url              = "https://blog.atthegrovenursery.com"
      ghost_content_key      = var.ghost_content_keys["nursery"]
      stripe_secret_key      = var.stripe_secret_key_nursery
      stripe_webhook_secret  = var.stripe_webhook_secret_nursery
      publish_webhook_secret = var.grove_publish_webhook_secret_nursery
    }
  }
}

resource "digitalocean_app" "tenant" {
  for_each = local.tenant_apps

  spec {
    name   = "grove-${each.key}-qa"
    region = "nyc"

    service {
      name               = each.key
      instance_size_slug = "apps-s-1vcpu-0.5gb"
      instance_count     = 1
      http_port          = 3001

      image {
        registry_type = "GHCR"
        registry      = "goldberry-playground"
        repository    = each.value.image
        tag           = var.tenant_image_tag
        deploy_on_push {
          enabled = true
        }
      }

      health_check {
        http_path             = "/"
        initial_delay_seconds = 30
        period_seconds        = 30
        timeout_seconds       = 5
        success_threshold     = 1
        failure_threshold     = 3
      }

      env {
        key   = "ODOO_URL"
        value = "https://odoo.${local.qa_zone}"
        scope = "RUN_AND_BUILD_TIME"
      }

      # Real per-tenant bearer key (global-scope res.users.apikeys on the
      # QA Odoo). SECRET type via secret-envs.tf (GOL-4314); that file
      # explains the provider re-diff workaround. The value lives
      # in TF state regardless of type; state stays in the Spaces backend,
      # never in the repo (see Grove Secrets Handling Policy). Keys are
      # revocable in Odoo (Settings -> Users -> API Keys).
      env {
        key   = "ODOO_API_KEY"
        value = local.secret_env[each.key].ODOO_API_KEY
        type  = local.secret_env_type
        scope = "RUN_AND_BUILD_TIME"
      }

      # Prod Ghost per tenant (see locals.tenant_apps). goldberry's blog.*
      # vhost 404s until production's ghost_urls flip is applied (same PR,
      # separate commit); ggg/nursery blog.* are already live. /blog pages
      # render empty-state against a 404ing Ghost, same as the old stub.
      env {
        key   = "GHOST_URL"
        value = each.value.ghost_url
        scope = "RUN_AND_BUILD_TIME"
      }

      # Read-only content key; SECRET type via secret-envs.tf (GOL-4314).
      env {
        key   = "GHOST_CONTENT_KEY"
        value = local.secret_env[each.key].GHOST_CONTENT_KEY
        type  = local.secret_env_type
        scope = "RUN_AND_BUILD_TIME"
      }

      # Stripe restricted sandbox key (rk_test_, EOM-July QA checkout).
      # SECRET type via secret-envs.tf (GOL-4314). The value lives in TF state either way; state stays
      # in the Spaces backend, never the repo. Keys are RESTRICTED and
      # revocable in the Stripe sandbox dashboard.
      env {
        key   = "STRIPE_SECRET_KEY"
        value = local.secret_env[each.key].STRIPE_SECRET_KEY
        type  = local.secret_env_type
        scope = "RUN_AND_BUILD_TIME"
      }

      # Webhook signing secret -- wired now, empty until the Stripe webhook
      # endpoints are created later this week (see variables.tf; empty value
      # means signature verification fails safe, endpoints stay inert).
      env {
        key   = "STRIPE_WEBHOOK_SECRET"
        value = local.secret_env[each.key].STRIPE_WEBHOOK_SECRET
        type  = local.secret_env_type
        scope = "RUN_AND_BUILD_TIME"
      }

      # Publish-webhook HMAC secret (GOL-985/986/1004). tenant.secrets.ts reads
      # process.env.GROVE_PUBLISH_WEBHOOK_SECRET (NO tenant suffix -- each app is
      # its own deployment) WITHOUT requireEnv, so an empty value fails CLOSED
      # (receiver 401s every delivery) rather than crashing the app at boot.
      # Must byte-match the Odoo sender's GROVE_PUBLISH_WEBHOOK_SECRET_<TENANT>.
      # SECRET type via secret-envs.tf (GOL-4314). Provisioned by DevOps (Terra) --
      # goldberry was set live 2026-07-30; ggg/nursery empty until minted.
      env {
        key   = "GROVE_PUBLISH_WEBHOOK_SECRET"
        value = local.secret_env[each.key].GROVE_PUBLISH_WEBHOOK_SECRET
        type  = local.secret_env_type
        scope = "RUN_AND_BUILD_TIME"
      }

      # grove_support live chat (GOL-3302 / GOL-2023), NURSERY ONLY -- the
      # Train #3 QA gate surface. Runtime reads by the storefront root layout
      # (grove-sites #1058); omitted entirely (widget dark) when the channel id
      # var is empty. RUN_TIME, not BUILD_TIME: the image is prebuilt on GHCR,
      # so no build-scope env can reach it (see production/variables.tf doc).
      dynamic "env" {
        for_each = each.key == "nursery" && var.nursery_livechat_channel_id != "" ? [1] : []
        content {
          key   = "LIVECHAT_CHANNEL_ID"
          value = var.nursery_livechat_channel_id
          scope = "RUN_TIME"
        }
      }

      dynamic "env" {
        for_each = each.key == "nursery" && var.nursery_livechat_channel_id != "" ? [1] : []
        content {
          key   = "LIVECHAT_ODOO_URL"
          value = "https://odoo.${local.qa_zone}"
          scope = "RUN_TIME"
        }
      }

      # Order builder /plan runtime flag (GOL-3528 / GOL-3547), NURSERY ONLY.
      # Same contract as the production block: grove-sites #1140 reads
      # PLANNER_ENABLED per request, so RUN_TIME reaches the prebuilt image.
      # Omitted (/plan -> 404) when var.nursery_planner_enabled is false.
      dynamic "env" {
        for_each = each.key == "nursery" && var.nursery_planner_enabled ? [1] : []
        content {
          key   = "PLANNER_ENABLED"
          value = "1"
          scope = "RUN_TIME"
        }
      }

      # Nursery checkout maintenance hold (GOL-4191), NURSERY ONLY. Same
      # contract as the production block; QA rehearses it, including that an
      # Odoo restart / -u leaves it in force.
      dynamic "env" {
        for_each = each.key == "nursery" && var.nursery_checkout_hold ? [1] : []
        content {
          key   = "CHECKOUT_HOLD"
          value = "1"
          scope = "RUN_TIME"
        }
      }

      # Shared Valkey data cache (GOL-3907, valkey.tf), always on in QA.
      # VALKEY_URL is the QA cluster's rediss:// URI and carries the password
      # -- never print it. Namespace keeps each tenant's entries apart from the others.
      env {
        key   = "VALKEY_URL"
        value = local.secret_env[each.key].VALKEY_URL
        type  = local.secret_env_type
        scope = "RUN_TIME"
      }

      env {
        key   = "GROVE_CACHE_NAMESPACE"
        value = each.key
        scope = "RUN_TIME"
      }

      # Capture-outage alert for the tenant newsletter forms (goldberry +
      # nursery; ggg has no newsletter route). Same contract as the hub block.
      dynamic "env" {
        for_each = contains(local.capture_alert_tenants, each.key) && var.discord_ops_webhook_url != "" ? [1] : []
        content {
          key   = "CAPTURE_ALERT_WEBHOOK_URL"
          value = local.secret_env[each.key].CAPTURE_ALERT_WEBHOOK_URL
          type  = local.secret_env_type
          scope = "RUN_TIME"
        }
      }

      env {
        key   = "NEXT_TELEMETRY_DISABLED"
        value = "1"
        scope = "RUN_AND_BUILD_TIME"
      }

      env {
        key   = "NEXT_PUBLIC_QA_BANNER"
        value = "QA (Level 3)"
        scope = "BUILD_TIME"
      }
    }

    domain {
      name = "${each.key}.${local.qa_zone}"
      type = "PRIMARY"
      zone = digitalocean_domain.qa.name
    }

    alert {
      rule = "DEPLOYMENT_FAILED"
    }
    alert {
      rule = "DOMAIN_FAILED"
    }
  }
}
