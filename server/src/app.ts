import Fastify, { type FastifyInstance } from 'fastify';
import cors from '@fastify/cors';
import websocket from '@fastify/websocket';
import rateLimit from '@fastify/rate-limit';
import { config, rateLimitFactor } from './config.js';
import authPlugin, { bearerToken } from './plugins/auth.js';
import { resolveSession } from './services/sessions.js';
import accountRoutes from './routes/accounts.js';
import contactRoutes from './routes/contacts.js';
import accountPhoneRoutes from './routes/account_phone.js';
import callRoutes from './routes/calls.js';
import deviceRoutes from './routes/devices.js';
import { messageRoutes } from './routes/messages.js';
import { sealedSenderRoutes } from './routes/sealed_sender.js';
import { loadSealedSenderKeys, type SealedSenderKeys } from './services/sealed_sender.js';
import groupRoutes from './routes/groups.js';
import channelRoutes from './routes/channels.js';
import {
  ChannelNotifier,
  startChannelNotificationSweeper,
} from './services/channel_notifications.js';
import licenseRoutes from './routes/licenses.js';
import adminRoutes from './routes/admin.js';
import { mediaRoutes } from './routes/media.js';
import { phoneRoutes } from './routes/phone.js';
import * as officialChannel from './services/official_channel.js';
import { smsSenderFrom } from './services/sms.js';
import stickerRoutes from './routes/stickers.js';
import { backupRoutes } from './routes/backup.js';
import { websocketRoutes } from './routes/ws.js';
import { inviteWebRoutes } from './routes/invite_web.js';
import type { DeliveryBus } from './services/bus.js';
import { DeliveryService } from './services/delivery.js';
import type { PushSender } from './services/push.js';
import { createPushSender } from './services/push_setup.js';
import type { BlobStorage } from './services/storage.js';
import { LocalFileStorage } from './services/storage.js';
import { pingDatabase } from './db/pool.js';
import { ApiError } from './util/errors.js';

export interface AppDependencies {
  bus: DeliveryBus;
  push?: PushSender;
  storage?: BlobStorage;
  /**
   * What `GET /health` asks before reporting healthy. Injectable so a test can
   * make the database fail without taking the database away from every other
   * test in the process.
   */
  pingDatabase?: () => Promise<void>;
  /**
   * Sealed sender keys. Absent means "from the environment"; `null` switches
   * sealed sender off, so a test can see what a server without it answers.
   */
  sealedSender?: SealedSenderKeys | null;
  /**
   * Where the log goes. Absent means standard output; a test passes its own so
   * it can read exactly what an operator would.
   */
  logStream?: { write(line: string): void };
}

/** Reported by `GET /health`. */
const VERSION = '0.1.0';

/** Replaces the value of any credential-bearing query parameter with a marker. */
export function redactSecrets(url: string): string {
  return url.replace(/([?&](?:token|access_token)=)[^&]*/gi, '$1REDACTED');
}

export async function buildApp(deps: AppDependencies): Promise<FastifyInstance> {
  const app = Fastify({
    logger: {
      level: config.LOG_LEVEL,
      serializers: {
        // Browsers cannot set headers on a WebSocket handshake, so the session
        // token has to ride in the query string. It must not then be copied into
        // the logs, where it would outlive the request and grant whoever reads
        // them a working session.
        //
        // No client address either, and no user agent. With them, the log was
        // a record of which address looked up which person's keys, and when —
        // the largest thing an operator could see about behaviour
        // (`docs/metadata-privacy-review.md`, section 1). Rate limiting still
        // reads the address, in memory, for the life of the request.
        req(request) {
          return {
            method: request.method,
            url: redactSecrets(request.url),
            host: request.headers.host,
          };
        },
      },
      ...(deps.logStream ? { stream: deps.logStream } : {}),
    },
    // Client IPs matter for rate limiting, and the proxy in front is where
    // they come from. How much of `X-Forwarded-For` to believe is the
    // deployment's to say: see `TRUSTED_PROXIES`.
    trustProxy: config.TRUSTED_PROXIES ?? true,
    bodyLimit: config.MAX_ENVELOPE_BYTES * 300,
  });

  // UnifiedPush needs no credentials — the endpoint is the credential — so it
  // works out of the box, including on a self-hosted server with no Apple or
  // Google account at all. APNs and FCM are wired from configuration, and a
  // provider that is not configured now says so instead of falling through to
  // a logging sender that answered "sent" for a push it never made.
  const pushSetup = deps.push ? null : createPushSender(app.log);
  const push = deps.push ?? pushSetup!.sender;
  if (pushSetup) {
    app.log.info(
      { push: pushSetup.configured },
      'push providers configured; anything not listed wakes devices only while the app is open',
    );
    app.addHook('onClose', () => pushSetup.close());
  }
  const storage = deps.storage ?? new LocalFileStorage();
  const delivery = new DeliveryService(deps.bus, push, app.log);

  // Channel posts wake devices too, which they did not until now — which is
  // also why muting a channel suppressed nothing. The sweeper is for scheduled
  // posts: they become visible because time passed, but a notification has to
  // actually be sent at a moment. See migration 026.
  const channelNotifier = new ChannelNotifier(push, app.log);
  const stopChannelSweeper = startChannelNotificationSweeper(channelNotifier, (err) =>
    app.log.error({ err }, 'channel notification sweep failed'),
  );
  app.addHook('onClose', () => stopChannelSweeper());

  // Encrypted blobs arrive as raw bytes; everything else is JSON.
  app.addContentTypeParser('application/octet-stream', { parseAs: 'buffer' }, (_req, body, done) =>
    done(null, body),
  );

  app.setErrorHandler((error, request, reply) => {
    if (error instanceof ApiError) {
      const extra = error as ApiError & { missingDevices?: string[]; extraDevices?: string[] };
      return reply.code(error.statusCode).send({
        error: error.code,
        message: error.message,
        ...(extra.missingDevices ? { missingDevices: extra.missingDevices } : {}),
        ...(extra.extraDevices ? { extraDevices: extra.extraDevices } : {}),
      });
    }
    if ((error as { statusCode?: number }).statusCode === 429) {
      return reply.code(429).send({ error: 'rate_limited', message: 'Too many requests' });
    }
    if ((error as { statusCode?: number }).statusCode === 413) {
      return reply.code(413).send({ error: 'payload_too_large', message: 'Payload too large' });
    }
    // Never leak internals: log the detail, return a generic failure.
    request.log.error({ err: error }, 'unhandled error');
    return reply.code(500).send({ error: 'internal_error', message: 'Something went wrong' });
  });

  // Every answer says what it is and that it is nothing else. Without this a
  // browser handed a JSON body may decide for itself that it is a page or a
  // script; with it the declared type is the only one. The public pages set
  // the same header themselves; this is for everything that is not one.
  app.addHook('onSend', async (_request, reply) => {
    reply.header('x-content-type-options', 'nosniff');
  });

  app.setNotFoundHandler((_request, reply) =>
    reply.code(404).send({ error: 'not_found', message: 'No such endpoint' }),
  );

  await app.register(rateLimit, {
    max: 300 * rateLimitFactor,
    timeWindow: '1 minute',
    // Authenticated clients are limited per device, anonymous ones per address.
    //
    // The limiter runs on the request, before any route's own authentication,
    // so `request.auth` was never set here and every client was limited by
    // address. Everybody behind one address — a mobile carrier's NAT, an
    // office — shared one budget, and one of them could spend it for all. The
    // session is resolved here instead. A token that resolves to nothing is
    // limited by address, exactly as before, so made-up tokens buy nothing.
    keyGenerator: async (request) => {
      if (!request.auth) {
        const token = bearerToken(request);
        if (token) {
          try {
            const context = await resolveSession(token);
            if (context) request.auth = context;
          } catch {
            // The limiter is not the place to fail a request; the route's own
            // authentication will, and until then this is an address.
          }
        }
      }
      return request.auth?.deviceId ?? request.ip;
    },
  });
  // Browsers only. An empty allowlist means no origin is permitted, which is
  // the right default for a server whose clients are native apps.
  const allowedOrigins = config.CORS_ORIGINS.split(',')
    .map((origin) => origin.trim())
    .filter((origin) => origin.length > 0);
  await app.register(cors, {
    origin: allowedOrigins.length > 0 ? allowedOrigins : false,
    credentials: false,
    methods: ['GET', 'POST', 'PUT', 'PATCH', 'DELETE'],
  });

  await app.register(websocket);
  await app.register(authPlugin);

  // The tight budget belongs to the routes worth guessing at — the ones that
  // check a credential — and it is declared on each of them in
  // `routes/accounts.ts`. It used to wrap the whole account plugin, which put
  // `GET /v1/accounts/me` on a login-grade allowance: opening a settings screen
  // a few times could lock someone out of their own account for five minutes.
  await app.register(accountRoutes(storage, deps.bus));

  await app.register(deviceRoutes(deps.bus));
  await app.register(callRoutes);
  await app.register(contactRoutes);
  await app.register(accountPhoneRoutes);
  await app.register(stickerRoutes);
  // Built at start-up rather than per request, so a half-finished SMS
  // configuration fails here — where a deployment notices — rather than when
  // somebody is waiting for a text. See `services/sms.ts`.
  await app.register(phoneRoutes(smsSenderFrom()));
  // Loaded before the first request rather than on first use: the cache answers
  // `verified: false` until it is filled, and the one channel that must never
  // be answered that way is the official one.
  await officialChannel.refresh();
  await app.register(messageRoutes(delivery));
  // Loaded once, before the first request, and checked: a mismatched set stops
  // the server here rather than issuing certificates no app can verify.
  const sealedKeys =
    deps.sealedSender === undefined ? loadSealedSenderKeys(config, app.log) : deps.sealedSender;
  await app.register(sealedSenderRoutes(delivery, sealedKeys));
  await app.register(groupRoutes(deps.bus));
  await app.register(channelRoutes(deps.bus, channelNotifier));
  await app.register(licenseRoutes);
  // The operator API. Its own credential, its own session table, and nothing in
  // it that can read a message — see the header of `routes/admin.ts` for what
  // it deliberately cannot do.
  await app.register(adminRoutes);
  await app.register(mediaRoutes(storage));
  await app.register(backupRoutes(storage));
  await app.register(websocketRoutes(delivery, deps.bus));
  // Last, because it owns the shape `/:handle` — a single path segment, which
  // would shadow anything registered after it. Fastify prefers a static route
  // over a parametric one, so `/health` and `/v1/...` still win; registering
  // this at the end makes that ordering a decision rather than a coincidence.
  await app.register(inviteWebRoutes(storage));

  /**
   * Liveness *and* readiness, because the platforms this runs on offer one hook.
   *
   * It used to return 200 unconditionally, which is worse than having no health
   * check at all: with the database gone, every real request failed while the
   * platform saw a healthy instance, kept it in the load balancer, and reported
   * a successful deploy. A health check that cannot fail only certifies that
   * Node is running.
   *
   * So it takes the one dependency without which nothing works — Postgres — and
   * answers 503 when it cannot reach it. Redis is deliberately not checked: the
   * server degrades to an in-process bus without it, and failing health for a
   * degradation would take a serving instance out of rotation for no gain.
   */
  const ping = deps.pingDatabase ?? (() => pingDatabase());
  app.get('/health', async (_request, reply) => {
    try {
      await ping();
    } catch (err) {
      app.log.error({ err }, 'health check failed: database unreachable');
      return reply.code(503).send({ status: 'unhealthy', version: VERSION, database: 'unreachable' });
    }
    return { status: 'ok', version: VERSION, database: 'ok' };
  });

  /**
   * What a client has to know before it has an account.
   *
   * `licenseRequired` is the one that matters: the app asks for a key on first
   * launch, and it can only know whether to do that before anyone has signed
   * in — which rules out the authenticated licence endpoint. A self-hosted
   * server answers false here and is never asked for a key at all.
   *
   * Deliberately public and deliberately empty of anything else: this is the
   * one endpoint an unauthenticated caller can reach, so it carries policy, not
   * state, and nothing here is a secret.
   */
  app.get('/v1/server', async () => ({
    version: VERSION,
    licenseRequired: config.LICENSE_REQUIRED,
  }));

  return app;
}
