ALTER TABLE public.tailor_portfolios
 ADD COLUMN marketplace_review_status text CHECK(marketplace_review_status IN ('submitted','approved','rejected','withdrawn')),
 ADD COLUMN rights_attested_at timestamptz,
 ADD COLUMN moderated_at timestamptz,
 ADD COLUMN moderation_note text;
CREATE INDEX marketplace_tailor_portfolio ON public.tailor_portfolios(tailor_business_id,id)
 WHERE marketplace_review_status='approved' AND is_active;
CREATE INDEX marketplace_public_tailor_city ON public.tailor_businesses(lower(city),organization_id)
 WHERE studio_settings->'publicListed'='true'::jsonb;

CREATE TABLE public.tailoring_marketplace_reviews (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),order_id uuid NOT NULL UNIQUE REFERENCES public.tailoring_orders(id),
 score integer NOT NULL CHECK(score BETWEEN 1 AND 5),comment text,
 status text NOT NULL DEFAULT 'pending' CHECK(status IN ('pending','published','rejected')),
 created_at timestamptz NOT NULL DEFAULT now(),moderated_at timestamptz
);
ALTER TABLE public.tailoring_marketplace_reviews ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.tailoring_marketplace_reviews,public.tailor_portfolios FROM PUBLIC,anon,authenticated;
CREATE INDEX tailoring_public_review ON public.tailoring_marketplace_reviews(id,order_id) WHERE status='published';

CREATE FUNCTION public.market_tailor_portfolio(p_actor uuid,p_org uuid,p_id uuid,p jsonb,p_trace text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b uuid; entry public.tailor_portfolios;
BEGIN
 b:=public.studio_business(p_actor,p_org,'studio.designs');
 IF b IS NULL THEN RAISE insufficient_privilege; END IF;
 IF p->>'action'='withdraw' THEN
   UPDATE public.tailor_portfolios SET is_active=false,marketplace_review_status='withdrawn'
    WHERE id=p_id AND tailor_business_id=b AND marketplace_review_status IN ('submitted','approved','rejected') RETURNING * INTO entry;
 ELSE
   IF p_id IS NOT NULL OR p->>'action' IS DISTINCT FROM 'submit' OR (p->>'confirmRights')::boolean IS DISTINCT FROM true THEN
     RAISE invalid_parameter_value; END IF;
   INSERT INTO public.tailor_portfolios(tailor_business_id,garment_type_id,title,description,starting_price_minor,
        turnaround_days,media_urls,is_active,marketplace_review_status,rights_attested_at)
   VALUES(b,(p->>'garmentTypeId')::uuid,p->>'title',p->>'description',(p->>'startingPriceMinor')::bigint,
     (p->>'turnaroundDays')::int,p->'images',false,'submitted',now()) RETURNING * INTO entry;
 END IF;
 IF entry.id IS NULL THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'marketplace.portfolio.'||(p->>'action'),'tailor_portfolio',entry.id,p_trace);
 RETURN jsonb_build_object('id',entry.id,'status',entry.marketplace_review_status);
END $$;

CREATE FUNCTION public.market_review_tailor_order(p_actor uuid,p_order uuid,p_key uuid,p jsonb,p_trace text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE saved uuid; cached jsonb; scope text:='marketplace.tailor.review';
BEGIN
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('orderId',p_order));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 PERFORM 1 FROM public.tailoring_orders o JOIN public.tailoring_requests r ON r.converted_tailoring_order_id=o.id
   WHERE o.id=p_order AND r.customer_id=p_actor AND r.marketplace_version IS NOT NULL AND o.status='delivered' FOR SHARE OF o;
 IF NOT FOUND THEN RETURN NULL; END IF;
 INSERT INTO public.tailoring_marketplace_reviews(order_id,score,comment)
 VALUES(p_order,(p->>'score')::int,p->>'comment') RETURNING id INTO saved;
 PERFORM public.identity_audit(p_actor,'marketplace.tailor.review.submitted','tailoring_review',saved,p_trace);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',saved,'status','pending'));
END $$;

CREATE FUNCTION public.market_moderate_tailor_content(p_actor uuid,p_id uuid,p_kind text,p_status text,p_reason text,p_trace text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE saved uuid;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'marketplace.manage') THEN RAISE insufficient_privilege; END IF;
 IF p_status NOT IN ('approved','rejected') THEN RAISE invalid_parameter_value; END IF;
 IF p_kind='portfolio' THEN
   UPDATE public.tailor_portfolios SET marketplace_review_status=p_status,is_active=p_status='approved',
     moderated_at=now(),moderation_note=p_reason
     WHERE id=p_id AND rights_attested_at IS NOT NULL AND marketplace_review_status IN ('submitted','approved') RETURNING id INTO saved;
 ELSIF p_kind='review' THEN
   UPDATE public.tailoring_marketplace_reviews SET status=CASE WHEN p_status='approved' THEN 'published' ELSE 'rejected' END,moderated_at=now()
     WHERE id=p_id AND status IN ('pending','published') RETURNING id INTO saved;
 ELSE RAISE invalid_parameter_value; END IF;
 IF saved IS NULL THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'marketplace.tailor.'||p_kind||'.'||p_status,'tailoring_content',saved,p_trace,jsonb_build_object('reason',p_reason));
 RETURN jsonb_build_object('id',saved,'status',p_status);
END $$;

CREATE VIEW public.market_published_tailor_reviews AS
 SELECT r.id,t.organization_id AS tailor_id,r.score,r.comment,r.created_at
 FROM public.tailoring_marketplace_reviews r JOIN public.tailoring_orders o ON o.id=r.order_id
 JOIN public.tailor_businesses t ON t.id=o.tailor_business_id JOIN public.market_tailors v ON v.id=t.organization_id
 WHERE r.status='published';
CREATE VIEW public.market_tailor_ratings AS
 SELECT tailor_id,round(avg(score)::numeric,1) AS average,count(*)::int AS count
 FROM public.market_published_tailor_reviews GROUP BY tailor_id;

REVOKE ALL ON public.market_published_tailor_reviews,public.market_tailor_ratings FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.market_tailor_portfolio(uuid,uuid,uuid,jsonb,text),
 public.market_review_tailor_order(uuid,uuid,uuid,jsonb,text),public.market_moderate_tailor_content(uuid,uuid,text,text,text,text)
 FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  CREATE POLICY marketplace_reviews_api ON public.tailoring_marketplace_reviews FOR SELECT TO tailorpath_api USING (true);
  CREATE POLICY marketplace_portfolio_api ON public.tailor_portfolios FOR SELECT TO tailorpath_api USING (true);
  GRANT SELECT ON public.tailoring_marketplace_reviews,public.tailor_portfolios,public.market_published_tailor_reviews,public.market_tailor_ratings TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.market_tailor_portfolio(uuid,uuid,uuid,jsonb,text),
    public.market_review_tailor_order(uuid,uuid,uuid,jsonb,text),public.market_moderate_tailor_content(uuid,uuid,text,text,text,text) TO tailorpath_api;
 END IF;
END
$migration$;
