import { randomUUID } from 'node:crypto';
import request from 'supertest';
import { afterAll,beforeAll,describe,expect,it,vi } from 'vitest';
import { publishStudioDocument } from '../../src/modules/studio/documents.js';
import { createApp } from '../../src/app.js';
import { createTestDatabase,type TestPostgresContext } from '../helpers/pgliteDb.js';

vi.mock('../../src/database/supabase.js',()=>({
  getSupabaseAdminClient:()=>({storage:{from:(bucket:string)=>({
    upload:async(path:string,bytes:Buffer)=>({error:
      (bucket==='invoices'&&path.startsWith('studio/')&&bytes.subarray(0,4).toString()==='%PDF') ||
      (bucket==='catalog-private'&&path.startsWith('studio-design/')&&bytes[0]===137)?null:{statusCode:'400'}}),
    createSignedUrl:async()=>({data:{signedUrl:'https://storage.example.test/temporary-studio-file'},error:null}),
    remove:async()=>({error:null}),
  })}}),
}));

describe('Tailor Studio',()=>{
  const owner=randomUUID(),employee=randomUUID(),org=randomUUID(),other=randomUUID();
  const workspace={name:'Rose Thread Studio',city:'Hyderabad',pin:'500034',unit:'in',invoicePrefix:'ROSE'};
  let ctx:TestPostgresContext;
  let app:ReturnType<typeof createApp>;
  let customer:string,garmentType:string,template:string,measurement:string,revision:string,order:string;
  const call=(method:'get'|'post'|'patch',path:string,actor=owner,scope=org) => request(app)[method]('/api/v1/studio'+path)
    .set('Authorization','Bearer '+actor).set('X-Organization-Id',scope);
  const post=(path:string,body:object,key=randomUUID())=>call('post',path).set('Idempotency-Key',key).send(body);
  beforeAll(async()=>{
    ctx=await createTestDatabase();
    app=createApp({dbOverride:ctx.db,authDeps:{verifyJwt:async (token)=>({sub:token})}});
    for(const actor of [owner,employee]) {
      await ctx.db.query('INSERT INTO auth.users(id,email) VALUES($1,$2)',[actor,actor+'@example.test']);
      await request(app).get('/api/v1/profile').set('Authorization','Bearer '+actor).expect(200);
    }
    for(const scope of [org,other]) {
      await ctx.db.query(`INSERT INTO public.organizations(id,owner_user_id,org_type,trade_name,legal_name,slug,verification_status)
        VALUES($1::uuid,$2,'tailor_business','Studio Test','Studio Test',$1::uuid::text,'approved')`,[scope,owner]);
      await ctx.db.query("INSERT INTO public.organization_members(organization_id,user_id,member_role,status) VALUES($1,$2,'owner','active')",[scope,owner]);
    }
    await ctx.db.query("INSERT INTO public.organization_members(organization_id,user_id,member_role,status) VALUES($1,$2,'tailor','active')",[org,employee]);
    await call('patch','/workspace').send(workspace).expect(200);
    await call('patch','/workspace',owner,other).send({...workspace,name:'Second Studio'}).expect(200);
  });
  afterAll(async()=>ctx?.pg.close());

  it('isolates contacts across two workspaces even for a shared owner',async()=>{
    const payload={name:'Anika Rao',phone:'+919999988887'};
    const key=randomUUID();
    const first=await post('/customers',payload,key).expect(201);
    customer=first.body.data.id;
    expect((await post('/customers',payload,key).expect(201)).body.data.id).toBe(customer);
    await post('/customers',{...payload,name:'Different name'},key).expect(409);
    await call('get','/customers/'+customer,owner,other).expect(404);
    expect((await call('get','/customers',owner,other).expect(200)).body.data.items).toEqual([]);
    await call('get','/customers',employee).expect(403);
    const response=await call('get','/workspace',employee).expect(200);
    expect(response.body.data.permissions).toContain('production');
    expect(response.body.data.permissions).not.toContain('finance');
  });

  it('preserves exact fractional measurements and freezes the selected revision on an idempotent multi-garment draft',async()=>{
    garmentType=(await call('get','/garments').expect(200)).body.data.find((item:{code:string})=>item.code==='shirt').id;
    const configured=await post('/templates',{garmentTypeId:garmentType,name:'Custom shirt',unit:'in',
      fields:[{key:'chest',label:'Chest',required:true,min:'10',max:'80'}]}).expect(201);
    template=configured.body.data.id;
    const path='/customers/'+customer+'/measurements';
    const payload={templateId:template,label:'Tailored shirt',unit:'in',measuredOn:'2026-11-28',values:{chest:'34 1/64'}};
    const first=await post(path,payload).expect(201);
    measurement=first.body.data.id;revision=first.body.data.versionId;
    const updated=await post(path+'/'+measurement+'/versions',{...payload,version:1,values:{chest:'35'}}).expect(201);
    expect(updated.body.data.version).toBe(2);
    const versions=(await call('get',path+'/'+measurement+'/versions').expect(200)).body.data.items;
    expect(versions).toContainEqual(expect.objectContaining({id:revision,values:{chest:{value:'34 1/64',unit:'in',microns:'863996.875'}}}));
    const key=randomUUID();
    const data={customerId:customer,dueAt:'2026-12-05T13:00:00.000Z',priority:'normal',
      garments:[{garmentTypeId:garmentType,measurementVersionId:revision,quantity:1},{garmentTypeId:garmentType,quantity:1,workflow:'alteration'}]};
    const response=await post('/orders',data,key).expect(201);
    order=response.body.data.id;
    expect((await post('/orders',data,key).expect(201)).body.data.id).toBe(order);
    const view=await call('get','/orders/'+order).expect(200);
    expect(view.body.data.garments).toHaveLength(2);
    const pinned=view.body.data.garments.find((line:{measurement:unknown})=>line.measurement);
    expect(pinned.measurement).toMatchObject({revisionId:revision,version:1});
    await call('get','/orders/'+order,owner,other).expect(404);
    await call('get','/orders/'+order+'/garments/'+pinned.id+'/cad-context',employee).expect(404);
    const cad=(await call('get','/orders/'+order+'/garments/'+pinned.id+'/cad-context').expect(200)).body.data;
    expect(cad).toMatchObject({schemaVersion:1,geometryStatus:'not_generated',measurement:{revisionId:revision}});
    await post('/orders/'+order+'/confirm',{version:1}).expect(200);
    await post(path+'/'+measurement+'/versions',{...payload,version:2,values:{chest:'36'}}).expect(201);
    const existing=(await call('get','/orders/'+order).expect(200)).body.data.garments.find((line:{measurement:unknown})=>line.measurement);
    expect(existing.measurement).toMatchObject({revisionId:revision,version:1,values:{chest:{value:'34 1/64'}}});
  });

  it('rejects stale garment transitions and prevents an assigned employee reading finance',async()=>{
    const view=(await call('get','/orders/'+order).expect(200)).body.data;
    const garment=view.garments.find((g:{measurement:unknown})=>g.measurement);
    const stage='/orders/'+order+'/garments/'+garment.id+'/stage';
    const staff=(await post('/staff',{name:'Stitching staff',role:'tailor',userId:employee}).expect(200)).body.data.id;
    await post('/orders/'+order+'/garments/'+garment.id+'/assignment',{staffId:staff,stage:'stitching'}).expect(201);
    await post(stage,{version:garment.version,stage:'ready'}).expect(409);
    await post(stage,{version:garment.version,stage:'cutting'}).expect(200);
    await post(stage,{version:garment.version,stage:'stitching'}).expect(409);
    const employeeView=(await call('get','/orders/'+order,employee).expect(200)).body.data;
    expect(employeeView).toMatchObject({customer:null,totalMinor:null,canFinance:false});
    expect(employeeView.garments).toHaveLength(1);
    await call('get','/orders/'+order+'/receipts',employee).expect(403);
    await call('get','/finance?start=2026-01-01&end=2026-12-31',employee).expect(403);
  });

  it('deduplicates manual instalments, retains the reversal, and leaves incomplete profit unavailable',async()=>{
    const sale='/orders/'+order+'/receipts';
    const key=randomUUID();
    const payload={amountMinor:'20000',method:'cash'};
    const first=(await post(sale,payload,key).expect(200)).body.data;
    expect((await post(sale,payload,key).expect(200)).body.data).toEqual(first);
    await post(sale,{amountMinor:'15000',method:'upi',reference:'UPI-STUDIO-001'}).expect(200);
    await post(sale,{amountMinor:'15000',method:'upi',reference:'UPI-STUDIO-001'}).expect(409);
    expect((await call('get',sale).expect(200)).body.data).toMatchObject({recordedMinor:'35000',outstandingMinor:'115000'});
    await post(sale,{reversalId:first.id,reason:'Corrected collection'}).expect(200);
    expect((await call('get',sale).expect(200)).body.data).toMatchObject({recordedMinor:'15000',outstandingMinor:'135000'});
    expect((await call('get','/finance?start=2026-01-01&end=2026-12-31').expect(200)).body.data)
      .toMatchObject({outstandingMinor:'135000',profitMinor:null,profitStatus:'incomplete'});
  });

  it('keeps customer fabric custody independent from business stock',async()=>{
    const orderPath='/orders/'+order;
    const garment=(await call('get',orderPath).expect(200)).body.data.garments[0].id;
    const stock=(await post('/stock',{name:'Business cotton',unit:'meters',category:'fabric',reorder:'1'}).expect(201)).body.data.id;
    await post('/stock/'+stock+'/movements',{operation:'purchase',quantity:'5',unitMinor:'2000'}).expect(200);
    const custody=orderPath+'/custody';
    const material=(await post(custody,{operation:'receive',quantity:'3',name:'Customer cotton',unit:'meters',condition:'Intact'}).expect(200)).body.data.id;
    await post(custody,{operation:'allocate',quantity:'2',materialId:material,garmentId:garment}).expect(200);
    await post(custody,{operation:'consume',quantity:'2',materialId:material,garmentId:garment}).expect(200);
    await post(custody,{operation:'return',quantity:'1',materialId:material}).expect(200);
    expect((await call('get',custody).expect(200)).body.data.items[0]).toMatchObject({used:'2.000',returned:'1.000',remaining:'0.000'});
    expect((await call('get','/stock').expect(200)).body.data.items[0]).toMatchObject({onHand:'5.000'});
  });

  it('requires recorded quotation approval, preserves accepted terms, and exposes private document states',async()=>{
    const result=await post('/orders',{customerId:customer,dueAt:'2026-12-10T13:00:00Z',priority:'normal',
      garments:[{garmentTypeId:garmentType,quantity:1,workflow:'alteration',additionsMinor:'30000',discountMinor:'10000'}]}).expect(201);
    const root='/orders/'+result.body.data.id;
    const draft=(await post(root+'/quotes',{action:'create',terms:'Includes lining and one fitting.',validDays:7}).expect(200)).body.data;
    await post(root+'/confirm',{version:1}).expect(409);
    await post(root+'/quotes',{action:'share',quoteId:draft.id,version:draft.version}).expect(200);
    await post(root+'/quotes',{action:'accept',quoteId:draft.id,version:draft.version,note:'Customer approved at fitting appointment.'}).expect(200);
    await post(root+'/quotes',{action:'create',terms:'Different terms.',validDays:7}).expect(409);
    await post(root+'/confirm',{version:1}).expect(200);
    expect((await call('get',root+'/quotes').expect(200)).body.data.items[0])
      .toMatchObject({status:'converted',totalMinor:'95000',terms:'Includes lining and one fitting.'});
    const doc=(await post(root+'/documents',{kind:'order_statement'}).expect(202)).body.data;
    expect((await post(root+'/documents',{kind:'order_statement'}).expect(202)).body.data.id).toBe(doc.id);
    await call('get',root+'/documents',employee).expect(403);
    await call('get',root+'/documents/'+doc.id+'/download',owner,other).expect(404);
    await call('get',root+'/documents/'+doc.id+'/download').expect(404);
    const payload=(await ctx.db.query<{payload:object}>("SELECT payload FROM public.background_jobs WHERE job_type='studio.publish_document'")).rows[0]?.payload;
    expect(payload).toEqual({documentId:doc.id});
    await publishStudioDocument(ctx.db,doc.id);
    expect((await call('get',root+'/documents/'+doc.id+'/download').expect(200)).body.data)
      .toEqual({url:'https://storage.example.test/temporary-studio-file',expiresIn:120});
  });

  it('prevents overlapping appointments and only exposes explicitly published storefront fields',async()=>{
    const slot={customerId:customer,startsAt:'2026-12-10T13:00:00Z',minutes:30,type:'trial'};
    const first=(await post('/appointments',slot).expect(200)).body.data.id;
    await post('/appointments',{...slot,startsAt:'2026-12-10T13:15:00Z'}).expect(409);
    await post('/appointments',{id:first,version:1,status:'completed'}).expect(200);
    await post('/appointments',{...slot,startsAt:'2026-12-10T13:15:00Z'}).expect(200);
    const endpoint='/api/v1/public/tailors/'+org;
    await request(app).get(endpoint).expect(404);
    await call('patch','/workspace').send({...workspace,publicListed:true,publicDescription:'Custom alterations and formalwear.'}).expect(200);
    const published=(await request(app).get(endpoint).expect(200)).body.data;
    expect(published).toEqual({name:workspace.name,city:workspace.city,description:'Custom alterations and formalwear.'});
    await call('patch','/workspace').send(workspace).expect(200);
    await request(app).get(endpoint).expect(404);
  });
  it('pins a private design reference and rejects a cross-workspace download',async()=>{
    const design=(await post('/designs',{name:'Cuff reference',description:'Contrast cuff and piping.',garmentTypeId:garmentType})
      .expect(200)).body.data.id;
    const png=Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/xscAAAAASUVORK5CYII=','base64');
    const object='/designs/'+design+'/reference';
    await call('post',object,owner,other).set('Content-Type','image/png').send(png).expect(404);
    await call('post',object).set('Content-Type','image/png').send(png).expect(201);
    await call('get',object,owner,other).expect(404);
    const draft=await post('/orders',{customerId:customer,dueAt:'2026-12-12T13:00:00Z',priority:'normal',
      garments:[{garmentTypeId:garmentType,quantity:1,workflow:'alteration',designId:design}]}).expect(201);
    const root='/orders/'+draft.body.data.id;
    const garment=(await call('get',root).expect(200)).body.data.garments[0];
    expect(garment.spec.design).toMatchObject({id:design,hasReference:true});
    const link=root+'/garments/'+garment.id+'/design-reference';
    await call('get',link,employee).expect(404);
    await post('/designs',{id:design}).expect(200);
    expect((await call('get',link).expect(200)).body.data.expiresIn).toBe(120);
  });
});
