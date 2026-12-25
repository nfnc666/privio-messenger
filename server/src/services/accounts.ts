import { randomBytes } from 'node:crypto';
import { pool, withTransaction } from '../db/pool.js';
import type { BlobStorage } from './storage.js';
import { hashSecret, verifySecret } from '../util/crypto.js';

export interface AccountRow {
  id: string;
  username: string;
  display_name: string | null;
  password_hash: string;
  totp_secret: string | null;
  totp_enabled_at: Date | null;
  duress_code_hash: string | null;
  self_destruct_hash: string | null;
  privacy: PrivacySettings;
  avatar_media_id: string | null;
  avatar_updated_at: Date | null;
  // The profile status. Read and written through `services/status.ts`, which
  // owns the expiry and the visibility rule — nothing should reach these four
  // directly except the update statement that sets them.
  status_text: string | null;
  status_emoji: string | null;
  status_expires_at: Date | null;
  status_updated_at: Date | null;
  created_at: Date;
  last_seen_at: Date;
}

export interface PrivacySettings {
  lastSeen?: 'everyone' | 'contacts' | 'nobody';
  readReceipts?: boolean;
  typingIndicators?: boolean;
  whoCanAddMeToGroups?: 'everyone' | 'contacts';
  /** Who may read the display name. Absent means `everyone`. See `displayNameFor`. */
  displayName?: 'everyone' | 'contacts' | 'nobody';
  /**
   * Who may read the profile status.
   *
   * Separate from `lastSeen` on purpose — see `services/status.ts` for why one
   * switch must not decide both. Absent means `everyone`.
   */
  profileStatus?: 'everyone' | 'contacts' | 'nobody';
}

export async function findByUsername(username: string): Promise<AccountRow | null> {
  const { rows } = await pool.query<AccountRow>(
    'SELECT * FROM accounts WHERE username = $1 AND deleted_at IS NULL',
    [username],
  );
  return rows[0] ?? null;
}

export async function findById(accountId: string): Promise<AccountRow | null> {
  const { rows } = await pool.query<AccountRow>(
    'SELECT * FROM accounts WHERE id = $1 AND deleted_at IS NULL',
    [accountId],
  );
  return rows[0] ?? null;
}

/** What is left to do once an account has been destroyed, for the route to do. */
export interface Erasure {
  /** Channels it was taken out of, whose remaining members have a new key to make. */
  channelsLeft: string[];
  /** Steps that did not go through. Which step, never which account. */
  unfinished: string[];
}

/**
 * Destroys an account: everything this server holds about it, except what is
 * somebody else's. The duress code, the self-destruct after wrong lock codes
 * and deletion all end here.
 *
 * What it leaves is a row that holds the username, so that nobody can register
 * it and be taken for its owner, and a password that nothing matches: a
 * sign-in is answered the way a mistyped password is, for everybody. The
 * right password used to go on working, which made "destroyed" an account
 * whoever forced the password out of its owner could carry on using.
 *
 * `server/test/erasure.test.ts` reads every reference to an account out of the
 * schema and fails for one this does not clear, or does not say why.
 *
 * [storage] is not optional in spirit: deleting the rows that name the
 * attachments and the backup, and leaving the files, is worse than deleting
 * neither. The retention sweeper finds expired attachments through
 * `media_objects.expires_at`, so a blob whose row is gone is a blob nothing
 * will ever reach again — it stays until the disk is thrown away. Under a
 * duress code, where the whole promise is that the content is gone, that is the
 * one outcome that must not happen.
 *
 */
export async function wipeAccount(accountId: string, storage: BlobStorage): Promise<Erasure> {
  // Hashed like any other, so that refusing a wiped account takes as long as
  // refusing a wrong password, and before the transaction, because it is slow.
  const nobodysPassword = await hashSecret(randomBytes(32).toString('base64'));
  const orphaned: string[] = [];
  await withTransaction(async (client) => {
    // Envelopes, sessions, prekeys and requests for a key cascade from devices.
    await client.query('DELETE FROM devices WHERE account_id = $1', [accountId]);
    await client.query('DELETE FROM envelopes WHERE sender_account_id = $1', [accountId]);
    await client.query('DELETE FROM contacts WHERE account_id = $1 OR contact_account_id = $1', [accountId]);
    for (const table of [
      'account_phone_notes',
      // Left behind, a wiped account could still be found by its number.
      'phone_links',
      'phone_verifications',
      'contact_lookup_budget',
      'blocks',
      'group_members',
      'sticker_uses',
      'sticker_installs',
    ]) {
      await client.query(`DELETE FROM ${table} WHERE account_id = $1`, [accountId]);
    }
    // Before the media, which a sticker holds on to: with a pack of its own an
    // account could not be destroyed at all, the delete below failed and took
    // the whole transaction with it. Items and installs go with the pack.
    await client.query('DELETE FROM sticker_packs WHERE owner_account_id = $1', [accountId]);
    const { rows: backups } = await client.query<{ storage_key: string }>(
      'DELETE FROM backups WHERE account_id = $1 RETURNING storage_key',
      [accountId],
    );
    const { rows: media } = await client.query<{ storage_key: string }>(
      'DELETE FROM media_objects WHERE owner_account_id = $1 RETURNING storage_key',
      [accountId],
    );
    orphaned.push(...[...backups, ...media].map((r) => r.storage_key));
    await client.query(
      `UPDATE accounts
       SET password_hash = $2,
           recovery_blob = NULL, totp_secret = NULL, totp_enabled_at = NULL, duress_code_hash = NULL,
           self_destruct_hash = NULL,
           -- The name and the status go too. They are what the account
           -- published *to other people*, so a wipe that left them would leave
           -- a line about somebody readable by everyone it was shared with.
           display_name = NULL,
           status_text = NULL, status_emoji = NULL, status_expires_at = NULL, status_updated_at = NULL,
           avatar_media_id = NULL, avatar_updated_at = NULL,
           privacy = '{}'::jsonb, contact_sync_enabled = false,
           -- Not nullable. The day it was made says nothing about its use.
           last_seen_at = date_trunc('hour', created_at, 'UTC'),
           -- Whoever held this account's profile key could otherwise go on
           -- filling a wiped account's queue with sealed messages.
           unidentified_access_key = NULL
       WHERE id = $1`,
      [accountId, nobodysPassword],
    );
  });

  // After the commit, never inside it: a transaction that rolled back after the
  // files were gone would leave rows pointing at nothing, which is the same
  // problem facing the other way. One file that will not delete must not stop
  // the rest — a wipe half-done is worse than a wipe with one file left.
  await Promise.all(orphaned.map((key) => storage.delete(key).catch(() => {})));
  return forgetInChannels(accountId);
}

/**
 * Takes an account out of channels that go on without it.
 *
 * After the wipe has committed and one step at a time, on purpose. Channels
 * lock themselves before their members; doing this inside the wipe, which has
 * the devices locked by then, would let the two wait for each other, and
 * Postgres would end that by cancelling one. A wipe must not be the one, and
 * must not fail because of a busy channel: by now the account is destroyed,
 * and what is left is a name in somebody else's lists.
 */
async function forgetInChannels(accountId: string): Promise<Erasure> {
  const channelsLeft: string[] = [];
  const unfinished: string[] = [];
  const memberships = await pool
    .query<{ channel_id: string }>(
      `SELECT channel_id FROM channel_members WHERE account_id = $1 AND role <> 'owner'`,
      [accountId],
    )
    .then(
      (result) => result.rows,
      () => {
        unfinished.push('channel memberships');
        return [];
      },
    );
  for (const { channel_id: channelId } of memberships) {
    // What leaving does (`DELETE /v1/channels/:id/members/me`): the count, and
    // a new key, because the devices that are gone may have been copied first.
    await withTransaction(async (client) => {
      await client.query('SELECT 1 FROM channels WHERE id = $1 FOR UPDATE', [channelId]);
      const { rowCount } = await client.query(
        'DELETE FROM channel_members WHERE channel_id = $1 AND account_id = $2',
        [channelId, accountId],
      );
      if (!rowCount) return;
      await client.query(
        `UPDATE channels SET member_count = greatest(member_count - 1, 0), key_epoch = key_epoch + 1
          WHERE id = $1`,
        [channelId],
      );
    }).then(
      () => channelsLeft.push(channelId),
      () => unfinished.push('leaving a channel'),
    );
  }

  const steps = [
    // What it did in them as a reader.
    'DELETE FROM channel_reads WHERE account_id = $1',
    'DELETE FROM channel_mutes WHERE account_id = $1',
    'DELETE FROM channel_join_requests WHERE account_id = $1',
    'DELETE FROM channel_poll_votes WHERE account_id = $1',
    'DELETE FROM channel_post_reactions WHERE account_id = $1',
    'DELETE FROM channel_inbox WHERE sender_account_id = $1',
    'DELETE FROM channel_reports WHERE account_id = $1',
    'DELETE FROM official_channel_offers WHERE account_id = $1',
    'DELETE FROM account_reports WHERE reporter_id = $1',
    // What it wrote or decided there stays with the channel, without its name.
    'UPDATE channel_posts SET author_account_id = NULL WHERE author_account_id = $1',
    'UPDATE channel_post_comments SET author_account_id = NULL WHERE author_account_id = $1',
    'UPDATE channel_bans SET banned_by = NULL WHERE banned_by = $1',
    'UPDATE channel_members SET promoted_by = NULL WHERE promoted_by = $1',
    'UPDATE channel_key_epochs SET claimed_by = NULL WHERE claimed_by = $1',
    'UPDATE channel_ownership_transfers SET from_account_id = NULL WHERE from_account_id = $1',
    'UPDATE channel_ownership_transfers SET to_account_id = NULL WHERE to_account_id = $1',
    'UPDATE channels SET live_started_by = NULL WHERE live_started_by = $1',
  ];
  for (const step of steps) {
    await pool.query(step, [accountId]).catch(() => unfinished.push(step));
  }
  return { channelsLeft, unfinished };
}

/** Destroys the account and gives its username up, so it can be registered again. */
export async function deleteAccount(accountId: string, storage: BlobStorage): Promise<Erasure> {
  const erasure = await wipeAccount(accountId, storage);
  await pool.query(
    // Free the username by scoping it to the tombstone, so it can be reclaimed.
    `UPDATE accounts
     SET deleted_at = now(),
         username = left('deleted.' || replace(id::text, '-', ''), 32),
         password_hash = ''
     WHERE id = $1`,
    [accountId],
  );
  return erasure;
}

export async function setPassword(accountId: string, password: string): Promise<void> {
  await pool.query('UPDATE accounts SET password_hash = $2 WHERE id = $1', [
    accountId,
    await hashSecret(password),
  ]);
}

export async function setDuressCode(accountId: string, duressCode: string | null): Promise<void> {
  await pool.query('UPDATE accounts SET duress_code_hash = $2 WHERE id = $1', [
    accountId,
    duressCode === null ? null : await hashSecret(duressCode),
  ]);
}

export async function matchesDuressCode(account: AccountRow, candidate: string): Promise<boolean> {
  if (!account.duress_code_hash) return false;
  return verifySecret(account.duress_code_hash, candidate);
}

/**
 * Arms or disarms the wipe a device performs on itself after too many wrong
 * codes at its lock screen. [secret] is the device's own random credential for
 * it, never anything a person chose; null turns the protection off.
 */
export async function setSelfDestruct(accountId: string, secret: string | null): Promise<void> {
  await pool.query('UPDATE accounts SET self_destruct_hash = $2 WHERE id = $1', [
    accountId,
    secret === null ? null : await hashSecret(secret),
  ]);
}

export async function matchesSelfDestruct(account: AccountRow, candidate: string): Promise<boolean> {
  if (!account.self_destruct_hash) return false;
  return verifySecret(account.self_destruct_hash, candidate);
}

export function publicProfile(account: AccountRow) {
  return {
    id: account.id,
    username: account.username,
    displayName: account.display_name,
    // A pointer to ciphertext. Without the owner's profile key it opens nothing.
    avatarMediaId: account.avatar_media_id,
    avatarUpdatedAt: account.avatar_updated_at?.toISOString() ?? null,
  };
}
