import { createAssuredFixtureVerifier } from '../helpers/adminAuth.js';
import { createHmac,randomUUID } from 'node:crypto';
import request from 'supertest';
import { afterAll,beforeAll,describe,expect,it } from 'vitest';
import { createApp } from '../../src/app.js';
import { createTestDatabase,type TestPostgresContext } from '../helpers/pgliteDb.js';
import { readFile } from 'node:fs/promises';
import { acceptPaymentWebhook,prepareRazorpayOrder } from '../../src/modules/commerce/payments.js';
import { RazorpayAdapter } from '../../src/integrations/registry.js';

const buyer='e3000000-0000-4000-8000-000000000004';
const seller='e3000000-0000-4000-8000-000000000001';
const sellerOrg='e3000000-0000-4000-8000-000000000011';
const operator='e3000000-0000-4000-8000-000000000003';
const machine='e3000000-0000-4000-8000-000000000051';
const fabric='e3000000-0000-4000-8000-000000000053';
const address=randomUUID();

describe('Phase 04 checkout',() => {
  let ctx:TestPostgresContext;
  let app:ReturnType<typeof createApp>;
  let checkout:string,order:string,quoteToken:string,amount:string;
  const call=(method:'get'|'post'|'patch'|'delete',path:string,actor=buyer) =>
    request(app)[method]('/api/v1'+path).set('Authorization','Bearer '+actor);
  beforeAll(async () => {
    ctx=await createTestDatabase();
    await ctx.pg.exec("SET app.allow_marketplace_fixtures='on';\n"+
      await readFile(new URL('../../supabase/fixtures/marketplace.sql',import.meta.url),'utf8'));
    await ctx.db.query(`INSERT INTO public.addresses(id,user_id,label,recipient_name,phone_e164,line1,city,state,pin_code)
       VALUES($1,$2,'Home','Checkout Buyer','+919999999999','Test Market','Bengaluru','Karnataka','560001')`,[address,buyer]);
    await ctx.db.query(`INSERT INTO public.commerce_delivery_rates(location_id,destination_pin,label,shipping_minor,cod_allowed)
      SELECT id,'560001','Configured test tariff',5000,true FROM public.inventory_locations
      WHERE id IN ('e3000000-0000-4000-8000-000000000061','e3000000-0000-4000-8000-000000000063')`);
    app=createApp({ dbOverride:ctx.db,authDeps:{ verifyJwt: createAssuredFixtureVerifier(ctx.db) } });
  });
  afterAll(async()=>ctx?.pg.close());

  it('merges duplicate fractional quantities idempotently and detects stale updates',async()=>{
    const key=randomUUID();
    const input={ items:[{ offerId:machine,quantity:'1' },{ offerId:fabric,quantity:'0.50' },{ offerId:fabric,quantity:'0.75' }] };
    const got=await call('post','/cart/merge').set('Idempotency-Key',key).send(input).expect(200);
    expect(got.body.data.items.find((line:{offerId:string})=>line.offerId===fabric)).toMatchObject({ quantity:'1.25' });
    const replay=await call('post','/cart/merge').set('Idempotency-Key',key).send(input).expect(200);
    expect(replay.body.data).toEqual(got.body.data);
    await call('post','/cart/merge').set('Idempotency-Key',key).send({ items:input.items.slice(1) }).expect(409);
    const item=got.body.data.items[0];
    await call('patch','/cart/items/'+item.id).set('Idempotency-Key',randomUUID()).send({ saved:true,version:'0' }).expect(409);
  });

  it('prices by real SKU, splits by vendor and reserves exact fractions',async()=>{
    const q=await call('post','/checkout').set('Idempotency-Key',randomUUID()).send({ addressId:address }).expect(201);
    checkout=q.body.data.id;quoteToken=q.body.data.quoteToken;amount=q.body.data.quote.totalMinor;
    expect(q.body.data.quote).toMatchObject({ subtotalMinor:'1852125',shippingMinor:'10000',totalMinor:'1862125',canCod:true });
    expect(q.body.data.quote.lines[0]).not.toHaveProperty('location_id');
    await call('post',`/checkout/${checkout}/confirm`).set('Idempotency-Key',randomUUID()).send({ quoteToken,method:'online' }).expect(503);
    const { rows:[held] }=await ctx.db.query<{ data:{ orderId:string } }>(
      'SELECT public.commerce_confirm_checkout($1,$2,$3,$4,$5) AS data',[buyer,checkout,randomUUID(),quoteToken,'online']);
    order=held!.data.orderId;
    const balances=await ctx.db.query<{ quantity:string }>('SELECT quantity::text FROM public.inventory_reservations WHERE order_id=$1 ORDER BY quantity',[order]);
    expect(balances.rows).toEqual([{quantity:'1'},{quantity:'1.25'}]);
    expect((await ctx.db.query('SELECT id FROM public.vendor_orders WHERE order_id=$1',[order])).rows).toHaveLength(2);
  });

  it('recovers a lost provider response, rejects tampered raw bytes and processes one signed event',async()=>{
    const payment=(await ctx.db.query<{ id:string }>('SELECT id FROM public.payments WHERE source_id=$1',[order])).rows[0]!.id;
    const ref='order_VerifiedTest';
    let attempts=0;
    const fake={ createPaymentIntent:async()=>{ attempts++;throw new Error('response lost'); },
      findOrder:async(receipt:string)=>({ id:ref,amount:Number(amount),currency:'INR',receipt }),
      fetchOrderPayments:async()=>[],fetchPayment:async()=>{ throw new Error('not used'); },verifyCheckoutSignature:()=>false };
    await expect(prepareRazorpayOrder(ctx.db,payment,fake)).rejects.toThrow('response lost');
    await prepareRazorpayOrder(ctx.db,payment,fake);
    expect(attempts).toBe(1);
    const adapter=new RazorpayAdapter('rzp_test_fixture','fixture-checkout-signing-key','fixture-webhook-signing-key');
    const eventBody=Buffer.from(JSON.stringify({ event:'payment.captured',payload:{ payment:{ entity:{
      status:'captured',id:'pay_VerifiedTest',order_id:ref,amount:Number(amount),currency:'INR',
    } } } }));
    const signature=createHmac('sha256','fixture-webhook-signing-key').update(eventBody).digest('hex');
    await expect(acceptPaymentWebhook(ctx.db,adapter,Buffer.concat([eventBody,Buffer.from(' ')]),'evt-tampered',signature))
      .rejects.toThrow('Invalid payment webhook signature.');
    for(let i=0;i<10;i++) await acceptPaymentWebhook(ctx.db,adapter,eventBody,'evt-verified',signature);
    const event=(await ctx.db.query<{id:string}>("SELECT id FROM public.payment_webhook_events WHERE provider_event_id='evt-verified'")).rows[0]!.id;
    await ctx.db.query('SELECT public.commerce_apply_webhook($1)',[event]);
    await ctx.db.query('SELECT public.commerce_apply_webhook($1)',[event]);
    const states=await call('get','/checkout/'+checkout).expect(200);
    expect(states.body.data).toMatchObject({ state:'confirmed',orderId:order });
    const lines=await ctx.db.query('SELECT direction,amount_minor::text FROM public.financial_ledger_entries WHERE reference_id=$1',[payment]);
    expect(lines.rows).toHaveLength(2);
    expect(new Set(lines.rows.map((line)=>line.amount_minor))).toEqual(new Set([amount]));
    await call('get','/orders/'+order,seller).expect(404);
  });

  it('exposes only assigned seller orders and applies item cancellation once',async()=>{
    const item=(await ctx.db.query<{id:string;vendor_order_id:string}>(
      'SELECT id,vendor_order_id FROM public.order_items WHERE order_id=$1 AND offer_id=$2',[order,fabric])).rows[0]!;
    await call('get','/partner/orders/'+item.vendor_order_id,seller).set('X-Organization-Id',sellerOrg).expect(404);
    await call('get','/admin/payments',buyer).expect(403);
    const key=randomUUID();
    for(let i=0;i<2;i++) await ctx.db.query('SELECT public.commerce_cancel_item($1,$2,$3,$4,$5)',[buyer,order,item.id,key,'Cancelled before packing']);
    expect((await ctx.db.query('SELECT id FROM public.refunds WHERE order_item_id=$1',[item.id])).rows).toHaveLength(1);
    const pending=await call('get','/orders/'+order).expect(200);
    expect(pending.body.data.vendors.map((row:{status:string})=>row.status).sort()).toEqual(['cancelled','confirmed']);
    await call('get','/admin/orders',operator).expect(200);
  });
});
