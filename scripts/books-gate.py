#!/usr/bin/env python3
"""books-gate: prove the nursery books bootstrap on a PROD CLONE (GOL-4185 / GOL-4247).

Runs grove-odoo-modules scripts/setup_books.py --company nursery against a
neutralised clone of prod and judges the result independently of that script:

  1. dry run      exits 0 and changes nothing
  2. apply        provider off, script exits 0, provider back on (prod's order)
  3. totals       every open nursery order keeps untaxed / tax / total to the cent
  4. taxes        no open nursery line still carries another company's tax
  5. routing      the nursery Stripe provider and its method line are nursery-owned, and
                  the line's account is an outstanding account (not e.g. Square clearing)
  6. payment      an invoice paid through the real pay link posts to nursery books

Plans only unless --apply is given. --apply changes the clone for good, so use a
fresh fork each time. It must never run against prod or QA: see preconditions().

Exit 0 = PASS (or a clean plan), 1 = FAIL, 2 = refused to start, 3 = INCONCLUSIVE.
An INCONCLUSIVE run is NOT a pass: it means the clone had nothing to prove.
Design: docs/superpowers/specs/2026-12-16-books-gate-design.md
"""

import argparse
import http.cookiejar
import importlib.util
import ipaddress
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request

_HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location("stripe_tax_gate", os.path.join(_HERE, "stripe-tax-gate.py"))
stg = importlib.util.module_from_spec(_spec)
sys.modules["stripe_tax_gate"] = stg
_spec.loader.exec_module(stg)

PASS, FAIL, INCONCLUSIVE = "PASS", "FAIL", "INCONCLUSIVE"
EXIT_CODES = {PASS: 0, FAIL: 1, INCONCLUSIVE: 3}
USER_AGENT = "grove-books-gate/1.0"
NURSERY_NAME = "At The Grove Nursery"
OPEN_STATES = ["draft", "sent", "sale"]
TAX_TOLERANCE = 0.02
# What a payment-method line's outstanding account must be, besides nursery-owned.
# Same rule as grove-odoo-modules setup_books.py is_outstanding_account (gom#496).
OUTSTANDING_ACCOUNT_TYPE = "asset_current"
# Never a target, by name or by address. Prod Odoo's reserved and droplet IPs and
# QA's reserved IP; QA is refused because it cannot exercise the risk.
REFUSED_DOMAINS = ("gatheringatthegrove.com", "atthegrovenursery.com", "goldberrygrove.farm")
REFUSED_IPS = {"174.138.119.171", "138.197.44.60", "134.199.250.37"}
# RFC 2606 reserved TLD: cannot receive mail.
GATE_EMAIL = "books-gate@grove.invalid"
STRIPE_KEYS = ("stripe_secret_key", "stripe_publishable_key")  # required by Odoo while the provider is on
BOOKS_URL = ("https://raw.githubusercontent.com/Goldberry-Playground/grove-odoo-modules/"
             "{ref}/scripts/setup_books.py")

# Checked against the live database before anything else. Mocked tests cannot see
# a field Odoo renamed: grove-odoo-modules#480 shipped `tax_id` for an order line,
# which is `tax_ids` in Odoo 19.
FIELDS_USED = {
    "res.company": ["name", "parent_id"],
    "res.partner": ["name", "email", "street", "city", "zip", "state_id", "country_id"],
    "sale.order": ["name", "state", "company_id", "amount_untaxed", "amount_tax", "amount_total",
                   "invoice_status", "invoice_ids"],
    "sale.order.line": ["order_id", "tax_ids"],
    "account.tax": ["amount", "amount_type", "company_id"],
    "account.journal": ["company_id", "default_account_id", "suspense_account_id"],
    "account.account": ["company_ids", "account_type", "reconcile"],
    "account.payment.method.line": ["journal_id", "payment_account_id", "payment_provider_id"],
    "payment.provider": ["code", "state", "is_published", "company_id", "journal_id", "stripe_secret_key",
                         "stripe_publishable_key"],
    "payment.transaction": ["reference", "state", "payment_id", "provider_reference"],
    "account.payment": ["state", "company_id", "journal_id", "move_id", "amount"],
    "account.move": ["state", "company_id", "journal_id", "amount_tax", "amount_residual", "payment_state",
                     "partner_id", "partner_shipping_id"],
    "account.move.line": ["move_id", "account_id", "tax_ids", "price_subtotal", "display_type"],
}


# ── pure checks ─────────────────────────────────────────────────────────────
def m2o(value):
    """Id of a many2one read as [id, name], a bare id, or False."""
    if isinstance(value, (list, tuple)):
        return value[0] if value else None
    return value or None


def check(name: str, status: str, detail: str = "") -> dict:
    return {"name": name, "status": status, "detail": detail}


def _is_local(host: str) -> bool:
    if (host or "").lower() == "localhost":
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


def host_problem(url: str, resolved_ips=()) -> str:
    """Why this URL may not be targeted, or ""."""
    host = (urllib.parse.urlsplit(url).hostname or "").lower().rstrip(".")
    if not host:
        return f"CLONE_ODOO_URL {url!r} has no host"
    if any(host == d or host.endswith("." + d) for d in REFUSED_DOMAINS):
        return f"refusing {host}: it is a Grove prod or QA domain, not a clone"
    if REFUSED_IPS & ({host} | set(resolved_ips)):
        return f"refusing {host}: it resolves to prod or QA Odoo"
    return ""


def clone_problems(url: str, base_url: str, providers: list, active_crons: int, mail_servers: list) -> list:
    """Evidence that this database is a neutralised clone. Empty means it is."""
    problems = []
    host = urllib.parse.urlsplit(url).hostname
    if not base_url or urllib.parse.urlsplit(base_url).hostname != host:
        problems.append("the database's web.base.url does not name the target host, so this is not "
                        "recognisably a clone")
    for p in providers:
        key = p.get("stripe_secret_key") or ""
        if key and not stg._is_test_mode_key(key):
            problems.append(f"Stripe provider {p['id']} holds a key that is not a test key")
    if active_crons:
        problems.append(f"{active_crons} scheduled job(s) are active; a module upgrade turns some back on, "
                        "so neutralise the clone again")
    for s in mail_servers:
        if not _is_local(s.get("smtp_host") or ""):
            problems.append(f"mail server {s['id']} is active and not local; the clone could email customers")
    return problems


def missing_fields(available: dict) -> list:
    return [f"{model}.{f}" for model, fields in FIELDS_USED.items()
            for f in fields if f not in (available.get(model) or {})]


def compare_totals(before: dict, after: dict) -> list:
    """Every order in `before` must still be there with identical amounts."""
    problems = []
    for oid, old in sorted(before.items()):
        new = after.get(oid)
        if new is None:
            problems.append(f"{old['name']}: no longer an open nursery order")
            continue
        for f in ("amount_untaxed", "amount_tax", "amount_total"):
            if round(old[f] * 100) != round(new[f] * 100):
                problems.append(f"{old['name']}: {f} {old[f]:.2f} -> {new[f]:.2f}")
    return problems


def foreign_lines(lines: list, tax_company: dict, nursery_id: int) -> list:
    """Order lines carrying a tax another company owns."""
    return [ln for ln in lines
            if any(tax_company.get(t) != nursery_id for t in ln.get("tax_ids") or [])]


def is_outstanding_account(acct: dict, journal_accounts) -> bool:
    """A reconcilable current asset that backs no journal as its default or suspense account.

    A company check alone passed on prod at Train #7 (GOL-4368): the Stripe line debited
    the SQR journal's "Square clearing" (101403), which is a nursery account.
    """
    return (acct.get("account_type") == OUTSTANDING_ACCOUNT_TYPE and bool(acct.get("reconcile"))
            and acct.get("id") not in journal_accounts)


def routing_problems(snap: dict, nursery_id: int) -> list:
    """What is still not nursery-owned on the path a pay-link payment takes."""
    problems = []
    if not snap["providers"]:
        return ["the nursery has no Stripe provider"]
    for p in snap["providers"]:
        jid = m2o(p["journal_id"])
        if snap["journal_company"].get(jid) != nursery_id:
            problems.append(f"provider {p['id']} is on journal {jid or 'none'}, not a nursery journal")
        lines = [ln for ln in snap["method_lines"]
                 if m2o(ln["payment_provider_id"]) == p["id"] and m2o(ln["journal_id"]) == jid]
        if not lines:
            problems.append(f"provider {p['id']} has no payment method line on journal {jid or 'none'}")
        for ln in lines:
            acct = m2o(ln["payment_account_id"])
            if not acct:
                problems.append(f"method line {ln['id']} has no account, so its payments post no journal entry")
            elif nursery_id not in snap["account_companies"].get(acct, []):
                problems.append(f"method line {ln['id']} uses account {acct}, which the nursery does not own")
            elif not is_outstanding_account(snap["accounts"].get(acct, {}), snap["journal_accounts"]):
                problems.append(f"method line {ln['id']} uses account {acct}, which is not an outstanding account "
                                "(a reconcilable current asset that is no journal's default or suspense account)")
    return problems


def evaluate_invoice(move: dict, lines: list, taxes: dict, journal_company: dict, nursery_id: int) -> list:
    """The posted invoice is nursery-owned and its tax is what its nursery taxes say."""
    problems = []
    if move["state"] != "posted":
        problems.append(f"invoice is {move['state']}, not posted")
    if m2o(move["company_id"]) != nursery_id or journal_company.get(m2o(move["journal_id"])) != nursery_id:
        problems.append("invoice is not on a nursery journal")
    expected, taxed = 0.0, False
    for ln in lines:
        if ln.get("display_type") != "product":
            continue
        for tid in ln.get("tax_ids") or []:
            tax = taxes.get(tid) or {}
            if m2o(tax.get("company_id")) != nursery_id:
                problems.append(f"invoice line {ln['id']} carries tax {tid}, which the nursery does not own")
            if tax.get("amount_type") == "percent" and tax.get("amount"):
                taxed = True
                expected += ln["price_subtotal"] * tax["amount"] / 100
    if not taxed:
        problems.append("invoice carries no percentage tax")
    elif abs(expected - move["amount_tax"]) > TAX_TOLERANCE:
        problems.append(f"invoice tax {move['amount_tax']:.2f}, expected {expected:.2f}")
    return problems


def evaluate_payment(tx: dict, payment: dict, entry_lines: list, invoice: dict, intent: dict, amount: float,
                     journal_company: dict, account_companies: dict, nursery_id: int) -> list:
    """Stripe took a test payment AND Odoo booked it wholly inside the nursery."""
    problems = []
    if intent.get("livemode") is not False:
        problems.append("the Stripe payment is not a test-mode payment")
    if intent.get("status") != "succeeded" or intent.get("amount_received") != round(amount * 100):
        problems.append(f"Stripe payment is {intent.get('status')} for {intent.get('amount_received')} cents, "
                        f"expected {round(amount * 100)}")
    if tx.get("state") != "done":
        problems.append(f"Odoo transaction is {tx.get('state')}, not done")
    if not payment:
        return problems + ["Stripe has the money but Odoo created no payment"]
    if payment["state"] not in ("in_process", "paid"):
        problems.append(f"Odoo payment is {payment['state']}")
    if round(payment["amount"] * 100) != round(amount * 100):
        problems.append(f"Odoo payment is {payment['amount']:.2f}, expected {amount:.2f}")
    if m2o(payment["company_id"]) != nursery_id or journal_company.get(m2o(payment["journal_id"])) != nursery_id:
        problems.append("Odoo payment is not on a nursery journal")
    if not m2o(payment["move_id"]) or not entry_lines:
        problems.append("Odoo payment has no journal entry, so nothing reached the books")
    for ln in entry_lines:
        acct = m2o(ln["account_id"])
        if nursery_id not in account_companies.get(acct, []):
            problems.append(f"payment entry uses account {acct}, which the nursery does not own")
    if invoice["payment_state"] not in ("in_payment", "paid"):
        problems.append(f"invoice is still {invoice['payment_state']}")
    return problems


def subjects_missing(snap: dict, nursery_id: int) -> list:
    """What this clone cannot prove because it is already in the end state."""
    gaps = []
    states = {snap["orders"][m2o(ln["order_id"])]["state"] for ln in snap["foreign"]}
    if "sale" not in states:
        gaps.append("no confirmed nursery order carries another company's tax")
    if not states & {"draft", "sent"}:
        gaps.append("no draft nursery order carries another company's tax")
    if snap["providers"] and not routing_problems(snap, nursery_id):
        gaps.append("the Stripe provider is already routed to the nursery")
    return gaps


def verdict(checks: list) -> str:
    statuses = {c["status"] for c in checks}
    if FAIL in statuses:
        return FAIL
    return INCONCLUSIVE if INCONCLUSIVE in statuses or not checks else PASS


# ── live run ────────────────────────────────────────────────────────────────
class GateError(Exception):
    """A step could not be completed; reported as FAIL with its reason."""


class PayLink:
    """The customer's side of an invoice pay link, over one HTTP session."""

    def __init__(self, base: str):
        self.base = base
        self.http = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))

    def _open(self, req, what: str) -> bytes:
        try:
            with self.http.open(req, timeout=90) as resp:
                return resp.read()
        except (urllib.error.URLError, OSError) as exc:
            raise GateError(f"{what}: {exc}") from exc

    def call(self, path: str, params: dict) -> dict:
        data = json.dumps({"jsonrpc": "2.0", "method": "call", "id": 1, "params": params}).encode()
        raw = self._open(urllib.request.Request(
            self.base + path, data=data, method="POST",
            headers={"Content-Type": "application/json", "User-Agent": USER_AGENT}), path)
        body = json.loads(raw.decode() or "{}")
        if body.get("error"):
            err = body["error"]
            raise GateError(f"{path}: {(err.get('data') or {}).get('message') or err.get('message')}")
        return body.get("result") or {}

    def get(self, path: str, query: dict) -> None:
        self._open(urllib.request.Request(f"{self.base}{path}?{urllib.parse.urlencode(query)}",
                                          headers={"User-Agent": USER_AGENT}), path)


def run_books_script(script: str, env: dict, dry_run: bool) -> int:
    cmd = [sys.executable, "-I", script, "--company", "nursery"] + (["--dry-run"] if dry_run else [])
    print(f"\n--- setup_books.py --company nursery{' --dry-run' if dry_run else ''}", flush=True)
    code = subprocess.run(cmd, env={"PATH": os.environ.get("PATH", ""), **env}, check=False).returncode
    print(f"--- exit {code}", flush=True)
    return code


class Runner:
    def __init__(self, rpc, url: str, stripe_key: str, books_script: str, books_env: dict,
                 run_script=run_books_script, paylink=PayLink):
        self.rpc, self.url, self.stripe_key = rpc, url.rstrip("/"), stripe_key
        self.script, self.env = books_script, books_env
        self.run_script, self.paylink = run_script, paylink
        self.nursery_id, self.company_ids = None, []

    # reads
    def _ctx(self) -> dict:
        others = [c for c in self.company_ids if c != self.nursery_id]
        return {"allowed_company_ids": [self.nursery_id] + others, "active_test": False}

    def search(self, model: str, domain: list, fields: list, **kw) -> list:
        ctx = self._ctx() if self.nursery_id else {"active_test": False}
        return self.rpc.execute(model, "search_read", [domain], {"fields": fields, "context": ctx, **kw})

    def by_id(self, model: str, ids, fields: list) -> dict:
        ids = sorted({i for i in ids if i})
        return {r["id"]: r for r in self.search(model, [("id", "in", ids)], fields)} if ids else {}

    def preconditions(self) -> list:
        available = {m: self.rpc.execute(m, "fields_get", [], {"attributes": ["type"]}) for m in FIELDS_USED}
        missing = missing_fields(available)
        if missing:
            return ["this Odoo has no field " + ", ".join(missing)]
        companies = self.search("res.company", [], ["name", "parent_id"])
        nursery = [c for c in companies if c["name"] == NURSERY_NAME]
        if len(nursery) != 1:
            return [f"expected one company named {NURSERY_NAME!r}, found {len(nursery)}"]
        self.nursery_id, self.company_ids = nursery[0]["id"], [c["id"] for c in companies]
        base = self.search("ir.config_parameter", [("key", "=", "web.base.url")], ["value"])
        providers = self.search("payment.provider", [("code", "=", "stripe")],
                                ["state", "is_published", "company_id", *STRIPE_KEYS])
        problems = clone_problems(
            self.url, base[0]["value"] if base else "", providers,
            self.rpc.execute("ir.cron", "search_count", [[("active", "=", True)]]),
            self.search("ir.mail_server", [("active", "=", True)], ["smtp_host"]))
        if nursery[0]["parent_id"]:
            problems.append("the nursery is still a branch; run the Leg B module upgrade on the clone first")
        mine = [p for p in providers if m2o(p["company_id"]) == self.nursery_id]
        if len(mine) != 1:
            problems.append(f"expected one nursery Stripe provider, found {len(mine)}")
        elif mine[0]["state"] != "test" or not mine[0]["is_published"]:
            problems.append(f"nursery Stripe provider {mine[0]['id']} must be in test mode and published, "
                            "or its pay link refuses customers")
        else:
            # Odoo refuses EVERY write to an active provider with one of these empty, so the books
            # script would die on its journal repoint for a reason prod does not have.
            empty = [f for f in STRIPE_KEYS if not mine[0][f]]
            if empty:
                problems.append(f"nursery Stripe provider {mine[0]['id']} has no {', '.join(empty)}; "
                                "fill it with a test value")
        return problems

    def set_provider(self, provider_id: int, state: str) -> None:
        vals = {"state": state, **({"is_published": True} if state != "disabled" else {})}
        self.rpc.execute("payment.provider", "write", [[provider_id], vals], {"context": self._ctx()})

    def snapshot(self) -> dict:
        nid = self.nursery_id
        orders = {o["id"]: o for o in self.search(
            "sale.order", [("company_id", "=", nid), ("state", "in", OPEN_STATES)],
            ["name", "state", "amount_untaxed", "amount_tax", "amount_total"])}
        lines = self.search("sale.order.line", [("order_id", "in", sorted(orders)), ("tax_ids", "!=", False)],
                            ["order_id", "tax_ids"])
        taxes = self.by_id("account.tax", [t for ln in lines for t in ln["tax_ids"]], ["company_id"])
        tax_company = {i: m2o(t["company_id"]) for i, t in taxes.items()}
        providers = self.search("payment.provider", [("code", "=", "stripe"), ("company_id", "=", nid)],
                                ["journal_id", "state"])
        method_lines = self.search("account.payment.method.line",
                                   [("payment_provider_id", "in", [p["id"] for p in providers])],
                                   ["journal_id", "payment_account_id", "payment_provider_id"])
        return {
            "orders": orders, "lines": lines, "foreign": foreign_lines(lines, tax_company, nid),
            "providers": providers, "method_lines": method_lines,
            "journal_company": self.journal_company([m2o(p["journal_id"]) for p in providers]),
            "account_companies": self.account_companies([m2o(x["payment_account_id"]) for x in method_lines]),
            "accounts": self.by_id("account.account", [m2o(x["payment_account_id"]) for x in method_lines],
                                   ["account_type", "reconcile"]),
            "journal_accounts": self.journal_accounts(),
        }

    def journal_company(self, ids) -> dict:
        return {i: m2o(j["company_id"]) for i, j in self.by_id("account.journal", ids, ["company_id"]).items()}

    def journal_accounts(self) -> list:
        """Every nursery journal's default and suspense account: never an outstanding account."""
        journals = self.search("account.journal", [("company_id", "=", self.nursery_id)],
                               ["default_account_id", "suspense_account_id"])
        return sorted({m2o(j[f]) for j in journals for f in ("default_account_id", "suspense_account_id")}
                      - {None})

    def account_companies(self, ids) -> dict:
        return {i: a["company_ids"] for i, a in self.by_id("account.account", ids, ["company_ids"]).items()}

    # the gate
    def run(self, apply: bool) -> list:
        before = self.snapshot()
        gaps = subjects_missing(before, self.nursery_id)
        confirmed = sum(o["state"] == "sale" for o in before["orders"].values())
        print(f"Open nursery orders: {len(before['orders'])} ({confirmed} confirmed). "
              f"Lines on another company's tax: {len(before['foreign'])}.")
        checks = [check("clone has something to prove", INCONCLUSIVE if gaps else PASS, "; ".join(gaps))]

        code = self.run_script(self.script, self.env, True)
        changed = self.snapshot() != before
        checks.append(check("dry run", FAIL if code or changed else PASS,
                            f"exit {code}" if code else "the dry run changed data" if changed else ""))
        if not apply or code or changed:
            return checks

        # Prod's order: the provider is off while its journal moves, then switched back on. Turning
        # it off and on also toggles payment methods and saved cards, so that is part of the proof.
        provider_id = before["providers"][0]["id"]
        self.set_provider(provider_id, "disabled")
        code = self.run_script(self.script, self.env, False)
        switched_on = ""
        if not code:
            try:
                self.set_provider(provider_id, "test")
            except stg.RpcError as exc:
                switched_on = str(exc)
        after = self.snapshot()
        moved = compare_totals(before["orders"], after["orders"])
        routing = routing_problems(after, self.nursery_id)
        checks += [
            check("real run", FAIL if code else PASS, f"exit {code}" if code else ""),
            check("Stripe provider switched back on", FAIL if code or switched_on else PASS,
                  switched_on or ("left off: the real run failed" if code else "")),
            check("order totals unchanged", FAIL if moved else PASS,
                  "; ".join(moved) or f"{len(before['orders'])} orders compared"),
            check("no line on another company's tax", FAIL if after["foreign"] else PASS,
                  f"{len(after['foreign'])} line(s) left" if after["foreign"] else ""),
            check("Stripe routing is nursery-owned", FAIL if routing else PASS, "; ".join(routing)),
        ]
        if code or routing or switched_on:
            return checks + [check("pay-link payment", FAIL, "not attempted: the books run is not clean")]
        # Only an order the script finished: one still holding a foreign tax would fail the invoice
        # for a reason the tax check has already reported.
        unfinished = {m2o(ln["order_id"]) for ln in after["foreign"]}
        rebound = {m2o(ln["order_id"]) for ln in before["foreign"]} - unfinished
        try:
            return checks + self.pay(rebound, after)
        except (GateError, stg.RpcError, OSError, ValueError, KeyError) as exc:
            return checks + [check("pay-link payment", FAIL, f"{type(exc).__name__}: {exc}")]

    def _invoice(self, rebound: set):
        """A posted invoice from a rebound confirmed order, addressed to the gate's own partner."""
        orders = self.search("sale.order", [("id", "in", sorted(rebound)), ("state", "=", "sale"),
                                            ("invoice_status", "=", "to invoice"), ("invoice_ids", "=", False),
                                            ("amount_tax", ">", 0)], ["name"], limit=1, order="id")
        if not orders:
            return None, None
        ctx = {"context": self._ctx()}
        wizard = self.rpc.execute("sale.advance.payment.inv", "create", [{
            "advance_payment_method": "delivered", "sale_order_ids": [(6, 0, [orders[0]["id"]])]}], ctx)
        self.rpc.execute("sale.advance.payment.inv", "create_invoices", [[m2o(wizard)]], ctx)
        ids = self.search("sale.order", [("id", "=", orders[0]["id"])], ["invoice_ids"])[0]["invoice_ids"]
        if len(ids) != 1:
            raise GateError(f"{orders[0]['name']} produced {len(ids)} invoices, expected 1")
        us = self.search("res.country", [("code", "=", "US")], ["code"])[0]["id"]
        wv = self.search("res.country.state", [("code", "=", "WV"), ("country_id", "=", us)], ["code"])[0]["id"]
        partner = self.rpc.execute("res.partner", "create", [{
            "name": "Books Gate (clone)", "email": GATE_EMAIL, "street": "1 Gauley Bridge Rd",
            "city": "Summersville", "zip": "26651", "state_id": wv, "country_id": us}], ctx)
        # BEFORE posting or paying: Odoo sends the payer's details to Stripe.
        partner_id = m2o(partner)
        self.rpc.execute("account.move", "write", [ids, {"partner_id": partner_id,
                                                         "partner_shipping_id": partner_id}], ctx)
        self.rpc.execute("account.move", "action_post", [ids], ctx)
        move = self.move(ids[0])
        if {m2o(move["partner_id"]), m2o(move["partner_shipping_id"])} != {partner_id}:
            raise GateError("the invoice still names a real customer; refusing to send it to Stripe")
        return orders[0]["name"], move

    def move(self, move_id: int) -> dict:
        return self.search("account.move", [("id", "=", move_id)], FIELDS_USED["account.move"])[0]

    def pay(self, rebound: set, snap: dict) -> list:
        order_name, move = self._invoice(rebound)
        if not move:
            return [check("pay-link payment", INCONCLUSIVE, "no rebound confirmed order is ready to invoice")]
        lines = self.search("account.move.line", [("move_id", "=", move["id"])],
                            ["tax_ids", "price_subtotal", "display_type"])
        taxes = self.by_id("account.tax", [t for ln in lines for t in ln["tax_ids"]],
                           ["amount", "amount_type", "company_id"])
        bad = evaluate_invoice(move, lines, taxes, self.journal_company([m2o(move["journal_id"])]),
                               self.nursery_id)
        invoice_check = check("invoice from a rebound order", FAIL if bad else PASS,
                              "; ".join(bad) or f"{order_name}: tax {move['amount_tax']:.2f}")
        provider_id = snap["providers"][0]["id"]
        card = self.search("payment.method", [("code", "=", "card"), ("provider_ids", "in", [provider_id])],
                           ["code"], limit=1)
        if not card:
            raise GateError(f"provider {provider_id} has no card payment method")
        link = self.rpc.execute("account.move", "get_portal_url", [[move["id"]]], {"context": self._ctx()})
        token = urllib.parse.parse_qs(urllib.parse.urlsplit(link).query)["access_token"][0]
        amount, customer = move["amount_residual"], self.paylink(self.url)
        values = customer.call(f"/invoice/transaction/{move['id']}", {
            "access_token": token, "provider_id": provider_id, "payment_method_id": card[0]["id"],
            "token_id": None, "amount": amount, "flow": "direct", "tokenization_requested": False,
            "landing_route": "/my/invoices"})
        secret = values.get("client_secret") or ""
        if "_secret_" not in secret:
            raise GateError(f"Odoo got no payment intent from Stripe: {values.get('state_message') or 'no reason'}")
        intent_id = secret.split("_secret_")[0]
        status, intent = stg._stripe_post(self.stripe_key, f"payment_intents/{intent_id}/confirm", {
            "payment_method": stg.STRIPE_TEST_CARD_PM, "return_url": "https://example.invalid/gate"})
        if status != 200:
            raise GateError(f"Stripe refused the test card: {(intent.get('error') or {}).get('message')}")
        customer.get("/payment/stripe/return", {"reference": values["reference"], "payment_intent": intent_id})
        try:
            customer.call("/payment/status/poll", {})
            post_error = ""
        except GateError as exc:  # exactly the failure this gate hunts: paid, but not booked
            post_error = str(exc)

        tx = self.search("payment.transaction", [("reference", "=", values["reference"])],
                         ["state", "payment_id", "provider_reference"])[0]
        payment = self.by_id("account.payment", [m2o(tx["payment_id"])],
                             FIELDS_USED["account.payment"]).get(m2o(tx["payment_id"]))
        entry = self.search("account.move.line", [("move_id", "=", m2o(payment["move_id"]))],
                            ["account_id"]) if payment and m2o(payment["move_id"]) else []
        bad = evaluate_payment(
            tx, payment, entry, self.move(move["id"]), intent, amount,
            self.journal_company([m2o(payment["journal_id"])] if payment else []),
            self.account_companies([m2o(ln["account_id"]) for ln in entry]), self.nursery_id)
        if post_error:
            bad.insert(0, post_error)
        return [invoice_check, check("pay-link payment", FAIL if bad else PASS,
                                     "; ".join(bad) or f"{amount:.2f} booked to the nursery")]


def render(checks: list, applied: bool) -> str:
    lines = ["", "Nursery books gate", "=" * 18]
    lines += [f"  {c['status']:<13}{c['name']}" + (f": {c['detail']}" if c["detail"] else "") for c in checks]
    result = verdict(checks)
    lines += ["", f"VERDICT: {result}" + ("" if applied else " (plan only; nothing was proven about the real run)")]
    return "\n".join(lines)


def fetch_books_script(ref: str, folder: str) -> str:
    path = os.path.join(folder, "setup_books.py")
    req = urllib.request.Request(BOOKS_URL.format(ref=ref), headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=60) as resp, open(path, "wb") as out:
        out.write(resp.read())
    return path


def resolve(url: str) -> list:
    host = urllib.parse.urlsplit(url).hostname or ""
    return sorted({info[4][0] for info in socket.getaddrinfo(host, None)})


def refuse(problems: list) -> int:
    print("books-gate: refusing to start; nothing was changed.", file=sys.stderr)
    for p in problems:
        print(f"  - {p}", file=sys.stderr)
    return 2


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description="Prove the nursery books bootstrap on a prod clone.")
    p.add_argument("--books-ref", required=True, help="full commit SHA of grove-odoo-modules to run setup_books.py from")
    p.add_argument("--apply", action="store_true", help="run for real on the clone (default: plan only)")
    p.add_argument("--json-out", help="write the checks and verdict here")
    args = p.parse_args(argv)

    env = os.environ
    url, db = (env.get("CLONE_ODOO_URL") or "").rstrip("/"), env.get("CLONE_ODOO_DB") or "odoo"
    login, password = env.get("CLONE_ODOO_LOGIN") or "", env.get("CLONE_ODOO_PASSWORD") or ""
    stripe_key = env.get("STRIPE_TEST_SECRET_KEY") or ""
    problems = [f"{k} is unset" for k, v in {"CLONE_ODOO_URL": url, "CLONE_ODOO_LOGIN": login,
                                            "CLONE_ODOO_PASSWORD": password,
                                            "STRIPE_TEST_SECRET_KEY": stripe_key}.items() if not v]
    if stripe_key and not stg._is_test_mode_key(stripe_key):
        problems.append("STRIPE_TEST_SECRET_KEY is not a test-mode key")
    if not re.fullmatch(r"[0-9a-f]{40}", args.books_ref):
        problems.append("--books-ref must be a full 40-character commit SHA")
    if url:
        try:
            problem = host_problem(url, resolve(url))
        except OSError as exc:
            problem = f"cannot resolve the clone host: {exc}"
        if problem:
            problems.append(problem)
    if problems:
        return refuse(problems)

    with tempfile.TemporaryDirectory() as folder:
        try:
            script = fetch_books_script(args.books_ref, folder)
            runner = Runner(stg.OdooRpc(url, db, login, password), url, stripe_key, script,
                            {"ODOO_URL": url, "ODOO_DB": db, "ODOO_USER": login, "ODOO_PASSWORD": password})
            problems = runner.preconditions()
        except (stg.RpcError, OSError) as exc:
            problems = [f"{type(exc).__name__}: {exc}"]
        if problems:
            return refuse(problems)
        print(f"Clone {url}, setup_books.py @ {args.books_ref}, {'APPLY' if args.apply else 'plan only'}")
        try:
            checks = runner.run(args.apply)
        except (stg.RpcError, OSError) as exc:
            checks = [check("gate run", FAIL, f"{type(exc).__name__}: {exc}")]
    print(render(checks, args.apply))
    result = verdict(checks)
    if args.json_out:
        with open(args.json_out, "w") as out:
            json.dump({"verdict": result, "applied": args.apply, "books_ref": args.books_ref,
                       "checks": checks}, out, indent=2)
    return EXIT_CODES[result]


if __name__ == "__main__":
    sys.exit(main())
