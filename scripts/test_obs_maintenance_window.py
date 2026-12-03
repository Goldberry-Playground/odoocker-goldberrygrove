#!/usr/bin/env python3
"""Tests for scripts/obs-maintenance-window.sh (deploy-window alert mute).

No real Keep: a throwaway HTTP server on 127.0.0.1 plays Keep's
`POST /maintenance` and records what the script sent. Stdlib only.

Properties:
  cel-escapes-keep-rewrite  the window's CEL is `severity in ["warning"]`.
                            Keep 0.54.1 rewrites `severity == "warning"` to
                            `severity == 3` and then compares it to the STRING
                            severity -> CEL type error -> "no match" -> a window
                            that mutes nothing (found live 2026-12-02). This
                            pins the form that actually matches.
  warnings-only             the CEL names warning and nothing else, so
                            criticals keep paging during a deploy.
  drops-not-suppresses      suppress=false: Keep DROPS matching events before
                            workflows run. suppress=true keeps them and the
                            Discord workflow (CEL on severity) would still fire.
  duration                  minutes -> duration_seconds; bounds 1..120 enforced.
  key-in-header             X-API-KEY reaches Keep.
  reason-json-safe          quotes/`$`/backslashes in the reason cannot break
                            the hand-built JSON body.
  fail-open                 unreachable Keep, non-2xx, or no key => exit 0 with
                            a WARNING (a promote must never block on muting);
                            OBS_MUTE_STRICT=1 turns those into exit 1.
"""
import http.server
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "obs-maintenance-window.sh")
FAILURES = []


def check(name, cond, detail=""):
    if cond:
        print(f"  ok   {name}")
    else:
        print(f"  FAIL {name} {detail}")
        FAILURES.append(name)


class FakeKeep:
    def __init__(self, status=200):
        self.requests = []
        outer = self

        class H(http.server.BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                outer.requests.append(
                    {"path": self.path, "key": self.headers.get("X-API-KEY"),
                     "body": body.decode()})
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(json.dumps(
                    {"id": 7, "end_time": "2026-12-02T14:30:00"}).encode())

            def log_message(self, *a):
                pass

        self.server = http.server.HTTPServer(("127.0.0.1", 0), H)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()


def run(*args, url, token="test-key", extra=None, path=None):
    env = dict(os.environ)
    env.update(KEEP_API_URL=url, KEEP_WEBHOOK_TOKEN=token)
    env.pop("OBS_MUTE_STRICT", None)
    if path is not None:
        env["PATH"] = path
    if extra:
        env.update(extra)
    return subprocess.run(["bash", SCRIPT, *args], env=env,
                          capture_output=True, text=True, timeout=60)


def free_port_url():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()  # nothing listens here now
    return f"http://127.0.0.1:{port}"


def test_happy_path_body():
    k = FakeKeep()
    try:
        r = run("30", "modules promote 1a2b3c4d5e6f", url=k.url)
        check("happy-exit-0", r.returncode == 0, r.stderr)
        check("happy-one-request", len(k.requests) == 1, str(k.requests))
        req = k.requests[0]
        check("happy-path", req["path"] == "/maintenance", req["path"])
        check("key-in-header", req["key"] == "test-key")
        body = json.loads(req["body"])
        check("cel-escapes-keep-rewrite", body["cel_query"] == 'severity in ["warning"]',
              body["cel_query"])
        check("warnings-only", "critical" not in body["cel_query"]
              and "high" not in body["cel_query"])
        check("drops-not-suppresses", body["suppress"] is False and body["enabled"] is True)
        check("duration", body["duration_seconds"] == 1800, str(body["duration_seconds"]))
        check("start-time-utc", body["start_time"].endswith("Z"), body["start_time"])
        check("name-carries-reason", "modules promote 1a2b3c4d5e6f" in body["name"], body["name"])
        check("prints-window-id", "window_id=7" in r.stdout, r.stdout)
        check("key-never-printed", "test-key" not in r.stdout + r.stderr)
    finally:
        k.close()


def test_reason_json_safe():
    k = FakeKeep()
    try:
        r = run("5", 'evil" $(id) \\ `x`', url=k.url)
        check("reason-exit-0", r.returncode == 0, r.stderr)
        try:
            body = json.loads(k.requests[0]["body"])
            ok = all(c not in body["name"] for c in '"$\\`()')
        except (ValueError, IndexError) as e:
            ok, body = False, str(e)
        check("reason-json-safe", ok, str(body))
    finally:
        k.close()


def test_bounds():
    for bad in ("0", "121", "abc", "-5", ""):
        r = run(bad, "x", url="http://127.0.0.1:9")
        check(f"bounds-reject[{bad}]", r.returncode == 2, f"rc={r.returncode}")
    r = run("30", url="http://127.0.0.1:9")
    check("usage-needs-two-args", r.returncode == 2, f"rc={r.returncode}")


def test_fail_open_unreachable():
    url = free_port_url()
    r = run("30", "x", url=url)
    check("unreachable-exit-0", r.returncode == 0, f"rc={r.returncode}")
    check("unreachable-warns", "alert mute NOT opened" in r.stderr, r.stderr)
    r = run("30", "x", url=url, extra={"OBS_MUTE_STRICT": "1"})
    check("unreachable-strict-exit-1", r.returncode == 1, f"rc={r.returncode}")


def test_fail_open_http_error():
    k = FakeKeep(status=401)
    try:
        r = run("30", "x", url=k.url)
        check("http-401-exit-0", r.returncode == 0, f"rc={r.returncode}")
        check("http-401-warns", "HTTP 401" in r.stderr, r.stderr)
    finally:
        k.close()


def test_fail_open_no_key():
    # A stub `op` that "succeeds" with empty output -- the 1Password
    # desktop-integration failure mode this script must treat as no key.
    k = FakeKeep()
    d = tempfile.mkdtemp()
    try:
        with open(os.path.join(d, "op"), "w") as fh:
            fh.write("#!/bin/sh\nexit 0\n")
        os.chmod(os.path.join(d, "op"), 0o755)
        r = run("30", "x", url=k.url, token="",
                path=d + os.pathsep + os.environ["PATH"])
        check("no-key-exit-0", r.returncode == 0, f"rc={r.returncode}")
        check("no-key-warns", "no Keep API key" in r.stderr, r.stderr)
        check("no-key-sends-nothing", k.requests == [], str(k.requests))
    finally:
        k.close()


def main():
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for t in tests:
        print(t.__name__)
        t()
    print()
    if FAILURES:
        print(f"FAILED: {len(FAILURES)} check(s): {', '.join(FAILURES)}")
        return 1
    print("all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
