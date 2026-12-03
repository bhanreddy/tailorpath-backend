import { Router } from 'express';
import { z } from 'zod';
import { env } from '../../config/env.js';
import { ServiceUnavailableError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import type { GeocodingAdapter } from '../../integrations/contracts.js';
import { MapboxGeocodingAdapter } from '../../integrations/mapbox.js';
import { id, record, route, rows } from '../identity/http.js';
import { coordinates, pinCode } from './contracts.js';

const term=z.string().trim().min(2).max(120);
const pinCoverage = z.strictObject({storeId:id,pin:pinCode});
const tag='Location';

export function createGeographyRouter(dbOverride?: DatabaseClient | null,
  adapter: GeocodingAdapter | null = env.MAPS_PROVIDER==='mapbox' && env.MAPBOX_SERVER_TOKEN
    ? new MapboxGeocodingAdapter(env.MAPBOX_SERVER_TOKEN) : null) {
  const router=Router();
  const provider=() => {
    if (!adapter) throw new ServiceUnavailableError('Address lookup is unavailable. Search the directory by city, locality or PIN.');
    return adapter;
  };

  route(router,dbOverride,{method:'get',path:'/locations/search',title:'Suggest localities from the public store directory',
    tag,guest:true,query:z.object({q:term})},async ({db,query,response}) => {
    response.set('Cache-Control','no-store');
    return {items:await rows(db,`
      SELECT DISTINCT locality,city,state,"pinCode" AS pin,'IN' AS country
      FROM public.market_stores
      WHERE starts_with(lower(locality),lower($1)) OR starts_with(lower(city),lower($1))
        OR starts_with("pinCode"::text,$1)
      ORDER BY city,locality,state,pin LIMIT 15`,[query.q])};
  });

  route(router,dbOverride,{method:'get',path:'/locations/capabilities',title:'Check location provider availability',tag,guest:true},
    () => ({directorySearch:true,addressLookup:adapter!==null,roadEstimates:adapter!==null,mapProvider:null}));
  route(router,dbOverride,{method:'post',path:'/locations/autocomplete',title:'Look up temporary address suggestions',
    tag,guest:true,sensitive:true,body:z.strictObject({query:term})},({body,response}) => {
    response.set('Cache-Control','no-store');
    return provider().autocomplete(body.query);
  });
  route(router,dbOverride,{method:'post',path:'/locations/geocode',title:'Find coordinates for a supplied address',
    tag,guest:true,sensitive:true,body:z.strictObject({address:term})},({body,response}) => {
    response.set('Cache-Control','no-store');
    return provider().geocode(body.address);
  });
  route(router,dbOverride,{method:'post',path:'/locations/reverse-geocode',title:'Find the area around supplied coordinates',
    tag,guest:true,sensitive:true,body:coordinates},({body,response}) => {
    response.set('Cache-Control','no-store');
    return provider().reverse(body);
  });
  route(router,dbOverride,{method:'post',path:'/locations/route',title:'Estimate distance and time by road',
    tag,guest:true,sensitive:true,body:z.strictObject({origin:coordinates,destination:coordinates})},async ({body,response}) => {
    response.set('Cache-Control','no-store');
    const configured=provider();
    return { provider:configured.providerName,route:await configured.roadRoute(body.origin,body.destination) };
  });
  route(router,dbOverride,{method:'post',path:'/locations/serviceability',title:'Check configured store delivery PIN coverage',
    tag,guest:true,sensitive:true,body:pinCoverage},({db,body,response}) => {
    response.set('Cache-Control','no-store');
    return record(db,`SELECT l.supports_click_and_collect AS pickup,
      l.supports_local_delivery AND EXISTS(SELECT 1 FROM public.store_service_areas coverage
        WHERE coverage.store_id=s.id AND coverage.pin_code=$2 AND coverage.local_delivery_active) AS "configuredDeliveryCoverage"
      FROM public.market_stores s JOIN public.local_stores l ON l.id=s.id WHERE s.id=$1`,[body.storeId,body.pin]);
  });

  return router;
}
