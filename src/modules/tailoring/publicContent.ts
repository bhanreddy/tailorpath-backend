import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { id,page,pageSchema,pagination,record,route } from '../identity/http.js';
import { marketMutation } from '../marketplace/repository.js';

const tag='Tailor profiles';
const text=(max:number)=>z.string().trim().min(1).max(max);
const image=z.url({protocol:/^https$/}).max(500).refine((value)=>{
  const url=new URL(value);
  return !url.username && !url.password && !url.hash && !url.search;
},'Use a public HTTPS image URL.');
const portfolioInput=z.strictObject({title:text(120),description:text(1200),
  garmentTypeId:id.optional(),images:z.array(image).min(1).max(8),
  startingPriceMinor:z.string().regex(/^(0|[1-9]\d{0,11})$/),turnaroundDays:z.number().int().min(1).max(180),confirmRights:z.literal(true),
});

export function mountTailorPublicContent(router:Router,dbOverride?:DatabaseClient|null) {
  route(router,dbOverride,{method:'get',path:'/tailors/:id/portfolio',title:'Read reviewed and owner-published garment portfolio',tag,
    guest:true,query:pagination,output:pageSchema},async ({db,params,query}) => {
    await record(db,'SELECT id FROM public.market_tailors WHERE id=$1',[params.id]);
    return page(db,`SELECT p.id,p.title,p.description,p.media_urls AS images,p.starting_price_minor::text AS "startingPriceMinor",
      p.turnaround_days AS "turnaroundDays" FROM public.tailor_portfolios p JOIN public.market_tailors t ON t.business_id=p.tailor_business_id
      WHERE t.id=$1 AND p.is_active AND p.marketplace_review_status='approved' AND ($2::uuid IS NULL OR p.id>$2)
      ORDER BY p.id LIMIT $3`,[params.id,query.cursor ?? null],query.limit);
  });
  route(router,dbOverride,{method:'get',path:'/tailors/:id/services',title:'Read a published tailor’s configured Studio prices',tag,
    guest:true,query:pagination,output:pageSchema},async ({db,params,query}) => {
    await record(db,'SELECT id FROM public.market_tailors WHERE id=$1',[params.id]);
    return page(db,`SELECT g.id,g.name,l.unit_price_minor::text AS "priceMinor" FROM public.studio_price_list l
      JOIN public.market_tailors t ON t.business_id=l.business_id JOIN public.garment_types g ON g.id=l.garment_type_id AND g.is_active
      WHERE t.id=$1 AND ($2::uuid IS NULL OR g.id>$2) ORDER BY g.id LIMIT $3`,[params.id,query.cursor ?? null],query.limit);
  });
  route(router,dbOverride,{method:'get',path:'/tailors/:id/reviews',title:'Read published reviews from completed bookings',tag,
    guest:true,query:pagination,output:pageSchema},async ({db,params,query}) => {
    await record(db,'SELECT id FROM public.market_tailors WHERE id=$1',[params.id]);
    return page(db,`SELECT id,score,comment,created_at AS "createdAt" FROM public.market_published_tailor_reviews
      WHERE tailor_id=$1 AND ($2::uuid IS NULL OR id>$2) ORDER BY id LIMIT $3`,[params.id,query.cursor ?? null],query.limit);
  });
  route(router,dbOverride,{method:'post',path:'/tailoring/bookings/:id/review',title:'Submit a verified review of a delivered booking',tag,
    idempotency:true,sensitive:true,status:201,body:z.strictObject({score:z.number().int().min(1).max(5),comment:text(1200).optional()})},
    ({db,auth,params,request,body,requestId}) => marketMutation(db,'SELECT public.market_review_tailor_order($1,$2,$3,$4,$5) AS data',
      [auth.userId,params.id,id.parse(request.header('Idempotency-Key')),body,requestId]));

  const studio='/studio/marketplace/portfolio';
  route(router,dbOverride,{method:'get',path:studio,title:'Read this Studio’s public portfolio submission statuses',tag,query:pagination,output:pageSchema},
    ({db,auth,query}) => page(db,`SELECT p.id,p.title,p.marketplace_review_status AS status,p.moderation_note AS reason
      FROM public.tailor_portfolios p WHERE p.tailor_business_id=public.studio_business($1,$2,'studio.designs')
      AND p.marketplace_review_status IS NOT NULL AND ($3::uuid IS NULL OR p.id>$3) ORDER BY p.id LIMIT $4`,
      [auth.userId,auth.activeOrganizationId,query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'post',path:studio,title:'Submit rights-attested portfolio images for moderation',tag,
    body:portfolioInput,status:201,sensitive:true},({db,auth,body,requestId}) => marketMutation(db,
    'SELECT public.market_tailor_portfolio($1,$2,NULL,$3,$4) AS data',[auth.userId,auth.activeOrganizationId,{...body,action:'submit'},requestId]));
  route(router,dbOverride,{method:'post',path:studio+'/:id/withdraw',title:'Withdraw your Studio portfolio entry',tag,sensitive:true},
    ({db,auth,params,requestId}) => marketMutation(db,`SELECT public.market_tailor_portfolio($1,$2,$3,'{"action":"withdraw"}',$4) AS data`,
    [auth.userId,auth.activeOrganizationId,params.id,requestId]));

  const admin='/admin/tailoring-content';
  route(router,dbOverride,{method:'get',path:admin+'/portfolios',title:'List rights-attested portfolio material for moderation',tag,
    permission:'marketplace.manage',query:pagination,output:pageSchema},({db,query}) => page(db,`
      SELECT p.id,p.title,p.description,p.media_urls AS images,p.marketplace_review_status AS status,t.business_name AS tailor
      FROM public.tailor_portfolios p JOIN public.tailor_businesses t ON t.id=p.tailor_business_id
      WHERE p.marketplace_review_status IN ('submitted','approved') AND ($1::uuid IS NULL OR p.id>$1) ORDER BY p.id LIMIT $2`,
    [query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'get',path:admin+'/reviews',title:'List verified tailoring reviews for moderation',tag,
    permission:'marketplace.manage',query:pagination,output:pageSchema},({db,query}) => page(db,`
      SELECT r.id,r.score,r.comment,r.status,t.business_name AS tailor FROM public.tailoring_marketplace_reviews r
      JOIN public.tailoring_orders o ON o.id=r.order_id JOIN public.tailor_businesses t ON t.id=o.tailor_business_id
      WHERE r.status IN ('pending','published') AND ($1::uuid IS NULL OR r.id>$1) ORDER BY r.id LIMIT $2`,[query.cursor ?? null],query.limit));
  for (const kind of ['portfolio','review']) {
    route(router,dbOverride,{method:'patch',path:admin+'/'+kind+'/:id',title:'Record audited '+kind+' moderation',tag,
      permission:'marketplace.manage',sensitive:true,body:z.strictObject({status:z.enum(['approved','rejected']),reason:text(600)})},
    ({db,auth,params,body,requestId}) => marketMutation(db,'SELECT public.market_moderate_tailor_content($1,$2,$3,$4,$5,$6) AS data',
      [auth.userId,params.id,kind,body.status,body.reason,requestId]));
  }
}
