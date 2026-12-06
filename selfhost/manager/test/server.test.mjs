import assert from 'node:assert/strict';
import { once } from 'node:events';
import { request as httpRequest } from 'node:http';
import { join } from 'node:path';
import { afterEach, describe, it } from 'node:test';
import { Jobs } from '../src/jobs.mjs';
import { createManager, refusal, allowedHosts } from '../src/server.mjs';
import { Settings } from '../src/settings.mjs';
import { installation } from './support/harness.mjs';

/**
 * Who may talk to the dashboard, and what it does by itself.
 *
 * It can stop the server and replace the database, so the first group is
 * about every way a page somewhere else on the internet could try to reach
 * it through the browser of the person sitting at this computer.
 */

const PORT_NAME = '127.0.0.1:8787';
const servers = [];

async function running(box, options = {}) {
  const manager = createManager({
    port: 8787,
    mode: 'named',
    publicUrl: '',
    settings: new Settings(join(box.root, 'state', 'settings.json')),
    backups: box.backups,
    jobs: new Jobs(),
    repository: 'https://example.invalid/privio.git',
    ...options,
  });
  manager.server.listen(0, '127.0.0.1');
  await once(manager.server, 'listening');
  servers.push(manager.server);
  return { manager, port: manager.server.address().port };
}

/** A raw request, so the Host header can be anything at all. */
function call(port, { method = 'GET', path = '/', headers = {}, body } = {}) {
  return new Promise((resolve, reject) => {
    const request = httpRequest({ host: '127.0.0.1', port, method, path, headers: { host: PORT_NAME, ...headers } }, (response) => {
      let text = '';
      response.on('data', (chunk) => (text += chunk));
      response.on('end', () => resolve({ status: response.statusCode, headers: response.headers, text, json: () => JSON.parse(text) }));
    });
    request.on('error', reject);
    request.end(body ? JSON.stringify(body) : undefined);
  });
}

const fromDashboard = { 'x-privio-manager': '1', 'content-type': 'application/json', origin: `http://${PORT_NAME}` };

afterEach(async () => {
  for (const server of servers.splice(0)) {
    server.close();
    await once(server, 'close');
  }
});

describe('who may talk to the dashboard', () => {
  it('a page that calls this computer by a name of its own is turned away', async () => {
    const { port } = await running(installation());
    // DNS rebinding: evil.example resolves to 127.0.0.1, and the browser
    // sends the name it was given.
    const rebound = await call(port, { headers: { host: 'evil.example:8787' } });
    assert.equal(rebound.status, 403);
    const api = await call(port, { path: '/api/status', headers: { host: 'evil.example' } });
    assert.equal(api.status, 403);
    assert.equal((await call(port)).status, 200, 'and the real address still works');
  });

  it('nothing is changed by a request that did not come from its own page', async () => {
    const box = installation();
    const { port } = await running(box);

    // A form on another site: right host, no header only a script can set.
    const form = await call(port, { method: 'POST', path: '/api/server/stop', headers: { 'content-type': 'application/x-www-form-urlencoded' } });
    assert.equal(form.status, 403);
    // A script on another site that somehow sent the header: wrong origin.
    const foreign = await call(port, { method: 'POST', path: '/api/server/stop', headers: { ...fromDashboard, origin: 'https://evil.example' } });
    assert.equal(foreign.status, 403);

    assert.equal(box.readState('privio-server').running, true, 'the server was stopped by a stranger');
    assert.ok(!box.calls().some((call) => call[0] === 'stop'));
  });

  it('other methods are refused outright', async () => {
    const { port } = await running(installation());
    for (const method of ['PUT', 'DELETE', 'PATCH']) {
      assert.equal((await call(port, { method, path: '/api/status', headers: fromDashboard })).status, 403, method);
    }
  });

  it('no page may frame it, and it loads nothing from anywhere else', async () => {
    const { port } = await running(installation());
    const page = await call(port);
    assert.match(page.headers['content-security-policy'], /default-src 'self'/);
    assert.match(page.headers['content-security-policy'], /frame-ancestors 'none'/);
    assert.equal(page.headers['x-frame-options'], 'DENY');
    assert.equal(page.headers['cache-control'], 'no-store');
    assert.ok(!/https?:\/\//.test(page.text.replace(/http:\/\/www\.w3\.org\/\S*/g, '')), 'the page refers to another site');
  });

  it('an element marked hidden stays hidden whatever its class says', async () => {
    const { port } = await running(installation());
    const css = (await call(port, { path: '/style.css' })).text;
    assert.match(css, /\[hidden\]\s*\{\s*display:\s*none\s*!important/);
  });

  it('serves its three files and nothing else from disk', async () => {
    const { port } = await running(installation());
    for (const path of ['/..%2f..%2fsrc/server.mjs', '/../package.json', '/src/server.mjs', '/.env']) {
      assert.equal((await call(port, { path })).status, 404, path);
    }
  });

  it('the names it answers to are this computer and nothing wider', () => {
    assert.deepEqual([...allowedHosts(9000)].sort(), ['127.0.0.1:8787', '127.0.0.1:9000', 'localhost:8787', 'localhost:9000']);
    assert.equal(refusal({ method: 'GET', headers: { host: '192.168.1.20:8787' } }, allowedHosts(8787)) === null, false);
    assert.equal(refusal({ method: 'GET', headers: {} }, allowedHosts(8787)) === null, false);
  });
});

describe('what it shows', () => {
  it('is counts and states', async () => {
    const box = installation();
    const { port } = await running(box);
    const status = (await call(port, { path: '/api/status' })).json();

    assert.deepEqual(status.counts, { accounts: 3, devices: 5, sessions: 4, queued: 2, databaseBytes: 7340032 });
    assert.equal(status.server.running, true);
    assert.equal(status.server.health, 'healthy');
    assert.equal(status.tunnel.mode, 'named');
    assert.equal(status.settings.autostart, true);
  });

  it('still shows the load and the connections on a setup without a tunnel', async () => {
    const box = installation();
    // No tunnel container at all, as with COMPOSE_PROFILES=none.
    const { unlinkSync } = await import('node:fs');
    unlinkSync(join(box.fake, 'privio-tunnel.json'));
    process.env.FAKE_PROC_TCP = '  sl local rem st\n   0: 0A0012AC:1F90 030012AC:A1B2 01 0 0 0 0 0 0\n';
    const { port } = await running(box, { mode: 'none' });
    const status = (await call(port, { path: '/api/status' })).json();
    delete process.env.FAKE_PROC_TCP;

    assert.deepEqual(status.usage.map((row) => row.name).sort(), ['privio-db', 'privio-server']);
    assert.equal(status.connections, 1);
  });

  it('asks the database for numbers only', async () => {
    const box = installation();
    const { port } = await running(box);
    await call(port, { path: '/api/status' });
    const sql = box.calls().find((call) => call.includes('psql')).join(' ');
    assert.match(sql, /count\(\*\)/);
    for (const column of ['content', 'username', 'display_name', 'password', 'token', 'body', 'encrypted_metadata']) {
      assert.ok(!sql.includes(column), `the dashboard's query reads "${column}"`);
    }
  });
});

describe('the buttons', () => {
  const settle = async (manager) => {
    while (manager.jobs.busy) await manager.jobs.current.done;
  };

  it('stop is remembered, so nothing starts the server again behind your back', async () => {
    const box = installation();
    const { manager, port } = await running(box);
    const answer = await call(port, { method: 'POST', path: '/api/server/stop', headers: fromDashboard, body: {} });
    assert.equal(answer.status, 200);
    await settle(manager);

    assert.equal(box.readState('privio-server').running, false);
    assert.equal(box.readState('privio-db').running, false);
    assert.equal(manager.settings.get('stoppedByUser'), true);

    // Unhealthy or not, a server somebody stopped is left alone.
    box.state('privio-server', { running: true, health: 'unhealthy' });
    for (let i = 0; i < 5; i += 1) await manager.tick();
    assert.ok(!box.calls().some((call) => call[0] === 'restart'));
  });

  it('start brings the database up before the server', async () => {
    const box = installation();
    box.state('privio-db', { running: false, health: 'healthy' });
    box.state('privio-server', { running: false, health: 'healthy' });
    const { manager, port } = await running(box);
    await call(port, { method: 'POST', path: '/api/server/start', headers: fromDashboard, body: {} });
    await settle(manager);

    const starts = box.calls().filter((call) => call[0] === 'start').map((call) => call[1]);
    assert.deepEqual(starts, ['privio-db', 'privio-server', 'privio-tunnel']);
    assert.equal(manager.settings.get('stoppedByUser'), false);
  });

  it('a second long task is refused while one is running', async () => {
    const box = installation();
    const { manager, port } = await running(box);
    const first = await call(port, { method: 'POST', path: '/api/backups/create', headers: fromDashboard, body: {} });
    const second = await call(port, { method: 'POST', path: '/api/server/restart', headers: fromDashboard, body: {} });
    assert.equal(first.status, 200);
    assert.equal(second.status, 409);
    await settle(manager);
  });

  it('a restore needs the word typed out, and a real backup name', async () => {
    const box = installation();
    const made = await box.backups.create('manual');
    const { manager, port } = await running(box);
    const post = (body) => call(port, { method: 'POST', path: '/api/backups/restore', headers: fromDashboard, body });

    assert.equal((await post({ name: made.name })).status, 400);
    assert.equal((await post({ name: made.name, confirm: 'ja' })).status, 400);
    assert.equal((await post({ name: '../secrets/backup-key.txt', confirm: 'WIEDERHERSTELLEN' })).status, 400);
    assert.ok(!box.calls().some((call) => call.includes('pg_restore') && !call.includes('--list')));

    assert.equal((await post({ name: made.name, confirm: 'WIEDERHERSTELLEN' })).status, 200);
    await settle(manager);
    assert.ok(box.calls().some((call) => call.includes('--single-transaction')));
  });

  it('autostart off means Docker no longer starts the server by itself', async () => {
    const box = installation();
    const { port } = await running(box);
    await call(port, { method: 'POST', path: '/api/autostart', headers: fromDashboard, body: { enabled: false } });
    for (const name of ['privio-db', 'privio-server', 'privio-tunnel']) {
      assert.equal(box.readState(name).restart, 'no', name);
    }
    await call(port, { method: 'POST', path: '/api/autostart', headers: fromDashboard, body: { enabled: true } });
    assert.equal(box.readState('privio-server').restart, 'unless-stopped');
  });
});

describe('what it does by itself', () => {
  it('restarts a server that has stopped answering, after three checks and not one', async () => {
    const box = installation();
    const { manager } = await running(box);
    box.state('privio-server', { running: true, health: 'unhealthy', staysUnhealthy: true });

    await manager.tick(new Date(2026, 0, 1, 1));
    await manager.tick(new Date(2026, 0, 1, 1));
    assert.ok(!box.calls().some((call) => call[0] === 'restart'), 'one bad check restarted the server');
    await manager.tick(new Date(2026, 0, 1, 1));
    await manager.jobs.current?.done;
    assert.ok(box.calls().some((call) => call[0] === 'restart' && call.includes('privio-server')));
  });

  it('makes one backup a day, once the hour has come', async () => {
    const box = installation();
    const { manager } = await running(box, { backupHour: 3 });
    const made = async () => (await box.backups.list()).filter((backup) => backup.kind === 'auto').length;
    const settle = async () => {
      while (manager.jobs.busy) await manager.jobs.current.done;
    };

    await manager.tick(new Date(2026, 0, 1, 2, 30));
    await settle();
    assert.equal(await made(), 0, 'before the hour');

    await manager.tick(new Date(2026, 0, 1, 3, 5));
    await settle();
    assert.equal(await made(), 1);

    await manager.tick(new Date(2026, 0, 1, 15));
    await settle();
    assert.equal(await made(), 1, 'a second one the same day');
    assert.equal(manager.settings.get('lastBackup').ok, true);
  });

  it('keeps the autostart choice applied when a container is made anew', async () => {
    const box = installation();
    const { manager } = await running(box);
    manager.settings.set({ autostart: false });
    // An update recreates the container with the compose file's own policy.
    box.state('privio-server', { running: true, health: 'healthy', restart: 'unless-stopped' });
    await manager.tick(new Date(2026, 0, 1, 1));
    assert.equal(box.readState('privio-server').restart, 'no');
  });
});
