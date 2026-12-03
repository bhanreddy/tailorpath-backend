import { randomUUID } from 'node:crypto';
import type { Router } from 'express';
import { z } from 'zod';
import { env } from '../../config/env.js';
import { ServiceUnavailableError, ValidationError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { record, route } from '../identity/http.js';
import { bucketClient, catalogBucket, deleteObject, uploadObject, validateFile } from '../identity/storage.js';
import { mediaMeta, mediaOrder } from './contracts.js';
import { marketMutation } from './repository.js';
import { workspace } from './workspaces.js';

const pathShape = z.string().regex(/^[a-f0-9-]{36}\/[a-f0-9-]{36}$/i);

function completeImage(file:ReturnType<typeof validateFile>) {
  const { bytes,contentType }=file;
  if (contentType==='image/png') {
    return bytes.length>=45 && bytes.toString('ascii',12,16)==='IHDR'
      && bytes.readUInt32BE(16)>0 && bytes.readUInt32BE(16)<=12_000
      && bytes.readUInt32BE(20)>0 && bytes.readUInt32BE(20)<=12_000
      && bytes.toString('ascii',bytes.length-8,bytes.length-4)==='IEND';
  }
  if (contentType==='image/jpeg') return bytes.length>16 && bytes.readUInt16BE(bytes.length-2)===0xffd9;
  return bytes.length>=20 && bytes.readUInt32LE(4)+8===bytes.length
    && ['VP8 ','VP8L','VP8X'].includes(bytes.toString('ascii',12,16));
}

async function signedImage(path: unknown, seconds: number, width?: number) {
  const storage = bucketClient(catalogBucket);
  const object = pathShape.parse(path);
  const options = width && env.MARKETPLACE_IMAGE_TRANSFORMS === 'true'
    ? { transform: { width, quality: 80 } } : undefined;
  const { data, error } = await storage.createSignedUrl(object, seconds, options);
  if (error || !data) throw new ServiceUnavailableError('This image is temporarily unavailable.');
  return data.signedUrl;
}

export function mountMarketplaceMedia(publicRoutes: Router, store: DatabaseClient | null | undefined, router: Router) {
  const tag = 'Marketplace media';
  route(publicRoutes, store, { method:'get', path:'/catalog/images/:id', title:'Resolve a published catalog image', guest:true, tag, status:302,responseType:'redirect',
    query: z.object({ size: z.enum(['thumb','detail','full']).default('thumb') }) },
  async ({ db, params, query, response }) => {
    const media = await record(db,`SELECT m.storage_path FROM public.product_media m JOIN public.market_products p ON p.id=m.product_id
      LEFT JOIN public.product_variants v ON v.id=m.variant_id WHERE m.id=$1 AND m.moderation_status='approved'
      AND m.media_type='image' AND (m.variant_id IS NULL OR v.is_active)`,[params.id]);
    const url = await signedImage(media.storage_path, 180, { thumb:480, detail:960, full:1800 }[query.size]);
    response.set('Cache-Control','public, max-age=45, must-revalidate')
      .set('Cross-Origin-Resource-Policy','cross-origin').redirect(302,url);
  });
  for (const admin of [false,true]) {
    const base = admin ? '/admin/catalog/products/:id/media' : '/partner/products/:id/media';
    const access = admin ? { permission:'marketplace.manage' } : {};
    route(router, store, { method:'post', path:`${base}/uploads`, title:'Upload an image for catalog moderation', tag,
      raw:'avatar', query:mediaMeta, status:201, ...access },
    async ({ db, auth, params, query, request, requestId }) => {
      const org = admin ? null : workspace(auth);
      const file = validateFile(request,catalogBucket);
      if (!completeImage(file)) throw new ValidationError([{ path:'file', message:'The image is incomplete.' }]);
      const media = randomUUID();
      const path = `${params.id}/${media}`;
      const args = [auth.userId,org,params.id,media,JSON.stringify(query),requestId];
      await marketMutation(db,'SELECT public.market_media_change($1,$2,$3,$4,\'begin\',$5,$6) AS data',args);
      try {
        await uploadObject(catalogBucket,path,file);
        return await marketMutation(db,'SELECT public.market_media_change($1,$2,$3,$4,\'finish\',$5,$6) AS data',args);
      } catch (error) {
        await marketMutation(db,'SELECT public.market_media_change($1,$2,$3,$4,\'remove\',$5,$6) AS data',args).catch(() => {});
        await deleteObject(catalogBucket,path);
        throw error;
      }
    });
    route(router, store, { method:'patch', path:`${base}/:media`, title:'Set image order, variant, caption and primary image', tag,
      body:mediaOrder,...access },
    ({ db, auth, params, body, requestId }) => marketMutation(db,'SELECT public.market_media_change($1,$2,$3,$4,\'edit\',$5,$6) AS data',
      [auth.userId,admin ? null : workspace(auth),params.id,params.media,JSON.stringify(body),requestId]));
    route(router, store, { method:'delete', path:`${base}/:media`, title:'Remove a catalog image', tag,...access },
      ({ db, auth, params, requestId }) => marketMutation(db,'SELECT public.market_media_change($1,$2,$3,$4,\'remove\',\'{}\',$5) AS data',
        [auth.userId,admin ? null : workspace(auth),params.id,params.media,requestId]));
    route(router, store, { method:'get', path:`${base}/:media/preview`, title:'Open a private catalog image preview',tag,...access },
      async ({ db, auth, params }) => {
        const media = await record(db,`SELECT m.storage_path FROM public.product_media m JOIN public.products p ON p.id=m.product_id
          WHERE m.id=$1 AND m.product_id=$2 AND m.moderation_status IN ('pending','approved','rejected')
          AND ($3::uuid IS NULL OR p.proposed_by_vendor_id=public.market_vendor($4,$3,'marketplace.catalog'))`,
        [params.media,params.id,admin ? null : workspace(auth),auth.userId]);
        return { url: await signedImage(media.storage_path,60), expiresIn:60 };
      });
  }
  for (const decision of ['approve','reject']) {
    route(router, store, { method:'post', path:`/admin/catalog/products/:id/media/:media/${decision}`,
      title:`${decision} a private catalog image`,tag,permission:'marketplace.manage',sensitive:true },
    ({ db, auth, params, requestId }) => marketMutation(db,'SELECT public.market_media_change($1,NULL,$2,$3,$4,\'{}\',$5) AS data',
      [auth.userId,params.id,params.media,decision,requestId]));
  }
}
