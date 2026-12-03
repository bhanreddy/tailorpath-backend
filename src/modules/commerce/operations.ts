import type { Router } from 'express';
import { z } from 'zod';
import { env } from '../../config/env.js';
import { ServiceUnavailableError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { id,page,pagination,record,route } from '../identity/http.js';
import { vendorId } from '../marketplace/workspaces.js';
import { commerceMutation } from './routes.js';
import { invoiceDownload } from './invoices.js';

const reason=z.string().trim().min(3).max(600);
const reasonBody=z.strictObject({ reason });
const description=z.string().trim().min(3).max(2000);
const amount=z.string().regex(/^(0|[1-9]\d{0,11})$/);
const promotion=z.strictObject({
  code:z.string().trim().toUpperCase().regex(/^[A-Z0-9_-]{2,40}$/),title:z.string().trim().min(2).max(100),
  type:z.enum(['percentage_bps','flat_minor','free_shipping']),value:z.number().int().positive().max(999999999),
  minimum:amount.default('0'),maximum:amount.nullish(),totalUses:z.number().int().positive().nullish(),
  usesPerCustomer:z.number().int().positive().default(1),validFrom:z.iso.datetime({ offset:true }),validUntil:z.iso.datetime({ offset:true }),
  active:z.boolean().default(false),vendorId:id.nullish(),categoryId:id.nullish(),productId:id.nullish(),
  minimumQuantity:z.string().regex(/^\d{1,9}(\.\d{1,6})?$/).nullish(),
  firstOrderOnly:z.boolean().default(false),wholesaleEligible:z.boolean().default(false),eligibleUserId:id.nullish(),
}).refine((p)=>p.type!=='percentage_bps' || p.value<=10000,'Percentage coupons cannot exceed 100 percent.');
const returnBody=z.strictObject({
  itemId:id,quantity:z.string().regex(/^\d{1,9}(\.\d{1,6})?$/),type:z.enum(['return_refund','replacement']),
  reason:z.enum(['damaged','incorrect','not_as_described','defective','other']),description:description.optional(),
});
const returnProjection=`SELECT r.id,r.return_number,r.order_id,r.vendor_order_id,r.request_type,r.status,r.reason_code,r.created_at,
 r.refund_amount_minor::text AS "refundMinor",replacement.carrier AS "replacementCarrier",replacement.tracking_number AS "replacementTracking"
 FROM public.return_requests r LEFT JOIN public.commerce_replacement_shipments replacement ON replacement.return_id=r.id`;
const settlementProjection=`SELECT s.id,s.settlement_number,s.partner_organization_id,s.currency,s.status,s.created_at,
 s.gross_minor::text AS "grossMinor",s.deductions_minor::text AS "deductionsMinor",s.net_payout_minor::text AS "payableMinor",
 e.base_minor::text AS "commissionableMinor",e.fee_minor::text AS "feeMinor",e.tax_minor::text AS "taxMinor",
 e.merchandise_refunds_minor::text AS "refundMinor",a.vendor_order_id,a.approved_at
 FROM public.settlements s JOIN public.commerce_settlement_approvals a ON a.settlement_id=s.id
 JOIN public.commerce_vendor_earnings e ON e.vendor_order_id=a.vendor_order_id`;
const commissionRule=z.strictObject({ vendorId:id.nullish(),categoryId:id.nullish(),productId:id.nullish(),
  rateBps:z.number().int().min(0).max(5000),flatMinor:amount,from:z.iso.datetime({ offset:true }),until:z.iso.datetime({ offset:true }).nullish(),
  base:z.enum(['discounted_merchandise_inclusive','discounted_merchandise_ex_tax']),taxBps:z.number().int().min(0).max(10000),
  vendorKeepsShipping:z.boolean(),
});
const gstin=z.string().trim().toUpperCase().regex(/^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][0-9A-Z]Z[0-9A-Z]$/);
const stateCode=z.string().regex(/^[0-9]{2}$/);

export function mountCommerceOperations(router:Router,db?:DatabaseClient|null) {
  route(router,db,{ method:'post',path:'/admin/vendors/:id/invoice-issuer',title:'Save approved seller invoice issuer details',
    tag:'Commerce invoices',permission:'commerce.finance',sensitive:true,body:z.strictObject({
      legalName:z.string().trim().min(2).max(150),billingAddress:z.string().trim().min(8).max(220),gstin,stateCode,
      shippingSac:z.string().regex(/^[0-9]{6}$/),active:z.boolean().default(false),
    }).refine((value)=>value.gstin.startsWith(value.stateCode),'The issuer GSTIN and state code must match.') },
  ({ db,auth,params,body,requestId }) => commerceMutation(db,'SELECT public.commerce_save_invoice_issuer($1,$2,$3,$4) AS data',
    [auth.userId,params.id,body,requestId]));
  route(router,db,{ method:'post',path:'/admin/vendor-orders/:id/invoice',title:'Queue an approved seller tax invoice',
    tag:'Commerce invoices',permission:'commerce.finance',sensitive:true,body:z.strictObject({ placeCode:stateCode,
      placeName:z.string().trim().min(2).max(100),billing:z.strictObject({ name:z.string().trim().min(2).max(150),
        address:z.string().trim().min(8).max(220),gstin:gstin.nullish() }) }) },
  ({ db,auth,params,body,requestId }) => {
    if (env.COMMERCE_INVOICES_ENABLED!=='true') throw new ServiceUnavailableError('Invoice issuance is disabled.');
    return commerceMutation(db,'SELECT public.commerce_queue_document($1,$2,NULL,$3,$4) AS data',[auth.userId,params.id,body,requestId]);
  });
  route(router,db,{ method:'post',path:'/admin/vendor-orders/:id/credit-note',title:'Queue a credit note for a processed return refund',
    tag:'Commerce invoices',permission:'commerce.finance',sensitive:true,body:z.strictObject({ refundId:id }) },
  ({ db,auth,params,body,requestId }) => {
    if (env.COMMERCE_INVOICES_ENABLED!=='true') throw new ServiceUnavailableError('Invoice issuance is disabled.');
    return commerceMutation(db,"SELECT public.commerce_queue_document($1,$2,$3,'{}',$4) AS data",[auth.userId,params.id,body.refundId,requestId]);
  });
  route(router,db,{ method:'get',path:'/orders/:id/documents',title:'Read invoice and credit-note metadata for your order',tag:'Commerce invoices',query:pagination },
  ({ db,auth,params,query }) => page(db,`SELECT d.id,d.kind,d.document_number,d.document_date,d.status,d.vendor_order_id
    FROM public.commerce_invoice_documents d JOIN public.vendor_orders v ON v.id=d.vendor_order_id JOIN public.orders o ON o.id=v.order_id
    WHERE o.id=$1 AND o.user_id=$2 AND ($3::uuid IS NULL OR d.id>$3) ORDER BY d.id LIMIT $4`,
  [params.id,auth.userId,query.cursor ?? null],query.limit));
  route(router,db,{ method:'get',path:'/commerce/documents/:id/download',title:'Generate a short-lived invoice download for its buyer',tag:'Commerce invoices',sensitive:true },
  async({ db,auth,params }) => {
    const doc=await record(db,`SELECT d.storage_path FROM public.commerce_invoice_documents d
      JOIN public.vendor_orders v ON v.id=d.vendor_order_id JOIN public.orders o ON o.id=v.order_id
      WHERE d.id=$1 AND o.user_id=$2 AND d.status='ready'`,[params.id,auth.userId]);
    return invoiceDownload(z.string().parse(doc.storage_path));
  });
  route(router,db,{ method:'get',path:'/admin/commission-rules',title:'List marketplace commission policies',tag:'Commerce finance',
    permission:'commerce.finance',query:pagination },
  ({ db,query }) => page(db,`SELECT id,vendor_id,category_id,marketplace_product_id,rate_bps,flat_fee_minor::text,
     commerce_base,commerce_tax_bps,vendor_keeps_shipping,effective_from,effective_until FROM public.commission_rules
     WHERE domain='marketplace' AND commerce_base IS NOT NULL AND ($1::uuid IS NULL OR id>$1) ORDER BY id LIMIT $2`,
    [query.cursor ?? null],query.limit));
  route(router,db,{ method:'post',path:'/admin/commission-rules',title:'Create a dated commission policy',tag:'Commerce finance',
    permission:'commerce.finance',sensitive:true,body:commissionRule },
  ({ db,auth,body,requestId }) => commerceMutation(db,'SELECT public.commerce_store_commission_rule($1,$2,$3) AS data',
    [auth.userId,body,requestId]));
  route(router,db,{ method:'get',path:'/partner/settlements',title:'Read settlement statements in the seller workspace',tag:'Commerce finance',query:pagination },
    async({ db,auth,query }) => page(db,`${settlementProjection} JOIN public.vendor_orders v ON v.id=a.vendor_order_id
      WHERE v.vendor_id=$1 AND ($2::uuid IS NULL OR s.id>$2) ORDER BY s.id LIMIT $3`,
    [await vendorId(db,auth,'commerce.fulfill'),query.cursor ?? null],query.limit));
  route(router,db,{ method:'get',path:'/admin/settlements',title:'Read the marketplace settlement approval queue',tag:'Commerce finance',
    permission:'commerce.finance',query:pagination },
    ({ db,query }) => page(db,`${settlementProjection} WHERE $1::uuid IS NULL OR s.id>$1 ORDER BY s.id LIMIT $2`,[query.cursor ?? null],query.limit));
  route(router,db,{ method:'post',path:'/admin/vendor-orders/:id/settlement',title:'Prepare delivered earnings for independent settlement approval',
    tag:'Commerce finance',permission:'commerce.finance',sensitive:true,body:reasonBody },
  ({ db,auth,params,body,requestId }) => commerceMutation(db,'SELECT public.commerce_prepare_settlement($1,$2,$3,$4) AS data',
    [auth.userId,params.id,body.reason,requestId]));
  route(router,db,{ method:'post',path:'/admin/settlements/:id/approve',title:'Approve a settlement for payout operations',tag:'Commerce finance',
    permission:'commerce.finance',sensitive:true,body:reasonBody },
  ({ db,auth,params,body,requestId }) => commerceMutation(db,'SELECT public.commerce_approve_settlement($1,$2,$3,$4) AS data',
    [auth.userId,params.id,body.reason,requestId]));
  route(router,db,{ method:'get',path:'/admin/vendor-orders/:id/cod',title:'Read collection and remittance evidence',tag:'Commerce finance',permission:'commerce.finance' },
  ({ db,params }) => record(db,`SELECT id,amount_minor::text AS "amountMinor",collection_reference,remittance_reference,collected_at,remitted_at
    FROM public.commerce_cod_evidence WHERE vendor_order_id=$1`,[params.id]));
  route(router,db,{ method:'post',path:'/admin/vendor-orders/:id/cod',title:'Record independently reconciled courier evidence',tag:'Commerce finance',
    permission:'commerce.finance',sensitive:true,body:z.strictObject({ action:z.enum(['collection','remittance']),amountMinor:amount,
      reference:z.string().trim().min(3).max(120) }) },
  ({ db,auth,params,body,requestId }) => commerceMutation(db,'SELECT public.commerce_cod_record($1,$2,$3,$4,$5,$6) AS data',
    [auth.userId,params.id,body.action,body.reference,body.amountMinor,requestId]));
  route(router,db,{ method:'post',path:'/orders/:id/cancel-item',title:'Cancel one eligible order line',tag:'Returns',
    idempotency:true,body:reasonBody.extend({ itemId:id }) },
  ({ db,auth,params,body,request }) => commerceMutation(db,'SELECT public.commerce_cancel_item($1,$2,$3,$4,$5) AS data',
    [auth.userId,params.id,body.itemId,id.parse(request.header('Idempotency-Key')),body.reason]));
  route(router,db,{ method:'post',path:'/orders/:id/returns',title:'Request a return or replacement on a delivered item',tag:'Returns',
    idempotency:true,body:returnBody },
  ({ db,auth,params,body,request }) => commerceMutation(db,'SELECT public.commerce_request_return($1,$2,$3,$4) AS data',
    [auth.userId,params.id,id.parse(request.header('Idempotency-Key')),body]));
  route(router,db,{ method:'get',path:'/returns',title:'Read your returns and replacement requests',tag:'Returns',query:pagination },
    ({ db,auth,query }) => page(db,`${returnProjection} WHERE r.user_id=$1 AND ($2::uuid IS NULL OR r.id>$2) ORDER BY r.id LIMIT $3`,
    [auth.userId,query.cursor ?? null],query.limit));
  route(router,db,{ method:'get',path:'/orders/:id/returns',title:'Read returns for one owned order',tag:'Returns',query:pagination },
    ({ db,auth,params,query })=>page(db,`${returnProjection} WHERE r.user_id=$1 AND r.order_id=$2 AND ($3::uuid IS NULL OR r.id>$3)
      ORDER BY r.id LIMIT $4`,[auth.userId,params.id,query.cursor ?? null],query.limit));
  route(router,db,{ method:'get',path:'/partner/returns',title:'Read requests assigned to your seller workspace',tag:'Returns',query:pagination },
    async({ db,auth,query }) => page(db,`${returnProjection} JOIN public.vendor_orders v ON v.id=r.vendor_order_id
      WHERE v.vendor_id=$1 AND ($2::uuid IS NULL OR r.id>$2) ORDER BY r.id LIMIT $3`,
    [await vendorId(db,auth,'commerce.fulfill'),query.cursor ?? null],query.limit));
  route(router,db,{ method:'get',path:'/admin/returns',title:'Read marketplace return requests',tag:'Commerce admin',query:pagination,permission:'commerce.operations' },
    ({ db,query }) => page(db,`${returnProjection} WHERE $1::uuid IS NULL OR r.id>$1 ORDER BY r.id LIMIT $2`,
      [query.cursor ?? null],query.limit));
  for (const prefix of ['partner','admin']) {
    route(router,db,{ method:'post',path:`/${prefix}/returns/:id/review`,title:'Record a return workflow decision',tag:'Returns',
      permission:prefix==='admin' ? 'commerce.operations' : undefined,
      body:reasonBody.extend({ action:z.enum(['review','approve','reject','receive','inspect','refund']) }) },
    ({ db,auth,params,body,requestId }) => commerceMutation(db,'SELECT public.commerce_return_decision($1,$2,$3,$4,$5,$6) AS data',
      [auth.userId,prefix==='admin' ? null : auth.activeOrganizationId ?? '00000000-0000-0000-0000-000000000000',
       params.id,body.action,body.reason,requestId]));
    route(router,db,{ method:'post',path:`/${prefix}/returns/:id/replacement-dispatch`,title:'Commit replacement stock and record actual dispatch',
      tag:'Returns',permission:prefix==='admin' ? 'commerce.operations' : undefined,body:reasonBody.extend({
        carrier:z.string().trim().min(2).max(50),tracking:z.string().trim().regex(/^[A-Za-z0-9._-]{4,80}$/),
      }) },({ db,auth,params,body,requestId }) => commerceMutation(db,'SELECT public.commerce_replace_order_item($1,$2,$3,$4,$5) AS data',
      [auth.userId,prefix==='admin' ? null : auth.activeOrganizationId ?? '00000000-0000-0000-0000-000000000000',
       params.id,{...body,action:'dispatch'},requestId]));
  }
  route(router,db,{ method:'post',path:'/admin/returns/:id/replacement-delivered',title:'Reconcile replacement delivery with courier evidence',
    tag:'Returns',permission:'commerce.operations',body:reasonBody.extend({ reference:z.string().trim().min(3).max(120) }) },
  ({ db,auth,params,body,requestId })=>commerceMutation(db,'SELECT public.commerce_replace_order_item($1,NULL,$2,$3,$4) AS data',
    [auth.userId,params.id,{...body,action:'delivered'},requestId]));
  route(router,db,{ method:'get',path:'/admin/refunds',title:'Read the refund approval and processing queue',tag:'Commerce admin',query:pagination,
    permission:'commerce.finance' },
  ({ db,query }) => page(db,`SELECT r.id,r.refund_number,r.currency,r.amount_minor::text AS "amountMinor",r.status,r.reason,r.created_at,
    p.provider_payment_id AS "providerPaymentId",public.commerce_refund_review_version(r,p) AS "reviewVersion"
    FROM public.refunds r JOIN public.payments p ON p.id=r.payment_id
    WHERE r.commerce_key IS NOT NULL AND ($1::uuid IS NULL OR r.id>$1) ORDER BY r.id LIMIT $2`,
    [query.cursor ?? null],query.limit));
  route(router,db,{ method:'post',path:'/admin/refunds/:id/approve',title:'Approve a bounded refund for provider processing',tag:'Commerce admin',
    permission:'commerce.finance',sensitive:true,body:reasonBody.extend({ reviewVersion:z.string().regex(/^[a-f0-9]{64}$/) }) },
  ({ db,auth,params,body,requestId }) => commerceMutation(db,'SELECT public.commerce_approve_refund($1,$2,$3,$4,$5) AS data',
    [auth.userId,params.id,body.reviewVersion,body.reason,requestId]));
  route(router,db,{ method:'post',path:'/admin/reconciliation/:id/resolve',title:'Resolve a reviewed reconciliation exception',tag:'Commerce admin',
    permission:'commerce.finance',body:reasonBody },
  ({ db,auth,params,body,requestId }) => commerceMutation(db,'SELECT public.commerce_resolve_exception($1,$2,$3,$4) AS data',
    [auth.userId,params.id,body.reason,requestId]));
  route(router,db,{ method:'get',path:'/admin/promotions',title:'List configured marketplace coupons',tag:'Commerce admin',query:pagination,
    permission:'commerce.operations' },
  ({ db,query }) => page(db,`SELECT id,code,title,discount_type,discount_value,is_active,valid_from,valid_until
    FROM public.coupons WHERE $1::uuid IS NULL OR id>$1 ORDER BY id LIMIT $2`,[query.cursor ?? null],query.limit));
  for(const method of ['post','patch'] as const) {
    route(router,db,{ method,path:method==='post'?'/admin/promotions':'/admin/promotions/:id',
     title:'Save scoped coupon rules',tag:'Commerce admin',permission:'commerce.operations',body:promotion },
    ({ db,auth,params,body,requestId }) => commerceMutation(db,'SELECT public.commerce_promotion($1,$2,$3,$4) AS data',
      [auth.userId,params.id ?? null,body,requestId]));
  }
  route(router,db,{ method:'post',path:'/orders/items/:id/review',title:'Publish a rating linked to your delivered purchase',tag:'Commerce reviews',
    body:z.strictObject({ rating:z.number().int().min(1).max(5),title:z.string().trim().max(120).optional(),body:description.optional() }) },
  ({ db,auth,params,body }) => commerceMutation(db,'SELECT public.commerce_review_product($1,$2,$3,$4,$5) AS data',
    [auth.userId,params.id,body.rating,body.title ?? null,body.body ?? null]));
  route(router,db,{ method:'post',path:'/orders/:id/support',title:'Open a support ticket for an owned order',tag:'Commerce support',idempotency:true,
    body:z.strictObject({ reason:z.enum(['missing','damaged','incorrect','delay','payment','cancellation','refund','invoice','seller']),
      subject:z.string().trim().min(3).max(120),message:description }) },
  ({ db,auth,params,body,request }) => commerceMutation(db,'SELECT public.commerce_support($1,$2,$3,$4) AS data',
    [auth.userId,params.id,id.parse(request.header('Idempotency-Key')),body]));
  route(router,db,{ method:'get',path:'/orders/:id/support',title:'List your order-linked tickets',tag:'Commerce support',query:pagination },
    ({ db,auth,params,query }) => page(db,`SELECT id,ticket_number,category,subject,status,created_at FROM public.support_tickets
      WHERE user_id=$1 AND related_entity_type='marketplace_order' AND related_entity_id=$2
       AND ($3::uuid IS NULL OR id>$3) ORDER BY id LIMIT $4`,[auth.userId,params.id,query.cursor ?? null],query.limit));
}
