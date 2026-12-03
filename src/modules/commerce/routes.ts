import { Router } from 'express';
import { z } from 'zod';
import { env } from '../../config/env.js';
import { ConflictError,AppError,NotFoundError,ServiceUnavailableError,ValidationError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import type { createAuthenticateMiddleware } from '../../middleware/authenticate.js';
import { id,page,pagination,record,result,route,routeAuthentication } from '../identity/http.js';
import { marketMutation } from '../marketplace/repository.js';
import { vendorId } from '../marketplace/workspaces.js';
import { localDeliveryConfigured,mountLocalDelivery } from './localDelivery.js';
import { mountPickupOperations, pickupConfigured } from './pickup.js';
import { mountCommerceOperations } from './operations.js';
import { shiprocketTracking } from '../../integrations/shiprocket.js';
import { acceptPaymentWebhook,configuredRazorpay,verifyCheckoutPayment } from './payments.js';

const quantity=z.string().regex(/^(0|[1-9]\d{0,9})(\.\d{1,6})?$/).refine((value)=>/[1-9]/.test(value));
const minor=z.string().regex(/^(0|[1-9]\d{0,11})$/);
const version=z.string().regex(/^\d{1,18}$/);
const cartLine=z.strictObject({ offerId:id,quantity,lastUnitPriceMinor:minor.optional() });
const edit=z.strictObject({ offerId:id.optional(),quantity:quantity.optional(),saved:z.boolean().optional(),version:version.optional() })
  .refine((v)=>v.offerId!==undefined || v.quantity!==undefined || v.saved!==undefined,'Choose a cart line change.');
const checkoutInput=z.strictObject({ addressId:id,items:z.array(id).min(1).max(50).refine((a)=>new Set(a).size===a.length).optional() });
const paymentMethod=z.enum(['online','cod']);
const confirmInput=z.strictObject({ quoteToken:z.string().regex(/^[0-9a-f]{64}$/),method:paymentMethod });
const verifyInput=z.strictObject({ callback:z.strictObject({ paymentId:z.string().regex(/^pay_[A-Za-z0-9]+$/),signature:z.string().max(64) }).optional() });
const note=z.string().trim().min(3).max(600);
const carrierHosts=['shiprocket.co','shiprocket.in','delhivery.com','bluedart.com','dtdc.in','indiapost.gov.in','ecomexpress.in','xpressbees.com'];
const carrierTrackingLink=z.url({ protocol:/^https$/ }).max(500).refine((value)=>{
  if (!URL.canParse(value)) return false;
  const url=new URL(value);
  return !url.username && !url.password && !url.port && carrierHosts.some((domain)=>url.hostname===domain || url.hostname.endsWith('.'+domain));
},'Enter a secure tracking link for a supported carrier, or leave it blank.');
const tracking=z.strictObject({ carrier:z.string().trim().min(2).max(50),tracking:z.string().trim().regex(/^[A-Za-z0-9._-]{4,80}$/),
  trackingUrl:carrierTrackingLink.optional(),reason:note });
const pack=z.strictObject({ weightGrams:z.number().int().min(1).max(100000),lengthCm:z.number().int().min(1).max(250),
  widthCm:z.number().int().min(1).max(250),heightCm:z.number().int().min(1).max(250),reason:note });
const commerceList=pagination.extend({ status:z.string().regex(/^[a-z_]{1,40}$/).optional() });
const delivery=z.strictObject({ locationId:id,pin:z.string().regex(/^[1-9]\d{5}$/),label:z.string().trim().min(1).max(100),
  shippingMinor:minor,shippingTaxBps:z.number().int().min(0).max(2800).default(0),codAllowed:z.boolean().default(false),
  codLimitMinor:minor.nullish(),active:z.boolean().default(true) });

export async function commerceMutation(db:DatabaseClient,sql:string,params:readonly unknown[]) {
  try { return await marketMutation(db,sql,params); }
  catch(error) {
    const { code,message }=error as { code?:string;message:string };
    if (code==='TP404') throw new NotFoundError(message);
    if (code==='TP413') throw new AppError({ statusCode:409,code:'UNSERVICEABLE_ADDRESS',message });
    throw error;
  }
}
const key=(header:string|undefined)=>id.parse(header);
const orderSummary=`o.id,o.order_number,o.status,o.payment_method,o.total_minor::text AS "totalMinor",
 o.refunded_minor::text AS "refundedMinor",o.currency,o.placed_at,o.created_at`;
const orderChildren=`SELECT v.id,v.vendor_order_number,v.status,v.subtotal_minor::text AS "subtotalMinor",
 v.discount_minor::text AS "discountMinor",v.shipping_minor::text AS "shippingMinor",v.total_minor::text AS "totalMinor",
 v.tax_minor::text AS "taxMinor",v.delivery_snapshot-'locationId'-'rateId' AS delivery,
 COALESCE((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM (
   SELECT i.id,i.title_snapshot AS title,i.quantity::text AS quantity,i.unit_price_minor::text AS "unitPriceMinor",
    i.line_total_minor::text AS "totalMinor",i.cancelled_at,i.commerce_snapshot->>'variant' AS variant,
    i.commerce_snapshot->>'sell_unit' AS "sellUnit",i.commerce_snapshot->>'return_days' AS "returnDays",
    i.commerce_snapshot->>'warranty' AS warranty,i.commerce_snapshot->>'return_terms' AS "returnTerms",
    i.commerce_snapshot->>'product_id' AS "productId"
   FROM public.order_items i WHERE i.vendor_order_id=v.id) x),'[]') AS items,
 COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY s.created_at) FROM (
   SELECT sh.id,sh.status,sh.carrier_code,sh.tracking_number,sh.carrier_url,sh.estimated_delivery_at,sh.created_at
   FROM public.shipments sh WHERE sh.vendor_order_id=v.id) s),'[]') AS shipments
 FROM public.vendor_orders v`;

export function createCommerceRouter(authenticate:ReturnType<typeof createAuthenticateMiddleware>,db?:DatabaseClient|null) {
  const router=Router();
  routeAuthentication.set(router,authenticate());
  route(router,db,{ method:'get',path:'/commerce/capabilities',title:'Available checkout configuration',tag:'Commerce',guest:true },
    () => ({ checkoutEnabled:env.COMMERCE_CHECKOUT_ENABLED==='true', online:env.COMMERCE_CHECKOUT_ENABLED==='true' && !!configuredRazorpay(),
      pickup:pickupConfigured(),localDelivery:localDeliveryConfigured(),cod:env.COMMERCE_CHECKOUT_ENABLED==='true' && env.COMMERCE_COD_ENABLED==='true' }));
  route(router,db,{ method:'get',path:'/cart',title:'Read current cart and current quote for each line',tag:'Cart' },
    ({ db,auth }) => result(db,'SELECT public.commerce_cart($1) AS data',[auth.userId]));
  route(router,db,{ method:'post',path:'/cart/items',title:'Add an eligible offer to the cart',tag:'Cart',idempotency:true,body:cartLine },
    ({ db,auth,request,body }) => commerceMutation(db,'SELECT public.commerce_edit_cart($1,$2,\'add\',$3) AS data',
      [auth.userId,key(request.header('Idempotency-Key')),{ items:[body] }]));
  route(router,db,{ method:'post',path:'/cart/merge',title:'Merge guest items with the authenticated cart',tag:'Cart',idempotency:true,
    body:z.strictObject({ items:z.array(cartLine).min(1).max(50) }) },
  ({ db,auth,request,body }) => commerceMutation(db,'SELECT public.commerce_edit_cart($1,$2,\'merge\',$3) AS data',
    [auth.userId,key(request.header('Idempotency-Key')),body]));
  route(router,db,{ method:'patch',path:'/cart/items/:id',title:'Update quantity, seller offer or saved status',tag:'Cart',idempotency:true,body:edit },
    ({ db,auth,request,params,body }) => commerceMutation(db,'SELECT public.commerce_edit_cart($1,$2,\'update\',$3) AS data',
      [auth.userId,key(request.header('Idempotency-Key')),{ id:params.id,...body }]));
  route(router,db,{ method:'delete',path:'/cart/items/:id',title:'Remove an owned cart line',tag:'Cart',idempotency:true },
    ({ db,auth,request,params }) => commerceMutation(db,'SELECT public.commerce_edit_cart($1,$2,\'remove\',$3) AS data',
      [auth.userId,key(request.header('Idempotency-Key')),{ id:params.id }]));
  route(router,db,{ method:'delete',path:'/cart',title:'Clear active items and the applied coupon',tag:'Cart',idempotency:true },
    ({ db,auth,request }) => commerceMutation(db,'SELECT public.commerce_edit_cart($1,$2,\'clear\',\'{}\') AS data',
      [auth.userId,key(request.header('Idempotency-Key'))]));
  route(router,db,{ method:'post',path:'/cart/coupon',title:'Apply or remove a promotional code',tag:'Cart',idempotency:true,
    body:z.strictObject({ code:z.string().trim().toUpperCase().regex(/^[A-Z0-9_-]{2,40}$/).nullable() }) },
  ({ db,auth,request,body }) => commerceMutation(db,'SELECT public.commerce_edit_cart($1,$2,\'coupon\',$3) AS data',
    [auth.userId,key(request.header('Idempotency-Key')),body]));
  for (const path of ['/checkout','/checkout/preview']) {
    route(router,db,{ method:'post',path,title:'Create a durable address-specific checkout quote',tag:'Checkout',idempotency:true,
      body:checkoutInput,status:201 },
    ({ db,auth,request,body }) => commerceMutation(db,'SELECT public.commerce_create_checkout($1,$2,$3,$4) AS data',
      [auth.userId,key(request.header('Idempotency-Key')),body.addressId,body.items ?? null]));
  }
  route(router,db,{ method:'get',path:'/checkout',title:'List your recent checkout sessions for payment recovery',tag:'Checkout',query:commerceList },
    ({ db,auth,query }) => page(db,`SELECT s.id,s.state,s.expires_at,s.created_at,o.id AS "orderId",o.order_number AS "orderNumber"
      FROM public.checkout_sessions s LEFT JOIN public.orders o ON o.checkout_session_id=s.id
      WHERE s.customer_id=$1 AND s.state IN ('awaiting_payment','confirmed','reconciliation','expired')
       AND ($2::uuid IS NULL OR (s.created_at,s.id)<(SELECT created_at,id FROM public.checkout_sessions WHERE id=$2 AND customer_id=$1))
       AND ($3::text IS NULL OR s.state=$3) ORDER BY s.created_at DESC,s.id DESC LIMIT $4`,
    [auth.userId,query.cursor ?? null,query.status ?? null],query.limit));
  route(router,db,{ method:'get',path:'/checkout/:id',title:'Recover server-side checkout and payment status',tag:'Checkout' },
    async ({ db,auth,params }) => {
      const data=await result(db,'SELECT public.commerce_checkout_state($1,$2) AS data',[auth.userId,params.id]);
      return { ...(data as Record<string,unknown>),razorpayKey:configuredRazorpay()?.publicKey ?? null };
    });
  route(router,db,{ method:'post',path:'/checkout/:id/confirm',title:'Confirm quote and reserve inventory atomically',tag:'Checkout',
    idempotency:true,body:confirmInput },
  ({ db,auth,request,params,body }) => {
    if (env.COMMERCE_CHECKOUT_ENABLED!=='true' || (body.method==='online' && !configuredRazorpay())
      || (body.method==='cod' && env.COMMERCE_COD_ENABLED!=='true')) throw new ServiceUnavailableError('This checkout method is unavailable.');
    return commerceMutation(db,'SELECT public.commerce_confirm_checkout($1,$2,$3,$4,$5) AS data',
      [auth.userId,params.id,key(request.header('Idempotency-Key')),body.quoteToken,body.method]);
  });
  route(router,db,{ method:'post',path:'/checkout/:id/verify-payment',title:'Check payment against Razorpay’s authoritative state',
    tag:'Payments',body:verifyInput,sensitive:true },
  async ({ db,auth,params,body }) => {
    const provider=configuredRazorpay();
    if (!provider) throw new ServiceUnavailableError('Payment verification is unavailable.');
    const info=z.object({ payment:z.object({ providerOrderId:z.string().nullable() }).nullable() })
      .parse(await result(db,'SELECT public.commerce_checkout_state($1,$2) AS data',[auth.userId,params.id]));
    if (!info.payment?.providerOrderId) throw new ConflictError('The payment order is still being prepared.');
    return verifyCheckoutPayment(db,provider,info.payment.providerOrderId,body.callback);
  });
  route(router,db,{ method:'post',path:'/webhooks/razorpay',title:'Durably accept a signed Razorpay event',tag:'Payments',guest:true,status:202 },
    async({ db,request }) => {
      const provider=configuredRazorpay();
      if (!provider) throw new ServiceUnavailableError('Razorpay webhooks are unavailable.');
      const event=z.string().min(1).max(150).parse(request.header('x-razorpay-event-id'));
      if (!request.rawBody) throw new ValidationError([{ path:'body',message:'Raw JSON is required.' }]);
      try { await acceptPaymentWebhook(db,provider,request.rawBody,event,request.header('x-razorpay-signature') ?? ''); }
      catch(error) {
        if (error instanceof SyntaxError) throw new ValidationError([{ path:'body',message:'Malformed signed JSON.' }]);
        if ((error as { code?:string }).code==='TP410') throw new ConflictError('Conflicting webhook event identifier.','IDEMPOTENCY_CONFLICT');
        throw error;
      }
      return { accepted:true };
    });

  route(router,db,{ method:'get',path:'/orders',title:'Read your placed and pending orders',tag:'Orders',query:commerceList },
    ({ db,auth,query }) => page(db,`SELECT ${orderSummary} FROM public.orders o WHERE o.user_id=$1 AND o.checkout_session_id IS NOT NULL
      AND ($2::uuid IS NULL OR (o.created_at,o.id)<(SELECT created_at,id FROM public.orders WHERE id=$2 AND user_id=$1))
      AND ($3::text IS NULL OR o.status=$3) ORDER BY o.created_at DESC,o.id DESC LIMIT $4`,
    [auth.userId,query.cursor ?? null,query.status ?? null],query.limit));
  route(router,db,{ method:'get',path:'/orders/:id',title:'Read your order, shipment and payment timeline',tag:'Orders' },
    ({ db,auth,params }) => record(db,`SELECT ${orderSummary},o.shipping_address_snapshot AS address,
      o.subtotal_minor::text AS "subtotalMinor",o.discount_minor::text AS "discountMinor",o.shipping_minor::text AS "shippingMinor",o.tax_minor::text AS "taxMinor",
      (SELECT CASE WHEN p.provider='cash_on_delivery' THEN CASE
        WHEN p.status='captured' THEN 'remittance_reconciled' WHEN p.cod_collected_minor>0 THEN 'remittance_pending'
        WHEN o.status='cancelled' THEN 'cancelled' ELSE 'pending_collection' END ELSE p.status END
       FROM public.payments p WHERE p.source_domain='product_order' AND p.source_id=o.id ORDER BY p.created_at,p.id LIMIT 1) AS "paymentStatus",
      COALESCE((SELECT jsonb_agg(to_jsonb(v)) FROM (${orderChildren} WHERE v.order_id=o.id ORDER BY v.id) v),'[]') AS vendors,
      COALESCE((SELECT jsonb_agg(to_jsonb(h)) FROM (SELECT to_status AS status,vendor_order_id AS "vendorOrderId",created_at
        FROM public.order_status_history WHERE order_id=o.id ORDER BY created_at,id LIMIT 150) h),'[]') AS history,
      COALESCE((SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT f.id,f.refund_number,f.amount_minor::text AS "amountMinor",f.status
        FROM public.refunds f JOIN public.payments p ON p.id=f.payment_id
        WHERE p.source_domain='product_order' AND p.source_id=o.id ORDER BY f.created_at,f.id LIMIT 50) r),'[]') AS refunds
      FROM public.orders o WHERE o.id=$1 AND o.user_id=$2 AND o.checkout_session_id IS NOT NULL`,[params.id,auth.userId]));
  route(router,db,{ method:'post',path:'/orders/:id/reorder',title:'Re-add available historical lines at current prices',tag:'Orders',idempotency:true },
    async({ db,auth,params,request }) => {
      await record(db,'SELECT id FROM public.orders WHERE id=$1 AND user_id=$2',[params.id,auth.userId]);
      const { rows }=await db.query(`SELECT offer_id AS "offerId",quantity::text,unit_price_minor::text AS "lastUnitPriceMinor" FROM public.order_items
        WHERE order_id=$1 AND cancelled_at IS NULL ORDER BY id LIMIT 50`,[params.id]);
      return commerceMutation(db,'SELECT public.commerce_edit_cart($1,$2,\'reorder\',$3) AS data',
        [auth.userId,key(request.header('Idempotency-Key')),{ items:rows,order:params.id }]);
    });

  route(router,db,{ method:'get',path:'/partner/orders',title:'List vendor orders in the verified workspace',tag:'Fulfillment',query:commerceList },
    async({ db,auth,query }) => page(db,`SELECT v.id,v.vendor_order_number,v.status,v.total_minor::text AS "totalMinor",v.created_at
      FROM public.vendor_orders v JOIN public.orders o ON o.id=v.order_id WHERE v.vendor_id=$1 AND o.checkout_session_id IS NOT NULL
       AND v.status<>'pending_payment' AND ($2::uuid IS NULL OR (v.created_at,v.id)<(
        SELECT created_at,id FROM public.vendor_orders WHERE id=$2 AND vendor_id=$1))
       AND ($3::text IS NULL OR v.status=$3) ORDER BY v.created_at DESC,v.id DESC LIMIT $4`,
    [await vendorId(db,auth,'commerce.fulfill'),query.cursor ?? null,query.status ?? null],query.limit));
  route(router,db,{ method:'get',path:'/partner/orders/:id',title:'Read only the assigned vendor order and necessary delivery details',tag:'Fulfillment' },
    async({ db,auth,params }) => record(db,`SELECT v.*,o.shipping_address_snapshot AS address
     FROM (${orderChildren} WHERE v.vendor_id=$1 AND v.id=$2 AND v.status NOT IN ('pending_payment','cancelled')) v
     JOIN public.vendor_orders child ON child.id=v.id JOIN public.orders o ON o.id=child.order_id WHERE o.checkout_session_id IS NOT NULL`,
     [await vendorId(db,auth,'commerce.fulfill'),params.id]));
  for (const [action,path,body] of [['process','process',z.strictObject({ reason:note })],['pack','pack',pack],
    ['ready','ready',z.strictObject({ reason:note })],['ship','shipments',tracking]] as const) {
    route(router,db,{ method:'post',path:`/partner/orders/:id/${path}`,title:`Record fulfillment step ${action}`,tag:'Fulfillment',body },
      ({ db,auth,params,body,requestId }) => commerceMutation(db,'SELECT public.commerce_fulfill_order($1,$2,$3,$4,$5,$6) AS data',
      [auth.userId,auth.activeOrganizationId ?? '00000000-0000-0000-0000-000000000000',params.id,action,body,requestId]));
  }
  for (const action of ['delivered','delivery-failed','out-for-delivery','rto']) {
    route(router,db,{ method:'post',path:`/admin/vendor-orders/:id/${action}`,title:`Record verified fulfillment event ${action}`,
      tag:'Commerce admin',permission:'commerce.operations',body:z.strictObject({ reason:note }) },
    ({ db,auth,params,body,requestId }) => commerceMutation(db,'SELECT public.commerce_fulfill_order($1,NULL,$2,$3,$4,$5) AS data',
      [auth.userId,params.id,action,body,requestId]));
  }
  route(router,db,{ method:'post',path:'/admin/vendor-orders/:id/refresh-carrier',title:'Read authoritative Shiprocket tracking',
    tag:'Fulfillment',permission:'commerce.operations',sensitive:true },async({ db,auth,params,requestId }) => {
    if (!shiprocketTracking) throw new ServiceUnavailableError('Shiprocket tracking is unavailable.');
    const shipment=await record(db,`SELECT s.tracking_number,v.status FROM public.shipments s JOIN public.vendor_orders v ON v.id=s.vendor_order_id
      WHERE s.vendor_order_id=$1 AND lower(s.carrier_code)='shiprocket' AND s.tracking_number IS NOT NULL`,[params.id]);
    const awb=z.string().regex(/^[A-Za-z0-9-]{5,40}$/).parse(shipment.tracking_number);
    const carrierStatus=await shiprocketTracking.status(awb);
    const transitions:Record<string,Record<number,string>>={
      shipped:{7:'delivered',10:'rto',17:'out-for-delivery',21:'delivery-failed'},
      out_for_delivery:{7:'delivered',10:'rto',21:'delivery-failed'},delivery_failed:{7:'delivered',10:'rto'},
    };
    const action=carrierStatus===null ? undefined : transitions[String(shipment.status)]?.[carrierStatus];
    return action ? commerceMutation(db,'SELECT public.commerce_fulfill_order($1,NULL,$2,$3,$4,$5) AS data',
      [auth.userId,params.id,action,{ reason:'Verified Shiprocket status '+carrierStatus },requestId])
      : { id:params.id,status:shipment.status,carrierStatus };
  });
  route(router,db,{ method:'get',path:'/admin/orders',title:'List marketplace commerce orders',tag:'Commerce admin',
    permission:'commerce.operations',query:commerceList },
  ({ db,query }) => page(db,`SELECT ${orderSummary} FROM public.orders o WHERE o.checkout_session_id IS NOT NULL
    AND ($1::uuid IS NULL OR (o.created_at,o.id)<(SELECT created_at,id FROM public.orders WHERE id=$1))
    AND ($2::text IS NULL OR o.status=$2) ORDER BY o.created_at DESC,o.id DESC LIMIT $3`,[query.cursor ?? null,query.status ?? null],query.limit));
  route(router,db,{ method:'get',path:'/admin/orders/:id',title:'Read fulfillment groups of a marketplace order',tag:'Commerce admin',
    permission:'commerce.operations' },({ db,params })=>record(db,`SELECT ${orderSummary},
     COALESCE((SELECT jsonb_agg(to_jsonb(v)) FROM (${orderChildren} WHERE v.order_id=o.id ORDER BY v.id) v),'[]') AS vendors
    FROM public.orders o WHERE o.id=$1 AND o.checkout_session_id IS NOT NULL`,[params.id]));
  route(router,db,{ method:'get',path:'/admin/payments',title:'Read commerce payment and provider intent states',tag:'Commerce admin',
    permission:'commerce.finance',query:commerceList },
  ({ db,query }) => page(db,`SELECT p.id,p.payment_number,p.status,p.provider,p.source_id AS "orderId",p.intent_state,p.amount_minor::text AS "amountMinor",
    CASE WHEN p.provider='cash_on_delivery' THEN p.cod_collected_minor::text END AS "codCollectedMinor",p.created_at
    FROM public.payments p JOIN public.orders o ON o.id=p.source_id AND o.checkout_session_id IS NOT NULL WHERE p.source_domain='product_order'
    AND ($1::uuid IS NULL OR p.id>$1) AND ($2::text IS NULL OR p.status=$2) ORDER BY p.id LIMIT $3`,[query.cursor ?? null,query.status ?? null],query.limit));
  route(router,db,{ method:'get',path:'/admin/reconciliation',title:'Read actionable provider exceptions',tag:'Commerce admin',
    permission:'commerce.finance',query:commerceList },
  ({ db,query }) => page(db,`SELECT id,payment_id,expected_minor::text,reported_minor::text,status,notes,created_at FROM public.payment_reconciliation_records
     WHERE exception_key IS NOT NULL AND ($1::uuid IS NULL OR id>$1) AND ($2::text IS NULL OR status=$2) ORDER BY id LIMIT $3`,
    [query.cursor ?? null,query.status ?? null],query.limit));
  route(router,db,{ method:'post',path:'/admin/delivery-rates',title:'Set a verified vendor location and PIN delivery tariff',tag:'Commerce admin',
    permission:'commerce.operations',body:delivery },
  ({ db,auth,body,requestId }) => commerceMutation(db,'SELECT public.commerce_admin_rate($1,$2,$3) AS data',[auth.userId,body,requestId]));
  mountCommerceOperations(router,db);
  mountPickupOperations(router,db);
  mountLocalDelivery(router,db);
  return router;
}
