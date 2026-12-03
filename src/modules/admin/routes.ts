import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { adminSession, requireAnyAdminPermission } from '../../middleware/adminAccess.js';
import { id, page, pagination, record, result, route, rows } from '../identity/http.js';

const reason = z.string().trim().min(3).max(480);
const roleChange = z.strictObject({
  targetUserId: id,
  role: z.enum(['support_agent', 'content_moderator', 'finance_operator', 'marketplace_ops',
    'partner_operator', 'commerce_operator', 'service_operator', 'cad_reviewer', 'admin_org_reviewer', 'admin_auditor']),
  organizationId: id.optional(),
  operation: z.enum(['grant', 'revoke']),
  reason,
});
const action = z.enum(['review', 'approve', 'reject', 'request_revision', 'escalate', 'execute']);
const governancePermissions = ['admin.roles.request', 'admin.roles.review', 'admin.roles.execute'] as const;
const roleChangeOutput = z.object({
  id, targetUserId: id, role: z.string(), organizationId: id.nullable(), operation: roleChange.shape.operation,
  reason: z.string(), permissionVersion: z.array(z.string()),
  status: z.enum(['pending_review', 'escalated', 'reviewed', 'approved', 'rejected', 'revision_requested', 'expired', 'stale', 'executed']),
  requestedBy: id, reviewedBy: id.nullable(), approvedBy: id.nullable(), executedBy: id.nullable(),
  createdAt: z.iso.datetime({ offset: true }), expiresAt: z.iso.datetime({ offset: true }),
});
const roleChangePage = z.object({ items: z.array(roleChangeOutput), nextCursor: id.nullable() });

export function mountAdminFoundation(router: Router, dbOverride?: DatabaseClient | null) {
  const tag = 'Administrative access';
  route(router, dbOverride, { method: 'get', path: '/admin/security/session', title: 'Read current administrative session assurance', tag,
    output: z.object({ issuedAt: z.iso.datetime(), expiresAt: z.iso.datetime(), stepUpExpiresAt: z.iso.datetime(),
      permissions: z.array(z.string()) }) },
  async ({ db, auth }) => {
    const [session, permissions] = await Promise.all([
      adminSession(db, auth),
      rows<{ code: string }>(db, `SELECT p.code FROM public.permissions p WHERE
        public.admin_has_permission($1,p.code) ORDER BY p.code`, [auth.userId]),
    ]);
    return { ...session, permissions: permissions.map(({ code }) => code) };
  });
  route(router, dbOverride, { method: 'post', path: '/admin/security/session/revoke', title: 'End privileged access for the current session', tag,
    body: z.strictObject({ reason }), output: z.object({ revoked: z.boolean() }) },
  async ({ db, auth, body, requestId }) => ({
    revoked: await result(db, 'SELECT public.admin_revoke_session($1,$2,$3,$4) AS data',
      [auth.userId, auth.sessionId, body.reason, requestId]),
  }));
  route(router, dbOverride, { method: 'get', path: '/admin/security/organizations/:id', title: 'Read a permission-scoped organization summary', tag },
    ({ db, auth, params }) => record(db, `SELECT id,trade_name AS "tradeName",org_type AS "organizationType",
      verification_status AS "verificationStatus",is_active AS "active"
      FROM public.organizations WHERE id=$2 AND public.admin_has_permission($1,'admin.organization.read',id)`,
    [auth.userId, params.id]));
  route(router, dbOverride, { method: 'get', path: '/admin/security/role-changes', title: 'List role changes visible to the operator', tag,
    query: pagination, output: roleChangePage },
  async ({ db, auth, query }) => {
    await requireAnyAdminPermission(db, auth.userId, governancePermissions);
    const entries = await rows<{ id: string; data: z.infer<typeof roleChangeOutput> }>(
      db, 'SELECT id,data FROM public.admin_list_role_changes($1,$2,$3)',
      [auth.userId, query.cursor ?? null, query.limit + 1],
    );
    return {
      items: entries.slice(0, query.limit).map(({ data }) => data),
      nextCursor: entries.length > query.limit ? entries[query.limit - 1]!.id : null,
    };
  });
  route(router, dbOverride, { method: 'post', path: '/admin/security/role-changes', title: 'Request a role grant or revocation', tag,
    body: roleChange, output: roleChangeOutput, permission: 'admin.roles.request', idempotency: true, status: 201 },
  ({ db, auth, request, body, requestId }) => result(db,
    'SELECT public.admin_request_role_change($1,$2,$3,$4,$5,$6,$7,$8) AS data',
    [auth.userId, body.targetUserId, body.role, body.organizationId ?? null, body.operation, body.reason,
      id.parse(request.header('Idempotency-Key')), requestId]));
  route(router, dbOverride, { method: 'post', path: '/admin/security/role-changes/:id/transition', title: 'Review, decide or execute a role change', tag,
    body: z.strictObject({ action, reason }), output: roleChangeOutput },
  ({ db, auth, params, body, requestId }) => result(db, 'SELECT public.admin_transition_role_change($1,$2,$3,$4,$5) AS data',
    [auth.userId, params.id, body.action, body.reason, requestId]));
  route(router, dbOverride, { method: 'get', path: '/admin/security/audit', title: 'Read administrative access audit events', tag,
    permission: 'admin.audit.read', query: pagination.extend({ entityId: id.optional() }) },
  ({ db, query }) => page(db, `SELECT id,actor_user_id AS "actorUserId",actor_role AS "actorRole",action,entity_type AS "entityType",
    entity_id AS "entityId",request_id AS "requestId",created_at AS "createdAt"
    FROM public.audit_logs WHERE action LIKE 'admin.%'
      AND ($1::uuid IS NULL OR id>$1) AND ($2::uuid IS NULL OR entity_id=$2)
    ORDER BY id LIMIT $3`, [query.cursor ?? null, query.entityId ?? null], query.limit));
}
