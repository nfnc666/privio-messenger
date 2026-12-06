import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { runtime } from '../../src/docker.mjs';
import { Backups } from '../../src/backup.mjs';

const here = dirname(fileURLToPath(import.meta.url));

/**
 * A folder standing in for one installation: the fake Docker's state, a data
 * folder with media in it, a backup folder, and a real age key.
 */
export function installation({ media = { 'ab/cdef.bin': 'sealed-one', 'ab/0123.bin': 'sealed-two' } } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'privio-manager-test-'));
  const fake = join(root, 'docker');
  mkdirSync(fake);
  process.env.FAKE_DOCKER_DIR = fake;
  runtime.docker = join(here, 'fake-docker.mjs');

  const state = (name, value) => writeFileSync(join(fake, `${name}.json`), JSON.stringify(value));
  state('privio-db', { running: true, health: 'healthy' });
  state('privio-server', { running: true, health: 'healthy', commit: 'a'.repeat(40) });
  state('privio-tunnel', { running: true });
  writeFileSync(join(fake, 'database.bin'), 'PGDMP-the-database-as-it-was');

  const dataDir = join(root, 'data');
  for (const [path, content] of Object.entries(media)) {
    mkdirSync(dirname(join(dataDir, 'media', path)), { recursive: true });
    writeFileSync(join(dataDir, 'media', path), content);
  }
  mkdirSync(join(dataDir, 'media'), { recursive: true });

  mkdirSync(join(root, 'secrets'));
  const keyFile = join(root, 'secrets', 'backup-key.txt');
  writeFileSync(keyFile, execFileSync('age-keygen', [], { stdio: ['ignore', 'pipe', 'ignore'] }));

  const backupDir = join(root, 'backups');
  const backups = new Backups({ backupDir, dataDir, keyFile, workDir: root, mediaOwner: null });
  return {
    root,
    fake,
    dataDir,
    backupDir,
    keyFile,
    backups,
    state,
    readState: (name) => JSON.parse(readFileSync(join(fake, `${name}.json`), 'utf8')),
    /** Every `docker …` the code under test ran, as argument lists. */
    calls: () =>
      (existsSync(join(fake, 'calls.log')) ? readFileSync(join(fake, 'calls.log'), 'utf8') : '')
        .trim()
        .split('\n')
        .filter(Boolean)
        .map((line) => JSON.parse(line)),
  };
}
