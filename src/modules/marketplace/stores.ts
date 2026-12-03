import type { Router } from 'express';
import { z } from 'zod';
import type { DatabaseClient } from '../../database/pool.js';
import { page, pageSchema, pagination, record, route } from '../identity/http.js';
import { storeInput,storesQuery } from './contracts.js';
import { marketMutation } from './repository.js';
import { workspace } from './workspaces.js';

const tag = 'Local storefronts';

export function mountPublicStores(router: Router, dbOverride?: DatabaseClient | null) {
  for (const path of ['/stores', '/stores/nearby']) {
    route(router, dbOverride, { method: 'get', path, title: 'Discover verified store branches', tag,
      guest: true, query: storesQuery, output: pageSchema }, ({ db, query, response }) => {
      response.set('Cache-Control', 'no-store');
      return page(db, `WITH radius AS MATERIALIZED (SELECT * FROM public.geo_store_radius($5,$6,$7)),
        core AS (
          SELECT s.id,s.name,s.locality,s.city,s.state,s."pinCode",s.photos,s.verified,l.category,
            CASE WHEN l.latitude BETWEEN -90 AND 90 AND l.longitude BETWEEN -180 AND 180 THEN l.latitude::float8 END AS latitude,
            CASE WHEN l.latitude BETWEEN -90 AND 90 AND l.longitude BETWEEN -180 AND 180 THEN l.longitude::float8 END AS longitude,
            round((r.distance_m/1000)::numeric,2) AS "distanceKm",r.distance_m,
            l.supports_click_and_collect AS pickup,l.supports_local_delivery AS delivery,
            public.geo_store_is_open(s.id,l.time_zone,now()) AS "isOpen"
          FROM public.market_stores s JOIN public.local_stores l ON l.id=s.id LEFT JOIN radius r ON r.id=s.id
          WHERE ($2::text IS NULL OR lower(s.locality)=lower($2))
            AND ($3::text IS NULL OR lower(s.city)=lower($3)) AND ($4::text IS NULL OR s."pinCode"=$4)
            AND ($5::float8 IS NULL OR r.id IS NOT NULL)
            AND ($8::text IS NULL OR lower(l.category)=lower($8))
            AND ($9::boolean IS NULL OR l.supports_click_and_collect=$9)
            AND ($10::boolean IS NULL OR l.supports_local_delivery=$10)
            AND (($11::uuid IS NULL AND $12::text IS NULL AND $13::boolean IS NULL) OR EXISTS (
              SELECT 1 FROM public.local_store_offers o JOIN public.market_products p ON p.id=o.product_id
              WHERE o.store_id=s.id AND ($11 IS NULL OR o.product_id=$11)
                AND ($12 IS NULL OR p.brand_slug=$12) AND ($13 IS NULL OR o.wholesale=$13)))
        ), candidates AS MATERIALIZED (
          SELECT * FROM core WHERE $14::boolean IS NULL OR "isOpen"=$14
        )
        SELECT id,name,locality,city,state,"pinCode",photos,verified,category,latitude,longitude,"distanceKm",pickup,delivery,"isOpen"
        FROM candidates c WHERE $1::uuid IS NULL OR (COALESCE(c.distance_m,100001),c.id)>
           (SELECT COALESCE(distance_m,100001),id FROM candidates WHERE id=$1)
        ORDER BY c.distance_m NULLS LAST,c.id LIMIT $15`, [query.cursor ?? null,query.locality ?? null,query.city ?? null,query.pin ?? null,
        query.lat ?? null,query.lng ?? null,query.radiusKm*1000,query.category ?? null,query.pickup ?? null,query.delivery ?? null,
        query.productId ?? null,query.brand ?? null,query.wholesale ?? null,query.open ?? null],query.limit);
    });
  }

  route(router, dbOverride, { method: 'get', path: '/stores/:id', title: 'Read store details and configured hours', guest: true, tag },
    ({ db, params }) => record(db,`SELECT s.id,s.name,s.description,s.locality,s.city,s.state,s."pinCode",s.address,s.photos,s.phone,s.email,s.verified,l.category,
      l.time_zone AS "timeZone",public.geo_store_is_open(s.id,l.time_zone,now()) AS "isOpen",
      l.supports_click_and_collect AS pickup,l.supports_local_delivery AS delivery,
      CASE WHEN l.latitude BETWEEN -90 AND 90 AND l.longitude BETWEEN -180 AND 180 THEN l.latitude::float8 END AS latitude,
      CASE WHEN l.latitude BETWEEN -90 AND 90 AND l.longitude BETWEEN -180 AND 180 THEN l.longitude::float8 END AS longitude,
      COALESCE((SELECT jsonb_agg(to_jsonb(h)-'store_id' ORDER BY h.day_of_week)
        FROM public.store_operating_hours h WHERE h.store_id=s.id),'[]') AS hours,
      COALESCE((SELECT jsonb_agg(to_jsonb(h)-'store_id' ORDER BY h.local_date)
        FROM (SELECT * FROM public.store_holiday_hours WHERE store_id=s.id
          AND local_date>=(now() AT TIME ZONE l.time_zone)::date ORDER BY local_date LIMIT 14) h),'[]') AS "holidayHours"
      FROM public.market_stores s JOIN public.local_stores l ON l.id=s.id WHERE s.id=$1`,[params.id]));

  route(router, dbOverride, { method: 'get', path:'/stores/:id/products', title:'Browse actual branch stock and prices',
    guest:true, tag, query:pagination,output:pageSchema },async ({db,params,query,response}) => {
    response.set('Cache-Control','no-store');
    await record(db,'SELECT id FROM public.market_stores WHERE id=$1',[params.id]);
    return page(db,`SELECT c.*,best.unit_price_minor::text AS "priceMinor",best.currency,true AS "inStock",best.wholesale
      FROM public.market_product_cards c JOIN LATERAL (
        SELECT o.unit_price_minor,o.currency,o.wholesale FROM public.local_store_offers o
        WHERE o.store_id=$1 AND o.product_id=c.id ORDER BY o.unit_price_minor,o.id LIMIT 1
      ) best ON true
      WHERE ($2::uuid IS NULL OR c.id>$2) ORDER BY c.id LIMIT $3`,[params.id,query.cursor ?? null],query.limit);
  });

  route(router,dbOverride,{method:'get',path:'/stores/:id/fulfillment-options',title:'Read configured branch fulfillment modes',
    guest:true,tag},({db,params,response}) => {
    response.set('Cache-Control','no-store');
    return record(db,`SELECT l.supports_click_and_collect AS pickup,l.supports_local_delivery AS delivery,
       public.geo_store_is_open(l.id,l.time_zone,now()) AS "isOpen"
       FROM public.market_stores s JOIN public.local_stores l ON l.id=s.id WHERE s.id=$1`,[params.id]);
  });
  route(router, dbOverride, { method:'get',path:'/stores/:id/availability',title:'Check branch inventory for a product',
    guest:true,tag,query:z.object({productId:z.uuid()}) },async ({db,params,query,response}) => {
    response.set('Cache-Control','no-store');
    return record(db,`SELECT EXISTS(SELECT 1 FROM public.local_store_offers o
      WHERE o.store_id=s.id AND o.product_id=$2) AS "inStock"
      FROM public.market_stores s WHERE s.id=$1`,[params.id,query.productId]);
  });
}

const editableHours=z.strictObject({
  timeZone:storeInput.shape.timeZone.unwrap(),hours:storeInput.shape.hours.removeDefault().optional(),
  holidayHours:storeInput.shape.holidayHours,
});
export function mountPartnerStores(router:Router,dbOverride?:DatabaseClient|null) {
  route(router,dbOverride,{method:'get',path:'/partner/stores',title:'List approved branches in the current seller workspace',
    tag,query:pagination,output:pageSchema},({db,auth,query}) => page(db,`
      SELECT s.id,s.store_name AS name,s.locality,s.city,s.time_zone AS "timeZone",s.is_active AS published,
       s.supports_click_and_collect AS pickup,s.supports_local_delivery AS delivery,
       COALESCE((SELECT jsonb_agg(jsonb_build_object('day',h.day_of_week,'opens',h.opens_at,'closes',h.closes_at,'closed',h.is_closed)
        ORDER BY h.day_of_week) FROM public.store_operating_hours h WHERE h.store_id=s.id),'[]') AS hours
      FROM public.local_stores s JOIN public.vendors v ON v.organization_id=s.organization_id
      WHERE s.organization_id=$2 AND v.id=public.market_vendor($1,$2,'marketplace.inventory') AND s.verification_status='approved'
       AND ($3::uuid IS NULL OR s.id>$3) ORDER BY s.id LIMIT $4`,
    [auth.userId,workspace(auth),query.cursor ?? null],query.limit));
  route(router,dbOverride,{method:'patch',path:'/partner/stores/:id/hours',title:'Update regular or holiday hours for your branch',
    tag,sensitive:true,body:editableHours},({db,auth,params,body,requestId}) => marketMutation(db,
    'SELECT public.market_partner_store_hours($1,$2,$3,$4,$5) AS data',[auth.userId,workspace(auth),params.id,body,requestId]));
}
