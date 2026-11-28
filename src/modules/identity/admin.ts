import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { text } from './contracts.js';
import { page, pageSchema, pagination, record, result, route } from './http.js';

const reason = z.strictObject({ reason: z.string().trim().min(3).max(480) });
const selectPrivacy = 'id,user_id,kind,status,resolution,created_at,updated_at,expires_at';
export function mountAdminRoutes(router: Router, db: DatabaseClient | null | undefined) {
  const tag = 'Administration';
  route(router, db, { method: 'get', path: '/admin/users', title: 'Search user identities by name or verified email', tag,
    permission: 'users.read', query: pagination.extend({ search: text(120).optional() }), output: pageSchema },
    ({ db, query }) => page(db, `SELECT id,full_name,email,account_status,created_at FROM public.profiles
      WHERE ($1::uuid IS NULL OR id>$1) AND ($2::text IS NULL OR strpos(lower(full_name),lower($2))>0
        OR strpos(lower(email),lower($2))>0)
      ORDER BY id LIMIT $3`, [query.cursor ?? null, query.search ?? null], query.limit));
  route(router, db, { method: 'get', path: '/admin/users/:id', title: 'Read a user’s role and audit history', tag, permission: 'users.read' },
    ({ db, params }) => record(db, `SELECT p.id,p.full_name,p.email,p.phone_e164,p.phone_verified,p.account_status,p.created_at,
      (SELECT COALESCE(jsonb_agg(jsonb_build_object('code',r.code,'organization_id',ur.organization_id,'active',ur.is_active,'status',ur.grant_status)),'[]')
        FROM public.user_roles ur JOIN public.roles r ON r.id=ur.role_id WHERE ur.user_id=p.id) AS roles,
      (SELECT COALESCE(jsonb_agg(to_jsonb(l) ORDER BY l.created_at DESC),'[]') FROM (
         SELECT actor_user_id,action,after_state,created_at FROM public.audit_logs WHERE entity_type='profile' AND entity_id=p.id
         ORDER BY created_at DESC LIMIT 50
      ) l) AS audit
      FROM public.profiles p WHERE p.id=$1`, [params.id]));
  for (const action of ['suspend', 'reactivate'] as const) {
    route(router, db, { method: 'post', path: `/admin/users/:id/${action}`, title: `${action} a user account`, tag,
      permission: 'users.suspend', body: reason, sensitive: true },
      ({ db, auth, params, body, requestId }) => result(db, 'SELECT public.identity_user_status($1,$2,$3,$4,$5) AS data',
        [auth.userId, params.id, action === 'suspend', body.reason, requestId]));
  }
  for (const kind of ['deletion','export'] as const) {
    const path = kind === 'deletion' ? '/account/deletion-request' : '/account/data-export-request';
    route(router, db, { method: 'post', path, title: `Open a privacy ${kind} request`, tag: 'Privacy', status: 202, sensitive: true },
      ({ db, auth, requestId }) => result(db, 'SELECT public.identity_open_privacy($1,$2,$3) AS data', [auth.userId, kind, requestId]));
  }
  route(router, db, { method: 'get', path: '/account/privacy-requests', title: 'Read own requests and their processing status', tag: 'Privacy',
    query: pagination, output: pageSchema }, ({ db, auth, query }) => page(db, `SELECT ${selectPrivacy}
     FROM public.account_privacy_requests WHERE user_id=$1 AND ($2::uuid IS NULL OR id>$2) ORDER BY id LIMIT $3`,
    [auth.userId, query.cursor ?? null], query.limit));
  route(router, db, { method: 'get', path: '/account/privacy-requests/:id/export', title: 'Retrieve own time-limited identity export', tag: 'Privacy', sensitive: true },
    ({ db, auth, params }) => result(db, `SELECT export_payload AS data FROM public.account_privacy_requests
      WHERE id=$1 AND user_id=$2 AND status='ready' AND expires_at>now()`, [params.id, auth.userId]));
  route(router, db, { method: 'get', path: '/admin/privacy-requests', title: 'List requests for a privacy operator', tag, permission: 'privacy.process',
    query: pagination.extend({ status: z.enum(['requested','under_review','retention_review','auth_erasure_queued','ready','completed','denied']).optional() }), output: pageSchema },
    ({ db, query }) => page(db, `SELECT ${selectPrivacy} FROM public.account_privacy_requests
      WHERE ($1::uuid IS NULL OR id>$1) AND ($2::text IS NULL OR status=$2) ORDER BY id LIMIT $3`,
    [query.cursor ?? null, query.status ?? null], query.limit));
  route(router, db, { method: 'post', path: '/admin/privacy-requests/:id/process', title: 'Review privacy requests, prepare export, anonymize or queue Auth erasure', tag,
    permission: 'privacy.process', sensitive: true, body: reason.extend({ action: z.enum(['review','deny','prepare','anonymize','finalize']) }) },
    ({ db, auth, params, body, requestId }) => result(db, 'SELECT public.identity_privacy_process($1,$2,$3,$4,$5) AS data',
      [auth.userId, params.id, body.action, body.reason, requestId]));
}
