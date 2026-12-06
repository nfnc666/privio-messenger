import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Backups, isBackupName } from './backup.mjs';
import { CONTAINERS, inspect, restart, setRestartPolicy, start, stop, waitHealthy } from './docker.mjs';
import { Jobs } from './jobs.mjs';
import { Settings } from './settings.mjs';
import * as status from './status.mjs';
import * as update from './update.mjs';

/**
 * The dashboard: a small web server for the person at this computer.
 *
 * It can stop the server, replace the database and build new code, so who may
 * talk to it is the first thing it decides:
 *
 *  - Its port is published on 127.0.0.1 only (docker-compose.yml), and it is
 *    on no network the tunnel is on. Nothing outside this computer reaches it.
 *  - Every request must name this computer as its host. A web page somewhere
 *    else that points a name of its own at 127.0.0.1 ("DNS rebinding") is
 *    turned away, because the host it asks for is its own name.
 *  - Anything that changes something must carry a header only this page's
 *    own script sends, and must come from this page. A form or an image on
 *    another site cannot send that header, so it cannot press a button here.
 *
 * And what it shows is counts and states. There is no route that returns a
 * message, a name or a key.
 */

const PUBLIC_DIR = join(dirname(fileURLToPath(import.meta.url)), '..', 'public');
const STATIC = {
  '/': ['index.html', 'text/html; charset=utf-8'],
  '/app.js': ['app.js', 'text/javascript; charset=utf-8'],
  '/style.css': ['style.css', 'text/css; charset=utf-8'],
};

const SECURITY_HEADERS = {
  'content-security-policy': "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
  'x-frame-options': 'DENY',
  'x-content-type-options': 'nosniff',
  'referrer-policy': 'no-referrer',
  'cache-control': 'no-store',
};

/**
 * The names this computer has for the dashboard: the port it is published
 * on, and the port it listens on inside its container (which its own health
 * check uses). Anything else in the Host header is somebody else's name.
 */
export function allowedHosts(port) {
  return new Set([`127.0.0.1:${port}`, `localhost:${port}`, '127.0.0.1:8787', 'localhost:8787']);
}

/** Why a request is refused, or null when it may go on. */
export function refusal(request, hosts) {
  const host = String(request.headers.host ?? '').toLowerCase();
  if (!hosts.has(host)) return 'Dieses Dashboard antwortet nur unter der Adresse dieses Computers.';
  if (request.method === 'GET' || request.method === 'HEAD') return null;
  if (request.method !== 'POST') return 'Nicht erlaubt.';
  if (request.headers['x-privio-manager'] !== '1') return 'Diese Anfrage kam nicht vom Dashboard.';
  const origin = request.headers.origin;
  if (origin !== undefined && origin !== `http://${host}`) return 'Diese Anfrage kam nicht vom Dashboard.';
  return null;
}

async function readJson(request, limit = 16_384) {
  let body = '';
  for await (const chunk of request) {
    body += chunk;
    if (body.length > limit) throw Object.assign(new Error('Zu groß.'), { status: 413 });
  }
  if (!body) return {};
  try {
    return JSON.parse(body);
  } catch {
    throw Object.assign(new Error('Kein gültiges JSON.'), { status: 400 });
  }
}

export function createManager(options = {}) {
  const config = {
    port: Number(options.port ?? process.env.MANAGER_PUBLIC_PORT ?? 8787),
    mode: options.mode ?? process.env.TUNNEL_MODE ?? 'none',
    publicUrl: options.publicUrl ?? process.env.PUBLIC_URL ?? '',
    keepDays: Number(options.keepDays ?? process.env.BACKUP_KEEP_DAYS ?? 14),
    backupHour: Number(options.backupHour ?? process.env.BACKUP_HOUR ?? 3),
    repository: options.repository ?? process.env.UPDATE_REPOSITORY ?? '',
    ref: options.ref ?? process.env.UPDATE_REF ?? 'main',
  };
  const settings = options.settings ?? new Settings(process.env.STATE_FILE ?? '/state/settings.json');
  const backups =
    options.backups ??
    new Backups({
      backupDir: process.env.BACKUP_DIR ?? '/backups',
      dataDir: process.env.DATA_DIR ?? '/data',
      keyFile: process.env.BACKUP_KEY_FILE ?? '/secrets/backup-key.txt',
    });
  const jobs = options.jobs ?? new Jobs();
  const hosts = allowedHosts(config.port);
  const hasTunnel = config.mode === 'named' || config.mode === 'quick';
  let publicCheck = { at: 0, url: null, result: null };

  /** The containers that make up "the server", in the order they start. */
  const managed = () => [CONTAINERS.db, CONTAINERS.server, ...(hasTunnel ? [CONTAINERS.tunnel] : [])];

  async function startAll(say = () => {}) {
    settings.set({ stoppedByUser: false });
    say('Datenbank wird gestartet …');
    await start(CONTAINERS.db);
    await waitHealthy(CONTAINERS.db, { timeoutMs: 90_000 });
    say('Server wird gestartet …');
    await start(CONTAINERS.server);
    const healthy = await waitHealthy(CONTAINERS.server, { timeoutMs: 150_000 });
    if (hasTunnel) {
      say('Tunnel wird gestartet …');
      await start(CONTAINERS.tunnel);
    }
    if (!healthy) throw new Error('Der Server ist gestartet, meldet sich aber nicht gesund. Siehe Fehlerprotokoll.');
    say('Der Server läuft.');
  }

  async function stopAll(say = () => {}) {
    // Remembered, so the watchdog and the next Docker start leave it stopped.
    settings.set({ stoppedByUser: true });
    for (const name of managed().reverse()) {
      say(`${name} wird angehalten …`);
      await stop(name);
    }
    say('Der Server ist angehalten.');
  }

  async function restartAll(say = () => {}) {
    settings.set({ stoppedByUser: false });
    say('Server wird neu gestartet …');
    await start(CONTAINERS.db);
    await waitHealthy(CONTAINERS.db, { timeoutMs: 90_000 });
    await restart(CONTAINERS.server);
    const healthy = await waitHealthy(CONTAINERS.server, { timeoutMs: 150_000 });
    if (hasTunnel) await restart(CONTAINERS.tunnel);
    if (!healthy) throw new Error('Der Server meldet sich nach dem Neustart nicht gesund. Siehe Fehlerprotokoll.');
    say('Der Server läuft wieder.');
  }

  /** Whether the server comes back by itself when Docker starts. */
  async function applyAutostart() {
    const policy = settings.get('autostart') ? 'unless-stopped' : 'no';
    for (const name of managed()) {
      const info = await inspect(name);
      if (info && info.restartPolicy !== policy) await setRestartPolicy(name, policy);
    }
  }

  async function fullStatus() {
    const overview = await status.overview({ mode: config.mode, publicUrl: config.publicUrl });
    const url = overview.tunnel.url;
    if (url && overview.tunnel.running && (publicCheck.url !== url || Date.now() - publicCheck.at > 60_000)) {
      publicCheck = { at: Date.now(), url, result: await status.checkPublic(url) };
    }
    const [disk, list] = await Promise.all([
      status.disk({ mediaDir: join(backups.dataDir, 'media'), backupDir: backups.backupDir }),
      backups.list(),
    ]);
    return {
      ...overview,
      publicCheck: url && overview.tunnel.running && publicCheck.url === url ? publicCheck.result : null,
      disk: { ...disk, databaseBytes: overview.counts?.databaseBytes ?? null },
      backups: {
        count: list.length,
        newest: list[0] ?? null,
        keepDays: config.keepDays,
        hour: config.backupHour,
        last: settings.get('lastBackup'),
      },
      settings: { autostart: settings.get('autostart'), stoppedByUser: settings.get('stoppedByUser') },
      job: Jobs.view(jobs.current),
      update: { repository: config.repository, ref: config.ref },
    };
  }

  function runBackup(kind) {
    return jobs.start('backup', async (say) => {
      try {
        const made = await backups.create(kind, say);
        settings.set({ lastBackup: { at: new Date().toISOString(), ok: true, name: made.name } });
        const removed = await backups.prune(config.keepDays);
        if (removed.length > 0) say(`${removed.length} alte automatische Backups gelöscht.`);
        return { name: made.name };
      } catch (error) {
        settings.set({ lastBackup: { at: new Date().toISOString(), ok: false, error: String(error.message) } });
        throw error;
      }
    });
  }

  const routes = {
    'GET /api/status': async () => fullStatus(),
    'GET /api/logs': async () => ({ entries: await status.errorLog() }),
    'GET /api/backups': async () => ({ backups: await backups.list() }),
    'POST /api/server/start': async () => ({ job: Jobs.view(jobs.start('start', startAll)) }),
    'POST /api/server/stop': async () => ({ job: Jobs.view(jobs.start('stop', stopAll)) }),
    'POST /api/server/restart': async () => ({ job: Jobs.view(jobs.start('restart', restartAll)) }),
    'POST /api/autostart': async (body) => {
      if (typeof body.enabled !== 'boolean') throw Object.assign(new Error('enabled fehlt.'), { status: 400 });
      settings.set({ autostart: body.enabled });
      await applyAutostart();
      return { autostart: body.enabled };
    },
    'POST /api/backups/create': async () => ({ job: Jobs.view(runBackup('manual')) }),
    'POST /api/backups/verify': async (body) => {
      if (!isBackupName(body.name)) throw Object.assign(new Error('Kein gültiger Backup-Name.'), { status: 400 });
      return { job: Jobs.view(jobs.start('verify', (say) => backups.verify(body.name, say))) };
    },
    'POST /api/backups/restore': async (body) => {
      if (!isBackupName(body.name)) throw Object.assign(new Error('Kein gültiger Backup-Name.'), { status: 400 });
      // Typed out by a person: this replaces the whole database.
      if (body.confirm !== 'WIEDERHERSTELLEN') {
        throw Object.assign(new Error('Zur Bestätigung WIEDERHERSTELLEN eingeben.'), { status: 400 });
      }
      const tunnelInfo = hasTunnel ? await inspect(CONTAINERS.tunnel) : null;
      return {
        job: Jobs.view(
          jobs.start('restore', (say) =>
            backups.restore(body.name, say, { tunnelRunning: tunnelInfo?.running === true }),
          ),
        ),
      };
    },
    'POST /api/update/check': async () => update.check({ repository: config.repository, ref: config.ref }),
    'POST /api/update/install': async () => ({
      job: Jobs.view(
        jobs.start('update', (say) => update.install({ repository: config.repository, ref: config.ref, backups }, say)),
      ),
    }),
  };

  const server = createServer(async (request, response) => {
    const send = (code, body, type = 'application/json; charset=utf-8') => {
      response.writeHead(code, { ...SECURITY_HEADERS, 'content-type': type });
      response.end(typeof body === 'string' || Buffer.isBuffer(body) ? body : JSON.stringify(body));
    };
    try {
      const refused = refusal(request, hosts);
      if (refused) return send(403, { error: refused });
      const path = new URL(request.url ?? '/', 'http://local').pathname;

      if (request.method === 'GET' && STATIC[path]) {
        const [file, type] = STATIC[path];
        return send(200, await readFile(join(PUBLIC_DIR, file)), type);
      }
      const job = /^\/api\/jobs\/(\d+)$/.exec(path);
      if (request.method === 'GET' && job) {
        const found = Jobs.view(jobs.find(job[1]));
        return found ? send(200, found) : send(404, { error: 'Unbekannter Vorgang.' });
      }
      const handler = routes[`${request.method} ${path}`];
      if (!handler) return send(404, { error: 'Nicht gefunden.' });
      const body = request.method === 'POST' ? await readJson(request) : {};
      return send(200, await handler(body));
    } catch (error) {
      const code = error?.code === 'busy' ? 409 : (error?.status ?? 500);
      return send(code, { error: String(error?.message ?? 'Fehler') });
    }
  });

  /**
   * What runs by itself: the daily backup, the restart of a server that has
   * stopped answering, and keeping the autostart setting applied.
   */
  let unhealthyChecks = 0;
  async function tick(now = new Date()) {
    if (jobs.busy) return;
    await applyAutostart().catch(() => {});
    if (settings.get('stoppedByUser')) return;

    const info = await inspect(CONTAINERS.server);
    // A process that died is restarted by Docker. One that is running and no
    // longer answers is not — Docker only marks it unhealthy — so that case
    // is handled here, after three checks in a row.
    unhealthyChecks = info?.running && info.health === 'unhealthy' ? unhealthyChecks + 1 : 0;
    if (unhealthyChecks >= 3) {
      unhealthyChecks = 0;
      jobs.start('watchdog', async (say) => {
        say('Der Server antwortet nicht mehr und wird neu gestartet.');
        await restart(CONTAINERS.server);
      });
      return;
    }

    const day = `${now.getFullYear()}-${now.getMonth() + 1}-${now.getDate()}`;
    if (now.getHours() >= config.backupHour && settings.get('lastAutoBackupDay') !== day && info?.running) {
      settings.set({ lastAutoBackupDay: day });
      runBackup('auto');
    }
  }

  return { server, tick, config, jobs, settings, backups, startAll, stopAll, applyAutostart };
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const manager = createManager();
  manager.server.listen(8787, '0.0.0.0', () => {
    console.log(`Privio dashboard: http://127.0.0.1:${manager.config.port} (this computer only)`);
  });
  setInterval(() => manager.tick().catch((error) => console.error('tick failed:', error.message)), 60_000);
  for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => manager.server.close(() => process.exit(0)));
}
