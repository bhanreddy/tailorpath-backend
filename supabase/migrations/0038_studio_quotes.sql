CREATE TABLE public.studio_quotes (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 order_id uuid NOT NULL REFERENCES public.tailoring_orders(id) ON DELETE RESTRICT,
 version int NOT NULL CHECK(version>0),
 status text NOT NULL CHECK(status IN ('draft','shared','accepted','rejected','superseded','converted')),
 terms text NOT NULL,valid_until timestamptz NOT NULL,snapshot jsonb NOT NULL,
 approval_note text,created_by uuid NOT NULL REFERENCES public.profiles(id),created_at timestamptz NOT NULL DEFAULT now(),
 approved_at timestamptz,UNIQUE(order_id,version)
);
CREATE INDEX studio_quote_order ON public.studio_quotes(order_id,version DESC);
ALTER TABLE public.studio_quotes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.studio_quotes FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.studio_guard_quote() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF TG_OP='DELETE' OR (to_jsonb(NEW)-'status'-'approved_at'-'approval_note')<>(to_jsonb(OLD)-'status'-'approved_at'-'approval_note')
 THEN RAISE EXCEPTION 'Quotation versions are immutable.' USING ERRCODE='23514'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER studio_quote_snapshot_immutable BEFORE UPDATE OR DELETE ON public.studio_quotes
 FOR EACH ROW EXECUTE FUNCTION public.studio_guard_quote();

CREATE FUNCTION public.studio_quote_command(p_actor uuid,p_org uuid,p_order uuid,p_key uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b uuid; o public.tailoring_orders; q public.studio_quotes; verb text:=p->>'action'; duration int;
 scope text:='studio.quote:'||p_org; cached jsonb;
BEGIN
 b:=public.studio_business(p_actor,p_org,'studio.orders');
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('orderId',p_order));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 SELECT * INTO o FROM public.tailoring_orders WHERE id=p_order AND tailor_business_id=b AND commercial_snapshot IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF o.status<>'draft' THEN RAISE EXCEPTION 'Quotations belong to an unconfirmed order.' USING ERRCODE='TP409'; END IF;
 SELECT * INTO q FROM public.studio_quotes WHERE order_id=o.id ORDER BY version DESC LIMIT 1 FOR UPDATE;
 IF verb='create' THEN
   IF q.status IN ('accepted','converted') THEN
     RAISE EXCEPTION 'An accepted quotation is locked.' USING ERRCODE='TP409'; END IF;
   IF q.status IN ('draft','shared') THEN UPDATE public.studio_quotes SET status='superseded' WHERE id=q.id; END IF;
   duration:=(p->>'validDays')::int;
   INSERT INTO public.studio_quotes(order_id,version,status,terms,valid_until,created_by,snapshot) VALUES
    (o.id,COALESCE(q.version,0)+1,'draft',p->>'terms',now()+make_interval(days=>duration),p_actor,
     o.commercial_snapshot||jsonb_build_object('dueAt',o.delivery_due_at,'customerId',o.tailor_customer_id,
       'customer',(SELECT full_name FROM public.tailor_customers WHERE id=o.tailor_customer_id),'garments',
       (SELECT jsonb_agg(jsonb_build_object('id',g.id,'title',g.title,'quantity',g.quantity,'pricing',g.pricing_snapshot) ORDER BY g.created_at,g.id)
        FROM public.tailoring_order_items g WHERE g.tailoring_order_id=o.id))) RETURNING * INTO q;
 ELSE
   IF q.id IS DISTINCT FROM (p->>'quoteId')::uuid OR q.version IS DISTINCT FROM (p->>'version')::int OR q.valid_until<=now() THEN
     RAISE EXCEPTION 'This quotation changed or expired.' USING ERRCODE='TP409'; END IF;
   IF verb='share' AND q.status='draft' THEN
     UPDATE public.studio_quotes SET status='shared' WHERE id=q.id RETURNING * INTO q;
   ELSIF verb IN ('accept','reject') AND q.status='shared' THEN
     UPDATE public.studio_quotes SET status=CASE WHEN verb='accept' THEN 'accepted' ELSE 'rejected' END,
       approval_note=p->>'note',approved_at=CASE WHEN verb='accept' THEN now() END WHERE id=q.id RETURNING * INTO q;
   ELSE RAISE EXCEPTION 'This quotation action is unavailable.' USING ERRCODE='TP409'; END IF;
 END IF;
 PERFORM public.identity_audit(p_actor,'studio.quote.'||verb,'studio_quote',q.id,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',q.id,'version',q.version,'status',q.status));
END $$;

CREATE FUNCTION public.studio_require_accepted_quote() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE q public.studio_quotes;
BEGIN
 IF OLD.status<>'draft' OR NEW.status<>'confirmed' THEN RETURN NEW; END IF;
 SELECT * INTO q FROM public.studio_quotes WHERE order_id=NEW.id ORDER BY version DESC LIMIT 1 FOR UPDATE;
 IF NOT FOUND THEN RETURN NEW; END IF;
 IF q.status<>'accepted' THEN RAISE EXCEPTION 'Record approval of the latest quotation before confirming.' USING ERRCODE='TP409'; END IF;
 IF (q.snapshot->>'totalMinor')::bigint<>NEW.total_amount_minor THEN RAISE EXCEPTION 'The draft price changed from the approved quotation.' USING ERRCODE='TP409'; END IF;
 UPDATE public.studio_quotes SET status='converted' WHERE id=q.id;
 RETURN NEW;
END $$;
CREATE TRIGGER studio_confirm_quotation BEFORE UPDATE OF status ON public.tailoring_orders
 FOR EACH ROW WHEN(OLD.commercial_snapshot IS NOT NULL) EXECUTE FUNCTION public.studio_require_accepted_quote();

REVOKE ALL ON FUNCTION public.studio_guard_quote(),public.studio_quote_command(uuid,uuid,uuid,uuid,jsonb,text),
 public.studio_require_accepted_quote() FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT SELECT ON public.studio_quotes TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.studio_quote_command(uuid,uuid,uuid,uuid,jsonb,text) TO tailorpath_api;
 END IF;
END $$;
