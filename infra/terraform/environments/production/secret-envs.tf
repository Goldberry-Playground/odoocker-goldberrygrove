###############################################################################
# Secret-class App Platform envs as type SECRET (GOL-4314, Josh ruling
# 2026-12-18: option A).
#
# Why this file exists: every key below used to be a GENERAL (plaintext) env,
# so any DO token with app read scope, and any dashboard user, could read it in
# cleartext. GENERAL was chosen because DO returns SECRET envs as an encrypted
# `EV[...]` blob, and the DO provider then sees a diff on every plan (upstream
# #869, closed without a fix; still true on the pinned provider).
#
# The fix is a hash-guarded ciphertext pass-back:
#   1. Apply with type = SECRET and the plaintext. DO encrypts it.
#   2. scripts/capture_app_secret_ciphertexts.py joins the live EV[...] values
#      with output.app_secret_fingerprints (sha256 of each plaintext) and
#      writes {app: {KEY: {ev, sha256, app_id}}}. The operator stores that JSON
#      in 1Password and it comes back as var.app_secret_ciphertexts.
#   3. On later plans Terraform sends the stored EV[...] back instead of the
#      plaintext, which is exactly what the API returns, so the plan is clean.
#
# The guard: a stored EV is used ONLY while sha256(current plaintext) equals
# the sha256 recorded next to it. After a rotation the hashes differ, so
# Terraform sends the NEW plaintext (DO re-encrypts it). A stale ciphertext can
# never silently put an old secret back; the worst case is one plan diff until
# the capture script is re-run.
#
# A ciphertext belongs to one app. check.secret_ciphertexts_match_apps warns
# when a stored entry names a different app id than the one in state (the app
# was recreated): re-run the capture script before the next apply.
###############################################################################

locals {
  # Off => null (type unset), exactly what these envs had before, so turning
  # the flag off is a no-op plan rather than an explicit GENERAL diff.
  secret_env_type = var.storefront_secret_envs ? "SECRET" : null

  # app key -> env key -> the value Terraform sends for it.
  secret_env = {
    for app, envs in local.secret_plain : app => {
      for key, plain in envs : key => (
        var.storefront_secret_envs
        && try(var.app_secret_ciphertexts[app][key].sha256, "") == sha256(plain)
        ? var.app_secret_ciphertexts[app][key].ev
        : plain
      )
    }
  }
}

# sha256 of every plaintext above, for the capture script. Hashes of
# high-entropy secrets, but still marked sensitive so plan/apply logs never
# show them.
output "app_secret_fingerprints" {
  description = "app key -> env key -> sha256(plaintext) for the SECRET envs (GOL-4314). Read by scripts/capture_app_secret_ciphertexts.py; never needed by hand."
  sensitive   = true
  value = {
    for app, envs in local.secret_plain : app => {
      for key, plain in envs : key => sha256(plain) if plain != ""
    }
  }
}

output "storefront_app_names" {
  description = "app key -> App Platform app name, for scripts/capture_app_secret_ciphertexts.py."
  value       = local.storefront_app_names
}

check "secret_ciphertexts_match_apps" {
  assert {
    condition = nonsensitive(alltrue(flatten([
      for app, envs in var.app_secret_ciphertexts : [
        for key, e in envs :
        e.app_id == null || try(local.storefront_app_ids[app] == e.app_id, false)
      ]
    ])))
    error_message = "var.app_secret_ciphertexts has an entry for an app id that is not in state (app recreated?). Its EV[...] values cannot be used; re-run scripts/capture_app_secret_ciphertexts.py after the next apply and update the 1Password field."
  }
}

locals {
  # Plaintext of every secret-class env, per app. Keys whose env block is
  # conditional (hub ODOO_API_KEY, VALKEY_URL) are listed unconditionally;
  # an entry with no matching env on the live app is simply never used.
  # Not secret, so left GENERAL: URLs, namespaces, flags, the nursery RUM
  # client token (it ships to every browser).
  secret_plain = merge(
    {
      hub = {
        HUB_GHOST_CONTENT_API_KEY   = var.ghost_content_keys["hub"]
        ODOO_API_KEY                = lookup(var.odoo_api_keys, "hub", "")
        CAPTURE_ALERT_WEBHOOK_URL   = var.discord_webhook_url
        VALKEY_URL                  = digitalocean_database_cluster.valkey.uri
        GROVE_REVALIDATE_SECRET     = var.grove_revalidate_secret
        GROVE_ASSETS_KEY            = var.grove_assets_key
        GROVE_ASSETS_SECRET         = var.grove_assets_secret
        GROVE_ASSETS_OPTIMIZE_TOKEN = var.grove_assets_optimize_token
      }
      consult = {
        ODOO_API_KEY = lookup(var.odoo_api_keys, "consult", var.odoo_api_keys["nursery"])
      }
    },
    {
      for k in keys(local.tenant_apps) : k => {
        ODOO_API_KEY                 = var.odoo_api_keys[k]
        GROVE_REVALIDATE_SECRET      = var.grove_revalidate_secret
        GROVE_PUBLISH_WEBHOOK_SECRET = var.grove_revalidate_secret
        GHOST_CONTENT_KEY            = var.ghost_content_keys[k]
        VALKEY_URL                   = digitalocean_database_cluster.valkey.uri
        CAPTURE_ALERT_WEBHOOK_URL    = var.discord_webhook_url
      }
    },
  )

  storefront_app_names = merge(
    { hub = "grove-hub-prod", consult = "grove-consult-prod" },
    { for k in keys(local.tenant_apps) : k => "grove-${k}-prod" },
  )

  storefront_app_ids = merge(
    { hub = digitalocean_app.hub.id },
    { for k, a in digitalocean_app.tenant : k => a.id },
    { for a in digitalocean_app.consult : "consult" => a.id },
  )
}
