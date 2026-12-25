import type { FastifyBaseLogger, FastifyPluginAsync } from 'fastify';
import { z } from 'zod';
import { authenticator } from 'otplib';
import { canStoreSecrets, openSecret, sealSecret } from '../services/totp.js';
import { isLocked, recordFailure, recordSuccess } from '../services/login_throttle.js';
import { pool, withTransaction } from '../db/pool.js';
import { auth } from '../plugins/auth.js';
import * as accounts from '../services/accounts.js';
import * as official from '../services/official_channel.js';
import { ownStatus } from '../services/status.js';
import type { BlobStorage } from '../services/storage.js';
import { deviceRegistrationSchema, registerDevice } from '../services/devices.js';
import {
  createSession,
  liveSessionsFor,
  revokeAllSessions,
  revokeSession,
} from '../services/sessions.js';
import { announceRevocation } from '../services/revocation.js';
import { wakeKeyHolders } from '../services/key_requests.js';
import type { DeliveryBus } from '../services/bus.js';
import { hashSecret, verifySecret } from '../util/crypto.js';
import { ApiError } from '../util/errors.js';
import {
  base64Bytes,
  disappearSecondsSchema,
  parse,
  passwordSchema,
  usernameSchema,
  usernameSkeleton,
  uuidSchema,
} from '../util/validate.js';
import { DISPLAY_NAME_LIMIT, cleanDisplayName, isTooLong } from '../services/display_name.js';
import { config, rateLimitFactor } from '../config.js';

/**
 * The budget for routes that check a credential: a password, a wipe code, a
 * six-digit code. Ten attempts per address per five minutes, which is generous
 * for a person and useless for a guesser.
 *
 * It is declared per route rather than around the plugin, because reading your
 * own account is not an attempt at anything and must not spend the same
 * allowance a login does.
 */
/**
 * Whether a username is spoken for: by an account, by the list of held names,
 * or by anything that would be read as one of them.
 *
 * The last is what stops `paul_miller` being registered beside `paul.miller`.
 * It runs on the form both names share (`username_skeleton`, migration 045),
 * which is indexed on accounts; the held names are a few rows.
 */
async function nameIsTaken(db: Pick<typeof pool, 'query'>, username: string): Promise<boolean> {
  const { rows } = await db.query<{ taken: boolean }>(
    `SELECT EXISTS (
              SELECT 1 FROM accounts
               WHERE username_skeleton(username) = username_skeleton($1) AND deleted_at IS NULL)
         OR EXISTS (
              SELECT 1 FROM accounts WHERE username = $1)
         OR EXISTS (
              SELECT 1 FROM reserved_usernames
               WHERE username_skeleton(username) = username_skeleton($1)) AS taken`,
    [username],
  );
  return rows[0]!.taken;
}

const guessable = {
  config: {
    rateLimit: {
      max: 10 * rateLimitFactor,
      timeWindow: '5 minutes',
      keyGenerator: (request: { ip: string }) => request.ip,
    },
  },
};

// Verifying a throwaway hash on unknown usernames keeps login timing flat, so a
// failed attempt does not reveal whether the account exists.
const DUMMY_HASH_PROMISE = hashSecret('privio-timing-equaliser');

const privacySchema = z.object({
  lastSeen: z.enum(['everyone', 'contacts', 'nobody']).optional(),
  readReceipts: z.boolean().optional(),
  typingIndicators: z.boolean().optional(),
  whoCanAddMeToGroups: z.enum(['everyone', 'contacts']).optional(),
  // Who may read the profile status. Its own key, never `lastSeen` — see
  // `services/status.ts`.
  profileStatus: z.enum(['everyone', 'contacts', 'nobody']).optional(),
  // Who may read the display name. Hidden, the account is its `@username`
  // to that reader — see `displayNameFor`.
  displayName: z.enum(['everyone', 'contacts', 'nobody']).optional(),
  /**
   * The account's default disappearing-message timer, in seconds, or null for
   * off.
   *
   * It lives in `privacy` because that is the object already read at sign-in
   * and already the same on every device this account signs in on — which is
   * exactly what a *default* has to be. The server stores the number and
   * nothing else: which chats follow it, which have an exception, and when a
   * message actually goes are all decided on the devices.
   *
   * Bounded by the same ceiling as a message's own timer, so a default cannot
   * be the way somebody sets a week.
   */
  disappearAfterSeconds: disappearSecondsSchema.nullable().optional(),
});

/**
 * A display name on the wire: cleaned first, then measured.
 *
 * The `max(512)` is a stop before the work rather than the rule anybody sees —
 * it keeps a megabyte of text out of the segmenter. The rule is
 * [DISPLAY_NAME_LIMIT] visible characters, applied to what is left after the
 * invisible ones are gone, so padding a name with zero-width spaces buys
 * nobody a longer one.
 *
 * The result is `string | null`, and null is a real answer: a field cleared to
 * nothing means this account is drawn as its `@username` again.
 */
const displayNameSchema = z
  .string()
  .max(512)
  .transform(cleanDisplayName)
  .refine((name) => name === null || !isTooLong(name), {
    message: `must be at most ${DISPLAY_NAME_LIMIT} characters`,
  });

const registerSchema = z.object({
  username: usernameSchema,
  password: passwordSchema,
  displayName: displayNameSchema.optional(),
  device: deviceRegistrationSchema,
});

const loginSchema = z.object({
  username: usernameSchema,
  password: z.string().min(1).max(1024),
  totpCode: z.string().regex(/^\d{6}$/).optional(),
  device: deviceRegistrationSchema,
});

/**
 * Clears the four status columns and reports what is left, which is nothing.
 *
 * Shared by the removal endpoint and by a save whose text and emoji are both
 * empty, so the two cannot drift into storing different kinds of "no status" —
 * an empty string in one path and a NULL in the other would read differently
 * to every consumer of the column.
 */
async function clearStatus(accountId: string) {
  const { rows } = await pool.query<accounts.AccountRow>(
    `UPDATE accounts
     SET status_text = NULL, status_emoji = NULL, status_expires_at = NULL, status_updated_at = now()
     WHERE id = $1 RETURNING *`,
    [accountId],
  );
  return ownStatus(rows[0]!);
}

const accountRoutes = (storage: BlobStorage, bus: DeliveryBus): FastifyPluginAsync => async (app) => {
  /**
   * After an account has been destroyed. Never fails: by now it is gone, and
   * an answer that says otherwise would be wrong, and under duress visible.
   */
  const finishErasure = async (erasure: accounts.Erasure, log: FastifyBaseLogger) => {
    // As after an ordinary leave: somebody still in the channel makes the key
    // the next post is sealed with.
    await Promise.all(
      erasure.channelsLeft.map((id) =>
        wakeKeyHolders(bus, 'channel', id, '00000000-0000-0000-0000-000000000000').catch(() => {}),
      ),
    );
    if (erasure.unfinished.length > 0) {
      log.error({ steps: erasure.unfinished }, 'an erased account is still named somewhere');
    }
  };

  /**
   * Whether a username can still be had, before somebody types a password.
   *
   * It exists because the alternative is worse: without it the only way to
   * find out is to fill in the whole form, and a name that is taken is a name
   * you are told about after choosing a password — for something you can never
   * change afterwards.
   *
   * It does disclose that a given name exists. That is already disclosed by
   * registration itself, which answers `username_taken`, so this adds no new
   * fact about anybody — but it does make asking cheaper, so it is on the same
   * per-address budget as a password attempt and there is still no way to
   * *list* names: it answers about one name at a time, and there is no prefix
   * search anywhere in this API.
   *
   * A badly formed name is answered rather than rejected, because "that is not
   * a valid username" is exactly what the person needs to be told, and a 400
   * with a validation blob is not that.
   */
  app.get('/v1/usernames/:username', guessable, async (request) => {
    const params = parse(z.object({ username: z.string().min(1).max(64) }), request.params);
    const username = params.username.trim().toLowerCase();

    if (!/^[a-z0-9_.]{3,32}$/.test(username)) {
      return { username, available: false, reason: 'format' as const };
    }

    // "Taken" covers the name itself, a held name, and any name that would be
    // read as either — see `nameIsTaken`. All three answer the same way: the
    // list of held names is not confirmed to whoever is probing it, and the
    // person signing up needs a different name whichever it was.
    const taken = await nameIsTaken(pool, username);
    return { username, available: !taken, reason: taken ? ('taken' as const) : null };
  });

  /** Create an account and its first device. No phone number, no email. */
  app.post('/v1/accounts', guessable, async (request, reply) => {
    const body = parse(registerSchema, request.body);

    // Refused early so nobody waits for a password hash to be told so. The
    // check that decides is the one inside the transaction below.
    if (await nameIsTaken(pool, body.username)) {
      throw ApiError.conflict('username_taken', 'That username is already in use');
    }

    // Reserved names are refused before the insert, and the answer is the same
    // "taken" every other collision gets. Saying "that one is reserved" would
    // confirm the list to anybody probing it; more to the point, the person
    // trying to sign up needs a different name either way.
    //
    // The table holds names that are not accounts, which is the whole reason it
    // exists: @support and the rest have to be held empty. @botcreator stays on
    // it after bots were removed (migration 043), so nobody can take the name
    // and be mistaken for the assistant that once had it.
    const passwordHash = await hashSecret(body.password);
    const result = await withTransaction(async (client) => {
      // Two people registering names that read alike at the same moment would
      // both pass a check made before either had inserted: the unique index
      // is on the name, and the names differ. A lock on the *form* makes the
      // second wait for the first and then find it.
      await client.query('SELECT pg_advisory_xact_lock(hashtext($1))', [
        `username:${usernameSkeleton(body.username)}`,
      ]);
      if (await nameIsTaken(client, body.username)) {
        throw ApiError.conflict('username_taken', 'That username is already in use');
      }
      const { rows } = await client
        .query<{ id: string }>(
          `INSERT INTO accounts (username, display_name, password_hash)
           VALUES ($1, $2, $3) RETURNING id`,
          [body.username, body.displayName ?? null, passwordHash],
        )
        .catch((err: { code?: string }) => {
          if (err.code === '23505') throw ApiError.conflict('username_taken', 'That username is already in use');
          throw err;
        });
      const accountId = rows[0]!.id;
      const device = await registerDevice(client, accountId, body.device);
      return { accountId, ...device };
    });

    // The official channel, once in this account's life. Detached on purpose:
    // it is a nicety, and a channel that could not be joined must not be the
    // reason somebody cannot finish signing up.
    await official.ensureSubscribed(result.accountId).catch(() => {});

    const session = await createSession(result.accountId, result.deviceId);
    reply.code(201);
    return {
      accountId: result.accountId,
      deviceId: result.deviceId,
      deviceIndex: result.deviceIndex,
      username: body.username,
      token: session.token,
      expiresAt: session.expiresAt.toISOString(),
    };
  });

  /** Log in and register the calling device in one step. */
  app.post('/v1/sessions', guessable, async (request) => {
    const body = parse(loginSchema, request.body);
    const account = await accounts.findByUsername(body.username);

    // Too many wrong passwords for this name already, from anywhere: nothing
    // more is tried against it for now — see `services/login_throttle.ts`.
    // The password is not even looked at, so a right one tells a guesser
    // nothing during the lock. The one thing still honoured is a duress code:
    // somebody made to sign in after an attacker has spent the allowance must
    // still be able to destroy the account, and a guesser who happens on it
    // has destroyed what they were after.
    if (isLocked(body.username)) {
      if (account && (await accounts.matchesDuressCode(account, body.password))) {
        const open = await liveSessionsFor(account.id);
        const erasure = await accounts.wipeAccount(account.id, storage);
        await announceRevocation(bus, open, request.log);
        await finishErasure(erasure, request.log);
      } else if (!account) {
        await verifySecret(await DUMMY_HASH_PROMISE, body.password);
      }
      throw ApiError.tooManyRequests(
        'too_many_attempts',
        'Too many failed sign-ins for this account. Try again later.',
      );
    }

    if (!account) {
      await verifySecret(await DUMMY_HASH_PROMISE, body.password);
      recordFailure(body.username);
      throw ApiError.unauthorized('invalid_credentials', 'Username or password is incorrect');
    }

    const passwordOk = await verifySecret(account.password_hash, body.password);
    if (!passwordOk) {
      recordFailure(body.username);
      // A duress code looks exactly like a wrong password from outside.
      if (await accounts.matchesDuressCode(account, body.password)) {
        // Read the sessions before the wipe removes them, then close every
        // socket. A duress wipe that left a signed-in device receiving is not
        // a wipe.
        const open = await liveSessionsFor(account.id);
        const erasure = await accounts.wipeAccount(account.id, storage);
        await announceRevocation(bus, open, request.log);
        await finishErasure(erasure, request.log);
      }
      throw ApiError.unauthorized('invalid_credentials', 'Username or password is incorrect');
    }

    if (account.totp_enabled_at && account.totp_secret) {
      if (!body.totpCode) throw ApiError.unauthorized('totp_required', 'Two-factor code required');
      const secret = openSecret(account.totp_secret);
      // A secret that will not open — a rotated or lost key — must refuse the
      // login rather than wave it through. Getting past a second factor whose
      // secret the server can no longer read is the same as not having one.
      if (secret === null || !authenticator.check(body.totpCode, secret)) {
        // A six-digit code is the easier of the two secrets to guess; a
        // guesser who has the password must not get a million tries at it.
        recordFailure(body.username);
        throw ApiError.unauthorized('invalid_totp', 'Two-factor code is incorrect');
      }
    }

    recordSuccess(body.username);
    const device = await withTransaction((client) => registerDevice(client, account.id, body.device));
    // Existing accounts reach the official channel here, on their next sign-in.
    // It runs once and then never again, because the offer row it writes is
    // what the next call looks at — so somebody who removed the channel does
    // not find it back after a re-login, which is the whole point.
    await official.ensureSubscribed(account.id).catch(() => {});

    const session = await createSession(account.id, device.deviceId);
    return {
      accountId: account.id,
      deviceId: device.deviceId,
      deviceIndex: device.deviceIndex,
      username: account.username,
      token: session.token,
      expiresAt: session.expiresAt.toISOString(),
    };
  });

  app.delete('/v1/sessions/current', { preHandler: (r) => app.requireAuth(r) }, async (request) => {
    const { sessionId, accountId } = auth(request);
    // Told to close, not left to notice. Before this the socket kept running
    // on a session that no longer existed: it went on receiving envelopes and
    // its acknowledgements went on deleting them from the queue.
    await announceRevocation(bus, await revokeSession(sessionId, accountId), request.log);
    return { revoked: true };
  });

  /** Remote logout of every other device. */
  app.post('/v1/sessions/revoke-all', { preHandler: (r) => app.requireAuth(r) }, async (request) => {
    const { sessionId, accountId } = auth(request);
    const ended = await revokeAllSessions(accountId, sessionId);
    await announceRevocation(bus, ended, request.log);
    return { revoked: ended.length };
  });

  app.get('/v1/accounts/me', { preHandler: (r) => app.requireAuth(r) }, async (request) => {
    const { accountId, deviceId } = auth(request);
    const account = await accounts.findById(accountId);
    if (!account) throw ApiError.notFound('account_not_found', 'Account no longer exists');
    return {
      ...accounts.publicProfile(account),
      deviceId,
      // Their own, so no visibility check — but still through `ownStatus`, which
      // is what drops one whose moment has passed. An owner who saw an expired
      // status here would edit a line nobody else can read.
      status: ownStatus(account),
      privacy: account.privacy,
      twoFactorEnabled: account.totp_enabled_at !== null,
      duressCodeSet: account.duress_code_hash !== null,
      selfDestructArmed: account.self_destruct_hash !== null,
      createdAt: account.created_at.toISOString(),
    };
  });

  app.patch('/v1/accounts/me', { preHandler: (r) => app.requireAuth(r) }, async (request) => {
    const { accountId } = auth(request);

    // A username arriving here is refused out loud rather than dropped.
    //
    // `parse` would strip the unknown key and answer 200, and a caller that
    // asked to be renamed would be told it worked. There is no endpoint that
    // renames an account and there is a database trigger behind that, so the
    // honest answer to the attempt is that it is not allowed — see
    // migration 035 and `docs/names.md`.
    if (request.body !== null && typeof request.body === 'object' && 'username' in request.body) {
      throw ApiError.forbidden('username_immutable', 'A username cannot be changed');
    }

    const body = parse(
      z.object({
        displayName: displayNameSchema.nullable().optional(),
        privacy: privacySchema.optional(),
      }),
      request.body,
    );

    // Whether the key was sent at all, which is not the same question as what
    // it was set to: absent means "leave the name alone", and null or empty
    // means "clear it". `COALESCE` could not tell those apart, which is why
    // nobody could delete their display name before.
    const changesName = body.displayName !== undefined;
    const { rows } = await pool.query<accounts.AccountRow>(
      `UPDATE accounts
       SET display_name = CASE WHEN $3::boolean THEN $2 ELSE display_name END,
           privacy = privacy || COALESCE($4::jsonb, '{}'::jsonb)
       WHERE id = $1 RETURNING *`,
      [
        accountId,
        body.displayName ?? null,
        changesName,
        body.privacy ? JSON.stringify(body.privacy) : null,
      ],
    );
    const account = rows[0]!;
    return { ...accounts.publicProfile(account), privacy: account.privacy };
  });

  /** Change the account password. Every other session is revoked. */
  app.post(
    '/v1/accounts/me/password',
    { ...guessable, preHandler: (r) => app.requireAuth(r) },
    async (request) => {
    const { accountId, sessionId } = auth(request);
    const body = parse(
      z.object({ currentPassword: z.string().min(1), newPassword: passwordSchema }),
      request.body,
    );
    const account = await accounts.findById(accountId);
    if (!account || !(await verifySecret(account.password_hash, body.currentPassword))) {
      throw ApiError.unauthorized('invalid_credentials', 'Current password is incorrect');
    }
    await accounts.setPassword(accountId, body.newPassword);
    // Changing a password is what somebody does when they think another device
    // is not theirs any more. Leaving that device's socket open would make the
    // change cosmetic until it happened to reconnect.
    const ended = await revokeAllSessions(accountId, sessionId);
    await announceRevocation(bus, ended, request.log);
    return { updated: true, otherSessionsRevoked: ended.length };
  });

  /** Set or clear the duress code. */
  app.put(
    '/v1/accounts/me/duress-code',
    { ...guessable, preHandler: (r) => app.requireAuth(r) },
    async (request) => {
    const { accountId } = auth(request);
    const body = parse(
      z.object({
        currentPassword: z.string().min(1),
        duressCode: z.string().min(4).max(128).nullable(),
      }),
      request.body,
    );
    const account = await accounts.findById(accountId);
    if (!account || !(await verifySecret(account.password_hash, body.currentPassword))) {
      throw ApiError.unauthorized('invalid_credentials', 'Current password is incorrect');
    }
    if (body.duressCode && (await verifySecret(account.password_hash, body.duressCode))) {
      throw ApiError.badRequest(
        'duress_code_matches_password',
        'Duress code must differ from the password',
      );
    }
    await accounts.setDuressCode(accountId, body.duressCode);
    return { duressCodeSet: body.duressCode !== null };
  });

  /**
   * Arm or disarm self-destruction: the account destroying itself when a
   * device's lock screen is given the wrong code too many times.
   *
   * Off for every account until it asks. Arming takes the account password —
   * this hands a device the power to destroy the account without one, and
   * that must not be something a borrowed, unlocked phone can switch on for
   * its owner. The secret is the device's own, 32 random bytes; the server
   * keeps a digest. Sending null disarms.
   *
   * Counting the wrong codes is the device's job and only the device's: the
   * lock screen works with no network, and the server never sees a code.
   */
  app.put(
    '/v1/accounts/me/self-destruct',
    { ...guessable, preHandler: (r) => app.requireAuth(r) },
    async (request) => {
      const { accountId } = auth(request);
      const body = parse(
        z.object({
          currentPassword: z.string().min(1),
          // Base64 of at least 32 bytes: long enough that it cannot have been
          // chosen by a person, which is the property the wipe route leans on.
          secret: z.string().min(43).max(256).nullable(),
        }),
        request.body,
      );
      const account = await accounts.findById(accountId);
      if (!account || !(await verifySecret(account.password_hash, body.currentPassword))) {
        throw ApiError.unauthorized('invalid_credentials', 'Current password is incorrect');
      }
      await accounts.setSelfDestruct(accountId, body.secret);
      return { armed: body.secret !== null };
    },
  );

  /**
   * The duress wipe, from a device that is already signed in.
   *
   * The login path wipes when the code is typed instead of the password. This
   * is the other place a person under duress is standing: at the lock screen of
   * a phone that is already signed in, where there is no password to substitute
   * for. The device recognises the code offline and then tells the server, so
   * the queued envelopes and the backup go too.
   *
   * It takes the duress code rather than the password on purpose — under duress
   * the password is the one thing the person is not going to be typing.
   */
  app.post(
    '/v1/accounts/me/wipe',
    { ...guessable, preHandler: (r) => app.requireAuth(r) },
    async (request) => {
      const { accountId } = auth(request);
      const body = parse(z.object({ duressCode: z.string().min(1) }), request.body);
      const account = await accounts.findById(accountId);
      // Two things open this door: the duress code somebody typed, or the
      // device's own credential for destroying the account after too many
      // wrong codes at its lock screen (`self_destruct_hash`, migration 046).
      // The field keeps its name for both — a second name would tell anybody
      // watching the wire which of the two had just happened.
      if (
        !account ||
        !(
          (await accounts.matchesDuressCode(account, body.duressCode)) ||
          (await accounts.matchesSelfDestruct(account, body.duressCode))
        )
      ) {
        // Same answer a wrong password gets anywhere else. A caller must not be
        // able to use this to find out whether a duress code exists.
        throw ApiError.unauthorized('invalid_credentials', 'That code is not right');
      }
      const open = await liveSessionsFor(accountId);
      const erasure = await accounts.wipeAccount(accountId, storage);
      await announceRevocation(bus, open, request.log);
      await finishErasure(erasure, request.log);
      return { wiped: true };
    },
  );

  /** Step 1 of enabling 2FA: hand the client a secret to show as a QR code. */
  app.post('/v1/accounts/me/totp/setup', { preHandler: (r) => app.requireAuth(r) }, async (request) => {
    const { accountId, username } = auth(request);
    const account = await accounts.findById(accountId);
    if (account?.totp_enabled_at) {
      throw ApiError.conflict('totp_already_enabled', 'Two-factor auth is already enabled');
    }
    if (!canStoreSecrets()) {
      // Refused rather than stored in the clear. A TOTP secret does not expire,
      // so one written unsealed is a permanent hole in this account's second
      // factor, and nobody would ever be told.
      //
      // The person reading the error can do nothing about the configuration,
      // so they get a sentence they can act on and the operator gets the
      // variable name in the log.
      request.log.error(
        'Refusing TOTP setup: TOTP_SECRET_KEY is not configured, so the secret ' +
          'could only be stored in the clear. Set it to base64 of 32 random bytes.',
      );
      throw ApiError.unavailable(
        'totp_unavailable',
        'This server has not been set up for two-factor authentication. Ask whoever runs it.',
      );
    }
    const secret = authenticator.generateSecret();
    await pool.query('UPDATE accounts SET totp_secret = $2, totp_enabled_at = NULL WHERE id = $1', [
      accountId,
      sealSecret(secret),
    ]);
    return { secret, otpauthUrl: authenticator.keyuri(username, 'Privio', secret) };
  });

  /** Step 2: prove the authenticator app works before the factor becomes mandatory. */
  app.post(
    '/v1/accounts/me/totp/enable',
    { ...guessable, preHandler: (r) => app.requireAuth(r) },
    async (request) => {
    const { accountId } = auth(request);
    const body = parse(z.object({ code: z.string().regex(/^\d{6}$/) }), request.body);
    const account = await accounts.findById(accountId);
    if (!account?.totp_secret) throw ApiError.badRequest('totp_not_set_up', 'Start with /totp/setup');
    const secret = openSecret(account.totp_secret);
    if (secret === null || !authenticator.check(body.code, secret)) {
      throw ApiError.badRequest('invalid_totp', 'Code is incorrect');
    }
    await pool.query('UPDATE accounts SET totp_enabled_at = now() WHERE id = $1', [accountId]);
    return { twoFactorEnabled: true };
  });

  app.delete(
    '/v1/accounts/me/totp',
    { ...guessable, preHandler: (r) => app.requireAuth(r) },
    async (request) => {
    const { accountId } = auth(request);
    const body = parse(z.object({ currentPassword: z.string().min(1) }), request.body);
    const account = await accounts.findById(accountId);
    if (!account || !(await verifySecret(account.password_hash, body.currentPassword))) {
      throw ApiError.unauthorized('invalid_credentials', 'Current password is incorrect');
    }
    await pool.query(
      'UPDATE accounts SET totp_secret = NULL, totp_enabled_at = NULL WHERE id = $1',
      [accountId],
    );
    return { twoFactorEnabled: false };
  });

  /**
   * Account recovery blob: the client seals its identity keys with a recovery
   * key the user writes down. The server stores the ciphertext and nothing else.
   */
  app.put('/v1/accounts/me/recovery', { preHandler: (r) => app.requireAuth(r) }, async (request) => {
    const { accountId } = auth(request);
    const body = parse(
      z.object({ blob: base64Bytes(1, config.MAX_ENVELOPE_BYTES * 4) }),
      request.body,
    );
    await pool.query('UPDATE accounts SET recovery_blob = $2 WHERE id = $1', [accountId, body.blob]);
    return { stored: true, byteSize: body.blob.length };
  });

  app.get('/v1/accounts/me/recovery', { preHandler: (r) => app.requireAuth(r) }, async (request) => {
    const { accountId } = auth(request);
    const { rows } = await pool.query<{ recovery_blob: Buffer | null }>(
      'SELECT recovery_blob FROM accounts WHERE id = $1',
      [accountId],
    );
    const blob = rows[0]?.recovery_blob ?? null;
    if (!blob) throw ApiError.notFound('no_recovery_blob', 'No recovery blob stored');
    return { blob: blob.toString('base64') };
  });

  /**
   * Point the account at an avatar.
   *
   * The bytes were uploaded to /v1/media already, sealed with the owner's
   * profile key — so this stores a reference to ciphertext, and the server can
   * no more see the picture than it can read a message. The upload must belong
   * to the caller: without that check anyone could adopt anyone else's object
   * id and confirm, by watching for an error, whether it exists.
   */
  app.put('/v1/accounts/me/avatar', { preHandler: (r) => app.requireAuth(r) }, async (request) => {
    const { accountId } = auth(request);
    const body = parse(z.object({ mediaId: uuidSchema }), request.body);

    const { rows } = await pool.query<{ id: string }>(
      'SELECT id FROM media_objects WHERE id = $1 AND owner_account_id = $2',
      [body.mediaId, accountId],
    );
    if (!rows[0]) throw ApiError.notFound('media_not_found', 'No such upload of yours');

    const previous = await withTransaction(async (client) => {
      const { rows: old } = await client.query<{ avatar_media_id: string | null }>(
        'SELECT avatar_media_id FROM accounts WHERE id = $1 FOR UPDATE',
        [accountId],
      );
      await client.query(
        'UPDATE accounts SET avatar_media_id = $2, avatar_updated_at = now() WHERE id = $1',
        [accountId, body.mediaId],
      );
      // An avatar outlives the attachment retention window; the sweep also skips
      // referenced objects, and this keeps the expiry itself honest.
      await client.query(
        `UPDATE media_objects SET expires_at = now() + interval '100 years' WHERE id = $1`,
        [body.mediaId],
      );
      return old[0]?.avatar_media_id ?? null;
    });

    // The old picture is nobody's now: let it fall into the next sweep.
    if (previous && previous !== body.mediaId) {
      await pool.query('UPDATE media_objects SET expires_at = now() WHERE id = $1', [previous]);
    }
    return { avatarMediaId: body.mediaId };
  });

  app.delete('/v1/accounts/me/avatar', { preHandler: (r) => app.requireAuth(r) }, async (request) => {
    const { accountId } = auth(request);
    // `RETURNING avatar_media_id` would hand back the value this statement has
    // just set — NULL — so the picture being removed was never named and was
    // left to sit in storage under the hundred-year expiry that making it an
    // avatar gave it. Reading the row first is what learns the old id.
    const { rows } = await pool.query<{ previous: string | null }>(
      `WITH prev AS (SELECT id, avatar_media_id FROM accounts WHERE id = $1 FOR UPDATE)
       UPDATE accounts SET avatar_media_id = NULL, avatar_updated_at = now()
         FROM prev WHERE accounts.id = prev.id
       RETURNING prev.avatar_media_id AS previous`,
      [accountId],
    );
    const removed = rows[0]?.previous ?? null;
    if (removed) {
      await pool.query('UPDATE media_objects SET expires_at = now() WHERE id = $1', [removed]);
    }
    return { avatarMediaId: null };
  });

  /**
   * Set or replace the profile status.
   *
   * The account is `auth(request)` and nothing else. There is no id in the
   * path, none in the body, and no branch that would accept one — which is the
   * whole of "a user may only change their own status": not a check that could
   * be forgotten, but an endpoint with nowhere to put somebody else's name.
   *
   * An empty text with no emoji is a removal, so a client that clears the field
   * and saves gets the same result as one that pressed Remove. Two ways to
   * express one intention, one stored outcome.
   */
  app.put('/v1/accounts/me/status', { preHandler: (r) => app.requireAuth(r) }, async (request) => {
    const { accountId } = auth(request);
    const body = parse(
      z.object({
        text: z.string().trim().max(140).nullable().optional(),
        // One to eight UTF-16 units: enough for a flag or a family, short of a
        // second status line smuggled in beside the first.
        emoji: z.string().trim().min(1).max(8).nullable().optional(),
        expiresAt: z.string().datetime({ offset: true }).nullable().optional(),
      }),
      request.body,
    );

    const text = body.text?.trim() ? body.text.trim() : null;
    const emoji = body.emoji?.trim() ? body.emoji.trim() : null;
    if (text === null && emoji === null) {
      const cleared = await clearStatus(accountId);
      return { status: cleared };
    }

    // Refused rather than stored and immediately hidden. A client that sends a
    // moment already gone has a clock problem or a bug, and answering "saved"
    // to something that will never be visible is the sort of quiet success this
    // endpoint must not report.
    let expiresAt: Date | null = null;
    if (body.expiresAt != null) {
      expiresAt = new Date(body.expiresAt);
      if (Number.isNaN(expiresAt.getTime())) {
        throw ApiError.badRequest('invalid_expiry', 'Expiry is not a moment in time');
      }
      if (expiresAt.getTime() <= Date.now()) {
        throw ApiError.badRequest('expiry_in_past', 'A status cannot expire before it is set');
      }
    }

    const { rows } = await pool.query<accounts.AccountRow>(
      `UPDATE accounts
       SET status_text = $2, status_emoji = $3, status_expires_at = $4, status_updated_at = now()
       WHERE id = $1 RETURNING *`,
      [accountId, text, emoji, expiresAt],
    );
    return { status: ownStatus(rows[0]!) };
  });

  /** Remove the profile status. Idempotent: removing nothing is not an error. */
  app.delete('/v1/accounts/me/status', { preHandler: (r) => app.requireAuth(r) }, async (request) => {
    const { accountId } = auth(request);
    return { status: await clearStatus(accountId) };
  });

  app.delete('/v1/accounts/me', { preHandler: (r) => app.requireAuth(r) }, async (request) => {
    const { accountId } = auth(request);
    const body = parse(z.object({ currentPassword: z.string().min(1) }), request.body);
    const account = await accounts.findById(accountId);
    if (!account || !(await verifySecret(account.password_hash, body.currentPassword))) {
      throw ApiError.unauthorized('invalid_credentials', 'Current password is incorrect');
    }
    // Same order and the same reason: the rows that name the sockets are about
    // to be gone, so they are read first and the sockets closed afterwards.
    const open = await liveSessionsFor(accountId);
    const erasure = await accounts.deleteAccount(accountId, storage);
    await announceRevocation(bus, open, request.log);
    await finishErasure(erasure, request.log);
    return { deleted: true };
  });
};

export default accountRoutes;
