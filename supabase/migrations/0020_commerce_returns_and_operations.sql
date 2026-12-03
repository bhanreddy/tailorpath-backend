ALTER TABLE public.return_items ALTER COLUMN quantity TYPE numeric;
ALTER TABLE public.return_items ADD CHECK(scale(quantity)<=6);
ALTER TABLE public.refunds ADD COLUMN return_request_id uuid REFERENCES public.return_requests(id) ON DELETE RESTRICT;
ALTER TABLE public.payments ADD COLUMN cod_collected_minor bigint NOT NULL DEFAULT 0 CHECK(cod_collected_minor BETWEEN 0 AND amount_minor);
CREATE INDEX commerce_refund_balance ON public.refunds(payment_id,status);
CREATE INDEX commerce_returns_user ON public.return_requests(user_id,id);
CREATE INDEX commerce_returns_vendor ON public.return_requests(vendor_order_id,id);
CREATE INDEX commerce_return_items_line ON public.return_items(order_item_id);

CREATE FUNCTION public.commerce_admin_rate(p_actor uuid,p jsonb,p_request text) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE saved public.commerce_delivery_rates;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'commerce.operations') THEN RAISE insufficient_privilege; END IF;
 INSERT INTO public.commerce_delivery_rates(location_id,destination_pin,label,shipping_minor,shipping_tax_bps,cod_allowed,cod_limit_minor,active)
 VALUES((p->>'locationId')::uuid,p->>'pin',p->>'label',(p->>'shippingMinor')::bigint,(p->>'shippingTaxBps')::int,
   (p->>'codAllowed')::boolean,(p->>'codLimitMinor')::bigint,(p->>'active')::boolean)
 ON CONFLICT(location_id,destination_pin) DO UPDATE SET label=EXCLUDED.label,shipping_minor=EXCLUDED.shipping_minor,
 shipping_tax_bps=EXCLUDED.shipping_tax_bps,cod_allowed=EXCLUDED.cod_allowed,cod_limit_minor=EXCLUDED.cod_limit_minor,active=EXCLUDED.active
 RETURNING * INTO saved;
 PERFORM public.identity_audit(p_actor,'commerce.delivery_rate.saved','commerce_delivery_rate',saved.id,p_request,p);
 RETURN to_jsonb(saved);
END $$;

CREATE FUNCTION public.commerce_promotion(p_actor uuid,p_id uuid,p jsonb,p_request text) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE saved public.coupons; v_id uuid:=COALESCE(p_id,gen_random_uuid());
BEGIN
 IF NOT public.identity_has_permission(p_actor,'commerce.operations') THEN RAISE insufficient_privilege; END IF;
 IF p_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.coupons WHERE id=p_id) THEN RETURN NULL; END IF;
 INSERT INTO public.coupons(id,code,title,discount_type,discount_value,max_discount_minor,min_order_minor,usage_limit_total,
   usage_limit_per_user,valid_from,valid_until,is_active,vendor_id,category_id,product_id,minimum_quantity,first_order_only,
   wholesale_eligible,eligible_user_id)
 VALUES(v_id,p->>'code',p->>'title',p->>'type',(p->>'value')::int,(p->>'maximum')::bigint,
   (p->>'minimum')::bigint,(p->>'totalUses')::int,(p->>'usesPerCustomer')::int,(p->>'validFrom')::timestamptz,(p->>'validUntil')::timestamptz,
   (p->>'active')::boolean,(p->>'vendorId')::uuid,(p->>'categoryId')::uuid,(p->>'productId')::uuid,
   (p->>'minimumQuantity')::numeric,(p->>'firstOrderOnly')::boolean,(p->>'wholesaleEligible')::boolean,(p->>'eligibleUserId')::uuid)
 ON CONFLICT(id) DO UPDATE SET code=EXCLUDED.code,title=EXCLUDED.title,discount_type=EXCLUDED.discount_type,
 discount_value=EXCLUDED.discount_value,max_discount_minor=EXCLUDED.max_discount_minor,min_order_minor=EXCLUDED.min_order_minor,
 usage_limit_total=EXCLUDED.usage_limit_total,usage_limit_per_user=EXCLUDED.usage_limit_per_user,valid_from=EXCLUDED.valid_from,
 valid_until=EXCLUDED.valid_until,is_active=EXCLUDED.is_active,vendor_id=EXCLUDED.vendor_id,category_id=EXCLUDED.category_id,
 product_id=EXCLUDED.product_id,minimum_quantity=EXCLUDED.minimum_quantity,first_order_only=EXCLUDED.first_order_only,
 wholesale_eligible=EXCLUDED.wholesale_eligible,eligible_user_id=EXCLUDED.eligible_user_id RETURNING * INTO saved;
 PERFORM public.identity_audit(p_actor,'commerce.coupon.saved','coupon',saved.id,p_request);
 RETURN to_jsonb(saved)-'eligible_user_id';
END $$;

CREATE FUNCTION public.commerce_open_refund(p_payment uuid,p_key text,p_amount bigint,p_reason text,p_requester uuid,p_item uuid,p_return uuid)
RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE paid public.payments; r public.refunds; booked bigint;
BEGIN
 IF p_amount=0 THEN RETURN NULL; END IF;
 SELECT * INTO paid FROM public.payments WHERE id=p_payment AND status IN ('captured','partially_refunded','refunded') FOR UPDATE;
 IF NOT FOUND OR paid.provider<>'razorpay' THEN
   RAISE EXCEPTION 'This payment requires finance reconciliation before a refund.' USING ERRCODE='TP409';
 END IF;
 SELECT * INTO r FROM public.refunds WHERE commerce_key=p_key;
 IF FOUND THEN
   IF r.payment_id<>p_payment OR r.amount_minor<>p_amount THEN RAISE EXCEPTION 'Refund key and amount conflict.' USING ERRCODE='TP410'; END IF;
   RETURN r.id;
 END IF;
 SELECT COALESCE(SUM(amount_minor),0) INTO booked FROM public.refunds WHERE payment_id=p_payment AND status IN ('initiated','processing','processed');
 IF p_amount<0 OR booked+p_amount>paid.amount_minor THEN
   RAISE EXCEPTION 'The refund would exceed the remaining captured amount.' USING ERRCODE='TP409';
 END IF;
 INSERT INTO public.refunds(payment_id,commerce_key,amount_minor,reason,requested_by,order_item_id,return_request_id)
 VALUES(p_payment,p_key,p_amount,p_reason,p_requester,p_item,p_return) RETURNING * INTO r;
 RETURN r.id;
END $$;

CREATE FUNCTION public.commerce_cancel_item(p_user uuid,p_order uuid,p_item uuid,p_key uuid,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE parent public.orders; child public.vendor_orders; item public.order_items; hold public.inventory_reservations;
 result jsonb; charge uuid; refund uuid; scope text:='commerce.cancel';
BEGIN
 result:=public.commerce_begin_command(p_user,scope,p_key,jsonb_build_object('order',p_order,'item',p_item,'reason',p_reason));
 IF result IS NOT NULL THEN RETURN result; END IF;
 SELECT * INTO parent FROM public.orders WHERE id=p_order AND user_id=p_user AND checkout_session_id IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO item FROM public.order_items WHERE id=p_item AND order_id=parent.id FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF item.cancelled_at IS NOT NULL THEN RAISE EXCEPTION 'This line was already cancelled.' USING ERRCODE='TP409'; END IF;
 SELECT * INTO child FROM public.vendor_orders WHERE id=item.vendor_order_id FOR UPDATE;
 IF child.status NOT IN ('confirmed','processing') OR parent.placed_at IS NULL THEN
   RAISE EXCEPTION 'This item is past the self-service cancellation stage.' USING ERRCODE='TP409'; END IF;
 PERFORM 1 FROM public.inventories WHERE id=item.inventory_id FOR UPDATE;
 SELECT * INTO hold FROM public.inventory_reservations WHERE inventory_id=item.inventory_id AND order_id=parent.id AND status='active' FOR UPDATE;
 IF NOT FOUND OR hold.quantity<item.stock_quantity THEN
   RAISE EXCEPTION 'This cancellation needs inventory reconciliation.' USING ERRCODE='TP409'; END IF;
 UPDATE public.inventories SET reserved_qty=reserved_qty-item.stock_quantity,version=version+1
 WHERE id=item.inventory_id AND reserved_qty>=item.stock_quantity;
 IF NOT FOUND THEN RAISE EXCEPTION 'This cancellation needs inventory reconciliation.' USING ERRCODE='TP409'; END IF;
 UPDATE public.inventory_reservations SET status=CASE WHEN quantity=item.stock_quantity THEN 'released' ELSE 'active' END,
  quantity=CASE WHEN quantity=item.stock_quantity THEN quantity ELSE quantity-item.stock_quantity END WHERE id=hold.id;
 PERFORM public.commerce_record_movement(item.inventory_id,'release',item.stock_quantity,parent.id,p_user);
 UPDATE public.order_items SET cancelled_at=now() WHERE id=p_item;
 IF NOT EXISTS(SELECT 1 FROM public.order_items WHERE vendor_order_id=child.id AND cancelled_at IS NULL) THEN
   UPDATE public.vendor_orders SET status='cancelled' WHERE id=child.id;
 END IF;
 IF parent.payment_method='online' THEN
   SELECT payment_id INTO charge FROM public.commerce_captures WHERE order_id=parent.id AND applied;
   refund:=public.commerce_open_refund(charge,'cancel:'||p_item,item.line_total_minor,p_reason,p_user,p_item,NULL);
 END IF;
 INSERT INTO public.order_status_history(order_id,vendor_order_id,from_status,to_status,actor_id,notes)
 VALUES(parent.id,child.id,child.status,'item_cancelled',p_user,p_reason);
 PERFORM public.commerce_refresh_order_state(parent.id);
 PERFORM public.commerce_notify_order(parent.id,'commerce.item.cancelled','Order updated','An item was cancelled. Open the order for details.');
 RETURN public.commerce_end_command(p_user,scope,p_key,jsonb_build_object('id',p_item,'refundId',refund,'cancelled',true));
END $$;

CREATE FUNCTION public.commerce_request_return(p_user uuid,p_order uuid,p_key uuid,p jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE parent public.orders; child public.vendor_orders; item public.order_items; qty numeric; existing numeric; return_id uuid;
 result jsonb; scope text:='commerce.return';
BEGIN
 result:=public.commerce_begin_command(p_user,scope,p_key,p||jsonb_build_object('order',p_order));
 IF result IS NOT NULL THEN RETURN result; END IF;
 SELECT * INTO parent FROM public.orders WHERE id=p_order AND user_id=p_user AND checkout_session_id IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO item FROM public.order_items WHERE id=(p->>'itemId')::uuid AND order_id=parent.id AND cancelled_at IS NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO child FROM public.vendor_orders WHERE id=item.vendor_order_id FOR UPDATE;
 qty:=(p->>'quantity')::numeric;
 SELECT COALESCE(SUM(i.quantity),0) INTO existing FROM public.return_items i JOIN public.return_requests r ON r.id=i.return_request_id
  WHERE i.order_item_id=item.id AND r.status<>'rejected';
 IF child.status<>'delivered' OR child.delivered_at IS NULL OR COALESCE((item.commerce_snapshot->>'return_days')::int,0)<=0
    OR child.delivered_at+make_interval(days=>(item.commerce_snapshot->>'return_days')::int)<now()
    OR qty<=0 OR scale(qty)>6 OR existing+qty>item.quantity
    OR (item.commerce_snapshot->>'sell_unit' NOT IN ('meter','centimeter','yard','gram','kilogram') AND mod(qty,1)<>0)
 THEN RAISE EXCEPTION 'The item, quantity or delivery date is outside the return policy.' USING ERRCODE='TP409'; END IF;
 INSERT INTO public.return_requests(order_id,vendor_order_id,user_id,request_type,reason_code,description)
 VALUES(parent.id,child.id,p_user,p->>'type',p->>'reason',p->>'description') RETURNING id INTO return_id;
 INSERT INTO public.return_items(return_request_id,order_item_id,quantity) VALUES(return_id,item.id,qty);
 INSERT INTO public.outbox_events(aggregate_type,aggregate_id,event_type,payload)
 VALUES('return',return_id,'commerce.return.requested',jsonb_build_object('vendorOrderId',child.id));
 PERFORM public.commerce_notify_order(parent.id,'commerce.return.requested','Return request received','Open your order to track the request.');
 RETURN public.commerce_end_command(p_user,scope,p_key,jsonb_build_object('id',return_id,'status','requested'));
END $$;

CREATE FUNCTION public.commerce_return_decision(p_actor uuid,p_org uuid,p_id uuid,p_action text,p_reason text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE r public.return_requests; item public.order_items; parent public.orders; seller uuid; next_status text;
  return_quantity numeric; already_quantity numeric; merchandise bigint; amount bigint; charge uuid; refund uuid;
BEGIN
 IF p_org IS NULL THEN
   IF NOT public.identity_has_permission(p_actor,'commerce.operations') THEN RAISE insufficient_privilege; END IF;
 ELSE seller:=public.market_vendor(p_actor,p_org,'commerce.fulfill'); END IF;
 SELECT rr.* INTO r FROM public.return_requests rr JOIN public.vendor_orders c ON c.id=rr.vendor_order_id
 WHERE rr.id=p_id AND (seller IS NULL OR c.vendor_id=seller);
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO parent FROM public.orders WHERE id=r.order_id FOR UPDATE;
 SELECT * INTO r FROM public.return_requests WHERE id=p_id FOR UPDATE;
 next_status:=CASE WHEN r.status='requested' AND p_action='review' THEN 'under_review'
   WHEN r.status IN ('requested','under_review') AND p_action='approve' THEN 'approved'
   WHEN r.status IN ('requested','under_review') AND p_action='reject' THEN 'rejected'
   WHEN r.status IN ('approved','pickup_scheduled') AND p_action='receive' THEN 'received'
   WHEN r.status='received' AND p_action='inspect' THEN 'inspected'
   WHEN r.status='inspected' AND p_action='refund' AND r.request_type='return_refund' THEN 'refund_initiated'
   END;
 IF next_status IS NULL THEN RAISE EXCEPTION 'This return transition is unavailable.' USING ERRCODE='TP409'; END IF;
 IF p_action='refund' THEN
   SELECT oi.* INTO item FROM public.order_items oi JOIN public.return_items ri ON ri.order_item_id=oi.id WHERE ri.return_request_id=p_id LIMIT 1;
   SELECT quantity INTO return_quantity FROM public.return_items WHERE return_request_id=p_id AND order_item_id=item.id;
   SELECT COALESCE(SUM(i.quantity),0) INTO already_quantity FROM public.return_items i JOIN public.return_requests accepted ON accepted.id=i.return_request_id
     WHERE i.order_item_id=item.id AND accepted.id<>p_id AND accepted.request_type='return_refund' AND accepted.status IN ('refund_initiated','resolved');
   merchandise:=(item.commerce_snapshot->>'subtotalMinor')::bigint-(item.commerce_snapshot->>'discountMinor')::bigint;
   amount:=floor(merchandise::numeric*(already_quantity+return_quantity)/item.quantity)-floor(merchandise::numeric*already_quantity/item.quantity);
   SELECT payment_id INTO charge FROM public.commerce_captures WHERE order_id=parent.id AND applied;
   refund:=public.commerce_open_refund(charge,'return:'||p_id,amount,p_reason,r.user_id,item.id,p_id);
   IF refund IS NULL THEN next_status:='resolved'; END IF;
 END IF;
 UPDATE public.return_requests SET status=next_status,refund_amount_minor=COALESCE(amount,refund_amount_minor) WHERE id=p_id;
 IF next_status IN ('approved','rejected','refund_initiated') THEN
   PERFORM public.commerce_notify_order(parent.id,'commerce.return.'||next_status,
    CASE next_status WHEN 'approved' THEN 'Return approved' WHEN 'rejected' THEN 'Return declined' ELSE 'Refund requested' END,
    'Open your order to see the current return status.');
 END IF;
 PERFORM public.identity_audit(p_actor,'commerce.return.'||next_status,'return_request',p_id,p_request,jsonb_build_object('reason',p_reason));
 RETURN jsonb_build_object('id',p_id,'status',next_status,'refundId',refund);
END $$;

CREATE FUNCTION public.commerce_approve_refund(p_actor uuid,p_refund uuid,p_reason text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE r public.refunds;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'commerce.finance') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO r FROM public.refunds WHERE id=p_refund AND commerce_key IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF r.requested_by=p_actor THEN RAISE insufficient_privilege; END IF;
 IF r.status='initiated' THEN
   UPDATE public.refunds SET status='processing',initiated_by=p_actor WHERE id=p_refund;
   INSERT INTO public.background_jobs(job_type,payload) VALUES('commerce.refund',jsonb_build_object('refundId',p_refund));
   PERFORM public.identity_audit(p_actor,'commerce.refund.approved','refund',p_refund,p_request,jsonb_build_object('reason',p_reason));
 END IF;
 RETURN jsonb_build_object('id',p_refund,'status',CASE WHEN r.status='initiated' THEN 'processing' ELSE r.status END);
END $$;

CREATE FUNCTION public.commerce_refund_job(p_id uuid) RETURNS jsonb
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT jsonb_build_object('id',r.id,'providerRefundId',r.provider_refund_id,'providerPaymentId',p.provider_payment_id,
  'amountMinor',r.amount_minor::text,'currency',r.currency)
 FROM public.refunds r JOIN public.payments p ON p.id=r.payment_id
 WHERE r.id=p_id AND r.status='processing' AND r.commerce_key IS NOT NULL AND p.provider='razorpay'
$$;

CREATE FUNCTION public.commerce_record_refund(p_id uuid,p_provider_id text,p_provider_payment text,p_amount bigint,p_currency text,p_status text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE r public.refunds; pay public.payments; parent public.orders; applied boolean;
BEGIN
 SELECT * INTO r FROM public.refunds WHERE id=p_id AND commerce_key IS NOT NULL;
 IF NOT FOUND THEN RETURN 'missing'; END IF;
 SELECT * INTO pay FROM public.payments WHERE id=r.payment_id;
 SELECT * INTO parent FROM public.orders WHERE id=pay.source_id FOR UPDATE;
 SELECT * INTO pay FROM public.payments WHERE id=r.payment_id FOR UPDATE;
 SELECT * INTO r FROM public.refunds WHERE id=p_id FOR UPDATE;
 IF r.status='processed' THEN RETURN 'processed'; END IF;
 IF r.status<>'processing' OR p_amount<>r.amount_minor OR r.currency IS DISTINCT FROM p_currency OR pay.provider_payment_id IS DISTINCT FROM p_provider_payment
   OR (r.provider_refund_id IS NOT NULL AND r.provider_refund_id<>p_provider_id) THEN
   PERFORM public.commerce_exception('refund:'||r.id,pay.id,r.amount_minor,p_amount,'Refund response did not match the approved operation.');
   RETURN 'mismatch';
 END IF;
 UPDATE public.refunds SET provider_refund_id=p_provider_id,status=CASE p_status WHEN 'processed' THEN 'processed' WHEN 'failed' THEN 'failed' ELSE 'processing' END,
  processed_at=CASE WHEN p_status='processed' THEN now() END WHERE id=p_id;
 IF p_status='failed' THEN
   PERFORM public.commerce_exception('refund:'||r.id,pay.id,r.amount_minor,0,'Provider reported a failed refund. Review before retrying.');
   RETURN 'failed';
 END IF;
 IF p_status<>'processed' THEN RETURN 'processing'; END IF;
 UPDATE public.payments SET refunded_minor=refunded_minor+r.amount_minor,
  status=CASE WHEN refunded_minor+r.amount_minor=amount_minor THEN 'refunded' ELSE 'partially_refunded' END WHERE id=pay.id;
 SELECT c.applied INTO applied FROM public.commerce_captures c WHERE c.payment_id=pay.id;
 IF applied THEN UPDATE public.orders SET refunded_minor=refunded_minor+r.amount_minor WHERE id=parent.id; END IF;
 UPDATE public.return_requests SET status='resolved' WHERE id=r.return_request_id AND status='refund_initiated';
 PERFORM public.commerce_post_ledger('refund',r.id,r.amount_minor,'customer_receivable','escrow_holding',pay.payer_user_id,NULL);
 PERFORM public.commerce_notify_order(parent.id,'commerce.refund.processed','Refund processed','Open your order to see the refund details.');
 RETURN 'processed';
END $$;

CREATE FUNCTION public.commerce_review_product(p_user uuid,p_item uuid,p_stars int,p_title text,p_body text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE reward public.product_reviews; product uuid;
BEGIN
 SELECT v.product_id INTO product FROM public.order_items i JOIN public.orders o ON o.id=i.order_id
  JOIN public.vendor_orders vorder ON vorder.id=i.vendor_order_id JOIN public.product_variants v ON v.id=i.variant_id
 WHERE i.id=p_item AND i.cancelled_at IS NULL AND o.user_id=p_user AND o.checkout_session_id IS NOT NULL AND vorder.delivered_at IS NOT NULL;
 IF NOT FOUND THEN RETURN NULL; END IF;
 INSERT INTO public.product_reviews(product_id,order_item_id,user_id,rating,title,body)
 VALUES(product,p_item,p_user,p_stars,p_title,p_body) ON CONFLICT(order_item_id) DO NOTHING RETURNING * INTO reward;
 IF NOT FOUND THEN RAISE EXCEPTION 'This purchase already has a review.' USING ERRCODE='TP409'; END IF;
 RETURN jsonb_build_object('id',reward.id,'rating',reward.rating);
END $$;

REVOKE ALL ON FUNCTION public.commerce_admin_rate(uuid,jsonb,text),public.commerce_promotion(uuid,uuid,jsonb,text),
 public.commerce_open_refund(uuid,text,bigint,text,uuid,uuid,uuid),public.commerce_cancel_item(uuid,uuid,uuid,uuid,text),
 public.commerce_request_return(uuid,uuid,uuid,jsonb),public.commerce_return_decision(uuid,uuid,uuid,text,text,text),
 public.commerce_approve_refund(uuid,uuid,text,text),public.commerce_refund_job(uuid),
 public.commerce_record_refund(uuid,text,text,bigint,text,text),public.commerce_review_product(uuid,uuid,int,text,text)
 FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.commerce_admin_rate(uuid,jsonb,text),public.commerce_promotion(uuid,uuid,jsonb,text),
   public.commerce_cancel_item(uuid,uuid,uuid,uuid,text),public.commerce_request_return(uuid,uuid,uuid,jsonb),
   public.commerce_return_decision(uuid,uuid,uuid,text,text,text),public.commerce_approve_refund(uuid,uuid,text,text),
   public.commerce_review_product(uuid,uuid,int,text,text) TO tailorpath_api;
  GRANT SELECT ON public.return_requests,public.return_items,public.coupons,public.commerce_captures TO tailorpath_api;
 END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
  GRANT EXECUTE ON FUNCTION public.commerce_refund_job(uuid),public.commerce_record_refund(uuid,text,text,bigint,text,text) TO tailorpath_worker;
 END IF;
END $$;

CREATE FUNCTION public.commerce_resolve_exception(p_actor uuid,p_id uuid,p_reason text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NOT public.identity_has_permission(p_actor,'commerce.finance') THEN RAISE insufficient_privilege; END IF;
 UPDATE public.payment_reconciliation_records SET status='resolved',resolved_by=p_actor,resolved_at=now()
 WHERE id=p_id AND exception_key IS NOT NULL AND status='discrepancy';
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'commerce.exception.resolved','payment_reconciliation_record',p_id,p_request,jsonb_build_object('reason',p_reason));
 RETURN jsonb_build_object('id',p_id,'status','resolved');
END $$;

CREATE FUNCTION public.commerce_support(p_actor uuid,p_order uuid,p_key uuid,p jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE result jsonb; ticket uuid; scope text:='commerce.support';
BEGIN
 result:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('order',p_order));
 IF result IS NOT NULL THEN RETURN result; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.orders WHERE id=p_order AND user_id=p_actor AND checkout_session_id IS NOT NULL) THEN RETURN NULL; END IF;
 INSERT INTO public.support_tickets(user_id,category,subject,related_entity_type,related_entity_id)
 VALUES(p_actor,p->>'reason',p->>'subject','marketplace_order',p_order) RETURNING id INTO ticket;
 INSERT INTO public.ticket_messages(ticket_id,sender_user_id,body) VALUES(ticket,p_actor,p->>'message');
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',ticket,'status','open'));
END $$;
REVOKE ALL ON FUNCTION public.commerce_resolve_exception(uuid,uuid,text,text),public.commerce_support(uuid,uuid,uuid,jsonb) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.commerce_resolve_exception(uuid,uuid,text,text),public.commerce_support(uuid,uuid,uuid,jsonb) TO tailorpath_api;
  GRANT SELECT ON public.support_tickets,public.ticket_messages TO tailorpath_api;
 END IF;
END $$;
