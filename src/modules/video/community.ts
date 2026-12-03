import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { id,page,pageSchema,pagination,record,result,route,rows } from '../identity/http.js';
import { marketMutation } from '../marketplace/repository.js';
import { category,language,text } from './contracts.js';

const tag='Video community';
const optional={guest:true,optionalAuth:true} as const;
const toggleMethods=[['post',true],['delete',false]] as const;
const preferences=z.strictObject({languages:z.array(language).max(8),interests:z.array(category).max(12),
  personalization:z.boolean(),followersVisible:z.boolean(),followNotifications:z.boolean()});

export function mountVideoCommunity(router:Router,dbOverride?:DatabaseClient|null) {
  route(router,dbOverride,{method:'get',path:'/videos/preferences',title:'Read your feed and community preferences',tag},
    ({db,auth})=>record(db,`SELECT COALESCE(p.preferred_languages,'{}') AS languages,COALESCE(p.interests,'{}') AS interests,
      COALESCE(p.personalization_enabled,true) AS personalization,COALESCE(p.followers_visible,true) AS "followersVisible",
      COALESCE(p.follow_notifications,true) AS "followNotifications" FROM (VALUES ($1::uuid)) a(id)
      LEFT JOIN public.video_creator_preferences p ON p.user_id=a.id`,[auth.userId]));
  route(router,dbOverride,{method:'patch',path:'/videos/preferences',title:'Update your feed and community preferences',tag,
    body:preferences,sensitive:true},({db,auth,body})=>result(db,'SELECT public.video_save_preferences($1,$2) AS data',[auth.userId,body]));
  route(router,dbOverride,{method:'get',path:'/videos/creator-controls',title:'List creator blocks and mutes for your account',tag},
    async ({db,auth})=>({items:await rows(db,`SELECT c.id,c.display_name AS name,'block' AS action
      FROM public.video_user_blocks b JOIN public.creator_profiles c ON c.user_id=b.blocked_user_id WHERE b.user_id=$1
      UNION ALL SELECT c.id,c.display_name,'mute' FROM public.video_creator_mutes m
      JOIN public.creator_profiles c ON c.id=m.creator_id WHERE m.user_id=$1 ORDER BY action,id LIMIT 100`,[auth.userId])}));
  for (const [method,enabled] of toggleMethods) {
    for (const action of ['like','save','hide'] as const) {
      route(router,dbOverride,{method,path:'/videos/:id/'+action,title:'Set video '+action+' '+enabled,tag,sensitive:true},
        ({db,auth,params})=>result(db,'SELECT public.video_viewer_action($1,$2,$3,$4) AS data',[auth.userId,params.id,action,enabled]));
    }
    for (const action of ['follow','mute','block'] as const) {
      route(router,dbOverride,{method,path:'/creators/:id/'+action,title:'Set creator '+action+' '+enabled,tag,sensitive:true},
        ({db,auth,params,requestId})=>result(db,'SELECT public.video_creator_relationship($1,$2,$3,$4,$5) AS data',
          [auth.userId,params.id,action,enabled,requestId]));
    }
    for (const action of ['like','pin'] as const) {
      route(router,dbOverride,{method,path:'/video-comments/:id/'+action,title:'Set comment '+action+' '+enabled,tag,sensitive:true},
        ({db,auth,params,requestId})=>marketMutation(db,'SELECT public.video_comment_command($1,NULL,$2,NULL,$3,$4) AS data',
          [auth.userId,params.id,{action,enabled},requestId]));
    }
  }
  route(router,dbOverride,{method:'get',path:'/videos/:id/comments',title:'Read visible comments and replies',tag,...optional,
    query:pagination.extend({parentId:id.optional()}),output:pageSchema},async ({db,auth,params,query,response})=>{
    response.set('Cache-Control','private, no-store');
    const viewer=auth?.userId ?? null;
    await record(db,'SELECT id FROM public.videos WHERE id=$1 AND public.video_visible(id,$2)',[params.id,viewer]);
    return page(db,`SELECT c.id,c.body,c.pinned,c.created_at AS "createdAt",p.full_name AS author,
        c.user_id=$1 AS own,
        (SELECT count(*)::int FROM public.video_comment_likes l WHERE l.comment_id=c.id) AS likes,
        EXISTS(SELECT 1 FROM public.video_comment_likes l WHERE l.comment_id=c.id AND l.user_id=$1) AS liked,
        (SELECT count(*)::int FROM public.video_comments r JOIN public.profiles rp ON rp.id=r.user_id AND rp.account_status='active'
         WHERE r.parent_comment_id=c.id AND r.moderation_status='published' AND NOT public.video_pair_blocked($1,r.user_id)) AS replies
      FROM public.video_comments c JOIN public.profiles p ON p.id=c.user_id AND p.account_status='active'
      WHERE c.video_id=$2 AND c.parent_comment_id IS NOT DISTINCT FROM $3::uuid AND c.moderation_status='published'
       AND NOT public.video_pair_blocked($1,c.user_id)
       AND ($3::uuid IS NULL OR EXISTS(SELECT 1 FROM public.video_comments parent JOIN public.profiles pp ON pp.id=parent.user_id
        WHERE parent.id=$3 AND parent.moderation_status='published' AND pp.account_status='active' AND NOT public.video_pair_blocked($1,parent.user_id)))
       AND ($4::uuid IS NULL OR (c.pinned,c.created_at,c.id)<(SELECT pinned,created_at,id FROM public.video_comments WHERE id=$4 AND video_id=$2))
      ORDER BY c.pinned DESC,c.created_at DESC,c.id DESC LIMIT $5`,[viewer,params.id,query.parentId ?? null,query.cursor ?? null],query.limit);
  });
  route(router,dbOverride,{method:'post',path:'/videos/:id/comments',title:'Write a video comment or reply',tag,status:201,
    body:z.strictObject({body:text(1000),parentId:id.optional()}),idempotency:true,sensitive:true},
    ({db,auth,params,request,body,requestId})=>marketMutation(db,'SELECT public.video_comment_command($1,$2,NULL,$3,$4,$5) AS data',
      [auth.userId,params.id,id.parse(request.header('Idempotency-Key')),{...body,action:'create'},requestId]));
  route(router,dbOverride,{method:'patch',path:'/video-comments/:id',title:'Edit your comment',tag,
    body:z.strictObject({body:text(1000)}),sensitive:true},
    ({db,auth,params,body,requestId})=>marketMutation(db,'SELECT public.video_comment_command($1,NULL,$2,NULL,$3,$4) AS data',
      [auth.userId,params.id,{...body,action:'edit'},requestId]));
  route(router,dbOverride,{method:'delete',path:'/video-comments/:id',title:'Remove your comment',tag,sensitive:true},
    ({db,auth,params,requestId})=>marketMutation(db,'SELECT public.video_comment_command($1,NULL,$2,NULL,$3,$4) AS data',
      [auth.userId,params.id,{action:'delete'},requestId]));
}
