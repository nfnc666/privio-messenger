import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { CONTAINERS, exec, inspect, logs, stats } from './docker.mjs';

const run = promisify(execFile);

/**
 * What the dashboard shows about the server: whether it runs, how busy it is,
 * and a handful of counts.
 *
 * Counts and nothing else. There is no query here that reads a message, a
 * name, an address or a key — the numbers are the ones the operator panel
 * already shows (`server/src/services/admin.ts`), and they are asked of the
 * database from inside its own container, so no password and no network path
 * to the database exist in this process.
 */

const COUNTS_SQL = `
  SELECT
    (SELECT count(*) FROM accounts WHERE deleted_at IS NULL),
    (SELECT count(*) FROM devices WHERE revoked_at IS NULL),
    (SELECT count(*) FROM sessions WHERE revoked_at IS NULL AND expires_at > now()),
    (SELECT count(*) FROM envelopes),
    pg_database_size(current_database())
`;

export async function counts() {
  const result = await exec(
    CONTAINERS.db,
    ['psql', '-U', 'privio', '-d', 'privio', '-At', '-F', ',', '-c', COUNTS_SQL],
    { timeoutMs: 15_000 },
  );
  if (result.code !== 0) return null;
  const [accounts, devices, sessions, queued, databaseBytes] = result.stdout
    .trim()
    .split(',')
    .map((value) => Number(value));
  if (![accounts, devices, sessions, queued, databaseBytes].every(Number.isFinite)) return null;
  return { accounts, devices, sessions, queued, databaseBytes };
}

/**
 * How many connections are open to the server's port right now.
 *
 * Read from the kernel's table inside the server's container, because the
 * server keeps no count of its own and adding a route that reports one would
 * be a new thing reachable through the tunnel. It includes idle connections
 * the tunnel keeps ready, so it is "about how many", and the dashboard says so.
 */
export function countConnections(procNetTcp, port = 8080) {
  const wanted = port.toString(16).toUpperCase().padStart(4, '0');
  let open = 0;
  for (const line of procNetTcp.split('\n')) {
    const fields = line.trim().split(/\s+/);
    if (fields.length < 4 || !fields[1]?.includes(':')) continue;
    const [local, remote, state] = [fields[1], fields[2], fields[3]];
    if (state !== '01') continue; // 01 is ESTABLISHED
    if (!local.toUpperCase().endsWith(`:${wanted}`)) continue;
    // The container's own health check, talking to itself.
    if (remote.toUpperCase().startsWith('0100007F:')) continue;
    open += 1;
  }
  return open;
}

export async function connections() {
  const result = await exec(
    CONTAINERS.server,
    // tcp6 is missing where the kernel has no IPv6, and a missing file must
    // not turn the whole answer into "unknown".
    ['sh', '-c', 'cat /proc/net/tcp; cat /proc/net/tcp6 2>/dev/null; true'],
    { timeoutMs: 10_000 },
  );
  return result.code === 0 ? countConnections(result.stdout) : null;
}

const QUICK_URL = /https:\/\/[a-z0-9-]+\.trycloudflare\.com/g;

/** What the tunnel's own log says about itself. */
export function readTunnelLog(lines) {
  let quickUrl = null;
  let connected = false;
  for (const line of lines) {
    const found = line.match(QUICK_URL);
    if (found) quickUrl = found[found.length - 1];
    if (/Registered tunnel connection/i.test(line)) connected = true;
    if (/(Unregistered tunnel connection|Lost connection|no more connections active)/i.test(line)) {
      connected = false;
    }
  }
  return { quickUrl, connected };
}

export async function tunnel({ mode, publicUrl }) {
  if (mode !== 'named' && mode !== 'quick') {
    return { mode: 'none', running: false, connected: false, url: null };
  }
  const info = await inspect(CONTAINERS.tunnel);
  if (!info) return { mode, running: false, connected: false, url: mode === 'named' ? publicUrl || null : null };
  const log = readTunnelLog(await logs(CONTAINERS.tunnel, { tail: 400 }));
  return {
    mode,
    running: info.running,
    connected: info.running && log.connected,
    url: mode === 'named' ? publicUrl || null : log.quickUrl,
    startedAt: info.startedAt,
  };
}

/**
 * Asks the public address for the server's health, from here, through
 * Cloudflare — the one check that says a phone on mobile data would get in.
 */
export async function checkPublic(url, { fetchImpl = fetch, timeoutMs = 8_000 } = {}) {
  if (!url) return null;
  const started = Date.now();
  try {
    const response = await fetchImpl(`${url.replace(/\/+$/, '')}/health`, {
      signal: AbortSignal.timeout(timeoutMs),
      redirect: 'error',
    });
    const body = await response.json().catch(() => null);
    return {
      ok: response.ok && body?.status === 'ok',
      status: response.status,
      milliseconds: Date.now() - started,
    };
  } catch (error) {
    return { ok: false, status: 0, milliseconds: Date.now() - started, error: String(error?.name ?? 'error') };
  }
}

async function folderBytes(path) {
  try {
    const { stdout } = await run('du', ['-sb', path], { timeout: 30_000 });
    return Number(stdout.split(/\s+/)[0]) || 0;
  } catch {
    return null;
  }
}

async function freeBytes(path) {
  try {
    const { stdout } = await run('df', ['-B1', '--output=avail', path], { timeout: 10_000 });
    return Number(stdout.trim().split('\n').pop()) || null;
  } catch {
    return null;
  }
}

export async function disk({ mediaDir, backupDir }) {
  const [media, backups, free] = await Promise.all([
    folderBytes(mediaDir),
    folderBytes(backupDir),
    freeBytes(backupDir),
  ]);
  return { mediaBytes: media, backupBytes: backups, freeBytes: free };
}

/**
 * The server's warnings and errors, reduced to what happened and when.
 *
 * The server logs structured lines and no message content, no addresses and
 * no user agents. Even so only four fields are passed on — time, level, the
 * message and an error's own text — so a field somebody adds to a log line
 * later does not appear here by accident.
 */
export function readServerLog(lines, { limit = 100 } = {}) {
  const entries = [];
  for (const line of lines) {
    let parsed;
    try {
      parsed = JSON.parse(line);
    } catch {
      continue;
    }
    if (typeof parsed?.level !== 'number' || parsed.level < 40) continue;
    entries.push({
      at: typeof parsed.time === 'number' ? new Date(parsed.time).toISOString() : null,
      level: parsed.level >= 50 ? 'error' : 'warning',
      message: String(parsed.msg ?? '').slice(0, 400),
      error: parsed.err?.message ? String(parsed.err.message).slice(0, 300) : null,
    });
  }
  return entries.slice(-limit).reverse();
}

export async function errorLog() {
  return readServerLog(await logs(CONTAINERS.server, { tail: 1500 }));
}

export async function overview({ mode, publicUrl }) {
  const [server, db, tunnelState, tunnelInfo, manager] = await Promise.all([
    inspect(CONTAINERS.server),
    inspect(CONTAINERS.db),
    tunnel({ mode, publicUrl }),
    inspect(CONTAINERS.tunnel),
    inspect(CONTAINERS.manager),
  ]);
  // `docker stats` fails as a whole when one name does not exist — a setup
  // without a tunnel has no tunnel container — so only running ones are asked.
  const present = [
    [CONTAINERS.server, server],
    [CONTAINERS.db, db],
    [CONTAINERS.tunnel, tunnelInfo],
    [CONTAINERS.manager, manager],
  ]
    .filter(([, info]) => info?.running)
    .map(([name]) => name);
  const usage = present.length > 0 ? await stats(present) : [];
  const up = server?.running === true;
  const [numbers, open] = await Promise.all([
    db?.running ? counts() : null,
    up ? connections() : null,
  ]);
  return {
    server: server && {
      running: server.running,
      health: server.health,
      startedAt: server.startedAt,
      commit: server.commit,
      autostart: server.restartPolicy === 'unless-stopped' || server.restartPolicy === 'always',
    },
    database: db && { running: db.running, health: db.health, startedAt: db.startedAt },
    tunnel: tunnelState,
    counts: numbers,
    connections: open,
    usage,
  };
}
