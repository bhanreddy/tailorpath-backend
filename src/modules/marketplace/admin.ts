import { randomUUID } from 'node:crypto';
import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { id, page, pagination, record, route } from '../identity/http.js';
import { attributeInput, bannerInput, brandInput, catalogStatus, categoryInput, collectionInput, listing, minor, productInput, reviewInput,
  sectionInput, storeInput, synonymInput } from './contracts.js';
import { marketMutation } from './repository.js';
import { inventorySql, productWorkspaceSql } from './workspaces.js';

export function mountMarketplaceAdmin(router: Router, store?: DatabaseClient | null) {
  const tag = 'Marketplace administration';
  const permission = 'marketplace.manage';
  route(router, store, { method: 'get', path: '/admin/catalog/reviews', title: 'List marketplace review queue', tag, permission,
    query: listing.extend({ status: catalogStatus.optional() }) },
  ({ db, query }) => page(db,`SELECT p.id,p.title,p.revision,p.moderation_status AS status,c.name AS category,v.display_name AS proposed_by
     FROM public.products p JOIN public.categories c ON c.id=p.category_id
     LEFT JOIN public.vendors v ON v.id=p.proposed_by_vendor_id
     WHERE p.deleted_at IS NULL AND ($1::uuid IS NULL OR p.id>$1)
       AND (CASE WHEN $2::text IS NULL THEN moderation_status IN ('pending','submitted','under_review') ELSE moderation_status=$2 END)
       AND ($3::text IS NULL OR strpos(lower(p.title),lower($3))>0) ORDER BY p.id LIMIT $4`,
  [query.cursor ?? null,query.status ?? null,query.q ?? null],query.limit));
  route(router, store, { method: 'get', path: '/admin/catalog/products/:id', title: 'Inspect a product revision and media', tag, permission },
    ({ db, params }) => record(db,`${productWorkspaceSql} WHERE p.id=$1`,[params.id]));
  route(router, store, { method: 'get', path: '/admin/catalog/reviews/:id/matches', title: 'Find candidate duplicate canonical products', tag, permission,
    query: pagination },
  ({ db, params, query }) => page(db,`SELECT candidate.id,candidate.title,candidate.brand,candidate.model_number,candidate.category_name
      FROM public.products source JOIN public.market_products candidate ON candidate.id<>source.id
      AND (candidate.title % source.title OR
        (source.model_number IS NOT NULL AND lower(source.model_number)=lower(candidate.model_number)))
      WHERE source.id=$1 AND ($2::uuid IS NULL OR candidate.id>$2) ORDER BY candidate.id LIMIT $3`,
  [params.id,query.cursor ?? null],query.limit));
  route(router, store, { method: 'post', path: '/admin/catalog/products', title: 'Create an administrative canonical draft', tag, permission,
    body: productInput.omit({ revision:true }), status: 201 },
  ({ db, auth, body, requestId }) => marketMutation(db,'SELECT public.market_save_product($1,NULL,$2,$3,NULL,$4) AS data',
    [auth.userId,body.id ?? randomUUID(),JSON.stringify(body),requestId]));
  route(router, store, { method: 'patch', path: '/admin/catalog/products/:id', title: 'Revise an unpublished canonical product', tag, permission,
    body: productInput.omit({ id:true }).required({ revision:true }) },
  ({ db, auth, params, body, requestId }) => marketMutation(db,'SELECT public.market_save_product($1,NULL,$2,$3,$4,$5) AS data',
    [auth.userId,params.id,JSON.stringify(body),body.revision,requestId]));
  for (const action of ['submit','start-review','approve','reject','request-changes','unpublish','archive']) {
    route(router, store, { method: 'post', path: `/admin/catalog/reviews/:id/${action}`, title: `Catalog decision: ${action}`, tag, permission,
      body: reviewInput, sensitive: true },
    ({ db, auth, params, body, requestId }) => marketMutation(db,'SELECT public.market_review($1,NULL,$2,$3,$4,$5,$6) AS data',
      [auth.userId,params.id,action,body.reason ?? null,body.revision,requestId]));
  }

  const managed = [
    { path: 'categories', kind: 'category', input: categoryInput, select: 'SELECT * FROM public.categories' },
    { path: 'brands', kind: 'brand', input: brandInput, select: 'SELECT * FROM public.brands' },
    { path: 'collections', kind: 'collection', input: collectionInput, select: `SELECT c.*,
       ARRAY(SELECT product_id FROM public.collection_items WHERE collection_id=c.id ORDER BY sort_order,product_id) AS products
       FROM public.product_collections c WHERE vendor_id IS NULL` },
    { path: 'banners', kind: 'banner', input: bannerInput, select: "SELECT * FROM public.banners WHERE placement IN ('home_hero','shop_top')" },
  ] as const;
  for (const item of managed) {
    route(router, store, { method: 'get', path: `/admin/${item.path}`, title: `List ${item.path} for administration`, tag, permission, query: pagination },
      ({ db, query }) => page(db,`SELECT * FROM (${item.select}) entries WHERE ($1::uuid IS NULL OR id>$1) ORDER BY id LIMIT $2`,
        [query.cursor ?? null],query.limit));
    for (const method of ['post','patch'] as const) {
      route(router, store, { method, path: `/admin/${item.path}${method==='patch' ? '/:id' : ''}`,
        title: `Save marketplace ${item.kind}`, tag, permission, body: item.input },
      ({ db, auth, params, body, requestId }) => marketMutation(db,'SELECT public.market_admin_save($1,$2,$3,$4,$5) AS data',
        [auth.userId,item.kind,params.id ?? null,JSON.stringify(body),requestId]));
    }
  }
  route(router, store, { method: 'get', path: '/admin/attributes', title: 'List category attribute assignments', tag, permission, query: pagination },
    ({ db, query }) => page(db,`SELECT a.id,a.code,a.name,a.data_type,a.is_searchable,a.is_filterable,
      COALESCE((SELECT jsonb_agg(to_jsonb(ca)) FROM public.category_attributes ca WHERE ca.attribute_id=a.id),'[]') AS assignments,
      COALESCE((SELECT jsonb_agg(to_jsonb(ao)-'attribute_id') FROM public.attribute_options ao WHERE ao.attribute_id=a.id),'[]') AS options
      FROM public.product_attributes a WHERE ($1::uuid IS NULL OR a.id>$1) ORDER BY a.id LIMIT $2`,[query.cursor ?? null],query.limit));
  route(router, store, { method: 'get', path: '/admin/homepage', title: 'List homepage collection sections', tag, permission, query: pagination },
    ({ db, query }) => page(db,'SELECT * FROM public.homepage_sections WHERE ($1::uuid IS NULL OR id>$1) ORDER BY id LIMIT $2',
      [query.cursor ?? null],query.limit));
  route(router, store, { method: 'get', path: '/admin/search-synonyms', title: 'List curated search synonyms', tag, permission,
    query: z.object({ after: z.string().max(80).optional() }) },
  async ({ db, query }) => ({ items: (await db.query('SELECT term,replacement FROM public.search_synonyms WHERE ($1::text IS NULL OR term>$1) ORDER BY term LIMIT 50',
    [query.after ?? null])).rows }));
  for (const item of [
    { method: 'post', path: 'attributes', kind:'attribute', input:attributeInput },
    { method: 'patch', path: 'homepage', kind:'homepage', input:sectionInput },
    { method: 'post', path: 'search-synonyms', kind:'synonym', input:synonymInput },
    { method: 'patch', path: 'offers/:id', kind:'offer', input:z.strictObject({ status:z.enum(['eligible','suspended']) }) },
    { method: 'patch', path: 'offers/:id/mrp', kind:'offer_mrp', input:z.strictObject({ mrpMinor:minor,verified:z.boolean() }) },
  ] as const) {
    route(router, store, { method:item.method, path:`/admin/${item.path}`, title:`Save ${item.kind}`, tag, permission, body:item.input },
      ({ db, auth, params, body, requestId }) => marketMutation(db,'SELECT public.market_admin_save($1,$2,$3,$4,$5) AS data',
        [auth.userId,item.kind,params.id ?? null,JSON.stringify(body),requestId]));
  }
  route(router, store, { method:'get', path:'/admin/catalog/stores', title:'List local storefronts and verified organization links',
    tag, permission,query:pagination },({ db,query }) => page(db,`SELECT s.*,COALESCE((SELECT jsonb_agg(to_jsonb(h)-'store_id' ORDER BY h.day_of_week)
       FROM public.store_operating_hours h WHERE h.store_id=s.id),'[]') AS hours,
       ARRAY(SELECT l.location_id FROM public.store_inventory_locations l WHERE l.store_id=s.id) AS locations
       FROM public.local_stores s WHERE ($1::uuid IS NULL OR s.id>$1) ORDER BY s.id LIMIT $2`,
    [query.cursor ?? null],query.limit));
  route(router, store, { method:'get', path:'/admin/catalog/store-organizations', title:'List approved local-store workspaces', tag, permission,query:pagination },
    ({ db,query }) => page(db,`SELECT id,trade_name AS name FROM public.organizations WHERE is_active AND verification_status='approved'
      AND org_type='local_store' AND ($1::uuid IS NULL OR id>$1) ORDER BY id LIMIT $2`,[query.cursor ?? null],query.limit));
  route(router, store, { method:'get', path:'/admin/catalog/store-locations', title:'List store inventory locations for an approved workspace',
    tag, permission,query:pagination.extend({ organizationId:id }) },
    ({ db,query }) => page(db,`SELECT l.id,l.name FROM public.inventory_locations l JOIN public.vendors v ON v.id=l.vendor_id
      WHERE v.organization_id=$1 AND l.kind='store' AND l.is_active AND ($2::uuid IS NULL OR l.id>$2) ORDER BY l.id LIMIT $3`,
    [query.organizationId,query.cursor ?? null],query.limit));
  for (const method of ['post','patch'] as const) {
    route(router,store,{ method,path:method==='post' ? '/admin/catalog/stores' : '/admin/catalog/stores/:id',
      title:'Save approved local storefront and hours',tag,permission,body:storeInput },
    ({ db,auth,params,body,requestId }) => marketMutation(db,'SELECT public.market_store_save($1,$2,$3,$4) AS data',
      [auth.userId,params.id ?? null,JSON.stringify(body),requestId]));
  }
  route(router, store, { method:'get', path:'/admin/catalog/offers', title:'List seller offers for moderation', tag, permission, query: listing },
    ({ db, query }) => page(db,`SELECT o.id,v.display_name AS seller,p.title,o.unit_price_minor::text AS "priceMinor",o.status,o.moderation_status,
      o.mrp_minor::text AS "mrpMinor",o.mrp_verified_at IS NOT NULL AS "mrpVerified"
      FROM public.vendor_offers o JOIN public.vendors v ON v.id=o.vendor_id JOIN public.product_variants pv ON pv.id=o.variant_id
      JOIN public.products p ON p.id=pv.product_id WHERE ($1::uuid IS NULL OR o.id>$1) AND
       ($2::text IS NULL OR strpos(lower(p.title||' '||v.display_name),lower($2))>0) ORDER BY o.id LIMIT $3`,
    [query.cursor ?? null,query.q ?? null],query.limit));
  route(router, store, { method:'get', path:'/admin/catalog/inventory', title:'Read inventory balances across approved workspaces', tag, permission, query:listing },
    ({ db, query }) => page(db,`${inventorySql} WHERE ($1::uuid IS NULL OR i.id>$1)
      AND ($2::text IS NULL OR strpos(lower(s.code||' '||p.title),lower($2))>0) ORDER BY i.id LIMIT $3`,
    [query.cursor ?? null,query.q ?? null],query.limit));
  route(router, store, { method:'get', path:'/admin/catalog/audit', title:'Read marketplace audit history', tag, permission, query:pagination },
    ({ db, query }) => page(db,`SELECT a.id,a.action,a.entity_type,a.entity_id,a.created_at,a.request_id FROM public.audit_logs a
     WHERE a.action LIKE 'marketplace.%' AND ($1::uuid IS NULL OR (a.created_at,a.id)<(
       SELECT created_at,id FROM public.audit_logs WHERE id=$1 AND action LIKE 'marketplace.%'))
     ORDER BY a.created_at DESC,a.id DESC LIMIT $2`,[query.cursor ?? null],query.limit));
}
