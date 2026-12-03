import { strict as assert } from 'node:assert';
import { randomUUID } from 'node:crypto';
import { readFile,writeFile } from 'node:fs/promises';
import { performance } from 'node:perf_hooks';
import { Pool } from 'pg';
import { renderStudioDocument } from '../src/modules/studio/documents.js';

const url=process.env.STUDIO_TEST_DATABASE_URL;
if(!url) throw new Error('Set STUDIO_TEST_DATABASE_URL to a disposable PostgreSQL cluster.');
const control=new Pool({connectionString:url,max:1});
const name='tailorpath_studio_'+randomUUID().replaceAll('-','').slice(0,12);
const target=new URL(url);
target.pathname='/'+name;
const db=new Pool({connectionString:target.toString(),max:12});
const buyer='e3000000-0000-4000-8000-000000000004', operator='e3000000-0000-4000-8000-000000000003';
const offer='e3000000-0000-4000-8000-000000000053', location='e3000000-0000-4000-8000-000000000063';
const org=randomUUID(),other=randomUUID(),staff=randomUUID();
const read=(path:string)=>readFile(new URL(path,import.meta.url),'utf8');
async function run<T>(sql:string,args:unknown[]=[]):Promise<T> {
  return (await db.query<{data:T}>(sql,args)).rows[0]!.data;
}
const audit='studio-postgres-fixture';
let created=false;
try {
  await control.query(`CREATE DATABASE "${name}"`);
  created=true;
  for(const path of ['../tests/helpers/supabase-shim.sql','../schema.sql','../seed.sql']) await db.query(await read(path));
  await db.query("SET app.allow_marketplace_fixtures='on';\n"+await read('../supabase/fixtures/marketplace.sql'));
  await db.query("INSERT INTO auth.users(id,email) VALUES($1,'studio-worker@example.test')",[staff]);
  await db.query('SELECT public.identity_initialize($1,NULL)',[staff]);
  for(const id of [org,other]) {
    await db.query(`INSERT INTO public.organizations(id,owner_user_id,org_type,trade_name,legal_name,slug,verification_status)
      VALUES($1::uuid,$2,'tailor_business','Studio Verification','Studio Verification',$1::uuid::text,'approved')`,[id,buyer]);
    await db.query("INSERT INTO public.organization_members(organization_id,user_id,member_role,status) VALUES($1,$2,'owner','active')",[id,buyer]);
    await run('SELECT public.studio_settings($1,$2,$3,$4) AS data',[buyer,id,
      {name:'Rose Thread Studio',city:'Hyderabad',pin:'500034',invoicePrefix:'ROSE',unit:'in'},audit]);
  }
  await db.query("INSERT INTO public.organization_members(organization_id,user_id,member_role,status) VALUES($1,$2,'manager','active')",[org,staff]);
  const customer=(await run<{id:string}>('SELECT public.studio_customer_save($1,$2,NULL,$3,$4,$5) AS data',
    [buyer,org,randomUUID(),{name:'Anika Rao',phone:'+919999988887'},audit])).id;
  const garmentType=await run<string>("SELECT id AS data FROM public.garment_types WHERE code='shirt'");
  const registered=await Promise.all(Array.from({length:5},(_,index)=>run<{id:string}>('SELECT public.studio_save_operation($1,$2,$3,$4,$5,$6) AS data',
    [buyer,org,'staff',randomUUID(),{name:'Operator '+(index+1),role:'tailor'},audit])));
  const key=randomUUID();
  const orderDraft={customerId:customer,dueAt:'2026-12-20T13:00:00.000Z',priority:'urgent',
    garments:Array.from({length:5},(_,index)=>({garmentTypeId:garmentType,title:'Garment '+(index+1),quantity:1,workflow:'alteration'}))};
  const create=()=>run<{id:string}>('SELECT public.studio_create_order($1,$2,$3,$4,$5) AS data',[buyer,org,key,orderDraft,audit]);
  const queued=await Promise.all(Array.from({length:6},create));
  assert.equal(new Set(queued.map((item)=>item.id)).size,1);
  const order=queued[0]!.id;
  await run('SELECT public.studio_confirm_order($1,$2,$3,1,$4) AS data',[buyer,org,order,audit]);
  type Garment={id:string;title:string;stage:string;version:number};
  type Order={garments:Garment[];status:string};
  const view=(id=org)=>run<Order|null>('SELECT public.studio_order_view($1,$2,$3) AS data',[buyer,id,order]);
  const before=(await view())!;
  assert.equal(await view(other),null);
  assert.equal(before.garments.length,5);
  await Promise.all(before.garments.map((garment,index)=>run('SELECT public.studio_assign($1,$2,$3,$4,$5,$6) AS data',
    [buyer,org,order,garment.id,{staffId:registered[index]!.id,stage:'alteration'},audit])));
  const focus=before.garments[0]!;
  const move=(actor:string,version:number,stage:string)=>run<{stage:string;version:number}>(
    'SELECT public.studio_garment_update($1,$2,$3,$4,$5,$6) AS data',[actor,org,order,focus.id,{version,stage},audit]);
  const start=performance.now();
  const race=await Promise.allSettled([move(buyer,focus.version,'alteration'),move(staff,focus.version,'alteration')]);
  assert.equal(race.filter((answer)=>answer.status==='fulfilled').length,1);
  assert.ok(race.some((answer)=>answer.status==='rejected'&&answer.reason.code==='TP409'));
  console.log(JSON.stringify({case:'garment contention',requests:2,accepted:1,stale:1,elapsedMs:Number((performance.now()-start).toFixed(2))}));
  await move(buyer,focus.version+1,'quality_check');
  await move(buyer,focus.version+2,'ready');
  assert.equal((await view())?.status,'partially_ready');
  await move(buyer,focus.version+3,'delivered');
  const partial=(await view())!;
  assert.equal(partial.status,'partially_delivered');
  assert.equal(partial.garments.filter((garment)=>garment.stage==='confirmed').length,4);

  const receiptId=(await run<{id:string}>('SELECT public.studio_record_receipt($1,$2,$3,$4,$5,$6) AS data',
    [buyer,org,order,randomUUID(),{amountMinor:'25000',method:'cash'},audit])).id;
  const issue=()=>run<{id:string;status:string}>('SELECT public.studio_issue_document($1,$2,$3,$4,$5) AS data',
    [buyer,org,order,{kind:'payment_receipt',receiptId},audit]);
  const documents=await Promise.all([issue(),issue()]);
  assert.equal(documents[0].id,documents[1].id);
  const pdf=await renderStudioDocument(await run('SELECT public.studio_document_job($1) AS data',[documents[0].id]));
  assert.equal(pdf.subarray(0,4).toString(),'%PDF');
  if(process.env.STUDIO_PDF_OUTPUT) await writeFile(process.env.STUDIO_PDF_OUTPUT,pdf);
  await db.query('SELECT public.studio_document_published($1)',[documents[0].id]);
  assert.equal((await issue()).status,'ready');
  await assert.rejects(db.query("UPDATE public.studio_documents SET snapshot='{}' WHERE id=$1",[documents[0].id]),{code:'23514'});

  await db.query("INSERT INTO public.commerce_delivery_rates(location_id,destination_pin,label,shipping_minor,cod_allowed) VALUES($1,'560001','Local tariff',5000,true)",[location]);
  const address=randomUUID();
  await db.query(`INSERT INTO public.addresses(id,user_id,label,recipient_name,phone_e164,line1,city,state,pin_code)
    VALUES($1,$2,'Home','Studio buyer','+919999999999','Test Market','Bengaluru','Karnataka','560001')`,[address,buyer]);
  const cart=await run<{items:{id:string;offerId:string}[]}>('SELECT public.commerce_edit_cart($1,$2,$3,$4) AS data',
    [buyer,randomUUID(),'merge',{items:[{offerId:offer,quantity:'1.5'}]}]);
  const quote=await run<{id:string;quoteToken:string}>('SELECT public.commerce_create_checkout($1,$2,$3,$4) AS data',
    [buyer,randomUUID(),address,cart.items.filter((item)=>item.offerId===offer).map((item)=>item.id)]);
  const commerce=await run<{orderId:string}>('SELECT public.commerce_confirm_checkout($1,$2,$3,$4,$5) AS data',
    [buyer,quote.id,randomUUID(),quote.quoteToken,'cod']);
  const line=(await db.query<{id:string;child:string}>('SELECT id,vendor_order_id AS child FROM public.order_items WHERE order_id=$1',[commerce.orderId])).rows[0]!;
  const stock=(await run<{id:string}>('SELECT public.studio_stock_create($1,$2,$3,$4) AS data',
    [buyer,org,{name:'Cambric fabric',category:'fabric',unit:'meters',reorder:'1'},audit])).id;
  const receive=()=>run<{id:string;quantity:string}|null>('SELECT public.studio_procure($1,$2,$3,$4,$5) AS data',[buyer,org,line.id,stock,audit]);
  assert.equal(await receive(),null);
  for(const [action,details] of [['pack',{}],['ship',{carrier:'Fixture carrier',tracking:'STUDIO-FIXTURE-1'}],['delivered',{}]] as const) {
    await run('SELECT public.commerce_fulfill_order($1,NULL,$2,$3,$4,$5) AS data',[operator,line.child,action,{...details,reason:"Verified fixture fulfillment"},audit]);
  }
  const receipts=await Promise.all(Array.from({length:6},receive));
  assert.ok(receipts.every((item)=>item?.id===line.id&&Number(item.quantity)===1.5));
  assert.equal(await run<string>('SELECT qty_on_hand::text AS data FROM public.tailor_inventory WHERE id=$1',[stock]),'1.500');
  assert.equal(await run<number>('SELECT count(*)::int AS data FROM public.studio_procurement_receipts WHERE order_item_id=$1',[line.id]),1);
  await db.query('SELECT public.studio_collect_alerts()');
  await db.query('SELECT public.studio_collect_alerts()');
  const client=await db.connect();
  try {
    await client.query('SET ROLE authenticated');
    for(const table of ['tailor_customers','studio_receipts','studio_documents','studio_quotes']) {
      await assert.rejects(client.query('SELECT * FROM public.'+table),{code:'42501'});
    }
  } finally {
    await client.query('RESET ROLE');
    client.release();
  }
  console.log(JSON.stringify({case:'retry-safe drafts, private documents and delivered marketplace reception',draftSubmissions:6,orders:1,
    independentGarments:5,pdfBytes:pdf.length,receivingRequests:6,receiptCount:1,onHandMeters:1.5}));
} finally {
  await db.end();
  if(created) await control.query(`DROP DATABASE "${name}" WITH (FORCE)`);
  await control.end();
}
