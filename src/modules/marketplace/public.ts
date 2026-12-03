import { mountPublicStores } from './stores.js';
import type { Router } from 'express';
import { z } from 'zod';
import { logger } from '../../core/logger.js';
import type { DatabaseClient } from '../../database/pool.js';
import { id, page, pageSchema, pagination, record, result, route } from '../identity/http.js';
import { browse, offerDisplay, productCard, productPage, quantity } from './contracts.js';
import { bestOffer, browseFacets, browseProducts, cardProjection, marketMutation, parseFilters } from './repository.js';

const privateSearch = (value:string) => value.includes('@') || /(?:\d[\s()+.-]*){7,}/.test(value);

export function mountMarketplacePublic(router: Router, store?: DatabaseClient | null) {
  const tag = 'Marketplace discovery';
  route(router, store, { method: 'get', path: '/catalog/home', title: 'Marketplace home', guest: true, tag, publicMaxAge:15 },
    async ({ db }) => {
      return result(db, `SELECT jsonb_build_object(
        'categories',COALESCE((SELECT jsonb_agg(to_jsonb(head)) FROM (SELECT id,slug,name,description,image_url,is_featured FROM public.market_categories WHERE parent_id IS NULL ORDER BY is_featured DESC,sort_order,id LIMIT 24) head),'[]'),
        'collections',COALESCE((SELECT jsonb_agg(to_jsonb(section)) FROM (
          SELECT p.id,COALESCE(s.title,p.title) AS title,p.description FROM public.product_collections p
          LEFT JOIN public.homepage_sections s ON s.collection_id=p.id AND s.active
          WHERE p.active AND p.vendor_id IS NULL AND (p.featured OR s.id IS NOT NULL)
          ORDER BY COALESCE(s.sort_order,p.sort_order),p.id LIMIT 12) section),'[]'),
        'banners',COALESCE((SELECT jsonb_agg(to_jsonb(b)) FROM (SELECT id,title,subtitle,image_url,deep_link
          FROM public.banners WHERE placement IN ('home_hero','shop_top') AND is_active
           AND (starts_at IS NULL OR starts_at<=now()) AND (ends_at IS NULL OR ends_at>now())
          ORDER BY sort_order,id LIMIT 8) b),'[]'),
        'products',COALESCE((SELECT jsonb_agg(to_jsonb(a)) FROM (SELECT ${cardProjection}
          FROM public.market_product_cards c ${bestOffer} ORDER BY c."publishedAt" DESC,c.id DESC LIMIT 8) a),'[]')
      ) AS data`);
    });
  route(router, store, { method: 'get', path: '/categories', title: 'List marketplace categories', guest: true, tag, query: pagination, output: pageSchema, publicMaxAge:60 },
    ({ db, query }) => page(db, `SELECT id,parent_id,slug,name,description,image_url,sort_order,is_featured,path_slugs
      FROM public.market_categories WHERE ($1::uuid IS NULL OR id>$1) ORDER BY id LIMIT $2`, [query.cursor ?? null], query.limit));
  route(router, store, { method: 'get', path: '/categories/:slug', title: 'Category, breadcrumb and attributes', slugParam: true, guest: true, tag, publicMaxAge:60 },
    ({ db, params }) => record(db, `SELECT c.id,c.slug,c.name,c.description,c.image_url,c.path_slugs,c.path_names,
        COALESCE((SELECT jsonb_agg(to_jsonb(k)) FROM (SELECT id,slug,name,image_url FROM public.market_categories
          WHERE parent_id=c.id ORDER BY sort_order,id LIMIT 60) k),'[]') AS children,
        COALESCE((SELECT jsonb_agg(a ORDER BY a.name) FROM public.market_category_attributes(c.id) a),'[]') AS attributes
      FROM public.market_categories c WHERE c.slug=$1`, [params.slug]));
  route(router, store, { method: 'get', path: '/brands', title: 'List active catalog brands', guest: true, tag, query: pagination, output: pageSchema, publicMaxAge:60 },
    ({ db, query }) => page(db, `SELECT id,slug,name,logo_url FROM public.brands WHERE is_active AND ($1::uuid IS NULL OR id>$1)
      ORDER BY id LIMIT $2`, [query.cursor ?? null], query.limit));

  for (const path of ['/products','/search'] as const) {
    route(router, store, { method: 'get', path, title: 'Find published marketplace products', guest: true, tag,
      query: browse, output: productPage },
    async ({ db, query }) => {
      const products = await browseProducts(db, query);
      if (path === '/search' && query.q && !query.cursor && !privateSearch(query.q)) {
        const selection = parseFilters(query);
        await db.query(`INSERT INTO public.search_events(query,result_count,filters)
          VALUES(public.market_normalize($1),$2,$3)`, [query.q, products.total, JSON.stringify({
          category: query.category ?? null, sort: query.sort, filterTypes: Object.keys(selection),
        })]).catch(() => logger.warn('Marketplace search event could not be recorded'));
      }
      return products;
    });
  }

  route(router, store, { method: 'get', path: '/search/suggestions', title: 'Suggest matching products, categories and brands',
    guest: true, tag, query: z.object({ q: z.string().trim().min(2).max(80) }) },
  ({ db, query }) => result(db, `WITH term AS (SELECT public.market_normalize($1) AS q) SELECT jsonb_build_object(
    'products',COALESCE((SELECT jsonb_agg(to_jsonb(product)) FROM (SELECT p.id,p.title FROM public.market_search_documents d
       JOIN public.market_products p ON p.id=d.product_id CROSS JOIN term
       WHERE q<>'' AND (d.name LIKE q||'%' OR d.model LIKE q||'%' OR (length(q)>=3 AND d.name %> q))
       ORDER BY (d.name=q) DESC,(d.name LIKE q||'%') DESC,similarity(d.name,q) DESC,p.id LIMIT 6) product),'[]'),
    'categories',COALESCE((SELECT jsonb_agg(to_jsonb(cat)) FROM (
       SELECT c.id,c.slug,c.name FROM public.market_categories c CROSS JOIN term
       WHERE q<>'' AND public.market_normalize(c.name) LIKE q||'%' ORDER BY c.sort_order,c.id LIMIT 5) cat),'[]'),
    'brands',COALESCE((SELECT jsonb_agg(to_jsonb(brand)) FROM (
      SELECT b.id,b.slug,b.name FROM public.brands b CROSS JOIN term WHERE is_active AND q<>''
       AND public.market_normalize(b.name) LIKE q||'%' ORDER BY b.name,b.id LIMIT 5) brand),'[]')
  ) AS data`, [query.q]));
  route(router, store, { method: 'get', path: '/search/filters', title: 'Get category-aware search facets and counts',
    guest: true, tag, query: browse }, ({ db, query }) => browseFacets(db, query));

  route(router, store, { method: 'post', path: '/search/selections', title: 'Record an anonymous product selection', guest: true, tag,
    body: z.strictObject({ productId: id, query: z.string().trim().min(1).max(120) }) },
  async ({ db, body }) => {
    if (privateSearch(body.query)) return { recorded:false };
    return record(db,'SELECT public.market_record_selection($1,$2) AS recorded',[body.query,body.productId]);
  });

  route(router, store, { method: 'get', path: '/products/:id', title: 'Read canonical product details', guest: true, tag },
    ({ db, params }) => record(db, `SELECT ${cardProjection},p.description,p.specifications,p.manufacturer,p.model_number,p.country_of_origin,
      p.warranty,p.care_instructions,p.compatibility,p.condition,p.hsn_code,p.gst_rate_bps,p.category_name,p.path_slugs,
      COALESCE((SELECT jsonb_agg(to_jsonb(a)) FROM (
       SELECT pa.code,pa.name,array_agg(av.value_text ORDER BY av.value_text) AS values
       FROM public.product_attribute_values av JOIN public.product_attributes pa ON pa.id=av.attribute_id
       WHERE av.product_id=p.id GROUP BY pa.code,pa.name ORDER BY pa.name) a),'[]') AS attributes,
      COALESCE((SELECT jsonb_agg(to_jsonb(m)) FROM (SELECT pm.id,pm.variant_id,pm.alt_text,pm.media_type
       FROM public.product_media pm LEFT JOIN public.product_variants v ON v.id=pm.variant_id
       WHERE pm.product_id=p.id AND pm.moderation_status='approved' AND pm.media_type='image' AND (pm.variant_id IS NULL OR v.is_active)
       ORDER BY pm.is_primary DESC,pm.sort_order,pm.id LIMIT 36) m),'[]') AS media
      FROM public.market_product_cards c JOIN public.market_products p ON p.id=c.id ${bestOffer} WHERE p.id=$1`, [params.id]));
  route(router, store, { method: 'get', path: '/products/:id/variants', title: 'List a published product’s variants',
    guest: true, tag, query: pagination, output: pageSchema },
  async ({ db, params, query }) => {
    await record(db,'SELECT id FROM public.market_products WHERE id=$1',[params.id]);
    return page(db,`SELECT v.id,v.title,v.inventory_unit,v.specifications,COALESCE(v.combination,v.option_values) AS attributes
      FROM public.product_variants v WHERE v.product_id=$1 AND v.is_active AND ($2::uuid IS NULL OR v.id>$2)
      ORDER BY v.id LIMIT $3`,[params.id,query.cursor ?? null],query.limit);
  });
  route(router, store, { method: 'get', path: '/products/:id/offers', title: 'Compare eligible sellers', guest: true, tag,
    query: pagination.extend({ variant: id.optional(), storeId:id.optional() }), output: z.object({ items: z.array(offerDisplay), nextCursor: id.nullable() }) },
  async ({ db, params, query }) => {
    await record(db,'SELECT id FROM public.market_products WHERE id=$1',[params.id]);
    return page(db,`WITH ranked AS (SELECT d.*, ROW_NUMBER() OVER (ORDER BY d."inStock" DESC,d."priceMinor"::bigint,d."dispatchDays",d.id) AS position
        FROM public.market_offer_display d WHERE d.product_id=$1 AND ($2::uuid IS NULL OR d.variant_id=$2)
           AND ($4::uuid IS NULL OR EXISTS(SELECT 1 FROM public.local_store_offers s
             JOIN public.market_stores m ON m.id=s.store_id WHERE s.id=d.id AND s.store_id=$4)))
      SELECT to_jsonb(r)-'position' AS data,r.id FROM ranked r
      WHERE ($3::uuid IS NULL OR r.position>(SELECT position FROM ranked WHERE id=$3))
      ORDER BY r.position LIMIT $5`,
    [params.id,query.variant ?? null,query.cursor ?? null,query.storeId ?? null],query.limit).then((r) => ({
      ...r, items: r.items.map((i) => (i as { id: string; data?: unknown }).data),
    }));
  });
  route(router, store, { method: 'get', path: '/offers/:id/quote', title: 'Calculate current server-side offer pricing', guest: true, tag,
    query: z.object({ quantity }) },
  ({ db, params, query, response }) => {
    response.set('Cache-Control','no-store');
    return marketMutation(db,'SELECT public.market_quote($1,$2) AS data',[params.id,query.quantity]);
  });

  route(router, store, { method: 'get', path: '/products/:id/related', title: 'Browse products from the same category or brand', guest: true, tag,
    output: z.object({ items: z.array(productCard) }) },
  ({ db, params }) => result(db,`SELECT jsonb_build_object('items',COALESCE((SELECT jsonb_agg(a) FROM (
    SELECT ${cardProjection} FROM public.market_product_cards c JOIN public.market_products p ON p.id=c.id ${bestOffer}
    WHERE c.id<>source.id AND (p.category_id=source.category_id OR p.brand_id=source.brand_id)
    ORDER BY (p.category_id=source.category_id) DESC,c."publishedAt" DESC,c.id LIMIT 8) a),'[]')) AS data
    FROM public.market_products source WHERE source.id=$1`,[params.id]));

  route(router, store, { method: 'get', path: '/collections', title: 'Browse active marketplace collections', guest: true, tag, query: pagination, output: pageSchema },
    ({ db, query }) => page(db, `SELECT c.id,c.slug,c.title,c.description,c.featured,v.display_name AS vendor
      FROM public.product_collections c LEFT JOIN public.vendors v ON v.id=c.vendor_id
      LEFT JOIN public.organizations o ON o.id=v.organization_id
      WHERE c.active AND ($1::uuid IS NULL OR c.id>$1)
      AND (v.id IS NULL OR (v.is_active AND v.verification_status='approved' AND o.is_active AND o.verification_status='approved'))
      ORDER BY c.id LIMIT $2`,[query.cursor ?? null],query.limit));
  route(router, store, { method: 'get', path: '/collections/:id', title: 'Read a public collection and its products', guest: true, tag, query: pagination },
    async ({ db, params, query }) => {
      const collection = await record(db,`SELECT c.id,c.title,c.description,c.vendor_id FROM public.product_collections c
        LEFT JOIN public.vendors v ON v.id=c.vendor_id LEFT JOIN public.organizations o ON o.id=v.organization_id
        WHERE c.id=$1 AND c.active AND (v.id IS NULL OR (v.is_active AND v.verification_status='approved'
          AND o.is_active AND o.verification_status='approved'))`,[params.id]);
      const { vendor_id: vendor,...header } = collection;
      return { ...header, ...await page(db,`SELECT ${cardProjection} FROM public.market_product_cards c
        JOIN public.collection_items ci ON ci.product_id=c.id AND ci.collection_id=$1 ${bestOffer}
        WHERE ($3::uuid IS NULL OR EXISTS(SELECT 1 FROM public.market_offers co WHERE co.product_id=c.id AND co.vendor_id=$3))
        AND ($2::uuid IS NULL OR (ci.sort_order,c.id)>(SELECT sort_order,product_id FROM public.collection_items WHERE collection_id=$1 AND product_id=$2))
        ORDER BY ci.sort_order,c.id LIMIT $4`,[params.id,query.cursor ?? null,vendor],query.limit) };
    });

  mountPublicStores(router, store);
}
