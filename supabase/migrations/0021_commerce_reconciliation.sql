ALTER TABLE public.payments ADD COLUMN commerce_reconcile_after timestamptz;
ALTER TABLE public.refunds ADD COLUMN commerce_reconcile_after timestamptz;
CREATE INDEX commerce_poll_orders ON public.payments(created_at,id) WHERE intent_state IN ('creating','ready') AND status IN ('created','pending');
CREATE INDEX commerce_poll_refunds ON public.refunds(updated_at,id) WHERE commerce_key IS NOT NULL AND status='processing';
CREATE INDEX commerce_dead_letter_jobs ON public.background_jobs(updated_at,id)
 WHERE status='dead_letter' AND job_type IN ('commerce.payment_webhook','commerce.payment_intent','commerce.refund','commerce.payment_refresh');

CREATE FUNCTION public.commerce_schedule_reconciliation() RETURNS jsonb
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
   SELECT p.id FROM public.payments p WHERE p.provider='razorpay' AND p.source_domain='product_order'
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

CREATE FUNCTION public.commerce_payment_poll_reference(p_id uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT p.provider_order_id FROM public.payments p WHERE p.id=p_id AND p.provider='razorpay'
   AND p.source_domain='product_order' AND p.intent_state='ready' AND p.status='pending'
$$;

REVOKE ALL ON FUNCTION public.commerce_schedule_reconciliation(),public.commerce_payment_poll_reference(uuid) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
   GRANT EXECUTE ON FUNCTION public.commerce_schedule_reconciliation(),public.commerce_payment_poll_reference(uuid) TO tailorpath_worker;
 END IF;
END $$;
