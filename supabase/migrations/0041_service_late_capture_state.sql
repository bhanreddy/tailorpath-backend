CREATE OR REPLACE FUNCTION public.commerce_apply_capture(p_order text,p_ref text,p_value bigint,p_currency text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE pay public.payments; b public.service_bookings; link public.service_payment_purposes; visit public.service_appointments;
 saved public.service_capture_receipts; q public.service_quotes; use_capture boolean; capture uuid;
BEGIN
 IF p_ref IS NULL OR p_order IS NULL THEN RETURN 'mismatch'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('razorpay.capture:'||p_ref,2305));
 SELECT p.* INTO pay FROM public.payments p JOIN public.service_payment_purposes l ON l.payment_id=p.id
  WHERE p.provider='razorpay' AND p.provider_order_id=p_order AND p.intent_state='ready';
 SELECT * INTO saved FROM public.service_capture_receipts WHERE provider_payment_id=p_ref;
 IF saved.provider_payment_id IS NOT NULL THEN
   IF saved.provider_order_id<>p_order THEN
    PERFORM public.commerce_exception('service-cross-order:'||p_ref,pay.id,COALESCE(pay.amount_minor,0),p_value,'Provider capture is associated with a different order.');
    RETURN 'mismatch';
   END IF;
   RETURN CASE WHEN saved.applied THEN 'confirmed' ELSE 'reconciliation' END;
 END IF;
 IF pay.id IS NULL THEN RETURN public.commerce_apply_product_capture(p_order,p_ref,p_value,p_currency); END IF;
 SELECT * INTO link FROM public.service_payment_purposes WHERE payment_id=pay.id;
 SELECT * INTO b FROM public.service_bookings WHERE id=link.booking_id FOR UPDATE;
 SELECT * INTO pay FROM public.payments WHERE id=pay.id FOR UPDATE;
 SELECT * INTO link FROM public.service_payment_purposes WHERE payment_id=pay.id FOR UPDATE;
 IF pay.amount_minor IS DISTINCT FROM p_value OR pay.currency IS DISTINCT FROM p_currency
  OR EXISTS(SELECT 1 FROM public.commerce_captures WHERE provider_payment_id=p_ref) THEN
  PERFORM public.commerce_exception('service-capture-mismatch:'||p_ref,pay.id,pay.amount_minor,p_value,'Provider reference, amount or currency differs from the service charge.');
  RETURN 'mismatch';
 END IF;
 IF link.purpose='repair' THEN
  SELECT * INTO q FROM public.service_quotes WHERE id=link.quote_id FOR UPDATE;
  IF link.charge_state='pending' AND link.expires_at<=clock_timestamp() THEN PERFORM public.service_expire_quote_payment(q.id); END IF;
  use_capture:=link.charge_state='pending' AND link.expires_at>clock_timestamp() AND b.status='quote_approved' AND q.status='approved';
 ELSE
  SELECT * INTO visit FROM public.service_appointments WHERE id=link.appointment_id FOR UPDATE;
  IF visit.status='hold' AND visit.expires_at<=clock_timestamp() THEN PERFORM public.service_expire_appointment(visit.id); END IF;
  use_capture:=link.charge_state='pending' AND b.status='awaiting_payment' AND visit.status='hold'
    AND visit.expires_at>clock_timestamp() AND EXISTS(SELECT 1 FROM public.technicians t
     WHERE t.id=visit.technician_id AND public.service_can_work(t.user_id,t.id));
 END IF;
 use_capture:=COALESCE(use_capture,false) AND pay.provider_payment_id IS NULL;
 IF pay.provider_payment_id IS NULL THEN
   UPDATE public.payments SET provider_payment_id=p_ref,status='captured',captured_at=now() WHERE id=pay.id RETURNING id INTO capture;
   UPDATE public.service_payment_purposes SET charge_state=CASE WHEN use_capture THEN 'applied' ELSE 'reconciliation' END WHERE payment_id=pay.id;
 ELSE
   INSERT INTO public.payments(payer_user_id,source_domain,source_id,provider,provider_order_id,provider_payment_id,currency,amount_minor,status,captured_at)
   VALUES(pay.payer_user_id,'service_booking',b.id,'razorpay',p_order,p_ref,p_currency,p_value,'captured',now()) RETURNING id INTO capture;
 END IF;
 INSERT INTO public.service_capture_receipts VALUES(p_ref,p_order,capture,b.id,use_capture,now());
 PERFORM public.commerce_post_ledger('capture',capture,p_value,'escrow_holding','customer_receivable',b.customer_id,NULL);
 IF NOT use_capture THEN
   PERFORM public.commerce_exception('service-capture:'||p_ref,capture,p_value,p_value,'Service appointment expired or the commercial charge was already applied.');
   PERFORM public.commerce_open_refund(capture,'service-capture:'||p_ref,p_value,'Service capture requires refund review',b.customer_id,NULL,NULL);
   -- An expired hold can cancel the booking earlier in this transaction.
   IF EXISTS(SELECT 1 FROM public.service_bookings WHERE id=b.id AND status='awaiting_payment') THEN
     PERFORM public.service_set_state(b.id,'exception',NULL,'Captured payment requires rescheduling or refund review');
   END IF;
   PERFORM public.service_notify(b.id,b.customer_id,'service.payment.reconciliation','Payment under review','Service operations will review the payment before making a new appointment.');
   RETURN 'reconciliation';
 END IF;
 IF link.purpose<>'repair' THEN PERFORM public.service_offer_appointment(b.id,visit.id,NULL); END IF;
 PERFORM public.service_notify(b.id,b.customer_id,'service.payment.received','Service payment received','Open your booking to review the payment and appointment.');
 RETURN 'confirmed';
END $$;
