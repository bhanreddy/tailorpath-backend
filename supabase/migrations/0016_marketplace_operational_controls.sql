CREATE INDEX market_inventory_sync ON public.inventories(vendor_id,updated_at,id);
CREATE INDEX market_search_event_query_history ON public.search_events(query,created_at DESC) WHERE selected_product_id IS NULL;

-- Reuse the full offer rules for dry-runs. An inner rollback discards all provisional rows and audit records.
CREATE FUNCTION public.market_validate_import(p_actor uuid,p_org uuid,p_offers jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE item jsonb; index int:=1; failures jsonb:='[]'; failure text;
BEGIN
 PERFORM public.market_vendor(p_actor,p_org,'marketplace.offers');
 IF jsonb_array_length(p_offers)>100 THEN RAISE invalid_parameter_value; END IF;
 BEGIN
   FOR item IN SELECT value FROM jsonb_array_elements(p_offers) LOOP
     index:=index+1;
     BEGIN
       IF public.market_offer(p_actor,p_org,gen_random_uuid(),item,'catalog-preview') IS NULL THEN
         RAISE EXCEPTION 'This variant is no longer eligible' USING ERRCODE='22023';
       END IF;
     EXCEPTION WHEN invalid_parameter_value OR unique_violation OR foreign_key_violation OR check_violation OR SQLSTATE 'TP409' THEN
       GET STACKED DIAGNOSTICS failure = MESSAGE_TEXT;
       failures:=failures||jsonb_build_array(jsonb_build_object('row',index,'message',failure));
     END;
   END LOOP;
   RAISE EXCEPTION 'Discard CSV preview changes' USING ERRCODE='TP412';
 EXCEPTION WHEN SQLSTATE 'TP412' THEN RETURN failures;
 END;
END $$;

-- Notify the approved workspace owner when sellable stock crosses the alert threshold.
CREATE FUNCTION public.market_low_stock_notice() RETURNS trigger
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE owner_id uuid; sku_code text;
BEGIN
 IF NEW.version=0 OR NEW.sellable_qty>NEW.low_stock_threshold THEN RETURN NULL; END IF;
 IF TG_OP='UPDATE' AND OLD.version>0 AND OLD.sellable_qty<=OLD.low_stock_threshold THEN RETURN NULL; END IF;
 SELECT o.owner_user_id,s.code INTO owner_id,sku_code FROM public.vendor_skus s
 JOIN public.vendors v ON v.id=s.vendor_id AND v.is_active AND v.verification_status='approved'
 JOIN public.organizations o ON o.id=v.organization_id AND o.is_active AND o.verification_status='approved'
 JOIN public.profiles p ON p.id=o.owner_user_id AND p.account_status='active'
 WHERE s.id=NEW.sku_id;
 IF owner_id IS NOT NULL THEN
   INSERT INTO public.notifications(user_id,category,title,body,payload) VALUES
    (owner_id,'system','Low marketplace stock','Check inventory for SKU '||sku_code,
     jsonb_build_object('inventoryId',NEW.id,'organizationId',
      (SELECT organization_id FROM public.vendors WHERE id=NEW.vendor_id)));
 END IF;
 RETURN NULL;
END $$;
CREATE TRIGGER trg_market_low_stock AFTER INSERT OR UPDATE ON public.inventories FOR EACH ROW EXECUTE FUNCTION public.market_low_stock_notice();

CREATE FUNCTION public.market_store_location_guard() RETURNS trigger
 LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.local_stores s
   JOIN public.vendors v ON v.organization_id=s.organization_id
   JOIN public.inventory_locations l ON l.vendor_id=v.id AND l.kind='store'
   WHERE s.id=NEW.store_id AND l.id=NEW.location_id)
 THEN RAISE EXCEPTION 'Store inventory must belong to the store workspace' USING ERRCODE='22023'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_market_store_location BEFORE INSERT OR UPDATE ON public.store_inventory_locations
 FOR EACH ROW EXECUTE FUNCTION public.market_store_location_guard();

ALTER TABLE public.local_stores ADD COLUMN category text;
CREATE FUNCTION public.market_store_save(p_actor uuid,p_id uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE org_id uuid:=(p->>'organizationId')::uuid; saved_store uuid; store jsonb;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'marketplace.manage') THEN RAISE insufficient_privilege; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.organizations o WHERE o.id=org_id AND o.org_type='local_store'
       AND o.verification_status='approved' AND o.is_active) THEN
   RAISE EXCEPTION 'Select an approved local-store organization' USING ERRCODE='22023';
 END IF;
 IF p_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.local_stores WHERE id=p_id AND organization_id=org_id) THEN RETURN NULL; END IF;
 INSERT INTO public.local_stores(id,organization_id,store_name,description,category,address_line1,locality,city,state,pin_code,
    latitude,longitude,photo_urls,verification_status,is_active,supports_click_and_collect,supports_local_delivery)
 VALUES(COALESCE(p_id,gen_random_uuid()),org_id,p->>'name',p->>'description',p->>'category',p->>'address',
  p->>'locality',p->>'city',p->>'state',p->>'pin',(p->>'latitude')::numeric,(p->>'longitude')::numeric,
  ARRAY(SELECT jsonb_array_elements_text(p->'photos')),'approved',(p->>'active')::boolean,false,false)
 ON CONFLICT(organization_id) DO UPDATE SET (store_name,description,category,address_line1,locality,city,state,pin_code,
    latitude,longitude,photo_urls,verification_status,is_active)=
    (EXCLUDED.store_name,EXCLUDED.description,EXCLUDED.category,EXCLUDED.address_line1,EXCLUDED.locality,EXCLUDED.city,
     EXCLUDED.state,EXCLUDED.pin_code,EXCLUDED.latitude,EXCLUDED.longitude,EXCLUDED.photo_urls,EXCLUDED.verification_status,EXCLUDED.is_active)
 RETURNING id,to_jsonb(local_stores) INTO saved_store,store;
 DELETE FROM public.store_operating_hours WHERE store_operating_hours.store_id=saved_store;
 INSERT INTO public.store_operating_hours(store_id,day_of_week,opens_at,closes_at,is_closed)
 SELECT saved_store,(h->>'day')::smallint,(h->>'opens')::time,(h->>'closes')::time,(h->>'closed')::boolean
 FROM jsonb_array_elements(p->'hours') h;
 DELETE FROM public.store_inventory_locations WHERE store_inventory_locations.store_id=saved_store;
 INSERT INTO public.store_inventory_locations(store_id,location_id)
 SELECT saved_store,loc::uuid FROM jsonb_array_elements_text(p->'locations') loc;
 PERFORM public.identity_audit(p_actor,'marketplace.store.saved','store',saved_store,p_request);
 RETURN store;
END $$;

CREATE FUNCTION public.market_vendor_collection(p_actor uuid,p_org uuid,p_id uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE seller uuid; saved_collection uuid:=COALESCE(p_id,gen_random_uuid());
BEGIN
 seller:=public.market_vendor(p_actor,p_org,'marketplace.offers');
 IF p_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.product_collections WHERE id=p_id AND vendor_id=seller) THEN RETURN NULL; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements_text(p->'products') AS product
   WHERE NOT EXISTS(SELECT 1 FROM public.market_offers o WHERE o.vendor_id=seller AND o.product_id=product::uuid))
 THEN RAISE EXCEPTION 'Collections can include only products with an eligible offer from this seller' USING ERRCODE='22023'; END IF;
 INSERT INTO public.product_collections(id,slug,title,description,active,sort_order,vendor_id)
 VALUES(saved_collection,p->>'slug',p->>'title',p->>'description',(p->>'active')::boolean,(p->>'sortOrder')::int,seller)
 ON CONFLICT(id) DO UPDATE SET (slug,title,description,active,sort_order)=
   (EXCLUDED.slug,EXCLUDED.title,EXCLUDED.description,EXCLUDED.active,EXCLUDED.sort_order)
 WHERE product_collections.vendor_id=seller;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 DELETE FROM public.collection_items WHERE collection_items.collection_id=saved_collection;
 INSERT INTO public.collection_items(collection_id,product_id,sort_order)
 SELECT saved_collection,value::uuid,seq FROM jsonb_array_elements_text(p->'products') WITH ORDINALITY list(value,seq);
 PERFORM public.identity_audit(p_actor,'marketplace.vendor_collection.saved','collection',saved_collection,p_request);
 RETURN jsonb_build_object('id',saved_collection);
END $$;

CREATE FUNCTION public.market_purge_account_history() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 DELETE FROM public.wishlists WHERE user_id=NEW.id;
 DELETE FROM public.recently_viewed_products WHERE user_id=NEW.id;
 RETURN NULL;
END $$;
CREATE TRIGGER trg_market_purge_history AFTER UPDATE OF account_status ON public.profiles
 FOR EACH ROW WHEN (NEW.account_status='deleted' AND OLD.account_status IS DISTINCT FROM NEW.account_status)
 EXECUTE FUNCTION public.market_purge_account_history();

CREATE FUNCTION public.market_record_selection(p_query text,p_product uuid) RETURNS boolean
 LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 WITH recorded AS (
   INSERT INTO public.search_events(query,result_count,filters,selected_product_id)
   SELECT e.query,e.result_count,e.filters,p_product FROM public.search_events e
   WHERE e.query=public.market_normalize(p_query) AND e.selected_product_id IS NULL AND e.created_at>now()-interval '1 hour'
     AND EXISTS(SELECT 1 FROM public.market_products WHERE id=p_product)
   ORDER BY e.created_at DESC LIMIT 1 RETURNING id
 ) SELECT EXISTS(SELECT 1 FROM recorded)
$$;

CREATE FUNCTION public.market_prune_search_events() RETURNS integer
 LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 WITH removed AS (
   DELETE FROM public.search_events WHERE id IN
    (SELECT id FROM public.search_events WHERE created_at<now()-interval '30 days' ORDER BY created_at LIMIT 5000)
   RETURNING id
 ) SELECT count(*)::int FROM removed
$$;

REVOKE ALL ON FUNCTION public.market_validate_import(uuid,uuid,jsonb),public.market_low_stock_notice(),
 public.market_store_location_guard(),public.market_store_save(uuid,uuid,jsonb,text),
 public.market_vendor_collection(uuid,uuid,uuid,jsonb,text),public.market_record_selection(text,uuid),public.market_purge_account_history(),public.market_prune_search_events()
 FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
   GRANT EXECUTE ON FUNCTION public.market_validate_import(uuid,uuid,jsonb),public.market_store_save(uuid,uuid,jsonb,text),
    public.market_vendor_collection(uuid,uuid,uuid,jsonb,text),public.market_record_selection(text,uuid) TO tailorpath_api;
 END IF;
 IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
   GRANT EXECUTE ON FUNCTION public.market_prune_search_events() TO tailorpath_worker;
 END IF;
END $$;
