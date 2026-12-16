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


def _fire(name: str, rows: list[tuple]) -> list[tuple]:
    """rows: (service, event, metric, value). Returns the rule's result rows."""
    db = sqlite3.connect(":memory:")
    db.create_aggregate("approx_percentile_cont", 2, _Percentile)
    db.execute('CREATE TABLE "_rumdata" (service TEXT, type TEXT, action_target_name TEXT, '
               "context_metric TEXT, context_value TEXT)")
    db.executemany("INSERT INTO \"_rumdata\" VALUES (?, 'action', ?, ?, ?)", rows)
    return db.execute(_rules()[name]["query_condition"]["sql"]).fetchall()


def _vitals(metric: str, value: int, n: int, service: str = "grove-nursery") -> list[tuple]:
    return [(service, "web_vitals", metric, str(value))] * n


def _events(name: str, n: int, service: str = "grove-nursery") -> list[tuple]:
    return [(service, name, None, None)] * n


class RumRules(unittest.TestCase):
    def test_every_rum_rule_is_covered_and_fires_on_one_row(self):
        self.assertEqual(set(_rules()), {*VITALS, FUNNEL})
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


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
