import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { describe, it } from 'node:test';
import { fileURLToPath } from 'node:url';
import { isPublicIPv4, parseEnv, setUpTurn } from '../src/cli.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const compose = readFileSync(join(here, '..', '..', 'docker-compose.yml'), 'utf8');
const gitignore = readFileSync(join(here, '..', '..', '..', '.gitignore'), 'utf8');

/** One service's block of the compose file, up to the next service. */
function service(name) {
  const start = compose.indexOf(`\n  ${name}:\n`);
  assert.ok(start >= 0, `no service ${name}`);
  const rest = compose.slice(start + 1);
  const next = rest.slice(1).search(/\n {2}[a-z-]+:\n|\nnetworks:\n/);
  return next < 0 ? rest : rest.slice(0, next + 1);
}

describe('setting up calls', () => {
  it('takes the address of the internet connection, and nothing inside a network', () => {
    for (const ok of ['203.0.113.7', '85.1.2.3', '8.8.8.8']) assert.ok(isPublicIPv4(ok), ok);
    for (const bad of [
      '192.168.1.20', '10.0.0.5', '172.16.0.1', '172.31.255.1', '127.0.0.1', '169.254.1.1',
      '100.64.0.1', '0.0.0.0', '224.0.0.1', '255.255.255.255', '1.2.3', '1.2.3.256', '01.2.3.4',
      'example.org', '', undefined, '1.2.3.4\nTURN_SECRET=known',
    ]) {
      assert.equal(isPublicIPv4(bad), false, String(bad));
    }
  });

  it('writes a secret, the address and what the server hands to the apps', () => {
    const folder = mkdtempSync(join(tmpdir(), 'privio-turn-'));
    setUpTurn(folder, '203.0.113.7');
    const env = parseEnv(readFileSync(join(folder, 'turn.env'), 'utf8'));
    assert.match(env.TURN_SECRET, /^[0-9a-f]{64}$/, 'the server refuses a secret under 16 characters');
    assert.equal(env.TURN_PUBLIC_IP, '203.0.113.7');
    assert.equal(
      env.ICE_SERVERS,
      'turn:203.0.113.7:3478?transport=udp,turn:203.0.113.7:3478?transport=tcp',
    );
    assert.equal(statSync(join(folder, 'turn.env')).mode & 0o077, 0, 'the secret is readable by others');
  });

  it('a new address keeps the secret; another installation gets its own', () => {
    const [a, b] = [0, 1].map(() => mkdtempSync(join(tmpdir(), 'privio-turn-')));
    setUpTurn(a, '203.0.113.7');
    setUpTurn(b, '203.0.113.7');
    const first = parseEnv(readFileSync(join(a, 'turn.env'), 'utf8')).TURN_SECRET;
    assert.notEqual(first, parseEnv(readFileSync(join(b, 'turn.env'), 'utf8')).TURN_SECRET);

    const result = setUpTurn(a, '198.51.100.9');
    const again = parseEnv(readFileSync(join(a, 'turn.env'), 'utf8'));
    assert.equal(again.TURN_SECRET, first, 'a running call would lose its relay');
    assert.equal(again.TURN_PUBLIC_IP, '198.51.100.9');
    assert.equal(result.secretKept, true);
  });

  it('refuses a home-network address and writes nothing', () => {
    const folder = mkdtempSync(join(tmpdir(), 'privio-turn-'));
    assert.throws(() => setUpTurn(folder, '192.168.1.20'), /öffentliche/);
    assert.equal(existsSync(join(folder, 'turn.env')), false);
  });

  it('the file with the secret is never committed', () => {
    assert.match(gitignore, /^selfhost\/turn\.env$/m);
  });
});

describe('the relay in the compose file', () => {
  const turn = service('turn');

  it('hands out only short-lived credentials signed with the shared secret', () => {
    assert.match(turn, /--use-auth-secret/);
    assert.match(turn, /--static-auth-secret="\$\$TURN_SECRET"/);
    assert.doesNotMatch(turn, /--user[= ]/, 'a fixed user is a public relay within a day');
  });

  it('relays into no private network, so it cannot reach into the home', () => {
    for (const range of [
      '10.0.0.0-10.255.255.255',
      '127.0.0.0-127.255.255.255',
      '172.16.0.0-172.31.255.255',
      '192.168.0.0-192.168.255.255',
      '169.254.0.0-169.254.255.255',
      '100.64.0.0-100.127.255.255',
    ]) {
      assert.ok(turn.includes(`--denied-peer-ip=${range}`), range);
    }
  });

  it('runs with no capability but the one its binary needs to start', () => {
    assert.match(turn, /cap_drop: \[ALL\]\n\s+cap_add: \[NET_BIND_SERVICE\]\n/);
    assert.match(turn, /no-new-privileges:true/);
    assert.match(turn, /read_only: true/);
  });

  it('keeps no log of who called whom', () => {
    assert.match(turn, /--no-stdout-log/);
    assert.match(turn, /--simple-log --log-file=\/dev\/null/, 'without simple-log coturn writes to a dated file beside it');
    assert.match(turn, /--no-cli/);
  });

  it('does nothing until it is set up, and is not on the database network', () => {
    assert.match(turn, /exec sleep infinity/);
    assert.match(turn, /networks: \[turn\]/);
    assert.match(turn, /required: false/);
  });

  it('the server takes TURN and ICE settings only from turn.env', () => {
    const server = service('server');
    assert.doesNotMatch(server, /ICE_SERVERS:|TURN_SECRET:/, 'an empty secret would stop the server');
    assert.match(server, /path: \.\/turn\.env\n\s+required: false/);
  });

  it('the relay ports are the ones the guide tells the router to forward', () => {
    assert.match(turn, /"3478:3478\/udp"/);
    assert.match(turn, /"3478:3478\/tcp"/);
    assert.match(turn, /"49160-49200:49160-49200\/udp"/);
    assert.match(turn, /--min-port=49160 --max-port=49200/);
  });
});
