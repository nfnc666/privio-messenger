import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync, readdirSync, truncateSync, utimesSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { afterEach, describe, it } from 'node:test';
import { backupName, isBackupName } from '../src/backup.mjs';
import { installation } from './support/harness.mjs';

/**
 * A backup is only worth anything if it comes back, so most of this is about
 * the way back: what is in the file, that nobody without the key reads it,
 * that a damaged one is noticed before it is used, and that restoring replaces
 * the data only after the present state has been saved.
 */

afterEach(() => {
  for (const name of ['FAKE_DUMP_FAILS', 'FAKE_RESTORE_FAILS']) delete process.env[name];
});

describe('a backup', () => {
  it('holds the database and every media file, and says so about itself', async () => {
    const box = installation();
    const made = await box.backups.create('manual');

    assert.ok(isBackupName(made.name));
    assert.equal(made.manifest.media.files, 2);
    const checked = await box.backups.verify(made.name);
    assert.equal(checked.mediaFiles, 2);
    assert.equal(checked.manifest.database.bytes, readFileSync(join(box.fake, 'database.bin')).length);
  });

  it('is unreadable without the key', async () => {
    const box = installation();
    const made = await box.backups.create('manual');
    const sealed = readFileSync(join(box.backupDir, made.name));

    // Nothing of what went in is visible in what came out.
    assert.ok(!sealed.includes('PGDMP-the-database-as-it-was'));
    assert.ok(!sealed.includes('sealed-one'));
    assert.ok(sealed.subarray(0, 40).toString().startsWith('age-encryption.org/v1'));

    // And a key made on another machine opens nothing.
    const stranger = join(box.root, 'stranger.txt');
    writeFileSync(stranger, execFileSync('age-keygen', [], { stdio: ['ignore', 'pipe', 'ignore'] }));
    assert.throws(() =>
      execFileSync('age', ['-d', '-i', stranger, join(box.backupDir, made.name)], { stdio: 'pipe' }),
    );
  });

  it('that was cut short or altered is refused before it is used', async () => {
    const box = installation();
    const made = await box.backups.create('manual');
    const file = join(box.backupDir, made.name);

    truncateSync(file, readFileSync(file).length - 200);
    await assert.rejects(box.backups.verify(made.name), /beschädigt/);
    await assert.rejects(box.backups.restore(made.name), /beschädigt/);
    assert.ok(!existsSync(join(box.fake, 'restored.bin')), 'a damaged backup reached the database');
  });

  it('leaves nothing half-written behind when the database cannot be dumped', async () => {
    const box = installation();
    process.env.FAKE_DUMP_FAILS = '1';
    await assert.rejects(box.backups.create('manual'), /Datenbank/);
    assert.deepEqual(existsSync(box.backupDir) ? readdirSync(box.backupDir) : [], []);
  });

  it('without a key is not made at all, rather than made in the clear', async () => {
    const box = installation();
    writeFileSync(box.keyFile, 'not a key\n');
    await assert.rejects(box.backups.create('manual'), /age-Schlüssel/);
    assert.deepEqual(existsSync(box.backupDir) ? readdirSync(box.backupDir) : [], []);
  });
});

describe('restoring', () => {
  it('puts back the database and the media, after saving what was there', async () => {
    const box = installation();
    const made = await box.backups.create('manual');

    // Time passes: a file is added, one is changed.
    writeFileSync(join(box.dataDir, 'media', 'ab', 'cdef.bin'), 'changed-since');
    writeFileSync(join(box.dataDir, 'media', 'later.bin'), 'arrived-later');

    const result = await box.backups.restore(made.name);

    assert.equal(readFileSync(join(box.fake, 'restored.bin'), 'utf8'), 'PGDMP-the-database-as-it-was');
    assert.equal(readFileSync(join(box.dataDir, 'media', 'ab', 'cdef.bin'), 'utf8'), 'sealed-one');
    assert.ok(!existsSync(join(box.dataDir, 'media', 'later.bin')), 'a file from after the backup survived');
    assert.ok(isBackupName(result.previous) && result.previous.includes('pre-restore'));
    assert.ok(existsSync(join(box.backupDir, result.previous)), 'the state before was not saved');
    // Only the two real folders remain beside each other.
    assert.deepEqual(readdirSync(box.dataDir), ['media']);
  });

  it('stops the server first and starts it again afterwards', async () => {
    const box = installation();
    const made = await box.backups.create('manual');
    await box.backups.restore(made.name, () => {}, { tunnelRunning: true });

    const calls = box.calls().map((call) => call.join(' '));
    const stopped = calls.findIndex((call) => call.startsWith('stop') && call.endsWith('privio-server'));
    const restored = calls.findIndex((call) => call.includes('pg_restore') && call.includes('--single-transaction'));
    const started = calls.findIndex((call) => call === 'start privio-server');
    assert.ok(stopped >= 0 && stopped < restored && restored < started, calls.join('\n'));
    assert.ok(calls.some((call) => call === 'start privio-tunnel'));
    assert.equal(box.readState('privio-server').running, true);
  });

  it('that the database refuses changes nothing, and the server comes back', async () => {
    const box = installation();
    const made = await box.backups.create('manual');
    writeFileSync(join(box.dataDir, 'media', 'later.bin'), 'arrived-later');
    process.env.FAKE_RESTORE_FAILS = '1';

    await assert.rejects(box.backups.restore(made.name), /nicht verändert/);
    assert.ok(existsSync(join(box.dataDir, 'media', 'later.bin')), 'the media were replaced although the database was not');
    assert.equal(box.readState('privio-server').running, true);
  });

  it('asks the database to take it whole or not at all', async () => {
    const box = installation();
    const made = await box.backups.create('manual');
    await box.backups.restore(made.name);
    const restore = box.calls().find((call) => call.includes('pg_restore') && !call.includes('--list'));
    for (const flag of ['--single-transaction', '--exit-on-error', '--clean', '--if-exists']) {
      assert.ok(restore.includes(flag), `pg_restore ran without ${flag}`);
    }
  });
});

describe('which backups are kept', () => {
  const aged = (box, kind, daysAgo) => {
    const at = new Date(Date.now() - daysAgo * 86_400_000);
    const name = backupName(kind, at);
    writeFileSync(join(box.backupDir, name), 'x');
    utimesSync(join(box.backupDir, name), at, at);
    return name;
  };

  it('old automatic ones go, the three newest and every hand-made one stay', async () => {
    const box = installation();
    await box.backups.create('manual'); // makes the folder
    const old = [aged(box, 'auto', 40), aged(box, 'auto', 30), aged(box, 'auto', 25), aged(box, 'auto', 20)];
    const recent = aged(box, 'auto', 2);
    const byHand = aged(box, 'manual', 300);

    const removed = await box.backups.prune(14);

    const left = readdirSync(box.backupDir);
    assert.ok(left.includes(byHand), 'a backup somebody made by hand was deleted');
    assert.ok(left.includes(recent));
    // Newest three automatic ones stay whatever their age: recent, 20, 25.
    assert.deepEqual(removed.sort(), [old[0], old[1]].sort());
  });

  it('only a name this program wrote is ever accepted', () => {
    for (const name of ['../secrets/backup-key.txt', 'privio-backup-20260101-000000-auto.tar.age/../x', '', null, 'x.tar.age']) {
      assert.equal(isBackupName(name), false, String(name));
    }
    assert.equal(isBackupName('privio-backup-20260101-000000-auto.tar.age'), true);
  });
});
