import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { after, before, beforeEach, describe, it } from 'node:test';
import { pool } from '../src/db/pool.js';
import { combinedAccessKey, loadSealedSenderKeys } from '../src/services/sealed_sender.js';
import {
  bearer,
  closePool,
  createHarness,
  deviceBody,
  deviceFixture,
  registerUser,
  truncateAll,
  type TestHarness,
  type TestUser,
} from './helpers.js';

/**
 * Sealed sender in groups: the server fans a message out to the members and
 * does not learn which member wrote it. See docs/sealed-sender.md, "Groups".
 */
describe('sealed group sends', () => {
  let h: TestHarness;
  let owner: TestUser;
  let member: TestUser;
  let outsider: TestUser;
  let ownerSecond: string;
  let groupId: string;
  const keys = new Map<string, Buffer>();

  const setKey = async (user: TestUser) => {
    const key = randomBytes(16);
    keys.set(user.accountId, key);
    const out = await h.app.inject({
      method: 'PUT',
      url: '/v1/accounts/me/unidentified-access',
      headers: bearer(user),
      payload: { accessKey: key.toString('base64') },
    });
    assert.equal(out.statusCode, 200, out.body);
  };

  const groupKey = (...users: TestUser[]) =>
    combinedAccessKey(users.map((u) => keys.get(u.accountId) ?? null))!.toString('base64');

  const everyDevice = () => [owner.deviceId, ownerSecond, member.deviceId];

  const copies = (deviceIds: string[]) =>
    deviceIds.map((deviceId) => ({
      deviceId,
      registrationId: 4242,
      content: Buffer.from(`sealed for ${deviceId}`).toString('base64'),
    }));

  const send = (
    messages: ReturnType<typeof copies>,
    headers: Record<string, string> = { 'unidentified-access-key': groupKey(owner, member) },
    id = groupId,
  ) =>
    h.app.inject({
      method: 'POST',
      url: `/v1/messages/sealed/group/${id}`,
      headers,
      payload: { messages },
    });

  before(async () => {
    h = await createHarness({ sealedSender: loadSealedSenderKeys({ NODE_ENV: 'test' })! });
  });
  beforeEach(async () => {
    await truncateAll();
    keys.clear();
    owner = await registerUser(h.app, 'sgowner');
    member = await registerUser(h.app, 'sgmember');
    outsider = await registerUser(h.app, 'sgoutsider');
    // The owner has a second phone: its copy has to be sealed too.
    const second = await h.app.inject({
      method: 'POST',
      url: '/v1/sessions',
      payload: {
        username: owner.username,
        password: owner.password,
        device: deviceBody(deviceFixture()),
      },
    });
    assert.equal(second.statusCode, 200, second.body);
    ownerSecond = second.json().deviceId as string;
    const created = await h.app.inject({
      method: 'POST',
      url: '/v1/groups',
      headers: bearer(owner),
      payload: { memberIds: [member.accountId] },
    });
    assert.equal(created.statusCode, 201, created.body);
    groupId = created.json().id as string;
    for (const user of [owner, member, outsider]) await setKey(user);
  });
  after(async () => {
    await h.close();
    await closePool();
  });

  it('delivers to every device and stores nothing that names the sender', async () => {
    const out = await send(copies(everyDevice()));
    assert.equal(out.statusCode, 202, out.body);
    assert.equal(out.json().deliveredTo, 3);

    const { rows } = await pool.query(
      `SELECT envelope_type, sender_account_id, sender_device_id, group_id FROM envelopes`,
    );
    assert.equal(rows.length, 3);
    for (const row of rows) {
      assert.equal(row.envelope_type, 'sealed');
      assert.equal(row.sender_account_id, null);
      assert.equal(row.sender_device_id, null);
      assert.equal(row.group_id, groupId, 'the group is known; the author is not');
    }

    const drain = await h.app.inject({ method: 'GET', url: '/v1/messages', headers: bearer(member) });
    const [envelope] = drain.json().envelopes as Array<Record<string, unknown>>;
    assert.equal(envelope!.type, 'sealed');
    assert.equal(envelope!.senderAccountId, null);
    assert.equal(envelope!.groupId, groupId);
  });

  it('refuses a send that also carries a session', async () => {
    const out = await send(copies(everyDevice()), {
      'unidentified-access-key': groupKey(owner, member),
      ...bearer(owner),
    });
    assert.equal(out.statusCode, 400);
    assert.equal(out.json().error, 'do_not_identify');
  });

  it('needs every member’s key: one member’s key alone is not enough', async () => {
    const out = await send(copies(everyDevice()), {
      'unidentified-access-key': keys.get(member.accountId)!.toString('base64'),
    });
    assert.equal(out.statusCode, 401);
    assert.equal(out.json().error, 'unidentified_access_denied');
  });

  it('a member who accepts no sealed messages turns the whole send away', async () => {
    await h.app.inject({
      method: 'DELETE',
      url: '/v1/accounts/me/unidentified-access',
      headers: bearer(member),
    });
    // Not even with the keys of everybody else who does accept them: that
    // would let a sealed message reach somebody who said no.
    const out = await send(copies(everyDevice()), { 'unidentified-access-key': groupKey(owner) });
    assert.equal(out.statusCode, 401);
  });

  it('a group that does not exist reads exactly like a wrong key', async () => {
    const missing = await send(
      copies(everyDevice()),
      { 'unidentified-access-key': groupKey(owner, member) },
      '00000000-0000-4000-8000-000000000000',
    );
    const wrong = await send(copies(everyDevice()), {
      'unidentified-access-key': randomBytes(16).toString('base64'),
    });
    assert.equal(missing.statusCode, wrong.statusCode);
    assert.deepEqual(missing.json(), wrong.json());
  });

  it('the sending device is not allowed to leave itself out', async () => {
    const out = await send(copies([ownerSecond, member.deviceId]));
    assert.equal(out.statusCode, 409, out.body);
    assert.deepEqual(out.json().missingDevices, [owner.deviceId]);
  });

  it('nor to reach somebody outside the group', async () => {
    const out = await send(copies([...everyDevice(), outsider.deviceId]));
    assert.equal(out.statusCode, 409, out.body);
    assert.deepEqual(out.json().extraDevices, [outsider.deviceId]);
  });

  it('a removed member’s key no longer opens the door', async () => {
    const before = groupKey(owner, member);
    const removed = await h.app.inject({
      method: 'DELETE',
      url: `/v1/groups/${groupId}/members/${member.accountId}`,
      headers: bearer(owner),
    });
    assert.ok(removed.statusCode < 300, removed.body);
    const out = await send(copies([owner.deviceId, ownerSecond]), {
      'unidentified-access-key': before,
    });
    assert.equal(out.statusCode, 401);
  });

  it('is not written to the log', async () => {
    const lines: string[] = [];
    const logged = await createHarness({
      sealedSender: loadSealedSenderKeys({ NODE_ENV: 'test' })!,
      logStream: { write: (line: string) => void lines.push(line) },
    });
    try {
      // The harness truncates on start, so the group is made again here.
      const a = await registerUser(logged.app, 'sglogowner');
      const b = await registerUser(logged.app, 'sglogmember');
      const created = await logged.app.inject({
        method: 'POST',
        url: '/v1/groups',
        headers: bearer(a),
        payload: { memberIds: [b.accountId] },
      });
      const id = created.json().id as string;
      lines.length = 0;
      await logged.app.inject({
        method: 'POST',
        url: `/v1/messages/sealed/group/${id}`,
        headers: { 'unidentified-access-key': randomBytes(16).toString('base64') },
        payload: { messages: copies([a.deviceId, b.deviceId]) },
      });
      // A control: the same harness does log an ordinary request.
      await logged.app.inject({ method: 'GET', url: '/v1/groups', headers: bearer(a) });
      const text = lines.join('');
      assert.ok(text.includes('/v1/groups'), 'the log stream is live');
      assert.ok(!text.includes('/v1/messages/sealed/group'), text);
    } finally {
      await logged.close();
    }
  });
});
