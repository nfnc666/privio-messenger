import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { createReadStream, createWriteStream } from 'node:fs';
import { chown, mkdir, mkdtemp, readFile, readdir, rename, rm, stat, unlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { CONTAINERS, exec, runtime, start, stop, waitHealthy } from './docker.mjs';

/**
 * Backups: the database and the media folder in one file, encrypted.
 *
 * Encrypted with `age` (https://age-encryption.org), to a key generated on
 * this machine at installation — an existing, reviewed tool, called as a
 * program; nothing here implements any cryptography. A backup can be copied
 * anywhere, and without `secrets/backup-key.txt` it opens for nobody,
 * including whoever holds the disk it is copied to. The other side of that:
 * lose the key file and every backup is noise. SELF-HOSTING.md says where to
 * keep a copy.
 *
 * Inside the encrypted file is a plain tar:
 *
 *   manifest.json   what this is, when, and the checksum of the dump
 *   database.dump   `pg_dump -Fc`, made by the database's own tools
 *   media/          the attachment folder, which holds only blobs the
 *                   clients encrypted before uploading
 *
 * The `.env` file is deliberately not in it: it holds the key that seals
 * two-factor secrets, and that key is only worth anything while it is kept
 * apart from the database it protects.
 */

const NAME = /^privio-backup-(\d{8})-(\d{6})-(auto|manual|pre-restore|pre-update)\.tar\.age$/;

export function backupName(kind, now = new Date()) {
  const pad = (value) => String(value).padStart(2, '0');
  const day = `${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}`;
  const time = `${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}`;
  return `privio-backup-${day}-${time}-${kind}.tar.age`;
}

/** Only a name this module wrote itself is ever opened, deleted or restored. */
export function isBackupName(name) {
  return typeof name === 'string' && NAME.test(name);
}

function parseName(name) {
  const match = NAME.exec(name);
  if (!match) return null;
  const [, day, time, kind] = match;
  const createdAt = new Date(
    Number(day.slice(0, 4)),
    Number(day.slice(4, 6)) - 1,
    Number(day.slice(6, 8)),
    Number(time.slice(0, 2)),
    Number(time.slice(2, 4)),
    Number(time.slice(4, 6)),
  );
  return { name, kind, createdAt };
}

/** Runs one program, optionally reading and writing streams. */
function runProgram(command, args, { stdin, stdout } = {}) {
  return new Promise((resolve) => {
    const child = spawn(command, args, { stdio: ['pipe', 'pipe', 'pipe'] });
    let err = '';
    let out = '';
    child.stderr.on('data', (chunk) => {
      err = (err + chunk).slice(-8_000);
    });
    if (stdout) child.stdout.pipe(stdout);
    else child.stdout.on('data', (chunk) => (out += chunk));
    child.on('error', (error) => resolve({ code: 127, stdout: out, stderr: String(error.message) }));
    child.on('close', (code) => resolve({ code: code ?? 1, stdout: out, stderr: err }));
    child.stdin.on('error', () => {});
    if (stdin) stdin.pipe(child.stdin);
    else child.stdin.end();
  });
}

/** `left | right`, without a shell. Resolves with both exit codes. */
function pipe(left, right) {
  return new Promise((resolve) => {
    const a = spawn(left.command, left.args, { stdio: ['ignore', 'pipe', 'pipe'] });
    const b = spawn(right.command, right.args, { stdio: ['pipe', 'pipe', 'pipe'] });
    let errA = '';
    let errB = '';
    let outB = '';
    a.stderr.on('data', (chunk) => (errA = (errA + chunk).slice(-8_000)));
    b.stderr.on('data', (chunk) => (errB = (errB + chunk).slice(-8_000)));
    b.stdout.on('data', (chunk) => (outB += chunk));
    b.stdin.on('error', () => {});
    a.stdout.pipe(b.stdin);
    const codes = {};
    const done = () => {
      if (codes.a === undefined || codes.b === undefined) return;
      resolve({ left: codes.a, right: codes.b, stdout: outB, stderr: `${errA}${errB}`.trim() });
    };
    a.on('error', () => ((codes.a = 127), done()));
    b.on('error', () => ((codes.b = 127), done()));
    a.on('close', (code) => ((codes.a = code ?? 1), done()));
    b.on('close', (code) => ((codes.b = code ?? 1), done()));
  });
}

async function sha256(path) {
  const hash = createHash('sha256');
  for await (const chunk of createReadStream(path)) hash.update(chunk);
  return hash.digest('hex');
}

async function countFiles(dir) {
  let files = 0;
  let bytes = 0;
  let entries;
  try {
    entries = await readdir(dir, { withFileTypes: true });
  } catch {
    return { files, bytes };
  }
  for (const entry of entries) {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) {
      const inner = await countFiles(path);
      files += inner.files;
      bytes += inner.bytes;
    } else if (entry.isFile()) {
      files += 1;
      bytes += (await stat(path)).size;
    }
  }
  return { files, bytes };
}

export class Backups {
  /**
   * @param {{ backupDir: string, dataDir: string, keyFile: string, workDir?: string, mediaOwner?: number | null }} paths
   */
  constructor({ backupDir, dataDir, keyFile, workDir = tmpdir(), mediaOwner = 1000 }) {
    this.backupDir = backupDir;
    this.dataDir = dataDir;
    this.keyFile = keyFile;
    this.workDir = workDir;
    this.mediaOwner = mediaOwner;
  }

  /** The public half of the key, which is all that encrypting needs. */
  async recipient() {
    let text;
    try {
      text = await readFile(this.keyFile, 'utf8');
    } catch {
      throw new Error('Der Backup-Schlüssel fehlt (secrets/backup-key.txt). INSTALL-PRIVIO.bat legt ihn an.');
    }
    const match = text.match(/public key:\s*(age1[0-9a-z]+)/);
    if (!match) throw new Error('secrets/backup-key.txt enthält keinen gültigen age-Schlüssel.');
    return match[1];
  }

  async list() {
    let names;
    try {
      names = await readdir(this.backupDir);
    } catch {
      return [];
    }
    const found = [];
    for (const name of names) {
      const parsed = parseName(name);
      if (!parsed) continue;
      const info = await stat(join(this.backupDir, name));
      found.push({ ...parsed, createdAt: parsed.createdAt.toISOString(), bytes: info.size });
    }
    return found.sort((a, b) => (a.name < b.name ? 1 : -1));
  }

  /** Writes a new backup and returns its name. */
  async create(kind, say = () => {}) {
    const recipient = await this.recipient();
    await mkdir(this.backupDir, { recursive: true });
    const work = await mkdtemp(join(this.workDir, 'privio-backup-'));
    const name = backupName(kind);
    const target = join(this.backupDir, name);
    const partial = `${target}.partial`;
    try {
      say('Datenbank wird gesichert …');
      const dump = join(work, 'database.dump');
      const dumped = await exec(CONTAINERS.db, ['pg_dump', '-U', 'privio', '-d', 'privio', '-Fc'], {
        stdoutTo: createWriteStream(dump),
        timeoutMs: 30 * 60_000,
      });
      const dumpInfo = await stat(dump).catch(() => null);
      if (dumped.code !== 0 || !dumpInfo || dumpInfo.size === 0) {
        throw new Error(`Die Datenbank ließ sich nicht sichern. ${dumped.stderr.trim()}`.trim());
      }

      const mediaDir = join(this.dataDir, 'media');
      await mkdir(mediaDir, { recursive: true });
      const media = await countFiles(mediaDir);
      const manifest = {
        format: 1,
        createdAt: new Date().toISOString(),
        kind,
        database: { bytes: dumpInfo.size, sha256: await sha256(dump) },
        media,
      };
      await writeFile(join(work, 'manifest.json'), `${JSON.stringify(manifest, null, 2)}\n`);

      say(`Medien werden gesichert (${media.files} Dateien) und alles wird verschlüsselt …`);
      const packed = await pipe(
        {
          command: 'tar',
          args: ['-cf', '-', '-C', work, 'manifest.json', 'database.dump', '-C', this.dataDir, 'media'],
        },
        { command: 'age', args: ['-r', recipient, '-o', partial] },
      );
      if (packed.left !== 0 || packed.right !== 0) {
        throw new Error(`Das Backup ließ sich nicht schreiben. ${packed.stderr}`.trim());
      }
      await rename(partial, target);
      const written = await stat(target);
      say(`Fertig: ${name} (${written.size} Bytes).`);
      return { name, bytes: written.size, manifest };
    } finally {
      await rm(work, { recursive: true, force: true });
      await unlink(partial).catch(() => {});
    }
  }

  /**
   * Opens a backup all the way through and checks what is inside against
   * what it says about itself. Changes nothing.
   */
  async verify(name, say = () => {}) {
    if (!isBackupName(name)) throw new Error('Kein gültiger Backup-Name.');
    const file = join(this.backupDir, name);
    await stat(file).catch(() => {
      throw new Error('Dieses Backup gibt es nicht.');
    });
    const work = await mkdtemp(join(this.workDir, 'privio-verify-'));
    try {
      say('Backup wird entschlüsselt und vollständig gelesen …');
      // age authenticates every chunk it decrypts, so a file that was cut
      // short, altered, or made for another key stops here.
      const listed = await pipe(
        { command: 'age', args: ['-d', '-i', this.keyFile, file] },
        { command: 'tar', args: ['-tf', '-'] },
      );
      if (listed.left !== 0 || listed.right !== 0) {
        throw new Error('Das Backup ist beschädigt oder gehört zu einem anderen Schlüssel.');
      }
      const entries = listed.stdout.split('\n').filter(Boolean);
      const mediaFiles = entries.filter((entry) => entry.startsWith('media/') && !entry.endsWith('/')).length;

      const extracted = await pipe(
        { command: 'age', args: ['-d', '-i', this.keyFile, file] },
        { command: 'tar', args: ['-xf', '-', '-C', work, 'manifest.json', 'database.dump'] },
      );
      if (extracted.left !== 0 || extracted.right !== 0) {
        throw new Error('Im Backup fehlen die Datenbank oder die Beschreibung.');
      }
      const manifest = JSON.parse(await readFile(join(work, 'manifest.json'), 'utf8'));
      const dump = join(work, 'database.dump');
      if ((await sha256(dump)) !== manifest.database?.sha256) {
        throw new Error('Die Prüfsumme der Datenbank stimmt nicht.');
      }
      if (mediaFiles !== manifest.media?.files) {
        throw new Error(`Es fehlen Mediendateien: ${mediaFiles} von ${manifest.media?.files}.`);
      }
      say('Datenbank-Sicherung wird von PostgreSQL geprüft …');
      const readable = await exec(CONTAINERS.db, ['pg_restore', '--list'], {
        input: createReadStream(dump),
        timeoutMs: 10 * 60_000,
      });
      if (readable.code !== 0) throw new Error('PostgreSQL kann die Datenbank-Sicherung nicht lesen.');
      say('Das Backup ist vollständig und lesbar.');
      return { name, manifest, mediaFiles };
    } finally {
      await rm(work, { recursive: true, force: true });
    }
  }

  /**
   * Puts a backup back: the database and the media folder become what they
   * were when it was made.
   *
   * Checked first, and the present state is backed up first, so the way back
   * exists before anything is replaced. The database goes in as one
   * transaction — it is all there afterwards, or nothing changed.
   */
  async restore(name, say = () => {}, { tunnelRunning = false } = {}) {
    await this.verify(name, say);
    say('Der jetzige Stand wird zuerst gesichert …');
    const before = await this.create('pre-restore', say);

    const file = join(this.backupDir, name);
    const work = await mkdtemp(join(this.workDir, 'privio-restore-'));
    const media = join(this.dataDir, 'media');
    const incoming = join(this.dataDir, `media.restore-${Date.now()}`);
    const previous = join(this.dataDir, `media.before-${Date.now()}`);
    try {
      say('Server wird angehalten …');
      if (tunnelRunning) await stop(CONTAINERS.tunnel);
      await stop(CONTAINERS.server);

      await mkdir(incoming, { recursive: true });
      const unpacked = await pipe(
        { command: 'age', args: ['-d', '-i', this.keyFile, file] },
        { command: 'tar', args: ['-xf', '-', '-C', work] },
      );
      if (unpacked.left !== 0 || unpacked.right !== 0) throw new Error('Das Backup ließ sich nicht entpacken.');

      say('Datenbank wird zurückgespielt …');
      const restored = await exec(
        CONTAINERS.db,
        ['pg_restore', '-U', 'privio', '-d', 'privio', '--clean', '--if-exists', '--no-owner', '--single-transaction', '--exit-on-error'],
        { input: createReadStream(join(work, 'database.dump')), timeoutMs: 60 * 60_000 },
      );
      if (restored.code !== 0) {
        throw new Error(`Die Datenbank wurde nicht verändert: ${restored.stderr.trim().split('\n').pop()}`);
      }

      say('Medien werden zurückgespielt …');
      await rm(incoming, { recursive: true, force: true });
      await rename(join(work, 'media'), incoming).catch(async () => {
        // Another filesystem than the work folder: copy instead of move.
        const copied = await runProgram('cp', ['-a', join(work, 'media'), incoming]);
        if (copied.code !== 0) throw new Error('Die Medien ließen sich nicht kopieren.');
      });
      if (this.mediaOwner !== null) {
        await runProgram('chown', ['-R', `${this.mediaOwner}:${this.mediaOwner}`, incoming]);
      }
      await rename(media, previous).catch(() => {});
      await rename(incoming, media);
      await rm(previous, { recursive: true, force: true });
      if (this.mediaOwner !== null) await chown(media, this.mediaOwner, this.mediaOwner).catch(() => {});
    } finally {
      await rm(work, { recursive: true, force: true });
      await rm(incoming, { recursive: true, force: true });
      say('Server wird wieder gestartet …');
      await start(CONTAINERS.server);
      if (tunnelRunning) await start(CONTAINERS.tunnel);
    }
    const healthy = await waitHealthy(CONTAINERS.server, { timeoutMs: 120_000 });
    if (!healthy) throw new Error('Der Server meldet sich nach der Wiederherstellung nicht gesund.');
    say(`Wiederhergestellt. Der Stand davor liegt in ${before.name}.`);
    return { restored: name, previous: before.name };
  }

  /**
   * Copies a database from somewhere else — the old Render one — into this
   * installation. For moving here, once.
   *
   * The other database is only read: `pg_dump` opens it, reads it and closes
   * it, and nothing is ever written there. Here, the present state is backed
   * up first, the copy is checked for being a Privio database before anything
   * is replaced, and it goes in as one transaction.
   *
   * The dump runs in a throwaway `postgres` container on Docker's ordinary
   * network, because the database network here has, on purpose, no way out.
   * Media (attachments) are not copied: Render's disk has no way to be read
   * from outside, and they expire after 30 days anyway — see SELF-HOSTING.md.
   */
  async importDatabase(sourceUrl, say = () => {}, { network = 'bridge', pgImage = 'postgres:17-alpine' } = {}) {
    if (!/^postgres(ql)?:\/\/[^\s]+$/.test(sourceUrl ?? '')) {
      throw new Error('Bitte die externe Verbindungsadresse der alten Datenbank angeben (postgres://…).');
    }
    const work = await mkdtemp(join(this.workDir, 'privio-import-'));
    const dump = join(work, 'database.dump');
    try {
      say('Die alte Datenbank wird gelesen (nur lesen, dort wird nichts verändert) …');
      const read = await new Promise((resolve) => {
        // The address goes in as an environment variable of the container, not
        // as an argument, so it does not appear in the process list.
        const child = spawn(runtime.docker, ['run', '--rm', '-i', '--network', network, '-e', 'SOURCE', pgImage,
          'sh', '-c', 'exec pg_dump --no-owner --no-privileges -Fc "$SOURCE"'], {
          stdio: ['ignore', 'pipe', 'pipe'],
          env: { ...process.env, SOURCE: sourceUrl },
        });
        let err = '';
        child.stdout.pipe(createWriteStream(dump));
        child.stderr.on('data', (chunk) => (err = (err + chunk).slice(-4000)));
        child.on('close', (code) => resolve({ code, err }));
        child.on('error', (error) => resolve({ code: 127, err: String(error.message) }));
      });
      if (read.code !== 0) {
        throw new Error(`Die alte Datenbank ließ sich nicht lesen. ${read.err.replace(sourceUrl, '<Adresse>').trim().split('\n').pop() ?? ''}`);
      }
      const listed = await exec(CONTAINERS.db, ['pg_restore', '--list'], { input: createReadStream(dump), timeoutMs: 10 * 60_000 });
      if (listed.code !== 0 || !/TABLE public accounts /.test(listed.stdout) || !/TABLE public envelopes /.test(listed.stdout)) {
        throw new Error('Das ist keine PRIVIO-Datenbank (Tabellen accounts/envelopes fehlen). Hier wurde nichts verändert.');
      }

      say('Der jetzige Stand hier wird zuerst gesichert …');
      const before = await this.create('pre-restore', say);

      say('Server wird angehalten …');
      await stop(CONTAINERS.server);
      try {
        say('Daten werden übernommen …');
        const restored = await exec(
          CONTAINERS.db,
          ['pg_restore', '-U', 'privio', '-d', 'privio', '--clean', '--if-exists', '--no-owner', '--no-privileges', '--single-transaction', '--exit-on-error'],
          { input: createReadStream(dump), timeoutMs: 60 * 60_000 },
        );
        if (restored.code !== 0) {
          throw new Error(`Hier wurde nichts verändert: ${restored.stderr.trim().split('\n').pop()}`);
        }
      } finally {
        say('Server wird gestartet (er bringt die Datenbank selbst auf den neuesten Stand) …');
        await start(CONTAINERS.server);
      }
      if (!(await waitHealthy(CONTAINERS.server, { timeoutMs: 180_000 }))) {
        throw new Error(`Der Server startet mit den übernommenen Daten nicht. Zurück geht es mit ${before.name}.`);
      }
      const counted = await exec(CONTAINERS.db, ['psql', '-U', 'privio', '-d', 'privio', '-At', '-c', 'SELECT count(*) FROM accounts WHERE deleted_at IS NULL']);
      say(`Übernommen: ${counted.stdout.trim()} Konten. Der Stand davor liegt in ${before.name}.`);
      return { accounts: Number(counted.stdout.trim()), previous: before.name };
    } finally {
      await rm(work, { recursive: true, force: true });
    }
  }

  /**
   * Deletes automatic backups that are older than [keepDays], always leaving
   * the three newest. A backup somebody made by hand is never deleted here.
   */
  async prune(keepDays, now = new Date()) {
    const all = await this.list();
    const disposable = all.filter((backup) => backup.kind !== 'manual');
    const cutoff = now.getTime() - keepDays * 24 * 60 * 60_000;
    const removed = [];
    for (const [index, backup] of disposable.entries()) {
      if (index < 3) continue;
      if (new Date(backup.createdAt).getTime() >= cutoff) continue;
      await unlink(join(this.backupDir, backup.name));
      removed.push(backup.name);
    }
    return removed;
  }
}
