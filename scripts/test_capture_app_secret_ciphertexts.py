#!/usr/bin/env python3
"""Tests for scripts/capture_app_secret_ciphertexts.py (GOL-4314).

No network, no terraform: every input is a temp file. Fake values only.
"""
import contextlib
import io
import json
import os
import stat
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import capture_app_secret_ciphertexts as cap  # noqa: E402

H1 = "a" * 64
H2 = "b" * 64
EV1 = "EV[1:fakekey:Y2lwaGVyLW9uZQ==]"
EV2 = "EV[1:fakekey:Y2lwaGVyLXR3bw==]"
PLAIN = "fake-plaintext-must-never-be-printed"


def app(name, envs, app_id="11111111-0000-0000-0000-000000000000"):
    return {"id": app_id, "spec": {"name": name, "services": [{"name": "web", "envs": envs}]}}


class CaptureTest(unittest.TestCase):
    def run_cli(self, fingerprints, names, apps):
        d = tempfile.mkdtemp()
        paths = {}
        for k, v in (("fp", fingerprints), ("names", names), ("apps", {"apps": apps})):
            paths[k] = os.path.join(d, k + ".json")
            with open(paths[k], "w") as f:
                json.dump(v, f)
        out = os.path.join(d, "out.json")
        so, se = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(so), contextlib.redirect_stderr(se):
            rc = cap.main(["--fingerprints", paths["fp"], "--app-names", paths["names"],
                           "--apps", paths["apps"], "--out", out])
        return rc, out, so.getvalue() + se.getvalue()

    def test_pairs_ev_with_hash_and_app_id(self):
        rc, out, log = self.run_cli(
            {"hub": {"ODOO_API_KEY": H1, "VALKEY_URL": H2}},
            {"hub": "grove-hub-qa"},
            [app("grove-hub-qa", [
                {"key": "ODOO_API_KEY", "value": EV1, "type": "SECRET"},
                {"key": "VALKEY_URL", "value": EV2, "type": "SECRET"},
                {"key": "GROVE_CACHE_NAMESPACE", "value": "hub"},
            ])],
        )
        self.assertEqual(rc, 0, log)
        with open(out) as f:
            got = json.load(f)
        self.assertEqual(got, {"hub": {
            "ODOO_API_KEY": {"ev": EV1, "sha256": H1, "app_id": "11111111-0000-0000-0000-000000000000"},
            "VALKEY_URL": {"ev": EV2, "sha256": H2, "app_id": "11111111-0000-0000-0000-000000000000"},
        }})
        self.assertEqual(stat.S_IMODE(os.stat(out).st_mode), 0o600)
        for secret in (EV1, EV2, H1, H2):
            self.assertNotIn(secret, log)

    def test_still_plaintext_fails_and_writes_nothing(self):
        rc, out, log = self.run_cli(
            {"nursery": {"ODOO_API_KEY": H1}},
            {"nursery": "grove-nursery-prod"},
            [app("grove-nursery-prod", [{"key": "ODOO_API_KEY", "value": PLAIN, "type": "GENERAL"}])],
        )
        self.assertEqual(rc, 1)
        self.assertFalse(os.path.exists(out))
        self.assertIn("nursery.ODOO_API_KEY", log)
        self.assertNotIn(PLAIN, log)

    def test_missing_app_and_unrendered_env_are_skipped(self):
        rc, out, log = self.run_cli(
            {"consult": {"ODOO_API_KEY": H1}, "hub": {"ODOO_API_KEY": H1, "VALKEY_URL": H2}},
            {"consult": "grove-consult-prod", "hub": "grove-hub-prod"},
            [app("grove-hub-prod", [{"key": "VALKEY_URL", "value": EV2, "type": "SECRET"}])],
        )
        self.assertEqual(rc, 0, log)
        with open(out) as f:
            got = json.load(f)
        self.assertEqual(list(got), ["hub"])
        self.assertEqual(list(got["hub"]), ["VALKEY_URL"])

    def test_service_env_wins_over_app_env(self):
        a = app("grove-ggg-qa", [{"key": "ODOO_API_KEY", "value": EV1, "type": "SECRET"}])
        a["spec"]["envs"] = [{"key": "ODOO_API_KEY", "value": PLAIN, "type": "GENERAL"}]
        rc, out, log = self.run_cli({"ggg": {"ODOO_API_KEY": H1}}, {"ggg": "grove-ggg-qa"}, [a])
        self.assertEqual(rc, 0, log)


if __name__ == "__main__":
    unittest.main()
