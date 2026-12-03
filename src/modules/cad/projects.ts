import { Router } from 'express';
import { z } from 'zod';
import { ConflictError, NotFoundError, ValidationError } from '../../core/errors.js';
import type { AuthContext } from '../../core/express.d.js';
import type { DatabaseClient } from '../../database/pool.js';
import type { createAuthenticateMiddleware } from '../../middleware/authenticate.js';
import { id, page, pageSchema, pagination, record, result, route, routeAuthentication, rows } from '../identity/http.js';
import { marketMutation } from '../marketplace/repository.js';
import { BLOUSE_REQUIREMENTS, CAD_ENGINE_VERSION, CadError, REFERENCE_TEMPLATE, compileTemplate, isFormulaIdentifier, referencePattern, verifyStudioMeasurement, type PatternInput, type TemplateDefinition } from './engine/index.js';

const tag = 'CAD';
const path = '/cad';
const measurement = z.strictObject({ value: z.string().min(1).max(12), unit: z.enum(['mm','cm','in']) });
const identifier = z.string().max(64).refine(isFormulaIdentifier);
const studioRequest = z.strictObject({orderId:id,garmentId:id});
const patternInput = {
  engineVersion: z.string().max(24),
  templateId: id.optional(),
  templateVersion: z.number().int().min(1).max(10_000),
  measurements: z.record(identifier,measurement).refine((entries)=>Object.keys(entries).length<=48),
  parameters: z.record(identifier,z.number()).refine((entries)=>Object.keys(entries).length<=48),
  overrides: z.array(z.strictObject({
    pieceId: identifier, edgeId: identifier, control: z.union([z.literal(0),z.literal(1)]),
    point: z.strictObject({ x: z.number().min(-300_000).max(300_000), y: z.number().min(-300_000).max(300_000) }),
  })).max(32).optional(),
};
const studioReading = measurement.extend({microns:z.string()});
const studioSource = z.object({
  orderId:id,garmentId:id,garmentTypeId:id,measurement:z.object({
    revisionId:id,version:z.number().int().positive(),measuredOn:z.string().nullable(),
    template:z.object({id,version:z.number().int().positive()}),values:z.record(identifier,studioReading),
  }),
});
type StudioProvenance = {
  orderId:string;garmentId:string;garmentTypeId:string;revisionId:string;measurementVersion:number;measuredOn:string|null;
  measurementTemplateId:string;measurementTemplateVersion:number;captured:Record<string,z.output<typeof studioReading>>;
};
type DraftInput = PatternInput & {engineVersion:string;templateVersion:number;templateId?:string};
export const cadProjectScope = '(p.tailor_business_id=$2 OR ($2::uuid IS NULL AND p.tailor_business_id IS NULL AND p.owner_user_id=$1)) AND p.deleted_at IS NULL AND public.cad_project_source_access($1,p.tailor_business_id,p.cad_garment_id)';
const scope=cadProjectScope;
const projection = 'p.id,p.title,p.current_version AS "version",p.updated_at AS "updatedAt"';
const pair = (auth: AuthContext) => [auth.userId, auth.activeOrganizationId ?? null] as const;
const idempotency = (key: string | undefined) => id.parse(key);

export async function access(db: DatabaseClient, auth: AuthContext, permission = 'cad.projects.read') {
  const entry = await record(db, 'SELECT public.cad_workspace($1,$2,$3) AS business', [...pair(auth), permission]);
  return [auth.userId, entry.business as string | null] as const;
}

async function definitionFor(db:DatabaseClient, templateId:string|undefined, publishedOnly:boolean):Promise<TemplateDefinition> {
  if (!templateId) return REFERENCE_TEMPLATE;
  return await result(db,`SELECT definition AS data FROM public.pattern_template_versions
    WHERE id=$1 AND definition IS NOT NULL AND (NOT $2::boolean OR review_state='published')`,[templateId,publishedOnly]) as TemplateDefinition;
}

const wrongStudioTemplate=()=>new ValidationError([{path:'templateId',message:'Choose a template configured for this garment and captured measurement version.'}]);
function studioMeasurements(template:TemplateDefinition, source:StudioProvenance) {
  const mapping=template.studioMapping;
  if (!mapping || mapping.garmentTypeId!==source.garmentTypeId ||
    mapping.measurementTemplateId!==source.measurementTemplateId || mapping.measurementTemplateVersion!==source.measurementTemplateVersion) {
    throw wrongStudioTemplate();
  }
  return Object.fromEntries(Object.entries(mapping.fields).flatMap(([key,studioKey])=>{
    if (!Object.hasOwn(source.captured,studioKey)) return [];
    const {value,unit}=verifyStudioMeasurement(source.captured[studioKey]!);
    return [[key,{value,unit}]];
  }));
}

async function bindStudio(db:DatabaseClient, auth:AuthContext, selection:z.output<typeof studioRequest>, template:TemplateDefinition):Promise<StudioProvenance> {
  const raw=await result(db,'SELECT public.cad_studio_source($1,$2,$3,$4) AS data',[...pair(auth),selection.orderId,selection.garmentId]);
  const source=studioSource.parse(raw);
  const captureKeys=new Set(Object.values(template.studioMapping?.fields??{}));
  const m=source.measurement;
  return {
    ...selection,garmentTypeId:source.garmentTypeId,revisionId:m.revisionId,measurementVersion:m.version,measuredOn:m.measuredOn,
    measurementTemplateId:m.template.id,measurementTemplateVersion:m.template.version,
    captured:Object.fromEntries(Object.entries(m.values).filter(([key])=>captureKeys.has(key))),
  };
}

function generate(input: DraftInput, template:TemplateDefinition, studio?:StudioProvenance) {
  if (input.engineVersion !== CAD_ENGINE_VERSION) throw new ConflictError('Update the CAD engine before syncing.');
  if (template.version!==input.templateVersion) throw new ConflictError('Select the exact template version used for this draft.');
  if (studio && Object.keys(input.measurements).length) {
    throw new ValidationError([{path:'measurements',message:'A Studio-linked project uses the pinned order measurements.'}]);
  }
  try {
    const measurements=studio?studioMeasurements(template,studio):input.measurements;
    const program=template===REFERENCE_TEMPLATE?referencePattern:compileTemplate(template);
    const generated = program.createSession().generate({...input,measurements});
    return {
      document: generated.document,
      snapshot: studio?{source:'studio' as const,values:generated.measurements,studio}:{source:'manual' as const,values:generated.measurements},
      parameters: generated.parameters,
      overrides: generated.overrides,
    };
  } catch (error) {
    if (!(error instanceof CadError)) throw error;
    throw new ValidationError([{ path: error.entityId ?? 'pattern', message: error.message }]);
  }
}

export function createCadProjectRouter(authenticate: ReturnType<typeof createAuthenticateMiddleware>, dbOverride?: DatabaseClient | null) {
  const router = Router();
  routeAuthentication.set(router, authenticate());
  route(router,dbOverride,{ method:'get',path:path+'/reference-template',title:'Get the portable reference template and fitted blouse requirements',tag },
    () => ({ engineVersion: CAD_ENGINE_VERSION, reference: REFERENCE_TEMPLATE, fittedBlouse: BLOUSE_REQUIREMENTS }));
  route(router,dbOverride,{method:'get',path:path+'/template-library/:id',title:'Read a published evaluation definition',tag},
    async ({db,params})=>({engineVersion:CAD_ENGINE_VERSION,definition:await definitionFor(db,params.id!,true)}));
  route(router,dbOverride,{method:'post',path:path+'/template-library/:id/studio-input',title:'Load compatible pinned garment dimensions',tag,
    body:studioRequest,sensitive:true},async ({db,auth,params,body})=>{
    const template=await definitionFor(db,params.id!,true);
    const source=await bindStudio(db,auth,body,template);
    try {
      return {measurements:studioMeasurements(template,source),revisionId:source.revisionId,version:source.measurementVersion};
    } catch (cause) {
      if (!(cause instanceof CadError)) throw cause;
      throw new ValidationError([{path:cause.entityId??'measurements',message:cause.message}]);
    }
  });
  for (const action of ['generate','validate']) {
    route(router,dbOverride,{ method:'post',path:path+'/'+action,title:'Generate and validate physical CAD geometry',tag,
      body:z.strictObject({...patternInput,studio:studioRequest.optional()}),sensitive:true },
      async ({ db,auth,body }) => {
        const template=await definitionFor(db,body.templateId,true);
        return generate(body,template,body.studio?await bindStudio(db,auth,body.studio,template):undefined);
      });
  }
  route(router,dbOverride,{ method:'get',path:path+'/projects',title:'List scoped CAD projects',tag,
    query:pagination.extend({ search:z.string().trim().max(100).optional() }),output:pageSchema },async ({db,auth,query}) =>
    page(db,`SELECT ${projection} FROM public.cad_projects p WHERE ${scope}
       AND EXISTS (SELECT 1 FROM public.cad_project_versions v WHERE v.cad_project_id=p.id AND v.version_number=p.current_version AND v.revision_content IS NOT NULL)
       AND ($3::uuid IS NULL OR p.id>$3) AND ($4::text IS NULL OR strpos(lower(p.title),lower($4))>0)
       ORDER BY p.id LIMIT $5`,[...await access(db,auth),query.cursor??null,query.search??null],query.limit));
  route(router,dbOverride,{ method:'get',path:path+'/projects/:id',title:'Get the current immutable CAD revision',tag },async ({db,auth,params}) =>
    record(db,`SELECT ${projection},v.id AS "revisionId",v.content_checksum AS checksum,v.revision_content AS content,
      CASE WHEN t.definition IS NOT NULL THEN t.id END AS "templateId",t.definition AS "templateDefinition",t.review_state AS "publicationState"
      FROM public.cad_projects p JOIN public.cad_project_versions v ON v.cad_project_id=p.id AND v.version_number=p.current_version
      JOIN public.pattern_template_versions t ON t.id=v.template_version_id
      WHERE ${scope} AND p.id=$3 AND v.revision_content IS NOT NULL`,[...await access(db,auth),params.id]));
  route(router,dbOverride,{ method:'get',path:path+'/projects/:id/versions',title:'Page through immutable CAD revisions',tag,
    query:pagination,output:pageSchema },async ({db,auth,params,query}) => {
    const keys = [...await access(db,auth),params.id];
    await record(db,`SELECT p.id FROM public.cad_projects p WHERE ${scope} AND p.id=$3`,keys);
    return page(db,`SELECT v.id,v.version_number AS "version",v.parent_version_id AS "parentId",v.engine_version AS "engineVersion",
      v.content_checksum AS checksum,v.created_at AS "createdAt"
      FROM public.cad_projects p JOIN public.cad_project_versions v ON v.cad_project_id=p.id
      WHERE ${scope} AND p.id=$3 AND ($4::uuid IS NULL OR v.id>$4) AND v.revision_content IS NOT NULL
      ORDER BY v.id LIMIT $5`,[...keys,query.cursor??null],query.limit);
  });
  route(router,dbOverride,{ method:'get',path:path+'/projects/:id/versions/:revisionId',title:'Get a historical CAD revision',tag },async ({db,auth,params}) =>
    record(db,`SELECT p.id,p.title,v.version_number AS "version",v.id AS "revisionId",v.content_checksum AS checksum,v.revision_content AS content,
      CASE WHEN t.definition IS NOT NULL THEN t.id END AS "templateId",t.definition AS "templateDefinition",t.review_state AS "publicationState"
      FROM public.cad_projects p JOIN public.cad_project_versions v ON v.cad_project_id=p.id
      JOIN public.pattern_template_versions t ON t.id=v.template_version_id
      WHERE ${scope} AND p.id=$3 AND v.id=$4 AND v.revision_content IS NOT NULL`,[...await access(db,auth),params.id,params.revisionId]));
  route(router,dbOverride,{ method:'post',path:path+'/projects',title:'Create a scoped CAD project',tag,
    body:z.strictObject({ ...patternInput,title:z.string().trim().min(1).max(120),studio:studioRequest.optional() }),status:201,idempotency:true,sensitive:true },
    async ({db,auth,body,request,requestId}) => {
      await access(db,auth,'cad.projects.write');
      const template=await definitionFor(db,body.templateId,false);
      const content=generate(body,template,body.studio?await bindStudio(db,auth,body.studio,template):undefined);
      return marketMutation(db,'SELECT public.cad_save_pattern($1,$2,NULL,NULL,$3,$4,$5,$6,$7) AS data',
        [...pair(auth),idempotency(request.header('Idempotency-Key')),body.templateId??null,body,content,requestId]);
    });
  route(router,dbOverride,{ method:'post',path:path+'/projects/:id/versions',title:'Append an immutable CAD project revision',tag,
    body:z.strictObject({ ...patternInput,parentId:id }),status:201,idempotency:true,sensitive:true },
    async ({db,auth,params,body,request,requestId}) => {
      await access(db,auth,'cad.projects.write');
      const previous=await readCadRevision(db,auth,params.id!,body.parentId);
      if (!previous) throw new NotFoundError();
      const templateId=body.templateId??(previous.templateId as string|null)??undefined;
      const template=await definitionFor(db,templateId,false);
      const studio=(previous.content as {snapshot:{studio?:StudioProvenance}}).snapshot.studio;
      return marketMutation(db,'SELECT public.cad_save_pattern($1,$2,$3,$4,$5,$6,$7,$8,$9) AS data',
        [...pair(auth),params.id,body.parentId,idempotency(request.header('Idempotency-Key')),templateId??null,body,generate(body,template,studio),requestId]);
    });
  route(router,dbOverride,{ method:'patch',path:path+'/projects/:id',title:'Archive a CAD project',tag,
    body:z.strictObject({ archived:z.literal(true) }),idempotency:true,sensitive:true },({db,auth,params,request,requestId}) =>
    marketMutation(db,'SELECT public.cad_archive_project($1,$2,$3,$4,$5) AS data',
      [...pair(auth),params.id,idempotency(request.header('Idempotency-Key')),requestId]));
  route(router,dbOverride,{ method:'post',path:path+'/projects/:id/duplicate',title:'Copy a saved reference revision into a new project',tag,
    body:z.strictObject({ title:z.string().trim().min(1).max(120),revisionId:id }),status:201,idempotency:true,sensitive:true },
    async ({db,auth,params,body,request,requestId}) => {
      await access(db,auth,'cad.projects.write');
      const source=await readCadRevision(db,auth,params.id!,body.revisionId);
      if (!source) throw new NotFoundError();
      return marketMutation(db,'SELECT public.cad_save_pattern($1,$2,NULL,NULL,$3,$4,$5,$6,$7) AS data',
        [...pair(auth),idempotency(request.header('Idempotency-Key')),source.templateId,{...body,sourceProjectId:params.id},source.content,requestId]);
    });
  return router;
}

export async function readCadRevision(db: DatabaseClient, auth: AuthContext, project: string, revision: string) {
  const [entry] = await rows(db,`SELECT p.id,p.title,v.id AS "revisionId",v.revision_content AS content,v.content_checksum AS checksum,
      CASE WHEN t.definition IS NOT NULL THEN t.id END AS "templateId"
    FROM public.cad_projects p JOIN public.cad_project_versions v ON v.cad_project_id=p.id
    JOIN public.pattern_template_versions t ON t.id=v.template_version_id
    WHERE ${scope} AND p.id=$3 AND v.id=$4 AND v.revision_content IS NOT NULL`,
    [...await access(db,auth),project,revision]);
  return entry;
}
