import assert from 'node:assert/strict';
import { after, before, describe, test } from 'node:test';
import {
  bearer,
  closePool,
  createHarness,
  registerUser,
  truncateAll,
  type TestHarness,
  type TestUser,
} from './helpers.js';

/**
 * Who may read a display name.
 *
 * An account's `@username` is its address and anybody who has it can write.
 * The name beside it — who that is — is for the people the account chose:
 * everyone, its own contacts, or nobody. Hidden reads exactly like never
 * having set one.
 */
let harness: TestHarness;
let owner: TestUser;
let friend: TestUser;
let stranger: TestUser;

const call = (user: TestUser, method: 'GET' | 'POST' | 'PATCH', url: string, payload?: object) =>
  harness.app.inject({ method, url, headers: bearer(user), payload });

const nameSeenBy = async (viewer: TestUser) =>
  (await call(viewer, 'GET', '/v1/users/owner')).json().displayName as string | null;

const setVisibility = (value: string) =>
  call(owner, 'PATCH', '/v1/accounts/me', { privacy: { displayName: value } });

before(async () => {
  harness = await createHarness();
  await truncateAll();
  owner = await registerUser(harness.app, 'owner');
  friend = await registerUser(harness.app, 'friend');
  stranger = await registerUser(harness.app, 'stranger');
  await call(owner, 'PATCH', '/v1/accounts/me', { displayName: 'Mara Lindqvist' });
  // The owner knows the friend. The stranger has added the owner — which is
  // the stranger's decision, and entitles them to nothing.
  await call(owner, 'POST', '/v1/contacts', { username: 'friend' });
  await call(stranger, 'POST', '/v1/contacts', { username: 'owner' });
});
after(async () => {
  await harness.close();
  await closePool();
});

describe('a display name and who reads it', () => {
  test('everyone, until the account says otherwise', async () => {
    assert.equal(await nameSeenBy(friend), 'Mara Lindqvist');
    assert.equal(await nameSeenBy(stranger), 'Mara Lindqvist');
  });

  test('contacts only: the people in the owner’s address book, not people who added the owner', async () => {
    assert.equal((await setVisibility('contacts')).statusCode, 200);
    assert.equal(await nameSeenBy(friend), 'Mara Lindqvist');
    assert.equal(await nameSeenBy(stranger), null);
  });

  test('hidden in the stranger’s own contact list too', async () => {
    const list = (await call(stranger, 'GET', '/v1/contacts')).json().contacts as Array<{
      username: string;
      displayName: string | null;
    }>;
    assert.equal(list.find((c) => c.username === 'owner')?.displayName, null);
  });

  test('and by account id, which is how a first message is put a name to', async () => {
    const byId = await call(stranger, 'GET', `/v1/users/id/${owner.accountId}`);
    assert.equal(byId.json().displayName, null);
    assert.equal(byId.json().username, 'owner', 'the address is still the address');
  });

  test('being in a group together is not being in somebody’s address book', async () => {
    const created = await call(owner, 'POST', '/v1/groups', { memberIds: [friend.accountId] });
    assert.equal(created.statusCode, 201, created.body);
    const groupId = created.json().id as string;
    const added = await call(owner, 'POST', `/v1/groups/${groupId}/members`, {
      memberIds: [stranger.accountId],
    });
    assert.ok(added.statusCode < 300, added.body);

    const names = async (viewer: TestUser) => {
      const group = await call(viewer, 'GET', `/v1/groups/${groupId}`);
      const members = group.json().members as Array<{ username: string; displayName: string | null }>;
      return members.find((m) => m.username === 'owner')?.displayName;
    };
    assert.equal(await names(friend), 'Mara Lindqvist');
    assert.equal(await names(stranger), null);
    assert.equal(await names(owner), 'Mara Lindqvist', 'an account always reads its own');
  });

  test('nobody: not even a contact, and the account still reads its own', async () => {
    await setVisibility('nobody');
    assert.equal(await nameSeenBy(friend), null);
    assert.equal(await nameSeenBy(stranger), null);
    assert.equal((await call(owner, 'GET', '/v1/accounts/me')).json().displayName, 'Mara Lindqvist');
  });

  test('hidden reads exactly like never having set one', async () => {
    const hidden = (await call(stranger, 'GET', '/v1/users/owner')).json();
    const unset = (await call(owner, 'GET', '/v1/users/stranger')).json();
    assert.equal(hidden.displayName, unset.displayName);
    assert.deepEqual(Object.keys(hidden).sort(), Object.keys(unset).sort());
  });

  test('blocking somebody does not uncover their name', async () => {
    await setVisibility('contacts');
    const done = await call(stranger, 'POST', '/v1/blocks', { accountId: owner.accountId });
    assert.ok(done.statusCode < 300, done.body);
    const blocked = (await call(stranger, 'GET', '/v1/blocks')).json().blocked as Array<{
      username: string;
      displayName: string | null;
    }>;
    assert.equal(blocked.find((b) => b.username === 'owner')?.displayName, null);
    assert.equal(await nameSeenBy(stranger), null);
  });

  test('anything but the three answers is refused', async () => {
    assert.equal((await setVisibility('friends-of-friends')).statusCode, 400);
  });
});
