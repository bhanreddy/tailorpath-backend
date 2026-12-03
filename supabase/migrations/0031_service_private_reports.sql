CREATE TABLE public.service_documents (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),booking_id uuid NOT NULL UNIQUE REFERENCES public.service_bookings(id) ON DELETE RESTRICT,
 status text NOT NULL DEFAULT 'queued' CHECK(status IN ('queued','ready')),snapshot jsonb NOT NULL,
 storage_path text GENERATED ALWAYS AS ('service/'||booking_id::text||'/'||id::text||'.pdf') STORED,
 created_at timestamptz NOT NULL DEFAULT now(),ready_at timestamptz
);
ALTER TABLE public.service_documents ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.service_documents FROM PUBLIC,anon,authenticated;
CREATE TRIGGER trg_service_documents_immutable BEFORE UPDATE OR DELETE ON public.service_documents
 FOR EACH ROW EXECUTE FUNCTION public.commerce_lock_issued_document();

CREATE FUNCTION public.service_queue_report() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE work public.service_work_orders; dossier jsonb; doc uuid;
BEGIN
 IF NEW.status<>'completed' OR OLD.status='completed' OR NEW.pricing_snapshot IS NULL THEN RETURN NEW; END IF;
 SELECT * INTO work FROM public.service_work_orders WHERE booking_id=NEW.id AND status='completed';
 IF NOT FOUND THEN RETURN NEW; END IF;
 dossier:=jsonb_build_object(
  'reference',NEW.booking_number,'date',NEW.completed_at,'machineBrand',NEW.machine_brand,'machineModel',NEW.machine_model,
  'serviceName',(SELECT name FROM public.services WHERE id=NEW.service_id),
  'technician',(SELECT display_name FROM public.technicians WHERE id=work.technician_id),'outcome',work.completion->>'outcome',
  'notes',work.completion->>'notes','reportedIssue',NEW.issue_summary,
  'findings',COALESCE((SELECT jsonb_agg(diagnosis_summary ORDER BY created_at,id) FROM public.inspection_reports WHERE booking_id=NEW.id),'[]'),
  'quote',(SELECT q.snapshot-'lines'||jsonb_build_object('lines',(SELECT jsonb_agg(l-'part') FROM jsonb_array_elements(q.snapshot->'lines') l))
    FROM public.service_quotes q WHERE q.id=work.quote_id),
  'payments',COALESCE((SELECT jsonb_agg(jsonb_build_object('purpose',l.purpose,'status',p.status,'reference',p.payment_number,
    'paidMinor',p.amount_minor::text,'refundedMinor',p.refunded_minor::text) ORDER BY l.created_at,l.payment_id)
    FROM public.service_payment_purposes l JOIN public.payments p ON p.id=l.payment_id WHERE l.booking_id=NEW.id AND l.charge_state='applied'),'[]'),
  'warranty',(SELECT jsonb_build_object('code',w.warranty_code,'expires',w.expires_at,'coverage',w.coverage_summary)
    FROM public.service_warranties w WHERE w.booking_id=NEW.id)
 );
 INSERT INTO public.service_documents(booking_id,snapshot) VALUES(NEW.id,dossier) ON CONFLICT(booking_id) DO NOTHING RETURNING id INTO doc;
 IF doc IS NOT NULL THEN INSERT INTO public.background_jobs(job_type,payload) VALUES('service.publish_report',jsonb_build_object('documentId',doc)); END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_service_queue_report AFTER UPDATE OF status ON public.service_bookings FOR EACH ROW EXECUTE FUNCTION public.service_queue_report();

CREATE FUNCTION public.service_report_job(p_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT snapshot||jsonb_build_object('path',storage_path) FROM public.service_documents WHERE id=p_id AND status='queued'
$$;

CREATE FUNCTION public.service_report_published(p_id uuid) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 UPDATE public.service_documents SET status='ready',ready_at=now() WHERE id=p_id AND status='queued'
$$;
REVOKE ALL ON FUNCTION public.service_queue_report(),public.service_report_job(uuid),public.service_report_published(uuid) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN GRANT SELECT ON public.service_documents TO tailorpath_api; END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
  GRANT EXECUTE ON FUNCTION public.service_report_job(uuid),public.service_report_published(uuid) TO tailorpath_worker;
 END IF;
END $$;

CREATE TABLE public.service_evidence (
 id uuid PRIMARY KEY,booking_id uuid NOT NULL REFERENCES public.service_bookings(id) ON DELETE RESTRICT,
 created_by uuid NOT NULL REFERENCES public.profiles(id),kind text NOT NULL CHECK(kind IN ('issue','inspection','completion','dispute')),
 content_type text NOT NULL CHECK(content_type IN ('image/jpeg','image/png')),
 created_at timestamptz NOT NULL DEFAULT now(),
 path text GENERATED ALWAYS AS (booking_id::text||'/'||id::text) STORED
);
CREATE INDEX service_evidence_booking ON public.service_evidence(booking_id,id);
ALTER TABLE public.service_evidence ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.service_evidence FROM PUBLIC,anon,authenticated;
CREATE FUNCTION public.service_record_evidence(p_actor uuid,p_booking uuid,p_id uuid,p_kind text,p_type text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE customer uuid; actor_allowed boolean;
BEGIN
 SELECT customer_id INTO customer FROM public.service_bookings WHERE id=p_booking AND pricing_snapshot IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 actor_allowed:=(customer=p_actor AND p_kind IN ('issue','dispute')) OR
  (p_kind IN ('inspection','completion') AND EXISTS(SELECT 1 FROM public.service_appointments a
    WHERE a.booking_id=p_booking AND a.status='in_progress' AND public.service_can_work(p_actor,a.technician_id)));
 IF NOT actor_allowed THEN RETURN NULL; END IF;
 IF (SELECT count(*) FROM public.service_evidence WHERE booking_id=p_booking AND kind=p_kind)>=10 THEN
   RAISE EXCEPTION 'This evidence category already has ten photos.' USING ERRCODE='TP409';
 END IF;
 INSERT INTO public.service_evidence(id,booking_id,created_by,kind,content_type) VALUES(p_id,p_booking,p_actor,p_kind,p_type);
 PERFORM public.identity_audit(p_actor,'service.evidence.uploaded','service_booking',p_booking,p_request,jsonb_build_object('evidenceId',p_id));
 RETURN jsonb_build_object('id',p_id);
END $$;
REVOKE ALL ON FUNCTION public.service_record_evidence(uuid,uuid,uuid,text,text,text) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT SELECT ON public.service_evidence TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.service_record_evidence(uuid,uuid,uuid,text,text,text) TO tailorpath_api;
 END IF;
END $$;
