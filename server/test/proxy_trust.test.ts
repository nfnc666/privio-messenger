// The real login budget, and one proxy that is believed. Both are read once,
// at the first import of the config, so they are set before it.
process.env.RATE_LIMIT_FACTOR = '1';
process.env.TRUSTED_PROXIES = '10.0.0.0/8';

import assert from 'node:assert/strict';
import { after, before, describe, it } from 'node:test';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import type { FastifyInstance } from 'fastify';

const { buildApp } = await import('../src/app.js');
const { migrate } = await import('../src/db/migrate.js');
const { pool } = await import('../src/db/pool.js');
const { InProcessBus } = await import('../src/services/bus.js');
const { LoggingPushSender } = await import('../src/services/push.js');
const { LocalFileStorage } = await import('../src/services/storage.js');
const { truncateAll } = await import('./helpers.js');

/**
 * Whose address a login attempt is counted against, behind a proxy.
 *
 * Cloudflare — and so a Cloudflare Tunnel — appends the caller's address to
 * `X-Forwarded-For` rather than replacing the header. With every entry trusted
 * the server took the left-most one, which is whatever the caller wrote: a new
 * invented address per request, and the ten-attempts-in-five-minutes budget on
 * a password never ran out. With the proxies named, the address is the one the
 * proxy wrote, and inventing others in front of it buys nothing.
 */
describe('the address behind a proxy', () => {
  let app: FastifyInstance;
  let bus: InstanceType<typeof InProcessBus>;
  let dir: string;

  before(async () => {
    await migrate();
    await truncateAll();
    dir = await mkdtemp(join(tmpdir(), 'privio-proxy-'));
    bus = new InProcessBus();
    app = await buildApp({ bus, push: new LoggingPushSender(), storage: new LocalFileStorage(dir) });
    await app.ready();
  });

  after(async () => {
    await app.close();
    await bus.close();
    await rm(dir, { recursive: true, force: true });
    await pool.end();
  });

  /** A wrong password for nobody, arriving from [peer] with the header as given. */
  const attempt = (forwardedFor: string, peer = '10.0.0.2') =>
    app.inject({
      method: 'POST',
      url: '/v1/sessions',
      remoteAddress: peer,
      headers: { 'x-forwarded-for': forwardedFor },
      payload: { username: 'nobody', password: 'wrong-password', device: {} },
    });

  it('an invented address in front of the real one does not buy a fresh budget', async () => {
    const statuses: number[] = [];
    for (let i = 0; i < 12; i += 1) {
      // What the caller wrote, then what the proxy appended.
      statuses.push((await attempt(`198.51.100.${i}, 203.0.113.7`)).statusCode);
    }
    assert.ok(!statuses.slice(0, 10).includes(429), `refused too early: ${statuses.join(' ')}`);
    assert.equal(statuses[11], 429, `twelve guesses from one caller all went through: ${statuses.join(' ')}`);
  });

  it('somebody else behind the same proxy still has theirs', async () => {
    // Without this the test above would also pass if everybody were counted
    // as the proxy itself — one shared budget, spent by the first guesser.
    const other = await attempt('203.0.113.99');
    assert.notEqual(other.statusCode, 429, 'one caller spent the budget of another');
  });

  it('a caller who is not the proxy is not believed about anything', async () => {
    // Straight to the port, with a header of its own making: the address that
    // counts is the one the connection came from.
    const statuses: number[] = [];
    for (let i = 0; i < 12; i += 1) {
      statuses.push((await attempt(`192.0.2.${i}`, '198.51.100.50')).statusCode);
    }
    assert.equal(statuses[11], 429, `a forged header was believed: ${statuses.join(' ')}`);
  });
});
