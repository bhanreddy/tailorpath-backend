import { deleteVideo,expireVideo,reconcileVideo } from '../modules/video/jobs.js';
import { processCadExport, processCadMarker } from '../modules/cad/processing.js';
import { env } from '../config/env.js';
import { publishStudioDocument } from '../modules/studio/documents.js';
import { publishServiceReport } from '../modules/service/reports.js';
import { publishInvoice } from '../modules/commerce/invoices.js';
import { hostname } from 'node:os';
import { logger } from '../core/logger.js';
import { closePool, getPool, type DatabaseClient } from '../database/pool.js';
import { getSupabaseAdminClient } from '../database/supabase.js';
import { deliverAndroidPush } from '../integrations/androidPush.js';
import { z } from 'zod';
import { avatarBucket, deleteObject } from '../modules/identity/storage.js';
import { configuredRazorpay, executeRefund, prepareRazorpayOrder, verifyCheckoutPayment } from '../modules/commerce/payments.js';
import { configuredRevenueCat } from '../integrations/revenueCat.js';
import { reconcileDigitalAccount } from '../modules/digital/reconciliation.js';
import { claimNextJob, completeJob, failJob, type BackgroundJobRecord } from './queue.js';

export type JobHandler = (job: BackgroundJobRecord, db: DatabaseClient) => Promise<void>;

const handlers = new Map<string, JobHandler>();

export function registerJobHandler(jobType: string, handler: JobHandler): void {
  handlers.set(jobType, handler);
}

registerJobHandler('video.reconcile',reconcileVideo);
registerJobHandler('video.expire_upload',expireVideo);
registerJobHandler('video.delete_media',deleteVideo);
registerJobHandler('digital.reconcile', async (job, db) => {
  if (!configuredRevenueCat) throw new Error('Digital billing configuration is unavailable.');
  await reconcileDigitalAccount(db, configuredRevenueCat, z.uuid().parse(job.payload['billingAccountId']), job.id);
});
registerJobHandler('notifications.android_delivery', deliverAndroidPush);
registerJobHandler('cad.marker', (job,db) => processCadMarker(db,z.uuid().parse(job.payload['id'])));
registerJobHandler('cad.export', (job,db) => processCadExport(db,z.uuid().parse(job.payload['id'])));


registerJobHandler('commerce.invoice',async(job,db) => {
  if (env.COMMERCE_INVOICES_ENABLED!=='true') throw new Error('Invoice issuance is disabled.');
  await publishInvoice(db,z.uuid().parse(job.payload['documentId']));
});
registerJobHandler('studio.publish_document',async(job,db) => {
  await publishStudioDocument(db,z.uuid().parse(job.payload['documentId']));
});
registerJobHandler('service.publish_report',async(job,db) => {
  await publishServiceReport(db,z.uuid().parse(job.payload['documentId']));
});
registerJobHandler('service.expire_appointment',async(job,db) => {
  await db.query('SELECT public.service_expire_appointment($1)',[z.uuid().parse(job.payload['appointmentId'])]);
});
registerJobHandler('service.expire_quote_payment',async(job,db) => {
  await db.query('SELECT public.service_expire_quote_payment($1)',[z.uuid().parse(job.payload['quoteId'])]);
});
registerJobHandler('commerce.pickup_expire',async(job,db) => {
  const {vendorOrderId}=z.object({vendorOrderId:z.uuid()}).parse(job.payload);
  await db.query('SELECT public.commerce_expire_pickup($1)',[vendorOrderId]);
});
registerJobHandler('commerce.expire',async(job,db) => {
  await db.query('SELECT public.commerce_expire_checkout($1)',[z.uuid().parse(job.payload['checkoutId'])]);
});
registerJobHandler('commerce.payment_intent',async(job,db) => {
  const provider=configuredRazorpay();
  if (!provider) throw new Error('Razorpay configuration is unavailable.');
  await prepareRazorpayOrder(db,z.uuid().parse(job.payload['paymentId']),provider);
});
registerJobHandler('commerce.payment_webhook',async(job,db) => {
  const { rows }=await db.query<{ state:string }>('SELECT public.commerce_apply_webhook($1) AS state',[z.uuid().parse(job.payload['eventId'])]);
  if (rows[0]?.state==='unlinked') throw new Error('Payment event is awaiting its provider order mapping.');
});
registerJobHandler('commerce.payment_refresh',async(job,db) => {
  const provider=configuredRazorpay();
  if (!provider) throw new Error('Razorpay configuration is unavailable.');
  const id=z.uuid().parse(job.payload['paymentId']);
  const { rows }=await db.query<{ order_ref:string|null }>('SELECT public.commerce_payment_poll_reference($1) AS order_ref',[id]);
  if (rows[0]?.order_ref) await verifyCheckoutPayment(db,provider,rows[0].order_ref);
});

registerJobHandler('commerce.refund',async(job,db) => {
  const provider=configuredRazorpay();
  if (!provider) throw new Error('Razorpay configuration is unavailable.');
  await executeRefund(db,z.uuid().parse(job.payload['refundId']),provider);
});
registerJobHandler('marketplace.offer_import', async (job, db) => {
  await db.query('SELECT public.market_run_import($1)', [z.uuid().parse(job.payload['id'])]);
});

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
  } catch (err) {
    const code = (err as { code?: string } | null)?.code;
    logger.error({ code, jobId: job.id, jobType: job.job_type }, 'Background job failed');
    await failJob(db, job, 'Background job failed. See the worker log for this job ID.');
    return true;
  }
  const completed = await completeJob(db, job);
  if (!completed) logger.warn({ jobId: job.id, jobType: job.job_type }, 'Job lease changed before completion');
  return true;
}

async function startWorkerLoop(): Promise<void> {
  const workerId = `${hostname()}-${process.pid}`;
  let shuttingDown = false;

  const stop = (signal: string) => {
    if (shuttingDown) return;
    logger.info({ signal, workerId }, 'Worker shutting down gracefully');
    shuttingDown = true;
    setTimeout(() => {
      logger.error({ workerId }, 'Worker shutdown timed out');
      process.exit(1);
    }, 30_000).unref();
  };

  process.on('SIGTERM', () => stop('SIGTERM'));
  process.on('SIGINT', () => stop('SIGINT'));

  logger.info({ workerId }, 'TailorPath background worker started');

  let nextCommerceSweep=0;
  while (!shuttingDown) {
    try {
      if (Date.now()>=nextCommerceSweep) {
        nextCommerceSweep=Date.now()+60_000;
        try {
          const maintenanceDb=getPool();
          if (maintenanceDb) {
            await maintenanceDb.query('SELECT public.b2b_expire_approvals()')
              .catch(err => logger.error({ err }, 'Institutional approval expiry sweep failed'));
            await maintenanceDb.query('SELECT public.b2b_expire_rfqs()')
              .catch(err => logger.error({ err }, 'Institutional RFQ deadline sweep failed'));
            if (configuredRevenueCat) {
              const { projectId, environment } = configuredRevenueCat.config;
              await maintenanceDb.query('SELECT public.digital_schedule_reconciliation($1,$2)', [projectId, environment])
                .catch(err => logger.error({ err }, 'Digital reconciliation sweep failed'));
            }
            await maintenanceDb.query('SELECT public.commerce_schedule_reconciliation()');
            await maintenanceDb.query('SELECT public.service_recover_expiry()');
            await maintenanceDb.query('SELECT public.studio_collect_alerts()');
          }
        }
        catch (err) { logger.error({ err },'Scheduled maintenance sweep failed'); }
      }
      if (shuttingDown) break;
      const worked = await runWorkerTick(workerId);
      if (!worked) {
        await new Promise((resolve) => setTimeout(resolve, 2000));
      }
    } catch (err) {
      logger.error({ err, workerId }, 'Worker poll iteration error');
      await new Promise((resolve) => setTimeout(resolve, 5000));
    }
  }
  await closePool();
}

const isDirectExecution = process.argv[1]?.endsWith('worker.ts') || process.argv[1]?.endsWith('worker.js');
if (isDirectExecution) {
  void startWorkerLoop();
}
