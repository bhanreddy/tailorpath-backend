import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { text } from '../identity/contracts.js';
import { id, page, pageSchema, pagination, result, route } from '../identity/http.js';
import { marketMutation } from '../marketplace/repository.js';
import { b2bContext } from './contracts.js';

const tag = 'Institutional orders and samples';
const empty = z.strictObject({});
const sampleRevision = z.number().int().min(0).max(1_000_000);
const evidence = {
  submit: z.strictObject({ revision: sampleRevision, physicalReference: z.string().trim().min(3).max(160), notes: text(1200).optional() }),
  inspect: z.strictObject({ revision: sampleRevision }),
  review: z.strictObject({
    revision: sampleRevision, decision: z.enum(['approved', 'rejected', 'changes_requested']),
    observations: z.string().trim().min(3).max(2000),
  }),
};

export function mountAgreements(router: Router, db: DatabaseClient | null | undefined) {
  for (const path of ['/b2b/purchase-orders', '/partner/b2b/purchase-orders'] as const) {
    route(router, db, { method: 'get', path, title: 'List authorized institutional purchase orders', tag, output: pageSchema, query: pagination.strict() },
      ({ auth, db, query }) => page(db, 'SELECT * FROM public.b2b_po_page($1,$2,$3,$4)', [...b2bContext(auth), query.cursor ?? null], query.limit));
    route(router, db, { method: 'get', path: path + '/:id', title: 'Read a purchase order and its pinned sample state', tag },
      ({ auth, db, params }) => result(db, 'SELECT public.b2b_po_get($1,$2,$3) AS data', [...b2bContext(auth), params.id]));
  }
  route(router, db, {
    method: 'post', path: '/b2b/purchase-orders', title: 'Draft one purchase order for an accepted award', tag,
    status: 201, idempotency: true, body: z.strictObject({ awardId: id }),
  }, ({ auth, db, request, body, requestId }) => marketMutation(db, 'SELECT public.b2b_po_create($1,$2,$3,$4,$5) AS data',
    [...b2bContext(auth), body.awardId, id.parse(request.header('Idempotency-Key')), requestId]));
  for (const action of ['submit', 'approve', 'issue', 'acknowledge'] as const) {
    const path = (action === 'acknowledge' ? '/partner/b2b' : '/b2b') + '/purchase-orders/:id/' + action;
    route(router, db, { method: 'post', path, title: action + ' an institutional purchase order', tag, idempotency: true, body: empty },
      ({ auth, db, request, params, requestId }) => marketMutation(db, 'SELECT public.b2b_po_transition($1,$2,$3,$4,$5,$6) AS data',
        [...b2bContext(auth), params.id, action, id.parse(request.header('Idempotency-Key')), requestId]));
  }

  route(router, db, {
    method: 'post', path: '/b2b/samples', title: 'Request a physical sample for one immutable purchase order line', tag,
    status: 201, idempotency: true, body: z.strictObject({
      purchaseOrderId: id, lineNo: z.number().int().min(1).max(100), quantity: z.number().int().min(1).max(100),
      kind: z.enum(['preproduction_garment', 'fabric_swatch', 'color', 'embroidery', 'size_set']),
      dueAt: z.iso.datetime({ offset: true }),
    }),
  }, ({ auth, db, request, body, requestId }) => marketMutation(db, 'SELECT public.b2b_sample_open($1,$2,$3,$4,$5) AS data',
    [...b2bContext(auth), id.parse(request.header('Idempotency-Key')), body, requestId]));
  for (const action of ['submit', 'inspect', 'review'] as const) {
    const path = (action === 'submit' ? '/partner/b2b' : '/b2b') + '/samples/:id/' + action;
    route(router, db, { method: 'post', path, title: action + ' a physical sample revision', tag, idempotency: true, body: evidence[action] },
      ({ auth, db, request, params, body, requestId }) => marketMutation(db, 'SELECT public.b2b_sample_change($1,$2,$3,$4,$5,$6,$7) AS data',
        [...b2bContext(auth), params.id, action, id.parse(request.header('Idempotency-Key')), body, requestId]));
  }
}
