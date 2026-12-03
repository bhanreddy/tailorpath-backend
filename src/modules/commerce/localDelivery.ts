import type { Router } from 'express';
import { z } from 'zod';
import { env } from '../../config/env.js';
import { ServiceUnavailableError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { pinCode } from '../geography/contracts.js';
import { id, page, pageSchema, pagination, record, route } from '../identity/http.js';
import { configuredRazorpay } from './payments.js';
import { commerceMutation } from './routes.js';

const tag='Local delivery';
const quoteRequest=z.strictObject({storeId:id,addressId:id,
  items:z.array(id).min(1).max(50).refine((items)=>new Set(items).size===items.length).optional()});
const minor=z.string().regex(/^(0|[1-9]\d{0,11})$/);
const maxEdge=z.number().int().min(1).max(2500);
const maxWeight=z.number().int().min(1).max(100000);
const ops='commerce.operations';
export const localDeliveryConfigured=()=>env.COMMERCE_CHECKOUT_ENABLED==='true' && Boolean(configuredRazorpay());

export function mountLocalDelivery(router:Router,dbOverride?:DatabaseClient|null) {
  route(router,dbOverride,{method:'post',path:'/delivery/quotes',title:'Quote store-managed local delivery with available branch stock',
    tag,body:quoteRequest,idempotency:true,sensitive:true,status:201},({db,auth,body,request}) => {
    if (!localDeliveryConfigured()) throw new ServiceUnavailableError('Online local delivery checkout is unavailable.');
    return commerceMutation(db,'SELECT public.commerce_create_branch_checkout($1,$2,$3,$4,$5) AS data',
      [auth.userId,id.parse(request.header('Idempotency-Key')),body.storeId,body.items ?? null,body.addressId]);
  });
  route(router,dbOverride,{method:'get',path:'/delivery/:id/tracking',title:'Read your local shipment history',tag},
    ({db,auth,params}) => record(db,`SELECT v.id,v.status,
       COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY s."occurredAt") FROM (
        SELECT e.id,e.event_code AS event,e.occurred_at AS "occurredAt" FROM public.shipment_events e
        JOIN public.shipments s ON s.id=e.shipment_id WHERE s.vendor_order_id=v.id
        ORDER BY e.occurred_at DESC,e.id LIMIT 50
       ) s),'[]') AS history
       FROM public.vendor_orders v JOIN public.orders o ON o.id=v.order_id
       WHERE v.id=$1 AND o.user_id=$2 AND v.delivery_snapshot->>'method'='local_delivery'`,[params.id,auth.userId]));
  route(router,dbOverride,{method:'post',path:'/delivery/:id/receive',title:'Confirm receipt of your local delivery',tag,sensitive:true},
    ({db,auth,params,requestId}) => commerceMutation(db,`SELECT public.commerce_fulfill_order($1,NULL,$2,'customer-received',
      '{"reason":"Customer confirmed receipt"}',$3) AS data`,[auth.userId,params.id,requestId]));
  route(router,dbOverride,{method:'post',path:'/partner/orders/:id/local-dispatch',title:'Record dispatch of a store-managed delivery',tag,sensitive:true},
    async ({db,auth,params,requestId}) => {
      // The fulfillment command checks workspace membership and locks the order before committing stock.
      await record(db,`SELECT v.id FROM public.vendor_orders v JOIN public.vendors seller ON seller.id=v.vendor_id
        WHERE v.id=$1 AND seller.organization_id=$2 AND v.delivery_snapshot->>'method'='local_delivery'`,
      [params.id,auth.activeOrganizationId]);
      return commerceMutation(db,`SELECT public.commerce_fulfill_order($1,$2,$3,'ship','{}',$4) AS data`,
        [auth.userId,auth.activeOrganizationId,params.id,requestId]);
    });
  route(router,dbOverride,{method:'post',path:'/admin/stores/:id/local-delivery',title:'Configure a store-managed delivery PIN and tariff',
    tag,permission:ops,sensitive:true,body:z.strictObject({pin:pinCode,feeMinor:minor,minimumMinor:minor.default('0'),
      freeAboveMinor:minor.nullish(),taxBps:z.number().int().min(0).max(2800),maxWeightGrams:maxWeight,maxEdgeMm:maxEdge,
      maxActiveOrders:z.number().int().min(1).max(1000),active:z.boolean()})},
    ({db,auth,params,body,requestId}) => commerceMutation(db,'SELECT public.commerce_local_delivery_setup($1,$2,$3,$4) AS data',
      [auth.userId,params.id,body,requestId]));
  route(router,dbOverride,{method:'get',path:'/admin/stores/:id/variants',title:'Read stocked variants and package measurements',tag,
    permission:ops,query:pagination,output:pageSchema},({db,params,query})=>page(db,`SELECT DISTINCT v.id,v.title,product.title AS product,
      v.weight_grams AS "weightGrams",v.dimensions_mm AS dimensions FROM public.local_store_offers o
      JOIN public.product_variants v ON v.id=o.variant_id JOIN public.market_products product ON product.id=o.product_id
      WHERE o.store_id=$1 AND ($2::uuid IS NULL OR v.id>$2) ORDER BY v.id LIMIT $3`,[params.id,query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'get',path:'/admin/hyperlocal-orders',title:'Monitor branch fulfillment and exception states',tag,
    permission:ops,query:pagination,output:pageSchema},({db,query})=>page(db,`SELECT v.id,v.vendor_order_number AS number,v.status,s.store_name AS branch,
      v.delivery_snapshot->>'method' AS mode,v.created_at AS "createdAt",v.total_minor::text AS "totalMinor"
      FROM public.vendor_orders v JOIN public.checkout_sessions session ON session.id=(
       SELECT o.checkout_session_id FROM public.orders o WHERE o.id=v.order_id)
      JOIN public.local_stores s ON s.id=session.fulfillment_store_id
      WHERE ($1::uuid IS NULL OR v.id>$1) ORDER BY v.id LIMIT $2`,[query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'patch',path:'/admin/stores/:id/variants/:variantId/package',title:'Record verified package measurements',
    tag,permission:ops,sensitive:true,body:z.strictObject({weightGrams:maxWeight,dimensionsMm:z.strictObject({length:maxEdge,width:maxEdge,height:maxEdge})})},
    ({db,auth,params,body,requestId}) => commerceMutation(db,'SELECT public.commerce_local_package($1,$2,$3,$4,$5) AS data',
      [auth.userId,params.id,params.variantId,body,requestId]));
}
