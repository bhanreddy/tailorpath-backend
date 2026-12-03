import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { text } from '../identity/contracts.js';
import { id, page, pageSchema, pagination, result, route } from '../identity/http.js';
import { marketMutation } from '../marketplace/repository.js';
import { b2bContext, quantity, revision, sizes } from './contracts.js';

const tag = 'Institutional sourcing';
const dateTime = z.iso.datetime({ offset: true });
const versionQuery = z.strictObject({ version: z.coerce.number().int().min(1).max(1_000_000).optional() });
const lineNo = z.number().int().min(1).max(100);
const allocation = z.strictObject({ lineNo, quantity });
const quoteLine = allocation.extend({ unitMinor: z.string().regex(/^[1-9]\d{0,11}$/), taxBps: z.number().int().min(0).max(10000) });
const uniqueLines = <T extends z.ZodType<{ lineNo: number }>>(schema: T) =>
  z.array(schema).min(1).max(100).refine(lines => new Set(lines.map(line => line.lineNo)).size === lines.length, 'A line may appear only once.');
const quote = z.strictObject({
  rfqVersion: revision, validUntil: dateTime, leadDays: z.number().int().min(1).max(365),
  paymentTerms: text(1000), deviations: text(1200).optional(), lines: uniqueLines(quoteLine),
});

export function mountSourcing(router: Router, db: DatabaseClient | null | undefined) {
  for (const supplier of [false, true]) {
    const prefix = supplier ? '/partner/b2b' : '/b2b';
    route(router, db, {
      method: 'get', path: prefix + (supplier ? '/opportunities' : '/rfqs'), title: 'List authorized RFQs', tag,
      output: pageSchema, query: pagination.strict(),
    }, ({ auth, db, query }) => page(db, 'SELECT * FROM public.b2b_rfq_page($1,$2,$3,$4,$5)',
      [...b2bContext(auth), supplier, query.cursor ?? null], query.limit));
    route(router, db, { method: 'get', path: prefix + '/rfqs/:id', title: 'Read an authorized RFQ version', tag, query: versionQuery },
      ({ auth, db, params, query }) => result(db, 'SELECT public.b2b_rfq_get($1,$2,$3,$4,$5) AS data',
        [...b2bContext(auth), params.id, query.version ?? null, supplier]));
    route(router, db, {
      method: 'get', path: prefix + '/rfqs/:id/awards', title: 'List visible supplier allocations', tag, output: pageSchema, query: pagination.strict(),
    }, ({ auth, db, params, query }) => page(db, 'SELECT * FROM public.b2b_awards_page($1,$2,$3,$4,$5,$6)',
      [...b2bContext(auth), params.id, supplier, query.cursor ?? null], query.limit));
  }

  route(router, db, {
    method: 'post', path: '/b2b/rfqs', title: 'Draft an RFQ against an approved requisition', tag, status: 201, idempotency: true,
    body: z.strictObject({
      requisitionId: id, requisitionRevision: revision, visibility: z.enum(['open', 'restricted', 'direct']),
      supplierIds: z.array(id).max(50).default([]), quoteDeadline: dateTime, commercialTerms: text(1600),
    }),
  }, ({ auth, db, request, body, requestId }) => marketMutation(db, 'SELECT public.b2b_rfq_create($1,$2,$3,$4,$5) AS data',
    [...b2bContext(auth), id.parse(request.header('Idempotency-Key')), body, requestId]));

  const rfqChanges = {
    publish: z.strictObject({ version: revision }),
    amend: z.strictObject({
      version: revision, quoteDeadline: dateTime, reason: text(480),
      specifications: uniqueLines(z.strictObject({ lineNo, specification: text(1200) })).optional(),
    }),
    cancel: z.strictObject({ version: revision, reason: z.string().trim().min(3).max(480) }),
  };
  for (const action of ['publish', 'amend', 'cancel'] as const) {
    route(router, db, {
      method: 'post', path: '/b2b/rfqs/:id/' + action, title: action + ' an RFQ', tag, idempotency: true,
      body: rfqChanges[action],
    }, ({ auth, db, request, body, params, requestId }) => marketMutation(db, 'SELECT public.b2b_rfq_change($1,$2,$3,$4,$5,$6,$7) AS data',
      [...b2bContext(auth), params.id, action, id.parse(request.header('Idempotency-Key')), body, requestId]));
  }

  for (const path of ['/b2b/rfqs/:id/quotations', '/b2b/rfqs/:id/comparison'] as const) {
    route(router, db, {
      method: 'get', path, title: 'Compare confidential current quotations after the deadline', tag,
      output: pageSchema, query: pagination.strict(),
    }, ({ auth, db, params, query }) => page(db, 'SELECT * FROM public.b2b_quote_comparison($1,$2,$3,$4,$5)',
      [...b2bContext(auth), params.id, query.cursor ?? null], query.limit));
  }

  route(router, db, {
    method: 'post', path: '/partner/b2b/rfqs/:id/quotations', title: 'Submit a confidential supplier quotation', tag,
    idempotency: true, status: 201, body: quote,
  }, ({ auth, db, request, body, params, requestId }) => marketMutation(db, 'SELECT public.b2b_quote_submit($1,$2,$3,$4,$5,$6,$7) AS data',
    [...b2bContext(auth), params.id, null, id.parse(request.header('Idempotency-Key')), body, requestId]));
  route(router, db, { method: 'get', path: '/partner/b2b/rfqs/:id/quotations', title: 'Find your quotation for an RFQ', tag },
    ({ auth, db, params }) => result(db, 'SELECT public.b2b_quote_for_rfq($1,$2,$3) AS data', [...b2bContext(auth), params.id]));
  route(router, db, {
    method: 'post', path: '/partner/b2b/quotations/:id/revise', title: 'Submit a new immutable supplier quotation version', tag,
    idempotency: true, body: quote.extend({ quoteVersion: revision }),
  }, ({ auth, db, request, body, params, requestId }) => marketMutation(db, 'SELECT public.b2b_quote_submit($1,$2,$3,$4,$5,$6,$7) AS data',
    [...b2bContext(auth), null, params.id, id.parse(request.header('Idempotency-Key')), body, requestId]));
  route(router, db, { method: 'get', path: '/partner/b2b/quotations/:id', title: 'Read one of your own quotation versions', tag, query: versionQuery },
    ({ auth, db, params, query }) => result(db, 'SELECT public.b2b_quote_read($1,$2,$3,$4) AS data',
      [...b2bContext(auth), params.id, query.version ?? null]));

  route(router, db, {
    method: 'post', path: '/b2b/rfqs/:id/awards', title: 'Allocate an approved RFQ quantity to a supplier', tag,
    idempotency: true, status: 201, sensitive: true,
    body: z.strictObject({
      rfqVersion: revision, quoteId: id, quoteVersion: revision, reason: z.string().trim().min(3).max(480),
      lines: uniqueLines(allocation.extend({ sizes: sizes.optional() })), acceptDeviations: z.boolean().default(false),
    }),
  }, ({ auth, db, request, body, params, requestId }) => marketMutation(db, 'SELECT public.b2b_rfq_award($1,$2,$3,$4,$5,$6) AS data',
    [...b2bContext(auth), params.id, id.parse(request.header('Idempotency-Key')), body, requestId]));

  route(router, db, {
    method: 'get', path: '/b2b/rfqs/:id/threads/:supplierId', title: 'Read a private buyer–supplier clarification thread',
    tag, output: pageSchema, query: pagination.strict(),
  }, ({ auth, db, params, query }) => page(db, 'SELECT * FROM public.b2b_message_list($1,$2,$3,$4,$5,$6)',
    [...b2bContext(auth), params.id, params.supplierId, query.cursor ?? null], query.limit));
  route(router, db, {
    method: 'post', path: '/b2b/rfqs/:id/threads/:supplierId', title: 'Send a private buyer–supplier clarification',
    tag, body: z.strictObject({ message: text(2000) }), idempotency: true,
  }, ({ auth, db, request, body, params, requestId }) => marketMutation(db, 'SELECT public.b2b_message_send($1,$2,$3,$4,$5,$6,$7) AS data',
    [...b2bContext(auth), params.id, params.supplierId, id.parse(request.header('Idempotency-Key')), body.message, requestId]));
}
