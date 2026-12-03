import { createHash } from 'node:crypto';
import type { Router } from 'express';
import { z } from 'zod';
import { env } from '../../config/env.js';
import { ConflictError,NotFoundError,ServiceUnavailableError,UnauthorizedError,ValidationError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { type VideoProvider,providerUid } from '../../integrations/video.js';
import { id,page,pageSchema,pagination,record,result,route } from '../identity/http.js';
import { marketMutation } from '../marketplace/repository.js';
import { upload } from './contracts.js';

const tag='Video media';
const claim=z.object({id,status:z.string(),url:z.string().nullish(),expiresAt:z.string(),provision:z.boolean()});

export function mountMedia(router:Router,dbOverride:DatabaseClient|null|undefined,provider:VideoProvider|null) {
  function configured() {
    if (!provider) throw new ServiceUnavailableError('Video hosting is not configured.');
    return provider;
  }
  route(router,dbOverride,{method:'get',path:'/videos/capabilities',title:'Check video hosting and publishing limits',tag,guest:true},
    ()=>({hosting:!!provider,maxBytes:env.VIDEO_MAX_UPLOAD_BYTES,maxSeconds:env.VIDEO_MAX_SECONDS}));

  route(router,dbOverride,{method:'post',path:'/creator/videos/:id/upload-session',title:'Issue a private resumable upload URL',
    tag,body:upload,idempotency:true,sensitive:true,status:201},async ({db,auth,params,body,request})=>{
    const adapter=configured();
    const pending=claim.parse(await marketMutation(db,'SELECT public.video_begin_upload($1,$2,$3,$4,$5,$6,$7,$8) AS data',
      [auth.userId,auth.activeOrganizationId,params.id,id.parse(request.header('Idempotency-Key')),body.bytes,body.mime,body.fingerprint,env.VIDEO_MAX_SECONDS]));
    if (!pending.provision) return {id:pending.id,status:pending.status,url:pending.url,expiresAt:pending.expiresAt};
    // The DB reservation commits before contacting the provider; a retry cannot create another billable session.
    const media=await adapter.createUpload({bytes:body.bytes,expiresAt:pending.expiresAt,maxSeconds:env.VIDEO_MAX_SECONDS,
      creatorId:auth.userId,sessionId:pending.id});
    try {
      return await result(db,'SELECT public.video_finish_provision($1,$2,$3,$4) AS data',[auth.userId,pending.id,media.uid,media.url]);
    } catch(error) {
      // A transport failure may hide a committed attachment. Only delete when the DB explicitly rejected it.
      if (error instanceof NotFoundError) await adapter.delete(media.uid).catch(()=>{});
      throw error;
    }
  });
  route(router,dbOverride,{method:'get',path:'/creator/videos/:id/upload-session',title:'Recover your active upload session',tag},
    ({db,auth,params})=>result(db,'SELECT public.video_upload_state($1,$2,$3) AS data',[auth.userId,auth.activeOrganizationId,params.id]));
  route(router,dbOverride,{method:'delete',path:'/creator/videos/:id/upload-session',title:'Cancel your upload and queue cleanup',tag,sensitive:true},
    ({db,auth,params,requestId})=>marketMutation(db,'SELECT public.video_cancel_upload($1,$2,$3,$4) AS data',
      [auth.userId,auth.activeOrganizationId,params.id,requestId]));
  route(router,dbOverride,{method:'post',path:'/webhooks/media-provider',title:'Queue verified Cloudflare Stream reconciliation',tag,guest:true,status:202},
    async ({db,request})=>{
      const body=request.rawBody;
      if (!body || !configured().verifyWebhook(body,request.header('Webhook-Signature') ?? '')) {
        throw new UnauthorizedError('Invalid media webhook signature.');
      }
      let event:unknown;
      try { event=JSON.parse(body.toString('utf8')); }
      catch { throw new ValidationError([{path:'body',message:'Invalid webhook JSON.'}]); }
      const {uid}=z.object({uid:providerUid,status:z.object({state:z.string()})}).parse(event);
      return result(db,'SELECT jsonb_build_object(\'accepted\',public.video_receive_event($1,$2)) AS data',
        [createHash('sha256').update(body).digest('hex'),uid]);
    });

  route(router,dbOverride,{method:'get',path:'/videos/:id/playback',title:'Get a short-lived signed stream after checking visibility',tag,
    guest:true,optionalAuth:true},async ({db,auth,params,response})=>{
    response.set('Cache-Control','private, no-store');
    const asset=await record(db,`SELECT m.provider_asset_id AS uid FROM public.video_media m
      WHERE m.video_id=$1 AND public.video_visible($1,$2)`,[params.id,auth?.userId ?? null]);
    return configured().playback(providerUid.parse(asset.uid));
  });
  route(router,dbOverride,{method:'get',path:'/creator/videos/:id/preview',title:'Preview your processed draft',tag,sensitive:true},
    async ({db,auth,params})=>{
      const asset=await record(db,`SELECT m.provider_asset_id AS uid FROM public.video_media m JOIN public.videos v ON v.id=m.video_id
        JOIN public.creator_profiles c ON c.id=v.creator_id WHERE v.id=$1 AND c.user_id=$2 AND v.organization_id IS NOT DISTINCT FROM $3
          AND public.video_can_publish($2,$3) AND v.processing_status='ready' AND v.deleted_at IS NULL
          AND m.managed_provider='cloudflare' AND m.provider_deleted_at IS NULL`,[params.id,auth.userId,auth.activeOrganizationId]);
      return configured().playback(providerUid.parse(asset.uid));
    });
  route(router,dbOverride,{method:'get',path:'/admin/content/:id/preview',title:'Preview managed media for moderation',tag,
    permission:'content.moderate',sensitive:true},async ({db,auth,params})=>{
      const asset=await record(db,`SELECT m.provider_asset_id AS uid,c.user_id FROM public.video_media m JOIN public.videos v ON v.id=m.video_id
        JOIN public.creator_profiles c ON c.id=v.creator_id WHERE v.id=$1 AND v.processing_status='ready' AND v.deleted_at IS NULL
          AND m.managed_provider='cloudflare' AND m.provider_deleted_at IS NULL`,[params.id]);
      if (asset.user_id===auth.userId) throw new ConflictError('Open your own video from Creator Studio.');
      return configured().playback(providerUid.parse(asset.uid));
    });
  route(router,dbOverride,{method:'get',path:'/admin/media/jobs',title:'Inspect media reconciliation and cleanup jobs',tag,
    permission:'content.moderate',query:pagination,output:pageSchema},({db,auth,query})=>page(db,
    'SELECT * FROM public.video_admin_media_jobs($1,$2,$3)',[auth.userId,query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'post',path:'/admin/media/jobs/:id/retry',title:'Requeue a failed video media job',tag,
    permission:'content.moderate',sensitive:true},({db,auth,params,requestId})=>result(db,
    'SELECT public.video_retry_media_job($1,$2,$3) AS data',[auth.userId,params.id,requestId]));

}
