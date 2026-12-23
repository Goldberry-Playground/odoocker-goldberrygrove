// GOL-3414: `op item create|edit` parse piped stdin as a JSON item template.
// Stdin in GitHub Actions is a pipe, so without `</dev/null` they exit with
// "invalid JSON in piped input" (otto-writeback-verify run 51207449026).
// Every such command in a workflow must close stdin explicitly.
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const WORKFLOWS = fileURLToPath(new URL('../../.github/workflows/', import.meta.url));

/** Return { total, bad } for the `op item create|edit` commands in a workflow. */
export function scan(text) {
  const lines = text.split('\n');
  let total = 0;
  const bad = [];
  for (let i = 0; i < lines.length; i++) {
    if (/^\s*#/.test(lines[i]) || !/\bop item (create|edit)\b/.test(lines[i])) continue;
    const start = i;
    let cmd = lines[i];
    while (cmd.endsWith('\\') && i + 1 < lines.length) cmd = cmd.slice(0, -1) + lines[++i];
    total++;
    if (!/<\s*\/dev\/null\b/.test(cmd)) bad.push(start + 1);
  }
  return { total, bad };
}

// The scanner itself: catches the bug, accepts the fix, ignores comments.
assert.deepEqual(scan('op item create \\\n  "a=b" >/dev/null'), { total: 1, bad: [1] });
assert.deepEqual(scan('op item edit x \\\n  "a=b" >/dev/null </dev/null'), { total: 1, bad: [] });
assert.deepEqual(scan('# op item create x'), { total: 0, bad: [] });

let total = 0;
const failures = [];
for (const file of readdirSync(WORKFLOWS).filter((f) => /\.ya?ml$/.test(f))) {
  const result = scan(readFileSync(WORKFLOWS + file, 'utf8'));
  total += result.total;
  failures.push(...result.bad.map((line) => `${file}:${line}`));
}
assert.ok(total > 0, 'no `op item create|edit` found in any workflow: is the scan path right?');
assert.deepEqual(failures, [], 'these `op item` commands need `</dev/null` (CI stdin is a pipe)');
console.log(`ok: ${total} op item create/edit command(s) close stdin`);
