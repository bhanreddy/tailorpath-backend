CREATE TABLE public.service_arrival_challenges (
 appointment_id uuid PRIMARY KEY REFERENCES public.service_appointments(id) ON DELETE CASCADE, salt uuid NOT NULL,
 digest text NOT NULL,expires_at timestamptz NOT NULL,attempts int NOT NULL DEFAULT 0 CHECK(attempts BETWEEN 0 AND 5),
 verified_at timestamptz,created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.service_quotes DROP CONSTRAINT service_quotes_status_check;
ALTER TABLE public.service_quotes ADD CHECK(status IN ('pending_approval','approved','rejected','expired','clarification','superseded','withdrawn'));
ALTER TABLE public.service_quotes ADD COLUMN version int,ADD COLUMN expires_at timestamptz,ADD COLUMN snapshot jsonb,
 ADD COLUMN approved_by uuid REFERENCES public.profiles(id),ADD COLUMN response_message text;
CREATE UNIQUE INDEX service_quote_revision ON public.service_quotes(booking_id,version) WHERE version IS NOT NULL;
CREATE UNIQUE INDEX service_quote_current_offer ON public.service_quotes(booking_id) WHERE status IN ('pending_approval','clarification') AND version IS NOT NULL;
ALTER TABLE public.inspection_reports ADD COLUMN appointment_id uuid REFERENCES public.service_appointments(id) ON DELETE RESTRICT;
ALTER TABLE public.inspection_reports DROP CONSTRAINT inspection_reports_booking_id_key;
CREATE UNIQUE INDEX service_one_inspection_per_visit ON public.inspection_reports(appointment_id) WHERE appointment_id IS NOT NULL;

CREATE TABLE public.service_compatible_stock (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),service_part_id uuid NOT NULL REFERENCES public.service_parts(id) ON DELETE RESTRICT,
 inventory_id uuid NOT NULL REFERENCES public.inventories(id) ON DELETE RESTRICT,offer_id uuid NOT NULL REFERENCES public.vendor_offers(id) ON DELETE RESTRICT,
 product_id uuid REFERENCES public.products(id) ON DELETE RESTRICT,brand text NOT NULL,machine_class text NOT NULL,active boolean NOT NULL DEFAULT true
);
CREATE INDEX service_parts_lookup ON public.service_compatible_stock(machine_class,lower(brand),id) WHERE active;
CREATE TABLE public.service_part_allocations (
 quote_id uuid NOT NULL REFERENCES public.service_quotes(id) ON DELETE RESTRICT,inventory_id uuid NOT NULL REFERENCES public.inventories(id) ON DELETE RESTRICT,
 quantity int NOT NULL CHECK(quantity>0),state text NOT NULL DEFAULT 'reserved' CHECK(state IN ('reserved','installed','released')),
 PRIMARY KEY(quote_id,inventory_id)
);
CREATE TABLE public.service_work_orders (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),booking_id uuid NOT NULL UNIQUE REFERENCES public.service_bookings(id) ON DELETE RESTRICT,
 quote_id uuid REFERENCES public.service_quotes(id) ON DELETE RESTRICT,technician_id uuid NOT NULL REFERENCES public.technicians(id),
 status text NOT NULL DEFAULT 'authorized' CHECK(status IN ('authorized','working','awaiting_parts','reported','completed','disputed')),
 completion jsonb,completed_at timestamptz,created_at timestamptz NOT NULL DEFAULT now(),reported_at timestamptz
);

CREATE FUNCTION public.service_quote_immutable() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF OLD.snapshot IS NOT NULL AND (TG_OP='DELETE' OR
   (to_jsonb(NEW)-'status'-'approved_at'-'approved_by'-'rejected_at'-'response_message')
    IS DISTINCT FROM (to_jsonb(OLD)-'status'-'approved_at'-'approved_by'-'rejected_at'-'response_message')) THEN
  RAISE EXCEPTION 'A submitted quote snapshot is immutable.' USING ERRCODE='23514';
 END IF;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_service_quote_freeze BEFORE UPDATE OR DELETE ON public.service_quotes FOR EACH ROW EXECUTE FUNCTION public.service_quote_immutable();

CREATE FUNCTION public.service_arrival_code(p_customer uuid,p_booking uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; appointment public.service_appointments; code text; salt uuid:=gen_random_uuid(); expires timestamptz;
BEGIN
 SELECT * INTO b FROM public.service_bookings WHERE id=p_booking AND customer_id=p_customer FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO appointment FROM public.service_appointments WHERE booking_id=b.id AND status='scheduled' FOR UPDATE;
 IF NOT FOUND OR b.status NOT IN ('scheduled','en_route') OR now()<appointment.starts_at-interval '30 minutes'
   OR now()>appointment.ends_at+interval '2 hours' THEN
   RAISE EXCEPTION 'Arrival verification opens near the scheduled visit.' USING ERRCODE='TP409';
 END IF;
 IF EXISTS(SELECT 1 FROM public.service_arrival_challenges c WHERE c.appointment_id=appointment.id
   AND (c.verified_at IS NOT NULL OR c.created_at>now()-interval '1 minute')) THEN
   RAISE EXCEPTION 'Wait one minute before issuing another arrival code.' USING ERRCODE='TP409';
 END IF;
 code:=lpad((abs(hashtext(gen_random_uuid()::text)::bigint)%1000000)::text,6,'0');expires:=now()+interval '10 minutes';
 INSERT INTO public.service_arrival_challenges(appointment_id,salt,digest,expires_at) VALUES(appointment.id,salt,
  encode(sha256(convert_to(salt::text||code,'UTF8')),'hex'),expires)
 ON CONFLICT(appointment_id) DO UPDATE SET salt=EXCLUDED.salt,digest=EXCLUDED.digest,expires_at=EXCLUDED.expires_at,attempts=0,created_at=now();
 RETURN jsonb_build_object('code',code,'expiresAt',expires);
END $$;

CREATE FUNCTION public.service_verify_arrival(p_actor uuid,p_booking uuid,p_code text,p_override text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; a public.service_appointments; challenge public.service_arrival_challenges;
BEGIN
 SELECT * INTO b FROM public.service_bookings WHERE id=p_booking AND pricing_snapshot IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO a FROM public.service_appointments WHERE booking_id=b.id AND status='scheduled' FOR UPDATE;
 IF NOT FOUND OR b.status NOT IN ('scheduled','en_route') THEN RAISE EXCEPTION 'Arrival is not available.' USING ERRCODE='TP409'; END IF;
 IF p_override IS NOT NULL THEN
   IF NOT public.identity_has_permission(p_actor,'service.operations') THEN RAISE insufficient_privilege; END IF;
 ELSE
   IF NOT public.service_can_work(p_actor,a.technician_id) THEN RETURN NULL; END IF;
   SELECT * INTO challenge FROM public.service_arrival_challenges WHERE appointment_id=a.id FOR UPDATE;
   IF NOT FOUND OR challenge.expires_at<=clock_timestamp() OR challenge.attempts>=5 OR challenge.verified_at IS NOT NULL THEN
      RETURN jsonb_build_object('valid',false); END IF;
   IF challenge.digest IS DISTINCT FROM encode(sha256(convert_to(challenge.salt::text||p_code,'UTF8')),'hex') THEN
      UPDATE public.service_arrival_challenges SET attempts=attempts+1 WHERE appointment_id=a.id;
      RETURN jsonb_build_object('valid',false);
   END IF;
 END IF;
 UPDATE public.service_arrival_challenges SET verified_at=now() WHERE appointment_id=a.id;
 UPDATE public.service_appointments SET status='in_progress' WHERE id=a.id;
 UPDATE public.booking_assignments SET status='arrived' WHERE appointment_id=a.id;
 PERFORM public.service_set_state(b.id,'inspection',p_actor,p_override);
 PERFORM public.identity_audit(p_actor,'service.arrival.verified','service_booking',b.id,p_request,
  jsonb_build_object('override',p_override IS NOT NULL,'reason',p_override));
 RETURN jsonb_build_object('id',b.id,'valid',true);
END $$;

CREATE FUNCTION public.service_record_inspection(p_actor uuid,p_booking uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; a public.service_appointments; report uuid;
BEGIN
 SELECT * INTO b FROM public.service_bookings WHERE id=p_booking AND pricing_snapshot IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO a FROM public.service_appointments WHERE booking_id=b.id AND status='in_progress';
 IF NOT public.service_can_work(p_actor,a.technician_id) THEN RETURN NULL; END IF;
 IF b.status<>'inspection' THEN RAISE EXCEPTION 'Inspect the machine during a verified active visit.' USING ERRCODE='TP409'; END IF;
 INSERT INTO public.inspection_reports(booking_id,technician_id,diagnosis_summary,findings,appointment_id)
 VALUES(b.id,a.technician_id,p->>'diagnosis',(p-'diagnosis')||jsonb_build_object('reportedIssue',b.issue_summary,
   'template',COALESCE(b.policy_snapshot->'checklist','[]')),a.id) ON CONFLICT DO NOTHING RETURNING id INTO report;
 IF report IS NULL THEN RAISE EXCEPTION 'This visit already has an inspection record.' USING ERRCODE='TP409'; END IF;
 PERFORM public.identity_audit(p_actor,'service.inspection.recorded','service_booking',b.id,p_request);
 RETURN jsonb_build_object('id',report);
END $$;

CREATE FUNCTION public.service_part_stock(p_booking uuid,p_part uuid,p_tech uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT jsonb_build_object('id',m.id,'inventoryId',i.id,'partId',s.id,'name',s.name,'unitMinor',o.unit_price_minor::text,
  'available',i.sellable_qty::text)
 FROM public.service_bookings b JOIN public.service_compatible_stock m ON m.id=p_part AND m.active
 JOIN public.service_parts s ON s.id=m.service_part_id AND s.is_active
 JOIN public.inventories i ON i.id=m.inventory_id JOIN public.vendor_offers o ON o.id=m.offer_id AND o.sku_id=i.sku_id AND o.vendor_id=i.vendor_id
 JOIN public.vendors v ON v.id=i.vendor_id AND v.is_active AND v.verification_status='approved'
 JOIN public.technicians t ON t.id=p_tech AND t.organization_id=v.organization_id
 JOIN public.inventory_locations loc ON loc.id=i.location_id AND loc.is_active
 JOIN public.product_variants variant ON variant.id=o.variant_id AND variant.inventory_unit='piece'
 JOIN public.products product ON product.id=variant.product_id AND product.moderation_status='published'
 LEFT JOIN public.service_machines machine ON machine.id=b.machine_id
 WHERE b.id=p_booking AND lower(m.brand) IN ('all',lower(b.machine_brand)) AND m.machine_class=b.machine_class
   AND (m.product_id IS NULL OR m.product_id=machine.product_id)
   AND o.status='active' AND o.moderation_status='eligible' AND o.sell_unit='piece' AND o.inventory_per_unit*o.pack_size=1
$$;

CREATE FUNCTION public.service_submit_quote(p_actor uuid,p_booking uuid,p_key uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; a public.service_appointments; report uuid; quote uuid; rev int; sub bigint:=0; parts bigint:=0; labor bigint:=0;
 credit bigint; tax bigint; discount bigint; total bigint; line jsonb; part jsonb; lines jsonb:='[]'; qty int; unit bigint; amount bigint;
 validity timestamptz; snapshot jsonb; result jsonb; k text; rate int; scope text:='service.quote.submit';
BEGIN
 result:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('bookingId',p_booking));
 IF result IS NOT NULL THEN RETURN result; END IF;
 SELECT * INTO b FROM public.service_bookings WHERE id=p_booking AND pricing_snapshot IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO a FROM public.service_appointments WHERE booking_id=b.id AND status='in_progress';
 IF NOT public.service_can_work(p_actor,a.technician_id) THEN RETURN NULL; END IF;
 IF b.warranty_claim_id IS NOT NULL OR b.status NOT IN ('inspection','quote_pending') OR EXISTS(SELECT 1 FROM public.service_quotes WHERE booking_id=b.id AND status='approved') THEN
  RAISE EXCEPTION 'This booking does not accept another quotation.' USING ERRCODE='TP409'; END IF;
 SELECT id INTO report FROM public.inspection_reports WHERE appointment_id=a.id;
 IF report IS NULL THEN RAISE EXCEPTION 'Record the current inspection before requesting approval.' USING ERRCODE='TP409'; END IF;
 FOR line IN SELECT value FROM jsonb_array_elements(p->'lines') LOOP
   k:=line->>'kind';qty:=(line->>'quantity')::int;
   IF qty NOT BETWEEN 1 AND 1000 THEN RAISE invalid_parameter_value; END IF;
   IF k='spare_part' THEN
     part:=public.service_part_stock(b.id,(line->>'partId')::uuid,a.technician_id);
     IF part IS NULL THEN RAISE EXCEPTION 'A part is not approved for this machine and service inventory.' USING ERRCODE='TP409'; END IF;
     unit:=(part->>'unitMinor')::bigint;
   ELSE
     part:=NULL;unit:=(line->>'unitMinor')::bigint;
     IF k NOT IN ('labor','consumable') OR unit IS NULL OR unit NOT BETWEEN 0 AND 100000000 THEN RAISE invalid_parameter_value; END IF;
   END IF;
   amount:=qty*unit;sub:=sub+amount;
   IF k='spare_part' THEN parts:=parts+amount; ELSE labor:=labor+amount; END IF;
   lines:=lines||jsonb_build_array(jsonb_build_object('kind',k,'part',part,'description',COALESCE(part->>'name',line->>'description'),
     'quantity',qty,'unitMinor',unit::text,'lineMinor',amount::text));
 END LOOP;
 IF jsonb_array_length(lines) NOT BETWEEN 1 AND 25 THEN RAISE invalid_parameter_value; END IF;
 discount:=COALESCE((p->>'discountMinor')::bigint,0);
 IF discount<0 OR discount>sub THEN RAISE EXCEPTION 'The discount exceeds the submitted subtotal.' USING ERRCODE='TP409'; END IF;
 SELECT LEAST(sub-discount,COALESCE(SUM(pay.amount_minor-pay.refunded_minor),0)) INTO credit
 FROM public.service_payment_purposes purpose JOIN public.payments pay ON pay.id=purpose.payment_id
 WHERE purpose.booking_id=b.id AND purpose.purpose IN ('visit','fixed') AND purpose.charge_state='applied';
 rate:=COALESCE((b.pricing_snapshot->>'taxBps')::int,0);
 total:=sub-discount-credit;
 tax:=round(total::numeric*rate/(10000+rate))::bigint;
 SELECT COALESCE(max(version),0)+1 INTO rev FROM public.service_quotes WHERE booking_id=b.id;
 validity:=now()+make_interval(hours=>(p->>'validHours')::int);
 snapshot:=jsonb_build_object('version',rev,'lines',lines,'subtotalMinor',sub::text,'discountMinor',discount::text,
  'creditMinor',credit::text,'taxMinor',tax::text,'totalMinor',total::text,'currency','INR','terms',p->>'terms',
  'estimatedMinutes',(p->>'estimatedMinutes')::int,'warrantyDays',b.policy_snapshot->'warrantyDays');
 UPDATE public.service_quotes SET status='superseded' WHERE booking_id=b.id AND status IN ('pending_approval','clarification');
 INSERT INTO public.service_quotes(booking_id,inspection_report_id,technician_id,labor_charge_minor,parts_total_minor,inspection_credit_minor,tax_minor,
  payable_total_minor,version,expires_at,snapshot)
 VALUES(b.id,report,a.technician_id,labor,parts,credit,tax,total,rev,validity,snapshot) RETURNING id INTO quote;
 INSERT INTO public.service_quote_items(quote_id,service_part_id,item_type,description,quantity,unit_price_minor,line_total_minor)
  SELECT quote,(l#>>'{part,partId}')::uuid,l->>'kind',l->>'description',(l->>'quantity')::int,
   (l->>'unitMinor')::bigint,(l->>'lineMinor')::bigint FROM jsonb_array_elements(lines) l;
 PERFORM public.service_set_state(b.id,'quote_pending',p_actor);
 PERFORM public.service_notify(b.id,b.customer_id,'service.quote.submitted','Repair quote ready','Review the itemized quote before repair begins.');
 PERFORM public.identity_audit(p_actor,'service.quote.submitted','service_quote',quote,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',quote,'version',rev,'totalMinor',total::text));
END $$;

CREATE FUNCTION public.service_move_part(p_stock uuid,p_kind text,p_delta numeric,p_booking uuid,p_actor uuid)
RETURNS void LANGUAGE sql SET search_path=pg_catalog,public AS $$
 INSERT INTO public.inventory_movements(inventory_id,movement_type,delta_qty,reference_type,reference_id,actor_id,balance_after)
 SELECT id,p_kind,p_delta,'service_booking',p_booking,p_actor,
 jsonb_build_object('physical',available_qty::text,'reserved',reserved_qty::text,'sellable',sellable_qty::text,'version',version)
 FROM public.inventories WHERE id=p_stock
$$;

CREATE FUNCTION public.service_reserve_parts(p_quote uuid,p_actor uuid) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE q public.service_quotes; item record;
BEGIN
 SELECT * INTO q FROM public.service_quotes WHERE id=p_quote;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(q.snapshot->'lines') l WHERE l->>'kind'='spare_part'
  AND public.service_part_stock(q.booking_id,(l#>>'{part,id}')::uuid,q.technician_id) IS NULL) THEN
   RAISE EXCEPTION 'A part is unavailable from approved service stock.' USING ERRCODE='TP411';
 END IF;
 FOR item IN SELECT i.id, sum((l->>'quantity')::int)::int AS units FROM jsonb_array_elements(q.snapshot->'lines') l
  JOIN public.inventories i ON i.id=(l#>>'{part,inventoryId}')::uuid GROUP BY i.location_id,i.id ORDER BY i.location_id,i.id LOOP
   UPDATE public.inventories SET reserved_qty=reserved_qty+item.units,version=version+1 WHERE id=item.id AND sellable_qty>=item.units;
   IF NOT FOUND THEN RAISE EXCEPTION 'Required parts changed. No repair payment was started.' USING ERRCODE='TP411'; END IF;
   INSERT INTO public.service_part_allocations VALUES(p_quote,item.id,item.units,'reserved');
   PERFORM public.service_move_part(item.id,'reserve',-item.units,q.booking_id,p_actor);
 END LOOP;
END $$;

CREATE FUNCTION public.service_finish_parts(p_quote uuid,p_actor uuid,p_install boolean)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE q public.service_quotes; item record;
BEGIN
 SELECT * INTO q FROM public.service_quotes WHERE id=p_quote;
 FOR item IN SELECT s.inventory_id,s.quantity FROM public.service_part_allocations s JOIN public.inventories i ON i.id=s.inventory_id
 WHERE s.quote_id=p_quote AND s.state='reserved' ORDER BY i.location_id,i.id FOR UPDATE OF s LOOP
   UPDATE public.inventories SET reserved_qty=reserved_qty-item.quantity,version=version+1,
    available_qty=available_qty-CASE WHEN p_install THEN item.quantity ELSE 0 END
   WHERE id=item.inventory_id AND reserved_qty>=item.quantity AND (NOT p_install OR available_qty>=item.quantity);
   IF NOT FOUND THEN RAISE EXCEPTION 'Service inventory requires reconciliation.' USING ERRCODE='TP409'; END IF;
   UPDATE public.service_part_allocations SET state=CASE WHEN p_install THEN 'installed' ELSE 'released' END
    WHERE quote_id=p_quote AND inventory_id=item.inventory_id;
   PERFORM public.service_move_part(item.inventory_id,CASE WHEN p_install THEN 'commit_sale' ELSE 'release' END,
    CASE WHEN p_install THEN -item.quantity ELSE item.quantity END,q.booking_id,p_actor);
 END LOOP;
END $$;

CREATE FUNCTION public.service_respond_quote(p_actor uuid,p_booking uuid,p_quote uuid,p_key uuid,p jsonb,p_pay boolean,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; q public.service_quotes; action text:=p->>'action'; next_state text; result jsonb; scope text:='service.quote.respond';
BEGIN
 result:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('bookingId',p_booking,'quoteId',p_quote));
 IF result IS NOT NULL THEN RETURN result; END IF;
 SELECT * INTO b FROM public.service_bookings WHERE id=p_booking AND customer_id=p_actor FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO q FROM public.service_quotes WHERE id=p_quote AND booking_id=b.id AND version IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF b.status<>'quote_pending' OR q.status NOT IN ('pending_approval','clarification') OR q.expires_at<=clock_timestamp()
  OR q.version IS DISTINCT FROM (p->>'version')::int THEN
   RAISE EXCEPTION 'Review the latest unexpired quotation.' USING ERRCODE='TP409';
 END IF;
 IF action='approve' THEN
  IF q.payable_total_minor::text IS DISTINCT FROM p->>'totalMinor' THEN
    RAISE EXCEPTION 'The requested approval amount does not match the quotation.' USING ERRCODE='TP409'; END IF;
  IF q.payable_total_minor>0 AND NOT p_pay THEN RAISE EXCEPTION 'Online service payment is unavailable.' USING ERRCODE='TP503'; END IF;
  PERFORM public.service_reserve_parts(q.id,p_actor);
  UPDATE public.service_quotes SET status='approved',approved_at=now(),approved_by=p_actor WHERE id=q.id;
  UPDATE public.service_bookings SET total_authorized_minor=total_authorized_minor+q.payable_total_minor WHERE id=b.id;
  INSERT INTO public.service_work_orders(booking_id,quote_id,technician_id) VALUES(b.id,q.id,q.technician_id) ON CONFLICT(booking_id) DO UPDATE
   SET quote_id=EXCLUDED.quote_id,technician_id=EXCLUDED.technician_id,status='authorized' WHERE service_work_orders.status='void';
  IF q.payable_total_minor>0 THEN
   PERFORM public.service_add_payment(b.id,NULL,q.id,'repair',q.payable_total_minor);
   INSERT INTO public.background_jobs(job_type,payload,run_after) VALUES('service.expire_quote_payment',jsonb_build_object('quoteId',q.id),
     GREATEST(now()+interval '10 minutes',LEAST(q.expires_at,now()+interval '30 minutes')));
  END IF;
  next_state:='approved'; PERFORM public.service_set_state(b.id,'quote_approved',p_actor);
 ELSIF action IN ('reject','clarification') THEN
  next_state:=CASE WHEN action='reject' THEN 'rejected' ELSE action END;
  UPDATE public.service_quotes SET status=next_state,rejected_at=CASE WHEN action='reject' THEN now() END,response_message=p->>'reason' WHERE id=q.id;
  IF action='reject' THEN PERFORM public.service_set_state(b.id,'inspection',p_actor); END IF;
 ELSE RAISE invalid_parameter_value;
 END IF;
 PERFORM public.identity_audit(p_actor,'service.quote.'||next_state,'service_quote',q.id,p_request);
 PERFORM public.service_notify(b.id,(SELECT user_id FROM public.technicians WHERE id=q.technician_id),'service.quote.'||next_state,
   'Customer responded to a service quote','Open the job for the customer decision.',true);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',q.id,'status',next_state));
END $$;

CREATE FUNCTION public.service_work_action(p_actor uuid,p_booking uuid,p_action text,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; a public.service_appointments; work public.service_work_orders; authorized boolean; report boolean;
 outcome text:=p->>'outcome';
BEGIN
 SELECT * INTO b FROM public.service_bookings WHERE id=p_booking AND pricing_snapshot IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO a FROM public.service_appointments WHERE booking_id=b.id AND status='in_progress' FOR UPDATE;
 SELECT * INTO work FROM public.service_work_orders WHERE booking_id=b.id FOR UPDATE;
 IF p_action='confirm' THEN
   IF b.customer_id<>p_actor THEN RETURN NULL; END IF;
   IF b.status='completed' AND work.status='completed' THEN RETURN jsonb_build_object('id',b.id,'status','completed'); END IF;
   IF b.status<>'completion_pending' OR work.status<>'reported' OR a.id IS NULL THEN
    RAISE EXCEPTION 'There is no completion report ready to confirm.' USING ERRCODE='TP409'; END IF;
   PERFORM public.service_finish_parts(work.quote_id,p_actor,(work.completion->>'outcome')='repaired');
   UPDATE public.service_work_orders SET status='completed',completed_at=now() WHERE id=work.id;
   UPDATE public.service_appointments SET status='completed' WHERE id=a.id;
   UPDATE public.booking_assignments SET status='completed' WHERE appointment_id=a.id;
   UPDATE public.technicians SET completed_jobs_count=completed_jobs_count+1 WHERE id=a.technician_id;
   IF (work.completion->>'outcome')='repaired' AND COALESCE((b.policy_snapshot->>'warrantyDays')::int,0)>0 AND b.warranty_claim_id IS NULL THEN
     INSERT INTO public.service_warranties(booking_id,coverage_summary,expires_at)
     VALUES(b.id,'Work recorded in the confirmed service report',now()+make_interval(days=>(b.policy_snapshot->>'warrantyDays')::int));
   END IF;
   PERFORM public.service_set_state(b.id,'completed',p_actor);
 ELSE
   IF NOT public.service_can_work(p_actor,a.technician_id) THEN RETURN NULL; END IF;
   report:=EXISTS(SELECT 1 FROM public.inspection_reports WHERE appointment_id=a.id);
   authorized:=work.id IS NOT NULL AND work.status IN ('authorized','working','awaiting_parts')
    AND NOT EXISTS(SELECT 1 FROM public.service_payment_purposes WHERE quote_id=work.quote_id AND charge_state<>'applied');
   IF p_action='start' AND b.status IN ('quote_approved','inspection') AND report
      AND (authorized OR b.pricing_snapshot->>'purpose'='fixed' OR b.warranty_claim_id IS NOT NULL) THEN
     INSERT INTO public.service_work_orders(booking_id,technician_id,status) VALUES(b.id,a.technician_id,'working')
     ON CONFLICT(booking_id) DO UPDATE SET status='working',technician_id=a.technician_id;
     UPDATE public.booking_assignments SET status='in_progress' WHERE appointment_id=a.id;
     PERFORM public.service_set_state(b.id,'in_progress',p_actor);
   ELSIF p_action='pause' AND report AND b.status IN ('inspection','quote_pending','quote_approved','in_progress') THEN
     UPDATE public.service_work_orders SET status='awaiting_parts' WHERE booking_id=b.id;
     UPDATE public.service_appointments SET status='completed',note=p->>'notes' WHERE id=a.id;
     UPDATE public.booking_assignments SET status='completed' WHERE appointment_id=a.id;
     PERFORM public.service_set_state(b.id,'awaiting_parts',p_actor,p->>'notes');
   ELSIF p_action='report' AND report AND ((outcome='repaired' AND b.status='in_progress' AND work.status='working') OR
    (outcome IN ('inspection_only','unrepairable') AND b.status='inspection' AND work.id IS NULL)) THEN
     IF EXISTS(SELECT 1 FROM public.service_quotes q CROSS JOIN LATERAL jsonb_array_elements(q.snapshot->'lines') item
       WHERE q.id=work.quote_id AND item->>'kind'='spare_part' AND NOT COALESCE((p->'installedPartIds') ? (item#>>'{part,id}'),false)) THEN
       RAISE EXCEPTION 'Confirm every installed quoted part. Ask service operations to reconcile unused paid parts.' USING ERRCODE='TP409';
     END IF;
     INSERT INTO public.service_work_orders(booking_id,technician_id,status,completion,reported_at)
      VALUES(b.id,a.technician_id,'reported',p,now()) ON CONFLICT(booking_id) DO UPDATE
      SET status='reported',completion=EXCLUDED.completion,reported_at=now(),technician_id=a.technician_id;
     PERFORM public.service_set_state(b.id,'completion_pending',p_actor);
   ELSE RAISE EXCEPTION 'This action requires an active visit and applicable authorizations.' USING ERRCODE='TP409';
   END IF;
 END IF;
 PERFORM public.identity_audit(p_actor,'service.work.'||p_action,'service_booking',b.id,p_request);
 RETURN jsonb_build_object('id',b.id,'status',(SELECT status FROM public.service_bookings WHERE id=b.id));
END $$;

ALTER TABLE public.service_arrival_challenges ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.service_compatible_stock ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.service_part_allocations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.service_work_orders ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.service_arrival_challenges,public.service_compatible_stock,public.service_part_allocations,public.service_work_orders,
 public.service_quotes,public.service_quote_items,public.inspection_reports FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.service_quote_immutable(),public.service_arrival_code(uuid,uuid),public.service_verify_arrival(uuid,uuid,text,text,text),
 public.service_record_inspection(uuid,uuid,jsonb,text),public.service_part_stock(uuid,uuid,uuid),public.service_submit_quote(uuid,uuid,uuid,jsonb,text),
 public.service_move_part(uuid,text,numeric,uuid,uuid),public.service_reserve_parts(uuid,uuid),public.service_finish_parts(uuid,uuid,boolean),
 public.service_respond_quote(uuid,uuid,uuid,uuid,jsonb,boolean,text),public.service_work_action(uuid,uuid,text,jsonb,text) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.service_arrival_code(uuid,uuid),public.service_verify_arrival(uuid,uuid,text,text,text),
  public.service_record_inspection(uuid,uuid,jsonb,text),public.service_submit_quote(uuid,uuid,uuid,jsonb,text),
  public.service_respond_quote(uuid,uuid,uuid,uuid,jsonb,boolean,text),public.service_work_action(uuid,uuid,text,jsonb,text) TO tailorpath_api;
 END IF;
END $$;
