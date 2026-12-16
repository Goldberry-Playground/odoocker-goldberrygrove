# Nursery books gate (`make books-gate`)

**Why.** The Train #7 promote detaches At The Grove Nursery and then runs
grove-odoo-modules `scripts/setup_books.py --company nursery`. The script checks part of its own
work, but nothing independent proves that order totals survive and that a customer payment posts to
the nursery's books. Josh approved one gate for this on 2026-12-16, to run on a prod clone.

## Goals
- One command, one verdict: PASS, FAIL or INCONCLUSIVE. "There was nothing to do" is INCONCLUSIVE.
- Dry run: the script exits 0 and changes no open-order total, tax or payment routing.
- Real run: the script exits 0, every open nursery order keeps its untaxed, tax and total to the
  cent, and no open line keeps another company's tax.
- The nursery Stripe provider moves to a nursery journal, and its method line to a nursery account.
- An invoice from a rebound confirmed order, paid through the real invoice pay link with a Stripe
  test card, posts to a nursery journal and nursery accounts, with tax matching its nursery taxes.

## Non-goals
- Running on prod or QA. QA has no Stripe provider in Odoo and no nursery accounts, so it cannot
  exercise the risk.
- Building or tearing down the clone. Terra's recipe does that.
- Storefront checkout, which charges Stripe directly and never creates an `account.payment`.

## Must never happen
- A write to prod, a live Stripe call, a customer email, or customer details sent to Stripe.

## Approaches
1. **Standalone gate driving the clone over JSON-RPC** (picked): independent of the script it
   judges, and follows `stripe-tax-gate`.
2. More checks inside `setup_books.py`: the script would grade its own work.
3. A GitHub workflow: needs clone credentials that CI must not hold.

## Design
- `scripts/books-gate.py` (worker), `scripts/books-gate.sh` (credentials), `scripts/test_books_gate.py`.
- Plans only unless `--apply` is passed. `--books-ref` (full commit SHA) names the script version.
- Refuses to start unless all hold: the host is not a known prod or QA host; the database's own
  `web.base.url` names the target host; every stored Stripe key is a test key; no scheduled job is
  active; no active mail server points off the machine; the nursery is detached; and every field
  the gate uses exists in that database.
- The invoice is moved to a synthetic `@grove.invalid` partner before payment, because Odoo sends
  the payer's name, email and address to Stripe.
- The pay link is driven over HTTP: `/invoice/transaction/<id>`, a Stripe test-mode confirm,
  `/payment/stripe/return`, then `/payment/status/poll`.
- Output holds order references, ids and amounts only. No customer details or secrets.
- A real run changes the clone for good. Use a fresh fork for each `--apply`.
