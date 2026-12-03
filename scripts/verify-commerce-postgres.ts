import { strict as assert } from 'node:assert';
import { randomUUID } from 'node:crypto';
import { readFile, writeFile } from 'node:fs/promises';
import { performance } from 'node:perf_hooks';
import { Pool } from 'pg';
import { executeRefund } from '../src/modules/commerce/payments.js';
import { renderCommerceInvoice } from '../src/modules/commerce/invoices.js';

const url=process.env.COMMERCE_TEST_DATABASE_URL;
if (!url) throw new Error('Set COMMERCE_TEST_DATABASE_URL to a disposable PostgreSQL cluster.');
const control=new Pool({ connectionString:url,max:1 });
const name='tailorpath_commerce_'+randomUUID().replaceAll('-','').slice(0,16);
const target=new URL(url);
target.pathname='/'+name;
const db=new Pool({ connectionString:target.toString(),max:12 });
const buyer='e3000000-0000-4000-8000-000000000004';
const buyer2='e3000000-0000-4000-8000-000000000002';
const operator='e3000000-0000-4000-8000-000000000003';
const reviewer='e3000000-0000-4000-8000-000000000001';
const machine='e3000000-0000-4000-8000-000000000051';
const fabric='e3000000-0000-4000-8000-000000000053';
const location='e3000000-0000-4000-8000-000000000061';
const otherLocation='e3000000-0000-4000-8000-000000000063';
const fixture=async(path:string)=>readFile(new URL(path,import.meta.url),'utf8');
let created=false;

type Checkout={ id:string;quoteToken:string;quote:{ totalMinor:string };orderId?:string };
async function quote(user:string,offerId:string):Promise<Checkout> {
  const address=randomUUID();
  await db.query(`INSERT INTO public.addresses(id,user_id,label,recipient_name,phone_e164,line1,city,state,pin_code)
    VALUES($1,$2,'Home','Checkout Buyer','+919999999999','Test Market','Bengaluru','Karnataka','560001')`,[address,user]);
  const { rows }=await db.query<{ data:{ items:Array<{ id:string;offerId:string }> } }>(
    'SELECT public.commerce_edit_cart($1,$2,$3,$4) AS data',[user,randomUUID(),'merge',{ items:[{ offerId,quantity:'1' }] }]);
  const selected=rows[0]!.data.items.filter(item=>item.offerId===offerId).map(item=>item.id);
  return (await db.query<{ data:Checkout }>('SELECT public.commerce_create_checkout($1,$2,$3,$4) AS data',
    [user,randomUUID(),address,selected])).rows[0]!.data;
}
const confirm=(user:string,q:Checkout,method:string)=>db.query<{ data:Checkout }>(
  'SELECT public.commerce_confirm_checkout($1,$2,$3,$4,$5) AS data',[user,q.id,randomUUID(),q.quoteToken,method]);

try {
  await control.query(`CREATE DATABASE "${name}"`);
  created=true;
  await db.query(await fixture('../tests/helpers/supabase-shim.sql'));
  await db.query(await fixture('../schema.sql'));
  await db.query("SET app.allow_marketplace_fixtures='on';\n"+await fixture('../supabase/fixtures/marketplace.sql'));
  await db.query(`INSERT INTO public.commerce_delivery_rates(location_id,destination_pin,label,shipping_minor,cod_allowed)
    VALUES($1,'560001','Local fixture tariff',5000,true),($2,'560001','Local fixture tariff',5000,true)`,[location,otherLocation]);
  await db.query(`INSERT INTO public.user_roles(user_id,role_id) SELECT p.id,r.id FROM public.profiles p CROSS JOIN public.roles r
    WHERE p.id IN ($1,$2) AND r.code='finance_operator' ON CONFLICT DO NOTHING`,[operator,reviewer]);
  const commissionRule={ rateBps:500,flatMinor:'100',from:'2020-01-01T00:00:00.000Z',base:'discounted_merchandise_ex_tax',
    taxBps:1800,vendorKeepsShipping:true };
  await db.query('SELECT public.commerce_store_commission_rule($1,$2,$3)',[operator,commissionRule,'pg-fixture']);
  await db.query(`UPDATE public.products p SET hsn_code='84522100' FROM public.product_variants x JOIN public.vendor_offers o ON o.variant_id=x.id
    WHERE p.id=x.product_id AND o.id=$1`,[machine]);
  await db.query(`UPDATE public.products p SET hsn_code='52081200',is_returnable=true,return_window_days=14
    FROM public.product_variants x JOIN public.vendor_offers o ON o.variant_id=x.id WHERE p.id=x.product_id AND o.id=$1`,[fabric]);

  await db.query(`UPDATE public.inventories i SET available_qty=CASE WHEN i.location_id=$2 THEN 1 ELSE 0 END
    FROM public.vendor_offers o WHERE i.sku_id=o.sku_id AND o.id=$1`,[machine,location]);
  const [q1,q2]=await Promise.all([quote(buyer,machine),quote(buyer2,machine)]);
  const start=performance.now();
  const contention=await Promise.allSettled([confirm(buyer,q1,'cod'),confirm(buyer2,q2,'cod')]);
  const durationMs=performance.now()-start;
  assert.equal(contention.filter(result=>result.status==='fulfilled').length,1);
  const rejected=contention.find(result=>result.status==='rejected');
  assert.ok(rejected && ['TP409','TP411','TP413'].includes((rejected.reason as { code:string }).code));
  const first=await db.query(`SELECT reserved_qty::text,sellable_qty::text FROM public.inventories i
    JOIN public.vendor_offers o ON o.sku_id=i.sku_id WHERE o.id=$1 AND i.location_id=$2`,[machine,location]);
  assert.deepEqual(first.rows,[{ reserved_qty:'1',sellable_qty:'0' }]);
  console.log(JSON.stringify({ case:'last unit / separate sessions',buyers:2,ordersCreated:1,rejection:(rejected.reason as { code:string }).code,
    remainingSellable:'0',elapsedMs:Number(durationMs.toFixed(2)) }));

  const online=await quote(buyer,fabric);
  const held=(await confirm(buyer,online,'online')).rows[0]!.data;
  const { rows:[payment] }=await db.query<{ id:string }>('SELECT id FROM public.payments WHERE source_id=$1',[held.orderId]);
  await db.query('SELECT public.commerce_claim_intent($1)',[payment!.id]);
  await db.query('SELECT public.commerce_attach_intent($1,$2,$3,$4)',[payment!.id,'order_LateFixture',online.quote.totalMinor,'INR']);
  await db.query("UPDATE public.checkout_sessions SET expires_at=clock_timestamp()-interval '1 second' WHERE id=$1",[online.id]);
  await Promise.all([
    db.query('SELECT public.commerce_expire_checkout($1)',[online.id]),
    ...Array.from({length:8},()=>db.query('SELECT public.commerce_apply_capture($1,$2,$3,$4)',
      ['order_LateFixture','pay_LateFixture',online.quote.totalMinor,'INR'])),
  ]);
  const state=await db.query(`SELECT o.status,s.state,
    (SELECT count(*)::int FROM public.refunds r WHERE r.payment_id=$2) AS refunds,
    (SELECT count(*)::int FROM public.inventory_reservations r WHERE r.checkout_session_id=$1 AND r.status='active') AS active,
    (SELECT count(*)::int FROM public.commerce_ledger_transactions t WHERE t.kind='capture' AND t.reference_id=$2) AS captures
    FROM public.checkout_sessions s JOIN public.orders o ON o.checkout_session_id=s.id WHERE s.id=$1`,[online.id,payment!.id]);
  assert.deepEqual(state.rows,[{ status:'cancelled',state:'reconciliation',refunds:1,active:0,captures:1 }]);
  console.log(JSON.stringify({ case:'expired hold / concurrent capture replay',lateDeliveries:8,...state.rows[0] }));

  const activeOnline=await quote(buyer,fabric);
  const charged=(await confirm(buyer,activeOnline,'online')).rows[0]!.data;
  const capture=(await db.query<{ id:string }>('SELECT id FROM public.payments WHERE source_id=$1',[charged.orderId])).rows[0]!.id;
  await db.query('SELECT public.commerce_claim_intent($1)',[capture]);
  await db.query('SELECT public.commerce_attach_intent($1,$2,$3,$4)',[capture,'order_AppliedFixture',activeOnline.quote.totalMinor,'INR']);
  await db.query('SELECT public.commerce_apply_capture($1,$2,$3,$4)',['order_AppliedFixture','pay_AppliedFixture',activeOnline.quote.totalMinor,'INR']);
  const part=(BigInt(activeOnline.quote.totalMinor)*4n/10n).toString();
  const openRefund=(key:string)=>db.query<{ id:string }>('SELECT public.commerce_open_refund($1,$2,$3,$4,$5,NULL,NULL) AS id',
    [capture,key,part,'Fixture partial refund',buyer]);
  const attempts=await Promise.allSettled([openRefund('partial-a'),openRefund('partial-b'),openRefund('partial-c')]);
  const booked=attempts.filter(result=>result.status==='fulfilled');
  assert.equal(booked.length,2);
  const buyerFinanceGrant = (await db.query(`INSERT INTO public.user_roles(user_id,role_id)
    SELECT $1,id FROM public.roles WHERE code='finance_operator' RETURNING id`,[buyer])).rows[0]!.id;
  for (let index=0;index<booked.length;index++) {
    const id=booked[index]!.value.rows[0]!.id;
    const version = (await db.query<{ version: string }>(`SELECT public.commerce_refund_review_version(r,p) AS version
      FROM public.refunds r JOIN public.payments p ON p.id=r.payment_id WHERE r.id=$1`,[id])).rows[0]!.version;
    const approve = (actor: string, reviewed = version) => db.query('SELECT public.commerce_approve_refund($1,$2,$3,$4,$5)',
      [actor,id,reviewed,'Fixture approval','pg-fixture']);
    await assert.rejects(approve(buyer),{code:'42501'});
    await assert.rejects(approve(operator,'0'.repeat(64)),{code:'TP409'});
    await Promise.all(Array.from({length:4},()=>approve(operator)));
    assert.equal((await db.query("SELECT count(*)::int AS total FROM public.background_jobs WHERE job_type='commerce.refund' AND payload->>'refundId'=$1",[id])).rows[0].total,1);
    await assert.rejects(db.query('UPDATE public.refunds SET amount_minor=amount_minor+1 WHERE id=$1',[id]),{code:'TP409'});
    await db.query("UPDATE public.payments SET provider_payment_id='pay_ReplacedFixture' WHERE id=$1",[capture]);
    await assert.rejects(db.query('SELECT public.commerce_refund_job($1)',[id]),{code:'TP409'});
    await db.query("UPDATE public.payments SET provider_payment_id='pay_AppliedFixture' WHERE id=$1",[capture]);
    const providerKey = new Map<string, { id: string; payment_id: string; amount: number; status: 'processed'; currency: string }>();
    const calls: string[] = [];
    const provider = {
      async initiateRefund(input: { providerPaymentId: string; amountMinor: number; idempotencyKey: string }) {
        calls.push(input.idempotencyKey);
        const existing = providerKey.get(input.idempotencyKey);
        if (existing) return { providerRefundId: existing.id, refund: existing };
        providerKey.set(input.idempotencyKey, {id:'rfnd_Fixture'+index,payment_id:input.providerPaymentId,
          amount:input.amountMinor,status:'processed',currency:'INR'});
        throw new Error('Provider completed the request but the response was lost.');
      },
      async fetchRefund(): Promise<never> { throw new Error('Unexpected lookup'); },
      async fetchPayment(): Promise<never> { throw new Error('Unexpected payment lookup'); },
    };
    await assert.rejects(executeRefund(db,id,provider),/response was lost/);
    await executeRefund(db,id,provider);
    await executeRefund(db,id,provider);
    assert.deepEqual(calls,[id,id]);
    assert.equal(providerKey.size,1);
    await Promise.all(Array.from({length:4},()=>db.query('SELECT public.commerce_record_refund($1,$2,$3,$4,$5,$6)',
      [id,'rfnd_Fixture'+index,'pay_AppliedFixture',part,'INR','processed'])));
  }
  await db.query('DELETE FROM public.user_roles WHERE id=$1',[buyerFinanceGrant]);
  const totals=(await db.query('SELECT refunded_minor::text,status FROM public.payments WHERE id=$1',[capture])).rows[0];
  assert.deepEqual(totals,{ refunded_minor:(BigInt(part)*2n).toString(),status:'partially_refunded' });
  console.log(JSON.stringify({ case:'refund approval binding, provider timeout recovery and repeated partial refunds',requests:3,booked:booked.length,replaysPerRefund:4,...totals }));

  const winner=contention.find(result=>result.status==='fulfilled');
  const winnerId=winner!.value.rows[0]!.data.orderId;
  const vendor=(await db.query<{ id:string;vendor_id:string;total:string }>(
    'SELECT id,vendor_id,total_minor::text AS total FROM public.vendor_orders WHERE order_id=$1',[winnerId])).rows[0]!;
  const seller = (await db.query<{ id:string; owner_user_id:string }>(`SELECT o.id,o.owner_user_id FROM public.organizations o
    JOIN public.vendors v ON v.organization_id=o.id WHERE v.id=$1`,[vendor.vendor_id])).rows[0]!;
  const appId = randomUUID();
  await db.query(`INSERT INTO public.verification_requests(id,applicant_user_id,organization_id,partner_type,status)
    VALUES($1,$2,$3,'vendor','approved')`,[appId,seller.owner_user_id,seller.id]);
  await db.query("SELECT public.identity_partner_transition($1,$2,'suspend','Verification suspended for fixture',NULL,'pg-fixture')",[operator,appId]);
  await assert.rejects(db.query("SELECT public.market_vendor($1,$2,'marketplace.catalog')",[seller.owner_user_id,seller.id]),{code:'42501'});
  await assert.rejects(db.query("SELECT public.market_vendor($1,$2,'commerce.fulfill')",[buyer,seller.id]),{code:'42501'});
  assert.equal((await db.query("SELECT count(*)::int AS offered FROM public.market_offers WHERE vendor_id=$1",[vendor.vendor_id])).rows[0]?.offered,0);
  await db.query('SELECT public.commerce_fulfill_order($1,$2,$3,$4,$5,$6)',[seller.owner_user_id,seller.id,vendor.id,'pack',
    { reason:'Fixture packing',weightGrams:350,lengthCm:20,widthCm:14,heightCm:10 },'pg-fixture']);
  await db.query("SELECT public.identity_partner_transition($1,$2,'require_reverification','Review fixture',NULL,'pg-fixture')",[operator,appId]);
  await db.query("SELECT public.identity_partner_transition($1,$2,'submit',NULL,submitted_payload,'pg-fixture') FROM public.verification_requests WHERE id=$2",
    [seller.owner_user_id,appId]);
  await db.query("SELECT public.identity_partner_transition($1,$2,'start_review',NULL,NULL,'pg-fixture')",[operator,appId]);
  await db.query("SELECT public.identity_partner_transition($1,$2,'approve','Reviewed updated verification',NULL,'pg-fixture')",[operator,appId]);
  assert.ok((await db.query("SELECT public.market_vendor($1,$2,'marketplace.catalog') AS id",[seller.owner_user_id,seller.id])).rows[0]?.id);
  console.log('PASS: restricted seller withheld from new sales, authorized seller could pack an existing order, and reverification restored ordinary access.');
  await db.query('SELECT public.commerce_save_invoice_issuer($1,$2,$3,$4)',[operator,vendor.vendor_id,
    { legalName:'Local Fixture Seller',billingAddress:'41 Test Market, Bengaluru',gstin:'29ABCDE1234F1Z5',stateCode:'29',shippingSac:'996812',active:true },'pg-fixture']);
  const invoice=(await db.query<{ data:{ id:string } }>('SELECT public.commerce_queue_document($1,$2,NULL,$3,$4) AS data',
    [operator,vendor.id,{ placeCode:'29',placeName:'Karnataka',billing:{ name:'Fixture Buyer',address:'Test Market, Bengaluru' } },'pg-fixture'])).rows[0]!.data;
  const draft=(await db.query<{ data:{ lines:{ totalMinor:string }[] } }>('SELECT public.commerce_invoice_job($1) AS data',[invoice.id])).rows[0]!.data;
  assert.equal(draft.lines.reduce((sum,line)=>sum+BigInt(line.totalMinor),0n).toString(),vendor.total);
  const pdf=await renderCommerceInvoice(draft);
  assert.ok(pdf.subarray(0,5).equals(Buffer.from('%PDF-')));
  if (process.env.COMMERCE_VERIFY_PDF_PATH) await writeFile(process.env.COMMERCE_VERIFY_PDF_PATH,pdf);
  await db.query('SELECT public.commerce_invoice_completed($1)',[invoice.id]);
  await assert.rejects(db.query("UPDATE public.commerce_invoice_documents SET snapshot='{}' WHERE id=$1",[invoice.id]),{ code:'23514' });
  for (const [action,data] of [['ship',{reason:'Fixture handover',carrier:'manual',tracking:'FIXTURE001'}],
    ['delivered',{reason:'Fixture delivery'}]] as const) {
    await db.query('SELECT public.commerce_fulfill_order($1,NULL,$2,$3,$4,$5)',[operator,vendor.id,action,data,'pg-fixture']);
  }
  await db.query('SELECT public.commerce_cod_record($1,$2,$3,$4,$5,$6)',[operator,vendor.id,'collection','collection-fixture',vendor.total,'pg-fixture']);
  await assert.rejects(db.query('SELECT public.commerce_cod_record($1,$2,$3,$4,$5,$6)',
    [operator,vendor.id,'remittance','remittance-fixture',vendor.total,'pg-fixture']),{ code:'TP409' });
  await db.query('SELECT public.commerce_cod_record($1,$2,$3,$4,$5,$6)',[reviewer,vendor.id,'remittance','remittance-fixture',vendor.total,'pg-fixture']);
  await db.query("UPDATE public.vendor_orders SET delivered_at=now()-interval '90 days' WHERE id=$1",[vendor.id]);
  const settlement=(await db.query<{ data:{ id:string;status:string } }>('SELECT public.commerce_prepare_settlement($1,$2,$3,$4) AS data',
    [operator,vendor.id,'Fixture commission','pg-fixture'])).rows[0]!.data;
  assert.equal(settlement.status,'pending');
  await assert.rejects(db.query('SELECT public.commerce_approve_settlement($1,$2,$3,$4)',
    [operator,settlement.id,'Fixture approval','pg-fixture']),{ code:'42501' });
  const approved=(await db.query<{ data:{ status:string } }>('SELECT public.commerce_approve_settlement($1,$2,$3,$4) AS data',
    [reviewer,settlement.id,'Fixture approval','pg-fixture'])).rows[0]!.data;
  assert.equal(approved.status,'approved');
  const rules=(await db.query('SELECT gross_minor=fee_minor+tax_minor+payable_minor AS balanced FROM public.commerce_vendor_earnings WHERE vendor_order_id=$1',[vendor.id])).rows[0];
  assert.equal(rules.balanced,true);
  console.log(JSON.stringify({ case:'invoice, COD remittance and settlement',pdfBytes:pdf.length,immutableInvoice:true,
    acceptedIndependentApprovals:2,netAllocationBalanced:true,settlementState:approved.status }));

  const fabricVendor=(await db.query<{ id:string;vendor_id:string }>('SELECT id,vendor_id FROM public.vendor_orders WHERE order_id=$1',[charged.orderId])).rows[0]!;
  const fabricItem=(await db.query<{ id:string;inventory_id:string }>('SELECT id,inventory_id FROM public.order_items WHERE vendor_order_id=$1',[fabricVendor.id])).rows[0]!;
  for (const [action,data] of [
    ['pack',{ reason:'Fixture pack',weightGrams:300,lengthCm:20,widthCm:15,heightCm:10 }],
    ['ship',{reason:'Fixture handover',carrier:'manual',tracking:'FIXTURE002'}],['delivered',{reason:'Fixture delivery'}],
  ] as const) await db.query('SELECT public.commerce_fulfill_order($1,NULL,$2,$3,$4,$5)',[operator,fabricVendor.id,action,data,'pg-fixture']);
  await db.query('SELECT public.commerce_save_invoice_issuer($1,$2,$3,$4)',[operator,fabricVendor.vendor_id,
    { legalName:'Local Fabric Seller',billingAddress:'42 Test Market, Bengaluru',gstin:'29ABCDE1234F2Z5',stateCode:'29',shippingSac:'996812',active:true },'pg-fixture']);
  const fabricInvoice=(await db.query<{ data:{ id:string } }>('SELECT public.commerce_queue_document($1,$2,NULL,$3,$4) AS data',
    [operator,fabricVendor.id,{ placeCode:'29',placeName:'Karnataka',billing:{ name:'Fixture Buyer',address:'Test Market, Bengaluru' } },'pg-fixture'])).rows[0]!.data;
  await db.query('SELECT public.commerce_invoice_completed($1)',[fabricInvoice.id]);
  const requestReturn=async(type:string)=>{
    const result=(await db.query<{ data:{ id:string } }>('SELECT public.commerce_request_return($1,$2,$3,$4) AS data',
      [buyer,charged.orderId,randomUUID(),{ itemId:fabricItem.id,quantity:'0.25',type,reason:'damaged' }])).rows[0]!.data.id;
    for (const action of ['approve','receive','inspect']) await db.query('SELECT public.commerce_return_decision($1,NULL,$2,$3,$4,$5)',
      [operator,result,action,'Fixture inspection','pg-fixture']);
    return result;
  };
  const replacement=await requestReturn('replacement');
  const stockBefore=(await db.query<{qty:string}>('SELECT available_qty::text AS qty FROM public.inventories WHERE id=$1',[fabricItem.inventory_id])).rows[0]!.qty;
  const replacementDispatch={ action:'dispatch',carrier:'manual',tracking:'FIXTURE003',reason:'Fixture replacement' };
  for(let i=0;i<2;i++) await db.query('SELECT public.commerce_replace_order_item($1,NULL,$2,$3,$4)',[operator,replacement,replacementDispatch,'pg-fixture']);
  const stockAfter=(await db.query<{qty:string}>('SELECT available_qty::text AS qty FROM public.inventories WHERE id=$1',[fabricItem.inventory_id])).rows[0]!.qty;
  assert.equal(Number(stockBefore)-Number(stockAfter),0.25);
  await db.query('SELECT public.commerce_replace_order_item($1,NULL,$2,$3,$4)',
    [operator,replacement,{action:'delivered',reference:'fixture-proof',reason:'Fixture delivery'},'pg-fixture']);
  const returnId=await requestReturn('return_refund');
  const refund=(await db.query<{data:{refundId:string}}> ('SELECT public.commerce_return_decision($1,NULL,$2,$3,$4,$5) AS data',
    [operator,returnId,'refund','Fixture inspection','pg-fixture'])).rows[0]!.data.refundId;
  const refundMinor=(await db.query<{amount:string}>('SELECT amount_minor::text AS amount FROM public.refunds WHERE id=$1',[refund])).rows[0]!.amount;
  await db.query('SELECT public.commerce_approve_refund($1,$2,(SELECT public.commerce_refund_review_version(r,p) FROM public.refunds r JOIN public.payments p ON p.id=r.payment_id WHERE r.id=$2),$3,$4)',[operator,refund,'Fixture approval','pg-fixture']);
  await db.query('SELECT public.commerce_record_refund($1,$2,$3,$4,$5,$6)',[refund,'rfnd_ReturnFixture','pay_AppliedFixture',refundMinor,'INR','processed']);
  const credit=(await db.query<{data:{id:string}}>("SELECT public.commerce_queue_document($1,$2,$3,'{}',$4) AS data",
    [operator,fabricVendor.id,refund,'pg-fixture'])).rows[0]!.data.id;
  const creditDraft=(await db.query<{ data:{ kind:string;lines:{ totalMinor:string }[] } }>('SELECT public.commerce_invoice_job($1) AS data',[credit])).rows[0]!.data;
  assert.equal(creditDraft.kind,'credit_note');
  assert.equal(creditDraft.lines[0]!.totalMinor,refundMinor);
  await renderCommerceInvoice(creditDraft);
  console.log(JSON.stringify({ case:'fractional replacement and credit note',stockDeducted:'0.25',dispatchReplays:2,creditMinor:refundMinor }));

  await db.query('SELECT public.commerce_promotion($1,NULL,$2,$3)',[operator,{
    code:'LAST-USE',title:'Local fixture coupon',type:'flat_minor',value:500,minimum:'0',totalUses:1,usesPerCustomer:1,
    validFrom:'2020-01-01T00:00:00.000Z',validUntil:'2099-01-01T00:00:00.000Z',active:true,firstOrderOnly:false,wholesaleEligible:true,
  },'pg-fixture']);
  for(const user of [buyer,buyer2]) await db.query("SELECT public.commerce_edit_cart($1,$2,'coupon',$3)",
    [user,randomUUID(),{ code:'LAST-USE' }]);
  const [promo1,promo2]=await Promise.all([quote(buyer,fabric),quote(buyer2,fabric)]);
  const claims=await Promise.allSettled([confirm(buyer,promo1,'online'),confirm(buyer2,promo2,'online')]);
  assert.equal(claims.filter(result=>result.status==='fulfilled').length,1);
  assert.ok(claims.some(result=>result.status==='rejected' && (result.reason as {code:string}).code==='TP409'));
  const losingActor=claims[0]?.status==='rejected' ? buyer : buyer2;
  const stale=claims[0]?.status==='rejected' ? promo1 : promo2;
  await db.query("SELECT public.commerce_edit_cart($1,$2,'coupon',$3)",[losingActor,randomUUID(),{ code:null }]);
  await assert.rejects(confirm(losingActor,stale,'online'),{ code:'TP409' });
  console.log(JSON.stringify({ case:'last coupon use and changed cart',simultaneousQuotes:2,couponHolds:1,changedCart:'rejected' }));

  const connection=await db.connect();
  try {
    await connection.query('SET ROLE authenticated');
    await assert.rejects(connection.query('SELECT count(*) FROM public.checkout_sessions'),{ code:'42501' });
    await assert.rejects(connection.query('SELECT public.commerce_apply_capture($1,$2,$3,$4)',
      ['order_LateFixture','pay_Illegal',online.quote.totalMinor,'INR']),{ code:'42501' });
    console.log(JSON.stringify({ case:'direct authenticated SQL',checkoutRows:'permission denied',forgedCapture:'permission denied' }));
  } finally {
    await connection.query('RESET ROLE');
    connection.release();
  }
} finally {
  await db.end();
  if (created) await control.query(`DROP DATABASE "${name}"`);
  await control.end();
}
