CREATE TABLE public.studio_documents (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 business_id uuid NOT NULL REFERENCES public.tailor_businesses(id) ON DELETE RESTRICT,
 order_id uuid NOT NULL REFERENCES public.tailoring_orders(id) ON DELETE RESTRICT,
 sequence int NOT NULL CHECK(sequence>0),number text NOT NULL,
 kind text NOT NULL CHECK(kind IN ('payment_receipt','order_statement','final_bill')),
 document_key text NOT NULL,status text NOT NULL DEFAULT 'queued' CHECK(status IN ('queued','ready')),
 snapshot jsonb NOT NULL,created_at timestamptz NOT NULL DEFAULT now(),ready_at timestamptz,
 storage_path text GENERATED ALWAYS AS ('studio/'||business_id::text||'/'||id::text||'.pdf') STORED,
 UNIQUE(business_id,sequence),UNIQUE(order_id,kind,document_key)
);
CREATE INDEX studio_documents_order ON public.studio_documents(business_id,order_id,id);
ALTER TABLE public.studio_documents ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.studio_documents FROM PUBLIC,anon,authenticated;
CREATE TRIGGER studio_document_immutable BEFORE UPDATE OR DELETE ON public.studio_documents
 FOR EACH ROW EXECUTE FUNCTION public.commerce_lock_issued_document();

CREATE FUNCTION public.studio_issue_document(p_actor uuid,p_org uuid,p_order uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; o public.tailoring_orders; b public.tailor_businesses; dossier jsonb; d public.studio_documents;
 r public.studio_receipts; doc_kind text:=p->>'kind'; token text; lines jsonb; payment jsonb;
 total bigint; tax bigint; paid bigint; at_time timestamptz:=now();
BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.finance');
 SELECT * INTO o FROM public.tailoring_orders WHERE id=p_order AND tailor_business_id=business AND commercial_snapshot IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF o.confirmed_at IS NULL OR o.status='cancelled' THEN RAISE EXCEPTION 'A confirmed order is required.' USING ERRCODE='TP409'; END IF;
 SELECT * INTO b FROM public.tailor_businesses WHERE id=business FOR UPDATE;
 IF doc_kind='final_bill' AND o.status NOT IN ('ready','delivered') THEN RAISE EXCEPTION 'Every garment must be ready or delivered before issuing the final bill.' USING ERRCODE='TP409'; END IF;
 IF doc_kind='payment_receipt' THEN
  SELECT * INTO r FROM public.studio_receipts WHERE id=(p->>'receiptId')::uuid AND order_id=o.id;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF r.reversed_at IS NOT NULL THEN RAISE EXCEPTION 'The payment was reversed.' USING ERRCODE='TP409'; END IF;
  token:=r.id::text;
 END IF;
 SELECT COALESCE(jsonb_agg(jsonb_build_object('description',title,'quantity',quantity,'totalMinor',pricing_snapshot->>'totalMinor',
  'baseMinor',pricing_snapshot->>'baseMinor','additionsMinor',pricing_snapshot->>'additionsMinor','discountMinor',pricing_snapshot->>'discountMinor',
  'taxMinor',pricing_snapshot->>'taxMinor') ORDER BY created_at,id),'[]'),
  COALESCE(sum((pricing_snapshot->>'totalMinor')::bigint),0),COALESCE(sum((pricing_snapshot->>'taxMinor')::bigint),0)
 INTO lines,total,tax FROM public.tailoring_order_items WHERE tailoring_order_id=o.id AND item_status<>'cancelled';
 SELECT COALESCE(jsonb_agg(jsonb_build_object('amountMinor',amount_minor::text,'method',method,'reference',external_reference,
   'date',recorded_at,'reversedAt',reversed_at) ORDER BY recorded_at DESC,id DESC),'[]'),
   COALESCE(sum(amount_minor) FILTER(WHERE reversed_at IS NULL),0)
 INTO payment,paid FROM public.studio_receipts WHERE order_id=o.id;
 paid:=paid+o.advance_paid_minor;
 dossier:=jsonb_build_object('business',b.business_name,'city',b.city,'pin',trim(b.pin_code),'orderNumber',o.order_number,
  'customer',(SELECT full_name FROM public.tailor_customers WHERE id=o.tailor_customer_id),'dueAt',o.delivery_due_at,
  'lines',lines,'totalMinor',total::text,'taxMinor',tax::text,'recordedMinor',paid::text,
  'outstandingMinor',GREATEST(total-paid,0)::text,'payments',payment,'kind',doc_kind,
  'receipt',CASE WHEN r.id IS NOT NULL THEN jsonb_build_object('id',r.id,'amountMinor',r.amount_minor::text,'method',r.method,'reference',r.external_reference,'date',r.recorded_at) END);
 token:=COALESCE(token,CASE WHEN doc_kind='final_bill' THEN 'final' ELSE encode(sha256(convert_to(dossier::text,'UTF8')),'hex') END);
 SELECT * INTO d FROM public.studio_documents WHERE order_id=o.id AND kind=doc_kind AND document_key=token;
 IF FOUND THEN RETURN jsonb_build_object('id',d.id,'number',d.number,'status',d.status); END IF;
 INSERT INTO public.studio_documents(business_id,order_id,sequence,number,kind,document_key,snapshot)
 VALUES(business,o.id,b.next_invoice_seq,b.invoice_prefix||'-'||b.next_invoice_seq::text,doc_kind,token,dossier||jsonb_build_object('issuedAt',at_time))
 RETURNING * INTO d;
 UPDATE public.tailor_businesses SET next_invoice_seq=next_invoice_seq+1 WHERE id=business;
 INSERT INTO public.background_jobs(job_type,payload) VALUES('studio.publish_document',jsonb_build_object('documentId',d.id));
 PERFORM public.identity_audit(p_actor,'studio.document.issued','studio_document',d.id,p_request);
 RETURN jsonb_build_object('id',d.id,'number',d.number,'status',d.status);
END $$;

CREATE FUNCTION public.studio_document_job(p_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT snapshot||jsonb_build_object('path',storage_path,'number',number) FROM public.studio_documents WHERE id=p_id AND status='queued'
$$;
CREATE FUNCTION public.studio_document_published(p_id uuid) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 UPDATE public.studio_documents SET status='ready',ready_at=now() WHERE id=p_id AND status='queued'
$$;
REVOKE ALL ON FUNCTION public.studio_issue_document(uuid,uuid,uuid,jsonb,text),public.studio_document_job(uuid),
 public.studio_document_published(uuid) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT SELECT ON public.studio_documents TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.studio_issue_document(uuid,uuid,uuid,jsonb,text) TO tailorpath_api;
 END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
  GRANT EXECUTE ON FUNCTION public.studio_document_job(uuid),public.studio_document_published(uuid) TO tailorpath_worker;
 END IF;
END $$;
