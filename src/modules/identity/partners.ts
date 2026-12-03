import { randomUUID } from 'node:crypto';
import type { Router } from 'express';
import { z } from 'zod';
import { ConflictError, ForbiddenError, ValidationError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { applicationPayloads, applicationStatus, documentKind, partnerType, text } from './contracts.js';
import { id, page, pageSchema, pagination, record, result, route, rows } from './http.js';
import { documentBucket, documentUrl, uploadObject, validateFile } from './storage.js';

const editable = "('draft','changes_requested','reverification_required')";
const projection = 'v.id,v.partner_type,v.organization_id,v.status,v.submitted_at,v.reviewed_at,v.created_at,v.updated_at';
const reviewActions = z.enum(['start_review','approve','reject','request_changes','suspend','require_reverification']);
const reviewBody = z.strictObject({ action: reviewActions, reason: text(1500).optional() })
  .refine((data) => data.action === 'start_review' || Boolean(data.reason), { path: ['reason'], message: 'Enter the review reason.' });
const payloadInput = z.record(z.string(), z.unknown());

export function mountPartnerRoutes(router: Router, db: DatabaseClient | null | undefined) {
  const tag = 'Partner applications';
  route(router, db, { method: 'get', path: '/partner/applications', title: 'List own professional applications', tag, query: pagination, output: pageSchema },
    ({ db, auth, query }) => page(db, `SELECT ${projection},v.submitted_payload->>'name' AS name
      FROM public.verification_requests v WHERE applicant_user_id=$1 AND ($2::uuid IS NULL OR v.id>$2)
      ORDER BY v.id LIMIT $3`, [auth.userId, query.cursor ?? null], query.limit));
  route(router, db, { method: 'post', path: '/partner/applications', title: 'Open or resume a partner draft', tag, status: 201,
    body: z.strictObject({ partner_type: partnerType, organization_id: id.nullish(), creation_key: id, data: payloadInput.default({}) }) },
    async ({ db, auth, body, requestId }) => {
      const scoped = ['tailor_business','boutique','vendor','local_store','institution'].includes(body.partner_type);
      if (scoped !== Boolean(body.organization_id)) throw new ConflictError('Choose a matching organization for this application.');
      return result(db, 'SELECT public.identity_open_application($1,$2,$3,$4,$5,$6) AS data',
        [auth.userId, body.partner_type, body.organization_id ?? null, body.creation_key,
          applicationPayloads[body.partner_type].partial().parse(body.data), requestId]);
    });
  route(router, db, { method: 'get', path: '/partner/applications/:id', title: 'Read own application, documents and status history', tag },
    ({ db, auth, params }) => applicationDetail(db, params.id!, auth.userId));
  route(router, db, { method: 'patch', path: '/partner/applications/:id', title: 'Save editable application fields', tag,
    body: z.strictObject({ data: payloadInput }) }, async ({ db, auth, params, body }) => {
      const application = await record(db, 'SELECT partner_type FROM public.verification_requests WHERE id=$1 AND applicant_user_id=$2', [params.id, auth.userId]);
      const payload = applicationPayloads[partnerType.parse(application.partner_type)].partial().parse(body.data);
      const data = await rows(db, `UPDATE public.verification_requests v SET submitted_payload=v.submitted_payload || $3::jsonb
        WHERE id=$1 AND applicant_user_id=$2 AND status IN ${editable}
        RETURNING ${projection},submitted_payload AS data`, [params.id, auth.userId, payload]);
      if (!data[0]) throw new ConflictError('This application can no longer be edited.', 'INVALID_STATE_TRANSITION');
      return data[0];
    });
  route(router, db, { method: 'post', path: '/partner/applications/:id/submit', title: 'Submit or resubmit an application', tag, sensitive: true },
    async ({ db, auth, params, requestId }) => {
      const app = await record(db, 'SELECT partner_type,submitted_payload FROM public.verification_requests WHERE id=$1 AND applicant_user_id=$2',
        [params.id, auth.userId]);
      const payload = applicationPayloads[partnerType.parse(app.partner_type)].parse(app.submitted_payload);
      return result(db, 'SELECT public.identity_partner_transition($1,$2,\'submit\',NULL,$3,$4) AS data',
        [auth.userId, params.id, payload, requestId]);
    });
  route(router, db, { method: 'post', path: '/partner/applications/:id/withdraw', title: 'Withdraw an editable or pending application', tag },
    ({ db, auth, params, requestId }) => result(db, "SELECT public.identity_partner_transition($1,$2,'withdraw',NULL,NULL,$3) AS data",
      [auth.userId, params.id, requestId]));
  route(router, db, { method: 'post', path: '/partner/applications/:id/documents', title: 'Upload a private partner document', tag, raw: 'document', status: 201,
    query: z.object({ kind: documentKind, replace: id.optional() }) }, async ({ db, auth, params, query, request, requestId }) => {
      const file = validateFile(request, documentBucket);
      if (query.kind === 'portfolio' && !file.contentType.startsWith('image/')) {
        throw new ValidationError([{ path: 'file', message: 'Select a JPEG or PNG portfolio photo.' }]);
      }
      const docId = randomUUID();
      const path = `${auth.userId}/${params.id}/${docId}`;
      await record(db, `SELECT public.identity_begin_document($1,$2,$3,$4,$5,$6,$7,$8) AS id`,
        [auth.userId, params.id, docId, path, query.kind, file.contentType, file.bytes.length, query.replace ?? null])
        .then((row) => { if (!row.id) throw new ConflictError('This application cannot accept that document.'); });
      await uploadObject(documentBucket, path, file);
      return result(db, 'SELECT public.identity_finish_document($1,$2,$3,$4,$5) AS data',
        [auth.userId, params.id, docId, query.replace ?? null, requestId]);
    });
  route(router, db, { method: 'delete', path: '/partner/applications/:id/documents/:documentId', title: 'Remove an editable application document', tag },
    ({ db, auth, params, requestId }) => result(db, 'SELECT public.identity_remove_document($1,$2,$3,$4) AS data',
      [auth.userId, params.id, params.documentId, requestId]));
  for (const reviewer of [false, true]) {
    route(router, db, { method: 'post', path: `${reviewer ? '/admin/partner-applications' : '/partner/applications'}/:id/documents/:documentId/access`,
      title: 'Issue a 60-second document link and record the access', tag: reviewer ? 'Administration' : tag,
      sensitive: true, ...(reviewer ? { permission: 'partners.documents.read' } : {}), output: z.object({ url: z.url(), expiresIn: z.number() }) },
      async ({ db, auth, params, requestId, response }) => {
        const doc = await record(db, `SELECT d.object_path FROM public.verification_documents d JOIN public.verification_requests v ON v.id=d.application_id
          WHERE d.id=$1 AND v.id=$2 AND d.status='available'
            AND ((NOT $4::boolean AND v.applicant_user_id=$3) OR
             ($4 AND v.applicant_user_id<>$3 AND v.status NOT IN ('draft','withdrawn') AND public.admin_has_permission($3,'partners.documents.read')))`,
        [params.documentId, params.id, auth.userId, reviewer]);
        await rows(db, "SELECT public.identity_audit($1,'verification_document.access','verification_document',$2,$3)",
          [auth.userId, params.documentId, requestId]);
        response.set('Cache-Control', 'no-store');
        return documentUrl(doc.object_path as string);
      });
  }

  route(router, db, { method: 'get', path: '/admin/partner-applications', title: 'Read the application review queue', tag: 'Administration',
    permission: 'partners.review', output: pageSchema, query: pagination.extend({ status: applicationStatus.exclude(['draft','withdrawn']).optional() }) },
    ({ db, query }) => page(db, `SELECT ${projection},v.submitted_payload->>'name' AS name
      FROM public.verification_requests v WHERE ($1::uuid IS NULL OR v.id>$1)
      AND (CASE WHEN $2::text IS NULL THEN status IN ('submitted','under_review','resubmitted') ELSE status=$2 END)
      ORDER BY v.id LIMIT $3`, [query.cursor ?? null, query.status ?? null], query.limit));
  route(router, db, { method: 'get', path: '/admin/partner-applications/:id', title: 'Read partner application review details and audit timeline', tag: 'Administration', permission: 'partners.review', sensitive: true },
    ({ db, params }) => applicationDetail(db, params.id!, null));
  route(router, db, { method: 'post', path: '/admin/partner-applications/:id/review', title: 'Record an application review decision', tag: 'Administration',
    permission: 'partners.approve', body: reviewBody, sensitive: true },
    async ({ db, auth, params, body, requestId }) => {
      if (body.action === 'approve') {
        const app = await record(db, 'SELECT partner_type,submitted_payload,applicant_user_id FROM public.verification_requests WHERE id=$1', [params.id]);
        if (app.applicant_user_id === auth.userId) throw new ForbiddenError();
        applicationPayloads[partnerType.parse(app.partner_type)].parse(app.submitted_payload);
      }
      return result(db, 'SELECT public.identity_partner_transition($1,$2,$3,$4,NULL,$5) AS data',
        [auth.userId, params.id, body.action, body.reason ?? null, requestId]);
    });
}

function applicationDetail(db: DatabaseClient, applicationId: string, ownerId: string | null) {
  return record(db, `SELECT ${projection},v.submitted_payload AS data,
    v.review_notes,v.rejection_reason,
    (SELECT COALESCE(jsonb_agg(to_jsonb(h) ORDER BY h.created_at DESC,h.id),'[]') FROM (
      SELECT id,previous_status,next_status,reason,created_at FROM public.partner_application_history WHERE application_id=v.id
      ORDER BY created_at DESC,id LIMIT 100
    ) h) AS history,
    (SELECT COALESCE(jsonb_agg(to_jsonb(d) ORDER BY d.created_at DESC,d.id),'[]') FROM (
      SELECT id,document_kind,file_type,file_size,status,created_at FROM public.verification_documents WHERE application_id=v.id
       AND (status='available' OR ($2::uuid IS NOT NULL AND status='uploading')) ORDER BY created_at DESC,id LIMIT 25
    ) d) AS documents
    FROM public.verification_requests v WHERE v.id=$1 AND (($2::uuid IS NOT NULL AND v.applicant_user_id=$2)
      OR ($2 IS NULL AND v.status NOT IN ('draft','withdrawn')))`, [applicationId, ownerId]);
}
