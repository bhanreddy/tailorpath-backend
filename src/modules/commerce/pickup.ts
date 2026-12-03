import { createHmac, randomInt } from 'node:crypto';
import type { Router } from 'express';
import { z } from 'zod';
import { env } from '../../config/env.js';
import { ServiceUnavailableError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { id, page, pageSchema, pagination, result, route } from '../identity/http.js';
import { configuredRazorpay } from './payments.js';
import { commerceMutation } from './routes.js';

const tag='Store pickup';
const checkout=z.strictObject({
  storeId:id,windowId:id.optional(),items:z.array(id).min(1).max(50).refine((items) => new Set(items).size===items.length).optional(),
});
const attempt=z.strictObject({code:z.string().regex(/^\d{6}$/)});

export function pickupConfigured() {
  return env.COMMERCE_CHECKOUT_ENABLED==='true' && Boolean(configuredRazorpay() && env.PICKUP_CODE_SECRET);
}

function pickupHash(childId: string, code: string) {
  if (!env.PICKUP_CODE_SECRET) throw new ServiceUnavailableError('Pickup verification is unavailable.');
  return createHmac('sha256',env.PICKUP_CODE_SECRET).update(childId+':'+code).digest('hex');
}

export function mountPickupOperations(router: Router, dbOverride?: DatabaseClient | null) {
  route(router,dbOverride,{method:'post',path:'/checkout/pickup',title:'Quote cart items for a specific pickup branch',
    tag,body:checkout,idempotency:true,sensitive:true,status:201},({db,auth,body,request}) => {
    if (!pickupConfigured()) throw new ServiceUnavailableError('Online store pickup is unavailable.');
    return commerceMutation(db,'SELECT public.commerce_create_branch_checkout($1,$2,$3,$4,NULL,$5) AS data',
      [auth.userId,id.parse(request.header('Idempotency-Key')),body.storeId,body.items ?? null,body.windowId ?? null]);
  });

  route(router,dbOverride,{method:'get',path:'/stores/:id/pickup-windows',title:'Browse upcoming pickup windows at a branch',
    tag,guest:true,query:pagination,output:pageSchema},({db,params,query,response})=>{
    response.set('Cache-Control','no-store');
    return page(db,`SELECT w.id,w.starts_at AS "startsAt",w.ends_at AS "endsAt"
      FROM public.store_pickup_windows w JOIN public.market_stores s ON s.id=w.store_id
      JOIN public.local_stores l ON l.id=s.id AND l.supports_click_and_collect
      WHERE w.store_id=$1 AND w.active AND w.ends_at>now()+interval '15 minutes'
        AND public.commerce_used_pickup_capacity(w.id)<w.capacity
        AND ($2::uuid IS NULL OR (w.starts_at,w.id)>(SELECT starts_at,id FROM public.store_pickup_windows WHERE id=$2 AND store_id=$1))
      ORDER BY w.starts_at,w.id LIMIT $3`,[params.id,query.cursor ?? null],query.limit);
  });
  route(router,dbOverride,{method:'post',path:'/admin/stores/:id/pickup-windows',title:'Configure a branch pickup window and capacity',
    tag,permission:'commerce.operations',sensitive:true,body:z.strictObject({
      startsAt:z.iso.datetime({offset:true}),endsAt:z.iso.datetime({offset:true}),capacity:z.number().int().min(1).max(200),active:z.boolean(),
    })},({db,auth,body,params,requestId})=>commerceMutation(db,
    'SELECT public.commerce_admin_pickup_window($1,$2,$3,$4) AS data',[auth.userId,params.id,body,requestId]));
  route(router,dbOverride,{method:'get',path:'/pickup/reservations/:id',title:'Read your store pickup status',tag},
    ({db,auth,params}) => result(db,'SELECT public.commerce_customer_pickup($1,$2) AS data',[auth.userId,params.id]));

  route(router,dbOverride,{method:'post',path:'/pickup/reservations/:id/reschedule',title:'Move a paid pickup to an available collection window',
    tag,sensitive:true,idempotency:true,body:z.strictObject({windowId:id})},({db,auth,params,body,request,requestId}) =>
      commerceMutation(db,'SELECT public.commerce_reschedule_pickup($1,$2,$3,$4,$5) AS data',
        [auth.userId,params.id,id.parse(request.header('Idempotency-Key')),body.windowId,requestId]));
  route(router,dbOverride,{method:'post',path:'/pickup/reservations/:id/arrival',title:'Tell the branch you have arrived for pickup',tag,sensitive:true},
    ({db,auth,params,requestId}) => commerceMutation(db,`SELECT public.commerce_pickup_command($1,NULL,$2,'arrival',NULL,$3) AS data`,
      [auth.userId,params.id,requestId]));
  route(router,dbOverride,{method:'post',path:'/pickup/reservations/:id/code',title:'Issue a short-lived collection code',
    tag,sensitive:true},async ({db,auth,params}) => {
    const code=String(randomInt(0,1_000_000)).padStart(6,'0');
    const data=await commerceMutation(db,'SELECT public.commerce_pickup_command($1,NULL,$2,\'issue\',$3,NULL) AS data',
      [auth.userId,params.id,pickupHash(params.id!,code)]);
    return {...z.object({id,expiresAt:z.string()}).parse(data),code};
  });

  route(router,dbOverride,{method:'post',path:'/partner/orders/:id/pickup-ready',title:'Mark a paid store pickup ready',
    tag,sensitive:true},({db,auth,params,requestId}) => commerceMutation(db,
    'SELECT public.commerce_pickup_command($1,$2,$3,\'ready\',NULL,$4) AS data',
    [auth.userId,auth.activeOrganizationId,params.id,requestId]));

  route(router,dbOverride,{method:'post',path:'/pickup/reservations/:id/verify',title:'Verify collection in the store workspace',
    tag,sensitive:true,body:attempt},({db,auth,params,body,requestId}) => commerceMutation(db,
    'SELECT public.commerce_pickup_command($1,$2,$3,\'collect\',$4,$5) AS data',
    [auth.userId,auth.activeOrganizationId,params.id,pickupHash(params.id!,body.code),requestId]));
}
