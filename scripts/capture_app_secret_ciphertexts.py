#!/usr/bin/env python3
"""Capture App Platform EV[...] ciphertexts for Terraform (GOL-4314).

After an apply that set the storefront secret envs to type SECRET, App Platform
holds each one as an encrypted ``EV[...]`` value. This script pairs each live
EV with the sha256 of the plaintext Terraform sent (the
``app_secret_fingerprints`` output) and writes the JSON that
``var.app_secret_ciphertexts`` expects:

    {"hub": {"ODOO_API_KEY": {"ev": "EV[...]", "sha256": "<hex>", "app_id": "<uuid>"}}, ...}

Store that JSON in 1Password; Terraform then sends the EVs back and the plan is
clean (see infra/terraform/environments/<env>/secret-envs.tf).

Run it RIGHT AFTER an apply, from the same inputs: the hashes come from the
plaintext Terraform has now, the EVs from what the apps hold now, and the two
only belong together if nothing changed in between.

Usage (from the env dir's usual `op run` wrapper, so terraform can read state
and DIGITALOCEAN_TOKEN is set):

    op run --env-file=.env.op -- \\
      python3 ../../../../scripts/capture_app_secret_ciphertexts.py \\
        --tf-dir . --out /tmp/app-secret-ciphertexts.json

Never prints a value, a ciphertext, or a hash: only key names and counts. The
output file is written 0600. Exit 1 when an expected key is not yet SECRET on
its app (nothing is written).

Offline/test mode: ``--fingerprints FILE --app-names FILE --apps FILE`` read the
two terraform outputs and the GET /v2/apps body from files instead.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import urllib.request

DO_APPS_URL = "https://api.digitalocean.com/v2/apps?per_page=200"


def tf_output(tf_dir: str, name: str) -> dict:
    out = subprocess.run(
        ["terraform", f"-chdir={tf_dir}", "output", "-json", name],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return json.loads(out)


def fetch_apps(token: str) -> list:
    req = urllib.request.Request(
        DO_APPS_URL,
        headers={"Authorization": f"Bearer {token}", "User-Agent": "grove-capture-ciphertexts/1"},
    )
    with urllib.request.urlopen(req, timeout=30) as resp:  # noqa: S310 (fixed https URL)
        return json.load(resp).get("apps") or []


def live_envs(app: dict) -> dict:
    """env key -> env dict; service-level envs win over app-level ones."""
    envs = {}
    for e in (app.get("spec") or {}).get("envs") or []:
        envs[e["key"]] = e
    for svc in (app.get("spec") or {}).get("services") or []:
        for e in svc.get("envs") or []:
            envs[e["key"]] = e
    return envs


def build(fingerprints: dict, app_names: dict, apps: list) -> tuple[dict, list[str]]:
    by_name = {(a.get("spec") or {}).get("name"): a for a in apps}
    result: dict = {}
    problems: list[str] = []
    for app_key, keys in sorted(fingerprints.items()):
        name = app_names.get(app_key)
        app = by_name.get(name)
        if app is None:
            # consult is count-gated; a missing app has nothing to capture.
            print(f"skip {app_key}: no live app named {name!r}")
            continue
        envs = live_envs(app)
        captured = 0
        for env_key, digest in sorted(keys.items()):
            env = envs.get(env_key)
            if env is None:
                continue  # conditional env not rendered on this app
            value = env.get("value") or ""
            if env.get("type") != "SECRET" or not value.startswith("EV["):
                problems.append(f"{app_key}.{env_key} is not SECRET/EV[ on {name}")
                continue
            result.setdefault(app_key, {})[env_key] = {
                "ev": value,
                "sha256": digest,
                "app_id": app["id"],
            }
            captured += 1
        print(f"{app_key} ({name}): captured {captured} key(s)")
    return result, problems


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--tf-dir", help="terraform env dir to read outputs from")
    p.add_argument("--fingerprints", help="file with `terraform output -json app_secret_fingerprints`")
    p.add_argument("--app-names", help="file with `terraform output -json storefront_app_names`")
    p.add_argument("--apps", help="file with the GET /v2/apps body (default: call the API)")
    p.add_argument("--out", required=True, help="where to write the JSON (mode 0600)")
    args = p.parse_args(argv)

    if args.tf_dir:
        fingerprints = tf_output(args.tf_dir, "app_secret_fingerprints")
        app_names = tf_output(args.tf_dir, "storefront_app_names")
    elif args.fingerprints and args.app_names:
        with open(args.fingerprints) as f:
            fingerprints = json.load(f)
        with open(args.app_names) as f:
            app_names = json.load(f)
    else:
        p.error("give --tf-dir, or both --fingerprints and --app-names")

    if args.apps:
        with open(args.apps) as f:
            body = json.load(f)
        apps = body.get("apps", []) if isinstance(body, dict) else body
    else:
        token = os.environ.get("DIGITALOCEAN_TOKEN") or os.environ.get("TF_VAR_do_token")
        if not token:
            p.error("set DIGITALOCEAN_TOKEN (or TF_VAR_do_token), or pass --apps")
        apps = fetch_apps(token)

    result, problems = build(fingerprints, app_names, apps)
    if problems:
        for msg in problems:
            print(f"ERROR {msg}", file=sys.stderr)
        print("Nothing written. Apply with storefront_secret_envs = true first.", file=sys.stderr)
        return 1

    fd = os.open(args.out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(result, f, separators=(",", ":"), sort_keys=True)
    total = sum(len(v) for v in result.values())
    print(f"wrote {total} ciphertext(s) for {len(result)} app(s) to {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
