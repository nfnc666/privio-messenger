import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { after, before, describe, it } from 'node:test';
import { pool } from '../src/db/pool.js';
import {
  bearer,
  closePool,
  createHarness,
  deviceBody,
  deviceFixture,
  registerUser,
  type TestHarness,
  type TestUser,
} from './helpers.js';

/**
 * What is left on disk after an account is destroyed.
 *
 * Its own file because these tests end accounts, and because the sweeper cannot
 * clean up after them: a row that has been deleted no longer names the file it
 * stood for, so anything missed here is missed for good.
 */
describe('destroying an account', () => {
  let h: TestHarness;

  before(async () => {
    h = await createHarness();
  });
  after(async () => {
    await h.close();
    await closePool();
  });

  const octet = (body: Buffer, user: TestUser, url: string, method: 'POST' | 'PUT') =>
    h.app.inject({
      method,
      url,
      headers: { ...bearer(user), 'content-type': 'application/octet-stream' },
      payload: body,
    });

  /** Every storage key the account owns, read before the rows go. */
  async function keysOf(accountId: string): Promise<string[]> {
    const media = await pool.query<{ storage_key: string }>(
      'SELECT storage_key FROM media_objects WHERE owner_account_id = $1',
      [accountId],
    );
    const backup = await pool.query<{ storage_key: string }>(
      'SELECT storage_key FROM backups WHERE account_id = $1',
      [accountId],
    );
    return [...media.rows, ...backup.rows].map((r) => r.storage_key);
  }

  async function onDisk(key: string): Promise<boolean> {
    try {
      await h.storage.size(key);
      return true;
    } catch {
      return false;
    }
  }

  async function withContent(username: string) {
    const user = await registerUser(h.app, username);
    await octet(Buffer.from('sealed attachment bytes'), user, '/v1/media', 'POST');
    await octet(Buffer.from('sealed backup bytes'), user, '/v1/backup', 'PUT');
    const keys = await keysOf(user.accountId);
    assert.equal(keys.length, 2, 'an attachment and a backup are on disk to begin with');
    for (const key of keys) assert.ok(await onDisk(key), 'written');
    return { user, keys };
  }

  it('deleting the account takes the bytes with it, not just the rows', async () => {
    // Deleting the row that names a file and leaving the file is worse than not
    // deleting either: the sweeper works from `media_objects.expires_at`, so an
    // orphan is unreachable and stays until the disk is thrown away.
    const { user, keys } = await withContent('erasing');

    const deleted = await h.app.inject({
      method: 'DELETE',
      url: '/v1/accounts/me',
      headers: bearer(user),
      payload: { currentPassword: 'correct-horse-battery' },
    });
    assert.equal(deleted.statusCode, 200);

    for (const key of keys) {
      assert.equal(await onDisk(key), false, `${key} is still on disk`);
    }
  });

  it('the duress wipe destroys the content, which is the whole point of it', async () => {
    // Somebody is standing over the phone. "Deleted" has to mean the bytes.
    const { user, keys } = await withContent('coerced');
    await h.app.inject({
      method: 'PUT',
      url: '/v1/accounts/me/duress-code',
      headers: bearer(user),
      payload: { currentPassword: 'correct-horse-battery', duressCode: '911911' },
    });

    const wiped = await h.app.inject({
      method: 'POST',
      url: '/v1/accounts/me/wipe',
      headers: bearer(user),
      payload: { duressCode: '911911' },
    });
    assert.equal(wiped.statusCode, 200);

    for (const key of keys) {
      assert.equal(await onDisk(key), false, `${key} survived the wipe`);
    }
  });

  /**
   * Everything that names an account, read from the schema rather than from a
   * list somebody keeps: a table added next year is in here on the day it is
   * added, and fails until somebody has thought about what a deletion owes it.
   *
   * What stays, and why. All of it is somebody else's.
   */
  const STAYS: Record<string, string> = {
    'account_reports.account_id': 'a complaint somebody else filed about this account',
    'blocks.blocked_account_id': 'somebody else’s block list',
    'channel_bans.account_id': 'a decision of the channel that made it',
    'channels.owner_account_id': 'the channel belongs to the people reading it',
    'channel_members.account_id': 'only as the owner of a channel, checked below',
    'groups.creator_account_id': 'the group belongs to the people in it',
    'licenses.redeemed_by': 'a key that was used stays used; freed, it could be used again',
    'official_channel.designated_owner': 'set by the operator, not by this account',
  };

  async function references(): Promise<Array<{ table: string; column: string }>> {
    const { rows } = await pool.query<{ table: string; column: string }>(
      `SELECT c.conrelid::regclass::text AS "table", a.attname AS "column"
         FROM pg_constraint c
         JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
        WHERE c.contype = 'f' AND c.confrelid = 'accounts'::regclass
        ORDER BY 1, 2`,
    );
    return rows;
  }

  const count = async (table: string, column: string, id: string) =>
    Number(
      (await pool.query(`SELECT count(*) FROM ${table} WHERE ${column} = $1`, [id])).rows[0].count,
    );

  /** One row in every table that can name [me], in a world that belongs to [other]. */
  async function everywhere(me: TestUser, other: TestUser): Promise<{ channel: string; stickerKey: string }> {
    const one = async (sql: string, values: unknown[]) => (await pool.query(sql, values)).rows[0];
    const channelOf = async (owner: string) => {
      const { id } = await one(
        `INSERT INTO channels (owner_account_id, visibility, invite_code, member_count)
         VALUES ($1, 'private', 'code-' || gen_random_uuid(), 1) RETURNING id`,
        [owner],
      );
      await pool.query(
        `INSERT INTO channel_members (channel_id, account_id, role) VALUES ($1, $2, 'owner')`,
        [id, owner],
      );
      return id as string;
    };
    const mine = await channelOf(me.accountId);
    const channel = await channelOf(other.accountId);
    const m = me.accountId;
    const o = other.accountId;
    const x = Buffer.from('sealed');

    await pool.query(`INSERT INTO channel_members (channel_id, account_id, role) VALUES ($1, $2, 'admin')`, [channel, m]);
    await pool.query('UPDATE channels SET member_count = 2, live_started_by = $2 WHERE id = $1', [channel, m]);
    await pool.query('UPDATE channel_members SET promoted_by = $2 WHERE channel_id = $1 AND account_id = $3', [channel, m, o]);
    const post = await one(
      `INSERT INTO channel_posts (channel_id, author_account_id, content) VALUES ($1, $2, $3) RETURNING id`,
      [channel, m, x],
    );
    await pool.query('INSERT INTO channel_polls (post_id, option_count) VALUES ($1, 2)', [post.id]);
    await pool.query('INSERT INTO channel_poll_votes (post_id, account_id, option_index) VALUES ($1, $2, 0)', [post.id, m]);
    await pool.query('INSERT INTO channel_post_comments (post_id, author_account_id, content) VALUES ($1, $2, $3)', [post.id, m, x]);
    await pool.query(`INSERT INTO channel_post_reactions (post_id, account_id, emoji) VALUES ($1, $2, '👍')`, [post.id, m]);
    await pool.query('INSERT INTO channel_reads (account_id, channel_id, last_read_post_id) VALUES ($1, $2, $3)', [m, channel, post.id]);
    await pool.query('INSERT INTO channel_mutes (account_id, channel_id) VALUES ($1, $2)', [m, channel]);
    await pool.query('INSERT INTO channel_join_requests (channel_id, account_id) VALUES ($1, $2)', [mine, m]);
    await pool.query('INSERT INTO channel_inbox (channel_id, sender_account_id, content) VALUES ($1, $2, $3)', [channel, m, x]);
    await pool.query(`INSERT INTO channel_reports (channel_id, account_id, reason) VALUES ($1, $2, 'spam')`, [channel, m]);
    await pool.query(`INSERT INTO channel_key_epochs (channel_id, epoch, key_id, claimed_by) VALUES ($1, 1, 'key-0001', $2)`, [channel, m]);
    await pool.query('INSERT INTO channel_ownership_transfers (channel_id, from_account_id, to_account_id) VALUES ($1, $2, $2)', [channel, m]);
    const third = await registerUser(h.app, `third.${other.username}`);
    await pool.query('INSERT INTO channel_bans (channel_id, account_id, banned_by) VALUES ($1, $2, $3), ($4, $3, $5)', [mine, third.accountId, m, channel, o]);
    await pool.query('INSERT INTO official_channel_offers (account_id, channel_id) VALUES ($1, $2)', [m, channel]);

    const group = await one('INSERT INTO groups (creator_account_id) VALUES ($1) RETURNING id', [m]);
    await pool.query('INSERT INTO group_members (group_id, account_id) VALUES ($1, $2), ($1, $3)', [group.id, m, o]);
    await pool.query('INSERT INTO contacts (account_id, contact_account_id) VALUES ($1, $2), ($2, $1)', [m, o]);
    await pool.query('INSERT INTO blocks (account_id, blocked_account_id) VALUES ($1, $2), ($2, $1)', [m, o]);
    await pool.query(`INSERT INTO account_reports (account_id, reporter_id, reason) VALUES ($1, $2, 'spam'), ($2, $1, 'spam')`, [m, o]);
    await pool.query(`INSERT INTO account_phone_notes (account_id, phone_number) VALUES ($1, '+41790000000')`, [m]);
    await pool.query(`INSERT INTO phone_links (account_id, discovery_hash, hint) VALUES ($1, $2, '+41 … 00')`, [m, randomBytes(32)]);
    await pool.query(
      `INSERT INTO phone_verifications (account_id, discovery_hash, hint, code_hash, expires_at)
       VALUES ($1, $2, '+41 … 00', 'x', now() + interval '5 minutes')`,
      [m, randomBytes(32)],
    );
    await pool.query('INSERT INTO contact_lookup_budget (account_id, day) VALUES ($1, current_date)', [m]);
    await pool.query(`INSERT INTO envelopes (recipient_device_id, sender_account_id, envelope_type, content) VALUES ($1, $2, 'ciphertext', $3)`, [other.deviceId, m, x]);
    await pool.query(`INSERT INTO key_requests (scope, scope_id, account_id, device_id) VALUES ('group', $1, $2, $3)`, [group.id, m, me.deviceId]);
    await pool.query(`INSERT INTO licenses (key_hash, redeemed_by, redeemed_at) VALUES ($2, $1, now())`, [m, randomBytes(32)]);
    await octet(Buffer.from('sealed backup bytes'), me, '/v1/backup', 'PUT');

    const stickerKey = await h.storage.put(Buffer.from('a sticker'));
    const media = await one(
      `INSERT INTO media_objects (owner_account_id, byte_size, storage_key, expires_at, kind)
       VALUES ($1, 9, $2, now() + interval '1 year', 'sticker') RETURNING id`,
      [m, stickerKey],
    );
    const pack = await one(`INSERT INTO sticker_packs (owner_account_id, kind, title) VALUES ($1, 'sticker', 'Mine') RETURNING id`, [m]);
    const item = await one(`INSERT INTO sticker_items (pack_id, media_id, emoji, position) VALUES ($1, $2, '👍', 0) RETURNING id`, [pack.id, media.id]);
    assert.ok(item.id);
    // And one of somebody else's, installed and used. Its own would go with
    // the pack and prove nothing about these two tables.
    const theirKey = await h.storage.put(Buffer.from('their sticker'));
    const theirMedia = await one(
      `INSERT INTO media_objects (owner_account_id, byte_size, storage_key, expires_at, kind)
       VALUES ($1, 13, $2, now() + interval '1 year', 'sticker') RETURNING id`,
      [o, theirKey],
    );
    const theirs = await one(`INSERT INTO sticker_packs (owner_account_id, kind, title) VALUES ($1, 'sticker', 'Theirs') RETURNING id`, [o]);
    const used = await one(`INSERT INTO sticker_items (pack_id, media_id, emoji, position) VALUES ($1, $2, '👍', 0) RETURNING id`, [theirs.id, theirMedia.id]);
    await pool.query('INSERT INTO sticker_installs (account_id, pack_id) VALUES ($1, $2)', [m, theirs.id]);
    await pool.query('INSERT INTO sticker_uses (account_id, item_id) VALUES ($1, $2)', [m, used.id]);
    await pool.query(
      `UPDATE accounts SET display_name = 'Mara Lindqvist', privacy = '{"lastSeen":"everyone"}',
              contact_sync_enabled = true, last_seen_at = now(), status_text = 'here' WHERE id = $1`,
      [m],
    );
    return { channel, stickerKey };
  }

  const ways = {
    'the wipe': async (user: TestUser) => {
      await h.app.inject({
        method: 'PUT',
        url: '/v1/accounts/me/duress-code',
        headers: bearer(user),
        payload: { currentPassword: user.password, duressCode: '911911' },
      });
      return h.app.inject({
        method: 'POST',
        url: '/v1/accounts/me/wipe',
        headers: bearer(user),
        payload: { duressCode: '911911' },
      });
    },
    'deleting the account': (user: TestUser) =>
      h.app.inject({
        method: 'DELETE',
        url: '/v1/accounts/me',
        headers: bearer(user),
        payload: { currentPassword: user.password },
      }),
  };

  for (const [name, destroy] of Object.entries(ways)) {
    it(`${name} leaves nothing that names the account but what is somebody else’s`, async () => {
      const tag = name === 'the wipe' ? 'w' : 'd';
      const me = await registerUser(h.app, `everywhere.${tag}`);
      const other = await registerUser(h.app, `world.${tag}`);
      const { channel, stickerKey } = await everywhere(me, other);

      const all = await references();
      const empty = [];
      for (const { table, column } of all) {
        // `official_channel` holds one row for the whole server.
        if (table === 'official_channel') continue;
        if ((await count(table, column, me.accountId)) === 0) empty.push(`${table}.${column}`);
      }
      assert.deepEqual(empty, [], 'nothing to erase here, so this test would prove nothing about it');

      const epoch = (await pool.query('SELECT key_epoch FROM channels WHERE id = $1', [channel])).rows[0].key_epoch;
      const done = await destroy(me);
      assert.equal(done.statusCode, 200, done.body);

      const left = [];
      for (const { table, column } of all) {
        if (STAYS[`${table}.${column}`]) continue;
        const n = await count(table, column, me.accountId);
        if (n > 0) left.push(`${table}.${column}: ${n}`);
      }
      assert.deepEqual(left, []);
      assert.equal(await onDisk(stickerKey), false, 'the sticker is still on disk');

      const { rows: memberships } = await pool.query(
        'SELECT role FROM channel_members WHERE account_id = $1',
        [me.accountId],
      );
      assert.deepEqual(memberships.map((r) => r.role), ['owner']);
      // It left the other channel the way anybody leaves one.
      const after = (await pool.query('SELECT member_count, key_epoch FROM channels WHERE id = $1', [channel])).rows[0];
      assert.equal(after.member_count, 1);
      assert.equal(after.key_epoch, epoch + 1, 'it still holds the key new posts are sealed with');

      const { rows } = await pool.query('SELECT * FROM accounts WHERE id = $1', [me.accountId]);
      const row = rows[0];
      assert.equal(row.display_name, null);
      assert.deepEqual(row.privacy, {});
      assert.equal(row.contact_sync_enabled, false);
      assert.ok(row.last_seen_at <= row.created_at, 'it says when the account was last used');
      for (const secret of ['totp_secret', 'duress_code_hash', 'self_destruct_hash', 'recovery_blob', 'unidentified_access_key', 'status_text', 'avatar_media_id']) {
        assert.equal(row[secret], null, secret);
      }
    });
  }

  it('after a wipe nobody signs in any more, not with the right password either', async () => {
    const me = await registerUser(h.app, 'wiped.for.good');
    await ways['the wipe'](me);
    const attempt = (password: string) =>
      h.app.inject({
        method: 'POST',
        url: '/v1/sessions',
        payload: { username: me.username, password, device: deviceBody(deviceFixture()) },
      });
    const right = await attempt(me.password);
    const wrong = await attempt('not-the-password');
    assert.equal(right.statusCode, 401);
    assert.deepEqual(right.json(), wrong.json(), 'the answer tells a wiped account from a mistyped password');

    const taken = await h.app.inject({
      method: 'POST',
      url: '/v1/accounts',
      payload: { username: me.username, password: 'correct-horse-battery', device: deviceBody(deviceFixture()) },
    });
    assert.equal(taken.statusCode, 409, 'and nobody can be mistaken for them');
  });
});
