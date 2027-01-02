#!/usr/bin/env python3
"""Contract tests between the storefront RUM events and the rum-* alert rules.

No OpenObserve, no network. Until 2026-12-16 all four rules filtered on columns
that do not exist in `_rumdata` (`value`, `event`), so every run errored and
none could fire. @grove/analytics sends custom events through the RUM SDK's
addAction(name, props), which OpenObserve stores as:

  action_target_name   the event name (web_vitals, begin_checkout, purchase)
  context_<prop>       each prop, e.g. context_metric, context_value
  context_value        is TEXT, so it needs a cast before any comparison
  service              grove-<tenant>

Fetch calls are `type = 'resource'` rows with resource_url and
resource_status_code. Only `type = 'view'` rows carry device_time_zone. The
synthetic device monitors run on CI runners set to UTC, so a session with a UTC
view row is a monitor and no rum-* rule except rum-silent-warning counts it
(interim, until the GOL-4415 tag lands in `_rumdata`).

The rules' real SQL runs here against sqlite rows in that shape.

    python3 scripts/test_rum_alert_rules.py
"""

from __future__ import annotations

import json
import sqlite3
import sys
import unittest
from pathlib import Path

ALERTS = Path(__file__).resolve().parent.parent / "openobserve" / "alerts.json"
VITALS = {"rum-lcp-warning": ("LCP", 2500), "rum-inp-warning": ("INP", 200), "rum-cls-warning": ("CLS", 100)}
FUNNEL = "rum-purchase-drop-warning"
REFUSAL = "rum-checkout-refusal-warning"
SILENT = "rum-silent-warning"
COLUMNS = ("service", "type", "session_id", "action_target_name", "context_metric", "context_value",
           "device_time_zone", "resource_url", "resource_status_code", "resource_id")
NURSERY = "https://atthegrovenursery.com"


class _Percentile:
    """Stand-in for DataFusion's approx_percentile_cont(value, q)."""

    def __init__(self):
        self.values, self.q = [], 0.5

    def step(self, value, q):
        if not isinstance(value, float):
            raise TypeError("approx_percentile_cont needs a number; context_value is text")
        self.values.append(value)
        self.q = q

    def finalize(self):
        values = sorted(self.values)
        return values[min(int(len(values) * self.q), len(values) - 1)] if values else None


def _rules() -> dict[str, dict]:
    return {a["name"]: a for a in json.loads(ALERTS.read_text())["alerts"]
            if isinstance(a, dict) and a.get("stream_name") == "_rumdata"}


def _fire(name: str, rows: list[dict]) -> list[tuple]:
    """rows: dicts keyed by COLUMNS (missing = NULL). Returns the rule's result rows."""
    db = sqlite3.connect(":memory:")
    db.create_aggregate("approx_percentile_cont", 2, _Percentile)
    db.execute(f'CREATE TABLE "_rumdata" ({", ".join(COLUMNS)})')
    db.executemany(f'INSERT INTO "_rumdata" VALUES ({", ".join("?" * len(COLUMNS))})',
                   [tuple(row.get(c) for c in COLUMNS) for row in rows])
    return db.execute(_rules()[name]["query_condition"]["sql"]).fetchall()


def _row(type_: str, session: str = "shopper", service: str = "grove-nursery", **cols) -> dict:
    return {"service": service, "type": type_, "session_id": session, **cols}


def _vitals(metric: str, value: int, n: int, service: str = "grove-nursery", session: str = "shopper") -> list[dict]:
    return [_row("action", session, service, action_target_name="web_vitals",
                 context_metric=metric, context_value=str(value))] * n


def _events(name: str, n: int, service: str = "grove-nursery", session: str = "shopper") -> list[dict]:
    return [_row("action", session, service, action_target_name=name)] * n


def _view(session: str, time_zone: str | None) -> list[dict]:
    return [_row("view", session, device_time_zone=time_zone)]


def _call(path: str, status: int, session: str = "shopper", host: str = NURSERY, **cols) -> list[dict]:
    cols.setdefault("resource_id", f"{session}{path}{status}")
    return [_row("resource", session, resource_url=host + path, resource_status_code=status, **cols)]


class RumRules(unittest.TestCase):
    def test_every_rum_rule_is_covered_and_fires_on_one_row(self):
        self.assertEqual(set(_rules()), {*VITALS, FUNNEL, REFUSAL, SILENT})
        for name, rule in _rules().items():
            with self.subTest(rule=name):
                self.assertEqual(rule["query_condition"]["type"], "sql")
                trig = rule["trigger_condition"]
                self.assertEqual((trig["operator"], trig["threshold"]), (">=", 1))


class WebVitals(unittest.TestCase):
    def _each(self):
        for name, (metric, limit) in VITALS.items():
            with self.subTest(rule=name):
                yield name, metric, limit

    def test_slow_p75_fires(self):
        for name, metric, limit in self._each():
            self.assertEqual(len(_fire(name, _vitals(metric, limit + 1, 20))), 1)

    def test_at_the_limit_does_not_fire(self):
        for name, metric, limit in self._each():
            self.assertEqual(_fire(name, _vitals(metric, limit, 20)), [])

    def test_too_few_visits_do_not_fire(self):
        for name, metric, limit in self._each():
            self.assertEqual(_fire(name, _vitals(metric, limit * 10, 19)), [])

    def test_a_few_slow_visits_do_not_fire(self):
        for name, metric, limit in self._each():
            rows = _vitals(metric, 1, 18) + _vitals(metric, limit * 10, 2)
            self.assertEqual(_fire(name, rows), [])

    def test_other_metrics_do_not_count(self):
        for name, _metric, limit in self._each():
            self.assertEqual(_fire(name, _vitals("TTFB", limit * 10, 50)), [])

    def test_tenants_are_judged_separately(self):
        for name, metric, limit in self._each():
            rows = _vitals(metric, 1, 100) + _vitals(metric, limit * 10, 20, "grove-goldberry")
            self.assertEqual([r[0] for r in _fire(name, rows)], ["grove-goldberry"])

    def test_synthetic_monitor_sessions_do_not_count(self):
        for name, metric, limit in self._each():
            slow_monitor = _view("monitor", "UTC") + _vitals(metric, limit * 10, 50, session="monitor")
            self.assertEqual(_fire(name, slow_monitor), [])
            shopper = _view("shopper", "America/New_York") + _vitals(metric, limit + 1, 20)
            self.assertEqual(len(_fire(name, slow_monitor + shopper)), 1)


class PurchaseDrop(unittest.TestCase):
    def test_five_checkouts_without_a_purchase_fires(self):
        self.assertEqual(_fire(FUNNEL, _events("begin_checkout", 5)), [("grove-nursery", 5, 0)])

    def test_four_checkouts_do_not_fire(self):
        self.assertEqual(_fire(FUNNEL, _events("begin_checkout", 4)), [])

    def test_one_purchase_clears_it(self):
        self.assertEqual(_fire(FUNNEL, _events("begin_checkout", 9) + _events("purchase", 1)), [])

    def test_another_tenants_purchase_does_not_hide_it(self):
        rows = _events("begin_checkout", 5) + _events("purchase", 1, "grove-goldberry")
        self.assertEqual([r[0] for r in _fire(FUNNEL, rows)], ["grove-nursery"])

    def test_synthetic_monitor_checkouts_do_not_count(self):
        monitors = _view("monitor", "UTC") + _events("begin_checkout", 50, session="monitor")
        self.assertEqual(_fire(FUNNEL, monitors), [])
        shoppers = _view("shopper", "America/Detroit") + _events("begin_checkout", 5)
        self.assertEqual(_fire(FUNNEL, monitors + shoppers), [("grove-nursery", 5, 0)])

    def test_a_synthetic_purchase_does_not_hide_a_real_drop(self):
        rows = _events("begin_checkout", 5) + _view("monitor", "UTC") + _events("purchase", 1, session="monitor")
        self.assertEqual(_fire(FUNNEL, rows), [("grove-nursery", 5, 0)])


class CheckoutRefusal(unittest.TestCase):
    """A shopper's browser got a 4xx/5xx on the nursery checkout path."""

    def test_the_12_31_incident_fires(self):
        # Three quote 400s from one shopper on www; each row arrives twice.
        rows = _view("shopper", "America/New_York") + [
            call for n in range(3) for call in 2 * _call(
                "/api/cart/quote", 400, host="https://www.atthegrovenursery.com", resource_id=f"r{n}")]
        self.assertEqual(_fire(REFUSAL, rows),
                         [("https://www.atthegrovenursery.com/api/cart/quote", 400, 1, 3)])

    def test_each_route_fires_on_4xx_and_5xx(self):
        for path in ("/api/cart/quote", "/api/checkout", "/api/checkout/session"):
            for status in (400, 422, 500, 502):
                with self.subTest(path=path, status=status):
                    self.assertEqual(_fire(REFUSAL, _call(path, status)), [(NURSERY + path, status, 1, 1)])

    def test_success_and_aborted_calls_do_not_fire(self):
        for status in (0, 200, 204, 302):
            with self.subTest(status=status):
                self.assertEqual(_fire(REFUSAL, _call("/api/cart/quote", status)), [])

    def test_the_checkout_hold_does_not_fire(self):
        # Hold on: the app answers 503 checkout_paused, the edge shows the browser 504.
        for path in ("/api/checkout", "/api/checkout/session", "/api/checkout?step=pay"):
            for status in (503, 504):
                with self.subTest(path=path, status=status):
                    self.assertEqual(_fire(REFUSAL, _call(path, status)), [])

    def test_the_hold_does_not_cover_the_quote_route(self):
        for status in (503, 504):
            with self.subTest(status=status):
                self.assertEqual(len(_fire(REFUSAL, _call("/api/cart/quote", status))), 1)

    def test_other_routes_do_not_fire(self):
        for path in ("/api/checkout/promo", "/api/cart/tiers", "/api/checkouts", "/checkout"):
            with self.subTest(path=path):
                self.assertEqual(_fire(REFUSAL, _call(path, 400)), [])

    def test_synthetic_monitor_sessions_do_not_fire(self):
        rows = _view("monitor", "UTC") + _call("/api/cart/quote", 400, session="monitor")
        self.assertEqual(_fire(REFUSAL, rows), [])
        self.assertEqual(len(_fire(REFUSAL, rows + _call("/api/cart/quote", 400))), 1)

    def test_other_storefronts_do_not_fire(self):
        rows = _call("/api/cart/quote", 400, host="https://goldberrygrove.farm", service="grove-goldberry")
        self.assertEqual(_fire(REFUSAL, rows), [])

    def test_it_looks_back_further_than_it_waits(self):
        trig = _rules()[REFUSAL]["trigger_condition"]
        self.assertLessEqual(trig["frequency"], 5)
        self.assertGreaterEqual(trig["period"], trig["frequency"])
        self.assertEqual(_rules()[REFUSAL]["context_attributes"]["severity"], "warning")


class RumSilent(unittest.TestCase):
    def test_no_nursery_events_fires(self):
        self.assertEqual(_fire(SILENT, []), [(0,)])
        self.assertEqual(_fire(SILENT, _events("view_item", 9, "grove-goldberry")), [(0,)])

    def test_any_nursery_event_keeps_it_quiet(self):
        self.assertEqual(_fire(SILENT, _view("monitor", "UTC")), [])

    def test_window_is_longer_than_the_longest_normal_gap(self):
        # Longest quiet stretch on prod in 12-21..01-01 was 5 hours.
        self.assertGreaterEqual(_rules()[SILENT]["trigger_condition"]["period"], 2 * 5 * 60)


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
