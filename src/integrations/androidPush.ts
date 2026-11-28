import { applicationDefault, getApps, initializeApp } from 'firebase-admin/app';
import { getMessaging } from 'firebase-admin/messaging';
import { z } from 'zod';
import { env } from '../config/env.js';
import { logger } from '../core/logger.js';
import type { DatabaseClient } from '../database/pool.js';
import type { BackgroundJobRecord } from '../jobs/queue.js';

const delivery = z.object({ notificationId: z.uuid(), deviceId: z.uuid() });
const appName = 'tailorpath-android-push';
const invalidTokens = new Set([
  'messaging/registration-token-not-registered',
  'messaging/invalid-registration-token',
]);
const rejectedMessages = new Set(['messaging/invalid-argument', 'messaging/mismatched-credential']);

export async function deliverAndroidPush(job: BackgroundJobRecord, db: DatabaseClient): Promise<void> {
  const { notificationId, deviceId } = delivery.parse(job.payload);
  const { rows: [target] } = await db.query<{ token: string; user_id: string }>(
    `SELECT d.token,d.user_id FROM public.notifications n
     JOIN public.device_tokens d ON d.user_id=n.user_id AND d.id=$2
     JOIN public.notification_preferences p ON p.user_id=n.user_id
     JOIN public.profiles u ON u.id=n.user_id AND u.account_status='active'
     WHERE n.id=$1 AND n.created_at>now()-interval '24 hours' AND n.read_at IS NULL
       AND d.provider='fcm' AND d.platform='android' AND d.is_active
       AND d.last_seen_at>now()-interval '60 days' AND public.android_push_allowed(n.category,p)`,
    [notificationId, deviceId],
  );
  if (!target) return;

  if (!env.FCM_PROJECT_ID) throw new Error('FCM_PROJECT_ID is required on the push worker.');
  const app = getApps().find((candidate) => candidate.name === appName)
    ?? initializeApp({ credential: applicationDefault(), projectId: env.FCM_PROJECT_ID }, appName);
  let code: string;
  try {
    await getMessaging(app).send({
      token: target.token,
      notification: { title: 'TailorPath', body: 'You have a new update. Open TailorPath to view it.' },
      data: { type: 'tailorpath_notification' },
      android: {
        priority: 'high', ttl: 24 * 60 * 60 * 1000, collapseKey: 'account-updates',
        notification: { channelId: 'account-updates', tag: 'account-updates', visibility: 'private' },
      },
    });
    logger.info({ jobId: job.id }, 'FCM accepted Android notification');
    return;
  } catch (error) {
    code = (error as { code?: string } | null)?.code ?? 'unknown';
    if (invalidTokens.has(code)) {
      await db.query(`UPDATE public.device_tokens SET is_active=false WHERE id=$1 AND user_id=$2 AND token=$3`,
        [deviceId, target.user_id, target.token]);
      return;
    }
    if (rejectedMessages.has(code)) {
      logger.error({ jobId: job.id, code }, 'FCM rejected Android notification');
      return;
    }
  }
  const safeCode = /^messaging\/[a-z-]+$/.test(code) ? code : 'unknown';
  throw new Error(`FCM Android delivery failed (${safeCode}).`);
}
