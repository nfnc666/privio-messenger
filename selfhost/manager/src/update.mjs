import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { CONTAINERS, docker, inspect, waitHealthy } from './docker.mjs';

const run = promisify(execFile);

/**
 * Updating the server: build the newest commit, start it, and go back to the
 * old one if the new one does not come up.
 *
 * Built by Docker straight from the repository's address, at an exact commit,
 * so what runs is what that commit says and the folder on this computer is
 * not touched. This updates the *server*. The dashboard itself, the compose
 * file and the scripts are updated by UPDATE-PRIVIO.bat, which uses the Git
 * on this computer.
 */

const SHA = /^[0-9a-f]{40}$/;

/** The commit a branch or tag points at right now, asked of the repository. */
export async function latestCommit(repository, ref, { runner = run } = {}) {
  const { stdout } = await runner('git', ['ls-remote', repository, ref], { timeout: 30_000 });
  const sha = stdout.trim().split(/\s+/)[0] ?? '';
  if (!SHA.test(sha)) throw new Error(`"${ref}" wurde im Repository nicht gefunden.`);
  return sha;
}

export async function check({ repository, ref }) {
  const [latest, server] = await Promise.all([latestCommit(repository, ref), inspect(CONTAINERS.server)]);
  const current = server?.commit && SHA.test(server.commit) ? server.commit : null;
  return { current, latest, available: current !== latest };
}

// The installation's folder is mounted at /stack, read-only. Compose reads the
// `.env` beside the compose file by itself.
const compose = (args, options) =>
  docker(['compose', '-p', 'privio', '--project-directory', '/stack', '-f', '/stack/docker-compose.yml', ...args], options);

/**
 * @param {{ repository: string, ref: string, backups: import('./backup.mjs').Backups, runner?: Function, healthTimeoutMs?: number }} options
 */
export async function install({ repository, ref, backups, runner, healthTimeoutMs = 180_000 }, say) {
  const sha = await latestCommit(repository, ref, runner ? { runner } : {});
  say(`Neuester Stand von ${ref}: ${sha.slice(0, 10)}`);

  say('Vor dem Update wird ein Backup erstellt …');
  const backup = await backups.create('pre-update', say);

  say('Der Server wird aus dem Quellcode gebaut. Das dauert einige Minuten …');
  const built = await docker(
    ['build', '--label', `privio.commit=${sha}`, '-t', 'privio-server:candidate', `${repository}#${sha}`],
    { timeoutMs: 45 * 60_000 },
  );
  if (built.code !== 0) {
    throw new Error(`Der Bau ist fehlgeschlagen; es läuft weiter die bisherige Version. ${built.stderr.trim().split('\n').pop() ?? ''}`);
  }

  // The image that is running now is kept under another name, so going back
  // is a matter of pointing the name at it again.
  await docker(['tag', 'privio-server:local', 'privio-server:previous']);
  await docker(['tag', 'privio-server:candidate', 'privio-server:local']);

  say('Der neue Server wird gestartet …');
  const started = await compose(['up', '-d', '--no-build', '--no-deps', 'server'], { timeoutMs: 5 * 60_000 });
  const healthy = started.code === 0 && (await waitHealthy(CONTAINERS.server, { timeoutMs: healthTimeoutMs, pollMs: Math.min(2_000, healthTimeoutMs) }));
  if (healthy) {
    say(`Aktualisiert auf ${sha.slice(0, 10)}. Das Backup von davor: ${backup.name}.`);
    return { commit: sha, backup: backup.name };
  }

  say('Der neue Server wurde nicht gesund. Die vorherige Version wird wieder gestartet …');
  await docker(['tag', 'privio-server:previous', 'privio-server:local']);
  await compose(['up', '-d', '--no-build', '--no-deps', 'server'], { timeoutMs: 5 * 60_000 });
  const back = await waitHealthy(CONTAINERS.server, { timeoutMs: healthTimeoutMs, pollMs: Math.min(2_000, healthTimeoutMs) });
  throw new Error(
    back
      ? `Das Update wurde zurückgenommen; es läuft wieder die vorherige Version. Falls die neue Version die Datenbank schon umgebaut hat, hilft das Backup ${backup.name}.`
      : `Weder die neue noch die vorherige Version startet. Das Backup von vor dem Update: ${backup.name}.`,
  );
}
