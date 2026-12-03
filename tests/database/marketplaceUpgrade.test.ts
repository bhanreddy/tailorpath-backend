import { randomUUID } from 'node:crypto';
import { expect,it } from 'vitest';
import { createTestDatabase } from '../helpers/pgliteDb.js';

it('migrates existing catalog and offer-level stock without changing historical IDs or quantities',async() => {
  const [user,org,vendor,category,product,variant,first,second]=Array.from({ length:8 },()=>randomUUID());
  const db=await createTestDatabase(async(name,pg) => {
    if (!name.startsWith('0012_')) return;
    await pg.query('INSERT INTO auth.users(id,email) VALUES($1,$2)',[user,'upgrade@example.test']);
    await pg.query("INSERT INTO public.profiles(id,full_name) VALUES($1,'Legacy seller')",[user]);
    await pg.query(`INSERT INTO public.organizations(id,owner_user_id,org_type,trade_name,legal_name,slug,verification_status)
      VALUES($1,$2,'vendor','Legacy seller','Legacy seller','legacy-marketplace-upgrade','approved')`,[org,user]);
    await pg.query(`INSERT INTO public.vendors(id,organization_id,display_name,dispatch_pin_code,dispatch_state,verification_status,is_active)
      VALUES($1,$2,'Legacy seller','560001','Karnataka','approved',true)`,[vendor,org]);
    await pg.query("INSERT INTO public.categories(id,slug,name) VALUES($1,'legacy-cat','Legacy category')",[category]);
    await pg.query(`INSERT INTO public.products(id,category_id,slug,title,description,moderation_status)
      VALUES($1,$2,'legacy-machine','Legacy machine','Foundation marketplace item','approved')`,[product,category]);
    await pg.query("INSERT INTO public.product_variants(id,product_id,sku,title,mrp_minor) VALUES($1,$2,'LEGACY-VARIANT','Standard',12000)",[variant,product]);
    await pg.query(`INSERT INTO public.vendor_offers(id,vendor_id,variant_id,seller_sku,unit_price_minor,status,is_wholesale)
      VALUES($1,$3,$4,'LEGACY-SKU',10000,'active',false),($2,$3,$4,'LEGACY-SKU',9000,'active',true)`,[first,second,vendor,variant]);
    await pg.query('INSERT INTO public.inventories(offer_id,available_qty,reserved_qty) VALUES($1,17,3),($2,2,0)',[first,second]);
  });
  try {
    const rows=await db.db.query<{ offer_id:string;sku_id:string;location_id:string;stock:string;reserved:string }>(`SELECT
      offer_id,sku_id,location_id,available_qty::text AS stock,reserved_qty::text AS reserved
      FROM public.inventories WHERE offer_id=ANY($1::uuid[])`,[[first,second]]);
    expect(new Set(rows.rows.map((row) => row.sku_id)).size).toBe(1);
    expect(new Set(rows.rows.map((row) => row.location_id)).size).toBe(2);
    expect(rows.rows).toEqual(expect.arrayContaining([expect.objectContaining({ offer_id:first,stock:'17',reserved:'3' }),
      expect.objectContaining({ offer_id:second,stock:'2',reserved:'0' })]));
    expect((await db.db.query('SELECT id FROM public.market_products WHERE id=$1',[product])).rows).toEqual([{ id:product }]);
  } finally { await db.pg.close(); }
});
