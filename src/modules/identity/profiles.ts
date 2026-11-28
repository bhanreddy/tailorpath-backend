import type { Router } from 'express';
import { z } from 'zod';
import { ConflictError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { addressInput, addressOutput, interests, languages, preferencesPatch, profileOutput, profilePatch, text } from './contracts.js';
import { entity, id, page, pagination, record, result, route } from './http.js';
import { deleteObject, uploadImage, mediaUrl } from './storage.js';

const profileQuery = `
 SELECT p.id,p.full_name,p.display_name,p.email,p.phone_e164,p.phone_verified,p.avatar_path,
  p.preferred_language,p.account_status,p.onboarding_completed,p.created_at,up.currency,
  (SELECT id FROM public.addresses a WHERE a.user_id=p.id AND a.deleted_at IS NULL AND a.is_default) default_delivery_address_id,
  (SELECT id FROM public.addresses a WHERE a.user_id=p.id AND a.deleted_at IS NULL AND a.is_service_default) default_service_address_id
 FROM public.profiles p JOIN public.user_preferences up ON up.user_id=p.id WHERE p.id=$1`;
const policyVersion = '2026-11-phase02';
const addressProjection = "(to_jsonb(a)-'user_id'-'organization_id'-'deleted_at')";
const consent = z.strictObject({
  terms: z.literal(true), privacy: z.literal(true), version: z.literal(policyVersion),
});

async function getProfile(db: DatabaseClient, userId: string) {
  const { avatar_path, ...profile } = await record(db, profileQuery, [userId]);
  return { ...profile, avatar_url: mediaUrl(avatar_path) };
}

export function mountProfileRoutes(router: Router, db: DatabaseClient | null | undefined) {
  const tag = 'Profile';
  route(router, db, { method: 'get', path: '/profile', title: 'Read own profile', tag, permission: 'profile.read', output: profileOutput },
    ({ db, auth }) => getProfile(db, auth.userId));
  route(router, db, { method: 'patch', path: '/profile', title: 'Change editable profile fields', tag, permission: 'profile.update', body: profilePatch, output: profileOutput },
    async ({ db, auth, body }) => {
      await record(db, `UPDATE public.profiles SET full_name=COALESCE($2::jsonb->>'full_name',full_name),
        display_name=CASE WHEN $2::jsonb?'display_name' THEN $2::jsonb->>'display_name' ELSE display_name END,
        preferred_language=COALESCE($2::jsonb->>'preferred_language',preferred_language)
        WHERE id=$1 AND account_status='active' RETURNING id`, [auth.userId, body]);
      return getProfile(db, auth.userId);
    });
  route(router, db, { method: 'post', path: '/profile/onboarding/complete', title: 'Complete onboarding and record accepted policy versions', tag,
    permission: 'profile.update', output: profileOutput, body: z.strictObject({
      full_name: text(), preferred_language: languages, interests: z.array(interests).max(7).default([]), consent,
    }) }, async ({ db, auth, body, requestId }) => {
      await record(db, `WITH existing AS MATERIALIZED (SELECT id,onboarding_completed FROM public.profiles
          WHERE id=$1 AND account_status='active' FOR UPDATE),
        changed AS (UPDATE public.profiles p SET full_name=$2,preferred_language=$3,onboarding_completed=true
          FROM existing e WHERE p.id=e.id AND NOT e.onboarding_completed RETURNING p.id),
        pref AS (UPDATE public.user_preferences SET interests=$4::text[] WHERE user_id IN (SELECT id FROM changed)),
        accepted AS (INSERT INTO public.consent_records(user_id,consent_type,policy_version,granted,source)
          SELECT c.id,kind,$5,true,'application' FROM changed c CROSS JOIN (VALUES ('terms_of_service'),('privacy_policy')) AS policies(kind)
          WHERE NOT EXISTS (SELECT 1 FROM public.consent_records old WHERE old.user_id=c.id
           AND old.policy_version=$5 AND old.consent_type=kind AND old.granted)),
        audit AS (SELECT public.identity_audit(id,'profile.onboarding_complete','profile',id,$6) FROM changed)
        SELECT id,(SELECT count(*) FROM audit) FROM existing`,
      [auth.userId, body.full_name, body.preferred_language, [...new Set(body.interests)], body.consent.version, requestId]);
      return getProfile(db, auth.userId);
    });
  route(router, db, { method: 'post', path: '/profile/avatar', title: 'Upload and replace own profile photo', tag, raw: 'avatar', permission: 'profile.update', output: profileOutput },
    async ({ db, auth, request, requestId }) => {
      const current = await getAvatar(db, auth.userId);
      const path = await uploadImage(auth.userId, request);
      try {
        await record(db, `WITH changed AS (UPDATE public.profiles SET avatar_path=$2,avatar_url=NULL
          WHERE id=$1 AND account_status='active' AND avatar_path IS NOT DISTINCT FROM $3 RETURNING id),
          cleanup AS (INSERT INTO public.background_jobs(job_type,payload)
            SELECT 'identity.media_cleanup',jsonb_build_object('path',$3::text) FROM changed WHERE $3::text IS NOT NULL)
          SELECT id,public.identity_audit(id,'avatar.changed','profile',id,$4) FROM changed`,
        [auth.userId, path, current, requestId]);
      } catch (error) {
        await deleteObject('public-profile-media', path);
        throw error;
      }
      return getProfile(db, auth.userId);
    });
  route(router, db, { method: 'delete', path: '/profile/avatar', title: 'Remove own profile photo', tag, permission: 'profile.update', output: profileOutput },
    async ({ db, auth, requestId }) => {
      const previous = await getAvatar(db, auth.userId);
      await record(db, `WITH changed AS (UPDATE public.profiles SET avatar_path=NULL,avatar_url=NULL
        WHERE id=$1 AND avatar_path IS NOT DISTINCT FROM $2 RETURNING id),
        cleanup AS (INSERT INTO public.background_jobs(job_type,payload)
          SELECT 'identity.media_cleanup',jsonb_build_object('path',$2::text) FROM changed WHERE $2::text IS NOT NULL)
        SELECT id,public.identity_audit(id,'avatar.removed','profile',id,$3) FROM changed`, [auth.userId, previous, requestId]);
      return getProfile(db, auth.userId);
    });
  route(router, db, { method: 'get', path: '/identity/policies', title: 'Read onboarding policy version', tag, output: z.object({ version: z.string() }) },
    () => ({ version: policyVersion }));

  route(router, db, { method: 'get', path: '/preferences', title: 'Read own preferences', tag: 'Preferences' }, ({ db, auth }) =>
    record(db, `SELECT p.theme_preference,p.measurement_unit,p.currency,p.interests,p.reduced_motion_override,
       to_jsonb(n)-'user_id'-'updated_at' AS notifications
       FROM public.user_preferences p JOIN public.notification_preferences n USING(user_id) WHERE p.user_id=$1`, [auth.userId]));
  route(router, db, { method: 'patch', path: '/preferences', title: 'Update own preferences', tag: 'Preferences', body: preferencesPatch },
    ({ db, auth, body }) => result(db, `WITH pref AS (UPDATE public.user_preferences p SET
      theme_preference=COALESCE($2::jsonb->>'theme_preference',theme_preference),
      measurement_unit=COALESCE($2::jsonb->>'measurement_unit',measurement_unit),
      currency=COALESCE($2::jsonb->>'currency',currency),
      interests=CASE WHEN $2::jsonb?'interests' THEN ARRAY(SELECT jsonb_array_elements_text($2::jsonb->'interests')) ELSE interests END,
      reduced_motion_override=CASE WHEN $2::jsonb?'reduced_motion_override' THEN ($2::jsonb->>'reduced_motion_override')::boolean ELSE reduced_motion_override END
      WHERE user_id=$1 RETURNING to_jsonb(p)-'user_id'-'updated_at'-'default_city'-'default_pin_code' AS data
    ), n AS (UPDATE public.notification_preferences n SET
      push_enabled=COALESCE(($2::jsonb->'notifications'->>'push_enabled')::boolean,push_enabled),
      email_enabled=COALESCE(($2::jsonb->'notifications'->>'email_enabled')::boolean,email_enabled),
      whatsapp_enabled=COALESCE(($2::jsonb->'notifications'->>'whatsapp_enabled')::boolean,whatsapp_enabled),
      order_updates=COALESCE(($2::jsonb->'notifications'->>'order_updates')::boolean,order_updates),
      booking_updates=COALESCE(($2::jsonb->'notifications'->>'booking_updates')::boolean,booking_updates),
      studio_reminders=COALESCE(($2::jsonb->'notifications'->>'studio_reminders')::boolean,studio_reminders),
      promotions=COALESCE(($2::jsonb->'notifications'->>'promotions')::boolean,promotions)
      WHERE user_id=$1 RETURNING to_jsonb(n)-'user_id'-'updated_at' AS data
    ) SELECT pref.data || jsonb_build_object('notifications',n.data) AS data FROM pref CROSS JOIN n`, [auth.userId, body]));

  const addressTag = 'Addresses';
  const addressList = z.object({ items: z.array(addressOutput), nextCursor: id.nullable() });
  route(router, db, { method: 'get', path: '/addresses', title: 'List own saved addresses', tag: addressTag, query: pagination, output: addressList },
    ({ db, auth, query }) => page(db, `SELECT id,label,recipient_name,phone_e164,line1,line2,locality,landmark,city,district,state,
      pin_code,country_code,latitude::float8,longitude::float8,is_default,is_service_default,created_at,updated_at
      FROM public.addresses WHERE user_id=$1 AND deleted_at IS NULL AND ($2::uuid IS NULL OR id>$2)
      ORDER BY id LIMIT $3`, [auth.userId, query.cursor ?? null], query.limit));
  route(router, db, { method: 'get', path: '/addresses/:id', title: 'Read an owned address', tag: addressTag, output: addressOutput },
    ({ db, auth, params }) => result(db, `SELECT ${addressProjection} AS data FROM public.addresses a
      WHERE id=$2 AND user_id=$1 AND deleted_at IS NULL`, [auth.userId, params.id]));
  route(router, db, { method: 'post', path: '/addresses', title: 'Save an address', tag: addressTag, body: addressInput, output: addressOutput, status: 201 },
    ({ db, auth, body }) => result(db, `INSERT INTO public.addresses AS a
      (user_id,label,recipient_name,phone_e164,line1,line2,locality,landmark,city,district,state,pin_code,country_code,latitude,longitude)
      SELECT $1,label,recipient_name,phone_e164,line1,line2,locality,landmark,city,district,state,pin_code,'IN',latitude,longitude
      FROM jsonb_populate_record(NULL::public.addresses,$2)
      RETURNING ${addressProjection} AS data`, [auth.userId, body]));
  route(router, db, { method: 'patch', path: '/addresses/:id', title: 'Edit all fields of an owned address', tag: addressTag, body: addressInput, output: addressOutput },
    ({ db, auth, body, params }) => result(db, `UPDATE public.addresses a SET
      (label,recipient_name,phone_e164,line1,line2,locality,landmark,city,district,state,pin_code,latitude,longitude)=
      (b.label,b.recipient_name,b.phone_e164,b.line1,b.line2,b.locality,b.landmark,b.city,b.district,b.state,b.pin_code,b.latitude,b.longitude)
      FROM jsonb_populate_record(NULL::public.addresses,$3) b WHERE a.user_id=$1 AND a.id=$2 AND a.deleted_at IS NULL
      RETURNING ${addressProjection} AS data`, [auth.userId, params.id, body]));
  route(router, db, { method: 'delete', path: '/addresses/:id', title: 'Remove an owned address without changing order snapshots', tag: addressTag },
    ({ db, auth, params }) => record(db, `UPDATE public.addresses SET deleted_at=now(),is_default=false,is_service_default=false
      WHERE user_id=$1 AND id=$2 AND deleted_at IS NULL RETURNING id`, [auth.userId, params.id]));
  route(router, db, { method: 'patch', path: '/addresses/:id/default', title: 'Set delivery, service, or both address defaults', tag: addressTag,
    body: z.strictObject({ use: z.enum(['delivery','service','both']) }), output: addressOutput }, ({ db, auth, params, body }) =>
    result(db, `SELECT ${addressProjection} AS data FROM public.identity_address_default($1,$2,$3,$4) a WHERE a.id IS NOT NULL`,
      [auth.userId, params.id, body.use !== 'service', body.use !== 'delivery']));

  route(router, db, { method: 'get', path: '/notifications', title: 'Read own partner and account notifications', tag: 'Preferences',
    query: pagination, output: z.object({ items: z.array(entity), nextCursor: id.nullable() }) },
    ({ db, auth, query }) => page(db, `SELECT id,title,body,category,deep_link,created_at,read_at FROM public.notifications
      WHERE user_id=$1 AND ($2::uuid IS NULL OR id>$2) ORDER BY id LIMIT $3`, [auth.userId, query.cursor ?? null], query.limit));
}

async function getAvatar(db: DatabaseClient, userId: string) {
  const { avatar_path } = await record(db, 'SELECT avatar_path FROM public.profiles WHERE id=$1 AND account_status=\'active\'', [userId]);
  if (avatar_path !== null && typeof avatar_path !== 'string') throw new ConflictError('Profile photo changed. Reload the profile.');
  return avatar_path;
}
