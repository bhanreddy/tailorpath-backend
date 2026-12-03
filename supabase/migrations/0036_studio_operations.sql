INSERT INTO public.garment_types (code, name, category, default_base_price_minor) VALUES
  ('blouse', 'Women''s Blouse', 'womens', 85000),
  ('kurti', 'Kurti / Kameez', 'womens', 95000),
  ('salwar', 'Salwar / Churidar', 'womens', 65000),
  ('lehenga', 'Lehenga & Choli', 'womens', 350000),
  ('shirt', 'Tailored Formal Shirt', 'mens', 75000),
  ('trouser', 'Formal Trouser', 'mens', 90000),
  ('uniform_set', 'School / Institutional Uniform Set', 'uniform', 60000)
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.measurement_templates (id, tailor_business_id, garment_type_id, name, fields, unit, is_system)
SELECT
  '22222222-2222-4222-8222-222222222001'::uuid,
  NULL,
  gt.id,
  'Standard Indian Saree Blouse',
  '[
    {"key": "blouse_length", "label": "Blouse Length", "min": 11, "max": 20, "required": true},
    {"key": "upper_chest", "label": "Upper Chest", "min": 28, "max": 52, "required": true},
    {"key": "full_bust", "label": "Full Bust", "min": 28, "max": 54, "required": true},
    {"key": "waist", "label": "Waist", "min": 22, "max": 48, "required": true},
    {"key": "shoulder", "label": "Shoulder", "min": 12, "max": 19, "required": true},
    {"key": "armhole", "label": "Armhole", "min": 13, "max": 24, "required": true},
    {"key": "sleeve_length", "label": "Sleeve Length", "min": 3, "max": 24, "required": true},
    {"key": "sleeve_round", "label": "Sleeve Round", "min": 8, "max": 20, "required": true},
    {"key": "front_neck_depth", "label": "Front Neck Depth", "min": 4, "max": 10, "required": true},
    {"key": "back_neck_depth", "label": "Back Neck Depth", "min": 3, "max": 13, "required": true},
    {"key": "apex_point", "label": "Shoulder to Apex", "min": 8, "max": 14, "required": true}
  ]'::jsonb,
  'in',
  true
FROM public.garment_types gt WHERE gt.code = 'blouse'
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.garment_types(code,name,category)
 VALUES ('saree_fall','Saree fall and edging','alteration'),('dress','Dress','womens'),('alteration','Alteration','alteration')
 ON CONFLICT(code) DO NOTHING;

WITH templates(code,fields) AS (VALUES
 ('kurti','Chest,Waist,Hip,Shoulder,Sleeve length,Armhole,Garment length'),
 ('shirt','Chest,Waist,Neck,Shoulder,Sleeve length,Cuff,Garment length'),
 ('trouser','Waist,Hip,Thigh,Knee,Inseam,Outseam,Ankle'),
 ('salwar','Waist,Hip,Thigh,Inseam,Outseam,Ankle'),
 ('lehenga','Waist,Hip,Skirt length'),
 ('dress','Bust,Waist,Hip,Shoulder,Armhole,Dress length'),
 ('uniform_set','Chest,Waist,Hip,Shoulder,Garment length'),
 ('alteration','Current length,Target length'),
 ('saree_fall','Fall length,Fall width'))
INSERT INTO public.measurement_templates(garment_type_id,name,fields,unit,is_system)
SELECT g.id,g.name||' standard',(
 SELECT jsonb_agg(jsonb_build_object('key',replace(lower(f.label),' ','_'),'label',f.label,'required',true,'min',0.25,'max',250)
 ORDER BY f.position) FROM unnest(string_to_array(t.fields,',')) WITH ORDINALITY f(label,position)
),'in',true FROM templates t JOIN public.garment_types g ON g.code=t.code
WHERE NOT EXISTS(SELECT 1 FROM public.measurement_templates m WHERE m.garment_type_id=g.id AND m.is_system);

ALTER TABLE public.appointments ADD COLUMN duration_minutes int NOT NULL DEFAULT 30 CHECK(duration_minutes BETWEEN 5 AND 240),
 ADD COLUMN version int NOT NULL DEFAULT 1;
CREATE INDEX studio_appointment_calendar ON public.appointments(tailor_business_id,scheduled_at,id) WHERE status='scheduled';
CREATE INDEX studio_staff_user ON public.tailor_staff(tailor_business_id,user_id) WHERE user_id IS NOT NULL;

CREATE FUNCTION public.studio_save_operation(p_actor uuid,p_org uuid,p_type text,p_key uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; permission text; target uuid:=(p->>'id')::uuid; customer uuid:=(p->>'customerId')::uuid;
 linked_user uuid:=(p->>'userId')::uuid; linked_order uuid:=(p->>'orderId')::uuid; starts timestamptz;
 minutes int; saved uuid; scope text; cached jsonb;
BEGIN
 permission:=CASE p_type WHEN 'staff' THEN 'assignments' WHEN 'appointment' THEN 'calendar' WHEN 'expense' THEN 'finance'
    WHEN 'price' THEN 'settings' WHEN 'design' THEN 'designs' ELSE NULL END;
 IF permission IS NULL THEN RAISE invalid_parameter_value; END IF;
 business:=public.studio_business(p_actor,p_org,'studio.'||permission);
 IF business IS NULL THEN RAISE EXCEPTION 'Set up this Studio first.' USING ERRCODE='TP409'; END IF;
 scope:='studio.'||p_type||':'||p_org;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p);
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 IF p_type='staff' THEN
   IF linked_user IS NOT NULL AND NOT public.app_is_org_member(linked_user,p_org) THEN RAISE insufficient_privilege; END IF;
   IF target IS NULL THEN
     INSERT INTO public.tailor_staff(tailor_business_id,user_id,staff_name,role_title) VALUES(business,linked_user,p->>'name',p->>'role') RETURNING id INTO saved;
   ELSE
     UPDATE public.tailor_staff SET is_active=(p->>'active')::boolean WHERE id=target AND tailor_business_id=business RETURNING id INTO saved;
   END IF;
 ELSIF p_type='appointment' THEN
   PERFORM 1 FROM public.tailor_businesses WHERE id=business FOR UPDATE;
   IF target IS NULL THEN
     IF NOT EXISTS(SELECT 1 FROM public.tailor_customers WHERE id=customer AND tailor_business_id=business AND deleted_at IS NULL) THEN RETURN NULL; END IF;
     IF linked_order IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.tailoring_orders WHERE id=linked_order AND tailor_business_id=business AND tailor_customer_id=customer) THEN RETURN NULL; END IF;
     starts:=(p->>'startsAt')::timestamptz;minutes:=(p->>'minutes')::int;
     IF EXISTS(SELECT 1 FROM public.appointments a WHERE a.tailor_business_id=business AND a.status='scheduled'
       AND a.scheduled_at<starts+make_interval(mins=>minutes) AND a.scheduled_at+make_interval(mins=>a.duration_minutes)>starts) THEN
       RAISE EXCEPTION 'This appointment overlaps the studio calendar.' USING ERRCODE='TP409';
     END IF;
     INSERT INTO public.appointments(tailor_business_id,tailor_customer_id,tailoring_order_id,appointment_type,scheduled_at,duration_minutes,notes)
       VALUES(business,customer,linked_order,p->>'type',starts,minutes,p->>'notes') RETURNING id INTO saved;
   ELSE
     UPDATE public.appointments SET status=p->>'status',version=version+1
      WHERE id=target AND tailor_business_id=business AND status='scheduled' AND version=(p->>'version')::int RETURNING id INTO saved;
     IF NOT FOUND AND EXISTS(SELECT 1 FROM public.appointments WHERE id=target AND tailor_business_id=business) THEN
       RAISE EXCEPTION 'Appointment changed. Refresh the calendar.' USING ERRCODE='TP409';
     END IF;
   END IF;
 ELSIF p_type='expense' THEN
   IF linked_order IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.tailoring_orders WHERE id=linked_order AND tailor_business_id=business) THEN RETURN NULL; END IF;
   INSERT INTO public.business_expenses(tailor_business_id,category,amount_minor,expense_date,description,recorded_by,order_id,paid)
    VALUES(business,p->>'category',(p->>'amountMinor')::bigint,(p->>'date')::date,p->>'description',p_actor,linked_order,(p->>'paid')::boolean) RETURNING id INTO saved;
 ELSIF p_type='price' THEN
   INSERT INTO public.studio_price_list(business_id,garment_type_id,unit_price_minor)
   SELECT business,g.id,(p->>'amountMinor')::bigint FROM public.garment_types g WHERE g.id=(p->>'garmentTypeId')::uuid AND g.is_active
   ON CONFLICT(business_id,garment_type_id) DO UPDATE SET unit_price_minor=EXCLUDED.unit_price_minor RETURNING garment_type_id INTO saved;
 ELSIF p_type='design' THEN
   IF target IS NULL THEN
    INSERT INTO public.studio_designs(business_id,name,description,garment_type_id)
     VALUES(business,p->>'name',p->>'description',(p->>'garmentTypeId')::uuid) RETURNING id INTO saved;
   ELSE
    UPDATE public.studio_designs SET archived_at=now() WHERE id=target AND business_id=business AND archived_at IS NULL RETURNING id INTO saved;
   END IF;
 END IF;
 IF saved IS NULL THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'studio.'||p_type||'.saved','tailor_studio',saved,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',saved));
END $$;

CREATE FUNCTION public.studio_finance_summary(p_actor uuid,p_org uuid,p_start date,p_end date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; delivered bigint; expenses bigint; receipts bigint; reversed bigint; outstanding bigint;
BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.finance');
 SELECT COALESCE(sum((g.pricing_snapshot->>'totalMinor')::bigint),0) INTO delivered
 FROM public.tailoring_order_items g JOIN public.tailoring_orders o ON o.id=g.tailoring_order_id
 WHERE o.tailor_business_id=business AND g.item_status='delivered' AND EXISTS(
  SELECT 1 FROM public.studio_garment_events e WHERE e.garment_id=g.id AND e.new_stage='delivered'
   AND (e.created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN p_start AND p_end);
 SELECT COALESCE(sum(amount_minor),0) INTO expenses FROM public.business_expenses
 WHERE tailor_business_id=business AND paid AND archived_at IS NULL AND expense_date BETWEEN p_start AND p_end;
 SELECT COALESCE(sum(r.amount_minor) FILTER(WHERE (r.recorded_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN p_start AND p_end),0),
        COALESCE(sum(r.amount_minor) FILTER(WHERE (r.reversed_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN p_start AND p_end),0)
 INTO receipts,reversed FROM public.studio_receipts r JOIN public.tailoring_orders o ON o.id=r.order_id WHERE o.tailor_business_id=business;
 SELECT COALESCE(sum(GREATEST(lines.amount-COALESCE(pay.amount,0)-o.advance_paid_minor,0)),0) INTO outstanding
 FROM public.tailoring_orders o JOIN LATERAL (
   SELECT COALESCE(sum((g.pricing_snapshot->>'totalMinor')::bigint),0) amount FROM public.tailoring_order_items g WHERE g.tailoring_order_id=o.id AND g.item_status<>'cancelled'
 ) lines ON true LEFT JOIN LATERAL (
   SELECT sum(r.amount_minor) amount FROM public.studio_receipts r WHERE r.order_id=o.id AND r.reversed_at IS NULL
 ) pay ON true WHERE o.tailor_business_id=business AND o.confirmed_at IS NOT NULL AND o.status<>'cancelled';
 RETURN jsonb_build_object('deliveredMinor',delivered::text,'cashReceivedMinor',receipts::text,'reversedMinor',reversed::text,
   'paidExpensesMinor',expenses::text,'outstandingMinor',outstanding::text,'profitMinor',NULL,'profitStatus','incomplete','currency','INR');
END $$;

ALTER TABLE public.appointments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.appointments FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.studio_save_operation(uuid,uuid,text,uuid,jsonb,text),
 public.studio_finance_summary(uuid,uuid,date,date) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT SELECT ON public.appointments TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.studio_save_operation(uuid,uuid,text,uuid,jsonb,text),
   public.studio_finance_summary(uuid,uuid,date,date) TO tailorpath_api;
 END IF;
END $$;
