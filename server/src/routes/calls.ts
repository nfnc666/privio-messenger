import type { FastifyPluginAsync } from 'fastify';
import { iceConfiguration } from '../services/ice.js';

/**
 * What a call needs from the server, which is as little as possible.
 *
 * Signalling is not here: an offer, an answer and every candidate travel as
 * ordinary sealed envelopes, so the server routes a call knowing exactly what
 * it knows about a message. The only thing left to ask for is where to find a
 * STUN or TURN server, and credentials for it.
 */
const callRoutes: FastifyPluginAsync = async (app) => {
  const requireLicensedAuth = {
    preHandler: [
      (r: Parameters<typeof app.requireAuth>[0]) => app.requireAuth(r),
      (r: Parameters<typeof app.requireLicense>[0]) => app.requireLicense(r),
    ],
  };

  /**
   * Authenticated, because TURN credentials are relay capacity: published
   * openly they would be someone else's bandwidth within a day.
   *
   * Clients are expected to fetch this when they connect and hold it until it
   * expires, not when a call starts. Asking at the moment of a call would tell
   * the server that a call is about to happen, which is a piece of metadata it
   * otherwise does not get.
   */
  // Licensed where a licence is sold. A TURN credential is the operator's
  // bandwidth: handed to an account that has not paid, it is a relay anybody
  // can sign up for. A call cannot be placed without a licence anyway — the
  // signalling is a message — so this refuses nothing a caller could use.
  app.get('/v1/calls/ice', requireLicensedAuth, async () => iceConfiguration());
};

export default callRoutes;
