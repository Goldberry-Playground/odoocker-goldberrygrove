#!/usr/bin/env bash
# prod-order-cards-apply.sh -- land the interactive order-card env on the LIVE
# prod Odoo droplet (GOL-1980 operator Mark-Shipped button; infra half GOL-4309).
#
# grove_headless POSTs each new order to <DISCORD_BRIDGE_BASE_URL>/orders/alert
# with X-Order-Alert-Secret, and the bridge bot posts the card with the Mark
# shipped / hold / move buttons. Both keys empty => Odoo keeps the plain
# DISCORD_ORDERS_WEBHOOK_URL ping, so this script is the activation switch.
#
# WHY A HUMAN RUNS THIS: the auto-mode classifier blocks agent SSH writes to
# prod, and prod's /etc/grove/{.env,docker-compose.yml} come from cloud-init
# user_data that Terraform ignores (ignore_changes). Same shape as
# scripts/prod-discord-events-apply.sh: idempotent, verified at the process
# level, reversible. No module change -- grove_headless already carries the
# sender (gom#223 / #408), so there is no promote ordering to respect.
#
# What it converges on the droplet:
#   1. /etc/grove/.env      ORDER_ALERT_SECRET= and DISCORD_BRIDGE_BASE_URL= lines
#   2. docker-compose.yml   odoo `environment:` passthrough for both keys (an
#                           unlisted key in .env NEVER reaches the process)
# then recreates odoo (a plain `restart` keeps the OLD container env) and proves
# both keys MATCH in the odoo process env.
#
# Usage, from your laptop (values come from 1Password, never from argv):
#
#   # read-only report, exit 0 = converged, 2 = something pending
#   op run --env-file=scripts/prod-order-cards.env.op -- scripts/prod-order-cards-apply.sh
#
#   # activation (AFTER the bridge app carries the same ORDER_ALERT_SECRET,
#   # otherwise every card POST is rejected and Odoo falls back to the plain ping)
#   op run --env-file=scripts/prod-order-cards.env.op -- scripts/prod-order-cards-apply.sh --apply
#
# The recreate drops in-flight web requests for a few seconds; run it outside
# a checkout burst. Values travel to the droplet on STDIN (never argv) and are
# never echoed -- only character counts are printed.
#
# Rollback: the script backs up both files with a UTC stamp before writing and
# prints the exact `cp` + recreate to undo the run. Rolling back (or emptying
# either key) just returns Odoo to the plain webhook ping.
#
# Exit codes: 0 converged / applied+verified; 2 check mode, something pending;
# 3 local validation failure; 10 remote edit or verification failed (files
# restored where the script could).
# PROD_HOST defaults to the `grove-prod-odoo` ~/.ssh/config alias (see
# scripts/prod-discord-events-apply.sh for why the bare IP is refused).
set -euo pipefail

PROD_HOST="${PROD_HOST:-grove-prod-odoo}"   # ~/.ssh/config alias
DEPLOY_DIR="${DEPLOY_DIR:-/etc/grove}"

MODE="check"
case "${1:-}" in
  ""|--check) MODE="check" ;;
  --apply)    MODE="apply" ;;
  -h|--help)  sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "unknown argument: $1 (use --check, --apply or --help)" >&2; exit 3 ;;
esac

die() { echo "ERROR: $*" >&2; exit 3; }

# --- local validation (never prints a value) ---------------------------------
# Both are REQUIRED here (unlike the events script): a half-configured pair is
# inert anyway, and an empty secret must never be written over a good one.
validate() {
  _name="$1" _re="$2" _val="${3:-}"
  [ -n "$_val" ] || die "$_name is empty -- run under op run --env-file=scripts/prod-order-cards.env.op"
  grep -Eq "$_re" <<<"$_val" || die "$_name (${#_val} chars) does not match $_re"
  echo ">> $_name: provided (${#_val} chars)"
}
validate ORDER_ALERT_SECRET      '^[A-Za-z0-9_-]{32,}$'  "${ORDER_ALERT_SECRET:-}"
validate DISCORD_BRIDGE_BASE_URL '^https://[a-z0-9.-]+$' "${DISCORD_BRIDGE_BASE_URL:-}"

# Pre-flight: the bridge origin must answer /health, or every card POST fails.
if ! curl -fsS -m 10 "${DISCORD_BRIDGE_BASE_URL}/health" >/dev/null 2>&1; then
  die "bridge ${DISCORD_BRIDGE_BASE_URL}/health did not answer 2xx -- fix the bridge before pointing Odoo at it"
fi
echo ">> bridge ${DISCORD_BRIDGE_BASE_URL}/health OK"

echo ">> target ${PROD_HOST}:${DEPLOY_DIR} -- mode ${MODE}"
echo

# --- remote ---------------------------------------------------------------------
# Whole remote program on STDIN as a single-quoted heredoc: nothing below REMOTE
# is expanded locally (GOL-2531 class). Values are prepended as %q-quoted
# assignments, so they never appear in any argv. `main` is invoked with stdin
# from /dev/null so nothing inside can swallow the rest of the ssh stream.
{
  printf 'MODE=%q\n'       "$MODE"
  printf 'DEPLOY_DIR=%q\n' "$DEPLOY_DIR"
  printf 'export V_ORDER_ALERT_SECRET=%q\n'      "$ORDER_ALERT_SECRET"
  printf 'export V_DISCORD_BRIDGE_BASE_URL=%q\n' "$DISCORD_BRIDGE_BASE_URL"
  cat <<'REMOTE'
main() {
  set -euo pipefail
  cd "$DEPLOY_DIR"
  dc() { docker compose --env-file "$DEPLOY_DIR/.env" "$@"; }
  want() { eval "printf '%s' \"\${V_$1}\""; }
  STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
  KEYS="ORDER_ALERT_SECRET DISCORD_BRIDGE_BASE_URL"
  echo ">> $(hostname) $STAMP -- order-card env (GOL-4309), mode $MODE"
  [ -f .env ] || { echo "ERROR: $DEPLOY_DIR/.env missing" >&2; exit 10; }
  [ -f docker-compose.yml ] || { echo "ERROR: $DEPLOY_DIR/docker-compose.yml missing" >&2; exit 10; }

  PENDING=0
  for K in $KEYS; do
    COUNT="$(grep -c "^$K=" .env || true)"
    CUR="$(sed -n "s/^$K=//p" .env | tail -1 | tr -d '\r')"
    COMPOSE=no; grep -Eq "^[[:space:]]*$K:" docker-compose.yml && COMPOSE=yes
    WANT="$(want "$K")"
    RT="$(dc exec -T odoo printenv "$K" 2>/dev/null | tr -d '\r\n' || true)"
    if [ -n "$CUR" ]; then ST="set (${#CUR} chars)"; elif [ "$COUNT" != 0 ]; then ST=empty; else ST=unset; fi
    if [ "$RT" = "$WANT" ]; then RST=matches; elif [ -n "$RT" ]; then RST="DIFFERS (${#RT} chars)"; else RST=absent; fi
    echo ">> $K: .env = $ST (x$COUNT), compose passthrough = $COMPOSE, odoo process env = $RST"
    [ "$WANT" = "$CUR" ] || { PENDING=1; echo "   -> .env write PENDING (${#WANT} chars)"; }
    [ "$COMPOSE" = yes ] || { PENDING=1; echo "   -> compose passthrough PENDING"; }
    [ "$RT" = "$WANT" ]  || { PENDING=1; echo "   -> odoo recreate PENDING"; }
  done

  if [ "$MODE" != apply ]; then
    echo
    if [ "$PENDING" = 1 ]; then echo "RESULT: pending changes above (re-run with --apply)"; exit 2; fi
    echo "RESULT: converged, nothing to do"; exit 0
  fi
  if [ "$PENDING" = 0 ]; then echo; echo "RESULT: already converged, nothing written"; exit 0; fi

  echo
  echo ">> backing up .env and docker-compose.yml (.bak.$STAMP)"
  cp -p .env ".env.bak.$STAMP"
  cp -p docker-compose.yml "docker-compose.yml.bak.$STAMP"
  restore() {
    cp -p ".env.bak.$STAMP" .env
    cp -p "docker-compose.yml.bak.$STAMP" docker-compose.yml
    echo "       both files restored from .bak.$STAMP; nothing recreated." >&2
  }

  # 1. .env upsert (value reaches python via the environment, never argv)
  for K in $KEYS; do
    K="$K" python3 - .env <<'PY' || { restore; exit 10; }
import os, sys
path = sys.argv[1]; key = os.environ["K"]; val = os.environ["V_" + key]
lines = open(path).read().splitlines(keepends=True)
new = f"{key}={val}\n"; hit = False
for i, line in enumerate(lines):
    if line.startswith(key + "="):
        lines[i] = new; hit = True
if not hit:
    if lines and not lines[-1].endswith("\n"): lines[-1] += "\n"
    lines.append(new)
open(path, "w").writelines(lines)
print(f"   .env: {'replaced' if hit else 'appended'} {key}")
PY
  done

  # 2. compose passthrough, anchored after DISCORD_SHIPPING_WEBHOOK_URL (else
  #    DISCORD_ORDERS_WEBHOOK_URL). Only the ${...} interpolation is written.
  python3 - docker-compose.yml <<'PY' || { restore; exit 10; }
import re, sys
path = sys.argv[1]
lines = open(path).read().splitlines(keepends=True)
def has(key): return any(re.match(r"^\s*" + re.escape(key) + r":", l) for l in lines)
def anchor():
    for k in ("DISCORD_SHIPPING_WEBHOOK_URL", "DISCORD_ORDERS_WEBHOOK_URL"):
        for i, l in enumerate(lines):
            if re.match(r"^(\s*)" + k + r":", l): return i
    raise SystemExit("compose: no DISCORD_SHIPPING/ORDERS_WEBHOOK_URL anchor on the odoo service")
at = anchor(); indent = re.match(r"^(\s*)", lines[at]).group(1)
for key in ("ORDER_ALERT_SECRET", "DISCORD_BRIDGE_BASE_URL"):
    if has(key):
        print(f"   compose: {key} already present"); continue
    at += 1
    lines.insert(at, f"{indent}{key}: ${{{key}:-}}\n")
    print(f"   compose: inserted {key}")
open(path, "w").writelines(lines)
PY

  # 3. fail closed on a compose the daemon cannot parse
  if ! dc config -q >/dev/null 2>&1; then
    echo "ERROR: edited docker-compose.yml failed 'docker compose config'" >&2
    restore; exit 10
  fi
  echo ">> compose validates; recreating odoo (same modules revision => no upgrade pass)"
  dc up -d --force-recreate --no-deps odoo
  for _ in $(seq 1 30); do
    dc exec -T odoo true >/dev/null 2>&1 && break
    sleep 2
  done

  echo ">> verifying the odoo process env"
  FAIL=0
  for K in $KEYS; do
    WANT="$(want "$K")"
    GOT="$(dc exec -T odoo printenv "$K" 2>/dev/null | tr -d '\r\n' || true)"
    if [ -n "$GOT" ] && [ "$GOT" = "$WANT" ]; then echo "   OK -- $K matches (${#GOT} chars)"
    else echo "   FAIL -- $K absent or different in the odoo process env" >&2; FAIL=1; fi
  done
  echo
  echo "Rollback (undoes this whole run; Odoo falls back to the plain webhook ping):"
  echo "  cp -p $DEPLOY_DIR/.env.bak.$STAMP $DEPLOY_DIR/.env && cp -p $DEPLOY_DIR/docker-compose.yml.bak.$STAMP $DEPLOY_DIR/docker-compose.yml \\"
  echo "    && docker compose --env-file $DEPLOY_DIR/.env up -d --force-recreate --no-deps odoo"
  if [ "$FAIL" != 0 ]; then echo "RESULT: FAILED verification -- files left in place for inspection" >&2; exit 10; fi
  echo "RESULT: applied and verified. Next: place a nursery test order and watch for the card (Ada, GOL-1980)."
}
main </dev/null
REMOTE
} | ssh -o StrictHostKeyChecking=yes -o ConnectTimeout=15 "$PROD_HOST" 'bash -s'
