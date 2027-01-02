# Grove Runbooks

> **2026-12-06:** two limits of this page. (1) The remediation steps (`docker logs grove-<tenant>`, `make restart-odoo`, `docker-compose.override.production.yml` memory limits, acme-companion) are for the LOCAL compose stack. On prod the storefronts are App Platform apps (`doctl apps logs`), Odoo runs from `/etc/grove` on `grove-prod-odoo` (`docker compose logs odoo`), Postgres is DO Managed PG and TLS is Caddy. (2) Only the keys in the table below have a section; several `runbook_key` values in `openobserve/alerts.json` (for example `cart-broken`, `catalog-empty`, `odoo-error-rate`) have none yet, so their Discord link lands on this page without an entry.

One entry per alert key emitted by OpenObserve and routed through Keep. Each Discord notification links here via the `runbook_key` field. Keep the table in this file aligned with the `runbook_key` values in `openobserve/alerts.json`. Procedures that no alert links to are listed under [Operational runbooks](#operational-runbooks) at the end.

| `runbook_key` | Severity | Source alert |
|---|---|---|
| [`frontend-degraded`](#frontend-degraded) | warning | `frontend-down-warning` |
| [`frontend-down`](#frontend-down) | critical | `frontend-down-critical` |
| [`odoo-degraded`](#odoo-degraded) | warning | `odoo-degraded-warning` |
| [`odoo-down`](#odoo-down) | critical | `odoo-down-critical` |
| [`ghost-down`](#ghost-down) | warning | `ghost-down-warning` |
| [`postgres-down`](#postgres-down) | critical | `postgres-down-critical` |
| [`ssl-expiring`](#ssl-expiring) | warning | `ssl-expiring-warning` |
| [`checkout-broken`](#checkout-broken) | warning | `rum-checkout-refusal-warning`, `rum-purchase-drop-warning` |
| [`rum-silent`](#rum-silent) | warning | `rum-silent-warning` |
| [`smoke-test-no-action-needed`](#smoke-test-no-action-needed) | (test) | smoke-test-monitoring.sh |

---

## frontend-degraded

**Severity:** warning · **Likely impact:** users see slow page loads or intermittent 5xx; cart flow may still work.

### Symptoms
- One of `hub-root`, `goldberry-shop`, `ggg-blog`, `nursery-shop` (etc.) returns non-2xx for >60s, OR p95 response time >5s for 2+ checks.
- Discord warning channel shows `⚠️ Grove warning — frontend-down-warning`.

### Check first
1. `docker logs grove-{tenant}` — look for the actual error (Next.js stack trace, fetch error, OOM).
2. Hit the failing route directly in a browser. Does it ALSO 5xx? If yes → real issue. If browser works → likely a synthetic-monitor flake (transient network blip from the OpenObserve container; auto-recovers).
3. Is the backend (Odoo or Ghost) the culprit? Check `odoo-degraded` and `ghost-down` alerts — if either is also firing, fix that first; this one will clear on its own.

### Common fixes
- **Stale Next.js build cache:** `make frontends-build && make frontends-up` (full rebuild).
- **Backend not ready after restart:** wait 30-60s; the storefronts fall back to mock data on Odoo error but Next.js needs a render pass to re-fetch.
- **Tenant-specific env missing:** check `.env.frontends` has all 4 `GHOST_CONTENT_KEY_*` + `HUB_GHOST_CONTENT_API_KEY` + `ODOO_API_KEY` set.

### Escalation
If the alert persists >10 min and a browser also 5xx's: this becomes `frontend-down`. Restart the affected container: `docker restart grove-{tenant}`.

---

## frontend-down

**Severity:** critical · **Likely impact:** users see no page at all on the affected tenant. Discord critical channel pings `@here`.

### Symptoms
- Root route of one tenant unreachable (timeout or connection-refused) for >30s.
- Container may have crashed (OOM, panic) or never started.

### Check first
1. `docker ps -a --filter name=grove-{tenant}` — is the container running, exited, or restarting?
2. If exited: `docker logs grove-{tenant} --tail 100` for the last error.
3. If restarting: it's crash-looping — read the logs to find the root cause.

### Common fixes
- **Crashed at boot due to missing env var:** check `.env.frontends` vs `.env.frontends.example` — every `${VAR}` referenced by the compose file must be defined.
- **Image is broken from a recent rebuild:** roll back with `docker compose -f docker-compose.frontends.yml --env-file .env.frontends up -d --force-recreate grove-{tenant}`.
- **Port collision on host:** `lsof -iTCP:3001-3003 -sTCP:LISTEN` — if a host process took the port, kill it.

### Escalation
If all 4 frontends are down simultaneously, it's likely the Docker engine itself (OrbStack hang). Restart OrbStack from the menu bar, then `make all-up`.

---

## odoo-degraded

**Severity:** warning · **Likely impact:** storefronts may show empty product lists or stale data; cart flow may be slow.

### Symptoms
- Odoo `/web/login` returns non-(2xx,303) for >60s OR response time >10s for 3+ checks.

### Check first
1. `make logs s=odoo` — look for "Database connection refused" or "WorkerPool" warnings (overload).
2. `docker stats gatheratthegrove-odoo-1` — is CPU pegged at 100%?
3. Is Postgres OK? Check `postgres-down` alert; if Postgres is degraded, fix that first.

### Common fixes
- **Worker count too low:** edit `.env` `WORKERS=N` (default 0 = dev mode = 1 worker). Increase to 2-4 for load testing.
- **DB connection saturation:** check Postgres pool settings; increase `max_connections` if the load is real.
- **Slow query:** `make exec s=postgres` then `SELECT pid, query, age(now(), query_start) FROM pg_stat_activity WHERE state = 'active' ORDER BY age DESC LIMIT 5;` to see long-running queries.

### Escalation
If degradation persists >10 min: restart Odoo. `make restart-odoo`. If that doesn't help: full stack restart `make all-down && make all-up`.

---

## odoo-down

**Severity:** critical · **Likely impact:** all storefront commerce (cart, checkout, product fetch) returns errors. Storefronts show fallback "no products" UI. Discord critical channel pings `@here`.

### Symptoms
- Odoo `/web/login` unreachable for >30s.
- Probably also: `frontend-degraded` firing on all 4 storefronts.

### Check first
1. `docker ps --filter name=gatheratthegrove-odoo-1` — is it running?
2. If not: `docker ps -a --filter name=gatheratthegrove-odoo-1` to see if it exited.
3. `make logs s=odoo --tail 50` for the last error.

### Common fixes
- **Postgres not reachable:** Odoo refuses to start without DB. Check `postgres-down` alert first.
- **Missing required env:** if `.env` was edited recently, run `make stack-up` to regenerate `odoo.conf` from template via entrypoint.
- **OOM kill:** check `dmesg | tail` (or OrbStack logs) for "killed process". Increase the container's memory limit in `docker-compose.override.production.yml` if real.

### Escalation
`make restart-odoo` (takes ~1s). If it crash-loops, capture `docker logs gatheratthegrove-odoo-1` for the traceback and escalate before retrying.

---

## ghost-down

**Severity:** warning · **Likely impact:** affected tenant's `/blog` page returns empty state. Commerce flow unaffected.

### Symptoms
- One of `ghost-goldberry-admin`, `ghost-ggg-admin`, `ghost-nursery-admin` unreachable for >60s.

### Check first
1. `docker ps --filter name=gatheratthegrove-ghost-{tenant}-1`
2. `docker logs gatheratthegrove-ghost-{tenant}-1 --tail 30` — Ghost is usually verbose about why it failed to start.

### Common fixes
- **Volume not mounted correctly:** if you just nuked + recreated, run `make ghost-setup-{tenant}` to re-create the admin + Content API key.
- **Port collision:** Ghost wants 2368/2369/2370. If another process took those, fix the conflict.
- **Ghost migration in progress:** if you just upgraded the image, Ghost may be running migrations. Wait 1-2 min; auto-recovers.

### Escalation
`docker restart gatheratthegrove-ghost-{tenant}-1`. If post-restart Ghost still fails, may need to nuke the volume and re-run `make ghost-setup-{tenant}`.

---

## postgres-down

**Severity:** critical · **Likely impact:** everything backend-dependent breaks. Odoo refuses to serve any request. Discord critical channel pings `@here`.

### Symptoms
- TCP probe to `postgres:5432` fails for >30s.

### Check first
1. `docker ps --filter name=gatheratthegrove-postgres-1`
2. `docker logs gatheratthegrove-postgres-1 --tail 100` — look for "out of disk space," "permission denied," or "WAL archive failed."
3. `docker exec gatheratthegrove-postgres-1 df -h /var/lib/postgresql/data` — disk full is the #1 cause.

### Common fixes
- **Disk full:** vacuum + free up space. The `pg-data` named volume is unbounded — if Odoo logs are filling it, configure log rotation.
- **Corrupt WAL:** `docker exec gatheratthegrove-postgres-1 pg_resetwal` (DANGEROUS — only after a backup).
- **Crashed during a transaction:** restart usually recovers. `docker restart gatheratthegrove-postgres-1`.

### Escalation
If Postgres won't start at all, you may need to roll back to a sanitized snapshot from DO Spaces (see `scripts/preview/post-restore-purge.sql` for the restore flow once M1 is operational).

---

## ssl-expiring

**Severity:** warning · **Likely impact:** none yet — preventive alert.

> **Deferred:** SSL monitors fail-to-evaluate locally because `localhost` has no certs. This runbook applies once the M2 droplet ships with real certs.

### Symptoms
- One of the 4 public hostnames has a cert expiring in <14 days.

### Check first
1. Confirm with `openssl s_client -connect <host>:443 -servername <host> </dev/null 2>/dev/null | openssl x509 -noout -dates`
2. Is automatic Let's Encrypt renewal stuck? Check the acme-companion logs once M2 lands.

### Common fixes
- **Let's Encrypt rate-limit:** check the acme-companion logs for "429 Too Many Requests".
- **Cert renewal hook misfired:** manually run renewal: `docker exec acme-companion /app/force_renew`.

---

## checkout-broken

**Severity:** warning · **Likely impact:** a shopper could not get a shipping quote or reach the pay page.

### Symptoms
- `rum-checkout-refusal-warning`: a shopper's browser got a 4xx/5xx from `/api/cart/quote`, `/api/checkout` or `/api/checkout/session` on `atthegrovenursery.com` in the last 15 minutes. The Discord row names the route, the status and how many sessions.
- `rum-purchase-drop-warning`: 5 or more shoppers started checkout in an hour and none paid.

Synthetic monitor sessions are not counted in either rule.

### Check first
1. Find the session in OpenObserve (`_rumdata`, last hour):
   `SELECT _timestamp, session_id, resource_url, resource_status_code, view_url FROM "_rumdata" WHERE type = 'resource' AND resource_status_code >= 400 AND resource_url LIKE '%/api/c%' ORDER BY _timestamp DESC`
2. Match the time to the nursery app log (`doctl apps logs <app id> --type run`) and the Odoo log on `grove-prod-odoo` (`docker compose logs odoo --since 1h | grep -E 'cart/quote|checkout'`). The response body with the reason is there; RUM keeps only the status code.
3. A 400 on `/api/cart/quote` is usually an address the quote cannot handle (2026-12-31: no planting zone for the ZIP). One shopper with a typo is not an outage; the same status from several sessions is.

### Not counted
- 503 and 504 on `/api/checkout` and `/api/checkout/session`. That is what the nursery checkout hold looks like from a browser ([RUNBOOK-nursery-checkout-hold.md](RUNBOOK-nursery-checkout-hold.md)). Take them out of the rule's exclusion when the hold comes off.
- `/api/checkout/promo`.

---

## rum-silent

**Severity:** warning · **Likely impact:** none for shoppers. Every other `rum-*` rule is blind until this clears.

### Symptoms
- No `_rumdata` rows with `service = 'grove-nursery'` for 12 hours. Synthetic monitor sessions count, so this means the pipeline stopped, not that the shop was quiet.

### Check first
1. Is the tracker on? The nursery app needs `RUN_TIME` env `RUM_ENABLED`, `OO_RUM_SITE` and `OO_RUM_CLIENT_TOKEN` (`var.nursery_rum_enabled`, production `apps.tf`). A storefront promote from a branch without them turns it off.
2. Is the public RUM endpoint up? It is the Caddy vhost on `grove-obs` (`observability/compose/Caddyfile-rum.tpl`). Load a nursery page and look for the `/rum/v1/` request in the browser network tab: blocked, CORS error or 5xx.
3. Is OpenObserve ingesting anything? Check `synthetic_uptime` for fresh rows. If that is stale too, the problem is OpenObserve or the droplet disk, not RUM.
4. Did the synthetic monitors stop (`synthetic-nursery` workflow disabled or failing)? With sales paused they are most of the traffic.

---

## smoke-test-no-action-needed

**Severity:** test · **Likely impact:** none.

This is what `scripts/smoke-test-monitoring.sh` sends as a connectivity probe. If it arrives in Discord, the wiring works. Ignore it.

---

# USE (resource) runbooks

> These fire from the OTel Collector hostmetrics/docker_stats streams. Two hosts
> share the same OpenObserve streams and are separated by `host_role`:
> `odoo-droplet` (the app/Odoo box, `otel/otelcol-config.yaml`) and `agenticos`
> (the AgenticOS/paperclip-server box, AgenticOS repo `infra/otel/otelcol-agenticos.yaml`, GOL-54).
> DO-native alerts (`monitor-alerts.tf`, P0) are the redundant fast layer for the
> agenticos host. Thresholds are pending live validation against the obs-droplet.

## droplet-cpu

**Severity:** warning >70% / critical >90% (10m) · **Host:** odoo-droplet · **Likely impact:** slow storefront + Odoo responses; risk of container thrash.

### Check first
1. Which container is hot: OpenObserve `container_cpu_utilization{host_role='odoo-droplet'}` top-N (or on the box: `docker stats --no-stream`).
2. Is it steady-state load or a runaway (a stuck Odoo worker / cron)?

### Common fixes
- **Runaway Odoo worker:** `make restart-odoo`.
- **Sustained real load:** scale the droplet (see `05-resize.sh` in the odoocker infra kit) — board-gated spend.

### Escalation
If both warning + critical hold >30m with no single hot container, it's genuine capacity — escalate for a resize.

---

## container-ram

**Severity:** warning >80% / critical >95% of limit (5m, any container) · **Host:** odoo-droplet · **Likely impact:** OOM kill of the named container (Odoo workers most likely).

### Check first
1. `docker stats --no-stream` — confirm the `{container_name}` and its limit.
2. `dmesg | tail` for a prior "killed process" (OOM) on that container.

### Common fixes
- **Odoo worker leak:** `make restart-odoo`; if recurrent, lower `--limit-memory-hard`/worker count or raise the container `mem_limit` if the box has headroom.
- **Wrong limit:** adjust `mem_limit` in `docker-compose.override.production.yml`.

### Escalation
Recurrent critical on the same container = right-size the limit or the droplet; escalate the spend.

---

## disk-data

**Severity:** warning >75% / critical >90% · **Host:** odoo-droplet · **Likely impact:** near-full data volume kills MinIO writes + Postgres WAL (silent-then-catastrophic).

### Check first
1. On the box: `df -h /data /` and `du -sh /data/* | sort -h | tail`.
2. Usual culprits: MinIO objects (OpenObserve Parquet), Postgres WAL, Docker images/logs.

### Common fixes
- **Docker bloat:** `docker system prune -f` (safe) / `docker image prune -a`.
- **MinIO/Parquet growth:** confirm OpenObserve retention; offload to DO Spaces.
- **Volume genuinely full:** attach/grow a DO block volume.

### Escalation
Critical (>90%) is act-now — a full volume corrupts Postgres WAL. Clear space or grow the volume immediately.

---

## agenticos-cpu

**Severity:** warning >70% / critical >90% (10m) · **Host:** agenticos · **Likely impact:** slow/stalled agent runs; risk of thrash.

### Check first
1. Hot container via OpenObserve `container_cpu_utilization{host_role='agenticos'}` (usually `paperclip-server`, which runs every agent subprocess).
2. Runaway agent loop vs genuine concurrency (market season).

### Common fixes
- **Runaway container:** restart it on the box.
- **Sustained real load:** resize the AgenticOS droplet — see [GOL-51](/GOL/issues/GOL-51) autoscaling; board-gated spend.

### Escalation
Sustained critical with no single culprit = capacity; escalate a resize via GOL-51.

---

## agenticos-memory

**Severity:** warning >70% / critical >90% host RAM (10m) · **Host:** agenticos · **Likely impact:** OOM kill — this box crashed the UI at 103% (the reason GOL-51 exists).

### Check first
1. `system_memory_utilization{host_role='agenticos'}` trend + `system_paging_utilization` (swap is the P0 safety net — is it engaging?).
2. Top container by `container_memory_percent{host_role='agenticos'}` (usually `paperclip-server`).

### Common fixes
- **Swap absorbing it:** confirm the 4G swap file is active (`swapon --show`); it buys time, not a fix.
- **Hot container:** restart it; if recurrent, the box needs more RAM.

### Escalation
Critical = imminent OOM. If swap is already saturated, resize the droplet now (GOL-51). The DO-native alert (`monitor-alerts.tf`) covers this same signal as the fast redundant layer.

---

## agenticos-container-ram

**Severity:** warning >80% / critical >95% of limit (5m, any container) · **Host:** agenticos · **Likely impact:** OOM kill of the named container.

### Check first
1. `docker stats --no-stream` on the box — confirm `{container_name}` + limit.
2. `dmesg | tail` for a prior OOM kill.

### Common fixes
- **paperclip-server growth:** restart it; if recurrent, raise its `mem_limit` (if the host has headroom) or lower agent concurrency.

### Escalation
Recurrent critical on the same container = right-size the limit or the droplet (GOL-51).

---

## agenticos-disk

**Severity:** warning >75% / critical >90% root filesystem · **Host:** agenticos · **Likely impact:** a full disk stalls Docker + the agent runtime.

### Check first
1. `df -h /` and `du -sh /* 2>/dev/null | sort -h | tail` on the box.
2. Usual culprits: Docker images/logs, the swap file, agent workspaces.

### Common fixes
- **Docker bloat:** `docker system prune -f` / `docker image prune -a`.
- **Log growth:** check journald / container log rotation.

### Escalation
Critical (>90%) is act-now — free space or grow the volume before Docker/the runtime stalls.

---

## Operational runbooks

Procedures that are not tied to an alert key. Each one is a standalone `docs/RUNBOOK-*.md` file. When you add a new one, list it here.

### Release and deploy

- [RUNBOOK-release-train.md](RUNBOOK-release-train.md): Grove Release Train (biweekly QA window)
- [RUNBOOK-storefront-release.md](RUNBOOK-storefront-release.md): Production Storefront Release (App Platform) — Option A appendix
- [RUNBOOK-module-upgrade.md](RUNBOOK-module-upgrade.md): custom-module upgrades on L3 Odoo (QA + production)
- [RUNBOOK-qa-module-upgrade.md](RUNBOOK-qa-module-upgrade.md): QA Odoo module upgrade (`-u <module>`)
- [RUNBOOK-db-promotion-cutover.md](RUNBOOK-db-promotion-cutover.md): DB promotion / cutover (move the filestore WITH the DB)
- [RUNBOOK-apex-launch-cutover.md](RUNBOOK-apex-launch-cutover.md): Brand-apex launch cutover — 4 apexes → App Platform (GOL-287 / GOL-116c)
- [RUNBOOK-nursery-golive.md](RUNBOOK-nursery-golive.md): Nursery storefront go-live (GOL-484, revenue #1)
- [RUNBOOK-consult-host.md](RUNBOOK-consult-host.md): Grove Consult host (consult.gatheringatthegrove.com) — GOL-3577
- [RUNBOOK-merge-queue-enqueue-identity.md](RUNBOOK-merge-queue-enqueue-identity.md): Merge-queue enqueue identity — operations runbook (GOL-2524)
- [prod-hand-installed-core-modules.md](prod-hand-installed-core-modules.md): registry of stock Odoo modules installed on prod by hand (outside `AUTO_UPGRADE_MODULES`) — `survey`, `google_calendar` (GOL-3831)

### Odoo data and database

- [RUNBOOK-managed-pg-odoo-bootstrap.md](RUNBOOK-managed-pg-odoo-bootstrap.md): Odoo on DO Managed Postgres: first-boot DB bootstrap
- [RUNBOOK-odoo-filestore-restore.md](RUNBOOK-odoo-filestore-restore.md): Odoo filestore backup & restore (prod)
- [RUNBOOK-provision-ceo-odoo-login.md](RUNBOOK-provision-ceo-odoo-login.md): Provision the CEO's prod Odoo login (GOL-1780)
- [RUNBOOK-qa-test-data-cleanup.md](RUNBOOK-qa-test-data-cleanup.md): QA test-data cleanup (pre-freeze teardown)

### Payments, email and webhooks

- [RUNBOOK-checkout-stripe-guardrails.md](RUNBOOK-checkout-stripe-guardrails.md): Checkout / Stripe / secrets — guardrails & best practices
- [RUNBOOK-nursery-checkout-hold.md](RUNBOOK-nursery-checkout-hold.md): Nursery checkout maintenance hold, `CHECKOUT_HOLD` on the nursery app (GOL-4191 / company-3 books window)
- [RUNBOOK-mailgun-transactional-email.md](RUNBOOK-mailgun-transactional-email.md): Mailgun SMTP transactional email (GOL-248)
- [RUNBOOK-publish-webhook-secrets.md](RUNBOOK-publish-webhook-secrets.md): QA publish-webhook HMAC secrets

### Observability

- [RUNBOOK-prod-synthetics-golive.md](RUNBOOK-prod-synthetics-golive.md): Tier-1 synthetics go-live vs PRODUCTION (GOL-2325)
- [RUNBOOK-otlp-ingest-GOL-2330.md](RUNBOOK-otlp-ingest-GOL-2330.md): public OTLP ingest endpoint (GOL-2330)

### Network, firewalls and droplets

- [RUNBOOK-agent-plane-firewall-GOL-2569.md](RUNBOOK-agent-plane-firewall-GOL-2569.md): fence the agent plane (`agenticos-droplet`) behind a cloud firewall
- [RUNBOOK-firewall-census-GOL-2572.md](RUNBOOK-firewall-census-GOL-2572.md): the account-wide firewall census fired (GOL-2572)
- [RUNBOOK-prod-odoo-ci-fence-GOL-3414.md](RUNBOOK-prod-odoo-ci-fence-GOL-3414.md): CI SSH through the prod Odoo fence (GOL-3414)
- [RUNBOOK-reattach-prod-odoo-firewall-GOL-2565.md](RUNBOOK-reattach-prod-odoo-firewall-GOL-2565.md): reattach `grove-prod-odoo-fw` to `grove-prod-odoo` (GOL-2565)
- [RUNBOOK-refresh-admin-ip-cidrs.md](RUNBOOK-refresh-admin-ip-cidrs.md): refresh the operator SSH allowlist (`admin_ip_cidrs`)
- [RUNBOOK-blogs-reserved-ip-cutover.md](RUNBOOK-blogs-reserved-ip-cutover.md): blogs droplet reserved IP + the pending replace (GOL-387)
- [RUNBOOK-blogs-user_data-reproducibility.md](RUNBOOK-blogs-user_data-reproducibility.md): grove-prod-blogs / grove-prod-odoo user_data reproducibility

### Agent plane and secrets

- [RUNBOOK-1password-agent-vault.md](RUNBOOK-1password-agent-vault.md): agent-writable 1Password vault for QA secrets
- [RUNBOOK-agent-github-push.md](RUNBOOK-agent-github-push.md): agent-plane GitHub push path
- [RUNBOOK-agent-odoo-keys.md](RUNBOOK-agent-odoo-keys.md): Per-agent Odoo users, API keys & MCP auth hardening
- [RUNBOOK-agent-plane-cred-hardening-GOL-2306.md](RUNBOOK-agent-plane-cred-hardening-GOL-2306.md): Harden agent-plane prod-credential exposure (GOL-2306)
- [RUNBOOK-otto-key-writeback.md](RUNBOOK-otto-key-writeback.md): Otto `ODOO_API_KEY` write-back vault (`Grove CI Writeback`)
- [RUNBOOK-rotate-op-service-account-token.md](RUNBOOK-rotate-op-service-account-token.md): rotate the 1Password service-account token (agent runtime)
- [RUNBOOK-dec-2026-credential-window-GOL-3802.md](RUNBOOK-dec-2026-credential-window-GOL-3802.md): December 2026 batched credential-rotation window — SSH key, DO tokens, Cloudflare + R2, Paperclip key, Stripe rename (GOL-3802)

### Terraform state

- [RUNBOOK-r2-state-lock-probe-GOL-2760.md](RUNBOOK-r2-state-lock-probe-GOL-2760.md): Measure whether Cloudflare R2 enforces Terraform state locking (GOL-2760)
