import type { DatabaseClient } from '../../database/pool.js';
import type { RevenueCatClient, RevenueCatMapping } from '../../integrations/revenueCat.js';

export async function reconcileDigitalAccount(db: DatabaseClient, provider: RevenueCatClient, accountId: string, requestId: string) {
  const { projectId, environment } = provider.config;
  const request = await db.query<{ observed: string }>(
    'SELECT public.digital_snapshot_request($1,$2,$3) AS observed', [accountId, projectId, environment]
  );
  const observed = request.rows[0]?.observed;
  if (!observed) return false;

  const snapshot = await provider.snapshot(accountId);
  if (!snapshot) return false;

  const ids = [...new Set(snapshot.map(entry => entry.productId))];
  const mappings = await db.query<RevenueCatMapping>(
    'SELECT * FROM public.digital_snapshot_skus($1,$2,$3)', [projectId, environment, ids]
  );
  const apps = new Map<string, string>();
  const deadline = Date.now() + 20_000;
  for (let index = 0; index < mappings.rows.length; index += 4) {
    if (Date.now() >= deadline) throw new Error('Digital product verification exceeded its time budget.');
    await Promise.all(mappings.rows.slice(index, index + 4).map(async mapping => {
      if (await provider.matchesSku(mapping)) apps.set(mapping.productId, mapping.appId);
    }));
  }
  const verified = snapshot.flatMap(entry => {
    const appId = apps.get(entry.productId);
    return appId ? [{ ...entry, appId }] : [];
  });
  const result = await db.query<{ applied: boolean }>(
    'SELECT public.digital_apply_snapshot($1,$2,$3,$4) AS applied', [accountId, observed, JSON.stringify(verified), requestId]
  );
  return result.rows[0]?.applied ?? false;
}
