import { randomUUID } from 'node:crypto';
import type { Router } from 'express';
import { z } from 'zod';
import { ForbiddenError } from '../../core/errors.js';
import type { AuthContext } from '../../core/express.d.js';
import type { DatabaseClient } from '../../database/pool.js';
import { id, page, pagination, record, route } from '../identity/http.js';
import { adjustment, catalogStatus, listing, location, offerInput, productInput, reviewInput, transfer, vendorCollectionInput } from './contracts.js';
import { marketMutation } from './repository.js';

export function workspace(auth: AuthContext) {
  if (!auth.activeOrganizationId) throw new ForbiddenError('Choose an approved seller workspace.');
  return auth.activeOrganizationId;
}

export async function vendorId(db: DatabaseClient, auth: AuthContext, permission: string) {
  const { seller } = await record(db,'SELECT public.market_vendor($1,$2,$3) AS seller',[auth.userId,workspace(auth),permission]);
  return seller;
}

export const productWorkspaceSql = `SELECT p.id,p.slug,p.title,p.category_id,p.brand_id,p.moderation_status AS status,
 p.revision,p.published_at,p.description,p.subtitle,p.specifications,p.manufacturer,p.model_number,p.country_of_origin,
 p.warranty,p.care_instructions,p.compatibility,p.condition,p.hsn_code,p.gst_rate_bps,
 (SELECT snapshot FROM public.product_revisions WHERE product_id=p.id AND revision=p.revision) AS snapshot,
 COALESCE((SELECT jsonb_agg(to_jsonb(h)) FROM (SELECT previous_status,next_status,reason,created_at
   FROM public.catalog_review_history WHERE product_id=p.id ORDER BY created_at DESC,id DESC LIMIT 30) h),'[]') AS history,
 COALESCE((SELECT jsonb_agg(to_jsonb(m)) FROM (SELECT id,variant_id,alt_text,is_primary,sort_order,moderation_status
   FROM public.product_media WHERE product_id=p.id AND moderation_status<>'removed' ORDER BY sort_order,id LIMIT 36) m),'[]') AS media
 FROM public.products p`;
export const inventorySql = `SELECT i.id,i.sku_id,i.location_id,l.name AS location,s.code AS sku,p.title,
  v.inventory_unit AS unit,i.available_qty::text AS physical,i.reserved_qty::text AS reserved,i.damaged_qty::text AS damaged,
  i.safety_qty::text AS safety,i.sellable_qty::text AS sellable,i.low_stock_threshold::text AS threshold,
  i.sellable_qty<=i.low_stock_threshold AS low,i.version::text
 FROM public.inventories i JOIN public.inventory_locations l ON l.id=i.location_id
 JOIN public.vendor_skus s ON s.id=i.sku_id JOIN public.product_variants v ON v.id=s.variant_id
 JOIN public.products p ON p.id=v.product_id`;

export function mountMarketplaceVendor(router: Router, store?: DatabaseClient | null) {
  const tag = 'Marketplace seller';
  route(router, store, { method: 'get', path: '/partner/catalog/dashboard', title: 'Seller catalog and inventory status', tag },
    async ({ db, auth }) => record(db,`SELECT
      (SELECT count(*)::int FROM public.vendor_offers WHERE vendor_id=$1 AND status='active' AND moderation_status='eligible') AS active,
      (SELECT count(*)::int FROM public.products WHERE proposed_by_vendor_id=$1 AND moderation_status IN ('submitted','under_review','pending')) AS pending,
      (SELECT count(*)::int FROM public.products WHERE proposed_by_vendor_id=$1 AND moderation_status IN ('changes_requested','rejected')) AS corrections,
      (SELECT count(*)::int FROM public.inventories WHERE vendor_id=$1 AND sellable_qty<=low_stock_threshold) AS low,
      (SELECT count(*)::int FROM public.inventories WHERE vendor_id=$1 AND sellable_qty=0) AS out`,
    [await vendorId(db,auth,'marketplace.catalog')]));
  route(router, store, { method: 'get', path: '/partner/catalog', title: 'List seller proposals and review status', tag,
    query: listing.extend({ status: catalogStatus.optional() }) },
  async ({ db, auth, query }) => page(db,`SELECT id,title,slug,revision,moderation_status AS status FROM public.products
      WHERE proposed_by_vendor_id=$1 AND ($2::uuid IS NULL OR id>$2) AND ($3::text IS NULL OR moderation_status=$3)
       AND ($4::text IS NULL OR strpos(lower(title),lower($4))>0) AND deleted_at IS NULL ORDER BY id LIMIT $5`,
  [await vendorId(db,auth,'marketplace.catalog'),query.cursor ?? null,query.status ?? null,query.q ?? null],query.limit));
  route(router, store, { method: 'get', path: '/partner/products/:id', title: 'Read a seller’s proposal, revision and review history', tag },
    async ({ db, auth, params }) => record(db,`${productWorkspaceSql} WHERE p.id=$1 AND p.proposed_by_vendor_id=$2 AND p.deleted_at IS NULL`,
      [params.id,await vendorId(db,auth,'marketplace.catalog')]));
  route(router, store, { method: 'post', path: '/partner/products', title: 'Save a canonical product proposal draft', tag,
    body: productInput.omit({ revision:true, hsnCode:true, gstRateBps:true }), status: 201 },
  ({ db, auth, body, requestId }) => marketMutation(db,'SELECT public.market_save_product($1,$2,$3,$4,$5,$6) AS data',
    [auth.userId,workspace(auth),body.id ?? randomUUID(),JSON.stringify(body),null,requestId]));
  route(router, store, { method: 'patch', path: '/partner/products/:id', title: 'Update an editable seller proposal', tag,
    body: productInput.omit({ id:true, hsnCode:true, gstRateBps:true }).required({ revision:true }) },
  ({ db, auth, params, body, requestId }) => marketMutation(db,'SELECT public.market_save_product($1,$2,$3,$4,$5,$6) AS data',
    [auth.userId,workspace(auth),params.id,JSON.stringify(body),body.revision,requestId]));
  route(router, store, { method: 'post', path: '/partner/products/:id/submit', title: 'Submit a catalog revision for review', tag, body: reviewInput },
    ({ db, auth, params, body, requestId }) => marketMutation(db,'SELECT public.market_review($1,$2,$3,$4,$5,$6,$7) AS data',
      [auth.userId,workspace(auth),params.id,'submit',body.reason ?? null,body.revision,requestId]));

  route(router, store, { method: 'get', path: '/partner/offers', title: 'List seller offers with wholesale tiers', tag, query: listing },
    async ({ db, auth, query }) => page(db,`SELECT o.id,o.variant_id AS "variantId",o.sku_id AS "skuId",o.seller_sku AS sku,
      o.unit_price_minor::text AS "priceMinor",o.mrp_minor::text AS "mrpMinor",o.min_order_qty::text AS minimum,o.max_order_qty::text AS maximum,
      o.quantity_step::text AS increment,o.pack_size::text AS "packSize",o.sell_unit AS "sellUnit",o.is_wholesale AS "wholesaleOnly",
      o.fulfillment_method AS fulfillment,o.estimated_dispatch_days AS "dispatchDays",o.return_terms AS returns,o.warranty_terms AS warranty,
      o.status,o.moderation_status,p.id AS "productId",p.title,v.title AS variant,
      COALESCE((SELECT jsonb_agg(jsonb_build_object('minimum',t.min_qty::text,'priceMinor',t.unit_price_minor::text) ORDER BY t.min_qty)
       FROM public.price_tiers t WHERE t.offer_id=o.id),'[]') AS tiers
      FROM public.vendor_offers o JOIN public.product_variants v ON v.id=o.variant_id JOIN public.products p ON p.id=v.product_id
      WHERE o.vendor_id=$1 AND ($2::uuid IS NULL OR o.id>$2) AND ($3::text IS NULL OR
       strpos(lower(o.seller_sku),lower($3))>0 OR strpos(lower(p.title),lower($3))>0) ORDER BY o.id LIMIT $4`,
    [await vendorId(db,auth,'marketplace.offers'),query.cursor ?? null,query.q ?? null],query.limit));
  route(router, store, { method: 'post', path: '/partner/offers', title: 'Create a seller offer for a catalog variant', tag, body: offerInput, status: 201 },
    ({ db, auth, body, requestId }) => marketMutation(db,'SELECT public.market_offer($1,$2,$3,$4,$5) AS data',
      [auth.userId,workspace(auth),body.id ?? randomUUID(),JSON.stringify(body),requestId]));
  route(router, store, { method: 'patch', path: '/partner/offers/:id', title: 'Update offer pricing and fulfillment', tag, body: offerInput.omit({ id:true }) },
    async ({ db, auth, params, body, requestId }) => {
      await record(db,'SELECT id FROM public.vendor_offers WHERE id=$1 AND vendor_id=$2',[params.id,await vendorId(db,auth,'marketplace.offers')]);
      return marketMutation(db,'SELECT public.market_offer($1,$2,$3,$4,$5) AS data',
        [auth.userId,workspace(auth),params.id,JSON.stringify(body),requestId]);
    });

  route(router,store,{ method:'get',path:'/partner/collections',title:'List seller product collections',tag,query:pagination },
    async ({ db,auth,query }) => page(db,`SELECT c.*,ARRAY(SELECT product_id FROM public.collection_items
      WHERE collection_id=c.id ORDER BY sort_order,product_id) AS products FROM public.product_collections c
      WHERE c.vendor_id=$1 AND ($2::uuid IS NULL OR c.id>$2) ORDER BY c.id LIMIT $3`,
    [await vendorId(db,auth,'marketplace.offers'),query.cursor ?? null],query.limit));
  for (const method of ['post','patch'] as const) {
    route(router,store,{ method,path:method==='post' ? '/partner/collections' : '/partner/collections/:id',
      title:'Save a seller product collection',tag,body:vendorCollectionInput },
    ({ db,auth,params,body,requestId }) => marketMutation(db,'SELECT public.market_vendor_collection($1,$2,$3,$4,$5) AS data',
      [auth.userId,workspace(auth),params.id ?? null,JSON.stringify(body),requestId]));
  }
  route(router, store, { method: 'get', path: '/partner/inventory', title: 'List physical, reserved and sellable stock by location', tag,
    query: listing.extend({ location: id.optional(), low: z.enum(['true','false']).optional() }) },
  async ({ db, auth, query }) => page(db,`${inventorySql}
    WHERE i.vendor_id=$1 AND ($2::uuid IS NULL OR i.id>$2) AND ($3::uuid IS NULL OR i.location_id=$3)
     AND ($4::text IS NULL OR strpos(lower(s.code),lower($4))>0) AND ($5::boolean IS NULL OR (i.sellable_qty<=i.low_stock_threshold)=$5)
    ORDER BY i.id LIMIT $6`,[await vendorId(db,auth,'marketplace.inventory'),query.cursor ?? null,query.location ?? null,query.q ?? null,query.low ?? null],query.limit));
  route(router, store, { method: 'get', path: '/partner/inventory/skus', title: 'Find seller SKUs and their inventory units', tag, query: listing },
    async ({ db, auth, query }) => page(db,`SELECT s.id,s.code AS sku,v.inventory_unit AS unit,p.title,v.title AS variant
      FROM public.vendor_skus s JOIN public.product_variants v ON v.id=s.variant_id JOIN public.products p ON p.id=v.product_id
      WHERE s.vendor_id=$1 AND ($2::uuid IS NULL OR s.id>$2) AND ($3::text IS NULL OR strpos(lower(s.code),lower($3))>0)
      ORDER BY s.id LIMIT $4`,[await vendorId(db,auth,'marketplace.inventory'),query.cursor ?? null,query.q ?? null],query.limit));
  route(router, store, { method: 'get', path: '/partner/inventory/locations', title: 'List seller warehouses and stores', tag, query: pagination },
    async ({ db, auth, query }) => page(db,`SELECT id,name,kind,is_active FROM public.inventory_locations
      WHERE vendor_id=$1 AND ($2::uuid IS NULL OR id>$2) ORDER BY id LIMIT $3`,
    [await vendorId(db,auth,'marketplace.inventory'),query.cursor ?? null],query.limit));
  route(router, store, { method: 'post', path: '/partner/inventory/locations', title: 'Create a seller inventory location', tag, body: location, status: 201 },
    ({ db, auth, body, requestId }) => marketMutation(db,`WITH created AS (
      INSERT INTO public.inventory_locations(vendor_id,name,kind)
      VALUES(public.market_vendor($1,$2,'marketplace.inventory'),$3,$4) RETURNING *
    ) SELECT to_jsonb(created) AS data,public.identity_audit($1,'marketplace.location.created','inventory_location',id,$5) FROM created`,
    [auth.userId,workspace(auth),body.name,body.kind,requestId]));
  route(router, store, { method: 'post', path: '/partner/inventory/adjustments', title: 'Record an idempotent stock adjustment', tag, body: adjustment,idempotency:true },
    ({ db, auth, request, body, requestId }) => marketMutation(db,'SELECT public.market_move_stock($1,$2,$3,$4,$5) AS data',
      [auth.userId,workspace(auth),id.parse(request.header('Idempotency-Key')),JSON.stringify(body),requestId]));
  route(router, store, { method: 'post', path: '/partner/inventory/transfers', title: 'Transfer stock atomically between locations', tag, body: transfer,idempotency:true },
    ({ db, auth, request, body, requestId }) => marketMutation(db,'SELECT public.market_move_stock($1,$2,$3,$4,$5) AS data',
      [auth.userId,workspace(auth),id.parse(request.header('Idempotency-Key')),JSON.stringify({ ...body,operation:'transfer' }),requestId]));
  route(router, store, { method: 'get', path: '/partner/inventory/sync', title: 'Synchronize changed seller stock balances', tag,
    query: pagination.extend({ since:z.iso.datetime({ offset:true }) }) },
    async ({ db,auth,query }) => page(db,`SELECT scope.*,i.updated_at::text AS changed_at FROM public.inventories i
      JOIN (${inventorySql} WHERE i.vendor_id=$1) scope ON scope.id=i.id
      WHERE i.vendor_id=$1 AND i.updated_at>=$2::timestamptz
        AND ($3::uuid IS NULL OR (i.updated_at,i.id)>(SELECT updated_at,id FROM public.inventories WHERE vendor_id=$1 AND id=$3))
      ORDER BY i.updated_at,i.id LIMIT $4`,[await vendorId(db,auth,'marketplace.inventory'),query.since,query.cursor ?? null],query.limit));
  route(router, store, { method: 'get', path: '/partner/inventory/movements', title: 'Read stock movements and resulting balances', tag,
    query: pagination.extend({ inventory: id.optional() }) },
  async ({ db, auth, query }) => page(db,`SELECT m.id,m.movement_type,m.delta_qty::text,m.notes,m.balance_after,m.created_at,i.location_id,i.sku_id
      FROM public.inventory_movements m JOIN public.inventories i ON i.id=m.inventory_id
      WHERE i.vendor_id=$1 AND ($2::uuid IS NULL OR (m.created_at,m.id)<(
       SELECT h.created_at,h.id FROM public.inventory_movements h JOIN public.inventories j ON j.id=h.inventory_id WHERE h.id=$2 AND j.vendor_id=$1))
      AND ($3::uuid IS NULL OR i.id=$3) ORDER BY m.created_at DESC,m.id DESC LIMIT $4`,
  [await vendorId(db,auth,'marketplace.inventory'),query.cursor ?? null,query.inventory ?? null],query.limit));
}
