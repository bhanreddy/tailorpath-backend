import { strict as assert } from 'node:assert';
import { randomUUID } from 'node:crypto';
import { readFile,writeFile } from 'node:fs/promises';
import { performance } from 'node:perf_hooks';
import { Pool } from 'pg';
import { renderServiceReport } from '../src/modules/service/reports.js';

const url=process.env.SERVICE_TEST_DATABASE_URL;
if (!url) throw new Error('Set SERVICE_TEST_DATABASE_URL to a disposable PostgreSQL cluster.');
const control=new Pool({ connectionString:url,max:1 });
const name='tailorpath_service_'+randomUUID().replaceAll('-','').slice(0,16);
const target=new URL(url);
target.pathname='/'+name;
const db=new Pool({ connectionString:target.toString(),max:12 });
const buyer='e3000000-0000-4000-8000-000000000004',buyer2='e3000000-0000-4000-8000-000000000002';
const technician='e3000000-0000-4000-8000-000000000001',operator='e3000000-0000-4000-8000-000000000003';
const reviewer='e5000000-0000-4000-8000-000000000019';
const address='e5000000-0000-4000-8000-000000000005',otherAddress='e5000000-0000-4000-8000-000000000006';
const read=(path:string)=>readFile(new URL(path,import.meta.url),'utf8');
async function data<T>(sql:string,params:unknown[]=[]):Promise<T> {
  return (await db.query<{data:T}>(sql,params)).rows[0]!.data;
}
let created=false;
try {
  await control.query(`CREATE DATABASE "${name}"`);created=true;
  for(const path of ['../tests/helpers/supabase-shim.sql','../schema.sql','../seed.sql']) await db.query(await read(path));
  await db.query("SET app.allow_marketplace_fixtures='on';\n"+await read('../supabase/fixtures/marketplace.sql'));
  await db.query("SET app.allow_service_fixtures='on';\n"+await read('../supabase/fixtures/service.sql'));
  const service=(await db.query<{id:string}>("SELECT id FROM public.services WHERE slug='doorstep-machine-inspection'")).rows[0]!.id;
  await db.query("UPDATE public.services SET estimated_duration_mins=60,warranty_days=30,service_policy=service_policy||'{\"payment\":\"no_charge\"}' WHERE id=$1",[service]);
  await db.query("INSERT INTO auth.users(id,email) VALUES($1,'service-finance@example.test')",[reviewer]);
  await db.query('SELECT public.identity_initialize($1,NULL)',[reviewer]);
  await db.query(`INSERT INTO public.user_roles(user_id,role_id) SELECT user_id,r.id FROM (VALUES($1::uuid),($2::uuid)) actor(user_id)
    CROSS JOIN public.roles r WHERE r.code='finance_operator' ON CONFLICT DO NOTHING`,[operator,reviewer]);
  await data('SELECT public.service_set_commission($1,$2,$3) AS data',[operator,
    { rateBps:500,flatMinor:'100',taxBps:1800,holdDays:0,excludeParts:true,from:'2020-01-01T00:00:00Z' },'service-fixture']);
  const day=(await db.query<{day:string}>("SELECT ((now() AT TIME ZONE 'Asia/Kolkata')::date+1)::text AS day")).rows[0]!.day;
  const options=(actor:string,addr:string)=>data<{priceToken:string;slots:{start:string}[]}>(
    'SELECT public.service_booking_options($1,$2,$3,$4,$5,$6) AS data',[actor,service,addr,'Usha','domestic',day]);
  const [one,two]=await Promise.all([options(buyer,address),options(buyer2,otherAddress)]);
  assert.ok(one.slots.length>3 && two.slots.length>3);
  const place=(actor:string,addr:string,start:string,priceToken:string)=>data<{id:string}>(
   'SELECT public.service_create_booking($1,$2,$3,true,$4) AS data',
   [actor,randomUUID(),{serviceId:service,addressId:addr,brand:'Usha',machineClass:'domestic',start,priceToken,issue:'Machine misses stitches.'},'service-fixture']);
  const start=performance.now();
  const battle=await Promise.allSettled([place(buyer,address,one.slots[0]!.start,one.priceToken),place(buyer2,otherAddress,two.slots[1]!.start,two.priceToken)]);
  const elapsed=performance.now()-start;
  assert.equal(battle.filter(x=>x.status==='fulfilled').length,1);
  const winner=battle[0]!.status==='fulfilled'?buyer:buyer2, book=battle.find(x=>x.status==='fulfilled')!.value.id;
  assert.ok(battle.some(x=>x.status==='rejected' && (x.reason as {code:string}).code==='TP409'));
  const list=await db.query<{status:string}>('SELECT status FROM public.service_appointments');
  assert.deepEqual(list.rows,[{status:'offered'}]);
  const view=(actor:string,role:string,id=book)=>data<Record<string,unknown>|null>('SELECT public.service_booking_view($1,$2,$3) AS data',[actor,id,role]);
  assert.equal((await view(technician,'technician'))?.address,null);
  assert.equal(await view(winner===buyer?buyer2:buyer,'customer'),null);
  const action=(actor:string,cmd:string)=>data('SELECT public.service_booking_action($1,$2,$3,$4,$5) AS data',[actor,book,cmd,{},'service-fixture']);
  const accept=await Promise.allSettled([action(technician,'accept'),action(technician,'accept')]);
  assert.equal(accept.filter(x=>x.status==='fulfilled').length,1);
  assert.ok((await view(technician,'technician'))?.address);
  console.log(JSON.stringify({ case:'overlapping starts and concurrent acceptance',requests:2,holds:1,accepted:1,elapsedMs:Number(elapsed.toFixed(2)) }));
  await db.query(`UPDATE public.service_appointments SET starts_at=now()+interval '5 minutes',ends_at=now()+interval '65 minutes',
   blocked_period=tstzrange(now()+interval '5 minutes',now()+interval '95 minutes','[)') WHERE booking_id=$1`,[book]);
  const pass=await data<{code:string}>('SELECT public.service_arrival_code($1,$2) AS data',[winner,book]);
  const wrong=pass.code==='000000'?'999999':'000000';
  const verify=(code:string)=>data<{valid:boolean}>('SELECT public.service_verify_arrival($1,$2,$3,NULL,$4) AS data',[technician,book,code,'service-fixture']);
  assert.equal((await verify(wrong)).valid,false);
  assert.equal((await verify(pass.code)).valid,true);
  await assert.rejects(verify(pass.code),{code:'TP409'});
  await data('SELECT public.service_record_inspection($1,$2,$3,$4) AS data',[technician,book,{diagnosis:'The needle requires adjustment.',condition:'intermittent',observations:'Checked threading.'},'service-fixture']);
  const offer='e3000000-0000-4000-8000-000000000055';
  await db.query("UPDATE public.vendor_offers SET sell_unit='piece',inventory_per_unit=1,pack_size=1,unit_price_minor=1400 WHERE id=$1",[offer]);
  const inventory=(await db.query<{id:string}>(`UPDATE public.inventories i SET available_qty=0 FROM public.vendor_offers o WHERE o.id=$1 AND i.sku_id=o.sku_id
   RETURNING i.id`,[offer])).rows[0]!.id;
  const mapped=await data<{id:string}>('SELECT public.service_configure($1,$2,$3,$4) AS data',[operator,'part',
    { offerId:offer,inventoryId:inventory,brand:'Usha',machineClass:'domestic',active:true },'service-fixture']);
  const quote=await data<{id:string;version:number;totalMinor:string}>('SELECT public.service_submit_quote($1,$2,$3,$4,$5) AS data',
    [technician,book,randomUUID(),{lines:[{kind:'labor',description:'Adjust needle alignment',quantity:1,unitMinor:'15000'},
      {kind:'spare_part',partId:mapped.id,quantity:1}],validHours:12,estimatedMinutes:30,
      terms:'Labour and alignment only.'},'service-fixture']);
  const approve=(amount:string)=>data('SELECT public.service_respond_quote($1,$2,$3,$4,$5,true,$6) AS data',
   [winner,book,quote.id,randomUUID(),{action:'approve',version:quote.version,totalMinor:amount},'service-fixture']);
  await assert.rejects(approve('1'),{code:'TP409'});
  await assert.rejects(approve('16400'),{code:'TP411'});
  assert.equal((await db.query('SELECT count(*)::int AS count FROM public.service_payment_purposes WHERE quote_id=$1',[quote.id])).rows[0]!.count,0);
  await db.query('UPDATE public.inventories SET available_qty=1 WHERE id=$1',[inventory]);
  await approve('16400');
  await assert.rejects(db.query("UPDATE public.service_quotes SET snapshot='{}' WHERE id=$1",[quote.id]),{code:'23514'});
  const work=(actor:string,payload:Record<string,unknown>)=>data('SELECT public.service_work_action($1,$2,$3,$4,$5) AS data',
   [actor,book,payload.action,payload,'service-fixture']);
  await assert.rejects(work(technician,{action:'start'}),{code:'TP409'});
  const pay=(await db.query<{id:string}>('SELECT payment_id AS id FROM public.service_payment_purposes WHERE quote_id=$1',[quote.id])).rows[0]!.id;
  const attach=async(payment:string,reference:string,amount:string)=>{
   await db.query('SELECT public.commerce_claim_intent($1)',[payment]);
   await db.query('SELECT public.commerce_attach_intent($1,$2,$3,$4)',[payment,reference,amount,'INR']);
  };
  await attach(pay,'order_ServiceFixture','16400');
  const capture=async(reference:string,providerPayment:string,amount:string)=>data('SELECT public.commerce_apply_capture($1,$2,$3,$4) AS data',
    [reference,providerPayment,amount,'INR']);
  const captures=await Promise.all(Array.from({length:8},()=>capture('order_ServiceFixture','pay_ServiceFixture','16400')));
  assert.ok(captures.every(x=>x==='confirmed'));
  assert.deepEqual((await db.query("SELECT count(*)::int AS count FROM public.commerce_ledger_transactions WHERE kind='capture' AND reference_id=$1",[pay])).rows,[{count:1}]);
  await work(technician,{action:'start'});
  const completed={action:'report',outcome:'repaired',notes:'Aligned the needle and tested stitching.',checks:['Test stitching']};
  await assert.rejects(work(technician,completed),{code:'TP409'});
  await work(technician,{...completed,installedPartIds:[mapped.id]});
  await work(winner,{action:'confirm'});
  assert.equal((await view(winner,'customer'))?.status,'completed');
  assert.deepEqual((await db.query('SELECT available_qty::text,reserved_qty::text FROM public.inventories WHERE id=$1',[inventory])).rows,
    [{available_qty:'0',reserved_qty:'0'}]);
  const document=(await db.query<{id:string}>('SELECT id FROM public.service_documents WHERE booking_id=$1',[book])).rows[0]!.id;
  const report=await data('SELECT public.service_report_job($1) AS data',[document]);
  const pdf=await renderServiceReport(report);
  assert.equal(pdf.subarray(0,5).toString(),'%PDF-');
  if(process.env.SERVICE_VERIFY_PDF_PATH) await writeFile(process.env.SERVICE_VERIFY_PDF_PATH,pdf);
  await db.query('SELECT public.service_report_published($1)',[document]);
  await assert.rejects(db.query("UPDATE public.service_documents SET snapshot='{}' WHERE id=$1",[document]),{code:'23514'});
  const settlement=await data<{id:string;payableMinor:string}>('SELECT public.service_prepare_settlement($1,$2,$3,$4) AS data',
    [operator,book,'Completed service proceeds.','service-fixture']);
  assert.equal(settlement.payableMinor,'15397');
  await assert.rejects(data('SELECT public.service_approve_settlement($1,$2,$3,$4) AS data',
    [operator,settlement.id,'Independent approval required.','service-fixture']),{code:'42501'});
  const approved=await data<{status:string}>('SELECT public.service_approve_settlement($1,$2,$3,$4) AS data',
    [reviewer,settlement.id,'Verified collection evidence.','service-fixture']);
  assert.equal(approved.status,'approved');
  const claim=await data<{id:string}>('SELECT public.service_warranty_action($1,$2,$3,$4,$5) AS data',
   [winner,book,randomUUID(),{action:'request',reason:'The same issue returned.'},'service-fixture']);
  await data('SELECT public.service_warranty_action($1,$2,$3,$4,$5) AS data',
   [operator,claim.id,randomUUID(),{action:'approve',reason:'Covered defect.'},'service-fixture']);
  const appt=(await options(winner,winner===buyer?address:otherAddress)).slots[3]!.start;
  const rework=await data<{bookingId:string}>('SELECT public.service_warranty_action($1,$2,$3,$4,$5) AS data',
   [operator,claim.id,randomUUID(),{action:'schedule',reason:'Warranty rework approved.',start:appt},'service-fixture']);
  assert.equal((await db.query('SELECT count(*)::int AS count FROM public.service_payment_purposes WHERE booking_id=$1',[rework.bookingId])).rows[0]!.count,0);
  console.log(JSON.stringify({case:'quote integrity, stocks, arrival, payment and warranty',captureReplays:8,ledgerGroups:1,quoteTampering:'rejected',
    unavailablePart:'approval rejected',installedStock:'committed once',arrivalReplay:'rejected',warrantyVisitCharge:0,pdfBytes:pdf.length,
    technicianPayableMinor:settlement.payableMinor,settlementState:approved.status}));
  const warrantyAction=(actor:string,cmd:string,body:Record<string,unknown>)=>data<{status?:string}>(
    'SELECT public.service_booking_action($1,$2,$3,$4,$5) AS data',[actor,rework.bookingId,cmd,body,'service-fixture']);
  await warrantyAction(technician,'accept',{});
  await assert.rejects(warrantyAction(winner,'no-show',{reason:'Too early to report.'}),{code:'TP409'});
  await db.query(`UPDATE public.service_appointments SET starts_at=now()-interval '20 minutes',ends_at=now()+interval '40 minutes',
   blocked_period=tstzrange(now()-interval '20 minutes',now()+interval '70 minutes','[)') WHERE booking_id=$1`,[rework.bookingId]);
  assert.equal((await warrantyAction(winner,'no-show',{reason:'Technician did not arrive.'})).status,'no_show');
  const recovery=(await options(winner,winner===buyer?address:otherAddress)).slots[4]!.start;
  await warrantyAction(operator,'reschedule',{reason:'Replacement appointment approved.',start:recovery});
  assert.deepEqual((await db.query('SELECT status FROM public.service_appointments WHERE booking_id=$1 ORDER BY created_at,id',[rework.bookingId])).rows,
    [{status:'no_show'},{status:'offered'}]);
  console.log(JSON.stringify({case:'no-show and rescheduling',prematureReport:'rejected',oldVisit:'no_show',newVisit:'offered'}));

  const dispute=await data<{id:string}>('SELECT public.service_customer_feedback($1,$2,$3,$4,$5) AS data',
    [winner,book,randomUUID(),{action:'dispute',reason:'billing',message:'The customer reported an incorrect charge.'},'service-fixture']);
  assert.equal((await db.query('SELECT status FROM public.settlements WHERE id=$1',[settlement.id])).rows[0]!.status,'on_hold');
  const resolve=(payload:Record<string,unknown>)=>data('SELECT public.service_resolve_dispute($1,$2,$3,$4) AS data',
    [operator,dispute.id,payload,'service-fixture']);
  await resolve({action:'refund',reason:'Approved partial correction.',paymentId:pay,refundMinor:'900'});
  await assert.rejects(resolve({action:'resolve',reason:'Cannot close ahead of the approved correction.'}),{code:'TP409'});
  const refund=(await db.query<{id:string}>('SELECT id FROM public.refunds WHERE payment_id=$1',[pay])).rows[0]!.id;
  await db.query('SELECT public.commerce_approve_refund($1,$2,(SELECT public.commerce_refund_review_version(r,p) FROM public.refunds r JOIN public.payments p ON p.id=r.payment_id WHERE r.id=$2),$3,$4)',[reviewer,refund,'Independent refund approval.','service-fixture']);
  await db.query('SELECT public.commerce_record_refund($1,$2,$3,$4,$5,$6)',[refund,'rfnd_ServiceFixture','pay_ServiceFixture','900','INR','processed']);
  assert.equal((await db.query('SELECT status FROM public.disputes WHERE id=$1',[dispute.id])).rows[0]!.status,'resolved_refund');
  assert.equal((await db.query('SELECT status FROM public.settlements WHERE id=$1',[settlement.id])).rows[0]!.status,'on_hold');
  console.log(JSON.stringify({case:'disputed service refund',refundMinor:'900',dispute:'resolved_refund',settlement:'on_hold'}));

  await db.query("UPDATE public.services SET service_policy=service_policy||'{\"payment\":\"inspection\"}' WHERE id=$1",[service]);
  const paid=(await options(buyer,address));
  const late=await place(buyer,address,paid.slots[paid.slots.length-1]!.start,paid.priceToken);
  const old=(await db.query<{id:string;appointment_id:string}>("SELECT payment_id AS id,appointment_id FROM public.service_payment_purposes WHERE booking_id=$1",[late.id])).rows[0]!;
  await attach(old.id,'order_LateServiceFixture','5000');
  await db.query("UPDATE public.service_appointments SET expires_at=now()-interval '1 second' WHERE id=$1",[old.appointment_id]);
  assert.equal(await capture('order_LateServiceFixture','pay_LateServiceFixture','5000'),'reconciliation');
  await Promise.all([db.query('SELECT public.service_expire_appointment($1)',[old.appointment_id]),
   ...Array.from({length:6},()=>capture('order_LateServiceFixture','pay_LateServiceFixture','5000'))]);
  assert.equal((await view(buyer,'customer',late.id))?.status,'cancelled');
  assert.equal((await db.query('SELECT count(*)::int AS count FROM public.refunds WHERE payment_id=$1',[old.id])).rows[0]!.count,1);
  const client=await db.connect();
  try {
    await client.query('SET ROLE authenticated');
    await assert.rejects(client.query('SELECT * FROM public.service_bookings'),{code:'42501'});
    await assert.rejects(client.query('SELECT public.service_booking_view($1,$2,$3)',[buyer,book,'admin']),{code:'42501'});
  } finally { await client.query('RESET ROLE');client.release(); }
  console.log(JSON.stringify({case:'late payment and direct table security',lateCaptureReplays:6,refundRequests:1,booking:'cancelled',directDataAndFunction:'denied'}));
} finally {
  await db.end();
  if(created) await control.query(`DROP DATABASE "${name}"`);
  await control.end();
}
