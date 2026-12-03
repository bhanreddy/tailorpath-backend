import type { DatabaseClient } from '../../database/pool.js';
import type { BackgroundJobRecord } from '../../jobs/queue.js';
import { configuredVideoProvider,providerUid } from '../../integrations/video.js';
import { z } from 'zod';

function provider() {
  if (!configuredVideoProvider) throw new Error('Stream provider is unavailable.');
  return configuredVideoProvider;
}

export async function reconcileVideo(job:BackgroundJobRecord,db:DatabaseClient) {
  const uid=providerUid.parse(job.payload.uid);
  const existing=(await db.query<{pending:boolean}>('SELECT public.video_needs_reconcile($1) AS pending',[uid])).rows[0]?.pending;
  if (!existing) return;
  const details=await provider().inspect(uid);
  const state=(await db.query<{state:string}>('SELECT public.video_reconcile_media($1,$2) AS state',[uid,details])).rows[0]?.state;
  if (state==='waiting') throw new Error('Stream is waiting for upload or processing.');
}
export async function expireVideo(job:BackgroundJobRecord,db:DatabaseClient) {
  const id=z.uuid().parse(job.payload.uploadId);
  const uid=(await db.query<{uid:string|null}>('SELECT public.video_expiring_provider_uid($1) AS uid',[id])).rows[0]?.uid;
  if (uid) await db.query('SELECT public.video_reconcile_media($1,$2)',[uid,await provider().inspect(uid)]);
  await db.query('SELECT public.video_expire_upload($1)',[id]);
}
export async function deleteVideo(job:BackgroundJobRecord,db:DatabaseClient) {
  const uid=providerUid.parse(job.payload.uid);
  await provider().delete(uid);
  await db.query('SELECT public.video_mark_provider_deleted($1)',[uid]);
}
