import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { recordOutboxEvent } from '../../src/events/outbox.js';
import { claimNextJob, completeJob, enqueueJob, failJob } from '../../src/jobs/queue.js';
import { registerJobHandler, runWorkerTick } from '../../src/jobs/worker.js';
import { createTestDatabase, type TestPostgresContext } from '../helpers/pgliteDb.js';

describe('Durable Background Jobs & Transactional Outbox', () => {
  let ctx: TestPostgresContext;

  beforeAll(async () => {
    ctx = await createTestDatabase();
  });

  afterAll(async () => {
    await ctx?.pg.close();
  });

  it('enqueues, claims, retries with backoff, and completes PostgreSQL background jobs', async () => {
    const jobId = await enqueueJob(ctx.db, {
      jobType: 'cad.export_pdf',
      payload: { projectId: '11111111-1111-4111-8111-111111111111' },
      maxAttempts: 2,
    });
    expect(jobId).toBeTruthy();

    const claimed = await claimNextJob(ctx.db, 'worker-test-1');
    expect(claimed?.id).toBe(jobId);
    expect(claimed?.attempts).toBe(1);

    await failJob(ctx.db, claimed!, 'Simulated transient PDF error');
    const afterFail = await ctx.db.query<{ status: string }>('SELECT status FROM public.background_jobs WHERE id = $1', [jobId]);
    expect(afterFail.rows[0]?.status).toBe('retry');

    await ctx.db.query('UPDATE public.background_jobs SET run_after=now() WHERE id=$1', [jobId]);
    const retried = await claimNextJob(ctx.db, 'worker-test-2');
    expect(retried).toMatchObject({ id: jobId, attempts: 2 });
    expect(await completeJob(ctx.db, retried!)).toBe(true);
    const afterDone = await ctx.db.query<{ status: string }>('SELECT status FROM public.background_jobs WHERE id = $1', [jobId]);
    expect(afterDone.rows[0]?.status).toBe('completed');
  });

  it('leaves a reclaimed job under its new lease and dead-letters a lost final attempt', async () => {
    const jobId = await enqueueJob(ctx.db, { jobType: 'test.lease', payload: {}, maxAttempts: 2 });
    const first = (await claimNextJob(ctx.db, 'worker-restarted'))!;
    const expire = () => ctx.db.query("UPDATE public.background_jobs SET locked_at=now()-interval '11 minutes' WHERE id=$1", [jobId]);
    await expire();
    const second = await claimNextJob(ctx.db, 'worker-restarted');
    expect(second).toMatchObject({ id: jobId, attempts: 2 });
    expect(await completeJob(ctx.db, first)).toBe(false);
    expect(await failJob(ctx.db, first, 'Expired worker')).toBe(false);

    await expire();
    expect(await claimNextJob(ctx.db, 'worker-next')).toBeNull();
    const { rows } = await ctx.db.query('SELECT status,attempts,locked_by FROM public.background_jobs WHERE id=$1', [jobId]);
    expect(rows).toEqual([{ status: 'dead_letter', attempts: 2, locked_by: null }]);
    expect(await completeJob(ctx.db, second!)).toBe(false);
  });

  it('executes registered handlers cleanly via runWorkerTick outside the claim transaction', async () => {
    let handledProjectId: unknown = null;
    registerJobHandler('test.audit_ping', async (job) => {
      handledProjectId = job.payload['projectId'];
    });
    const jobId = await enqueueJob(ctx.db, {
      jobType: 'test.audit_ping',
      payload: { projectId: 'audit-999' },
      priority: 99,
    });
    const ran = await runWorkerTick('worker-audit-1', ctx.db);
    expect(ran).toBe(true);
    expect(handledProjectId).toBe('audit-999');

    const row = await ctx.db.query<{ status: string }>('SELECT status FROM public.background_jobs WHERE id = $1', [jobId]);
    expect(row.rows[0]?.status).toBe('completed');
  });

  it('records outbox domain events inside PostgreSQL', async () => {
    const eventId = await recordOutboxEvent(ctx.db, {
      aggregateType: 'service_booking',
      aggregateId: '22222222-2222-4222-8222-222222222222',
      eventType: 'booking.confirmed',
      payload: { pinCode: '560001' },
    });
    expect(eventId).toBeTruthy();
  });
});
