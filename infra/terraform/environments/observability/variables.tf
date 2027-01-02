variable "do_token" {
  description = "DigitalOcean API token (droplet/volume/firewall write)."
  type        = string
  sensitive   = true
}

variable "region" {
  description = "DigitalOcean region slug."
  type        = string
  default     = "nyc3"
}

variable "droplet_size" {
  description = "Obs droplet slug. s-2vcpu-4gb comfortably runs OpenObserve + Keep (+ Plausible in prod)."
  type        = string
  default     = "s-2vcpu-4gb"
}

variable "droplet_image" {
  description = "Droplet OS image slug."
  type        = string
  default     = "ubuntu-24-04-x64"
}

variable "ci_ssh_public_key" {
  description = "Long-lived CI SSH public key registered on the obs droplet (same pattern as the qa env)."
  type        = string
}

variable "admin_ssh_key_name" {
  description = "Name of the out-of-band admin SSH key already present in DO (referenced, never managed)."
  type        = string
  default     = "grove-qa-admin"
}

variable "admin_ip_cidrs" {
  description = "CIDRs allowed to reach SSH (22) and the OpenObserve/Keep UIs (5080/3034). A LIST so more than one operator address can be authorised at once (GOL-1842) — an ISP-rotated IP no longer locks admin access to grove-obs. Never 0.0.0.0/0 in a real tfvars. NOTE: this env's tfvars now supplies `admin_ip_cidrs = [\"x/32\"]` (list), not the old scalar `admin_ip_cidr`."
  type        = list(string)
  # Codified in step with production/ + qa-app-platform/ (GOL-2333) so a clean
  # apply never drops operator access — same reproducible-from-code rule as
  # GOL-385; refresh via docs/RUNBOOK-refresh-admin-ip-cidrs.md. Do NOT also set
  # admin_ip_cidrs in the local terraform.tfvars: a tfvars value silently wins
  # over this default (that is how grove-obs-fw drifted to the lone stale
  # 74.47.41.38/32 while prod/QA carried Josh's rotated address).
  # 173.84.141.217/32 = the 2026-10-23 rotation, appended in step with prod.
  # 97.102.229.40/32: Josh's travel address for the Train #6 promote
  # (2026-12-02). Appended per docs/RUNBOOK-refresh-admin-ip-cidrs.md; prune
  # it once he is back on a listed address.
  # 173.80.209.106/32: the operator's address on 2026-12-16 (Train #7 promote
  # day), appended in all three environments.
  # 74.43.102.72/32: operator's current address (2026-12-29), appended per
  # docs/RUNBOOK-refresh-admin-ip-cidrs.md across all three environments.
  # 173.80.243.249/32: operator's remote office address (2026-12-30), appended
  # in all three environments.
  default = ["74.47.41.38/32", "173.84.140.152/32", "173.84.141.217/32", "97.102.229.40/32", "173.80.209.106/32", "74.43.102.72/32", "173.80.243.249/32"]
  validation {
    condition     = length(var.admin_ip_cidrs) > 0 && alltrue([for c in var.admin_ip_cidrs : can(regex("^[0-9.]+/[0-9]+$", c))])
    error_message = "admin_ip_cidrs must be a non-empty list of IPv4 CIDRs like [\"203.0.113.4/32\"]."
  }
}

variable "ingest_source_cidrs" {
  description = "Extra CIDRs allowed to reach OpenObserve OTLP ingest on 5080 — cross-plane collectors like the agenticos droplet (/32 each). Kept distinct from admin_ip_cidrs so ingest never widens admin/UI access. Empty = admin-only."
  type        = list(string)
  # agenticos droplet (GOL-54). The former second entry 167.71.109.184/32 was
  # grove-qa-l3-odoo's egress IP BEFORE its 2026-09-08 rebuild — no longer ours,
  # so it is dropped (GOL-2333). App-plane droplets are matched by tag instead
  # (ingest_source_tags) so a rebuild can't strand their collectors again.
  default = ["159.223.171.231/32"]
}

variable "ingest_source_tags" {
  description = "DO droplet tags allowed to reach OpenObserve OTLP ingest on 5080 — the app-plane collectors (otel-collector/beyla/synthetic-runner). Tag-matched, NOT /32-matched, because app-plane droplets are rebuilt immutably and get a fresh egress IP each time (a /32 went stale on the 2026-09-08 QA rebuild). role-odoo = grove-prod-odoo only; env-qa-l3 = the QA Odoo + QA obs droplets. Tags are account-scoped, so only our own droplets match. Empty = CIDR-only."
  type        = list(string)
  default     = ["role-odoo", "env-qa-l3"]
}

variable "automation_ssh_cidrs" {
  description = "Extra CIDRs allowed SSH (22) for obs ops automation — the agenticos droplet runs setup-monitoring.py + collector wiring (/32 each). Authed by the obs-specific CI key. Empty = admin-only."
  type        = list(string)
  # agenticos droplet — matches the live grove-obs-fw rule (GOL-2333).
  default = ["159.223.171.231/32"]
}

# ── Observability stack config (flows into cloud-init → .env.monitoring) ──────
variable "openobserve_tag" {
  description = "OpenObserve image tag (public.ecr.aws/zinclabs/openobserve:<tag>). DIGEST-PINNED: upstream prunes old tags from public ECR (v0.17.2 vanished 2026-07-04 and every fresh obs droplet failed the pull — GOL-270 hit this on the first apply). Tag-only pins here are time bombs; keep the @sha256 suffix and match docker-compose.monitoring.yml on updates."
  type        = string
  default     = "v0.91.1@sha256:e1ff0445fab3e748ac4cf630308cc8493579e50d19ad255bb3a3b8c1b710aaf7"
}

variable "keep_tag" {
  description = "Keep image tag for keep-api + keep-ui (us-central1-docker.pkg.dev/keephq/keep/*). NOTE: GAR tags have NO 'v' prefix — the tag is '0.54.1', not 'v0.54.1' (GOL-270 first apply failed on keep-ui:v0.54.1 not-found). Never :latest, per the deploy contract."
  type        = string
  default     = "0.54.1"
}

variable "openobserve_root_email" {
  description = "OpenObserve root user email."
  type        = string
}

variable "openobserve_root_password" {
  description = "OpenObserve root user password."
  type        = string
  sensitive   = true
}

# OpenObserve Parquet storage on the standalone obs droplet targets DO Spaces
# (S3-compatible) — there is no shared MinIO here (that's the app plane).
variable "spaces_endpoint" {
  description = "DO Spaces S3 endpoint for OpenObserve Parquet storage."
  type        = string
  default     = "https://nyc3.digitaloceanspaces.com"
}

variable "spaces_bucket" {
  description = "DO Spaces bucket name for OpenObserve data."
  type        = string
}

variable "spaces_access_key" {
  description = "DO Spaces access key (S3 creds)."
  type        = string
  sensitive   = true
}

variable "spaces_secret_key" {
  description = "DO Spaces secret key (S3 creds)."
  type        = string
  sensitive   = true
}

variable "discord_webhook_warning" {
  description = "Discord webhook URL for warning alerts (Keep provider)."
  type        = string
  sensitive   = true
}

variable "discord_webhook_critical" {
  description = "Discord webhook URL for critical alerts (Keep provider)."
  type        = string
  sensitive   = true
}

variable "keep_webhook_token" {
  description = "Keep webhook token (OpenObserve→Keep auth). Generate: openssl rand -hex 32."
  type        = string
  sensitive   = true
}

variable "keep_nextauth_secret" {
  description = "Keep frontend NextAuth session secret. Generate: openssl rand -hex 32. Required — without it keep-frontend boots with the compose 'changeme' fallback the deploy contract forbids."
  type        = string
  sensitive   = true
}

variable "cost_env" {
  description = "Env label stamped on cost + synthetic metrics (qa|prod)."
  type        = string
  default     = "prod"
}

# ── Public RUM ingest vhost (GOL-311) ────────────────────────────────────────
# Browser Real-User-Monitoring beacons land on a PUBLIC, TLS + CORS front
# (Caddy) that proxies /rum/* to openobserve:5080. Everything below wires that.
variable "rum_public_host" {
  description = "Browser-facing hostname for the RUM ingest endpoint (host only, no scheme). Cloudflare-proxied (orange-cloud) -> this droplet's 443. This exact string is what grove-sites sets as NEXT_PUBLIC_OO_RUM_SITE. The SDK POSTs to https://<host>/rum/v1/default/rum."
  type        = string
  default     = "rum.gatheringatthegrove.com"
}

variable "cors_allowed_origin_regex" {
  description = "RE2 (Go) regexp Caddy matches the browser Origin header against; ACAO is reflected only on a match. Default = the six tenant storefront origins + preview (*.qa.gatheringatthegrove.com). Anchored ^...$ so it can't be substring-spoofed."
  type        = string
  default     = "^https://(gatheringatthegrove\\.com|goldberrygrove\\.farm|georgeggg\\.com|woodworkinggeorge\\.com|woodworkingeorge\\.com|atthegrove\\.com|atthegrovenursery\\.com|[a-z0-9-]+\\.qa\\.gatheringatthegrove\\.com)$"
}

variable "cf_origin_cert_pem" {
  description = "Cloudflare Origin Certificate (PEM, full chain) for rum_public_host, mounted into Caddy so Cloudflare can connect Full (Strict). Origin certs are only trusted by the Cloudflare edge, never a public CA. Source from 1Password; never commit. 15-year validity => no renewal automation needed."
  type        = string
  sensitive   = true
}

variable "cf_origin_key_pem" {
  description = "Private key (PEM) paired with cf_origin_cert_pem. Written 0600 on the droplet. Source from 1Password; never commit."
  type        = string
  sensitive   = true
}

# ── Discord bridge interactions endpoint overlay (GOL-593 / GOL-598) ─────────
# Codifies the hot-applied go-live: the zero-dep Ed25519-verified interactions
# server exposed at https://discord.gatheringatthegrove.com/interactions via a
# Cloudflare Tunnel connector (no inbound port, no origin cert). All secrets
# below flow from 1Password Grove Infra through the tfvars; never commit real
# values. Set discord_bridge_enabled=false to skip the whole overlay (a fresh obs
# rebuild then boots without it).
variable "discord_bridge_enabled" {
  description = "Whether to deploy the Discord bridge + Cloudflare Tunnel overlay on the obs droplet. When false, cloud-init writes none of the discord files and runs none of its bring-up commands."
  type        = bool
  default     = true
}

variable "discord_bridge_port" {
  description = "Port the interactions server listens on inside the container (matches server.ts default and the tunnel ingress target)."
  type        = number
  default     = 8787
}

# The six values below default to "" so that `discord_bridge_enabled = false`
# genuinely skips the overlay (as documented above) instead of failing plan on
# six missing required variables -- which would defeat the point during an
# emergency rebuild, since three of them are 1Password-backed secrets. When the
# overlay IS enabled, a precondition on data.archive_file.discord_bridge_src in
# main.tf rejects empty values at plan time, so the toggle can't silently ship a
# bridge that crash-loops on MissingEnvError.
variable "discord_buffer_api_token" {
  description = "Buffer read-only insights token (1P Grove Infra/buffer_api_token). Read by the digest path; the interactions endpoint itself needs it loaded at config time."
  type        = string
  sensitive   = true
  default     = ""
}

variable "discord_bot_token" {
  description = "Discord bot token (1P Grove Infra/discord_bot_token)."
  type        = string
  sensitive   = true
  default     = ""
}

variable "discord_app_id" {
  description = "Discord application id (1P Grove Infra/discord_app_id)."
  type        = string
  default     = ""
}

variable "discord_public_key" {
  description = "Discord application Ed25519 public key for request verification (1P Grove Infra/discord_public_key)."
  type        = string
  default     = ""
}

variable "discord_insights_channel_id" {
  description = "Discord #weekly-insights channel id the digest posts to (1P Grove Infra/discord_insights_channel_id). Rendered as DISCORD_WEEKLY_INSIGHTS_CHANNEL_ID."
  type        = string
  default     = ""
}

variable "discord_tunnel_token" {
  description = "Cloudflare Tunnel connector token for the discord tunnel (1P Grove Infra/discord_tunnel_token). Rendered as TUNNEL_TOKEN into cloudflared.env (0600)."
  type        = string
  sensitive   = true
  default     = ""
}

variable "cloudflare_ingress_cidrs" {
  description = "Cloudflare edge IP ranges allowed to reach the public RUM vhost on 443. Locks the origin so only the CF proxy can connect (browsers never hit the droplet directly). Default is Cloudflare's published v4+v6 ranges (https://www.cloudflare.com/ips/); refresh if CF updates them."
  type        = list(string)
  default = [
    # IPv4 (https://www.cloudflare.com/ips-v4)
    "173.245.48.0/20",
    "103.21.244.0/22",
    "103.22.200.0/22",
    "103.31.4.0/22",
    "141.101.64.0/18",
    "108.162.192.0/18",
    "190.93.240.0/20",
    "188.114.96.0/20",
    "197.234.240.0/22",
    "198.41.128.0/17",
    "162.158.0.0/15",
    "104.16.0.0/13",
    "104.24.0.0/14",
    "172.64.0.0/13",
    "131.0.72.0/22",
    # IPv6 (https://www.cloudflare.com/ips-v6)
    "2400:cb00::/32",
    "2606:4700::/32",
    "2803:f800::/32",
    "2405:b500::/32",
    "2405:8100::/32",
    "2a06:98c0::/29",
    "2c0f:f248::/32",
  ]
}

# ── Public OTLP ingest vhost (GOL-2330) ──────────────────────────────────────
# Off-droplet OTLP shippers (tier-2 GitHub-Actions Playwright journeys) reach
# OpenObserve through https://<otlp_ingest_host>, Cloudflare-proxied and gated
# by a CF WAF Bearer rule (cloudflare-policy env) that is RE-CHECKED here at the
# origin. ALL FIVE inputs below default empty => the vhost + cert files are not
# rendered and user_data is unchanged (no droplet replace). Fill all five from
# 1Password to activate; that apply DOES replace the droplet (user_data change).

variable "otlp_ingest_host" {
  description = "Cloudflare-proxied hostname for the public OTLP ingest vhost (host only, no scheme). Must equal cloudflare-policy's var.otlp_ingest_host so the WAF Bearer rule guards it."
  type        = string
  default     = "otlp-ingest.gatheringatthegrove.com"
}

variable "otlp_ingest_bearer_token" {
  description = "Bearer token the Caddy OTLP vhost requires (same value as the CF WAF rule's, 1P Grove Infra/otlp_ingest_bearer_token). Empty => vhost inert. Restricted charset so it can't break out of the Caddyfile/CF expression."
  type        = string
  sensitive   = true
  default     = ""

  validation {
    condition     = can(regex("^([A-Za-z0-9._~-]{32,})?$", var.otlp_ingest_bearer_token))
    error_message = "otlp_ingest_bearer_token must be empty or >=32 chars of [A-Za-z0-9._~-] (e.g. `openssl rand -hex 32`)."
  }
}

variable "otlp_upstream_credentials" {
  description = "OpenObserve credential the OTLP vhost injects upstream as `Authorization: Basic base64(<this>)`, in `email:secret` form. Use a least-privilege ingestion credential (an OpenObserve service account or the org ingestion passcode), NOT the root password. 1P Grove Infra/obs_otlp_upstream_credentials. Empty => vhost inert."
  type        = string
  sensitive   = true
  default     = ""
}

variable "otlp_origin_cert_pem" {
  description = "Cloudflare Origin Certificate (PEM) whose SAN covers otlp_ingest_host (the RUM cert covers rum.* only), so CF connects Full(strict). 1P Grove Infra/obs_otlp_origin_cert. Empty => vhost inert."
  type        = string
  default     = ""
}

variable "otlp_origin_key_pem" {
  description = "Private key (PEM) paired with otlp_origin_cert_pem. Written 0600. 1P Grove Infra/obs_otlp_origin_key. Empty => vhost inert."
  type        = string
  sensitive   = true
  default     = ""
}

# === Platform-plane alerts on grove-obs itself (GOL-3588) ====================

variable "alert_emails" {
  description = "Email recipients for grove-obs platform-plane (DO-native) alerts. Kept alongside Discord: email does not depend on the webhook being valid."
  type        = list(string)
  default     = ["joshua_dunbar@me.com"]

  validation {
    condition     = length(var.alert_emails) > 0
    error_message = "alert_emails must not be empty — Discord alone is a single delivery path."
  }
}

variable "alert_discord_channel" {
  description = "Human-readable channel label carried in DO's Slack payload. Inert for delivery (Discord routes by webhook) but the provider requires it."
  type        = string
  default     = "discord_webhook_critical (Keep critical channel)"
}
