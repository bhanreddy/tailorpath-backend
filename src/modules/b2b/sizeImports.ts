import type { Router } from 'express';
import { z } from 'zod';
import { ValidationError, type ValidationDetail } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { id, result, route } from '../identity/http.js';
import { parseCsv } from '../marketplace/imports.js';
import { marketMutation } from '../marketplace/repository.js';
import { b2bContext, requisition, revision } from './contracts.js';

const tag = 'Institutional size distributions';
const columns = ['line_number', 'size', 'quantity'];
const input = z.strictObject({ revision, csv: z.string().min(1).max(160_000) });
const number = z.string().regex(/^[1-9]\d{0,8}$/).transform(Number);
const sizeRow = z.tuple([number, z.string().regex(/^[A-Za-z0-9][\w.-]{0,15}$/), number]);
const version = z.object({
  revision, title: z.string(), purpose: z.string(), category: z.string(), priority: z.string(),
  department_id: id, cost_center_id: id.nullable(), project_id: id.nullable(), target_delivery: z.iso.date(),
  estimatedMinor: z.string(), requirements: requisition.shape.lines,
});

function previewSizes(csv: string, lines: z.output<typeof requisition>['lines']) {
  const records = parseCsv(csv, { columns, maxRows: 3000, rowLabel: 'size rows' });
  const sections = new Map<number, Map<string, number>>();
  const errors: ValidationDetail[] = [];
  for (const [index, raw] of records.entries()) {
    const parsed = sizeRow.safeParse(raw.map(value => value.trim()));
    const path = 'csv.row.' + (index + 2);
    if (!parsed.success) {
      errors.push({ path, message: 'Enter a one-based line number, a size label and a positive whole quantity.' });
      continue;
    }
    const [lineNo, label, count] = parsed.data;
    if (lines[lineNo - 1]?.unit !== 'piece') {
      errors.push({ path, message: 'Choose an existing piece-based line.' });
      continue;
    }
    const sizes = sections.get(lineNo) ?? new Map<string, number>();
    if (sizes.has(label) || sizes.size >= 30) {
      errors.push({ path, message: 'Use distinct sizes with at most 30 sizes per line.' });
      continue;
    }
    sizes.set(label, count);
    sections.set(lineNo, sizes);
  }
  for (const [lineNo, sizes] of sections) {
    const sum = [...sizes.values()].reduce((total, count) => total + count, 0);
    if (sum !== Number(lines[lineNo - 1]?.quantity)) {
      errors.push({ path: 'line.' + lineNo, message: 'Imported sizes must total the existing line quantity.' });
    }
  }
  if (!records.length) errors.push({ path: 'csv', message: 'Add at least one size row.' });
  if (errors.length) throw new ValidationError(errors.slice(0, 50));
  return lines.map((line, index) => {
    const sizes = sections.get(index + 1);
    return sizes ? { ...line, sizes: Object.fromEntries(sizes) } : line;
  });
}

export function mountSizeImports(router: Router, db: DatabaseClient | null | undefined) {
  route(router, db, { method: 'get', path: '/b2b/size-import-template', title: 'Download the aggregate size CSV template', tag, responseType: 'csv' },
    async ({ auth, db, response }) => {
      await result(db, 'SELECT public.b2b_workspace($1,$2) AS data', b2bContext(auth));
      response.type('text/csv').attachment('tailorpath-size-distribution.csv').send(columns.join(',') + '\r\n');
    });
  for (const mode of ['preview', 'apply'] as const) {
    route(router, db, {
      method: 'post', path: '/b2b/requisitions/:id/size-import/' + mode,
      title: mode + ' an aggregate size CSV against an exact requisition revision', tag, idempotency: mode === 'apply', body: input,
    }, async ({ auth, db, params, body, request, requestId }) => {
      const snapshot = z.object({ version }).parse(await result(db, 'SELECT public.b2b_requisition_get($1,$2,$3,$4) AS data',
        [...b2bContext(auth), params.id, body.revision])).version;
      const lines = previewSizes(body.csv, snapshot.requirements);
      if (mode === 'preview') return { revision: snapshot.revision, lines, validation: 'passed' };
      const draft = requisition.extend({ revision }).parse({
        revision: snapshot.revision, title: snapshot.title, purpose: snapshot.purpose, category: snapshot.category,
        priority: snapshot.priority, departmentId: snapshot.department_id,
        costCenterId: snapshot.cost_center_id ?? undefined, projectId: snapshot.project_id ?? undefined,
        targetDelivery: snapshot.target_delivery, estimatedMinor: snapshot.estimatedMinor, lines,
      });
      return marketMutation(db, 'SELECT public.b2b_requisition_save($1,$2,$3,$4,$5,$6) AS data',
        [...b2bContext(auth), params.id, id.parse(request.header('Idempotency-Key')), draft, requestId]);
    });
  }
}
