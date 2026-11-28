import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { id, record, route } from './http.js';

export function mountNotificationDevices(router: Router, database: DatabaseClient | null | undefined) {
  route(router, database, {
    method: 'post', path: '/notifications/devices', title: 'Register this Android installation for push', tag: 'Preferences',
    sensitive: true,
    body: z.strictObject({ installationId: id, token: z.string().min(20).max(4096).regex(/^[A-Za-z0-9_:.~-]+$/) }),
    output: z.object({ registered: z.literal(true) }),
  }, async ({ db, auth, body, requestId }) => {
    await record(db, `WITH stale AS (
      DELETE FROM public.device_tokens WHERE provider='fcm' AND platform='android' AND user_id=$1
        AND ((device_id=$3 AND token<>$2) OR (token=$2 AND NOT is_active)) RETURNING id
    ), saved AS (
      INSERT INTO public.device_tokens(user_id,platform,provider,token,device_id)
      SELECT $1,'android','fcm',$2,$3 FROM (SELECT count(*) FROM stale) removed
      ON CONFLICT (token) WHERE provider='fcm' AND platform='android' AND is_active
      DO UPDATE SET user_id=excluded.user_id,device_id=excluded.device_id,last_seen_at=now()
      RETURNING id
    ) SELECT public.identity_audit($1,'notification_device.register','notification_device',id,$4) FROM saved`,
    [auth.userId, body.token, body.installationId, requestId]);
    return { registered: true };
  });

  route(router, database, {
    method: 'delete', path: '/notifications/devices/:id', title: 'Revoke push for this Android installation', tag: 'Preferences',
    sensitive: true, output: z.object({ revoked: z.boolean() }),
  }, async ({ db, auth, params, requestId }) => {
    const result = await record(db, `WITH revoked AS (
      DELETE FROM public.device_tokens WHERE provider='fcm' AND platform='android' AND user_id=$1 AND device_id=$2 RETURNING id
    ), audit AS (
      SELECT public.identity_audit($1,'notification_device.revoke','notification_device',id,$3) FROM revoked
    ) SELECT count(*)>0 AS revoked FROM audit`, [auth.userId, id.parse(params.id), requestId]);
    return { revoked: result.revoked === true };
  });
}
