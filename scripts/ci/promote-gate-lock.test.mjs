#!/usr/bin/env node
// Regression test for GOL-2841: the promote approval gate must not hold the
// terraform-production lock.
//
// A GitHub run holds its concurrency group the whole time it sits `waiting` on
// an Environment approval. With the lock at workflow level, one unapproved
// "Promote storefronts to production" dispatch wedged prod-plan-guard's
// `prod-plan` job (same group) on every open prod-TF PR, indefinitely.
//
// The fixed shape, asserted here as text (no YAML dependency in CI):
//   - no workflow-level `concurrency:`
//   - `gate` carries `environment: production` and NO concurrency
//   - `promote` needs `gate`, carries NO `environment:` (a second one would ask
//     for a second approval), and holds the terraform-production lock itself
//   - prod-plan-guard still uses the same group, so plan and apply serialize.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const read = (p) =>
  readFileSync(new URL(`../../.github/workflows/${p}`, import.meta.url), "utf8");

// Text of one top-level key (`^key:` up to the next column-0 key).
function topLevel(text, key) {
  const m = text.match(new RegExp(`^${key}:.*\\n((?:[ #].*\\n|\\n)*)`, "m"));
  return m ? m[1] : null;
}

// Text of one job under `jobs:` (`^  name:` up to the next 2-space key).
function job(text, name) {
  const jobs = topLevel(text, "jobs");
  assert.ok(jobs, "workflow has no jobs: block");
  const m = jobs.match(new RegExp(`^  ${name}:\\n((?:(?:    .*|\\s*#.*|)\\n)*)`, "m"));
  assert.ok(m, `job ${name} not found`);
  return m[1];
}

const promote = read("promote-storefronts.yml");
const LOCK = /^\s+concurrency:\s*\n(?:\s+#.*\n)*\s+group: terraform-production\s*\n\s+cancel-in-progress: false/m;

test("no workflow-level concurrency (would be held while awaiting approval)", () => {
  assert.equal(topLevel(promote, "concurrency"), null);
});

test("gate job carries the production approval and no lock", () => {
  const gate = job(promote, "gate");
  assert.match(gate, /^    environment: production\s*$/m);
  assert.doesNotMatch(gate, /concurrency:/);
});

test("promote job needs gate, has no environment, and holds the lock", () => {
  const p = job(promote, "promote");
  assert.match(p, /^    needs: \[prepare, gate\]\s*$/m);
  assert.doesNotMatch(p, /^    environment:/m);
  assert.match(p, LOCK);
});

test("prod-plan-guard still serializes on the same group", () => {
  assert.match(job(read("prod-plan-guard.yml"), "prod-plan"), LOCK);
});
