#!/usr/bin/env python3
"""Regression test: nursery browser tracking (RUM) stays switched on (GOL-2331).

No network, no terraform. grove-sites #1189 moved the tracker's settings to the
container's runtime env; nobody set them, so tracking was silently off from the
2026-11-05 promote until 2026-12-16. Every promote re-applies the app spec, so
each path that plans or applies prod must supply the token. Pinned:

  app-env        apps.tf emits every key the tracker needs, nursery only.
  token-required the token has no default, so an unmapped run fails.
  token-mapped   promote, plan guard and .env.op all load and map it.

    python3 scripts/test_nursery_rum_wired.py
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PROD = ROOT / "infra/terraform/environments/production"
REF = "op://Grove Prod/odoocker/OO_RUM_CLIENT_TOKEN"


class NurseryRum(unittest.TestCase):
    def test_app_env(self):
        apps = (PROD / "apps.tf").read_text()
        blocks = [b for b in re.findall(r'^      dynamic "env" \{\n.*?^      \}\n', apps, re.M | re.S)
                  if "nursery_rum_enabled" in b]
        self.assertEqual(len(blocks), 2)
        for block in blocks:
            self.assertIn('each.key == "nursery" && var.nursery_rum_enabled', block)
            self.assertIn('scope = "RUN_TIME"', block)
        text = "".join(blocks)
        for pattern in (r'RUM_ENABLED\s+= "true"', r'RUM_ENV\s+= "production"', r'TENANT_ID\s+= "nursery"',
                        r'OO_RUM_SITE\s+= "rum\.gatheringatthegrove\.com"', r'"OO_RUM_CLIENT_TOKEN"'):
            self.assertRegex(text, pattern)

    def test_token_required(self):
        text = (PROD / "variables.tf").read_text()
        block = re.search(r'^variable "oo_rum_client_token" \{\n.*?^\}\n', text, re.M | re.S).group(0)
        self.assertNotRegex(block, r"(?m)^  default\s*=")
        self.assertRegex(block, r"sensitive\s+= true")

    def test_token_mapped(self):
        for name in ("promote-storefronts", "prod-plan-guard"):
            with self.subTest(workflow=name):
                text = (ROOT / f".github/workflows/{name}.yml").read_text()
                self.assertRegex(text, rf"(?m)^\s+OO_RUM_CLIENT_TOKEN:\s+{re.escape(REF)}$")
                self.assertIn('echo "TF_VAR_oo_rum_client_token=$OO_RUM_CLIENT_TOKEN"', text)
        self.assertIn(f"TF_VAR_oo_rum_client_token={REF}\n", (PROD / ".env.op").read_text())


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
