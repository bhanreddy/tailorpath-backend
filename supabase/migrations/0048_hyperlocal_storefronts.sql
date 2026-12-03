-- Organizations share verification, vendor accounts and stock movements across physical branches.
ALTER TABLE public.local_stores DROP CONSTRAINT local_stores_organization_id_key;
CREATE INDEX local_stores_org_branch ON public.local_stores(organization_id,id);
ALTER TABLE public.local_stores ADD COLUMN time_zone text NOT NULL DEFAULT 'Asia/Kolkata';

CREATE TABLE public.store_holiday_hours (
 store_id uuid NOT NULL REFERENCES public.local_stores(id) ON DELETE CASCADE,
 local_date date NOT NULL, opens_at time, closes_at time, is_closed boolean NOT NULL,
 PRIMARY KEY(store_id,local_date),
 CHECK ((is_closed AND opens_at IS NULL AND closes_at IS NULL)
     OR (NOT is_closed AND opens_at IS NOT NULL AND closes_at IS NOT NULL AND opens_at<>closes_at))
);
ALTER TABLE public.store_holiday_hours ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.store_holiday_hours,public.store_service_areas FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.geo_store_is_open(p_store uuid,p_time_zone text,p_now timestamptz)
RETURNS boolean LANGUAGE sql STABLE STRICT SET search_path=pg_catalog,public AS $$
 WITH local_clock AS (SELECT p_now AT TIME ZONE p_time_zone AS t),
 dates AS (
   SELECT current_day,t::date-current_day AS date,t::time AS local_time
   FROM local_clock CROSS JOIN (VALUES (0),(1)) n(current_day)
 ), slots AS (
   SELECT d.current_day,d.local_time,h.local_date IS NOT NULL AS holiday,
     COALESCE(h.is_closed,w.is_closed) AS closed,
     CASE WHEN h.local_date IS NOT NULL THEN h.opens_at ELSE w.opens_at END AS opens,
     CASE WHEN h.local_date IS NOT NULL THEN h.closes_at ELSE w.closes_at END AS closes
   FROM dates d LEFT JOIN public.store_holiday_hours h ON h.store_id=p_store AND h.local_date=d.date
   LEFT JOIN public.store_operating_hours w ON w.store_id=p_store AND w.day_of_week=extract(dow FROM d.date)
 )
 SELECT CASE
  WHEN NOT EXISTS(SELECT 1 FROM public.store_operating_hours WHERE store_id=p_store)
    AND NOT EXISTS(SELECT 1 FROM slots WHERE holiday) THEN NULL
  ELSE EXISTS(SELECT 1 FROM slots s WHERE NOT s.closed AND (
    (s.current_day=0 AND s.local_time>=s.opens AND (s.closes<s.opens OR s.local_time<s.closes))
    OR (s.current_day=1 AND s.closes<s.opens AND s.local_time<s.closes
        AND NOT EXISTS(SELECT 1 FROM slots today WHERE today.current_day=0 AND today.holiday))))
 END
$$;

-- This projection always sources offers from the branch's active mapped balances.
CREATE VIEW public.local_store_offers AS
 SELECT DISTINCT sl.store_id, o.id, o.product_id, o.variant_id,o.unit_price_minor,o.currency,o.wholesale
 FROM public.store_inventory_locations sl
 JOIN public.local_stores s ON s.id=sl.store_id AND s.is_active AND s.verification_status='approved'
 JOIN public.inventory_locations l ON l.id=sl.location_id AND l.kind='store' AND l.is_active
 JOIN public.inventories i ON i.location_id=l.id AND i.vendor_id=l.vendor_id AND i.sellable_qty>0
 JOIN public.vendor_offers vo ON vo.sku_id=i.sku_id AND vo.vendor_id=l.vendor_id
 JOIN public.vendors v ON v.id=vo.vendor_id AND v.organization_id=s.organization_id
 JOIN public.market_offers o ON o.id=vo.id AND o.fulfillment_method IN ('both','pickup')
 WHERE i.sellable_qty>=o.min_order_qty*o.inventory_per_unit;
REVOKE ALL ON public.local_store_offers FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.geo_store_is_open(uuid,text,timestamptz) FROM PUBLIC,anon,authenticated;

DO $migration$
BEGIN
 IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
   GRANT SELECT ON public.local_store_offers TO tailorpath_api;
   CREATE POLICY local_holiday_api_read ON public.store_holiday_hours FOR SELECT TO tailorpath_api USING (true);
   GRANT SELECT ON public.store_holiday_hours TO tailorpath_api;
   GRANT SELECT ON public.store_service_areas TO tailorpath_api;
   GRANT EXECUTE ON FUNCTION public.geo_store_is_open(uuid,text,timestamptz) TO tailorpath_api;
 END IF;
END
$migration$;

CREATE OR REPLACE FUNCTION public.market_store_save(p_actor uuid,p_id uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE org_id uuid:=(p->>'organizationId')::uuid; saved_store uuid; store jsonb;
 store_timezone text:=COALESCE(p->>'timeZone','Asia/Kolkata');
BEGIN
 IF NOT public.identity_has_permission(p_actor,'marketplace.manage') THEN RAISE insufficient_privilege; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.organizations o WHERE o.id=org_id AND o.org_type='local_store'
       AND o.verification_status='approved' AND o.is_active) THEN
   RAISE EXCEPTION 'Select an approved local-store organization' USING ERRCODE='22023';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_timezone_names WHERE name=store_timezone) THEN
   RAISE EXCEPTION 'Choose a valid store timezone' USING ERRCODE='22023';
 END IF;
 IF p_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.local_stores WHERE id=p_id AND organization_id=org_id) THEN RETURN NULL; END IF;
 INSERT INTO public.local_stores(id,organization_id,store_name,description,category,address_line1,locality,city,state,pin_code,
    latitude,longitude,photo_urls,verification_status,is_active,supports_click_and_collect,supports_local_delivery,time_zone)
 VALUES(COALESCE(p_id,gen_random_uuid()),org_id,p->>'name',p->>'description',p->>'category',p->>'address',
  p->>'locality',p->>'city',p->>'state',p->>'pin',(p->>'latitude')::numeric,(p->>'longitude')::numeric,
  ARRAY(SELECT jsonb_array_elements_text(p->'photos')),'approved',(p->>'active')::boolean,COALESCE((p->>'pickup')::boolean,false),false,store_timezone)
 ON CONFLICT(id) DO UPDATE SET (store_name,description,category,address_line1,locality,city,state,pin_code,
    latitude,longitude,photo_urls,verification_status,is_active,time_zone,supports_click_and_collect)=
    (EXCLUDED.store_name,EXCLUDED.description,EXCLUDED.category,EXCLUDED.address_line1,EXCLUDED.locality,EXCLUDED.city,
     EXCLUDED.state,EXCLUDED.pin_code,EXCLUDED.latitude,EXCLUDED.longitude,EXCLUDED.photo_urls,EXCLUDED.verification_status,EXCLUDED.is_active,COALESCE(p->>'timeZone',local_stores.time_zone),
     COALESCE((p->>'pickup')::boolean,local_stores.supports_click_and_collect))
 WHERE local_stores.organization_id=org_id
 RETURNING id,to_jsonb(local_stores) INTO saved_store,store;
 DELETE FROM public.store_operating_hours WHERE store_operating_hours.store_id=saved_store;
 INSERT INTO public.store_operating_hours(store_id,day_of_week,opens_at,closes_at,is_closed)
 SELECT saved_store,(h->>'day')::smallint,(h->>'opens')::time,(h->>'closes')::time,(h->>'closed')::boolean
 FROM jsonb_array_elements(p->'hours') h;
 DELETE FROM public.store_inventory_locations WHERE store_inventory_locations.store_id=saved_store;
 INSERT INTO public.store_inventory_locations(store_id,location_id)
 SELECT saved_store,loc::uuid FROM jsonb_array_elements_text(p->'locations') loc;
 IF p ? 'holidayHours' THEN
   DELETE FROM public.store_holiday_hours WHERE store_id=saved_store;
   INSERT INTO public.store_holiday_hours(store_id,local_date,opens_at,closes_at,is_closed)
    SELECT saved_store,(h->>'date')::date,(h->>'opens')::time,(h->>'closes')::time,(h->>'closed')::boolean
    FROM jsonb_array_elements(p->'holidayHours') h;
 END IF;
 PERFORM public.identity_audit(p_actor,'marketplace.store.saved','store',saved_store,p_request);
 RETURN store;
END $$;


CREATE UNIQUE INDEX market_store_branch_identity ON public.local_stores
 (organization_id,lower(store_name),lower(address_line1),pin_code);

CREATE FUNCTION public.market_partner_store_hours(p_actor uuid,p_org uuid,p_id uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE seller uuid; store public.local_stores;
BEGIN
 seller:=public.market_vendor(p_actor,p_org,'marketplace.inventory');
 SELECT * INTO store FROM public.local_stores WHERE id=p_id AND organization_id=p_org AND verification_status='approved' FOR UPDATE;
 IF NOT FOUND OR seller IS NULL THEN RETURN NULL; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_timezone_names WHERE name=p->>'timeZone') THEN RAISE invalid_parameter_value; END IF;
 UPDATE public.local_stores SET time_zone=p->>'timeZone' WHERE id=p_id;
 IF p ? 'hours' THEN
  DELETE FROM public.store_operating_hours WHERE store_id=p_id;
  INSERT INTO public.store_operating_hours(store_id,day_of_week,opens_at,closes_at,is_closed)
   SELECT p_id,(h->>'day')::smallint,(h->>'opens')::time,(h->>'closes')::time,(h->>'closed')::boolean
   FROM jsonb_array_elements(p->'hours') h;
 END IF;
 IF p ? 'holidayHours' THEN
  INSERT INTO public.store_holiday_hours(store_id,local_date,opens_at,closes_at,is_closed)
   SELECT p_id,(h->>'date')::date,(h->>'opens')::time,(h->>'closes')::time,(h->>'closed')::boolean
   FROM jsonb_array_elements(p->'holidayHours') h
  ON CONFLICT(store_id,local_date) DO UPDATE SET (opens_at,closes_at,is_closed)=(EXCLUDED.opens_at,EXCLUDED.closes_at,EXCLUDED.is_closed);
 END IF;
 PERFORM public.identity_audit(p_actor,'marketplace.store.hours.saved','store',p_id,p_request);
 RETURN jsonb_build_object('id',p_id);
END $$;
REVOKE ALL ON FUNCTION public.market_partner_store_hours(uuid,uuid,uuid,jsonb,text) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.market_partner_store_hours(uuid,uuid,uuid,jsonb,text) TO tailorpath_api;
 END IF;
END
$migration$;
