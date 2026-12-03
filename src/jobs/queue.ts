import type { DatabaseClient } from '../database/pool.js';

export interface BackgroundJobRecord {
  id: string;
  job_type: string;
  payload: Record<string, unknown>;
  attempts: number;
  max_attempts: number;
  locked_by: string;
}

export async function enqueueJob(
  db: DatabaseClient,
  params: {
    jobType: string;
    payload: Record<string, unknown>;
    priority?: number;
    runAfter?: Date;
    maxAttempts?: number;
  }
): Promise<string> {
  const res = await db.query<{ id: string }>(
    `INSERT INTO public.background_jobs (job_type, payload, priority, run_after, max_attempts)
     VALUES ($1, $2::jsonb, $3, $4, $5)
     RETURNING id`,
    [
      params.jobType,
      JSON.stringify(params.payload),
      params.priority ?? 50,
      params.runAfter ?? new Date(),
      params.maxAttempts ?? 5,
    ]
  );
  const row = res.rows[0];
  if (!row) {
    throw new Error('Failed to enqueue background job');
  }
  return row.id;
}

export async function claimNextJob(
  db: DatabaseClient,
  workerId: string,
  staleLeaseMinutes = 10
): Promise<BackgroundJobRecord | null> {
  const res = await db.query<BackgroundJobRecord>(
    `WITH exhausted AS (
       SELECT id FROM public.background_jobs
       WHERE status = 'running' AND locked_at < now() - make_interval(mins => $2) AND attempts >= max_attempts
       ORDER BY locked_at
       LIMIT 50
       FOR UPDATE SKIP LOCKED
     ), dead_letters AS (
       UPDATE public.background_jobs j
       SET status = 'dead_letter', last_error = 'Final worker lease expired before completion.',
           locked_at = NULL, locked_by = NULL
       FROM exhausted WHERE j.id = exhausted.id
     ), next_job AS (
       SELECT id
       FROM public.background_jobs
       WHERE (
         (status IN ('queued', 'retry') AND run_after <= now())
         OR (status = 'running' AND locked_at < now() - make_interval(mins => $2) AND attempts < max_attempts)
       )
       ORDER BY priority DESC, run_after ASC
       LIMIT 1
       FOR UPDATE SKIP LOCKED
     )
     UPDATE public.background_jobs j
     SET status = 'running',
         locked_at = now(),
         locked_by = $1,
         attempts = j.attempts + 1
     FROM next_job
     WHERE j.id = next_job.id
     RETURNING j.id, j.job_type, j.payload, j.attempts, j.max_attempts, j.locked_by`,
    [workerId, staleLeaseMinutes]
  );
  return res.rows[0] ?? null;
}

export async function completeJob(db: DatabaseClient, job: BackgroundJobRecord): Promise<boolean> {
  const result = await db.query(
    `UPDATE public.background_jobs
     SET status = 'completed', completed_at = now(), locked_at = NULL, locked_by = NULL
     WHERE id = $1 AND status = 'running' AND locked_by = $2 AND attempts = $3`,
    [job.id, job.locked_by, job.attempts]
  );
  return result.rowCount === 1;
}

export async function failJob(db: DatabaseClient, job: BackgroundJobRecord, errorMessage: string): Promise<boolean> {
  const isDeadLetter = job.attempts >= job.max_attempts;
  const backoffSeconds = Math.min(3600, Math.pow(2, job.attempts) * 15);
  const result = await db.query(
    `UPDATE public.background_jobs
     SET status = $4,
         last_error = $5,
         run_after = CASE WHEN $4 = 'retry' THEN now() + make_interval(secs => $6) ELSE run_after END,
         locked_at = NULL,
         locked_by = NULL
     WHERE id = $1 AND status = 'running' AND locked_by = $2 AND attempts = $3`,
    [job.id, job.locked_by, job.attempts, isDeadLetter ? 'dead_letter' : 'retry', errorMessage.slice(0, 2000), backoffSeconds]
  );
  return result.rowCount === 1;
}
