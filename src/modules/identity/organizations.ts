import { createHash, randomBytes } from 'node:crypto';
import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { email, memberRole, orgInput, orgPatch } from './contracts.js';
import { id, page, pageSchema, pagination, record, result, route, rows } from './http.js';
import { deleteObject, mediaUrl, uploadImage } from './storage.js';

const memberWrite = z.strictObject({
  member_role: memberRole.optional(),
  permissions_override: z.strictObject({
    'organization.manage': z.boolean().optional(),
    'organization.members.invite': z.boolean().optional(),
    'organization.members.manage': z.boolean().optional(),
    'finance.view': z.boolean().optional(),
    'orders.manage': z.boolean().optional(),
    'marketplace.catalog': z.boolean().optional(),
    'marketplace.inventory': z.boolean().optional(),
    'marketplace.offers': z.boolean().optional(),
  }).optional(),
});
const inviteInput = z.strictObject({ email, target_role: memberRole });
const tokenSchema = z.string().regex(/^[a-f0-9]{64}$/);
const invitationResponse = z.strictObject({ token: tokenSchema }).or(z.strictObject({ invitation_id: id }));
const safeOrg = "to_jsonb(o)-'metadata'-'pan'-'gstin'";

export const workspaceSchema = z.object({
  id: z.string(), type: z.enum(['customer','organization','tailor_studio','vendor','technician','creator','admin']),
  label: z.string(), subtitle: z.string(), organizationId: id.optional(), role: z.string(), fulfillmentOnly: z.boolean().optional(),
});
const workspaceOutput = z.object({ workspaces: z.array(workspaceSchema) });

export function mountOrganizationRoutes(router: Router, db: DatabaseClient | null | undefined) {
  route(router, db, { method: 'get', path: '/auth/permissions', title: 'Read effective permissions', tag: 'Auth',
    output: z.object({ roles: z.array(z.string()), permissions: z.array(z.string()) }) },
    ({ auth }) => ({ roles: auth.roles, permissions: auth.permissions }));
  route(router, db, { method: 'get', path: '/auth/workspaces', title: 'List available workspaces', tag: 'Auth', output: workspaceOutput },
    async ({ db, auth }) => {
      const workspaces: z.infer<typeof workspaceSchema>[] = [
        { id: 'personal', type: 'customer', label: 'Personal', subtitle: 'Customer account', role: 'customer' },
      ];
      for (const org of auth.organizations) {
        workspaces.push({ id: org.organizationId, type: 'organization', label: org.name,
          subtitle: 'Organization', role: org.memberRole, organizationId: org.organizationId });
      }
      const capabilities = await rows<{ organization_id: string; code: string; trade_name: string; member_role: string; fulfillment_only: boolean }>(db, `
        SELECT ur.organization_id,r.code,o.trade_name,m.member_role,false AS fulfillment_only FROM public.user_roles ur
        JOIN public.roles r ON r.id=ur.role_id
        JOIN public.organizations o ON o.id=ur.organization_id AND o.is_active AND o.verification_status='approved'
        JOIN public.organization_members m ON m.organization_id=o.id AND m.user_id=ur.user_id AND m.status='active'
        WHERE ur.user_id=$1 AND ur.is_active AND r.code IN ('tailor_owner','boutique_owner','tailor_staff')
        UNION ALL
        SELECT o.id,'tailor_staff',o.trade_name,m.member_role,false FROM public.organizations o
        JOIN public.organization_members m ON m.organization_id=o.id AND m.user_id=$1 AND m.status='active'
        JOIN public.tailor_businesses b ON b.organization_id=o.id
        WHERE o.is_active AND o.verification_status='approved' AND o.org_type IN ('tailor_business','boutique')
        UNION ALL
        SELECT o.id,'vendor_staff',o.trade_name,m.member_role,
          NOT (v.is_active AND v.verification_status='approved' AND o.verification_status='approved')
        FROM public.vendors v JOIN public.organizations o ON o.id=v.organization_id AND o.is_active
        JOIN public.organization_members m ON m.organization_id=o.id AND m.user_id=$1 AND m.status='active'
        WHERE (v.is_active AND v.verification_status='approved' AND o.verification_status='approved' AND (
          public.identity_org_permission($1,o.id,'marketplace.catalog') OR
          public.identity_org_permission($1,o.id,'marketplace.inventory') OR
          public.identity_org_permission($1,o.id,'marketplace.offers')))
        OR (v.verification_status IN ('approved','suspended','reverification_required')
          AND o.verification_status IN ('approved','suspended','reverification_required')
          AND public.identity_org_permission($1,o.id,'commerce.fulfill'))
        ORDER BY trade_name,organization_id,code`, [auth.userId]);
      for (const capability of capabilities) {
        const type = capability.code.startsWith('vendor') ? 'vendor' : 'tailor_studio';
        const workspaceId = `${type}:${capability.organization_id}`;
        if (workspaces.some((workspace) => workspace.id === workspaceId)) continue;
        workspaces.push({ id: workspaceId, type, label: capability.trade_name,
          subtitle: type === 'vendor' ? (capability.fulfillment_only ? 'Existing orders and returns' : 'Vendor workspace') : 'Tailor Studio',
          fulfillmentOnly: capability.fulfillment_only || undefined, role: capability.member_role,
          organizationId: capability.organization_id });
      }
      if (auth.roles.includes('technician')) workspaces.push({ id: 'technician', type: 'technician', label: 'Technician workspace', subtitle: 'Approved professional', role: 'technician' });
      const creatorRole = auth.roles.includes('creator') ? 'creator' : auth.roles.includes('trainer') ? 'trainer' : null;
      if (creatorRole) workspaces.push({ id: 'creator', type: 'creator', label: 'Creator workspace', subtitle: 'Approved professional', role: creatorRole });
      if ((await rows<{ allowed: boolean }>(db, 'SELECT public.admin_has_workspace($1) AS allowed', [auth.userId]))[0]?.allowed) {
        workspaces.push({ id: 'admin', type: 'admin', label: 'Administration', subtitle: 'Platform operations', role: 'operator' });
      }
      return { workspaces };
    });

  const tag = 'Organizations';
  route(router, db, { method: 'get', path: '/organizations', title: 'List organizations where the caller is a member', tag, query: pagination, output: pageSchema },
    ({ db, auth, query }) => page(db, `SELECT o.id,o.trade_name,o.org_type,o.verification_status,m.member_role
      FROM public.organizations o JOIN public.organization_members m ON o.id=m.organization_id
      WHERE m.user_id=$1 AND m.status='active' AND o.is_active AND ($2::uuid IS NULL OR o.id>$2)
      ORDER BY o.id LIMIT $3`, [auth.userId, query.cursor ?? null], query.limit));
  route(router, db, { method: 'post', path: '/organizations', title: 'Create an organization with an owner', tag, body: orgInput, status: 201 },
    ({ db, auth, body, requestId }) => result(db, `SELECT ${safeOrg} AS data FROM public.identity_create_org($1,$2,$3) o`,
      [auth.userId, body, requestId]));
  route(router, db, { method: 'get', path: '/organizations/invitations', title: 'List unexpired invitations to the caller’s verified email', tag, query: pagination, output: pageSchema },
    ({ db, auth, query }) => page(db, `SELECT i.id,i.organization_id,o.trade_name,i.target_role,i.expires_at
      FROM public.organization_invitations i JOIN public.organizations o ON o.id=i.organization_id AND o.is_active
      JOIN public.profiles p ON p.id=$1 AND lower(p.email)=lower(i.invitee_email)
      WHERE i.status='pending' AND i.expires_at>now() AND ($2::uuid IS NULL OR i.id>$2)
      ORDER BY i.id LIMIT $3`, [auth.userId, query.cursor ?? null], query.limit));
  for (const action of ['accept', 'reject'] as const) {
    route(router, db, { method: 'post', path: `/organizations/invitations/${action}`, title: `${action} an invitation once`, tag, sensitive: true, body: invitationResponse },
      ({ db, auth, body, requestId }) => result(db, 'SELECT public.identity_respond_invite($1,$2,$3,$4,$5) AS data',
        [auth.userId, 'invitation_id' in body ? body.invitation_id : null,
          'token' in body ? createHash('sha256').update(body.token).digest('hex') : null, action === 'accept', requestId]));
  }
  route(router, db, { method: 'get', path: '/organizations/:id', title: 'Read an authorized organization and management capabilities', tag },
    async ({ db, auth, params }) => {
      const org = await result(db, `SELECT ${safeOrg} || jsonb_build_object('member_role',m.member_role,
        'can_manage',public.identity_org_permission($1,o.id,'organization.manage'),
        'can_invite',public.identity_org_permission($1,o.id,'organization.members.invite'),
        'can_manage_members',public.identity_org_permission($1,o.id,'organization.members.manage')) AS data
        FROM public.organizations o JOIN public.organization_members m ON m.organization_id=o.id AND m.user_id=$1 AND m.status='active'
        WHERE o.id=$2 AND o.is_active`, [auth.userId, params.id]) as Record<string, unknown>;
      const { logo_path, ...data } = org;
      return { ...data, logo_url: mediaUrl(logo_path) };
    });
  route(router, db, { method: 'patch', path: '/organizations/:id', title: 'Update an organization if permitted', tag, body: orgPatch },
    ({ db, auth, params, body, requestId }) => organizationAction(db, auth.userId, params.id!, 'edit', null, body, requestId));
  route(router, db, { method: 'post', path: '/organizations/:id/logo', title: 'Upload a new organization logo', tag, raw: 'avatar' },
    async ({ db, auth, request, params, requestId }) => {
      const current = await record(db, `SELECT logo_path FROM public.organizations WHERE id=$2
        AND public.identity_org_permission($1,$2,'organization.manage')`, [auth.userId, params.id]);
      const path = await uploadImage(params.id!, request);
      try {
        await organizationAction(db, auth.userId, params.id!, 'edit', null, { logo_path: path, previous_logo_path: current.logo_path }, requestId);
      } catch (error) {
        await deleteObject('public-profile-media', path);
        throw error;
      }
      return { logo_url: mediaUrl(path) };
    });
  route(router, db, { method: 'get', path: '/organizations/:id/members', title: 'List an authorized organization’s members', tag, query: pagination, output: pageSchema },
    ({ db, auth, params, query }) => page(db, `SELECT m.id,m.member_role,m.status,m.joined_at,m.permissions_override,
      COALESCE(p.display_name,p.full_name) AS name
      FROM public.organization_members m JOIN public.profiles p ON p.id=m.user_id
      WHERE m.organization_id=$2 AND m.status='active' AND public.app_is_org_member($1,$2)
        AND ($3::uuid IS NULL OR m.id>$3) ORDER BY m.id LIMIT $4`, [auth.userId, params.id, query.cursor ?? null], query.limit));
  route(router, db, { method: 'get', path: '/organizations/:id/invitations', title: 'List pending staff invitations as an authorized manager', tag, query: pagination, output: pageSchema },
    ({ db, auth, params, query }) => page(db, `SELECT i.id,i.invitee_email,i.target_role,i.expires_at
      FROM public.organization_invitations i WHERE organization_id=$2 AND status='pending' AND expires_at>now()
        AND public.identity_org_permission($1,$2,'organization.members.invite') AND ($3::uuid IS NULL OR i.id>$3)
      ORDER BY i.id LIMIT $4`, [auth.userId, params.id, query.cursor ?? null], query.limit));
  route(router, db, { method: 'post', path: '/organizations/:id/invitations', title: 'Invite a verified-email recipient to a non-owner role', tag, body: inviteInput, status: 201, sensitive: true },
    async ({ db, auth, params, body, requestId }) => {
      const token = randomBytes(32).toString('hex');
      const invitation = await organizationAction(db, auth.userId, params.id!, 'invite', null,
        { ...body, digest: createHash('sha256').update(token).digest('hex') }, requestId);
      return { invitation, token };
    });
  route(router, db, { method: 'delete', path: '/organizations/:id/invitations/:invitationId', title: 'Revoke a pending invitation', tag },
    ({ db, auth, params, requestId }) => organizationAction(db, auth.userId, params.id!, 'revoke_invite', params.invitationId!, {}, requestId));
  route(router, db, { method: 'patch', path: '/organizations/:id/members/:memberId', title: 'Edit a non-owner membership', tag, body: memberWrite },
    ({ db, auth, params, body, requestId }) => organizationAction(db, auth.userId, params.id!, 'member', params.memberId!, body, requestId));
  route(router, db, { method: 'delete', path: '/organizations/:id/members/:memberId', title: 'Remove a non-owner membership', tag },
    ({ db, auth, params, requestId }) => organizationAction(db, auth.userId, params.id!, 'remove', params.memberId!, {}, requestId));
  route(router, db, { method: 'post', path: '/organizations/:id/ownership-transfer', title: 'Transfer ownership to an active member and require re-verification', tag,
    body: z.strictObject({ member_id: id, confirm: z.literal(true) }), sensitive: true },
    ({ db, auth, params, body, requestId }) => organizationAction(db, auth.userId, params.id!, 'transfer', body.member_id, {}, requestId));
  route(router, db, { method: 'get', path: '/admin/organizations', title: 'List active and suspended organizations', tag: 'Administration',
    query: pagination, output: pageSchema, permission: 'organizations.suspend' },
    ({ db, query }) => page(db, `SELECT id,trade_name,org_type,is_active,verification_status FROM public.organizations
      WHERE ($1::uuid IS NULL OR id>$1) ORDER BY id LIMIT $2`, [query.cursor ?? null], query.limit));
  for (const action of ['suspend', 'reactivate'] as const) {
    route(router, db, { method: 'post', path: `/admin/organizations/:id/${action}`, title: `${action} organization access`, tag: 'Administration',
      permission: 'organizations.suspend', sensitive: true, body: z.strictObject({ reason: z.string().trim().min(3).max(480) }) },
      ({ db, auth, params, body, requestId }) => organizationAction(db, auth.userId, params.id!, action, null, body, requestId));
  }
}

function organizationAction(db: DatabaseClient, userId: string, orgId: string, action: string, target: string | null, body: object, requestId: string) {
  return result(db, 'SELECT public.identity_org_action($1,$2,$3,$4,$5,$6) AS data', [userId, orgId, action, target, body, requestId]);
}
