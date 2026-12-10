// Shared plumbing for the intercepted-API browser suites in this directory.
// Suites stay standalone scripts; this only resolves the target URL and
// screenshot location and captures open pages when a suite fails.
import { mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// A suite's own variable wins, then the shared WEB_TEST_URL, then its default.
export function baseUrl(suiteVariable, fallback) {
  return process.env[suiteVariable] || process.env.WEB_TEST_URL || fallback;
}

// A suite's own variable wins, then BROWSER_SCREENSHOTS/<suite>, then a temp dir.
export function screenshotDir(suite, suiteVariable) {
  const dir = (suiteVariable && process.env[suiteVariable])
    || join(process.env.BROWSER_SCREENSHOTS || join(tmpdir(), 'minecraft-ui-browser'), suite);
  mkdirSync(dir, { recursive: true });
  return dir;
}

// Screenshots every open page once, on the first failure, then lets it propagate.
// Also covers errors thrown inside route handlers, which surface as uncaught.
export function captureFailures(browser, suite) {
  let captured = false;
  const capture = async error => {
    if (captured) return;
    captured = true;
    const dir = screenshotDir(suite);
    let index = 0;
    for (const context of browser.contexts()) {
      for (const page of context.pages()) {
        index++;
        try {
          await page.screenshot({ path: join(dir, 'failure-' + index + '.png'), fullPage: true, timeout: 5000 });
        } catch (shotError) {
          console.error('failure screenshot ' + index + ' unavailable: ' + shotError.message);
        }
      }
    }
    console.error(suite + ' failed; screenshots of ' + index + ' open page(s) in ' + dir);
    if (error) console.error(error);
  };
  const fatal = async error => {
    await capture(error);
    process.exit(1);
  };
  process.on('uncaughtException', fatal);
  process.on('unhandledRejection', fatal);
  return capture;
}
