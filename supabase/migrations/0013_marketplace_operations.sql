-- An approved Phase 02 seller organization is the authority for seller provisioning.
ALTER TABLE public.vendors ALTER COLUMN dispatch_pin_code DROP NOT NULL, ALTER COLUMN dispatch_state DROP NOT NULL;
INSERT INTO public.vendors(organization_id,display_name,verification_status,is_active)
 SELECT o.id,o.trade_name,'approved',true FROM public.organizations o
 WHERE o.is_active AND o.verification_status='approved' AND EXISTS (
   SELECT 1 FROM public.verification_requests a WHERE a.organization_id=o.id
   AND a.partner_type IN ('vendor','local_store') AND a.status='approved')
 ON CONFLICT(organization_id) DO NOTHING;

CREATE FUNCTION public.market_vendor(p_actor uuid,p_org uuid,p_permission text)
RETURNS uuid LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE seller uuid;
BEGIN
 IF p_org IS NULL OR NOT public.identity_org_permission(p_actor,p_org,p_permission) THEN RAISE insufficient_privilege; END IF;
 -- Lock approvals while a commercial mutation is in flight. Workspace membership comes from identity.
 SELECT v.id INTO seller FROM public.vendors v JOIN public.organizations o ON o.id=v.organization_id
 WHERE o.id=p_org AND o.is_active AND o.verification_status='approved'
 AND v.is_active AND v.verification_status='approved' FOR SHARE OF v,o;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 RETURN seller;
END $$;

CREATE FUNCTION public.market_on_partner_decision() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.organization_id IS NULL OR NEW.partner_type NOT IN ('vendor','local_store') THEN RETURN NULL; END IF;
 IF NEW.status='approved' THEN
   INSERT INTO public.vendors(organization_id,display_name,dispatch_pin_code,dispatch_state,verification_status,is_active)
   SELECT id,trade_name,
      CASE WHEN submitted_address->>'pin_code' ~ '^[1-9][0-9]{5}$' THEN submitted_address->>'pin_code' END,
      NULLIF(submitted_address->>'state',''),'approved',true
   FROM (SELECT id,trade_name,business_address AS submitted_address FROM public.organizations WHERE id=NEW.organization_id) o
   ON CONFLICT(organization_id) DO UPDATE SET verification_status='approved',is_active=true;
 ELSIF NEW.status IN ('suspended','reverification_required') THEN
   UPDATE public.vendors SET verification_status=NEW.status,is_active=false WHERE organization_id=NEW.organization_id;
 END IF;
 RETURN NULL;
END $$;
CREATE TRIGGER trg_market_partner_decision AFTER UPDATE OF status ON public.verification_requests
 FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status) EXECUTE FUNCTION public.market_on_partner_decision();

CREATE FUNCTION public.market_category_attributes(p_category uuid)
RETURNS TABLE(id uuid,code text,name text,data_type text,is_filterable boolean,is_searchable boolean,required boolean,variant boolean,options jsonb)
 LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT DISTINCT ON (a.id) a.id,a.code,a.name,a.data_type,a.is_filterable,a.is_searchable,ca.required,ca.variant,
   COALESCE((SELECT jsonb_agg(jsonb_build_object('value',o.value,'label',o.label) ORDER BY o.label) FROM public.attribute_options o WHERE o.attribute_id=a.id),'[]')
 FROM public.market_categories c CROSS JOIN LATERAL unnest(c.path_ids) WITH ORDINALITY path(category_id,depth)
 JOIN public.category_attributes ca ON ca.category_id=path.category_id
 JOIN public.product_attributes a ON a.id=ca.attribute_id WHERE c.id=p_category
 ORDER BY a.id,path.depth DESC
$$;

CREATE FUNCTION public.market_valid_attribute(p_type text,p_attribute uuid,p_value text)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT length(btrim(p_value)) BETWEEN 1 AND 120 AND CASE p_type
 WHEN 'number' THEN p_value ~ '^-?[0-9]{1,12}(\.[0-9]{1,6})?$'
 WHEN 'boolean' THEN p_value IN ('true','false')
 WHEN 'enum' THEN EXISTS (SELECT 1 FROM public.attribute_options WHERE attribute_id=p_attribute AND value=p_value)
 ELSE true END
$$;

CREATE FUNCTION public.market_save_product(p_actor uuid,p_org uuid,p_id uuid,p_payload jsonb,p_revision integer,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE seller uuid; product public.products; cat public.categories; variant jsonb; v_id uuid; kept uuid[]:='{}'; variant_unit text;
BEGIN
 IF p_org IS NULL THEN
   IF NOT public.identity_has_permission(p_actor,'marketplace.manage') THEN RAISE insufficient_privilege; END IF;
 ELSE
   seller:=public.market_vendor(p_actor,p_org,'marketplace.catalog');
 END IF;
 SELECT c.* INTO cat FROM public.categories c JOIN public.market_categories mc ON mc.id=c.id WHERE c.id=(p_payload->>'categoryId')::uuid;
 IF NOT FOUND THEN RAISE EXCEPTION 'Select an active category' USING ERRCODE='22023'; END IF;
 IF p_payload->>'brandId' IS NOT NULL AND NOT EXISTS
   (SELECT 1 FROM public.brands WHERE id=(p_payload->>'brandId')::uuid AND is_active)
 THEN RAISE EXCEPTION 'Select an active brand' USING ERRCODE='22023'; END IF;

 SELECT * INTO product FROM public.products WHERE id=p_id FOR UPDATE;
 IF FOUND THEN
   IF seller IS NOT NULL AND product.proposed_by_vendor_id IS DISTINCT FROM seller THEN RAISE insufficient_privilege; END IF;
   IF p_revision IS NULL OR product.revision<>p_revision THEN
     RAISE EXCEPTION 'The draft changed. Reload it before saving' USING ERRCODE='TP409';
   END IF;
   IF (seller IS NOT NULL AND (product.published_at IS NOT NULL OR product.moderation_status NOT IN ('draft','changes_requested','rejected')))
      OR product.moderation_status NOT IN ('draft','changes_requested','rejected','unpublished') THEN
     RAISE EXCEPTION 'This product cannot be edited in its current state' USING ERRCODE='TP409';
   END IF;
 ELSIF p_revision IS NOT NULL THEN
   RETURN NULL;
 ELSE
   INSERT INTO public.products(id,category_id,title,slug,description,proposed_by_vendor_id)
   VALUES(p_id,cat.id,p_payload->>'title',p_payload->>'slug',p_payload->>'description',seller)
   ON CONFLICT(id) DO NOTHING RETURNING * INTO product;
   IF NOT FOUND THEN RAISE EXCEPTION 'Draft already exists. Reload it before saving' USING ERRCODE='TP409'; END IF;
 END IF;

 IF EXISTS (
   SELECT 1 FROM jsonb_each(p_payload->'attributes') pair
   LEFT JOIN public.market_category_attributes(cat.id) a ON a.code=pair.key AND NOT a.variant
   WHERE a.id IS NULL OR jsonb_typeof(pair.value)<>'array' OR jsonb_array_length(pair.value)=0
     OR EXISTS (SELECT 1 FROM jsonb_array_elements_text(pair.value) val WHERE NOT public.market_valid_attribute(a.data_type,a.id,val))
 ) THEN RAISE EXCEPTION 'Product attributes must match the selected category' USING ERRCODE='22023'; END IF;

 DELETE FROM public.product_attribute_values WHERE product_id=p_id;
 INSERT INTO public.product_attribute_values(product_id,attribute_id,value_text)
 SELECT p_id,a.id,btrim(val) FROM jsonb_each(p_payload->'attributes') pair
 JOIN public.market_category_attributes(cat.id) a ON a.code=pair.key
 CROSS JOIN LATERAL jsonb_array_elements_text(pair.value) val ON CONFLICT DO NOTHING;

 -- Original variant IDs and stock units are retained once any seller SKU refers to them.
 UPDATE public.product_variants SET is_active=false WHERE product_id=p_id AND is_active;
 FOR variant IN SELECT value FROM jsonb_array_elements(p_payload->'variants') LOOP
   IF EXISTS (
     SELECT 1 FROM jsonb_each_text(variant->'attributes') pair
     LEFT JOIN public.market_category_attributes(cat.id) a ON a.code=pair.key AND a.variant
     WHERE a.id IS NULL OR NOT public.market_valid_attribute(a.data_type,a.id,pair.value)
   ) THEN RAISE EXCEPTION 'Variant attributes must match the selected category' USING ERRCODE='22023'; END IF;
   v_id:=COALESCE((variant->>'id')::uuid,gen_random_uuid());
   variant_unit:=variant->>'inventoryUnit';
   IF v_id=ANY(kept) OR EXISTS (
     SELECT 1 FROM public.product_variants v WHERE v.id=v_id AND
     (v.product_id<>p_id OR ((v.inventory_unit<>variant_unit OR (v.combination IS NOT NULL AND v.combination<>variant->'attributes'))
       AND EXISTS (SELECT 1 FROM public.vendor_skus sku WHERE sku.variant_id=v.id)))
   ) THEN RAISE EXCEPTION 'A stocked variant keeps its identity, attributes and inventory unit' USING ERRCODE='TP409'; END IF;

   INSERT INTO public.product_variants(id,product_id,sku,title,mrp_minor,inventory_unit,specifications,combination,is_active)
   VALUES(v_id,p_id,v_id::text,variant->>'title',COALESCE((variant->>'mrpMinor')::bigint,0),
          variant_unit,variant->'specifications',variant->'attributes',true)
   ON CONFLICT(id) DO UPDATE SET title=EXCLUDED.title,mrp_minor=EXCLUDED.mrp_minor,inventory_unit=EXCLUDED.inventory_unit,
     specifications=EXCLUDED.specifications,combination=EXCLUDED.combination,is_active=true;
   DELETE FROM public.variant_attribute_values WHERE variant_id=v_id;
   INSERT INTO public.variant_attribute_values(variant_id,attribute_id,value_text)
    SELECT v_id,a.id,pair.value FROM jsonb_each_text(variant->'attributes') pair
    JOIN public.market_category_attributes(cat.id) a ON a.code=pair.key;
   kept:=array_append(kept,v_id);
 END LOOP;

 UPDATE public.products SET category_id=cat.id,brand_id=(p_payload->>'brandId')::uuid,slug=p_payload->>'slug',
  title=p_payload->>'title',subtitle=p_payload->>'subtitle',description=p_payload->>'description',
  manufacturer=p_payload->>'manufacturer',model_number=p_payload->>'modelNumber',country_of_origin=p_payload->>'countryOfOrigin',
  warranty=p_payload->>'warranty',care_instructions=p_payload->>'careInstructions',compatibility=p_payload->>'compatibility',
  condition=COALESCE(p_payload->>'condition','new'),specifications=p_payload->'specifications',
  hsn_code=COALESCE(p_payload->>'hsnCode',cat.hsn_code),gst_rate_bps=COALESCE((p_payload->>'gstRateBps')::integer,cat.gst_rate_bps),
  revision=CASE WHEN p_revision IS NULL THEN 1 ELSE product.revision+1 END,
  moderation_status=CASE WHEN moderation_status='rejected' THEN 'draft' ELSE moderation_status END
 WHERE id=p_id RETURNING * INTO product;
 INSERT INTO public.product_revisions(product_id,revision,snapshot,actor_id)
 VALUES(p_id,product.revision,(p_payload-'variants')||jsonb_build_object('variants',
   (SELECT COALESCE(jsonb_agg(value||jsonb_build_object('id',kept[seq]) ORDER BY seq),'[]')
    FROM jsonb_array_elements(p_payload->'variants') WITH ORDINALITY entries(value,seq))),p_actor);
 PERFORM public.identity_audit(p_actor,'marketplace.product.saved','product',p_id,p_request,jsonb_build_object('revision',product.revision));
 RETURN jsonb_build_object('id',p_id,'revision',product.revision,'variantIds',to_jsonb(kept));
END $$;

CREATE FUNCTION public.market_review(p_actor uuid,p_org uuid,p_id uuid,p_action text,p_reason text,p_revision integer,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE product public.products; next_status text; seller uuid;
BEGIN
 IF p_org IS NULL THEN
   IF NOT public.identity_has_permission(p_actor,'marketplace.manage') THEN RAISE insufficient_privilege; END IF;
 ELSIF p_action='submit' THEN
   seller:=public.market_vendor(p_actor,p_org,'marketplace.catalog');
 ELSE RAISE insufficient_privilege;
 END IF;
 SELECT * INTO product FROM public.products WHERE id=p_id AND deleted_at IS NULL
 AND (seller IS NULL OR proposed_by_vendor_id=seller) FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF product.revision<>p_revision THEN RAISE EXCEPTION 'The product revision changed' USING ERRCODE='TP409'; END IF;
 next_status:=CASE
   WHEN p_action='submit' AND product.moderation_status IN ('draft','changes_requested','unpublished') THEN 'submitted'
   WHEN p_action='start-review' AND product.moderation_status IN ('pending','submitted') THEN 'under_review'
   WHEN p_action='approve' AND product.moderation_status='under_review' THEN 'published'
   WHEN p_action='request-changes' AND product.moderation_status='under_review' THEN 'changes_requested'
   WHEN p_action='reject' AND product.moderation_status='under_review' THEN 'rejected'
   WHEN p_action='unpublish' AND product.moderation_status IN ('published','approved') THEN 'unpublished'
   WHEN p_action='archive' AND product.moderation_status IN ('unpublished','rejected','draft') THEN 'archived'
 END;
 IF next_status IS NULL THEN RAISE EXCEPTION 'Catalog state has changed' USING ERRCODE='TP409'; END IF;
 IF seller IS NULL AND p_action IN ('reject','request-changes','unpublish','archive') AND NULLIF(btrim(p_reason),'') IS NULL
 THEN RAISE EXCEPTION 'Explain your moderation decision' USING ERRCODE='22023'; END IF;

 IF next_status IN ('submitted','published') THEN
   IF NOT EXISTS(SELECT 1 FROM public.market_categories WHERE id=product.category_id)
    OR (product.brand_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.brands WHERE id=product.brand_id AND is_active))
    OR NOT EXISTS(SELECT 1 FROM public.product_variants WHERE product_id=p_id AND is_active)
    OR EXISTS(SELECT 1 FROM public.product_media WHERE product_id=p_id AND moderation_status='uploading')
    OR EXISTS(SELECT 1 FROM public.market_category_attributes(product.category_id) a WHERE a.required AND
      (CASE WHEN a.variant THEN EXISTS (
        SELECT 1 FROM public.product_variants v WHERE v.product_id=p_id AND v.is_active AND NOT EXISTS
          (SELECT 1 FROM public.variant_attribute_values av WHERE av.variant_id=v.id AND av.attribute_id=a.id
           AND public.market_valid_attribute(a.data_type,a.id,av.value_text))
      ) ELSE NOT EXISTS(SELECT 1 FROM public.product_attribute_values av WHERE av.product_id=p_id AND av.attribute_id=a.id
           AND public.market_valid_attribute(a.data_type,a.id,av.value_text)) END))
   THEN RAISE EXCEPTION 'Complete required attributes, active variants and uploads before submission or publication' USING ERRCODE='TP409'; END IF;
 END IF;
 IF next_status='published' THEN
   PERFORM pg_advisory_xact_lock(21083004);
   IF EXISTS (SELECT 1 FROM public.products p WHERE p.id<>p_id AND p.moderation_status IN ('published','approved')
    AND p.deleted_at IS NULL AND p.brand_id IS NOT DISTINCT FROM product.brand_id AND
    ((p.model_number IS NOT NULL AND NULLIF(lower(btrim(p.model_number)),'')=NULLIF(lower(btrim(product.model_number)),''))
      OR (p.category_id=product.category_id AND lower(btrim(p.title))=lower(btrim(product.title)))))
   THEN RAISE EXCEPTION 'An equivalent published product already exists. Match the seller offer to that product' USING ERRCODE='TP409'; END IF;
   IF EXISTS (SELECT 1 FROM public.product_media WHERE product_id=p_id AND moderation_status='pending')
   THEN RAISE EXCEPTION 'Review the pending media before publishing' USING ERRCODE='TP409'; END IF;
 END IF;

 INSERT INTO public.product_revisions(product_id,revision,snapshot,actor_id)
 VALUES(p_id,product.revision,to_jsonb(product)-'search_vector',p_actor) ON CONFLICT DO NOTHING;
 INSERT INTO public.catalog_review_history(product_id,revision,previous_status,next_status,actor_id,reason)
 VALUES(p_id,product.revision,product.moderation_status,next_status,p_actor,p_reason);
 UPDATE public.products SET moderation_status=next_status,published_at=CASE WHEN next_status='published'
    THEN COALESCE(published_at,now()) ELSE published_at END WHERE id=p_id;
 PERFORM public.identity_audit(p_actor,'marketplace.product.'||next_status,'product',p_id,p_request,jsonb_build_object('reason',p_reason));
 RETURN jsonb_build_object('id',p_id,'status',next_status,'revision',product.revision);
END $$;

CREATE VIEW public.market_products AS
 SELECT p.*,c.name AS category_name,c.slug AS category_slug,c.path_ids,c.path_slugs,b.name AS brand,b.slug AS brand_slug
 FROM public.products p JOIN public.market_categories c ON c.id=p.category_id
 LEFT JOIN public.brands b ON b.id=p.brand_id
 WHERE p.moderation_status IN ('published','approved') AND p.deleted_at IS NULL AND (b.id IS NULL OR b.is_active);

CREATE FUNCTION public.market_offer(p_actor uuid,p_org uuid,p_offer uuid,p_payload jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE seller uuid; existing public.vendor_offers; v_variant public.product_variants; v_sku uuid;
 min_q numeric; max_q numeric; step_q numeric; factor numeric; packing numeric; stock_unit public.measurement_units;
 sales_unit public.measurement_units; base_price bigint; printed_mrp bigint; tier jsonb; last_qty numeric; last_price bigint;
BEGIN
 seller:=public.market_vendor(p_actor,p_org,'marketplace.offers');
 SELECT * INTO existing FROM public.vendor_offers WHERE id=p_offer AND vendor_id=seller FOR UPDATE;
 IF NOT FOUND AND EXISTS(SELECT 1 FROM public.vendor_offers WHERE id=p_offer) THEN RETURN NULL; END IF;
 IF existing.status='archived' OR (existing.id IS NOT NULL AND (p_payload->>'variantId')::uuid<>existing.variant_id) THEN
  RAISE EXCEPTION 'An existing offer keeps its variant; an archived offer is immutable' USING ERRCODE='TP409'; END IF;
 SELECT v.* INTO v_variant FROM public.product_variants v
 JOIN public.products p ON p.id=v.product_id WHERE v.id=(p_payload->>'variantId')::uuid AND
   ((v.is_active AND EXISTS(SELECT 1 FROM public.market_products mp WHERE mp.id=p.id)) OR
     (p.proposed_by_vendor_id=seller AND v.is_active AND p.deleted_at IS NULL AND p.moderation_status NOT IN ('archived','unpublished'))
     OR (existing.id IS NOT NULL AND p_payload->>'status' IN ('paused','archived')));
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF p_payload->>'status'='active' AND NOT EXISTS(SELECT 1 FROM public.market_products p WHERE p.id=v_variant.product_id) THEN
   RAISE EXCEPTION 'Publish the canonical product before activating an offer' USING ERRCODE='TP409'; END IF;

 SELECT * INTO stock_unit FROM public.measurement_units WHERE code=v_variant.inventory_unit;
 SELECT * INTO sales_unit FROM public.measurement_units WHERE code=p_payload->>'sellUnit';
 min_q:=(p_payload->>'minimum')::numeric; max_q:=(p_payload->>'maximum')::numeric; step_q:=(p_payload->>'increment')::numeric;
 packing:=(p_payload->>'packSize')::numeric;
 IF stock_unit.dimension=sales_unit.dimension AND sales_unit.code NOT IN ('pack','set','spool','box','roll') AND packing=1 THEN
   factor:=trim_scale(sales_unit.base_factor/stock_unit.base_factor);
 ELSIF sales_unit.code IN ('pack','set','spool','box','roll') THEN factor:=packing;
 ELSE RAISE EXCEPTION 'Units must share a dimension or use an explicit package size' USING ERRCODE='22023'; END IF;
 IF factor*stock_unit.base_factor<>(CASE WHEN sales_unit.code IN ('pack','set','spool','box','roll')
     THEN packing*stock_unit.base_factor ELSE sales_unit.base_factor END)
   OR scale(factor)>12 OR (NOT stock_unit.fractional AND (mod(min_q*factor,1)<>0 OR mod(step_q*factor,1)<>0))
   OR (NOT sales_unit.fractional AND (mod(min_q,1)<>0 OR mod(step_q,1)<>0))
   OR max_q<min_q OR (max_q IS NOT NULL AND mod(max_q-min_q,step_q)<>0) THEN
  RAISE EXCEPTION 'The unit conversion or quantity increments cannot be represented exactly' USING ERRCODE='22023'; END IF;

 base_price:=(p_payload->>'priceMinor')::bigint; printed_mrp:=(p_payload->>'mrpMinor')::bigint;
 IF printed_mrp IS NOT NULL AND base_price>printed_mrp THEN
   RAISE EXCEPTION 'Price exceeds the declared MRP' USING ERRCODE='22023'; END IF;
 last_qty:=min_q; last_price:=base_price;
 FOR tier IN SELECT value FROM jsonb_array_elements(p_payload->'tiers') LOOP
   IF (tier->>'minimum')::numeric<=last_qty OR (tier->>'minimum')::numeric>max_q
      OR mod((tier->>'minimum')::numeric-min_q,step_q)<>0 OR (tier->>'priceMinor')::bigint>last_price THEN
     RAISE EXCEPTION 'Wholesale thresholds must increase on allowed quantities and prices cannot increase' USING ERRCODE='22023';
   END IF;
   last_qty:=(tier->>'minimum')::numeric; last_price:=(tier->>'priceMinor')::bigint;
 END LOOP;

 -- Serialize updates per SKU and preserve existing offer-to-SKU identity for movement history.
 INSERT INTO public.vendor_skus(vendor_id,variant_id,code)
 VALUES(seller,v_variant.id,p_payload->>'sku') ON CONFLICT(vendor_id,code) DO NOTHING;
 SELECT id INTO v_sku FROM public.vendor_skus WHERE vendor_id=seller AND code=p_payload->>'sku' AND variant_id=v_variant.id;
 IF v_sku IS NULL OR (existing.sku_id IS NOT NULL AND existing.sku_id<>v_sku)
    OR (existing.id IS NOT NULL AND existing.is_wholesale<>(p_payload->>'wholesaleOnly')::boolean) THEN
   RAISE EXCEPTION 'Choose a unique seller SKU. An existing offer keeps its SKU and price channel' USING ERRCODE='TP409'; END IF;

 INSERT INTO public.vendor_offers(id,vendor_id,variant_id,sku_id,seller_sku,unit_price_minor,mrp_minor,
 currency,min_order_qty,max_order_qty,quantity_step,inventory_per_unit,pack_size,sell_unit,
 is_wholesale,fulfillment_method,estimated_dispatch_days,return_terms,warranty_terms,status)
 VALUES(p_offer,seller,v_variant.id,v_sku,p_payload->>'sku',base_price,printed_mrp,'INR',min_q,max_q,step_q,
 factor,packing,sales_unit.code,(p_payload->>'wholesaleOnly')::boolean,p_payload->>'fulfillment',
 (p_payload->>'dispatchDays')::integer,p_payload->>'returns',p_payload->>'warranty',p_payload->>'status')
 ON CONFLICT(id) DO UPDATE SET unit_price_minor=base_price,mrp_minor=printed_mrp,compare_at_price_minor=NULL,
 mrp_verified_at=CASE WHEN vendor_offers.mrp_minor IS NOT DISTINCT FROM printed_mrp THEN vendor_offers.mrp_verified_at END,
 mrp_verified_by=CASE WHEN vendor_offers.mrp_minor IS NOT DISTINCT FROM printed_mrp THEN vendor_offers.mrp_verified_by END,
 min_order_qty=min_q,max_order_qty=max_q,quantity_step=step_q,inventory_per_unit=factor,pack_size=packing,
 sell_unit=sales_unit.code,fulfillment_method=EXCLUDED.fulfillment_method,estimated_dispatch_days=EXCLUDED.estimated_dispatch_days,
 return_terms=EXCLUDED.return_terms,warranty_terms=EXCLUDED.warranty_terms,status=EXCLUDED.status
 WHERE vendor_offers.vendor_id=seller AND vendor_offers.sku_id=v_sku AND vendor_offers.is_wholesale=EXCLUDED.is_wholesale;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 DELETE FROM public.price_tiers WHERE offer_id=p_offer;
 INSERT INTO public.price_tiers(offer_id,min_qty,unit_price_minor)
 SELECT p_offer,(value->>'minimum')::numeric,(value->>'priceMinor')::bigint FROM jsonb_array_elements(p_payload->'tiers');
 PERFORM public.identity_audit(p_actor,'marketplace.offer.saved','vendor_offer',p_offer,p_request,p_payload);
 RETURN jsonb_build_object('id',p_offer,'skuId',v_sku);
END $$;

CREATE FUNCTION public.market_move_stock(p_actor uuid,p_org uuid,p_key uuid,p_payload jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE seller uuid; target_sku uuid; loc uuid; target uuid; qty numeric; kind text; stock public.inventories;
 other public.inventories; command public.stock_adjustments; payload_result jsonb; can_fraction boolean; movement_id uuid;
BEGIN
 seller:=public.market_vendor(p_actor,p_org,'marketplace.inventory');
 target_sku:=(p_payload->>'skuId')::uuid; loc:=(p_payload->>'locationId')::uuid; target:=(p_payload->>'destinationId')::uuid;
 qty:=(p_payload->>'quantity')::numeric; kind:=p_payload->>'operation';
 SELECT u.fractional INTO can_fraction FROM public.vendor_skus s JOIN public.product_variants v ON v.id=s.variant_id
  JOIN public.measurement_units u ON u.code=v.inventory_unit WHERE s.id=target_sku AND s.vendor_id=seller;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF qty IS NULL OR abs(qty)>1000000000000 OR scale(qty)>12 OR (NOT can_fraction AND mod(qty,1)<>0)
   OR (kind='correction' AND qty<0) OR (kind='adjustment' AND qty=0)
   OR (kind NOT IN ('correction','adjustment','threshold') AND qty<=0)
   OR (kind='threshold' AND qty<0) OR (p_payload ? 'safetyStock' AND (kind<>'threshold' OR
    (NOT can_fraction AND mod((p_payload->>'safetyStock')::numeric,1)<>0))) OR (kind='transfer' AND (target IS NULL OR target=loc))
 THEN RAISE EXCEPTION 'Invalid stock operation quantity or destination' USING ERRCODE='22023'; END IF;

 INSERT INTO public.stock_adjustments(vendor_id,idempotency_key,fingerprint) VALUES(seller,p_key,p_payload)
  ON CONFLICT DO NOTHING;
 SELECT * INTO command FROM public.stock_adjustments WHERE vendor_id=seller AND idempotency_key=p_key FOR UPDATE;
 IF command.fingerprint<>p_payload THEN RAISE EXCEPTION 'This key was already used for a different request' USING ERRCODE='TP410'; END IF;
 IF command.result IS NOT NULL THEN RETURN command.result; END IF;

 IF NOT EXISTS(SELECT 1 FROM public.inventory_locations WHERE id=loc AND vendor_id=seller AND is_active)
   OR (kind='transfer' AND NOT EXISTS(SELECT 1 FROM public.inventory_locations WHERE id=target AND vendor_id=seller AND is_active)) THEN
   RAISE insufficient_privilege;
 END IF;
 INSERT INTO public.inventories(vendor_id,sku_id,location_id)
 SELECT seller,target_sku,id FROM unnest(CASE WHEN kind='transfer' THEN ARRAY[loc,target] ELSE ARRAY[loc] END) id
 ORDER BY id ON CONFLICT(sku_id,location_id) DO NOTHING;
 PERFORM 1 FROM public.inventories WHERE sku_id=target_sku AND location_id IN (loc,target) ORDER BY location_id FOR UPDATE;
 SELECT * INTO stock FROM public.inventories WHERE sku_id=target_sku AND location_id=loc;

 IF (p_payload->>'version' IS NOT NULL AND stock.version<>(p_payload->>'version')::bigint)
    OR (kind='initial' AND (stock.version<>0 OR stock.available_qty<>0)) THEN
   RAISE EXCEPTION 'Stock changed. Reload the balance before retrying' USING ERRCODE='TP409'; END IF;
 IF (kind='transfer' AND stock.sellable_qty<qty)
   OR (kind='damaged' AND stock.available_qty-stock.reserved_qty-stock.damaged_qty<qty)
   OR (kind='recovered' AND stock.damaged_qty<qty)
   OR (kind='adjustment' AND stock.available_qty+qty<stock.reserved_qty+stock.damaged_qty)
   OR (kind='correction' AND qty<stock.reserved_qty+stock.damaged_qty) THEN
   RAISE EXCEPTION 'Insufficient stock for this operation' USING ERRCODE='TP411'; END IF;

 UPDATE public.inventories SET available_qty=CASE kind WHEN 'transfer' THEN available_qty-qty
   WHEN 'correction' THEN qty WHEN 'received' THEN available_qty+qty WHEN 'initial' THEN qty
   WHEN 'adjustment' THEN available_qty+qty ELSE available_qty END,
   damaged_qty=damaged_qty+CASE kind WHEN 'damaged' THEN qty WHEN 'recovered' THEN -qty ELSE 0 END,
   low_stock_threshold=CASE WHEN kind='threshold' THEN qty ELSE low_stock_threshold END,
   safety_qty=COALESCE((p_payload->>'safetyStock')::numeric,safety_qty),version=version+1
 WHERE id=stock.id RETURNING * INTO other;
 INSERT INTO public.inventory_movements(inventory_id,movement_type,delta_qty,reference_type,reference_id,actor_id,notes,balance_after)
 VALUES(stock.id,CASE WHEN kind='transfer' THEN 'transfer_out' ELSE kind END,other.available_qty-stock.available_qty,
  'stock_adjustment',p_key,p_actor,p_payload->>'reason',jsonb_build_object('physical',other.available_qty::text,
    'damaged',other.damaged_qty::text,'reserved',other.reserved_qty::text,'sellable',other.sellable_qty::text,'version',other.version))
 RETURNING id INTO movement_id;
 IF kind='transfer' THEN
   UPDATE public.inventories SET available_qty=available_qty+qty,version=version+1 WHERE sku_id=target_sku AND location_id=target
    RETURNING * INTO other;
   INSERT INTO public.inventory_movements(inventory_id,movement_type,delta_qty,reference_type,reference_id,actor_id,notes,balance_after)
   VALUES(other.id,'transfer_in',qty,'stock_adjustment',p_key,p_actor,p_payload->>'reason',
    jsonb_build_object('physical',other.available_qty::text,'damaged',other.damaged_qty::text,'reserved',other.reserved_qty::text,
     'sellable',other.sellable_qty::text,'version',other.version));
 END IF;
 payload_result:=jsonb_build_object('id',movement_id,'inventoryId',stock.id);
 UPDATE public.stock_adjustments SET result=payload_result WHERE vendor_id=seller AND idempotency_key=p_key;
 PERFORM public.identity_audit(p_actor,'marketplace.inventory.'||kind,'inventory',stock.id,p_request,p_payload);
 RETURN payload_result;
END $$;

REVOKE ALL ON FUNCTION public.market_vendor(uuid,uuid,text),public.market_on_partner_decision(),
 public.market_category_attributes(uuid),public.market_valid_attribute(text,uuid,text),
 public.market_save_product(uuid,uuid,uuid,jsonb,integer,text),public.market_review(uuid,uuid,uuid,text,text,integer,text),
 public.market_offer(uuid,uuid,uuid,jsonb,text),public.market_move_stock(uuid,uuid,uuid,jsonb,text)
 FROM PUBLIC,anon,authenticated;
REVOKE ALL ON public.market_products FROM PUBLIC,anon,authenticated;
