import assert from 'node:assert/strict';
import { after, before, describe, it } from 'node:test';
import { pool } from '../src/db/pool.js';
import { runRetentionSweep } from '../src/services/cleanup.js';
import { bearer, closePool, createHarness, registerUser, type TestHarness, type TestUser } from './helpers.js';

describe('media and backup', () => {
  let h: TestHarness;
  let alice: TestUser;

  before(async () => {
    h = await createHarness();
    alice = await registerUser(h.app, 'alice');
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

  it('stores an encrypted attachment and returns it byte for byte', async () => {
    const sealed = Buffer.from('this is already ciphertext when it arrives');
    const upload = await octet(sealed, alice, '/v1/media', 'POST');
    assert.equal(upload.statusCode, 201);
    const { id, expiresAt } = upload.json();
    assert.ok(new Date(expiresAt) > new Date(), 'attachments always carry an expiry');

    const download = await h.app.inject({ method: 'GET', url: `/v1/media/${id}`, headers: bearer(alice) });
    assert.equal(download.statusCode, 200);
    assert.deepEqual(download.rawPayload, sealed);
  });

  it('hands the uploader a token, and only its hash is kept', async () => {
    const upload = await octet(Buffer.from('sealed'), alice, '/v1/media', 'POST');
    const { id, token } = upload.json();
    assert.ok(token, 'the capability is minted at upload');

    const { rows } = await pool.query<{ download_token_hash: Buffer | null }>(
      'SELECT download_token_hash FROM media_objects WHERE id = $1',
      [id],
    );
    // A read of this table must not be a set of download capabilities.
    assert.ok(rows[0]!.download_token_hash);
    assert.ok(!rows[0]!.download_token_hash!.toString('utf8').includes(token));
  });

  it('a retained attachment survives the sweep, and is still downloadable', async () => {
    // The whole point of retention: the server's copy is what a *second*
    // device fetches, so a saved photo must not become a broken placeholder.
    const upload = await octet(Buffer.from('a saved picture'), alice, '/v1/media', 'POST');
    const { id } = upload.json();

    const retained = await h.app.inject({
      method: 'POST',
      url: `/v1/media/${id}/retain`,
      headers: bearer(alice),
    });
    assert.equal(retained.statusCode, 200);

    // Push its ordinary expiry into the past, which is what the sweep looks at.
    await pool.query("UPDATE media_objects SET expires_at = now() - interval '1 day' WHERE id = $1", [id]);
    await runRetentionSweep(h.storage);

    const { rowCount } = await pool.query('SELECT 1 FROM media_objects WHERE id = $1', [id]);
    assert.equal(rowCount, 1, 'the sweep took a retained object');

    // And the download still works. Keeping the row while the route hid it
    // behind `expires_at > now()` would be the worst of both.
    const download = await h.app.inject({
      method: 'GET',
      url: `/v1/media/${id}`,
      headers: bearer(alice),
    });
    assert.equal(download.statusCode, 200);
    assert.deepEqual(download.rawPayload, Buffer.from('a saved picture'));
  });

  it('releasing it lets the ordinary retention have it back', async () => {
    const upload = await octet(Buffer.from('saved then unsaved'), alice, '/v1/media', 'POST');
    const { id } = upload.json();
    await h.app.inject({ method: 'POST', url: `/v1/media/${id}/retain`, headers: bearer(alice) });
    await h.app.inject({ method: 'DELETE', url: `/v1/media/${id}/retain`, headers: bearer(alice) });

    await pool.query("UPDATE media_objects SET expires_at = now() - interval '1 day' WHERE id = $1", [id]);
    await runRetentionSweep(h.storage);

    const { rowCount } = await pool.query('SELECT 1 FROM media_objects WHERE id = $1', [id]);
    assert.equal(rowCount, 0, 'a released object is an ordinary attachment again');
  });

  it('only the owner may retain — a direct API call from anybody else is 404', async () => {
    // Asserted against the route rather than against the client, because the
    // client is not what an attacker would use.
    const mallory = await registerUser(h.app, 'retainthief');
    const upload = await octet(Buffer.from('mine'), alice, '/v1/media', 'POST');
    const { id } = upload.json();

    const theirs = await h.app.inject({
      method: 'POST',
      url: `/v1/media/${id}/retain`,
      headers: bearer(mallory),
    });
    // The same answer as for an id that does not exist: telling the two apart
    // would say whether it does.
    assert.equal(theirs.statusCode, 404);

    const release = await h.app.inject({
      method: 'DELETE',
      url: `/v1/media/${id}/retain`,
      headers: bearer(mallory),
    });
    assert.equal(release.statusCode, 404);

    const { rows } = await pool.query<{ retained_at: Date | null }>(
      'SELECT retained_at FROM media_objects WHERE id = $1',
      [id],
    );
    assert.equal(rows[0]!.retained_at, null, 'somebody else changed retention');
  });

  it('retaining twice is retaining once', async () => {
    const upload = await octet(Buffer.from('idempotent'), alice, '/v1/media', 'POST');
    const { id } = upload.json();
    const first = await h.app.inject({ method: 'POST', url: `/v1/media/${id}/retain`, headers: bearer(alice) });
    const second = await h.app.inject({ method: 'POST', url: `/v1/media/${id}/retain`, headers: bearer(alice) });

    assert.equal(second.statusCode, 200);
    // The moment it was first kept, not the moment of the retry: a client that
    // loses its answer and tries again must not move the record.
    assert.equal(first.json().retainedAt, second.json().retainedAt);
  });

  it('another account cannot fetch an attachment without the token', async () => {
    const mallory = await registerUser(h.app, 'nosy');
    const upload = await octet(Buffer.from('not for you'), alice, '/v1/media', 'POST');
    const { id, token } = upload.json();

    // Knowing the id is not enough. It used to be: the route checked that the
    // caller was signed in and then threw the account away.
    const bare = await h.app.inject({
      method: 'GET',
      url: `/v1/media/${id}`,
      headers: bearer(mallory),
    });
    assert.equal(bare.statusCode, 404, 'and says nothing about whether it exists');

    const wrong = await h.app.inject({
      method: 'GET',
      url: `/v1/media/${id}`,
      headers: { ...bearer(mallory), 'x-privio-media-token': 'not-the-token' },
    });
    assert.equal(wrong.statusCode, 404);

    const right = await h.app.inject({
      method: 'GET',
      url: `/v1/media/${id}`,
      headers: { ...bearer(mallory), 'x-privio-media-token': token },
    });
    assert.equal(right.statusCode, 200, 'whoever can read the message can fetch the file');
    assert.deepEqual(right.rawPayload, Buffer.from('not for you'));
  });

  it('an avatar is fetched by a contact, and not by a stranger', async () => {
    const friend = await registerUser(h.app, 'friend');
    const stranger = await registerUser(h.app, 'stranger');
    const upload = await octet(Buffer.from('a face'), alice, '/v1/media?kind=avatar', 'POST');
    const { id, token } = upload.json();
    assert.equal(token, undefined, 'an avatar id is published to contacts; a token with it would be too');

    await h.app.inject({
      method: 'POST',
      url: '/v1/contacts',
      headers: bearer(friend),
      payload: { username: 'alice' },
    });

    const byContact = await h.app.inject({
      method: 'GET',
      url: `/v1/media/${id}`,
      headers: bearer(friend),
    });
    assert.equal(byContact.statusCode, 200);

    const byStranger = await h.app.inject({
      method: 'GET',
      url: `/v1/media/${id}`,
      headers: bearer(stranger),
    });
    assert.equal(byStranger.statusCode, 404, 'a picture is not for anyone who asks');
  });

  it('an avatar reaches the people its owner shares it with, and nobody else', async () => {
    const owner = await registerUser(h.app, 'avowner');
    const asked = await registerUser(h.app, 'avasked');
    const grouped = await registerUser(h.app, 'avgrouped');
    const blocked = await registerUser(h.app, 'avblocked');
    const stranger = await registerUser(h.app, 'avstranger');
    const { id } = (await octet(Buffer.from('a face'), owner, '/v1/media?kind=avatar', 'POST')).json();
    const fetch = (viewer: typeof owner) =>
      h.app.inject({ method: 'GET', url: `/v1/media/${id}`, headers: bearer(viewer) });

    // The owner added this one: they wrote first, and their messages carry the key.
    await h.app.inject({
      method: 'POST',
      url: '/v1/contacts',
      headers: bearer(owner),
      payload: { username: 'avasked' },
    });
    assert.equal((await fetch(asked)).statusCode, 200, 'somebody the owner added');

    const group = await h.app.inject({
      method: 'POST',
      url: '/v1/groups',
      headers: bearer(owner),
      payload: { memberIds: [grouped.accountId] },
    });
    assert.equal(group.statusCode, 201, group.body);
    assert.equal((await fetch(grouped)).statusCode, 200, 'a fellow group member');

    await h.app.inject({
      method: 'POST',
      url: '/v1/contacts',
      headers: bearer(owner),
      payload: { username: 'avblocked' },
    });
    await h.app.inject({
      method: 'POST',
      url: '/v1/blocks',
      headers: bearer(owner),
      payload: { accountId: blocked.accountId },
    });
    assert.equal((await fetch(blocked)).statusCode, 404, 'not somebody the owner blocked');

    assert.equal((await fetch(stranger)).statusCode, 404, 'not a stranger with the id');
    assert.equal((await fetch(owner)).statusCode, 200, 'and always its owner');
  });

  it('requires authentication to download an attachment', async () => {
    const upload = await octet(Buffer.from('secret'), alice, '/v1/media', 'POST');
    const anonymous = await h.app.inject({ method: 'GET', url: `/v1/media/${upload.json().id}` });
    assert.equal(anonymous.statusCode, 401);
  });

  it('versions an encrypted backup and drops the superseded blob', async () => {
    const first = await octet(Buffer.from('backup-v1'), alice, '/v1/backup', 'PUT');
    assert.equal(first.json().version, 1);
    const second = await octet(Buffer.from('backup-v2-longer'), alice, '/v1/backup', 'PUT');
    assert.equal(second.json().version, 2);

    const meta = await h.app.inject({ method: 'GET', url: '/v1/backup', headers: bearer(alice) });
    assert.equal(meta.json().byteSize, Buffer.from('backup-v2-longer').length);

    const content = await h.app.inject({
      method: 'GET',
      url: '/v1/backup/content',
      headers: bearer(alice),
    });
    assert.equal(content.rawPayload.toString(), 'backup-v2-longer');

    const { rows } = await pool.query('SELECT count(*) FROM backups WHERE account_id = $1', [alice.accountId]);
    assert.equal(Number(rows[0].count), 1, 'one backup per account, not a growing pile');
  });

  it('sweeps expired attachments away with their bytes', async () => {
    const upload = await octet(Buffer.from('short-lived'), alice, '/v1/media', 'POST');
    const { id } = upload.json();
    const { rows } = await pool.query<{ storage_key: string }>(
      'UPDATE media_objects SET expires_at = now() - interval \'1 day\' WHERE id = $1 RETURNING storage_key',
      [id],
    );

    const swept = await runRetentionSweep(h.storage);
    assert.ok(swept.mediaDeleted >= 1);

    const gone = await h.app.inject({ method: 'GET', url: `/v1/media/${id}`, headers: bearer(alice) });
    assert.equal(gone.statusCode, 404);
    assert.ok(rows[0], 'the row existed before the sweep');
  });
  it('an avatar is not swept away with the attachments', async () => {
    const upload = await octet(Buffer.from('sealed-avatar'), alice, '/v1/media', 'POST');
    const { id } = upload.json();

    const set = await h.app.inject({
      method: 'PUT',
      url: '/v1/accounts/me/avatar',
      headers: bearer(alice),
      payload: { mediaId: id },
    });
    assert.equal(set.statusCode, 200);

    // Becoming an avatar lifts the attachment expiry: a picture is not a
    // message and must not disappear after the retention window.
    const { rows } = await pool.query<{ expires_at: Date }>(
      'SELECT expires_at FROM media_objects WHERE id = $1',
      [id],
    );
    assert.ok(
      rows[0]!.expires_at.getTime() > Date.now() + 365 * 86_400_000,
      'the expiry should now be far out, not the attachment window',
    );

    // And should anything push it back anyway, the sweep still skips a picture
    // somebody is using.
    await pool.query("UPDATE media_objects SET expires_at = now() - interval '1 day' WHERE id = $1", [id]);
    await runRetentionSweep(h.storage);

    const after = await pool.query('SELECT id FROM media_objects WHERE id = $1', [id]);
    assert.equal(after.rowCount, 1, 'a profile picture must not silently vanish');
  });

  it('replacing an avatar lets the old picture go', async () => {
    const first = (await octet(Buffer.from('avatar-one'), alice, '/v1/media', 'POST')).json();
    const second = (await octet(Buffer.from('avatar-two'), alice, '/v1/media', 'POST')).json();

    for (const media of [first, second]) {
      await h.app.inject({
        method: 'PUT',
        url: '/v1/accounts/me/avatar',
        headers: bearer(alice),
        payload: { mediaId: media.id },
      });
    }
    await runRetentionSweep(h.storage);

    const old = await h.app.inject({ method: 'GET', url: `/v1/media/${first.id}`, headers: bearer(alice) });
    assert.equal(old.statusCode, 404, 'the replaced picture is nobody\'s and goes');
    const current = await h.app.inject({ method: 'GET', url: `/v1/media/${second.id}`, headers: bearer(alice) });
    assert.equal(current.statusCode, 200);
  });

  it('removing an avatar lets the picture go', async () => {
    const media = (await octet(Buffer.from('to-be-removed'), alice, '/v1/media', 'POST')).json();
    await h.app.inject({
      method: 'PUT',
      url: '/v1/accounts/me/avatar',
      headers: bearer(alice),
      payload: { mediaId: media.id },
    });

    const removed = await h.app.inject({
      method: 'DELETE',
      url: '/v1/accounts/me/avatar',
      headers: bearer(alice),
    });
    assert.equal(removed.statusCode, 200);

    // Setting an avatar pushes its expiry a hundred years out. Taking it away
    // has to push it back, or the blob stays in storage forever — and the
    // route could not name it: `UPDATE ... RETURNING avatar_media_id` returns
    // the NULL the same statement has just written, not what was there.
    await runRetentionSweep(h.storage);
    const gone = await pool.query('SELECT id FROM media_objects WHERE id = $1', [media.id]);
    assert.equal(gone.rowCount, 0, 'a picture nobody points at is not kept for a century');
  });

  it('refuses an avatar that is not the caller\'s own upload', async () => {
    const mallory = await registerUser(h.app, 'mallory');
    const upload = (await octet(Buffer.from('someone-elses'), alice, '/v1/media', 'POST')).json();

    const stolen = await h.app.inject({
      method: 'PUT',
      url: '/v1/accounts/me/avatar',
      headers: bearer(mallory),
      payload: { mediaId: upload.id },
    });
    assert.equal(stolen.statusCode, 404, 'and the error says nothing about whether it exists');
  });

  it('the server stores a pointer to ciphertext, never a picture', async () => {
    const sealed = Buffer.from('this was sealed with a profile key');
    const upload = (await octet(sealed, alice, '/v1/media', 'POST')).json();
    await h.app.inject({
      method: 'PUT',
      url: '/v1/accounts/me/avatar',
      headers: bearer(alice),
      payload: { mediaId: upload.id },
    });

    const { rows } = await pool.query('SELECT avatar_media_id FROM accounts WHERE id = $1', [alice.accountId]);
    assert.equal(rows[0].avatar_media_id, upload.id);

    // A contact sees the pointer; opening it still needs a key the server has
    // never held.
    const bob = await registerUser(h.app, 'bob');
    const profile = await h.app.inject({ method: 'GET', url: '/v1/users/alice', headers: bearer(bob) });
    assert.equal(profile.json().avatarMediaId, upload.id);
    assert.ok(profile.json().avatarUpdatedAt);
  });

  it("keeps a disappearing message's file only as long as it can be of use", async () => {
    // The point of doing this server-side at all: a timer that runs only on a
    // screen leaves the ciphertext sitting here for the full retention period.
    const short = (
      await octet(Buffer.from('sealed'), alice, '/v1/media?expiresInSeconds=7200', 'POST')
    ).json();
    const ordinary = (await octet(Buffer.from('sealed'), alice, '/v1/media', 'POST')).json();

    assert.ok(
      new Date(short.expiresAt) < new Date(ordinary.expiresAt),
      'a file attached to a message set to vanish must not outlive the default',
    );
    const twoHours = Date.now() + 7200 * 1000;
    assert.ok(Math.abs(new Date(short.expiresAt).getTime() - twoHours) < 60_000);
  });

  it('never lengthens the retention because an uploader asked for more', async () => {
    const greedy = (
      await octet(Buffer.from('sealed'), alice, '/v1/media?expiresInSeconds=99999999', 'POST')
    ).json();
    const ordinary = (await octet(Buffer.from('sealed'), alice, '/v1/media', 'POST')).json();

    // Within a second of each other: the clamp gave it the ordinary retention.
    assert.ok(
      Math.abs(new Date(greedy.expiresAt).getTime() - new Date(ordinary.expiresAt).getTime()) <
        1000,
    );
  });

  it('refuses a retention short enough to lose the file before it is fetched', async () => {
    const tooShort = await octet(
      Buffer.from('sealed'),
      alice,
      '/v1/media?expiresInSeconds=5',
      'POST',
    );
    assert.equal(tooShort.statusCode, 400);
  });

  it('shortens nothing for an avatar, which is not a message attachment', async () => {
    const avatar = (
      await octet(
        Buffer.from('sealed'),
        alice,
        '/v1/media?kind=avatar&expiresInSeconds=7200',
        'POST',
      )
    ).json();
    const ordinary = (await octet(Buffer.from('sealed'), alice, '/v1/media', 'POST')).json();

    assert.ok(
      Math.abs(new Date(avatar.expiresAt).getTime() - new Date(ordinary.expiresAt).getTime()) <
        1000,
      'a profile picture stays as long as it is somebody\'s picture',
    );
  });
});
