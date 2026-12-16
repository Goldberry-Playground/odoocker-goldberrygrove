#!/usr/bin/env python3
"""Regression test: grove-obs must not be able to fill its own disk again.

2026-12-16: the root disk hit 100% and OpenObserve stopped storing data. Beyla
span metrics, unrotated container logs and unlimited retention caused it, and the
data sat in a container layer with no volume. Static, no docker, stdlib only.

    python3 scripts/test_obs_disk_growth.py
"""

from __future__ import annotations

import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
COMPOSE = ROOT / "infra/terraform/environments/observability/compose"
OBS = COMPOSE / "docker-compose.obs.yml"


def _services(path: pathlib.Path) -> dict[str, str]:
    body = path.read_text().split("\nservices:\n", 1)[1]
    body = re.split(r"(?m)^\S", body, maxsplit=1)[0]
    parts = re.split(r"(?m)^  ([a-z0-9-]+):\n", body)
    return dict(zip(parts[1::2], parts[2::2]))


class ObsDiskGrowth(unittest.TestCase):
    def test_beyla_does_not_export_span_metrics(self):
        files = sorted(ROOT.glob("docker-compose*.yml"))
        seen = 0
        for path in files:
            for value in re.findall(r"^\s+BEYLA_OTEL_METRICS_FEATURES:(.*)$", path.read_text(), re.M):
                seen += 1
                self.assertEqual(value.strip(), "application", path.name)
        self.assertGreaterEqual(seen, 3)
        config = (ROOT / "otel/beyla-config.yml").read_text()
        self.assertNotRegex(config, r"(?m)^\s*-\s*application_span\b")

    def test_every_obs_container_rotates_its_log(self):
        for path in (OBS, COMPOSE / "docker-compose.discord.yml"):
            self.assertRegex(path.read_text(), r'max-size: "\d+m"')
            services = _services(path)
            self.assertTrue(services)
            for name, block in services.items():
                self.assertIn("logging: *default-logging", block, f"{path.name}:{name}")

    def test_openobserve_has_retention_and_a_volume(self):
        block = _services(OBS)["openobserve"]
        days = re.search(r'ZO_COMPACT_DATA_RETENTION_DAYS: "(\d+)"', block)
        self.assertIsNotNone(days)
        self.assertTrue(3 <= int(days.group(1)) <= 90)
        self.assertIn("- openobserve-data:/data\n", block)
        self.assertRegex(OBS.read_text(), r"(?m)^  openobserve-data:$")


if __name__ == "__main__":
    unittest.main()
