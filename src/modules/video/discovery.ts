import { createHash } from 'node:crypto';
import type { Router } from 'express';
import { z } from 'zod';
import { ValidationError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { id,page,pageSchema,pagination,record,route,rows } from '../identity/http.js';
import { browse,categories } from './contracts.js';

const tag='Video discovery';
const optional={guest:true,optionalAuth:true} as const;
const videoColumns=`v.id,v.title,v.caption,v.category,v.language,v.hashtags,v.audience,v.duration_seconds AS duration,v.published_at AS "publishedAt",
      v.comments_enabled AS "commentsEnabled",v.like_count AS likes,v.save_count AS saves,v.comment_count AS comments,
      jsonb_build_object('id',c.id,'handle',c.handle,'name',c.display_name) AS creator,
      EXISTS(SELECT 1 FROM public.video_likes k WHERE k.video_id=v.id AND k.user_id=$1) AS liked,
      EXISTS(SELECT 1 FROM public.video_saves s WHERE s.video_id=v.id AND s.user_id=$1) AS saved,
      EXISTS(SELECT 1 FROM public.creator_follows f WHERE f.creator_id=c.id AND f.follower_user_id=$1) AS following`;
const cursor=z.object({id,rank:z.number().int().min(0).max(100),published:z.iso.datetime(),anchor:z.iso.datetime(),scope:z.string()});
const querySchema=browse.extend({cursor:z.string().max(380).optional(),
  referenceKind:z.enum(['store','tailor','service','cad']).optional(),referenceId:id.optional()})
  .refine(query=>Boolean(query.referenceKind)===Boolean(query.referenceId),{message:'Provide both fields for a reference filter.'});

export function mountVideoDiscovery(router:Router,dbOverride?:DatabaseClient|null) {
  route(router,dbOverride,{method:'get',path:'/videos/categories',title:'List video topics',tag,guest:true,publicMaxAge:300},
    ()=>({items:Object.entries(categories).map(([code,label])=>({code,label}))}));
  for (const kind of ['feed','following','search','saved'] as const) {
    route(router,dbOverride,{method:'get',path:'/videos/'+kind,title:'Read '+kind+' videos',tag,...optional,query:querySchema},
      async ({db,auth,query,response})=>{
        response.set('Cache-Control','private, no-store');
        if ((kind==='following' || kind==='saved') && !auth) return {items:[],nextCursor:null};
        const filters=[auth?.userId ?? null,query.category ?? null,query.language ?? null,query.q ?? null,query.creatorId ?? null,
          query.productId ?? null,query.organizationId ?? null,kind] as const;
        const scope=createHash('sha256').update(JSON.stringify([filters,query.referenceKind,query.referenceId])).digest('base64url').slice(0,16);
        let previous:z.output<typeof cursor>|null=null;
        if (query.cursor) {
          try { previous=cursor.parse(JSON.parse(Buffer.from(query.cursor,'base64url').toString('utf8'))); }
          catch { throw new ValidationError([{path:'cursor',message:'Restart the video feed.'}]); }
          if (previous.scope!==scope) throw new ValidationError([{path:'cursor',message:'Restart the video feed.'}]);
        }
        const anchor=previous?.anchor ?? new Date().toISOString();
        // The ranking window is carried through pagination. Mutable counters are deliberately kept out of the ordering.
        const items=await rows<{id:string;rank:number;published:string}>(db,`
          WITH preferences AS (SELECT * FROM public.video_creator_preferences WHERE user_id=$1),
          candidates AS (
           SELECT v.id,v.published_at,
            CASE WHEN $8::text='feed' AND $1::uuid IS NOT NULL AND COALESCE(p.personalization_enabled,true) THEN
             2*(v.category=ANY(COALESCE(p.interests,'{}')))::int
              +(v.language=ANY(COALESCE(p.preferred_languages,'{}')))::int
              +3*(f.creator_id IS NOT NULL)::int ELSE 0 END AS rank
           FROM public.videos v JOIN public.creator_profiles c ON c.id=v.creator_id
           LEFT JOIN preferences p ON true
           LEFT JOIN public.creator_follows f ON f.creator_id=c.id AND f.follower_user_id=$1
           WHERE v.moderation_status='published' AND v.processing_status='ready' AND v.deleted_at IS NULL AND v.published_at<=$9
             AND ($2::text IS NULL OR v.category=$2) AND ($3::text IS NULL OR v.language=$3)
             AND ($4::text IS NULL OR v.search_document@@websearch_to_tsquery('simple',$4) OR v.hashtags@>ARRAY[lower(ltrim($4,'#'))])
             AND ($5::uuid IS NULL OR v.creator_id=$5)
             AND ($6::uuid IS NULL OR EXISTS(SELECT 1 FROM public.tagged_products t WHERE t.video_id=v.id AND t.product_id=$6
                AND EXISTS(SELECT 1 FROM public.market_products m WHERE m.id=t.product_id)))
             AND ($7::uuid IS NULL OR v.organization_id=$7)
             AND ($14::text IS NULL OR EXISTS(SELECT 1 FROM public.video_references r
               JOIN public.video_reference_targets target ON target.kind=r.kind AND target.id=r.target_id
               WHERE r.video_id=v.id AND r.kind=$14 AND r.target_id=$15::uuid))
             AND ($8<>'following' OR f.creator_id IS NOT NULL)
             AND ($8<>'saved' OR EXISTS(SELECT 1 FROM public.video_saves s WHERE s.video_id=v.id AND s.user_id=$1))
             AND ($8='saved' OR NOT EXISTS(SELECT 1 FROM public.video_creator_mutes mute WHERE mute.creator_id=c.id AND mute.user_id=$1))
             AND ($8='saved' OR NOT EXISTS(SELECT 1 FROM public.video_hidden h WHERE h.video_id=v.id AND h.user_id=$1))
             AND public.video_visible(v.id,$1)
          ), selected AS (
           SELECT * FROM candidates WHERE $10::int IS NULL OR (rank,published_at,id)<($10,$11::timestamptz,$12::uuid)
           ORDER BY rank DESC,published_at DESC,id DESC LIMIT $13
          )
          SELECT ${videoColumns},s.rank,to_char(s.published_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS published
          FROM selected s JOIN public.videos v ON v.id=s.id JOIN public.creator_profiles c ON c.id=v.creator_id
          ORDER BY s.rank DESC,s.published_at DESC,s.id DESC`,
          [...filters,anchor,previous?.rank ?? null,previous?.published ?? null,previous?.id ?? null,query.limit+1,query.referenceKind ?? null,query.referenceId ?? null]);
        const last=items[query.limit-1];
        const nextCursor=last && items.length>query.limit ? Buffer.from(JSON.stringify({id:last.id,rank:last.rank,
          published:last.published,anchor,scope})).toString('base64url') : null;
        return {items:items.slice(0,query.limit).map(({rank:_rank,published:_published,...item})=>item),nextCursor};
      });
  }
  route(router,dbOverride,{method:'get',path:'/videos/:id',title:'Read a currently visible video',tag,...optional},
    ({db,auth,params,response})=>{
      response.set('Cache-Control','private, no-store');
      return record(db,`SELECT ${videoColumns},v.description,v.organization_id AS "organizationId",v.related_template_id AS "templateId"
        FROM public.videos v JOIN public.creator_profiles c ON c.id=v.creator_id WHERE v.id=$2 AND public.video_visible(v.id,$1)`,
      [auth?.userId ?? null,params.id]);
    });
  route(router,dbOverride,{method:'get',path:'/videos/:id/related',title:'Read related videos by category',tag,...optional,
    query:pagination,output:pageSchema},async ({db,auth,params,query})=>{
      const viewer=auth?.userId ?? null;
      await record(db,'SELECT id FROM public.videos WHERE id=$1 AND public.video_visible(id,$2)',[params.id,viewer]);
      return page(db,`SELECT ${videoColumns} FROM public.videos v JOIN public.creator_profiles c ON c.id=v.creator_id
        WHERE v.id<>$2 AND v.category=(SELECT category FROM public.videos WHERE id=$2)
         AND ($3::uuid IS NULL OR v.id>$3) AND public.video_visible(v.id,$1) ORDER BY v.id LIMIT $4`,
      [viewer,params.id,query.cursor ?? null],query.limit);
    });
  const creatorWhere=`c.handle=$2 AND c.is_active AND c.verification_status='approved' AND p.account_status='active'
    AND NOT public.video_pair_blocked($1,c.user_id)
    AND (public.video_can_publish(c.user_id,NULL) OR EXISTS(
      SELECT 1 FROM public.organization_members member WHERE member.user_id=c.user_id AND member.status='active'
      AND public.video_can_publish(c.user_id,member.organization_id)))`;
  route(router,dbOverride,{method:'get',path:'/creators/:slug',title:'Read a verified public creator profile',tag,...optional,handleParam:true},
    ({db,auth,params,response})=>{
      response.set('Cache-Control','private, no-store');
      return record(db,`SELECT c.id,c.handle,c.display_name AS name,c.bio,c.specialties,c.follower_count AS followers,
        EXISTS(SELECT 1 FROM public.creator_follows f WHERE f.creator_id=c.id AND f.follower_user_id=$1) AS following,
        COALESCE(pref.followers_visible,true) AS "followersVisible"
       FROM public.creator_profiles c JOIN public.profiles p ON p.id=c.user_id
       LEFT JOIN public.video_creator_preferences pref ON pref.user_id=c.user_id WHERE ${creatorWhere}`,
      [auth?.userId ?? null,params.slug]);
    });
  route(router,dbOverride,{method:'get',path:'/creators/:slug/videos',title:'Browse a creator’s eligible published videos',tag,
    ...optional,handleParam:true,query:pagination,output:pageSchema},({db,auth,params,query})=>page(db,`
      SELECT ${videoColumns} FROM public.videos v JOIN public.creator_profiles c ON c.id=v.creator_id JOIN public.profiles p ON p.id=c.user_id
      WHERE ${creatorWhere} AND public.video_visible(v.id,$1) AND ($3::uuid IS NULL OR v.id>$3) ORDER BY v.id LIMIT $4`,
    [auth?.userId ?? null,params.slug,query.cursor ?? null],query.limit));
}
