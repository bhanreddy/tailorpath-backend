import { strict as assert } from 'node:assert';
import { createHash, randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { performance } from 'node:perf_hooks';
import { Pool } from 'pg';

const url=process.env.HYPERLOCAL_TEST_DATABASE_URL;
if (!url) throw new Error('Set HYPERLOCAL_TEST_DATABASE_URL to a disposable PostgreSQL cluster.');
const control=new Pool({connectionString:url,max:1});
const name='tailorpath_hyperlocal_'+randomUUID().replaceAll('-','').slice(0,12);
const target=new URL(url);
target.pathname='/'+name;
const db=new Pool({connectionString:target.toString(),max:8});
const read=(path:string)=>readFile(new URL(path,import.meta.url),'utf8');
const ref=(suffix:string)=>'e3000000-0000-4000-8000-0000000000'+suffix;
const buyer=ref('04'),seller=ref('01'),other=ref('02'),org=ref('11'),location=ref('61');
const store=ref('71'),offer=ref('51'),audit='hyperlocal-postgres-fixture';
let created=false;
async function data<T>(sql:string,args:unknown[]=[]):Promise<T> {
  return (await db.query<{data:T}>(sql,args)).rows[0]!.data;
}
type Quote={id:string;version:number;status:string};
type Checkout={id:string;quoteToken:string;quote:{totalMinor:string};orderId:string};
const rejectedWith=(error:unknown,code:string)=>(error as {code?:string}).code===code;

try {
  await control.query(`CREATE DATABASE "${name}"`);
  created=true;
  for (const path of ['../tests/helpers/supabase-shim.sql','../schema.sql','../seed.sql']) await db.query(await read(path));
  await db.query("SET app.allow_marketplace_fixtures='on';\n"+await read('../supabase/fixtures/marketplace.sql'));

  const coastal=randomUUID(),far=randomUUID(),hidden=randomUUID();
  await db.query(`UPDATE public.local_stores SET latitude=17.438,longitude=78.498,supports_click_and_collect=true WHERE id=$1`,[store]);
  for (const [id,lat,lng,active] of [[coastal,17.48,78.50,true],[far,13.08,80.27,true],[hidden,17.439,78.498,false]] as const) {
    await db.query(`INSERT INTO public.local_stores(id,organization_id,store_name,address_line1,locality,city,state,pin_code,
      latitude,longitude,verification_status,is_active)
      VALUES($1,$2,'Other branch '||$1::uuid::text,'Public market','District','Hyderabad','Telangana','500003',$3,$4,'approved',$5)`,[id,org,lat,lng,active]);
  }
  await db.query(`INSERT INTO public.store_operating_hours(store_id,day_of_week,opens_at,closes_at) VALUES($1,0,'20:00','02:00')`,[coastal]);
  const overnight='2026-11-29T20:00:00Z';
  assert.equal(await data('SELECT public.geo_store_is_open($1,$2,$3) AS data',[coastal,'Asia/Kolkata',overnight]),true);
  await db.query(`INSERT INTO public.store_holiday_hours(store_id,local_date,is_closed) VALUES($1,'2026-11-30',true)`,[coastal]);
  assert.equal(await data('SELECT public.geo_store_is_open($1,$2,$3) AS data',[coastal,'Asia/Kolkata',overnight]),false);
  assert.equal(await data('SELECT public.geo_store_is_open($1,$2,$3) AS data',[far,'Asia/Kolkata',overnight]),null);
  const found=await db.query('SELECT id FROM public.geo_store_radius($1,$2,$3) ORDER BY distance_m,id',[17.438,78.498,6000]);
  assert.deepEqual(found.rows.map((row)=>row.id),[store,coastal]);
  assert.equal((await db.query('SELECT id FROM public.geo_store_radius(91,78,6000)')).rowCount,0);
  assert.ok(await data('SELECT EXISTS(SELECT 1 FROM public.local_store_offers WHERE store_id=$1 AND id=$2) AS data',[store,offer]));
  assert.equal(await data('SELECT EXISTS(SELECT 1 FROM public.local_store_offers WHERE store_id=$1 AND id=$2) AS data',[coastal,offer]),false);

  const sku=await data<string>('SELECT sku_id AS data FROM public.vendor_offers WHERE id=$1',[offer]);
  const physical=async(quantity:number)=>db.query('UPDATE public.inventories SET available_qty=$1 WHERE sku_id=$2 AND location_id=$3',[quantity,sku,location]);
  const selected=(await data<{items:{id:string;offerId:string}[]}>(
    "SELECT public.commerce_edit_cart($1,$2,'merge',$3) AS data",[buyer,randomUUID(),{items:[{offerId:offer,quantity:'1'}]}]))
    .items.filter((line)=>line.offerId===offer).map((line)=>line.id);
  const quote=()=>data<Checkout>('SELECT public.commerce_create_pickup_checkout($1,$2,$3,$4) AS data',[buyer,randomUUID(),store,selected]);
  const confirm=(q:Checkout,method='online')=>data<Checkout>('SELECT public.commerce_confirm_checkout($1,$2,$3,$4,$5) AS data',
    [buyer,q.id,randomUUID(),q.quoteToken,method]);

  await physical(1);
  const initial=await quote();
  await assert.rejects(confirm(initial,'cod'),(e)=>rejectedWith(e,'TP409'));
  const raceStart=performance.now();
  const race=await Promise.allSettled([confirm(initial),data('SELECT public.market_move_stock($1,$2,$3,$4,$5) AS data',
    [seller,org,randomUUID(),{skuId:sku,locationId:location,operation:'adjustment',quantity:'-1',reason:'Concurrent walk-in test'},audit])]);
  assert.equal(race.filter((outcome)=>outcome.status==='fulfilled').length,1);
  assert.deepEqual((await db.query(`SELECT sellable_qty::int AS sellable FROM public.inventories WHERE sku_id=$1 AND location_id=$2`,
    [sku,location])).rows,[{sellable:0}]);
  console.log(JSON.stringify({case:'walk-in adjustment vs online pickup',winners:1,elapsedMs:performance.now()-raceStart}));

  const held=await (async () => {
    if (race[0]?.status==='fulfilled') return race[0].value as Checkout;
    await physical(1);
    return confirm(await quote());
  })();
  const pay=await data<string>('SELECT id AS data FROM public.payments WHERE source_id=$1',[held.orderId]);
  await data('SELECT public.commerce_claim_intent($1) AS data',[pay]);
  await data('SELECT public.commerce_attach_intent($1,$2,$3,$4) AS data',[pay,'order_HyperlocalFixture',held.quote.totalMinor,'INR']);
  const captures=await Promise.all(Array.from({length:4},()=>data(
    'SELECT public.commerce_apply_capture($1,$2,$3,$4) AS data',['order_HyperlocalFixture','pay_HyperlocalFixture',held.quote.totalMinor,'INR'])));
  assert.deepEqual(captures,Array(4).fill('confirmed'));
  const child=await data<string>('SELECT id AS data FROM public.vendor_orders WHERE order_id=$1',[held.orderId]);
  await assert.rejects(data("SELECT public.commerce_fulfill_order($1,$2,$3,'ship','{}',$4) AS data",[seller,org,child,audit]),
    (e)=>rejectedWith(e,'TP409'));
  const hash=(code:string)=>createHash('sha256').update(code).digest('hex');
  const pickup=(actor:string,workspace:string|null,action:string,code:string|null)=>data<{status:string;verified?:boolean;attemptsRemaining?:number}>(
    'SELECT public.commerce_pickup_command($1,$2,$3,$4,$5,$6) AS data',[actor,workspace,child,action,code ? hash(code) : null,audit]);
  assert.equal((await pickup(seller,org,'ready',null)).status,'ready_for_pickup');
  assert.equal(await pickup(other,null,'issue','123456'),null);
  assert.equal(await pickup(other,null,'arrival',null),null);
  await Promise.all([pickup(buyer,null,'arrival',null),pickup(buyer,null,'arrival',null)]);
  assert.equal(await data("SELECT count(*)::int AS data FROM public.audit_logs WHERE action='commerce.pickup.arrival' AND entity_id=$1",[child]),1);
  assert.equal(await data("SELECT status AS data FROM public.vendor_orders WHERE id=$1",[child]),'ready_for_pickup');
  await pickup(buyer,null,'issue','123456');
  assert.equal((await pickup(seller,org,'collect','654321')).attemptsRemaining,4);
  const collection=await Promise.allSettled([pickup(seller,org,'collect','123456'),pickup(seller,org,'collect','123456')]);
  assert.equal(collection.filter((outcome)=>outcome.status==='fulfilled').length,1);
  assert.equal(await data('SELECT count(*)::int AS data FROM public.commerce_ledger_transactions WHERE reference_id=$1 AND kind=\'capture\'',[pay]),1);
  assert.equal(await data('SELECT count(*)::int AS data FROM public.inventory_movements WHERE reference_id=$1 AND movement_type=\'commit_sale\'',[held.orderId]),1);
  console.log(JSON.stringify({case:'pickup code replay and payment ledger',successfulCollections:1,providerCaptureReplays:4,ledgerCaptures:1,inventoryCommits:1}));

  // An uncollected paid pickup releases the original stock hold and opens a single Commerce refund.
  await physical(1);
  const expirySelected=(await data<{items:{id:string;offerId:string}[]}>("SELECT public.commerce_edit_cart($1,$2,'merge',$3) AS data",
    [buyer,randomUUID(),{items:[{offerId:offer,quantity:'1'}]}])).items.filter((line)=>line.offerId===offer).map((line)=>line.id);
  const expiryQuote=await data<Checkout>('SELECT public.commerce_create_pickup_checkout($1,$2,$3,$4) AS data',
    [buyer,randomUUID(),store,expirySelected]);
  const uncollected=await confirm(expiryQuote);
  const expiryPay=await data<string>('SELECT id AS data FROM public.payments WHERE source_id=$1',[uncollected.orderId]);
  await data('SELECT public.commerce_claim_intent($1) AS data',[expiryPay]);
  await data('SELECT public.commerce_attach_intent($1,$2,$3,$4) AS data',[expiryPay,'order_ExpiryFixture',expiryQuote.quote.totalMinor,'INR']);
  await data('SELECT public.commerce_apply_capture($1,$2,$3,$4) AS data',['order_ExpiryFixture','pay_ExpiryFixture',expiryQuote.quote.totalMinor,'INR']);
  const expiryChild=await data<string>('SELECT id AS data FROM public.vendor_orders WHERE order_id=$1',[uncollected.orderId]);
  await data("SELECT public.commerce_pickup_command($1,$2,$3,'ready',NULL,$4) AS data",[seller,org,expiryChild,audit]);
  await db.query("UPDATE public.store_pickups SET deadline=now()-interval '1 second' WHERE vendor_order_id=$1",[expiryChild]);
  await Promise.all([1,2].map(()=>data('SELECT public.commerce_expire_pickup($1) AS data',[expiryChild])));
  assert.equal(await data('SELECT count(*)::int AS data FROM public.refunds WHERE payment_id=$1',[expiryPay]),1);
  assert.equal(await data("SELECT count(*)::int AS data FROM public.inventory_reservations WHERE order_id=$1 AND status='released'",[uncollected.orderId]),1);
  console.log(JSON.stringify({case:'uncollected pickup expiration and replay',refunds:1,reservationsReleased:1}));

  const operator=ref('03');
  const address=randomUUID();
  await db.query(`INSERT INTO public.addresses(id,user_id,recipient_name,phone_e164,line1,city,state,pin_code)
    VALUES($1,$2,'Fixture Customer','+919999911110','Pickup street','Hyderabad','Telangana','500034')`,[address,buyer]);
  await db.query(`UPDATE public.store_operating_hours SET opens_at='00:00',closes_at='23:59' WHERE store_id=$1`,[store]);
  await db.query(`INSERT INTO public.store_operating_hours(store_id,day_of_week,opens_at,closes_at) VALUES($1,0,'00:00','23:59')`,[store]);
  const tariff={pin:'500034',feeMinor:'5200',minimumMinor:'1000',freeAboveMinor:null,taxBps:1800,
    maxWeightGrams:25000,maxEdgeMm:1000,maxActiveOrders:2,active:true};
  await data('SELECT public.commerce_local_delivery_setup($1,$2,$3,$4) AS data',[operator,store,tariff,audit]);
  await physical(2);
  const local=(await data<{items:{id:string;offerId:string}[]}>("SELECT public.commerce_edit_cart($1,$2,'merge',$3) AS data",
    [buyer,randomUUID(),{items:[{offerId:offer,quantity:'1'}]}])).items.filter((line)=>line.offerId===offer).map((line)=>line.id);
  const localQuote=()=>data<Checkout & {quote:{totalMinor:string;shippingMinor:string;fulfillment:string}}>(
    'SELECT public.commerce_create_branch_checkout($1,$2,$3,$4,$5) AS data',[buyer,randomUUID(),store,local,address]);
  await assert.rejects(localQuote(),(e)=>rejectedWith(e,'TP413'));
  const variant=await data<string>('SELECT variant_id AS data FROM public.vendor_offers WHERE id=$1',[offer]);
  await data('SELECT public.commerce_local_package($1,$2,$3,$4,$5) AS data',
    [operator,store,variant,{weightGrams:12000,dimensionsMm:{length:530,width:220,height:420}},audit]);
  const oldTariff=await localQuote();
  assert.equal(oldTariff.quote.fulfillment,'local_delivery');
  assert.equal(oldTariff.quote.shippingMinor,'5200');
  await data('SELECT public.commerce_local_delivery_setup($1,$2,$3,$4) AS data',[operator,store,{...tariff,feeMinor:'6500'},audit]);
  await assert.rejects(confirm(oldTariff),(e)=>rejectedWith(e,'TP409'));
  const expired=await localQuote();
  await db.query("UPDATE public.checkout_sessions SET expires_at=now()-interval '1 second' WHERE id=$1",[expired.id]);
  await assert.rejects(confirm(expired),(e)=>rejectedWith(e,'TP409'));
  const newTariff=await localQuote();
  assert.equal(newTariff.quote.shippingMinor,'6500');
  const shipmentOrder=await confirm(newTariff);
  const localPay=await data<string>('SELECT id AS data FROM public.payments WHERE source_id=$1',[shipmentOrder.orderId]);
  await data('SELECT public.commerce_claim_intent($1) AS data',[localPay]);
  await data('SELECT public.commerce_attach_intent($1,$2,$3,$4) AS data',[localPay,'order_LocalFixture',newTariff.quote.totalMinor,'INR']);
  await data('SELECT public.commerce_apply_capture($1,$2,$3,$4) AS data',['order_LocalFixture','pay_LocalFixture',newTariff.quote.totalMinor,'INR']);
  const localChild=await data<string>('SELECT id AS data FROM public.vendor_orders WHERE order_id=$1',[shipmentOrder.orderId]);
  const fulfill=(actor:string,workspace:string|null,action:string)=>data<{status:string}>(
    'SELECT public.commerce_fulfill_order($1,$2,$3,$4,$5,$6) AS data',[actor,workspace,localChild,action,{reason:'Fixture'},audit]);
  await fulfill(seller,org,'pack');
  await fulfill(seller,org,'ship');
  assert.equal(await fulfill(other,null,'customer-received'),null);
  await assert.rejects(fulfill(operator,null,'delivered'),(e)=>rejectedWith(e,'TP409'));
  assert.equal((await fulfill(buyer,null,'customer-received')).status,'delivered');
  assert.equal((await fulfill(buyer,null,'customer-received')).status,'delivered');
  console.log(JSON.stringify({case:'store-managed delivery',rejectedMissingPackage:true,rejectedChangedTariff:true,
    rejectedExpiredQuote:true,customerConfirmed:true,shipmentCount:1}));

  const setWindow=(startsAt:string,endsAt:string)=>data<{id:string}>(
    'SELECT public.commerce_admin_pickup_window($1,$2,$3,$4) AS data',[operator,store,{startsAt,endsAt,capacity:1,active:true},audit]);
  const slotStart=new Date(Date.now()+48*3600_000);
  slotStart.setUTCHours(5,0,0,0);
  const later=new Date(slotStart.getTime()+48*3600_000);
  const makeWindow=(start:Date)=>setWindow(start.toISOString(),new Date(start.getTime()+30*60_000).toISOString());
  const [firstWindow,secondWindow]=await Promise.all([makeWindow(slotStart),makeWindow(later)]);
  await physical(2);
  const selectedLines=async(actor:string)=>(await data<{items:{id:string;offerId:string}[]}>(
    "SELECT public.commerce_edit_cart($1,$2,'merge',$3) AS data",[actor,randomUUID(),{items:[{offerId:offer,quantity:'1'}]}]))
    .items.filter((line)=>line.offerId===offer).map((line)=>line.id);
  const pickupCustomers=[buyer,other];
  const slotQuotes=await Promise.all(pickupCustomers.map(async (actor)=>data<Checkout & {quote:{pickupWindowId:string}}>(
    'SELECT public.commerce_create_branch_checkout($1,$2,$3,$4,NULL,$5) AS data',
    [actor,randomUUID(),store,await selectedLines(actor),firstWindow.id])));
  const slotAccept=await Promise.allSettled(slotQuotes.map((q,index)=>data<Checkout>(
    "SELECT public.commerce_confirm_checkout($1,$2,$3,$4,'online') AS data",
    [pickupCustomers[index],q.id,randomUUID(),q.quoteToken])));
  const reservedSlot=slotAccept.find((outcome)=>outcome.status==='fulfilled');
  assert.ok(reservedSlot && slotAccept.filter((outcome)=>outcome.status==='fulfilled').length===1);
  assert.equal(await data('SELECT public.commerce_used_pickup_capacity($1)::int AS data',[firstWindow.id]),1);
  const slotPay=await data<string>('SELECT id AS data FROM public.payments WHERE source_id=$1',[reservedSlot.value.orderId]);
  await data('SELECT public.commerce_claim_intent($1) AS data',[slotPay]);
  await data('SELECT public.commerce_attach_intent($1,$2,$3,$4) AS data',
    [slotPay,'order_SlotFixture',reservedSlot.value.quote.totalMinor,'INR']);
  await data('SELECT public.commerce_apply_capture($1,$2,$3,$4) AS data',
    ['order_SlotFixture','pay_SlotFixture',reservedSlot.value.quote.totalMinor,'INR']);
  const slottedChild=await data<string>('SELECT id AS data FROM public.vendor_orders WHERE order_id=$1',[reservedSlot.value.orderId]);
  const winningCustomer=pickupCustomers[slotAccept.indexOf(reservedSlot)]!;
  await data('SELECT public.commerce_reschedule_pickup($1,$2,$3,$4,$5) AS data',
    [winningCustomer,slottedChild,randomUUID(),secondWindow.id,audit]);
  assert.equal(await data('SELECT public.commerce_used_pickup_capacity($1)::int AS data',[firstWindow.id]),0);
  assert.equal(await data('SELECT public.commerce_used_pickup_capacity($1)::int AS data',[secondWindow.id]),1);
  assert.equal(await data("SELECT count(*)::int AS data FROM public.inventory_reservations WHERE order_id=$1 AND status='active'",
    [reservedSlot.value.orderId]),1);
  console.log(JSON.stringify({case:'scheduled pickup capacity and rescheduling',simultaneousQuotes:2,firstWindowWinners:1,stockHoldPreserved:true}));

  const organizations=[randomUUID(),randomUUID()];
  const operators=[seller,other];
  for (const [index,id] of organizations.entries()) {
    await db.query(`INSERT INTO public.organizations(id,owner_user_id,org_type,trade_name,legal_name,slug,verification_status)
      VALUES($1::uuid,$2,'tailor_business','Studio fixture','Studio fixture',$1::uuid::text,'approved')`,[id,operators[index]]);
    await db.query(`INSERT INTO public.organization_members(organization_id,user_id,member_role,status) VALUES($1,$2,'owner','active')`,[id,operators[index]]);
    await data('SELECT public.studio_settings($1,$2,$3,$4) AS data',[operators[index],id,
      {name:'Studio fixture '+index,city:'Hyderabad',pin:'500034',invoicePrefix:'TEST',unit:'in',publicListed:true},audit]);
    await data('SELECT public.market_tailoring_capacity($1,$2,$3,$4) AS data',[operators[index],id,10,audit]);
  }
  const publicProfile=await data<Record<string,unknown>>('SELECT to_jsonb(t) AS data FROM public.market_tailors t WHERE id=$1',[organizations[0]]);
  assert.deepEqual(Object.keys(publicProfile).sort(),['business_id','city','description','id','name','specializations']);
  await db.query("UPDATE public.profiles SET phone_e164='+919999911110',phone_verified=true WHERE id=$1",[buyer]);
  const garment=await data<string>("SELECT id AS data FROM public.garment_types WHERE code='shirt'");
  const dueDate=await data<string>("SELECT (CURRENT_DATE+10)::text AS data");
  const request=(action:string,id:string|null,payload:unknown)=>data<Quote>('SELECT public.market_tailoring_request($1,$2,$3,$4,$5,$6) AS data',
    [buyer,id,randomUUID(),action,payload,audit]);
  const blouse=await data<string>("SELECT id AS data FROM public.garment_types WHERE code='blouse'");
  const draft=await request('create',null,{desiredDate:dueDate,items:[{garmentTypeId:garment,quantity:1},{garmentTypeId:blouse,quantity:1}]});
  const reference=randomUUID();
  await data('SELECT public.market_attach_tailoring_reference($1,$2,$3,$4) AS data',[buyer,draft.id,reference,audit]);
  assert.equal(await data('SELECT public.market_tailoring_reference_access($1,$2,$3) AS data',[seller,organizations[0],draft.id]),false);
  await request('submit',draft.id,{version:draft.version,tailorIds:organizations});
  assert.equal(await data('SELECT public.market_tailoring_reference_access($1,$2,$3) AS data',[seller,organizations[0],draft.id]),true);
  const items=(await db.query<{id:string}>('SELECT id FROM public.tailoring_request_items WHERE request_id=$1',[draft.id])).rows;
  const offers=await Promise.all(organizations.map((id,index)=>data<Quote>('SELECT public.market_tailoring_quote($1,$2,$3,$4,$5,$6) AS data',
    [operators[index],id,draft.id,randomUUID(),{previousVersion:0,terms:'Agreed service terms',alterationPolicy:'One fitting',
      dueDate,validDays:3,trials:1,lines:items.map((item)=>({itemId:item.id,extras:{customization:'1500'}}))},audit])));
  await assert.rejects(db.query("UPDATE public.studio_quotes SET terms='Changed' WHERE id=$1",[offers[0]!.id]),(e)=>rejectedWith(e,'23514'));
  const clarifyingQuote=offers[0]!.id;
  assert.equal(await data('SELECT public.market_tailoring_message($1,$2,$3,$4,$5,$6) AS data',
    [other,organizations[1],clarifyingQuote,randomUUID(),'Other Studio message',audit]),null);
  const clarificationKey=randomUUID();
  const clarification=()=>data<{id:string}>('SELECT public.market_tailoring_message($1,NULL,$2,$3,$4,$5) AS data',
    [buyer,clarifyingQuote,clarificationKey,'Please confirm the proposed trial date.',audit]);
  const clarificationRetries=await Promise.all([clarification(),clarification()]);
  assert.equal(clarificationRetries[0]!.id,clarificationRetries[1]!.id);
  const acceptance=await Promise.allSettled(offers.map(async (q)=>{
    const totalMinor=await data<string>("SELECT snapshot->>'totalMinor' AS data FROM public.studio_quotes WHERE id=$1",[q.id]);
    const payload={action:'accept',version:q.version,totalMinor,shareContact:true};
    return {q,payload,accepted:await data<{orderId:string}>('SELECT public.market_confirm_tailoring($1,$2,$3,$4,$5) AS data',
      [buyer,q.id,randomUUID(),payload,audit])};
  }));
  assert.equal(acceptance.filter((outcome)=>outcome.status==='fulfilled').length,1);
  const winner=acceptance.find((outcome)=>outcome.status==='fulfilled');
  assert.ok(winner);
  const repeats=await Promise.all(Array.from({length:4},()=>data<{orderId:string}>('SELECT public.market_confirm_tailoring($1,$2,$3,$4,$5) AS data',
    [buyer,winner.value.q.id,randomUUID(),winner.value.payload,audit])));
  assert.ok(repeats.every((repeat)=>repeat.orderId===winner.value.accepted.orderId));
  assert.equal(await data("SELECT status AS data FROM public.tailoring_orders WHERE id=$1",[winner.value.accepted.orderId]),'confirmed');
  assert.equal(await data("SELECT count(*)::int AS data FROM public.studio_quotes WHERE marketplace_request_id=$1 AND status='converted'",[draft.id]),1);
  assert.equal(await data("SELECT count(*)::int AS data FROM public.tailoring_order_items WHERE tailoring_order_id=$1 AND measurement_snapshot IS NULL",
    [winner.value.accepted.orderId]),2);
  const order=winner.value.accepted.orderId;
  const winningIndex=offers.findIndex((quote)=>quote.id===winner.value.q.id);
  const winningStudio=organizations[winningIndex]!,winningActor=operators[winningIndex]!;
  const losingIndex=winningIndex===0 ? 1 : 0;
  assert.equal(await data('SELECT public.market_tailoring_reference_access($1,$2,$3) AS data',
    [operators[losingIndex],organizations[losingIndex],draft.id]),false);
  console.log(JSON.stringify({case:'competing quotation acceptance and replay',parallelOffers:2,additionalReplays:4,erpOrders:1,garments:2,losingStudioReferenceAccess:false}));

  const g=await data<{id:string;version:number}>(
    "SELECT jsonb_build_object('id',id,'version',version) AS data FROM public.tailoring_order_items WHERE tailoring_order_id=$1 AND garment_type_id=$2",
    [order,blouse]);
  const grants=(actor:string,workspace:string|null)=>data<{values:Record<string,string>;templates:{id:string;fields:{key:string;min:string}[];unit:string}[]}>(
    'SELECT public.market_measurement_view($1,$2,$3,$4) AS data',[actor,workspace,order,g.id]);
  const template=(await grants(buyer,null)).templates[0]!;
  const send=(payload:unknown)=>data('SELECT public.market_measurement_share($1,$2,$3,$4,$5) AS data',[buyer,order,g.id,payload,audit]);
  const shared=Object.fromEntries(template.fields.map((field)=>[field.key,String(field.min)]));
  await send({action:'share',revision:0,templateId:template.id,unit:template.unit,values:shared});
  assert.deepEqual((await grants(winningActor,winningStudio)).values,shared);
  assert.equal(await grants(operators[losingIndex]!,organizations[losingIndex]!),null);
  const recordKey=randomUUID();
  const frozen=await data<{stage:string}>('SELECT public.market_measurement_record($1,$2,$3,$4,$5,$6,$7) AS data',
    [winningActor,winningStudio,order,g.id,recordKey,g.version,audit]);
  assert.equal(frozen.stage,'confirmed');
  await send({action:'revoke',revision:1});
  assert.equal(await grants(winningActor,winningStudio),null);
  assert.ok(await data('SELECT measurement_snapshot IS NOT NULL AS data FROM public.tailoring_order_items WHERE id=$1',[g.id]));
  const customer=await data<string>('SELECT tailor_customer_id AS data FROM public.tailoring_orders WHERE id=$1',[order]);
  const appointmentStart=new Date(Date.now()+48*3600_000).toISOString();
  const calendar=()=>data('SELECT public.studio_save_operation($1,$2,$3,$4,$5,$6) AS data',
    [winningActor,winningStudio,'appointment',randomUUID(),{customerId:customer,orderId:order,type:'measurement',startsAt:appointmentStart,minutes:30},audit]);
  const bookings=await Promise.allSettled([calendar(),calendar()]);
  assert.equal(bookings.filter((outcome)=>outcome.status==='fulfilled').length,1);
  console.log(JSON.stringify({case:'garment measurements and appointment race',authorizedStudioOnly:true,revoked:true,immutableSnapshot:true,appointmentWinners:1}));

  await data('SELECT public.marketplace_fabric_setting($1,$2,true,$3) AS data',[winningActor,winningStudio,audit]);
  const fabric=(actor:string,workspace:string|null,payload:unknown)=>data<{status:string}>(
    'SELECT public.marketplace_fabric_command($1,$2,$3,$4,$5,$6) AS data',[actor,workspace,order,randomUUID(),payload,audit]);
  const pickupTime=new Date(Date.now()+15*60_000).toISOString();
  await fabric(buyer,null,{action:'request',addressId:address,name:'Customer cotton',unit:'meters',quantity:'3',requestedStart:pickupTime});
  await fabric(winningActor,winningStudio,{action:'schedule',startsAt:pickupTime,minutes:30});
  await fabric(buyer,null,{action:'handover'});
  await fabric(winningActor,winningStudio,{action:'receive',condition:'Dry and undamaged'});
  assert.equal(await data('SELECT count(*)::int AS data FROM public.marketplace_fabric_handoffs h JOIN public.marketplace_fabric_pickups p ON p.id=h.pickup_id WHERE p.order_id=$1',[order]),4);
  assert.equal(await data('SELECT count(*)::int AS data FROM public.studio_customer_materials WHERE order_id=$1',[order]),1);
  assert.equal(await data('SELECT address_snapshot AS data FROM public.marketplace_fabric_pickups WHERE order_id=$1',[order]),null);
  console.log(JSON.stringify({case:'fabric custody',auditedStages:4,customerCustodyReceipts:1,addressReleased:true}));

  const stage=(next:string,key:string=g.id)=>data<{orderStatus:string}>(
    "SELECT public.studio_garment_update($1,$2,$3,$4,jsonb_build_object('stage',$5::text,'version',(SELECT version FROM public.tailoring_order_items WHERE id=$4)),$6) AS data",
    [winningActor,winningStudio,order,key,next,audit]);
  await assert.rejects(data('SELECT public.market_tailoring_alteration($1,$2,$3,$4,$5) AS data',
    [buyer,order,randomUUID(),{garmentId:g.id,reason:'fit',description:'Fixture alteration review'},audit]),(e)=>rejectedWith(e,'TP409'));
  for(const step of ['cutting','stitching','trial_ready','trial_completed','quality_check','ready']) await stage(step);
  assert.equal((await stage('delivered')).orderStatus,'partially_delivered');
  await data('SELECT public.market_tailoring_alteration($1,$2,$3,$4,$5) AS data',
    [buyer,order,randomUUID(),{garmentId:g.id,reason:'fit',description:'Fixture alteration review'},audit]);
  assert.equal(await data('SELECT count(*)::int AS data FROM public.tailoring_marketplace_cases WHERE order_id=$1',[order]),1);
  assert.equal(await data('SELECT public.market_review_tailor_order($1,$2,$3,$4,$5) AS data',
    [buyer,order,randomUUID(),{score:5},audit]),null);

  const portfolio=await data<{id:string}>('SELECT public.market_tailor_portfolio($1,$2,NULL,$3,$4) AS data',
    [winningActor,winningStudio,{action:'submit',title:'Verified fixture',description:'Fixture photograph',startingPriceMinor:'0',
      images:['https://example.test/fixture.jpg'],turnaroundDays:10,confirmRights:true},audit]);
  await assert.rejects(data("SELECT public.market_moderate_tailor_content($1,$2,'portfolio','approved','Fixture approval',$3) AS data",
    [winningActor,portfolio.id,audit]),(e)=>rejectedWith(e,'42501'));
  await data("SELECT public.market_moderate_tailor_content($1,$2,'portfolio','approved','Fixture approval',$3) AS data",
    [operator,portfolio.id,audit]);
  assert.equal(await data('SELECT is_active AS data FROM public.tailor_portfolios WHERE id=$1',[portfolio.id]),true);
  console.log(JSON.stringify({case:'partial garment delivery and content controls',partial:true,alterationCases:1,
    prematureReviewRejected:true,unauthorizedPortfolioApprovalRejected:true}));

  const role=await db.connect();
  try {
    await role.query('SET ROLE authenticated');
    for (const sql of ['SELECT * FROM public.tailoring_requests','SELECT * FROM public.studio_quotes',
      'SELECT * FROM public.store_pickups','SELECT * FROM public.market_tailors','SELECT * FROM public.marketplace_measurement_grants',
      'SELECT * FROM public.tailoring_request_attachments','SELECT * FROM public.marketplace_fabric_pickups',
      'SELECT * FROM public.geo_store_radius(17.43,78.49,5000)']) {
      await assert.rejects(role.query(sql),(e)=>rejectedWith(e,'42501'));
    }
  } finally {
    await role.query('RESET ROLE');
    role.release();
  }
  const extension=await data<boolean>("SELECT EXISTS(SELECT 1 FROM pg_extension WHERE extname='postgis') AS data");
  if (extension) {
    await db.query(`INSERT INTO public.local_stores(organization_id,store_name,address_line1,locality,city,state,pin_code,
      latitude,longitude,verification_status,is_active) SELECT $1,'Spatial harness '||g,'Fixture road','Test','Test','Test','500003',
       8+(g%2800)/100.0,68+((g*37)%2800)/100.0,'approved',true FROM generate_series(1,14000) g`,[org]);
    await db.query('ANALYZE public.local_stores');
    const plan=await db.query(`EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
      SELECT * FROM public.geo_store_radius(17.438,78.498,3000::int) ORDER BY distance_m,id LIMIT 25`);
    assert.ok(JSON.stringify(plan.rows).includes('local_stores_active_geography'));
    console.log(JSON.stringify({case:'PostGIS indexed radius over 14,000 fixture branches',gistIndex:true,
      executionMs:plan.rows[0]?.['QUERY PLAN']?.[0]?.['Execution Time']}));
  }
  const version=await data<string>("SELECT current_setting('server_version') AS data");
  console.log(JSON.stringify({case:'geography, hours, branch isolation and Data API grants',postgresVersion:version,postgis:extension}));
} finally {
  await db.end();
  if (created) await control.query(`DROP DATABASE "${name}"`);
  await control.end();
}
