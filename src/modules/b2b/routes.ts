import { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import type { createAuthenticateMiddleware } from '../../middleware/authenticate.js';
import { id, page, pageSchema, pagination, result, route, routeAuthentication } from '../identity/http.js';
import { marketMutation } from '../marketplace/repository.js';
import { b2bContext, configuration, requisition, revision, unitKind } from './contracts.js';
import { mountSourcing } from './sourcing.js';
import { mountAgreements } from './agreements.js';
import { mountSizeImports } from './sizeImports.js';

const tag = 'Institutional procurement';
const commandOutput = z.object({ id });
const requisitionOutput = commandOutput.extend({ revision, status: z.string(), reference: z.string().optional() });

export function createB2bRouter(authenticate: ReturnType<typeof createAuthenticateMiddleware>, dbOverride?: DatabaseClient | null) {
  const router = Router();
  routeAuthentication.set(router, authenticate());
  route(router, dbOverride, {
    method: 'get', path: '/b2b/dashboard', title: 'Read the verified institutional workspace', tag,
    output: z.object({ id, name: z.string(), configured: z.boolean(), canConfigure: z.boolean(), buyerType: z.string().nullable() }),
  }, ({ db, auth }) => result(db, 'SELECT public.b2b_workspace($1,$2) AS data', b2bContext(auth)));

  for (const [path, action] of [
    ['/b2b/profile', 'profile'], ['/b2b/units', 'unit'], ['/b2b/role-assignments', 'grant'],
    ['/b2b/role-assignments/revoke', 'revoke'], ['/b2b/budgets', 'budget'], ['/b2b/approval-policies', 'policy'],
  ] as const) {
    route(router, dbOverride, {
      method: 'post', path, title: 'Configure institutional ' + action, tag, idempotency: true, sensitive: true,
      body: configuration[action], output: commandOutput,
    }, ({ db, auth, request, body, requestId }) => marketMutation(db, 'SELECT public.b2b_configure($1,$2,$3,$4,$5,$6) AS data',
      [...b2bContext(auth), action, id.parse(request.header('Idempotency-Key')), body, requestId]));
  }

  for (const path of ['/b2b/units', '/b2b/departments'] as const) {
    route(router, dbOverride, {
      method: 'get', path, title: 'List institutional organizational units', tag, output: pageSchema,
      query: pagination.extend({ kind: unitKind.optional() }).strict(),
    }, ({ db, auth, query }) => page(db, 'SELECT * FROM public.b2b_units_page($1,$2,$3,$4,$5)',
      [...b2bContext(auth), path === '/b2b/departments' ? 'department' : query.kind ?? null, query.cursor ?? null], query.limit));
  }

  route(router, dbOverride, { method: 'get', path: '/b2b/budgets', title: 'List permitted budgets', tag, output: pageSchema, query: pagination.strict() },
    ({ db, auth, query }) => page(db, 'SELECT * FROM public.b2b_budget_page($1,$2,$3,$4)', [...b2bContext(auth), query.cursor ?? null], query.limit));
  route(router, dbOverride, {
    method: 'get', path: '/b2b/requisitions', title: 'List permitted requisitions', tag, output: pageSchema, query: pagination.strict(),
  }, ({ db, auth, query }) => page(db, 'SELECT * FROM public.b2b_requisition_list($1,$2,$3,$4)',
    [...b2bContext(auth), query.cursor ?? null], query.limit));
  route(router, dbOverride, {
    method: 'get', path: '/b2b/requisitions/:id', title: 'Read a requisition version and approval steps', tag,
    query: z.strictObject({ revision: z.coerce.number().int().min(1).max(1_000_000).optional() }),
  }, ({ db, auth, params, query }) => result(db, 'SELECT public.b2b_requisition_get($1,$2,$3,$4) AS data',
    [...b2bContext(auth), params.id, query.revision ?? null]));

  route(router, dbOverride, {
    method: 'post', path: '/b2b/requisitions', title: 'Create a purchase requisition draft', tag,
    status: 201, body: requisition, idempotency: true, output: requisitionOutput,
  }, ({ db, auth, request, body, requestId }) => marketMutation(db, 'SELECT public.b2b_requisition_save($1,$2,$3,$4,$5,$6) AS data',
    [...b2bContext(auth), null, id.parse(request.header('Idempotency-Key')), body, requestId]));
  route(router, dbOverride, {
    method: 'patch', path: '/b2b/requisitions/:id', title: 'Save a new requisition revision', tag,
    body: requisition.extend({ revision }), idempotency: true, output: requisitionOutput,
  }, ({ db, auth, request, params, body, requestId }) => marketMutation(db, 'SELECT public.b2b_requisition_save($1,$2,$3,$4,$5,$6) AS data',
    [...b2bContext(auth), params.id, id.parse(request.header('Idempotency-Key')), body, requestId]));

  for (const action of ['submit', 'withdraw'] as const) {
    route(router, dbOverride, {
      method: 'post', path: '/b2b/requisitions/:id/' + action, title: action + ' a requisition', tag,
      body: z.strictObject({ revision }), idempotency: true, output: requisitionOutput,
    }, ({ db, auth, request, params, body, requestId }) => marketMutation(db,
      'SELECT public.b2b_requisition_transition($1,$2,$3,$4,$5,$6,$7) AS data',
      [...b2bContext(auth), params.id, action, id.parse(request.header('Idempotency-Key')), body.revision, requestId]));
  }
  for (const action of ['approve', 'reject', 'request_changes'] as const) {
    route(router, dbOverride, {
      method: 'post', path: '/b2b/approvals/:id/' + action, title: action + ' an assigned approval step', tag,
      body: z.strictObject({ reason: action === 'approve' ? z.string().trim().min(3).max(480).optional() : z.string().trim().min(3).max(480) }),
      idempotency: true, sensitive: true, output: requisitionOutput,
    }, ({ db, auth, request, params, body, requestId }) => marketMutation(db, 'SELECT public.b2b_decide($1,$2,$3,$4,$5,$6,$7) AS data',
      [...b2bContext(auth), params.id, id.parse(request.header('Idempotency-Key')), action, body.reason ?? null, requestId]));
  }
  mountSourcing(router, dbOverride);
  mountAgreements(router, dbOverride);
  mountSizeImports(router, dbOverride);
  return router;
}
