import { createHash } from 'node:crypto';
import { z } from 'zod';
import { ConflictError, ValidationError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { id, result, rows } from '../identity/http.js';
import { browse, filters } from './contracts.js';

export async function marketMutation(db: DatabaseClient, query: string, values: readonly unknown[]) {
  try {
    return await result(db, query, values);
  } catch (error) {
    const { code, message } = error as { code?: string; message: string };
    if (code === 'TP410') throw new ConflictError(message, 'IDEMPOTENCY_CONFLICT');
    if (code === 'TP411') throw new ConflictError(message, 'INSUFFICIENT_STOCK');
    if (code === '22023') throw new ValidationError([{ path: 'body', message }], message);
    if (code === '23503' || code === '23514') {
      throw new ValidationError([{ path: 'body', message: 'A value or referenced record is invalid.' }]);
    }
    throw error;
  }
}

const cursorSchema = z.object({ id, rank: z.string().regex(/^-?\d{1,24}(?:\.\d{1,12})?$/), scope: z.string() });
function readCursor(value: string | undefined, scope: string) {
  if (!value) return null;
  try {
    const decoded = cursorSchema.parse(JSON.parse(Buffer.from(value, 'base64url').toString('utf8')));
    if (decoded.scope === scope) return decoded;
  } catch {
    // Invalid cursors share a single response.
  }
  throw new ValidationError([{ path: 'cursor', message: 'Restart this list to get a fresh cursor.' }], 'Invalid pagination cursor.');
}

export function parseFilters(query: z.output<typeof browse>) {
  if (!query.filters) return {};
  try {
    return filters.parse(JSON.parse(query.filters));
  } catch {
    throw new ValidationError([{ path: 'filters', message: 'Provide valid marketplace filters.' }]);
  }
}

export const cardProjection = `c.*, best."priceMinor",best.currency,COALESCE(best."inStock",false) AS "inStock",
 COALESCE(best.wholesale,false) AS wholesale`;
export const bestOffer = `LEFT JOIN LATERAL (
 SELECT unit_price_minor::text AS "priceMinor",currency,in_stock AS "inStock",wholesale
 FROM public.market_offer_stock WHERE product_id=c.id ORDER BY in_stock DESC,unit_price_minor,estimated_dispatch_days,id LIMIT 1
) best ON true`;
export const browseSql = `WITH found AS MATERIALIZED (SELECT * FROM public.market_matching($1,$2,$3,$4)),
 requested AS (
    SELECT * FROM found WHERE ($5::numeric IS NULL OR (sort_key,id)<($5::numeric,$6::uuid))
    ORDER BY sort_key DESC,id DESC LIMIT $7
 )
 SELECT COALESCE(jsonb_agg(to_jsonb(d) ORDER BY d.rank::numeric DESC,d.id DESC),'[]') AS items,
   (SELECT count(*)::int FROM found) AS total
 FROM (
   SELECT c.*,r.price_minor::text AS "priceMinor",r.currency,r.in_stock AS "inStock",r.wholesale,r.sort_key::text AS rank
   FROM requested r JOIN public.market_product_cards c ON c.id=r.id
 ) d`;

export const newestSql = `WITH visible AS MATERIALIZED (
  SELECT p.id,extract(epoch FROM COALESCE(p.published_at,p.created_at))*1000000 AS sort_key
  FROM public.market_products p WHERE ($2::text IS NULL OR $2=ANY(p.path_slugs))
    AND ($3::jsonb->'brands' IS NULL OR $3::jsonb->'brands' ? p.brand_slug)
    AND $1::text='' AND $4::text='newest'
 ), requested AS (
  SELECT * FROM visible WHERE ($5::numeric IS NULL OR (sort_key,id)<($5::numeric,$6::uuid))
  ORDER BY sort_key DESC,id DESC LIMIT $7
 ) SELECT COALESCE(jsonb_agg(to_jsonb(d) ORDER BY d.rank::numeric DESC,d.id DESC),'[]') AS items,
  (SELECT count(*)::int FROM visible) AS total FROM (
   SELECT ${cardProjection},r.sort_key::text AS rank FROM requested r
   JOIN public.market_product_cards c ON c.id=r.id ${bestOffer}
 ) d`;

export async function browseProducts(db: DatabaseClient, query: z.output<typeof browse>) {
  const selection = parseFilters(query);
  const effectiveSort = !query.q && query.sort==='relevance' ? 'newest' : query.sort;
  const newest = !query.q && effectiveSort==='newest' && Object.keys(selection).every((filter) => filter==='brands');
  const values = [query.q, query.category ?? null, JSON.stringify(selection), effectiveSort];
  const scope = createHash('sha256').update(JSON.stringify(values)).digest('base64url').slice(0, 16);
  const cursor = readCursor(query.cursor, scope);
  const [page] = await rows<{ items: (Record<string, unknown> & { id: string; rank: string })[]; total: number }>(
    db, newest ? newestSql : browseSql, [...values, cursor?.rank ?? null, cursor?.id ?? null, query.limit + 1]
  );
  const raw = page?.items ?? [];
  const last = raw[query.limit - 1];
  const nextCursor = raw.length > query.limit && last
    ? Buffer.from(JSON.stringify({ id: last.id, rank: last.rank, scope })).toString('base64url') : null;
  return { items: raw.slice(0, query.limit).map(({ rank: _rank, ...card }) => card), total: page?.total ?? 0, nextCursor };
}

export async function browseFacets(db: DatabaseClient, query: z.output<typeof browse>) {
  const selection = parseFilters(query);
  return result(db, `WITH matched AS MATERIALIZED (SELECT id FROM public.market_matching($1,$2,$3,'relevance')),
    context AS (SELECT id FROM public.market_categories WHERE slug=$2),
    facet_values AS (
      SELECT av.code,av.value_text AS value,count(DISTINCT av.product_id)::int AS count
      FROM matched j JOIN public.market_attribute_values av ON av.product_id=j.id
      JOIN LATERAL public.market_category_attributes((SELECT id FROM context)) a ON a.code=av.code AND a.is_filterable
      GROUP BY av.code,av.value_text
    ), ranked_facets AS (
      SELECT *,row_number() OVER(PARTITION BY code ORDER BY count DESC,value) AS position FROM facet_values
    ) SELECT jsonb_build_object(
    'hasRatings',EXISTS(SELECT 1 FROM matched j JOIN public.market_verified_ratings r ON r.product_id=j.id),
    'brands',COALESCE((SELECT jsonb_agg(to_jsonb(b)) FROM (
       SELECT p.brand_slug AS slug,p.brand AS name,count(*)::int AS count FROM matched j JOIN public.market_products p ON p.id=j.id
       WHERE p.brand_slug IS NOT NULL GROUP BY p.brand_slug,p.brand ORDER BY count DESC,p.brand LIMIT 25) b),'[]'),
    'attributes',COALESCE((SELECT jsonb_agg(to_jsonb(a)||jsonb_build_object('values',COALESCE((
       SELECT jsonb_agg(jsonb_build_object('value',f.value,'count',f.count) ORDER BY f.position)
        FROM ranked_facets f WHERE f.code=a.code AND f.position<=24),'[]')))
       FROM public.market_category_attributes((SELECT id FROM context)) a WHERE a.is_filterable),'[]'),
    'sellers',COALESCE((SELECT jsonb_agg(to_jsonb(t)) FROM (
       SELECT DISTINCT o.vendor_id AS id,o.seller AS name FROM matched j JOIN public.market_offers o ON o.product_id=j.id
       ORDER BY o.seller,o.vendor_id LIMIT 24) t),'[]'),
    'units',COALESCE((SELECT jsonb_agg(DISTINCT o.sell_unit) FROM matched j JOIN public.market_offers o ON o.product_id=j.id),'[]')
  ) AS data`, [query.q, query.category ?? null, JSON.stringify(selection)]);
}
