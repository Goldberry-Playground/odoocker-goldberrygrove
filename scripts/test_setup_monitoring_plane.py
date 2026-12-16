#!/usr/bin/env python3
"""Regression tests for setup-monitoring.py's MONITORING_PLANE switch (GOL-2323).

`make monitoring-up` depends on `make monitoring-setup`, which runs
setup-monitoring.py. On the prod Odoo droplet (the APP plane) that script used
to wait 120s for a Keep backend that does not exist there -- grove-obs-fw admits
:8080 from admin IPs only (ADR-010) -- then `sys.exit(1)`, so the prod synthetic
runner could never be brought up by the documented command. The obs-plane
deploy on grove-obs owns the Keep bootstrap (GOL-2329).

No network. The real module is imported from its hyphenated filename and the
side-effecting steps are replaced with recorders, so what is asserted is the
step sequence main() actually drives:

  obs-plane-is-default       no MONITORING_PLANE -> waits for OO AND Keep,
                             bootstraps both (unchanged behaviour).
  app-plane-skips-keep       MONITORING_PLANE=app -> waits for OO only, OO
                             objects still upserted, NO Keep call of any kind.
  app-plane-needs-no-keep    with KEEP_WEBHOOK_TOKEN unset the app plane still
                             completes, running the REAL oo_bootstrap(): the
                             token is only required when KEEP_EVENT_URL names a
                             destination to attach it to (GOL-3308 found the
                             earlier version of this test stubbed oo_bootstrap
                             and so never exercised the require_env that made
                             the prod bring-up exit 1 in Step 3).
  obs-plane-still-needs-key  with KEEP_EVENT_URL set, a missing
                             KEEP_WEBHOOK_TOKEN is still a hard error (exit 1)
                             -- the fix must not silently drop the header.
  bad-plane-is-config-error  MONITORING_PLANE=typo exits 1 before any wait.
  render-keeps-plane         the go-live `env | grep -E` render filter passes
                             MONITORING_ through, else the plane is dropped.
  prod-env-declares-app      scripts/prod-monitoring.env.op pins
                             MONITORING_PLANE="app" and OPENOBSERVE_BASE_URL on
                             grove-obs's private address (10.132.23.199:5080),
                             the two values the prod bring-up depends on.
  app-plane-dest-skip        app plane: an unset KEEP_EVENT_URL logs "owned by
                             the obs-plane deploy", not a ⚠ (obs still warns).

AppPlaneDeployTests (prod faults after the 2026-11-03 redeploy, #977):
  collector-gid              otel-collector group_add is ${DOCKER_GID:-988},
                             not the QA-only literal 988 (app-plane + apm).
  runner-monitors-mount      app-plane runner bind-mounts monitors.json.
  nursery-ghost-skipped      prod env.op leaves GHOST_URL_NURSERY unset.

    python3 scripts/test_setup_monitoring_plane.py
"""

from __future__ import annotations

import importlib.util
import os
import re
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "setup-monitoring.py"
ENV_OP = HERE / "prod-monitoring.env.op"


def load_module():
    spec = importlib.util.spec_from_file_location("setup_monitoring", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


class PlaneTests(unittest.TestCase):
    def setUp(self) -> None:
        self.mod = load_module()
        self.calls: list[str] = []
        m = self.mod
        m._log = lambda *_a, **_k: None  # keep test output clean

        def rec(name):
            def _f(*_a, **_k):
                self.calls.append(name)
                return {"url": "http://example.invalid"} if name == "oo_bootstrap" else None
            return _f

        self._orig_oo_bootstrap = m.oo_bootstrap
        m.wait_for = lambda url, _s, *, name: self.calls.append(f"wait:{name}")
        for fn in ("maybe_seed_canary", "oo_bootstrap", "oo_bootstrap_alerts",
                   "oo_bootstrap_dashboards", "keep_bootstrap_providers",
                   "keep_bootstrap_workflows"):
            setattr(m, fn, rec(fn))
        self._env = dict(os.environ)
        for k in ("MONITORING_PLANE", "KEEP_WEBHOOK_TOKEN", "KEEP_BASE_URL", "KEEP_EVENT_URL"):
            os.environ.pop(k, None)

    def _real_oo_bootstrap(self) -> list[dict]:
        """Swap the oo_bootstrap recorder for the real function with its HTTP
        layer stubbed, returning the list of request bodies it would send."""
        m = self.mod
        sent: list[dict] = []
        m.oo_bootstrap = self._orig_oo_bootstrap  # same module globals as the stubs below
        m.oo_auth = lambda: ("root@example.invalid", "x")
        m.oo_upsert_template = lambda tmpl: sent.append({"template": tmpl})
        m.oo_upsert_destination = lambda dest: sent.append({"destination": dest})
        return sent

    def tearDown(self) -> None:
        os.environ.clear()
        os.environ.update(self._env)

    def test_obs_plane_is_default(self) -> None:
        self.mod.main()
        self.assertEqual(self.calls, [
            "wait:OpenObserve", "wait:Keep",
            "maybe_seed_canary", "oo_bootstrap", "oo_bootstrap_alerts", "oo_bootstrap_dashboards",
            "keep_bootstrap_providers", "keep_bootstrap_workflows",
        ])

    def test_app_plane_skips_keep(self) -> None:
        os.environ["MONITORING_PLANE"] = "app"
        self.mod.main()
        self.assertEqual(self.calls, [
            "wait:OpenObserve",
            "maybe_seed_canary", "oo_bootstrap", "oo_bootstrap_alerts", "oo_bootstrap_dashboards",
        ])
        self.assertFalse(any("Keep" in c or "keep" in c for c in self.calls))

    def test_app_plane_needs_no_keep_secrets(self) -> None:
        os.environ["MONITORING_PLANE"] = "app"
        self.assertNotIn("KEEP_WEBHOOK_TOKEN", os.environ)
        self.assertNotIn("KEEP_EVENT_URL", os.environ)
        sent = self._real_oo_bootstrap()
        # The REAL oo_bootstrap must run to completion: no SystemExit from
        # require_env("KEEP_WEBHOOK_TOKEN"), and the steps AFTER it still fire.
        self.mod.main()
        self.assertEqual(self.calls, [
            "wait:OpenObserve",
            "maybe_seed_canary", "oo_bootstrap_alerts", "oo_bootstrap_dashboards",
        ])
        # Template still upserted; destination handed over url-less (the
        # upsert helper SKIPs it) and WITHOUT a fabricated X-API-KEY header.
        self.assertEqual([list(d)[0] for d in sent], ["template", "destination"])
        dest = sent[1]["destination"]
        self.assertEqual(dest.get("url"), "")
        self.assertNotIn("X-API-KEY", dest.get("headers", {}))

    def test_obs_plane_with_event_url_still_requires_token(self) -> None:
        os.environ["KEEP_EVENT_URL"] = "http://203.0.113.10:8080/alerts/event?provider_id=openobserve"
        self.assertNotIn("KEEP_WEBHOOK_TOKEN", os.environ)
        self._real_oo_bootstrap()
        with self.assertRaises(SystemExit) as cm:
            self.mod.main()
        self.assertEqual(cm.exception.code, 1)
        self.assertNotIn("oo_bootstrap_alerts", self.calls)

    def test_obs_plane_with_event_url_and_token_attaches_header(self) -> None:
        os.environ["KEEP_EVENT_URL"] = "http://203.0.113.10:8080/alerts/event?provider_id=openobserve"
        os.environ["KEEP_WEBHOOK_TOKEN"] = "unit-test-token"
        sent = self._real_oo_bootstrap()
        self.mod.main()
        dest = sent[1]["destination"]
        self.assertEqual(dest["url"], os.environ["KEEP_EVENT_URL"])
        self.assertEqual(dest["headers"]["X-API-KEY"], "unit-test-token")

    def test_bad_plane_is_config_error(self) -> None:
        os.environ["MONITORING_PLANE"] = "prod"
        with self.assertRaises(SystemExit) as cm:
            self.mod.main()
        self.assertEqual(cm.exception.code, 1)
        self.assertNotIn("wait:Keep", self.calls)

    def test_prod_env_declares_app_plane(self) -> None:
        text = ENV_OP.read_text()
        live = [ln for ln in text.splitlines() if ln and not ln.lstrip().startswith("#")]
        self.assertIn('MONITORING_PLANE="app"', live)
        base = [ln for ln in live if ln.startswith("OPENOBSERVE_BASE_URL=")]
        self.assertEqual(len(base), 1, "exactly one OPENOBSERVE_BASE_URL")
        self.assertRegex(base[0], re.escape('OPENOBSERVE_BASE_URL="http://10.132.23.199:5080"'))
        # the app plane must not ALSO try to render Keep secrets
        self.assertFalse(any(ln.startswith("KEEP_WEBHOOK_TOKEN=") for ln in live))

    def test_render_filter_keeps_monitoring_plane(self) -> None:
        """The go-live render pipes `env` through a prefix grep; MONITORING_
        must be in it or the droplet's .env.monitoring silently drops the
        plane and the default (obs) waits on Keep again."""
        runbook = (HERE.parent / "docs" / "RUNBOOK-prod-synthetics-golive.md").read_text()
        for src, text in (("runbook", runbook), ("env.op", ENV_OP.read_text())):
            filters = re.findall(r'grep -E "\^\(([A-Z|]+)\)_"', text)
            self.assertTrue(filters, f"{src}: render grep not found")
            for f in filters:
                self.assertIn("MONITORING", f.split("|"), f"{src}: {f}")

    def _logged(self) -> list[str]:
        lines: list[str] = []
        self.mod._log = lambda msg="", *_a, **_k: lines.append(str(msg))
        return lines

    def test_app_plane_destination_skip_is_not_a_warning(self) -> None:
        """The obs-plane deploy owns the Keep destination in the shared
        OpenObserve, so on the app plane an unset KEEP_EVENT_URL is expected:
        the skip must not read as a fault in the prod bring-up log."""
        os.environ["MONITORING_PLANE"] = "app"
        lines = self._logged()
        self.mod.oo_upsert_destination({"name": "keep"})
        self.assertTrue(any("owned by the obs-plane deploy" in ln for ln in lines), lines)
        self.assertFalse(any("⚠" in ln for ln in lines), lines)

    def test_obs_plane_destination_skip_still_warns(self) -> None:
        lines = self._logged()
        self.mod.oo_upsert_destination({"name": "keep"})
        self.assertTrue(any("⚠" in ln and "KEEP_EVENT_URL unset" in ln for ln in lines), lines)


class AlertUpsertTests(unittest.TestCase):
    """OO's v2 PUT keeps an alert's stream (11-03: the RED rules moved from
    _max to _bucket, and the live rules still listed _max after a deploy)."""

    def setUp(self) -> None:
        self.mod = m = load_module()
        m._log = lambda *_a, **_k: None
        m.oo_auth = lambda: ("root@example.invalid", "x")
        m.oo_existing_alert_ids = lambda: {"r": "id-1"}
        self.calls: list[tuple[str, str]] = []
        self.live = {"stream_type": "metrics", "stream_name": "old_stream"}

        def http(method, url, body=None, auth=None):
            self.calls.append((method, url.rsplit("/", 1)[-1]))
            if method == "GET":
                return (200, {"alert": self.live}) if self.live else (500, None)
            return 200, {}
        m.http_request = http

    def _upsert(self, stream: str) -> list[tuple[str, str]]:
        alerts = {"alerts": [{"name": "r", "stream_type": "metrics", "stream_name": stream}]}
        self.mod.OPENOBSERVE_DIR = Path(self._tmp(alerts))
        self.mod.oo_bootstrap_alerts(True)
        return [c for c in self.calls if c[0] != "GET"]

    def _tmp(self, alerts: dict) -> str:
        import json
        import tempfile
        d = tempfile.mkdtemp()
        (Path(d) / "alerts.json").write_text(json.dumps(alerts))
        return d

    def test_same_stream_updates_in_place(self) -> None:
        self.assertEqual(self._upsert("old_stream"), [("PUT", "id-1")])

    def test_stream_change_recreates(self) -> None:
        self.assertEqual(self._upsert("new_stream"), [("DELETE", "id-1"), ("POST", "alerts")])

    def test_unreadable_live_alert_is_not_deleted(self) -> None:
        self.live = None
        self.assertEqual(self._upsert("new_stream"), [("PUT", "id-1")])


REPO = HERE.parent
APP_PLANE = REPO / "docker-compose.monitoring.app-plane.yml"
APM = REPO / "docker-compose.apm.yml"


def _service_block(compose: str, service: str) -> str:
    """Text of one top-level service (indent-2 key) in a compose file, enough to
    assert on without a YAML dependency in CI."""
    m = re.search(rf"^  {re.escape(service)}:\n(.*?)(?=^  \S|\Z)", compose, re.M | re.S)
    if not m:
        raise AssertionError(f"service {service} not found")
    return m.group(1)


class AppPlaneDeployTests(unittest.TestCase):
    """Prod app-plane faults found after the 2026-11-03 redeploy (#977)."""

    def test_collector_docker_gid_is_parameterized(self) -> None:
        """988 is the QA droplet's docker.sock group (GOL-335); prod's differs,
        and a docker_stats receiver that can't open the socket crashloops the
        whole collector. The gid must come from DOCKER_GID, defaulting to 988."""
        for path in (APP_PLANE, APM):
            block = _service_block(path.read_text(), "otel-collector")
            gids = re.findall(r"group_add:\n((?:\s+(?:#|- ).*\n)+)", block)
            self.assertTrue(gids, f"{path.name}: no group_add on otel-collector")
            entries = re.findall(r'^\s+- "?([^"\n]+?)"?$', gids[0], re.M)
            self.assertEqual(entries, ["${DOCKER_GID:-988}"], f"{path.name}: {entries}")

    def test_app_plane_runner_mounts_monitors_json(self) -> None:
        """The runner image is built from ./synthetic only, so probes.py finds
        monitors.json only via the bind mount (as the obs-plane compose does).
        Without it probes.emit raised FileNotFoundError every run."""
        block = _service_block(APP_PLANE.read_text(), "synthetic-runner")
        self.assertIn("./openobserve/monitors.json:/app/monitors.json:ro", block)
        self.assertTrue((REPO / "openobserve" / "monitors.json").is_file())

    def test_prod_env_skips_nursery_ghost_until_it_has_posts(self) -> None:
        """The nursery Ghost has no published posts, so ghost-content [nursery]
        failed `posts count > 0` every minute. run.py skips a tenant with no
        GHOST_URL_<TENANT>; re-enable it once the blog has a post."""
        live = [ln for ln in ENV_OP.read_text().splitlines()
                if ln and not ln.lstrip().startswith("#")]
        self.assertFalse(any(ln.startswith("GHOST_URL_NURSERY=") for ln in live))
        self.assertTrue(any(ln.startswith("GHOST_URL_GOLDBERRY=") for ln in live))

    def test_app_plane_do_bridges_are_inert_by_default(self) -> None:
        """GOL-3802 C0: the bridges are pre-staged on prod before the monitoring
        DO token exists, so both must default off and build from the repo."""
        compose = APP_PLANE.read_text()
        for service, flag, ctx in (
            ("cost-bridge", "COST_BRIDGE_ENABLED", "cost"),
            ("do-metrics-bridge", "DO_METRICS_ENABLED", "do-metrics"),
        ):
            block = _service_block(compose, service)
            self.assertIn(f"{flag}: ${{{flag}:-false}}", block)
            self.assertIn("DO_API_TOKEN: ${DO_API_TOKEN:-}", block)
            self.assertIn(f"context: ./{ctx}", block)
            self.assertTrue((REPO / ctx / "Dockerfile").is_file())

    def test_prod_env_render_keeps_do_vars(self) -> None:
        """The render filter dropped DO_API_TOKEN / DO_METRICS_ENABLED, so the
        bridges would come up with no token even once the op ref exists."""
        m = re.search(r'grep -E "\^\(([^)]*)\)_"', ENV_OP.read_text())
        self.assertIsNotNone(m)
        self.assertIn("DO", m.group(1).split("|"))


if __name__ == "__main__":
    unittest.main(verbosity=2 if "-v" in sys.argv else 1)
