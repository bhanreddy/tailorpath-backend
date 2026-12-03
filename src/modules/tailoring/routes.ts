import { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import type { createAuthenticateMiddleware } from '../../middleware/authenticate.js';
import { id, page, pageSchema, pagination, record, route, routeAuthentication } from '../identity/http.js';
import { marketMutation } from '../marketplace/repository.js';
import { mountTailorPublicContent } from './publicContent.js';
import { mountFabricPickup } from './fabric.js';
import { mountTailoringOperations } from './operations.js';
import { localityInput } from '../geography/contracts.js';

const text=(max:number)=>z.string().trim().min(1).max(max);
const minor=z.string().regex(/^(0|[1-9]\d{0,11})$/);
const version=z.number().int().positive().max(99999999);
const request=z.strictObject({
  notes:text(1600).optional(),desiredDate:z.iso.date().optional(),
  items:z.array(z.strictObject({garmentTypeId:id,quantity:z.number().int().min(1).max(50),
    fit:z.enum(['close','regular','relaxed']).optional(),fabricSource:z.enum(['customer','tailor','undecided']).optional(),
    neckline:text(80).optional(),sleeve:text(80).optional(),instructions:text(500).optional(),
    measurement:z.enum(['appointment','discuss']).optional(),fulfillment:z.enum(['collection','discuss']).optional(),
  })).max(20),
});
const quote=z.strictObject({
  previousVersion:z.number().int().min(0).max(99999999),dueDate:z.iso.date(),validDays:z.number().int().min(1).max(14),
  terms:text(1600),alterationPolicy:text(800),trials:z.number().int().min(0).max(5).default(0),
  lines:z.array(z.strictObject({itemId:id,discountMinor:minor.optional(),
    extras:z.strictObject({customization:minor.optional(),material:minor.optional(),lining:minor.optional(),
      embroidery:minor.optional(),measurement:minor.optional()}).default({}),
  })).min(1).max(20).refine((lines)=>new Set(lines.map((line)=>line.itemId)).size===lines.length),
});
const quoteDecision=z.strictObject({version});
const acceptance=quoteDecision.extend({totalMinor:minor,shareContact:z.literal(true)});
const tailors=pagination.extend({city:localityInput.optional(),specialization:text(80).optional(),
  minRating:z.coerce.number().min(1).max(5).optional(),maxPriceMinor:minor.optional()});
const projectedRequest=`r.id,r.request_number AS "requestNumber",r.marketplace_version AS version,
  CASE WHEN r.status='submitted' AND r.expires_at<=now() THEN 'expired' ELSE r.status END AS status,
  r.notes,r.desired_date::text AS "desiredDate",r.expires_at AS "expiresAt",r.converted_tailoring_order_id AS "orderId",
  COALESCE((SELECT jsonb_agg(jsonb_build_object('id',i.id,'garmentTypeId',i.garment_type_id,'garment',g.name,
    'quantity',i.quantity,'preferences',i.preferences) ORDER BY i.position)
   FROM public.tailoring_request_items i JOIN public.garment_types g ON g.id=i.garment_type_id WHERE i.request_id=r.id),'[]') AS items`;
const projectedQuote=`q.id,q.version,CASE WHEN q.valid_until<=now() AND q.status IN ('shared','viewed')
   THEN 'expired' WHEN q.status='shared' THEN 'submitted' WHEN q.status='converted' THEN 'accepted' ELSE q.status END AS status,
  q.valid_until AS "validUntil",q.terms,q.snapshot AS commercial,t.business_name AS tailor,t.organization_id AS "tailorId"`;

export function createTailoringRouter(authenticate:ReturnType<typeof createAuthenticateMiddleware>,dbOverride?:DatabaseClient|null) {
  const router=Router();
  routeAuthentication.set(router,authenticate());
  const tag='Tailoring marketplace';

  route(router,dbOverride,{method:'get',path:'/tailors/nearby',title:'Discover approved public Studio profiles by city',
    tag,guest:true,query:tailors,output:pageSchema},({db,query}) => page(db,`
      SELECT t.id,t.name,t.city,t.description,t.specializations,true AS verified,
        CASE WHEN rating.count IS NOT NULL THEN jsonb_build_object('average',rating.average,'count',rating.count) END AS rating
      FROM public.market_tailors t LEFT JOIN public.market_tailor_ratings rating ON rating.tailor_id=t.id
      WHERE ($1::text IS NULL OR lower(city)=lower($1))
        AND ($2::text IS NULL OR EXISTS(SELECT 1 FROM unnest(t.specializations) s WHERE lower(s)=lower($2)))
        AND ($4::numeric IS NULL OR rating.average >= $4)
        AND ($5::bigint IS NULL OR EXISTS(SELECT 1 FROM public.studio_price_list p WHERE p.business_id=t.business_id AND p.unit_price_minor<=$5))
        AND ($3::uuid IS NULL OR t.id>$3) ORDER BY t.id LIMIT $6`,
    [query.city ?? null,query.specialization ?? null,query.cursor ?? null,query.minRating ?? null,query.maxPriceMinor ?? null],query.limit));
  route(router,dbOverride,{method:'get',path:'/tailors/:id',title:'Read approved public Studio profile',tag,guest:true},
    ({db,params}) => record(db,`SELECT t.id,t.name,t.city,t.description,t.specializations,true AS verified,
      CASE WHEN rating.count IS NOT NULL THEN jsonb_build_object('average',rating.average,'count',rating.count) END AS rating
      FROM public.market_tailors t LEFT JOIN public.market_tailor_ratings rating ON rating.tailor_id=t.id WHERE t.id=$1`,[params.id]));
  route(router,dbOverride,{method:'get',path:'/tailoring/garments',title:'Browse active tailoring garment types',
    tag,guest:true,query:pagination,output:pageSchema},({db,query}) => page(db,`
      SELECT id,name,code,category FROM public.garment_types
      WHERE is_active AND ($1::uuid IS NULL OR id>$1) ORDER BY id LIMIT $2`,[query.cursor ?? null],query.limit));

  route(router,dbOverride,{method:'get',path:'/tailoring/requests',title:'List your tailoring requests',tag,query:pagination,output:pageSchema},
    ({db,auth,query}) => page(db,`SELECT r.id,r.request_number AS "requestNumber",r.marketplace_version AS version,
      CASE WHEN r.status='submitted' AND r.expires_at<=now() THEN 'expired' ELSE r.status END AS status,
      r.desired_date::text AS "desiredDate" FROM public.tailoring_requests r
      WHERE r.customer_id=$1 AND r.marketplace_version IS NOT NULL AND ($2::uuid IS NULL OR r.id>$2) ORDER BY r.id LIMIT $3`,
    [auth.userId,query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'get',path:'/tailoring/requests/:id',title:'Read your tailoring request and garment requirements',tag},
    ({db,auth,params}) => record(db,`SELECT ${projectedRequest} FROM public.tailoring_requests r
      WHERE r.id=$1 AND r.customer_id=$2 AND r.marketplace_version IS NOT NULL`,[params.id,auth.userId]));

  route(router,dbOverride,{method:'post',path:'/tailoring/requests',title:'Save a tailoring request draft',
    tag,body:request,idempotency:true,sensitive:true,status:201},({db,auth,request,body,requestId}) => marketMutation(db,
      "SELECT public.market_tailoring_request($1,NULL,$2,'create',$3,$4) AS data",
      [auth.userId,id.parse(request.header('Idempotency-Key')),body,requestId]));
  route(router,dbOverride,{method:'patch',path:'/tailoring/requests/:id',title:'Edit a tailoring request draft',
    tag,body:request.extend({version}),idempotency:true,sensitive:true},({db,auth,request,params,body,requestId}) => marketMutation(db,
      "SELECT public.market_tailoring_request($1,$2,$3,'edit',$4,$5) AS data",
      [auth.userId,params.id,id.parse(request.header('Idempotency-Key')),body,requestId]));
  const submit=z.strictObject({version,tailorIds:z.array(id).min(1).max(5).refine((ids)=>new Set(ids).size===ids.length)});
  for (const [action,schema] of [['submit',submit],['withdraw',quoteDecision]] as const) {
    route(router,dbOverride,{method:'post',path:'/tailoring/requests/:id/'+action,title:action==='submit' ? 'Send specifications to selected tailors' : 'Withdraw a request',
      tag,body:schema,idempotency:true,sensitive:true},({db,auth,request,params,body,requestId}) => marketMutation(db,
        'SELECT public.market_tailoring_request($1,$2,$3,$4,$5,$6) AS data',
        [auth.userId,params.id,id.parse(request.header('Idempotency-Key')),action,body,requestId]));
  }
  route(router,dbOverride,{method:'get',path:'/tailoring/requests/:id/quotes',title:'Read your itemized tailoring quotations',
    tag,query:pagination,output:pageSchema},async ({db,auth,params,query}) => {
    await record(db,'SELECT id FROM public.tailoring_requests WHERE id=$1 AND customer_id=$2',[params.id,auth.userId]);
    return page(db,`SELECT ${projectedQuote} FROM public.studio_quotes q
      JOIN public.tailor_businesses t ON t.id=q.marketplace_business_id WHERE q.marketplace_request_id=$1
       AND q.status<>'draft' AND ($2::uuid IS NULL OR q.id>$2) ORDER BY q.id LIMIT $3`,
    [params.id,query.cursor ?? null],query.limit);
  });
  for (const [action,schema] of [['view',quoteDecision],['accept',acceptance],['reject',quoteDecision]] as const) {
    route(router,dbOverride,{method:'post',path:'/tailoring/quotes/:id/'+action,title:'Record quotation decision '+action,
      tag,body:schema,idempotency:true,sensitive:true},({db,auth,request,params,body,requestId}) => marketMutation(db,
        'SELECT public.market_confirm_tailoring($1,$2,$3,$4,$5) AS data',
        [auth.userId,params.id,id.parse(request.header('Idempotency-Key')),{...body,action},requestId]));
  }

  const clarification='/tailoring/quotes/:id/clarifications';
  route(router,dbOverride,{method:'get',path:clarification,title:'Read participant-only quotation clarifications',tag,query:pagination,output:pageSchema},
    async ({db,auth,params,query}) => {
      await record(db,'SELECT $3::uuid AS id WHERE public.market_tailoring_quote_access($1,$2,$3)',
        [auth.userId,auth.activeOrganizationId,params.id]);
      return page(db,`SELECT m.id,m.message,m.from_customer AS "fromCustomer",m.created_at AS "createdAt"
        FROM public.tailoring_quote_messages m WHERE m.quote_id=$1
          AND ($2::uuid IS NULL OR (m.created_at,m.id)>(SELECT created_at,id FROM public.tailoring_quote_messages WHERE id=$2 AND quote_id=$1))
        ORDER BY m.created_at,m.id LIMIT $3`,[params.id,query.cursor ?? null],query.limit);
    });
  route(router,dbOverride,{method:'post',path:clarification,title:'Send a private quotation clarification',tag,
    body:z.strictObject({message:text(1200)}),idempotency:true,sensitive:true,status:201},({db,auth,params,body,request,requestId}) =>
    marketMutation(db,'SELECT public.market_tailoring_message($1,$2,$3,$4,$5,$6) AS data',
      [auth.userId,auth.activeOrganizationId,params.id,id.parse(request.header('Idempotency-Key')),body.message,requestId]));

  route(router,dbOverride,{method:'get',path:'/tailoring/bookings',title:'List your marketplace-linked Studio orders',
    tag,query:pagination,output:pageSchema},({db,auth,query})=>page(db,`
      SELECT o.id,o.order_number AS "orderNumber",o.status,o.delivery_due_at AS "dueAt",b.business_name AS tailor
      FROM public.tailoring_requests r JOIN public.tailoring_orders o ON o.id=r.converted_tailoring_order_id
      JOIN public.tailor_businesses b ON b.id=o.tailor_business_id
      WHERE r.customer_id=$1 AND r.marketplace_version IS NOT NULL AND ($2::uuid IS NULL OR o.id>$2) ORDER BY o.id LIMIT $3`,
    [auth.userId,query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'get',path:'/tailoring/bookings/:id',title:'Read real Studio production stages and appointments',tag},
    ({db,auth,params})=>record(db,`SELECT o.id,o.order_number AS "orderNumber",o.status,o.delivery_due_at AS "dueAt",b.business_name AS tailor,
      q.snapshot AS commercial,q.terms,
      (SELECT status FROM public.tailoring_marketplace_reviews review WHERE review.order_id=o.id) AS "reviewStatus",
      (o.advance_paid_minor+COALESCE((SELECT sum(s.amount_minor) FROM public.studio_receipts s
        WHERE s.order_id=o.id AND s.reversed_at IS NULL),0))::text AS "recordedPaymentMinor",
      COALESCE((SELECT jsonb_agg(to_jsonb(c) ORDER BY c."createdAt" DESC) FROM (
        SELECT stage.garment_id AS "garmentId",stage.new_stage AS stage,stage.created_at AS "createdAt"
        FROM public.studio_garment_events stage JOIN public.tailoring_order_items g ON g.id=stage.garment_id
        WHERE g.tailoring_order_id=o.id ORDER BY stage.created_at DESC,stage.id LIMIT 50
      ) c),'[]') AS timeline,
      COALESCE((SELECT jsonb_agg(jsonb_build_object('id',m.id,'name',m.name,'unit',m.unit,'condition',m.condition,
        'received',m.received::text,'returned',m.returned::text) ORDER BY m.id)
        FROM public.studio_customer_materials m WHERE m.order_id=o.id),'[]') AS "customerMaterials",
      COALESCE((SELECT jsonb_agg(jsonb_build_object('id',c.id,'garmentId',c.garment_id,'status',c.status) ORDER BY c.id)
        FROM public.tailoring_marketplace_cases c WHERE c.order_id=o.id),'[]') AS alterations,
      COALESCE((SELECT jsonb_agg(jsonb_build_object('id',g.id,'title',g.title,'quantity',g.quantity,'stage',g.item_status)
        ORDER BY g.id) FROM public.tailoring_order_items g WHERE g.tailoring_order_id=o.id),'[]') AS garments,
      COALESCE((SELECT jsonb_agg(jsonb_build_object('id',a.id,'kind',a.appointment_type,'startsAt',a.scheduled_at,'status',a.status)
        ORDER BY a.scheduled_at) FROM public.appointments a
        WHERE a.tailoring_order_id=o.id AND a.tailor_business_id=o.tailor_business_id),'[]') AS appointments
      FROM public.tailoring_requests r JOIN public.tailoring_orders o ON o.id=r.converted_tailoring_order_id
      JOIN public.tailor_businesses b ON b.id=o.tailor_business_id JOIN public.studio_quotes q ON q.order_id=o.id
       AND q.marketplace_request_id=r.id AND q.status='converted' WHERE r.customer_id=$1 AND o.id=$2`,[auth.userId,params.id]));

  route(router,dbOverride,{method:'get',path:'/studio/marketplace/capacity',title:'Read marketplace garment capacity',tag},
    ({db,auth}) => record(db,`SELECT marketplace_daily_capacity AS "dailyCapacity" FROM public.tailor_businesses
      WHERE id=public.studio_business($1,$2,'studio.settings')`,[auth.userId,auth.activeOrganizationId]));
  route(router,dbOverride,{method:'patch',path:'/studio/marketplace/capacity',title:'Set garment capacity per local completion date',tag,
    body:z.strictObject({dailyCapacity:z.number().int().min(1).max(200).nullable()}),sensitive:true},
    ({db,auth,body,requestId}) => marketMutation(db,'SELECT public.market_tailoring_capacity($1,$2,$3,$4) AS data',
      [auth.userId,auth.activeOrganizationId,body.dailyCapacity,requestId]));
  route(router,dbOverride,{method:'get',path:'/studio/marketplace/requests',title:'List requests sent to this Studio workspace',
    tag,query:pagination,output:pageSchema},({db,auth,query}) => page(db,`SELECT ${projectedRequest},
      COALESCE((SELECT max(q.version) FROM public.studio_quotes q WHERE q.marketplace_request_id=r.id
        AND q.marketplace_business_id=x.business_id),0) AS "quoteVersion",
      (SELECT q.id FROM public.studio_quotes q WHERE q.marketplace_request_id=r.id AND q.marketplace_business_id=x.business_id
         AND q.status IN ('shared','viewed') AND q.valid_until>now() ORDER BY q.version DESC LIMIT 1) AS "latestQuoteId"
      FROM public.tailoring_requests r JOIN public.tailoring_request_recipients x ON x.request_id=r.id
      WHERE x.active AND x.business_id=public.studio_business($1,$2,'studio.orders')
       AND r.status IN ('submitted','converted_to_order') AND (r.status='submitted' OR r.tailor_business_id=x.business_id)
       AND ($3::uuid IS NULL OR r.id>$3) ORDER BY r.id LIMIT $4`,
    [auth.userId,auth.activeOrganizationId,query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'post',path:'/studio/marketplace/requests/:id/quotes',title:'Issue a new immutable Studio quotation version',
    tag,body:quote,idempotency:true,sensitive:true,status:201},({db,auth,params,body,request,requestId}) => marketMutation(db,
      'SELECT public.market_tailoring_quote($1,$2,$3,$4,$5,$6) AS data',
      [auth.userId,auth.activeOrganizationId,params.id,id.parse(request.header('Idempotency-Key')),body,requestId]));
  mountTailoringOperations(router,dbOverride);
  mountTailorPublicContent(router,dbOverride);
  mountFabricPickup(router,dbOverride);
  return router;
}
