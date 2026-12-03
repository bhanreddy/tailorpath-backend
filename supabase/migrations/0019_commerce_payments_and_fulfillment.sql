CREATE TABLE public.commerce_captures (
 provider_payment_id text PRIMARY KEY, payment_id uuid NOT NULL UNIQUE REFERENCES public.payments(id) ON DELETE RESTRICT,
 provider_order_id text NOT NULL, order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
 applied boolean NOT NULL, created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX commerce_one_applied_capture ON public.commerce_captures(order_id) WHERE applied;
CREATE TABLE public.commerce_ledger_transactions (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), kind text NOT NULL CHECK(kind IN ('capture','refund','commission','settlement')),
 reference_id uuid NOT NULL, currency char(3) NOT NULL DEFAULT 'INR', created_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(kind,reference_id)
);
ALTER TABLE public.payment_webhook_events ADD COLUMN payload_sha256 text;
ALTER TABLE public.payment_reconciliation_records ADD COLUMN exception_key text UNIQUE,
 ADD COLUMN resolved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL, ADD COLUMN resolved_at timestamptz;
ALTER TABLE public.refunds ADD COLUMN commerce_key text UNIQUE,
 ADD COLUMN order_item_id uuid REFERENCES public.order_items(id) ON DELETE RESTRICT,
 ADD COLUMN requested_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL;
CREATE UNIQUE INDEX commerce_provider_refund ON public.refunds(provider_refund_id) WHERE commerce_key IS NOT NULL AND provider_refund_id IS NOT NULL;
ALTER TABLE public.shipments ADD COLUMN provider_shipment_id text, ADD COLUMN carrier_url text;
CREATE UNIQUE INDEX commerce_tracking_shipment ON public.shipments(carrier_code,tracking_number) WHERE tracking_number IS NOT NULL;
CREATE INDEX commerce_shipments_vendor_order ON public.shipments(vendor_order_id);

CREATE FUNCTION public.commerce_check_ledger_group() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.financial_ledger_entries WHERE entry_group_id=NEW.id GROUP BY entry_group_id
   HAVING COUNT(*)>=2 AND SUM(CASE WHEN direction='debit' THEN amount_minor ELSE -amount_minor END)=0
      AND bool_and(currency=NEW.currency))
 THEN RAISE EXCEPTION 'Commerce ledger group must balance in one currency' USING ERRCODE='23514'; END IF;
 RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER trg_commerce_ledger_balanced AFTER INSERT ON public.commerce_ledger_transactions
 DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.commerce_check_ledger_group();
CREATE TRIGGER trg_commerce_ledger_group_immutable BEFORE UPDATE OR DELETE ON public.commerce_ledger_transactions
 FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();

CREATE FUNCTION public.commerce_post_ledger(p_kind text,p_ref uuid,p_amount bigint,p_debit text,p_credit text,p_actor uuid,p_org uuid)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE group_id uuid;
BEGIN
 IF p_amount=0 THEN RETURN; END IF;
 INSERT INTO public.commerce_ledger_transactions(kind,reference_id) VALUES(p_kind,p_ref)
 ON CONFLICT(kind,reference_id) DO NOTHING RETURNING id INTO group_id;
 IF group_id IS NULL THEN RETURN; END IF;
 INSERT INTO public.financial_ledger_entries(entry_group_id,account_type,direction,amount_minor,reference_type,reference_id,
  description,owner_user_id,owner_organization_id)
 VALUES(group_id,p_debit,'debit',p_amount,'commerce.'||p_kind,p_ref,p_kind,p_actor,p_org),
       (group_id,p_credit,'credit',p_amount,'commerce.'||p_kind,p_ref,p_kind,p_actor,p_org);
END $$;

CREATE FUNCTION public.commerce_exception(p_key text,p_payment uuid,p_expected bigint,p_reported bigint,p_reason text)
RETURNS void LANGUAGE sql SET search_path=pg_catalog,public AS $$
 INSERT INTO public.payment_reconciliation_records(reconciliation_date,provider,payment_id,expected_minor,reported_minor,status,notes,exception_key)
 VALUES(current_date,'razorpay',p_payment,p_expected,p_reported,'discrepancy',p_reason,p_key)
 ON CONFLICT(exception_key) DO NOTHING
$$;

CREATE FUNCTION public.commerce_expire_checkout(p_id uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE checkout public.checkout_sessions; parent_order uuid; hold record;
BEGIN
 SELECT * INTO checkout FROM public.checkout_sessions WHERE id=p_id FOR UPDATE;
 IF NOT FOUND OR checkout.state NOT IN ('quoted','awaiting_payment') OR checkout.expires_at>clock_timestamp() THEN RETURN false; END IF;
 IF checkout.state='awaiting_payment' THEN
   SELECT id INTO parent_order FROM public.orders WHERE checkout_session_id=p_id FOR UPDATE;
   FOR hold IN SELECT r.id,r.inventory_id,r.quantity FROM public.inventory_reservations r
     JOIN public.inventories i ON i.id=r.inventory_id WHERE r.checkout_session_id=p_id AND r.status='active'
     ORDER BY i.location_id,i.id FOR UPDATE OF i
   LOOP
     UPDATE public.inventories SET reserved_qty=reserved_qty-hold.quantity,version=version+1 WHERE id=hold.inventory_id AND reserved_qty>=hold.quantity;
     IF NOT FOUND THEN RAISE EXCEPTION 'Reserved balance requires reconciliation' USING ERRCODE='TP409'; END IF;
     UPDATE public.inventory_reservations SET status='expired' WHERE id=hold.id;
     PERFORM public.commerce_record_movement(hold.inventory_id,'release',hold.quantity,parent_order,NULL);
   END LOOP;
   UPDATE public.commerce_coupon_holds SET state='released' WHERE checkout_id=p_id AND state='reserved';
   UPDATE public.orders SET status='cancelled',cancelled_at=now(),cancellation_reason='Checkout expired' WHERE id=parent_order;
   UPDATE public.vendor_orders SET status='cancelled' WHERE order_id=parent_order;
   INSERT INTO public.order_status_history(order_id,from_status,to_status,notes) VALUES(parent_order,'pending_payment','cancelled','Checkout expired');
   PERFORM public.commerce_notify_order(parent_order,'commerce.payment.expired','Payment window closed','The stock reservation expired. Open your order for status.');
 END IF;
 UPDATE public.checkout_sessions SET state='expired' WHERE id=p_id;
 RETURN true;
END $$;

CREATE FUNCTION public.commerce_claim_intent(p_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE p public.payments; checkout public.checkout_sessions; first_attempt boolean; session_id uuid;
BEGIN
 SELECT o.checkout_session_id INTO session_id FROM public.payments payment JOIN public.orders o ON o.id=payment.source_id
 WHERE payment.id=p_id AND payment.source_domain='product_order' AND payment.provider='razorpay';
 SELECT * INTO checkout FROM public.checkout_sessions WHERE id=session_id FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO p FROM public.payments WHERE id=p_id FOR UPDATE;
 IF p.intent_state IN ('ready','exception') OR p.intent_state IS NULL THEN RETURN NULL; END IF;
 first_attempt:=p.intent_state='queued';
 IF first_attempt AND (checkout.state<>'awaiting_payment' OR checkout.expires_at<=clock_timestamp()) THEN
   UPDATE public.payments SET status='cancelled',intent_state='exception' WHERE id=p_id;
   RETURN NULL;
 END IF;
 IF first_attempt THEN
   UPDATE public.payments SET intent_state='creating',intent_started_at=now() WHERE id=p_id RETURNING * INTO p;
 END IF;
 RETURN jsonb_build_object('id',p.id,'amountMinor',p.amount_minor::text,'currency',p.currency,
  'receipt','tp_'||replace(p.id::text,'-',''),'create',first_attempt,'startedAt',p.intent_started_at);
END $$;

CREATE FUNCTION public.commerce_attach_intent(p_id uuid,p_order text,p_amount bigint,p_currency text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE p public.payments;
BEGIN
 SELECT * INTO p FROM public.payments WHERE id=p_id AND provider='razorpay' FOR UPDATE;
 IF NOT FOUND OR p.intent_state IS NULL THEN RETURN false; END IF;
 IF p.provider_order_id=p_order THEN RETURN p.amount_minor=p_amount AND p.currency=p_currency; END IF;
 IF p.intent_state<>'creating' OR p.provider_order_id IS NOT NULL OR p.amount_minor<>p_amount OR p.currency<>p_currency THEN
   PERFORM public.commerce_exception('intent:'||p_id,p_id,p.amount_minor,p_amount,'Provider order differs from the checkout intent.');
   RETURN false;
 END IF;
 UPDATE public.payments SET provider_order_id=p_order,intent_state='ready',status='pending' WHERE id=p_id;
 RETURN true;
END $$;

CREATE FUNCTION public.commerce_unresolved_intent(p_id uuid,p_reason text) RETURNS void
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE amount bigint;
BEGIN
 UPDATE public.payments SET intent_state='exception' WHERE id=p_id AND intent_state='creating' RETURNING amount_minor INTO amount;
 IF FOUND THEN PERFORM public.commerce_exception('intent:'||p_id,p_id,amount,0,p_reason); END IF;
END $$;

CREATE FUNCTION public.commerce_notify_order(p_order uuid,p_event text,p_title text,p_text text) RETURNS void
 LANGUAGE sql SET search_path=pg_catalog,public AS $$
 WITH created AS (
   INSERT INTO public.outbox_events(aggregate_type,aggregate_id,event_type,payload)
   VALUES('order',p_order,p_event,'{}') RETURNING id
 )
 INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
 SELECT o.user_id,'order',p_title,p_text,'/orders/'||o.id::text,jsonb_build_object('orderId',p_order,'eventId',created.id)
 FROM public.orders o CROSS JOIN created WHERE o.id=p_order
$$;

CREATE FUNCTION public.commerce_apply_capture(p_order_ref text,p_payment_ref text,p_amount bigint,p_currency text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE p public.payments; parent public.orders; checkout public.checkout_sessions; already public.commerce_captures;
 apply_to_order boolean; capture_id uuid; resume_cart public.carts;
BEGIN
 SELECT * INTO p FROM public.payments WHERE provider='razorpay' AND provider_order_id=p_order_ref
  AND source_domain='product_order' AND intent_state='ready';
 IF NOT FOUND THEN
   PERFORM public.commerce_exception('unlinked:'||p_payment_ref,NULL,0,p_amount,'Captured payment has no known provider order.');
   RETURN 'unlinked';
 END IF;
 SELECT * INTO parent FROM public.orders WHERE id=p.source_id;
 SELECT * INTO checkout FROM public.checkout_sessions WHERE id=parent.checkout_session_id FOR UPDATE;
 SELECT * INTO parent FROM public.orders WHERE id=p.source_id FOR UPDATE;
 SELECT * INTO p FROM public.payments WHERE id=p.id FOR UPDATE;
 SELECT * INTO already FROM public.commerce_captures WHERE provider_payment_id=p_payment_ref;
 IF FOUND THEN
   IF already.order_id<>parent.id THEN
     PERFORM public.commerce_exception('cross-order:'||p_payment_ref,p.id,p.amount_minor,p_amount,'Provider payment is already associated with another order.');
     RETURN 'mismatch';
   END IF;
   RETURN CASE WHEN already.applied THEN 'confirmed' ELSE 'reconciliation' END;
 END IF;
 IF p_amount IS DISTINCT FROM p.amount_minor OR p_currency IS DISTINCT FROM p.currency OR p_currency<>'INR' THEN
   PERFORM public.commerce_exception('amount:'||p_payment_ref,p.id,p.amount_minor,p_amount,'Capture amount or currency differs from the approved checkout.');
   RETURN 'mismatch';
 END IF;
 IF checkout.state='awaiting_payment' AND checkout.expires_at<=clock_timestamp() THEN
   PERFORM public.commerce_expire_checkout(checkout.id);
   checkout.state:='expired';
 END IF;
 apply_to_order:=checkout.state='awaiting_payment' AND parent.status='pending_payment'
   AND p.provider_payment_id IS NULL AND EXISTS(
     SELECT 1 FROM public.inventory_reservations WHERE checkout_session_id=checkout.id AND status='active');
 IF p.provider_payment_id IS NULL THEN
   UPDATE public.payments SET provider_payment_id=p_payment_ref,status='captured',captured_at=now() WHERE id=p.id;
   capture_id:=p.id;
 ELSE
   INSERT INTO public.payments(payer_user_id,source_domain,source_id,provider,provider_payment_id,amount_minor,status,captured_at)
   VALUES(p.payer_user_id,'product_order',parent.id,'razorpay',p_payment_ref,p_amount,'captured',now()) RETURNING id INTO capture_id;
 END IF;
 INSERT INTO public.commerce_captures(provider_payment_id,payment_id,provider_order_id,order_id,applied)
 VALUES(p_payment_ref,capture_id,p_order_ref,parent.id,apply_to_order);
 PERFORM public.commerce_post_ledger('capture',capture_id,p_amount,'escrow_holding','customer_receivable',parent.user_id,NULL);
 IF NOT apply_to_order THEN
   IF checkout.state IN ('expired','awaiting_payment') THEN UPDATE public.checkout_sessions SET state='reconciliation' WHERE id=checkout.id; END IF;
   PERFORM public.commerce_exception('unapplied:'||p_payment_ref,capture_id,0,p_amount,'Payment arrived late or was an additional capture. Review the queued refund.');
   INSERT INTO public.refunds(payment_id,amount_minor,reason,commerce_key)
    VALUES(capture_id,p_amount,'Unapplied payment capture','unapplied:'||p_payment_ref);
   RETURN 'reconciliation';
 END IF;

 UPDATE public.checkout_sessions SET state='confirmed' WHERE id=checkout.id;
 UPDATE public.orders SET status='confirmed',placed_at=now() WHERE id=parent.id;
 UPDATE public.vendor_orders SET status='confirmed' WHERE order_id=parent.id AND status='pending_payment';
 INSERT INTO public.order_status_history(order_id,from_status,to_status,notes) VALUES(parent.id,'pending_payment','confirmed','Provider captured the approved amount');
 INSERT INTO public.coupon_redemptions(coupon_id,user_id,order_id,discount_applied_minor)
   SELECT coupon_id,user_id,parent.id,discount_minor FROM public.commerce_coupon_holds WHERE checkout_id=checkout.id AND state='reserved';
 UPDATE public.commerce_coupon_holds SET state='redeemed' WHERE checkout_id=checkout.id AND state='reserved';
 SELECT * INTO resume_cart FROM public.carts WHERE id=checkout.cart_id FOR UPDATE;
 IF resume_cart.version=checkout.cart_version THEN
   DELETE FROM public.cart_items ci WHERE ci.cart_id=resume_cart.id AND ci.id IN
     (SELECT (l->>'line_id')::uuid FROM jsonb_array_elements(checkout.quote->'lines') l);
   UPDATE public.carts SET version=version+1,applied_coupon_code=NULL WHERE id=resume_cart.id;
 END IF;
 PERFORM public.commerce_notify_order(parent.id,'commerce.order.confirmed','Order confirmed','Your marketplace order is confirmed.');
 RETURN 'confirmed';
END $$;

CREATE FUNCTION public.commerce_notify_seller_order() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.status='confirmed' AND (TG_OP='INSERT' OR OLD.status IS DISTINCT FROM 'confirmed')
   AND EXISTS(SELECT 1 FROM public.orders o WHERE o.id=NEW.order_id AND o.checkout_session_id IS NOT NULL) THEN
   INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
    SELECT o.owner_user_id,'order','New marketplace order','Open your seller workspace to review fulfillment.',
      '/identity/vendor/orders/'||NEW.id::text,jsonb_build_object('vendorOrderId',NEW.id)
    FROM public.vendors v JOIN public.organizations o ON o.id=v.organization_id WHERE v.id=NEW.vendor_id;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_commerce_seller_order_notice AFTER INSERT OR UPDATE OF status ON public.vendor_orders
 FOR EACH ROW EXECUTE FUNCTION public.commerce_notify_seller_order();

CREATE FUNCTION public.commerce_receive_webhook(p_provider text,p_event text,p_kind text,p_hash text,p_data jsonb)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE accepted uuid; original text;
BEGIN
 INSERT INTO public.payment_webhook_events(provider,provider_event_id,event_type,signature_verified,payload,payload_sha256)
 VALUES(p_provider,p_event,p_kind,true,p_data,p_hash) ON CONFLICT(provider,provider_event_id) DO NOTHING RETURNING id INTO accepted;
 IF accepted IS NULL THEN
   SELECT payload_sha256 INTO original FROM public.payment_webhook_events WHERE provider=p_provider AND provider_event_id=p_event;
   IF original IS DISTINCT FROM p_hash THEN RAISE EXCEPTION 'Webhook event identifier conflicts with its original payload.' USING ERRCODE='TP410'; END IF;
   RETURN false;
 END IF;
 INSERT INTO public.background_jobs(job_type,payload) VALUES('commerce.payment_webhook',jsonb_build_object('eventId',accepted));
 RETURN true;
END $$;

CREATE FUNCTION public.commerce_apply_webhook(p_id uuid) RETURNS text
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE e public.payment_webhook_events; result text;
BEGIN
 SELECT * INTO e FROM public.payment_webhook_events WHERE id=p_id AND signature_verified AND provider='razorpay' FOR UPDATE;
 IF NOT FOUND OR e.processing_status IN ('processed','ignored') THEN RETURN 'already_processed'; END IF;
 IF e.event_type IN ('payment.captured','order.paid') AND e.payload->>'status'='captured' THEN
   result:=public.commerce_apply_capture(e.payload->>'orderId',e.payload->>'paymentId',(e.payload->>'amountMinor')::bigint,e.payload->>'currency');
   IF result='unlinked' THEN RETURN result; END IF;
   UPDATE public.payment_webhook_events SET processing_status='processed',processed_at=now(),error_message=NULL WHERE id=p_id;
   RETURN result;
 END IF;
 UPDATE public.payment_webhook_events SET processing_status='ignored',processed_at=now() WHERE id=p_id;
 RETURN 'ignored';
END $$;

CREATE FUNCTION public.commerce_refresh_order_state(p_order uuid) RETURNS text
 LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE next_status text;
BEGIN
 SELECT CASE WHEN bool_and(status='cancelled') THEN 'cancelled'
   WHEN bool_and(status IN ('cancelled','delivered')) THEN 'delivered'
   WHEN bool_or(status IN ('delivery_failed','returned_to_origin','exception')) THEN 'exception'
   WHEN bool_and(status IN ('cancelled','shipped','out_for_delivery')) THEN 'shipped'
   WHEN bool_or(status IN ('cancelled','shipped','out_for_delivery','delivered')) THEN 'partially_fulfilled'
   WHEN bool_and(status IN ('ready_for_pickup','packed')) THEN 'packed'
   WHEN bool_or(status IN ('processing','packed','ready_for_pickup')) THEN 'processing'
   WHEN bool_and(status='pending_payment') THEN 'pending_payment' ELSE 'confirmed' END
 INTO next_status FROM public.vendor_orders WHERE order_id=p_order;
 UPDATE public.orders SET status=next_status WHERE id=p_order;
 RETURN next_status;
END $$;

CREATE FUNCTION public.commerce_fulfill_order(p_actor uuid,p_org uuid,p_child uuid,p_action text,p_payload jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE child public.vendor_orders; parent public.orders; vendor uuid; next_status text; line record; shipment_id uuid;
BEGIN
 IF p_org IS NULL THEN
   IF NOT public.identity_has_permission(p_actor,'commerce.operations') THEN RAISE insufficient_privilege; END IF;
 ELSIF p_action IN ('delivered','delivery-failed','out-for-delivery','rto') THEN
   RAISE insufficient_privilege;
 ELSE vendor:=public.market_vendor(p_actor,p_org,'commerce.fulfill');
 END IF;
 SELECT * INTO child FROM public.vendor_orders WHERE id=p_child AND (vendor IS NULL OR vendor_id=vendor);
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO parent FROM public.orders WHERE id=child.order_id AND checkout_session_id IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO child FROM public.vendor_orders WHERE id=p_child FOR UPDATE;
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

ALTER TABLE public.commerce_captures ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.commerce_ledger_transactions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.commerce_captures,public.commerce_ledger_transactions,public.payments,public.refunds,public.payment_webhook_events
 FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.commerce_check_ledger_group(),public.commerce_post_ledger(text,uuid,bigint,text,text,uuid,uuid),
 public.commerce_exception(text,uuid,bigint,bigint,text),public.commerce_expire_checkout(uuid),public.commerce_claim_intent(uuid),
 public.commerce_attach_intent(uuid,text,bigint,text),public.commerce_unresolved_intent(uuid,text),
 public.commerce_notify_order(uuid,text,text,text),public.commerce_apply_capture(text,text,bigint,text),
 public.commerce_receive_webhook(text,text,text,text,jsonb),public.commerce_apply_webhook(uuid),
 public.commerce_refresh_order_state(uuid),public.commerce_fulfill_order(uuid,uuid,uuid,text,jsonb,text),public.commerce_notify_seller_order()
 FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
   GRANT EXECUTE ON FUNCTION public.commerce_receive_webhook(text,text,text,text,jsonb),
   public.commerce_apply_capture(text,text,bigint,text),public.commerce_fulfill_order(uuid,uuid,uuid,text,jsonb,text) TO tailorpath_api;
   GRANT SELECT ON public.orders,public.vendor_orders,public.order_items,public.order_status_history,public.payments,
    public.shipments,public.shipment_events,public.refunds,public.payment_reconciliation_records,public.commerce_delivery_rates TO tailorpath_api;
 END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
   GRANT EXECUTE ON FUNCTION public.commerce_claim_intent(uuid),public.commerce_attach_intent(uuid,text,bigint,text),
    public.commerce_unresolved_intent(uuid,text),public.commerce_expire_checkout(uuid),public.commerce_apply_webhook(uuid) TO tailorpath_worker;
 END IF;
END $$;
