# Books gate implementation plan

**Goal:** prove the nursery books bootstrap on a prod clone with one command.
**Spec:** `docs/superpowers/specs/2026-12-16-books-gate-design.md`
**Tech:** Python stdlib only, `unittest`, the JSON-RPC and Stripe helpers in `stripe-tax-gate.py`.

## Review focus
- The target is prod under another name or a bare IP: refuse.
- A field name is wrong for this Odoo version: refuse before any write, naming the field.
- A second run with nothing left to change: INCONCLUSIVE, never PASS.
- An order disappears or gains a cent between snapshots: FAIL.
- The payment succeeds at Stripe but has no journal entry in Odoo: FAIL.

## Tasks
- [x] **1. Pure checks and tests.** `host_problem`, `clone_problems`, `missing_fields`,
  `compare_totals`, `foreign_lines`, `routing_problems`, `evaluate_invoice`, `evaluate_payment`,
  `verdict`. Each review-focus line has a test.
- [x] **2. Runner.** Snapshot, dry run, apply, compare, pay. Tested with a fake RPC client: plan mode
  performs no write, and a failed dry run stops before the apply.
- [x] **3. Entry points.** Wrapper, env template, `make books-gate`, CI step.
- [ ] **4. Pull request.** The live run on a clone is separate and needs Josh's go-ahead.
