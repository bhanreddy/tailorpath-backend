CREATE TABLE public.b2b_purchase_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  buyer_org uuid NOT NULL REFERENCES public.b2b_institutions(organization_id),
  supplier_org uuid NOT NULL REFERENCES public.organizations(id),
  award_id uuid NOT NULL UNIQUE REFERENCES public.b2b_rfq_awards(id),
  reference text NOT NULL UNIQUE DEFAULT public.generate_business_code('TP-IPO'),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','pending','approved','issued','acknowledged')),
  created_by uuid NOT NULL REFERENCES public.profiles(id),
  approved_by uuid REFERENCES public.profiles(id),
  issued_at timestamptz,
  acknowledged_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (buyer_org<>supplier_org),
  CHECK (approved_by IS NULL OR approved_by<>created_by)
);
CREATE INDEX b2b_po_buyer_page ON public.b2b_purchase_orders(buyer_org,id);
CREATE INDEX b2b_po_supplier_page ON public.b2b_purchase_orders(supplier_org,id) WHERE status IN ('issued','acknowledged');

CREATE TABLE public.b2b_purchase_order_versions (
  order_id uuid NOT NULL REFERENCES public.b2b_purchase_orders(id),
  version int NOT NULL CHECK (version>0),
  commercial_snapshot jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (order_id,version)
);

CREATE TABLE public.b2b_quality_samples (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.b2b_purchase_orders(id),
  order_version int NOT NULL,
  line_no int NOT NULL CHECK (line_no BETWEEN 1 AND 100),
  kind text NOT NULL CHECK (kind IN ('preproduction_garment','fabric_swatch','color','embroidery','size_set')),
  quantity int NOT NULL CHECK (quantity BETWEEN 1 AND 100),
  due_at timestamptz NOT NULL,
  requested_by uuid NOT NULL REFERENCES public.profiles(id),
  status text NOT NULL DEFAULT 'requested' CHECK (status IN ('requested','submitted','under_inspection','changes_requested','rejected','approved')),
  revision int NOT NULL DEFAULT 0 CHECK (revision>=0),
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (order_id,order_version) REFERENCES public.b2b_purchase_order_versions(order_id,version),
  UNIQUE (order_id,order_version,line_no)
);

CREATE TABLE public.b2b_sample_submissions (
  sample_id uuid NOT NULL REFERENCES public.b2b_quality_samples(id),
  revision int NOT NULL CHECK (revision>0),
  submitted_by uuid NOT NULL REFERENCES public.profiles(id),
  physical_reference text NOT NULL CHECK (char_length(trim(physical_reference)) BETWEEN 3 AND 160),
  notes text,
  submitted_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (sample_id,revision)
);

CREATE TABLE public.b2b_sample_reviews (
  sample_id uuid NOT NULL,
  revision int NOT NULL,
  inspected_by uuid NOT NULL REFERENCES public.profiles(id),
  decision text NOT NULL CHECK (decision IN ('approved','rejected','changes_requested')),
  observations text NOT NULL CHECK (char_length(trim(observations)) BETWEEN 3 AND 2000),
  inspected_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (sample_id,revision),
  FOREIGN KEY (sample_id,revision) REFERENCES public.b2b_sample_submissions(sample_id,revision)
);

CREATE FUNCTION public.b2b_po_access(p_actor uuid,p_org uuid,p_order uuid,p_permission text) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.b2b_purchase_orders o JOIN public.b2b_rfq_awards a ON a.id=o.award_id AND a.buyer_org=o.buyer_org
    WHERE o.id=p_order AND (
      (p_org=o.buyer_org AND public.b2b_buyer_sourcing(p_actor,p_org,a.rfq_id,p_permission)) OR
      (p_org=o.supplier_org AND o.status IN ('issued','acknowledged') AND p_permission='b2b.read' AND public.b2b_supplier_actor(p_actor,p_org))
    )
  )
$$;

CREATE FUNCTION public.b2b_po_create(p_actor uuid,p_org uuid,p_award uuid,p_key uuid,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE award public.b2b_rfq_awards; rfq public.institutional_requests; quote public.b2b_quote_versions;
  saved public.b2b_purchase_orders; buyer public.organizations; supplier public.organizations; scope text:='b2b.po:'||p_org; cached jsonb;
  lines jsonb;
BEGIN
  SELECT * INTO buyer FROM public.organizations WHERE id=p_org FOR SHARE;
  SELECT * INTO award FROM public.b2b_rfq_awards WHERE buyer_org=p_org AND id=p_award;
  IF NOT FOUND OR NOT public.b2b_buyer_sourcing(p_actor,p_org,award.rfq_id,'b2b.source') THEN RETURN NULL; END IF;
  cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('award',p_award));
  IF cached IS NOT NULL THEN RETURN cached; END IF;

  SELECT * INTO rfq FROM public.institutional_requests WHERE id=award.rfq_id AND organization_id=p_org FOR UPDATE;
  IF NOT public.b2b_supplier_eligible(award.supplier_org) THEN
    RAISE EXCEPTION 'The awarded supplier is no longer eligible.' USING ERRCODE='TP409';
  END IF;
  IF buyer.business_address IS NULL THEN RAISE EXCEPTION 'Set an institution billing address before creating a purchase order.' USING ERRCODE='TP409'; END IF;

  SELECT * INTO supplier FROM public.organizations WHERE id=award.supplier_org;
  SELECT * INTO quote FROM public.b2b_quote_versions WHERE buyer_org=p_org AND quote_id=award.quote_id AND version=award.quote_version;
  SELECT jsonb_agg(((f.lines->(l.line_no-1))-'sizes')||jsonb_build_object(
    'lineNo',l.line_no,'quantity',l.quantity::text,'sizes',l.sizes,'unitMinor',q.unit_minor::text,
    'taxBps',q.tax_bps,'subtotalMinor',l.subtotal_minor::text,'taxMinor',l.tax_minor::text,'deliveryAddress',u.delivery_address)
    ORDER BY l.line_no) INTO lines
  FROM public.b2b_rfq_award_lines l
  JOIN public.b2b_quote_lines q ON q.quote_id=award.quote_id AND q.version=award.quote_version AND q.line_no=l.line_no
  JOIN public.b2b_rfq_versions f ON f.buyer_org=p_org AND f.rfq_id=award.rfq_id AND f.version=award.rfq_version
  JOIN public.b2b_requisition_versions v ON v.organization_id=p_org AND v.requisition_id=rfq.requisition_id AND v.revision=rfq.requisition_revision
  JOIN public.b2b_units u ON u.organization_id=p_org AND u.id=(v.requirements->(l.line_no-1)->>'locationId')::uuid
  WHERE l.award_id=award.id;

  INSERT INTO public.b2b_purchase_orders(buyer_org,supplier_org,award_id,created_by)
  VALUES(p_org,award.supplier_org,award.id,p_actor) ON CONFLICT(award_id) DO NOTHING RETURNING * INTO saved;
  IF NOT FOUND THEN RAISE EXCEPTION 'An institutional purchase order already exists for this allocation.' USING ERRCODE='TP409'; END IF;
  INSERT INTO public.b2b_purchase_order_versions(order_id,version,commercial_snapshot)
  VALUES(saved.id,1,jsonb_build_object('buyerName',buyer.legal_name,'supplierName',supplier.legal_name,
    'billingAddress',buyer.business_address,'buyerGstin',buyer.gstin,'supplierGstin',supplier.gstin,
    'rfqId',award.rfq_id,'rfqVersion',award.rfq_version,'quoteId',award.quote_id,'quoteVersion',award.quote_version,
    'targetDelivery',rfq.target_delivery_date,'leadDays',quote.lead_days,'paymentTerms',quote.payment_terms,
    'deviations',quote.deviations,'acceptedDeviations',award.accepted_deviations,
    'lines',lines,'currency','INR','subtotalMinor',award.subtotal_minor::text,'taxMinor',award.tax_minor::text,'totalMinor',award.total_minor::text));
  PERFORM public.identity_audit(p_actor,'b2b.purchase_order.draft','b2b_purchase_order',saved.id,p_request);
  RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',saved.id,'reference',saved.reference,'status',saved.status,'version',1));
END $$;

CREATE FUNCTION public.b2b_po_transition(p_actor uuid,p_org uuid,p_id uuid,p_action text,p_key uuid,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE po public.b2b_purchase_orders; award public.b2b_rfq_awards; req public.b2b_requisitions; department uuid;
  next_status text; cached jsonb; scope text:='b2b.po:'||p_org;
BEGIN
  PERFORM 1 FROM public.organizations WHERE id=p_org FOR SHARE;
  SELECT * INTO po FROM public.b2b_purchase_orders WHERE id=p_id AND (buyer_org=p_org OR supplier_org=p_org) FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT * INTO award FROM public.b2b_rfq_awards WHERE buyer_org=po.buyer_org AND id=po.award_id;
  IF p_action='acknowledge' THEN
    IF p_org<>po.supplier_org OR NOT public.b2b_po_access(p_actor,p_org,p_id,'b2b.read') THEN RETURN NULL; END IF;
  ELSIF p_action='approve' THEN
    IF p_org<>po.buyer_org OR NOT public.b2b_po_access(p_actor,p_org,p_id,'b2b.read') THEN RETURN NULL; END IF;
    SELECT r.* INTO req FROM public.b2b_requisitions r JOIN public.institutional_requests f
      ON f.organization_id=r.organization_id AND f.requisition_id=r.id WHERE f.organization_id=p_org AND f.id=award.rfq_id;
    SELECT v.department_id INTO department FROM public.b2b_requisition_versions v JOIN public.institutional_requests f
      ON (f.organization_id,f.requisition_id,f.requisition_revision)=(v.organization_id,v.requisition_id,v.revision)
      WHERE f.organization_id=p_org AND f.id=award.rfq_id;
    IF p_actor IN (po.created_by,award.awarded_by,req.created_by) OR NOT EXISTS (
      SELECT 1 FROM public.b2b_role_assignments a JOIN public.organization_members m ON m.id=a.membership_id AND m.organization_id=a.organization_id
      JOIN public.organization_permissions op ON op.member_role='b2b_'||a.role_code AND op.permission_code='b2b.approve'
      WHERE a.organization_id=p_org AND m.user_id=p_actor AND m.status='active' AND a.revoked_at IS NULL
        AND a.membership_joined_at IS NOT DISTINCT FROM m.joined_at AND a.approval_limit_minor>=award.total_minor
        AND (a.department_id IS NULL OR a.department_id=department)
    ) THEN RAISE insufficient_privilege; END IF;
  ELSE
    IF p_org<>po.buyer_org OR NOT public.b2b_po_access(p_actor,p_org,p_id,'b2b.source') THEN RETURN NULL; END IF;
  END IF;
  cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('id',p_id,'action',p_action));
  IF cached IS NOT NULL THEN RETURN cached; END IF;
  next_status:=CASE
    WHEN p_action='submit' AND po.status='draft' THEN 'pending'
    WHEN p_action='approve' AND po.status='pending' THEN 'approved'
    WHEN p_action='issue' AND po.status='approved' AND public.b2b_supplier_eligible(po.supplier_org) THEN 'issued'
    WHEN p_action='acknowledge' AND po.status='issued' THEN 'acknowledged'
  END;
  IF next_status IS NULL THEN RAISE EXCEPTION 'The purchase order cannot perform that transition.' USING ERRCODE='TP409'; END IF;
  UPDATE public.b2b_purchase_orders SET status=next_status,
    approved_by=CASE WHEN next_status='approved' THEN p_actor ELSE approved_by END,
    issued_at=CASE WHEN next_status='issued' THEN now() ELSE issued_at END,
    acknowledged_at=CASE WHEN next_status='acknowledged' THEN now() ELSE acknowledged_at END
  WHERE id=p_id AND buyer_org=po.buyer_org;
  PERFORM public.identity_audit(p_actor,'b2b.purchase_order.'||next_status,'b2b_purchase_order',p_id,p_request);
  INSERT INTO public.outbox_events(aggregate_type,aggregate_id,event_type,payload)
  VALUES('b2b_purchase_order',p_id,'b2b.purchase_order.'||next_status,jsonb_build_object('buyerOrganizationId',po.buyer_org,'supplierOrganizationId',po.supplier_org));
  RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',p_id,'status',next_status));
END $$;

CREATE FUNCTION public.b2b_po_sample_gate(p_order uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.b2b_purchase_order_versions v WHERE v.order_id=p_order AND v.version=1
      AND NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(v.commercial_snapshot->'lines') l
        WHERE (l->>'requiresSample')::boolean IS TRUE AND NOT EXISTS (
          SELECT 1 FROM public.b2b_quality_samples s JOIN public.b2b_sample_reviews r ON r.sample_id=s.id AND r.revision=s.revision
          WHERE s.order_id=v.order_id AND s.order_version=v.version AND s.line_no=(l->>'lineNo')::int
            AND s.status='approved' AND r.decision='approved' AND s.kind='preproduction_garment'
        )
      )
  )
$$;

CREATE FUNCTION public.b2b_po_get(p_actor uuid,p_org uuid,p_order uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT jsonb_build_object('id',o.id,'reference',o.reference,'status',o.status,'version',v.version,
    'issuedAt',o.issued_at,'acknowledgedAt',o.acknowledged_at,'commercialSnapshot',v.commercial_snapshot,
    'sampleGateSatisfied',public.b2b_po_sample_gate(o.id),'samples',coalesce((
      SELECT jsonb_agg(jsonb_build_object('id',s.id,'lineNo',s.line_no,'kind',s.kind,'quantity',s.quantity,'status',s.status,
        'revision',s.revision,'physicalReference',x.physical_reference,'observations',r.observations) ORDER BY s.line_no)
      FROM public.b2b_quality_samples s LEFT JOIN public.b2b_sample_submissions x ON (x.sample_id,x.revision)=(s.id,s.revision)
      LEFT JOIN public.b2b_sample_reviews r ON (r.sample_id,r.revision)=(s.id,s.revision)
      WHERE s.order_id=o.id AND s.order_version=v.version),'[]'::jsonb))
  FROM public.b2b_purchase_orders o JOIN public.b2b_purchase_order_versions v ON v.order_id=o.id AND v.version=1
  WHERE o.id=p_order AND (public.b2b_po_access(p_actor,p_org,p_order,'b2b.read') OR public.b2b_po_access(p_actor,p_org,p_order,'b2b.inspect'))
$$;

CREATE FUNCTION public.b2b_po_page(p_actor uuid,p_org uuid,p_after uuid,p_limit int)
RETURNS TABLE(id uuid,reference text,status text,"totalMinor" text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT o.id,o.reference,o.status,v.commercial_snapshot->>'totalMinor'
  FROM public.b2b_purchase_orders o JOIN public.b2b_purchase_order_versions v ON v.order_id=o.id AND v.version=1
  WHERE (o.buyer_org=p_org OR o.supplier_org=p_org) AND (p_after IS NULL OR o.id>p_after)
    AND (public.b2b_po_access(p_actor,p_org,o.id,'b2b.read') OR public.b2b_po_access(p_actor,p_org,o.id,'b2b.inspect'))
  ORDER BY o.id LIMIT least(greatest(p_limit,1),101)
$$;

CREATE FUNCTION public.b2b_sample_open(p_actor uuid,p_org uuid,p_key uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE po public.b2b_purchase_orders; saved uuid; line jsonb; scope text:='b2b.sample:'||p_org; cached jsonb;
BEGIN
  PERFORM 1 FROM public.organizations WHERE id=p_org FOR SHARE;
  SELECT * INTO po FROM public.b2b_purchase_orders WHERE buyer_org=p_org AND id=(p_data->>'purchaseOrderId')::uuid FOR SHARE;
  IF NOT FOUND OR NOT (public.b2b_po_access(p_actor,p_org,po.id,'b2b.inspect') OR public.b2b_po_access(p_actor,p_org,po.id,'b2b.source'))
    THEN RETURN NULL; END IF;
  cached:=public.commerce_begin_command(p_actor,scope,p_key,p_data);
  IF cached IS NOT NULL THEN RETURN cached; END IF;
  IF po.status NOT IN ('issued','acknowledged') OR (p_data->>'dueAt')::timestamptz<=clock_timestamp() THEN
    RAISE EXCEPTION 'Samples require an issued purchase order and a future due date.' USING ERRCODE='TP409';
  END IF;
  SELECT l INTO line FROM public.b2b_purchase_order_versions v CROSS JOIN LATERAL jsonb_array_elements(v.commercial_snapshot->'lines') l
    WHERE v.order_id=po.id AND v.version=1 AND (l->>'lineNo')::int=(p_data->>'lineNo')::int;
  IF NOT FOUND OR ((line->>'requiresSample')::boolean IS TRUE AND p_data->>'kind'<>'preproduction_garment') THEN
    RAISE EXCEPTION 'The sample must match the selected order line and requirement.' USING ERRCODE='22023';
  END IF;
  INSERT INTO public.b2b_quality_samples(order_id,order_version,line_no,kind,quantity,due_at,requested_by)
  VALUES(po.id,1,(p_data->>'lineNo')::int,p_data->>'kind',(p_data->>'quantity')::int,(p_data->>'dueAt')::timestamptz,p_actor)
  RETURNING id INTO saved;
  PERFORM public.identity_audit(p_actor,'b2b.sample.requested','b2b_quality_sample',saved,p_request);
  RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',saved,'status','requested'));
END $$;

CREATE FUNCTION public.b2b_sample_change(p_actor uuid,p_org uuid,p_id uuid,p_action text,p_key uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE sample public.b2b_quality_samples; po public.b2b_purchase_orders; next_status text; next_revision int;
  scope text:='b2b.sample:'||p_org; cached jsonb;
BEGIN
  PERFORM 1 FROM public.organizations WHERE id=p_org FOR SHARE;
  SELECT s.* INTO sample FROM public.b2b_quality_samples s JOIN public.b2b_purchase_orders o ON o.id=s.order_id
    WHERE s.id=p_id AND (o.buyer_org=p_org OR o.supplier_org=p_org) FOR UPDATE OF s;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT * INTO po FROM public.b2b_purchase_orders WHERE id=sample.order_id;
  IF p_action='submit' THEN
    IF p_org<>po.supplier_org OR NOT public.b2b_po_access(p_actor,p_org,po.id,'b2b.read') THEN RETURN NULL; END IF;
  ELSE
    IF p_org<>po.buyer_org OR NOT public.b2b_po_access(p_actor,p_org,po.id,'b2b.inspect') THEN RETURN NULL; END IF;
  END IF;
  cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('id',p_id,'action',p_action,'data',p_data));
  IF cached IS NOT NULL THEN RETURN cached; END IF;
  IF sample.revision IS DISTINCT FROM (p_data->>'revision')::int THEN
    RAISE EXCEPTION 'Reload the sample revision.' USING ERRCODE='TP409';
  END IF;
  next_revision:=sample.revision;
  IF p_action='submit' AND sample.status IN ('requested','changes_requested','rejected') THEN
    next_revision:=sample.revision+1;
    INSERT INTO public.b2b_sample_submissions(sample_id,revision,submitted_by,physical_reference,notes)
    VALUES(p_id,next_revision,p_actor,p_data->>'physicalReference',p_data->>'notes');
    next_status:='submitted';
  ELSIF p_action='inspect' AND sample.status='submitted' THEN next_status:='under_inspection';
  ELSIF p_action='review' AND sample.status='under_inspection' THEN
    IF EXISTS (SELECT 1 FROM public.b2b_sample_submissions s WHERE s.sample_id=p_id AND s.revision=sample.revision AND s.submitted_by=p_actor) THEN
      RAISE insufficient_privilege;
    END IF;
    next_status:=p_data->>'decision';
    INSERT INTO public.b2b_sample_reviews(sample_id,revision,inspected_by,decision,observations)
    VALUES(p_id,sample.revision,p_actor,next_status,p_data->>'observations');
  ELSE RAISE EXCEPTION 'The sample cannot perform that transition.' USING ERRCODE='TP409';
  END IF;
  UPDATE public.b2b_quality_samples SET revision=next_revision,status=next_status WHERE id=p_id AND order_id=po.id;
  PERFORM public.identity_audit(p_actor,'b2b.sample.'||next_status,'b2b_quality_sample',p_id,p_request,jsonb_build_object('revision',next_revision));
  RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',p_id,'status',next_status,'revision',next_revision));
END $$;

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['b2b_purchase_order_versions','b2b_sample_submissions','b2b_sample_reviews']
  LOOP
    EXECUTE format('CREATE TRIGGER b2b_agreement_immutable BEFORE UPDATE OR DELETE ON public.%I
      FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation()',t);
  END LOOP;
  FOREACH t IN ARRAY ARRAY['b2b_purchase_orders','b2b_purchase_order_versions','b2b_quality_samples','b2b_sample_submissions','b2b_sample_reviews']
  LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',t);
    EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC,anon,authenticated',t);
  END LOOP;
END $$;

REVOKE ALL ON FUNCTION public.b2b_po_access(uuid,uuid,uuid,text),public.b2b_po_create(uuid,uuid,uuid,uuid,text),
  public.b2b_po_transition(uuid,uuid,uuid,text,uuid,text),public.b2b_po_sample_gate(uuid),public.b2b_po_get(uuid,uuid,uuid),
  public.b2b_po_page(uuid,uuid,uuid,int),public.b2b_sample_open(uuid,uuid,uuid,jsonb,text),
  public.b2b_sample_change(uuid,uuid,uuid,text,uuid,jsonb,text)
FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
  IF EXISTS(SELECT FROM pg_roles WHERE rolname='tailorpath_api') THEN
    GRANT EXECUTE ON FUNCTION public.b2b_po_create(uuid,uuid,uuid,uuid,text),public.b2b_po_transition(uuid,uuid,uuid,text,uuid,text),
      public.b2b_po_get(uuid,uuid,uuid),public.b2b_po_page(uuid,uuid,uuid,int),public.b2b_sample_open(uuid,uuid,uuid,jsonb,text),
      public.b2b_sample_change(uuid,uuid,uuid,text,uuid,jsonb,text) TO tailorpath_api;
  END IF;
END $$;
