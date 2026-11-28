import { closePool, getPool, type DatabaseClient } from '../database/pool.js';
import { logger } from '../core/logger.js';
import { deleteObject, documentBucket } from '../modules/identity/storage.js';

export async function pruneExpiredIdentityData(db: DatabaseClient) {
  const { rows } = await db.query<{ id: string; object_path: string }>(
    `SELECT id,object_path FROM public.verification_documents
     WHERE status <> 'removed' AND retain_until <= now()
     ORDER BY retain_until,id LIMIT 100`
  );
  let removed = 0;
  for (const item of rows) {
    if (!await deleteObject(documentBucket, item.object_path)) continue;
    const update = await db.query(
      `UPDATE public.verification_documents SET status='removed',retain_until=NULL
       WHERE id=$1 AND retain_until<=now() RETURNING id`, [item.id]
    );
    removed += update.rowCount ?? 0;
  }
  await db.query(`UPDATE public.account_privacy_requests SET status='completed',export_payload=NULL
    WHERE kind='export' AND status='ready' AND expires_at<=now()`);
  await db.query("UPDATE public.organization_invitations SET status='expired' WHERE status='pending' AND expires_at<=now()");
  return { removed, failures: rows.length - removed };
}

async function main() {
  const db = getPool();
  if (!db) throw new Error('Configure DATABASE_URL before running identity maintenance.');
  try {
    const result = await pruneExpiredIdentityData(db);
    logger.info(result, 'Identity maintenance completed');
    if (result.failures) process.exitCode = 1;
  } finally { await closePool(); }
}

if (process.argv[1]?.endsWith('identityMaintenance.ts') || process.argv[1]?.endsWith('identityMaintenance.js')) {
  void main().catch(() => { logger.error('Identity maintenance failed'); process.exitCode = 1; });
}
