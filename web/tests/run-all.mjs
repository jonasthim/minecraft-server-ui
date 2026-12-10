// Runs every intercepted-API browser suite in this directory, one at a time,
// against an already-running web server, and fails if any suite fails.
// WEB_TEST_URL=http://127.0.0.1:4173 BROWSER_SCREENSHOTS=/tmp/shots node web/tests/run-all.mjs
import { spawnSync } from 'node:child_process';
import { readdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

if (!process.env.WEB_TEST_URL) {
  console.error('WEB_TEST_URL must name the running web server, e.g. http://127.0.0.1:4173');
  process.exit(2);
}
const here = dirname(fileURLToPath(import.meta.url));
const only = process.argv.slice(2);
const suites = readdirSync(here)
  .filter(name => name.endsWith('.mjs') && name !== 'support.mjs' && name !== 'run-all.mjs')
  .filter(name => only.length === 0 || only.includes(name.replace(/\.mjs$/, '')))
  .sort();
const results = [];
for (const suite of suites) {
  const started = Date.now();
  console.log('::group::' + suite);
  const run = spawnSync(process.execPath, [join(here, suite)], { stdio: 'inherit', timeout: 10 * 60 * 1000 });
  console.log('::endgroup::');
  const status = run.status === 0 ? 'pass' : 'FAIL';
  results.push({ suite, status, seconds: Math.round((Date.now() - started) / 1000) });
  console.log(status + ' ' + suite + (run.error ? ' (' + run.error.message + ')' : ''));
}
console.table(results);
process.exit(results.every(result => result.status === 'pass') ? 0 : 1);
