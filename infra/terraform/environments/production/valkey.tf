###############################################################################
# Storefront shared data cache - Managed Valkey (GOL-3907, Train #5).
#
# One cache shared by the four storefront apps (hub, goldberry, ggg, nursery).
# grove-sites' @grove/next-cache is a Next.js cacheHandler that keeps the
# storefront's existing local cache when VALKEY_URL is unset and uses this
# cluster when it is set. A shared cache means a publish webhook flushes every
# nursery instance, not just the one it lands on, and a redeploy no longer
# starts each app with an empty cache.
#
# The apps opt in one at a time through var.storefront_cache_apps (apps.tf).
# An app not in the set gets no cache env and keeps its local cache; the
# cluster and its firewall are pure additions.
#
# No prevent_destroy: this is a rebuildable cache. Losing it only makes pages
# slower until the cache warms again; no data lives only here. To roll back an
# app, remove it from var.storefront_cache_apps (targeted apply).
#
# Apply ONLY with -target, never concurrently with another prod apply:
#   terraform apply -target=digitalocean_database_cluster.valkey \
#                   -target=digitalocean_database_firewall.valkey \
#                   -target=digitalocean_database_valkey_config.valkey
# The firewall references the four apps, so -target pulls them into the plan;
# with storefront_cache_apps = [] they must show no change.
#
# VALKEY_URL is RUN_TIME scope ONLY -- never BUILD_TIME / RUN_AND_BUILD_TIME.
# `next build` must run with the cache off, and the grove-sites Dockerfiles
# deliberately have no `ARG VALKEY_URL`; keep both that way.
###############################################################################

# Cost cut 2027-01: the cluster (~$15/mo) exists only while at least one app
# uses it. With var.storefront_cache_apps = [] (the default) none of the three
# resources below is created and every app keeps its local cache. Adding an app
# back to the set recreates the cluster; it starts empty, which is fine for a
# cache.
locals {
  storefront_cache_enabled = length(var.storefront_cache_apps) > 0
}

resource "digitalocean_database_cluster" "valkey" {
  count      = local.storefront_cache_enabled ? 1 : 0
  name       = "grove-prod-valkey"
  engine     = "valkey"
  version    = "8"
  size       = "db-s-1vcpu-1gb" # ~$15/mo
  region     = var.region
  node_count = 1
  tags       = concat(local.tags, ["role-cache"])

  # GROVE_CACHE_NAMESPACE must be unique per app (apps.tf sets "hub" on the hub
  # and the tenant key on each tenant). Two apps on one namespace would not
  # leak data but would share the warm lock and the grove:<ns>:tags hash, so
  # one app's flush/warm would stomp the other's. Fails the plan if a tenant
  # key ever collides with "hub".
  lifecycle {
    precondition {
      condition     = length(distinct(local.storefront_cache_namespaces)) == length(local.storefront_cache_namespaces)
      error_message = "GROVE_CACHE_NAMESPACE values must be unique per storefront app; a tenant key collides with \"hub\"."
    }
  }
}

locals {
  # One GROVE_CACHE_NAMESPACE per storefront app, as set in apps.tf.
  storefront_cache_namespaces = concat(["hub"], keys(local.tenant_apps))
}

# Eviction: volatile-lru evicts only keys that carry a TTL (cache entries), so a
# full cache drops old pages instead of erroring, and keys written without a
# TTL (e.g. tag-invalidation records) are never evicted -- evicting one of
# those could resurrect a stale page. DO's default policy is noeviction.
resource "digitalocean_database_valkey_config" "valkey" {
  count                   = local.storefront_cache_enabled ? 1 : 0
  cluster_id              = digitalocean_database_cluster.valkey[0].id
  valkey_maxmemory_policy = "volatile-lru"
  # 0 = never close idle clients. The default (300s) equals the grove-sites
  # warmer interval, so on a quiet app the server dropped the warmer's
  # connection just as the next cycle's lock SET went out ("Reached the max
  # retries per request limit (which is 0)", 4/10 cycles skipped on goldberry,
  # GOL-3907). Dead peers are still reaped by tcp-keepalive.
  timeout = 0
}

# Trusted sources: only the four storefront apps. type = "app" takes the App
# Platform app id, so the rule follows the app across redeploys. No operator
# CIDR: nobody needs a shell on a cache, and `doctl databases` covers admin.
resource "digitalocean_database_firewall" "valkey" {
  count      = local.storefront_cache_enabled ? 1 : 0
  cluster_id = digitalocean_database_cluster.valkey[0].id

  rule {
    type  = "app"
    value = digitalocean_app.hub.id
  }

  dynamic "rule" {
    for_each = digitalocean_app.tenant
    content {
      type  = "app"
      value = rule.value.id
    }
  }
}
