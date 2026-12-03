-- Bind finance approval to the terms the operator reviewed and preserve in-flight recovery.
ALTER TABLE public.refunds ADD COLUMN approved_provider_payment_id text;
UPDATE public.refunds r SET approved_provider_payment_id=p.provider_payment_id
 FROM public.payments p WHERE p.id=r.payment_id AND r.commerce_key IS NOT NULL AND r.status='processing';

CREATE FUNCTION public.commerce_refund_review_version(r public.refunds,p public.payments)
RETURNS text LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT encode(sha256(convert_to(jsonb_build_array(r.id,r.payment_id,r.currency,r.amount_minor,p.provider,p.provider_payment_id)::text,'UTF8')),'hex')
$$;

CREATE FUNCTION public.commerce_protect_refund_terms()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF OLD.commerce_key IS NOT NULL AND (
  (OLD.commerce_key,OLD.payment_id,OLD.currency,OLD.amount_minor)
    IS DISTINCT FROM (NEW.commerce_key,NEW.payment_id,NEW.currency,NEW.amount_minor)
  OR (OLD.approved_provider_payment_id IS NOT NULL
      AND NEW.approved_provider_payment_id IS DISTINCT FROM OLD.approved_provider_payment_id)
 ) THEN RAISE EXCEPTION 'Refund terms are immutable' USING ERRCODE='TP409'; END IF;
 IF OLD.commerce_key IS NOT NULL AND OLD.status='processing' AND NEW.status='processed' AND
    NEW.approved_provider_payment_id IS DISTINCT FROM (SELECT p.provider_payment_id FROM public.payments p WHERE p.id=NEW.payment_id)
 THEN RAISE EXCEPTION 'Refund payment reference changed after approval' USING ERRCODE='TP409'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_commerce_protect_refund_terms BEFORE UPDATE ON public.refunds
 FOR EACH ROW EXECUTE FUNCTION public.commerce_protect_refund_terms();

DROP FUNCTION public.commerce_approve_refund(uuid,uuid,text,text);
CREATE FUNCTION public.commerce_approve_refund(p_actor uuid,p_refund uuid,p_version text,p_reason text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE r public.refunds; p public.payments;
BEGIN
 IF NOT public.admin_has_permission(p_actor,'commerce.finance') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO r FROM public.refunds WHERE id=p_refund AND commerce_key IS NOT NULL;
 IF NOT FOUND THEN RETURN NULL; END IF;
 -- Keep the shared payment -> refund lock order used during ledger reconciliation.
 SELECT * INTO p FROM public.payments WHERE id=r.payment_id FOR UPDATE;
 SELECT * INTO r FROM public.refunds WHERE id=p_refund FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF r.requested_by=p_actor THEN RAISE insufficient_privilege; END IF;
 IF public.commerce_refund_review_version(r,p) IS DISTINCT FROM p_version THEN
   RAISE EXCEPTION 'Refund terms changed. Reopen the refund before approving it.' USING ERRCODE='TP409';
 END IF;
 IF r.status='initiated' THEN
   IF p.provider<>'razorpay' OR p.provider_payment_id IS NULL OR p.status NOT IN ('captured','partially_refunded')
      OR p.currency IS DISTINCT FROM r.currency OR r.amount_minor>p.amount_minor-p.refunded_minor
   THEN RAISE EXCEPTION 'Refund requires payment reconciliation before approval' USING ERRCODE='TP409'; END IF;
   UPDATE public.refunds SET status='processing',initiated_by=p_actor,approved_provider_payment_id=p.provider_payment_id
    WHERE id=p_refund;
   INSERT INTO public.background_jobs(job_type,payload) VALUES('commerce.refund',jsonb_build_object('refundId',p_refund));
   PERFORM public.identity_audit(p_actor,'commerce.refund.approved','refund',p_refund,p_request,
    jsonb_build_object('reason',p_reason,'reviewVersion',p_version,'amountMinor',r.amount_minor::text,'currency',r.currency));
 END IF;
 RETURN jsonb_build_object('id',p_refund,'status',CASE WHEN r.status='initiated' THEN 'processing' ELSE r.status END);
END $$;

CREATE OR REPLACE FUNCTION public.commerce_refund_job(p_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE refund public.refunds; payment public.payments;
BEGIN
 SELECT * INTO refund FROM public.refunds WHERE id=p_id AND status='processing' AND commerce_key IS NOT NULL;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO payment FROM public.payments WHERE id=refund.payment_id;
 IF payment.provider IS DISTINCT FROM 'razorpay' OR refund.approved_provider_payment_id IS NULL
    OR refund.approved_provider_payment_id IS DISTINCT FROM payment.provider_payment_id
    OR refund.currency IS DISTINCT FROM payment.currency
 THEN RAISE EXCEPTION 'Refund payment reference requires reconciliation' USING ERRCODE='TP409'; END IF;
 RETURN jsonb_build_object('id',refund.id,'providerRefundId',refund.provider_refund_id,
  'providerPaymentId',refund.approved_provider_payment_id,'amountMinor',refund.amount_minor::text,'currency',refund.currency);
END $$;

REVOKE ALL ON FUNCTION public.commerce_refund_review_version(public.refunds,public.payments),
 public.commerce_protect_refund_terms(),public.commerce_approve_refund(uuid,uuid,text,text,text) FROM PUBLIC,anon,authenticated;
DO $$ BEGIN
 IF EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_api') THEN
   GRANT EXECUTE ON FUNCTION public.commerce_refund_review_version(public.refunds,public.payments),
    public.commerce_approve_refund(uuid,uuid,text,text,text) TO tailorpath_api;
 END IF;
END $$;
