import { Router } from 'express';
import { z } from 'zod';
import { ConflictError, ForbiddenError, NotFoundError, ServiceUnavailableError, ValidationError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import type { createAuthenticateMiddleware } from '../../middleware/authenticate.js';
import { id, page, pageSchema, pagination, record, route, routeAuthentication } from '../identity/http.js';
import { bucketClient, cadBucket, deleteObject } from '../identity/storage.js';
import { marketMutation } from '../marketplace/repository.js';
import { CadError, planMarker, validateMarker, type PatternDocument } from './engine/index.js';
import { exportSettings, previewCadExport, renderCadExport } from './exports/render.js';
import { access, cadProjectScope as scope, readCadRevision } from './projects.js';

const tag = 'CAD';
const path = '/cad';
const coordinate = z.number().min(-100_000).max(100_000);
const fabricSchema = z.strictObject({
  material:z.string().min(1).max(64).regex(/^[a-zA-Z][a-zA-Z0-9_]*$/), widthMm:z.number().min(50).max(5_000),lengthMm:z.number().min(1).max(100_000).optional(),
  selvageMm:z.number().min(0).max(250),spacingMm:z.number().min(0.5).max(50),endMarginMm:z.number().min(0).max(100),
  directional:z.boolean(),fold:z.enum(['open','left','right']),crossGrain:z.boolean().optional(),
  defects:z.array(z.strictObject({ minX:coordinate,maxX:coordinate,minY:coordinate,maxY:coordinate })).max(12).optional(),
});
const placement = z.strictObject({
  instanceId:z.string().min(1).max(70),x:coordinate,y:coordinate,
  angle:z.union([z.literal(0),z.literal(90),z.literal(180),z.literal(270)]),mirrored:z.boolean(),locked:z.boolean().optional(),
});
const markerSettings = z.strictObject({
  fabric:fabricSchema,seed:z.number().int().min(0).max(2**32-1).optional(),improve:z.boolean().optional(),
  locked:z.array(placement).max(40).optional(),
});

const markerJoin = 'FROM public.cad_marker_jobs j JOIN public.cad_project_versions v ON v.id=j.revision_id JOIN public.cad_projects p ON p.id=v.cad_project_id';
const exportJoin = 'FROM public.cad_exports j JOIN public.cad_project_versions v ON v.id=j.cad_project_version_id JOIN public.cad_projects p ON p.id=v.cad_project_id';
const jobStatus = `CASE WHEN j.status IN ('queued','processing') AND public.cad_job_failed(j.queue_id) THEN 'failed' ELSE j.status END`;
const exportProjection = `j.id,v.id AS "revisionId",j.export_format AS format,${jobStatus} AS status,j.artifact_metadata AS artifact,j.created_at AS "createdAt"`;

function translate(cause: unknown): never {
  if (!(cause instanceof CadError)) throw cause;
  throw new ValidationError([{ path:cause.entityId ?? 'fabric', message:cause.message }], cause.message);
}

export function createCadProcessingRouter(authenticate: ReturnType<typeof createAuthenticateMiddleware>, dbOverride?: DatabaseClient | null) {
  const router = Router();
  routeAuthentication.set(router,authenticate());
  route(router,dbOverride,{method:'post',path:path+'/projects/:id/nesting',title:'Queue contour-based marker planning',tag,body:markerSettings.extend({revisionId:id}),
    idempotency:true,sensitive:true,status:202},async ({db,auth,params,body,request,requestId}) => {
    const {revisionId,...settings}=body;
    await access(db,auth,'cad.projects.write');
    const revision=await readCadRevision(db,auth,params.id!,revisionId);
    if (!revision) throw new NotFoundError();
    try {
      const document=(revision.content as {document:PatternDocument}).document;
      const preflight=validateMarker(document,settings.fabric,settings.locked??[]);
      if (preflight.issues.some(({code})=>code!=='UNPLACED')) throw new CadError('INVALID_INPUT','Locked placements contain fabric or spacing errors.');
    } catch (cause) { translate(cause); }
    return marketMutation(db,'SELECT public.cad_enqueue($1,$2,$3,$4,$5,$6,$7,$8) AS data',
      [auth.userId,auth.activeOrganizationId??null,params.id,revisionId,id.parse(request.header('Idempotency-Key')),'marker',settings,requestId]);
  });
  route(router,dbOverride,{method:'get',path:path+'/projects/:id/nesting',title:'List marker jobs for one saved CAD revision',tag,
    query:pagination.extend({revisionId:id}),output:pageSchema},({db,auth,params,query})=>
    access(db,auth).then((keys)=>page(db,`SELECT j.id,${jobStatus} AS status,j.created_at AS "createdAt",
      j.settings#>>'{fabric,material}' AS material
      ${markerJoin} WHERE ${scope} AND p.id=$3 AND v.id=$4 AND ($5::uuid IS NULL OR j.id>$5) ORDER BY j.id LIMIT $6`,
      [...keys,params.id,query.revisionId,query.cursor??null],query.limit)));
  route(router,dbOverride,{method:'get',path:path+'/nesting/:id',title:'Read marker job state and results',tag},async ({db,auth,params}) =>
    record(db,`SELECT j.id,j.revision_id AS "revisionId",${jobStatus} AS status,j.settings,j.layout,
      (SELECT jsonb_build_object('id',m.id,'version',m.version_number) FROM public.cad_marker_versions m
       WHERE m.job_id=j.id ORDER BY m.version_number DESC LIMIT 1) AS "latestVersion" ${markerJoin}
      WHERE ${scope} AND j.id=$3`,[...await access(db,auth),params.id]));
  route(router,dbOverride,{method:'post',path:path+'/nesting/:id/validate',title:'Independently validate manually placed marker pieces',tag,
    body:z.strictObject({placements:z.array(placement).max(40)}),sensitive:true},async ({db,auth,params,body}) => {
    const source=await record(db,`SELECT j.settings,v.revision_content AS content ${markerJoin}
      WHERE ${scope} AND j.id=$3`,[...await access(db,auth),params.id]);
    try {
      return validateMarker((source.content as {document:PatternDocument}).document,markerSettings.parse(source.settings).fabric,body.placements);
    } catch (cause) { translate(cause); }
  });
  route(router,dbOverride,{method:'get',path:path+'/nesting/:id/versions',title:'List immutable marker revisions',tag,query:pagination,output:pageSchema},
    async ({db,auth,params,query})=>page(db,`SELECT m.id,m.version_number AS version,m.checksum,m.created_at AS "createdAt"
      ${markerJoin} JOIN public.cad_marker_versions m ON m.job_id=j.id
      WHERE ${scope} AND j.id=$3 AND ($4::uuid IS NULL OR m.id>$4) ORDER BY m.id LIMIT $5`,
      [...await access(db,auth),params.id,query.cursor??null],query.limit));
  route(router,dbOverride,{method:'get',path:path+'/nesting/:id/versions/:versionId',title:'Read an immutable marker revision',tag},
    async ({db,auth,params})=>record(db,`SELECT m.id,m.version_number AS version,m.parent_id AS "parentId",m.checksum,m.layout
       ${markerJoin} JOIN public.cad_marker_versions m ON m.job_id=j.id WHERE ${scope} AND j.id=$3 AND m.id=$4`,
       [...await access(db,auth),params.id,params.versionId]));
  route(router,dbOverride,{method:'post',path:path+'/nesting/:id/versions',title:'Revalidate and save a marker revision',tag,status:201,idempotency:true,sensitive:true,
    body:z.strictObject({parentId:id.nullable(),placements:z.array(placement).max(40)})},async ({db,auth,params,request,requestId,body})=>{
    const source=await record(db,`SELECT j.settings,v.revision_content AS content ${markerJoin}
      WHERE ${scope} AND j.id=$3 AND j.status='completed'`,[...await access(db,auth,'cad.projects.write'),params.id]);
    try {
      const layout=validateMarker((source.content as {document:PatternDocument}).document,markerSettings.parse(source.settings).fabric,body.placements);
      if (!layout.valid) throw new CadError('INVALID_GEOMETRY','Resolve marker validation issues before saving.');
      return marketMutation(db,'SELECT public.cad_save_marker_version($1,$2,$3,$4,$5,$6,$7,$8) AS data',
        [auth.userId,auth.activeOrganizationId??null,params.id,body.parentId,id.parse(request.header('Idempotency-Key')),body,layout,requestId]);
    } catch(cause) { translate(cause); }
  });
  route(router,dbOverride,{method:'get',path:'/studio/orders/:id/garments/:garmentId/cad-estimates',title:'List saved CAD planning estimates for a garment',tag,
    query:pagination,output:pageSchema},async ({db,auth,params,query})=>
    page(db,`SELECT m.id,p.title,j.settings#>>'{fabric,material}' AS material,
       (m.layout->>'requiredLengthMm')::float8 AS "requiredLengthMm",m.version_number AS "markerVersion",
       v.version_number AS "projectVersion"
      ${markerJoin} JOIN public.cad_marker_versions m ON m.job_id=j.id
      WHERE ${scope} AND p.tailoring_order_id=$3 AND p.cad_garment_id=$4 AND v.version_number=p.current_version
        AND m.version_number=(SELECT max(latest.version_number) FROM public.cad_marker_versions latest WHERE latest.job_id=j.id)
        AND ($5::uuid IS NULL OR m.id>$5) ORDER BY m.id LIMIT $6`,
        [...await access(db,auth),params.id,params.garmentId,query.cursor??null],query.limit));
  route(router,dbOverride,{method:'post',path:path+'/projects/:id/export-preview',title:'Preview the PDF sheet grid and true-scale SVG extent',tag,
    body:exportSettings.safeExtend({revisionId:id}),sensitive:true},async ({db,auth,params,body})=>{
    if (body.purpose==='production') throw new ForbiddenError('Production cutting requires an approved garment and a validated revision.');
    const {revisionId,...settings}=body;
    const revision=await readCadRevision(db,auth,params.id!,revisionId);
    if (!revision) throw new NotFoundError();
    try {
      return previewCadExport({document:(revision.content as {document:PatternDocument}).document},settings);
    } catch (cause) { translate(cause); }
  });
  route(router,dbOverride,{method:'post',path:path+'/projects/:id/exports',title:'Queue an immutable true-scale evaluation export',tag,
    body:exportSettings.safeExtend({revisionId:id}),idempotency:true,sensitive:true,status:202},async ({db,auth,params,body,request,requestId}) => {
    if (body.purpose==='production') throw new ForbiddenError('Production cutting requires an approved garment and a validated revision.');
    const {revisionId,...settings}=body;
    return marketMutation(db,'SELECT public.cad_enqueue($1,$2,$3,$4,$5,$6,$7,$8) AS data',
      [auth.userId,auth.activeOrganizationId??null,params.id,revisionId,id.parse(request.header('Idempotency-Key')),'export',settings,requestId]);
  });
  route(router,dbOverride,{method:'get',path:path+'/projects/:id/exports',title:'List exports for an authorized CAD project',tag,query:pagination,output:pageSchema},
    async ({db,auth,params,query}) => page(db,`SELECT ${exportProjection} ${exportJoin}
      WHERE ${scope} AND p.id=$3 AND ($4::uuid IS NULL OR j.id>$4) AND j.job_settings IS NOT NULL ORDER BY j.id LIMIT $5`,
    [...await access(db,auth),params.id,query.cursor??null],query.limit));
  route(router,dbOverride,{method:'get',path:path+'/exports/:id',title:'Read authorized CAD export state',tag},async ({db,auth,params}) =>
    record(db,`SELECT ${exportProjection} ${exportJoin} WHERE ${scope} AND j.id=$3 AND j.job_settings IS NOT NULL`,[...await access(db,auth),params.id]));
  route(router,dbOverride,{method:'get',path:path+'/exports/:id/download',title:'Sign a short-lived private CAD evaluation download',tag,sensitive:true},async ({db,auth,params}) => {
    const entry=await record(db,`SELECT j.storage_path AS path,j.status ${exportJoin}
      WHERE ${scope} AND j.id=$3 AND j.job_settings IS NOT NULL`,[...await access(db,auth),params.id]);
    if (entry.status!=='completed'||typeof entry.path!=='string') throw new ConflictError('The CAD export is still unavailable.');
    const expiresIn=60;
    const {data,error}=await bucketClient(cadBucket).createSignedUrl(entry.path,expiresIn,{download:'tailorpath-evaluation.'+(entry.path.endsWith('.svg')?'svg':'pdf')});
    if (error||!data) throw new ServiceUnavailableError('CAD export storage is unavailable.');
    return {url:data.signedUrl,expiresIn};
  });
  for (const [section,kind] of [['nesting','marker'],['exports','export']] as const) {
    route(router,dbOverride,{method:'post',path:path+'/'+section+'/:id/cancel',title:'Cancel a pending CAD '+kind+' job',tag,sensitive:true},
      ({db,auth,params,requestId}) => marketMutation(db,'SELECT public.cad_cancel_job($1,$2,$3,$4,$5) AS data',
        [auth.userId,auth.activeOrganizationId??null,params.id,kind,requestId]));
  }
  return router;
}

interface JobSource { settings: unknown; document: PatternDocument; revisionId: string; checksum: string; savedAt: Date | string }

export async function processCadMarker(db:DatabaseClient, jobId:string) {
  const {rows:[source]}=await db.query<JobSource>(`WITH current AS (
    UPDATE public.cad_marker_jobs j SET status='processing' FROM public.cad_project_versions v JOIN public.cad_projects p ON p.id=v.cad_project_id
    WHERE j.id=$1 AND j.revision_id=v.id AND p.deleted_at IS NULL AND j.status IN ('queued','processing')
    RETURNING j.settings,v.revision_content->'document' AS document
  ) SELECT * FROM current`,[jobId]);
  if (!source) return;
  try {
    const {fabric,...settings}=markerSettings.parse(source.settings);
    const deadline=performance.now()+2_000;
    const result=planMarker(source.document,fabric,{...settings,cancelled:()=>performance.now()>deadline});
    await db.query(`UPDATE public.cad_marker_jobs SET status='completed',layout=$2,completed_at=now()
      WHERE id=$1 AND status='processing'`,[jobId,result]);
  } catch (cause) {
    if (!(cause instanceof CadError)) throw cause;
    await db.query("UPDATE public.cad_marker_jobs SET status='failed',completed_at=now() WHERE id=$1 AND status='processing'",[jobId]);
  }
}

export async function processCadExport(db:DatabaseClient, jobId:string) {
  const {rows:[source]}=await db.query<JobSource>(`WITH current AS (
    UPDATE public.cad_exports j SET status='processing' FROM public.cad_project_versions v JOIN public.cad_projects p ON p.id=v.cad_project_id
    WHERE j.id=$1 AND j.cad_project_version_id=v.id AND p.deleted_at IS NULL AND j.status IN ('queued','processing') AND j.job_settings IS NOT NULL
    RETURNING j.job_settings AS settings,v.revision_content->'document' AS document,v.id AS "revisionId",v.content_checksum AS checksum,v.created_at AS "savedAt"
  ) SELECT * FROM current`,[jobId]);
  if (!source) return;
  try {
    const settings=exportSettings.parse(source.settings);
    const artifact=await renderCadExport({...source,savedAt:new Date(source.savedAt).toISOString()},settings);
    const path='evaluation/'+source.revisionId+'/'+jobId+(settings.format==='svg'?'.svg':'.pdf');
    const bucket=bucketClient(cadBucket);
    const {error}=await bucket.upload(path,artifact.bytes,{contentType:artifact.mime,upsert:false,cacheControl:'0'});
    if (error && !await bucket.exists(path).then(({data,error}) => data===true&&!error)) throw new ServiceUnavailableError('CAD export storage is unavailable.');
    const published=await db.query(`UPDATE public.cad_exports SET status='completed',storage_path=$2,artifact_metadata=$3,completed_at=now()
      WHERE id=$1 AND status='processing' RETURNING id`,[jobId,path,{pages:artifact.pages,sheetMm:artifact.sheetMm,mime:artifact.mime}]);
    if (!published.rows.length) {
      const status=(await db.query<{status:string}>('SELECT status FROM public.cad_exports WHERE id=$1',[jobId])).rows[0]?.status;
      if (status==='cancelled') await deleteObject(cadBucket,path);
    }
  } catch(cause) {
    if (!(cause instanceof CadError)) throw cause;
    await db.query("UPDATE public.cad_exports SET status='failed',completed_at=now() WHERE id=$1 AND status='processing'",[jobId]);
  }
}
