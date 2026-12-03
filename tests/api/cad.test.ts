import { createAssuredFixtureVerifier } from '../helpers/adminAuth.js';
import { randomUUID } from 'node:crypto';
import request from 'supertest';
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest';
import { createApp } from '../../src/app.js';
import { processCadExport, processCadMarker } from '../../src/modules/cad/processing.js';
import { CAD_ENGINE_VERSION, REFERENCE_INPUT, REFERENCE_TEMPLATE } from '../../src/modules/cad/engine/index.js';
import { createTestDatabase, type TestPostgresContext } from '../helpers/pgliteDb.js';

const uploaded = vi.hoisted(() => new Map<string, Buffer>());
vi.mock('../../src/database/supabase.js',()=>({
  getSupabaseAdminClient:()=>({storage:{from:(name:string)=>({
    upload:async(path:string, bytes:Buffer)=>{ uploaded.set(name+'/'+path,bytes);return {error:null}; },
    createSignedUrl:async()=>({data:{signedUrl:'https://storage.example.test/private-cad'},error:null}),
    remove:async()=>({error:null}),
  })}}),
}));

describe('CAD project authorization and history', () => {
  let fixture: TestPostgresContext;
  let app: ReturnType<typeof createApp>;
  const owner = randomUUID(), stranger = randomUUID(), staff = randomUUID(), org = randomUUID(), other = randomUUID();
  const author = randomUUID(), reviewer = randomUUID();
  const draft = { ...REFERENCE_INPUT, engineVersion: CAD_ENGINE_VERSION, templateVersion: 1 };
  function call(method: 'get' | 'post' | 'patch', url: string, user = owner, organization: string | null = org) {
    const req = request(app)[method]('/api/v1/cad' + url).set('Authorization', 'Bearer ' + user);
    return organization ? req.set('X-Organization-Id', organization) : req;
  }
  function create(title: string, key = randomUUID(), organization: string | null = org) {
    return call('post', '/projects', owner, organization).set('Idempotency-Key', key).send({ ...draft, title });
  }

  beforeAll(async () => {
    fixture = await createTestDatabase(async (migration, db) => {
      if (migration.startsWith('0001')) await db.exec('CREATE ROLE tailorpath_api NOLOGIN BYPASSRLS; CREATE ROLE tailorpath_worker NOLOGIN BYPASSRLS;');
    });
    app = createApp({ dbOverride: fixture.db, authDeps: { verifyJwt: createAssuredFixtureVerifier(fixture.db) } });
    for (const user of [owner, stranger, staff, author, reviewer]) {
      await fixture.db.query('INSERT INTO auth.users(id,email) VALUES($1,$2)', [user, user+'@example.test']);
      await request(app).get('/api/v1/profile').set('Authorization','Bearer '+user).expect(200);
    }
    for (const workspace of [org, other]) {
      await fixture.db.query(`INSERT INTO public.organizations(id,owner_user_id,org_type,trade_name,legal_name,slug,verification_status)
        VALUES($1::uuid,$2,'tailor_business','CAD Test','CAD Test',$1::uuid::text,'approved')`, [workspace, owner]);
      await fixture.db.query("INSERT INTO public.organization_members(organization_id,user_id,member_role,status) VALUES($1,$2,'owner','active')", [workspace, owner]);
      await fixture.db.query(`INSERT INTO public.tailor_businesses(organization_id,business_name,city,pin_code,default_measurement_unit)
        VALUES($1,'CAD Test','Hyderabad','500034','mm')`, [workspace]);
    }
    await fixture.db.query("INSERT INTO public.organization_members(organization_id,user_id,member_role,status) VALUES($1,$2,'tailor','active')", [org, staff]);
  });
  afterAll(async () => fixture?.pg.close());

  it('authorizes preview and guards runtime and immutable geometry inputs', async () => {
    await request(app).post('/api/v1/cad/generate').send(draft).expect(401);
    await call('post','/generate').send({ ...draft, engineVersion: 'obsolete' }).expect(409);
    await call('post','/generate').send({ ...draft, canonicalGeometry: [] }).expect(422);
    const preview = await call('post','/generate').send(draft).expect(200);
    expect(preview.body.data.document.productionEligible).toBe(false);
  });

  it('preserves committed geometry, serializes concurrent saves and isolates org and personal scope', async () => {
    const key = randomUUID();
    const a = (await create('TailorPath reference', key).expect(201)).body.data;
    expect((await create('TailorPath reference', key).expect(201)).body.data).toEqual(a);
    await create('Different project', key).expect(409);
    const url = '/projects/' + a.id;
    const first = (await call('get',url).expect(200)).body.data;
    const write = () => call('post',url+'/versions').set('Idempotency-Key',randomUUID()).send({ ...draft, parentId:a.revisionId,parameters:{bow:50} });
    const competing = await Promise.all([write(),write()]);
    expect(competing.map(({status}) => status).sort()).toEqual([201,409]);
    const latest = (await call('get',url).expect(200)).body.data;
    expect(latest.version).toBe(2);
    expect(latest.checksum).not.toBe(a.checksum);
    expect((await call('get',url+'/versions/'+a.revisionId).expect(200)).body.data.content).toEqual(first.content);
    await call('get',url,owner,other).expect(404);
    await call('get',url,owner,null).expect(404);
    await call('get',url,staff).expect(403);
    await call('get',url,stranger,org).expect(403);
    await expect(fixture.db.query('UPDATE public.cad_project_versions SET version_number=8 WHERE id=$1',[a.revisionId])).rejects.toThrow();
    const personal = (await create('Personal geometry', randomUUID(), null).expect(201)).body.data;
    await call('get','/projects/'+personal.id,stranger,null).expect(404);
    await call('get','/projects/'+personal.id,owner,null).expect(200);
  });
  it('processes revision-bound marker and exports as the restricted worker', async () => {
    const saved = (await create('Processing fixture').expect(201)).body.data;
    const path = '/projects/'+saved.id;
    const markerInput = { revisionId:saved.revisionId, fabric:{material:'main',widthMm:320,selvageMm:10,spacingMm:5,endMarginMm:5,fold:'open',directional:true} };
    const paint = (url:string, body:object, key=randomUUID()) => call('post',path+url).set('Idempotency-Key',key).send(body);
    const exportInput = { revisionId:saved.revisionId,format:'pdf_a4_tiled' };
    await paint('/exports',{ ...exportInput,purpose:'production' }).expect(403);
    const exportKey=randomUUID();
    const exportId=(await paint('/exports',exportInput,exportKey).expect(202)).body.data.id;
    expect((await paint('/exports',exportInput,exportKey).expect(202)).body.data.id).toBe(exportId);
    const markerId=(await paint('/nesting',markerInput).expect(202)).body.data.id;
    const cancelled=(await paint('/nesting',markerInput).expect(202)).body.data.id;
    await call('get','/exports/'+exportId+'/download').expect(409);
    await call('post','/nesting/'+cancelled+'/cancel').expect(200);

    await fixture.pg.exec('SET ROLE tailorpath_worker');
    try {
      await processCadMarker(fixture.db,markerId);
      await processCadMarker(fixture.db,cancelled);
      await processCadExport(fixture.db,exportId);
    } finally { await fixture.pg.exec('RESET ROLE'); }
    expect([...uploaded.entries()].find(([key])=>key.startsWith('cad-exports/evaluation/')&&key.includes(exportId))?.[1].subarray(0,5).toString()).toBe('%PDF-');

    await fixture.pg.exec('SET ROLE tailorpath_api');
    try {
      const layout=(await call('get','/nesting/'+markerId).expect(200)).body.data.layout;
      expect(layout.valid).toBe(true);
      expect(layout.requiredLengthMm).toBe(240);
      expect((await call('get','/nesting/'+cancelled).expect(200)).body.data.status).toBe('cancelled');
      const overlap={...layout.placements[1],x:layout.placements[0].x,y:layout.placements[0].y};
      expect((await call('post','/nesting/'+markerId+'/validate').send({placements:[layout.placements[0],overlap]}).expect(200)).body.data.valid).toBe(false);
      const asset=(await call('get','/exports/'+exportId).expect(200)).body.data;
      expect(asset.revisionId).toBe(saved.revisionId);
      expect(asset.artifact.sheetMm).toEqual([210,297]);
      await call('get','/exports/'+exportId+'/download',owner,other).expect(404);
      await call('get','/exports/'+exportId+'/download',staff,org).expect(403);
      await call('get','/exports/'+exportId+'/download').expect(200);
    } finally { await fixture.pg.exec('RESET ROLE'); }

    const markerEditor=randomUUID();
    await fixture.db.query('INSERT INTO auth.users(id,email) VALUES($1,$2)',[markerEditor,'marker-editor@example.test']);
    await request(app).get('/api/v1/profile').set('Authorization','Bearer '+markerEditor).expect(200);
    await fixture.db.query("INSERT INTO public.organization_members(organization_id,user_id,member_role,status) VALUES($1,$2,'manager','active')",[org,markerEditor]);
    const job='/nesting/'+markerId;
    const placements=(await call('get',job,markerEditor).expect(200)).body.data.layout.placements;
    const store=(data:object,key=randomUUID())=>call('post',job+'/versions',markerEditor).set('Idempotency-Key',key).send(data);
    const overlap={...placements[1],x:placements[0].x,y:placements[0].y};
    await store({parentId:null,placements:[placements[0],overlap]}).expect(422);
    const key=randomUUID();
    const first=(await store({parentId:null,placements},key).expect(201)).body.data;
    expect((await store({parentId:null,placements},key).expect(201)).body.data).toEqual(first);
    await store({parentId:null,placements}).expect(409);
    const positions=placements.map((p:{x:number;y:number})=>({...p,y:p.y+15}));
    const second=(await store({parentId:first.id,placements:positions}).expect(201)).body.data;
    expect(second.version).toBe(2);
    expect((await call('get',job+'/versions/'+first.id,markerEditor).expect(200)).body.data.layout.requiredLengthMm).toBe(240);
    expect((await call('get',job+'/versions/'+second.id,markerEditor).expect(200)).body.data.layout.requiredLengthMm).toBe(255);
    expect((await call('get',path+'/nesting?revisionId='+saved.revisionId,markerEditor).expect(200)).body.data.items)
      .toContainEqual(expect.objectContaining({id:markerId,status:'completed'}));
    await call('get',job+'/versions/'+second.id,owner,other).expect(404);
    await expect(fixture.db.query("UPDATE public.cad_marker_versions SET layout='{}' WHERE id=$1",[first.id])).rejects.toThrow();
    await fixture.pg.exec('SET ROLE authenticated');
    try {
      await expect(fixture.db.query('SELECT revision_content FROM public.cad_project_versions')).rejects.toThrow();
      await expect(fixture.db.query('SELECT storage_path FROM public.cad_exports')).rejects.toThrow();
    } finally { await fixture.pg.exec('RESET ROLE'); }
  });

  it('requires a separate reviewer and withdraws published evaluation templates without altering their formula', async () => {
    const adminPath='/api/v1/admin/cad/templates';
    const post=(url:string,actor:string,body?:object)=>request(app).post(adminPath+url).set('Authorization','Bearer '+actor).send(body);
    await fixture.db.query(`INSERT INTO public.user_roles(user_id,role_id)
      SELECT actor.id,r.id FROM public.roles r CROSS JOIN (VALUES($1::uuid),($2::uuid)) actor(id) WHERE r.code='super_admin'`,[author,reviewer]);
    const expected=['curved_panel','straight_panel'].map((piece)=>({piece,edge:'assembly',lengthMm:200,toleranceMm:0.1}));
    const input={definition:{...REFERENCE_TEMPLATE,id:'evaluation_fixture',category:'other',purpose:'garment',review:'experimental'},
      cases:[{...REFERENCE_INPUT,name:'Analytical pair',source:'Independent fixture dimensions',expected}]};
    await post('',stranger,input).expect(403);
    await post('/preview',author,{...input,cases:[{...input.cases[0],expected:[{...expected[0],lengthMm:190},expected[1]]}]}).expect(422);
    const saved=(await post('',author,input).expect(201)).body.data;
    await post('/'+saved.id+'/publish',reviewer).expect(409);
    await post('/'+saved.id+'/submit-review',author).expect(200);
    const evidence={reviewerCredentials:'Fixture reviewer',draftingSource:'Analytical fixture',independentReference:'Known rectangular panel lengths',limitations:'Evaluation only'};
    await post('/'+saved.id+'/approve',author,evidence).expect(403);
    await post('/'+saved.id+'/approve',reviewer,evidence).expect(200);
    await post('/'+saved.id+'/publish',reviewer).expect(200);
    expect((await call('get','/template-library').expect(200)).body.data.items).toContainEqual(expect.objectContaining({id:saved.id,review:'experimental'}));
    const library=(await call('get','/template-library/'+saved.id).expect(200)).body.data;
    expect(library.definition.id).toBe('evaluation_fixture');
    const draftWithTemplate={...draft,templateId:saved.id};
    const generated=(await call('post','/generate',stranger,null).send(draftWithTemplate).expect(200)).body.data;
    expect(generated.document.template.id).toBe('evaluation_fixture');
    await call('post','/generate',stranger,null).send({...draftWithTemplate,templateVersion:2}).expect(409);
    const projectBody={...draftWithTemplate,title:'Published evaluation'};
    const startKey=randomUUID();
    const project=(await call('post','/projects',stranger,null).set('Idempotency-Key',startKey).send(projectBody).expect(201)).body.data;
    const url='/projects/'+project.id;
    const original=(await call('get',url,stranger,null).expect(200)).body.data;
    expect(original).toMatchObject({templateId:saved.id,publicationState:'published',content:{document:generated.document}});
    const second=(await post('',author,{...input,definition:{...input.definition,version:2}}).expect(201)).body.data;
    await post('/'+second.id+'/submit-review',author).expect(200);
    await post('/'+second.id+'/approve',reviewer,evidence).expect(200);
    await post('/'+second.id+'/publish',reviewer).expect(200);
    const upgraded=(await call('post',url+'/versions',stranger,null).set('Idempotency-Key',randomUUID())
      .send({...draftWithTemplate,templateId:second.id,templateVersion:2,parentId:project.revisionId,parameters:{bow:40}}).expect(201)).body.data;
    expect(upgraded.version).toBe(2);
    expect((await call('get',url+'/versions/'+project.revisionId,stranger,null).expect(200)).body.data.content).toEqual(original.content);
    await post('/'+saved.id+'/withdraw',reviewer).expect(200);
    await call('get','/template-library/'+saved.id).expect(404);
    await call('post','/projects',stranger,null).set('Idempotency-Key',randomUUID()).send(projectBody).expect(409);
    // An exact retry can return the old response after withdrawal.
    expect((await call('post','/projects',stranger,null).set('Idempotency-Key',startKey).send(projectBody).expect(201)).body.data).toEqual(project);
    const prior=(await call('get',url+'/versions/'+project.revisionId,stranger,null).expect(200)).body.data;
    expect(prior).toMatchObject({publicationState:'withdrawn',checksum:original.checksum,content:original.content});
    expect((await call('get','/template-library').expect(200)).body.data.items).toContainEqual(expect.objectContaining({id:second.id}));
    await expect(fixture.db.query("UPDATE public.pattern_template_versions SET definition='{}' WHERE id=$1",[saved.id])).rejects.toThrow();
  });

  it('configures a linked evaluation draft from a confirmed garment and keeps its pinned values after remeasurement',async()=>{
    const member=randomUUID(),limited=randomUUID();
    for (const [actor,role] of [[member,'manager'],[limited,'cutter']]) {
      await fixture.db.query('INSERT INTO auth.users(id,email) VALUES($1,$2)',[actor,actor+'@example.test']);
      await request(app).get('/api/v1/profile').set('Authorization','Bearer '+actor).expect(200);
      await fixture.db.query("INSERT INTO public.organization_members(organization_id,user_id,member_role,status) VALUES($1,$2,$3,'active')",[org,actor,role]);
    }
    const studio=(path:string,body:object)=>request(app).post('/api/v1/studio'+path).set('Authorization','Bearer '+member)
      .set('X-Organization-Id',org).set('Idempotency-Key',randomUUID()).send(body);
    const garmentTypeId=(await fixture.db.query("SELECT id FROM public.garment_types WHERE code='shirt'")).rows[0]!.id;
    const customer=(await studio('/customers',{name:'CAD source fixture',phone:'+919999988886'}).expect(201)).body.data.id;
    const measurementTemplateId=(await studio('/templates',{garmentTypeId,name:'CAD fixture dimensions',unit:'cm',fields:[
      {key:'across',label:'Panel width',required:true,min:'6',max:'50'},
      {key:'along',label:'Panel height',required:true,min:'8',max:'70'},
    ]}).expect(201)).body.data.id;
    const measured={templateId:measurementTemplateId,label:'CAD fixture dimensions',unit:'cm',measuredOn:'2026-11-28',values:{across:'12.000',along:'20'}};
    const m=(await studio('/customers/'+customer+'/measurements',measured).expect(201)).body.data;
    const order=(await studio('/orders',{customerId:customer,dueAt:'2026-12-05T13:00:00.000Z',priority:'normal',
      garments:[{garmentTypeId,measurementVersionId:m.versionId,quantity:1}]}).expect(201)).body.data.id;
    const {rows:[garment]}=await fixture.db.query('SELECT id FROM public.tailoring_order_items WHERE tailoring_order_id=$1',[order]);
    const selection={orderId:order,garmentId:garment!.id};
    const admin=(path:string,actor:string,body?:object)=>request(app).post('/api/v1/admin/cad/templates'+path).set('Authorization','Bearer '+actor).send(body);
    const template=(await admin('',author,{definition:{...REFERENCE_TEMPLATE,id:'studio_link_fixture',category:'other',purpose:'garment',review:'experimental',
      studioMapping:{garmentTypeId,measurementTemplateId,measurementTemplateVersion:1,fields:{width:'across',height:'along'}}},
      cases:[{...REFERENCE_INPUT,name:'Independent panels',source:'Synthetic test dimensions',
        expected:['curved_panel','straight_panel'].map(piece=>({piece,edge:'assembly',lengthMm:200,toleranceMm:0.1}))}]}).expect(201)).body.data.id;
    await admin('/'+template+'/submit-review',author).expect(200);
    await admin('/'+template+'/approve',reviewer,{reviewerCredentials:'Fixture reviewer',draftingSource:'Analytical fixture',
      independentReference:'Known rectangular panel lengths',limitations:'Evaluation only'}).expect(200);
    await admin('/'+template+'/publish',reviewer).expect(200);

    const body={...draft,templateId:template,title:'Order-linked evaluation',measurements:{},studio:selection};
    const createLinked=()=>call('post','/projects',member,org).set('Idempotency-Key',randomUUID()).send(body);
    await createLinked().expect(404);
    await studio('/orders/'+order+'/confirm',{version:1}).expect(200);
    const pinned=(await call('post','/template-library/'+template+'/studio-input',member,org).send(selection).expect(200)).body.data;
    expect(pinned).toMatchObject({revisionId:m.versionId,measurements:{width:{value:'12.000',unit:'cm'}}});
    const saved=(await createLinked().expect(201)).body.data;
    const url='/projects/'+saved.id;
    await studio('/customers/'+customer+'/measurements/'+m.id+'/versions',{...measured,version:1,values:{across:'13',along:'21'}}).expect(201);
    await call('post',url+'/versions',member,org).set('Idempotency-Key',randomUUID()).send({
      engineVersion:CAD_ENGINE_VERSION,templateVersion:1,templateId:template,measurements:{},parameters:{bow:40},parentId:saved.revisionId,
    }).expect(201);
    const reopened=(await call('get',url,member,org).expect(200)).body.data;
    expect(reopened.content.snapshot).toMatchObject({source:'studio',values:{width:{value:'12.000',microns:'120000'}},
      studio:{orderId:order,garmentId:garment!.id,revisionId:m.versionId}});
    await call('get',url,limited,org).expect(404);
    await call('post',url+'/exports',limited,org).set('Idempotency-Key',randomUUID()).send({revisionId:saved.revisionId,format:'svg'}).expect(404);
    const job=(await call('post',url+'/nesting',member).set('Idempotency-Key',randomUUID()).send({
      revisionId:reopened.revisionId,fabric:{material:'main',widthMm:320,selvageMm:10,spacingMm:5,endMarginMm:5,directional:true,fold:'open'},
    }).expect(202)).body.data.id;
    await processCadMarker(fixture.db,job);
    const markerPath='/nesting/'+job;
    const placed=(await call('get',markerPath,member).expect(200)).body.data.layout;
    const marker=(await call('post',markerPath+'/versions',member).set('Idempotency-Key',randomUUID())
      .send({parentId:null,placements:placed.placements}).expect(201)).body.data;
    const estimates='/api/v1/studio/orders/'+order+'/garments/'+garment!.id+'/cad-estimates';
    const plan=await request(app).get(estimates).set('Authorization','Bearer '+member).set('X-Organization-Id',org).expect(200);
    expect(plan.body.data.items).toEqual([expect.objectContaining({id:marker.id,material:'main',requiredLengthMm:240,markerVersion:1,projectVersion:2})]);
    const blocked=await request(app).get(estimates).set('Authorization','Bearer '+limited).set('X-Organization-Id',org).expect(200);
    expect(blocked.body.data.items).toEqual([]);
  });
});
