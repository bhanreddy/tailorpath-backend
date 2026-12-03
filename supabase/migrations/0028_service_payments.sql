ALTER TABLE public.service_payment_purposes ADD COLUMN expires_at timestamptz;
CREATE TABLE public.service_capture_receipts (
 provider_payment_id text PRIMARY KEY,provider_order_id text NOT NULL,
 payment_id uuid NOT NULL UNIQUE REFERENCES public.payments(id) ON DELETE RESTRICT,
 booking_id uuid NOT NULL REFERENCES public.service_bookings(id) ON DELETE RESTRICT,
 applied boolean NOT NULL,created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.service_capture_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.service_capture_receipts FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.service_refund_cancelled_booking(p_booking uuid,p_actor uuid,p_reason text)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE item record;
BEGIN
 FOR item IN SELECT p.id,p.amount_minor-p.refunded_minor AS amount FROM public.service_payment_purposes link
   JOIN public.payments p ON p.id=link.payment_id WHERE link.booking_id=p_booking AND link.charge_state='applied'
   AND p.status IN ('captured','partially_refunded') ORDER BY p.id
 LOOP
  PERFORM public.commerce_open_refund(item.id,'service-cancel:'||item.id,item.amount,
    COALESCE(p_reason,'Service booking cancelled'),p_actor,NULL,NULL);
 END LOOP;
END $$;

ALTER TABLE public.service_work_orders DROP CONSTRAINT service_work_orders_status_check;
ALTER TABLE public.service_work_orders ADD CHECK(status IN ('authorized','working','awaiting_parts','reported','completed','disputed','void'));

CREATE FUNCTION public.service_expire_quote_payment(p_quote uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; q public.service_quotes; charge public.service_payment_purposes;
BEGIN
 SELECT * INTO q FROM public.service_quotes WHERE id=p_quote;
 IF NOT FOUND THEN RETURN false; END IF;
 SELECT * INTO b FROM public.service_bookings WHERE id=q.booking_id FOR UPDATE;
 SELECT * INTO q FROM public.service_quotes WHERE id=p_quote FOR UPDATE;
 SELECT * INTO charge FROM public.service_payment_purposes WHERE quote_id=p_quote AND charge_state='pending' FOR UPDATE;
 IF NOT FOUND OR charge.expires_at>clock_timestamp() THEN RETURN false; END IF;
 UPDATE public.service_payment_purposes SET charge_state='void' WHERE payment_id=charge.payment_id;
 UPDATE public.service_quotes SET status='expired' WHERE id=p_quote AND status='approved';
 UPDATE public.service_work_orders SET status='void' WHERE quote_id=p_quote AND status='authorized';
 PERFORM public.service_finish_parts(p_quote,NULL,false);
 UPDATE public.service_bookings SET total_authorized_minor=total_authorized_minor-q.payable_total_minor WHERE id=b.id;
 IF b.status='quote_approved' THEN PERFORM public.service_set_state(b.id,'inspection',NULL,'Repair payment expired'); END IF;
 RETURN true;
END $$;

CREATE FUNCTION public.service_set_charge_deadline() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.purpose='repair' THEN
  SELECT GREATEST(now()+interval '10 minutes',LEAST(expires_at,now()+interval '30 minutes')) INTO NEW.expires_at
   FROM public.service_quotes WHERE id=NEW.quote_id;
 ELSE SELECT expires_at INTO NEW.expires_at FROM public.service_appointments WHERE id=NEW.appointment_id; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_service_charge_deadline BEFORE INSERT ON public.service_payment_purposes
 FOR EACH ROW EXECUTE FUNCTION public.service_set_charge_deadline();

ALTER FUNCTION public.commerce_claim_intent(uuid) RENAME TO commerce_claim_product_intent;
CREATE FUNCTION public.commerce_claim_intent(p_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE link public.service_payment_purposes; pay public.payments; first_attempt boolean;
BEGIN
 SELECT * INTO link FROM public.service_payment_purposes WHERE payment_id=p_id;
 IF NOT FOUND THEN RETURN public.commerce_claim_product_intent(p_id); END IF;
 PERFORM 1 FROM public.service_bookings WHERE id=link.booking_id FOR UPDATE;
 SELECT * INTO pay FROM public.payments WHERE id=p_id AND provider='razorpay' FOR UPDATE;
 IF NOT FOUND OR pay.intent_state IN ('ready','exception') OR pay.intent_state IS NULL THEN RETURN NULL; END IF;
 first_attempt:=pay.intent_state='queued';
 IF first_attempt THEN
   SELECT * INTO link FROM public.service_payment_purposes WHERE payment_id=p_id;
   IF link.charge_state<>'pending' OR link.expires_at<=clock_timestamp() THEN
    UPDATE public.payments SET status='cancelled',intent_state='exception' WHERE id=p_id;RETURN NULL;
   END IF;
   UPDATE public.payments SET intent_state='creating',intent_started_at=now() WHERE id=p_id RETURNING * INTO pay;
 END IF;
 RETURN jsonb_build_object('id',pay.id,'amountMinor',pay.amount_minor::text,'currency',pay.currency,'receipt','tp_'||replace(pay.id::text,'-',''),
  'create',first_attempt,'startedAt',pay.intent_started_at);
END $$;

ALTER FUNCTION public.commerce_apply_capture(text,text,bigint,text) RENAME TO commerce_apply_product_capture;
CREATE FUNCTION public.commerce_apply_capture(p_order text,p_ref text,p_value bigint,p_currency text) RETURNS text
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
   IF b.status='awaiting_payment' THEN PERFORM public.service_set_state(b.id,'exception',NULL,'Captured payment requires rescheduling or refund review'); END IF;
   PERFORM public.service_notify(b.id,b.customer_id,'service.payment.reconciliation','Payment under review','Service operations will review the payment before making a new appointment.');
   RETURN 'reconciliation';
 END IF;
 IF link.purpose<>'repair' THEN PERFORM public.service_offer_appointment(b.id,visit.id,NULL); END IF;
 PERFORM public.service_notify(b.id,b.customer_id,'service.payment.received','Service payment received','Open your booking to review the payment and appointment.');
 RETURN 'confirmed';
END $$;

ALTER FUNCTION public.commerce_record_refund(uuid,text,text,bigint,text,text) RENAME TO commerce_record_product_refund;

-- The shared refund posting also serves bookings, which have no product order to notify.
CREATE OR REPLACE FUNCTION public.commerce_notify_order(p_order uuid,p_event text,p_title text,p_text text) RETURNS void
LANGUAGE sql SET search_path=pg_catalog,public AS $$
 WITH event AS (
   INSERT INTO public.outbox_events(aggregate_type,aggregate_id,event_type,payload)
   SELECT 'order',o.id,p_event,'{}' FROM public.orders o WHERE o.id=p_order RETURNING id,aggregate_id
 )
 INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
 SELECT o.user_id,'order',p_title,p_text,'/orders/'||o.id::text,jsonb_build_object('orderId',o.id,'eventId',event.id)
 FROM event JOIN public.orders o ON o.id=event.aggregate_id
$$;

CREATE FUNCTION public.commerce_record_refund(p_id uuid,p_ref text,p_payment text,p_amount bigint,p_currency text,p_status text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; paid public.payments; outcome text; previous text;
BEGIN
 SELECT p.* INTO paid FROM public.payments p JOIN public.refunds r ON r.payment_id=p.id WHERE r.id=p_id;
 IF paid.source_domain='service_booking' THEN
   SELECT * INTO b FROM public.service_bookings WHERE id=paid.source_id FOR UPDATE;
   SELECT status INTO previous FROM public.refunds WHERE id=p_id;
 END IF;
 outcome:=public.commerce_record_product_refund(p_id,p_ref,p_payment,p_amount,p_currency,p_status);
 IF b.id IS NOT NULL AND previous<>'processed' AND outcome='processed' THEN
   PERFORM public.service_notify(b.id,b.customer_id,'service.refund.processed','Service refund processed','Open your booking for the latest payment status.');
 END IF;
 RETURN outcome;
END $$;

CREATE OR REPLACE FUNCTION public.commerce_payment_poll_reference(p_id uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT p.provider_order_id FROM public.payments p WHERE p.id=p_id AND p.provider='razorpay'
  AND p.source_domain IN ('product_order','service_booking') AND p.intent_state='ready' AND p.status='pending'
$$;

REVOKE ALL ON FUNCTION public.service_set_charge_deadline(),public.service_refund_cancelled_booking(uuid,uuid,text),public.service_expire_quote_payment(uuid),
 public.commerce_claim_intent(uuid),public.commerce_apply_capture(text,text,bigint,text),public.commerce_record_refund(uuid,text,text,bigint,text,text)
 FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  REVOKE EXECUTE ON FUNCTION public.commerce_apply_product_capture(text,text,bigint,text) FROM tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.commerce_apply_capture(text,text,bigint,text) TO tailorpath_api;
 END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
  REVOKE EXECUTE ON FUNCTION public.commerce_claim_product_intent(uuid),public.commerce_record_product_refund(uuid,text,text,bigint,text,text)
   FROM tailorpath_worker;
  GRANT EXECUTE ON FUNCTION public.commerce_claim_intent(uuid),public.commerce_record_refund(uuid,text,text,bigint,text,text),
   public.service_expire_quote_payment(uuid) TO tailorpath_worker;
 END IF;
END $$;

CREATE OR REPLACE FUNCTION public.commerce_schedule_reconciliation() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE checkouts int; intents int; refunds_seen int; failures int;
BEGIN
 -- Only one worker sweeps at a time. Claims and queue insertion share a transaction.
 IF NOT pg_try_advisory_xact_lock(72004264) THEN RETURN '{}'::jsonb; END IF;
 WITH due AS (
   SELECT s.id FROM public.checkout_sessions s WHERE s.state='awaiting_payment' AND s.expires_at<=now()
    AND NOT EXISTS(SELECT 1 FROM public.background_jobs j WHERE j.job_type='commerce.expire'
      AND j.status IN ('queued','retry','running') AND j.payload->>'checkoutId'=s.id::text)
   ORDER BY s.expires_at,s.id LIMIT 20
 )
 INSERT INTO public.background_jobs(job_type,payload) SELECT 'commerce.expire',jsonb_build_object('checkoutId',id) FROM due;
 GET DIAGNOSTICS checkouts=ROW_COUNT;
 WITH due AS (
   SELECT p.id FROM public.payments p WHERE p.provider='razorpay' AND p.source_domain IN ('product_order','service_booking')
    AND p.intent_state IN ('creating','ready') AND p.status IN ('created','pending')
    AND p.created_at<=now()-interval '2 minutes' AND p.created_at>now()-interval '2 days'
    AND COALESCE(p.commerce_reconcile_after,p.created_at)<=now()
    AND NOT EXISTS(SELECT 1 FROM public.background_jobs j WHERE j.job_type IN ('commerce.payment_refresh','commerce.payment_intent')
      AND j.status IN ('queued','retry','running') AND j.payload->>'paymentId'=p.id::text)
   ORDER BY COALESCE(p.commerce_reconcile_after,p.created_at),p.id LIMIT 25 FOR UPDATE OF p SKIP LOCKED
 ), claimed AS (
   UPDATE public.payments p SET commerce_reconcile_after=now()+interval '10 minutes' FROM due WHERE p.id=due.id
   RETURNING p.id,p.intent_state
 )
 INSERT INTO public.background_jobs(job_type,payload)
 SELECT CASE WHEN intent_state='creating' THEN 'commerce.payment_intent' ELSE 'commerce.payment_refresh' END,
   jsonb_build_object('paymentId',id) FROM claimed;
 GET DIAGNOSTICS intents=ROW_COUNT;
 WITH due AS (
   SELECT r.id FROM public.refunds r WHERE r.commerce_key IS NOT NULL AND r.status='processing'
    AND COALESCE(r.commerce_reconcile_after,r.updated_at)<=now() AND r.created_at>now()-interval '14 days'
    AND NOT EXISTS(SELECT 1 FROM public.background_jobs j WHERE j.job_type='commerce.refund'
      AND j.status IN ('queued','retry','running') AND j.payload->>'refundId'=r.id::text)
   ORDER BY COALESCE(r.commerce_reconcile_after,r.updated_at),r.id LIMIT 25 FOR UPDATE OF r SKIP LOCKED
 ), claimed AS (
   UPDATE public.refunds r SET commerce_reconcile_after=now()+interval '30 minutes' FROM due WHERE r.id=due.id RETURNING r.id
 )
 INSERT INTO public.background_jobs(job_type,payload) SELECT 'commerce.refund',jsonb_build_object('refundId',id) FROM claimed;
 GET DIAGNOSTICS refunds_seen=ROW_COUNT;
 WITH failures_due AS (
   SELECT j.id,j.job_type,
    COALESCE(CASE WHEN j.job_type IN ('commerce.payment_refresh','commerce.payment_intent') THEN (j.payload->>'paymentId')::uuid END,r.payment_id) AS payment_id
   FROM public.background_jobs j LEFT JOIN public.refunds r ON j.job_type='commerce.refund' AND r.id=(j.payload->>'refundId')::uuid
   WHERE j.status='dead_letter' AND j.job_type IN ('commerce.payment_webhook','commerce.payment_intent','commerce.refund','commerce.payment_refresh')
    AND NOT EXISTS(SELECT 1 FROM public.payment_reconciliation_records pr WHERE pr.exception_key='job:'||j.id::text)
   ORDER BY j.updated_at,j.id LIMIT 50
 )
 INSERT INTO public.payment_reconciliation_records(reconciliation_date,provider,payment_id,expected_minor,reported_minor,status,notes,exception_key)
 SELECT current_date,'razorpay',f.payment_id,COALESCE(p.amount_minor,0),0,'discrepancy','Worker reached retry limit for '||f.job_type,'job:'||f.id
 FROM failures_due f LEFT JOIN public.payments p ON p.id=f.payment_id ON CONFLICT(exception_key) DO NOTHING;
 GET DIAGNOSTICS failures=ROW_COUNT;
 RETURN jsonb_build_object('expiredCheckouts',checkouts,'paymentChecks',intents,'refundChecks',refunds_seen,'deadLetters',failures);
END $$;
