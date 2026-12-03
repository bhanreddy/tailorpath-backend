CREATE INDEX market_inventory_sku_active ON public.inventories(sku_id,location_id) INCLUDE(sellable_qty);
CREATE INDEX market_offer_live_variant ON public.vendor_offers(variant_id,unit_price_minor,id)
 WHERE status='active' AND moderation_status='eligible';
CREATE INDEX market_product_media_approved ON public.product_media(product_id,is_primary DESC,sort_order,id)
 WHERE moderation_status='approved';
CREATE INDEX market_wishlist_cursor ON public.wishlist_items(wishlist_id,product_id);
CREATE INDEX market_collection_items_order ON public.collection_items(collection_id,sort_order,product_id);

-- Offer projections never include SKU codes, raw balances, warehouse identifiers, or private contacts.
CREATE VIEW public.market_offer_stock AS
 SELECT o.id, v.product_id, o.variant_id, o.vendor_id,e.display_name AS seller,
 true AS verified,o.unit_price_minor,CASE WHEN o.mrp_verified_at IS NOT NULL THEN o.mrp_minor END AS mrp_minor,
 o.currency,o.min_order_qty,o.max_order_qty,o.quantity_step,
 o.sell_unit,o.inventory_per_unit,o.pack_size,v.inventory_unit,o.is_wholesale,o.fulfillment_method,
 o.estimated_dispatch_days,o.return_terms,o.warranty_terms,
 COALESCE(stock.highest,0) AS capacity,
 COALESCE(stock.highest,0)>=o.min_order_qty*o.inventory_per_unit AS in_stock,
 EXISTS(SELECT 1 FROM public.price_tiers t WHERE t.offer_id=o.id) OR o.is_wholesale AS wholesale
 FROM public.vendor_offers o
 JOIN public.product_variants v ON v.id=o.variant_id AND v.is_active
 JOIN public.vendors e ON e.id=o.vendor_id AND e.is_active AND e.verification_status='approved'
 JOIN public.organizations org ON org.id=e.organization_id AND org.is_active AND org.verification_status='approved'
 LEFT JOIN LATERAL (
   SELECT max(i.sellable_qty) AS highest FROM public.inventories i
   JOIN public.inventory_locations l ON l.id=i.location_id AND l.is_active
   WHERE i.sku_id=o.sku_id AND (o.fulfillment_method<>'pickup' OR l.kind='store')
 ) stock ON true
 WHERE o.status IN ('active','out_of_stock') AND o.moderation_status='eligible';
CREATE VIEW public.market_offers AS
 SELECT o.* FROM public.market_offer_stock o JOIN public.market_products p ON p.id=o.product_id;

CREATE VIEW public.market_offer_display AS
 SELECT id,product_id,variant_id,vendor_id,seller,verified,unit_price_minor::text AS "priceMinor",
 mrp_minor::text AS "mrpMinor",currency,min_order_qty::text AS minimum,max_order_qty::text AS maximum,
 quantity_step::text AS increment,sell_unit AS "sellUnit",inventory_unit AS "inventoryUnit",
 pack_size::text AS "packSize",is_wholesale AS "wholesaleOnly",wholesale,fulfillment_method AS fulfillment,
 estimated_dispatch_days AS "dispatchDays",return_terms AS returns,warranty_terms AS warranty,in_stock AS "inStock",
 COALESCE((SELECT jsonb_agg(jsonb_build_object('minimum',min_qty::text,'priceMinor',unit_price_minor::text)
        ORDER BY min_qty) FROM public.price_tiers WHERE offer_id=market_offers.id),'[]') AS tiers
 FROM public.market_offers;

CREATE FUNCTION public.market_quote(p_offer uuid,p_qty numeric)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog,public AS $$
DECLARE offer public.market_offers; price bigint; required_stock numeric; subtotal numeric;
BEGIN
 SELECT * INTO offer FROM public.market_offers WHERE id=p_offer;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF p_qty IS NULL OR p_qty<offer.min_order_qty OR p_qty>offer.max_order_qty
   OR p_qty>1000000000 OR scale(p_qty)>6 OR mod(p_qty-offer.min_order_qty,offer.quantity_step)<>0 THEN
   RAISE EXCEPTION 'Quantity must satisfy the offer minimum, maximum and increment' USING ERRCODE='22023';
 END IF;
 SELECT t.unit_price_minor INTO price FROM public.price_tiers t WHERE t.offer_id=p_offer AND t.min_qty<=p_qty
  ORDER BY t.min_qty DESC LIMIT 1;
 price:=COALESCE(price,offer.unit_price_minor);
 required_stock:=trim_scale(p_qty*offer.inventory_per_unit);
 subtotal:=round(p_qty*price);
 RETURN jsonb_build_object('offerId',offer.id,'currency',offer.currency,'quantity',trim_scale(p_qty)::text,
  'sellUnit',offer.sell_unit,'inventoryUnit',offer.inventory_unit,'inventoryQuantity',required_stock::text,
  'unitPriceMinor',price::text,'subtotalMinor',subtotal::text,'inStock',offer.capacity>=required_stock);
END $$;

CREATE FUNCTION public.market_normalize(value text) RETURNS text
 LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path=pg_catalog,public AS $$
 SELECT btrim(regexp_replace(lower(COALESCE(value,'')), '[[:space:][:punct:]]+', ' ', 'g'))
$$;

CREATE TABLE public.market_search_documents (
 product_id uuid PRIMARY KEY REFERENCES public.products(id) ON DELETE CASCADE,
 name text NOT NULL, model text NOT NULL, brand text NOT NULL, category text NOT NULL,
 terms text NOT NULL,
 document tsvector GENERATED ALWAYS AS (
   setweight(to_tsvector('simple',name||' '||model),'A') ||
   setweight(to_tsvector('simple',brand||' '||category),'B') ||
   setweight(to_tsvector('simple',terms),'C')
 ) STORED
);
CREATE INDEX market_search_document ON public.market_search_documents USING gin(document);
CREATE INDEX market_search_name_trgm ON public.market_search_documents USING gin(name gin_trgm_ops);
CREATE INDEX market_search_model_exact ON public.market_search_documents(model) WHERE model<>'';
CREATE INDEX market_search_model_trgm ON public.market_search_documents USING gin(model gin_trgm_ops);
CREATE INDEX market_search_brand_trgm ON public.market_search_documents USING gin(brand gin_trgm_ops);
CREATE INDEX market_search_name_prefix ON public.market_search_documents(name text_pattern_ops);
ALTER TABLE public.market_search_documents ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.market_search_documents FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.market_index_product(p_id uuid) RETURNS void
 LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 INSERT INTO public.market_search_documents(product_id,name,model,brand,category,terms)
 SELECT p.id,public.market_normalize(p.title),public.market_normalize(p.model_number),public.market_normalize(b.name),
 public.market_normalize(c.name),public.market_normalize(concat_ws(' ',p.subtitle,p.description,p.manufacturer,p.compatibility,
  (SELECT string_agg(av.value_text,' ') FROM public.product_attribute_values av
   JOIN public.product_attributes a ON a.id=av.attribute_id AND a.is_searchable WHERE av.product_id=p.id),
  (SELECT string_agg(av.value_text,' ') FROM public.variant_attribute_values av
   JOIN public.product_variants v ON v.id=av.variant_id AND v.is_active
   JOIN public.product_attributes a ON a.id=av.attribute_id AND a.is_searchable WHERE v.product_id=p.id)))
 FROM public.products p JOIN public.categories c ON c.id=p.category_id
 LEFT JOIN public.brands b ON b.id=p.brand_id WHERE p.id=p_id
 ON CONFLICT(product_id) DO UPDATE SET name=EXCLUDED.name,model=EXCLUDED.model,brand=EXCLUDED.brand,
 category=EXCLUDED.category,terms=EXCLUDED.terms
$$;
SELECT public.market_index_product(id) FROM public.products;

CREATE FUNCTION public.market_index_change() RETURNS trigger
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF TG_TABLE_NAME='products' THEN PERFORM public.market_index_product(NEW.id);
 ELSIF TG_TABLE_NAME='brands' THEN
   PERFORM public.market_index_product(id) FROM public.products WHERE brand_id=NEW.id;
 ELSE
   PERFORM public.market_index_product(id) FROM public.products WHERE category_id=NEW.id;
 END IF;
 RETURN NULL;
END $$;
CREATE TRIGGER trg_market_search_product AFTER INSERT OR UPDATE OF title,subtitle,description,brand_id,category_id,
 model_number,manufacturer,compatibility,revision ON public.products FOR EACH ROW EXECUTE FUNCTION public.market_index_change();
CREATE TRIGGER trg_market_search_brand AFTER UPDATE OF name ON public.brands
 FOR EACH ROW WHEN (OLD.name IS DISTINCT FROM NEW.name) EXECUTE FUNCTION public.market_index_change();
CREATE TRIGGER trg_market_search_category AFTER UPDATE OF name ON public.categories
 FOR EACH ROW WHEN (OLD.name IS DISTINCT FROM NEW.name) EXECUTE FUNCTION public.market_index_change();

CREATE VIEW public.market_attribute_values AS
 SELECT av.product_id,a.code,av.value_text,NULL::uuid AS variant_id
 FROM public.product_attribute_values av JOIN public.product_attributes a ON a.id=av.attribute_id AND a.is_filterable
 UNION ALL
 SELECT v.product_id,a.code,av.value_text,av.variant_id
 FROM public.variant_attribute_values av JOIN public.product_variants v ON v.id=av.variant_id AND v.is_active
 JOIN public.product_attributes a ON a.id=av.attribute_id AND a.is_filterable;

CREATE VIEW public.market_verified_ratings AS
 SELECT r.product_id,round(avg(r.rating),2) AS average,count(*)::int AS count
 FROM public.product_reviews r JOIN public.order_items oi ON oi.id=r.order_item_id
 JOIN public.orders o ON o.id=oi.order_id AND o.user_id=r.user_id AND o.status='delivered'
 JOIN public.product_variants v ON v.id=oi.variant_id AND v.product_id=r.product_id
 WHERE r.moderation_status='published' GROUP BY r.product_id;

-- Match all selected variant attributes on a single variant and match seller/price/stock on a single offer.
CREATE FUNCTION public.market_matching(
 p_term text,p_category text,p_filters jsonb,p_sort text
) RETURNS TABLE(id uuid,sort_key numeric,offer_id uuid,price_minor bigint,currency char(3),in_stock boolean,wholesale boolean)
 LANGUAGE sql STABLE AS $$
 WITH query AS MATERIALIZED (
   SELECT raw,COALESCE(s.replacement,raw) AS term,
    plainto_tsquery('simple',COALESCE(s.replacement,raw)) AS fulltext,
    to_tsquery('simple',COALESCE(
      (SELECT string_agg(quote_literal(word)||':*',' & ') FROM unnest(regexp_split_to_array(COALESCE(s.replacement,raw),' +')) word WHERE word<>''),
      '')) AS prefix
   FROM (SELECT public.market_normalize(p_term) AS raw) normalized
   LEFT JOIN public.search_synonyms s ON s.term=raw AND s.language='und'
 ), exact_models AS MATERIALIZED (
   SELECT p.id FROM query q JOIN public.market_search_documents d ON d.model=q.raw AND d.model<>''
   JOIN public.market_products p ON p.id=d.product_id
   WHERE (p_category IS NULL OR p_category=ANY(p.path_slugs))
    AND (p_filters->'brands' IS NULL OR p_filters->'brands' ? p.brand_slug)
 ), candidate_ids AS MATERIALIZED (
   SELECT p.id,0::numeric AS relevance
   FROM query q CROSS JOIN public.market_products p
   WHERE q.raw='' AND (p_category IS NULL OR p_category=ANY(p.path_slugs))
    AND (p_filters->'brands' IS NULL OR p_filters->'brands' ? p.brand_slug)
   UNION ALL
   SELECT id,70000::numeric FROM exact_models
   UNION ALL
   SELECT p.id,(
       CASE WHEN q.raw=d.name THEN 80000 WHEN q.raw=d.model THEN 70000
         WHEN q.raw=d.brand THEN 60000 WHEN q.term=d.category THEN 45000 WHEN d.document@@q.fulltext THEN 35000
         WHEN d.document@@q.prefix THEN 25000 ELSE 15000 END)
       + round(1000*GREATEST(similarity(d.name,q.term),similarity(d.brand,q.term),similarity(d.model,q.term))::numeric)
   FROM query q JOIN public.market_search_documents d ON (
     d.document@@q.fulltext OR d.document@@q.prefix OR
     (length(q.term)>=3 AND (d.name % q.term OR d.brand % q.term OR d.model % q.term OR d.name %> q.term))
   )
   JOIN public.market_products p ON p.id=d.product_id
   WHERE q.raw<>'' AND NOT EXISTS (SELECT 1 FROM exact_models) AND (p_category IS NULL OR p_category=ANY(p.path_slugs))
    AND (p_filters->'brands' IS NULL OR p_filters->'brands' ? p.brand_slug)
 )
 SELECT c.id,
   CASE p_sort
     WHEN 'price_asc' THEN -COALESCE(best.unit_price_minor,9223372036854775807)
     WHEN 'price_desc' THEN COALESCE(best.unit_price_minor,-1)
     WHEN 'rating' THEN COALESCE(rating.average,-1)
     WHEN 'newest' THEN extract(epoch FROM COALESCE(p.published_at,p.created_at))*1000000
     ELSE c.relevance+CASE WHEN best.in_stock THEN 100 ELSE 0 END
   END::numeric,
   best.id,best.unit_price_minor,best.currency,COALESCE(best.in_stock,false),COALESCE(best.wholesale,false)
 FROM candidate_ids c JOIN public.products p ON p.id=c.id
 LEFT JOIN LATERAL (
   SELECT v.average FROM public.market_verified_ratings v
   WHERE (p_sort='rating' OR p_filters ? 'minimumRating') AND v.product_id=c.id
 ) rating ON true
 LEFT JOIN LATERAL (
   SELECT o.id,o.unit_price_minor,o.currency,o.in_stock,o.wholesale
   FROM public.market_offer_stock o WHERE o.product_id=c.id
   AND (p_filters->>'minPrice' IS NULL OR o.unit_price_minor>=(p_filters->>'minPrice')::bigint)
   AND (p_filters->>'maxPrice' IS NULL OR o.unit_price_minor<=(p_filters->>'maxPrice')::bigint)
   AND (p_filters->>'seller' IS NULL OR o.vendor_id=(p_filters->>'seller')::uuid)
   AND (p_filters->>'unit' IS NULL OR o.sell_unit=p_filters->>'unit')
   AND (p_filters->>'wholesale' IS NULL OR o.wholesale=(p_filters->>'wholesale')::boolean)
   AND (p_filters->>'available' IS NULL OR o.in_stock=(p_filters->>'available')::boolean)
   AND NOT EXISTS (
     SELECT 1 FROM jsonb_each(COALESCE(p_filters->'attributes','{}')) f
     WHERE NOT EXISTS(SELECT 1 FROM public.market_attribute_values av
        WHERE av.product_id=c.id AND (av.variant_id IS NULL OR av.variant_id=o.variant_id)
          AND av.code=f.key AND f.value ? av.value_text)
   )
   ORDER BY o.in_stock DESC,o.unit_price_minor,o.estimated_dispatch_days,o.id LIMIT 1
 ) best ON true
 WHERE (p_filters->>'minimumRating' IS NULL OR rating.average>=(p_filters->>'minimumRating')::numeric)
 AND (best.id IS NOT NULL OR (
   NOT (p_filters ?| ARRAY['minPrice','maxPrice','seller','unit','wholesale'])
   AND COALESCE((p_filters->>'available')::boolean,false)=false
   AND NOT EXISTS (
     SELECT 1 FROM jsonb_each(COALESCE(p_filters->'attributes','{}')) f
     WHERE NOT EXISTS(SELECT 1 FROM public.market_attribute_values av WHERE av.product_id=c.id
         AND av.variant_id IS NULL AND av.code=f.key AND f.value ? av.value_text)
   )
   AND (p_filters->>'available' IS DISTINCT FROM 'false' OR NOT EXISTS (
      SELECT 1 FROM public.market_offer_stock o WHERE o.product_id=c.id AND o.in_stock))
 ));
$$;

CREATE VIEW public.market_product_cards AS
 SELECT p.id,p.slug,p.title,p.brand,p.category_slug AS "categorySlug",p.subtitle,
   (SELECT m.id FROM public.product_media m LEFT JOIN public.product_variants v ON v.id=m.variant_id
    WHERE m.product_id=p.id AND m.moderation_status='approved' AND m.media_type='image'
     AND (m.variant_id IS NULL OR v.is_active)
    ORDER BY (m.variant_id IS NULL) DESC,m.is_primary DESC,m.sort_order,m.id LIMIT 1) AS "imageId",
   COALESCE(p.published_at,p.created_at) AS "publishedAt",
   (SELECT jsonb_build_object('average',v.average,'count',v.count) FROM public.market_verified_ratings v WHERE v.product_id=p.id) AS rating
 FROM public.market_products p;

CREATE VIEW public.market_stores AS
 SELECT s.id,s.store_name AS name,s.description,s.locality,s.city,s.state,s.pin_code AS "pinCode",
 s.address_line1 AS address,s.photo_urls AS photos,o.support_phone_e164 AS phone,o.support_email AS email,
 s.latitude,s.longitude,true AS verified
 FROM public.local_stores s JOIN public.organizations o ON o.id=s.organization_id
 WHERE s.is_active AND s.verification_status='approved' AND o.is_active AND o.verification_status='approved';
CREATE INDEX market_store_locality ON public.local_stores(lower(locality),id) WHERE is_active AND verification_status='approved';

REVOKE ALL ON public.market_verified_ratings,public.market_offer_stock,public.market_offers,public.market_offer_display,public.market_attribute_values,
 public.market_product_cards,public.market_stores FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.market_quote(uuid,numeric),public.market_normalize(text),public.market_index_product(uuid),
 public.market_index_change(),public.market_matching(text,text,jsonb,text) FROM PUBLIC,anon,authenticated;

-- The API and worker roles are provisioned by the deployment operator, consistent with identity.
DO $$
BEGIN
 IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT SELECT ON public.market_verified_ratings,public.market_categories,public.market_products,public.market_offer_stock,public.market_offers,public.market_offer_display,
   public.market_attribute_values,public.market_product_cards,public.market_stores,public.market_search_documents,
   public.vendors,public.vendor_skus,public.vendor_offers,public.price_tiers,public.product_variants,
   public.product_attribute_values,public.variant_attribute_values,public.measurement_units,public.product_attributes,
   public.category_attributes,public.attribute_options,public.product_revisions,public.catalog_review_history,
   public.inventories,public.inventory_movements,public.store_operating_hours,public.store_inventory_locations,public.product_media,
   public.search_synonyms,public.product_collections,public.collection_items,public.homepage_sections,public.banners,public.brands
  TO tailorpath_api;
  GRANT SELECT,INSERT,UPDATE ON public.inventory_locations TO tailorpath_api;
  GRANT SELECT,INSERT,DELETE ON public.wishlists,public.wishlist_items TO tailorpath_api;
  GRANT SELECT,INSERT,UPDATE,DELETE ON public.recently_viewed_products TO tailorpath_api;
  GRANT INSERT ON public.search_events TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.market_vendor(uuid,uuid,text),public.market_category_attributes(uuid),
   public.market_valid_attribute(text,uuid,text),public.market_save_product(uuid,uuid,uuid,jsonb,integer,text),
   public.market_review(uuid,uuid,uuid,text,text,integer,text),public.market_offer(uuid,uuid,uuid,jsonb,text),
   public.market_move_stock(uuid,uuid,uuid,jsonb,text),public.market_quote(uuid,numeric),public.market_normalize(text),
   public.market_matching(text,text,jsonb,text),public.market_category_is_public(uuid) TO tailorpath_api;
 END IF;
END $$;
