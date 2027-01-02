#!/usr/bin/env python3
"""Every enabled OpenObserve alert must look at all of its data.

Until 2026-12-16 most rules ran every 60 minutes over a 1-10 minute window, so an
outage that started and ended between runs was never evaluated. A rule whose window
is shorter than its frequency has that blind spot.
"""

import json
import pathlib
import unittest

ALERTS = pathlib.Path(__file__).resolve().parent.parent / "openobserve" / "alerts.json"
OUTAGE = {
    "frontend-down-warning",
    "frontend-down-critical",
    "odoo-down-critical",
    "odoo-degraded-warning",
    "ghost-down-warning",
    "postgres-down-critical",
}


class AlertCadence(unittest.TestCase):
    def setUp(self):
        self.rules = {a["name"]: a for a in json.loads(ALERTS.read_text())["alerts"] if "name" in a}

    def test_window_covers_the_gap_between_runs(self):
        for name, rule in self.rules.items():
            if not rule["enabled"]:
                continue
            trig = rule["trigger_condition"]
            with self.subTest(name):
                self.assertEqual(trig["frequency_type"], "minutes")
                self.assertGreaterEqual(trig["period"], trig["frequency"])

    def test_outage_rules_run_every_five_minutes_and_ignore_single_blips(self):
        for name in OUTAGE:
            trig = self.rules[name]["trigger_condition"]
            with self.subTest(name):
                self.assertTrue(self.rules[name]["enabled"])
                self.assertLessEqual(trig["frequency"], 5)
                self.assertGreaterEqual(trig["threshold"], 3)

    def test_cost_budget_rules_compare_prod_usage_to_the_350_budget(self):
        # $350 a month before credits (GOL-4416); warning at 80%.
        for name, limit in (("cost-budget-warning", "280"), ("cost-budget-critical", "350")):
            rule = self.rules[name]
            conds = {c["column"]: c for c in rule["query_condition"]["conditions"]["and"]}
            with self.subTest(name):
                self.assertTrue(rule["enabled"])
                self.assertEqual(rule["stream_name"], "cost_account_month_to_date_usage")
                self.assertEqual((conds["value"]["operator"], conds["value"]["value"]), (">", limit))
                self.assertEqual((conds["env"]["operator"], conds["env"]["value"]), ("=", "prod"))
                # The bridge ships hourly: the window must hold a sample even
                # if one is late, and an overspend must not post every hour.
                self.assertGreaterEqual(rule["trigger_condition"]["period"], 120)
                self.assertGreaterEqual(rule["trigger_condition"]["silence"], 1440)

    def test_placeholder_conditions_stay_off(self):
        # "value > 0" on a cost stream is true on every sample.
        for name, rule in self.rules.items():
            if not name.startswith("cost-"):
                continue
            conds = rule["query_condition"]["conditions"]
            flat = conds.get("and", []) + conds.get("or", [])
            if any(c["column"] == "value" and c["operator"] == ">" and c["value"] == "0" for c in flat):
                with self.subTest(name):
                    self.assertFalse(rule["enabled"])

    def test_disabled_rules_say_why(self):
        for name, rule in self.rules.items():
            if not rule["enabled"]:
                with self.subTest(name):
                    self.assertTrue(rule.get("_disabled_reason"))


if __name__ == "__main__":
    unittest.main()
