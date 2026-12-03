import { z } from 'zod';
import { ForbiddenError } from '../../core/errors.js';
import type { AuthContext } from '../../core/express.d.js';
import { email, pin, text } from '../identity/contracts.js';
import { id } from '../identity/http.js';

export function b2bContext(auth: AuthContext) {
  if (!auth.activeOrganizationId) throw new ForbiddenError('Select an authorized organization workspace.');
  return [auth.userId, auth.activeOrganizationId] as const;
}

export const unitKind = z.enum(['business_unit', 'department', 'branch', 'campus', 'cost_center', 'project', 'delivery_location']);
const category = z.string().regex(/^[a-z][a-z0-9_-]{1,59}$/);
const minor = z.string().regex(/^(0|[1-9]\d{0,14})$/);
const positiveMinor = minor.refine(value => value !== '0');
const approvalRole = z.enum(['authorized_approver', 'finance_manager']);
const role = z.enum(['procurement_manager', 'department_manager', 'finance_manager', 'authorized_approver',
  'quality_inspector', 'receiving_officer', 'auditor']);
const deliveryAddress = z.strictObject({ line1: text(200), line2: text(120).optional(), city: text(), state: text(), pinCode: pin });
export const configuration = {
  profile: z.strictObject({
    buyerType: z.enum(['education', 'corporate', 'healthcare', 'hospitality', 'industrial', 'retail',
      'public_institution', 'nonprofit', 'other']),
    procurementEmail: email,
    financeEmail: email,
    preferences: z.strictObject({ purchaseReferenceRequired: z.boolean().optional() }).default({}),
  }),
  unit: z.strictObject({
    kind: unitKind, code: z.string().regex(/^[A-Z0-9][A-Z0-9_-]{1,31}$/), name: text(), parentId: id.optional(),
    deliveryAddress: deliveryAddress.optional(),
  }).refine(unit => (unit.kind === 'delivery_location') === Boolean(unit.deliveryAddress), {
    path: ['deliveryAddress'], message: 'Supply an address for a delivery location.',
  }),
  grant: z.strictObject({ membershipId: id, departmentId: id.optional(), role, approvalLimitMinor: positiveMinor.optional() })
    .refine(grant => approvalRole.safeParse(grant.role).success === Boolean(grant.approvalLimitMinor), {
      path: ['approvalLimitMinor'], message: 'Approval roles require an explicit spending limit.',
    }),
  revoke: z.strictObject({ assignmentId: id }),
  budget: z.strictObject({ departmentId: id.optional(), startsOn: z.iso.date(), endsBefore: z.iso.date(), limitMinor: positiveMinor })
    .refine(budget => budget.endsBefore > budget.startsOn, { path: ['endsBefore'], message: 'Enter an exclusive end date after the start.' }),
  policy: z.strictObject({
    departmentId: id.optional(), category: category.optional(),
    minimumMinor: minor.default('0'), expiresInDays: z.number().int().min(1).max(90),
    stages: z.array(z.array(approvalRole).min(1).max(2).refine(values => new Set(values).size === values.length)).min(1).max(4),
  }),
};
export const quantity = z.string().regex(/^(0|[1-9]\d{0,8})(?:\.\d{1,3})?$/).refine(value => Number(value) > 0);
export const sizes = z.record(z.string().regex(/^[\w.-]{1,16}$/), z.number().int().positive().max(999_999_999))
  .refine(values => Object.keys(values).length <= 30);
const line = z.strictObject({
  title: text(), quantity, unit: z.enum(['piece', 'm', 'kg', 'roll', 'case']),
  locationId: id, specification: text(1200).optional(), sizes: sizes.optional(),
  requiresSample: z.boolean().default(false),
}).refine(item => {
  if (!item.sizes) return item.unit !== 'piece' || Number.isInteger(Number(item.quantity));
  return item.unit === 'piece' && Object.values(item.sizes).reduce((sum, size) => sum + size, 0) === Number(item.quantity);
}, { path: ['sizes'], message: 'Piece quantities must be whole and size totals must match the line quantity.' });
export const revision = z.number().int().positive().max(1_000_000);
export const requisition = z.strictObject({
  departmentId: id, category, title: text(160), purpose: text(1200), priority: z.enum(['normal', 'high', 'urgent']).default('normal'),
  costCenterId: id.optional(), projectId: id.optional(), targetDelivery: z.iso.date(),
  estimatedMinor: positiveMinor, lines: z.array(line).min(1).max(100),
});
