CREATE TABLE public.tailoring_request_attachments (
 id uuid PRIMARY KEY,request_id uuid NOT NULL REFERENCES public.tailoring_requests(id) ON DELETE RESTRICT,
 object_path text NOT NULL UNIQUE,created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX tailoring_attachment_request ON public.tailoring_request_attachments(request_id,id);
ALTER TABLE public.tailoring_request_attachments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.tailoring_request_attachments FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.market_attach_tailoring_reference(p_user uuid,p_request uuid,p_media uuid,p_trace text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 PERFORM 1 FROM public.tailoring_requests WHERE id=p_request AND customer_id=p_user AND marketplace_version IS NOT NULL
   AND status='draft' FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF (SELECT count(*) FROM public.tailoring_request_attachments WHERE request_id=p_request)>=8
 THEN RAISE EXCEPTION 'A request can have at most eight reference images.' USING ERRCODE='TP409'; END IF;
 INSERT INTO public.tailoring_request_attachments(id,request_id,object_path)
 VALUES(p_media,p_request,'tailoring-request/'||p_request::text||'/'||p_media::text);
 PERFORM public.identity_audit(p_user,'marketplace.tailoring.reference.attached','tailoring_request',p_request,p_trace);
 RETURN jsonb_build_object('id',p_media);
END $$;

CREATE FUNCTION public.market_tailoring_reference_access(p_user uuid,p_org uuid,p_request uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT EXISTS(
  SELECT 1 FROM public.tailoring_requests r WHERE r.id=p_request AND marketplace_version IS NOT NULL AND (
   r.customer_id=p_user OR (
    p_org IS NOT NULL AND public.identity_org_permission(p_user,p_org,'studio.orders')
      AND EXISTS(SELECT 1 FROM public.tailoring_request_recipients x
        JOIN public.tailor_businesses t ON t.id=x.business_id
        JOIN public.organizations o ON o.id=t.organization_id AND o.is_active AND o.verification_status='approved'
        WHERE x.request_id=r.id AND x.active AND t.organization_id=p_org AND (
          (r.status='submitted' AND r.expires_at>now()) OR
          (r.status='converted_to_order' AND r.tailor_business_id=t.id)
        ))
   )
  )
 )
$$;

CREATE TABLE public.tailoring_marketplace_cases (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),order_id uuid NOT NULL REFERENCES public.tailoring_orders(id),
 garment_id uuid NOT NULL REFERENCES public.tailoring_order_items(id),reason text NOT NULL,
 description text NOT NULL,created_at timestamptz NOT NULL DEFAULT now(),
 status text NOT NULL DEFAULT 'requested' CHECK(status IN ('requested','acknowledged','closed')),
 UNIQUE(garment_id)
);
CREATE INDEX tailoring_case_order ON public.tailoring_marketplace_cases(order_id,id);
ALTER TABLE public.tailoring_marketplace_cases ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.tailoring_marketplace_cases FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.market_tailoring_alteration(p_customer uuid,p_order uuid,p_key uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE r public.tailoring_requests; c_id uuid; cached jsonb; scope text:='marketplace.tailoring.alteration';
BEGIN
 cached:=public.commerce_begin_command(p_customer,scope,p_key,p||jsonb_build_object('order',p_order));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 SELECT * INTO r FROM public.tailoring_requests WHERE converted_tailoring_order_id=p_order AND customer_id=p_customer
  AND marketplace_version IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.tailoring_order_items g WHERE g.tailoring_order_id=p_order
   AND g.id=(p->>'garmentId')::uuid AND g.item_status='delivered')
 THEN RAISE EXCEPTION 'Choose a delivered garment for an alteration review.' USING ERRCODE='TP409'; END IF;
 INSERT INTO public.tailoring_marketplace_cases(order_id,garment_id,reason,description)
 VALUES(p_order,(p->>'garmentId')::uuid,p->>'reason',p->>'description') RETURNING id INTO c_id;
 INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
 SELECT o.owner_user_id,'order','Garment alteration requested','Review the request and agreed alteration terms in Studio.',
   '/studio/marketplace',jsonb_build_object('caseId',c_id)
 FROM public.tailor_businesses t JOIN public.organizations o ON o.id=t.organization_id WHERE t.id=r.tailor_business_id;
 PERFORM public.identity_audit(p_customer,'marketplace.tailoring.alteration.requested','tailoring_case',c_id,p_request);
 RETURN public.commerce_end_command(p_customer,scope,p_key,jsonb_build_object('id',c_id,'status','requested'));
END $$;

CREATE FUNCTION public.market_review_tailoring_alteration(p_actor uuid,p_org uuid,p_case uuid,p_status text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b uuid; c public.tailoring_marketplace_cases;
BEGIN
 b:=public.studio_business(p_actor,p_org,'studio.orders');
 SELECT x.* INTO c FROM public.tailoring_marketplace_cases x JOIN public.tailoring_orders o ON o.id=x.order_id
   WHERE x.id=p_case AND o.tailor_business_id=b FOR UPDATE OF x;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF NOT ((c.status='requested' AND p_status='acknowledged') OR (c.status='acknowledged' AND p_status='closed'))
 THEN RAISE EXCEPTION 'This alteration transition is unavailable.' USING ERRCODE='TP409'; END IF;
 UPDATE public.tailoring_marketplace_cases SET status=p_status WHERE id=p_case;
 PERFORM public.identity_audit(p_actor,'marketplace.tailoring.alteration.'||p_status,'tailoring_case',p_case,p_request);
 RETURN jsonb_build_object('id',p_case,'status',p_status);
END $$;

CREATE FUNCTION public.market_notify_tailoring_appointment() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.tailoring_order_id IS NOT NULL AND (TG_OP='INSERT' OR OLD.status IS DISTINCT FROM NEW.status OR OLD.scheduled_at IS DISTINCT FROM NEW.scheduled_at) THEN
  INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
   SELECT r.customer_id,'order','Tailoring appointment updated','Open your garment booking to review the appointment.',
     '/tailoring/bookings/'||NEW.tailoring_order_id,jsonb_build_object('orderId',NEW.tailoring_order_id)
   FROM public.tailoring_requests r WHERE r.converted_tailoring_order_id=NEW.tailoring_order_id AND r.marketplace_version IS NOT NULL;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER market_notify_tailoring_appointment AFTER INSERT OR UPDATE OF status,scheduled_at ON public.appointments
 FOR EACH ROW EXECUTE FUNCTION public.market_notify_tailoring_appointment();

REVOKE ALL ON FUNCTION public.market_attach_tailoring_reference(uuid,uuid,uuid,text),
 public.market_tailoring_reference_access(uuid,uuid,uuid),public.market_tailoring_alteration(uuid,uuid,uuid,jsonb,text),
 public.market_review_tailoring_alteration(uuid,uuid,uuid,text,text),public.market_notify_tailoring_appointment()
 FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  CREATE POLICY marketplace_attachment_api ON public.tailoring_request_attachments FOR SELECT TO tailorpath_api USING (true);
  CREATE POLICY marketplace_cases_api ON public.tailoring_marketplace_cases FOR SELECT TO tailorpath_api USING (true);
  GRANT SELECT ON public.tailoring_request_attachments,public.tailoring_marketplace_cases,
   public.studio_garment_events,public.studio_material_events TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.market_attach_tailoring_reference(uuid,uuid,uuid,text),
   public.market_tailoring_reference_access(uuid,uuid,uuid),public.market_tailoring_alteration(uuid,uuid,uuid,jsonb,text),
   public.market_review_tailoring_alteration(uuid,uuid,uuid,text,text) TO tailorpath_api;
 END IF;
END
$migration$;
