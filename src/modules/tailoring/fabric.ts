import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { id,page,pageSchema,pagination,record,route } from '../identity/http.js';
import { marketMutation } from '../marketplace/repository.js';
import { commerceMutation } from '../commerce/routes.js';

const tag='Garment logistics';
const text=(max:number)=>z.string().trim().min(1).max(max);
const when=z.iso.datetime({offset:true});
const quantity=z.string().regex(/^[0-9]{1,8}(\.\d{1,3})?$/).refine((value)=>Number(value)>0);
const customerCommand=z.discriminatedUnion('action',[
  z.strictObject({action:z.literal('request'),addressId:id,name:text(120),unit:z.enum(['meters','piece','roll','kg']),quantity,requestedStart:when}),
  z.strictObject({action:z.literal('handover')}),
  z.strictObject({action:z.literal('cancel')}),
]);
const studioCommand=z.discriminatedUnion('action',[
  z.strictObject({action:z.literal('schedule'),startsAt:when,minutes:z.number().int().min(15).max(180)}),
  z.strictObject({action:z.literal('receive'),condition:text(200),quantity}),
]);

export function mountFabricPickup(router:Router,dbOverride?:DatabaseClient|null) {
  const customer='/tailoring/bookings/:id/fabric-pickup';
  const studio='/studio/marketplace/fabric-pickups';
  route(router,dbOverride,{method:'get',path:customer,title:'Read own fabric pickup status and handoff history',tag},
    ({db,auth,params})=>record(db,`SELECT b.marketplace_fabric_pickup AS "enabled",p.status,p.requested_start AS "requestedStart",
      p.fabric,a.scheduled_at AS "startsAt",COALESCE((SELECT jsonb_agg(jsonb_build_object('stage',h.stage,'occurredAt',h.occurred_at)
        ORDER BY h.occurred_at,h.id) FROM public.marketplace_fabric_handoffs h WHERE h.pickup_id=p.id),'[]') AS history
      FROM public.tailoring_requests r JOIN public.tailor_businesses b ON b.id=r.tailor_business_id
      LEFT JOIN public.marketplace_fabric_pickups p ON p.order_id=r.converted_tailoring_order_id
      LEFT JOIN public.appointments a ON a.id=p.appointment_id
      WHERE r.converted_tailoring_order_id=$1 AND r.customer_id=$2 AND r.marketplace_version IS NOT NULL`,[params.id,auth.userId]));
  route(router,dbOverride,{method:'post',path:customer,title:'Request or verify handover of customer-owned fabric',tag,
    sensitive:true,idempotency:true,body:customerCommand},({db,auth,params,body,request,requestId}) =>
    commerceMutation(db,'SELECT public.marketplace_fabric_command($1,NULL,$2,$3,$4,$5) AS data',
      [auth.userId,params.id,id.parse(request.header('Idempotency-Key')),body,requestId]));

  route(router,dbOverride,{method:'get',path:studio+'/settings',title:'Read store-managed fabric pickup setting',tag},
    ({db,auth})=>record(db,`SELECT marketplace_fabric_pickup AS enabled FROM public.tailor_businesses
      WHERE id=public.studio_business($1,$2,'studio.settings')`,[auth.userId,auth.activeOrganizationId]));
  route(router,dbOverride,{method:'patch',path:studio+'/settings',title:'Opt in to free store-managed fabric pickup in the Studio PIN',tag,
    body:z.strictObject({enabled:z.boolean()}),sensitive:true},({db,auth,body,requestId})=>marketMutation(db,
    'SELECT public.marketplace_fabric_setting($1,$2,$3,$4) AS data',[auth.userId,auth.activeOrganizationId,body.enabled,requestId]));
  route(router,dbOverride,{method:'get',path:studio,title:'List active Studio fabric pickups and authorized address snapshots',
    tag,query:pagination,output:pageSchema},({db,auth,query})=>page(db,`
      SELECT p.id,p.order_id AS "orderId",p.status,p.requested_start AS "requestedStart",p.fabric,
       CASE WHEN p.status IN ('scheduled','handed_over') AND public.identity_org_permission($1,$2,'studio.calendar')
           THEN p.address_snapshot END AS "address",
       a.scheduled_at AS "startsAt"
      FROM public.marketplace_fabric_pickups p JOIN public.tailoring_orders o ON o.id=p.order_id
      LEFT JOIN public.appointments a ON a.id=p.appointment_id
      WHERE o.tailor_business_id=public.studio_business($1,$2,NULL)
        AND (public.identity_org_permission($1,$2,'studio.calendar') OR public.identity_org_permission($1,$2,'studio.inventory'))
        AND ($3::uuid IS NULL OR p.id>$3) ORDER BY p.id LIMIT $4`,
    [auth.userId,auth.activeOrganizationId,query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'post',path:studio+'/:id',title:'Schedule pickup or record real fabric receipt in Studio custody',tag,
    sensitive:true,idempotency:true,body:studioCommand},({db,auth,params,body,request,requestId}) => marketMutation(db,
    'SELECT public.marketplace_fabric_command($1,$2,$3,$4,$5,$6) AS data',
    [auth.userId,auth.activeOrganizationId,params.id,id.parse(request.header('Idempotency-Key')),body,requestId]));
}
