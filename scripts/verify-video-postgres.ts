import { strict as assert } from 'node:assert';
import { randomBytes,randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { Pool } from 'pg';

const url=process.env.VIDEO_TEST_DATABASE_URL;
if (!url) throw new Error('Set VIDEO_TEST_DATABASE_URL to a disposable PostgreSQL cluster.');
const name='tailorpath_video_'+randomBytes(8).toString('hex');
const target=new URL(url);
target.pathname='/'+name;
const control=new Pool({connectionString:url,max:1});
const db=new Pool({connectionString:target.toString(),max:8});
const read=(file:string)=>readFile(new URL(file,import.meta.url),'utf8');
const fixture=(suffix:string)=>'e3000000-0000-4000-8000-0000000000'+suffix;
const owner=fixture('01'),moderator=fixture('03'),buyer=fixture('04'),offer=fixture('51'),location=fixture('61');
const media='d'.repeat(32),trace='local-video-verification';
let created=false;
async function data<T>(sql:string,parameters:unknown[]=[]):Promise<T> {
  return (await db.query<{data:T}>(sql,parameters)).rows[0]!.data;
}
type Video={id:string};
type Order={id:string;quoteToken:string;quote:{totalMinor:string};orderId:string};
type Line={id:string;vendorId:string;subtotal:string};

try {
  await control.query(`CREATE DATABASE "${name}"`);
  created=true;
  for (const file of ['../tests/helpers/supabase-shim.sql','../schema.sql','../seed.sql']) await db.query(await read(file));
  await db.query("SET app.allow_marketplace_fixtures='on';\n"+await read('../supabase/fixtures/marketplace.sql'));
  await db.query(`INSERT INTO public.user_roles(user_id,role_id)
    SELECT $1::uuid,id FROM public.roles WHERE code='creator'
    UNION ALL SELECT $2::uuid,id FROM public.roles WHERE code IN ('content_moderator','finance_operator')`,[owner,moderator]);
  await data('SELECT public.video_creator_save($1,NULL,$2,$3) AS data',[owner,{handle:'video_check',displayName:'Video Check',specialties:[]},trace]);
  const video=await data<Video>('SELECT public.video_edit_draft($1,NULL,NULL,$2,$3,$4) AS data',
    [owner,randomUUID(),{title:'Adjust your stitch guide',description:'Test clip',language:'en',
      category:'stitching_tutorial',audience:'public',hashtags:['stitchguide'],confirmRights:true,commentsEnabled:true},trace]);
  const uploadKey=randomUUID();
  const authorizations=await Promise.all(Array.from({length:8},()=>data<{id:string;provision:boolean}>(
    "SELECT public.video_begin_upload($1,NULL,$2,$3,9000,'video/mp4',$4,90) AS data",
    [owner,video.id,uploadKey,'c'.repeat(64)])));
  assert.equal(new Set(authorizations.map(record=>record.id)).size,1);
  assert.equal(authorizations.filter(record=>record.provision).length,1);
  await data('SELECT public.video_finish_provision($1,$2,$3,$4) AS data',[owner,authorizations[0]!.id,media,'https://example.test/tus']);
  const queued=await Promise.all(Array.from({length:6},()=>data(
    'SELECT public.video_receive_event($1,$2) AS data',['a'.repeat(64),media])));
  assert.equal(queued.filter(Boolean).length,1);
  const ready={state:'ready',ready:true,signedOnly:true,seconds:14.5,width:720,height:1280,bytes:9000};
  const applied=await Promise.all(Array.from({length:4},()=>data('SELECT public.video_reconcile_media($1,$2) AS data',[media,ready])));
  assert.equal(applied.filter(state=>state==='ready').length,1);
  assert.equal(await data('SELECT public.video_visible($1,NULL) AS data',[video.id]),false);
  const product=await data<string>('SELECT product_id AS data FROM public.market_offers WHERE id=$1',[offer]);
  await data('SELECT public.video_change_tag($1,NULL,$2,$3,true,3,$4) AS data',[owner,video.id,product,trace]);
  await data("SELECT public.video_publication_command($1,NULL,$2,$3,'submit',NULL,$4) AS data",[owner,video.id,randomUUID(),trace]);
  await data("SELECT public.video_publication_command($1,NULL,$2,$3,'approve','Reviewed fixture',$4) AS data",
    [moderator,video.id,randomUUID(),trace]);
  assert.equal(await data('SELECT public.video_visible($1,NULL) AS data',[video.id]),true);
  console.log(JSON.stringify({case:'concurrent upload, event and reconciliation',requests:8,provisioned:1,eventJobs:1,processingCommits:1}));

  await db.query(`INSERT INTO public.commerce_delivery_rates(location_id,destination_pin,label,shipping_minor,cod_allowed)
    VALUES($1,'560001','Video fixture shipping',5000,true)`,[location]);
  const address=randomUUID();
  await db.query(`INSERT INTO public.addresses(id,user_id,label,recipient_name,phone_e164,line1,city,state,pin_code)
    VALUES($1,$2,'Home','Video Buyer','+919999999999','Fixture Street','Bengaluru','Karnataka','560001')`,[address,buyer]);
  await Promise.all(Array.from({length:4},()=>data('SELECT public.video_product_click($1,$2,$3) AS data',[buyer,video.id,product])));
  const cart=await data<{items:{id:string;offerId:string}[]}>("SELECT public.commerce_edit_cart($1,$2,'merge',$3) AS data",
    [buyer,randomUUID(),{items:[{offerId:offer,quantity:'1'}]}]);
  const quote=await data<Order>('SELECT public.commerce_create_checkout($1,$2,$3,$4) AS data',
    [buyer,randomUUID(),address,cart.items.filter(item=>item.offerId===offer).map(item=>item.id)]);
  const order=await data<Order>("SELECT public.commerce_confirm_checkout($1,$2,$3,$4,'online') AS data",
    [buyer,quote.id,randomUUID(),quote.quoteToken]);
  assert.ok(order.orderId);
  const line=await data<Line>(`SELECT jsonb_build_object('id',id,'vendorId',vendor_order_id,'subtotal',line_total_minor::text) AS data
    FROM public.order_items WHERE order_id=$1`,[order.orderId]);
  const projection=()=>data<{value:string;refunded:string;version:number}>(`SELECT jsonb_build_object('value',remaining_order_value_minor::text,
    'refunded',processed_line_refund_minor::text,'version',rule_version) AS data FROM public.video_attribution_line_status
    WHERE order_item_id=$1 AND video_id=$2`,[line.id,video.id]);
  assert.deepEqual(await projection(),{value:'0',refunded:'0',version:1});
  const payment=await data<string>('SELECT id AS data FROM public.payments WHERE source_id=$1',[order.orderId]);
  await data('SELECT public.commerce_claim_intent($1) AS data',[payment]);
  await data('SELECT public.commerce_attach_intent($1,$2,$3,$4) AS data',[payment,'order_TpVideoTest',quote.quote.totalMinor,'INR']);
  assert.equal(await data('SELECT public.commerce_apply_capture($1,$2,$3,$4) AS data',
    ['order_TpVideoTest','pay_TpVideoTest',quote.quote.totalMinor,'INR']),'confirmed');
  await db.query("UPDATE public.vendor_orders SET status='delivered' WHERE id=$1",[line.vendorId]);
  assert.equal((await projection()).value,line.subtotal);
  const partial=(BigInt(line.subtotal)/4n).toString();
  const refund=await data('SELECT public.commerce_open_refund($1,$2,$3,$4,$5,$6,NULL) AS data',[payment,'video:partial',partial,'Fixture refund',buyer,line.id]);
  await data('SELECT public.commerce_approve_refund($1,$2,(SELECT public.commerce_refund_review_version(r,p) FROM public.refunds r JOIN public.payments p ON p.id=r.payment_id WHERE r.id=$2),$3,$4) AS data',[moderator,refund,'Verified fixture refund',trace]);
  const applyRefund=()=>data('SELECT public.commerce_record_refund($1,$2,$3,$4,$5,$6) AS data',
    [refund,'rfnd_TpVideoTest','pay_TpVideoTest',partial,'INR','processed']);
  assert.equal(await applyRefund(),'processed');
  assert.equal(await applyRefund(),'processed');
  assert.deepEqual(await projection(),{refunded:partial,value:(BigInt(line.subtotal)-BigInt(partial)).toString(),version:1});
  assert.equal(await data('SELECT count(*)::int AS data FROM public.video_order_attribution WHERE order_item_id=$1',[line.id]),1);
  await db.query("UPDATE public.vendor_offers SET status='paused' WHERE id=$1",[offer]);
  assert.equal(await data('SELECT count(*)::int AS data FROM public.market_offers WHERE id=$1',[offer]),0);
  await data("SELECT public.video_publication_command($1,NULL,$2,$3,'remove','Fixture takedown',$4) AS data",
    [moderator,video.id,randomUUID(),trace]);
  assert.equal(await data('SELECT public.video_visible($1,$2) AS data',[video.id,buyer]),false);
  console.log(JSON.stringify({case:'real checkout, partial refund replay, paused offer and takedown',
    attributionRecords:1,refundedMinor:partial,remainingMinor:(await projection()).value}));
} finally {
  await db.end();
  if (created) await control.query(`DROP DATABASE "${name}"`);
  await control.end();
}
