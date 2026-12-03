import { createHash } from 'node:crypto';
import type { Router } from 'express';
import { z } from 'zod';
import { ValidationError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { id, record, route, rows } from '../identity/http.js';
import { offerInput, slug } from './contracts.js';
import { marketMutation } from './repository.js';
import { vendorId, workspace } from './workspaces.js';

const headers = ['product_slug','variant_id','seller_sku','price_minor','selling_unit','pack_size','minimum','increment','dispatch_days','wholesale_only'];
const csvBody = z.strictObject({ csv: z.string().min(1).max(76_000) });
const importRow = z.tuple([slug,id,z.string().min(1).max(80),z.string(),z.string(),z.string(),z.string(),z.string(),
  z.string().regex(/^\d{1,2}$/),z.enum(['true','false'])]);

export function parseCsv(source: string, format: { columns: readonly string[]; maxRows: number; rowLabel: string } = {
  columns: headers, maxRows: 100, rowLabel: 'offer rows',
}) {
  const lines: string[][] = [];
  let current: string[] = [];
  let field = '';
  let state: 'start' | 'text' | 'quoted' | 'closed' = 'start';
  const input = source.replace(/^\uFEFF/,'').replace(/\r\n?/g,'\n');
  const invalid = () => new ValidationError([{ path:'csv', message:`Invalid CSV quoting near record ${lines.length+1}.` }]);
  for (const char of `${input}\n`) {
    if (state === 'quoted') {
      if (char === '"') state = 'closed';
      else field += char;
    } else if (char === '"') {
      if (state === 'closed') { field += '"'; state = 'quoted'; }
      else if (state === 'start') state = 'quoted';
      else throw invalid();
    } else if (char === ',' || char === '\n') {
      current.push(field);
      field = '';
      state = 'start';
      if (char === '\n') {
        if (current.some((entry) => entry.trim())) lines.push(current);
        current = [];
      }
    } else {
      if (state === 'closed') throw invalid();
      state = 'text';
      field += char;
    }
    if (lines.length > format.maxRows + 1) throw new ValidationError([{
      path:'csv', message:`Each CSV can contain up to ${format.maxRows} ${format.rowLabel}.`,
    }]);
  }
  if (state === 'quoted') throw invalid();
  if (!lines.length || lines[0]?.length !== format.columns.length || format.columns.some((column, index) => lines[0]?.[index] !== column)) {
    throw new ValidationError([{ path:'csv', message:'The columns must match the downloadable template.' }]);
  }
  return lines.slice(1);
}

async function preview(db: DatabaseClient, seller: unknown, csv: string) {
  const lines = parseCsv(csv);
  const matched = await rows<{ id:string; slug:string; title:string; inventory_unit:string }>(db,`SELECT v.id,p.slug,p.title,v.inventory_unit FROM public.product_variants v
    JOIN public.market_products p ON p.id=v.product_id WHERE v.is_active AND v.id=ANY($1::uuid[])`,
  [lines.map((line) => line[1]).filter((v) => id.safeParse(v).success)]);
  const existing = await rows<{ variant_id:string; seller_sku:string; is_wholesale:boolean }>(db,`SELECT variant_id,seller_sku,is_wholesale FROM public.vendor_offers
    WHERE vendor_id=$1 AND (seller_sku=ANY($2::text[]) OR variant_id=ANY($3::uuid[]))`,
  [seller,lines.map((row) => row[2]?.trim() ?? ''),matched.map((row) => row.id)]);
  const seen = new Map<string,string>();
  const channels = new Set<string>();
  const errors: { row:number; message:string }[] = [];
  const offers: z.output<typeof offerInput>[] = [];
  const products: { row:number; product:string; sku:string }[] = [];
  for (const [index, raw] of lines.entries()) {
    const row = index + 2;
    const parsed = importRow.safeParse(raw.map((value) => value.trim()));
    if (!parsed.success) { errors.push({ row,message:'Check the product slug, variant UUID, SKU and wholesale flag.' }); continue; }
    const [product,variantId,sku,priceMinor,sellUnit,packSize,minimum,increment,days,wholesale] = parsed.data;
    const found = matched.find((v) => v.slug === product && v.id === variantId);
    const offer = offerInput.safeParse({ variantId,sku,priceMinor,sellUnit,packSize,minimum,increment,dispatchDays:Number(days),wholesaleOnly:wholesale === 'true' });
    const channel = `${variantId}:${wholesale}`;
    const duplicate = channels.has(channel) || (seen.has(sku) && seen.get(sku)!==variantId)
      || existing.some((entry) => (entry.variant_id===variantId && entry.is_wholesale===(wholesale==='true'))
        || (entry.seller_sku===sku && entry.variant_id!==variantId));
    if (!found || !offer.success || duplicate) {
      errors.push({ row,message:duplicate ? 'This seller SKU or variant price channel is already present.'
        : !found ? 'Choose a published product and one of its active variant IDs.'
        : (offer.error?.issues.map((issue) => `${issue.path.join('.')}: ${issue.message}`).join(' · ') ?? 'Enter a valid offer.') });
      continue;
    }
    seen.set(sku,variantId);
    channels.add(channel);
    offers.push(offer.data);
    products.push({ row,product:found.title,sku });
  }
  if (lines.length===0) errors.push({ row:2,message:'Add at least one offer row.' });
  return { rows:lines.length,products,errors,offers };
}

export function mountMarketplaceImports(router: Router, store?: DatabaseClient | null) {
  const tag = 'Marketplace CSV imports';
  route(router,store,{ method:'get',path:'/partner/catalog/import-template',title:'Download seller offer CSV template',tag,responseType:'csv' },
    async ({ db,auth,response }) => {
      await vendorId(db,auth,'marketplace.offers');
      response.type('text/csv').attachment('tailorpath-offers.csv').send(`${headers.join(',')}\r\n`);
    });
  route(router,store,{ method:'post',path:'/partner/catalog/imports/preview',title:'Validate CSV and match published variants',tag,body:csvBody },
    async ({ db,auth,body }) => {
      const { offers,...report } = await preview(db,await vendorId(db,auth,'marketplace.offers'),body.csv);
      const validated = await rows<{ errors:{ row:number;message:string }[] }>(db,
        'SELECT public.market_validate_import($1,$2,$3) AS errors',
        [auth.userId,workspace(auth),JSON.stringify(offers)]);
      return { ...report,errors:[...report.errors,...(validated[0]?.errors ?? []).map((item) => ({
        ...item,row:report.products[item.row-2]?.row ?? item.row,
      }))] };
    });
  route(router,store,{ method:'post',path:'/partner/catalog/imports',title:'Queue a validated offer CSV import',tag,body:csvBody,status:202,idempotency:true },
    async ({ db,auth,body,request }) => {
      const key = id.parse(request.header('Idempotency-Key'));
      const seller = await vendorId(db,auth,'marketplace.offers');
      const source = createHash('sha256').update(body.csv).digest('hex');
      const [prior] = await rows<{ source: string; state:string }>(db,`SELECT input->>'source' AS source,state FROM public.catalog_imports
        WHERE vendor_id=$1 AND id=$2`,[seller,key]);
      if (prior?.source === source) return { id:key,state:prior.state };
      const result = await preview(db,seller,body.csv);
      if (result.errors.length) throw new ValidationError(result.errors.map((e) => ({ path:`row ${e.row}`,message:e.message })));
      return marketMutation(db,'SELECT public.market_begin_import($1,$2,$3,$4) AS data',
        [auth.userId,workspace(auth),key,JSON.stringify({ source,offers:result.offers })]);
    });
  route(router,store,{ method:'get',path:'/partner/catalog/imports/:id',title:'Check the outcome of a seller import',tag },
    async ({ db,auth,params }) => record(db,`SELECT id,state,result,created_at,updated_at FROM public.catalog_imports WHERE id=$1 AND vendor_id=$2`,
      [params.id,await vendorId(db,auth,'marketplace.offers')]));
}
