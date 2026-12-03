import { createHash, createHmac, timingSafeEqual } from 'node:crypto';
import { z } from 'zod';
import { env } from '../config/env.js';
import { UnauthorizedError, ValidationError } from '../core/errors.js';

const apiOrigin = 'https://api.revenuecat.com';
const store = z.enum(['app_store', 'play_store']);
const environment = z.enum(['sandbox', 'production']);
const identifier = z.string().min(1).max(255);
const milliseconds = z.number().int().min(0).max(8.64e15).transform(value => new Date(value).toISOString());
const storeReference = z.union([identifier, z.number().int().nonnegative().transform(String)]);
const customerPage = z.object({ items: z.array(z.unknown()).max(100), next_page: z.string().max(4096).nullable() });
const purchaseScope = z.object({
  store,
  environment,
  customer_id: z.uuid(),
  original_customer_id: z.uuid(),
  ownership: z.literal('purchased'),
  product_id: identifier,
});
const purchaseState = z.object({
  id: identifier,
  status: z.string().min(1).max(80),
  purchased_at: milliseconds,
  store_purchase_identifier: storeReference,
  quantity: z.literal(1),
});
const subscriptionState = z.object({
  id: identifier,
  status: z.string().min(1).max(80),
  current_period_starts_at: milliseconds,
  current_period_ends_at: milliseconds.nullable(),
  gives_access: z.boolean(),
  auto_renewal_status: z.string().min(1).max(80),
  store_subscription_identifier: storeReference,
});
const productResponse = z.object({
  id: identifier,
  state: z.string(),
  app_id: identifier,
  store_identifier: identifier,
  type: z.string(),
  one_time: z.object({ is_consumable: z.boolean() }).nullish(),
});

const signedEvent = z.object({ api_version: z.literal('1.0'), event: z.object({
  id: identifier,
  type: z.string().min(1).max(80),
  app_id: identifier.nullish(),
  store: z.string().nullish(),
  environment: z.string().nullish(),
  app_user_id: z.string().nullish(),
  original_app_user_id: z.string().nullish(),
  transferred_from: z.array(z.string()).max(50).nullish(),
  transferred_to: z.array(z.string()).max(50).nullish(),
}) });
const reconciliationEvents = new Set([
  'INITIAL_PURCHASE', 'NON_RENEWING_PURCHASE', 'RENEWAL', 'CANCELLATION', 'UNCANCELLATION',
  'SUBSCRIPTION_PAUSED', 'EXPIRATION', 'BILLING_ISSUE', 'PRODUCT_CHANGE', 'SUBSCRIPTION_EXTENDED',
  'REFUND_REVERSED', 'TRANSFER',
]);

export type RevenueCatStore = z.infer<typeof store>;
export type RevenueCatEnvironment = z.infer<typeof environment>;
export interface RevenueCatConfig {
  projectId: string;
  environment: RevenueCatEnvironment;
  apiSecret: string;
  webhookSecret: string;
  apps: Partial<Record<RevenueCatStore, string>>;
  salesEnabled: boolean;
}
export interface RevenueCatMapping {
  productId: string;
  appId: string;
  store: RevenueCatStore;
  sku: string;
  basePlan: string | null;
  recurring: boolean;
}

interface StoreEntry {
  kind: 'purchase' | 'subscription';
  store: RevenueCatStore;
  environment: RevenueCatEnvironment;
  customerId: string;
  originalCustomerId: string;
  ownership: 'purchased';
  productId: string;
  recordId: string;
  storeTransactionId: string;
  status: string;
  accessible: boolean;
  startsAt: string;
  endsAt: string | null;
  autoRenewal: string | null;
}

export class RevenueCatClient {
  private readonly productCache = new Map<string, {
    expiresAt: number;
    lookup: Promise<z.output<typeof productResponse> | null>;
  }>();

  constructor(readonly config: RevenueCatConfig, private readonly fetcher: typeof fetch = fetch) {}

  authenticateEvent(body: Buffer, signature: string, now = Date.now()) {
    const values = new Map(signature.split(',').map(part => {
      const [key = '', value = ''] = part.trim().split('=', 2);
      return [key, value];
    }));
    const t = values.get('t') ?? '';
    const v1 = values.get('v1') ?? '';
    if (!/^\d{10}$/.test(t) || !/^[a-f0-9]{64}$/i.test(v1) || Math.abs(now - Number(t) * 1000) > 300_000) {
      throw new UnauthorizedError('Invalid billing webhook signature.');
    }
    const digest = createHmac('sha256', this.config.webhookSecret).update(t + '.').update(body).digest();
    if (!timingSafeEqual(digest, Buffer.from(v1, 'hex'))) throw new UnauthorizedError('Invalid billing webhook signature.');

    let payload: unknown;
    try {
      payload = JSON.parse(body.toString('utf8'));
    } catch {
      throw new ValidationError([{ path: 'event', message: 'Expected a JSON billing event.' }]);
    }
    const { event } = signedEvent.parse(payload);
    if (!reconciliationEvents.has(event.type)) return null;
    if ((event.type !== 'TRANSFER' || event.environment) && event.environment?.toLowerCase() !== this.config.environment) return null;
    const platform = store.safeParse(event.store?.toLowerCase());
    if (event.type !== 'TRANSFER' || event.store || event.app_id) {
      if (!platform.success || !event.app_id || this.config.apps[platform.data] !== event.app_id) return null;
    }

    const candidates = event.type === 'TRANSFER'
      ? [...(event.transferred_from ?? []), ...(event.transferred_to ?? [])]
      : [event.app_user_id, event.original_app_user_id];
    const accounts = [...new Set(candidates.flatMap(candidate => {
      const parsed = z.uuid().safeParse(candidate);
      return parsed.success ? [parsed.data.toLowerCase()] : [];
    }))];
    return { id: event.id, type: event.type, accounts, hash: createHash('sha256').update(body).digest('hex') };
  }

  async snapshot(accountId: string): Promise<StoreEntry[] | null> {
    const deadline = AbortSignal.timeout(20_000);
    const [purchases, subscriptions] = await Promise.all([
      this.customerItems(accountId, 'purchases', deadline),
      this.customerItems(accountId, 'subscriptions', deadline),
    ]);
    // A 404 can reflect a missing customer or a configuration error. Keep the previous snapshot unrefreshed.
    if (!purchases || !subscriptions) return null;
    const entries = [
      ...purchases.flatMap(item => this.customerEntry(item, 'purchase', accountId)),
      ...subscriptions.flatMap(item => this.customerEntry(item, 'subscription', accountId)),
    ];
    if (new Set(entries.map(entry => [entry.store, entry.kind, entry.recordId].join(':'))).size !== entries.length) {
      throw new Error('RevenueCat repeated a transaction across customer pages.');
    }
    return entries;
  }

  async matchesSku(mapping: RevenueCatMapping, requireActive = false): Promise<boolean> {
    if (this.config.apps[mapping.store] !== mapping.appId) return false;
    let stored = this.productCache.get(mapping.productId);
    if (!stored || stored.expiresAt <= Date.now()) {
      const lookup = this.readProduct(mapping.productId).then(product => {
        const current = this.productCache.get(mapping.productId);
        if (!product && current?.lookup === lookup) current.expiresAt = Date.now() + 60_000;
        return product;
      }).catch((error: unknown) => {
        if (this.productCache.get(mapping.productId)?.lookup === lookup) this.productCache.delete(mapping.productId);
        throw error;
      });
      stored = { expiresAt: Date.now() + 30 * 60_000, lookup };
      if (this.productCache.size >= 2_000) {
        const firstKey = this.productCache.keys().next().value;
        if (firstKey) this.productCache.delete(firstKey);
      }
      this.productCache.set(mapping.productId, stored);
    }
    const product = await stored.lookup;
    if (!product || (requireActive && product.state !== 'active')) return false;
    const expectedIdentifier = mapping.basePlan ? mapping.sku + ':' + mapping.basePlan : mapping.sku;
    return product.id === mapping.productId && product.app_id === mapping.appId
      && product.store_identifier === expectedIdentifier
      && (mapping.recurring ? product.type === 'subscription'
        : product.type === 'non_consumable' || (product.type === 'one_time' && product.one_time?.is_consumable === false));
  }

  private get projectPath() {
    return '/v2/projects/' + encodeURIComponent(this.config.projectId);
  }

  private async readProduct(productId: string) {
    const url = new URL(this.projectPath + '/products/' + encodeURIComponent(productId), apiOrigin);
    const response = await this.get(url, AbortSignal.timeout(5_000));
    if (response.status === 404) return null;
    const parsed = productResponse.safeParse(await response.json());
    if (!parsed.success) throw new Error('RevenueCat returned an invalid product.');
    return parsed.data;
  }

  private async get(url: URL, deadline: AbortSignal): Promise<Response> {
    let response: Response;
    try {
      response = await this.fetcher(url, {
        headers: { authorization: 'Bearer ' + this.config.apiSecret, accept: 'application/json' },
        signal: AbortSignal.any([deadline, AbortSignal.timeout(5_000)]),
        redirect: 'error',
      });
    } catch {
      throw new Error('RevenueCat request failed.');
    }
    if (!response.ok && response.status !== 404) throw new Error('RevenueCat request failed with status ' + response.status);
    return response;
  }

  private async customerItems(accountId: string, collection: 'purchases' | 'subscriptions', deadline: AbortSignal) {
    const path = this.projectPath + '/customers/' + encodeURIComponent(accountId) + '/' + collection;
    const visited = new Set<string>();
    const items: unknown[] = [];
    let url = new URL(path, apiOrigin);
    url.searchParams.set('limit', '100');
    url.searchParams.set('environment', this.config.environment);
    for (let page = 0; page < 10; page += 1) {
      if (visited.has(url.href)) throw new Error('RevenueCat repeated a pagination cursor.');
      visited.add(url.href);
      const response = await this.get(url, deadline);
      if (response.status === 404 && page === 0) return null;
      if (!response.ok) throw new Error('RevenueCat snapshot is incomplete.');
      const result = customerPage.safeParse(await response.json());
      if (!result.success) throw new Error('RevenueCat returned an invalid customer page.');
      items.push(...result.data.items);
      if (!result.data.next_page) return items;

      url = new URL(result.data.next_page, apiOrigin);
      if (url.origin !== apiOrigin || url.pathname !== path || url.username || url.password || url.hash) {
        throw new Error('RevenueCat returned an invalid pagination link.');
      }
      // RevenueCat's next-page URLs can omit the original environment filter.
      url.searchParams.set('environment', this.config.environment);
      url.searchParams.set('limit', '100');
    }
    throw new Error('RevenueCat snapshot exceeded the reconciliation page limit.');
  }

  private customerEntry(item: unknown, kind: StoreEntry['kind'], accountId: string): StoreEntry[] {
    const scope = purchaseScope.safeParse(item);
    if (!scope.success || scope.data.environment !== this.config.environment || !this.config.apps[scope.data.store]) return [];
    const meta = scope.data;
    if (meta.customer_id.toLowerCase() !== accountId || meta.original_customer_id.toLowerCase() !== accountId) return [];

    const common = {
      kind, store: meta.store, environment: meta.environment, productId: meta.product_id,
      customerId: accountId, originalCustomerId: accountId, ownership: meta.ownership,
    };
    if (kind === 'purchase') {
      const parsed = purchaseState.safeParse(item);
      if (!parsed.success) throw new Error('RevenueCat returned an invalid one-time purchase.');
      const purchase = parsed.data;
      return [{
        ...common, recordId: purchase.id, storeTransactionId: purchase.store_purchase_identifier,
        status: purchase.status, accessible: purchase.status === 'owned',
        startsAt: purchase.purchased_at, endsAt: null, autoRenewal: null,
      }];
    }
    const parsed = subscriptionState.safeParse(item);
    if (!parsed.success) throw new Error('RevenueCat returned an invalid subscription.');
    const subscription = parsed.data;
    return [{
      ...common, recordId: subscription.id, storeTransactionId: subscription.store_subscription_identifier,
      status: subscription.status, accessible: subscription.gives_access,
      startsAt: subscription.current_period_starts_at, endsAt: subscription.current_period_ends_at,
      autoRenewal: subscription.auto_renewal_status,
    }];
  }
}

export const configuredRevenueCat =
  env.DIGITAL_REVENUECAT_ENABLED === 'true' && env.REVENUECAT_PROJECT_ID && env.REVENUECAT_API_SECRET && env.REVENUECAT_WEBHOOK_SECRET
    ? new RevenueCatClient({
      projectId: env.REVENUECAT_PROJECT_ID,
      environment: env.REVENUECAT_ENVIRONMENT,
      apiSecret: env.REVENUECAT_API_SECRET,
      webhookSecret: env.REVENUECAT_WEBHOOK_SECRET,
      apps: { app_store: env.REVENUECAT_IOS_APP_ID, play_store: env.REVENUECAT_ANDROID_APP_ID },
      salesEnabled: env.DIGITAL_STORE_SALES_ENABLED === 'true',
    })
    : null;
