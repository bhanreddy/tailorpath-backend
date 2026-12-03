import { randomUUID } from 'node:crypto';
import type { Router } from 'express';
import { z } from 'zod';
import { ServiceUnavailableError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { id,page,pageSchema,pagination,record,result,route,rows } from '../identity/http.js';
import { bucketClient,catalogBucket,deleteObject,invoiceBucket,uploadObject,validateFile } from '../identity/storage.js';
import { marketMutation } from '../marketplace/repository.js';

export function mountTailoringOperations(router:Router,dbOverride?:DatabaseClient|null) {
  const tag='Tailoring marketplace';
  const attachments='/tailoring/requests/:id/attachments';
  route(router,dbOverride,{method:'post',path:attachments,title:'Attach a private design reference to a draft',tag,raw:'avatar',status:201},
    async ({db,auth,params,request,requestId}) => {
      await record(db,`SELECT id FROM public.tailoring_requests
        WHERE id=$1 AND customer_id=$2 AND status='draft' AND marketplace_version IS NOT NULL`,[params.id,auth.userId]);
      const media=randomUUID();
      const object='tailoring-request/'+params.id+'/'+media;
      await uploadObject(catalogBucket,object,validateFile(request,catalogBucket));
      try {
        return await marketMutation(db,'SELECT public.market_attach_tailoring_reference($1,$2,$3,$4) AS data',
          [auth.userId,params.id,media,requestId]);
      } catch (error) {
        const stored=await rows(db,'SELECT id FROM public.tailoring_request_attachments WHERE id=$1',[media]).catch(()=>null);
        if (stored && !stored.length) await deleteObject(catalogBucket,object);
        throw error;
      }
    });
  route(router,dbOverride,{method:'get',path:attachments,title:'List references shared with your account or Studio',tag,query:pagination,output:pageSchema},
    async ({db,auth,params,query}) => {
      await record(db,'SELECT $3::uuid AS id WHERE public.market_tailoring_reference_access($1,$2,$3)',
        [auth.userId,auth.activeOrganizationId,params.id]);
      return page(db,`SELECT id,created_at AS "createdAt" FROM public.tailoring_request_attachments
        WHERE request_id=$1 AND ($2::uuid IS NULL OR id>$2) ORDER BY id LIMIT $3`,[params.id,query.cursor ?? null],query.limit);
    });
  route(router,dbOverride,{method:'get',path:attachments+'/:mediaId',title:'Resolve an authorized private reference image',tag,sensitive:true},
    async ({db,auth,params}) => {
      const item=await record(db,`SELECT object_path FROM public.tailoring_request_attachments
        WHERE id=$3 AND request_id=$4 AND public.market_tailoring_reference_access($1,$2,$4)`,
      [auth.userId,auth.activeOrganizationId,params.mediaId,params.id]);
      const {data,error}=await bucketClient(catalogBucket).createSignedUrl(z.string().parse(item.object_path),60);
      if (error || !data) throw new ServiceUnavailableError('Design reference preview is unavailable.');
      return {url:data.signedUrl,expiresIn:60};
    });

  const documents='/tailoring/bookings/:id/documents';
  const customerDocumentScope=`FROM public.studio_documents d JOIN public.tailoring_requests r ON r.converted_tailoring_order_id=d.order_id
    WHERE r.customer_id=$1 AND r.marketplace_version IS NOT NULL AND d.order_id=$2 AND d.status='ready'
     AND NOT EXISTS(SELECT 1 FROM public.studio_receipts payment WHERE d.kind='payment_receipt' AND payment.order_id=d.order_id
        AND payment.id::text=d.document_key AND payment.reversed_at IS NOT NULL)`;
  route(router,dbOverride,{method:'get',path:documents,title:'List issued documents for your garment booking',tag,query:pagination,output:pageSchema},
    ({db,auth,params,query}) => page(db,`SELECT d.id,d.number,d.kind,d.created_at AS "createdAt" ${customerDocumentScope}
       AND ($3::uuid IS NULL OR d.id>$3) ORDER BY d.id LIMIT $4`,[auth.userId,params.id,query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'get',path:documents+'/:documentId/download',title:'Get an authorized garment document link',tag,sensitive:true},
    async ({db,auth,params}) => {
      const document=await record(db,`SELECT d.storage_path ${customerDocumentScope} AND d.id=$3`,
        [auth.userId,params.id,params.documentId]);
      const {data,error}=await bucketClient(invoiceBucket).createSignedUrl(z.string().parse(document.storage_path),60);
      if (error || !data) throw new ServiceUnavailableError('Garment document storage is unavailable.');
      return {url:data.signedUrl,expiresIn:60};
    });
  const measurements='/tailoring/bookings/:id/garments/:garmentId/measurements';
  route(router,dbOverride,{method:'get',path:measurements,title:'Read a garment-specific measurement grant',tag,sensitive:true},
    ({db,auth,params}) => result(db,'SELECT public.market_measurement_view($1,$2,$3,$4) AS data',
      [auth.userId,auth.activeOrganizationId,params.id,params.garmentId]));
  route(router,dbOverride,{method:'patch',path:measurements,title:'Share or revoke a selected garment’s measurements',tag,sensitive:true,
    body:z.discriminatedUnion('action',[
      z.strictObject({action:z.literal('revoke'),revision:z.number().int().positive()}),
      z.strictObject({action:z.literal('share'),revision:z.number().int().nonnegative(),templateId:id,unit:z.enum(['in','cm','mm']),
        values:z.record(z.string().regex(/^[a-z][a-z0-9_]{0,48}$/),z.string().regex(/^\d{1,4}(?:\.\d{1,4}|(?: \d{1,2})?\/\d{1,2})?$/))
          .refine((values)=>Object.keys(values).length<=40,'Share at most 40 fields.')}),
    ])},({db,auth,params,body,requestId}) => marketMutation(db,
    'SELECT public.market_measurement_share($1,$2,$3,$4,$5) AS data',[auth.userId,params.id,params.garmentId,body,requestId]));

  route(router,dbOverride,{method:'post',path:'/studio/marketplace/orders/:id/garments/:garmentId/measurements',
    title:'Record consented measurements as a Studio revision and freeze the garment snapshot',tag,sensitive:true,idempotency:true,
    body:z.strictObject({version:z.number().int().positive()})},({db,auth,params,body,request,requestId}) => marketMutation(db,
    'SELECT public.market_measurement_record($1,$2,$3,$4,$5,$6,$7) AS data',
    [auth.userId,auth.activeOrganizationId,params.id,params.garmentId,id.parse(request.header('Idempotency-Key')),body.version,requestId]));
  route(router,dbOverride,{method:'post',path:'/tailoring/bookings/:id/alterations',title:'Request review of a delivered garment',tag,
    idempotency:true,sensitive:true,status:201,body:z.strictObject({garmentId:id,
      reason:z.enum(['fit','customization','damage','other']),description:z.string().trim().min(3).max(800)})},
    ({db,auth,params,request,body,requestId}) => marketMutation(db,
      'SELECT public.market_tailoring_alteration($1,$2,$3,$4,$5) AS data',
      [auth.userId,params.id,id.parse(request.header('Idempotency-Key')),body,requestId]));
  route(router,dbOverride,{method:'get',path:'/studio/marketplace/alterations',title:'List this Studio’s garment alteration requests',tag,query:pagination,output:pageSchema},
    ({db,auth,query}) => page(db,`SELECT c.id,c.order_id AS "orderId",c.reason,c.description,c.status,g.title
      FROM public.tailoring_marketplace_cases c JOIN public.tailoring_orders o ON o.id=c.order_id
      JOIN public.tailoring_order_items g ON g.id=c.garment_id
      WHERE o.tailor_business_id=public.studio_business($1,$2,'studio.orders')
       AND ($3::uuid IS NULL OR c.id>$3) ORDER BY c.id LIMIT $4`,
    [auth.userId,auth.activeOrganizationId,query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'get',path:'/admin/tailoring-requests',title:'Monitor marketplace request and conversion states',tag,
    permission:'marketplace.manage',query:pagination,output:pageSchema},({db,query})=>page(db,`
      SELECT r.id,r.request_number AS number,r.status,r.created_at AS "createdAt",o.order_number AS "orderNumber"
      FROM public.tailoring_requests r LEFT JOIN public.tailoring_orders o ON o.id=r.converted_tailoring_order_id
      WHERE r.marketplace_version IS NOT NULL AND r.status<>'draft' AND ($1::uuid IS NULL OR r.id>$1) ORDER BY r.id LIMIT $2`,
    [query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'get',path:'/admin/tailoring-disputes',title:'Monitor tailoring alteration cases',tag,
    permission:'marketplace.manage',query:pagination,output:pageSchema},({db,query})=>page(db,`
      SELECT c.id,o.order_number AS number,c.status,c.reason,c.created_at AS "createdAt"
      FROM public.tailoring_marketplace_cases c JOIN public.tailoring_orders o ON o.id=c.order_id
      WHERE ($1::uuid IS NULL OR c.id>$1) ORDER BY c.id LIMIT $2`,[query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'patch',path:'/studio/marketplace/alterations/:id',title:'Acknowledge or close an alteration review',tag,
    sensitive:true,body:z.strictObject({status:z.enum(['acknowledged','closed'])})},
    ({db,auth,params,body,requestId}) => marketMutation(db,
      'SELECT public.market_review_tailoring_alteration($1,$2,$3,$4,$5) AS data',
      [auth.userId,auth.activeOrganizationId,params.id,body.status,requestId]));
}
