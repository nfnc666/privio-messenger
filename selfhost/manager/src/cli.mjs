#!/usr/bin/env node
import { execFile } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { Backups, isBackupName } from './backup.mjs';

const run = promisify(execFile);

/**
 * What the Windows scripts call, so that everything which decides something
 * is in one tested place and a .bat file only ever starts it.
 *
 *   init <folder>              create .env, the backup key and the folders
 *   set <folder> <KEY> <value> change one setting in .env
 *   get <folder> <KEY>         print one setting
 *   turn <folder> <public IPv4> set up the TURN server for calls (turn.env)
 *   backup | verify <name> | restore <name>
 *   import                     copy the old (Render) database here; SOURCE_DATABASE_URL
 */

/** Reads KEY=value lines. Comments and blank lines are kept as they are. */
export function parseEnv(text) {
  const values = {};
  for (const raw of text.split('\n')) {
    const line = raw.replace(/\r$/, '');
    const match = /^([A-Z][A-Z0-9_]*)=(.*)$/.exec(line);
    if (match) values[match[1]] = match[2];
  }
  return values;
}

/** Sets KEY in the text of an env file, in place if it is there already. */
export function setEnv(text, key, value) {
  if (!/^[A-Z][A-Z0-9_]*$/.test(key)) throw new Error(`"${key}" ist kein gültiger Name.`);
  if (/[\r\n]/.test(value)) throw new Error('Ein Wert darf keinen Zeilenumbruch enthalten.');
  const lines = text.replace(/\r\n/g, '\n').split('\n');
  const at = lines.findIndex((line) => line.startsWith(`${key}=`));
  if (at >= 0) lines[at] = `${key}=${value}`;
  else lines.push(`${key}=${value}`);
  return lines.join('\n');
}

/**
 * Prepares a folder for its first start. Never replaces anything that is
 * already there: a second run of the installer must not change a password the
 * database was created with, or a key that existing backups are sealed to.
 */
export async function init(folder, { keygen = defaultKeygen } = {}) {
  const made = [];
  const envPath = join(folder, '.env');
  let env = existsSync(envPath)
    ? readFileSync(envPath, 'utf8')
    : readFileSync(join(folder, '.env.example'), 'utf8');
  if (!existsSync(envPath)) made.push('.env');
  const current = parseEnv(env);
  // Hex, because the password is written into a database address and must
  // need no escaping there.
  if (!current.POSTGRES_PASSWORD) {
    env = setEnv(env, 'POSTGRES_PASSWORD', randomBytes(32).toString('hex'));
    made.push('Datenbank-Passwort');
  }
  if (!current.TOTP_SECRET_KEY) {
    env = setEnv(env, 'TOTP_SECRET_KEY', randomBytes(32).toString('base64'));
    made.push('Schlüssel für die Zwei-Faktor-Geheimnisse');
  }
  writeFileSync(envPath, env, { mode: 0o600 });

  for (const dir of ['backups', 'state', 'secrets']) mkdirSync(join(folder, dir), { recursive: true });
  const keyPath = join(folder, 'secrets', 'backup-key.txt');
  if (!existsSync(keyPath)) {
    writeFileSync(keyPath, await keygen(), { mode: 0o600 });
    made.push('Backup-Schlüssel (secrets/backup-key.txt)');
  }
  return made;
}

/**
 * A public IPv4 address in dotted form, and nothing a TURN server could be
 * pointed at inside this network: no private, loopback, link-local, shared
 * (carrier NAT) or multicast range. Those would announce an address the
 * phones on the internet cannot reach, and calls would fail without a word.
 */
export function isPublicIPv4(text) {
  const match = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(text ?? '');
  if (!match) return false;
  const [a, b] = match.slice(1, 3).map(Number);
  if (match.slice(1).some((part) => Number(part) > 255 || (part.length > 1 && part.startsWith('0')))) {
    return false;
  }
  if (a === 0 || a === 10 || a === 127 || a >= 224) return false;
  if (a === 169 && b === 254) return false;
  if (a === 172 && b >= 16 && b <= 31) return false;
  if (a === 192 && b === 168) return false;
  if (a === 100 && b >= 64 && b <= 127) return false;
  return true;
}

/** The relay ports, the same on the router, on Windows and in the container. */
export const TURN_RELAY_PORTS = { min: 49160, max: 49200 };

/**
 * Writes turn.env: the shared secret the server and the TURN server sign and
 * check call credentials with, the address the TURN server announces, and
 * the ICE_SERVERS the server hands to the apps.
 *
 * A file of its own rather than lines in .env, so that an installation that
 * never sets calls up passes the server nothing at all, exactly as before.
 * The secret is kept when the file is there already: a new one would only
 * cost the calls that are running.
 */
export function setUpTurn(folder, publicIp) {
  if (!isPublicIPv4(publicIp)) {
    throw new Error(
      `"${publicIp}" ist keine öffentliche IPv4-Adresse. Gemeint ist die Adresse deines Internet-Anschlusses `
        + '(steht in der Router-Oberfläche), nicht die des PCs im Heimnetz.',
    );
  }
  const path = join(folder, 'turn.env');
  const existing = existsSync(path) ? parseEnv(readFileSync(path, 'utf8')) : {};
  const secret = /^[0-9a-f]{64}$/.test(existing.TURN_SECRET ?? '')
    ? existing.TURN_SECRET
    : randomBytes(32).toString('hex');
  const lines = [
    '# Written by SETUP-CALLS.bat. Holds a secret: never commit or share it.',
    `TURN_SECRET=${secret}`,
    `TURN_PUBLIC_IP=${publicIp}`,
    `ICE_SERVERS=turn:${publicIp}:3478?transport=udp,turn:${publicIp}:3478?transport=tcp`,
    '',
  ];
  writeFileSync(path, lines.join('\n'), { mode: 0o600 });
  return { secretKept: secret === existing.TURN_SECRET };
}

async function defaultKeygen() {
  const { stdout } = await run('age-keygen', [], { timeout: 15_000 });
  return stdout;
}

async function main(argv) {
  const [command, ...rest] = argv;
  if (command === 'init') {
    const made = await init(rest[0] ?? '.');
    console.log(made.length === 0 ? 'Alles war schon eingerichtet.' : `Neu angelegt: ${made.join(', ')}`);
    return;
  }
  if (command === 'set') {
    const [folder, key, ...value] = rest;
    const path = join(folder, '.env');
    // A secret (a tunnel token) comes in as VALUE in the environment rather
    // than on the command line, where it would be visible to other programs.
    const chosen = value.length > 0 ? value.join(' ') : (process.env.VALUE ?? '');
    writeFileSync(path, setEnv(readFileSync(path, 'utf8'), key, chosen.trim()), { mode: 0o600 });
    console.log(`${key} gesetzt.`);
    return;
  }
  if (command === 'turn') {
    const [folder, publicIp] = rest;
    const { secretKept } = setUpTurn(folder, (publicIp ?? '').trim());
    console.log(secretKept ? 'Anrufe: Adresse aktualisiert.' : 'Anrufe: TURN-Server eingerichtet.');
    return;
  }
  if (command === 'get') {
    const [folder, key] = rest;
    process.stdout.write(parseEnv(readFileSync(join(folder, '.env'), 'utf8'))[key] ?? '');
    return;
  }
  const backups = new Backups({
    backupDir: process.env.BACKUP_DIR ?? '/backups',
    dataDir: process.env.DATA_DIR ?? '/data',
    keyFile: process.env.BACKUP_KEY_FILE ?? '/secrets/backup-key.txt',
  });
  const say = (line) => console.log(line);
  if (command === 'backup') {
    await backups.create('manual', say);
    return;
  }
  if (command === 'import') {
    // The address is read from the environment, never from the command line,
    // so it is not left in a shell history or a process list.
    await backups.importDatabase(process.env.SOURCE_DATABASE_URL, say, {
      network: process.env.IMPORT_NETWORK || 'bridge',
    });
    return;
  }
  if (command === 'verify' || command === 'restore') {
    const name = rest[0];
    if (!isBackupName(name)) throw new Error('Bitte den Dateinamen eines Backups angeben.');
    if (command === 'verify') await backups.verify(name, say);
    else await backups.restore(name, say);
    return;
  }
  throw new Error('Befehle: init <Ordner> | set <Ordner> <NAME> <Wert> | get <Ordner> <NAME> | turn <Ordner> <IP> | backup | verify <Datei> | restore <Datei> | import');
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(`Fehler: ${error.message}`);
    process.exit(1);
  });
}
