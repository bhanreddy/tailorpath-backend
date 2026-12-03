import { closePool,getPool,type DatabaseClient } from '../database/pool.js';
import { logger } from '../core/logger.js';
import { catalogBucket,deleteObject } from '../modules/identity/storage.js';

export async function pruneMarketplaceData(db:DatabaseClient) {
  const { rows } = await db.query<{ id:string;storage_path:string }>(`SELECT id,storage_path FROM public.product_media
    WHERE (moderation_status IN ('removed','rejected') OR (moderation_status='uploading' AND created_at<now()-interval '2 hours'))
     AND storage_path=product_id::text||'/'||id::text
    ORDER BY created_at,id LIMIT 100`);
  let removed=0;
  for (const item of rows) {
    if (!await deleteObject(catalogBucket,item.storage_path)) continue;
    if ((await db.query(`DELETE FROM public.product_media WHERE id=$1
      AND (moderation_status IN ('removed','rejected') OR (moderation_status='uploading' AND created_at<now()-interval '2 hours'))`,[item.id])).rowCount) removed++;
  }
  const { rows:[result] } = await db.query<{ count:number }>('SELECT public.market_prune_search_events() AS count');
  return { removed,failed:rows.length-removed,eventsPruned:result?.count ?? 0 };
}

if (process.argv[1]?.endsWith('marketplaceMaintenance.ts') || process.argv[1]?.endsWith('marketplaceMaintenance.js')) {
  const db=getPool();
  if (!db) throw new Error('Configure DATABASE_URL before running marketplace maintenance.');
  try {
    const outcome=await pruneMarketplaceData(db);
    logger.info(outcome,'Marketplace maintenance finished');
    if (outcome.failed) process.exitCode=1;
  } finally { await closePool(); }
}
