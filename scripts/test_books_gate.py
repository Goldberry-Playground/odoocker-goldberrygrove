#!/usr/bin/env python3
"""Unit tests for scripts/books-gate.py. Stdlib only: no network, Odoo or Stripe.

The invariant: a run that proved nothing, or that booked money anywhere but the
nursery, must never read as PASS.
"""

import copy
import importlib.util
import os
import sys
import unittest
from unittest import mock

_HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location("bg", os.path.join(_HERE, "books-gate.py"))
bg = importlib.util.module_from_spec(_spec)
sys.modules["bg"] = bg
_spec.loader.exec_module(bg)

FARM, NURSERY = 1, 3
CLONE = "http://203.0.113.9:8069"


def order(name="S1", state="sale", untaxed=100.0, tax=6.0):
    return {"id": 1, "name": name, "state": state, "amount_untaxed": untaxed, "amount_tax": tax,
            "amount_total": untaxed + tax}


def snap(journal_co=FARM, acct=53, acct_co=FARM, foreign=True, kind="asset_current", reconcile=True,
         journal_accounts=()):
    lines = [{"id": 10, "order_id": [1, "S1"], "tax_ids": [10 if foreign else 21]},
             {"id": 11, "order_id": [2, "S2"], "tax_ids": [10 if foreign else 21]}]
    return {
        "orders": {1: order(), 2: dict(order("S2", "draft"), id=2)},
        "lines": lines, "foreign": lines if foreign else [],
        "providers": [{"id": 24, "journal_id": [16, "STRP"], "state": "test"}],
        "method_lines": [{"id": 9, "journal_id": [16, "STRP"], "payment_account_id": acct and [acct, "x"],
                          "payment_provider_id": [24, "Stripe"]}],
        "journal_company": {16: journal_co}, "account_companies": {acct: [acct_co]} if acct else {},
        "accounts": {acct: {"id": acct, "account_type": kind, "reconcile": reconcile}} if acct else {},
        "journal_accounts": list(journal_accounts),
    }


CLEAN = dict(journal_co=NURSERY, acct=99, acct_co=NURSERY, foreign=False)


class Refusals(unittest.TestCase):
    def test_prod_and_qa_are_refused_by_name_and_by_address(self):
        for url in ("https://odoo.gatheringatthegrove.com", "https://odoo.qa.gatheringatthegrove.com",
                    "https://ODOO.gatheringatthegrove.com.", "https://atthegrovenursery.com",
                    "http://174.138.119.171:8069", "http://138.197.44.60"):
            self.assertTrue(bg.host_problem(url), url)
        self.assertTrue(bg.host_problem("http://innocent.example", ["174.138.119.171"]))
        self.assertTrue(bg.host_problem("not-a-url"))
        self.assertEqual(bg.host_problem(CLONE, ["203.0.113.9"]), "")

    def test_lookalike_domain_is_not_confused_with_prod(self):
        self.assertEqual(bg.host_problem("http://notgoldberrygrove.farm.example"), "")

    def test_neutralised_clone_is_accepted(self):
        self.assertEqual(bg.clone_problems(CLONE, CLONE, [{"id": 24, "stripe_secret_key": "rk_test_x"}], 0,
                                           [{"id": 1, "smtp_host": "127.0.0.1"}]), [])

    def test_each_way_a_clone_can_be_unsafe(self):
        def problems(base=CLONE, key="rk_test_x", crons=0, smtp="localhost"):
            return bg.clone_problems(CLONE, base, [{"id": 24, "stripe_secret_key": key}], crons,
                                     [{"id": 1, "smtp_host": smtp}])
        self.assertTrue(problems(base="https://odoo.gatheringatthegrove.com"))
        self.assertTrue(problems(base=""))
        self.assertTrue(problems(crons=7))
        self.assertTrue(problems(smtp="smtp.mailgun.org"))
        live = problems(key="sk_live_SECRET")
        self.assertTrue(live)
        self.assertNotIn("SECRET", " ".join(live))

    def test_renamed_field_is_named(self):
        available = {m: dict.fromkeys(f) for m, f in bg.FIELDS_USED.items()}
        self.assertEqual(bg.missing_fields(available), [])
        available["sale.order.line"] = {"order_id": None, "tax_id": None}
        self.assertEqual(bg.missing_fields(available), ["sale.order.line.tax_ids"])

    def test_main_refuses_without_touching_the_network(self):
        env = {"CLONE_ODOO_URL": "https://odoo.gatheringatthegrove.com", "CLONE_ODOO_LOGIN": "a",
               "CLONE_ODOO_PASSWORD": "b", "STRIPE_TEST_SECRET_KEY": "sk_live_x"}
        with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(bg, "resolve", return_value=[]), \
                mock.patch.object(bg, "fetch_books_script") as fetch, mock.patch("sys.stderr"):
            self.assertEqual(bg.main(["--books-ref", "a" * 40, "--apply"]), 2)
            fetch.assert_not_called()


class Totals(unittest.TestCase):
    def test_one_cent_is_a_failure_and_float_noise_is_not(self):
        before = {1: order(tax=6.0)}
        self.assertEqual(bg.compare_totals(before, {1: dict(order(), amount_tax=6.0000001)}), [])
        self.assertEqual(bg.compare_totals(before, {1: dict(order(), amount_tax=6.01)}),
                         ["S1: amount_tax 6.00 -> 6.01"])

    def test_vanished_order_is_a_failure(self):
        self.assertTrue(bg.compare_totals({1: order()}, {}))

    def test_foreign_line_detection_includes_mixed_and_unknown_taxes(self):
        lines = [{"id": 1, "tax_ids": [21]}, {"id": 2, "tax_ids": [21, 10]}, {"id": 3, "tax_ids": [77]},
                 {"id": 4, "tax_ids": []}]
        self.assertEqual([x["id"] for x in bg.foreign_lines(lines, {21: NURSERY, 10: FARM}, NURSERY)], [2, 3])


class Routing(unittest.TestCase):
    def test_clean(self):
        self.assertEqual(bg.routing_problems(snap(**CLEAN), NURSERY), [])

    def test_farm_account_53_on_a_nursery_journal_is_caught(self):
        self.assertIn("account 53", " ".join(bg.routing_problems(snap(journal_co=NURSERY), NURSERY)))

    def test_square_clearing_on_the_nursery_is_caught(self):
        # Train #7 prod (GOL-4368): the Stripe line debited SQR's default account "Square
        # clearing" (101403). It is a nursery account, so a company-only check passed.
        square_clearing = snap(**dict(CLEAN, acct=77, journal_accounts=[77]))
        self.assertIn("account 77", " ".join(bg.routing_problems(square_clearing, NURSERY)))
        self.assertIn("account 77", " ".join(bg.routing_problems(dict(square_clearing, journal_accounts=[]) | {
            "accounts": {77: {"id": 77, "account_type": "asset_cash", "reconcile": False}}}, NURSERY)))

    def test_outstanding_account_kind(self):
        acct = {"id": 99, "account_type": "asset_current", "reconcile": True}
        self.assertTrue(bg.is_outstanding_account(acct, []))
        self.assertFalse(bg.is_outstanding_account(acct, [99]))
        self.assertFalse(bg.is_outstanding_account(dict(acct, reconcile=False), []))
        self.assertFalse(bg.is_outstanding_account(dict(acct, account_type="asset_cash"), []))
        self.assertFalse(bg.is_outstanding_account({}, []))

    def test_no_account_no_line_no_provider(self):
        self.assertTrue(bg.routing_problems(snap(journal_co=NURSERY, acct=None), NURSERY))
        self.assertTrue(bg.routing_problems(dict(snap(**CLEAN), method_lines=[]), NURSERY))
        self.assertTrue(bg.routing_problems(dict(snap(**CLEAN), providers=[]), NURSERY))


class Money(unittest.TestCase):
    TAXES = {21: {"amount": 6.0, "amount_type": "percent", "company_id": [NURSERY, "n"]},
             10: {"amount": 6.0, "amount_type": "percent", "company_id": [FARM, "f"]}}

    def invoice(self, tax_ids=(21,), amount_tax=6.0):
        move = {"state": "posted", "company_id": [NURSERY, "n"], "journal_id": [13, "INV"], "amount_tax": amount_tax}
        lines = [{"id": 1, "display_type": "product", "price_subtotal": 100.0, "tax_ids": list(tax_ids)},
                 {"id": 2, "display_type": "payment_term", "price_subtotal": 0.0, "tax_ids": []}]
        return bg.evaluate_invoice(move, lines, self.TAXES, {13: NURSERY}, NURSERY)

    def test_invoice(self):
        self.assertEqual(self.invoice(), [])
        self.assertTrue(self.invoice(tax_ids=(10,)))
        self.assertTrue(self.invoice(tax_ids=(), amount_tax=0.0))
        self.assertTrue(self.invoice(amount_tax=0.0))

    def payment(self, tx=None, pay=None, entry=None, intent=None, invoice_state="paid", drop=False):
        good = {"state": "paid", "amount": 106.0, "company_id": [NURSERY, "n"], "journal_id": [16, "STRP"],
                "move_id": [70, "STRP/1"]}
        return bg.evaluate_payment(
            {"state": "done", **(tx or {})}, None if drop else {**good, **(pay or {})},
            [{"account_id": [99, "x"]}] if entry is None else entry, {"payment_state": invoice_state},
            {"livemode": False, "status": "succeeded", "amount_received": 10600, **(intent or {})}, 106.0,
            {16: NURSERY, 10: FARM}, {99: [NURSERY], 53: [FARM]}, NURSERY)

    def test_good_payment(self):
        self.assertEqual(self.payment(), [])

    def test_every_bad_payment_is_caught(self):
        for bad in (dict(drop=True), dict(pay={"move_id": False}, entry=[]), dict(entry=[{"account_id": [53, "x"]}]),
                    dict(pay={"journal_id": [10, "BNK1"]}), dict(pay={"state": "draft"}), dict(pay={"amount": 1.0}),
                    dict(tx={"state": "pending"}), dict(intent={"livemode": True}),
                    dict(intent={"status": "requires_action"}), dict(invoice_state="not_paid")):
            self.assertTrue(self.payment(**bad), bad)


class Verdicts(unittest.TestCase):
    def test_nothing_to_prove_is_never_a_pass(self):
        self.assertEqual(bg.subjects_missing(snap(), NURSERY), [])
        self.assertEqual(len(bg.subjects_missing(snap(**CLEAN), NURSERY)), 3)
        self.assertEqual(bg.verdict([]), bg.INCONCLUSIVE)
        self.assertEqual(bg.verdict([bg.check("a", bg.PASS), bg.check("b", bg.INCONCLUSIVE)]), bg.INCONCLUSIVE)
        self.assertEqual(bg.verdict([bg.check("a", bg.FAIL), bg.check("b", bg.INCONCLUSIVE)]), bg.FAIL)
        self.assertEqual(bg.verdict([bg.check("a", bg.PASS)]), bg.PASS)
        self.assertEqual(len(set(bg.EXIT_CODES.values()) | {2}), 4)


class Flow(unittest.TestCase):
    """The order of operations, with the books script and the payment stubbed."""

    def run_gate(self, apply=True, dry_exit=0, real_exit=0, dry_writes=False, after=None, start=None,
                 switch_fails=False):
        state = {"snap": start or snap()}
        self.calls = []

        def script(_path, _env, dry_run):
            self.calls.append("dry" if dry_run else "apply")
            if dry_run:
                if dry_writes:
                    state["snap"] = snap(**CLEAN)
                return dry_exit
            state["snap"] = after or snap(**CLEAN)
            return real_exit

        runner = bg.Runner(rpc=None, url=CLONE, stripe_key="rk_test_x", books_script="s", books_env={},
                           run_script=script)
        runner.nursery_id = NURSERY
        runner.snapshot = lambda: copy.deepcopy(state["snap"])

        def set_provider(_pid, provider_state):
            self.calls.append(provider_state)
            if provider_state == "test" and switch_fails:
                raise bg.stg.RpcError("The following fields must be filled: Publishable Key")
        runner.set_provider = set_provider

        def pay(rebound, _snap):
            self.calls.append(("pay", rebound))
            return [bg.check("pay-link payment", bg.PASS)]
        runner.pay = pay
        with mock.patch("builtins.print"):
            return bg.verdict(runner.run(apply))

    def test_clean_run_passes_and_pays_a_rebound_order(self):
        self.assertEqual(self.run_gate(), bg.PASS)
        self.assertEqual(self.calls, ["dry", "disabled", "apply", "test", ("pay", {1, 2})])

    def test_provider_that_will_not_switch_back_on_fails_without_a_payment(self):
        self.assertEqual(self.run_gate(switch_fails=True), bg.FAIL)
        self.assertEqual(self.calls, ["dry", "disabled", "apply", "test"])

    def test_plan_never_applies(self):
        self.run_gate(apply=False)
        self.assertEqual(self.calls, ["dry"])

    def test_bad_dry_run_stops_before_the_apply(self):
        self.assertEqual(self.run_gate(dry_exit=1), bg.FAIL)
        self.assertEqual(self.calls, ["dry"])
        self.assertEqual(self.run_gate(dry_writes=True), bg.FAIL)
        self.assertEqual(self.calls, ["dry"])

    def test_unclean_books_fail_without_a_payment(self):
        self.assertEqual(self.run_gate(real_exit=1), bg.FAIL)
        self.assertEqual(self.calls, ["dry", "disabled", "apply"])  # left off, never paid
        self.assertEqual(self.run_gate(after=snap(foreign=False)), bg.FAIL)
        self.assertEqual(self.calls, ["dry", "disabled", "apply", "test"])

    def test_moved_total_or_leftover_tax_fails(self):
        moved = snap(**CLEAN)
        moved["orders"][1]["amount_total"] += 0.01
        self.assertEqual(self.run_gate(after=moved), bg.FAIL)
        self.assertEqual(self.run_gate(after=snap(**{**CLEAN, "foreign": True})), bg.FAIL)

    def test_payment_never_uses_an_order_with_a_leftover_foreign_tax(self):
        after = snap(**CLEAN)
        after["foreign"] = [after["lines"][0]]  # order 1 still has one
        self.assertEqual(self.run_gate(after=after), bg.FAIL)
        self.assertEqual(self.calls[-1], ("pay", {2}))

    def test_second_run_is_inconclusive(self):
        self.assertEqual(self.run_gate(start=snap(**CLEAN)), bg.INCONCLUSIVE)


class ProviderPreconditions(unittest.TestCase):
    """A clone whose provider Odoo will not let anyone write to must be refused up front."""

    def problems(self, **overrides):
        provider = {"id": 24, "state": "test", "is_published": True, "company_id": [NURSERY, "n"],
                    "stripe_secret_key": "rk_test_x", "stripe_publishable_key": "pk_test_x",
                    **overrides}

        class Rpc:
            def execute(self, model, method, args, kwargs=None):
                return dict.fromkeys(bg.FIELDS_USED[model]) if method == "fields_get" else 0

        runner = bg.Runner(Rpc(), CLONE, "rk_test_x", "s", {})
        rows = {"res.company": [{"id": NURSERY, "name": bg.NURSERY_NAME, "parent_id": False}],
                "ir.config_parameter": [{"value": CLONE}], "payment.provider": [provider], "ir.mail_server": []}
        runner.search = lambda model, *a, **k: rows[model]
        return runner.preconditions()

    def test_complete_provider_is_accepted(self):
        self.assertEqual(self.problems(), [])

    def test_each_empty_key_is_named(self):
        for key in bg.STRIPE_KEYS:
            self.assertIn(key, " ".join(self.problems(**{key: False})))

    def test_unpublished_or_live_provider_is_refused(self):
        self.assertTrue(self.problems(is_published=False))
        self.assertTrue(self.problems(state="enabled"))


class CustomerPrivacy(unittest.TestCase):
    """Odoo sends the invoice partner to Stripe, so it must be ours before posting."""

    def invoice(self, partner_after_write):
        writes = []

        class Rpc:
            def execute(self, model, method, args, kwargs=None):
                writes.append((model, method))
                return 500 if model == "res.partner" else 1

        runner = bg.Runner(Rpc(), CLONE, "rk_test_x", "s", {})
        runner.nursery_id, runner.company_ids = NURSERY, [FARM, NURSERY]
        rows = {"sale.order": [{"id": 1, "name": "S1", "invoice_ids": [70]}], "res.country": [{"id": 233}],
                "res.country.state": [{"id": 57}],
                "account.move": [{"id": 70, "partner_id": [partner_after_write, "x"],
                                  "partner_shipping_id": [partner_after_write, "x"]}]}
        runner.search = lambda model, *a, **k: rows[model]
        return runner, writes

    def test_partner_is_replaced_before_posting(self):
        runner, writes = self.invoice(500)
        runner._invoice({1})
        self.assertLess(writes.index(("account.move", "write")), writes.index(("account.move", "action_post")))

    def test_real_customer_left_on_the_invoice_stops_the_run(self):
        runner, _ = self.invoice(42)
        with self.assertRaises(bg.GateError):
            runner._invoice({1})


if __name__ == "__main__":
    unittest.main()
