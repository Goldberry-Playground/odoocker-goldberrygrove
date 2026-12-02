#!/usr/bin/env bash
###############################################################################
# obs-maintenance-window.sh -- mute Grove WARNING alerts for a deploy window.
#
# WHY: every prod Odoo restart (a modules promote's `-u` pass, an image apply)
# makes the synthetic journeys and the /products RED rule slow for a few
# minutes, so `synthetic-latency-warning` and `odoo-products-latency-warning`
# land in Discord ~3-5 minutes after EVERY promote (2026-12-02: the 13:53Z
# upgrade paged both at 14:01Z). A warning that always fires on promote day
# trains everyone to ignore the channel -- the alert-fatigue failure this repo
# keeps writing down (see RUNBOOK-firewall-census-GOL-2572.md).
#
# WHAT: opens a Keep maintenance window (Keep 0.54.1 `POST /maintenance`) that
# matches `severity in ["warning"]` from NOW for N minutes, with suppress=false.
# Keep checks windows in process_event BEFORE any workflow runs, and a match
# with suppress=false DROPS the event -- so route-warning-to-discord never
# fires. Each dropped alert still gets a Keep audit row ("Alert in maintenance
# due to rule ..."), so nothing is lost silently.
#
# CRITICALS STILL PAGE. The CEL is warnings-only on purpose: if a promote
# actually takes prod down, the critical rules (uptime, error-rate) must reach
# the operator, maintenance window or not.
#
# FAIL-OPEN. Muting is a courtesy, never a gate: any failure (no token, Keep
# unreachable, non-2xx) prints a WARNING and exits 0, so a promote is never
# blocked by its alert plumbing. Set OBS_MUTE_STRICT=1 to make failures exit 1.
#
# ACCESS: Keep's API is published on grove-obs :8080, firewalled to the admin
# IP (grove-obs-fw) -- the same operator machine that runs the promote. GitHub
# runners can NOT reach it, so this is not wired into promote-storefronts.yml.
#
# Usage:
#   scripts/obs-maintenance-window.sh <minutes> <reason>
#   scripts/obs-maintenance-window.sh 30 "modules promote 1a2b3c4"
#
# Env:
#   KEEP_API_URL        Keep API base (default: grove-obs public IP :8080)
#   KEEP_WEBHOOK_TOKEN  Keep X-API-KEY. Unset => read from 1Password
#                       (Grove Infra/obs_keep_webhook_token) with a timeout.
#   OBS_MUTE_STRICT=1   exit 1 instead of 0 when the window cannot be opened.
#
# Prints `window_id=<n> until=<UTC>` on success. To end a window early:
#   curl -X DELETE -H "X-API-KEY: ..." "$KEEP_API_URL/maintenance/<n>"
###############################################################################
set -euo pipefail

KEEP_API_URL="${KEEP_API_URL:-http://159.65.46.198:8080}"
KEEP_TOKEN_OP_REF="${KEEP_TOKEN_OP_REF:-op://Goldberry Grove - Admin/Grove Infra/obs_keep_webhook_token}"
OBS_MUTE_STRICT="${OBS_MUTE_STRICT:-}"
# Longest window we will open. A typo'd 300 would mute warnings for five hours.
MAX_MINUTES=120

fail() {
  echo "WARNING: alert mute NOT opened: $*" >&2
  echo "         deploy warnings (synthetic/products latency) may page Discord." >&2
  if [ "${OBS_MUTE_STRICT}" = "1" ]; then
    exit 1
  fi
  exit 0
}

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <minutes> <reason>" >&2
  exit 2
fi
MINUTES="$1"
REASON="$2"

case "${MINUTES}" in
  ''|*[!0-9]*) echo "ERROR: minutes must be a positive integer (got: ${MINUTES})" >&2; exit 2 ;;
esac
if [ "${MINUTES}" -lt 1 ] || [ "${MINUTES}" -gt "${MAX_MINUTES}" ]; then
  echo "ERROR: minutes must be 1..${MAX_MINUTES} (got: ${MINUTES})" >&2
  exit 2
fi

# The reason lands inside a JSON string we build by hand: keep it to a closed,
# JSON-safe character set rather than escaping arbitrary input.
REASON="$(printf '%s' "${REASON}" | tr -cd 'A-Za-z0-9 ._:/#-' | cut -c1-80)"
[ -n "${REASON}" ] || REASON="deploy"

TOKEN="${KEEP_WEBHOOK_TOKEN:-}"
if [ -z "${TOKEN}" ]; then
  if command -v op >/dev/null 2>&1; then
    # `op read` can hang in a non-interactive shell and can return EMPTY with
    # exit 0; bound it and treat empty as failure.
    TOKEN="$(timeout 30 op read "${KEEP_TOKEN_OP_REF}" 2>/dev/null || true)"
  fi
fi
[ -n "${TOKEN}" ] || fail "no Keep API key (set KEEP_WEBHOOK_TOKEN or unlock 1Password)"

START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
# CEL MUST be `severity in ["warning"]`, NOT `severity == "warning"`. Keep
# 0.54.1's preprocess_cel_expression rewrites `severity <op> "<level>"` to the
# numeric order (`severity == 3`) but evaluate_cel feeds the alert's severity as
# the STRING "warning", so the == form raises a CEL type error that Keep logs
# and treats as NO MATCH: a window that mutes nothing. The rewrite regex needs
# `field <op> "literal"`, so `in [...]` escapes it. Verified 2026-12-02 against
# Keep's own MaintenanceWindowsBl.evaluate_cel on grove-obs.
BODY="$(printf '{"name":"deploy mute: %s","description":"Opened by scripts/obs-maintenance-window.sh. Warnings only; criticals still page.","cel_query":"severity in [\\"warning\\"]","start_time":"%s","duration_seconds":%d,"suppress":false,"enabled":true}' \
  "${REASON}" "${START}" "$((MINUTES * 60))")"

# The key travels in a header file (process substitution), never in argv, so
# it is not visible in `ps` while curl runs.
RESP_FILE="$(mktemp)"
trap 'rm -f "${RESP_FILE}"' EXIT
CODE="$(curl -sS -o "${RESP_FILE}" -w '%{http_code}' --max-time 15 \
  -X POST "${KEEP_API_URL%/}/maintenance" \
  -H 'Content-Type: application/json' \
  -H @<(printf 'X-API-KEY: %s\n' "${TOKEN}") \
  --data "${BODY}" 2>/dev/null)" || CODE="000"

case "${CODE}" in
  2??) ;;
  000) fail "Keep unreachable at ${KEEP_API_URL} (off the admin IP? grove-obs-fw :8080)" ;;
  *)   fail "Keep returned HTTP ${CODE}" ;;
esac

ID="$(sed -n 's/.*"id"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "${RESP_FILE}" | head -1)"
UNTIL="$(sed -n 's/.*"end_time"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${RESP_FILE}" | head -1)"
[ -n "${ID}" ] || fail "Keep answered ${CODE} but returned no window id"

echo "window_id=${ID} until=${UNTIL:-?}Z (warnings muted ${MINUTES}m: ${REASON}; criticals still page)"
