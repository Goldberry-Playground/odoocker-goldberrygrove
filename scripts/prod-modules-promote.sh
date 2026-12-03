#!/usr/bin/env bash
###############################################################################
# prod-modules-promote.sh -- promote the prod grove-odoo-modules pin
# (`CUSTOM_MODULES_REF`) to a reviewed SHA, run the migrations, and PROVE the
# money-path migration actually bound every company.
#
# WHY THIS EXISTS (GOL-2346, release Train #1)
# ---------------------------------------------------------------------------
# A Grove promote is TWO legs, not one workflow:
#
#   Leg A -- storefronts: fully automated by
#            .github/workflows/promote-storefronts.yml (bump image tags ->
#            targeted apply -> doctl create-deployment -> verify -> Discord).
#            That workflow bumps `hub_image_tag` + `tenant_image_tag` ONLY and
#            HARD-ABORTS if the sed ever touches `custom_modules_ref`
#            (GOL-1708 finding 1) -- so it can never do Leg B.
#
#   Leg B -- modules (THIS SCRIPT): `custom_modules_ref` feeds
#            cloud-init-odoo.yaml.tpl -> `user_data`, and
#            `digitalocean_droplet.odoo` carries
#            `lifecycle { ignore_changes = [user_data, ...] }`. So a plain
#            `terraform apply` of a new pin is a NO-OP, and forcing it through
#            means a droplet REPLACE (outage + the GOL-93 filestore gate).
#            The established safe path (precedents 34cc4548 / 22fbb71 /
#            0b36ecfa) is: edit CUSTOM_MODULES_REF in the droplet's
#            /etc/grove/.env -> git-sync pulls -> the entrypoint's
#            AUTO_UPGRADE_MODULES pass runs the migrations -> THEN converge the
#            committed Terraform default onto what is now live
#            (`scripts/reconcile_modules_pin.py`, rollback-safe; merge != deploy).
#
# Leg B was the only part of a promote with no tooling: a human sed on a live
# revenue box, with the success condition held in someone's head. This script
# is that path, made idempotent, fail-closed, and self-verifying.
#
# THE MONEY GUARD (the reason this is not just a convenience wrapper)
# ---------------------------------------------------------------------------
# grove_headless's `setup_wv_sales_tax` (hooks.py) wraps EVERY company in
# try/except and swallows failures at WARNING so tax setup can never abort an
# upgrade. That is the right availability call -- but it means a PARTIAL BIND
# EXITS 0 AND LOOKS LIKE SUCCESS. A company left on the old 7% / demo 15% tax
# mis-charges every order it takes. "The upgrade finished" is therefore NOT the
# success condition. The real one is this line in the odoo log:
#
#     grove_headless: WV 6% state sales tax bound for N of N companies
#
# where both numbers match. This script parses that line and exits 9 on
# `bound for only X of N`.
#
# BUT THE LOG LINE IS A PROXY, NOT THE TRUTH (GOL-2346, QA 2026-09-23).
# `setup_wv_sales_tax` is reachable two ways: the `post_init_hook` (FRESH
# INSTALL ONLY) and `migrations/19.0.1.47.0/post-migrate.py`. Odoo runs a
# migration script only when the DB's RECORDED version
# (`ir_module_module.latest_version`) is BELOW the script's version -- so on a
# database already recorded at >= 19.0.1.47.0 the migration is SKIPPED
# SILENTLY, no bind line is ever logged, and the old guard's "no line => exit
# 8" fired on a database that was in fact perfectly bound. That is exactly what
# happened on QA on 2026-09-23 (recorded 19.0.1.51.0; Josh had to fall back to
# reading the binding by hand in `odoo shell`).
#
# So the guard no longer trusts the log line alone. It ALWAYS finishes with the
# authoritative check -- the same read Josh did by hand -- straight out of the
# database:
#
#     every res.company.account_sale_tax_id  == "WV State Sales Tax 6%" @ 6.0
#     every GROVE-SHIP product.taxes_id      == exactly that one tax
#
# Exit 9 = a bind was VERIFIED WRONG (money defect -- stop the promote).
# Exit 8 = the bind could NOT BE VERIFIED at all (unknown -- also stop, but the
#          fix is to get a read, not to roll back).
# See docs/RUNBOOK-module-upgrade.md "Promoting the prod modules pin (Leg B)".
#
# ACCESS: port 22 on the prod droplet is firewalled to the admin IP. Run from
# an operator machine holding the admin IP + the droplet's SSH key.
# Intentionally NOT a CI job (GitHub runners are not on the admin IP, and a
# prod module migration should never fire from a push).
#
# SAFE BY DEFAULT: with no CONFIRM=PROMOTE, this runs the read-only pre-flight
# and stops. Nothing on the droplet is written. Run it that way first, always.
#
# IDEMPOTENT: re-running against a droplet already on TARGET_REF re-reports
# state and makes no change (the entrypoint's revision marker turns the restart
# into a documented no-op). A resumed/retried run converges; it does not
# accrete.
#
# ACTIVATING A NEW CONTAINER ENV VAR IN THE SAME TOUCH (GOL-2507, GOL-2822)
# ---------------------------------------------------------------------------
# A secret that grove_headless reads from `os.environ` needs BOTH the droplet's
# /etc/grove/.env line AND the odoo service's compose `environment:`
# passthrough -- the /.env mount only feeds odoorc.sh's odoo.conf, so a var
# present only there NEVER reaches the process (the GOL-1935 footgun). Both
# points are rendered from `user_data`, which prod's droplet carries in
# `lifecycle { ignore_changes = [...] }` -- so merging the Terraform chain is a
# provable no-op and the running box only picks the var up on a REBUILD.
#
# Rather than make that a second hand-edited prod touch on promote day, pass
# the value in and this script converges both points in place and recreates
# odoo (a plain `restart` would keep the OLD container env). It is a bridge,
# not a snowflake: the committed cloud-init already renders both lines, so the
# next rebuild reproduces the box without this step.
#
#   PERENUAL_API_KEY="$(op read 'op://Goldberry Grove - Admin/perenual_api_key/credential')" \
#     TARGET_REF=<sha> CONFIRM=PROMOTE scripts/prod-modules-promote.sh
#
# Unset => the whole converge is skipped and the promote behaves exactly as it
# did before. The value travels to the droplet on STDIN, never in argv (so it
# is never in either machine's process list), and is never echoed.
#
# THE STRIPE TAX CUTOVER FLAG RIDES THE SAME MACHINERY (GOL-2568 / GOL-2822)
# ---------------------------------------------------------------------------
# GROVE_STRIPE_TAX_{TENANT} is the same SHAPE of problem -- a key grove_headless
# reads from `os.environ` (controllers/main.py `_stripe_tax_enabled`), rendered
# by cloud-init into /etc/grove/.env AND by the odoo service's compose
# `environment:` block, both inside prod's ignored `user_data`. So activating it
# used to be the GOL-1772 Option B hand-edit: a second prod touch on promote
# day, verified by eye. Pass it here instead and the pin bump and the flag flip
# are ONE converge with process-level verification:
#
#   GROVE_STRIPE_TAX_NURSERY=1 TARGET_REF=<sha> CONFIRM=PROMOTE \
#     scripts/prod-modules-promote.sh
#
# THIS IS A MONEY PATH: the flag decides whether Stripe or Odoo computes what a
# customer is charged. Flip it only as a named, board-approved step, and only
# after the QA e2e gate asserted amounts for a WV and a non-WV address
# (grove-odoo-modules docs/stripe-tax-cutover.md, Gate 4).
#
# Accepted values are exactly the tokens `_stripe_tax_enabled` recognises --
# truthy 1/true/yes/on, falsey 0/false/no/off -- matched case-insensitively and
# written lowercase. Anything else is REFUSED locally, before any SSH: the
# module treats an unrecognised value as OFF, so a typo would leave prod
# charging Odoo tax while the operator believed Stripe Tax was live (the exact
# failure var.grove_stripe_tax_tenants' own validation block calls out). Passing
# a falsey token is the one-command ROLLBACK -- it converges and verifies the
# same three points, so "off" is proven off rather than assumed.
#
# Per-tenant vars: GROVE_STRIPE_TAX_GOLDBERRY / _GGG / _NURSERY. Each is
# independent; unset ones are not touched. The pre-flight reports the three-way
# state (.env / deployed compose / process env) for ALL THREE on every run, so
# a read-only pre-flight always answers "which tenants are on Stripe Tax right
# now?" without being asked to converge anything.
#
# THE PRINTIFY PASSTHROUGH RIDES IT TOO (GOL-3316, Train #3)
# ---------------------------------------------------------------------------
# PRINTIFY_API_TOKEN / PRINTIFY_SHOP_ID / PRINTIFY_WEBHOOK_SECRET /
# PRINTIFY_DRY_RUN are the same shape again: grove_headless reads them from
# `os.environ`, cloud-init renders them into /etc/grove/.env AND the odoo
# compose `environment:` block, both inside prod's ignored `user_data` -- so a
# box built before this chain landed (GOL-3316) has NEITHER, and a value Josh writes into
# .env would stop at odoorc.sh (the GOL-3209 / PERENUAL trap). This flag lands
# the PASSTHROUGH on the running box without a droplet replace:
#
#   PRINTIFY_PASSTHROUGH=1 TARGET_REF=<sha> CONFIRM=PROMOTE \
#     scripts/prod-modules-promote.sh
#
# It is an opt-in FLAG, not a value channel. For each of the four keys it adds
# the compose passthrough if missing (ensure_compose_key), appends an EMPTY
# `KEY=` line to .env ONLY when no line exists (an existing line -- Josh's
# value, or cloud-init's render -- is never touched), and recreates odoo. The
# secrets themselves are Josh's to set in /etc/grove/.env afterwards; this
# script carries no Printify value on any channel and never echoes one. After
# the recreate it verifies each key is PRESENT in the odoo process env (empty
# is the expected state before Josh sets values; ABSENT means the passthrough
# did not take and exits 10). The pre-flight reports the three-point state of
# all four keys on every run, values withheld for the three secrets.
#
# Usage:
#   TARGET_REF=<40-char sha> scripts/prod-modules-promote.sh            # pre-flight only
#   TARGET_REF=<40-char sha> CONFIRM=PROMOTE scripts/prod-modules-promote.sh
#   PROD_HOST=<user@host> TARGET_REF=<sha> CONFIRM=PROMOTE ...        # override the alias
#
# A CONFIRM=PROMOTE run first opens a 30-minute Keep maintenance window for
# WARNING alerts (criticals still page) so the restart's latency blip does not
# page Discord -- scripts/obs-maintenance-window.sh, fail-open. OBS_MUTE=0 skips
# it; OBS_MUTE_MINUTES=<n> resizes it.
#
# After a successful run, converge committed HCL onto the now-live pin:
#   gh workflow run reconcile-modules-pin.yml -f modules_sha=<TARGET_REF>
###############################################################################
set -euo pipefail

# Default = the `grove-prod-odoo` ~/.ssh/config alias, which must exist on the
# operator's machine (Host grove-prod-odoo + HostName/User root/IdentityFile).
# Without it ssh fails fast with "Could not resolve hostname grove-prod-odoo";
# add the alias, or override PROD_HOST=<user@host>. NOT the reserved IP
# (root@174.138.119.171): that connection is refused, as found on the Train #5
# promote day (GOL-4011). And NOT the odoo.gatheringatthegrove.com hostname:
# that record is `proxied = true`, so it resolves to Cloudflare edge IPs that
# never carry port 22, and ssh hangs until the OS TCP timeout. That old default
# made every promote from a stock shell hang silently after the banner
# (2026-09-30, GOL-2677 promote).
PROD_HOST="${PROD_HOST:-grove-prod-odoo}"
DEPLOY_DIR="${DEPLOY_DIR:-/etc/grove}"
FILESTORE_DIR="${FILESTORE_DIR:-/mnt/odoo-filestore}"
MARKER="${MARKER:-${FILESTORE_DIR}/.grove-modules-rev}"
TARGET_REF="${TARGET_REF:-}"
CONFIRM="${CONFIRM:-}"
# git-sync's GITSYNC_PERIOD defaults to 60s; allow a few periods plus clone time.
SYNC_TIMEOUT="${SYNC_TIMEOUT:-300}"
# The blocking --init/--update pass on a real DB can take a few minutes.
UPGRADE_TIMEOUT="${UPGRADE_TIMEOUT:-900}"
# Seconds between polls of the two waits above. Exposed only so the test
# harness can run them fast; leave it alone in real use.
POLL_INTERVAL="${POLL_INTERVAL:-10}"
# The grove_headless migration that binds the WV 6% state tax. A database whose
# RECORDED version is already >= this will skip it (and log no bind line) --
# the pre-flight reports that up front so it is never a surprise mid-promote.
TAX_MIGRATION="${TAX_MIGRATION:-19.0.1.47.0}"
# The authoritative tax the bind must land on, as created by
# grove_headless/hooks.py (WV_STATE_NAME). Kept as a var so a future rate change
# is a one-line edit here plus the module.
WV_TAX_NAME="${WV_TAX_NAME:-WV State Sales Tax 6%}"
WV_TAX_AMOUNT="${WV_TAX_AMOUNT:-6.0}"
# Optional: the Perenual plant-facts key to activate in the SAME touch
# (GOL-2507). Empty => no converge at all, byte-for-byte the old behaviour.
PERENUAL_API_KEY="${PERENUAL_API_KEY:-}"
# Optional: the per-tenant Stripe Tax cutover flags to converge in the SAME
# touch (GOL-2568 / GOL-2822). Each is independent; UNSET means "do not touch
# this tenant", which is NOT the same as OFF -- OFF is an explicit falsey token.
# All unset => byte-for-byte the old behaviour.
GROVE_STRIPE_TAX_GOLDBERRY="${GROVE_STRIPE_TAX_GOLDBERRY:-}"
GROVE_STRIPE_TAX_GGG="${GROVE_STRIPE_TAX_GGG:-}"
GROVE_STRIPE_TAX_NURSERY="${GROVE_STRIPE_TAX_NURSERY:-}"
# The tenant slugs this script knows about, upper-cased. Same closed set
# var.grove_stripe_tax_tenants' validation block enforces, and the same set
# website_id.grove_tenant_slug() can return. Exposed only so the test harness
# can narrow it; leave it alone in real use.
STRIPE_TAX_TENANTS="${STRIPE_TAX_TENANTS:-GOLDBERRY GGG NURSERY}"
# Optional: land the Printify env passthrough on the RUNNING box in the SAME
# touch (GOL-3316, Train #3). A FLAG, not a value: the four PRINTIFY_* keys gain
# a compose `environment:` passthrough plus an EMPTY /etc/grove/.env line where
# one is missing (existing lines and values are never touched -- the secrets
# are Josh's to set), then odoo is recreated. Unset => byte-for-byte the old
# behaviour. The key list is exposed only so the test harness can see it.
PRINTIFY_PASSTHROUGH="${PRINTIFY_PASSTHROUGH:-}"
PRINTIFY_KEYS="${PRINTIFY_KEYS:-PRINTIFY_API_TOKEN PRINTIFY_SHOP_ID PRINTIFY_WEBHOOK_SECRET PRINTIFY_DRY_RUN}"

# Deploy-window alert mute (see the block after the banner). Minutes, and the
# helper to call -- the override exists only for the test harness.
OBS_MUTE="${OBS_MUTE:-1}"
OBS_MUTE_MINUTES="${OBS_MUTE_MINUTES:-30}"
OBS_MUTE_CMD="${OBS_MUTE_CMD:-$(cd "$(dirname "$0")" && pwd)/obs-maintenance-window.sh}"

die() { echo "ERROR: $*" >&2; exit 2; }

# Fail fast on the Cloudflare-proxied hostnames rather than hanging on a TCP
# connect that can never complete (see the PROD_HOST default above).
case "${PROD_HOST#*@}" in
  odoo.gatheringatthegrove.com|*.gatheringatthegrove.com)
    die "PROD_HOST=${PROD_HOST} is Cloudflare-proxied -- port 22 never reaches the droplet.
       Use the ~/.ssh/config alias (the default, grove-prod-odoo) or another
       user@host that reaches the droplet's own port 22."
    ;;
esac

[ -n "${TARGET_REF}" ] || die "TARGET_REF is required (the reviewed grove-odoo-modules SHA to promote).
       usage: TARGET_REF=<40-char sha> [CONFIRM=PROMOTE] $0"

# Validate locally so a typo fails before we ever reach the droplet. This is
# the same 40-char-hex contract var.custom_modules_ref's own validation block
# enforces (GOL-892) -- a branch name here would make compose fail at `up`.
printf '%s' "${TARGET_REF}" | grep -Eq '^[0-9a-f]{40}$' \
  || die "TARGET_REF must be a full 40-char lowercase hex commit SHA (got: ${TARGET_REF})"

if [ -n "${CONFIRM}" ] && [ "${CONFIRM}" != "PROMOTE" ]; then
  die "CONFIRM must be exactly PROMOTE to mutate production (got: ${CONFIRM})"
fi

# Validate the optional key LOCALLY, before we reach the droplet, against the
# same contract var.perenual_api_key's own validation block enforces: cloud-init
# writes it UNQUOTED into /etc/grove/.env, which is bash-sourced under
# `set -euo pipefail`, so a space/quote/$ would break the NEXT boot -- long
# after this run looked successful. The error deliberately does not echo the
# value.
PERENUAL_CONVERGE=0
if [ -n "${PERENUAL_API_KEY}" ]; then
  printf '%s' "${PERENUAL_API_KEY}" | grep -Eq '^[A-Za-z0-9._~+/=:-]{8,200}$' \
    || die "PERENUAL_API_KEY must be a plain API token with NO whitespace or shell
       metacharacters (A-Za-z0-9 and . _ ~ + / = : - only, 8-200 chars). Value not
       echoed. cloud-init writes it unquoted into the bash-sourced /etc/grove/.env."
  PERENUAL_CONVERGE=1
fi

# Validate the optional Stripe Tax flags LOCALLY too, but against a much
# tighter contract than Perenual's charset: the ONLY safe values are the tokens
# grove_headless actually recognises. `_stripe_tax_enabled` does
# `(os.environ.get(key) or "").strip().lower() in ("1","true","yes","on")` --
# so ANY unrecognised string is silently OFF. That is the dangerous failure:
# `GROVE_STRIPE_TAX_NURSERY=ture` would converge, verify, print success, and
# leave prod charging Odoo tax while the operator believed Stripe Tax was live.
# Refuse it here instead of letting the box accept it.
#
# STRIPE_TAX_WANTS accumulates "TENANT=value" pairs (lowercased value) for the
# tenants actually being converged. Empty => no Stripe Tax converge at all.
STRIPE_TAX_WANTS=""
STRIPE_TAX_CONVERGE=0
for _t in ${STRIPE_TAX_TENANTS}; do
  case "${_t}" in
    GOLDBERRY) _v="${GROVE_STRIPE_TAX_GOLDBERRY}" ;;
    GGG)       _v="${GROVE_STRIPE_TAX_GGG}" ;;
    NURSERY)   _v="${GROVE_STRIPE_TAX_NURSERY}" ;;
    *)
      die "STRIPE_TAX_TENANTS contains an unknown tenant slug '${_t}'. Only GOLDBERRY,
       GGG and NURSERY exist (the values website_id.grove_tenant_slug() returns,
       upper-cased). A typo here would silently skip the tenant you meant to flip."
      ;;
  esac
  # Unset/empty => not requested. Deliberately NOT treated as "set it to OFF":
  # an operator who wants OFF says so with a falsey token, and then gets the
  # same converge + process-level proof the ON path gets.
  if [ -z "${_v}" ]; then
    continue
  fi
  _v="$(printf '%s' "${_v}" | tr '[:upper:]' '[:lower:]')"
  case "${_v}" in
    1|true|yes|on|0|false|no|off) ;;
    *)
      # Echo the offending value -- a typo is undiagnosable otherwise -- but
      # TRUNCATE it. A recognised token is at most 5 chars, so anything longer
      # is a mis-set variable, and a promote log gets pasted into tickets and
      # Discord. GOL-2531 is the precedent for assuming the worst about what a
      # wrong value might be holding.
      _shown="$(printf '%s' "${_v}" | cut -c1-12)"
      if [ "${#_v}" -gt 12 ]; then
        _shown="${_shown}... (truncated)"
      fi
      die "GROVE_STRIPE_TAX_${_t}='${_shown}' is not a recognised value. Use a truthy token
       (1, true, yes, on) to hand this tenant's sales tax to Stripe Tax, or a falsey
       one (0, false, no, off) to keep/return it to Odoo's computed WV line.
       grove_headless treats anything else as OFF WITHOUT COMPLAINING, so this run
       would have reported success while prod kept charging Odoo tax."
      ;;
  esac
  STRIPE_TAX_WANTS="${STRIPE_TAX_WANTS}${STRIPE_TAX_WANTS:+ }${_t}=${_v}"
  STRIPE_TAX_CONVERGE=1
done

# The Printify passthrough flag is validated LOCALLY against the same closed
# token set as the Stripe Tax flags, and for the same reason: a mis-set flag
# must be refused before any SSH rather than silently mean "no".
PRINTIFY_CONVERGE=0
if [ -n "${PRINTIFY_PASSTHROUGH}" ]; then
  case "$(printf '%s' "${PRINTIFY_PASSTHROUGH}" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on)  PRINTIFY_CONVERGE=1 ;;
    0|false|no|off) PRINTIFY_CONVERGE=0 ;;
    *)
      _shown="$(printf '%s' "${PRINTIFY_PASSTHROUGH}" | cut -c1-12)"
      if [ "${#PRINTIFY_PASSTHROUGH}" -gt 12 ]; then
        _shown="${_shown}... (truncated)"
      fi
      die "PRINTIFY_PASSTHROUGH='${_shown}' is not a recognised value. Use a truthy token
       (1, true, yes, on) to land the four PRINTIFY_* compose passthroughs on the
       running prod box, or leave it unset. It is a flag, not a value channel: the
       Printify secrets themselves are set by hand in /etc/grove/.env afterwards."
      ;;
  esac
fi

# Explicit if/then rather than `A && B` (repo shell audit 2026-06-29): under
# `set -e` an AND-list whose left side is false is exempt from errexit, but the
# explicit form is the one this repo reads consistently.
MODE="preflight"
if [ "${CONFIRM}" = "PROMOTE" ]; then
  MODE="promote"
fi

echo "== prod modules promote (${MODE}) =="
echo "   host:       ${PROD_HOST}"
echo "   deploy dir: ${DEPLOY_DIR}"
echo "   target ref: ${TARGET_REF}"
if [ "${PERENUAL_CONVERGE}" = "1" ]; then
  echo "   also converging: PERENUAL_API_KEY (GOL-2507) -- value read from the"
  echo "                    environment, sent on stdin, never printed"
fi
if [ "${STRIPE_TAX_CONVERGE}" = "1" ]; then
  echo "   also converging: Stripe Tax cutover flags (GOL-2568) -- ${STRIPE_TAX_WANTS}"
  echo "                    *** MONEY PATH: this changes what customers are charged. ***"
fi
if [ "${PRINTIFY_CONVERGE}" = "1" ]; then
  echo "   also landing:    Printify env passthrough (GOL-3316) -- ${PRINTIFY_KEYS}"
  echo "                    compose passthrough + empty .env lines only; values stay Josh's"
fi
if [ "${MODE}" = "preflight" ]; then
  echo "   NOTE: read-only pre-flight. Nothing will be written."
  echo "         Re-run with CONFIRM=PROMOTE to execute."
fi
echo

# Deploy-window alert mute. The odoo restart below makes the synthetic journeys
# and the /products RED rule slow for a few minutes, so their WARNING rules
# paged Discord after every promote (2026-12-02, 14:01Z). Open a Keep
# maintenance window for warnings only -- criticals still page -- BEFORE the
# restart, long enough to cover the upgrade plus the 5-minute alert windows.
# Fail-open by design (scripts/obs-maintenance-window.sh exits 0 on any
# failure); the `|| echo` only covers the helper itself being missing.
# OBS_MUTE=0 skips it. OBS_MUTE_CMD exists so the test harness can stub it.
if [ "${MODE}" = "promote" ] && [ "${OBS_MUTE}" != "0" ]; then
  echo ">> muting Grove warning alerts for ${OBS_MUTE_MINUTES}m (Keep maintenance window)"
  "${OBS_MUTE_CMD}" "${OBS_MUTE_MINUTES}" "modules promote ${TARGET_REF:0:12}" \
    || echo "WARNING: alert mute helper failed (${OBS_MUTE_CMD}); continuing -- expect latency warnings in Discord" >&2
  echo
fi

# The optional secret goes over STDIN, not argv: the remote payload is visible
# in the droplet's process list while it runs, so interpolating a key into it
# would leak it there (and into the local `ps` too). First line of the payload
# consumes it; `|| true` keeps `set -e` happy on an empty send.
# WARNING (GOL-2531): everything between the opening and closing double quote
# below is expanded by THIS shell before ssh runs -- comments included. An
# unescaped backtick or $ in prose executes/interpolates LOCALLY: a comment
# reading "inspect it with `printenv`" once spliced the whole local environment
# (a 1Password service-account token among it) into this payload and forced a
# rotation. Escape prose as \` and \$; write remote substitutions as \$( ... ).
# Never print the rendered payload from a shell that holds secrets -- run
# `python3 scripts/check-ssh-payload-escaping.py` (CI: "ssh payload render
# guard") or `bash -n` instead.
# shellcheck disable=SC2029  # we WANT the local vars expanded here, not on the droplet.
printf '%s\n' "${PERENUAL_API_KEY}" |
ssh -o StrictHostKeyChecking=yes -o ConnectTimeout=15 "${PROD_HOST}" "
  set -euo pipefail
  IFS= read -r PERENUAL_WANT || PERENUAL_WANT=''
  PERENUAL_CONVERGE='${PERENUAL_CONVERGE}'
  # The Stripe Tax flags are NOT secrets (they are one of eight literal tokens,
  # already validated locally against that closed set), so unlike the Perenual
  # key they ride the payload rather than stdin -- there is nothing here a
  # process list could leak, and the promote log WANTS to show them.
  STRIPE_TAX_WANTS='${STRIPE_TAX_WANTS}'
  STRIPE_TAX_CONVERGE='${STRIPE_TAX_CONVERGE}'
  STRIPE_TAX_TENANTS='${STRIPE_TAX_TENANTS}'
  # The Printify passthrough is a flag plus a fixed key list -- no secret rides
  # the payload (the values are never this script's to carry).
  PRINTIFY_CONVERGE='${PRINTIFY_CONVERGE}'
  PRINTIFY_KEYS='${PRINTIFY_KEYS}'
  cd '${DEPLOY_DIR}'
  # DB_NAME lives in the deploy env file; the tax reads below need it to pick
  # the database. Extract ONLY that one var -- do NOT \`set -a; . .env\` the whole
  # file (GOL-2657). Sourcing exports the OLD CUSTOM_MODULES_REF (and
  # PERENUAL_API_KEY) into this shell, and docker compose interpolation prefers a
  # variable found in the shell environment over the same key in --env-file. So
  # the \`dc up --force-recreate custom-modules-sync\` below (which resolves
  # GITSYNC_REF=\\\${CUSTOM_MODULES_REF}) would recreate git-sync on the STALE ref
  # even after we rewrite .env to TARGET -> git-sync never advances -> exit 6.
  # A targeted read leaks nothing compose consumes; --env-file remains the sole
  # source of the rewritten keys.
  DB_NAME=\"\$(sed -n 's/^DB_NAME=//p' '${DEPLOY_DIR}/.env' | tail -1 | tr -d '\r')\"
  dc() { docker compose --env-file '${DEPLOY_DIR}/.env' \"\$@\"; }

  # Run a python snippet inside the odoo container against the live DB.
  # \`odoo shell\` reads the script from stdin; the banner and any logging go to
  # stderr/stdout around it, so every line we care about is tagged and grepped
  # out by the caller. Read-only by construction -- we never commit the cursor.
  odoo_py() { dc exec -T odoo odoo shell -d \"\${DB_NAME:-odoo}\" --no-http --log-level=warn; }

  TARGET='${TARGET_REF}'
  MODE='${MODE}'

  # --- pre-flight 1: the committed pin currently in the droplet's env file ---
  CURRENT=\"\$(sed -n 's/^CUSTOM_MODULES_REF=//p' '${DEPLOY_DIR}/.env' | tail -1 | tr -d '\r\"' )\"
  echo \">> /etc/grove/.env CUSTOM_MODULES_REF = \${CURRENT:-<unset>}\"

  # --- pre-flight 2: what git-sync has ACTUALLY checked out right now --------
  # git-sync v4 names each worktree by commit and repoints /workspace/current
  # at it, so the symlink target's basename IS the live revision. Ask the
  # sidecar's git first; fall back to the symlink as read from odoo (same
  # volume, mounted read-only there).
  SYNCED=\"\$(dc exec -T custom-modules-sync git -C /workspace/current rev-parse HEAD 2>/dev/null | tr -d '\r\n' || true)\"
  if ! printf '%s' \"\$SYNCED\" | grep -Eq '^[0-9a-f]{40}\$'; then
    SYNCED=\"\$(dc exec -T odoo sh -c 'basename \"\$(readlink -f /workspace/current)\"' 2>/dev/null | tr -d '\r\n' || true)\"
  fi
  printf '%s' \"\$SYNCED\" | grep -Eq '^[0-9a-f]{40}\$' || SYNCED=''
  echo \">> git-sync /workspace/current  = \${SYNCED:-<unresolved>}\"

  # --- pre-flight 3: the entrypoint's last-upgraded revision marker ---------
  LAST=\"\$(cat '${MARKER}' 2>/dev/null | tr -d '\r\n' || true)\"
  echo \">> upgrade marker ${MARKER} = \${LAST:-<none>}\"

  # --- pre-flight 4: the deployed compose MUST declare AUTO_UPGRADE_MODULES -
  # This is the whole migration mechanism. The deployed
  # /etc/grove/docker-compose.yml is written from cloud-init user_data, which
  # is in the droplet's terraform ignore_changes -- so a box provisioned before
  # AUTO_UPGRADE_MODULES was added to the source compose will NOT have it, and
  # the restart below would silently skip every migration and serve a
  # half-migrated DB. Fail closed rather than discover that from a wrong tax.
  AUTO=\"\$(grep -E '^[[:space:]]*AUTO_UPGRADE_MODULES:' '${DEPLOY_DIR}/docker-compose.yml' 2>/dev/null | head -1 | cut -d: -f2- | tr -d ' \r' || true)\"
  if [ -z \"\$AUTO\" ]; then
    echo 'ERROR: the DEPLOYED ${DEPLOY_DIR}/docker-compose.yml does not declare AUTO_UPGRADE_MODULES' >&2
    echo '       on the odoo service. Restarting odoo would advance the code WITHOUT running' >&2
    echo '       migrations -- a half-migrated production DB. This droplet predates the' >&2
    echo '       GOL-1009 entrypoint wiring (user_data is in ignore_changes, so terraform will' >&2
    echo '       not fix it in place). Hand-add' >&2
    echo '         AUTO_UPGRADE_MODULES: grove_headless,grove_support,grove_calendar,grove_schedule_f' >&2
    echo '       to the odoo service environment block (it is already in the source compose,' >&2
    echo '       so the edit is convergent and survives a rebuild), then re-run.' >&2
    exit 4
  fi
  echo \">> deployed compose AUTO_UPGRADE_MODULES = \$AUTO\"

  # --- pre-flight 5: on-disk manifest versions for the upgrade set ----------
  echo '>> on-disk manifest versions (pre-upgrade)'
  for mod in \$(printf '%s' \"\$AUTO\" | tr ',' ' '); do
    ver=\"\$(dc exec -T odoo grep -m1 version \"/workspace/current/\$mod/__manifest__.py\" 2>/dev/null | cut -d: -f2 | tr -cd '0-9.' || true)\"
    echo \"   \$mod: \${ver:-<unreadable>}\"
  done

  # --- pre-flight 6: the DB-RECORDED version, and whether the tax migration --
  # ---              will therefore actually run -----------------------------
  # The manifest above is what the CODE says. \`ir_module_module.latest_version\`
  # is what ODOO uses to decide which migration scripts to run, and the two
  # diverge routinely (QA 2026-09-23: manifest 19.0.1.51.0, recorded
  # 19.0.1.51.0, tax migration therefore skipped and no bind line logged).
  # Knowing this BEFORE the promote turns a mid-run surprise into an
  # expectation.
  echo '>> DB-recorded grove_headless version (decides which migrations run)'
  cat > /tmp/grove-recorded-version.py <<'PY'
for m in env['ir.module.module'].sudo().search([('name', '=', 'grove_headless')]):
    print('GROVEVER|' + m.name + '|' + (m.state or '') + '|' + (m.latest_version or ''))
PY
  RECORDED=\"\$(odoo_py < /tmp/grove-recorded-version.py 2>/dev/null \
    | grep '^GROVEVER|grove_headless|' | tail -1 | cut -d'|' -f4 | tr -d ' \r' || true)\"
  echo \"   installed_version = \${RECORDED:-<unreadable>}  (tax migration = ${TAX_MIGRATION})\"

  TAX_MIG_PENDING='unknown'
  if [ -n \"\$RECORDED\" ]; then
    # sort -V puts the lower version first. If the MIGRATION sorts first, the
    # recorded version is >= it, so Odoo will skip the script.
    if [ \"\$(printf '%s\n%s\n' \"\$RECORDED\" '${TAX_MIGRATION}' | sort -V | head -1)\" = '${TAX_MIGRATION}' ]; then
      TAX_MIG_PENDING='no'
    else
      TAX_MIG_PENDING='yes'
    fi
  fi
  case \"\$TAX_MIG_PENDING\" in
    yes)
      echo \"   -> below ${TAX_MIGRATION}: the WV-tax migration WILL run; expect a 'bound for N of N' line.\" ;;
    no)
      echo \"   -> already >= ${TAX_MIGRATION}: Odoo will SKIP the WV-tax migration, so NO bind line will\"
      echo '      be logged. That is NOT a fault -- the post-upgrade guard reads the binding'
      echo '      straight out of the database instead.' ;;
    *)
      echo '   -> recorded version unreadable; the post-upgrade guard reads the database directly anyway.' ;;
  esac

  # --- pre-flight 7: PERENUAL_API_KEY activation state (GOL-2507) ----------
  # Reported on EVERY run, converge requested or not, so the pre-flight always
  # answers 'is the Perenual half live on prod?'. The VALUE is never printed --
  # only set / empty / unset.
  PERENUAL_ENV_COUNT=\"\$(grep -c '^PERENUAL_API_KEY=' '${DEPLOY_DIR}/.env' || true)\"
  PERENUAL_ENV_VALUE=\"\$(sed -n 's/^PERENUAL_API_KEY=//p' '${DEPLOY_DIR}/.env' | tail -1 | tr -d '\r')\"
  PERENUAL_COMPOSE='no'
  if grep -Eq '^[[:space:]]*PERENUAL_API_KEY:' '${DEPLOY_DIR}/docker-compose.yml' 2>/dev/null; then
    PERENUAL_COMPOSE='yes'
  fi
  if [ -n \"\$PERENUAL_ENV_VALUE\" ]; then
    PERENUAL_ENV_STATE='set'
  elif [ \"\$PERENUAL_ENV_COUNT\" != '0' ]; then
    PERENUAL_ENV_STATE='empty'
  else
    PERENUAL_ENV_STATE='unset'
  fi
  # What the RUNNING container actually has -- the only thing perenual.py reads.
  # Non-EMPTY, not merely present: \`printenv\` exits 0 on a var that compose
  # interpolated to the empty string, which is exactly the unkeyed state
  # PerenualProvider.configured treats as 'not configured'.
  PERENUAL_RUNTIME='no'
  if [ -n \"\$(dc exec -T odoo printenv PERENUAL_API_KEY 2>/dev/null | tr -d '\r\n' || true)\" ]; then
    PERENUAL_RUNTIME='yes'
  fi
  echo \">> PERENUAL_API_KEY (GOL-2507): /etc/grove/.env = \$PERENUAL_ENV_STATE, deployed compose passthrough = \$PERENUAL_COMPOSE, odoo process env = \$PERENUAL_RUNTIME\"

  # Pending only when a converge was actually requested. Any of the three
  # points being wrong means the enrich cron still no-ops, so all three gate.
  PERENUAL_PENDING='no'
  if [ \"\$PERENUAL_CONVERGE\" = '1' ]; then
    if [ \"\$PERENUAL_ENV_VALUE\" != \"\$PERENUAL_WANT\" ] \\
       || [ \"\$PERENUAL_ENV_COUNT\" != '1' ] \\
       || [ \"\$PERENUAL_COMPOSE\" != 'yes' ] \\
       || [ \"\$PERENUAL_RUNTIME\" != 'yes' ]; then
      PERENUAL_PENDING='yes'
    fi
  fi
  if [ \"\$PERENUAL_PENDING\" = 'yes' ]; then
    echo '   -> converge PENDING: will write the .env line, add the compose passthrough if'
    echo '      missing, and RECREATE odoo (a plain restart keeps the old container env).'
  elif [ \"\$PERENUAL_CONVERGE\" = '1' ]; then
    echo '   -> already converged; nothing to do for Perenual.'
  fi

  # --- pre-flight 8: GROVE_STRIPE_TAX_{TENANT} activation state (GOL-2568) --
  # Reported for EVERY tenant on EVERY run, converge requested or not, so a
  # read-only pre-flight always answers 'which tenants are on Stripe Tax right
  # now?'. Unlike the Perenual key the VALUE is printed -- it is a cutover
  # flag, not a secret, and '1' vs '<empty>' IS the answer.
  STRIPE_TAX_PENDING='no'
  STRIPE_TAX_PENDING_LIST=''
  for T in \$STRIPE_TAX_TENANTS; do
    K=\"GROVE_STRIPE_TAX_\$T\"
    # \`grep -c\` exits 1 on zero matches and this payload runs under
    # \`set -e\`, so the \`|| true\` is load-bearing, not decoration.
    ST_COUNT=\"\$(grep -c \"^\$K=\" '${DEPLOY_DIR}/.env' || true)\"
    ST_VALUE=\"\$(sed -n \"s/^\$K=//p\" '${DEPLOY_DIR}/.env' | tail -1 | tr -d '\r')\"
    ST_COMPOSE='no'
    if grep -Eq \"^[[:space:]]*\$K:\" '${DEPLOY_DIR}/docker-compose.yml' 2>/dev/null; then
      ST_COMPOSE='yes'
    fi
    # The process env is the ONLY thing _stripe_tax_enabled reads. Files
    # converged + process not is the state that looks live and still charges
    # Odoo tax -- exactly the state this pre-flight exists to expose.
    ST_RUNTIME=\"\$(dc exec -T odoo printenv \"\$K\" 2>/dev/null | tr -d '\r\n' || true)\"
    # Report the EFFECT, not just the string: grove_headless lower-cases and
    # strips before matching, so 'On' is ON and 'ture' is silently off.
    ST_LC=\"\$(printf '%s' \"\$ST_RUNTIME\" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')\"
    case \"\$ST_LC\" in
      1|true|yes|on) ST_EFFECT='STRIPE TAX' ;;
      *)             ST_EFFECT='odoo WV tax line (off)' ;;
    esac
    echo \">> \$K (GOL-2568): /etc/grove/.env = '\$ST_VALUE' (x\$ST_COUNT), deployed compose passthrough = \$ST_COMPOSE, odoo process env = '\$ST_RUNTIME' -> \$ST_EFFECT\"

    # Pending only for the tenants this run was actually asked to converge.
    ST_WANT=''
    for PAIR in \$STRIPE_TAX_WANTS; do
      if [ \"\${PAIR%%=*}\" = \"\$T\" ]; then
        ST_WANT=\"\${PAIR#*=}\"
      fi
    done
    if [ -n \"\$ST_WANT\" ]; then
      # All four points gate: a missing compose passthrough makes the .env
      # value unreachable (GOL-1772/GOL-1786), and a stale container makes it
      # invisible even when both files are right.
      if [ \"\$ST_VALUE\" != \"\$ST_WANT\" ] \\
         || [ \"\$ST_COUNT\" != '1' ] \\
         || [ \"\$ST_COMPOSE\" != 'yes' ] \\
         || [ \"\$ST_RUNTIME\" != \"\$ST_WANT\" ]; then
        STRIPE_TAX_PENDING='yes'
        STRIPE_TAX_PENDING_LIST=\"\$STRIPE_TAX_PENDING_LIST\${STRIPE_TAX_PENDING_LIST:+ }\$T=\$ST_WANT\"
        echo \"   -> converge PENDING for \$T -> '\$ST_WANT': will write the .env line, add the\"
        echo '      compose passthrough if missing, and RECREATE odoo.'
      else
        echo \"   -> already converged at '\$ST_WANT'; nothing to do for \$T.\"
      fi
    fi
  done

  # --- pre-flight 9: PRINTIFY_* passthrough state (GOL-3316) ---------------
  # Reported for all four keys on EVERY run. The three secrets are reported as
  # set/empty/unset plus a char count -- never the value; PRINTIFY_DRY_RUN is a
  # flag and its value IS the answer ('1' = orders never sent to production,
  # empty = live). The process-env column is present/absent by printenv's exit
  # code: an unlisted compose key is ABSENT, a listed-but-empty one is PRESENT
  # -- and present is the whole point, because it means a value Josh writes to
  # .env reaches grove_headless on the next recreate with no compose edit.
  PRINTIFY_PENDING='no'
  for K in \$PRINTIFY_KEYS; do
    PF_COUNT=\"\$(grep -c \"^\$K=\" '${DEPLOY_DIR}/.env' || true)\"
    PF_VALUE=\"\$(sed -n \"s/^\$K=//p\" '${DEPLOY_DIR}/.env' | tail -1 | tr -d '\r')\"
    PF_COMPOSE='no'
    if grep -Eq \"^[[:space:]]*\$K:\" '${DEPLOY_DIR}/docker-compose.yml' 2>/dev/null; then
      PF_COMPOSE='yes'
    fi
    if [ -n \"\$PF_VALUE\" ]; then
      PF_ENV_STATE='set'
    elif [ \"\$PF_COUNT\" != '0' ]; then
      PF_ENV_STATE='empty'
    else
      PF_ENV_STATE='unset'
    fi
    PF_RUNTIME='absent'
    if dc exec -T odoo printenv \"\$K\" >/dev/null 2>&1; then
      PF_RUNTIME='present'
    fi
    case \"\$K\" in
      PRINTIFY_DRY_RUN)
        echo \">> \$K (GOL-3316): /etc/grove/.env = '\$PF_VALUE' (x\$PF_COUNT), deployed compose passthrough = \$PF_COMPOSE, odoo process env = \$PF_RUNTIME\" ;;
      *)
        echo \">> \$K (GOL-3316): /etc/grove/.env = \$PF_ENV_STATE (\${#PF_VALUE} chars, x\$PF_COUNT), deployed compose passthrough = \$PF_COMPOSE, odoo process env = \$PF_RUNTIME\" ;;
    esac
    if [ \"\$PRINTIFY_CONVERGE\" = '1' ]; then
      if [ \"\$PF_COUNT\" = '0' ] || [ \"\$PF_COMPOSE\" != 'yes' ] || [ \"\$PF_RUNTIME\" != 'present' ]; then
        PRINTIFY_PENDING='yes'
        echo \"   -> passthrough PENDING for \$K: will add an EMPTY .env line if missing (an\"
        echo '      existing line is never touched), add the compose passthrough if missing,'
        echo '      and RECREATE odoo.'
      else
        echo \"   -> passthrough already in place for \$K; nothing to do.\"
      fi
    fi
  done

  # The NO-OP shortcut must account for the converge too: a droplet already on
  # TARGET but still missing the key would otherwise exit 0 here and silently
  # skip the activation this run was asked to do.
  if [ \"\$CURRENT\" = \"\$TARGET\" ] && [ \"\$SYNCED\" = \"\$TARGET\" ] && [ \"\$LAST\" = \"\$TARGET\" ] \\
     && [ \"\$PERENUAL_PENDING\" = 'no' ] \\
     && [ \"\$STRIPE_TAX_PENDING\" = 'no' ] \\
     && [ \"\$PRINTIFY_PENDING\" = 'no' ]; then
    echo
    echo \">> NO-OP: env pin, git-sync checkout and upgrade marker are all already \$TARGET.\"
    echo '>> Nothing to promote. (Re-running is safe; this is the idempotent path.)'
    exit 0
  fi

  if [ \"\$MODE\" != 'promote' ]; then
    echo
    echo '>> Pre-flight only -- stopping here, nothing written.'
    echo \">> Would set CUSTOM_MODULES_REF \${CURRENT:-<unset>} -> \$TARGET, resync, and restart odoo.\"
    if [ \"\$PERENUAL_PENDING\" = 'yes' ]; then
      echo '>> Would also converge PERENUAL_API_KEY into /etc/grove/.env + the deployed compose'
      echo '   and recreate odoo instead of restarting it (GOL-2507).'
    fi
    if [ \"\$STRIPE_TAX_PENDING\" = 'yes' ]; then
      echo \">> Would also converge Stripe Tax flags \$STRIPE_TAX_PENDING_LIST into /etc/grove/.env +\"
      echo '   the deployed compose and recreate odoo instead of restarting it (GOL-2568).'
      echo '   *** MONEY PATH: this changes what customers are charged. ***'
    fi
    echo '>> Re-run with CONFIRM=PROMOTE to execute.'
    exit 0
  fi

  ###########################################################################
  # PROMOTE
  ###########################################################################
  echo
  STAMP=\"\$(date -u +%Y%m%dT%H%M%SZ)\"
  BACKUP=\"${DEPLOY_DIR}/.env.bak.\$STAMP\"
  echo \">> backing up ${DEPLOY_DIR}/.env -> \$BACKUP (rollback source)\"
  cp -p '${DEPLOY_DIR}/.env' \"\$BACKUP\"

  # Idempotent upsert: rewrite the line if present, append it if not. Never
  # duplicate the key -- compose reads the LAST occurrence, so a duplicate is a
  # silent split-brain between what the file appears to say and what runs.
  if grep -q '^CUSTOM_MODULES_REF=' '${DEPLOY_DIR}/.env'; then
    sed -i \"s|^CUSTOM_MODULES_REF=.*|CUSTOM_MODULES_REF=\$TARGET|\" '${DEPLOY_DIR}/.env'
  else
    printf 'CUSTOM_MODULES_REF=%s\n' \"\$TARGET\" >> '${DEPLOY_DIR}/.env'
  fi
  WROTE=\"\$(sed -n 's/^CUSTOM_MODULES_REF=//p' '${DEPLOY_DIR}/.env' | tail -1 | tr -d '\r')\"
  [ \"\$WROTE\" = \"\$TARGET\" ] || { echo \"ERROR: .env upsert did not take (reads \$WROTE)\" >&2; exit 5; }
  [ \"\$(grep -c '^CUSTOM_MODULES_REF=' '${DEPLOY_DIR}/.env')\" = '1' ] \
    || { echo 'ERROR: duplicate CUSTOM_MODULES_REF lines in .env -- refusing to continue' >&2; exit 5; }
  echo \">> CUSTOM_MODULES_REF set to \$TARGET\"

  # GITSYNC_REF is resolved from the env file at CONTAINER CREATE time, not
  # read live -- a bare \`restart\` would keep the OLD ref. Force-recreate the
  # sidecar only (--no-deps keeps odoo untouched until the code is actually on
  # disk, so odoo never restarts against a half-synced worktree).
  echo '>> recreating custom-modules-sync so the new GITSYNC_REF takes effect'
  dc up -d --force-recreate --no-deps custom-modules-sync

  echo \">> waiting up to ${SYNC_TIMEOUT}s for git-sync to check out \$TARGET\"
  deadline=\$(( \$(date +%s) + ${SYNC_TIMEOUT} ))
  got=''
  while [ \"\$(date +%s)\" -lt \"\$deadline\" ]; do
    got=\"\$(dc exec -T custom-modules-sync git -C /workspace/current rev-parse HEAD 2>/dev/null | tr -d '\r\n' || true)\"
    [ \"\$got\" = \"\$TARGET\" ] && break
    sleep ${POLL_INTERVAL}
  done
  if [ \"\$got\" != \"\$TARGET\" ]; then
    echo \"ERROR: git-sync is on '\${got:-<unresolved>}', not \$TARGET, after ${SYNC_TIMEOUT}s.\" >&2
    echo '       Odoo was NOT restarted, so prod is still serving the previous code.' >&2
    echo \"       Roll back the env file with:  cp -p \$BACKUP ${DEPLOY_DIR}/.env && docker compose --env-file ${DEPLOY_DIR}/.env up -d --force-recreate --no-deps custom-modules-sync\" >&2
    exit 6
  fi
  echo \">> git-sync checkout confirmed at \$TARGET\"

  ###########################################################################
  # OPTIONAL ENV CONVERGE (GOL-2507, generalised by GOL-2822) -- runs BEFORE
  # the odoo start so the one restart below both migrates the code and
  # activates the keys. Ordered after git-sync so a converge can never leave
  # prod on half-synced code.
  ###########################################################################
  RECREATE_ODOO='no'

  # Shared compose patcher. A key that grove_headless reads from os.environ has
  # to be listed in the odoo service's \`environment:\` block or the value in
  # --env-file never reaches the process (GOL-1772/GOL-1786: an unlisted key
  # made the Shippo env-file upsert inject nothing). Anchored on
  # AUTO_UPGRADE_MODULES, which pre-flight 4 has already proven is present in
  # that block. Only the \${...} interpolation is written here -- a VALUE never
  # touches this file, so the patcher is safe for secrets and flags alike.
  #
  # ONE backup per run, taken lazily on the first real edit: restoring it undoes
  # every key this run added, which is the fail-safe we want (all-or-nothing
  # beats a compose the daemon half-accepted).
  COMPOSE_BACKUP=''
  cat > /tmp/grove-compose-env-key.py <<'PY'
import re
import sys

path, key = sys.argv[1], sys.argv[2]
lines = open(path).readlines()
if any(re.match(r'^\s*' + re.escape(key) + r':', line) for line in lines):
    print('COMPOSE|already-present|' + key)
    raise SystemExit(0)
for i, line in enumerate(lines):
    m = re.match(r'^(\s*)AUTO_UPGRADE_MODULES:', line)
    if m:
        lines.insert(i + 1, m.group(1) + key + ': \${' + key + ':-}\n')
        open(path, 'w').writelines(lines)
        print('COMPOSE|inserted-after-AUTO_UPGRADE_MODULES|' + key)
        raise SystemExit(0)
print('COMPOSE|no-anchor: AUTO_UPGRADE_MODULES not found', file=sys.stderr)
raise SystemExit(1)
PY

  ensure_compose_key() {
    _key=\"\$1\"
    if grep -Eq \"^[[:space:]]*\$_key:\" '${DEPLOY_DIR}/docker-compose.yml' 2>/dev/null; then
      echo \"   compose passthrough for \$_key already present\"
      return 0
    fi
    if [ -z \"\$COMPOSE_BACKUP\" ]; then
      COMPOSE_BACKUP=\"${DEPLOY_DIR}/docker-compose.yml.bak.\$STAMP\"
      cp -p '${DEPLOY_DIR}/docker-compose.yml' \"\$COMPOSE_BACKUP\"
    fi
    if ! python3 /tmp/grove-compose-env-key.py '${DEPLOY_DIR}/docker-compose.yml' \"\$_key\"; then
      cp -p \"\$COMPOSE_BACKUP\" '${DEPLOY_DIR}/docker-compose.yml'
      echo \"ERROR: could not add the \$_key compose passthrough; compose restored from backup.\" >&2
      exit 10
    fi
    # Fail closed on a compose the daemon can no longer parse -- restoring here
    # is the difference between a bad edit and an outage.
    if ! dc config -q >/dev/null 2>&1; then
      cp -p \"\$COMPOSE_BACKUP\" '${DEPLOY_DIR}/docker-compose.yml'
      echo 'ERROR: edited docker-compose.yml failed \`docker compose config\`; restored from' >&2
      echo \"       \$COMPOSE_BACKUP. Nothing was recreated.\" >&2
      exit 10
    fi
    echo \"   compose passthrough for \$_key added (backup: \$COMPOSE_BACKUP)\"
  }
  if [ \"\$PERENUAL_PENDING\" = 'yes' ]; then
    echo '>> converging PERENUAL_API_KEY (GOL-2507)'

    # Point 1 -- /etc/grove/.env. Delete-then-append so a pre-existing EMPTY
    # line (what cloud-init renders before the key is vaulted) or an accidental
    # duplicate collapses to exactly one. printf is a shell builtin, so the
    # value never appears in the droplet's process list. .env is already backed
    # up to \$BACKUP above; that backup is the rollback source for this too.
    sed -i '/^PERENUAL_API_KEY=/d' '${DEPLOY_DIR}/.env'
    printf 'PERENUAL_API_KEY=%s\n' \"\$PERENUAL_WANT\" >> '${DEPLOY_DIR}/.env'
    [ \"\$(grep -c '^PERENUAL_API_KEY=' '${DEPLOY_DIR}/.env')\" = '1' ] \\
      || { echo 'ERROR: duplicate PERENUAL_API_KEY lines in .env -- refusing to continue' >&2; exit 5; }
    [ \"\$(sed -n 's/^PERENUAL_API_KEY=//p' '${DEPLOY_DIR}/.env' | tail -1 | tr -d '\r')\" = \"\$PERENUAL_WANT\" ] \\
      || { echo 'ERROR: PERENUAL_API_KEY upsert did not take (value not echoed)' >&2; exit 5; }
    echo '   /etc/grove/.env line written (value not echoed)'

    # Point 2 -- the deployed compose passthrough. Without it the var stops at
    # odoorc.sh and never reaches os.environ. See ensure_compose_key above.
    ensure_compose_key PERENUAL_API_KEY

    # A \`restart\` reuses the EXISTING container, whose env was fixed at create
    # time -- the whole converge would be invisible to the process. Recreate.
    RECREATE_ODOO='yes'
  fi

  if [ \"\$STRIPE_TAX_PENDING\" = 'yes' ]; then
    echo \">> converging Stripe Tax cutover flags (GOL-2568): \$STRIPE_TAX_PENDING_LIST\"
    echo '   *** MONEY PATH: this changes what customers are charged. ***'
    for PAIR in \$STRIPE_TAX_PENDING_LIST; do
      T=\"\${PAIR%%=*}\"
      W=\"\${PAIR#*=}\"
      K=\"GROVE_STRIPE_TAX_\$T\"
      # Delete-then-append so the EMPTY line cloud-init renders for an
      # un-flipped tenant (GROVE_STRIPE_TAX_NURSERY=) collapses to exactly one
      # line rather than gaining a second. compose reads the LAST occurrence,
      # so a duplicate is a silent split-brain between what the file appears to
      # say and what the checkout actually charges. .env is already backed up to
      # \$BACKUP above; that backup is the rollback source for this too.
      sed -i \"/^\$K=/d\" '${DEPLOY_DIR}/.env'
      printf '%s=%s\n' \"\$K\" \"\$W\" >> '${DEPLOY_DIR}/.env'
      [ \"\$(grep -c \"^\$K=\" '${DEPLOY_DIR}/.env')\" = '1' ] \\
        || { echo \"ERROR: duplicate \$K lines in .env -- refusing to continue\" >&2; exit 5; }
      [ \"\$(sed -n \"s/^\$K=//p\" '${DEPLOY_DIR}/.env' | tail -1 | tr -d '\r')\" = \"\$W\" ] \\
        || { echo \"ERROR: \$K upsert did not take\" >&2; exit 5; }
      echo \"   /etc/grove/.env: \$K=\$W\"
      ensure_compose_key \"\$K\"
    done
    RECREATE_ODOO='yes'
  fi

  if [ \"\$PRINTIFY_PENDING\" = 'yes' ]; then
    echo '>> landing the Printify env passthrough (GOL-3316)'
    for K in \$PRINTIFY_KEYS; do
      # Point 1 -- /etc/grove/.env. APPEND an empty line only when the key has
      # no line at all; an existing line (Josh's value, or cloud-init's empty
      # render) is left byte-for-byte alone. The values are Josh's to set --
      # this script carries no Printify secret on any channel. .env is already
      # backed up to \$BACKUP above; that backup is the rollback source.
      if [ \"\$(grep -c \"^\$K=\" '${DEPLOY_DIR}/.env' || true)\" = '0' ]; then
        printf '%s=\n' \"\$K\" >> '${DEPLOY_DIR}/.env'
        echo \"   /etc/grove/.env: \$K= (empty line added; set the value by hand)\"
      else
        echo \"   /etc/grove/.env: \$K line already present (left untouched)\"
      fi
      # Point 2 -- the deployed compose passthrough. Without it the var stops at
      # odoorc.sh and never reaches os.environ. See ensure_compose_key above.
      ensure_compose_key \"\$K\"
    done
    # A restart keeps the old container env; only a recreate re-reads compose.
    RECREATE_ODOO='yes'
  fi

  # The blocking upgrade runs in the entrypoint on boot: the revision advanced,
  # so it fires --init=base,<mods> --update=<mods> --stop-after-init BEFORE the
  # server starts, and writes the marker only on success (a failed migration
  # aborts boot and retries -- it never serves a half-migrated DB).
  if [ \"\$RECREATE_ODOO\" = 'yes' ]; then
    echo '>> recreating odoo (env converged; entrypoint runs the blocking GOL-1009 upgrade pass)'
    dc up -d --force-recreate --no-deps odoo
  else
    echo '>> restarting odoo (entrypoint runs the blocking GOL-1009 upgrade pass)'
    dc restart odoo
  fi

  echo \">> waiting up to ${UPGRADE_TIMEOUT}s for the upgrade marker to reach \$TARGET\"
  deadline=\$(( \$(date +%s) + ${UPGRADE_TIMEOUT} ))
  while [ \"\$(date +%s)\" -lt \"\$deadline\" ]; do
    LAST=\"\$(cat '${MARKER}' 2>/dev/null | tr -d '\r\n' || true)\"
    [ \"\$LAST\" = \"\$TARGET\" ] && break
    sleep ${POLL_INTERVAL}
  done
  if [ \"\$LAST\" != \"\$TARGET\" ]; then
    echo \"ERROR: upgrade marker is '\${LAST:-<none>}', not \$TARGET, after ${UPGRADE_TIMEOUT}s.\" >&2
    echo '       The migration did not complete. Odoo logs (last 120 lines):' >&2
    dc logs --tail=120 odoo >&2 || true
    echo \"       Rollback: cp -p \$BACKUP ${DEPLOY_DIR}/.env && docker compose --env-file ${DEPLOY_DIR}/.env up -d --force-recreate --no-deps custom-modules-sync && docker compose --env-file ${DEPLOY_DIR}/.env restart odoo\" >&2
    exit 7
  fi
  echo \">> upgrade marker recorded \$TARGET -- migrations ran\"

  # The converge is only real if the var reached the PROCESS. Checked against
  # the value we sent, but never printed: a mismatch here means compose
  # interpolated something else (stale container, second env file).
  if [ \"\$PERENUAL_CONVERGE\" = '1' ]; then
    echo
    echo '>> verifying PERENUAL_API_KEY reached the odoo process (GOL-2507)'
    GOT=\"\$(dc exec -T odoo printenv PERENUAL_API_KEY 2>/dev/null | tr -d '\r\n' || true)\"
    if [ -z \"\$GOT\" ]; then
      echo 'ERROR: odoo has no PERENUAL_API_KEY in its process env after the recreate.' >&2
      echo '       The enrich cron will keep no-opping and every Perenual job stays queued.' >&2
      echo '       The module promote itself SUCCEEDED -- this is the Perenual half only.' >&2
      echo \"       Check the odoo service environment: block in ${DEPLOY_DIR}/docker-compose.yml.\" >&2
      exit 10
    fi
    if [ \"\$GOT\" != \"\$PERENUAL_WANT\" ]; then
      echo 'ERROR: odoo has a DIFFERENT PERENUAL_API_KEY than the one supplied (values not' >&2
      echo '       echoed). Something else is interpolating it -- do not assume either is' >&2
      echo '       the vaulted key.' >&2
      exit 10
    fi
    echo \"   OK -- odoo process env carries the supplied key (\${#GOT} chars)\"
  fi

  # Same rule for the cutover flags, and for the same reason: files converged +
  # process not is the state that looks live and still charges Odoo tax. The
  # values ARE printed -- they are flags, not secrets, and on a money path the
  # promote log should record exactly what was activated.
  if [ \"\$STRIPE_TAX_CONVERGE\" = '1' ]; then
    echo
    echo '>> verifying the Stripe Tax flags reached the odoo process (GOL-2568)'
    ST_FAIL=0
    for PAIR in \$STRIPE_TAX_WANTS; do
      T=\"\${PAIR%%=*}\"
      W=\"\${PAIR#*=}\"
      K=\"GROVE_STRIPE_TAX_\$T\"
      GOT_ST=\"\$(dc exec -T odoo printenv \"\$K\" 2>/dev/null | tr -d '\r\n' || true)\"
      if [ \"\$GOT_ST\" != \"\$W\" ]; then
        echo \"ERROR: odoo process env has \$K='\$GOT_ST', not the requested '\$W'.\" >&2
        ST_FAIL=1
      else
        case \"\$W\" in
          1|true|yes|on) echo \"   OK -- \$K='\$W' : this tenant's checkout now hands sales tax to STRIPE TAX\" ;;
          *)             echo \"   OK -- \$K='\$W' : this tenant's checkout keeps Odoo's computed WV tax line\" ;;
        esac
      fi
    done
    if [ \"\$ST_FAIL\" != '0' ]; then
      echo '       The module promote itself SUCCEEDED -- this is the Stripe Tax half only.' >&2
      echo '       Until it is fixed, those tenants are on whatever the process env above says,' >&2
      echo '       NOT on what /etc/grove/.env claims. Do not announce the cutover.' >&2
      echo \"       Check the odoo service environment: block in ${DEPLOY_DIR}/docker-compose.yml.\" >&2
      exit 10
    fi
  fi

  # The passthrough is only real if each key is PRESENT in the process env.
  # Present-but-empty is the expected state before Josh sets the values;
  # ABSENT means the compose edit did not take and a value written to .env
  # would silently stop at odoorc.sh. Values are never printed -- three of the
  # four are secrets -- only presence and a char count.
  if [ \"\$PRINTIFY_CONVERGE\" = '1' ]; then
    echo
    echo '>> verifying the PRINTIFY_* passthrough reached the odoo process (GOL-3316)'
    PF_FAIL=0
    for K in \$PRINTIFY_KEYS; do
      if GOT_PF=\"\$(dc exec -T odoo printenv \"\$K\" 2>/dev/null | tr -d '\r\n')\"; then
        case \"\$K\" in
          PRINTIFY_DRY_RUN) echo \"   OK -- \$K='\$GOT_PF' in the odoo process env\" ;;
          *)                echo \"   OK -- \$K present in the odoo process env (\${#GOT_PF} chars, value not echoed)\" ;;
        esac
      else
        echo \"ERROR: odoo process env has no \$K after the recreate.\" >&2
        PF_FAIL=1
      fi
    done
    if [ \"\$PF_FAIL\" != '0' ]; then
      echo '       The module promote itself SUCCEEDED -- this is the Printify half only.' >&2
      echo '       Until it is fixed, any PRINTIFY_* value in /etc/grove/.env stops at odoorc.sh' >&2
      echo '       and never reaches grove_headless. Do not start the Printify sync.' >&2
      echo \"       Check the odoo service environment: block in ${DEPLOY_DIR}/docker-compose.yml.\" >&2
      exit 10
    fi
  fi

  ###########################################################################
  # THE MONEY GUARD -- see this file's header.
  ###########################################################################
  echo
  echo '>> money guard: WV 6% state sales tax bind coverage'
  LOGS=\"\$(dc logs --since=\"${UPGRADE_TIMEOUT}s\" odoo 2>/dev/null || true)\"

  case \",\$AUTO,\" in
    *,grove_headless,*) NEED_TAX=1 ;;
    *) NEED_TAX=0 ;;
  esac

  if [ \"\$NEED_TAX\" = '1' ]; then
    # Match the ASCII prefix only. The partial-bind WARNING contains an em dash,
    # and a mojibake'd log (GOL-1646) must not make this guard silently miss.
    BIND_LINE=\"\$(printf '%s\n' \"\$LOGS\" | grep -F 'WV 6% state sales tax bound for' | tail -1 || true)\"
    if [ -z \"\$BIND_LINE\" ]; then
      # NOT fatal on its own any more. The migration is skipped whenever the
      # recorded version already covers it (pre-flight 6), and the log window
      # can also simply have rolled past the line. Say which, then let the
      # database decide below.
      if [ \"\$TAX_MIG_PENDING\" = 'no' ]; then
        echo \"   no bind line -- EXPECTED: recorded version was \$RECORDED (>= ${TAX_MIGRATION}),\"
        echo '   so Odoo skipped the migration. Falling through to the direct DB check.'
      else
        echo '   WARNING: no bind line in the log window, and the pre-flight expected one' >&2
        echo \"   (recorded version was \${RECORDED:-<unreadable>}). Either the migration did not\" >&2
        echo '   run or the log rolled past it. The direct DB check below is now the ONLY' >&2
        echo '   evidence -- read its result carefully.' >&2
      fi
    else
      echo \"   \$BIND_LINE\"
      if printf '%s' \"\$BIND_LINE\" | grep -q 'bound for only '; then
        echo 'ERROR: PARTIAL TAX BIND. At least one company kept its previous default sale tax.' >&2
        echo '       setup_wv_sales_tax swallows per-company failures at WARNING and still exits 0,' >&2
        echo '       so the upgrade LOOKS successful. It is not. The WARNINGs above the line name' >&2
        echo '       the company that failed. STOP THE PROMOTE and fix before prod takes orders.' >&2
        printf '%s\n' \"\$LOGS\" | grep -F 'WV tax setup FAILED for company' >&2 || true
        exit 9
      fi
      BOUND=\"\$(printf '%s' \"\$BIND_LINE\" | sed -n 's/.*bound for \([0-9]*\) of \([0-9]*\) companies.*/\1/p')\"
      TOTAL=\"\$(printf '%s' \"\$BIND_LINE\" | sed -n 's/.*bound for \([0-9]*\) of \([0-9]*\) companies.*/\2/p')\"
      if [ -z \"\$BOUND\" ] || [ -z \"\$TOTAL\" ] || [ \"\$BOUND\" != \"\$TOTAL\" ]; then
        echo \"ERROR: could not confirm a full bind from: \$BIND_LINE\" >&2
        exit 9
      fi
      echo \"   log line OK -- bound for \$BOUND of \$TOTAL companies (full coverage)\"
    fi

    #########################################################################
    # THE AUTHORITATIVE CHECK -- read the binding out of the database.
    # This is the same read Josh ran by hand on QA on 2026-09-23 when the log
    # line was absent. It runs on EVERY promote, line or no line, because the
    # log line is only a proxy for what the tables actually say.
    #########################################################################
    echo
    echo '>> money guard: direct DB read of the live tax binding'
    cat > /tmp/grove-tax-verify.py <<'PY'
TAX_NAME = '${WV_TAX_NAME}'
TAX_AMOUNT = ${WV_TAX_AMOUNT}
SHIP_CODE = 'GROVE-SHIP'

bad = 0
companies = env['res.company'].sudo().search([])
for c in companies:
    tax = c.account_sale_tax_id
    ok = bool(tax) and tax.name == TAX_NAME and abs(tax.amount - TAX_AMOUNT) < 0.0001
    if not ok:
        bad += 1
    print('GROVETAX|company|' + str(c.id) + '|' + c.name + '|'
          + (tax.name if tax else '<none>') + '|'
          + (str(tax.amount) if tax else '') + '|'
          + ('OK' if ok else 'BAD'))

    ship = env['product.product'].sudo().with_company(c).search(
        [('default_code', '=', SHIP_CODE), ('company_id', 'in', [c.id, False])],
        limit=1,
    )
    if not ship:
        # Created lazily at first checkout -- absent is not a defect.
        print('GROVETAX|ship|' + str(c.id) + '|' + c.name + '|<absent>||SKIP')
        continue
    names = sorted(ship.taxes_id.mapped('name'))
    sok = names == [TAX_NAME]
    if not sok:
        bad += 1
    print('GROVETAX|ship|' + str(c.id) + '|' + c.name + '|'
          + (','.join(names) if names else '<none>') + '||'
          + ('OK' if sok else 'BAD'))

print('GROVETAXSUM|' + str(bad) + '|' + str(len(companies)))
PY
    TAXOUT=\"\$(odoo_py < /tmp/grove-tax-verify.py 2>/dev/null | grep '^GROVETAX' || true)\"
    printf '%s\n' \"\$TAXOUT\" | grep '^GROVETAX|' | sed 's/^GROVETAX|/   /' || true

    SUM=\"\$(printf '%s\n' \"\$TAXOUT\" | grep '^GROVETAXSUM|' | tail -1 || true)\"
    if [ -z \"\$SUM\" ]; then
      echo 'ERROR: could not read the tax binding out of the database -- the odoo shell probe' >&2
      echo '       returned nothing. The upgrade itself completed, but the ONE thing that' >&2
      echo '       decides whether prod charges the right tax is now UNVERIFIED.' >&2
      echo '       Do not take orders until you have run, on the droplet:' >&2
      echo \"         docker compose --env-file ${DEPLOY_DIR}/.env exec -T odoo odoo shell -d \\\"\\\$DB_NAME\\\" --no-http < /tmp/grove-tax-verify.py\" >&2
      exit 8
    fi
    TAXBAD=\"\$(printf '%s' \"\$SUM\" | cut -d'|' -f2)\"
    TAXCOS=\"\$(printf '%s' \"\$SUM\" | cut -d'|' -f3)\"
    if [ \"\$TAXBAD\" != '0' ]; then
      echo \"ERROR: VERIFIED WRONG TAX BINDING -- \$TAXBAD check(s) BAD across \$TAXCOS companies.\" >&2
      echo '       The rows marked BAD above are live: every order those companies take is' >&2
      echo '       mis-charged. STOP THE PROMOTE and fix before prod takes orders.' >&2
      exit 9
    fi
    echo \"   OK -- all \$TAXCOS companies verified on '${WV_TAX_NAME}', GROVE-SHIP included\"
  else
    echo \"   skipped: grove_headless is not in AUTO_UPGRADE_MODULES (\$AUTO)\"
  fi

  echo
  echo '>> post-upgrade manifest versions'
  for mod in \$(printf '%s' \"\$AUTO\" | tr ',' ' '); do
    ver=\"\$(dc exec -T odoo grep -m1 version \"/workspace/current/\$mod/__manifest__.py\" 2>/dev/null | cut -d: -f2 | tr -cd '0-9.' || true)\"
    echo \"   \$mod: \${ver:-<unreadable>}\"
  done

  echo
  echo \">> PROMOTED: prod modules are live at \$TARGET.\"
  echo \">> env backup kept at \$BACKUP\"
  echo '>> Rollback (if needed):'
  echo \"     cp -p \$BACKUP ${DEPLOY_DIR}/.env\"
  echo \"     docker compose --env-file ${DEPLOY_DIR}/.env up -d --force-recreate --no-deps custom-modules-sync\"
  echo \"     rm -f ${MARKER} && docker compose --env-file ${DEPLOY_DIR}/.env restart odoo\"
  echo '   (clearing the marker forces the entrypoint to re-upgrade on the rolled-back code;'
  echo '    Odoo does not down-migrate, so treat a rollback as an incident, not a routine undo.)'
"

if [ "${MODE}" = "promote" ]; then
  cat <<EOF

== next steps (do NOT skip) ==
1. Verify installed_version from outside the box (docs/RUNBOOK-module-upgrade.md
   "Verify"): grove_headless should report the manifest version printed above.
2. Converge committed Terraform onto the now-live pin -- a catch-up PR, opened
   AFTER the live bump so it converges onto what prod IS serving (authoring it
   early recreates the #666/#667 competing-reconcile mess):
       gh workflow run reconcile-modules-pin.yml \\
         --repo Goldberry-Playground/odoocker-goldberrygrove \\
         -f modules_sha=${TARGET_REF} \\
         -f note='Train release promote (Leg B)'
   infra/terraform/environments/production/** is a protected-paths-guard glob:
   the PR needs SHA-bound human review. Merge != deploy -- prod is ALREADY on
   this SHA; the PR only stops the next rebuild rolling prod backward.
EOF
  if [ "${PERENUAL_CONVERGE}" = "1" ]; then
    cat <<'EOF'
3. Perenual (GOL-2507) is now live on prod. Confirm it drains rather than
   assuming it: press "Fetch facts" on a plant product, then check that the
   grove.enrich.job row reaches `done` and that
   ir.config_parameter `grove_headless.perenual_calls.<UTC-today>` increments.
   Prod's daily budget stays 80 (`grove_headless.perenual_daily_budget`); QA
   holds the other 20 of the shared vendor quota.
EOF
  fi
  if [ "${STRIPE_TAX_CONVERGE}" = "1" ]; then
    cat <<EOF
4. Stripe Tax (GOL-2568) is now live on prod as: ${STRIPE_TAX_WANTS}. The
   process-env check above proves the FLAG reached Odoo; it does not prove the
   MONEY. Place one real test order per address class (a WV and a non-WV
   ship-to) and confirm sale.order.grove_stripe_tax_amount /
   grove_stripe_tax_jurisdictions are written back by the
   checkout.session.completed webhook, and that the charged total matches what
   Stripe computed.
   ROLLBACK is this same script, no code change and no data migration:
       GROVE_STRIPE_TAX_<TENANT>=0 TARGET_REF=${TARGET_REF} CONFIRM=PROMOTE \\
         scripts/prod-modules-promote.sh
   In-flight Stripe sessions settle normally; new sessions go back to Odoo's
   computed WV tax line.
EOF
  fi
fi
