import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { afterEach, describe, it } from 'node:test';
import { fileURLToPath } from 'node:url';
import { init, parseEnv, setEnv } from '../src/cli.mjs';
import * as update from '../src/update.mjs';
import { installation } from './support/harness.mjs';

const template = readFileSync(
  join(dirname(fileURLToPath(import.meta.url)), '..', '..', '.env.example'),
  'utf8',
);

function emptyFolder() {
  const folder = mkdtempSync(join(tmpdir(), 'privio-init-'));
  writeFileSync(join(folder, '.env.example'), template);
  return folder;
}

const fakeKey = async () => '# created: 2026-01-01\n# public key: age1testtesttest\nAGE-SECRET-KEY-1TEST\n';

describe('the first run of the installer', () => {
  it('makes a password, a sealing key and a backup key, each its own', async () => {
    const [a, b] = [emptyFolder(), emptyFolder()];
    await init(a, { keygen: fakeKey });
    await init(b, { keygen: fakeKey });
    const [first, second] = [a, b].map((folder) => parseEnv(readFileSync(join(folder, '.env'), 'utf8')));

    assert.match(first.POSTGRES_PASSWORD, /^[0-9a-f]{64}$/, 'the password has to fit a database address unescaped');
    assert.equal(Buffer.from(first.TOTP_SECRET_KEY, 'base64').length, 32);
    assert.notEqual(first.POSTGRES_PASSWORD, second.POSTGRES_PASSWORD, 'two installations share a password');
    assert.notEqual(first.TOTP_SECRET_KEY, second.TOTP_SECRET_KEY);
    assert.ok(existsSync(join(a, 'secrets', 'backup-key.txt')));
    assert.equal(statSync(join(a, '.env')).mode & 0o077, 0, 'the settings file is readable by others');
  });

  it('a second run changes nothing that was already there', async () => {
    const folder = emptyFolder();
    await init(folder, { keygen: fakeKey });
    const before = readFileSync(join(folder, '.env'), 'utf8');
    const key = readFileSync(join(folder, 'secrets', 'backup-key.txt'), 'utf8');

    const made = await init(folder, { keygen: async () => 'a different key\n' });

    assert.deepEqual(made, []);
    assert.equal(readFileSync(join(folder, '.env'), 'utf8'), before, 'a password the database was created with was replaced');
    assert.equal(readFileSync(join(folder, 'secrets', 'backup-key.txt'), 'utf8'), key, 'existing backups lost their key');
  });

  it('the template itself carries no secret', () => {
    const values = parseEnv(template);
    for (const name of ['POSTGRES_PASSWORD', 'TOTP_SECRET_KEY', 'CLOUDFLARE_TUNNEL_TOKEN', 'APNS_KEY_P8', 'FCM_PRIVATE_KEY', 'SEALED_SENDER_SERVER_KEY']) {
      assert.equal(values[name], '', `${name} has a value in the template`);
    }
  });
});

describe('changing a setting', () => {
  it('replaces the line in place and keeps every comment', () => {
    const changed = setEnv(template, 'COMPOSE_PROFILES', 'named');
    assert.equal(parseEnv(changed).COMPOSE_PROFILES, 'named');
    assert.equal(changed.split('\n').length, template.split('\n').length);
    assert.equal(changed.replace('COMPOSE_PROFILES=named', 'COMPOSE_PROFILES=none'), template);
  });

  it('reads a file a Windows editor saved', () => {
    assert.deepEqual(parseEnv('A=1\r\n# note\r\nB=two words\r\n'), { A: '1', B: 'two words' });
    assert.equal(parseEnv(setEnv('A=1\r\nB=2\r\n', 'B', '3')).B, '3');
  });

  it('refuses a value that would start a second line', () => {
    assert.throws(() => setEnv(template, 'PUBLIC_URL', 'https://a.example\nPOSTGRES_PASSWORD=known'));
    assert.throws(() => setEnv(template, 'lower case', 'x'));
  });
});

describe('updating the server', () => {
  const sha = 'b'.repeat(40);
  const runner = async () => ({ stdout: `${sha}\trefs/heads/main\n` });

  afterEach(() => {
    for (const name of ['FAKE_BUILD_FAILS', 'FAKE_NEW_SERVER_UNHEALTHY']) delete process.env[name];
  });

  it('asks the repository which commit a branch is at', async () => {
    assert.equal(await update.latestCommit('https://example.invalid/x.git', 'main', { runner }), sha);
    await assert.rejects(update.latestCommit('https://example.invalid/x.git', 'gone', { runner: async () => ({ stdout: '' }) }));
  });

  const options = (box) => ({
    repository: 'https://example.invalid/x.git',
    ref: 'main',
    backups: box.backups,
    runner,
    healthTimeoutMs: 50,
  });

  it('backs up, builds that exact commit, and only then replaces the running server', async () => {
    const box = installation();
    const result = await update.install(options(box), () => {});

    const calls = box.calls().map((call) => call.join(' '));
    const dumped = calls.findIndex((call) => call.includes('pg_dump'));
    const built = calls.findIndex((call) => call.startsWith('build'));
    const swapped = calls.findIndex((call) => call.startsWith('compose') && call.includes(' up '));
    assert.ok(dumped >= 0 && dumped < built && built < swapped, calls.join('\n'));
    assert.ok(calls[built].endsWith(`https://example.invalid/x.git#${sha}`), 'built a moving branch rather than a commit');
    assert.ok(calls[built].includes(`privio.commit=${sha}`));
    assert.ok(calls[swapped].includes('--no-deps server'), 'more than the server was recreated');
    assert.equal(result.commit, sha);
    assert.ok(result.backup.includes('pre-update'));
  });

  it('a build that fails leaves the running server exactly as it was', async () => {
    const box = installation();
    process.env.FAKE_BUILD_FAILS = '1';
    await assert.rejects(update.install(options(box), () => {}), /bisherige Version/);
    const calls = box.calls().map((call) => call.join(' '));
    assert.ok(!calls.some((call) => call.startsWith('tag') || call.startsWith('compose')), calls.join('\n'));
  });

  it('a new server that does not come up is taken back, and says which backup to use', async () => {
    const box = installation();
    process.env.FAKE_NEW_SERVER_UNHEALTHY = '1';
    await assert.rejects(update.install(options(box), () => {}), /zurückgenommen.*pre-update/s);

    const calls = box.calls().map((call) => call.join(' '));
    const back = calls.findIndex((call) => call === 'tag privio-server:previous privio-server:local');
    assert.ok(back > 0, 'the previous image was not put back');
    assert.ok(calls.slice(back).some((call) => call.startsWith('compose') && call.includes(' up ')));
    assert.equal(box.readState('privio-server').health, 'healthy');
  });
});
