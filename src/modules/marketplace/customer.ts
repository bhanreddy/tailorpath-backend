import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { id, page, pagination, result, route } from '../identity/http.js';
import { bestOffer, cardProjection } from './repository.js';

export function mountMarketplaceCustomer(router: Router, store?: DatabaseClient | null) {
  const tag = 'Marketplace customer';
  route(router, store, { method: 'get', path: '/wishlist', title: 'Read saved products and current prices', tag, query: pagination },
    ({ db, auth, query }) => page(db,`SELECT wi.product_id AS id,COALESCE(c.title,'Unavailable product') AS title,
      c.slug,c.brand,c.subtitle,c."categorySlug",c."imageId",c."publishedAt",best."priceMinor",best.currency,
      COALESCE(best."inStock",false) AS "inStock",COALESCE(best.wholesale,false) AS wholesale,(c.id IS NOT NULL) AS visible
      FROM public.wishlists w JOIN public.wishlist_items wi ON wi.wishlist_id=w.id
      LEFT JOIN public.market_product_cards c ON c.id=wi.product_id ${bestOffer}
      WHERE w.user_id=$1 AND ($2::uuid IS NULL OR wi.product_id>$2) ORDER BY wi.product_id LIMIT $3`,
    [auth.userId,query.cursor ?? null],query.limit));
  route(router, store, { method: 'post', path: '/wishlist/items', title: 'Save a product idempotently', tag, body: z.strictObject({ productId: id }) },
    ({ db, auth, body }) => result(db,'SELECT public.market_wishlist_add($1,$2) AS data',[auth.userId,[body.productId]]));
  route(router, store, { method: 'post', path: '/wishlist/merge', title: 'Merge guest wishlist into the signed-in account', tag,
    body: z.strictObject({ productIds: z.array(id).max(100) }) },
  ({ db, auth, body }) => result(db,'SELECT public.market_wishlist_add($1,$2) AS data',[auth.userId,body.productIds]));
  route(router, store, { method: 'delete', path: '/wishlist/items/:id', title: 'Remove a saved product', tag },
    async ({ db, auth, params }) => {
      await db.query(`DELETE FROM public.wishlist_items i USING public.wishlists w
        WHERE w.id=i.wishlist_id AND w.user_id=$1 AND i.product_id=$2`,[auth.userId,params.id]);
      return { removed: true };
    });
  route(router, store, { method: 'get', path: '/recently-viewed', title: 'Browse recent product views', tag, query: pagination },
    ({ db, auth, query }) => page(db,`SELECT ${cardProjection} FROM public.recently_viewed_products r
      JOIN public.market_product_cards c ON c.id=r.product_id ${bestOffer}
      WHERE r.user_id=$1 AND ($2::uuid IS NULL OR (r.viewed_at,r.product_id)<(
          SELECT viewed_at,product_id FROM public.recently_viewed_products WHERE user_id=$1 AND product_id=$2))
      ORDER BY r.viewed_at DESC,r.product_id DESC LIMIT $3`,[auth.userId,query.cursor ?? null],query.limit));
  route(router, store, { method: 'post', path: '/recently-viewed', title: 'Record a product view', tag, body: z.strictObject({ productId: id }) },
    ({ db, auth, body }) => result(db,'SELECT public.market_recent($1,$2) AS data',[auth.userId,body.productId]));
  route(router, store, { method: 'delete', path: '/recently-viewed', title: 'Clear browsing history', tag },
    async ({ db, auth }) => {
      await db.query('DELETE FROM public.recently_viewed_products WHERE user_id=$1',[auth.userId]);
      return { cleared: true };
    });
}
