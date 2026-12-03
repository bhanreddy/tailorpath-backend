ALTER TABLE public.coupons DROP CONSTRAINT coupons_discount_type_check;
ALTER TABLE public.coupons ADD CHECK(discount_type IN ('percentage_bps','flat_minor','free_shipping'));
ALTER TABLE public.commerce_delivery_rates ADD COLUMN shipping_tax_bps integer NOT NULL DEFAULT 0 CHECK(shipping_tax_bps BETWEEN 0 AND 2800);
ALTER TABLE public.commerce_delivery_rates ADD COLUMN updated_at timestamptz NOT NULL DEFAULT now();
CREATE TRIGGER trg_commerce_delivery_updated BEFORE UPDATE ON public.commerce_delivery_rates
 FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE public.checkout_sessions (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), customer_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 cart_id uuid NOT NULL REFERENCES public.carts(id) ON DELETE RESTRICT, cart_version bigint NOT NULL,
 address_id uuid REFERENCES public.addresses(id) ON DELETE SET NULL,
 quote jsonb NOT NULL, quote_token text NOT NULL, expires_at timestamptz NOT NULL,
 state text NOT NULL DEFAULT 'quoted' CHECK(state IN ('quoted','awaiting_payment','confirmed','expired','reconciliation')),
 created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX commerce_one_pending_payment ON public.checkout_sessions(customer_id) WHERE state='awaiting_payment';
CREATE INDEX commerce_checkout_expiry ON public.checkout_sessions(expires_at,id) WHERE state='awaiting_payment';
CREATE INDEX commerce_checkout_customer ON public.checkout_sessions(customer_id,created_at DESC,id DESC);
CREATE TRIGGER trg_commerce_checkout_updated BEFORE UPDATE ON public.checkout_sessions
 FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
ALTER TABLE public.orders ADD COLUMN checkout_session_id uuid UNIQUE REFERENCES public.checkout_sessions(id) ON DELETE RESTRICT,
 ADD COLUMN refunded_minor bigint NOT NULL DEFAULT 0 CHECK(refunded_minor BETWEEN 0 AND total_minor);
ALTER TABLE public.orders DROP CONSTRAINT orders_status_check;
ALTER TABLE public.orders ADD CHECK(status IN ('pending_payment','confirmed','processing','packed','shipped','partially_fulfilled',
 'delivered','delivery_failed','cancelled','return_requested','exception'));
ALTER TABLE public.vendor_orders DROP CONSTRAINT vendor_orders_status_check;
ALTER TABLE public.vendor_orders ADD CHECK(status IN ('pending_payment','confirmed','processing','packed','ready_for_pickup',
 'shipped','out_for_delivery','delivered','delivery_failed','cancelled','return_requested','returned_to_origin','exception'));
ALTER TABLE public.vendor_orders ADD COLUMN discount_minor bigint NOT NULL DEFAULT 0 CHECK(discount_minor>=0),
 ADD COLUMN delivery_snapshot jsonb NOT NULL DEFAULT '{}',
 ADD COLUMN package_snapshot jsonb, ADD COLUMN delivered_at timestamptz;
ALTER TABLE public.order_items ALTER COLUMN quantity TYPE numeric;
ALTER TABLE public.order_items ADD COLUMN commerce_snapshot jsonb,
 ADD COLUMN inventory_id uuid REFERENCES public.inventories(id) ON DELETE RESTRICT,
 ADD COLUMN stock_quantity numeric CHECK(stock_quantity>0),
 ADD COLUMN cancelled_at timestamptz;
CREATE INDEX commerce_order_items_order ON public.order_items(order_id,id);
CREATE INDEX commerce_order_timeline ON public.order_status_history(order_id,created_at,id);
CREATE FUNCTION public.commerce_immutable_order_item() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF OLD.commerce_snapshot IS NOT NULL AND (to_jsonb(NEW)-'cancelled_at') IS DISTINCT FROM (to_jsonb(OLD)-'cancelled_at')
 THEN RAISE EXCEPTION 'Commerce order snapshots are immutable' USING ERRCODE='42501'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_commerce_order_item_snapshot BEFORE UPDATE ON public.order_items
 FOR EACH ROW EXECUTE FUNCTION public.commerce_immutable_order_item();

ALTER TABLE public.inventory_reservations ADD COLUMN checkout_session_id uuid REFERENCES public.checkout_sessions(id) ON DELETE RESTRICT;
CREATE INDEX commerce_reservation_order ON public.inventory_reservations(order_id,id);
CREATE TABLE public.commerce_coupon_holds (
 checkout_id uuid PRIMARY KEY REFERENCES public.checkout_sessions(id) ON DELETE RESTRICT,
 coupon_id uuid NOT NULL REFERENCES public.coupons(id) ON DELETE RESTRICT,
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT, discount_minor bigint NOT NULL CHECK(discount_minor>=0),
 state text NOT NULL DEFAULT 'reserved' CHECK(state IN ('reserved','redeemed','released'))
);
CREATE INDEX commerce_coupon_hold_limit ON public.commerce_coupon_holds(coupon_id,user_id) WHERE state='reserved';

ALTER TABLE public.payments ADD COLUMN intent_state text CHECK(intent_state IN ('queued','creating','ready','exception')),
 ADD COLUMN intent_started_at timestamptz;
CREATE UNIQUE INDEX commerce_payment_provider_capture ON public.payments(provider,provider_payment_id)
 WHERE source_domain='product_order' AND intent_state IS NOT NULL AND provider_payment_id IS NOT NULL;
CREATE UNIQUE INDEX commerce_payment_provider_intent ON public.payments(provider,provider_order_id)
 WHERE source_domain='product_order' AND intent_state IS NOT NULL AND provider_order_id IS NOT NULL;

CREATE FUNCTION public.commerce_price_checkout(p_user uuid,p_cart uuid,p_address uuid,p_coupon text,p_selected uuid[] DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog,public AS $$
DECLARE address public.addresses; coupon public.coupons; lines jsonb; destination jsonb; result jsonb;
BEGIN
 SELECT * INTO address FROM public.addresses WHERE id=p_address AND user_id=p_user AND deleted_at IS NULL;
 IF NOT FOUND THEN RAISE EXCEPTION 'Choose a current delivery address.' USING ERRCODE='TP404'; END IF;
 destination:=jsonb_build_object('recipient',address.recipient_name,'phone',address.phone_e164,'line1',address.line1,
   'line2',address.line2,'locality',address.locality,'city',address.city,'state',address.state,'pin',address.pin_code,'country',address.country_code);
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
     SELECT r.* FROM public.commerce_delivery_rates r JOIN public.inventory_locations loc ON loc.id=r.location_id
       AND loc.vendor_id=v.vendor_id AND loc.is_active
     WHERE r.active AND r.destination_pin=address.pin_code
       AND NOT EXISTS(SELECT 1 FROM items x WHERE x.vendor_id=v.vendor_id AND x.fulfillment_method='pickup')
       AND NOT EXISTS(SELECT 1 FROM required n LEFT JOIN public.inventories i ON i.location_id=loc.id AND i.sku_id=n.sku_id
         WHERE n.vendor_id=v.vendor_id AND COALESCE(i.sellable_qty,0)<n.quantity)
     ORDER BY r.shipping_minor,r.id LIMIT 1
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
   RAISE EXCEPTION 'No configured delivery option can supply the selected quantities at this PIN.' USING ERRCODE='TP413';
 END IF;
 IF NOT (result->>'couponValid')::boolean THEN
   RAISE EXCEPTION 'The cart does not meet the coupon conditions.' USING ERRCODE='TP409';
 END IF;
 IF (result->>'totalMinor')::numeric<=0 OR (result->>'totalMinor')::numeric>999999999999
 THEN RAISE EXCEPTION 'This order amount is outside supported checkout limits.' USING ERRCODE='TP409'; END IF;
 RETURN (result-'couponValid'-'serviceable')||jsonb_build_object('selected',to_jsonb(p_selected));
END $$;

CREATE FUNCTION public.commerce_checkout_state(p_user uuid,p_id uuid) RETURNS jsonb
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT jsonb_build_object('id',s.id,'state',CASE WHEN s.expires_at<=now() AND s.state='quoted' THEN 'expired' ELSE s.state END,
  'quote',jsonb_set(s.quote,'{lines}',COALESCE((SELECT jsonb_agg(l-'organization_id'-'inventory_id'-'location_id'-'sku_id'-'sku'-'rate_id'-'can_cod'-'cod_eligible')
   FROM jsonb_array_elements(s.quote->'lines') l),'[]')),'quoteToken',s.quote_token,'expiresAt',s.expires_at,'orderId',o.id,'orderNumber',o.order_number,
  'payment',(SELECT jsonb_build_object('id',p.id,'status',p.status,'provider',p.provider,'intentState',p.intent_state,
               'providerOrderId',p.provider_order_id) FROM public.payments p WHERE p.source_domain='product_order' AND p.source_id=o.id
             ORDER BY p.created_at,p.id LIMIT 1))
 FROM public.checkout_sessions s LEFT JOIN public.orders o ON o.checkout_session_id=s.id
 WHERE s.id=p_id AND s.customer_id=p_user
$$;

CREATE FUNCTION public.commerce_create_checkout(p_user uuid,p_key uuid,p_address uuid,p_selected uuid[])
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE c public.carts; result jsonb; snapshot jsonb; session_id uuid; scope text:='commerce.checkout.create';
BEGIN
 result:=public.commerce_begin_command(p_user,scope,p_key,jsonb_build_object('address',p_address,'selected',p_selected));
 IF result IS NOT NULL THEN RETURN public.commerce_checkout_state(p_user,(result->>'id')::uuid); END IF;
 SELECT * INTO c FROM public.carts WHERE user_id=p_user FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Your cart is empty.' USING ERRCODE='TP409'; END IF;
 snapshot:=public.commerce_price_checkout(p_user,c.id,p_address,c.applied_coupon_code,p_selected);
 INSERT INTO public.checkout_sessions(customer_id,cart_id,cart_version,address_id,quote,quote_token,expires_at)
 VALUES(p_user,c.id,c.version,p_address,snapshot,encode(sha256(convert_to(snapshot::text,'UTF8')),'hex'),
   now()+interval '15 minutes') RETURNING id INTO session_id;
 result:=public.commerce_checkout_state(p_user,session_id);
 RETURN public.commerce_end_command(p_user,scope,p_key,result);
END $$;

CREATE FUNCTION public.commerce_coupon_reserve(p_user uuid,p_checkout uuid,p_quote jsonb) RETURNS void
 LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE c public.coupons; used_total integer; used_customer integer;
BEGIN
 IF p_quote->>'couponId' IS NULL THEN RETURN; END IF;
 SELECT * INTO c FROM public.coupons WHERE id=(p_quote->>'couponId')::uuid FOR UPDATE;
 IF NOT FOUND OR NOT c.is_active OR now()<c.valid_from OR now()>=c.valid_until THEN
   RAISE EXCEPTION 'This coupon is no longer valid.' USING ERRCODE='TP409';
 END IF;
 SELECT count(*)::int,count(*) FILTER(WHERE use.user_id=p_user)::int INTO used_total,used_customer FROM (
   SELECT user_id FROM public.coupon_redemptions WHERE coupon_id=c.id
   UNION ALL SELECT user_id FROM public.commerce_coupon_holds WHERE coupon_id=c.id AND state='reserved'
 ) use;
 IF used_total>=c.usage_limit_total OR used_customer>=c.usage_limit_per_user THEN
   RAISE EXCEPTION 'The coupon usage limit has been reached.' USING ERRCODE='TP409';
 END IF;
 INSERT INTO public.commerce_coupon_holds(checkout_id,coupon_id,user_id,discount_minor)
 VALUES(p_checkout,c.id,p_user,(p_quote->>'couponBenefitMinor')::bigint);
END $$;

CREATE FUNCTION public.commerce_record_movement(p_id uuid,p_kind text,p_delta numeric,p_order uuid,p_actor uuid) RETURNS void
 LANGUAGE sql SET search_path=pg_catalog,public AS $$
 INSERT INTO public.inventory_movements(inventory_id,movement_type,delta_qty,reference_type,reference_id,actor_id,balance_after)
 SELECT id,p_kind,p_delta,'order',p_order,p_actor,
   jsonb_build_object('physical',available_qty::text,'reserved',reserved_qty::text,'damaged',damaged_qty::text,'sellable',sellable_qty::text,'version',version)
 FROM public.inventories WHERE id=p_id
$$;

CREATE FUNCTION public.commerce_confirm_checkout(p_user uuid,p_id uuid,p_key uuid,p_token text,p_method text)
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
 IF cart.version<>checkout.cart_version OR checkout.address_id IS NULL
  OR EXISTS(SELECT 1 FROM public.checkout_sessions WHERE customer_id=p_user AND state='awaiting_payment')
 THEN RAISE EXCEPTION 'The cart changed or another payment is pending.' USING ERRCODE='TP409'; END IF;
 -- Freeze offer data before the final comparison. Inventory writes acquire balance locks in location order.
 PERFORM 1 FROM public.vendor_offers o WHERE o.id IN
  (SELECT (l->>'offer_id')::uuid FROM jsonb_array_elements(checkout.quote->'lines') l) ORDER BY o.id FOR SHARE;
 snapshot:=public.commerce_price_checkout(p_user,cart.id,checkout.address_id,cart.applied_coupon_code,
   CASE WHEN jsonb_typeof(checkout.quote->'selected')='array' THEN
     ARRAY(SELECT value::uuid FROM jsonb_array_elements_text(checkout.quote->'selected')) ELSE NULL END);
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
   jsonb_build_object('rateId',l->>'rate_id','locationId',l->>'location_id','label',l->>'label','seller',l->>'seller')
 FROM jsonb_array_elements(snapshot->'lines') l GROUP BY l->>'vendor_id',l->>'rate_id',l->>'location_id',l->>'label',l->>'seller';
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

-- The legacy sweeper remains available to pre-Phase 04 order allocations. New holds lock the checkout.
CREATE OR REPLACE FUNCTION public.release_expired_inventory_reservations() RETURNS integer
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE r record; released int:=0;
BEGIN
 FOR r IN SELECT id,inventory_id,order_id,quantity FROM public.inventory_reservations
   WHERE status='active' AND checkout_session_id IS NULL AND expires_at<now() FOR UPDATE SKIP LOCKED
 LOOP
   UPDATE public.inventories SET reserved_qty=GREATEST(0,reserved_qty-r.quantity),version=version+1 WHERE id=r.inventory_id;
   UPDATE public.inventory_reservations SET status='expired' WHERE id=r.id;
   PERFORM public.commerce_record_movement(r.inventory_id,'release',r.quantity,r.order_id,NULL);
   released:=released+1;
 END LOOP;
 RETURN released;
END $$;
ALTER TABLE public.checkout_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.commerce_coupon_holds ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.checkout_sessions,public.commerce_coupon_holds,public.cart_items,public.carts FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.commerce_price_checkout(uuid,uuid,uuid,text,uuid[]),public.commerce_checkout_state(uuid,uuid),
 public.commerce_create_checkout(uuid,uuid,uuid,uuid[]),public.commerce_coupon_reserve(uuid,uuid,jsonb),
 public.commerce_record_movement(uuid,text,numeric,uuid,uuid),public.commerce_confirm_checkout(uuid,uuid,uuid,text,text)
 FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.commerce_checkout_state(uuid,uuid),public.commerce_create_checkout(uuid,uuid,uuid,uuid[]),
   public.commerce_confirm_checkout(uuid,uuid,uuid,text,text) TO tailorpath_api;
  GRANT SELECT ON public.checkout_sessions TO tailorpath_api;
 END IF;
END $$;
