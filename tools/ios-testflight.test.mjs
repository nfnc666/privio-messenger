import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const workflow = readFileSync(new URL('../.github/workflows/ios-testflight.yml', import.meta.url), 'utf8');

test('native framework metadata is corrected before building and checked before upload', () => {
  const configure = workflow.indexOf('--configure "$FLUTTER_ROOT"');
  assert.ok(configure > 0 && configure < workflow.indexOf('- run: flutter pub get'));
  const verify = workflow.indexOf('tools/ios_native_assets.py --verify');
  assert.ok(verify > 0 && verify < workflow.indexOf('- name: Upload to TestFlight'));
  execFileSync('python3', [new URL('./test_ios_native_assets.py', import.meta.url).pathname], { stdio: 'pipe' });
});

/**
 * The upload step, and the reason it has a clock on it.
 *
 * `altool` retries a failing gateway by itself and does not stop. On run 56 it
 * sat against an App Store Connect answering HTML "Bad Gateway" for 72 minutes
 * and what ended it was the job timeout — long after the build had succeeded
 * and the .ipa was in the artifacts. These assertions are about the shape of
 * the guard rather than its wording, so the step cannot quietly lose it.
 */
test('the upload cannot outlive its own step', () => {
  const step = workflow.slice(workflow.indexOf('- name: Upload to TestFlight'));
  assert.match(step, /timeout-minutes: \d+/, 'the step has no ceiling of its own');

  const ceiling = Number(step.match(/timeout-minutes: (\d+)/)[1]);
  const job = Number(workflow.match(/runs-on: macos-15\s+timeout-minutes: (\d+)/)[1]);
  assert.ok(ceiling < job, `the step's ${ceiling} min must end before the job's ${job} min`);
});

test('each call to Apple is bounded, and a stuck one is killed', () => {
  assert.match(workflow, /run_bounded\(\)/, 'no watchdog: macOS has no timeout(1)');
  assert.match(workflow, /return 124/, 'the watchdog does not report a timeout distinguishably');
  assert.match(workflow, /kill -KILL/, 'a process that ignores TERM would still hang the step');
});

test('only a gateway failure is retried', () => {
  // Anything Apple says about this build is an answer. Repeating the question
  // wastes a macOS runner and tells nobody anything new.
  assert.match(workflow, /gateway_failure\(\)/);
  assert.match(workflow, /if ! gateway_failure "\$log"; then/);
  assert.match(workflow, /a retry would be refused the same way/);
});

test('a build Apple already has is not reported as a failure', () => {
  // The gateway can break *after* the upload was accepted, and the retry then
  // fails for the opposite reason.
  assert.match(workflow, /already_there\(\)/);
  assert.match(workflow, /ITMS-4238/);
});

test('the failure message says where the build is', () => {
  // The .ipa is kept before the upload runs, so a failed upload never costs
  // the build — the message has to say so, or somebody re-runs the whole
  // thing for nothing.
  const kept = workflow.indexOf('- name: Keep the .ipa');
  const upload = workflow.indexOf('- name: Upload to TestFlight');
  assert.ok(kept > 0 && kept < upload, 'the .ipa must be kept before the upload is attempted');
  assert.match(workflow, /artifacts and can be uploaded later without rebuilding/);
});

/**
 * The upload step run for real, against a stand-in for `xcrun altool`.
 *
 * Build 67 is why: altool printed "ERROR: ... A required agreement is missing
 * or has expired. (403)" for validation and for the upload, exited 0 both
 * times, and the step announced "Uploaded" for a build Apple never received.
 * Matching the wording of the script would not have caught that; running it
 * does.
 */
function runUploadStep(fake) {
  const step = workflow.slice(workflow.indexOf('- name: Upload to TestFlight'));
  const body = step.slice(step.indexOf('run: |') + 'run: |'.length, step.indexOf('\n      # Runs whatever happened above'));
  const script = body.split('\n').map((line) => line.replace(/^ {10}/, '')).join('\n');

  const dir = mkdtempSync(join(tmpdir(), 'altool-'));
  mkdirSync(join(dir, 'bin'));
  mkdirSync(join(dir, 'ipa'));
  writeFileSync(join(dir, 'ipa', 'privio.ipa'), '');
  writeFileSync(join(dir, 'step.sh'), script);
  // `xcrun altool --validate-app|--upload-app`: prints and exits as `fake`
  // says for that half. `sleep` returns at once, so a retry costs nothing.
  writeFileSync(join(dir, 'bin', 'xcrun'), `#!/bin/bash
case "$2" in --validate-app) printf '%b' "$VALIDATE_OUT"; exit "$VALIDATE_EXIT";; --upload-app) echo x >> "$RUNNER_TEMP/uploads"; printf '%b' "$UPLOAD_OUT"; exit "$UPLOAD_EXIT";; esac
exit 99
`, { mode: 0o755 });
  writeFileSync(join(dir, 'bin', 'sleep'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });

  const result = spawnSync('bash', [join(dir, 'step.sh')], {
    encoding: 'utf8',
    env: {
      PATH: `${join(dir, 'bin')}:${process.env.PATH}`,
      RUNNER_TEMP: dir,
      ASC_KEY_ID: 'KEY', ASC_ISSUER_ID: 'ISSUER',
      VALIDATE_OUT: fake.validate?.out ?? 'No errors validating archive at privio.ipa\n',
      VALIDATE_EXIT: String(fake.validate?.exit ?? 0),
      UPLOAD_OUT: fake.upload?.out ?? 'No errors uploading archive at privio.ipa\n',
      UPLOAD_EXIT: String(fake.upload?.exit ?? 0),
    },
  });
  let uploads = 0;
  try { uploads = readFileSync(join(dir, 'uploads'), 'utf8').trim().split('\n').length; } catch { /* none */ }
  rmSync(dir, { recursive: true, force: true });
  return { status: result.status, out: result.stdout + result.stderr, uploads };
}

const agreement = "2026-12-06 04:09:02.771 ERROR: [altool.600001A0C4C0] Failed to determine the Apple ID from Bundle ID 'app.privio.privio' with platform 'IOS'. A required agreement is missing or has expired. (403) (12)\n";

test('an upload Apple accepts is reported as uploaded', () => {
  const run = runUploadStep({});
  assert.equal(run.status, 0, run.out);
  assert.equal(run.uploads, 1);
  assert.match(run.out, /::notice::Uploaded\./);
});

test('an ERROR from altool is a refusal even when it exits 0', () => {
  // Exactly what build 67 got back, exit code included.
  const run = runUploadStep({ validate: { out: agreement, exit: 0 }, upload: { out: agreement, exit: 0 } });
  assert.equal(run.status, 1, run.out);
  assert.doesNotMatch(run.out, /::notice::Uploaded/);
  assert.equal(run.uploads, 0, 'a refused validation must not go on to upload');
  assert.match(run.out, /Account Holder accepts the current agreements/);
  assert.match(run.out, /refused this build at validation/);
});

test('a refused upload after a clean validation fails, once, and says why', () => {
  const run = runUploadStep({ upload: { out: agreement, exit: 0 } });
  assert.equal(run.status, 1, run.out);
  assert.equal(run.uploads, 1, 'a refusal is an answer and must not be retried');
  assert.doesNotMatch(run.out, /::notice::Uploaded/);
  assert.match(run.out, /Apple refused the upload/);
});

test('milliseconds that read like 502 are not a gateway failure', () => {
  const refused = "2026-12-06 04:09:02.502 ERROR: [altool] Something about this build. (409)\n";
  const run = runUploadStep({ upload: { out: refused, exit: 1 } });
  assert.equal(run.status, 1, run.out);
  assert.equal(run.uploads, 1, 'a timestamp was read as a 502 and the refusal retried');
  assert.doesNotMatch(run.out, /Agreement|Account Holder/);
});

test('a real gateway failure is still retried three times', () => {
  const run = runUploadStep({ upload: { out: '<html>502 Bad Gateway</html>\n', exit: 1 } });
  assert.equal(run.status, 1, run.out);
  assert.equal(run.uploads, 3);
  assert.match(run.out, /outage on Apple's side/);
});

/** The body of one `run: |` step, dedented, by the step's name. */
function stepScript(name) {
  const start = workflow.indexOf(`- name: ${name}`);
  assert.ok(start > 0, `no step "${name}"`);
  const rest = workflow.slice(start);
  const body = rest.slice(rest.indexOf('run: |') + 'run: |'.length, rest.indexOf('\n      - ', 1));
  return body.split('\n').map((line) => line.replace(/^ {10}/, '')).join('\n');
}

test('Apple and the server are both asked before any macOS time is spent', () => {
  const xcode = workflow.indexOf('- name: Select Xcode');
  for (const name of ['Check that Apple will accept an upload', 'Check that the server answers at that address']) {
    const at = workflow.indexOf(`- name: ${name}`);
    assert.ok(at > 0 && at < xcode, `"${name}" must come before Xcode is selected`);
  }
  const apple = workflow.slice(workflow.indexOf('- name: Check that Apple will accept an upload'), xcode);
  assert.match(apple, /if: inputs\.upload == 'yes'/, 'a build without upload does not need Apple');
  assert.match(apple, /--check upload/);
  assert.match(apple, /PIPESTATUS\[0\]/, 'the sed in the pipe would swallow the failure');
});

async function healthStep(answer) {
  const { createServer } = await import('node:http');
  const server = createServer((req, res) => {
    if (req.url !== '/health') { res.writeHead(404).end(); return; }
    res.writeHead(answer.status, { 'content-type': 'application/json' }).end(answer.body);
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const dir = mkdtempSync(join(tmpdir(), 'health-'));
  writeFileSync(join(dir, 'step.sh'), stepScript('Check that the server answers at that address'));
  // spawnSync would block the server above, which runs on this same thread.
  const { spawn } = await import('node:child_process');
  const result = await new Promise((resolve) => {
    const child = spawn('bash', [join(dir, 'step.sh')], {
      env: { PATH: process.env.PATH, API_URL: `http://127.0.0.1:${server.address().port}/` },
    });
    let out = '';
    child.stdout.on('data', (d) => { out += d; });
    child.stderr.on('data', (d) => { out += d; });
    child.on('close', (status) => resolve({ status, out }));
  });
  server.close();
  rmSync(dir, { recursive: true, force: true });
  return result;
}

test('a healthy Privio server passes the address check', async () => {
  const run = await healthStep({ status: 200, body: '{"status":"ok","version":"1","database":"ok"}' });
  assert.equal(run.status, 0, run.out);
  assert.match(run.out, /is up/);
});

test('a server without its database fails the address check', async () => {
  const run = await healthStep({ status: 503, body: '{"status":"unhealthy","database":"unreachable"}' });
  assert.equal(run.status, 1, run.out);
  assert.match(run.out, /::error::/);
});

test('a server that says ok without its database fails the address check', async () => {
  const run = await healthStep({ status: 200, body: '{"status":"ok","database":"unreachable"}' });
  assert.equal(run.status, 1, run.out);
});

test('something that is not a Privio server fails the address check', async () => {
  const run = await healthStep({ status: 200, body: '{"hello":"world"}' });
  assert.equal(run.status, 1, run.out);
  assert.match(run.out, /not as a healthy Privio server/);
});

test('a missing Apple agreement is reported as what it is, before the build', async () => {
  const { checkUploadAllowed } = await import('./asc-build-status.mjs');
  const { AppStoreConnect } = await import('./ios-signing-setup.mjs');
  const answer = (status, body) => async () => new Response(JSON.stringify(body), { status });

  const refused = new AppStoreConnect({
    token: 't',
    fetchImpl: answer(403, { errors: [{ status: '403', title: 'A required agreement is missing or has expired.', detail: 'This request requires an in-effect agreement that has not been signed or has expired.' }] }),
  });
  await assert.rejects(checkUploadAllowed(refused, 'app.privio.privio'), /Account Holder accepts the current agreements/);

  const unauthorised = new AppStoreConnect({ token: 't', fetchImpl: answer(401, { errors: [{ title: 'Authentication credentials are missing or invalid.' }] }) });
  await assert.rejects(checkUploadAllowed(unauthorised, 'app.privio.privio'), (err) => /401/.test(err.message) && !/Account Holder/.test(err.message));

  const fine = new AppStoreConnect({ token: 't', fetchImpl: answer(200, { data: [{ id: '1', attributes: { name: 'Privio' } }] }) });
  assert.equal((await checkUploadAllowed(fine, 'app.privio.privio')).id, '1');
});
