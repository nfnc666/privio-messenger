import { mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';

/**
 * The few things the dashboard has to remember across its own restarts.
 *
 * A small JSON file in a folder of its own, not the installation's `.env`:
 * that one holds secrets and is mounted read-only here, so nothing the
 * dashboard does can rewrite a password or a token.
 */
const DEFAULTS = {
  /** Whether the server comes back by itself when Docker starts. */
  autostart: true,
  /** Whether somebody pressed "stop": then the watchdog leaves it stopped. */
  stoppedByUser: false,
  /** The calendar day (local) of the last automatic backup. */
  lastAutoBackupDay: null,
  /** How the last backup of any kind went, for the dashboard. */
  lastBackup: null,
};

export class Settings {
  constructor(path) {
    this.path = path;
    this.values = { ...DEFAULTS };
    try {
      this.values = { ...DEFAULTS, ...JSON.parse(readFileSync(path, 'utf8')) };
    } catch {
      // No file yet, or one that does not parse: the defaults are a safe start.
    }
  }

  get(key) {
    return this.values[key];
  }

  set(changes) {
    this.values = { ...this.values, ...changes };
    mkdirSync(dirname(this.path), { recursive: true });
    // Written beside and moved into place, so a crash mid-write leaves the
    // old file rather than half of the new one.
    const partial = `${this.path}.partial`;
    writeFileSync(partial, `${JSON.stringify(this.values, null, 2)}\n`, { mode: 0o600 });
    renameSync(partial, this.path);
  }
}
