CREATE TABLE public.commerce_invoice_issuers (
 vendor_id uuid PRIMARY KEY REFERENCES public.vendors(id) ON DELETE RESTRICT,
 legal_name text NOT NULL, billing_address text NOT NULL, gstin text NOT NULL CHECK(gstin ~ '^[0-9A-Z]{15}$'),
 state_code text NOT NULL CHECK(state_code ~ '^[0-9]{2}$' AND left(gstin,2)=state_code),
 shipping_sac text NOT NULL CHECK(shipping_sac ~ '^[0-9]{6}$'),
 approved_by uuid NOT NULL REFERENCES public.profiles(id), active boolean NOT NULL DEFAULT false,
 approved_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.commerce_invoice_counters (
 gstin text NOT NULL, fiscal_year int NOT NULL, kind text NOT NULL, next_sequence int NOT NULL CHECK(next_sequence BETWEEN 2 AND 100000000),
 PRIMARY KEY(gstin,fiscal_year,kind)
);
CREATE TABLE public.commerce_invoice_documents (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), vendor_order_id uuid NOT NULL REFERENCES public.vendor_orders(id) ON DELETE RESTRICT,
 kind text NOT NULL CHECK(kind IN ('invoice','credit_note')), document_number text NOT NULL CHECK(length(document_number)<=16),
 gstin text NOT NULL, fiscal_year int NOT NULL, document_date date NOT NULL,
 original_invoice_id uuid REFERENCES public.commerce_invoice_documents(id) ON DELETE RESTRICT,
 source_refund_id uuid UNIQUE REFERENCES public.refunds(id) ON DELETE RESTRICT,
 status text NOT NULL DEFAULT 'queued' CHECK(status IN ('queued','ready')), snapshot jsonb NOT NULL,
 storage_path text GENERATED ALWAYS AS (vendor_order_id::text||'/'||id::text||'.pdf') STORED,
 created_at timestamptz NOT NULL DEFAULT now(), ready_at timestamptz,
 UNIQUE(gstin,fiscal_year,document_number),
 CHECK((kind='credit_note')=(source_refund_id IS NOT NULL AND original_invoice_id IS NOT NULL))
);
CREATE UNIQUE INDEX commerce_one_invoice_per_vendor_order ON public.commerce_invoice_documents(vendor_order_id) WHERE kind='invoice';

CREATE FUNCTION public.commerce_lock_issued_document() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF TG_OP='UPDATE' AND OLD.status='queued' AND NEW.status='ready' AND NEW.ready_at IS NOT NULL THEN
   -- Generated columns are unavailable in BEFORE triggers. They are determined by the immutable IDs.
   IF (to_jsonb(NEW)-'storage_path'-'status'-'ready_at')=(to_jsonb(OLD)-'storage_path'-'status'-'ready_at') THEN RETURN NEW; END IF;
 END IF;
 RAISE EXCEPTION 'Issued commerce documents are immutable' USING ERRCODE='23514';
END $$;
CREATE TRIGGER trg_commerce_document_immutable BEFORE UPDATE OR DELETE ON public.commerce_invoice_documents
 FOR EACH ROW EXECUTE FUNCTION public.commerce_lock_issued_document();

CREATE FUNCTION public.commerce_save_invoice_issuer(p_actor uuid,p_vendor uuid,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE issuer public.commerce_invoice_issuers;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'commerce.finance') THEN RAISE insufficient_privilege; END IF;
 INSERT INTO public.commerce_invoice_issuers(vendor_id,legal_name,billing_address,gstin,state_code,shipping_sac,approved_by,active)
 VALUES(p_vendor,p->>'legalName',p->>'billingAddress',p->>'gstin',p->>'stateCode',p->>'shippingSac',p_actor,(p->>'active')::boolean)
 ON CONFLICT(vendor_id) DO UPDATE SET legal_name=EXCLUDED.legal_name,billing_address=EXCLUDED.billing_address,gstin=EXCLUDED.gstin,
   state_code=EXCLUDED.state_code,shipping_sac=EXCLUDED.shipping_sac,approved_by=p_actor,active=EXCLUDED.active,approved_at=now()
 RETURNING * INTO issuer;
 PERFORM public.identity_audit(p_actor,'commerce.invoice.issuer','vendor',p_vendor,p_request);
 RETURN to_jsonb(issuer)-'approved_by';
END $$;

CREATE FUNCTION public.commerce_document_line(p_line jsonb,p_place text,p_supplier text) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,public AS $$
 SELECT p_line||jsonb_build_object('cgstMinor',CASE WHEN p_place=p_supplier THEN (p_line->>'taxMinor')::bigint/2 ELSE 0 END::text,
  'sgstMinor',CASE WHEN p_place=p_supplier THEN ((p_line->>'taxMinor')::bigint+1)/2 ELSE 0 END::text,
  'igstMinor',CASE WHEN p_place<>p_supplier THEN (p_line->>'taxMinor')::bigint ELSE 0 END::text)
$$;

CREATE FUNCTION public.commerce_queue_document(p_actor uuid,p_child uuid,p_refund uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE parent public.orders; child public.vendor_orders; issuer public.commerce_invoice_issuers; doc public.commerce_invoice_documents;
 original public.commerce_invoice_documents; line public.order_items; refund public.refunds; refunded_quantity numeric;
 lines jsonb:='[]'; detail jsonb; source_line jsonb; buyer jsonb; supply text; supplier text; seller jsonb; place text;
 today date:=(now() AT TIME ZONE 'Asia/Kolkata')::date; fiscal int; sequence int; doc_kind text; number text;
 unit bigint; gross bigint; tax bigint; discount bigint; merchandise bigint; shipping bigint; shipping_tax bigint;
 already_credited bigint; tax_before bigint; tax_after bigint;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'commerce.finance') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO child FROM public.vendor_orders WHERE id=p_child;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO parent FROM public.orders WHERE id=child.order_id AND checkout_session_id IS NOT NULL FOR UPDATE;
 SELECT * INTO child FROM public.vendor_orders WHERE id=p_child FOR UPDATE;
 IF parent.id IS NULL OR child.status NOT IN ('packed','ready_for_pickup','shipped','out_for_delivery','delivered','delivery_failed','returned_to_origin') THEN
   RAISE EXCEPTION 'Invoice issuance requires a packed or dispatched marketplace order.' USING ERRCODE='TP409';
 END IF;
 SELECT * INTO original FROM public.commerce_invoice_documents WHERE vendor_order_id=p_child AND kind='invoice' FOR UPDATE;
 IF p_refund IS NULL THEN
   IF FOUND THEN RETURN jsonb_build_object('id',original.id,'status',original.status); END IF;
   SELECT * INTO issuer FROM public.commerce_invoice_issuers WHERE vendor_id=child.vendor_id AND active FOR SHARE;
   IF NOT FOUND THEN RAISE EXCEPTION 'The seller needs an approved GST invoice issuer.' USING ERRCODE='TP409'; END IF;
   doc_kind:='invoice';seller:=to_jsonb(issuer)-'approved_by'-'active'-'approved_at';supplier:=issuer.state_code;
   buyer:=p->'billing';supply:=p->>'placeCode';place:=p->>'placeName';
   IF buyer IS NULL OR supply IS NULL OR place IS NULL THEN RAISE invalid_parameter_value; END IF;
   FOR line IN SELECT * FROM public.order_items WHERE vendor_order_id=p_child AND cancelled_at IS NULL ORDER BY id LOOP
     IF COALESCE(line.commerce_snapshot->>'hsn_code','') !~ '^[0-9]{4,8}$' THEN
       RAISE EXCEPTION 'Every issued line requires a configured HSN.' USING ERRCODE='TP409';
     END IF;
     unit:=line.unit_price_minor;gross:=(line.commerce_snapshot->>'subtotalMinor')::bigint;
     discount:=(line.commerce_snapshot->>'discountMinor')::bigint;merchandise:=gross-discount;
     tax:=round(merchandise::numeric*line.tax_rate_bps/(10000+line.tax_rate_bps))::bigint;
     detail:=jsonb_build_object('itemId',line.id,'description',line.title_snapshot,'hsn',line.commerce_snapshot->>'hsn_code',
       'quantity',line.quantity::text,'unit',line.commerce_snapshot->>'sell_unit','unitMinor',unit::text,'discountMinor',discount::text,
       'rateBps',line.tax_rate_bps,'totalMinor',merchandise::text,'taxMinor',tax::text,'taxableMinor',(merchandise-tax)::text);
     lines:=lines||jsonb_build_array(public.commerce_document_line(detail,supply,supplier));
     shipping:=(line.commerce_snapshot->>'shippingMinor')::bigint;
     IF shipping>0 THEN
       shipping_tax:=line.tax_minor-tax;
       detail:=jsonb_build_object('description','Delivery allocation','hsn',issuer.shipping_sac,'quantity','1','unit','service',
         'unitMinor',shipping::text,'discountMinor','0','rateBps',(line.commerce_snapshot->>'shipping_tax_bps')::int,
         'totalMinor',shipping::text,'taxMinor',shipping_tax::text,'taxableMinor',(shipping-shipping_tax)::text);
       lines:=lines||jsonb_build_array(public.commerce_document_line(detail,supply,supplier));
     END IF;
   END LOOP;
 ELSE
   IF original.status IS DISTINCT FROM 'ready' THEN
     RAISE EXCEPTION 'A credit note requires the original issued invoice.' USING ERRCODE='TP409';
   END IF;
   SELECT * INTO doc FROM public.commerce_invoice_documents WHERE source_refund_id=p_refund AND vendor_order_id=p_child;
   IF FOUND THEN RETURN jsonb_build_object('id',doc.id,'status',doc.status); END IF;
   SELECT r.* INTO refund FROM public.refunds r JOIN public.order_items i ON i.id=r.order_item_id
    WHERE r.id=p_refund AND r.status='processed' AND r.return_request_id IS NOT NULL AND i.vendor_order_id=p_child;
   IF NOT FOUND THEN RETURN NULL; END IF;
   SELECT quantity INTO refunded_quantity FROM public.return_items WHERE return_request_id=refund.return_request_id AND order_item_id=refund.order_item_id;
   SELECT r INTO source_line FROM jsonb_array_elements(original.snapshot->'lines') r WHERE r->>'itemId'=refund.order_item_id::text;
   IF source_line IS NULL OR refunded_quantity IS NULL THEN RAISE EXCEPTION 'Refund does not match an original invoice line.' USING ERRCODE='TP409'; END IF;
   SELECT COALESCE(SUM((l->>'totalMinor')::bigint),0) INTO already_credited
     FROM public.commerce_invoice_documents d CROSS JOIN LATERAL jsonb_array_elements(d.snapshot->'lines') l
     WHERE d.original_invoice_id=original.id AND l->>'itemId'=refund.order_item_id::text;
   gross:=(source_line->>'totalMinor')::bigint;
   IF already_credited+refund.amount_minor>gross OR gross=0 THEN
     RAISE EXCEPTION 'Credit notes cannot exceed the original invoiced line.' USING ERRCODE='TP409';
   END IF;
   doc_kind:='credit_note';seller:=original.snapshot->'seller';buyer:=original.snapshot->'billing';
   supplier:=seller->>'state_code';supply:=original.snapshot->>'placeCode';place:=original.snapshot->>'placeName';
   tax_before:=floor((source_line->>'taxMinor')::numeric*already_credited/gross)::bigint;
   tax_after:=floor((source_line->>'taxMinor')::numeric*(already_credited+refund.amount_minor)/gross)::bigint;
   tax:=tax_after-tax_before;
   detail:=source_line||jsonb_build_object('quantity',refunded_quantity::text,'discountMinor','0','totalMinor',refund.amount_minor::text,
     'taxMinor',tax::text,'taxableMinor',(refund.amount_minor-tax)::text,'currency','INR');
   IF supply=supplier THEN
     detail:=detail||jsonb_build_object('cgstMinor',(tax_after/2-tax_before/2)::text,'sgstMinor',(tax-(tax_after/2-tax_before/2))::text,'igstMinor','0');
   ELSE detail:=public.commerce_document_line(detail,supply,supplier); END IF;
   lines:=jsonb_build_array(detail);
 END IF;
 IF jsonb_array_length(lines)=0 THEN RAISE EXCEPTION 'There are no lines to issue.' USING ERRCODE='TP409'; END IF;
 fiscal:=extract(year FROM (today-interval '3 months'))::int;
 INSERT INTO public.commerce_invoice_counters(gstin,fiscal_year,kind,next_sequence) VALUES(seller->>'gstin',fiscal,doc_kind,2)
 ON CONFLICT(gstin,fiscal_year,kind) DO UPDATE SET next_sequence=public.commerce_invoice_counters.next_sequence+1
 RETURNING next_sequence-1 INTO sequence;
 number:=(CASE doc_kind WHEN 'invoice' THEN 'I' ELSE 'C' END)||fiscal||'-'||lpad(sequence::text,8,'0');
 INSERT INTO public.commerce_invoice_documents(vendor_order_id,kind,document_number,gstin,fiscal_year,document_date,original_invoice_id,source_refund_id,snapshot)
 VALUES(p_child,doc_kind,number,seller->>'gstin',fiscal,today,original.id,p_refund,
   jsonb_build_object('seller',seller,'billing',buyer,'shipping',parent.shipping_address_snapshot,'placeCode',supply,'placeName',place,
    'currency','INR','lines',lines,'originalNumber',original.document_number,'originalDate',original.document_date,'orderNumber',parent.order_number))
 RETURNING * INTO doc;
 INSERT INTO public.background_jobs(job_type,payload) VALUES('commerce.invoice',jsonb_build_object('documentId',doc.id));
 PERFORM public.identity_audit(p_actor,'commerce.document.queued','commerce_invoice_document',doc.id,p_request);
 RETURN jsonb_build_object('id',doc.id,'status',doc.status);
END $$;

CREATE FUNCTION public.commerce_invoice_job(p_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT snapshot||jsonb_build_object('number',document_number,'date',document_date,'kind',kind,'path',storage_path)
 FROM public.commerce_invoice_documents WHERE id=p_id AND status='queued'
$$;
CREATE FUNCTION public.commerce_invoice_completed(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 UPDATE public.commerce_invoice_documents SET status='ready',ready_at=now() WHERE id=p_id AND status='queued';
END $$;

ALTER TABLE public.commerce_invoice_issuers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.commerce_invoice_counters ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.commerce_invoice_documents ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.commerce_invoice_issuers,public.commerce_invoice_counters,public.commerce_invoice_documents FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.commerce_lock_issued_document(),public.commerce_save_invoice_issuer(uuid,uuid,jsonb,text),
 public.commerce_document_line(jsonb,text,text),public.commerce_queue_document(uuid,uuid,uuid,jsonb,text),
 public.commerce_invoice_job(uuid),public.commerce_invoice_completed(uuid) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
   GRANT SELECT ON public.commerce_invoice_documents TO tailorpath_api;
   GRANT EXECUTE ON FUNCTION public.commerce_save_invoice_issuer(uuid,uuid,jsonb,text),public.commerce_queue_document(uuid,uuid,uuid,jsonb,text)
    TO tailorpath_api;
 END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
   GRANT EXECUTE ON FUNCTION public.commerce_invoice_job(uuid),public.commerce_invoice_completed(uuid) TO tailorpath_worker;
 END IF;
END $$;
