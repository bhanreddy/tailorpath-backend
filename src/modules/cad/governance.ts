import { requireAnyAdminPermission } from '../../middleware/adminAccess.js';
import { Router } from 'express';
import { z } from 'zod';
import { ValidationError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import type { createAuthenticateMiddleware } from '../../middleware/authenticate.js';
import { page, pageSchema, pagination, record, route, routeAuthentication } from '../identity/http.js';
import { marketMutation } from '../marketplace/repository.js';
import { CadError, compileTemplate, isFormulaIdentifier, type TemplateDefinition } from './engine/index.js';

const identifier = z.string().max(64).refine(isFormulaIdentifier);
const label = z.string().trim().min(1).max(120);
const text = z.string().trim().min(1).max(500);
const point = z.tuple([identifier,identifier]);
const field = z.strictObject({id:identifier,label,meaning:text,min:z.number(),max:z.number(),defaultValue:z.number().optional()});
const definition = z.strictObject({
  schemaVersion:z.literal(1), id:identifier, version:z.number().int().min(1).max(10_000), name:label,
  category:z.enum(['blouse','kurti','salwar','shirt','trouser','sleeve','neckline','other']), purpose:z.literal('garment'),
  method:text, source:text, fabricAssumptions:text, review:z.literal('experimental'),
  studioMapping:z.strictObject({
    garmentTypeId:z.uuid(),measurementTemplateId:z.uuid(),measurementTemplateVersion:z.number().int().min(1),
    fields:z.record(identifier,identifier),
  }).optional(),
  negativeEase:z.strictObject({stretchPercent:z.number().positive().max(100),method:text}).optional(),
  measurements:z.array(field).max(48),
  parameters:z.array(field.extend({category:z.enum(['design','wearing-ease','design-ease','seam','hem','shrinkage'])})).max(48),
  formulas:z.array(z.strictObject({id:identifier,purpose:text,source:text,expression:z.unknown()})).max(160),
  pieces:z.array(z.strictObject({
    id:identifier,name:label,start:point,
    edges:z.array(z.strictObject({id:identifier,role:z.enum(['assembly','hem','fold','outline']),to:point,
      controls:z.union([z.tuple([point]),z.tuple([point,point])]).optional(),allowance:identifier.optional()})).min(3).max(64),
    grainline:z.tuple([point,point]),rotation:z.enum(['fixed','reverse','quarter-turn']), cutQuantity:z.number().int().min(1).max(12),
    material:identifier,mirrorPair:z.boolean().optional(),
    notches:z.array(z.strictObject({edge:identifier,at:z.number(),count:z.union([z.literal(1),z.literal(2)])})).max(128).optional(),
    darts:z.array(z.strictObject({id:identifier,apex:point,legs:z.tuple([point,point])})).max(24).optional(),
  })).min(1).max(24),
  seams:z.array(z.strictObject({id:identifier,first:z.tuple([identifier,identifier]),second:z.tuple([identifier,identifier]),
    differenceMm:z.number(),toleranceMm:z.number()})).max(64),
  constraints:z.array(z.strictObject({check:identifier,message:text})).max(32).optional(),
});
const dimensions = z.record(identifier,z.strictObject({value:z.string().min(1).max(12),unit:z.enum(['mm','cm','in'])}));
const testCase = z.strictObject({
  name:label, source:text, measurements:dimensions, parameters:z.record(identifier,z.number()),
  expected:z.array(z.strictObject({piece:identifier,edge:identifier,lengthMm:z.number().positive(),toleranceMm:z.number().min(0.04).max(5)})).min(2).max(48),
});
const submission = z.strictObject({definition,cases:z.array(testCase).min(1).max(8)});
const evidence = z.strictObject({reviewerCredentials:text,draftingSource:text,independentReference:text,limitations:text});

function testTemplate(body:z.output<typeof submission>) {
  try {
    const mapping=body.definition.studioMapping?.fields;
    if (mapping && (Object.keys(mapping).some((key)=>!body.definition.measurements.some(({id})=>id===key))
      || body.definition.measurements.some(({id,defaultValue})=>defaultValue===undefined&&!Object.hasOwn(mapping,id))
      || new Set(Object.values(mapping)).size!==Object.keys(mapping).length)) {
      throw new CadError('INVALID_INPUT','Studio mappings must assign each required dimension to a distinct Studio field.','studioMapping');
    }
    const template = compileTemplate(body.definition as TemplateDefinition).createSession();
    return body.cases.map((fixture) => {
      const sample = template.generate({measurements:fixture.measurements,parameters:fixture.parameters});
      if (!sample.document.geometryValid) throw new CadError('INVALID_GEOMETRY','Reference case has blocking geometry issues.',fixture.name);
      for (const expected of fixture.expected) {
        const length=sample.document.pieces.find(({id})=>id===expected.piece)?.edges.find(({id})=>id===expected.edge)?.lengthMm;
        if (length===undefined || Math.abs(length-expected.lengthMm)>expected.toleranceMm) {
          throw new CadError('INVALID_GEOMETRY','Reference edge length is outside its documented tolerance.',fixture.name);
        }
      }
      return {name:fixture.name, checks:fixture.expected.length, document:sample.document};
    });
  } catch (cause) {
    if (!(cause instanceof CadError)) throw cause;
    throw new ValidationError([{path:cause.entityId??'definition',message:cause.message}],cause.message);
  }
}

export function createCadGovernanceRouter(authenticate:ReturnType<typeof createAuthenticateMiddleware>, dbOverride?: DatabaseClient | null) {
  const router=Router();
  routeAuthentication.set(router,authenticate());
  const path='/admin/cad/templates', tag='CAD template governance';
  route(router,dbOverride,{method:'get',path,title:'List governed template versions',tag,query:pagination,output:pageSchema},async ({db,auth,query}) => {
    await requireAnyAdminPermission(db, auth.userId, ['cad.templates.author','cad.templates.review']);
    return page(db,`SELECT id,definition->>'id' AS code,definition->>'name' AS name,version_number AS version,
      review_state AS state FROM public.pattern_template_versions WHERE definition IS NOT NULL
       AND ($1::uuid IS NULL OR id>$1) ORDER BY id LIMIT $2`,[query.cursor??null],query.limit);
  });
  route(router,dbOverride,{method:'get',path:path+'/:id',title:'Read a template definition and review evidence',tag},async ({db,auth,params}) => {
    await requireAnyAdminPermission(db, auth.userId, ['cad.templates.author','cad.templates.review']);
    return record(db,`SELECT id,definition,reference_cases AS cases,review_state AS state,review_evidence AS evidence,
      authored_by AS "authoredBy",reviewed_by AS "reviewedBy",reviewed_at AS "reviewedAt"
      FROM public.pattern_template_versions WHERE id=$1 AND definition IS NOT NULL`,[params.id]);
  });
  route(router,dbOverride,{method:'post',path:path+'/preview',title:'Evaluate independently supplied template reference cases',tag,
    body:submission,permission:'cad.templates.author',sensitive:true},({body})=>({cases:testTemplate(body)}));
  for (const endpoint of [path,path+'/versions']) {
    route(router,dbOverride,{method:'post',path:endpoint,title:'Create an immutable draft CAD template version',tag,body:submission,
      permission:'cad.templates.author',status:201,sensitive:true},({db,auth,body,requestId})=>{
      testTemplate(body);
      return marketMutation(db,'SELECT public.cad_author_template($1,$2,$3,$4) AS data',[auth.userId,body.definition,JSON.stringify(body.cases),requestId]);
    });
  }
  route(router,dbOverride,{method:'post',path:path+'/:id/approve',title:'Record independent evaluation review evidence',tag,body:evidence,
    permission:'cad.templates.review',sensitive:true},({db,auth,params,body,requestId})=>
    marketMutation(db,'SELECT public.cad_transition_template($1,$2,$3,$4,$5) AS data',[auth.userId,params.id,'approve',body,requestId]));
  for (const action of ['submit-review','publish','withdraw','deprecate']) {
    route(router,dbOverride,{method:'post',path:path+'/:id/'+action,title:'Transition template publication state',tag,sensitive:true,
      permission:action==='submit-review'?'cad.templates.author':'cad.templates.review'},({db,auth,params,requestId})=>
      marketMutation(db,'SELECT public.cad_transition_template($1,$2,$3,NULL,$4) AS data',[auth.userId,params.id,action,requestId]));
  }
  route(router,dbOverride,{method:'get',path:'/cad/template-library',title:'List published evaluation template metadata',tag,
    query:pagination,output:pageSchema},({db,query})=>
    page(db,`SELECT id,definition->>'id' AS code,definition->>'name' AS name,definition->>'category' AS category,
     version_number AS version,verification_status AS review FROM public.pattern_template_versions WHERE review_state='published'
     AND ($1::uuid IS NULL OR id>$1) ORDER BY id LIMIT $2`,[query.cursor??null],query.limit));
  return router;
}
