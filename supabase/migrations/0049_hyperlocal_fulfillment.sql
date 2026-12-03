ALTER TABLE public.checkout_sessions ADD COLUMN fulfillment_store_id uuid REFERENCES public.local_stores(id) ON DELETE RESTRICT;
CREATE INDEX commerce_branch_sessions ON public.checkout_sessions(fulfillment_store_id,state,id) WHERE fulfillment_store_id IS NOT NULL;
ALTER TABLE public.store_service_areas
 ADD COLUMN local_delivery_active boolean NOT NULL DEFAULT false,
 ADD COLUMN free_delivery_minor bigint CHECK(free_delivery_minor>=0),
 ADD COLUMN tax_bps integer NOT NULL DEFAULT 0 CHECK(tax_bps BETWEEN 0 AND 2800),
 ADD COLUMN max_weight_grams integer CHECK(max_weight_grams BETWEEN 1 AND 100000),
 ADD COLUMN max_edge_mm integer CHECK(max_edge_mm BETWEEN 1 AND 2500),
 ADD COLUMN max_active_orders integer NOT NULL DEFAULT 10 CHECK(max_active_orders BETWEEN 1 AND 1000),
 ADD CHECK (NOT local_delivery_active OR (max_weight_grams IS NOT NULL AND max_edge_mm IS NOT NULL));
ALTER TABLE public.local_stores ALTER COLUMN supports_click_and_collect SET DEFAULT false;

CREATE FUNCTION public.commerce_price_fulfillment(p_user uuid,p_cart uuid,p_address uuid,p_coupon text,p_selected uuid[],p_store uuid)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE address public.addresses; coupon public.coupons; lines jsonb; destination jsonb; result jsonb; branch public.market_stores; coverage public.store_service_areas;
 store_mode text:=CASE WHEN p_store IS NULL THEN NULL WHEN p_address IS NULL THEN 'pickup' ELSE 'local_delivery' END;
BEGIN
 IF p_store IS NOT NULL THEN
   SELECT s.* INTO branch FROM public.market_stores s JOIN public.local_stores l ON l.id=s.id
    WHERE s.id=p_store AND CASE store_mode WHEN 'pickup' THEN l.supports_click_and_collect ELSE l.supports_local_delivery END;
   IF NOT FOUND THEN RAISE EXCEPTION 'This branch does not offer the selected fulfillment method.' USING ERRCODE='TP413'; END IF;
 END IF;
 IF store_mode='pickup' THEN
   destination:=jsonb_build_object('recipient',branch.name,'phone',branch.phone,'line1',branch.address,
     'locality',branch.locality,'city',branch.city,'state',branch.state,'pin',branch."pinCode",'country','IN');
 ELSE
   SELECT * INTO address FROM public.addresses WHERE id=p_address AND user_id=p_user AND deleted_at IS NULL;
   IF NOT FOUND THEN RAISE EXCEPTION 'Choose a current delivery address.' USING ERRCODE='TP404'; END IF;
   destination:=jsonb_build_object('recipient',address.recipient_name,'phone',address.phone_e164,'line1',address.line1,
     'line2',address.line2,'locality',address.locality,'city',address.city,'state',address.state,'pin',address.pin_code,'country',address.country_code);
   IF store_mode='local_delivery' THEN
     SELECT * INTO coverage FROM public.store_service_areas WHERE store_id=p_store AND pin_code=address.pin_code AND local_delivery_active;
     IF NOT FOUND OR address.country_code<>'IN' THEN
       RAISE EXCEPTION 'Local delivery does not cover this PIN.' USING ERRCODE='TP413'; END IF;
     IF NOT COALESCE((SELECT public.geo_store_is_open(l.id,l.time_zone,clock_timestamp()) FROM public.local_stores l WHERE l.id=p_store),false) THEN
       RAISE EXCEPTION 'Local delivery can be ordered during configured branch opening hours.' USING ERRCODE='TP413'; END IF;
     IF (SELECT count(*) FROM public.checkout_sessions session
          JOIN public.orders o ON o.checkout_session_id=session.id JOIN public.vendor_orders v ON v.order_id=o.id
          WHERE session.fulfillment_store_id=p_store AND session.quote->'address'->>'pin'=address.pin_code
           AND v.status IN ('pending_payment','confirmed','processing','packed','shipped','out_for_delivery','delivery_failed'))
          >=coverage.max_active_orders THEN
       RAISE EXCEPTION 'Local delivery is at capacity for this PIN.' USING ERRCODE='TP413'; END IF;
   END IF;
 END IF;
 IF p_coupon IS NOT NULL THEN
   SELECT * INTO coupon FROM public.coupons c WHERE c.code=p_coupon AND c.is_active AND now()>=c.valid_from AND now()<c.valid_until
    AND (c.eligible_user_id IS NULL OR c.eligible_user_id=p_user);
   IF NOT FOUND OR (coupon.first_order_only AND EXISTS(SELECT 1 FROM public.orders WHERE user_id=p_user
      AND status NOT IN ('pending_payment','cancelled','exception'))) THEN
       RAISE EXCEPTION 'The selected coupon is unavailable.' USING ERRCODE='TP409';
   END IF;
 END IF;

 SELECT jsonb_agg(to_jsonb(raw) ORDER BY raw.offer_id) INTO lines FROM (
 SELECT ci.id AS line_id,vo.id AS offer_id,vo.vendor_id,vo.sku_id,vo.variant_id,v.title AS variant,
   p.id AS product_id,p.category_id,p.title,vo.seller_sku AS sku,vo.fulfillment_method,
   e.display_name AS seller,e.organization_id,ci.quantity,vo.sell_unit,v.inventory_unit,
   vo.is_wholesale,vo.cod_eligible,p.gst_rate_bps,p.hsn_code,
   CASE WHEN p.is_returnable THEN p.return_window_days ELSE 0 END AS return_days,
   vo.return_terms,COALESCE(vo.warranty_terms,p.warranty) AS warranty,
   q.price->>'unitPriceMinor' AS unit_price,q.price->>'inventoryQuantity' AS stock_quantity,q.price->>'subtotalMinor' AS gross
 FROM public.cart_items ci JOIN public.vendor_offers vo ON vo.id=ci.offer_id
 JOIN public.product_variants v ON v.id=vo.variant_id JOIN public.products p ON p.id=v.product_id
 JOIN public.vendors e ON e.id=vo.vendor_id
 LEFT JOIN LATERAL(SELECT public.commerce_offer_price(vo.id,ci.quantity) AS price OFFSET 0) q ON true
 WHERE ci.cart_id=p_cart AND NOT ci.saved_for_later AND (p_selected IS NULL OR ci.id=ANY(p_selected))
 ) raw;
 IF lines IS NULL OR (p_selected IS NOT NULL AND cardinality(p_selected)<>jsonb_array_length(lines)) THEN
   RAISE EXCEPTION 'Select available items from your cart.' USING ERRCODE='TP409';
 END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(lines) l WHERE l->>'gross' IS NULL OR (l->>'gross')::numeric<=0) THEN
   RAISE EXCEPTION 'An offer or quantity has changed. Review your cart.' USING ERRCODE='TP409';
 END IF;

 WITH items AS MATERIALIZED (
   SELECT l.*, l.gross::bigint AS inclusive, l.stock_quantity::numeric AS stock,
    (coupon.id IS NOT NULL AND (coupon.vendor_id IS NULL OR coupon.vendor_id=l.vendor_id)
     AND (coupon.product_id IS NULL OR coupon.product_id=l.product_id)
     AND (coupon.category_id IS NULL OR EXISTS(SELECT 1 FROM public.market_categories c
           WHERE c.id=l.category_id AND coupon.category_id=ANY(c.path_ids)))
     AND (coupon.wholesale_eligible OR NOT l.is_wholesale)) AS eligible
   FROM jsonb_to_recordset(lines) AS l(line_id uuid,offer_id uuid,vendor_id uuid,sku_id uuid,variant_id uuid,variant text,
     product_id uuid,category_id uuid,title text,sku text,fulfillment_method text,seller text,organization_id uuid,quantity numeric,
     sell_unit text,inventory_unit text,is_wholesale boolean,cod_eligible boolean,gst_rate_bps int,hsn_code text,
     return_days int,return_terms text,warranty text,unit_price text,stock_quantity text,gross text)
 ), required AS (
   SELECT vendor_id,sku_id,sum(stock) AS quantity FROM items GROUP BY vendor_id,sku_id
 ), vendors AS (
   SELECT vendor_id, bool_and(cod_eligible) AS can_cod,bool_and(eligible) AS all_eligible,
     sum(inclusive)::bigint AS gross FROM items GROUP BY vendor_id
 ), delivery AS MATERIALIZED (
   SELECT v.vendor_id,v.all_eligible,v.can_cod,v.gross,rate.id AS rate_id,rate.location_id,rate.label,
    rate.shipping_minor,rate.shipping_tax_bps,rate.cod_allowed,rate.cod_limit_minor
   FROM vendors v LEFT JOIN LATERAL(
     SELECT r.id,r.location_id,r.label,r.shipping_minor,r.shipping_tax_bps,r.cod_allowed,r.cod_limit_minor FROM public.commerce_delivery_rates r JOIN public.inventory_locations loc ON loc.id=r.location_id
       AND loc.vendor_id=v.vendor_id AND loc.is_active
     WHERE p_store IS NULL AND r.active AND r.destination_pin=address.pin_code
       AND NOT EXISTS(SELECT 1 FROM items x WHERE x.vendor_id=v.vendor_id AND x.fulfillment_method='pickup')
       AND NOT EXISTS(SELECT 1 FROM required n LEFT JOIN public.inventories i ON i.location_id=loc.id AND i.sku_id=n.sku_id
         WHERE n.vendor_id=v.vendor_id AND COALESCE(i.sellable_qty,0)<n.quantity)
     UNION ALL
     SELECT branch.id,loc.id,CASE store_mode WHEN 'pickup' THEN 'Store pickup' ELSE 'Store-managed local delivery' END,
       CASE WHEN store_mode='pickup' OR v.gross>=coverage.free_delivery_minor THEN 0::bigint ELSE coverage.delivery_fee_minor END,
       COALESCE(coverage.tax_bps,0),false,NULL::bigint
     FROM public.store_inventory_locations m
     JOIN public.inventory_locations loc ON loc.id=m.location_id AND loc.is_active AND loc.kind='store'
     JOIN public.vendors seller ON seller.id=loc.vendor_id AND seller.id=v.vendor_id
     JOIN public.local_stores s ON s.id=m.store_id AND s.organization_id=seller.organization_id
     WHERE p_store IS NOT NULL AND m.store_id=p_store
       AND NOT EXISTS(SELECT 1 FROM items x WHERE x.vendor_id=v.vendor_id
         AND ((store_mode='pickup' AND x.fulfillment_method='shipping') OR (store_mode='local_delivery' AND x.fulfillment_method='pickup')))
       AND (store_mode='pickup' OR (
         v.gross>=coverage.min_order_minor AND
         (SELECT SUM(pv.weight_grams*x.stock) FROM items x JOIN public.product_variants pv ON pv.id=x.variant_id
           WHERE x.vendor_id=v.vendor_id)<=coverage.max_weight_grams AND
         NOT EXISTS(SELECT 1 FROM items x JOIN public.product_variants pv ON pv.id=x.variant_id
           WHERE x.vendor_id=v.vendor_id AND (pv.weight_grams IS NULL OR pv.weight_grams<=0 OR NOT (
              CASE WHEN jsonb_typeof(pv.dimensions_mm->'length')='number' AND jsonb_typeof(pv.dimensions_mm->'width')='number'
                 AND jsonb_typeof(pv.dimensions_mm->'height')='number'
                THEN (pv.dimensions_mm->>'length')::numeric BETWEEN 1 AND coverage.max_edge_mm
                 AND (pv.dimensions_mm->>'width')::numeric BETWEEN 1 AND coverage.max_edge_mm
                 AND (pv.dimensions_mm->>'height')::numeric BETWEEN 1 AND coverage.max_edge_mm ELSE false END))))
       )
       AND NOT EXISTS(SELECT 1 FROM required n LEFT JOIN public.inventories i ON i.location_id=loc.id AND i.sku_id=n.sku_id
         WHERE n.vendor_id=v.vendor_id AND COALESCE(i.sellable_qty,0)<n.quantity)
     ORDER BY shipping_minor,id,location_id LIMIT 1
   ) rate ON true
 ), totals AS (
   SELECT SUM(inclusive)::bigint AS subtotal,COALESCE(SUM(inclusive) FILTER(WHERE eligible),0)::bigint AS eligible_gross,
    COALESCE(SUM(quantity) FILTER(WHERE eligible),0) AS eligible_qty FROM items
 ), discount AS (
   SELECT *, CASE WHEN coupon.id IS NULL THEN 0 WHEN coupon.discount_type='free_shipping' THEN 0
      ELSE LEAST(eligible_gross,COALESCE(coupon.max_discount_minor,eligible_gross),
       CASE WHEN coupon.discount_type='flat_minor' THEN coupon.discount_value
         ELSE round(eligible_gross::numeric*LEAST(coupon.discount_value,10000)/10000)::bigint END) END AS coupon_discount
   FROM totals
 ), allocation_base AS (
   SELECT i.*,d.rate_id,d.location_id,d.label,d.shipping_tax_bps,
    COALESCE(d.shipping_minor,0) AS base_shipping,
    CASE WHEN coupon.discount_type='free_shipping' AND d.all_eligible THEN 0 ELSE COALESCE(d.shipping_minor,0) END AS shipping,
    d.can_cod AND d.cod_allowed AND (d.cod_limit_minor IS NULL OR d.gross+d.shipping_minor<=d.cod_limit_minor) AS can_cod,
    SUM(i.inclusive) OVER (PARTITION BY i.vendor_id ORDER BY i.offer_id) AS vendor_running,
    SUM(CASE WHEN i.eligible THEN i.inclusive ELSE 0 END) OVER(ORDER BY i.offer_id) AS coupon_running,
    d.gross AS vendor_gross,dc.coupon_discount,dc.eligible_gross
   FROM items i JOIN delivery d USING(vendor_id) CROSS JOIN discount dc
 ), allocated AS (
   SELECT *,
    CASE WHEN eligible AND eligible_gross>0 THEN
      (floor(coupon_discount*coupon_running/eligible_gross)-floor(coupon_discount*(coupon_running-inclusive)/eligible_gross))::bigint
      ELSE 0 END AS discount_minor,
    (floor(shipping*vendor_running/vendor_gross)-floor(shipping*(vendor_running-inclusive)/vendor_gross))::bigint AS shipping_minor
   FROM allocation_base
 ), final_lines AS (
   SELECT a.*,inv.id AS inventory_id,
    round((inclusive-discount_minor)::numeric*gst_rate_bps/(10000+gst_rate_bps))::bigint+
    round(shipping_minor::numeric*shipping_tax_bps/(10000+shipping_tax_bps))::bigint AS tax_minor
   FROM allocated a LEFT JOIN public.inventories inv ON inv.location_id=a.location_id AND inv.sku_id=a.sku_id
 )
 SELECT jsonb_build_object(
   'address',destination,'couponId',coupon.id,'couponCode',coupon.code,'subtotalMinor',dc.subtotal::text,
   'discountMinor',dc.coupon_discount::text,'shippingMinor',SUM(f.shipping_minor)::text,'taxMinor',SUM(f.tax_minor)::text,
   'totalMinor',SUM(f.inclusive-f.discount_minor+f.shipping_minor)::text,'currency','INR',
   'canCod',COALESCE(bool_and(f.can_cod),false),'serviceable',bool_and(f.rate_id IS NOT NULL),
   'couponValid',coupon.id IS NULL OR (dc.eligible_gross>=coupon.min_order_minor AND dc.eligible_gross>0
      AND (coupon.minimum_quantity IS NULL OR dc.eligible_qty>=coupon.minimum_quantity)
      AND (coupon.discount_type<>'free_shipping' OR EXISTS(SELECT 1 FROM delivery WHERE all_eligible AND shipping_minor>0))),
   'couponBenefitMinor',(dc.coupon_discount+COALESCE((SELECT sum(shipping_minor) FROM delivery
       WHERE coupon.discount_type='free_shipping' AND all_eligible),0))::text,
   'lines',jsonb_agg((to_jsonb(f)-'coupon_running'-'vendor_running'-'eligible_gross'-'coupon_discount'-'vendor_gross'-'stock'
       -'base_shipping'-'shipping'-'eligible'-'gross'-'tax_minor'-'shipping_minor'-'discount_minor'-'inclusive')
      ||jsonb_build_object('subtotalMinor',f.inclusive::text,'discountMinor',f.discount_minor::text,'shippingMinor',f.shipping_minor::text,
        'taxMinor',f.tax_minor::text,'taxableMinor',(f.inclusive-f.discount_minor+f.shipping_minor-f.tax_minor)::text,
        'totalMinor',(f.inclusive-f.discount_minor+f.shipping_minor)::text) ORDER BY f.offer_id))
 INTO result FROM final_lines f CROSS JOIN discount dc GROUP BY dc.subtotal,dc.coupon_discount,dc.eligible_gross,dc.eligible_qty;

 IF NOT (result->>'serviceable')::boolean THEN
   IF p_store IS NOT NULL THEN
     RAISE EXCEPTION 'The items do not qualify for the selected branch fulfillment.' USING ERRCODE='TP413';
   END IF;
   RAISE EXCEPTION 'No configured delivery option can supply the selected quantities at this PIN.' USING ERRCODE='TP413';
 END IF;
 IF NOT (result->>'couponValid')::boolean THEN
   RAISE EXCEPTION 'The cart does not meet the coupon conditions.' USING ERRCODE='TP409';
 END IF;
 IF (result->>'totalMinor')::numeric<=0 OR (result->>'totalMinor')::numeric>999999999999
 THEN RAISE EXCEPTION 'This order amount is outside supported checkout limits.' USING ERRCODE='TP409'; END IF;
 RETURN (result-'couponValid'-'serviceable')||jsonb_build_object('selected',to_jsonb(p_selected))||
   CASE WHEN p_store IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('fulfillment',store_mode,'storeId',p_store) END;
END $$;

CREATE OR REPLACE FUNCTION public.commerce_price_checkout(p_user uuid,p_cart uuid,p_address uuid,p_coupon text,p_selected uuid[] DEFAULT NULL)
RETURNS jsonb LANGUAGE sql SET search_path=pg_catalog,public AS $$
 SELECT public.commerce_price_fulfillment(p_user,p_cart,p_address,p_coupon,p_selected,NULL)
$$;

CREATE TABLE public.store_pickup_windows (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),store_id uuid NOT NULL REFERENCES public.local_stores(id) ON DELETE RESTRICT,
 starts_at timestamptz NOT NULL,ends_at timestamptz NOT NULL,capacity int NOT NULL CHECK(capacity BETWEEN 1 AND 200),
 active boolean NOT NULL DEFAULT true,CHECK(ends_at>starts_at AND ends_at<=starts_at+interval '24 hours'),UNIQUE(store_id,starts_at,ends_at)
);
CREATE INDEX store_pickup_windows_upcoming ON public.store_pickup_windows(store_id,starts_at,id) WHERE active;
ALTER TABLE public.store_pickup_windows ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.store_pickup_windows FROM PUBLIC,anon,authenticated;

CREATE TABLE public.store_pickups (
 vendor_order_id uuid PRIMARY KEY REFERENCES public.vendor_orders(id) ON DELETE RESTRICT,
 window_id uuid REFERENCES public.store_pickup_windows(id) ON DELETE RESTRICT,
 starts_at timestamptz,deadline timestamptz NOT NULL,arrival_at timestamptz, code_hash text, code_expires_at timestamptz,
 attempts smallint NOT NULL DEFAULT 0 CHECK(attempts BETWEEN 0 AND 5),
 collected_at timestamptz, expired_at timestamptz,
 CHECK((code_hash IS NULL)=(code_expires_at IS NULL)),
 CHECK(collected_at IS NULL OR expired_at IS NULL)
);
ALTER TABLE public.store_pickups ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.store_pickups FROM PUBLIC,anon,authenticated;

CREATE INDEX store_pickups_windows ON public.store_pickups(window_id,vendor_order_id) WHERE window_id IS NOT NULL;

CREATE FUNCTION public.commerce_used_pickup_capacity(p_window uuid) RETURNS bigint
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT count(*) FROM public.store_pickups a JOIN public.vendor_orders v ON v.id=a.vendor_order_id
 WHERE a.window_id=p_window AND v.status IN ('pending_payment','confirmed','processing','ready_for_pickup','delivered')
$$;

CREATE FUNCTION public.commerce_pickup_window_snapshot(p_store uuid,p_window uuid,p_buffer int) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,public AS $$
DECLARE available_window public.store_pickup_windows;
BEGIN
 IF p_window IS NULL THEN RETURN '{}'::jsonb; END IF;
 SELECT * INTO available_window FROM public.store_pickup_windows
  WHERE id=p_window AND store_id=p_store AND active AND ends_at>now()+make_interval(mins=>p_buffer);
 IF NOT FOUND OR public.commerce_used_pickup_capacity(p_window)>=available_window.capacity THEN
   RAISE EXCEPTION 'The pickup window is full, changed or expired. Choose an available window.' USING ERRCODE='TP409'; END IF;
 RETURN jsonb_build_object('pickupWindowId',available_window.id,'pickupStartsAt',available_window.starts_at,'pickupEndsAt',available_window.ends_at);
END $$;

CREATE FUNCTION public.commerce_admin_pickup_window(p_actor uuid,p_store uuid,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE branch public.local_stores; window_record public.store_pickup_windows;
 starts timestamptz:=(p->>'startsAt')::timestamptz; ends timestamptz:=(p->>'endsAt')::timestamptz;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'commerce.operations') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO branch FROM public.local_stores WHERE id=p_store AND supports_click_and_collect FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF ends<=clock_timestamp() OR ends<=starts OR ends>starts+interval '24 hours'
    OR NOT COALESCE(public.geo_store_is_open(branch.id,branch.time_zone,ends-interval '1 second'),false)
    OR EXISTS(SELECT 1 FROM generate_series(starts,ends-interval '1 second',interval '1 minute') checked(slot)
       WHERE NOT COALESCE(public.geo_store_is_open(branch.id,branch.time_zone,checked.slot),false)) THEN
   RAISE EXCEPTION 'Choose a future pickup window within the branch opening hours.' USING ERRCODE='22023'; END IF;
 IF EXISTS(SELECT 1 FROM public.store_pickup_windows existing WHERE existing.store_id=p_store AND existing.active
      AND existing.starts_at<ends AND existing.ends_at>starts AND (existing.starts_at,existing.ends_at)<>(starts,ends)) THEN
   RAISE EXCEPTION 'This pickup window overlaps another open window.' USING ERRCODE='TP409'; END IF;
 INSERT INTO public.store_pickup_windows(store_id,starts_at,ends_at,capacity,active)
 VALUES(p_store,starts,ends,(p->>'capacity')::int,(p->>'active')::boolean)
 ON CONFLICT(store_id,starts_at,ends_at) DO UPDATE SET capacity=EXCLUDED.capacity,active=EXCLUDED.active
 RETURNING * INTO window_record;
 PERFORM public.identity_audit(p_actor,'commerce.pickup.window_configured','store_pickup_window',window_record.id,p_request);
 RETURN jsonb_build_object('id',window_record.id);
END $$;

CREATE FUNCTION public.commerce_create_branch_checkout(p_user uuid,p_key uuid,p_store uuid,p_selected uuid[],p_address uuid,p_window uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE c public.carts; result jsonb; snapshot jsonb; session_id uuid; scope text:='commerce.branch.create';
BEGIN
 result:=public.commerce_begin_command(p_user,scope,p_key,jsonb_build_object('store',p_store,'selected',p_selected,'address',p_address,'windowId',p_window));
 IF result IS NOT NULL THEN RETURN public.commerce_checkout_state(p_user,(result->>'id')::uuid); END IF;
 SELECT * INTO c FROM public.carts WHERE user_id=p_user FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Your cart is empty.' USING ERRCODE='TP409'; END IF;
 IF p_address IS NOT NULL AND p_window IS NOT NULL THEN RAISE invalid_parameter_value; END IF;
 snapshot:=public.commerce_price_fulfillment(p_user,c.id,p_address,c.applied_coupon_code,p_selected,p_store)||
   public.commerce_pickup_window_snapshot(p_store,p_window,15);
 INSERT INTO public.checkout_sessions(customer_id,cart_id,cart_version,fulfillment_store_id,address_id,quote,quote_token,expires_at)
 VALUES(p_user,c.id,c.version,p_store,p_address,snapshot,encode(sha256(convert_to(snapshot::text,'UTF8')),'hex'),
   now()+interval '15 minutes') RETURNING id INTO session_id;
 result:=public.commerce_checkout_state(p_user,session_id);
 RETURN public.commerce_end_command(p_user,scope,p_key,result);
END $$;

CREATE FUNCTION public.commerce_create_pickup_checkout(p_user uuid,p_key uuid,p_store uuid,p_selected uuid[])
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT public.commerce_create_branch_checkout(p_user,p_key,p_store,p_selected,NULL)
$$;

CREATE OR REPLACE FUNCTION public.commerce_confirm_checkout(p_user uuid,p_id uuid,p_key uuid,p_token text,p_method text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE checkout public.checkout_sessions; cart public.carts; snapshot jsonb; result jsonb; order_id_value uuid;
 scope text:='commerce.checkout.confirm'; line jsonb; needs record; child uuid; payment uuid; deadline timestamptz;
BEGIN
 result:=public.commerce_begin_command(p_user,scope,p_key,jsonb_build_object('checkout',p_id,'token',p_token,'method',p_method));
 IF result IS NOT NULL THEN RETURN public.commerce_checkout_state(p_user,p_id); END IF;
 SELECT * INTO checkout FROM public.checkout_sessions WHERE id=p_id AND customer_id=p_user FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF checkout.state IN ('awaiting_payment','confirmed') THEN
   IF NOT EXISTS(SELECT 1 FROM public.orders o WHERE o.checkout_session_id=p_id AND o.payment_method=p_method)
   THEN RAISE EXCEPTION 'This checkout uses a different payment method.' USING ERRCODE='TP409'; END IF;
   RETURN public.commerce_end_command(p_user,scope,p_key,public.commerce_checkout_state(p_user,p_id));
 END IF;
 IF p_method NOT IN ('online','cod') OR checkout.state<>'quoted' OR checkout.expires_at<=clock_timestamp()
    OR checkout.quote_token<>p_token
 THEN RAISE EXCEPTION 'Refresh and confirm your checkout quote again.' USING ERRCODE='TP409'; END IF;

 SELECT * INTO cart FROM public.carts WHERE id=checkout.cart_id AND user_id=p_user FOR UPDATE;
 IF cart.version<>checkout.cart_version OR (checkout.address_id IS NULL AND checkout.fulfillment_store_id IS NULL)
  OR EXISTS(SELECT 1 FROM public.checkout_sessions WHERE customer_id=p_user AND state='awaiting_payment')
 THEN RAISE EXCEPTION 'The cart changed or another payment is pending.' USING ERRCODE='TP409'; END IF;
 -- Freeze offer data before the final comparison. Inventory writes acquire balance locks in location order.
 PERFORM 1 FROM public.vendor_offers o WHERE o.id IN
  (SELECT (l->>'offer_id')::uuid FROM jsonb_array_elements(checkout.quote->'lines') l) ORDER BY o.id FOR SHARE;
 IF checkout.fulfillment_store_id IS NOT NULL THEN
   PERFORM 1 FROM public.local_stores s JOIN public.organizations o ON o.id=s.organization_id
     WHERE s.id=checkout.fulfillment_store_id FOR UPDATE OF s FOR SHARE OF o;
   IF checkout.address_id IS NOT NULL THEN
     PERFORM 1 FROM public.store_service_areas a JOIN public.addresses b ON b.pin_code=a.pin_code
       WHERE a.store_id=checkout.fulfillment_store_id AND b.id=checkout.address_id AND b.user_id=p_user FOR SHARE OF a,b;
   END IF;
   PERFORM 1 FROM public.store_inventory_locations m JOIN public.inventory_locations l ON l.id=m.location_id
    WHERE m.store_id=checkout.fulfillment_store_id ORDER BY l.id FOR SHARE OF m,l;
 END IF;
 snapshot:=public.commerce_price_fulfillment(p_user,cart.id,checkout.address_id,cart.applied_coupon_code,
   CASE WHEN jsonb_typeof(checkout.quote->'selected')='array' THEN
     ARRAY(SELECT value::uuid FROM jsonb_array_elements_text(checkout.quote->'selected')) ELSE NULL END,checkout.fulfillment_store_id)||
   public.commerce_pickup_window_snapshot(checkout.fulfillment_store_id,(checkout.quote->>'pickupWindowId')::uuid,15);
 IF snapshot IS DISTINCT FROM checkout.quote THEN
   RAISE EXCEPTION 'Pricing, available delivery or address changed. Review a new quote.' USING ERRCODE='TP409';
 END IF;
 IF p_method='cod' AND NOT (snapshot->>'canCod')::boolean THEN
   RAISE EXCEPTION 'Cash on delivery is unavailable for this order.' USING ERRCODE='TP409';
 END IF;
 IF (snapshot->>'totalMinor')::bigint<=0 THEN
   RAISE EXCEPTION 'Zero-total marketplace orders require an independently approved payment arrangement.' USING ERRCODE='TP409';
 END IF;
 IF p_method='online' AND (snapshot->>'totalMinor')::bigint>9007199254740991 THEN
   RAISE EXCEPTION 'This order exceeds the payment interoperability limit.' USING ERRCODE='TP409';
 END IF;
 PERFORM public.commerce_coupon_reserve(p_user,p_id,snapshot);
 PERFORM 1 FROM public.inventories i WHERE i.id IN
   (SELECT (l->>'inventory_id')::uuid FROM jsonb_array_elements(snapshot->'lines') l)
 ORDER BY i.location_id,i.id FOR UPDATE;

 deadline:=clock_timestamp()+interval '15 minutes';
 INSERT INTO public.orders(user_id,checkout_session_id,status,payment_method,subtotal_minor,discount_minor,shipping_minor,
    tax_minor,total_minor,coupon_code,shipping_address_snapshot,placed_at)
 VALUES(p_user,p_id,CASE WHEN p_method='cod' THEN 'confirmed' ELSE 'pending_payment' END,p_method,
   (snapshot->>'subtotalMinor')::bigint,(snapshot->>'discountMinor')::bigint,(snapshot->>'shippingMinor')::bigint,
   (snapshot->>'taxMinor')::bigint,(snapshot->>'totalMinor')::bigint,snapshot->>'couponCode',snapshot->'address',
   CASE WHEN p_method='cod' THEN now() END) RETURNING id INTO order_id_value;

 FOR needs IN SELECT (l->>'inventory_id')::uuid AS stock_id,SUM((l->>'stock_quantity')::numeric) AS quantity
   FROM jsonb_array_elements(snapshot->'lines') l GROUP BY 1 ORDER BY 1
 LOOP
   UPDATE public.inventories i SET reserved_qty=i.reserved_qty+needs.quantity,version=i.version+1
    WHERE i.id=needs.stock_id AND i.sellable_qty>=needs.quantity;
   IF NOT FOUND THEN RAISE EXCEPTION 'Stock changed while preparing this order.' USING ERRCODE='TP411'; END IF;
   INSERT INTO public.inventory_reservations(inventory_id,order_id,checkout_session_id,quantity,expires_at,status)
    VALUES(needs.stock_id,order_id_value,p_id,needs.quantity,deadline,'active');
   PERFORM public.commerce_record_movement(needs.stock_id,'reserve',-needs.quantity,order_id_value,p_user);
 END LOOP;

 INSERT INTO public.vendor_orders(order_id,vendor_id,status,subtotal_minor,discount_minor,shipping_minor,tax_minor,total_minor,delivery_snapshot)
 SELECT order_id_value,(l->>'vendor_id')::uuid,CASE WHEN p_method='cod' THEN 'confirmed' ELSE 'pending_payment' END,
   SUM((l->>'subtotalMinor')::bigint),SUM((l->>'discountMinor')::bigint),SUM((l->>'shippingMinor')::bigint),
   SUM((l->>'taxMinor')::bigint),SUM((l->>'totalMinor')::bigint),
   jsonb_build_object('rateId',l->>'rate_id','locationId',l->>'location_id','label',l->>'label','seller',l->>'seller')||
     CASE WHEN checkout.fulfillment_store_id IS NULL THEN '{}'::jsonb ELSE
       jsonb_build_object('method',snapshot->>'fulfillment','storeId',checkout.fulfillment_store_id) END
 FROM jsonb_array_elements(snapshot->'lines') l GROUP BY l->>'vendor_id',l->>'rate_id',l->>'location_id',l->>'label',l->>'seller';
 IF snapshot->>'pickupWindowId' IS NOT NULL THEN
   INSERT INTO public.store_pickups(vendor_order_id,window_id,starts_at,deadline) SELECT v.id,
     (snapshot->>'pickupWindowId')::uuid,(snapshot->>'pickupStartsAt')::timestamptz,(snapshot->>'pickupEndsAt')::timestamptz
     FROM public.vendor_orders v WHERE v.order_id=order_id_value;
   INSERT INTO public.background_jobs(job_type,payload,run_after) SELECT 'commerce.pickup_expire',
     jsonb_build_object('vendorOrderId',v.id),(snapshot->>'pickupEndsAt')::timestamptz FROM public.vendor_orders v WHERE v.order_id=order_id_value;
 END IF;
 FOR line IN SELECT value FROM jsonb_array_elements(snapshot->'lines') LOOP
   SELECT id INTO child FROM public.vendor_orders WHERE order_id=order_id_value AND vendor_id=(line->>'vendor_id')::uuid;
   INSERT INTO public.order_items(order_id,vendor_order_id,offer_id,variant_id,title_snapshot,sku_snapshot,quantity,unit_price_minor,
      tax_rate_bps,tax_minor,line_total_minor,commerce_snapshot,inventory_id,stock_quantity)
   VALUES(order_id_value,child,(line->>'offer_id')::uuid,(line->>'variant_id')::uuid,line->>'title',line->>'sku',
    (line->>'quantity')::numeric,(line->>'unit_price')::bigint,(line->>'gst_rate_bps')::int,(line->>'taxMinor')::bigint,
    (line->>'totalMinor')::bigint,line,(line->>'inventory_id')::uuid,(line->>'stock_quantity')::numeric);
 END LOOP;
 INSERT INTO public.payments(payer_user_id,source_domain,source_id,provider,amount_minor,status,intent_state)
 VALUES(p_user,'product_order',order_id_value,CASE WHEN p_method='cod' THEN 'cash_on_delivery' ELSE 'razorpay' END,
    (snapshot->>'totalMinor')::bigint,CASE WHEN p_method='cod' THEN 'pending' ELSE 'created' END,
    CASE WHEN p_method='cod' THEN NULL ELSE 'queued' END) RETURNING id INTO payment;
 UPDATE public.checkout_sessions SET state=CASE WHEN p_method='cod' THEN 'confirmed' ELSE 'awaiting_payment' END,
  expires_at=deadline WHERE id=p_id;
 INSERT INTO public.order_status_history(order_id,to_status,actor_id)
 VALUES(order_id_value,CASE WHEN p_method='cod' THEN 'confirmed' ELSE 'pending_payment' END,p_user);
 IF p_method='online' THEN
   INSERT INTO public.background_jobs(job_type,payload) VALUES('commerce.payment_intent',jsonb_build_object('paymentId',payment));
   INSERT INTO public.background_jobs(job_type,payload,run_after) VALUES('commerce.expire',jsonb_build_object('checkoutId',p_id),deadline);
 ELSE
   INSERT INTO public.coupon_redemptions(coupon_id,user_id,order_id,discount_applied_minor)
    SELECT coupon_id,p_user,order_id_value,discount_minor FROM public.commerce_coupon_holds WHERE checkout_id=p_id;
   UPDATE public.commerce_coupon_holds SET state='redeemed' WHERE checkout_id=p_id;
   DELETE FROM public.cart_items ci WHERE ci.cart_id=cart.id AND ci.id IN
      (SELECT (l->>'line_id')::uuid FROM jsonb_array_elements(snapshot->'lines') l);
   UPDATE public.carts SET version=version+1,applied_coupon_code=NULL WHERE id=cart.id;
   PERFORM public.commerce_notify_order(order_id_value,'commerce.order.confirmed','Order confirmed','Payment is due on delivery.');
 END IF;
 RETURN public.commerce_end_command(p_user,scope,p_key,public.commerce_checkout_state(p_user,p_id));
END $$;

CREATE OR REPLACE FUNCTION public.commerce_fulfill_order(p_actor uuid,p_org uuid,p_child uuid,p_action text,p_payload jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE child public.vendor_orders; parent public.orders; vendor uuid; next_status text; line record; shipment_id uuid;
BEGIN
 IF p_action='customer-received' THEN
   IF p_org IS NOT NULL OR p_actor IS NULL THEN RAISE insufficient_privilege; END IF;
 ELSIF p_org IS NULL THEN
   IF NOT public.identity_has_permission(p_actor,'commerce.operations') THEN RAISE insufficient_privilege; END IF;
 ELSIF p_action IN ('delivered','delivery-failed','out-for-delivery','rto') THEN
   RAISE insufficient_privilege;
 ELSE vendor:=public.market_vendor(p_actor,p_org,'commerce.fulfill');
 END IF;
 SELECT * INTO child FROM public.vendor_orders WHERE id=p_child AND (vendor IS NULL OR vendor_id=vendor);
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO parent FROM public.orders WHERE id=child.order_id AND checkout_session_id IS NOT NULL
   AND (p_action<>'customer-received' OR user_id=p_actor) FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO child FROM public.vendor_orders WHERE id=p_child FOR UPDATE;
 IF child.delivery_snapshot->>'method'='pickup' AND p_action<>'process' THEN
   RAISE EXCEPTION 'This order must use the store pickup workflow.' USING ERRCODE='TP409';
 END IF;
 IF p_action='customer-received' THEN
   IF child.delivery_snapshot->>'method' IS DISTINCT FROM 'local_delivery' THEN RETURN NULL; END IF;
   IF child.status='delivered' THEN RETURN jsonb_build_object('id',p_child,'status','delivered'); END IF;
   IF child.status NOT IN ('shipped','out_for_delivery') THEN
     RAISE EXCEPTION 'The order is not out for delivery.' USING ERRCODE='TP409'; END IF;
   p_action:='delivered';
 ELSIF child.delivery_snapshot->>'method'='local_delivery' THEN
   IF p_action IN ('delivered','ready') THEN
     RAISE EXCEPTION 'Use customer-confirmed local delivery.' USING ERRCODE='TP409'; END IF;
   IF p_action='ship' THEN
      p_payload:=jsonb_build_object('tracking',child.vendor_order_number,'carrier','Store-managed delivery','reason','Branch recorded local dispatch');
   END IF;
 END IF;
 next_status:=CASE WHEN child.status='confirmed' AND p_action='process' THEN 'processing'
   WHEN child.status IN ('confirmed','processing') AND p_action='pack' THEN 'packed'
   WHEN child.status='packed' AND p_action='ready' THEN 'ready_for_pickup'
   WHEN child.status IN ('packed','ready_for_pickup') AND p_action='ship' THEN 'shipped'
   WHEN child.status='shipped' AND p_action='out-for-delivery' THEN 'out_for_delivery'
   WHEN child.status IN ('shipped','out_for_delivery','delivery_failed') AND p_action='delivered' THEN 'delivered'
   WHEN child.status IN ('shipped','out_for_delivery') AND p_action='delivery-failed' THEN 'delivery_failed'
   WHEN child.status IN ('shipped','out_for_delivery','delivery_failed') AND p_action='rto' THEN 'returned_to_origin' END;
 IF next_status IS NULL THEN RAISE EXCEPTION 'This fulfillment transition is unavailable.' USING ERRCODE='TP409'; END IF;
 IF p_action='ship' THEN
   IF NULLIF(p_payload->>'tracking','') IS NULL OR NULLIF(p_payload->>'carrier','') IS NULL THEN
     RAISE EXCEPTION 'Enter the real carrier and tracking number.' USING ERRCODE='22023'; END IF;
   INSERT INTO public.shipments(vendor_order_id,carrier_code,tracking_number,carrier_url,status)
    VALUES(p_child,p_payload->>'carrier',p_payload->>'tracking',p_payload->>'trackingUrl','picked_up') RETURNING id INTO shipment_id;
   FOR line IN SELECT r.id,r.inventory_id,r.quantity FROM public.inventory_reservations r
     JOIN public.inventories i ON i.id=r.inventory_id JOIN public.vendor_orders c ON c.vendor_id=i.vendor_id
     WHERE r.order_id=parent.id AND c.id=p_child AND r.status='active'
     ORDER BY i.location_id,i.id FOR UPDATE OF i
   LOOP
     UPDATE public.inventories i SET available_qty=i.available_qty-line.quantity,reserved_qty=i.reserved_qty-line.quantity,version=i.version+1
       WHERE i.id=line.inventory_id AND i.reserved_qty>=line.quantity;
     IF NOT FOUND THEN RAISE EXCEPTION 'A stock hold requires reconciliation before dispatch.' USING ERRCODE='TP409'; END IF;
     UPDATE public.inventory_reservations SET status='committed' WHERE id=line.id;
     PERFORM public.commerce_record_movement(line.inventory_id,'commit_sale',-line.quantity,parent.id,p_actor);
   END LOOP;
 ELSIF p_action IN ('delivered','out-for-delivery','delivery-failed','rto') THEN
   UPDATE public.shipments SET status=CASE p_action WHEN 'delivered' THEN 'delivered' WHEN 'out-for-delivery' THEN 'out_for_delivery'
      WHEN 'rto' THEN 'rto_delivered' ELSE 'failed' END,delivered_at=CASE WHEN p_action='delivered' THEN now() END
    WHERE vendor_order_id=p_child RETURNING id INTO shipment_id;
 END IF;
 IF shipment_id IS NOT NULL THEN
   INSERT INTO public.shipment_events(shipment_id,event_code,description,occurred_at)
   VALUES(shipment_id,p_action,p_payload->>'reason',now());
 END IF;
 UPDATE public.vendor_orders SET status=next_status,package_snapshot=CASE WHEN p_action='pack' THEN p_payload-'reason' ELSE package_snapshot END,
   delivered_at=CASE WHEN p_action='delivered' THEN now() ELSE delivered_at END WHERE id=p_child;
 INSERT INTO public.order_status_history(order_id,vendor_order_id,from_status,to_status,actor_id,notes)
 VALUES(parent.id,p_child,child.status,next_status,p_actor,p_payload->>'reason');
 PERFORM public.commerce_refresh_order_state(parent.id);
 PERFORM public.identity_audit(p_actor,'commerce.fulfillment.'||next_status,'vendor_order',p_child,p_request);
 PERFORM public.commerce_notify_order(parent.id,'commerce.fulfillment.'||next_status,'Order status updated',
   'Open your order to see the latest fulfillment status.');
 RETURN jsonb_build_object('id',p_child,'status',next_status,'shipmentId',shipment_id);
END $$;

CREATE FUNCTION public.commerce_store_pickup(p_actor uuid,p_org uuid,p_child uuid,p_action text,p_hash text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE child public.vendor_orders; parent public.orders; pickup public.store_pickups; line record;
 seller uuid; refund uuid; charge uuid; ready_until timestamptz;
BEGIN
 IF p_action NOT IN ('ready','issue','collect','expire','arrival') THEN RAISE insufficient_privilege; END IF;
 IF p_action IN ('ready','collect') THEN seller:=public.market_vendor(p_actor,p_org,'commerce.fulfill'); END IF;
 SELECT * INTO child FROM public.vendor_orders WHERE id=p_child AND delivery_snapshot->>'method'='pickup'
   AND (p_action NOT IN ('ready','collect') OR vendor_id=seller);
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO parent FROM public.orders
   WHERE id=child.order_id AND (p_action NOT IN ('issue','arrival') OR user_id=p_actor) FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO child FROM public.vendor_orders WHERE id=p_child FOR UPDATE;
 SELECT * INTO pickup FROM public.store_pickups WHERE vendor_order_id=p_child FOR UPDATE;
 IF p_action='ready' THEN
   IF pickup.vendor_order_id IS NOT NULL AND child.status='ready_for_pickup' THEN
     RETURN jsonb_build_object('id',p_child,'status',child.status,'deadline',pickup.deadline);
   END IF;
   IF child.status NOT IN ('confirmed','processing') THEN
     RAISE EXCEPTION 'This order cannot be prepared for collection.' USING ERRCODE='TP409'; END IF;
   ready_until:=COALESCE(pickup.deadline,clock_timestamp()+interval '48 hours');
   IF ready_until<=clock_timestamp() THEN RAISE EXCEPTION 'This pickup window has expired.' USING ERRCODE='TP409'; END IF;
   INSERT INTO public.store_pickups(vendor_order_id,deadline) VALUES(p_child,ready_until) ON CONFLICT(vendor_order_id) DO NOTHING;
   UPDATE public.vendor_orders SET status='ready_for_pickup' WHERE id=p_child;
   INSERT INTO public.order_status_history(order_id,vendor_order_id,from_status,to_status,actor_id)
    VALUES(parent.id,p_child,child.status,'ready_for_pickup',p_actor);
   IF pickup.window_id IS NULL THEN
     INSERT INTO public.background_jobs(job_type,payload,run_after)
      VALUES('commerce.pickup_expire',jsonb_build_object('vendorOrderId',p_child),ready_until);
   END IF;
   PERFORM public.commerce_refresh_order_state(parent.id);
   PERFORM public.commerce_notify_order(parent.id,'commerce.pickup.ready','Ready for pickup','Open your order for store pickup details.');
   PERFORM public.identity_audit(p_actor,'commerce.pickup.ready','vendor_order',p_child,p_request);
   RETURN jsonb_build_object('id',p_child,'status','ready_for_pickup','deadline',ready_until);
 END IF;
 IF p_action='expire' THEN
   IF (child.status<>'ready_for_pickup' AND (pickup.window_id IS NULL OR child.status NOT IN ('confirmed','processing')))
     OR pickup.deadline>clock_timestamp() OR pickup.deadline IS NULL OR parent.placed_at IS NULL THEN
     RETURN jsonb_build_object('id',p_child,'status',child.status);
   END IF;
 ELSE
   IF child.status<>'ready_for_pickup' OR pickup.deadline<=clock_timestamp() OR pickup.attempts>=5 THEN
     RAISE EXCEPTION 'Collection verification is unavailable. Contact support for assistance.' USING ERRCODE='TP409'; END IF;
   IF pickup.starts_at>clock_timestamp() THEN
     RAISE EXCEPTION 'Collection verification opens at the scheduled start.' USING ERRCODE='TP409'; END IF;
   IF p_action='arrival' THEN
     IF pickup.arrival_at IS NULL THEN
       UPDATE public.store_pickups SET arrival_at=now() WHERE vendor_order_id=p_child;
       INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
        SELECT o.owner_user_id,'order','Customer at the pickup counter','Verify collection using the customer’s code.',
          '/identity/vendor/orders/'||p_child,jsonb_build_object('vendorOrderId',p_child)
        FROM public.vendors v JOIN public.organizations o ON o.id=v.organization_id WHERE v.id=child.vendor_id;
       PERFORM public.identity_audit(p_actor,'commerce.pickup.arrival','vendor_order',p_child,p_request);
     END IF;
     RETURN jsonb_build_object('id',p_child,'arrivalRecorded',true);
   END IF;
   IF p_hash IS NULL OR p_hash !~ '^[0-9a-f]{64}$' THEN RAISE invalid_parameter_value; END IF;
   IF p_action='issue' THEN
     ready_until:=least(pickup.deadline,clock_timestamp()+interval '10 minutes');
     UPDATE public.store_pickups SET code_hash=p_hash,code_expires_at=ready_until WHERE vendor_order_id=p_child;
     RETURN jsonb_build_object('id',p_child,'expiresAt',ready_until);
   END IF;
   IF pickup.code_hash IS NULL OR pickup.code_expires_at<=clock_timestamp() THEN
     RAISE EXCEPTION 'Ask the customer to generate a current pickup code.' USING ERRCODE='TP409'; END IF;
   IF pickup.code_hash IS DISTINCT FROM p_hash THEN
     UPDATE public.store_pickups SET attempts=attempts+1 WHERE vendor_order_id=p_child;
     RETURN jsonb_build_object('id',p_child,'verified',false,'attemptsRemaining',4-pickup.attempts);
   END IF;
 END IF;

 FOR line IN SELECT r.id,r.inventory_id,r.quantity FROM public.inventory_reservations r
   JOIN public.inventories i ON i.id=r.inventory_id AND i.vendor_id=child.vendor_id
   WHERE r.order_id=parent.id AND r.status='active' ORDER BY i.location_id,i.id FOR UPDATE OF i
 LOOP
   UPDATE public.inventories SET available_qty=available_qty-CASE WHEN p_action='collect' THEN line.quantity ELSE 0 END,
      reserved_qty=reserved_qty-line.quantity,version=version+1 WHERE id=line.inventory_id AND reserved_qty>=line.quantity;
   IF NOT FOUND THEN RAISE EXCEPTION 'Pickup stock needs reconciliation.' USING ERRCODE='TP409'; END IF;
   UPDATE public.inventory_reservations SET status=CASE WHEN p_action='collect' THEN 'committed' ELSE 'released' END WHERE id=line.id;
   PERFORM public.commerce_record_movement(line.inventory_id,CASE WHEN p_action='collect' THEN 'commit_sale' ELSE 'release' END,
     CASE WHEN p_action='collect' THEN -line.quantity ELSE line.quantity END,parent.id,p_actor);
 END LOOP;
 IF p_action='collect' THEN
   UPDATE public.store_pickups SET collected_at=now(),code_hash=NULL,code_expires_at=NULL WHERE vendor_order_id=p_child;
   UPDATE public.vendor_orders SET status='delivered',delivered_at=now() WHERE id=p_child;
 ELSE
   SELECT payment_id INTO charge FROM public.commerce_captures WHERE order_id=parent.id AND applied;
   FOR line IN SELECT id,line_total_minor FROM public.order_items WHERE vendor_order_id=p_child AND cancelled_at IS NULL ORDER BY id LOOP
     refund:=public.commerce_open_refund(charge,'cancel:'||line.id,line.line_total_minor,'Uncollected store pickup',parent.user_id,line.id,NULL);
     UPDATE public.order_items SET cancelled_at=now() WHERE id=line.id;
   END LOOP;
   UPDATE public.store_pickups SET expired_at=now(),code_hash=NULL,code_expires_at=NULL WHERE vendor_order_id=p_child;
   UPDATE public.vendor_orders SET status='cancelled' WHERE id=p_child;
 END IF;
 INSERT INTO public.order_status_history(order_id,vendor_order_id,from_status,to_status,actor_id,notes)
  VALUES(parent.id,p_child,child.status,CASE WHEN p_action='collect' THEN 'delivered' ELSE 'cancelled' END,
    p_actor,CASE WHEN p_action='collect' THEN 'Pickup verified' ELSE 'Pickup expired' END);
 PERFORM public.commerce_refresh_order_state(parent.id);
 PERFORM public.identity_audit(p_actor,CASE WHEN p_action='collect' THEN 'commerce.pickup.collected' ELSE 'commerce.pickup.expired' END,
   'vendor_order',p_child,p_request);
 PERFORM public.commerce_notify_order(parent.id,'commerce.pickup.'||p_action,'Store pickup updated','Open your order to see the latest status.');
 RETURN jsonb_build_object('id',p_child,'verified',p_action='collect','status',CASE WHEN p_action='collect' THEN 'collected' ELSE 'expired' END);
END $$;

CREATE FUNCTION public.commerce_pickup_command(p_actor uuid,p_org uuid,p_child uuid,p_action text,p_hash text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF p_actor IS NULL OR p_action NOT IN ('issue','ready','collect','arrival') THEN RAISE insufficient_privilege; END IF;
 RETURN public.commerce_store_pickup(p_actor,p_org,p_child,p_action,p_hash,p_request);
END $$;

CREATE FUNCTION public.commerce_expire_pickup(p_child uuid) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT public.commerce_store_pickup(NULL,NULL,p_child,'expire',NULL,NULL)
$$;

CREATE FUNCTION public.commerce_customer_pickup(p_user uuid,p_child uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT jsonb_build_object('id',v.id,'storeId',v.delivery_snapshot->>'storeId','deadline',s.deadline,'startsAt',s.starts_at,'arrivalAt',s.arrival_at,
   'status',CASE WHEN s.collected_at IS NOT NULL THEN 'collected' WHEN s.expired_at IS NOT NULL THEN 'expired' ELSE v.status END)
 FROM public.vendor_orders v JOIN public.orders o ON o.id=v.order_id
 LEFT JOIN public.store_pickups s ON s.vendor_order_id=v.id
 WHERE v.id=p_child AND o.user_id=p_user AND v.delivery_snapshot->>'method'='pickup'
$$;

CREATE FUNCTION public.commerce_reschedule_pickup(p_user uuid,p_child uuid,p_key uuid,p_window uuid,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE parent public.orders; child public.vendor_orders; scheduled public.store_pickups; store_id uuid;
 snapshot jsonb; starts timestamptz; ends timestamptz; scope text:='commerce.pickup.reschedule'; cached jsonb;
BEGIN
 cached:=public.commerce_begin_command(p_user,scope,p_key,jsonb_build_object('pickup',p_child,'window',p_window));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 SELECT v.* INTO child FROM public.vendor_orders v JOIN public.orders o ON o.id=v.order_id AND o.user_id=p_user
  WHERE v.id=p_child AND v.delivery_snapshot->>'method'='pickup';
 IF NOT FOUND THEN RETURN NULL; END IF;
 store_id:=(child.delivery_snapshot->>'storeId')::uuid;
 PERFORM 1 FROM public.local_stores WHERE id=store_id AND supports_click_and_collect FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'This branch is unavailable for rescheduling.' USING ERRCODE='TP409'; END IF;
 SELECT * INTO parent FROM public.orders WHERE id=child.order_id FOR UPDATE;
 SELECT * INTO child FROM public.vendor_orders WHERE id=p_child FOR UPDATE;
 SELECT * INTO scheduled FROM public.store_pickups WHERE vendor_order_id=p_child FOR UPDATE;
 IF child.status NOT IN ('confirmed','processing','ready_for_pickup') OR scheduled.deadline<=clock_timestamp()
 THEN RAISE EXCEPTION 'The pickup can no longer be rescheduled.' USING ERRCODE='TP409'; END IF;
 IF scheduled.window_id=p_window THEN
   RETURN public.commerce_end_command(p_user,scope,p_key,public.commerce_customer_pickup(p_user,p_child));
 END IF;
 snapshot:=public.commerce_pickup_window_snapshot(store_id,p_window,0);
 starts:=(snapshot->>'pickupStartsAt')::timestamptz; ends:=(snapshot->>'pickupEndsAt')::timestamptz;
 INSERT INTO public.store_pickups(vendor_order_id,window_id,starts_at,deadline) VALUES(p_child,p_window,starts,ends)
 ON CONFLICT(vendor_order_id) DO UPDATE SET window_id=EXCLUDED.window_id,starts_at=EXCLUDED.starts_at,
  deadline=EXCLUDED.deadline,code_hash=NULL,code_expires_at=NULL,arrival_at=NULL;
 INSERT INTO public.background_jobs(job_type,payload,run_after)
  VALUES('commerce.pickup_expire',jsonb_build_object('vendorOrderId',p_child),ends);
 PERFORM public.identity_audit(p_user,'commerce.pickup.rescheduled','vendor_order',p_child,p_request,jsonb_build_object('pickupWindowId',p_window));
 PERFORM public.commerce_notify_order(parent.id,'commerce.pickup.rescheduled','Store pickup time changed','Open your order to see the new pickup window.');
 RETURN public.commerce_end_command(p_user,scope,p_key,public.commerce_customer_pickup(p_user,p_child));
END $$;

REVOKE ALL ON FUNCTION public.commerce_price_fulfillment(uuid,uuid,uuid,text,uuid[],uuid),
 public.commerce_create_pickup_checkout(uuid,uuid,uuid,uuid[]),
 public.commerce_create_branch_checkout(uuid,uuid,uuid,uuid[],uuid,uuid),
 public.commerce_used_pickup_capacity(uuid),public.commerce_reschedule_pickup(uuid,uuid,uuid,uuid,text),
 public.commerce_pickup_window_snapshot(uuid,uuid,int),public.commerce_admin_pickup_window(uuid,uuid,jsonb,text),
 public.commerce_store_pickup(uuid,uuid,uuid,text,text,text),
 public.commerce_pickup_command(uuid,uuid,uuid,text,text,text),
 public.commerce_expire_pickup(uuid),public.commerce_customer_pickup(uuid,uuid) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.commerce_create_pickup_checkout(uuid,uuid,uuid,uuid[]),
   public.commerce_pickup_command(uuid,uuid,uuid,text,text,text),public.commerce_customer_pickup(uuid,uuid) TO tailorpath_api;
 END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
  GRANT EXECUTE ON FUNCTION public.commerce_expire_pickup(uuid) TO tailorpath_worker;
 END IF;
END
$migration$;

CREATE FUNCTION public.commerce_local_delivery_setup(p_actor uuid,p_store uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE destination public.store_service_areas;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'commerce.operations') THEN RAISE insufficient_privilege; END IF;
 PERFORM 1 FROM public.local_stores WHERE id=p_store FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 INSERT INTO public.store_service_areas(store_id,pin_code,delivery_fee_minor,min_order_minor,free_delivery_minor,tax_bps,
   max_weight_grams,max_edge_mm,max_active_orders,local_delivery_active)
 VALUES(p_store,p->>'pin',(p->>'feeMinor')::bigint,(p->>'minimumMinor')::bigint,(p->>'freeAboveMinor')::bigint,
   (p->>'taxBps')::int,(p->>'maxWeightGrams')::int,(p->>'maxEdgeMm')::int,(p->>'maxActiveOrders')::int,(p->>'active')::boolean)
 ON CONFLICT(store_id,pin_code) DO UPDATE SET (delivery_fee_minor,min_order_minor,free_delivery_minor,tax_bps,
   max_weight_grams,max_edge_mm,max_active_orders,local_delivery_active)=(EXCLUDED.delivery_fee_minor,EXCLUDED.min_order_minor,EXCLUDED.free_delivery_minor,
   EXCLUDED.tax_bps,EXCLUDED.max_weight_grams,EXCLUDED.max_edge_mm,EXCLUDED.max_active_orders,EXCLUDED.local_delivery_active)
 RETURNING * INTO destination;
 UPDATE public.local_stores SET supports_local_delivery=EXISTS(SELECT 1 FROM public.store_service_areas sc
   WHERE sc.store_id=p_store AND sc.local_delivery_active) WHERE id=p_store;
 PERFORM public.identity_audit(p_actor,'commerce.local_delivery.configured','store',p_store,p_request);
 RETURN to_jsonb(destination);
END $$;

REVOKE ALL ON FUNCTION public.commerce_local_delivery_setup(uuid,uuid,jsonb,text) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.commerce_create_branch_checkout(uuid,uuid,uuid,uuid[],uuid,uuid),
   public.commerce_local_delivery_setup(uuid,uuid,jsonb,text),public.commerce_admin_pickup_window(uuid,uuid,jsonb,text) TO tailorpath_api;
  CREATE POLICY local_pickup_windows_api ON public.store_pickup_windows FOR SELECT TO tailorpath_api USING (true);
  GRANT SELECT ON public.store_pickup_windows TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.commerce_reschedule_pickup(uuid,uuid,uuid,uuid,text),
    public.commerce_used_pickup_capacity(uuid) TO tailorpath_api;
 END IF;
END
$migration$;

CREATE FUNCTION public.commerce_local_package(p_actor uuid,p_store uuid,p_variant uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NOT public.identity_has_permission(p_actor,'commerce.operations') THEN RAISE insufficient_privilege; END IF;
 PERFORM 1 FROM public.local_stores WHERE id=p_store FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 UPDATE public.product_variants v SET weight_grams=(p->>'weightGrams')::int,dimensions_mm=p->'dimensionsMm'
 WHERE v.id=p_variant AND EXISTS (SELECT 1 FROM public.local_store_offers offer
   WHERE offer.store_id=p_store AND offer.variant_id=v.id);
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'commerce.local_delivery.package_saved','product_variant',p_variant,p_request);
 RETURN jsonb_build_object('id',p_variant);
END $$;
REVOKE ALL ON FUNCTION public.commerce_local_package(uuid,uuid,uuid,jsonb,text) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.commerce_local_package(uuid,uuid,uuid,jsonb,text) TO tailorpath_api;
 END IF;
END
$migration$;

CREATE FUNCTION public.commerce_require_collected_pickup_invoice() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.kind='invoice' AND EXISTS(SELECT 1 FROM public.vendor_orders v WHERE v.id=NEW.vendor_order_id
   AND v.delivery_snapshot->>'method'='pickup' AND v.status<>'delivered')
 THEN RAISE EXCEPTION 'Verify collection before issuing the pickup invoice.' USING ERRCODE='TP409'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER commerce_pickup_invoice_after_collection BEFORE INSERT ON public.commerce_invoice_documents
 FOR EACH ROW EXECUTE FUNCTION public.commerce_require_collected_pickup_invoice();
REVOKE ALL ON FUNCTION public.commerce_require_collected_pickup_invoice() FROM PUBLIC,anon,authenticated;
