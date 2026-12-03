import { Router } from 'express';
import { z } from 'zod';
import { ServiceUnavailableError, UnauthorizedError } from '../../core/errors.js';
import { logger } from '../../core/logger.js';
import type { DatabaseClient } from '../../database/pool.js';
import { configuredRevenueCat, type RevenueCatClient } from '../../integrations/revenueCat.js';
import type { createAuthenticateMiddleware } from '../../middleware/authenticate.js';
import { id, page, pagination, result, route, routeAuthentication, rows } from '../identity/http.js';

const tag = 'Digital commerce';
const storefront = z.object({ channel: z.enum(['ios', 'android', 'web']), country: z.string().regex(/^[A-Z]{2}$/) }).strict();
const storeOffer = z.object({
  store: z.enum(['app_store', 'play_store']), sku: z.string(), basePlan: z.string().nullable(),
  subscriptionGroup: z.string().nullable(), currency: z.string(), configurationVersion: z.number().int(),
});
const productOffer = z.object({ id, label: z.string(), kind: z.string(), offer: storeOffer.nullable() });
const storedProductOffer = productOffer.extend({
  offer: storeOffer.extend({ providerProductId: z.string(), providerAppId: z.string() }).nullable(),
});
const historyItem = z.object({
  id, productId: id, store: z.enum(['app_store', 'play_store']), status: z.string(),
  autoRenewal: z.string().nullable(), startsAt: z.string(), endsAt: z.string().nullable(), verifiedAt: z.string(), active: z.boolean(),
});
const accessItem = z.object({
  id, resourceId: id, source: z.string(), status: z.string(), active: z.boolean(), expiresAt: z.string().nullable(),
});
const accessCursor = z.string().length(73).refine(cursor => {
  const [sourceId, resourceId] = cursor.split('.');
  return id.safeParse(sourceId).success && id.safeParse(resourceId).success;
});
const accessPage = pagination.extend({ cursor: accessCursor.optional(), resourceId: id.optional() }).strict();
const queued = z.object({ state: z.literal('pending_verification'), queued: z.boolean() });

export function createDigitalRouter(
  authenticate: ReturnType<typeof createAuthenticateMiddleware>,
  override?: DatabaseClient | null,
  provider: RevenueCatClient | null = configuredRevenueCat
) {
  const router = Router();
  routeAuthentication.set(router, authenticate());
  const config = provider?.config;
  const scope = [config?.projectId ?? null, config?.environment ?? null];

  route(router, override, {
    method: 'get', path: '/digital/products/:id', title: 'Find a configured digital store offer', tag,
    query: storefront, output: productOffer,
  }, async ({ db, params, query, requestId }) => {
    const store = query.channel === 'ios' ? 'app_store' : query.channel === 'android' ? 'play_store' : null;
    const app = store && config?.salesEnabled ? config.apps[store] : null;
    const product = storedProductOffer.parse(await result(db, 'SELECT public.digital_product_offer($1,$2,$3,$4,$5,$6) AS data',
      [params.id, ...scope, store, app ?? null, query.country]));
    if (product.offer && provider) {
      const { providerProductId, providerAppId, ...offer } = product.offer;
      const eligible = await provider.matchesSku({
        productId: providerProductId, appId: providerAppId, store: offer.store, sku: offer.sku, basePlan: offer.basePlan,
        recurring: product.kind === 'membership',
      }, true).catch(() => {
        logger.warn({ requestId, productId: params.id }, 'Digital offer validation unavailable');
        return false;
      });
      if (eligible) return { ...product, offer };
    }
    return { ...product, offer: null };
  });

  route(router, override, {
    method: 'post', path: '/digital/billing/session', title: 'Get the signed-in learner’s store account identifier', tag,
    body: z.object({}).strict(), sensitive: true, output: z.object({ appUserId: id }),
  }, async ({ db, auth }) => {
    if (!config) throw new ServiceUnavailableError('Digital billing is unavailable.');
    const appUserId = await result(db, 'SELECT public.digital_begin_billing($1,$2,$3) AS data', [auth.userId, ...scope]);
    return { appUserId };
  });

  for (const action of ['verify', 'restore'] as const) {
    route(router, override, {
      method: 'post', path: '/digital/purchases/' + action, title: 'Queue account-bound store ' + action,
      tag, body: z.object({}).strict(), sensitive: true, status: 202, output: queued,
    }, async ({ db, auth }) => {
      if (!config) throw new ServiceUnavailableError('Digital billing is unavailable.');
      await result(db, 'SELECT public.digital_begin_billing($1,$2,$3) AS data', [auth.userId, ...scope]);
      const enqueued = await result(db, 'SELECT public.digital_queue_refresh($1,$2,$3) AS data', [auth.userId, ...scope]);
      return { state: 'pending_verification', queued: enqueued };
    });
  }

  for (const [path, kind] of [['/digital/purchases', 'purchase'], ['/digital/subscriptions', 'subscription']] as const) {
    route(router, override, {
      method: 'get', path, title: 'List the learner’s verified digital ' + kind + ' history', tag, query: pagination.strict(),
      output: z.object({ items: z.array(historyItem), nextCursor: id.nullable() }),
    }, ({ db, auth, query }) => page(db, 'SELECT * FROM public.digital_store_history($1,$2,$3,$4,$5,$6)',
      [auth.userId, ...scope, kind, query.cursor ?? null], query.limit));
  }

  route(router, override, {
    method: 'get', path: '/digital/entitlements', title: 'List independent sources of digital access', tag, query: accessPage,
    output: z.object({ items: z.array(accessItem), nextCursor: accessCursor.nullable() }),
  }, async ({ db, auth, query }) => {
    const [sourceId, resourceId] = query.cursor?.split('.') ?? [];
    const data = await rows<z.infer<typeof accessItem>>(db, `SELECT id, resource_id AS "resourceId", source,
      status, active, expires_at AS "expiresAt" FROM public.digital_access_sources($1,$2,$3,$4)
      WHERE $5::uuid IS NULL OR (id,resource_id) > ($5::uuid,$6::uuid)
      ORDER BY id,resource_id LIMIT $7`,
    [auth.userId, ...scope, query.resourceId ?? null, sourceId ?? null, resourceId ?? null, query.limit + 1]);
    const items = data.slice(0, query.limit);
    const last = items.at(-1);
    return { items, nextCursor: last && data.length > query.limit ? last.id + '.' + last.resourceId : null };
  });

  route(router, override, {
    method: 'post', path: '/webhooks/revenuecat', title: 'Accept a raw-body signed RevenueCat reconciliation event',
    tag, guest: true, status: 202, output: z.object({ accepted: z.boolean() }),
  }, async ({ db, request, response }) => {
    response.set('Cache-Control', 'no-store');
    if (!provider) throw new ServiceUnavailableError('Digital billing is unavailable.');
    if (!request.rawBody) throw new UnauthorizedError('Missing signed billing webhook body.');
    const event = provider.authenticateEvent(request.rawBody, request.header('x-revenuecat-webhook-signature') ?? '');
    if (event) {
      await result(db, 'SELECT public.digital_receive_event($1,$2,$3,$4,$5,$6) AS data',
        [...scope, event.id, event.type, event.hash, event.accounts]);
    }
    return { accepted: true };
  });

  return router;
}
