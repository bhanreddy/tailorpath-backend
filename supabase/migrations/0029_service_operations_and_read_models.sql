CREATE TABLE public.service_warranty_claims (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),warranty_id uuid NOT NULL REFERENCES public.service_warranties(id) ON DELETE RESTRICT,
 customer_id uuid NOT NULL REFERENCES public.profiles(id),issue text NOT NULL,
 status text NOT NULL DEFAULT 'requested' CHECK(status IN ('requested','approved','rejected','scheduled','resolved')),
 rework_booking_id uuid UNIQUE REFERENCES public.service_bookings(id),decision_note text,created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX service_one_open_warranty_claim ON public.service_warranty_claims(warranty_id) WHERE status IN ('requested','approved','scheduled');
ALTER TABLE public.service_bookings ADD FOREIGN KEY(warranty_claim_id) REFERENCES public.service_warranty_claims(id);
CREATE TABLE public.service_dispute_context (
 dispute_id uuid PRIMARY KEY REFERENCES public.disputes(id) ON DELETE RESTRICT,prior_status text NOT NULL
);
ALTER TABLE public.service_warranty_claims ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.service_dispute_context ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.service_warranty_claims,public.service_dispute_context,public.service_warranties,public.service_reviews FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.service_save_machine(p_actor uuid,p_id uuid,p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE m public.service_machines; source_product uuid:=(p->>'productId')::uuid;
BEGIN
 IF source_product IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.products x JOIN public.categories c ON c.id=x.category_id
  WHERE x.id=source_product AND x.moderation_status='published' AND c.slug IN ('domestic-machines','industrial-machines','embroidery-machines','overlock-machines','sewing-machines')) THEN
   RAISE EXCEPTION 'Choose a published sewing machine.' USING ERRCODE='TP409';
 END IF;
 IF p_id IS NULL THEN
   INSERT INTO public.service_machines(customer_id,product_id,nickname,brand,model,machine_class,purchased_on,serial_number,warranty_note)
   VALUES(p_actor,source_product,p->>'nickname',p->>'brand',p->>'model',p->>'machineClass',(p->>'purchasedOn')::date,p->>'serialNumber',p->>'warranty')
   RETURNING * INTO m;
 ELSIF p='{}'::jsonb THEN
   UPDATE public.service_machines SET archived_at=now() WHERE id=p_id AND customer_id=p_actor AND archived_at IS NULL RETURNING * INTO m;
 ELSE
   UPDATE public.service_machines SET product_id=source_product,nickname=p->>'nickname',brand=p->>'brand',
   model=p->>'model',machine_class=p->>'machineClass',purchased_on=(p->>'purchasedOn')::date,serial_number=p->>'serialNumber',warranty_note=p->>'warranty'
   WHERE id=p_id AND customer_id=p_actor AND archived_at IS NULL RETURNING * INTO m;
 END IF;
 RETURN CASE WHEN m.id IS NULL THEN NULL ELSE to_jsonb(m)-'customer_id' END;
END $$;

CREATE FUNCTION public.service_save_calendar(p_actor uuid,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE tech uuid; rid uuid; calendar_action text:=p->>'action';
BEGIN
 SELECT id INTO tech FROM public.technicians WHERE user_id=p_actor AND is_active AND verification_status='approved' FOR UPDATE;
 IF tech IS NULL OR NOT public.service_can_work(p_actor,tech) THEN RAISE insufficient_privilege; END IF;
 IF calendar_action='window' THEN
   INSERT INTO public.technician_availability(technician_id,slot_date,weekday,start_time,end_time,is_available)
   VALUES(tech,(p->>'date')::date,(p->>'weekday')::smallint,(p->>'starts')::time,(p->>'ends')::time,COALESCE((p->>'available')::boolean,true))
   ON CONFLICT DO NOTHING RETURNING id INTO rid;
   IF rid IS NULL THEN RAISE EXCEPTION 'A window with this calendar start already exists.' USING ERRCODE='TP409'; END IF;
 ELSIF calendar_action='block' THEN
   INSERT INTO public.service_calendar_blocks(technician_id,period,reason) VALUES(tech,
    tstzrange((p->>'from')::timestamptz,(p->>'to')::timestamptz,'[)'),p->>'reason') RETURNING id INTO rid;
 ELSIF calendar_action='remove-window' THEN
   DELETE FROM public.technician_availability WHERE id=(p->>'id')::uuid AND technician_id=tech RETURNING id INTO rid;
 ELSIF calendar_action='remove-block' THEN
   DELETE FROM public.service_calendar_blocks WHERE id=(p->>'id')::uuid AND technician_id=tech RETURNING id INTO rid;
 ELSE RAISE invalid_parameter_value;
 END IF;
 IF rid IS NULL THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'service.calendar.'||calendar_action,'technician',tech,p_request);
 RETURN jsonb_build_object('id',rid);
END $$;

CREATE FUNCTION public.service_warranty_action(p_actor uuid,p_source uuid,p_key uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE w public.service_warranties; b public.service_bookings; claim public.service_warranty_claims; book uuid; visit uuid;
 start_at timestamptz; outcome text:=p->>'action'; result jsonb; scope text:='service.warranty';
BEGIN
 result:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('source',p_source));
 IF result IS NOT NULL THEN RETURN result; END IF;
 IF outcome='request' THEN
   SELECT * INTO b FROM public.service_bookings WHERE id=p_source AND customer_id=p_actor FOR UPDATE;
   IF NOT FOUND THEN RETURN NULL; END IF;
   SELECT * INTO w FROM public.service_warranties WHERE booking_id=b.id FOR UPDATE;
   IF NOT FOUND OR w.status<>'active' OR w.expires_at<=now() OR b.status<>'completed' THEN
     RAISE EXCEPTION 'This completed repair is outside an active warranty.' USING ERRCODE='TP409'; END IF;
   INSERT INTO public.service_warranty_claims(warranty_id,customer_id,issue) VALUES(w.id,p_actor,p->>'reason') RETURNING * INTO claim;
   UPDATE public.service_warranties SET status='claimed' WHERE id=w.id;
 ELSE
   IF NOT public.identity_has_permission(p_actor,'service.operations') THEN RAISE insufficient_privilege; END IF;
   SELECT * INTO claim FROM public.service_warranty_claims WHERE id=p_source FOR UPDATE;
   IF NOT FOUND THEN RETURN NULL; END IF;
   SELECT * INTO w FROM public.service_warranties WHERE id=claim.warranty_id FOR UPDATE;
   SELECT * INTO b FROM public.service_bookings WHERE id=w.booking_id FOR UPDATE;
   IF outcome IN ('approve','reject') AND claim.status='requested' THEN
    UPDATE public.service_warranty_claims SET status=CASE WHEN outcome='approve' THEN 'approved' ELSE 'rejected' END,
     decision_note=p->>'reason' WHERE id=claim.id RETURNING * INTO claim;
    IF outcome='reject' THEN UPDATE public.service_warranties SET status=CASE WHEN expires_at>now() THEN 'active' ELSE 'expired' END WHERE id=w.id; END IF;
   ELSIF outcome='schedule' AND claim.status='approved' THEN
    start_at:=(p->>'start')::timestamptz;
    INSERT INTO public.service_bookings(customer_id,service_id,status,machine_id,machine_brand,machine_model,machine_class,issue_summary,address_snapshot,
     service_pin_code,scheduled_start_at,scheduled_end_at,inspection_fee_minor,pricing_snapshot,policy_snapshot,warranty_claim_id)
    VALUES(b.customer_id,b.service_id,'requested',b.machine_id,b.machine_brand,b.machine_model,b.machine_class,claim.issue,b.address_snapshot,
     b.service_pin_code,start_at,start_at+make_interval(mins=>(b.policy_snapshot->>'durationMinutes')::int),0,
     b.pricing_snapshot||'{"purpose":"warranty","dueMinor":"0","visitMinor":"0","baseMinor":"0"}',b.policy_snapshot,claim.id)
    RETURNING id INTO book;
    visit:=public.service_reserve_appointment(book,start_at,'hold',now()+interval '15 minutes',(p->>'technicianId')::uuid,NULL);
    PERFORM public.service_offer_appointment(book,visit,p_actor);
    UPDATE public.service_warranty_claims SET status='scheduled',rework_booking_id=book,decision_note=p->>'reason'
     WHERE id=claim.id RETURNING * INTO claim;
   ELSE RAISE EXCEPTION 'This warranty action is unavailable.' USING ERRCODE='TP409';
   END IF;
 END IF;
 PERFORM public.identity_audit(p_actor,'service.warranty.'||outcome,'service_warranty_claim',claim.id,p_request);
 PERFORM public.service_notify(b.id,b.customer_id,'service.warranty.'||outcome,'Warranty claim updated','Open the original booking to review your warranty claim.');
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',claim.id,'status',claim.status,'bookingId',claim.rework_booking_id));
END $$;

CREATE FUNCTION public.service_close_warranty_rework() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.warranty_claim_id IS NOT NULL AND NEW.status='completed' AND OLD.status IS DISTINCT FROM 'completed' THEN
   UPDATE public.service_warranty_claims SET status='resolved' WHERE id=NEW.warranty_claim_id AND status='scheduled';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_service_warranty_rework AFTER UPDATE OF status ON public.service_bookings
 FOR EACH ROW EXECUTE FUNCTION public.service_close_warranty_rework();

CREATE FUNCTION public.service_customer_feedback(p_actor uuid,p_booking uuid,p_key uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; tech uuid; rid uuid; feedback text:=p->>'action'; result jsonb; scope text:='service.feedback';
BEGIN
 result:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('bookingId',p_booking));
 IF result IS NOT NULL THEN RETURN result; END IF;
 SELECT * INTO b FROM public.service_bookings WHERE id=p_booking AND customer_id=p_actor AND pricing_snapshot IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF feedback='review' THEN
   IF b.status<>'completed' THEN RAISE EXCEPTION 'A review requires a confirmed completed service.' USING ERRCODE='TP409'; END IF;
   SELECT technician_id INTO tech FROM public.service_work_orders WHERE booking_id=b.id AND status='completed';
   IF tech IS NULL THEN RAISE EXCEPTION 'No verified completed technician visit was found.' USING ERRCODE='TP409'; END IF;
   PERFORM 1 FROM public.technicians WHERE id=tech FOR UPDATE;
   INSERT INTO public.service_reviews(booking_id,technician_id,customer_id,rating,comment)
    VALUES(b.id,tech,p_actor,(p->>'rating')::int,p->>'message') RETURNING id INTO rid;
   UPDATE public.technicians SET rating_avg=metrics.rating,rating_count=metrics.total
    FROM (SELECT avg(rating)::numeric(3,2) AS rating,count(*)::int AS total FROM public.service_reviews WHERE technician_id=tech) metrics WHERE id=tech;
 ELSIF feedback='dispute' THEN
   IF b.status IN ('awaiting_payment','cancelled','disputed','refunded') THEN
    RAISE EXCEPTION 'This case already has an exception or is outside the dispute path.' USING ERRCODE='TP409'; END IF;
   INSERT INTO public.disputes(opened_by,entity_type,entity_id,reason_code,description) VALUES(p_actor,'service_booking',b.id,p->>'reason',p->>'message')
    RETURNING id INTO rid;
   INSERT INTO public.service_dispute_context VALUES(rid,b.status);
   UPDATE public.settlements payout SET status='on_hold' FROM public.service_settlement_details d
    WHERE d.booking_id=b.id AND payout.id=d.settlement_id AND payout.status IN ('pending','approved');
   PERFORM public.service_set_state(b.id,'disputed',p_actor);
 ELSE RAISE invalid_parameter_value;
 END IF;
 PERFORM public.identity_audit(p_actor,'service.feedback.'||feedback,'service_booking',b.id,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',rid));
END $$;

CREATE FUNCTION public.service_configure(p_actor uuid,p_kind text,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE rid uuid; tech uuid; source uuid; label text;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'service.operations') THEN RAISE insufficient_privilege; END IF;
 IF p_kind='category' THEN
   INSERT INTO public.service_categories(slug,name,description,is_active,sort_order)
   VALUES(p->>'slug',p->>'name',p->>'description',(p->>'active')::boolean,(p->>'sortOrder')::int)
   ON CONFLICT(slug) DO UPDATE SET name=EXCLUDED.name,description=EXCLUDED.description,is_active=EXCLUDED.is_active,sort_order=EXCLUDED.sort_order
   RETURNING id INTO rid;
 ELSIF p_kind='service' THEN
   INSERT INTO public.services(category_id,slug,name,description,machine_class,estimated_duration_mins,warranty_days,is_active,service_policy,supported_brands)
   VALUES((p->>'categoryId')::uuid,p->>'slug',p->>'name',p->>'description',p->>'machineClass',(p->>'minutes')::int,
    (p->>'warrantyDays')::int,(p->>'active')::boolean,p->'policy',ARRAY(SELECT jsonb_array_elements_text(p->'brands')))
   ON CONFLICT(slug) DO UPDATE SET category_id=EXCLUDED.category_id,name=EXCLUDED.name,description=EXCLUDED.description,
    machine_class=EXCLUDED.machine_class,estimated_duration_mins=EXCLUDED.estimated_duration_mins,warranty_days=EXCLUDED.warranty_days,
    is_active=EXCLUDED.is_active,service_policy=EXCLUDED.service_policy,supported_brands=EXCLUDED.supported_brands RETURNING id INTO rid;
 ELSIF p_kind='price' THEN
   IF (p->>'until')::timestamptz<=(p->>'from')::timestamptz THEN RAISE invalid_parameter_value; END IF;
   INSERT INTO public.service_price_rules(service_id,category_id,pin_prefix,city,machine_class,inspection_fee_minor,base_service_charge_minor,gst_rate_bps,
     priority,effective_from,effective_until)
   VALUES((p->>'serviceId')::uuid,(p->>'categoryId')::uuid,p->>'pinPrefix',p->>'city',p->>'machineClass',(p->>'visitMinor')::bigint,
    (p->>'baseMinor')::bigint,(p->>'taxBps')::int,(p->>'priority')::int,(p->>'from')::timestamptz,(p->>'until')::timestamptz) RETURNING id INTO rid;
 ELSIF p_kind='pin' THEN
   INSERT INTO public.service_pin_rules(service_id,pin_code,enabled) VALUES((p->>'serviceId')::uuid,p->>'pin',(p->>'enabled')::boolean)
   ON CONFLICT(service_id,pin_code) DO UPDATE SET enabled=EXCLUDED.enabled RETURNING service_id INTO rid;
 ELSIF p_kind='technician' THEN
   source:=(p->>'userId')::uuid;
   IF NOT public.identity_has_permission(source,'bookings.accept') OR NOT EXISTS(SELECT 1 FROM public.verification_requests v
    WHERE v.applicant_user_id=source AND v.partner_type='technician' AND v.status='approved') THEN
     RAISE EXCEPTION 'Technician onboarding approval is required.' USING ERRCODE='TP409';
   END IF;
   IF p->>'organizationId' IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.organizations o
     JOIN public.organization_members m ON m.organization_id=o.id AND m.user_id=source AND m.status='active'
     WHERE o.id=(p->>'organizationId')::uuid AND o.org_type='service_business' AND o.verification_status='approved') THEN
     RAISE EXCEPTION 'The technician must be an active member of the approved service business.' USING ERRCODE='TP409'; END IF;
   INSERT INTO public.technicians(user_id,display_name,bio,experience_years,verification_status,is_active,organization_id,languages,daily_capacity)
   VALUES(source,p->>'displayName',p->>'bio',(p->>'years')::int,'approved',(p->>'active')::boolean,(p->>'organizationId')::uuid,
    ARRAY(SELECT jsonb_array_elements_text(p->'languages')),(p->>'capacity')::int)
   ON CONFLICT(user_id) DO UPDATE SET display_name=EXCLUDED.display_name,bio=EXCLUDED.bio,experience_years=EXCLUDED.experience_years,
    verification_status=EXCLUDED.verification_status,is_active=EXCLUDED.is_active,organization_id=EXCLUDED.organization_id,
    languages=EXCLUDED.languages,daily_capacity=EXCLUDED.daily_capacity RETURNING id INTO rid;
 ELSIF p_kind IN ('coverage','skill') THEN
   tech:=(p->>'technicianId')::uuid;
   PERFORM 1 FROM public.technicians WHERE id=tech AND verification_status='approved' FOR UPDATE;
   IF NOT FOUND THEN RETURN NULL; END IF;
   IF p_kind='coverage' THEN
     INSERT INTO public.technician_service_areas(technician_id,pin_code,city,is_active)
     VALUES(tech,p->>'pin',p->>'city',(p->>'active')::boolean)
     ON CONFLICT(technician_id,pin_code) DO UPDATE SET city=EXCLUDED.city,is_active=EXCLUDED.is_active RETURNING id INTO rid;
   ELSE
     INSERT INTO public.technician_skills(technician_id,service_category_id,brand_name,proficiency,approved)
     VALUES(tech,(p->>'categoryId')::uuid,lower(p->>'brand'),p->>'proficiency',(p->>'approved')::boolean)
     ON CONFLICT(technician_id,service_category_id,brand_name) DO UPDATE SET proficiency=EXCLUDED.proficiency,approved=EXCLUDED.approved
     RETURNING technician_id INTO rid;
   END IF;
 ELSIF p_kind='part' THEN
   source:=(p->>'offerId')::uuid;
   SELECT v.title INTO label FROM public.vendor_offers o JOIN public.inventories i ON i.id=(p->>'inventoryId')::uuid AND i.sku_id=o.sku_id
    JOIN public.product_variants v ON v.id=o.variant_id WHERE o.id=source;
   IF NOT FOUND THEN RETURN NULL; END IF;
   INSERT INTO public.service_parts(sku,name,machine_class,unit_price_minor)
   SELECT 'approved-'||source::text,label,p->>'machineClass',unit_price_minor FROM public.vendor_offers WHERE id=source
   ON CONFLICT(sku) DO UPDATE SET name=EXCLUDED.name RETURNING id INTO tech;
   INSERT INTO public.service_compatible_stock(service_part_id,inventory_id,offer_id,product_id,brand,machine_class,active)
    VALUES(tech,(p->>'inventoryId')::uuid,source,(p->>'productId')::uuid,p->>'brand',p->>'machineClass',(p->>'active')::boolean) RETURNING id INTO rid;
 ELSE RAISE invalid_parameter_value;
 END IF;
 PERFORM public.identity_audit(p_actor,'service.configuration.'||p_kind,'service_configuration',rid,p_request);
 RETURN jsonb_build_object('id',rid);
END $$;

CREATE FUNCTION public.service_booking_view(p_actor uuid,p_id uuid,p_view text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; latest public.service_appointments; t public.technicians; is_field boolean:=p_view='technician';
 show_address boolean; public_name text;
BEGIN
 SELECT * INTO b FROM public.service_bookings WHERE id=p_id AND pricing_snapshot IS NOT NULL;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO latest FROM public.service_appointments WHERE booking_id=b.id ORDER BY created_at DESC,id DESC LIMIT 1;
 SELECT * INTO t FROM public.technicians WHERE id=latest.technician_id;
 IF p_view='customer' AND b.customer_id<>p_actor THEN RETURN NULL; END IF;
 IF is_field AND (NOT public.service_can_work(p_actor,latest.technician_id) OR latest.status IN ('hold','expired','cancelled','replaced')) THEN RETURN NULL; END IF;
 IF p_view='admin' AND NOT public.identity_has_permission(p_actor,'service.operations') THEN RETURN NULL; END IF;
 IF p_view NOT IN ('customer','technician','admin') THEN RETURN NULL; END IF;
 show_address:=NOT is_field OR (latest.status IN ('scheduled','in_progress') AND b.status NOT IN ('disputed','cancelled','exception'));
 public_name:=CASE WHEN latest.status IN ('scheduled','in_progress','completed') THEN t.display_name END;
 IF is_field AND latest.status='offered' THEN
  RETURN jsonb_build_object('id',b.id,'reference',b.booking_number,'status',b.status,'machineBrand',b.machine_brand,
    'machineModel',b.machine_model,'machineClass',b.machine_class,'issue',b.issue_summary,'pin',b.service_pin_code,
    'serviceName',(SELECT name FROM public.services WHERE id=b.service_id),'start',latest.starts_at,'end',latest.ends_at,
    'appointmentStatus',latest.status,'expiresAt',latest.expires_at,'policy','{}'::jsonb,'history','[]'::jsonb,
    'visits','[]'::jsonb,'inspections','[]'::jsonb,'quotes','[]'::jsonb,'payments','[]'::jsonb,'address',NULL);
 END IF;
 RETURN jsonb_build_object('id',b.id,'reference',b.booking_number,'status',b.status,'machineBrand',b.machine_brand,'machineModel',b.machine_model,
  'machineClass',b.machine_class,'machineId',b.machine_id,'issue',b.issue_summary,'pin',b.service_pin_code,'serviceId',b.service_id,
  'serviceName',(SELECT name FROM public.services WHERE id=b.service_id),'address',CASE WHEN show_address THEN b.address_snapshot END,
  'start',b.scheduled_start_at,'end',b.scheduled_end_at,'technician',public_name,'policy',b.policy_snapshot,
  'operationalReason',b.operational_reason,'appointmentStatus',latest.status,'expiresAt',latest.expires_at,
  'authorizedMinor',b.total_authorized_minor::text,'pricing',b.pricing_snapshot,
  'history',COALESCE((SELECT jsonb_agg(to_jsonb(h)) FROM (SELECT to_status AS status,created_at FROM public.booking_status_history
    WHERE booking_id=b.id ORDER BY created_at DESC,id DESC LIMIT 50) h),'[]'),
  'visits',COALESCE((SELECT jsonb_agg(to_jsonb(v)) FROM (SELECT starts_at,ends_at,status FROM public.service_appointments
    WHERE booking_id=b.id ORDER BY created_at DESC,id DESC LIMIT 20) v),'[]'),
  'inspections',COALESCE((SELECT jsonb_agg(to_jsonb(i)) FROM (SELECT diagnosis_summary,findings,created_at FROM public.inspection_reports
     WHERE booking_id=b.id ORDER BY created_at DESC,id DESC LIMIT 12) i),'[]'),
  'quotes',COALESCE((SELECT jsonb_agg(to_jsonb(q)||jsonb_build_object('snapshot',CASE WHEN is_field OR p_view='admin' THEN q.snapshot
    ELSE jsonb_set(q.snapshot,'{lines}',COALESCE((SELECT jsonb_agg(l-'part'||CASE WHEN l->'part'='null' THEN '{}'::jsonb
       ELSE jsonb_build_object('part',jsonb_build_object('name',l#>>'{part,name}')) END) FROM jsonb_array_elements(q.snapshot->'lines') l),'[]')) END))
    FROM (SELECT id,version,expires_at,status,snapshot,response_message FROM public.service_quotes
      WHERE booking_id=b.id AND version IS NOT NULL ORDER BY version DESC LIMIT 10) q),'[]'),
  'payments',CASE WHEN is_field THEN '[]'::jsonb ELSE COALESCE((SELECT jsonb_agg(to_jsonb(p)) FROM (
     SELECT pay.id,purpose.purpose,purpose.charge_state,purpose.expires_at,pay.status,pay.amount_minor::text AS "amountMinor",
      pay.refunded_minor::text AS "refundedMinor",pay.provider_order_id AS "providerOrderId",pay.intent_state AS "intentState"
     FROM public.service_payment_purposes purpose JOIN public.payments pay ON pay.id=purpose.payment_id
      WHERE purpose.booking_id=b.id ORDER BY purpose.created_at DESC LIMIT 15) p),'[]') END,
  'work',(SELECT jsonb_build_object('status',work.status,'completion',work.completion,'completedAt',work.completed_at)
    FROM public.service_work_orders work WHERE work.booking_id=b.id),
  'warranty',(SELECT jsonb_build_object('id',w.id,'code',w.warranty_code,'status',w.status,'expiresAt',w.expires_at,
    'claim',(SELECT jsonb_build_object('id',claim.id,'status',claim.status,'bookingId',claim.rework_booking_id,'note',claim.decision_note)
      FROM public.service_warranty_claims claim WHERE claim.warranty_id=w.id ORDER BY claim.created_at DESC LIMIT 1)) FROM public.service_warranties w WHERE w.booking_id=b.id)
 );
END $$;

REVOKE ALL ON FUNCTION public.service_save_machine(uuid,uuid,jsonb),public.service_save_calendar(uuid,jsonb,text),
 public.service_warranty_action(uuid,uuid,uuid,jsonb,text),public.service_close_warranty_rework(),public.service_customer_feedback(uuid,uuid,uuid,jsonb,text),
 public.service_configure(uuid,text,jsonb,text),public.service_booking_view(uuid,uuid,text) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT SELECT ON public.service_machines,public.service_appointments,public.technician_availability,public.service_calendar_blocks,
   public.technicians,public.service_bookings,public.service_warranty_claims,public.service_warranties,public.service_compatible_stock,
   public.service_parts,public.service_payment_purposes,public.service_price_rules,public.technician_service_areas TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.service_save_machine(uuid,uuid,jsonb),public.service_save_calendar(uuid,jsonb,text),
   public.service_warranty_action(uuid,uuid,uuid,jsonb,text),public.service_customer_feedback(uuid,uuid,uuid,jsonb,text),
   public.service_configure(uuid,text,jsonb,text),public.service_booking_view(uuid,uuid,text),
   public.service_can_work(uuid,uuid),public.service_part_stock(uuid,uuid,uuid) TO tailorpath_api;
 END IF;
END $$;
