import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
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
import { pool } from '../src/db/pool.js';

/**
 * An account that destroys itself when a device's lock screen is given the
 * wrong code too many times.
 *
 * The counting is the device's. What the server does is hold the digest of a
 * secret the device made, and wipe when that secret is presented — and refuse
 * to wipe for anything less.
 */
let harness: TestHarness;
let owner: TestUser;

before(async () => {
  harness = await createHarness();
});
after(async () => {
  await harness.close();
  await closePool();
});

const secret = () => randomBytes(32).toString('base64');

const arm = (user: TestUser, value: string | null, password = user.password) =>
  harness.app.inject({
    method: 'PUT',
    url: '/v1/accounts/me/self-destruct',
    headers: bearer(user),
    payload: { currentPassword: password, secret: value },
  });

const wipe = (user: TestUser, value: string) =>
  harness.app.inject({
    method: 'POST',
    url: '/v1/accounts/me/wipe',
    headers: bearer(user),
    payload: { duressCode: value },
  });

const me = (user: TestUser) =>
  harness.app.inject({ method: 'GET', url: '/v1/accounts/me', headers: bearer(user) });

describe('self-destruction', () => {
  before(async () => {
    await truncateAll();
    owner = await registerUser(harness.app, 'owner');
  });

  test('is off until the account asks for it', async () => {
    assert.equal((await me(owner)).json().selfDestructArmed, false);
  });

  test('a signed-in device cannot destroy an account that never armed it', async () => {
    // A stolen session token and a guess. There is nothing for the guess to match.
    const response = await wipe(owner, secret());
    assert.equal(response.statusCode, 401);
    assert.equal((await me(owner)).statusCode, 200);
  });

  test('arming takes the account password', async () => {
    const refused = await arm(owner, secret(), 'not-the-password');
    assert.equal(refused.statusCode, 401);
    assert.equal((await me(owner)).json().selfDestructArmed, false);
  });

  test('the secret has to be one no person could have chosen', async () => {
    const response = await arm(owner, '12345');
    assert.equal(response.statusCode, 400);
  });

  test('armed, the wrong secret still destroys nothing', async () => {
    const real = secret();
    assert.equal((await arm(owner, real)).statusCode, 200);
    assert.equal((await me(owner)).json().selfDestructArmed, true);

    assert.equal((await wipe(owner, secret())).statusCode, 401);
    assert.equal((await me(owner)).statusCode, 200);

    // Only a digest is kept.
    const { rows } = await pool.query<{ self_destruct_hash: string }>(
      'SELECT self_destruct_hash FROM accounts WHERE id = $1',
      [owner.accountId],
    );
    assert.ok(rows[0]!.self_destruct_hash.startsWith('$argon2id$'));
    assert.ok(!rows[0]!.self_destruct_hash.includes(real));
  });

  test('it can be turned off again, and then nothing opens the door', async () => {
    const real = secret();
    await arm(owner, real);
    assert.equal((await arm(owner, null)).statusCode, 200);
    assert.equal((await me(owner)).json().selfDestructArmed, false);
    assert.equal((await wipe(owner, real)).statusCode, 401);
  });

  test('the device’s own secret destroys the account, and every session with it', async () => {
    await truncateAll();
    const doomed = await registerUser(harness.app, 'doomed');
    const friend = await registerUser(harness.app, 'friend');
    await harness.app.inject({
      method: 'POST',
      url: '/v1/contacts',
      headers: bearer(doomed),
      payload: { username: 'friend' },
    });
    const real = secret();
    await arm(doomed, real);

    const response = await wipe(doomed, real);
    assert.equal(response.statusCode, 200, response.body);
    assert.equal((await me(doomed)).statusCode, 401, 'the session went with it');

    const { rows } = await pool.query<{ self_destruct_hash: string | null; devices: number; contacts: number }>(
      `SELECT self_destruct_hash,
              (SELECT count(*) FROM devices WHERE account_id = a.id) AS devices,
              (SELECT count(*) FROM contacts WHERE account_id = a.id) AS contacts
         FROM accounts a WHERE id = $1`,
      [doomed.accountId],
    );
    assert.deepEqual(rows[0], { self_destruct_hash: null, devices: 0, contacts: 0 });
    assert.equal((await me(friend)).statusCode, 200, 'nobody else was touched');
  });
});
