-- Promote the legacy institutional headers. Existing rows remain historical until reviewed.
ALTER TABLE public.institutional_requests
  ALTER COLUMN institution_type DROP NOT NULL, ALTER COLUMN size_breakdown DROP NOT NULL,
  ALTER COLUMN total_quantity DROP NOT NULL, ALTER COLUMN delivery_pin_code DROP NOT NULL,
  DROP CONSTRAINT institutional_requests_status_check,
  ADD COLUMN requisition_id uuid,
  ADD COLUMN requisition_revision int,
  ADD COLUMN visibility text CHECK (visibility IN ('open','restricted','direct')),
  ADD COLUMN current_version int,
  ADD COLUMN quote_deadline timestamptz,
  ADD COLUMN accepted_minor bigint NOT NULL DEFAULT 0 CHECK (accepted_minor >= 0),
  ADD CONSTRAINT b2b_rfq_requisition UNIQUE (organization_id,requisition_id,requisition_revision),
  ADD CONSTRAINT b2b_rfq_organization_key UNIQUE (organization_id,id),
  ADD FOREIGN KEY (organization_id,requisition_id,requisition_revision)
    REFERENCES public.b2b_requisition_versions(organization_id,requisition_id,revision),
  ADD CHECK (
    (requisition_id IS NULL AND current_version IS NULL AND visibility IS NULL AND quote_deadline IS NULL
      AND institution_type IS NOT NULL AND size_breakdown IS NOT NULL AND total_quantity IS NOT NULL AND delivery_pin_code IS NOT NULL
      AND status IN ('draft','open','shortlisted','awarded','in_fulfillment','completed','cancelled')) OR
    (requisition_id IS NOT NULL AND requisition_revision IS NOT NULL AND current_version>0 AND current_version IS NOT NULL
      AND visibility IS NOT NULL AND quote_deadline IS NOT NULL
      AND status IN ('draft','receiving','evaluation','partially_awarded','awarded','cancelled'))
  );
CREATE INDEX b2b_rfq_buyer_page ON public.institutional_requests(organization_id,id) WHERE requisition_id IS NOT NULL;
CREATE INDEX b2b_rfq_deadline ON public.institutional_requests(quote_deadline,id) WHERE status='receiving' AND requisition_id IS NOT NULL;

CREATE TABLE public.b2b_rfq_versions (
  buyer_org uuid NOT NULL,
  rfq_id uuid NOT NULL,
  version int NOT NULL CHECK (version>0),
  lines jsonb NOT NULL CHECK (jsonb_typeof(lines)='array' AND jsonb_array_length(lines) BETWEEN 1 AND 100),
  commercial_terms text NOT NULL,
  quote_deadline timestamptz NOT NULL,
  reason text,
  created_by uuid NOT NULL REFERENCES public.profiles(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (buyer_org,rfq_id,version),
  FOREIGN KEY (buyer_org,rfq_id) REFERENCES public.institutional_requests(organization_id,id)
);

CREATE TABLE public.b2b_rfq_invitations (
  buyer_org uuid NOT NULL,
  rfq_id uuid NOT NULL,
  supplier_org uuid NOT NULL REFERENCES public.organizations(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (buyer_org,rfq_id,supplier_org),
  FOREIGN KEY (buyer_org,rfq_id) REFERENCES public.institutional_requests(organization_id,id),
  CHECK (buyer_org<>supplier_org)
);
CREATE INDEX b2b_rfq_invited_supplier ON public.b2b_rfq_invitations(supplier_org,rfq_id);

ALTER TABLE public.institutional_quotes
  ADD COLUMN current_version int CHECK (current_version>0),
  ADD CONSTRAINT b2b_quote_supplier_key UNIQUE (rfq_id,id,bidder_organization_id);

CREATE TABLE public.b2b_quote_versions (
  quote_id uuid NOT NULL,
  version int NOT NULL CHECK (version>0),
  buyer_org uuid NOT NULL,
  rfq_id uuid NOT NULL,
  rfq_version int NOT NULL,
  supplier_org uuid NOT NULL,
  submitted_by uuid NOT NULL REFERENCES public.profiles(id),
  valid_until timestamptz NOT NULL,
  lead_days int NOT NULL CHECK (lead_days BETWEEN 1 AND 365),
  payment_terms text NOT NULL,
  deviations text,
  subtotal_minor bigint NOT NULL CHECK (subtotal_minor>0),
  tax_minor bigint NOT NULL CHECK (tax_minor>=0),
  total_minor bigint NOT NULL CHECK (total_minor=subtotal_minor+tax_minor),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (quote_id,version),
  FOREIGN KEY (rfq_id,quote_id,supplier_org) REFERENCES public.institutional_quotes(rfq_id,id,bidder_organization_id),
  FOREIGN KEY (buyer_org,rfq_id,rfq_version) REFERENCES public.b2b_rfq_versions(buyer_org,rfq_id,version)
);

CREATE TABLE public.b2b_quote_lines (
  quote_id uuid NOT NULL,
  version int NOT NULL,
  line_no int NOT NULL CHECK (line_no BETWEEN 1 AND 100),
  quantity numeric(12,3) NOT NULL CHECK (quantity>0),
  unit_minor bigint NOT NULL CHECK (unit_minor BETWEEN 1 AND 999999999999),
  tax_bps int NOT NULL CHECK (tax_bps BETWEEN 0 AND 10000),
  subtotal_minor bigint NOT NULL CHECK (subtotal_minor>0),
  tax_minor bigint NOT NULL CHECK (tax_minor>=0),
  PRIMARY KEY (quote_id,version,line_no),
  FOREIGN KEY (quote_id,version) REFERENCES public.b2b_quote_versions(quote_id,version)
);

CREATE TABLE public.b2b_rfq_awards (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  buyer_org uuid NOT NULL,
  rfq_id uuid NOT NULL,
  rfq_version int NOT NULL,
  quote_id uuid NOT NULL,
  quote_version int NOT NULL,
  supplier_org uuid NOT NULL,
  awarded_by uuid NOT NULL REFERENCES public.profiles(id),
  subtotal_minor bigint NOT NULL CHECK (subtotal_minor>0),
  tax_minor bigint NOT NULL CHECK (tax_minor>=0),
  total_minor bigint NOT NULL CHECK (total_minor=subtotal_minor+tax_minor),
  reason text NOT NULL CHECK (char_length(trim(reason)) BETWEEN 3 AND 480),
  accepted_deviations boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (buyer_org,rfq_id,rfq_version) REFERENCES public.b2b_rfq_versions(buyer_org,rfq_id,version),
  FOREIGN KEY (rfq_id,quote_id,supplier_org) REFERENCES public.institutional_quotes(rfq_id,id,bidder_organization_id),
  FOREIGN KEY (quote_id,quote_version) REFERENCES public.b2b_quote_versions(quote_id,version)
);
CREATE INDEX b2b_awards_by_rfq ON public.b2b_rfq_awards(buyer_org,rfq_id,id);

CREATE TABLE public.b2b_rfq_award_lines (
  award_id uuid NOT NULL REFERENCES public.b2b_rfq_awards(id),
  line_no int NOT NULL CHECK (line_no BETWEEN 1 AND 100),
  quantity numeric(12,3) NOT NULL CHECK (quantity>0),
  sizes jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(sizes)='object'),
  subtotal_minor bigint NOT NULL CHECK (subtotal_minor>0),
  tax_minor bigint NOT NULL CHECK (tax_minor>=0),
  PRIMARY KEY (award_id,line_no)
);

CREATE TABLE public.b2b_rfq_messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  buyer_org uuid NOT NULL,
  rfq_id uuid NOT NULL,
  rfq_version int NOT NULL,
  supplier_org uuid NOT NULL REFERENCES public.organizations(id),
  author_id uuid NOT NULL REFERENCES public.profiles(id),
  sent_by_buyer boolean NOT NULL,
  body text NOT NULL CHECK (char_length(trim(body)) BETWEEN 1 AND 2000),
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (buyer_org,rfq_id,rfq_version) REFERENCES public.b2b_rfq_versions(buyer_org,rfq_id,version)
);
CREATE INDEX b2b_rfq_message_thread ON public.b2b_rfq_messages(buyer_org,rfq_id,supplier_org,id);

CREATE FUNCTION public.b2b_supplier_eligible(p_org uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
  SELECT EXISTS (SELECT 1 FROM public.organizations o WHERE o.id=p_org AND o.is_active AND o.verification_status='approved'
    AND (
      EXISTS(SELECT 1 FROM public.vendors v WHERE v.organization_id=o.id AND v.is_active AND v.verification_status='approved') OR
      (o.org_type IN ('tailor_business','boutique') AND EXISTS(SELECT 1 FROM public.tailor_businesses b WHERE b.organization_id=o.id))
    ))
$$;
CREATE FUNCTION public.b2b_supplier_actor(p_actor uuid,p_org uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
  SELECT public.b2b_supplier_eligible(p_org) AND (
    public.identity_org_permission(p_actor,p_org,'marketplace.offers') OR public.identity_org_permission(p_actor,p_org,'studio.orders')
  )
$$;

CREATE FUNCTION public.b2b_buyer_sourcing(p_actor uuid,p_org uuid,p_rfq uuid,p_permission text) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.institutional_requests r JOIN public.b2b_requisition_versions v
      ON (v.organization_id,v.requisition_id,v.revision)=(r.organization_id,r.requisition_id,r.requisition_revision)
    WHERE r.id=p_rfq AND r.organization_id=p_org AND public.b2b_allowed(p_actor,p_org,v.department_id,p_permission)
  )
$$;

CREATE FUNCTION public.b2b_supplier_can_bid(p_supplier uuid,p_buyer uuid,p_rfq uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
  SELECT p_supplier<>p_buyer AND EXISTS (
    SELECT 1 FROM public.institutional_requests r JOIN public.organizations o ON o.id=r.organization_id
    WHERE r.id=p_rfq AND r.organization_id=p_buyer AND o.verification_status='approved' AND o.is_active
      AND (r.visibility='open' OR EXISTS (
        SELECT 1 FROM public.b2b_rfq_invitations i WHERE i.buyer_org=p_buyer AND i.rfq_id=p_rfq AND i.supplier_org=p_supplier
      ))
  )
$$;

CREATE FUNCTION public.b2b_rfq_track(p_actor uuid,p_org uuid,p_rfq uuid,p_version int,p_action text,p_request text)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
  PERFORM public.identity_audit(p_actor,'b2b.rfq.'||p_action,'institutional_request',p_rfq,p_request,
    jsonb_build_object('organizationId',p_org,'version',p_version));
  INSERT INTO public.outbox_events(aggregate_type,aggregate_id,event_type,payload)
  VALUES('institutional_request',p_rfq,'b2b.rfq.'||p_action,jsonb_build_object('organizationId',p_org,'version',p_version));
END $$;

CREATE FUNCTION public.b2b_rfq_create(p_actor uuid,p_org uuid,p_key uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE req public.b2b_requisitions; v public.b2b_requisition_versions; rfq public.institutional_requests;
  deadline timestamptz := (p_data->>'quoteDeadline')::timestamptz; cached jsonb; supplier uuid;
  scope text := 'b2b.rfq:'||p_org; suppliers uuid[];
BEGIN
  PERFORM 1 FROM public.organizations WHERE id=p_org FOR SHARE;
  SELECT * INTO req FROM public.b2b_requisitions WHERE organization_id=p_org AND id=(p_data->>'requisitionId')::uuid FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT * INTO v FROM public.b2b_requisition_versions WHERE organization_id=p_org AND requisition_id=req.id AND revision=req.revision;
  IF NOT public.b2b_allowed(p_actor,p_org,v.department_id,'b2b.source') THEN RAISE insufficient_privilege; END IF;
  cached:=public.commerce_begin_command(p_actor,scope,p_key,p_data);
  IF cached IS NOT NULL THEN RETURN cached; END IF;
  IF req.status<>'approved' OR req.revision<>(p_data->>'requisitionRevision')::int
    OR NOT EXISTS(SELECT 1 FROM public.b2b_budget_reservations r WHERE r.organization_id=p_org AND r.requisition_id=req.id
      AND r.revision=req.revision AND r.released_at IS NULL)
  THEN RAISE EXCEPTION 'Select the approved requisition revision with an active reservation.' USING ERRCODE='TP409'; END IF;
  IF deadline<=clock_timestamp() OR (deadline AT TIME ZONE 'Asia/Kolkata')::date>v.target_delivery THEN
    RAISE EXCEPTION 'Use a future quote deadline before the delivery date.' USING ERRCODE='22023';
  END IF;

  SELECT COALESCE(array_agg(DISTINCT value::uuid),'{}') INTO suppliers FROM jsonb_array_elements_text(p_data->'supplierIds');
  IF (p_data->>'visibility'='direct' AND cardinality(suppliers)<>1)
    OR (p_data->>'visibility'='restricted' AND cardinality(suppliers)=0)
    OR (p_data->>'visibility'='open' AND cardinality(suppliers)<>0)
  THEN RAISE EXCEPTION 'The supplier list must match RFQ visibility.' USING ERRCODE='22023'; END IF;
  FOREACH supplier IN ARRAY suppliers LOOP
    IF supplier=p_org OR NOT public.b2b_supplier_eligible(supplier) THEN
      RAISE EXCEPTION 'An invited supplier is ineligible.' USING ERRCODE='22023';
    END IF;
  END LOOP;

  INSERT INTO public.institutional_requests(organization_id,created_by,title,requirements_summary,target_delivery_date,
    status,requisition_id,requisition_revision,visibility,current_version,quote_deadline)
  VALUES(p_org,p_actor,v.title,v.purpose,v.target_delivery,'draft',req.id,req.revision,p_data->>'visibility',1,deadline)
  RETURNING * INTO rfq;
  INSERT INTO public.b2b_rfq_versions(buyer_org,rfq_id,version,lines,commercial_terms,quote_deadline,created_by)
  SELECT p_org,rfq.id,1,jsonb_agg((line.value-'locationId')||jsonb_build_object(
    'lineNo',line.ordinality,'deliveryCity',u.delivery_address->>'city','deliveryPin',u.delivery_address->>'pinCode') ORDER BY line.ordinality),
    p_data->>'commercialTerms',deadline,p_actor
  FROM jsonb_array_elements(v.requirements) WITH ORDINALITY line(value,ordinality)
  JOIN public.b2b_units u ON u.organization_id=p_org AND u.id=(line.value->>'locationId')::uuid;
  INSERT INTO public.b2b_rfq_invitations(buyer_org,rfq_id,supplier_org) SELECT p_org,rfq.id,unnest(suppliers);
  UPDATE public.b2b_requisitions SET status='rfq_initiated' WHERE organization_id=p_org AND id=req.id;
  PERFORM public.b2b_rfq_track(p_actor,p_org,rfq.id,1,'draft',p_request);
  RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',rfq.id,'version',1,'status',rfq.status,'reference',rfq.rfq_number));
END $$;

CREATE FUNCTION public.b2b_rfq_change(p_actor uuid,p_org uuid,p_rfq uuid,p_action text,p_key uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE rfq public.institutional_requests; cached jsonb; version public.b2b_rfq_versions; next_status text;
  next_version int; deadline timestamptz; scope text := 'b2b.rfq:'||p_org;
BEGIN
  PERFORM 1 FROM public.organizations WHERE id=p_org FOR SHARE;
  IF NOT public.b2b_buyer_sourcing(p_actor,p_org,p_rfq,'b2b.source') THEN RETURN NULL; END IF;
  SELECT * INTO rfq FROM public.institutional_requests WHERE organization_id=p_org AND id=p_rfq FOR UPDATE;
  cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('id',p_rfq,'action',p_action,'data',p_data));
  IF cached IS NOT NULL THEN RETURN cached; END IF;
  IF (p_data->>'version')::int<>rfq.current_version THEN RAISE EXCEPTION 'Refresh the RFQ version.' USING ERRCODE='TP409'; END IF;
  next_version:=rfq.current_version;
  deadline:=rfq.quote_deadline;
  IF p_action='publish' AND rfq.status='draft' AND deadline>clock_timestamp() THEN
    next_status:='receiving';
  ELSIF p_action='amend' AND rfq.status IN ('draft','receiving','evaluation') THEN
    SELECT * INTO version FROM public.b2b_rfq_versions WHERE buyer_org=p_org AND rfq_id=p_rfq AND b2b_rfq_versions.version=rfq.current_version;
    deadline:=(p_data->>'quoteDeadline')::timestamptz;
    IF deadline<=clock_timestamp() OR (deadline AT TIME ZONE 'Asia/Kolkata')::date>rfq.target_delivery_date
      OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_data->'specifications') s WHERE (s->>'lineNo')::int>jsonb_array_length(version.lines))
    THEN RAISE EXCEPTION 'The amendment deadline or line reference is invalid.' USING ERRCODE='22023'; END IF;
    next_version:=rfq.current_version+1;
    next_status:=CASE WHEN rfq.status='draft' THEN 'draft' ELSE 'receiving' END;
    INSERT INTO public.b2b_rfq_versions(buyer_org,rfq_id,version,lines,commercial_terms,quote_deadline,reason,created_by)
    SELECT p_org,p_rfq,next_version,jsonb_agg(CASE WHEN s IS NULL THEN item.value
      ELSE item.value||jsonb_build_object('specification',s->>'specification') END ORDER BY item.ordinality),
      version.commercial_terms,deadline,p_data->>'reason',p_actor
    FROM jsonb_array_elements(version.lines) WITH ORDINALITY item(value,ordinality)
    LEFT JOIN LATERAL (
      SELECT spec FROM jsonb_array_elements(p_data->'specifications') spec WHERE (spec->>'lineNo')::int=item.ordinality
    ) spec(s) ON true;
  ELSIF p_action='cancel' AND rfq.status IN ('draft','receiving','evaluation') AND rfq.accepted_minor=0 THEN
    PERFORM public.b2b_budget_release(p_org,rfq.requisition_id,rfq.requisition_revision);
    UPDATE public.b2b_requisitions SET status='withdrawn' WHERE organization_id=p_org AND id=rfq.requisition_id;
    PERFORM public.b2b_track(p_actor,p_org,rfq.requisition_id,rfq.requisition_revision,'withdrawn',p_request,p_data->>'reason');
    next_status:='cancelled';
  ELSE
    RAISE EXCEPTION 'The RFQ cannot perform that transition.' USING ERRCODE='TP409';
  END IF;
  UPDATE public.institutional_requests SET status=next_status,current_version=next_version,quote_deadline=deadline
    WHERE organization_id=p_org AND id=p_rfq;
  IF next_status='receiving' THEN
    INSERT INTO public.notifications(user_id,category,title,body)
    SELECT DISTINCT o.owner_user_id,'partner',CASE WHEN p_action='amend' THEN 'RFQ specifications revised' ELSE 'Institutional RFQ invitation' END,
      rfq.rfq_number FROM public.organizations o
    WHERE o.is_active AND (EXISTS(SELECT 1 FROM public.b2b_rfq_invitations i WHERE i.buyer_org=p_org AND i.rfq_id=p_rfq AND i.supplier_org=o.id)
      OR (p_action='amend' AND EXISTS(SELECT 1 FROM public.institutional_quotes q WHERE q.rfq_id=p_rfq AND q.bidder_organization_id=o.id)));
  END IF;
  PERFORM public.b2b_rfq_track(p_actor,p_org,p_rfq,next_version,p_action,p_request);
  RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',p_rfq,'version',next_version,'status',next_status));
END $$;

CREATE FUNCTION public.b2b_quote_submit(p_actor uuid,p_supplier uuid,p_rfq uuid,p_quote uuid,p_key uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE rfq public.institutional_requests; bid public.institutional_quotes; version public.b2b_rfq_versions; scope text:='b2b.quote:'||p_supplier;
  cached jsonb; entry jsonb; requirement jsonb; priced jsonb:='[]'; line_num int; qty numeric; unit_price bigint; tax_bps int;
  base numeric; tax bigint; subtotal bigint:=0; taxes bigint:=0; next_version int; expires timestamptz:=(p_data->>'validUntil')::timestamptz;
BEGIN
  PERFORM 1 FROM public.organizations WHERE id=p_supplier FOR SHARE;
  IF NOT public.b2b_supplier_actor(p_actor,p_supplier) THEN RAISE insufficient_privilege; END IF;
  IF p_quote IS NOT NULL THEN
    SELECT q.rfq_id INTO p_rfq FROM public.institutional_quotes q WHERE q.id=p_quote AND q.bidder_organization_id=p_supplier AND q.current_version IS NOT NULL;
    IF NOT FOUND THEN RETURN NULL; END IF;
  END IF;
  SELECT * INTO rfq FROM public.institutional_requests WHERE id=p_rfq AND requisition_id IS NOT NULL FOR UPDATE;
  IF NOT FOUND OR NOT public.b2b_supplier_can_bid(p_supplier,rfq.organization_id,p_rfq) OR rfq.status='draft' THEN RETURN NULL; END IF;
  cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('rfqId',p_rfq,'quoteId',p_quote,'data',p_data));
  IF cached IS NOT NULL THEN RETURN cached; END IF;
  IF rfq.status<>'receiving' OR rfq.quote_deadline<=clock_timestamp() OR rfq.current_version<>(p_data->>'rfqVersion')::int THEN
    RAISE EXCEPTION 'Quote against the current RFQ version before the deadline.' USING ERRCODE='TP409';
  END IF;
  IF expires<=rfq.quote_deadline THEN RAISE EXCEPTION 'A quote must stay valid beyond the deadline.' USING ERRCODE='22023'; END IF;
  SELECT * INTO bid FROM public.institutional_quotes WHERE rfq_id=p_rfq AND bidder_organization_id=p_supplier;
  IF (bid.id IS NOT NULL AND (p_quote IS DISTINCT FROM bid.id OR bid.current_version IS DISTINCT FROM (p_data->>'quoteVersion')::int))
    OR (bid.id IS NULL AND p_quote IS NOT NULL) THEN
    RAISE EXCEPTION 'Reload your quotation before revising it.' USING ERRCODE='TP409';
  END IF;
  next_version:=COALESCE(bid.current_version+1,1);
  SELECT * INTO version FROM public.b2b_rfq_versions WHERE buyer_org=rfq.organization_id AND rfq_id=p_rfq AND b2b_rfq_versions.version=rfq.current_version;

  FOR entry IN SELECT value FROM jsonb_array_elements(p_data->'lines') LOOP
    line_num:=(entry->>'lineNo')::int;
    qty:=(entry->>'quantity')::numeric;
    unit_price:=(entry->>'unitMinor')::bigint;
    tax_bps:=(entry->>'taxBps')::int;
    requirement:=version.lines->(line_num-1);
    base:=round(qty*unit_price);
    IF requirement IS NULL OR qty<=0 OR qty>(requirement->>'quantity')::numeric OR base NOT BETWEEN 1 AND 999999999999999
      OR (requirement->>'unit'='piece' AND trunc(qty)<>qty) THEN
      RAISE EXCEPTION 'A quoted line exceeds its approved quantity or has an invalid price.' USING ERRCODE='22023';
    END IF;
    tax:=round(base*tax_bps/10000)::bigint;
    subtotal:=subtotal+base::bigint;
    taxes:=taxes+tax;
    priced:=priced||jsonb_build_array(jsonb_build_object('line',line_num,'qty',qty,'unit',unit_price,'rate',tax_bps,'base',base,'tax',tax));
  END LOOP;

  IF bid.id IS NULL THEN
    INSERT INTO public.institutional_quotes(rfq_id,bidder_organization_id,submitted_by,valid_until,subtotal_minor,tax_minor,total_minor,current_version)
    VALUES(p_rfq,p_supplier,p_actor,(expires AT TIME ZONE 'Asia/Kolkata')::date,subtotal,taxes,subtotal+taxes,next_version) RETURNING * INTO bid;
  ELSE
    UPDATE public.institutional_quotes SET valid_until=(expires AT TIME ZONE 'Asia/Kolkata')::date,
      subtotal_minor=subtotal,tax_minor=taxes,total_minor=subtotal+taxes,current_version=next_version,status='submitted'
    WHERE id=bid.id AND rfq_id=p_rfq AND bidder_organization_id=p_supplier;
  END IF;
  INSERT INTO public.b2b_quote_versions(quote_id,version,buyer_org,rfq_id,rfq_version,supplier_org,submitted_by,valid_until,
    lead_days,payment_terms,deviations,subtotal_minor,tax_minor,total_minor)
  VALUES(bid.id,next_version,rfq.organization_id,p_rfq,rfq.current_version,p_supplier,p_actor,expires,
    (p_data->>'leadDays')::int,p_data->>'paymentTerms',p_data->>'deviations',subtotal,taxes,subtotal+taxes);
  INSERT INTO public.b2b_quote_lines(quote_id,version,line_no,quantity,unit_minor,tax_bps,subtotal_minor,tax_minor)
  SELECT bid.id,next_version,x.line,x.qty,x.unit,x.rate,x.base,x.tax
    FROM jsonb_to_recordset(priced) x(line int,qty numeric,unit bigint,rate int,base bigint,tax bigint);

  PERFORM public.identity_audit(p_actor,'b2b.quotation.submitted','institutional_quote',bid.id,p_request,
    jsonb_build_object('revision',next_version,'rfqVersion',rfq.current_version));
  RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',bid.id,'version',next_version,'totalMinor',(subtotal+taxes)::text));
END $$;

CREATE FUNCTION public.b2b_rfq_page(p_actor uuid,p_org uuid,p_supplier boolean,p_after uuid,p_limit int)
RETURNS TABLE(id uuid,reference text,title text,version int,status text,visibility text,"quoteDeadline" timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT r.id,r.rfq_number,r.title,r.current_version,
    CASE WHEN r.status='receiving' AND r.quote_deadline<=now() THEN 'evaluation' ELSE r.status END,r.visibility,r.quote_deadline
  FROM public.institutional_requests r
  WHERE r.requisition_id IS NOT NULL AND (p_after IS NULL OR r.id>p_after)
    AND (CASE WHEN p_supplier THEN public.b2b_supplier_actor(p_actor,p_org)
      AND r.status='receiving' AND r.quote_deadline>now() AND public.b2b_supplier_can_bid(p_org,r.organization_id,r.id)
      ELSE r.organization_id=p_org AND public.b2b_buyer_sourcing(p_actor,p_org,r.id,'b2b.read') END)
  ORDER BY r.id LIMIT least(greatest(p_limit,1),101)
$$;

CREATE FUNCTION public.b2b_rfq_get(p_actor uuid,p_org uuid,p_rfq uuid,p_version int,p_supplier boolean)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT jsonb_build_object('id',r.id,'reference',r.rfq_number,'title',r.title,'visibility',r.visibility,
    'status',CASE WHEN r.status='receiving' AND r.quote_deadline<=now() THEN 'evaluation' ELSE r.status END,
    'currentVersion',r.current_version,'version',v.version,'quoteDeadline',v.quote_deadline,
    'commercialTerms',v.commercial_terms,'lines',v.lines,'revisionReason',v.reason,'targetDelivery',r.target_delivery_date)
  FROM public.institutional_requests r JOIN public.b2b_rfq_versions v ON (v.buyer_org,v.rfq_id,v.version)=(r.organization_id,r.id,coalesce(p_version,r.current_version))
  WHERE r.id=p_rfq AND (CASE WHEN p_supplier THEN r.status NOT IN ('draft','cancelled') AND public.b2b_supplier_actor(p_actor,p_org)
    AND public.b2b_supplier_can_bid(p_org,r.organization_id,p_rfq)
    ELSE r.organization_id=p_org AND public.b2b_buyer_sourcing(p_actor,p_org,r.id,'b2b.read') END)
$$;

CREATE FUNCTION public.b2b_quote_data(p_id uuid,p_version int) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
  SELECT jsonb_build_object('id',v.quote_id,'version',v.version,'rfqId',v.rfq_id,'rfqVersion',v.rfq_version,'supplierId',v.supplier_org,
    'leadDays',v.lead_days,'paymentTerms',v.payment_terms,'deviations',v.deviations,'validUntil',v.valid_until,
    'subtotalMinor',v.subtotal_minor::text,'taxMinor',v.tax_minor::text,'totalMinor',v.total_minor::text,'currency','INR',
    'lines',(SELECT jsonb_agg(jsonb_build_object('lineNo',l.line_no,'quantity',l.quantity::text,'unitMinor',l.unit_minor::text,
      'taxBps',l.tax_bps,'subtotalMinor',l.subtotal_minor::text,'taxMinor',l.tax_minor::text) ORDER BY l.line_no)
      FROM public.b2b_quote_lines l WHERE l.quote_id=v.quote_id AND l.version=v.version))
  FROM public.b2b_quote_versions v WHERE v.quote_id=p_id AND v.version=p_version
$$;

CREATE FUNCTION public.b2b_quote_read(p_actor uuid,p_org uuid,p_id uuid,p_version int)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT public.b2b_quote_data(q.id,coalesce(p_version,q.current_version))
  FROM public.institutional_quotes q WHERE q.id=p_id AND q.bidder_organization_id=p_org AND q.current_version IS NOT NULL
    AND public.b2b_supplier_actor(p_actor,p_org)
$$;

CREATE FUNCTION public.b2b_quote_for_rfq(p_actor uuid,p_org uuid,p_rfq uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT public.b2b_quote_data(q.id,q.current_version)
  FROM public.institutional_quotes q WHERE q.rfq_id=p_rfq AND q.bidder_organization_id=p_org AND q.current_version IS NOT NULL
    AND public.b2b_supplier_actor(p_actor,p_org)
$$;

CREATE FUNCTION public.b2b_quote_comparison(p_actor uuid,p_org uuid,p_rfq uuid,p_after uuid,p_limit int)
RETURNS TABLE(id uuid,quotation jsonb,"supplierName" text,eligible boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT q.id,public.b2b_quote_data(q.id,v.version),o.trade_name,
    v.rfq_version=r.current_version AND v.valid_until>now() AND public.b2b_supplier_eligible(v.supplier_org)
  FROM public.institutional_requests r JOIN public.institutional_quotes q ON q.rfq_id=r.id AND q.current_version IS NOT NULL
  JOIN public.b2b_quote_versions v ON v.quote_id=q.id AND v.version=q.current_version
  JOIN public.organizations o ON o.id=v.supplier_org
  WHERE r.organization_id=p_org AND r.id=p_rfq AND r.quote_deadline<=now() AND r.status IN ('receiving','evaluation','partially_awarded','awarded')
    AND public.b2b_buyer_sourcing(p_actor,p_org,p_rfq,'b2b.source')
    AND (p_after IS NULL OR q.id>p_after)
  ORDER BY q.id LIMIT least(greatest(p_limit,1),101)
$$;

CREATE FUNCTION public.b2b_rfq_award(p_actor uuid,p_org uuid,p_rfq uuid,p_key uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE rfq public.institutional_requests; bid public.b2b_quote_versions; quoted public.b2b_quote_lines;
  original public.b2b_rfq_versions; entry jsonb; existing numeric; supplier_used numeric;
  qty numeric; cap_minor bigint; subtotal bigint:=0; taxes bigint:=0; base bigint; tax bigint;
  priced jsonb:='[]'; award_id uuid; scope text:='b2b.award:'||p_org; cached jsonb; next_status text; budget record;
  requested_sizes jsonb; remaining_sizes jsonb; approved_sizes jsonb;
BEGIN
  PERFORM 1 FROM public.organizations WHERE id=p_org FOR SHARE;
  IF NOT public.b2b_buyer_sourcing(p_actor,p_org,p_rfq,'b2b.source') THEN RETURN NULL; END IF;
  SELECT * INTO rfq FROM public.institutional_requests WHERE organization_id=p_org AND id=p_rfq FOR UPDATE;
  cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('rfqId',p_rfq,'data',p_data));
  IF cached IS NOT NULL THEN RETURN cached; END IF;
  IF rfq.status NOT IN ('receiving','evaluation','partially_awarded') OR rfq.quote_deadline>clock_timestamp()
    OR rfq.current_version<>(p_data->>'rfqVersion')::int THEN
    RAISE EXCEPTION 'Only the current RFQ can be awarded after submissions close.' USING ERRCODE='TP409';
  END IF;
  SELECT v.* INTO bid FROM public.b2b_quote_versions v
    JOIN public.institutional_quotes q ON q.id=v.quote_id AND q.current_version=v.version
    WHERE v.buyer_org=p_org AND v.rfq_id=p_rfq AND v.quote_id=(p_data->>'quoteId')::uuid AND v.version=(p_data->>'quoteVersion')::int;
  IF NOT FOUND OR bid.rfq_version<>rfq.current_version OR bid.valid_until<=clock_timestamp()
    OR NOT public.b2b_supplier_eligible(bid.supplier_org) OR NOT public.b2b_supplier_can_bid(bid.supplier_org,p_org,p_rfq) THEN
    RAISE EXCEPTION 'Select a current, eligible, unexpired quotation.' USING ERRCODE='TP409';
  END IF;
  IF bid.deviations IS NOT NULL AND (p_data->>'acceptDeviations')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Explicitly accept the disclosed quotation deviations before awarding.' USING ERRCODE='TP409';
  END IF;
  SELECT * INTO original FROM public.b2b_rfq_versions WHERE buyer_org=p_org AND rfq_id=p_rfq AND version=rfq.current_version;
  SELECT estimated_minor INTO cap_minor FROM public.b2b_requisition_versions
    WHERE organization_id=p_org AND requisition_id=rfq.requisition_id AND revision=rfq.requisition_revision;

  FOR entry IN SELECT value FROM jsonb_array_elements(p_data->'lines') LOOP
    SELECT * INTO quoted FROM public.b2b_quote_lines
      WHERE quote_id=bid.quote_id AND version=bid.version AND line_no=(entry->>'lineNo')::int;
    IF NOT FOUND THEN RAISE EXCEPTION 'The selected quotation does not contain that line.' USING ERRCODE='22023'; END IF;
    qty:=(entry->>'quantity')::numeric;
    SELECT COALESCE(sum(l.quantity),0),COALESCE(sum(l.quantity) FILTER(WHERE a.quote_id=bid.quote_id),0)
    INTO existing,supplier_used FROM public.b2b_rfq_awards a JOIN public.b2b_rfq_award_lines l ON l.award_id=a.id
    WHERE a.buyer_org=p_org AND a.rfq_id=p_rfq AND l.line_no=quoted.line_no;
    IF qty<=0 OR qty+supplier_used>quoted.quantity
      OR qty+existing>(original.lines->(quoted.line_no-1)->>'quantity')::numeric
      OR (original.lines->(quoted.line_no-1)->>'unit'='piece' AND trunc(qty)<>qty) THEN
      RAISE EXCEPTION 'The proposed award exceeds the available quantity.' USING ERRCODE='TP409';
    END IF;
    approved_sizes:=coalesce(original.lines->(quoted.line_no-1)->'sizes','{}'::jsonb);
    requested_sizes:=coalesce(entry->'sizes','{}'::jsonb);
    IF approved_sizes<>'{}'::jsonb THEN
      SELECT coalesce(jsonb_object_agg(approved.key,(approved.value::int-coalesce(used.quantity,0)))
        FILTER (WHERE approved.value::int>coalesce(used.quantity,0)),'{}') INTO remaining_sizes
      FROM jsonb_each_text(approved_sizes) approved
      LEFT JOIN (
        SELECT size.key,sum(size.value::int) quantity
        FROM public.b2b_rfq_awards a JOIN public.b2b_rfq_award_lines l ON l.award_id=a.id
        CROSS JOIN LATERAL jsonb_each_text(l.sizes) size
        WHERE a.buyer_org=p_org AND a.rfq_id=p_rfq AND l.line_no=quoted.line_no GROUP BY size.key
      ) used ON used.key=approved.key;
      IF requested_sizes='{}'::jsonb AND qty+existing=(original.lines->(quoted.line_no-1)->>'quantity')::numeric THEN
        requested_sizes:=remaining_sizes;
      END IF;
      IF (SELECT coalesce(sum(value::int),0) FROM jsonb_each_text(requested_sizes))<>qty
        OR EXISTS(SELECT 1 FROM jsonb_each_text(requested_sizes) s
          WHERE s.value::int<1 OR s.value::int>coalesce((remaining_sizes->>s.key)::int,0))
      THEN RAISE EXCEPTION 'Allocate the available approved quantities by size.' USING ERRCODE='TP409'; END IF;
    ELSIF requested_sizes<>'{}'::jsonb THEN
      RAISE EXCEPTION 'The approved RFQ line has no size breakdown.' USING ERRCODE='22023';
    END IF;
    -- Round cumulative accepted quantities so splitting an allocation cannot change its price.
    base:=round((qty+supplier_used)*quoted.unit_minor)::bigint-round(supplier_used*quoted.unit_minor)::bigint;
    tax:=round(round((qty+supplier_used)*quoted.unit_minor)*quoted.tax_bps/10000)::bigint
      -round(round(supplier_used*quoted.unit_minor)*quoted.tax_bps/10000)::bigint;
    IF base<=0 THEN RAISE EXCEPTION 'The proposed quantity is below the billable increment.' USING ERRCODE='22023'; END IF;
    subtotal:=subtotal+base;
    taxes:=taxes+tax;
    priced:=priced||jsonb_build_array(jsonb_build_object('line',quoted.line_no,'qty',qty,'base',base,'tax',tax,'sizes',requested_sizes));
  END LOOP;
  IF rfq.accepted_minor+subtotal+taxes>cap_minor THEN
    RAISE EXCEPTION 'The award exceeds the approved requisition amount.' USING ERRCODE='TP409';
  END IF;

  FOR budget IN SELECT b.id FROM public.b2b_budget_reservations r JOIN public.b2b_budgets b ON b.id=r.budget_id AND b.organization_id=r.organization_id
    WHERE r.organization_id=p_org AND r.requisition_id=rfq.requisition_id AND r.revision=rfq.requisition_revision AND r.released_at IS NULL
    ORDER BY b.id FOR UPDATE OF b
  LOOP
    UPDATE public.b2b_budgets SET committed_minor=committed_minor+subtotal+taxes WHERE organization_id=p_org AND id=budget.id;
  END LOOP;
  IF NOT FOUND THEN RAISE EXCEPTION 'The requisition has no current budget reservation.' USING ERRCODE='TP409'; END IF;

  INSERT INTO public.b2b_rfq_awards(buyer_org,rfq_id,rfq_version,quote_id,quote_version,supplier_org,awarded_by,subtotal_minor,tax_minor,total_minor,reason,accepted_deviations)
  VALUES(p_org,p_rfq,rfq.current_version,bid.quote_id,bid.version,bid.supplier_org,p_actor,subtotal,taxes,subtotal+taxes,p_data->>'reason',bid.deviations IS NOT NULL)
  RETURNING id INTO award_id;
  INSERT INTO public.b2b_rfq_award_lines(award_id,line_no,quantity,subtotal_minor,tax_minor,sizes)
  SELECT award_id,x.line,x.qty,x.base,x.tax,x.sizes FROM jsonb_to_recordset(priced) x(line int,qty numeric,base bigint,tax bigint,sizes jsonb);
  SELECT CASE WHEN bool_and((item.value->>'quantity')::numeric=COALESCE(t.quantity,0)) THEN 'awarded' ELSE 'partially_awarded' END INTO next_status
  FROM jsonb_array_elements(original.lines) WITH ORDINALITY item(value,ordinality)
  LEFT JOIN (SELECT l.line_no,sum(l.quantity) AS quantity FROM public.b2b_rfq_awards a JOIN public.b2b_rfq_award_lines l ON l.award_id=a.id
    WHERE a.buyer_org=p_org AND a.rfq_id=p_rfq GROUP BY l.line_no) t ON t.line_no=item.ordinality;
  UPDATE public.institutional_requests SET status=next_status,accepted_minor=accepted_minor+subtotal+taxes
    WHERE organization_id=p_org AND id=p_rfq;
  INSERT INTO public.notifications(user_id,category,title,body)
  SELECT owner_user_id,'partner','Institutional RFQ allocation recorded',rfq.rfq_number FROM public.organizations WHERE id=bid.supplier_org;
  PERFORM public.b2b_rfq_track(p_actor,p_org,p_rfq,rfq.current_version,'allocation_recorded',p_request);
  RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',award_id,'status',next_status,'totalMinor',(subtotal+taxes)::text));
END $$;

CREATE FUNCTION public.b2b_thread_access(p_actor uuid,p_org uuid,p_rfq uuid,p_buyer uuid,p_supplier uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
  SELECT EXISTS(SELECT 1 FROM public.institutional_requests r WHERE r.id=p_rfq AND r.organization_id=p_buyer
    AND r.status NOT IN ('draft','cancelled') AND public.b2b_supplier_can_bid(p_supplier,p_buyer,p_rfq))
    AND (
      (p_org=p_buyer AND public.b2b_buyer_sourcing(p_actor,p_buyer,p_rfq,'b2b.source') AND public.b2b_supplier_eligible(p_supplier)
        AND EXISTS (SELECT 1 FROM public.b2b_rfq_invitations i WHERE i.buyer_org=p_buyer AND i.rfq_id=p_rfq AND i.supplier_org=p_supplier
          UNION ALL SELECT 1 FROM public.institutional_quotes q WHERE q.rfq_id=p_rfq AND q.bidder_organization_id=p_supplier AND q.current_version IS NOT NULL
          UNION ALL SELECT 1 FROM public.b2b_rfq_messages m WHERE m.buyer_org=p_buyer AND m.rfq_id=p_rfq AND m.supplier_org=p_supplier))
      OR (p_org=p_supplier AND public.b2b_supplier_actor(p_actor,p_supplier))
    )
$$;

CREATE FUNCTION public.b2b_message_send(p_actor uuid,p_org uuid,p_rfq uuid,p_supplier uuid,p_key uuid,p_body text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE rfq public.institutional_requests; saved uuid; cached jsonb; scope text:='b2b.message:'||p_org;
BEGIN
  SELECT * INTO rfq FROM public.institutional_requests WHERE id=p_rfq AND requisition_id IS NOT NULL FOR SHARE;
  IF NOT FOUND OR NOT public.b2b_thread_access(p_actor,p_org,p_rfq,rfq.organization_id,p_supplier) THEN RETURN NULL; END IF;
  cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('rfq',p_rfq,'supplier',p_supplier,'body',p_body));
  IF cached IS NOT NULL THEN RETURN cached; END IF;
  INSERT INTO public.b2b_rfq_messages(buyer_org,rfq_id,rfq_version,supplier_org,author_id,sent_by_buyer,body)
  VALUES(rfq.organization_id,p_rfq,rfq.current_version,p_supplier,p_actor,p_org=rfq.organization_id,p_body) RETURNING id INTO saved;
  PERFORM public.identity_audit(p_actor,'b2b.rfq.clarification','b2b_rfq_message',saved,p_request);
  RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',saved));
END $$;

CREATE FUNCTION public.b2b_message_list(p_actor uuid,p_org uuid,p_rfq uuid,p_supplier uuid,p_after uuid,p_limit int)
RETURNS TABLE(id uuid,"rfqVersion" int,"sentByBuyer" boolean,body text,"createdAt" timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT m.id,m.rfq_version,m.sent_by_buyer,m.body,m.created_at
  FROM public.b2b_rfq_messages m WHERE m.rfq_id=p_rfq AND m.supplier_org=p_supplier
    AND public.b2b_thread_access(p_actor,p_org,p_rfq,m.buyer_org,p_supplier) AND (p_after IS NULL OR m.id>p_after)
  ORDER BY m.id LIMIT least(greatest(p_limit,1),101)
$$;

CREATE FUNCTION public.b2b_awards_page(p_actor uuid,p_org uuid,p_rfq uuid,p_supplier boolean,p_after uuid,p_limit int)
RETURNS TABLE(id uuid,"supplierId" uuid,"quoteId" uuid,"quoteVersion" int,"totalMinor" text,lines jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
  SELECT a.id,a.supplier_org,a.quote_id,a.quote_version,a.total_minor::text,
    (SELECT jsonb_agg(jsonb_build_object('lineNo',l.line_no,'quantity',l.quantity::text,
      'subtotalMinor',l.subtotal_minor::text,'taxMinor',l.tax_minor::text,'sizes',l.sizes) ORDER BY l.line_no)
     FROM public.b2b_rfq_award_lines l WHERE l.award_id=a.id)
  FROM public.b2b_rfq_awards a WHERE a.rfq_id=p_rfq AND (p_after IS NULL OR a.id>p_after)
    AND (CASE WHEN p_supplier THEN a.supplier_org=p_org AND public.b2b_supplier_actor(p_actor,p_org)
      ELSE a.buyer_org=p_org AND public.b2b_buyer_sourcing(p_actor,p_org,p_rfq,'b2b.read') END)
  ORDER BY a.id LIMIT least(greatest(p_limit,1),101)
$$;

CREATE FUNCTION public.b2b_expire_rfqs() RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE item record; ended int:=0;
BEGIN
  FOR item IN SELECT id,organization_id,current_version FROM public.institutional_requests
    WHERE requisition_id IS NOT NULL AND status='receiving' AND quote_deadline<=now()
    ORDER BY quote_deadline,id LIMIT 100 FOR UPDATE SKIP LOCKED
  LOOP
    UPDATE public.institutional_requests SET status='evaluation' WHERE organization_id=item.organization_id AND id=item.id;
    PERFORM public.b2b_rfq_track(NULL,item.organization_id,item.id,item.current_version,'deadline_elapsed',NULL);
    ended:=ended+1;
  END LOOP;
  RETURN ended;
END $$;

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['b2b_rfq_versions','b2b_quote_versions','b2b_quote_lines','b2b_rfq_awards','b2b_rfq_award_lines','b2b_rfq_messages']
  LOOP
    EXECUTE format('CREATE TRIGGER b2b_sourcing_immutable BEFORE UPDATE OR DELETE ON public.%I
      FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation()',t);
  END LOOP;
  FOREACH t IN ARRAY ARRAY['b2b_rfq_versions','b2b_rfq_invitations','b2b_quote_versions','b2b_quote_lines','b2b_rfq_awards','b2b_rfq_award_lines','b2b_rfq_messages']
  LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',t);
    EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC,anon,authenticated',t);
  END LOOP;
END $$;

REVOKE ALL ON FUNCTION public.b2b_supplier_eligible(uuid),public.b2b_supplier_actor(uuid,uuid),
  public.b2b_supplier_can_bid(uuid,uuid,uuid),public.b2b_buyer_sourcing(uuid,uuid,uuid,text),public.b2b_rfq_track(uuid,uuid,uuid,int,text,text),
  public.b2b_rfq_create(uuid,uuid,uuid,jsonb,text),public.b2b_rfq_change(uuid,uuid,uuid,text,uuid,jsonb,text),
  public.b2b_quote_submit(uuid,uuid,uuid,uuid,uuid,jsonb,text),public.b2b_quote_data(uuid,int),public.b2b_quote_read(uuid,uuid,uuid,int),public.b2b_quote_for_rfq(uuid,uuid,uuid),
  public.b2b_rfq_page(uuid,uuid,boolean,uuid,int),public.b2b_rfq_get(uuid,uuid,uuid,int,boolean),public.b2b_quote_comparison(uuid,uuid,uuid,uuid,int),
  public.b2b_rfq_award(uuid,uuid,uuid,uuid,jsonb,text),public.b2b_thread_access(uuid,uuid,uuid,uuid,uuid),
  public.b2b_message_send(uuid,uuid,uuid,uuid,uuid,text,text),public.b2b_message_list(uuid,uuid,uuid,uuid,uuid,int),
  public.b2b_awards_page(uuid,uuid,uuid,boolean,uuid,int),public.b2b_expire_rfqs()
FROM PUBLIC,anon,authenticated;

DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_api') THEN
    GRANT EXECUTE ON FUNCTION public.b2b_rfq_create(uuid,uuid,uuid,jsonb,text),public.b2b_rfq_change(uuid,uuid,uuid,text,uuid,jsonb,text),
      public.b2b_quote_submit(uuid,uuid,uuid,uuid,uuid,jsonb,text),public.b2b_quote_read(uuid,uuid,uuid,int),public.b2b_quote_for_rfq(uuid,uuid,uuid),
      public.b2b_rfq_page(uuid,uuid,boolean,uuid,int),public.b2b_rfq_get(uuid,uuid,uuid,int,boolean),public.b2b_quote_comparison(uuid,uuid,uuid,uuid,int),
      public.b2b_rfq_award(uuid,uuid,uuid,uuid,jsonb,text),public.b2b_message_send(uuid,uuid,uuid,uuid,uuid,text,text),
      public.b2b_message_list(uuid,uuid,uuid,uuid,uuid,int),public.b2b_awards_page(uuid,uuid,uuid,boolean,uuid,int)
    TO tailorpath_api;
  END IF;
  IF EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_worker') THEN
    GRANT EXECUTE ON FUNCTION public.b2b_expire_rfqs() TO tailorpath_worker;
  END IF;
END $$;
