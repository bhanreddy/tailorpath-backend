import { createAssuredFixtureVerifier } from '../helpers/adminAuth.js';
import { randomUUID } from 'node:crypto';
import request from 'supertest';
import { afterAll,beforeAll,describe,expect,it,vi } from 'vitest';
import { createApp } from '../../src/app.js';
import { createTestDatabase,type TestPostgresContext } from '../helpers/pgliteDb.js';

vi.mock('../../src/database/supabase.js',() => ({
  getSupabaseAdminClient: () => ({ storage:{ from:(bucket:string) => ({
    upload:async (path:string) => bucket==='catalog-private' && /^[0-9a-f-]{36}\/[0-9a-f-]{36}$/.test(path)
      ? { error:null } : { error:{ statusCode:'400' } },
    createSignedUrl:async () => ({ data:{ signedUrl:'https://storage.example.test/signed-image' },error:null }),
    remove:async () => ({ error:null }),
  }) } }),
}));

const png=Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/xscAAAAASUVORK5CYII=','base64');

describe('marketplace API',() => {
  let ctx:TestPostgresContext;
  let app:ReturnType<typeof createApp>;
  const seller=randomUUID(),seller2=randomUUID(),buyer=randomUUID(),admin=randomUUID();
  const org=randomUUID(),org2=randomUUID();
  let category:string,brand:string;
  const product=randomUUID(),red=randomUUID(),blue=randomUUID();
  let skuId:string,offerId:string,location:string,destination:string;

  const call=(method:'get'|'post'|'patch'|'delete',path:string,user?:string,workspace?:string) => {
    let req=request(app)[method](`/api/v1${path}`);
    if (user) req=req.set('Authorization',`Bearer ${user}`);
    if (workspace) req=req.set('X-Organization-Id',workspace);
    return req;
  };

  beforeAll(async () => {
    ctx=await createTestDatabase();
    app=createApp({ dbOverride:ctx.db,authDeps:{ verifyJwt: createAssuredFixtureVerifier(ctx.db) } });
    for (const id of [seller,seller2,buyer,admin]) {
      await ctx.db.query('INSERT INTO auth.users(id,email) VALUES($1,$2)',[id,`${id}@example.test`]);
      await call('get','/profile',id).expect(200);
    }
    await ctx.db.query("INSERT INTO public.user_roles(user_id,role_id) SELECT $1,id FROM public.roles WHERE code='admin'",[admin]);
    for (const [actor,workspace,name] of [[seller,org,'Needle & Spool Supply'],[seller2,org2,'Independent Sewing Supply']]) {
      await ctx.db.query(`INSERT INTO public.organizations(id,owner_user_id,org_type,trade_name,legal_name,slug,verification_status)
        VALUES($1::uuid,$2,'vendor',$3,$3,$1::uuid::text,'approved')`,[workspace,actor,name]);
      await ctx.db.query("INSERT INTO public.organization_members(organization_id,user_id,member_role,status) VALUES($1,$2,'owner','active')",[workspace,actor]);
      await ctx.db.query("INSERT INTO public.vendors(organization_id,display_name,is_active,verification_status) VALUES($1,$2,true,'approved')",[workspace,name]);
    }
    category=(await call('get','/categories/threads').expect(200)).body.data.id;
    brand=(await call('get','/brands?limit=100').expect(200)).body.data.items.find((item:{ slug:string }) => item.slug==='usha-janome').id;
  });
  afterAll(async()=>ctx?.pg.close());

  const draft=() => ({ id:product,categoryId:category,brandId:brand,title:'Silk Sewing Thread',slug:'silk-sewing-thread',
    description:'Twisted silk thread for machine stitching and blouse seams.',modelNumber:'ST-120',
    variants:[{ id:red,title:'Scarlet',inventoryUnit:'piece',attributes:{ color:'Scarlet' } },
      { id:blue,title:'Indigo',inventoryUnit:'piece',attributes:{ color:'Indigo' } }] });
  const offer=() => ({ variantId:red,sku:'ST-120-S',priceMinor:'10000',mrpMinor:'11000',sellUnit:'pack',packSize:'10',minimum:'1',
    increment:'1',dispatchDays:2,status:'active',tiers:[{ minimum:'10',priceMinor:'9000' },{ minimum:'50',priceMinor:'8000' }] });

  it('guards draft edits and publishes only after authorized moderation',async () => {
    await call('post','/partner/products',buyer,org).send(draft()).expect(403);
    const input=draft();
    await call('post','/partner/products',seller,org).send({ ...input,variants:[
      input.variants[0],{ ...input.variants[0],id:blue },
    ] }).expect(409);
    await call('post','/partner/products',seller,org).send({ ...input,variants:[{ ...input.variants[0],attributes:{ unknown:'test' } }] }).expect(422);
    await call('post','/partner/products',seller,org).send(input).expect(201);
    await call('get',`/products/${product}`).expect(404);
    await call('get',`/partner/products/${product}`,seller2,org2).expect(404);
    await call('post',`/partner/products/${product}/submit`,seller,org).send({ revision:1 }).expect(200);
    await call('post',`/admin/catalog/reviews/${product}/approve`,seller,org).send({ revision:1 }).expect(403);
    await call('post',`/admin/catalog/reviews/${product}/approve`,admin).send({ revision:1 }).expect(409);
    await call('post',`/admin/catalog/reviews/${product}/start-review`,admin).send({ revision:1 }).expect(200);
    await call('post',`/admin/catalog/reviews/${product}/approve`,admin).send({ revision:1 }).expect(200);
    await call('get',`/public/products/${product}`).expect(200);
    const res=await call('get',`/products/${product}`).expect(200);
    expect(res.body.data).toMatchObject({ id:product,brand:'Usha Janome',model_number:'ST-120' });
    expect(res.body.data.proposed_by_vendor_id).toBeUndefined();
  });

  it('rejects circular category relationships and holds draft media privately',async () => {
    const cat=(await call('post','/admin/categories',admin).send({ name:'Inner thread category',slug:'inner-thread-category',parentId:category }).expect(200)).body.data;
    await call('patch',`/admin/categories/${category}`,admin).send({ name:'Threads',slug:'threads',parentId:cat.id }).expect(409);
    await call('post',`/partner/products/${product}/media/uploads`,seller2,org2).set('Content-Type','image/png')
      .send(png).expect(404);
    await call('get',`/catalog/images/${randomUUID()}`).expect(404);
  });

  it('compares sellers and validates retail/wholesale price boundaries and isolation',async () => {
    await call('post','/partner/offers',seller,org).send({ ...offer(),tiers:[{ minimum:'1',priceMinor:'9000' }] }).expect(422);
    await call('post','/partner/offers',seller,org).send({ ...offer(),sellUnit:'meter' }).expect(422);
    const result=await call('post','/partner/offers',seller,org).send(offer()).expect(201);
    ({ id:offerId,skuId }=result.body.data);
    await call('post','/partner/offers',seller2,org2).send({ ...offer(),priceMinor:'9500' }).expect(201);
    const result2=await call('get',`/products/${product}/offers?variant=${red}`).expect(200);
    expect(result2.body.data.items.map((o:{ seller:string }) => o.seller)).toEqual(['Independent Sewing Supply','Needle & Spool Supply']);
    expect(result2.body.data.items[0].capacity).toBeUndefined();
    expect(result2.body.data.items[0].seller_sku).toBeUndefined();
    expect(result2.body.data.items.find((o:{ id:string }) => o.id===offerId)?.mrpMinor).toBeNull();
    await call('patch',`/admin/offers/${offerId}/mrp`,seller,org).send({ mrpMinor:'11000',verified:true }).expect(403);
    await call('patch',`/admin/offers/${offerId}/mrp`,admin).send({ mrpMinor:'11000',verified:true }).expect(200);
    const verified=await call('get',`/products/${product}/offers?variant=${red}`).expect(200);
    expect(verified.body.data.items.find((o:{ id:string }) => o.id===offerId)?.mrpMinor).toBe('11000');
    await call('patch',`/partner/offers/${offerId}`,seller2,org2).send(offer()).expect(404);
    const quote=await call('get',`/offers/${offerId}/quote?quantity=10`).expect(200);
    expect(quote.body.data).toMatchObject({ subtotalMinor:'90000',inventoryQuantity:'100',inStock:false });
  });

  it('records stock by location with retry-safe movements, transfer and low-stock thresholds',async () => {
    location=(await call('post','/partner/inventory/locations',seller,org).send({ name:'Central warehouse',kind:'warehouse' }).expect(201)).body.data.id;
    destination=(await call('post','/partner/inventory/locations',seller,org).send({ name:'Retail counter',kind:'store' }).expect(201)).body.data.id;
    const cmd={ skuId,locationId:location,quantity:'130',operation:'initial',reason:'Counted opening balance' };
    const key=randomUUID();
    const first=await call('post','/partner/inventory/adjustments',seller,org).set('Idempotency-Key',key).send(cmd).expect(200);
    const replay=await call('post','/partner/inventory/adjustments',seller,org).set('Idempotency-Key',key).send(cmd).expect(200);
    expect(replay.body.data).toEqual(first.body.data);
    await call('post','/partner/inventory/adjustments',seller,org).set('Idempotency-Key',key).send({ ...cmd,quantity:'140' }).expect(409);
    await call('post','/partner/inventory/transfers',seller,org).set('Idempotency-Key',randomUUID()).send({
      skuId,locationId:location,destinationId:destination,quantity:'20',reason:'Retail replenishment',
    }).expect(200);
    await call('post','/partner/inventory/adjustments',seller,org).set('Idempotency-Key',randomUUID()).send({
      ...cmd,quantity:'1',operation:'damaged',reason:'Damaged spool',
    }).expect(200);
    await call('post','/partner/inventory/adjustments',seller,org).set('Idempotency-Key',randomUUID()).send({
      ...cmd,quantity:'1',operation:'threshold',safetyStock:'2',
    }).expect(200);
    await call('post','/partner/inventory/adjustments',seller,org).set('Idempotency-Key',randomUUID()).send({
      ...cmd,quantity:'-111',operation:'adjustment',
    }).expect(409);
    const balances=await call('get','/partner/inventory',seller,org).expect(200);
    expect(balances.body.data.items).toEqual(expect.arrayContaining([expect.objectContaining({ physical:'110',damaged:'1',safety:'2',sellable:'107' }),
      expect.objectContaining({ physical:'20',sellable:'20' })]));
    expect((await call('get','/partner/inventory',seller2,org2).expect(200)).body.data.items).toHaveLength(0);
    expect((await call('get','/partner/inventory/movements',seller,org).expect(200)).body.data.items).toHaveLength(5);
    const quote=await call('get',`/offers/${offerId}/quote?quantity=10`).expect(200);
    expect(quote.body.data.inStock).toBe(true);
  });

  it('discovers products by model, typo and filter with stock-dependent ranking and stable cursors',async () => {
    for (const path of ['/search?q=silk+sewing+thread','/search?q=ST-120','/search?q=silkk','/search?q=Usha','/products?category=tailoring-materials']) {
      const search=await call('get',path).expect(200);
      expect(search.body.data.items[0]?.id,path).toBe(product);
    }
    const filter=encodeURIComponent(JSON.stringify({ attributes:{ color:['Scarlet'] },available:true,unit:'pack' }));
    expect((await call('get',`/search?category=threads&filters=${filter}`).expect(200)).body.data.items).toHaveLength(1);
    expect((await call('get','/search?q=zxxyyll_123').expect(200)).body.data.items).toHaveLength(0);
    const suggestions=await call('get','/search/suggestions?q=sil').expect(200);
    expect(suggestions.body.data.products).toContainEqual({ id:product,title:'Silk Sewing Thread' });
    const facets=await call('get','/search/filters?category=threads').expect(200);
    expect(facets.body.data.attributes).toContainEqual(expect.objectContaining({ code:'color',values:expect.arrayContaining([{ value:'Scarlet',count:1 }]) }));
    await ctx.db.query(`INSERT INTO public.products(category_id,title,slug,description,moderation_status)
      VALUES($1,'Other Sewing Thread','other-sewing-thread','Sewing thread','published')`,[category]);
    const first=await call('get','/products?sort=newest&limit=1').expect(200);
    const second=await call('get',`/products?sort=newest&limit=1&cursor=${first.body.data.nextCursor}`).expect(200);
    expect(second.body.data.items[0].id).not.toBe(first.body.data.items[0].id);
    await call('get',`/products?sort=price_asc&cursor=${first.body.data.nextCursor}`).expect(422);
  });

  it('persists saved products and history with per-account isolation',async () => {
    await call('get','/wishlist').expect(401);
    await call('post','/wishlist/merge',buyer).send({ productIds:[product,product] }).expect(200);
    await call('post','/wishlist/items',buyer).send({ productId:product }).expect(200);
    expect((await call('get','/wishlist',buyer).expect(200)).body.data.items).toHaveLength(1);
    expect((await call('get','/wishlist',seller2).expect(200)).body.data.items).toHaveLength(0);
    await call('post','/recently-viewed',buyer).send({ productId:product }).expect(200);
    expect((await call('get','/recently-viewed',buyer).expect(200)).body.data.items[0]?.id).toBe(product);
    await call('delete','/recently-viewed',buyer).expect(200);
    await call('delete',`/wishlist/items/${product}`,buyer).expect(200);
  });

  it('validates and applies bounded CSV jobs without committing preview writes',async () => {
    const headers='product_slug,variant_id,seller_sku,price_minor,selling_unit,pack_size,minimum,increment,dispatch_days,wholesale_only';
    const csv=`${headers}\n"silk-sewing-thread",${blue},BB-1,20000,piece,1,1,1,3,false`;
    const invalid=csv.replace(',piece,',',meter,');
    const preview=await call('post','/partner/catalog/imports/preview',seller,org).send({ csv }).expect(200);
    expect(preview.body.data.errors).toEqual([]);
    const badPreview=await call('post','/partner/catalog/imports/preview',seller,org).send({ csv:invalid }).expect(200);
    expect(badPreview.body.data.errors[0].row).toBe(2);
    let records=await ctx.db.query('SELECT id FROM public.vendor_offers WHERE variant_id=$1',[blue]);
    expect(records.rows).toHaveLength(0);
    const key=randomUUID();
    await call('post','/partner/catalog/imports',seller,org).set('Idempotency-Key',key).send({ csv }).expect(202);
    await ctx.db.query('SELECT public.market_run_import($1)',[key]);
    await ctx.db.query('SELECT public.market_run_import($1)',[key]);
    records=await ctx.db.query('SELECT id FROM public.vendor_offers WHERE variant_id=$1',[blue]);
    expect(records.rows).toHaveLength(1);
    expect((await call('get',`/partner/catalog/imports/${key}`,seller,org).expect(200)).body.data).toMatchObject({ state:'completed',result:{ created:1 } });
    await call('post','/partner/catalog/imports',seller,org).set('Idempotency-Key',key).send({ csv }).expect(202);
    await call('get',`/partner/catalog/imports/${key}`,seller2,org2).expect(404);
  });

  it('authorizes image publication, records defined storefront hours and omits distance without coordinates',async () => {
    const other=randomUUID();
    const path=`/partner/products/${other}/media/uploads`;
    await call('post','/partner/products',seller,org).send({ ...draft(),id:other,slug:'marketplace-image-fixture',
      title:'Image test spool',modelNumber:'PHOTO-001',variants:[{ title:'Standard',inventoryUnit:'piece',attributes:{ color:'Ivory' } }] }).expect(201);
    await call('post',path,seller,org).set('Content-Type','image/png').send(Buffer.from('incomplete file')).expect(422);
    const upload=await call('post',path+'?primary=true',seller,org).set('Content-Type','image/png').send(png).expect(201);
    const image=upload.body.data.id;
    await call('get',`/catalog/images/${image}`).expect(404);
    await call('post',`/partner/products/${other}/submit`,seller,org).send({ revision:1 }).expect(200);
    await call('post',`/admin/catalog/reviews/${other}/start-review`,admin).send({ revision:1 }).expect(200);
    await call('post',`/admin/catalog/reviews/${other}/approve`,admin).send({ revision:1 }).expect(409);
    await call('post',`/admin/catalog/products/${other}/media/${image}/approve`,admin).expect(200);
    await call('get',`/catalog/images/${image}`).expect(404);
    await call('post',`/admin/catalog/reviews/${other}/approve`,admin).send({ revision:1 }).expect(200);
    await call('get',`/catalog/images/${image}`).expect(302).expect('location','https://storage.example.test/signed-image');

    await ctx.db.query("UPDATE public.organizations SET org_type='local_store' WHERE id=$1",[org]);
    const store=await call('post','/admin/catalog/stores',admin).send({
      organizationId:org,name:'Test local store',category:'Machines',address:'Test Road',locality:'Lalbagh',city:'Bengaluru',
      state:'Karnataka',pin:'560001',latitude:12.96,longitude:77.59,active:true,locations:[destination],
      hours:[{ day:1,opens:'10:00',closes:'17:00' }],
    }).expect(200);
    const detail=await call('get',`/stores/${store.body.data.id}`).expect(200);
    expect(detail.body.data.hours[0]).toMatchObject({ opens_at:'10:00:00',closes_at:'17:00:00' });
    expect((await call('get','/stores?pin=560001').expect(200)).body.data.items[0].distanceKm).toBeNull();
    expect(Number((await call('get','/stores?lat=12.96&lng=77.59').expect(200)).body.data.items[0].distanceKm)).toBe(0);
    await call('get','/stores?lat=12.96').expect(422);
  });

});
