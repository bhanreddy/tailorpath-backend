import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { id,page,pageSchema,pagination,record,result,route,rows } from '../identity/http.js';
import { marketMutation } from '../marketplace/repository.js';
import { text } from './contracts.js';

const tag='Video operations';
const product=z.strictObject({productId:id,second:z.number().int().min(0).max(599).optional()});
const products=`SELECT t.product_id AS id,p.title,p."imageId",t.timestamp_seconds AS second,
    (SELECT min(o.unit_price_minor)::text FROM public.market_offers o WHERE o.product_id=p.id AND o.in_stock) AS "priceMinor",
    EXISTS(SELECT 1 FROM public.market_offers o WHERE o.product_id=p.id AND o.in_stock) AS "inStock"
  FROM public.tagged_products t JOIN public.market_product_cards p ON p.id=t.product_id WHERE t.video_id=$1
  ORDER BY t.timestamp_seconds NULLS LAST,t.product_id LIMIT 5`;
const report=z.strictObject({targetType:z.enum(['video','comment']),targetId:id,
  reason:z.enum(['copyright','spam','harassment','unsafe','misleading','privacy','other']),details:text(1000).optional()});

export function mountVideoOperations(router:Router,dbOverride?:DatabaseClient|null) {
  route(router,dbOverride,{method:'post',path:'/videos/:id/watch',title:'Record bounded cumulative active playback',tag,
    body:z.strictObject({sessionId:id,seconds:z.number().int().min(0).max(600)})},
    ({db,auth,params,body})=>marketMutation(db,'SELECT public.video_watch_progress($1,$2,$3,$4) AS data',
      [auth.userId,params.id,body.sessionId,body.seconds]));
  route(router,dbOverride,{method:'get',path:'/videos/history',title:'List your viewing history',tag,
    query:pagination,output:pageSchema},({db,auth,query})=>page(db,`SELECT w.id,v.id AS "videoId",v.title,w.watched_seconds AS "seconds",
      w.started_at AS "startedAt" FROM public.video_watch_sessions w JOIN public.videos v ON v.id=w.video_id
      WHERE w.user_id=$1 AND w.watched_seconds>0 AND w.started_at>now()-interval '30 days' AND public.video_visible(w.video_id,$1)
      AND ($2::uuid IS NULL OR (w.started_at,w.id)<(SELECT started_at,id FROM public.video_watch_sessions WHERE id=$2 AND user_id=$1))
      ORDER BY w.started_at DESC,w.id DESC LIMIT $3`,[auth.userId,query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'delete',path:'/videos/history',title:'Clear your video viewing history',tag,sensitive:true},
    ({db,auth})=>result(db,'SELECT public.video_clear_history($1) AS data',[auth.userId]));
  route(router,dbOverride,{method:'get',path:'/videos/:id/products',title:'Read available marketplace references on a visible video',tag,
    guest:true,optionalAuth:true},async ({db,auth,params,response})=>{
    response.set('Cache-Control','private, no-store');
    await record(db,'SELECT id FROM public.videos WHERE id=$1 AND public.video_visible(id,$2)',[params.id,auth?.userId ?? null]);
    return {items:await rows(db,products,[params.id])};
  });
  route(router,dbOverride,{method:'post',path:'/videos/:id/product-click',title:'Record a verified video product referral',tag,
    body:z.strictObject({productId:id}),sensitive:true},({db,auth,params,body})=>result(db,
      'SELECT public.video_product_click($1,$2,$3) AS data',[auth.userId,params.id,body.productId]));
  route(router,dbOverride,{method:'get',path:'/creator/videos/:id/products',title:'Read your editable video’s product references',tag},
    async ({db,auth,params})=>{
      await record(db,`SELECT v.id FROM public.videos v JOIN public.creator_profiles c ON c.id=v.creator_id
        WHERE v.id=$1 AND c.user_id=$2 AND v.organization_id IS NOT DISTINCT FROM $3 AND v.deleted_at IS NULL`,
        [params.id,auth.userId,auth.activeOrganizationId]);
      return {items:await rows(db,products,[params.id])};
    });
  for (const [method,enabled] of [['post',true],['delete',false]] as const) {
    route(router,dbOverride,{method,path:'/creator/videos/:id/products',title:'Set video product reference '+enabled,tag,body:product,sensitive:true},
      ({db,auth,params,body,requestId})=>marketMutation(db,'SELECT public.video_change_tag($1,$2,$3,$4,$5,$6,$7) AS data',
        [auth.userId,auth.activeOrganizationId,params.id,body.productId,enabled,body.second ?? null,requestId]));
  }
  const kind=z.enum(['store','tailor','service','cad']);
  const refs=`SELECT x.id,x.kind,x.title,x.review FROM public.video_references r
      JOIN public.video_reference_targets x ON x.kind=r.kind AND x.id=r.target_id WHERE r.video_id=$1 ORDER BY x.kind,x.id`;
  route(router,dbOverride,{method:'get',path:'/videos/:id/references',title:'Read eligible public business and Cutting CAD references',tag,
    guest:true,optionalAuth:true},async ({db,auth,params,response})=>{
    response.set('Cache-Control','private, no-store');
    await record(db,'SELECT id FROM public.videos WHERE id=$1 AND public.video_visible(id,$2)',[params.id,auth?.userId ?? null]);
    return {items:await rows(db,refs,[params.id])};
  });
  route(router,dbOverride,{method:'get',path:'/creator/videos/:id/references',title:'Read and search eligible creator video references',tag,
    query:z.object({kind:kind.optional(),q:text(80).optional()})},async ({db,auth,params,query})=>{
    await record(db,`SELECT v.id FROM public.videos v JOIN public.creator_profiles c ON c.id=v.creator_id
      WHERE v.id=$1 AND c.user_id=$2 AND v.organization_id IS NOT DISTINCT FROM $3 AND v.deleted_at IS NULL`,
      [params.id,auth.userId,auth.activeOrganizationId]);
    if (!query.kind) return {items:await rows(db,refs,[params.id])};
    return {items:await rows(db,`SELECT id,kind,title,review FROM public.video_reference_targets WHERE kind=$1
      AND ($2::text IS NULL OR strpos(lower(title),lower($2))>0) ORDER BY title,id LIMIT 15`,[query.kind,query.q ?? null])};
  });
  for (const [method,enabled] of [['post',true],['delete',false]] as const) {
    route(router,dbOverride,{method,path:'/creator/videos/:id/references',title:'Set the public video reference '+enabled,tag,
      body:z.strictObject({kind,targetId:id}),sensitive:true},({db,auth,params,body,requestId})=>marketMutation(db,
      'SELECT public.video_change_reference($1,$2,$3,$4,$5,$6,$7) AS data',
      [auth.userId,auth.activeOrganizationId,params.id,body.kind,body.targetId,enabled,requestId]));
  }
  route(router,dbOverride,{method:'get',path:'/creator/videos/:id/analytics',title:'Read real video engagement and order-line referral counts',tag},
    ({db,auth,params})=>record(db,`SELECT v.id,v.like_count AS likes,v.save_count AS saves,v.comment_count AS comments,
      (SELECT count(DISTINCT (w.user_id,(w.started_at AT TIME ZONE 'UTC')::date))::int FROM public.video_watch_sessions w
       WHERE w.video_id=v.id AND w.started_at>now()-interval '30 days' AND w.watched_seconds>=least(3,v.duration_seconds)) AS views,
      (SELECT COALESCE(sum(w.watched_seconds),0)::text FROM public.video_watch_sessions w WHERE w.video_id=v.id
        AND w.started_at>now()-interval '30 days') AS "watchSeconds",
      (SELECT count(*)::int FROM public.video_product_clicks k WHERE k.video_id=v.id AND k.clicked_at>now()-interval '30 days') AS "productClicks",
      (SELECT count(*)::int FROM public.video_order_attribution a WHERE a.video_id=v.id AND a.recorded_at>now()-interval '30 days') AS "orderLines",
      (SELECT count(*)::int FROM public.video_attribution_line_status a WHERE a.video_id=v.id AND a.recorded_at>now()-interval '30 days'
        AND a.remaining_order_value_minor>0) AS "completedOrderLines",
      (SELECT count(*)::int FROM public.video_attribution_line_status a WHERE a.video_id=v.id AND a.recorded_at>now()-interval '30 days'
        AND (a.processed_line_refund_minor>0 OR a.has_unallocated_refund)) AS "refundedOrderLines"
      FROM public.videos v JOIN public.creator_profiles c ON c.id=v.creator_id
      WHERE v.id=$1 AND c.user_id=$2 AND v.organization_id IS NOT DISTINCT FROM $3 AND v.deleted_at IS NULL`,
      [params.id,auth.userId,auth.activeOrganizationId]));
  route(router,dbOverride,{method:'post',path:'/video-reports',title:'Report a visible video or comment including copyright',tag,
    body:report,idempotency:true,sensitive:true,status:201},({db,auth,request,body})=>marketMutation(db,
      'SELECT public.video_report($1,$2,$3,$4,$5,$6) AS data',
      [auth.userId,body.targetType,body.targetId,body.reason,body.details ?? null,id.parse(request.header('Idempotency-Key'))]));
  route(router,dbOverride,{method:'get',path:'/admin/content-reports',title:'List reported video content for review',tag,
    permission:'content.moderate',query:pagination,output:pageSchema},({db,query})=>page(db,`SELECT id,target_type AS "targetType",
      target_id AS "targetId",reason_code AS reason,details,status,created_at AS "createdAt" FROM public.content_reports
     WHERE target_type IN ('video','comment') AND status IN ('open','under_review') AND ($1::uuid IS NULL OR id>$1)
     ORDER BY id LIMIT $2`,[query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'patch',path:'/admin/content-reports/:id',title:'Record a moderation decision on a video or comment report',tag,
    permission:'content.moderate',body:z.strictObject({status:z.enum(['under_review','action_taken','dismissed']),note:text(600)}),sensitive:true},
    ({db,auth,params,body,requestId})=>marketMutation(db,'SELECT public.video_review_report($1,$2,$3,$4,$5) AS data',
      [auth.userId,params.id,body.status,body.note,requestId]));
  route(router,dbOverride,{method:'patch',path:'/admin/video-publisher-policy',title:'Enable or disable a publisher type',tag,sensitive:true,
    permission:'platform.admin',body:z.strictObject({publisherType:text(40),enabled:z.boolean()})},
    ({db,auth,body,requestId})=>marketMutation(db,'SELECT public.video_set_publisher_policy($1,$2,$3,$4) AS data',
      [auth.userId,body.publisherType,body.enabled,requestId]));
}
