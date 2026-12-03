import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { id, page, pagination, record, route } from './http.js';

const item = z.object({ id, title: z.string(), detail: z.string().nullable(), url: z.string().nullable().optional() });
const list = z.object({ items: z.array(item), nextCursor: id.nullable() });
const filters = pagination.extend({ category: z.string().regex(/^[a-z0-9-]{1,80}$/).optional() });

export function mountGuestDiscovery(router: Router, db: DatabaseClient | null | undefined) {
  const tag = 'Guest discovery';
  route(router, db, { method: 'get', path: '/public/products', title: 'Browse approved public products', tag, guest: true, query: filters, output: list },
    ({ db, query }) => page(db, `SELECT p.id,p.title,p.subtitle AS detail FROM public.market_products p
      WHERE ($1::uuid IS NULL OR p.id>$1)
        AND ($2::text IS NULL OR $2=ANY(p.path_slugs)) ORDER BY p.id LIMIT $3`, [query.cursor ?? null, query.category ?? null], query.limit));
  route(router, db, { method: 'get', path: '/public/products/:id', title: 'View an approved public product', tag, guest: true, output: item },
    ({ db, params }) => record(db, `SELECT p.id,p.title,p.description AS detail FROM public.market_products p
      WHERE p.id=$1 `, [params.id]));
  route(router, db, { method: 'get', path: '/public/service-categories', title: 'Browse public service categories', tag, guest: true, query: pagination, output: list },
    ({ db, query }) => page(db, `SELECT id,name AS title,description AS detail FROM public.service_categories
      WHERE is_active AND ($1::uuid IS NULL OR id>$1) ORDER BY id LIMIT $2`, [query.cursor ?? null], query.limit));
  route(router, db, { method: 'get', path: '/public/stores', title: 'Discover active, approved public stores', tag, guest: true, query: pagination, output: list },
    ({ db, query }) => page(db, `SELECT s.id,s.store_name AS title,concat_ws(', ',s.address_line1,s.locality,s.city,s.state,s.pin_code) AS detail
      FROM public.local_stores s JOIN public.organizations o ON o.id=s.organization_id AND o.is_active AND o.verification_status='approved'
      WHERE s.is_active AND s.verification_status='approved' AND ($1::uuid IS NULL OR s.id>$1)
      ORDER BY s.id LIMIT $2`, [query.cursor ?? null], query.limit));
  route(router, db, { method: 'get', path: '/public/tutorials', title: 'Browse published tutorials ready for playback', tag, guest: true, query: pagination, output: list },
    ({ db, query }) => page(db, `SELECT v.id,v.title,v.caption AS detail,NULL::text AS url
     FROM public.videos v WHERE public.video_visible(v.id,NULL) AND ($1::uuid IS NULL OR v.id>$1)
     ORDER BY v.id LIMIT $2`, [query.cursor ?? null], query.limit));
}
