import { strict as assert } from 'node:assert';
import { randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { Pool } from 'pg';
import { browseSql, newestSql } from '../src/modules/marketplace/repository.js';

const url = process.env.MARKETPLACE_TEST_DATABASE_URL;
if (!url) throw new Error('Set MARKETPLACE_TEST_DATABASE_URL to a disposable PostgreSQL cluster.');
const control = new Pool({ connectionString:url,max:1 });
const dbName = `tailorpath_market_${randomUUID().replaceAll('-','').slice(0,12)}`;
const original = new URL(url);
original.pathname='/'+dbName;
const run = new Pool({ connectionString:original.toString(),max:12 });
let created=false;
try {
  await control.query(`CREATE DATABASE "${dbName}"`);
  created=true;
  await run.query(await readFile(new URL('../tests/helpers/supabase-shim.sql',import.meta.url),'utf8'));
  await run.query(await readFile(new URL('../schema.sql',import.meta.url),'utf8'));
  await run.query(`SET app.allow_marketplace_fixtures='on';\n`+await readFile(new URL('../supabase/fixtures/marketplace.sql',import.meta.url),'utf8'));

  const actor='e3000000-0000-4000-8000-000000000001',org='e3000000-0000-4000-8000-000000000011';
  const offer='e3000000-0000-4000-8000-000000000051';
  const location='e3000000-0000-4000-8000-000000000061',target='e3000000-0000-4000-8000-000000000062';
  const sku=(await run.query<{ sku_id:string }>('SELECT sku_id FROM public.vendor_offers WHERE id=$1',[offer])).rows[0]!.sku_id;
  const move=(key:string,operation:string,quantity:string,from=location,destinationId?:string) =>
    run.query('SELECT public.market_move_stock($1,$2,$3,$4,$5) AS data',[actor,org,key,{
      skuId:sku,locationId:from,destinationId,operation,quantity,reason:'PostgreSQL independent connection test',
    },'postgres-test']);
  const first=await Promise.allSettled(Array.from({ length:12 },()=> move(randomUUID(),'adjustment','-1')));
  assert.equal(first.filter((x)=>x.status==='fulfilled').length,4);
  assert.equal(first.filter((x)=>x.status==='rejected' && (x.reason as { code?:string }).code==='TP411').length,8);
  const key=randomUUID();
  const replays=await Promise.all(Array.from({ length:8 },()=> move(key,'received','28')));
  assert.equal(new Set(replays.map((x)=>x.rows[0].data.id)).size,1);
  await move(randomUUID(),'transfer','10',location,target);
  for (let i=0;i<8;i++) {
    await Promise.all([move(randomUUID(),'transfer','1',location,target),move(randomUUID(),'transfer','1',target,location)]);
  }
  const balance=await run.query<{ total:string }>('SELECT SUM(available_qty)::text AS total FROM public.inventories WHERE sku_id=$1',[sku]);
  assert.equal(balance.rows[0]?.total,'28');
  console.log(JSON.stringify({ concurrentAdjustments:12, accepted:4,insufficientStock:8,identicalReplays:8,transferPairs:8,physicalAfter:'28' }));

  const quote=await run.query<{ data: { inventoryQuantity:string;subtotalMinor:string } }>(
    'SELECT public.market_quote($1,1.25) AS data',['e3000000-0000-4000-8000-000000000053']);
  assert.equal(quote.rows[0]?.data.subtotalMinor,'23125');
  assert.equal(quote.rows[0]?.data.inventoryQuantity,'1.25');

  await run.query(`INSERT INTO public.products(category_id,slug,title,description,model_number,moderation_status,published_at)
     SELECT c.id,'bench-product-'||g,CASE WHEN g%250=0 THEN 'Industrial Overlock Sewing Machine ' ELSE 'Tailoring Supply ' END||g,
       'Heavy duty certified benchmark fixture', 'BENCH-'||g,'published',now()
     FROM generate_series(1,20000) g CROSS JOIN public.categories c WHERE c.slug='industrial-machines';
    INSERT INTO public.product_variants(product_id,sku,title,mrp_minor)
      SELECT id,model_number,'Standard',100000 FROM public.products WHERE slug LIKE 'bench-product-%';
    INSERT INTO public.vendor_offers(vendor_id,variant_id,seller_sku,unit_price_minor,status)
      SELECT 'e3000000-0000-4000-8000-000000000021',id,sku,80000,'active' FROM public.product_variants WHERE sku LIKE 'BENCH-%';
    INSERT INTO public.inventories(vendor_id,sku_id,location_id,available_qty)
      SELECT vendor_id,id,'e3000000-0000-4000-8000-000000000062',14 FROM public.vendor_skus WHERE code LIKE 'BENCH-%';
    ANALYZE;`);
  for (const [scenario,params] of [
    ['exact model',['BENCH-10000',null,'{}','relevance',null,null,25]],
    ['combined category, price and stock',['industrial overlock','sewing-machines','{"minPrice":"70000","maxPrice":"85000","available":true}','price_asc',null,null,25]],
    ['category browse',['','sewing-machines','{}','newest',null,null,25]],
  ] as const) {
    const samples:number[]=[];
    let hitIndex=false;
    for (let i=0;i<6;i++) {
      const { rows } = await run.query(`EXPLAIN (ANALYZE,BUFFERS,FORMAT JSON) ${scenario==='category browse' ? newestSql : browseSql}`,[...params]);
      const plan=rows[0]['QUERY PLAN'][0];
      if (i>0) samples.push(plan['Execution Time']);
      hitIndex=hitIndex || /market_search_(document|model_exact|model_trgm|name_trgm)/.test(JSON.stringify(plan.Plan));
    }
    const sorted=samples.sort((a,b)=>a-b);
    console.log(JSON.stringify({ scenario,products:20004,medianMs:sorted[2],maxMs:sorted[4],searchIndexInPlan:hitIndex }));
  }
} finally {
  await run.end();
  if (created) await control.query(`DROP DATABASE "${dbName}"`);
  await control.end();
}
