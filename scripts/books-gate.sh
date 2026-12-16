#!/usr/bin/env bash
# books-gate: prove the nursery books bootstrap on a PROD CLONE, never prod or QA.
#
#   export CLONE_ODOO_URL=... CLONE_ODOO_LOGIN=... CLONE_ODOO_PASSWORD=...
#   make books-gate ARGS="--books-ref <40-char gom sha>"            # plan only
#   make books-gate ARGS="--books-ref <40-char gom sha> --apply"    # real run
#
# --apply changes the clone for good: use a fresh fork for each one.
# Exit 0 PASS, 1 FAIL, 2 refused to start, 3 INCONCLUSIVE (nothing to prove, not a pass).
# The Stripe test key comes from the environment if set, else 1Password.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ -n "${STRIPE_TEST_SECRET_KEY:-}" ]; then
  exec python3 "$HERE/books-gate.py" "$@"
fi
if ! command -v op >/dev/null 2>&1; then
  echo "books-gate: set STRIPE_TEST_SECRET_KEY, or install the 1Password CLI" >&2
  exit 2
fi
exec op run --env-file="$HERE/books-gate.env.op" -- python3 "$HERE/books-gate.py" "$@"
