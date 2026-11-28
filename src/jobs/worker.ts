import { hostname } from 'node:os';
import { logger } from '../core/logger.js';
import { closePool, getPool, type DatabaseClient } from '../database/pool.js';
import { getSupabaseAdminClient } from '../database/supabase.js';
import { deliverAndroidPush } from '../integrations/androidPush.js';
import { z } from 'zod';
import { avatarBucket, deleteObject } from '../modules/identity/storage.js';
import { claimNextJob, completeJob, failJob, type BackgroundJobRecord } from './queue.js';

export type JobHandler = (job: BackgroundJobRecord, db: DatabaseClient) => Promise<void>;

const handlers = new Map<string, JobHandler>();

export function registerJobHandler(jobType: string, handler: JobHandler): void {
  handlers.set(jobType, handler);
}

registerJobHandler('notifications.android_delivery', deliverAndroidPush);

registerJobHandler('inventory.release_expired', async (_job, db) => {
  const res = await db.query<{ release_expired_inventory_reservations: number }>(
    'SELECT public.release_expired_inventory_reservations()'
  );
  const released = res.rows[0]?.release_expired_inventory_reservations ?? 0;
  if (released > 0) {
    logger.info({ released }, 'Released expired inventory reservations');
  }
});

registerJobHandler('identity.media_cleanup', async (job) => {
  const path = z.string().regex(/^[a-f0-9-]{36}\/[a-f0-9-]{36}$/i).parse(job.payload['path']);
  if (!await deleteObject(avatarBucket, path)) throw new Error('Identity media cleanup failed.');
});

registerJobHandler('identity.auth_erasure', async (job, db) => {
  const requestId = z.uuid().parse(job.payload['requestId']);
  const targets = await db.query<{ user_id: string; auth_erased: boolean }>(
    'SELECT * FROM public.identity_auth_erasure_state($1)', [requestId]
  );
  const target = targets.rows[0];
  if (!target) return;
  if (!target.auth_erased) {
    const client = getSupabaseAdminClient();
    if (!client) throw new Error('Auth erasure service is unavailable.');
    const { error } = await client.auth.admin.deleteUser(target.user_id, true);
    if (error) throw new Error('Auth erasure could not be confirmed.');
  }
  const { rows } = await db.query<{ complete: boolean }>(
    'SELECT public.identity_auth_erasure_complete($1) AS complete', [requestId]
  );
  if (!rows[0]?.complete) throw new Error('Auth erasure is awaiting persistence confirmation.');
});

/**
 * Claims and executes one background job with three separate boundaries:
 * 1) Atomic claim commit (releases lock/connection cleanly)
 * 2) Handler execution (never holding the queue transaction open across I/O)
 * 3) Completion or exponential retry/dead-letter recording
 */
export async function runWorkerTick(
  workerId: string,
  dbOverride?: DatabaseClient
): Promise<boolean> {
  const db = dbOverride ?? getPool();
  if (!db) {
    return false;
  }

  const job = await claimNextJob(db, workerId);
  if (!job) {
    return false;
  }

  const handler = handlers.get(job.job_type);
  if (!handler) {
    await failJob(db, job, `No handler registered for job_type: ${job.job_type}`);
    return true;
  }

  try {
    await handler(job, db);
    await completeJob(db, job.id);
  } catch (err) {
    const msg = err instanceof Error ? err.message : 'Unknown worker error';
    logger.error({ err, jobId: job.id, jobType: job.job_type }, 'Background job failed');
    await failJob(db, job, msg);
  }
  return true;
}

async function startWorkerLoop(): Promise<void> {
  const workerId = `${hostname()}-${process.pid}`;
  let shuttingDown = false;

  const stop = async (signal: string) => {
    logger.info({ signal, workerId }, 'Worker shutting down gracefully');
    shuttingDown = true;
    await closePool();
    process.exit(0);
  };

  process.on('SIGTERM', () => void stop('SIGTERM'));
  process.on('SIGINT', () => void stop('SIGINT'));

  logger.info({ workerId }, 'TailorPath background worker started');

  while (!shuttingDown) {
    try {
      const worked = await runWorkerTick(workerId);
      if (!worked) {
        await new Promise((resolve) => setTimeout(resolve, 2000));
      }
    } catch (err) {
      logger.error({ err, workerId }, 'Worker poll iteration error');
      await new Promise((resolve) => setTimeout(resolve, 5000));
    }
  }
}

const isDirectExecution = process.argv[1]?.endsWith('worker.ts') || process.argv[1]?.endsWith('worker.js');
if (isDirectExecution) {
  void startWorkerLoop();
}
