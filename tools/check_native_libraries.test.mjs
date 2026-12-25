import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { STEMS, missing } from './check_native_libraries.mjs';

const apk = (...left) =>
  ['arm64-v8a', 'x86_64']
    .flatMap((abi) => ['flutter', ...STEMS].map((s) => `lib/${abi}/lib${s}.so`))
    .filter((n) => !left.includes(n));

test('an APK needs both libraries for every processor it is built for', () => {
  assert.deepEqual(missing('app.apk', apk()), []);
  assert.deepEqual(missing('app.apk', apk('lib/x86_64/librust_lib_tor.so')), ['lib/x86_64/librust_lib_tor.so']);
  assert.deepEqual(missing('app.apk', ['classes.dex']), ['lib/<processor>/libflutter.so']);
});

test('an iOS app needs both frameworks, with the binary inside', () => {
  const app = join(mkdtempSync(join(tmpdir(), 'privio-app-')), 'Runner.app');
  for (const stem of STEMS) mkdirSync(join(app, 'Frameworks', `${stem}.framework`), { recursive: true });
  writeFileSync(join(app, 'Frameworks', 'libsignal_frb.framework', 'libsignal_frb'), 'x');
  assert.deepEqual(missing(app), [join(app, 'Frameworks', 'rust_lib_tor.framework', 'rust_lib_tor')]);
});

test('the names are the ones the two bindings open', () => {
  for (const [stem, file] of [
    ['libsignal_frb', 'libsignal_dart/lib/src/rust/frb_generated.dart'],
    ['rust_lib_tor', 'tor_dart/lib/src/rust/frb_generated.dart'],
  ]) {
    const source = readFileSync(new URL(`../app/third_party/${file}`, import.meta.url), 'utf8');
    assert.match(source, new RegExp(`stem: '${stem}'`));
    assert.ok(STEMS.includes(stem));
  }
});
