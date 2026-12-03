-- Phase 04 reuses the marketplace cart, stock, order and finance identities.
ALTER TABLE public.carts ADD COLUMN version bigint NOT NULL DEFAULT 0;
ALTER TABLE public.cart_items ALTER COLUMN quantity TYPE numeric;
ALTER TABLE public.cart_items ADD COLUMN saved_for_later boolean NOT NULL DEFAULT false,
 ADD COLUMN last_unit_price_minor bigint,
 ADD CONSTRAINT commerce_cart_quantity CHECK (scale(quantity)<=6 AND quantity<=1000000000);
ALTER TABLE public.coupons ADD COLUMN vendor_id uuid REFERENCES public.vendors(id) ON DELETE RESTRICT,
 ADD COLUMN product_id uuid REFERENCES public.products(id) ON DELETE RESTRICT,
 ADD COLUMN category_id uuid REFERENCES public.categories(id) ON DELETE RESTRICT,
 ADD COLUMN minimum_quantity numeric CHECK (minimum_quantity>0 AND scale(minimum_quantity)<=6),
 ADD COLUMN first_order_only boolean NOT NULL DEFAULT false,
 ADD COLUMN wholesale_eligible boolean NOT NULL DEFAULT false,
 ADD COLUMN eligible_user_id uuid REFERENCES public.profiles(id) ON DELETE CASCADE;
CREATE INDEX commerce_coupon_redemptions_user ON public.coupon_redemptions(coupon_id,user_id);

CREATE TABLE public.commerce_delivery_rates (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 location_id uuid NOT NULL REFERENCES public.inventory_locations(id) ON DELETE RESTRICT,
 destination_pin char(6) NOT NULL CHECK (destination_pin ~ '^[1-9][0-9]{5}$'),
 label text NOT NULL CHECK (length(btrim(label)) BETWEEN 1 AND 100),
 shipping_minor bigint NOT NULL CHECK (shipping_minor BETWEEN 0 AND 99999999),
 cod_allowed boolean NOT NULL DEFAULT false,
 cod_limit_minor bigint CHECK (cod_limit_minor>0),
 active boolean NOT NULL DEFAULT true,
 UNIQUE(location_id,destination_pin)
);
CREATE INDEX commerce_delivery_pin ON public.commerce_delivery_rates(destination_pin,location_id) WHERE active;
ALTER TABLE public.commerce_delivery_rates ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.commerce_delivery_rates FROM PUBLIC,anon,authenticated;

INSERT INTO public.permissions(code,domain,description) VALUES
 ('commerce.operations','commerce','Manage marketplace fulfillment and promotions'),
 ('commerce.finance','commerce','Review commerce payments and refunds'),
 ('commerce.fulfill','commerce','Fulfill orders assigned to the seller')
ON CONFLICT(code) DO NOTHING;
INSERT INTO public.role_permissions(role_id,permission_id)
 SELECT r.id,p.id FROM public.roles r JOIN public.permissions p ON
   (p.code='commerce.operations' AND r.code IN ('admin','marketplace_ops','super_admin'))
   OR (p.code='commerce.finance' AND r.code IN ('finance_operator','super_admin'))
 ON CONFLICT DO NOTHING;
INSERT INTO public.organization_permissions(member_role,permission_code)
 VALUES('manager','commerce.fulfill'),('dispatch','commerce.fulfill') ON CONFLICT DO NOTHING;

CREATE FUNCTION public.commerce_begin_command(p_actor uuid,p_scope text,p_key uuid,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE existing public.idempotency_keys; fingerprint text:=encode(sha256(convert_to(p_input::text,'UTF8')),'hex');
BEGIN
 INSERT INTO public.idempotency_keys(actor_id,scope,idempotency_key,request_hash,expires_at)
 VALUES(p_actor,p_scope,p_key::text,fingerprint,now()+interval '180 days') ON CONFLICT DO NOTHING;
 SELECT * INTO existing FROM public.idempotency_keys
 WHERE actor_id=p_actor AND scope=p_scope AND idempotency_key=p_key::text FOR UPDATE;
 IF existing.request_hash<>fingerprint THEN
   RAISE EXCEPTION 'This idempotency key was used with a different request' USING ERRCODE='TP410';
 END IF;
 RETURN existing.response_body;
END $$;

CREATE FUNCTION public.commerce_end_command(p_actor uuid,p_scope text,p_key uuid,p_output jsonb)
RETURNS jsonb LANGUAGE sql SET search_path=pg_catalog,public AS $$
 UPDATE public.idempotency_keys SET response_status=200,response_body=p_output
 WHERE actor_id=p_actor AND scope=p_scope AND idempotency_key=p_key::text RETURNING response_body
$$;

CREATE FUNCTION public.commerce_offer_price(p_offer uuid,p_qty numeric)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog,public AS $$
DECLARE quote jsonb;
BEGIN
 quote:=public.market_quote(p_offer,p_qty);
 RETURN quote;
EXCEPTION WHEN invalid_parameter_value THEN
 RETURN NULL;
END $$;

CREATE FUNCTION public.commerce_cart(p_actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT jsonb_build_object('version',COALESCE(c.version,0)::text,'coupon',c.applied_coupon_code,
  'items',COALESCE((SELECT jsonb_agg(x ORDER BY x.created_at,x.id) FROM (
    SELECT ci.id,ci.offer_id AS "offerId",ci.quantity::text AS quantity,ci.saved_for_later AS saved,
     p.id AS "productId",p.title,v.title AS variant,vo.sell_unit AS "sellUnit",e.display_name AS seller,e.id AS "vendorId",
     ci.last_unit_price_minor::text AS "lastUnitPriceMinor",ci.created_at,card."imageId",
     live.min_order_qty::text AS minimum,live.max_order_qty::text AS maximum,live.quantity_step::text AS increment,
     quote.price AS quote,CASE WHEN live.id IS NULL THEN 'unavailable' WHEN quote.price IS NULL THEN 'quantity'
      WHEN NOT (quote.price->>'inStock')::boolean THEN 'stock' ELSE NULL END AS issue
    FROM public.cart_items ci JOIN public.vendor_offers vo ON vo.id=ci.offer_id
    JOIN public.product_variants v ON v.id=vo.variant_id JOIN public.products p ON p.id=v.product_id
    JOIN public.vendors e ON e.id=vo.vendor_id LEFT JOIN public.market_product_cards card ON card.id=p.id
    LEFT JOIN public.market_offers live ON live.id=vo.id
    LEFT JOIN LATERAL (SELECT public.commerce_offer_price(vo.id,ci.quantity) AS price OFFSET 0) quote ON true
    WHERE ci.cart_id=c.id) x),'[]'))
 FROM (SELECT p_actor AS actor_id) who LEFT JOIN public.carts c ON c.user_id=who.actor_id
$$;

CREATE FUNCTION public.commerce_edit_cart(p_actor uuid,p_key uuid,p_action text,p jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE c public.carts; item public.cart_items; offer uuid; qty numeric; price jsonb;
 response jsonb; entry jsonb; issues jsonb:='[]'; old_id uuid; scope text:='commerce.cart';
BEGIN
 response:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('action',p_action,'body',p));
 IF response IS NOT NULL THEN RETURN response; END IF;
 INSERT INTO public.carts(user_id) VALUES(p_actor) ON CONFLICT(user_id) DO NOTHING;
 SELECT * INTO c FROM public.carts WHERE user_id=p_actor FOR UPDATE;
 IF p ? 'version' AND c.version<>(p->>'version')::bigint THEN
   RAISE EXCEPTION 'Your cart changed. Review the latest quantities before editing.' USING ERRCODE='TP409';
 END IF;
 IF p_action IN ('add','merge','reorder') THEN
   FOR entry IN SELECT value FROM jsonb_array_elements(p->'items') LOOP
     offer:=(entry->>'offerId')::uuid;
     qty:=(entry->>'quantity')::numeric;
     IF qty<=0 OR scale(qty)>6 OR qty>1000000000 THEN RAISE invalid_parameter_value; END IF;
     SELECT * INTO item FROM public.cart_items WHERE cart_id=c.id AND offer_id=offer;
     IF item.id IS NOT NULL AND NOT item.saved_for_later THEN qty:=qty+item.quantity; END IF;
     price:=public.commerce_offer_price(offer,qty);
     IF price IS NULL OR NOT (price->>'inStock')::boolean
       OR (item.id IS NULL AND (SELECT count(*) FROM public.cart_items WHERE cart_id=c.id)>=50) THEN
       IF p_action='add' THEN RAISE EXCEPTION 'This offer or quantity cannot be added to the cart.' USING ERRCODE='TP409'; END IF;
       issues:=issues||jsonb_build_array(jsonb_build_object('offerId',offer,'reason','Unavailable quantity or cart capacity'));
       CONTINUE;
     END IF;
     IF entry->>'lastUnitPriceMinor' IS NOT NULL AND entry->>'lastUnitPriceMinor'<>price->>'unitPriceMinor' THEN
       issues:=issues||jsonb_build_array(jsonb_build_object('offerId',offer,'reason','Price changed'));
     END IF;
     INSERT INTO public.cart_items(cart_id,offer_id,quantity,last_unit_price_minor)
     VALUES(c.id,offer,qty,(price->>'unitPriceMinor')::bigint)
     ON CONFLICT(cart_id,offer_id) DO UPDATE SET quantity=EXCLUDED.quantity,saved_for_later=false,
      last_unit_price_minor=COALESCE(cart_items.last_unit_price_minor,EXCLUDED.last_unit_price_minor);
   END LOOP;
 ELSIF p_action='clear' THEN
   DELETE FROM public.cart_items WHERE cart_id=c.id AND NOT saved_for_later;
   UPDATE public.carts SET applied_coupon_code=NULL WHERE id=c.id;
 ELSIF p_action='coupon' THEN
   IF p->>'code' IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.coupons WHERE code=p->>'code'
      AND is_active AND now()>=valid_from AND now()<valid_until AND (eligible_user_id IS NULL OR eligible_user_id=p_actor))
   THEN RAISE EXCEPTION 'This coupon is unavailable.' USING ERRCODE='TP409'; END IF;
   UPDATE public.carts SET applied_coupon_code=p->>'code' WHERE id=c.id;
 ELSIF p_action IN ('update','remove') THEN
   SELECT * INTO item FROM public.cart_items WHERE id=(p->>'id')::uuid AND cart_id=c.id;
   IF NOT FOUND THEN RAISE EXCEPTION 'Cart item was not found.' USING ERRCODE='TP404'; END IF;
   IF p_action='remove' THEN
      DELETE FROM public.cart_items WHERE id=item.id;
   ELSE
      qty:=COALESCE((p->>'quantity')::numeric,item.quantity);
      offer:=COALESCE((p->>'offerId')::uuid,item.offer_id);
      IF (p ? 'quantity' OR p ? 'offerId' OR p->>'saved'='false') THEN
        price:=public.commerce_offer_price(offer,qty);
        IF price IS NULL OR NOT (price->>'inStock')::boolean THEN
           RAISE EXCEPTION 'This offer or quantity is no longer available.' USING ERRCODE='TP409';
        END IF;
      END IF;
      UPDATE public.cart_items SET quantity=qty,offer_id=offer,
       saved_for_later=COALESCE((p->>'saved')::boolean,item.saved_for_later),
       last_unit_price_minor=CASE WHEN offer<>item.offer_id THEN (price->>'unitPriceMinor')::bigint ELSE item.last_unit_price_minor END
      WHERE id=item.id;
   END IF;
 ELSE RAISE invalid_parameter_value; END IF;
 UPDATE public.carts SET version=version+1 WHERE id=c.id;
 response:=public.commerce_cart(p_actor)||jsonb_build_object('mergeIssues',issues);
 RETURN public.commerce_end_command(p_actor,scope,p_key,response);
END $$;
REVOKE ALL ON FUNCTION public.commerce_begin_command(uuid,text,uuid,jsonb),public.commerce_end_command(uuid,text,uuid,jsonb),
 public.commerce_offer_price(uuid,numeric),public.commerce_cart(uuid),public.commerce_edit_cart(uuid,uuid,text,jsonb)
 FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.commerce_cart(uuid),public.commerce_edit_cart(uuid,uuid,text,jsonb) TO tailorpath_api;
 END IF;
END $$;
