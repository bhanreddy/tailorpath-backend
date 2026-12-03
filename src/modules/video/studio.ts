import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { id,page,pageSchema,pagination,record,route } from '../identity/http.js';
import { marketMutation } from '../marketplace/repository.js';
import { decision,draft,profile } from './contracts.js';

const tag='Creator publishing';
const projection=`v.id,v.title,v.caption,v.description,v.hashtags,v.category,v.language,v.audience,v.comments_enabled AS "commentsEnabled",
 v.rights_confirmed_at IS NOT NULL AS "confirmRights",v.version,v.processing_status AS processing,v.moderation_status AS status,v.duration_seconds AS duration`;

export function mountCreatorStudio(router:Router,dbOverride?:DatabaseClient|null) {
  route(router,dbOverride,{method:'get',path:'/creator/profile',title:'Read your creator profile and publishing permission',tag},
    ({db,auth})=>record(db,`SELECT public.video_can_publish($1,$2) AS allowed,c.id,c.handle,c.display_name AS "displayName",c.bio,c.specialties
      FROM (SELECT $1::uuid AS user_id) owner LEFT JOIN public.creator_profiles c ON c.user_id=owner.user_id`,
      [auth.userId,auth.activeOrganizationId]));
  route(router,dbOverride,{method:'patch',path:'/creator/profile',title:'Create or update verified creator identity',tag,body:profile,sensitive:true},
    ({db,auth,body,requestId})=>marketMutation(db,'SELECT public.video_creator_save($1,$2,$3,$4) AS data',
      [auth.userId,auth.activeOrganizationId,body,requestId]));
  route(router,dbOverride,{method:'get',path:'/creator/videos',title:'List drafts and published videos in your creator workspace',tag,query:pagination,output:pageSchema},
    ({db,auth,query})=>page(db,`SELECT ${projection} FROM public.videos v JOIN public.creator_profiles c ON c.id=v.creator_id
      WHERE c.user_id=$1 AND v.organization_id IS NOT DISTINCT FROM $2 AND v.deleted_at IS NULL
      AND ($3::uuid IS NULL OR (v.created_at,v.id)<(SELECT created_at,id FROM public.videos WHERE id=$3 AND creator_id=c.id))
      ORDER BY v.created_at DESC,v.id DESC LIMIT $4`,[auth.userId,auth.activeOrganizationId,query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'get',path:'/creator/videos/:id',title:'Read your editable video and its latest state',tag},
    ({db,auth,params})=>record(db,`SELECT ${projection},(SELECT reason FROM public.video_state_history h
      WHERE h.video_id=v.id AND h.domain='publication' AND h.reason IS NOT NULL ORDER BY h.id DESC LIMIT 1) AS reason
      FROM public.videos v JOIN public.creator_profiles c ON c.id=v.creator_id WHERE v.id=$3 AND c.user_id=$1
       AND v.organization_id IS NOT DISTINCT FROM $2 AND v.deleted_at IS NULL`,[auth.userId,auth.activeOrganizationId,params.id]));
  route(router,dbOverride,{method:'post',path:'/creator/videos',title:'Save a video draft',tag,body:draft,idempotency:true,sensitive:true,status:201},
    ({db,auth,body,request,requestId})=>marketMutation(db,'SELECT public.video_edit_draft($1,$2,NULL,$3,$4,$5) AS data',
      [auth.userId,auth.activeOrganizationId,id.parse(request.header('Idempotency-Key')),body,requestId]));
  route(router,dbOverride,{method:'patch',path:'/creator/videos/:id',title:'Save a versioned draft edit',tag,
    body:draft.extend({version:z.number().int().positive()}),idempotency:true,sensitive:true},
    ({db,auth,params,body,request,requestId})=>marketMutation(db,'SELECT public.video_edit_draft($1,$2,$3,$4,$5,$6) AS data',
      [auth.userId,auth.activeOrganizationId,params.id,id.parse(request.header('Idempotency-Key')),body,requestId]));

  const command='SELECT public.video_publication_command($1,$2,$3,$4,$5,$6,$7) AS data';
  for (const action of ['submit','unpublish','delete'] as const) {
    route(router,dbOverride,{method:action==='delete' ? 'delete' : 'post',path:'/creator/videos/:id'+(action==='delete' ? '' : '/'+action),
      title:'Creator video '+action,tag,idempotency:true,sensitive:true},
      ({db,auth,params,request,requestId})=>marketMutation(db,command,
        [auth.userId,auth.activeOrganizationId,params.id,id.parse(request.header('Idempotency-Key')),action,null,requestId]));
  }
  route(router,dbOverride,{method:'get',path:'/admin/content/reviews',title:'List videos for moderation or restriction',tag,
    permission:'content.moderate',query:pagination,output:pageSchema},({db,query})=>page(db,`
     SELECT ${projection},c.display_name AS creator,v.created_at AS "createdAt"
     FROM public.videos v JOIN public.creator_profiles c ON c.id=v.creator_id
     WHERE v.deleted_at IS NULL AND v.moderation_status IN ('submitted','under_review','published','restricted')
     AND ($1::uuid IS NULL OR v.id>$1) ORDER BY v.id LIMIT $2`,[query.cursor ?? null],query.limit));
  for (const action of ['review','approve','reject','changes','restrict','remove'] as const) {
    route(router,dbOverride,{method:'post',path:'/admin/content/:id/'+action,title:'Record video moderation action '+action,tag,
      permission:'content.moderate',body:decision,idempotency:true,sensitive:true},
      ({db,auth,params,body,request,requestId})=>marketMutation(db,command,
        [auth.userId,null,params.id,id.parse(request.header('Idempotency-Key')),action,body.reason,requestId]));
  }
}
