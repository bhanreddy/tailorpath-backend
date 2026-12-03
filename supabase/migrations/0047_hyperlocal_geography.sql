-- Keep approved first-party store coordinates separate from any temporary provider result.
ALTER TABLE public.local_stores
 ADD CONSTRAINT local_store_coordinate_pair CHECK (
   (latitude IS NULL AND longitude IS NULL) OR
   (latitude IS NOT NULL AND longitude IS NOT NULL AND latitude BETWEEN -90 AND 90 AND longitude BETWEEN -180 AND 180)
 ) NOT VALID;

CREATE INDEX local_stores_active_latitude ON public.local_stores(latitude)
 WHERE is_active AND verification_status='approved' AND longitude IS NOT NULL;
CREATE INDEX local_stores_active_city ON public.local_stores(lower(city),id)
 WHERE is_active AND verification_status='approved';
CREATE INDEX local_stores_active_pin ON public.local_stores(pin_code,id)
 WHERE is_active AND verification_status='approved';

CREATE FUNCTION public.geo_distance_meters(lat1 double precision, lng1 double precision,
 lat2 double precision, lng2 double precision)
RETURNS double precision LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE SET search_path=pg_catalog AS $$
 SELECT 12742017.6*asin(sqrt(least(1.0,power(sin(radians(lat2-lat1)/2),2)
    +cos(radians(lat1))*cos(radians(lat2))*power(sin(radians(lng2-lng1)/2),2))))
$$;

-- The portable path supports disposable PostgreSQL and installations without PostGIS.
CREATE FUNCTION public.geo_store_radius(lat double precision,lng double precision,radius_m integer)
RETURNS TABLE(id uuid,distance_m double precision)
LANGUAGE sql STABLE AS $$
 SELECT s.id,d.meters
 FROM public.local_stores s
 CROSS JOIN LATERAL (SELECT public.geo_distance_meters(lat,lng,s.latitude::double precision,s.longitude::double precision) AS meters) d
 WHERE lat BETWEEN -90 AND 90 AND lng BETWEEN -180 AND 180 AND radius_m BETWEEN 1000 AND 100000
   AND s.is_active AND s.verification_status='approved' AND s.longitude BETWEEN -180 AND 180
   AND s.latitude BETWEEN greatest(-90,lat-radius_m/111000.0) AND least(90,lat+radius_m/111000.0)
   AND d.meters<=radius_m
$$;

-- Use the extension's actual namespace, including installations where it was enabled before this migration.
CREATE SCHEMA IF NOT EXISTS extensions;
DO $migration$
DECLARE extension_schema text;
BEGIN
 IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name='postgis') THEN
   BEGIN
     CREATE EXTENSION IF NOT EXISTS postgis WITH SCHEMA extensions;
   EXCEPTION WHEN insufficient_privilege THEN
     RAISE NOTICE 'PostGIS is available but requires installation by the database operator';
   END;
 END IF;
 SELECT n.nspname INTO extension_schema FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace WHERE e.extname='postgis';
 IF extension_schema IS NULL THEN RETURN; END IF;
 EXECUTE format($sql$
   CREATE INDEX local_stores_active_geography ON public.local_stores USING gist
    ((%1$I.st_setsrid(%1$I.st_makepoint(longitude::double precision,latitude::double precision),4326)::%1$I.geography))
    WHERE is_active AND verification_status='approved' AND latitude BETWEEN -90 AND 90 AND longitude BETWEEN -180 AND 180
 $sql$,extension_schema);
 EXECUTE format($sql$
   CREATE OR REPLACE FUNCTION public.geo_store_radius(lat double precision,lng double precision,radius_m integer)
   RETURNS TABLE(id uuid,distance_m double precision)
   LANGUAGE sql STABLE AS $body$
     SELECT s.id,%1$I.st_distance(point.store_point,point.origin,false)
     FROM public.local_stores s
     CROSS JOIN LATERAL (SELECT
       %1$I.st_setsrid(%1$I.st_makepoint(s.longitude::double precision,s.latitude::double precision),4326)::%1$I.geography AS store_point,
       %1$I.st_setsrid(%1$I.st_makepoint(lng,lat),4326)::%1$I.geography AS origin) point
     WHERE lat BETWEEN -90 AND 90 AND lng BETWEEN -180 AND 180 AND radius_m BETWEEN 1000 AND 100000
       AND s.is_active AND s.verification_status='approved' AND s.latitude BETWEEN -90 AND 90 AND s.longitude BETWEEN -180 AND 180
       AND %1$I.st_dwithin(point.store_point,point.origin,radius_m,false)
   $body$
 $sql$,extension_schema);
 IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
   EXECUTE format('GRANT USAGE ON SCHEMA %I TO tailorpath_api',extension_schema);
 END IF;
END
$migration$;

REVOKE ALL ON FUNCTION public.geo_store_radius(double precision,double precision,integer) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
   GRANT EXECUTE ON FUNCTION public.geo_store_radius(double precision,double precision,integer) TO tailorpath_api;
 END IF;
END
$migration$;
